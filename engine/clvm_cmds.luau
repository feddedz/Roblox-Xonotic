--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces clvm_cmds.c; GPLv2 or later, see engine/prvm_exec.luau)
]]
--[[
	Port of clvm_cmds.c @xonotic-v0.8.6: the client (CSQC) builtins and their table vm_cl_builtins[].

	Exports: clvm_cmds.builtins[n] (builtin number n -> function, exactly the C table: NULL entries stay nil),
	clvm_cmds.names[n] (n -> C function name, from engine/_port/builtin_names.luau), clvm_cmds.numbuiltins
	(vm_cl_numbuiltins = 644: the C table ends with a NULL #643 that builtin_names.luau's list leaves out) and
	clvm_cmds.install(prog, onStub) (prog.builtins / numbuiltins as svvm_cmds.install does). The entries that name
	shared VM_* functions use engine/prvm_cmds.luau (prvm_cmds.BUILTINS and prvm_cmds.CLIENT_BUILTINS); a builtin
	that is not ported is a stub that logs `NOT YET PORTED: builtin #n <C name>` once and returns zero.

	Edicts are numbers (0 = prog->edicts, the world), per-edict engine data in prog.ed_* (as engine/svvm_cmds.luau);
	prog.skeletons[i] (0-based) are the skel_* skeleton objects, prog.vmpolygons the vmpolygons_t of
	R_PolygonBegin .. End.

	State of other C files kept here (plain tables, see "SCENE MANAGER"):
	  r_refdef (render.h r_refdef_t) is clvm_cmds.r_refdef(): engine/csprogs.luau's csprogs.r_refdef when that module
	    is loaded (it fills scene.entities in CSQC_AddRenderEdict), else clvm_cmds.refdef; the members used here are
	    added zeroed where missing: .view (r_refdef_view_t: x, y, width, height (int), frustum_x, frustum_y,
	    ortho_x, ortho_y (float), matrix (matrix4x4_t), useperspective (int), isoverlay, ismain (qboolean), quality
	    (float)), .scene (numentities, numlights, templights[i] / lights[i] (0-based light records of
	    R_AddDynamicLight), lightmapintensity, ambientintensity), .fog_density, .fog_red, .fog_green, .fog_blue,
	    .fog_alpha, .fog_start, .fog_end, .fog_height, .fog_fadedepth, .draw2dstage;
	  csqc_original_r_refdef_view / csqc_main_r_refdef_view (clvm_cmds.c L26-27) are clvm_cmds.csqc_original_view()
	    / clvm_cmds.csqc_main_view(): csprogs.luau's copies (set by its CL_VM_UpdateView) when it is loaded, else
	    clvm_cmds.csqc_original_r_refdef_view / csqc_main_r_refdef_view; clvm_cmds.view_Copy(dst, src) is the
	    struct assignment (the matrix copied into a new table);
	  clvm_cmds.viewmodelmatrix_nobob / viewmodelmatrix_withbob (view.c);
	  client.cl members of client.h this file creates on first use (zeroed, see csqcstate): csqc_vieworigin,
	    csqc_viewangles, csqc_vieworiginfromengine, csqc_viewanglesfromengine (vec3_t), csqc_viewmodelmatrixfromengine,
	    csqc_listenermatrix (matrix4x4_t), csqc_usecsqclistener (qboolean), csqc_model_precache (dp_model_t
	    *[MAX_MODELS], 0-based, nil = NULL), qw_serverinfo (char[], "").

	Functions of other C files:
	  * cl_collision.c (engine/cl_collision.luau, being ported): called by C name through a lazily resolved,
	    nil-checked module reference; a missing function logs `NOT YET PORTED: cl_collision.<name>` once and takes
	    the VM error path (prog.error_cmd). The calls: CL_LinkEdict(ent), CL_GenericHitSuperContentsMask(ent) ->
	    int, CL_TraceLine(start, end, type, passedict, hitsupercontentsmask, skipsupercontentsmask,
	    skipmaterialflagsmask, extend, hitnetworkbrushmodels, hitnetworkplayers, hitnetworkentity,
	    hitcsqcentities, hitsurfaces) -> trace_t, CL_TraceBox(start, mins, maxs, end, type, passedict,
	    hitsupercontentsmask, skipsupercontentsmask, skipmaterialflagsmask, extend, hitnetworkbrushmodels,
	    hitnetworkplayers, hitnetworkentity, hitcsqcentities) -> trace_t, CL_TracePoint(start, type, passedict,
	    hitsupercontentsmask, skipsupercontentsmask, skipmaterialflagsmask, hitnetworkbrushmodels,
	    hitnetworkplayers, hitnetworkentity, hitcsqcentities) -> trace_t, CL_GetModelFromEdict(ed) -> model?,
	    CL_GetModelByIndex(i) -> model?, CL_FindNonSolidLocation(in, out, radius). (int *hitnetworkentity is a
	    table written at [1], nil = NULL, as engine/cl_collision.luau has it: &svent is { 0 }. passedict nil =
	    NULL.) CL_GetModelByIndex falls back to
	    engine/cl_parse.luau's port of the same function; CL_FindNonSolidLocation to cl_parse.hooks, then to
	    `out = in` (logged), as engine/cl_parse.luau does.
	  * csprogs.c (engine/csprogs.luau, being ported): CSQC_Think(ed), CSQC_Predraw(ed), CSQC_AddRenderEdict(ed,
	    edictnum) -> boolean, CL_VM_GetEntitySoundOrigin(entnum, out) -> boolean; missing = logged once + VM error,
	    except CL_VM_GetEntitySoundOrigin (logged; the origin stays zero: it only positions a sound, which is a hook).
	  * Subsystems that are not ported (sound, particles, renderer, view, sbar, input, ODE): clvm_cmds.hooks.<C
	    name>(parsed values); the dispatcher also looks in prvm_cmds.hooks and cl_parse.hooks (the same C names are
	    declared there: CL_ParticleEffect, CL_ParticleTrail, CL_ParticleCube, CL_ParticleRain,
	    CL_ParticleExplosion, CL_ParticleExplosion2, CL_AllocLightFlash, S_StartSound,
	    S_StartSound_StartPosition_Flags, S_StaticSound, palette_rgb ...: see engine/cl_parse.luau's header). A nil
	    hook logs `NOT YET PORTED: <name>` once; the comment at each call gives the value used then. The hooks of
	    this file: S_FindName(name) -> sfx, CL_ParticleBox (CL_ParticleTrail's parameters),
	    CL_ParticleEffectIndexForName(name) -> int, CL_NewParticle(org, ptypeindex, color1, color2, texnum, size,
	    sizeincrease, alpha, alphafade, gravity, bounce, px, py, pz, pvx, pvy, pvz, airfriction, liquidfriction,
	    originjitter, velocityjitter, qualityreduction, lifetime, stretch, blendmode, orientation, staincolor1,
	    staincolor2, staintex, stainalpha, stainsize, angle, spin, tint) -> particle?, R_CompleteLightPoint(p,
	    flags, lightmapintensity, ambientintensity) -> (ambient, diffuse, lightdir), CSQC_RelinkAllEntities(drawmask)
	    (cl_main.c), CL_UpdateViewEntities(), CL_UpdateEntityShading(), CL_UpdateRenderEntity(render),
	    R_RenderView() (reads clvm_cmds.r_refdef()), DrawQ_RecalcView(), Matrix4x4_QuakeToDuke3D(in, out, shear),
	    R_RTLight_Update(rtlight, isstatic, matrix, color, style, cubemapname, shadow, corona, coronasizescale,
	    ambientscale, diffusescale, specularscale, flags), R_SkinFrame_FindNextByName(last, name) -> skinframe?,
	    R_SkinFrame_LoadExternal(name, textureflags, complain) -> skinframe?, R_SkinFrame_MarkUsed(skinframe),
	    DrawQ_Mesh(mesh, flags, hasalpha), R_MeshQueue_AddTransparent(dependencytype, center, callback, polys,
	    surfacenumber, rtlight), Draw_CachePic_Flags (see engine/prvm_cmds.luau), JPEG_LoadImage_BGRA(data, size)
	    -> (pixels, width, height), Draw_NewPic(name, width, height, alpha, pixels), Sbar_SortFrags(),
	    Sbar_GetSortedPlayerIndex(index) -> int, CL_ClientMovement_PlayerMove_Frame(s), CL_RotateMoves(m),
	    R_GetCubemap(name), V_CalcRefdefUsing(entrendermatrix, clviewangles, teleported, clonground, clcmdjump,
	    clstatsviewheight, cldead, clintermission, clvelocity).
	The callprofile fixing hack of the scene builtins (Sys_DirtyTime / prog->functions[].totaltime) and
	builtinsprofile are profiling only and not ported.
]]
local client = require("./client")
local cmd = require("./cmd")
local collision = require("./collision")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local libc = require("./_port/libc")
local libm = require("./_port/libm")
local mathlib = require("./mathlib")
local matrixlib = require("./matrixlib")
local names = require("./_port/builtin_names")
local prvm_cmds = require("./prvm_cmds")
local prvm_edict = require("./prvm_edict")

local clvm_cmds = {}
-- the VM_CL_* builtins by C name (a table: the module would exceed Luau's 200 local registers)
local CL: { [string]: any } = {}

local R = f32.round
local toint = libc.toint
local band, bor, bnot = bit32.band, bit32.bor, bit32.bnot
local FieldOfs = prvm_edict.FieldOfs
local GlobalOfs = prvm_cmds.GlobalOfs
local VM_Warning = prvm_cmds.VM_Warning
local Con_Printf, Con_DPrintf = console.Con_Printf, console.Con_DPrintf

local OFS_RETURN, OFS_PARM0, OFS_PARM1, OFS_PARM2, OFS_PARM3, OFS_PARM4, OFS_PARM5, OFS_PARM6, OFS_PARM7 =
	1, 4, 7, 10, 13, 16, 19, 22, 25
local MAX_EDICTS = 32768 -- quakedef.h L139
local MAX_MODELS = 8192 -- quakedef.h
local MAX_CL_STATS = 256 -- quakedef.h L221
local MAX_INPUTLINE = 16384 -- quakedef.h L128 (cl_readstring)
local MAX_STYLESTRING = 64 -- quakedef.h L143
local MAX_LIGHTSTYLES = 256 -- quakedef.h L142
local MAX_DLIGHTS = 256 -- quakedef.h L166
local VM_STRINGTEMP_LENGTH = MAX_INPUTLINE -- prvm_cmds.h
local MOVE_NORMAL, MOVE_NOMONSTERS, MOVE_WORLDONLY = 0, 1, 3 -- world.h L27-30
local SOLID_NOT = 0 -- server.h
local FL_FLY, FL_SWIM, FL_ONGROUND, FL_PARTIALGROUND = 1, 2, 512, 1024 -- server.h L367-377
local SUPERCONTENTS_SOLID, SUPERCONTENTS_WATER, SUPERCONTENTS_SLIME, SUPERCONTENTS_LAVA = 0x01, 0x02, 0x04, 0x08
local SUPERCONTENTS_BODY = 0x20
local SUPERCONTENTS_LIQUIDSMASK = bor(SUPERCONTENTS_LAVA, SUPERCONTENTS_SLIME, SUPERCONTENTS_WATER) -- bspfile.h L213
local PRVM_EDICT_MARK_WAIT_FOR_SETORIGIN, PRVM_EDICT_MARK_SETORIGIN_CAUGHT = -1, -2 -- progsvm.h L75-76
local CHANNELFLAG_RELIABLE, CHANNELFLAG_FORCELOOP, CHANNELFLAG_PAUSED, CHANNELFLAG_FULLVOLUME = 1, 2, 8, 16 -- sound.h
local PFLAGS_NOSHADOW, PFLAGS_CORONA, PFLAGS_FULLDYNAMIC = 1, 2, 128 -- protocol.h L82-84
local LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE = 1, 2 -- render.h
local LP_LIGHTMAP = 1 -- r_shadow.h L159
local RF_VIEWMODEL, RF_USEAXIS = 1, 16 -- csprogs.h L61-65
local EF_ADDITIVE, EF_FULLBRIGHT, EF_NOSHADOW, EF_NODEPTHTEST, EF_DOUBLESIDED = 32, 512, 4096, 8192, 32768 -- protocol.h
local RENDER_SHADOW, RENDER_LIGHT, RENDER_EQUALIZE = 65536, 131072, 524288 -- protocol.h L339-343
local RENDER_NODEPTHTEST, RENDER_ADDITIVE, RENDER_DOUBLESIDED = 1048576, 2097152, 4194304 -- protocol.h L344-346
local CACHEPICFLAG_NOTPERSISTENT = 1 -- draw.h
local DRAWFLAG_MASK, DRAWFLAG_MIPMAP = 0xFF, 0x100 -- draw.h L98-99
local TEXF_ALPHA, TEXF_MIPMAP = 0x00000002, 0x00000004 -- r_textures.h
local VMPOLYGONS_MAXPOINTS = 64 -- progsvm.h L119
local TRANSPARENTSORT_DISTANCE = 1 -- render.h
local key_game = 0 -- keys.h keydest_t
-- effectnameindex_t (client.h L1701-1740)
local EFFECT_TE_GUNSHOT, EFFECT_TE_GUNSHOTQUAD, EFFECT_TE_SPIKE, EFFECT_TE_SPIKEQUAD = 1, 2, 3, 4
local EFFECT_TE_SUPERSPIKE, EFFECT_TE_SUPERSPIKEQUAD, EFFECT_TE_WIZSPIKE, EFFECT_TE_KNIGHTSPIKE = 5, 6, 7, 8
local EFFECT_TE_EXPLOSION, EFFECT_TE_EXPLOSIONQUAD, EFFECT_TE_TAREXPLOSION, EFFECT_TE_TELEPORT = 9, 10, 11, 12
local EFFECT_TE_LAVASPLASH, EFFECT_TE_SMALLFLASH, EFFECT_TE_FLAMEJET = 13, 14, 15
local EFFECT_TE_BLOOD, EFFECT_TE_SPARK, EFFECT_TE_PLASMABURN = 17, 18, 19
local EFFECT_SVC_PARTICLE = 35
-- VF_* (csprogs.h L11-59)
local VF_MIN, VF_MIN_X, VF_MIN_Y, VF_SIZE, VF_SIZE_X, VF_SIZE_Y, VF_VIEWPORT = 1, 2, 3, 4, 5, 6, 7
local VF_FOV, VF_FOVX, VF_FOVY = 8, 9, 10
local VF_ORIGIN, VF_ORIGIN_X, VF_ORIGIN_Y, VF_ORIGIN_Z = 11, 12, 13, 14
local VF_ANGLES, VF_ANGLES_X, VF_ANGLES_Y, VF_ANGLES_Z = 15, 16, 17, 18
local VF_DRAWWORLD, VF_DRAWENGINESBAR, VF_DRAWCROSSHAIR = 19, 20, 21
local VF_CL_VIEWANGLES, VF_CL_VIEWANGLES_X, VF_CL_VIEWANGLES_Y, VF_CL_VIEWANGLES_Z = 33, 34, 35, 36
local VF_PERSPECTIVE, VF_CLEARSCREEN = 200, 201
local VF_FOG_DENSITY, VF_FOG_COLOR, VF_FOG_COLOR_R, VF_FOG_COLOR_G, VF_FOG_COLOR_B = 202, 203, 204, 205, 206
local VF_FOG_ALPHA, VF_FOG_START, VF_FOG_END, VF_FOG_HEIGHT, VF_FOG_FADEDEPTH = 207, 208, 209, 210, 211
local VF_MAINVIEW, VF_MINFPS_QUALITY = 400, 401
local M_PI = 3.14159265358979323846 -- mathlib.h
local vec3_origin = { 0, 0, 0 }

local notported: { [string]: boolean } = {}
local function NOT_YET_PORTED(what: string)
	if not notported[what] then
		notported[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

--[[
	Modules resolved on first use and kept (require() per call is slow under Lune). clvm_cmds.lazymods[name] = the
	module, or false when it could not be loaded (cl_collision / csprogs are being ported: they may not exist yet).
	Tests may preset an entry (port support, no effect on results).
]]
clvm_cmds.lazymods = {} :: { [string]: any }
local function lazy(name: string): any
	local m = clvm_cmds.lazymods[name]
	if m == nil then
		m = (require :: any)("./" .. name)
		clvm_cmds.lazymods[name] = m
	end
	return m
end
local function optmod(name: string): any
	local m = clvm_cmds.lazymods[name]
	if m == nil then
		local ok, mod = pcall(require :: any, "./" .. name)
		m = if ok and type(mod) == "table" then mod else false
		clvm_cmds.lazymods[name] = m
	end
	return if m then m else nil
end

-- the subsystems that are not ported (see the header): (true, results...) when a hook is set, else false
clvm_cmds.hooks = {} :: { [string]: any }
local function hook(name: string, ...: any): (boolean, ...any)
	local f = clvm_cmds.hooks[name] or prvm_cmds.hooks[name] or lazy("cl_parse").hooks[name]
	if f then
		return true, f(...)
	end
	NOT_YET_PORTED(name)
	return false
end

-- cvars of other C files: the registered cvar_t, else `default` (the value C reads from a cvar_t that was never
-- registered: 0 for the renderer / view / sound ones, the registered default for the server ones every host has)
local function cvarint(name: string, default: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.integer else default
end
local function cvarval(name: string, default: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.value else default
end

-- VM_SAFEPARMCOUNT / VM_SAFEPARMCOUNTRANGE (prvm_cmds.h L206-207)
local function SAFEPARMCOUNT(prog: any, p: number, f: string)
	if prog.argc ~= p then
		prog.error_cmd(string.format("%s wrong parameter count %i (%d expected ) !", f, prog.argc, p))
	end
end
local function SAFEPARMCOUNTRANGE(prog: any, p1: number, p2: number, f: string)
	if prog.argc < p1 or prog.argc > p2 then
		prog.error_cmd(string.format("%s wrong parameter count %i (%d to %d expected ) !", f, prog.argc, p1, p2))
	end
end

-- globals and fields
local function G_FLOAT(prog: any, ofs: number): number
	return buffer.readf32(prog.globals, ofs * 4)
end
local function G_INT(prog: any, ofs: number): number -- PRVM_G_INT / PRVM_G_EDICTNUM
	return buffer.readi32(prog.globals, ofs * 4)
end
local function G_VECTOR(prog: any, ofs: number): { number } -- a copy of PRVM_G_VECTOR
	local g = prog.globals
	return { buffer.readf32(g, ofs * 4), buffer.readf32(g, ofs * 4 + 4), buffer.readf32(g, ofs * 4 + 8) }
end
local function G_STRING(prog: any, ofs: number): string
	return libc.cstr(prvm_edict.PRVM_GetString(prog, buffer.readi32(prog.globals, ofs * 4)))
end
local function SET_G_FLOAT(prog: any, ofs: number, v: number)
	buffer.writef32(prog.globals, ofs * 4, v)
end
local function SET_G_INT(prog: any, ofs: number, v: number)
	buffer.writei32(prog.globals, ofs * 4, v)
end
local function SET_G_VECTOR(prog: any, ofs: number, v: { number })
	local g = prog.globals
	buffer.writef32(g, ofs * 4, v[1])
	buffer.writef32(g, ofs * 4 + 4, v[2])
	buffer.writef32(g, ofs * 4 + 8, v[3])
end
-- PRVM_clientglobal* by name (a global the progs lack reads 0 and is not written)
local function GF(prog: any, g: string): number
	local o = GlobalOfs(prog, g)
	return if o >= 0 then buffer.readf32(prog.globals, o * 4) else 0
end
local function GI(prog: any, g: string): number
	local o = GlobalOfs(prog, g)
	return if o >= 0 then buffer.readi32(prog.globals, o * 4) else 0
end
local function GV(prog: any, g: string): { number }
	local o = GlobalOfs(prog, g)
	return if o >= 0 then G_VECTOR(prog, o) else { 0, 0, 0 }
end
local function SET_GF(prog: any, g: string, v: number)
	local o = GlobalOfs(prog, g)
	if o >= 0 then
		buffer.writef32(prog.globals, o * 4, v)
	end
end
local function SET_GI(prog: any, g: string, v: number)
	local o = GlobalOfs(prog, g)
	if o >= 0 then
		buffer.writei32(prog.globals, o * 4, v)
	end
end
local function SET_GV(prog: any, g: string, v: { number })
	local o = GlobalOfs(prog, g)
	if o >= 0 then
		SET_G_VECTOR(prog, o, v)
	end
end
local function RETURN_EDICT(prog: any, e: number) -- VM_RETURN_EDICT
	buffer.writei32(prog.globals, OFS_RETURN * 4, e)
end
-- PRVM_clientedict* (see engine/svvm_cmds.luau)
local function EOFS(prog: any, ed: number, f: string): number
	return (ed * prog.entityfields + FieldOfs(prog, f)) * 4
end
local function EF(prog: any, ed: number, f: string): number
	return buffer.readf32(prog.edictsfields, EOFS(prog, ed, f))
end
local function EI(prog: any, ed: number, f: string): number
	return buffer.readi32(prog.edictsfields, EOFS(prog, ed, f))
end
local function SET_EF(prog: any, ed: number, f: string, v: number)
	buffer.writef32(prog.edictsfields, EOFS(prog, ed, f), v)
end
local function SET_EI(prog: any, ed: number, f: string, v: number)
	buffer.writei32(prog.edictsfields, EOFS(prog, ed, f), v)
end
local function EV(prog: any, ed: number, f: string): { number }
	local b, o = prog.edictsfields, EOFS(prog, ed, f)
	return { buffer.readf32(b, o), buffer.readf32(b, o + 4), buffer.readf32(b, o + 8) }
end
local function SET_EV(prog: any, ed: number, f: string, v: { number }) -- stores float (double values rounded)
	local b, o = prog.edictsfields, EOFS(prog, ed, f)
	buffer.writef32(b, o, v[1])
	buffer.writef32(b, o + 4, v[2])
	buffer.writef32(b, o + 8, v[3])
end
-- (int)x | bit / & ~bit, stored back as float: the int result is signed
local function toint32(x: number): number
	x = x % 4294967296
	return if x >= 0x80000000 then x - 0x100000000 else x
end
local function isnan(x: number): boolean
	return x ~= x
end
-- printf "%f" of a float argument (promoted to double), as glibc prints it, non-finite values included
local function pf(x: number): string
	return libc.format1("", 0, -1, "f", x)
end
local function copy3(v: { number }): { number }
	return { v[1], v[2], v[3] }
end

-- the engine string reference of a model's name (PRVM_SetEngineString(prog, mod->name): one per model, the identity
-- of the char array)
local modelnamerefs: { [any]: { str: string } } = setmetatable({}, { __mode = "k" }) :: any
local function modelnameref(mod: any): { str: string }
	local r = modelnamerefs[mod]
	if not r then
		r = { str = mod.name }
		modelnamerefs[mod] = r
	else
		r.str = mod.name
	end
	return r
end

-- the client.h members this file adds to client.cl (created zeroed on first use; CL_ClearState clears cl)
local function csqcstate(): any
	local cl = client.cl
	if cl.csqc_vieworigin == nil then
		cl.csqc_vieworigin = { 0, 0, 0 }
		cl.csqc_viewangles = { 0, 0, 0 }
		cl.csqc_vieworiginfromengine = { 0, 0, 0 }
		cl.csqc_viewanglesfromengine = { 0, 0, 0 }
	end
	if cl.csqc_listenermatrix == nil then
		cl.csqc_viewmodelmatrixfromengine = matrixlib.new()
		cl.csqc_listenermatrix = matrixlib.new()
		cl.csqc_usecsqclistener = false
	end
	if cl.csqc_model_precache == nil then
		cl.csqc_model_precache = {}
	end
	if cl.qw_serverinfo == nil then
		cl.qw_serverinfo = ""
	end
	return cl
end
clvm_cmds.csqcstate = csqcstate
-- VectorCopy(src, dst) into the existing vec3 table
local function setv3(dst: { number }, src: { number })
	dst[1], dst[2], dst[3] = src[1], src[2], src[3]
end

-- r_refdef and the saved views (see "SCENE MANAGER"; defined there)
local REFDEF: () -> any

--[[
	cl_collision.c (see the header)
]]
local function clcoll(prog: any, name: string): any
	local m = optmod("cl_collision")
	local f = if m then m[name] else nil
	if not f then
		NOT_YET_PORTED("cl_collision." .. name)
		prog.error_cmd("NOT YET PORTED: cl_collision." .. name)
	end
	return f
end
local function CL_LinkEdict(prog: any, ent: number)
	clcoll(prog, "CL_LinkEdict")(ent)
end
local function CL_GenericHitSuperContentsMask(prog: any, ent: number?): number
	return clcoll(prog, "CL_GenericHitSuperContentsMask")(ent)
end
local function CL_TraceLine(
	prog: any,
	start: { number },
	end_: { number },
	typ: number,
	passedict: number?,
	hitmask: number,
	skipmask: number,
	skipmaterialmask: number,
	extend: number,
	hitnetworkbrushmodels: boolean,
	hitnetworkplayers: boolean,
	hitnetworkentity: boolean,
	hitcsqcentities: boolean,
	hitsurfaces: boolean
): (any, number)
	local holder: { number }? = if hitnetworkentity then { 0 } else nil
	local trace = clcoll(prog, "CL_TraceLine")(
		start,
		end_,
		typ,
		passedict,
		hitmask,
		skipmask,
		skipmaterialmask,
		extend,
		hitnetworkbrushmodels,
		hitnetworkplayers,
		holder,
		hitcsqcentities,
		hitsurfaces
	)
	return trace, if holder then holder[1] else 0
end
local function CL_TraceBox(
	prog: any,
	start: { number },
	mins: { number },
	maxs: { number },
	end_: { number },
	typ: number,
	passedict: number?,
	hitmask: number,
	skipmask: number,
	skipmaterialmask: number,
	extend: number,
	hitnetworkbrushmodels: boolean,
	hitnetworkplayers: boolean,
	hitnetworkentity: boolean,
	hitcsqcentities: boolean
): (any, number)
	local holder: { number }? = if hitnetworkentity then { 0 } else nil
	local trace = clcoll(prog, "CL_TraceBox")(
		start,
		mins,
		maxs,
		end_,
		typ,
		passedict,
		hitmask,
		skipmask,
		skipmaterialmask,
		extend,
		hitnetworkbrushmodels,
		hitnetworkplayers,
		holder,
		hitcsqcentities
	)
	return trace, if holder then holder[1] else 0
end
-- #define CL_PointSuperContents(point) (cl_collision.h L17)
local function CL_PointSuperContents(prog: any, point: { number }): number
	local trace = clcoll(prog, "CL_TracePoint")(
		point,
		if cvarint("sv_gameplayfix_swiminbmodels", 1) ~= 0 then MOVE_NOMONSTERS else MOVE_WORLDONLY,
		nil,
		0,
		0,
		0,
		true,
		false,
		nil, -- (hitnetworkentity NULL)
		false
	)
	return trace.startsupercontents
end
-- cl_collision.c CL_GetModelByIndex (or engine/cl_parse.luau's port of it)
local function CL_GetModelByIndex(modelindex: number): any
	local m = optmod("cl_collision")
	local f = if m then m.CL_GetModelByIndex else nil
	if f then
		return f(modelindex)
	end
	return lazy("cl_parse").CL_GetModelByIndex(modelindex)
end
local function CL_GetModelFromEdict(prog: any, ed: number): any
	return clcoll(prog, "CL_GetModelFromEdict")(ed)
end
clvm_cmds.CL_GetModelFromEdict = CL_GetModelFromEdict
local function CL_FindNonSolidLocation(inp: { number }, out: { number }, radius: number)
	local m = optmod("cl_collision")
	local f = if m then m.CL_FindNonSolidLocation else nil
	if f then
		f(inp, out, radius)
		return
	end
	local ok = hook("CL_FindNonSolidLocation", inp, out, radius)
	if not ok then
		out[1], out[2], out[3] = inp[1], inp[2], inp[3] -- (out keeps in, as engine/cl_parse.luau)
	end
end

-- csprogs.c (see the header)
local function csprogsfn(prog: any, name: string): any
	local m = optmod("csprogs")
	local f = if m then m[name] else nil
	if not f then
		NOT_YET_PORTED("csprogs." .. name)
		prog.error_cmd("NOT YET PORTED: csprogs." .. name)
	end
	return f
end

-- sound: S_FindName (snd_main.c, a hook; nil = no sfx, NULL)
local function S_FindName(name: string): any
	local _, sfx = hook("S_FindName", name)
	return sfx
end

-- #1 void(vector ang) makevectors
-- port: clvm_cmds.c VM_CL_makevectors L30-39 @xonotic-v0.8.6
function CL.VM_CL_makevectors(prog: any)
	local angles, forward, right, up
	SAFEPARMCOUNT(prog, 1, "VM_CL_makevectors")
	angles = G_VECTOR(prog, OFS_PARM0)
	forward, right, up = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	mathlib.AngleVectors(angles, forward, right, up)
	SET_GV(prog, "v_forward", forward)
	SET_GV(prog, "v_right", right)
	SET_GV(prog, "v_up", up)
end

-- #2 void(entity e, vector o) setorigin
-- port: clvm_cmds.c VM_CL_setorigin L42-64 @xonotic-v0.8.6
function CL.VM_CL_setorigin(prog: any)
	local e
	SAFEPARMCOUNT(prog, 2, "VM_CL_setorigin")

	e = G_INT(prog, OFS_PARM0)
	if e == 0 then
		VM_Warning(prog, "setorigin: can not modify world entity\n")
		return
	end
	if prog.ed_free[e] then
		VM_Warning(prog, "setorigin: can not modify free entity\n")
		return
	end
	-- VectorCopy (org, PRVM_clientedictvector(e, origin)): the bits as they are
	buffer.copy(prog.edictsfields, EOFS(prog, e, "origin"), prog.globals, OFS_PARM1 * 4, 12)
	local marks = prog.ed_mark
	if marks and marks[e] == PRVM_EDICT_MARK_WAIT_FOR_SETORIGIN then
		marks[e] = PRVM_EDICT_MARK_SETORIGIN_CAUGHT
	end
	CL_LinkEdict(prog, e)
end

-- port: clvm_cmds.c SetMinMaxSizePRVM L66-80 @xonotic-v0.8.6
local function SetMinMaxSizePRVM(prog: any, e: number, min: { number }, max: { number })
	for i = 1, 3 do
		if min[i] > max[i] then
			prog.error_cmd("SetMinMaxSize: backwards mins/maxs")
		end
	end

	-- set derived values
	SET_EV(prog, e, "mins", min)
	SET_EV(prog, e, "maxs", max)
	SET_EV(prog, e, "size", { R(max[1] - min[1]), R(max[2] - min[2]), R(max[3] - min[3]) })

	CL_LinkEdict(prog, e)
end

-- port: clvm_cmds.c SetMinMaxSize L82-88 @xonotic-v0.8.6
local function SetMinMaxSize(prog: any, e: number, min: { number }, max: { number })
	SetMinMaxSizePRVM(prog, e, copy3(min), copy3(max))
end

-- #3 void(entity e, string m) setmodel
-- port: clvm_cmds.c VM_CL_setmodel L91-140 @xonotic-v0.8.6
-- (engine quirk kept: no world / free entity check. The second loop leaves mod = cl.model_precache[MAX_MODELS - 1]
-- when no name matches; it is found here as the lowest matching index, the same result as the C loop.)
function CL.VM_CL_setmodel(prog: any)
	local e
	local m
	local mod
	local cl = csqcstate()

	SAFEPARMCOUNT(prog, 2, "VM_CL_setmodel")

	e = G_INT(prog, OFS_PARM0)
	SET_EF(prog, e, "modelindex", 0)
	SET_EI(prog, e, "model", 0)

	m = G_STRING(prog, OFS_PARM1)
	mod = nil
	local i = 0
	while i < MAX_MODELS and cl.csqc_model_precache[i] do
		if cl.csqc_model_precache[i].name == m then
			mod = cl.csqc_model_precache[i]
			SET_EI(prog, e, "model", prvm_edict.PRVM_SetEngineString(prog, modelnameref(mod)))
			SET_EF(prog, e, "modelindex", -(i + 1))
			break
		end
		i += 1
	end

	if not mod then
		local found: number? = nil
		for k, mm in cl.model_precache do
			if type(k) == "number" and k >= 0 and k < MAX_MODELS and mm and mm.name == m then
				if not found or k < found then
					found = k
				end
			end
		end
		if found then
			mod = cl.model_precache[found]
			SET_EI(prog, e, "model", prvm_edict.PRVM_SetEngineString(prog, modelnameref(mod)))
			SET_EF(prog, e, "modelindex", found)
		else
			mod = cl.model_precache[MAX_MODELS - 1]
		end
	end

	if mod then
		-- TODO: check if this breaks needed consistency and maybe add a cvar for it too?? [1/10/2008 Black]
		-- LordHavoc: erm you broke it by commenting this out - setmodel must do setsize or else the qc can't find out the model size, and ssqc does this by necessity, consistency.
		SetMinMaxSize(prog, e, mod.normalmins, mod.normalmaxs)
	else
		SetMinMaxSize(prog, e, vec3_origin, vec3_origin)
		VM_Warning(prog, "setmodel: model '%s' not precached\n", m)
	end
end

-- #4 void(entity e, vector min, vector max) setsize
-- port: clvm_cmds.c VM_CL_setsize L143-166 @xonotic-v0.8.6 (engine quirk kept: CL_LinkEdict runs twice)
function CL.VM_CL_setsize(prog: any)
	local e
	local mins, maxs
	SAFEPARMCOUNT(prog, 3, "VM_CL_setsize")

	e = G_INT(prog, OFS_PARM0)
	if e == 0 then
		VM_Warning(prog, "setsize: can not modify world entity\n")
		return
	end
	if prog.ed_free[e] then
		VM_Warning(prog, "setsize: can not modify free entity\n")
		return
	end
	mins = G_VECTOR(prog, OFS_PARM1)
	maxs = G_VECTOR(prog, OFS_PARM2)

	SetMinMaxSize(prog, e, mins, maxs)

	CL_LinkEdict(prog, e)
end

-- #8 void(entity e, float chan, string samp, float volume, float atten[, float pitchchange[, float flags]]) sound
-- port: clvm_cmds.c VM_CL_sound L169-233 @xonotic-v0.8.6
function CL.VM_CL_sound(prog: any)
	local sample
	local channel
	local entity
	local fvolume
	local attenuation
	local pitchchange
	local startposition
	local flags
	local org = { 0, 0, 0 }

	SAFEPARMCOUNTRANGE(prog, 5, 7, "VM_CL_sound")

	entity = G_INT(prog, OFS_PARM0)
	channel = toint(G_FLOAT(prog, OFS_PARM1))
	sample = G_STRING(prog, OFS_PARM2)
	fvolume = G_FLOAT(prog, OFS_PARM3)
	attenuation = G_FLOAT(prog, OFS_PARM4)

	if fvolume < 0 or fvolume > 1 then
		VM_Warning(prog, "VM_CL_sound: volume must be in range 0-1\n")
		return
	end

	if attenuation < 0 or attenuation > 4 then
		VM_Warning(prog, "VM_CL_sound: attenuation must be in range 0-4\n")
		return
	end

	if prog.argc < 6 then
		pitchchange = 0
	else
		pitchchange = G_FLOAT(prog, OFS_PARM5)
	end

	if prog.argc < 7 then
		flags = 0
	else
		-- LordHavoc: we only let the qc set certain flags, others are off-limits
		flags = band(
			toint(G_FLOAT(prog, OFS_PARM6)),
			bor(CHANNELFLAG_RELIABLE, CHANNELFLAG_FORCELOOP, CHANNELFLAG_PAUSED, CHANNELFLAG_FULLVOLUME)
		)
	end

	-- sound_starttime exists instead of sound_startposition because in a
	-- networking sense you might not know when something is being received,
	-- so making sounds match up in sync would be impossible if relative
	-- position was sent
	if GF(prog, "sound_starttime") ~= 0 then
		startposition = R(client.cl.time - GF(prog, "sound_starttime"))
	else
		startposition = 0
	end

	channel = channel -- CHAN_USER2ENGINE(channel)

	if not (channel >= -128 and channel <= 127) then -- !IS_CHAN(channel)
		VM_Warning(prog, "VM_CL_sound: channel must be in range 0-127\n")
		return
	end

	-- (csprogs.c CL_VM_GetEntitySoundOrigin: while csprogs.luau lacks it the origin stays zero, see the header)
	local m = optmod("csprogs")
	if m and m.CL_VM_GetEntitySoundOrigin then
		m.CL_VM_GetEntitySoundOrigin(MAX_EDICTS + entity, org)
	else
		NOT_YET_PORTED("csprogs.CL_VM_GetEntitySoundOrigin")
	end
	hook(
		"S_StartSound_StartPosition_Flags",
		MAX_EDICTS + entity,
		channel,
		S_FindName(sample),
		org,
		fvolume,
		attenuation,
		startposition,
		flags,
		if pitchchange > 0.0 then R(pitchchange * R(0.01)) else 1.0
	)
end

-- #483 void(vector origin, string sample, float volume, float attenuation) pointsound
-- port: clvm_cmds.c VM_CL_pointsound L236-264 @xonotic-v0.8.6
function CL.VM_CL_pointsound(prog: any)
	local sample
	local fvolume
	local attenuation
	local org

	SAFEPARMCOUNT(prog, 4, "VM_CL_pointsound")

	org = G_VECTOR(prog, OFS_PARM0)
	sample = G_STRING(prog, OFS_PARM1)
	fvolume = G_FLOAT(prog, OFS_PARM2)
	attenuation = G_FLOAT(prog, OFS_PARM3)

	if fvolume < 0 or fvolume > 1 then
		VM_Warning(prog, "VM_CL_pointsound: volume must be in range 0-1\n")
		return
	end

	if attenuation < 0 or attenuation > 4 then
		VM_Warning(prog, "VM_CL_pointsound: attenuation must be in range 0-4\n")
		return
	end

	-- Send World Entity as Entity to Play Sound (for CSQC, that is MAX_EDICTS)
	hook("S_StartSound", MAX_EDICTS, 0, S_FindName(sample), org, fvolume, attenuation)
end

-- #14 entity() spawn
-- port: clvm_cmds.c VM_CL_spawn L267-272 @xonotic-v0.8.6
function CL.VM_CL_spawn(prog: any)
	local ed
	ed = prvm_edict.PRVM_ED_Alloc(prog)
	RETURN_EDICT(prog, ed)
end

-- port: clvm_cmds.c CL_VM_SetTraceGlobals L274-278 @xonotic-v0.8.6
local function CL_VM_SetTraceGlobals(prog: any, trace: any, svent: number)
	prvm_cmds.VM_SetTraceGlobals(prog, trace)
	SET_GF(prog, "trace_networkentity", svent)
end

-- #define CL_HitNetworkBrushModels(move) / CL_HitNetworkPlayers(move) (clvm_cmds.c L280-281)
local function CL_HitNetworkBrushModels(move: number): boolean
	return not (move == MOVE_WORLDONLY)
end
local function CL_HitNetworkPlayers(move: number): boolean
	return not (move == MOVE_WORLDONLY or move == MOVE_NOMONSTERS)
end

-- #16 void(vector v1, vector v2, float movetype, entity ignore) traceline
-- port: clvm_cmds.c VM_CL_traceline L284-309 @xonotic-v0.8.6
function CL.VM_CL_traceline(prog: any)
	local v1, v2
	local trace
	local move, svent
	local ent

	--	R_TimeReport("pretraceline");

	SAFEPARMCOUNTRANGE(prog, 4, 4, "VM_CL_traceline")

	v1 = G_VECTOR(prog, OFS_PARM0)
	v2 = G_VECTOR(prog, OFS_PARM1)
	move = toint(G_FLOAT(prog, OFS_PARM2))
	ent = G_INT(prog, OFS_PARM3)

	if isnan(v1[1]) or isnan(v1[2]) or isnan(v1[3]) or isnan(v2[1]) or isnan(v2[2]) or isnan(v2[3]) then
		prog.error_cmd(
			string.format(
				"%s: NAN errors detected in traceline('%s %s %s', '%s %s %s', %i, entity %i)\n",
				prog.name,
				pf(v1[1]),
				pf(v1[2]),
				pf(v1[3]),
				pf(v2[1]),
				pf(v2[2]),
				pf(v2[3]),
				move,
				ent
			)
		)
	end

	trace, svent = CL_TraceLine(
		prog,
		v1,
		v2,
		move,
		ent,
		CL_GenericHitSuperContentsMask(prog, ent),
		0,
		0,
		collision.cv.collision_extendtracelinelength.value,
		CL_HitNetworkBrushModels(move),
		CL_HitNetworkPlayers(move),
		true,
		true,
		false
	)

	CL_VM_SetTraceGlobals(prog, trace, svent)
	--	R_TimeReport("traceline");
end

--[[
=================
VM_CL_tracebox

Used for use tracing and shot targeting
Traces are blocked by bbox and exact bsp entityes, and also slide box entities
if the tryents flag is set.

tracebox (vector1, vector mins, vector maxs, vector2, tryents)
=================
]]
-- LordHavoc: added this for my own use, VERY useful, similar to traceline
-- port: clvm_cmds.c VM_CL_tracebox L323-349 @xonotic-v0.8.6
function CL.VM_CL_tracebox(prog: any)
	local v1, v2, m1, m2
	local trace
	local move, svent
	local ent

	--	R_TimeReport("pretracebox");
	SAFEPARMCOUNTRANGE(prog, 6, 8, "VM_CL_tracebox") -- allow more parameters for future expansion

	v1 = G_VECTOR(prog, OFS_PARM0)
	m1 = G_VECTOR(prog, OFS_PARM1)
	m2 = G_VECTOR(prog, OFS_PARM2)
	v2 = G_VECTOR(prog, OFS_PARM3)
	move = toint(G_FLOAT(prog, OFS_PARM4))
	ent = G_INT(prog, OFS_PARM5)

	if isnan(v1[1]) or isnan(v1[2]) or isnan(v1[3]) or isnan(v2[1]) or isnan(v2[2]) or isnan(v2[3]) then
		prog.error_cmd(
			string.format(
				"%s: NAN errors detected in tracebox('%s %s %s', '%s %s %s', '%s %s %s', '%s %s %s', %i, entity %i)\n",
				prog.name,
				pf(v1[1]),
				pf(v1[2]),
				pf(v1[3]),
				pf(m1[1]),
				pf(m1[2]),
				pf(m1[3]),
				pf(m2[1]),
				pf(m2[2]),
				pf(m2[3]),
				pf(v2[1]),
				pf(v2[2]),
				pf(v2[3]),
				move,
				ent
			)
		)
	end

	trace, svent = CL_TraceBox(
		prog,
		v1,
		m1,
		m2,
		v2,
		move,
		ent,
		CL_GenericHitSuperContentsMask(prog, ent),
		0,
		0,
		collision.cv.collision_extendtraceboxlength.value,
		CL_HitNetworkBrushModels(move),
		CL_HitNetworkPlayers(move),
		true,
		true
	)

	CL_VM_SetTraceGlobals(prog, trace, svent)
	--	R_TimeReport("tracebox");
end

-- port: clvm_cmds.c CL_Trace_Toss L351-394 @xonotic-v0.8.6
-- (gravity is a float: gravity *= cl.movevars_gravity * 0.05 is float * double, stored float; the 0.05 of
-- VectorMA / VectorScale is a double)
local function CL_Trace_Toss(prog: any, tossent: number, _ignore: number): (any, number)
	local gravity
	local start, end_, mins, maxs, move
	local original_origin, original_velocity, original_angles, original_avelocity
	local trace

	original_origin = EV(prog, tossent, "origin")
	original_velocity = EV(prog, tossent, "velocity")
	original_angles = EV(prog, tossent, "angles")
	original_avelocity = EV(prog, tossent, "avelocity")

	gravity = EF(prog, tossent, "gravity")
	if gravity == 0 then
		gravity = 1.0
	end
	gravity = R(gravity * (client.cl.movevars_gravity * 0.05))

	for _ = 0, 199 do -- LordHavoc: sanity check; never trace more than 10 seconds
		local velocity = EV(prog, tossent, "velocity")
		velocity[3] = R(velocity[3] - gravity)
		SET_EV(prog, tossent, "velocity", velocity)
		local angles, avelocity = EV(prog, tossent, "angles"), EV(prog, tossent, "avelocity")
		SET_EV(prog, tossent, "angles", {
			R(angles[1] + 0.05 * avelocity[1]),
			R(angles[2] + 0.05 * avelocity[2]),
			R(angles[3] + 0.05 * avelocity[3]),
		})
		move = { R(velocity[1] * 0.05), R(velocity[2] * 0.05), R(velocity[3] * 0.05) }
		local origin = EV(prog, tossent, "origin")
		end_ = { R(origin[1] + move[1]), R(origin[2] + move[2]), R(origin[3] + move[3]) }
		start = origin
		mins = EV(prog, tossent, "mins")
		maxs = EV(prog, tossent, "maxs")
		trace = CL_TraceBox(
			prog,
			start,
			mins,
			maxs,
			end_,
			MOVE_NORMAL,
			tossent,
			CL_GenericHitSuperContentsMask(prog, tossent),
			0,
			0,
			collision.cv.collision_extendmovelength.value,
			true,
			true,
			false,
			true
		)
		SET_EV(prog, tossent, "origin", trace.endpos)

		if trace.fraction < 1 then
			break
		end
	end

	SET_EV(prog, tossent, "origin", original_origin)
	SET_EV(prog, tossent, "velocity", original_velocity)
	SET_EV(prog, tossent, "angles", original_angles)
	SET_EV(prog, tossent, "avelocity", original_avelocity)

	return trace, 0 -- (*svent is not written: NULL is passed to CL_TraceBox)
end

-- port: clvm_cmds.c VM_CL_tracetoss L396-418 @xonotic-v0.8.6
function CL.VM_CL_tracetoss(prog: any)
	local trace
	local ent
	local ignore
	local svent = 0

	SAFEPARMCOUNT(prog, 2, "VM_CL_tracetoss")

	ent = G_INT(prog, OFS_PARM0)
	if ent == 0 then
		VM_Warning(prog, "tracetoss: can not use world entity\n")
		return
	end
	ignore = G_INT(prog, OFS_PARM1)

	trace, svent = CL_Trace_Toss(prog, ent, ignore)

	CL_VM_SetTraceGlobals(prog, trace, svent)
end

-- #20 void(string s) precache_model
-- port: clvm_cmds.c VM_CL_precache_model L422-456 @xonotic-v0.8.6
function CL.VM_CL_precache_model(prog: any)
	local name
	local m
	local cl = csqcstate()

	SAFEPARMCOUNT(prog, 1, "VM_CL_precache_model")

	name = G_STRING(prog, OFS_PARM0)
	local i = 0
	while i < MAX_MODELS and cl.csqc_model_precache[i] do
		if cl.csqc_model_precache[i].name == name then
			SET_G_FLOAT(prog, OFS_RETURN, -(i + 1))
			return
		end
		i += 1
	end
	SET_G_FLOAT(prog, OFS_RETURN, 0)
	m = lazy("model_shared").Mod_ForName(
		name,
		false,
		false,
		if string.sub(name, 1, 1) == "*" then (cl.model_name[1] or "") else nil
	)
	if m and m.loaded then
		for k = 0, MAX_MODELS - 1 do
			if not cl.csqc_model_precache[k] then
				cl.csqc_model_precache[k] = m
				SET_G_FLOAT(prog, OFS_RETURN, -(k + 1))
				return
			end
		end
		VM_Warning(prog, "VM_CL_precache_model: no free models\n")
		return
	end
	VM_Warning(prog, 'VM_CL_precache_model: model "%s" not found\n', name)
end

local touchedicts_findradius: { number } = {} -- static prvm_edict_t *touchedicts[MAX_EDICTS]

-- #22 entity(vector org, float rad) findradius
-- port: clvm_cmds.c VM_CL_findradius L459-523 @xonotic-v0.8.6
function CL.VM_CL_findradius(prog: any)
	local chain
	local radius, radius2
	local org, eorg, mins, maxs
	local numtouchedicts
	local touchedicts = touchedicts_findradius
	local chainfield

	SAFEPARMCOUNTRANGE(prog, 2, 3, "VM_CL_findradius")

	if prog.argc == 3 then
		chainfield = G_INT(prog, OFS_PARM2)
	else
		chainfield = FieldOfs(prog, "chain")
	end
	if chainfield < 0 then
		prog.error_cmd(string.format("VM_findchain: %s doesnt have the specified chain field !", prog.name))
	end

	chain = 0 -- prog->edicts

	org = G_VECTOR(prog, OFS_PARM0)
	radius = G_FLOAT(prog, OFS_PARM1)
	radius2 = R(radius * radius)

	local r1 = R(radius + 1)
	mins = { R(org[1] - r1), R(org[2] - r1), R(org[3] - r1) }
	maxs = { R(org[1] + r1), R(org[2] + r1), R(org[3] + r1) }
	numtouchedicts = lazy("world").World_EntitiesInBox(client.cl.world, mins, maxs, MAX_EDICTS, touchedicts)
	if numtouchedicts > MAX_EDICTS then
		-- this never happens	//[515]: for what then ?
		Con_Printf("CSQC_EntitiesInBox returned %i edicts, max was %i\n", numtouchedicts, MAX_EDICTS)
		numtouchedicts = MAX_EDICTS
	end
	local blowupfallenzombies = cvarint("sv_gameplayfix_blowupfallenzombies", 1)
	local distancetobox = cvarint("sv_gameplayfix_findradiusdistancetobox", 1)
	for i = 0, numtouchedicts - 1 do
		local ent = touchedicts[i + 1]
		-- Quake did not return non-solid entities but darkplaces does
		-- (note: this is the reason you can't blow up fallen zombies)
		if EF(prog, ent, "solid") == SOLID_NOT and blowupfallenzombies == 0 then
			continue
		end
		-- LordHavoc: compare against bounding box rather than center so it
		-- doesn't miss large objects, and use DotProduct instead of Length
		-- for a major speedup
		local origin = EV(prog, ent, "origin")
		eorg = { R(org[1] - origin[1]), R(org[2] - origin[2]), R(org[3] - origin[3]) }
		local emins, emaxs = EV(prog, ent, "mins"), EV(prog, ent, "maxs")
		if distancetobox ~= 0 then
			for k = 1, 3 do
				-- bound(min, num, max) (mathlib.h L51)
				local b = if eorg[k] >= emins[k] then (if eorg[k] < emaxs[k] then eorg[k] else emaxs[k]) else emins[k]
				eorg[k] = R(eorg[k] - b)
			end
		else
			-- VectorMAMAM(1, eorg, -0.5f, mins, -0.5f, maxs, eorg)
			for k = 1, 3 do
				eorg[k] = R(R(eorg[k] + R(-0.5 * emins[k])) + R(-0.5 * emaxs[k]))
			end
		end
		if R(R(R(eorg[1] * eorg[1]) + R(eorg[2] * eorg[2])) + R(eorg[3] * eorg[3])) < radius2 then
			buffer.writei32(prog.edictsfields, (ent * prog.entityfields + chainfield) * 4, chain)
			chain = ent
		end
	end

	RETURN_EDICT(prog, chain)
end

-- #34 float() droptofloor
-- port: clvm_cmds.c VM_CL_droptofloor L526-566 @xonotic-v0.8.6
function CL.VM_CL_droptofloor(prog: any)
	local ent
	local start, end_, mins, maxs
	local trace

	SAFEPARMCOUNTRANGE(prog, 0, 2, "VM_CL_droptofloor") -- allow 2 parameters because the id1 defs.qc had an incorrect prototype

	-- assume failure if it returns early
	SET_G_FLOAT(prog, OFS_RETURN, 0)

	ent = GI(prog, "self")
	if ent == 0 then
		VM_Warning(prog, "droptofloor: can not modify world entity\n")
		return
	end
	if prog.ed_free[ent] then
		VM_Warning(prog, "droptofloor: can not modify free entity\n")
		return
	end

	start = EV(prog, ent, "origin")
	mins = EV(prog, ent, "mins")
	maxs = EV(prog, ent, "maxs")
	end_ = EV(prog, ent, "origin")
	end_[3] = R(end_[3] - 256)

	trace = CL_TraceBox(
		prog,
		start,
		mins,
		maxs,
		end_,
		MOVE_NORMAL,
		ent,
		CL_GenericHitSuperContentsMask(prog, ent),
		0,
		0,
		collision.cv.collision_extendmovelength.value,
		true,
		true,
		false,
		true
	)

	if trace.fraction ~= 1 then
		SET_EV(prog, ent, "origin", trace.endpos)
		SET_EF(prog, ent, "flags", toint32(bor(toint(EF(prog, ent, "flags")), FL_ONGROUND)))
		SET_EI(prog, ent, "groundentity", trace.ent or 0)
		SET_G_FLOAT(prog, OFS_RETURN, 1)
		-- if support is destroyed, keep suspended (gross hack for floating items in various maps)
		--		ent->priv.server->suspendedinairflag = true;
	end
end

-- #35 void(float style, string value) lightstyle
-- port: clvm_cmds.c VM_CL_lightstyle L569-586 @xonotic-v0.8.6
function CL.VM_CL_lightstyle(prog: any)
	local i
	local c
	local cl = client.cl

	SAFEPARMCOUNT(prog, 2, "VM_CL_lightstyle")

	i = toint(G_FLOAT(prog, OFS_PARM0))
	c = G_STRING(prog, OFS_PARM1)
	if i >= cl.max_lightstyle then
		VM_Warning(prog, "VM_CL_lightstyle >= MAX_LIGHTSTYLES\n")
		return
	end
	-- (a negative style indexes before the array in C; here it is a Luau error on the missing lightstyle_t)
	local ls = cl.lightstyle[i]
	ls.map = string.sub(c, 1, MAX_STYLESTRING - 1)
	ls.length = #ls.map
end

local cs_yes, cs_no = 0, 0 -- static int cs_yes, cs_no (VM_CL_checkbottom; statistics only)

-- #40 float(entity e) checkbottom
-- port: clvm_cmds.c VM_CL_checkbottom L589-657 @xonotic-v0.8.6
function CL.VM_CL_checkbottom(prog: any)
	local ent
	local mins, maxs, start, stop
	local trace
	local mid, bottom

	SAFEPARMCOUNT(prog, 1, "VM_CL_checkbottom")
	ent = G_INT(prog, OFS_PARM0)
	SET_G_FLOAT(prog, OFS_RETURN, 0)

	local origin, emins, emaxs = EV(prog, ent, "origin"), EV(prog, ent, "mins"), EV(prog, ent, "maxs")
	mins = { R(origin[1] + emins[1]), R(origin[2] + emins[2]), R(origin[3] + emins[3]) }
	maxs = { R(origin[1] + emaxs[1]), R(origin[2] + emaxs[2]), R(origin[3] + emaxs[3]) }

	-- if all of the points under the corners are solid world, don't bother
	-- with the tougher checks
	-- the corners must be within 16 of the midpoint
	start = { 0, 0, R(mins[3] - 1) }
	local realcheck = false
	for x = 0, 1 do
		for y = 0, 1 do
			start[1] = if x ~= 0 then maxs[1] else mins[1]
			start[2] = if y ~= 0 then maxs[2] else mins[2]
			if band(CL_PointSuperContents(prog, start), bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY)) == 0 then
				realcheck = true -- goto realcheck
				break
			end
		end
		if realcheck then
			break
		end
	end

	if not realcheck then
		cs_yes += 1
		SET_G_FLOAT(prog, OFS_RETURN, 1)
		return -- we got out easy
	end

	-- realcheck:
	cs_no += 1
	--
	-- check it for real...
	--
	start[3] = mins[3]

	-- the midpoint must be within 16 of the bottom
	local stepheight = cvarval("sv_stepheight", 18)
	stop = { 0, 0, 0 }
	start[1] = R(R(mins[1] + maxs[1]) * 0.5)
	stop[1] = start[1]
	start[2] = R(R(mins[2] + maxs[2]) * 0.5)
	stop[2] = start[2]
	stop[3] = R(start[3] - R(2 * stepheight))
	local extend = collision.cv.collision_extendmovelength.value
	trace = CL_TraceLine(
		prog,
		start,
		stop,
		MOVE_NORMAL,
		ent,
		CL_GenericHitSuperContentsMask(prog, ent),
		0,
		0,
		extend,
		true,
		true,
		false,
		true,
		false
	)

	if trace.fraction == 1.0 then
		return
	end

	mid = R(trace.endpos[3])
	bottom = mid

	-- the corners must be within 16 of the midpoint
	for x = 0, 1 do
		for y = 0, 1 do
			start[1] = if x ~= 0 then maxs[1] else mins[1]
			stop[1] = start[1]
			start[2] = if y ~= 0 then maxs[2] else mins[2]
			stop[2] = start[2]

			trace = CL_TraceLine(
				prog,
				start,
				stop,
				MOVE_NORMAL,
				ent,
				CL_GenericHitSuperContentsMask(prog, ent),
				0,
				0,
				extend,
				true,
				true,
				false,
				true,
				false
			)

			if trace.fraction ~= 1.0 and trace.endpos[3] > bottom then
				bottom = R(trace.endpos[3])
			end
			if trace.fraction == 1.0 or mid - trace.endpos[3] > stepheight then
				return
			end
		end
	end

	cs_yes += 1
	SET_G_FLOAT(prog, OFS_RETURN, 1)
end

-- #41 float(vector v) pointcontents
-- port: clvm_cmds.c VM_CL_pointcontents L660-666 @xonotic-v0.8.6
function CL.VM_CL_pointcontents(prog: any)
	local point
	SAFEPARMCOUNT(prog, 1, "VM_CL_pointcontents")
	point = G_VECTOR(prog, OFS_PARM0)
	SET_G_FLOAT(
		prog,
		OFS_RETURN,
		lazy("svvm_cmds").Mod_Q1BSP_NativeContentsFromSuperContents(CL_PointSuperContents(prog, point))
	)
end

-- #48 void(vector o, vector d, float color, float count) particle
-- port: clvm_cmds.c VM_CL_particle L669-681 @xonotic-v0.8.6
function CL.VM_CL_particle(prog: any)
	local org, dir
	local count
	local color
	SAFEPARMCOUNT(prog, 4, "VM_CL_particle")

	org = G_VECTOR(prog, OFS_PARM0)
	dir = G_VECTOR(prog, OFS_PARM1)
	color = band(toint(G_FLOAT(prog, OFS_PARM2)), 255) -- unsigned char
	count = toint(G_FLOAT(prog, OFS_PARM3))
	hook("CL_ParticleEffect", EFFECT_SVC_PARTICLE, count, org, org, dir, dir, nil, color)
end

-- #74 void(vector pos, string samp, float vol, float atten) ambientsound
-- port: clvm_cmds.c VM_CL_ambientsound L684-692 @xonotic-v0.8.6
function CL.VM_CL_ambientsound(prog: any)
	local f
	local s
	SAFEPARMCOUNT(prog, 4, "VM_CL_ambientsound")
	s = S_FindName(G_STRING(prog, OFS_PARM0))
	f = G_VECTOR(prog, OFS_PARM1)
	hook("S_StaticSound", s, f, G_FLOAT(prog, OFS_PARM2), R(G_FLOAT(prog, OFS_PARM3) * 64))
end

-- #92 vector(vector org[, float lpflag]) getlight (DP_QC_GETLIGHT)
-- port: clvm_cmds.c VM_CL_getlight L695-712 @xonotic-v0.8.6
-- (engine quirk kept: flags is read before the parameter count check. R_CompleteLightPoint is the renderer: with no
-- hook there is no lit world model and no light, all three results are zero)
function CL.VM_CL_getlight(prog: any)
	local ambientcolor, diffusecolor, diffusenormal
	local p
	local flags = if prog.argc >= 2 then toint(G_FLOAT(prog, OFS_PARM1)) else LP_LIGHTMAP

	SAFEPARMCOUNTRANGE(prog, 1, 3, "VM_CL_getlight")

	p = G_VECTOR(prog, OFS_PARM0)
	local scene = REFDEF().scene
	local ok, a, d, n = hook("R_CompleteLightPoint", p, flags, scene.lightmapintensity, scene.ambientintensity)
	ambientcolor = if ok then a else { 0, 0, 0 }
	diffusecolor = if ok then d else { 0, 0, 0 }
	diffusenormal = if ok then n else { 0, 0, 0 }
	-- VectorMA(ambientcolor, 0.5, diffusecolor, PRVM_G_VECTOR(OFS_RETURN))
	SET_G_VECTOR(prog, OFS_RETURN, {
		R(ambientcolor[1] + 0.5 * diffusecolor[1]),
		R(ambientcolor[2] + 0.5 * diffusecolor[2]),
		R(ambientcolor[3] + 0.5 * diffusecolor[3]),
	})
	SET_GV(prog, "getlight_ambient", ambientcolor)
	SET_GV(prog, "getlight_diffuse", diffusecolor)
	SET_GV(prog, "getlight_dir", diffusenormal)
end

--============================================================================
--[515]: SCENE MANAGER builtins

-- r_refdef_view_t (render.h), the members the client builtins use
local function view_New(): any
	return {
		x = 0,
		y = 0,
		width = 0,
		height = 0,
		frustum_x = 0,
		frustum_y = 0,
		ortho_x = 0,
		ortho_y = 0,
		matrix = matrixlib.new(),
		useperspective = 0,
		isoverlay = false,
		ismain = false,
		quality = 0,
	}
end
clvm_cmds.view_New = view_New
-- the members of view_New a view table made elsewhere (csprogs.luau's `{}`) lacks, added zeroed
local function ensureview(v: any): any
	for k, d in view_New() do
		if v[k] == nil then
			v[k] = d
		end
	end
	return v
end
-- *dst = *src (r_refdef_view_t struct assignment; the matrix is copied into a new table, so views never share one)
local function view_Copy(dst: any, src: any)
	ensureview(src)
	for k, v in src do
		if k ~= "matrix" then
			dst[k] = v
		end
	end
	local m = matrixlib.new()
	matrixlib.Matrix4x4_Copy(m, src.matrix)
	dst.matrix = m
end
clvm_cmds.view_Copy = view_Copy

-- r_refdef (render.h r_refdef_t: the members used here), zeroed memory
local function refdef_New(): any
	return {
		view = view_New(),
		scene = {
			numentities = 0,
			numlights = 0,
			lights = {}, -- rtlight_t *lights[MAX_DLIGHTS] (0-based)
			templights = {}, -- rtlight_t templights[MAX_DLIGHTS] (0-based)
			lightmapintensity = 0,
			ambientintensity = 0,
		},
		fog_density = 0,
		fog_red = 0,
		fog_green = 0,
		fog_blue = 0,
		fog_alpha = 0,
		fog_start = 0,
		fog_end = 0,
		fog_height = 0,
		fog_fadedepth = 0,
		draw2dstage = 0,
	}
end
clvm_cmds.refdef = refdef_New()
clvm_cmds.csqc_original_r_refdef_view = view_New() -- r_refdef_view_t csqc_original_r_refdef_view (L26)
clvm_cmds.csqc_main_r_refdef_view = view_New() -- r_refdef_view_t csqc_main_r_refdef_view (L27)
clvm_cmds.viewmodelmatrix_nobob = matrixlib.new() -- view.c
clvm_cmds.viewmodelmatrix_withbob = matrixlib.new() -- view.c

-- the static zeroed memory of a fresh process (r_refdef, the two saved views, the particle spawner)
function clvm_cmds.reset()
	clvm_cmds.refdef = refdef_New()
	clvm_cmds.csqc_original_r_refdef_view = view_New()
	clvm_cmds.csqc_main_r_refdef_view = view_New()
	clvm_cmds.viewmodelmatrix_nobob = matrixlib.new()
	clvm_cmds.viewmodelmatrix_withbob = matrixlib.new()
	clvm_cmds.vmpartspawner = { initialized = false, verified = false, themes = {}, max_themes = 0 }
end

--[[
	r_refdef and csqc_original_r_refdef_view / csqc_main_r_refdef_view are shared with engine/csprogs.luau: when that
	module is loaded its csprogs.r_refdef / csprogs.csqc_original_r_refdef_view / csprogs.csqc_main_r_refdef_view are
	the ones used (CSQC_AddRenderEdict and CL_VM_UpdateView work on them), else clvm_cmds.refdef and the two views
	above. The members this file uses are added (zeroed) where missing. Always fetched anew: CL_VM_UpdateView
	replaces r_refdef.view.
]]
function REFDEF(): any
	local m = optmod("csprogs")
	local r = if m and m.r_refdef then m.r_refdef else clvm_cmds.refdef
	if r.fog_density == nil then
		for k, d in refdef_New() do
			if r[k] == nil then
				r[k] = d
			end
		end
	end
	local s = r.scene
	if s.templights == nil then
		s.templights, s.lights = {}, {}
		s.lightmapintensity = s.lightmapintensity or 0
		s.ambientintensity = s.ambientintensity or 0
	end
	if r.view.matrix == nil then
		ensureview(r.view)
	end
	return r
end
clvm_cmds.r_refdef = REFDEF
local function savedview(name: string): any
	local m = optmod("csprogs")
	if m then
		local v = m[name]
		if v == nil then
			v = view_New()
			m[name] = v
		end
		return ensureview(v)
	end
	return clvm_cmds[name]
end
local function ORIGVIEW(): any
	return savedview("csqc_original_r_refdef_view")
end
clvm_cmds.csqc_original_view = ORIGVIEW
local function MAINVIEW(): any
	return savedview("csqc_main_r_refdef_view")
end
clvm_cmds.csqc_main_view = MAINVIEW

-- port: clvm_cmds.c CSQC_R_RecalcView L718-728 @xonotic-v0.8.6
-- (v_yshearing / cl_viewmodel_scale are view.c cvars: 0 while unregistered. Matrix4x4_QuakeToDuke3D is a hook:
-- matrixlib.c's version needs AngleVectorsDuke3DFLU, which is not ported. The view matrix is a new table each
-- time: a saved view may share the old one)
function clvm_cmds.CSQC_R_RecalcView()
	local cl = csqcstate()
	local view = REFDEF().view
	view.matrix = matrixlib.new()
	matrixlib.Matrix4x4_CreateFromQuakeEntity(
		view.matrix,
		cl.csqc_vieworigin[1],
		cl.csqc_vieworigin[2],
		cl.csqc_vieworigin[3],
		cl.csqc_viewangles[1],
		cl.csqc_viewangles[2],
		cl.csqc_viewangles[3],
		1
	)
	local shear = cvarval("v_yshearing", 0)
	if shear > 0 then
		hook("Matrix4x4_QuakeToDuke3D", view.matrix, view.matrix, shear)
	end
	matrixlib.Matrix4x4_Copy(clvm_cmds.viewmodelmatrix_nobob, view.matrix)
	prvm_cmds.Matrix4x4_ConcatScale(clvm_cmds.viewmodelmatrix_nobob, cvarval("cl_viewmodel_scale", 0))
	matrixlib.Matrix4x4_Concat(clvm_cmds.viewmodelmatrix_withbob, view.matrix, cl.csqc_viewmodelmatrixfromengine)
end
local CSQC_R_RecalcView = clvm_cmds.CSQC_R_RecalcView

--#300 void() clearscene (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_R_ClearScene L731-745 @xonotic-v0.8.6
-- (r_drawworld is the renderer's cvar: integer 0 while unregistered)
function CL.VM_CL_R_ClearScene(prog: any)
	local cl = csqcstate()
	local refdef = REFDEF()
	SAFEPARMCOUNT(prog, 0, "VM_CL_R_ClearScene")
	-- clear renderable entity and light lists
	refdef.scene.numentities = 0
	refdef.scene.numlights = 0
	-- restore the view settings to the values that VM_CL_UpdateView received from the client code
	view_Copy(refdef.view, ORIGVIEW())
	setv3(cl.csqc_vieworigin, cl.csqc_vieworiginfromengine)
	setv3(cl.csqc_viewangles, cl.csqc_viewanglesfromengine)
	cl.csqc_vidvars.drawworld = cvarint("r_drawworld", 0) ~= 0
	cl.csqc_vidvars.drawenginesbar = false
	cl.csqc_vidvars.drawcrosshair = false
	CSQC_R_RecalcView()
end

-- cl_main.c functions that feed the renderer (cl_main.luau's port when it has them, else a hook)
local function clmainfn(name: string, ...: any)
	local m = lazy("cl_main")
	local f = m[name]
	if f then
		f(...)
		return
	end
	hook(name, ...)
end

--#301 void(float mask) addentities (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_R_AddEntities L748-780 @xonotic-v0.8.6
function CL.VM_CL_R_AddEntities(prog: any)
	local drawmask
	local cl = client.cl
	SAFEPARMCOUNT(prog, 1, "VM_CL_R_AddEntities")
	drawmask = toint(G_FLOAT(prog, OFS_PARM0))
	clmainfn("CSQC_RelinkAllEntities", drawmask)

	SET_GF(prog, "time", cl.time)
	local CSQC_Think = csprogsfn(prog, "CSQC_Think")
	local CSQC_Predraw = csprogsfn(prog, "CSQC_Predraw")
	local CSQC_AddRenderEdict = csprogsfn(prog, "CSQC_AddRenderEdict")
	local i = 1
	while i < prog.num_edicts do
		-- so we can easily check if CSQC entity #edictnum is currently drawn
		local cre = cl.csqcrenderentities
		if cre and cre[i] then
			cre[i].entitynumber = 0
		end
		local ed = i
		if prog.ed_free[ed] then
			i += 1
			continue
		end
		CSQC_Think(ed)
		if prog.ed_free[ed] then
			i += 1
			continue
		end
		-- note that for RF_USEAXIS entities, Predraw sets v_forward/v_right/v_up globals that are read by CSQC_AddRenderEdict
		CSQC_Predraw(ed)
		if prog.ed_free[ed] then
			i += 1
			continue
		end
		if band(toint(EF(prog, ed, "drawmask")), drawmask) == 0 then
			i += 1
			continue
		end
		CSQC_AddRenderEdict(ed, i)
		i += 1
	end

	-- callprofile fixing hack: do not include this time in what is counted for CSQC_UpdateView (not ported)
end

--#302 void(entity ent) addentity (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_R_AddEntity L783-790 @xonotic-v0.8.6
function CL.VM_CL_R_AddEntity(prog: any)
	SAFEPARMCOUNT(prog, 1, "VM_CL_R_AddEntity")
	csprogsfn(prog, "CSQC_AddRenderEdict")(G_INT(prog, OFS_PARM0), 0)
	-- (callprofile fixing hack not ported)
end

local function DrawQ_RecalcView()
	hook("DrawQ_RecalcView")
end
local function b2f(b: boolean): number
	return if b then 1 else 0
end

--#303 float(float property, ...) setproperty (EXT_CSQC)
--#303 float(float property) getproperty
--#303 vector(float property) getpropertyvec
--#309 float(float property) getproperty
--#309 vector(float property) getpropertyvec
-- VorteX: make this function be able to return previously set property if new value is not given
-- port: clvm_cmds.c VM_CL_R_SetView L798-1091 @xonotic-v0.8.6
function CL.VM_CL_R_SetView(prog: any)
	local c
	local f
	local k
	local cl = csqcstate()
	local refdef = REFDEF()
	local view = refdef.view
	local g = prog.globals

	SAFEPARMCOUNTRANGE(prog, 1, 3, "VM_CL_R_SetView")

	c = toint(G_FLOAT(prog, OFS_PARM0))

	-- return value?
	if prog.argc < 2 then
		if c == VF_MIN then
			SET_G_VECTOR(prog, OFS_RETURN, { view.x, view.y, 0 })
		elseif c == VF_MIN_X then
			SET_G_FLOAT(prog, OFS_RETURN, view.x)
		elseif c == VF_MIN_Y then
			SET_G_FLOAT(prog, OFS_RETURN, view.y)
		elseif c == VF_SIZE then
			SET_G_VECTOR(prog, OFS_RETURN, { view.width, view.height, 0 })
		elseif c == VF_SIZE_X then
			SET_G_FLOAT(prog, OFS_RETURN, view.width)
		elseif c == VF_SIZE_Y then
			SET_G_FLOAT(prog, OFS_RETURN, view.height)
		elseif c == VF_VIEWPORT then
			VM_Warning(prog, "VM_CL_R_GetView : VF_VIEWPORT can't be retrieved, use VF_MIN/VF_SIZE instead\n")
		elseif c == VF_FOV then
			SET_G_VECTOR(prog, OFS_RETURN, { view.ortho_x, view.ortho_y, 0 })
		elseif c == VF_FOVX then
			SET_G_FLOAT(prog, OFS_RETURN, view.ortho_x)
		elseif c == VF_FOVY then
			SET_G_FLOAT(prog, OFS_RETURN, view.ortho_y)
		elseif c == VF_ORIGIN then
			SET_G_VECTOR(prog, OFS_RETURN, cl.csqc_vieworigin)
		elseif c == VF_ORIGIN_X then
			SET_G_FLOAT(prog, OFS_RETURN, cl.csqc_vieworigin[1])
		elseif c == VF_ORIGIN_Y then
			SET_G_FLOAT(prog, OFS_RETURN, cl.csqc_vieworigin[2])
		elseif c == VF_ORIGIN_Z then
			SET_G_FLOAT(prog, OFS_RETURN, cl.csqc_vieworigin[3])
		elseif c == VF_ANGLES then
			SET_G_VECTOR(prog, OFS_RETURN, cl.csqc_viewangles)
		elseif c == VF_ANGLES_X then
			SET_G_FLOAT(prog, OFS_RETURN, cl.csqc_viewangles[1])
		elseif c == VF_ANGLES_Y then
			SET_G_FLOAT(prog, OFS_RETURN, cl.csqc_viewangles[2])
		elseif c == VF_ANGLES_Z then
			SET_G_FLOAT(prog, OFS_RETURN, cl.csqc_viewangles[3])
		elseif c == VF_DRAWWORLD then
			SET_G_FLOAT(prog, OFS_RETURN, b2f(cl.csqc_vidvars.drawworld))
		elseif c == VF_DRAWENGINESBAR then
			SET_G_FLOAT(prog, OFS_RETURN, b2f(cl.csqc_vidvars.drawenginesbar))
		elseif c == VF_DRAWCROSSHAIR then
			SET_G_FLOAT(prog, OFS_RETURN, b2f(cl.csqc_vidvars.drawcrosshair))
		elseif c == VF_CL_VIEWANGLES then
			SET_G_VECTOR(prog, OFS_RETURN, cl.viewangles)
		elseif c == VF_CL_VIEWANGLES_X then
			SET_G_FLOAT(prog, OFS_RETURN, cl.viewangles[1])
		elseif c == VF_CL_VIEWANGLES_Y then
			SET_G_FLOAT(prog, OFS_RETURN, cl.viewangles[2])
		elseif c == VF_CL_VIEWANGLES_Z then
			SET_G_FLOAT(prog, OFS_RETURN, cl.viewangles[3])
		elseif c == VF_PERSPECTIVE then
			SET_G_FLOAT(prog, OFS_RETURN, view.useperspective)
		elseif c == VF_CLEARSCREEN then
			SET_G_FLOAT(prog, OFS_RETURN, b2f(view.isoverlay))
		elseif c == VF_MAINVIEW then
			SET_G_FLOAT(prog, OFS_RETURN, b2f(view.ismain))
		elseif c == VF_FOG_DENSITY then
			SET_G_FLOAT(prog, OFS_RETURN, refdef.fog_density)
		elseif c == VF_FOG_COLOR then
			buffer.writef32(g, OFS_RETURN * 4, refdef.fog_red)
			buffer.writef32(g, OFS_RETURN * 4 + 4, refdef.fog_green)
			buffer.writef32(g, OFS_RETURN * 4 + 8, refdef.fog_blue)
		elseif c == VF_FOG_COLOR_R then
			buffer.writef32(g, OFS_RETURN * 4, refdef.fog_red)
		elseif c == VF_FOG_COLOR_G then
			buffer.writef32(g, OFS_RETURN * 4 + 4, refdef.fog_green)
		elseif c == VF_FOG_COLOR_B then
			buffer.writef32(g, OFS_RETURN * 4 + 8, refdef.fog_blue)
		elseif c == VF_FOG_ALPHA then
			SET_G_FLOAT(prog, OFS_RETURN, refdef.fog_alpha)
		elseif c == VF_FOG_START then
			SET_G_FLOAT(prog, OFS_RETURN, refdef.fog_start)
		elseif c == VF_FOG_END then
			SET_G_FLOAT(prog, OFS_RETURN, refdef.fog_end)
		elseif c == VF_FOG_HEIGHT then
			SET_G_FLOAT(prog, OFS_RETURN, refdef.fog_height)
		elseif c == VF_FOG_FADEDEPTH then
			SET_G_FLOAT(prog, OFS_RETURN, refdef.fog_fadedepth)
		elseif c == VF_MINFPS_QUALITY then
			SET_G_FLOAT(prog, OFS_RETURN, view.quality)
		else
			SET_G_FLOAT(prog, OFS_RETURN, 0)
			VM_Warning(prog, "VM_CL_R_GetView : unknown parm %i\n", c)
			return
		end
		return
	end

	f = G_VECTOR(prog, OFS_PARM1)
	k = G_FLOAT(prog, OFS_PARM1)
	if c == VF_MIN then
		view.x = toint(f[1])
		view.y = toint(f[2])
		DrawQ_RecalcView()
	elseif c == VF_MIN_X then
		view.x = toint(k)
		DrawQ_RecalcView()
	elseif c == VF_MIN_Y then
		view.y = toint(k)
		DrawQ_RecalcView()
	elseif c == VF_SIZE then
		view.width = toint(f[1])
		view.height = toint(f[2])
		DrawQ_RecalcView()
	elseif c == VF_SIZE_X then
		view.width = toint(k)
		DrawQ_RecalcView()
	elseif c == VF_SIZE_Y then
		view.height = toint(k)
		DrawQ_RecalcView()
	elseif c == VF_VIEWPORT then
		view.x = toint(f[1])
		view.y = toint(f[2])
		f = G_VECTOR(prog, OFS_PARM2)
		view.width = toint(f[1])
		view.height = toint(f[2])
		DrawQ_RecalcView()
	elseif c == VF_FOV then
		view.frustum_x = R(libm.tan(f[1] * M_PI / 360.0))
		view.ortho_x = f[1]
		view.frustum_y = R(libm.tan(f[2] * M_PI / 360.0))
		view.ortho_y = f[2]
	elseif c == VF_FOVX then
		view.frustum_x = R(libm.tan(k * M_PI / 360.0))
		view.ortho_x = k
	elseif c == VF_FOVY then
		view.frustum_y = R(libm.tan(k * M_PI / 360.0))
		view.ortho_y = k
	elseif c == VF_ORIGIN then
		setv3(cl.csqc_vieworigin, f)
		CSQC_R_RecalcView()
	elseif c == VF_ORIGIN_X then
		cl.csqc_vieworigin[1] = k
		CSQC_R_RecalcView()
	elseif c == VF_ORIGIN_Y then
		cl.csqc_vieworigin[2] = k
		CSQC_R_RecalcView()
	elseif c == VF_ORIGIN_Z then
		cl.csqc_vieworigin[3] = k
		CSQC_R_RecalcView()
	elseif c == VF_ANGLES then
		setv3(cl.csqc_viewangles, f)
		CSQC_R_RecalcView()
	elseif c == VF_ANGLES_X then
		cl.csqc_viewangles[1] = k
		CSQC_R_RecalcView()
	elseif c == VF_ANGLES_Y then
		cl.csqc_viewangles[2] = k
		CSQC_R_RecalcView()
	elseif c == VF_ANGLES_Z then
		cl.csqc_viewangles[3] = k
		CSQC_R_RecalcView()
	elseif c == VF_DRAWWORLD then
		cl.csqc_vidvars.drawworld = (k ~= 0) and cvarint("r_drawworld", 0) ~= 0
	elseif c == VF_DRAWENGINESBAR then
		cl.csqc_vidvars.drawenginesbar = k ~= 0
	elseif c == VF_DRAWCROSSHAIR then
		cl.csqc_vidvars.drawcrosshair = k ~= 0
	elseif c == VF_CL_VIEWANGLES then
		cl.viewangles[1], cl.viewangles[2], cl.viewangles[3] = f[1], f[2], f[3]
	elseif c == VF_CL_VIEWANGLES_X then
		cl.viewangles[1] = k
	elseif c == VF_CL_VIEWANGLES_Y then
		cl.viewangles[2] = k
	elseif c == VF_CL_VIEWANGLES_Z then
		cl.viewangles[3] = k
	elseif c == VF_PERSPECTIVE then
		view.useperspective = b2f(k ~= 0)
	elseif c == VF_CLEARSCREEN then
		view.isoverlay = k == 0
	elseif c == VF_MAINVIEW then
		-- engine quirk kept: a getter here; the return value is overwritten with 1 below
		SET_G_FLOAT(prog, OFS_RETURN, b2f(view.ismain))
	elseif c == VF_FOG_DENSITY then
		refdef.fog_density = k
	elseif c == VF_FOG_COLOR then
		refdef.fog_red = f[1]
		refdef.fog_green = f[2]
		refdef.fog_blue = f[3]
	elseif c == VF_FOG_COLOR_R then
		refdef.fog_red = k
	elseif c == VF_FOG_COLOR_G then
		refdef.fog_green = k
	elseif c == VF_FOG_COLOR_B then
		refdef.fog_blue = k
	elseif c == VF_FOG_ALPHA then
		refdef.fog_alpha = k
	elseif c == VF_FOG_START then
		refdef.fog_start = k
	elseif c == VF_FOG_END then
		refdef.fog_end = k
	elseif c == VF_FOG_HEIGHT then
		refdef.fog_height = k
	elseif c == VF_FOG_FADEDEPTH then
		refdef.fog_fadedepth = k
	elseif c == VF_MINFPS_QUALITY then
		view.quality = k
	else
		SET_G_FLOAT(prog, OFS_RETURN, 0)
		VM_Warning(prog, "VM_CL_R_SetView : unknown parm %i\n", c)
		return
	end
	SET_G_FLOAT(prog, OFS_RETURN, 1)
end

--#305 void(vector org, float radius, vector lightcolours[, float style, string cubemapname, float pflags]) adddynamiclight (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_R_AddDynamicLight L1094-1145 @xonotic-v0.8.6
-- (R_RTLight_Update fills the rtlight_t: here the light record { matrix, color, style, cubemapname, shadow, corona,
-- coronasizescale, ambientscale, diffusescale, specularscale, flags } is stored in r_refdef.scene.templights[n] and
-- handed to the hook, which adds the renderer's members)
function CL.VM_CL_R_AddDynamicLight(prog: any)
	local org
	local radius = 300
	local col
	local style = -1
	local cubemapname = nil
	local pflags = bor(PFLAGS_CORONA, PFLAGS_FULLDYNAMIC)
	local coronaintensity = 1
	local coronasizescale = R(0.25)
	local castshadow = true
	local ambientscale = 0
	local diffusescale = 1
	local specularscale = 1
	local matrix = matrixlib.new()
	local forward, left, up
	local scene = REFDEF().scene
	SAFEPARMCOUNTRANGE(prog, 3, 8, "VM_CL_R_AddDynamicLight")

	-- if we've run out of dlights, just return
	if scene.numlights >= MAX_DLIGHTS then
		return
	end

	org = G_VECTOR(prog, OFS_PARM0)
	radius = G_FLOAT(prog, OFS_PARM1)
	col = G_VECTOR(prog, OFS_PARM2)
	if prog.argc >= 4 then
		style = toint(G_FLOAT(prog, OFS_PARM3))
		if style >= MAX_LIGHTSTYLES then
			Con_DPrintf("VM_CL_R_AddDynamicLight: out of bounds lightstyle index %i\n", style)
			style = -1
		end
	end
	if prog.argc >= 5 then
		cubemapname = G_STRING(prog, OFS_PARM4)
	end
	if prog.argc >= 6 then
		pflags = toint(G_FLOAT(prog, OFS_PARM5))
	end
	coronaintensity = b2f(band(pflags, PFLAGS_CORONA) ~= 0)
	castshadow = band(pflags, PFLAGS_NOSHADOW) == 0

	local vf, vr, vu = GV(prog, "v_forward"), GV(prog, "v_right"), GV(prog, "v_up")
	forward = { R(vf[1] * radius), R(vf[2] * radius), R(vf[3] * radius) }
	left = { R(vr[1] * -radius), R(vr[2] * -radius), R(vr[3] * -radius) }
	up = { R(vu[1] * radius), R(vu[2] * radius), R(vu[3] * radius) }
	prvm_cmds.Matrix4x4_FromVectors(matrix, forward, left, up, org)

	local n = scene.numlights
	local rtlight = {
		matrix = matrix,
		color = col,
		style = style,
		cubemapname = cubemapname,
		shadow = castshadow,
		corona = coronaintensity,
		coronasizescale = coronasizescale,
		ambientscale = ambientscale,
		diffusescale = diffusescale,
		specularscale = specularscale,
		flags = bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE),
	}
	scene.templights[n] = rtlight
	hook(
		"R_RTLight_Update",
		rtlight,
		false,
		matrix,
		col,
		style,
		cubemapname,
		castshadow,
		coronaintensity,
		coronasizescale,
		ambientscale,
		diffusescale,
		specularscale,
		bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
	)
	scene.lights[n] = scene.templights[n]
	scene.numlights += 1
	-- (callprofile fixing hack not ported)
end

--============================================================================

--#310 vector (vector v) cs_unproject (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_unproject L1150-1166 @xonotic-v0.8.6
-- (f[0] / vid_conwidth.integer is float / int, a float; the rest of the expression is double, stored float)
function CL.VM_CL_unproject(prog: any)
	local f
	local temp
	local result = { 0, 0, 0 }
	local view = REFDEF().view

	SAFEPARMCOUNT(prog, 1, "VM_CL_unproject")
	f = G_VECTOR(prog, OFS_PARM0)
	local cw, ch = cvarint("vid_conwidth", 0), cvarint("vid_conheight", 0)
	temp = {
		f[3],
		R((-1.0 + 2.0 * R(f[1] / cw)) * f[3] * -view.frustum_x),
		R((-1.0 + 2.0 * R(f[2] / ch)) * f[3] * -view.frustum_y),
	}
	if cvarint("v_flipped", 0) ~= 0 then
		temp[2] = -temp[2]
	end
	matrixlib.Matrix4x4_Transform(view.matrix, temp, result)
	SET_G_VECTOR(prog, OFS_RETURN, result)
end

--#311 vector (vector v) cs_project (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_project L1169-1188 @xonotic-v0.8.6
function CL.VM_CL_project(prog: any)
	local f
	local v = { 0, 0, 0 }
	local m = matrixlib.new()
	local view = REFDEF().view

	SAFEPARMCOUNT(prog, 1, "VM_CL_project")
	f = G_VECTOR(prog, OFS_PARM0)
	prvm_cmds.Matrix4x4_Invert_Full(m, view.matrix)
	matrixlib.Matrix4x4_Transform(m, f, v)
	if cvarint("v_flipped", 0) ~= 0 then
		v[2] = -v[2]
	end
	local cw, ch = cvarint("vid_conwidth", 0), cvarint("vid_conheight", 0)
	SET_G_VECTOR(prog, OFS_RETURN, {
		R(cw * (0.5 * (1.0 + R(R(v[2] / v[1]) / -view.frustum_x)))),
		R(ch * (0.5 * (1.0 + R(R(v[3] / v[1]) / -view.frustum_y)))),
		v[1],
	})
	-- explanation:
	-- after transforming, relative position to viewport (0..1) = 0.5 * (1 + v[2]/v[0]/-frustum_{x \or y})
	-- as 2D drawing honors the viewport too, to get the same pixel, we simply multiply this by conwidth/height
end

--#330 float(float stnum) getstatf (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_getstatf L1191-1208 @xonotic-v0.8.6
function CL.VM_CL_getstatf(prog: any)
	local i
	SAFEPARMCOUNT(prog, 1, "VM_CL_getstatf")
	i = toint(G_FLOAT(prog, OFS_PARM0))
	if i < 0 or i >= MAX_CL_STATS then
		VM_Warning(prog, "VM_CL_getstatf: index>=MAX_CL_STATS or index<0\n")
		return
	end
	-- dat.l = cl.stats[i]; PRVM_G_FLOAT(OFS_RETURN) = dat.f: the bits of the int
	SET_G_INT(prog, OFS_RETURN, client.cl.stats[i])
end

--#331 float(float stnum) getstati (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_getstati L1211-1242 @xonotic-v0.8.6
-- (1<<bitcount and the shifts by firstbit are x86 shifts: the count is taken mod 32; the masked value is unsigned,
-- stored into the int i)
function CL.VM_CL_getstati(prog: any)
	local i, index
	local firstbit, bitcount

	SAFEPARMCOUNTRANGE(prog, 1, 3, "VM_CL_getstati")

	index = toint(G_FLOAT(prog, OFS_PARM0))
	if prog.argc > 1 then
		firstbit = toint(G_FLOAT(prog, OFS_PARM1))
		if prog.argc > 2 then
			bitcount = toint(G_FLOAT(prog, OFS_PARM2))
		else
			bitcount = 1
		end
	else
		firstbit = 0
		bitcount = 32
	end

	if index < 0 or index >= MAX_CL_STATS then
		VM_Warning(prog, "VM_CL_getstati: index>=MAX_CL_STATS or index<0\n")
		return
	end
	i = client.cl.stats[index]
	if bitcount ~= 32 then --32 causes the mask to overflow, so there's nothing to subtract from.
		local fb = band(firstbit, 31)
		local mask = bit32.lshift(bit32.lshift(1, band(bitcount, 31)) - 1, fb)
		i = toint32(bit32.rshift(band(i % 4294967296, mask), fb))
	end
	SET_G_FLOAT(prog, OFS_RETURN, i)
end

--#332 string(float firststnum) getstats (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_getstats L1245-1259 @xonotic-v0.8.6
-- (strlcpy(t, (char*)&cl.stats[i], 17): the bytes of the little-endian ints from stats[i] on, at most 16, up to the
-- first NUL)
function CL.VM_CL_getstats(prog: any)
	local i
	local t = {}
	SAFEPARMCOUNT(prog, 1, "VM_CL_getstats")
	i = toint(G_FLOAT(prog, OFS_PARM0))
	if i < 0 or i > MAX_CL_STATS - 4 then
		SET_G_INT(prog, OFS_RETURN, 0) -- OFS_NULL
		VM_Warning(prog, "VM_CL_getstats: index>MAX_CL_STATS-4 or index<0\n")
		return
	end
	local stats = client.cl.stats
	for k = 0, 15 do
		local word = (stats[i + bit32.rshift(k, 2)] or 0) % 4294967296
		local byte = band(bit32.rshift(word, 8 * (k % 4)), 255)
		if byte == 0 then
			break
		end
		table.insert(t, string.char(byte))
	end
	SET_G_INT(prog, OFS_RETURN, prvm_edict.PRVM_SetTempString(prog, table.concat(t)))
end

--#333 void(entity e, float mdlindex) setmodelindex (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_setmodelindex L1262-1296 @xonotic-v0.8.6
function CL.VM_CL_setmodelindex(prog: any)
	local i
	local t
	local model

	SAFEPARMCOUNT(prog, 2, "VM_CL_setmodelindex")

	t = G_INT(prog, OFS_PARM0)

	i = toint(G_FLOAT(prog, OFS_PARM1))

	SET_EI(prog, t, "model", 0)
	SET_EF(prog, t, "modelindex", 0)

	if i == 0 then
		return
	end

	model = CL_GetModelByIndex(i)
	if not model then
		VM_Warning(prog, "VM_CL_setmodelindex: null model\n")
		return
	end
	SET_EI(prog, t, "model", prvm_edict.PRVM_SetEngineString(prog, modelnameref(model)))
	SET_EF(prog, t, "modelindex", i)

	-- TODO: check if this breaks needed consistency and maybe add a cvar for it too?? [1/10/2008 Black]
	if model then
		SetMinMaxSize(prog, t, model.normalmins, model.normalmaxs)
	else
		SetMinMaxSize(prog, t, vec3_origin, vec3_origin)
	end
end

--#334 string(float mdlindex) modelnameforindex (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_modelnameforindex L1299-1308 @xonotic-v0.8.6
function CL.VM_CL_modelnameforindex(prog: any)
	local model

	SAFEPARMCOUNT(prog, 1, "VM_CL_modelnameforindex")

	SET_G_INT(prog, OFS_RETURN, 0) -- OFS_NULL
	model = CL_GetModelByIndex(toint(G_FLOAT(prog, OFS_PARM0)))
	SET_G_INT(prog, OFS_RETURN, if model then prvm_edict.PRVM_SetEngineString(prog, modelnameref(model)) else 0)
end

--#335 float(string effectname) particleeffectnum (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_particleeffectnum L1311-1319 @xonotic-v0.8.6
-- (cl_particles.c CL_ParticleEffectIndexForName: a hook; without it no effectinfo name is known, 0)
function CL.VM_CL_particleeffectnum(prog: any)
	local i
	SAFEPARMCOUNT(prog, 1, "VM_CL_particleeffectnum")
	local ok, n = hook("CL_ParticleEffectIndexForName", G_STRING(prog, OFS_PARM0))
	i = if ok then n else 0
	if i == 0 then
		i = -1
	end
	SET_G_FLOAT(prog, OFS_RETURN, i)
end

-- #336 void(entity ent, float effectnum, vector start, vector end[, float color]) trailparticles (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_trailparticles L1322-1338 @xonotic-v0.8.6
function CL.VM_CL_trailparticles(prog: any)
	local i
	local start, end_, velocity
	local t
	SAFEPARMCOUNTRANGE(prog, 4, 5, "VM_CL_trailparticles")

	t = G_INT(prog, OFS_PARM0)
	i = toint(G_FLOAT(prog, OFS_PARM1))
	start = G_VECTOR(prog, OFS_PARM2)
	end_ = G_VECTOR(prog, OFS_PARM3)
	velocity = EV(prog, t, "velocity")

	if i < 0 then
		return
	end
	hook(
		"CL_ParticleTrail",
		i,
		1,
		start,
		end_,
		velocity,
		velocity,
		nil,
		if prog.argc >= 5 then toint(G_FLOAT(prog, OFS_PARM4)) else 0,
		true,
		true,
		nil,
		nil,
		1
	)
end

--#337 void(float effectnum, vector origin, vector dir, float count[, float color]) pointparticles (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_pointparticles L1341-1354 @xonotic-v0.8.6
function CL.VM_CL_pointparticles(prog: any)
	local i
	local n
	local f, v
	SAFEPARMCOUNTRANGE(prog, 4, 5, "VM_CL_pointparticles")
	i = toint(G_FLOAT(prog, OFS_PARM0))
	f = G_VECTOR(prog, OFS_PARM1)
	v = G_VECTOR(prog, OFS_PARM2)
	n = G_FLOAT(prog, OFS_PARM3)
	if i < 0 then
		return
	end
	hook("CL_ParticleEffect", i, n, f, f, v, v, nil, if prog.argc >= 5 then toint(G_FLOAT(prog, OFS_PARM4)) else 0)
end

--#502 void(float effectnum, entity own, vector origin_from, vector origin_to, vector dir_from, vector dir_to, float count, float extflags) boxparticles (DP_CSQC_BOXPARTICLES)
-- port: clvm_cmds.c VM_CL_boxparticles L1357-1410 @xonotic-v0.8.6
function CL.VM_CL_boxparticles(prog: any)
	local effectnum
	-- prvm_edict_t *own;
	local origin_from, origin_to, dir_from, dir_to
	local count
	local flags
	local istrail
	local tintmins, tintmaxs, fade
	SAFEPARMCOUNTRANGE(prog, 7, 8, "VM_CL_boxparticles")

	effectnum = toint(G_FLOAT(prog, OFS_PARM0))
	if effectnum < 0 then
		return
	end
	-- own = PRVM_G_EDICT(OFS_PARM1); // TODO find use for this
	origin_from = G_VECTOR(prog, OFS_PARM2)
	origin_to = G_VECTOR(prog, OFS_PARM3)
	dir_from = G_VECTOR(prog, OFS_PARM4)
	dir_to = G_VECTOR(prog, OFS_PARM5)
	count = G_FLOAT(prog, OFS_PARM6)
	if prog.argc >= 8 then
		flags = toint(G_FLOAT(prog, OFS_PARM7))
	else
		flags = 0
	end

	tintmins = { 1, 1, 1, 1 }
	tintmaxs = { 1, 1, 1, 1 }
	fade = 1
	istrail = false

	if band(flags, 1) ~= 0 then -- read alpha
		tintmins[4] = GF(prog, "particles_alphamin")
		tintmaxs[4] = GF(prog, "particles_alphamax")
	end
	if band(flags, 2) ~= 0 then -- read color
		local cmin, cmax = GV(prog, "particles_colormin"), GV(prog, "particles_colormax")
		tintmins[1], tintmins[2], tintmins[3] = cmin[1], cmin[2], cmin[3]
		tintmaxs[1], tintmaxs[2], tintmaxs[3] = cmax[1], cmax[2], cmax[3]
	end
	if band(flags, 4) ~= 0 then -- read fade
		fade = GF(prog, "particles_fade")
	end
	if band(flags, 128) ~= 0 then -- draw as trail
		istrail = true
	end

	hook(
		if istrail then "CL_ParticleTrail" else "CL_ParticleBox",
		effectnum,
		count,
		origin_from,
		origin_to,
		dir_from,
		dir_to,
		nil,
		0,
		true,
		true,
		tintmins,
		tintmaxs,
		fade
	)
end

--#531 void(float pause) setpause
-- port: clvm_cmds.c VM_CL_setpause L1413-1420 @xonotic-v0.8.6
function CL.VM_CL_setpause(prog: any)
	SAFEPARMCOUNT(prog, 1, "VM_CL_setpause")
	if toint(G_FLOAT(prog, OFS_PARM0)) ~= 0 then
		client.cl.csqc_paused = true
	else
		client.cl.csqc_paused = false
	end
end

--#343 void(float usecursor) setcursormode (DP_CSQC)
-- port: clvm_cmds.c VM_CL_setcursormode L1423-1428 @xonotic-v0.8.6
function CL.VM_CL_setcursormode(prog: any)
	SAFEPARMCOUNT(prog, 1, "VM_CL_setcursormode")
	client.cl.csqc_wantsmousemove = G_FLOAT(prog, OFS_PARM0) ~= 0
	lazy("cl_input").cl_ignoremousemoves = 2
end

--#344 vector() getmousepos (DP_CSQC)
-- port: clvm_cmds.c VM_CL_getmousepos L1431-1441 @xonotic-v0.8.6
-- (float * int / int: float products and quotients; vid_conwidth / vid_conheight as engine/cl_input.luau reads them)
function CL.VM_CL_getmousepos(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_getmousepos")
	local cl_input = lazy("cl_input")
	local cw, ch = cvarint("vid_conwidth", 0), cvarint("vid_conheight", 0)

	if cl_input.key_consoleactive ~= 0 or cl_input.key_dest ~= key_game then
		SET_G_VECTOR(prog, OFS_RETURN, { 0, 0, 0 })
	elseif client.cl.csqc_wantsmousemove then
		SET_G_VECTOR(prog, OFS_RETURN, {
			R(R(cl_input.in_windowmouse_x * cw) / cl_input.vid_width),
			R(R(cl_input.in_windowmouse_y * ch) / cl_input.vid_height),
			0,
		})
	else
		SET_G_VECTOR(prog, OFS_RETURN, {
			R(R(cl_input.in_mouse_x * cw) / cl_input.vid_width),
			R(R(cl_input.in_mouse_y * ch) / cl_input.vid_height),
			0,
		})
	end
end

-- (unsigned int) of a float on x86-64: the 64-bit truncating conversion, low 32 bits (NaN: 0)
local function touint(x: number): number
	if x ~= x or x >= 9223372036854775808 or x < -9223372036854775808 then
		return 0
	end
	local t = if x < 0 then math.ceil(x) else math.floor(x)
	return t % 4294967296
end

--#345 float(float framenum) getinputstate (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_getinputstate L1444-1474 @xonotic-v0.8.6 (engine quirk kept: no break, the last match wins)
function CL.VM_CL_getinputstate(prog: any)
	local frame
	local cl = client.cl
	SAFEPARMCOUNT(prog, 1, "VM_CL_getinputstate")
	frame = touint(G_FLOAT(prog, OFS_PARM0))
	SET_G_FLOAT(prog, OFS_RETURN, 0)
	for i = 0, client.CL_MAX_USERCMDS - 1 do
		local m = cl.movecmd[i + 1]
		if m.sequence == frame then
			SET_GV(prog, "input_angles", m.viewangles)
			SET_GF(prog, "input_buttons", m.buttons) -- FIXME: this should not be directly exposed to csqc (translation layer needed?)
			SET_GV(prog, "input_movevalues", { m.forwardmove, m.sidemove, m.upmove })
			SET_GF(prog, "input_timelength", m.frametime)
			-- this probably shouldn't be here
			if m.crouch then
				SET_GV(prog, "pmove_mins", cl.playercrouchmins)
				SET_GV(prog, "pmove_maxs", cl.playercrouchmaxs)
			else
				SET_GV(prog, "pmove_mins", cl.playerstandmins)
				SET_GV(prog, "pmove_maxs", cl.playerstandmaxs)
			end
			SET_G_FLOAT(prog, OFS_RETURN, 1)
		end
	end
end

--#346 void(float sens) setsensitivityscaler (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_setsensitivityscale L1477-1481 @xonotic-v0.8.6
function CL.VM_CL_setsensitivityscale(prog: any)
	SAFEPARMCOUNT(prog, 1, "VM_CL_setsensitivityscale")
	client.cl.sensitivityscale = G_FLOAT(prog, OFS_PARM0)
end

--#347 void() runstandardplayerphysics (EXT_CSQC)
local PMF_JUMP_HELD = 1 -- matches FTEQW
local PMF_DUCKED = 4 -- FIXME FTEQW doesn't have this for Q1 like movement because Q1 cannot crouch
local PMF_ONGROUND = 8 -- FIXME FTEQW doesn't have this for Q1 like movement and expects CSQC code to do its own trace, this is stupid CPU waste
-- port: clvm_cmds.c VM_CL_runplayerphysics L1488-1552 @xonotic-v0.8.6
-- (cl_clientmovement_state_t s (client.h) is { self, origin, velocity, mins, maxs, crouched, waterjumptime, onground,
-- cmd = usercmd_t }; CL_ClientMovement_PlayerMove_Frame is cl_input.c: engine/cl_input.luau's when it has it, else
-- the hook. With neither, the move is not done: logged once, s is copied back unchanged)
function CL.VM_CL_runplayerphysics(prog: any)
	local s: any = {
		self = nil,
		origin = { 0, 0, 0 },
		velocity = { 0, 0, 0 },
		mins = { 0, 0, 0 },
		maxs = { 0, 0, 0 },
		crouched = false,
		waterjumptime = 0,
		onground = false,
		cmd = client.usercmd_New(),
	}
	local ent

	SAFEPARMCOUNTRANGE(prog, 0, 1, "VM_CL_runplayerphysics")

	ent = if prog.argc == 1 then G_INT(prog, OFS_PARM0) else 0
	if ent == 0 then
		-- deprecated use
		s.self = nil
		s.origin = GV(prog, "pmove_org")
		s.velocity = GV(prog, "pmove_vel")
		s.mins = GV(prog, "pmove_mins")
		s.maxs = GV(prog, "pmove_maxs")
		s.crouched = false
		s.waterjumptime = GF(prog, "pmove_waterjumptime")
		s.cmd.canjump = toint(GF(prog, "pmove_jump_held")) == 0
	else
		-- new use
		s.self = ent
		s.origin = EV(prog, ent, "origin")
		s.velocity = EV(prog, ent, "velocity")
		s.mins = EV(prog, ent, "mins")
		s.maxs = EV(prog, ent, "maxs")
		s.crouched = band(toint(EF(prog, ent, "pmove_flags")), PMF_DUCKED) ~= 0
		s.waterjumptime = 0 -- FIXME where do we get this from? FTEQW lacks support for this too
		s.cmd.canjump = band(toint(EF(prog, ent, "pmove_flags")), PMF_JUMP_HELD) == 0
	end

	s.cmd.viewangles = GV(prog, "input_angles")
	local mv = GV(prog, "input_movevalues")
	s.cmd.forwardmove = mv[1]
	s.cmd.sidemove = mv[2]
	s.cmd.upmove = mv[3]
	s.cmd.buttons = toint(GF(prog, "input_buttons"))
	s.cmd.frametime = GF(prog, "input_timelength")
	s.cmd.jump = band(s.cmd.buttons, 2) ~= 0
	s.cmd.crouch = band(s.cmd.buttons, 16) ~= 0

	local cl_input = lazy("cl_input")
	if cl_input.CL_ClientMovement_PlayerMove_Frame then
		cl_input.CL_ClientMovement_PlayerMove_Frame(s)
	else
		hook("CL_ClientMovement_PlayerMove_Frame", s)
	end

	if ent == 0 then
		-- deprecated use
		SET_GV(prog, "pmove_org", s.origin)
		SET_GV(prog, "pmove_vel", s.velocity)
		SET_GF(prog, "pmove_jump_held", b2f(not s.cmd.canjump))
		SET_GF(prog, "pmove_waterjumptime", s.waterjumptime)
	else
		-- new use
		SET_EV(prog, ent, "origin", s.origin)
		SET_EV(prog, ent, "velocity", s.velocity)
		SET_EF(
			prog,
			ent,
			"pmove_flags",
			bor(
				if s.crouched then PMF_DUCKED else 0,
				if s.cmd.canjump then 0 else PMF_JUMP_HELD,
				if s.onground then PMF_ONGROUND else 0
			)
		)
	end
end

--#348 string(float playernum, string keyname) getplayerkeyvalue (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_getplayerkey L1555-1607 @xonotic-v0.8.6
-- (sbar.c Sbar_SortFrags / Sbar_GetSortedPlayerIndex are hooks: without the scoreboard sort there are no sorted
-- lines and Sbar_GetSortedPlayerIndex returns -1)
function CL.VM_CL_getplayerkey(prog: any)
	local i
	local t
	local c
	local cl = client.cl

	SAFEPARMCOUNT(prog, 2, "VM_CL_getplayerkey")

	i = toint(G_FLOAT(prog, OFS_PARM0))
	c = G_STRING(prog, OFS_PARM1)
	SET_G_INT(prog, OFS_RETURN, 0) -- OFS_NULL
	hook("Sbar_SortFrags")

	if i < 0 then
		local ok, n = hook("Sbar_GetSortedPlayerIndex", -1 - i)
		i = if ok then n else -1
	end
	if i < 0 or i >= cl.maxclients then
		return
	end

	t = ""

	local sc = cl.scores[i]
	if libc.strcasecmp(c, "name") == 0 then
		t = string.sub(sc.name, 1, 127)
	elseif libc.strcasecmp(c, "frags") == 0 then
		t = string.format("%i", sc.frags)
	elseif libc.strcasecmp(c, "ping") == 0 then
		t = string.format("%i", sc.qw_ping)
	elseif libc.strcasecmp(c, "pl") == 0 then
		t = string.format("%i", sc.qw_packetloss)
	elseif libc.strcasecmp(c, "movementloss") == 0 then
		t = string.format("%i", sc.qw_movementloss)
	elseif libc.strcasecmp(c, "entertime") == 0 then
		t = string.sub(pf(sc.qw_entertime), 1, 127)
	elseif libc.strcasecmp(c, "colors") == 0 then
		t = string.format("%i", sc.colors)
	elseif libc.strcasecmp(c, "topcolor") == 0 then
		t = string.format("%i", band(sc.colors, 0xf0))
	elseif libc.strcasecmp(c, "bottomcolor") == 0 then
		t = string.format("%i", bit32.lshift(band(sc.colors, 15), 4))
	elseif libc.strcasecmp(c, "viewentity") == 0 then
		t = string.format("%i", i + 1)
	end
	if t == "" then
		return
	end
	SET_G_INT(prog, OFS_RETURN, prvm_edict.PRVM_SetTempString(prog, t))
end

--#351 void(vector origin, vector forward, vector right, vector up) SetListener (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_setlistener L1610-1620 @xonotic-v0.8.6
function CL.VM_CL_setlistener(prog: any)
	local origin, forward, left, up
	local cl = csqcstate()
	SAFEPARMCOUNT(prog, 4, "VM_CL_setlistener")
	origin = G_VECTOR(prog, OFS_PARM0)
	forward = G_VECTOR(prog, OFS_PARM1)
	local r = G_VECTOR(prog, OFS_PARM2)
	left = { -r[1], -r[2], -r[3] }
	up = G_VECTOR(prog, OFS_PARM3)
	prvm_cmds.Matrix4x4_FromVectors(cl.csqc_listenermatrix, forward, left, up, origin)
	cl.csqc_usecsqclistener = true --use csqc listener at this frame
end

--#352 void(string cmdname) registercommand (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_registercmd L1623-1639 @xonotic-v0.8.6
-- (the two C branches differ only in the Z_Malloc'd copy of the name, which is the string itself here: both call
-- Cmd_AddCommand(name, NULL, "console command created by QuakeC"))
function CL.VM_CL_registercmd(prog: any)
	SAFEPARMCOUNT(prog, 1, "VM_CL_registercmd")
	local s = G_STRING(prog, OFS_PARM0)
	local _ = cmd.Cmd_Exists(s)
	cmd.Cmd_AddCommand(s, nil, "console command created by QuakeC")
end

-- the message being parsed (netconn.c sizebuf_t cl_message)
local function cl_message(): any
	return lazy("netconn").cl_message
end

--#360 float() readbyte (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_ReadByte L1642-1646 @xonotic-v0.8.6
function CL.VM_CL_ReadByte(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadByte")
	SET_G_FLOAT(prog, OFS_RETURN, common.MSG_ReadByte(cl_message()))
end

--#361 float() readchar (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_ReadChar L1649-1653 @xonotic-v0.8.6
function CL.VM_CL_ReadChar(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadChar")
	SET_G_FLOAT(prog, OFS_RETURN, common.MSG_ReadChar(cl_message()))
end

--#362 float() readshort (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_ReadShort L1656-1660 @xonotic-v0.8.6
function CL.VM_CL_ReadShort(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadShort")
	SET_G_FLOAT(prog, OFS_RETURN, common.MSG_ReadShort(cl_message()))
end

--#363 float() readlong (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_ReadLong L1663-1667 @xonotic-v0.8.6
function CL.VM_CL_ReadLong(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadLong")
	SET_G_FLOAT(prog, OFS_RETURN, common.MSG_ReadLong(cl_message()))
end

--#364 float() readcoord (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_ReadCoord L1670-1674 @xonotic-v0.8.6
function CL.VM_CL_ReadCoord(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadCoord")
	SET_G_FLOAT(prog, OFS_RETURN, common.MSG_ReadCoord(cl_message(), client.cls.protocol))
end

--#365 float() readangle (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_ReadAngle L1677-1681 @xonotic-v0.8.6
function CL.VM_CL_ReadAngle(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadAngle")
	SET_G_FLOAT(prog, OFS_RETURN, common.MSG_ReadAngle(cl_message(), client.cls.protocol))
end

--#366 string() readstring (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_ReadString L1684-1688 @xonotic-v0.8.6
function CL.VM_CL_ReadString(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadString")
	SET_G_INT(prog, OFS_RETURN, prvm_edict.PRVM_SetTempString(prog, common.MSG_ReadString(cl_message(), MAX_INPUTLINE)))
end

--#367 float() readfloat (EXT_CSQC)
-- port: clvm_cmds.c VM_CL_ReadFloat L1691-1695 @xonotic-v0.8.6
function CL.VM_CL_ReadFloat(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadFloat")
	SET_G_FLOAT(prog, OFS_RETURN, common.MSG_ReadFloat(cl_message()))
end

--#501 string() readpicture (DP_CSQC_READWRITEPICTURE)
-- port: clvm_cmds.c VM_CL_ReadPicture L1699-1744 @xonotic-v0.8.6
-- (Draw_CachePic_Flags / JPEG_LoadImage_BGRA / Draw_NewPic are hooks; with no renderer the pic has no texture, so the
-- attached jpeg is read as C reads it when the texture is not found. cl_readpicture_force is cl_main.c's cvar)
function CL.VM_CL_ReadPicture(prog: any)
	local name
	local buf
	local size
	local pic

	SAFEPARMCOUNT(prog, 0, "VM_CL_ReadPicture")

	local msg = cl_message()
	name = common.MSG_ReadString(msg, MAX_INPUTLINE)
	size = band(common.MSG_ReadShort(msg), 0xFFFF) -- (unsigned short)

	-- check if a texture of that name exists
	-- if yes, it is used and the data is discarded
	-- if not, the (low quality) data is used to build a new texture, whose name will get returned

	local _
	_, pic = hook("Draw_CachePic_Flags", name, CACHEPICFLAG_NOTPERSISTENT)

	if size ~= 0 then
		local hastex = pic ~= nil and not pic.notexture -- (pic->tex == r_texture_notexture: tex = NULL)
		if hastex and cvarint("cl_readpicture_force", 0) == 0 then
			-- texture found and loaded
			-- skip over the jpeg as we don't need it
			for _i = 0, size - 1 do
				common.MSG_ReadByte(msg)
			end
		else
			-- texture not found
			-- use the attached jpeg as texture
			buf = buffer.create(size)
			common.MSG_ReadBytes(msg, size, buf)
			local ok, data, w, h = hook("JPEG_LoadImage_BGRA", buf, size)
			if ok then
				hook("Draw_NewPic", name, w, h, false, data)
			end
		end
	end

	SET_G_INT(prog, OFS_RETURN, prvm_edict.PRVM_SetTempString(prog, name))
end

--////////////////////////////////////////////////////////

-- port: clvm_cmds.c VM_CL_makestatic L1748-1835 @xonotic-v0.8.6
-- (r_fullbright / r_equalize_entities_fullbright are the renderer's cvars: 0 while unregistered.
-- CL_UpdateRenderEntity is cl_main.c: engine/cl_main.luau's when it has it, else the hook)
function CL.VM_CL_makestatic(prog: any)
	local ent
	local cl = client.cl

	SAFEPARMCOUNT(prog, 1, "VM_CL_makestatic")

	ent = G_INT(prog, OFS_PARM0)
	if ent == 0 then
		VM_Warning(prog, "makestatic: can not modify world entity\n")
		return
	end
	if prog.ed_free[ent] then
		VM_Warning(prog, "makestatic: can not modify free entity\n")
		return
	end

	if cl.num_static_entities < cl.max_static_entities then
		local renderflags
		-- copy it to the current state
		local staticent = client.entity_New() -- memset(staticent, 0, sizeof(*staticent))
		cl.static_entities[cl.num_static_entities] = staticent
		cl.num_static_entities += 1
		local render = staticent.render

		render.model = CL_GetModelByIndex(toint(EF(prog, ent, "modelindex")))
		render.framegroupblend[1].frame = toint(EF(prog, ent, "frame"))
		render.framegroupblend[1].lerp = 1
		-- make torchs play out of sync
		render.framegroupblend[1].start = prvm_cmds.lhrandom(-10, -1)
		render.skinnum = toint(EF(prog, ent, "skin"))
		render.effects = toint(EF(prog, ent, "effects"))
		render.alpha = EF(prog, ent, "alpha")
		render.scale = EF(prog, ent, "scale")
		render.colormod = EV(prog, ent, "colormod")
		render.glowmod = EV(prog, ent, "glowmod")

		-- sanitize values
		if render.alpha == 0 then
			render.alpha = 1.0
		end
		if render.scale == 0 then
			render.scale = 1.0
		end
		local cm, gm = render.colormod, render.glowmod
		if R(R(R(cm[1] * cm[1]) + R(cm[2] * cm[2])) + R(cm[3] * cm[3])) == 0 then
			render.colormod = { 1, 1, 1 }
		end
		if R(R(R(gm[1] * gm[1]) + R(gm[2] * gm[2])) + R(gm[3] * gm[3])) == 0 then
			render.glowmod = { 1, 1, 1 }
		end

		render.matrix = matrixlib.new()
		renderflags = toint(EF(prog, ent, "renderflags"))
		if band(renderflags, RF_USEAXIS) ~= 0 then
			local forward, left, up, origin
			forward = GV(prog, "v_forward")
			local r = GV(prog, "v_right")
			left = { -r[1], -r[2], -r[3] }
			up = GV(prog, "v_up")
			origin = EV(prog, ent, "origin")
			prvm_cmds.Matrix4x4_FromVectors(render.matrix, forward, left, up, origin)
			prvm_cmds.Matrix4x4_Scale(render.matrix, render.scale, 1)
		else
			local o, a = EV(prog, ent, "origin"), EV(prog, ent, "angles")
			matrixlib.Matrix4x4_CreateFromQuakeEntity(render.matrix, o[1], o[2], o[3], a[1], a[2], a[3], render.scale)
		end

		-- either fullbright or lit
		if cvarint("r_fullbright", 0) == 0 then
			if band(render.effects, EF_FULLBRIGHT) == 0 then
				render.flags = bor(render.flags, RENDER_LIGHT)
			elseif cvarint("r_equalize_entities_fullbright", 0) ~= 0 then
				render.flags = bor(render.flags, RENDER_LIGHT, RENDER_EQUALIZE)
			end
		end
		-- turn off shadows from transparent objects
		if band(render.effects, bor(EF_NOSHADOW, EF_ADDITIVE, EF_NODEPTHTEST)) == 0 and render.alpha >= 1 then
			render.flags = bor(render.flags, RENDER_SHADOW)
		end
		if band(render.effects, EF_NODEPTHTEST) ~= 0 then
			render.flags = bor(render.flags, RENDER_NODEPTHTEST)
		end
		if band(render.effects, EF_ADDITIVE) ~= 0 then
			render.flags = bor(render.flags, RENDER_ADDITIVE)
		end
		if band(render.effects, EF_DOUBLESIDED) ~= 0 then
			render.flags = bor(render.flags, RENDER_DOUBLESIDED)
		end

		render.allowdecals = true
		clmainfn("CL_UpdateRenderEntity", render)
	else
		Con_Printf("Too many static entities")
	end

	-- throw the entity away now
	prvm_edict.PRVM_ED_Free(prog, ent)
end

--=================================================================//

--[[
=================
VM_CL_copyentity

copies data from one entity to another

copyentity(src, dst)
=================
]]
-- port: clvm_cmds.c VM_CL_copyentity L1848-1879 @xonotic-v0.8.6
function CL.VM_CL_copyentity(prog: any)
	local inn, out
	SAFEPARMCOUNT(prog, 2, "VM_CL_copyentity")
	inn = G_INT(prog, OFS_PARM0)
	if inn == 0 then
		VM_Warning(prog, "copyentity: can not read world entity\n")
		return
	end
	if prog.ed_free[inn] then
		VM_Warning(prog, "copyentity: can not read free entity\n")
		return
	end
	out = G_INT(prog, OFS_PARM1)
	if out == 0 then
		VM_Warning(prog, "copyentity: can not modify world entity\n")
		return
	end
	if prog.ed_free[out] then
		VM_Warning(prog, "copyentity: can not modify free entity\n")
		return
	end
	local n = prog.entityfields * 4
	buffer.copy(prog.edictsfields, out * n, prog.edictsfields, inn * n, n)

	local amin, amax = EV(prog, out, "absmin"), EV(prog, out, "absmax")
	if amin[1] == amax[1] and amin[2] == amax[2] and amin[3] == amax[3] then
		return
	end
	CL_LinkEdict(prog, out)
end

--=================================================================//

-- #404 void(vector org, string modelname, float startframe, float endframe, float framerate) effect (DP_SV_EFFECT)
-- port: clvm_cmds.c VM_CL_effect L1884-1894 @xonotic-v0.8.6 (the `#if 1` branch)
function CL.VM_CL_effect(_prog: any)
	Con_Printf("WARNING: VM_CL_effect not implemented\n") -- FIXME: this needs to take modelname not modelindex, the csqc defs has it as string and so it shall be
end

local function CL_ParticleEffect(...: any)
	hook("CL_ParticleEffect", ...)
end
local function S_StartSound(
	entnum: number,
	entchannel: number,
	sfx: any,
	origin: { number },
	fvol: number,
	atten: number
)
	hook("S_StartSound", entnum, entchannel, sfx, origin, fvol, atten)
end
local function CL_AllocLightFlash(...: any)
	hook("CL_AllocLightFlash", ...)
end
-- cl_sound_ric_gunshot (cl_parse.c; 0 while unregistered)
local function cl_sound_ric_gunshot(): number
	return cvarint("cl_sound_ric_gunshot", 0)
end
-- the tink / ricochet sounds: if (rand() % 5) tink1 else rnd = rand() & 3 ...
local function ricsound(tinkpos: { number }, pos: { number })
	local cl = client.cl
	if libc.rand() % 5 ~= 0 then
		S_StartSound(-1, 0, cl.sfx_tink1, tinkpos, 1, 1)
	else
		local rnd = band(libc.rand(), 3)
		if rnd == 1 then
			S_StartSound(-1, 0, cl.sfx_ric1, pos, 1, 1)
		elseif rnd == 2 then
			S_StartSound(-1, 0, cl.sfx_ric2, pos, 1, 1)
		else
			S_StartSound(-1, 0, cl.sfx_ric3, pos, 1, 1)
		end
	end
end

-- #405 void(vector org, vector velocity, float howmany) te_blood (DP_TE_BLOOD)
-- port: clvm_cmds.c VM_CL_te_blood L1897-1907 @xonotic-v0.8.6
function CL.VM_CL_te_blood(prog: any)
	local pos, vel, pos2
	SAFEPARMCOUNT(prog, 3, "VM_CL_te_blood")
	if G_FLOAT(prog, OFS_PARM2) < 1 then
		return
	end
	pos = G_VECTOR(prog, OFS_PARM0)
	vel = G_VECTOR(prog, OFS_PARM1)
	pos2 = { 0, 0, 0 }
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_BLOOD, G_FLOAT(prog, OFS_PARM2), pos2, pos2, vel, vel, nil, 0)
end

-- #406 void(vector mincorner, vector maxcorner, float explosionspeed, float howmany) te_bloodshower (DP_TE_BLOODSHOWER)
-- port: clvm_cmds.c VM_CL_te_bloodshower L1910-1927 @xonotic-v0.8.6
function CL.VM_CL_te_bloodshower(prog: any)
	local speed
	local mincorner, maxcorner, vel1, vel2
	SAFEPARMCOUNT(prog, 4, "VM_CL_te_bloodshower")
	if G_FLOAT(prog, OFS_PARM3) < 1 then
		return
	end
	speed = G_FLOAT(prog, OFS_PARM2)
	vel1 = { -speed, -speed, -speed }
	vel2 = { speed, speed, speed }
	mincorner = G_VECTOR(prog, OFS_PARM0)
	maxcorner = G_VECTOR(prog, OFS_PARM1)
	CL_ParticleEffect(EFFECT_TE_BLOOD, G_FLOAT(prog, OFS_PARM3), mincorner, maxcorner, vel1, vel2, nil, 0)
end

-- #407 void(vector org, vector color) te_explosionrgb (DP_TE_EXPLOSIONRGB)
-- port: clvm_cmds.c VM_CL_te_explosionrgb L1930-1941 @xonotic-v0.8.6
function CL.VM_CL_te_explosionrgb(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	local tempmatrix = matrixlib.new()
	SAFEPARMCOUNT(prog, 2, "VM_CL_te_explosionrgb")
	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 10)
	hook("CL_ParticleExplosion", pos2)
	matrixlib.Matrix4x4_CreateTranslate(tempmatrix, pos2[1], pos2[2], pos2[3])
	local c = G_VECTOR(prog, OFS_PARM1)
	CL_AllocLightFlash(
		nil,
		tempmatrix,
		350,
		c[1],
		c[2],
		c[3],
		700,
		0.5,
		0,
		-1,
		true,
		1,
		0.25,
		0.25,
		1,
		1,
		bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
	)
end

-- #408 void(vector mincorner, vector maxcorner, vector vel, float howmany, float color, float gravityflag, float randomveljitter) te_particlecube (DP_TE_PARTICLECUBE)
-- port: clvm_cmds.c VM_CL_te_particlecube L1944-1952 @xonotic-v0.8.6
function CL.VM_CL_te_particlecube(prog: any)
	local mincorner, maxcorner, vel
	SAFEPARMCOUNT(prog, 7, "VM_CL_te_particlecube")
	mincorner = G_VECTOR(prog, OFS_PARM0)
	maxcorner = G_VECTOR(prog, OFS_PARM1)
	vel = G_VECTOR(prog, OFS_PARM2)
	hook(
		"CL_ParticleCube",
		mincorner,
		maxcorner,
		vel,
		toint(G_FLOAT(prog, OFS_PARM3)),
		toint(G_FLOAT(prog, OFS_PARM4)),
		G_FLOAT(prog, OFS_PARM5),
		G_FLOAT(prog, OFS_PARM6)
	)
end

-- #409 void(vector mincorner, vector maxcorner, vector vel, float howmany, float color) te_particlerain (DP_TE_PARTICLERAIN)
-- port: clvm_cmds.c VM_CL_te_particlerain L1955-1963 @xonotic-v0.8.6
function CL.VM_CL_te_particlerain(prog: any)
	local mincorner, maxcorner, vel
	SAFEPARMCOUNT(prog, 5, "VM_CL_te_particlerain")
	mincorner = G_VECTOR(prog, OFS_PARM0)
	maxcorner = G_VECTOR(prog, OFS_PARM1)
	vel = G_VECTOR(prog, OFS_PARM2)
	hook(
		"CL_ParticleRain",
		mincorner,
		maxcorner,
		vel,
		toint(G_FLOAT(prog, OFS_PARM3)),
		toint(G_FLOAT(prog, OFS_PARM4)),
		0
	)
end

-- #410 void(vector mincorner, vector maxcorner, vector vel, float howmany, float color) te_particlesnow (DP_TE_PARTICLESNOW)
-- port: clvm_cmds.c VM_CL_te_particlesnow L1966-1974 @xonotic-v0.8.6
function CL.VM_CL_te_particlesnow(prog: any)
	local mincorner, maxcorner, vel
	SAFEPARMCOUNT(prog, 5, "VM_CL_te_particlesnow")
	mincorner = G_VECTOR(prog, OFS_PARM0)
	maxcorner = G_VECTOR(prog, OFS_PARM1)
	vel = G_VECTOR(prog, OFS_PARM2)
	hook(
		"CL_ParticleRain",
		mincorner,
		maxcorner,
		vel,
		toint(G_FLOAT(prog, OFS_PARM3)),
		toint(G_FLOAT(prog, OFS_PARM4)),
		1
	)
end

-- #411 void(vector org, vector vel, float howmany) te_spark
-- port: clvm_cmds.c VM_CL_te_spark L1977-1986 @xonotic-v0.8.6
function CL.VM_CL_te_spark(prog: any)
	local pos, vel
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 3, "VM_CL_te_spark")

	pos = G_VECTOR(prog, OFS_PARM0)
	vel = G_VECTOR(prog, OFS_PARM1)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_SPARK, G_FLOAT(prog, OFS_PARM2), pos2, pos2, vel, vel, nil, 0)
end

-- #412 void(vector org) te_gunshotquad (DP_QUADEFFECTS1)
-- port: clvm_cmds.c VM_CL_te_gunshotquad L1990-2010 @xonotic-v0.8.6
function CL.VM_CL_te_gunshotquad(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_gunshotquad")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_GUNSHOTQUAD, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	if cl_sound_ric_gunshot() >= 2 then
		ricsound(pos2, pos2)
	end
end

-- #413 void(vector org) te_spikequad (DP_QUADEFFECTS1)
-- port: clvm_cmds.c VM_CL_te_spikequad L2013-2030 @xonotic-v0.8.6
function CL.VM_CL_te_spikequad(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_spikequad")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_SPIKEQUAD, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	ricsound(pos2, pos2)
end

-- #414 void(vector org) te_superspikequad (DP_QUADEFFECTS1)
-- port: clvm_cmds.c VM_CL_te_superspikequad L2033-2050 @xonotic-v0.8.6 (engine quirk kept: the tink plays at pos)
function CL.VM_CL_te_superspikequad(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_superspikequad")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_SUPERSPIKEQUAD, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	ricsound(pos, pos2)
end

-- #415 void(vector org) te_explosionquad (DP_QUADEFFECTS1)
-- port: clvm_cmds.c VM_CL_te_explosionquad L2053-2062 @xonotic-v0.8.6
function CL.VM_CL_te_explosionquad(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_explosionquad")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 10)
	CL_ParticleEffect(EFFECT_TE_EXPLOSIONQUAD, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	S_StartSound(-1, 0, client.cl.sfx_r_exp3, pos2, 1, 1)
end

-- #416 void(vector org) te_smallflash (DP_TE_SMALLFLASH)
-- port: clvm_cmds.c VM_CL_te_smallflash L2065-2073 @xonotic-v0.8.6
function CL.VM_CL_te_smallflash(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_smallflash")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 10)
	CL_ParticleEffect(EFFECT_TE_SMALLFLASH, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
end

-- #417 void(vector org, float radius, float lifetime, vector color) te_customflash (DP_TE_CUSTOMFLASH)
-- port: clvm_cmds.c VM_CL_te_customflash L2076-2086 @xonotic-v0.8.6
function CL.VM_CL_te_customflash(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	local tempmatrix = matrixlib.new()
	SAFEPARMCOUNT(prog, 4, "VM_CL_te_customflash")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	matrixlib.Matrix4x4_CreateTranslate(tempmatrix, pos2[1], pos2[2], pos2[3])
	local c = G_VECTOR(prog, OFS_PARM3)
	CL_AllocLightFlash(
		nil,
		tempmatrix,
		G_FLOAT(prog, OFS_PARM1),
		c[1],
		c[2],
		c[3],
		R(G_FLOAT(prog, OFS_PARM1) / G_FLOAT(prog, OFS_PARM2)),
		G_FLOAT(prog, OFS_PARM2),
		0,
		-1,
		true,
		1,
		0.25,
		1,
		1,
		1,
		bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
	)
end

-- #418 void(vector org) te_gunshot (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_gunshot L2089-2109 @xonotic-v0.8.6
function CL.VM_CL_te_gunshot(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_gunshot")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_GUNSHOT, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	if cl_sound_ric_gunshot() == 1 or cl_sound_ric_gunshot() == 3 then
		ricsound(pos2, pos2)
	end
end

-- #419 void(vector org) te_spike (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_spike L2112-2129 @xonotic-v0.8.6
function CL.VM_CL_te_spike(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_spike")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_SPIKE, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	ricsound(pos2, pos2)
end

-- #420 void(vector org) te_superspike (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_superspike L2132-2149 @xonotic-v0.8.6
function CL.VM_CL_te_superspike(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_superspike")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_SUPERSPIKE, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	ricsound(pos2, pos2)
end

-- #421 void(vector org) te_explosion (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_explosion L2152-2161 @xonotic-v0.8.6
function CL.VM_CL_te_explosion(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_explosion")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 10)
	CL_ParticleEffect(EFFECT_TE_EXPLOSION, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	S_StartSound(-1, 0, client.cl.sfx_r_exp3, pos2, 1, 1)
end

-- #422 void(vector org) te_tarexplosion (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_tarexplosion L2164-2173 @xonotic-v0.8.6
function CL.VM_CL_te_tarexplosion(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_tarexplosion")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 10)
	CL_ParticleEffect(EFFECT_TE_TAREXPLOSION, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	S_StartSound(-1, 0, client.cl.sfx_r_exp3, pos2, 1, 1)
end

-- #423 void(vector org) te_wizspike (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_wizspike L2176-2185 @xonotic-v0.8.6
function CL.VM_CL_te_wizspike(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_wizspike")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_WIZSPIKE, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	S_StartSound(-1, 0, client.cl.sfx_wizhit, pos2, 1, 1)
end

-- #424 void(vector org) te_knightspike (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_knightspike L2188-2197 @xonotic-v0.8.6
function CL.VM_CL_te_knightspike(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_knightspike")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_KNIGHTSPIKE, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
	S_StartSound(-1, 0, client.cl.sfx_knighthit, pos2, 1, 1)
end

-- #425 void(vector org) te_lavasplash (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_lavasplash L2200-2206 @xonotic-v0.8.6
function CL.VM_CL_te_lavasplash(prog: any)
	local pos
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_lavasplash")
	pos = G_VECTOR(prog, OFS_PARM0)
	CL_ParticleEffect(EFFECT_TE_LAVASPLASH, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
end

-- #426 void(vector org) te_teleport (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_teleport L2209-2215 @xonotic-v0.8.6
function CL.VM_CL_te_teleport(prog: any)
	local pos
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_teleport")
	pos = G_VECTOR(prog, OFS_PARM0)
	CL_ParticleEffect(EFFECT_TE_TELEPORT, 1, pos, pos, vec3_origin, vec3_origin, nil, 0)
end

-- #427 void(vector org, float colorstart, float colorlength) te_explosion2 (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_explosion2 L2218-2238 @xonotic-v0.8.6
-- (palette_rgb is palette.c: the cl_parse.hooks.palette_rgb hook, nil = black, as engine/cl_parse.luau; C's int %
-- truncates toward zero: math.fmod)
function CL.VM_CL_te_explosion2(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	local color = { 0, 0, 0 }
	local tempmatrix = matrixlib.new()
	local colorStart, colorLength
	local tempcolor
	SAFEPARMCOUNT(prog, 3, "VM_CL_te_explosion2")

	pos = G_VECTOR(prog, OFS_PARM0)
	colorStart = toint(G_FLOAT(prog, OFS_PARM1))
	colorLength = toint(G_FLOAT(prog, OFS_PARM2))
	CL_FindNonSolidLocation(pos, pos2, 10)
	hook("CL_ParticleExplosion2", pos2, colorStart, colorLength)
	local _, tc = hook("palette_rgb", math.fmod(libc.rand(), colorLength) + colorStart)
	tempcolor = tc or { 0, 0, 0 }
	color[1] = R(tempcolor[1] * R(2.0 / 255.0))
	color[2] = R(tempcolor[2] * R(2.0 / 255.0))
	color[3] = R(tempcolor[3] * R(2.0 / 255.0))
	matrixlib.Matrix4x4_CreateTranslate(tempmatrix, pos2[1], pos2[2], pos2[3])
	CL_AllocLightFlash(
		nil,
		tempmatrix,
		350,
		color[1],
		color[2],
		color[3],
		700,
		0.5,
		0,
		-1,
		true,
		1,
		0.25,
		0.25,
		1,
		1,
		bor(LIGHTFLAG_NORMALMODE, LIGHTFLAG_REALTIMEMODE)
	)
	S_StartSound(-1, 0, client.cl.sfx_r_exp3, pos2, 1, 1)
end

-- cl_parse.c CL_NewBeam (engine/cl_parse.luau; lightning is the qboolean as 1 / 0, as its callers pass it)
local function CL_NewBeam(ent: number, start: { number }, end_: { number }, m: any, lightning: number)
	lazy("cl_parse").CL_NewBeam(ent, start, end_, m, lightning)
end

-- #428 void(entity own, vector start, vector end) te_lightning1 (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_lightning1 L2242-2249 @xonotic-v0.8.6
function CL.VM_CL_te_lightning1(prog: any)
	SAFEPARMCOUNT(prog, 3, "VM_CL_te_lightning1")
	local start, end_ = G_VECTOR(prog, OFS_PARM1), G_VECTOR(prog, OFS_PARM2)
	CL_NewBeam(G_INT(prog, OFS_PARM0), start, end_, client.cl.model_bolt, 1)
end

-- #429 void(entity own, vector start, vector end) te_lightning2 (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_lightning2 L2252-2259 @xonotic-v0.8.6
function CL.VM_CL_te_lightning2(prog: any)
	SAFEPARMCOUNT(prog, 3, "VM_CL_te_lightning2")
	local start, end_ = G_VECTOR(prog, OFS_PARM1), G_VECTOR(prog, OFS_PARM2)
	CL_NewBeam(G_INT(prog, OFS_PARM0), start, end_, client.cl.model_bolt2, 1)
end

-- #430 void(entity own, vector start, vector end) te_lightning3 (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_lightning3 L2262-2269 @xonotic-v0.8.6
function CL.VM_CL_te_lightning3(prog: any)
	SAFEPARMCOUNT(prog, 3, "VM_CL_te_lightning3")
	local start, end_ = G_VECTOR(prog, OFS_PARM1), G_VECTOR(prog, OFS_PARM2)
	CL_NewBeam(G_INT(prog, OFS_PARM0), start, end_, client.cl.model_bolt3, 0)
end

-- #431 void(entity own, vector start, vector end) te_beam (DP_TE_STANDARDEFFECTBUILTINS)
-- port: clvm_cmds.c VM_CL_te_beam L2272-2279 @xonotic-v0.8.6
function CL.VM_CL_te_beam(prog: any)
	SAFEPARMCOUNT(prog, 3, "VM_CL_te_beam")
	local start, end_ = G_VECTOR(prog, OFS_PARM1), G_VECTOR(prog, OFS_PARM2)
	CL_NewBeam(G_INT(prog, OFS_PARM0), start, end_, client.cl.model_beam, 0)
end

-- #433 void(vector org) te_plasmaburn (DP_TE_PLASMABURN)
-- port: clvm_cmds.c VM_CL_te_plasmaburn L2282-2290 @xonotic-v0.8.6
function CL.VM_CL_te_plasmaburn(prog: any)
	local pos
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_te_plasmaburn")

	pos = G_VECTOR(prog, OFS_PARM0)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_PLASMABURN, 1, pos2, pos2, vec3_origin, vec3_origin, nil, 0)
end

-- #457 void(vector org, vector velocity, float howmany) te_flamejet (DP_TE_FLAMEJET)
-- port: clvm_cmds.c VM_CL_te_flamejet L2293-2303 @xonotic-v0.8.6
function CL.VM_CL_te_flamejet(prog: any)
	local pos, vel
	local pos2 = { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 3, "VM_CL_te_flamejet")
	if G_FLOAT(prog, OFS_PARM2) < 1 then
		return
	end
	pos = G_VECTOR(prog, OFS_PARM0)
	vel = G_VECTOR(prog, OFS_PARM1)
	CL_FindNonSolidLocation(pos, pos2, 4)
	CL_ParticleEffect(EFFECT_TE_FLAMEJET, G_FLOAT(prog, OFS_PARM2), pos2, pos2, vel, vel, nil, 0)
end

-- model_alias.c (engine/model_alias.luau)
local function Mod_Alias_GetTagIndexForName(model: any, skin: number, tagname: string): number
	return lazy("model_alias").Mod_Alias_GetTagIndexForName(model, skin, tagname)
end

-- #443 void(entity e, entity tagentity, string tagname) setattachment
-- port: clvm_cmds.c VM_CL_setattachment L2307-2352 @xonotic-v0.8.6
-- ((int)skin passed to the unsigned int parameter; tagentity is never NULL)
function CL.VM_CL_setattachment(prog: any)
	local e
	local tagentity
	local tagname
	local modelindex
	local tagindex
	local model
	SAFEPARMCOUNT(prog, 3, "VM_CL_setattachment")

	e = G_INT(prog, OFS_PARM0)
	tagentity = G_INT(prog, OFS_PARM1)
	tagname = G_STRING(prog, OFS_PARM2)

	if e == 0 then
		VM_Warning(prog, "setattachment: can not modify world entity\n")
		return
	end
	if prog.ed_free[e] then
		VM_Warning(prog, "setattachment: can not modify free entity\n")
		return
	end

	tagindex = 0
	if tagentity ~= 0 and tagname ~= "" then
		modelindex = toint(EF(prog, tagentity, "modelindex"))
		model = CL_GetModelByIndex(modelindex)
		if model then
			tagindex = Mod_Alias_GetTagIndexForName(model, toint(EF(prog, tagentity, "skin")) % 4294967296, tagname)
			if tagindex == 0 then
				Con_DPrintf(
					'setattachment(edict %i, edict %i, string "%s"): tried to find tag named "%s" on entity %i (model "%s") but could not find it\n',
					e,
					tagentity,
					tagname,
					tagname,
					tagentity,
					model.name
				)
			end
		else
			Con_DPrintf(
				'setattachment(edict %i, edict %i, string "%s"): tried to find tag named "%s" on entity %i but it has no model\n',
				e,
				tagentity,
				tagname,
				tagname,
				tagentity
			)
		end
	end

	SET_EI(prog, e, "tag_entity", tagentity)
	SET_EF(prog, e, "tag_index", tagindex)
end

--///////////////////////////////////////
-- DP_MD3_TAGINFO extension coded by VorteX

-- port: clvm_cmds.c CL_GetTagIndex L2357-2364 @xonotic-v0.8.6
local function CL_GetTagIndex(prog: any, e: number, tagname: string): number
	local model = CL_GetModelFromEdict(prog, e)
	if model then
		return Mod_Alias_GetTagIndexForName(model, toint(EF(prog, e, "skin")) % 4294967296, tagname)
	else
		return -1
	end
end

-- port: clvm_cmds.c CL_GetExtendedTagInfo L2366-2388 @xonotic-v0.8.6
-- (returns r, *parentindex, *tagname; tag_localmatrix written in place)
local function CL_GetExtendedTagInfo(
	prog: any,
	e: number,
	tagindex: number,
	tag_localmatrix: any
): (number, number, string?)
	local r
	local model
	local parentindex, tagname = 0, nil

	-- *tagname = NULL; *parentindex = 0;
	matrixlib.Matrix4x4_CreateIdentity(tag_localmatrix)

	model = if tagindex >= 0 then CL_GetModelFromEdict(prog, e) else nil
	if tagindex >= 0 and model and model.animscenes then
		local _, frameblend, skeleton = prvm_cmds.EdictFrameBlend(prog, e)
		local pi, tn
		r, pi, tn = lazy("model_alias").Mod_Alias_GetExtendedTagInfoForIndex(
			model,
			toint(EF(prog, e, "skin")),
			frameblend,
			skeleton,
			tagindex - 1,
			tag_localmatrix
		)
		if pi ~= nil then
			parentindex = pi
		end
		if tn ~= nil then
			tagname = tn
		end

		if r == 0 then -- success?
			parentindex += 1
		end

		return r, parentindex, tagname
	end

	return 1, parentindex, tagname
end

-- port: clvm_cmds.c CL_GetPitchSign L2390-2396 @xonotic-v0.8.6
function clvm_cmds.CL_GetPitchSign(prog: any, ent: number): number
	local model = CL_GetModelFromEdict(prog, ent)
	if model and model.type == "mod_alias" then
		return -1
	end
	return 1
end

-- port: clvm_cmds.c CL_GetEntityMatrix L2398-2426 @xonotic-v0.8.6
-- (out: a matrixlib matrix4x4_t; the Matrix4x4_CreateFromQuakeEntity parameters are doubles: the float values are
-- passed exactly, the float product rounded first)
function clvm_cmds.CL_GetEntityMatrix(prog: any, ent: number, out: any, viewmatrix: boolean)
	local scale
	local pitchsign = 1

	scale = EF(prog, ent, "scale")
	if scale == 0 then
		scale = 1.0
	end

	if viewmatrix then
		matrixlib.Matrix4x4_Copy(out, REFDEF().view.matrix)
	elseif band(toint(EF(prog, ent, "renderflags")), RF_USEAXIS) ~= 0 then
		local vf, vr, vu = GV(prog, "v_forward"), GV(prog, "v_right"), GV(prog, "v_up")
		local forward = { R(vf[1] * scale), R(vf[2] * scale), R(vf[3] * scale) }
		local left = { R(vr[1] * -scale), R(vr[2] * -scale), R(vr[3] * -scale) }
		local up = { R(vu[1] * scale), R(vu[2] * scale), R(vu[3] * scale) }
		local origin = EV(prog, ent, "origin")
		prvm_cmds.Matrix4x4_FromVectors(out, forward, left, up, origin)
	else
		pitchsign = clvm_cmds.CL_GetPitchSign(prog, ent)
		local origin, angles = EV(prog, ent, "origin"), EV(prog, ent, "angles")
		matrixlib.Matrix4x4_CreateFromQuakeEntity(
			out,
			origin[1],
			origin[2],
			origin[3],
			R(pitchsign * angles[1]),
			angles[2],
			angles[3],
			scale
		)
	end
end
local CL_GetEntityMatrix = clvm_cmds.CL_GetEntityMatrix

-- the three frame blend calls of the tag functions, on ent's priv.server data (engine/prvm_cmds.luau)
local function UpdateFrameBlend(prog: any, ent: number, model: any): (any, any)
	local framegroupblend, frameblend, skeleton = prvm_cmds.EdictFrameBlend(prog, ent)
	prvm_cmds.VM_GenerateFrameGroupBlend(prog, framegroupblend, ent)
	prvm_cmds.VM_FrameBlendFromFrameGroupBlend(frameblend, framegroupblend, model, client.cl.time)
	prvm_cmds.VM_UpdateEdictSkeleton(prog, ent, model, frameblend)
	return frameblend, skeleton
end

-- port: clvm_cmds.c CL_GetEntityLocalTagMatrix L2428-2442 @xonotic-v0.8.6
local function CL_GetEntityLocalTagMatrix(prog: any, ent: number, tagindex: number, out: any): number
	local model = if tagindex >= 0 then CL_GetModelFromEdict(prog, ent) else nil
	if tagindex >= 0 and model and model.animscenes then
		local frameblend, skeleton = UpdateFrameBlend(prog, ent, model)
		return lazy("model_alias").Mod_Alias_GetTagMatrix(model, frameblend, skeleton, tagindex, out)
	end
	matrixlib.Matrix4x4_Copy(out, matrixlib.identitymatrix)
	return 0
end

-- Warnings/errors code:
-- 0 - normal (everything all-right)
-- 1 - world entity
-- 2 - free entity
-- 3 - null or non-precached model
-- 4 - no tags with requested index
-- 5 - runaway loop at attachment chain
-- port: clvm_cmds.c CL_GetTagMatrix L2454-2539 @xonotic-v0.8.6 (shadingorigin: a vec3 table or nil = NULL)
function clvm_cmds.CL_GetTagMatrix(
	prog: any,
	out: any,
	ent: number,
	tagindex: number,
	shadingorigin: { number }?
): number
	local ret
	local attachloop
	local entitymatrix, tagmatrix, attachmatrix = matrixlib.new(), matrixlib.new(), matrixlib.new()
	local model

	matrixlib.Matrix4x4_Copy(out, matrixlib.identitymatrix) -- warnings and errors return identical matrix

	if ent == 0 then
		return 1
	end
	if prog.ed_free[ent] then
		return 2
	end

	model = CL_GetModelFromEdict(prog, ent)
	if not model then
		return 3
	end

	matrixlib.Matrix4x4_Copy(tagmatrix, matrixlib.identitymatrix)
	attachloop = 0
	while true do
		if attachloop >= 256 then
			return 5
		end
		-- apply transformation by child's tagindex on parent entity and then
		-- by parent entity itself
		ret = CL_GetEntityLocalTagMatrix(prog, ent, tagindex - 1, attachmatrix)
		if ret ~= 0 and attachloop == 0 then
			return ret
		end
		CL_GetEntityMatrix(prog, ent, entitymatrix, false)
		matrixlib.Matrix4x4_Concat(tagmatrix, attachmatrix, out)
		matrixlib.Matrix4x4_Concat(out, entitymatrix, tagmatrix)
		-- next iteration we process the parent entity
		local tag_entity = EI(prog, ent, "tag_entity")
		if tag_entity ~= 0 then
			tagindex = toint(EF(prog, ent, "tag_index"))
			ent = tag_entity -- PRVM_EDICT_NUM(PRVM_clientedictedict(ent, tag_entity))
		else
			break
		end
		attachloop += 1
	end

	-- RENDER_VIEWMODEL magic
	if band(toint(EF(prog, ent, "renderflags")), RF_VIEWMODEL) ~= 0 then
		matrixlib.Matrix4x4_Copy(tagmatrix, out)

		CL_GetEntityMatrix(prog, 0, entitymatrix, true)
		matrixlib.Matrix4x4_Concat(out, entitymatrix, tagmatrix)

		--[[
		// Cl_bob, ported from rendering code
		(the C keeps this block commented out)
		]]

		-- return the origin of the view
		if shadingorigin then
			prvm_cmds.Matrix4x4_OriginFromMatrix(REFDEF().view.matrix, shadingorigin)
		end
	else
		-- return the origin of the root entity in the chain
		if shadingorigin then
			prvm_cmds.Matrix4x4_OriginFromMatrix(out, shadingorigin)
		end
	end
	return 0
end
local CL_GetTagMatrix = clvm_cmds.CL_GetTagMatrix

-- #451 float(entity ent, string tagname) gettagindex (DP_QC_GETTAGINFO)
-- port: clvm_cmds.c VM_CL_gettagindex L2542-2574 @xonotic-v0.8.6
function CL.VM_CL_gettagindex(prog: any)
	local ent
	local tag_name
	local tag_index

	SAFEPARMCOUNT(prog, 2, "VM_CL_gettagindex")

	ent = G_INT(prog, OFS_PARM0)
	tag_name = G_STRING(prog, OFS_PARM1)
	if ent == 0 then
		VM_Warning(prog, "CL.VM_CL_gettagindex(entity #%i): can't affect world entity\n", ent)
		return
	end
	if prog.ed_free[ent] then
		VM_Warning(prog, "CL.VM_CL_gettagindex(entity #%i): can't affect free entity\n", ent)
		return
	end

	tag_index = 0
	if not CL_GetModelFromEdict(prog, ent) then
		Con_DPrintf("CL.VM_CL_gettagindex(entity #%i): null or non-precached model\n", ent)
	else
		tag_index = CL_GetTagIndex(prog, ent, tag_name)
		if tag_index == 0 then
			if cvarint("developer_extra", 0) ~= 0 then
				Con_DPrintf('CL.VM_CL_gettagindex(entity #%i): tag "%s" not found\n', ent, tag_name)
			end
		end
	end
	SET_G_FLOAT(prog, OFS_RETURN, tag_index)
end

-- #452 vector(entity ent, float tagindex) gettaginfo (DP_QC_GETTAGINFO)
-- port: clvm_cmds.c VM_CL_gettaginfo L2577-2631 @xonotic-v0.8.6
function CL.VM_CL_gettaginfo(prog: any)
	local e
	local tagindex
	local tag_matrix = matrixlib.new()
	local tag_localmatrix = matrixlib.new()
	local parentindex
	local tagname
	local returncode
	local forward, left, up, origin = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local model
	local ToVectors = lazy("svvm_cmds").Matrix4x4_ToVectors

	SAFEPARMCOUNT(prog, 2, "VM_CL_gettaginfo")

	e = G_INT(prog, OFS_PARM0)
	tagindex = toint(G_FLOAT(prog, OFS_PARM1))
	returncode = CL_GetTagMatrix(prog, tag_matrix, e, tagindex, nil)
	ToVectors(tag_matrix, forward, left, up, origin)
	SET_GV(prog, "v_forward", forward)
	SET_GV(prog, "v_right", { -left[1], -left[2], -left[3] })
	SET_GV(prog, "v_up", up)
	SET_G_VECTOR(prog, OFS_RETURN, origin)
	model = CL_GetModelFromEdict(prog, e)
	UpdateFrameBlend(prog, e, model)
	local _
	_, parentindex, tagname = CL_GetExtendedTagInfo(prog, e, tagindex, tag_localmatrix)
	ToVectors(tag_localmatrix, forward, left, up, origin)

	SET_GF(prog, "gettaginfo_parent", parentindex)
	SET_GI(prog, "gettaginfo_name", if tagname then prvm_edict.PRVM_SetTempString(prog, tagname) else 0)
	SET_GV(prog, "gettaginfo_forward", forward)
	SET_GV(prog, "gettaginfo_right", { -left[1], -left[2], -left[3] })
	SET_GV(prog, "gettaginfo_up", up)
	SET_GV(prog, "gettaginfo_offset", origin)

	if returncode == 1 then
		VM_Warning(prog, "gettagindex: can't affect world entity\n")
	elseif returncode == 2 then
		VM_Warning(prog, "gettagindex: can't affect free entity\n")
	elseif returncode == 3 then
		Con_DPrintf("CL_GetTagMatrix(entity #%i): null or non-precached model\n", e)
	elseif returncode == 4 then
		Con_DPrintf("CL_GetTagMatrix(entity #%i): model has no tag with requested index %i\n", e, tagindex)
	elseif returncode == 5 then
		Con_DPrintf("CL_GetTagMatrix(entity #%i): runaway loop at attachment chain\n", e)
	end
end

--============================================================================

--====================
-- DP_CSQC_SPAWNPARTICLE
-- a QC hook to engine's CL_NewParticle
--====================

--[[
	vmparticletheme_t (L2641-2672) is a table with the C member names; vmparticlespawner_t vmpartspawner (L2675-2684)
	is clvm_cmds.vmpartspawner { initialized, verified, themes (0-based, Mem_Alloc'd zeroed), max_themes } (the
	mempool is not needed). pt_static = 0, PBLEND_ADD = 1, PARTICLE_BILLBOARD = 0 (client.h).
]]
local pt_static, PBLEND_ADD, PARTICLE_BILLBOARD = 0, 1, 0
clvm_cmds.vmpartspawner = { initialized = false, verified = false, themes = {}, max_themes = 0 } :: any

-- a zeroed vmparticletheme_t
local function theme_New(): any
	return {
		typeindex = 0,
		initialized = false,
		blendmode = 0,
		orientation = 0,
		color1 = 0,
		color2 = 0,
		tex = 0,
		size = 0,
		sizeincrease = 0,
		alpha = 0,
		alphafade = 0,
		gravity = 0,
		bounce = 0,
		airfriction = 0,
		liquidfriction = 0,
		originjitter = 0,
		velocityjitter = 0,
		qualityreduction = false,
		lifetime = 0,
		stretch = 0,
		staincolor1 = 0,
		staincolor2 = 0,
		staintex = 0,
		stainalpha = 0,
		stainsize = 0,
		delayspawn = 0,
		delaycollision = 0,
		angle = 0,
		spin = 0,
	}
end

-- TODO: automatic max_themes grow
-- port: clvm_cmds.c VM_InitParticleSpawner L2687-2705 @xonotic-v0.8.6
local function VM_InitParticleSpawner(_prog: any, maxthemes: number)
	-- bound max themes to not be an insane value
	if maxthemes < 4 then
		maxthemes = 4
	end
	if maxthemes > 2048 then
		maxthemes = 2048
	end
	-- allocate and set up structure
	local vmpartspawner = { initialized = false, verified = false, themes = {}, max_themes = 0 } -- (re)allocate
	for i = 0, maxthemes - 1 do
		vmpartspawner.themes[i] = theme_New()
	end
	vmpartspawner.max_themes = maxthemes
	vmpartspawner.initialized = true
	vmpartspawner.verified = true
	clvm_cmds.vmpartspawner = vmpartspawner
end

-- reset particle theme to default values
-- port: clvm_cmds.c VM_ResetParticleTheme L2708-2737 @xonotic-v0.8.6
local function VM_ResetParticleTheme(theme: any)
	theme.initialized = true
	theme.typeindex = pt_static
	theme.blendmode = PBLEND_ADD
	theme.orientation = PARTICLE_BILLBOARD
	theme.color1 = 0x808080
	theme.color2 = 0xFFFFFF
	theme.tex = 63
	theme.size = 2
	theme.sizeincrease = 0
	theme.alpha = 256
	theme.alphafade = 512
	theme.gravity = 0.0
	theme.bounce = 0.0
	theme.airfriction = 1.0
	theme.liquidfriction = 4.0
	theme.originjitter = 0.0
	theme.velocityjitter = 0.0
	theme.qualityreduction = false
	theme.lifetime = 4
	theme.stretch = 1
	theme.staincolor1 = -1
	theme.staincolor2 = -1
	theme.staintex = -1
	theme.delayspawn = 0.0
	theme.delaycollision = 0.0
	theme.angle = 0.0
	theme.spin = 0.0
end

-- (x >> n) & 0xFF of an int (arithmetic shift)
local function byteof(x: number, n: number): number
	return band(bit32.arshift(x % 4294967296, n), 0xFF)
end

-- particle theme -> QC globals
-- port: clvm_cmds.c VM_CL_ParticleThemeToGlobals L2740-2771 @xonotic-v0.8.6
function CL.VM_CL_ParticleThemeToGlobals(theme: any, prog: any)
	SET_GF(prog, "particle_type", theme.typeindex)
	SET_GF(prog, "particle_blendmode", theme.blendmode)
	SET_GF(prog, "particle_orientation", theme.orientation)
	-- VorteX: int only can store 0-255, not 0-256 which means 0 - 0,99609375...
	SET_GV(prog, "particle_color1", { byteof(theme.color1, 16), byteof(theme.color1, 8), byteof(theme.color1, 0) })
	SET_GV(prog, "particle_color2", { byteof(theme.color2, 16), byteof(theme.color2, 8), byteof(theme.color2, 0) })
	SET_GF(prog, "particle_tex", theme.tex)
	SET_GF(prog, "particle_size", theme.size)
	SET_GF(prog, "particle_sizeincrease", theme.sizeincrease)
	SET_GF(prog, "particle_alpha", R(theme.alpha / 256))
	SET_GF(prog, "particle_alphafade", R(theme.alphafade / 256))
	SET_GF(prog, "particle_time", theme.lifetime)
	SET_GF(prog, "particle_gravity", theme.gravity)
	SET_GF(prog, "particle_bounce", theme.bounce)
	SET_GF(prog, "particle_airfriction", theme.airfriction)
	SET_GF(prog, "particle_liquidfriction", theme.liquidfriction)
	SET_GF(prog, "particle_originjitter", theme.originjitter)
	SET_GF(prog, "particle_velocityjitter", theme.velocityjitter)
	SET_GF(prog, "particle_qualityreduction", b2f(theme.qualityreduction))
	SET_GF(prog, "particle_stretch", theme.stretch)
	SET_GV(
		prog,
		"particle_staincolor1",
		{ byteof(theme.staincolor1, 16), byteof(theme.staincolor1, 8), byteof(theme.staincolor1, 0) }
	)
	SET_GV(
		prog,
		"particle_staincolor2",
		{ byteof(theme.staincolor2, 16), byteof(theme.staincolor2, 8), byteof(theme.staincolor2, 0) }
	)
	SET_GF(prog, "particle_staintex", theme.staintex)
	SET_GF(prog, "particle_stainalpha", R(theme.stainalpha / 256))
	SET_GF(prog, "particle_stainsize", theme.stainsize)
	SET_GF(prog, "particle_delayspawn", theme.delayspawn)
	SET_GF(prog, "particle_delaycollision", theme.delaycollision)
	SET_GF(prog, "particle_angle", theme.angle)
	SET_GF(prog, "particle_spin", theme.spin)
end

-- ((int)v[0] << 16) + ((int)v[1] << 8) + (int)v[2] (int arithmetic) / the * 65536 + * 256 + form: the same value
local function packcolor(v: { number }): number
	return toint32(toint(v[1]) * 65536 + toint(v[2]) * 256 + toint(v[3]))
end

-- QC globals ->  particle theme
-- port: clvm_cmds.c VM_CL_ParticleThemeFromGlobals L2774-2804 @xonotic-v0.8.6
function CL.VM_CL_ParticleThemeFromGlobals(theme: any, prog: any)
	theme.typeindex = band(toint(GF(prog, "particle_type")), 0xFFFF) -- (unsigned short)
	theme.blendmode = toint(GF(prog, "particle_blendmode"))
	theme.orientation = toint(GF(prog, "particle_orientation"))
	theme.color1 = packcolor(GV(prog, "particle_color1"))
	theme.color2 = packcolor(GV(prog, "particle_color2"))
	theme.tex = toint(GF(prog, "particle_tex"))
	theme.size = GF(prog, "particle_size")
	theme.sizeincrease = GF(prog, "particle_sizeincrease")
	theme.alpha = R(GF(prog, "particle_alpha") * 256)
	theme.alphafade = R(GF(prog, "particle_alphafade") * 256)
	theme.lifetime = GF(prog, "particle_time")
	theme.gravity = GF(prog, "particle_gravity")
	theme.bounce = GF(prog, "particle_bounce")
	theme.airfriction = GF(prog, "particle_airfriction")
	theme.liquidfriction = GF(prog, "particle_liquidfriction")
	theme.originjitter = GF(prog, "particle_originjitter")
	theme.velocityjitter = GF(prog, "particle_velocityjitter")
	theme.qualityreduction = GF(prog, "particle_qualityreduction") ~= 0
	theme.stretch = GF(prog, "particle_stretch")
	theme.staincolor1 = packcolor(GV(prog, "particle_staincolor1"))
	theme.staincolor2 = packcolor(GV(prog, "particle_staincolor2"))
	theme.staintex = toint(GF(prog, "particle_staintex"))
	theme.stainalpha = R(GF(prog, "particle_stainalpha") * 256)
	theme.stainsize = GF(prog, "particle_stainsize")
	theme.delayspawn = GF(prog, "particle_delayspawn")
	theme.delaycollision = GF(prog, "particle_delaycollision")
	theme.angle = GF(prog, "particle_angle")
	theme.spin = GF(prog, "particle_spin")
end

-- init particle spawner interface
-- # float(float max_themes) initparticlespawner
-- port: clvm_cmds.c VM_CL_InitParticleSpawner L2808-2815 @xonotic-v0.8.6
function CL.VM_CL_InitParticleSpawner(prog: any)
	SAFEPARMCOUNTRANGE(prog, 0, 1, "VM_CL_InitParticleSpawner")
	VM_InitParticleSpawner(prog, toint(G_FLOAT(prog, OFS_PARM0)))
	local vmpartspawner = clvm_cmds.vmpartspawner
	vmpartspawner.themes[0].initialized = true
	VM_ResetParticleTheme(vmpartspawner.themes[0])
	SET_G_FLOAT(prog, OFS_RETURN, if vmpartspawner.verified == true then 1 else 0)
end

-- void() resetparticle
-- port: clvm_cmds.c VM_CL_ResetParticle L2818-2827 @xonotic-v0.8.6
function CL.VM_CL_ResetParticle(prog: any)
	SAFEPARMCOUNT(prog, 0, "VM_CL_ResetParticle")
	local vmpartspawner = clvm_cmds.vmpartspawner
	if vmpartspawner.verified == false then
		VM_Warning(prog, "VM_CL_ResetParticle: particle spawner not initialized\n")
		return
	end
	CL.VM_CL_ParticleThemeToGlobals(vmpartspawner.themes[0], prog)
end

-- void(float themenum) particletheme
-- port: clvm_cmds.c VM_CL_ParticleTheme L2830-2855 @xonotic-v0.8.6
function CL.VM_CL_ParticleTheme(prog: any)
	local themenum
	local vmpartspawner = clvm_cmds.vmpartspawner

	SAFEPARMCOUNT(prog, 1, "VM_CL_ParticleTheme")
	if vmpartspawner.verified == false then
		VM_Warning(prog, "VM_CL_ParticleTheme: particle spawner not initialized\n")
		return
	end
	themenum = toint(G_FLOAT(prog, OFS_PARM0))
	if themenum < 0 or themenum >= vmpartspawner.max_themes then
		VM_Warning(prog, "VM_CL_ParticleTheme: bad theme number %i\n", themenum)
		CL.VM_CL_ParticleThemeToGlobals(vmpartspawner.themes[0], prog)
		return
	end
	if vmpartspawner.themes[themenum].initialized == false then
		VM_Warning(prog, "VM_CL_ParticleTheme: theme #%i not exists\n", themenum)
		CL.VM_CL_ParticleThemeToGlobals(vmpartspawner.themes[0], prog)
		return
	end
	-- load particle theme into globals
	CL.VM_CL_ParticleThemeToGlobals(vmpartspawner.themes[themenum], prog)
end

-- float() saveparticletheme
-- void(float themenum) updateparticletheme
-- port: clvm_cmds.c VM_CL_ParticleThemeSave L2859-2898 @xonotic-v0.8.6
function CL.VM_CL_ParticleThemeSave(prog: any)
	local themenum
	local vmpartspawner = clvm_cmds.vmpartspawner

	SAFEPARMCOUNTRANGE(prog, 0, 1, "VM_CL_ParticleThemeSave")
	if vmpartspawner.verified == false then
		VM_Warning(prog, "VM_CL_ParticleThemeSave: particle spawner not initialized\n")
		return
	end
	-- allocate new theme, save it and return
	if prog.argc < 1 then
		themenum = 0
		while themenum < vmpartspawner.max_themes do
			if vmpartspawner.themes[themenum].initialized == false then
				break
			end
			themenum += 1
		end
		if themenum >= vmpartspawner.max_themes then
			if vmpartspawner.max_themes == 2048 then
				VM_Warning(prog, "VM_CL_ParticleThemeSave: no free theme slots\n")
			else
				VM_Warning(
					prog,
					"VM_CL_ParticleThemeSave: no free theme slots, try initparticlespawner() with highter max_themes\n"
				)
			end
			SET_G_FLOAT(prog, OFS_RETURN, -1)
			return
		end
		vmpartspawner.themes[themenum].initialized = true
		CL.VM_CL_ParticleThemeFromGlobals(vmpartspawner.themes[themenum], prog)
		SET_G_FLOAT(prog, OFS_RETURN, themenum)
		return
	end
	-- update existing theme
	themenum = toint(G_FLOAT(prog, OFS_PARM0))
	if themenum < 0 or themenum >= vmpartspawner.max_themes then
		VM_Warning(prog, "VM_CL_ParticleThemeSave: bad theme number %i\n", themenum)
		return
	end
	vmpartspawner.themes[themenum].initialized = true
	CL.VM_CL_ParticleThemeFromGlobals(vmpartspawner.themes[themenum], prog)
end

-- void(float themenum) freeparticletheme
-- port: clvm_cmds.c VM_CL_ParticleThemeFree L2901-2927 @xonotic-v0.8.6
function CL.VM_CL_ParticleThemeFree(prog: any)
	local themenum
	local vmpartspawner = clvm_cmds.vmpartspawner

	SAFEPARMCOUNT(prog, 1, "VM_CL_ParticleThemeFree")
	if vmpartspawner.verified == false then
		VM_Warning(prog, "VM_CL_ParticleThemeFree: particle spawner not initialized\n")
		return
	end
	themenum = toint(G_FLOAT(prog, OFS_PARM0))
	-- check parms
	if themenum <= 0 or themenum >= vmpartspawner.max_themes then
		VM_Warning(prog, "VM_CL_ParticleThemeFree: bad theme number %i\n", themenum)
		return
	end
	if vmpartspawner.themes[themenum].initialized == false then
		VM_Warning(prog, "VM_CL_ParticleThemeFree: theme #%i already freed\n", themenum)
		CL.VM_CL_ParticleThemeToGlobals(vmpartspawner.themes[0], prog)
		return
	end
	-- free theme
	VM_ResetParticleTheme(vmpartspawner.themes[themenum])
	vmpartspawner.themes[themenum].initialized = false
end

-- CL_NewParticle (cl_particles.c, a hook: nil = no particle could be made, NULL) with the particle_* globals
local function newparticle_globals(prog: any, org: { number }, dir: { number }): any
	local _, part = hook(
		"CL_NewParticle",
		org,
		band(toint(GF(prog, "particle_type")), 0xFFFF),
		packcolor(GV(prog, "particle_color1")),
		packcolor(GV(prog, "particle_color2")),
		toint(GF(prog, "particle_tex")),
		GF(prog, "particle_size"),
		GF(prog, "particle_sizeincrease"),
		R(GF(prog, "particle_alpha") * 256),
		R(GF(prog, "particle_alphafade") * 256),
		GF(prog, "particle_gravity"),
		GF(prog, "particle_bounce"),
		org[1],
		org[2],
		org[3],
		dir[1],
		dir[2],
		dir[3],
		GF(prog, "particle_airfriction"),
		GF(prog, "particle_liquidfriction"),
		GF(prog, "particle_originjitter"),
		GF(prog, "particle_velocityjitter"),
		GF(prog, "particle_qualityreduction") ~= 0,
		GF(prog, "particle_time"),
		GF(prog, "particle_stretch"),
		toint(GF(prog, "particle_blendmode")),
		toint(GF(prog, "particle_orientation")),
		packcolor(GV(prog, "particle_staincolor1")),
		packcolor(GV(prog, "particle_staincolor2")),
		toint(GF(prog, "particle_staintex")),
		R(GF(prog, "particle_stainalpha") * 256),
		GF(prog, "particle_stainsize"),
		GF(prog, "particle_angle"),
		GF(prog, "particle_spin"),
		nil
	)
	return part
end
local function newparticle_theme(theme: any, org: { number }, dir: { number }): any
	local _, part = hook(
		"CL_NewParticle",
		org,
		theme.typeindex,
		theme.color1,
		theme.color2,
		theme.tex,
		theme.size,
		theme.sizeincrease,
		theme.alpha,
		theme.alphafade,
		theme.gravity,
		theme.bounce,
		org[1],
		org[2],
		org[3],
		dir[1],
		dir[2],
		dir[3],
		theme.airfriction,
		theme.liquidfriction,
		theme.originjitter,
		theme.velocityjitter,
		theme.qualityreduction,
		theme.lifetime,
		theme.stretch,
		theme.blendmode,
		theme.orientation,
		theme.staincolor1,
		theme.staincolor2,
		theme.staintex,
		theme.stainalpha,
		theme.stainsize,
		theme.angle,
		theme.spin,
		nil
	)
	return part
end

-- float(vector org, vector dir, [float theme]) particle
-- returns 0 if failed, 1 if succesful
-- port: clvm_cmds.c VM_CL_SpawnParticle L2931-3049 @xonotic-v0.8.6
function CL.VM_CL_SpawnParticle(prog: any)
	local org, dir
	local theme
	local part
	local themenum
	local vmpartspawner = clvm_cmds.vmpartspawner

	SAFEPARMCOUNTRANGE(prog, 2, 3, "VM_CL_SpawnParticle2")
	if vmpartspawner.verified == false then
		VM_Warning(prog, "VM_CL_SpawnParticle: particle spawner not initialized\n")
		SET_G_FLOAT(prog, OFS_RETURN, 0)
		return
	end
	org = G_VECTOR(prog, OFS_PARM0)
	dir = G_VECTOR(prog, OFS_PARM1)

	if prog.argc < 3 then -- global-set particle
		part = newparticle_globals(prog, org, dir)
		if not part then
			SET_G_FLOAT(prog, OFS_RETURN, 0)
			return
		end
		if GF(prog, "particle_delayspawn") ~= 0 then
			part.delayedspawn = client.cl.time + GF(prog, "particle_delayspawn")
		end
		--if (PRVM_clientglobalfloat(particle_delaycollision))
		--	part->delayedcollisions = cl.time + PRVM_clientglobalfloat(particle_delaycollision);
	else -- quick themed particle
		themenum = toint(G_FLOAT(prog, OFS_PARM2))
		if themenum <= 0 or themenum >= vmpartspawner.max_themes then
			VM_Warning(prog, "VM_CL_SpawnParticle: bad theme number %i\n", themenum)
			SET_G_FLOAT(prog, OFS_RETURN, 0)
			return
		end
		theme = vmpartspawner.themes[themenum]
		part = newparticle_theme(theme, org, dir)
		if not part then
			SET_G_FLOAT(prog, OFS_RETURN, 0)
			return
		end
		if theme.delayspawn ~= 0 then
			part.delayedspawn = client.cl.time + theme.delayspawn
		end
		--if (theme->delaycollision)
		--	part->delayedcollisions = cl.time + theme->delaycollision;
	end
	SET_G_FLOAT(prog, OFS_RETURN, 1)
end

-- float(vector org, vector dir, float spawndelay, float collisiondelay, [float theme]) delayedparticle
-- returns 0 if failed, 1 if success
-- port: clvm_cmds.c VM_CL_SpawnParticleDelayed L3053-3157 @xonotic-v0.8.6 (engine quirk kept: returns 0 on success too)
function CL.VM_CL_SpawnParticleDelayed(prog: any)
	local org, dir
	local theme
	local part
	local themenum
	local vmpartspawner = clvm_cmds.vmpartspawner

	SAFEPARMCOUNTRANGE(prog, 4, 5, "VM_CL_SpawnParticle2")
	if vmpartspawner.verified == false then
		VM_Warning(prog, "VM_CL_SpawnParticle: particle spawner not initialized\n")
		SET_G_FLOAT(prog, OFS_RETURN, 0)
		return
	end
	org = G_VECTOR(prog, OFS_PARM0)
	dir = G_VECTOR(prog, OFS_PARM1)
	if prog.argc < 5 then -- global-set particle
		part = newparticle_globals(prog, org, dir)
	else -- themed particle
		themenum = toint(G_FLOAT(prog, OFS_PARM4))
		if themenum <= 0 or themenum >= vmpartspawner.max_themes then
			VM_Warning(prog, "VM_CL_SpawnParticle: bad theme number %i\n", themenum)
			SET_G_FLOAT(prog, OFS_RETURN, 0)
			return
		end
		theme = vmpartspawner.themes[themenum]
		part = newparticle_theme(theme, org, dir)
	end
	if not part then
		SET_G_FLOAT(prog, OFS_RETURN, 0)
		return
	end
	part.delayedspawn = client.cl.time + G_FLOAT(prog, OFS_PARM2)
	--part->delayedcollisions = cl.time + PRVM_G_FLOAT(OFS_PARM3);
	SET_G_FLOAT(prog, OFS_RETURN, 0)
end

--====================
--CSQC engine entities query
--====================

-- float(float entitynum, float whatfld) getentity;
-- vector(float entitynum, float whatfld) getentityvec;
-- querying engine-drawn entity
-- VorteX: currently it's only tested with whatfld = 1..7
-- port: clvm_cmds.c VM_CL_GetEntity L3167-3247 @xonotic-v0.8.6
-- (render.matrix nil = the zeroed matrix of the Mem_Alloc'd entity; the render members the port does not have yet
-- are zero)
function CL.VM_CL_GetEntity(prog: any)
	local entnum, fieldnum
	local forward, left, up, org = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local cl = client.cl
	SAFEPARMCOUNT(prog, 2, "VM_CL_GetEntityVec")

	entnum = toint(G_FLOAT(prog, OFS_PARM0))
	if entnum < 0 or entnum >= cl.num_entities then
		SET_G_FLOAT(prog, OFS_RETURN, 0)
		return
	end
	fieldnum = toint(G_FLOAT(prog, OFS_PARM1))
	local render = cl.entities[entnum].render
	local matrix = render.matrix or matrixlib.new()
	local function v3(v: { number }?): { number }
		return if v then v else { 0, 0, 0 }
	end
	local ToVectors = lazy("svvm_cmds").Matrix4x4_ToVectors
	if fieldnum == 0 then -- active state
		local a = cl.entities_active[entnum]
		SET_G_FLOAT(prog, OFS_RETURN, if a == true then 1 elseif type(a) == "number" then a else 0)
	elseif fieldnum == 1 then -- origin
		prvm_cmds.Matrix4x4_OriginFromMatrix(matrix, org)
		SET_G_VECTOR(prog, OFS_RETURN, org)
	elseif fieldnum == 2 then -- forward
		ToVectors(matrix, forward, left, up, org)
		SET_G_VECTOR(prog, OFS_RETURN, forward)
	elseif fieldnum == 3 then -- right
		ToVectors(matrix, forward, left, up, org)
		SET_G_VECTOR(prog, OFS_RETURN, { -left[1], -left[2], -left[3] })
	elseif fieldnum == 4 then -- up
		ToVectors(matrix, forward, left, up, org)
		SET_G_VECTOR(prog, OFS_RETURN, up)
	elseif fieldnum == 5 then -- scale
		SET_G_FLOAT(prog, OFS_RETURN, prvm_cmds.Matrix4x4_ScaleFromMatrix(matrix))
	elseif fieldnum == 6 then -- origin + v_forward, v_right, v_up
		ToVectors(matrix, forward, left, up, org)
		SET_GV(prog, "v_forward", forward)
		SET_GV(prog, "v_right", { -left[1], -left[2], -left[3] })
		SET_GV(prog, "v_up", up)
		SET_G_VECTOR(prog, OFS_RETURN, org)
	elseif fieldnum == 7 then -- alpha
		SET_G_FLOAT(prog, OFS_RETURN, render.alpha)
	elseif fieldnum == 8 then -- colormor
		SET_G_VECTOR(prog, OFS_RETURN, v3(render.colormod))
	elseif fieldnum == 9 then -- pants colormod
		SET_G_VECTOR(prog, OFS_RETURN, v3(render.colormap_pantscolor))
	elseif fieldnum == 10 then -- shirt colormod
		SET_G_VECTOR(prog, OFS_RETURN, v3(render.colormap_shirtcolor))
	elseif fieldnum == 11 then -- skinnum
		SET_G_FLOAT(prog, OFS_RETURN, render.skinnum)
	elseif fieldnum == 12 then -- mins
		SET_G_VECTOR(prog, OFS_RETURN, v3(render.mins))
	elseif fieldnum == 13 then -- maxs
		SET_G_VECTOR(prog, OFS_RETURN, v3(render.maxs))
	elseif fieldnum == 14 then -- absmin
		prvm_cmds.Matrix4x4_OriginFromMatrix(matrix, org)
		local mn = v3(render.mins)
		SET_G_VECTOR(prog, OFS_RETURN, { R(mn[1] + org[1]), R(mn[2] + org[2]), R(mn[3] + org[3]) })
	elseif fieldnum == 15 then -- absmax
		prvm_cmds.Matrix4x4_OriginFromMatrix(matrix, org)
		local mx = v3(render.maxs)
		SET_G_VECTOR(prog, OFS_RETURN, { R(mx[1] + org[1]), R(mx[2] + org[2]), R(mx[3] + org[3]) })
	elseif fieldnum == 16 then -- light
		local a, d = v3(render.render_modellight_ambient), v3(render.render_modellight_diffuse)
		SET_G_VECTOR(prog, OFS_RETURN, { R(a[1] + 0.5 * d[1]), R(a[2] + 0.5 * d[2]), R(a[3] + 0.5 * d[3]) })
	else
		SET_G_FLOAT(prog, OFS_RETURN, 0)
	end
end

--====================
--QC POLYGON functions
--====================

--#304 void() renderscene (EXT_CSQC)
-- moved that here to reset the polygons,
-- resetting them earlier causes R_Mesh_Draw to be called with numvertices = 0
-- --blub
-- port: clvm_cmds.c VM_CL_R_RenderScene L3257-3287 @xonotic-v0.8.6
-- (CL_UpdateViewEntities / CL_UpdateEntityShading are cl_main.c, R_RenderView the renderer: hooks that read
-- clvm_cmds.r_refdef())
function CL.VM_CL_R_RenderScene(prog: any)
	local refdef = REFDEF()
	SAFEPARMCOUNT(prog, 0, "VM_CL_R_RenderScene")
	local polys = prog.vmpolygons

	-- update the views
	if refdef.view.ismain then
		-- set the main view
		view_Copy(MAINVIEW(), refdef.view)

		-- clear the flags so no other view becomes "main" unless CSQC sets VF_MAINVIEW
		refdef.view.ismain = false
		ORIGVIEW().ismain = false
	end

	-- we need to update any RENDER_VIEWMODEL entities at this point because
	-- csqc supplies its own view matrix
	clmainfn("CL_UpdateViewEntities")
	clmainfn("CL_UpdateEntityShading")

	-- now draw stuff!
	hook("R_RenderView")

	if polys then
		polys.num_vertices = 0
		polys.num_triangles = 0
	end

	-- (callprofile fixing hack not ported)
end

--[[
	vmpolygons_t (progsvm.h L121-155) is prog.vmpolygons: { initialized, max_vertices, max_triangles, num_vertices,
	num_triangles, data_vertex3f / data_color4f / data_texcoord2f (flat 0-based float arrays: vertex i at
	[3i .. 3i+2] etc.), data_triangles (0-based { texture, drawflag, hasalpha, elements = { e0, e1, e2 } }),
	data_sortedelement3s, begin_active, begin_draw2d, begin_texture, begin_drawflag, begin_vertices,
	begin_texture_hasalpha, begin_vertex / begin_color / begin_texcoord (0-based { x, y, z } / { r, g, b, a } /
	{ s, t }) }. nil = the zeroed member of the prog. r_texture_white is the string "r_texture_white" (the
	renderer's texture). The mempool is not needed.
]]
-- port: clvm_cmds.c VM_ResizePolygons L3289-3323 @xonotic-v0.8.6
-- (the arrays keep their contents: the memcpy of the used part into the new arrays)
local function VM_ResizePolygons(polys: any)
	polys.max_vertices = if polys.max_triangles * 3 < 65536 then polys.max_triangles * 3 else 65536 -- min()
	polys.data_vertex3f = polys.data_vertex3f or {}
	polys.data_color4f = polys.data_color4f or {}
	polys.data_texcoord2f = polys.data_texcoord2f or {}
	polys.data_triangles = polys.data_triangles or {}
	polys.data_sortedelement3s = polys.data_sortedelement3s or {}
end

-- port: clvm_cmds.c VM_InitPolygons L3325-3332 @xonotic-v0.8.6
local function VM_InitPolygons(polys: any)
	table.clear(polys) -- memset(polys, 0, sizeof(*polys))
	polys.num_vertices, polys.num_triangles = 0, 0
	polys.begin_active, polys.begin_draw2d = false, 0
	polys.begin_vertices, polys.begin_drawflag = 0, 0
	polys.begin_texture_hasalpha = false
	polys.begin_vertex, polys.begin_color, polys.begin_texcoord = {}, {}, {}
	polys.max_triangles = 1024
	VM_ResizePolygons(polys)
	polys.initialized = true
end

-- the vmpolygons_t of prog (zeroed on first use)
local function vmpolygons(prog: any): any
	local polys = prog.vmpolygons
	if not polys then
		polys = { initialized = false, begin_active = false, num_vertices = 0, num_triangles = 0 }
		prog.vmpolygons = polys
	end
	return polys
end

-- port: clvm_cmds.c VMPolygons_Store L3364-3421 @xonotic-v0.8.6
local function VMPolygons_Store(polys: any)
	local hasalpha

	-- detect if we have alpha
	hasalpha = polys.begin_texture_hasalpha
	local i = 0
	while not hasalpha and i < polys.begin_vertices do
		if polys.begin_color[i][4] < 1 then
			hasalpha = true
		end
		i += 1
	end

	if polys.begin_draw2d ~= 0 then
		-- draw the polygon as 2D immediately
		local mesh = {
			texture = polys.begin_texture,
			num_vertices = polys.begin_vertices,
			num_triangles = polys.begin_vertices - 2,
			-- (polygonelement3i / 3s of polygon.c: the triangle fan 0, i+1, i+2)
			data_vertex3f = polys.begin_vertex,
			data_color4f = polys.begin_color,
			data_texcoord2f = polys.begin_texcoord,
		}
		hook("DrawQ_Mesh", mesh, polys.begin_drawflag, hasalpha)
	else
		-- queue the polygon as 3D for sorted transparent rendering later
		if polys.max_triangles < polys.num_triangles + polys.begin_vertices - 2 then
			while polys.max_triangles < polys.num_triangles + polys.begin_vertices - 2 do
				polys.max_triangles *= 2
			end
			VM_ResizePolygons(polys)
		end
		if polys.num_vertices + polys.begin_vertices <= polys.max_vertices then
			-- needle in a haystack!
			-- polys->num_vertices was used for copying where we actually want to copy begin_vertices
			-- that also caused it to not render the first polygon that is added
			-- --blub
			local nv = polys.num_vertices
			for k = 0, polys.begin_vertices - 1 do
				local v, c, t = polys.begin_vertex[k], polys.begin_color[k], polys.begin_texcoord[k]
				local o = nv + k
				polys.data_vertex3f[3 * o], polys.data_vertex3f[3 * o + 1], polys.data_vertex3f[3 * o + 2] =
					v[1], v[2], v[3]
				polys.data_color4f[4 * o], polys.data_color4f[4 * o + 1] = c[1], c[2]
				polys.data_color4f[4 * o + 2], polys.data_color4f[4 * o + 3] = c[3], c[4]
				polys.data_texcoord2f[2 * o], polys.data_texcoord2f[2 * o + 1] = t[1], t[2]
			end
			for k = 0, polys.begin_vertices - 3 do
				polys.data_triangles[polys.num_triangles] = {
					texture = polys.begin_texture,
					drawflag = polys.begin_drawflag,
					-- (unsigned short elements)
					elements = { band(nv, 0xFFFF), band(nv + k + 1, 0xFFFF), band(nv + k + 2, 0xFFFF) },
					hasalpha = hasalpha,
				}
				polys.num_triangles += 1
			end
			polys.num_vertices += polys.begin_vertices
		end
	end
	polys.begin_active = false
end

-- TODO: move this into the client code and clean-up everything else, too! [1/6/2008 Black]
-- LordHavoc: agreed, this is a mess
-- port: clvm_cmds.c VM_CL_AddPolygonsToMeshQueue L3425-3446 @xonotic-v0.8.6
-- (the renderer calls it; VM_DrawPolygonCallback, the R_MeshQueue callback, is the renderer's: the hook gets the
-- name "VM_DrawPolygonCallback")
function clvm_cmds.VM_CL_AddPolygonsToMeshQueue(prog: any)
	local center
	-- only add polygons of the currently active prog to the queue - if there is none, we're done
	if not prog then
		return
	end
	local polys = vmpolygons(prog)

	if polys.num_triangles == 0 then
		return
	end

	local third = R(1.0 / 3.0)
	local v = polys.data_vertex3f
	for i = 0, polys.num_triangles - 1 do
		local e = polys.data_triangles[i].elements
		local a, b, c = 3 * e[1], 3 * e[2], 3 * e[3]
		-- VectorMAMAM(1.0f / 3.0f, v0, 1.0f / 3.0f, v1, 1.0f / 3.0f, v2, center)
		center = {
			R(R(R(third * v[a]) + R(third * v[b])) + R(third * v[c])),
			R(R(R(third * v[a + 1]) + R(third * v[b + 1])) + R(third * v[c + 1])),
			R(R(R(third * v[a + 2]) + R(third * v[b + 2])) + R(third * v[c + 2])),
		}
		hook("R_MeshQueue_AddTransparent", TRANSPARENTSORT_DISTANCE, center, "VM_DrawPolygonCallback", polys, i, nil)
	end

	--[[polys->num_triangles = 0; // now done after rendering the scene,
	  polys->num_vertices = 0;  // otherwise it's not rendered at all and prints an error message --blub ]]
end

--void(string texturename, float flag[, float is2d]) R_BeginPolygon
-- port: clvm_cmds.c VM_CL_R_PolygonBegin L3449-3497 @xonotic-v0.8.6
-- (the skin frame functions are the renderer's hooks: without them no skin frame is found, the texture is
-- r_texture_white)
function CL.VM_CL_R_PolygonBegin(prog: any)
	local picname
	local sf
	local polys = vmpolygons(prog)
	local tf

	-- TODO instead of using skinframes here (which provides the benefit of
	-- better management of flags, and is more suited for 3D rendering), what
	-- about supporting Q3 shaders?

	SAFEPARMCOUNTRANGE(prog, 2, 3, "VM_CL_R_PolygonBegin")

	if not polys.initialized then
		VM_InitPolygons(polys)
	end
	if polys.begin_active then
		VM_Warning(prog, "VM_CL_R_PolygonBegin: called twice without VM_CL_R_PolygonBegin after first\n")
		return
	end
	picname = G_STRING(prog, OFS_PARM0)

	sf = nil
	if picname ~= "" then
		tf = TEXF_ALPHA
		if band(toint(G_FLOAT(prog, OFS_PARM1)), DRAWFLAG_MIPMAP) ~= 0 then
			tf = bor(tf, TEXF_MIPMAP)
		end

		repeat
			local _
			_, sf = hook("R_SkinFrame_FindNextByName", sf, picname)
		until not (sf and sf.textureflags ~= tf)

		if not sf or not sf.base then
			local _
			_, sf = hook("R_SkinFrame_LoadExternal", picname, tf, true)
		end

		if sf then
			hook("R_SkinFrame_MarkUsed", sf)
		end
	end

	polys.begin_texture = if sf and sf.base then sf.base else "r_texture_white"
	polys.begin_texture_hasalpha = if sf and sf.base then sf.hasalpha else false
	polys.begin_drawflag = band(toint(G_FLOAT(prog, OFS_PARM1)), DRAWFLAG_MASK)
	polys.begin_vertices = 0
	polys.begin_active = true
	polys.begin_draw2d = if prog.argc >= 3 then toint(G_FLOAT(prog, OFS_PARM2)) else REFDEF().draw2dstage
end

--void(vector org, vector texcoords, vector rgb, float alpha) R_PolygonVertex
-- port: clvm_cmds.c VM_CL_R_PolygonVertex L3500-3528 @xonotic-v0.8.6
function CL.VM_CL_R_PolygonVertex(prog: any)
	local polys = vmpolygons(prog)

	SAFEPARMCOUNT(prog, 4, "VM_CL_R_PolygonVertex")

	if not polys.begin_active then
		VM_Warning(prog, "VM_CL_R_PolygonVertex: VM_CL_R_PolygonBegin wasn't called\n")
		return
	end

	if polys.begin_vertices >= VMPOLYGONS_MAXPOINTS then
		VM_Warning(prog, "VM_CL_R_PolygonVertex: may have %i vertices max\n", VMPOLYGONS_MAXPOINTS)
		return
	end

	local n = polys.begin_vertices
	local p0, p1, p2 = G_VECTOR(prog, OFS_PARM0), G_VECTOR(prog, OFS_PARM1), G_VECTOR(prog, OFS_PARM2)
	polys.begin_vertex[n] = { p0[1], p0[2], p0[3] }
	polys.begin_texcoord[n] = { p1[1], p1[2] }
	polys.begin_color[n] = { p2[1], p2[2], p2[3], G_FLOAT(prog, OFS_PARM3) }
	polys.begin_vertices += 1
end

--void() R_EndPolygon
-- port: clvm_cmds.c VM_CL_R_PolygonEnd L3531-3546 @xonotic-v0.8.6
function CL.VM_CL_R_PolygonEnd(prog: any)
	local polys = vmpolygons(prog)

	SAFEPARMCOUNT(prog, 0, "VM_CL_R_PolygonEnd")
	if not polys.begin_active then
		VM_Warning(prog, "VM_CL_R_PolygonEnd: VM_CL_R_PolygonBegin wasn't called\n")
		return
	end
	polys.begin_active = false
	if polys.begin_vertices >= 3 then
		VMPolygons_Store(polys)
	else
		VM_Warning(prog, "VM_CL_R_PolygonEnd: %i vertices isn't a good choice\n", polys.begin_vertices)
	end
end

--[[
=============
CL_CheckBottom

Returns false if any part of the bottom of the entity is off an edge that
is not a staircase.

=============
]]
-- port: clvm_cmds.c CL_CheckBottom L3557-3615 @xonotic-v0.8.6
local function CL_CheckBottom(prog: any, ent: number): boolean
	local mins, maxs, start, stop
	local trace
	local mid, bottom

	local origin, emins, emaxs = EV(prog, ent, "origin"), EV(prog, ent, "mins"), EV(prog, ent, "maxs")
	mins = { R(origin[1] + emins[1]), R(origin[2] + emins[2]), R(origin[3] + emins[3]) }
	maxs = { R(origin[1] + emaxs[1]), R(origin[2] + emaxs[2]), R(origin[3] + emaxs[3]) }

	-- if all of the points under the corners are solid world, don't bother
	-- with the tougher checks
	-- the corners must be within 16 of the midpoint
	start = { 0, 0, R(mins[3] - 1) }
	local realcheck = false
	for x = 0, 1 do
		for y = 0, 1 do
			start[1] = if x ~= 0 then maxs[1] else mins[1]
			start[2] = if y ~= 0 then maxs[2] else mins[2]
			if band(CL_PointSuperContents(prog, start), bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY)) == 0 then
				realcheck = true -- goto realcheck
				break
			end
		end
		if realcheck then
			break
		end
	end

	if not realcheck then
		return true -- we got out easy
	end

	-- realcheck:
	--
	-- check it for real...
	--
	start[3] = mins[3]

	-- the midpoint must be within 16 of the bottom
	local stepheight = cvarval("sv_stepheight", 18)
	local extend = collision.cv.collision_extendmovelength.value
	stop = { 0, 0, 0 }
	start[1] = R(R(mins[1] + maxs[1]) * 0.5)
	stop[1] = start[1]
	start[2] = R(R(mins[2] + maxs[2]) * 0.5)
	stop[2] = start[2]
	stop[3] = R(start[3] - R(2 * stepheight))
	trace = CL_TraceLine(
		prog,
		start,
		stop,
		MOVE_NOMONSTERS,
		ent,
		CL_GenericHitSuperContentsMask(prog, ent),
		0,
		0,
		extend,
		true,
		false,
		false,
		true,
		false
	)

	if trace.fraction == 1.0 then
		return false
	end
	mid = R(trace.endpos[3])
	bottom = mid

	-- the corners must be within 16 of the midpoint
	for x = 0, 1 do
		for y = 0, 1 do
			start[1] = if x ~= 0 then maxs[1] else mins[1]
			stop[1] = start[1]
			start[2] = if y ~= 0 then maxs[2] else mins[2]
			stop[2] = start[2]

			trace = CL_TraceLine(
				prog,
				start,
				stop,
				MOVE_NOMONSTERS,
				ent,
				CL_GenericHitSuperContentsMask(prog, ent),
				0,
				0,
				extend,
				true,
				false,
				false,
				true,
				false
			)

			if trace.fraction ~= 1.0 and trace.endpos[3] > bottom then
				bottom = R(trace.endpos[3])
			end
			if trace.fraction == 1.0 or mid - trace.endpos[3] > stepheight then
				return false
			end
		end
	end

	return true
end

--[[
=============
CL_movestep

Called by monster program code.
The move will be adjusted for slopes and stairs, but if the move isn't
possible, no move is done and false is returned
=============
]]
-- port: clvm_cmds.c CL_movestep L3626-3740 @xonotic-v0.8.6
local function CL_movestep(
	prog: any,
	ent: number,
	move: { number },
	relink: boolean,
	_noenemy: boolean,
	settrace: boolean
): boolean
	local dz
	local oldorg, neworg, end_, traceendpos
	local mins, maxs, start
	local trace
	local svent
	local enemy
	local stepheight = cvarval("sv_stepheight", 18)
	local extend = collision.cv.collision_extendmovelength.value

	-- try the move
	mins = EV(prog, ent, "mins")
	maxs = EV(prog, ent, "maxs")
	oldorg = EV(prog, ent, "origin")
	local origin = EV(prog, ent, "origin")
	neworg = { R(origin[1] + move[1]), R(origin[2] + move[2]), R(origin[3] + move[3]) }

	-- flying monsters don't step up
	if band(toint(EF(prog, ent, "flags")), bor(FL_SWIM, FL_FLY)) ~= 0 then
		-- try one move with vertical motion, then one without
		for i = 0, 1 do
			origin = EV(prog, ent, "origin")
			neworg = { R(origin[1] + move[1]), R(origin[2] + move[2]), R(origin[3] + move[3]) }
			enemy = EI(prog, ent, "enemy")
			if i == 0 and enemy ~= 0 then
				dz = R(origin[3] - EV(prog, EI(prog, ent, "enemy"), "origin")[3])
				if dz > 40 then
					neworg[3] = R(neworg[3] - 8)
				end
				if dz < 30 then
					neworg[3] = R(neworg[3] + 8)
				end
			end
			start = EV(prog, ent, "origin")
			trace, svent = CL_TraceBox(
				prog,
				start,
				mins,
				maxs,
				neworg,
				MOVE_NORMAL,
				ent,
				CL_GenericHitSuperContentsMask(prog, ent),
				0,
				0,
				extend,
				true,
				true,
				true,
				true
			)
			if settrace then
				CL_VM_SetTraceGlobals(prog, trace, svent)
			end

			if trace.fraction == 1 then
				traceendpos = { R(trace.endpos[1]), R(trace.endpos[2]), R(trace.endpos[3]) }
				if
					band(toint(EF(prog, ent, "flags")), FL_SWIM) ~= 0
					and band(CL_PointSuperContents(prog, traceendpos), SUPERCONTENTS_LIQUIDSMASK) == 0
				then
					return false -- swim monster left water
				end

				SET_EV(prog, ent, "origin", traceendpos)
				if relink then
					CL_LinkEdict(prog, ent)
				end
				return true
			end

			if enemy == 0 then
				break
			end
		end

		return false
	end

	-- push down from a step height above the wished position
	neworg[3] = R(neworg[3] + stepheight)
	end_ = copy3(neworg)
	end_[3] = R(end_[3] - R(stepheight * 2))

	trace, svent = CL_TraceBox(
		prog,
		neworg,
		mins,
		maxs,
		end_,
		MOVE_NORMAL,
		ent,
		CL_GenericHitSuperContentsMask(prog, ent),
		0,
		0,
		extend,
		true,
		true,
		true,
		true
	)
	if settrace then
		CL_VM_SetTraceGlobals(prog, trace, svent)
	end

	if trace.startsolid then
		neworg[3] = R(neworg[3] - stepheight)
		trace, svent = CL_TraceBox(
			prog,
			neworg,
			mins,
			maxs,
			end_,
			MOVE_NORMAL,
			ent,
			CL_GenericHitSuperContentsMask(prog, ent),
			0,
			0,
			extend,
			true,
			true,
			true,
			true
		)
		if settrace then
			CL_VM_SetTraceGlobals(prog, trace, svent)
		end
		if trace.startsolid then
			return false
		end
	end
	if trace.fraction == 1 then
		-- if monster had the ground pulled out, go ahead and fall
		if band(toint(EF(prog, ent, "flags")), FL_PARTIALGROUND) ~= 0 then
			origin = EV(prog, ent, "origin")
			SET_EV(prog, ent, "origin", { R(origin[1] + move[1]), R(origin[2] + move[2]), R(origin[3] + move[3]) })
			if relink then
				CL_LinkEdict(prog, ent)
			end
			SET_EF(prog, ent, "flags", toint32(band(toint(EF(prog, ent, "flags")), bnot(FL_ONGROUND))))
			return true
		end

		return false -- walked off an edge
	end

	-- check point traces down for dangling corners
	SET_EV(prog, ent, "origin", trace.endpos)

	if not CL_CheckBottom(prog, ent) then
		if band(toint(EF(prog, ent, "flags")), FL_PARTIALGROUND) ~= 0 then
			-- entity had floor mostly pulled out from underneath it
			-- and is trying to correct
			if relink then
				CL_LinkEdict(prog, ent)
			end
			return true
		end
		SET_EV(prog, ent, "origin", oldorg)
		return false
	end

	if band(toint(EF(prog, ent, "flags")), FL_PARTIALGROUND) ~= 0 then
		SET_EF(prog, ent, "flags", toint32(band(toint(EF(prog, ent, "flags")), bnot(FL_PARTIALGROUND))))
	end

	SET_EI(prog, ent, "groundentity", trace.ent or 0)

	-- the move is ok
	if relink then
		CL_LinkEdict(prog, ent)
	end
	return true
end

--[[
===============
VM_CL_walkmove

float(float yaw, float dist[, settrace]) walkmove
===============
]]
-- port: clvm_cmds.c VM_CL_walkmove L3749-3797 @xonotic-v0.8.6
function CL.VM_CL_walkmove(prog: any)
	local ent
	local yaw, dist
	local move = { 0, 0, 0 }
	local oldf
	local oldself
	local settrace

	SAFEPARMCOUNTRANGE(prog, 2, 3, "VM_CL_walkmove")

	-- assume failure if it returns early
	SET_G_FLOAT(prog, OFS_RETURN, 0)

	ent = GI(prog, "self")
	if ent == 0 then
		VM_Warning(prog, "walkmove: can not modify world entity\n")
		return
	end
	if prog.ed_free[ent] then
		VM_Warning(prog, "walkmove: can not modify free entity\n")
		return
	end
	yaw = G_FLOAT(prog, OFS_PARM0)
	dist = G_FLOAT(prog, OFS_PARM1)
	settrace = prog.argc >= 3 and G_FLOAT(prog, OFS_PARM2) ~= 0

	if band(toint(EF(prog, ent, "flags")), bor(FL_ONGROUND, FL_FLY, FL_SWIM)) == 0 then
		return
	end

	-- float * M_PI (double) * 2 / 360 in double, stored into the float yaw
	yaw = R(yaw * M_PI * 2 / 360)

	move[1] = R(libm.cos(yaw) * dist)
	move[2] = R(libm.sin(yaw) * dist)
	move[3] = 0

	-- save program state, because CL_movestep may call other progs
	oldf = prog.xfunction
	oldself = GI(prog, "self")

	SET_G_FLOAT(prog, OFS_RETURN, b2f(CL_movestep(prog, ent, move, true, false, settrace)))

	-- restore program state
	prog.xfunction = oldf
	SET_GI(prog, "self", oldself)
end

--[[
===============
VM_CL_serverkey

string(string key) serverkey
===============
]]
-- port: clvm_cmds.c VM_CL_serverkey L3806-3812 @xonotic-v0.8.6
function CL.VM_CL_serverkey(prog: any)
	SAFEPARMCOUNT(prog, 1, "VM_CL_serverkey")
	local cl = csqcstate()
	local s = common.InfoString_GetValue(cl.qw_serverinfo, G_STRING(prog, OFS_PARM0), VM_STRINGTEMP_LENGTH)
	SET_G_INT(prog, OFS_RETURN, prvm_edict.PRVM_SetTempString(prog, s or ""))
end

--[[
=================
VM_CL_checkpvs

Checks if an entity is in a point's PVS.
Should be fast but can be inexact.

float checkpvs(vector viewpos, entity viewee) = #240;
=================
]]
-- port: clvm_cmds.c VM_CL_checkpvs L3824-3882 @xonotic-v0.8.6 (the #if 1 branch: the viewpos leaf PVS)
function CL.VM_CL_checkpvs(prog: any)
	local viewpos
	local viewee
	local mi, ma
	local cl = client.cl

	SAFEPARMCOUNT(prog, 2, "VM_SV_checkpvs")
	viewpos = G_VECTOR(prog, OFS_PARM0)
	viewee = G_INT(prog, OFS_PARM1)

	if prog.ed_free[viewee] then
		VM_Warning(prog, "checkpvs: can not check free entity\n")
		SET_G_FLOAT(prog, OFS_RETURN, 4)
		return
	end

	local origin, emins, emaxs = EV(prog, viewee, "origin"), EV(prog, viewee, "mins"), EV(prog, viewee, "maxs")
	mi = { R(origin[1] + emins[1]), R(origin[2] + emins[2]), R(origin[3] + emins[3]) }
	ma = { R(origin[1] + emaxs[1]), R(origin[2] + emaxs[2]), R(origin[3] + emaxs[3]) }

	if not cl.worldmodel or not cl.worldmodel.brush.GetPVS or not cl.worldmodel.brush.BoxTouchingPVS then
		-- no PVS support on this worldmodel... darn
		SET_G_FLOAT(prog, OFS_RETURN, 3)
		return
	end
	local pvs, pvsofs = cl.worldmodel.brush.GetPVS(cl.worldmodel, viewpos)
	if not pvs then
		-- viewpos isn't in any PVS... darn
		SET_G_FLOAT(prog, OFS_RETURN, 2)
		return
	end
	SET_G_FLOAT(prog, OFS_RETURN, cl.worldmodel.brush.BoxTouchingPVS(cl.worldmodel, pvs, pvsofs, mi, ma))
end

--[[
	FTE_CSQC_SKELETONOBJECTS: prog.skeletons[i] (0-based, nil = NULL) are skeleton_t { model, relativetransforms }
	(relativetransforms[b + 1] is bone b's matrix4x4_t), as engine/prvm_cmds.luau's VM_UpdateEdictSkeleton reads them.
]]
local function skeletons(prog: any): { [number]: any }
	local s = prog.skeletons
	if not s then
		s = {}
		prog.skeletons = s
	end
	return s
end
-- skeletonindex < 0 || skeletonindex >= MAX_EDICTS || !(skeleton = prog->skeletons[skeletonindex])
local function getskeleton(prog: any, skeletonindex: number): any
	if skeletonindex < 0 or skeletonindex >= MAX_EDICTS then
		return nil
	end
	return skeletons(prog)[skeletonindex]
end
local function mcopy(src: any): any
	local m = matrixlib.new()
	matrixlib.Matrix4x4_Copy(m, src)
	return m
end
-- C min / max macros: the second operand on ties
local function cmin(a: number, b: number): number
	return if a < b then a else b
end
local function cmax(a: number, b: number): number
	return if a > b then a else b
end

-- #263 float(float modlindex) skel_create = #263; // (FTE_CSQC_SKELETONOBJECTS) create a skeleton (be sure to assign this value into .skeletonindex for use), returns skeleton index (1 or higher) on success, returns 0 on failure  (for example if the modelindex is not skeletal), it is recommended that you create a new skeleton if you change modelindex.
-- port: clvm_cmds.c VM_CL_skel_create L3885-3906 @xonotic-v0.8.6
function CL.VM_CL_skel_create(prog: any)
	local modelindex = toint(G_FLOAT(prog, OFS_PARM0))
	local model = CL_GetModelByIndex(modelindex)
	local skeleton
	local i
	SET_G_FLOAT(prog, OFS_RETURN, 0)
	if not model or (model.num_bones or 0) == 0 then
		return
	end
	local skels = skeletons(prog)
	i = 0
	while i < MAX_EDICTS do
		if not skels[i] then
			break
		end
		i += 1
	end
	if i == MAX_EDICTS then
		return
	end
	skeleton = { model = model, relativetransforms = {} }
	skels[i] = skeleton
	SET_G_FLOAT(prog, OFS_RETURN, i + 1)
	-- initialize to identity matrices
	for b = 1, skeleton.model.num_bones do
		skeleton.relativetransforms[b] = mcopy(matrixlib.identitymatrix)
	end
end

-- #264 float(float skel, entity ent, float modlindex, float retainfrac, float firstbone, float lastbone) skel_build = #264; // (FTE_CSQC_SKELETONOBJECTS) blend in a percentage of standard animation, 0 replaces entirely, 1 does nothing, 0.5 blends half, etc, and this only alters the bones in the specified range for which out of bounds values like 0,100000 are safe (uses .frame, .frame2, .frame3, .frame4, .lerpfrac, .lerpfrac3, .lerpfrac4, .frame1time, .frame2time, .frame3time, .frame4time), returns skel on success, 0 on failure
-- port: clvm_cmds.c VM_CL_skel_build L3909-3948 @xonotic-v0.8.6
-- (engine quirk kept: model is not checked; a NULL model is a Luau error where C crashes)
function CL.VM_CL_skel_build(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local skeleton
	local ed = G_INT(prog, OFS_PARM1)
	local modelindex = toint(G_FLOAT(prog, OFS_PARM2))
	local retainfrac = G_FLOAT(prog, OFS_PARM3)
	local firstbone = toint(R(G_FLOAT(prog, OFS_PARM4) - 1))
	local lastbone = toint(R(G_FLOAT(prog, OFS_PARM5) - 1))
	local model = CL_GetModelByIndex(modelindex)
	local numblends
	local framegroupblend = {}
	for k = 1, 4 do
		framegroupblend[k] = { frame = 0, lerp = 0, start = 0 }
	end
	local frameblend = {}
	for k = 1, 8 do
		frameblend[k] = { subframe = 0, lerp = 0 }
	end
	local bonematrix
	local matrix = matrixlib.new()
	SET_G_FLOAT(prog, OFS_RETURN, 0)
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	firstbone = cmax(0, firstbone)
	lastbone = cmin(lastbone, model.num_bones - 1)
	lastbone = cmin(lastbone, skeleton.model.num_bones - 1)
	prvm_cmds.VM_GenerateFrameGroupBlend(prog, framegroupblend, ed)
	prvm_cmds.VM_FrameBlendFromFrameGroupBlend(frameblend, framegroupblend, model, client.cl.time)
	numblends = 0
	while numblends < 8 and frameblend[numblends + 1].lerp ~= 0 do
		numblends += 1
	end
	for bonenum = firstbone, lastbone do
		bonematrix = matrixlib.new() -- memset(&bonematrix, 0, sizeof(bonematrix))
		for blendindex = 0, numblends - 1 do
			local fb = frameblend[blendindex + 1]
			matrixlib.Matrix4x4_FromBonePose7s(
				matrix,
				model.num_posescale,
				model.data_poses7s,
				14 * (fb.subframe * model.num_bones + bonenum)
			)
			matrixlib.Matrix4x4_Accumulate(bonematrix, matrix, fb.lerp)
		end
		matrixlib.Matrix4x4_Normalize3(bonematrix, bonematrix)
		local rel = skeleton.relativetransforms[bonenum + 1]
		prvm_cmds.Matrix4x4_Interpolate(rel, bonematrix, rel, retainfrac)
	end
	SET_G_FLOAT(prog, OFS_RETURN, skeletonindex + 1)
end

-- #265 float(float skel) skel_get_numbones = #265; // (FTE_CSQC_SKELETONOBJECTS) returns how many bones exist in the created skeleton
-- port: clvm_cmds.c VM_CL_skel_get_numbones L3951-3959 @xonotic-v0.8.6
function CL.VM_CL_skel_get_numbones(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local skeleton
	SET_G_FLOAT(prog, OFS_RETURN, 0)
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	SET_G_FLOAT(prog, OFS_RETURN, skeleton.model.num_bones)
end

-- #266 string(float skel, float bonenum) skel_get_bonename = #266; // (FTE_CSQC_SKELETONOBJECTS) returns name of bone (as a tempstring)
-- port: clvm_cmds.c VM_CL_skel_get_bonename L3962-3973 @xonotic-v0.8.6
function CL.VM_CL_skel_get_bonename(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local bonenum = toint(G_FLOAT(prog, OFS_PARM1)) - 1
	local skeleton
	SET_G_INT(prog, OFS_RETURN, 0)
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	if bonenum < 0 or bonenum >= skeleton.model.num_bones then
		return
	end
	SET_G_INT(prog, OFS_RETURN, prvm_edict.PRVM_SetTempString(prog, skeleton.model.data_bones[bonenum + 1].name))
end

-- #267 float(float skel, float bonenum) skel_get_boneparent = #267; // (FTE_CSQC_SKELETONOBJECTS) returns parent num for supplied bonenum, 0 if bonenum has no parent or bone does not exist (returned value is always less than bonenum, you can loop on this)
-- port: clvm_cmds.c VM_CL_skel_get_boneparent L3976-3987 @xonotic-v0.8.6
function CL.VM_CL_skel_get_boneparent(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local bonenum = toint(G_FLOAT(prog, OFS_PARM1)) - 1
	local skeleton
	SET_G_FLOAT(prog, OFS_RETURN, 0)
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	if bonenum < 0 or bonenum >= skeleton.model.num_bones then
		return
	end
	SET_G_FLOAT(prog, OFS_RETURN, skeleton.model.data_bones[bonenum + 1].parent + 1)
end

-- #268 float(float skel, string tagname) skel_find_bone = #268; // (FTE_CSQC_SKELETONOBJECTS) get number of bone with specified name, 0 on failure, tagindex (bonenum+1) on success, same as using gettagindex on the modelindex
-- port: clvm_cmds.c VM_CL_skel_find_bone L3990-3999 @xonotic-v0.8.6
function CL.VM_CL_skel_find_bone(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local tagname = G_STRING(prog, OFS_PARM1)
	local skeleton
	SET_G_FLOAT(prog, OFS_RETURN, 0)
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	SET_G_FLOAT(prog, OFS_RETURN, Mod_Alias_GetTagIndexForName(skeleton.model, 0, tagname))
end

-- the bone's matrix into v_forward / v_right / v_up and the returned origin
local function setbonevectors(prog: any, matrix: any)
	local forward, left, up, origin = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	lazy("svvm_cmds").Matrix4x4_ToVectors(matrix, forward, left, up, origin)
	SET_GV(prog, "v_forward", forward)
	SET_GV(prog, "v_right", { -left[1], -left[2], -left[3] })
	SET_GV(prog, "v_up", up)
	SET_G_VECTOR(prog, OFS_RETURN, origin)
end
local function clearbonevectors(prog: any)
	SET_G_VECTOR(prog, OFS_RETURN, { 0, 0, 0 })
	SET_GV(prog, "v_forward", { 0, 0, 0 })
	SET_GV(prog, "v_right", { 0, 0, 0 })
	SET_GV(prog, "v_up", { 0, 0, 0 })
end

-- #269 vector(float skel, float bonenum) skel_get_bonerel = #269; // (FTE_CSQC_SKELETONOBJECTS) get matrix of bone in skeleton relative to its parent - sets v_forward, v_right, v_up, returns origin (relative to parent bone)
-- port: clvm_cmds.c VM_CL_skel_get_bonerel L4002-4023 @xonotic-v0.8.6
function CL.VM_CL_skel_get_bonerel(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local bonenum = toint(G_FLOAT(prog, OFS_PARM1)) - 1
	local skeleton
	local matrix
	clearbonevectors(prog)
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	if bonenum < 0 or bonenum >= skeleton.model.num_bones then
		return
	end
	matrix = mcopy(skeleton.relativetransforms[bonenum + 1])
	setbonevectors(prog, matrix)
end

-- #270 vector(float skel, float bonenum) skel_get_boneabs = #270; // (FTE_CSQC_SKELETONOBJECTS) get matrix of bone in skeleton in model space - sets v_forward, v_right, v_up, returns origin (relative to entity)
-- port: clvm_cmds.c VM_CL_skel_get_boneabs L4026-4054 @xonotic-v0.8.6
function CL.VM_CL_skel_get_boneabs(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local bonenum = toint(G_FLOAT(prog, OFS_PARM1)) - 1
	local skeleton
	local matrix
	local temp
	clearbonevectors(prog)
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	if bonenum < 0 or bonenum >= skeleton.model.num_bones then
		return
	end
	matrix = mcopy(skeleton.relativetransforms[bonenum + 1])
	-- convert to absolute
	while true do
		bonenum = skeleton.model.data_bones[bonenum + 1].parent
		if bonenum < 0 then
			break
		end
		temp = mcopy(matrix)
		matrixlib.Matrix4x4_Concat(matrix, skeleton.relativetransforms[bonenum + 1], temp)
	end
	setbonevectors(prog, matrix)
end

-- the matrix of v_forward, -v_right, v_up and the origin parameter
local function bonematrixfromglobals(prog: any, origin: { number }): any
	local matrix = matrixlib.new()
	local forward = GV(prog, "v_forward")
	local r = GV(prog, "v_right")
	local left = { -r[1], -r[2], -r[3] }
	local up = GV(prog, "v_up")
	prvm_cmds.Matrix4x4_FromVectors(matrix, forward, left, up, origin)
	return matrix
end

-- #271 void(float skel, float bonenum, vector org) skel_set_bone = #271; // (FTE_CSQC_SKELETONOBJECTS) set matrix of bone relative to its parent, reads v_forward, v_right, v_up, takes origin as parameter (relative to parent bone)
-- port: clvm_cmds.c VM_CL_skel_set_bone L4057-4074 @xonotic-v0.8.6
function CL.VM_CL_skel_set_bone(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local bonenum = toint(G_FLOAT(prog, OFS_PARM1)) - 1
	local skeleton
	local matrix
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	if bonenum < 0 or bonenum >= skeleton.model.num_bones then
		return
	end
	matrix = bonematrixfromglobals(prog, G_VECTOR(prog, OFS_PARM2))
	matrixlib.Matrix4x4_Copy(skeleton.relativetransforms[bonenum + 1], matrix)
end

-- #272 void(float skel, float bonenum, vector org) skel_mul_bone = #272; // (FTE_CSQC_SKELETONOBJECTS) transform bone matrix (relative to its parent) by the supplied matrix in v_forward, v_right, v_up, takes origin as parameter (relative to parent bone)
-- port: clvm_cmds.c VM_CL_skel_mul_bone L4077-4096 @xonotic-v0.8.6
function CL.VM_CL_skel_mul_bone(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local bonenum = toint(G_FLOAT(prog, OFS_PARM1)) - 1
	local skeleton
	local matrix
	local temp
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	if bonenum < 0 or bonenum >= skeleton.model.num_bones then
		return
	end
	matrix = bonematrixfromglobals(prog, G_VECTOR(prog, OFS_PARM2))
	temp = mcopy(skeleton.relativetransforms[bonenum + 1])
	matrixlib.Matrix4x4_Concat(skeleton.relativetransforms[bonenum + 1], matrix, temp)
end

-- #273 void(float skel, float startbone, float endbone, vector org) skel_mul_bones = #273; // (FTE_CSQC_SKELETONOBJECTS) transform bone matrices (relative to their parents) by the supplied matrix in v_forward, v_right, v_up, takes origin as parameter (relative to parent bones)
-- port: clvm_cmds.c VM_CL_skel_mul_bones L4099-4123 @xonotic-v0.8.6
function CL.VM_CL_skel_mul_bones(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local firstbone = toint(R(G_FLOAT(prog, OFS_PARM1) - 1))
	local lastbone = toint(R(G_FLOAT(prog, OFS_PARM2) - 1))
	local skeleton
	local matrix
	local temp
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	matrix = bonematrixfromglobals(prog, G_VECTOR(prog, OFS_PARM3))
	firstbone = cmax(0, firstbone)
	lastbone = cmin(lastbone, skeleton.model.num_bones - 1)
	for bonenum = firstbone, lastbone do
		temp = mcopy(skeleton.relativetransforms[bonenum + 1])
		matrixlib.Matrix4x4_Concat(skeleton.relativetransforms[bonenum + 1], matrix, temp)
	end
end

-- #274 void(float skeldst, float skelsrc, float startbone, float endbone) skel_copybones = #274; // (FTE_CSQC_SKELETONOBJECTS) copy bone matrices (relative to their parents) from one skeleton to another, useful for copying a skeleton to a corpse
-- port: clvm_cmds.c VM_CL_skel_copybones L4126-4144 @xonotic-v0.8.6
function CL.VM_CL_skel_copybones(prog: any)
	local skeletonindexdst = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local skeletonindexsrc = toint(G_FLOAT(prog, OFS_PARM1)) - 1
	local firstbone = toint(R(G_FLOAT(prog, OFS_PARM2) - 1))
	local lastbone = toint(R(G_FLOAT(prog, OFS_PARM3) - 1))
	local skeletondst
	local skeletonsrc
	skeletondst = getskeleton(prog, skeletonindexdst)
	if not skeletondst then
		return
	end
	skeletonsrc = getskeleton(prog, skeletonindexsrc)
	if not skeletonsrc then
		return
	end
	firstbone = cmax(0, firstbone)
	lastbone = cmin(lastbone, skeletondst.model.num_bones - 1)
	lastbone = cmin(lastbone, skeletonsrc.model.num_bones - 1)
	for bonenum = firstbone, lastbone do
		matrixlib.Matrix4x4_Copy(
			skeletondst.relativetransforms[bonenum + 1],
			skeletonsrc.relativetransforms[bonenum + 1]
		)
	end
end

-- #275 void(float skel) skel_delete = #275; // (FTE_CSQC_SKELETONOBJECTS) deletes skeleton at the beginning of the next frame (you can add the entity, delete the skeleton, renderscene, and it will still work)
-- port: clvm_cmds.c VM_CL_skel_delete L4147-4155 @xonotic-v0.8.6
function CL.VM_CL_skel_delete(prog: any)
	local skeletonindex = toint(G_FLOAT(prog, OFS_PARM0)) - 1
	local skeleton
	skeleton = getskeleton(prog, skeletonindex)
	if not skeleton then
		return
	end
	-- Mem_Free(skeleton)
	skeletons(prog)[skeletonindex] = nil
end

-- #276 float(float modlindex, string framename) frameforname = #276; // (FTE_CSQC_SKELETONOBJECTS) finds number of a specified frame in the animation, returns -1 if no match found
-- port: clvm_cmds.c VM_CL_frameforname L4158-4175 @xonotic-v0.8.6
function CL.VM_CL_frameforname(prog: any)
	local modelindex = toint(G_FLOAT(prog, OFS_PARM0))
	local model = CL_GetModelByIndex(modelindex)
	local name = G_STRING(prog, OFS_PARM1)
	SET_G_FLOAT(prog, OFS_RETURN, -1)
	if not model or not model.animscenes then
		return
	end
	for i = 0, model.numframes - 1 do
		if libc.strcasecmp(model.animscenes[i + 1].name, name) == 0 then
			SET_G_FLOAT(prog, OFS_RETURN, i)
			break
		end
	end
end

-- #277 float(float modlindex, float framenum) frameduration = #277; // (FTE_CSQC_SKELETONOBJECTS) returns the intended play time (in seconds) of the specified framegroup, if it does not exist the result is 0, if it is a single frame it may be a small value around 0.1 or 0.
-- port: clvm_cmds.c VM_CL_frameduration L4178-4188 @xonotic-v0.8.6
function CL.VM_CL_frameduration(prog: any)
	local modelindex = toint(G_FLOAT(prog, OFS_PARM0))
	local model = CL_GetModelByIndex(modelindex)
	local framenum = toint(G_FLOAT(prog, OFS_PARM1))
	SET_G_FLOAT(prog, OFS_RETURN, 0)
	if not model or not model.animscenes or framenum < 0 or framenum >= model.numframes then
		return
	end
	local scene = model.animscenes[framenum + 1]
	if scene.framerate ~= 0 then
		SET_G_FLOAT(prog, OFS_RETURN, R(scene.framecount / scene.framerate))
	end
end

-- port: clvm_cmds.c VM_CL_RotateMoves L4190-4227 @xonotic-v0.8.6
--[[
	Obscure builtin used by GAME_XONOTIC.

	Edits the input history of cl_movement by rotating all move commands
	currently in the queue using the given transform.

	The vector passed is an "angles transform" as used by warpzonelib, i.e.
	v_angle-like (non-inverted) euler angles that perform the rotation
	of the space that is to be done.

	This is meant to be used as a fixangle replacement after passing
	through a warpzone/portal: the client is told about the warp transform,
	and calls this function in the same frame as the one on which the
	client's origin got changed by the serverside teleport. Then this code
	transforms the pre-warp input (which matches the empty space behind
	the warp plane) into post-warp input (which matches the target area
	of the warp). Also, at the same time, the client has to use
	R_SetView to adjust VF_CL_VIEWANGLES according to the same transform.

	This together allows warpzone motion to be perfectly predicted by
	the client!

	Furthermore, for perfect warpzone behaviour, the server side also
	has to detect input the client sent before it received the origin
	update, but after the warp occurred on the server, and has to adjust
	input appropriately.
]]
-- (AngleVectorsFLU is engine/sv_phys.luau's port of mathlib.c; CL_RotateMoves is cl_input.c: engine/cl_input.luau's
-- when it has it, else the hook)
function CL.VM_CL_RotateMoves(prog: any)
	local m = matrixlib.new()
	local v = { 0, 0, 0 }
	local a
	local x, y, z = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	SAFEPARMCOUNT(prog, 1, "VM_CL_RotateMoves")
	a = G_VECTOR(prog, OFS_PARM0)
	lazy("sv_phys").AngleVectorsFLU(a, x, y, z)
	prvm_cmds.Matrix4x4_FromVectors(m, x, y, z, v)
	local cl_input = lazy("cl_input")
	if cl_input.CL_RotateMoves then
		cl_input.CL_RotateMoves(m)
	else
		hook("CL_RotateMoves", m)
	end
end

-- #358 void(string cubemapname) loadcubemap
-- port: clvm_cmds.c VM_CL_loadcubemap L4230-4237 @xonotic-v0.8.6
function CL.VM_CL_loadcubemap(prog: any)
	local name

	SAFEPARMCOUNT(prog, 1, "VM_CL_loadcubemap")
	name = G_STRING(prog, OFS_PARM0)
	hook("R_GetCubemap", name)
end

local REFDEFFLAG_TELEPORTED, REFDEFFLAG_JUMPING, REFDEFFLAG_DEAD, REFDEFFLAG_INTERMISSION = 1, 2, 4, 8
-- port: clvm_cmds.c VM_CL_V_CalcRefdef L4243-4278 @xonotic-v0.8.6
-- (V_CalcRefdefUsing is view.c: a hook; it sets cl.csqc_vieworiginfromengine / csqc_viewanglesfromengine)
function CL.VM_CL_V_CalcRefdef(prog: any)
	local entrendermatrix = matrixlib.new()
	local clviewangles
	local clvelocity
	local teleported
	local clonground
	local clcmdjump
	local cldead
	local clintermission
	local clstatsviewheight
	local ent
	local flags
	local cl = csqcstate()

	SAFEPARMCOUNT(prog, 2, "VM_CL_V_CalcRefdef")
	ent = G_INT(prog, OFS_PARM0)
	flags = toint(G_FLOAT(prog, OFS_PARM1))

	-- use the CL_GetTagMatrix function on self to ensure consistent behavior (duplicate code would be bad)
	CL_GetTagMatrix(prog, entrendermatrix, ent, 0, nil)

	clviewangles = copy3(cl.csqc_viewangles)
	teleported = band(flags, REFDEFFLAG_TELEPORTED) ~= 0
	clonground = band(toint(EF(prog, ent, "pmove_flags")), PMF_ONGROUND) ~= 0
	clcmdjump = band(flags, REFDEFFLAG_JUMPING) ~= 0
	clstatsviewheight = EV(prog, ent, "view_ofs")[3]
	cldead = band(flags, REFDEFFLAG_DEAD) ~= 0
	clintermission = band(flags, REFDEFFLAG_INTERMISSION) ~= 0
	clvelocity = EV(prog, ent, "velocity")

	hook(
		"V_CalcRefdefUsing",
		entrendermatrix,
		clviewangles,
		teleported,
		clonground,
		clcmdjump,
		clstatsviewheight,
		cldead,
		clintermission,
		clvelocity
	)

	setv3(cl.csqc_vieworigin, cl.csqc_vieworiginfromengine)
	setv3(cl.csqc_viewangles, cl.csqc_viewanglesfromengine)
	CSQC_R_RecalcView()
end

--============================================================================

-- port: clvm_cmds.c VM_Polygons_Reset L4942-4952 @xonotic-v0.8.6
function clvm_cmds.VM_Polygons_Reset(prog: any)
	local polys = vmpolygons(prog)

	-- TODO: replace vm_polygons stuff with a more general debugging polygon system, and make vm_polygons functions use that system
	if polys.initialized then
		-- Mem_FreePool(&polys->pool)
		polys.initialized = false
	end
end

-- port: clvm_cmds.c CLVM_init_cmd L4954-4958 @xonotic-v0.8.6 (VM_Cmd_Init of prvm_cmds.c is not ported: logged)
function clvm_cmds.CLVM_init_cmd(prog: any)
	local f = (prvm_cmds :: any).VM_Cmd_Init
	if f then
		f(prog)
	else
		NOT_YET_PORTED("prvm_cmds.c VM_Cmd_Init")
	end
	clvm_cmds.VM_Polygons_Reset(prog)
end

-- port: clvm_cmds.c CLVM_reset_cmd L4960-4965 @xonotic-v0.8.6 (World_End / VM_Cmd_Reset are not ported: logged)
function clvm_cmds.CLVM_reset_cmd(prog: any)
	local world = lazy("world")
	if world.World_End then
		world.World_End(client.cl.world)
	else
		NOT_YET_PORTED("world.c World_End")
	end
	local f = (prvm_cmds :: any).VM_Cmd_Reset
	if f then
		f(prog)
	else
		NOT_YET_PORTED("prvm_cmds.c VM_Cmd_Reset")
	end
	clvm_cmds.VM_Polygons_Reset(prog)
end

--============================================================================
-- the builtin table

-- C name -> implementation: the shared VM_* of engine/prvm_cmds.luau, then the client builtins of this file
local PORTED: { [string]: (prog: any) -> () } = table.clone(prvm_cmds.BUILTINS)
for k, v in prvm_cmds.CLIENT_BUILTINS do
	PORTED[k] = v
end
for k, v in CL do
	PORTED[k] = v
end
clvm_cmds.PORTED = PORTED

-- prvm_builtin_t vm_cl_builtins[] (L4289-4938); const int vm_cl_numbuiltins (L4940)
clvm_cmds.numbuiltins = #names.cl + 1 -- (+ the NULL #643 that ends the C table)
clvm_cmds.names = {} :: { [number]: string }
clvm_cmds.builtins = {} :: { [number]: (prog: any) -> () }
clvm_cmds.stubs = {} :: { [number]: boolean } -- builtin numbers whose entry is a NOT YET PORTED stub
-- `onStub(n, cname, prog)` is called on every stub call (tests use it to record which builtins run)
clvm_cmds.onStub = nil :: ((n: number, cname: string, prog: any) -> ())?
local warned: { [number]: boolean } = {}
for i, cname in names.cl do
	local n = i - 1
	if cname then
		local name = cname :: string
		clvm_cmds.names[n] = name
		local impl = PORTED[name]
		if impl then
			clvm_cmds.builtins[n] = impl
		else
			clvm_cmds.stubs[n] = true
			clvm_cmds.builtins[n] = function(p: any)
				local onStub = clvm_cmds.onStub
				if onStub then
					onStub(n, name, p)
				end
				if not warned[n] then
					warned[n] = true
					print(string.format("NOT YET PORTED: builtin #%d %s", n, name))
				end
				buffer.writei32(p.globals, 4, 0)
				buffer.writei32(p.globals, 8, 0)
				buffer.writei32(p.globals, 12, 0)
			end
		end
	end
end

-- Builds prog.builtins / prog.numbuiltins like `prog->builtins = vm_cl_builtins` (csprogs.c CL_VM_Init)
function clvm_cmds.install(prog: any)
	prog.numbuiltins = clvm_cmds.numbuiltins
	prog.builtins = table.clone(clvm_cmds.builtins)
end

return clvm_cmds
