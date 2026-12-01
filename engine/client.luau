--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces client.h; GPLv2 or later, see engine/cvar.luau)
]]
--[[
	The client state of the ported client code: `client.cls` (client_static_t, kept across maps) and `client.cl`
	(client_state_t, wiped on every server change by CL_ClearState), with the C member names and a client.h line
	reference. The fields are the ones the ported code uses (cl_main.c connection, cl_parse.c, cl_input.c,
	netconn.c client side, host.c client frame); a module that needs a field which is not here yet creates it on
	first use (as zeroed C memory) and its author lists it, so it can be moved here.

	Representation:
	  * cls / cl are single tables whose identity never changes: CL_ClearState's memset(&cl, 0, sizeof(cl)) is
	    client.CL_ClearStruct(cl) (cleared in place, then the zeroed fields set again), so a module may keep a
	    reference to client.cl.
	  * vec3_t are 1-based { x, y, z }; vec3_t x[2] (mviewangles, mpunchangle, ...) are { [1] = x[0], [2] = x[1] }
	    of vectors; double mtime[2] / qboolean fixangle[2] / vec_t mviewzoom[2] likewise 1-based (C element i at
	    [i + 1]).
	  * cl.stats is a 0-based table of MAX_CL_STATS C ints; cl.statsf (float *)cl.stats is client.statsf(i) (the
	    float the int's bits hold).
	  * cl.entities: C element i (entity number i) at cl.entities[i] (0-based, the C index directly, like the
	    precache lists): entity_t tables made by client.entity_New() (state_baseline / state_previous /
	    state_current entity_state_t of engine/protocol.luau, persistent, render). cl.static_entities likewise
	    0-based. cl.entities_active is a 0-based table of booleans (unsigned char, 0 = nil/false).
	  * cl.model_precache[i] / cl.model_name[i], cl.sound_precache[i] / cl.sound_name[i]: the C index directly
	    (index 0 unused, as sv.models / sv.model_precache). model_name / sound_name hold "" where C has an empty
	    char array.
	  * cl.movecmd: C element i at [i + 1] (CL_MAX_USERCMDS usercmd_t tables, client.usercmd_New()); cl.cmd is a
	    usercmd_t; `a = b` struct copies are client.usercmd_Copy(a, b).
	  * cl.latestframenums / cl.latestsendnums: 0-based (LATESTFRAMENUMS ints). cl.scores: 0-based scoreboard_t
	    tables (maxclients of them). cl.lightstyle: 0-based lightstyle_t { length, map }. cl.cshifts: 0-based
	    cshift_t { destcolor = {r, g, b}, percent, alphafade }. cl.beams: 0-based beam_t. cl.showlmps: 0-based
	    showlmp_t. cls.dp_downloadack: 0-based { start, size }.
	  * cls.netcon is the netconn_t of engine/netconn.luau (nil = NULL). cls.connect_address / cls.rcon_address
	    are lhnetaddress_t of engine/lhnet.luau; cls.connect_mysocket an lhnetsocket_t.
	The globals that stand in for cls.state in modules written before the client (cvar.cls_state_dedicated,
	cmd.cls_state_connected = cls.state == ca_connected) are kept in step by client.CL_StateChanged(), called after
	every assignment of cls.state (see client.renderer_available for cvar.cls_state_dedicated).
]]
local cmd = require("./cmd")
local cvar = require("./cvar")
local lhnet = require("./lhnet")
local matrixlib = require("./matrixlib")

local client = {}

-- cactive_t (client.h L734-741): the connection state of cls.state
client.ca_uninitialized, client.ca_dedicated, client.ca_disconnected, client.ca_connected = 0, 1, 2, 3

client.SIGNONS = 4 -- client.h L732: signon messages to receive before connected
client.CL_MAX_USERCMDS = 128 -- quakedef.h L149: max number of predicted input packets in queue
client.LATESTFRAMENUMS = 32 -- client.h L1311
client.CL_MAX_DOWNLOADACKS = 4 -- client.h L805
client.MAX_RCONS = 16 -- client.h L878
client.NUM_CSHIFTS = 5 -- client.h L723
client.MAX_CL_STATS = 256 -- quakedef.h L221
client.QW_UPDATE_BACKUP = 64 -- protocol.h L973
-- cl_parsingtextmode_t (client.h L1067-1075)
client.CL_PARSETEXTMODE_NONE, client.CL_PARSETEXTMODE_PING, client.CL_PARSETEXTMODE_STATUS = 0, 1, 2
client.CL_PARSETEXTMODE_STATUS_PLAYERID, client.CL_PARSETEXTMODE_STATUS_PLAYERIP = 3, 4

-- usercmd_t (client.h L654-686), zeroed
function client.usercmd_New(): any
	return {
		viewangles = { 0, 0, 0 },
		forwardmove = 0, -- float
		sidemove = 0, -- float
		upmove = 0, -- float
		cursor_screen = { 0, 0, 0 },
		cursor_start = { 0, 0, 0 },
		cursor_end = { 0, 0, 0 },
		cursor_impact = { 0, 0, 0 },
		cursor_normal = { 0, 0, 0 },
		cursor_fraction = 0, -- vec_t
		cursor_entitynumber = 0,
		time = 0, -- double
		receivetime = 0, -- double
		clienttime = 0, -- double
		msec = 0,
		buttons = 0,
		impulse = 0,
		sequence = 0, -- unsigned int
		applied = false,
		predicted = false,
		frametime = 0, -- double
		canjump = false,
		jump = false,
		crouch = false,
	}
end

local function copy3(d: { number }, s: { number })
	d[1], d[2], d[3] = s[1], s[2], s[3]
end

-- *dst = *src (usercmd_t struct assignment)
function client.usercmd_Copy(dst: any, src: any)
	copy3(dst.viewangles, src.viewangles)
	dst.forwardmove, dst.sidemove, dst.upmove = src.forwardmove, src.sidemove, src.upmove
	copy3(dst.cursor_screen, src.cursor_screen)
	copy3(dst.cursor_start, src.cursor_start)
	copy3(dst.cursor_end, src.cursor_end)
	copy3(dst.cursor_impact, src.cursor_impact)
	copy3(dst.cursor_normal, src.cursor_normal)
	dst.cursor_fraction, dst.cursor_entitynumber = src.cursor_fraction, src.cursor_entitynumber
	dst.time, dst.receivetime, dst.clienttime = src.time, src.receivetime, src.clienttime
	dst.msec, dst.buttons, dst.impulse, dst.sequence = src.msec, src.buttons, src.impulse, src.sequence
	dst.applied, dst.predicted = src.applied, src.predicted
	dst.frametime, dst.canjump, dst.jump, dst.crouch = src.frametime, src.canjump, src.jump, src.crouch
end

-- framegroupblend_t[MAX_FRAMEGROUPBLENDS] of entity_render_t (client.h L497-620), zeroed
local function framegroupblends(): { any }
	return {
		{ frame = 0, lerp = 0, start = 0 },
		{ frame = 0, lerp = 0, start = 0 },
		{ frame = 0, lerp = 0, start = 0 },
		{ frame = 0, lerp = 0, start = 0 },
	}
end

-- entity_render_t (client.h L497-620), zeroed: the members the ported code sets (the renderer's members are
-- added with the renderer)
function client.entity_render_New(): any
	return {
		model = nil, -- dp_model_t *
		matrix = nil, -- matrix4x4_t (engine/matrixlib.luau), nil = zeroed
		alpha = 0, -- float
		flags = 0,
		effects = 0,
		skinnum = 0,
		allowdecals = false,
		shadertime = 0, -- double
		framegroupblend = framegroupblends(),
		-- the members csprogs.c CSQC_AddRenderEdict / CLVM_init_edict set
		entitynumber = 0,
		scale = 0, -- float
		colormod = { 0, 0, 0 },
		glowmod = { 0, 0, 0 },
		userwavefunc_param = { 0, 0, 0, 0 }, -- float[Q3WAVEFUNC_USER_COUNT], C element i at [i + 1]
		custommodellight_origin = { 0, 0, 0 },
		custommodellight_ambient = { 0, 0, 0 },
		custommodellight_diffuse = { 0, 0, 0 },
		custommodellight_lightdir = { 0, 0, 0 },
		transparent_offset = 0, -- float
		frameblend = { -- frameblend_t[MAX_FRAMEBLENDS] (engine/model_alias.luau's { subframe, lerp })
			{ subframe = 0, lerp = 0 },
			{ subframe = 0, lerp = 0 },
			{ subframe = 0, lerp = 0 },
			{ subframe = 0, lerp = 0 },
			{ subframe = 0, lerp = 0 },
			{ subframe = 0, lerp = 0 },
			{ subframe = 0, lerp = 0 },
			{ subframe = 0, lerp = 0 },
		},
		skeleton = nil, -- skeleton_t * (prvm_cmds.EdictFrameBlend's skeleton), nil = NULL
		decalsystem = nil, -- decalsystem_t (the renderer), nil = zeroed
		-- the members cl_main.c CL_UpdateRenderEntity / CL_SetEntityColormapColors / CL_UpdateEntityShading set
		inversematrix = nil, -- matrix4x4_t, nil = zeroed
		mins = { 0, 0, 0 },
		maxs = { 0, 0, 0 },
		colormap_pantscolor = { 0, 0, 0 },
		colormap_shirtcolor = { 0, 0, 0 },
		internaleffects = 0,
		render_fullbright = { 0, 0, 0 },
		render_glowmod = { 0, 0, 0 },
		render_modellight_ambient = { 0, 0, 0 },
		render_modellight_diffuse = { 0, 0, 0 },
		render_modellight_lightdir = { 0, 0, 0 },
		render_modellight_specular = { 0, 0, 0 },
		render_lightmap_ambient = { 0, 0, 0 },
		render_lightmap_diffuse = { 0, 0, 0 },
		render_lightmap_specular = { 0, 0, 0 },
		render_rtlight_diffuse = { 0, 0, 0 },
		render_rtlight_specular = { 0, 0, 0 },
		render_modellight_forced = false,
		render_rtlight_disabled = false,
		last_trace_visibility = 0, -- double
	}
end

-- entity_persistent_t (client.h L622-635), zeroed
local function entity_persistent_New(): any
	return {
		trail_origin = { 0, 0, 0 },
		oldorigin = { 0, 0, 0 },
		oldangles = { 0, 0, 0 },
		neworigin = { 0, 0, 0 },
		newangles = { 0, 0, 0 },
		lerpstarttime = 0, -- vec_t
		lerpdeltatime = 0, -- vec_t
		muzzleflash = 0, -- float
		trail_time = 0, -- float
		trail_allowed = false,
	}
end

-- protocol.luau (entity_state_t), resolved on first use (it requires modules that require this one)
local protocolmod: any = nil
local function PROTOCOL(): any
	if not protocolmod then
		protocolmod = (require :: any)("./protocol")
	end
	return protocolmod
end

-- entity_t (client.h L637-652), zeroed (Mem_Alloc'd memory)
function client.entity_New(): any
	local p = PROTOCOL()
	return {
		state_baseline = p.EntityState_New(),
		state_previous = p.EntityState_New(),
		state_current = p.EntityState_New(),
		persistent = entity_persistent_New(),
		render = client.entity_render_New(),
	}
end

-- scoreboard_t (client.h L694-709), zeroed
function client.scoreboard_New(): any
	return {
		name = "",
		frags = 0,
		colors = 0,
		qw_userid = 0,
		qw_userinfo = "",
		qw_entertime = 0,
		qw_ping = 0,
		qw_packetloss = 0,
		qw_movementloss = 0,
		qw_spectator = 0,
		qw_team = "",
		qw_skin = "",
	}
end

-- cl.statsf[i]: the float of the bits of cl.stats[i] (cl.statsf = (float *)cl.stats)
local statsbuf = buffer.create(4)
function client.statsf(i: number): number
	buffer.writei32(statsbuf, 0, client.cl.stats[i] or 0)
	return buffer.readf32(statsbuf, 0)
end

local function newcls(): any
	local dp_downloadack = {}
	for i = 0, client.CL_MAX_DOWNLOADACKS - 1 do
		dp_downloadack[i] = { start = 0, size = 0 }
	end
	local rcon_addresses, rcon_commands, rcon_timeout = {}, {}, {}
	for i = 0, client.MAX_RCONS - 1 do
		rcon_addresses[i] = lhnet.LHNETADDRESS_New()
		rcon_commands[i] = ""
		rcon_timeout[i] = 0
	end
	return {
		state = client.ca_dedicated, -- cactive_t state (L827); Host_ServerOptions: a dedicated server
		demonum = 0, -- L835
		demoname = "", -- L839
		demorecording = false, -- L843
		demoplayback = false, -- L846
		timedemo = false, -- L848
		forcetrack = 0, -- L850
		demofile = nil, -- L851
		demopaused = false, -- L863
		connect_trying = false, -- L868
		connect_remainingtries = 0, -- L869
		connect_nextsendtime = 0, -- L870 (double)
		connect_mysocket = nil, -- L871
		connect_address = lhnet.LHNETADDRESS_New(), -- L872
		rcon_address = lhnet.LHNETADDRESS_New(), -- L873
		protocol = 0, -- L876 (PROTOCOL_UNKNOWN)
		rcon_trying = 0, -- L879
		rcon_addresses = rcon_addresses, -- L880
		rcon_commands = rcon_commands, -- L881
		rcon_timeout = rcon_timeout, -- L882
		rcon_ringpos = 0, -- L883
		signon = 0, -- L887
		netcon = nil :: any, -- L889
		dp_downloadack = dp_downloadack, -- L893
		servermovesequence = 0, -- L896 (unsigned int)
		qw_qport = 0, -- L901
		qw_downloadname = "", -- L907
		qw_downloadmemory = nil, -- L908
		qw_downloadmemorycursize = 0, -- L909
		qw_downloadmemorymaxsize = 0, -- L910
		qw_downloadnumber = 0, -- L911
		qw_downloadpercent = 0, -- L912
		qw_downloadspeedcount = 0, -- L916
		qw_download_deflate = false, -- L918
		userinfo = "", -- L928
		connect_userinfo = "", -- L931
		capturevideo = { active = false, realtime = false, framerate = 0 }, -- L934
		crypto = { authenticated = false, use_aes = false }, -- L937
		proquake_servermod = 0, -- L940
		proquake_serverversion = 0, -- L941
		proquake_serverflags = 0, -- L942
		caughtcsprogsdata = nil, -- L945
		caughtcsprogsdatasize = 0, -- L946
		demo_lastcsprogssize = 0, -- L844 (fs_offset_t)
		demo_lastcsprogscrc = 0, -- L845
	}
end

-- client_static_t cls (client.h L825-956)
client.cls = newcls()

local function vec2(): { { number } }
	return { { 0, 0, 0 }, { 0, 0, 0 } }
end

-- client_state_t (client.h L1099-1490): the zeroed members (memset 0), set into `cl`
function client.CL_ClearStruct(cl: any)
	table.clear(cl)
	cl.islocalgame = false -- L1102
	cl.sendnoptime = 0 -- L1105 (float)
	cl.cmd = client.usercmd_New() -- L1108
	local movecmd = table.create(client.CL_MAX_USERCMDS)
	for i = 1, client.CL_MAX_USERCMDS do
		movecmd[i] = client.usercmd_New()
	end
	cl.movecmd = movecmd -- L1110 (C element i at [i + 1])
	local stats = {}
	for i = 0, client.MAX_CL_STATS - 1 do
		stats[i] = 0
	end
	cl.stats = stats -- L1114
	cl.olditems = 0 -- L1117
	local item_gettime = {}
	for i = 0, 31 do
		item_gettime[i] = 0
	end
	cl.item_gettime = item_gettime -- L1119 (float[32], 0-based)
	cl.activeweapon = 0 -- L1121
	cl.weapontime = 0 -- L1123 (float)
	cl.faceanimtime = 0 -- L1125 (float)
	local cshifts, prev_cshifts = {}, {}
	for i = 0, client.NUM_CSHIFTS - 1 do
		cshifts[i] = { destcolor = { 0, 0, 0 }, percent = 0, alphafade = 0 }
		prev_cshifts[i] = { destcolor = { 0, 0, 0 }, percent = 0, alphafade = 0 }
	end
	cl.cshifts = cshifts -- L1131
	cl.prev_cshifts = prev_cshifts -- L1133
	cl.mviewangles = vec2() -- L1142
	cl.viewangles = { 0, 0, 0 }
	cl.mpunchangle = vec2() -- L1144
	cl.punchangle = { 0, 0, 0 }
	cl.mpunchvector = vec2() -- L1146
	cl.punchvector = { 0, 0, 0 }
	cl.mvelocity = vec2() -- L1148
	cl.velocity = { 0, 0, 0 }
	cl.mviewzoom = { 0, 0 } -- L1150
	cl.viewzoom = 0
	cl.fixangle = { false, false } -- L1156
	cl.movement_predicted = false -- L1161
	cl.movement_replay = false -- L1163
	cl.movement_origin = { 0, 0, 0 } -- L1165
	cl.movement_velocity = { 0, 0, 0 } -- L1166
	cl.idealpitch = 0 -- L1182 (float)
	cl.sensitivityscale = 0 -- L1189 (float)
	cl.csqc_vidvars = { drawworld = false, drawenginesbar = false, drawcrosshair = false } -- L1190
	cl.csqc_model_precache = {} -- L1193 (struct model_s *[MAX_MODELS], C index, nil = NULL)
	cl.csqc_wantsmousemove = false -- L1191
	cl.csqc_paused = false -- L1192
	cl.paused = false -- L1199
	cl.onground = false -- L1200
	cl.inwater = false -- L1201
	cl.intermission = 0 -- L1213
	cl.completed_time = 0 -- L1215 (double)
	cl.mtime = { 0, 0 } -- L1218 (double[2])
	cl.time = 0 -- L1225 (double)
	cl.oldtime = 0 -- L1225 (double)
	cl.realframetime = 0 -- L1228 (double)
	cl.last_received_message = 0 -- L1237 (float)
	cl.model_precache = {} -- L1240 (C index, nil = NULL)
	cl.sound_precache = {} -- L1241 (C index, nil = NULL)
	cl.model_name = {} -- L1244 (C index, nil = "")
	cl.sound_name = {} -- L1245 (C index, nil = "")
	cl.worldmessage = "" -- L1248 (char[40])
	cl.worldbasename = "" -- L1250
	cl.worldname = "" -- L1251
	cl.worldnamenoextension = "" -- L1252
	cl.viewentity = 0 -- L1254
	cl.realplayerentity = 0 -- L1257
	cl.playerentity = 0 -- L1262
	cl.maxclients = 0 -- L1264
	cl.gametype = 0 -- L1266
	cl.model_bolt, cl.model_bolt2, cl.model_bolt3, cl.model_beam = nil, nil, nil, nil -- L1269-1272
	cl.foundtalk2wav = false -- L1281
	cl.worldmodel = nil -- L1286
	cl.cdtrack, cl.looptrack = 0, 0 -- L1292
	cl.scores = nil -- L1297 (scoreboard_t *, 0-based)
	cl.parsingtextmode = client.CL_PARSETEXTMODE_NONE -- L1300
	cl.parsingtextplayerindex = 0 -- L1301
	cl.parsingtextexpectingpingforscores = 0 -- L1307
	cl.latestframenumsposition = 0 -- L1312
	local lfn, lsn = {}, {}
	for i = 0, client.LATESTFRAMENUMS - 1 do
		lfn[i] = 0
		lsn[i] = 0
	end
	cl.latestframenums = lfn -- L1313
	cl.latestsendnums = lsn -- L1314 (unsigned int)
	cl.entitydatabase, cl.entitydatabase4, cl.entitydatabaseqw = nil, nil, nil -- L1315-1317
	cl.lastquakeentity = 0 -- L1320
	cl.isquakeentity = {} -- L1321 (0-based, nil = 0)
	cl.playerstandmins = { 0, 0, 0 } -- L1324
	cl.playerstandmaxs = { 0, 0, 0 }
	cl.playercrouchmins = { 0, 0, 0 }
	cl.playercrouchmaxs = { 0, 0, 0 }
	cl.max_entities = 0 -- L1332
	cl.max_csqcrenderentities = 0
	cl.max_static_entities = 0
	cl.max_effects = 0
	cl.max_beams = 0
	cl.max_dlights = 0
	cl.max_lightstyle = 0
	cl.max_brushmodel_entities = 0
	cl.max_particles = 0
	cl.max_decals = 0
	cl.max_showlmps = 0 -- L1342
	cl.entities = nil -- L1344 (0-based entity_t tables)
	cl.csqcrenderentities = nil -- L1345
	cl.entities_active = nil -- L1346
	cl.static_entities = nil -- L1347
	cl.effects = nil -- L1348
	cl.beams = nil -- L1349
	cl.dlights = nil -- L1350
	cl.lightstyle = nil -- L1351
	cl.brushmodel_entities = nil -- L1352
	cl.particles = nil -- L1353
	cl.decals = nil -- L1354
	cl.showlmps = nil -- L1355
	cl.num_entities = 0 -- L1357
	cl.num_static_entities = 0
	cl.num_brushmodel_entities = 0
	cl.num_effects = 0
	cl.num_beams = 0
	cl.num_dlights = 0
	cl.num_particles = 0
	cl.num_decals = 0
	cl.num_showlmps = 0 -- L1365
	cl.particles_updatetime = 0 -- L1367 (double)
	cl.decals_updatetime = 0 -- L1368 (double)
	cl.free_particle = 0 -- L1369
	cl.free_decal = 0 -- L1370
	cl.decalsequence = 0 -- L1330 (unsigned int)
	cl.loadmodel_current = 0 -- L1373
	cl.downloadmodel_current = 0
	cl.loadmodel_total = 0
	cl.loadsound_current = 0
	cl.downloadsound_current = 0
	cl.loadsound_total = 0
	cl.downloadcsqc = false
	cl.loadcsqc = false
	cl.loadbegun = false
	cl.loadfinished = false -- L1382
	cl.qw_serverinfo = "" -- L1387 (char[MAX_SERVERINFO_STRING])
	cl.qw_servercount = 0 -- L1393
	cl.qw_teamplay = 0 -- L1396
	cl.lastpackettime = 0 -- L1403 (double)
	cl.moveflags = 0 -- L1406 (unsigned int)
	-- float movevars_* (L1407-1439)
	cl.movevars_wallfriction = 0
	cl.movevars_waterfriction = 0
	cl.movevars_friction = 0
	cl.movevars_timescale = 0
	cl.movevars_gravity = 0
	cl.movevars_stopspeed = 0
	cl.movevars_maxspeed = 0
	cl.movevars_spectatormaxspeed = 0
	cl.movevars_accelerate = 0
	cl.movevars_airaccelerate = 0
	cl.movevars_wateraccelerate = 0
	cl.movevars_entgravity = 0
	cl.movevars_jumpvelocity = 0
	cl.movevars_edgefriction = 0
	cl.movevars_maxairspeed = 0
	cl.movevars_stepheight = 0
	cl.movevars_airaccel_qw = 0
	cl.movevars_airaccel_qw_stretchfactor = 0
	cl.movevars_airaccel_sideways_friction = 0
	cl.movevars_airstopaccelerate = 0
	cl.movevars_airstrafeaccelerate = 0
	cl.movevars_maxairstrafespeed = 0
	cl.movevars_airstrafeaccel_qw = 0
	cl.movevars_aircontrol = 0
	cl.movevars_aircontrol_power = 0
	cl.movevars_aircontrol_penalty = 0
	cl.movevars_warsowbunny_airforwardaccel = 0
	cl.movevars_warsowbunny_accel = 0
	cl.movevars_warsowbunny_topspeed = 0
	cl.movevars_warsowbunny_turnaccel = 0
	cl.movevars_warsowbunny_backtosideratio = 0
	cl.movevars_ticrate = 0
	cl.movevars_airspeedlimit_nonqw = 0
	cl.qw_validsequence = 0 -- L1456
	local qwd = {}
	for i = 0, client.QW_UPDATE_BACKUP - 1 do
		qwd[i] = 0
	end
	cl.qw_deltasequence = qwd -- L1458 (unsigned int, 0-based)
	cl.csqc_server2csqcentitynumber = {} -- L1462 (0-based, nil = 0)
	cl.csqc_loaded = false -- L1463
	cl.csqc_vieworigin = { 0, 0, 0 } -- L1464
	cl.csqc_viewangles = { 0, 0, 0 } -- L1465
	cl.csqc_vieworiginfromengine = { 0, 0, 0 } -- L1466
	cl.csqc_viewanglesfromengine = { 0, 0, 0 } -- L1467
	cl.csqc_printtextbuf = "" -- L1471
	cl.world = nil -- L1474 (world_t of engine/world.luau, created by CL_SetupWorldModel)
	cl.lastdeathorigin = { 0, 0, 0 } -- L1480
	cl.engineskeletonobjects = nil -- L1488
	-- the members of view.c / cl_main.c's scene path (engine/view.luau, engine/cl_main.luau)
	cl.stairsmoothz = 0 -- L1127 (float)
	cl.stairsmoothtime = 0 -- L1128 (double)
	cl.gunangles_prev = { 0, 0, 0 } -- L1171
	cl.gunangles_highpass = { 0, 0, 0 }
	cl.gunangles_adjustment_lowpass = { 0, 0, 0 }
	cl.gunangles_adjustment_highpass = { 0, 0, 0 }
	cl.gunorg_prev = { 0, 0, 0 } -- L1176
	cl.gunorg_highpass = { 0, 0, 0 }
	cl.gunorg_adjustment_lowpass = { 0, 0, 0 }
	cl.gunorg_adjustment_highpass = { 0, 0, 0 }
	cl.pitchvel = 0 -- L1183 (float)
	cl.nodrift = false -- L1184
	cl.driftmove = 0 -- L1185 (float)
	cl.laststop = 0 -- L1186 (double)
	cl.oldonground = false -- L1204
	cl.lastongroundtime = 0 -- L1205 (double)
	cl.hitgroundtime = 0 -- L1206 (double)
	cl.bob2_smooth = 0 -- L1207 (float)
	cl.bobfall_speed = 0 -- L1208 (float)
	cl.bobfall_swing = 0 -- L1209 (float)
	cl.calcrefdef_prevtime = 0 -- L1210 (double)
	cl.deathfade = 0 -- L1231 (float)
	cl.viewent = nil -- L1289 entity_t viewent (created by CL_ClearState: entity_New needs protocol.luau)
	cl.qw_modelindex_spike, cl.qw_modelindex_flag = 0, 0 -- L1442-1444
	cl.qw_intermission_origin = { 0, 0, 0 } -- L1447
	cl.qw_intermission_angles = { 0, 0, 0 } -- L1448
	cl.qw_num_nails = 0 -- L1451
	cl.qw_nails = {} -- L1452 vec_t qw_nails[255][6] (0-based rows)
	cl.qw_weaponkick = 0 -- L1454 (float)
	cl.csqc_viewmodelmatrixfromengine = matrixlib.new() -- L1468
	cl.csqc_listenermatrix = matrixlib.new() -- L1469
	cl.csqc_usecsqclistener = false -- L1470
end

-- client_state_t cl (client.h L1099-1490)
client.cl = {} :: any
client.CL_ClearStruct(client.cl)

--[[
	The renderer is not ported: the model loaders' `cls.state != ca_dedicated` branches (skin frames, lightmap
	textures: model_alias.luau, model_brush.luau, model_sprite.luau, model_shared.luau read
	cvar.cls_state_dedicated) cannot run yet. Until the renderer sets client.renderer_available, a non-dedicated
	host keeps cvar.cls_state_dedicated true (so it also echoes SV_BroadcastPrint and skips the CVAR_USERINFO
	CL_SetInfo of cvar.c like a dedicated server); the engine modules of the client read client.cls.state itself.
	A render backend (platform/render) sets client.renderer_available = true when it installs; cl_main.CL_Init and
	every non-dedicated host frame (host.Host_Main_Frame, before the commands run) call CL_StateChanged, so a
	listen server's `map` then loads models the non-dedicated way. Headless (no backend) nothing changes.
]]
client.renderer_available = false

-- keep the stand-ins of cls.state in the modules that read it in step (call after every cls.state assignment)
function client.CL_StateChanged()
	local s = client.cls.state
	cvar.cls_state_dedicated = s == client.ca_dedicated or not client.renderer_available
	cmd.cls_state_connected = s == client.ca_connected
end

-- the static zeroed memory of a fresh process (cls with cls.state = ca_dedicated, a zeroed cl); host.c
-- Host_Init_Dedicated calls it
function client.reset()
	local cls = client.cls
	table.clear(cls)
	for k, v in newcls() do
		cls[k] = v
	end
	client.CL_ClearStruct(client.cl)
	client.CL_StateChanged()
end

return client
