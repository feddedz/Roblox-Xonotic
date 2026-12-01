--!strict
-- The entity side of engine/cl_main.luau: CL_UpdateNetworkEntity (cl_main.c L936-1194) lerping between two
-- states at several times (start, middle, end of the lerp, past it), the teleport case (lerpdeltatime 0: no
-- lerp), the yaw wrap 350 -> 10, attachment to a parent entity and to a tag of a parent's model; CL_UpdateRenderEntity
-- (matrix inverse, scale, box) and CL_SetEntityColormapColors (the palette.c colormap tables of engine/render.luau,
-- internal Quake palette). Expected values derived from the C by hand.
local t = require("../_lib/t")
local cl_main = require("../../engine/cl_main")
local client = require("../../engine/client")
local console = require("../../engine/console")
local f32 = require("../../engine/_port/f32")
local fs = require("../../engine/fs")
local host = require("../../engine/host")
local matrixlib = require("../../engine/matrixlib")
local render = require("../../engine/render")

local R = f32.round

local function near(a: number, b: number, eps: number?): boolean
	return math.abs(a - b) <= (eps or 1e-4)
end
local function origin(m: any): { number }
	return { m.m[1][4], m.m[2][4], m.m[3][4] }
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
	cls.state = client.ca_disconnected
	client.CL_StateChanged()
	cl_main.CL_Init()
	render.Palette_Init()
	cl_main.CL_ClearState()
	cls.state = client.ca_connected
	cls.signon = client.SIGNONS
	cl.num_entities = 4
	cl.maxclients = 1
	cl.viewentity = 1

	-- an entity with no model, lerping from (0 0 0) yaw 0 to (100 0 0) yaw 90 over 0.1 s from time 1.0
	local e = cl.entities[2]
	local function setup(sc: any)
		sc.active = 1
		sc.alpha = 255
		sc.scale = 16
		sc.colormod[1], sc.colormod[2], sc.colormod[3] = 32, 32, 32
		sc.glowmod[1], sc.glowmod[2], sc.glowmod[3] = 32, 32, 32
		sc.modelindex = 0
	end
	setup(e.state_current)
	e.state_current.number = 2
	local per = e.persistent
	per.oldorigin = { 0, 0, 0 }
	per.neworigin = { 100, 0, 0 }
	per.oldangles = { 0, 0, 0 }
	per.newangles = { 0, 90, 0 }
	per.lerpstarttime = 1.0
	per.lerpdeltatime = R(0.1)

	local function update(time: number): any
		cl.time = time
		cl_main.CL_UpdateNetworkEntity(e, 32, true)
		return e.render.matrix
	end
	local m = update(1.0)
	t.ok(ctx, near(origin(m)[1], 0) and near(m.m[1][1], 1), "lerp 0: old origin and yaw 0")
	m = update(1.05)
	t.ok(ctx, near(origin(m)[1], 50, 1e-3), "lerp 0.5: origin 50: " .. origin(m)[1])
	t.ok(ctx, near(m.m[1][1], 0.7071068) and near(m.m[2][1], 0.7071068), "lerp 0.5: yaw 45 (forward 0.707 0.707)")
	t.eq(ctx, e.render.alpha, 1, "alpha = 255 / 255")
	-- (CL_UpdateRenderEntity takes the scale back from the yaw-45 matrix: float cos^2 + sin^2, 1 - 2^-24 here)
	t.ok(ctx, near(e.render.scale, 1, 1e-6), "scale = 16 / 16 (CL_UpdateRenderEntity: from the matrix)")
	t.eq(ctx, e.render.colormod[1], 1, "colormod = 32 / 32")
	t.eq(ctx, e.render.entitynumber, 2, "entitynumber = index in cl.entities")
	m = update(1.2)
	t.ok(ctx, near(origin(m)[1], 100) and near(m.m[2][1], 1), "past the lerp (lerp 2 >= 1 + cl_lerpexcess): new state")
	-- teleport: CL_MoveLerpEntityStates sets lerpdeltatime 0 -> no interpolation
	per.lerpdeltatime = 0
	m = update(1.05)
	t.ok(ctx, near(origin(m)[1], 100), "teleport (lerpdeltatime 0): new origin at once")
	-- yaw wrap: 350 -> 10 through the forward / up vectors, the middle is yaw 0 (not 180)
	per.oldangles = { 0, 350, 0 }
	per.newangles = { 0, 10, 0 }
	per.lerpdeltatime = R(0.1)
	m = update(1.05)
	t.ok(ctx, near(m.m[1][1], 1) and near(m.m[2][1], 0), "yaw 350 -> 10 at lerp 0.5: yaw 0")

	-- attachment: parent entity 1 at (10 20 30) yaw 90, child 2 at local (5 0 0) -> world (10 25 30)
	local p = cl.entities[1]
	setup(p.state_current)
	p.state_current.number = 1
	p.persistent.neworigin = { 10, 20, 30 }
	p.persistent.newangles = { 0, 90, 0 }
	p.persistent.lerpdeltatime = 0
	cl.entities_active[1] = true
	per.neworigin = { 5, 0, 0 }
	per.newangles = { 0, 0, 0 }
	per.lerpdeltatime = 0
	e.state_current.tagentity = 1
	e.state_current.tagindex = 0
	m = update(1.0)
	local o = origin(m)
	t.ok(ctx, near(o[1], 10) and near(o[2], 25) and near(o[3], 30), "attached: parent matrix * child (10 25 30)")

	-- tagged parent: a model with one tag translated (0 0 10) -> child world (10 25 40)
	local fake = {
		name = "fake.md3",
		type = "mod_alias",
		numframes = 1,
		numskins = 1,
		effects = 0,
		num_tags = 1,
		data_tags = { { matrixgl = { 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 10 } } },
		normalmins = { -8, -8, -8 },
		normalmaxs = { 8, 8, 8 },
		yawmins = { -12, -12, -8 },
		yawmaxs = { 12, 12, 8 },
		rotatedmins = { -14, -14, -14 },
		rotatedmaxs = { 14, 14, 14 },
	}
	cl.model_precache[5] = fake
	p.state_current.modelindex = 5
	e.state_current.tagindex = 1
	m = update(1.0)
	o = origin(m)
	t.ok(ctx, near(o[1], 10) and near(o[2], 25) and near(o[3], 40), "tag: parent * tag * child (10 25 40): " .. o[3])
	t.eq(ctx, p.render.model, fake, "parent model from the precache")
	cl.model_precache[5] = nil
	e.state_current.tagentity = 0

	-- CL_UpdateRenderEntity: inverse, scale from the matrix, box without a model = origin +-16
	local r = client.entity_render_New()
	r.matrix = matrixlib.new()
	matrixlib.Matrix4x4_CreateFromQuakeEntity(r.matrix, 10, 20, 30, 0, 90, 0, 2)
	cl_main.CL_UpdateRenderEntity(r)
	local id = matrixlib.new()
	matrixlib.Matrix4x4_Concat(id, r.matrix, r.inversematrix)
	local idok = true
	for i = 1, 4 do
		for j = 1, 4 do
			idok = idok and near(id.m[i][j], if i == j then 1 else 0, 1e-5)
		end
	end
	t.ok(ctx, idok, "CL_UpdateRenderEntity: matrix * inversematrix = identity")
	t.ok(ctx, near(r.scale, 2), "CL_UpdateRenderEntity: scale 2")
	t.ok(ctx, r.mins[1] == -6 and r.maxs[3] == 46, "CL_UpdateRenderEntity: box origin +-16 without a model")
	t.eq(ctx, r.frameblend[1].lerp, 1, "CL_UpdateRenderEntity: frameblend of no model (lerp 1)")
	-- with a model and yaw: the yaw box scaled by 2
	r.model = fake
	cl_main.CL_UpdateRenderEntity(r)
	t.ok(ctx, near(r.mins[1], 10 - 24) and near(r.maxs[3], 30 + 16), "CL_UpdateRenderEntity: yaw box * scale")

	-- CL_SetEntityColormapColors: colormap 0x1A -> pants 10, shirt 1; internal Quake palette, no
	-- gfx/colormap_palette.lmp: pants row 10 = palette[0xA4] = 163 135 123, shirt row 1 = palette[0x1C] = 115 87 31
	local s = R(1.0 / 255.0)
	cl_main.CL_SetEntityColormapColors(r, 0x1A)
	t.ok(
		ctx,
		r.colormap_pantscolor[1] == R(163 * s) and r.colormap_pantscolor[3] == R(123 * s),
		"colormap pants 10 = 163 135 123 / 255"
	)
	t.ok(
		ctx,
		r.colormap_shirtcolor[1] == R(115 * s) and r.colormap_shirtcolor[2] == R(87 * s),
		"colormap shirt 1 = 115 87 31 / 255"
	)
	cl_main.CL_SetEntityColormapColors(r, -1)
	t.ok(ctx, r.colormap_pantscolor[1] == 0 and r.colormap_shirtcolor[3] == 0, "colormap -1: not colormapped (0 0 0)")

	client.reset()
	fs.SetProvider(nil)
	console.sink = oldsink
end
