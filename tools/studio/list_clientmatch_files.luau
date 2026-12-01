--!strict
-- Lists the game files the one-VM listen match (server + ported client, tools/studio/clientview/ClientMatch.luau)
-- reads, for tools/pk3/pack_runtime.py --also, and measures what the Studio harness needs:
--   lune run tools/studio/list_clientmatch_files.luau [frames=300] [--packed] [--nolist]
-- Boots inside a Lune task with env.yield = task.wait (as on Roblox) and env.measure on: prints the longest
-- stretches between two possible yield points (boot = server boot + csprogs load + signon; frames). platform/render
-- is installed against a fake Roblox (tests/_lib/fakeroblox.luau), so the 3D backend runs on the real scene: its
-- counters (entities, meshes built, animated vertices per frame, backend time) are printed.
-- Writes work/studio/clientmatch_files.txt (every vpath that loaded, sorted, unique) unless --packed or --nolist.
local lfs = require("@lune/fs")
local process = require("@lune/process")
local task = require("@lune/task")
local ClientMatch = require("./clientview/ClientMatch")
local fake = require("../../tests/_lib/fakeroblox")
local render = require("../../platform/render")

local cache: { [string]: any } = {}
local function engine(name: string): any
	local m = cache[name]
	if m == nil then
		m = (require :: any)("../../engine/" .. name)
		cache[name] = m
	end
	return m
end

local frames = 300
local packed = false
local nolist = false
for _, a in process.args do
	if a == "--packed" then
		packed = true
	elseif a == "--nolist" then
		nolist = true
	elseif tonumber(a) then
		frames = tonumber(a) :: number
	end
end

local base: any
if packed then
	base = (require :: any)("../../game/generated/vfs")
else
	base = (require :: any)("../../tests/_lib/vfs_provider")("high")
end
assert(base, "no game data (work/vfs-high or game/generated/vfs)")
local progs = (require :: any)("../../game/generated/progs")
local csprogs = (require :: any)("../../game/generated/csprogs")

local loaded: { [string]: number } = {}
local inner = base.load
local provider = {
	files = base.files,
	pack = base.pack,
	load = function(vpath: string): string?
		local d = inner(vpath)
		if d then
			loaded[vpath] = #d
		end
		return d
	end,
}

engine("prvm_cmds").time = function(): number
	return 1700000000
end

