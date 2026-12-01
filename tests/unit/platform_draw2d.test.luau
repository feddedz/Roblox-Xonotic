--!strict
-- platform/render/draw2d.luau with a fake GUI: pooling / diffing, the virtual canvas mapping, clip areas,
-- ImageRect sub-rectangles, the glyph fallback placement.
local t = require("../_lib/t")
local draw2d = require("../../platform/render/draw2d")
local gl_draw = require("../../engine/gl_draw")
local render = require("../../engine/render")

return function(ctx: t.Ctx)
	local writes = 0
	local created = 0
	local function new(class: string): any
		created += 1
		local props: { [string]: any } = { ClassName = class }
		return setmetatable({}, {
			__index = props,
			__newindex = function(_, k, v)
				writes += 1
				props[k] = v
			end,
		})
	end
	local root = new("Frame")
	local env = {
		root = root,
		new = new,
		viewport = function(): (number, number)
			return 1600, 1200
		end,
		udim2 = function(xs: number, xo: number, ys: number, yo: number): any
			return { xs = xs, xo = xo, ys = ys, yo = yo }
		end,
		vector2 = function(x: number, y: number): any
			return { x = x, y = y }
		end,
		color3 = function(r: number, g: number, b: number): any
			return { r = r, g = g, b = b }
		end,
		imageId = function(tex: any): string?
			return "rbxassetid://" .. tex.name
		end,
		picsizes = { ["gfx/a.tga"] = { 256, 128, 1 } },
		log = function(_m: string) end,
	}
	local saved = gl_draw.backend
	local savedvid = gl_draw.vid
	local savedrb: { [string]: any } = {}
	for _, n in { "R_ClearScreen", "R_Mesh_Start", "R_Mesh_Finish", "VID_Finish" } do
		savedrb[n] = render.backend[n] or false
	end
	local savedw, savedh = render.vid.width, render.vid.height
	local r = draw2d.install(env)
	local b = r.backend
	local tex = { kind = "file", name = "gfx/a.tga", width = 256, height = 128 }

	local function frame(variant: number, n: number)
		b.Setup2D(800, 600)
		for i = 1, n do
			b.EmitFill(i * 10, 20, 30, 40, 1, 0, 0, 0.5, 0)
		end
		b.EmitPic(
			tex,
			100,
			50,
			64,
			32,
			0.25,
			0.5,
			0.75,
			0.5,
			0.25,
			1,
			0.75,
			1,
			1,
			1,
			1,
			variant,
			1,
			1,
			1,
			variant,
			1,
			1,
			1,
			variant,
			1,
			1,
			1,
			variant,
			0
		)
		b.Finish()
	end

	writes = 0
	frame(1, 3)
	t.ok(ctx, writes > 0, "first frame writes")
	t.eq(ctx, r.counts().fill, 3, "three fills")
	writes = 0
	frame(1, 3)
	t.eq(ctx, writes, 0, "the same frame twice writes nothing")
	frame(0.5, 3)
	-- one call changed (the pic's alpha): only its ImageTransparency
	writes = 0
	frame(0.25, 3)
	t.eq(ctx, writes, 1, "one changed call writes one property")
	writes = 0
	frame(0.25, 1)
	t.eq(ctx, writes, 3, "fewer calls: the two extra fills hidden + the pic's ZIndex (call order) moves")
	t.eq(ctx, r.counts().fill, 1, "one visible fill")
	t.eq(ctx, created, 1 + 3 + 1, "pooled: no new instances")

	-- canvas mapping: con units -> UDim2 scale of the root; ZIndex = call order
	local fill = r.pools.fill.items[1]
	t.eq(ctx, fill.Position.xs, 10 / 800, "x scale")
	t.eq(ctx, fill.Size.ys, 40 / 600, "h scale")
	t.eq(ctx, fill.Parent, root, "parent root")
	local img = r.pools.image.items[1]
	t.eq(ctx, img.ZIndex, 2, "pic after one fill: ZIndex 2")
	-- sub-rect: s/t of corners 1 and 4 times the image pixel size
	t.eq(ctx, img.ImageRectOffset.x, 64, "ImageRectOffset x = 0.25 * 256")
	t.eq(ctx, img.ImageRectOffset.y, 64, "ImageRectOffset y = 0.5 * 128")
	t.eq(ctx, img.ImageRectSize.x, 128, "ImageRectSize x = 0.5 * 256")
	t.eq(ctx, img.ImageRectSize.y, 64, "ImageRectSize y")
	t.eq(ctx, img.Image, "rbxassetid://gfx/a.tga", "image id")
	t.eq(ctx, gl_draw.vid.width, 1600, "Setup2D sets vid from the viewport")

	-- clip areas: real pixels -> a ClipsDescendants frame; children relative to it
	b.Setup2D(800, 600)
	b.SetClipArea(200, 300, 400, 600) -- real pixels (viewport 1600 x 1200): con 100, 150, 200, 300
	b.EmitFill(150, 200, 100, 150, 1, 1, 1, 1, 0)
	b.ResetClipArea()
	b.EmitFill(0, 0, 10, 10, 1, 1, 1, 1, 0)
	local clipf = r.pools.clip.items[1]
	t.eq(ctx, clipf.ClipsDescendants, true, "clip frame clips")
	t.eq(ctx, clipf.Position.xs, 200 / 1600, "clip x scale")
	local inner = r.pools.fill.items[1]
	t.eq(ctx, inner.Parent, clipf, "child of the clip frame")
	t.eq(ctx, inner.Position.xs, (150 - 100) / 200, "x relative to the clip rect")
	t.eq(ctx, inner.Size.ys, 150 / 300, "h relative to the clip rect")
	t.eq(ctx, r.pools.fill.items[2].Parent, root, "after ResetClipArea: root")
	t.ok(ctx, inner.ZIndex > clipf.ZIndex, "call order")
	b.Finish()

	-- glyph fallback: a TextLabel in the engine's advance cell
	b.Setup2D(800, 600)
	local glyph = {
		ch = 65,
		vxmin = 0,
		vxmax = 0.5,
		vymin = -0.75,
		vymax = 0,
		advance_x = 0.625,
		map_identifier = "x",
		outline = 1,
	}
	-- pen 100, baseline 200, dw = dh = 16
	b.EmitGlyph(glyph, 100, 188, 108, 200, 1, 1, 1, 1, 0)
	local tl = r.pools.text.items[1]
	t.eq(ctx, tl.Text, "A", "glyph text")
	t.eq(ctx, tl.Position.xs, 100 / 800, "pen x")
	t.eq(ctx, tl.Size.xs, 10 / 800, "advance cell width 0.625 * 16")
	t.eq(ctx, tl.TextSize, 32, "em in real pixels (16 con * 2)")
	b.Finish()
	-- with an atlas: an ImageLabel from the map image
	env.glyphAtlas = { x = { image = "rbxassetid://9", width = 448, height = 448 } } :: any
	glyph.txmin, glyph.txmax, glyph.tymin, glyph.tymax = 0.5, 0.5625, 0.25, 0.3125
	b.EmitGlyph(glyph, 100, 188, 108, 200, 1, 1, 1, 1, 0)
	local gi = r.pools.glyph.items[1]
	t.eq(ctx, gi.ImageRectOffset.x, 224, "atlas rect x")
	t.eq(ctx, gi.ImageRectSize.y, 28, "atlas rect h")
	b.Finish()

	-- VID_Finish ends a frame DrawQ_Finish did not end: the frame's unused primitives are hidden
	t.ok(ctx, render.backend.VID_Finish == b.VID_Finish, "install sets render.backend.VID_Finish")
	b.Setup2D(800, 600)
	b.EmitFill(0, 0, 10, 10, 1, 1, 1, 1, 0)
	b.Finish()
	render.backend.VID_Finish()
	t.eq(ctx, r.counts().fill, 1, "VID_Finish after DrawQ_Finish: no second commit")
	render.backend.VID_Finish()
	t.eq(ctx, r.counts().fill, 0, "a frame without DrawQ_Finish: VID_Finish hides the last frame's primitives")

	-- M1-TEX-ALPHA: a jpg whose _alpha.jpg gl_draw merged uses the merged RGBA upload (synthetic table)
	local merged = { ids = { ["gfx/m.jpg"] = 777 }, hasalpha = { ["gfx/m.jpg"] = true } }
	local mt = { kind = "file", name = "gfx/m.jpg", alphaname = "gfx/m_alpha.jpg", width = 8, height = 8 }
	t.eq(ctx, draw2d.resolveImage(env, merged, mt), "rbxassetid://777", "merged id for an accepted pair")
	local noalpha = { kind = "file", name = "gfx/m.jpg", width = 8, height = 8 }
	t.eq(ctx, draw2d.resolveImage(env, merged, noalpha), "rbxassetid://gfx/m.jpg", "no alphaname: plain image")
	local other = { kind = "file", name = "gfx/n.jpg", alphaname = "gfx/n_alpha.jpg", width = 8, height = 8 }
	t.eq(ctx, draw2d.resolveImage(env, merged, other), "rbxassetid://gfx/n.jpg", "pair not uploaded: plain image")
	t.eq(
		ctx,
		draw2d.resolveImage(env, { ids = {}, hasalpha = {} }, mt),
		"rbxassetid://gfx/m.jpg",
		"empty table: unchanged"
	)
	-- through EmitPic of a renderer built with env.merged
	env.merged = merged
	local r2 = draw2d.install(env)
	r2.backend.Setup2D(800, 600)
	-- stylua: ignore
	r2.backend.EmitPic(mt, 0, 0, 8, 8, 0, 0, 1, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0)
	t.eq(ctx, r2.pools.image.items[1].Image, "rbxassetid://777", "EmitPic draws the merged upload")
	r2.backend.Finish()

	gl_draw.backend = saved
	render.vid.width, render.vid.height = savedw, savedh
	gl_draw.vid = savedvid
	for n, f in savedrb do
		render.backend[n] = if f then f else nil
	end
end
