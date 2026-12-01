--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces cl_input.c; GPLv2 or later, see engine/cvar.luau)
]]
--[[
	Port of cl_input.c @xonotic-v0.8.6, the part the connection needs: the button states (kbutton_t), the key
	button console commands (KeyDown / KeyUp with the two-key tracking, every IN_*Down / IN_*Up, IN_Impulse),
	the bestweapon table (in_bestweapon_info, IN_BestWeapon_Register / _ResetData / _Register_f, IN_BestWeapon;
	IN_CycleWeapon is `#if 0` in C: ported, not registered), in_impulse, CL_KeyState, the cvars,
	CL_AdjustAngles, CL_Input, CL_UpdatePrydonCursor (the cursor part; the view / trace part through a hook),
	CL_UpdateMoveVars, CL_NewFrameReceived, CL_SendMove (every NQ / DarkPlaces layout, the DP7 one with its
	repeated moves, sequence / ack handling, cl.movecmd history, the cl_netfps / cl_netimmediatebuttons /
	NetConn_CanSend rate limits, clc_ackframe, clc_ackdownloaddata) and CL_InitInput.
	Input: keys.c (engine/keys.luau) runs the bound commands (+forward 119, ...); IN_Move is engine/vid_shared.luau's
	(the vid_sdl.c logic over the platform's mouse / joystick). The mouse globals of vid_shared.c live here
	(cl_input.in_mouse_x / in_mouse_y / in_windowmouse_x / in_windowmouse_y; vid_width / vid_height,
	vid_conwidth / vid_conheight). keys.c's key_dest / key_consoleactive are engine/keys.luau's: cl_input.key_dest /
	cl_input.key_consoleactive read and write them there (a metatable, for the modules that use these names).
	cl_input.hooks (nil = log NOT YET PORTED once): V_StopPitchDrift / V_StartPitchDrift (view.c), CL_VM_InputEvent
	(csprogs.c), CL_UpdatePrydonCursor_View (the r_refdef.view matrix / frustum and CL_SelectTraceLine part of
	CL_UpdatePrydonCursor, given cl.cmd).
	The client movement prediction (cl_clientmovement_state_t, CL_ClientMovement_Unstick / UpdateStatus / Move /
	Physics_Swim / CL_IsMoveInDirection / CL_GeomLerp / Physics_CPM_PM_Aircontrol / Physics_AdjustAirAccelQW /
	Physics_PM_Accelerate / Physics_PM_AirAccelerate / Physics_Walk / PlayerMove / PlayerMove_Frame / Replay) is
	ported whole and proven bit-exact against the C (tests/unit/clmove_ref.test.luau, tools/testgen/clmove_vectors.c).
	NOT YET PORTED (hooks, log when reached):
	CL_RotateMoves (VM_CL_RotateMoves, csqc), QW_MSG_WriteDeltaUsercmd and the QuakeWorld branch of CL_SendMove,
	the m_accelerate_power (expf / logf) branch of CL_Input.
	State: engine/client.luau (cls, cl).
]]
local client = require("./client")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local cmd = require("./cmd")
local keys = require("./keys")
local libc = require("./_port/libc")
local libm = require("./_port/libm")
local mathlib = require("./mathlib")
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

-- vid_shared.c globals the input code reads (set by IN_Move, engine/vid_shared.luau)
cl_input.in_mouse_x, cl_input.in_mouse_y = 0, 0 -- float in_mouse_x, in_mouse_y
cl_input.in_windowmouse_x, cl_input.in_windowmouse_y = 0, 0 -- float in_windowmouse_x, in_windowmouse_y
cl_input.vid_width, cl_input.vid_height = 0, 0 -- vid.width, vid.height
-- keys.c's key_dest / key_consoleactive: engine/keys.luau's (cl_input.key_dest forwards there, see the end)

-- the kbutton_t of a button by its C variable name (cl_input.<name>: reset_state replaces the tables)
local function KB(name: string): any
	return (cl_input :: any)[name]
end

-- port: cl_input.c KeyDown L65-92 @xonotic-v0.8.6
local function KeyDown(b: any)
	local k
	local c

	c = cmd.Cmd_Argv(1)
	if c ~= "" then
		k = libc.atoi(c)
	else
		k = -1 -- typed manually at the console for continuous down
	end

	if k == b.down[1] or k == b.down[2] then
		return -- repeating key
	end

	if b.down[1] == 0 then
		b.down[1] = k
	elseif b.down[2] == 0 then
		b.down[2] = k
	else
		console.Con_Print("Three keys down for a button!\n")
		return
	end

	if band(b.state, 1) ~= 0 then
		return -- still down
	end
	b.state = bor(b.state, 1 + 2) -- down + impulse down
end

-- port: cl_input.c KeyUp L94-122 @xonotic-v0.8.6
local function KeyUp(b: any)
	local k
	local c

	c = cmd.Cmd_Argv(1)
	if c ~= "" then
		k = libc.atoi(c)
	else -- typed manually at the console, assume for unsticking, so clear all
		b.down[1], b.down[2] = 0, 0
		b.state = 4 -- impulse up
		return
	end

	if b.down[1] == k then
		b.down[1] = 0
	elseif b.down[2] == k then
		b.down[2] = 0
	else
		return -- key up without coresponding down (menu pass through)
	end
	if b.down[1] ~= 0 or b.down[2] ~= 0 then
		return -- some other key is still holding it down
	end

	if band(b.state, 1) == 0 then
		return -- still up (this should not happen)
	end
	b.state = band(b.state, bnot(1)) -- now up
	b.state = bor(b.state, 4) -- impulse up
end
cl_input.KeyDown, cl_input.KeyUp = KeyDown, KeyUp

-- port: cl_input.c L124 IN_KLookDown (a one-line C function) @xonotic-v0.8.6
local function IN_KLookDown()
	KeyDown(KB("in_klook"))
end
-- port: cl_input.c L125 IN_KLookUp (a one-line C function) @xonotic-v0.8.6
local function IN_KLookUp()
	KeyUp(KB("in_klook"))
end
-- port: cl_input.c L126 IN_MLookDown (a one-line C function) @xonotic-v0.8.6
local function IN_MLookDown()
	KeyDown(KB("in_mlook"))
end
-- port: cl_input.c IN_MLookUp L127-132 @xonotic-v0.8.6
local function IN_MLookUp()
	KeyUp(KB("in_mlook"))
	if band(KB("in_mlook").state, 1) == 0 and CV("lookspring").value ~= 0 then
		hook("V_StartPitchDrift", "view.c")
	end
end
-- the IN_*Down / IN_*Up pairs of cl_input.c L133-197 (one KeyDown / KeyUp each): { C down name, C up name,
-- kbutton_t }
local BUTTONFUNCS = {
	{ "IN_UpDown", "IN_UpUp", "in_up" },
	{ "IN_DownDown", "IN_DownUp", "in_down" },
	{ "IN_LeftDown", "IN_LeftUp", "in_left" },
	{ "IN_RightDown", "IN_RightUp", "in_right" },
	{ "IN_ForwardDown", "IN_ForwardUp", "in_forward" },
	{ "IN_BackDown", "IN_BackUp", "in_back" },
	{ "IN_LookupDown", "IN_LookupUp", "in_lookup" },
	{ "IN_LookdownDown", "IN_LookdownUp", "in_lookdown" },
	{ "IN_MoveleftDown", "IN_MoveleftUp", "in_moveleft" },
	{ "IN_MoverightDown", "IN_MoverightUp", "in_moveright" },
	{ "IN_SpeedDown", "IN_SpeedUp", "in_speed" },
	{ "IN_StrafeDown", "IN_StrafeUp", "in_strafe" },
	{ "IN_AttackDown", "IN_AttackUp", "in_attack" },
	{ "IN_UseDown", "IN_UseUp", "in_use" },
	{ "IN_Button3Down", "IN_Button3Up", "in_button3" },
	{ "IN_Button4Down", "IN_Button4Up", "in_button4" },
	{ "IN_Button5Down", "IN_Button5Up", "in_button5" },
	{ "IN_Button6Down", "IN_Button6Up", "in_button6" },
	{ "IN_Button7Down", "IN_Button7Up", "in_button7" },
	{ "IN_Button8Down", "IN_Button8Up", "in_button8" },
	{ "IN_Button9Down", "IN_Button9Up", "in_button9" },
	{ "IN_Button10Down", "IN_Button10Up", "in_button10" },
	{ "IN_Button11Down", "IN_Button11Up", "in_button11" },
	{ "IN_Button12Down", "IN_Button12Up", "in_button12" },
	{ "IN_Button13Down", "IN_Button13Up", "in_button13" },
	{ "IN_Button14Down", "IN_Button14Up", "in_button14" },
	{ "IN_Button15Down", "IN_Button15Up", "in_button15" },
	{ "IN_Button16Down", "IN_Button16Up", "in_button16" },
	{ "IN_JumpDown", "IN_JumpUp", "in_jump" },
}
local IN: { [string]: () -> () } = {
	IN_KLookDown = IN_KLookDown,
	IN_KLookUp = IN_KLookUp,
	IN_MLookDown = IN_MLookDown,
	IN_MLookUp = IN_MLookUp,
}
for _, f in BUTTONFUNCS do
	local name = f[3]
	-- port: cl_input.c L141 IN_ForwardDown (a one-line C function) @xonotic-v0.8.6 (and every other static void IN_<x>Down (void) {KeyDown(&in_<x>);})
	IN[f[1]] = function()
		KeyDown(KB(name))
	end
	-- port: cl_input.c L142 IN_ForwardUp (a one-line C function) @xonotic-v0.8.6 (and every other static void IN_<x>Up (void) {KeyUp(&in_<x>);})
	IN[f[2]] = function()
		KeyUp(KB(name))
	end
end

-- port: cl_input.c L199 IN_Impulse (a one-line C function) @xonotic-v0.8.6
local function IN_Impulse()
	cl_input.in_impulse = libc.atoi(cmd.Cmd_Argv(1))
end
IN.IN_Impulse = IN_Impulse
cl_input.IN = IN

-- input.h / quakedef.h
local IN_BESTWEAPON_MAX = 32
local STAT_SHELLS, STAT_NAILS, STAT_ROCKETS, STAT_CELLS, STAT_ACTIVEWEAPON, STAT_ITEMS = 6, 7, 8, 9, 10, 15
local IT_SHOTGUN, IT_SUPER_SHOTGUN, IT_NAILGUN, IT_SUPER_NAILGUN = 1, 2, 4, 8
local IT_GRENADE_LAUNCHER, IT_ROCKET_LAUNCHER, IT_LIGHTNING, IT_AXE = 16, 32, 64, 4096
local HIT_MJOLNIR, HIT_LASER_CANNON = bit32.lshift(1, 7), bit32.lshift(1, 23)

-- in_bestweapon_info_t in_bestweapon_info[IN_BESTWEAPON_MAX] (L201): [0..31] = { name, impulse,
-- activeweaponcode, weaponbit, ammostat, ammomin }
local function zeroinfo(): any
	local t = {}
	for i = 0, IN_BESTWEAPON_MAX - 1 do
		t[i] = { name = "", impulse = 0, activeweaponcode = 0, weaponbit = 0, ammostat = 0, ammomin = 0 }
	end
	return t
end
cl_input.in_bestweapon_info = zeroinfo()

-- port: cl_input.c IN_BestWeapon_Register L203-224 @xonotic-v0.8.6
local function IN_BestWeapon_Register(
	name: string,
	impulse: number,
	weaponbit: number,
	activeweaponcode: number,
	ammostat: number,
	ammomin: number
)
	local info = cl_input.in_bestweapon_info
	local i = 0
	while i < IN_BESTWEAPON_MAX and info[i].impulse ~= 0 do
		if info[i].impulse == impulse then
			break
		end
		i += 1
	end
	if i >= IN_BESTWEAPON_MAX then
		console.Con_Printf("no slot left for weapon definition; increase IN_BESTWEAPON_MAX\n")
		return -- sorry
	end
	info[i].name = string.sub(libc.cstr(name), 1, 31) -- strlcpy(name, sizeof(char[32]))
	info[i].impulse = impulse
	if weaponbit ~= -1 then
		info[i].weaponbit = weaponbit
	end
	if activeweaponcode ~= -1 then
		info[i].activeweaponcode = activeweaponcode
	end
	if ammostat ~= -1 then
		info[i].ammostat = ammostat
	end
	if ammomin ~= -1 then
		info[i].ammomin = ammomin
	end
end
cl_input.IN_BestWeapon_Register = IN_BestWeapon_Register

-- port: cl_input.c IN_BestWeapon_ResetData L226-242 @xonotic-v0.8.6
function cl_input.IN_BestWeapon_ResetData()
	cl_input.in_bestweapon_info = zeroinfo()
	IN_BestWeapon_Register("1", 1, IT_AXE, IT_AXE, STAT_SHELLS, 0)
	IN_BestWeapon_Register("2", 2, IT_SHOTGUN, IT_SHOTGUN, STAT_SHELLS, 1)
	IN_BestWeapon_Register("3", 3, IT_SUPER_SHOTGUN, IT_SUPER_SHOTGUN, STAT_SHELLS, 1)
	IN_BestWeapon_Register("4", 4, IT_NAILGUN, IT_NAILGUN, STAT_NAILS, 1)
	IN_BestWeapon_Register("5", 5, IT_SUPER_NAILGUN, IT_SUPER_NAILGUN, STAT_NAILS, 1)
	IN_BestWeapon_Register("6", 6, IT_GRENADE_LAUNCHER, IT_GRENADE_LAUNCHER, STAT_ROCKETS, 1)
	IN_BestWeapon_Register("7", 7, IT_ROCKET_LAUNCHER, IT_ROCKET_LAUNCHER, STAT_ROCKETS, 1)
	IN_BestWeapon_Register("8", 8, IT_LIGHTNING, IT_LIGHTNING, STAT_CELLS, 1)
	IN_BestWeapon_Register("9", 9, 128, 128, STAT_CELLS, 1) -- generic energy weapon for mods
	IN_BestWeapon_Register("p", 209, 128, 128, STAT_CELLS, 1) -- dpmod plasma gun
	IN_BestWeapon_Register("w", 210, 8388608, 8388608, STAT_CELLS, 1) -- dpmod plasma wave cannon
	IN_BestWeapon_Register("l", 225, HIT_LASER_CANNON, HIT_LASER_CANNON, STAT_CELLS, 1) -- hipnotic laser cannon
	IN_BestWeapon_Register("h", 226, HIT_MJOLNIR, HIT_MJOLNIR, STAT_CELLS, 0) -- hipnotic mjolnir hammer
end

-- port: cl_input.c IN_BestWeapon_Register_f L244-269 @xonotic-v0.8.6
local function IN_BestWeapon_Register_f()
	if cmd.Cmd_Argc() == 7 then
		IN_BestWeapon_Register(
			cmd.Cmd_Argv(1),
			libc.atoi(cmd.Cmd_Argv(2)),
			libc.atoi(cmd.Cmd_Argv(3)),
			libc.atoi(cmd.Cmd_Argv(4)),
			libc.atoi(cmd.Cmd_Argv(5)),
			libc.atoi(cmd.Cmd_Argv(6))
		)
	elseif cmd.Cmd_Argc() == 2 and cmd.Cmd_Argv(1) == "clear" then
		cl_input.in_bestweapon_info = zeroinfo()
	elseif cmd.Cmd_Argc() == 2 and cmd.Cmd_Argv(1) == "quake" then
		cl_input.IN_BestWeapon_ResetData()
	else
		console.Con_Printf(
			"Usage: %s weaponshortname impulse itemcode activeweaponcode ammostat ammomin; %s clear; %s quake\n",
			cmd.Cmd_Argv(0),
			cmd.Cmd_Argv(0),
			cmd.Cmd_Argv(0)
		)
	end
end
IN.IN_BestWeapon_Register_f = IN_BestWeapon_Register_f

-- cl.stats[i] (int stats[MAX_CL_STATS])
local function stat(i: number): number
	return client.cl.stats[i] or 0
end

-- port: cl_input.c IN_BestWeapon L271-303 @xonotic-v0.8.6
local function IN_BestWeapon()
	local t
	local info = cl_input.in_bestweapon_info
	if cmd.Cmd_Argc() < 2 then
		console.Con_Printf("bestweapon requires 1 or more parameters\n")
		return
	end
	for i = 1, cmd.Cmd_Argc() - 1 do
		t = cmd.Cmd_Argv(i)
		-- figure out which weapon this character refers to
		local n = 0
		while n < IN_BESTWEAPON_MAX and info[n].impulse ~= 0 do
			if info[n].name == t then
				-- we found out what weapon this character refers to
				-- check if the inventory contains the weapon and enough ammo
				if band(stat(STAT_ITEMS), info[n].weaponbit) ~= 0 and stat(info[n].ammostat) >= info[n].ammomin then
					-- we found one of the weapons the player wanted
					-- send an impulse to switch to it
					cl_input.in_impulse = info[n].impulse
					return
				end
				break
			end
			n += 1
		end
		-- if we couldn't identify the weapon we just ignore it and continue checking for other weapons
	end
	-- if we couldn't find any of the weapons, there's nothing more we can do...
end
IN.IN_BestWeapon = IN_BestWeapon

-- port: cl_input.c IN_CycleWeapon L306-351 @xonotic-v0.8.6 (`#if 0` in C: not compiled, so no cycleweapon command)
function cl_input.IN_CycleWeapon()
	local t
	local first = -1
	local found = false
	local info = cl_input.in_bestweapon_info
	if cmd.Cmd_Argc() < 2 then
		console.Con_Printf("bestweapon requires 1 or more parameters\n")
		return
	end
	for i = 1, cmd.Cmd_Argc() - 1 do
		t = cmd.Cmd_Argv(i)
		-- figure out which weapon this character refers to
		local n = 0
		while n < IN_BESTWEAPON_MAX and info[n].impulse ~= 0 do
			if info[n].name == t then
				-- we found out what weapon this character refers to
				-- check if the inventory contains the weapon and enough ammo
				if band(stat(STAT_ITEMS), info[n].weaponbit) ~= 0 and stat(info[n].ammostat) >= info[n].ammomin then
					-- we found one of the weapons the player wanted
					if first == -1 then
						first = n
					end
					if found then
						cl_input.in_impulse = info[n].impulse
						return
					end
					if stat(STAT_ACTIVEWEAPON) == info[n].activeweaponcode then
						found = true
					end
				end
				break
			end
			n += 1
		end
		-- if we couldn't identify the weapon we just ignore it and continue checking for other weapons
	end
	if first ~= -1 then
		cl_input.in_impulse = info[first].impulse
		return
	end
	-- if we couldn't find any of the weapons, there's nothing more we can do...
end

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

-- mathlib.h L84: #define ANGLEMOD(a) ((a) - 360.0 * floor((a) / 360.0)) (a double; stored to a float by its users)
local ANGLEMOD = mathlib.ANGLEMOD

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
	lazy("vid_shared").IN_Move()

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
		keys.key_consoleactive == 0
		and keys.key_dest == key_game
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

--[[
	Client-side movement prediction (cl_input.c L865-1521, L1614-1721): the engine's own re-implementation of the
	player physics (the server runs the QuakeC SV_PlayerPhysics). cl_clientmovement_state_t (client.h L2016-2042)
	is a table with the C member names: { self = edict number or nil (NULL), origin, velocity, mins, maxs,
	onground, crouched, watertype, waterlevel, waterjumptime (float), cmd = usercmd_t }. Every vec_t / float
	result is rounded (D-004); trace_t.fraction / endpos and usercmd_t.frametime are double.
]]
-- cl_clientmovement_state_t s; memset(&s, 0, sizeof(s))
function cl_input.cl_clientmovement_state_New(): any
	return {
		self = nil,
		origin = { 0, 0, 0 },
		velocity = { 0, 0, 0 },
		mins = { 0, 0, 0 },
		maxs = { 0, 0, 0 },
		onground = false,
		crouched = false,
		watertype = 0,
		waterlevel = 0,
		waterjumptime = 0,
		cmd = client.usercmd_New(),
	}
end

-- world.h / bspfile.h / quakedef.h / client.h waterlevel_t
local MOVE_NORMAL, MOVE_NOMONSTERS = 0, 1
local SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY, SUPERCONTENTS_PLAYERCLIP = 0x1, 0x20, 0x100
local SUPERCONTENTS_SLIME, SUPERCONTENTS_LAVA = 0x4, 0x8
local SUPERCONTENTS_LIQUIDSMASK = 0x2 + 0x4 + 0x8
local MOVEFLAG_NOGRAVITYONGROUND, MOVEFLAG_GRAVITYUNAFFECTEDBYTICRATE = 2, 4
local WATERLEVEL_NONE, WATERLEVEL_WETFEET, WATERLEVEL_SWIMMING, WATERLEVEL_SUBMERGED = 0, 1, 2, 3
local STAT_HEALTH = 0
local MOVEMASK = SUPERCONTENTS_SOLID + SUPERCONTENTS_BODY + SUPERCONTENTS_PLAYERCLIP
local DotProduct = mathlib.DotProduct
local sqrt, fabs = math.sqrt, math.abs

-- engine/cl_collision.luau (resolved on first use: its require chain reaches host.luau)
local clc: any = nil
local function CLC(): any
	if not clc then
		clc = lazy("cl_collision")
	end
	return clc
end
-- collision_extendmovelength.value (collision.c; read each call, Collision_Init makes new cvar objects)
local function extendmovelength(): number
	return lazy("collision").cv.collision_extendmovelength.value
end

-- #define NUMOFFSETS 27, static vec3_t offsets[NUMOFFSETS] (L865-887)
local NUMOFFSETS = 27
local offsets = {
	-- 1 no nudge (just return the original if this test passes)
	{ 0.000, 0.000, 0.000 },
	-- 6 simple nudges
	{ 0.000, 0.000, 0.125 },
	{ 0.000, 0.000, -0.125 },
	{ -0.125, 0.000, 0.000 },
	{ 0.125, 0.000, 0.000 },
	{ 0.000, -0.125, 0.000 },
	{ 0.000, 0.125, 0.000 },
	-- 4 diagonal flat nudges
	{ -0.125, -0.125, 0.000 },
	{ 0.125, -0.125, 0.000 },
	{ -0.125, 0.125, 0.000 },
	{ 0.125, 0.125, 0.000 },
	-- 8 diagonal upward nudges
	{ -0.125, 0.000, 0.125 },
	{ 0.125, 0.000, 0.125 },
	{ 0.000, -0.125, 0.125 },
	{ 0.000, 0.125, 0.125 },
	{ -0.125, -0.125, 0.125 },
	{ 0.125, -0.125, 0.125 },
	{ -0.125, 0.125, 0.125 },
	{ 0.125, 0.125, 0.125 },
	-- 8 diagonal downward nudges
	{ -0.125, 0.000, -0.125 },
	{ 0.125, 0.000, -0.125 },
	{ 0.000, -0.125, -0.125 },
	{ 0.000, 0.125, -0.125 },
	{ -0.125, -0.125, -0.125 },
	{ 0.125, -0.125, -0.125 },
	{ -0.125, 0.125, -0.125 },
	{ 0.125, 0.125, -0.125 },
}

-- port: cl_input.c CL_ClientMovement_Unstick L889-904 @xonotic-v0.8.6
local function CL_ClientMovement_Unstick(s: any): boolean
	local cl = client.cl
	local neworigin = { 0, 0, 0 }
	for i = 1, NUMOFFSETS do
		local o = offsets[i]
		neworigin[1] = R(o[1] + s.origin[1])
		neworigin[2] = R(o[2] + s.origin[2])
		neworigin[3] = R(o[3] + s.origin[3])
		if
			not CLC().CL_TraceBox(
				neworigin,
				cl.playercrouchmins,
				cl.playercrouchmaxs,
				neworigin,
				MOVE_NORMAL,
				s.self,
				SUPERCONTENTS_SOLID + SUPERCONTENTS_PLAYERCLIP,
				0,
				0,
				extendmovelength(),
				true,
				true,
				nil,
				true
			).startsolid
		then
			s.origin[1], s.origin[2], s.origin[3] = neworigin[1], neworigin[2], neworigin[3]
			return true
		end
	end
	-- if all offsets failed, give up
	return false
end
cl_input.CL_ClientMovement_Unstick = CL_ClientMovement_Unstick

-- CL_TracePoint(p, MOVE_NOMONSTERS, s->self, 0, 0, 0, true, false, NULL, false)
local function tracepoint(p: { number }, s: any): any
	return CLC().CL_TracePoint(p, MOVE_NOMONSTERS, s.self, 0, 0, 0, true, false, nil, false)
end
-- CL_TraceBox(a, s->mins, s->maxs, b, MOVE_NORMAL, s->self, SUPERCONTENTS_SOLID | SUPERCONTENTS_BODY |
-- SUPERCONTENTS_PLAYERCLIP, 0, 0, collision_extendmovelength.value, true, true, NULL, true)
local function tracemove(a: { number }, mins: { number }, maxs: { number }, b: { number }, s: any): any
	return CLC().CL_TraceBox(
		a,
		mins,
		maxs,
		b,
		MOVE_NORMAL,
		s.self,
		MOVEMASK,
		0,
		0,
		extendmovelength(),
		true,
		true,
		nil,
		true
	)
end

-- port: cl_input.c CL_ClientMovement_UpdateStatus L906-980 @xonotic-v0.8.6
local function CL_ClientMovement_UpdateStatus(s: any)
	local cl = client.cl
	local f
	local origin1, origin2 = { 0, 0, 0 }, { 0, 0, 0 }
	local trace

	-- make sure player is not stuck
	CL_ClientMovement_Unstick(s)

	-- set crouched
	if s.cmd.crouch then
		-- wants to crouch, this always works..
		if not s.crouched then
			s.crouched = true
		end
	else
		-- wants to stand, if currently crouching we need to check for a
		-- low ceiling first
		if s.crouched then
			trace = tracemove(s.origin, cl.playerstandmins, cl.playerstandmaxs, s.origin, s)
			if not trace.startsolid then
				s.crouched = false
			end
		end
	end
	local mn, mx =
		if s.crouched then cl.playercrouchmins else cl.playerstandmins,
		if s.crouched then cl.playercrouchmaxs else cl.playerstandmaxs
	s.mins[1], s.mins[2], s.mins[3] = mn[1], mn[2], mn[3]
	s.maxs[1], s.maxs[2], s.maxs[3] = mx[1], mx[2], mx[3]

	-- set onground
	origin1[1], origin1[2], origin1[3] = s.origin[1], s.origin[2], R(s.origin[3] + 1)
	origin2[1], origin2[2], origin2[3] = s.origin[1], s.origin[2], R(s.origin[3] - 1) -- -2 causes clientside doublejump bug at above 150fps, raising that to 300fps :)
	trace = tracemove(origin1, s.mins, s.maxs, origin2, s)
	if trace.fraction < 1 and trace.plane.normal[3] > 0.7 then
		s.onground = true

		-- this code actually "predicts" an impact; so let's clip velocity first
		local n = trace.plane.normal
		f = DotProduct(s.velocity, n)
		if f < 0 then -- only if moving downwards actually
			local v = s.velocity
			v[1] = R(v[1] + R(-f * n[1]))
			v[2] = R(v[2] + R(-f * n[2]))
			v[3] = R(v[3] + R(-f * n[3]))
		end
	else
		s.onground = false
	end

	-- set watertype/waterlevel
	origin1[1], origin1[2], origin1[3] = s.origin[1], s.origin[2], R(R(s.origin[3] + s.mins[3]) + 1)
	s.waterlevel = WATERLEVEL_NONE
	s.watertype = band(tracepoint(origin1, s).startsupercontents, SUPERCONTENTS_LIQUIDSMASK)
	if s.watertype ~= 0 then
		s.waterlevel = WATERLEVEL_WETFEET
		origin1[3] = R(s.origin[3] + R(R(s.mins[3] + s.maxs[3]) * 0.5))
		if band(tracepoint(origin1, s).startsupercontents, SUPERCONTENTS_LIQUIDSMASK) ~= 0 then
			s.waterlevel = WATERLEVEL_SWIMMING
			origin1[3] = R(s.origin[3] + 22)
			if band(tracepoint(origin1, s).startsupercontents, SUPERCONTENTS_LIQUIDSMASK) ~= 0 then
				s.waterlevel = WATERLEVEL_SUBMERGED
			end
		end
	end

	-- water jump prediction
	if s.onground or s.velocity[3] <= 0 or s.waterjumptime <= 0 then
		s.waterjumptime = 0
	end
