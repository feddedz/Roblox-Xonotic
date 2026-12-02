--!strict
--[[
	platform/render/scene: r_refdef -> Roblox instances (the part of gl_rmain.c R_RenderView that decides what is
	drawn, and the "draw" itself as MeshParts). Everything Roblox comes from env.roblox, so the module runs under
	Lune with a fake (tests/unit/platform_render.test.luau).

	Instances (all under Workspace.XonoticScene):
	  World     static MeshParts of the world model, built once per map (one or more per texture batch).
	  Entities  the parts of the entities of the current scene, pooled.
	How entity models map to meshes:
	  * brush models ("*N" submodels: doors, plats): one EditableMesh per (model, texture batch chunk), shared;
	    the entity's parts follow its matrix.
	  * alias / skeletal models: one mesh per (model, surface chunk).
	      - static: models without vertex animation (surfmesh.isanimated false) use the model's own vertex data
	        (frame 0 / bind pose, as R_AnimCache_GetEntity leaves them) in ONE EditableMesh per (model, surface
	        chunk) shared by every entity drawing it (many MeshParts from one EditableMesh, creator-docs
	        EditableMesh: "You can create more MeshParts that reference the same EditableMesh").
	      - shared pose: an animated model whose pose key (meshdata.poseKey: frameblend + skeleton) has not
	        changed for STABLE_FRAMES frames is drawn from a shared mesh of that pose (refcounted, evicted when no
	        entity uses it): items on the floor, corpses, still models.
	      - private: the entity's own EditableMesh, its vertex positions rewritten with
	        EditableMesh:BatchSetValues only when its pose key changed since the last frame; the positions are
	        the engine's own model.AnimateVertices(model, ent.frameblend, ent.skeleton, ...) output (exact). Also
	        used when the entity needs per-entity geometry or colour: scale != 1 (baked) or colormod != 1
	        (vertex colour).
	  * sprites: one Part per entity carrying a Decal on its Back face, oriented every frame as r_sprites.c
	    R_Model_Sprite_Draw_TransparentCallback orients the quad.
	Visibility: gl_rmain.c R_View_UpdateEntityVisible's renderimask (RENDER_EXTERIORMODEL hidden in first person,
	RENDER_VIEWMODEL hidden with chase_active / r_drawviewmodel 0, ...). The frustum / PVS / trace culls there
	only skip work (Roblox culls by itself) and are not done.
	Counters (attributes of XonoticScene): Entities, MeshesBuilt, AnimatedVertices, FrameMs, WorldParts,
	MissingTextures, PendingParts, PooledParts, MeshBudgetFailures, RenderViews, Status, Error.
]]
local coords = require("./coords")
local meshdata = require("./meshdata")
local skins = require("./skins")

local scene = {}

local band = bit32.band

-- protocol.h RENDER_* (entity_render_t.flags)
local RENDER_VIEWMODEL = 4
local RENDER_EXTERIORMODEL = 8
local RENDER_ADDITIVE = 2097152
local RENDER_DOUBLESIDED = 4194304
-- model_shared.h MATERIALFLAG_*
local MATERIALFLAG_ADD = 0x00000004
local MATERIALFLAG_ALPHATEST = 0x00000800
local MATERIALFLAG_CUSTOMBLEND = 0x00002000
local MATERIALFLAG_NOCULLFACE = 0x00010000
-- model_sprite.h / spritegn.h
-- (SPR_VP_PARALLEL 2 is the default branch of spriteQuad)
local SPR_VP_PARALLEL_UPRIGHT, SPR_FACING_UPRIGHT, SPR_ORIENTED = 0, 1, 3
local SPR_VP_PARALLEL_ORIENTED, SPR_LABEL, SPR_LABEL_SCALE = 4, 5, 6

-- frames an animated entity's pose must stay the same before it moves to a shared pose mesh
scene.STABLE_FRAMES = 10
-- parts kept for reuse (all pools together); more are destroyed
scene.MAX_POOLED = 512
--[[
	Winding: DarkPlaces draws every model's triangles (world, brush submodels, alias / skeletal models: the same
	surfmesh element arrays) with GL_CullFace(r_refdef.view.cullface_back) (gl_rmain.c R_DrawTextureSurfaceList /
	R_DrawModelSurfaces, unless MATERIALFLAG_NOCULLFACE / RENDER_DOUBLESIDED), and cl_screen.c SCR_DrawScreen
	L2117-2118 sets cullface_front = GL_BACK, cullface_back = GL_FRONT: with GL's default counter-clockwise front,
	DarkPlaces culls the counter-clockwise triangles, i.e. its visible faces are CLOCKWISE on screen (Quake winding;
	its view / projection matrices are proper rotations, gl_backend.c R_Viewport_InitPerspective). Roblox draws the
	counter-clockwise side (measured in Studio 2026-12-01: a quad wound counter-clockwise toward the camera is
	visible, the clockwise one is culled). The axis map of coords.luau keeps winding, so every mesh built here
	reverses each triangle: one rule for all models, as DarkPlaces has one cull rule. (Before this, the floor under
	the player vanished, ceilings showed their undersides and models were drawn from inside: dark.)
	Two-sided surfaces stay DoubleSided only where C disables culling (MATERIALFLAG_NOCULLFACE, RENDER_DOUBLESIDED;
	particles: GL_CullFace(GL_NONE) in platform/render/particles.luau).
]]
scene.FLIP_WINDING = true

