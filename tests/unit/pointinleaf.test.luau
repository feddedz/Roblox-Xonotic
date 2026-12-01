--!strict
-- Mod_Q1BSP_PointInLeaf (engine/model_brush.luau, model_brush.c L145-158) on the hand-made BSP tree of
-- tests/unit/pvs.test.luau:
--   root: plane x = 0      front -> nodeX100, back -> leaf A (cluster 0)
--   nodeX100: plane x = 100 front -> leaf D (solid, cluster -1), back -> nodeY
--   nodeY: plane y = 0     front -> leaf B (cluster 1), back -> leaf C (cluster 2)
-- plus a non-axial plane (type 3: DotProduct with the normal) and a submodel starting at its first clip node.
local t = require("../_lib/t")
local model_brush = require("../../engine/model_brush")

local PointInLeaf = model_brush.Mod_Q1BSP_PointInLeaf

local function plane(axis: number, dist: number): any
	local n = { 0, 0, 0 }
	n[axis + 1] = 1
	return { normal = n, dist = dist, type = axis, signbits = 0 }
end

return function(ctx: t.Ctx)
	local leafA = { clusterindex = 0 }
	local leafB = { clusterindex = 1 }
	local leafC = { clusterindex = 2 }
	local leafD = { clusterindex = -1 }
	local nodeY = { plane = plane(1, 0), children = { leafB, leafC } }
	local nodeX100 = { plane = plane(0, 100), children = { leafD, nodeY } }
	local root = { plane = plane(0, 0), children = { nodeX100, leafA } }
	local model: any = { brush = { data_nodes = { root, nodeX100, nodeY } } }

	t.eq(ctx, PointInLeaf(model, { -50, 0, 0 }), leafA, "x < 0: leaf A")
	t.eq(ctx, PointInLeaf(model, { 50, 10, 0 }), leafB, "0 <= x < 100, y >= 0: leaf B")
	t.eq(ctx, PointInLeaf(model, { 50, -10, 0 }), leafC, "y < 0: leaf C")
	t.eq(ctx, PointInLeaf(model, { 150, 0, 0 }), leafD, "x >= 100: the solid leaf")
	t.eq(ctx, PointInLeaf(model, { 0, 0, 0 }), leafB, "on the plane (d == dist): front child (d < dist is false)")
	t.eq(ctx, PointInLeaf(model, { 100, 0, 0 }).clusterindex, -1, "on x = 100: front (solid)")
	t.eq(ctx, PointInLeaf(nil, { 0, 0, 0 }), nil, "NULL model: NULL")

	-- a diagonal plane x + y = 0 (type 3, normal not normalized on purpose: DotProduct in float)
	local diag = { plane = { normal = { 1, 1, 0 }, dist = 0, type = 3, signbits = 0 }, children = { leafB, leafA } }
	local m2: any = { brush = { data_nodes = { diag } } }
	t.eq(ctx, PointInLeaf(m2, { 3, -2, 99 }), leafB, "x + y = 1 >= 0: front")
	t.eq(ctx, PointInLeaf(m2, { 2, -3, 0 }), leafA, "x + y = -1 < 0: back")
	-- float32 DotProduct: 0.1 * 1 + (-0.1) * 1 rounds each product, the sum is exactly 0 -> front
	t.eq(ctx, PointInLeaf(m2, { 0.1, -0.1, 0 }), leafB, "float32 dot of opposite values is 0: front")

	-- a submodel: starts at brushq1.hulls[0].firstclipnode (node index 2 = nodeY)
	local sub: any =
		{ brush = { data_nodes = { root, nodeX100, nodeY } }, brushq1 = { hulls = { { firstclipnode = 2 } } } }
	t.eq(ctx, PointInLeaf(sub, { -50, -5, 0 }), leafC, "submodel: the walk starts at its first clip node")

	-- the Q3 loader sets brush.PointInLeaf (as Mod_Q3BSP_Load does), which engine/snd_main.luau's PVS test reads
	local src = t.read("engine/model_brush.luau")
	t.ok(
		ctx,
		string.find(src, "mod.brush.PointInLeaf = Mod_Q1BSP_PointInLeaf", 1, true) ~= nil,
		"the loader installs it"
	)
end
