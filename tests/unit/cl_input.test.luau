--!strict
-- CL_SendMove (engine/cl_input.luau, cl_input.c L1799-2207): the DP7 packet for given inputs goes through the real
-- netconn layer over the loopback socket and is read back by the server's SV_ReadClientMessage / SV_ReadClientMove
-- (engine/sv_user.luau) on a small fake server (the synthetic prog of tests/unit/sv_readclient.test.luau), which
-- must see the same values: the move (sequence, time, angles, movement, buttons, impulse, cursor), the repeated
-- older move, clc_ackframe; plus the CL_SendMove rules: no move before signon 4, the cl_netfps rate limit, the
-- first-two-moves reset, button click states cleared, cl.movecmd history shift. And CL_KeyState / CL_Input
-- (keyboard movement from kbutton_t states, no hooks).
-- Expectations derived from cl_input.c / sv_user.c / common.c (no C reference vectors yet).
local t = require("../_lib/t")
local cl_input = require("../../engine/cl_input")
local cl_main = require("../../engine/cl_main")
local client = require("../../engine/client")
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
local sv_phys = require("../../engine/sv_phys")
local sv_user = require("../../engine/sv_user")

local R = f32.round
local P = common.PROTOCOL
local LOOP = lhnet.LHNETADDRESSTYPE_LOOP

