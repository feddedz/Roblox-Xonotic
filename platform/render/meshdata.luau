--!strict
--[[
	platform/render/meshdata: model surfaces -> plain mesh arrays (no Roblox here, testable under Lune).

	Data read (engine/model_brush.luau, model_alias.luau): model.surfmesh.data_element3i (absolute vertex indices,
	i32), data_vertex3f / data_normal3f (f32 x3), data_texcoordtexture2f (f32 x2); model.data_surfaces[i + 1] with
	texture, num_firsttriangle, num_triangles; brush models use [firstmodelsurface, + nummodelsurfaces) of the
	shared surface list (submodels "*N" share the world's surfaces and surfmesh).

	A "chunk" is the part of one texture batch that fits one EditableMesh (G-002: <= 60,000 vertices,
	<= 20,000 triangles): `tris` (original vertex index of each corner, 3 per triangle), `verts` (the distinct
	original vertices in first-use order) and `local` (original -> 1-based position in verts). Surfaces are never
	split across chunks unless one surface alone is over the limits (then it is split by triangles).
]]
local coords = require("./coords")
local skins = require("./skins")

local meshdata = {}

meshdata.MAX_VERTICES = 60000 -- G-002
meshdata.MAX_TRIANGLES = 20000 -- G-002

export type Chunk = {
	tris: { number },
	verts: { number },
	map: { [number]: number },
	ntris: number,
}
export type Batch = { texture: any, surfaces: { any }, triangles: number, chunks: { Chunk }? }

-- the surfaces of brush model `model` the base pass draws, grouped by texture (first-use order). Also returns
-- the triangle total of all surfaces in the range and of the skipped ones.
function meshdata.brushBatches(model: any): ({ Batch }, number, number)
	local bytex: { [any]: Batch } = {}
	local order: { Batch } = {}
	local total, skipped = 0, 0
	local first: number = model.firstmodelsurface or 0
	for i = 0, (model.nummodelsurfaces or 0) - 1 do
		local s = model.data_surfaces[first + i + 1]
		local n: number = s.num_triangles or 0
		total += n
		local tex = s.texture
		if n == 0 then
			continue
		end
		if not tex or not skins.drawnInBasePass(tex.basematerialflags or 0) then
			skipped += n
			continue
		end
		local b = bytex[tex]
		if not b then
			b = { texture = tex, surfaces = {}, triangles = 0 }
			bytex[tex] = b
			table.insert(order, b)
		end
		table.insert(b.surfaces, s)
		b.triangles += n
	end
	return order, total, skipped
end

-- the surfaces of an alias / skeletal model, one batch per surface (texture = the surface's own texture_t; the
-- skin is applied per entity, skins.currentTexture). Surfaces whose (skin 0) texture is never drawn are skipped.
function meshdata.aliasBatches(model: any): { Batch }
	local out: { Batch } = {}
	for i = 1, model.num_surfaces or 0 do
		local s = model.data_surfaces[i]
		if s and (s.num_triangles or 0) > 0 then
			table.insert(out, { texture = s.texture, surfaces = { s }, triangles = s.num_triangles })
		end
	end
	return out
end

local function newchunk(): Chunk
	return { tris = {}, verts = {}, map = {}, ntris = 0 }
end

-- split the surfaces of one batch into chunks within the EditableMesh limits
function meshdata.chunks(model: any, surfaces: { any }, maxv: number?, maxt: number?): { Chunk }
	local MAXV = maxv or meshdata.MAX_VERTICES
	local MAXT = maxt or meshdata.MAX_TRIANGLES
	local e3i: buffer = model.surfmesh.data_element3i
	local out: { Chunk } = {}
	local c = newchunk()
	local function flush()
		if c.ntris > 0 then
			table.insert(out, c)
		end
		c = newchunk()
	end
	local function addtri(a: number, b: number, d: number)
		for _, v in { a, b, d } do
			if not c.map[v] then
				table.insert(c.verts, v)
				c.map[v] = #c.verts
			end
			table.insert(c.tris, v)
		end
		c.ntris += 1
	end
	for _, s in surfaces do
		local n: number = s.num_triangles
		local firsttri: number = s.num_firsttriangle
		-- distinct vertices this surface would add
		local newv = 0
		local seen: { [number]: boolean } = {}
		for j = 0, n * 3 - 1 do
			local v = buffer.readi32(e3i, (firsttri * 3 + j) * 4)
			if not c.map[v] and not seen[v] then
				seen[v] = true
				newv += 1
			end
		end
		if c.ntris + n > MAXT or #c.verts + newv > MAXV then
			flush()
		end
		for k = 0, n - 1 do
			local o = (firsttri + k) * 12
			local a, b, d = buffer.readi32(e3i, o), buffer.readi32(e3i, o + 4), buffer.readi32(e3i, o + 8)
			-- a surface alone over the limits: split it by triangles
			if c.ntris + 1 > MAXT or #c.verts + 3 > MAXV then
				flush()
			end
			addtri(a, b, d)
		end
	end
	flush()
	return out
end

export type Arrays = {
	positions: { number }, -- studs, x y z per vertex, relative to center
	normals: { number }, -- Roblox directions, x y z per vertex
	uvs: { number }, -- u v per vertex
	tris: { number }, -- 1-based vertex positions, 3 per triangle
	cx: number,
	cy: number,
	cz: number,
}

--[[
	The Roblox arrays of a chunk: positions converted with coords.pos (times `scale`, the entity scale baked into
	private meshes) relative to the bounding box center (cx, cy, cz in studs, model space), normals with
	coords.dir. `vertex3f` / `normal3f` default to the model's static arrays (frame 0 / bind pose: what DarkPlaces
	draws for models without animation, R_AnimCache_GetEntity).
]]
function meshdata.arrays(model: any, chunk: Chunk, vertex3f: buffer?, normal3f: buffer?, scale: number?): Arrays
	local sm = model.surfmesh
	local v3: buffer = vertex3f or sm.data_vertex3f
	local n3: buffer? = normal3f or sm.data_normal3f
	local t2: buffer? = sm.data_texcoordtexture2f
	local sc = scale or 1
	local nv = #chunk.verts
	local pos = table.create(nv * 3, 0)
	local nrm = table.create(nv * 3, 0)
	local uv = table.create(nv * 2, 0)
	local minx, miny, minz = math.huge, math.huge, math.huge
	local maxx, maxy, maxz = -math.huge, -math.huge, -math.huge
	for i, v in chunk.verts do
		local x, y, z = coords.pos(
			buffer.readf32(v3, v * 12) * sc,
			buffer.readf32(v3, v * 12 + 4) * sc,
			buffer.readf32(v3, v * 12 + 8) * sc
		)
		pos[i * 3 - 2], pos[i * 3 - 1], pos[i * 3] = x, y, z
		minx, miny, minz = math.min(minx, x), math.min(miny, y), math.min(minz, z)
		maxx, maxy, maxz = math.max(maxx, x), math.max(maxy, y), math.max(maxz, z)
		if n3 then
			local a, b, c =
				coords.dir(buffer.readf32(n3, v * 12), buffer.readf32(n3, v * 12 + 4), buffer.readf32(n3, v * 12 + 8))
			nrm[i * 3 - 2], nrm[i * 3 - 1], nrm[i * 3] = a, b, c
		end
		if t2 then
			uv[i * 2 - 1], uv[i * 2] = buffer.readf32(t2, v * 8), buffer.readf32(t2, v * 8 + 4)
		end
	end
	local cx, cy, cz = 0, 0, 0
	if nv > 0 then
		cx, cy, cz = (minx + maxx) / 2, (miny + maxy) / 2, (minz + maxz) / 2
	end
	for i = 1, nv do
		pos[i * 3 - 2] -= cx
		pos[i * 3 - 1] -= cy
		pos[i * 3] -= cz
	end
	local tris = table.create(#chunk.tris, 0)
	for i, v in chunk.tris do
		tris[i] = chunk.map[v]
	end
	return { positions = pos, normals = nrm, uvs = uv, tris = tris, cx = cx, cy = cy, cz = cz }
end

-- the positions only (animated updates): studs relative to (cx, cy, cz), in chunk.verts order
function meshdata.positions(
	chunk: Chunk,
	vertex3f: buffer,
	scale: number,
	cx: number,
	cy: number,
	cz: number
): { number }
	local out = table.create(#chunk.verts * 3, 0)
	for i, v in chunk.verts do
		local x, y, z = coords.pos(
			buffer.readf32(vertex3f, v * 12) * scale,
			buffer.readf32(vertex3f, v * 12 + 4) * scale,
			buffer.readf32(vertex3f, v * 12 + 8) * scale
		)
		out[i * 3 - 2], out[i * 3 - 1], out[i * 3] = x - cx, y - cy, z - cz
	end
	return out
end

--[[
	The pose key of an entity: what decides its vertex positions (gl_rmain.c R_AnimCache_GetEntity animates with
	ent->frameblend and ent->skeleton). Blends with lerp 0 are ignored (Mod_*_AnimateVertices skip them); a
	skeleton adds its relative transforms.
]]
function meshdata.poseKey(ent: any): string
	local parts = {}
	for i, b in ent.frameblend do
		if b.lerp > 0 then
			table.insert(parts, string.format("%d:%d:%.9g", i, b.subframe, b.lerp))
		end
	end
	local sk = ent.skeleton
	if sk and sk.relativetransforms then
		table.insert(parts, "S")
		for _, m in sk.relativetransforms do
			local r = m.m
			for a = 1, 3 do
				local row = r[a]
				table.insert(parts, string.format("%.9g,%.9g,%.9g,%.9g", row[1], row[2], row[3], row[4]))
			end
		end
	end
	return table.concat(parts, ";")
end

return meshdata
