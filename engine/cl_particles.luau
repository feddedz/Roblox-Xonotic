--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces cl_particles.c; GPLv2 or later, see engine/cvar.luau)

This program is free software; you can redistribute it and/or modify it under the terms of the GNU General Public
License as published by the Free Software Foundation; either version 2 of the License, or (at your option) any
later version.
]]
--[[
	Port of cl_particles.c @xonotic-v0.8.6, the whole file in C order: the particle type table, the cvars,
	particleeffectinfo_t and the effectinfo.txt parser (CL_Particles_ParseEffectInfo, CL_Particles_LoadEffectInfo,
	cl_particles_reloadeffects), CL_ParticleEffectIndexForName / NameForIndex, CL_Particles_Init, CL_NewParticle,
	CL_ImmediateBloodStain, CL_SpawnDecalParticleForSurface / ForPoint, CL_ParticleEffect_Fallback (every
	built-in EFFECT_* branch), CL_NewParticlesFromEffectinfo, CL_ParticleTrail / Box / Effect, CL_EntityParticles,
	CL_ReadPointFile_f, CL_ParticleExplosion / Explosion2, CL_Sparks, CL_Smoke, CL_ParticleCube, CL_ParticleRain,
	the particle font layout of R_InitParticleTexture (CL_Particle_PixelCoordsForTexnum, the particletexture[]
	sub-rectangles, the particles/particlefont.txt parser), r_part_start / r_part_newmap, R_Particles_Init,
	R_DrawDecal_TransparentCallback (cl_particles.DecalQuad), R_DrawDecals, R_DrawParticle_TransparentCallback
	(cl_particles.ParticleQuad) and R_DrawParticles (the per-frame simulation). CL_ParseParticleEffect is
	engine/cl_parse.luau's (it reads the message there and calls CL_ParticleEffect through cl_parse.hooks).

	Representation:
	  * cl.particles / cl.decals are 0-based tables of particle_t / decal_t records (nil = the zeroed memory of the
	    Mem_Alloc; a removed particle keeps its record with typeindex 0 and is reused, memset to zero). Growth
	    (the end of R_DrawParticles / R_DrawDecals) only raises cl.max_particles / cl.max_decals.
	  * vec3_t are 1-based { x, y, z }; float results are rounded with f32.round after every operation (D-004),
	    double temporaries (lhrandom, VectorLength, cl.time) stay double. unsigned char / short / signed char
	    members are stored wrapped as C stores them.
	  * rand(): engine/_port/libc.luau's glibc rand. C leaves the evaluation order of function arguments
	    unspecified; the release is built with GCC for x86-64, which evaluates call arguments right to left:
	    every call with several random arguments evaluates them last argument first (decision noted in the
	    module tests). The order of separate statements is C's.
	  * the transparent mesh queue (meshqueue.c R_MeshQueue_AddTransparent / R_MeshQueue_RenderTransparent) is
	    kept for the entries of this file and engine/r_explosion.luau: cl_particles.R_RenderScene_Transparent()
	    sorts them as C does (distance hash, back to front) into cl_particles.drawlist and hands that list to the
	    backend: cl_particles.backend.DrawFrame(drawlist), which calls cl_particles.ParticleQuad(p, out) /
	    cl_particles.DecalQuad(d, out) (the vertex / texcoord / colour body of the C callbacks) for each entry.
	  * textures: particletexture[i].texture is the image of the skin frame the renderer backend returns for
	    particles/particlefont.tga (render.backend.R_SkinFrame_LoadExternal: its `base` image id), or the string
	    "generated:<name>" for the procedural textures of R_InitParticleTexture (pixel work, see below).
	The functions of other C files: CL_TraceLine / CL_TracePoint (engine/cl_collision.luau), CL_AllocLightFlash
	(engine/cl_main.luau), R_RTLight_Update / R_CompleteLightPoint / r_refdef / palette_rgb (engine/render.luau),
	R_NewExplosion (engine/r_explosion.luau).
	NOT YET PORTED (logged once when reached): the pixel work of R_InitParticleTexture (the generated particle
	font, nexbeam and blood textures when no image file exists: Xonotic ships particles/particlefont.tga's image
	and particlefont.txt), R_DecalSystem_SplatEntities (gl_rmain.c decal mesh projection: the backend's
	cl_particles.backend.R_DecalSystem_SplatEntities when given), R_Stain's stainmap pixels (gl_rsurf.c; it
	returns at once for worlds without q1 lightmaps, as Xonotic's q3 maps), RSurf_FogVertex (fog), the
	vid.sRGB3D conversions (Image_LinearFloatFromsRGB).
]]
local client = require("./client")
local cmd = require("./cmd")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local fs = require("./fs")
local libc = require("./_port/libc")
local libm = require("./_port/libm")
local mathlib = require("./mathlib")
local matrixlib = require("./matrixlib")

local cl_particles = {}

local R = f32.round
local toint = libc.toint
local rand = libc.rand
local RAND_MAX = libc.RAND_MAX
local band, bor, bxor, rshift = bit32.band, bit32.bor, bit32.bxor, bit32.rshift
local sqrt = math.sqrt
local Con_Printf, Con_DPrintf = console.Con_Printf, console.Con_DPrintf

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- modules that require this one (or are heavy), resolved on first use
local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end
local function HOST(): any
	return lazy("host")
end
local function RENDER(): any
	return lazy("render")
end

-- quakedef.h L165-190 (the !DP_SMALLMEMORY branch)
local MAX_PARTICLEEFFECTNAME = 4096
local MAX_PARTICLEEFFECTINFO = 8192
local MAX_PARTICLETEXTURES = 256
local MAX_PARTICLES = 1048576
local MAX_DECALS = 1048576
local MAX_DLIGHTS = 256
local MAX_QPATH = 128
cl_particles.MAX_PARTICLEEFFECTNAME = MAX_PARTICLEEFFECTNAME
cl_particles.MAX_PARTICLES = MAX_PARTICLES
-- meshqueue.h
-- (MESHQUEUE_TRANSPARENT_BATCHSIZE 256: the batch size of the GL callbacks, no effect on the draw order)
-- client.h porientation_t / pblend_t / ptype_t
local PARTICLE_BILLBOARD, PARTICLE_SPARK, PARTICLE_ORIENTED_DOUBLESIDED, PARTICLE_VBEAM, PARTICLE_HBEAM = 0, 1, 2, 3, 4
local PARTICLE_INVALID = -1
local PBLEND_ALPHA, PBLEND_ADD, PBLEND_INVMOD, PBLEND_INVALID = 0, 1, 2, -1
local pt_dead, pt_alphastatic, pt_static, pt_spark, pt_beam, pt_rain, pt_raindecal = 0, 1, 2, 3, 4, 5, 6
local pt_snow, pt_bubble, pt_blood, pt_smoke, pt_decal, pt_entityparticle, pt_total = 7, 8, 9, 10, 11, 12, 13
cl_particles.PARTICLE = {
	BILLBOARD = PARTICLE_BILLBOARD,
	SPARK = PARTICLE_SPARK,
	ORIENTED_DOUBLESIDED = PARTICLE_ORIENTED_DOUBLESIDED,
	VBEAM = PARTICLE_VBEAM,
	HBEAM = PARTICLE_HBEAM,
	INVALID = PARTICLE_INVALID,
}
cl_particles.PBLEND = { ALPHA = PBLEND_ALPHA, ADD = PBLEND_ADD, INVMOD = PBLEND_INVMOD, INVALID = PBLEND_INVALID }
cl_particles.pt = {
	dead = pt_dead,
	alphastatic = pt_alphastatic,
	static = pt_static,
	spark = pt_spark,
	beam = pt_beam,
	rain = pt_rain,
	raindecal = pt_raindecal,
	snow = pt_snow,
	bubble = pt_bubble,
	blood = pt_blood,
	smoke = pt_smoke,
	decal = pt_decal,
	entityparticle = pt_entityparticle,
	total = pt_total,
}
-- client.h effectnameindex_t
local EFFECT_TE_GUNSHOT, EFFECT_TE_GUNSHOTQUAD, EFFECT_TE_SPIKE, EFFECT_TE_SPIKEQUAD = 1, 2, 3, 4
local EFFECT_TE_SUPERSPIKE, EFFECT_TE_SUPERSPIKEQUAD, EFFECT_TE_WIZSPIKE, EFFECT_TE_KNIGHTSPIKE = 5, 6, 7, 8
local EFFECT_TE_EXPLOSION, EFFECT_TE_EXPLOSIONQUAD, EFFECT_TE_TAREXPLOSION, EFFECT_TE_TELEPORT = 9, 10, 11, 12
local EFFECT_TE_LAVASPLASH, EFFECT_TE_SMALLFLASH, EFFECT_TE_FLAMEJET, EFFECT_EF_FLAME = 13, 14, 15, 16
local EFFECT_TE_BLOOD, EFFECT_TE_SPARK, EFFECT_TE_PLASMABURN, EFFECT_TE_TEI_G3 = 17, 18, 19, 20
local EFFECT_TE_TEI_SMOKE, EFFECT_TE_TEI_BIGEXPLOSION, EFFECT_TE_TEI_PLASMAHIT, EFFECT_EF_STARDUST = 21, 22, 23, 24
local EFFECT_TR_ROCKET, EFFECT_TR_GRENADE, EFFECT_TR_BLOOD, EFFECT_TR_WIZSPIKE = 25, 26, 27, 28
local EFFECT_TR_SLIGHTBLOOD, EFFECT_TR_KNIGHTSPIKE, EFFECT_TR_VORESPIKE, EFFECT_TR_NEHAHRASMOKE = 29, 30, 31, 32
local EFFECT_TR_NEXUIZPLASMA, EFFECT_TR_GLOWTRAIL, EFFECT_SVC_PARTICLE, EFFECT_TOTAL = 33, 34, 35, 36
-- bspfile.h
local SUPERCONTENTS_SOLID, SUPERCONTENTS_WATER, SUPERCONTENTS_SLIME, SUPERCONTENTS_LAVA = 0x01, 0x02, 0x04, 0x08
local SUPERCONTENTS_SKY, SUPERCONTENTS_NODROP = 0x10, 0x80
local SUPERCONTENTS_LIQUIDSMASK = bor(SUPERCONTENTS_LAVA, SUPERCONTENTS_SLIME, SUPERCONTENTS_WATER)
local Q3SURFACEFLAG_NOIMPACT, Q3SURFACEFLAG_NOMARKS = 16, 32
-- world.h
local MOVE_NORMAL, MOVE_NOMONSTERS, MOVE_WORLDONLY = 0, 1, 3
-- r_textures.h
local TEXF_ALPHA, TEXF_RGBMULTIPLYBYALPHA, TEXF_FORCELINEAR = 0x01, 0x04, 0x80
-- client.h / r_shadow.h
local LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE = 1, 2
local LP_LIGHTMAP, LP_RTWORLD, LP_DYNLIGHT = 1, 2, 4
-- client.h r_stat_t (r_refdef.stats indices)
local r_stat_particles, r_stat_drawndecals, r_stat_totaldecals = 12, 13, 14
-- meshqueue.h dptransparentsortcategory_t
local TRANSPARENTSORT_SKY, TRANSPARENTSORT_DISTANCE = 0, 1 -- (TRANSPARENTSORT_HUD 2: the default case)
-- quakedef.h gamemode_t: this engine runs Xonotic (GAME_PRYDON / GAME_GOODVSBAD2 branches are never taken)
local GAME_XONOTIC, GAME_PRYDON, GAME_GOODVSBAD2 = 1, 2, 3
local gamemode = GAME_XONOTIC
local M_PI = 3.14159265358979323846 -- mathlib.h
local NUMVERTEXNORMALS = 162 -- mathlib.h

-- a C array initializer: element i at [i] (0-based)
local function zerobased<T>(list: { T }): { [number]: T }
	local t: { [number]: T } = {}
	for i, v in list do
		t[i - 1] = v
	end
	return t
end

-- C min / max / bound macros (mathlib.h): the second operand when the comparison is false
local function cmin(a: number, b: number): number
	return if a < b then a else b
end
local function bound(mn: number, num: number, mx: number): number
	return if num >= mn then (if num < mx then num else mx) else mn
end

-- mathlib.h lhrandom(MIN,MAX) with int / double operands (double arithmetic)
local function lhrandom(mn: number, mx: number): number
	return ((rand() + 0.5) / (RAND_MAX + 1)) * (mx - mn) + mn
end
-- lhrandom with float operands: (MAX)-(MIN) is a float subtraction, the rest double
local function lhrandomf(mn: number, mx: number): number
	return ((rand() + 0.5) / (RAND_MAX + 1)) * R(mx - mn) + mn
end
cl_particles.lhrandom = lhrandom

-- mathlib.h DotProduct (float)
local function DotProduct(a: { number }, b: { number }): number
	return R(R(R(a[1] * b[1]) + R(a[2] * b[2])) + R(a[3] * b[3]))
end
-- mathlib.h VectorLength: sqrt((double)DotProduct(a, a)) (a double)
local function VectorLength(a: { number }): number
	return sqrt(DotProduct(a, a))
end
-- mathlib.h VectorDistance2 (float)
local function VectorDistance2(a: { number }, b: { number }): number
	local x, y, z = R(a[1] - b[1]), R(a[2] - b[2]), R(a[3] - b[3])
	return R(R(R(x * x) + R(y * y)) + R(z * z))
end
-- mathlib.h VectorMA (float)
local function VectorMA(a: { number }, scale: number, b: { number }, c: { number })
	c[1] = R(a[1] + R(scale * b[1]))
	c[2] = R(a[2] + R(scale * b[2]))
	c[3] = R(a[3] + R(scale * b[3]))
end
-- mathlib.h VectorMAM (float)
local function VectorMAM(s1: number, b1: { number }, s2: number, b2: { number }, c: { number })
	c[1] = R(R(s1 * b1[1]) + R(s2 * b2[1]))
	c[2] = R(R(s1 * b1[2]) + R(s2 * b2[2]))
	c[3] = R(R(s1 * b1[3]) + R(s2 * b2[3]))
end
-- mathlib.h VectorMAMAM
local function VectorMAMAM(
	s1: number,
	b1: { number },
	s2: number,
	b2: { number },
	s3: number,
	b3: { number },
	c: { number }
)
	for k = 1, 3 do
		c[k] = R(R(R(s1 * b1[k]) + R(s2 * b2[k])) + R(s3 * b3[k]))
	end
end
-- mathlib.h VectorMAMAMAM
local function VectorMAMAMAM(
	s1: number,
	b1: { number },
	s2: number,
	b2: { number },
	s3: number,
	b3: { number },
	s4: number,
	b4: { number },
	c: { number }
)
	for k = 1, 3 do
		c[k] = R(R(R(R(s1 * b1[k]) + R(s2 * b2[k])) + R(s3 * b3[k])) + R(s4 * b4[k]))
	end
end
-- mathlib.h VectorLerp with the double constant 0.5: v1 + 0.5 * (v2 - v1) in double, stored float
local function VectorLerpHalf(v1: { number }, v2: { number }, c: { number })
	c[1] = R(v1[1] + 0.5 * R(v2[1] - v1[1]))
	c[2] = R(v1[2] + 0.5 * R(v2[2] - v1[2]))
	c[3] = R(v1[3] + 0.5 * R(v2[3] - v1[3]))
end
-- mathlib.h CrossProduct (float)
local function CrossProduct(a: { number }, b: { number }, c: { number })
	c[1] = R(R(a[2] * b[3]) - R(a[3] * b[2]))
	c[2] = R(R(a[3] * b[1]) - R(a[1] * b[3]))
	c[3] = R(R(a[1] * b[2]) - R(a[2] * b[1]))
end
local VectorNormalize = mathlib.VectorNormalize
local VectorNormalize2 = mathlib.VectorNormalize2
-- port: mathlib.c VectorNormalizeLength L763-780 @xonotic-v0.8.6
local function VectorNormalizeLength(v: { number }): number
	local length = R(R(R(v[1] * v[1]) + R(v[2] * v[2])) + R(v[3] * v[3]))
	length = R(sqrt(length))
	if length ~= 0 then
		local ilength = R(1 / length)
		v[1] = R(v[1] * ilength)
		v[2] = R(v[2] * ilength)
		v[3] = R(v[3] * ilength)
	end
	return length
end
-- mathlib.h VectorRandom: a random point in the unit sphere (each component lhrandom(-1, 1) stored float)
local function VectorRandom(v: { number })
	repeat
		v[1] = R(lhrandom(-1, 1))
		v[2] = R(lhrandom(-1, 1))
		v[3] = R(lhrandom(-1, 1))
	until not (DotProduct(v, v) > 1)
end
cl_particles.VectorRandom = VectorRandom

-- conversions to the C member types
local function uchar(x: number): number -- unsigned char = (float or int) value: truncated, low 8 bits
	return band(toint(x), 255)
end
local function short(x: number): number -- short = float: truncated, low 16 bits signed
	local v = band(toint(x), 0xFFFF)
	return if v >= 0x8000 then v - 0x10000 else v
end
local function schar(x: number): number -- signed char
	local v = band(toint(x), 0xFF)
	return if v >= 0x80 then v - 0x100 else v
end
local function int32(x: number): number -- (int) of an unsigned int / long value: low 32 bits signed
	local v = x % 4294967296
	return if v >= 2147483648 then v - 4294967296 else v
end
local function uint32(x: number): number
	return x % 4294967296
end

-- the cvar objects (host.cv by C variable name; read per call, never cached across hosts)
local function CV(): any
	return HOST().cv
end

-- #define CL_PointSuperContents(point) (cl_collision.h L17)
local function CL_PointSuperContents(point: { number }): number
	local v = cvar.Cvar_FindVar("sv_gameplayfix_swiminbmodels")
	local swim = if v then v.integer else 1
	local trace = lazy("cl_collision").CL_TracePoint(
		point,
		if swim ~= 0 then MOVE_NOMONSTERS else MOVE_WORLDONLY,
		nil,
		0,
		0,
		0,
		true,
		false,
		nil,
		false
	)
	return trace.startsupercontents
end
cl_particles.CL_PointSuperContents = CL_PointSuperContents

local function extendmovelength(): number
	return lazy("collision").cv.collision_extendmovelength.value
end

-- must match ptype_t values
cl_particles.particletype = zerobased({
	{ blendmode = PBLEND_INVALID, orientation = PARTICLE_INVALID, lighting = false }, --pt_dead (should never happen)
	{ blendmode = PBLEND_ALPHA, orientation = PARTICLE_BILLBOARD, lighting = false }, --pt_alphastatic
	{ blendmode = PBLEND_ADD, orientation = PARTICLE_BILLBOARD, lighting = false }, --pt_static
	{ blendmode = PBLEND_ADD, orientation = PARTICLE_SPARK, lighting = false }, --pt_spark
	{ blendmode = PBLEND_ADD, orientation = PARTICLE_HBEAM, lighting = false }, --pt_beam
	{ blendmode = PBLEND_ADD, orientation = PARTICLE_SPARK, lighting = false }, --pt_rain
	{ blendmode = PBLEND_ADD, orientation = PARTICLE_ORIENTED_DOUBLESIDED, lighting = false }, --pt_raindecal
	{ blendmode = PBLEND_ADD, orientation = PARTICLE_BILLBOARD, lighting = false }, --pt_snow
	{ blendmode = PBLEND_ADD, orientation = PARTICLE_BILLBOARD, lighting = false }, --pt_bubble
	{ blendmode = PBLEND_INVMOD, orientation = PARTICLE_BILLBOARD, lighting = false }, --pt_blood
	{ blendmode = PBLEND_ADD, orientation = PARTICLE_BILLBOARD, lighting = false }, --pt_smoke
	{ blendmode = PBLEND_INVMOD, orientation = PARTICLE_ORIENTED_DOUBLESIDED, lighting = false }, --pt_decal
	{ blendmode = PBLEND_ALPHA, orientation = PARTICLE_BILLBOARD, lighting = false }, --pt_entityparticle
}) :: { [number]: { blendmode: number, orientation: number, lighting: boolean } }
local particletype = cl_particles.particletype

local PARTICLEEFFECT_UNDERWATER = 1
local PARTICLEEFFECT_NOTUNDERWATER = 2
local PARTICLEEFFECT_DEFINED = 2147483648

-- particleeffectinfo_t (C arrays are 1-based here: color[0] is color[1])
export type EffectInfo = {
	effectnameindex: number,
	flags: number,
	particleaccumulator: number,
	countabsolute: number,
	countmultiplier: number,
	trailspacing: number,
	particletype: number,
	blendmode: number,
	orientation: number,
	color: { number }, -- unsigned int[2]
	tex: { number },
	size: { number },
	alpha: { number },
	time: { number },
	gravity: number,
	bounce: number,
	airfriction: number,
	liquidfriction: number,
	stretchfactor: number,
	originoffset: { number },
	relativeoriginoffset: { number },
	velocityoffset: { number },
	relativevelocityoffset: { number },
	originjitter: { number },
	velocityjitter: { number },
	velocitymultiplier: number,
	lightradiusstart: number,
	lightradiusfade: number,
	lighttime: number,
	lightcolor: { number },
	lightshadow: boolean,
	lightcubemapnum: number,
	lightcorona: { number },
	staincolor: { number }, -- unsigned int[2]
	staintex: { number },
	stainalpha: { number },
	stainsize: { number },
	rotate: { number },
}

-- char particleeffectname[MAX_PARTICLEEFFECTNAME][64] (0-based, "" = empty)
cl_particles.particleeffectname = {} :: { [number]: string }
local particleeffectname = cl_particles.particleeffectname
cl_particles.numparticleeffectinfo = 0
-- particleeffectinfo_t particleeffectinfo[MAX_PARTICLEEFFECTINFO] (0-based, nil = zeroed)
cl_particles.particleeffectinfo = {} :: { [number]: EffectInfo }
local particleeffectinfo = cl_particles.particleeffectinfo

-- static int particlepalette[256] (0-based; r_part_start fills it from palette_rgb)
cl_particles.particlepalette = table.create(256, 0) :: { [number]: number }
local particlepalette = cl_particles.particlepalette
for i = 0, 255 do
	particlepalette[i] = 0
end

local ramp1 = zerobased({ 0x6f, 0x6d, 0x6b, 0x69, 0x67, 0x65, 0x63, 0x61 })
local ramp2 = zerobased({ 0x6f, 0x6e, 0x6d, 0x6c, 0x6b, 0x6a, 0x68, 0x66 })
local ramp3 = zerobased({ 0x6d, 0x6b, 6, 5, 4, 3, 0, 0 })

-- particletexture_t is a rectangle in the particlefonttexture
export type ParticleTexture = { texture: any, s1: number, t1: number, s2: number, t2: number }
cl_particles.particletexture = {} :: { [number]: ParticleTexture }
local particletexture = cl_particles.particletexture
for i = 0, MAX_PARTICLETEXTURES - 1 do
	particletexture[i] = { texture = nil, s1 = 0, t1 = 0, s2 = 0, t2 = 0 }
end
cl_particles.decalskinframe = nil :: any
local particlefonttexture: any = nil

-- texture numbers in particle font
local tex_smoke = zerobased({ 0, 1, 2, 3, 4, 5, 6, 7 })
local tex_bulletdecal = zerobased({ 8, 9, 10, 11, 12, 13, 14, 15 })
local tex_blooddecal = zerobased({ 16, 17, 18, 19, 20, 21, 22, 23 })
local tex_bloodparticle = zerobased({ 24, 25, 26, 27, 28, 29, 30, 31 })
local tex_rainsplash = 32
local tex_particle = 63
local tex_bubble = 62
local tex_raindrop = 61
local tex_beam = 60
cl_particles.tex = {
	smoke = tex_smoke,
	bulletdecal = tex_bulletdecal,
	blooddecal = tex_blooddecal,
	bloodparticle = tex_bloodparticle,
	rainsplash = tex_rainsplash,
	particle = tex_particle,
	bubble = tex_bubble,
	raindrop = tex_raindrop,
	beam = tex_beam,
}

-- particleeffectinfo_t baselineparticleeffectinfo (a fresh copy each call: *info = baseline)
local function baselineparticleeffectinfo(): EffectInfo
	return {
		effectnameindex = 0,
		flags = 0,
		particleaccumulator = 0.0,
		countabsolute = 0.0,
		countmultiplier = 0.0,
		trailspacing = 0.0,
		particletype = pt_alphastatic,
		blendmode = PBLEND_ALPHA,
		orientation = PARTICLE_BILLBOARD,
		color = { 0xFFFFFF, 0xFFFFFF },
		tex = {
			63,
			63 --[[ tex_particle ]],
		},
		size = { 1, 1, 0.0 },
		alpha = { 0.0, 256.0, 256.0 },
		time = { 16777216.0, 16777216.0 },
		gravity = 0.0,
		bounce = 0.0,
		airfriction = 0.0,
		liquidfriction = 0.0,
		stretchfactor = 1.0,
		originoffset = { 0.0, 0.0, 0.0 },
		relativeoriginoffset = { 0.0, 0.0, 0.0 },
		velocityoffset = { 0.0, 0.0, 0.0 },
		relativevelocityoffset = { 0.0, 0.0, 0.0 },
		originjitter = { 0.0, 0.0, 0.0 },
		velocityjitter = { 0.0, 0.0, 0.0 },
		velocitymultiplier = 0.0,
		lightradiusstart = 0.0,
		lightradiusfade = 0.0,
		lighttime = 16777216.0,
		lightcolor = { 1.0, 1.0, 1.0 },
		lightshadow = true,
		lightcubemapnum = 0,
		lightcorona = { 1.0, R(0.25) },
		staincolor = { 0xFFFFFFFF, 0xFFFFFFFF }, -- (unsigned int)-1
		staintex = { -1, -1 },
		stainalpha = { 1.0, 1.0 },
		stainsize = { 2.0, 2.0 },
		rotate = { 0.0, 360.0, 0.0, 0.0 },
	}
