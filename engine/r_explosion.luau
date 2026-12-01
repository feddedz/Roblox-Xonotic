--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces r_explosion.c; GPLv2 or later, see engine/cvar.luau)

This program is free software; you can redistribute it and/or modify it under the terms of the GNU General Public
License as published by the Free Software Foundation; either version 2 of the License, or (at your option) any
later version.
]]
--[[
	Port of r_explosion.c @xonotic-v0.8.6 (MAX_EXPLOSIONS is defined: 64), in C order: the explosion shell state
	(explosion_t records, the sphere grid of R_ExplosionVert: explosionpoint / explosiontexcoord2f /
	explosiontris / explosionnoiseindex), r_explosion_newmap, R_Explosion_Init (cvars), R_NewExplosion,
	R_MoveExplosion, R_DrawExplosions; and fractalnoise.c fractalnoisequick, which R_NewExplosion uses.
	The shell mesh of one explosion is r_explosion.ExplosionMesh(i) -> (vert[], texcoord2f, tris, alpha): what
	R_DrawExplosion_TransparentCallback hands to GL (blend GL_SRC_ALPHA, GL_ONE, colour alpha * colorscale).
	The explosions are queued in engine/cl_particles.luau's transparent queue (kind KIND_EXPLOSION).
	NOT YET PORTED (logged once when reached): r_explosion_start's texture (fractalnoise pixels, the GPU
	texture) and the drawing of the shell (no backend draws KIND_EXPLOSION; Xonotic's
	cl_particles_explosions_shell is 0, so no shell is made in a normal game).
]]
local client = require("./client")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local libc = require("./_port/libc")
local libm = require("./_port/libm")

local r_explosion = {}

local R = f32.round
local band, rshift = bit32.band, bit32.rshift
local rand = libc.rand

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

local MAX_EXPLOSIONS = 64 -- quakedef.h L165
local EXPLOSIONGRID = 8
local EXPLOSIONVERTS = (EXPLOSIONGRID + 1) * (EXPLOSIONGRID + 1)
local EXPLOSIONTRIS = EXPLOSIONGRID * EXPLOSIONGRID * 2
local M_PI = 3.14159265358979323846
local MOVE_NOMONSTERS = 1
local SUPERCONTENTS_SOLID = 1
local TRANSPARENTSORT_DISTANCE = 1
r_explosion.MAX_EXPLOSIONS = MAX_EXPLOSIONS
r_explosion.EXPLOSIONVERTS = EXPLOSIONVERTS
r_explosion.EXPLOSIONTRIS = EXPLOSIONTRIS

r_explosion.numexplosions = 0

-- static float explosiontexcoord2f[EXPLOSIONVERTS][2] ... (0-based)
local explosiontexcoord2f: { [number]: { number } } = {}
local explosiontris: { [number]: { number } } = {}
local explosionnoiseindex: { [number]: number } = {}
local explosionpoint: { [number]: { number } } = {}
for i = 0, EXPLOSIONVERTS - 1 do
	explosiontexcoord2f[i] = { 0, 0 }
	explosionnoiseindex[i] = 0
	explosionpoint[i] = { 0, 0, 0 }
end
for i = 0, EXPLOSIONTRIS - 1 do
	explosiontris[i] = { 0, 0, 0 }
end
r_explosion.explosionpoint = explosionpoint
r_explosion.explosiontexcoord2f = explosiontexcoord2f
r_explosion.explosiontris = explosiontris

export type Explosion = {
	starttime: number,
	endtime: number,
	time: number,
	alpha: number,
	fade: number,
	origin: { number },
	vert: { [number]: { number } },
	vertvel: { [number]: { number } },
	clipping: boolean,
}
local function explosion_New(): Explosion
	local vert, vertvel = {}, {}
	for j = 0, EXPLOSIONVERTS - 1 do
		vert[j] = { 0, 0, 0 }
		vertvel[j] = { 0, 0, 0 }
	end
	return {
		starttime = 0,
		endtime = 0,
		time = 0,
		alpha = 0,
		fade = 0,
		origin = { 0, 0, 0 },
		vert = vert,
		vertvel = vertvel,
		clipping = false,
	}