-- gl_rmain.c R_View_UpdateEntityVisible: the RENDER_* flags that hide an entity (r_refdef.envmap and
-- r_fb.water.* are false: no envmaps or water rendering here)
function scene.renderimask(cvars: { [string]: number }): number
	local mask
	if (cvars.chase_active or 0) ~= 0 then
		mask = RENDER_VIEWMODEL
	else
		mask = RENDER_EXTERIORMODEL
	end
	if (cvars.r_drawviewmodel or 1) == 0 then
		mask = bit32.bor(mask, RENDER_VIEWMODEL)
	end
	if (cvars.r_drawexteriormodel or 1) == 0 then
		mask = bit32.bor(mask, RENDER_EXTERIORMODEL)
	end
	return mask
end

-- R_View_UpdateEntityVisible's flag test (`if (!(ent->flags & renderimask))`) and R_DrawModels' model check
function scene.entityVisible(ent: any, renderimask: number): boolean
	return ent ~= nil and ent.model ~= nil and band(ent.flags or 0, renderimask) == 0
end

local function near1(x: number): boolean
	return math.abs(x - 1) < 1e-4
end

export type Content = {
	key: string,
	em: any,
	vids: { number },
	cid: number?,
	cx: number,
	cy: number,
	cz: number,
	free: { any },
	refs: number,
	static: boolean,
	chunk: meshdata.Chunk,
}
type Piece = {
	batch: any,
	chunk: meshdata.Chunk,
	content: Content?,
	part: any,
	waiting: boolean,
	textureid: string?,
}
type Ent = {
	model: any,
	mode: string, -- "shared" | "pose" | "private" | "sprite"
	contentkey: string?,
	pieces: { Piece },
	posekey: string?,
	stable: number,
	scale: number,
	color: { number }?,
	seen: number,
	gen: number,
	sprite: any,
}

export type State = {
	env: any,
	R: any,
	skins: skins.State,
	root: any,
	worldfolder: any,
	entfolder: any,
	worldmodel: any,
	worldparts: { { part: any, texture: any, textureid: string? } },
	worldbuilding: boolean,
	contents: { [string]: Content },
	modelinfo: { [any]: { batches: { any } } },
	ents: { [any]: Ent },
	frame: number,
	counters: { [string]: number },
	pooled: number,
	notported: (string) -> (),
	scratch: { [any]: buffer },
	maxAnimatedVertices: number,
	-- false: the camera is left alone (a viewer in Studio)
	drivecamera: boolean,
}

function scene.new(env: any, sk: skins.State, notported: (string) -> ()): State
	local R = env.roblox
	-- an existing XonoticScene folder is kept (its attributes: a harness may have set Status before), its old
	-- instances removed
	local root = R.workspace:FindFirstChild("XonoticScene")
	if root then
		for _, c in root:GetChildren() do
			c:Destroy()
		end
	else
		root = R.Instance.new("Folder")
		root.Name = "XonoticScene"
	end
	local wf = R.Instance.new("Folder")
	wf.Name = "World"
	wf.Parent = root
	local ef = R.Instance.new("Folder")
	ef.Name = "Entities"
	ef.Parent = root
	root.Parent = R.workspace
	return {
		env = env,
		R = R,
		skins = sk,
		root = root,
		worldfolder = wf,
		entfolder = ef,
		worldmodel = nil,
		worldparts = {},
		worldbuilding = false,
		contents = {},
		modelinfo = {},
		ents = {},
		frame = 0,
		counters = {
			Entities = 0,
			MeshesBuilt = 0,
			AnimatedVertices = 0,
			AnimatedVerticesTotal = 0,
			SceneEntities = 0,
			FrameMs = 0,
			WorldParts = 0,
			MissingTextures = 0,
			PendingParts = 0,
			PooledParts = 0,
			MeshBudgetFailures = 0,
			RenderViews = 0,
			MeshRebuilds = 0,
		},
		pooled = 0,
		notported = notported,
		scratch = {},
		maxAnimatedVertices = math.huge,
		drivecamera = true,
	}
end

local function hashcolor(R: any, name: string): any
	local h = 0
	for c = 1, #name do
		h = (h * 31 + string.byte(name, c)) % 360
	end
	return R.Color3.fromHSV(h / 360, 0.35, 0.75)
end

