// Reference vectors for the client movement prediction of engine/cl_input.luau (cl_input.c L865-1721:
// CL_ClientMovement_Unstick / UpdateStatus / Move / Physics_Swim / Physics_CPM_PM_Aircontrol / AdjustAirAccelQW /
// PM_Accelerate / PM_AirAccelerate / Physics_Walk / PlayerMove / PlayerMove_Frame / Replay): the release's
// cl_input.c, cl_collision.c, collision.c, polygon.c, bih.c, mathlib.c and matrixlib.c compiled unchanged
// (clmove_vectors.sh). This file is compiled twice:
//   -DCLM_PART_INPUT  cl_input.c, plus wrappers that make its static CL_ClientMovement_* functions callable
//   (none)            the driver: model_brush.c is included (its static Mod_Q3BSP_Trace* functions are the world
//                     model's function pointers), a synthetic Q3BSP world of brushes (floor, walls, stairs, two
//                     slopes, a low ceiling, a ledge, a pillar, a player clip brush and water / slime / lava
//                     pools) with its collision BIH, one network player, and the client state.
// The traces are the real ones: CL_TraceBox / CL_TraceLine / CL_TracePoint of cl_collision.c against cl.worldmodel
// and the network player (World_EntitiesInBox is a stub returning 0: there are no CSQC entities).
// Output (floats as bit patterns, doubles as 64-bit patterns):
//   CVAR name value / TEX / B, P, BR (the brushes, as trace_vectors.c prints them) / MODEL nbrushes bihnodes
//   CLBOX standmins standmaxs crouchmins crouchmaxs / NP origin (the network player) / MVN the movevars names
//   MV moveflags protocol(0 DP7, 1 QW) values...       the movevars of the following cases
//   S origin velocity mins maxs onground crouched watertype waterlevel waterjumptime   (sets the state)
//   C op viewangles forwardmove sidemove upmove frametime jump canjump crouch          (runs op on the state)
//     op: 0 CL_ClientMovement_PlayerMove_Frame, 1 CL_ClientMovement_PlayerMove, 2 CL_ClientMovement_UpdateStatus,
//         3 CL_ClientMovement_Unstick
//   R origin velocity mins maxs onground crouched watertype waterlevel waterjumptime canjump frametime rv
//   RP / Q / RR  CL_ClientMovement_Replay: the client globals, the movecmd queue, the results
// Names here start with clm_ / CLM_.

#if defined(CLM_PART_INPUT)
#include "cl_input.c"
qboolean clm_Unstick(cl_clientmovement_state_t *s) { return CL_ClientMovement_Unstick(s); }
void clm_UpdateStatus(cl_clientmovement_state_t *s) { CL_ClientMovement_UpdateStatus(s); }
void clm_PlayerMove(cl_clientmovement_state_t *s) { CL_ClientMovement_PlayerMove(s); }

#else
#include "model_brush.c"
#include "collision.h"
#include <stdint.h>

qboolean clm_Unstick(cl_clientmovement_state_t *s);
void clm_UpdateStatus(cl_clientmovement_state_t *s);
void clm_PlayerMove(cl_clientmovement_state_t *s);
extern cvar_t cl_movement, cl_movement_replay, cl_movement_minping, cl_movement_track_canjump; // cl_input.c
extern cvar_t collision_impactnudge, collision_extendmovelength, collision_triangle_axialsides; // collision.c

// ---- what the linked code needs from the rest of the engine
dp_model_t *loadmodel; // model_shared.c
cvar_t developer_extra = {0, "developer_extra", "0", "prints additional debugging messages"}; // host.c
cvar_t sv_debugmove = {CVAR_NOTIFY, "sv_debugmove", "0", "disables collision detection optimizations for debugging purposes"}; // sv_main.c
gamemode_t gamemode; // common.c
prvm_prog_t prvm_prog_list[PRVM_PROG_MAX]; // prvm_edict.c (CLVM_prog: zeroed, no CSQC entities)
client_static_t cls; // cl_main.c
client_state_t cl; // cl_main.c
void Con_Print(const char *txt) { (void)txt; }
void Con_Printf(const char *fmt, ...) { (void)fmt; }
void Con_DPrint(const char *msg) { (void)msg; }
void Con_DPrintf(const char *fmt, ...) { (void)fmt; }
int World_EntitiesInBox(world_t *world, const vec3_t mins, const vec3_t maxs, int maxlist, struct prvm_edict_s **list) // world.c: cl.world has nothing linked
{
	(void)world; (void)mins; (void)maxs; (void)maxlist; (void)list;
	return 0;
}
void *_Mem_Alloc(mempool_t *pool, void *data, size_t size, size_t alignment, const char *filename, int fileline)
{
	(void)pool; (void)alignment; (void)filename; (void)fileline;
	if (data)
		return realloc(data, size + 64);
	return calloc(1, size + 64);
}
void _Mem_Free(void *data, const char *filename, int fileline)
{
	(void)filename; (void)fileline;
	free(data);
}

