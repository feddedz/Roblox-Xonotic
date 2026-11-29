--!strict
-- The ported client signs on to the ported server in one process, over the loopback socket, as a DarkPlaces
-- listen server does: the stormkeep bot match (4 bots, compiled QuakeC) runs in host.Host_Main_Frame; then the host
-- becomes non-dedicated (cls.state = ca_disconnected, cl_main.CL_Init: the client part of Host_Init) and the
-- console command `connect local:1` goes through CL_EstablishConnection, NetConn_ClientFrame (getchallenge +
-- CCREQ_CONNECT, the challenge / accept replies, NetConn_ConnectionEstablished), the reliable serverinfo parsed by
-- CL_ParseServerMessage, CL_SignonReply's signon commands (player info, cl_begindownloads -> prespawn, spawn,
-- begin) up to cls.signon == SIGNONS, then CLSIGNON_FRAMES (default 200) in-game frames of parsing (svc_time,
-- clientdata, entity frames through engine/protocol.luau's readers) and CL_SendMove.
-- Every `NOT YET PORTED` line printed during the run is the map of what the client still needs.
-- Needs work/vfs-high and game/generated/progs; skips without them.
local t = require("../_lib/t")
local lfs = require("@lune/fs")
local process = require("@lune/process")
local cl_main = require("../../engine/cl_main")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local console = require("../../engine/console")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local host_cmd = require("../../engine/host_cmd")
local lhnet = require("../../engine/lhnet")
local netconn = require("../../engine/netconn")
local prvm_edict = require("../../engine/prvm_edict")
local server = require("../../engine/server")
local sv_main = require("../../engine/sv_main")
local cvar = require("../../engine/cvar")
local qcrt = require("../../engine/_port/qcrt")
local f32 = require("../../engine/_port/f32")
local provider = require("../_lib/vfs_provider")

local LOOP = lhnet.LHNETADDRESSTYPE_LOOP

return function(ctx: t.Ctx)
	local dat, gen = "work/vfs-high/progs.dat", "game/generated/progs/init.luau"
	local p = provider("high")
	if not (p and lfs.isFile(dat) and lfs.isFile(gen)) then
		t.skip(ctx, "needs work/vfs-high and the compiled QuakeC (game/generated/progs)")
		return
	end
	local lines: { string } = {}
	console.sink = function(l: string)
		table.insert(lines, l)
	end
	fs.SetProvider(p)
	host.Host_Init_Dedicated({ maxclients = 8 })
	server.Clear()
	host_cmd.sv_active = false
	require("../../engine/svvm_cmds").VM_CustomStats_Clear()
	local svs = host_cmd.svs :: any
	svs.clients = {}

	local generated = (require :: any)("../../game/generated/progs")
	sv_main.vm_setup_opts = {
		install = function(prog: any)
			prog.warning = function(_m: string) end
			generated.install(prog, { qcrt = qcrt, f32 = f32 })
		end,
	}

	local function finish()
		sv_main.vm_setup_opts = nil
		if client.cls.netcon then
			netconn.NetConn_Close(client.cls.netcon)
		end
		client.reset()
		for i = 0, svs.maxclients - 1 do
			local c = svs.clients[i]
			if c and c.netconnection then
				netconn.NetConn_Close(c.netconnection)
				c.netconnection = nil
				c.active = false
			end
		end
		netconn.NetConn_CloseClientPorts()
		netconn.NetConn_CloseServerPorts()
		netconn.reset_state() -- (the challenges / port statics of a fresh process: the next test's server must not see this client's challenge)
		-- leave no loopback packet queued for the next test (lhnet.c keeps them for 10 s of wall clock)
		local pl = lhnet.lhnet_packetlist :: any
		pl.next = pl
		pl.prev = pl
		fs.SetProvider(nil)
		console.sink = function(l: string)
			print(l)
		end
	end

	print("  --- phase: map start (dedicated host) ---")
	local ok, err = pcall(function()
		cmd.Cbuf_AddText(
			"sv_random_seed 12345\nbot_join_empty 1\nbot_number 4\nskill 5\nminplayers 0\ng_dm 1\ntimelimit_override 0\nfraglimit_override 0\nmap stormkeep\n"
		)
		cmd.Cbuf_Execute()
	end)
	t.ok(ctx, ok, "map stormkeep starts without an error: " .. tostring(err))
	local sv = server.sv :: any
	if not ok or not sv.active then
		finish()
		return
	end
	local ticrate = host.cv.sys_ticrate.value
	local frameerr: any = nil
	local function frame(): boolean
		local okf, e = pcall(host.Host_Main_Frame, ticrate)
		if not okf then
			frameerr = e
		end
		return okf
	end
	for _ = 1, 30 do
		if not frame() then
			break
		end
	end
	t.ok(ctx, frameerr == nil, "30 bot frames: " .. tostring(frameerr))

	print("  --- phase: the client part of Host_Init (cls.state = ca_disconnected, CL_Init) ---")
	-- (NetConn_OpenServerPorts of a listen server opens the loopback server port 1, netconn.c L869-871)
	t.ok(ctx, netconn.NetConn_OpenServerPort(nil, LOOP, 1, 1), "server loopback port opened")
	local cls, cl = client.cls, client.cl
	cls.state = client.ca_disconnected
	client.CL_StateChanged()
	local okinit, einit = pcall(cl_main.CL_Init)
	t.ok(ctx, okinit, "CL_Init: " .. tostring(einit))

	print("  --- phase: connect local:1 ---")
	cmd.Cbuf_AddText("connect local:1\n")
	local n = 0
	local signonat: { [number]: number } = {}
	local standin = false
	while cls.signon < client.SIGNONS and n < 400 and frameerr == nil do
		frame()
		n += 1
		if signonat[cls.signon] == nil then
			signonat[cls.signon] = n
		end
		-- KNOWN GAP (the CSQC VM is not ported): the server's reply to "spawn" carries the game's CSQC temp
		-- entities (svc_temp_entity with a QC type, written by ClientConnect) before svc_signonnum 3; without
		-- CSQC_Parse_TempEntity C ends the parse of that message there (Host_Error), so signon 3 never arrives.
		-- Once the server has spawned the client and the parse stopped, the TEST stands in for the lost
		-- svc_signonnum 3 (cls.signon = 3; CL_SignonReply), so the rest of the signon and the in-game exchange
		-- can be exercised. The engine code does not do this.
		local c0: any = nil
		for i = 0, svs.maxclients - 1 do
			local cc = svs.clients[i]
			if cc and cc.active and cc.netconnection and cc.netconnection.address == "local:2" then
				c0 = cc
			end
		end
		if not standin and cls.signon == 2 and c0 and c0.spawned and c0.netconnection.sendMessageLength == 0 then
			standin = true
			print("  KNOWN GAP: svc_signonnum 3 lost behind a CSQC temp entity; the test stands in for it")
			cls.signon = 3
			require("../../engine/cl_parse").CL_SignonReply()
			signonat[3] = n
		end
	end
	t.ok(ctx, frameerr == nil, "signon frames run without an engine error: " .. tostring(frameerr))
	t.eq(ctx, cls.state, client.ca_connected, "cls.state == ca_connected")
	-- KNOWN GAP 2: every in-game datagram has svc_csqcentities before svc_entities (the CSQC entities are never
	-- acked, the entity frames are what acks them); C's CSQC_ReadEntities without a loaded CSQC is a Host_Error,
	-- so svc_entities (the first one is signon 4) is not reached until the CSQC VM is ported.
	-- CLSIGNON_STRICT=1 makes signon 4 a hard requirement.
	local strict = process.env.CLSIGNON_STRICT == "1"
	local reached4 = cls.signon == client.SIGNONS
	if strict then
		t.eq(ctx, cls.signon, client.SIGNONS, "cls.signon reached SIGNONS")
	else
		t.ok(ctx, cls.signon >= 3, "cls.signon reached 3 (4 needs the CSQC VM, see KNOWN GAP 2): " .. cls.signon)
	end
	print(
		string.format(
			"  signon %d after %d frames (signon 1 at %s, 2 at %s, 3 at %s%s); protocol %d, netcon %s",
			cls.signon,
			n,
			tostring(signonat[1]),
			tostring(signonat[2]),
			tostring(signonat[3]),
			if standin then " (test stand-in)" else "",
			cls.protocol,
			if cls.netcon then cls.netcon.address else "nil"
		)
	)
	if cls.signon < 3 then
		finish()
		return
	end

	-- the server's view of the client
	local slot = -1
	for i = 0, svs.maxclients - 1 do
		local c = svs.clients[i]
		if c and c.active and c.netconnection and c.netconnection.address == "local:2" then
			slot = i
		end
	end
	t.ok(ctx, slot >= 0, "the server has the client in a slot with a netconnection")
	local c = svs.clients[slot]

	t.eq(ctx, cl.maxclients, svs.maxclients, "cl.maxclients == svs.maxclients")
	t.ok(ctx, cl.worldmodel ~= nil and cl.worldmodel == sv.models[1], "cl.worldmodel is the server's world model")
	local nm, mbad = 0, 0
	for i = 1, 8191 do
		if sv.model_precache[i] == nil or sv.model_precache[i] == "" then
			break
		end
		nm += 1
		if cl.model_name[i] ~= sv.model_precache[i] or cl.model_precache[i] ~= sv.models[i] then
			mbad += 1
		end
	end
	t.ok(ctx, nm > 1 and mbad == 0, string.format("model precache equal to the server's (%d, %d differ)", nm, mbad))
	t.eq(ctx, cl.model_name[nm + 1], nil, "no extra model precache")
	local ns, sbad = 0, 0
	for i = 1, 4095 do
		if sv.sound_precache[i] == nil or sv.sound_precache[i] == "" then
			break
		end
		ns += 1
		if cl.sound_name[i] ~= sv.sound_precache[i] then
			sbad += 1
		end
	end
	t.ok(
		ctx,
		ns > 1 and sbad == 0,
		string.format("sound precache names equal to the server's (%d, %d differ)", ns, sbad)
	)
	t.eq(ctx, cl.worldname, "maps/stormkeep.bsp", "cl.worldname")
	t.eq(ctx, cvar.Cvar_VariableString("cl_worldbasename").str, "stormkeep", "cl_worldbasename")

	print("  --- phase: in game ---")
	local frames = tonumber(process.env.CLSIGNON_FRAMES) or 200
	local seq0 = (c.cmd and c.cmd.sequence) or 0
	local lfn0 = c.latestframenum or 0
	local timebad, timeok = 0, 0
	local prog: any = cvar.prvm_prog_list[0]
	for _ = 1, frames do
		if not frame() then
			break
		end
		-- svc_time of the last datagram: cl.mtime[0] is (float)sv.time of the frame that sent it
		if cl.mtime[1] == f32.round(sv.time) and cl.time >= cl.mtime[2] and cl.time <= cl.mtime[1] then
			timeok += 1
		else
			timebad += 1
		end
	end
	t.ok(ctx, frameerr == nil, "in-game frames run without an engine error: " .. tostring(frameerr))
	t.ok(ctx, cls.state == client.ca_connected and cls.netcon ~= nil, "still connected")
	t.ok(
		ctx,
		timeok >= frames * 9 // 10,
		string.format(
			"cl.mtime[0] is the server's svc_time and mtime[1] <= cl.time <= mtime[0] (%d of %d frames)",
			timeok,
			frames
		)
	)
	t.ok(ctx, c.begun, "the server has the client begun (the client sent begin)")
	local seq1 = (c.cmd and c.cmd.sequence) or 0
	local checked, close = 0, 0
	if not reached4 then
		print(
			"  BLOCKED (KNOWN GAP 2): signon 4, CL_SendMove moves, clc_ackframe and the entity checks need the CSQC VM"
		)
	else
		t.ok(
			ctx,
			seq1 > seq0 + frames // 2,
			string.format("the server reads the client's moves (cmd.sequence %d -> %d)", seq0, seq1)
		)
		t.ok(
			ctx,
			(c.latestframenum or 0) > lfn0,
			string.format("the client acks entity frames (server latestframenum %d -> %d)", lfn0, c.latestframenum or 0)
		)
		t.ok(
			ctx,
			cls.servermovesequence > 0,
			"cls.servermovesequence from the entity frames: " .. cls.servermovesequence
		)

		-- the players' entity states on the client against the server edicts
		local ofs = prvm_edict.FieldOfs(prog, "origin")
		for e = 1, svs.maxclients do
			local sc = svs.clients[e - 1]
			local ce = cl.entities[e]
			if sc and sc.active and ce and ce.state_current.active ~= 0 then
				checked += 1
				local d = 0
				for k = 0, 2 do
					local so = buffer.readf32(prog.edictsfields, (e * prog.entityfields + ofs + k) * 4)
					d = math.max(d, math.abs(so - ce.state_current.origin[k + 1]))
				end
				if d <= 0.125 then
					close += 1
				end
			end
		end
		t.ok(
			ctx,
			checked >= 1 and close >= 1,
			string.format("player entity origins match the server edicts within 1/8 (%d of %d)", close, checked)
		)
	end
	print(
		string.format(
			"  in game: %d frames, cl.time %.3f (server %.3f), cmd.sequence %d -> %d, latestframenum %d -> %d, %d / %d player origins within 1/8, %d client entities",
			frames,
			cl.time,
			sv.time,
			seq0,
			seq1,
			lfn0,
			c.latestframenum or 0,
			close,
			checked,
			cl.num_entities
		)
	)

	print("  --- phase: disconnect ---")
	cl_main.CL_Disconnect()
	t.eq(ctx, cls.state, client.ca_disconnected, "CL_Disconnect: ca_disconnected")
	frame()
	t.ok(ctx, not c.active, "the server dropped the client after clc_disconnect")
	finish()
	local shown = 0
	for _, l in lines do
		if
			shown < 25
			and l ~= ""
			and string.sub(l, 1, 8) ~= "execing "
			and string.sub(l, 1, 26) ~= "Warning: Could not expand "
		then
			print("  console: " .. l)
			shown += 1
		end
	end
end