end
-- static explosion_t explosion[MAX_EXPLOSIONS] (0-based)
local explosion: { [number]: Explosion } = {}
for i = 0, MAX_EXPLOSIONS - 1 do
	explosion[i] = explosion_New()
end
r_explosion.explosion = explosion

local CVARS = {
	{
		"r_explosionclip",
		cvar.CVAR_SAVE,
		"r_explosionclip",
		"1",
		"enables collision detection for explosion shell (so that it flattens against walls and floors)",
	},
	{
		"r_drawexplosions",
		0,
		"r_drawexplosions",
		"1",
		"enables rendering of explosion shells (see also cl_particles_explosions_shell)",
	},
}
local function reg(var: string)
	for _, d in CVARS do
		if d[1] == var then
			local hcv = HOST().cv
			local c = hcv[var]
			if not c then
				c = cvar.static(d[2] :: number, d[3] :: string, d[4] :: string, d[5] :: string)
				hcv[var] = c
			end
			cvar.Cvar_RegisterVariable(c)
			return
		end
	end
	error("r_explosion: no cvar_t " .. var, 0)
end

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- port: r_explosion.c r_explosion_start L63-98 @xonotic-v0.8.6 (the texture: pixel work)
function r_explosion.r_explosion_start()
	notPorted("r_explosion_start explosion texture (fractalnoise pixels)")
	-- note that explosions survive the restart
end

-- port: r_explosion.c r_explosion_newmap L105-109 @xonotic-v0.8.6
function r_explosion.r_explosion_newmap()
	r_explosion.numexplosions = 0
	for i = 0, MAX_EXPLOSIONS - 1 do
		explosion[i] = explosion_New()
	end
end

-- port: r_explosion.c R_ExplosionVert L111-128 @xonotic-v0.8.6
local function R_ExplosionVert(column: number, row: number): number
	local i
	local yaw, pitch
	-- top and bottom rows are all one position...
	if row == 0 or row == EXPLOSIONGRID then
		column = 0
	end
	i = row * (EXPLOSIONGRID + 1) + column
	yaw = R((column / EXPLOSIONGRID) * M_PI * 2)
	pitch = R(((row / EXPLOSIONGRID) - 0.5) * M_PI)
	explosionpoint[i][1] = R(libm.cos(yaw) * libm.cos(pitch))
	explosionpoint[i][2] = R(libm.sin(yaw) * libm.cos(pitch))
	explosionpoint[i][3] = R(1 * -libm.sin(pitch))
	explosiontexcoord2f[i][1] = R(column / EXPLOSIONGRID)
	explosiontexcoord2f[i][2] = R(row / EXPLOSIONGRID)
	explosionnoiseindex[i] = (row % EXPLOSIONGRID) * EXPLOSIONGRID + (column % EXPLOSIONGRID)
	return i
end

-- port: r_explosion.c R_Explosion_Init L131-158 @xonotic-v0.8.6
function r_explosion.R_Explosion_Init()
	local i = 0
	for y = 0, EXPLOSIONGRID - 1 do
		for x = 0, EXPLOSIONGRID - 1 do
			explosiontris[i][1] = R_ExplosionVert(x, y)
			explosiontris[i][2] = R_ExplosionVert(x + 1, y)
			explosiontris[i][3] = R_ExplosionVert(x, y + 1)
			i += 1
			explosiontris[i][1] = R_ExplosionVert(x + 1, y)
			explosiontris[i][2] = R_ExplosionVert(x + 1, y + 1)
			explosiontris[i][3] = R_ExplosionVert(x, y + 1)
			i += 1
		end
	end

	reg("r_explosionclip")
	reg("r_drawexplosions")

	-- R_RegisterModule("R_Explosions", r_explosion_start, r_explosion_shutdown, r_explosion_newmap, NULL, NULL):
	-- newmap through engine/render.luau's R_Modules_NewMap
end

