--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces cl_input.c; GPLv2 or later, see engine/cvar.luau)
]]
--[[
	Port of cl_input.c @xonotic-v0.8.6, the part the connection needs: the button states (kbutton_t) and
	in_impulse CL_SendMove reads, CL_KeyState, the cvars, CL_AdjustAngles, CL_Input, CL_UpdatePrydonCursor (the
	cursor part; the view / trace part through a hook), CL_UpdateMoveVars, CL_NewFrameReceived, CL_SendMove
	(every NQ / DarkPlaces layout, the DP7 one with its repeated moves, sequence / ack handling, cl.movecmd history,
	the cl_netfps / cl_netimmediatebuttons / NetConn_CanSend rate limits, clc_ackframe, clc_ackdownloaddata) and
	CL_InitInput.
	Input: the platform (platform/input) sets the kbutton_t states (cl_input.in_forward.state etc., the C bit
	layout: bit 0 down, bit 1 impulse down, bit 2 impulse up), cl_input.in_impulse, the mouse globals of
	vid_shared.c (cl_input.in_mouse_x / in_mouse_y / in_windowmouse_x / in_windowmouse_y, vid_width /
	vid_height, vid_conwidth / vid_conheight) and keys.c's key_dest / key_consoleactive, and fills cl_input.hooks
	(nil = log NOT YET PORTED once): IN_Move (vid_*.c: mouse / joystick move), V_StopPitchDrift / V_StartPitchDrift
	(view.c), CL_VM_InputEvent (csprogs.c), CL_UpdatePrydonCursor_View (the r_refdef.view matrix / frustum and
	CL_SelectTraceLine part of CL_UpdatePrydonCursor, given cl.cmd). With no hooks and no key states the command
	is zero movement.
	NOT YET PORTED (hooks, log when reached): the key button console commands (+forward, impulse, ...: KeyDown,
	KeyUp, IN_*Down / IN_*Up, IN_Impulse, registered as stubs), IN_BestWeapon_* / IN_CycleWeapon,
	CL_ClientMovement_* prediction (CL_ClientMovement_Unstick / UpdateStatus / Move / Physics_* / PlayerMove /
	PlayerMove_Frame / Replay: cl_input.CL_ClientMovement_Replay calls hooks.CL_ClientMovement_Replay),
	CL_RotateMoves (VM_CL_RotateMoves, csqc), QW_MSG_WriteDeltaUsercmd and the QuakeWorld branch of CL_SendMove,
	the m_accelerate_power (expf / logf) branch of CL_Input.
	State: engine/client.luau (cls, cl).
]]
local client = require("./client")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local cmd = require("./cmd")
local libc = require("./_port/libc")
local netconn = require("./netconn")
local prvm_edict = require("./prvm_edict")
local R = require("./_port/f32").round

local cl_input = {}

local P = common.PROTOCOL
local band, bor, bnot = bit32.band, bit32.bor, bit32.bnot
local toint = libc.toint
local floor = math.floor

local SIGNONS = client.SIGNONS
local CL_MAX_USERCMDS = client.CL_MAX_USERCMDS
local LATESTFRAMENUMS = client.LATESTFRAMENUMS
local CL_MAX_DOWNLOADACKS = client.CL_MAX_DOWNLOADACKS
local PITCH, YAW, ROLL = 1, 2, 3 -- (C indices 0, 1, 2)
local clc_move, clc_ackframe, clc_ackdownloaddata = 3, 50, 51 -- protocol.h
local STAT_MOVEFLAGS = 225 -- quakedef.h L247
local MOVEFLAG_Q2AIRACCELERATE, MOVEFLAG_VALID = 1, 0x80000000 -- protocol.h
local key_game = 0 -- keys.h keydest_t

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- the platform / other C files (see the header): nil = NOT YET PORTED
cl_input.hooks = {} :: { [string]: any }
local function hook(name: string, where: string, ...: any): any
	local f = cl_input.hooks[name]
	if f then
		return f(...)
	end
	notPorted(name .. " (" .. where .. ")")
	return nil
end

local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end
-- (host.cv is read on every call: Host_Init_Dedicated makes a new table, a kept one would hand out the cvars of
-- the previous Host_Init)
local function CV(var: string): any
	local c = lazy("host").cv[var]
	if not c then
		error("cl_input: cvar " .. var .. " is not registered (run cl_main.CL_Init)", 0)
	end
	return c
end
-- a cvar of a C file that is not ported (its static default otherwise)
local function CVopt(name: string, default: number): any
	local c = cvar.Cvar_FindVar(name)
	if c then
		return c
	end
	return { integer = default, value = default }
end

--[[
===============================================================================

KEY BUTTONS

state bit 0 is the current state of the key
state bit 1 is edge triggered on the up to down transition
state bit 2 is edge triggered on the down to up transition

===============================================================================
]]
-- kbutton_t (client.h L1585-1590): { down = { down[0], down[1] }, state }
local function kbutton(): any
	return { down = { 0, 0 }, state = 0 }
end
cl_input.in_mlook, cl_input.in_klook = kbutton(), kbutton()
cl_input.in_left, cl_input.in_right, cl_input.in_forward, cl_input.in_back = kbutton(), kbutton(), kbutton(), kbutton()
cl_input.in_lookup, cl_input.in_lookdown = kbutton(), kbutton()
cl_input.in_moveleft, cl_input.in_moveright = kbutton(), kbutton()
cl_input.in_strafe, cl_input.in_speed, cl_input.in_jump = kbutton(), kbutton(), kbutton()
cl_input.in_attack, cl_input.in_use = kbutton(), kbutton()
cl_input.in_up, cl_input.in_down = kbutton(), kbutton()
-- LordHavoc: added 6 new buttons
for i = 3, 16 do
	cl_input["in_button" .. i] = kbutton()
end

cl_input.in_impulse = 0 -- int in_impulse (L61)

-- vid_shared.c / keys.c globals the input code reads (set by the platform)
cl_input.in_mouse_x, cl_input.in_mouse_y = 0, 0 -- float in_mouse_x, in_mouse_y
cl_input.in_windowmouse_x, cl_input.in_windowmouse_y = 0, 0 -- float in_windowmouse_x, in_windowmouse_y
cl_input.vid_width, cl_input.vid_height = 0, 0 -- vid.width, vid.height
cl_input.key_dest = key_game -- keydest_t key_dest (keys.c L37)
cl_input.key_consoleactive = 0 -- int key_consoleactive (keys.c L38)

--[[
===============
CL_KeyState

Returns 0.25 if a key was pressed and released during the frame,
0.5 if it was pressed and held
0 if held then released, and
1.0 if held for the entire time
===============
]]
-- selene: allow(if_same_then_else)
-- port: cl_input.c CL_KeyState L364-406 @xonotic-v0.8.6
function cl_input.CL_KeyState(key: any): number
	local val
	local impulsedown, impulseup, down

	impulsedown = band(key.state, 2) ~= 0
	impulseup = band(key.state, 4) ~= 0
	down = band(key.state, 1) ~= 0
	val = 0

	if impulsedown and not impulseup then
		if down then
			val = 0.5 -- pressed and held this frame
		else
			val = 0 --	I_Error ();
		end
	end
	if impulseup and not impulsedown then
		if down then
			val = 0 --	I_Error ();
		else
			val = 0 -- released this frame
		end
	end
	if not impulsedown and not impulseup then
		if down then
			val = 1.0 -- held the entire frame
		else
			val = 0 -- up the entire frame
		end
	end
	if impulsedown and impulseup then
		if down then
			val = 0.75 -- released and re-pressed this frame
		else
			val = 0.25 -- pressed and released this frame
		end
	end

	key.state = band(key.state, 1) -- clear impulses

	return val
end
local CL_KeyState = cl_input.CL_KeyState

--==========================================================================