end
cl_input.CL_ClientMovement_UpdateStatus = CL_ClientMovement_UpdateStatus

-- port: cl_input.c CL_ClientMovement_Move L982-1045 @xonotic-v0.8.6
local function CL_ClientMovement_Move(s: any)
	local cl = client.cl
	local bump
	local t -- double
	local f
	local neworigin = { 0, 0, 0 }
	local currentorigin2 = { 0, 0, 0 }
	local neworigin2 = { 0, 0, 0 }
	local primalvelocity
	local trace, trace2, trace3
	CL_ClientMovement_UpdateStatus(s)
	local v, o = s.velocity, s.origin
	primalvelocity = { v[1], v[2], v[3] }
	bump, t = 0, s.cmd.frametime
	while bump < 8 and DotProduct(v, v) > 0 do
		-- VectorMA(s->origin, t, s->velocity, neworigin): t is double
		neworigin[1] = R(o[1] + t * v[1])
		neworigin[2] = R(o[2] + t * v[2])
		neworigin[3] = R(o[3] + t * v[3])
		trace = tracemove(o, s.mins, s.maxs, neworigin, s)
		if trace.fraction < 1 and trace.plane.normal[3] == 0 then
			-- may be a step or wall, try stepping up
			-- first move forward at a higher level
			local stepz = R(o[3] + cl.movevars_stepheight)
			currentorigin2[1], currentorigin2[2], currentorigin2[3] = o[1], o[2], stepz
			neworigin2[1], neworigin2[2], neworigin2[3] = neworigin[1], neworigin[2], stepz
			trace2 = tracemove(currentorigin2, s.mins, s.maxs, neworigin2, s)
			if not trace2.startsolid then
				-- then move down from there
				local e2 = trace2.endpos
				currentorigin2[1], currentorigin2[2], currentorigin2[3] = R(e2[1]), R(e2[2]), R(e2[3])
				neworigin2[1], neworigin2[2], neworigin2[3] = R(e2[1]), R(e2[2]), o[3]
				trace3 = tracemove(currentorigin2, s.mins, s.maxs, neworigin2, s)
				-- accept the new trace if it made some progress
				if
					fabs(trace3.endpos[1] - trace.endpos[1]) >= 0.03125
					or fabs(trace3.endpos[2] - trace.endpos[2]) >= 0.03125
				then
					trace = trace2
					trace.endpos = { trace3.endpos[1], trace3.endpos[2], trace3.endpos[3] }
				end
			end
		end

		-- check if it moved at all
		if trace.fraction >= 0.001 then
			o[1], o[2], o[3] = R(trace.endpos[1]), R(trace.endpos[2]), R(trace.endpos[3])
		end

		-- check if it moved all the way
		if trace.fraction == 1 then
			break
		end

		-- this is only really needed for nogravityonground combined with gravityunaffectedbyticrate
		-- <LordHavoc> I'm pretty sure I commented it out solely because it seemed redundant
		-- this got commented out in a change that supposedly makes the code match QW better
		-- so if this is broken, maybe put it in an if(cls.protocol != PROTOCOL_QUAKEWORLD) block
		if trace.plane.normal[3] > 0.7 then
			s.onground = true
		end

		t -= t * trace.fraction

		local n = trace.plane.normal
		f = DotProduct(v, n)
		v[1] = R(v[1] + R(-f * n[1]))
		v[2] = R(v[2] + R(-f * n[2]))
		v[3] = R(v[3] + R(-f * n[3]))
		bump += 1
	end
	if s.waterjumptime > 0 then
		v[1], v[2], v[3] = primalvelocity[1], primalvelocity[2], primalvelocity[3]
	end
