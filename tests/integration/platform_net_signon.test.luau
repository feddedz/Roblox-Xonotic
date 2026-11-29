--!strict
-- The signon of tests/integration/netconn_client.test.luau, but as an INET peer through platform/net: the server
-- (the stormkeep bot match, host.Host_Main_Frame, engine/netconn.luau) has platform/net installed as lhnet.backend
-- before `map`, so NetConn_OpenServerPorts binds 0.0.0.0:26000 (and [::]:26000) on it; the client is
-- tools/studio/nettest/SignonClient.luau (the scripted client the Studio harness runs) on a platform/net client
-- endpoint, and every datagram in both directions crosses platform/net/fake (an UnreliableRemoteEvent stand-in
-- with its 1000-byte payload limit). getchallenge -> connect -> serverinfo -> prespawn / spawn / begin -> 100
-- frames of clc_move + clc_ackframe. An INET peer gets the 1400-byte datagram limit and the rate limiting a
-- loopback client does not. NETSIGNON_LOSS=<percent> drops that share of the fires both ways.
-- Needs work/vfs-high and game/generated/progs; skips without them.
local t = require("../_lib/t")
local lfs = require("@lune/fs")
local process = require("@lune/process")
local console = require("../../engine/console")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local host_cmd = require("../../engine/host_cmd")
local cmd = require("../../engine/cmd")
local lhnet = require("../../engine/lhnet")
local netconn = require("../../engine/netconn")
local sv_main = require("../../engine/sv_main")
local server = require("../../engine/server")
local prvm_edict = require("../../engine/prvm_edict")
local qcrt = require("../../engine/_port/qcrt")
local f32 = require("../../engine/_port/f32")
local provider = require("../_lib/vfs_provider")
local net = require("../../platform/net")
local fake = require("../../platform/net/fake")
local SignonClient = require("../../tools/studio/nettest/SignonClient")

