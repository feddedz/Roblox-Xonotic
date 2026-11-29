--!strict
--[[
DarkPlaces cl_collision.c (the file carries no notice of its own; GPLv2 or later like the rest of DarkPlaces,
see engine/cvar.luau)
]]
--[[
	Port of cl_collision.c @xonotic-v0.8.6, the whole file in C order: CL_SelectTraceLine,
	CL_FindNonSolidLocation, CL_GetModelByIndex, CL_GetModelFromEdict, CL_LinkEdict,
	CL_GenericHitSuperContentsMask, CL_TracePoint, CL_TraceLine, CL_TraceBox, CL_Cache_TraceLineSurfaces.
	The server twins are engine/sv_phys.luau (SV_TracePoint / SV_TraceLine / SV_TraceBox / SV_LinkEdict); the
	differences are the C's own: the client clips against network brush models and players (cl.entities
	render data) before the csqc edicts, does not update the frame blend of a touched edict (it uses the
	priv.server frameblend / skeleton the last CSQC_AddRenderEdict left), has no pitch sign, no
	sv_legacy_bbox_expand in CL_LinkEdict, and CL_TracePoint / CL_TraceBox clip FL_MONSTER edicts with the
	box clip for every move type (only CL_TraceLine checks MOVE_MISSILE): kept.

	Representation (as in engine/sv_phys.luau):
	  * an edict is its number; NULL is nil, prog->edicts (the world) is 0. trace.ent is an edict number or nil.
	  * CLVM_prog is cvar.prvm_prog_list[1] (PRVM_PROG_CLIENT); nil until CL_VM_Init loads csprogs.dat and
	    after CL_VM_ShutDown (C: the zeroed prvm_prog_t, whose edicts pointer is NULL: trace.ent stays nil).
	    C's `prog != NULL` tests are always true (CLVM_prog is the address of a static); with a zeroed prog
	    nothing is linked into cl.world, so the port skips World_EntitiesInBox when cl.world has no prog.
	  * PRVM_clientedict{float,vector,edict}(ed, f) read the 4-byte slot (ed * entityfields + FieldOfs(f)) * 4.
	  * int *hitnetworkentity: nil / false = NULL; a table gets the C's *hitnetworkentity at [1]; true asks for it
	    without a table. CL_TracePoint / CL_TraceLine / CL_TraceBox return (trace_t, *hitnetworkentity or nil).
	  * entity_render_t members the renderer sets (mins, maxs, inversematrix, frameblend, skeleton) read as the
	    zeroed memory when nil.
	vec_t is float: every float result is rounded (D-004); trace_t.fraction / endpos are double.
	NOT YET PORTED: the collision.c trace cache Collision_Cache_ClipLineToWorldSurfaces /
	Collision_Cache_ClipLineToGenericEntitySurfaces (CL_Cache_TraceLineSurfaces logs it and returns the
	cleared trace of a miss), sv_areadebug-style debugging has no client twin in C.
]]
local client = require("./client")
local collision = require("./collision")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local libc = require("./_port/libc")
local matrixlib = require("./matrixlib")
local prvm_cmds = require("./prvm_cmds")
local prvm_edict = require("./prvm_edict")
local world = require("./world")

local cl_collision = {}

local R = f32.round
local toint = libc.toint
local Con_Printf, Con_DPrintf = console.Con_Printf, console.Con_DPrintf
local FieldOfs = prvm_edict.FieldOfs

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- world.h L27-31
local MOVE_NOMONSTERS, MOVE_MISSILE, MOVE_WORLDONLY, MOVE_HITMODEL = 1, 2, 3, 4
-- server.h L342-348 / L364
local SOLID_TRIGGER, SOLID_BBOX, SOLID_SLIDEBOX, SOLID_BSP, SOLID_CORPSE = 1, 2, 3, 4, 5
local FL_MONSTER = 32
-- bspfile.h
local SUPERCONTENTS_SOLID = 0x00000001
local SUPERCONTENTS_BODY = 0x00000020
local SUPERCONTENTS_CORPSE = 0x00000040
local SUPERCONTENTS_PLAYERCLIP = 0x00000100
local SUPERCONTENTS_MONSTERCLIP = 0x00000200
-- protocol.h
local RENDER_EXTERIORMODEL = 8
local EF_ADDITIVE, EF_NODEPTHTEST, EF_SELECTABLE = 32, 8192, 16384
local MAX_EDICTS = 32768 -- quakedef.h L139
local MAX_MODELS = 8192 -- quakedef.h L140

local vec3_origin = { 0, 0, 0 }
local zeromatrix = matrixlib.new() -- a zeroed matrix4x4_t member (never written)

-- CLVM_prog (see the header)
local function CLVM(): any
	return cvar.prvm_prog_list[1]
end

