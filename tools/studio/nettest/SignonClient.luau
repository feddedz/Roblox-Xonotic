--!strict
--[[
	Test tool (not part of the port, not the ported client): a scripted DarkPlaces network client that signs on
	to the ported server and plays a few seconds of clc_move, through any datagram socket. Shared by
	tests/integration/platform_net_signon.test.luau (Lune) and tools/studio/nettest/Client.luau (Studio client),
	so the Studio harness runs exactly the client the test checked. No require(): everything is passed in.

	Sequence (what a DarkPlaces client puts on the wire, cl_main.c / netconn.c / cl_parse.c / cl_input.c):
	  connectionless "getchallenge" (resent every RETRY s until answered) -> "challenge <c>"
	  connectionless "connect\protocol\darkplaces 3\challenge\<c>\name\<name>" (resent until "accept")
	  NetQuake / DarkPlaces packet layer (the client half of netconn.c NetConn_SendUnreliableMessage /
	  NetConn_ReceivedMessage, DP7, no crypto): acks every reliable fragment, reassembles reliable messages,
	  takes unreliable datagrams in sequence order, resends an unacked reliable fragment after 1 s
	  first reliable message = the serverinfo -> reliable clc_stringcmd "prespawn"
	  svc_signonnum 2 -> the userinfo commands + "spawn"; svc_signonnum 3 -> "begin"; begin acked -> in game
	  every step: clc_nop during signon; in game clc_ackframe (if opts.ackframe gives a frame) + clc_move (DP7)
	The signon numbers are found in the reliable messages by their last svc_signonnum byte pair (this client
	does not parse the svc stream); the integration test checks the server-side flags agree.

	opts = { io = { write(buf, len): number, read(buf, maxlen): number },  -- datagrams to / from the server only
	         clock = () -> seconds, name = "nettest"?, ackframe = (() -> number)? }
]]

local SignonClient = {}

local NETFLAG_LENGTH_MASK = 0x0000ffff
local NETFLAG_DATA = 0x00010000
local NETFLAG_ACK = 0x00020000
local NETFLAG_EOM = 0x00080000
local NETFLAG_UNRELIABLE = 0x00100000
local NETFLAG_CTL = 0x80000000
local MAX_PACKETFRAGMENT = 1024
local NET_MAXMESSAGE = 65536
local RETRY = 2.0
local svc_time, svc_serverinfo, svc_signonnum = 7, 11, 25
local clc_nop, clc_move, clc_stringcmd, clc_ackframe = 1, 3, 4, 50
local PROTOCOL_DARKPLACES7 = 3504
local CONNLESS = "\255\255\255\255"

local band, bor = bit32.band, bit32.bor

local function u32(x: number): number
	return x % 4294967296
end

-- a growing little-endian message (sizebuf_t + MSG_Write*)
type Msg = { parts: { string } }
local function msgNew(): Msg
	return { parts = {} }
end
local function wbyte(m: Msg, v: number)
	table.insert(m.parts, string.pack("<B", v % 256))
end
local function wshort(m: Msg, v: number)
	table.insert(m.parts, string.pack("<i2", ((v + 32768) % 65536) - 32768))
end
local function wlong(m: Msg, v: number)
	table.insert(m.parts, string.pack("<I4", u32(v)))
end
local function wfloat(m: Msg, v: number)
	table.insert(m.parts, string.pack("<f", v))
end
local function wstring(m: Msg, s: string)
	table.insert(m.parts, s .. "\0")
end
local function msgStr(m: Msg): string
	return table.concat(m.parts)
end

export type Stats = {
	state: string,
	challengeOk: boolean,
	accepted: boolean,
	lastError: string,
	serverinfoBytes: number,
	packets: number,
	maxpacket: number,
	bytesIn: number,
	datagrams: number,
	ingameDatagrams: number,
	droppedDatagrams: number,
	reliables: number,
	reliableSizes: { number },
	acksSent: number,
	fragmentsSent: number,
	resends: number,
	packetsOut: number,
	moves: number,
	acks: number,
	servertime: number,
	signon: number,
}