-- an EditableMesh from plain arrays (nil when the editable memory budget is exhausted: AssetService
-- CreateEditableMesh returns nil then, creator-docs AssetService). withcolor: one vertex colour shared by all
-- faces (colormod), its id returned.
local function buildMesh(S: State, a: meshdata.Arrays, withcolor: boolean): (any, { number }, number?)
	local R = S.R
	local em = R.AssetService:CreateEditableMesh()
	if not em then
		S.counters.MeshBudgetFailures += 1
		return nil, {}, nil
	end
	local n = #a.positions // 3
	local vids = table.create(n, 0)
	local uids = table.create(n, 0)
	local nids = table.create(n, 0)
	local p, nr, uv = a.positions, a.normals, a.uvs
	for i = 1, n do
		vids[i] = em:AddVertex(R.Vector3.new(p[i * 3 - 2], p[i * 3 - 1], p[i * 3]))
		uids[i] = em:AddUV(R.Vector2.new(uv[i * 2 - 1], uv[i * 2]))
		nids[i] = em:AddNormal(R.Vector3.new(nr[i * 3 - 2], nr[i * 3 - 1], nr[i * 3]))
	end
	local cid: number? = nil
	if withcolor then
		cid = em:AddColor(R.Color3.new(1, 1, 1), 1)
	end
	local t = a.tris
	local flip = scene.FLIP_WINDING
	for i = 1, #t, 3 do
		local x, y, z = t[i], t[i + 1], t[i + 2]
		if flip then
			y, z = z, y
		end
		local f = em:AddTriangle(vids[x], vids[y], vids[z])
		em:SetFaceUVs(f, { uids[x], uids[y], uids[z] })
		em:SetFaceNormals(f, { nids[x], nids[y], nids[z] })
		if cid then
			em:SetFaceColors(f, { cid, cid, cid })
		end
	end
	S.counters.MeshesBuilt += 1
	return em, vids, cid
end

-- CreateMeshPartAsync options (creator-docs AssetService): RenderFidelity Precise (Automatic lowers the detail
-- of parts farther than 250 studs, creator-docs MeshPart: not one-to-one); the parts never collide, so the
-- cheapest collision geometry
local function meshPartOptions(R: any): any
	return { RenderFidelity = R.Enum.RenderFidelity.Precise, CollisionFidelity = R.Enum.CollisionFidelity.Box }
end

local function configurePart(S: State, part: any, name: string)
	local R = S.R
	part.Name = name
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.CastShadow = false
	part.Material = R.Enum.Material.SmoothPlastic
end

-- a MeshPart showing content `c`: from its pool, else created (AssetService:CreateMeshPartAsync yields, so it
-- runs in env.spawn and calls back; `cb` gets nil on failure)
local function requestPart(S: State, c: Content, cb: (any) -> ())
	local free = table.remove(c.free)
	if free then
		S.pooled -= 1
		cb(free)
		return
	end
	if not c.em then
		cb(nil)
		return
	end
	S.counters.PendingParts += 1
	S.env.spawn(function()
		local R = S.R
		local ok, part = pcall(function(): any
			return R.AssetService:CreateMeshPartAsync(R.Content.fromObject(c.em), meshPartOptions(R))
		end)
		S.counters.PendingParts -= 1
		if ok and part then
			configurePart(S, part, c.key)
			cb(part)
		else
			S.notported("CreateMeshPartAsync failed: " .. tostring(part))
			cb(nil)
		end
	end)
end

local function releasePart(S: State, c: Content?, part: any)
	if not part then
		return
	end
	if c and c.em and S.pooled < scene.MAX_POOLED then
		part.Parent = nil
		table.insert(c.free, part)
		S.pooled += 1
	else
		part:Destroy()
	end
end

local function destroyContent(S: State, c: Content)
	for _, p in c.free do
		p:Destroy()
		S.pooled -= 1
	end
	table.clear(c.free)
	if c.em then
		c.em:Destroy()
		c.em = nil
	end
	S.contents[c.key] = nil
end

local function unref(S: State, c: Content?)
	if not c then
		return
	end
	c.refs -= 1
	if c.refs <= 0 and not c.static then
		destroyContent(S, c)
	end
end

-- the batches (with chunks) of a model, computed once
local function info(S: State, model: any): { batches: { any } }
	local mi = S.modelinfo[model]
	if mi then
		return mi
	end
	local batches
	if model.type == "mod_alias" then
		batches = meshdata.aliasBatches(model)
	else
		batches = meshdata.brushBatches(model)
	end
	for _, b in batches do
		b.chunks = meshdata.chunks(model, b.surfaces)
	end
	mi = { batches = batches }
	S.modelinfo[model] = mi
	return mi
end

-- the vertex positions of `ent` (model.AnimateVertices into a scratch buffer per model)
local function animate(S: State, model: any, ent: any): buffer
	local nv: number = model.surfmesh.num_vertices
	local b = S.scratch[model]
	if not b or buffer.len(b) < nv * 12 then
		b = buffer.create(math.max(nv, 1) * 12)
		S.scratch[model] = b
	end
	if model.AnimateVertices then
		model.AnimateVertices(model, ent.frameblend, ent.skeleton, b, nil, nil, nil)
	else
		buffer.copy(b, 0, model.surfmesh.data_vertex3f, 0, nv * 12)
	end
	return b
