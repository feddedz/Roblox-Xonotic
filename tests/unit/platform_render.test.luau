--!strict
-- M5-RENDER: platform/render (the Roblox 3D backend) under Lune with a fake Roblox (tests/_lib/fakeroblox):
-- Quake -> Roblox conversion of entity / camera matrices and fov, texture name resolution in image.c's order,
-- mesh batching and chunking on the fixture models (and on stormkeep when work/vfs-high exists), entity change
-- detection (same pose -> no rewrite, changed pose -> that entity only, still pose -> shared mesh), shared static
-- meshes, and the RENDER_* visibility rules of R_View_UpdateEntityVisible.
local t = require("../_lib/t")
local fake = require("../_lib/fakeroblox")
local lfs = require("@lune/fs")
local collision = require("../../engine/collision")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local defs = require("../../engine/_port/sv_init_defs")
local fs = require("../../engine/fs")
local matrixlib = require("../../engine/matrixlib")
local model_shared = require("../../engine/model_shared")
local model_alias = require("../../engine/model_alias")
local model_brush = require("../../engine/model_brush")
local model_sprite = require("../../engine/model_sprite")
local render = require("../../platform/render")

local coords = render.coords
local skins = render.skins
local meshdata = render.meshdata
local scene = render.scene

local function close(a: number, b: number): boolean
	return math.abs(a - b) < 1e-6
end

-- a matrix4x4_t from forward / left / up columns and an origin
local function mat(f: { number }, l: { number }, u: { number }, o: { number }): any
	local m = matrixlib.new()
	for r = 1, 3 do
		m.m[r][1], m.m[r][2], m.m[r][3], m.m[r][4] = f[r], l[r], u[r], o[r]
	end
	m.m[4][4] = 1
	return m
end