-- cvar_t of cl_input.c (L413-466): { C variable, flags, name, default, description }
local CVAR_SAVE = cvar.CVAR_SAVE
cl_input.CVARS = {
	{ "cl_upspeed", CVAR_SAVE, "cl_upspeed", "400", "vertical movement speed (while swimming or flying)" },
	{ "cl_forwardspeed", CVAR_SAVE, "cl_forwardspeed", "400", "forward movement speed" },
	{ "cl_backspeed", CVAR_SAVE, "cl_backspeed", "400", "backward movement speed" },
	{ "cl_sidespeed", CVAR_SAVE, "cl_sidespeed", "350", "strafe movement speed" },
	{ "cl_movespeedkey", CVAR_SAVE, "cl_movespeedkey", "2.0", "how much +speed multiplies keyboard movement speed" },
	{
		"cl_movecliptokeyboard",
		0,
		"cl_movecliptokeyboard",
		"0",
		"if set to 1, any move is clipped to the nine keyboard states; if set to 2, only the direction is clipped, not the amount",
	},
	{ "cl_yawspeed", CVAR_SAVE, "cl_yawspeed", "140", "keyboard yaw turning speed" },
	{ "cl_pitchspeed", CVAR_SAVE, "cl_pitchspeed", "150", "keyboard pitch turning speed" },
	{ "cl_anglespeedkey", CVAR_SAVE, "cl_anglespeedkey", "1.5", "how much +speed multiplies keyboard turning speed" },
	{
		"cl_movement",
		CVAR_SAVE,
		"cl_movement",
		"0",
		"enables clientside prediction of your player movement on DP servers (use cl_nopred for QWSV servers)",
	},
	{ "cl_movement_replay", 0, "cl_movement_replay", "1", "use engine prediction" },
	{
		"cl_movement_nettimeout",
		CVAR_SAVE,
		"cl_movement_nettimeout",
		"0.3",
		"stops predicting moves when server is lagging badly (avoids major performance problems), timeout in seconds",
	},
	{
		"cl_movement_minping",
		CVAR_SAVE,
		"cl_movement_minping",
		"0",
		"whether to use prediction when ping is lower than this value in milliseconds",
	},
	{
		"cl_movement_track_canjump",
		CVAR_SAVE,
		"cl_movement_track_canjump",
		"1",
		'track if the player released the jump key between two jumps to decide if he is able to jump or not; when off, this causes some "sliding" slightly above the floor when the jump key is held too long; if the mod allows repeated jumping by holding space all the time, this has to be set to zero too',
	},
	{
		"cl_movement_maxspeed",
		0,
		"cl_movement_maxspeed",
		"320",
		"how fast you can move (should match sv_maxspeed)",
	},
	{
		"cl_movement_maxairspeed",
		0,
		"cl_movement_maxairspeed",
		"30",
		"how fast you can move while in the air (should match sv_maxairspeed)",
	},
	{
		"cl_movement_stopspeed",
		0,
		"cl_movement_stopspeed",
		"100",
		"speed below which you will be slowed rapidly to a stop rather than sliding endlessly (should match sv_stopspeed)",
	},
	{
		"cl_movement_friction",
		0,
		"cl_movement_friction",
		"4",
		"how fast you slow down (should match sv_friction)",
	},
	{
		"cl_movement_wallfriction",
		0,
		"cl_movement_wallfriction",
		"1",
		"how fast you slow down while sliding along a wall (should match sv_wallfriction)",
	},
	{
		"cl_movement_waterfriction",
		0,
		"cl_movement_waterfriction",
		"-1",
		"how fast you slow down (should match sv_waterfriction), if less than 0 the cl_movement_friction variable is used instead",
	},
	{
		"cl_movement_edgefriction",
		0,
		"cl_movement_edgefriction",
		"1",
		"how much to slow down when you may be about to fall off a ledge (should match edgefriction)",
	},
	{
		"cl_movement_stepheight",
		0,
		"cl_movement_stepheight",
		"18",
		"how tall a step you can step in one instant (should match sv_stepheight)",
	},
	{
		"cl_movement_accelerate",
		0,
		"cl_movement_accelerate",
		"10",
		"how fast you accelerate (should match sv_accelerate)",
	},
	{
		"cl_movement_airaccelerate",
		0,
		"cl_movement_airaccelerate",
		"-1",
		"how fast you accelerate while in the air (should match sv_airaccelerate), if less than 0 the cl_movement_accelerate variable is used instead",
	},
	{
		"cl_movement_wateraccelerate",
		0,
		"cl_movement_wateraccelerate",
		"-1",
		"how fast you accelerate while in water (should match sv_wateraccelerate), if less than 0 the cl_movement_accelerate variable is used instead",
	},
	{
		"cl_movement_jumpvelocity",
		0,
		"cl_movement_jumpvelocity",
		"270",
		"how fast you move upward when you begin a jump (should match the quakec code)",
	},
	{
		"cl_movement_airaccel_qw",
		0,
		"cl_movement_airaccel_qw",
		"1",
		"ratio of QW-style air control as opposed to simple acceleration (reduces speed gain when zigzagging) (should match sv_airaccel_qw); when < 0, the speed is clamped against the maximum allowed forward speed after the move",
	},
	{
		"cl_movement_airaccel_sideways_friction",
		0,
		"cl_movement_airaccel_sideways_friction",
		"0",
		"anti-sideways movement stabilization (should match sv_airaccel_sideways_friction); when < 0, only so much friction is applied that braking (by accelerating backwards) cannot be stronger",
	},
	{
		"cl_nopred",
		CVAR_SAVE,
		"cl_nopred",
		"0",
		"(QWSV only) disables player movement prediction when playing on QWSV servers (this setting is separate from cl_movement because player expectations are different when playing on DP vs QW servers)",
	},
	{ "in_pitch_min", 0, "in_pitch_min", "-90", "how far you can aim upward (quake used -70)" },
	{ "in_pitch_max", 0, "in_pitch_max", "90", "how far you can aim downward (quake used 80)" },
	{ "m_filter", CVAR_SAVE, "m_filter", "0", "smoothes mouse movement, less responsive but smoother aiming" },
	{
		"m_accelerate",
		CVAR_SAVE,
		"m_accelerate",
		"1",
		"linear mouse acceleration factor (set to 1 to disable the linear acceleration and use only the power acceleration; set to 0 to disable all acceleration)",
	},
	{
		"m_accelerate_minspeed",
		CVAR_SAVE,
		"m_accelerate_minspeed",
		"5000",
		"below this speed in px/s, no acceleration is done, with a linear slope between (applied only on linear acceleration)",
	},
	{
		"m_accelerate_maxspeed",
		CVAR_SAVE,
		"m_accelerate_maxspeed",
		"10000",
		"above this speed in px/s, full acceleration is done, with a linear slope between (applied only on linear acceleration)",
	},
	{
		"m_accelerate_filter",
		CVAR_SAVE,
		"m_accelerate_filter",
		"0",
		"linear mouse acceleration factor filtering lowpass constant in seconds (set to 0 for no filtering)",
	},
	{
		"m_accelerate_power_offset",
		CVAR_SAVE,
		"m_accelerate_power_offset",
		"0",
		"below this speed in px/ms, no power acceleration is done",
	},
	{
		"m_accelerate_power",
		CVAR_SAVE,
		"m_accelerate_power",
		"2",
		"acceleration power (must be above 1 to be useful)",
	},
	{
		"m_accelerate_power_senscap",
		CVAR_SAVE,
		"m_accelerate_power_senscap",
		"0",
		"maximum acceleration factor generated by power acceleration; use 0 for unbounded",
	},
	{
		"m_accelerate_power_strength",
		CVAR_SAVE,
		"m_accelerate_power_strength",
		"0",
		"strength of the power mouse acceleration effect",
	},
	{ "cl_netfps", CVAR_SAVE, "cl_netfps", "72", "how many input packets to send to server each second" },
	{
		"cl_netrepeatinput",
		CVAR_SAVE,
		"cl_netrepeatinput",
		"1",
		"how many packets in a row can be lost without movement issues when using cl_movement (technically how many input messages to repeat in each packet that have not yet been acknowledged by the server), only affects DP7 and later servers (Quake uses 0, QuakeWorld uses 2, and just for comparison Quake3 uses 1)",
	},
	{
		"cl_netimmediatebuttons",
		CVAR_SAVE,
		"cl_netimmediatebuttons",
		"1",
		"sends extra packets whenever your buttons change or an impulse is used (basically: whenever you click fire or change weapon)",
	},
	{
		"cl_nodelta",
		0,
		"cl_nodelta",
		"0",
		"disables delta compression of non-player entities in QW network protocol",
	},
	{
		"cl_csqc_generatemousemoveevents",
		0,
		"cl_csqc_generatemousemoveevents",
		"1",
		"enables calls to CSQC_InputEvent with type 2, for compliance with EXT_CSQC spec",
	},
} :: { { any } }