end

-- a shared content for (model, batch b, chunk k) at pose `posekey` ("static" = the model's own arrays)
local function sharedContent(
	S: State,
	model: any,
	bi: number,
	k: number,
	chunk: any,
	posekey: string,
	ent: any
): Content
	local key = string.format("%s|%d|%d|%s", tostring(model.name), bi, k, posekey)
	local c = S.contents[key]
	if c then
		return c
	end
	local v3: buffer? = nil
	if posekey ~= "static" then
		v3 = animate(S, model, ent)
	end
	local a = meshdata.arrays(model, chunk, v3, nil, 1)
	local em, vids = buildMesh(S, a, false)
	c = {
		key = key,
		em = em,
		vids = vids,
		cid = nil,
		cx = a.cx,
		cy = a.cy,
		cz = a.cz,
		free = {},
		refs = 0,
		static = posekey == "static",
		chunk = chunk,
	}
	S.contents[key] = c
	return c
end

local function dropEnt(S: State, key: any)
	local e = S.ents[key]
	if not e then
		return
	end
	e.gen += 1
	for _, p in e.pieces do
		if e.mode == "private" then
			if p.part then
				p.part:Destroy()
			end
			if p.content then
				local c = p.content :: Content
				if c.em then
					c.em:Destroy()
				end
			end
		else
			releasePart(S, p.content, p.part)
			unref(S, p.content)
		end
	end
	if e.sprite then
		e.sprite:Destroy()
	end
	S.ents[key] = nil
end

-- (re)build the pieces of an entity for mode / pose
local function buildPieces(S: State, key: any, e: Ent, ent: any, mode: string, posekey: string)
	-- drop the old pieces (same as dropEnt, keeping the record)
	for _, p in e.pieces do
		if e.mode == "private" then
			if p.part then
				p.part:Destroy()
			end
			if p.content and p.content.em then
				p.content.em:Destroy()
			end
		else
			releasePart(S, p.content, p.part)
			unref(S, p.content)
		end
	end
	e.gen += 1
	local gen = e.gen
	e.pieces = {}
	e.mode = mode
	S.counters.MeshRebuilds += 1
	local model = e.model
	local mi = info(S, model)
	local v3: buffer? = nil
	if mode == "private" and model.type == "mod_alias" then
		v3 = animate(S, model, ent)
	end
	for bi, b in mi.batches do
		for k, chunk in b.chunks :: { any } do
			local piece: Piece =
				{ batch = b, chunk = chunk, content = nil, part = nil, waiting = true, textureid = nil }
			local c: Content
			if mode == "private" then
				local withcolor = e.color ~= nil
				local a = meshdata.arrays(model, chunk, v3, nil, e.scale)
				local em, vids, cid = buildMesh(S, a, withcolor)
				c = {
					key = string.format("%s|%d|%d|private", tostring(model.name), bi, k),
					em = em,
					vids = vids,
					cid = cid,
					cx = a.cx,
					cy = a.cy,
					cz = a.cz,
					free = {},
					refs = 1,
					static = false,
					chunk = chunk,
				}
			else
				c = sharedContent(S, model, bi, k, chunk, posekey, ent)
				c.refs += 1
			end
			piece.content = c
			table.insert(e.pieces, piece)
			requestPart(S, c, function(part: any)
				if not part then
					piece.waiting = false
					return
				end
				if S.ents[key] ~= e or e.gen ~= gen then
					-- the entity changed meanwhile
					if mode == "private" then
						part:Destroy()
					else
						releasePart(S, c, part)
					end
					return
				end
				piece.part = part
				piece.waiting = false
				piece.textureid = nil
				part.Parent = S.entfolder
			end)
		end
	end
end

local function setColor(S: State, e: Ent, col: { number })
	local R = S.R
	for _, p in e.pieces do
		local c = p.content
		if c and c.em and c.cid then
			-- cl_main.c CL_UpdateEntityShading_Entity multiplies the entity's light (fullbright, model light
			-- ambient / diffuse, lightmap terms) by colormod, so a negative colormod (Xonotic's item / powerup
			-- '-1 -1 -1') makes the lit texture term black in DarkPlaces too; what DarkPlaces still adds on top
			-- (render_modellight_specular is NOT colormod-scaled, render_glowmod * the _glow image) is not drawn here
			-- (gap). Vertex colours are 0..1: colormod above 1 (overbright) is clamped (gap). Measured in Studio:
			-- a MeshPart's TextureID is multiplied by the face's vertex colour (0,0,0 renders black), and a mesh
			-- without AddColor / SetFaceColors uses white default vertex colours.
			c.em:SetColor(
				c.cid,
				R.Color3.new(math.clamp(col[1], 0, 1), math.clamp(col[2], 0, 1), math.clamp(col[3], 0, 1))
			)
		end
	end
end