local function testCoords(ctx: t.Ctx)
	local S = coords.SCALE
	-- yaw 90: forward = +y (north), left = -x, up = +z
	local f = coords.entityFrame(mat({ 0, 1, 0 }, { -1, 0, 0 }, { 0, 0, 1 }, { 10, 20, 30 }))
	t.ok(ctx, close(f.px, 10 * S) and close(f.py, 30 * S) and close(f.pz, -20 * S), "entity origin -> (x, z, -y) studs")
	t.ok(ctx, close(f.xx, 0) and close(f.xy, 0) and close(f.xz, -1), "entity X column = P(forward)")
	t.ok(ctx, close(f.yx, 0) and close(f.yy, 1) and close(f.yz, 0), "entity Y column = P(up)")
	t.ok(ctx, close(f.zx, 1) and close(f.zy, 0) and close(f.zz, 0), "entity Z column = -P(left)")
	-- right-handed: X x Y = Z
	local cx = f.xy * f.yz - f.xz * f.yy
	local cy = f.xz * f.yx - f.xx * f.yz
	local cz = f.xx * f.yy - f.xy * f.yx
	t.ok(ctx, close(cx, f.zx) and close(cy, f.zy) and close(cz, f.zz), "entity frame is a proper rotation")
	t.ok(ctx, close(f.scale, 1), "scale 1")
	local f2 = coords.entityFrame(mat({ 2, 0, 0 }, { 0, 2, 0 }, { 0, 0, 2 }, { 0, 0, 0 }))
	t.ok(ctx, close(f2.scale, 2) and close(f2.xx, 1), "scaled matrix: scale 2, unit axes")
	-- camera: identity view at (100, 0, 50): looks along Quake +x = Roblox +x
	local c = coords.cameraFrame(mat({ 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, { 100, 0, 50 }))
	t.ok(ctx, close(-c.zx, 1) and close(-c.zy, 0) and close(-c.zz, 0), "camera LookVector (-Z) = P(forward)")
	t.ok(ctx, close(c.xx, 0) and close(c.xy, 0) and close(c.xz, 1), "camera right = P(-left)")
	t.ok(ctx, close(c.yy, 1), "camera up = P(up)")
	t.ok(ctx, close(c.px, 100 * S) and close(c.py, 50 * S), "camera position")
	local fov, cl = coords.fieldOfView(1)
	t.ok(ctx, close(fov, 90) and not cl, "frustum_y 1 -> 90 degrees vertical")
	fov = coords.fieldOfView(math.tan(math.rad(73.74 / 2)))
	t.ok(ctx, math.abs(fov - 73.74) < 1e-6, "frustum_y = tan(fov/2) round trip")
	fov, cl = coords.fieldOfView(math.tan(math.rad(75)))
	t.ok(ctx, fov == 120 and cl, "fov 150 clamped to 120 (G-006)")
	t.eq(ctx, (coords.fieldOfView(0)), 90, "zeroed view -> 90")
end

local function testSkins(ctx: t.Ctx)
	local c = skins.candidates("textures/a/b.tga")
	t.eq(
		ctx,
		table.concat(c, " "),
		"textures/a/b.tga textures/a/b.png textures/a/b.jpg textures/a/b.pcx textures/a/b.wal",
		"textures/ list"
	)
	c = skins.candidates("models/x/y")
	t.eq(ctx, table.concat(c, " "), "models/x/y.tga models/x/y.png models/x/y.jpg models/x/y.pcx", "other list")
	c = skins.candidates("foo*1")
	t.eq(ctx, c[1], "override/foo#1.tga", "no path: override/ first, * -> #")
	t.eq(ctx, c[4], "textures/foo#1.tga", "no path: textures/ next")
	t.eq(ctx, #c, 10, "no path: 10 names")
	t.eq(ctx, skins.stripImageExtension("a/b.c/d.jpg"), "a/b.c/d", "strip .jpg")
	t.eq(ctx, skins.stripImageExtension("a/b.blend"), "a/b.blend", "keep .blend")
	local tex = {
		["models/m/s.jpg"] = 1,
		["models/m/s.tga"] = 2,
		["models/m/s_norm.png"] = 3,
		["models/m/s_glow.tga"] = 4,
		["models/m/s_gloss.tga"] = 5,
		["models/m/t.jpg"] = 6,
		["models/m/t_alpha.jpg"] = 7,
	}
	local np = {}
	local st = skins.new(tex, function(w: string)
		table.insert(np, w)
	end)
	local sf = skins.LoadExternal(st, "models/m/s.jpg", 1, false) :: any
	t.ok(ctx, sf ~= nil and sf.base == 2 and sf.vpath == "models/m/s.tga", "tga before jpg")
	t.ok(ctx, sf.nmap and sf.nmap.id == 3 and sf.glow.id == 4 and sf.gloss.id == 5, "companions _norm _glow _gloss")
	t.ok(ctx, sf.pants == nil and sf.shirt == nil, "no _pants / _shirt")
	t.ok(ctx, skins.LoadExternal(st, "models/m/s", 1, false) == sf, "same basename -> same skin frame")
	local s2 = skins.LoadExternal(st, "models/m/t", 1, false) :: any
	t.ok(ctx, s2.hasalpha, "jpg with _alpha companion: hasalpha")
	t.eq(ctx, skins.LoadExternal(st, "models/m/none", 0, false), nil, "no image -> nil")
	t.eq(ctx, st.nmissing, 1, "missing counted")
	t.ok(ctx, skins.FindNextByName(st, nil, "models/m/s.tga") == sf, "FindNextByName")
	t.eq(ctx, skins.FindNextByName(st, sf, "models/m/s"), nil, "FindNextByName after the last")
	t.eq(ctx, #np, 0, "nothing logged as not ported")
	local miss = skins.LoadMissing(st)
	t.ok(ctx, miss.missing and miss.base == nil and miss.basename == "missing", "LoadMissing")
	t.ok(ctx, s2.base == 6 and not s2.merged, "no merged upload: the plain jpg id")
	-- M1-TEX-ALPHA: synthetic texture_merged table (merged RGBA ids + hasalpha of the merged pixels)
	local mtex = {
		["models/m/a.jpg"] = 21,
		["models/m/a_alpha.jpg"] = 22,
		["models/m/b.jpg"] = 23,
		["models/m/b_alpha.jpg"] = 24,
		["models/m/c.jpg"] = 25,
		["models/m/c_alpha.jpg"] = 26,
	}
	local merged = {
		ids = { ["models/m/a.jpg"] = 900 },
		hasalpha = { ["models/m/a.jpg"] = true, ["models/m/b.jpg"] = true, ["models/m/c.jpg"] = false },
	}
	local ms = skins.new(mtex, function(_w: string) end, merged)
	local ma = skins.LoadExternal(ms, "models/m/a", 1, false) :: any
	t.ok(ctx, ma.base == 900 and ma.merged and ma.hasalpha and ma.vpath == "models/m/a.jpg", "merged id preferred")
	t.eq(ctx, (skins.textureImage(ms, { currentskinframe = ma }, 0)), 900, "textureImage gives the merged id")
	local mb = skins.LoadExternal(ms, "models/m/b", 1, false) :: any
	t.ok(ctx, mb.base == 23 and not mb.merged and mb.hasalpha, "not uploaded yet: plain id, hasalpha from the table")
	local mc = skins.LoadExternal(ms, "models/m/c", 1, false) :: any
	t.ok(ctx, mc.base == 25 and not mc.hasalpha, "companion ignored / all 255: hasalpha false")
	local ms2 = skins.new(mtex, function(_w: string) end, merged)
	local na = skins.LoadExternal(ms2, "models/m/a", 0, false) :: any
	t.ok(ctx, na.base == 21 and not na.merged and not na.hasalpha, "no TEXF_ALPHA: C drops alpha, plain id")
	local empty = skins.new(mtex, function(_w: string) end, { ids = {}, hasalpha = {} })
	local ea = skins.LoadExternal(empty, "models/m/c", 1, false) :: any
	t.ok(ctx, ea.base == 25 and ea.hasalpha, "empty table: old behaviour (companion exists -> hasalpha)")
	local gen = skins.loadMerged()
	t.ok(ctx, type(gen.ids) == "table" and type(gen.hasalpha) == "table", "generated texture_merged loads")
	t.eq(ctx, gen.hasalpha["particles/particlefont.jpg"], true, "generated table: particle font has alpha")
	-- animated material pass: LoopingFrameNumberFromDouble(shadertime * framerate, numframes)
	local f1, f2 = { base = 11, basename = "a" }, { base = 12, basename = "b" }
	local anim = { materialshaderpass = { numframes = 2, framerate = 2, skinframes = { f1, f2 } } }
	t.eq(ctx, (skins.textureImage(st, anim, 0.2)), 11, "animmap frame 0")
	t.eq(ctx, (skins.textureImage(st, anim, 0.6)), 12, "animmap frame 1")
	t.eq(ctx, (skins.textureImage(st, anim, 1.1)), 11, "animmap loops")
	-- a texture without skin frames (dedicated load): resolved by its name (no shader lookup)
	t.eq(ctx, (skins.textureImage(st, { name = "models/m/s" }, 0)), 2, "fallback by texture name")
	t.ok(
		ctx,
		skins.drawnInBasePass(0x40) and not skins.drawnInBasePass(0x80) and not skins.drawnInBasePass(0x240),
		"WALL drawn, SKY / NODRAW not"
	)
end

local function testVisibility(ctx: t.Ctx)
	local mask = scene.renderimask({})
	local ext = { model = {}, flags = 8 }
	local vm = { model = {}, flags = 4 }
	local plain = { model = {}, flags = 0 }
	t.ok(ctx, not scene.entityVisible(ext, mask), "first person: RENDER_EXTERIORMODEL hidden")
	t.ok(ctx, scene.entityVisible(vm, mask), "first person: RENDER_VIEWMODEL drawn")
	t.ok(ctx, scene.entityVisible(plain, mask), "plain entity drawn")
	mask = scene.renderimask({ chase_active = 1 })
	t.ok(
		ctx,
		scene.entityVisible(ext, mask) and not scene.entityVisible(vm, mask),
		"chase_active: exterior drawn, viewmodel hidden"
	)
	mask = scene.renderimask({ r_drawviewmodel = 0 })
	t.ok(ctx, not scene.entityVisible(vm, mask), "r_drawviewmodel 0 hides the viewmodel")
	mask = scene.renderimask({ chase_active = 1, r_drawexteriormodel = 0 })
	t.ok(ctx, not scene.entityVisible(ext, mask), "r_drawexteriormodel 0 hides the exterior model")
	t.ok(ctx, not scene.entityVisible({ flags = 0 }, 0), "no model: not drawn")
end

-- the fixture directory as the file system (as tests/unit/model_alias_ref.test.luau)
local function fixtureProvider(root: string): any
	local files: { string } = {}
	local known: { [string]: boolean } = {}
	local function walk(dir: string, rel: string)
		for _, name in lfs.readDir(dir) do
			local p = dir .. "/" .. name
			local r = if rel == "" then name else rel .. "/" .. name
			if lfs.isDir(p) then
				walk(p, r)
			else
				table.insert(files, r)
				known[r] = true
			end
		end
	end
	walk(string.sub(root, 1, -2), "")
	return {
		files = files,
		load = function(p: string): string?
			return if known[p] then lfs.readFile(root .. p) else nil
		end,
		pack = function(p: string): string?
			return if known[p] then "fixtures.pk3" else nil
		end,
	}
end

local function newEnt(model: any, origin: { number }): any
	local e = {
		model = model,
		matrix = mat({ 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, origin),
		frameblend = model_alias.newframeblend(),
		skeleton = nil,
		skinnum = 0,
		alpha = 1,
		colormod = { 1, 1, 1 },
		flags = 0,
		shadertime = 0,
		scale = 1,
	}
	e.frameblend[1].lerp = 1
	return e
end

local function refdef(ents: { any }): any
	return {
		view = {
			matrix = mat({ 1, 0, 0 }, { 0, 1, 0 }, { 0, 0, 1 }, { 0, 0, 0 }),
			frustum_x = 1,
			frustum_y = 0.75,
		},
		scene = { entities = ents, numentities = #ents, worldmodel = nil, time = 0 },
	}
end

local function testModels(ctx: t.Ctx)
	local R = fake.new()
	local logged: { string } = {}
	local textures = {
		["models/tv/skin_b.tga"] = 101,
		["models/tv/blue.tga"] = 102,
	}
	local mods: { [string]: any } = {
		model_shared = model_shared,
		model_sprite = model_sprite,
		cvar = cvar,
	}
	fs.SetProvider(fixtureProvider("tests/fixtures/models/"))
	cvar.reset()
	for _, d in defs do
		if d[1] == "cvar" then
			cvar.Cvar_RegisterVariable(cvar.static(d[3], d[4], d[5], d[6]))
		end
	end
	local saved = {
		le = model_shared.R_SkinFrame_LoadExternal,
		lm = model_shared.R_SkinFrame_LoadMissing,
		gc = model_shared.R_GetCubemap,
		bgra = model_sprite.R_SkinFrame_LoadInternalBGRA,
	}
	local backend = render.install({
		engine = function(name: string): any
			return mods[name]
		end,
		roblox = R,
		textures = textures,
		spawn = function(f: () -> ())
			f()
		end,
		clock = os.clock,
		log = function(l: string)
			table.insert(logged, l)
		end,
	})
	-- the loaders' client branches (cls.state != ca_dedicated): skin frames through the backend
	cvar.cls_state_dedicated = false
	collision.Collision_Init()
	local oldsink = console.sink
	console.sink = function(_l: string) end
	local ok, err = pcall(function()
		model_shared.Mod_FreeQ3Shaders()
		model_shared.Mod_Init()
		local md3 = model_shared.Mod_ForName("models/tv/c.md3", true, false, nil)
		local iqm = model_shared.Mod_ForName("models/tv/a.iqm", true, false, nil)
		local dpm = model_shared.Mod_ForName("models/tv/d.dpm", true, false, nil)
		for _, m in { md3, iqm, dpm } do
			-- batches: every surface, triangles equal the surfaces' totals, indices inside the surface's vertices
			local batches = meshdata.aliasBatches(m)
			local want, got = 0, 0
			for i = 1, m.num_surfaces do
				want += m.data_surfaces[i].num_triangles
			end
			local inside = true
			for _, b in batches do
				for _, ch in meshdata.chunks(m, b.surfaces) do
					got += ch.ntris
					local s = b.surfaces[1]
					for _, v in ch.verts do
						if v < s.num_firstvertex or v >= s.num_firstvertex + s.num_vertices then
							inside = false
						end
					end
				end
			end
			t.eq(ctx, got, want, m.name .. ": chunk triangles = surface triangles")
			t.ok(ctx, inside, m.name .. ": element3i indices are absolute and inside the surface")
			-- tiny limits: still every triangle, every chunk within them
			local small, within = 0, true
			for _, b in batches do
				for _, ch in meshdata.chunks(m, b.surfaces, 7, 3) do
					small += ch.ntris
					if #ch.verts > 7 or ch.ntris > 3 then
						within = false
					end
				end
			end
			t.eq(ctx, small, want, m.name .. ": small chunks keep every triangle")
			t.ok(ctx, within, m.name .. ": small chunks within the limits")
		end
		-- skin frames came through the backend: the md3's torso shader names models/tv/skin_b.tga
		local found = false
		for _, tex in md3.data_textures do
			local id = skins.textureImage(backend.skins, tex, 0)
			if id == 101 then
				found = true
			end
		end
		t.ok(ctx, found, "c.md3: a texture resolves to models/tv/skin_b.tga's image (skin frame from the backend)")

		-- static model shared: two entities, one mesh build
		local sc = backend.scene
		local biqm = model_shared.Mod_ForName("models/tv/b.iqm", true, false, nil)
		local static, anim = nil, nil
		-- every fixture model animates: b.iqm is drawn as with mod_alias_force_animated 0 (what the loaders set
		-- from that cvar), which makes it a static model
		biqm.surfmesh.isanimated = false
		for _, m in { md3, iqm, dpm, biqm } do
			if m.surfmesh.isanimated then
				anim = anim or m
			else
				static = static or m
			end
		end
		print(
			string.format(
				"  static model: %s, animated model: %s",
				tostring(static and static.name),
				tostring(anim and anim.name)
			)
		)
		t.ok(ctx, anim ~= nil, "a fixture model is animated")
		t.ok(ctx, static ~= nil, "a fixture model has no vertex animation (the static path is tested)")
		local nchunks = function(m: any): number
			local n = 0
			for _, b in meshdata.aliasBatches(m) do
				n += #meshdata.chunks(m, b.surfaces)
			end
			return n
		end
		if static then
			local e1, e2 = newEnt(static, { 0, 0, 0 }), newEnt(static, { 64, 0, 0 })
			local before = sc.counters.MeshesBuilt
			backend.R_RenderView(refdef({ e1, e2 }))
			t.eq(
				ctx,
				sc.counters.MeshesBuilt - before,
				nchunks(static),
				"static model: one mesh per chunk for 2 entities"
			)
			t.eq(ctx, R.counts.meshparts, 2 * nchunks(static), "static model: one MeshPart per entity and chunk")
			local p = scene.entityRecord(sc, e2).pieces[1].part
			t.ok(
				ctx,
				p
					and close(
						p.CFrame.Position.X - scene.entityRecord(sc, e1).pieces[1].part.CFrame.Position.X,
						64 * coords.SCALE
					),
				"entity offset follows the matrix"
			)
			-- winding: every triangle reversed against DarkPlaces' element order (scene.FLIP_WINDING: DarkPlaces shows
			-- the clockwise side, cl_screen.c cullface_back = GL_FRONT; Roblox the counter-clockwise one)
			do
				local piece = scene.entityRecord(sc, e1).pieces[1]
				local c = piece.content
				local ch = piece.chunk
				local tri = c.em.tris[1]
				local x, y, z = ch.tris[1], ch.tris[2], ch.tris[3]
				t.ok(
					ctx,
					scene.FLIP_WINDING
						and tri[1] == c.vids[ch.map[x]]
						and tri[2] == c.vids[ch.map[z]]
						and tri[3] == c.vids[ch.map[y]],
					"triangles are reversed against the element order"
				)
			end
			backend.R_RenderView(refdef({}))
			t.eq(ctx, sc.counters.Entities, 0, "entities left the scene")
			t.eq(ctx, sc.counters.PooledParts, 2 * nchunks(static), "their parts went to the pool")
			backend.R_RenderView(refdef({ e1 }))
			t.eq(ctx, R.counts.meshparts, 2 * nchunks(static), "a returning entity reuses a pooled part")
		end
		if anim then
			local a1, a2 = newEnt(anim, { 0, 0, 0 }), newEnt(anim, { 0, 64, 0 })
			local numframes = anim.numframes or 1
			t.ok(ctx, numframes >= 2, "animated model has 2+ frames: " .. tostring(numframes))
			backend.R_RenderView(refdef({ a1, a2 }))
			local rebuilds = sc.counters.MeshRebuilds
			t.eq(ctx, scene.entityRecord(sc, a1).mode, "private", "animated entity starts private")
			backend.R_RenderView(refdef({ a1, a2 }))
			t.eq(ctx, sc.counters.AnimatedVertices, 0, "same frameblend: no vertex rewrite")
			t.eq(ctx, sc.counters.MeshRebuilds, rebuilds, "same frameblend: no rebuild")
			-- change a1's pose only
			a1.frameblend[1].subframe = 1
			local writes0 = R.counts.batchset
			backend.R_RenderView(refdef({ a1, a2 }))
			local nv = 0
			for _, p in scene.entityRecord(sc, a1).pieces do
				nv += #p.chunk.verts
			end
			t.eq(ctx, sc.counters.AnimatedVertices, nv, "changed frameblend: that entity's vertices rewritten")
			t.eq(
				ctx,
				R.counts.batchset - writes0,
				#scene.entityRecord(sc, a1).pieces,
				"one BatchSetValues per piece of that entity only"
			)
			t.eq(ctx, sc.counters.MeshRebuilds, rebuilds, "changed frameblend: no rebuild")
			-- the written positions are AnimateVertices' output for frame 1
			local v3 = buffer.create(anim.surfmesh.num_vertices * 12)
			anim.AnimateVertices(anim, a1.frameblend, nil, v3, nil, nil, nil)
			local piece = scene.entityRecord(sc, a1).pieces[1]
			local em = piece.content.em
			local v = piece.chunk.verts[1]
			local x, y, z =
				coords.pos(buffer.readf32(v3, v * 12), buffer.readf32(v3, v * 12 + 4), buffer.readf32(v3, v * 12 + 8))
			local got = em.positions[piece.content.vids[1]]
			t.ok(
				ctx,
				close(got.X, x - piece.content.cx)
					and close(got.Y, y - piece.content.cy)
					and close(got.Z, z - piece.content.cz),
				"vertex 1 = AnimateVertices frame 1 (relative to the mesh center)"
			)
			-- a still pose moves to a shared pose mesh after STABLE_FRAMES
			for _ = 1, scene.STABLE_FRAMES + 1 do
				backend.R_RenderView(refdef({ a1, a2 }))
			end
			t.eq(ctx, scene.entityRecord(sc, a2).mode, "pose", "still animated entity -> shared pose mesh")
			local e3 = newEnt(anim, { 0, -64, 0 })
			local built = sc.counters.MeshesBuilt
			for _ = 1, scene.STABLE_FRAMES + 1 do
				backend.R_RenderView(refdef({ a1, a2, e3 }))
			end
			t.eq(ctx, scene.entityRecord(sc, e3).mode, "pose", "second still entity in the same pose -> shared")
			t.eq(
				ctx,
				sc.counters.MeshesBuilt - built,
				nchunks(anim),
				"only e3's own private meshes were built (the pose mesh is shared)"
			)
			-- colormod forces a private mesh with a vertex colour
			a2.colormod = { 1, 0.5, 0.25 }
			backend.R_RenderView(refdef({ a1, a2 }))
			local r2 = scene.entityRecord(sc, a2)
			t.ok(
				ctx,
				r2.mode == "private" and r2.pieces[1].content.cid ~= nil,
				"colormod != 1: private mesh with a vertex colour"
			)
			-- viewmodel flag drawn in first person, exterior model hidden
			a1.flags = 8
			backend.R_RenderView(refdef({ a1, a2 }))
			t.eq(ctx, scene.entityRecord(sc, a1), nil, "RENDER_EXTERIORMODEL entity dropped in first person")
		end
		-- each gap logs NOT YET PORTED once
		local dup = false
		local seenl: { [string]: boolean } = {}
		for _, l in logged do
			if seenl[l] then
				dup = true
			end
			seenl[l] = true
		end
		t.ok(ctx, not dup, "NOT YET PORTED lines are logged once each")
		-- camera
		t.ok(
			ctx,
			close(R.workspace.CurrentCamera.FieldOfView, math.deg(2 * math.atan(0.75))),
			"camera FieldOfView from frustum_y"
		)
		t.ok(ctx, R.workspace:FindFirstChild("XonoticScene") ~= nil, "Workspace.XonoticScene exists")
		t.ok(ctx, R.workspace.XonoticScene:GetAttribute("Entities") ~= nil, "counters are attributes")
	end)
	console.sink = oldsink
	model_shared.Mod_FreeQ3Shaders()
	model_shared.R_SkinFrame_LoadExternal = saved.le
	model_shared.R_SkinFrame_LoadMissing = saved.lm
	model_shared.R_GetCubemap = saved.gc
	model_sprite.R_SkinFrame_LoadInternalBGRA = saved.bgra
	fs.SetProvider(nil)
	cvar.reset()
	cvar.cls_state_dedicated = true
	t.ok(ctx, ok, tostring(err))
end

-- stormkeep: world batching (needs work/vfs-high)
local function testWorld(ctx: t.Ctx)
	if not lfs.isFile("work/vfs-high/maps/stormkeep.bsp") then
		print("  (stormkeep world batching skipped: needs work/vfs-high)")
		return
	end
	local provider = require("../_lib/vfs_provider")("high")
	local R = fake.new()
	local textures = require("../../platform/render/texture_assets") :: any
	fs.SetProvider(provider)
	cvar.reset()
	for _, d in defs do
		if d[1] == "cvar" then
			cvar.Cvar_RegisterVariable(cvar.static(d[3], d[4], d[5], d[6]))
		end
	end
	local saved = { le = model_shared.R_SkinFrame_LoadExternal, lm = model_shared.R_SkinFrame_LoadMissing }
	local backend = render.install({
		engine = function(name: string): any
			return ({ model_shared = model_shared, cvar = cvar } :: any)[name]
		end,
		roblox = R,
		textures = textures,
		clock = os.clock,
		log = function(_l: string) end,
	})
	cvar.cls_state_dedicated = false
	collision.Collision_Init()
	local oldsink = console.sink
	console.sink = function(_l: string) end
	local ok, err = pcall(function()
		model_shared.Mod_FreeQ3Shaders()
		model_shared.Mod_Init()
		local mod = model_brush.newmodel("maps/stormkeep.bsp")
		model_brush.Mod_IBSP_Load(mod, provider.load("maps/stormkeep.bsp"))
		local world = mod
		local batches, total, skipped = meshdata.brushBatches(world)
		local sum, within, nchunks = 0, true, 0
		for _, b in batches do
			for _, ch in meshdata.chunks(world, b.surfaces) do
				nchunks += 1
				sum += ch.ntris
				if #ch.verts > meshdata.MAX_VERTICES or ch.ntris > meshdata.MAX_TRIANGLES then
					within = false
				end
			end
		end
		t.eq(ctx, sum, total - skipped, "stormkeep: chunk triangles = surface triangles - skipped (sky / nodraw)")
		t.ok(ctx, within, "stormkeep: every chunk within 60,000 vertices / 20,000 triangles")
		t.ok(ctx, skipped > 0, "stormkeep: some surfaces skipped by their material flags")
		local resolved, missing = 0, {}
		for _, b in batches do
			local id, name = skins.textureImage(backend.skins, b.texture, 0)
			if id then
				resolved += 1
			else
				table.insert(missing, name)
			end
		end
		t.ok(
			ctx,
			resolved >= #batches * 9 // 10,
			string.format("stormkeep: %d of %d textures have an image", resolved, #batches)
		)
		backend.R_NewMap(world)
		t.eq(ctx, backend.scene.counters.WorldParts, nchunks, "R_NewMap: one MeshPart per chunk")
		print(
			string.format(
				"  stormkeep: %d triangles, %d skipped, %d texture batches, %d world parts, %d textures without an image%s",
				total,
				skipped,
				#batches,
				nchunks,
				#missing,
				if #missing > 0 then " (" .. table.concat(missing, ", ", 1, math.min(#missing, 6)) .. ")" else ""
			)
		)
	end)
	console.sink = oldsink
	model_shared.Mod_FreeQ3Shaders()
	model_shared.R_SkinFrame_LoadExternal = saved.le
	model_shared.R_SkinFrame_LoadMissing = saved.lm
	fs.SetProvider(nil)
	cvar.reset()
	cvar.cls_state_dedicated = true
	t.ok(ctx, ok, tostring(err))
end

return function(ctx: t.Ctx)
	testCoords(ctx)
	testSkins(ctx)
	testVisibility(ctx)
	testModels(ctx)
	testWorld(ctx)
end