// ---- helpers
static uint32_t clm_seed;
static uint32_t clm_rnd(void)
{
	clm_seed = clm_seed * 1664525u + 1013904223u;
	return clm_seed >> 8;
}
static float clm_frand(float lo, float hi) // 24 bits of the range: values with full mantissas
{
	return lo + (hi - lo) * ((float)(int)(clm_rnd() % 16777216) / 16777216.0f);
}
static int clm_chance(int percent)
{
	return (int)(clm_rnd() % 100) < percent;
}
static uint32_t clm_bits(float f)
{
	uint32_t u;
	memcpy(&u, &f, 4);
	return u;
}
static unsigned long long clm_dbits(double d)
{
	unsigned long long u;
	memcpy(&u, &d, 8);
	return u;
}
static void clm_pf(float f)
{
	printf("\t%08x", clm_bits(f));
}
static void clm_pv(const float *v)
{
	clm_pf(v[0]);
	clm_pf(v[1]);
	clm_pf(v[2]);
}
#define CLM_SETCV(v, x) do { (v).value = (float)(x); (v).integer = (int)(v).value; printf("CVAR\t%s\t%.9g\n", (v).name, (double)(v).value); } while (0)

// ---- the world: textures (solid, water, slime, lava, player clip) and brushes
#define CLM_NTEX 5
static texture_t clm_tex[CLM_NTEX];
static void clm_maketextures(void)
{
	static const int sc[CLM_NTEX] = {SUPERCONTENTS_SOLID, SUPERCONTENTS_WATER, SUPERCONTENTS_SLIME, SUPERCONTENTS_LAVA, 0x100};
	int i;
	for (i = 0; i < CLM_NTEX; i++)
	{
		clm_tex[i].supercontents = sc[i];
		printf("TEX\t%d\t%d\t%d\t%d\t%d\n", i, sc[i], 0, 0, 0);
	}
}
typedef struct clm_box_s
{
	float mins[3], maxs[3];
	int tex;
	float extra[4]; // an extra plane (normal, dist) when extra[0..2] is not zero (normalized here)
}
clm_box_t;
static const clm_box_t clm_boxes[] =
{
	// main floor
	{{-1024, -1024, -64}, {1024, 1024, 0}, 0, {0, 0, 0, 0}},
	// the pools: floor, walls, the wall under the main floor's east edge
	{{1024, -1024, -320}, {1536, 1024, -256}, 0, {0, 0, 0, 0}},
	{{1536, -1088, -320}, {1600, 1088, 64}, 0, {0, 0, 0, 0}},
	{{1024, 1024, -320}, {1536, 1088, 64}, 0, {0, 0, 0, 0}},
	{{1024, -1088, -320}, {1536, -1024, 64}, 0, {0, 0, 0, 0}},
	{{960, -1024, -320}, {1024, 1024, -64}, 0, {0, 0, 0, 0}},
	// water, slime, lava (surface at -16, the rim at 0)
	{{1024, -1024, -256}, {1536, -200, -16}, 1, {0, 0, 0, 0}},
	{{1024, -200, -256}, {1536, 300, -16}, 2, {0, 0, 0, 0}},
	{{1024, 300, -256}, {1536, 1024, -16}, 3, {0, 0, 0, 0}},
	// outer walls
	{{-1088, -1088, 0}, {-1024, 1088, 256}, 0, {0, 0, 0, 0}},
	{{-1024, 1024, 0}, {1024, 1088, 256}, 0, {0, 0, 0, 0}},
	{{-1024, -1088, 0}, {1024, -1024, 256}, 0, {0, 0, 0, 0}},
	// a block with a 45 degree wall
	{{-700, 500, 0}, {-500, 700, 200}, 0, {1, 1, 0, 0}},
	// a low ceiling (crouch under it), an overhang
	{{-600, -200, 60}, {-400, 200, 96}, 0, {0, 0, 0, 0}},
	{{-900, -300, 140}, {-700, -100, 160}, 0, {0, 0, 0, 0}},
	// stairs up along +x (one step of 20, above the Quake stepheight 18)
	{{100, -900, 0}, {420, -500, 16}, 0, {0, 0, 0, 0}},
	{{132, -900, 0}, {420, -500, 32}, 0, {0, 0, 0, 0}},
	{{164, -900, 0}, {420, -500, 48}, 0, {0, 0, 0, 0}},
	{{196, -900, 0}, {420, -500, 68}, 0, {0, 0, 0, 0}},
	{{228, -900, 0}, {420, -500, 84}, 0, {0, 0, 0, 0}},
	{{260, -900, 0}, {420, -500, 100}, 0, {0, 0, 0, 0}},
	// a gentle slope (z = 0.4 x, normal z 0.93) and a steep one (z = 1.5 x, normal z 0.55)
	{{0, -300, -64}, {400, 0, 200}, 0, {-0.4f, 0, 1, 0}},
	{{0, 100, -64}, {150, 400, 225}, 0, {-1.5f, 0, 1, 0}},
	// a player clip brush, a pillar, a ledge
	{{-300, 300, 0}, {-200, 400, 120}, 4, {0, 0, 0, 0}},
	{{-200, -500, 0}, {-136, -436, 256}, 0, {0, 0, 0, 0}},
	{{-900, 600, 0}, {-700, 900, 64}, 0, {0, 0, 0, 0}},
};
#define CLM_NB ((int)(sizeof(clm_boxes) / sizeof(clm_boxes[0])))
static q3mbrush_t clm_brush[CLM_NB];
static void clm_setplane(colplanef_t *p, float nx, float ny, float nz, float dist, int tex)
{
	p->normal[0] = nx;
	p->normal[1] = ny;
	p->normal[2] = nz;
	p->dist = dist;
	p->texture = clm_tex + tex;
	p->q3surfaceflags = 0;
}
static void clm_makebrushes(void)
{
	colplanef_t planes[8];
	int i, j, n;
	for (i = 0; i < CLM_NB; i++)
	{
		const clm_box_t *b = clm_boxes + i;
		// the six axial planes in the order q3map2 writes them (+x -x +y -y +z -z)
		clm_setplane(planes + 0, 1, 0, 0, b->maxs[0], b->tex);
		clm_setplane(planes + 1, -1, 0, 0, -b->mins[0], b->tex);
		clm_setplane(planes + 2, 0, 1, 0, b->maxs[1], b->tex);
		clm_setplane(planes + 3, 0, -1, 0, -b->mins[1], b->tex);
		clm_setplane(planes + 4, 0, 0, 1, b->maxs[2], b->tex);
		clm_setplane(planes + 5, 0, 0, -1, -b->mins[2], b->tex);
		n = 6;
		if (b->extra[0] || b->extra[1] || b->extra[2])
		{
			float nrm[3], len, c[3];
			len = (float)sqrt(b->extra[0] * b->extra[0] + b->extra[1] * b->extra[1] + b->extra[2] * b->extra[2]);
			nrm[0] = b->extra[0] / len;
			nrm[1] = b->extra[1] / len;
			nrm[2] = b->extra[2] / len;
			// through the box center for the 45 degree wall, through the origin for the slopes
			if (b->extra[2] == 0)
			{
				c[0] = (b->mins[0] + b->maxs[0]) * 0.5f;
				c[1] = (b->mins[1] + b->maxs[1]) * 0.5f;
				c[2] = 0;
			}
			else
				VectorClear(c);
			clm_setplane(planes + n, nrm[0], nrm[1], nrm[2], nrm[0] * c[0] + nrm[1] * c[1] + nrm[2] * c[2], b->tex);
			n++;
		}
		clm_brush[i].texture = clm_tex + b->tex;
		clm_brush[i].colbrushf = Collision_NewBrushFromPlanes(NULL, n, planes, clm_tex[b->tex].supercontents, 0, clm_tex + b->tex, 1);
		printf("B\t%d\t%d\t%d\t%d\n", i, n, b->tex, 1);
		for (j = 0; j < n; j++)
		{
			printf("P");
			clm_pv(planes[j].normal);
			clm_pf(planes[j].dist);
			printf("\t%d\n", b->tex);
		}
		printf("BR\t%d\n", clm_brush[i].colbrushf != NULL);
	}
}
static dp_model_t clm_model;
static mleaf_t clm_leaf; // the whole world is one leaf (the BSP tree is not used: mod_collision_bih 1)
static int clm_leafbrushes[64];
static void clm_makemodel(void)
{
	int i;
	dp_model_t *w = &clm_model;
	memset(w, 0, sizeof(*w));
	memset(&clm_leaf, 0, sizeof(clm_leaf));
	for (i = 0; i < CLM_NB; i++)
		clm_leafbrushes[i] = i;
	clm_leaf.numleafbrushes = CLM_NB;
	clm_leaf.firstleafbrush = clm_leafbrushes;
	clm_leaf.clusterindex = -1;
	w->data_textures = clm_tex;
	w->brush.data_brushes = clm_brush;
	w->brush.data_nodes = (mnode_t *)&clm_leaf;
	w->brush.data_leafs = &clm_leaf;
	// the function pointers Mod_Q3BSP_Load sets
	w->TraceBox = Mod_Q3BSP_TraceBox;
	w->TraceBrush = Mod_Q3BSP_TraceBrush;
	w->TraceLine = Mod_Q3BSP_TraceLine;
	w->TracePoint = Mod_Q3BSP_TracePoint;
	w->PointSuperContents = Mod_Q3BSP_PointSuperContents;
	w->TraceLineAgainstSurfaces = Mod_CollisionBIH_TraceLine;
	w->brush.submodel = 0;
	w->firstmodelbrush = 0;
	w->nummodelbrushes = CLM_NB;
	w->firstmodelsurface = 0;
	w->nummodelsurfaces = 0;
	loadmodel = w;
	Mod_MakeCollisionBIH(w, false, &w->collision_bih);
	printf("MODEL\t%d\t%d\n", CLM_NB, w->collision_bih.numnodes);
}

