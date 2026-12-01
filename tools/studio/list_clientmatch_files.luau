--!strict
-- Lists the game files the one-VM listen match (server + ported client, tools/studio/clientview/ClientMatch.luau)
-- reads, for tools/pk3/pack_runtime.py --also, and measures what the Studio harness needs:
--   lune run tools/studio/list_clientmatch_files.luau [frames=300] [--packed] [--nolist]
--   lune run tools/studio/list_clientmatch_files.luau --heapprobe   (packed provider only: heap before / after
--                                                                    reading every file of the list once)
-- Boots inside a Lune task with env.yield = task.wait (as on Roblox) and env.measure on: prints the longest
-- stretches between two possible yield points. Both backends run on a fake Roblox (tests/_lib/fakeroblox.luau):
-- platform/render (3D: entities by mode, meshes, animated vertices, backend time), platform/render/draw2d (2D
-- primitives and GUI property writes per frame), platform/render/particles (quads / meshes per frame) and
-- platform/sound (a recording fake env: voices started). Also records how each file is used: read through FS_LoadFile
-- (bytes used) or only probed (FS_FileExists / FS_WhichPack), how often, and the Luau heap (gcinfo) at the end of
-- the boot and after the frames.
-- Writes (unless --packed or --nolist): work/studio/clientmatch_files.txt (every vpath the provider returned
-- bytes for), work/studio/clientmatch_reread.txt (vpaths read by FS_LoadFile more than once),
-- work/studio/clientmatch_probed.txt (vpaths only probed, never read).
local lfs = require("@lune/fs")
local process = require("@lune/process")
local task = require("@lune/task")
local ClientMatch = require("./clientview/ClientMatch")
local fake = require("../../tests/_lib/fakeroblox")
local render = require("../../platform/render")
local draw2d = require("../../platform/render/draw2d")
local particlesBackend = require("../../platform/render/particles")
local sound = require("../../platform/sound")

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
local heapprobe = false
for _, a in process.args do
	if a == "--packed" then
		packed = true
	elseif a == "--nolist" then
		nolist = true
	elseif a == "--heapprobe" then
		heapprobe = true
	elseif tonumber(a) then
		frames = tonumber(a) :: number
	end
end

-- (Luau scripts cannot force a collection: the heap includes garbage not collected yet)
local function heapMB(): number
	return gcinfo() / 1024
end

if heapprobe then
	-- the packed provider alone: require it, read every file of the list once, keep nothing
	local h0 = heapMB()
	local vfs = (require :: any)("../../game/generated/vfs")
	local h1 = heapMB()
	local n, bytes = 0, 0
	for line in string.gmatch(lfs.readFile("work/studio/clientmatch_files.txt"), "[^\n]+") do
		local d = vfs.load(line)
		if d then
			n += 1
			bytes += #d
		end
	end
	local h2 = heapMB()
	print(
		string.format(
			"heap probe: %.0f MB before, %.0f MB after requiring game/generated/vfs, %.0f MB after reading %d files (%.1f MB) once",
			h0,
			h1,
			h2,
			n,
			bytes / 1e6
		)
	)
	return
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

-- how each vpath is used: "read" (FS_LoadFile: the bytes are used) or "probe" (FS_FileExists / FS_WhichPack)
local loaded: { [string]: number } = {}
local calls: { [string]: number } = {} -- provider loads that returned bytes (reads + probes)
local reads: { [string]: number } = {}
local probes: { [string]: number } = {}
local how = "read"
local firstread: { [string]: string } = {} -- extension -> traceback of the first read (.ogg: who reads sounds)
local inner = base.load
local provider = {
	files = base.files,
	pack = base.pack,
	load = function(vpath: string): string?
		local d = inner(vpath)
		if d then
			loaded[vpath] = #d
			calls[vpath] = (calls[vpath] or 0) + 1
			if how == "read" then
				reads[vpath] = (reads[vpath] or 0) + 1
				local ext = string.match(vpath, "%.(%w+)$") or ""
				if ext == "ogg" and not firstread[ext] then
					firstread[ext] = vpath .. "\n" .. debug.traceback()
				end
			else
				probes[vpath] = (probes[vpath] or 0) + 1
			end
		end
		return d
	end,
}
do
	local fs = engine("fs")
	local exists, which = fs.FS_FileExists, fs.FS_WhichPack
	fs.FS_FileExists = function(p: string): boolean
		local old = how
		how = "probe"
		local r = exists(p)
		how = old
		return r
	end
	fs.FS_WhichPack = function(p: string): string?
		local old = how
		how = "probe"
		local r = which(p)
		how = old
		return r
	end