local function cvarint(name: string, default: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.integer else default
end

-- edict field slots (see the header)
local function EF(prog: any, ed: number, f: string): number -- PRVM_clientedictfloat
	return buffer.readf32(prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4)
end
local function EI(prog: any, ed: number, f: string): number -- PRVM_clientedictedict / function / string
	return buffer.readi32(prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4)
end
local function EV(prog: any, ed: number, f: string): { number } -- a copy of PRVM_clientedictvector
	local b, o = prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4
	return { buffer.readf32(b, o), buffer.readf32(b, o + 4), buffer.readf32(b, o + 8) }
end
local function SET_EV(prog: any, ed: number, f: string, v: { number }) -- VectorCopy(v, PRVM_clientedictvector)
	local b, o = prog.edictsfields, (ed * prog.entityfields + FieldOfs(prog, f)) * 4
	buffer.writef32(b, o, v[1])
	buffer.writef32(b, o + 4, v[2])
	buffer.writef32(b, o + 8, v[3])
end

-- C min / max / bound macros (mathlib.h): the second operand when the comparison is false
local function cmin(a: number, b: number): number
	return if a < b then a else b
end
local function cmax(a: number, b: number): number
	return if a > b then a else b
end
local function bound(mn: number, num: number, mx: number): number
	return if num >= mn then (if num < mx then num else mx) else mn
end

local function VectorCompare(a: { number }, b: { number }): boolean
	return a[1] == b[1] and a[2] == b[2] and a[3] == b[3]
end

-- BoxesOverlap(a, b, c, d) (mathlib.h)
local function BoxesOverlap(a: { number }, b: { number }, c: { number }, d: { number }): boolean
	return a[1] <= d[1] and b[1] >= c[1] and a[2] <= d[2] and b[2] >= c[2] and a[3] <= d[3] and b[3] >= c[3]
end

-- port: matrixlib.c Matrix4x4_Transform3x3 L1687-1698 @xonotic-v0.8.6 (#else branch; not in engine/matrixlib.luau yet)
local function Matrix4x4_Transform3x3(in_: matrixlib.matrix4x4_t, v: { number }, out: { number })
	local m = in_.m
	local x, y, z = v[1], v[2], v[3]
	out[1] = R(R(R(x * m[1][1]) + R(y * m[1][2])) + R(z * m[1][3]))
	out[2] = R(R(R(x * m[2][1]) + R(y * m[2][2])) + R(z * m[2][3]))
	out[3] = R(R(R(x * m[3][1]) + R(y * m[3][2])) + R(z * m[3][3]))
end

-- matrixlib.c Matrix4x4_OriginFromMatrix (engine/prvm_cmds.luau's port) of an entity_render_t matrix member
-- (nil = the zeroed matrix)
local function Matrix4x4_OriginFromMatrix(in_: matrixlib.matrix4x4_t?, out: { number })
	prvm_cmds.Matrix4x4_OriginFromMatrix(in_ or zeromatrix, out)
end
cl_collision.Matrix4x4_OriginFromMatrix = Matrix4x4_OriginFromMatrix

local touchedicts_TracePoint: { number } = {}
local touchedicts_TraceLine: { number } = {}
local touchedicts_TraceBox: { number } = {}
local touchedicts_Cache: { number } = {}

-- World_EntitiesInBox(&cl.world, ...) (see the header: cl.world without a prog has nothing linked)
local function CL_EntitiesInBox(mins: { number }, maxs: { number }, maxedicts: number, list: { number }): number
	local w = client.cl.world
	if not w or not w.prog then
		return 0
	end
	return world.World_EntitiesInBox(w, mins, maxs, maxedicts, list)
end

-- port: cl_collision.c CL_SelectTraceLine L5-77 @xonotic-v0.8.6
-- (impact / normal: tables written in place, nil = NULL; hitent: table written at [1], nil = NULL; ignoreent: an
-- entity_render_t or nil; returns maxfrac)
function cl_collision.CL_SelectTraceLine(
	start: { number },
	end_: { number },
	impact: { number }?,
	normal: { number }?,
	hitent: { number }?,
	ignoreent: any
): number
	local cl = client.cl
	local maxfrac
	local n
	local ent
	local tracemins, tracemaxs = { 0, 0, 0 }, { 0, 0, 0 }
	local trace = collision.newtrace()
	local tempnormal, starttransformed, endtransformed = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }

	-- memset (&trace, 0 , sizeof(trace_t));
	trace.fraction = 1
	trace.endpos[1], trace.endpos[2], trace.endpos[3] = end_[1], end_[2], end_[3]

	if hitent then
		hitent[1] = 0
	end
	if cl.worldmodel and cl.worldmodel.TraceLine then
		cl.worldmodel.TraceLine(cl.worldmodel, nil, nil, trace, start, end_, SUPERCONTENTS_SOLID, 0, 0)
	end

	if normal then
		normal[1], normal[2], normal[3] = trace.plane.normal[1], trace.plane.normal[2], trace.plane.normal[3]
	end
	maxfrac = R(trace.fraction)

	tracemins[1] = cmin(start[1], end_[1])
	tracemaxs[1] = cmax(start[1], end_[1])
	tracemins[2] = cmin(start[2], end_[2])
	tracemaxs[2] = cmax(start[2], end_[2])
	tracemins[3] = cmin(start[3], end_[3])
	tracemaxs[3] = cmax(start[3], end_[3])

	-- look for embedded bmodels
	n = 0
	while n < cl.num_entities do
		local active = cl.entities_active and cl.entities_active[n]
		if not active or active == 0 then
			n += 1
			continue
		end
		ent = cl.entities[n].render
		if not BoxesOverlap(ent.mins or vec3_origin, ent.maxs or vec3_origin, tracemins, tracemaxs) then
			n += 1
			continue
		end
		if not ent.model or not ent.model.TraceLine then
			n += 1
			continue
		end
		if bit32.band(ent.flags, RENDER_EXTERIORMODEL) ~= 0 and cvarint("chase_active", 0) == 0 then
			n += 1
			continue
		end
		-- if transparent and not selectable, skip entity
		if
			bit32.band(cl.entities[n].state_current.effects, EF_SELECTABLE) == 0
			and (ent.alpha < 1 or bit32.band(ent.effects, bit32.bor(EF_ADDITIVE, EF_NODEPTHTEST)) ~= 0)
		then
			n += 1
			continue
		end
		if ent == ignoreent then
			n += 1
			continue
		end
		local inversematrix = ent.inversematrix or zeromatrix
		matrixlib.Matrix4x4_Transform(inversematrix, start, starttransformed)
		matrixlib.Matrix4x4_Transform(inversematrix, end_, endtransformed)
		collision.Collision_ClipTrace_Box(
			trace,
			ent.model.normalmins,
			ent.model.normalmaxs,
			starttransformed,
			vec3_origin,
			vec3_origin,
			endtransformed,
			SUPERCONTENTS_SOLID,
			0,
			0,
			SUPERCONTENTS_SOLID,
			0,
			nil
		)
		if maxfrac < trace.fraction then
			n += 1
			continue
		end

		ent.model.TraceLine(
			ent.model,
			ent.frameblend,
			ent.skeleton,
			trace,
			starttransformed,
			endtransformed,
			SUPERCONTENTS_SOLID,
			0,
			0
		)

		if maxfrac > trace.fraction then
			if hitent then
				hitent[1] = n
			end
			maxfrac = R(trace.fraction)
			if normal then
				tempnormal[1], tempnormal[2], tempnormal[3] =
					trace.plane.normal[1], trace.plane.normal[2], trace.plane.normal[3]
				Matrix4x4_Transform3x3(ent.matrix or zeromatrix, tempnormal, normal)
			end
		end
		n += 1
	end
	maxfrac = bound(0, maxfrac, 1)
	--maxrealfrac = bound(0, maxrealfrac, 1);
	--if (maxfrac < 0 || maxfrac > 1) Con_Printf("fraction out of bounds %f %s:%d\n", maxfrac, __FILE__, __LINE__);
	if impact then
		for k = 1, 3 do
			impact[k] = R(start[k] + R(maxfrac * R(end_[k] - start[k])))
		end
	end
	return maxfrac
end

-- port: cl_collision.c CL_FindNonSolidLocation L79-84 @xonotic-v0.8.6
function cl_collision.CL_FindNonSolidLocation(in_: { number }, out: { number }, radius: number)
	local cl = client.cl
	-- FIXME: check multiple brush models
	if cl.worldmodel and cl.worldmodel.brush and cl.worldmodel.brush.FindNonSolidLocation then
		cl.worldmodel.brush.FindNonSolidLocation(cl.worldmodel, in_, out, radius)
	elseif cl.worldmodel and cl.worldmodel.type == "mod_brush" then
		-- (every brush model loader of model_brush.c sets Mod_Q1BSP_FindNonSolidLocation but the sprite one)
		notPorted("Mod_Q1BSP_FindNonSolidLocation (model_brush.c) in CL_FindNonSolidLocation: out stays unchanged")
	end
end

-- port: cl_collision.c CL_GetModelByIndex L86-102 @xonotic-v0.8.6
function cl_collision.CL_GetModelByIndex(modelindex: number): any
	local cl = client.cl
	if modelindex == 0 then
		return nil
	end
	if modelindex < 0 then
		modelindex = -(modelindex + 1)
		if modelindex < MAX_MODELS then
			return (cl.csqc_model_precache or {})[modelindex]
		end
	else
		if modelindex < MAX_MODELS then
			return cl.model_precache[modelindex]
		end
	end
	return nil
end
local CL_GetModelByIndex = cl_collision.CL_GetModelByIndex

-- port: cl_collision.c CL_GetModelFromEdict L104-110 @xonotic-v0.8.6 (ed: edict number, nil = NULL)
function cl_collision.CL_GetModelFromEdict(ed: number?): any
	local prog = CLVM()
	if ed == nil or prog == nil or prog.ed_free[ed] then
		return nil
	end
	return CL_GetModelByIndex(toint(EF(prog, ed, "modelindex")))
end
local CL_GetModelFromEdict = cl_collision.CL_GetModelFromEdict

-- port: cl_collision.c CL_LinkEdict L112-173 @xonotic-v0.8.6 (ent: edict number)
function cl_collision.CL_LinkEdict(ent: number)
	local prog = CLVM()
	local mins, maxs = { 0, 0, 0 }, { 0, 0, 0 }

	if ent == 0 then
		return -- don't add the world
	end

	if prog.ed_free[ent] then
		return
	end

	-- set the abs box

	local origin = EV(prog, ent, "origin")
	if EF(prog, ent, "solid") == SOLID_BSP then
		local model = CL_GetModelByIndex(toint(EF(prog, ent, "modelindex")))
		if model == nil then
			Con_Printf("edict %i: SOLID_BSP with invalid modelindex!\n", ent)

			model = CL_GetModelByIndex(0)
		end

		if model ~= nil then
			if not model.TraceBox then
				Con_DPrintf("edict %i: SOLID_BSP with non-collidable model\n", ent)
			end

			local angles, avelocity = EV(prog, ent, "angles"), EV(prog, ent, "avelocity")
			local bmins, bmaxs
			if angles[1] ~= 0 or angles[3] ~= 0 or avelocity[1] ~= 0 or avelocity[3] ~= 0 then
				bmins, bmaxs = model.rotatedmins, model.rotatedmaxs
			elseif angles[2] ~= 0 or avelocity[2] ~= 0 then
				bmins, bmaxs = model.yawmins, model.yawmaxs
			else
				bmins, bmaxs = model.normalmins, model.normalmaxs
			end
			mins[1], mins[2], mins[3] = R(origin[1] + bmins[1]), R(origin[2] + bmins[2]), R(origin[3] + bmins[3])
			maxs[1], maxs[2], maxs[3] = R(origin[1] + bmaxs[1]), R(origin[2] + bmaxs[2]), R(origin[3] + bmaxs[3])
		else
			-- SOLID_BSP with no model is valid, mainly because some QC setup code does so temporarily
			local emins, emaxs = EV(prog, ent, "mins"), EV(prog, ent, "maxs")
			mins[1], mins[2], mins[3] = R(origin[1] + emins[1]), R(origin[2] + emins[2]), R(origin[3] + emins[3])
			maxs[1], maxs[2], maxs[3] = R(origin[1] + emaxs[1]), R(origin[2] + emaxs[2]), R(origin[3] + emaxs[3])
		end
	else
		local emins, emaxs = EV(prog, ent, "mins"), EV(prog, ent, "maxs")
		mins[1], mins[2], mins[3] = R(origin[1] + emins[1]), R(origin[2] + emins[2]), R(origin[3] + emins[3])
		maxs[1], maxs[2], maxs[3] = R(origin[1] + emaxs[1]), R(origin[2] + emaxs[2]), R(origin[3] + emaxs[3])
	end

	SET_EV(prog, ent, "absmin", mins)
	SET_EV(prog, ent, "absmax", maxs)

	world.World_LinkEdict(client.cl.world, ent, mins, maxs)
end

-- port: cl_collision.c CL_GenericHitSuperContentsMask L175-199 @xonotic-v0.8.6 (passedict: edict number or nil)
function cl_collision.CL_GenericHitSuperContentsMask(passedict: number?): number
	local prog = CLVM()
	if passedict then
		local dphitcontentsmask = toint(EF(prog, passedict, "dphitcontentsmask"))
		if dphitcontentsmask ~= 0 then
			return dphitcontentsmask
		elseif EF(prog, passedict, "solid") == SOLID_SLIDEBOX then
			if bit32.band(toint(EF(prog, passedict, "flags")), FL_MONSTER) ~= 0 then
				return bit32.bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY, SUPERCONTENTS_MONSTERCLIP)
			else
				return bit32.bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY, SUPERCONTENTS_PLAYERCLIP)
			end
		elseif EF(prog, passedict, "solid") == SOLID_CORPSE then
			return bit32.bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY)
		elseif EF(prog, passedict, "solid") == SOLID_TRIGGER then
			return bit32.bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY)
		else
			return bit32.bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY, SUPERCONTENTS_CORPSE)
		end
	else
		return bit32.bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_BODY, SUPERCONTENTS_CORPSE)
	end
