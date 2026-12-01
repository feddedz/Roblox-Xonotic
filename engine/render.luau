--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc. (DarkPlaces gl_rmain.c / render.h / palette.c; GPLv2 or later, see
engine/cvar.luau)
]]
--[[
	The engine side of the renderer: gl_rmain.c's global r_refdef (render.h r_refdef_t / r_refdef_view_t /
	r_refdef_scene_t as tables with the C member names) and the parts of gl_rmain.c that decide state rather than
	draw: GL_Main_Init's cvar registration (all its cvars, in C order: GL_MAIN_CVARS, generated from gl_rmain.c),
	R_UpdateVariables (the cvar-to-refdef state), R_RenderView (its scene decisions, up to the GL work) and
	R_RenderView_UpdateViewVectors; plus palette.c's Palette_Init / Palette_Load (the rgb tables: palette_rgb and the
	shirt / pants colormaps CL_SetEntityColormapColors reads; the BGRA texture palettes are the renderer's).
	The OpenGL renderer itself is NOT ported as GL: a Roblox backend draws what the engine decides. Every point
	where gl_rmain.c / gl_backend.c / r_shadow.c ... would do GL work or keep GPU data calls
	render.backend.<C name>(...) (nil = log `NOT YET PORTED: <name> (render backend)` once). There is NO
	visibility culling (R_View_Update / R_View_UpdateEntityVisible are not ported): Roblox draws what exists, the
	backend gets every entity of r_refdef.scene.
	Backend hooks (see the report / platform/render): R_RenderView(r_refdef) (the GL part of R_RenderView, after
	R_RenderView_UpdateViewVectors: R_Shadow_UpdateWorldLightSelection .. R_BlendView: draw the 3D view described
	by r_refdef.view / r_refdef.scene), R_RenderScene(r_refdef) (an overlay view, view.isoverlay),
	R_AnimCache_ClearCache(), R_Textures_Frame(), R_NewMap(worldmodel), R_DecalSystem_Reset(decalsystem),
	R_RTLight_Update(rtlight, isstatic, matrix, color, style, cubemapname, shadow, corona, coronasizescale,
	ambientscale, diffusescale, specularscale, flags), R_CompleteLightPoint(point, flags, lightmapintensity,
	ambientintensity) -> (ambient, diffuse, lightdir), R_FrameData_NewFrame(), R_BufferData_NewFrame(),
	R_HDR_UpdateIrisAdaptation(point), R_ClearScreen(clearcolor {r, g, b, a}), R_UpdateFog(), GL_Finish(), R_Mesh_Start(),
	R_Mesh_Finish(),
	VID_Finish() (cl_screen.c's calls go through render.backend too).
	render.vid is the vid_shared.c `vid` stand-in (width, height, stencil, sRGB3D, stereobuffer, fullscreen): the
	platform sets width / height in pixels whenever its window size is known or changes (VID_Init / VID_Mode are
	not ported); nothing in the engine resets them (not CL_Init, not reset_state). engine/csprogs.luau's
	csprogs.vid is this table. With 0 x 0 R_RenderView draws nothing (C's view.width * view.height == 0 check).
	Representation: r_refdef.scene.entities[i + 1] is C entities[i] (entity_render_t tables of
	client.entity_render_New); scene.tempentities / lights / templights / rtlightstylevalue / lightstylevalue are
	0-based (C index); vec3 / vec4 are 1-based; r_refdef.viewblend[1..4] is C viewblend[0..3]. mplane_t is
	{ normal, dist, type, signbits, normal_and_dist } (the C union's two views are separate members here).
	engine/csprogs.luau and engine/clvm_cmds.luau use this same r_refdef table (csprogs.r_refdef).
]]
local client = require("./client")
local cmd = require("./cmd")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local fs = require("./fs")
local libc = require("./_port/libc")
local matrixlib = require("./matrixlib")

local render = {}

local R = f32.round
local bor = bit32.bor
local CVAR_SAVE, CVAR_READONLY = cvar.CVAR_SAVE, cvar.CVAR_READONLY

local MAX_EDICTS = 32768 -- quakedef.h L139
local MAX_TEMPENTITIES = 4096 -- quakedef.h L195

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end
render.notPorted = notPorted

-- the Roblox backend (see the header): nil = NOT YET PORTED
render.backend = {} :: { [string]: any }
-- (true, results...) when the backend has the function, else false (logged once)
local function backend(name: string, ...: any): (boolean, ...any)
	local f = render.backend[name]
	if f then
		return true, f(...)
	end
	notPorted(name .. " (render backend)")
	return false
end
render.callbackend = backend

-- modules that require this one, resolved on first use
local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end

-- a cvar by name: the registered value, else `dflt` (the C static default of a cvar whose C file is not ported
-- or not registered on this host)
local function cvval(name: string, dflt: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.value else dflt
end
local function cvint(name: string, dflt: number): number
	local v = cvar.Cvar_FindVar(name)
	return if v then v.integer else dflt
end
render.cvval, render.cvint = cvval, cvint

-- vid_shared.c viddef_t vid (the members the engine reads; see the header)
render.vid = { width = 0, height = 0, stencil = false, sRGB3D = false, stereobuffer = false, fullscreen = false }
-- vid_shared.c qboolean vid_hidden
render.vid_hidden = false

-- mplane_t (model_brush.h), zeroed
local function mplane_New(): any
	return { normal = { 0, 0, 0 }, dist = 0, type = 0, signbits = 0, normal_and_dist = { 0, 0, 0, 0 } }
end

-- r_viewport_t (client.h L1773-1787), zeroed
local function viewport_New(): any
	return {
		cameramatrix = matrixlib.new(),
		viewmatrix = matrixlib.new(),
		projectmatrix = matrixlib.new(),
		x = 0,
		y = 0,
		z = 0,
		width = 0,
		height = 0,
		depth = 0,
		type = 0,
		screentodepth = { 0, 0 },
	}
end

-- r_refdef_view_t (client.h L1789-1852), zeroed
function render.r_refdef_view_New(): any
	local frustum = {}
	for i = 1, 6 do
		frustum[i] = mplane_New()
	end
	return {
		matrix = matrixlib.new(),
		inverse_matrix = matrixlib.new(),
		origin = { 0, 0, 0 },
		forward = { 0, 0, 0 },
		left = { 0, 0, 0 },
		right = { 0, 0, 0 },
		up = { 0, 0, 0 },
		numfrustumplanes = 0,
		frustum = frustum, -- mplane_t frustum[6] (C element i at [i + 1])
		useclipplane = false,
		usecustompvs = false,
		clipplane = mplane_New(),
		frustum_x = 0, -- float
		frustum_y = 0, -- float
		frustumcorner = { { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 } },
		useperspective = 0, -- int
		ortho_x = 0, -- float
		ortho_y = 0, -- float
		x = 0,
		y = 0,
		z = 0,
		width = 0,
		height = 0,
		depth = 0,
		viewport = viewport_New(),
		colormask = { 0, 0, 0, 0 }, -- int colormask[4]
		colorscale = 0, -- float
		clear = false,
		isoverlay = false,
		ismain = false,
		showdebug = false,
		cullface_front = 0,
		cullface_back = 0,
		quality = 0, -- float
	}
end

-- r_refdef_scene_t (client.h L1881-1927), zeroed
local function scene_New(): any
	return {
		extraupdate = false,
		time = 0, -- double
		worldentity = nil, -- entity_render_t *
		worldmodel = nil, -- dp_model_t *
		entities = {} :: { any }, -- entity_render_t **entities: C element i at [i + 1]
		numentities = 0,
		maxentities = 0,
		tempentities = {} :: { [number]: any }, -- entity_render_t tempentities[maxtempentities] (0-based)
		numtempentities = 0,
		maxtempentities = 0,
		expandtempentities = false,
		lights = {} :: { [number]: any }, -- rtlight_t *lights[MAX_DLIGHTS] (0-based)
		templights = {} :: { [number]: any }, -- rtlight_t templights[MAX_DLIGHTS] (0-based)
		numlights = 0,
		rtlightstylevalue = {} :: { [number]: number }, -- float[MAX_LIGHTSTYLES] (0-based, nil = 0)
		lightstylevalue = {} :: { [number]: number }, -- unsigned short[MAX_LIGHTSTYLES] (0-based, nil = 0)
		ambientintensity = 0, -- float
		lightmapintensity = 0, -- float
		rtworld = false,
		rtworldshadows = false,
		rtdlight = false,
		rtdlightshadows = false,
	}
end

-- r_refdef_t (client.h L1929-2004), zeroed; written into `r` (the table keeps its identity: memset in place)
local function refdef_Fill(r: any)
	table.clear(r)
	r.frustumscale_x = 0 -- float
	r.frustumscale_y = 0
	r.view = render.r_refdef_view_New()
	r.viewcache = {
		maxentities = 0,
		world_numclusters = 0,
		world_numclusterbytes = 0,
		world_numleafs = 0,
		world_numsurfaces = 0,
		entityvisible = nil,
		world_pvsbits = nil,
		world_leafvisible = nil,
		world_surfacevisible = nil,
		world_novis = false,
	}
	r.nearclip = 0 -- double
	r.farclip = 0 -- double
	r.viewblend = { 0, 0, 0, 0 } -- float viewblend[4]
	r.scene = scene_New()
	r.fogplane = { 0, 0, 0, 0 }
	r.fogplaneviewdist = 0
	r.fogplaneviewabove = false
	r.fogheightfade = 0
	r.fogcolor = { 0, 0, 0 }
	r.fogrange = 0
	r.fograngerecip = 0
	r.fogmasktabledistmultiplier = 0
	r.fogmasktable = {} -- float fogmasktable[FOGMASKTABLEWIDTH] (0-based, nil = 0; filled by the renderer)
	r.fogmasktable_start, r.fogmasktable_alpha, r.fogmasktable_range, r.fogmasktable_density = 0, 0, 0, 0
	r.fog_density = 0
	r.fog_red = 0
	r.fog_green = 0
	r.fog_blue = 0
	r.fog_alpha = 0
	r.fog_start = 0
	r.fog_end = 0
	r.fog_height = 0
	r.fog_fadedepth = 0
	r.fogenabled = false
	r.oldgl_fogenable = false
	r.fog_height_texturename = ""
	r.fog_height_table1d = nil
	r.fog_height_table2d = nil
	r.fog_height_tablesize = 0
	r.fog_height_tablescale = 0
	r.fog_height_texcoordscale = 0
	r.fogheighttexturename = ""
	r.draw2dstage = 0
	r.envmap = false
	r.polygonfactor = 0
	r.polygonoffset = 0
	r.shadowpolygonfactor = 0
	r.shadowpolygonoffset = 0
	r.lastdrawscreentime = 0 -- double
	r.stats = {} -- int stats[r_stat_count] (0-based, nil = 0)
end

-- r_refdef_t r_refdef (gl_rmain.c L64): one table for the life of the process
render.r_refdef = {} :: any
refdef_Fill(render.r_refdef)

-- memset(&r_refdef, 0, sizeof(r_refdef)) (CL_Init), in place
function render.R_RefDef_Clear()
	refdef_Fill(render.r_refdef)
end

-- the r_refdef setup of cl_main.c CL_Init L2696-2703 (memset + the scene entity / temp entity arrays)
function render.CL_Init_RefDef()
	local r_refdef = render.r_refdef
	refdef_Fill(r_refdef)
	-- max entities sent to renderer per frame
	r_refdef.scene.maxentities = MAX_EDICTS + 256 + 512
	r_refdef.scene.entities = {} -- (Mem_Alloc'd pointer array)
	-- max temp entities
	r_refdef.scene.maxtempentities = MAX_TEMPENTITIES
	r_refdef.scene.tempentities = {} -- (Mem_Alloc'd entity_render_t array: created zeroed on use)
end

-- the zeroed static of a fresh process (tests): the scene setup CL_Init makes, r_refdef keeps its identity
-- (render.vid is the platform's window: not reset here)
function render.reset_state()
	render.CL_Init_RefDef()
end
render.reset_state()

--[[
	gl_rmain.c cvars: GL_Main_Init's registrations in C order { C variable, flags, name, default, description }
	(GENERATED from gl_rmain.c GL_Main_Init by a one-off script; the GAME_NEHAHRA block is not taken for
	Xonotic). Registered into host.cv by C variable name.
]]
render.GL_MAIN_CVARS = {
	{
		"r_motionblur",
		CVAR_SAVE,
		"r_motionblur",
		"0",
		"screen motionblur - value represents intensity, somewhere around 0.5 recommended - NOTE: bad performance on multi-gpu!",
	},
	{
		"r_damageblur",
		CVAR_SAVE,
		"r_damageblur",
		"0",
		"screen motionblur based on damage - value represents intensity, somewhere around 0.5 recommended - NOTE: bad performance on multi-gpu!",
	},
	{
		"r_motionblur_averaging",
		CVAR_SAVE,
		"r_motionblur_averaging",
		"0.1",
		"sliding average reaction time for velocity (higher = slower adaption to change)",
	},
	{
		"r_motionblur_randomize",
		CVAR_SAVE,
		"r_motionblur_randomize",
		"0.1",
		"randomizing coefficient to workaround ghosting",
	},
	{
		"r_motionblur_minblur",
		CVAR_SAVE,
		"r_motionblur_minblur",
		"0.5",
		"factor of blur to apply at all times (always have this amount of blur no matter what the other factors are)",
	},
	{ "r_motionblur_maxblur", CVAR_SAVE, "r_motionblur_maxblur", "0.9", "maxmimum amount of blur" },
	{
		"r_motionblur_velocityfactor",
		CVAR_SAVE,
		"r_motionblur_velocityfactor",
		"1",
		"factoring in of player velocity to the blur equation - the faster the player moves around the map, the more blur they get",
	},
	{
		"r_motionblur_velocityfactor_minspeed",
		CVAR_SAVE,
		"r_motionblur_velocityfactor_minspeed",
		"400",
		"lower value of velocity when it starts to factor into blur equation",
	},
	{
		"r_motionblur_velocityfactor_maxspeed",
		CVAR_SAVE,
		"r_motionblur_velocityfactor_maxspeed",
		"800",
		"upper value of velocity when it reaches the peak factor into blur equation",
	},
	{
		"r_motionblur_mousefactor",
		CVAR_SAVE,
		"r_motionblur_mousefactor",
		"2",
		"factoring in of mouse acceleration to the blur equation - the faster the player turns their mouse, the more blur they get",
	},
	{
		"r_motionblur_mousefactor_minspeed",
		CVAR_SAVE,
		"r_motionblur_mousefactor_minspeed",
		"0",
		"lower value of mouse acceleration when it starts to factor into blur equation",
	},
	{
		"r_motionblur_mousefactor_maxspeed",
		CVAR_SAVE,
		"r_motionblur_mousefactor_maxspeed",
		"50",
		"upper value of mouse acceleration when it reaches the peak factor into blur equation",
	},
	{
		"r_equalize_entities_fullbright",
		CVAR_SAVE,
		"r_equalize_entities_fullbright",
		"0",
		"render fullbright entities by equalizing their lightness, not by not rendering light (DEPRECATED)",
	},
	{
		"r_equalize_entities_minambient",
		CVAR_SAVE,
		"r_equalize_entities_minambient",
		"0.5",
		"light equalizing: ensure at least this ambient/diffuse ratio (DEPRECATED)",
	},
	{
		"r_equalize_entities_by",
		CVAR_SAVE,
		"r_equalize_entities_by",
		"0.7",
		"light equalizing: exponent of dynamics compression (0 = no compression, 1 = full compression) (DEPRECATED)",
	},
	{
		"r_equalize_entities_to",
		CVAR_SAVE,
		"r_equalize_entities_to",
		"0.8",
		"light equalizing: target light level (DEPRECATED)",
	},
	{
		"r_depthfirst",
		CVAR_SAVE,
		"r_depthfirst",
		"0",
		"renders a depth-only version of the scene before normal rendering begins to eliminate overdraw, values: 0 = off, 1 = world depth, 2 = world and model depth",
	},
	{
		"r_useinfinitefarclip",
		CVAR_SAVE,
		"r_useinfinitefarclip",
		"1",
		"enables use of a special kind of projection matrix that has an extremely large farclip",
	},
	{
		"r_farclip_base",
		0,
		"r_farclip_base",
		"65536",
		"farclip (furthest visible distance) for rendering when r_useinfinitefarclip is 0",
	},
	{ "r_farclip_world", 0, "r_farclip_world", "2", "adds map size to farclip multiplied by this value" },
	{ "r_nearclip", 0, "r_nearclip", "1", "distance from camera of nearclip plane" },
	{
		"r_deformvertexes",
		0,
		"r_deformvertexes",
		"1",
		"allows use of deformvertexes in shader files (can be turned off to check performance impact)",
	},
	{
		"r_transparent",
		0,
		"r_transparent",
		"1",
		"allows use of transparent surfaces (can be turned off to check performance impact)",
	},
	{
		"r_transparent_alphatocoverage",
		0,
		"r_transparent_alphatocoverage",
		"1",
		"enables GL_ALPHA_TO_COVERAGE antialiasing technique on alphablend and alphatest surfaces when using vid_samples 2 or higher",
	},
	{
		"r_transparent_sortsurfacesbynearest",
		0,
		"r_transparent_sortsurfacesbynearest",
		"1",
		"sort entity and world surfaces by nearest point on bounding box instead of using the center of the bounding box, usually reduces sorting artifacts",
	},
	{
		"r_transparent_useplanardistance",
		0,
		"r_transparent_useplanardistance",
		"0",
		"sort transparent meshes by distance from view plane rather than spherical distance to the chosen point",
	},
	{ "r_showoverdraw", 0, "r_showoverdraw", "0", "shows overlapping geometry" },
	{
		"r_showbboxes",
		0,
		"r_showbboxes",
		"0",
		"shows bounding boxes of server entities, value controls opacity scaling (1 = 10%,  10 = 100%)",
	},
	{
		"r_showbboxes_client",
		0,
		"r_showbboxes_client",
		"0",
		"shows bounding boxes of clientside qc entities, value controls opacity scaling (1 = 10%,  10 = 100%)",
	},
	{
		"r_showsurfaces",
		0,
		"r_showsurfaces",
		"0",
		"1 shows surfaces as different colors, or a value of 2 shows triangle draw order (for analyzing whether meshes are optimized for vertex cache)",
	},
	{ "r_showtris", 0, "r_showtris", "0", "shows triangle outlines, value controls brightness (can be above 1)" },
	{
		"r_shownormals",
		0,
		"r_shownormals",
		"0",
		"shows per-vertex surface normals and tangent vectors for bumpmapped lighting",
	},
	{
		"r_showlighting",
		0,
		"r_showlighting",
		"0",
		"shows areas lit by lights, useful for finding out why some areas of a map render slowly (bright orange = lots of passes = slow), a value of 2 disables depth testing which can be interesting but not very useful",
	},
	{
		"r_showshadowvolumes",
		0,
		"r_showshadowvolumes",
		"0",
		"shows areas shadowed by lights, useful for finding out why some areas of a map render slowly (bright blue = lots of passes = slow), a value of 2 disables depth testing which can be interesting but not very useful",
	},
	{
		"r_showcollisionbrushes",
		0,
		"r_showcollisionbrushes",
		"0",
		"draws collision brushes in quake3 maps (mode 1), mode 2 disables rendering of world (trippy!)",
	},
	{
		"r_showcollisionbrushes_polygonfactor",
		0,
		"r_showcollisionbrushes_polygonfactor",
		"-1",
		"expands outward the brush polygons a little bit, used to make collision brushes appear infront of walls",
	},
	{
		"r_showcollisionbrushes_polygonoffset",
		0,
		"r_showcollisionbrushes_polygonoffset",
		"0",
		"nudges brush polygon depth in hardware depth units, used to make collision brushes appear infront of walls",
	},
	{
		"r_showdisabledepthtest",
		0,
		"r_showdisabledepthtest",
		"0",
		"disables depth testing on r_show* cvars, allowing you to see what hidden geometry the graphics card is processing",
	},
	{
		"r_drawportals",
		0,
		"r_drawportals",
		"0",
		"shows portals (separating polygons) in world interior in quake1 maps",
	},
	{ "r_drawentities", 0, "r_drawentities", "1", "draw entities (doors, players, projectiles, etc)" },
	{ "r_draw2d", 0, "r_draw2d", "1", "draw 2D stuff (dangerous to turn off)" },
	{ "r_drawworld", 0, "r_drawworld", "1", "draw world (most static stuff)" },
	{ "r_cullentities_trace", 0, "r_cullentities_trace", "1", "probabistically cull invisible entities" },
	{
		"r_cullentities_trace_entityocclusion",
		0,
		"r_cullentities_trace_entityocclusion",
		"1",
		"check for occluding entities such as doors, not just world hull",
	},
	{
		"r_cullentities_trace_samples",
		0,
		"r_cullentities_trace_samples",
		"2",
		"number of samples to test for entity culling (in addition to center sample)",
	},
	{
		"r_cullentities_trace_tempentitysamples",
		0,
		"r_cullentities_trace_tempentitysamples",
		"-1",
		"number of samples to test for entity culling of temp entities (including all CSQC entities), -1 disables trace culling on these entities to prevent flicker (pvs still applies)",
	},
	{ "r_cullentities_trace_enlarge", 0, "r_cullentities_trace_enlarge", "0", "box enlargement for entity culling" },
	{
		"r_cullentities_trace_delay",
		0,
		"r_cullentities_trace_delay",
		"1",
		"number of seconds until the entity gets actually culled",
	},
	{
		"r_cullentities_trace_eyejitter",
		0,
		"r_cullentities_trace_eyejitter",
		"16",
		"randomly offset rays from the eye by this much to reduce the odds of flickering",
	},
	{ "r_sortentities", 0, "r_sortentities", "0", "sort entities before drawing (might be faster)" },
	{ "r_drawviewmodel", 0, "r_drawviewmodel", "1", "draw your weapon model" },
	{ "r_drawexteriormodel", 0, "r_drawexteriormodel", "1", "draw your player model (e.g. in chase cam, reflections)" },
	{ "r_speeds", 0, "r_speeds", "0", "displays rendering statistics and per-subsystem timings" },
	{
		"r_fullbrights",
		CVAR_SAVE,
		"r_fullbrights",
		"1",
		"enables glowing pixels in quake textures (changes need r_restart to take effect)",
	},
	{ "r_wateralpha", CVAR_SAVE, "r_wateralpha", "1", "opacity of water polygons" },
	{ "r_dynamic", CVAR_SAVE, "r_dynamic", "1", "enables dynamic lights (rocket glow and such)" },
	{ "r_fakelight", 0, "r_fakelight", "0", "render 'fake' lighting instead of real lightmaps (DEPRECATED)" },
	{ "r_fakelight_intensity", 0, "r_fakelight_intensity", "0.75", "fakelight intensity modifier (DEPRECATED)" },
	{
		"r_fullbright_directed",
		0,
		"r_fullbright_directed",
		"0",
		"render fullbright things (unlit worldmodel and EF_FULLBRIGHT entities, but not fullbright shaders) using a constant light direction instead to add more depth while keeping uniform brightness",
	},
	{
		"r_fullbright_directed_ambient",
		0,
		"r_fullbright_directed_ambient",
		"0.5",
		"ambient light multiplier for directed fullbright",
	},
	{
		"r_fullbright_directed_diffuse",
		0,
		"r_fullbright_directed_diffuse",
		"0.75",
		"diffuse light multiplier for directed fullbright",
	},
	{
		"r_fullbright_directed_pitch",
		0,
		"r_fullbright_directed_pitch",
		"20",
		"constant pitch direction ('height') of the fake light source to use for fullbright",
	},
	{
		"r_fullbright_directed_pitch_relative",
		0,
		"r_fullbright_directed_pitch_relative",
		"0",
		"whether r_fullbright_directed_pitch is interpreted as absolute (0) or relative (1) pitch",
	},
	{ "r_fullbright", 0, "r_fullbright", "0", "makes map very bright and renders faster" },
	{
		"r_shadows",
		CVAR_SAVE,
		"r_shadows",
		"0",
		"casts fake stencil shadows from models onto the world (rtlights are unaffected by this); when set to 2, always cast the shadows in the direction set by r_shadows_throwdirection, otherwise use the model lighting.",
	},
	{ "r_shadows_darken", CVAR_SAVE, "r_shadows_darken", "0.5", "how much shadowed areas will be darkened" },
	{
		"r_shadows_drawafterrtlighting",
		CVAR_SAVE,
		"r_shadows_drawafterrtlighting",
		"0",
		"draw fake shadows AFTER realtime lightning is drawn. May be useful for simulating fast sunlight on large outdoor maps with only one noshadow rtlight. The price is less realistic appearance of dynamic light shadows.",
	},
	{ "r_shadows_castfrombmodels", CVAR_SAVE, "r_shadows_castfrombmodels", "0", "do cast shadows from bmodels" },
	{ "r_shadows_throwdistance", CVAR_SAVE, "r_shadows_throwdistance", "500", "how far to cast shadows from models" },
	{
		"r_shadows_throwdirection",
		CVAR_SAVE,
		"r_shadows_throwdirection",
		"0 0 -1",
		"override throwing direction for r_shadows 2",
	},
	{ "r_shadows_focus", CVAR_SAVE, "r_shadows_focus", "0 0 0", "offset the shadowed area focus" },
	{
		"r_shadows_shadowmapscale",
		CVAR_SAVE,
		"r_shadows_shadowmapscale",
		"0.25",
		"higher values increase shadowmap quality at a cost of area covered (multiply global shadowmap precision) for fake shadows. Needs shadowmapping ON.",
	},
	{
		"r_shadows_shadowmapbias",
		CVAR_SAVE,
		"r_shadows_shadowmapbias",
		"-1",
		"sets shadowmap bias for fake shadows. -1 sets the value of r_shadow_shadowmapping_bias. Needs shadowmapping ON.",
	},
	{
		"r_q1bsp_skymasking",
		0,
		"r_q1bsp_skymasking",
		"1",
		"allows sky polygons in quake1 maps to obscure other geometry",
	},
	{
		"r_polygonoffset_submodel_factor",
		0,
		"r_polygonoffset_submodel_factor",
		"0",
		"biases depth values of world submodels such as doors, to prevent z-fighting artifacts in Quake maps",
	},
	{
		"r_polygonoffset_submodel_offset",
		0,
		"r_polygonoffset_submodel_offset",
		"14",
		"biases depth values of world submodels such as doors, to prevent z-fighting artifacts in Quake maps",
	},
	{
		"r_polygonoffset_decals_factor",
		0,
		"r_polygonoffset_decals_factor",
		"0",
		"biases depth values of decals to prevent z-fighting artifacts",
	},
	{
		"r_polygonoffset_decals_offset",
		0,
		"r_polygonoffset_decals_offset",
		"-14",
		"biases depth values of decals to prevent z-fighting artifacts",
	},
	{ "r_fog_exp2", 0, "r_fog_exp2", "0", "uses GL_EXP2 fog (as in Nehahra) rather than realistic GL_EXP fog" },
	{ "r_fog_clear", 0, "r_fog_clear", "1", "clears renderbuffer with fog color before render starts" },
	{ "r_drawfog", CVAR_SAVE, "r_drawfog", "1", "allows one to disable fog rendering" },
	{
		"r_transparentdepthmasking",
		CVAR_SAVE,
		"r_transparentdepthmasking",
		"0",
		"enables depth writes on transparent meshes whose materially is normally opaque, this prevents seeing the inside of a transparent mesh",
	},
	{
		"r_transparent_sortmindist",
		CVAR_SAVE,
		"r_transparent_sortmindist",
		"0",
		"lower distance limit for transparent sorting",
	},
	{
		"r_transparent_sortmaxdist",
		CVAR_SAVE,
		"r_transparent_sortmaxdist",
		"32768",
		"upper distance limit for transparent sorting",
	},
	{
		"r_transparent_sortarraysize",
		CVAR_SAVE,
		"r_transparent_sortarraysize",
		"4096",
		"number of distance-sorting layers",
	},
	{
		"r_texture_dds_load",
		CVAR_SAVE,
		"r_texture_dds_load",
		"0",
		"load compressed dds/filename.dds texture instead of filename.tga, if the file exists (requires driver support)",
	},
	{
		"r_texture_dds_save",
		CVAR_SAVE,
		"r_texture_dds_save",
		"0",
		"save compressed dds/filename.dds texture when filename.tga is loaded, so that it can be loaded instead next time",
	},
	{
		"r_textureunits",
		0,
		"r_textureunits",
		"32",
		"number of texture units to use in GL 1.1 and GL 1.3 rendering paths",
	},
	{ "gl_combine", CVAR_READONLY, "gl_combine", "1", "indicates whether the OpenGL 1.3 rendering path is active" },
	{
		"r_usedepthtextures",
		CVAR_SAVE,
		"r_usedepthtextures",
		"1",
		"use depth texture instead of depth renderbuffer where possible, uses less video memory but may render slower (or faster) depending on hardware",
	},
	{
		"r_viewfbo",
		CVAR_SAVE,
		"r_viewfbo",
		"0",
		"enables use of an 8bit (1) or 16bit (2) or 32bit (3) per component float framebuffer render, which may be at a different resolution than the video mode",
	},
	{
		"r_viewscale",
		CVAR_SAVE,
		"r_viewscale",
		"1",
		"scaling factor for resolution of the fbo rendering method, must be > 0, can be above 1 for a costly antialiasing behavior, typical values are 0.5 for 1/4th as many pixels rendered, or 1 for normal rendering",
	},
	{ "r_viewscale_fpsscaling", CVAR_SAVE, "r_viewscale_fpsscaling", "0", "change resolution based on framerate" },
	{ "r_viewscale_fpsscaling_min", CVAR_SAVE, "r_viewscale_fpsscaling_min", "0.0625", "worst acceptable quality" },
	{
		"r_viewscale_fpsscaling_multiply",
		CVAR_SAVE,
		"r_viewscale_fpsscaling_multiply",
		"5",
		"adjust quality up or down by the frametime difference from 1.0/target, multiplied by this factor",
	},
	{
		"r_viewscale_fpsscaling_stepsize",
		CVAR_SAVE,
		"r_viewscale_fpsscaling_stepsize",
		"0.01",
		"smallest adjustment to hit the target framerate (this value prevents minute oscillations)",
	},
	{
		"r_viewscale_fpsscaling_stepmax",
		CVAR_SAVE,
		"r_viewscale_fpsscaling_stepmax",
		"1.00",
		"largest adjustment to hit the target framerate (this value prevents wild overshooting of the estimate)",
	},
	{ "r_viewscale_fpsscaling_target", CVAR_SAVE, "r_viewscale_fpsscaling_target", "70", "desired framerate" },
	{ "r_glsl", CVAR_READONLY, "r_glsl", "1", "indicates whether the OpenGL 2.0 rendering path is active" },
	{
		"r_glsl_deluxemapping",
		CVAR_SAVE,
		"r_glsl_deluxemapping",
		"1",
		"use per pixel lighting on deluxemap-compiled q3bsp maps (or a value of 2 forces deluxemap shading even without deluxemaps)",
	},
	{
		"r_glsl_offsetmapping",
		CVAR_SAVE,
		"r_glsl_offsetmapping",
		"0",
		"offset mapping effect (also known as parallax mapping or virtual displacement mapping)",
	},
	{
		"r_glsl_offsetmapping_steps",
		CVAR_SAVE,
		"r_glsl_offsetmapping_steps",
		"2",
		"offset mapping steps (note: too high values may be not supported by your GPU)",
	},
	{
		"r_glsl_offsetmapping_reliefmapping",
		CVAR_SAVE,
		"r_glsl_offsetmapping_reliefmapping",
		"0",
		"relief mapping effect (higher quality)",
	},
	{
		"r_glsl_offsetmapping_reliefmapping_steps",
		CVAR_SAVE,
		"r_glsl_offsetmapping_reliefmapping_steps",
		"10",
		"relief mapping steps (note: too high values may be not supported by your GPU)",
	},
	{
		"r_glsl_offsetmapping_reliefmapping_refinesteps",
		CVAR_SAVE,
		"r_glsl_offsetmapping_reliefmapping_refinesteps",
		"5",
		"relief mapping refine steps (these are a binary search executed as the last step as given by r_glsl_offsetmapping_reliefmapping_steps)",
	},
	{
		"r_glsl_offsetmapping_scale",
		CVAR_SAVE,
		"r_glsl_offsetmapping_scale",
		"0.04",
		"how deep the offset mapping effect is",
	},
	{
		"r_glsl_offsetmapping_lod",
		CVAR_SAVE,
		"r_glsl_offsetmapping_lod",
		"0",
		"apply distance-based level-of-detail correction to number of offsetmappig steps, effectively making it render faster on large open-area maps",
	},
	{
		"r_glsl_offsetmapping_lod_distance",
		CVAR_SAVE,
		"r_glsl_offsetmapping_lod_distance",
		"32",
		"first LOD level distance, second level (-50% steps) is 2x of this, third (33%) - 3x etc.",
	},
	{ "r_glsl_postprocess", CVAR_SAVE, "r_glsl_postprocess", "0", "use a GLSL postprocessing shader" },
	{
		"r_glsl_postprocess_uservec1",
		CVAR_SAVE,
		"r_glsl_postprocess_uservec1",
		"0 0 0 0",
		"a 4-component vector to pass as uservec1 to the postprocessing shader (only useful if default.glsl has been customized)",
	},
	{
		"r_glsl_postprocess_uservec2",
		CVAR_SAVE,
		"r_glsl_postprocess_uservec2",
		"0 0 0 0",
		"a 4-component vector to pass as uservec2 to the postprocessing shader (only useful if default.glsl has been customized)",
	},
	{
		"r_glsl_postprocess_uservec3",
		CVAR_SAVE,
		"r_glsl_postprocess_uservec3",
		"0 0 0 0",
		"a 4-component vector to pass as uservec3 to the postprocessing shader (only useful if default.glsl has been customized)",
	},
	{
		"r_glsl_postprocess_uservec4",
		CVAR_SAVE,
		"r_glsl_postprocess_uservec4",
		"0 0 0 0",
		"a 4-component vector to pass as uservec4 to the postprocessing shader (only useful if default.glsl has been customized)",
	},
	{
		"r_glsl_postprocess_uservec1_enable",
		CVAR_SAVE,
		"r_glsl_postprocess_uservec1_enable",
		"1",
		"enables postprocessing uservec1 usage, creates USERVEC1 define (only useful if default.glsl has been customized)",
	},
	{
		"r_glsl_postprocess_uservec2_enable",
		CVAR_SAVE,
		"r_glsl_postprocess_uservec2_enable",
		"1",
		"enables postprocessing uservec2 usage, creates USERVEC1 define (only useful if default.glsl has been customized)",
	},
	{
		"r_glsl_postprocess_uservec3_enable",
		CVAR_SAVE,
		"r_glsl_postprocess_uservec3_enable",
		"1",
		"enables postprocessing uservec3 usage, creates USERVEC1 define (only useful if default.glsl has been customized)",
	},
	{
		"r_glsl_postprocess_uservec4_enable",
		CVAR_SAVE,
		"r_glsl_postprocess_uservec4_enable",
		"1",
		"enables postprocessing uservec4 usage, creates USERVEC1 define (only useful if default.glsl has been customized)",
	},
	{ "r_celshading", CVAR_SAVE, "r_celshading", "0", "cartoon-style light shading (OpenGL 2.x only)" },
	{
		"r_celoutlines",
		CVAR_SAVE,
		"r_celoutlines",
		"0",
		"cartoon-style outlines (requires r_shadow_deferred; OpenGL 2.x only)",
	},
	{
		"r_water",
		CVAR_SAVE,
		"r_water",
		"0",
		"whether to use reflections and refraction on water surfaces (note: r_wateralpha must be set below 1)",
	},
	{
		"r_water_cameraentitiesonly",
		CVAR_SAVE,
		"r_water_cameraentitiesonly",
		"0",
		"whether to only show QC-defined reflections/refractions (typically used for camera- or portal-like effects)",
	},
	{
		"r_water_resolutionmultiplier",
		CVAR_SAVE,
		"r_water_resolutionmultiplier",
		"0.5",
		"multiplier for screen resolution when rendering refracted/reflected scenes, 1 is full quality, lower values are faster",
	},
	{
		"r_water_clippingplanebias",
		CVAR_SAVE,
		"r_water_clippingplanebias",
		"1",
		"a rather technical setting which avoids black pixels around water edges",
	},
	{ "r_water_refractdistort", CVAR_SAVE, "r_water_refractdistort", "0.01", "how much water refractions shimmer" },
	{ "r_water_reflectdistort", CVAR_SAVE, "r_water_reflectdistort", "0.01", "how much water reflections shimmer" },
	{ "r_water_scissormode", 0, "r_water_scissormode", "3", "scissor (1) or cull (2) or both (3) water renders" },
	{
		"r_water_lowquality",
		0,
		"r_water_lowquality",
		"0",
		"special option to accelerate water rendering, 1 disables shadows and particles, 2 disables all dynamic lights",
	},
	{
		"r_water_hideplayer",
		CVAR_SAVE,
		"r_water_hideplayer",
		"0",
		"if set to 1 then player will be hidden in refraction views, if set to 2 then player will also be hidden in reflection views, player is always visible in camera views",
	},
	{
		"r_water_fbo",
		CVAR_SAVE,
		"r_water_fbo",
		"1",
		"enables use of render to texture for water effects, otherwise copy to texture is used (slower)",
	},
	{ "r_lerpsprites", CVAR_SAVE, "r_lerpsprites", "0", "enables animation smoothing on sprites" },
	{ "r_lerpmodels", CVAR_SAVE, "r_lerpmodels", "1", "enables animation smoothing on models" },
	{ "r_lerplightstyles", CVAR_SAVE, "r_lerplightstyles", "0", "enable animation smoothing on flickering lights" },
	{ "r_waterscroll", CVAR_SAVE, "r_waterscroll", "1", "makes water scroll around, value controls how much" },
	{ "r_bloom", CVAR_SAVE, "r_bloom", "0", "enables bloom effect (makes bright pixels affect neighboring pixels)" },
	{ "r_bloom_colorscale", CVAR_SAVE, "r_bloom_colorscale", "1", "how bright the glow is" },
	{ "r_bloom_brighten", CVAR_SAVE, "r_bloom_brighten", "2", "how bright the glow is, after subtract/power" },
	{ "r_bloom_blur", CVAR_SAVE, "r_bloom_blur", "4", "how large the glow is" },
	{
		"r_bloom_resolution",
		CVAR_SAVE,
		"r_bloom_resolution",
		"320",
		"what resolution to perform the bloom effect at (independent of screen resolution)",
	},
	{ "r_bloom_colorexponent", CVAR_SAVE, "r_bloom_colorexponent", "1", "how exaggerated the glow is" },
	{
		"r_bloom_colorsubtract",
		CVAR_SAVE,
		"r_bloom_colorsubtract",
		"0.125",
		"reduces bloom colors by a certain amount",
	},
	{
		"r_bloom_scenebrightness",
		CVAR_SAVE,
		"r_bloom_scenebrightness",
		"1",
		"global rendering brightness when bloom is enabled",
	},
	{ "r_hdr_scenebrightness", CVAR_SAVE, "r_hdr_scenebrightness", "1", "global rendering brightness" },
	{
		"r_hdr_glowintensity",
		CVAR_SAVE,
		"r_hdr_glowintensity",
		"1",
		"how bright light emitting textures should appear",
	},
	{
		"r_hdr_irisadaptation",
		CVAR_SAVE,
		"r_hdr_irisadaptation",
		"0",
		"adjust scene brightness according to light intensity at player location",
	},
	{
		"r_hdr_irisadaptation_multiplier",
		CVAR_SAVE,
		"r_hdr_irisadaptation_multiplier",
		"2",
		"brightness at which value will be 1.0",
	},
	{
		"r_hdr_irisadaptation_minvalue",
		CVAR_SAVE,
		"r_hdr_irisadaptation_minvalue",
		"0.5",
		"minimum value that can result from multiplier / brightness",
	},
	{
		"r_hdr_irisadaptation_maxvalue",
		CVAR_SAVE,
		"r_hdr_irisadaptation_maxvalue",
		"4",
		"maximum value that can result from multiplier / brightness",
	},
	{
		"r_hdr_irisadaptation_value",
		0,
		"r_hdr_irisadaptation_value",
		"1",
		"current value as scenebrightness multiplier, changes continuously when irisadaptation is active",
	},
	{
		"r_hdr_irisadaptation_fade_up",
		CVAR_SAVE,
		"r_hdr_irisadaptation_fade_up",
		"0.1",
		"fade rate at which value adjusts to darkness",
	},
	{
		"r_hdr_irisadaptation_fade_down",
		CVAR_SAVE,
		"r_hdr_irisadaptation_fade_down",
		"0.5",
		"fade rate at which value adjusts to brightness",
	},
	{
		"r_hdr_irisadaptation_radius",
		CVAR_SAVE,
		"r_hdr_irisadaptation_radius",
		"15",
		"lighting within this many units of the eye is averaged",
	},
	{
		"r_smoothnormals_areaweighting",
		0,
		"r_smoothnormals_areaweighting",
		"1",
		"uses significantly faster (and supposedly higher quality) area-weighted vertex normals and tangent vectors rather than summing normalized triangle normals and tangents",
	},
	{
		"developer_texturelogging",
		0,
		"developer_texturelogging",
		"0",
		"produces a textures.log file containing names of skins and map textures the engine tried to load",
	},
	{
		"gl_lightmaps",
		0,
		"gl_lightmaps",
		"0",
		"draws only lightmaps, no texture (for level designers), a value of 2 keeps normalmap shading",
	},
	{ "r_test", 0, "r_test", "0", "internal development use only, leave it alone (usually does nothing anyway)" },
	{
		"r_batch_multidraw",
		CVAR_SAVE,
		"r_batch_multidraw",
		"1",
		"issue multiple glDrawElements calls when rendering a batch of surfaces with the same texture (otherwise the index data is copied to make it one draw)",
	},
	{
		"r_batch_multidraw_mintriangles",
		CVAR_SAVE,
		"r_batch_multidraw_mintriangles",
		"0",
		"minimum number of triangles to activate multidraw path (copying small groups of triangles may be faster)",
	},
	{
		"r_batch_debugdynamicvertexpath",
		CVAR_SAVE,
		"r_batch_debugdynamicvertexpath",
		"0",
		"force the dynamic batching code path for debugging purposes",
	},
	{
		"r_glsl_skeletal",
		CVAR_SAVE,
		"r_glsl_skeletal",
		"1",
		"render skeletal models faster using a gpu-skinning technique",
	},
	{ "r_glsl_saturation", CVAR_SAVE, "r_glsl_saturation", "1", "saturation multiplier (only working in glsl!)" },
	{
		"r_glsl_saturation_redcompensate",
		CVAR_SAVE,
		"r_glsl_saturation_redcompensate",
		"0",
		"a 'vampire sight' addition to desaturation effect, does compensation for red color, r_glsl_restart is required",
	},
	{
		"r_glsl_vertextextureblend_usebothalphas",
		CVAR_SAVE,
		"r_glsl_vertextextureblend_usebothalphas",
		"0",
		"use both alpha layers on vertex blended surfaces, each alpha layer sets amount of 'blend leak' on another layer, requires mod_q3shader_force_terrain_alphaflag on.",
	},
	{
		"r_framedatasize",
		CVAR_SAVE,
		"r_framedatasize",
		"0.5",
		"size of renderer data cache used during one frame (for skeletal animation caching, light processing, etc)",
	},
	{ "r_buffermegs[0]", CVAR_SAVE, "r_buffermegs_vertex", "4", "vertex buffer size for one frame" },
	{ "r_buffermegs[1]", CVAR_SAVE, "r_buffermegs_index16", "1", "index buffer size for one frame (16bit indices)" },
	{ "r_buffermegs[2]", CVAR_SAVE, "r_buffermegs_index32", "1", "index buffer size for one frame (32bit indices)" },
	{ "r_buffermegs[3]", CVAR_SAVE, "r_buffermegs_uniform", "0.25", "uniform buffer size for one frame" },
	{
		"r_batch_dynamicbuffer",
		CVAR_SAVE,
		"r_batch_dynamicbuffer",
		"0",
		"use vertex/index buffers for drawing dynamic and copytriangles batches",
	},
} :: { { any } }

local function HOST(): any
	return lazy("host")
end

-- the registration of one cvar_t into host.cv (the C variable name), as engine/cl_main.luau's RegisterCvar
function render.RegisterCvar(def: { any })
	local var, flags, name, dflt, desc = def[1], def[2], def[3], def[4], def[5]
	local hcv = HOST().cv
	local c = hcv[var]
	if not c then
		c = cvar.static(flags, name, dflt, desc)
		hcv[var] = c
	end
	cvar.Cvar_RegisterVariable(c)
end

local function stub(name: string): () -> ()
	return function()
		notPorted("command " .. name)
	end
end

-- port: gl_rmain.c GL_Main_Init L4176-4374 @xonotic-v0.8.6
-- (the cvars and commands; the GLSL commands are the renderer's: stubs; R_RegisterModule's gl_main_newmap is
-- render.gl_main_newmap, reached through render.R_Modules_NewMap)
function render.GL_Main_Init()
	cmd.Cmd_AddCommand(
		"r_glsl_restart",
		stub("r_glsl_restart"),
		"unloads GLSL shaders, they will then be reloaded as needed"
	)
	cmd.Cmd_AddCommand(
		"r_glsl_dumpshader",
		stub("r_glsl_dumpshader"),
		"dumps the engine internal default.glsl shader into glsl/default.glsl"
	)
	-- if (gamemode == GAME_NEHAHRA): not Xonotic
	for _, d in render.GL_MAIN_CVARS do
		render.RegisterCvar(d)
	end
	-- if (gamemode == GAME_NEHAHRA || gamemode == GAME_TENEBRAE): not Xonotic
	-- R_RegisterModule("GL_Main", gl_main_start, gl_main_shutdown, gl_main_newmap, NULL, NULL);
end

-- port: gl_rmain.c Render_Init L4376-4391 @xonotic-v0.8.6
-- (GL_Main_Init is ported; the other init functions are renderer / 2D modules of other files: logged)
function render.Render_Init()
	notPorted("gl_backend_init / R_Textures_Init (Render_Init, render backend)")
	render.GL_Main_Init()
	notPorted("Font_Init / GL_Draw_Init / R_Shadow_Init / R_Sky_Init / GL_Surf_Init / Sbar_Init (Render_Init)")
	lazy("cl_particles").R_Particles_Init()
	lazy("r_explosion").R_Explosion_Init()
	lazy("r_lightning").R_LightningBeams_Init()
	notPorted("Mod_RenderInit (Render_Init)")
end

--[[
===============================================================================

	palette.c: the rgb tables (Palette_Load); the palette_bgra_* texture palettes and the gamma ramp of the
	texture loader are the renderer's (not ported, logged).

===============================================================================
]]

-- unsigned char host_quakepal[768] (palette.c L31-82)
local host_quakepal: { number } = {
	0,
	0,
	0,
	15,
	15,
	15,
	31,
	31,
	31,
	47,
	47,
	47,
	63,
	63,
	63,
	75,
	75,
	75,
	91,
	91,
	91,
	107,
	107,
	107,
	123,
	123,
	123,
	139,
	139,
	139,
	155,
	155,
	155,
	171,
	171,
	171,
	187,
	187,
	187,
	203,
	203,
	203,
	219,
	219,
	219,
	235,
	235,
	235,
	15,
	11,
	7,
	23,
	15,
	11,
	31,
	23,
	11,
	39,
	27,
	15,
	47,
	35,
	19,
	55,
	43,
	23,
	63,
	47,
	23,
	75,
	55,
	27,
	83,
	59,
	27,
	91,
	67,
	31,
	99,
	75,
	31,
	107,
	83,
	31,
	115,
	87,
	31,
	123,
	95,
	35,
	131,
	103,
	35,
	143,
	111,
	35,
	11,
	11,
	15,
	19,
	19,
	27,
	27,
	27,
	39,
	39,
	39,
	51,
	47,
	47,
	63,
	55,
	55,
	75,
	63,
	63,
	87,
	71,
	71,
	103,
	79,
	79,
	115,
	91,
	91,
	127,
	99,
	99,
	139,
	107,
	107,
	151,
	115,
	115,
	163,
	123,
	123,
	175,
	131,
	131,
	187,
	139,
	139,
	203,
	0,
	0,
	0,
	7,
	7,
	0,
	11,
	11,
	0,
	19,
	19,
	0,
	27,
	27,
	0,
	35,
	35,
	0,
	43,
	43,
	7,
	47,
	47,
	7,
	55,
	55,
	7,
	63,
	63,
	7,
	71,
	71,
	7,
	75,
	75,
	11,
	83,
	83,
	11,
	91,
	91,
	11,
	99,
	99,
	11,
	107,
	107,
	15,
	7,
	0,
	0,
	15,
	0,
	0,
	23,
	0,
	0,
	31,
	0,
	0,
	39,
	0,
	0,
	47,
	0,
	0,
	55,
	0,
	0,
	63,
	0,
	0,
	71,
	0,
	0,
	79,
	0,
	0,
	87,
	0,
	0,
	95,
	0,
	0,
	103,
	0,
	0,
	111,
	0,
	0,
	119,
	0,
	0,
	127,
	0,
	0,
	19,
	19,
	0,
	27,
	27,
	0,
	35,
	35,
	0,
	47,
	43,
	0,
	55,
	47,
	0,
	67,
	55,
	0,
	75,
	59,
	7,
	87,
	67,
	7,
	95,
	71,
	7,
	107,
	75,
	11,
	119,
	83,
	15,
	131,
	87,
	19,
	139,
	91,
	19,
	151,
	95,
	27,
	163,
	99,
	31,
	175,
	103,
	35,
	35,
	19,
	7,
	47,
	23,
	11,
	59,
	31,
	15,
	75,
	35,
	19,
	87,
	43,
	23,
	99,
	47,
	31,
	115,
	55,
	35,
	127,
	59,
	43,
	143,
	67,
	51,
	159,
	79,
	51,
	175,
	99,
	47,
	191,
	119,
	47,
	207,
	143,
	43,
	223,
	171,
	39,
	239,
	203,
	31,
	255,
	243,
	27,
	11,
	7,
	0,
	27,
	19,
	0,
	43,
	35,
	15,
	55,
	43,
	19,
	71,
	51,
	27,
	83,
	55,
	35,
	99,
	63,
	43,
	111,
	71,
	51,
	127,
	83,
	63,
	139,
	95,
	71,
	155,
	107,
	83,
	167,
	123,
	95,
	183,
	135,
	107,
	195,
	147,
	123,
	211,
	163,
	139,
	227,
	179,
	151,
	171,
	139,
	163,
	159,
	127,
	151,
	147,
	115,
	135,
	139,
	103,
	123,
	127,
	91,
	111,
	119,
	83,
	99,
	107,
	75,
	87,
	95,
	63,
	75,
	87,
	55,
	67,
	75,
	47,
	55,
	67,
	39,
	47,
	55,
	31,
	35,
	43,
	23,
	27,
	35,
	19,
	19,
	23,
	11,
	11,
	15,
	7,
	7,
	187,
	115,
	159,
	175,
	107,
	143,
	163,
	95,
	131,
	151,
	87,
	119,
	139,
	79,
	107,
	127,
	75,
	95,
	115,
	67,
	83,
	107,
	59,
	75,
	95,
	51,
	63,
	83,
	43,
	55,
	71,
	35,
	43,
	59,
	31,
	35,
	47,
	23,
	27,
	35,
	19,
	19,
	23,
	11,
	11,
	15,
	7,
	7,
	219,
	195,
	187,
	203,
	179,
	167,
	191,
	163,
	155,
	175,
	151,
	139,
	163,
	135,
	123,
	151,
	123,
	111,
	135,
	111,
	95,
	123,
	99,
	83,
	107,
	87,
	71,
	95,
	75,
	59,
	83,
	63,
	51,
	67,
	51,
	39,
	55,
	43,
	31,
	39,
	31,
	23,
	27,
	19,
	15,
	15,
	11,
	7,
	111,
	131,
	123,
	103,
	123,
	111,
	95,
	115,
	103,
	87,
	107,
	95,
	79,
	99,
	87,
	71,
	91,
	79,
	63,
	83,
	71,
	55,
	75,
	63,
	47,
	67,
	55,
	43,
	59,
	47,
	35,
	51,
	39,
	31,
	43,
	31,
	23,
	35,
	23,
	15,
	27,
	19,
	11,
	19,
	11,
	7,
	11,
	7,
	255,
	243,
	27,
	239,
	223,
	23,
	219,
	203,
	19,
	203,
	183,
	15,
	187,
	167,
	15,
	171,
	151,
	11,
	155,
	131,
	7,
	139,
	115,
	7,
	123,
	99,
	7,
	107,
	83,
	0,
	91,
	71,
	0,
	75,
	55,
	0,
	59,
	43,
	0,
	43,
	31,
	0,
	27,
	15,
	0,
	11,
	7,
	0,
	0,
	0,
	255,
	11,
	11,
	239,
	19,
	19,
	223,
	27,
	27,
	207,
	35,
	35,
	191,
	43,
	43,
	175,
	47,
	47,
	159,
	47,
	47,
	143,
	47,
	47,
	127,
	47,
	47,
	111,
	47,
	47,
	95,
	43,
	43,
	79,
	35,
	35,
	63,
	27,
	27,
	47,
	19,
	19,
	31,
	11,
	11,
	15,
	43,
	0,
	0,
	59,
	0,
	0,
	75,
	7,
	0,
	95,
	7,
	0,
	111,
	15,
	0,
	127,
	23,
	7,
	147,
	31,
	7,
	163,
	39,
	11,
	183,
	51,
	15,
	195,
	75,
	27,
	207,
	99,
	43,
	219,
	127,
	59,
	227,
	151,
	79,
	231,
	171,
	95,
	239,
	191,
	119,
	247,
	211,
	139,
	167,
	123,
	59,
	183,
	155,
	55,
	199,
	195,
	55,
	231,
	227,
	87,
	127,
	191,
	255,
	171,
	231,
	255,
	215,
	255,
	255,
	103,
	0,
	0,
	139,
	0,
	0,
	179,
	0,
	0,
	215,
	0,
	0,
	255,
	0,
	0,
	255,
	243,
	147,
	255,
	247,
	199,
	255,
	255,
	255,
	159,
	91,
	83,
}

local function rgbtable(n: number): { [number]: { number } }
	local t = {}
	for i = 0, n - 1 do
		t[i] = { 0, 0, 0 }
	end
	return t
end
-- unsigned char palette_rgb[256][3] and the colormap tables (palette.c L7-11): 0-based rows of { r, g, b }
render.palette_rgb = rgbtable(256)
render.palette_rgb_pantscolormap = rgbtable(16)
render.palette_rgb_shirtcolormap = rgbtable(16)
render.palette_rgb_pantsscoreboard = rgbtable(16)
render.palette_rgb_shirtscoreboard = rgbtable(16)

local PALETTE_CVAR = {
	"r_colormap_palette",
	0,
	"r_colormap_palette",
	"gfx/colormap_palette.lmp",
	"name of a palette lmp file to override the shirt/pants colors of player models. It consists of 16 shirt colors, 16 scoreboard shirt colors, 16 pants colors and 16 scoreboard pants colors",
}

local function copyrow(d: { number }, s: { number })
	d[1], d[2], d[3] = s[1], s[2], s[3]
end

-- port: palette.c Palette_Load L265-364 @xonotic-v0.8.6
-- (the rgb tables; texturegammaramp / palette_bgra_* / Palette_SetupSpecialPalettes / Palette_LoadQ2Colormap
-- build texture palettes for the renderer: NOT YET PORTED, logged)
function render.Palette_Load()
	local i
	local palfile: string?

	notPorted("palette.c BuildGammaTable8 / palette_bgra_* / Palette_SetupSpecialPalettes (texture palettes)")

	palfile = fs.FS_LoadFile("gfx/palette.lmp", false)
	local pal = render.palette_rgb
	if palfile and #palfile >= 768 then
		for k = 0, 255 do
			pal[k][1], pal[k][2], pal[k][3] =
				string.byte(palfile, k * 3 + 1), string.byte(palfile, k * 3 + 2), string.byte(palfile, k * 3 + 3)
		end
	else
		console.Con_DPrint("Couldn't load gfx/palette.lmp, falling back on internal palette\n")
		for k = 0, 255 do
			pal[k][1], pal[k][2], pal[k][3] =
				host_quakepal[k * 3 + 1], host_quakepal[k * 3 + 2], host_quakepal[k * 3 + 3]
		end
	end

	local rcp = cvar.Cvar_FindVar("r_colormap_palette")
	local rcpname = if rcp then rcp.string.str else ""
	if rcpname ~= "" then
		palfile = fs.FS_LoadFile(rcpname, false)
	else
		palfile = nil
	end

	local function lmprow(base: number, d: { number })
		local s = palfile :: string
		d[1], d[2], d[3] = string.byte(s, base + 1), string.byte(s, base + 2), string.byte(s, base + 3)
	end
	if palfile and #palfile >= 48 * 2 then
		for k = 0, 15 do
			lmprow(k * 3, render.palette_rgb_shirtcolormap[k])
			lmprow(48 + k * 3, render.palette_rgb_shirtscoreboard[k])
		end
	else
		i = 0
		while i < 16 do
			copyrow(
				render.palette_rgb_shirtcolormap[i],
				pal[bor(bit32.lshift(i, 4), if i >= 8 and i <= 13 then 0x04 else 0x0C)]
			)
			copyrow(render.palette_rgb_shirtscoreboard[i], pal[bor(bit32.lshift(i, 4), 0x08)])
			i += 1
		end
	end

	if palfile and #palfile >= 48 * 4 then
		for k = 0, 15 do
			lmprow(48 * 2 + k * 3, render.palette_rgb_pantscolormap[k])
			lmprow(48 * 3 + k * 3, render.palette_rgb_pantsscoreboard[k])
		end
	else
		for k = 0, 15 do
			copyrow(render.palette_rgb_pantscolormap[k], render.palette_rgb_shirtcolormap[k])
			copyrow(render.palette_rgb_pantsscoreboard[k], render.palette_rgb_shirtscoreboard[k])
		end
	end
end

-- port: palette.c Palette_Init L366-371 @xonotic-v0.8.6
function render.Palette_Init()
	-- R_RegisterModule("Palette", Palette_Load, Palette_Shutdown, Palette_NewMap, NULL, NULL);
	render.RegisterCvar(PALETTE_CVAR)
	render.Palette_Load()
end

--[[
===============================================================================

	gl_rmain.c scene logic

===============================================================================
]]

-- port: gl_rmain.c gl_main_newmap L4150-4174 @xonotic-v0.8.6
-- (CL_ParseEntityLump is cl_parse.c's fog / sky part, not ported: logged; the view cache / frame data are the
-- backend's: render.backend.R_NewMap(worldmodel))
function render.gl_main_newmap()
	local cl = client.cl
	-- r_qwskincache (QuakeWorld skins: not ported)
	if cl.worldmodel then
		local entities = fs.FS_LoadFile(cl.worldnamenoextension .. ".ent", true)
		if entities then
			notPorted("CL_ParseEntityLump (cl_parse.c: fog / sky of the entity lump) in gl_main_newmap")
			backend("R_NewMap", cl.worldmodel)
			return
		end
		if cl.worldmodel.brush and cl.worldmodel.brush.entities then
			notPorted("CL_ParseEntityLump (cl_parse.c: fog / sky of the entity lump) in gl_main_newmap")
		end
	end
	-- R_Main_FreeViewCache(); R_FrameData_Reset(); R_BufferData_Reset();
	backend("R_NewMap", cl.worldmodel)
end

-- r_modules.c R_Modules_NewMap: the newmap functions of the ported modules in R_RegisterModule order (gl_main_newmap,
-- Palette_NewMap is empty, r_part_newmap, r_explosion_newmap; r_lightningbeams_newmap only marks skin frames);
-- engine/cl_parse.luau reaches it through cl_parse.hooks.R_Modules_NewMap
function render.R_Modules_NewMap()
	render.gl_main_newmap()
	lazy("cl_particles").r_part_newmap()
	lazy("r_explosion").r_explosion_newmap()
end

-- port: gl_rmain.c R_RenderView_UpdateViewVectors L5696-5705 @xonotic-v0.8.6
function render.R_RenderView_UpdateViewVectors()
	local view = render.r_refdef.view
	-- break apart the view matrix into vectors for various purposes
	-- it is important that this occurs outside the RenderScene function because that can be called from reflection renders, where the vectors come out wrong
	-- however the r_refdef.view.origin IS updated in RenderScene intentionally - otherwise the sky renders at the wrong origin, etc
	matrixlib.Matrix4x4_ToVectors(view.matrix, view.forward, view.left, view.up, view.origin)
	view.right[1], view.right[2], view.right[3] = -view.left[1], -view.left[2], -view.left[3]
	-- make an inverted copy of the view matrix for tracking sprites
	lazy("prvm_cmds").Matrix4x4_Invert_Full(view.inverse_matrix, view.matrix)
end

-- port: gl_rmain.c R_UpdateVariables L6909-6999 @xonotic-v0.8.6
-- (R_Textures_Frame and the GLSL gamma ramp texture / r_gpuskeletal of vid.renderpath are the backend's;
-- r_ambient is gl_rsurf.c's, the r_shadow_* cvars r_shadow.c's, gl_flashblend r_shadow.c's: their C defaults
-- while those files are not ported)
function render.R_UpdateVariables()
	local r_refdef = render.r_refdef
	local scene = r_refdef.scene
	backend("R_Textures_Frame")

	scene.ambientintensity = R(cvval("r_ambient", 0) * R(1.0 / 64.0))

	r_refdef.farclip = cvval("r_farclip_base", 65536)
	if scene.worldmodel then
		r_refdef.farclip += R(R(scene.worldmodel.radius * cvval("r_farclip_world", 2)) * 2)
	end
	do
		local mn, num, mx = 0.001, cvval("r_nearclip", 1), r_refdef.farclip - 1.0
		r_refdef.nearclip = if num >= mn then (if num < mx then num else mx) else mn
	end

	local fsc = cvint("r_shadow_frontsidecasting", 1)
	if fsc < 0 or fsc > 1 then
		cvar.Cvar_SetValueQuick(cvar.Cvar_FindVar("r_shadow_frontsidecasting"), 1)
		fsc = 1
	end
	r_refdef.polygonfactor = 0
	r_refdef.polygonoffset = 0
	r_refdef.shadowpolygonfactor =
		R(r_refdef.polygonfactor + R(cvval("r_shadow_polygonfactor", 0) * (if fsc ~= 0 then 1 else -1)))
	r_refdef.shadowpolygonoffset =
		R(r_refdef.polygonoffset + R(cvval("r_shadow_polygonoffset", 1) * (if fsc ~= 0 then 1 else -1)))

	scene.rtworld = cvint("r_shadow_realtime_world", 0) ~= 0
	scene.rtworldshadows = cvint("r_shadow_realtime_world_shadows", 1) ~= 0 and render.vid.stencil
	scene.rtdlight = cvint("r_shadow_realtime_dlight", 1) ~= 0
		and cvint("gl_flashblend", 0) == 0
		and cvint("r_dynamic", 1) ~= 0
	scene.rtdlightshadows = scene.rtdlight and cvint("r_shadow_realtime_dlight_shadows", 1) ~= 0 and render.vid.stencil
	scene.lightmapintensity = if scene.rtworld then cvval("r_shadow_realtime_world_lightmaps", 0) else 1
	local fakelight = cvint("r_fakelight", 0)
	if fakelight >= 2 or (fakelight ~= 0 and scene.worldmodel and not scene.worldmodel.lit) then -- FAKELIGHT_ENABLED
		scene.lightmapintensity = R(scene.lightmapintensity * cvval("r_fakelight_intensity", 0.75))
	elseif scene.worldmodel then
		scene.lightmapintensity = R(scene.lightmapintensity * (scene.worldmodel.lightmapscale or 1))
	end
	if cvint("r_showsurfaces", 0) ~= 0 then
		scene.rtworld = false
		scene.rtworldshadows = false
		scene.rtdlight = false
		scene.rtdlightshadows = false
		scene.lightmapintensity = 0
	end

	-- r_gpuskeletal / the GLSL gamma ramp texture (switch on vid.renderpath): the backend's
	notPorted("R_UpdateVariables r_gpuskeletal / gamma ramp texture (vid.renderpath, render backend)")
end

-- port: gl_rmain.c R_SortEntities L7055-7062 @xonotic-v0.8.6
-- (R_SortEntities_Compare orders by the model's address, which has no Luau equivalent: logged, not sorted)
local function R_SortEntities()
	-- below or equal 2 ents, sorting never gains anything
	if render.r_refdef.scene.numentities <= 2 then
		return
	end
	notPorted("R_SortEntities (qsort by model address; r_sortentities 1)")
end

-- port: gl_rmain.c R_RenderView L7071-7197 @xonotic-v0.8.6
-- (the scene decisions; the GL work after R_RenderView_UpdateViewVectors is render.backend.R_RenderView(r_refdef),
-- an overlay view is render.backend.R_RenderScene(r_refdef); dpsoftrast_test, r_textureframe, rsurface,
-- R_CompileShader_CheckStaticParms are the renderer's; cl_videoplaying is false: cl_video.c plays no video here)
function render.R_RenderView()
	local r_refdef = render.r_refdef
	local cl_screen = lazy("cl_screen")
	local originalmatrix = matrixlib.new()
	local offsetmatrix = matrixlib.new()
	matrixlib.Matrix4x4_Copy(originalmatrix, r_refdef.view.matrix)

	if cl_screen.r_timereport_active then
		cl_screen.R_TimeReport("start")
	end

	if cvint("r_drawentities", 1) == 0 then
		r_refdef.scene.numentities = 0
	elseif cvint("r_sortentities", 0) ~= 0 then
		R_SortEntities()
	end

	backend("R_AnimCache_ClearCache")

	-- adjust for stereo display
	if cl_screen.R_Stereo_Active() then
		local side = cl_screen.r_stereo_side
		matrixlib.Matrix4x4_CreateFromQuakeEntity(
			offsetmatrix,
			0,
			R(cvval("r_stereo_separation", 4) * R(0.5 - side)),
			0,
			0,
			R(cvval("r_stereo_angle", 0) * R(0.5 - side)),
			0,
			1
		)
		matrixlib.Matrix4x4_Concat(r_refdef.view.matrix, originalmatrix, offsetmatrix)
	end

	if r_refdef.view.isoverlay then
		-- R_Mesh_SetRenderTargets / GL_Clear(GL_DEPTH_BUFFER_BIT) / R_TimeReport("depthclear"): the backend
		r_refdef.view.showdebug = false
		-- r_fb.water.enabled = false; r_fb.water.numwaterplanes = 0; (backend)
		backend("R_RenderScene", r_refdef)
		matrixlib.Matrix4x4_Copy(r_refdef.view.matrix, originalmatrix)
		return
	end

	if
		not r_refdef.scene.entities
		or r_refdef.view.width * r_refdef.view.height == 0
		or cvint("r_renderview", 1) == 0
	then
		matrixlib.Matrix4x4_Copy(r_refdef.view.matrix, originalmatrix)
		return
	end

	r_refdef.view.colorscale = R(cvval("r_hdr_scenebrightness", 1) * cvval("r_hdr_irisadaptation_value", 1))

	if cvint("vid_sRGB", 0) ~= 0 and cvint("vid_sRGB_fallback", 0) ~= 0 and not render.vid.sRGB3D then
		-- in sRGB fallback, behave similar to true sRGB: convert this value from linear to sRGB
		notPorted("Image_sRGBFloatFromLinearFloat (image.c) in R_RenderView")
	end

	render.R_RenderView_UpdateViewVectors()

	-- R_Shadow_UpdateWorldLightSelection .. R_ClearScreen (when view.clear / fog / fbo) .. R_View_Update ..
	-- R_RenderScene .. R_BlendView: the backend draws the view
	backend("R_RenderView", r_refdef)
	-- gl_rmain.c R_RenderScene L7364-7386 / L7421-7426 after R_DrawModels: decals, particles, explosions and their
	-- transparent mesh queue (engine/cl_particles.luau; its backend draws them)
	lazy("cl_particles").R_RenderScene_Transparent()
	r_refdef.view.clear = true
	r_refdef.view.showdebug = true

	matrixlib.Matrix4x4_Copy(r_refdef.view.matrix, originalmatrix)
end

-- R_DecalSystem_Reset (gl_rmain.c): the decal data is the renderer's
function render.R_DecalSystem_Reset(decalsystem: any)
	backend("R_DecalSystem_Reset", decalsystem)
end

-- R_RTLight_Update (r_shadow.c): the light record { matrix, color, style, cubemapname, shadow, corona,
-- coronasizescale, ambientscale, diffusescale, specularscale, flags } is filled here (as engine/clvm_cmds.luau
-- does) and handed to the backend, which adds the renderer's members
function render.R_RTLight_Update(
	rtlight: any,
	isstatic: boolean,
	matrix: any,
	color: { number },
	style: number,
	cubemapname: string?,
	shadow: boolean,
	corona: number,
	coronasizescale: number,
	ambientscale: number,
	diffusescale: number,
	specularscale: number,
	flags: number
)
	local m = matrixlib.new()
	matrixlib.Matrix4x4_Copy(m, matrix)
	rtlight.matrix = m
	rtlight.color = { color[1], color[2], color[3] }
	rtlight.style = style
	rtlight.cubemapname = cubemapname
	rtlight.shadow = shadow
	rtlight.corona = corona
	rtlight.coronasizescale = coronasizescale
	rtlight.ambientscale = ambientscale
	rtlight.diffusescale = diffusescale
	rtlight.specularscale = specularscale
	rtlight.flags = flags
	rtlight.isstatic = isstatic
	backend(
		"R_RTLight_Update",
		rtlight,
		isstatic,
		m,
		color,
		style,
		cubemapname,
		shadow,
		corona,
		coronasizescale,
		ambientscale,
		diffusescale,
		specularscale,
		flags
	)
end

-- R_CompleteLightPoint (r_shadow.c): light sampling (the world's light grid / lightmaps and the rtlights);
-- model_brush.luau has no LightPoint (brush.LightPoint is nil), so it is the backend's; without one the colors
-- are zero
function render.R_CompleteLightPoint(
	p: { number },
	flags: number,
	lightmapintensity: number,
	ambientintensity: number
): ({ number }, { number }, { number })
	local ok, a, d, n = backend("R_CompleteLightPoint", p, flags, lightmapintensity, ambientintensity)
	if ok and a then
		return a, d, n
	end
	return { 0, 0, 0 }, { 0, 0, 0 }, { 0, 0, 0 }
end

-- the hooks of other modules this one answers (their C names), set where nothing else did (cl_main.CL_Init
-- calls it: the client modules are all loaded then)
function render.InstallHooks()
	local cl_parse = lazy("cl_parse")
	if cl_parse.hooks then
		if cl_parse.hooks.R_Modules_NewMap == nil then
			cl_parse.hooks.R_Modules_NewMap = render.R_Modules_NewMap
		end
		if cl_parse.hooks.palette_rgb == nil then
			-- palette_rgb[index] (unsigned char[3])
			cl_parse.hooks.palette_rgb = function(index: number): { number }
				local row = render.palette_rgb[libc.toint(index) % 256]
				return { row[1], row[2], row[3] }
			end
		end
	end
	-- engine/clvm_cmds.luau's hooks of renderer functions (VM_CL_R_RenderScene, getlight, adddynamiclight)
	local okc, clvm_cmds = pcall(lazy, "clvm_cmds")
	if okc and clvm_cmds and clvm_cmds.hooks then
		local h = clvm_cmds.hooks
		if h.R_RenderView == nil then
			h.R_RenderView = render.R_RenderView
		end
		if h.R_CompleteLightPoint == nil then
			h.R_CompleteLightPoint = render.R_CompleteLightPoint
		end
		if h.R_RTLight_Update == nil then
			-- (clvm_cmds.luau fills the record itself; the backend adds the renderer's members)
			h.R_RTLight_Update = function(rtlight: any, ...: any)
				backend("R_RTLight_Update", rtlight, ...)
			end
		end
	end
end

return render
