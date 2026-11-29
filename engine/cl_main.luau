--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces cl_main.c; GPLv2 or later, see engine/cvar.luau)
]]
--[[
	Port of cl_main.c @xonotic-v0.8.6, the connection part of the client main loop: the cvars of the file (CL_Init
	registers them into host.cv by C variable name), CL_ClearState, CL_SetInfo, CL_ExpandEntities,
	CL_ExpandCSQCRenderEntities (table growth only), CL_Disconnect, CL_Disconnect_f, CL_EstablishConnection and
	CL_Init (the parts that are ported: CL_InitInput of engine/cl_input.luau, CL_Parse_Init of
	engine/cl_parse.luau, the cvars). The `connect` / `reconnect` commands (host_cmd.c Host_Connect_f /
	Host_Reconnect_f) are engine/host_cmd.luau's; `disconnect` is CL_Disconnect_f here (host_cmd.PORTED).
	State: engine/client.luau (cls, cl). The functions other C files provide and that are not ported are reached
	through cl_main.hooks.<C name> (nil = log `NOT YET PORTED: <name>` once): CL_VM_ShutDown (csprogs.c),
	S_StopAllSounds (snd_main.c), R_ResetSkyBox (r_sky.c), CL_UpdateRenderEntity (cl_main.c, renderer),
	IN_BestWeapon_ResetData (cl_input.c bestweapon data), CL_Screen_NewMap (cl_screen.c), CL_StopPlayback /
	CL_Stop_f (cl_demo.c), M_Update_Return_Reason (menu.c), Curl_Clear_forthismap (libcurl.c),
	Host_ShutdownServer (host.c), Sys_AllowProfiling (sys).
	NOT PORTED here (rendering / effects / lerp, client world update: not in scope): CL_PrintEntities_f,
	CL_ModelIndexList_f, CL_SoundIndexList_f, CL_UpdateRenderEntity, CL_LerpPoint, CL_ClearTempEntities,
	CL_NewTempEntity, CL_Effect, CL_AllocLightFlash, CL_DecayLightFlashes, CL_RelinkLightFlashes,
	CL_AddQWCTFFlagModel, CL_SetEntityColormapColors, CL_UpdateNetworkEntity, CL_UpdateNetworkEntityTrail,
	CL_UpdateViewEntities, CL_UpdateNetworkCollisionEntities, CL_UpdateNetworkEntities, CL_UpdateViewModel,
	CL_LinkNetworkEntity, CL_RelinkWorld, CL_RelinkStaticEntities, CL_RelinkNetworkEntities, CL_RelinkEffects,
	CL_Beam_CalculatePositions, CL_RelinkBeams, CL_RelinkQWNails, CL_LerpPlayer, CSQC_RelinkAllEntities,
	CL_UpdateWorld, CL_PauseDemo_f, CL_Fog_f, CL_Fog_HeightTexture_f, CL_TimeRefresh_f, CL_AreaStats_f, the
	CL_Locs_* functions, CL_MeshEntities_*, CL_UpdateEntityShading*, CL_Shutdown; their console commands are
	registered by CL_Init as stubs that log `NOT YET PORTED: command <name>`.
]]
local client = require("./client")
local cmd = require("./cmd")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local libc = require("./_port/libc")
local lhnet = require("./lhnet")
local matrixlib = require("./matrixlib")
local netconn = require("./netconn")
local server = require("./server")
local host_cmd = require("./host_cmd")

local cl_main = {}

local P = common.PROTOCOL
local band = bit32.band

-- quakedef.h / protocol.h / client.h constants
local MAX_EDICTS = 32768 -- quakedef.h L139
local MAX_STATICENTITIES = 1024 -- quakedef.h L192
local MAX_EFFECTS = 256 -- quakedef.h L193
local MAX_BEAMS = 256 -- quakedef.h L194
local MAX_DLIGHTS = 256 -- quakedef.h L166
local MAX_LIGHTSTYLES = 256 -- quakedef.h L142
local MAX_PARTICLES_INITIAL = 8192 -- quakedef.h L187
local MAX_DECALS_INITIAL = 8192 -- quakedef.h L189
local MAX_ENITIES_INITIAL = 256 -- quakedef.h L191
local MAX_USERINFO_STRING = 1280 -- quakedef.h L146
local RENDER_SHADOW, RENDER_LIGHT = 65536, 131072 -- protocol.h
local clc_disconnect, clc_stringcmd = 2, 4 -- protocol.h
local qw_clc_stringcmd = 4 -- protocol.h

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- the functions of other (not ported) C files cl_main.c calls: nil = NOT YET PORTED
cl_main.hooks = {} :: { [string]: any }
local function hook(name: string, where: string, ...: any): any
	local f = cl_main.hooks[name]
	if f then
		return f(...)
	end
	notPorted(name .. " (" .. where .. ")")
	return nil
