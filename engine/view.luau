--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces view.c; GPLv2 or later, see engine/cvar.luau)
]]
--[[
	Port of view.c @xonotic-v0.8.6 (player eye positioning), the whole file in C order: V_CalcRoll,
	V_StartPitchDrift, V_StopPitchDrift, V_DriftPitch, V_ParseDamage (the state part: engine/cl_parse.luau reads
	the message and calls CL_VM_UpdateDmgGlobals, then reaches this through cl_parse.hooks.V_ParseDamage(armor,
	blood, from)), V_cshift_f, V_BonusFlash_f, lowpass / highpass helpers, V_CalcRefdefUsing, V_CalcRefdef,
	V_FadeViewFlashs, V_CalcViewBlend, V_Init. (view.c 0.8.6 has no V_CalcIntermissionRefdef or
	V_MakeViewIsometric.)
	The cvars of view.c are registered on every host by host.Host_Init_Dedicated (V_Init's part of
	engine/_port/sv_init_defs.luau); they are read by name each time. The commands v_cshift / bf / centerview are
	registered with this module's functions (host_cmd.PORTED, set when this module loads).
	State: v_dmg_time / v_dmg_roll / v_dmg_pitch, v_cshift and V_CalcRefdefUsing's static viewheightavg are
	view.state.*; the client.h members are in client.cl. Outputs of V_CalcRefdefUsing: render.r_refdef.view.matrix,
	the viewmodel matrices (cl_main.c's viewmodelmatrix_nobob / viewmodelmatrix_withbob, the same tables as
	engine/clvm_cmds.luau's: cl_main.viewmodelmatrix(name)), cl.csqc_vieworiginfromengine /
	csqc_viewanglesfromengine / csqc_viewmodelmatrixfromengine.
	Matrix4x4_QuakeToDuke3D (v_yshearing > 0) needs AngleVectorsDuke3DFLU, which is not ported: logged.
	Image_LinearFloatFromsRGB (vid.sRGB3D) is image.c: logged.
]]
local client = require("./client")
local cmd = require("./cmd")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local host_cmd = require("./host_cmd")
local libc = require("./_port/libc")
local libm = require("./_port/libm")
local mathlib = require("./mathlib")
local matrixlib = require("./matrixlib")

local view = {}

local R = f32.round
local toint = libc.toint
local band, bor = bit32.band, bit32.bor
local AngleVectors = mathlib.AngleVectors
local DotProduct = mathlib.DotProduct

local M_PI = 3.14159265358979323846 -- mathlib.h L28
local PITCH, YAW, ROLL = 1, 2, 3 -- mathlib.h (C 0, 1, 2)
local SIGNONS = client.SIGNONS
local STAT_HEALTH, STAT_ITEMS, STAT_VIEWHEIGHT = 0, 15, 16 -- quakedef.h
local IT_INVISIBILITY, IT_INVULNERABILITY, IT_SUIT, IT_QUAD = 524288, 1048576, 2097152, 4194304 -- quakedef.h
local CSHIFT_CONTENTS, CSHIFT_DAMAGE, CSHIFT_BONUS, CSHIFT_POWERUP, CSHIFT_VCSHIFT = 0, 1, 2, 3, 4 -- client.h
local NUM_CSHIFTS = client.NUM_CSHIFTS
local MOVE_NOMONSTERS, MOVE_WORLDONLY = 1, 3 -- world.h
local SUPERCONTENTS_SOLID, SUPERCONTENTS_WATER, SUPERCONTENTS_SLIME, SUPERCONTENTS_LAVA = 0x01, 0x02, 0x04, 0x08
local SUPERCONTENTS_SKY = 0x10 -- bspfile.h
local SUPERCONTENTS_LIQUIDSMASK = bor(SUPERCONTENTS_LAVA, SUPERCONTENTS_SLIME, SUPERCONTENTS_WATER)
-- model_brush.h MATERIALFLAGMASK_TRANSLUCENT: WATERALPHA | SKY | NODRAW | ALPHATEST | BLENDED | WATERSHADER |
-- REFRACTION
local MATERIALFLAGMASK_TRANSLUCENT = bor(0x10, 0x80, 0x200, 0x800, 0x1000, 0x40000, 0x80000)
local PROTOCOL_QUAKEWORLD = common.PROTOCOL.QUAKEWORLD

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end

local function cvval(name: string, dflt: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.value else dflt
end
local function cvint(name: string, dflt: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.integer else dflt
end

-- bound / min / max of mathlib.h (the second operand on ties, NaN goes to min)
local function bound(mn: number, num: number, mx: number): number
	return if num >= mn then (if num < mx then num else mx) else mn
end

-- view.c globals
view.state = {
	v_dmg_time = 0, -- float
	v_dmg_roll = 0, -- float
	v_dmg_pitch = 0, -- float
	v_cshift = { destcolor = { 0, 0, 0 }, percent = 0, alphafade = 0 }, -- static cshift_t v_cshift
	viewheightavg = 0, -- static float viewheightavg (V_CalcRefdefUsing)
}

function view.reset_state()
	local s = view.state
	s.v_dmg_time, s.v_dmg_roll, s.v_dmg_pitch = 0, 0, 0
	s.v_cshift.destcolor[1], s.v_cshift.destcolor[2], s.v_cshift.destcolor[3] = 0, 0, 0
	s.v_cshift.percent, s.v_cshift.alphafade = 0, 0
	s.viewheightavg = 0
end

local function REFDEF(): any
	return lazy("render").r_refdef
end
-- cl_main.c's viewmodelmatrix_nobob / viewmodelmatrix_withbob
local function VMMATRIX(name: string): any
	return lazy("cl_main").viewmodelmatrix(name)
end
local function Matrix4x4_QuakeToDuke3D(_in: any, _out: any, _maxShearAngle: number)
	notPorted("Matrix4x4_QuakeToDuke3D (matrixlib.c, needs AngleVectorsDuke3DFLU; v_yshearing > 0)")
end

--[[
===============
V_CalcRoll

Used by view and sv_user
===============
]]
-- port: view.c V_CalcRoll L129-150 @xonotic-v0.8.6
function view.V_CalcRoll(angles: { number }, velocity: { number }): number
	local right = { 0, 0, 0 }
	local sign
	local side
	local value

	AngleVectors(angles, nil, right, nil)
	side = DotProduct(velocity, right)
	sign = if side < 0 then -1 else 1
	side = math.abs(side)

	value = cvval("cl_rollangle", 2)

	if side < cvval("cl_rollspeed", 200) then
		side = R(R(side * value) / cvval("cl_rollspeed", 200))
	else
		side = value
	end

	return R(side * sign)
end

-- port: view.c V_StartPitchDrift L152-163 @xonotic-v0.8.6
function view.V_StartPitchDrift()
	local cl = client.cl
	if cl.laststop == cl.time then
		return -- something else is keeping it from drifting
	end

	if cl.nodrift or cl.pitchvel == 0 then
		cl.pitchvel = cvval("v_centerspeed", 500)
		cl.nodrift = false
		cl.driftmove = 0
	end
end

-- port: view.c V_StopPitchDrift L165-170 @xonotic-v0.8.6
function view.V_StopPitchDrift()
	local cl = client.cl
	cl.laststop = cl.time
	cl.nodrift = true
	cl.pitchvel = 0
end

--[[
===============
V_DriftPitch

Moves the client pitch angle towards cl.idealpitch sent by the server.

If the user is adjusting pitch manually, either with lookup/lookdown,
mlook and mouse, or klook and keyboard, pitch drifting is constantly stopped.

Drifting is enabled when the center view key is hit, mlook is released and
lookspring is non 0, or when
===============
]]
-- port: view.c V_DriftPitch L185-240 @xonotic-v0.8.6
function view.V_DriftPitch()
	local cl, cls = client.cl, client.cls
	local delta, move

	if lazy("cl_main").noclip_anglehack or not cl.onground or cls.demoplayback then
		cl.driftmove = 0
		cl.pitchvel = 0
		return
	end

	-- don't count small mouse motion
	if cl.nodrift then
		if math.abs(cl.cmd.forwardmove) < cvval("cl_forwardspeed", 400) then
			cl.driftmove = 0
		else
			cl.driftmove = R(cl.driftmove + cl.realframetime)
		end

		if cl.driftmove > cvval("v_centermove", 0.15) then
			view.V_StartPitchDrift()
		end
		return
	end

	delta = R(cl.idealpitch - cl.viewangles[PITCH])

	if delta == 0 then
		cl.pitchvel = 0
		return
	end

	move = R(cl.realframetime * cl.pitchvel)
	cl.pitchvel = R(cl.pitchvel + cl.realframetime * cvval("v_centerspeed", 500))

	if delta > 0 then
		if move > delta then
			cl.pitchvel = 0
			move = delta
		end
		cl.viewangles[PITCH] = R(cl.viewangles[PITCH] + move)
	elseif delta < 0 then
		if move > -delta then
			cl.pitchvel = 0
			move = -delta
		end
		cl.viewangles[PITCH] = R(cl.viewangles[PITCH] - move)
	end
end

--[[
==============================================================================

						SCREEN FLASHES

==============================================================================
]]

--[[
===============
V_ParseDamage
===============
]]
-- port: view.c V_ParseDamage L257-316 @xonotic-v0.8.6
-- (the part after the message reads and CL_VM_UpdateDmgGlobals, which engine/cl_parse.luau does: armor, blood
-- and from are the values it read)
function view.V_ParseDamage(armor: number, blood: number, from: { number })
	local cl = client.cl
	local s = view.state
	local localfrom = { 0, 0, 0 }
	local ent
	local count

	count = R(blood * 0.5 + armor * 0.5)
	if count < 10 then
		count = 10
	end

	cl.faceanimtime = R(cl.time + 0.2) -- put sbar face into pain frame

	local dmg = cl.cshifts[CSHIFT_DAMAGE]
	dmg.percent = R(dmg.percent + R(3 * count))
	dmg.alphafade = 150
	if dmg.percent < 0 then
		dmg.percent = 0
	end
	if dmg.percent > 150 then
		dmg.percent = 150
	end

	if armor > blood then
		dmg.destcolor[1], dmg.destcolor[2], dmg.destcolor[3] = 200, 100, 100
	elseif armor ~= 0 then
		dmg.destcolor[1], dmg.destcolor[2], dmg.destcolor[3] = 220, 50, 50
	else
		dmg.destcolor[1], dmg.destcolor[2], dmg.destcolor[3] = 255, 0, 0
	end

	-- calculate view angle kicks
	if cl.entities[cl.viewentity].state_current.active ~= 0 then
		ent = cl.entities[cl.viewentity]
		matrixlib.Matrix4x4_Transform(ent.render.inversematrix or matrixlib.new(), from, localfrom)
		mathlib.VectorNormalize(localfrom)
		s.v_dmg_pitch = R(R(count * localfrom[1]) * cvval("v_kickpitch", 0.6))
		s.v_dmg_roll = R(R(count * localfrom[2]) * cvval("v_kickroll", 0.6))
		s.v_dmg_time = cvval("v_kicktime", 0.5)
	end
end

--[[
==================
V_cshift_f
==================
]]
-- port: view.c V_cshift_f L325-331 @xonotic-v0.8.6
function view.V_cshift_f()
	local v_cshift = view.state.v_cshift
	v_cshift.destcolor[1] = R(libc.atof(cmd.Cmd_Argv(1)))
	v_cshift.destcolor[2] = R(libc.atof(cmd.Cmd_Argv(2)))
	v_cshift.destcolor[3] = R(libc.atof(cmd.Cmd_Argv(3)))
	v_cshift.percent = R(libc.atof(cmd.Cmd_Argv(4)))
end

--[[
==================
V_BonusFlash_f

When you run over an item, the server sends this command
==================
]]
-- port: view.c V_BonusFlash_f L341-367 @xonotic-v0.8.6
function view.V_BonusFlash_f()
	local b = client.cl.cshifts[CSHIFT_BONUS]
	local argc = cmd.Cmd_Argc()
	if argc == 1 then
		b.destcolor[1] = 215
		b.destcolor[2] = 186
		b.destcolor[3] = 69
		b.percent = 50
		b.alphafade = 100
	elseif argc >= 4 and argc <= 6 then
		b.destcolor[1] = R(libc.atof(cmd.Cmd_Argv(1)) * 255)
		b.destcolor[2] = R(libc.atof(cmd.Cmd_Argv(2)) * 255)
		b.destcolor[3] = R(libc.atof(cmd.Cmd_Argv(3)) * 255)
		if argc >= 5 then
			b.percent = R(libc.atof(cmd.Cmd_Argv(4)) * 255) -- yes, these are HEXADECIMAL percent ;)
		else
			b.percent = 50
		end
		if argc >= 6 then
			b.alphafade = R(libc.atof(cmd.Cmd_Argv(5)) * 255)
		else
			b.alphafade = 100
		end
	else
		console.Con_Printf("usage:\nbf, or bf R G B [A [alphafade]]\n")
	end
end

--[[
==============================================================================

						VIEW RENDERING

==============================================================================
]]

-- port: view.c lowpass L394-398 @xonotic-v0.8.6 (store: { table, index })
local function lowpass(value: number, frac: number, store: { number }, k: number): number
	frac = bound(0, frac, 1)
	store[k] = R(R(store[k] * R(1 - frac)) + R(value * frac))
	return store[k]
end

-- port: view.c lowpass_limited L400-404 @xonotic-v0.8.6
local function lowpass_limited(value: number, frac: number, limit: number, store: { number }, k: number): number
	lowpass(value, frac, store, k)
	store[k] = bound(R(value - limit), store[k], R(value + limit))
	return store[k]
end

-- port: view.c highpass L406-409 @xonotic-v0.8.6
local function highpass(value: number, frac: number, store: { number }, k: number): number
	return R(value - lowpass(value, frac, store, k))
end

-- port: view.c highpass_limited L411-414 @xonotic-v0.8.6
local function highpass_limited(value: number, frac: number, limit: number, store: { number }, k: number): number
	return R(value - lowpass_limited(value, frac, limit, store, k))
end

-- port: view.c lowpass3 L416-421 @xonotic-v0.8.6
local function lowpass3(
	value: { number },
	fracx: number,
	fracy: number,
	fracz: number,
	store: { number },
	out: { number }
)
	out[1] = lowpass(value[1], fracx, store, 1)
	out[2] = lowpass(value[2], fracy, store, 2)
	out[3] = lowpass(value[3], fracz, store, 3)
end

-- port: view.c highpass3 L423-428 @xonotic-v0.8.6
local function highpass3(
	value: { number },
	fracx: number,
	fracy: number,
	fracz: number,
	store: { number },
	out: { number }
)
	out[1] = highpass(value[1], fracx, store, 1)
	out[2] = highpass(value[2], fracy, store, 2)
	out[3] = highpass(value[3], fracz, store, 3)
end

-- port: view.c highpass3_limited L430-435 @xonotic-v0.8.6
local function highpass3_limited(
	value: { number },
	fracx: number,
	limitx: number,
	fracy: number,
	limity: number,
	fracz: number,
	limitz: number,
	store: { number },
	out: { number }
)
	out[1] = highpass_limited(value[1], fracx, limitx, store, 1)
	out[2] = highpass_limited(value[2], fracy, limity, store, 2)
	out[3] = highpass_limited(value[3], fracz, limitz, store, 3)
end

-- CL_TraceLine(start, end, MOVE_NOMONSTERS, NULL, mask, 0, MATERIALFLAGMASK_TRANSLUCENT,
-- collision_extendmovelength.value, true, false, NULL, false, true) of the view code
local function viewtrace(start: { number }, end_: { number }, mask: number): any
	return lazy("cl_collision").CL_TraceLine(
		start,
		end_,
		MOVE_NOMONSTERS,
		nil,
		mask,
		0,
		MATERIALFLAGMASK_TRANSLUCENT,
		lazy("collision").cv.collision_extendmovelength.value,
		true,
		false,
		nil,
		false,
		true
	)
end

--[[
	State:
	  cl.bob2_smooth, cl.bobfall_speed, cl.bobfall_swing, cl.gunangles_adjustment_highpass,
	  cl.gunangles_adjustment_lowpass, cl.gunangles_highpass, cl.gunangles_prev, cl.gunorg_adjustment_highpass,
	  cl.gunorg_adjustment_lowpass, cl.gunorg_highpass, cl.gunorg_prev, cl.hitgroundtime, cl.lastongroundtime,
	  cl.oldongrounbd, cl.stairsmoothtime, cl.stairsmoothz, cl.calcrefdef_prevtime
	Extra input:
	  cl.movecmd[0].time, cl.movevars_stepheight, cl.movevars_timescale, cl.oldtime, cl.punchangle,
	  cl.punchvector, cl.qw_intermission_angles, cl.qw_intermission_origin, cl.qw_weaponkick, cls.protocol, cl.time
	Output:
	  cl.csqc_viewanglesfromengine, cl.csqc_viewmodelmatrixfromengine, cl.csqc_vieworiginfromengine,
	  r_refdef.view.matrix, viewmodelmatrix_nobob, viewmodelmatrix_withbob
]]
-- port: view.c V_CalcRefdefUsing L476-920 @xonotic-v0.8.6
-- (the #if 0 camera box / eyebox blocks are not compiled; the #if 1 trace branches are the ones ported)
function view.V_CalcRefdefUsing(
	entrendermatrix: any,
	clviewangles: { number },
	teleported: boolean,
	clonground: boolean,
	clcmdjump: boolean,
	clstatsviewheight: number,
	cldead: boolean,
	clintermission: boolean,
	clvelocity: { number }
)
	local cl, cls = client.cl, client.cls
	local s = view.state
	local r_refdef = REFDEF()
	local vieworg, viewangles = { 0, 0, 0 }, { 0, 0, 0 }
	local smoothtime
	local gunorg, gunangles = { 0, 0, 0 }, { 0, 0, 0 }
	local tmpmatrix = matrixlib.new()
	local viewheight
	local trace
	local viewmodelmatrix_nobob, viewmodelmatrix_withbob = VMMATRIX("nobob"), VMMATRIX("withbob")
	local viewmodelscale = cvval("cl_viewmodel_scale", 1)
	local yshearing = cvval("v_yshearing", 0)

	-- react to clonground state changes (for gun bob)
	if clonground then
		if not cl.oldonground then
			cl.hitgroundtime = cl.movecmd[1].time
		end
		cl.lastongroundtime = cl.movecmd[1].time
	end
	cl.oldonground = clonground
	cl.calcrefdef_prevtime = if cl.calcrefdef_prevtime > cl.oldtime then cl.calcrefdef_prevtime else cl.oldtime

	gunangles[1], gunangles[2], gunangles[3] = 0, 0, 0
	gunorg[1], gunorg[2], gunorg[3] = 0, 0, 0
	matrixlib.Matrix4x4_Copy(viewmodelmatrix_nobob, matrixlib.identitymatrix)
	matrixlib.Matrix4x4_Copy(viewmodelmatrix_withbob, matrixlib.identitymatrix)
	matrixlib.Matrix4x4_Copy(r_refdef.view.matrix, matrixlib.identitymatrix)

	-- player can look around, so take the origin from the entity,
	-- and the angles from the input system
	lazy("prvm_cmds").Matrix4x4_OriginFromMatrix(entrendermatrix, vieworg)
	viewangles[1], viewangles[2], viewangles[3] = clviewangles[1], clviewangles[2], clviewangles[3]

	-- calculate how much time has passed since the last V_CalcRefdef
	smoothtime = R(bound(0, cl.time - cl.stairsmoothtime, 0.1))
	cl.stairsmoothtime = cl.time

	-- fade damage flash
	if s.v_dmg_time > 0 then
		s.v_dmg_time = R(s.v_dmg_time - bound(0, smoothtime, 0.1))
	end

	if clintermission then
		-- entity is a fixed camera, just copy the matrix
		if cls.protocol == PROTOCOL_QUAKEWORLD then
			matrixlib.Matrix4x4_CreateFromQuakeEntity(
				r_refdef.view.matrix,
				cl.qw_intermission_origin[1],
				cl.qw_intermission_origin[2],
				cl.qw_intermission_origin[3],
				cl.qw_intermission_angles[1],
				cl.qw_intermission_angles[2],
				cl.qw_intermission_angles[3],
				1
			)
		else
			matrixlib.Matrix4x4_Copy(r_refdef.view.matrix, entrendermatrix)
			matrixlib.Matrix4x4_AdjustOrigin(r_refdef.view.matrix, 0, 0, clstatsviewheight)
		end
		if yshearing > 0 then
			Matrix4x4_QuakeToDuke3D(r_refdef.view.matrix, r_refdef.view.matrix, yshearing)
		end
		matrixlib.Matrix4x4_Copy(viewmodelmatrix_nobob, r_refdef.view.matrix)
		lazy("prvm_cmds").Matrix4x4_ConcatScale(viewmodelmatrix_nobob, viewmodelscale)
		matrixlib.Matrix4x4_Copy(viewmodelmatrix_withbob, viewmodelmatrix_nobob)

		local vo, va = cl.csqc_vieworiginfromengine, cl.csqc_viewanglesfromengine
		vo[1], vo[2], vo[3] = vieworg[1], vieworg[2], vieworg[3]
		va[1], va[2], va[3] = viewangles[1], viewangles[2], viewangles[3]

		matrixlib.Matrix4x4_Invert_Simple(tmpmatrix, r_refdef.view.matrix)
		matrixlib.Matrix4x4_CreateScale(cl.csqc_viewmodelmatrixfromengine, viewmodelscale)
	else
		-- smooth stair stepping, but only if clonground and enabled
		local stairspeed = cvval("cl_stairsmoothspeed", 160)
		if not clonground or stairspeed <= 0 or teleported then
			cl.stairsmoothz = vieworg[3]
		else
			if cl.stairsmoothz < vieworg[3] then
				cl.stairsmoothz = bound(
					R(vieworg[3] - cl.movevars_stepheight),
					R(cl.stairsmoothz + R(smoothtime * stairspeed)),
					vieworg[3]
				)
				vieworg[3] = cl.stairsmoothz
			elseif cl.stairsmoothz > vieworg[3] then
				cl.stairsmoothz = bound(
					vieworg[3],
					R(cl.stairsmoothz - R(smoothtime * stairspeed)),
					R(vieworg[3] + cl.movevars_stepheight)
				)
				vieworg[3] = cl.stairsmoothz
			end
		end

		-- apply qw weapon recoil effect (this did not work in QW)
		-- TODO: add a cvar to disable this
		viewangles[PITCH] = R(viewangles[PITCH] + cl.qw_weaponkick)

		-- apply the viewofs (even if chasecam is used)
		-- Samual: Lets add smoothing for this too so that things like crouching are done with a transition.
		local svh = cvval("cl_smoothviewheight", 0)
		viewheight = R(bound(0, (cl.time - cl.calcrefdef_prevtime) / (if 0.0001 > svh then 0.0001 else svh), 1))
		s.viewheightavg = R(R(s.viewheightavg * R(1 - viewheight)) + R(clstatsviewheight * viewheight))
		vieworg[3] = R(vieworg[3] + s.viewheightavg)

		if cvval("chase_active", 0) ~= 0 then
			-- observing entity from third person. Added "campitch" by Alexander "motorsep" Zubov
			local camback, camup, dist, campitch, forward, chase_dest
			forward, chase_dest = { 0, 0, 0 }, { 0, 0, 0 }

			camback = cvval("chase_back", 48)
			camup = cvval("chase_up", 24)
			campitch = cvval("chase_pitchangle", 55)

			AngleVectors(viewangles, forward, nil, nil)

			if cvint("chase_overhead", 0) ~= 0 then
				local offset = { 0, 0, 0 }
				local bestvieworg = { 0, 0, 0 }
				local up = { 0, 0, 0 }
				viewangles[PITCH] = 0
				AngleVectors(viewangles, forward, nil, up)
				-- trace a little further so it hits a surface more consistently (to avoid 'snapping' on the edge of the range)
				for k = 1, 3 do
					chase_dest[k] = R(R(vieworg[k] - R(forward[k] * camback)) + R(up[k] * camup))
				end
				-- trace from first person view location to our chosen third person view location
				trace = viewtrace(vieworg, chase_dest, bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_SKY))
				bestvieworg[1], bestvieworg[2], bestvieworg[3] = trace.endpos[1], trace.endpos[2], trace.endpos[3]
				offset[3] = 0
				offset[1] = -16
				while offset[1] <= 16 do
					offset[2] = -16
					while offset[2] <= 16 do
						AngleVectors(viewangles, nil, nil, up)
						for k = 1, 3 do
							chase_dest[k] = R(R(R(vieworg[k] - R(forward[k] * camback)) + R(up[k] * camup)) + offset[k])
						end
						trace = viewtrace(vieworg, chase_dest, bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_SKY))
						if bestvieworg[3] > trace.endpos[3] then
							bestvieworg[3] = trace.endpos[3]
						end
						offset[2] = R(offset[2] + 8)
					end
					offset[1] = R(offset[1] + 8)
				end
				bestvieworg[3] = R(bestvieworg[3] - 8)
				vieworg[1], vieworg[2], vieworg[3] = bestvieworg[1], bestvieworg[2], bestvieworg[3]
				viewangles[PITCH] = campitch
			else
				-- if (gamemode == GAME_GOODVSBAD2 && chase_stevie.integer): not Xonotic

				-- trace a little further so it hits a surface more consistently (to avoid 'snapping' on the edge of the range)
				dist = R(-camback - 8)
				chase_dest[1] = R(vieworg[1] + R(forward[1] * dist))
				chase_dest[2] = R(vieworg[2] + R(forward[2] * dist))
				chase_dest[3] = R(R(vieworg[3] + R(forward[3] * dist)) + camup)
				trace = viewtrace(vieworg, chase_dest, bor(SUPERCONTENTS_SOLID, SUPERCONTENTS_SKY))
				local e, n = trace.endpos, trace.plane.normal
				for k = 1, 3 do
					vieworg[k] = R(R(R(1 * e[k]) + R(8 * forward[k])) + R(4 * n[k]))
				end
			end
		else
			-- first person view from entity
			-- angles
			if cldead and cvint("v_deathtilt", 1) ~= 0 then
				viewangles[ROLL] = cvval("v_deathtiltangle", 80)
			end
			for k = 1, 3 do
				viewangles[k] = R(viewangles[k] + cl.punchangle[k])
			end
			viewangles[ROLL] = R(viewangles[ROLL] + view.V_CalcRoll(clviewangles, clvelocity))
			if s.v_dmg_time > 0 then
				local kicktime = cvval("v_kicktime", 0.5)
				viewangles[ROLL] = R(viewangles[ROLL] + R(R(s.v_dmg_time / kicktime) * s.v_dmg_roll))
				viewangles[PITCH] = R(viewangles[PITCH] + R(R(s.v_dmg_time / kicktime) * s.v_dmg_pitch))
			end
			-- origin
			for k = 1, 3 do
				vieworg[k] = R(vieworg[k] + cl.punchvector[k])
			end
			if not cldead then
				local xyspeed, bob, bobfall
				local cycle -- double-precision because cl.time can be a very large number, where float would get stuttery at high time values
				local frametime

				frametime = R((cl.time - cl.calcrefdef_prevtime) * cl.movevars_timescale)

				if cvint("cl_followmodel", 0) ~= 0 or cvint("cl_leanmodel", 0) ~= 0 then
					-- 1. if we teleported, clear the frametime... the lowpass will recover the previous value then
					if teleported then
						-- try to fix the first highpass; result is NOT
						-- perfect! TODO find a better fix
						for k = 1, 3 do
							cl.gunangles_prev[k] = viewangles[k]
							cl.gunorg_prev[k] = vieworg[k]
						end
					end

					-- 2. for the gun origin, only keep the high frequency (non-DC) parts, which is "somewhat like velocity"
					for k = 1, 3 do
						cl.gunorg_highpass[k] = R(cl.gunorg_highpass[k] + cl.gunorg_prev[k])
					end
					local fsh1 = R(frametime * cvval("cl_followmodel_side_highpass1", 30))
					local fsl = cvval("cl_followmodel_side_limit", 6)
					highpass3_limited(
						vieworg,
						fsh1,
						fsl,
						fsh1,
						fsl,
						R(frametime * cvval("cl_followmodel_up_highpass1", 60)),
						cvval("cl_followmodel_up_limit", 5),
						cl.gunorg_highpass,
						gunorg
					)
					for k = 1, 3 do
						cl.gunorg_prev[k] = vieworg[k]
						cl.gunorg_highpass[k] = R(cl.gunorg_highpass[k] - cl.gunorg_prev[k])
					end

					-- in the highpass, we _store_ the DIFFERENCE to the actual view angles...
					local gh = cl.gunangles_highpass
					for k = 1, 3 do
						gh[k] = R(gh[k] + cl.gunangles_prev[k])
					end
					for k = 1, 3 do
						gh[k] = R(gh[k] + 360 * math.floor(R(R(viewangles[k] - gh[k]) / 360) + 0.5))
					end
					highpass3_limited(
						viewangles,
						R(frametime * cvval("cl_leanmodel_up_highpass1", 5)),
						cvval("cl_leanmodel_up_limit", 50),
						R(frametime * cvval("cl_leanmodel_side_highpass1", 30)),
						cvval("cl_leanmodel_side_limit", 35),
						0,
						0,
						gh,
						gunangles
					)
					for k = 1, 3 do
						cl.gunangles_prev[k] = viewangles[k]
						gh[k] = R(gh[k] - cl.gunangles_prev[k])
					end

					-- 3. calculate the RAW adjustment vectors
					gunorg[1] = R(gunorg[1] * -cvval("cl_followmodel_side_speed", 0.25))
					gunorg[2] = R(gunorg[2] * -cvval("cl_followmodel_side_speed", 0.25))
					gunorg[3] = R(gunorg[3] * -cvval("cl_followmodel_up_speed", 0.5))

					gunangles[PITCH] = R(gunangles[PITCH] * -cvval("cl_leanmodel_up_speed", 0.65))
					gunangles[YAW] = R(gunangles[YAW] * -cvval("cl_leanmodel_side_speed", 0.7))
					gunangles[ROLL] = 0

					-- 4. perform highpass/lowpass on the adjustment vectors (turning velocity into acceleration!)
					--    trick: we must do the lowpass LAST, so the lowpass vector IS the final vector!
					local fsh = R(frametime * cvval("cl_followmodel_side_highpass", 5))
					highpass3(
						gunorg,
						fsh,
						fsh,
						R(frametime * cvval("cl_followmodel_up_highpass", 2)),
						cl.gunorg_adjustment_highpass,
						gunorg
					)
					local fslp = R(frametime * cvval("cl_followmodel_side_lowpass", 10))
					lowpass3(
						gunorg,
						fslp,
						fslp,
						R(frametime * cvval("cl_followmodel_up_lowpass", 10)),
						cl.gunorg_adjustment_lowpass,
						gunorg
					)
					-- we assume here: PITCH = 0, YAW = 1, ROLL = 2
					highpass3(
						gunangles,
						R(frametime * cvval("cl_leanmodel_up_highpass", 15)),
						R(frametime * cvval("cl_leanmodel_side_highpass", 3)),
						0,
						cl.gunangles_adjustment_highpass,
						gunangles
					)
					lowpass3(
						gunangles,
						R(frametime * cvval("cl_leanmodel_up_lowpass", 20)),
						R(frametime * cvval("cl_leanmodel_side_lowpass", 20)),
						0,
						cl.gunangles_adjustment_lowpass,
						gunangles
					)

					-- 5. use the adjusted vectors
					for k = 1, 3 do
						gunorg[k] = R(vieworg[k] + gunorg[k])
						gunangles[k] = R(viewangles[k] + gunangles[k])
					end
				else
					-- Just initialize gunorg/gunangles.
					gunorg[1], gunorg[2], gunorg[3] = vieworg[1], vieworg[2], vieworg[3]
					gunangles[1], gunangles[2], gunangles[3] = viewangles[1], viewangles[2], viewangles[3]
				end

				-- bounded XY speed, used by several effects below
				xyspeed = bound(
					0,
					math.sqrt(R(R(clvelocity[1] * clvelocity[1]) + R(clvelocity[2] * clvelocity[2]))),
					cvval("cl_bob_velocity_limit", 400)
				)

				-- vertical view bobbing code
				local cl_bob, cl_bobcycle = cvval("cl_bob", 0.02), cvval("cl_bobcycle", 0.6)
				if cl_bob ~= 0 and cl_bobcycle ~= 0 then
					local bob_limit = cvval("cl_bob_limit", 7)

					if cvint("cl_bob_limit_heightcheck", 0) ~= 0 then
						-- use traces to determine what range the view can bob in, and scale down the bob as needed
						local trace1fraction
						local trace2fraction
						local bob_height_check_dest = { 0, 0, 0 }
						local mask = bor(
							SUPERCONTENTS_SOLID,
							SUPERCONTENTS_SKY,
							if cvint("cl_bob_limit_heightcheck_dontcrosswatersurface", 1) ~= 0
								then SUPERCONTENTS_LIQUIDSMASK
								else 0
						)

						-- these multipliers are expanded a bit (the actual bob sin range is from -0.4 to 1.0) to reduce nearclip issues, especially on water surfaces
						bob_height_check_dest[1] = vieworg[1]
						bob_height_check_dest[2] = vieworg[2]
						bob_height_check_dest[3] = R(vieworg[3] + R(cvval("cl_bob_limit", 7) * R(1.1)))
						trace = viewtrace(vieworg, bob_height_check_dest, mask)
						trace1fraction = trace.fraction

						bob_height_check_dest[1] = vieworg[1]
						bob_height_check_dest[2] = vieworg[2]
						bob_height_check_dest[3] = R(vieworg[3] + R(cvval("cl_bob_limit", 7) * -0.5))
						trace = viewtrace(vieworg, bob_height_check_dest, mask)
						trace2fraction = trace.fraction

						bob_limit =
							R(bob_limit * (if trace1fraction < trace2fraction then trace1fraction else trace2fraction))
					end

					-- LordHavoc: this code is *weird*, but not replacable (I think it
					-- should be done in QC on the server, but oh well, quake is quake)
					-- LordHavoc: figured out bobup: the time at which the sin is at 180
					-- degrees (which allows lengthening or squishing the peak or valley)
					local bobup = cvval("cl_bobup", 0.5)
					cycle = cl.time / cl_bobcycle
					cycle -= toint(cycle)
					if cycle < bobup then
						cycle = libm.sin(M_PI * cycle / bobup)
					else
						cycle = libm.sin(M_PI + M_PI * (cycle - bobup) / (1.0 - bobup))
					end
					-- bob is proportional to velocity in the xy plane
					-- (don't count Z, or jumping messes it up)
					bob = xyspeed * cl_bob
					bob = bound(0, bob, bob_limit)
					bob = bob * 0.3 + bob * 0.7 * cycle
					vieworg[3] = R(vieworg[3] + bob)
					-- we also need to adjust gunorg, or this appears like pushing the gun!
					-- In the old code, this was applied to vieworg BEFORE copying to gunorg,
					-- but this is not viable with the new followmodel code as that would mean
					-- that followmodel would work on the munged-by-bob vieworg and do feedback
					gunorg[3] = R(gunorg[3] + bob)
				end

				-- horizontal view bobbing code
				local cl_bob2, cl_bob2cycle = cvval("cl_bob2", 0), cvval("cl_bob2cycle", 0.6)
				if cl_bob2 ~= 0 and cl_bob2cycle ~= 0 then
					local bob2vel = { 0, 0, 0 }
					local forward, right, up = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
					local side, front

					cycle = cl.time / cl_bob2cycle
					cycle -= toint(cycle)
					if cycle < 0.5 then
						cycle = libm.cos(M_PI * cycle / 0.5) -- cos looks better here with the other view bobbing using sin
					else
						cycle = libm.cos(M_PI + M_PI * (cycle - 0.5) / 0.5)
					end
					bob = cl_bob2 * cycle

					-- this value slowly decreases from 1 to 0 when we stop touching the ground.
					-- The cycle is later multiplied with it so the view smooths back to normal
					if clonground and not clcmdjump then -- also block the effect while the jump button is pressed, to avoid twitches when bunny-hopping
						cl.bob2_smooth = 1
					else
						if cl.bob2_smooth > 0 then
							cl.bob2_smooth = R(cl.bob2_smooth - bound(0, cvval("cl_bob2smooth", 0.05), 1))
						else
							cl.bob2_smooth = 0
						end
					end

					-- calculate the front and side of the player between the X and Y axes
					AngleVectors(viewangles, forward, right, up)
					-- now get the speed based on those angles. The bounds should match the same value as xyspeed's
					local lim = cvval("cl_bob_velocity_limit", 400)
					side = bound(-lim, R(DotProduct(clvelocity, right) * cl.bob2_smooth), lim)
					front = bound(-lim, R(DotProduct(clvelocity, forward) * cl.bob2_smooth), lim)
					for k = 1, 3 do
						forward[k] = R(forward[k] * bob)
						right[k] = R(right[k] * bob)
					end
					-- we use side with forward and front with right, so the bobbing goes
					-- to the side when we walk forward and to the front when we strafe
					for k = 1, 3 do
						bob2vel[k] = R(R(R(side * forward[k]) + R(front * right[k])) + R(0 * up[k]))
					end
					vieworg[1] = R(vieworg[1] + bob2vel[1])
					vieworg[2] = R(vieworg[2] + bob2vel[2])
					-- we also need to adjust gunorg, or this appears like pushing the gun!
					-- In the old code, this was applied to vieworg BEFORE copying to gunorg,
					-- but this is not viable with the new followmodel code as that would mean
					-- that followmodel would work on the munged-by-bob vieworg and do feedback
					gunorg[1] = R(gunorg[1] + bob2vel[1])
					gunorg[2] = R(gunorg[2] + bob2vel[2])
				end

				-- fall bobbing code
				-- causes the view to swing down and back up when touching the ground
				local cl_bobfall, cl_bobfallcycle = cvval("cl_bobfall", 0), cvval("cl_bobfallcycle", 3)
				if cl_bobfall ~= 0 and cl_bobfallcycle ~= 0 then
					if not clonground then
						cl.bobfall_speed = R(bound(-400, clvelocity[3], 0) * bound(0, cl_bobfall, 0.1))
						if clvelocity[3] < -cvval("cl_bobfallminspeed", 200) then
							cl.bobfall_swing = 1
						else
							cl.bobfall_swing = 0 -- TODO really?
						end
					else
						local sw = R(cl.bobfall_swing - R(cl_bobfallcycle * frametime))
						cl.bobfall_swing = if 0 > sw then 0 else sw

						bobfall = libm.sin(M_PI * cl.bobfall_swing) * cl.bobfall_speed
						vieworg[3] = R(vieworg[3] + bobfall)
						gunorg[3] = R(gunorg[3] + bobfall)
					end
				end

				-- gun model bobbing code
				if cvval("cl_bobmodel", 1) ~= 0 then
					-- calculate for swinging gun model
					-- the gun bobs when running on the ground, but doesn't bob when you're in the air.
					-- Sajt: I tried to smooth out the transitions between bob and no bob, which works
					-- for the most part, but for some reason when you go through a message trigger or
					-- pick up an item or anything like that it will momentarily jolt the gun.
					local forward, right, up = { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
					local bspeed
					local s_
					local t

					s_ = R(cl.time * cvval("cl_bobmodel_speed", 7))
					if clonground then
						if cl.time - cl.hitgroundtime < 0.2 then
							-- just hit the ground, speed the bob back up over the next 0.2 seconds
							t = R(cl.time - cl.hitgroundtime)
							t = R(bound(0, t, 0.2))
							t = R(t * 5)
						else
							t = 1
						end
					else
						-- recently left the ground, slow the bob down over the next 0.2 seconds
						t = R(cl.time - cl.lastongroundtime)
						t = R(0.2 - bound(0, t, 0.2))
						t = R(t * 5)
					end

					bspeed = R(xyspeed * R(0.01))
					AngleVectors(gunangles, forward, right, up)
					bob = R(R(bspeed * cvval("cl_bobmodel_side", 0.15)) * viewmodelscale) * libm.sin(s_) * t
					for k = 1, 3 do
						gunorg[k] = R(gunorg[k] + bob * right[k])
					end
					bob = R(R(bspeed * cvval("cl_bobmodel_up", 0.06)) * viewmodelscale) * libm.cos(R(s_ * 2)) * t
					for k = 1, 3 do
						gunorg[k] = R(gunorg[k] + bob * up[k])
					end
				end
			end
		end
		-- calculate a view matrix for rendering the scene
		local idle = cvval("v_idlescale", 0)
		if idle ~= 0 then
			viewangles[1] =
				R(viewangles[1] + idle * libm.sin(cl.time * cvval("v_ipitch_cycle", 1)) * cvval("v_ipitch_level", 0.3))
			viewangles[2] =
				R(viewangles[2] + idle * libm.sin(cl.time * cvval("v_iyaw_cycle", 2)) * cvval("v_iyaw_level", 0.3))
			viewangles[3] =
				R(viewangles[3] + idle * libm.sin(cl.time * cvval("v_iroll_cycle", 0.5)) * cvval("v_iroll_level", 0.1))
		end
		matrixlib.Matrix4x4_CreateFromQuakeEntity(
			r_refdef.view.matrix,
			vieworg[1],
			vieworg[2],
			vieworg[3],
			viewangles[1],
			viewangles[2],
			viewangles[3],
			1
		)
		if yshearing > 0 then
			Matrix4x4_QuakeToDuke3D(r_refdef.view.matrix, r_refdef.view.matrix, yshearing)
		end

		-- calculate a viewmodel matrix for use in view-attached entities
		matrixlib.Matrix4x4_Copy(viewmodelmatrix_nobob, r_refdef.view.matrix)
		lazy("prvm_cmds").Matrix4x4_ConcatScale(viewmodelmatrix_nobob, viewmodelscale)

		matrixlib.Matrix4x4_CreateFromQuakeEntity(
			viewmodelmatrix_withbob,
			gunorg[1],
			gunorg[2],
			gunorg[3],
			gunangles[1],
			gunangles[2],
			gunangles[3],
			viewmodelscale
		)
		if yshearing > 0 then
			Matrix4x4_QuakeToDuke3D(viewmodelmatrix_withbob, viewmodelmatrix_withbob, yshearing)
		end

		local vo, va = cl.csqc_vieworiginfromengine, cl.csqc_viewanglesfromengine
		vo[1], vo[2], vo[3] = vieworg[1], vieworg[2], vieworg[3]
		va[1], va[2], va[3] = viewangles[1], viewangles[2], viewangles[3]

		matrixlib.Matrix4x4_Invert_Simple(tmpmatrix, r_refdef.view.matrix)
		matrixlib.Matrix4x4_Concat(cl.csqc_viewmodelmatrixfromengine, tmpmatrix, viewmodelmatrix_withbob)
	end

	cl.calcrefdef_prevtime = cl.time
end

-- port: view.c V_CalcRefdef L922-944 @xonotic-v0.8.6
function view.V_CalcRefdef()
	local cl, cls = client.cl, client.cls
	local ent
	local cldead

	if
		cls.state == client.ca_connected
		and cls.signon == SIGNONS
		and (cl.csqc_server2csqcentitynumber[cl.viewentity] or 0) == 0
	then
		-- ent is the view entity (visible when out of body)
		ent = cl.entities[cl.viewentity]

		local h = cl.stats[STAT_HEALTH]
		cldead = (h <= 0 and h ~= -666 and h ~= -2342)
		view.V_CalcRefdefUsing(
			ent.render.matrix or matrixlib.new(),
			cl.viewangles,
			not ent.persistent.trail_allowed,
			cl.onground,
			cl.cmd.jump,
			cl.stats[STAT_VIEWHEIGHT],
			cldead,
			cl.intermission ~= 0,
			cl.velocity
		) -- FIXME use a better way to detect teleport/warp than trail_allowed
	else
		matrixlib.Matrix4x4_Copy(VMMATRIX("nobob"), matrixlib.identitymatrix)
		matrixlib.Matrix4x4_Copy(VMMATRIX("withbob"), matrixlib.identitymatrix)
		matrixlib.Matrix4x4_Copy(cl.csqc_viewmodelmatrixfromengine, matrixlib.identitymatrix)
		matrixlib.Matrix4x4_Copy(REFDEF().view.matrix, matrixlib.identitymatrix)
		local vo, va = cl.csqc_vieworiginfromengine, cl.csqc_viewanglesfromengine
		vo[1], vo[2], vo[3] = 0, 0, 0
		va[1], va[2], va[3] = cl.viewangles[1], cl.viewangles[2], cl.viewangles[3]
	end
end

-- port: view.c V_FadeViewFlashs L946-959 @xonotic-v0.8.6
function view.V_FadeViewFlashs()
	local cl = client.cl
	-- don't flash if time steps backwards
	if cl.time <= cl.oldtime then
		return
	end
	-- drop the damage value
	local d = cl.cshifts[CSHIFT_DAMAGE]
	d.percent = R(d.percent - (cl.time - cl.oldtime) * d.alphafade)
	if d.percent <= 0 then
		d.percent = 0
	end
	-- drop the bonus value
	local b = cl.cshifts[CSHIFT_BONUS]
	b.percent = R(b.percent - (cl.time - cl.oldtime) * b.alphafade)
	if b.percent <= 0 then
		b.percent = 0
	end
end

-- #define CL_PointSuperContents(point) (cl_collision.h L17)
local function CL_PointSuperContents(point: { number }): number
	return lazy("cl_collision").CL_TracePoint(
		point,
		if cvint("sv_gameplayfix_swiminbmodels", 1) ~= 0 then MOVE_NOMONSTERS else MOVE_WORLDONLY,
		nil,
		0,
		0,
		0,
		true,
		false,
		nil,
		false
	).startsupercontents
end

local function setcolor(c: any, r: number, g: number, b: number)
	c.destcolor[1], c.destcolor[2], c.destcolor[3] = r, g, b
end

-- port: view.c V_CalcViewBlend L961-1103 @xonotic-v0.8.6
-- (r_waterwarp / gl_polyblend are gl_backend.c's: their C defaults while unregistered)
function view.V_CalcViewBlend()
	local cl, cls = client.cl, client.cls
	local r_refdef = REFDEF()
	local vb = r_refdef.viewblend
	local a2
	vb[1], vb[2], vb[3], vb[4] = 0, 0, 0, 0
	r_refdef.frustumscale_x = 1
	r_refdef.frustumscale_y = 1
	if cls.state == client.ca_connected and cls.signon == SIGNONS then
		-- set contents color
		local supercontents
		local vieworigin = { 0, 0, 0 }
		lazy("prvm_cmds").Matrix4x4_OriginFromMatrix(r_refdef.view.matrix, vieworigin)
		supercontents = CL_PointSuperContents(vieworigin)
		local contents = cl.cshifts[CSHIFT_CONTENTS]
		if band(supercontents, SUPERCONTENTS_LIQUIDSMASK) ~= 0 then
			local ww = cvval("r_waterwarp", 1)
			r_refdef.frustumscale_x = R(r_refdef.frustumscale_x * (1 - (((libm.sin(cl.time * 4.7) + 1) * 0.015) * ww)))
			r_refdef.frustumscale_y = R(r_refdef.frustumscale_y * (1 - (((libm.sin(cl.time * 3.0) + 1) * 0.015) * ww)))
			if band(supercontents, SUPERCONTENTS_LAVA) ~= 0 then
				setcolor(contents, 255, 80, 0)
			elseif band(supercontents, SUPERCONTENTS_SLIME) ~= 0 then
				setcolor(contents, 0, 25, 5)
			else
				setcolor(contents, 130, 80, 50)
			end
			contents.percent = 150 * 0.5
		else
			setcolor(contents, 0, 0, 0)
			contents.percent = 0
		end

		-- if (gamemode != GAME_TRANSFUSION)
		do
			local items = cl.stats[STAT_ITEMS]
			local pu = cl.cshifts[CSHIFT_POWERUP]
			if band(items, IT_QUAD) ~= 0 then
				setcolor(pu, 0, 0, 255)
				pu.percent = 30
			elseif band(items, IT_SUIT) ~= 0 then
				setcolor(pu, 0, 255, 0)
				pu.percent = 20
			elseif band(items, IT_INVISIBILITY) ~= 0 then
				setcolor(pu, 100, 100, 100)
				pu.percent = 100
			elseif band(items, IT_INVULNERABILITY) ~= 0 then
				setcolor(pu, 255, 255, 0)
				pu.percent = 30
			else
				pu.percent = 0
			end
		end

		local vc, v_cshift = cl.cshifts[CSHIFT_VCSHIFT], view.state.v_cshift
		setcolor(vc, v_cshift.destcolor[1], v_cshift.destcolor[2], v_cshift.destcolor[3])
		vc.percent = v_cshift.percent

		-- LordHavoc: fixed V_CalcBlend
		for j = 0, NUM_CSHIFTS - 1 do
			local c = cl.cshifts[j]
			a2 = bound(0.0, R(c.percent * R(1.0 / 255.0)), 1.0)
			if a2 > 0 then
				for k = 1, 3 do
					vb[k] = R(vb[k] + R(a2 * R(c.destcolor[k] - vb[k])))
				end
				vb[4] = R(1 - R(R(1 - vb[4]) * R(1 - a2))) -- correct alpha multiply...  took a while to find it on the web
			end
		end
		-- saturate color (to avoid blending in black)
		if vb[4] ~= 0 then
			a2 = R(1 / vb[4])
			for k = 1, 3 do
				vb[k] = R(vb[k] * a2)
			end
		end
		vb[1] = bound(0.0, vb[1], 255.0)
		vb[2] = bound(0.0, vb[2], 255.0)
		vb[3] = bound(0.0, vb[3], 255.0)
		vb[4] = bound(0.0, R(vb[4] * cvval("gl_polyblend", 1)), 1.0)
		if lazy("render").vid.sRGB3D then
			notPorted("Image_LinearFloatFromsRGB (image.c) in V_CalcViewBlend")
		else
			vb[1] = R(vb[1] * R(1.0 / 256.0))
			vb[2] = R(vb[2] * R(1.0 / 256.0))
			vb[3] = R(vb[3] * R(1.0 / 256.0))
		end

		-- Samual: Ugly hack, I know. But it's the best we can do since
		-- there is no way to detect client states from the engine.
		local h = cl.stats[STAT_HEALTH]
		local cl_deathfade = cvval("cl_deathfade", 0)
		if h <= 0 and h ~= -666 and h ~= -2342 and cl_deathfade > 0 then
			local dt = cl.time - cl.oldtime
			cl.deathfade = R(cl.deathfade + cl_deathfade * (if 0.00001 > dt then 0.00001 else dt))
			cl.deathfade = bound(0.0, cl.deathfade, R(0.9))
		else
			cl.deathfade = 0.0
		end

		if cl.deathfade > 0 then
			local a
			local deathfadevec = { R(0.3), 0.0, 0.0 }
			a = R(R(vb[4] + cl.deathfade) - R(vb[4] * cl.deathfade))
			if a > 0 then
				local s1, s2 = R(R(vb[4] * R(1 - cl.deathfade)) / a), R(cl.deathfade / a)
				for k = 1, 3 do
					vb[k] = R(R(s1 * vb[k]) + R(s2 * deathfadevec[k]))
				end
			end
			vb[4] = a
		end
	end
end

--============================================================================

--[[
=============
V_Init
=============
]]
-- port: view.c V_Init L1112-1196 @xonotic-v0.8.6
-- (every host registers view.c's cvars and commands in Host_Init: engine/_port/sv_init_defs.luau, with this
-- module's command functions through host_cmd.PORTED; this adds what a host without that table lacks)
function view.V_Init()
	if not cmd.Cmd_Exists("v_cshift") then
		cmd.Cmd_AddCommand("v_cshift", view.V_cshift_f, "sets tint color of view")
	end
	if not cmd.Cmd_Exists("bf") then
		cmd.Cmd_AddCommand(
			"bf",
			view.V_BonusFlash_f,
			"briefly flashes a bright color tint on view (used when items are picked up); optionally takes R G B [A [alphafade]] arguments to specify how the flash looks"
		)
	end
	if not cmd.Cmd_Exists("centerview") then
		cmd.Cmd_AddCommand("centerview", view.V_StartPitchDrift, "gradually recenter view (stop looking up/down)")
	end
	if cvar.Cvar_FindVar("cl_bob") == nil then
		notPorted("V_Init cvar registration outside Host_Init_Dedicated (engine/_port/sv_init_defs.luau has it)")
	end
end

-- the commands of V_Init (host.Host_Init_Dedicated registers host_cmd.PORTED's function for them)
host_cmd.PORTED.v_cshift = view.V_cshift_f
host_cmd.PORTED.bf = view.V_BonusFlash_f
host_cmd.PORTED.centerview = view.V_StartPitchDrift

-- the hooks of other modules this one answers (cl_main.CL_Init calls it)
function view.InstallHooks()
	local cl_input = lazy("cl_input")
	if cl_input.hooks.V_StopPitchDrift == nil then
		cl_input.hooks.V_StopPitchDrift = view.V_StopPitchDrift
	end
	if cl_input.hooks.V_StartPitchDrift == nil then
		cl_input.hooks.V_StartPitchDrift = view.V_StartPitchDrift
	end
	local cl_parse = lazy("cl_parse")
	if cl_parse.hooks.V_ParseDamage == nil then
		cl_parse.hooks.V_ParseDamage = view.V_ParseDamage
	end
	local okc, clvm_cmds = pcall(lazy, "clvm_cmds")
	if okc and clvm_cmds and clvm_cmds.hooks and clvm_cmds.hooks.V_CalcRefdefUsing == nil then
		clvm_cmds.hooks.V_CalcRefdefUsing = view.V_CalcRefdefUsing
	end
end

return view
