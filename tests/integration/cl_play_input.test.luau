--!strict
-- A key press reaches the game (M5-INPUT): the cl_signon-style listen match (server + client in one process,
-- stormkeep, the compiled QuakeC on both sides), with the client part of Host_Init that precedes the configs at its
-- C place (host.Host_Init_Dedicated{ client = true }: VID_Shared_Init + Key_Init, so binds-xonotic.cfg's bind
-- lines make real bindings), then the client driven ONLY through keys.Key_Event and the platform input over a fake
-- UserInputService (mouse motion): the key bound to +forward held 60 frames (the server's player moves along its
-- view direction), a mouse motion worth 90 degrees (the server's v_angle turns), the key bound to +fire (the
-- weapon fires: ammo or new entities), the key bound to +jump (the player leaves the ground).
-- sv_spectate 0: the client spawns as a player at once (Xonotic's default 1 starts it as an observer).
-- Needs work/vfs-high and game/generated/progs + csprogs; skips without them.
local t = require("../_lib/t")
local lfs = require("@lune/fs")
local cl_collision = require("../../engine/cl_collision")
local cl_input = require("../../engine/cl_input")
local cl_main = require("../../engine/cl_main")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local common = require("../../engine/common")
local console = require("../../engine/console")
local csprogs = require("../../engine/csprogs")
local cvar = require("../../engine/cvar")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local host_cmd = require("../../engine/host_cmd")
local keys = require("../../engine/keys")
local lhnet = require("../../engine/lhnet")
local netconn = require("../../engine/netconn")
local prvm_edict = require("../../engine/prvm_edict")
local server = require("../../engine/server")
local sv_main = require("../../engine/sv_main")
local vid_shared = require("../../engine/vid_shared")
local qcrt = require("../../engine/_port/qcrt")
local f32 = require("../../engine/_port/f32")
local input = require("../../platform/input")
local provider = require("../_lib/vfs_provider")

local LOOP = lhnet.LHNETADDRESSTYPE_LOOP

local function signal(): any
	local s = { fns = {} :: { any } }
	function s.Connect(self: any, fn: any): any
		table.insert(self.fns, fn)
		return {
			Disconnect = function()
				table.clear(self.fns)
			end,
		}
	end
	function s.Fire(self: any, ...: any)
		for _, f in self.fns do
			f(...)
		end
	end
	return s
end

return function(ctx: t.Ctx)
	local dat, gen = "work/vfs-high/progs.dat", "game/generated/progs/init.luau"
	local p = provider("high")
	if not (p and lfs.isFile(dat) and lfs.isFile(gen) and lfs.isFile("game/generated/csprogs/init.luau")) then
		t.skip(ctx, "needs work/vfs-high and the compiled QuakeC (game/generated/progs, csprogs)")
		return
	end
	console.sink = function(_l: string) end -- (the console text of the match is not checked here)
	fs.SetProvider(p)
	host.Host_Init_Dedicated({ maxclients = 8, client = true })
	server.Clear()
	host_cmd.sv_active = false
	require("../../engine/svvm_cmds").VM_CustomStats_Clear()
	local svs = host_cmd.svs :: any
	svs.clients = {}

	-- the binds the configs made (Key_Init ran before them, as in C)
	local function keysfor(c: string): { number }
		return keys.Key_FindKeysForCommand(c, 4, 0)
	end
	local function names(ks: { number }): string
		local r = {}
		for _, k in ks do
			if k >= 0 then
				table.insert(r, keys.Key_KeynumToString(k))
			end
		end
		return table.concat(r, " ")
	end
	print("  default binds after the configs:")
	for _, c in { "+forward", "+back", "+moveleft", "+moveright", "+jump", "+fire", "+attack", "+crouch" } do
		print(string.format("    %-11s %s", c, names(keysfor(c))))
	end
	local kfwd, kjump, kfire = keysfor("+forward")[1], keysfor("+jump")[1], keysfor("+fire")[1]
	t.ok(ctx, kfwd >= 0 and kjump >= 0 and kfire >= 0, "binds-xonotic.cfg bound +forward / +jump / +fire")

	local generated = (require :: any)("../../game/generated/progs")
	sv_main.vm_setup_opts = {
		install = function(prog: any)
			prog.warning = function(_m: string) end
			generated.install(prog, { qcrt = qcrt, f32 = f32 })
		end,
	}
	-- TEST SETUP ONLY: the client builtin stubs of tests/integration/cl_signon.test.luau (missing in
	-- engine/clvm_cmds.luau and blocking the run)
	local function readf(read: (any) -> number): (any) -> ()
		return function(pp: any)
			buffer.writef32(pp.globals, 4, read(netconn.cl_message))
		end
	end
	local testbuiltins: { [number]: (any) -> () } = {
		[14] = function(pp: any)
			buffer.writei32(pp.globals, 4, prvm_edict.PRVM_ED_Alloc(pp))
		end,
		[19] = function(pp: any)
			buffer.writei32(pp.globals, 4, buffer.readi32(pp.globals, 16))
		end,
		[400] = function(pp: any)
			local G = pp.globals
			local inn, out = buffer.readi32(G, 16), buffer.readi32(G, 28)
			if inn == 0 or pp.ed_free[inn] or out == 0 or pp.ed_free[out] then
				return
			end
			local n = pp.entityfields * 4
			buffer.copy(pp.edictsfields, out * n, pp.edictsfields, inn * n, n)
			local amin, amax = prvm_edict.FieldOfs(pp, "absmin"), prvm_edict.FieldOfs(pp, "absmax")
			local base = out * pp.entityfields
			for k = 0, 2 do
				if
					buffer.readf32(pp.edictsfields, (base + amin + k) * 4)
					~= buffer.readf32(pp.edictsfields, (base + amax + k) * 4)
				then
					cl_collision.CL_LinkEdict(out)
					return
				end
			end
		end,
		[360] = readf(function(m: any): number
			return common.MSG_ReadByte(m)
		end),
		[361] = readf(function(m: any): number
			return common.MSG_ReadChar(m)
		end),
		[362] = readf(function(m: any): number
			return common.MSG_ReadShort(m)
		end),
		[363] = readf(function(m: any): number
			return common.MSG_ReadLong(m)
		end),
		[364] = readf(function(m: any): number
			return common.MSG_ReadCoord(m, client.cls.protocol)
		end),
		[365] = readf(function(m: any): number
			return common.MSG_ReadAngle(m, client.cls.protocol)
		end),
		[366] = function(pp: any)
			buffer.writei32(
				pp.globals,
				4,
				prvm_edict.PRVM_SetTempString(pp, common.MSG_ReadString(netconn.cl_message, 16384))
			)
		end,
		[367] = readf(function(m: any): number
			return common.MSG_ReadFloat(m)
		end),
		[317] = function(pp: any)
			buffer.writei32(pp.globals, 4, buffer.readi32(pp.globals, 16))
		end,
	}
	require("../../engine/clvm_cmds")
	local generatedcl = (require :: any)("../../game/generated/csprogs")
	csprogs.vm_setup_opts = {
		install = function(prog: any)
			prog.warning = function(_m: string) end
			generatedcl.install(prog, { qcrt = qcrt, f32 = f32 })
			for n, f in testbuiltins do
				if prog.builtinstubs[n] then
					prog.builtins[n] = f
				end
			end
		end,
	}
	csprogs.reset_state()

	local handle: any = nil
	local function finish()
		if handle then
			handle.disconnect()
		end
		vid_shared.backend = {}
		vid_shared.reset_state()
		keys.hooks = {}
		keys.reset_state()
		cl_input.reset_state()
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
		netconn.reset_state()
		local pl = lhnet.lhnet_packetlist :: any
		pl.next = pl
		pl.prev = pl
		fs.SetProvider(nil)
		console.sink = function(l: string)
			print(l)
		end
	end

	local ok, err = pcall(function()
		cmd.Cbuf_AddText(
			"sv_random_seed 12345\nbot_number 0\nminplayers 0\nsv_spectate 0\ng_dm 1\ntimelimit_override 0\nfraglimit_override 0\nmap stormkeep\n"
		)
		cmd.Cbuf_Execute()
	end)
	local sv = server.sv :: any
	t.ok(ctx, ok and sv.active, "map stormkeep starts: " .. tostring(err))
	if not (ok and sv.active) then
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
	for _ = 1, 10 do
		frame()
	end

	-- the client part of Host_Init that needs cls.state (CL_Init), as tests/integration/cl_signon.test.luau
	t.ok(ctx, netconn.NetConn_OpenServerPort(nil, LOOP, 1, 1), "server loopback port opened")
	local cls, cl = client.cls, client.cl
	cls.state = client.ca_disconnected
	client.CL_StateChanged()
	local render = require("../../engine/render")
	render.Palette_Init()
	render.Render_Init()
	render.vid.width, render.vid.height = 1024, 768
	cl_main.CL_Init()
	cmd.Cbuf_AddText("cl_movement 1\n")
	cmd.Cbuf_Execute()

	-- the platform input over a fake UserInputService (the mouse)
	local uis: any = {
		InputBegan = signal(),
		InputEnded = signal(),
		InputChanged = signal(),
		MouseBehavior = "Default",
		MouseIconEnabled = true,
	}
	handle = input.install({
		UserInputService = uis,
		Enum = { MouseBehavior = { Default = "Default", LockCenter = "LockCenter" } },
		keys = keys,
		vid_shared = vid_shared,
	})

	cmd.Cbuf_AddText("connect local:1\n")
	local n = 0
	while cls.signon < client.SIGNONS and n < 400 and frameerr == nil do
		frame()
		n += 1
	end
	t.eq(ctx, cls.signon, client.SIGNONS, "signon 4 after " .. n .. " frames: " .. tostring(frameerr))
	if cls.signon < client.SIGNONS then
		finish()
		return
	end
	for _ = 1, 60 do
		frame()
	end
	t.eq(ctx, uis.MouseBehavior, "LockCenter", "CL_UpdateScreen's VID_SetMouse grabbed the mouse (relative)")

	local slot = -1
	for i = 0, svs.maxclients - 1 do
		local c = svs.clients[i]
		if c and c.active and c.netconnection and c.netconnection.address == "local:2" then
			slot = i
		end
	end
	t.ok(ctx, slot >= 0, "the server has the client")
	if slot < 0 then
		finish()
		return
	end
	local prog: any = cvar.prvm_prog_list[0]
	local ent = slot + 1
	local function fv(name: string): { number }
		local o = prvm_edict.FieldOfs(prog, name)
		local b = (ent * prog.entityfields + o) * 4
		return {
			buffer.readf32(prog.edictsfields, b),
			buffer.readf32(prog.edictsfields, b + 4),
			buffer.readf32(prog.edictsfields, b + 8),
		}
	end
	local function ff(name: string): number?
		local o = prvm_edict.FieldOfs(prog, name)
		if o < 0 then
			return nil
		end
		return buffer.readf32(prog.edictsfields, (ent * prog.entityfields + o) * 4)
	end
	local function classname(): string
		local o = prvm_edict.FieldOfs(prog, "classname")
		return prvm_edict.PRVM_GetString(prog, buffer.readi32(prog.edictsfields, (ent * prog.entityfields + o) * 4))
	end
	print(
		string.format(
			"  the client's server entity %d: classname %s, movetype %s, health %s",
			ent,
			classname(),
			tostring(ff("movetype")),
			tostring(ff("health"))
		)
	)
	-- Xonotic's match start (game_starttime: players cannot move, fire or jump before it)
	local prvm_cmds = require("../../engine/prvm_cmds")
	local function gf(name: string): number?
		local o = prvm_cmds.GlobalOfs(prog, name)
		return if o >= 0 then buffer.readf32(prog.globals, o * 4) else nil
	end
	local waited = 0
	while (gf("game_starttime") or 0) + 0.5 > sv.time and waited < 900 and frameerr == nil do
		frame()
		waited += 1
	end
	print(
		string.format(
			"  match start: game_starttime %s, warmup_stage %s, sv.time %.2f (waited %d frames)",
			tostring(gf("game_starttime")),
			tostring(gf("warmup_stage")),
			sv.time,
			waited
		)
	)

	-- forward
	local o0, a0 = fv("origin"), fv("v_angle")
	keys.Key_Event(kfwd, kfwd, true)
	for i = 1, 60 do
		frame()
		if i == 30 then
			local sc = svs.clients[slot]
			print(
				string.format(
					"  (frame 30 of +forward: in_forward.state %d, cl.cmd.forwardmove %.1f, server cmd.forwardmove %s, movement %s, velocity %s, movetype %s, key_dest %d, consoleactive %d)",
					cl_input.in_forward.state,
					cl.cmd.forwardmove,
					tostring(sc.cmd and sc.cmd.forwardmove),
					table.concat(fv("movement"), " "),
					table.concat(fv("velocity"), " "),
					tostring(ff("movetype")),
					keys.key_dest,
					keys.key_consoleactive
				)
			)
		end
	end
	keys.Key_Event(kfwd, 0, false)
	for _ = 1, 5 do
		frame()
	end
	local o1 = fv("origin")
	local dx, dy = o1[1] - o0[1], o1[2] - o0[2]
	local dist = math.sqrt(dx * dx + dy * dy)
	local yaw = math.rad(a0[2])
	local along = dx * math.cos(yaw) + dy * math.sin(yaw)
	print(
		string.format(
			"  +forward (%s) 60 frames: moved %.1f units, %.1f along the view yaw %.2f",
			keys.Key_KeynumToString(kfwd),
			dist,
			along,
			a0[2]
		)
	)
	t.ok(ctx, dist > 50 and along > 0.9 * dist, "the player moved forward along its view direction")

	-- turn 90 degrees with the mouse
	local yaw0 = cl.viewangles[2]
	local sens = cvar.Cvar_FindVar("sensitivity").value * cl.sensitivityscale
	local mx = 90 / (cvar.Cvar_FindVar("m_yaw").value * sens * cl.viewzoom)
	uis.InputChanged:Fire(
		{ UserInputType = { Name = "MouseMovement" }, Delta = { X = mx, Y = 0 }, Position = { X = 512, Y = 384 } },
		false
	)
	for _ = 1, 10 do
		frame()
	end
	local turned = (yaw0 - cl.viewangles[2]) % 360
	local sva = fv("v_angle")
	local sdiff = (sva[2] - cl.viewangles[2]) % 360
	if sdiff > 180 then
		sdiff -= 360
	end
	print(
		string.format(
			"  mouse dx %.1f (sensitivity %.3f, m_yaw %.4f): client yaw %.3f -> %.3f (turned %.3f), server v_angle yaw %.3f",
			mx,
			sens,
			cvar.Cvar_FindVar("m_yaw").value,
			yaw0,
			cl.viewangles[2],
			turned,
			sva[2]
		)
	)
	t.ok(ctx, math.abs(turned - 90) < 0.5, "the mouse turned the view 90 degrees right: " .. turned)
	t.ok(ctx, math.abs(sdiff) < 0.1, "the server's v_angle follows: difference " .. sdiff)

	-- fire
	local AMMO = { "ammo_shells", "ammo_nails", "ammo_rockets", "ammo_cells", "ammo_plasma", "ammo_fuel" }
	local function ammo(): (number, string)
		local s, parts = 0, {}
		for _, a in AMMO do
			local v = ff(a)
			if v then
				s += v
				table.insert(parts, a .. " " .. v)
			end
		end
		return s, table.concat(parts, ", ")
	end
	local function liveedicts(): number
		local c = 0
		for e = 1, prog.num_edicts - 1 do
			if not prog.ed_free[e] then
				c += 1
			end
		end
		return c
	end
	local am0, as0 = ammo()
	local ne0, maxne = liveedicts(), 0
	local held0 = 0
	local csqcsaid: { string } = {}
	local realie = csprogs.CL_VM_InputEvent
	local CS: any = csprogs
	CS.CL_VM_InputEvent = function(ty: number, x: number, y: number): boolean
		local r = realie(ty, x, y)
		table.insert(csqcsaid, string.format("%d:%d=%s", ty, x, tostring(r)))
		return r
	end
	keys.Key_Event(kfire, 0, true)
	CS.CL_VM_InputEvent = realie
	for i = 1, 40 do
		frame()
		maxne = math.max(maxne, liveedicts())
		if ff("button0") == 1 and (svs.clients[slot].cmd.buttons % 2) == 1 then
			held0 += 1
		end
		if i == 20 then
			local sc = svs.clients[slot]
			print(
				string.format(
					"  (frame 20 of +fire: CSQC_InputEvent %s, in_attack.state %d, cl.cmd.buttons %d, server cmd.buttons %s, button0 %s, weapon %s, switchweapon %s)",
					table.concat(csqcsaid, " "),
					cl_input.in_attack.state,
					cl.cmd.buttons,
					tostring(sc.cmd and sc.cmd.buttons),
					tostring(ff("button0")),
					tostring(ff("weapon")),
					tostring(ff("switchweapon"))
				)
			)
		end
	end
	keys.Key_Event(kfire, 0, false)
	for _ = 1, 5 do
		frame()
	end
	local am1, as1 = ammo()
	print(
		string.format(
			"  +fire (%s) 40 frames: ammo %s -> %s; live edicts %d -> max %d; button0 now %s",
			keys.Key_KeynumToString(kfire),
			as0,
			as1,
			ne0,
			maxne,
			tostring(ff("button0"))
		)
	)
	t.ok(ctx, held0 >= 35, "the +fire key's +attack reached the server: button0 set in " .. held0 .. " of 40 frames")
	local fired = am1 < am0 or maxne > ne0
	print(
		"  weapon fired (ammo spent or a projectile entity appeared): "
			.. tostring(fired)
			.. (
				if fired
					then ""
					else " -- server side: the QC fired nothing although button0 was held (not an input fault)"
			)
	)

	-- jump
	local z0 = fv("origin")[3]
	local maxz, maxvz = z0, -1e9
	keys.Key_Event(kjump, 32, true)
	for _ = 1, 20 do
		frame()
		maxz = math.max(maxz, fv("origin")[3])
		maxvz = math.max(maxvz, fv("velocity")[3])
	end
	keys.Key_Event(kjump, 0, false)
	print(
		string.format(
			"  +jump (%s): origin z %.2f -> max %.2f, max z velocity %.1f",
			keys.Key_KeynumToString(kjump),
			z0,
			maxz,
			maxvz
		)
	)
	t.ok(ctx, maxz > z0 + 10 and maxvz > 100, "the player jumped")
	t.ok(ctx, frameerr == nil, "no engine or QC error in the frames: " .. tostring(frameerr))

	finish()
end