end

-- int *hitnetworkentity (see the header): the table the value is written to, or nil for NULL
local function hnebox(h: any): { number }?
	if typeof(h) == "table" then
		return h
	elseif h then
		return { 0 }
	end
	return nil
end
local function hneval(h: { number }?): number?
	return if h then h[1] else nil
end

-- prog->edicts as trace.ent (nil while the prog is zeroed, see the header)
local function worldedict(prog: any): number?
	return if prog ~= nil and prog.ed_free ~= nil then 0 else nil
end

-- the network player boxes (the `hitnetworkplayers` blocks): calls clip(trace, entmatrix, entinversematrix) per
-- player whose box overlaps, then the C's hitnetworkentity / CombineTraces lines
local function clipnetworkplayers(
	cliptrace: collision.trace_t,
	trace: collision.trace_t,
	clipboxmins: { number },
	clipboxmaxs: { number },
	hitnetworkentity: { number }?,
	clip: (matrixlib.matrix4x4_t, matrixlib.matrix4x4_t) -> ()
)
	local cl = client.cl
	local origin, entmins, entmaxs = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
	local entmatrix, entinversematrix = matrixlib.new(), matrixlib.new()

	-- if(IS_OLDNEXUIZ_DERIVED(gamemode)): GAME_XONOTIC is not (common.h L308)

	for i = 1, cl.maxclients do
		local ent = cl.entities[i].render

		-- don't hit ourselves
		if i == cl.playerentity then
			continue
		end

		-- don't hit players that don't exist
		local active = cl.entities_active and cl.entities_active[i]
		if not active or active == 0 then
			continue
		end
		if cl.scores[i - 1].name == "" then
			continue
		end

		-- if(IS_OLDNEXUIZ_DERIVED(gamemode)): not taken

		Matrix4x4_OriginFromMatrix(ent.matrix, origin)
		for k = 1, 3 do
			entmins[k] = R(origin[k] + cl.playerstandmins[k])
			entmaxs[k] = R(origin[k] + cl.playerstandmaxs[k])
		end
		if not BoxesOverlap(clipboxmins, clipboxmaxs, entmins, entmaxs) then
			continue
		end
		matrixlib.Matrix4x4_CreateTranslate(entmatrix, origin[1], origin[2], origin[3])
		matrixlib.Matrix4x4_CreateTranslate(entinversematrix, R(-origin[1]), R(-origin[2]), R(-origin[3]))
		clip(entmatrix, entinversematrix)
		if cliptrace.fraction > trace.fraction and hitnetworkentity then
			hitnetworkentity[1] = i
		end
		collision.Collision_CombineTraces(cliptrace, trace, nil, false)
	end

	-- skipnetworkplayers:
end

--[[
==================
CL_Move
==================
]]
-- port: cl_collision.c CL_TracePoint L206-414 @xonotic-v0.8.6 (returns a new trace_t; passedict: edict number or
-- nil; hitnetworkentity: see the header)
function cl_collision.CL_TracePoint(
	start: { number },
	type: number,
	passedict: number?,
	hitsupercontentsmask: number,
	skipsupercontentsmask: number,
	skipmaterialflagsmask: number,
	hitnetworkbrushmodels: boolean,
	hitnetworkplayers: boolean,
	hitnetworkentity_: any,
	hitcsqcentities: boolean
): (collision.trace_t, number?)
	local prog = CLVM()
	local cl = client.cl
	local trace = collision.newtrace()
	-- bounding box of entire move area
	local clipboxmins, clipboxmaxs = { 0, 0, 0 }, { 0, 0, 0 }
	-- trace results
	local cliptrace = collision.newtrace()
	-- matrices to transform into/out of other entity's space
	local matrix, imatrix = matrixlib.new(), matrixlib.new()
	-- list of entities to test for collisions
	local touchedicts = touchedicts_TracePoint
	local hitnetworkentity = hnebox(hitnetworkentity_)

	if hitnetworkentity then
		hitnetworkentity[1] = 0
	end

	-- start and end origin of move
	local clipstart = { start[1], start[2], start[3] }
	-- size when clipping against monsters
	local clipmins2 = { 0, 0, 0 }
	local clipmaxs2 = { 0, 0, 0 }

	-- clip to world
	collision.Collision_ClipPointToWorld(
		cliptrace,
		cl.worldmodel,
		clipstart,
		hitsupercontentsmask,
		skipsupercontentsmask,
		skipmaterialflagsmask
	)
	cliptrace.bmodelstartsolid = cliptrace.startsolid
	cliptrace.worldstartsolid = cliptrace.bmodelstartsolid
	if cliptrace.startsolid or cliptrace.fraction < 1 then
		cliptrace.ent = worldedict(prog)
	end
	if type == MOVE_WORLDONLY then
		return cliptrace, hneval(hitnetworkentity) -- goto finished
	end

	if type == MOVE_MISSILE then
		-- LordHavoc: modified this, was = -15, now -= 15
		for i = 1, 3 do
			clipmins2[i] = R(clipmins2[i] - 15)
			clipmaxs2[i] = R(clipmaxs2[i] + 15)
		end
	end

	-- create the bounding box of the entire move
	for i = 1, 3 do
		clipboxmins[i] = R(clipstart[i] - 1)
		clipboxmaxs[i] = R(clipstart[i] + 1)
	end

	-- debug override to test against everything
	if cvarint("sv_debugmove", 0) ~= 0 then
		local lo, hi = R(-999999999), R(999999999)
		clipboxmins[1], clipboxmins[2], clipboxmins[3] = lo, lo, lo
		clipboxmaxs[1], clipboxmaxs[2], clipboxmaxs[3] = hi, hi, hi
	end

	-- if the passedict is world, make it NULL (to avoid two checks each time)
	-- this checks prog because this function is often called without a CSQC
	-- VM context
	if prog == nil or passedict == 0 then
		passedict = nil
	end
	-- precalculate prog value for passedict for comparisons
	-- (C: PRVM_EDICT_TO_PROG(NULL) is a meaningless pointer difference; it is only compared when passedict is set)
	local passedictprog = passedict
	-- precalculate passedict's owner edict pointer for comparisons
	local traceowner = if passedict then EI(prog, passedict, "owner") else nil

	-- collide against network entities
	if hitnetworkbrushmodels then
		for i = 0, cl.num_brushmodel_entities - 1 do
			local ent = cl.entities[cl.brushmodel_entities[i]].render
			if not BoxesOverlap(clipboxmins, clipboxmaxs, ent.mins or vec3_origin, ent.maxs or vec3_origin) then
				continue
			end
			collision.Collision_ClipPointToGenericEntity(
				trace,
				ent.model,
				ent.frameblend,
				ent.skeleton,
				vec3_origin,
				vec3_origin,
				0,
				ent.matrix or zeromatrix,
				ent.inversematrix or zeromatrix,
				start,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask
			)
			if cliptrace.fraction > trace.fraction and hitnetworkentity then
				hitnetworkentity[1] = cl.brushmodel_entities[i]
			end
			collision.Collision_CombineTraces(cliptrace, trace, nil, true)
		end
	end

	-- collide against player entities
	if hitnetworkplayers then
		clipnetworkplayers(
			cliptrace,
			trace,
			clipboxmins,
			clipboxmaxs,
			hitnetworkentity,
			function(entmatrix, entinversematrix)
				collision.Collision_ClipPointToGenericEntity(
					trace,
					nil,
					nil,
					nil,
					cl.playerstandmins,
					cl.playerstandmaxs,
					SUPERCONTENTS_BODY,
					entmatrix,
					entinversematrix,
					start,
					hitsupercontentsmask,
					skipsupercontentsmask,
					skipmaterialflagsmask
				)
			end
		)
	end

	-- clip to entities
	-- because this uses World_EntitiestoBox, we know all entity boxes overlap
	-- the clip region, so we can skip culling checks in the loop below
	-- note: if prog is NULL then there won't be any linked entities
	local numtouchedicts = 0
	if hitcsqcentities and prog ~= nil then
		numtouchedicts = CL_EntitiesInBox(clipboxmins, clipboxmaxs, MAX_EDICTS, touchedicts)
		if numtouchedicts > MAX_EDICTS then
			-- this never happens
			Con_Printf("CL_EntitiesInBox returned %i edicts, max was %i\n", numtouchedicts, MAX_EDICTS)
			numtouchedicts = MAX_EDICTS
		end
	end
	for i = 0, numtouchedicts - 1 do
		local touch = touchedicts[i + 1]

		if EF(prog, touch, "solid") < SOLID_BBOX then
			continue
		end
		if type == MOVE_NOMONSTERS and EF(prog, touch, "solid") ~= SOLID_BSP then
			continue
		end

		if passedict then
			-- don't clip against self
			if passedict == touch then
				continue
			end
			-- don't clip owned entities against owner
			if traceowner == touch then
				continue
			end
			-- don't clip owner against owned entities
			if passedictprog == EI(prog, touch, "owner") then
				continue
			end
			-- don't clip points against points (they can't collide)
			if
				VectorCompare(EV(prog, touch, "mins"), EV(prog, touch, "maxs"))
				and (type ~= MOVE_MISSILE or not (bit32.band(toint(EF(prog, touch, "flags")), FL_MONSTER) ~= 0))
			then
				continue
			end
		end

		local bodysupercontents = if EF(prog, touch, "solid") == SOLID_CORPSE
			then SUPERCONTENTS_CORPSE
			else SUPERCONTENTS_BODY

		-- might interact, so do an exact clip
		local model = nil
		if toint(EF(prog, touch, "solid")) == SOLID_BSP or type == MOVE_HITMODEL then
			model = CL_GetModelFromEdict(touch)
		end
		local origin = EV(prog, touch, "origin")
		if model then
			local angles = EV(prog, touch, "angles")
			matrixlib.Matrix4x4_CreateFromQuakeEntity(
				matrix,
				origin[1],
				origin[2],
				origin[3],
				angles[1],
				angles[2],
				angles[3],
				1
			)
		else
			matrixlib.Matrix4x4_CreateTranslate(matrix, origin[1], origin[2], origin[3])
		end
		matrixlib.Matrix4x4_Invert_Simple(imatrix, matrix)
		local touchmins = EV(prog, touch, "mins")
		local touchmaxs = EV(prog, touch, "maxs")
		local _, touchframeblend, touchskeleton = prvm_cmds.EdictFrameBlend(prog, touch)
		if bit32.band(toint(EF(prog, touch, "flags")), FL_MONSTER) ~= 0 then
			collision.Collision_ClipToGenericEntity(
				trace,
				model,
				touchframeblend,
				touchskeleton,
				touchmins,
				touchmaxs,
				bodysupercontents,
				matrix,
				imatrix,
				clipstart,
				clipmins2,
				clipmaxs2,
				clipstart,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				0.0
			)
		else
			collision.Collision_ClipPointToGenericEntity(
				trace,
				model,
				touchframeblend,
				touchskeleton,
				touchmins,
				touchmaxs,
				bodysupercontents,
				matrix,
				imatrix,
				clipstart,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask
			)
		end

		if cliptrace.fraction > trace.fraction and hitnetworkentity then
			hitnetworkentity[1] = 0
		end
		collision.Collision_CombineTraces(cliptrace, trace, touch, EF(prog, touch, "solid") == SOLID_BSP)
	end

	-- finished:
	return cliptrace, hneval(hitnetworkentity)
