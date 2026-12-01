--!strict
--[[
	platform/render/particles: the Roblox backend of engine/cl_particles.luau (DarkPlaces draws particles and the old
	decals with R_DrawParticle_TransparentCallback / R_DrawDecal_TransparentCallback: GL quads from the mesh queue).
	The engine does all the work (simulation, sort, vertices, texcoords, colours: cl_particles.ParticleQuad /
	DecalQuad); this module only uploads.

	    local particles = require(platform.render.particles)
	    local backend = particles.install({
	        engine = function(name) return <engine module or nil> end,   -- "cl_particles", "client", "r_explosion"
	        roblox = { workspace, AssetService, Instance, Vector3, Vector2, Color3, Content, CFrame, Enum },
	        textures = require(platform.render.texture_assets),          -- vpath -> image id
	        spawn = task.spawn, clock = os.clock, log = print (optional),
	        quadsPerMesh = 4096 (optional), composeAlpha = true (optional),
	    })

	Design: one batch per (texture image, blend mode) of the quads (C batches the draw calls the same way:
	R_DrawParticle_TransparentCallback's texture / blendmode loop). A batch owns chunks: one dynamic EditableMesh of
	quadsPerMesh quads (4 vertices, 2 triangles each; 4096 quads = 16,386 vertices / 8,193 triangles, under G-002's
	60,000 / 20,000) and the MeshPart showing it (AssetService:CreateMeshPartAsync yields: made in env.spawn; the
	mesh is written before the part exists). Every frame the quads of the engine's draw list are written in its
	order (back to front, cl_particles' R_MeshQueue_RenderTransparent) with EditableMesh:BatchSetValues on the
	vertex ids (positions, coords.pos: Quake -> studs) and the UV ids, the colour ids with BatchSetValues and
	SetColorAlpha where the alpha changed; quads used last frame but not now are collapsed to zero area (all four
	vertices at the origin). Two extra vertices at +-BOUND in a degenerate triangle pin each mesh's bounds, so the
	part (CFrame at the origin) never rescales the rewritten vertices.
	Colours (C's c4f per quad, the same for its four vertices) become one vertex colour + alpha per quad:
	  PBLEND_ALPHA (premultiplied in C: rgb * a, a): colour rgb / a, alpha a (straight alpha blending).
	  PBLEND_ADD (C: GL_ONE, GL_ONE_MINUS_SRC_ALPHA with alpha 0 = pure add of rgb): colour rgb / m, alpha
	    m = max(rgb) -- the same light is added but the background behind it is dimmed by (1 - m).
	  PBLEND_INVMOD (C: GL_ZERO, GL_ONE_MINUS_SRC_COLOR = darken by rgb): colour black, alpha max(rgb) -- darkens
	    without the per-channel tint.
	Texture: particles/particlefont.tga is the release's particlefont.jpg + particlefont_alpha.jpg (separate
	uploads). Preferred: the merged RGBA upload of the pair (env.merged, default platform/render/texture_merged.luau:
	ids[colour vpath], M1-TEX-ALPHA / Q-016), shown through MeshPart.TextureID; a texture that already is a merged id
	(skins.luau hands those out) is used as is. Fallback while no merged upload exists: with composeAlpha the two
	images are loaded as EditableImages and the alpha copied into the colour image (MeshPart.TextureContent);
	otherwise (or when that fails) MeshPart.TextureID shows the jpg without alpha.
	Mirrors: cl_particles.c R_DrawParticle_TransparentCallback / R_DrawDecal_TransparentCallback (batches, blend
	modes, GL_CullFace(GL_NONE): DoubleSided), meshqueue.c draw order.
	Counters (attributes of Workspace.XonoticScene): ParticlesAlive, ParticleQuads, ParticleMeshes, ParticleFrameMs.

	VISUAL GAPS (each logs `NOT YET PORTED: <name>` once when reached):
	  * additive (PBLEND_ADD) and inverse-modulate (PBLEND_INVMOD, blood, decals) blending: Roblox MeshParts only
	    alpha-blend; drawn as described above.
	  * per-vertex alpha and vertex colour x texture on a MeshPart are not documented ([needs Studio]); the texture
	    alpha needs composeAlpha (EditableImage, 1024x1024 maximum: a 2048 font may fail to load -> opaque jpg).
	  * explosion shells (R_DrawExplosion_TransparentCallback), the new decal system (R_DrawModelDecals /
	    R_DecalSystem_SplatEntities), generated textures (no particle font image), fog.
	  * the draw order inside a mesh is the engine's; between meshes and the scene Roblox sorts per part.
]]
local coords = require("./coords")

local particles = {}

-- quads per EditableMesh (G-002: 60,000 vertices / 20,000 triangles per mesh)
particles.QUADS_PER_MESH = 4096
-- half the extent (studs) of every particle mesh's pinned bounds
particles.BOUND = 32768 * coords.SCALE

local PBLEND_ALPHA, PBLEND_ADD, PBLEND_INVMOD = 0, 1, 2

type Chunk = {
	em: any,
	part: any,
	pending: boolean,
	vids: { number },
	uids: { number },
	cids: { number },
	alphas: { number },
	used: number,
	capacity: number,
}
type Batch = {
	key: string,
	texture: any,
	blendmode: number,
	chunks: { Chunk },
	count: number,
	-- staging of this frame: positions (Vector3), uvs (Vector2), colours (Color3), alphas
	pos: { any },
	uv: { any },
	col: { any },
	alpha: { number },
}

function particles.install(env: any): any
	local R = env.roblox
	local log = env.log or print
	local seen: { [string]: boolean } = {}
	local function notported(what: string)
		if not seen[what] then
			seen[what] = true
			log("NOT YET PORTED: " .. what)
		end
	end
	local function eng(name: string): any
		local ok, m = pcall(env.engine, name)
		return if ok then m else nil
	end
	local spawn = env.spawn or function(f: () -> ())
		f()
	end
	local clock = env.clock or os.clock
	local Q = env.quadsPerMesh or particles.QUADS_PER_MESH
	local cl_particles = eng("cl_particles")
	local client = eng("client")
	local textures: { [string]: number } = env.textures or {}
	local merged: any = env.merged
	if not merged then
		local ok, m = pcall(function(): any
			return require("./texture_merged")
		end)
		merged = if ok and type(m) == "table" then m else { ids = {}, hasalpha = {} }
	end
	-- merged ids (a texture that already is one needs nothing)
	local mergedIds: { [number]: boolean } = {}
	for _, id in merged.ids do
		mergedIds[id] = true
	end

	local root: any = nil
	local folder: any = nil
	local function ensureFolder(): any
		if not root or root.Parent ~= R.workspace then
			root = R.workspace:FindFirstChild("XonoticScene")
			if not root then
				root = R.Instance.new("Folder")
				root.Name = "XonoticScene"
				root.Parent = R.workspace
			end
		end
		if not folder or folder.Parent ~= root then
			folder = R.Instance.new("Folder")
			folder.Name = "Particles"
			folder.Parent = root
		end
		return folder
	end

	-- image id -> vpath (for the _alpha companion)
	local idpath: { [number]: string }? = nil
	local function vpathOf(id: number): string?
		if not idpath then
			local m: { [number]: string } = {}
			for vpath, i in textures do
				if string.sub(vpath, -10) ~= "_alpha.jpg" then
					m[i] = vpath
				end
			end
			idpath = m
		end
		return (idpath :: { [number]: string })[id]
	end

	-- texture -> { content (EditableImage content) or textureid }
	local images: { [any]: { content: any, textureid: string, parts: { any } } } = {}
	local function composeAlpha(id: number, img: any)
		local vp = vpathOf(id)
		local aid = vp and string.sub(vp, -4) == ".jpg" and textures[string.sub(vp, 1, -5) .. "_alpha.jpg"]
		if not aid then
			return
		end
		spawn(function()
			local ok, err = pcall(function()
				local AS = R.AssetService
				local rgb = AS:CreateEditableImageAsync(R.Content.fromUri("rbxassetid://" .. tostring(id)))
				local alp = AS:CreateEditableImageAsync(R.Content.fromUri("rbxassetid://" .. tostring(aid)))
				if not rgb or not alp then
					error("editable image budget")
				end
				local size = rgb.Size
				local zero = R.Vector2.new(0, 0)
				local b = rgb:ReadPixelsBuffer(zero, size)
				local a = alp:ReadPixelsBuffer(zero, alp.Size)
				local n = math.min(buffer.len(b), buffer.len(a)) // 4
				for i = 0, n - 1 do
					buffer.writeu8(b, i * 4 + 3, buffer.readu8(a, i * 4))
				end
				rgb:WritePixelsBuffer(zero, size, b)
				alp:Destroy()
				img.content = R.Content.fromObject(rgb)
				for _, part in img.parts do
					part.TextureContent = img.content
				end
			end)
			if not ok then
				notported("particle font alpha (EditableImage compose failed: " .. tostring(err) .. "): opaque jpg")
			end
		end)
	end
	local function imageOf(texture: any): any
		local img = images[texture]
		if img then
			return img
		end
		local tid = ""
		local mid: number? = nil
		if type(texture) == "number" then
			if mergedIds[texture] then
				mid = texture
			else
				local vp = vpathOf(texture)
				mid = if vp then merged.ids[vp] else nil
			end
			tid = "rbxassetid://" .. tostring(mid or texture)
		else
			notported("generated particle textures (" .. tostring(texture) .. "): drawn untextured")
		end
		img = { content = nil, textureid = tid, parts = {} }
		images[texture] = img
		if type(texture) == "number" and not mid then
			if env.composeAlpha then
				composeAlpha(texture, img)
			else
				notported("particle font alpha channel (particlefont_alpha.jpg): the jpg is drawn opaque")
			end
		end
		return img
	end

	local counters = { ParticlesAlive = 0, ParticleQuads = 0, ParticleMeshes = 0, ParticleFrameMs = 0 }

	local function newChunk(b: Batch): Chunk?
		local em = R.AssetService:CreateEditableMesh()
		if not em then
			notported("particle EditableMesh (editable memory budget exhausted)")
			return nil
		end
		local vids = table.create(Q * 4, 0)
		local uids = table.create(Q * 4, 0)
		local cids = table.create(Q, 0)
		local alphas = table.create(Q, -1)
		local zero = R.Vector3.new(0, 0, 0)
		local white = R.Color3.new(1, 1, 1)
		for q = 0, Q - 1 do
			local cid = em:AddColor(white, 0)
			cids[q + 1] = cid
			local v: { number } = {}
			local u: { number } = {}
			for k = 1, 4 do
				v[k] = em:AddVertex(zero)
				u[k] = em:AddUV(R.Vector2.new(0, 0))
				vids[q * 4 + k] = v[k]
				uids[q * 4 + k] = u[k]
			end
			-- particle_elements: (0, 1, 2), (0, 2, 3)
			local f1 = em:AddTriangle(v[1], v[2], v[3])
			em:SetFaceUVs(f1, { u[1], u[2], u[3] })
			em:SetFaceColors(f1, { cid, cid, cid })
			local f2 = em:AddTriangle(v[1], v[3], v[4])
			em:SetFaceUVs(f2, { u[1], u[3], u[4] })
			em:SetFaceColors(f2, { cid, cid, cid })
		end
		-- the pinned bounds
		local B = particles.BOUND
		local a1 = em:AddVertex(R.Vector3.new(-B, -B, -B))
		local a2 = em:AddVertex(R.Vector3.new(B, B, B))
		em:AddTriangle(a1, a2, a2)
		local c: Chunk = {
			em = em,
			part = nil,
			pending = true,
			vids = vids,
			uids = uids,
			cids = cids,
			alphas = alphas,
			used = 0,
			capacity = Q,
		}
		counters.ParticleMeshes += 1
		local img = imageOf(b.texture)
		spawn(function()
			local ok, part = pcall(function(): any
				return R.AssetService:CreateMeshPartAsync(
					R.Content.fromObject(em),
					{ RenderFidelity = R.Enum.RenderFidelity.Precise, CollisionFidelity = R.Enum.CollisionFidelity.Box }
				)
			end)
			c.pending = false
			if not ok or not part then
				notported("CreateMeshPartAsync failed for particles: " .. tostring(part))
				return
			end
			part.Name = "Particles_" .. b.key
			part.Anchored = true
			part.CanCollide = false
			part.CanQuery = false
			part.CanTouch = false
			part.CastShadow = false
			part.Material = R.Enum.Material.SmoothPlastic
			if R.CFrame then
				part.CFrame = R.CFrame.new(0, 0, 0)
			end
			-- GL_CullFace(GL_NONE)
			pcall(function()
				part.DoubleSided = true
			end)
			if img.content then
				part.TextureContent = img.content
			else
				part.TextureID = img.textureid
			end
			table.insert(img.parts, part)
			part.Transparency = env.partTransparency or 0
			part.Parent = ensureFolder()
			c.part = part
		end)
		return c
	end

	local batches: { [string]: Batch } = {}
	local order: { Batch } = {}
	local function batchFor(texture: any, blendmode: number): Batch
		local key = tostring(texture) .. "|" .. tostring(blendmode)
		local b = batches[key]
		if not b then
			b = {
				key = key,
				texture = texture,
				blendmode = blendmode,
				chunks = {},
				count = 0,
				pos = {},
				uv = {},
				col = {},
				alpha = {},
			}
			batches[key] = b
			table.insert(order, b)
			if blendmode == PBLEND_ADD then
				notported("additive particle blending (PBLEND_ADD): drawn as alpha blending")
			elseif blendmode == PBLEND_INVMOD then
				notported("inverse modulate particle blending (PBLEND_INVMOD): drawn as darkening alpha blending")
			end
		end
		return b
	end

	-- one quad of the engine (Quad: v 12, t 8, c 4) into its batch's staging arrays
	local function stage(q: any)
		local b = batchFor(q.texture, q.blendmode)
		local n = b.count
		local v, t, c = q.v, q.t, q.c
		local pos, uv = b.pos, b.uv
		for k = 0, 3 do
			local x, y, z = coords.pos(v[k * 3 + 1], v[k * 3 + 2], v[k * 3 + 3])
			pos[n * 4 + k + 1] = R.Vector3.new(x, y, z)
			uv[n * 4 + k + 1] = R.Vector2.new(t[k * 2 + 1], t[k * 2 + 2])
		end
		local r, g, bl, a = c[1], c[2], c[3], c[4]
		local cr, cg, cb, ca
		if q.blendmode == PBLEND_ALPHA then
			if a > 0 then
				cr, cg, cb, ca = r / a, g / a, bl / a, a
			else
				cr, cg, cb, ca = 0, 0, 0, 0
			end
		else
			local m = math.max(r, g, bl)
			if q.blendmode == PBLEND_INVMOD then
				cr, cg, cb, ca = 0, 0, 0, m
			elseif m > 0 then
				cr, cg, cb, ca = r / m, g / m, bl / m, m
			else
				cr, cg, cb, ca = 0, 0, 0, 0
			end
		end
		b.col[n + 1] = R.Color3.new(math.clamp(cr, 0, 1), math.clamp(cg, 0, 1), math.clamp(cb, 0, 1))
		b.alpha[n + 1] = math.clamp(ca, 0, 1)
		b.count = n + 1
	end

	local zero3: any = nil
	-- write a batch's staged quads into its chunks, collapse the rest of last frame's
	local function flush(b: Batch): number
		local n = b.count
		local needed = (n + Q - 1) // Q
		while #b.chunks < needed do
			local c = newChunk(b)
			if not c then
				break
			end
			table.insert(b.chunks, c)
		end
		zero3 = zero3 or R.Vector3.new(0, 0, 0)
		local written = 0
		for ci, c in b.chunks do
			local first = (ci - 1) * Q -- quads before this chunk
			local m = math.clamp(n - first, 0, Q)
			local top = math.max(m, c.used)
			if top > 0 then
				local ids = table.create(top * 4, 0)
				local vals = table.create(top * 4, zero3)
				table.move(c.vids, 1, top * 4, 1, ids)
				table.move(b.pos, first * 4 + 1, first * 4 + m * 4, 1, vals)
				for k = m * 4 + 1, top * 4 do
					vals[k] = zero3
				end
				c.em:BatchSetValues(ids, vals)
				if m > 0 then
					local uids = table.create(m * 4, 0)
					local uvals = table.create(m * 4, 0)
					table.move(c.uids, 1, m * 4, 1, uids)
					table.move(b.uv, first * 4 + 1, first * 4 + m * 4, 1, uvals)
					c.em:BatchSetValues(uids, uvals)
					local cids = table.create(m, 0)
					local cvals = table.create(m, 0)
					table.move(c.cids, 1, m, 1, cids)
					table.move(b.col, first + 1, first + m, 1, cvals)
					c.em:BatchSetValues(cids, cvals)
					for k = 1, m do
						local a = b.alpha[first + k]
						if c.alphas[k] ~= a then
							c.alphas[k] = a
							c.em:SetColorAlpha(c.cids[k], a)
						end
					end
				end
			end
			c.used = m
			written += m
		end
		b.count = 0
		return written
	end

	local quad = cl_particles and cl_particles.newQuad() or nil
	local backend: any = {}
	backend.batches = batches
	backend.counters = counters
	backend.seen = seen
	-- cl_particles.backend.DrawFrame(drawlist): the callbacks of the transparent queue
	backend.DrawFrame = function(dl: any)
		local t0 = clock()
		local cl = client and client.cl
		local KP, KD, KE = cl_particles.KIND_PARTICLE, cl_particles.KIND_DECAL, cl_particles.KIND_EXPLOSION
		for k = 1, dl.n do
			local kind, idx = dl.kind[k], dl.index[k]
			if kind == KP then
				cl_particles.ParticleQuad(cl.particles[idx], quad)
				stage(quad)
			elseif kind == KD then
				cl_particles.DecalQuad(cl.decals[idx], quad)
				stage(quad)
			elseif kind == KE then
				notported("explosion shells (R_DrawExplosion_TransparentCallback)")
			end
		end
		local total = 0
		for _, b in order do
			total += flush(b)
		end
		local alive = 0
		if cl then
			local ps = cl.particles
			for i = 0, cl.num_particles - 1 do
				local p = ps[i]
				if p and p.typeindex ~= 0 then
					alive += 1
				end
			end
		end
		counters.ParticlesAlive = alive
		counters.ParticleQuads = total
		counters.ParticleFrameMs = (clock() - t0) * 1000
		local f = ensureFolder()
		local r = f.Parent
		for name, v in counters do
			r:SetAttribute(name, v)
		end
	end
	backend.R_DecalSystem_SplatEntities = nil
	if cl_particles then
		cl_particles.backend = backend
	end
	return backend
end

return particles