// ---- the client: player boxes, one network player (entity 2), the local player (entity 1)
static entity_t clm_ents[3];
static unsigned char clm_active[3];
static scoreboard_t clm_scores[2];
static const float clm_np[3] = {-300, -300, 24};
static void clm_setupclient(void)
{
	memset(&cl, 0, sizeof(cl));
	memset(&cls, 0, sizeof(cls));
	gamemode = GAME_XONOTIC;
	cls.protocol = PROTOCOL_DARKPLACES7;
	cl.worldmodel = &clm_model;
	VectorSet(cl.playerstandmins, -16, -16, -24);
	VectorSet(cl.playerstandmaxs, 16, 16, 45);
	VectorSet(cl.playercrouchmins, -16, -16, -24);
	VectorSet(cl.playercrouchmaxs, 16, 16, 25);
	printf("CLBOX");
	clm_pv(cl.playerstandmins);
	clm_pv(cl.playerstandmaxs);
	clm_pv(cl.playercrouchmins);
	clm_pv(cl.playercrouchmaxs);
	printf("\n");
	cl.entities = clm_ents;
	cl.entities_active = clm_active;
	cl.scores = clm_scores;
	cl.maxclients = 2;
	cl.playerentity = 1;
	clm_active[1] = 1;
	clm_active[2] = 1;
	memcpy(clm_scores[0].name, "me", 3); // (strlcpy is common.c's, not linked)
	memcpy(clm_scores[1].name, "other", 6);
	Matrix4x4_CreateTranslate(&clm_ents[2].render.matrix, clm_np[0], clm_np[1], clm_np[2]);
	printf("NP");
	clm_pv(clm_np);
	printf("\n");
}