end

-- AngleVectors of (0, yaw, 0) (VectorSet(yawangles, 0, s->cmd.viewangles[1], 0))
local function yawvectors(s: any, forward: { number }, right: { number }?, up: { number }?)
	mathlib.AngleVectors({ 0, s.cmd.viewangles[2], 0 }, forward, right, up)
end

-- port: cl_input.c CL_ClientMovement_Physics_Swim L1048-1141 @xonotic-v0.8.6
local function CL_ClientMovement_Physics_Swim(s: any)
	local cl = client.cl
	local cls = client.cls
	local wishspeed
	local f
	local wishvel = { 0, 0, 0 }
	local wishdir = { 0, 0, 0 }
	local v = s.velocity
	local c = s.cmd

	-- water jump only in certain situations
	-- this mimics quakeworld code
	if c.jump and s.waterlevel == 2 and v[3] >= -180 then
		local forward = { 0, 0, 0 }
		local spot = { 0, 0, 0 }
		yawvectors(s, forward, nil, nil)
		spot[1] = R(s.origin[1] + R(24 * forward[1]))
		spot[2] = R(s.origin[2] + R(24 * forward[2]))
		spot[3] = R(s.origin[3] + R(24 * forward[3]))
		spot[3] = R(spot[3] + 8)
		if tracepoint(spot, s).startsolid then
			spot[3] = R(spot[3] + 24)
			if not tracepoint(spot, s).startsolid then
				v[1], v[2], v[3] = R(forward[1] * 50), R(forward[2] * 50), R(forward[3] * 50)
				v[3] = 310
				s.waterjumptime = 2
				s.onground = false
				c.canjump = false
			end
		end
	end

	if R(R(R(c.forwardmove * c.forwardmove) + R(c.sidemove * c.sidemove)) + R(c.upmove * c.upmove)) == 0 then
		-- drift towards bottom
		wishvel[1], wishvel[2], wishvel[3] = 0, 0, -60
	else
		-- swim
		local forward, right, up = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
		-- calculate movement vector
		mathlib.AngleVectors(c.viewangles, forward, right, up)
		up[1], up[2], up[3] = 0, 0, 1
		for i = 1, 3 do
			wishvel[i] = R(R(R(c.forwardmove * forward[i]) + R(c.sidemove * right[i])) + R(c.upmove * up[i]))
		end
	end

	-- split wishvel into wishspeed and wishdir
	wishspeed = R(sqrt(DotProduct(wishvel, wishvel)))
	if wishspeed ~= 0 then
		local k = R(1 / wishspeed)
		wishdir[1], wishdir[2], wishdir[3] = R(wishvel[1] * k), R(wishvel[2] * k), R(wishvel[3] * k)
	else
		wishdir[1], wishdir[2], wishdir[3] = 0.0, 0.0, 0.0
	end
	-- min(wishspeed, cl.movevars_maxspeed) * 0.7
	wishspeed = R((if wishspeed < cl.movevars_maxspeed then wishspeed else cl.movevars_maxspeed) * 0.7)

	if s.crouched then
		wishspeed = R(wishspeed * 0.5)
	end

	if s.waterjumptime <= 0 then
		-- water friction
		f = R(1 - c.frametime * cl.movevars_waterfriction * (if cls.protocol == P.QUAKEWORLD then s.waterlevel else 1))
		f = if f >= 0 then (if f < 1 then f else 1) else 0
		v[1], v[2], v[3] = R(v[1] * f), R(v[2] * f), R(v[3] * f)

		-- water acceleration
		f = R(wishspeed - DotProduct(v, wishdir))
		if f > 0 then
			local a = cl.movevars_wateraccelerate * c.frametime * wishspeed -- double
			f = R(if a < f then a else f)
			v[1] = R(v[1] + R(f * wishdir[1]))
			v[2] = R(v[2] + R(f * wishdir[2]))
			v[3] = R(v[3] + R(f * wishdir[3]))
		end

		-- holding jump button swims upward slowly
		if c.jump then
			if band(s.watertype, SUPERCONTENTS_LAVA) ~= 0 then
				v[3] = 50
			elseif band(s.watertype, SUPERCONTENTS_SLIME) ~= 0 then
				v[3] = 80
			else
				-- if (IS_NEXUIZ_DERIVED(gamemode)): GAME_XONOTIC
				v[3] = 200
			end
		end
	end

	CL_ClientMovement_Move(s)