-- write the current pose into a private entity's meshes (EditableMesh:BatchSetValues, creator-docs: batch
-- methods are typically much faster than one call per vertex)
local function writePose(S: State, e: Ent, ent: any): number
	local R = S.R
	local model = e.model
	local v3 = animate(S, model, ent)
	local n = 0
	for _, p in e.pieces do
		local c = p.content
		if c and c.em then
			local pos = meshdata.positions(c.chunk, v3, e.scale, c.cx, c.cy, c.cz)
			local list = table.create(#c.vids)
			for i = 1, #c.vids do
				list[i] = R.Vector3.new(pos[i * 3 - 2], pos[i * 3 - 1], pos[i * 3])
			end
			c.em:BatchSetValues(c.vids, list)
			n += #c.vids
		end
	end
	return n
end

local function cframeOf(R: any, f: coords.Frame): any
	return R.CFrame.fromMatrix(
		R.Vector3.new(f.px, f.py, f.pz),
		R.Vector3.new(f.xx, f.xy, f.xz),
		R.Vector3.new(f.yx, f.yy, f.yz),
		R.Vector3.new(f.zx, f.zy, f.zz)
	)
end

-- texture, transparency and two-sidedness of a piece (gl_rmain.c R_GetCurrentTexture: skin switch, currentalpha
-- = ent->alpha * t->basealpha, RENDER_ADDITIVE / RENDER_DOUBLESIDED; material flags that Roblox cannot show are
-- logged once)
local function shadePiece(S: State, p: Piece, model: any, ent: any, shadertime: number)
	local part = p.part
	if not part then
		return
	end
	local t = skins.currentTexture(model, p.batch.texture, ent.skinnum or 0, shadertime)
	local flags: number = t.basematerialflags or 0
	if not skins.drawnInBasePass(flags) then
		part.Transparency = 1
		return
	end
	local id, name = skins.textureImage(S.skins, t, shadertime)
	local tid = if id then "rbxassetid://" .. tostring(id) else ""
	if p.textureid ~= tid then
		p.textureid = tid
		part.TextureID = tid
		if not id then
			part.Color = hashcolor(S.R, name)
		end
	end
	local alpha = (ent.alpha or 1) * (t.basealpha or 1)
	part.Transparency = 1 - math.clamp(alpha, 0, 1)
	if band(ent.flags or 0, RENDER_ADDITIVE) ~= 0 or band(flags, MATERIALFLAG_ADD) ~= 0 then
		S.notported("additive blending (MATERIALFLAG_ADD / RENDER_ADDITIVE): drawn as alpha blend")
	end
	if band(flags, MATERIALFLAG_CUSTOMBLEND) ~= 0 then
		S.notported("custom blend functions (MATERIALFLAG_CUSTOMBLEND)")
	end
	if band(flags, MATERIALFLAG_ALPHATEST) ~= 0 then
		S.notported("alpha test (MATERIALFLAG_ALPHATEST): drawn with the texture's alpha blended")
	end
	local twosided = band(flags, MATERIALFLAG_NOCULLFACE) ~= 0 or band(ent.flags or 0, RENDER_DOUBLESIDED) ~= 0
	if part.DoubleSided ~= twosided then
		pcall(function()
			part.DoubleSided = twosided
		end)
	end
end

-- r_sprites.c R_Model_Sprite_Draw_TransparentCallback: the quad of a sprite entity as (center, left, up, width,
-- height) in Quake space; nil when it is not drawn. The highest-lerp frame blend is drawn (gap: C draws every
-- blend >= 0.01 crossfaded).
function scene.spriteQuad(ent: any, view: any, cvars: { [string]: number }): any
	local model = ent.model
	local best, bestlerp = nil, 0.01
	for _, b in ent.frameblend do
		if b.lerp >= bestlerp then
			best, bestlerp = b, b.lerp
		end
	end
	if not best or ent.frameblend[1].subframe < 0 then
		return nil
	end
	local frame = model.sprite.sprdata_frames[best.subframe + 1]
	if not frame then
		return nil
	end
	local m = ent.matrix.m
	local vm = view.matrix.m
	local vf = { vm[1][1], vm[2][1], vm[3][1] }
	local vl = { vm[1][2], vm[2][2], vm[3][2] }
	local vu = { vm[1][3], vm[2][3], vm[3][3] }
	local vo = { vm[1][4], vm[2][4], vm[3][4] }
	-- nudge it toward the view to make sure it isn't in a wall
	local org = { m[1][4] - vf[1], m[2][4] - vf[2], m[3][4] - vf[3] }
	local scale = ent.scale or 1
	local left, up
	local t = model.sprite.sprnum_type
	if t == SPR_VP_PARALLEL_UPRIGHT then
		local s = scale / math.sqrt(vf[1] * vf[1] + vf[2] * vf[2])
		left = { -vf[2] * s, vf[1] * s, 0 }
		up = { 0, 0, scale }
	elseif t == SPR_FACING_UPRIGHT then
		local dx, dy = org[1] - vo[1], org[2] - vo[2]
		local s = scale / math.sqrt(dx * dx + dy * dy)
		left = { dy * s, -dx * s, 0 }
		up = { 0, 0, scale }
	elseif t == SPR_ORIENTED then
		left = { m[1][2], m[2][2], m[3][2] }
		up = { m[1][3], m[2][3], m[3][3] }
	elseif t == SPR_VP_PARALLEL_ORIENTED then
		local ml = { m[1][2], m[2][2], m[3][2] }
		local mu = { m[1][3], m[2][3], m[3][3] }
		left, up = {}, {}
		for k = 1, 3 do
			left[k] = ml[1] * vf[k] + ml[2] * vl[k] + ml[3] * vu[k]
			up[k] = mu[1] * vf[k] + mu[2] * vl[k] + mu[3] * vu[k]
		end
	elseif t == SPR_LABEL or t == SPR_LABEL_SCALE then
		-- fixed HUD pixel size (r_labelsprites_roundtopixels / r_track_sprites not done)
		local d = (vf[1] * org[1] + vf[2] * org[2] + vf[3] * org[3]) - (vf[1] * vo[1] + vf[2] * vo[2] + vf[3] * vo[3])
		local s = 2 * d * (cvars.r_labelsprites_scale or 1)
		if t == SPR_LABEL_SCALE then
			s *= scale
		end
		local cw, ch = cvars.vid_conwidth or 800, cvars.vid_conheight or 600
		local fx, fy = view.frustum_x or 1, view.frustum_y or 1
		left = { vl[1] * s * fx / cw, vl[2] * s * fx / cw, vl[3] * s * fx / cw }
		up = { vu[1] * s * fy / ch, vu[2] * s * fy / ch, vu[3] * s * fy / ch }
	else
		-- SPR_VP_PARALLEL (and the default case; SPR_OVERHEAD is not in Xonotic's data)
		left = { vl[1] * scale, vl[2] * scale, vl[3] * scale }
		up = { vu[1] * scale, vu[2] * scale, vu[3] * scale }
	end
	-- R_CalcSprite_Vertex3f(org, left, up, frame->left, frame->right, frame->down, frame->up)
	local mx, my = (frame.left + frame.right) / 2, (frame.down + frame.up) / 2
	local center = {
		org[1] + left[1] * mx + up[1] * my,
		org[2] + left[2] * mx + up[2] * my,
		org[3] + left[3] * mx + up[3] * my,
	}
	local ll = math.sqrt(left[1] ^ 2 + left[2] ^ 2 + left[3] ^ 2)
	local ul = math.sqrt(up[1] ^ 2 + up[2] ^ 2 + up[3] ^ 2)
	return {
		center = center,
		left = left,
		up = up,
		width = ll * math.abs(frame.right - frame.left),
		height = ul * math.abs(frame.up - frame.down),
		subframe = best.subframe,
		lerp = bestlerp,
	}
end

local function drawSprite(
	S: State,
	key: any,
	e: Ent,
	ent: any,
	view: any,
	cvars: { [string]: number },
	shadertime: number
)
	local R = S.R
	local q = scene.spriteQuad(ent, view, cvars)
	if not e.sprite then
		local part = R.Instance.new("Part")
		configurePart(S, part, tostring(ent.model.name))
		part.Transparency = 1
		local decal = R.Instance.new("Decal")
		decal.Name = "Sprite"
		decal.Face = R.Enum.NormalId.Back
		decal.Parent = part
		part.Parent = S.entfolder
		e.sprite = part
	end
	local part = e.sprite
	local decal = part:FindFirstChild("Sprite")
	if not q or q.width <= 0 or q.height <= 0 then
		decal.Transparency = 1
		return
	end
	local _ = key
	local t = ent.model.data_textures[q.subframe + 1]
	local id = if t then skins.textureImage(S.skins, t, shadertime) else nil
	local tid = if id then "rbxassetid://" .. tostring(id) else ""
	if decal.Texture ~= tid then
		decal.Texture = tid
	end
	decal.Transparency = 1 - math.clamp((ent.alpha or 1) * q.lerp, 0, 1)
	local cm = ent.colormod or { 1, 1, 1 }
	decal.Color3 = R.Color3.new(math.clamp(cm[1], 0, 1), math.clamp(cm[2], 0, 1), math.clamp(cm[3], 0, 1))
	local SCALE = coords.SCALE
	part.Size = R.Vector3.new(math.max(q.width * SCALE, 0.001), math.max(q.height * SCALE, 0.001), 0.001)
	-- part X = screen right = P(-left), Y = P(up), Z = X x Y (toward the viewer: the Decal is on the Back face)
	local lx, ly, lz = coords.dir(-q.left[1], -q.left[2], -q.left[3])
	local ux, uy, uz = coords.dir(q.up[1], q.up[2], q.up[3])
	local X = R.Vector3.new(lx, ly, lz).Unit
	local Y = R.Vector3.new(ux, uy, uz).Unit
	local cx, cy, cz = coords.pos(q.center[1], q.center[2], q.center[3])
	part.CFrame = R.CFrame.fromMatrix(R.Vector3.new(cx, cy, cz), X, Y)
	if band(ent.flags or 0, RENDER_ADDITIVE) ~= 0 then
		S.notported("additive blending (sprites)")
	end
end

-- one scene entity (gl_rmain.c R_DrawModels -> model->Draw)
local function drawEntity(S: State, ent: any, view: any, cvars: { [string]: number }, scenetime: number): number
	local model = ent.model
	local key = ent
	local e = S.ents[key]
	if e and e.model ~= model then
		dropEnt(S, key)
		e = nil
	end
	local shadertime = scenetime - (ent.shadertime or 0)
	if not e then
		e = {
			model = model,
			mode = "",
			contentkey = nil,
			pieces = {},
			posekey = nil,
			stable = 0,
			scale = 1,
			color = nil,
			seen = 0,
			gen = 0,
			sprite = nil,
		}
		S.ents[key] = e
	end
	local en = e :: Ent
	en.seen = S.frame
	local mtype = model.type
	if mtype == "mod_sprite" then
		en.mode = "sprite"
		drawSprite(S, key, en, ent, view, cvars, shadertime)
		return 0
	end
	if mtype == "mod_null" then
		-- model_shared.c R_Model_Null_Draw: draws nothing (models whose file is missing / empty)
		en.mode = "null"
		return 0
	end
	if mtype ~= "mod_alias" and mtype ~= "mod_brushq3" and mtype ~= "mod_brushq1" and mtype ~= "mod_brush" then
		S.notported("drawing models of type " .. tostring(mtype))
		return 0
	end
	if not ent.matrix then
		return 0
	end
	local f = coords.entityFrame(ent.matrix)
	local scale = f.scale
	local cm = ent.colormod or { 1, 1, 1 }
	local plain = near1(scale) and near1(cm[1]) and near1(cm[2]) and near1(cm[3])
	local animated = mtype == "mod_alias" and model.surfmesh.isanimated == true
	local pk = if animated then meshdata.poseKey(ent) else "static"
	local wantmode, wantpose
	if not animated then
		wantmode, wantpose = if plain then "shared" else "private", "static"
	else
		if pk == en.posekey then
			en.stable += 1
		else
			en.stable = 0
		end
		if plain and (en.stable >= scene.STABLE_FRAMES or (en.mode == "pose" and pk == en.contentkey)) then
			wantmode, wantpose = "pose", pk
		else
			wantmode, wantpose = "private", pk
		end
	end
	local animverts = 0
	local needbuild = en.mode ~= wantmode
		or (wantmode == "shared" and en.contentkey ~= "static")
		or (wantmode == "pose" and en.contentkey ~= wantpose)
		or (wantmode == "private" and not near1(en.scale / scale))
		or (wantmode == "private" and (en.color == nil) ~= plain)
	if needbuild then
		en.scale = if wantmode == "private" then scale else 1
		en.color = if wantmode == "private" and not plain then { cm[1], cm[2], cm[3] } else nil
		buildPieces(S, key, en, ent, wantmode, wantpose)
		en.contentkey = wantpose
		en.posekey = pk
		if wantmode == "private" then
			animverts += 0 -- (built at the current pose)
		end
	elseif wantmode == "private" and animated and pk ~= en.posekey then
		if S.counters.AnimatedVertices < S.maxAnimatedVertices then
			animverts += writePose(S, en, ent)
			en.posekey = pk
		end
	else
		en.posekey = pk
	end
	if en.color then
		setColor(S, en, cm)
	end
	-- transform: the entity's frame; private meshes have the scale baked into their vertices
	local cf = cframeOf(S.R, f)
	for _, p in en.pieces do
		local part = p.part
		if part then
			local c = p.content :: Content
			part.CFrame = cf * S.R.CFrame.new(c.cx, c.cy, c.cz)
			shadePiece(S, p, model, ent, shadertime)
		end
	end
	if band(ent.flags or 0, RENDER_VIEWMODEL) ~= 0 then
		S.notported("RENDER_NODEPTHTEST / short depth range of view models (the weapon can clip into walls)")
	end
	return animverts
end

-- the world: static MeshParts of the world model's surfaces, built once per map (yields between batches through
-- env.yield when given). Lightmaps: M1-LMAP is open, so the surfaces are drawn with flat light.
function scene.buildWorld(S: State, worldmodel: any)
	if S.worldmodel == worldmodel then
		return
	end
	for _, w in S.worldparts do
		w.part:Destroy()
	end
	table.clear(S.worldparts)
	S.worldmodel = worldmodel
	if not worldmodel then
		return
	end
	S.worldbuilding = true
	S.notported("lightmaps (M1-LMAP): the world is drawn with flat light")
	S.notported("sky (MATERIALFLAG_SKY surfaces are not drawn)")
	local batches = meshdata.brushBatches(worldmodel)
	local R = S.R
	local yield = S.env.yield
	for done, b in batches do
		for k, chunk in meshdata.chunks(worldmodel, b.surfaces) do
			local a = meshdata.arrays(worldmodel, chunk, nil, nil, 1)
			-- LIGHTMAP HOOK POINT (M1-LMAP): per-vertex lightmap texcoords (surfmesh.data_texcoordlightmap2f) and the
			-- lightmap images go here once extracted; until then no light term is applied.
			local em = buildMesh(S, a, false)
			if em then
				local ok, part = pcall(function(): any
					return R.AssetService:CreateMeshPartAsync(R.Content.fromObject(em), meshPartOptions(R))
				end)
				if ok and part then
					configurePart(S, part, string.format("%s #%d", tostring(b.texture.name), k))
					part.CFrame = R.CFrame.new(a.cx, a.cy, a.cz)
					local w = { part = part, texture = b.texture, textureid = nil }
					table.insert(S.worldparts, w)
					part.Parent = S.worldfolder
				else
					S.notported("CreateMeshPartAsync failed for the world: " .. tostring(part))
				end
			end
		end
		S.root:SetAttribute("WorldStatus", string.format("building the world: %d / %d textures", done, #batches))
		if yield then
			yield()
		end
	end
	S.counters.WorldParts = #S.worldparts
	S.worldbuilding = false
end

-- textures of the world parts (animated shader passes switch by time; done every frame, cheap when unchanged)
local function shadeWorld(S: State, scenetime: number)
	for _, w in S.worldparts do
		local t = w.texture
		local id, name = skins.textureImage(S.skins, t, scenetime)
		local tid = if id then "rbxassetid://" .. tostring(id) else ""
		if w.textureid ~= tid then
			w.textureid = tid
			w.part.TextureID = tid
			if not id then
				w.part.Color = hashcolor(S.R, name)
			end
			local flags: number = t.basematerialflags or 0
			pcall(function()
				w.part.DoubleSided = band(flags, MATERIALFLAG_NOCULLFACE) ~= 0
			end)
			w.part.Transparency = 1 - math.clamp(t.basealpha or 1, 0, 1)
		end
	end
end

-- the camera from r_refdef.view (matrix, frustum_y)
function scene.updateCamera(S: State, view: any)
	local R = S.R
	local cam = R.workspace.CurrentCamera
	if not cam or not view or not view.matrix then
		return
	end
	local f = coords.cameraFrame(view.matrix)
	cam.CameraType = R.Enum.CameraType.Scriptable
	cam.CFrame = cframeOf(R, f)
	local fov, clamped = coords.fieldOfView(view.frustum_y or 0)
	cam.FieldOfView = fov
	if clamped then
		S.notported("vertical fov outside 1..120 degrees (G-006): clamped")
	end
end

--[[
	R_RenderView: draw r_refdef (refdef.view, refdef.scene.entities[1 .. numentities], refdef.scene.worldmodel).
	cvars: chase_active, r_drawviewmodel, r_drawexteriormodel, r_labelsprites_scale, vid_conwidth, vid_conheight.
]]
function scene.renderView(S: State, refdef: any, cvars: { [string]: number }, scenetime: number)
	local t0 = S.env.clock()
	S.frame += 1
	S.counters.RenderViews += 1
	S.counters.AnimatedVertices = 0
	local view = refdef.view
	local sc = refdef.scene
	if view and view.isoverlay then
		S.notported("overlay views (r_refdef.view.isoverlay)")
		return
	end
	if sc.worldmodel and sc.worldmodel ~= S.worldmodel and not S.worldbuilding then
		local wm = sc.worldmodel
		S.env.spawn(function()
			local ok, err = pcall(scene.buildWorld, S, wm)
			if not ok then
				S.worldbuilding = false
				S.root:SetAttribute("Error", "world: " .. string.sub(tostring(err), 1, 1500))
			end
		end)
	end
	if not S.worldbuilding then
		shadeWorld(S, scenetime)
	end
	if S.drivecamera then
		scene.updateCamera(S, view)
	end
	local mask = scene.renderimask(cvars)
	local drawn = 0
	for i = 1, sc.numentities or 0 do
		local ent = sc.entities[i]
		if scene.entityVisible(ent, mask) then
			drawn += 1
			local av = drawEntity(S, ent, view, cvars, scenetime)
			S.counters.AnimatedVertices += av
			S.counters.AnimatedVerticesTotal += av
		end
	end
	-- entities that left the scene (or are hidden now)
	for key, e in S.ents do
		if e.seen ~= S.frame then
			dropEnt(S, key)
		end
	end
	S.counters.Entities = drawn
	S.counters.SceneEntities = sc.numentities or 0
	S.counters.MissingTextures = S.skins.nmissing
	S.counters.PooledParts = S.pooled
	S.counters.FrameMs = (S.env.clock() - t0) * 1000
	for k, v in S.counters do
		S.root:SetAttribute(k, v)
	end
end

-- the record of an entity_render_t (tests)
function scene.entityRecord(S: State, ent: any): any
	return S.ents[ent]
end

return scene