// ---- movevars
#define CLM_MOVEVARS(X) X(ticrate) X(timescale) X(gravity) X(stopspeed) X(maxspeed) X(spectatormaxspeed) X(accelerate) \
	X(airaccelerate) X(wateraccelerate) X(entgravity) X(jumpvelocity) X(edgefriction) X(maxairspeed) X(stepheight) \
	X(airaccel_qw) X(airaccel_qw_stretchfactor) X(airaccel_sideways_friction) X(friction) X(wallfriction) \
	X(waterfriction) X(airstopaccelerate) X(airstrafeaccelerate) X(maxairstrafespeed) X(airstrafeaccel_qw) \
	X(aircontrol) X(aircontrol_power) X(aircontrol_penalty) X(warsowbunny_airforwardaccel) X(warsowbunny_accel) \
	X(warsowbunny_topspeed) X(warsowbunny_turnaccel) X(warsowbunny_backtosideratio) X(airspeedlimit_nonqw)
#define CLM_MVPTR(n) &cl.movevars_##n,
#define CLM_MVNAME(n) #n,
static float *clm_mvptr[] = {CLM_MOVEVARS(CLM_MVPTR)};
static const char *clm_mvname[] = {CLM_MOVEVARS(CLM_MVNAME)};
#define CLM_NMV ((int)(sizeof(clm_mvptr) / sizeof(clm_mvptr[0])))
static void clm_printmv(void)
{
	int i;
	printf("MV\t%u\t%d", cl.moveflags, cls.protocol == PROTOCOL_QUAKEWORLD);
	for (i = 0; i < CLM_NMV; i++)
		clm_pf(*clm_mvptr[i]);
	printf("\n");
}
static void clm_zeromv(void)
{
	int i;
	for (i = 0; i < CLM_NMV; i++)
		*clm_mvptr[i] = 0;
}
// family 0: Xonotic (physicsX.cfg; sv_wateraccelerate / sv_waterfriction -1 = accelerate / friction), 1: the same
// with edge friction, 2: CPMA, 3: Warsow, 4: the cl_movement_* defaults of CL_UpdateMoveVars, 5+: random
static void clm_family(int f)
{
	clm_zeromv();
	cls.protocol = PROTOCOL_DARKPLACES7;
	cl.movevars_ticrate = 1.0f / 72.0f;
	cl.movevars_timescale = 1;
	cl.movevars_entgravity = 1;
	cl.movevars_edgefriction = 1;
	cl.movevars_wallfriction = 1;
	cl.movevars_aircontrol_power = 2;
	cl.movevars_warsowbunny_airforwardaccel = 1.00001f;
	cl.movevars_warsowbunny_accel = 0.1593f;
	cl.movevars_warsowbunny_topspeed = 925;
	cl.movevars_warsowbunny_backtosideratio = 0.8f;
	switch (f)
	{
	case 0:
	case 1:
		cl.moveflags = MOVEFLAG_VALID | MOVEFLAG_NOGRAVITYONGROUND | MOVEFLAG_GRAVITYUNAFFECTEDBYTICRATE;
		cl.movevars_gravity = 800;
		cl.movevars_maxspeed = 360;
		cl.movevars_spectatormaxspeed = 500;
		cl.movevars_maxairspeed = 360;
		cl.movevars_stopspeed = 100;
		cl.movevars_accelerate = 15;
		cl.movevars_airaccelerate = 2;
		cl.movevars_wateraccelerate = 15;
		cl.movevars_friction = 6;
		cl.movevars_waterfriction = 6;
		cl.movevars_stepheight = 31;
		cl.movevars_jumpvelocity = 260;
		cl.movevars_airaccel_qw = -0.8f;
		cl.movevars_airaccel_qw_stretchfactor = 2;
		cl.movevars_airstopaccelerate = 3;
		cl.movevars_airstrafeaccelerate = 18;
		cl.movevars_maxairstrafespeed = 100;
		cl.movevars_airstrafeaccel_qw = -0.95f;
		cl.movevars_aircontrol = 100;
		cl.movevars_airspeedlimit_nonqw = 900;
		if (f == 1)
		{
			cl.movevars_edgefriction = 2;
			cl.moveflags = MOVEFLAG_VALID | MOVEFLAG_GRAVITYUNAFFECTEDBYTICRATE;
		}
		break;
	case 2:
		cl.moveflags = MOVEFLAG_VALID;
		cl.movevars_gravity = 800;
		cl.movevars_maxspeed = 320;
		cl.movevars_maxairspeed = 320;
		cl.movevars_stopspeed = 100;
		cl.movevars_accelerate = 15;
		cl.movevars_airaccelerate = 1;
		cl.movevars_wateraccelerate = 15;
		cl.movevars_friction = 6;
		cl.movevars_waterfriction = 6;
		cl.movevars_stepheight = 18;
		cl.movevars_jumpvelocity = 270;
		cl.movevars_airaccel_qw = 1;
		cl.movevars_airstopaccelerate = 2.5f;
		cl.movevars_airstrafeaccelerate = 70;
		cl.movevars_maxairstrafespeed = 30;
		cl.movevars_aircontrol = 150;
		break;
	case 3:
		cl.moveflags = MOVEFLAG_VALID | MOVEFLAG_NOGRAVITYONGROUND;
		cl.movevars_gravity = 850;
		cl.movevars_maxspeed = 320;
		cl.movevars_maxairspeed = 320;
		cl.movevars_stopspeed = 100;
		cl.movevars_accelerate = 15;
		cl.movevars_airaccelerate = 1;
		cl.movevars_wateraccelerate = 10;
		cl.movevars_friction = 8;
		cl.movevars_waterfriction = 1;
		cl.movevars_stepheight = 18;
		cl.movevars_jumpvelocity = 280;
		cl.movevars_airaccel_qw = 1;
		cl.movevars_airstopaccelerate = 2.5f;
		cl.movevars_airstrafeaccelerate = 70;
		cl.movevars_maxairstrafespeed = 30;
		cl.movevars_warsowbunny_turnaccel = 9;
		break;
	case 4:
		cl.moveflags = clm_chance(50) ? MOVEFLAG_Q2AIRACCELERATE : 0;
		cl.movevars_gravity = 800;
		cl.movevars_maxspeed = 320;
		cl.movevars_spectatormaxspeed = 320;
		cl.movevars_maxairspeed = 30;
		cl.movevars_stopspeed = 100;
		cl.movevars_accelerate = 10;
		cl.movevars_airaccelerate = 10;
		cl.movevars_wateraccelerate = 10;
		cl.movevars_friction = 4;
		cl.movevars_waterfriction = 4;
		cl.movevars_stepheight = 18;
		cl.movevars_jumpvelocity = 270;
		cl.movevars_airaccel_qw = 1;
		cl.movevars_warsowbunny_airforwardaccel = 0;
		cl.movevars_warsowbunny_accel = 0;
		cl.movevars_warsowbunny_topspeed = 0;
		cl.movevars_warsowbunny_backtosideratio = 0;
		break;
	default:
		cl.moveflags = (clm_chance(70) ? MOVEFLAG_VALID : 0) | (clm_rnd() & 7);
		if (clm_chance(15))
			cls.protocol = PROTOCOL_QUAKEWORLD;
		cl.movevars_gravity = clm_chance(10) ? 0 : clm_frand(100, 1200);
		cl.movevars_entgravity = clm_chance(70) ? 1 : clm_frand(0, 2);
		cl.movevars_maxspeed = clm_frand(100, 600);
		cl.movevars_maxairspeed = clm_chance(30) ? 30 : clm_frand(20, 600);
		cl.movevars_stopspeed = clm_frand(0, 200);
		cl.movevars_accelerate = clm_frand(1, 20);
		cl.movevars_airaccelerate = clm_frand(0, 150);
		cl.movevars_wateraccelerate = clm_frand(1, 20);
		cl.movevars_friction = clm_frand(0, 10);
		cl.movevars_waterfriction = clm_frand(0, 10);
		cl.movevars_edgefriction = clm_chance(50) ? 1 : clm_frand(0, 3);
		cl.movevars_stepheight = clm_frand(0, 40);
		cl.movevars_jumpvelocity = clm_frand(150, 400);
		cl.movevars_airaccel_qw = clm_frand(-1, 1);
		cl.movevars_airaccel_qw_stretchfactor = clm_chance(50) ? 0 : clm_frand(-1, 4);
		cl.movevars_airaccel_sideways_friction = clm_chance(40) ? 0 : clm_frand(-2, 2);
		cl.movevars_airstopaccelerate = clm_chance(40) ? 0 : clm_frand(0, 10);
		cl.movevars_airstrafeaccelerate = clm_chance(40) ? 0 : clm_frand(0, 100);
		cl.movevars_maxairstrafespeed = clm_chance(40) ? 0 : clm_frand(0, 200);
		cl.movevars_airstrafeaccel_qw = clm_chance(40) ? 0 : clm_frand(-1, 1);
		cl.movevars_aircontrol = clm_chance(40) ? 0 : clm_frand(0, 200);
		cl.movevars_aircontrol_power = clm_frand(0.25f, 4);
		cl.movevars_aircontrol_penalty = clm_chance(50) ? 0 : clm_frand(0, 200);
		cl.movevars_warsowbunny_airforwardaccel = clm_frand(0, 2);
		cl.movevars_warsowbunny_accel = clm_frand(0, 1);
		cl.movevars_warsowbunny_topspeed = clm_frand(300, 1200);
		cl.movevars_warsowbunny_turnaccel = clm_chance(50) ? 0 : clm_frand(0, 12);
		cl.movevars_warsowbunny_backtosideratio = clm_frand(0, 1.5f);
		cl.movevars_airspeedlimit_nonqw = clm_chance(50) ? 0 : clm_frand(-100, 1200);
		break;
	}
	clm_printmv();
	CLM_SETCV(cl_movement_track_canjump, f == 0 || f == 1 ? 0 : (f >= 5 ? (int)(clm_rnd() % 2) : 1));
}

