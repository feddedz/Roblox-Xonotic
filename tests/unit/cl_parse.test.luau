--!strict
-- CL_ParseServerMessage (engine/cl_parse.luau, cl_parse.c L3392-4272) on hand-built server messages. The serverinfo
-- and the clientdata are written by the server's own writers (sv_main.SV_SendServerinfo,
-- sv_main.SV_WriteClientdataToMessage, on the synthetic server prog of tests/unit/sv_send.test.luau), so writer and
-- reader are checked against each other; the other svc_* are written with the MSG_ writers as sv_main.c / QC
-- builtins write them. Covered: svc_print, stufftext (Cbuf and the csqc_* direct execution), serverinfo
-- (precache lists, world names, CL_SignonReply 1 player info), signonnum 2 / 3, nop, time, clientdata + setangle +
-- damage, setview, lightstyle, updatename / frags / colors, updatestat / updatestatubyte, killedmonster /
-- foundsecret, setpause, cdtrack, intermission / finale / cutscene, spawnbaseline / 2, spawnstatic, the hook
-- paths (sound, stopsound, spawnstaticsound2, temp_entity, particle, pointparticles, trailparticles, effect2,
-- skybox, centerprint) with their parsed values, showlmp / hidelmp, precache, version, csqcentities (the parse
-- stops), a truncated message (Host_Error "Bad server message") and an unknown svc (Host_Error "Illegible").
-- Expectations derived from cl_parse.c / sv_main.c / common.c (no C reference vectors yet).
local t = require("../_lib/t")
local cl_main = require("../../engine/cl_main")
local cl_parse = require("../../engine/cl_parse")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local common = require("../../engine/common")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local fs = require("../../engine/fs")
local f32 = require("../../engine/_port/f32")
local host = require("../../engine/host")
local host_cmd = require("../../engine/host_cmd")
local lhnet = require("../../engine/lhnet")
local netconn = require("../../engine/netconn")
local prvm_edict = require("../../engine/prvm_edict")
local server = require("../../engine/server")
local sv_main = require("../../engine/sv_main")
local sv_user = require("../../engine/sv_user")

local R = f32.round
local P = common.PROTOCOL
local LOOP = lhnet.LHNETADDRESSTYPE_LOOP
local W, WS, WL, WF = common.MSG_WriteByte, common.MSG_WriteShort, common.MSG_WriteLong, common.MSG_WriteFloat
local WStr = common.MSG_WriteString