end

--[[
==================
CL_TraceLine
==================
]]
-- port: cl_collision.c CL_TraceLine L421-632 @xonotic-v0.8.6 (returns a new trace_t; passedict: edict number or
-- nil; hitnetworkentity: see the header)
function cl_collision.CL_TraceLine(
	start: { number },
	end_: { number },
	type: number,
	passedict: number?,
	hitsupercontentsmask: number,
	skipsupercontentsmask: number,
	skipmaterialflagsmask: number,
	extend: number,
	hitnetworkbrushmodels: boolean,
	hitnetworkplayers: boolean,
	hitnetworkentity_: any,
	hitcsqcentities: boolean,
	hitsurfaces: boolean
): (collision.trace_t, number?)
	local prog = CLVM()
	local cl = client.cl
	if VectorCompare(start, end_) then
		return cl_collision.CL_TracePoint(
			start,
			type,
			passedict,
			hitsupercontentsmask,
			skipsupercontentsmask,
			skipmaterialflagsmask,
			hitnetworkbrushmodels,
			hitnetworkplayers,
			hitnetworkentity_,
			hitcsqcentities
		)
	end
	local hitnetworkentity = hnebox(hitnetworkentity_)
	local trace = collision.newtrace()
	-- bounding box of entire move area
	local clipboxmins, clipboxmaxs = { 0, 0, 0 }, { 0, 0, 0 }
	-- trace results
	local cliptrace = collision.newtrace()
	-- matrices to transform into/out of other entity's space
	local matrix, imatrix = matrixlib.new(), matrixlib.new()
	-- list of entities to test for collisions
	local touchedicts = touchedicts_TraceLine

	if hitnetworkentity then
		hitnetworkentity[1] = 0
	end

	-- start and end origin of move
	local clipstart = { start[1], start[2], start[3] }
	local clipend = { end_[1], end_[2], end_[3] }
	-- size when clipping against monsters
	local clipmins2 = { 0, 0, 0 }
	local clipmaxs2 = { 0, 0, 0 }

	-- clip to world
	collision.Collision_ClipLineToWorld(
		cliptrace,
		cl.worldmodel,
		clipstart,
		clipend,
		hitsupercontentsmask,
		skipsupercontentsmask,
		skipmaterialflagsmask,
		extend,
		hitsurfaces
	)
	cliptrace.bmodelstartsolid = cliptrace.startsolid
	cliptrace.worldstartsolid = cliptrace.bmodelstartsolid
	if cliptrace.startsolid or cliptrace.fraction < 1 then
		cliptrace.ent = worldedict(prog)
	end
	if type == MOVE_WORLDONLY then
		return cliptrace, hneval(hitnetworkentity) -- goto finished
	end

	if type == MOVE_MISSILE then
		-- LordHavoc: modified this, was = -15, now -= 15
		for i = 1, 3 do
			clipmins2[i] = R(clipmins2[i] - 15)
			clipmaxs2[i] = R(clipmaxs2[i] + 15)
		end
	end

	-- create the bounding box of the entire move (min(float, double) + float - 1 in double, stored as float)
	for i = 1, 3 do
		clipboxmins[i] = R(cmin(clipstart[i], cliptrace.endpos[i]) + clipmins2[i] - 1)
		clipboxmaxs[i] = R(cmax(clipstart[i], cliptrace.endpos[i]) + clipmaxs2[i] + 1)
	end

	-- debug override to test against everything
	if cvarint("sv_debugmove", 0) ~= 0 then
		local lo, hi = R(-999999999), R(999999999)
		clipboxmins[1], clipboxmins[2], clipboxmins[3] = lo, lo, lo
		clipboxmaxs[1], clipboxmaxs[2], clipboxmaxs[3] = hi, hi, hi
	end

	-- if the passedict is world, make it NULL (to avoid two checks each time)
	-- this checks prog because this function is often called without a CSQC
	-- VM context
	if prog == nil or passedict == 0 then
		passedict = nil
	end
	-- precalculate prog value for passedict for comparisons
	local passedictprog = passedict
	-- precalculate passedict's owner edict pointer for comparisons
	local traceowner = if passedict then EI(prog, passedict, "owner") else nil

	-- collide against network entities
	if hitnetworkbrushmodels then
		for i = 0, cl.num_brushmodel_entities - 1 do
			local ent = cl.entities[cl.brushmodel_entities[i]].render
			if not BoxesOverlap(clipboxmins, clipboxmaxs, ent.mins or vec3_origin, ent.maxs or vec3_origin) then
				continue
			end
			collision.Collision_ClipLineToGenericEntity(
				trace,
				ent.model,
				ent.frameblend,
				ent.skeleton,
				vec3_origin,
				vec3_origin,
				0,
				ent.matrix or zeromatrix,
				ent.inversematrix or zeromatrix,
				start,
				end_,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				extend,
				hitsurfaces
			)
			if cliptrace.fraction > trace.fraction and hitnetworkentity then
				hitnetworkentity[1] = cl.brushmodel_entities[i]
			end
			collision.Collision_CombineTraces(cliptrace, trace, nil, true)
		end
	end

	-- collide against player entities
	if hitnetworkplayers then
		clipnetworkplayers(
			cliptrace,
			trace,
			clipboxmins,
			clipboxmaxs,
			hitnetworkentity,
			function(entmatrix, entinversematrix)
				collision.Collision_ClipLineToGenericEntity(
					trace,
					nil,
					nil,
					nil,
					cl.playerstandmins,
					cl.playerstandmaxs,
					SUPERCONTENTS_BODY,
					entmatrix,
					entinversematrix,
					start,
					end_,
					hitsupercontentsmask,
					skipsupercontentsmask,
					skipmaterialflagsmask,
					extend,
					hitsurfaces
				)
			end
		)
	end

	-- clip to entities
	-- because this uses World_EntitiestoBox, we know all entity boxes overlap
	-- the clip region, so we can skip culling checks in the loop below
	-- note: if prog is NULL then there won't be any linked entities
	local numtouchedicts = 0
	if hitcsqcentities and prog ~= nil then
		numtouchedicts = CL_EntitiesInBox(clipboxmins, clipboxmaxs, MAX_EDICTS, touchedicts)
		if numtouchedicts > MAX_EDICTS then
			-- this never happens
			Con_Printf("CL_EntitiesInBox returned %i edicts, max was %i\n", numtouchedicts, MAX_EDICTS)
			numtouchedicts = MAX_EDICTS
		end
	end
	for i = 0, numtouchedicts - 1 do
		local touch = touchedicts[i + 1]

		if EF(prog, touch, "solid") < SOLID_BBOX then
			continue
		end
		if type == MOVE_NOMONSTERS and EF(prog, touch, "solid") ~= SOLID_BSP then
			continue
		end

		if passedict then
			-- don't clip against self
			if passedict == touch then
				continue
			end
			-- don't clip owned entities against owner
			if traceowner == touch then
				continue
			end
			-- don't clip owner against owned entities
			if passedictprog == EI(prog, touch, "owner") then
				continue
			end
			-- don't clip points against points (they can't collide)
			if
				VectorCompare(EV(prog, touch, "mins"), EV(prog, touch, "maxs"))
				and (type ~= MOVE_MISSILE or not (bit32.band(toint(EF(prog, touch, "flags")), FL_MONSTER) ~= 0))
			then
				continue
			end
		end

		local bodysupercontents = if EF(prog, touch, "solid") == SOLID_CORPSE
			then SUPERCONTENTS_CORPSE
			else SUPERCONTENTS_BODY

		-- might interact, so do an exact clip
		local model = nil
		if toint(EF(prog, touch, "solid")) == SOLID_BSP or type == MOVE_HITMODEL then
			model = CL_GetModelFromEdict(touch)
		end
		local origin = EV(prog, touch, "origin")
		if model then
			local angles = EV(prog, touch, "angles")
			matrixlib.Matrix4x4_CreateFromQuakeEntity(
				matrix,
				origin[1],
				origin[2],
				origin[3],
				angles[1],
				angles[2],
				angles[3],
				1
			)
		else
			matrixlib.Matrix4x4_CreateTranslate(matrix, origin[1], origin[2], origin[3])
		end
		matrixlib.Matrix4x4_Invert_Simple(imatrix, matrix)
		local touchmins = EV(prog, touch, "mins")
		local touchmaxs = EV(prog, touch, "maxs")
		local _, touchframeblend, touchskeleton = prvm_cmds.EdictFrameBlend(prog, touch)
		if type == MOVE_MISSILE and bit32.band(toint(EF(prog, touch, "flags")), FL_MONSTER) ~= 0 then
			collision.Collision_ClipToGenericEntity(
				trace,
				model,
				touchframeblend,
				touchskeleton,
				touchmins,
				touchmaxs,
				bodysupercontents,
				matrix,
				imatrix,
				clipstart,
				clipmins2,
				clipmaxs2,
				clipend,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				extend
			)
		else
			collision.Collision_ClipLineToGenericEntity(
				trace,
				model,
				touchframeblend,
				touchskeleton,
				touchmins,
				touchmaxs,
				bodysupercontents,
				matrix,
				imatrix,
				clipstart,
				clipend,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				extend,
				hitsurfaces
			)
		end

		if cliptrace.fraction > trace.fraction and hitnetworkentity then
			hitnetworkentity[1] = 0
		end
		collision.Collision_CombineTraces(cliptrace, trace, touch, EF(prog, touch, "solid") == SOLID_BSP)
	end

	-- finished:
	return cliptrace, hneval(hitnetworkentity)