-- port: fractalnoise.c fractalnoisequick L74-124 @xonotic-v0.8.6 (noise: 0-based bytes)
function r_explosion.fractalnoisequick(noise: { [number]: number }, size: number, startgrid: number)
	local g, g2, amplitude
	local size1 = size - 1
	local sizepower, gridpower = 0, 0
	local function idx(x: number, y: number): number
		return band(y, size1) * size + band(x, size1)
	end

	while bit32.lshift(1, sizepower) < size do
		sizepower += 1
	end
	if size ~= bit32.lshift(1, sizepower) then
		console.Con_Printf("fractalnoise: size must be power of 2\n")
		return
	end

	while bit32.lshift(1, gridpower) < startgrid do
		gridpower += 1
	end
	if startgrid ~= bit32.lshift(1, gridpower) then
		console.Con_Printf("fractalnoise: grid must be power of 2\n")
		return
	end

	startgrid = if startgrid >= 0 then (if startgrid < size then startgrid else size) else 0

	amplitude = 255 -- this gets halved before use
	for k = 0, size * size - 1 do
		noise[k] = 0
	end

	g2 = startgrid
	while g2 ~= 0 do
		-- brownian motion (at every smaller level there is random behavior)
		amplitude = rshift(amplitude, 1)
		for y = 0, size - 1, g2 do
			for x = 0, size - 1, g2 do
				local k = idx(x, y)
				noise[k] = band(noise[k] + band(rand(), amplitude), 255)
			end
		end

		g = rshift(g2, 1)
		if g ~= 0 then
			-- subdivide, diamond-square algorithm (really this has little to do with squares)
			-- diamond
			for y = 0, size - 1, g2 do
				for x = 0, size - 1, g2 do
					noise[idx(x + g, y + g)] = band(
						rshift(
							noise[idx(x, y)]
								+ noise[idx(x + g2, y)]
								+ noise[idx(x, y + g2)]
								+ noise[idx(x + g2, y + g2)],
							2
						),
						255
					)
				end
			end
			-- square
			for y = 0, size - 1, g2 do
				for x = 0, size - 1, g2 do
					noise[idx(x + g, y)] = band(
						rshift(
							noise[idx(x, y)]
								+ noise[idx(x + g2, y)]
								+ noise[idx(x + g, y - g)]
								+ noise[idx(x + g, y + g)],
							2
						),
						255
					)
					noise[idx(x, y + g)] = band(
						rshift(
							noise[idx(x, y)]
								+ noise[idx(x, y + g2)]
								+ noise[idx(x - g, y + g)]
								+ noise[idx(x + g, y + g)],
							2
						),
						255
					)
				end
			end
		end
		g2 = rshift(g2, 1)
	end
end

-- port: r_explosion.c R_NewExplosion L160-200 @xonotic-v0.8.6
function r_explosion.R_NewExplosion(org: { number })
	local cl = client.cl
	local cv = HOST().cv
	local dist, n
	local noise: { [number]: number } = {}
	r_explosion.fractalnoisequick(noise, EXPLOSIONGRID, 4) -- adjust noise grid size according to explosion
	for i = 0, MAX_EXPLOSIONS - 1 do
		local e = explosion[i]
		if e.alpha == 0 then
			r_explosion.numexplosions = if r_explosion.numexplosions > i + 1 then r_explosion.numexplosions else i + 1
			local lifetime = cv.cl_explosions_lifetime.value
			e.starttime = R(cl.time)
			e.endtime = R(cl.time + lifetime)
			e.time = e.starttime
			e.alpha = cv.cl_explosions_alpha_start.value
			e.fade = R(R(cv.cl_explosions_alpha_start.value - cv.cl_explosions_alpha_end.value) / lifetime)
			e.clipping = cv.r_explosionclip.integer ~= 0
			e.origin[1], e.origin[2], e.origin[3] = org[1], org[2], org[3]
			for j = 0, EXPLOSIONVERTS - 1 do
				-- calculate start origin and velocity
				n = R(R(noise[explosionnoiseindex[j]] * R(1.0 / 255.0)) + 0.5)
				dist = R(n * cv.cl_explosions_size_start.value)
				local p, v = explosionpoint[j], e.vert[j]
				for k = 1, 3 do
					v[k] = R(e.origin[k] + R(dist * p[k]))
				end
				dist = R(
					R(n * R(cv.cl_explosions_size_end.value - cv.cl_explosions_size_start.value))
						/ cv.cl_explosions_lifetime.value
				)
				local vv = e.vertvel[j]
				for k = 1, 3 do
					vv[k] = R(p[k] * dist)
				end
				-- clip start origin
				if e.clipping then
					local trace = lazy("cl_collision").CL_TraceLine(
						e.origin,
						e.vert[j],
						MOVE_NOMONSTERS,
						nil,
						SUPERCONTENTS_SOLID,
						0,
						0,
						lazy("collision").cv.collision_extendmovelength.value,
						true,
						false,
						nil,
						false,
						false
					)
					-- (C copies the end position into e->vert[i], i being the explosion index: kept)
					local dst = e.vert[i]
					dst[1], dst[2], dst[3] = R(trace.endpos[1]), R(trace.endpos[2]), R(trace.endpos[3])
				end
			end
			break
		end
	end