end
cl_particles.baselineparticleeffectinfo = baselineparticleeffectinfo

-- cvar_t definitions of cl_particles.c L277-311 and L2010-2015: { C variable, flags, name, default, description }
local CVAR_SAVE = cvar.CVAR_SAVE
cl_particles.CVARS = {
	{ "cl_particles", CVAR_SAVE, "cl_particles", "1", "enables particle effects" },
	{ "cl_particles_quality", CVAR_SAVE, "cl_particles_quality", "1", "multiplies number of particles" },
	{ "cl_particles_alpha", CVAR_SAVE, "cl_particles_alpha", "1", "multiplies opacity of particles" },
	{ "cl_particles_size", CVAR_SAVE, "cl_particles_size", "1", "multiplies particle size" },
	{
		"cl_particles_quake",
		CVAR_SAVE,
		"cl_particles_quake",
		"0",
		"makes particle effects look mostly like the ones in Quake",
	},
	{ "cl_particles_blood", CVAR_SAVE, "cl_particles_blood", "1", "enables blood effects" },
	{
		"cl_particles_blood_alpha",
		CVAR_SAVE,
		"cl_particles_blood_alpha",
		"1",
		"opacity of blood, does not affect decals",
	},
	{ "cl_particles_blood_decal_alpha", CVAR_SAVE, "cl_particles_blood_decal_alpha", "1", "opacity of blood decal" },
	{
		"cl_particles_blood_decal_scalemin",
		CVAR_SAVE,
		"cl_particles_blood_decal_scalemin",
		"1.5",
		"minimal random scale of decal",
	},
	{
		"cl_particles_blood_decal_scalemax",
		CVAR_SAVE,
		"cl_particles_blood_decal_scalemax",
		"2",
		"maximal random scale of decal",
	},
	{
		"cl_particles_blood_bloodhack",
		CVAR_SAVE,
		"cl_particles_blood_bloodhack",
		"1",
		"make certain quake particle() calls create blood effects instead",
	},
	{ "cl_particles_bulletimpacts", CVAR_SAVE, "cl_particles_bulletimpacts", "1", "enables bulletimpact effects" },
	{
		"cl_particles_explosions_sparks",
		CVAR_SAVE,
		"cl_particles_explosions_sparks",
		"1",
		"enables sparks from explosions",
	},
	{
		"cl_particles_explosions_shell",
		CVAR_SAVE,
		"cl_particles_explosions_shell",
		"0",
		"enables polygonal shell from explosions",
	},
	{ "cl_particles_rain", CVAR_SAVE, "cl_particles_rain", "1", "enables rain effects" },
	{ "cl_particles_snow", CVAR_SAVE, "cl_particles_snow", "1", "enables snow effects" },
	{ "cl_particles_smoke", CVAR_SAVE, "cl_particles_smoke", "1", "enables smoke (used by multiple effects)" },
	{ "cl_particles_smoke_alpha", CVAR_SAVE, "cl_particles_smoke_alpha", "0.5", "smoke brightness" },
	{
		"cl_particles_smoke_alphafade",
		CVAR_SAVE,
		"cl_particles_smoke_alphafade",
		"0.55",
		"brightness fade per second",
	},
	{ "cl_particles_sparks", CVAR_SAVE, "cl_particles_sparks", "1", "enables sparks (used by multiple effects)" },
	{
		"cl_particles_bubbles",
		CVAR_SAVE,
		"cl_particles_bubbles",
		"1",
		"enables bubbles (used by multiple effects)",
	},
	{
		"cl_particles_visculling",
		CVAR_SAVE,
		"cl_particles_visculling",
		"0",
		"perform a costly check if each particle is visible before drawing",
	},
	{
		"cl_particles_collisions",
		CVAR_SAVE,
		"cl_particles_collisions",
		"1",
		"allow costly collision detection on particles (sparks that bounce, particles not going through walls, blood hitting surfaces, etc)",
	},
	{
		"cl_particles_forcetraileffects",
		0,
		"cl_particles_forcetraileffects",
		"0",
		"force trails to be displayed even if a non-trail draw primitive was used (debug/compat feature)",
	},
	{ "cl_decals", CVAR_SAVE, "cl_decals", "1", "enables decals (bullet holes, blood, etc)" },
	{
		"cl_decals_visculling",
		CVAR_SAVE,
		"cl_decals_visculling",
		"1",
		"perform a very cheap check if each decal is visible before drawing",
	},
	{ "cl_decals_time", CVAR_SAVE, "cl_decals_time", "20", "how long before decals start to fade away" },
	{ "cl_decals_fadetime", CVAR_SAVE, "cl_decals_fadetime", "1", "how long decals take to fade away" },
	{ "cl_decals_newsystem", CVAR_SAVE, "cl_decals_newsystem", "1", "enables new advanced decal system" },
	{
		"cl_decals_newsystem_intensitymultiplier",
		CVAR_SAVE,
		"cl_decals_newsystem_intensitymultiplier",
		"2",
		"boosts intensity of decals (because the distance fade can make them hard to see otherwise)",
	},
	{
		"cl_decals_newsystem_immediatebloodstain",
		CVAR_SAVE,
		"cl_decals_newsystem_immediatebloodstain",
		"2",
		"0: no on-spawn blood stains; 1: on-spawn blood stains for pt_blood; 2: always use on-spawn blood stains",
	},
	{
		"cl_decals_newsystem_bloodsmears",
		CVAR_SAVE,
		"cl_decals_newsystem_bloodsmears",
		"1",
		"enable use of particle velocity as decal projection direction rather than surface normal",
	},
	{
		"cl_decals_models",
		CVAR_SAVE,
		"cl_decals_models",
		"0",
		"enables decals on animated models (if newsystem is also 1)",
	},
	{
		"cl_decals_bias",
		CVAR_SAVE,
		"cl_decals_bias",
		"0.125",
		"distance to bias decals from surface to prevent depth fighting",
	},
	{
		"cl_decals_max",
		CVAR_SAVE,
		"cl_decals_max",
		"4096",
		"maximum number of decals allowed to exist in the world at once",
	},
	{ "r_drawparticles", 0, "r_drawparticles", "1", "enables drawing of particles" },
	{
		"r_drawparticles_drawdistance",
		CVAR_SAVE,
		"r_drawparticles_drawdistance",
		"2000",
		"particles further than drawdistance*size will not be drawn",
	},
	{
		"r_drawparticles_nearclip_min",
		CVAR_SAVE,
		"r_drawparticles_nearclip_min",
		"4",
		"particles closer than drawnearclip_min will not be drawn",
	},
	{
		"r_drawparticles_nearclip_max",
		CVAR_SAVE,
		"r_drawparticles_nearclip_max",
		"4",
		"particles closer than drawnearclip_min will be faded",
	},
	{ "r_drawdecals", 0, "r_drawdecals", "1", "enables drawing of decals" },
	{
		"r_drawdecals_drawdistance",
		CVAR_SAVE,
		"r_drawdecals_drawdistance",
		"500",
		"decals further than drawdistance*size will not be drawn",
	},
} :: { { any } }

-- Cvar_RegisterVariable(&<var>) of one cvar_t above into host.cv
local function reg(var: string)
	for _, d in cl_particles.CVARS do
		if d[1] == var then
			local hcv = HOST().cv
			local c = hcv[var]
			if not c then
				c = cvar.static(d[2], d[3], d[4], d[5])
				hcv[var] = c
			end
			cvar.Cvar_RegisterVariable(c)
			return
		end
	end
	error("cl_particles: no cvar_t " .. var, 0)
end

-- strtol(s, NULL, 0) (glibc): leading space, sign, base 16 after 0x / 0X, 8 after a leading 0, else 10; the long
-- result clamped to LONG_MIN / LONG_MAX (the caller converts it to its int / unsigned int / float)
local function strtol0(s0: string): number
	local s = libc.cstr(s0)
	local i, n = 1, #s
	local function sp(c: number?): boolean
		return c == 32 or (c ~= nil and c >= 9 and c <= 13)
	end
	while i <= n and sp(string.byte(s, i)) do
		i += 1
	end
	local neg = false
	local c = string.byte(s, i)
	if c == 43 or c == 45 then
		neg = c == 45
		i += 1
	end
	local base = 10
	local function digit(ch: number?): number
		if ch == nil then
			return 99
		elseif ch >= 48 and ch <= 57 then
			return ch - 48
		elseif ch >= 97 and ch <= 122 then
			return ch - 87
		elseif ch >= 65 and ch <= 90 then
			return ch - 55
		end
		return 99
	end
	if string.byte(s, i) == 48 then
		local x = string.byte(s, i + 1)
		if (x == 120 or x == 88) and digit(string.byte(s, i + 2)) < 16 then
			base = 16
			i += 2
		else
			base = 8
		end
	end
	local v = 0
	while i <= n do
		local d = digit(string.byte(s, i))
		if d >= base then
			break
		end
		v = v * base + d
		i += 1
	end
	if neg then
		v = -v
	end
	if v > 9223372036854775807 then
		v = 9223372036854775807
	elseif v < -9223372036854775808 then
		v = -9223372036854775808
	end
	return v
end
cl_particles.strtol0 = strtol0

-- strlcpy(dst, src, size): at most size - 1 characters
local function strlcpy(src: string, size: number): string
	if #src >= size then
		return string.sub(src, 1, size - 1)
	end
	return src
end

-- port: cl_particles.c CL_Particles_ParseEffectInfo L314-478 @xonotic-v0.8.6 (the checkparms `break` leaves the
-- whole parse loop, as the C macro inside the for (linenumber) loop does)
local function CL_Particles_ParseEffectInfo(textstart: string, filename: string)
	local argc
	local i
	local linenumber
	local info: EffectInfo? = nil
	local text: number? = 1
	local argv: { string } = {}
	linenumber = 1
	while true do
		argc = 0
		for k = 1, 16 do
			argv[k] = ""
		end
		while true do
			local ok, nt = common.COM_ParseToken_Simple(textstart, text, true, false, true)
			text = nt
			if not ok then
				return
			end
			if common.com_token == "\n" then
				break
			end
			if argc < 16 then
				argv[argc + 1] = strlcpy(common.com_token, 1024)
				argc += 1
			end
		end
		local stop = false
		repeat
			if argc < 1 then
				break
			end
			local function checkparms(n: number): boolean
				if argc ~= n then
					Con_Printf(
						"%s:%i: error while parsing: %s given %i parameters, should be %i parameters\n",
						filename,
						linenumber,
						argv[1],
						argc,
						n
					)
					stop = true
					return false
				end
				return true
			end
			local function readints(array: { number }, n: number, conv: (number) -> number): boolean
				if not checkparms(n + 1) then
					return false
				end
				for ai = 0, argc - 2 do
					array[ai + 1] = conv(strtol0(argv[2 + ai]))
				end
				return true
			end
			local function readfloats(array: { number }, n: number): boolean
				if not checkparms(n + 1) then
					return false
				end
				for ai = 0, argc - 2 do
					array[ai + 1] = R(libc.atof(argv[2 + ai]))
				end
				return true
			end
			local function readfloat(): number?
				if not checkparms(2) then
					return nil
				end
				return R(libc.atof(argv[2]))
			end
			local a0 = argv[1]
			if a0 == "effect" then
				local effectnameindex
				if not checkparms(2) then
					break
				end
				if cl_particles.numparticleeffectinfo >= MAX_PARTICLEEFFECTINFO then
					Con_Printf("%s:%i: too many effects!\n", filename, linenumber)
					stop = true
					break
				end
				effectnameindex = 1
				while effectnameindex < MAX_PARTICLEEFFECTNAME do
					local nm = particleeffectname[effectnameindex]
					if nm ~= "" then
						if nm == argv[2] then
							break
						end
					else
						particleeffectname[effectnameindex] = strlcpy(argv[2], 64)
						break
					end
					effectnameindex += 1
				end
				-- if we run out of names, abort
				if effectnameindex == MAX_PARTICLEEFFECTNAME then
					Con_Printf("%s:%i: too many effects!\n", filename, linenumber)
					stop = true
					break
				end
				i = 0
				while i < cl_particles.numparticleeffectinfo do
					info = particleeffectinfo[i]
					local inf = info :: EffectInfo
					if band(inf.flags, PARTICLEEFFECT_DEFINED) == 0 then
						if inf.effectnameindex == effectnameindex then
							break
						end
					end
					i += 1
				end
				if i < cl_particles.numparticleeffectinfo then
					break -- continue
				end
				-- copy entire info from baseline, then fix up the nameindex
				local newinfo = baselineparticleeffectinfo()
				newinfo.effectnameindex = effectnameindex
				particleeffectinfo[cl_particles.numparticleeffectinfo] = newinfo
				cl_particles.numparticleeffectinfo += 1
				info = newinfo
				break -- continue
			elseif info == nil then
				Con_Printf("%s:%i: command %s encountered before effect\n", filename, linenumber, a0)
				stop = true
				break
			end
			local inf = info :: EffectInfo
			inf.flags = bor(inf.flags, PARTICLEEFFECT_DEFINED)
			local f: number?
			if a0 == "countabsolute" then
				f = readfloat()
				if f then
					inf.countabsolute = f
				end
			elseif a0 == "count" then
				f = readfloat()
				if f then
					inf.countmultiplier = f
				end
			elseif a0 == "type" then
				if not checkparms(2) then
					break
				end
				local a1 = argv[2]
				if a1 == "alphastatic" then
					inf.particletype = pt_alphastatic
				elseif a1 == "static" then
					inf.particletype = pt_static
				elseif a1 == "spark" then
					inf.particletype = pt_spark
				elseif a1 == "beam" then
					inf.particletype = pt_beam
				elseif a1 == "rain" then
					inf.particletype = pt_rain
				elseif a1 == "raindecal" then
					inf.particletype = pt_raindecal
				elseif a1 == "snow" then
					inf.particletype = pt_snow
				elseif a1 == "bubble" then
					inf.particletype = pt_bubble
				elseif a1 == "blood" then
					inf.particletype = pt_blood
					inf.gravity = 1
				elseif a1 == "smoke" then
					inf.particletype = pt_smoke
				elseif a1 == "decal" then
					inf.particletype = pt_decal
				elseif a1 == "entityparticle" then
					inf.particletype = pt_entityparticle
				else
					Con_Printf("%s:%i: unrecognized particle type %s\n", filename, linenumber, a1)
				end
				inf.blendmode = particletype[inf.particletype].blendmode
				inf.orientation = particletype[inf.particletype].orientation
			elseif a0 == "blend" then
				if not checkparms(2) then
					break
				end
				local a1 = argv[2]
				if a1 == "alpha" then
					inf.blendmode = PBLEND_ALPHA
				elseif a1 == "add" then
					inf.blendmode = PBLEND_ADD
				elseif a1 == "invmod" then
					inf.blendmode = PBLEND_INVMOD
				else
					Con_Printf("%s:%i: unrecognized blendmode %s\n", filename, linenumber, a1)
				end
			elseif a0 == "orientation" then
				if not checkparms(2) then
					break
				end
				local a1 = argv[2]
				if a1 == "billboard" then
					inf.orientation = PARTICLE_BILLBOARD
				elseif a1 == "spark" then
					inf.orientation = PARTICLE_SPARK
				elseif a1 == "oriented" then
					inf.orientation = PARTICLE_ORIENTED_DOUBLESIDED
				elseif a1 == "beam" then
					inf.orientation = PARTICLE_HBEAM
				else
					Con_Printf("%s:%i: unrecognized orientation %s\n", filename, linenumber, a1)
				end
			elseif a0 == "color" then
				readints(inf.color, 2, uint32)
			elseif a0 == "tex" then
				readints(inf.tex, 2, int32)
			elseif a0 == "size" then
				readfloats(inf.size, 2)
			elseif a0 == "sizeincrease" then
				f = readfloat()
				if f then
					inf.size[3] = f
				end
			elseif a0 == "alpha" then
				readfloats(inf.alpha, 3)
			elseif a0 == "time" then
				readfloats(inf.time, 2)
			elseif a0 == "gravity" then
				f = readfloat()
				if f then
					inf.gravity = f
				end
			elseif a0 == "bounce" then
				f = readfloat()
				if f then
					inf.bounce = f
				end
			elseif a0 == "airfriction" then
				f = readfloat()
				if f then
					inf.airfriction = f
				end
			elseif a0 == "liquidfriction" then
				f = readfloat()
				if f then
					inf.liquidfriction = f
				end
			elseif a0 == "originoffset" then
				readfloats(inf.originoffset, 3)
			elseif a0 == "relativeoriginoffset" then
				readfloats(inf.relativeoriginoffset, 3)
			elseif a0 == "velocityoffset" then
				readfloats(inf.velocityoffset, 3)
			elseif a0 == "relativevelocityoffset" then
				readfloats(inf.relativevelocityoffset, 3)
			elseif a0 == "originjitter" then
				readfloats(inf.originjitter, 3)
			elseif a0 == "velocityjitter" then
				readfloats(inf.velocityjitter, 3)
			elseif a0 == "velocitymultiplier" then
				f = readfloat()
				if f then
					inf.velocitymultiplier = f
				end
			elseif a0 == "lightradius" then
				f = readfloat()
				if f then
					inf.lightradiusstart = f
				end
			elseif a0 == "lightradiusfade" then
				f = readfloat()
				if f then
					inf.lightradiusfade = f
				end
			elseif a0 == "lighttime" then
				f = readfloat()
				if f then
					inf.lighttime = f
				end
			elseif a0 == "lightcolor" then
				readfloats(inf.lightcolor, 3)
			elseif a0 == "lightshadow" then
				if not checkparms(2) then
					break
				end
				inf.lightshadow = int32(strtol0(argv[2])) ~= 0
			elseif a0 == "lightcubemapnum" then
				if not checkparms(2) then
					break
				end
				inf.lightcubemapnum = int32(strtol0(argv[2]))
			elseif a0 == "lightcorona" then
				-- (readints into a float array: the long converted to float)
				readints(inf.lightcorona, 2, R)
			elseif a0 == "underwater" then
				if not checkparms(1) then
					break
				end
				inf.flags = bor(inf.flags, PARTICLEEFFECT_UNDERWATER)
			elseif a0 == "notunderwater" then
				if not checkparms(1) then
					break
				end
				inf.flags = bor(inf.flags, PARTICLEEFFECT_NOTUNDERWATER)
			elseif a0 == "trailspacing" then
				f = readfloat()
				if f then
					inf.trailspacing = f
					if inf.trailspacing > 0 then
						inf.countmultiplier = R(1.0 / inf.trailspacing)
					end
				end
			elseif a0 == "stretchfactor" then
				f = readfloat()
				if f then
					inf.stretchfactor = f
				end
			elseif a0 == "staincolor" then
				readints(inf.staincolor, 2, uint32)
			elseif a0 == "stainalpha" then
				readfloats(inf.stainalpha, 2)
			elseif a0 == "stainsize" then
				readfloats(inf.stainsize, 2)
			elseif a0 == "staintex" then
				readints(inf.staintex, 2, int32)
			elseif a0 == "stainless" then
				inf.staintex[1] = -2
				inf.staincolor[1] = 0xFFFFFFFF
				inf.staincolor[2] = 0xFFFFFFFF
				inf.stainalpha[1] = 1
				inf.stainalpha[2] = 1
				inf.stainsize[1] = 2
				inf.stainsize[2] = 2
			elseif a0 == "rotate" then
				readfloats(inf.rotate, 4)
			else
				Con_Printf("%s:%i: skipping unknown command %s\n", filename, linenumber, a0)
			end
		until true
		if stop then
			return
		end
		linenumber += 1
	end
end
cl_particles.CL_Particles_ParseEffectInfo = CL_Particles_ParseEffectInfo

-- port: cl_particles.c CL_ParticleEffectIndexForName L480-487 @xonotic-v0.8.6
function cl_particles.CL_ParticleEffectIndexForName(name: string): number
	local i = 1
	while i < MAX_PARTICLEEFFECTNAME and particleeffectname[i] ~= "" do
		if particleeffectname[i] == name then
			return i
		end
		i += 1
	end
	return 0
end

-- port: cl_particles.c CL_ParticleEffectNameForIndex L489-494 @xonotic-v0.8.6
function cl_particles.CL_ParticleEffectNameForIndex(i: number): string?
	if i < 1 or i >= MAX_PARTICLEEFFECTNAME then
		return nil
	end
	return particleeffectname[i]
end

-- MUST match effectnameindex_t in client.h
local standardeffectnames = zerobased({
	"",
	"TE_GUNSHOT",
	"TE_GUNSHOTQUAD",
	"TE_SPIKE",
	"TE_SPIKEQUAD",
	"TE_SUPERSPIKE",
	"TE_SUPERSPIKEQUAD",
	"TE_WIZSPIKE",
	"TE_KNIGHTSPIKE",
	"TE_EXPLOSION",
	"TE_EXPLOSIONQUAD",
	"TE_TAREXPLOSION",
	"TE_TELEPORT",
	"TE_LAVASPLASH",
	"TE_SMALLFLASH",
	"TE_FLAMEJET",
	"EF_FLAME",
	"TE_BLOOD",
	"TE_SPARK",
	"TE_PLASMABURN",
	"TE_TEI_G3",
	"TE_TEI_SMOKE",
	"TE_TEI_BIGEXPLOSION",
	"TE_TEI_PLASMAHIT",
	"EF_STARDUST",
	"TR_ROCKET",
	"TR_GRENADE",
	"TR_BLOOD",
	"TR_WIZSPIKE",
	"TR_SLIGHTBLOOD",
	"TR_KNIGHTSPIKE",
	"TR_VORESPIKE",
	"TR_NEHAHRASMOKE",
	"TR_NEXUIZPLASMA",
	"TR_GLOWTRAIL",
	"SVC_PARTICLE",
})
cl_particles.standardeffectnames = standardeffectnames

-- port: cl_particles.c CL_Particles_LoadEffectInfo L537-572 @xonotic-v0.8.6
local function CL_Particles_LoadEffectInfo(customfile: string?)
	local cl = client.cl
	local filename
	cl_particles.numparticleeffectinfo = 0
	table.clear(particleeffectinfo)
	for i = 0, MAX_PARTICLEEFFECTNAME - 1 do
		particleeffectname[i] = ""
	end
	for i = 0, EFFECT_TOTAL - 1 do
		particleeffectname[i] = strlcpy(standardeffectnames[i], 64)
	end
	local filepass = 0
	while true do
		local skip = false
		if filepass == 0 then
			if customfile then
				filename = strlcpy(customfile, MAX_QPATH)
			else
				filename = "effectinfo.txt"
			end
		elseif filepass == 1 then
			if (cl.worldbasename or "") == "" or customfile then
				skip = true
			else
				filename = strlcpy(cl.worldnamenoextension .. "_effectinfo.txt", MAX_QPATH)
			end
		else
			break
		end
		if not skip then
			local filedata = fs.FS_LoadFile(filename, true)
			if filedata then
				CL_Particles_ParseEffectInfo(filedata, filename)
			end
		end
		filepass += 1
	end
end
cl_particles.CL_Particles_LoadEffectInfo = CL_Particles_LoadEffectInfo

-- port: cl_particles.c CL_Particles_LoadEffectInfo_f L574-577 @xonotic-v0.8.6
local function CL_Particles_LoadEffectInfo_f()
	CL_Particles_LoadEffectInfo(if cmd.Cmd_Argc() > 1 then cmd.Cmd_Argv(1) else nil)
end
cl_particles.CL_Particles_LoadEffectInfo_f = CL_Particles_LoadEffectInfo_f

local CL_ReadPointFile_f: () -> ()

--[[
===============
CL_InitParticles
===============
]]
-- port: cl_particles.c CL_Particles_Init L585-625 @xonotic-v0.8.6
function cl_particles.CL_Particles_Init()
	cmd.Cmd_AddCommand(
		"pointfile",
		function()
			CL_ReadPointFile_f()
		end,
		"display point file produced by qbsp when a leak was detected in the map (a line leading through the leak hole, to an entity inside the level)"
	)
	cmd.Cmd_AddCommand(
		"cl_particles_reloadeffects",
		CL_Particles_LoadEffectInfo_f,
		"reloads effectinfo.txt and maps/levelname_effectinfo.txt (where levelname is the current map) if parameter is given, loads from custom file (no levelname_effectinfo are loaded in this case)"
	)

	reg("cl_particles")
	reg("cl_particles_quality")
	reg("cl_particles_alpha")
	reg("cl_particles_size")
	reg("cl_particles_quake")
	reg("cl_particles_blood")
	reg("cl_particles_blood_alpha")
	reg("cl_particles_blood_decal_alpha")
	reg("cl_particles_blood_decal_scalemin")
	reg("cl_particles_blood_decal_scalemax")
	reg("cl_particles_blood_bloodhack")
	reg("cl_particles_explosions_sparks")
	reg("cl_particles_explosions_shell")
	reg("cl_particles_bulletimpacts")
	reg("cl_particles_rain")
	reg("cl_particles_snow")
	reg("cl_particles_smoke")
	reg("cl_particles_smoke_alpha")
	reg("cl_particles_smoke_alphafade")
	reg("cl_particles_sparks")
	reg("cl_particles_bubbles")
	reg("cl_particles_visculling")
	reg("cl_particles_collisions")
	reg("cl_particles_forcetraileffects")
	reg("cl_decals")
	reg("cl_decals_visculling")
	reg("cl_decals_time")
	reg("cl_decals_fadetime")
	reg("cl_decals_newsystem")
	reg("cl_decals_newsystem_intensitymultiplier")
	reg("cl_decals_newsystem_immediatebloodstain")
	reg("cl_decals_newsystem_bloodsmears")
	reg("cl_decals_models")
	reg("cl_decals_bias")
	reg("cl_decals_max")
