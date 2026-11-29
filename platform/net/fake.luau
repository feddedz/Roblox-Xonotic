--!strict
--[[
	platform/net/fake: an in-process stand-in for the UnreliableRemoteEvent between one server and its players,
	for tests under Lune (no Roblox). It builds the envs platform/net expects (see init.luau) and behaves as the
	documented remote does where it matters here: every fire is a separate message, the receiver gets a COPY of
	a buffer, a payload over PAYLOAD_LIMIT (1000) bytes is dropped, nothing is queued for a missing listener.
	Messages wait in `network.inflight` until `network.pump()` delivers them, so a test can drop, reorder or
	duplicate entries first (or set `network.filter`).
]]

local fake = {}

fake.PAYLOAD_LIMIT = 1000

export type Message = { to: any, from: any, payload: any }

local function copy(v: any): any
	if typeof(v) == "buffer" then
		local b = buffer.create(buffer.len(v))
		buffer.copy(b, 0, v, 0, buffer.len(v))
		return b
	end
	return v
end

function fake.new(): any
	local network: any = {
		now = 0,
		inflight = {} :: { Message },
		filter = nil :: ((m: Message) -> boolean)?,
		oversize = 0,
		fires = 0,
	}
	local SERVER = { name = "server" }
	network.SERVER = SERVER
	local listeners: { [any]: any } = {} -- key: SERVER or a player table -> { onPacket, onPeerRemoved }
	local function clock(): number
		return network.now
	end

	local function post(to: any, from: any, payload: any)
		network.fires += 1
		if typeof(payload) == "buffer" and buffer.len(payload) > fake.PAYLOAD_LIMIT then
			network.oversize += 1
			return
		end
		table.insert(network.inflight, { to = to, from = from, payload = copy(payload) })
	end

	network.server = {
		isServer = true,
		clock = clock,
		send = function(peer: any, payload: buffer)
			if not listeners[peer] and not network.players[peer] then
				error("FireClient: not a player")
			end
			post(peer, SERVER, payload)
		end,
		listen = function(onPacket: any, onPeerRemoved: any)
			listeners[SERVER] = { onPacket = onPacket, onPeerRemoved = onPeerRemoved }
			return function()
				listeners[SERVER] = nil
			end
		end,
	}
	network.players = {} :: { [any]: boolean }

	-- a new player: (its client env, the player object the server sees)
	function network.newClient(name: string?): (any, any)
		network.nclients = (network.nclients or 0) + 1
		local player = { name = name or ("Player" .. tostring(network.nclients)) }
		network.players[player] = true
		local env = {
			isServer = false,
			clock = clock,
			send = function(_peer: any, payload: buffer)
				post(SERVER, player, payload)
			end,
			listen = function(onPacket: any, _onPeerRemoved: any)
				listeners[player] = { onPacket = onPacket }
				return function()
					listeners[player] = nil
				end
			end,
		}
		return env, player
	end

	-- the player fires any value at the server (what an exploiting client can do)
	function network.fireRaw(player: any, value: any)
		post(SERVER, player, value)
	end

	-- PlayerRemoving
	function network.removeClient(player: any)
		network.players[player] = nil
		listeners[player] = nil
		local s = listeners[SERVER]
		if s then
			s.onPeerRemoved(player)
		end
	end

	-- deliver what is in flight (in order); returns the number delivered
	function network.pump(): number
		local list = network.inflight
		network.inflight = {}
		local n = 0
		for _, m in list do
			local f = network.filter
			if f and not f(m) then
				continue
			end
			local l = listeners[m.to]
			if l then
				n += 1
				if m.to == SERVER then
					l.onPacket(m.from, m.payload)
				else
					l.onPacket(nil, m.payload)
				end
			end
		end
		return n
	end

	return network
end

return fake
