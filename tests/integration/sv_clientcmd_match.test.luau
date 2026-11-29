--!strict
-- The client commands of host_cmd.c (engine/host_cmd.luau) on the real stormkeep bot match: the network client of
-- netconn_client.test.luau (4 bots, compiled QuakeC, host.Host_Main_Frame; one client that talks to the server only
-- through loopback packets) sends the userinfo commands of CL_SendPlayerInfo (cl_parse.c) at signon 2 as reliable
-- clc_stringcmd messages. They reach Xonotic's QC SV_ParseClientCommand, which hands the engine's commands back
-- through the clientcommand builtin (VM_SV_clientcommand -> Cmd_ExecuteString(src_client)). Checked: after signon
-- the client's name is the one it sent (not "unconnected"), its rate / rate_burstsize took effect, its playermodel /
-- playerskin / colors reached the QC (the player edict's playermodel / playerskin / clientcolors fields), and an
-- in-game rename reaches the other clients (svc_updatename in the reliable stream). The NOT YET PORTED lines of
-- engine/host_cmd.luau that were reached are printed. Needs work/vfs-high and game/generated/progs; skips without.
local t = require("../_lib/t")
local lfs = require("@lune/fs")
local common = require("../../engine/common")
local console = require("../../engine/console")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local host_cmd = require("../../engine/host_cmd")
local cmd = require("../../engine/cmd")
local lhnet = require("../../engine/lhnet")
local netconn = require("../../engine/netconn")
local prvm_edict = require("../../engine/prvm_edict")
local sv_main = require("../../engine/sv_main")
local server = require("../../engine/server")
local cvar = require("../../engine/cvar")
local qcrt = require("../../engine/_port/qcrt")
local f32 = require("../../engine/_port/f32")
local provider = require("../_lib/vfs_provider")

local LOOP = lhnet.LHNETADDRESSTYPE_LOOP
local PROTOCOL_DARKPLACES7 = common.PROTOCOL.DARKPLACES7
local NETFLAG_DATA = 0x00010000
local clc_nop, clc_move, clc_stringcmd, clc_ackframe = 1, 3, 4, 50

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

	local clientconn: any = nil
	local function finish()
		sv_main.vm_setup_opts = nil
		if clientconn then
			netconn.NetConn_Close(clientconn)
		end
		netconn.cls_netcon = nil
		netconn.NetConn_CloseClientPorts()
		netconn.NetConn_CloseServerPorts()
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
	local prog: any = cvar.prvm_prog_list[0]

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

	t.ok(ctx, netconn.NetConn_OpenServerPort(nil, LOOP, 1, 1), "server loopback port opened")
	-- (client port 3: netconn_client.test.luau's port 2 address may still be in the server's flood / challenge state)
	netconn.NetConn_OpenClientPort(nil, LOOP, 3)
	local _, _, clsockets, ncl = netconn.sockets()
	local clsock = clsockets[ncl]
	local svaddr = lhnet.LHNETADDRESS_New()
	lhnet.LHNETADDRESS_FromPort(svaddr, LOOP, 1)
	local readbuf = buffer.create(netconn.NET_HEADERSIZE + netconn.NET_MAXMESSAGE)
	local peer = lhnet.LHNETADDRESS_New()
	local function sendstring(s: string)
		netconn.NetConn_Write(clsock, buffer.fromstring(s), #s, svaddr)
	end
	local c: any = nil
	local moveseq = 0
	local reliables: { string } = {}
	local function handlepacket(len: number)
		local flags =
			bit32.band(bit32.bor(buffer.readu8(readbuf, 0) * 16777216, buffer.readu8(readbuf, 1) * 65536), 0xFFFF0000)
		local r = netconn.NetConn_ReceivedMessage(clientconn, readbuf, len, PROTOCOL_DARKPLACES7, 15)
		if r == 2 and bit32.band(flags, NETFLAG_DATA) ~= 0 then
			local m = netconn.cl_message
			table.insert(reliables, buffer.readstring(m.data, 0, m.cursize))
		end
	end
	local function readconnectionless(): { string }
		local r = {}
		while true do
			local len = netconn.NetConn_Read(clsock, readbuf, buffer.len(readbuf), peer)
			if len <= 0 then
				break
			end
			if len >= 4 and buffer.readu32(readbuf, 0) == 0xFFFFFFFF then
				local s = buffer.readstring(readbuf, 0, len)
				table.insert(r, s)
				if s == "\255\255\255\255accept" and not clientconn then
					clientconn = netconn.NetConn_Open(clsock, svaddr)
					netconn.cls_netcon = clientconn
				end
			elseif clientconn then
				handlepacket(len)
			end
		end
		return r
	end

	sendstring("\255\255\255\255getchallenge")
	frame()
	local replies = readconnectionless()
	local challenge = replies[1] and string.match(replies[1], "^\255\255\255\255challenge ([^%z]+)%z$")
	sendstring(
		"\255\255\255\255connect\\protocol\\darkplaces 3\\challenge\\" .. (challenge or "") .. "\\name\\netclient"
	)
	frame()
	replies = readconnectionless()
	t.eq(
		ctx,
		replies[1],
		"\255\255\255\255accept",
		"connect accepted (challenge " .. string.format("%q", tostring(challenge)) .. ")"
	)
	local slot = -1
	for i = 0, svs.maxclients - 1 do
		local x = svs.clients[i]
		if x and x.active and x.netconnection and x.netconnection.address == "local:3" then
			slot = i
		end
	end
	if slot < 0 then
		t.ok(ctx, false, "SV_ConnectClient gave the client a slot")
		finish()
		return
	end
	c = svs.clients[slot]
	local svconn = c.netconnection
	t.eq(ctx, c.name.str, "unconnected", "before the userinfo commands the client is 'unconnected'")

	local function clientframe()
		while true do
			local len = netconn.NetConn_Read(clsock, readbuf, buffer.len(readbuf), peer)
			if len <= 0 then
				break
			end
			handlepacket(len)
		end
		local msg = common.SZ_New(256)
		if c and c.begun then
			moveseq += 1
			local db = c.entitydatabase5
			local framenum = if db and db.latestframenum then db.latestframenum else 0
			if framenum > 0 then
				common.MSG_WriteByte(msg, clc_ackframe)
				common.MSG_WriteLong(msg, framenum)
			end
			common.MSG_WriteByte(msg, clc_move)
			common.MSG_WriteLong(msg, moveseq)
			common.MSG_WriteFloat(msg, f32.round(sv.time))
			for _ = 1, 3 do
				common.MSG_WriteAngle16i(msg, 0)
			end
			for _ = 1, 3 do
				common.MSG_WriteCoord16i(msg, 0)
			end
			common.MSG_WriteLong(msg, 0)
			common.MSG_WriteByte(msg, 0)
			common.MSG_WriteShort(msg, 0)
			common.MSG_WriteShort(msg, 0)
			for _ = 1, 6 do
				common.MSG_WriteFloat(msg, 0)
			end
			common.MSG_WriteShort(msg, 0)
		else
			common.MSG_WriteByte(msg, clc_nop)
		end
		netconn.NetConn_SendUnreliableMessage(clientconn, msg, PROTOCOL_DARKPLACES7, 1000000, 0, false)
	end
	local function stringcmd(s: string)
		common.MSG_WriteByte(clientconn.message, clc_stringcmd)
		common.MSG_WriteString(clientconn.message, s)
	end
	local n = 0
	while #reliables == 0 and n < 100 do
		frame()
		clientframe()
		n += 1
	end
	t.ok(ctx, #reliables >= 1, "serverinfo received")

	local function signon(cmds: { string }, field: string)
		for _, cm in cmds do
			stringcmd(cm)
		end
		local k = 0
		while not c[field] and k < 60 do
			frame()
			clientframe()
			k += 1
		end
		t.ok(ctx, c[field], cmds[#cmds] .. " took effect (" .. k .. " frames)")
	end
	signon({ "prespawn" }, "prespawned")
	-- CL_SendPlayerInfo (cl_parse.c L1569-1599) with the userinfo of a client: name "netclient", color 4 12, ...
	signon({
		'name "netclient"',
		"color 4 12",
		"rate 25000",
		"rate_burstsize 2048",
		"playermodel models/player/erebus.iqm",
		"playerskin 0",
		"spawn",
	}, "spawned")
	signon({ "begin" }, "begun")
	t.ok(ctx, frameerr == nil, "signon frames run without an error: " .. tostring(frameerr))

	local function EF(e: number, f: string): number
		local o = prvm_edict.FieldOfs(prog, f)
		return if o >= 0 then buffer.readf32(prog.edictsfields, (e * prog.entityfields + o) * 4) else 0
	end
	local function ES(e: number, f: string): string
		local o = prvm_edict.FieldOfs(prog, f)
		return if o >= 0
			then prvm_edict.PRVM_GetString(prog, buffer.readi32(prog.edictsfields, (e * prog.entityfields + o) * 4))
			else "<no field>"
	end
	for _ = 1, 20 do
		frame()
		clientframe()
	end
	local ed = c.edict
	print(
		string.format(
			"  after signon: name %q (netname %q), rate %d, rate_burstsize %d, colors %d (clientcolors %d, team %d), playermodel %q / edict %q, playerskin %q / edict %q",
			c.name.str,
			ES(ed, "netname"),
			c.rate,
			c.rate_burstsize,
			c.colors,
			EF(ed, "clientcolors"),
			EF(ed, "team"),
			c.playermodel.str,
			ES(ed, "playermodel"),
			c.playerskin.str,
			ES(ed, "playerskin")
		)
	)
	t.eq(ctx, c.name.str, "netclient", "the client's name is what it sent")
	t.eq(ctx, ES(ed, "netname"), "netclient", "netname of the player edict")
	t.eq(ctx, c.rate, 25000, "rate took effect (c.rate)")
	t.eq(ctx, c.rate_burstsize, 2048, "rate_burstsize took effect")
	t.eq(ctx, EF(ed, "clientcolors"), 4 * 16 + 12, "colors reached the QC (clientcolors, via SV_ChangeTeam)")
	t.eq(ctx, c.colors, 4 * 16 + 12, "client_t colors (setcolor from SV_ChangeTeam)")
	t.eq(ctx, c.playermodel.str, "models/player/erebus.iqm", "client_t playermodel")
	t.eq(ctx, ES(ed, "playermodel"), "models/player/erebus.iqm", "playermodel edict field")
	t.eq(ctx, ES(ed, "playerskin"), "0", "playerskin edict field")

	-- an in-game rename (after the name change timer): svc_updatename + the broadcast reach the client
	c.nametime = 0
	local before = #reliables
	stringcmd('name "renamed^1"')
	for _ = 1, 10 do
		frame()
		clientframe()
	end
	t.eq(ctx, c.name.str, "renamed^1^7", "in-game rename (with the ^7 reset)")
	local seen = false
	for k = before + 1, #reliables do
		if string.find(reliables[k], string.char(13, slot) .. "renamed^1^7\0", 1, true) then
			seen = true
		end
	end
	t.ok(ctx, seen, "svc_updatename of the rename reached the client in a reliable message")
	t.ok(ctx, frameerr == nil, "in-game frames run without an error: " .. tostring(frameerr))

	local np = {}
	for what in host_cmd.notported_seen do
		table.insert(np, what)
	end
	table.sort(np)
	print("  host_cmd NOT YET PORTED reached: " .. (if #np > 0 then table.concat(np, " | ") else "(none)"))
	for _, l in lines do
		if string.find(l, "tried to", 1, true) or string.find(l, "changed name", 1, true) then
			print("  console: " .. l)
		end
	end

	c.netconnection = nil
	c.active = false
	netconn.NetConn_Close(svconn)
	finish()
end