return function(ctx: t.Ctx)
	local oldsink = console.sink
	console.sink = function(_l: string) end
	fs.SetProvider({
		files = {},
		load = function(_p: string): string?
			return nil
		end,
	})
	host.Host_Init_Dedicated({ maxclients = 2 })
	host_cmd.Host_InitClientCommands()
	server.Clear()
	local svs = host_cmd.svs :: any
	svs.clients = {}
	svs.maxclients = 2
	local oldrealtime = prvm_edict.realtime
	prvm_edict.realtime = 10

	-- the client
	local cls, cl = client.cls, client.cl
	cls.state = client.ca_disconnected
	client.CL_StateChanged()
	cl_main.CL_Init()
	cl_input.reset_state()

	-- CL_KeyState
	local kb = { down = { 0, 0 }, state = 1 }
	t.eq(ctx, cl_input.CL_KeyState(kb), 1.0, "CL_KeyState: held the entire frame")
	kb.state = 1 + 2
	t.eq(ctx, cl_input.CL_KeyState(kb), 0.5, "CL_KeyState: pressed and held this frame")
	t.eq(ctx, kb.state, 1, "CL_KeyState clears the impulses")
	kb.state = 2 + 4
	t.eq(ctx, cl_input.CL_KeyState(kb), 0.25, "CL_KeyState: pressed and released this frame")
	kb.state = 1 + 2 + 4
	t.eq(ctx, cl_input.CL_KeyState(kb), 0.75, "CL_KeyState: released and re-pressed")

	-- CL_Input: +forward and +moveright held, no hooks (IN_Move logs NOT YET PORTED once)
	cl.realframetime = 0.01
	cl.sensitivityscale = 1
	cl.viewzoom = 1
	cl_input.in_forward.state = 1
	cl_input.in_moveright.state = 1
	cl_input.CL_Input()
	t.eq(ctx, cl.cmd.forwardmove, 400, "CL_Input: forwardmove = cl_forwardspeed * 1.0")
	t.eq(ctx, cl.cmd.sidemove, 350, "CL_Input: sidemove = cl_sidespeed * 1.0")
	t.eq(ctx, cl.cmd.upmove, 0, "CL_Input: upmove 0")
	t.eq(ctx, cl_input.cl_ignoremousemoves, 1, "cl_ignoremousemoves counts down")
	cl_input.in_forward.state = 0
	cl_input.in_moveright.state = 0

	-- the fake server: the synthetic prog of sv_readclient.test.luau
	local FIELDS = {
		{ "origin", 3 },
		{ "angles", 3 },
		{ "velocity", 3 },
		{ "view_ofs", 3 },
		{ "v_angle", 3 },
		{ "movement", 3 },
		{ "cursor_screen", 3 },
		{ "cursor_trace_start", 3 },
		{ "cursor_trace_endpos", 3 },
		{ "cursor_trace_ent", 1 },
		{ "flags", 1 },
		{ "movetype", 1 },
		{ "disableclientprediction", 1 },
		{ "idealpitch", 1 },
		{ "impulse", 1 },
		{ "ping", 1 },
		{ "ping_packetloss", 1 },
		{ "ping_movementloss", 1 },
		{ "button0", 1 },
		{ "button2", 1 },
		{ "button3", 1 },
		{ "buttonuse", 1 },
		{ "buttonchat", 1 },
		{ "cursor_active", 1 },
	}
	local GLOBALS = { { "self", 1 }, { "time", 1 }, { "frametime", 1 } }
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
	prog.strings = "\0"
	prog.stringssize = 1
	prvm_edict.PRVM_MEM_Alloc(prog)
	prog.num_edicts = 16
	prog.funcoffsets = { SV_ParseClientCommand = 0 }
	cvar.prvm_prog_list[0] = prog
	local sv = server.sv :: any
	sv.protocol = P.DARKPLACES7
	sv.time = 5.0
	sv.frametime = 0.0125
	cvar.Cvar_SetValue("sv_clmovement_enable", 1)
	cvar.Cvar_SetValue("sv_clmovement_minping", 0)
	local physmod: any = sv_phys
	local savedphys = physmod.SV_Physics_ClientMove
	physmod.SV_Physics_ClientMove = function()
		sv_user.SV_ApplyClientMove()
	end
	local c = sv_main.client(0)
	sv_main.ClearClient(c)
	c.active = true
	c.edict = 1
	c.name.str = "tester"
	c.netconnection = { message = common.SZ_New(65536), address = "test", cleartime = 0, timeout = 0 }
	c.netconnection.message.allowoverflow = true
	c.spawned = true
	c.begun = true
	buffer.writef32(prog.edictsfields, (1 * prog.entityfields + prog.fieldofs_cache.movetype) * 4, 3) -- WALK

	-- the client connection over the loopback socket (port 2 -> server port 1)
	netconn.NetConn_OpenServerPort(nil, LOOP, 1, 1)
	netconn.NetConn_OpenClientPort(nil, LOOP, 2)
	local svsockets, nsv, clsockets, ncl = netconn.sockets()
	local svsock, clsock = svsockets[nsv], clsockets[ncl]
	local svaddr = lhnet.LHNETADDRESS_New()
	lhnet.LHNETADDRESS_FromPort(svaddr, LOOP, 1)
	local conn = netconn.NetConn_Open(clsock, svaddr)
	cls.netcon = conn
	cls.state = client.ca_connected
	client.CL_StateChanged()
	cls.protocol = P.DARKPLACES7
	cls.signon = client.SIGNONS
	cvar.Cvar_SetValue("cl_movement", 1)
	cvar.Cvar_SetValue("cl_netrepeatinput", 1)

	local readbuf = buffer.create(netconn.NET_HEADERSIZE + netconn.NET_MAXMESSAGE)
	local peer = lhnet.LHNETADDRESS_New()
	-- the unreliable packets the client wrote: their payloads
	local function packets(): { string }
		local r = {}
		while true do
			local len = netconn.NetConn_Read(svsock, readbuf, buffer.len(readbuf), peer)
			if len <= 0 then
				break
			end
			table.insert(r, buffer.readstring(readbuf, 8, len - 8))
		end
		return r
	end
	-- the server reads one payload as its client's message
	local function serverread(s: string)
		local m = sv_user.sv_message
		common.SZ_Clear(m)
		common.SZ_Write(m, s)
		common.MSG_BeginReading(m)
		server.host_client = c
		sv_user.SV_ReadClientMessage()
	end

	------------------------------------------------------------------------------------------------------------
	-- one DP7 move
	------------------------------------------------------------------------------------------------------------
	conn.outgoing_unreliable_sequence = 10
	cl.time, cl.oldtime = 5.0, 4.99
	cl.movecmd[2].time = 4.9
	cl.last_received_message = R(10)
	cl.viewangles[1], cl.viewangles[2], cl.viewangles[3] = 10, 90, -45
	cl.cmd.forwardmove, cl.cmd.sidemove, cl.cmd.upmove = 400, R(-200.4), 0
	cl_input.in_attack.state = 1
	cl_input.in_jump.state = 1 + 2
	cl_input.in_use.state = 1
	cl_input.in_button9.state = 1
	cl_input.in_impulse = 7
	cl.latestframenums[0], cl.latestsendnums[0] = 77, 10
	cl_input.CL_SendMove()
	local got = packets()
	t.eq(ctx, #got, 1, "CL_SendMove sends one packet")
	local pkt = got[1] or ""
	-- 2 moves (cl_netrepeatinput 1, predicted): 2 x 56 bytes, then clc_ackframe 5 bytes
	t.eq(ctx, #pkt, 2 * 56 + 5, "DP7 packet: two clc_move of 56 bytes and one clc_ackframe")
	t.eq(ctx, string.byte(pkt, 1), 3, "first byte clc_move")
	t.eq(ctx, string.unpack("<I4", pkt, 2), 0, "the older move (movecmd[1]): not predicted, sequence 0")
	t.eq(ctx, string.byte(pkt, 57), 3, "second clc_move")
	t.eq(ctx, string.unpack("<I4", pkt, 58), 10, "newest move: sequence = outgoing_unreliable_sequence")
	t.eq(ctx, string.unpack("<f", pkt, 62), R(5.0), "cmd.time = cl.time")
	t.eq(ctx, string.unpack("<I4", pkt, 58 + 4 + 4 + 6 + 6), 1 + 2 + 256 + 2048, "buttons long")
	t.eq(ctx, string.byte(pkt, 58 + 4 + 4 + 6 + 6 + 4), 7, "impulse byte")
	t.eq(ctx, string.byte(pkt, 113), 50, "clc_ackframe")
	t.eq(ctx, string.unpack("<i4", pkt, 114), 77, "acked frame number")
	t.eq(ctx, cl.movecmd[2].sequence, 10, "cl.movecmd shifted: movecmd[1] is the sent move")
	t.eq(ctx, cl.movecmd[1].msec, 0, "movecmd[0].msec cleared")
	t.eq(ctx, cl.movecmd[2].msec, 100, "msec = 5000 - 4900")
	t.eq(ctx, cl_input.in_jump.state, 1, "button click state cleared (state & ~2)")
	t.eq(ctx, cl_input.in_impulse, 0, "impulse cleared")
	t.ok(ctx, cl.movecmd[2].predicted and cl.movecmd[2].crouch == false, "predicted (cl_movement 1), no crouch")

	-- the server reads it back
	serverread(pkt)
	local step = 360 / 65536
	local cm = c.cmd
	t.eq(ctx, cm.sequence, 10, "server: usercmd sequence")
	t.eq(ctx, cm.clienttime, R(5.0), "server: clienttime")
	t.eq(ctx, cm.viewangles[1], R(1820 * step), "server: viewangles[0] (angle16 of 10)")
	t.eq(ctx, cm.viewangles[2], 90, "server: viewangles[1]")
	t.eq(ctx, cm.viewangles[3], -45, "server: viewangles[2]")
	t.eq(ctx, cm.forwardmove, 400, "server: forwardmove")
	t.eq(ctx, cm.sidemove, -200, "server: sidemove (coord16i rounds)")
	t.eq(ctx, c.movesequence, 10, "server: movesequence")
	t.eq(ctx, c.latestframenum, 77, "server: clc_ackframe -> latestframenum")
	t.eq(
		ctx,
		buffer.readf32(prog.edictsfields, (1 * prog.entityfields + prog.fieldofs_cache.impulse) * 4),
		7,
		"server: impulse field"
	)
	t.eq(
		ctx,
		buffer.readf32(prog.edictsfields, (1 * prog.entityfields + prog.fieldofs_cache.buttonuse) * 4),
		1,
		"server: buttonuse"
	)

	------------------------------------------------------------------------------------------------------------
	-- the rules
	------------------------------------------------------------------------------------------------------------
	-- cl_netfps: the next call within 1/72 s sends nothing (no button change, no impulse)
	cl.time, cl.oldtime = 5.005, 5.0
	cl_input.CL_SendMove()
	t.eq(ctx, #packets(), 0, "cl_netfps rate limit: no packet within 1/72 s")
	-- a button change is important: sent despite the rate limit (cl_netimmediatebuttons 1)
	cl.time, cl.oldtime = 5.01, 5.005
	cl_input.in_attack.state = 0
	cl_input.CL_SendMove()
	t.eq(ctx, #packets(), 1, "a button change is sent at once")
	-- signon < 4: no clc_move, nothing to send
	cls.signon = 3
	prvm_edict.realtime = 11
	cl.last_received_message = R(11)
	cl.time, cl.oldtime = 6, 5.9
	cl_input.CL_SendMove()
	t.eq(ctx, #packets(), 0, "before signon 4: no move, no packet")
	cls.signon = client.SIGNONS
	-- the first two moves are dumped
	conn.outgoing_unreliable_sequence = 2
	cl.cmd.forwardmove = 400
	cl_input.in_attack.state = 1
	prvm_edict.realtime = 12
	cl.last_received_message = R(12)
	cl.time, cl.oldtime = 7, 6.9
	cl_input.CL_SendMove()
	local p2 = packets()[1] or ""
	t.eq(ctx, string.unpack("<I4", p2, 58), 2, "sequence 2 move")
	t.eq(ctx, string.unpack("<i2", p2, 58 + 4 + 4 + 6), 0, "sequence <= 2: forwardmove dumped")
	t.eq(ctx, string.unpack("<I4", p2, 58 + 4 + 4 + 6 + 6), 0, "sequence <= 2: buttons dumped")
	-- no netcon: nothing
	cls.netcon = nil
	cl_input.CL_SendMove()
	cls.netcon = conn

	-- restore
	physmod.SV_Physics_ClientMove = savedphys
	netconn.NetConn_Close(conn)
	netconn.NetConn_CloseClientPorts()
	netconn.NetConn_CloseServerPorts()
	netconn.reset_state() -- (the challenges / port statics of a fresh process: the next test's server must not see this client's challenge)
	local pl = lhnet.lhnet_packetlist :: any -- (no loopback packet left queued for the next test)
	pl.next = pl
	pl.prev = pl
	client.reset()
	cl_input.reset_state()
	sv_main.ClearClient(sv_main.client(0))
	svs.clients = {}
	server.Clear()
	server.host_client = nil
	prvm_edict.realtime = oldrealtime
	fs.SetProvider(nil)
	console.sink = oldsink
end