// ---- states and commands
static void clm_spot(float *o, int *kind) // a start origin near something interesting
{
	int k = (int)(clm_rnd() % 12);
	float x, y;
	*kind = k;
	switch (k)
	{
	case 0: // open floor, standing or a little above
	default:
		VectorSet(o, clm_frand(-950, -50), clm_frand(-950, 950), 24 + (clm_chance(50) ? 0 : clm_frand(0, 3)));
		break;
	case 1: // in the air over the floor
		VectorSet(o, clm_frand(-950, -50), clm_frand(-950, 950), clm_frand(25, 230));
		break;
	case 2: // against a wall
		if (clm_chance(50))
			VectorSet(o, -1024 + 16 + clm_frand(0, 2), clm_frand(-950, 950), 24 + clm_frand(0, 40));
		else
			VectorSet(o, clm_frand(-950, 900), 1024 - 16 - clm_frand(0, 2), 24 + clm_frand(0, 40));
		break;
	case 3: // the stairs
		x = clm_frand(60, 440);
		y = clm_frand(-890, -510);
		VectorSet(o, x, y, (x < 116 ? 0 : x < 148 ? 16 : x < 180 ? 32 : x < 212 ? 48 : x < 244 ? 68 : x < 276 ? 84 : x < 436 ? 100 : 0) + 24 + clm_frand(0, 2));
		break;
	case 4: // the gentle slope
		x = clm_frand(10, 390);
		VectorSet(o, x, clm_frand(-290, -10), 0.4f * x + 32 + clm_frand(0, 6));
		break;
	case 5: // the steep slope
		x = clm_frand(10, 140);
		VectorSet(o, x, clm_frand(110, 390), 1.5f * x + 50 + clm_frand(0, 10));
		break;
	case 6: // the pools, every depth
		VectorSet(o, clm_frand(1050, 1510), clm_frand(-1000, 1000), clm_frand(-235, 20));
		break;
	case 7: // under the low ceiling
		VectorSet(o, clm_frand(-590, -410), clm_frand(-190, 190), 24 + clm_frand(0, 1));
		break;
	case 8: // on the ledge, near its edge
		VectorSet(o, clm_frand(-720, -690), clm_frand(610, 890), 88 + clm_frand(0, 1));
		break;
	case 9: // near the 45 degree wall / the player clip / the network player
		if (clm_chance(33))
			VectorSet(o, clm_frand(-640, -560), clm_frand(560, 640), 24 + clm_frand(0, 20));
		else if (clm_chance(50))
			VectorSet(o, clm_frand(-330, -170), clm_frand(270, 430), 24 + clm_frand(0, 120));
		else
			VectorSet(o, clm_np[0] + clm_frand(-40, 40), clm_np[1] + clm_frand(-40, 40), 24 + clm_frand(0, 80));
		break;
	case 10: // slightly inside solid (the unstick nudges)
		VectorSet(o, clm_frand(-900, -100), clm_frand(-900, 900), 24 - clm_frand(0, 0.3f));
		if (clm_chance(30))
			o[0] = -1024 + 16 - clm_frand(0, 0.3f);
		if (clm_chance(10))
			o[2] = clm_frand(-40, 10); // deep inside: every nudge fails
		break;
	case 11: // the pool rim (water jump spots)
		VectorSet(o, 1024 + 16 + clm_frand(0, 30), clm_frand(-1000, -210), clm_frand(-60, 0));
		break;
	}
}
static cl_clientmovement_state_t clm_s;
static void clm_randstate(void)
{
	int kind, i;
	cl_clientmovement_state_t *s = &clm_s;
	memset(s, 0, sizeof(*s));
	clm_spot(s->origin, &kind);
	for (i = 0; i < 3; i++)
		s->velocity[i] = clm_chance(30) ? 0 : clm_frand(-500, 500);
	if (clm_chance(40))
		s->velocity[2] = 0;
	if (clm_chance(5))
		VectorSet(s->velocity, clm_frand(-3000, 3000), clm_frand(-3000, 3000), clm_frand(-3000, 3000));
	if (clm_chance(5))
		VectorSet(s->velocity, clm_frand(-0.01f, 0.01f), clm_frand(-0.01f, 0.01f), 0);
	s->onground = clm_chance(50);
	s->crouched = clm_chance(30);
	s->watertype = 0;
	s->waterlevel = 0;
	s->waterjumptime = clm_chance(70) ? 0 : clm_frand(-1, 2.5f);
	VectorCopy(cl.playerstandmins, s->mins);
	VectorCopy(cl.playerstandmaxs, s->maxs);
	printf("S");
	clm_pv(s->origin);
	clm_pv(s->velocity);
	clm_pv(s->mins);
	clm_pv(s->maxs);
	printf("\t%d\t%d\t%d\t%d", s->onground, s->crouched, s->watertype, (int)s->waterlevel);
	clm_pf(s->waterjumptime);
	printf("\n");
}
static double clm_frametime(void)
{
	static const double fixed[] = {0.0005, 0.0004, 0.00050001, 0.05, 0.05000001, 0.06, 0.1, 0.25, 1.0 / 72.0, 1.0 / 125.0};
	if (clm_chance(25))
		return fixed[clm_rnd() % 10];
	if (clm_chance(10))
		return clm_frand(0, 0.3f);
	return (int)(1 + clm_rnd() % 100) * (1.0 / 1000.0); // usercmd_t.frametime = msec * (1.0 / 1000.0)
}
static float clm_move(float full)
{
	int r = (int)(clm_rnd() % 6);
	if (r == 0 || r == 1)
		return 0;
	if (r == 2)
		return full;
	if (r == 3)
		return -full;
	if (r == 4)
		return full * 0.70710678118654752440f;
	return clm_frand(-2 * full, 2 * full);
}
static void clm_randcmd(usercmd_t *c)
{
	c->viewangles[0] = clm_chance(30) ? 0 : clm_frand(-89, 89);
	c->viewangles[1] = clm_chance(25) ? (float)(45 * (int)(clm_rnd() % 8) - 180) : clm_frand(-180, 180);
	c->viewangles[2] = clm_chance(85) ? 0 : clm_frand(-30, 30);
	c->forwardmove = clm_move(400);
	c->sidemove = clm_move(350);
	c->upmove = clm_chance(60) ? 0 : clm_move(400);
	c->frametime = clm_frametime();
	c->jump = clm_chance(30);
	c->crouch = clm_chance(15);
	c->canjump = clm_chance(70);
}