-- Cvar_RegisterVariable(&<var>) of a cl_input.c cvar_t (into host.cv)
function cl_input.reg(var: string)
	for _, d in cl_input.CVARS do
		if d[1] == var then
			lazy("cl_main").RegisterCvar(d)
			return
		end
	end
	error("cl_input: no cvar_t " .. var, 0)
end

-- ANGLEMOD(a) (mathlib.h): (((int) ((a) * (65536.0 / 360.0)) & 65535) * (360.0 / 65536))
local function ANGLEMOD(a: number): number
	return band(toint(a * (65536.0 / 360.0)), 65535) * (360.0 / 65536)
end

--[[
================
CL_AdjustAngles

Moves the local angle positions
================
]]
-- port: cl_input.c CL_AdjustAngles L477-518 @xonotic-v0.8.6
local function CL_AdjustAngles()
	local cl = client.cl
	local va = cl.viewangles
	local speed
	local up, down

	if band(cl_input.in_speed.state, 1) ~= 0 then
		speed = R(cl.realframetime * CV("cl_anglespeedkey").value)
	else
		speed = R(cl.realframetime)
	end

	local yawspeed, pitchspeed = CV("cl_yawspeed").value, CV("cl_pitchspeed").value
	if band(cl_input.in_strafe.state, 1) == 0 then
		va[YAW] = R(va[YAW] - R(R(speed * yawspeed) * CL_KeyState(cl_input.in_right)))
		va[YAW] = R(va[YAW] + R(R(speed * yawspeed) * CL_KeyState(cl_input.in_left)))
	end
	if band(cl_input.in_klook.state, 1) ~= 0 then
		hook("V_StopPitchDrift", "view.c")
		va[PITCH] = R(va[PITCH] - R(R(speed * pitchspeed) * CL_KeyState(cl_input.in_forward)))
		va[PITCH] = R(va[PITCH] + R(R(speed * pitchspeed) * CL_KeyState(cl_input.in_back)))
	end

	up = CL_KeyState(cl_input.in_lookup)
	down = CL_KeyState(cl_input.in_lookdown)

	va[PITCH] = R(va[PITCH] - R(R(speed * pitchspeed) * up))
	va[PITCH] = R(va[PITCH] + R(R(speed * pitchspeed) * down))

	if up ~= 0 or down ~= 0 then
		hook("V_StopPitchDrift", "view.c")
	end

	va[YAW] = R(ANGLEMOD(va[YAW]))
	va[PITCH] = R(ANGLEMOD(va[PITCH]))
	if va[YAW] >= 180 then
		va[YAW] = R(va[YAW] - 360)
	end
	if va[PITCH] >= 180 then
		va[PITCH] = R(va[PITCH] - 360)
	end
	-- TODO: honor serverinfo minpitch and maxpitch values in PROTOCOL_QUAKEWORLD
	-- TODO: honor proquake pq_fullpitch cvar when playing on proquake server (server stuffcmd's this to 0 usually)
	local pmin, pmax = CV("in_pitch_min").value, CV("in_pitch_max").value
	-- bound(in_pitch_min.value, cl.viewangles[PITCH], in_pitch_max.value)
	va[PITCH] = if va[PITCH] >= pmin then (if va[PITCH] < pmax then va[PITCH] else pmax) else pmin
	va[ROLL] = if va[ROLL] >= -180 then (if va[ROLL] < 180 then va[ROLL] else 180) else -180
end

cl_input.cl_ignoremousemoves = 2 -- int cl_ignoremousemoves (L520)

-- the statics of CL_Input
local old_mouse_x, old_mouse_y = 0, 0 -- static float
local averagespeed = 0 -- static float
local oldwindowmouse = { 0, 0 } -- static int[2]

--[[
================
CL_Input

Send the intended movement message to the server
================
]]
-- port: cl_input.c CL_Input L529-811 @xonotic-v0.8.6
function cl_input.CL_Input()
	local cl = client.cl
	local c = cl.cmd
	local va = cl.viewangles
	local mx, my
	local v_flipped = CVopt("v_flipped", 0) -- (view.c)

	-- clamp before the move to prevent starting with bad angles
	CL_AdjustAngles()

	if v_flipped.integer ~= 0 then
		va[YAW] = -va[YAW]
	end

	-- reset some of the command fields
	c.forwardmove = 0
	c.sidemove = 0
	c.upmove = 0

	local sidespeed, upspeed = CV("cl_sidespeed").value, CV("cl_upspeed").value
	local forwardspeed, backspeed = CV("cl_forwardspeed").value, CV("cl_backspeed").value
	-- get basic movement from keyboard
	if band(cl_input.in_strafe.state, 1) ~= 0 then
		c.sidemove = R(c.sidemove + R(sidespeed * CL_KeyState(cl_input.in_right)))
		c.sidemove = R(c.sidemove - R(sidespeed * CL_KeyState(cl_input.in_left)))
	end

	c.sidemove = R(c.sidemove + R(sidespeed * CL_KeyState(cl_input.in_moveright)))
	c.sidemove = R(c.sidemove - R(sidespeed * CL_KeyState(cl_input.in_moveleft)))

	c.upmove = R(c.upmove + R(upspeed * CL_KeyState(cl_input.in_up)))
	c.upmove = R(c.upmove - R(upspeed * CL_KeyState(cl_input.in_down)))

	if band(cl_input.in_klook.state, 1) == 0 then
		c.forwardmove = R(c.forwardmove + R(forwardspeed * CL_KeyState(cl_input.in_forward)))
		c.forwardmove = R(c.forwardmove - R(backspeed * CL_KeyState(cl_input.in_back)))
	end

	-- adjust for speed key
	if band(cl_input.in_speed.state, 1) ~= 0 then
		local k = CV("cl_movespeedkey").value
		c.forwardmove = R(c.forwardmove * k)
		c.sidemove = R(c.sidemove * k)
		c.upmove = R(c.upmove * k)
	end

	-- allow mice or other external controllers to add to the move
	hook("IN_Move", "vid_*.c")

	-- send mouse move to csqc
	if cl.csqc_loaded and CV("cl_csqc_generatemousemoveevents").integer ~= 0 then
		if cl.csqc_wantsmousemove then
			-- event type 3 is a DP_CSQC thing
			local wx, wy = toint(cl_input.in_windowmouse_x), toint(cl_input.in_windowmouse_y)
			if oldwindowmouse[1] ~= wx or oldwindowmouse[2] ~= wy then
				hook(
					"CL_VM_InputEvent",
					"csprogs.c",
					3,
					R(cl_input.in_windowmouse_x * CVopt("vid_conwidth", 0).value / cl_input.vid_width),
					R(cl_input.in_windowmouse_y * CVopt("vid_conheight", 0).value / cl_input.vid_height)
				)
				oldwindowmouse[1] = wx
				oldwindowmouse[2] = wy
			end
		else
			if cl_input.in_mouse_x ~= 0 or cl_input.in_mouse_y ~= 0 then
				hook("CL_VM_InputEvent", "csprogs.c", 2, cl_input.in_mouse_x, cl_input.in_mouse_y)
			end
		end
	end

	-- apply m_accelerate if it is on
	local m_accelerate = CV("m_accelerate").value
	if m_accelerate > 0 then
		local imx, imy = cl_input.in_mouse_x, cl_input.in_mouse_y
		local mouse_deltadist = R(math.sqrt(R(R(imx * imx) + R(imy * imy))))
		local speed = R(mouse_deltadist / cl.realframetime)
		local f, mi, ma
		local filter = CV("m_accelerate_filter").value
		if filter > 0 then
			local x = cl.realframetime / filter
			f = R(if x >= 0 then (if x < 1 then x else 1) else 0)
		else
			f = 1
		end
		averagespeed = R(R(speed * f) + R(averagespeed * R(1 - f)))

		-- Note: this check is technically unnecessary, as everything in here cancels out if it is zero.
		if m_accelerate ~= 1.0 then
			-- First do linear slope acceleration which was ripped "in
			-- spirit" from many classic mouse driver implementations.
			-- If m_accelerate.value == 1, this code does nothing at all.
			local minspeed, maxspeed = CV("m_accelerate_minspeed").value, CV("m_accelerate_maxspeed").value
			mi = if 1 > minspeed then 1 else minspeed -- max(1, m_accelerate_minspeed.value)
			local mi1 = R(minspeed + 1)
			ma = if mi1 > maxspeed then mi1 else maxspeed

			if averagespeed <= mi then
				f = 1
			elseif averagespeed >= ma then
				f = m_accelerate
			else
				f = averagespeed
				f = R(R(R(R(f - mi) / R(ma - mi)) * R(m_accelerate - 1)) + 1)
			end
			cl_input.in_mouse_x = R(cl_input.in_mouse_x * f)
			cl_input.in_mouse_y = R(cl_input.in_mouse_y * f)
		end

		-- Note: this check is technically unnecessary, as everything in here cancels out if it is zero.
		if CV("m_accelerate_power_strength").value ~= 0.0 then
			-- Then do Quake Live-style power acceleration (expf / logf: no float libm functions yet)
			notPorted("CL_Input m_accelerate_power acceleration (expf / logf, cl_input.c L637-677)")
		end
	end

	-- apply m_filter if it is on
	mx = cl_input.in_mouse_x
	my = cl_input.in_mouse_y
	if CV("m_filter").integer ~= 0 then
		cl_input.in_mouse_x = R(R(mx + old_mouse_x) * 0.5)
		cl_input.in_mouse_y = R(R(my + old_mouse_y) * 0.5)
	end
	old_mouse_x = mx
	old_mouse_y = my

	-- ignore a mouse move if mouse was activated/deactivated this frame
	if cl_input.cl_ignoremousemoves ~= 0 then
		cl_input.cl_ignoremousemoves -= 1
		cl_input.in_mouse_x = 0
		old_mouse_x = 0
		cl_input.in_mouse_y = 0
		old_mouse_y = 0
	end

	-- if not in menu, apply mouse move to viewangles/movement
	if
		cl_input.key_consoleactive == 0
		and cl_input.key_dest == key_game
		and not cl.csqc_wantsmousemove
		and CV("cl_prydoncursor").integer <= 0
	then
		local modulatedsensitivity = R(CV("sensitivity").value * cl.sensitivityscale)
		local imx, imy = cl_input.in_mouse_x, cl_input.in_mouse_y
		if band(cl_input.in_strafe.state, 1) ~= 0 then
			-- strafing mode, all looking is movement
			hook("V_StopPitchDrift", "view.c")
			c.sidemove = R(c.sidemove + R(R(CV("m_side").value * imx) * modulatedsensitivity))
			if lazy("cl_main").noclip_anglehack then
				c.upmove = R(c.upmove - R(R(CV("m_forward").value * imy) * modulatedsensitivity))
			else
				c.forwardmove = R(c.forwardmove - R(R(CV("m_forward").value * imy) * modulatedsensitivity))
			end
		elseif band(cl_input.in_mlook.state, 1) ~= 0 or CV("freelook").integer ~= 0 then
			-- mouselook, lookstrafe causes turning to become strafing
			hook("V_StopPitchDrift", "view.c")
			if CV("lookstrafe").integer ~= 0 then
				c.sidemove = R(c.sidemove + R(R(CV("m_side").value * imx) * modulatedsensitivity))
			else
				va[YAW] = R(va[YAW] - R(R(R(CV("m_yaw").value * imx) * modulatedsensitivity) * cl.viewzoom))
			end
			va[PITCH] = R(va[PITCH] + R(R(R(CV("m_pitch").value * imy) * modulatedsensitivity) * cl.viewzoom))
		else
			-- non-mouselook, yaw turning and forward/back movement
			va[YAW] = R(va[YAW] - R(R(R(CV("m_yaw").value * imx) * modulatedsensitivity) * cl.viewzoom))
			c.forwardmove = R(c.forwardmove - R(R(CV("m_forward").value * imy) * modulatedsensitivity))
		end
	else -- don't pitch drift when csqc is controlling the mouse
		-- mouse interacting with the scene, mostly stationary view
		hook("V_StopPitchDrift", "view.c")
		-- update prydon cursor
		c.cursor_screen[1] = R(cl_input.in_windowmouse_x * 2.0 / cl_input.vid_width - 1.0)
		c.cursor_screen[2] = R(cl_input.in_windowmouse_y * 2.0 / cl_input.vid_height - 1.0)
	end

	if v_flipped.integer ~= 0 then
		va[YAW] = -va[YAW]
		c.sidemove = -c.sidemove
	end

	-- clamp after the move to prevent rendering with bad angles
	CL_AdjustAngles()

	local clip = CV("cl_movecliptokeyboard").integer
	if clip ~= 0 then
		local f = 1 -- vec_t
		if band(cl_input.in_speed.state, 1) ~= 0 then
			f = R(f * CV("cl_movespeedkey").value)
		end
		if clip == 2 then
			-- digital direction, analog amount
			local wishvel_x, wishvel_y
			wishvel_x = math.abs(c.forwardmove)
			wishvel_y = math.abs(c.sidemove)
			if wishvel_x ~= 0 and wishvel_y ~= 0 and wishvel_x ~= wishvel_y then
				local wishspeed = R(math.sqrt(R(R(wishvel_x * wishvel_x) + R(wishvel_y * wishvel_y))))
				if wishvel_x >= R(2 * wishvel_y) then
					-- pure X motion
					if c.forwardmove > 0 then
						c.forwardmove = wishspeed
					else
						c.forwardmove = -wishspeed
					end
					c.sidemove = 0
				elseif wishvel_y >= R(2 * wishvel_x) then
					-- pure Y motion
					c.forwardmove = 0
					if c.sidemove > 0 then
						c.sidemove = wishspeed
					else
						c.sidemove = -wishspeed
					end
				else
					-- diagonal
					if c.forwardmove > 0 then
						c.forwardmove = R(0.70710678118654752440 * wishspeed)
					else
						c.forwardmove = R(-0.70710678118654752440 * wishspeed)
					end
					if c.sidemove > 0 then
						c.sidemove = R(0.70710678118654752440 * wishspeed)
					else
						c.sidemove = R(-0.70710678118654752440 * wishspeed)
					end
				end
			end
		elseif clip ~= 0 then
			-- digital direction, digital amount
			local sidespeed2, forwardspeed2, backspeed2 =
				CV("cl_sidespeed").value, CV("cl_forwardspeed").value, CV("cl_backspeed").value
			if c.sidemove >= R(sidespeed2 * f) * 0.5 then
				c.sidemove = R(sidespeed2 * f)
			elseif c.sidemove <= R(-sidespeed2 * f) * 0.5 then
				c.sidemove = R(-sidespeed2 * f)
			else
				c.sidemove = 0
			end
			if c.forwardmove >= R(forwardspeed2 * f) * 0.5 then
				c.forwardmove = R(forwardspeed2 * f)
			elseif c.forwardmove <= R(-backspeed2 * f) * 0.5 then
				c.forwardmove = R(-backspeed2 * f)
			else
				c.forwardmove = 0
			end
		end
	end
end

-- port: cl_input.c CL_UpdatePrydonCursor L815-863 @xonotic-v0.8.6
-- (the r_refdef.view matrix / frustum and CL_SelectTraceLine part: hooks.CL_UpdatePrydonCursor_View(cl.cmd))
local function CL_UpdatePrydonCursor()
	local c = client.cl.cmd
	local cs = c.cursor_screen

	if CV("cl_prydoncursor").integer <= 0 then
		cs[1], cs[2], cs[3] = 0, 0, 0
	end

	-- (the commented-out edge rotation of the C source is not code)
	cs[1] = if cs[1] >= -1 then (if cs[1] < 1 then cs[1] else 1) else -1
	cs[2] = if cs[2] >= -1 then (if cs[2] < 1 then cs[2] else 1) else -1
	cs[3] = 1

	-- calculate current view matrix, the direction vector of the cursor by the frustum slopes, and the trace from
	-- the view origin to the cursor (cursor_start / cursor_end / cursor_impact / cursor_normal / cursor_fraction /
	-- cursor_entitynumber)
	hook("CL_UpdatePrydonCursor_View", "cl_input.c r_refdef.view / CL_SelectTraceLine part", c)
end

-- port: cl_input.c CL_UpdateMoveVars L1523-1612 @xonotic-v0.8.6
function cl_input.CL_UpdateMoveVars()
	local cl = client.cl
	local cls = client.cls
	local statsf = client.statsf
	if cls.protocol == P.QUAKEWORLD then
		cl.moveflags = 0
	elseif cl.stats[240] ~= 0 then -- STAT_MOVEVARS_TICRATE
		cl.moveflags = cl.stats[STAT_MOVEFLAGS] % 4294967296 -- (unsigned int)
		cl.movevars_ticrate = statsf(240)
		cl.movevars_timescale = statsf(241)
		cl.movevars_gravity = statsf(242)
		cl.movevars_stopspeed = statsf(243)
		cl.movevars_maxspeed = statsf(244)
		cl.movevars_spectatormaxspeed = statsf(245)
		cl.movevars_accelerate = statsf(246)
		cl.movevars_airaccelerate = statsf(247)
		cl.movevars_wateraccelerate = statsf(248)
		cl.movevars_entgravity = statsf(249)
		cl.movevars_jumpvelocity = statsf(250)
		cl.movevars_edgefriction = statsf(251)
		cl.movevars_maxairspeed = statsf(252)
		cl.movevars_stepheight = statsf(253)
		cl.movevars_airaccel_qw = statsf(254)
		cl.movevars_airaccel_qw_stretchfactor = statsf(220)
		cl.movevars_airaccel_sideways_friction = statsf(255)
		cl.movevars_friction = statsf(238)
		cl.movevars_wallfriction = statsf(237)
		cl.movevars_waterfriction = statsf(239)
		cl.movevars_airstopaccelerate = statsf(231)
		cl.movevars_airstrafeaccelerate = statsf(232)
		cl.movevars_maxairstrafespeed = statsf(233)
		cl.movevars_airstrafeaccel_qw = statsf(223)
		cl.movevars_aircontrol = statsf(234)
		cl.movevars_aircontrol_power = statsf(224)
		cl.movevars_aircontrol_penalty = statsf(221)
		cl.movevars_warsowbunny_airforwardaccel = statsf(226)
		cl.movevars_warsowbunny_accel = statsf(227)
		cl.movevars_warsowbunny_topspeed = statsf(228)
		cl.movevars_warsowbunny_turnaccel = statsf(229)
		cl.movevars_warsowbunny_backtosideratio = statsf(230)
		cl.movevars_airspeedlimit_nonqw = statsf(222)
	else
		local slowmo = CV("slowmo").value
		local netfps = CV("cl_netfps").value
		cl.moveflags = 0
		-- bound(1.0f, cl_netfps.value, 1000.0f)
		local b = if netfps >= 1.0 then (if netfps < 1000.0 then netfps else 1000.0) else 1.0
		cl.movevars_ticrate = R((if cls.demoplayback then 1.0 else slowmo) / b)
		cl.movevars_timescale = if cls.demoplayback then 1.0 else slowmo
		cl.movevars_gravity = CV("sv_gravity").value
		cl.movevars_stopspeed = CV("cl_movement_stopspeed").value
		cl.movevars_maxspeed = CV("cl_movement_maxspeed").value
		cl.movevars_spectatormaxspeed = CV("cl_movement_maxspeed").value
		cl.movevars_accelerate = CV("cl_movement_accelerate").value
		cl.movevars_airaccelerate = if CV("cl_movement_airaccelerate").value < 0
			then CV("cl_movement_accelerate").value
			else CV("cl_movement_airaccelerate").value
		cl.movevars_wateraccelerate = if CV("cl_movement_wateraccelerate").value < 0
			then CV("cl_movement_accelerate").value
			else CV("cl_movement_wateraccelerate").value
		cl.movevars_friction = CV("cl_movement_friction").value
		cl.movevars_wallfriction = CV("cl_movement_wallfriction").value
		cl.movevars_waterfriction = if CV("cl_movement_waterfriction").value < 0
			then CV("cl_movement_friction").value
			else CV("cl_movement_waterfriction").value
		cl.movevars_entgravity = 1
		cl.movevars_jumpvelocity = CV("cl_movement_jumpvelocity").value
		cl.movevars_edgefriction = CV("cl_movement_edgefriction").value
		cl.movevars_maxairspeed = CV("cl_movement_maxairspeed").value
		cl.movevars_stepheight = CV("cl_movement_stepheight").value
		cl.movevars_airaccel_qw = CV("cl_movement_airaccel_qw").value
		cl.movevars_airaccel_qw_stretchfactor = 0
		cl.movevars_airaccel_sideways_friction = CV("cl_movement_airaccel_sideways_friction").value
		cl.movevars_airstopaccelerate = 0
		cl.movevars_airstrafeaccelerate = 0
		cl.movevars_maxairstrafespeed = 0
		cl.movevars_airstrafeaccel_qw = 0
		cl.movevars_aircontrol = 0
		cl.movevars_aircontrol_power = 2
		cl.movevars_aircontrol_penalty = 0
		cl.movevars_warsowbunny_airforwardaccel = 0
		cl.movevars_warsowbunny_accel = 0
		cl.movevars_warsowbunny_topspeed = 0
		cl.movevars_warsowbunny_turnaccel = 0
		cl.movevars_warsowbunny_backtosideratio = 0
		cl.movevars_airspeedlimit_nonqw = 0
	end

	if band(cl.moveflags, MOVEFLAG_VALID) == 0 then
		if cmd.gamemode == "GAME_NEXUIZ" then -- Legacy hack to work with old servers of Nexuiz.
			cl.moveflags = MOVEFLAG_Q2AIRACCELERATE
		end
	end

	if cl.movevars_aircontrol_power <= 0 then
		cl.movevars_aircontrol_power = 2 -- CPMA default
	end
end

-- CL_ClientMovement_Replay (cl_input.c L1635-1721): client-side movement prediction, NOT YET PORTED (hook)
function cl_input.CL_ClientMovement_Replay()
	hook("CL_ClientMovement_Replay", "cl_input.c prediction")
end

-- port: cl_input.c CL_NewFrameReceived L1765-1772 @xonotic-v0.8.6
function cl_input.CL_NewFrameReceived(num: number)
	local cl = client.cl
	local dne = cvar.Cvar_FindVar("developer_networkentities")
	if dne and dne.integer >= 10 then
		console.Con_Printf("recv: svc_entities %i\n", num)
	end
	cl.latestframenums[cl.latestframenumsposition] = num
	cl.latestsendnums[cl.latestframenumsposition] = cl.cmd.sequence
	cl.latestframenumsposition = (cl.latestframenumsposition + 1) % LATESTFRAMENUMS
end

-- (short)(x): the float -> int conversion, then the 16 bit truncation
local function toshort(x: number): number
	local v = band(toint(x), 0xFFFF)
	return if v >= 0x8000 then v - 0x10000 else v
end

local sendmovebuf = common.SZ_New(1024) -- unsigned char data[1024] (a stack array in C)
local BUTTONS = {
	"in_button9",
	"in_button10",
	"in_button11",
	"in_button12",
	"in_button13",
	"in_button14",
	"in_button15",
	"in_button16",
}

--[[
==============
CL_SendMove
==============
]]
-- port: cl_input.c CL_SendMove L1799-2207 @xonotic-v0.8.6
function cl_input.CL_SendMove()
	local cls = client.cls
	local cl = client.cl
	local realtime = prvm_edict.realtime
	local i, j
	local bits
	local maxusercmds
	local c
	local buf
	local packettime
	local msecdelta
	local quemove
	local important

	-- if playing a demo, do nothing
	if not cls.netcon then
		return
	end

	local cmdv = cl.cmd

	-- we don't que moves during a lag spike (potential network timeout)
	quemove = realtime - cl.last_received_message < CV("cl_movement_nettimeout").value

	-- we build up cl.cmd and then decide whether to send or not
	-- we store this into cl.movecmd[0] for prediction each frame even if we
	-- do not send, to make sure that prediction is instant
	cmdv.time = cl.time
	cmdv.sequence = cls.netcon.outgoing_unreliable_sequence

	-- set button bits
	-- LordHavoc: added 6 new buttons and use and chat buttons, and prydon cursor active button
	local I = cl_input :: any
	bits = 0
	if band(I.in_attack.state, 3) ~= 0 then
		bits = bor(bits, 1)
	end
	if band(I.in_jump.state, 3) ~= 0 then
		bits = bor(bits, 2)
	end
	if band(I.in_button3.state, 3) ~= 0 then
		bits = bor(bits, 4)
	end
	if band(I.in_button4.state, 3) ~= 0 then
		bits = bor(bits, 8)
	end
	if band(I.in_button5.state, 3) ~= 0 then
		bits = bor(bits, 16)
	end
	if band(I.in_button6.state, 3) ~= 0 then
		bits = bor(bits, 32)
	end
	if band(I.in_button7.state, 3) ~= 0 then
		bits = bor(bits, 64)
	end
	if band(I.in_button8.state, 3) ~= 0 then
		bits = bor(bits, 128)
	end
	if band(I.in_use.state, 3) ~= 0 then
		bits = bor(bits, 256)
	end
	if cl_input.key_dest ~= key_game or cl_input.key_consoleactive ~= 0 then
		bits = bor(bits, 512)
	end
	local prydon = CV("cl_prydoncursor").integer
	if prydon > 0 then
		bits = bor(bits, 1024)
	end
	for k = 1, 8 do
		if band(I[BUTTONS[k]].state, 3) ~= 0 then
			bits = bor(bits, bit32.lshift(2048, k - 1)) -- 2048 .. 262144
		end
	end
	-- button bits 19-31 unused currently
	-- rotate/zoom view serverside if PRYDON_CLIENTCURSOR cursor is at edge of screen
	if prydon > 0 then
		if cmdv.cursor_screen[1] <= -1 then
			bits = bor(bits, 8)
		end
		if cmdv.cursor_screen[1] >= 1 then
			bits = bor(bits, 16)
		end
		if cmdv.cursor_screen[2] <= -1 then
			bits = bor(bits, 32)
		end
		if cmdv.cursor_screen[2] >= 1 then
			bits = bor(bits, 64)
		end
	end

	-- set buttons and impulse
	cmdv.buttons = bits
	cmdv.impulse = cl_input.in_impulse

	-- set viewangles
	cmdv.viewangles[1], cmdv.viewangles[2], cmdv.viewangles[3] = cl.viewangles[1], cl.viewangles[2], cl.viewangles[3]

	msecdelta = toint(floor(cmdv.time * 1000) - floor(cl.movecmd[2].time * 1000))
	-- (unsigned char)bound(0, msecdelta, 255)
	cmdv.msec = band(if msecdelta >= 0 then (if msecdelta < 255 then msecdelta else 255) else 0, 255)
	-- ridiculous value rejection (matches qw)
	if cmdv.msec > 250 then
		cmdv.msec = 100
	end
	cmdv.frametime = cmdv.msec * (1.0 / 1000.0)

	if cls.protocol == P.QUAKEWORLD then
		-- quakeworld uses a different cvar with opposite meaning, for compatibility
		cmdv.predicted = CV("cl_nopred").integer == 0
	elseif cls.protocol == P.DARKPLACES6 or cls.protocol == P.DARKPLACES7 then
		cmdv.predicted = CV("cl_movement").integer ~= 0
	else
		cmdv.predicted = false
	end

	-- movement is set by input code (forwardmove/sidemove/upmove)
	-- always dump the first two moves, because they may contain leftover inputs from the last level
	if cmdv.sequence <= 2 then
		cmdv.forwardmove, cmdv.sidemove, cmdv.upmove, cmdv.impulse, cmdv.buttons = 0, 0, 0, 0, 0
	end

	cmdv.jump = band(cmdv.buttons, 2) ~= 0
	cmdv.crouch = false
	if cls.protocol == P.DARKPLACES6 or cls.protocol == P.DARKPLACES7 then
		-- FIXME: cl.cmd.buttons & 16 is +button5, Nexuiz/Xonotic specific
		cmdv.crouch = band(cmdv.buttons, 16) ~= 0
	end
	-- (QUAKEWORLD, QUAKE ... DARKPLACES5, UNKNOWN: no crouch)

	if quemove then
		client.usercmd_Copy(cl.movecmd[1], cmdv)
	end

	-- don't predict more than 200fps
	if realtime >= cl.lastpackettime + 0.005 then
		cl.movement_replay = true -- redo the prediction
	end

	-- now decide whether to actually send this move
	-- (otherwise it is only for prediction)

	-- don't send too often or else network connections can get clogged by a
	-- high renderer framerate
	local netfps = CV("cl_netfps").value
	packettime = 1.0 / (if netfps >= 1 then (if netfps < 1000 then netfps else 1000) else 1)
	if cl.movevars_timescale ~= 0 and cl.movevars_ticrate ~= 0 then
		local maxtic = R(cl.movevars_ticrate / cl.movevars_timescale)
		packettime = if packettime < maxtic then packettime else maxtic
	end

	-- do not send 0ms packets because they mess up physics
	if cmdv.msec == 0 and cl.time > cl.oldtime and (cls.protocol == P.QUAKEWORLD or cls.signon == SIGNONS) then
		return
	end
	-- always send if buttons changed or an impulse is pending
	-- even if it violates the rate limit!
	important = cmdv.impulse ~= 0
		or (CV("cl_netimmediatebuttons").integer ~= 0 and cmdv.buttons ~= cl.movecmd[2].buttons)
	-- don't send too often (cl_netfps)
	if not important and realtime < cl.lastpackettime + packettime then
		return
	end
	-- don't choke the connection with packets (obey rate limit)
	-- it is important that this check be last, because it adds a new
	-- frame to the shownetgraph output and any cancelation after this
	-- will produce a nasty spike-like look to the netgraph
	-- we also still send if it is important
	if not netconn.NetConn_CanSend(cls.netcon) and not important then
		return
	end
	-- try to round off the lastpackettime to a multiple of the packet interval
	-- (this causes it to emit packets at a steady beat)
	if packettime > 0 then
		cl.lastpackettime = floor(realtime / packettime) * packettime
	else
		cl.lastpackettime = realtime
	end

	buf = sendmovebuf
	buf.maxsize = 1024
	buf.cursize = 0

	-- send the movement message
	-- PROTOCOL_QUAKE        clc_move = 16 bytes total
	-- PROTOCOL_QUAKEDP      clc_move = 16 bytes total
	-- PROTOCOL_NEHAHRAMOVIE clc_move = 16 bytes total
	-- PROTOCOL_DARKPLACES1  clc_move = 19 bytes total
	-- PROTOCOL_DARKPLACES2  clc_move = 25 bytes total
	-- PROTOCOL_DARKPLACES3  clc_move = 25 bytes total
	-- PROTOCOL_DARKPLACES4  clc_move = 19 bytes total
	-- PROTOCOL_DARKPLACES5  clc_move = 19 bytes total
	-- PROTOCOL_DARKPLACES6  clc_move = 52 bytes total
	-- PROTOCOL_DARKPLACES7  clc_move = 56 bytes total per move (can be up to 16 moves)
	-- PROTOCOL_QUAKEWORLD   clc_move = 34 bytes total (typically, but can reach 43 bytes, or even 49 bytes with roll)

	-- set prydon cursor info
	CL_UpdatePrydonCursor()

	local proto = cls.protocol
	if proto == P.QUAKEWORLD or cls.signon == SIGNONS then
		if proto == P.QUAKEWORLD then
			notPorted("CL_SendMove QuakeWorld qw_clc_move (QW_MSG_WriteDeltaUsercmd, cl_input.c L1984-2013)")
		elseif
			proto == P.QUAKE
			or proto == P.QUAKEDP
			or proto == P.NEHAHRAMOVIE
			or proto == P.NEHAHRABJP
			or proto == P.NEHAHRABJP2
			or proto == P.NEHAHRABJP3
		then
			-- 5 bytes
			common.MSG_WriteByte(buf, clc_move)
			common.MSG_WriteFloat(buf, cmdv.time) -- last server packet time
			-- 3 bytes (6 bytes in proquake)
			if cls.proquake_servermod == 1 then -- MOD_PROQUAKE
				for k = 1, 3 do
					common.MSG_WriteAngle16i(buf, cmdv.viewangles[k])
				end
			else
				for k = 1, 3 do
					common.MSG_WriteAngle8i(buf, cmdv.viewangles[k])
				end
			end
			-- 6 bytes
			common.MSG_WriteCoord16i(buf, cmdv.forwardmove)
			common.MSG_WriteCoord16i(buf, cmdv.sidemove)
			common.MSG_WriteCoord16i(buf, cmdv.upmove)
			-- 2 bytes
			common.MSG_WriteByte(buf, cmdv.buttons)
			common.MSG_WriteByte(buf, cmdv.impulse)
		elseif proto == P.DARKPLACES2 or proto == P.DARKPLACES3 then
			-- 5 bytes
			common.MSG_WriteByte(buf, clc_move)
			common.MSG_WriteFloat(buf, cmdv.time) -- last server packet time
			-- 12 bytes
			for k = 1, 3 do
				common.MSG_WriteAngle32f(buf, cmdv.viewangles[k])
			end
			-- 6 bytes
			common.MSG_WriteCoord16i(buf, cmdv.forwardmove)
			common.MSG_WriteCoord16i(buf, cmdv.sidemove)
			common.MSG_WriteCoord16i(buf, cmdv.upmove)
			-- 2 bytes
			common.MSG_WriteByte(buf, cmdv.buttons)
			common.MSG_WriteByte(buf, cmdv.impulse)
		elseif
			proto == P.DARKPLACES1
			or proto == P.DARKPLACES4
			or proto == P.DARKPLACES5
			or proto == P.DARKPLACES6
			or proto == P.DARKPLACES7
		then
			if proto == P.DARKPLACES1 or proto == P.DARKPLACES4 or proto == P.DARKPLACES5 then
				-- 5 bytes
				common.MSG_WriteByte(buf, clc_move)
				common.MSG_WriteFloat(buf, cmdv.time) -- last server packet time
				-- 6 bytes
				for k = 1, 3 do
					common.MSG_WriteAngle16i(buf, cmdv.viewangles[k])
				end
				-- 6 bytes
				common.MSG_WriteCoord16i(buf, cmdv.forwardmove)
				common.MSG_WriteCoord16i(buf, cmdv.sidemove)
				common.MSG_WriteCoord16i(buf, cmdv.upmove)
				-- 2 bytes
				common.MSG_WriteByte(buf, cmdv.buttons)
				common.MSG_WriteByte(buf, cmdv.impulse)
				-- engine quirk kept: no break in C, DARKPLACES1 / 4 / 5 fall through into the DP6 / DP7 case
			end
			-- set the maxusercmds variable to limit how many should be sent
			local nri1 = CV("cl_netrepeatinput").integer + 1
			local lim = if 3 < CL_MAX_USERCMDS then 3 else CL_MAX_USERCMDS -- min(3, CL_MAX_USERCMDS)
			maxusercmds = if nri1 >= 1 then (if nri1 < lim then nri1 else lim) else 1
			-- when movement prediction is off, there's not much point in repeating old input as it will just be ignored
			if not cmdv.predicted then
				maxusercmds = 1
			end

			-- send the latest moves in order, the old ones will be
			-- ignored by the server harmlessly, however if the previous
			-- packets were lost these moves will be used
			--
			-- this reduces packet loss impact on gameplay.
			j = 0
			local ci = maxusercmds - 1 -- cmd = &cl.movecmd[maxusercmds-1]
			while j < maxusercmds do
				c = cl.movecmd[ci + 1]
				-- don't repeat any stale moves
				if not (c.sequence ~= 0 and c.sequence < cls.servermovesequence) then
					-- 5/9 bytes
					common.MSG_WriteByte(buf, clc_move)
					if proto ~= P.DARKPLACES6 then
						common.MSG_WriteLong(buf, if c.predicted then c.sequence else 0)
					end
					common.MSG_WriteFloat(buf, c.time) -- last server packet time
					-- 6 bytes
					for k = 1, 3 do
						common.MSG_WriteAngle16i(buf, c.viewangles[k])
					end
					-- 6 bytes
					common.MSG_WriteCoord16i(buf, c.forwardmove)
					common.MSG_WriteCoord16i(buf, c.sidemove)
					common.MSG_WriteCoord16i(buf, c.upmove)
					-- 5 bytes
					common.MSG_WriteLong(buf, c.buttons)
					common.MSG_WriteByte(buf, c.impulse)
					-- PRYDON_CLIENTCURSOR
					-- 30 bytes
					common.MSG_WriteShort(buf, toshort(R(c.cursor_screen[1] * 32767.0)))
					common.MSG_WriteShort(buf, toshort(R(c.cursor_screen[2] * 32767.0)))
					common.MSG_WriteFloat(buf, c.cursor_start[1])
					common.MSG_WriteFloat(buf, c.cursor_start[2])
					common.MSG_WriteFloat(buf, c.cursor_start[3])
					common.MSG_WriteFloat(buf, c.cursor_impact[1])
					common.MSG_WriteFloat(buf, c.cursor_impact[2])
					common.MSG_WriteFloat(buf, c.cursor_impact[3])
					common.MSG_WriteShort(buf, c.cursor_entitynumber)
				end
				j += 1
				ci -= 1
			end
		end
		-- (PROTOCOL_UNKNOWN: nothing)
	end

	if cls.protocol ~= P.QUAKEWORLD and buf.cursize ~= 0 then
		-- ack entity frame numbers received since the last input was sent
		-- (redundent to improve handling of client->server packet loss)
		-- if cl_netrepeatinput is 1 and client framerate matches server
		-- framerate, this is 10 bytes, if client framerate is lower this
		-- will be more...
		local oldsequence = cmdv.sequence
		local nri1 = CV("cl_netrepeatinput").integer + 1
		local delta = if nri1 >= 1 then (if nri1 < 3 then nri1 else 3) else 1
		if oldsequence > delta then
			oldsequence = oldsequence - delta
		else
			oldsequence = 1
		end
		local dne = cvar.Cvar_FindVar("developer_networkentities")
		i = 0
		while i < LATESTFRAMENUMS do
			j = (cl.latestframenumsposition + i) % LATESTFRAMENUMS
			if cl.latestsendnums[j] >= oldsequence then
				if dne and dne.integer >= 10 then
					console.Con_Printf("send clc_ackframe %i\n", cl.latestframenums[j])
				end
				common.MSG_WriteByte(buf, clc_ackframe)
				common.MSG_WriteLong(buf, cl.latestframenums[j])
			end
			i += 1
		end
	end

	-- PROTOCOL_DARKPLACES6 = 67 bytes per packet
	-- PROTOCOL_DARKPLACES7 = 71 bytes per packet

	-- acknowledge any recently received data blocks
	i = 0
	while i < CL_MAX_DOWNLOADACKS and (cls.dp_downloadack[i].start ~= 0 or cls.dp_downloadack[i].size ~= 0) do
		common.MSG_WriteByte(buf, clc_ackdownloaddata)
		common.MSG_WriteLong(buf, cls.dp_downloadack[i].start)
		common.MSG_WriteShort(buf, cls.dp_downloadack[i].size)
		cls.dp_downloadack[i].start = 0
		cls.dp_downloadack[i].size = 0
		i += 1
	end

	-- send the reliable message (forwarded commands) if there is one
	if buf.cursize ~= 0 or cls.netcon.message.cursize ~= 0 then
		local rate = 20 * (buf.cursize + 40)
		local cl_rate = CV("cl_rate").integer
		netconn.NetConn_SendUnreliableMessage(
			cls.netcon,
			buf,
			cls.protocol,
			if rate > cl_rate then rate else cl_rate,
			CV("cl_rate_burstsize").integer,
			false
		)
	end

	if quemove then
		-- update the cl.movecmd array which holds the most recent moves,
		-- because we now need a new slot for the next input
		i = CL_MAX_USERCMDS - 1
		while i >= 1 do
			client.usercmd_Copy(cl.movecmd[i + 1], cl.movecmd[i])
			i -= 1
		end
		cl.movecmd[1].msec = 0
		cl.movecmd[1].frametime = 0
	end

	-- clear button 'click' states
	local CLICK = bnot(2)
	I.in_attack.state = band(I.in_attack.state, CLICK)
	I.in_jump.state = band(I.in_jump.state, CLICK)
	for k = 3, 8 do
		local b = I["in_button" .. k]
		b.state = band(b.state, CLICK)
	end
	I.in_use.state = band(I.in_use.state, CLICK)
	for k = 1, 8 do
		local b = I[BUTTONS[k]]
		b.state = band(b.state, CLICK)
	end
	-- clear impulse
	cl_input.in_impulse = 0

	if cls.netcon.message.overflowed then
		console.Con_Print("CL_SendMove: lost server connection\n")
		lazy("cl_main").CL_Disconnect()
		-- SV_LockThreadMutex(); Host_ShutdownServer(); SV_UnlockThreadMutex();
		notPorted("Host_ShutdownServer (host.c) in CL_SendMove")
	end
end

-- the key button commands of CL_InitInput (KeyDown / KeyUp on the kbutton_t): not ported, stubs
local function stub(name: string): () -> ()
	return function()
		notPorted("command " .. name)
	end
end

-- port: cl_input.c CL_InitInput L2214-2332 @xonotic-v0.8.6
function cl_input.CL_InitInput()
	local AddCommand = cmd.Cmd_AddCommand
	local commands = {
		{ "+moveup", "swim upward" },
		{ "-moveup", "stop swimming upward" },
		{ "+movedown", "swim downward" },
		{ "-movedown", "stop swimming downward" },
		{ "+left", "turn left" },
		{ "-left", "stop turning left" },
		{ "+right", "turn right" },
		{ "-right", "stop turning right" },
		{ "+forward", "move forward" },
		{ "-forward", "stop moving forward" },
		{ "+back", "move backward" },
		{ "-back", "stop moving backward" },
		{ "+lookup", "look upward" },
		{ "-lookup", "stop looking upward" },
		{ "+lookdown", "look downward" },
		{ "-lookdown", "stop looking downward" },
		{ "+strafe", "activate strafing mode (move instead of turn)" },
		{ "-strafe", "deactivate strafing mode" },
		{ "+moveleft", "strafe left" },
		{ "-moveleft", "stop strafing left" },
		{ "+moveright", "strafe right" },
		{ "-moveright", "stop strafing right" },
		{ "+speed", "activate run mode (faster movement and turning)" },
		{ "-speed", "deactivate run mode" },
		{ "+attack", "begin firing" },
		{ "-attack", "stop firing" },
		{ "+jump", "jump" },
		{ "-jump", "end jump (so you can jump again)" },
		{ "impulse", "send an impulse number to server (select weapon, use item, etc)" },
		{ "+klook", "activate keyboard looking mode, do not recenter view" },
		{ "-klook", "deactivate keyboard looking mode" },
		{ "+mlook", "activate mouse looking mode, do not recenter view" },
		{ "-mlook", "deactivate mouse looking mode" },
		-- LordHavoc: added use button
		{ "+use", "use something (may be used by some mods)" },
		{ "-use", "stop using something" },
	}
	for _, c in commands do
		AddCommand(c[1], stub(c[1]), c[2])
	end
	-- LordHavoc: added 6 new buttons
	for k = 3, 16 do
		AddCommand("+button" .. k, stub("+button" .. k), "activate button" .. k .. " (behavior depends on mod)")
		AddCommand("-button" .. k, stub("-button" .. k), "deactivate button" .. k)
	end

	-- LordHavoc: added bestweapon command
	AddCommand(
		"bestweapon",
		stub("bestweapon"),
		"send an impulse number to server to select the first usable weapon out of several (example: 8 7 6 5 4 3 2 1)"
	)
	AddCommand(
		"register_bestweapon",
		stub("register_bestweapon"),
		"(for QC usage only) change weapon parameters to be used by bestweapon; stuffcmd this in ClientConnect"
	)

	cl_input.reg("cl_movecliptokeyboard")
	cl_input.reg("cl_movement")
	cl_input.reg("cl_movement_replay")
	cl_input.reg("cl_movement_nettimeout")
	cl_input.reg("cl_movement_minping")
	cl_input.reg("cl_movement_track_canjump")
	cl_input.reg("cl_movement_maxspeed")
	cl_input.reg("cl_movement_maxairspeed")
	cl_input.reg("cl_movement_stopspeed")
	cl_input.reg("cl_movement_friction")
	cl_input.reg("cl_movement_wallfriction")
	cl_input.reg("cl_movement_waterfriction")
	cl_input.reg("cl_movement_edgefriction")
	cl_input.reg("cl_movement_stepheight")
	cl_input.reg("cl_movement_accelerate")
	cl_input.reg("cl_movement_airaccelerate")
	cl_input.reg("cl_movement_wateraccelerate")
	cl_input.reg("cl_movement_jumpvelocity")
	cl_input.reg("cl_movement_airaccel_qw")
	cl_input.reg("cl_movement_airaccel_sideways_friction")
	cl_input.reg("cl_nopred")

	cl_input.reg("in_pitch_min")
	cl_input.reg("in_pitch_max")
	cl_input.reg("m_filter")
	cl_input.reg("m_accelerate")
	cl_input.reg("m_accelerate_minspeed")
	cl_input.reg("m_accelerate_maxspeed")
	cl_input.reg("m_accelerate_filter")
	cl_input.reg("m_accelerate_power")
	cl_input.reg("m_accelerate_power_offset")
	cl_input.reg("m_accelerate_power_senscap")
	cl_input.reg("m_accelerate_power_strength")

	cl_input.reg("cl_netfps")
	cl_input.reg("cl_netrepeatinput")
	cl_input.reg("cl_netimmediatebuttons")

	cl_input.reg("cl_nodelta")

	cl_input.reg("cl_csqc_generatemousemoveevents")
end

-- the zeroed statics of a fresh process (tests)
function cl_input.reset_state()
	old_mouse_x, old_mouse_y, averagespeed = 0, 0, 0
	oldwindowmouse[1], oldwindowmouse[2] = 0, 0
	cl_input.cl_ignoremousemoves = 2
	cl_input.in_impulse = 0
	cl_input.in_mouse_x, cl_input.in_mouse_y = 0, 0
	cl_input.in_windowmouse_x, cl_input.in_windowmouse_y = 0, 0
	cl_input.key_dest, cl_input.key_consoleactive = key_game, 0
	for _, k in
		{
			"in_mlook",
			"in_klook",
			"in_left",
			"in_right",
			"in_forward",
			"in_back",
			"in_lookup",
			"in_lookdown",
			"in_moveleft",
			"in_moveright",
			"in_strafe",
			"in_speed",
			"in_jump",
			"in_attack",
			"in_use",
			"in_up",
			"in_down",
		}
	do
		(cl_input :: any)[k] = kbutton()
	end
	for k = 3, 16 do
		(cl_input :: any)["in_button" .. k] = kbutton()
	end
end

return cl_input