end

-- modules that require this one, resolved on first use
local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end
local function HOST(): any
	return lazy("host")
end
local function CV(var: string): any
	local c = HOST().cv[var]
	if not c then
		error("cl_main: cvar " .. var .. " is not registered (run host.Host_Init_Dedicated and cl_main.CL_Init)", 0)
	end
	return c
end

-- COM_CheckParm (common.c) over the command line
local function COM_CheckParm(parm: string): number
	local argv = cmd.com_argv
	for i = 2, #argv do
		if argv[i] == parm then
			return i - 1
		end
	end
	return 0
end

-- cvar_t definitions of cl_main.c L34-94: { C variable, flags, name, default, description }, registered by CL_Init
local CVAR_SAVE = cvar.CVAR_SAVE
cl_main.CVARS = {
	{ "cl_shownet", 0, "cl_shownet", "0", "1 = print packet size, 2 = print packet message list" },
	{ "cl_nolerp", 0, "cl_nolerp", "0", "network update smoothing" },
	{ "cl_lerpexcess", 0, "cl_lerpexcess", "0", "maximum allowed lerp excess (hides, not fixes, some packet loss)" },
	{
		"cl_lerpanim_maxdelta_server",
		0,
		"cl_lerpanim_maxdelta_server",
		"0.1",
		"maximum frame delta for smoothing between server-controlled animation frames (when 0, one network frame)",
	},
	{
		"cl_lerpanim_maxdelta_framegroups",
		0,
		"cl_lerpanim_maxdelta_framegroups",
		"0.1",
		"maximum frame delta for smoothing between framegroups (when 0, one network frame)",
	},
	{ "cl_itembobheight", 0, "cl_itembobheight", "0", "how much items bob up and down (try 8)" },
	{ "cl_itembobspeed", 0, "cl_itembobspeed", "0.5", "how frequently items bob up and down" },
	{
		"lookspring",
		CVAR_SAVE,
		"lookspring",
		"0",
		"returns pitch to level with the floor when no longer holding a pitch key",
	},
	{ "lookstrafe", CVAR_SAVE, "lookstrafe", "0", "move instead of turning" },
	{ "sensitivity", CVAR_SAVE, "sensitivity", "3", "mouse speed multiplier" },
	{ "m_pitch", CVAR_SAVE, "m_pitch", "0.022", "mouse pitch speed multiplier" },
	{ "m_yaw", CVAR_SAVE, "m_yaw", "0.022", "mouse yaw speed multiplier" },
	{ "m_forward", CVAR_SAVE, "m_forward", "1", "mouse forward speed multiplier" },
	{ "m_side", CVAR_SAVE, "m_side", "0.8", "mouse side speed multiplier" },
	{ "freelook", CVAR_SAVE, "freelook", "1", "mouse controls pitch instead of forward/back" },
	{
		"cl_autodemo",
		CVAR_SAVE,
		"cl_autodemo",
		"0",
		"records every game played, using the date/time and map name to name the demo file",
	},
	{
		"cl_autodemo_nameformat",
		CVAR_SAVE,
		"cl_autodemo_nameformat",
		"autodemos/%Y-%m-%d_%H-%M",
		"The format of the cl_autodemo filename, followed by the map name (the date is encoded using strftime escapes)",
	},
	{
		"cl_autodemo_delete",
		0,
		"cl_autodemo_delete",
		"0",
		"Delete demos after recording.  This is a bitmask, bit 1 gives the default, bit 0 the value for the current demo.  Thus, the values are: 0 = disabled; 1 = delete current demo only; 2 = delete all demos except the current demo; 3 = delete all demos from now on",
	},
	{ "r_draweffects", 0, "r_draweffects", "1", "renders temporary sprite effects" },
	{
		"cl_explosions_alpha_start",
		CVAR_SAVE,
		"cl_explosions_alpha_start",
		"1.5",
		"starting alpha of an explosion shell",
	},
	{
		"cl_explosions_alpha_end",
		CVAR_SAVE,
		"cl_explosions_alpha_end",
		"0",
		"end alpha of an explosion shell (just before it disappears)",
	},
	{ "cl_explosions_size_start", CVAR_SAVE, "cl_explosions_size_start", "16", "starting size of an explosion shell" },
	{
		"cl_explosions_size_end",
		CVAR_SAVE,
		"cl_explosions_size_end",
		"128",
		"ending alpha of an explosion shell (just before it disappears)",
	},
	{ "cl_explosions_lifetime", CVAR_SAVE, "cl_explosions_lifetime", "0.5", "how long an explosion shell lasts" },
	{
		"cl_stainmaps",
		CVAR_SAVE,
		"cl_stainmaps",
		"0",
		"stains lightmaps, much faster than decals but blurred",
	},
	{ "cl_stainmaps_clearonload", CVAR_SAVE, "cl_stainmaps_clearonload", "1", "clear stainmaps on map restart" },
	{ "cl_beams_polygons", CVAR_SAVE, "cl_beams_polygons", "1", "use beam polygons instead of models" },
	{
		"cl_beams_quakepositionhack",
		CVAR_SAVE,
		"cl_beams_quakepositionhack",
		"1",
		"makes your lightning gun appear to fire from your waist (as in Quake and QuakeWorld)",
	},
	{
		"cl_beams_instantaimhack",
		CVAR_SAVE,
		"cl_beams_instantaimhack",
		"0",
		"makes your lightning gun aiming update instantly",
	},
	{ "cl_beams_lightatend", CVAR_SAVE, "cl_beams_lightatend", "0", "make a light at the end of the beam" },
	{
		"cl_deathfade",
		CVAR_SAVE,
		"cl_deathfade",
		"0",
		"fade screen to dark red when dead, value represents how fast the fade is (higher is faster)",
	},
	{ "cl_noplayershadow", CVAR_SAVE, "cl_noplayershadow", "0", "hide player shadow" },
	{
		"cl_dlights_decayradius",
		CVAR_SAVE,
		"cl_dlights_decayradius",
		"1",
		"reduces size of light flashes over time",
	},
	{
		"cl_dlights_decaybrightness",
		CVAR_SAVE,
		"cl_dlights_decaybrightness",
		"1",
		"reduces brightness of light flashes over time",
	},
	{
		"qport",
		0,
		"qport",
		"0",
		"identification key for playing on qw servers (allows you to maintain a connection to a quakeworld server even if your port changes)",
	},
	{
		"cl_prydoncursor",
		0,
		"cl_prydoncursor",
		"0",
		"enables a mouse pointer which is able to click on entities in the world, useful for point and click mods, see PRYDON_CLIENTCURSOR extension in dpextensions.qc",
	},
	{
		"cl_prydoncursor_notrace",
		0,
		"cl_prydoncursor_notrace",
		"0",
		"disables traceline used in prydon cursor reporting to the game, saving some cpu time",
	},
	{ "cl_deathnoviewmodel", 0, "cl_deathnoviewmodel", "1", "hides gun model when dead" },
	{
		"cl_locs_enable",
		CVAR_SAVE,
		"locs_enable",
		"1",
		"enables replacement of certain % codes in chat messages: %l (location), %d (last death location), %h (health), %a (armor), %x (rockets), %c (cells), %r (rocket launcher status), %p (powerup status), %w (weapon status), %t (current time in level)",
	},
	{ "cl_locs_show", 0, "locs_show", "0", "shows defined locations for editing purposes" },
} :: { { any } }