static void clm_result(int rv)
{
	cl_clientmovement_state_t *s = &clm_s;
	printf("R");
	clm_pv(s->origin);
	clm_pv(s->velocity);
	clm_pv(s->mins);
	clm_pv(s->maxs);
	printf("\t%d\t%d\t%d\t%d", s->onground, s->crouched, s->watertype, (int)s->waterlevel);
	clm_pf(s->waterjumptime);
	printf("\t%d\t%016llx\t%d\n", s->cmd.canjump, clm_dbits(s->cmd.frametime), rv);
}
static void clm_run(int op)
{
	usercmd_t *c = &clm_s.cmd;
	int rv = 0;
	printf("C\t%d", op);
	clm_pv(c->viewangles);
	clm_pf(c->forwardmove);
	clm_pf(c->sidemove);
	clm_pf(c->upmove);
	printf("\t%016llx\t%d\t%d\t%d\n", clm_dbits(c->frametime), c->jump, c->canjump, c->crouch);
	switch (op)
	{
	case 0: CL_ClientMovement_PlayerMove_Frame(&clm_s); break;
	case 1: clm_PlayerMove(&clm_s); break;
	case 2: clm_UpdateStatus(&clm_s); break;
	case 3: rv = clm_Unstick(&clm_s); break;
	}
	clm_result(rv);
}