local INGAME_FRAMES = 100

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
			generated.install(prog, { qcrt = qcrt, f32 = f32 })
		end,
	}

	-- the transport: platform/net on the server's lhnet, the fake remote pair between the two ends
	local network = fake.new()
	local savedbackend = lhnet.backend
	local srv = net.install(lhnet, network.server)
	local function finish()
		sv_main.vm_setup_opts = nil
		netconn.cls_netcon = nil
		netconn.NetConn_CloseClientPorts()
		netconn.NetConn_CloseServerPorts()
		net.uninstall(lhnet)
		lhnet.backend = savedbackend
		fs.SetProvider(nil)
		console.sink = function(l: string)
			print(l)
		end
	end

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
	local svsockets, nsv = netconn.sockets()
	local inet4 = nil
	for i = 1, nsv do
		local s = svsockets[i]
		if s and s.address.addresstype == lhnet.LHNETADDRESSTYPE_INET4 then
			inet4 = s
		end
	end
	t.ok(ctx, inet4 ~= nil and inet4.address.port == 26000, "NetConn_OpenServerPorts bound INET4 port 26000")
	t.eq(ctx, #srv.sockets(), 2, "on the platform/net backend (INET4 + INET6 sockets)")
	local listening = false
	for _, l in lines do
		if l == "Server listening on address 0.0.0.0:26000\n" or l == "Server listening on address 0.0.0.0:26000" then
			listening = true
		end
	end
	t.ok(ctx, listening, '"Server listening on address 0.0.0.0:26000" printed')

	local loss = tonumber(process.env.NETSIGNON_LOSS) or 0
	local lost = 0
	if loss > 0 then
		local seed = 1
		network.filter = function(_m: any): boolean
			seed = (seed * 1103515245 + 12345) % 2147483648
			if (seed // 65536) % 100 < loss then
				lost += 1
				return false
			end
			return true
		end
	end

	local ticrate = host.cv.sys_ticrate.value
	local frameerr: any = nil
	local function frame(): boolean
		local okf, e = pcall(host.Host_Main_Frame, ticrate)
		if not okf then
			frameerr = e
		end
		network.now = prvm_edict.realtime
		return okf
	end
	for _ = 1, 30 do
		if not frame() then
			break
		end
	end
	t.ok(ctx, frameerr == nil, "30 bot frames before the client connects: " .. tostring(frameerr))

	-- the client end
	local cenv, player = network.newClient("netclient")
	local cli = net.create(cenv)
	local caddr = lhnet.LHNETADDRESS_New()
	lhnet.LHNETADDRESS_FromString(caddr, "0.0.0.0:0", 0)
	local csock = cli.open(caddr)
	local svaddr = lhnet.LHNETADDRESS_New()
	lhnet.LHNETADDRESS_FromString(svaddr, "10.0.0.1:26000", 26000)
	local from = lhnet.LHNETADDRESS_New()
	local wrongsender = 0
	local s2cSizes: { [number]: number } = {}
	local c: any = nil -- the client_t on the server
	local client = SignonClient.new({
		io = {
			write = function(b: buffer, n: number): number
				return cli.write(csock, b, n, svaddr)
			end,
			read = function(b: buffer, maxlen: number): number
				while true do
					local n = cli.read(csock, b, maxlen, from)
					if n <= 0 then
						return n
					end
					if from.port == 26000 and from.addr == net.SERVER_ADDR4 then
						s2cSizes[n] = (s2cSizes[n] or 0) + 1
						return n
					end
					wrongsender += 1
				end
			end,
		},
		clock = function(): number
			return prvm_edict.realtime
		end,
		name = "netclient",
		-- (the frame number a client parses out of svc_entities: read here from the server's entity database)
		ackframe = function(): number
			local db = c and c.entitydatabase5
			return if db and db.latestframenum then db.latestframenum else 0
		end,
	})
	local st = client.stats

	local function findclient()
		if c then
			return
		end
		for i = 0, svs.maxclients - 1 do
			local cc = svs.clients[i]
			if cc and cc.active and cc.netconnection and cc.netconnection.address == "10.64.0.1:40000" then
				c = cc
			end
		end
	end
	local function step(): boolean
		client.step()
		network.pump()
		local okf = frame()
		network.pump()
		findclient()
		return okf
	end

	print("  --- phase: getchallenge / connect / signon over platform/net ---")
	local n = 0
	local at: { [string]: number } = {}
	while st.state ~= "ingame" and n < 600 do
		if not step() then
			break
		end
		n += 1
		at[st.state] = at[st.state] or n
	end
	t.ok(ctx, frameerr == nil, "signon frames run without an error: " .. tostring(frameerr))
	t.ok(ctx, st.challengeOk, "challenge received")
	t.ok(ctx, st.accepted, "connect accepted (" .. st.lastError .. ")")
	t.eq(ctx, srv.peerAddress(player), "10.64.0.1:40000", "the server knows the player as 10.64.0.1:40000")
	t.ok(ctx, c ~= nil, "SV_ConnectClient gave 10.64.0.1:40000 a slot")
	t.ok(
		ctx,
		st.serverinfoBytes > 0,
		"serverinfo (svc_serverinfo 3504) reassembled: " .. st.serverinfoBytes .. " bytes"
	)
	t.ok(ctx, c and c.prespawned and c.spawned and c.begun, "prespawn / spawn / begin took effect on the server")
	t.eq(ctx, st.state, "ingame", "the client is in game")
	print(
		string.format(
			"  signon: %d frames (accepted at %s, prespawn at %s, spawn at %s, begin at %s, in game at %s); serverinfo %d bytes",
			n,
			tostring(at.serverinfo),
			tostring(at.prespawn),
			tostring(at.spawn),
			tostring(at.begin),
			tostring(at.ingame),
			st.serverinfoBytes
		)
	)
	if not c then
		finish()
		return
	end

	print("  --- phase: in game ---")
	local before = st.ingameDatagrams
	local movesbefore = st.moves
	for _ = 1, INGAME_FRAMES do
		if not step() then
			break
		end
	end
	local got = st.ingameDatagrams - before
	t.ok(ctx, frameerr == nil, "in-game frames run without an error: " .. tostring(frameerr))
	t.ok(
		ctx,
		got >= INGAME_FRAMES * 9 // 10 or loss > 0,
		string.format("an unreliable datagram nearly every in-game frame (%d of %d)", got, INGAME_FRAMES)
	)
	t.eq(ctx, st.moves - movesbefore, INGAME_FRAMES, "a clc_move every in-game frame")
	t.ok(ctx, c.active and c.begun, "the client is still connected")
	t.ok(ctx, c.latestframenum > 0, "clc_ackframe acknowledged entity frames")
	t.ok(ctx, (c.cmd.sequence or 0) >= st.moves - 2, "the server read the client's clc_move (cmd.sequence)")
	t.ok(ctx, st.maxpacket <= 1408, "INET peer: no packet over 1400 + NET_HEADERSIZE (" .. st.maxpacket .. ")")
	t.eq(ctx, wrongsender, 0, "every datagram the client got came from 10.0.0.1:26000")
	t.eq(ctx, network.oversize, 0, "no fire over the 1000-byte remote payload limit")
	if loss == 0 then
		t.eq(ctx, st.droppedDatagrams, 0, "no datagram lost")
		t.eq(ctx, srv.stats.malformed + srv.stats.budgetDrops + srv.stats.queueDrops, 0, "server end: no drops")
	end

	local svconn = c.netconnection
	local sizes = {}
	for size, k in s2cSizes do
		table.insert(sizes, { size, k })
	end
	table.sort(sizes, function(a, b)
		return a[1] > b[1]
	end)
	local top = {}
	for i = 1, math.min(6, #sizes) do
		table.insert(top, string.format("%dx%d", sizes[i][1], sizes[i][2]))
	end
	print(
		string.format(
			"  client: %d packets in (largest %d bytes, %d bytes total), %d datagrams (%d in game, %d dropped), %d reliable messages (sizes %s), sent %d packets (%d reliable fragments, %d resent, %d acks)",
			st.packets,
			st.maxpacket,
			st.bytesIn,
			st.datagrams,
			st.ingameDatagrams,
			st.droppedDatagrams,
			st.reliables,
			table.concat(
				(function()
					local o = {}
					for _, v in st.reliableSizes do
						table.insert(o, tostring(v))
					end
					return o
				end)(),
				" "
			),
			st.packetsOut,
			st.fragmentsSent,
			st.resends,
			st.acksSent
		)
	)
	print("  largest server packets (size x count): " .. table.concat(top, " "))
	print(
		string.format(
			"  server connection: sent %d / resent %d / received %d packets, %d datagrams dropped; rate %d; cmd.sequence %d, latestframenum %d, ping %.1f ms",
			svconn.packetsSent,
			svconn.packetsReSent,
			svconn.packetsReceived,
			svconn.droppedDatagrams,
			c.rate,
			c.cmd.sequence or 0,
			c.latestframenum,
			c.ping * 1000
		)
	)
	local ss, cs = srv.stats, cli.stats
	print(
		string.format(
			"  platform/net server end: %d fires in / %d out (%d / %d bytes), %d datagrams in / %d out; malformed %d, budget %d, queue %d, expired %d; client end: %d fires in, %d out, expired %d; fake remote: %d fires, %d lost (NETSIGNON_LOSS %d%%)",
			ss.firesIn,
			ss.firesOut,
			ss.bytesIn,
			ss.bytesOut,
			ss.datagramsIn,
			ss.datagramsOut,
			ss.malformed,
			ss.budgetDrops,
			ss.queueDrops,
			ss.expired,
			cs.firesIn,
			cs.firesOut,
			cs.expired,
			network.fires,
			lost,
			loss
		)
	)

	-- leave no network client behind
	c.netconnection = nil
	c.active = false
	netconn.NetConn_Close(svconn)
	finish()
	local shown = 0
	for _, l in lines do
		if string.find(l, "10.64.0.1", 1, true) and shown < 8 then
			print("  console: " .. (string.gsub(l, "\n$", "")))
			shown += 1
		end
	end
end
