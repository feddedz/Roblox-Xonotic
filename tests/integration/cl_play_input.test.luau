--!strict
-- A key press reaches the game (M5-INPUT): a listen server started as DarkPlaces starts one (server + client in
-- one process, stormkeep, the compiled QuakeC on both sides): host.Host_Init_Dedicated{ client = true } runs the
-- client part of Host_Init at its C place, before the configs (Palette_Init, VID_Shared_Init, Render_Init,
-- Key_Init, CL_Init: binds-xonotic.cfg's bind lines make real bindings, xonotic-client.cfg sets the client cvars),
-- `map stormkeep` opens the loopback port and connects the local client (Host_Map_f). Then the client is driven
-- ONLY through keys.Key_Event and the platform input over a fake UserInputService (mouse motion): the key bound to
-- +forward held 60 frames (the server's player moves along its view direction), a mouse motion worth 90 degrees
-- (the server's v_angle turns), the key bound to +fire (a weapon is selected and fires: ammo spent or new
-- entities; the client's replicated cvars reached the server through CSQC's `cl_cmd sendcvar` -> `cmd sentcvar`),
-- the key bound to +jump (the player leaves the ground), then 200 idle frames without a per-frame svc_setangle.
-- sv_spectate 0: the client spawns as a player at once (Xonotic's default 1 starts it as an observer).
-- Needs work/vfs-high and game/generated/progs + csprogs; skips without them.
local t = require("../_lib/t")
local lfs = require("@lune/fs")
local cl_collision = require("../../engine/cl_collision")
local cl_input = require("../../engine/cl_input")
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
	-- (the console text of the match is kept, only the lines that report a failed command are printed)
	local conlines: { string } = {}
	console.sink = function(l: string)
		if #conlines < 4000 then
			table.insert(conlines, l)
		end
	end
	fs.SetProvider(p)
	-- M8-SOUND: the Roblox sound backend (platform/sound) with a recording fake env; every ChannelStart is logged
	local snd_main = require("../../engine/snd_main")
	local savedbackend = snd_main.backend
	local sndlog: { string } = {}
	local sndok = lfs.isFile("game/generated/soundinfo/init.luau")
	local sndbackend: any = nil
	if sndok then
		local function fakeinst(className: string): any
			local o: any = { ClassName = className, TimePosition = 0, IsReady = true }
			function o.Play(_self: any) end
			function o.Stop(_self: any) end
			return o
		end
		sndbackend = require("../../platform/sound").install({
			soundinfo = (require :: any)("../../game/generated/soundinfo"),
			assets = require("../../platform/sound/audio_assets") :: any,
			new = fakeinst,
			parent = {},
			now = function(): number
				return prvm_edict.realtime
			end,
			range = function(a: number, b: number): any
				return { Min = a, Max = b }
			end,
			layout = { Mono = "Mono", Stereo = "Stereo" },
			wire = function(src: any, sp: string, dst: any, dp: string): any
				return { SourceInstance = src, SourceName = sp, TargetInstance = dst, TargetName = dp }
			end,
		})
		local start = sndbackend.ChannelStart
		sndbackend.ChannelStart = function(i: number, ch: any)
			start(i, ch)
			if #sndlog < 400 then
				table.insert(
					sndlog,
					string.format(
						"t=%.3f ch %d ent %d chan %d %s vol %.4f/%.4f speed %.3f",
						prvm_edict.realtime,
						i,
						ch.entnum,
						ch.entchannel,
						ch.sfx.name,
						ch.volume[0],
						ch.volume[1],
						ch.mixspeed
					)
				)
			end
		end
		snd_main.backend = sndbackend
	end
	-- M5-PARTICLES: engine/cl_particles.luau with a recording particle backend (counts what would be drawn)
	local cl_particles = require("../../engine/cl_particles")
	local savedpbackend = cl_particles.backend
	local pstat = { frames = 0, quads = 0, peakqueued = 0 }
	local pquad = cl_particles.newQuad()
	cl_particles.backend = {
		DrawFrame = function(dl: any)
			pstat.frames += 1
			for k = 1, dl.n do
				if dl.kind[k] == cl_particles.KIND_PARTICLE then
					cl_particles.ParticleQuad(client.cl.particles[dl.index[k]], pquad)
					pstat.quads += 1
				end
			end
			pstat.peakqueued = math.max(pstat.peakqueued, dl.n)
		end,
	}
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

	local qcwarnings: { string } = {}
	local generated = (require :: any)("../../game/generated/progs")
	sv_main.vm_setup_opts = {
		install = function(prog: any)
			prog.warning = function(m: string)
				table.insert(qcwarnings, "sv: " .. m)
			end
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
			prog.warning = function(m: string)
				table.insert(qcwarnings, "cl: " .. m)
			end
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
	local cls, cl = client.cls, client.cl
	-- (a listen server: SV_SpawnServer opened the loopback port, Host_Map_f started the local connection)
	t.ok(ctx, cls.state == client.ca_disconnected and cls.connect_trying, "map started the local client's connect")
	local render = require("../../engine/render")
	render.vid.width, render.vid.height = 1024, 768 -- (the platform's window)
	-- the client cvars exist before the configs run (CL_Init inside Host_Init): xonotic-client.cfg's values hold
	t.eq(
		ctx,
		cvar.Cvar_FindVar("cl_movement").integer,
		1,
		"xonotic-client.cfg set cl_movement 1 (no hand-applied cvar)"
	)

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

	-- Xonotic 0.8.6 keeps a player's weapon on its weapon entity (`.entity weaponentities[MAX_WEAPONSLOTS]`, slot 0):
	-- m_weapon / m_switchweapon are Weapon registry entities (m_id, netname); the player's own `weapon` field is
	-- unused (always 0) for players
	local function efield(e: number, name: string): number?
		local o = prvm_edict.FieldOfs(prog, name)
		if o < 0 or e <= 0 then
			return nil
		end
		return buffer.readi32(prog.edictsfields, (e * prog.entityfields + o) * 4)
	end
	local function ffield(e: number, name: string): number?
		local o = prvm_edict.FieldOfs(prog, name)
		if o < 0 or e <= 0 then
			return nil
		end
		return buffer.readf32(prog.edictsfields, (e * prog.entityfields + o) * 4)
	end
	local function sfield(e: number, name: string): string
		local i = efield(e, name)
		return if i and i ~= 0 then prvm_edict.PRVM_GetString(prog, i) else ""
	end
	local function weaponentity(): number
		-- (gmqcc names the fields of the array `weaponentities`, `weaponentities[1]`: slot 0 is the first)
		return efield(ent, "weaponentities") or 0
	end
	local function wepname(w: number?): string
		if not w or w == 0 or (ffield(w, "m_id") or 0) == 0 then
			return "WEP_Null"
		end
		return string.format("%s (m_id %s)", sfield(w, "netname"), tostring(ffield(w, "m_id")))
	end
	local function weapons(): string
		local we = weaponentity()
		return string.format(
			"weapon entity %d: m_weapon %s, m_switchweapon %s, state %s; player weapon field %s; replicated cvar_cl_weaponpriority %q",
			we,
			wepname(efield(we, "m_weapon")),
			wepname(efield(we, "m_switchweapon")),
			tostring(ffield(we, "state")),
			tostring(ff("weapon")),
			sfield(ent, "cvar_cl_weaponpriority")
		)
	end
	print("  before firing: " .. weapons())

	-- M5-PREDICT: the engine's client movement prediction (CL_ClientMovement_Replay) against the server's player.
	-- Xonotic's CSQC predicts the player itself: csqcmodel/cl_player.qc CSQCPlayer_PostUpdate sets
	-- cl_movement_replay 0 (cvar_settemp) whenever the server's player entity arrives, so in the game the engine's
	-- replay returns at its `!cl_movement_replay.integer` test, as in C; and the player is a CSQC entity
	-- (ACTIVE_SHARED), so cl.entities[cl.playerentity].state_current is not updated either. To measure the ported
	-- prediction anyway, after every frame the test runs one extra CL_ClientMovement_Replay as a client one frame
	-- behind would: cl_movement_replay forced to 1, the starting state = the server's player (origin, velocity)
	-- of the previous frame, cls.servermovesequence = the previous frame's ack, so the last move the server ran
	-- (and the newest, still empty slot) is replayed through the engine's C physics; the predicted origin is
	-- compared with the server's origin after the QuakeC physics ran that move. Everything the extra call changes
	-- is restored, so the game does not see it.
	local pstats: { [string]: { n: number, sum: number, max: number, pred: number, maxspeed: number } } = {}
	local porder: { string } = {}
	local prev: any = nil
	local replaycv = cvar.Cvar_FindVar("cl_movement_replay")
	print(
		string.format(
			"  cl_movement %d, cl_movement_replay %d (Xonotic's CSQC set it), cl.playerentity %d",
			cvar.Cvar_FindVar("cl_movement").integer,
			replaycv.integer,
			cl.playerentity
		)
	)
	local function track(phase: string?)
		local so, sv3 = fv("origin"), fv("velocity")
		local now = { origin = so, velocity = sv3, seq = cls.servermovesequence }
		if phase and prev then
			-- save
			local pe = cl.entities[cl.playerentity].state_current
			local saved = {
				origin = table.clone(pe.origin),
				mvel = table.clone(cl.mvelocity[1]),
				seq = cls.servermovesequence,
				rint = replaycv.integer,
				rval = replaycv.value,
				morigin = table.clone(cl.movement_origin),
				mvelocity = table.clone(cl.movement_velocity),
				predicted = cl.movement_predicted,
				replay = cl.movement_replay,
				onground = cl.onground,
				canjump = {} :: { boolean },
			}
			for i = 1, client.CL_MAX_USERCMDS do
				saved.canjump[i] = cl.movecmd[i].canjump
			end
			-- the client one frame behind
			local function set3(d: { number }, s: { number })
				d[1], d[2], d[3] = s[1], s[2], s[3]
			end
			set3(pe.origin, prev.origin)
			set3(cl.mvelocity[1], prev.velocity)
			cls.servermovesequence = prev.seq
			replaycv.integer, replaycv.value = 1, 1
			cl.movement_replay = true
			cl_input.CL_ClientMovement_Replay()
			local mo = cl.movement_origin
			local dx, dy, dz = mo[1] - so[1], mo[2] - so[2], mo[3] - so[3]
			local d = math.sqrt(dx * dx + dy * dy + dz * dz)
			local st = pstats[phase]
			if not st then
				st = { n = 0, sum = 0, max = 0, pred = 0, maxspeed = 0 }
				pstats[phase] = st
				table.insert(porder, phase)
			end
			st.n += 1
			st.sum += d
			st.max = math.max(st.max, d)
			st.maxspeed = math.max(st.maxspeed, math.sqrt(sv3[1] * sv3[1] + sv3[2] * sv3[2] + sv3[3] * sv3[3]))
			if cl.movement_predicted then
				st.pred += 1
			end
			-- restore
			set3(pe.origin, saved.origin)
			set3(cl.mvelocity[1], saved.mvel)
			cls.servermovesequence = saved.seq
			replaycv.integer, replaycv.value = saved.rint, saved.rval
			set3(cl.movement_origin, saved.morigin)
			set3(cl.movement_velocity, saved.mvelocity)
			cl.movement_predicted, cl.movement_replay, cl.onground = saved.predicted, saved.replay, saved.onground
			for i = 1, client.CL_MAX_USERCMDS do
				cl.movecmd[i].canjump = saved.canjump[i]
			end
		end
		prev = now
	end
	track(nil)

	-- forward
	local o0, a0 = fv("origin"), fv("v_angle")
	keys.Key_Event(kfwd, kfwd, true)
	for i = 1, 60 do
		frame()
		track("walking")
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
		track("walking")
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
		track("turning")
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
	print("  after firing: " .. weapons())
	local fired = am1 < am0 or maxne > ne0
	-- (WEP_Null is a registry entity too: a selected weapon has m_id > 0)
	local selected = efield(weaponentity(), "m_weapon") or 0
	t.ok(
		ctx,
		selected ~= 0 and (ffield(selected, "m_id") or 0) > 0,
		"the player has a weapon selected (weapon entity m_weapon): " .. wepname(selected)
	)
	t.ok(
		ctx,
		sfield(ent, "cvar_cl_weaponpriority") ~= "",
		"the client's cl_weaponpriority reached the server (cl_cmd sendcvar -> cmd sentcvar)"
	)
	t.ok(ctx, fired, "the weapon fired: ammo spent or a projectile entity appeared")
	t.ok(ctx, frameerr == nil, "no engine or QC error while firing: " .. tostring(frameerr))
	do
		local st = cl_particles.stats
		local eff: { string } = {}
		local viaeffectinfo = 0
		for name, n in st.effects do
			table.insert(eff, name .. " x" .. n)
			if cl_particles.CL_ParticleEffectIndexForName(name) >= 36 then
				viaeffectinfo += n
			end
		end
		table.sort(eff)
		print(
			string.format(
				"  particles after firing: %d effectinfo infos loaded; effects %s; engine peak %d particles, %d queued at most in a frame, %d quads computed in %d drawn frames; %d decal requests, %d decal splats",
				cl_particles.numparticleeffectinfo,
				table.concat(eff, ", "),
				st.peak,
				pstat.peakqueued,
				pstat.quads,
				pstat.frames,
				st.decalrequests,
				st.decalsplats
			)
		)
		t.ok(
			ctx,
			viaeffectinfo > 0 and st.peak > 0 and pstat.quads > 0,
			"firing spawned particles through effectinfo.txt effects and the backend got their quads"
		)
	end

	-- jump
	track(nil) -- (the firing frames were not tracked: the previous frame's server state is the current one)
	local z0 = fv("origin")[3]
	local maxz, maxvz = z0, -1e9
	keys.Key_Event(kjump, 32, true)
	for _ = 1, 20 do
		frame()
		track("jumping")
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

	-- svc_setangle while playing: the server sends it only when QC sets .fixangle (spawn, teleport, ...); the
	-- client's parse marks cl.fixangle[1] (C cl.fixangle[0]) for the message that carried one
	local setangles, sfx = 0, 0
	for _ = 1, 200 do
		frame()
		track(if sfx < 40 then "landing" else "idle")
		if cl.fixangle[1] then
			setangles += 1
		end
		sfx += 1
	end
	print(string.format("  svc_setangle while playing: %d of %d frames", setangles, sfx))
	t.ok(ctx, setangles <= 2, "svc_setangle is not sent every frame while playing: " .. setangles .. " of 200")

	-- the prediction tolerance: on loopback with one move per frame the server has applied every move but the
	-- newest unacknowledged one, so the predicted origin may lead the server's by at most one frame of movement
	-- (the replay of that move), i.e. speed * frametime; 1 unit is added for the QuakeC physics (SV_PlayerPhysics)
	-- differing from the engine's C re-implementation within that one move
	for _, phase in porder do
		local st = pstats[phase]
		local tol = st.maxspeed * ticrate + 1
		print(
			string.format(
				"  prediction %-8s %3d frames (%3d predicted): predicted vs server origin max %.4f mean %.4f units (tolerance %.2f = max speed %.1f * frametime %.4f + 1)",
				phase,
				st.n,
				st.pred,
				st.max,
				st.sum / st.n,
				tol,
				st.maxspeed,
				ticrate
			)
		)
		t.ok(ctx, st.pred == st.n, `prediction ran (cl.movement_predicted) in every {phase} frame: {st.pred} of {st.n}`)
		t.ok(ctx, st.max <= tol, `predicted origin within one frame of movement while {phase}: max {st.max} > {tol}`)
	end

	-- client-side gibs (Xonotic's TossGib of common/effects/qc/gibs.qc, called in the client QuakeC as a
	-- net_gibsplash does): MOVETYPE_BOUNCE edicts the client QC moves with its own physics (Gib_Draw ->
	-- Movetype_Physics_MatchTicrate -> tracebox / setorigin against the client world) must stay in the world
	local cprog: any = cvar.prvm_prog_list[1]
	local _, tossgib = prvm_edict.PRVM_ED_FindFunction(cprog, "TossGib")
	t.ok(ctx, tossgib ~= nil, "the client QuakeC has TossGib")
	if tossgib then
		local wmin, wmax = cl.worldmodel.normalmins, cl.worldmodel.normalmaxs
		local eye = fv("origin")
		eye[3] += 20
		local G = cprog.globals
		local function setv(ofs: number, v: { number })
			buffer.writef32(G, ofs * 4, v[1])
			buffer.writef32(G, ofs * 4 + 4, v[2])
			buffer.writef32(G, ofs * 4 + 8, v[3])
		end
		local before: { [number]: boolean } = {}
		for e = 1, cprog.num_edicts - 1 do
			before[e] = not cprog.ed_free[e]
		end
		local function cvs(name: string): string
			local v = cvar.Cvar_FindVar(name)
			return if v then v.string.str else "nil"
		end
		print(
			string.format(
				"  gib settings: cl_gibs_ticrate %s, cl_gibs_sloppy %s, cl_gibs_lifetime %s, cl.movevars_gravity %s, world %.0f %.0f %.0f .. %.0f %.0f %.0f",
				cvs("cl_gibs_ticrate"),
				cvs("cl_gibs_sloppy"),
				cvs("cl_gibs_lifetime"),
				tostring(cl.movevars_gravity),
				wmin[1],
				wmin[2],
				wmin[3],
				wmax[1],
				wmax[2],
				wmax[3]
			)
		)
		local NG = 24
		for k = 1, NG do
			local a = k * 2 * math.pi / NG
			local mdl = if k % 3 == 0 then "models/gibs/arm.md3" else "models/gibs/chunk.mdl"
			buffer.writei32(G, 4 * 4, prvm_edict.PRVM_SetTempString(cprog, mdl))
			setv(7, eye) -- safeorg
			setv(10, eye) -- org
			setv(13, { 0, 0, 100 }) -- vconst
			setv(16, { 450 * math.cos(a), 450 * math.sin(a), (k % 5) * 90 - 180 }) -- vrand
			buffer.writef32(G, 19 * 4, 0) -- specnum
			buffer.writef32(G, 22 * 4, if k % 3 == 0 then 0 else 1) -- destroyontouch (chunks)
			buffer.writef32(G, 25 * 4, 1) -- issilent
			prvm_edict.ExecuteProgram(cprog, tossgib, "QC function TossGib is missing")
		end
		local gibs: { number } = {}
		local corg = prvm_edict.FieldOfs(cprog, "origin")
		local cvel = prvm_edict.FieldOfs(cprog, "velocity")
		local ccls = prvm_edict.FieldOfs(cprog, "classname")
		for e = 1, cprog.num_edicts - 1 do
			if
				not cprog.ed_free[e]
				and not before[e]
				and prvm_edict.PRVM_GetString(
						cprog,
						buffer.readi32(cprog.edictsfields, (e * cprog.entityfields + ccls) * 4)
					)
					== "gib"
			then
				table.insert(gibs, e)
			end
		end
		local function cvec(e: number, o: number): { number }
			local b = (e * cprog.entityfields + o) * 4
			return {
				buffer.readf32(cprog.edictsfields, b),
				buffer.readf32(cprog.edictsfields, b + 4),
				buffer.readf32(cprog.edictsfields, b + 8),
			}
		end
		local outside, firstout = 0, nil :: string?
		local firstoute = 0
		local ghist: { [number]: { string } } = {}
		local last: { [number]: { number } } = {}
		for _, e in gibs do
			last[e] = cvec(e, corg)
		end
		local gframes = 0
		for f = 1, 150 do
			frame()
			gframes = f
			for _, e in gibs do
				if not cprog.ed_free[e] and last[e] then
					local o = cvec(e, corg)
					local h = ghist[e] or {}
					ghist[e] = h
					if #h < 40 then
						local v = cvec(e, cvel)
						table.insert(
							h,
							string.format("f%d %.1f %.1f %.1f v %.1f %.1f %.1f", f, o[1], o[2], o[3], v[1], v[2], v[3])
						)
					end
					for k = 1, 3 do
						if o[k] < wmin[k] - 64 or o[k] > wmax[k] + 64 then
							outside += 1
							if not firstout then
								firstoute = e
								firstout = string.format(
									"edict %d frame %d at %.1f %.1f %.1f (before %.1f %.1f %.1f), velocity %s",
									e,
									f,
									o[1],
									o[2],
									o[3],
									last[e][1],
									last[e][2],
									last[e][3],
									table.concat(cvec(e, cvel), " ")
								)
							end
							break
						end
					end
					last[e] = o
				else
					last[e] = nil
				end
			end
		end
		local alive = 0
		for _ in last do
			alive += 1
		end
		print(
			string.format(
				"  %d client gibs tossed at %.1f %.1f %.1f: after %d frames %d left, %d gib-frames outside the world (first: %s)",
				#gibs,
				eye[1],
				eye[2],
				eye[3],
				gframes,
				alive,
				outside,
				tostring(firstout)
			)
		)
		for _, e in { gibs[1] or 0, firstoute } do
			if ghist[e] then
				print(string.format("  gib edict %d path: %s", e, table.concat(ghist[e], " | ")))
			end
		end
		t.ok(ctx, #gibs >= NG, "TossGib spawned the gibs: " .. #gibs)
		t.eq(ctx, outside, 0, "the client gibs stay inside the world bounds (+64): " .. tostring(firstout))
	end

	local shown = 0
	for _, l in conlines do
		if
			(
				string.find(l, "Unknown command", 1, true)
				or string.find(l, "can not", 1, true)
				or string.find(l, "not connected", 1, true)
				or string.find(l, "tried to", 1, true)
				or string.find(l, "rror", 1, true)
			) and shown < 20
		then
			shown += 1
			print("  console: " .. (string.gsub(l, "\n$", "")))
		end
	end
	for k = 1, math.min(#qcwarnings, 5) do
		print("  QC warning: " .. (string.gsub(qcwarnings[k], "\n$", "")))
	end
	t.eq(ctx, #qcwarnings, 0, "no QC warning (VM_Warning / PRVM errors) in server or client QC")
	t.ok(ctx, frameerr == nil, "no engine or QC error in the frames: " .. tostring(frameerr))

	if sndok then
		print(
			string.format(
				"  sound: %d channel starts, %d stops (%d ended), peak %d active voices, %d without asset, %d resyncs",
				sndbackend.stats.starts,
				sndbackend.stats.stops,
				sndbackend.stats.ended,
				sndbackend.stats.peak,
				sndbackend.stats.missing,
				sndbackend.stats.resyncs
			)
		)
		local fired = false
		for _, l in sndlog do
			print("  sound: " .. l)
			if string.find(l, "shotgun_fire", 1, true) then
				fired = true
			end
		end
		t.ok(ctx, fired, "firing the shotgun started weapons/shotgun_fire on a sound channel")
	end
	snd_main.backend = savedbackend
	cl_particles.backend = savedpbackend

	finish()
end
