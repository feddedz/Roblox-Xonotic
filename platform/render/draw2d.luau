--!strict
--[[
	platform/render/draw2d: the Roblox backend of engine/gl_draw.luau's 2D primitives (DarkPlaces drew them with
	OpenGL: gl_draw.c DrawQ_*, gl_rmain.c R_ResetViewRendering2D_Common's ortho projection).

	draw2d.install(env) creates the renderer, sets gl_draw.backend, binds gl_draw.vid to engine/render.luau's render.vid
	and adds the 2D side's render.backend hooks of cl_screen.c's frame (R_ClearScreen, R_Mesh_Start, R_Mesh_Finish:
	nothing to do; VID_Finish: the frame is complete, unused primitives are hidden if DrawQ_Finish did not do it);
	returns the renderer (.backend, .pools, .counts() for tests). All Roblox access goes through `env`, so the pooling / diffing / coordinate
	logic runs under Lune with a fake GUI (tests/unit/platform_draw2d.test.luau):
	  env.root        the canvas: a GuiObject that covers the whole viewport (a full-screen Frame in a ScreenGui
	                  with ZIndexBehavior Sibling, IgnoreGuiInset true);
	  env.new(class)  -> a new GUI instance (Instance.new);
	  env.viewport()  -> width, height of the canvas in real pixels (AbsoluteSize): DarkPlaces' vid.width / height;
	  env.udim2(xs, xo, ys, yo), env.vector2(x, y), env.color3(r, g, b): Roblox datatype constructors;
	  env.imageId(tex) -> "rbxassetid://..." | nil: the uploaded image of an engine texture record (kind "file":
	                  tex.name is the image file; platform/render/texture_assets.luau maps it; tex.alphaname is the
	                  <name>_alpha.jpg image.c merges into it, see the DIFF notes);
	  env.merged      optional: { ids = colour .jpg vpath -> asset id of the merged RGBA upload, hasalpha = ... }
	                  (platform/render/texture_merged.luau, loaded when env.merged is nil). A "file" texture whose
	                  alphaname is set (gl_draw.luau accepted the companion) is drawn from ids[tex.name] when present,
	                  before env.imageId is asked (M1-TEX-ALPHA, Q-016);
	  env.picsizes    vpath -> { width, height, hasalpha } (game/generated/picsizes, tools/textures/pic_sizes.py);
	  env.fonts       font file vpath -> face data (game/generated/fonts, tools/fonts/extract_metrics.py);
	  env.glyphAtlas  optional: map_identifier (ft2.c Font_LoadMap's glyph map name) -> { image = asset id,
	                  width, height } of an uploaded glyph atlas made by tools/fonts/make_atlas.py (nil: none is
	                  uploaded yet, the TextLabel fallback below is used);
	  env.font        the Roblox Font of the fallback glyph TextLabels;
	  env.log(msg)    one-time notices (DIFF lines).

	Canvas mapping (gl_draw.c / cl_screen.c): the QC draws in vid_conwidth x vid_conheight virtual units; DarkPlaces
	maps that ortho range onto the whole window (vid.width x vid.height), non-uniformly when the aspects differ.
	Here every primitive is positioned with UDim2 SCALE (x / conwidth, y / conheight) inside env.root, which is
	the same linear map, sub-pixel exact, and needs no rewrite when the window size changes. Clip areas arrive in
	real pixels (DrawQ_SetClipArea's rounding) and become a ClipsDescendants Frame (scale ix / vid.width ...);
	primitives inside it are positioned relative to it.

	Immediate mode on a retained GUI: each frame the engine issues its calls; the k-th call of a kind (image, fill,
	glyph, text glyph, line) reuses the k-th pooled instance of that kind; a property is written only when its value
	differs from what was last written to that instance (draw2d keeps the shadow copy); ZIndex = call order (global
	across kinds), so the draw order is DarkPlaces'; at Finish() (DrawQ_Finish) the instances not used this frame
	are hidden. The same frame twice writes nothing the second time.

	What Roblox cannot express (logged once each, listed in the session report as DIFFs):
	  * DRAWFLAG_ADDITIVE / MODULATE / 2XMODULATE / SCREEN blend modes: GUI objects only alpha-blend (GuiObject has
	    no blend mode property, create.roblox.com GuiObject reference, read 2026-11-29): drawn alpha-blended;
	  * per-corner colours of DrawQ_SuperPic (not uniform): the first corner's colour is used (QC's drawsubpic
	    always passes one colour);
	  * colours above 1 (r_textbrightness, QC rgb > 1): Color3 channels are clamped to 0..1;
	  * the jpeg <name>_alpha.jpg merge (image.c): only when the merged RGBA image is uploaded (env.merged.ids);
	    until then the colour jpg is drawn opaque;
	  * generated textures (gl_draw.c's embedded crosshairs, the generated conchars, Draw_NewPic pixels, lmp
	    palette pics): no image: nothing drawn (logged);
	  * r_texture_notexture (missing image): drawn as a flat 50% grey quad instead of the checker texture;
	  * FreeType glyphs without an uploaded glyph atlas: one TextLabel per glyph in env.font (Roblox cannot load
	    the game's fonts: "You cannot import fonts", create.roblox.com/docs/projects/assets, read 2026-11-29), at
	    the engine's pen position and advance cell, text size = the engine's em size: positions and widths are the
	    engine's, the glyph SHAPES are Roblox's font: a visual DIFF until a glyph atlas upload is approved;
	  * DrawQ_Line's 1-pixel GL line: a 1-pixel-high rotated Frame;
	  * rotated pics inside a clip area clip correctly only with StarterGui.ClipsDescendantsSupportsRotation.
]]
local gl_draw = require("../../engine/gl_draw")

local draw2d = {}

local DRAWFLAG_NAMES = { [1] = "ADDITIVE", [2] = "MODULATE", [3] = "2XMODULATE", [4] = "SCREEN" }

local function clamp01(v: number): number
	return if v < 0 then 0 elseif v > 1 then 1 else v
end

-- the generated merged-image table (platform/render/texture_merged.luau), empty when missing
local function loadMerged(): any
	local ok, m = pcall(function(): any
		return require("./texture_merged")
	end)
	return if ok and type(m) == "table" then m else { ids = {}, hasalpha = {} }
end

--[[
	The Roblox image of an engine texture record: a jpg whose <name>_alpha.jpg image.c merged (tex.alphaname, set by
	gl_draw.luau's loadimagepixelsbgra after its size check) uses the merged RGBA upload when there is one;
	everything else (and a pair not uploaded yet) asks env.imageId.
]]
function draw2d.resolveImage(env: any, merged: any, tex: any): string?
	if tex.kind == "file" and tex.alphaname and merged then
		local mid = merged.ids[tex.name]
		if mid then
			return "rbxassetid://" .. tostring(mid)
		end
	end
	return env.imageId and env.imageId(tex)
end

function draw2d.new(env: any): any
	local merged = env.merged or loadMerged()
	local self: any = {
		writes = 0,
		conw = 640,
		conh = 480,
		order = 0, -- ZIndex of the next call
		finished = false, -- the 2D frame was ended by DrawQ_Finish since the last VID_Finish
		pools = {
			image = { items = {}, used = 0 },
			fill = { items = {}, used = 0 },
			glyph = { items = {}, used = 0 },
			text = { items = {}, used = 0 },
			line = { items = {}, used = 0 },
			clip = { items = {}, used = 0 },
		},
		clip = nil, -- the current clip record { frame, x, y, w, h } (con units) or nil
		logged = {},
	}
	local shadow: { [any]: { [string]: any } } = setmetatable({}, { __mode = "k" }) :: any

	local function log(key: string, msg: string)
		if not self.logged[key] then
			self.logged[key] = true
			if env.log then
				env.log(msg)
			end
		end
	end

	-- write a property only when it changed (values are compared by ==: numbers, strings, booleans, and the
	-- datatype values env builds are compared by their components through the key passed in)
	local function set(obj: any, prop: string, value: any, key: any?)
		local sh = shadow[obj]
		local k = if key ~= nil then key else value
		if sh[prop] ~= k then
			sh[prop] = k
			obj[prop] = value
			self.writes += 1
		end
	end

	local function create(kind: string): any
		local class = if kind == "fill"
				or kind == "line"
				or kind == "clip"
			then "Frame"
			elseif kind == "text" then "TextLabel"
			else "ImageLabel"
		local obj = env.new(class)
		shadow[obj] = {}
		set(obj, "BorderSizePixel", 0)
		if class == "ImageLabel" then
			set(obj, "BackgroundTransparency", 1)
			set(obj, "ScaleType", "Stretch")
		elseif class == "TextLabel" then
			set(obj, "BackgroundTransparency", 1)
			set(obj, "TextXAlignment", "Center")
			set(obj, "TextYAlignment", "Bottom")
			if env.font then
				set(obj, "FontFace", env.font)
			end
		end
		if kind == "clip" then
			set(obj, "BackgroundTransparency", 1)
			set(obj, "ClipsDescendants", true)
		end
		if kind == "line" then
			set(obj, "AnchorPoint", env.vector2(0.5, 0.5), "0.5,0.5")
		end
		return obj
	end

	local function take(kind: string): any
		local pool = self.pools[kind]
		pool.used += 1
		local obj = pool.items[pool.used]
		if not obj then
			obj = create(kind)
			pool.items[pool.used] = obj
		end
		set(obj, "Visible", true)
		self.order += 1
		return obj
	end

	-- position / size in con units -> UDim2 scale of the current container (root or clip frame)
	local function place(obj: any, x: number, y: number, w: number, h: number)
		local c = self.clip
		local px, py, sx, sy
		if c then
			px, py = (x - c.x) / c.w, (y - c.y) / c.h
			sx, sy = w / c.w, h / c.h
			set(obj, "Parent", c.frame)
		else
			px, py = x / self.conw, y / self.conh
			sx, sy = w / self.conw, h / self.conh
			set(obj, "Parent", env.root)
		end
		set(obj, "Position", env.udim2(px, 0, py, 0), px .. "," .. py)
		set(obj, "Size", env.udim2(sx, 0, sy, 0), sx .. "," .. sy)
		set(obj, "ZIndex", self.order)
	end

	local function blend(flags: number)
		local n = DRAWFLAG_NAMES[flags]
		if n then
			log("flag" .. n, "DIFF draw2d: DRAWFLAG_" .. n .. " drawn alpha-blended (no GUI blend modes)")
		end
	end

	local function colour(obj: any, prop: string, r: number, g: number, b: number)
		local cr, cg, cb = clamp01(r), clamp01(g), clamp01(b)
		if cr ~= r or cg ~= g or cb ~= b then
			log("clamp", "DIFF draw2d: colour channel outside 0..1 clamped (Color3)")
		end
		set(obj, prop, env.color3(cr, cg, cb), cr .. "," .. cg .. "," .. cb)
	end

	-- the image pixel size of a texture (ImageRect units)
	local function texsize(tex: any): (number, number)
		local ps = env.picsizes and env.picsizes[tex.name]
		if ps then
			return ps[1], ps[2]
		end
		return tex.width, tex.height
	end

	local backend: any = {}

	function backend.GetPicSize(filename: string): (number?, number?, boolean?)
		local ps = env.picsizes and env.picsizes[filename]
		if not ps then
			return nil, nil, nil
		end
		return ps[1], ps[2], ps[3] == 1
	end

	function backend.FontFace(filename: string): any
		return env.fonts and env.fonts[filename]
	end

	function backend.Setup2D(conwidth: number, conheight: number)
		if conwidth > 0 and conheight > 0 then
			self.conw, self.conh = conwidth, conheight
		end
		if env.viewport then
			local w, h = env.viewport()
			gl_draw.vid.width, gl_draw.vid.height = w, h
		end
	end

	-- one image quad: texcoords s/t of corners 1 (top left) and 4 (bottom right)
	local function image(
		tex: any,
		x: number,
		y: number,
		w: number,
		h: number,
		s1: number,
		t1: number,
		s4: number,
		t4: number,
		r: number,
		g: number,
		b: number,
		a: number,
		flags: number,
		rot: number
	)
		blend(flags)
		local obj = take("image")
		place(obj, x, y, w, h)
		set(obj, "Rotation", rot)
		local id = nil
		if tex and tex.kind ~= "notexture" then
			id = draw2d.resolveImage(env, merged, tex)
			if not id then
				log(
					"noimg:" .. tostring(tex.name),
					"DIFF draw2d: no uploaded image for " .. tostring(tex.name) .. " (" .. tex.kind .. ")"
				)
			end
		end
		if tex == nil or tex.kind == "notexture" then
			-- (no texture: R_SetupShader_Generic_NoTexture fill; notexture: flat grey for the checker)
			set(obj, "Image", "")
			local m = if tex == nil then 1 else 0.5
			colour(obj, "BackgroundColor3", r * m, g * m, b * m)
			set(obj, "BackgroundTransparency", 1 - clamp01(a))
			return
		end
		set(obj, "BackgroundTransparency", 1)
		set(obj, "Image", id or "")
		local iw, ih = texsize(tex)
		local ox, oy = s1 * iw, t1 * ih
		local rw, rh = (s4 - s1) * iw, (t4 - t1) * ih
		if s1 == 0 and t1 == 0 and s4 == 1 and t4 == 1 then
			ox, oy, rw, rh = 0, 0, 0, 0 -- (0 size = the whole image)
		end
		set(obj, "ImageRectOffset", env.vector2(ox, oy), ox .. "," .. oy)
		set(obj, "ImageRectSize", env.vector2(rw, rh), rw .. "," .. rh)
		colour(obj, "ImageColor3", r, g, b)
		set(obj, "ImageTransparency", 1 - clamp01(a))
	end

	function backend.EmitPic(
		tex: any,
		x: number,
		y: number,
		w: number,
		h: number,
		s1: number,
		t1: number,
		_s2: number,
		_t2: number,
		_s3: number,
		_t3: number,
		s4: number,
		t4: number,
		r1: number,
		g1: number,
		b1: number,
		a1: number,
		r2: number,
		g2: number,
		b2: number,
		a2: number,
		r3: number,
		g3: number,
		b3: number,
		a3: number,
		r4: number,
		g4: number,
		b4: number,
		a4: number,
		flags: number
	)
		if
			r1 ~= r2
			or r1 ~= r3
			or r1 ~= r4
			or g1 ~= g2
			or g1 ~= g3
			or g1 ~= g4
			or b1 ~= b2
			or b1 ~= b3
			or b1 ~= b4
			or a1 ~= a2
			or a1 ~= a3
			or a1 ~= a4
		then
			log("corners", "DIFF draw2d: per-corner colours drawn with the first corner's colour")
		end
		if tex and (tex.kind == "generated" or tex.kind == "newpic" or tex.kind == "lmp" or tex.kind == "fontmap") then
			log("gen:" .. tex.name, "DIFF draw2d: " .. tex.kind .. " texture " .. tex.name .. " has no Roblox image")
		end
		image(tex, x, y, w, h, s1, t1, s4, t4, r1, g1, b1, a1, flags, 0)
	end

	function backend.EmitRotPic(
		tex: any,
		x1: number,
		y1: number,
		x2: number,
		y2: number,
		x3: number,
		y3: number,
		x4: number,
		y4: number,
		r: number,
		g: number,
		b: number,
		a: number,
		flags: number
	)
		-- the quad's centre, edge lengths and angle in real pixels (the canvas may be stretched non-uniformly)
		local vw, vh = gl_draw.vid.width, gl_draw.vid.height
		if vw <= 0 or vh <= 0 then
			vw, vh = self.conw, self.conh
		end
		local kx, ky = vw / self.conw, vh / self.conh
		local cx, cy = (x1 + x3) / 2, (y1 + y3) / 2
		local ex, ey = (x2 - x1) * kx, (y2 - y1) * ky
		local fx, fy = (x4 - x1) * kx, (y4 - y1) * ky
		local wpx, hpx = math.sqrt(ex * ex + ey * ey), math.sqrt(fx * fx + fy * fy)
		local w, h = wpx / kx, hpx / ky
		image(tex, cx - w / 2, cy - h / 2, w, h, 0, 0, 1, 1, r, g, b, a, flags, math.deg(math.atan2(ey, ex)))
		if self.clip then
			log("rotclip", "DIFF draw2d: rotated pic in a clip area (needs ClipsDescendantsSupportsRotation)")
		end
	end

	function backend.EmitFill(
		x: number,
		y: number,
		w: number,
		h: number,
		r: number,
		g: number,
		b: number,
		a: number,
		flags: number
	)
		blend(flags)
		local obj = take("fill")
		place(obj, x, y, w, h)
		colour(obj, "BackgroundColor3", r, g, b)
		set(obj, "BackgroundTransparency", 1 - clamp01(a))
	end

	function backend.EmitLine(
		_width: number,
		x1: number,
		y1: number,
		x2: number,
		y2: number,
		r: number,
		g: number,
		b: number,
		a: number,
		flags: number
	)
		blend(flags)
		local obj = take("line")
		local vw, vh = gl_draw.vid.width, gl_draw.vid.height
		if vw <= 0 or vh <= 0 then
			vw, vh = self.conw, self.conh
		end
		local kx, ky = vw / self.conw, vh / self.conh
		local dx, dy = (x2 - x1) * kx, (y2 - y1) * ky
		local len = math.sqrt(dx * dx + dy * dy)
		local cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
		-- a len x 1 pixel bar centred on the segment (AnchorPoint 0.5, 0.5), rotated
		place(obj, cx, cy, 0, 0)
		set(obj, "Size", env.udim2(0, len, 0, 1), "o" .. len)
		set(obj, "Rotation", math.deg(math.atan2(dy, dx)))
		colour(obj, "BackgroundColor3", r, g, b)
		set(obj, "BackgroundTransparency", 1 - clamp01(a))
	end

	function backend.EmitGlyph(
		glyph: any,
		x1: number,
		y1: number,
		x2: number,
		y2: number,
		r: number,
		g: number,
		b: number,
		a: number,
		flags: number
	)
		blend(flags)
		local atlas = env.glyphAtlas and env.glyphAtlas[glyph.map_identifier]
		if atlas then
			-- the uploaded glyph map (tools/fonts/make_atlas.py lays it out as Font_LoadMap does)
			local obj = take("glyph")
			place(obj, x1, y1, x2 - x1, y2 - y1)
			set(obj, "BackgroundTransparency", 1)
			set(obj, "Image", atlas.image)
			local ox, oy = glyph.txmin * atlas.width, glyph.tymin * atlas.height
			local rw, rh = (glyph.txmax - glyph.txmin) * atlas.width, (glyph.tymax - glyph.tymin) * atlas.height
			set(obj, "ImageRectOffset", env.vector2(ox, oy), ox .. "," .. oy)
			set(obj, "ImageRectSize", env.vector2(rw, rh), rw .. "," .. rh)
			colour(obj, "ImageColor3", r, g, b)
			set(obj, "ImageTransparency", 1 - clamp01(a))
			return
		end
		local ch = glyph.ch
		if ch == 32 or ch == 160 or ch < 32 or (ch >= 0x7F and ch < 0xA0) then
			return -- (nothing visible)
		end
		log(
			"textfallback",
			"DIFF draw2d: FreeType glyphs drawn as per-glyph TextLabels in a Roblox font (no glyph atlas uploaded)"
		)
		-- the engine's pen position, baseline and em size from the quad (gl_draw.c: x1 = pen + dw * vxmin, ...)
		local vxw, vyh = glyph.vxmax - glyph.vxmin, glyph.vymax - glyph.vymin
		if vxw <= 0 or vyh <= 0 then
			return
		end
		local dw, dh = (x2 - x1) / vxw, (y2 - y1) / vyh
		local penx, base = x1 - dw * glyph.vxmin, y1 - dh * glyph.vymin
		local adv = glyph.advance_x * dw
		local obj = take("text")
		-- the advance cell from 0.8 em above the baseline to 0.2 em below, glyph centred, baseline at the bottom
		-- edge's 0.2 em (TextYAlignment Bottom)
		place(obj, penx, base - 0.8 * dh, if adv > 0 then adv else x2 - x1, dh)
		local vh = gl_draw.vid.height
		local em = dh * (if vh > 0 then vh / self.conh else 1)
		set(obj, "TextSize", math.max(1, math.floor(em + 0.5)))
		set(obj, "Text", utf8.char(ch))
		colour(obj, "TextColor3", r, g, b)
		set(obj, "TextTransparency", 1 - clamp01(a))
		-- (ft2.c's outline / blur postprocess: a dark stroke)
		set(obj, "TextStrokeTransparency", if glyph.outline and glyph.outline > 0 then 1 - 0.75 * clamp01(a) else 1)
	end

	function backend.EmitMesh(_mesh: any, _flags: number, _hasalpha: boolean)
		log("mesh", "NOT YET PORTED: draw2d DrawQ_Mesh (2D polygons)")
	end

	function backend.SetClipArea(ix: number, iy: number, iw: number, ih: number)
		local vw, vh = gl_draw.vid.width, gl_draw.vid.height
		if vw <= 0 or vh <= 0 then
			vw, vh = self.conw, self.conh
		end
		local pool = self.pools.clip
		pool.used += 1
		local frame = pool.items[pool.used]
		if not frame then
			frame = create("clip")
			pool.items[pool.used] = frame
		end
		self.order += 1
		set(frame, "Visible", true)
		set(frame, "Parent", env.root)
		local px, py, sx, sy = ix / vw, iy / vh, iw / vw, ih / vh
		set(frame, "Position", env.udim2(px, 0, py, 0), px .. "," .. py)
		set(frame, "Size", env.udim2(sx, 0, sy, 0), sx .. "," .. sy)
		set(frame, "ZIndex", self.order)
		-- the clip rectangle in con units (children are placed relative to it)
		self.clip = { frame = frame, x = px * self.conw, y = py * self.conh, w = sx * self.conw, h = sy * self.conh }
		if self.clip.w <= 0 or self.clip.h <= 0 then
			self.clip.w, self.clip.h = math.max(self.clip.w, 1e-6), math.max(self.clip.h, 1e-6)
		end
	end

	function backend.ResetClipArea()
		self.clip = nil
	end

	-- DrawQ_Finish: end of the 2D frame
	function backend.Finish()
		for _, pool in self.pools do
			for i = pool.used + 1, #pool.items do
				set(pool.items[i], "Visible", false)
			end
			pool.used = 0
		end
		self.order = 0
		self.clip = nil
		self.finished = true
	end

	-- the GL calls of cl_screen.c the 3D backend leaves to the 2D side (render.backend, see install): the 2D frame
	-- is complete at VID_Finish if DrawQ_Finish did not end it already (then everything of the last frame is hidden)
	function backend.VID_Finish()
		if not self.finished then
			backend.Finish()
		end
		self.finished = false
	end
	-- (GL_Clear of the screen: the 3D view covers it; R_Mesh_Start / R_Mesh_Finish: GL state)
	function backend.R_ClearScreen(_clearcolor: any) end
	function backend.R_Mesh_Start() end
	function backend.R_Mesh_Finish() end

	self.backend = backend
	function self.counts(): { [string]: number }
		local c = {}
		for k, pool in self.pools do
			local n = 0
			for _, obj in pool.items do
				if shadow[obj].Visible then
					n += 1
				end
			end
			c[k] = n
		end
		return c
	end
	return self
end

-- sets gl_draw.backend, binds gl_draw.vid to engine/render.luau's render.vid (the platform's window size) and adds
-- the 2D side's render.backend hooks (R_ClearScreen, R_Mesh_Start, R_Mesh_Finish, VID_Finish)
function draw2d.install(env: any): any
	local r = draw2d.new(env)
	gl_draw.backend = r.backend
	local render = require("../../engine/render") :: any
	gl_draw.vid = render.vid
	render.backend = render.backend or {}
	for _, n in { "R_ClearScreen", "R_Mesh_Start", "R_Mesh_Finish", "VID_Finish" } do
		render.backend[n] = r.backend[n]
	end
	return r
end

return draw2d