end

local RAD2DEG_K = R(180 / R(math.pi)) -- (180.0f / (float) M_PI)

-- port: cl_input.c CL_IsMoveInDirection L1143-1154 @xonotic-v0.8.6
local function CL_IsMoveInDirection(forward: number, side: number, angle: number): number
	if forward == 0 and side == 0 then
		return 0 -- avoid division by zero
	end
	angle = R(angle - libm.atan2(side, forward) * RAD2DEG_K)
	angle = R((ANGLEMOD(R(angle + 180)) - 180) / 45)
	if angle > 1 then
		return 0
	end
	if angle < -1 then
		return 0
	end
	return R(1 - fabs(angle))
end

-- port: cl_input.c CL_GeomLerp L1156-1173 @xonotic-v0.8.6
local function CL_GeomLerp(a: number, lerp: number, b: number): number
	if a == 0 then
		if lerp < 1 then
			return 0
		else
			return b
		end
	end
	if b == 0 then
		if lerp > 0 then
			return 0
		else
			return a
		end
	end
	return R(a * libm.pow(fabs(R(b / a)), lerp))
end

-- port: mathlib.c VectorNormalizeLength L763-780 @xonotic-v0.8.6
local function VectorNormalizeLength(v: { number }): number
	local length, ilength
	length = R(R(R(v[1] * v[1]) + R(v[2] * v[2])) + R(v[3] * v[3]))
	length = R(sqrt(length))
	if length ~= 0 then
		ilength = R(1 / length)
		v[1] = R(v[1] * ilength)
		v[2] = R(v[2] * ilength)
		v[3] = R(v[3] * ilength)
	end
	return length
