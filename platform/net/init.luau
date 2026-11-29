--!strict
--[[
	platform/net: the UDP socket layer under engine/lhnet.luau (lhnet.backend), carried by one Roblox
	UnreliableRemoteEvent. Not a port: DarkPlaces talks to the OS socket API (socket / bind / recvfrom / sendto);
	this module gives engine/lhnet.luau the same datagram semantics over Roblox remotes, for both ends
	(net.create(env) / net.install(lhnet, env); env.isServer picks the end).

	Roblox facts this design rests on (create.roblox.com / Roblox/creator-docs, checked 2026-11-28; see the
	gotcha text in the M6-RBXNET report):
	  * UnreliableRemoteEvent: no delivery or ordering guarantee, payloads over 1000 bytes are dropped, buffers
	    are compressed on the wire (so the counted size is not simply buffer.len), no queueing without a listener.
	  * Client -> server remotes: about 500 requests per second per client, shared by all remotes of one type.
	  * Buffers go through remotes as copies.
	So: every remote fire carries at most MAX_FIRE (900) bytes, a datagram larger than one fire is split into
	chunks and reassembled (IP fragmentation), and the receiver never trusts a client.

	The env (platform/net/roblox.luau builds the real one; platform/net/fake.luau the test one):
	  env.isServer: boolean
	  env.clock(): number                        seconds, monotonic (reassembly timeout, client budgets)
	  env.send(peer, payload: buffer)            server: FireClient(peer, payload); client: FireServer(payload)
	                                             (peer is nil on the client)
	  env.listen(onPacket, onPeerRemoved)        server: OnServerEvent -> onPacket(player, payload),
	                                             PlayerRemoving -> onPeerRemoved(player); client: OnClientEvent
	                                             -> onPacket(nil, payload). May return a disconnect function.

	Addresses (lhnetaddress_t of engine/lhnet.luau, INET4):
	  * the server is SERVER_IP 10.0.0.1; its sockets keep the port they bind (sv_netport 26000 by default).
	    A client reaches the server by writing to 10.0.0.1:<port> (or to the broadcast address 255.255.255.255:
	    the one server is the whole "LAN"). Writes to any other address are dropped (an unroutable UDP send).
	  * each Roblox player gets 10.64.0.0 + n, n = 1, 2, 3 ... in the order the server first hears from them
	    (10.64.0.1, 10.64.0.2, ..., 10.64.1.0 ...; up to 10.127.255.255), port PEER_PORT 40000. The mapping is
	    fixed for the life of the Player object and never reused in a server process: a player who rejoins is a
	    new address, as a client behind a NAT that picked a new source port. The sender of a packet is always
	    the Player the event came from; nothing inside a payload names an address.
	  * deviation from UDP: the port the client socket bound is not visible to the server (a NAT that maps all
	    sockets of one client to one external address:port); datagrams from the server go to the client's most
	    recently opened INET4 socket.
	  * INET6 sockets open (a dual-stack host) but no Roblox peer has an IPv6 address: nothing arrives on them and
	    writes from them are dropped (counted in stats.unroutable).

	Wire format of one fire (a buffer of HEADER + 1 .. HEADER + CHUNK_DATA bytes):
	  byte 0     magic: 0x63 'c' client -> server, 0x73 's' server -> client
	  bytes 1-2  packet id (u16 LE, per sending socket, wraps)
	  byte 3     chunk index (0 .. count - 1)
	  byte 4     chunk count (1 .. MAX_CHUNKS)
	  bytes 5-6  port (u16 LE): client -> server the destination port, server -> client the source port
	  bytes 7..  data: every chunk but the last carries exactly CHUNK_DATA bytes, the last 1 .. CHUNK_DATA;
	             chunk i is datagram bytes [i * CHUNK_DATA, ...)
	A datagram is delivered only when all its chunks arrived (in any order); a packet missing a chunk after
	REASSEMBLY_TIMEOUT seconds is dropped whole (IP reassembly timeout; Linux keeps fragments 30 s, a game
	does not want stale datagrams). A partial or merged datagram is never delivered. Duplicate chunks are ignored.

	Receive queue (SO_RCVBUF): per socket at most QUEUE_MAX_PACKETS datagrams and QUEUE_MAX_BYTES bytes
	(Linux net.core.rmem_default); when full the NEW datagram is dropped (what Linux does to a full UDP socket).
	read() pops one datagram per call; a datagram longer than maxlength is truncated to maxlength (recvfrom
	without MSG_TRUNC) and the rest discarded.

	Server-side checks of everything a client fires (a client can fire anything): the value is a buffer, its
	length is HEADER + 1 .. MAX_FIRE, magic, count, index, chunk length (full for all but the last), total
	datagram length <= MAX_DATAGRAM; at most MAX_PARTIALS partial datagrams and MAX_PARTIAL_BYTES bytes in
	reassembly per player (the oldest are dropped first); a per-player token bucket of BUDGET_CHUNKS fires and
	BUDGET_BYTES bytes per second (burst = one second's worth). Over budget, the fire is dropped as a router drops
	packets: the engine sees loss. Fires from a player after PlayerRemoving are ignored.
	Datagrams to a port no server socket has bound are dropped (UDP: ICMP port unreachable, nothing delivered).
]]

local net = {}

-- limits (see the header)
local MAX_FIRE = 900 -- bytes per remote fire, under the documented 1000-byte UnreliableRemoteEvent payload limit
local HEADER = 7
local CHUNK_DATA = MAX_FIRE - HEADER -- 893
local MAX_DATAGRAM = 65507 -- largest IPv4 UDP payload (65535 - 20 IP - 8 UDP); larger sendto() fails (EMSGSIZE)
local MAX_CHUNKS = (MAX_DATAGRAM + CHUNK_DATA - 1) // CHUNK_DATA -- 74
local REASSEMBLY_TIMEOUT = 1.0
local MAX_PARTIALS = 8
local MAX_PARTIAL_BYTES = 131072
local QUEUE_MAX_PACKETS = 256
local QUEUE_MAX_BYTES = 212992
local BUDGET_CHUNKS = 300 -- fires per second per player (Roblox's own limit is ~500/s for all remotes)
local BUDGET_BYTES = 131072 -- bytes per second per player
local MAGIC_C2S, MAGIC_S2C = 0x63, 0x73
local PEER_PORT = 40000
local AF_INET, AF_INET6 = 2, 10
local INET4, INET6 = 2, 3 -- LHNETADDRESSTYPE_INET4 / _INET6
local SERVER_ADDR4 = string.char(10, 0, 0, 1)
local BROADCAST4 = string.char(255, 255, 255, 255)
local ANY4 = "\0\0\0\0"
local MAX_PEERS = 64 * 65536 - 1 -- 10.64.0.1 .. 10.127.255.255

net.MAX_FIRE = MAX_FIRE
net.HEADER = HEADER
net.CHUNK_DATA = CHUNK_DATA
net.MAX_DATAGRAM = MAX_DATAGRAM
net.MAX_CHUNKS = MAX_CHUNKS
net.REASSEMBLY_TIMEOUT = REASSEMBLY_TIMEOUT
net.MAX_PARTIALS = MAX_PARTIALS
net.MAX_PARTIAL_BYTES = MAX_PARTIAL_BYTES
net.QUEUE_MAX_PACKETS = QUEUE_MAX_PACKETS
net.QUEUE_MAX_BYTES = QUEUE_MAX_BYTES
net.BUDGET_CHUNKS = BUDGET_CHUNKS
net.BUDGET_BYTES = BUDGET_BYTES
net.MAGIC_C2S = MAGIC_C2S
net.MAGIC_S2C = MAGIC_S2C
net.PEER_PORT = PEER_PORT
net.SERVER_IP = "10.0.0.1"
net.SERVER_ADDR4 = SERVER_ADDR4

export type Env = {
	isServer: boolean,
	clock: () -> number,
	send: (peer: any, payload: buffer) -> (),
	listen: (onPacket: (peer: any, payload: any) -> (), onPeerRemoved: (peer: any) -> ()) -> any,
}

-- the lhnetaddress_t fields this module reads / writes (engine/lhnet.luau Address)
type Address = {
	addresstype: number,
	port: number,
	family: number,
	sinport: number,
	addr: string,
	scope_id: number,
}

type Datagram = { data: buffer, len: number, addr4: string, port: number }

type Socket = {
	owner: any,
	family: number,
	port: number,
	queue: { Datagram },
	head: number,
	tail: number,
	qbytes: number,
	open: boolean,
	nextid: number,
}

type Partial = {
	id: number,
	count: number,
	got: number,
	port: number,
	started: number,
	bytes: number,
	chunks: { [number]: buffer },
}

type Peer = {
	addr4: string,
	partials: { [number]: Partial },
	npartials: number,
	partialbytes: number,
	chunktokens: number,
	bytetokens: number,
	lastrefill: number,
}

export type Stats = {
	firesIn: number,
	firesOut: number,
	bytesIn: number,
	bytesOut: number,
	datagramsIn: number,
	datagramsOut: number,
	malformed: number,
	budgetDrops: number,
	queueDrops: number,
	expired: number,
	evicted: number,
	duplicates: number,
	noSocket: number,
	unroutable: number,
	sendErrors: number,
	removedPeer: number,
	peers: number,
}

local function newStats(): Stats
	return {
		firesIn = 0,
		firesOut = 0,
		bytesIn = 0,
		bytesOut = 0,
		datagramsIn = 0,
		datagramsOut = 0,
		malformed = 0,
		budgetDrops = 0,
		queueDrops = 0,
		expired = 0,
		evicted = 0,
		duplicates = 0,
		noSocket = 0,
		unroutable = 0,
		sendErrors = 0,
		removedPeer = 0,
		peers = 0,
	}
end

-- the 4 address bytes of an INET4 lhnetaddress_t (zero padded, as lhnet's inaddr)
local function addr4of(a: Address): string
	local s = a.addr
	if #s < 4 then
		return s .. string.rep("\0", 4 - #s)
	end
	return string.sub(s, 1, 4)
end

-- 10.64.0.0 + n
local function peerAddr4(n: number): string
	return string.char(10, 64 + n // 65536, (n // 256) % 256, n % 256)
end

function net.addressToString(addr4: string, port: number): string
	local a, b, c, d = string.byte(addr4, 1, 4)
	return string.format("%d.%d.%d.%d:%d", a, b, c, d, port)
end

export type Endpoint = {
	isServer: boolean,
	stats: Stats,
	open: (address: Address) -> (any, string?),
	close: (handle: any) -> (),
	read: (handle: any, content: buffer, maxlength: number, address: Address) -> number,
	write: (handle: any, content: buffer, length: number, address: Address) -> number,
	peerAddress: (peer: any) -> string?,
	sockets: () -> { any },
	shutdown: () -> (),
}

function net.create(env: Env): Endpoint
	local isServer = env.isServer
	local clock = env.clock
	local send = env.send
	local stats = newStats()
	local sockets: { Socket } = {}
	local peers: { [any]: Peer } = {}
	local addrToPeer: { [string]: any } = {}
	local removed: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any
	local npeers = 0
	-- the client keeps its reassembly state in one Peer for the server
	local SERVER_KEY = {}
	local self: Endpoint

	local function newPeer(addr4: string, now: number): Peer
		return {
			addr4 = addr4,
			partials = {},
			npartials = 0,
			partialbytes = 0,
			chunktokens = BUDGET_CHUNKS,
			bytetokens = BUDGET_BYTES,
			lastrefill = now,
		}
	end

	local function peerOf(peer: any, now: number): Peer?
		local key = if isServer then peer else SERVER_KEY
		local p = peers[key]
		if p then
			return p
		end
		if not isServer then
			p = newPeer(SERVER_ADDR4, now)
		else
			if npeers >= MAX_PEERS then
				return nil
			end
			npeers += 1
			p = newPeer(peerAddr4(npeers), now)
			addrToPeer[(p :: Peer).addr4] = peer
			stats.peers += 1
		end
		peers[key] = p
		return p
	end

	local function dropPartial(p: Peer, part: Partial)
		if p.partials[part.id] == part then
			p.partials[part.id] = nil
			p.npartials -= 1
			p.partialbytes -= part.bytes
		end
	end

	local function oldestPartial(p: Peer, except: Partial?): Partial?
		local best: Partial? = nil
		for _, part in p.partials do
			if part ~= except and (best == nil or part.started < (best :: Partial).started) then
				best = part
			end
		end
		return best
	end

	local function expire(p: Peer, now: number)
		if p.npartials == 0 then
			return
		end
		for _, part in p.partials do
			if now - part.started > REASSEMBLY_TIMEOUT then
				dropPartial(p, part)
				stats.expired += 1
			end
		end
	end

	-- the socket a datagram for `port` lands on (server: the one bound to it; client: the newest INET4 socket)
	local function socketFor(port: number): Socket?
		for i = #sockets, 1, -1 do
			local s = sockets[i]
			if s.open and s.family == AF_INET and (not isServer or s.port == port) then
				return s
			end
		end
		return nil
	end

	local function deliver(p: Peer, port: number, data: buffer, len: number)
		local s = socketFor(port)
		if not s then
			stats.noSocket += 1
			return
		end
		if s.tail - s.head >= QUEUE_MAX_PACKETS or s.qbytes + len > QUEUE_MAX_BYTES then
			stats.queueDrops += 1
			return
		end
		s.queue[s.tail] = {
			data = data,
			len = len,
			addr4 = p.addr4,
			-- the server sees every client at PEER_PORT; the client sees the server socket's port
			port = if isServer then PEER_PORT else port,
		}
		s.tail += 1
		s.qbytes += len
		stats.datagramsIn += 1
	end

	local function onPacket(peer: any, payload: any)
		if isServer and (peer == nil or removed[peer]) then
			stats.removedPeer += 1
			return
		end
		if typeof(payload) ~= "buffer" then
			stats.malformed += 1
			return
		end
		local b = payload :: buffer
		local n = buffer.len(b)
		if n < HEADER + 1 or n > MAX_FIRE then
			stats.malformed += 1
			return
		end
		local now = clock()
		local p = peerOf(peer, now)
		if not p then
			stats.malformed += 1
			return
		end
		stats.firesIn += 1
		stats.bytesIn += n
		if isServer then
			-- per-player token bucket
			local dt = now - p.lastrefill
			if dt > 0 then
				p.chunktokens = math.min(BUDGET_CHUNKS, p.chunktokens + dt * BUDGET_CHUNKS)
				p.bytetokens = math.min(BUDGET_BYTES, p.bytetokens + dt * BUDGET_BYTES)
				p.lastrefill = now
			end
			if p.chunktokens < 1 or p.bytetokens < n then
				stats.budgetDrops += 1
				return
			end
			p.chunktokens -= 1
			p.bytetokens -= n
		end
		local magic = buffer.readu8(b, 0)
		local id = buffer.readu16(b, 1)
		local index = buffer.readu8(b, 3)
		local count = buffer.readu8(b, 4)
		local port = buffer.readu16(b, 5)
		local datalen = n - HEADER
		if
			magic ~= (if isServer then MAGIC_C2S else MAGIC_S2C)
			or count < 1
			or count > MAX_CHUNKS
			or index >= count
			or (index < count - 1 and datalen ~= CHUNK_DATA)
			or (index == count - 1 and (count - 1) * CHUNK_DATA + datalen > MAX_DATAGRAM)
		then
			stats.malformed += 1
			return
		end
		expire(p, now)
		if count == 1 then
			local data = buffer.create(datalen)
			buffer.copy(data, 0, b, HEADER, datalen)
			deliver(p, port, data, datalen)
			return
		end
		local part = p.partials[id]
		if part and (part.count ~= count or part.port ~= port) then
			-- a new datagram reusing the id of an unfinished one (the id wrapped, or a forged fire)
			dropPartial(p, part)
			stats.expired += 1
			part = nil
		end
		if not part then
			if p.npartials >= MAX_PARTIALS then
				local old = oldestPartial(p, nil)
				if old then
					dropPartial(p, old)
					stats.evicted += 1
				end
			end
			part = { id = id, count = count, got = 0, port = port, started = now, bytes = 0, chunks = {} }
			p.partials[id] = part :: Partial
			p.npartials += 1
		end
		local pt = part :: Partial
		if pt.chunks[index] then
			stats.duplicates += 1
			return
		end
		pt.chunks[index] = b -- (a remote hands the receiver its own copy of the buffer)
		pt.got += 1
		pt.bytes += datalen
		p.partialbytes += datalen
		while p.partialbytes > MAX_PARTIAL_BYTES do
			local old = oldestPartial(p, pt)
			if not old then
				break
			end
			dropPartial(p, old)
			stats.evicted += 1
		end
		if pt.got == pt.count then
			dropPartial(p, pt)
			local total = pt.bytes
			local data = buffer.create(total)
			for i = 0, pt.count - 1 do
				local c = pt.chunks[i]
				buffer.copy(data, i * CHUNK_DATA, c, HEADER, buffer.len(c) - HEADER)
			end
			deliver(p, pt.port, data, total)
		end
	end

	local function onPeerRemoved(peer: any)
		if not isServer or peer == nil then
			return
		end
		removed[peer] = true
		local p = peers[peer]
		if p then
			peers[peer] = nil
			addrToPeer[p.addr4] = nil
			stats.peers -= 1
		end
	end

	local function fire(peer: any, s: Socket, magic: number, port: number, content: buffer, length: number)
		local id = s.nextid
		s.nextid = (id + 1) % 65536
		local count = (length + CHUNK_DATA - 1) // CHUNK_DATA
		for i = 0, count - 1 do
			local off = i * CHUNK_DATA
			local m = math.min(CHUNK_DATA, length - off)
			local c = buffer.create(HEADER + m)
			buffer.writeu8(c, 0, magic)
			buffer.writeu16(c, 1, id)
			buffer.writeu8(c, 3, i)
			buffer.writeu8(c, 4, count)
			buffer.writeu16(c, 5, port)
			buffer.copy(c, HEADER, content, off, m)
			-- a fire that throws (e.g. FireClient to a player who just left) is a lost packet, not an error
			local ok = pcall(send, peer, c)
			if ok then
				stats.firesOut += 1
				stats.bytesOut += HEADER + m
			else
				stats.sendErrors += 1
			end
		end
		stats.datagramsOut += 1
	end

	local function owned(h: any): boolean
		return type(h) == "table" and h.owner == self
	end

	local function portInUse(family: number, port: number): boolean
		for _, s in sockets do
			if s.open and s.family == family and s.port == port then
				return true
			end
		end
		return false
	end

	local function open(address: Address): (any, string?)
		local family
		if address.addresstype == INET4 then
			family = AF_INET
			local a4 = addr4of(address)
			if a4 ~= ANY4 and not (isServer and a4 == SERVER_ADDR4) then
				return nil, "Cannot assign requested address"
			end
		elseif address.addresstype == INET6 then
			family = AF_INET6
		else
			return nil, "Address family not supported by protocol"
		end
		local port = address.port
		if port < 0 or port > 65535 then
			return nil, "Invalid argument"
		end
		if port == 0 then
			-- an ephemeral port (Linux ip_local_port_range starts at 32768); a client's first socket takes
			-- PEER_PORT so its own getsockname port is the port the server sees
			if not isServer and not portInUse(family, PEER_PORT) then
				port = PEER_PORT
			else
				port = 32768
				while portInUse(family, port) do
					port += 1
					if port > 60999 then
						return nil, "Address already in use"
					end
				end
			end
		elseif portInUse(family, port) then
			return nil, "Address already in use"
		end
		address.port = port
		address.sinport = port % 65536
		local s: Socket = {
			owner = self,
			family = family,
			port = port,
			queue = {},
			head = 1,
			tail = 1,
			qbytes = 0,
			open = true,
			nextid = 0,
		}
		table.insert(sockets, s)
		return s, nil
	end

	local function close(h: any)
		if not owned(h) then
			return -- (a handle of another backend, e.g. `true` from lhnet's no-transport path)
		end
		local s = h :: Socket
		s.open = false
		table.clear(s.queue)
		s.head, s.tail, s.qbytes = 1, 1, 0
		local i = table.find(sockets, s)
		if i then
			table.remove(sockets, i)
		end
	end

	local function read(h: any, content: buffer, maxlength: number, address: Address): number
		if not owned(h) then
			return 0
		end
		local s = h :: Socket
		if not s.open then
			return -1
		end
		local now = clock()
		for _, p in peers do
			expire(p, now)
		end
		if s.head == s.tail then
			return 0
		end
		local d = s.queue[s.head]
		s.queue[s.head] = nil
		s.head += 1
		s.qbytes -= d.len
		if s.head == s.tail then
			s.head, s.tail = 1, 1
		end
		local n = math.min(d.len, maxlength, buffer.len(content))
		if n < 1 then
			return 0
		end
		buffer.copy(content, 0, d.data, 0, n)
		address.addresstype = INET4
		address.port = d.port
		address.family = AF_INET
		address.sinport = d.port % 65536
		address.addr = d.addr4
		address.scope_id = 0
		return n
	end

	local function write(h: any, content: buffer, length: number, address: Address): number
		if not owned(h) then
			return -1
		end
		local s = h :: Socket
		if not s.open or length < 1 or length > buffer.len(content) then
			return -1
		end
		if length > MAX_DATAGRAM then
			return -1 -- EMSGSIZE
		end
		if s.family ~= AF_INET or address.addresstype ~= INET4 then
			stats.unroutable += 1
			return length -- (no IPv6 peers: the datagram goes nowhere, as an unanswered UDP send)
		end
		local a4 = addr4of(address)
		if isServer then
			local peer = addrToPeer[a4]
			if peer == nil or address.port ~= PEER_PORT then
				stats.unroutable += 1
				return length
			end
			fire(peer, s, MAGIC_S2C, s.port, content, length)
		else
			if a4 ~= SERVER_ADDR4 and a4 ~= BROADCAST4 then
				stats.unroutable += 1
				return length
			end
			fire(nil, s, MAGIC_C2S, address.port % 65536, content, length)
		end
		return length
	end

	local disconnect = env.listen(onPacket, onPeerRemoved)

	self = {
		isServer = isServer,
		stats = stats,
		open = open,
		close = close,
		read = read,
		write = write,
		-- the synthetic address of a player ("10.64.0.1:40000"), nil before the server heard from it
		peerAddress = function(peer: any): string?
			local p = peers[if isServer then peer else SERVER_KEY]
			if not p then
				return nil
			end
			return net.addressToString(p.addr4, if isServer then PEER_PORT else 0)
		end,
		sockets = function(): { any }
			return table.clone(sockets)
		end,
		shutdown = function()
			if type(disconnect) == "function" then
				disconnect()
			end
			for _, s in table.clone(sockets) do
				close(s)
			end
		end,
	}
	return self
end

-- lhnet.backend = an endpoint for env (both ends: env.isServer)
function net.install(lhnet: any, env: Env): Endpoint
	local e = net.create(env)
	lhnet.backend = e
	return e
end

function net.uninstall(lhnet: any)
	local e = lhnet.backend
	if type(e) == "table" and type(e.shutdown) == "function" then
		e.shutdown()
	end
	lhnet.backend = nil
end

return net
