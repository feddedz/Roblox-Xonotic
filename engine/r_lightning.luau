--!strict
--[[
DarkPlaces r_lightning.c (the file carries no notice of its own; GPLv2 or later like the rest of DarkPlaces, see
engine/cvar.luau)
]]
--[[
	Port of r_lightning.c @xonotic-v0.8.6, in C order: the cvars (R_LightningBeams_Init), r_lightningbeams_start /
	_shutdown / _newmap (texture records), CL_Beam_AddQuad and CL_Beam_AddPolygons: the beam geometry (3 quads that
	face the viewer, their texcoords scrolling with r_refdef.scene.time) is computed exactly and collected into
	r_lightning.polygons (the list of quads Mod_Mesh_IndexForVertex / Mod_Mesh_AddTriangle would add to
	cl_meshentitymodels[MESH_PARTICLES]: { v = 12 floats, n = normal, t = { t1, t2 }, c = rgba }).
	NOT YET PORTED (logged once when reached): the textures (CL_Beams_SetupBuiltinTexture's pixels,
	Mod_LoadCustomMaterial / Mod_LoadTextureFromQ3Shader of the qmb texture) and the MESH_PARTICLES mesh entity
	(model_shared.c Mod_Mesh_*; engine/cl_main.luau's CL_MeshEntities_* are stubs), so the quads are not drawn.
	Xonotic draws its beams with QuakeC (no TE_LIGHTNING beams in normal play).
]]
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local libc = require("./_port/libc")
local mathlib = require("./mathlib")

local r_lightning = {}

local R = f32.round

local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

local CVAR_SAVE = cvar.CVAR_SAVE
local CVARS = {
	{
		"r_lightningbeam_thickness",
		CVAR_SAVE,
		"r_lightningbeam_thickness",
		"8",
		"thickness of the lightning beam effect",
	},
	{
		"r_lightningbeam_scroll",
		CVAR_SAVE,
		"r_lightningbeam_scroll",
		"5",
		"speed of texture scrolling on the lightning beam effect",
	},
	{
		"r_lightningbeam_repeatdistance",
		CVAR_SAVE,
		"r_lightningbeam_repeatdistance",
		"128",
		"how far to stretch the texture along the lightning beam effect",
	},
	{ "r_lightningbeam_color_red", CVAR_SAVE, "r_lightningbeam_color_red", "1", "color of the lightning beam effect" },
	{
		"r_lightningbeam_color_green",
		CVAR_SAVE,
		"r_lightningbeam_color_green",
		"1",
		"color of the lightning beam effect",
	},
	{
		"r_lightningbeam_color_blue",
		CVAR_SAVE,
		"r_lightningbeam_color_blue",
		"1",
		"color of the lightning beam effect",
	},
	{
		"r_lightningbeam_qmbtexture",
		CVAR_SAVE,
		"r_lightningbeam_qmbtexture",
		"0",
		"load the qmb textures/particles/lightning.pcx texture instead of generating one, can look better",
	},
}
local function reg(var: string)
	for _, d in CVARS do
		if d[1] == var then
			local hcv = lazy("host").cv
			local c = hcv[var]
			if not c then
				c = cvar.static(d[2] :: number, d[3] :: string, d[4] :: string, d[5] :: string)
				hcv[var] = c
			end
			cvar.Cvar_RegisterVariable(c)
			return
		end
	end
	error("r_lightning: no cvar_t " .. var, 0)
end

-- static texture_t cl_beams_externaltexture, cl_beams_builtintexture (currentskinframe only)
local cl_beams_externaltexture: { currentskinframe: any } = { currentskinframe = nil }
local cl_beams_builtintexture: { currentskinframe: any } = { currentskinframe = nil }

-- port: r_lightning.c r_lightningbeams_start L16-20 @xonotic-v0.8.6
function r_lightning.r_lightningbeams_start()
	cl_beams_externaltexture.currentskinframe = nil
	cl_beams_builtintexture.currentskinframe = nil
end

-- port: r_lightning.c R_LightningBeams_Init L98-108 @xonotic-v0.8.6
function r_lightning.R_LightningBeams_Init()
	reg("r_lightningbeam_thickness")
	reg("r_lightningbeam_scroll")
	reg("r_lightningbeam_repeatdistance")
	reg("r_lightningbeam_color_red")
	reg("r_lightningbeam_color_green")
	reg("r_lightningbeam_color_blue")
	reg("r_lightningbeam_qmbtexture")
	-- R_RegisterModule("R_LightningBeams", r_lightningbeams_start, ...): the start state is the module's initial
	-- state; the hook engine/cl_main.luau's CL_RelinkBeams calls
	r_lightning.install()
end

-- the quads of the current frame (Mod_Mesh_* of MESH_PARTICLES)
r_lightning.polygons = {} :: { any }
r_lightning.polygonstime = -1 :: number

-- port: r_lightning.c CL_Beam_AddQuad L110-129 @xonotic-v0.8.6
local function CL_Beam_AddQuad(start: { number }, end_: { number }, offset: { number }, t1: number, t2: number)
	local cv = lazy("host").cv
	local n = { 0, 0, 0 }
	local dir = { R(end_[1] - start[1]), R(end_[2] - start[2]), R(end_[3] - start[3]) }
	local c = {
		cv.r_lightningbeam_color_red.value,
		cv.r_lightningbeam_color_green.value,
		cv.r_lightningbeam_color_blue.value,
		1.0,
	}
	n[1] = R(R(dir[2] * offset[3]) - R(dir[3] * offset[2]))
	n[2] = R(R(dir[3] * offset[1]) - R(dir[1] * offset[3]))
	n[3] = R(R(dir[1] * offset[2]) - R(dir[2] * offset[1]))
	mathlib.VectorNormalize(n)
	local v = table.create(12, 0)
	for k = 1, 3 do
		v[k] = R(start[k] + offset[k]) -- e0: (t1, 0)
		v[3 + k] = R(start[k] - offset[k]) -- e1: (t1, 1)
		v[6 + k] = R(end_[k] - offset[k]) -- e2: (t2, 1)
		v[9 + k] = R(end_[k] + offset[k]) -- e3: (t2, 0)
	end
	-- Mod_Mesh_AddTriangle(e0, e1, e2), (e0, e2, e3)
	table.insert(r_lightning.polygons, { v = v, n = n, t = { t1, t2 }, c = c })
end

-- port: r_lightning.c CL_Beam_AddPolygons L131-196 @xonotic-v0.8.6
function r_lightning.CL_Beam_AddPolygons(b: any)
	local cv = lazy("host").cv
	local render = lazy("render")
	local r_refdef = render.r_refdef
	local beamdir, right, up, offset, start, end_ =
		{ 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	-- (the mesh entity is rebuilt every frame: the quads of an older scene time are dropped)
	if r_lightning.polygonstime ~= r_refdef.scene.time then
		r_lightning.polygonstime = r_refdef.scene.time
		table.clear(r_lightning.polygons)
	end
	local beamscroll = R(r_refdef.scene.time * -cv.r_lightningbeam_scroll.value)
	local beamrepeatscale = R(1.0 / cv.r_lightningbeam_repeatdistance.value)
	local length, t1, t2

	if cv.r_lightningbeam_qmbtexture.integer ~= 0 and cl_beams_externaltexture.currentskinframe == nil then
		notPorted("CL_Beams_SetupExternalTexture (Mod_LoadTextureFromQ3Shader textures/particles/lightning)")
	end
	if cv.r_lightningbeam_qmbtexture.integer == 0 and cl_beams_builtintexture.currentskinframe == nil then
		notPorted("CL_Beams_SetupBuiltinTexture (lightning beam texture pixels)")
	end

	-- calculate beam direction (beamdir) vector and beam length
	-- get difference vector
	lazy("cl_main").CL_Beam_CalculatePositions(b, start, end_)
	for k = 1, 3 do
		beamdir[k] = R(end_[k] - start[k])
	end
	-- find length of difference vector
	length = R(math.sqrt(mathlib.DotProduct(beamdir, beamdir)))
	-- calculate scale to make beamdir a unit vector (normalized)
	t1 = R(1.0 / length)
	-- scale beamdir so it is now normalized
	for k = 1, 3 do
		beamdir[k] = R(beamdir[k] * t1)
	end

	-- calculate up vector such that it points toward viewer, and rotates around the beamdir
	-- get direction from start of beam to viewer
	local vo = r_refdef.view.origin
	for k = 1, 3 do
		up[k] = R(vo[k] - start[k])
	end
	-- remove the portion of the vector that moves along the beam
	-- (this leaves only a vector pointing directly away from the beam)
	t1 = R(-mathlib.DotProduct(up, beamdir))
	for k = 1, 3 do
		up[k] = R(up[k] + R(t1 * beamdir[k]))
	end
	-- generate right vector from forward and up, the result is unnormalized
	right[1] = R(R(beamdir[2] * up[3]) - R(beamdir[3] * up[2]))
	right[2] = R(R(beamdir[3] * up[1]) - R(beamdir[1] * up[3]))
	right[3] = R(R(beamdir[1] * up[2]) - R(beamdir[2] * up[1]))
	-- now normalize the right vector and up vector
	mathlib.VectorNormalize(right)
	mathlib.VectorNormalize(up)

	-- calculate T coordinate scrolling (start and end texcoord along the beam)
	t1 = beamscroll
	t1 = R(t1 - libc.toint(t1))
	t2 = R(t1 + R(beamrepeatscale * length))

	-- the beam is 3 polygons in this configuration:
	--  *   2
	--   * *
	-- 1*****
	--   * *
	--  *   3
	-- they are showing different portions of the beam texture, creating an
	-- illusion of a beam that appears to curl around in 3D space
	-- (and realize that the whole polygon assembly orients itself to face
	--  the viewer)

	-- mod = &cl_meshentitymodels[MESH_PARTICLES]; surf = Mod_Mesh_AddSurface(...)
	notPorted("CL_Beam_AddPolygons drawing (cl_meshentitymodels[MESH_PARTICLES] Mod_Mesh_*)")
	local th = cv.r_lightningbeam_thickness.value
	-- polygon 1
	for k = 1, 3 do
		offset[k] = R(th * right[k])
	end
	CL_Beam_AddQuad(start, end_, offset, t1, t2)
	-- polygon 2
	local s = R(th * R(0.70710681))
	local sn = R(th * R(-0.70710681))
	for k = 1, 3 do
		offset[k] = R(R(s * right[k]) + R(s * up[k]))
	end
	CL_Beam_AddQuad(start, end_, offset, R(t1 + R(0.33)), R(t2 + R(0.33)))
	-- polygon 3
	for k = 1, 3 do
		offset[k] = R(R(s * right[k]) + R(sn * up[k]))
	end
	CL_Beam_AddQuad(start, end_, offset, R(t1 + R(0.66)), R(t2 + R(0.66)))
end

-- the hook engine/cl_main.luau's CL_RelinkBeams calls
function r_lightning.install()
	local h = lazy("cl_main").hooks
	h.CL_Beam_AddPolygons = r_lightning.CL_Beam_AddPolygons
end

return r_lightning