return function(ctx: t.Ctx)
	local lines: { string } = {}
	local oldsink = console.sink
	console.sink = function(l: string)
		table.insert(lines, l)
	end
	local function said(s: string): boolean
		for _, l in lines do
			if string.find(l, s, 1, true) then
				return true
			end
		end
		return false
	end
	local oldidealpitch = sv_user.SV_SetIdealPitch
	sv_user.SV_SetIdealPitch = function() end
	fs.SetProvider({
		files = {},
		load = function(_p: string): string?
			return nil
		end,
	})
	host.Host_Init_Dedicated({ maxclients = 2 })
	server.Clear()
	local svs = host_cmd.svs :: any
	svs.clients = {}
	svs.maxclients = 2
	local oldrealtime = prvm_edict.realtime
	prvm_edict.realtime = 10

	-- the synthetic server prog of sv_send.test.luau
	local FIELDS = {
		{ "origin", 3 },
		{ "angles", 3 },
		{ "mins", 3 },
		{ "maxs", 3 },
		{ "velocity", 3 },
		{ "punchangle", 3 },
		{ "punchvector", 3 },
		{ "view_ofs", 3 },
		{ "color", 3 },
		{ "colormod", 3 },
		{ "glowmod", 3 },
		{ "modelindex", 1 },
		{ "model", 1 },
		{ "effects", 1 },
		{ "flags", 1 },
		{ "waterlevel", 1 },
		{ "idealpitch", 1 },
		{ "fixangle", 1 },
		{ "dmg_take", 1 },
		{ "dmg_save", 1 },
		{ "dmg_inflictor", 1 },
		{ "items", 1 },
		{ "items2", 1 },
		{ "weaponmodel", 1 },
		{ "viewzoom", 1 },
		{ "gravity", 1 },
		{ "weaponframe", 1 },
		{ "armorvalue", 1 },
		{ "health", 1 },
		{ "currentammo", 1 },
		{ "ammo_shells", 1 },
		{ "ammo_nails", 1 },
		{ "ammo_rockets", 1 },
		{ "ammo_cells", 1 },
		{ "weapon", 1 },
		{ "message", 1 },
		{ "sounds", 1 },
		{ "solid", 1 },
	}
	local GLOBALS = { { "self", 1 }, { "other", 1 }, { "time", 1 }, { "serverflags", 1 }, { "total_secrets", 1 } }
	local prog: any = prvm_edict.NewProg("server")
	prog.fieldofs_cache, prog.globalofs_cache = {}, {}
	local n = 0
	for _, f in FIELDS do
		prog.fieldofs_cache[f[1]] = n
		n += f[2]
	end
	prog.entityfields = n
	n = 28
	for _, g in GLOBALS do
		prog.globalofs_cache[g[1]] = n
		n += g[2]
	end
	prog.numglobals = n
	prog.globals = buffer.create(n * 4)
	prog.max_edicts = 32
	prog.reserved_edicts = 0
	prog.limit_edicts = 512
	prog.strings = "\0Tiny Map\0"
	prog.stringssize = #prog.strings
	prvm_edict.PRVM_MEM_Alloc(prog)
	prog.num_edicts = 16
	cvar.prvm_prog_list[0] = prog
	local function setF(e: number, f: string, v: number)
		buffer.writef32(prog.edictsfields, (e * prog.entityfields + prvm_edict.FieldOfs(prog, f)) * 4, v)
	end
	local function setI(e: number, f: string, v: number)
		buffer.writei32(prog.edictsfields, (e * prog.entityfields + prvm_edict.FieldOfs(prog, f)) * 4, v)
	end
	local function setV(e: number, f: string, x: number, y: number, z: number)
		local o = (e * prog.entityfields + prvm_edict.FieldOfs(prog, f)) * 4
		buffer.writef32(prog.edictsfields, o, x)
		buffer.writef32(prog.edictsfields, o + 4, y)
		buffer.writef32(prog.edictsfields, o + 8, z)
	end
	local sv = server.sv :: any
	sv.protocol = P.DARKPLACES7
	sv.time = 5.25
	sv.models = {}
	sv.model_precache = { [0] = "", [1] = "maps/tiny.bsp", [2] = "*1", [3] = "progs/thing.md3" }
	sv.sound_precache = { [0] = "", [1] = "misc/x.wav", [2] = "weapons/y.wav" }

	-- the client: a non-dedicated host (CL_Init) with a connection over the loopback socket
	local cls, cl = client.cls, client.cl
	cls.state = client.ca_disconnected
	client.CL_StateChanged()
	cl_main.CL_Init()
	netconn.NetConn_OpenServerPort(nil, LOOP, 1, 1)
	netconn.NetConn_OpenClientPort(nil, LOOP, 2)
	local _, _, clsockets, ncl = netconn.sockets()
	local svaddr = lhnet.LHNETADDRESS_New()
	lhnet.LHNETADDRESS_FromPort(svaddr, LOOP, 1)
	local conn = netconn.NetConn_Open(clsockets[ncl], svaddr)
	cls.netcon = conn
	cls.state = client.ca_connected
	client.CL_StateChanged()
	cls.protocol = P.DARKPLACES3 -- (NetConn_ConnectionEstablished's initial protocol)

	-- the hooks record what they get
	local got: { [string]: { any } } = {}
	for _, name in
		{
			"S_StartSound_StartPosition_Flags",
			"S_StopSound",
			"S_StaticSound",
			"CL_ParticleEffect",
			"CL_ParticleTrail",
			"CL_Effect",
			"R_SetSkyBox",
			"SCR_CenterPrint",
			"V_ParseDamage",
			"S_PrecacheSound",
		}
	do
		cl_parse.hooks[name] = function(...: any)
			got[name] = table.pack(...)
			if name == "S_PrecacheSound" then
				return { name = (...) }
			end
			return nil
		end
	end

	local m = netconn.cl_message
	local function msg(build: (any) -> ())
		common.SZ_Clear(m)
		build(m)
		common.MSG_BeginReading(m)
		cl_parse.CL_ParseServerMessage()
	end
	local function msgstring(s: string)
		common.SZ_Clear(m)
		common.SZ_Write(m, s)
		common.MSG_BeginReading(m)
		cl_parse.CL_ParseServerMessage()
	end
	local function pending(): string
		return buffer.readstring(conn.message.data, 0, conn.message.cursize)
	end

	------------------------------------------------------------------------------------------------------------
	-- svc_serverinfo (SV_SendServerinfo) -> CL_ParseServerInfo, svc_signonnum 1 -> CL_SignonReply
	------------------------------------------------------------------------------------------------------------
	local c = sv_main.client(0)
	c.active = true
	c.netconnection = { message = common.SZ_New(65536), address = "test", cleartime = 0, timeout = 0 }
	c.netconnection.message.allowoverflow = true
	prog.filecrc = 1234
	setI(0, "message", 1) -- "Tiny Map"
	setF(0, "sounds", 3)
	sv.csqc_progname = "csprogs.dat"
	sv.csqc_progsize = 1000
	sv.csqc_progcrc = 4321
	sv_main.SV_SendServerinfo(c)
	local info = buffer.readstring(c.netconnection.message.data, 0, c.netconnection.message.cursize)
	msgstring(info)
	t.eq(ctx, cls.protocol, P.DARKPLACES7, "serverinfo: cls.protocol = DP7 (3504)")
	t.eq(ctx, cl.maxclients, 2, "cl.maxclients")
	t.eq(ctx, cl.gametype, 1, "cl.gametype GAME_DEATHMATCH")
	t.eq(ctx, cl.worldmessage, "Tiny Map", "cl.worldmessage")
	t.eq(ctx, cl.model_name[1], "maps/tiny.bsp", "model_name[1]")
	t.eq(ctx, cl.model_name[2], "*1", "model_name[2]")
	t.eq(ctx, cl.model_name[3], "progs/thing.md3", "model_name[3]")
	t.eq(ctx, cl.model_name[4], nil, "model list ends")
	t.eq(ctx, cl.sound_name[1], "misc/x.wav", "sound_name[1]")
	t.eq(ctx, cl.sound_name[2], "weapons/y.wav", "sound_name[2]")
	t.eq(ctx, cl.loadmodel_total, 4, "loadmodel_total = nummodels")
	t.eq(ctx, cl.loadsound_total, 3, "loadsound_total = numsounds")
	t.eq(ctx, cl.worldname, "maps/tiny.bsp", "cl.worldname")
	t.eq(ctx, cl.worldnamenoextension, "maps/tiny", "cl.worldnamenoextension (FS_StripExtension)")
	t.eq(ctx, cl.worldbasename, "tiny", "cl.worldbasename")
	t.eq(ctx, cvar.Cvar_VariableString("cl_worldmessage").str, "Tiny Map", "cl_worldmessage cvar")
	t.ok(ctx, cl.sound_precache[2] ~= nil and cl.sound_precache[2].name == "weapons/y.wav", "S_PrecacheSound hook")
	t.eq(ctx, cl.cdtrack, 3, "svc_cdtrack")
	t.eq(ctx, cl.viewentity, 1, "svc_setview -> viewentity")
	t.eq(ctx, cl.playerentity, 1, "playerentity")
	t.eq(ctx, cls.signon, 1, "svc_signonnum 1")
	t.ok(ctx, said("Server: Xonotic build"), "svc_print reached the console (CSQC_AddPrintText without csqc)")
	t.eq(ctx, cvar.Cvar_VariableString("csqc_progsize").str, "1000", "stufftext csqc_progsize executed at once")
	t.eq(ctx, cvar.Cvar_VariableString("csqc_progcrc").str, "4321", "stufftext csqc_progcrc (READONLY lifted)")
	t.eq(ctx, cvar.Cvar_VariableString("csqc_progname").str, "csprogs.dat", "stufftext csqc_progname")
	t.ok(ctx, string.find(cmd.pending(), "cl_serverextension_download 2", 1, true) ~= nil, "other stufftext -> Cbuf")
	t.ok(
		ctx,
		string.find(cmd.pending(), "cl_begindownloads", 1, true) ~= nil,
		"CL_SignonReply 1 queues cl_begindownloads"
	)
	local pi = pending()
	t.ok(ctx, string.find(pi, '\4name "', 1, true) ~= nil, "CL_SendPlayerInfo: name")
	t.ok(ctx, string.find(pi, string.char(4) .. "color ", 1, true) ~= nil, "CL_SendPlayerInfo: color")
	t.ok(ctx, string.find(pi, string.char(4) .. "rate ", 1, true) ~= nil, "CL_SendPlayerInfo: rate")
	t.ok(ctx, string.find(pi, string.char(4) .. "rate_burstsize ", 1, true) ~= nil, "CL_SendPlayerInfo: rate_burstsize")
	common.SZ_Clear(conn.message)
	t.eq(ctx, cl.entities[0].state_current.active, 1, "CL_ClearState: entity 0 active")
	t.eq(ctx, cl.entities[5].state_baseline.alpha, 255, "CL_ClearState: baselines = defaultstate")
	t.eq(ctx, cl.max_entities, 256, "max_entities MAX_ENITIES_INITIAL")

	------------------------------------------------------------------------------------------------------------
	-- signon 2 / 3, nop, time, clientdata (SV_WriteClientdataToMessage), setangle, damage
	------------------------------------------------------------------------------------------------------------
	msg(function(b)
		W(b, 25)
		W(b, 2)
	end)
	t.eq(ctx, cls.signon, 2, "svc_signonnum 2")
	t.ok(ctx, string.find(pending(), string.char(4) .. "spawn" .. string.char(0), 1, true) ~= nil, "signon 2: spawn")
	common.SZ_Clear(conn.message)

	local ent = 1
	c.edict = 1
	server.host_client = c
	buffer.fill(prog.edictsfields, ent * prog.entityfields * 4, 0, prog.entityfields * 4)
	setF(ent, "flags", 512) -- FL_ONGROUND
	setV(ent, "velocity", 100, -50, 0)
	setV(ent, "punchangle", 0, 2.5, 0)
	setV(ent, "punchvector", 0, 0, 1)
	setV(ent, "angles", 10, 20, 30)
	setF(ent, "fixangle", 1)
	setF(ent, "dmg_take", 5)
	setF(ent, "dmg_save", 3)
	setI(ent, "dmg_inflictor", 2)
	setF(ent, "health", 100)
	setV(ent, "view_ofs", 0, 0, 35.5)
	setV(2, "origin", 8, 16, 32)
	local cd = common.SZ_New(1400)
	W(cd, 1) -- svc_nop
	W(cd, 7) -- svc_time
	WF(cd, sv.time)
	sv_main.SV_WriteClientdataToMessage(c, ent, cd, {})
	msgstring(buffer.readstring(cd.data, 0, cd.cursize))
	t.ok(ctx, said("<-- server to client keepalive"), "svc_nop before signon 4")
	t.eq(ctx, cl.mtime[1], R(5.25), "svc_time -> cl.mtime[0]")
	t.eq(ctx, cl.time, R(5.25), "before signon 4: cl.time = the new time")
	local a16 = function(x: number): number
		local v = math.floor(x * (65536 / 360) + 0.5)
		return R(v * (360 / 65536))
	end
	t.eq(ctx, cl.viewangles[1], a16(10), "svc_setangle viewangles[0]")
	t.eq(ctx, cl.viewangles[2], a16(20), "svc_setangle viewangles[1]")
	t.eq(ctx, cl.fixangle[1], true, "fixangle[0]")
	t.eq(ctx, cl.mvelocity[1][1], 100, "clientdata velocity[0]")
	t.eq(ctx, cl.mvelocity[1][2], -50, "clientdata velocity[1]")
	t.eq(ctx, cl.mpunchangle[1][2], a16(2.5), "clientdata punchangle[1]")
	t.eq(ctx, cl.mpunchvector[1][3], 1, "clientdata punchvector[2]")
	t.eq(ctx, cl.onground, true, "SU_ONGROUND")
	t.eq(ctx, cl.stats[16], 0, "DP7: no SU_VIEWHEIGHT (the viewheight is a stat), STAT_VIEWHEIGHT not reset")
	t.eq(ctx, cl.mviewzoom[1], R(2 * R(1 / 255)), "DP7: STAT_VIEWZOOM 0 not reset, mviewzoom = max(0, 2) * (1/255)")
	local dmg = got.V_ParseDamage
	t.ok(ctx, dmg ~= nil and dmg[1] == 3 and dmg[2] == 5, "svc_damage: armor 3, blood 5 to the V_ParseDamage hook")
	t.ok(ctx, dmg ~= nil and dmg[3][1] == 8 and dmg[3][3] == 32, "svc_damage: from = the inflictor origin")

	msg(function(b)
		W(b, 25)
		W(b, 3)
	end)
	t.eq(ctx, cls.signon, 3, "svc_signonnum 3")
	t.ok(ctx, string.find(pending(), string.char(4) .. "begin" .. string.char(0), 1, true) ~= nil, "signon 3: begin")
	common.SZ_Clear(conn.message)
	local ok, err = pcall(msg, function(b)
		W(b, 25)
		W(b, 2)
	end)
	t.ok(
		ctx,
		not ok and string.find(tostring(err), "Received signon 2 when at 3", 1, true) ~= nil,
		"signon going back: Host_Error"
	)

	-- svc_entities at signon 3: the final signon stage, then protocol.EntityFrame5_CL_ReadFrame (DP7)
	cl.entities[6].state_current.active = 1
	msg(function(b)
		W(b, 57)
		WL(b, 42) -- framenum
		WL(b, 7) -- movesequence (DP7)
		WS(b, 0x8000 + 6) -- remove entity 6
		WS(b, 0x8000) -- terminator
	end)
	t.eq(ctx, cls.signon, client.SIGNONS, "svc_entities at signon 3: signon 4")
	t.eq(ctx, cl.latestframenums[0], 42, "CL_NewFrameReceived (protocol.clhooks) recorded the frame for clc_ackframe")
	t.eq(ctx, cls.servermovesequence, 7, "cls.servermovesequence")
	t.eq(ctx, cl.entities[6].state_current.active, 0, "entity 6 removed (defaultstate)")
	t.eq(ctx, cl.entities[6].state_previous.active, 1, "the previous state slid")

	------------------------------------------------------------------------------------------------------------
	-- the pure state messages
	------------------------------------------------------------------------------------------------------------
	msg(function(b)
		W(b, 12) -- svc_lightstyle
		W(b, 3)
		WStr(b, "abcz")
		W(b, 13) -- svc_updatename
		W(b, 1)
		WStr(b, "player two")
		W(b, 14) -- svc_updatefrags
		W(b, 1)
		WS(b, -3)
		W(b, 17) -- svc_updatecolors
		W(b, 1)
		W(b, 0x4C)
		W(b, 3) -- svc_updatestat
		W(b, 0)
		WL(b, 75)
		W(b, 51) -- svc_updatestatubyte
		W(b, 4)
		W(b, 200)
		W(b, 27) -- svc_killedmonster
		W(b, 28) -- svc_foundsecret
		W(b, 28)
		W(b, 24) -- svc_setpause
		W(b, 1)
		W(b, 5) -- svc_setview
		WS(b, 300)
		W(b, 4) -- svc_version
		WL(b, 3504)
	end)
	t.eq(ctx, cl.lightstyle[3].map, "abcz", "svc_lightstyle map")
	t.eq(ctx, cl.lightstyle[3].length, 4, "svc_lightstyle length")
	t.eq(ctx, cl.scores[1].name, "player two", "svc_updatename")
	t.eq(ctx, cl.scores[1].frags, -3, "svc_updatefrags (signed short)")
	t.eq(ctx, cl.scores[1].colors, 0x4C, "svc_updatecolors")
	t.eq(ctx, cl.stats[0], 75, "svc_updatestat")
	t.eq(ctx, cl.stats[4], 200, "svc_updatestatubyte")
	t.eq(ctx, cl.stats[14], 1, "svc_killedmonster -> STAT_MONSTERS")
	t.eq(ctx, cl.stats[13], 2, "svc_foundsecret x2 -> STAT_SECRETS")
	t.eq(ctx, cl.paused, true, "svc_setpause")
	t.eq(ctx, cl.viewentity, 300, "svc_setview 300")
	t.eq(ctx, cl.max_entities, 512, "CL_ExpandEntities for viewentity 300: (300 & ~255) + 256")
	t.ok(
		ctx,
		cl.entities[511] ~= nil and cl.entities[511].state_baseline.alpha == 255,
		"expanded entities = defaultstate"
	)
	t.eq(ctx, cl.playerentity, 1, "playerentity stays (300 > maxclients)")
	t.eq(ctx, cls.protocol, P.DARKPLACES7, "svc_version")

	-- intermission / finale / cutscene
	cl.time = 9
	msg(function(b)
		W(b, 30)
	end)
	t.eq(ctx, cl.intermission, 1, "svc_intermission")
	t.eq(ctx, cl.completed_time, 9, "completed_time latched")
	msg(function(b)
		W(b, 31)
		WStr(b, "the end")
	end)
	t.eq(ctx, cl.intermission, 2, "svc_finale")
	t.eq(ctx, got.SCR_CenterPrint and got.SCR_CenterPrint[1], "the end", "svc_finale text -> SCR_CenterPrint")
	msg(function(b)
		W(b, 26)
		WStr(b, "centered")
	end)
	t.eq(
		ctx,
		got.SCR_CenterPrint and got.SCR_CenterPrint[1],
		"centered",
		"svc_centerprint -> SCR_CenterPrint (no csqc)"
	)

	-- baselines and statics
	local function baseline(b: any, large: boolean)
		if large then
			WS(b, 2)
			WS(b, 300)
		else
			W(b, 2)
			W(b, 7)
		end
		W(b, 1) -- colormap
		W(b, 2) -- skin
		for i = 1, 3 do
			WF(b, i * 10.5) -- coord32f (DP7)
			common.MSG_WriteAngle16i(b, i * 30)
		end
	end
	msg(function(b)
		W(b, 22) -- svc_spawnbaseline
		WS(b, 9)
		baseline(b, false)
		W(b, 55) -- svc_spawnbaseline2
		WS(b, 10)
		baseline(b, true)
		W(b, 56) -- svc_spawnstatic2
		baseline(b, true)
	end)
	local b9 = cl.entities[9].state_baseline
	t.eq(ctx, b9.modelindex, 2, "spawnbaseline modelindex")
	t.eq(ctx, b9.frame, 7, "spawnbaseline frame")
	t.eq(ctx, b9.skin, 2, "spawnbaseline skin")
	t.eq(ctx, b9.origin[2], 21, "spawnbaseline origin[1]")
	t.eq(ctx, b9.angles[3], a16(90), "spawnbaseline angles[2]")
	t.eq(ctx, b9.active, 1, "spawnbaseline active")
	t.eq(ctx, cl.entities[9].state_current.origin[1], 10.5, "state_current = baseline")
	t.eq(ctx, cl.entities[10].state_baseline.frame, 300, "spawnbaseline2: short frame")
	t.eq(ctx, cl.num_static_entities, 1, "spawnstatic2: one static entity")
	t.eq(ctx, cl.static_entities[0].render.framegroupblend[1].frame, 300, "static render frame")

	-- hook paths
	got = {}
	msg(function(b)
		W(b, 6) -- svc_sound: volume + attenuation + large entity
		W(b, 1 + 2 + 8)
		W(b, 128)
		W(b, 32) -- attenuation 0.5
		WS(b, 1000) -- entity
		W(b, 5) -- channel (char)
		W(b, 2) -- sound index
		WF(b, 1)
		WF(b, 2)
		WF(b, 3)
		W(b, 16) -- svc_stopsound
		WS(b, 9 * 8 + 3)
		W(b, 59) -- svc_spawnstaticsound2
		WF(b, 4)
		WF(b, 5)
		WF(b, 6)
		WS(b, 1)
		W(b, 255)
		W(b, 64)
		W(b, 61) -- svc_pointparticles
		WS(b, 17)
		WF(b, 1)
		WF(b, 2)
		WF(b, 3)
		WF(b, 0)
		WF(b, 0)
		WF(b, 9)
		WS(b, 4)
		W(b, 60) -- svc_trailparticles
		WS(b, 9)
		WS(b, 18)
		for i = 1, 6 do
			WF(b, i)
		end
		W(b, 53) -- svc_effect2
		WF(b, 7)
		WF(b, 8)
		WF(b, 9)
		WS(b, 3)
		WS(b, 2)
		W(b, 4)
		W(b, 20)
		W(b, 37) -- svc_skybox
		WStr(b, "sky1")
		W(b, 54) -- svc_precache (DP7): sound 3
		WS(b, 32768 + 3)
		WStr(b, "misc/z.wav")
	end)
	local snd = got.S_StartSound_StartPosition_Flags
	t.ok(ctx, snd ~= nil, "svc_sound -> S_StartSound_StartPosition_Flags")
	if snd then
		t.eq(ctx, snd[1], 1000, "sound entity (SND_LARGEENTITY short)")
		t.eq(ctx, snd[2], 5, "sound channel (char)")
		t.eq(ctx, snd[3] and snd[3].name, "weapons/y.wav", "sfx = cl.sound_precache[2]")
		t.eq(ctx, snd[4][3], 3, "sound origin")
		t.eq(ctx, snd[5], R(128 / 255), "fvol = nvolume / 255.0f")
		t.eq(ctx, snd[6], 0.5, "attenuation = byte / 64.0")
		t.eq(ctx, snd[9], 1, "speed 1 without SND_SPEEDUSHORT4000")
	end
	t.ok(
		ctx,
		got.S_StopSound ~= nil and got.S_StopSound[1] == 9 and got.S_StopSound[2] == 3,
		"svc_stopsound entity / channel"
	)
	local ss = got.S_StaticSound
	t.ok(
		ctx,
		ss ~= nil and ss[2][1] == 4 and ss[3] == R(255 / 255) and ss[4] == 64,
		"svc_spawnstaticsound2 -> S_StaticSound"
	)
	local pp = got.CL_ParticleEffect
	t.ok(ctx, pp ~= nil and pp[1] == 17 and pp[2] == 4 and pp[5][3] == 9, "svc_pointparticles -> CL_ParticleEffect")
	local tp = got.CL_ParticleTrail
	t.ok(
		ctx,
		tp ~= nil and tp[1] == 18 and tp[4][3] == 6 and tp[7] == cl.entities[9],
		"svc_trailparticles -> CL_ParticleTrail"
	)
	local ef = got.CL_Effect
	t.ok(ctx, ef ~= nil and ef[2] == 3 and ef[3] == 2 and ef[4] == 4 and ef[5] == 20, "svc_effect2 -> CL_Effect")
	t.eq(ctx, got.R_SetSkyBox and got.R_SetSkyBox[1], "sky1", "svc_skybox")
	t.ok(ctx, cl.sound_precache[3] ~= nil and cl.sound_precache[3].name == "misc/z.wav", "svc_precache sound")

	-- temp entities: TE_GUNSHOT (CL_ParticleEffect EFFECT_TE_GUNSHOT), TE_BLOOD (signed char dir), svc_particle
	got = {}
	msg(function(b)
		W(b, 23)
		W(b, 50) -- TE_BLOOD
		WF(b, 1)
		WF(b, 2)
		WF(b, 3)
		W(b, 0xFE) -- -2
		W(b, 3)
		W(b, 4)
		W(b, 9)
	end)
	local tb = got.CL_ParticleEffect
	t.ok(ctx, tb ~= nil and tb[1] == 17 and tb[2] == 9 and tb[5][1] == -2, "TE_BLOOD -> EFFECT_TE_BLOOD, count, dir")
	msg(function(b)
		W(b, 18) -- svc_particle
		WF(b, 1)
		WF(b, 2)
		WF(b, 3)
		W(b, 16)
		W(b, 0xF0)
		W(b, 0)
		W(b, 255)
		W(b, 73)
	end)
	local sp = got.CL_ParticleEffect
	t.ok(
		ctx,
		sp ~= nil and sp[1] == 35 and sp[2] == 1024 and sp[5][1] == 1 and sp[5][2] == -1 and sp[8] == 73,
		"svc_particle: count 255 -> 1024, dir / 16"
	)

	-- showlmp / hidelmp
	msg(function(b)
		W(b, 35)
		WStr(b, "lbl")
		WStr(b, "gfx/pic")
		WS(b, 10)
		WS(b, -20)
	end)
	t.ok(ctx, cl.showlmps ~= nil and cl.showlmps[0].isactive and cl.showlmps[0].y == -20, "svc_showlmp")
	msg(function(b)
		W(b, 36)
		WStr(b, "lbl")
	end)
	t.eq(ctx, cl.showlmps[0].isactive, false, "svc_hidelmp")

	-- svc_csqcentities without a loaded CSQC: the parse ends (C: Host_Error), nothing after it is read
	cl.stats[0] = 1
	msg(function(b)
		W(b, 58)
		WS(b, 5)
		W(b, 1)
		W(b, 3)
		W(b, 0)
		WL(b, 999)
	end)
	t.eq(ctx, cl.stats[0], 1, "svc_csqcentities: the parse of the message ends there")

	------------------------------------------------------------------------------------------------------------
	-- error paths
	------------------------------------------------------------------------------------------------------------
	ok, err = pcall(msg, function(b)
		W(b, 3) -- svc_updatestat with no long
		W(b, 0)
		WS(b, 1)
	end)
	t.ok(
		ctx,
		not ok and string.find(tostring(err), "Host_Error: CL_ParseServerMessage: Bad server message", 1, true) ~= nil,
		"truncated message: Host_Error Bad server message: " .. tostring(err)
	)
	ok, err = pcall(msg, function(b)
		W(b, 1)
		W(b, 45) -- unknown
	end)
	t.ok(
		ctx,
		not ok and string.find(tostring(err), "Illegible server message", 1, true) ~= nil,
		"unknown svc: Host_Error Illegible server message"
	)
	t.ok(ctx, said("packet dump:   1:svc_nop  45:"), "the packet dump of the command log")
	ok, err = pcall(msg, function(b)
		W(b, 13) -- svc_updatename >= maxclients
		W(b, 5)
		WStr(b, "x")
	end)
	t.ok(
		ctx,
		not ok and string.find(tostring(err), "svc_updatename >= cl.maxclients", 1, true) ~= nil,
		"svc_updatename range"
	)

	-- svc_disconnect -> CL_Disconnect (demonum -1 after a connect: here 0, so CL_NextDemo; set it)
	cls.demonum = -1
	msg(function(b)
		W(b, 2)
	end)
	t.eq(ctx, cls.state, client.ca_disconnected, "svc_disconnect -> CL_Disconnect")
	t.eq(ctx, cls.netcon, nil, "connection closed")

	-- restore
	for _, name in
		{
			"S_StartSound_StartPosition_Flags",
			"S_StopSound",
			"S_StaticSound",
			"CL_ParticleEffect",
			"CL_ParticleTrail",
			"CL_Effect",
			"R_SetSkyBox",
			"SCR_CenterPrint",
			"V_ParseDamage",
			"S_PrecacheSound",
		}
	do
		cl_parse.hooks[name] = nil
	end
	netconn.NetConn_CloseClientPorts()
	netconn.NetConn_CloseServerPorts()
	netconn.reset_state() -- (the challenges / port statics of a fresh process: the next test's server must not see this client's challenge)
	local pl = lhnet.lhnet_packetlist :: any -- (no loopback packet left queued for the next test)
	pl.next = pl
	pl.prev = pl
	client.reset()
	sv_user.SV_SetIdealPitch = oldidealpitch
	sv_main.ClearClient(sv_main.client(0))
	svs.clients = {}
	server.Clear()
	server.host_client = nil
	sv.csqc_progname = ""
	prvm_edict.realtime = oldrealtime
	fs.SetProvider(nil)
	console.sink = oldsink
end
