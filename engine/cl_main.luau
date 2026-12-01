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
	through cl_main.hooks.<C name>, then engine/cl_parse.luau's hooks of the same name (nil = log `NOT YET PORTED:
	<name>` once): S_StopAllSounds (snd_main.c), R_ResetSkyBox (r_sky.c), IN_BestWeapon_ResetData (cl_input.c
	bestweapon data), CL_StopPlayback / CL_Stop_f (cl_demo.c), M_Update_Return_Reason (menu.c),
	Curl_Clear_forthismap (libcurl.c), Host_ShutdownServer (host.c), Sys_AllowProfiling (sys),
	CL_ParticleTrail(effectnameindex, pcount, originmins, originmaxs, velocitymins, velocitymaxs, ent, palettecolor,
	spawndlight, spawnparticles, tintmins, tintmaxs, fade) (cl_particles.c), CL_Beam_AddPolygons(beam)
	(r_lightning.c).
	The render side (C order): CL_UpdateRenderEntity, CL_LerpPoint, CL_ClearTempEntities, CL_NewTempEntity,
	CL_Effect, CL_AllocLightFlash, CL_DecayLightFlashes, CL_RelinkLightFlashes, CL_AddQWCTFFlagModel,
	CL_SetEntityColormapColors, CL_UpdateNetworkEntity, CL_UpdateNetworkEntityTrail, CL_UpdateViewEntities,
	CL_UpdateNetworkCollisionEntities, CL_UpdateNetworkEntities, CL_UpdateViewModel, CL_LinkNetworkEntity,
	CL_RelinkWorld, CL_RelinkStaticEntities, CL_RelinkNetworkEntities, CL_RelinkEffects, CL_Beam_CalculatePositions,
	CL_RelinkBeams, CL_RelinkQWNails, CL_LerpPlayer, CSQC_RelinkAllEntities, CL_UpdateWorld, CL_PauseDemo_f,
	CL_UpdateEntityShading_GetDirectedFullbright, CL_UpdateEntityShading_Entity, CL_UpdateEntityShading. The scene
	is engine/render.luau's r_refdef (render.h r_refdef_t); lights are light records handed to
	render.R_RTLight_Update; R_CompleteLightPoint (light sampling) is render.R_CompleteLightPoint (the backend's:
	model_brush.luau has no LightPoint). cl.dlights / cl.effects are 0-based dlight_t / cl_effect_t tables (nil =
	zeroed). viewmodelmatrix_withbob / _nobob: cl_main.viewmodelmatrix(name) (shared with engine/clvm_cmds.luau).
	cl_main.InstallHooks (run by CL_Init) sets the csprogs / cl_parse / cl_input / clvm_cmds hooks that name these
	functions (and engine/render.luau's / engine/view.luau's).
	NOT YET PORTED (stubs with the C names, logged once): CL_MeshEntities_Restart / _Init / _AddToScene / _Reset
	(model_shared.c Mod_Mesh_* is not ported); NOT PORTED here: CL_PrintEntities_f, CL_ModelIndexList_f,
	CL_SoundIndexList_f, CL_Fog_f, CL_Fog_HeightTexture_f, CL_TimeRefresh_f, CL_AreaStats_f, the CL_Locs_*
	functions, CL_Shutdown; their console commands are registered by CL_Init as stubs that log `NOT YET PORTED:
	command <name>`.
]]
local client = require("./client")
local cmd = require("./cmd")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local libc = require("./_port/libc")
local libm = require("./_port/libm")
local lhnet = require("./lhnet")
local mathlib = require("./mathlib")
local matrixlib = require("./matrixlib")
local netconn = require("./netconn")
local server = require("./server")
local host_cmd = require("./host_cmd")

local cl_main = {}

local P = common.PROTOCOL
local band, bor = bit32.band, bit32.bor
local R = f32.round
local toint = libc.toint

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

-- the functions of other (not ported) C files cl_main.c calls: nil = NOT YET PORTED
cl_main.hooks = {} :: { [string]: any }
local function hook(name: string, where: string, ...: any): any
	local f = cl_main.hooks[name]
	if not f then
		-- (engine/cl_parse.luau declares the same C names: one backend function serves both)
		local cp = lazy("cl_parse")
		f = cp.hooks and cp.hooks[name]
	end
	if f then
		return f(...)
	end
	notPorted(name .. " (" .. where .. ")")
	return nil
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

	lazy("csprogs").CL_VM_ShutDown()

	-- wipe the entire cl structure
	-- Mem_EmptyPool(cls.levelmempool) (no pools)
	client.CL_ClearStruct(cl)
	cl.viewent = client.entity_New() -- (entity_t viewent of the zeroed cl)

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
	cl.particles = {} -- (particle_t[max_particles], 0-based, nil = zeroed: engine/cl_particles.luau)
	cl.decals = {} -- (decal_t[max_decals], 0-based, nil = zeroed: engine/cl_particles.luau)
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
	cl_main.CL_UpdateRenderEntity(ent.render)

	-- noclip is turned off at start
	cl_main.noclip_anglehack = false

	-- mark all frames invalid for delta
	for k = 0, client.QW_UPDATE_BACKUP - 1 do
		cl.qw_deltasequence[k] = 0xFFFFFFFF -- memset -1 (unsigned int)
	end

	-- set bestweapon data back to Quake data
	hook("IN_BestWeapon_ResetData", "cl_input.c bestweapon")

	lazy("cl_screen").CL_Screen_NewMap()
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
	lazy("csprogs").CL_VM_ShutDown()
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

--[[
===============================================================================

	The render side of cl_main.c: entity lerp / relink into render.r_refdef.scene, light flashes, effects,
	beams, the client world update and the entity shading (C order).

===============================================================================
]]

local function RENDER(): any
	return lazy("render")
end
local function cvval(name: string, dflt: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.value else dflt
end
-- bound(min, num, max) of mathlib.h (NaN goes to min)
local function bound(mn: number, num: number, mx: number): number
	return if num >= mn then (if num < mx then num else mx) else mn
end
local function CL_GetModelByIndex(i: number): any
	return lazy("cl_collision").CL_GetModelByIndex(i)
end
local function Matrix4x4_OriginFromMatrix(m: any, out: { number })
	local a = (m or matrixlib.new()).m
	out[1], out[2], out[3] = a[1][4], a[2][4], a[3][4]
end
local function setv3(d: { number }, x: number, y: number, z: number)
	d[1], d[2], d[3] = x, y, z
end
-- the matrix4x4_t member of an entity_render_t (nil = zeroed: created on first write)
local function rmatrix(r: any, field: string): any
	local m = r[field]
	if not m then
		m = matrixlib.new()
		r[field] = m
	end
	return m
end

-- protocol.h / client.h / quakedef.h constants of the render side
local EF_BRIGHTFIELD, EF_BRIGHTLIGHT, EF_DIMLIGHT, EF_NODRAW = 1, 4, 8, 16
local EF_ADDITIVE, EF_BLUE, EF_RED, EF_NOGUNBOB, EF_FULLBRIGHT = 32, 64, 128, 256, 512
local EF_FLAME, EF_STARDUST, EF_NOSHADOW, EF_NODEPTHTEST, EF_SELECTABLE = 1024, 2048, 4096, 8192, 16384
local EF_DOUBLESIDED, EF_NOSELFSHADOW, EF_DYNAMICMODELLIGHT = 32768, 65536, 131072
local EF_ROCKET, EF_GRENADE, EF_GIB, EF_ROTATE = 16777216, 33554432, 67108864, 134217728
local EF_TRACER, EF_ZOMGIB, EF_TRACER2, EF_TRACER3 = 268435456, 536870912, 1073741824, 0x80000000
local INTEF_FLAG1QW, INTEF_FLAG2QW = 1, 2
local PFLAGS_NOSHADOW, PFLAGS_CORONA, PFLAGS_FULLDYNAMIC = 1, 2, 128
local RENDER_GLOWTRAIL, RENDER_VIEWMODEL, RENDER_EXTERIORMODEL, RENDER_COLORMAPPED = 2, 4, 8, 32
local RENDER_COMPLEXANIMATION, RENDER_CUSTOMIZEDMODELLIGHT, RENDER_NOSELFSHADOW = 128, 4096, 262144
local RENDER_EQUALIZE, RENDER_NODEPTHTEST, RENDER_ADDITIVE, RENDER_DOUBLESIDED = 524288, 1048576, 2097152, 4194304
local RENDER_DYNAMICMODELLIGHT = 8388608
local LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE = 1, 2
local MOVE_NOMONSTERS = 1
local SUPERCONTENTS_SOLID, SUPERCONTENTS_SKY = 0x01, 0x10
local STAT_HEALTH, STAT_WEAPON, STAT_WEAPONFRAME, STAT_ITEMS = 0, 2, 5, 15
local IT_INVISIBILITY = 524288
local ENTMASK_ENGINE, ENTMASK_ENGINEVIEWMODELS = 1, 2 -- csprogs.h
local LP_LIGHTMAP, LP_RTWORLD, LP_DYNLIGHT = 1, 2, 4 -- r_shadow.h
local SPR_OVERHEAD = 7 -- spritegn.h
local MATERIALFLAG_FULLBRIGHT = 0x20 -- model_brush.h
local M_PI = 3.14159265358979323846
-- effectnameindex_t (client.h L1701-1740)
local EFFECT_NONE, EFFECT_EF_FLAME, EFFECT_EF_STARDUST = 0, 16, 24
local EFFECT_TR_ROCKET, EFFECT_TR_GRENADE, EFFECT_TR_BLOOD, EFFECT_TR_WIZSPIKE = 25, 26, 27, 28
local EFFECT_TR_SLIGHTBLOOD, EFFECT_TR_KNIGHTSPIKE, EFFECT_TR_VORESPIKE = 29, 30, 31
local EFFECT_TR_NEHAHRASMOKE, EFFECT_TR_NEXUIZPLASMA, EFFECT_TR_GLOWTRAIL = 32, 33, 34
local vec3_origin = { 0, 0, 0 }

-- CL_ParticleTrail (cl_particles.c, not ported): the hook of the same name
local function CL_ParticleTrail(
	effectnameindex: number,
	pcount: number,
	originmins: { number },
	originmaxs: { number },
	velocitymins: { number },
	velocitymaxs: { number },
	ent: any,
	palettecolor: number,
	spawndlight: boolean,
	spawnparticles: boolean,
	tintmins: any,
	tintmaxs: any,
	fade: number
)
	hook(
		"CL_ParticleTrail",
		"cl_particles.c",
		effectnameindex,
		pcount,
		originmins,
		originmaxs,
		velocitymins,
		velocitymaxs,
		ent,
		palettecolor,
		spawndlight,
		spawnparticles,
		tintmins,
		tintmaxs,
		fade
	)
end

-- R_RTLight_Update (r_shadow.c): engine/render.luau fills the light record and calls the backend
local function R_RTLight_Update(rtlight: any, ...: any)
	RENDER().R_RTLight_Update(rtlight, ...)
end

--[[
===============
CL_UpdateRenderEntity

Updates inversematrix, animation interpolation factors, scale, and mins/maxs
===============
]]
-- port: cl_main.c CL_UpdateRenderEntity L558-609 @xonotic-v0.8.6 (#else branches: row-major matrices)
function cl_main.CL_UpdateRenderEntity(ent: any)
	local org = { 0, 0, 0 }
	local scale
	local model = ent.model
	local matrix = rmatrix(ent, "matrix")
	-- update the inverse matrix for the renderer
	matrixlib.Matrix4x4_Invert_Simple(rmatrix(ent, "inversematrix"), matrix)
	-- update the animation blend state
	lazy("prvm_cmds").VM_FrameBlendFromFrameGroupBlend(ent.frameblend, ent.framegroupblend, ent.model, client.cl.time)
	-- we need the matrix origin to center the box
	Matrix4x4_OriginFromMatrix(matrix, org)
	-- update entity->render.scale because the renderer needs it
	scale = R(lazy("prvm_cmds").Matrix4x4_ScaleFromMatrix(matrix))
	ent.scale = scale
	local mins, maxs = ent.mins, ent.maxs
	if model then
		-- NOTE: this directly extracts vector components from the matrix, which relies on the matrix orientation!
		local m = matrix.m
		local lo, hi
		if m[3][1] ~= 0 or m[3][2] ~= 0 then
			-- pitch or roll
			lo, hi = model.rotatedmins, model.rotatedmaxs
		elseif m[1][2] ~= 0 or m[2][1] ~= 0 then
			-- yaw
			lo, hi = model.yawmins, model.yawmaxs
		else
			lo, hi = model.normalmins, model.normalmaxs
		end
		for k = 1, 3 do
			mins[k] = R(org[k] + R(scale * lo[k]))
			maxs[k] = R(org[k] + R(scale * hi[k]))
		end
	else
		mins[1] = R(org[1] - 16)
		mins[2] = R(org[2] - 16)
		mins[3] = R(org[3] - 16)
		maxs[1] = R(org[1] + 16)
		maxs[2] = R(org[2] + 16)
		maxs[3] = R(org[3] + 16)
	end
end

--[[
===============
CL_LerpPoint

Determines the fraction between the last two messages that the objects
should be put at.
===============
]]
-- port: cl_main.c CL_LerpPoint L619-635 @xonotic-v0.8.6
local function CL_LerpPoint(): number
	local cl = client.cl
	local f

	if cvint("cl_nettimesyncboundmode", 0) == 1 then
		cl.time = bound(cl.mtime[2], cl.time, cl.mtime[1])
	end

	-- LordHavoc: lerp in listen games as the server is being capped below the client (usually)
	if cl.mtime[1] <= cl.mtime[2] then
		cl.time = cl.mtime[1]
		return 1
	end

	f = R((cl.time - cl.mtime[2]) / (cl.mtime[1] - cl.mtime[2]))
	return bound(0, f, R(1 + cvval("cl_lerpexcess", 0)))
end
cl_main.CL_LerpPoint = CL_LerpPoint

-- port: cl_main.c CL_ClearTempEntities L637-648 @xonotic-v0.8.6
function cl_main.CL_ClearTempEntities()
	local scene = RENDER().r_refdef.scene
	scene.numtempentities = 0
	-- grow tempentities buffer on request
	if scene.expandtempentities then
		console.Con_Printf(
			"CL_NewTempEntity: grow maxtempentities from %i to %i\n",
			scene.maxtempentities,
			scene.maxtempentities * 2
		)
		scene.maxtempentities *= 2
		-- (Mem_Realloc: the table keeps the entries)
		scene.expandtempentities = false
	end
end

-- port: cl_main.c CL_NewTempEntity L650-670 @xonotic-v0.8.6
function cl_main.CL_NewTempEntity(shadertime: number): any
	local scene = RENDER().r_refdef.scene
	local render

	if scene.numentities >= scene.maxentities then
		return nil
	end
	if scene.numtempentities >= scene.maxtempentities then
		scene.expandtempentities = true -- will be reallocated next frame since current frame may have pointers set already
		return nil
	end
	-- (memset(render, 0, sizeof(*render)): a zeroed entity_render_t)
	render = client.entity_render_New()
	scene.tempentities[scene.numtempentities] = render
	scene.numtempentities += 1
	scene.entities[scene.numentities + 1] = render
	scene.numentities += 1

	render.shadertime = shadertime
	render.alpha = 1
	setv3(render.colormod, 1, 1, 1)
	setv3(render.glowmod, 1, 1, 1)
	return render
end

-- port: cl_main.c CL_Effect L672-706 @xonotic-v0.8.6 (cl.effects[i]: 0-based cl_effect_t, nil = zeroed)
function cl_main.CL_Effect(
	org: { number },
	modelindex: number,
	startframe: number,
	framecount: number,
	framerate: number
)
	local cl = client.cl
	local i
	local e
	if modelindex == 0 then -- sanity check
		return
	end
	if framerate < 1 then
		console.Con_Printf("CL_Effect: framerate %f is < 1\n", framerate)
		return
	end
	if framecount < 1 then
		console.Con_Printf("CL_Effect: framecount %i is < 1\n", framecount)
		return
	end
	i = 0
	while i < cl.max_effects do
		e = cl.effects[i]
		if e and e.active ~= 0 then
			i += 1
			continue
		end
		e = {
			active = 1,
			origin = { org[1], org[2], org[3] },
			modelindex = modelindex,
			starttime = cl.time,
			startframe = startframe,
			endframe = startframe + framecount,
			framerate = R(framerate),
			frame = 0,
			frame1time = cl.time,
			frame2time = cl.time,
		}
		cl.effects[i] = e
		cl.num_effects = if cl.num_effects > i + 1 then cl.num_effects else i + 1
		break
	end
end

-- port: cl_main.c CL_AllocLightFlash L708-757 @xonotic-v0.8.6 (cl.dlights[i]: 0-based dlight_t, nil = zeroed)
function cl_main.CL_AllocLightFlash(
	ent: any,
	matrix: any,
	radius: number,
	red: number,
	green: number,
	blue: number,
	decay: number,
	lifetime: number,
	cubemapnum: number,
	style: number,
	shadowenable: number,
	corona: number,
	coronasizescale: number,
	ambientscale: number,
	diffusescale: number,
	specularscale: number,
	flags: number
)
	local cl = client.cl
	local i
	local dl

	-- then look for anything else
	i = 0
	while i < cl.max_dlights do
		dl = cl.dlights[i]
		if not dl or dl.radius == 0 then
			break
		end
		i += 1
	end

	-- unable to find one
	if i == cl.max_dlights then
		return
	end

	-- memset (dl, 0, sizeof(*dl));
	dl = {
		die = 0,
		ent = nil,
		origin = { 0, 0, 0 },
		angles = { 0, 0, 0 },
		matrix = matrixlib.new(),
		color = { 0, 0, 0 },
		cubemapname = "",
		selected = 0,
		radius = 0,
		decay = 0,
		intensity = 0,
		initialradius = 0,
		initialcolor = { 0, 0, 0 },
		style = 0,
		shadow = 0,
		corona = 0,
		coronasizescale = 0,
		ambientscale = 0,
		diffusescale = 0,
		specularscale = 0,
		flags = 0,
		rtlight = {},
	}
	cl.dlights[i] = dl
	cl.num_dlights = if cl.num_dlights > i + 1 then cl.num_dlights else i + 1
	matrixlib.Matrix4x4_Normalize(dl.matrix, matrix)
	dl.ent = ent
	Matrix4x4_OriginFromMatrix(dl.matrix, dl.origin)
	lazy("cl_collision").CL_FindNonSolidLocation(dl.origin, dl.origin, 6)
	matrixlib.Matrix4x4_SetOrigin(dl.matrix, dl.origin[1], dl.origin[2], dl.origin[3])
	dl.radius = R(radius)
	dl.color[1] = R(red)
	dl.color[2] = R(green)
	dl.color[3] = R(blue)
	dl.initialradius = R(radius)
	dl.initialcolor[1] = R(red)
	dl.initialcolor[2] = R(green)
	dl.initialcolor[3] = R(blue)
	dl.decay = R(decay / radius) -- changed decay to be a percentage decrease
	dl.intensity = 1 -- this is what gets decayed
	if lifetime ~= 0 then
		dl.die = R(cl.time + lifetime)
	else
		dl.die = 0
	end
	if cubemapnum > 0 then
		dl.cubemapname = libc.snprintf(64, "cubemaps/%i", cubemapnum)
	else
		dl.cubemapname = ""
	end
	dl.style = style
	dl.shadow = shadowenable
	dl.corona = R(corona)
	dl.flags = flags
	dl.coronasizescale = R(coronasizescale)
	dl.ambientscale = R(ambientscale)
	dl.diffusescale = R(diffusescale)
	dl.specularscale = R(specularscale)
end

-- port: cl_main.c CL_DecayLightFlashes L759-789 @xonotic-v0.8.6
function cl_main.CL_DecayLightFlashes()
	local cl = client.cl
	local i, oldmax
	local dl
	local time

	time = R(bound(0, cl.time - cl.oldtime, 0.1))
	oldmax = cl.num_dlights
	cl.num_dlights = 0
	i = 0
	while i < oldmax do
		dl = cl.dlights[i]
		if dl and dl.radius ~= 0 then
			dl.intensity = R(dl.intensity - R(time * dl.decay))
			if cl.time < dl.die and dl.intensity > 0 then
				if cvint("cl_dlights_decayradius", 1) ~= 0 then
					dl.radius = R(dl.initialradius * dl.intensity)
				else
					dl.radius = dl.initialradius
				end
				if cvint("cl_dlights_decaybrightness", 1) ~= 0 then
					for k = 1, 3 do
						dl.color[k] = R(dl.initialcolor[k] * dl.intensity)
					end
				else
					for k = 1, 3 do
						dl.color[k] = dl.initialcolor[k]
					end
				end
				cl.num_dlights = i + 1
			else
				dl.radius = 0
			end
		end
		i += 1
	end
end

-- port: cl_main.c CL_RelinkLightFlashes L792-857 @xonotic-v0.8.6
-- (engine quirk kept: (i-1) % length is -1 when cl.time * 10 < 1, C then reads map[-1]; here that byte is 0)
function cl_main.CL_RelinkLightFlashes()
	local cl = client.cl
	local scene = RENDER().r_refdef.scene
	local i, j, k, l
	local dl
	local frac, f
	local tempmatrix = matrixlib.new()
	local MAX_DLIGHTS_ = MAX_DLIGHTS

	if cvint("r_dynamic", 1) ~= 0 then
		i = 0
		while i < cl.num_dlights and scene.numlights < MAX_DLIGHTS_ do
			dl = cl.dlights[i]
			if dl and dl.radius ~= 0 then
				matrixlib.Matrix4x4_Copy(tempmatrix, dl.matrix)
				lazy("prvm_cmds").Matrix4x4_Scale(tempmatrix, dl.radius, 1)
				-- we need the corona fading to be persistent
				R_RTLight_Update(
					dl.rtlight,
					false,
					tempmatrix,
					dl.color,
					dl.style,
					dl.cubemapname,
					dl.shadow ~= 0,
					dl.corona,
					dl.coronasizescale,
					dl.ambientscale,
					dl.diffusescale,
					dl.specularscale,
					dl.flags
				)
				scene.lights[scene.numlights] = dl.rtlight
				scene.numlights += 1
			end
			i += 1
		end
	end

	if not cl.lightstyle then
		for jj = 0, cl.max_lightstyle - 1 do
			scene.rtlightstylevalue[jj] = 1
			scene.lightstylevalue[jj] = 256
		end
		return
	end

	-- light animations
	-- 'm' is normal light, 'a' is no light, 'z' is double bright
	f = cl.time * 10
	i = toint(math.floor(f))
	frac = R(f - i)
	local lerpstyles = cvint("r_lerplightstyles", 0)
	j = 0
	while j < cl.max_lightstyle do
		local ls = cl.lightstyle[j]
		if ls.length == 0 then
			scene.rtlightstylevalue[j] = 1
			scene.lightstylevalue[j] = 256
			j += 1
			continue
		end
		-- static lightstyle "=value"
		if string.sub(ls.map, 1, 1) == "=" then
			scene.rtlightstylevalue[j] = R(libc.atof(string.sub(ls.map, 2)))
			if lerpstyles ~= 0 or (toint(f) - f) < 0.01 then
				scene.lightstylevalue[j] = band(toint(scene.rtlightstylevalue[j]), 0xFFFF)
			end
			j += 1
			continue
		end
		k = math.fmod(i, ls.length)
		l = math.fmod(i - 1, ls.length)
		k = (string.byte(ls.map, k + 1) or 0) - 97
		l = (string.byte(ls.map, l + 1) or 0) - 97
		-- rtlightstylevalue is always interpolated because it has no bad
		-- consequences for performance
		-- lightstylevalue is subject to a cvar for performance reasons;
		-- skipping lightmap updates on most rendered frames substantially
		-- improves framerates (but makes light fades look bad)
		local mix = R(R(k * frac) + R(l * R(1 - frac)))
		scene.rtlightstylevalue[j] = R(mix * R(22 / 256.0))
		scene.lightstylevalue[j] = if lerpstyles ~= 0 then band(toint(R(mix * 22)), 0xFFFF) else k * 22
		j += 1
	end
end

-- port: cl_main.c CL_AddQWCTFFlagModel L859-911 @xonotic-v0.8.6
-- selene: allow(if_same_then_else)
local function CL_AddQWCTFFlagModel(player: any, skin: number)
	local frame = player.render.framegroupblend[1].frame
	local f
	local flagrender
	local flagmatrix = matrixlib.new()

	-- this code taken from QuakeWorld
	f = 14
	if frame >= 29 and frame <= 40 then
		if frame >= 29 and frame <= 34 then -- axpain
			if frame == 29 then
				f = f + 2
			elseif frame == 30 then
				f = f + 8
			elseif frame == 31 then
				f = f + 12
			elseif frame == 32 then
				f = f + 11
			elseif frame == 33 then
				f = f + 10
			elseif frame == 34 then
				f = f + 4
			end
		elseif frame >= 35 and frame <= 40 then -- pain
			if frame == 35 then
				f = f + 2
			elseif frame == 36 then
				f = f + 10
			elseif frame == 37 then
				f = f + 10
			elseif frame == 38 then
				f = f + 8
			elseif frame == 39 then
				f = f + 4
			elseif frame == 40 then
				f = f + 2
			end
		end
	elseif frame >= 103 and frame <= 118 then
		if frame >= 103 and frame <= 104 then
			f = f + 6 --nailattack
		elseif frame >= 105 and frame <= 106 then
			f = f + 6 --light
		elseif frame >= 107 and frame <= 112 then
			f = f + 7 --rocketattack
		elseif frame >= 112 and frame <= 118 then
			f = f + 7 --shotattack
		end
	end
	-- end of code taken from QuakeWorld

	flagrender = cl_main.CL_NewTempEntity(player.render.shadertime)
	if not flagrender then
		return
	end

	flagrender.model = CL_GetModelByIndex(client.cl.qw_modelindex_flag)
	flagrender.skinnum = skin
	flagrender.alpha = 1
	setv3(flagrender.colormod, 1, 1, 1)
	setv3(flagrender.glowmod, 1, 1, 1)
	-- attach the flag to the player matrix
	matrixlib.Matrix4x4_CreateFromQuakeEntity(flagmatrix, -f, -22, 0, 0, 0, -45, 1)
	matrixlib.Matrix4x4_Concat(rmatrix(flagrender, "matrix"), rmatrix(player.render, "matrix"), flagmatrix)
	cl_main.CL_UpdateRenderEntity(flagrender)
end

--[[
	matrix4x4_t viewmodelmatrix_withbob / viewmodelmatrix_nobob (cl_main.c L913-914): engine/clvm_cmds.luau keeps
	the same two globals (clvm_cmds.viewmodelmatrix_withbob / _nobob, replaced by its reset): they are those
	tables when that module loads, else this module's own. name: "withbob" / "nobob".
]]
local ownvmmatrix = { withbob = matrixlib.new(), nobob = matrixlib.new() }
function cl_main.viewmodelmatrix(name: string): any
	local ok, m = pcall(lazy, "clvm_cmds")
	if ok and m then
		local t = m["viewmodelmatrix_" .. name]
		if t then
			return t
		end
	end
	return (ownvmmatrix :: any)[name]
end

local muzzleflashorigin = { 18, 0, 0 } -- static const vec3_t (L916)

-- port: cl_main.c CL_SetEntityColormapColors L918-933 @xonotic-v0.8.6
-- (palette_rgb_pantscolormap / shirtcolormap: engine/render.luau's palette.c tables)
function cl_main.CL_SetEntityColormapColors(ent: any, colormap: number)
	local cbcolor
	local render = RENDER()
	local s = R(1.0 / 255.0)
	if colormap >= 0 then
		cbcolor = render.palette_rgb_pantscolormap[band(colormap, 0xF)]
		setv3(ent.colormap_pantscolor, R(cbcolor[1] * s), R(cbcolor[2] * s), R(cbcolor[3] * s))
		cbcolor = render.palette_rgb_shirtcolormap[bit32.rshift(band(colormap, 0xF0), 4)]
		setv3(ent.colormap_shirtcolor, R(cbcolor[1] * s), R(cbcolor[2] * s), R(cbcolor[3] * s))
	else
		setv3(ent.colormap_pantscolor, 0, 0, 0)
		setv3(ent.colormap_shirtcolor, 0, 0, 0)
	end
end

-- the C index of an entity_t of cl.entities (e - cl.entities when it lies in [0, num_entities), else -1)
local function entindex(e: any): number
	local cl = client.cl
	local n = e.state_current.number
	if n >= 0 and n < cl.num_entities and cl.entities[n] == e then
		return n
	end
	for i = 0, cl.num_entities - 1 do
		if cl.entities[i] == e then
			return i
		end
	end
	return -1
end

local function copyfgb(d: any, s: any)
	d.frame, d.lerp, d.start = s.frame, s.lerp, s.start
end

-- note this is a recursive function, recursionlimit should be 32 or so on the initial call
-- port: cl_main.c CL_UpdateNetworkEntity L936-1194 @xonotic-v0.8.6
-- (engine quirk kept: `matrix` is never NULL (identitymatrix for world entities), so the concat branch always runs)
local function CL_UpdateNetworkEntity(e: any, recursionlimit: number, interpolate: boolean)
	local cl, cls = client.cl, client.cls
	local matrix
	local blendmatrix, tempmatrix, matrix2 = matrixlib.new(), matrixlib.new(), matrixlib.new()
	local frame
	local origin, angles = { 0, 0, 0 }, { 0, 0, 0 }
	local lerp
	local t
	local r
	local sc = e.state_current
	local render = e.render
	-- skip inactive entities and world
	if sc.active == 0 or e == cl.entities[0] then
		return
	end
	if recursionlimit < 1 then
		return
	end
	render.alpha = R(sc.alpha * R(1.0 / 255.0)) -- FIXME: interpolate?
	render.scale = R(sc.scale * R(1.0 / 16.0)) -- FIXME: interpolate?
	render.flags = sc.flags
	render.effects = sc.effects
	local s32 = R(1.0 / 32.0)
	setv3(render.colormod, R(sc.colormod[1] * s32), R(sc.colormod[2] * s32), R(sc.colormod[3] * s32))
	setv3(render.glowmod, R(sc.glowmod[1] * s32), R(sc.glowmod[2] * s32), R(sc.glowmod[3] * s32))
	local idx = entindex(e)
	if idx >= 0 then
		render.entitynumber = idx
	else
		render.entitynumber = 0
	end
	if band(sc.flags, RENDER_COLORMAPPED) ~= 0 then
		cl_main.CL_SetEntityColormapColors(render, sc.colormap)
	elseif sc.colormap > 0 and sc.colormap <= cl.maxclients and cl.scores ~= nil then
		cl_main.CL_SetEntityColormapColors(render, cl.scores[sc.colormap - 1].colors)
	else
		cl_main.CL_SetEntityColormapColors(render, -1)
	end
	render.skinnum = sc.skin
	if sc.tagentity ~= 0 then
		-- attached entity (gun held in player model's hand, etc)
		-- if the tag entity is currently impossible, skip it
		if sc.tagentity >= cl.num_entities then
			return
		end
		t = cl.entities[sc.tagentity]
		-- if the tag entity is inactive, skip it
		if t.state_current.active ~= 0 then
			-- update the parent first
			CL_UpdateNetworkEntity(t, recursionlimit - 1, interpolate)
			r = t.render
		else
			-- it may still be a CSQC entity... trying to use its
			-- info from last render frame (better than nothing)
			local cn = cl.csqc_server2csqcentitynumber[sc.tagentity] or 0
			if cn == 0 then
				return
			end
			r = cl.csqcrenderentities and cl.csqcrenderentities[cn]
			if not r or r.entitynumber == 0 then
				return -- neither CSQC nor legacy entity... can't attach
			end
		end
		-- make relative to the entity
		matrix = rmatrix(r, "matrix")
		-- some properties of the tag entity carry over
		render.flags = bor(render.flags, band(r.flags, bor(RENDER_EXTERIORMODEL, RENDER_VIEWMODEL)))
		-- if a valid tagindex is used, make it relative to that tag instead
		if sc.tagentity ~= 0 and sc.tagindex >= 1 and r.model then
			if
				lazy("model_alias").Mod_Alias_GetTagMatrix(
					r.model,
					r.frameblend,
					r.skeleton,
					sc.tagindex - 1,
					blendmatrix
				) == 0
			then -- i.e. no error
				-- concat the tag matrices onto the entity matrix
				matrixlib.Matrix4x4_Concat(tempmatrix, r.matrix, blendmatrix)
				-- use the constructed tag matrix
				matrix = tempmatrix
			end
		end
	elseif band(render.flags, RENDER_VIEWMODEL) ~= 0 then
		-- view-relative entity (guns and such)
		if band(render.effects, EF_NOGUNBOB) ~= 0 then
			matrix = cl_main.viewmodelmatrix("nobob") -- really attached to view
		else
			matrix = cl_main.viewmodelmatrix("withbob") -- attached to gun bob matrix
		end
	else
		-- world-relative entity (the normal kind)
		matrix = matrixlib.identitymatrix
	end

	-- movement lerp
	-- if it's the predicted player entity, update according to client movement
	-- but don't lerp if going through a teleporter as it causes a bad lerp
	-- also don't use the predicted location if fixangle was set on both of
	-- the most recent server messages, as that cause means you are spectating
	-- someone or watching a cutscene of some sort
	if cvint("cl_nolerp", 0) ~= 0 or cls.timedemo then
		interpolate = false
	end
	local per = e.persistent
	if e == cl.entities[cl.playerentity] and cl.movement_predicted and (not cl.fixangle[2] or not cl.fixangle[1]) then
		setv3(origin, cl.movement_origin[1], cl.movement_origin[2], cl.movement_origin[3])
		setv3(angles, 0, cl.viewangles[2], 0)
	else
		local dolerp = false
		if interpolate and per.lerpdeltatime > 0 then
			lerp = R((cl.time - per.lerpstarttime) / per.lerpdeltatime)
			dolerp = lerp < R(1 + cvval("cl_lerpexcess", 0))
		end
		if dolerp then
			-- interpolate the origin and angles
			lerp = if lerp > 0 then lerp else 0 -- max(0, lerp)
			for k = 1, 3 do
				origin[k] = R(per.oldorigin[k] + R(lerp * R(per.neworigin[k] - per.oldorigin[k])))
			end
			local f0, u0, f1, u1 = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
			mathlib.AngleVectors(per.oldangles, f0, nil, u0)
			mathlib.AngleVectors(per.newangles, f1, nil, u1)
			local il = R(1 - lerp)
			for k = 1, 3 do
				f0[k] = R(R(il * f0[k]) + R(lerp * f1[k]))
				u0[k] = R(R(il * u0[k]) + R(lerp * u1[k]))
			end
			mathlib.AnglesFromVectors(angles, f0, u0, false)
		else
			-- no interpolation
			setv3(origin, per.neworigin[1], per.neworigin[2], per.neworigin[3])
			setv3(angles, per.newangles[1], per.newangles[2], per.newangles[3])
		end
	end

	-- model setup and some modelflags
	frame = sc.frame
	render.model = CL_GetModelByIndex(sc.modelindex)
	local model = render.model
	if model then
		if render.skinnum >= (model.numskins or 0) then
			render.skinnum = 0
		end
		if frame >= (model.numframes or 0) then
			frame = 0
		end
		-- models can set flags such as EF_ROCKET
		-- this 0xFF800000 mask is EF_NOMODELFLAGS plus all the higher EF_ flags such as EF_ROCKET
		if band(render.effects, 0xFF800000) == 0 then
			render.effects = bor(render.effects, model.effects or 0)
		end
		-- if model is alias or this is a tenebrae-like dlight, reverse pitch direction
		if model.type == "mod_alias" then
			angles[1] = -angles[1]
		end
		if band(render.effects, EF_SELECTABLE) ~= 0 and cl.cmd.cursor_entitynumber == sc.number then
			for k = 1, 3 do
				render.colormod[k] = R(render.colormod[k] * 2)
				render.glowmod[k] = R(render.glowmod[k] * 2)
			end
		end
	-- if model is alias or this is a tenebrae-like dlight, reverse pitch direction
	elseif band(sc.lightpflags, PFLAGS_FULLDYNAMIC) ~= 0 then
		angles[1] = -angles[1]
		-- NOTE: this must be synced to SV_GetPitchSign!
	end

	if band(render.effects, EF_ROTATE) ~= 0 and band(render.flags, RENDER_VIEWMODEL) == 0 then
		angles[2] = R(mathlib.ANGLEMOD(100 * cl.time))
		local h = cvval("cl_itembobheight", 0)
		if h ~= 0 then
			origin[3] =
				R(origin[3] + (libm.cos(cl.time * cvval("cl_itembobspeed", 0.5) * (2.0 * M_PI)) + 1.0) * 0.5 * h)
		end
	end

	-- animation lerp
	render.skeleton = nil
	local fgb = render.framegroupblend
	if band(render.flags, RENDER_COMPLEXANIMATION) ~= 0 then
		copyfgb(fgb[1], sc.framegroupblend[1])
		copyfgb(fgb[2], sc.framegroupblend[2])
		copyfgb(fgb[3], sc.framegroupblend[3])
		copyfgb(fgb[4], sc.framegroupblend[4])
		if sc.skeletonobject.model and sc.skeletonobject.relativetransforms then
			render.skeleton = sc.skeletonobject
		end
	elseif fgb[1].frame == frame then
		-- update frame lerp fraction
		fgb[1].lerp = 1
		fgb[2].lerp = 0
		if fgb[1].start > fgb[2].start then
			-- make sure frame lerp won't last longer than 100ms
			-- (this mainly helps with models that use framegroups and
			-- switch between them infrequently)
			local maxdelta = cvval("cl_lerpanim_maxdelta_server", 0.1)
			if model and model.animscenes then
				local a0, a1 = model.animscenes[fgb[1].frame + 1], model.animscenes[fgb[2].frame + 1]
				if (a0 and a0.framecount > 1) or (a1 and a1.framecount > 1) then
					maxdelta = cvval("cl_lerpanim_maxdelta_framegroups", 0.1)
				end
			end
			local d = cl.mtime[1] - cl.mtime[2]
			maxdelta = R(if maxdelta > d then maxdelta else d)
			local span = fgb[1].start - fgb[2].start
			fgb[1].lerp = R((cl.time - fgb[1].start) / (if span < maxdelta then span else maxdelta))
			fgb[1].lerp = bound(0, fgb[1].lerp, 1)
			fgb[2].lerp = R(1 - fgb[1].lerp)
		end
	else
		-- begin a new frame lerp
		copyfgb(fgb[2], fgb[1])
		fgb[2].lerp = 1
		fgb[1].frame = frame
		fgb[1].start = cl.time
		fgb[1].lerp = 0
	end

	-- set up the render matrix
	if matrix then
		-- attached entity, this requires a matrix multiply (concat)
		-- FIXME: e->render.scale should go away
		matrixlib.Matrix4x4_CreateFromQuakeEntity(
			matrix2,
			origin[1],
			origin[2],
			origin[3],
			angles[1],
			angles[2],
			angles[3],
			render.scale
		)
		-- concat the matrices to make the entity relative to its tag
		matrixlib.Matrix4x4_Concat(rmatrix(render, "matrix"), matrix, matrix2)
		-- get the origin from the new matrix
		Matrix4x4_OriginFromMatrix(render.matrix, origin)
	end

	-- tenebrae's sprites are all additive mode (weird): not Xonotic
	-- player model is only shown with chase_active on
	if sc.number == cl.viewentity then
		render.flags = bor(render.flags, RENDER_EXTERIORMODEL)
	end
	-- either fullbright or lit
	if cvint("r_fullbright", 0) == 0 then
		if band(render.effects, EF_FULLBRIGHT) == 0 then
			render.flags = bor(render.flags, RENDER_LIGHT)
		elseif cvint("r_equalize_entities_fullbright", 0) ~= 0 then
			render.flags = bor(render.flags, RENDER_LIGHT, RENDER_EQUALIZE)
		end
	end
	-- hide player shadow during intermission or nehahra movie
	if
		band(render.effects, bor(EF_NOSHADOW, EF_ADDITIVE, EF_NODEPTHTEST)) == 0
		and render.alpha >= 1
		and band(render.flags, RENDER_VIEWMODEL) == 0
		and (
			band(render.flags, RENDER_EXTERIORMODEL) == 0
			or (cl.intermission == 0 and cls.protocol ~= P.NEHAHRAMOVIE and cvint("cl_noplayershadow", 0) == 0)
		)
	then
		render.flags = bor(render.flags, RENDER_SHADOW)
	end
	if band(render.flags, RENDER_VIEWMODEL) ~= 0 then
		render.flags = bor(render.flags, RENDER_NOSELFSHADOW)
	end
	if band(render.effects, EF_NOSELFSHADOW) ~= 0 then
		render.flags = bor(render.flags, RENDER_NOSELFSHADOW)
	end
	if band(render.effects, EF_NODEPTHTEST) ~= 0 then
		render.flags = bor(render.flags, RENDER_NODEPTHTEST)
	end
	if band(render.effects, EF_ADDITIVE) ~= 0 then
		render.flags = bor(render.flags, RENDER_ADDITIVE)
	end
	if band(render.effects, EF_DOUBLESIDED) ~= 0 then
		render.flags = bor(render.flags, RENDER_DOUBLESIDED)
	end
	if band(render.effects, EF_DYNAMICMODELLIGHT) ~= 0 then
		render.flags = bor(render.flags, RENDER_DYNAMICMODELLIGHT)
	end

	-- make the other useful stuff
	render.allowdecals = true
	cl_main.CL_UpdateRenderEntity(render)
end
cl_main.CL_UpdateNetworkEntity = CL_UpdateNetworkEntity

-- the origin of an entity for lights / trails (bmodels from their box center)
local function entorigin(e: any, origin: { number })
	local m = e.render.model
	if m and m.soundfromcenter then
		-- bmodels are treated specially since their origin is usually '0 0 0' and
		-- their actual geometry is far from '0 0 0'
		local o = { 0, 0, 0 }
		for k = 1, 3 do
			o[k] = R(R(0.5 * m.normalmins[k]) + R(0.5 * m.normalmaxs[k]))
		end
		matrixlib.Matrix4x4_Transform(rmatrix(e.render, "matrix"), o, origin)
	else
		Matrix4x4_OriginFromMatrix(e.render.matrix, origin)
	end
end

-- creates light and trails from an entity
-- port: cl_main.c CL_UpdateNetworkEntityTrail L1197-1282 @xonotic-v0.8.6
local function CL_UpdateNetworkEntityTrail(e: any)
	local cl = client.cl
	local trailtype
	local origin = { 0, 0, 0 }
	local render = e.render

	-- bmodels are treated specially since their origin is usually '0 0 0' and
	-- their actual geometry is far from '0 0 0'
	entorigin(e, origin)

	-- handle particle trails and such effects now that we know where this
	-- entity is in the world...
	trailtype = EFFECT_NONE
	local dt = bound(0, cl.time - cl.oldtime, 0.1)
	-- LordHavoc: if the entity has no effects, don't check each
	if band(render.effects, bor(EF_BRIGHTFIELD, EF_FLAME, EF_STARDUST)) ~= 0 then
		if band(render.effects, EF_BRIGHTFIELD) ~= 0 then
			-- if (IS_NEXUIZ_DERIVED(gamemode))
			trailtype = EFFECT_TR_NEXUIZPLASMA
		end
		if band(render.effects, EF_FLAME) ~= 0 then
			CL_ParticleTrail(
				EFFECT_EF_FLAME,
				dt,
				origin,
				origin,
				vec3_origin,
				vec3_origin,
				nil,
				0,
				false,
				true,
				nil,
				nil,
				1
			)
		end
		if band(render.effects, EF_STARDUST) ~= 0 then
			CL_ParticleTrail(
				EFFECT_EF_STARDUST,
				dt,
				origin,
				origin,
				vec3_origin,
				vec3_origin,
				nil,
				0,
				false,
				true,
				nil,
				nil,
				1
			)
		end
	end
	if band(render.internaleffects, bor(INTEF_FLAG1QW, INTEF_FLAG2QW)) ~= 0 then
		-- these are only set on player entities
		CL_AddQWCTFFlagModel(e, if band(render.internaleffects, INTEF_FLAG2QW) ~= 0 then 1 else 0)
	end
	-- muzzleflash fades over time
	if e.persistent.muzzleflash > 0 then
		e.persistent.muzzleflash = R(e.persistent.muzzleflash - dt * 20)
	end
	-- LordHavoc: if the entity has no effects, don't check each
	if render.effects ~= 0 and band(render.flags, RENDER_VIEWMODEL) == 0 then
		local ef = render.effects
		if band(ef, EF_GIB) ~= 0 then
			trailtype = EFFECT_TR_BLOOD
		elseif band(ef, EF_ZOMGIB) ~= 0 then
			trailtype = EFFECT_TR_SLIGHTBLOOD
		elseif band(ef, EF_TRACER) ~= 0 then
			trailtype = EFFECT_TR_WIZSPIKE
		elseif band(ef, EF_TRACER2) ~= 0 then
			trailtype = EFFECT_TR_KNIGHTSPIKE
		elseif band(ef, EF_ROCKET) ~= 0 then
			trailtype = EFFECT_TR_ROCKET
		elseif band(ef, EF_GRENADE) ~= 0 then
			-- LordHavoc: e->render.alpha == -1 is for Nehahra dem compatibility (cigar smoke)
			trailtype = if render.alpha == -1 then EFFECT_TR_NEHAHRASMOKE else EFFECT_TR_GRENADE
		elseif band(ef, EF_TRACER3) ~= 0 then
			trailtype = EFFECT_TR_VORESPIKE
		end
	end
	-- do trails
	if band(render.flags, RENDER_GLOWTRAIL) ~= 0 then
		trailtype = EFFECT_TR_GLOWTRAIL
	end
	if e.state_current.traileffectnum ~= 0 then
		trailtype = e.state_current.traileffectnum
	end
	-- check if a trail is allowed (it is not after a teleport for example)
	if trailtype ~= 0 and e.persistent.trail_allowed then
		local len
		local vel = { 0, 0, 0 }
		for k = 1, 3 do
			vel[k] = R(e.state_current.origin[k] - e.state_previous.origin[k])
		end
		len = R(e.state_current.time - e.state_previous.time)
		if len > 0 then
			len = R(1.0 / len)
		end
		for k = 1, 3 do
			vel[k] = R(vel[k] * len)
		end
		-- pass time as count so that trails that are time based (such as an emitter) will emit properly as long as they don't use trailspacing
		CL_ParticleTrail(
			trailtype,
			dt,
			e.persistent.trail_origin,
			origin,
			vel,
			vel,
			e,
			e.state_current.glowcolor,
			false,
			true,
			nil,
			nil,
			1
		)
	end
	-- now that the entity has survived one trail update it is allowed to
	-- leave a real trail on later frames
	e.persistent.trail_allowed = true
	setv3(e.persistent.trail_origin, origin[1], origin[2], origin[3])
end

-- cl.viewent (entity_t, created by CL_ClearState; zeroed until then)
local function VIEWENT(): any
	local cl = client.cl
	if not cl.viewent then
		cl.viewent = client.entity_New()
	end
	return cl.viewent
end

--[[
===============
CL_UpdateViewEntities
===============
]]
-- port: cl_main.c CL_UpdateViewEntities L1290-1305 @xonotic-v0.8.6
function cl_main.CL_UpdateViewEntities()
	local cl = client.cl
	local i
	-- update any RENDER_VIEWMODEL entities to use the new view matrix
	i = 1
	while i < cl.num_entities do
		if cl.entities_active[i] then
			local ent = cl.entities[i]
			if band(ent.render.flags, RENDER_VIEWMODEL) ~= 0 or ent.state_current.tagentity ~= 0 then
				CL_UpdateNetworkEntity(ent, 32, true)
			end
		end
		i += 1
	end
	-- and of course the engine viewmodel needs updating as well
	CL_UpdateNetworkEntity(VIEWENT(), 32, true)
end

--[[
===============
CL_UpdateNetworkCollisionEntities
===============
]]
-- port: cl_main.c CL_UpdateNetworkCollisionEntities L1312-1332 @xonotic-v0.8.6
local function CL_UpdateNetworkCollisionEntities()
	local cl = client.cl
	local ent
	local i

	-- start on the entity after the world
	cl.num_brushmodel_entities = 0
	i = cl.maxclients + 1
	while i < cl.num_entities do
		if cl.entities_active[i] then
			ent = cl.entities[i]
			local m = ent.render.model
			if ent.state_current.active ~= 0 and m and string.sub(m.name, 1, 1) == "*" and m.TraceBox then
				-- do not interpolate the bmodels for this
				CL_UpdateNetworkEntity(ent, 32, false)
				cl.brushmodel_entities[cl.num_brushmodel_entities] = i
				cl.num_brushmodel_entities += 1
			end
		end
		i += 1
	end
end

--[[
===============
CL_UpdateNetworkEntities
===============
]]
-- port: cl_main.c CL_UpdateNetworkEntities L1339-1364 @xonotic-v0.8.6
local function CL_UpdateNetworkEntities()
	local cl = client.cl
	local ent
	local i

	-- start on the entity after the world
	i = 1
	while i < cl.num_entities do
		if cl.entities_active[i] then
			ent = cl.entities[i]
			if ent.state_current.active ~= 0 then
				CL_UpdateNetworkEntity(ent, 32, true)
				-- view models should never create light/trails
				if band(ent.render.flags, RENDER_VIEWMODEL) == 0 then
					CL_UpdateNetworkEntityTrail(ent)
				end
			else
				RENDER().R_DecalSystem_Reset(ent.render.decalsystem)
				cl.entities_active[i] = false
			end
		end
		i += 1
	end
end

-- port: cl_main.c CL_UpdateViewModel L1366-1398 @xonotic-v0.8.6
-- selene: allow(if_same_then_else)
local function CL_UpdateViewModel()
	local cl = client.cl
	local protocol = lazy("protocol")
	local ent
	ent = VIEWENT()
	protocol.EntityState_Copy(ent.state_previous, ent.state_current)
	protocol.EntityState_Copy(ent.state_current, protocol.defaultstate)
	local sc = ent.state_current
	sc.time = cl.time
	sc.number = 65535 -- (unsigned short)-1
	sc.active = 1
	sc.modelindex = cl.stats[STAT_WEAPON]
	sc.frame = cl.stats[STAT_WEAPONFRAME]
	sc.flags = RENDER_VIEWMODEL
	if (cl.stats[STAT_HEALTH] <= 0 and cvint("cl_deathnoviewmodel", 1) ~= 0) or cl.intermission ~= 0 then
		sc.modelindex = 0
	elseif band(cl.stats[STAT_ITEMS], IT_INVISIBILITY) ~= 0 then
		-- (gamemode == GAME_TRANSFUSION: alpha 128; not Xonotic)
		sc.modelindex = 0
	end
	local vsc = cl.entities[cl.viewentity].state_current
	sc.alpha = vsc.alpha
	sc.effects = bor(EF_NOSHADOW, band(vsc.effects, bor(EF_ADDITIVE, EF_FULLBRIGHT, EF_NODEPTHTEST, EF_NOGUNBOB)))

	-- reset animation interpolation on weaponmodel if model changed
	if ent.state_previous.modelindex ~= sc.modelindex then
		local fgb = ent.render.framegroupblend
		fgb[1].frame, fgb[2].frame = sc.frame, sc.frame
		fgb[1].start, fgb[2].start = cl.time, cl.time
		fgb[1].lerp = 1
		fgb[2].lerp = 0
	end
	CL_UpdateNetworkEntity(ent, 32, true)
end

-- the next r_refdef.scene.templights slot as a light record (rtlight_t templights[MAX_DLIGHTS])
local function templight(scene: any): any
	local rt = scene.templights[scene.numlights]
	if not rt then
		rt = {}
		scene.templights[scene.numlights] = rt
	end
	return rt
end

-- note this is a recursive function, but it can never get in a runaway loop (because of the delayedlink flags)
-- port: cl_main.c CL_LinkNetworkEntity L1401-1573 @xonotic-v0.8.6
local function CL_LinkNetworkEntity(e: any)
	local cl = client.cl
	local scene = RENDER().r_refdef.scene
	local trailtype
	local origin = { 0, 0, 0 }
	local dlightcolor = { 0, 0, 0 }
	local dlightradius
	local sc = e.state_current
	local render = e.render

	-- skip inactive entities and world
	if sc.active == 0 or e == cl.entities[0] then
		return
	end
	if sc.tagentity ~= 0 then
		-- if the tag entity is currently impossible, skip it
		if sc.tagentity >= cl.num_entities then
			return
		end
		-- if the tag entity is inactive, skip it
		if cl.entities[sc.tagentity].state_current.active == 0 then
			local cn = cl.csqc_server2csqcentitynumber[sc.tagentity] or 0
			if cn == 0 then
				return
			end
			if not cl.csqcrenderentities or cl.csqcrenderentities[cn].entitynumber == 0 then
				return
			end
			-- if we get here, it's properly csqc networked and attached
		end
	end

	-- create entity dlights associated with this entity
	entorigin(e, origin)
	trailtype = EFFECT_NONE
	dlightradius = 0
	dlightcolor[1] = 0
	dlightcolor[2] = 0
	dlightcolor[3] = 0
	local ef = render.effects
	-- LordHavoc: if the entity has no effects, don't check each
	if band(ef, bor(EF_BRIGHTFIELD, EF_DIMLIGHT, EF_BRIGHTLIGHT, EF_RED, EF_BLUE, EF_FLAME, EF_STARDUST)) ~= 0 then
		if band(ef, EF_BRIGHTFIELD) ~= 0 then
			-- if (IS_NEXUIZ_DERIVED(gamemode))
			trailtype = EFFECT_TR_NEXUIZPLASMA
		end
		if band(ef, EF_DIMLIGHT) ~= 0 then
			dlightradius = if dlightradius > 200 then dlightradius else 200
			dlightcolor[1] = R(dlightcolor[1] + R(1.50))
			dlightcolor[2] = R(dlightcolor[2] + R(1.50))
			dlightcolor[3] = R(dlightcolor[3] + R(1.50))
		end
		if band(ef, EF_BRIGHTLIGHT) ~= 0 then
			dlightradius = if dlightradius > 400 then dlightradius else 400
			dlightcolor[1] = R(dlightcolor[1] + R(3.00))
			dlightcolor[2] = R(dlightcolor[2] + R(3.00))
			dlightcolor[3] = R(dlightcolor[3] + R(3.00))
		end
		-- LordHavoc: more effects
		if band(ef, EF_RED) ~= 0 then -- red
			dlightradius = if dlightradius > 200 then dlightradius else 200
			dlightcolor[1] = R(dlightcolor[1] + R(1.50))
			dlightcolor[2] = R(dlightcolor[2] + R(0.15))
			dlightcolor[3] = R(dlightcolor[3] + R(0.15))
		end
		if band(ef, EF_BLUE) ~= 0 then -- blue
			dlightradius = if dlightradius > 200 then dlightradius else 200
			dlightcolor[1] = R(dlightcolor[1] + R(0.15))
			dlightcolor[2] = R(dlightcolor[2] + R(0.15))
			dlightcolor[3] = R(dlightcolor[3] + R(1.50))
		end
		if band(ef, EF_FLAME) ~= 0 then
			CL_ParticleTrail(
				EFFECT_EF_FLAME,
				1,
				origin,
				origin,
				vec3_origin,
				vec3_origin,
				nil,
				0,
				true,
				false,
				nil,
				nil,
				1
			)
		end
		if band(ef, EF_STARDUST) ~= 0 then
			CL_ParticleTrail(
				EFFECT_EF_STARDUST,
				1,
				origin,
				origin,
				vec3_origin,
				vec3_origin,
				nil,
				0,
				true,
				false,
				nil,
				nil,
				1
			)
		end
	end
	-- muzzleflash fades over time, and is offset a bit
	if e.persistent.muzzleflash > 0 and scene.numlights < MAX_DLIGHTS then
		local v2 = { 0, 0, 0 }
		local color
		local trace
		local tempmatrix = matrixlib.new()
		matrixlib.Matrix4x4_Transform(rmatrix(render, "matrix"), muzzleflashorigin, v2)
		trace = lazy("cl_collision").CL_TraceLine(
			origin,
			v2,
			MOVE_NOMONSTERS,
			nil,
			bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_SKY),
			0,
			0,
			lazy("collision").cv.collision_extendmovelength.value,
			true,
			false,
			nil,
			false,
			false
		)
		matrixlib.Matrix4x4_Normalize(tempmatrix, render.matrix)
		matrixlib.Matrix4x4_SetOrigin(tempmatrix, trace.endpos[1], trace.endpos[2], trace.endpos[3])
		lazy("prvm_cmds").Matrix4x4_Scale(tempmatrix, 150, 1)
		local mf = R(e.persistent.muzzleflash * R(4.0))
		color = { mf, mf, mf }
		local rt = templight(scene)
		R_RTLight_Update(
			rt,
			false,
			tempmatrix,
			color,
			-1,
			nil,
			true,
			0,
			R(0.25),
			0,
			1,
			1,
			bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
		)
		scene.lights[scene.numlights] = rt
		scene.numlights += 1
	end
	-- LordHavoc: if the model has no flags, don't check each
	if render.model and ef ~= 0 and band(render.flags, RENDER_VIEWMODEL) == 0 then
		if band(ef, EF_GIB) ~= 0 then
			trailtype = EFFECT_TR_BLOOD
		elseif band(ef, EF_ZOMGIB) ~= 0 then
			trailtype = EFFECT_TR_SLIGHTBLOOD
		elseif band(ef, EF_TRACER) ~= 0 then
			trailtype = EFFECT_TR_WIZSPIKE
		elseif band(ef, EF_TRACER2) ~= 0 then
			trailtype = EFFECT_TR_KNIGHTSPIKE
		elseif band(ef, EF_ROCKET) ~= 0 then
			trailtype = EFFECT_TR_ROCKET
		elseif band(ef, EF_GRENADE) ~= 0 then
			-- LordHavoc: e->render.alpha == -1 is for Nehahra dem compatibility (cigar smoke)
			trailtype = if render.alpha == -1 then EFFECT_TR_NEHAHRASMOKE else EFFECT_TR_GRENADE
		elseif band(ef, EF_TRACER3) ~= 0 then
			trailtype = EFFECT_TR_VORESPIKE
		end
	end
	-- LordHavoc: customizable glow
	if sc.glowsize ~= 0 then
		-- * 4 for the expansion from 0-255 to 0-1023 range,
		-- / 255 to scale down byte colors
		local g = sc.glowsize * 4
		dlightradius = if dlightradius > g then dlightradius else g
		local pal = RENDER().palette_rgb[sc.glowcolor]
		local s = R(1.0 / 255.0)
		for k = 1, 3 do
			dlightcolor[k] = R(dlightcolor[k] + R(s * pal[k]))
		end
	end
	-- custom rtlight
	if band(sc.lightpflags, PFLAGS_FULLDYNAMIC) ~= 0 and scene.numlights < MAX_DLIGHTS then
		local dlightmatrix = matrixlib.new()
		local light = { 0, 0, 0, 0 }
		local s = R(1.0 / 256.0)
		light[1], light[2], light[3] = R(sc.light[1] * s), R(sc.light[2] * s), R(sc.light[3] * s)
		light[4] = sc.light[4]
		if light[1] == 0 and light[2] == 0 and light[3] == 0 then
			light[1], light[2], light[3] = 1, 1, 1
		end
		if light[4] == 0 then
			light[4] = 350
		end
		-- FIXME: add ambient/diffuse/specular scales as an extension ontop of TENEBRAE_GFX_DLIGHTS?
		matrixlib.Matrix4x4_Normalize(dlightmatrix, rmatrix(render, "matrix"))
		lazy("prvm_cmds").Matrix4x4_Scale(dlightmatrix, light[4], 1)
		local rt = templight(scene)
		R_RTLight_Update(
			rt,
			false,
			dlightmatrix,
			light,
			sc.lightstyle,
			if sc.skin > 0 then libc.snprintf(1024, "cubemaps/%i", sc.skin) else nil,
			band(sc.lightpflags, PFLAGS_NOSHADOW) == 0,
			if band(sc.lightpflags, PFLAGS_CORONA) ~= 0 then 1 else 0,
			R(0.25),
			0,
			1,
			1,
			bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
		)
		scene.lights[scene.numlights] = rt
		scene.numlights += 1
	-- make the glow dlight
	elseif
		dlightradius > 0
		and (dlightcolor[1] ~= 0 or dlightcolor[2] ~= 0 or dlightcolor[3] ~= 0)
		and band(render.flags, RENDER_VIEWMODEL) == 0
		and scene.numlights < MAX_DLIGHTS
	then
		local dlightmatrix = matrixlib.new()
		matrixlib.Matrix4x4_Normalize(dlightmatrix, rmatrix(render, "matrix"))
		-- hack to make glowing player light shine on their gun
		--if (e->state_current.number == cl.viewentity/* && !chase_active.integer*/)
		--	Matrix4x4_AdjustOrigin(&dlightmatrix, 0, 0, 30);
		lazy("prvm_cmds").Matrix4x4_Scale(dlightmatrix, dlightradius, 1)
		local rt = templight(scene)
		R_RTLight_Update(
			rt,
			false,
			dlightmatrix,
			dlightcolor,
			-1,
			nil,
			true,
			1,
			R(0.25),
			0,
			1,
			1,
			bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
		)
		scene.lights[scene.numlights] = rt
		scene.numlights += 1
	end
	-- do trail light
	if band(render.flags, RENDER_GLOWTRAIL) ~= 0 then
		trailtype = EFFECT_TR_GLOWTRAIL
	end
	if sc.traileffectnum ~= 0 then
		trailtype = sc.traileffectnum
	end
	if trailtype ~= 0 then
		CL_ParticleTrail(
			trailtype,
			1,
			origin,
			origin,
			vec3_origin,
			vec3_origin,
			nil,
			sc.glowcolor,
			true,
			false,
			nil,
			nil,
			1
		)
	end

	-- don't show entities with no modelindex (note: this still shows
	-- entities which have a modelindex that resolved to a NULL model)
	if render.model and band(render.effects, EF_NODRAW) == 0 and scene.numentities < scene.maxentities then
		scene.entities[scene.numentities + 1] = render
		scene.numentities += 1
	end
	--if (cl.viewentity && e->state_current.number == cl.viewentity)
	--	Matrix4x4_Print(&e->render.matrix);
end

-- port: cl_main.c CL_RelinkWorld L1575-1593 @xonotic-v0.8.6
local function CL_RelinkWorld()
	local cl = client.cl
	local scene = RENDER().r_refdef.scene
	local ent = cl.entities[0]
	-- FIXME: this should be done at load
	matrixlib.Matrix4x4_Copy(rmatrix(ent.render, "matrix"), matrixlib.identitymatrix)
	ent.render.flags = RENDER_SHADOW
	if cvint("r_fullbright", 0) == 0 then
		ent.render.flags = bor(ent.render.flags, RENDER_LIGHT)
	end
	setv3(ent.render.colormod, 1, 1, 1)
	setv3(ent.render.glowmod, 1, 1, 1)
	ent.render.allowdecals = true
	cl_main.CL_UpdateRenderEntity(ent.render)
	scene.worldentity = ent.render
	scene.worldmodel = cl.worldmodel

	-- if the world is q2bsp, animate the textures
	if ent.render.model and ent.render.model.brush and ent.render.model.brush.isq2bsp then
		ent.render.framegroupblend[1].frame = toint(cl.time * 2.0)
	end
end

-- port: cl_main.c CL_RelinkStaticEntities L1595-1623 @xonotic-v0.8.6
local function CL_RelinkStaticEntities()
	local cl = client.cl
	local scene = RENDER().r_refdef.scene
	local i = 0
	while i < cl.num_static_entities and scene.numentities < scene.maxentities do
		local e = cl.static_entities[i]
		e.render.flags = 0
		-- if the model was not loaded when the static entity was created we
		-- need to re-fetch the model pointer
		e.render.model = CL_GetModelByIndex(e.state_baseline.modelindex)
		-- either fullbright or lit
		if cvint("r_fullbright", 0) == 0 then
			if band(e.render.effects, EF_FULLBRIGHT) == 0 then
				e.render.flags = bor(e.render.flags, RENDER_LIGHT)
			elseif cvint("r_equalize_entities_fullbright", 0) ~= 0 then
				e.render.flags = bor(e.render.flags, RENDER_LIGHT, RENDER_EQUALIZE)
			end
		end
		-- hide player shadow during intermission or nehahra movie
		if band(e.render.effects, bor(EF_NOSHADOW, EF_ADDITIVE, EF_NODEPTHTEST)) == 0 and e.render.alpha >= 1 then
			e.render.flags = bor(e.render.flags, RENDER_SHADOW)
		end
		setv3(e.render.colormod, 1, 1, 1)
		setv3(e.render.glowmod, 1, 1, 1)
		lazy("prvm_cmds").VM_FrameBlendFromFrameGroupBlend(
			e.render.frameblend,
			e.render.framegroupblend,
			e.render.model,
			cl.time
		)
		e.render.allowdecals = true
		cl_main.CL_UpdateRenderEntity(e.render)
		scene.entities[scene.numentities + 1] = e.render
		scene.numentities += 1
		i += 1
	end
end

--[[
===============
CL_RelinkEntities
===============
]]
-- port: cl_main.c CL_RelinkNetworkEntities L1630-1647 @xonotic-v0.8.6
local function CL_RelinkNetworkEntities()
	local cl = client.cl
	local ent
	local i = 1
	-- start on the entity after the world
	while i < cl.num_entities do
		if cl.entities_active[i] then
			ent = cl.entities[i]
			if ent.state_current.active ~= 0 then
				CL_LinkNetworkEntity(ent)
			else
				cl.entities_active[i] = false
			end
		end
		i += 1
	end
end

-- port: cl_main.c CL_RelinkEffects L1649-1709 @xonotic-v0.8.6
local function CL_RelinkEffects()
	local cl = client.cl
	local i, intframe
	local e
	local entrender
	local frame

	i = 0
	while i < cl.num_effects do
		e = cl.effects[i]
		if e and e.active ~= 0 then
			frame = R((cl.time - e.starttime) * e.framerate + e.startframe)
			intframe = toint(frame)
			if intframe < 0 or intframe >= e.endframe then
				cl.effects[i] = nil -- memset(e, 0, sizeof(*e))
				while
					cl.num_effects > 0
					and not (cl.effects[cl.num_effects - 1] and cl.effects[cl.num_effects - 1].active ~= 0)
				do
					cl.num_effects -= 1
				end
				i += 1
				continue
			end

			if intframe ~= e.frame then
				e.frame = intframe
				e.frame1time = e.frame2time
				e.frame2time = cl.time
			end

			-- if we're drawing effects, get a new temp entity
			-- (NewTempEntity adds it to the render entities list for us)
			if cvint("r_draweffects", 1) ~= 0 then
				entrender = cl_main.CL_NewTempEntity(e.starttime)
				if entrender then
					local fgb = entrender.framegroupblend
					-- interpolation stuff
					fgb[1].frame = intframe
					fgb[1].lerp = R(R(1 - frame) - intframe)
					fgb[1].start = e.frame1time
					if intframe + 1 >= e.endframe then
						fgb[2].frame = 0 -- disappear
						fgb[2].lerp = 0
						fgb[2].start = 0
					else
						fgb[2].frame = intframe + 1
						fgb[2].lerp = R(frame - intframe)
						fgb[2].start = e.frame2time
					end

					-- normal stuff
					entrender.model = CL_GetModelByIndex(e.modelindex)
					entrender.alpha = 1
					setv3(entrender.colormod, 1, 1, 1)
					setv3(entrender.glowmod, 1, 1, 1)

					matrixlib.Matrix4x4_CreateFromQuakeEntity(
						rmatrix(entrender, "matrix"),
						e.origin[1],
						e.origin[2],
						e.origin[3],
						0,
						0,
						0,
						1
					)
					cl_main.CL_UpdateRenderEntity(entrender)
				end
			end
		end
		i += 1
	end
end

-- port: cl_main.c CL_Beam_CalculatePositions L1711-1742 @xonotic-v0.8.6
function cl_main.CL_Beam_CalculatePositions(b: any, start: { number }, end_: { number })
	local cl = client.cl
	setv3(start, b.start[1], b.start[2], b.start[3])
	setv3(end_, b["end"][1], b["end"][2], b["end"][3])

	-- if coming from the player, update the start position
	if b.entity == cl.viewentity then
		if cvint("cl_beams_quakepositionhack", 1) ~= 0 and cvint("chase_active", 0) == 0 then
			-- LordHavoc: this is a stupid hack from Quake that makes your
			-- lightning appear to come from your waist and cover less of your
			-- view
			-- in Quake this hack was applied to all players (causing the
			-- infamous crotch-lightning), but in darkplaces and QuakeWorld it
			-- only applies to your own lightning, and only in first person
			Matrix4x4_OriginFromMatrix(cl.entities[cl.viewentity].render.matrix, start)
		end
		if cvint("cl_beams_instantaimhack", 0) ~= 0 then
			local dir, localend = { 0, 0, 0 }, { 0, 0, 0 }
			local len
			-- LordHavoc: this updates the beam direction to match your
			-- viewangles
			for k = 1, 3 do
				dir[k] = R(end_[k] - start[k])
			end
			len = R(math.sqrt(mathlib.DotProduct(dir, dir)))
			mathlib.VectorNormalize(dir)
			setv3(localend, len, 0, 0)
			matrixlib.Matrix4x4_Transform(RENDER().r_refdef.view.matrix, localend, end_)
		end
	end
end

-- float VectorNormalizeLength(vec3_t v) (mathlib.c L763)
local function VectorNormalizeLength(v: { number }): number
	local length, ilength
	length = R(math.sqrt(mathlib.DotProduct(v, v)))
	if length ~= 0 then
		ilength = R(1 / length)
		v[1] = R(v[1] * ilength)
		v[2] = R(v[2] * ilength)
		v[3] = R(v[3] * ilength)
	end
	return length
end

-- port: cl_main.c CL_RelinkBeams L1744-1826 @xonotic-v0.8.6
-- (CL_Beam_AddPolygons is r_lightning.c: the hook of that name)
function cl_main.CL_RelinkBeams()
	local cl = client.cl
	local scene = RENDER().r_refdef.scene
	local i
	local b
	local dist, org, start, end_ = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local d
	local entrender
	local yaw, pitch
	local forward
	local tempmatrix = matrixlib.new()

	i = 0
	while i < cl.num_beams do
		b = cl.beams[i]
		if not b.model then
			i += 1
			continue
		end
		if b.endtime < cl.time then
			b.model = nil
			i += 1
			continue
		end

		cl_main.CL_Beam_CalculatePositions(b, start, end_)

		if b.lightning ~= 0 then
			if cvint("cl_beams_lightatend", 0) ~= 0 and scene.numlights < MAX_DLIGHTS then
				-- FIXME: create a matrix from the beam start/end orientation
				local dlightcolor = { R(0.3), R(0.7), 1 }
				matrixlib.Matrix4x4_CreateFromQuakeEntity(tempmatrix, end_[1], end_[2], end_[3], 0, 0, 0, 200)
				local rt = templight(scene)
				R_RTLight_Update(
					rt,
					false,
					tempmatrix,
					dlightcolor,
					-1,
					nil,
					true,
					1,
					R(0.25),
					1,
					0,
					0,
					bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
				)
				scene.lights[scene.numlights] = rt
				scene.numlights += 1
			end
			if cvint("cl_beams_polygons", 1) ~= 0 then
				hook("CL_Beam_AddPolygons", "r_lightning.c", b)
				i += 1
				continue
			end
		end

		-- calculate pitch and yaw
		-- (this is similar to the QuakeC builtin function vectoangles)
		for k = 1, 3 do
			dist[k] = R(end_[k] - start[k])
		end
		if dist[2] == 0 and dist[1] == 0 then
			yaw = 0
			if dist[3] > 0 then
				pitch = 90
			else
				pitch = 270
			end
		else
			yaw = libm.atan2(dist[2], dist[1]) * 180 / M_PI
			if yaw < 0 then
				yaw += 360
			end

			forward = R(math.sqrt(R(R(dist[1] * dist[1]) + R(dist[2] * dist[2]))))
			pitch = libm.atan2(dist[3], forward) * 180 / M_PI
			if pitch < 0 then
				pitch += 360
			end
		end

		-- add new entities for the lightning
		setv3(org, start[1], start[2], start[3])
		d = VectorNormalizeLength(dist)
		while d > 0 do
			entrender = cl_main.CL_NewTempEntity(0)
			if not entrender then
				return
			end
			entrender.model = b.model
			-- lhrandom(0, 360)
			local rnd = ((libc.rand() + 0.5) / (libc.RAND_MAX + 1)) * (360 - 0) + 0
			matrixlib.Matrix4x4_CreateFromQuakeEntity(
				rmatrix(entrender, "matrix"),
				org[1],
				org[2],
				org[3],
				-pitch,
				yaw,
				rnd,
				1
			)
			cl_main.CL_UpdateRenderEntity(entrender)
			for k = 1, 3 do
				org[k] = R(org[k] + R(30 * dist[k]))
			end
			d = R(d - 30)
		end
		i += 1
	end

	while cl.num_beams > 0 and not cl.beams[cl.num_beams - 1].model do
		cl.num_beams -= 1
	end
end

-- port: cl_main.c CL_RelinkQWNails L1828-1852 @xonotic-v0.8.6
local function CL_RelinkQWNails()
	local cl = client.cl
	local entrender
	for i = 0, cl.qw_num_nails - 1 do
		local v = cl.qw_nails[i]

		-- if we're drawing effects, get a new temp entity
		-- (NewTempEntity adds it to the render entities list for us)
		entrender = cl_main.CL_NewTempEntity(0)
		if not entrender then
			continue
		end

		-- normal stuff
		entrender.model = CL_GetModelByIndex(cl.qw_modelindex_spike)
		entrender.alpha = 1
		setv3(entrender.colormod, 1, 1, 1)
		setv3(entrender.glowmod, 1, 1, 1)

		matrixlib.Matrix4x4_CreateFromQuakeEntity(rmatrix(entrender, "matrix"), v[1], v[2], v[3], v[4], v[5], v[6], 1)
		cl_main.CL_UpdateRenderEntity(entrender)
	end
end

-- port: cl_main.c CL_LerpPlayer L1854-1879 @xonotic-v0.8.6
local function CL_LerpPlayer(frac: number)
	local cl, cls = client.cl, client.cls

	cl.viewzoom = R(cl.mviewzoom[2] + R(frac * R(cl.mviewzoom[1] - cl.mviewzoom[2])))
	for i = 1, 3 do
		cl.punchangle[i] = R(cl.mpunchangle[2][i] + R(frac * R(cl.mpunchangle[1][i] - cl.mpunchangle[2][i])))
		cl.punchvector[i] = R(cl.mpunchvector[2][i] + R(frac * R(cl.mpunchvector[1][i] - cl.mpunchvector[2][i])))
		cl.velocity[i] = R(cl.mvelocity[2][i] + R(frac * R(cl.mvelocity[1][i] - cl.mvelocity[2][i])))
	end

	-- interpolate the angles if playing a demo or spectating someone
	if cls.demoplayback or cl.fixangle[1] then
		for i = 1, 3 do
			local d = R(cl.mviewangles[1][i] - cl.mviewangles[2][i])
			if d > 180 then
				d = R(d - 360)
			elseif d < -180 then
				d = R(d + 360)
			end
			cl.viewangles[i] = R(cl.mviewangles[2][i] + R(frac * d))
		end
	end
end
cl_main.CL_LerpPlayer = CL_LerpPlayer

-- port: cl_main.c CSQC_RelinkAllEntities L1881-1903 @xonotic-v0.8.6
function cl_main.CSQC_RelinkAllEntities(drawmask: number)
	-- link stuff
	CL_RelinkWorld()
	CL_RelinkStaticEntities()
	cl_main.CL_RelinkBeams()
	CL_RelinkEffects()
	cl_main.CL_RelinkLightFlashes()

	-- link stuff
	if band(drawmask, ENTMASK_ENGINE) ~= 0 then
		CL_RelinkNetworkEntities()
		if band(drawmask, ENTMASK_ENGINEVIEWMODELS) ~= 0 then
			CL_LinkNetworkEntity(VIEWENT()) -- link gun model
		end
		CL_RelinkQWNails()
	end

	-- update view blend
	lazy("view").V_CalcViewBlend()

	cl_main.CL_MeshEntities_AddToScene()
end

--[[
===============
CL_UpdateWorld

Update client game world for a new frame
===============
]]
-- port: cl_main.c CL_UpdateWorld L1912-1959 @xonotic-v0.8.6
function cl_main.CL_UpdateWorld()
	local cl, cls = client.cl, client.cls
	local r_refdef = RENDER().r_refdef
	local view = lazy("view")
	r_refdef.scene.extraupdate = cvint("r_speeds", 0) == 0
	r_refdef.scene.numentities = 0
	r_refdef.scene.numlights = 0
	matrixlib.Matrix4x4_Copy(r_refdef.view.matrix, matrixlib.identitymatrix)
	r_refdef.view.quality = 1

	cl.num_brushmodel_entities = 0

	if cls.state == client.ca_connected and cls.signon == client.SIGNONS then
		-- prepare for a new frame
		CL_LerpPlayer(CL_LerpPoint())
		cl_main.CL_DecayLightFlashes()
		cl_main.CL_ClearTempEntities()
		view.V_DriftPitch()
		view.V_FadeViewFlashs()

		-- if prediction is enabled we have to update all the collidable
		-- network entities before the prediction code can be run
		CL_UpdateNetworkCollisionEntities()

		-- now update the player prediction
		lazy("cl_input").CL_ClientMovement_Replay()

		-- update the player entity (which may be predicted)
		CL_UpdateNetworkEntity(cl.entities[cl.viewentity], 32, true)

		-- now update the view (which depends on that player entity)
		view.V_CalcRefdef()

		-- now update all the network entities and create particle trails
		-- (some entities may depend on the view)
		CL_UpdateNetworkEntities()

		-- update the engine-based viewmodel
		CL_UpdateViewModel()

		-- when csqc is loaded, it will call this in CSQC_UpdateView
		if not cl.csqc_loaded then
			cl_main.CSQC_RelinkAllEntities(bor(ENTMASK_ENGINE, ENTMASK_ENGINEVIEWMODELS))
		end

		-- decals, particles, and explosions will be updated during rneder
	end

	r_refdef.scene.time = cl.time
end

-- LordHavoc: pausedemo command
-- port: cl_main.c CL_PauseDemo_f L1962-1969 @xonotic-v0.8.6
local function CL_PauseDemo_f()
	local cls = client.cls
	cls.demopaused = not cls.demopaused
	if cls.demopaused then
		console.Con_Print("Demo paused\n")
	else
		console.Con_Print("Demo unpaused\n")
	end
end

-- (cl_meshentities: model_shared.c Mod_Mesh_* is not ported, so the mesh entities are not)
-- port: cl_main.c CL_MeshEntities_Restart L2388-2397 @xonotic-v0.8.6
function cl_main.CL_MeshEntities_Restart()
	notPorted("CL_MeshEntities_Restart (cl_main.c, Mod_Mesh_Create)")
end

-- port: cl_main.c CL_MeshEntities_Init L2399-2421 @xonotic-v0.8.6
function cl_main.CL_MeshEntities_Init()
	notPorted(
		"CL_MeshEntities_Init (cl_main.c, mesh entities MESH_DEBUG / MESH_CSQC_POLYGONS / MESH_PARTICLES / MESH_UI)"
	)
end

-- port: cl_main.c CL_MeshEntities_AddToScene L2423-2437 @xonotic-v0.8.6
function cl_main.CL_MeshEntities_AddToScene()
	notPorted("CL_MeshEntities_AddToScene (cl_main.c, Mod_Mesh_Finalize)")
end

-- port: cl_main.c CL_MeshEntities_Reset L2439-2448 @xonotic-v0.8.6
function cl_main.CL_MeshEntities_Reset()
	notPorted("CL_MeshEntities_Reset (cl_main.c, Mod_Mesh_Reset)")
end

-- port: cl_main.c CL_MeshEntities_Shutdown L2450-2452 @xonotic-v0.8.6
function cl_main.CL_MeshEntities_Shutdown() end

-- port: cl_main.c CL_UpdateEntityShading_GetDirectedFullbright L2465-2484 @xonotic-v0.8.6
local function CL_UpdateEntityShading_GetDirectedFullbright(
	ambient: { number },
	diffuse: { number },
	worldspacenormal: { number }
)
	local cl = client.cl
	local angles = { 0, 0, 0 }
	local a, d = cvval("r_fullbright_directed_ambient", 0.5), cvval("r_fullbright_directed_diffuse", 0.75)

	setv3(ambient, a, a, a)
	setv3(diffuse, d, d, d)

	-- Use cl.viewangles and not r_refdef.view.forward here so it is the
	-- same for all stereo views, and to better handle pitches outside
	-- [-90, 90] (in_pitch_* cvars allow that).
	setv3(angles, cl.viewangles[1], cl.viewangles[2], cl.viewangles[3])
	if cvint("r_fullbright_directed_pitch_relative", 0) ~= 0 then
		angles[1] = R(angles[1] + cvval("r_fullbright_directed_pitch", 20))
	else
		angles[1] = cvval("r_fullbright_directed_pitch", 20)
	end
	mathlib.AngleVectors(angles, worldspacenormal, nil, nil)
	setv3(worldspacenormal, -worldspacenormal[1], -worldspacenormal[2], -worldspacenormal[3])
end

-- port: cl_main.c CL_UpdateEntityShading_Entity L2486-2658 @xonotic-v0.8.6
-- (R_CompleteLightPoint is r_shadow.c: engine/render.luau's hook; r_overheadsprites_pushback is model_sprite.c's)
-- selene: allow(if_same_then_else)
local function CL_UpdateEntityShading_Entity(ent: any)
	local cl = client.cl
	local scene = RENDER().r_refdef.scene
	local shadingorigin = { 0, 0, 0 }
	local f, fa, fd, fdd
	local a, c, dir = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }

	ent.render_modellight_forced = false
	ent.render_rtlight_disabled = false

	local function lightpoint(p: { number }, flags: number)
		local ra, rc, rd = RENDER().R_CompleteLightPoint(p, flags, scene.lightmapintensity, scene.ambientintensity)
		setv3(a, ra[1], ra[2], ra[3])
		setv3(c, rc[1], rc[2], rc[3])
		setv3(dir, rd[1], rd[2], rd[3])
	end

	-- pick an appropriate value for render_modellight_origin - if this is an
	-- attachment we want to use the parent's render_modellight_origin so that
	-- shading is the same (also important for r_shadows to cast shadows in the
	-- same direction)
	local cmo = ent.custommodellight_origin
	if R(R(R(cmo[1] * cmo[1]) + R(cmo[2] * cmo[2])) + R(cmo[3] * cmo[3])) ~= 0 then
		-- CSQC entities always provide this (via CL_GetTagMatrix)
		setv3(shadingorigin, cmo[1], cmo[2], cmo[3])
	elseif ent.entitynumber > 0 and ent.entitynumber < cl.num_entities then
		-- network entity - follow attachment chain back to a root entity,
		local entnum = ent.entitynumber
		local recursion = 32
		while recursion > 0 do
			local parentnum = cl.entities[entnum].state_current.tagentity
			if parentnum < 1 or parentnum >= cl.num_entities or not cl.entities_active[parentnum] then
				break
			end
			entnum = parentnum
			recursion -= 1
		end
		-- grab the root entity's origin
		Matrix4x4_OriginFromMatrix(cl.entities[entnum].render.matrix, shadingorigin)
	else
		-- not a CSQC entity (which sets custommodellight_origin), not a network
		-- entity - so it's probably not attached to anything
		Matrix4x4_OriginFromMatrix(ent.matrix, shadingorigin)
	end

	if band(ent.flags, RENDER_LIGHT) == 0 or cvint("r_fullbright", 0) ~= 0 then
		-- intentionally EF_FULLBRIGHT entity
		-- the only type that is not scaled by r_refdef.scene.lightmapintensity
		-- CSQC can still provide its own customized modellight values
		ent.render_rtlight_disabled = true
		ent.render_modellight_forced = true
		if band(ent.flags, RENDER_CUSTOMIZEDMODELLIGHT) ~= 0 then
			-- custom colors provided by CSQC
			for q = 1, 3 do
				a[q] = ent.custommodellight_ambient[q]
				c[q] = ent.custommodellight_diffuse[q]
				dir[q] = ent.custommodellight_lightdir[q]
			end
		elseif cvint("r_fullbright_directed", 0) ~= 0 then
			CL_UpdateEntityShading_GetDirectedFullbright(a, c, dir)
		else
			for q = 1, 3 do
				a[q] = 1
			end
		end
	else
		-- fetch the lighting from the worldmodel data

		-- CSQC can provide its own customized modellight values
		local wm = scene.worldmodel
		if band(ent.flags, RENDER_CUSTOMIZEDMODELLIGHT) ~= 0 then
			ent.render_modellight_forced = true
			for q = 1, 3 do
				a[q] = ent.custommodellight_ambient[q]
				c[q] = ent.custommodellight_diffuse[q]
				dir[q] = ent.custommodellight_lightdir[q]
			end
		elseif
			ent.model.type == "mod_sprite"
			and band(
					(ent.model.data_textures and ent.model.data_textures[1] or {}).basematerialflags or 0,
					MATERIALFLAG_FULLBRIGHT
				)
				== 0
		then
			if ent.model.sprite and ent.model.sprite.sprnum_type == SPR_OVERHEAD then -- apply offset for overhead sprites
				shadingorigin[3] = R(shadingorigin[3] + cvval("r_overheadsprites_pushback", 15))
			end
			lightpoint(shadingorigin, bor(LP_LIGHTMAP, LP_RTWORLD, LP_DYNLIGHT))
			ent.render_modellight_forced = true
			ent.render_rtlight_disabled = true
		elseif wm and wm.lit and wm.brush and wm.brush.LightPoint then
			lightpoint(shadingorigin, LP_LIGHTMAP)
		elseif cvint("r_fullbright_directed", 0) ~= 0 then
			CL_UpdateEntityShading_GetDirectedFullbright(a, c, dir)
		else
			lightpoint(shadingorigin, LP_LIGHTMAP)
		end

		if band(ent.flags, RENDER_EQUALIZE) ~= 0 then
			-- first fix up ambient lighting...
			local minambient = cvval("r_equalize_entities_minambient", 0.5)
			if minambient > 0 then
				local md, ma = ent.render_modellight_diffuse, ent.render_modellight_ambient
				fd = R(R(R(R(0.299) * md[1]) + R(R(0.587) * md[2])) + R(R(0.114) * md[3]))
				if fd > 0 then
					fa = R(R(R(R(0.299) * ma[1]) + R(R(0.587) * ma[2])) + R(R(0.114) * ma[3]))
					if fa < R(minambient * fd) then
						-- solve:
						--   fa'/fd' = minambient
						--   fa'+0.25*fd' = fa+0.25*fd
						--   ...
						--   fa' = fd' * minambient
						--   fd'*(0.25+minambient) = fa+0.25*fd
						--   ...
						--   fd' = (fa+0.25*fd) * 1 / (0.25+minambient)
						--   fa' = (fa+0.25*fd) * minambient / (0.25+minambient)
						--   ...
						fdd = R(R(fa + R(0.25 * fd)) / R(0.25 + minambient))
						f = R(fdd / fd) -- f>0 because all this is additive; f<1 because fdd<fd because this follows from fa < r_equalize_entities_minambient.value * fd
						for q = 1, 3 do
							a[q] = R(R(R(1 - f) * 0.25) * c[q])
							c[q] = R(c[q] * f)
						end
					end
				end
			end

			local to, by = cvval("r_equalize_entities_to", 0.8), cvval("r_equalize_entities_by", 0.7)
			if to > 0 and by ~= 0 then
				fa = R(R(R(R(0.299) * a[1]) + R(R(0.587) * a[2])) + R(R(0.114) * a[3]))
				fd = R(R(R(R(0.299) * c[1]) + R(R(0.587) * c[2])) + R(R(0.114) * c[3]))
				f = R(fa + 0.25 * fd)
				if f > 0 then
					-- adjust brightness and saturation to target
					local l2 = by
					local l1 = R(1 - l2)
					for q = 1, 3 do
						a[q] = R(R(l1 * a[q]) + R(l2 * R(fa / f)))
						c[q] = R(R(l1 * c[q]) + R(l2 * R(fd / f)))
					end
				end
			end
		end
	end

	local glow = cvval("r_hdr_glowintensity", 1)
	for q = 1, 3 do
		ent.render_fullbright[q] = ent.colormod[q]
		ent.render_glowmod[q] = R(ent.glowmod[q] * glow)
		ent.render_modellight_ambient[q] = R(a[q] * ent.colormod[q])
		ent.render_modellight_diffuse[q] = R(c[q] * ent.colormod[q])
		ent.render_modellight_specular[q] = c[q]
		ent.render_modellight_lightdir[q] = dir[q]
		ent.render_lightmap_ambient[q] = R(ent.colormod[q] * scene.ambientintensity)
		ent.render_lightmap_diffuse[q] = R(ent.colormod[q] * scene.lightmapintensity)
		ent.render_lightmap_specular[q] = scene.lightmapintensity
		ent.render_rtlight_diffuse[q] = ent.colormod[q]
		ent.render_rtlight_specular[q] = 1
	end

	-- these flags disable code paths, make sure it's obvious if they're ignored by storing 0 1 2
	if ent.render_modellight_forced then
		for q = 1, 3 do
			ent.render_lightmap_ambient[q] = q - 1
			ent.render_lightmap_diffuse[q] = q - 1
			ent.render_lightmap_specular[q] = q - 1
		end
	end
	if ent.render_rtlight_disabled then
		for q = 1, 3 do
			ent.render_rtlight_diffuse[q] = q - 1
			ent.render_rtlight_specular[q] = q - 1
		end
	end

	local ld = ent.render_modellight_lightdir
	if R(R(R(ld[1] * ld[1]) + R(ld[2] * ld[2])) + R(ld[3] * ld[3])) == 0 then
		setv3(ld, 0, 0, 1) -- have to set SOME valid vector here
	end
	mathlib.VectorNormalize(ld)
end

-- port: cl_main.c CL_UpdateEntityShading L2661-2667 @xonotic-v0.8.6
function cl_main.CL_UpdateEntityShading()
	local scene = RENDER().r_refdef.scene
	-- (C dereferences a NULL worldentity before the first CL_RelinkWorld; here that frame skips it)
	if scene.worldentity and scene.worldentity.model then
		CL_UpdateEntityShading_Entity(scene.worldentity)
	end
	for i = 1, scene.numentities do
		CL_UpdateEntityShading_Entity(scene.entities[i])
	end
end

-- port: cl_main.c CL_Init L2690-2802 @xonotic-v0.8.6
function cl_main.CL_Init()
	-- cls.levelmempool / cls.permanentmempool (no pools)

	-- (Host_Init's client part before CL_Init, host.c L1286-1293: Palette_Init and Render_Init (engine/render.luau)
	-- run here when a renderer exists (client.renderer_available, set by the render backend) and the host has not
	-- run them yet, since the port has no client Host_Init; R_Modules_Init / VID_Init / S_Init / Key_Init are the
	-- platform's. A headless client (the unit tests) keeps the renderer's cvars unregistered unless its host calls
	-- render.Palette_Init / render.Render_Init itself. The refreshed cls.state stand-in honours renderer_available.)
	if client.renderer_available then
		if cvar.Cvar_FindVar("r_colormap_palette") == nil then
			lazy("render").Palette_Init()
		end
		if cvar.Cvar_FindVar("r_drawworld") == nil then
			lazy("render").Render_Init()
		end
	end
	client.CL_StateChanged()

	-- memset(&r_refdef, 0, sizeof(r_refdef)); max entities / temp entities sent to renderer per frame
	lazy("render").CL_Init_RefDef()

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
		CL_PauseDemo_f,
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
	lazy("cl_particles").CL_Particles_Init()
	lazy("cl_screen").CL_Screen_Init()
	cl_main.CL_MeshEntities_Init()

	notPorted("CL_Video_Init (cl_video.c)")

	-- (port wiring: the hooks of the other client modules that this file / render / view answer)
	cl_main.InstallHooks()
end

-- the hooks other modules declare for functions of cl_main.c / gl_rmain.c / cl_screen.c / view.c, set where
-- nothing else did (CL_Init runs it: all client modules are loaded then)
function cl_main.InstallHooks()
	local function set(h: { [string]: any }, name: string, f: any)
		if h[name] == nil then
			h[name] = f
		end
	end
	local render, cl_screen = lazy("render"), lazy("cl_screen")
	local ch = lazy("csprogs").hooks
	set(ch, "CL_NewTempEntity", cl_main.CL_NewTempEntity)
	set(ch, "CL_SetEntityColormapColors", cl_main.CL_SetEntityColormapColors)
	set(ch, "CL_UpdateRenderEntity", cl_main.CL_UpdateRenderEntity)
	set(ch, "R_RenderView_UpdateViewVectors", render.R_RenderView_UpdateViewVectors)
	set(ch, "R_DecalSystem_Reset", render.R_DecalSystem_Reset)
	set(ch, "R_TimeReport", cl_screen.R_TimeReport)
	local ph = lazy("cl_parse").hooks
	set(ph, "CL_Effect", cl_main.CL_Effect)
	set(ph, "CL_AllocLightFlash", cl_main.CL_AllocLightFlash)
	set(ph, "CL_UpdateRenderEntity", cl_main.CL_UpdateRenderEntity)
	render.InstallHooks()
	lazy("view").InstallHooks()
end

-- the `disconnect` console command (CL_Disconnect_f): engine/host.luau registers host_cmd.PORTED's function
host_cmd.PORTED.disconnect = cl_main.CL_Disconnect_f
-- view.c's commands (V_Init: v_cshift, bf, centerview) are registered the same way when engine/view.luau loads
require("./view")

return cl_main