end

--[[
==================
CL_Move
==================
]]
-- port: cl_collision.c CL_TraceBox L639-877 @xonotic-v0.8.6 (returns a new trace_t; passedict: edict number or
-- nil; hitnetworkentity: see the header)
function cl_collision.CL_TraceBox(
	start: { number },
	mins: { number },
	maxs: { number },
	end_: { number },
	type: number,
	passedict: number?,
	hitsupercontentsmask: number,
	skipsupercontentsmask: number,
	skipmaterialflagsmask: number,
	extend: number,
	hitnetworkbrushmodels: boolean,
	hitnetworkplayers: boolean,
	hitnetworkentity_: any,
	hitcsqcentities: boolean
): (collision.trace_t, number?)
	local prog = CLVM()
	local cl = client.cl
	local hullmins, hullmaxs = { 0, 0, 0 }, { 0, 0, 0 }
	if VectorCompare(mins, maxs) then
		local shiftstart = { R(start[1] + mins[1]), R(start[2] + mins[2]), R(start[3] + mins[3]) }
		local shiftend = { R(end_[1] + mins[1]), R(end_[2] + mins[2]), R(end_[3] + mins[3]) }
		local trace, hnetrace
		if VectorCompare(start, end_) then
			trace, hnetrace = cl_collision.CL_TracePoint(
				shiftstart,
				type,
				passedict,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				hitnetworkbrushmodels,
				hitnetworkplayers,
				hitnetworkentity_,
				hitcsqcentities
			)
		else
			trace, hnetrace = cl_collision.CL_TraceLine(
				shiftstart,
				shiftend,
				type,
				passedict,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				extend,
				hitnetworkbrushmodels,
				hitnetworkplayers,
				hitnetworkentity_,
				hitcsqcentities,
				false
			)
		end
		-- VectorSubtract(trace.endpos, mins, trace.endpos): double - float, stored as double
		trace.endpos[1] = trace.endpos[1] - mins[1]
		trace.endpos[2] = trace.endpos[2] - mins[2]
		trace.endpos[3] = trace.endpos[3] - mins[3]
		return trace, hnetrace
	end
	local hitnetworkentity = hnebox(hitnetworkentity_)
	local trace = collision.newtrace()
	-- bounding box of entire move area
	local clipboxmins, clipboxmaxs = { 0, 0, 0 }, { 0, 0, 0 }
	-- trace results
	local cliptrace = collision.newtrace()
	-- matrices to transform into/out of other entity's space
	local matrix, imatrix = matrixlib.new(), matrixlib.new()
	-- list of entities to test for collisions
	local touchedicts = touchedicts_TraceBox

	if hitnetworkentity then
		hitnetworkentity[1] = 0
	end

	-- start and end origin of move
	local clipstart = { start[1], start[2], start[3] }
	local clipend = { end_[1], end_[2], end_[3] }
	-- size of the moving object
	local clipmins = { mins[1], mins[2], mins[3] }
	local clipmaxs = { maxs[1], maxs[2], maxs[3] }
	-- size when clipping against monsters
	local clipmins2 = { mins[1], mins[2], mins[3] }
	local clipmaxs2 = { maxs[1], maxs[2], maxs[3] }

	-- clip to world
	collision.Collision_ClipToWorld(
		cliptrace,
		cl.worldmodel,
		clipstart,
		clipmins,
		clipmaxs,
		clipend,
		hitsupercontentsmask,
		skipsupercontentsmask,
		skipmaterialflagsmask,
		extend
	)
	cliptrace.bmodelstartsolid = cliptrace.startsolid
	cliptrace.worldstartsolid = cliptrace.bmodelstartsolid
	if cliptrace.startsolid or cliptrace.fraction < 1 then
		cliptrace.ent = worldedict(prog)
	end
	if type == MOVE_WORLDONLY then
		return cliptrace, hneval(hitnetworkentity) -- goto finished
	end

	if type == MOVE_MISSILE then
		-- LordHavoc: modified this, was = -15, now -= 15
		for i = 1, 3 do
			clipmins2[i] = R(clipmins2[i] - 15)
			clipmaxs2[i] = R(clipmaxs2[i] + 15)
		end
	end

	-- get adjusted box for bmodel collisions if the world is q1bsp or hlbsp
	if cl.worldmodel and cl.worldmodel.brush.RoundUpToHullSize then
		cl.worldmodel.brush.RoundUpToHullSize(cl.worldmodel, clipmins, clipmaxs, hullmins, hullmaxs)
	else
		hullmins[1], hullmins[2], hullmins[3] = clipmins[1], clipmins[2], clipmins[3]
		hullmaxs[1], hullmaxs[2], hullmaxs[3] = clipmaxs[1], clipmaxs[2], clipmaxs[3]
	end

	-- create the bounding box of the entire move (min(float, double) + float - 1 in double, stored as float)
	for i = 1, 3 do
		clipboxmins[i] = R(cmin(clipstart[i], cliptrace.endpos[i]) + cmin(hullmins[i], clipmins2[i]) - 1)
		clipboxmaxs[i] = R(cmax(clipstart[i], cliptrace.endpos[i]) + cmax(hullmaxs[i], clipmaxs2[i]) + 1)
	end

	-- debug override to test against everything
	if cvarint("sv_debugmove", 0) ~= 0 then
		local lo, hi = R(-999999999), R(999999999)
		clipboxmins[1], clipboxmins[2], clipboxmins[3] = lo, lo, lo
		clipboxmaxs[1], clipboxmaxs[2], clipboxmaxs[3] = hi, hi, hi
	end

	-- if the passedict is world, make it NULL (to avoid two checks each time)
	-- this checks prog because this function is often called without a CSQC
	-- VM context
	if prog == nil or passedict == 0 then
		passedict = nil
	end
	-- precalculate prog value for passedict for comparisons
	local passedictprog = passedict
	-- figure out whether this is a point trace for comparisons
	local pointtrace = VectorCompare(clipmins, clipmaxs)
	-- precalculate passedict's owner edict pointer for comparisons
	local traceowner = if passedict then EI(prog, passedict, "owner") else nil

	-- collide against network entities
	if hitnetworkbrushmodels then
		for i = 0, cl.num_brushmodel_entities - 1 do
			local ent = cl.entities[cl.brushmodel_entities[i]].render
			if not BoxesOverlap(clipboxmins, clipboxmaxs, ent.mins or vec3_origin, ent.maxs or vec3_origin) then
				continue
			end
			collision.Collision_ClipToGenericEntity(
				trace,
				ent.model,
				ent.frameblend,
				ent.skeleton,
				vec3_origin,
				vec3_origin,
				0,
				ent.matrix or zeromatrix,
				ent.inversematrix or zeromatrix,
				start,
				mins,
				maxs,
				end_,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				extend
			)
			if cliptrace.fraction > trace.fraction and hitnetworkentity then
				hitnetworkentity[1] = cl.brushmodel_entities[i]
			end
			collision.Collision_CombineTraces(cliptrace, trace, nil, true)
		end
	end

	-- collide against player entities
	if hitnetworkplayers then
		clipnetworkplayers(
			cliptrace,
			trace,
			clipboxmins,
			clipboxmaxs,
			hitnetworkentity,
			function(entmatrix, entinversematrix)
				collision.Collision_ClipToGenericEntity(
					trace,
					nil,
					nil,
					nil,
					cl.playerstandmins,
					cl.playerstandmaxs,
					SUPERCONTENTS_BODY,
					entmatrix,
					entinversematrix,
					start,
					mins,
					maxs,
					end_,
					hitsupercontentsmask,
					skipsupercontentsmask,
					skipmaterialflagsmask,
					extend
				)
			end
		)
	end

	-- clip to entities
	-- because this uses World_EntitiestoBox, we know all entity boxes overlap
	-- the clip region, so we can skip culling checks in the loop below
	-- note: if prog is NULL then there won't be any linked entities
	local numtouchedicts = 0
	if hitcsqcentities and prog ~= nil then
		numtouchedicts = CL_EntitiesInBox(clipboxmins, clipboxmaxs, MAX_EDICTS, touchedicts)
		if numtouchedicts > MAX_EDICTS then
			-- this never happens
			Con_Printf("CL_EntitiesInBox returned %i edicts, max was %i\n", numtouchedicts, MAX_EDICTS)
			numtouchedicts = MAX_EDICTS
		end
	end
	for i = 0, numtouchedicts - 1 do
		local touch = touchedicts[i + 1]

		if EF(prog, touch, "solid") < SOLID_BBOX then
			continue
		end
		if type == MOVE_NOMONSTERS and EF(prog, touch, "solid") ~= SOLID_BSP then
			continue
		end

		if passedict then
			-- don't clip against self
			if passedict == touch then
				continue
			end
			-- don't clip owned entities against owner
			if traceowner == touch then
				continue
			end
			-- don't clip owner against owned entities
			if passedictprog == EI(prog, touch, "owner") then
				continue
			end
			-- don't clip points against points (they can't collide)
			if
				pointtrace
				and VectorCompare(EV(prog, touch, "mins"), EV(prog, touch, "maxs"))
				and (type ~= MOVE_MISSILE or not (bit32.band(toint(EF(prog, touch, "flags")), FL_MONSTER) ~= 0))
			then
				continue
			end
		end

		local bodysupercontents = if EF(prog, touch, "solid") == SOLID_CORPSE
			then SUPERCONTENTS_CORPSE
			else SUPERCONTENTS_BODY

		-- might interact, so do an exact clip
		local model = nil
		if toint(EF(prog, touch, "solid")) == SOLID_BSP or type == MOVE_HITMODEL then
			model = CL_GetModelFromEdict(touch)
		end
		local origin = EV(prog, touch, "origin")
		if model then
			local angles = EV(prog, touch, "angles")
			matrixlib.Matrix4x4_CreateFromQuakeEntity(
				matrix,
				origin[1],
				origin[2],
				origin[3],
				angles[1],
				angles[2],
				angles[3],
				1
			)
		else
			matrixlib.Matrix4x4_CreateTranslate(matrix, origin[1], origin[2], origin[3])
		end
		matrixlib.Matrix4x4_Invert_Simple(imatrix, matrix)
		local touchmins = EV(prog, touch, "mins")
		local touchmaxs = EV(prog, touch, "maxs")
		local _, touchframeblend, touchskeleton = prvm_cmds.EdictFrameBlend(prog, touch)
		if bit32.band(toint(EF(prog, touch, "flags")), FL_MONSTER) ~= 0 then
			collision.Collision_ClipToGenericEntity(
				trace,
				model,
				touchframeblend,
				touchskeleton,
				touchmins,
				touchmaxs,
				bodysupercontents,
				matrix,
				imatrix,
				clipstart,
				clipmins2,
				clipmaxs2,
				clipend,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				extend
			)
		else
			collision.Collision_ClipToGenericEntity(
				trace,
				model,
				touchframeblend,
				touchskeleton,
				touchmins,
				touchmaxs,
				bodysupercontents,
				matrix,
				imatrix,
				clipstart,
				clipmins,
				clipmaxs,
				clipend,
				hitsupercontentsmask,
				skipsupercontentsmask,
				skipmaterialflagsmask,
				extend
			)
		end

		if cliptrace.fraction > trace.fraction and hitnetworkentity then
			hitnetworkentity[1] = 0
		end
		collision.Collision_CombineTraces(cliptrace, trace, touch, EF(prog, touch, "solid") == SOLID_BSP)
	end

	-- finished:
	return cliptrace