end

-- the shell mesh of explosion i, as R_DrawExplosion_TransparentCallback draws it: vertices e->vert, the grid's
-- texcoords and triangles, the colour alpha * r_refdef.view.colorscale (GL_Color, blend GL_SRC_ALPHA GL_ONE)
function r_explosion.ExplosionMesh(i: number): (Explosion, { [number]: { number } }, { [number]: { number } }, number)
	local e = explosion[i]
	local cs = lazy("render").r_refdef.view.colorscale
	notPorted("R_DrawExplosion_TransparentCallback drawing (explosion shell mesh, backend)")
	return e, explosiontexcoord2f, explosiontris, R(e.alpha * cs)
end

-- port: r_explosion.c R_MoveExplosion L227-261 @xonotic-v0.8.6
local function R_MoveExplosion(e: Explosion)
	local cl = client.cl
	local dot, frametime
	local endv = { 0, 0, 0 }

	frametime = R(cl.time - e.time)
	e.time = R(cl.time)
	e.alpha = R(e.alpha - R(e.fade * frametime))
	if e.alpha < 0 or cl.time > e.endtime then
		e.alpha = 0
		return
	end
	for i = 0, EXPLOSIONVERTS - 1 do
		local vv, v = e.vertvel[i], e.vert[i]
		if vv[1] ~= 0 or vv[2] ~= 0 or vv[3] ~= 0 then
			for k = 1, 3 do
				endv[k] = R(v[k] + R(frametime * vv[k]))
			end
			if e.clipping then
				local trace = lazy("cl_collision").CL_TraceLine(
					v,
					endv,
					MOVE_NOMONSTERS,
					nil,
					SUPERCONTENTS_SOLID,
					0,
					0,
					lazy("collision").cv.collision_extendmovelength.value,
					true,
					false,
					nil,
					false,
					false
				)
				if trace.fraction < 1 then
					-- clip velocity against the wall
					local nrm = trace.plane.normal
					dot = R(-R(R(R(vv[1] * nrm[1]) + R(vv[2] * nrm[2])) + R(vv[3] * nrm[3])))
					for k = 1, 3 do
						vv[k] = R(vv[k] + R(dot * nrm[k]))
					end
				end
				v[1], v[2], v[3] = R(trace.endpos[1]), R(trace.endpos[2]), R(trace.endpos[3])
			else
				v[1], v[2], v[3] = endv[1], endv[2], endv[3]
			end
		end
	end
end

-- port: r_explosion.c R_DrawExplosions L264-284 @xonotic-v0.8.6
function r_explosion.R_DrawExplosions()
	local cv = HOST().cv
	local i
	if not cv.r_drawexplosions or cv.r_drawexplosions.integer == 0 then
		return
	end

	i = 0
	while i < r_explosion.numexplosions do
		if explosion[i].alpha ~= 0 then
			R_MoveExplosion(explosion[i])
			if explosion[i].alpha ~= 0 then
				lazy("cl_particles").R_MeshQueue_AddTransparent(
					TRANSPARENTSORT_DISTANCE,
					explosion[i].origin,
					lazy("cl_particles").KIND_EXPLOSION,
					i
				)
			end
		end
		i += 1
	end
	-- (C reads explosion[i-1] with i == numexplosions after the loop: the last slot, kept)
	while r_explosion.numexplosions > 0 and explosion[i - 1].alpha <= 0 do
		r_explosion.numexplosions -= 1
	end
end

return r_explosion