end

-- port: cl_particles.c CL_Particles_Shutdown L627-629 @xonotic-v0.8.6
function cl_particles.CL_Particles_Shutdown() end

-- particle_t (client.h L1025-1065), zeroed
export type Particle = {
	sortorigin: { number },
	org: { number },
	vel: { number },
	size: number,
	alpha: number,
	stretch: number,
	stainsize: number,
	stainalpha: number,
	sizeincrease: number,
	alphafade: number,
	time2: number,
	bounce: number,
	gravity: number,
	airfriction: number,
	liquidfriction: number,
	delayedspawn: number,
	die: number,
	angle: number,
	spin: number,
	color: { number },
	qualityreduction: number,
	typeindex: number,
	blendmode: number,
	orientation: number,
	texnum: number,
	staincolor: { number },
	staintexnum: number,
}
local function particle_New(): Particle
	return {
		sortorigin = { 0, 0, 0 },
		org = { 0, 0, 0 },
		vel = { 0, 0, 0 },
		size = 0,
		alpha = 0,
		stretch = 0,
		stainsize = 0,
		stainalpha = 0,
		sizeincrease = 0,
		alphafade = 0,
		time2 = 0,
		bounce = 0,
		gravity = 0,
		airfriction = 0,
		liquidfriction = 0,
		delayedspawn = 0,
		die = 0,
		angle = 0,
		spin = 0,
		color = { 0, 0, 0 },
		qualityreduction = 0,
		typeindex = 0,
		blendmode = 0,
		orientation = 0,
		texnum = 0,
		staincolor = { 0, 0, 0 },
		staintexnum = 0,
	}
end
-- memset(part, 0, sizeof(*part)) on a reused record
local function particle_Clear(p: Particle)
	local v = p.sortorigin
	v[1], v[2], v[3] = 0, 0, 0
	v = p.org
	v[1], v[2], v[3] = 0, 0, 0
	v = p.vel
	v[1], v[2], v[3] = 0, 0, 0
	v = p.color
	v[1], v[2], v[3] = 0, 0, 0
	v = p.staincolor
	v[1], v[2], v[3] = 0, 0, 0
	p.size, p.alpha, p.stretch, p.stainsize, p.stainalpha = 0, 0, 0, 0, 0
	p.sizeincrease, p.alphafade, p.time2, p.bounce, p.gravity = 0, 0, 0, 0, 0
	p.airfriction, p.liquidfriction, p.delayedspawn, p.die = 0, 0, 0, 0
	p.angle, p.spin, p.qualityreduction, p.typeindex = 0, 0, 0, 0
	p.blendmode, p.orientation, p.texnum, p.staintexnum = 0, 0, 0, 0
end
cl_particles.particle_New = particle_New

local CL_SpawnDecalParticleForSurface: (number, { number }, { number }, number, number, number, number, number) -> ()
local CL_SpawnDecalParticleForPoint: ({ number }, number, number, number, number, number, number) -> ()

local function CL_TraceLine(...: any): (any, number?)
	return lazy("cl_collision").CL_TraceLine(...)
end

