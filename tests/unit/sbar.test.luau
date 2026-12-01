--!strict
-- engine/sbar.luau (sbar.c @xonotic-v0.8.6): Sbar_SortFrags / Sbar_GetSortedPlayerIndex, the team sort.
local t = require("../_lib/t")
local client = require("../../engine/client")
local cvar = require("../../engine/cvar")
local sbar = require("../../engine/sbar")

return function(ctx: t.Ctx)
	cvar.reset()
	local cl = client.cl :: any
	local saved = { cl.maxclients, cl.scores }
	local function scores(list: { { any } })
		cl.maxclients = #list
		cl.scores = {}
		for i, s in list do
			cl.scores[i - 1] = { name = s[1], frags = s[2], colors = s[3] }
		end
	end

	-- frags, descending; ties keep the slot order (the bubble sort swaps only on <); empty names are skipped
	scores({
		{ "a", 5, 0 },
		{ "", 99, 0 },
		{ "b", 10, 0 },
		{ "c", 5, 0 },
		{ "d", -2, 0 },
		{ "e", 10, 0 },
	})
	sbar.gamemode = "xonotic"
	sbar.Sbar_SortFrags()
	t.eq(ctx, sbar.scoreboardlines, 5, "lines")
	local want = { 2, 5, 0, 3, 4 }
	for i, w in want do
		t.eq(ctx, sbar.Sbar_GetSortedPlayerIndex(i - 1), w, "rank " .. (i - 1))
	end
	t.eq(ctx, sbar.Sbar_GetSortedPlayerIndex(5), -1, "past the end")
	t.eq(ctx, sbar.Sbar_GetSortedPlayerIndex(-1), -1, "negative")
	t.eq(ctx, sbar.teamlines, 0, "Xonotic: no team sort (IS_OLDNEXUIZ_DERIVED is false)")

	-- the team sort as C does it (GAME_NEXUIZ, teamplay 1): by colors descending, team totals without -666
	-- spectators, teams by frags descending
	local tp = cvar.static(0, "teamplay", "1", "")
	cvar.Cvar_RegisterVariable(tp)
	sbar.gamemode = "nexuiz"
	scores({
		{ "r1", 3, 4 + 16 * 4 },
		{ "b1", 7, 13 + 16 * 13 },
		{ "r2", 9, 4 + 16 * 4 },
		{ "spec", -666, 13 + 16 * 13 },
		{ "b2", 1, 13 + 16 * 13 },
	})
	sbar.Sbar_SortFrags()
	-- frag order 2, 1, 0, 4, 3; then colors descending (221 blue before 68 red), stable within a color
	local want2 = { 1, 4, 3, 2, 0 }
	for i, w in want2 do
		t.eq(ctx, sbar.Sbar_GetSortedPlayerIndex(i - 1), w, "team rank " .. (i - 1))
	end
	t.eq(ctx, sbar.teamlines, 2, "two teams")
	t.eq(ctx, sbar.teams[0].name, "^4Blue Team", "first team in player order")
	t.eq(ctx, sbar.teams[0].frags, 8, "blue total without the -666 spectator")
	t.eq(ctx, sbar.teams[0].colors, 13 + 16 * 13, "team colors")
	t.eq(ctx, sbar.teams[1].name, "^1Red Team", "second team")
	t.eq(ctx, sbar.teams[1].frags, 12, "red total")
	t.eq(ctx, sbar.teamsort[0], 1, "red team first by frags")
	t.eq(ctx, sbar.teamsort[1], 0, "blue team second")

	-- Sbar_Init registers the cvars and the commands
	sbar.Sbar_Init()
	t.ok(ctx, cvar.Cvar_FindVar("sbar_alpha_bg") ~= nil, "Sbar_Init cvars")

	-- Sbar_ShowFPS (showdate: one info line, right-aligned with its 50% black fill) and Sbar_Draw's crosshair
	local gl_draw = require("../../engine/gl_draw")
	local savedb = gl_draw.backend
	local fills, pics = {}, {}
	gl_draw.backend = {
		EmitFill = function(...: any)
			table.insert(fills, { ... })
		end,
		EmitPic = function(...: any)
			table.insert(pics, { ... })
		end,
	}
	gl_draw.ensure()
	cvar.Cvar_Set("showdate", "1")
	sbar.Sbar_ShowFPS()
	t.eq(ctx, #fills, 1, "one info line background")
	t.eq(ctx, fills[1] and fills[1][2], 480 - 12, "fps_y = vid_conheight - sbar_info_pos - 1 * 12")
	t.eq(ctx, fills[1] and fills[1][8], 0.5, "50% black")
	t.ok(ctx, #pics == 10, "the date drawn (yyyy-mm-dd: 10 image-font glyphs)")
	cvar.Cvar_Set("showdate", "0")
	table.clear(pics)
	local vv = cl.csqc_vidvars
	cl.csqc_vidvars = { drawcrosshair = true, drawenginesbar = false }
	local savedi = cl.intermission
	cl.intermission = 0
	local xh = cvar.static(cvar.CVAR_SAVE, "crosshair", "1", "")
	cvar.Cvar_RegisterVariable(xh)
	sbar.Sbar_Draw()
	t.eq(ctx, #pics, 1, "crosshair drawn")
	t.eq(ctx, pics[1] and pics[1][2], (640 - 16) * 0.5, "crosshair centred (embedded gfx/crosshair1, 16 px)")
	t.eq(ctx, pics[1] and pics[1][1].name, "gfx/crosshair1", "embedded crosshair texture")
	cl.csqc_vidvars, cl.intermission = vv, savedi
	gl_draw.backend = savedb

	sbar.gamemode = "xonotic"
	cl.maxclients, cl.scores = saved[1], saved[2]
	cvar.reset()
end
