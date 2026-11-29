--!strict
-- platform/net (the RemoteEvent datagram backend of engine/lhnet.luau) over platform/net/fake (an in-process
-- UnreliableRemoteEvent pair): datagram round trips both ways, chunking, loss, reordering, addressing, client
-- input validation, the per-player budget and the receive queue bound.
local t = require("../_lib/t")
local lhnet = require("../../engine/lhnet")
local net = require("../../platform/net")
local fake = require("../../platform/net/fake")

local CD = net.CHUNK_DATA

local function addr(s: string): any
	local a = lhnet.LHNETADDRESS_New()
	assert(lhnet.LHNETADDRESS_FromString(a, s, 0) == 1, s)
	return a
end

local function str(a: any): string
	local _, s = lhnet.LHNETADDRESS_ToString(a, 128, true)
	return s
end

local function pattern(n: number, seed: number): buffer
	local b = buffer.create(n)
	for i = 0, n - 1 do
		buffer.writeu8(b, i, (i * 7 + seed * 13 + (i // 251)) % 256)
	end
	return b
end

local function same(a: buffer, alen: number, b: buffer, blen: number): boolean
	if alen ~= blen then
		return false
	end
	return buffer.readstring(a, 0, alen) == buffer.readstring(b, 0, blen)
end

type World = { network: any, srv: any, ssock: any, svaddr: any, clients: { any } }

local function world(nclients: number): World
	local network = fake.new()
	local srv = net.create(network.server)
	local ssock = assert(srv.open(addr("0.0.0.0:26000")))
	local clients = {}
	for i = 1, nclients do
		local env, player = network.newClient("P" .. i)
		local cli = net.create(env)
		local a = addr("0.0.0.0:0")
		local sock = assert(cli.open(a))
		table.insert(clients, { ep = cli, sock = sock, player = player, port = a.port })
	end
	return { network = network, srv = srv, ssock = ssock, svaddr = addr("10.0.0.1:26000"), clients = clients }
end

local RB = buffer.create(net.MAX_DATAGRAM + 16)

-- every datagram waiting on a socket: { { len, data string, from } }
local function drain(ep: any, sock: any, maxlen: number?): { { len: number, data: string, from: string } }
	local out = {}
	while true do
		local a = lhnet.LHNETADDRESS_New()
		local n = ep.read(sock, RB, maxlen or buffer.len(RB), a)
		if n <= 0 then
			break
		end
		table.insert(out, { len = n, data = buffer.readstring(RB, 0, n), from = str(a) })
	end
	return out
end

return function(ctx: t.Ctx)
	-- round trips, 1 byte to the maximum, around the chunk boundaries
	do
		local w = world(1)
		local c = w.clients[1]
		t.eq(ctx, c.port, net.PEER_PORT, "a client's first ephemeral socket binds PEER_PORT")
		local sizes = { 1, 2, 100, CD - 1, CD, CD + 1, 2 * CD - 1, 2 * CD, 2 * CD + 1, 1032, 1408, 4096, 32768 }
		table.insert(sizes, net.MAX_DATAGRAM)
		local allok, firesok = true, true
		local peeraddr = ""
		for k, n in sizes do
			local data = pattern(n, k)
			local before = w.network.fires
			t.eq(ctx, c.ep.write(c.sock, data, n, w.svaddr), n, "client write " .. n)
			if w.network.fires - before ~= math.max(1, (n + CD - 1) // CD) then
				firesok = false
			end
			w.network.pump()
			local got = drain(w.srv, w.ssock)
			if #got ~= 1 or not same(buffer.fromstring(got[1].data), got[1].len, data, n) then
				allok = false
				print("  c->s mismatch at size " .. n)
			else
				peeraddr = got[1].from
			end
			-- the reply to the address the datagram came from
			local reply = pattern(n, k + 100)
			t.eq(ctx, w.srv.write(w.ssock, reply, n, addr(peeraddr)), n, "server write " .. n)
			w.network.pump()
			local back = drain(c.ep, c.sock)
			if
				#back ~= 1
				or not same(buffer.fromstring(back[1].data), back[1].len, reply, n)
				or back[1].from ~= "10.0.0.1:26000"
			then
				allok = false
				print("  s->c mismatch at size " .. n)
			end
		end
		t.ok(ctx, allok, "every size round-trips both ways, byte for byte")
		t.ok(ctx, firesok, "a datagram of n bytes takes ceil(n / CHUNK_DATA) fires")
		t.eq(ctx, peeraddr, "10.64.0.1:" .. net.PEER_PORT, "the server sees the first player as 10.64.0.1:40000")
		t.eq(ctx, w.network.oversize, 0, "no fire exceeds the 1000-byte payload limit")
		t.eq(ctx, c.ep.write(c.sock, pattern(10, 1), net.MAX_DATAGRAM + 1, w.svaddr), -1, "MAX_DATAGRAM + 1: -1")
		t.eq(
			ctx,
			c.ep.write(c.sock, buffer.create(net.MAX_DATAGRAM + 1), net.MAX_DATAGRAM + 1, w.svaddr),
			-1,
			"a datagram over MAX_DATAGRAM is refused (EMSGSIZE)"
		)
		-- truncation as recvfrom: maxlength bytes, the rest discarded
		c.ep.write(c.sock, pattern(50, 9), 50, w.svaddr)
		w.network.pump()
		local got = drain(w.srv, w.ssock, 20)
		t.ok(ctx, #got == 1 and got[1].len == 20, "read with maxlength 20 of a 50-byte datagram returns 20")
		t.eq(ctx, #drain(w.srv, w.ssock), 0, "and the rest of it is gone")
		-- a write to an address that is not the server goes nowhere
		local f = w.network.fires
		t.eq(ctx, c.ep.write(c.sock, pattern(5, 1), 5, addr("10.0.0.2:26000")), 5, "write to another host: sent")
		t.eq(ctx, w.network.fires, f, "but nothing is fired")
		-- a datagram to a port no server socket bound is dropped
		c.ep.write(c.sock, pattern(5, 1), 5, addr("10.0.0.1:26001"))
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), 0, "port 26001: not delivered to the socket on 26000")
		t.eq(ctx, w.srv.stats.noSocket, 1, "counted as noSocket")
		-- the broadcast address reaches the server
		c.ep.write(c.sock, pattern(5, 1), 5, addr("255.255.255.255:26000"))
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), 1, "255.255.255.255:26000 reaches the server")
	end

	-- loss of one chunk drops exactly that datagram; incomplete datagrams expire
	do
		local w = world(1)
		local c = w.clients[1]
		local d = { pattern(2000, 1), pattern(2000, 2), pattern(2000, 3) }
		for _, b in d do
			c.ep.write(c.sock, b, 2000, w.svaddr)
		end
		t.eq(ctx, #w.network.inflight, 9, "3 datagrams of 2000 bytes: 9 fires")
		table.remove(w.network.inflight, 5) -- chunk 1 of datagram 2
		w.network.pump()
		local got = drain(w.srv, w.ssock)
		t.eq(ctx, #got, 2, "two datagrams arrive")
		t.ok(
			ctx,
			#got == 2 and got[1].data == buffer.tostring(d[1]) and got[2].data == buffer.tostring(d[3]),
			"datagrams 1 and 3, intact"
		)
		t.eq(ctx, w.srv.stats.expired, 0, "the incomplete one waits")
		w.network.now += net.REASSEMBLY_TIMEOUT + 0.5
		t.eq(ctx, #drain(w.srv, w.ssock), 0, "nothing more")
		t.eq(ctx, w.srv.stats.expired, 1, "the incomplete datagram expired")
		-- the late chunk alone does not make a datagram
		local late = buffer.create(net.HEADER + CD)
		buffer.writeu8(late, 0, net.MAGIC_C2S)
		buffer.writeu16(late, 1, 1)
		buffer.writeu8(late, 3, 0)
		buffer.writeu8(late, 4, 3)
		buffer.writeu16(late, 5, 26000)
		w.network.fireRaw(c.player, late)
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), 0, "a late chunk of an expired datagram delivers nothing")
	end

	-- reordered and interleaved chunks still reassemble; duplicates are ignored
	do
		local w = world(1)
		local c = w.clients[1]
		local a, b = pattern(3000, 4), pattern(2500, 5)
		c.ep.write(c.sock, a, 3000, w.svaddr)
		c.ep.write(c.sock, b, 2500, w.svaddr)
		local inf = w.network.inflight
		-- a = fires 1..4, b = fires 5..7: deliver b2 a4 a1 b1 a3 b3 a2 (+ a duplicate of a1)
		w.network.inflight = { inf[6], inf[4], inf[1], inf[5], inf[3], inf[7], inf[1], inf[2] }
		w.network.pump()
		local got = drain(w.srv, w.ssock)
		t.eq(ctx, #got, 2, "both datagrams reassembled from shuffled chunks")
		t.ok(
			ctx,
			#got == 2 and got[1].data == buffer.tostring(b) and got[2].data == buffer.tostring(a),
			"in completion order (b, then a), byte for byte"
		)
		t.eq(ctx, w.srv.stats.duplicates, 1, "the duplicate chunk was ignored")
	end

	-- two clients: different addresses, no cross talk
	do
		local w = world(2)
		local c1, c2 = w.clients[1], w.clients[2]
		c1.ep.write(c1.sock, buffer.fromstring("one"), 3, w.svaddr)
		c2.ep.write(c2.sock, buffer.fromstring("two"), 3, w.svaddr)
		w.network.pump()
		local got = drain(w.srv, w.ssock)
		t.eq(ctx, #got, 2, "two datagrams")
		local from: { [string]: string } = {}
		for _, g in got do
			from[g.data] = g.from
		end
		t.eq(ctx, from.one, "10.64.0.1:40000", "player 1 is 10.64.0.1")
		t.eq(ctx, from.two, "10.64.0.2:40000", "player 2 is 10.64.0.2")
		t.eq(ctx, w.srv.peerAddress(c2.player), "10.64.0.2:40000", "peerAddress(player 2)")
		w.srv.write(w.ssock, buffer.fromstring("for one"), 7, addr(from.one))
		w.network.pump()
		local g1, g2 = drain(c1.ep, c1.sock), drain(c2.ep, c2.sock)
		t.ok(ctx, #g1 == 1 and g1[1].data == "for one", "player 1 gets its datagram")
		t.eq(ctx, #g2, 0, "player 2 does not see it")
		-- a player who left: its fires are ignored, its address unroutable, a rejoin is a new address
		w.network.removeClient(c1.player)
		c1.ep.write(c1.sock, buffer.fromstring("ghost"), 5, w.svaddr)
		w.network.fireRaw(c1.player, buffer.fromstring("ghost"))
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), 0, "fires from a removed player are ignored")
		local f = w.network.fires
		w.srv.write(w.ssock, buffer.fromstring("x"), 1, addr(from.one))
		t.eq(ctx, w.network.fires, f, "the removed player's address is unroutable")
		local env3, _p3 = w.network.newClient("P1 again")
		local c3 = net.create(env3)
		local s3 = c3.open(addr("0.0.0.0:0"))
		c3.write(s3, buffer.fromstring("back"), 4, w.svaddr)
		w.network.pump()
		local g = drain(w.srv, w.ssock)
		t.ok(ctx, #g == 1 and g[1].from == "10.64.0.3:40000", "a new player gets the next address (10.64.0.3)")
	end

	-- malformed input from a client is ignored
	do
		local w = world(1)
		local c = w.clients[1]
		local function chunk(magic: number, id: number, index: number, count: number, port: number, n: number): buffer
			local b = buffer.create(net.HEADER + n)
			buffer.writeu8(b, 0, magic)
			buffer.writeu16(b, 1, id)
			buffer.writeu8(b, 3, index)
			buffer.writeu8(b, 4, count)
			buffer.writeu16(b, 5, port)
			return b
		end
		local M = net.MAGIC_C2S
		local bad: { any } = {
			"a string",
			12345,
			true,
			{ 1, 2, 3 },
			buffer.create(0),
			buffer.create(net.HEADER), -- header only, no data
			chunk(M, 1, 0, 1, 26000, net.MAX_FIRE - net.HEADER + 1), -- one byte over MAX_FIRE
			chunk(net.MAGIC_S2C, 2, 0, 1, 26000, 10), -- the server's magic
			chunk(0, 3, 0, 1, 26000, 10), -- no magic
			chunk(M, 4, 0, 0, 26000, 10), -- count 0
			chunk(M, 5, 2, 2, 26000, 10), -- index >= count
			chunk(M, 6, 0, 2, 26000, CD - 1), -- a non-last chunk that is not full
			chunk(M, 7, 0, net.MAX_CHUNKS + 1, 26000, CD), -- too many chunks
			chunk(M, 8, net.MAX_CHUNKS - 1, net.MAX_CHUNKS, 26000, CD), -- total over MAX_DATAGRAM
		}
		for _, v in bad do
			w.network.fireRaw(c.player, v)
		end
		w.network.fireRaw(c.player, buffer.create(2000)) -- over the remote's own limit: never arrives
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), 0, "nothing malformed is delivered")
		t.eq(ctx, w.srv.stats.malformed, #bad, "every malformed fire counted (the oversize one never arrived)")
		-- the valid case next to them still works
		w.network.fireRaw(c.player, chunk(M, 9, 0, 1, 26000, 10))
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), 1, "a valid hand-made single-chunk datagram is delivered")
		-- a forged chunk that reuses an in-progress id with another count replaces it, never merges
		w.network.fireRaw(c.player, chunk(M, 10, 0, 3, 26000, CD))
		w.network.fireRaw(c.player, chunk(M, 10, 1, 2, 26000, 5))
		w.network.fireRaw(c.player, chunk(M, 10, 1, 3, 26000, CD))
		w.network.fireRaw(c.player, chunk(M, 10, 2, 3, 26000, 5))
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), 0, "mixed-count chunks of one id never merge into a datagram")
		-- partial-datagram flood: at most MAX_PARTIALS kept per player
		for id = 100, 140 do
			w.network.fireRaw(c.player, chunk(M, id, 0, 2, 26000, CD))
		end
		w.network.pump()
		t.ok(ctx, w.srv.stats.evicted >= 41 - net.MAX_PARTIALS, "old partial datagrams evicted under a flood")
	end

	-- the per-player budget
	do
		local w = world(2)
		local c, other = w.clients[1], w.clients[2]
		local delivered = 0
		for _ = 1, 8 do
			for _ = 1, 50 do
				c.ep.write(c.sock, buffer.fromstring("m"), 1, w.svaddr)
			end
			w.network.pump()
			delivered += #drain(w.srv, w.ssock)
		end
		t.eq(ctx, delivered, net.BUDGET_CHUNKS, "400 fires in one instant: BUDGET_CHUNKS delivered")
		t.eq(ctx, w.srv.stats.budgetDrops, 400 - net.BUDGET_CHUNKS, "the rest dropped by the budget")
		other.ep.write(other.sock, buffer.fromstring("o"), 1, w.svaddr)
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), 1, "another player's budget is its own")
		w.network.now += 0.25
		for _ = 1, 100 do
			c.ep.write(c.sock, buffer.fromstring("m"), 1, w.svaddr)
		end
		w.network.pump()
		t.eq(ctx, #drain(w.srv, w.ssock), net.BUDGET_CHUNKS // 4, "0.25 s later: a quarter of the budget refilled")
		-- the byte budget: big datagrams
		w.network.now += 10
		local big = 0
		for _ = 1, 4 do
			c.ep.write(c.sock, pattern(60000, 1), 60000, w.svaddr)
			w.network.pump()
			big += #drain(w.srv, w.ssock)
		end
		t.eq(ctx, big, 2, "4 x 60000 bytes in one instant: the byte budget lets 2 through")
	end

	-- the receive queue bound (drop newest)
	do
		local w = world(1)
		local c = w.clients[1]
		for k = 1, 3 do
			for i = 1, 100 do
				c.ep.write(c.sock, buffer.fromstring(string.char(k, i)), 2, w.svaddr)
			end
			w.network.pump()
			w.network.now += 1
		end
		local got = drain(w.srv, w.ssock)
		t.eq(ctx, #got, net.QUEUE_MAX_PACKETS, "300 queued datagrams: QUEUE_MAX_PACKETS kept")
		t.eq(ctx, w.srv.stats.queueDrops, 300 - net.QUEUE_MAX_PACKETS, "the rest dropped")
		t.ok(
			ctx,
			got[1].data == "\1\1" and got[#got].data == string.char(3, 56),
			"the oldest kept, the newest dropped (as a full Linux UDP socket)"
		)
		for _ = 1, 4 do
			c.ep.write(c.sock, pattern(60000, 2), 60000, w.svaddr)
			w.network.pump()
			w.network.now += 1
		end
		t.eq(ctx, #drain(w.srv, w.ssock), net.QUEUE_MAX_BYTES // 60000, "QUEUE_MAX_BYTES bounds the queue in bytes")
	end

	-- sockets: bind rules
	do
		local network = fake.new()
		local srv = net.create(network.server)
		t.ok(ctx, srv.open(addr("0.0.0.0:26000")) ~= nil, "server binds 0.0.0.0:26000")
		local h, err = srv.open(addr("0.0.0.0:26000"))
		t.ok(ctx, h == nil and err == "Address already in use", "a second bind of 26000 fails: " .. tostring(err))
		t.ok(ctx, srv.open(addr("10.0.0.1:26001")) ~= nil, "server binds its own address 10.0.0.1:26001")
		h, err = srv.open(addr("192.168.1.5:26002"))
		t.ok(ctx, h == nil and err == "Cannot assign requested address", "another address: " .. tostring(err))
		local a6 = lhnet.LHNETADDRESS_New()
		lhnet.LHNETADDRESS_FromPort(a6, lhnet.LHNETADDRESSTYPE_INET6, 26000)
		local s6 = srv.open(a6)
		t.ok(ctx, s6 ~= nil, "an INET6 socket opens (dual stack, no IPv6 peers)")
		local f = network.fires
		t.eq(ctx, srv.write(s6, buffer.create(4), 4, a6), 4, "an INET6 write reports success")
		t.eq(ctx, network.fires, f, "and fires nothing")
		local a0 = addr("0.0.0.0:0")
		local s0 = srv.open(a0)
		t.ok(ctx, s0 ~= nil and a0.port == 32768, "a server port 0 bind gets an ephemeral port: " .. a0.port)
		srv.close(s0)
		srv.close(true) -- a foreign handle
		t.eq(ctx, srv.read(true, RB, 10, lhnet.LHNETADDRESS_New()), 0, "read of a foreign handle: 0")
	end

	-- through engine/lhnet.luau: the INET path calls the backend
	do
		local network = fake.new()
		local saved = lhnet.backend
		lhnet.LHNET_Init()
		local srv = net.install(lhnet, network.server)
		local env, _player = network.newClient("L")
		local cli = net.create(env)
		local sock = lhnet.LHNET_OpenSocket_Connectionless(addr("0.0.0.0:26000"))
		t.ok(ctx, sock ~= nil and sock.inetsocket ~= nil, "LHNET_OpenSocket_Connectionless opens through the backend")
		local cs = cli.open(addr("0.0.0.0:0"))
		cli.write(cs, buffer.fromstring("\255\255\255\255getchallenge"), 16, addr("10.0.0.1:26000"))
		network.pump()
		local from = lhnet.LHNETADDRESS_New()
		local n = lhnet.LHNET_Read(sock, RB, buffer.len(RB), from)
		t.eq(ctx, n, 16, "LHNET_Read returns the datagram")
		t.eq(ctx, str(from), "10.64.0.1:40000", "with the player's address (addresstype INET4)")
		t.eq(ctx, lhnet.LHNET_Write(sock, buffer.fromstring("hi"), 2, from), 2, "LHNET_Write to it")
		network.pump()
		t.eq(ctx, #drain(cli, cs), 1, "the client got the reply")
		lhnet.LHNET_CloseSocket(sock)
		t.eq(ctx, #srv.sockets(), 0, "LHNET_CloseSocket closes the backend socket")
		net.uninstall(lhnet)
		lhnet.backend = saved
	end
end
