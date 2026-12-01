--!strict
-- V_CalcRefdefUsing (engine/view.luau, view.c L476-920) for fixed inputs: standing, stairs smoothing, damage
-- kick, view bob on / off, dead (death tilt), intermission. The expected view origins / angles are derived from
-- the C by hand (the cvar defaults of view.c); the matrices are built from those values with
-- matrixlib.Matrix4x4_CreateFromQuakeEntity, so they compare exactly. The bob value is a hand calculation in
-- doubles (tolerance 1e-3, not bit-exact against C).
local t = require("../_lib/t")
local cl_main = require("../../engine/cl_main")
local client = require("../../engine/client")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local matrixlib = require("../../engine/matrixlib")
local render = require("../../engine/render")
local view = require("../../engine/view")

local function quake(x: number, y: number, z: number, p: number, yaw: number, r: number, s: number): any
	local m = matrixlib.new()
	matrixlib.Matrix4x4_CreateFromQuakeEntity(m, x, y, z, p, yaw, r, s)
	return m
end
local function sameMatrix(a: any, b: any): boolean
	for r = 1, 4 do
		for c = 1, 4 do
			if a.m[r][c] ~= b.m[r][c] then
				return false
			end
		end
	end
	return true
end
local function near(a: number, b: number, eps: number): boolean
	return math.abs(a - b) <= eps
end

