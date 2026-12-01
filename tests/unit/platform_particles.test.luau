--!strict
-- platform/render/particles.luau over the fake Roblox (tests/_lib/fakeroblox.luau, with an EditableMesh that keeps
-- vertex / UV / colour ids apart): batching by (texture, blend mode), the quads written in the draw list's order
-- with coordinate conversion (coords.pos), colours per blend mode, unused quads collapsed to zero area, chunking at
-- quadsPerMesh, the part's texture, the counters on Workspace.XonoticScene. The engine side is a stub cl_particles
-- whose ParticleQuad copies the vertices a test particle carries (the real ParticleQuad is
-- tests/unit/cl_particles.test.luau's).
local t = require("../_lib/t")
local fake = require("../_lib/fakeroblox")
local coords = require("../../platform/render/coords")
local particles = require("../../platform/render/particles")

local VBASE, UBASE, CBASE = 0, 100000, 200000

local function richMesh(counts: any): any
	counts.meshes += 1
	local m: any = { pos = {}, uv = {}, col = {}, alpha = {}, nv = 0, nu = 0, nc = 0, nf = 0, faces = {} }
	function m.AddVertex(self: any, p: any): number
		self.nv += 1
		self.pos[VBASE + self.nv] = p
		return VBASE + self.nv
	end
	function m.AddUV(self: any, uv: any): number
		self.nu += 1
		self.uv[UBASE + self.nu] = uv
		return UBASE + self.nu
	end
	function m.AddColor(self: any, c: any, a: number): number
		self.nc += 1
		self.col[CBASE + self.nc] = c
		self.alpha[CBASE + self.nc] = a
		return CBASE + self.nc
	end
	function m.AddTriangle(self: any, a: number, b: number, c: number): number
		assert(self.pos[a] and self.pos[b] and self.pos[c], "bad vertex id")
		self.nf += 1
		self.faces[self.nf] = { a, b, c }
		return self.nf
	end
	function m.SetFaceUVs(_self: any, _f: number, ids: any)
		for _, id in ids do
			assert(id > UBASE and id < CBASE, "uv id")
		end
	end
	function m.SetFaceColors(_self: any, _f: number, ids: any)
		for _, id in ids do
			assert(id > CBASE, "colour id")
		end
	end
	function m.SetColorAlpha(self: any, id: number, a: number)
		assert(self.col[id] ~= nil, "SetColorAlpha: colour id")
		self.alpha[id] = a
	end
	function m.BatchSetValues(self: any, ids: { number }, values: { any })
		assert(#ids == #values, "BatchSetValues: length mismatch")
		counts.batchset += 1
		for i, id in ids do
			if id >= CBASE then
				self.col[id] = values[i]
			elseif id >= UBASE then
				self.uv[id] = values[i]
			else
				assert(self.pos[id] ~= nil, "BatchSetValues: vertex id")
				self.pos[id] = values[i]
			end
		end
	end
	return m
end

return function(ctx: t.Ctx)
	local R = fake.new()
	R.AssetService.CreateEditableMesh = function(_self: any): any
		return richMesh(R.counts)
	end
	-- stub engine: a particle is { v = 12, t = 8, c = 4, texture, blendmode }
	local stubcl: any = {
		KIND_PARTICLE = 1,
		KIND_DECAL = 2,
		KIND_EXPLOSION = 3,
		backend = nil,
		newQuad = function(): any
			return { v = {}, t = {}, c = {}, texture = nil, blendmode = 0 }
		end,
		ParticleQuad = function(p: any, out: any)
			for k = 1, 12 do
				out.v[k] = p.v[k]
			end
			for k = 1, 8 do
				out.t[k] = p.t[k]
			end
			for k = 1, 4 do
				out.c[k] = p.c[k]
			end
			out.texture = p.texture
			out.blendmode = p.blendmode
		end,
	}
	local cl: any = { particles = {}, num_particles = 0 }
	local logs: { string } = {}
	local backend = particles.install({
		engine = function(name: string): any
			if name == "cl_particles" then
				return stubcl
			elseif name == "client" then
				return { cl = cl }
			end
			return nil
		end,
		roblox = R,
		textures = { ["particles/particlefont.jpg"] = 123, ["particles/particlefont_alpha.jpg"] = 124 },
		-- this section tests the case with NO merged upload: an explicit empty table, not the real
		-- platform/render/texture_merged.luau (which has ids since the 2026-12-01 upload)
		merged = { ids = {}, hasalpha = {} },
		quadsPerMesh = 4,
		log = function(s: string)
			table.insert(logs, s)
		end,
	})
	t.eq(ctx, stubcl.backend, backend, "install sets cl_particles.backend")

	local function particle(x: number, tex: number, blend: number, c: { number }): any
		local v = {}
		for k = 0, 3 do
			v[k * 3 + 1], v[k * 3 + 2], v[k * 3 + 3] = x, k * 10, 30
		end
		return {
			typeindex = 1,
			v = v,
			t = { 0.25, 1, 0.25, 0.5, 0.75, 0.5, 0.75, 1 },
			c = c,
			texture = tex,
			blendmode = blend,
		}
	end
	local function frame(list: { any })
		cl.particles = {}
		local dl = { kind = {}, index = {}, n = #list }
		for i, p in list do
			cl.particles[i - 1] = p
			dl.kind[i] = 1
			dl.index[i] = i - 1
		end
		cl.num_particles = #list
		backend.DrawFrame(dl)
	end

	-- frame 1: 3 alpha quads on 123, 2 additive on 123, 1 alpha on 456
	frame({
		particle(100, 123, 0, { 0.25, 0.5, 0, 0.5 }),
		particle(110, 123, 1, { 0.5, 0.25, 0, 0 }),
		particle(120, 123, 0, { 0.1, 0.1, 0.1, 0.5 }),
		particle(130, 456, 0, { 0, 0, 0, 0 }),
		particle(140, 123, 1, { 0.2, 0.2, 0.2, 0 }),
		particle(150, 123, 0, { 0.5, 0.5, 0.5, 1 }),
	})
	local b = backend.batches
	t.ok(ctx, b["123|0"] ~= nil and b["123|1"] ~= nil and b["456|0"] ~= nil, "three batches (texture, blend)")
	t.eq(ctx, R.counts.meshes, 3, "one mesh per batch (3 quads fit in 4)")
	t.eq(ctx, R.counts.meshparts, 3, "one MeshPart per mesh")
	local c0 = b["123|0"].chunks[1]
	local em = c0.em
	-- quad 0 of batch 123|0 is the first particle: vertex 1 at Quake (100, 0, 30)
	local x, y, z = coords.pos(100, 0, 30)
	local p1 = em.pos[c0.vids[1]]
	t.ok(ctx, p1.X == x and p1.Y == y and p1.Z == z, "positions converted with coords.pos")
	local p5 = em.pos[c0.vids[5]]
	local x2 = coords.pos(120, 0, 30)
	t.eq(ctx, p5.X, x2, "quad 1 of the batch is the third particle (draw-list order within the batch)")
	t.eq(ctx, em.uv[c0.uids[1]].Y, 1, "uv: (s, t) as given")
	local col = em.col[c0.cids[1]]
	t.ok(ctx, col.R == 0.5 and col.G == 1 and col.B == 0, "PBLEND_ALPHA: premultiplied rgb / alpha")
	t.eq(ctx, em.alpha[c0.cids[1]], 0.5, "PBLEND_ALPHA: alpha")
	local ca = b["123|1"].chunks[1]
	local cadd = ca.em.col[ca.cids[1]]
	t.ok(ctx, cadd.R == 1 and cadd.G == 0.5, "PBLEND_ADD: rgb / max")
	t.eq(ctx, ca.em.alpha[ca.cids[1]], 0.5, "PBLEND_ADD: alpha = max(rgb)")
	t.eq(ctx, c0.used, 3, "3 quads used")
	-- the faces: (0, 1, 2), (0, 2, 3) per quad, and the degenerate bounds triangle
	t.eq(ctx, em.nf, 4 * 2 + 1, "2 triangles per quad + the bounds triangle")
	local f1 = em.faces[1]
	t.ok(ctx, f1[1] == c0.vids[1] and f1[2] == c0.vids[2] and f1[3] == c0.vids[3], "particle_elements order")
	-- the part
	local part = c0.part
	t.ok(ctx, part ~= nil and part.TextureID == "rbxassetid://123", "the part shows the particle font image")
	t.eq(ctx, part.Anchored, true, "anchored")
	t.eq(ctx, part.DoubleSided, true, "GL_CullFace(GL_NONE): double sided")
	local root = R.workspace:FindFirstChild("XonoticScene")
	t.ok(ctx, root ~= nil and root:FindFirstChild("Particles") ~= nil, "parts under XonoticScene.Particles")
	t.eq(ctx, root:GetAttribute("ParticleQuads"), 6, "ParticleQuads")
	t.eq(ctx, root:GetAttribute("ParticleMeshes"), 3, "ParticleMeshes")
	t.eq(ctx, root:GetAttribute("ParticlesAlive"), 6, "ParticlesAlive")
	t.ok(ctx, type(root:GetAttribute("ParticleFrameMs")) == "number", "ParticleFrameMs")
	local alog = table.concat(logs, "\n")
	t.ok(ctx, string.find(alog, "PBLEND_ADD", 1, true) ~= nil, "additive blending logged as a visual gap")

	-- frame 2: one alpha quad on 123: the other two collapse to zero area
	frame({ particle(200, 123, 0, { 0.5, 0.5, 0.5, 1 }) })
	local q2 = em.pos[c0.vids[5]]
	t.ok(ctx, q2.X == 0 and q2.Y == 0 and q2.Z == 0, "an unused quad is collapsed to the origin")
	t.eq(ctx, em.pos[c0.vids[1]].X, coords.pos(200, 0, 30), "the used quad rewritten")
	t.eq(ctx, c0.used, 1, "1 quad used")
	local cadd2 = b["123|1"].chunks[1]
	t.eq(ctx, cadd2.em.pos[cadd2.vids[1]].X, 0, "a batch absent this frame is collapsed")
	t.eq(ctx, root:GetAttribute("ParticleQuads"), 1, "ParticleQuads frame 2")

	-- frame 3: 10 quads in one batch: chunks of 4
	local list = {}
	for i = 1, 10 do
		table.insert(list, particle(i, 123, 0, { 0.5, 0.5, 0.5, 1 }))
	end
	frame(list)
	t.eq(ctx, #b["123|0"].chunks, 3, "10 quads in chunks of 4: 3 meshes")
	local c3 = b["123|0"].chunks[3]
	t.eq(ctx, c3.used, 2, "the third chunk holds quads 9 and 10")
	t.eq(ctx, c3.em.pos[c3.vids[1]].X, coords.pos(9, 0, 30), "quad 9 at the start of chunk 3")
	t.eq(ctx, root:GetAttribute("ParticleMeshes"), 5, "ParticleMeshes counts every mesh made")
	-- the bounds pins of a chunk
	local pin = c3.em.pos[4 * 4 + 1]
	t.eq(ctx, pin.X, -particles.BOUND, "the bounds vertex after the quads")
	-- inverse modulate: black, alpha max(rgb)
	frame({ particle(5, 123, 2, { 0.2, 0.6, 0.4, 0 }) })
	local ci = b["123|2"].chunks[1]
	local cinv = ci.em.col[ci.cids[1]]
	t.ok(ctx, cinv.R == 0 and cinv.G == 0 and cinv.B == 0, "PBLEND_INVMOD: black")
	t.eq(ctx, ci.em.alpha[ci.cids[1]], 0.6, "PBLEND_INVMOD: alpha = max(rgb)")
	t.ok(ctx, string.find(alog, "particlefont_alpha.jpg", 1, true) ~= nil, "no merged upload: opaque jpg logged")

	-- M1-TEX-ALPHA: with a merged RGBA upload of the particle font (synthetic table) the part shows it, and the
	-- EditableImage compose fallback is not used even when enabled
	local R2 = fake.new()
	R2.AssetService.CreateEditableMesh = function(_self: any): any
		return richMesh(R2.counts)
	end
	local composeCalls = 0
	R2.AssetService.CreateEditableImageAsync = function(_self: any, _c: any): any
		composeCalls += 1
		return nil
	end
	local logs2: { string } = {}
	local backend2 = particles.install({
		engine = function(name: string): any
			if name == "cl_particles" then
				return stubcl
			elseif name == "client" then
				return { cl = cl }
			end
			return nil
		end,
		roblox = R2,
		textures = { ["particles/particlefont.jpg"] = 123, ["particles/particlefont_alpha.jpg"] = 124 },
		merged = {
			ids = { ["particles/particlefont.jpg"] = 999 },
			hasalpha = { ["particles/particlefont.jpg"] = true },
		},
		composeAlpha = true,
		quadsPerMesh = 4,
		log = function(s: string)
			table.insert(logs2, s)
		end,
	})
	backend = backend2
	frame({ particle(1, 123, 0, { 0.5, 0.5, 0.5, 1 }), particle(2, 999, 0, { 0.5, 0.5, 0.5, 1 }) })
	local mp = backend2.batches["123|0"].chunks[1].part
	t.ok(ctx, mp ~= nil and mp.TextureID == "rbxassetid://999", "plain font id -> the merged upload")
	local mp2 = backend2.batches["999|0"].chunks[1].part
	t.ok(ctx, mp2 ~= nil and mp2.TextureID == "rbxassetid://999", "a merged id (from skins) is used as is")
	t.eq(ctx, composeCalls, 0, "merged upload present: no EditableImage compose")
	t.eq(ctx, string.find(table.concat(logs2, "\n"), "particlefont_alpha", 1, true), nil, "no opaque-font notice")
end