function SignonClient.new(opts: any): any
	local io = opts.io
	local clock: () -> number = opts.clock
	local name: string = opts.name or "nettest"
	local ackframe: (() -> number)? = opts.ackframe
	local self: any = {}
	local stats: Stats = {
		state = "challenge",
		challengeOk = false,
		accepted = false,
		lastError = "",
		serverinfoBytes = 0,
		packets = 0,
		maxpacket = 0,
		bytesIn = 0,
		datagrams = 0,
		ingameDatagrams = 0,
		droppedDatagrams = 0,
		reliables = 0,
		reliableSizes = {},
		acksSent = 0,
		fragmentsSent = 0,
		resends = 0,
		packetsOut = 0,
		moves = 0,
		acks = 0,
		servertime = 0,
		signon = 0,
	}
	self.stats = stats
	self.reliables = {} :: { string }
	self.lastdatagram = ""
	local readbuf = buffer.create(NET_MAXMESSAGE + 64)
	local challenge = ""
	local lastretry = -math.huge
	-- netconn_t (the client's half)
	local sendSequence, ackSequence = 0, 0
	local receiveSequence, unreliableReceiveSequence, outgoingUnreliable = 0, 0, 0
	local sendMessage = "" -- the reliable message in flight (sendMessage / sendMessageLength)
	local lastSendTime = 0
	local pending = msgNew() -- conn->message: reliable commands not yet sent
	local receiveParts: { string } = {}
	local moveseq = 0

	local function send(s: string)
		local b = buffer.fromstring(s)
		io.write(b, #s)
		stats.packetsOut += 1
	end
	local function header(flags: number, len: number, seq: number): string
		return string.pack(">I4>I4", bor(len, flags), u32(seq))
	end
	local function sendFragment(seq: number)
		local dataLen = math.min(#sendMessage, MAX_PACKETFRAGMENT)
		local eom = if #sendMessage <= MAX_PACKETFRAGMENT then NETFLAG_EOM else 0
		send(header(bor(NETFLAG_DATA, eom), 8 + dataLen, seq) .. string.sub(sendMessage, 1, dataLen))
		stats.fragmentsSent += 1
	end

	local function stringcmd(s: string)
		wbyte(pending, clc_stringcmd)
		wstring(pending, s)
	end
	self.stringcmd = stringcmd

	-- the last svc_signonnum n in a reliable message (0 = none)
	local function lastSignon(s: string): number
		local found = 0
		local i = 1
		while true do
			local p = string.find(s, string.char(svc_signonnum), i, true)
			if not p then
				break
			end
			local n = string.byte(s, p + 1)
			if n and n >= 1 and n <= 3 then
				found = n
			end
			i = p + 1
		end
		return found
	end

	local function onReliable(s: string)
		stats.reliables += 1
		table.insert(stats.reliableSizes, #s)
		if #self.reliables < 64 then
			table.insert(self.reliables, s)
		end
		local sn = lastSignon(s)
		if stats.state == "serverinfo" then
			if string.find(s, string.char(svc_serverinfo) .. string.pack("<i4", PROTOCOL_DARKPLACES7), 1, true) then
				stats.serverinfoBytes = #s
				stats.signon = math.max(stats.signon, sn)
				stats.state = "prespawn"
				stringcmd("prespawn")
			else
				stats.lastError = "first reliable message has no svc_serverinfo 3504"
			end
		elseif stats.state == "prespawn" and sn >= 2 then
			stats.signon = 2
			-- CL_SignonReply at signon 2: the userinfo, then spawn
			stringcmd('name "' .. name .. '"')
			stringcmd("color 4 4")
			stringcmd("rate 20000")
			stringcmd("rate_burstsize 1024")
			stringcmd("playermodel models/player/erebus.iqm")
			stringcmd("playerskin 0")
			stringcmd("spawn")
			stats.state = "spawn"
		elseif stats.state == "spawn" and sn >= 3 then
			stats.signon = 3
			stringcmd("begin")
			stats.state = "begin"
		end
	end

	local function onDatagram(s: string)
		stats.datagrams += 1
		self.lastdatagram = s
		if string.byte(s, 1) == svc_time and #s >= 5 then
			stats.servertime = string.unpack("<f", s, 2)
		end
		if stats.state == "ingame" then
			stats.ingameDatagrams += 1
		end
	end

	-- one packet of the connection (NetConn_ReceivedMessage, NQ / DarkPlaces branch, client side)
	local function onPacket(s: string)
		local len = #s
		if len < 8 then
			return
		end
		local h, sequence = string.unpack(">I4>I4", s)
		local flags = band(h, 0xFFFF0000)
		local qlength = band(h, NETFLAG_LENGTH_MASK)
		if band(flags, NETFLAG_CTL) ~= 0 or qlength ~= len then
			return
		end
		local data = string.sub(s, 9)
		if band(flags, NETFLAG_UNRELIABLE) ~= 0 then
			if sequence >= unreliableReceiveSequence then
				if sequence > unreliableReceiveSequence then
					stats.droppedDatagrams += sequence - unreliableReceiveSequence
				end
				unreliableReceiveSequence = u32(sequence + 1)
				if #data > 0 then
					onDatagram(data)
				end
			end
		elseif band(flags, NETFLAG_ACK) ~= 0 then
			if sequence == u32(sendSequence - 1) and sequence == ackSequence then
				ackSequence = u32(ackSequence + 1)
				if #sendMessage > MAX_PACKETFRAGMENT then
					sendMessage = string.sub(sendMessage, MAX_PACKETFRAGMENT + 1)
					sendFragment(sendSequence)
					sendSequence = u32(sendSequence + 1)
					lastSendTime = clock()
				else
					sendMessage = ""
				end
			end
		elseif band(flags, NETFLAG_DATA) ~= 0 then
			send(header(NETFLAG_ACK, 8, sequence))
			stats.acksSent += 1
			if sequence == receiveSequence then
				receiveSequence = u32(receiveSequence + 1)
				table.insert(receiveParts, data)
				if band(flags, NETFLAG_EOM) ~= 0 then
					local m = table.concat(receiveParts)
					table.clear(receiveParts)
					onReliable(m)
				end
			end
		end
	end

	local function onConnectionless(s: string)
		local body = string.sub(s, 5)
		local c = string.match(body, "^challenge ([^%z]+)")
		if c and stats.state == "challenge" then
			challenge = c
			stats.challengeOk = true
			stats.state = "connect"
			lastretry = -math.huge
		elseif string.sub(body, 1, 6) == "accept" and stats.state == "connect" then
			stats.accepted = true
			stats.state = "serverinfo"
		elseif string.sub(body, 1, 6) == "reject" then
			stats.lastError = "reject: " .. string.sub(body, 8)
		end
	end

	-- one client frame
	function self.step()
		local now = clock()
		while true do
			local n = io.read(readbuf, buffer.len(readbuf))
			if n <= 0 then
				break
			end
			stats.packets += 1
			stats.bytesIn += n
			stats.maxpacket = math.max(stats.maxpacket, n)
			local s = buffer.readstring(readbuf, 0, n)
			if n >= 4 and string.sub(s, 1, 4) == CONNLESS then
				onConnectionless(s)
			elseif stats.accepted then
				onPacket(s)
			end
		end
		if stats.state == "challenge" or stats.state == "connect" then
			if now - lastretry >= RETRY then
				lastretry = now
				if stats.state == "challenge" then
					send(CONNLESS .. "getchallenge")
				else
					send(CONNLESS .. "connect\\protocol\\darkplaces 3\\challenge\\" .. challenge .. "\\name\\" .. name)
				end
			end
			return
		end
		if stats.state == "begin" and #sendMessage == 0 and #pending.parts == 0 then
			stats.state = "ingame"
		end
		-- NetConn_SendUnreliableMessage: a lost reliable fragment again, a new reliable message, the datagram
		if #sendMessage > 0 and now - lastSendTime > 1.0 then
			sendFragment(u32(sendSequence - 1))
			lastSendTime = now
			stats.resends += 1
		end
		if #sendMessage == 0 and #pending.parts > 0 then
			sendMessage = msgStr(pending)
			pending = msgNew()
			sendFragment(sendSequence)
			sendSequence = u32(sendSequence + 1)
			lastSendTime = now
		end
		local m = msgNew()
		if stats.state == "ingame" then
			moveseq += 1
			local framenum = if ackframe then ackframe() else 0
			if framenum > 0 then
				wbyte(m, clc_ackframe)
				wlong(m, framenum)
				stats.acks += 1
			end
			-- CL_SendMove, DP7 layout
			wbyte(m, clc_move)
			wlong(m, moveseq)
			wfloat(m, stats.servertime)
			wshort(m, 0)
			wshort(m, math.floor(((moveseq * 2) % 360) * 65536 / 360 + 0.5))
			wshort(m, 0)
			wshort(m, 400)
			wshort(m, 0)
			wshort(m, 0)
			wlong(m, if moveseq <= 20 and moveseq % 2 == 1 then 1 else 0)
			wbyte(m, 0)
			wshort(m, 0)
			wshort(m, 0)
			for _ = 1, 6 do
				wfloat(m, 0)
			end
			wshort(m, 0)
			stats.moves += 1
		else
			wbyte(m, clc_nop)
		end
		local d = msgStr(m)
		send(header(NETFLAG_UNRELIABLE, 8 + #d, outgoingUnreliable) .. d)
		outgoingUnreliable = u32(outgoingUnreliable + 1)
	end

	return self
end

return SignonClient