end

engine("prvm_cmds").time = function(): number
	return 1700000000
end

local R = fake.new()
-- (the shared fake EditableMesh has no SetColorAlpha: platform/render/particles sets vertex colour alphas)
do
	local create = R.AssetService.CreateEditableMesh
	R.AssetService.CreateEditableMesh = function(self: any): any
		local m = create(self)
		if m and m.SetColorAlpha == nil then
			m.SetColorAlpha = function(_m: any, _id: number, _a: number) end
		end
		return m
	end
end
local textures = (require :: any)("../../platform/render/texture_assets")
local backend: any = nil
local renderer2d: any = nil
local particleBackend: any = nil
local soundBackend: any = nil
local notported: { string } = {}
local done, err = false, nil :: any
local t0 = os.clock()
local heapboot, heapend = 0, 0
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
			updateScreen = "host",
			installBackends = function(eng: any)
				backend = render.install({
					engine = function(n: string): any
						local okm, mm = pcall(eng, n)
						return if okm then mm else nil
					end,
					roblox = R,
					textures = textures,
					spawn = function(f: () -> ())
						f()
					end,
					clock = os.clock,
					log = function(l: string)
						table.insert(notported, l)
					end,
				})
				-- platform/render/particles (after platform/render: it clears XonoticScene)
				particleBackend = particlesBackend.install({
					engine = function(n: string): any
						local okm, mm = pcall(eng, n)
						return if okm then mm else nil
					end,
					roblox = R,
					textures = textures,
					spawn = function(f: () -> ())
						f()
					end,
					clock = os.clock,
					log = function(l: string)
						table.insert(notported, "particles: " .. l)
					end,
				})
				-- platform/sound over a fake Audio API (Instance-like records)
				local function fakeinst(className: string): any
					local o: any = { ClassName = className, TimePosition = 0, IsReady = true }
					function o.Play(_self: any) end
					function o.Stop(_self: any) end
					return o
				end
				soundBackend = sound.install({
					soundinfo = (require :: any)("../../game/generated/soundinfo"),
					assets = require("../../platform/sound/audio_assets") :: any,
					new = fakeinst,
					parent = {},
					now = os.clock,
					range = function(a: number, b: number): any
						return { Min = a, Max = b }
					end,
					layout = { Mono = "Mono", Stereo = "Stereo" },
					wire = function(src: any, sp: string, dst: any, dp: string): any
						return { SourceInstance = src, SourceName = sp, TargetInstance = dst, TargetName = dp }
					end,
				})
				local canvas = R.Instance.new("Frame")
				renderer2d = draw2d.install({
					root = canvas,
					new = R.Instance.new,
					viewport = function(): (number, number)
						return ClientMatch.vidwidth, ClientMatch.vidheight
					end,
					udim2 = function(xs: number, xo: number, ys: number, yo: number): any
						return { xs = xs, xo = xo, ys = ys, yo = yo }
					end,
					vector2 = function(x: number, y: number): any
						return { X = x, Y = y }
					end,
					color3 = function(r: number, g: number, b: number): any
						return { R = r, G = g, B = b }
					end,
					imageId = function(tex: any): string?
						local id = textures[tex.name]
						return if id then "rbxassetid://" .. tostring(id) else nil
					end,
					picsizes = (require :: any)("../../game/generated/picsizes"),
					fonts = (require :: any)("../../game/generated/fonts"),
					font = "fake font",
					log = function(l: string)
						table.insert(notported, "2D: " .. l)
					end,
				})
			end,
		})
		heapboot = heapMB()
		print(
			string.format(
				"boot %.1f s (%d yields, %d signon frames), status %s; Luau heap at boot end %.0f MB",
				os.clock() - t0,
				ClientMatch.yields,
				ClientMatch.signonframes,
				ClientMatch.status,
				heapboot
			)
		)
		print("longest stretches between possible yield points, boot:")
		for _, g in ClientMatch.gaps do
			print(string.format("  %6.3f s  %s  ->  %s", g.dt, g.from, g.to))
		end
		table.clear(ClientMatch.gaps)
		local ticrate = engine("host").cv.sys_ticrate.value
		local vid0 = engine("render").vid
		print(string.format("  render.vid before the first frame: %dx%d", vid0.width, vid0.height))
		local sc = backend.scene
		local gl_draw = engine("gl_draw")
		local st0 = table.clone(gl_draw.stats)
		local writes0 = renderer2d.writes
		local views0 = sc.counters.RenderViews
		local maxanim, sumanim, maxms, summs, maxents = 0, 0, 0, 0, 0
		local pquads, pmax, pms, pmsmax = 0, 0, 0, 0
		local lasttotal = sc.counters.AnimatedVerticesTotal
		local lastviews = views0
		local viewsmin, viewsmax = math.huge, 0
		for _ = 1, frames do
			ClientMatch.frame(ticrate)
			local c = sc.counters
			local av = c.AnimatedVerticesTotal - lasttotal
			lasttotal = c.AnimatedVerticesTotal
			sumanim += av
			maxanim = math.max(maxanim, av)
			summs += c.FrameMs
			maxms = math.max(maxms, c.FrameMs)
			maxents = math.max(maxents, c.Entities)
			local v = c.RenderViews - lastviews
			lastviews = c.RenderViews
			viewsmin, viewsmax = math.min(viewsmin, v), math.max(viewsmax, v)
			local pc = particleBackend.counters
			pquads += pc.ParticleQuads
			pmax = math.max(pmax, pc.ParticlesAlive)
			pms += pc.ParticleFrameMs
			pmsmax = math.max(pmsmax, pc.ParticleFrameMs)
		end
		local pstats = engine("cl_particles").stats
		local eff: { string } = {}
		for name, n in pstats.effects do
			table.insert(eff, name .. " x" .. n)
		end
		table.sort(eff)
		print(
			string.format(
				"particles: %.1f quads per frame, peak %d alive (engine peak %d), %d meshes, backend %.2f ms mean / %.2f ms max; %d decal requests; effects: %s",
				pquads / frames,
				pmax,
				pstats.peak,
				particleBackend.counters.ParticleMeshes,
				pms / frames,
				pmsmax,
				pstats.decalrequests,
				table.concat(eff, ", ")
			)
		)
		print(
			string.format(
				"sound: %d channel starts, %d stops, peak %d active voices, %d without asset",
				soundBackend.stats.starts,
				soundBackend.stats.stops,
				soundBackend.stats.peak,
				soundBackend.stats.missing
			)
		)
		heapend = heapMB()
		local c = sc.counters
		print(
			string.format(
				"3D backend after %d frames: R_RenderView %d calls (%.2f per frame, min %d, max %d), Entities %d (max %d), SceneEntities %d, MeshesBuilt %d, MeshRebuilds %d, WorldParts %d, MissingTextures %d, PooledParts %d, MeshBudgetFailures %d",
				frames,
				c.RenderViews - views0,
				(c.RenderViews - views0) / frames,
				viewsmin,
				viewsmax,
				c.Entities,
				maxents,
				c.SceneEntities,
				c.MeshesBuilt,
				c.MeshRebuilds,
				c.WorldParts,
				c.MissingTextures,
				c.PooledParts,
				c.MeshBudgetFailures
			)
		)
		print(
			string.format(
				"  AnimatedVertices per frame: mean %.0f, max %d; 3D backend time per R_RenderView (Lune, fake Roblox): mean %.2f ms, max %.2f ms",
				sumanim / frames,
				maxanim,
				summs / frames,
				maxms
			)
		)
		local modes: { [string]: number } = {}
		for _, rec in sc.ents do
			local k = rec.mode
				.. " "
				.. tostring(rec.model.type)
				.. (if rec.model.surfmesh and rec.model.surfmesh.isanimated then " (animated model)" else "")
			modes[k] = (modes[k] or 0) + 1
		end
		for k, v in modes do
			print(string.format("  entities drawn as %s: %d", k, v))
		end
		-- skin frames of the loaded models (the listen server's models load with the client branches)
		local withsf, without = 0, 0
		for _, m in engine("client").cl.model_precache do
			if type(m) == "table" and m.data_textures and m.type == "mod_alias" then
				local t = m.data_textures[1]
				if t and t.currentskinframe then
					withsf += 1
				else
					without += 1
				end
			end
		end
		print(string.format("  alias models with skin frames: %d, without: %d", withsf, without))
		-- the local player's models in r_refdef.scene: RENDER_VIEWMODEL (4) = the first-person weapon,
		-- RENDER_EXTERIORMODEL (8) = the player's own body (hidden in first person by the renderimask)
		local rs = engine("render").r_refdef.scene
		for i = 1, rs.numentities do
			local ent = rs.entities[i]
			local fl = ent.flags or 0
			if bit32.band(fl, 12) ~= 0 then
				print(
					string.format(
						"  scene entity %d: %s flags %d (%s%s), drawn: %s, record mode %s",
						i,
						tostring(ent.model and ent.model.name),
						fl,
						if bit32.band(fl, 4) ~= 0 then "VIEWMODEL " else "",
						if bit32.band(fl, 8) ~= 0 then "EXTERIORMODEL" else "",
						tostring(sc.ents[ent] ~= nil),
						tostring(sc.ents[ent] and sc.ents[ent].mode)
					)
				)
			end
		end
		local st = gl_draw.stats
		local function per(k: string): number
			return (st[k] - st0[k]) / frames
		end
		print(
			string.format(
				"2D per frame: pics %.1f, rotpics %.1f, glyphs %.1f, oldglyphs %.1f, fills %.1f, lines %.1f, strings %.1f; draw2d property writes %.1f",
				per("pics"),
				per("rotpics"),
				per("glyphs"),
				per("oldglyphs"),
				per("fills"),
				per("lines"),
				per("strings"),
				(renderer2d.writes - writes0) / frames
			)
		)
		print(
			string.format(
				"Luau heap: %.0f MB at boot end, %.0f MB after %d frames (gcinfo, uncollected garbage included)",
				heapboot,
				heapend,
				frames
			)
		)
		print("longest stretches, frames (a frame start / end is a yield point):")
		for i, g in ClientMatch.gaps do
			if i <= 5 then
				print(string.format("  %6.3f s  %s  ->  %s", g.dt, g.from, g.to))
			end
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
for k, v in ClientMatch.stubs do
	print(string.format("  builtin stub hit: %s x%d", k, v))
end
print("backend notices:")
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
local reread: { string } = {}
local probedonly: { string } = {}
local probebytes, rereadbytes = 0, 0
for _, n in names do
	if (reads[n] or 0) > 1 then
		table.insert(reread, n)
		rereadbytes += loaded[n]
	end
	if (reads[n] or 0) == 0 then
		table.insert(probedonly, n)
		probebytes += loaded[n]
	end
end
local byext: { [string]: { number } } = {}
for _, n in probedonly do
	local ext = string.match(n, "%.(%w+)$") or "?"
	local b = byext[ext] or { 0, 0 }
	byext[ext] = b
	b[1] += 1
	b[2] += loaded[n]
end
print(string.format("%d files returned bytes, %.2f MB", #names, total / 1e6))
print(string.format("  read more than once by FS_LoadFile: %d files, %.2f MB", #reread, rereadbytes / 1e6))
print(
	string.format(
		"  only probed (FS_FileExists / FS_WhichPack), never read: %d files, %.2f MB",
		#probedonly,
		probebytes / 1e6
	)
)
for ext, b in byext do
	print(string.format("    .%s: %d files, %.2f MB", ext, b[1], b[2] / 1e6))
end
local ogg = firstread.ogg
print("first .ogg read through FS_LoadFile: " .. (if ogg then "\n" .. ogg else "none"))
if not packed and not nolist then
	if not lfs.isDir("work/studio") then
		lfs.writeDir("work/studio")
	end
	lfs.writeFile("work/studio/clientmatch_files.txt", table.concat(names, "\n") .. "\n")
	lfs.writeFile("work/studio/clientmatch_reread.txt", table.concat(reread, "\n") .. "\n")
	lfs.writeFile("work/studio/clientmatch_probed.txt", table.concat(probedonly, "\n") .. "\n")
	local rl: { string } = {}
	for _, n in names do
		table.insert(rl, n .. "\t" .. tostring(calls[n]))
	end
	lfs.writeFile("work/studio/clientmatch_reads.txt", table.concat(rl, "\n") .. "\n")
	print(
		"wrote work/studio/clientmatch_files.txt, clientmatch_reread.txt, clientmatch_probed.txt, clientmatch_reads.txt"
	)
end
