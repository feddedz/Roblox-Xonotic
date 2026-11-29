--!strict
-- The client commands of host_cmd.c (engine/host_cmd.luau) on a small fake server (synthetic prog: field / global
-- offsets put straight into the FieldOfs / GlobalOfs caches, as tests/unit/sv_readclient.test.luau does; two
-- network clients "alice" in slot 0 and "bob" in slot 1 with fake netconnections whose message buffers are read
-- back). Each command runs through cmd.Cmd_ExecuteString from a client (src_client, server.host_client set, what
-- VM_SV_clientcommand / SV_ReadClientMessage do) and from the console (src_command, this process is a dedicated
-- server: cls.state == ca_dedicated). Expectations derived from host_cmd.c / host.c (no C reference vectors).
local t = require("../_lib/t")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local common = require("../../engine/common")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local host_cmd = require("../../engine/host_cmd")
local netconn = require("../../engine/netconn")
local prvm_edict = require("../../engine/prvm_edict")
local server = require("../../engine/server")
local sv_main = require("../../engine/sv_main")
local f32 = require("../../engine/_port/f32")

local R = f32.round
local P = common.PROTOCOL

return function(ctx: t.Ctx)
	local lines: { string } = {}
	local oldsink = console.sink
	console.sink = function(l: string)
		table.insert(lines, l)
	end
	local function said(s: string): boolean
		for _, l in lines do
			if l == s then
				return true
			end
		end
		return false
	end
	fs.SetProvider({
		files = {},
		load = function(_p: string): string?
			return nil
		end,
	})
	host.Host_Init_Dedicated({ maxclients = 2 })
	server.Clear()
	local svs = host_cmd.svs :: any
	local oldclients, oldmax = svs.clients, svs.maxclients
	svs.clients = {}
	svs.maxclients = 2
	local oldrealtime = prvm_edict.realtime
	prvm_edict.realtime = 3725.5
	local oldcheats = host_cmd.allowcheats
	local oldprog = cvar.prvm_prog_list[0]
	local olduserinfo = client.cls.userinfo
	local oldhostname = cvar.Cvar_FindVar("hostname").string.str
	local oldpausable = cvar.Cvar_FindVar("pausable").string.str
	-- SV_DropClient's network calls (engine/netconn.luau) on the fake connections
	local nc: any = netconn
	local savednc = {
		send = nc.NetConn_SendUnreliableMessage,
		close = nc.NetConn_Close,
		heartbeat = nc.NetConn_Heartbeat,
	}
	local unreliables = 0
	nc.NetConn_SendUnreliableMessage = function()
		unreliables += 1
		return 0
	end
	nc.NetConn_Close = function() end
	nc.NetConn_Heartbeat = function() end

	local FIELDS = {
		"flags",
		"movetype",
		"health",
		"netname",
		"playermodel",
		"playerskin",
		"team",
		"clientcolors",
		"pmodel",
		"clientstatus",
		"classname",
		"items",
		"ammo_shells",
		"ammo_nails",
		"ammo_rockets",
		"ammo_cells",
		"weapon",
		"frame",
		"modelindex",
	}
	local prog: any = prvm_edict.NewProg("server")
	prog.fieldofs_cache, prog.globalofs_cache = {}, {}
	for k, f in FIELDS do
		prog.fieldofs_cache[f] = k - 1
	end
	prog.entityfields = #FIELDS
	prog.globalofs_cache.self = 28
	prog.globalofs_cache.time = 29
	prog.numglobals = 30
	prog.globals = buffer.create(30 * 4)
	prog.max_edicts = 32
	prog.reserved_edicts = 0
	prog.limit_edicts = 512
	prog.strings = "\0viewthing\0"
	prog.stringssize = #prog.strings
	prvm_edict.PRVM_MEM_Alloc(prog)
	prog.num_edicts = 8
	prog.funcoffsets = { SV_ChangeTeam = 0, ClientKill = 11, SV_ParseClientCommand = 0 }
	cvar.prvm_prog_list[0] = prog
	local qccalls: { { fnum: number, self: number, time: number, parm0: number } } = {}
	prog.ExecuteProgram = function(p: any, fnum: number, _m: string)
		table.insert(qccalls, {
			fnum = fnum,
			self = buffer.readi32(p.globals, 28 * 4),
			time = buffer.readf32(p.globals, 29 * 4),
			parm0 = buffer.readf32(p.globals, 4 * 4),
		})
	end

	local function getF(e: number, f: string): number
		return buffer.readf32(prog.edictsfields, (e * prog.entityfields + prog.fieldofs_cache[f]) * 4)
	end
	local function setF(e: number, f: string, v: number)
		buffer.writef32(prog.edictsfields, (e * prog.entityfields + prog.fieldofs_cache[f]) * 4, v)
	end
	local function getS(e: number, f: string): string
		return prvm_edict.PRVM_GetString(
			prog,
			buffer.readi32(prog.edictsfields, (e * prog.entityfields + prog.fieldofs_cache[f]) * 4)
		)
	end

	local sv = server.sv :: any
	sv.protocol = P.DARKPLACES7
	sv.time = 5.0
	sv.active = true
	sv.name = "testmap"

	local function newclient(slot: number, name: string): any
		local c = sv_main.client(slot)
		sv_main.ClearClient(c)
		c.active = true
		c.spawned = true
		c.begun = true
		c.edict = slot + 1
		c.name.str = name
		c.old_name.str = name
		c.netconnection = { message = common.SZ_New(65536), address = "test" .. slot, cleartime = 0, timeout = 0 }
		c.netconnection.message.allowoverflow = true
		c.connecttime = 0
		setF(slot + 1, "health", 100)
		setF(slot + 1, "movetype", 3)
		return c
	end
	local alice = newclient(0, "unconnected")
	local bob = newclient(1, "bob")

	-- the svc_print strings in a client's reliable message (and clear it)
	local function prints(c: any): { string }
		local m = c.netconnection.message
		local s = buffer.readstring(m.data, 0, m.cursize)
		m.cursize = 0
		local out = {}
		local p = 1
		while p <= #s do
			if string.byte(s, p) == 8 then
				local z = string.find(s, "\0", p + 1, true) or (#s + 1)
				table.insert(out, string.sub(s, p + 1, z - 1))
				p = z + 1
			else
				table.insert(out, "<raw:" .. string.sub(s, p) .. ">")
				break
			end
		end
		return out
	end
	local function rawmsg(c: any): string
		local m = c.netconnection.message
		local s = buffer.readstring(m.data, 0, m.cursize)
		m.cursize = 0
		return s
	end
	local function reliable(): string
		local m = sv.reliable_datagram
		local s = buffer.readstring(m.data, 0, m.cursize)
		m.cursize = 0
		return s
	end
	local function clear()
		table.clear(lines)
		prints(alice)
		prints(bob)
		reliable()
		table.clear(qccalls)
	end
	-- a command from client c (VM_SV_clientcommand) / from the server console
	local function fromclient(c: any, s: string)
		local save = server.host_client
		server.host_client = c
		cmd.Cmd_ExecuteString(s, cmd.src_client, true)
		server.host_client = save
	end
	local function fromconsole(s: string)
		cmd.Cmd_ExecuteString(s, cmd.src_command, false)
	end

	------------------------------------------------------------------------------------------------------------
	-- name
	------------------------------------------------------------------------------------------------------------
	clear()
	fromclient(alice, 'name "Alice^1"')
	t.eq(ctx, alice.name.str, "Alice^1^7", "name: a trailing color code gets a ^7 reset")
	t.eq(ctx, alice.old_name.str, "Alice^1^7", "old_name follows")
	t.eq(ctx, getS(1, "netname"), "Alice^1^7", "netname edict field points at host_client->name")
	t.eq(ctx, reliable(), "\13\0Alice^1^7\0", "svc_updatename slot 0 + name into sv.reliable_datagram")
	local ap, bp = prints(alice), prints(bob)
	t.eq(ctx, ap[1], "unconnected ^7changed name to Alice^1^7\n", "begun: broadcast to alice")
	t.eq(ctx, bp[1], "unconnected ^7changed name to Alice^1^7\n", "begun: broadcast to bob")
	t.ok(ctx, said("unconnected ^7changed name to Alice^1^7"), "dedicated server echoes the broadcast (sv_echobprint)")
	t.eq(ctx, alice.nametime, 3725.5 + 5, "nametime = realtime + sv_namechangetimer")

	clear()
	fromclient(alice, "name Other")
	t.eq(ctx, prints(alice)[1], "You can't change name more than once every 5.0 seconds!\n", "name change timer")
	t.eq(ctx, alice.name.str, "Alice^1^7", "name unchanged inside the timer")
	cvar.Cvar_Set("sv_namechangetimer", "-3")
	alice.nametime = 0
	fromclient(alice, "name Alice^1^7")
	t.eq(ctx, reliable(), "", "the same name: no svc_updatename")
	t.eq(ctx, #prints(alice), 0, "the same name: no broadcast")
	t.eq(ctx, alice.nametime, 3725.5, "max(0.0f, -3): nametime = realtime")
	cvar.Cvar_Set("sv_namechangetimer", "5")

	local function rename(c: any, s: string): string
		c.nametime = 0
		fromclient(c, s)
		return c.name.str
	end
	clear()
	t.eq(ctx, rename(alice, 'name "\1x"'), "^7\1x", "chat prefix char 1 at the start: ^7 inserted")
	t.eq(ctx, rename(alice, "name abc^"), "abc^^", "unfinished color code: the tag is doubled")
	t.eq(ctx, rename(alice, "name a^xF00b"), "a^xF00b^7", "^xRGB code: reset appended")
	t.eq(ctx, rename(alice, "name a^2b^7"), "a^2b^7", "ends in the default color: nothing appended")
	t.eq(ctx, rename(alice, "name a^^2"), "a^^2", "escaped ^^ is not a color code")
	t.eq(ctx, rename(alice, "name two words here"), "two words here", "Cmd_Args() for more than one argument")
	local long = string.rep("n", 200)
	t.eq(ctx, rename(alice, "name " .. long), string.rep("n", 127), "strlcpy to MAX_SCOREBOARDNAME - 1")
	local long2 = string.rep("m", 125) .. "^1"
	t.eq(ctx, rename(alice, "name " .. long2), long2, "no room for ^7 (strlen >= sizeof - 2): not appended")
	local long3 = string.rep("q", 126) .. "^"
	t.eq(ctx, rename(alice, "name " .. long3), string.rep("q", 126), "full-length unfinished code: last char removed")
	t.eq(ctx, rename(bob, "name Alice^1^7"), "Alice^1^7", "no duplicate-name handling in the engine (QC's job)")
	t.eq(ctx, rename(alice, "name \195\164lice"), "\195\164lice", "UTF-8 bytes kept")
	clear()
	rename(alice, "name Alice")
	rename(bob, "name Bob")
	alice.nametime, bob.nametime = 0, 0
	clear()
	bob.begun = false
	rename(bob, "name Bobby")
	t.eq(ctx, #prints(alice), 0, "not begun: no broadcast")
	t.eq(ctx, reliable(), "\13\1Bobby\0", "svc_updatename slot 1")
	rename(bob, "name Bob")
	bob.begun = true

	clear()
	fromconsole("name Console^3Guy")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_name").string.str, "Console^3Guy", "console: _cl_name set")
	t.eq(ctx, alice.name.str, "Alice", "console: no client renamed")
	fromconsole("name " .. long)
	t.ok(ctx, said("Your name is longer than 127 chars! It has been truncated."), "console: truncation message")
	t.ok(ctx, said("name: " .. string.rep("n", 127)), "console: the truncated name printed")
	table.clear(lines)
	fromconsole("name")
	t.ok(ctx, said("name: " .. string.rep("n", 127)), "console: name without arguments prints _cl_name")
	cvar.Cvar_Set("_cl_name", "player")

	------------------------------------------------------------------------------------------------------------
	-- color / topcolor / bottomcolor
	------------------------------------------------------------------------------------------------------------
	clear()
	fromclient(alice, "color 4 12")
	t.eq(ctx, alice.colors, 76, "color 4 12: top*16 + bottom")
	t.eq(ctx, getF(1, "clientcolors"), 76, "clientcolors field")
	t.eq(ctx, getF(1, "team"), 13, "team = bottom + 1")
	t.eq(ctx, reliable(), "\17\0\76", "svc_updatecolors slot 0")
	fromclient(alice, "color 4 12")
	t.eq(ctx, reliable(), "", "unchanged colors: no svc_updatecolors")
	fromclient(alice, "color 20")
	t.eq(ctx, alice.colors, 68, "one argument: top = bottom, & 15")
	prog.funcoffsets.SV_ChangeTeam = 9
	clear()
	fromclient(bob, "color 3 5")
	t.eq(ctx, #qccalls, 1, "SV_ChangeTeam called instead")
	t.eq(ctx, qccalls[1] and qccalls[1].fnum, 9, "SV_ChangeTeam function")
	t.eq(ctx, qccalls[1] and qccalls[1].parm0, 53, "OFS_PARM0 = playercolor")
	t.eq(ctx, qccalls[1] and qccalls[1].self, 2, "self = host_client->edict")
	t.eq(ctx, qccalls[1] and qccalls[1].time, R(5.0), "time = sv.time")
	t.eq(ctx, bob.colors, 0, "SV_ChangeTeam path: the engine does not set colors itself")
	t.eq(ctx, reliable(), "", "SV_ChangeTeam path: nothing broadcast by the engine")
	prog.funcoffsets.SV_ChangeTeam = 0
	clear()
	fromconsole("color 3 5")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_color").integer, 53, "console: _cl_color")
	fromconsole("topcolor 7")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_color").integer, 7 * 16 + 5, "topcolor keeps bottom")
	fromconsole("bottomcolor 2")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_color").integer, 7 * 16 + 2, "bottomcolor keeps top")
	fromconsole("color")
	t.ok(ctx, said('"color" is "7 2"'), "console: color without arguments")
	fromconsole("topcolor")
	t.ok(ctx, said('"topcolor" is "7"'), "console: topcolor without arguments")
	cvar.Cvar_Set("_cl_color", "0")

	------------------------------------------------------------------------------------------------------------
	-- rate / rate_burstsize
	------------------------------------------------------------------------------------------------------------
	clear()
	fromclient(alice, "rate 500")
	t.eq(ctx, alice.rate, 500, "client rate stored unbounded (bounded when sending)")
	fromclient(alice, "rate 25000")
	t.eq(ctx, alice.rate, 25000, "client rate")
	fromclient(alice, "rate")
	t.eq(ctx, #lines, 0, "client rate without argument: nothing printed")
	fromconsole("rate 500")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_rate").integer, 1000, "console rate: max(NET_MINRATE, rate)")
	fromconsole("rate 30000")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_rate").integer, 30000, "console rate")
	fromclient(alice, "rate_burstsize 2048")
	t.eq(ctx, alice.rate_burstsize, 2048, "client rate_burstsize")
	fromconsole("rate_burstsize 512")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_rate_burstsize").integer, 512, "console rate_burstsize")
	table.clear(lines)
	fromclient(alice, "rate_burstsize")
	t.ok(ctx, said('"rate_burstsize" is "512"'), "rate_burstsize usage printed even for a client (C quirk)")
	cvar.Cvar_Set("_cl_rate", "20000")
	cvar.Cvar_Set("_cl_rate_burstsize", "1024")

	------------------------------------------------------------------------------------------------------------
	-- playermodel / playerskin / pmodel
	------------------------------------------------------------------------------------------------------------
	clear()
	fromclient(alice, "playermodel models/player/erebus.iqm")
	t.eq(ctx, alice.playermodel.str, "models/player/erebus.iqm", "playermodel stored")
	t.eq(ctx, getS(1, "playermodel"), "models/player/erebus.iqm", "playermodel edict field")
	t.eq(ctx, alice.old_model, "models/player/erebus.iqm", "old_model")
	fromclient(alice, "playerskin 3")
	t.eq(ctx, alice.playerskin.str, "3", "playerskin stored")
	t.eq(ctx, getS(1, "playerskin"), "3", "playerskin edict field")
	fromclient(alice, "playermodel " .. string.rep("p", 200))
	t.eq(ctx, #alice.playermodel.str, 127, "playermodel truncated to MAX_QPATH - 1")
	t.eq(ctx, reliable(), "", "no playermodel broadcast (commented out in C)")
	fromconsole("playermodel models/player/nyx.iqm")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_playermodel").string.str, "models/player/nyx.iqm", "console: _cl_playermodel")
	fromconsole("playerskin 1")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_playerskin").string.str, "1", "console: _cl_playerskin")
	fromclient(alice, "pmodel 3")
	t.eq(ctx, getF(1, "pmodel"), 3, "pmodel field")
	fromconsole("pmodel 2")
	t.eq(ctx, cvar.Cvar_FindVar("_cl_pmodel").integer, 2, "console: _cl_pmodel")
	cvar.Cvar_Set("_cl_playermodel", "")
	cvar.Cvar_Set("_cl_playerskin", "")
	cvar.Cvar_Set("_cl_pmodel", "0")

	------------------------------------------------------------------------------------------------------------
	-- say / say_team / tell
	------------------------------------------------------------------------------------------------------------
	cvar.Cvar_Set("hostname", "TestHost")
	clear()
	fromclient(alice, "say hello world")
	t.eq(ctx, prints(alice)[1], "\1Alice: hello world\n", "say: to alice")
	t.eq(ctx, prints(bob)[1], "\1Alice: hello world\n", "say: to bob")
	t.ok(ctx, said("Alice: hello world"), "say: dedicated console prints the text without \\001")
	clear()
	fromclient(alice, 'say "quoted text"')
	t.eq(ctx, prints(bob)[1], "\1Alice: quoted text\n", "say: surrounding quotes removed")
	clear()
	fromclient(alice, "say")
	t.eq(ctx, #prints(bob), 0, "say without text: nothing")
	clear()
	fromclient(alice, "say_team secret")
	t.eq(ctx, prints(bob)[1], "\1Alice: secret\n", "say_team without teamplay goes to everyone, as say")
	cvar.Cvar_Set("teamplay", "1")
	setF(1, "team", 5)
	setF(2, "team", 14)
	clear()
	fromclient(alice, "say_team secret")
	t.eq(ctx, prints(alice)[1], "\1(Alice): secret\n", "say_team: to the own team")
	t.eq(ctx, #prints(bob), 0, "say_team: not to the other team")
	setF(2, "team", 5)
	fromclient(alice, "say_team secret")
	t.eq(ctx, prints(bob)[1], "\1(Alice): secret\n", "say_team: same team")
	cvar.Cvar_Set("teamplay", "0")
	clear()
	fromconsole("say hi all")
	t.eq(ctx, prints(alice)[1], "\1<TestHost> hi all\n", "console say: <hostname>")
	cvar.Cvar_Set("sv_adminnick", "Admin")
	clear()
	fromconsole("say_team hi")
	t.eq(ctx, prints(bob)[1], "\1<Admin> hi\n", "console say_team: sv_adminnick, to everyone")
	cvar.Cvar_Set("sv_adminnick", "")
	clear()
	fromclient(alice, "tell bob psst there")
	t.eq(ctx, prints(bob)[1], "\1Alice tells you: psst there\n", "tell by name")
	t.eq(ctx, #prints(alice), 0, "tell: not to the sender")
	fromclient(alice, "tell BOB hi")
	t.eq(ctx, prints(bob)[1], "\1Alice tells you: hi\n", "tell: name compared case-insensitively")
	fromclient(alice, "tell #2 yo")
	t.eq(ctx, prints(bob)[1], "\1Alice tells you: yo\n", "tell by #slot")
	fromclient(alice, 'tell "bob" "quoted"')
	t.eq(ctx, prints(bob)[1], "\1Alice tells you: quoted\n", "tell: quoted name and text")
	fromclient(alice, 'tell bob "unterminated')
	t.eq(ctx, prints(alice)[1], "Host_Tell: missing end quote\n", "tell: missing end quote to the sender")
	t.eq(ctx, prints(bob)[1], "\1Alice tells you: unterminated\n", "tell: text still sent")
	fromclient(alice, "tell nobody hi")
	t.eq(ctx, prints(alice)[1], "Host_Tell: invalid player name/ID\n", "tell: unknown name")
	fromclient(alice, "tell #9 hi")
	t.eq(ctx, prints(alice)[1], "Host_Tell: invalid player name/ID\n", "tell: bad slot")
	fromclient(alice, "tell bob")
	t.eq(ctx, #prints(bob), 0, "tell: empty text sends nothing")
	clear()
	fromconsole("tell alice from the server")
	t.eq(ctx, prints(alice)[1], "\1<TestHost tells you> from the server\n", "console tell: <hostname tells you>")
	fromconsole("tell nobody x")
	t.ok(ctx, said("Host_Tell: invalid player name/ID"), "console tell: errors on the console")

	------------------------------------------------------------------------------------------------------------
	-- kill
	------------------------------------------------------------------------------------------------------------
	clear()
	setF(1, "health", 0)
	fromclient(alice, "kill")
	t.eq(ctx, prints(alice)[1], "Can't suicide -- already dead!\n", "kill: dead player refused")
	t.eq(ctx, #qccalls, 0, "kill: no QC call when dead")
	setF(1, "health", 100)
	buffer.writei32(prog.globals, 28 * 4, 0)
	fromclient(alice, "kill")
	t.eq(ctx, #qccalls, 1, "kill: ClientKill called")
	t.eq(ctx, qccalls[1] and qccalls[1].fnum, 11, "ClientKill function")
	t.eq(ctx, qccalls[1] and qccalls[1].self, 1, "self = the client")
	t.eq(ctx, qccalls[1] and qccalls[1].time, R(5.0), "time = sv.time")
	table.clear(lines)
	fromconsole("kill")
	t.ok(ctx, said('Can not send command "kill", not connected.'), "console kill: client command only")

	------------------------------------------------------------------------------------------------------------
	-- pause
	------------------------------------------------------------------------------------------------------------
	clear()
	cvar.Cvar_Set("pausable", "0")
	fromclient(alice, "pause")
	t.eq(ctx, prints(alice)[1], "Pause not allowed.\n", "pause: pausable 0 refuses clients on a dedicated server")
	t.eq(ctx, sv.paused, false, "not paused")
	cvar.Cvar_Set("pausable", "1")
	fromclient(bob, "pause")
	t.eq(ctx, sv.paused, true, "pausable 1: paused")
	t.eq(ctx, prints(alice)[1], "Bob paused the game\n", "pause broadcast")
	t.eq(ctx, reliable(), "\24\1", "svc_setpause 1")
	cvar.Cvar_Set("pausable", "0")
	clear()
	fromconsole("pause")
	t.eq(ctx, sv.paused, false, "console pause works with pausable 0")
	t.eq(ctx, prints(bob)[1], "TestHost unpaused the game\n", "console pause: hostname")
	t.eq(ctx, reliable(), "\24\0", "svc_setpause 0")
	cvar.Cvar_Set("pausable", "1")

	------------------------------------------------------------------------------------------------------------
	-- god / notarget / noclip / fly / give (cheats)
	------------------------------------------------------------------------------------------------------------
	clear()
	host_cmd.allowcheats = false
	for _, c in { "god", "notarget", "noclip", "fly", "give h 1" } do
		fromclient(alice, c)
		t.eq(
			ctx,
			prints(alice)[1],
			"No cheats allowed, use sv_cheats 1 and restart level to enable.\n",
			c .. ": refused without allowcheats"
		)
	end
	t.eq(ctx, getF(1, "flags"), 0, "flags untouched")
	host_cmd.allowcheats = true
	setF(1, "flags", 8)
	fromclient(alice, "god")
	t.eq(ctx, getF(1, "flags"), 8 + 64, "god: FL_GODMODE toggled on")
	t.eq(ctx, prints(alice)[1], "godmode ON\n", "godmode ON")
	fromclient(alice, "god")
	t.eq(ctx, getF(1, "flags"), 8, "god: off")
	t.eq(ctx, prints(alice)[1], "godmode OFF\n", "godmode OFF")
	fromclient(alice, "notarget")
	t.eq(ctx, getF(1, "flags"), 8 + 128, "notarget: FL_NOTARGET")
	t.eq(ctx, prints(alice)[1], "notarget ON\n", "notarget ON")
	fromclient(alice, "noclip")
	t.eq(ctx, getF(1, "movetype"), 8, "noclip: MOVETYPE_NOCLIP")
	t.eq(ctx, host_cmd.noclip_anglehack, true, "noclip_anglehack set")
	t.eq(ctx, prints(alice)[1], "noclip ON\n", "noclip ON")
	fromclient(alice, "noclip")
	t.eq(ctx, getF(1, "movetype"), 3, "noclip off: MOVETYPE_WALK")
	t.eq(ctx, host_cmd.noclip_anglehack, false, "noclip_anglehack cleared")
	t.eq(ctx, prints(alice)[1], "noclip OFF\n", "noclip OFF")
	fromclient(alice, "fly")
	t.eq(ctx, getF(1, "movetype"), 5, "fly: MOVETYPE_FLY")
	t.eq(ctx, prints(alice)[1], "flymode ON\n", "flymode ON")
	fromclient(alice, "fly")
	t.eq(ctx, getF(1, "movetype"), 3, "fly off")
	fromclient(alice, "give h 50")
	t.eq(ctx, getF(1, "health"), 50, "give h")
	fromclient(alice, "give s 20")
	t.eq(ctx, getF(1, "ammo_shells"), 20, "give s")
	fromclient(alice, "give 5")
	t.eq(ctx, getF(1, "items"), 8, "give 5: IT_SHOTGUN << 3")
	fromclient(alice, "give 1")
	t.eq(ctx, getF(1, "items"), 8, "give 1: nothing (t[0] < '2')")
	table.clear(lines)
	fromconsole("god")
	t.ok(ctx, said('Can not send command "god", not connected.'), "console god: client command only")
	host_cmd.allowcheats = false
	setF(1, "health", 100)

	------------------------------------------------------------------------------------------------------------
	-- ping / pings
	------------------------------------------------------------------------------------------------------------
	clear()
	alice.ping = R(0.25)
	bob.ping = R(0.0125)
	fromconsole("ping")
	t.ok(ctx, said("Client ping times:"), "ping: header")
	t.ok(ctx, said(" 250 Alice"), "ping: alice 250 ms")
	t.ok(ctx, said("  13 Bob"), "ping: bob 12.5 ms rounds to 13")
	fromclient(bob, "ping")
	local pp = prints(bob)
	t.eq(ctx, pp[1], "Client ping times:\n", "client ping: to the client")
	t.eq(ctx, pp[2], " 250 Alice\n", "client ping: line")
	alice.movement_count[3] = -1
	fromclient(alice, "pings")
	t.eq(ctx, rawmsg(alice), "\9pingplreport 250 0,1 13 0\n\0", "pings: stufftext pingplreport with ping / loss")
	alice.movement_count[3] = nil
	alice.ping, bob.ping = 0, 0

	------------------------------------------------------------------------------------------------------------
	-- status
	------------------------------------------------------------------------------------------------------------
	clear()
	alice.frags = 3
	bob.frags = -1
	bob.connecttime = 3725.5 - 59
	fromconsole("status")
	t.ok(ctx, said("host:     TestHost"), "status: host")
	t.ok(ctx, said("version:  Xonotic build - (gamename Xonotic)"), "status: version")
	t.ok(ctx, said("protocol: 3504 (DP7)"), "status: protocol")
	t.ok(ctx, said("map:      testmap"), "status: map")
	t.ok(ctx, said("players:  2 active (2 max)"), "status: players")
	t.ok(ctx, said("#1   Alice               3   1:02:05"), "status: alice line (default layout)")
	t.ok(ctx, said("   test0"), "status: alice address")
	t.ok(ctx, said("#2   Bob                -1   0:00:59"), "status: bob line")
	clear()
	fromconsole("status 1")
	t.ok(
		ctx,
		said("^3" .. string.format("%-47s", "test0") .. "  0    0  1:02:05    3  #1   ^7Alice"),
		"status 1: extended layout, odd row ^3"
	)
	t.ok(
		ctx,
		said("^7" .. string.format("%-47s", "test1") .. "  0    0  0:00:59   -1  #2   ^7Bob"),
		"status 1: even row ^7"
	)
	clear()
	cvar.Cvar_Set("sv_status_privacy", "1")
	fromclient(alice, "status 2")
	local sp = prints(alice)
	t.eq(ctx, sp[1], "host:     TestHost\n", "client status: sent to the client")
	t.eq(ctx, sp[8], "^3" .. string.format("%-47s", "hidden") .. " #1   ^7Alice\n", "status 2 privacy: hidden")
	cvar.Cvar_Set("sv_status_privacy", "0")
	alice.frags, bob.frags = 0, 0

	------------------------------------------------------------------------------------------------------------
	-- sendcvar (dedicated: to every client with a connection)
	------------------------------------------------------------------------------------------------------------
	clear()
	fromconsole("sendcvar cl_foo")
	t.eq(ctx, rawmsg(alice), "\9sendcvar cl_foo\n\0", "sendcvar: stufftext to alice")
	t.eq(ctx, rawmsg(bob), "\9sendcvar cl_foo\n\0", "sendcvar: stufftext to bob")

	------------------------------------------------------------------------------------------------------------
	-- kick
	------------------------------------------------------------------------------------------------------------
	clear()
	server.host_client = alice
	local bobmsg = bob.netconnection.message
	fromconsole("kick bob")
	local s = buffer.readstring(bobmsg.data, 0, bobmsg.cursize)
	t.eq(ctx, s, "\8Kicked by Console\n\0", "kick by name: Kicked by Console")
	t.eq(ctx, bob.active, false, "kick: dropped")
	t.ok(ctx, said('Client "Bob" dropped'), "kick: SV_DropClient ran")
	t.eq(ctx, server.host_client, alice, "kick: host_client restored")
	bob = newclient(1, "Bob")
	bobmsg = bob.netconnection.message
	clear()
	fromconsole("kick # 2 bye now")
	s = buffer.readstring(bobmsg.data, 0, bobmsg.cursize)
	t.eq(ctx, s, "\8Kicked by Console: bye now\n\0", "kick # slot with a reason")
	t.eq(ctx, bob.active, false, "kick #: dropped")
	bob = newclient(1, "Bob")
	bobmsg = bob.netconnection.message
	clear()
	fromconsole("kick nobody")
	t.eq(ctx, bob.active, true, "kick: unknown name does nothing")
	server.host_client = bob
	fromconsole("kick bob")
	t.eq(ctx, bob.active, true, "kick: can't kick yourself (host_client)")
	fromconsole("kick # 5")
	t.eq(ctx, bob.active, true, "kick #: out of range")
	server.host_client = alice
	fromclient(alice, "kick bob")
	t.ok(ctx, said('player "Alice" tried to kick bob'), "kick is a console command only")
	t.eq(ctx, bob.active, true, "not kicked by a client")

	------------------------------------------------------------------------------------------------------------
	-- version, viewthing commands, setinfo / userinfo default, pingplreport
	------------------------------------------------------------------------------------------------------------
	clear()
	fromconsole("version")
	t.ok(ctx, said("Version: Xonotic build -"), "version")
	fromconsole("viewframe 1")
	t.ok(ctx, said("No viewthing on map"), "viewframe: FindViewthing")
	t.eq(
		ctx,
		client.cls.userinfo,
		"\\name\\player\\team\\none\\topcolor\\0\\bottomcolor\\0\\rate\\10000\\msg\\1\\noaim\\1\\*ver\\dp",
		"Host_InitCommands default cls.userinfo"
	)
	table.clear(lines)
	fromconsole("setinfo")
	t.ok(ctx, said("                name player"), "setinfo: InfoString_Print %20s")
	t.ok(ctx, said("                *ver dp"), "setinfo: last key")
	do
		local cl = client.cl :: any
		local oldmax2, oldscores = cl.maxclients, cl.scores
		cl.maxclients = 2
		cl.scores = { [0] = client.scoreboard_New(), [1] = client.scoreboard_New() }
		fromconsole("pingplreport 50 3 120 010,7")
		t.eq(ctx, cl.scores[0].qw_ping, 50, "pingplreport ping 0")
		t.eq(ctx, cl.scores[0].qw_packetloss, 3, "pingplreport loss 0")
		t.eq(ctx, cl.scores[1].qw_packetloss, 8, "pingplreport loss: strtol base 0 (010 is octal)")
		t.eq(ctx, cl.scores[1].qw_movementloss, 7, "pingplreport movementloss after ','")
		cl.maxclients, cl.scores = oldmax2, oldscores
	end

	-- restore
	cvar.Cvar_Set("hostname", oldhostname)
	cvar.Cvar_Set("pausable", oldpausable)
	host_cmd.allowcheats = oldcheats
	host_cmd.noclip_anglehack = false
	require("../../engine/cl_main").noclip_anglehack = false
	nc.NetConn_SendUnreliableMessage = savednc.send
	nc.NetConn_Close = savednc.close
	nc.NetConn_Heartbeat = savednc.heartbeat
	sv_main.ClearClient(sv_main.client(0))
	sv_main.ClearClient(sv_main.client(1))
	svs.clients, svs.maxclients = oldclients, oldmax
	cvar.prvm_prog_list[0] = oldprog
	client.cls.userinfo = olduserinfo
	server.Clear()
	server.host_client = nil
	prvm_edict.realtime = oldrealtime
	fs.SetProvider(nil)
	console.sink = oldsink
	local _ = unreliables
end