end

-- collision.c Collision_Cache_ClipLineToWorldSurfaces / Collision_Cache_ClipLineToGenericEntitySurfaces: not in
-- engine/collision.luau yet (the trace cache); until they are, the trace is the cleared trace of a miss
local function Collision_Cache_ClipLineToWorldSurfaces(trace: collision.trace_t, model: any, ...: any)
	local f = (collision :: any).Collision_Cache_ClipLineToWorldSurfaces
	if f then
		f(trace, model, ...)
		return
	end
	notPorted("Collision_Cache_ClipLineToWorldSurfaces (collision.c trace cache) in CL_Cache_TraceLineSurfaces")
	collision.cleartrace(trace)
	trace.fraction = 1
end
local function Collision_Cache_ClipLineToGenericEntitySurfaces(trace: collision.trace_t, model: any, ...: any)
	local f = (collision :: any).Collision_Cache_ClipLineToGenericEntitySurfaces
	if f then
		f(trace, model, ...)
		return
	end
	notPorted("Collision_Cache_ClipLineToGenericEntitySurfaces (collision.c trace cache) in CL_Cache_TraceLineSurfaces")
	collision.cleartrace(trace)
	trace.fraction = 1
end

--[[
==================
CL_Cache_TraceLine
==================
]]
-- port: cl_collision.c CL_Cache_TraceLineSurfaces L884-975 @xonotic-v0.8.6 (returns a new trace_t)
function cl_collision.CL_Cache_TraceLineSurfaces(
	start: { number },
	end_: { number },
	type: number,
	hitsupercontentsmask: number,
	skipsupercontentsmask: number,
	skipmaterialflagsmask: number
): collision.trace_t
	local prog = CLVM()
	local cl = client.cl
	local trace = collision.newtrace()
	-- bounding box of entire move area
	local clipboxmins, clipboxmaxs = { 0, 0, 0 }, { 0, 0, 0 }
	-- trace results
	local cliptrace = collision.newtrace()
	-- matrices to transform into/out of other entity's space
	local matrix, imatrix = matrixlib.new(), matrixlib.new()
	-- list of entities to test for collisions
	local touchedicts = touchedicts_Cache

	-- start and end origin of move
	local clipstart = { start[1], start[2], start[3] }
	local clipend = { end_[1], end_[2], end_[3] }

	-- clip to world
	Collision_Cache_ClipLineToWorldSurfaces(
		cliptrace,
		cl.worldmodel,
		clipstart,
		clipend,
		hitsupercontentsmask,
		skipsupercontentsmask,
		skipmaterialflagsmask
	)
	cliptrace.bmodelstartsolid = cliptrace.startsolid
	cliptrace.worldstartsolid = cliptrace.bmodelstartsolid
	if cliptrace.startsolid or cliptrace.fraction < 1 then
		cliptrace.ent = worldedict(prog)
	end
	if type == MOVE_WORLDONLY then
		return cliptrace -- goto finished
	end

	-- create the bounding box of the entire move
	for i = 1, 3 do
		clipboxmins[i] = R(cmin(clipstart[i], cliptrace.endpos[i]) - 1)
		clipboxmaxs[i] = R(cmax(clipstart[i], cliptrace.endpos[i]) + 1)
	end

	-- if the passedict is world, make it NULL (to avoid two checks each time)
	-- this checks prog because this function is often called without a CSQC
	-- VM context

	-- collide against network entities
	for i = 0, cl.num_brushmodel_entities - 1 do
		local ent = cl.entities[cl.brushmodel_entities[i]].render
		if not BoxesOverlap(clipboxmins, clipboxmaxs, ent.mins or vec3_origin, ent.maxs or vec3_origin) then
			continue
		end
		Collision_Cache_ClipLineToGenericEntitySurfaces(
			trace,
			ent.model,
			ent.matrix or zeromatrix,
			ent.inversematrix or zeromatrix,
			start,
			end_,
			hitsupercontentsmask,
			skipsupercontentsmask,
			skipmaterialflagsmask
		)
		collision.Collision_CombineTraces(cliptrace, trace, nil, true)
	end

	-- clip to entities
	-- because this uses World_EntitiestoBox, we know all entity boxes overlap
	-- the clip region, so we can skip culling checks in the loop below
	-- note: if prog is NULL then there won't be any linked entities
	local numtouchedicts = 0
	if prog ~= nil then
		numtouchedicts = CL_EntitiesInBox(clipboxmins, clipboxmaxs, MAX_EDICTS, touchedicts)
		if numtouchedicts > MAX_EDICTS then
			-- this never happens
			Con_Printf("CL_EntitiesInBox returned %i edicts, max was %i\n", numtouchedicts, MAX_EDICTS)
			numtouchedicts = MAX_EDICTS
		end
	end
	for i = 0, numtouchedicts - 1 do
		local touch = touchedicts[i + 1]
		-- might interact, so do an exact clip
		-- only hit entity models, not collision shapes
		local model = CL_GetModelFromEdict(touch)
		if not model then
			continue
		end
		-- animated models are not suitable for caching
		local _, frameblend, skeleton = prvm_cmds.EdictFrameBlend(prog, touch)
		if
			(frameblend and (frameblend[1].lerp ~= 1.0 or frameblend[1].subframe ~= 0)) or skeleton.relativetransforms
		then
			continue
		end
		if type == MOVE_NOMONSTERS and EF(prog, touch, "solid") ~= SOLID_BSP then
			continue
		end
		local origin, angles = EV(prog, touch, "origin"), EV(prog, touch, "angles")
		matrixlib.Matrix4x4_CreateFromQuakeEntity(
			matrix,
			origin[1],
			origin[2],
			origin[3],
			angles[1],
			angles[2],
			angles[3],
			1
		)
		matrixlib.Matrix4x4_Invert_Simple(imatrix, matrix)
		Collision_Cache_ClipLineToGenericEntitySurfaces(
			trace,
			model,
			matrix,
			imatrix,
			clipstart,
			clipend,
			hitsupercontentsmask,
			skipsupercontentsmask,
			skipmaterialflagsmask
		)
		collision.Collision_CombineTraces(cliptrace, trace, touch, EF(prog, touch, "solid") == SOLID_BSP)
	end

	-- finished:
	return cliptrace
end

return cl_collision