return function(ctx: t.Ctx)
	local oldsink = console.sink
	console.sink = function(_l: string) end
	fs.SetProvider({
		files = {},
		load = function(_p: string): string?
			return nil
		end,
	})
	host.Host_Init_Dedicated({ maxclients = 2 })
	local cls, cl = client.cls, client.cl

	-- a fresh client state at cl.time 1.0 (previous frame 0.95), on the ground, player entity at (100 200 300)
	local vo: { number }, va: { number } = cl.csqc_vieworiginfromengine, cl.csqc_viewanglesfromengine
	local function fresh(time: number)
		client.CL_ClearStruct(cl)
		view.reset_state()
		cls.state = client.ca_connected
		cls.signon = client.SIGNONS
		cl.time = time
		cl.oldtime = time - 0.05
		cl.movevars_stepheight = 18
		cl.movevars_timescale = 1
		cl.movecmd[1].time = time
		-- (the previous frame stood at the same height: with stairsmoothz 0 the first frame on the ground would
		-- smooth up from 300 - cl.movevars_stepheight, as C does)
		cl.stairsmoothz = 300
		vo, va = cl.csqc_vieworiginfromengine, cl.csqc_viewanglesfromengine
	end
	local ent = quake(100, 200, 300, 0, 0, 0, 1)
	local function run(
		angles: { number },
		teleported: boolean,
		onground: boolean,
		dead: boolean,
		inter: boolean,
		vel: { number },
		e: any?
	)
		view.V_CalcRefdefUsing(e or ent, angles, teleported, onground, false, 22, dead, inter, vel)
		return render.r_refdef.view.matrix
	end

	-- standing still: origin + view height (cl_smoothviewheight 0: the full 22 at once), angles unchanged
	fresh(1.0)
	local m = run({ 10, 90, 0 }, false, true, false, false, { 0, 0, 0 })
	t.ok(ctx, sameMatrix(m, quake(100, 200, 322, 10, 90, 0, 1)), "standing: view at (100 200 322), angles (10 90 0)")
	t.ok(ctx, vo[1] == 100 and vo[2] == 200 and vo[3] == 322, "standing: csqc_vieworiginfromengine")
	t.ok(ctx, va[1] == 10 and va[2] == 90 and va[3] == 0, "standing: csqc_viewanglesfromengine")
	t.ok(
		ctx,
		sameMatrix(cl_main.viewmodelmatrix("withbob"), quake(100, 200, 322, 10, 90, 0, 1)),
		"standing: viewmodelmatrix_withbob is the view (no gun bob without speed)"
	)
	t.eq(ctx, cl.calcrefdef_prevtime, 1.0, "calcrefdef_prevtime = cl.time")
	t.ok(ctx, cl.oldonground == true and cl.hitgroundtime == 1.0, "ground state: oldonground, hitgroundtime")

	-- stairs: z 300 (teleported: stairsmoothz = 300), then 0.05 s later on a step at z 316: stairsmoothz moves up
	-- by smoothtime * cl_stairsmoothspeed = 0.05 * 160 = 8 -> 308, view z 308 + 22 = 330
	fresh(1.0)
	run({ 0, 0, 0 }, true, true, false, false, { 0, 0, 0 })
	t.eq(ctx, cl.stairsmoothz, 300, "stairs: stairsmoothz set on teleport")
	cl.oldtime, cl.time = 1.0, 1.05
	m = run({ 0, 0, 0 }, false, true, false, false, { 0, 0, 0 }, quake(100, 200, 316, 0, 0, 0, 1))
	t.eq(ctx, cl.stairsmoothz, 308, "stairs: stairsmoothz 300 + 8")
	t.ok(ctx, sameMatrix(m, quake(100, 200, 330, 0, 0, 0, 1)), "stairs: smoothed view z 330")
	-- in the air no smoothing: z = 316 + 22
	cl.oldtime, cl.time = 1.05, 1.1
	m = run({ 0, 0, 0 }, false, false, false, false, { 0, 0, 0 }, quake(100, 200, 316, 0, 0, 0, 1))
	t.ok(ctx, sameMatrix(m, quake(100, 200, 338, 0, 0, 0, 1)), "stairs: not on the ground, no smoothing")

	-- damage kick: v_dmg_time 0.5 - smoothtime 0.05 = 0.45; roll += 0.45 / v_kicktime 0.5 * v_dmg_roll 10 = 9,
	-- pitch += 0.9 * 4 = 3.6
	fresh(1.0)
	cl.stairsmoothtime = 0.95
	view.state.v_dmg_time, view.state.v_dmg_roll, view.state.v_dmg_pitch = 0.5, 10, 4
	run({ 10, 0, 0 }, false, true, false, false, { 0, 0, 0 })
	t.ok(ctx, near(view.state.v_dmg_time, 0.45, 1e-6), "damage: v_dmg_time faded by smoothtime")
	t.ok(
		ctx,
		near(va[3], 9, 1e-4) and near(va[1], 13.6, 1e-4),
		"damage: roll 9, pitch 10 + 3.6: " .. va[1] .. " " .. va[3]
	)

	-- bob: velocity 300 along x, yaw 90, cl.time 1.0: cycle = frac(1 / 0.6) = 0.6667 >= cl_bobup 0.5 ->
	-- sin(pi + pi * 0.16667 / 0.5) = -0.866025; bob = 300 * 0.02 = 6 (< cl_bob_limit 7) -> 6 * 0.3 + 6 * 0.7 *
	-- -0.866025 = -1.837307; V_CalcRoll: side speed 300 >= cl_rollspeed 200 -> roll cl_rollangle 2
	fresh(1.0)
	m = run({ 0, 90, 0 }, false, true, false, false, { 300, 0, 0 })
	t.ok(ctx, near(vo[3], 322 - 1.837307, 1e-3), "bob on: view z 320.1627: " .. vo[3])
	t.ok(ctx, near(va[3], 2, 1e-4), "bob on: roll from V_CalcRoll 2: " .. va[3])
	cvar.Cvar_Set("cl_bob", "0")
	fresh(1.0)
	run({ 0, 90, 0 }, false, true, false, false, { 300, 0, 0 })
	t.eq(ctx, vo[3], 322, "bob off (cl_bob 0): view z 322")
	cvar.Cvar_Set("cl_bob", "0.02")

	-- dead: v_deathtilt 1 -> roll v_deathtiltangle 80, no bob
	fresh(1.0)
	m = run({ 0, 0, 0 }, false, true, true, false, { 300, 0, 0 })
	t.ok(ctx, va[3] == 80 and vo[3] == 322, "dead: roll 80, no bob: " .. va[3] .. " " .. vo[3])

	-- intermission: the entity matrix with the view height added to its origin
	fresh(1.0)
	m = run({ 30, 40, 0 }, false, true, false, true, { 0, 0, 0 }, quake(100, 200, 300, 0, 45, 0, 1))
	t.ok(ctx, sameMatrix(m, quake(100, 200, 322, 0, 45, 0, 1)), "intermission: entity matrix + view height")
	t.ok(
		ctx,
		sameMatrix(cl_main.viewmodelmatrix("nobob"), m) and sameMatrix(cl_main.viewmodelmatrix("withbob"), m),
		"intermission: viewmodel matrices = view (cl_viewmodel_scale 1)"
	)
	t.ok(ctx, va[1] == 30 and va[2] == 40, "intermission: csqc_viewanglesfromengine are the input angles")

	-- V_CalcRefdef without a connection: identity view
	cls.state = client.ca_disconnected
	view.V_CalcRefdef()
	t.ok(ctx, sameMatrix(render.r_refdef.view.matrix, matrixlib.identitymatrix), "V_CalcRefdef disconnected: identity")

	client.reset()
	fs.SetProvider(nil)
	console.sink = oldsink
end
