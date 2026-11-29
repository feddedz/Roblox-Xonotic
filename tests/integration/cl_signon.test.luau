--!strict
-- The ported client signs on to the ported server in one process, over the loopback socket, as a DarkPlaces
-- listen server does: the stormkeep bot match (4 bots, compiled QuakeC) runs in host.Host_Main_Frame; then the host
-- becomes non-dedicated (cls.state = ca_disconnected, cl_main.CL_Init: the client part of Host_Init) and the
-- console command `connect local:1` goes through CL_EstablishConnection, NetConn_ClientFrame (getchallenge +
-- CCREQ_CONNECT, the challenge / accept replies, NetConn_ConnectionEstablished), the reliable serverinfo parsed by
-- CL_ParseServerMessage, CL_SignonReply's signon commands (player info, cl_begindownloads -> prespawn, spawn,
-- begin) up to cls.signon == SIGNONS, then CLSIGNON_FRAMES (default 300) in-game frames of parsing (svc_time,
-- clientdata, entity frames through engine/protocol.luau's readers, svc_csqcentities through the client QuakeC:
-- engine/csprogs.luau CSQC_ReadEntities) and CL_SendMove.
-- With the compiled client QuakeC (game/generated/csprogs) CL_VM_Init loads csprogs.dat and runs CSQC_Init, the
-- reply to "spawn" parses through the CSQC temp entities to svc_signonnum 3 and signon 4 is a requirement; without
-- it (or with CLSIGNON_STRICT=0) the test only requires signon 3 and does not stand in for anything.
-- Printed: the client builtins hit as stubs (number, name, count; engine/clvm_cmds.luau is another port), the
-- csqc entity counts and the time per frame. Every `NOT YET PORTED` line printed during the run is the map of
-- what the client still needs.
-- Needs work/vfs-high and game/generated/progs; skips without them.
local t = require("../_lib/t")
local lfs = require("@lune/fs")
local process = require("@lune/process")
local cl_collision = require("../../engine/cl_collision")
local cl_main = require("../../engine/cl_main")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local common = require("../../engine/common")
local console = require("../../engine/console")
local csprogs = require("../../engine/csprogs")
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

	-- the client QuakeC (compiled csprogs.dat) and the record of the client builtins hit as stubs
	local havecsqc = lfs.isFile("game/generated/csprogs/init.luau")
	local strict = havecsqc and process.env.CLSIGNON_STRICT ~= "0"
	local stubcount: { [number]: number } = {}
	local stubname: { [number]: string } = {}
	local qcwarnings = 0
	-- TEST SETUP ONLY: builtin number -> minimal faithful stub return (see the install below); empty when nothing
	-- blocks the run
	local testused: { [number]: number } = {}
	local function count(n: number)
		testused[n] = (testused[n] or 0) + 1
	end
	-- PRVM_G_FLOAT(OFS_RETURN) = read(&cl_message)
	local function readf(n: number, read: (any) -> number): (any) -> ()
		return function(p: any)
			count(n)
			buffer.writef32(p.globals, 4, read(netconn.cl_message))
		end
	end
	local testbuiltins: { [number]: (any) -> () } = {
		-- #14 VM_CL_spawn (clvm_cmds.c L267-272): ed = PRVM_ED_Alloc(prog); VM_RETURN_EDICT(ed)
		[14] = function(p: any)
			count(14)
			buffer.writei32(p.globals, 4, prvm_edict.PRVM_ED_Alloc(p))
		end,
		-- #19 VM_precache_sound (prvm_cmds.c L1287-1305) without sound (snd_initialized 0): returns its parameter
		[19] = function(p: any)
			count(19)
			buffer.writei32(p.globals, 4, buffer.readi32(p.globals, 16))
		end,
		-- #400 VM_CL_copyentity (clvm_cmds.c L1848-1879): the world / free checks (their VM_Warning), the field
		-- copy, CL_LinkEdict(out) unless absmin == absmax
		[400] = function(p: any)
			count(400)
			local G = p.globals
			local inn, out = buffer.readi32(G, 16), buffer.readi32(G, 28)
			if inn == 0 or p.ed_free[inn] or out == 0 or p.ed_free[out] then
				p.warning("copyentity: bad entity\n")
				return
			end
			local n = p.entityfields * 4
			buffer.copy(p.edictsfields, out * n, p.edictsfields, inn * n, n)
			local amin, amax = prvm_edict.FieldOfs(p, "absmin"), prvm_edict.FieldOfs(p, "absmax")
			local f = p.edictsfields
			local base = out * p.entityfields
			for k = 0, 2 do
				if buffer.readf32(f, (base + amin + k) * 4) ~= buffer.readf32(f, (base + amax + k) * 4) then
					cl_collision.CL_LinkEdict(out)
					return
				end
			end
		end,
		-- #360-#367 VM_CL_ReadByte .. VM_CL_ReadFloat (clvm_cmds.c L1642-1695): the MSG_Read* of cl_message
		[360] = readf(360, function(m: any): number
			return common.MSG_ReadByte(m)
		end),
		[361] = readf(361, function(m: any): number
			return common.MSG_ReadChar(m)
		end),
		[362] = readf(362, function(m: any): number
			return common.MSG_ReadShort(m)
		end),
		[363] = readf(363, function(m: any): number
			return common.MSG_ReadLong(m)
		end),
		[364] = readf(364, function(m: any): number
			return common.MSG_ReadCoord(m, client.cls.protocol)
		end),
		[365] = readf(365, function(m: any): number
			return common.MSG_ReadAngle(m, client.cls.protocol)
		end),
		[366] = function(p: any)
			count(366)
			buffer.writei32(
				p.globals,
				4,
				prvm_edict.PRVM_SetTempString(p, common.MSG_ReadString(netconn.cl_message, 16384))
			)
		end,
		[367] = readf(367, function(m: any): number
			return common.MSG_ReadFloat(m)
		end),
		-- #317 VM_precache_pic (prvm_cmds.c) without the renderer: returns its parameter
		[317] = function(p: any)
			count(317)
			buffer.writei32(p.globals, 4, buffer.readi32(p.globals, 16))
		end,
	}
	if havecsqc then
		-- the client builtins must load: without them CL_VM_Init falls back to stubs (VM_CL_spawn returning world
		-- makes the QC strunzone a constant string: "PRVM_FreeString: attempt to free a constant string")
		local okcmds, ecmds = pcall(function(): any
			return (require :: any)("../../engine/clvm_cmds")
		end)
		t.ok(ctx, okcmds, "engine/clvm_cmds.luau loads: " .. tostring(ecmds))
		local generatedcl = (require :: any)("../../game/generated/csprogs")
		csprogs.vm_setup_opts = {
			install = function(prog: any)
				prog.warning = function(_m: string)
					qcwarnings += 1
				end
				generatedcl.install(prog, { qcrt = qcrt, f32 = f32 })
				-- TEST SETUP ONLY (not engine code): minimal stub returns for client builtins that are missing in
				-- engine/clvm_cmds.luau and block the run; each is listed in the output
				for n, f in testbuiltins do
					if prog.builtinstubs[n] then
						prog.builtins[n] = f
						testused[n] = 0
					end
				end
			end,
			onStub = function(n: number, cname: string, _prog: any)
				stubcount[n] = (stubcount[n] or 0) + 1
				stubname[n] = cname
			end,
		}
	end
	csprogs.reset_state()

	local function finish()
		sv_main.vm_setup_opts = nil
		pcall(csprogs.CL_VM_ShutDown)
		csprogs.vm_setup_opts = nil
		csprogs.reset_state()
		cvar.prvm_prog_list[1] = nil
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
		local okf, e = xpcall(host.Host_Main_Frame, function(m: any): string
			return tostring(m) .. "\n" .. debug.traceback(nil, 2)
		end, ticrate)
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
	-- (in C the client cvars exist before the configs run; here CL_Init comes after them, so the one client
	-- setting of xonotic-client.cfg the moves depend on is applied again: L247 `cl_movement 1`)
	cmd.Cbuf_AddText("cl_movement 1\n")
	cmd.Cbuf_Execute()

	print("  --- phase: connect local:1 ---")
	cmd.Cbuf_AddText("connect local:1\n")
	local n = 0
	local signonat: { [number]: number } = {}
	while cls.signon < client.SIGNONS and n < 400 and frameerr == nil do
		frame()
		n += 1
		if signonat[cls.signon] == nil then
			signonat[cls.signon] = n
		end
	end
	t.ok(ctx, frameerr == nil, "signon frames run without an engine or QC error: " .. tostring(frameerr))
	t.eq(ctx, cls.state, client.ca_connected, "cls.state == ca_connected")
	if havecsqc then
		t.ok(ctx, cl.csqc_loaded, "CL_VM_Init loaded csprogs.dat and ran CSQC_Init (cl.csqc_loaded)")
		local cprog: any = cvar.prvm_prog_list[1]
		t.ok(
			ctx,
			cprog ~= nil and cprog.loaded and cprog.filecrc == sv.csqc_progcrc,
			"the client prog is the server's csprogs.dat (crc " .. tostring(sv.csqc_progcrc) .. ")"
		)
	end
	local reached4 = cls.signon == client.SIGNONS
	if strict then
		t.eq(ctx, cls.signon, client.SIGNONS, "cls.signon reached SIGNONS")
	else
		t.ok(ctx, cls.signon >= 3, "cls.signon reached 3 (4 needs the compiled client QuakeC): " .. cls.signon)
	end
	print(
		string.format(
			"  signon %d after %d frames (signon 1 at %s, 2 at %s, 3 at %s, 4 at %s); protocol %d, netcon %s; csqc %s",
			cls.signon,
			n,
			tostring(signonat[1]),
			tostring(signonat[2]),
			tostring(signonat[3]),
			tostring(signonat[4]),
			cls.protocol,
			if cls.netcon then cls.netcon.address else "nil",
			if cl.csqc_loaded then "loaded" else "not loaded"
		)
	)
	local function printstubs(when: string)
		local list: { number } = {}
		for k in stubcount do
			table.insert(list, k)
		end
		table.sort(list)
		print(string.format("  client builtins hit as stubs (%s): %d", when, #list))
		for _, k in list do
			print(string.format("    #%d %s x%d", k, stubname[k], stubcount[k]))
		end
		for k, c in testused do
			print(string.format("    TEST SETUP stub return: #%d used %d times", k, c))
		end
	end
	if cls.signon < 3 then
		printstubs("signon")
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
	local frames = tonumber(process.env.CLSIGNON_FRAMES) or 300
	local seq0 = (c.cmd and c.cmd.sequence) or 0
	local lfn0 = c.latestframenum or 0
	local timebad, timeok = 0, 0
	local prog: any = cvar.prvm_prog_list[0]
	local counts0 = table.clone(csprogs.counts)
	local tsum, tmax, nrun = 0, 0, 0
	for _ = 1, frames do
		local t0 = os.clock()
		local okf = frame()
		local dt = os.clock() - t0
		if not okf then
			break
		end
		nrun += 1
		tsum += dt
		if dt > tmax then
			tmax = dt
		end
		-- svc_time of the last datagram: cl.mtime[0] is (float)sv.time of the frame that sent it
		if cl.mtime[1] == f32.round(sv.time) and cl.time >= cl.mtime[2] and cl.time <= cl.mtime[1] then
			timeok += 1
		else
			timebad += 1
		end
	end
	t.ok(ctx, frameerr == nil, "in-game frames run without an engine or QC error: " .. tostring(frameerr))
	t.eq(ctx, nrun, frames, "every in-game frame ran")
	local cu = csprogs.counts.updated - counts0.updated
	local cs = csprogs.counts.spawned - counts0.spawned
	local cr = csprogs.counts.removed - counts0.removed
	print(
		string.format(
			"  csqc entities: %d CSQC_Ent_Update calls (%d new), %d CSQC_Ent_Remove in game; since connect %d / %d / %d",
			cu,
			cs,
			cr,
			csprogs.counts.updated,
			csprogs.counts.spawned,
			csprogs.counts.removed
		)
	)
	print(
		string.format(
			"  timing: %d frames, %.2f ms per frame (server + client), max %.2f ms",
			nrun,
			if nrun > 0 then tsum / nrun * 1000 else 0,
			tmax * 1000
		)
	)
	if havecsqc then
		t.ok(ctx, csprogs.counts.updated > 0, "svc_csqcentities ran CSQC_Ent_Update")
	end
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
		print("  signon 4 not reached: no moves, acks or entity checks (needs the compiled client QuakeC)")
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

		-- the players on the client against the server edicts: an svc_entities entity state, or (Xonotic's
		-- CSQCModel players) the csqc edict cl.csqc_server2csqcentitynumber[e] whose origin the QC read
		local ofs = prvm_edict.FieldOfs(prog, "origin")
		local cprog: any = cvar.prvm_prog_list[1]
		local cofs = if cprog then prvm_edict.FieldOfs(cprog, "origin") else -1
		local ownd: number? = nil
		for e = 1, svs.maxclients do
			local sc = svs.clients[e - 1]
			local ce = cl.entities[e]
			local ced = cl.csqc_server2csqcentitynumber[e] or 0
			local corigin: { number }? = nil
			if ce and ce.state_current.active ~= 0 then
				corigin = ce.state_current.origin
			elseif cprog and ced ~= 0 and not cprog.ed_free[ced] then
				local b = (ced * cprog.entityfields + cofs) * 4
				corigin = {
					buffer.readf32(cprog.edictsfields, b),
					buffer.readf32(cprog.edictsfields, b + 4),
					buffer.readf32(cprog.edictsfields, b + 8),
				}
			end
			if sc and sc.active and corigin then
				checked += 1
				local d = 0
				for k = 0, 2 do
					local so = buffer.readf32(prog.edictsfields, (e * prog.entityfields + ofs + k) * 4)
					d = math.max(d, math.abs(so - corigin[k + 1]))
				end
				if d <= 0.125 then
					close += 1
				end
				if sc == c then
					ownd = d
				end
			end
		end
		t.ok(
			ctx,
			checked >= 1 and close >= 1,
			string.format("player entity origins match the server edicts within 1/8 (%d of %d)", close, checked)
		)
		t.ok(
			ctx,
			ownd ~= nil and ownd <= 0.125,
			"the client's own player entity origin matches the server's: difference " .. tostring(ownd)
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

	printstubs("connect + in game")
	print(string.format("  client QC warnings: %d", qcwarnings))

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