end

-- port: cl_input.c CL_ClientMovement_Physics_CPM_PM_Aircontrol L1175-1208 @xonotic-v0.8.6
local function CL_ClientMovement_Physics_CPM_PM_Aircontrol(s: any, wishdir: { number }, wishspeed: number)
	local cl = client.cl
	local zspeed, speed, dot, k
	local v = s.velocity

	-- (#if 0: the forwardmove / sidemove test that doesn't play well with analog input)
	k = R(32 * R(R(2 * CL_IsMoveInDirection(s.cmd.forwardmove, s.cmd.sidemove, 0)) - 1))
	if k <= 0 then
		return
	end

	local q = R(wishspeed / cl.movevars_maxairspeed)
	k = R(k * (if q >= 0 then (if q < 1 then q else 1) else 0))

	zspeed = v[3]
	v[3] = 0
	speed = VectorNormalizeLength(v)

	dot = DotProduct(v, wishdir)

	if dot > 0 then -- we can't change direction while slowing down
		k = R(k * (libm.pow(dot, cl.movevars_aircontrol_power) * s.cmd.frametime))
		local m = R(1 - R(dot * dot))
		m = if 0 > m then 0 else m -- max(0, 1 - dot*dot)
		local x = speed - cl.movevars_aircontrol_penalty * sqrt(m) * k / 32 -- double
		speed = R(if 0 > x then 0 else x)
		k = R(k * cl.movevars_aircontrol)
		v[1] = R(R(speed * v[1]) + R(k * wishdir[1]))
		v[2] = R(R(speed * v[2]) + R(k * wishdir[2]))
		v[3] = R(R(speed * v[3]) + R(k * wishdir[3]))
		mathlib.VectorNormalize(v)
	end

	v[1], v[2], v[3] = R(v[1] * speed), R(v[2] * speed), R(v[3] * speed)
	v[3] = zspeed
end

-- port: cl_input.c CL_ClientMovement_Physics_AdjustAirAccelQW L1210-1216 @xonotic-v0.8.6
local function CL_ClientMovement_Physics_AdjustAirAccelQW(accelqw: number, factor: number): number
	local x = 1 - (1 - fabs(accelqw)) * factor -- double
	return R((if accelqw < 0 then -1 else 1) * (if x >= 0.000001 then (if x < 1 then x else 1) else 0.000001))
end

-- bound(lo, x, hi) of floats (the C macro: the second operand on ties)
local function fbound(lo: number, x: number, hi: number): number
	return if x >= lo then (if x < hi then x else hi) else lo
end

-- port: cl_input.c CL_ClientMovement_Physics_PM_Accelerate L1218-1296 @xonotic-v0.8.6
local function CL_ClientMovement_Physics_PM_Accelerate(
	s: any,
	wishdir: { number },
	wishspeed: number,
	wishspeed0: number,
	accel: number,
	accelqw: number,
	stretchfactor: number,
	sidefric: number,
	speedlimit: number
)
	local cl = client.cl
	local vel_straight
	local vel_z
	local vel_perpend = { 0, 0, 0 }
	local step
	local vel_xy
	local vel_xy_current
	local vel_xy_backward, vel_xy_forward
	local speedclamp
	local v = s.velocity
	local frametime = s.cmd.frametime

	if stretchfactor > 0 then
		speedclamp = stretchfactor
	elseif accelqw < 0 then
		speedclamp = 1
	else
		speedclamp = -1 -- no clamping
	end

	if accelqw < 0 then
		accelqw = -accelqw
	end

	if band(cl.moveflags, MOVEFLAG_Q2AIRACCELERATE) ~= 0 then
		wishspeed0 = wishspeed -- don't need to emulate this Q1 bug
	end

	vel_straight = DotProduct(v, wishdir)
	vel_z = v[3]
	vel_xy = { v[1], v[2], v[3] }
	vel_xy[3] = R(vel_xy[3] - vel_z)
	for i = 1, 3 do
		vel_perpend[i] = R(vel_xy[i] + R(-vel_straight * wishdir[i]))
	end

	step = R(accel * frametime * wishspeed0)

	vel_xy_current = R(sqrt(DotProduct(vel_xy, vel_xy)))
	if speedlimit > 0 then
		local d = R(speedlimit - wishspeed)
		accelqw = CL_ClientMovement_Physics_AdjustAirAccelQW(
			accelqw,
			R(R(speedlimit - fbound(wishspeed, vel_xy_current, speedlimit)) / (if 1 > d then 1 else d))
		)
	end
	local qw1 = R(1 - accelqw)
	vel_xy_forward = R(R(vel_xy_current + R(fbound(0, R(wishspeed - vel_xy_current), step) * accelqw)) + R(step * qw1))
	vel_xy_backward = R(R(vel_xy_current - R(fbound(0, R(wishspeed + vel_xy_current), step) * accelqw)) - R(step * qw1))
	if vel_xy_backward < 0 then
		vel_xy_backward = 0 -- not that it REALLY occurs that this would cause wrong behaviour afterwards
	end

	vel_straight = R(R(vel_straight + R(fbound(0, R(wishspeed - vel_straight), step) * accelqw)) + R(step * qw1))

	if sidefric < 0 and DotProduct(vel_perpend, vel_perpend) ~= 0 then
		-- negative: only apply so much sideways friction to stay below the speed you could get by "braking"
		local f, fmin
		local x = 1 + frametime * wishspeed * sidefric -- double
		f = R(if 0 > x then 0 else x)
		fmin = R(
			R(R(vel_xy_backward * vel_xy_backward) - R(vel_straight * vel_straight))
				/ DotProduct(vel_perpend, vel_perpend)
		)
		-- assume: fmin > 1
		-- vel_xy_backward*vel_xy_backward - vel_straight*vel_straight > vel_perpend*vel_perpend
		-- vel_xy_backward*vel_xy_backward > vel_straight*vel_straight + vel_perpend*vel_perpend
		-- vel_xy_backward*vel_xy_backward > vel_xy * vel_xy
		-- obviously, this cannot be
		if fmin <= 0 then
			for i = 1, 3 do
				vel_perpend[i] = R(vel_perpend[i] * f)
			end
		else
			fmin = R(sqrt(fmin))
			local m = if fmin > f then fmin else f
			for i = 1, 3 do
				vel_perpend[i] = R(vel_perpend[i] * m)
			end
		end
	else
		local x = 1 - frametime * wishspeed * sidefric -- double
		local m = if 0 > x then 0 else x -- max(0, ...): a double scale
		for i = 1, 3 do
			vel_perpend[i] = R(vel_perpend[i] * m)
		end
	end

	for i = 1, 3 do
		v[i] = R(vel_perpend[i] + R(vel_straight * wishdir[i]))
	end

	if speedclamp >= 0 then
		local vel_xy_preclamp
		vel_xy_preclamp = R(sqrt(DotProduct(v, v)))
		if vel_xy_preclamp > 0 then -- prevent division by zero
			vel_xy_current = R(vel_xy_current + R(R(vel_xy_forward - vel_xy_current) * speedclamp))
			if vel_xy_current < vel_xy_preclamp then
				local q = R(vel_xy_current / vel_xy_preclamp)
				v[1], v[2], v[3] = R(v[1] * q), R(v[2] * q), R(v[3] * q)
			end
		end
	end

	v[3] = R(v[3] + vel_z)
end

-- port: cl_input.c CL_ClientMovement_Physics_PM_AirAccelerate L1298-1347 @xonotic-v0.8.6
local function CL_ClientMovement_Physics_PM_AirAccelerate(s: any, wishdir: { number }, wishspeed: number)
	local cl = client.cl
	local curvel, wishvel, acceldir, curdir = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local addspeed, accelspeed, curspeed
	local dot
	local v = s.velocity
	local frametime = s.cmd.frametime

	local airforwardaccel = cl.movevars_warsowbunny_airforwardaccel
	local bunnyaccel = cl.movevars_warsowbunny_accel
	local bunnytopspeed = cl.movevars_warsowbunny_topspeed
	local turnaccel = cl.movevars_warsowbunny_turnaccel
	local backtosideratio = cl.movevars_warsowbunny_backtosideratio

	if wishspeed == 0 then
		return
	end

	curvel[1], curvel[2], curvel[3] = v[1], v[2], v[3]
	curvel[3] = 0
	curspeed = R(sqrt(DotProduct(curvel, curvel)))

	if wishspeed > R(curspeed * R(1.01)) then
		local faccelspeed = R(curspeed + R(airforwardaccel * cl.movevars_maxairspeed) * frametime)
		if faccelspeed < wishspeed then
			wishspeed = faccelspeed
		end
	else
		local f = R(R(bunnytopspeed - curspeed) / R(bunnytopspeed - cl.movevars_maxairspeed))
		if f < 0 then
			f = 0
		end
		wishspeed = R(
			(if curspeed > cl.movevars_maxairspeed then curspeed else cl.movevars_maxairspeed)
				+ R(R(bunnyaccel * f) * cl.movevars_maxairspeed) * frametime
		)
	end
	for i = 1, 3 do
		wishvel[i] = R(wishdir[i] * wishspeed)
	end
	for i = 1, 3 do
		acceldir[i] = R(wishvel[i] - curvel[i])
	end
	addspeed = VectorNormalizeLength(acceldir)

	accelspeed = R(R(turnaccel * cl.movevars_maxairspeed) --[[ wishspeed ]] * frametime)
	if accelspeed > addspeed then
		accelspeed = addspeed
	end

	if backtosideratio < R(1.0) then
		mathlib.VectorNormalize2(curvel, curdir)
		dot = DotProduct(acceldir, curdir)
		if dot < 0 then
			local k = R(-R(1.0 - backtosideratio) * dot)
			for i = 1, 3 do
				acceldir[i] = R(acceldir[i] + R(k * curdir[i]))
			end
		end
	end

	for i = 1, 3 do
		v[i] = R(v[i] + R(accelspeed * acceldir[i]))
	end
end

-- port: cl_input.c CL_ClientMovement_Physics_Walk L1349-1507 @xonotic-v0.8.6
local function CL_ClientMovement_Physics_Walk(s: any)
	local cl = client.cl
	local cls = client.cls
	local friction
	local wishspeed
	local addspeed
	local accelspeed
	local f
	local gravity
	local forward, right, up = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local wishvel = { 0, 0, 0 }
	local wishdir = { 0, 0, 0 }
	local trace
	local v = s.velocity
	local c = s.cmd

	-- jump if on ground with jump button pressed but only if it has been
	-- released at least once since the last jump
	if c.jump then
		if s.onground and (c.canjump or CV("cl_movement_track_canjump").integer == 0) then
			v[3] = R(v[3] + cl.movevars_jumpvelocity)
			s.onground = false
			c.canjump = false
		end
	else
		c.canjump = true
	end

	-- calculate movement vector
	yawvectors(s, forward, right, up)
	for i = 1, 3 do
		wishvel[i] = R(R(c.forwardmove * forward[i]) + R(c.sidemove * right[i]))
	end

	-- split wishvel into wishspeed and wishdir
	wishspeed = R(sqrt(DotProduct(wishvel, wishvel)))
	if wishspeed ~= 0 then
		local k = R(1 / wishspeed)
		wishdir[1], wishdir[2], wishdir[3] = R(wishvel[1] * k), R(wishvel[2] * k), R(wishvel[3] * k)
	else
		wishdir[1], wishdir[2], wishdir[3] = 0.0, 0.0, 0.0
	end
	-- check if onground
	if s.onground then
		wishspeed = if wishspeed < cl.movevars_maxspeed then wishspeed else cl.movevars_maxspeed
		if s.crouched then
			wishspeed = R(wishspeed * 0.5)
		end

		-- apply edge friction
		f = R(sqrt(R(R(v[1] * v[1]) + R(v[2] * v[2]))))
		if f > 0 then
			friction = cl.movevars_friction
			if cl.movevars_edgefriction ~= 1 then
				local neworigin2, neworigin3 = { 0, 0, 0 }, { 0, 0, 0 }
				-- note: QW uses the full player box for the trace, and yet still
				-- uses s->origin[2] + s->mins[2], which is clearly an bug, but
				-- this mimics it for compatibility
				local k = R(16 / f)
				neworigin2[1] = R(s.origin[1] + R(v[1] * k))
				neworigin2[2] = R(s.origin[2] + R(v[2] * k))
				neworigin2[3] = R(s.origin[3] + s.mins[3])
				neworigin3[1], neworigin3[2], neworigin3[3] = neworigin2[1], neworigin2[2], R(neworigin2[3] - 34)
				if cls.protocol == P.QUAKEWORLD then
					trace = tracemove(neworigin2, s.mins, s.maxs, neworigin3, s)
				else
					trace = CLC().CL_TraceLine(
						neworigin2,
						neworigin3,
						MOVE_NORMAL,
						s.self,
						MOVEMASK,
						0,
						0,
						extendmovelength(),
						true,
						true,
						nil,
						true,
						false
					)
				end
				if trace.fraction == 1 and not trace.startsolid then
					friction = R(friction * cl.movevars_edgefriction)
				end
			end
			-- apply ground friction
			local stopspeed = cl.movevars_stopspeed
			f = R(1 - c.frametime * friction * (if f < stopspeed then R(stopspeed / f) else 1))
			f = if f > 0 then f else 0
			v[1], v[2], v[3] = R(v[1] * f), R(v[2] * f), R(v[3] * f)
		end
		addspeed = R(wishspeed - DotProduct(v, wishdir))
		if addspeed > 0 then
			local a = cl.movevars_accelerate * c.frametime * wishspeed -- double
			accelspeed = R(if a < addspeed then a else addspeed)
			v[1] = R(v[1] + R(accelspeed * wishdir[1]))
			v[2] = R(v[2] + R(accelspeed * wishdir[2]))
			v[3] = R(v[3] + R(accelspeed * wishdir[3]))
		end
		gravity = R(R(cl.movevars_gravity * cl.movevars_entgravity) * c.frametime)
		if band(cl.moveflags, MOVEFLAG_NOGRAVITYONGROUND) == 0 then
			if band(cl.moveflags, MOVEFLAG_GRAVITYUNAFFECTEDBYTICRATE) ~= 0 then
				v[3] = R(v[3] - R(gravity * 0.5))
			else
				v[3] = R(v[3] - gravity)
			end
		end
		if cls.protocol == P.QUAKEWORLD then
			v[3] = 0
		end
		if DotProduct(v, v) ~= 0 then
			CL_ClientMovement_Move(s)
		end
		if band(cl.moveflags, MOVEFLAG_NOGRAVITYONGROUND) == 0 or not s.onground then
			if band(cl.moveflags, MOVEFLAG_GRAVITYUNAFFECTEDBYTICRATE) ~= 0 then
				v[3] = R(v[3] - R(gravity * 0.5))
			end
		end
	else
		if s.waterjumptime <= 0 then
			-- apply air speed limit
			local accel, wishspeed0, wishspeed2, accelqw, strafity
			local accelerating

			accelqw = cl.movevars_airaccel_qw
			wishspeed0 = wishspeed
			wishspeed = if wishspeed < cl.movevars_maxairspeed then wishspeed else cl.movevars_maxairspeed
			if s.crouched then
				wishspeed = R(wishspeed * 0.5)
			end
			accel = cl.movevars_airaccelerate

			accelerating = DotProduct(v, wishdir) > 0
			wishspeed2 = wishspeed

			-- CPM: air control
			if cl.movevars_airstopaccelerate ~= 0 then
				local curdir = { v[1], v[2], 0 }
				mathlib.VectorNormalize(curdir)
				local d = -DotProduct(curdir, wishdir)
				accel = R(accel + R(R(cl.movevars_airstopaccelerate - accel) * (if 0 > d then 0 else d)))
			end
			strafity = R(
				CL_IsMoveInDirection(c.forwardmove, c.sidemove, -90)
					+ CL_IsMoveInDirection(c.forwardmove, c.sidemove, 90)
			) -- if one is nonzero, other is always zero
			if cl.movevars_maxairstrafespeed ~= 0 then
				local g = CL_GeomLerp(cl.movevars_maxairspeed, strafity, cl.movevars_maxairstrafespeed)
				wishspeed = if wishspeed < g then wishspeed else g
			end
			if cl.movevars_airstrafeaccelerate ~= 0 then
				accel = CL_GeomLerp(cl.movevars_airaccelerate, strafity, cl.movevars_airstrafeaccelerate)
			end
			if cl.movevars_airstrafeaccel_qw ~= 0 then
				local qw = if strafity > 0.5 then cl.movevars_airstrafeaccel_qw else cl.movevars_airaccel_qw
				accelqw = R(
					(if qw >= 0 then 1 else -1)
						* R(
							1
								- CL_GeomLerp(
									R(1 - fabs(cl.movevars_airaccel_qw)),
									strafity,
									R(1 - fabs(cl.movevars_airstrafeaccel_qw))
								)
						)
				)
			end
			-- !CPM

			if cl.movevars_warsowbunny_turnaccel ~= 0 and accelerating and c.sidemove == 0 and c.forwardmove ~= 0 then
				CL_ClientMovement_Physics_PM_AirAccelerate(s, wishdir, wishspeed2)
			else
				CL_ClientMovement_Physics_PM_Accelerate(
					s,
					wishdir,
					wishspeed,
					wishspeed0,
					accel,
					accelqw,
					cl.movevars_airaccel_qw_stretchfactor,
					R(cl.movevars_airaccel_sideways_friction / cl.movevars_maxairspeed),
					cl.movevars_airspeedlimit_nonqw
				)
			end

			if cl.movevars_aircontrol ~= 0 then
				CL_ClientMovement_Physics_CPM_PM_Aircontrol(s, wishdir, wishspeed2)
			end
		end
		gravity = R(R(cl.movevars_gravity * cl.movevars_entgravity) * c.frametime)
		if band(cl.moveflags, MOVEFLAG_GRAVITYUNAFFECTEDBYTICRATE) ~= 0 then
			v[3] = R(v[3] - R(gravity * 0.5))
		else
			v[3] = R(v[3] - gravity)
		end
		CL_ClientMovement_Move(s)
		if band(cl.moveflags, MOVEFLAG_NOGRAVITYONGROUND) == 0 or not s.onground then
			if band(cl.moveflags, MOVEFLAG_GRAVITYUNAFFECTEDBYTICRATE) ~= 0 then
				v[3] = R(v[3] - R(gravity * 0.5))
			end
		end
	end
end

-- port: cl_input.c CL_ClientMovement_PlayerMove L1509-1520 @xonotic-v0.8.6
local function CL_ClientMovement_PlayerMove(s: any)
	if not s.cmd.jump then
		s.cmd.canjump = true
	end
	s.waterjumptime = R(s.waterjumptime - s.cmd.frametime)
	CL_ClientMovement_UpdateStatus(s)
	if s.waterlevel >= WATERLEVEL_SWIMMING then
		CL_ClientMovement_Physics_Swim(s)
	else
		CL_ClientMovement_Physics_Walk(s)
	end
end
cl_input.CL_ClientMovement_PlayerMove = CL_ClientMovement_PlayerMove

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

-- port: cl_input.c CL_ClientMovement_PlayerMove_Frame L1614-1633 @xonotic-v0.8.6
function cl_input.CL_ClientMovement_PlayerMove_Frame(s: any)
	-- if a move is more than 50ms, do it as two moves (matching qwsv)
	if s.cmd.frametime > 0.0005 then
		if s.cmd.frametime > 0.05 then
			s.cmd.frametime /= 2
			CL_ClientMovement_PlayerMove(s)
		end
		CL_ClientMovement_PlayerMove(s)
	else
		-- we REALLY need this handling to happen, even if the move is not executed
		if not s.cmd.jump then
			s.cmd.canjump = true
		end
	end
end

-- port: cl_input.c CL_ClientMovement_Replay L1635-1721 @xonotic-v0.8.6
function cl_input.CL_ClientMovement_Replay()
	local cl = client.cl
	local cls = client.cls
	local i
	local totalmovemsec -- double
	local s

	local mv = cl.mvelocity[1]
	cl.movement_velocity[1], cl.movement_velocity[2], cl.movement_velocity[3] = mv[1], mv[2], mv[3]

	if cl.movement_predicted and not cl.movement_replay then
		return
	end

	if CV("cl_movement_replay").integer == 0 then
		return
	end

	-- set up starting state for the series of moves
	s = cl_input.cl_clientmovement_state_New()
	local org = cl.entities[cl.playerentity].state_current.origin
	s.origin[1], s.origin[2], s.origin[3] = org[1], org[2], org[3]
	s.velocity[1], s.velocity[2], s.velocity[3] = mv[1], mv[2], mv[3]
	s.crouched = true -- will be updated on first move

	totalmovemsec = 0
	for k = 0, CL_MAX_USERCMDS - 1 do
		if cl.movecmd[k + 1].sequence > cls.servermovesequence then
			totalmovemsec += cl.movecmd[k + 1].msec
		end
	end
	cl.movement_predicted = totalmovemsec >= CV("cl_movement_minping").value
		and cls.servermovesequence ~= 0
		and (
			CV("cl_movement").integer ~= 0
			and not cls.demoplayback
			and cls.signon == SIGNONS
			and stat(STAT_HEALTH) > 0
			and cl.intermission == 0
		)
	if cl.movement_predicted then
		-- replay the input queue to predict current location
		-- note: this relies on the fact there's always one queue item at the end

		-- find how many are still valid
		i = 0
		while i < CL_MAX_USERCMDS do
			if cl.movecmd[i + 1].sequence <= cls.servermovesequence then
				break
			end
			i += 1
		end
		-- now walk them in oldest to newest order
		i -= 1
		while i >= 0 do
			client.usercmd_Copy(s.cmd, cl.movecmd[i + 1])
			if i < CL_MAX_USERCMDS - 1 then
				s.cmd.canjump = cl.movecmd[i + 2].canjump
			end

			cl_input.CL_ClientMovement_PlayerMove_Frame(s)

			cl.movecmd[i + 1].canjump = s.cmd.canjump
			i -= 1
		end
		CL_ClientMovement_UpdateStatus(s)
	else
		-- get the first movement queue entry to know whether to crouch and such
		client.usercmd_Copy(s.cmd, cl.movecmd[1])
	end

	if not cls.demoplayback then -- for bob, speedometer
		cl.movement_replay = false
		-- update the interpolation target position and velocity
		cl.movement_origin[1], cl.movement_origin[2], cl.movement_origin[3] = s.origin[1], s.origin[2], s.origin[3]
		cl.movement_velocity[1], cl.movement_velocity[2], cl.movement_velocity[3] =
			s.velocity[1], s.velocity[2], s.velocity[3]
	end

	-- update the onground flag if appropriate
	if cl.movement_predicted then
		-- when predicted we simply set the flag according to the UpdateStatus
		cl.onground = s.onground
	else
		-- when not predicted, cl.onground is cleared by cl_parse.c each time
		-- an update packet is received, but can be forced on here to hide
		-- server inconsistencies in the onground flag
		-- (which mostly occur when stepping up stairs at very high framerates
		--  where after the step up the move continues forward and not
		--  downward so the ground is not detected)
		--
		-- such onground inconsistencies can cause jittery gun bobbing and
		-- stair smoothing, so we set onground if UpdateStatus says so
		if s.onground then
			cl.onground = true
		end
	end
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
	if keys.key_dest ~= key_game or keys.key_consoleactive ~= 0 then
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

-- port: cl_input.c CL_InitInput L2214-2332 @xonotic-v0.8.6
function cl_input.CL_InitInput()
	local AddCommand = cmd.Cmd_AddCommand
	local commands = {
		{ "+moveup", "IN_UpDown", "swim upward" },
		{ "-moveup", "IN_UpUp", "stop swimming upward" },
		{ "+movedown", "IN_DownDown", "swim downward" },
		{ "-movedown", "IN_DownUp", "stop swimming downward" },
		{ "+left", "IN_LeftDown", "turn left" },
		{ "-left", "IN_LeftUp", "stop turning left" },
		{ "+right", "IN_RightDown", "turn right" },
		{ "-right", "IN_RightUp", "stop turning right" },
		{ "+forward", "IN_ForwardDown", "move forward" },
		{ "-forward", "IN_ForwardUp", "stop moving forward" },
		{ "+back", "IN_BackDown", "move backward" },
		{ "-back", "IN_BackUp", "stop moving backward" },
		{ "+lookup", "IN_LookupDown", "look upward" },
		{ "-lookup", "IN_LookupUp", "stop looking upward" },
		{ "+lookdown", "IN_LookdownDown", "look downward" },
		{ "-lookdown", "IN_LookdownUp", "stop looking downward" },
		{ "+strafe", "IN_StrafeDown", "activate strafing mode (move instead of turn)" },
		{ "-strafe", "IN_StrafeUp", "deactivate strafing mode" },
		{ "+moveleft", "IN_MoveleftDown", "strafe left" },
		{ "-moveleft", "IN_MoveleftUp", "stop strafing left" },
		{ "+moveright", "IN_MoverightDown", "strafe right" },
		{ "-moveright", "IN_MoverightUp", "stop strafing right" },
		{ "+speed", "IN_SpeedDown", "activate run mode (faster movement and turning)" },
		{ "-speed", "IN_SpeedUp", "deactivate run mode" },
		{ "+attack", "IN_AttackDown", "begin firing" },
		{ "-attack", "IN_AttackUp", "stop firing" },
		{ "+jump", "IN_JumpDown", "jump" },
		{ "-jump", "IN_JumpUp", "end jump (so you can jump again)" },
		{ "impulse", "IN_Impulse", "send an impulse number to server (select weapon, use item, etc)" },
		{ "+klook", "IN_KLookDown", "activate keyboard looking mode, do not recenter view" },
		{ "-klook", "IN_KLookUp", "deactivate keyboard looking mode" },
		{ "+mlook", "IN_MLookDown", "activate mouse looking mode, do not recenter view" },
		{ "-mlook", "IN_MLookUp", "deactivate mouse looking mode" },
		-- LordHavoc: added use button
		{ "+use", "IN_UseDown", "use something (may be used by some mods)" },
		{ "-use", "IN_UseUp", "stop using something" },
	}
	for _, c in commands do
		AddCommand(c[1], IN[c[2]], c[3])
	end
	-- LordHavoc: added 6 new buttons
	for k = 3, 16 do
		AddCommand(
			"+button" .. k,
			IN["IN_Button" .. k .. "Down"],
			"activate button" .. k .. " (behavior depends on mod)"
		)
		AddCommand("-button" .. k, IN["IN_Button" .. k .. "Up"], "deactivate button" .. k)
	end

	-- LordHavoc: added bestweapon command
	AddCommand(
		"bestweapon",
		IN.IN_BestWeapon,
		"send an impulse number to server to select the first usable weapon out of several (example: 8 7 6 5 4 3 2 1)"
	)
	-- (#if 0: cycleweapon, IN_CycleWeapon)
	AddCommand(
		"register_bestweapon",
		IN.IN_BestWeapon_Register_f,
		"(for QC usage only) change weapon parameters to be used by bestweapon; stuffcmd this in ClientConnect"
	)
	-- (port wiring: cl_main.c CL_ClearState calls IN_BestWeapon_ResetData through cl_main's hook)
	local clh = lazy("cl_main").hooks
	if clh.IN_BestWeapon_ResetData == nil then
		clh.IN_BestWeapon_ResetData = cl_input.IN_BestWeapon_ResetData
	end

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
	keys.key_dest, keys.key_consoleactive = key_game, 0
	cl_input.in_bestweapon_info = zeroinfo()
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

-- keys.c's key_dest / key_consoleactive (engine/keys.luau's) under the names the other modules use
setmetatable(cl_input :: any, {
	__index = function(_: any, k: string): any
		if k == "key_dest" then
			return keys.key_dest
		elseif k == "key_consoleactive" then
			return keys.key_consoleactive
		end
		return nil
	end,
	__newindex = function(t: any, k: string, v: any)
		if k == "key_dest" then
			keys.key_dest = v
		elseif k == "key_consoleactive" then
			keys.key_consoleactive = v
		else
			rawset(t, k, v)
		end
	end,
})

return cl_input