static void clm_singles(int n)
{
	int i, op;
	for (i = 0; i < n; i++)
	{
		clm_randstate();
		memset(&clm_s.cmd, 0, sizeof(clm_s.cmd));
		clm_randcmd(&clm_s.cmd);
		op = (int)(clm_rnd() % 10);
		op = op < 6 ? 0 : op < 8 ? 1 : op < 9 ? 2 : 3;
		clm_run(op);
	}
}
// a multi-frame sequence: a held intent (moves, turning, jump presses, crouch toggles) at a steady or varying frame
// rate; the state carries over, canjump carries over in s.cmd like the Replay queue does
static void clm_sequence(int steps)
{
	int i, msec, jumpevery, crouchmode, varyft;
	float yawspeed, fm, sm, um;
	usercmd_t *c = &clm_s.cmd;
	clm_randstate();
	memset(c, 0, sizeof(*c));
	clm_randcmd(c);
	msec = clm_chance(50) ? 14 : (int)(1 + clm_rnd() % 60);
	varyft = clm_chance(25);
	yawspeed = clm_chance(30) ? 0 : clm_frand(-6, 6);
	jumpevery = clm_chance(30) ? 0 : (int)(2 + clm_rnd() % 30);
	crouchmode = (int)(clm_rnd() % 4);
	fm = clm_chance(70) ? 400 : clm_move(400);
	sm = clm_move(350);
	um = clm_chance(70) ? 0 : clm_move(400);
	for (i = 0; i < steps; i++)
	{
		c->viewangles[1] += yawspeed;
		if (c->viewangles[1] > 180)
			c->viewangles[1] -= 360;
		if (c->viewangles[1] < -180)
			c->viewangles[1] += 360;
		if (clm_chance(10))
			c->viewangles[0] = clm_frand(-60, 60);
		c->forwardmove = fm;
		c->sidemove = clm_chance(10) ? clm_move(350) : sm;
		c->upmove = um;
		c->frametime = varyft ? clm_frametime() : msec * (1.0 / 1000.0);
		c->jump = jumpevery == 0 ? (i % 40) < 20 : (i % jumpevery) == 0;
		c->crouch = crouchmode == 0 ? 0 : crouchmode == 1 ? 1 : crouchmode == 2 ? (i / 10) % 2 : clm_chance(20);
		if (clm_chance(3))
			c->canjump = !c->canjump;
		clm_run(clm_chance(85) ? 0 : 1);
	}
}