-- the registration of one cvar_t of a client C file into host.cv (the C variable name)
function cl_main.RegisterCvar(def: { any })
	local var, flags, name, dflt, desc = def[1], def[2], def[3], def[4], def[5]
	local hcv = HOST().cv
	local c = hcv[var]
	if not c then
		c = cvar.static(flags, name, dflt, desc)
		hcv[var] = c
	end
	cvar.Cvar_RegisterVariable(c)
end
local function reg(var: string)
	for _, d in cl_main.CVARS do
		if d[1] == var then
			cl_main.RegisterCvar(d)
			return
		end
	end
	error("cl_main: no cvar_t " .. var, 0)
end

-- (a command whose function is not ported: logs once when run, as engine/host.luau's stubs)
local function stub(name: string): () -> ()
	return function()
		notPorted("command " .. name)
	end
end

-- qboolean noclip_anglehack (host_cmd.c L61): set by Host_Noclip_f, cleared by CL_ClearState, read by CL_Input
cl_main.noclip_anglehack = false

local function cvint(name: string, default: number): number
	local c = cvar.Cvar_FindVar(name)
	return if c then c.integer else default
end

--[[
=====================
CL_ClearState

=====================
]]
-- port: cl_main.c CL_ClearState L107-212 @xonotic-v0.8.6
function cl_main.CL_ClearState()
	local cl = client.cl
	local i
	local ent
	local protocol = lazy("protocol")
	local defaultstate = protocol.defaultstate
	local EntityState_Copy = protocol.EntityState_Copy

	hook("CL_VM_ShutDown", "csprogs.c")

	-- wipe the entire cl structure
	-- Mem_EmptyPool(cls.levelmempool) (no pools)
	client.CL_ClearStruct(cl)

	hook("S_StopAllSounds", "snd_main.c")

	-- reset the view zoom interpolation
	cl.mviewzoom[1], cl.mviewzoom[2] = 1, 1
	cl.sensitivityscale = 1.0

	-- enable rendering of the world and such
	cl.csqc_vidvars.drawworld = cvint("r_drawworld", 1) ~= 0 -- (r_drawworld, gl_rmain.c: static default 1)
	cl.csqc_vidvars.drawenginesbar = true
	cl.csqc_vidvars.drawcrosshair = true

	-- set up the float version of the stats array for easier access to float stats
	-- cl.statsf = (float *)cl.stats: client.statsf(i)

	cl.num_entities = 0
	cl.num_static_entities = 0
	cl.num_brushmodel_entities = 0

	-- tweak these if the game runs out
	cl.max_csqcrenderentities = 0
	cl.max_entities = MAX_ENITIES_INITIAL
	cl.max_static_entities = MAX_STATICENTITIES
	cl.max_effects = MAX_EFFECTS
	cl.max_beams = MAX_BEAMS
	cl.max_dlights = MAX_DLIGHTS
	cl.max_lightstyle = MAX_LIGHTSTYLES
	cl.max_brushmodel_entities = MAX_EDICTS
	cl.max_particles = MAX_PARTICLES_INITIAL -- grows dynamically
	cl.max_decals = MAX_DECALS_INITIAL -- grows dynamically
	cl.max_showlmps = 0

	cl.num_dlights = 0
	cl.num_effects = 0
	cl.num_beams = 0

	cl.csqcrenderentities = nil
	-- (the Mem_Alloc'd arrays: zeroed entries, 0-based)
	local entities = table.create(cl.max_entities)
	for k = 0, cl.max_entities - 1 do
		entities[k] = client.entity_New()
	end
	cl.entities = entities
	cl.entities_active = {} -- (unsigned char[max_brushmodel_entities], nil = 0)
	cl.static_entities = {} -- (entity_t[max_static_entities], created zeroed on use by CL_ParseStatic)
	cl.effects = {} -- (cl_effect_t[max_effects]: the effects code is not ported)
	local beams = {}
	for k = 0, cl.max_beams - 1 do
		beams[k] = { entity = 0, lightning = 0, model = nil, endtime = 0, start = { 0, 0, 0 }, ["end"] = { 0, 0, 0 } }
	end
	cl.beams = beams
	cl.dlights = {} -- (dlight_t[max_dlights]: the light code is not ported)
	local lightstyle = {}
	for k = 0, cl.max_lightstyle - 1 do
		lightstyle[k] = { length = 0, map = "" }
	end
	cl.lightstyle = lightstyle
	cl.brushmodel_entities = {} -- (int[max_brushmodel_entities])
	cl.particles = {} -- (particle_t[max_particles]: the particle code is not ported)
	cl.decals = {} -- (decal_t[max_decals]: the decal code is not ported)
	cl.showlmps = nil

	-- LordHavoc: have to set up the baseline info for alpha and other stuff
	i = 0
	while i < cl.max_entities do
		EntityState_Copy(cl.entities[i].state_baseline, defaultstate)
		EntityState_Copy(cl.entities[i].state_previous, defaultstate)
		EntityState_Copy(cl.entities[i].state_current, defaultstate)
		i += 1
	end

	-- if (IS_NEXUIZ_DERIVED(gamemode)): GAME_XONOTIC
	cl.playerstandmins[1], cl.playerstandmins[2], cl.playerstandmins[3] = -16, -16, -24
	cl.playerstandmaxs[1], cl.playerstandmaxs[2], cl.playerstandmaxs[3] = 16, 16, 45
	cl.playercrouchmins[1], cl.playercrouchmins[2], cl.playercrouchmins[3] = -16, -16, -24
	cl.playercrouchmaxs[1], cl.playercrouchmaxs[2], cl.playercrouchmaxs[3] = 16, 16, 25

	-- disable until we get textures for it
	hook("R_ResetSkyBox", "r_sky.c")

	ent = cl.entities[0]
	-- entire entity array was cleared, so just fill in a few fields
	ent.state_current.active = 1 -- true
	cl.worldmodel = nil
	ent.render.model = cl.worldmodel -- no world model yet
	ent.render.alpha = 1
	ent.render.flags = RENDER_SHADOW + RENDER_LIGHT
	ent.render.matrix = matrixlib.new()
	matrixlib.Matrix4x4_CreateFromQuakeEntity(ent.render.matrix, 0, 0, 0, 0, 0, 0, 1)
	ent.render.allowdecals = true
	hook("CL_UpdateRenderEntity", "cl_main.c, renderer", ent.render)

	-- noclip is turned off at start
	cl_main.noclip_anglehack = false

	-- mark all frames invalid for delta
	for k = 0, client.QW_UPDATE_BACKUP - 1 do
		cl.qw_deltasequence[k] = 0xFFFFFFFF -- memset -1 (unsigned int)
	end

	-- set bestweapon data back to Quake data
	hook("IN_BestWeapon_ResetData", "cl_input.c bestweapon")

	hook("CL_Screen_NewMap", "cl_screen.c")
end

-- port: cl_main.c CL_SetInfo L214-277 @xonotic-v0.8.6
function cl_main.CL_SetInfo(
	key: string,
	value: string,
	_send: boolean,
	allowstarkey: boolean,
	allowmodel: boolean,
	quiet: boolean
)
	local cls = client.cls
	local i
	local fail = false
	if not allowstarkey and string.sub(key, 1, 1) == "*" then
		fail = true
	end
	if not allowmodel and (libc.strcasecmp(key, "pmodel") == 0 or libc.strcasecmp(key, "emodel") == 0) then
		fail = true
	end
	i = 1
	while i <= #key do
		local c = string.byte(key, i)
		if common.ISWHITESPACE(c) or c == 34 then -- '\"'
			fail = true
		end
		i += 1
	end
	i = 1
	while i <= #value do
		local c = string.byte(value, i)
		if c == 13 or c == 10 or c == 34 then -- '\r' '\n' '\"'
			fail = true
		end
		i += 1
	end
	if fail then
		if not quiet then
			console.Con_Printf('Can\'t setinfo "%s" "%s"\n', key, value)
		end
		return
	end
	cls.userinfo = common.InfoString_SetValue(cls.userinfo, MAX_USERINFO_STRING, key, value)
	if cls.state == client.ca_connected and cls.netcon then
		local m = cls.netcon.message
		if cls.protocol == P.QUAKEWORLD then
			common.MSG_WriteByte(m, qw_clc_stringcmd)
			common.MSG_WriteString(m, libc.snprintf(1024, 'setinfo "%s" "%s"', key, value))
		elseif libc.strcasecmp(key, "name") == 0 then
			common.MSG_WriteByte(m, clc_stringcmd)
			common.MSG_WriteString(m, libc.snprintf(1024, 'name "%s"', value))
		elseif libc.strcasecmp(key, "playermodel") == 0 then
			common.MSG_WriteByte(m, clc_stringcmd)
			common.MSG_WriteString(m, libc.snprintf(1024, 'playermodel "%s"', value))
		elseif libc.strcasecmp(key, "playerskin") == 0 then
			common.MSG_WriteByte(m, clc_stringcmd)
			common.MSG_WriteString(m, libc.snprintf(1024, 'playerskin "%s"', value))
		elseif libc.strcasecmp(key, "topcolor") == 0 or libc.strcasecmp(key, "bottomcolor") == 0 then
			-- topcolor / bottomcolor (two C branches):
			-- don't send anything, the combined color code will be updated manually
			return
		elseif libc.strcasecmp(key, "rate") == 0 then
			common.MSG_WriteByte(m, clc_stringcmd)
			common.MSG_WriteString(m, libc.snprintf(1024, 'rate "%s"', value))
		elseif libc.strcasecmp(key, "rate_burstsize") == 0 then
			common.MSG_WriteByte(m, clc_stringcmd)
			common.MSG_WriteString(m, libc.snprintf(1024, 'rate_burstsize "%s"', value))
		end
	end
end

-- port: cl_main.c CL_ExpandEntities L279-302 @xonotic-v0.8.6
function cl_main.CL_ExpandEntities(num: number)
	local cl = client.cl
	local i, oldmaxentities
	if num >= cl.max_entities then
		if not cl.entities then
			error("Sys_Error: CL_ExpandEntities: cl.entities not initialized", 0)
		end
		if num >= MAX_EDICTS then
			error(libc.snprintf(1024, "Host_Error: CL_ExpandEntities: num %i >= %i", num, MAX_EDICTS), 0)
		end
		oldmaxentities = cl.max_entities
		cl.max_entities = band(num, bit32.bnot(255)) + 256
		-- (Mem_Alloc + memcpy + Mem_Free: the table keeps the old entries)
		local defaultstate = lazy("protocol").defaultstate
		local EntityState_Copy = lazy("protocol").EntityState_Copy
		i = oldmaxentities
		while i < cl.max_entities do
			local e = client.entity_New()
			cl.entities[i] = e
			EntityState_Copy(e.state_baseline, defaultstate)
			EntityState_Copy(e.state_previous, defaultstate)
			EntityState_Copy(e.state_current, defaultstate)
			i += 1
		end
	end
end

-- port: cl_main.c CL_ExpandCSQCRenderEntities L304-326 @xonotic-v0.8.6
-- (the table growth only: the renderer's r_refdef.scene.entities pointers into the old array are not held)
function cl_main.CL_ExpandCSQCRenderEntities(num: number)
	local cl = client.cl
	local i
	local oldmaxcsqcrenderentities
	if num >= cl.max_csqcrenderentities then
		if num >= MAX_EDICTS then
			error(libc.snprintf(1024, "Host_Error: CL_ExpandEntities: num %i >= %i", num, MAX_EDICTS), 0)
		end
		oldmaxcsqcrenderentities = cl.max_csqcrenderentities
		local oldcsqcrenderentities = cl.csqcrenderentities
		cl.max_csqcrenderentities = band(num, bit32.bnot(255)) + 256
		local t = table.create(cl.max_csqcrenderentities)
		i = 0
		while i < cl.max_csqcrenderentities do
			t[i] = if oldcsqcrenderentities and i < oldmaxcsqcrenderentities
				then oldcsqcrenderentities[i]
				else client.entity_render_New()
			i += 1
		end
		cl.csqcrenderentities = t
		-- (the r_refdef.scene.entities pointer fix-up loop: the renderer is not ported)
	end
end

--[[
=====================
CL_Disconnect

Sends a disconnect message to the server
This is also called on Host_Error, so it shouldn't cause any errors
=====================
]]
-- port: cl_main.c CL_Disconnect L336-402 @xonotic-v0.8.6
function cl_main.CL_Disconnect()
	local cls = client.cls
	local cl = client.cl
	if cls.state == client.ca_dedicated then
		return
	end

	if COM_CheckParm("-profilegameonly") ~= 0 then
		hook("Sys_AllowProfiling", "sys", false)
	end

	hook("Curl_Clear_forthismap", "libcurl.c")

	console.Con_DPrintf("CL_Disconnect\n")

	cvar.Cvar_SetValueQuick(CV("csqc_progcrc"), -1)
	cvar.Cvar_SetValueQuick(CV("csqc_progsize"), -1)
	hook("CL_VM_ShutDown", "csprogs.c")
	-- stop sounds (especially looping!)
	hook("S_StopAllSounds", "snd_main.c")

	cl.parsingtextexpectingpingforscores = 0 -- just in case no reply has come yet

	-- clear contents blends
	cl.cshifts[0].percent = 0
	cl.cshifts[1].percent = 0
	cl.cshifts[2].percent = 0
	cl.cshifts[3].percent = 0

	cl.worldmodel = nil

	lazy("cl_parse").CL_Parse_ErrorCleanUp()

	if cls.demoplayback then
		hook("CL_StopPlayback", "cl_demo.c")
	elseif cls.netcon then
		if cls.demorecording then
			hook("CL_Stop_f", "cl_demo.c")
		end

		-- send disconnect message 3 times to improve chances of server
		-- receiving it (but it still fails sometimes)
		local buf = common.SZ_New(8) -- (memset 0, data = bufdata[8])
		if cls.protocol == P.QUAKEWORLD then
			console.Con_DPrint("Sending drop command\n")
			common.MSG_WriteByte(buf, qw_clc_stringcmd)
			common.MSG_WriteString(buf, "drop")
		else
			console.Con_DPrint("Sending clc_disconnect\n")
			common.MSG_WriteByte(buf, clc_disconnect)
		end
		netconn.NetConn_SendUnreliableMessage(cls.netcon, buf, cls.protocol, 10000, 0, false)
		netconn.NetConn_SendUnreliableMessage(cls.netcon, buf, cls.protocol, 10000, 0, false)
		netconn.NetConn_SendUnreliableMessage(cls.netcon, buf, cls.protocol, 10000, 0, false)
		netconn.NetConn_Close(cls.netcon)
		cls.netcon = nil
	end
	cls.state = client.ca_disconnected
	client.CL_StateChanged()
	cl.islocalgame = false

	cls.demoplayback = false
	cls.timedemo = false
	cls.signon = 0
end

-- port: cl_main.c CL_Disconnect_f L404-409 @xonotic-v0.8.6
function cl_main.CL_Disconnect_f()
	cl_main.CL_Disconnect()
	if (server.sv :: any).active then
		hook("Host_ShutdownServer", "host.c")
	end
end

--[[
=====================
CL_EstablishConnection

Host should be either "local" or a net address
=====================
]]
-- port: cl_main.c CL_EstablishConnection L421-478 @xonotic-v0.8.6
function cl_main.CL_EstablishConnection(host: string, firstarg: number)
	local cls = client.cls
	if cls.state == client.ca_dedicated then
		return
	end

	-- don't connect to a server if we're benchmarking a demo
	if COM_CheckParm("-benchmark") ~= 0 then
		return
	end

	-- clear menu's connect error message
	hook("M_Update_Return_Reason", "menu.c", "")
	cls.demonum = -1

	-- stop demo loop in case this fails
	if cls.demoplayback then
		hook("CL_StopPlayback", "cl_demo.c")
	end

	-- if downloads are running, cancel their finishing action
	hook("Curl_Clear_forthismap", "libcurl.c")

	-- make sure the client ports are open before attempting to connect
	netconn.NetConn_UpdateSockets()

	local ok = lhnet.LHNETADDRESS_FromString(cls.connect_address, host, 26000) ~= 0
	if ok then
		cls.connect_mysocket = netconn.NetConn_ChooseClientSocketForAddress(cls.connect_address)
		ok = cls.connect_mysocket ~= nil
	end
	if ok then
		cls.connect_trying = true
		cls.connect_remainingtries = 3
		cls.connect_nextsendtime = 0

		-- only NOW, set connect_userinfo
		if firstarg >= 0 then
			local i
			cls.connect_userinfo = ""
			i = firstarg
			while i + 2 <= cmd.Cmd_Argc() do
				cls.connect_userinfo = common.InfoString_SetValue(
					cls.connect_userinfo,
					MAX_USERINFO_STRING,
					cmd.Cmd_Argv(i),
					cmd.Cmd_Argv(i + 1)
				)
				i += 2
			end
		elseif firstarg < -1 then
			-- -1: keep as is (reconnect)
			-- -2: clear
			cls.connect_userinfo = ""
		end

		hook("M_Update_Return_Reason", "menu.c", "Trying to connect...")
	else
		console.Con_Print("Unable to find a suitable network socket to connect to server.\n")
		hook("M_Update_Return_Reason", "menu.c", "No network")
	end
end

-- port: cl_main.c CL_Init L2690-2802 @xonotic-v0.8.6
function cl_main.CL_Init()
	-- cls.levelmempool / cls.permanentmempool (no pools)

	-- memset(&r_refdef, 0, sizeof(r_refdef)); the scene entity / temp entity arrays: the renderer
	notPorted("r_refdef scene setup of CL_Init (renderer)")

	lazy("cl_input").CL_InitInput()

	--
	-- register our commands
	--
	-- (cvar_t of cl_input.c)
	local cl_input = lazy("cl_input")
	cl_input.reg("cl_upspeed")
	cl_input.reg("cl_forwardspeed")
	cl_input.reg("cl_backspeed")
	cl_input.reg("cl_sidespeed")
	cl_input.reg("cl_movespeedkey")
	cl_input.reg("cl_yawspeed")
	cl_input.reg("cl_pitchspeed")
	cl_input.reg("cl_anglespeedkey")
	reg("cl_shownet")
	reg("cl_nolerp")
	reg("cl_lerpexcess")
	reg("cl_lerpanim_maxdelta_server")
	reg("cl_lerpanim_maxdelta_framegroups")
	reg("cl_deathfade")
	reg("lookspring")
	reg("lookstrafe")
	reg("sensitivity")
	reg("freelook")

	reg("m_pitch")
	reg("m_yaw")
	reg("m_forward")
	reg("m_side")

	reg("cl_itembobspeed")
	reg("cl_itembobheight")

	local AddCommand = cmd.Cmd_AddCommand
	AddCommand("entities", stub("entities"), "print information on network entities known to client")
	-- (a dedicated host registered "disconnect" with the same function already, host.c L1280-1281: the table of
	-- engine/_port/sv_init_defs.luau is the dedicated path)
	if not cmd.Cmd_Exists("disconnect") then
		AddCommand(
			"disconnect",
			cl_main.CL_Disconnect_f,
			"disconnect from server (or disconnect all clients if running a server)"
		)
	end
	AddCommand("record", stub("record"), "record a demo")
	AddCommand("stop", stub("stop"), "stop recording or playing a demo")
	AddCommand("playdemo", stub("playdemo"), "watch a demo file")
	AddCommand(
		"timedemo",
		stub("timedemo"),
		"play back a demo as fast as possible and save statistics to benchmark.log"
	)

	-- Support Client-side Model Index List
	AddCommand(
		"cl_modelindexlist",
		stub("cl_modelindexlist"),
		"list information on all models in the client modelindex"
	)
	-- Support Client-side Sound Index List
	AddCommand("cl_soundindexlist", stub("cl_soundindexlist"), "list all sounds in the client soundindex")

	reg("cl_autodemo")
	reg("cl_autodemo_nameformat")
	reg("cl_autodemo_delete")

	AddCommand(
		"fog",
		stub("fog"),
		"set global fog parameters (density red green blue [alpha [mindist [maxdist [top [fadedepth]]]]])"
	)
	AddCommand(
		"fog_heighttexture",
		stub("fog_heighttexture"),
		"set global fog parameters (density red green blue alpha mindist maxdist top depth textures/mapname/fogheight.tga)"
	)

	-- LordHavoc: added pausedemo
	AddCommand(
		"pausedemo",
		stub("pausedemo"),
		"pause demo playback (can also safely pause demo recording if using QUAKE, QUAKEDP or NEHAHRAMOVIE protocol, useful for making movies)"
	)

	AddCommand("cl_areastats", stub("cl_areastats"), "prints statistics on entity culling during collision traces")

	reg("r_draweffects")
	reg("cl_explosions_alpha_start")
	reg("cl_explosions_alpha_end")
	reg("cl_explosions_size_start")
	reg("cl_explosions_size_end")
	reg("cl_explosions_lifetime")
	reg("cl_stainmaps")
	reg("cl_stainmaps_clearonload")
	reg("cl_beams_polygons")
	reg("cl_beams_quakepositionhack")
	reg("cl_beams_instantaimhack")
	reg("cl_beams_lightatend")
	reg("cl_noplayershadow")
	reg("cl_dlights_decayradius")
	reg("cl_dlights_decaybrightness")

	reg("cl_prydoncursor")
	reg("cl_prydoncursor_notrace")

	reg("cl_deathnoviewmodel")

	-- for QW connections
	reg("qport")
	-- (rand() * RAND_MAX + rand()) & 0xffff in int: the product wraps (x86), only the low 16 bits are kept, which
	-- the wrap does not change; the left rand() is taken first
	local r1 = libc.rand()
	local r2 = libc.rand()
	cvar.Cvar_SetValueQuick(CV("qport"), ((r1 % 65536) * (libc.RAND_MAX % 65536) + r2) % 65536)

	AddCommand("timerefresh", stub("timerefresh"), "turn quickly and print rendering statistcs")

	reg("cl_locs_enable")
	reg("cl_locs_show")
	AddCommand(
		"locs_add",
		stub("locs_add"),
		'add a point or box location (usage: x y z[ x y z] "name", if two sets of xyz are supplied it is a box, otherwise point)'
	)
	AddCommand(
		"locs_removenearest",
		stub("locs_removenearest"),
		"remove the nearest point or box (note: you need to be very near a box to remove it)"
	)
	AddCommand("locs_clear", stub("locs_clear"), "remove all loc points/boxes")
	AddCommand("locs_reload", stub("locs_reload"), "reload .loc file for this map")
	AddCommand(
		"locs_save",
		stub("locs_save"),
		"save .loc file for this map containing currently defined points and boxes"
	)

	lazy("cl_parse").CL_Parse_Init()
	notPorted("CL_Particles_Init (cl_particles.c)")
	notPorted("CL_Screen_Init (cl_screen.c)")
	notPorted("CL_MeshEntities_Init (cl_main.c)")

	notPorted("CL_Video_Init (cl_video.c)")
end

-- the `disconnect` console command (CL_Disconnect_f): engine/host.luau registers host_cmd.PORTED's function
host_cmd.PORTED.disconnect = cl_main.CL_Disconnect_f

return cl_main
