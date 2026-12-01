--!strict
--[[
	Debug runner (not part of the port): the stormkeep bot match AND the ported client in ONE VM over the loopback
	socket, as tests/integration/cl_signon.test.luau runs them (a DarkPlaces listen server), time-sliced so it runs
	the same under Lune and as a Roblox ModuleScript (Studio stops a script after 10 s without a yield, G-060).
	Extends tools/studio/botmatch/BotMatch.luau's pattern: nothing is required by path, the caller passes

	  env = { engine = function(name) -> module, progs = <game/generated/progs>, csprogs = <game/generated/csprogs>,
	          vfs = <engine/fs.luau Provider>, yield = function() end (Roblox: task.wait), clock = os.clock,
	          map = "stormkeep", bots = 4, seed = 12345?, measure = false?,
	          onHostReady = function(engine)?   -- after Host_Init_Dedicated, before `map` (install platform/render here:
	                                           -- its skin frame hooks must be set before the models load)
	          listen = true?,                  -- load the map's models with the client branches (cls.state != ca_dedicated,
	                                           -- as a listen server does: skin frames); false = as the dedicated test
	          vidwidth = 1920, vidheight = 1080, -- vid.width / height (the platform's VID_Init)
	          updateScreen = "self" | "host" }  -- who calls cl_screen.CL_UpdateScreen after a host frame: "self" while
	                                           -- engine/host.luau Host_Client_Frame does not (it logs it NOT YET PORTED)

	Boot: Host_Init_Dedicated, map + bots, the client part of Host_Init (cls.state = ca_disconnected, CL_Init),
	`connect local:1`, host frames until cls.signon == SIGNONS (the csprogs load, CSQC_Init and the signon run inside
	those frames). Possible yield points (env.yield once more than YIELD_EVERY seconds passed, only while booting):
	file loads, console lines, the lazy chunk loaders of both progs, builtin stubs, the skeletal pose loop of
	model loading, and between signon frames. env.measure records the longest stretches between possible yield
	points (ClientMatch.gaps). Frames (ClientMatch.frame) never yield.
]]
local ClientMatch = {}