// ---- CL_ClientMovement_Replay over a movecmd queue
static void clm_replay(void)
{
	int i, n;
	usercmd_t *c;
	float *org = cl.entities[cl.playerentity].state_current.origin;
	int kind;
	clm_spot(org, &kind);
	for (i = 0; i < 3; i++)
		cl.mvelocity[0][i] = clm_chance(30) ? 0 : clm_frand(-400, 400);
	cl.movement_predicted = clm_chance(30);
	cl.movement_replay = clm_chance(85);
	cl.onground = clm_chance(50);
	cls.demoplayback = clm_chance(5);
	cls.signon = clm_chance(95) ? SIGNONS : 2;
	cl.stats[STAT_HEALTH] = clm_chance(92) ? 100 : 0;
	cl.intermission = clm_chance(95) ? 0 : 1;
	cls.servermovesequence = clm_chance(95) ? 1000 + clm_rnd() % 100000 : 0;
	CLM_SETCV(cl_movement, clm_chance(95) ? 1 : 0);
	CLM_SETCV(cl_movement_replay, clm_chance(95) ? 1 : 0);
	CLM_SETCV(cl_movement_minping, clm_chance(85) ? 0 : 60);
	n = (int)(1 + clm_rnd() % 24);
	memset(cl.movecmd, 0, sizeof(cl.movecmd));
	for (i = 0; i <= n && i < CL_MAX_USERCMDS; i++)
	{
		c = cl.movecmd + i;
		clm_randcmd(c);
		c->msec = (int)(clm_rnd() % 40);
		c->frametime = c->msec * (1.0 / 1000.0);
		c->sequence = i < n ? cls.servermovesequence + (unsigned int)(n - i) : (cls.servermovesequence ? cls.servermovesequence - (clm_rnd() % 2) : 0);
	}
	if (clm_chance(20))
		cl.movecmd[0].frametime = 0; // the move being built (CL_SendMove zeroes msec / frametime of the new slot)
	printf("RP");
	clm_pv(org);
	clm_pv(cl.mvelocity[0]);
	printf("\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%u\t%d\n", cl.movement_predicted, cl.movement_replay, cl.onground, cls.demoplayback, cls.signon,
		cl.stats[STAT_HEALTH], cl.intermission, cls.servermovesequence, n + 1);
	for (i = 0; i <= n; i++)
	{
		c = cl.movecmd + i;
		printf("Q\t%d", i);
		clm_pv(c->viewangles);
		clm_pf(c->forwardmove);
		clm_pf(c->sidemove);
		clm_pf(c->upmove);
		printf("\t%016llx\t%d\t%d\t%d\t%d\t%u\n", clm_dbits(c->frametime), c->msec, c->jump, c->canjump, c->crouch, c->sequence);
	}
	CL_ClientMovement_Replay();
	printf("RR");
	clm_pv(cl.movement_origin);
	clm_pv(cl.movement_velocity);
	printf("\t%d\t%d\t%d", cl.onground, cl.movement_predicted, cl.movement_replay);
	for (i = 0; i <= n; i++)
		printf("\t%d", cl.movecmd[i].canjump);
	printf("\n");
}

int main(void)
{
	int f, i;
	clm_seed = 20261201u;

	// what Collision_Init / Mod_BrushInit would have set by registering the cvars
	CLM_SETCV(collision_impactnudge, 0.03125);
	CLM_SETCV(collision_extendmovelength, 16);
	CLM_SETCV(collision_triangle_axialsides, 1);
	CLM_SETCV(mod_q3bsp_curves_collisions, 1);
	CLM_SETCV(mod_q3bsp_optimizedtraceline, 1);
	CLM_SETCV(mod_collision_bih, 1);

	clm_maketextures();
	clm_makebrushes();
	clm_makemodel();
	clm_setupclient();
	printf("MVN");
	for (i = 0; i < CLM_NMV; i++)
		printf("\t%s", clm_mvname[i]);
	printf("\n");

	for (f = 0; f < 11; f++)
	{
		clm_family(f);
		clm_singles(f < 5 ? 500 : 250);
		for (i = 0; i < (f < 5 ? 12 : 6); i++)
			clm_sequence(f < 5 ? 60 : 40);
		if (f == 0 || f == 5)
			for (i = 0; i < 8; i++)
				clm_sequence(250); // long runs: drift over many frames
	}
	for (f = 0; f < 6; f++)
	{
		clm_family(f == 0 ? 0 : f == 1 ? 3 : 5 + f);
		for (i = 0; i < 40; i++)
			clm_replay();
	}
	printf("END\n");
	return 0;
}
#endif
