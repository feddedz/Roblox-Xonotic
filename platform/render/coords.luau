--!strict
--[[
	platform/render/coords: the ONE place where Quake space becomes Roblox space (D-008: the engine works in Quake
	units, studs exist only here).

	Quake axes: x forward (east), y left (north), z up. Roblox axes: x right, y up, -z forward. The axis map
	P(x, y, z) = (x, z, -y) is a proper rotation (det +1), so handedness and triangle winding are kept; positions
	are then multiplied by SCALE studs per Quake unit.

	matrix4x4_t (engine/matrixlib.luau) is row-major { m = { {4}, {4}, {4}, {4} } }; its columns 1..3 are the
	forward / left / up vectors and column 4 the origin (matrixlib.c Matrix4x4_ToVectors). Everything here returns
	plain numbers so the conversion is testable under Lune; the scene module builds the CFrames from them.
]]
local coords = {}

-- studs per Quake unit. PROVISIONAL (Q-005: the owner's Camera.NearPlaneZ / PointLight.Range measurements set it):
-- 0.1 makes a 56-unit Xonotic player 5.6 studs tall. Change it only here.
coords.SCALE = 0.1

-- G-006: Camera.FieldOfView is the VERTICAL angle and accepts 1..120 degrees
coords.FOV_MIN = 1
coords.FOV_MAX = 120

local SCALE = coords.SCALE

-- a Quake position -> Roblox studs
function coords.pos(x: number, y: number, z: number): (number, number, number)
	return x * SCALE, z * SCALE, -y * SCALE
end

-- a Quake direction -> Roblox direction (no scale)
function coords.dir(x: number, y: number, z: number): (number, number, number)
	return x, z, -y
end

local function unit(x: number, y: number, z: number): (number, number, number, number)
	local l = math.sqrt(x * x + y * y + z * z)
	if l == 0 then
		return 0, 0, 0, 0
	end
	return x / l, y / l, z / l, l
end

export type Frame = {
	-- position in studs and the three Roblox axis columns (right, up, back) of the rotation
	px: number,
	py: number,
	pz: number,
	xx: number,
	xy: number,
	xz: number,
	yx: number,
	yy: number,
	yz: number,
	zx: number,
	zy: number,
	zz: number,
	-- the uniform scale the matrix carried (length of the forward column)
	scale: number,
}

--[[
	An entity matrix (model space -> world, Quake) as a Roblox frame (mesh object space -> world, Roblox) for meshes
	whose vertices were converted with coords.pos: R' = P R P^-1, so the Roblox X column is P(forward), Y = P(up),
	Z = P(-left). The scale the matrix carries is returned separately (entity_render_t.scale is folded into the
	matrix by CL_UpdateRenderEntity / Matrix4x4_CreateFromQuakeEntity).
]]
function coords.entityFrame(matrix: any): Frame
	local m = matrix.m
	local fx, fy, fz, fl = unit(m[1][1], m[2][1], m[3][1])
	local lx, ly, lz = unit(m[1][2], m[2][2], m[3][2])
	local ux, uy, uz = unit(m[1][3], m[2][3], m[3][3])
	local px, py, pz = coords.pos(m[1][4], m[2][4], m[3][4])
	local Xx, Xy, Xz = coords.dir(fx, fy, fz)
	local Yx, Yy, Yz = coords.dir(ux, uy, uz)
	local Lx, Ly, Lz = coords.dir(lx, ly, lz)
	return {
		px = px,
		py = py,
		pz = pz,
		xx = Xx,
		xy = Xy,
		xz = Xz,
		yx = Yx,
		yy = Yy,
		yz = Yz,
		zx = -Lx,
		zy = -Ly,
		zz = -Lz,
		scale = fl,
	}
end

--[[
	r_refdef.view.matrix (camera -> world, Quake: forward / left / up columns) as a Roblox camera frame: a Roblox
	camera looks along its -Z, so X (right) = P(-left), Y = P(up), Z = P(-forward).
]]
function coords.cameraFrame(matrix: any): Frame
	local m = matrix.m
	local fx, fy, fz = unit(m[1][1], m[2][1], m[3][1])
	local lx, ly, lz = unit(m[1][2], m[2][2], m[3][2])
	local ux, uy, uz = unit(m[1][3], m[2][3], m[3][3])
	local px, py, pz = coords.pos(m[1][4], m[2][4], m[3][4])
	local Fx, Fy, Fz = coords.dir(fx, fy, fz)
	local Lx, Ly, Lz = coords.dir(lx, ly, lz)
	local Ux, Uy, Uz = coords.dir(ux, uy, uz)
	return {
		px = px,
		py = py,
		pz = pz,
		xx = -Lx,
		xy = -Ly,
		xz = -Lz,
		yx = Ux,
		yy = Uy,
		yz = Uz,
		zx = -Fx,
		zy = -Fy,
		zz = -Fz,
		scale = 1,
	}
end

--[[
	Camera.FieldOfView (vertical, degrees) from r_refdef.view.frustum_y = tan(fov_y / 2) (gl_rmain.c R_SetupView /
	view.c V_CalcRefdef set frustum_x / frustum_y that way). Returns the clamped value and whether it was clamped
	(G-006: Roblox cannot show more than 120 degrees vertically). frustum_y <= 0 (a zeroed view) gives 90.
]]
function coords.fieldOfView(frustum_y: number): (number, boolean)
	if not (frustum_y > 0) then
		return 90, false
	end
	local fov = math.deg(2 * math.atan(frustum_y))
	if fov < coords.FOV_MIN then
		return coords.FOV_MIN, true
	elseif fov > coords.FOV_MAX then
		return coords.FOV_MAX, true
	end
	return fov, false
end

return coords