ClientMatch.status = "idle"
ClientMatch.frames = 0
ClientMatch.signonframes = 0
ClientMatch.onStatus = nil :: ((string) -> ())?
ClientMatch.lines = {} :: { string }
ClientMatch.qcwarnings = {} :: { string }
ClientMatch.stubs = {} :: { [string]: number }
ClientMatch.yields = 0
ClientMatch.gaps = {} :: { { dt: number, from: string, to: string, phase: string } }
ClientMatch.mods = {} :: { [string]: any }
-- vid size (the Studio harness sets it from the camera's ViewportSize)
ClientMatch.vidwidth = 1920
ClientMatch.vidheight = 1080

local YIELD_EVERY = 0.5
local MAXLINES = 500
local MAXGAPS = 12

local clock: () -> number = os.clock
local yieldfn: () -> () = function() end
local measure = false
local booting = false
local phase = "boot"
local lastyield = 0
local lastpoint = 0
local lastkind, lastarg = "start", nil :: any
local updateScreen = "self"

local function setStatus(s: string)
	ClientMatch.status = s
	local cb = ClientMatch.onStatus
	if cb then
		cb(s)
	end
end

local function label(kind: string, arg: any): string
	if arg == nil then
		return kind
	end
	return kind .. " " .. tostring(arg)
end

local function record(dt: number, kind: string, arg: any)
	local gaps = ClientMatch.gaps
	if #gaps >= MAXGAPS and dt <= gaps[#gaps].dt then
		return
	end
	table.insert(gaps, { dt = dt, from = label(lastkind, lastarg), to = label(kind, arg), phase = phase })
	table.sort(gaps, function(a, b)
		return a.dt > b.dt
	end)
	if #gaps > MAXGAPS then
		table.remove(gaps)
	end
end

-- a possible yield point
local function tick(kind: string, arg: any)
	local now = clock()
	if measure then
		local dt = now - lastpoint
		if dt > 0.05 then
			record(dt, kind, arg)
		end
		lastpoint, lastkind, lastarg = now, kind, arg
	end
	if booting and now - lastyield > YIELD_EVERY and coroutine.isyieldable() then
		yieldfn()
		ClientMatch.yields += 1
		lastyield = clock()
		lastpoint = lastyield
	end
end
ClientMatch.tick = tick

local function resetPoint(kind: string, arg: any)
	lastpoint, lastkind, lastarg = clock(), kind, arg
end

local function wrapProvider(p: any): any
	local load = p.load
	return {
		files = p.files,
		pack = p.pack,
		load = function(vpath: string): string?
			tick("load", vpath)
			local data = load(vpath)
			tick("loaded", vpath)
			return data
		end,
	}
end

-- the lazy chunk loader of a compiled prog: a chunk require is a long, yield-free step on its own
local function wrapAot(prog: any, which: string)
	local inner = prog.aot_load
	if not inner then
		return
	end
	prog.aot_load = function(fnum: number): any
		tick(which .. " aot_load", fnum)
		local fn = inner(fnum)
		tick(which .. " aot_loaded", fnum)
		return fn
	end
end

function ClientMatch.boot(e: any)
	clock = e.clock or os.clock
	yieldfn = e.yield or function() end
	measure = e.measure == true
	updateScreen = e.updateScreen or "self"
	local engine = e.engine
	-- (modules being written by other ports: nil while missing)
	local function opt(name: string): any
		local ok, r = pcall(engine, name)
		return if ok then r else nil
	end
	local m = {
		console = engine("console"),
		fs = engine("fs"),
		host = engine("host"),
		host_cmd = engine("host_cmd"),
		cmd = engine("cmd"),
		cvar = engine("cvar"),
		sv_main = engine("sv_main"),
		server = engine("server"),
		svvm_cmds = engine("svvm_cmds"),
		prvm_edict = engine("prvm_edict"),
		qcrt = engine("_port/qcrt"),
		f32 = engine("_port/f32"),
		client = engine("client"),
		cl_main = engine("cl_main"),
		csprogs = engine("csprogs"),
		clvm_cmds = engine("clvm_cmds"),
		netconn = engine("netconn"),
		lhnet = engine("lhnet"),
		render = opt("render"),
		cl_screen = opt("cl_screen"),
	}
	ClientMatch.mods = m
	-- the skeletal pose loop of model loading (Mod_Alias_CalculateBoundingBox, up to ~12 s for one model under
	-- Lune): model_alias looks the function up in its module table at each call, so wrapping adds a yield point
	local ma = engine("model_alias")
	if not ma.__clientmatch_wrapped then
		ma.__clientmatch_wrapped = true
		local generic = ma.Mod_Skeletal_AnimateVertices_Generic
		ma.Mod_Skeletal_AnimateVertices_Generic = function(...: any)
			tick("Mod_Skeletal_AnimateVertices_Generic")
			generic(...)
		end
	end
	ClientMatch.frames = 0
	ClientMatch.signonframes = 0
	table.clear(ClientMatch.lines)
	table.clear(ClientMatch.qcwarnings)
	table.clear(ClientMatch.stubs)
	table.clear(ClientMatch.gaps)
	ClientMatch.yields = 0
	booting, phase = true, "boot"
	lastyield = clock()
	resetPoint("boot start")

	local lines = ClientMatch.lines
	m.console.sink = function(l: string)
		tick("console", l)
		table.insert(lines, l)
		if #lines > MAXLINES then
			table.remove(lines, 1)
		end
	end

	setStatus("init engine")
	m.fs.SetProvider(wrapProvider(e.vfs))
	m.host.Host_Init_Dedicated({ maxclients = 8 })
	tick("Host_Init_Dedicated done")
	m.server.Clear()
	m.host_cmd.sv_active = false
	m.svvm_cmds.VM_CustomStats_Clear()
	local svs = m.host_cmd.svs :: any
	svs.clients = {}
	if m.render and m.render.vid then
		m.render.vid.width = e.vidwidth or 1920
		m.render.vid.height = e.vidheight or 1080
	end
	if e.onHostReady then
		e.onHostReady(engine)
	end
	if e.listen ~= false then
		-- a listen server loads the map's models with the client running (cls.state != ca_dedicated): the
		-- loaders' skin frame branches (engine/client.luau client.renderer_available, set by platform/render)
		m.cvar.cls_state_dedicated = not m.client.renderer_available
	end

	local progs, csprogs = e.progs, e.csprogs
	local stubs, qcwarnings = ClientMatch.stubs, ClientMatch.qcwarnings
	m.sv_main.vm_setup_opts = {
		onStub = function(n: number, cname: string, _p: any)
			local k = string.format("sv #%d %s", n, cname)
			stubs[k] = (stubs[k] or 0) + 1
			tick("stub", k)
		end,
		install = function(prog: any)
			prog.warning = function(msg: string)
				if #qcwarnings < 20 then
					table.insert(qcwarnings, "sv: " .. msg)
				end
			end
			progs.install(prog, { qcrt = m.qcrt, f32 = m.f32 })
			wrapAot(prog, "sv")
		end,
	}
	m.csprogs.vm_setup_opts = {
		install = function(prog: any)
			prog.warning = function(msg: string)
				if #qcwarnings < 20 then
					table.insert(qcwarnings, "cl: " .. msg)
				end
			end
			tick("csprogs install")
			csprogs.install(prog, { qcrt = m.qcrt, f32 = m.f32 })
			tick("csprogs installed")
			wrapAot(prog, "cl")
		end,
		onStub = function(n: number, cname: string, _prog: any)
			local k = string.format("cl #%d %s", n, cname)
			stubs[k] = (stubs[k] or 0) + 1
			tick("stub", k)
		end,
	}
	m.csprogs.reset_state()
	-- INTERIM (until engine/csprogs.luau shares engine/render.luau's r_refdef / vid, M5-SCENE): one r_refdef for
	-- the client QuakeC and the engine scene path, as gl_rmain.c has one global
	if m.render and m.render.r_refdef and m.csprogs.r_refdef ~= m.render.r_refdef then
		ClientMatch.interimRefdef = true
		m.csprogs.r_refdef = m.render.r_refdef
		m.csprogs.vid = m.render.vid
	end

	local map = e.map or "stormkeep"
	setStatus("map " .. map)
	m.cmd.Cbuf_AddText(
		string.format(
			"sv_random_seed %d\nbot_join_empty 1\nbot_number %d\nskill 5\nminplayers 0\ng_dm 1\ntimelimit_override 0\nfraglimit_override 0\nmap %s\n",
			e.seed or 12345,
			e.bots or 4,
			map
		)
	)
	m.cmd.Cbuf_Execute()
	tick("map done")
	local sv = m.server.sv
	if not sv.active then
		setStatus("map did not start")
		error("ClientMatch: map " .. map .. " did not start (server not active)")
	end

	-- the client part of Host_Init (cl_signon.test.luau's order: CL_Init after the configs)
	setStatus("client init")
	local LOOP = m.lhnet.LHNETADDRESSTYPE_LOOP
	assert(m.netconn.NetConn_OpenServerPort(nil, LOOP, 1, 1), "ClientMatch: server loopback port")
	local cls, cl = m.client.cls, m.client.cl
	cls.state = m.client.ca_disconnected
	m.client.CL_StateChanged()
	m.cl_main.CL_Init()
	tick("CL_Init done")
	-- INTERIM (until engine/cl_main.luau CL_Init does it, M5-SCENE): the renderer / screen parts of Host_Init's
	-- client init (gl_rmain.c Render_Init, palette.c Palette_Init, cl_screen.c CL_Screen_Init) and the engine
	-- scene path's hooks (render.InstallHooks). Skipped once the engine has initialized the screen itself.
	if m.cl_screen and m.render and not m.cl_screen.scr_initialized then
		ClientMatch.interimInit = true
		if m.render.Palette_Init then
			m.render.Palette_Init()
		end
		if m.render.Render_Init then
			m.render.Render_Init()
		end
		m.cl_screen.CL_Screen_Init()
		if m.render.InstallHooks then
			m.render.InstallHooks()
		end
		tick("interim screen init done")
	end
	-- vid_shared.c vid.width / height (the platform's VID_Init / VID_Mode: the init above resets them)
	ClientMatch.vidwidth, ClientMatch.vidheight = e.vidwidth or 1920, e.vidheight or 1080
	if m.render and m.render.vid then
		m.render.vid.width, m.render.vid.height = ClientMatch.vidwidth, ClientMatch.vidheight
	end
	m.cmd.Cbuf_AddText("cl_movement 1\n")
	m.cmd.Cbuf_Execute()

	setStatus("connect local:1")
	m.cmd.Cbuf_AddText("connect local:1\n")
	local ticrate = m.host.cv.sys_ticrate.value
	local n = 0
	while cls.signon < m.client.SIGNONS and n < 600 do
		resetPoint("signon frame", n + 1)
		m.host.Host_Main_Frame(ticrate)
		n += 1
		tick("signon frame end", n)
		if n % 10 == 0 then
			setStatus(string.format("signon %d (frame %d)", cls.signon, n))
		end
	end
	ClientMatch.signonframes = n
	booting, phase = false, "frames"
	if cls.signon < m.client.SIGNONS then
		setStatus("signon stopped at " .. cls.signon)
		error("ClientMatch: the client reached signon " .. cls.signon .. " only")
	end
	if not cl.csqc_loaded then
		error("ClientMatch: csprogs.dat did not load (cl.csqc_loaded false)")
	end
	setStatus("running")
end

-- one host frame (server + client), then the screen update (see env.updateScreen)
function ClientMatch.frame(elapsed: number)
	local m = ClientMatch.mods
	resetPoint("frame start", ClientMatch.frames + 1)
	if m.render and m.render.vid then
		m.render.vid.width, m.render.vid.height = ClientMatch.vidwidth, ClientMatch.vidheight
	end
	m.host.Host_Main_Frame(elapsed)
	if updateScreen == "self" then
		if m.cl_screen and m.cl_screen.CL_UpdateScreen then
			m.cl_screen.CL_UpdateScreen()
		else
			-- (no engine scene path: csprogs.c CL_VM_UpdateView draws through clvm_cmds' renderscene hook)
			m.csprogs.CL_VM_UpdateView(elapsed)
		end
	end
	ClientMatch.frames += 1
	tick("frame end", ClientMatch.frames)
end

return ClientMatch