local R = fake.new()
local backend: any = nil
local notported: { string } = {}
local done, err = false, nil :: any
local t0 = os.clock()
task.spawn(function()
	local ok, e = xpcall(function()
		ClientMatch.boot({
			engine = engine,
			progs = progs,
			csprogs = csprogs,
			vfs = provider,
			yield = function()
				task.wait()
			end,
			clock = os.clock,
			map = "stormkeep",
			bots = 4,
			measure = true,
			onHostReady = function(eng: any)
				backend = render.install({
					engine = function(n: string): any
						local okm, mm = pcall(eng, n)
						return if okm then mm else nil
					end,
					roblox = R,
					textures = (require :: any)("../../platform/render/texture_assets"),
					spawn = function(f: () -> ())
						f()
					end,
					clock = os.clock,
					log = function(l: string)
						table.insert(notported, l)
					end,
				})
			end,
		})
		print(
			string.format(
				"boot %.1f s (%d yields, %d signon frames), status %s",
				os.clock() - t0,
				ClientMatch.yields,
				ClientMatch.signonframes,
				ClientMatch.status
			)
		)
		print("longest stretches between possible yield points, boot:")
		for _, g in ClientMatch.gaps do
			print(string.format("  %6.3f s  %s  ->  %s", g.dt, g.from, g.to))
		end
		table.clear(ClientMatch.gaps)
		local ticrate = engine("host").cv.sys_ticrate.value
		-- (debug: how the engine's R_RenderView is reached)
		local rv = { calls = 0, w = -1, h = -1, hook = "?" }
		do
			local rm = engine("render")
			local orig = rm.R_RenderView
			rm.R_RenderView = function(...: any)
				rv.calls += 1
				rv.w, rv.h = rm.r_refdef.view.width, rm.r_refdef.view.height
				return orig(...)
			end
			local h = engine("clvm_cmds").hooks.R_RenderView
			rv.hook = if h == orig then "render.R_RenderView" elseif h then "other" else "nil"
			if h == orig then
				engine("clvm_cmds").hooks.R_RenderView = rm.R_RenderView
			end
		end
		local sc = backend.scene
		local maxanim, sumanim, maxms, summs, maxents = 0, 0, 0, 0, 0
		local lasttotal = sc.counters.AnimatedVerticesTotal
		for f = 1, frames do
			ClientMatch.frame(ticrate)
			local c = sc.counters
			local av = c.AnimatedVerticesTotal - lasttotal
			lasttotal = c.AnimatedVerticesTotal
			sumanim += av
			maxanim = math.max(maxanim, av)
			summs += c.FrameMs
			maxms = math.max(maxms, c.FrameMs)
			maxents = math.max(maxents, c.Entities)
			if f == frames then
				print(
					string.format(
						"render backend after %d frames: RenderViews %d, Entities %d (max %d), MeshesBuilt %d, MeshRebuilds %d, WorldParts %d, MissingTextures %d, PooledParts %d",
						f,
						c.RenderViews,
						c.Entities,
						maxents,
						c.MeshesBuilt,
						c.MeshRebuilds,
						c.WorldParts,
						c.MissingTextures,
						c.PooledParts
					)
				)
				print(
					string.format(
						"  AnimatedVertices per frame: mean %.0f, max %d; backend time per frame (Lune, fake Roblox): mean %.2f ms, max %.2f ms",
						sumanim / f,
						maxanim,
						summs / f,
						maxms
					)
				)
			end
		end
		print(
			string.format(
				"  engine R_RenderView: %d calls (clvm hook %s), view size at the last call %sx%s; vid "
					.. tostring(engine("render").vid.width)
					.. "x"
					.. tostring(engine("render").vid.height)
					.. (
						if engine("csprogs").vid == engine("render").vid then " (shared)" else " (csprogs.vid separate)"
					),
				rv.calls,
				rv.hook,
				tostring(rv.w),
				tostring(rv.h)
			)
		)
		local modes: { [string]: number } = {}
		for _, rec in sc.ents do
			local k = rec.mode
				.. " "
				.. tostring(rec.model.type)
				.. (if rec.model.surfmesh and rec.model.surfmesh.isanimated then " animated" else "")
			modes[k] = (modes[k] or 0) + 1
		end
		for k, v in modes do
			print(string.format("  entities drawn as %s: %d", k, v))
		end
		local cr, rr = engine("csprogs").r_refdef, engine("render").r_refdef
		print(
			string.format(
				"  r_refdef: csprogs %s render (view %sx%s isoverlay %s; csprogs.numentities %d, render.numentities %d), cl.num_entities %d",
				if cr == rr then "==" else "~=",
				tostring(rr.view.width),
				tostring(rr.view.height),
				tostring(rr.view.isoverlay),
				cr.scene.numentities or -1,
				rr.scene.numentities or -1,
				engine("client").cl.num_entities or -1
			)
		)
		print("longest stretches, frames (a frame start / end is a yield point):")
		for _, g in ClientMatch.gaps do
			print(string.format("  %6.3f s  %s  ->  %s", g.dt, g.from, g.to))
		end
	end, debug.traceback)
	done, err = true, if ok then nil else e
end)
while not done do
	task.wait()
end
engine("console").sink = function(l: string)
	print(l)
end
if err then
	print("FAILED: " .. tostring(err))
	for i = math.max(1, #ClientMatch.lines - 30), #ClientMatch.lines do
		print("  console: " .. ClientMatch.lines[i])
	end
	process.exit(1)
end
print(string.format("%d frames done (%.1f s total)", ClientMatch.frames, os.clock() - t0))
for k, v in ClientMatch.qcwarnings do
	if k <= 5 then
		print("  QC warning: " .. v)
	end
end
local stubn = 0
for k, v in ClientMatch.stubs do
	stubn += 1
	if stubn <= 10 then
		print(string.format("  builtin stub hit: %s x%d", k, v))
	end
end
print("backend NOT YET PORTED lines:")
for _, l in notported do
	print("  " .. l)
end

local names: { string } = {}
local total = 0
for n, sz in loaded do
	table.insert(names, n)
	total += sz
end
table.sort(names)
print(string.format("%d files loaded, %.2f MB", #names, total / 1e6))
if not packed and not nolist then
	if not lfs.isDir("work/studio") then
		lfs.writeDir("work/studio")
	end
	lfs.writeFile("work/studio/clientmatch_files.txt", table.concat(names, "\n") .. "\n")
	print("wrote work/studio/clientmatch_files.txt")
end