-- list of all 26 parameters:
-- ptype - any of the pt_ enum values (pt_static, pt_blood, etc), see ptype_t near the top of this file
-- pcolor1,pcolor2 - minimum and maximum ranges of color, randomly interpolated to decide particle color
-- ptex - any of the tex_ values such as tex_smoke[rand()&7] or tex_particle
-- psize - size of particle (or thickness for PARTICLE_SPARK and PARTICLE_*BEAM)
-- palpha - opacity of particle as 0-255 (can be more than 255)
-- palphafade - rate of fade per second (so 256 would mean a 256 alpha particle would fade to nothing in 1 second)
-- ptime - how long the particle can live (note it is also removed if alpha drops to nothing)
-- pgravity - how much effect gravity has on the particle (0-1)
-- pbounce - how much bounce the particle has when it hits a surface (0-1), -1 makes a blood splat when it hits a surface, 0 does not even check for collisions
-- px,py,pz - starting origin of particle
-- pvx,pvy,pvz - starting velocity of particle
-- pfriction - how much the particle slows down per second (0-1 typically, can slowdown faster than 1)
-- blendmode - one of the PBLEND_ values
-- orientation - one of the PARTICLE_ values
-- staincolor1, staincolor2: minimum and maximum ranges of stain color, randomly interpolated to decide stain color (-1 to use none)
-- staintex: any of the tex_ values such as tex_smoke[rand()&7] or tex_particle (-1 to use none)
-- stainalpha: opacity of the stain as factor for alpha
-- stainsize: size of the stain as factor for palpha
-- angle: base rotation of the particle geometry around its center normal
-- spin: rotation speed of the particle geometry around its center normal
-- (float parameters arrive rounded to float by the caller; tint: { 4 } or nil)
-- port: cl_particles.c CL_NewParticle L655-805 @xonotic-v0.8.6
local function CL_NewParticle(
	sortorigin: { number },
	ptypeindex: number,
	pcolor1: number,
	pcolor2: number,
	ptex: number,
	psize: number,
	psizeincrease: number,
	palpha: number,
	palphafade: number,
	pgravity: number,
	pbounce: number,
	px: number,
	py: number,
	pz: number,
	pvx: number,
	pvy: number,
	pvz: number,
	pairfriction: number,
	pliquidfriction: number,
	originjitter: number,
	velocityjitter: number,
	pqualityreduction: boolean,
	lifetime: number,
	stretch: number,
	blendmode: number,
	orientation: number,
	staincolor1: number,
	staincolor2: number,
	staintex: number,
	stainalpha: number,
	stainsize: number,
	angle: number,
	spin: number,
	tint: { number }?
): Particle?
	local cl = client.cl
	local l1, l2, r, g, b
	local part: Particle
	local v = { 0, 0, 0 }
	local cv = CV()
	if cv.cl_particles.integer == 0 then
		return nil
	end
	local particles = cl.particles
	local fp = cl.free_particle
	while fp < cl.max_particles do
		local q = particles[fp]
		if q == nil or q.typeindex == 0 then
			break
		end
		fp += 1
	end
	cl.free_particle = fp
	if cl.free_particle >= cl.max_particles then
		return nil
	end
	if lifetime == 0 then
		lifetime = R(palpha / cmin(1, palphafade))
	end
	local pr = particles[cl.free_particle]
	if pr == nil then
		pr = particle_New()
		particles[cl.free_particle] = pr
	else
		particle_Clear(pr)
	end
	part = pr :: Particle
	cl.free_particle += 1
	if cl.num_particles < cl.free_particle then
		cl.num_particles = cl.free_particle
	end
	part.sortorigin[1], part.sortorigin[2], part.sortorigin[3] = sortorigin[1], sortorigin[2], sortorigin[3]
	part.typeindex = band(ptypeindex, 255)
	part.blendmode = band(blendmode, 255)
	if orientation == PARTICLE_HBEAM or orientation == PARTICLE_VBEAM then
		local tex = particletexture[ptex]
		if tex.t1 == 0 and tex.t2 == 1 then -- full height of texture?
			part.orientation = PARTICLE_VBEAM
		else
			part.orientation = PARTICLE_HBEAM
		end
	else
		part.orientation = band(orientation, 255)
	end
	l2 = toint(lhrandom(0.5, 256.5))
	l1 = 256 - l2
	local col = part.color
	col[1] = band(rshift(band(rshift(pcolor1, 16), 0xFF) * l1 + band(rshift(pcolor2, 16), 0xFF) * l2, 8), 0xFF)
	col[2] = band(rshift(band(rshift(pcolor1, 8), 0xFF) * l1 + band(rshift(pcolor2, 8), 0xFF) * l2, 8), 0xFF)
	col[3] = band(rshift(band(pcolor1, 0xFF) * l1 + band(pcolor2, 0xFF) * l2, 8), 0xFF)
	if RENDER().vid.sRGB3D then
		notPorted("Image_LinearFloatFromsRGB (image.c) in CL_NewParticle (vid.sRGB3D)")
	end
	part.alpha = palpha
	part.alphafade = palphafade
	part.staintexnum = schar(staintex)
	if staincolor1 >= 0 and staincolor2 >= 0 then
		l2 = toint(lhrandom(0.5, 256.5))
		l1 = 256 - l2
		local function mix(sh: number): number
			return band(rshift(staincolor1, sh), 0xFF) * l1 + band(rshift(staincolor2, sh), 0xFF) * l2
		end
		if blendmode == PBLEND_INVMOD then
			r = (mix(16) * (255 - col[1])) // 0x8000 -- staincolor 0x808080 keeps color invariant
			g = (mix(8) * (255 - col[2])) // 0x8000
			b = (mix(0) * (255 - col[3])) // 0x8000
		else
			r = (mix(16) * col[1]) // 0x8000 -- staincolor 0x808080 keeps color invariant
			g = (mix(8) * col[2]) // 0x8000
			b = (mix(0) * col[3]) // 0x8000
		end
		if r > 0xFF then
			r = 0xFF
		end
		if g > 0xFF then
			g = 0xFF
		end
		if b > 0xFF then
			b = 0xFF
		end
	else
		r = col[1] -- -1 is shorthand for stain = particle color
		g = col[2]
		b = col[3]
	end
	part.staincolor[1] = band(r, 255)
	part.staincolor[2] = band(g, 255)
	part.staincolor[3] = band(b, 255)
	part.stainalpha = R(palpha * stainalpha)
	part.stainsize = R(psize * stainsize)
	if tint then
		if blendmode ~= PBLEND_INVMOD then -- invmod is immune to tinting
			col[1] = uchar(R(col[1] * tint[1]))
			col[2] = uchar(R(col[2] * tint[2]))
			col[3] = uchar(R(col[3] * tint[3]))
		end
		part.alpha = R(part.alpha * tint[4])
		part.alphafade = R(part.alphafade * tint[4])
		part.stainalpha = R(part.stainalpha * tint[4])
	end
	part.texnum = band(ptex, 255)
	part.size = psize
	part.sizeincrease = psizeincrease
	part.gravity = pgravity
	part.bounce = pbounce
	part.stretch = stretch
	VectorRandom(v)
	part.org[1] = R(px + R(originjitter * v[1]))
	part.org[2] = R(py + R(originjitter * v[2]))
	part.org[3] = R(pz + R(originjitter * v[3]))
	part.vel[1] = R(pvx + R(velocityjitter * v[1]))
	part.vel[2] = R(pvy + R(velocityjitter * v[2]))
	part.vel[3] = R(pvz + R(velocityjitter * v[3]))
	part.time2 = 0
	part.airfriction = pairfriction
	part.liquidfriction = pliquidfriction
	part.die = R(cl.time + lifetime)
	part.delayedspawn = R(cl.time)
	--	part->delayedcollisions = 0;
	part.qualityreduction = if pqualityreduction then 1 else 0
	part.angle = short(angle)
	part.spin = short(spin)
	-- if it is rain or snow, trace ahead and shut off collisions until an actual collision event needs to occur to improve performance
	if part.typeindex == pt_rain then
		local part2: Particle?
		local endvec = { 0, 0, 0 }
		-- turn raindrop into simple spark and create delayedspawn splash effect
		part.typeindex = pt_spark
		part.bounce = 0
		VectorMA(part.org, lifetime, part.vel, endvec)
		local trace = CL_TraceLine(
			part.org,
			endvec,
			MOVE_NOMONSTERS,
			nil,
			bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_LIQUIDSMASK),
			0,
			0,
			extendmovelength(),
			true,
			false,
			nil,
			false,
			false
		)
		part.die = R(cl.time + lifetime * trace.fraction)
		local n = trace.plane.normal
		local ex, ey, ez = R(trace.endpos[1] + n[1]), R(trace.endpos[2] + n[2]), R(trace.endpos[3] + n[3])
		part2 = CL_NewParticle(
			endvec,
			pt_raindecal,
			pcolor1,
			pcolor2,
			tex_rainsplash,
			part.size,
			R(part.size * 20),
			part.alpha,
			R(part.alpha / 0.4),
			0,
			0,
			ex,
			ey,
			ez,
			n[1],
			n[2],
			n[3],
			0,
			0,
			0,
			0,
			pqualityreduction,
			0,
			1,
			PBLEND_ADD,
			PARTICLE_ORIENTED_DOUBLESIDED,
			-1,
			-1,
			-1,
			1,
			1,
			0,
			0,
			nil
		)
		if part2 then
			part2.delayedspawn = part.die
			part2.die = R(part2.die + (part.die - cl.time))
			local i = band(rand(), 7)
			while i < 10 do
				part2 = CL_NewParticle(
					endvec,
					pt_spark,
					pcolor1,
					pcolor2,
					tex_particle,
					R(0.25),
					0,
					R(part.alpha * 2),
					R(part.alpha * 4),
					1,
					0,
					ex,
					ey,
					ez,
					R(n[1] * 16),
					R(n[2] * 16),
					R(R(n[3] * 16) + cl.movevars_gravity * 0.04),
					0,
					0,
					0,
					32,
					pqualityreduction,
					0,
					1,
					PBLEND_ADD,
					PARTICLE_SPARK,
					-1,
					-1,
					-1,
					1,
					1,
					0,
					0,
					nil
				)
				if part2 then
					part2.delayedspawn = part.die
					part2.die = R(part2.die + (part.die - cl.time))
				end
				i += 1
			end
		end
	end
	-- (#if 0 delayedcollisions block: not compiled)
	return part
end
cl_particles.CL_NewParticle = CL_NewParticle

-- gl_rmain.c R_DecalSystem_SplatEntities (decal mesh projection onto the world / models: the renderer's)
local function R_DecalSystem_SplatEntities(
	worldorigin: { number },
	worldnormal: { number },
	r: number,
	g: number,
	b: number,
	a: number,
	s1: number,
	t1: number,
	s2: number,
	t2: number,
	worldsize: number
)
	cl_particles.stats.decalsplats += 1
	local be = cl_particles.backend
	if be and be.R_DecalSystem_SplatEntities then
		be.R_DecalSystem_SplatEntities(worldorigin, worldnormal, r, g, b, a, s1, t1, s2, t2, worldsize)
		return
	end
	notPorted("R_DecalSystem_SplatEntities (gl_rmain.c decal mesh projection)")
end

-- gl_rsurf.c R_Stain: returns at once without a q1 lightmapped world (q3 maps, Xonotic's); the stainmap pixel
-- work of the q1 path is not ported
local function R_Stain(
	_origin: { number },
	_radius: number,
	_cr1: number,
	_cg1: number,
	_cb1: number,
	_ca1: number,
	_cr2: number,
	_cg2: number,
	_cb2: number,
	_ca2: number
)
	local wm = RENDER().r_refdef.scene.worldmodel
	if wm == nil or not wm.brush or not wm.brush.data_nodes or not (wm.brushq1 and wm.brushq1.lightdata) then
		return
	end
	notPorted("R_Stain stainmap pixels (gl_rsurf.c)")
end

-- port: cl_particles.c CL_ImmediateBloodStain L807-829 @xonotic-v0.8.6
local function CL_ImmediateBloodStain(part: Particle)
	local v = { 0, 0, 0 }
	local staintex
	local cv = CV()

	-- blood creates a splash at spawn, not just at impact, this makes monsters bloody where they are shot
	if part.staintexnum >= 0 and cv.cl_decals_newsystem.integer ~= 0 and cv.cl_decals.integer ~= 0 then
		v[1], v[2], v[3] = part.vel[1], part.vel[2], part.vel[3]
		VectorNormalize(v)
		staintex = part.staintexnum
		local inv = R(1.0 / 255.0)
		local t = particletexture[staintex]
		R_DecalSystem_SplatEntities(
			part.org,
			v,
			R(1 - R(part.staincolor[1] * inv)),
			R(1 - R(part.staincolor[2] * inv)),
			R(1 - R(part.staincolor[3] * inv)),
			R(part.stainalpha * inv),
			t.s1,
			t.t1,
			t.s2,
			t.t2,
			part.stainsize
		)
	end

	-- blood creates a splash at spawn, not just at impact, this makes monsters bloody where they are shot
	if part.typeindex == pt_blood and cv.cl_decals_newsystem.integer ~= 0 and cv.cl_decals.integer ~= 0 then
		v[1], v[2], v[3] = part.vel[1], part.vel[2], part.vel[3]
		VectorNormalize(v)
		staintex = tex_blooddecal[band(rand(), 7)]
		local inv = R(1.0 / 255.0)
		local t = particletexture[staintex]
		R_DecalSystem_SplatEntities(
			part.org,
			v,
			R(part.color[1] * inv),
			R(part.color[2] * inv),
			R(part.color[3] * inv),
			R(part.alpha * inv),
			t.s1,
			t.t1,
			t.s2,
			t.t2,
			R(part.size * 2)
		)
	end
end
cl_particles.CL_ImmediateBloodStain = CL_ImmediateBloodStain

-- decal_t (client.h L1002-1023), zeroed
export type Decal = {
	typeindex: number,
	texnum: number,
	decalsequence: number,
	org: { number },
	normal: { number },
	size: number,
	alpha: number,
	color: { number },
	clusterindex: number,
	time2: number,
	owner: number,
	ownermodel: any,
	relativeorigin: { number },
	relativenormal: { number },
}
local function decal_New(): Decal
	return {
		typeindex = 0,
		texnum = 0,
		decalsequence = 0,
		org = { 0, 0, 0 },
		normal = { 0, 0, 0 },
		size = 0,
		alpha = 0,
		color = { 0, 0, 0 },
		clusterindex = 0,
		time2 = 0,
		owner = 0,
		ownermodel = nil,
		relativeorigin = { 0, 0, 0 },
		relativenormal = { 0, 0, 0 },
	}
end

-- port: matrixlib.c Matrix4x4_Transform3x3 L1687-1698 @xonotic-v0.8.6 (#else branch)
local function Matrix4x4_Transform3x3(in_: any, v: { number }, out: { number })
	local m = in_.m
	local x, y, z = v[1], v[2], v[3]
	out[1] = R(R(R(x * m[1][1]) + R(y * m[1][2])) + R(z * m[1][3]))
	out[2] = R(R(R(x * m[2][1]) + R(y * m[2][2])) + R(z * m[2][3]))
	out[3] = R(R(R(x * m[3][1]) + R(y * m[3][2])) + R(z * m[3][3]))
end

-- port: cl_particles.c CL_SpawnDecalParticleForSurface L831-899 @xonotic-v0.8.6
function CL_SpawnDecalParticleForSurface(
	hitent: number,
	org: { number },
	normal: { number },
	color1: number,
	color2: number,
	texnum: number,
	size: number,
	alpha: number
)
	local cl = client.cl
	local l1, l2
	local decal: Decal
	local ent = cl.entities[hitent].render
	local color = { 0, 0, 0 }
	local cv = CV()
	if cv.cl_decals.integer == 0 then
		return
	end
	if not ent.allowdecals then
		return
	end

	l2 = toint(lhrandom(0.5, 256.5))
	l1 = 256 - l2
	color[1] = band(rshift(band(rshift(color1, 16), 0xFF) * l1 + band(rshift(color2, 16), 0xFF) * l2, 8), 0xFF)
	color[2] = band(rshift(band(rshift(color1, 8), 0xFF) * l1 + band(rshift(color2, 8), 0xFF) * l2, 8), 0xFF)
	color[3] = band(rshift(band(color1, 0xFF) * l1 + band(color2, 0xFF) * l2, 8), 0xFF)

	if cv.cl_decals_newsystem.integer ~= 0 then
		local t = particletexture[texnum]
		if RENDER().vid.sRGB3D then
			notPorted("Image_LinearFloatFromsRGB (image.c) in CL_SpawnDecalParticleForSurface (vid.sRGB3D)")
		end
		local inv = R(1.0 / 255.0)
		R_DecalSystem_SplatEntities(
			org,
			normal,
			R(color[1] * inv),
			R(color[2] * inv),
			R(color[3] * inv),
			R(alpha * inv),
			t.s1,
			t.t1,
			t.s2,
			t.t2,
			size
		)
		return
	end

	local decals = cl.decals
	local fd = cl.free_decal
	while fd < cl.max_decals do
		local q = decals[fd]
		if q == nil or q.typeindex == 0 then
			break
		end
		fd += 1
	end
	cl.free_decal = fd
	if cl.free_decal >= cl.max_decals then
		return
	end
	local dr = decals[cl.free_decal]
	if dr == nil then
		dr = decal_New()
		decals[cl.free_decal] = dr
	else
		local nd = decal_New()
		for k, val in nd :: any do
			(dr :: any)[k] = val
		end
	end
	decal = dr :: Decal
	cl.free_decal += 1
	if cl.num_decals < cl.free_decal then
		cl.num_decals = cl.free_decal
	end
	decal.decalsequence = cl.decalsequence
	cl.decalsequence = uint32(cl.decalsequence + 1)
	decal.typeindex = pt_decal
	decal.texnum = band(texnum, 0xFFFF)
	VectorMA(org, cv.cl_decals_bias.value, normal, decal.org)
	decal.normal[1], decal.normal[2], decal.normal[3] = normal[1], normal[2], normal[3]
	decal.size = size
	decal.alpha = alpha
	decal.time2 = R(cl.time)
	decal.color[1] = color[1]
	decal.color[2] = color[2]
	decal.color[3] = color[3]
	if RENDER().vid.sRGB3D then
		notPorted("Image_LinearFloatFromsRGB (image.c) in CL_SpawnDecalParticleForSurface (vid.sRGB3D)")
	end
	decal.owner = hitent
	decal.clusterindex = -1000 -- no vis culling unless we're sure
	if hitent ~= 0 then
		-- these relative things are only used to regenerate p->org and p->vel if decal->owner is not world (0)
		local er = cl.entities[decal.owner].render
		decal.ownermodel = er.model
		local inv = er.inversematrix or matrixlib.new()
		matrixlib.Matrix4x4_Transform(inv, org, decal.relativeorigin)
		Matrix4x4_Transform3x3(inv, normal, decal.relativenormal)
	else
		local wm = RENDER().r_refdef.scene.worldmodel
		if wm and wm.brush.PointInLeaf then
			local leaf = wm.brush.PointInLeaf(wm, decal.org)
			if leaf then
				decal.clusterindex = leaf.clusterindex
			end
		end
	end
end
cl_particles.CL_SpawnDecalParticleForSurface = CL_SpawnDecalParticleForSurface

-- port: cl_particles.c CL_SpawnDecalParticleForPoint L901-928 @xonotic-v0.8.6
function CL_SpawnDecalParticleForPoint(
	org: { number },
	maxdist: number,
	size: number,
	alpha: number,
	texnum: number,
	color1: number,
	color2: number
)
	local bestfrac
	local bestorg = { 0, 0, 0 }
	local bestnormal = { 0, 0, 0 }
	local org2 = { 0, 0, 0 }
	local besthitent = 0
	local hitent
	cl_particles.stats.decalrequests += 1
	bestfrac = 10
	for _ = 0, 31 do
		VectorRandom(org2)
		VectorMA(org, maxdist, org2, org2)
		local trace
		trace, hitent = CL_TraceLine(
			org,
			org2,
			MOVE_NOMONSTERS,
			nil,
			bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_SKY),
			0,
			0,
			extendmovelength(),
			true,
			false,
			true,
			false,
			true
		)
		-- take the closest trace result that doesn't end up hitting a NOMARKS
		-- surface (sky for example)
		if bestfrac > trace.fraction and band(trace.hitq3surfaceflags, Q3SURFACEFLAG_NOMARKS) == 0 then
			bestfrac = R(trace.fraction)
			besthitent = hitent or 0
			bestorg[1], bestorg[2], bestorg[3] = R(trace.endpos[1]), R(trace.endpos[2]), R(trace.endpos[3])
			local n = trace.plane.normal
			bestnormal[1], bestnormal[2], bestnormal[3] = n[1], n[2], n[3]
		end
	end
	if bestfrac < 1 then
		CL_SpawnDecalParticleForSurface(besthitent, bestorg, bestnormal, color1, color2, texnum, size, alpha)
	end
end
cl_particles.CL_SpawnDecalParticleForPoint = CL_SpawnDecalParticleForPoint

local CL_Sparks: ({ number }, { number }, { number }, { number }, number) -> ()
local CL_Smoke: ({ number }, { number }, { number }, { number }, number) -> ()
local CL_NewParticlesFromEffectinfo: (
	number,
	number,
	{ number },
	{ number },
	{ number },
	{ number },
	any,
	number,
	boolean,
	boolean,
	{ number }?,
	{ number }?,
	number,
	boolean
) -> ()

local function CL_AllocLightFlash(...: any)
	lazy("cl_main").CL_AllocLightFlash(...)
end

-- the three lhrandom(mins[k], maxs[k]) arguments of one call (float operands, float parameters), evaluated right
-- to left as GCC evaluates call arguments: z first
local function rand3(mins: { number }, maxs: { number }): (number, number, number)
	local z = R(lhrandomf(mins[3], maxs[3]))
	local y = R(lhrandomf(mins[2], maxs[2]))
	local x = R(lhrandomf(mins[1], maxs[1]))
	return x, y, z
end

-- the gunshot-style bullet impact of CL_ParticleEffect_Fallback: the pt_static flash particle
local function impactflash(center: { number }, originmins: { number }, originmaxs: { number })
	local x, y, z = rand3(originmins, originmaxs)
	CL_NewParticle(
		center,
		pt_static,
		0x808080,
		0x808080,
		tex_particle,
		3,
		0,
		256,
		512,
		0,
		0,
		x,
		y,
		z,
		0,
		0,
		0,
		0,
		0,
		0,
		0,
		true,
		0,
		1,
		PBLEND_ADD,
		PARTICLE_BILLBOARD,
		-1,
		-1,
		-1,
		1,
		1,
		0,
		0,
		nil
	)
end

local function lightflash(
	lightmatrix: any,
	radius: number,
	red: number,
	green: number,
	blue: number,
	decay: number,
	lifetime: number,
	corona: number,
	coronasizescale: number,
	ambientscale: number,
	diffusescale: number,
	specularscale: number
)
	CL_AllocLightFlash(
		nil,
		lightmatrix,
		radius,
		red,
		green,
		blue,
		decay,
		lifetime,
		0,
		-1,
		1,
		corona,
		coronasizescale,
		ambientscale,
		diffusescale,
		specularscale,
		bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
	)
end

local function templight(scene: any): any
	local rt = scene.templights[scene.numlights]
	if not rt then
		rt = {}
		scene.templights[scene.numlights] = rt
	end
	return rt
end

-- bloodaccumulator: static double in CL_ParticleEffect_Fallback
local bloodaccumulator = 0

-- port: cl_particles.c CL_ParticleEffect_Fallback L933-1457 @xonotic-v0.8.6
local function CL_ParticleEffect_Fallback(
	effectnameindex: number,
	count: number,
	originmins: { number },
	originmaxs: { number },
	velocitymins: { number },
	velocitymaxs: { number },
	ent: any,
	palettecolor: number,
	spawndlight: boolean,
	spawnparticles: boolean,
	wanttrail: boolean
)
	local cv = CV()
	local center = { 0, 0, 0 }
	local lightmatrix = matrixlib.new()
	local part

	VectorLerpHalf(originmins, originmaxs, center)
	matrixlib.Matrix4x4_CreateTranslate(lightmatrix, center[1], center[2], center[3])
	local quality = cv.cl_particles_quality.value
	local quake = cv.cl_particles_quake.integer ~= 0
	if effectnameindex == EFFECT_SVC_PARTICLE then
		if cv.cl_particles.integer ~= 0 then
			-- bloodhack checks if this effect's color matches regular or lightning blood and if so spawns a blood effect instead
			if count == 1024 then
				CL_NewParticlesFromEffectinfo(
					EFFECT_TE_EXPLOSION,
					1,
					originmins,
					originmaxs,
					velocitymins,
					velocitymaxs,
					nil,
					0,
					spawndlight,
					spawnparticles,
					nil,
					nil,
					1,
					wanttrail
				)
			elseif
				cv.cl_particles_blood_bloodhack.integer ~= 0
				and not quake
				and (palettecolor == 73 or palettecolor == 225)
			then
				CL_NewParticlesFromEffectinfo(
					EFFECT_TE_BLOOD,
					R(count / 2.0),
					originmins,
					originmaxs,
					velocitymins,
					velocitymaxs,
					nil,
					0,
					spawndlight,
					spawnparticles,
					nil,
					nil,
					1,
					wanttrail
				)
			else
				count = R(count * quality)
				while count > 0 do
					local k = particlepalette[band(palettecolor, bit32.bnot(7)) + band(rand(), 7)]
					local lt = R(lhrandom(0.1, 0.5))
					local vx, vy, vz = rand3(velocitymins, velocitymaxs)
					local x, y, z = rand3(originmins, originmaxs)
					CL_NewParticle(
						center,
						pt_alphastatic,
						k,
						k,
						tex_particle,
						1.5,
						0,
						255,
						0,
						R(0.05),
						0,
						x,
						y,
						z,
						vx,
						vy,
						vz,
						0,
						0,
						8,
						0,
						true,
						lt,
						1,
						PBLEND_ALPHA,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
					count = R(count - 1)
				end
			end
		end
	elseif effectnameindex == EFFECT_TE_WIZSPIKE then
		CL_NewParticlesFromEffectinfo(
			EFFECT_SVC_PARTICLE,
			R(30 * count),
			originmins,
			originmaxs,
			velocitymins,
			velocitymaxs,
			nil,
			20,
			spawndlight,
			spawnparticles,
			nil,
			nil,
			1,
			wanttrail
		)
	elseif effectnameindex == EFFECT_TE_KNIGHTSPIKE then
		CL_NewParticlesFromEffectinfo(
			EFFECT_SVC_PARTICLE,
			R(20 * count),
			originmins,
			originmaxs,
			velocitymins,
			velocitymaxs,
			nil,
			226,
			spawndlight,
			spawnparticles,
			nil,
			nil,
			1,
			wanttrail
		)
	elseif
		effectnameindex == EFFECT_TE_SPIKE
		or effectnameindex == EFFECT_TE_SPIKEQUAD
		or effectnameindex == EFFECT_TE_SUPERSPIKE
		or effectnameindex == EFFECT_TE_SUPERSPIKEQUAD
	then
		-- (the four C branches differ only in the counts and the quad light flash)
		local super = effectnameindex == EFFECT_TE_SUPERSPIKE or effectnameindex == EFFECT_TE_SUPERSPIKEQUAD
		if cv.cl_particles_bulletimpacts.integer ~= 0 then
			if quake then
				if cv.cl_particles_smoke.integer ~= 0 then
					CL_NewParticlesFromEffectinfo(
						EFFECT_SVC_PARTICLE,
						R((if super then 20 else 10) * count),
						originmins,
						originmaxs,
						velocitymins,
						velocitymaxs,
						nil,
						0,
						spawndlight,
						spawnparticles,
						nil,
						nil,
						1,
						wanttrail
					)
				end
			else
				CL_Smoke(originmins, originmaxs, velocitymins, velocitymaxs, R((if super then 8 else 4) * count))
				CL_Sparks(originmins, originmaxs, velocitymins, velocitymaxs, R((if super then 30 else 15) * count))
				impactflash(center, originmins, originmaxs)
			end
		end
		-- bullet hole
		R_Stain(center, 16, 40, 40, 40, 64, 88, 88, 88, 64)
		CL_SpawnDecalParticleForPoint(center, 6, 3, 255, tex_bulletdecal[band(rand(), 7)], 0xFFFFFF, 0xFFFFFF)
		if effectnameindex == EFFECT_TE_SPIKEQUAD or effectnameindex == EFFECT_TE_SUPERSPIKEQUAD then
			lightflash(lightmatrix, 100, R(0.15), R(0.15), R(1.5), 500, 0.2, 1, R(0.25), 1, 0, 0)
		end
	elseif effectnameindex == EFFECT_TE_BLOOD then
		if cv.cl_particles_blood.integer == 0 then
			return
		end
		if quake then
			CL_NewParticlesFromEffectinfo(
				EFFECT_SVC_PARTICLE,
				R(2 * count),
				originmins,
				originmaxs,
				velocitymins,
				velocitymaxs,
				nil,
				73,
				spawndlight,
				spawnparticles,
				nil,
				nil,
				1,
				wanttrail
			)
		else
			local immediatebloodstain = cv.cl_decals_newsystem_immediatebloodstain.integer >= 1
			--CL_NewParticle(center, pt_alphastatic, 0x4f0000,0x7f0000, tex_particle, 2.5, 0, 256, 256, 0, 0, lhrandom(originmins[0], originmaxs[0]), lhrandom(originmins[1], originmaxs[1]), lhrandom(originmins[2], originmaxs[2]), 0, 0, 0, 1, 4, 0, 0, true, 0, 1, PBLEND_ALPHA, PARTICLE_BILLBOARD, NULL);
			bloodaccumulator += count * 0.333 * quality
			local ba = cv.cl_particles_blood_alpha.value
			while bloodaccumulator > 0 do
				local vx, vy, vz = rand3(velocitymins, velocitymaxs)
				local x, y, z = rand3(originmins, originmaxs)
				local tx = tex_bloodparticle[band(rand(), 7)]
				part = CL_NewParticle(
					center,
					pt_blood,
					0xFFFFFF,
					0xFFFFFF,
					tx,
					8,
					0,
					R(ba * 768),
					R(ba * 384),
					1,
					-1,
					x,
					y,
					z,
					vx,
					vy,
					vz,
					1,
					4,
					0,
					64,
					true,
					0,
					1,
					PBLEND_INVMOD,
					PARTICLE_BILLBOARD,
					-1,
					-1,
					-1,
					1,
					1,
					0,
					0,
					nil
				)
				if immediatebloodstain and part then
					immediatebloodstain = false
					CL_ImmediateBloodStain(part)
				end
				bloodaccumulator -= 1
			end
		end
	elseif effectnameindex == EFFECT_TE_SPARK then
		CL_Sparks(originmins, originmaxs, velocitymins, velocitymaxs, count)
	elseif effectnameindex == EFFECT_TE_PLASMABURN then
		-- plasma scorch mark
		R_Stain(center, 40, 40, 40, 40, 64, 88, 88, 88, 64)
		CL_SpawnDecalParticleForPoint(center, 6, 6, 255, tex_bulletdecal[band(rand(), 7)], 0xFFFFFF, 0xFFFFFF)
		lightflash(lightmatrix, 200, 1, 1, 1, 1000, 0.2, 1, R(0.25), 1, 0, 0)
	elseif effectnameindex == EFFECT_TE_GUNSHOT or effectnameindex == EFFECT_TE_GUNSHOTQUAD then
		if cv.cl_particles_bulletimpacts.integer ~= 0 then
			if quake then
				CL_NewParticlesFromEffectinfo(
					EFFECT_SVC_PARTICLE,
					R(20 * count),
					originmins,
					originmaxs,
					velocitymins,
					velocitymaxs,
					nil,
					0,
					spawndlight,
					spawnparticles,
					nil,
					nil,
					1,
					wanttrail
				)
			else
				CL_Smoke(originmins, originmaxs, velocitymins, velocitymaxs, R(4 * count))
				CL_Sparks(originmins, originmaxs, velocitymins, velocitymaxs, R(20 * count))
				impactflash(center, originmins, originmaxs)
			end
		end
		-- bullet hole
		R_Stain(center, 16, 40, 40, 40, 64, 88, 88, 88, 64)
		CL_SpawnDecalParticleForPoint(center, 6, 3, 255, tex_bulletdecal[band(rand(), 7)], 0xFFFFFF, 0xFFFFFF)
		if effectnameindex == EFFECT_TE_GUNSHOTQUAD then
			lightflash(lightmatrix, 100, R(0.15), R(0.15), R(1.5), 500, 0.2, 1, R(0.25), 1, 0, 0)
		end
	elseif effectnameindex == EFFECT_TE_EXPLOSION then
		cl_particles.CL_ParticleExplosion(center)
		lightflash(lightmatrix, 350, 4.0, 2.0, 0.50, 700, 0.5, 1, R(0.25), R(0.25), 1, 1)
	elseif effectnameindex == EFFECT_TE_EXPLOSIONQUAD then
		cl_particles.CL_ParticleExplosion(center)
		lightflash(lightmatrix, 350, 2.5, 2.0, 4.0, 700, 0.5, 1, R(0.25), R(0.25), 1, 1)
	elseif effectnameindex == EFFECT_TE_TAREXPLOSION then
		if quake then
			local i = 0
			while i < 1024 * quality do
				if band(i, 1) ~= 0 then
					local lt = if band(rand(), 1) ~= 0 then R(1.4) else 1.0
					CL_NewParticle(
						center,
						pt_alphastatic,
						particlepalette[66],
						particlepalette[71],
						tex_particle,
						1.5,
						0,
						255,
						0,
						0,
						0,
						center[1],
						center[2],
						center[3],
						0,
						0,
						0,
						-4,
						-4,
						16,
						256,
						true,
						lt,
						1,
						PBLEND_ALPHA,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				else
					local lt = if band(rand(), 1) ~= 0 then R(1.4) else 1.0
					local vz = R(lhrandom(-256, 256))
					CL_NewParticle(
						center,
						pt_alphastatic,
						particlepalette[150],
						particlepalette[155],
						tex_particle,
						1.5,
						0,
						255,
						0,
						0,
						0,
						center[1],
						center[2],
						center[3],
						0,
						0,
						vz,
						0,
						0,
						16,
						0,
						true,
						lt,
						1,
						PBLEND_ALPHA,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				end
				i += 1
			end
		else
			cl_particles.CL_ParticleExplosion(center)
		end
		lightflash(lightmatrix, 600, 1.6, 0.8, 2.0, 1200, 0.5, 1, R(0.25), R(0.25), 1, 1)
	elseif effectnameindex == EFFECT_TE_SMALLFLASH then
		lightflash(lightmatrix, 200, 2, 2, 2, 1000, 0.2, 1, R(0.25), R(0.25), 1, 1)
	elseif effectnameindex == EFFECT_TE_FLAMEJET then
		count = R(count * quality)
		while count > 0 do
			count = R(count - 1)
			local vx, vy, vz = rand3(velocitymins, velocitymaxs)
			local x, y, z = rand3(originmins, originmaxs)
			local a = R(lhrandom(64, 128))
			CL_NewParticle(
				center,
				pt_smoke,
				0x6f0f00,
				0xe3974f,
				tex_particle,
				4,
				0,
				a,
				384,
				-1,
				R(1.1),
				x,
				y,
				z,
				vx,
				vy,
				vz,
				1,
				4,
				0,
				128,
				true,
				0,
				1,
				PBLEND_ADD,
				PARTICLE_BILLBOARD,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		end
	elseif effectnameindex == EFFECT_TE_LAVASPLASH then
		local i, j, inc, vel
		local dir, org = { 0, 0, 0 }, { 0, 0, 0 }

		inc = R(8 / quality)
		i = -128
		while i < 128 do
			j = -128
			while j < 128 do
				dir[1] = R(j + lhrandom(0, inc))
				dir[2] = R(i + lhrandom(0, inc))
				dir[3] = 256
				org[1] = R(center[1] + dir[1])
				org[2] = R(center[2] + dir[2])
				org[3] = R(center[3] + lhrandom(0, 64))
				vel = R(lhrandom(50, 120) / VectorLength(dir)) -- normalize and scale
				local lt = R(lhrandom(2, 2.62))
				CL_NewParticle(
					center,
					pt_alphastatic,
					particlepalette[224],
					particlepalette[231],
					tex_particle,
					1.5,
					0,
					255,
					0,
					R(0.05),
					0,
					org[1],
					org[2],
					org[3],
					R(dir[1] * vel),
					R(dir[2] * vel),
					R(dir[3] * vel),
					0,
					0,
					0,
					0,
					true,
					lt,
					1,
					PBLEND_ALPHA,
					PARTICLE_BILLBOARD,
					-1,
					-1,
					-1,
					1,
					1,
					0,
					0,
					nil
				)
				j = R(j + inc)
			end
			i = R(i + inc)
		end
	elseif effectnameindex == EFFECT_TE_TELEPORT then
		local i, j, k, inc, vel
		local dir = { 0, 0, 0 }

		if quake then
			inc = R(4 / quality)
		else
			inc = R(8 / quality)
		end
		i = -16
		while i < 16 do
			j = -16
			while j < 16 do
				k = -24
				while k < 32 do
					dir[1], dir[2], dir[3] = R(i * 8), R(j * 8), R(k * 8)
					VectorNormalize(dir)
					vel = R(lhrandom(50, 113))
					if quake then
						local lt = R(lhrandom(0.2, 0.34))
						local pz = R(R(center[3] + k) + lhrandom(0, inc))
						local py = R(R(center[2] + j) + lhrandom(0, inc))
						local px = R(R(center[1] + i) + lhrandom(0, inc))
						CL_NewParticle(
							center,
							pt_alphastatic,
							particlepalette[7],
							particlepalette[14],
							tex_particle,
							1.5,
							0,
							255,
							0,
							0,
							0,
							px,
							py,
							pz,
							R(dir[1] * vel),
							R(dir[2] * vel),
							R(dir[3] * vel),
							0,
							0,
							0,
							0,
							true,
							lt,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					else
						local pz = R(R(center[3] + k) + lhrandom(0, inc))
						local py = R(R(center[2] + j) + lhrandom(0, inc))
						local px = R(R(center[1] + i) + lhrandom(0, inc))
						local a = R(inc * lhrandom(37, 63))
						CL_NewParticle(
							center,
							pt_alphastatic,
							particlepalette[7],
							particlepalette[14],
							tex_particle,
							1.5,
							0,
							a,
							R(inc * 187),
							0,
							0,
							px,
							py,
							pz,
							R(dir[1] * vel),
							R(dir[2] * vel),
							R(dir[3] * vel),
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					end
					k = R(k + inc)
				end
				j = R(j + inc)
			end
			i = R(i + inc)
		end
		if not quake then
			CL_NewParticle(
				center,
				pt_static,
				0xffffff,
				0xffffff,
				tex_particle,
				30,
				0,
				256,
				512,
				0,
				0,
				center[1],
				center[2],
				center[3],
				0,
				0,
				0,
				0,
				0,
				0,
				0,
				false,
				0,
				1,
				PBLEND_ADD,
				PARTICLE_BILLBOARD,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		end
		lightflash(lightmatrix, 200, 2.0, 2.0, 2.0, 400, 99.0, 1, R(0.25), 1, 0, 0)
	elseif effectnameindex == EFFECT_TE_TEI_G3 then
		CL_NewParticle(
			center,
			pt_beam,
			0xFFFFFF,
			0xFFFFFF,
			tex_beam,
			8,
			0,
			256,
			256,
			0,
			0,
			originmins[1],
			originmins[2],
			originmins[3],
			originmaxs[1],
			originmaxs[2],
			originmaxs[3],
			0,
			0,
			0,
			0,
			false,
			0,
			1,
			PBLEND_ADD,
			PARTICLE_HBEAM,
			-1,
			-1,
			-1,
			1,
			1,
			0,
			0,
			nil
		)
	elseif effectnameindex == EFFECT_TE_TEI_SMOKE then
		if cv.cl_particles_smoke.integer ~= 0 then
			count = R(count * R(R(0.25) * quality))
			while count > 0 do
				count = R(count - 1)
				local vx, vy, vz = rand3(velocitymins, velocitymaxs)
				local x, y, z = rand3(originmins, originmaxs)
				local tx = tex_smoke[band(rand(), 7)]
				CL_NewParticle(
					center,
					pt_smoke,
					0x202020,
					0x404040,
					tx,
					5,
					0,
					255,
					512,
					0,
					0,
					x,
					y,
					z,
					vx,
					vy,
					vz,
					0,
					0,
					R(1.5),
					6.0,
					true,
					0,
					1,
					PBLEND_ADD,
					PARTICLE_BILLBOARD,
					-1,
					-1,
					-1,
					1,
					1,
					0,
					0,
					nil
				)
			end
		end
	elseif effectnameindex == EFFECT_TE_TEI_BIGEXPLOSION then
		cl_particles.CL_ParticleExplosion(center)
		lightflash(lightmatrix, 500, 2.5, 2.0, 1.0, 500, 9999, 1, R(0.25), 0.5, 1, 1)
	elseif effectnameindex == EFFECT_TE_TEI_PLASMAHIT then
		local f
		R_Stain(center, 40, 40, 40, 40, 64, 88, 88, 88, 64)
		CL_SpawnDecalParticleForPoint(center, 6, 8, 255, tex_bulletdecal[band(rand(), 7)], 0xFFFFFF, 0xFFFFFF)
		if cv.cl_particles_smoke.integer ~= 0 then
			f = 0
			while f < count do
				local vx, vy, vz = rand3(velocitymins, velocitymaxs)
				local x, y, z = rand3(originmins, originmaxs)
				local tx = tex_smoke[band(rand(), 7)]
				CL_NewParticle(
					center,
					pt_smoke,
					0x202020,
					0x404040,
					tx,
					5,
					0,
					255,
					512,
					0,
					0,
					x,
					y,
					z,
					vx,
					vy,
					vz,
					0,
					0,
					20,
					155,
					true,
					0,
					1,
					PBLEND_ADD,
					PARTICLE_BILLBOARD,
					-1,
					-1,
					-1,
					1,
					1,
					0,
					0,
					nil
				)
				f = R(f + R(4.0 / quality))
			end
		end
		if cv.cl_particles_sparks.integer ~= 0 then
			f = 0
			while f < count do
				local vx, vy, vz = rand3(velocitymins, velocitymaxs)
				local x, y, z = rand3(originmins, originmaxs)
				local a = R(lhrandom(64, 255))
				CL_NewParticle(
					center,
					pt_spark,
					0x2030FF,
					0x80C0FF,
					tex_particle,
					2.0,
					0,
					a,
					512,
					0,
					0,
					x,
					y,
					z,
					vx,
					vy,
					vz,
					0,
					0,
					0,
					465,
					true,
					0,
					1,
					PBLEND_ADD,
					PARTICLE_SPARK,
					-1,
					-1,
					-1,
					1,
					1,
					0,
					0,
					nil
				)
				f = R(f + R(1.0 / quality))
			end
		end
		lightflash(lightmatrix, 500, 0.6, 1.2, 2.0, 2000, 9999, 1, R(0.25), R(0.25), 1, 1)
	elseif effectnameindex == EFFECT_EF_FLAME then
		if not spawnparticles then
			count = 0
		end
		count = R(count * R(300 * quality))
		while count > 0 do
			count = R(count - 1)
			local vx, vy, vz = rand3(velocitymins, velocitymaxs)
			local x, y, z = rand3(originmins, originmaxs)
			local a = R(lhrandom(64, 128))
			CL_NewParticle(
				center,
				pt_smoke,
				0x6f0f00,
				0xe3974f,
				tex_particle,
				4,
				0,
				a,
				384,
				-1,
				0,
				x,
				y,
				z,
				vx,
				vy,
				vz,
				1,
				4,
				16,
				128,
				true,
				0,
				1,
				PBLEND_ADD,
				PARTICLE_BILLBOARD,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		end
		lightflash(lightmatrix, 200, 2.0, 1.5, 0.5, 0, 0, 1, R(0.25), R(0.25), 1, 1)
	elseif effectnameindex == EFFECT_EF_STARDUST then
		if not spawnparticles then
			count = 0
		end
		count = R(count * R(200 * quality))
		while count > 0 do
			count = R(count - 1)
			local vx, vy, vz = rand3(velocitymins, velocitymaxs)
			local x, y, z = rand3(originmins, originmaxs)
			local a = R(lhrandom(64, 128))
			CL_NewParticle(
				center,
				pt_static,
				0x903010,
				0xFFD030,
				tex_particle,
				4,
				0,
				a,
				128,
				1,
				0,
				x,
				y,
				z,
				vx,
				vy,
				vz,
				R(0.2),
				R(0.8),
				16,
				128,
				true,
				0,
				1,
				PBLEND_ADD,
				PARTICLE_BILLBOARD,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		end
		lightflash(lightmatrix, 200, 1.0, 0.7, 0.3, 0, 0, 1, R(0.25), R(0.25), 1, 1)
	elseif libc.strneq(particleeffectname[effectnameindex], "TR_", 3) then
		local dir, pos = { 0, 0, 0 }, { 0, 0, 0 }
		local len, dec, qd
		local smoke, blood, bubbles, r, color, spawnedcount
		local scene = RENDER().r_refdef.scene

		if spawndlight and scene.numlights < MAX_DLIGHTS then
			local light = { 0, 0, 0, 0 }

			if effectnameindex == EFFECT_TR_ROCKET then
				light[1], light[2], light[3], light[4] = 3.0, 1.5, 0.5, 200
			elseif effectnameindex == EFFECT_TR_VORESPIKE then
				if gamemode == GAME_PRYDON and not quake then
					light[1], light[2], light[3], light[4] = R(0.3), R(0.6), R(1.2), 100
				else
					light[1], light[2], light[3], light[4] = R(1.2), 0.5, 1.0, 200
				end
			elseif effectnameindex == EFFECT_TR_NEXUIZPLASMA then
				light[1], light[2], light[3], light[4] = 0.75, 1.5, 3.0, 200
			end

			if light[4] ~= 0 then
				local traillightmatrix = matrixlib.new()
				matrixlib.Matrix4x4_CreateFromQuakeEntity(
					traillightmatrix,
					originmaxs[1],
					originmaxs[2],
					originmaxs[3],
					0,
					0,
					0,
					light[4]
				)
				local rt = templight(scene)
				RENDER().R_RTLight_Update(
					rt,
					false,
					traillightmatrix,
					light,
					-1,
					nil,
					true,
					1,
					R(0.25),
					0,
					1,
					1,
					bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
				)
				scene.lights[scene.numlights] = rt
				scene.numlights += 1
			end
		end

		if not spawnparticles then
			return
		end

		if originmaxs[1] == originmins[1] and originmaxs[2] == originmins[2] and originmaxs[3] == originmins[3] then
			return
		end

		dir[1], dir[2], dir[3] =
			R(originmaxs[1] - originmins[1]), R(originmaxs[2] - originmins[2]), R(originmaxs[3] - originmins[3])
		len = VectorNormalizeLength(dir)

		if ent then
			dec = R(-ent.persistent.trail_time)
			ent.persistent.trail_time = R(ent.persistent.trail_time + len)
			if ent.persistent.trail_time < R(0.01) then
				return
			end

			-- if we skip out, leave it reset
			ent.persistent.trail_time = 0.0
		else
			dec = 0
		end

		-- advance into this frame to reach the first puff location
		VectorMA(originmins, dec, dir, pos)
		len = R(len - dec)

		local particlesint = cv.cl_particles.integer ~= 0
		smoke = particlesint and cv.cl_particles_smoke.integer ~= 0
		blood = particlesint and cv.cl_particles_blood.integer ~= 0
		bubbles = particlesint
			and cv.cl_particles_bubbles.integer ~= 0
			and not quake
			and band(CL_PointSuperContents(pos), bor(SUPERCONTENTS_WATER, SUPERCONTENTS_SLIME)) ~= 0
		qd = R(1.0 / quality)
		spawnedcount = 0
		local smokealpha, smokefade = cv.cl_particles_smoke_alpha.value, cv.cl_particles_smoke_alphafade.value
		local bloodalpha = cv.cl_particles_blood_alpha.value

		while len >= 0 do
			spawnedcount += 1
			if not (spawnedcount <= 16384) then
				break
			end
			dec = 3
			if blood then
				if effectnameindex == EFFECT_TR_BLOOD then
					if quake then
						color = particlepalette[67 + band(rand(), 3)]
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							R(0.05),
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							3,
							0,
							true,
							2,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					else
						dec = 16
						local vx, vy, vz = rand3(velocitymins, velocitymaxs)
						local tx = tex_bloodparticle[band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_blood,
							0xFFFFFF,
							0xFFFFFF,
							tx,
							8,
							0,
							R(R(qd * bloodalpha) * 768.0),
							R(R(qd * bloodalpha) * 384.0),
							1,
							-1,
							pos[1],
							pos[2],
							pos[3],
							vx,
							vy,
							vz,
							1,
							4,
							0,
							64,
							true,
							0,
							1,
							PBLEND_INVMOD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					end
				elseif effectnameindex == EFFECT_TR_SLIGHTBLOOD then
					if quake then
						dec = 6
						color = particlepalette[67 + band(rand(), 3)]
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							R(0.05),
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							3,
							0,
							true,
							2,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					else
						dec = 32
						local vx, vy, vz = rand3(velocitymins, velocitymaxs)
						local tx = tex_bloodparticle[band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_blood,
							0xFFFFFF,
							0xFFFFFF,
							tx,
							8,
							0,
							R(R(qd * bloodalpha) * 768.0),
							R(R(qd * bloodalpha) * 384.0),
							1,
							-1,
							pos[1],
							pos[2],
							pos[3],
							vx,
							vy,
							vz,
							1,
							4,
							0,
							64,
							true,
							0,
							1,
							PBLEND_INVMOD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					end
				end
			end
			if smoke then
				if effectnameindex == EFFECT_TR_ROCKET then
					if quake then
						r = band(rand(), 3)
						color = particlepalette[ramp3[r]]
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							R(-0.05),
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							3,
							0,
							true,
							R(0.1372549 * (6 - r)),
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					else
						local tx = tex_smoke[band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_smoke,
							0x303030,
							0x606060,
							tx,
							3,
							0,
							R(smokealpha * 62),
							R(smokefade * 62),
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ADD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
						tx = tex_smoke[band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_static,
							0x801010,
							0xFFA020,
							tx,
							3,
							0,
							R(smokealpha * 288),
							R(smokefade * 1400),
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							20,
							true,
							0,
							1,
							PBLEND_ADD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					end
				elseif effectnameindex == EFFECT_TR_GRENADE then
					if quake then
						r = 2 + (rand() % 5)
						color = particlepalette[ramp3[r]]
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							R(-0.05),
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							3,
							0,
							true,
							R(0.1372549 * (6 - r)),
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					else
						local tx = tex_smoke[band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_smoke,
							0x303030,
							0x606060,
							tx,
							3,
							0,
							R(smokealpha * 50),
							R(smokefade * 75),
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ADD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					end
				elseif effectnameindex == EFFECT_TR_WIZSPIKE then
					if quake then
						dec = 6
						color = particlepalette[52 + band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							R(30 * dir[2]),
							R(30 * -dir[1]),
							0,
							0,
							0,
							0,
							0,
							true,
							0.5,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							R(30 * -dir[2]),
							R(30 * dir[1]),
							0,
							0,
							0,
							0,
							0,
							true,
							0.5,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					elseif gamemode == GAME_GOODVSBAD2 then
						dec = 6
						CL_NewParticle(
							center,
							pt_static,
							0x00002E,
							0x000030,
							tex_particle,
							6,
							0,
							128,
							384,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ADD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					else
						color = particlepalette[20 + band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_static,
							color,
							color,
							tex_particle,
							2,
							0,
							64,
							192,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ADD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					end
				elseif effectnameindex == EFFECT_TR_KNIGHTSPIKE then
					if quake then
						dec = 6
						color = particlepalette[230 + band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							R(30 * dir[2]),
							R(30 * -dir[1]),
							0,
							0,
							0,
							0,
							0,
							true,
							0.5,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							R(30 * -dir[2]),
							R(30 * dir[1]),
							0,
							0,
							0,
							0,
							0,
							true,
							0.5,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					else
						color = particlepalette[226 + band(rand(), 7)]
						CL_NewParticle(
							center,
							pt_static,
							color,
							color,
							tex_particle,
							2,
							0,
							64,
							192,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ADD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					end
				elseif effectnameindex == EFFECT_TR_VORESPIKE then
					if quake then
						color = particlepalette[152 + band(rand(), 3)]
						CL_NewParticle(
							center,
							pt_alphastatic,
							color,
							color,
							tex_particle,
							1.5,
							0,
							255,
							0,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							8,
							0,
							true,
							R(0.3),
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					elseif gamemode == GAME_GOODVSBAD2 then
						dec = 6
						local c2 = particlepalette[0 + band(rand(), 255)]
						local c1 = particlepalette[0 + band(rand(), 255)]
						CL_NewParticle(
							center,
							pt_alphastatic,
							c1,
							c2,
							tex_particle,
							6,
							0,
							255,
							384,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ALPHA,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					elseif gamemode == GAME_PRYDON then
						dec = 6
						CL_NewParticle(
							center,
							pt_static,
							0x103040,
							0x204050,
							tex_particle,
							6,
							0,
							64,
							192,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ADD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					else
						CL_NewParticle(
							center,
							pt_static,
							0x502030,
							0x502030,
							tex_particle,
							3,
							0,
							64,
							192,
							0,
							0,
							pos[1],
							pos[2],
							pos[3],
							0,
							0,
							0,
							0,
							0,
							0,
							0,
							true,
							0,
							1,
							PBLEND_ADD,
							PARTICLE_BILLBOARD,
							-1,
							-1,
							-1,
							1,
							1,
							0,
							0,
							nil
						)
					end
				elseif effectnameindex == EFFECT_TR_NEHAHRASMOKE then
					dec = 7
					local vz = R(lhrandom(4, 12))
					local tx = tex_smoke[band(rand(), 7)]
					CL_NewParticle(
						center,
						pt_alphastatic,
						0x303030,
						0x606060,
						tx,
						7,
						0,
						64,
						320,
						0,
						0,
						pos[1],
						pos[2],
						pos[3],
						0,
						0,
						vz,
						0,
						0,
						0,
						4,
						false,
						0,
						1,
						PBLEND_ALPHA,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				elseif effectnameindex == EFFECT_TR_NEXUIZPLASMA then
					dec = 4
					CL_NewParticle(
						center,
						pt_static,
						0x283880,
						0x283880,
						tex_particle,
						4,
						0,
						255,
						1024,
						0,
						0,
						pos[1],
						pos[2],
						pos[3],
						0,
						0,
						0,
						0,
						0,
						0,
						16,
						true,
						0,
						1,
						PBLEND_ADD,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				elseif effectnameindex == EFFECT_TR_GLOWTRAIL then
					CL_NewParticle(
						center,
						pt_alphastatic,
						particlepalette[palettecolor],
						particlepalette[palettecolor],
						tex_particle,
						5,
						0,
						128,
						320,
						0,
						0,
						pos[1],
						pos[2],
						pos[3],
						0,
						0,
						0,
						0,
						0,
						0,
						0,
						true,
						0,
						1,
						PBLEND_ALPHA,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				end
			end
			if bubbles then
				if effectnameindex == EFFECT_TR_ROCKET or effectnameindex == EFFECT_TR_GRENADE then
					local a = R(lhrandom(128, 512))
					CL_NewParticle(
						center,
						pt_bubble,
						0x404040,
						0x808080,
						tex_bubble,
						2,
						0,
						a,
						512,
						R(-0.25),
						R(1.5),
						pos[1],
						pos[2],
						pos[3],
						0,
						0,
						0,
						R(0.0625),
						R(0.25),
						0,
						16,
						true,
						0,
						1,
						PBLEND_ADD,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				end
			end
			-- advance to next time and position
			dec = R(dec * qd)
			len = R(len - dec)
			VectorMA(pos, dec, dir, pos)
		end
		if ent then
			ent.persistent.trail_time = len
		end
	else
		Con_DPrintf(
			"CL_ParticleEffect_Fallback: no fallback found for effect %s\n",
			particleeffectname[effectnameindex]
		)
	end
end
cl_particles.CL_ParticleEffect_Fallback = CL_ParticleEffect_Fallback

-- effect name -> times CL_NewParticlesFromEffectinfo / the fallback ran (diagnostics)
cl_particles.stats = {
	effects = {} :: { [string]: number },
	decalrequests = 0,
	decalsplats = 0,
	peak = 0,
}

-- this is also called on point effects with spawndlight = true and
-- spawnparticles = true
-- port: cl_particles.c CL_NewParticlesFromEffectinfo L1461-1680 @xonotic-v0.8.6
function CL_NewParticlesFromEffectinfo(
	effectnameindex: number,
	pcount: number,
	originmins: { number },
	originmaxs: { number },
	velocitymins: { number },
	velocitymaxs: { number },
	ent: any,
	palettecolor: number,
	spawndlight: boolean,
	spawnparticles: boolean,
	tintmins: { number }?,
	tintmaxs: { number }?,
	fade: number,
	wanttrail: boolean
)
	local found = false
	if
		effectnameindex < 1
		or effectnameindex >= MAX_PARTICLEEFFECTNAME
		or (particleeffectname[effectnameindex] or "") == ""
	then
		Con_DPrintf("Unknown effect number %i received from server\n", effectnameindex)
		return -- no such effect
	end
	do
		local st = cl_particles.stats.effects
		local nm = particleeffectname[effectnameindex]
		st[nm] = (st[nm] or 0) + 1
	end
	local cv = CV()
	local first = particleeffectinfo[0]
	if cv.cl_particles_quake.integer == 0 and first and first.effectnameindex ~= 0 then
		local cl = client.cl
		local supercontents
		local tex, staintex
		local center = { 0, 0, 0 }
		local traildir = { 0, 0, 0 }
		local trailpos = { 0, 0, 0 }
		local rvec = { 0, 0, 0 }
		local angles = { 0, 0, 0 }
		local velocity = { 0, 0, 0 }
		local forward = { 0, 0, 0 }
		local right = { 0, 0, 0 }
		local up = { 0, 0, 0 }
		local traillen
		local trailstep
		local underwater
		local immediatebloodstain
		local part
		local avgtint, tint = { 0, 0, 0, 0 }, { 0, 0, 0, 0 }
		local tintlerp
		local quality = cv.cl_particles_quality.value
		-- note this runs multiple effects with the same name, each one spawns only one kind of particle, so some effects need more than one
		VectorLerpHalf(originmins, originmaxs, center)
		supercontents = CL_PointSuperContents(center)
		underwater = band(supercontents, bor(SUPERCONTENTS_WATER, SUPERCONTENTS_SLIME)) ~= 0
		traildir[1], traildir[2], traildir[3] =
			R(originmaxs[1] - originmins[1]), R(originmaxs[2] - originmins[2]), R(originmaxs[3] - originmins[3])
		traillen = R(VectorLength(traildir))
		VectorNormalize(traildir)
		if tintmins then
			local tmx = tintmaxs :: { number }
			for k = 1, 4 do
				avgtint[k] = R(tintmins[k] + 0.5 * R(tmx[k] - tintmins[k]))
			end
		else
			avgtint[1], avgtint[2], avgtint[3], avgtint[4] = 1, 1, 1, 1
		end
		local effectinfoindex = 0
		while effectinfoindex < MAX_PARTICLEEFFECTINFO do
			local info = particleeffectinfo[effectinfoindex]
			if info == nil or info.effectnameindex == 0 then
				break
			end
			repeat
				if not (info.effectnameindex == effectnameindex and band(info.flags, PARTICLEEFFECT_DEFINED) ~= 0) then
					break
				end
				local definedastrail = info.trailspacing > 0

				local drawastrail = wanttrail
				if cv.cl_particles_forcetraileffects.integer ~= 0 then
					drawastrail = drawastrail or definedastrail
				end

				found = true
				if band(info.flags, PARTICLEEFFECT_UNDERWATER) ~= 0 and not underwater then
					break
				end
				if band(info.flags, PARTICLEEFFECT_NOTUNDERWATER) ~= 0 and underwater then
					break
				end

				-- spawn a dlight if requested
				if info.lightradiusstart > 0 and spawndlight then
					local tempmatrix = matrixlib.new()
					local scene = RENDER().r_refdef.scene
					if drawastrail then
						matrixlib.Matrix4x4_CreateTranslate(tempmatrix, originmaxs[1], originmaxs[2], originmaxs[3])
					else
						matrixlib.Matrix4x4_CreateTranslate(tempmatrix, center[1], center[2], center[3])
					end
					local lc = info.lightcolor
					if info.lighttime > 0 and info.lightradiusfade > 0 then
						-- light flash (explosion, etc)
						-- called when effect starts
						CL_AllocLightFlash(
							nil,
							tempmatrix,
							info.lightradiusstart,
							R(R(lc[1] * avgtint[1]) * avgtint[4]),
							R(R(lc[2] * avgtint[2]) * avgtint[4]),
							R(R(lc[3] * avgtint[3]) * avgtint[4]),
							info.lightradiusfade,
							info.lighttime,
							info.lightcubemapnum,
							-1,
							if info.lightshadow then 1 else 0,
							info.lightcorona[1],
							info.lightcorona[2],
							0,
							1,
							1,
							bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
						)
					elseif scene.numlights < MAX_DLIGHTS then
						-- glowing entity
						-- called by CL_LinkNetworkEntity
						lazy("prvm_cmds").Matrix4x4_Scale(tempmatrix, info.lightradiusstart, 1)
						rvec[1] = R(R(lc[1] * avgtint[1]) * avgtint[4])
						rvec[2] = R(R(lc[2] * avgtint[2]) * avgtint[4])
						rvec[3] = R(R(lc[3] * avgtint[3]) * avgtint[4])
						local rt = templight(scene)
						RENDER().R_RTLight_Update(
							rt,
							false,
							tempmatrix,
							rvec,
							-1,
							if info.lightcubemapnum > 0 then "cubemaps/" .. tostring(info.lightcubemapnum) else nil,
							info.lightshadow,
							info.lightcorona[1],
							info.lightcorona[2],
							0,
							1,
							1,
							bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
						)
						scene.lights[scene.numlights] = rt
						scene.numlights += 1
					end
				end

				if not spawnparticles then
					break
				end

				-- spawn particles
				tex = info.tex[1]
				if info.tex[2] > info.tex[1] then
					tex = toint(lhrandom(info.tex[1], info.tex[2]))
					tex = cmin(tex, info.tex[2] - 1)
				end
				if info.staintex[1] < 0 then
					staintex = info.staintex[1]
				else
					staintex = toint(lhrandom(info.staintex[1], info.staintex[2]))
					staintex = cmin(staintex, info.staintex[2] - 1)
				end
				if info.particletype == pt_decal then
					VectorMAM(0.5, velocitymins, 0.5, velocitymaxs, velocity)
					mathlib.AnglesFromVectors(angles, velocity, nil, false)
					mathlib.AngleVectors(angles, forward, right, up)
					local ro = info.relativeoriginoffset
					VectorMAMAMAM(1.0, center, ro[1], forward, ro[2], right, ro[3], up, trailpos)

					-- (arguments right to left: the alpha lhrandom before the size lhrandom)
					local a = R(lhrandomf(info.alpha[1], info.alpha[2]) * avgtint[4])
					local s = R(lhrandomf(info.size[1], info.size[2]))
					CL_SpawnDecalParticleForPoint(
						trailpos,
						info.originjitter[1],
						s,
						a,
						tex,
						int32(info.color[1]),
						int32(info.color[2])
					)
				elseif info.orientation == PARTICLE_HBEAM then
					if not drawastrail then
						break
					end

					mathlib.AnglesFromVectors(angles, traildir, nil, false)
					mathlib.AngleVectors(angles, forward, right, up)
					local ro = info.relativeoriginoffset
					VectorMAMAM(ro[1], forward, ro[2], right, ro[3], up, trailpos)

					-- (arguments right to left)
					local ssize = R(lhrandomf(info.stainsize[1], info.stainsize[2]))
					local salpha = R(lhrandomf(info.stainalpha[1], info.stainalpha[2]))
					local lt = R(lhrandomf(info.time[1], info.time[2]))
					local a = R(lhrandomf(info.alpha[1], info.alpha[2]))
					local s = R(lhrandomf(info.size[1], info.size[2]))
					CL_NewParticle(
						center,
						info.particletype,
						int32(info.color[1]),
						int32(info.color[2]),
						tex,
						s,
						info.size[3],
						a,
						info.alpha[3],
						0,
						0,
						R(originmins[1] + trailpos[1]),
						R(originmins[2] + trailpos[2]),
						R(originmins[3] + trailpos[3]),
						originmaxs[1],
						originmaxs[2],
						originmaxs[3],
						0,
						0,
						0,
						0,
						false,
						lt,
						info.stretchfactor,
						info.blendmode,
						info.orientation,
						int32(info.staincolor[1]),
						int32(info.staincolor[2]),
						staintex,
						salpha,
						ssize,
						0,
						0,
						if tintmins then avgtint else nil
					)
				else
					local cnt
					if cv.cl_particles.integer == 0 then
						break
					end
					local pty = info.particletype
					if pty == pt_smoke then
						if cv.cl_particles_smoke.integer == 0 then
							break
						end
					elseif pty == pt_spark then
						if cv.cl_particles_sparks.integer == 0 then
							break
						end
					elseif pty == pt_bubble then
						if cv.cl_particles_bubbles.integer == 0 then
							break
						end
					elseif pty == pt_blood then
						if cv.cl_particles_blood.integer == 0 then
							break
						end
					elseif pty == pt_rain then
						if cv.cl_particles_rain.integer == 0 then
							break
						end
					elseif pty == pt_snow then
						if cv.cl_particles_snow.integer == 0 then
							break
						end
					end

					cnt = info.countabsolute
					cnt = R(cnt + R(R(pcount * info.countmultiplier) * quality))
					-- if drawastrail is not set, we will
					-- use the regular cnt-based random
					-- particle spawning at the center; so
					-- do NOT apply trailspacing then!
					if drawastrail and definedastrail then
						cnt = R(cnt + R(R(traillen / info.trailspacing) * quality))
					end
					cnt = R(cnt * fade)
					if cnt == 0 then
						break -- nothing to draw
					end
					info.particleaccumulator += cnt

					if drawastrail or definedastrail then
						immediatebloodstain = false
					else
						local ib = cv.cl_decals_newsystem_immediatebloodstain.integer
						immediatebloodstain = (ib >= 1 and info.particletype == pt_blood) or (ib >= 2 and staintex ~= 0)
					end

					if drawastrail then
						trailpos[1], trailpos[2], trailpos[3] = originmins[1], originmins[2], originmins[3]
						trailstep = R(traillen / cnt)
					else
						trailpos[1], trailpos[2], trailpos[3] = center[1], center[2], center[3]
						trailstep = 0
					end

					if trailstep == 0 then
						VectorMAM(0.5, velocitymins, 0.5, velocitymaxs, velocity)
						mathlib.AnglesFromVectors(angles, velocity, nil, false)
					else
						mathlib.AnglesFromVectors(angles, traildir, nil, false)
					end

					mathlib.AngleVectors(angles, forward, right, up)
					local ro, rv = info.relativeoriginoffset, info.relativevelocityoffset
					VectorMAMAMAM(1.0, trailpos, ro[1], forward, ro[2], right, ro[3], up, trailpos)
					VectorMAMAM(rv[1], forward, rv[2], right, rv[3], up, velocity)
					info.particleaccumulator = bound(0, info.particleaccumulator, 16384)
					local oo, oj, vo, vj =
						info.originoffset, info.originjitter, info.velocityoffset, info.velocityjitter
					local vm = info.velocitymultiplier
					while info.particleaccumulator >= 1 do
						if info.tex[2] > info.tex[1] then
							tex = toint(lhrandom(info.tex[1], info.tex[2]))
							tex = cmin(tex, info.tex[2] - 1)
						end
						if not (drawastrail or definedastrail) then
							trailpos[1] = R(lhrandomf(originmins[1], originmaxs[1]))
							trailpos[2] = R(lhrandomf(originmins[2], originmaxs[2]))
							trailpos[3] = R(lhrandomf(originmins[3], originmaxs[3]))
						end
						if tintmins then
							local tmx = tintmaxs :: { number }
							tintlerp = R(lhrandom(0, 1))
							for k = 1, 4 do
								tint[k] = R(tintmins[k] + R(tintlerp * R(tmx[k] - tintmins[k])))
							end
						end
						VectorRandom(rvec)
						-- (the arguments right to left: spin, angle, stainsize, stainalpha, time, then the velocity
						-- z / y / x lhrandoms, alpha, size)
						local spin = R(lhrandomf(info.rotate[3], info.rotate[4]))
						local angle = R(lhrandomf(info.rotate[1], info.rotate[2]))
						local ssize = R(lhrandomf(info.stainsize[1], info.stainsize[2]))
						local salpha = R(lhrandomf(info.stainalpha[1], info.stainalpha[2]))
						local lt = R(lhrandomf(info.time[1], info.time[2]))
						-- (lhrandom is double: the sum stays double until the float parameter)
						local pvz = R(
							lhrandomf(velocitymins[3], velocitymaxs[3]) * vm + vo[3] + R(vj[3] * rvec[3]) + velocity[3]
						)
						local pvy = R(
							lhrandomf(velocitymins[2], velocitymaxs[2]) * vm + vo[2] + R(vj[2] * rvec[2]) + velocity[2]
						)
						local pvx = R(
							lhrandomf(velocitymins[1], velocitymaxs[1]) * vm + vo[1] + R(vj[1] * rvec[1]) + velocity[1]
						)
						local a = R(lhrandomf(info.alpha[1], info.alpha[2]))
						local s = R(lhrandomf(info.size[1], info.size[2]))
						part = CL_NewParticle(
							center,
							info.particletype,
							int32(info.color[1]),
							int32(info.color[2]),
							tex,
							s,
							info.size[3],
							a,
							info.alpha[3],
							info.gravity,
							info.bounce,
							R(R(trailpos[1] + oo[1]) + R(oj[1] * rvec[1])),
							R(R(trailpos[2] + oo[2]) + R(oj[2] * rvec[2])),
							R(R(trailpos[3] + oo[3]) + R(oj[3] * rvec[3])),
							pvx,
							pvy,
							pvz,
							info.airfriction,
							info.liquidfriction,
							0,
							0,
							info.countabsolute <= 0,
							lt,
							info.stretchfactor,
							info.blendmode,
							info.orientation,
							int32(info.staincolor[1]),
							int32(info.staincolor[2]),
							staintex,
							salpha,
							ssize,
							angle,
							spin,
							if tintmins then tint else nil
						)
						if immediatebloodstain and part then
							immediatebloodstain = false
							CL_ImmediateBloodStain(part)
						end
						if trailstep ~= 0 then
							VectorMA(trailpos, trailstep, traildir, trailpos)
						end
						info.particleaccumulator -= 1
					end
					if cl.num_particles > cl_particles.stats.peak then
						cl_particles.stats.peak = cl.num_particles
					end
				end
			until true
			effectinfoindex += 1
		end
	end
	if not found then
		CL_ParticleEffect_Fallback(
			effectnameindex,
			pcount,
			originmins,
			originmaxs,
			velocitymins,
			velocitymaxs,
			ent,
			palettecolor,
			spawndlight,
			spawnparticles,
			wanttrail
		)
	end
end
cl_particles.CL_NewParticlesFromEffectinfo = CL_NewParticlesFromEffectinfo

-- port: cl_particles.c CL_ParticleTrail L1682-1685 @xonotic-v0.8.6
function cl_particles.CL_ParticleTrail(
	effectnameindex: number,
	pcount: number,
	originmins: { number },
	originmaxs: { number },
	velocitymins: { number },
	velocitymaxs: { number },
	ent: any,
	palettecolor: number,
	spawndlight: boolean,
	spawnparticles: boolean,
	tintmins: { number }?,
	tintmaxs: { number }?,
	fade: number
)
	CL_NewParticlesFromEffectinfo(
		effectnameindex,
		pcount,
		originmins,
		originmaxs,
		velocitymins,
		velocitymaxs,
		ent,
		palettecolor,
		spawndlight,
		spawnparticles,
		tintmins,
		tintmaxs,
		fade,
		true
	)
end

-- port: cl_particles.c CL_ParticleBox L1687-1690 @xonotic-v0.8.6
function cl_particles.CL_ParticleBox(
	effectnameindex: number,
	pcount: number,
	originmins: { number },
	originmaxs: { number },
	velocitymins: { number },
	velocitymaxs: { number },
	ent: any,
	palettecolor: number,
	spawndlight: boolean,
	spawnparticles: boolean,
	tintmins: { number }?,
	tintmaxs: { number }?,
	fade: number
)
	CL_NewParticlesFromEffectinfo(
		effectnameindex,
		pcount,
		originmins,
		originmaxs,
		velocitymins,
		velocitymaxs,
		ent,
		palettecolor,
		spawndlight,
		spawnparticles,
		tintmins,
		tintmaxs,
		fade,
		false
	)
end

-- note: this one ONLY does boxes!
-- port: cl_particles.c CL_ParticleEffect L1693-1696 @xonotic-v0.8.6
function cl_particles.CL_ParticleEffect(
	effectnameindex: number,
	pcount: number,
	originmins: { number },
	originmaxs: { number },
	velocitymins: { number },
	velocitymaxs: { number },
	ent: any,
	palettecolor: number
)
	cl_particles.CL_ParticleBox(
		effectnameindex,
		pcount,
		originmins,
		originmaxs,
		velocitymins,
		velocitymaxs,
		ent,
		palettecolor,
		true,
		true,
		nil,
		nil,
		1
	)
end

-- mathlib.c m_bytenormals (anorms.h), float
local m_bytenormals: { { number } } = {}
do
	local t = {
		-0.525731,
		0.000000,
		0.850651,
		-0.442863,
		0.238856,
		0.864188,
		-0.295242,
		0.000000,
		0.955423,
		-0.309017,
		0.500000,
		0.809017,
		-0.162460,
		0.262866,
		0.951056,
		0.000000,
		0.000000,
		1.000000,
		0.000000,
		0.850651,
		0.525731,
		-0.147621,
		0.716567,
		0.681718,
		0.147621,
		0.716567,
		0.681718,
		0.000000,
		0.525731,
		0.850651,
		0.309017,
		0.500000,
		0.809017,
		0.525731,
		0.000000,
		0.850651,
		0.295242,
		0.000000,
		0.955423,
		0.442863,
		0.238856,
		0.864188,
		0.162460,
		0.262866,
		0.951056,
		-0.681718,
		0.147621,
		0.716567,
		-0.809017,
		0.309017,
		0.500000,
		-0.587785,
		0.425325,
		0.688191,
		-0.850651,
		0.525731,
		0.000000,
		-0.864188,
		0.442863,
		0.238856,
		-0.716567,
		0.681718,
		0.147621,
		-0.688191,
		0.587785,
		0.425325,
		-0.500000,
		0.809017,
		0.309017,
		-0.238856,
		0.864188,
		0.442863,
		-0.425325,
		0.688191,
		0.587785,
		-0.716567,
		0.681718,
		-0.147621,
		-0.500000,
		0.809017,
		-0.309017,
		-0.525731,
		0.850651,
		0.000000,
		0.000000,
		0.850651,
		-0.525731,
		-0.238856,
		0.864188,
		-0.442863,
		0.000000,
		0.955423,
		-0.295242,
		-0.262866,
		0.951056,
		-0.162460,
		0.000000,
		1.000000,
		0.000000,
		0.000000,
		0.955423,
		0.295242,
		-0.262866,
		0.951056,
		0.162460,
		0.238856,
		0.864188,
		0.442863,
		0.262866,
		0.951056,
		0.162460,
		0.500000,
		0.809017,
		0.309017,
		0.238856,
		0.864188,
		-0.442863,
		0.262866,
		0.951056,
		-0.162460,
		0.500000,
		0.809017,
		-0.309017,
		0.850651,
		0.525731,
		0.000000,
		0.716567,
		0.681718,
		0.147621,
		0.716567,
		0.681718,
		-0.147621,
		0.525731,
		0.850651,
		0.000000,
		0.425325,
		0.688191,
		0.587785,
		0.864188,
		0.442863,
		0.238856,
		0.688191,
		0.587785,
		0.425325,
		0.809017,
		0.309017,
		0.500000,
		0.681718,
		0.147621,
		0.716567,
		0.587785,
		0.425325,
		0.688191,
		0.955423,
		0.295242,
		0.000000,
		1.000000,
		0.000000,
		0.000000,
		0.951056,
		0.162460,
		0.262866,
		0.850651,
		-0.525731,
		0.000000,
		0.955423,
		-0.295242,
		0.000000,
		0.864188,
		-0.442863,
		0.238856,
		0.951056,
		-0.162460,
		0.262866,
		0.809017,
		-0.309017,
		0.500000,
		0.681718,
		-0.147621,
		0.716567,
		0.850651,
		0.000000,
		0.525731,
		0.864188,
		0.442863,
		-0.238856,
		0.809017,
		0.309017,
		-0.500000,
		0.951056,
		0.162460,
		-0.262866,
		0.525731,
		0.000000,
		-0.850651,
		0.681718,
		0.147621,
		-0.716567,
		0.681718,
		-0.147621,
		-0.716567,
		0.850651,
		0.000000,
		-0.525731,
		0.809017,
		-0.309017,
		-0.500000,
		0.864188,
		-0.442863,
		-0.238856,
		0.951056,
		-0.162460,
		-0.262866,
		0.147621,
		0.716567,
		-0.681718,
		0.309017,
		0.500000,
		-0.809017,
		0.425325,
		0.688191,
		-0.587785,
		0.442863,
		0.238856,
		-0.864188,
		0.587785,
		0.425325,
		-0.688191,
		0.688191,
		0.587785,
		-0.425325,
		-0.147621,
		0.716567,
		-0.681718,
		-0.309017,
		0.500000,
		-0.809017,
		0.000000,
		0.525731,
		-0.850651,
		-0.525731,
		0.000000,
		-0.850651,
		-0.442863,
		0.238856,
		-0.864188,
		-0.295242,
		0.000000,
		-0.955423,
		-0.162460,
		0.262866,
		-0.951056,
		0.000000,
		0.000000,
		-1.000000,
		0.295242,
		0.000000,
		-0.955423,
		0.162460,
		0.262866,
		-0.951056,
		-0.442863,
		-0.238856,
		-0.864188,
		-0.309017,
		-0.500000,
		-0.809017,
		-0.162460,
		-0.262866,
		-0.951056,
		0.000000,
		-0.850651,
		-0.525731,
		-0.147621,
		-0.716567,
		-0.681718,
		0.147621,
		-0.716567,
		-0.681718,
		0.000000,
		-0.525731,
		-0.850651,
		0.309017,
		-0.500000,
		-0.809017,
		0.442863,
		-0.238856,
		-0.864188,
		0.162460,
		-0.262866,
		-0.951056,
		0.238856,
		-0.864188,
		-0.442863,
		0.500000,
		-0.809017,
		-0.309017,
		0.425325,
		-0.688191,
		-0.587785,
		0.716567,
		-0.681718,
		-0.147621,
		0.688191,
		-0.587785,
		-0.425325,
		0.587785,
		-0.425325,
		-0.688191,
		0.000000,
		-0.955423,
		-0.295242,
		0.000000,
		-1.000000,
		0.000000,
		0.262866,
		-0.951056,
		-0.162460,
		0.000000,
		-0.850651,
		0.525731,
		0.000000,
		-0.955423,
		0.295242,
		0.238856,
		-0.864188,
		0.442863,
		0.262866,
		-0.951056,
		0.162460,
		0.500000,
		-0.809017,
		0.309017,
		0.716567,
		-0.681718,
		0.147621,
		0.525731,
		-0.850651,
		0.000000,
		-0.238856,
		-0.864188,
		-0.442863,
		-0.500000,
		-0.809017,
		-0.309017,
		-0.262866,
		-0.951056,
		-0.162460,
		-0.850651,
		-0.525731,
		0.000000,
		-0.716567,
		-0.681718,
		-0.147621,
		-0.716567,
		-0.681718,
		0.147621,
		-0.525731,
		-0.850651,
		0.000000,
		-0.500000,
		-0.809017,
		0.309017,
		-0.238856,
		-0.864188,
		0.442863,
		-0.262866,
		-0.951056,
		0.162460,
		-0.864188,
		-0.442863,
		0.238856,
		-0.809017,
		-0.309017,
		0.500000,
		-0.688191,
		-0.587785,
		0.425325,
		-0.681718,
		-0.147621,
		0.716567,
		-0.442863,
		-0.238856,
		0.864188,
		-0.587785,
		-0.425325,
		0.688191,
		-0.309017,
		-0.500000,
		0.809017,
		-0.147621,
		-0.716567,
		0.681718,
		-0.425325,
		-0.688191,
		0.587785,
		-0.162460,
		-0.262866,
		0.951056,
		0.442863,
		-0.238856,
		0.864188,
		0.162460,
		-0.262866,
		0.951056,
		0.309017,
		-0.500000,
		0.809017,
		0.147621,
		-0.716567,
		0.681718,
		0.000000,
		-0.525731,
		0.850651,
		0.425325,
		-0.688191,
		0.587785,
		0.587785,
		-0.425325,
		0.688191,
		0.688191,
		-0.587785,
		0.425325,
		-0.955423,
		0.295242,
		0.000000,
		-0.951056,
		0.162460,
		0.262866,
		-1.000000,
		0.000000,
		0.000000,
		-0.850651,
		0.000000,
		0.525731,
		-0.955423,
		-0.295242,
		0.000000,
		-0.951056,
		-0.162460,
		0.262866,
		-0.864188,
		0.442863,
		-0.238856,
		-0.951056,
		0.162460,
		-0.262866,
		-0.809017,
		0.309017,
		-0.500000,
		-0.864188,
		-0.442863,
		-0.238856,
		-0.951056,
		-0.162460,
		-0.262866,
		-0.809017,
		-0.309017,
		-0.500000,
		-0.681718,
		0.147621,
		-0.716567,
		-0.681718,
		-0.147621,
		-0.716567,
		-0.850651,
		0.000000,
		-0.525731,
		-0.688191,
		0.587785,
		-0.425325,
		-0.587785,
		0.425325,
		-0.688191,
		-0.425325,
		0.688191,
		-0.587785,
		-0.425325,
		-0.688191,
		-0.587785,
		-0.587785,
		-0.425325,
		-0.688191,
		-0.688191,
		-0.587785,
		-0.425325,
	}
	for i = 0, NUMVERTEXNORMALS - 1 do
		m_bytenormals[i] = { R(t[i * 3 + 1]), R(t[i * 3 + 2]), R(t[i * 3 + 3]) }
	end
end

-- static vec3_t avelocities[NUMVERTEXNORMALS] (CL_EntityParticles)
local avelocities: { { number } } = {}
for i = 0, NUMVERTEXNORMALS - 1 do
	avelocities[i] = { 0, 0, 0 }
end

--[[
===============
CL_EntityParticles
===============
]]
-- port: cl_particles.c CL_EntityParticles L1703-1728 @xonotic-v0.8.6
function cl_particles.CL_EntityParticles(ent: any)
	local cl = client.cl
	local pitch, yaw
	local dist, beamlength = 64, 16
	local org, v = { 0, 0, 0 }, { 0, 0, 0 }
	if CV().cl_particles.integer == 0 then
		return
	end
	if cl.time <= cl.oldtime then
		return -- don't spawn new entity particles while paused
	end

	lazy("cl_collision").Matrix4x4_OriginFromMatrix(ent.render.matrix, org)

	if avelocities[0][1] == 0 then
		for i = 0, NUMVERTEXNORMALS - 1 do
			for j = 1, 3 do
				avelocities[i][j] = R(lhrandom(0, 2.55))
			end
		end
	end

	for i = 0, NUMVERTEXNORMALS - 1 do
		yaw = R(cl.time * avelocities[i][1])
		pitch = R(cl.time * avelocities[i][2])
		local n = m_bytenormals[i]
		v[1] = R(R(org[1] + R(n[1] * dist)) + R(libm.cos(pitch) * libm.cos(yaw)) * beamlength)
		v[2] = R(R(org[2] + R(n[2] * dist)) + R(libm.cos(pitch) * libm.sin(yaw)) * beamlength)
		v[3] = R(R(org[3] + R(n[3] * dist)) + R(-libm.sin(pitch)) * beamlength)
		CL_NewParticle(
			org,
			pt_entityparticle,
			particlepalette[0x6f],
			particlepalette[0x6f],
			tex_particle,
			1,
			0,
			255,
			0,
			0,
			0,
			v[1],
			v[2],
			v[3],
			0,
			0,
			0,
			0,
			0,
			0,
			0,
			true,
			0,
			1,
			PBLEND_ALPHA,
			PARTICLE_BILLBOARD,
			-1,
			-1,
			-1,
			1,
			1,
			0,
			0,
			nil
		)
	end
end

-- port: cl_particles.c CL_ReadPointFile_f L1731-1797 @xonotic-v0.8.6
function CL_ReadPointFile_f()
	local cl = client.cl
	local org, leakorg = { 0, 0, 0 }, { 0, 0, 0 }
	local vecorg = { 0, 0, 0 }
	local r, c, s
	local name

	if not cl.worldmodel then
		return
	end

	name = strlcpy(cl.worldnamenoextension .. ".pts", MAX_QPATH)
	local pointfile = fs.FS_LoadFile(name, true)
	if not pointfile then
		Con_Printf("Could not open %s\n", name)
		return
	end

	Con_Printf("Reading %s...\n", name)
	c = 0
	s = 0
	local pos = 1
	local n = #pointfile
	while pos <= n and string.byte(pointfile, pos) ~= 0 do
		while pos <= n and (string.byte(pointfile, pos) == 10 or string.byte(pointfile, pos) == 13) do
			pos += 1
		end
		if pos > n or string.byte(pointfile, pos) == 0 then
			break
		end
		local t = pos
		while
			t <= n
			and string.byte(pointfile, t) ~= 0
			and string.byte(pointfile, t) ~= 10
			and string.byte(pointfile, t) ~= 13
		do
			t += 1
		end
		-- sscanf(pointfilepos, "%lf %lf %lf", ...)
		local line = string.sub(pointfile, pos, t - 1)
		r = 0
		local at = 1
		for k = 1, 3 do
			local v, e = libc.strtod(line, at)
			if e == at then
				break
			end
			org[k] = v
			at = e
			r += 1
		end
		vecorg[1], vecorg[2], vecorg[3] = R(org[1]), R(org[2]), R(org[3])
		pos = t
		if r ~= 3 then
			break
		end
		if c == 0 then
			leakorg[1], leakorg[2], leakorg[3] = org[1], org[2], org[3]
		end
		c += 1

		if cl.num_particles < cl.max_particles - 3 then
			s += 1
			local col = particlepalette[band(-c, 15)]
			CL_NewParticle(
				vecorg,
				pt_alphastatic,
				col,
				col,
				tex_particle,
				2,
				0,
				255,
				0,
				0,
				0,
				R(org[1]),
				R(org[2]),
				R(org[3]),
				0,
				0,
				0,
				0,
				0,
				0,
				0,
				true,
				1073741824,
				1,
				PBLEND_ALPHA,
				PARTICLE_BILLBOARD,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		end
	end
	vecorg[1], vecorg[2], vecorg[3] = R(leakorg[1]), R(leakorg[2]), R(leakorg[3])
	Con_Printf(
		"%i points read (%i particles spawned)\nLeak at %s %s %s\n",
		c,
		s,
		libc.format1("", -1, -1, "f", leakorg[1]),
		libc.format1("", -1, -1, "f", leakorg[2]),
		libc.format1("", -1, -1, "f", leakorg[3])
	)

	if c == 0 then
		return
	end

	local function beam(color: number, x1: number, y1: number, z1: number, x2: number, y2: number, z2: number)
		CL_NewParticle(
			vecorg,
			pt_beam,
			color,
			color,
			tex_beam,
			64,
			0,
			255,
			0,
			0,
			0,
			R(x1),
			R(y1),
			R(z1),
			R(x2),
			R(y2),
			R(z2),
			0,
			0,
			0,
			0,
			false,
			1073741824,
			1,
			PBLEND_ADD,
			PARTICLE_HBEAM,
			-1,
			-1,
			-1,
			1,
			1,
			0,
			0,
			nil
		)
	end
	beam(0xFF0000, org[1] - 4096, org[2], org[3], org[1] + 4096, org[2], org[3])
	beam(0x00FF00, org[1], org[2] - 4096, org[3], org[1], org[2] + 4096, org[3])
	beam(0x0000FF, org[1], org[2], org[3] - 4096, org[1], org[2], org[3] + 4096)
end
cl_particles.CL_ReadPointFile_f = CL_ReadPointFile_f

--[[
===============
CL_ParticleExplosion

===============
]]
-- port: cl_particles.c CL_ParticleExplosion L1831-1892 @xonotic-v0.8.6
function cl_particles.CL_ParticleExplosion(org: { number })
	local i
	local cv = CV()
	R_Stain(org, 96, 40, 40, 40, 64, 88, 88, 88, 64)
	CL_SpawnDecalParticleForPoint(org, 40, 48, 255, tex_bulletdecal[band(rand(), 7)], 0xFFFFFF, 0xFFFFFF)

	if cv.cl_particles_quake.integer ~= 0 then
		for k = 0, 1023 do
			local r, color
			r = band(rand(), 3)
			if band(k, 1) ~= 0 then
				color = particlepalette[ramp1[r]]
				CL_NewParticle(
					org,
					pt_alphastatic,
					color,
					color,
					tex_particle,
					1.5,
					0,
					255,
					0,
					0,
					0,
					org[1],
					org[2],
					org[3],
					0,
					0,
					0,
					-4,
					-4,
					16,
					256,
					true,
					R(0.1006 * (8 - r)),
					1,
					PBLEND_ALPHA,
					PARTICLE_BILLBOARD,
					-1,
					-1,
					-1,
					1,
					1,
					0,
					0,
					nil
				)
			else
				color = particlepalette[ramp2[r]]
				CL_NewParticle(
					org,
					pt_alphastatic,
					color,
					color,
					tex_particle,
					1.5,
					0,
					255,
					0,
					0,
					0,
					org[1],
					org[2],
					org[3],
					0,
					0,
					0,
					1,
					1,
					16,
					256,
					true,
					R(0.0669 * (8 - r)),
					1,
					PBLEND_ALPHA,
					PARTICLE_BILLBOARD,
					-1,
					-1,
					-1,
					1,
					1,
					0,
					0,
					nil
				)
			end
		end
	else
		i = CL_PointSuperContents(org)
		local quality = cv.cl_particles_quality.value
		if band(i, bor(SUPERCONTENTS_SLIME, SUPERCONTENTS_WATER)) ~= 0 then
			if cv.cl_particles.integer ~= 0 and cv.cl_particles_bubbles.integer ~= 0 then
				i = 0
				while i < 128 * quality do
					local a = R(lhrandom(128, 255))
					CL_NewParticle(
						org,
						pt_bubble,
						0x404040,
						0x808080,
						tex_bubble,
						2,
						0,
						a,
						128,
						R(-0.125),
						R(1.5),
						org[1],
						org[2],
						org[3],
						0,
						0,
						0,
						R(0.0625),
						R(0.25),
						16,
						96,
						true,
						0,
						1,
						PBLEND_ADD,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
					i += 1
				end
			end
		else
			if
				cv.cl_particles.integer ~= 0
				and cv.cl_particles_sparks.integer ~= 0
				and cv.cl_particles_explosions_sparks.integer ~= 0
			then
				i = 0
				while i < 512 * quality do
					local k = 0
					local v, v2 = { 0, 0, 0 }, { 0, 0, 0 }
					local trace
					repeat
						VectorRandom(v2)
						VectorMA(org, 128, v2, v)
						trace = CL_TraceLine(
							org,
							v,
							MOVE_NOMONSTERS,
							nil,
							SUPERCONTENTS_SOLID,
							0,
							0,
							extendmovelength(),
							true,
							false,
							nil,
							false,
							false
						)
					until not (k < 16 and trace.fraction < R(0.1))
					v2[1] = R(trace.endpos[1] - org[1])
					v2[2] = R(trace.endpos[2] - org[2])
					v2[3] = R(trace.endpos[3] - org[3])
					v2[1], v2[2], v2[3] = R(v2[1] * 2.0), R(v2[2] * 2.0), R(v2[3] * 2.0)
					local a = R(lhrandom(0, 255))
					CL_NewParticle(
						org,
						pt_spark,
						0x903010,
						0xFFD030,
						tex_particle,
						1.0,
						0,
						a,
						512,
						0,
						0,
						org[1],
						org[2],
						org[3],
						v2[1],
						v2[2],
						v2[3],
						0,
						0,
						0,
						0,
						true,
						0,
						1,
						PBLEND_ADD,
						PARTICLE_SPARK,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
					i += 1
				end
			end
		end
	end

	if cv.cl_particles_explosions_shell.integer ~= 0 then
		lazy("r_explosion").R_NewExplosion(org)
	end
end

--[[
===============
CL_ParticleExplosion2

===============
]]
-- port: cl_particles.c CL_ParticleExplosion2 L1900-1913 @xonotic-v0.8.6
function cl_particles.CL_ParticleExplosion2(org: { number }, colorStart: number, colorLength: number)
	local i, k
	local cv = CV()
	if cv.cl_particles.integer == 0 then
		return
	end
	local quality = cv.cl_particles_quality.value

	i = 0
	while i < 512 * quality do
		-- (C's int % truncates toward zero)
		k = particlepalette[colorStart + math.fmod(i, colorLength)]
		if cv.cl_particles_quake.integer ~= 0 then
			CL_NewParticle(
				org,
				pt_alphastatic,
				k,
				k,
				tex_particle,
				1,
				0,
				255,
				0,
				0,
				0,
				org[1],
				org[2],
				org[3],
				0,
				0,
				0,
				-4,
				-4,
				16,
				256,
				true,
				R(0.3),
				1,
				PBLEND_ALPHA,
				PARTICLE_BILLBOARD,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		else
			-- (arguments right to left: the liquid friction, air friction, then size lhrandom)
			local lf = R(lhrandom(1.5, 3))
			local af = R(lhrandom(1.5, 3))
			local s = R(lhrandom(0.5, 1.5))
			CL_NewParticle(
				org,
				pt_alphastatic,
				k,
				k,
				tex_particle,
				s,
				0,
				255,
				512,
				0,
				0,
				org[1],
				org[2],
				org[3],
				0,
				0,
				0,
				af,
				lf,
				8,
				192,
				true,
				0,
				1,
				PBLEND_ALPHA,
				PARTICLE_BILLBOARD,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		end
		i += 1
	end
end

-- port: cl_particles.c CL_Sparks L1915-1925 @xonotic-v0.8.6
function CL_Sparks(
	originmins: { number },
	originmaxs: { number },
	velocitymins: { number },
	velocitymaxs: { number },
	sparkcount: number
)
	local cl = client.cl
	local cv = CV()
	local center = { 0, 0, 0 }
	VectorMAM(0.5, originmins, 0.5, originmaxs, center)
	if cv.cl_particles_sparks.integer ~= 0 then
		sparkcount = R(sparkcount * cv.cl_particles_quality.value)
		while sparkcount > 0 do
			sparkcount = R(sparkcount - 1)
			local vz = R(lhrandomf(velocitymins[3], velocitymaxs[3]) + R(cl.movevars_gravity * R(0.1)))
			local vy = R(lhrandomf(velocitymins[2], velocitymaxs[2]))
			local vx = R(lhrandomf(velocitymins[1], velocitymaxs[1]))
			local x, y, z = rand3(originmins, originmaxs)
			local a = R(lhrandom(64, 255))
			CL_NewParticle(
				center,
				pt_spark,
				particlepalette[0x68],
				particlepalette[0x6f],
				tex_particle,
				0.5,
				0,
				a,
				512,
				1,
				0,
				x,
				y,
				z,
				vx,
				vy,
				vz,
				0,
				0,
				0,
				64,
				true,
				0,
				1,
				PBLEND_ADD,
				PARTICLE_SPARK,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		end
	end
end
cl_particles.CL_Sparks = CL_Sparks

-- port: cl_particles.c CL_Smoke L1927-1937 @xonotic-v0.8.6
function CL_Smoke(
	originmins: { number },
	originmaxs: { number },
	velocitymins: { number },
	velocitymaxs: { number },
	smokecount: number
)
	local cv = CV()
	local center = { 0, 0, 0 }
	VectorMAM(0.5, originmins, 0.5, originmaxs, center)
	if cv.cl_particles_smoke.integer ~= 0 then
		smokecount = R(smokecount * cv.cl_particles_quality.value)
		while smokecount > 0 do
			smokecount = R(smokecount - 1)
			local vj = if smokecount > 0 then 16 else 0
			local vx, vy, vz = rand3(velocitymins, velocitymaxs)
			local x, y, z = rand3(originmins, originmaxs)
			local tx = tex_smoke[band(rand(), 7)]
			CL_NewParticle(
				center,
				pt_smoke,
				0x101010,
				0x101010,
				tx,
				2,
				2,
				255,
				256,
				0,
				0,
				x,
				y,
				z,
				vx,
				vy,
				vz,
				0,
				0,
				0,
				vj,
				true,
				0,
				1,
				PBLEND_ADD,
				PARTICLE_BILLBOARD,
				-1,
				-1,
				-1,
				1,
				1,
				0,
				0,
				nil
			)
		end
	end
end
cl_particles.CL_Smoke = CL_Smoke

-- port: cl_particles.c CL_ParticleCube L1939-1952 @xonotic-v0.8.6
-- (gravity: vec_t; engine/cl_parse.luau passes C's `colorLength != 0` as a boolean: 1 / 0)
function cl_particles.CL_ParticleCube(
	mins: { number },
	maxs: { number },
	dir: { number },
	count: number,
	colorbase: number,
	gravity: any,
	randomvel: number
)
	local center = { 0, 0, 0 }
	local k
	local cv = CV()
	if cv.cl_particles.integer == 0 then
		return
	end
	local grav: number = if type(gravity) == "boolean" then (if gravity then 1 else 0) else R(gravity)
	VectorMAM(0.5, mins, 0.5, maxs, center)

	count = toint(count * cv.cl_particles_quality.value)
	while count ~= 0 do
		count -= 1
		k = particlepalette[colorbase + band(rand(), 3)]
		local x, y, z = rand3(mins, maxs)
		CL_NewParticle(
			center,
			pt_alphastatic,
			k,
			k,
			tex_particle,
			2,
			0,
			255,
			128,
			grav,
			0,
			x,
			y,
			z,
			dir[1],
			dir[2],
			dir[3],
			0,
			0,
			0,
			R(randomvel),
			true,
			0,
			1,
			PBLEND_ALPHA,
			PARTICLE_BILLBOARD,
			-1,
			-1,
			-1,
			1,
			1,
			0,
			0,
			nil
		)
	end
end

-- port: cl_particles.c CL_ParticleRain L1954-2008 @xonotic-v0.8.6
function cl_particles.CL_ParticleRain(
	mins: { number },
	maxs: { number },
	dir: { number },
	count: number,
	colorbase: number,
	type: number
)
	local cl = client.cl
	local k
	local minz, maxz, lifetime = 0, 0, 30
	local org = { 0, 0, 0 }
	local cv = CV()
	if cv.cl_particles.integer == 0 then
		return
	end
	if dir[3] < 0 then -- falling
		minz = R(maxs[3] + dir[3] * 0.1)
		maxz = maxs[3]
		if cl.worldmodel then
			local d = R(-dir[3])
			lifetime = R(R(maxz - cl.worldmodel.normalmins[3]) / (if 1 > d then 1 else d))
		end
	else -- rising??
		minz = mins[3]
		maxz = R(maxs[3] + dir[3] * 0.1)
		if cl.worldmodel then
			lifetime = R(R(cl.worldmodel.normalmaxs[3] - minz) / (if 1 > dir[3] then 1 else dir[3]))
		end
	end

	count = toint(count * cv.cl_particles_quality.value)

	if type == 0 then
		if cv.cl_particles_rain.integer ~= 0 then
			count *= 4 -- ick, this should be in the mod or maps?

			while count ~= 0 do
				count -= 1
				k = particlepalette[colorbase + band(rand(), 3)]
				-- (VectorSet's three statements in order)
				org[1] = R(lhrandomf(mins[1], maxs[1]))
				org[2] = R(lhrandomf(mins[2], maxs[2]))
				org[3] = R(lhrandomf(minz, maxz))
				local a = R(lhrandom(32, 64))
				if gamemode == GAME_GOODVSBAD2 then
					CL_NewParticle(
						org,
						pt_rain,
						k,
						k,
						tex_particle,
						20,
						0,
						a,
						0,
						0,
						-1,
						org[1],
						org[2],
						org[3],
						dir[1],
						dir[2],
						dir[3],
						0,
						0,
						0,
						0,
						true,
						lifetime,
						1,
						PBLEND_ADD,
						PARTICLE_SPARK,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				else
					CL_NewParticle(
						org,
						pt_rain,
						k,
						k,
						tex_particle,
						0.5,
						0,
						a,
						0,
						0,
						-1,
						org[1],
						org[2],
						org[3],
						dir[1],
						dir[2],
						dir[3],
						0,
						0,
						0,
						0,
						true,
						lifetime,
						1,
						PBLEND_ADD,
						PARTICLE_SPARK,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				end
			end
		end
	elseif type == 1 then
		if cv.cl_particles_snow.integer ~= 0 then
			while count ~= 0 do
				count -= 1
				k = particlepalette[colorbase + band(rand(), 3)]
				org[1] = R(lhrandomf(mins[1], maxs[1]))
				org[2] = R(lhrandomf(mins[2], maxs[2]))
				org[3] = R(lhrandomf(minz, maxz))
				local a = R(lhrandom(64, 128))
				if gamemode == GAME_GOODVSBAD2 then
					CL_NewParticle(
						org,
						pt_snow,
						k,
						k,
						tex_particle,
						20,
						0,
						a,
						0,
						0,
						-1,
						org[1],
						org[2],
						org[3],
						dir[1],
						dir[2],
						dir[3],
						0,
						0,
						0,
						0,
						true,
						lifetime,
						1,
						PBLEND_ADD,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				else
					CL_NewParticle(
						org,
						pt_snow,
						k,
						k,
						tex_particle,
						1,
						0,
						a,
						0,
						0,
						-1,
						org[1],
						org[2],
						org[3],
						dir[1],
						dir[2],
						dir[3],
						0,
						0,
						0,
						0,
						true,
						lifetime,
						1,
						PBLEND_ADD,
						PARTICLE_BILLBOARD,
						-1,
						-1,
						-1,
						1,
						1,
						0,
						0,
						nil
					)
				end
			end
		end
	else
		Con_Printf("CL_ParticleRain: unknown type %i (0 = rain, 1 = snow)\n", type)
	end
end

local PARTICLETEXTURESIZE = 64
local PARTICLEFONTSIZE = PARTICLETEXTURESIZE * 8

-- int particlefontwidth, particlefontheight, particlefontcellwidth, particlefontcellheight, particlefontrows, particlefontcols
cl_particles.font = { width = 0, height = 0, cellwidth = 0, cellheight = 0, rows = 0, cols = 0 }
local font = cl_particles.font
-- the pixel size of the release's particles/particlefont image (2048 x 2048, measured from the file in
-- work/vfs-high): the renderer backend's skin frames carry no pixels, so C's image_width / image_height after
-- loading it are this unless the skin frame reports its own width / height
cl_particles.RELEASE_PARTICLEFONT_SIZE = 2048

-- port: cl_particles.c CL_Particle_PixelCoordsForTexnum L2054-2060 @xonotic-v0.8.6
local function CL_Particle_PixelCoordsForTexnum(texnum: number): (number, number, number, number)
	local basex = (texnum % font.cols) * font.cellwidth
	local basey = ((texnum // font.cols) % font.rows) * font.cellheight
	return basex, basey, font.cellwidth, font.cellheight
end
cl_particles.CL_Particle_PixelCoordsForTexnum = CL_Particle_PixelCoordsForTexnum

-- R_SkinFrame_LoadExternal / loadtextureimage of the renderer backend (engine/render.luau's backend table)
local function R_SkinFrame_LoadExternal(name: string, textureflags: number, complain: boolean): any
	local be = RENDER().backend
	local f = be and be.R_SkinFrame_LoadExternal
	if f then
		return f(name, textureflags, complain)
	end
	return nil
end

-- port: cl_particles.c R_InitParticleTexture L2162-2444 @xonotic-v0.8.6 (the layout; the generated textures are
-- pixel work: their texture is the string "generated:<name>")
local function R_InitParticleTexture()
	local i
	local s1, t1, s2, t2
	local texturename
	local sf

	-- (#ifndef DUMPPARTICLEFONT)
	cl_particles.decalskinframe = R_SkinFrame_LoadExternal(
		"particles/particlefont.tga",
		bor(TEXF_ALPHA, TEXF_FORCELINEAR, TEXF_RGBMULTIPLYBYALPHA),
		false
	)
	local dsf = cl_particles.decalskinframe
	if dsf then
		particlefonttexture = dsf.base
		-- TODO maybe allow custom grid size?
		local w = dsf.width or cl_particles.RELEASE_PARTICLEFONT_SIZE
		local h = dsf.height or cl_particles.RELEASE_PARTICLEFONT_SIZE
		font.width = w
		font.height = h
		font.cellwidth = w // 8
		font.cellheight = h // 8
		font.cols = 8
		font.rows = 8
	else
		font.width, font.height = PARTICLEFONTSIZE, PARTICLEFONTSIZE
		font.cellwidth, font.cellheight = PARTICLETEXTURESIZE, PARTICLETEXTURESIZE
		font.cols = 8
		font.rows = 8
		-- smoke / rain splash / normal particle / rain / bubble / blood / bullet decals: fractalnoise and the
		-- pixel loops of the generated particle font
		notPorted("R_InitParticleTexture generated particle font pixels (particles/particlefont.tga missing)")
		particlefonttexture = "generated:particlefont"
		cl_particles.decalskinframe = { base = particlefonttexture, generated = true }
	end
	for k = 0, MAX_PARTICLETEXTURES - 1 do
		local basex, basey, w, h = CL_Particle_PixelCoordsForTexnum(k)
		local t = particletexture[k]
		t.texture = particlefonttexture
		t.s1 = R((basex + 1) / R(font.width))
		t.t1 = R((basey + 1) / R(font.height))
		t.s2 = R((basex + w - 1) / R(font.width))
		t.t2 = R((basey + h - 1) / R(font.height))
	end

	-- (#ifndef DUMPPARTICLEFONT) loadtextureimage(particletexturepool, "particles/nexbeam.tga", ...)
	local beam = R_SkinFrame_LoadExternal(
		"particles/nexbeam.tga",
		bor(TEXF_ALPHA, TEXF_FORCELINEAR, TEXF_RGBMULTIPLYBYALPHA),
		false
	)
	particletexture[tex_beam].texture = beam and beam.base
	if not particletexture[tex_beam].texture then
		-- nexbeam: fractalnoise pixels
		notPorted("R_InitParticleTexture generated nexbeam pixels (particles/nexbeam.tga missing)")
		particletexture[tex_beam].texture = "generated:nexbeam"
	end
	particletexture[tex_beam].s1 = 0
	particletexture[tex_beam].t1 = 0
	particletexture[tex_beam].s2 = 1
	particletexture[tex_beam].t2 = 1

	-- now load an texcoord/texture override file
	local buf = fs.FS_LoadFile("particles/particlefont.txt", false)
	if buf then
		local bufptr: number? = 1
		local P = common.COM_ParseToken_Simple
		local ok
		while true do
			ok, bufptr = P(buf, bufptr, true, false, true)
			if not ok then
				break
			end
			if common.com_token ~= "\n" then -- (empty line: continue)
				i = libc.atoi(common.com_token)

				texturename = ""
				s1 = 0
				t1 = 0
				s2 = 1
				t2 = 1

				ok, bufptr = P(buf, bufptr, true, false, true)
				if ok and common.com_token ~= "\n" then
					texturename = strlcpy(common.com_token, MAX_QPATH)
					s1 = R(libc.atof(common.com_token))
					ok, bufptr = P(buf, bufptr, true, false, true)
					if ok and common.com_token ~= "\n" then
						texturename = ""
						t1 = R(libc.atof(common.com_token))
						ok, bufptr = P(buf, bufptr, true, false, true)
						if ok and common.com_token ~= "\n" then
							s2 = R(libc.atof(common.com_token))
							ok, bufptr = P(buf, bufptr, true, false, true)
							if ok and common.com_token ~= "\n" then
								t2 = R(libc.atof(common.com_token))
								texturename = "particles/particlefont.tga"
								ok, bufptr = P(buf, bufptr, true, false, true)
								if ok and common.com_token ~= "\n" then
									texturename = strlcpy(common.com_token, MAX_QPATH)
								end
							end
						end
					else
						s1 = 0
					end
				end
				repeat
					if texturename == "" then
						Con_Printf(
							"particles/particlefont.txt: syntax should be texnum x1 y1 x2 y2 texturename or texnum x1 y1 x2 y2 or texnum texturename\n"
						)
						break
					end
					if i < 0 or i >= MAX_PARTICLETEXTURES then
						Con_Printf(
							"particles/particlefont.txt: texnum %i outside valid range (0 to %i)\n",
							i,
							MAX_PARTICLETEXTURES
						)
						break
					end
					sf = R_SkinFrame_LoadExternal(
						texturename,
						bor(TEXF_ALPHA, TEXF_FORCELINEAR, TEXF_RGBMULTIPLYBYALPHA),
						true
					) -- note: this loads as sRGB if sRGB is active!
					if not sf then
						-- R_SkinFrame_LoadExternal already complained
						break
					end
					local t = particletexture[i]
					t.texture = sf.base
					t.s1 = s1
					t.t1 = t1
					t.s2 = s2
					t.t2 = t2
				until true
			end
		end
	end
end
cl_particles.R_InitParticleTexture = R_InitParticleTexture

-- port: cl_particles.c r_part_start L2446-2455 @xonotic-v0.8.6 (R_AllocTexturePool: the renderer's)
local function r_part_start()
	local palette_rgb = RENDER().palette_rgb
	-- generate particlepalette for convenience from the main one
	for i = 0, 255 do
		local row = palette_rgb and palette_rgb[i]
		particlepalette[i] = if row then row[1] * 65536 + row[2] * 256 + row[3] else 0
	end
	R_InitParticleTexture()
	CL_Particles_LoadEffectInfo(nil)
end
cl_particles.r_part_start = r_part_start

-- R_RegisterModule's start: R_Modules_Start runs it when the renderer starts (VID start); here at the first use of
-- this file's drawing / effects in a host (the cvars of R_Particles_Init exist then)
local started_host: any = nil
local function ensure()
	local h = HOST().cv
	if started_host ~= h then
		started_host = h
		r_part_start()
	end
end
cl_particles.ensure = ensure
function cl_particles.reset_state()
	started_host = nil
end

-- port: cl_particles.c r_part_shutdown L2457-2460 @xonotic-v0.8.6
function cl_particles.r_part_shutdown()
	-- R_FreeTexturePool(&particletexturepool): the renderer's
end

-- port: cl_particles.c r_part_newmap L2462-2467 @xonotic-v0.8.6
function cl_particles.r_part_newmap()
	ensure()
	local dsf = cl_particles.decalskinframe
	if dsf and not dsf.generated then
		local be = RENDER().backend
		if be and be.R_SkinFrame_MarkUsed then
			be.R_SkinFrame_MarkUsed(dsf)
		end
	end
	CL_Particles_LoadEffectInfo(nil)
end

-- port: cl_particles.c R_Particles_Init L2472-2492 @xonotic-v0.8.6 (particle_elements: the backend's quads)
function cl_particles.R_Particles_Init()
	reg("r_drawparticles")
	reg("r_drawparticles_drawdistance")
	reg("r_drawparticles_nearclip_min")
	reg("r_drawparticles_nearclip_max")
	reg("r_drawdecals")
	reg("r_drawdecals_drawdistance")
	-- R_RegisterModule("R_Particles", r_part_start, r_part_shutdown, r_part_newmap, NULL, NULL): start is ensure(),
	-- newmap is reached through engine/render.luau's R_Modules_NewMap
end

-- gl_rmain.c RSurf_FogVertex (fog: not ported)
local function RSurf_FogVertex(_p: { number }): number
	notPorted("RSurf_FogVertex (gl_rmain.c fog) for particles")
	return 1
end

-- the vertex / texcoord / colour arrays of one quad (C's particle_vertex3f / texcoord2f / color4f slots of one
-- surface): v = 12 floats (4 vertices), t = 8, c = 4 (C copies them into the other three vertices)
export type Quad = { v: { number }, t: { number }, c: { number }, texture: any, blendmode: number }
function cl_particles.newQuad(): Quad
	return {
		v = table.create(12, 0),
		t = table.create(8, 0),
		c = table.create(4, 0),
		texture = nil,
		blendmode = 0,
	}
end

-- the callback constants of R_DrawDecal_TransparentCallback (set by R_DrawDecal_Begin)
local decal_alphascale = 0
local decal_sizevalue = 0

-- port: cl_particles.c R_DrawDecal_TransparentCallback L2494-2565 @xonotic-v0.8.6 (split: R_DrawDecal_Begin is the
-- prologue for one batch, cl_particles.DecalQuad(d, out) the body of the loop for one decal; the GL draw (blend
-- GL_ZERO, GL_ONE_MINUS_SRC_COLOR with particletexture[63].texture) is the backend's)
function cl_particles.R_DrawDecal_Begin(numsurfaces: number)
	local r_refdef = RENDER().r_refdef
	local cv = CV()
	decal_alphascale = R(R(1.0 / 65536.0) * cv.cl_particles_alpha.value)
	decal_sizevalue = cv.cl_particles_size.value
	-- RSurf_ActiveModelEntity / GL_* state: the backend's
	local st = r_refdef.stats
	st[r_stat_drawndecals] = (st[r_stat_drawndecals] or 0) + numsurfaces
end
function cl_particles.DecalQuad(d: Decal, out: Quad)
	local r_refdef = RENDER().r_refdef
	local right, up = { 0, 0, 0 }, { 0, 0, 0 }
	-- calculate color
	local c4f = out.c
	local ca = R(d.alpha * decal_alphascale)
	-- ensure alpha multiplier saturates properly
	if ca > R(1.0 / 256.0) then
		ca = R(1.0 / 256.0)
	end
	if r_refdef.fogenabled then
		ca = R(ca * RSurf_FogVertex(d.org))
	end
	c4f[1], c4f[2], c4f[3], c4f[4] = R(d.color[1] * ca), R(d.color[2] * ca), R(d.color[3] * ca), 1

	-- calculate vertex positions
	local size = R(d.size * decal_sizevalue)
	mathlib.VectorVectors(d.normal, right, up)
	for k = 1, 3 do
		right[k] = R(right[k] * size)
		up[k] = R(up[k] * size)
	end
	local v3f, o = out.v, d.org
	for k = 1, 3 do
		v3f[k] = R(R(o[k] - right[k]) - up[k])
		v3f[3 + k] = R(R(o[k] - right[k]) + up[k])
		v3f[6 + k] = R(R(o[k] + right[k]) + up[k])
		v3f[9 + k] = R(R(o[k] + right[k]) - up[k])
	end

	-- calculate texcoords
	local tex = particletexture[d.texnum]
	local t2f = out.t
	t2f[1], t2f[2] = tex.s1, tex.t2
	t2f[3], t2f[4] = tex.s1, tex.t1
	t2f[5], t2f[6] = tex.s2, tex.t1
	t2f[7], t2f[8] = tex.s2, tex.t2
	-- (this assumes they all use one particle font texture!)
	out.texture = particletexture[63].texture
	out.blendmode = PBLEND_INVMOD
end

local drawqueue: { kind: { number }, index: { number }, dist: { number }, cat: { number }, n: number } =
	{ kind = {}, index = {}, dist = {}, cat = {}, n = 0 }
local mqt_viewplanedist = 0
local mqt_viewmaxdist = 0
cl_particles.KIND_PARTICLE, cl_particles.KIND_DECAL, cl_particles.KIND_EXPLOSION = 1, 2, 3

-- port: meshqueue.c R_MeshQueue_BeginScene L27-32 @xonotic-v0.8.6 (the entries of this file only)
local function R_MeshQueue_BeginScene()
	local view = RENDER().r_refdef.view
	drawqueue.n = 0
	mqt_viewplanedist = DotProduct(view.origin, view.forward)
	mqt_viewmaxdist = 0
end
cl_particles.R_MeshQueue_BeginScene = R_MeshQueue_BeginScene

-- port: meshqueue.c R_MeshQueue_AddTransparent L34-61 @xonotic-v0.8.6 (callback = kind, surfacenumber = index)
local function R_MeshQueue_AddTransparent(category: number, center: { number }, kind: number, surfacenumber: number)
	local view = RENDER().r_refdef.view
	local n = drawqueue.n + 1
	drawqueue.n = n
	drawqueue.kind[n] = kind
	drawqueue.index[n] = surfacenumber
	drawqueue.cat[n] = category
	local dist
	local up = cvar.Cvar_FindVar("r_transparent_useplanardistance")
	if up and up.integer ~= 0 then
		dist = R(DotProduct(center, view.forward) - mqt_viewplanedist)
	else
		dist = R(sqrt(VectorDistance2(center, view.origin)))
	end
	drawqueue.dist[n] = dist
	mqt_viewmaxdist = if mqt_viewmaxdist > dist then mqt_viewmaxdist else dist
end
cl_particles.R_MeshQueue_AddTransparent = R_MeshQueue_AddTransparent

-- the ordered draw list handed to the backend: kind[i], index[i] for i = 1 .. n (back to front)
cl_particles.drawlist = { kind = {} :: { number }, index = {} :: { number }, n = 0 }

-- port: meshqueue.c R_MeshQueue_RenderTransparent L63-151 @xonotic-v0.8.6 (the order of this file's entries; the
-- callbacks are the backend's DrawFrame)
local function R_MeshQueue_RenderTransparent()
	local dl = cl_particles.drawlist
	dl.n = 0
	local count = drawqueue.n
	if count == 0 then
		return
	end
	local function ci(name: string, d: number): number
		local v = cvar.Cvar_FindVar(name)
		return if v then v.integer else d
	end
	local sortarraysize = ci("r_transparent_sortarraysize", 4096)
	local sortmindist = ci("r_transparent_sortmindist", 0)
	local sortmaxdist = ci("r_transparent_sortmaxdist", 32768)
	-- (the bad cvar checks of C)
	local function setq(name: string, v: number)
		local c = cvar.Cvar_FindVar(name)
		if c then
			cvar.Cvar_SetValueQuick(c, v)
		end
	end
	if sortarraysize < 1 or sortarraysize > 32768 then
		sortarraysize = bound(1, sortarraysize, 32768)
		setq("r_transparent_sortarraysize", sortarraysize)
	end
	if sortmindist < 1 or sortmindist >= sortmaxdist then
		sortmindist = 0
		setq("r_transparent_sortmindist", 0)
	end
	if sortmaxdist < sortmindist or sortmaxdist > 32768 then
		sortmaxdist = bound(sortmindist, sortmaxdist, 32768)
		setq("r_transparent_sortmaxdist", sortmaxdist)
	end
	-- build index (hash chains in insertion order)
	local heads: { [number]: { number } } = {}
	local distscale = R((sortarraysize - 1) / cmin(mqt_viewmaxdist, sortmaxdist))
	local maxhashindex = sortarraysize - 1
	for i = 1, count do
		local hashindex
		local cat = drawqueue.cat[i]
		if cat == TRANSPARENTSORT_DISTANCE then
			-- this could use a reduced range if we need more categories
			hashindex =
				bound(0, toint(R(bound(0, R(drawqueue.dist[i] - sortmindist), sortmaxdist) * distscale)), maxhashindex)
		elseif cat == TRANSPARENTSORT_SKY then
			hashindex = maxhashindex
		else
			hashindex = 0
		end
		local chain = heads[hashindex]
		if not chain then
			chain = {}
			heads[hashindex] = chain
		end
		table.insert(chain, i)
	end
	-- draw (far hash first)
	local n = 0
	local keys: { number } = {}
	for k in heads do
		table.insert(keys, k)
	end
	table.sort(keys, function(a: number, b: number): boolean
		return a > b
	end)
	for _, k in keys do
		for _, i in heads[k] do
			n += 1
			dl.kind[n] = drawqueue.kind[i]
			dl.index[n] = drawqueue.index[i]
		end
	end
	dl.n = n
	drawqueue.n = 0
end
cl_particles.R_MeshQueue_RenderTransparent = R_MeshQueue_RenderTransparent

-- port: cl_particles.c R_DrawDecals L2567-2643 @xonotic-v0.8.6
function cl_particles.R_DrawDecals()
	local cl = client.cl
	local r_refdef = RENDER().r_refdef
	local cv = CV()
	local drawdecals = cv.r_drawdecals.integer
	local frametime
	local decalfade
	local drawdist2
	local killsequence = uint32(cl.decalsequence - bound(0, uint32(cv.cl_decals_max.integer), cl.decalsequence))

	frametime = R(bound(0, cl.time - cl.decals_updatetime, 1))
	cl.decals_updatetime = bound(cl.time - 1, cl.decals_updatetime + frametime, cl.time + 1)

	-- LordHavoc: early out conditions
	if cl.num_decals == 0 then
		return
	end

	decalfade = R(R(frametime * 256) / cv.cl_decals_fadetime.value)
	drawdist2 = R(cv.r_drawdecals_drawdistance.value * r_refdef.view.quality)
	drawdist2 = R(drawdist2 * drawdist2)
	local view = r_refdef.view
	local decals = cl.decals
	local pvs = r_refdef.viewcache.world_pvsbits

	local i = 0
	while i < cl.num_decals do
		local decal = decals[i]
		local kill = false
		repeat
			if decal == nil or decal.typeindex == 0 then
				break
			end
			local d = decal :: Decal

			if killsequence > d.decalsequence then
				kill = true
				break
			end

			if cl.time > d.time2 + cv.cl_decals_time.value then
				d.alpha = R(d.alpha - decalfade)
				if d.alpha <= 0 then
					kill = true
					break
				end
			end

			if d.owner ~= 0 then
				local er = cl.entities[d.owner].render
				if er.model == d.ownermodel then
					matrixlib.Matrix4x4_Transform(er.matrix, d.relativeorigin, d.org)
					Matrix4x4_Transform3x3(er.matrix, d.relativenormal, d.normal)
				else
					kill = true
					break
				end
			end

			if
				cv.cl_decals_visculling.integer ~= 0
				and d.clusterindex > -1000
				and pvs
				and not (
					d.clusterindex >= 0
					and band(
							buffer.readu8(pvs, rshift(d.clusterindex, 3)),
							bit32.lshift(1, band(d.clusterindex, 7))
						)
						~= 0
				)
			then
				break
			end

			if drawdecals == 0 then
				break
			end

			if
				DotProduct(view.origin, d.normal) > DotProduct(d.org, d.normal)
				and VectorDistance2(d.org, view.origin) < R(drawdist2 * R(d.size * d.size))
			then
				R_MeshQueue_AddTransparent(TRANSPARENTSORT_DISTANCE, d.org, cl_particles.KIND_DECAL, i)
			end
		until true
		if kill then
			local d = decal :: Decal
			d.typeindex = 0
			if cl.free_decal > i then
				cl.free_decal = i
			end
		end
		i += 1
	end

	-- reduce cl.num_decals if possible
	while cl.num_decals > 0 and (decals[cl.num_decals - 1] == nil or decals[cl.num_decals - 1].typeindex == 0) do
		cl.num_decals -= 1
	end

	if cl.num_decals == cl.max_decals and cl.max_decals < MAX_DECALS then
		cl.max_decals = cmin(cl.max_decals * 2, MAX_DECALS)
	end

	r_refdef.stats[r_stat_totaldecals] = cl.num_decals
end

-- the callback constants of R_DrawParticle_TransparentCallback (set by R_DrawParticle_Begin)
local colormultiplier = { 0, 0, 0, 0 }
local spintime = 0
local minparticledist_start_cb, minparticledist_end_cb = 0, 0
local dofade = false
local sizevalue = 1

-- port: gl_rmain.c R_CalcBeam_Vertex3f L7722-7750 @xonotic-v0.8.6
local function R_CalcBeam_Vertex3f(vert: { number }, org1: { number }, org2: { number }, width: number)
	local right1, right2, diff, normal = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local vo = RENDER().r_refdef.view.origin

	normal[1], normal[2], normal[3] = R(org2[1] - org1[1]), R(org2[2] - org1[2]), R(org2[3] - org1[3])

	-- calculate 'right' vector for start
	diff[1], diff[2], diff[3] = R(vo[1] - org1[1]), R(vo[2] - org1[2]), R(vo[3] - org1[3])
	CrossProduct(normal, diff, right1)
	VectorNormalize(right1)

	-- calculate 'right' vector for end
	diff[1], diff[2], diff[3] = R(vo[1] - org2[1]), R(vo[2] - org2[2]), R(vo[3] - org2[3])
	CrossProduct(normal, diff, right2)
	VectorNormalize(right2)

	for k = 1, 3 do
		vert[k] = R(org1[k] + R(width * right1[k]))
		vert[3 + k] = R(org1[k] - R(width * right1[k]))
		vert[6 + k] = R(org2[k] - R(width * right2[k]))
		vert[9 + k] = R(org2[k] + R(width * right2[k]))
	end
end
cl_particles.R_CalcBeam_Vertex3f = R_CalcBeam_Vertex3f

-- port: cl_particles.c R_DrawParticle_TransparentCallback L2645-2919 @xonotic-v0.8.6 (split: R_DrawParticle_Begin
-- is the prologue for one batch, cl_particles.ParticleQuad(p, out) the body of the vertex loop for one particle;
-- the batching by texture / blend mode and the GL draw are the backend's: out.texture / out.blendmode)
function cl_particles.R_DrawParticle_Begin(numsurfaces: number)
	local r_refdef = RENDER().r_refdef
	local cv = CV()
	local view = r_refdef.view
	local cs = R(view.colorscale * (1.0 / 256.0))
	colormultiplier[1], colormultiplier[2], colormultiplier[3] = cs, cs, cs
	colormultiplier[4] = R(cv.cl_particles_alpha.value * (1.0 / 256.0))

	local st = r_refdef.stats
	st[r_stat_particles] = (st[r_stat_particles] or 0) + numsurfaces
	-- R_Mesh_ResetTextureState / GL_DepthMask(false) ... GL_CullFace(GL_NONE): the backend's

	spintime = R(r_refdef.scene.time)

	local d = DotProduct(view.origin, view.forward)
	minparticledist_start_cb = R(d + cv.r_drawparticles_nearclip_min.value)
	minparticledist_end_cb = R(d + cv.r_drawparticles_nearclip_max.value)
	dofade = minparticledist_start_cb < minparticledist_end_cb
	sizevalue = cv.cl_particles_size.value
end

function cl_particles.ParticleQuad(p: Particle, out: Quad)
	local r_refdef = RENDER().r_refdef
	local view = r_refdef.view
	local vecvel, baseright, baseup = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local up2, v, right, up = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local fog, ifog, size, len, lenfactor, alpha
	local palpha, spinrad, spincos, spinsin, spinm1, spinm2, spinm3, spinm4
	local c4f, v3f, t2f = out.c, out.v, out.t

	local blendmode = p.blendmode
	palpha = p.alpha
	if dofade and p.orientation ~= PARTICLE_VBEAM and p.orientation ~= PARTICLE_HBEAM then
		palpha = R(
			palpha
				* cmin(
					1,
					R(
						R(DotProduct(p.org, view.forward) - minparticledist_start_cb)
							/ R(minparticledist_end_cb - minparticledist_start_cb)
					)
				)
		)
	end
	alpha = R(palpha * colormultiplier[4])
	-- ensure alpha multiplier saturates properly
	if alpha > 1.0 then
		alpha = 1.0
	end

	if blendmode == PBLEND_INVMOD then -- (PBLEND_INVALID is stored as 255 and matches no case)
		-- additive and modulate can just fade out in fog (this is correct)
		if r_refdef.fogenabled then
			alpha = R(alpha * RSurf_FogVertex(p.org))
		end
		-- collapse alpha into color for these blends (so that the particlefont does not need alpha on most textures)
		alpha = R(alpha * R(1.0 / 256.0))
		c4f[1] = R(p.color[1] * alpha)
		c4f[2] = R(p.color[2] * alpha)
		c4f[3] = R(p.color[3] * alpha)
		c4f[4] = 0
	elseif blendmode == PBLEND_ADD then
		-- additive and modulate can just fade out in fog (this is correct)
		if r_refdef.fogenabled then
			alpha = R(alpha * RSurf_FogVertex(p.org))
		end
		-- collapse alpha into color for these blends (so that the particlefont does not need alpha on most textures)
		c4f[1] = R(R(p.color[1] * colormultiplier[1]) * alpha)
		c4f[2] = R(R(p.color[2] * colormultiplier[2]) * alpha)
		c4f[3] = R(R(p.color[3] * colormultiplier[3]) * alpha)
		c4f[4] = 0
	elseif blendmode == PBLEND_ALPHA then
		c4f[1] = R(p.color[1] * colormultiplier[1])
		c4f[2] = R(p.color[2] * colormultiplier[2])
		c4f[3] = R(p.color[3] * colormultiplier[3])
		c4f[4] = alpha
		-- note: lighting is not cheap!
		if particletype[p.typeindex] and particletype[p.typeindex].lighting then
			local a, c = RENDER().R_CompleteLightPoint(
				p.org,
				bor(LP_LIGHTMAP, LP_RTWORLD, LP_DYNLIGHT),
				r_refdef.scene.lightmapintensity,
				r_refdef.scene.ambientintensity
			)
			c4f[1] = R(R(p.color[1] * colormultiplier[1]) * R(a[1] + R(R(0.25) * c[1])))
			c4f[2] = R(R(p.color[2] * colormultiplier[2]) * R(a[2] + R(R(0.25) * c[2])))
			c4f[3] = R(R(p.color[3] * colormultiplier[3]) * R(a[3] + R(R(0.25) * c[3])))
		end
		-- mix in the fog color
		if r_refdef.fogenabled then
			fog = RSurf_FogVertex(p.org)
			ifog = R(1 - fog)
			local fc = r_refdef.fogcolor
			c4f[1] = R(R(c4f[1] * fog) + R(fc[1] * ifog))
			c4f[2] = R(R(c4f[2] * fog) + R(fc[2] * ifog))
			c4f[3] = R(R(c4f[3] * fog) + R(fc[3] * ifog))
		end
		-- for premultiplied alpha we have to apply the alpha to the color (after fog of course)
		c4f[1] = R(c4f[1] * alpha)
		c4f[2] = R(c4f[2] * alpha)
		c4f[3] = R(c4f[3] * alpha)
	end
	-- (copy the color into the other three vertices: the backend uses c for all four)

	size = R(p.size * sizevalue)
	local tex = particletexture[p.texnum]
	local orientation = p.orientation
	local org = p.org
	if orientation == PARTICLE_BILLBOARD or orientation == PARTICLE_ORIENTED_DOUBLESIDED then
		local bright, bup
		if orientation == PARTICLE_BILLBOARD then
			bright, bup = view.left, view.up
		else
			vecvel[1], vecvel[2], vecvel[3] = p.vel[1], p.vel[2], p.vel[3]
			mathlib.VectorVectors(vecvel, baseright, baseup)
			bright, bup = baseright, baseup
		end
		-- (BILLBOARD uses -stretch along view.left, ORIENTED +stretch along baseright)
		local sgn = if orientation == PARTICLE_BILLBOARD then -1 else 1
		if p.angle + p.spin ~= 0 then
			spinrad = R(R(p.angle + R(p.spin * R(spintime - p.delayedspawn))) * R(M_PI / 180.0))
			spinsin = R(libm.sin(spinrad) * size)
			spincos = R(libm.cos(spinrad) * size)
			spinm1 = R(R(sgn * p.stretch) * spincos)
			spinm2 = -spinsin
			spinm3 = spinsin
			spinm4 = R(R(sgn * p.stretch) * spincos)
			VectorMAM(spinm1, bright, spinm2, bup, right)
			VectorMAM(spinm3, bright, spinm4, bup, up)
		else
			local sc = if orientation == PARTICLE_BILLBOARD then R(-size * p.stretch) else R(size * p.stretch)
			right[1], right[2], right[3] = R(bright[1] * sc), R(bright[2] * sc), R(bright[3] * sc)
			up[1], up[2], up[3] = R(bup[1] * size), R(bup[2] * size), R(bup[3] * size)
		end

		for k = 1, 3 do
			v3f[k] = R(R(org[k] - right[k]) - up[k])
			v3f[3 + k] = R(R(org[k] - right[k]) + up[k])
			v3f[6 + k] = R(R(org[k] + right[k]) + up[k])
			v3f[9 + k] = R(R(org[k] + right[k]) - up[k])
		end
		t2f[1], t2f[2] = tex.s1, tex.t2
		t2f[3], t2f[4] = tex.s1, tex.t1
		t2f[5], t2f[6] = tex.s2, tex.t1
		t2f[7], t2f[8] = tex.s2, tex.t2
	elseif orientation == PARTICLE_SPARK then
		len = R(VectorLength(p.vel))
		VectorNormalize2(p.vel, up)
		lenfactor = R(p.stretch * 0.04 * len)
		if lenfactor < size * 0.5 then
			lenfactor = R(size * 0.5)
		end
		VectorMA(org, -lenfactor, up, v)
		VectorMA(org, lenfactor, up, up2)
		R_CalcBeam_Vertex3f(v3f, v, up2, size)
		t2f[1], t2f[2] = tex.s1, tex.t2
		t2f[3], t2f[4] = tex.s1, tex.t1
		t2f[5], t2f[6] = tex.s2, tex.t1
		t2f[7], t2f[8] = tex.s2, tex.t2
	elseif orientation == PARTICLE_VBEAM or orientation == PARTICLE_HBEAM then
		R_CalcBeam_Vertex3f(v3f, org, p.vel, size)
		up[1], up[2], up[3] = R(p.vel[1] - org[1]), R(p.vel[2] - org[2]), R(p.vel[3] - org[3])
		VectorNormalize(up)
		v[1] = R(R(DotProduct(org, up) * R(1.0 / 64.0)) * p.stretch)
		v[2] = R(R(DotProduct(p.vel, up) * R(1.0 / 64.0)) * p.stretch)
		if orientation == PARTICLE_VBEAM then
			t2f[1], t2f[2] = tex.s2, v[1]
			t2f[3], t2f[4] = tex.s1, v[1]
			t2f[5], t2f[6] = tex.s1, v[2]
			t2f[7], t2f[8] = tex.s2, v[2]
		else
			t2f[1], t2f[2] = v[1], tex.t1
			t2f[3], t2f[4] = v[1], tex.t2
			t2f[5], t2f[6] = v[2], tex.t2
			t2f[7], t2f[8] = v[2], tex.t1
		end
	end
	out.texture = tex.texture
	out.blendmode = blendmode
end

-- port: cl_particles.c R_DrawParticles L2921-3164 @xonotic-v0.8.6
function cl_particles.R_DrawParticles()
	ensure()
	local cl = client.cl
	local r_refdef = RENDER().r_refdef
	local cv = CV()
	local i, a
	local drawparticles = cv.r_drawparticles.integer
	local minparticledist_start
	local gravity, frametime, f, dist
	local oldorg, decaldir = { 0, 0, 0 }, { 0, 0, 0 }
	local drawdist2
	local update

	frametime = R(bound(0, cl.time - cl.particles_updatetime, 1))
	cl.particles_updatetime = bound(cl.time - 1, cl.particles_updatetime + frametime, cl.time + 1)

	-- LordHavoc: early out conditions
	if cl.num_particles == 0 then
		return
	end

	local view = r_refdef.view
	minparticledist_start = R(DotProduct(view.origin, view.forward) + cv.r_drawparticles_nearclip_min.value)
	gravity = R(frametime * cl.movevars_gravity)
	update = frametime > 0
	drawdist2 = R(cv.r_drawparticles_drawdistance.value * view.quality)
	drawdist2 = R(drawdist2 * drawdist2)
	-- (the cvars the loop reads, once per frame)
	local collisions = cv.cl_particles_collisions.integer ~= 0
	local decalsint = cv.cl_decals.integer ~= 0
	local bloodsmears = cv.cl_decals_newsystem_bloodsmears.integer ~= 0
	local visculling = cv.cl_particles_visculling.integer ~= 0
	local blooddecalalpha = R(cv.cl_particles_blood_decal_alpha.value * 768)
	local scalemin, scalemax = cv.cl_particles_blood_decal_scalemin.value, cv.cl_particles_blood_decal_scalemax.value
	local extend = extendmovelength()
	local traceline = lazy("cl_collision").CL_TraceLine
	local particles = cl.particles
	local forward, vorigin = view.forward, view.origin

	-- 0: draw, 1: continue, 2: killparticle
	local function step(p: Particle): number
		if update then
			if p.delayedspawn > cl.time then
				return 1
			end

			p.size = R(p.size + R(p.sizeincrease * frametime))
			p.alpha = R(p.alpha - R(p.alphafade * frametime))

			if p.alpha <= 0 or p.die <= cl.time then
				return 2
			end

			if p.orientation ~= PARTICLE_VBEAM and p.orientation ~= PARTICLE_HBEAM and frametime > 0 then
				local vel = p.vel
				if
					p.liquidfriction ~= 0
					and collisions
					and band(CL_PointSuperContents(p.org), SUPERCONTENTS_LIQUIDSMASK) ~= 0
				then
					if p.typeindex == pt_blood then
						p.size = R(p.size + R(frametime * 8))
					else
						vel[3] = R(vel[3] - R(p.gravity * gravity))
					end
					f = R(1.0 - cmin(R(p.liquidfriction * frametime), 1))
					vel[1], vel[2], vel[3] = R(vel[1] * f), R(vel[2] * f), R(vel[3] * f)
				else
					vel[3] = R(vel[3] - R(p.gravity * gravity))
					if p.airfriction ~= 0 then
						f = R(1.0 - cmin(R(p.airfriction * frametime), 1))
						vel[1], vel[2], vel[3] = R(vel[1] * f), R(vel[2] * f), R(vel[3] * f)
					end
				end

				local org = p.org
				oldorg[1], oldorg[2], oldorg[3] = org[1], org[2], org[3]
				VectorMA(org, frametime, vel, org)
				--				if (p->bounce && cl.time >= p->delayedcollisions)
				if p.bounce ~= 0 and collisions and VectorLength(vel) ~= 0 then
					local trace, hitent = traceline(
						oldorg,
						org,
						MOVE_NORMAL,
						nil,
						bor(
							SUPERCONTENTS_SOLID,
							if p.typeindex == pt_rain or p.typeindex == pt_snow then SUPERCONTENTS_LIQUIDSMASK else 0
						),
						0,
						0,
						extend,
						true,
						false,
						true,
						false,
						false
					)
					-- if the trace started in or hit something of SUPERCONTENTS_NODROP
					-- or if the trace hit something flagged as NOIMPACT
					-- then remove the particle
					if
						band(trace.hitq3surfaceflags, Q3SURFACEFLAG_NOIMPACT) ~= 0
						or band(bor(trace.startsupercontents, trace.hitsupercontents), SUPERCONTENTS_NODROP) ~= 0
						or band(trace.startsupercontents, SUPERCONTENTS_SOLID) ~= 0
					then
						return 2
					end
					org[1], org[2], org[3] = R(trace.endpos[1]), R(trace.endpos[2]), R(trace.endpos[3])
					-- react if the particle hit something
					if trace.fraction < 1 then
						org[1], org[2], org[3] = R(trace.endpos[1]), R(trace.endpos[2]), R(trace.endpos[3])
						local normal = trace.plane.normal

						if p.staintexnum >= 0 then
							-- blood - splash on solid
							if band(trace.hitq3surfaceflags, Q3SURFACEFLAG_NOMARKS) == 0 then
								local sa = toint(R(R(p.stainalpha * p.stainsize) * R(1.0 / 160.0)))
								local sc = p.staincolor
								R_Stain(org, 16, sc[1], sc[2], sc[3], sa, sc[1], sc[2], sc[3], sa)
								if decalsint then
									-- create a decal for the blood splat
									a = bxor(0xFFFFFF, sc[1] * 65536 + sc[2] * 256 + sc[3])
									if bloodsmears then
										decaldir[1], decaldir[2], decaldir[3] = vel[1], vel[2], vel[3]
										VectorNormalize(decaldir)
									else
										decaldir[1], decaldir[2], decaldir[3] = normal[1], normal[2], normal[3]
									end
									CL_SpawnDecalParticleForSurface(
										hitent or 0,
										org,
										decaldir,
										a,
										a,
										p.staintexnum,
										p.stainsize,
										p.stainalpha
									) -- staincolor needs to be inverted for decals!
								end
							end
						end

						if p.typeindex == pt_blood then
							-- blood - splash on solid
							if band(trace.hitq3surfaceflags, Q3SURFACEFLAG_NOMARKS) ~= 0 then
								return 2
							end
							if p.staintexnum == -1 then -- staintex < -1 means no stains at all
								local sa = toint(R(R(p.alpha * p.size) * R(1.0 / 80.0)))
								R_Stain(org, 16, 64, 16, 16, sa, 64, 32, 32, sa)
								if decalsint then
									-- create a decal for the blood splat
									if bloodsmears then
										decaldir[1], decaldir[2], decaldir[3] = vel[1], vel[2], vel[3]
										VectorNormalize(decaldir)
									else
										decaldir[1], decaldir[2], decaldir[3] = normal[1], normal[2], normal[3]
									end
									local c = p.color
									local col = c[1] * 65536 + c[2] * 256 + c[3]
									-- (arguments right to left: the size's lhrandom before the texture's rand())
									local sz = R(p.size * lhrandomf(scalemin, scalemax))
									local tx = tex_blooddecal[band(rand(), 7)]
									CL_SpawnDecalParticleForSurface(
										hitent or 0,
										org,
										decaldir,
										col,
										col,
										tx,
										sz,
										blooddecalalpha
									)
								end
							end
							return 2
						elseif p.bounce < 0 then
							-- bounce -1 means remove on impact
							return 2
						else
							-- anything else - bounce off solid
							dist = R(DotProduct(vel, normal) * -p.bounce)
							VectorMA(vel, dist, normal, vel)
						end
					end
				end

				if DotProduct(vel, vel) < 0.03 then
					if p.orientation == PARTICLE_SPARK then -- sparks are virtually invisible if very slow, so rather let them go off
						return 2
					end
					vel[1], vel[2], vel[3] = 0, 0, 0
				end
			end

			if p.typeindex ~= pt_static then
				local ty = p.typeindex
				if ty == pt_entityparticle then
					-- particle that removes itself after one rendered frame
					if p.time2 ~= 0 then
						return 2
					else
						p.time2 = 1
					end
				elseif ty == pt_blood then
					a = CL_PointSuperContents(p.org)
					if band(a, bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_LAVA, SUPERCONTENTS_NODROP)) ~= 0 then
						return 2
					end
				elseif ty == pt_bubble then
					a = CL_PointSuperContents(p.org)
					if band(a, bor(SUPERCONTENTS_WATER, SUPERCONTENTS_SLIME)) == 0 then
						return 2
					end
				elseif ty == pt_rain then
					a = CL_PointSuperContents(p.org)
					if band(a, bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_LIQUIDSMASK)) ~= 0 then
						return 2
					end
				elseif ty == pt_snow then
					if cl.time > p.time2 then
						-- snow flutter
						p.time2 = R(cl.time + band(rand(), 3) * 0.1)
						p.vel[1] = R(R(p.vel[1] * R(0.9)) + lhrandom(-32, 32))
						p.vel[2] = R(R(p.vel[1] * R(0.9)) + lhrandom(-32, 32))
					end
					a = CL_PointSuperContents(p.org)
					if band(a, bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_LIQUIDSMASK)) ~= 0 then
						return 2
					end
				end
			end
		elseif p.delayedspawn > cl.time then
			return 1
		end
		return 0
	end

	i = 0
	while i < cl.num_particles do
		local p = particles[i]
		if p == nil or p.typeindex == 0 then
			if cl.free_particle > i then
				cl.free_particle = i
			end
		else
			local r = step(p)
			if r == 2 then
				-- killparticle:
				p.typeindex = 0
				if cl.free_particle > i then
					cl.free_particle = i
				end
			elseif r == 0 and drawparticles ~= 0 then
				-- don't render particles too close to the view (they chew fillrate)
				-- also don't render particles behind the view (useless)
				-- further checks to cull to the frustum would be too slow here
				if p.typeindex == pt_beam then
					-- beams have no culling
					R_MeshQueue_AddTransparent(TRANSPARENTSORT_DISTANCE, p.sortorigin, cl_particles.KIND_PARTICLE, i)
				else
					local culled = false
					if visculling then
						if not r_refdef.viewcache.world_novis then
							local wm = r_refdef.scene.worldmodel
							if wm and wm.brush.PointInLeaf then
								local leaf = wm.brush.PointInLeaf(wm, p.org)
								local pvs = r_refdef.viewcache.world_pvsbits
								if leaf and pvs then
									local ci = leaf.clusterindex
									if
										not (
											ci >= 0
											and band(
													buffer.readu8(pvs, rshift(ci, 3)),
													bit32.lshift(1, band(ci, 7))
												)
												~= 0
										)
									then
										culled = true
									end
								end
							end
						end
					end
					-- anything else just has to be in front of the viewer and visible at this distance
					if
						not culled
						and DotProduct(p.org, forward) >= minparticledist_start
						and VectorDistance2(p.org, vorigin) < R(drawdist2 * R(p.size * p.size))
					then
						R_MeshQueue_AddTransparent(
							TRANSPARENTSORT_DISTANCE,
							p.sortorigin,
							cl_particles.KIND_PARTICLE,
							i
						)
					end
				end
			end
		end
		i += 1
	end

	-- reduce cl.num_particles if possible
	while
		cl.num_particles > 0
		and (particles[cl.num_particles - 1] == nil or particles[cl.num_particles - 1].typeindex == 0)
	do
		cl.num_particles -= 1
	end

	if cl.num_particles == cl.max_particles and cl.max_particles < MAX_PARTICLES then
		cl.max_particles = cmin(cl.max_particles * 2, MAX_PARTICLES)
	end
end

--[[
	gl_rmain.c R_RenderScene L7246 + L7364-7386 + L7421-7426, the parts of this file: R_MeshQueue_BeginScene, then
	(when cl.csqc_vidvars.drawworld) R_DrawModelDecals (cl_decals_newsystem: the renderer's decal systems) or
	R_DrawDecals, R_DrawParticles, R_DrawExplosions (engine/r_explosion.luau), then R_MeshQueue_RenderTransparent
	(r_transparent) handing the ordered list to cl_particles.backend.DrawFrame. engine/render.luau's R_RenderView
	calls it right after the backend drew the view (world, R_DrawModels).
]]
function cl_particles.R_RenderScene_Transparent()
	local cl = client.cl
	local cv = CV()
	if not cv.r_drawparticles then
		return -- (R_Particles_Init has not run: no renderer in this host)
	end
	ensure()
	R_MeshQueue_BeginScene()
	if cl.csqc_vidvars.drawworld then
		if cv.cl_decals_newsystem.integer ~= 0 then
			-- R_DrawModelDecals: the decal systems of the renderer (R_DecalSystem_SplatEntities' data)
			local be = cl_particles.backend
			if be and be.R_DrawModelDecals then
				be.R_DrawModelDecals()
			end
		else
			cl_particles.R_DrawDecals()
		end

		cl_particles.R_DrawParticles()

		lazy("r_explosion").R_DrawExplosions()
	end
	local t = cvar.Cvar_FindVar("r_transparent")
	if t == nil or t.integer ~= 0 then
		R_MeshQueue_RenderTransparent()
	else
		cl_particles.drawlist.n = 0
		drawqueue.n = 0
	end
	local dl = cl_particles.drawlist
	-- the callbacks' prologues (their per-batch statistics counted once per frame here)
	local np, nd = 0, 0
	for k = 1, dl.n do
		local kind = dl.kind[k]
		if kind == cl_particles.KIND_PARTICLE then
			np += 1
		elseif kind == cl_particles.KIND_DECAL then
			nd += 1
		end
	end
	cl_particles.R_DrawParticle_Begin(np)
	cl_particles.R_DrawDecal_Begin(nd)
	if cl.num_particles > cl_particles.stats.peak then
		cl_particles.stats.peak = cl.num_particles
	end
	local be = cl_particles.backend
	if be and be.DrawFrame then
		be.DrawFrame(dl)
	end
end

-- the drawing backend (platform/render/particles.luau sets it): DrawFrame(drawlist), and optionally
-- R_DecalSystem_SplatEntities(...), R_DrawModelDecals()
cl_particles.backend = nil :: any

-- the hooks other engine modules declare for this file's functions (cl_parse.hooks is also read by cl_main,
-- csprogs and clvm_cmds)
function cl_particles.install()
	local h = lazy("cl_parse").hooks
	local function wrap(f: any): any
		return function(...: any): ...any
			ensure()
			return f(...)
		end
	end
	h.CL_ParticleEffect = wrap(cl_particles.CL_ParticleEffect)
	h.CL_ParticleTrail = wrap(cl_particles.CL_ParticleTrail)
	h.CL_ParticleBox = wrap(cl_particles.CL_ParticleBox)
	h.CL_ParticleCube = wrap(cl_particles.CL_ParticleCube)
	h.CL_ParticleRain = wrap(cl_particles.CL_ParticleRain)
	h.CL_ParticleExplosion = wrap(cl_particles.CL_ParticleExplosion)
	h.CL_ParticleExplosion2 = wrap(cl_particles.CL_ParticleExplosion2)
	h.CL_ParticleEffectIndexForName = wrap(cl_particles.CL_ParticleEffectIndexForName)
	h.CL_ParticleEffectNameForIndex = wrap(cl_particles.CL_ParticleEffectNameForIndex)
	h.CL_EntityParticles = wrap(cl_particles.CL_EntityParticles)
	h.CL_NewParticle = wrap(CL_NewParticle)
end

cl_particles.install()

return cl_particles
