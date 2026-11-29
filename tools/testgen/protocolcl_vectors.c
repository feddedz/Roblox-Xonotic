// Reference vectors for the client readers of engine/protocol.luau: the release's protocol.c included as it is (to
// reach its statics) and compiled with common.c, matrixlib.c and mathlib.c (protocolcl_vectors.sh). The server
// writers of protocol.c produce the messages (EntityFrame5_WriteFrame sequences with lost / acked frames, small
// packet limits and stats; EntityState5_WriteUpdate and the DP1-4 EntityState_WriteUpdate of random state pairs),
// plus random well-formed and mutated messages; the client readers read them back:
//   CM            the client model table (CL_GetModelByIndex: model index -> num_bones)
//   RESET / PROTO / CLT  client reset (CL_ClearState-like: 256 entities of defaultstate, num_entities 1), cls.protocol,
//                 cl.time + cl.mtime[0]
//   I5 / OE / OC  EntityFrame5_CL_ReadFrame (start offset, message); every changed entity; the client summary
//   IQ / ID       EntityFrameQuake_ReadEntity(bits) / EntityFrameQuake_ISeeDeadEntities, then OE / OC lines
//   IU / OU       EntityState5_ReadUpdate(state, number) of a state, then the state
//   IF / OF       EntityState_ReadExtendBits + EntityState_ReadFields of a state, then bits and the state
// The cl_main.c / cl_parse.c / cl_input.c / cl_collision.c functions are stubs mirrored by the Luau test:
// CL_ExpandEntities is cl_main.c's (over a static array), CL_MoveLerpEntityStates logs the entity number,
// CL_NewFrameReceived stores latestframenums only, CL_GetModelByIndex returns the CM models. Host_Error / Sys_Error
// jump back to the case (the result line then says err 1). Mem_Alloc never frees (old skeleton blocks stay
// valid, as the Luau tables do) and pads every block (the bone overflow quirk of EntityState5_ReadUpdate writes
// into the padding). Floats are printed as bit patterns with the quiet bit set on NaNs (Luau's VM quiets
// signalling NaNs), doubles as 64-bit patterns, messages as hex. Names here start with pc_.
#include "protocol.c"
#include <stdint.h>
#include <setjmp.h>

// ---- what protocol.c needs from the parts of the engine that are not linked
prvm_prog_t prvm_prog_list[PRVM_PROG_MAX]; // prvm_edict.c
server_t sv; // sv_main.c
server_static_t svs; // sv_main.c
client_t *host_client; // host.c
mempool_t *sv_mempool; // sv_main.c
client_static_t cls; // cl_main.c
client_state_t cl; // cl_main.c
sizebuf_t cl_message; // netconn.c
cvar_t developer_networkentities = {0, "developer_networkentities", "0", "prints received entities, value is 0-10 (higher for more info, 10 being the most verbose)"}; // cl_parse.c
void Con_Print(const char *msg) { (void)msg; }
void Con_Printf(const char *fmt, ...) { (void)fmt; }
void Con_DPrint(const char *msg) { (void)msg; }
void Con_DPrintf(const char *fmt, ...) { (void)fmt; }

static jmp_buf pc_jb;
static int pc_injump;
static __attribute__((noreturn)) void pc_fail(const char *what, const char *error)
{
	if (pc_injump)
	{
		pc_injump = 0;
		longjmp(pc_jb, 1);
	}
	printf("UNEXPECTED\t%s\t%s\n", what, error);
	fflush(stdout);
	exit(1);
}
void Host_Error(const char *error, ...) { pc_fail("Host_Error", error); }
void Sys_Error(const char *error, ...) { pc_fail("Sys_Error", error); }

// zone.c: size 0 gives NULL; blocks are never freed and are padded (see the header)
#define PC_MAXALLOCS 400000
static void *pc_allocp[PC_MAXALLOCS];
static size_t pc_allocs[PC_MAXALLOCS];
static int pc_nallocs;
void *_Mem_Alloc(mempool_t *pool, void *data, size_t size, size_t alignment, const char *filename, int fileline)
{
	void *p;
	(void)pool; (void)data; (void)alignment; (void)filename; (void)fileline;
	if (size <= 0)
		return NULL;
	if (size > ((size_t)1 << 30))
		Sys_Error("Mem_Alloc: out of memory");
	p = calloc(1, size + 256 * sizeof(matrix4x4_t));
	if (pc_nallocs < PC_MAXALLOCS)
	{
		pc_allocp[pc_nallocs] = p;
		pc_allocs[pc_nallocs] = size;
		pc_nallocs++;
	}
	return p;
}
void _Mem_Free(void *data, const char *filename, int fileline)
{
	(void)data; (void)filename; (void)fileline;
}
static long pc_allocsize(const void *p)
{
	int i;
	for (i = pc_nallocs - 1; i >= 0; i--)
		if (pc_allocp[i] == p)
			return (long)pc_allocs[i];
	return -2;
}

// the server's models (animation scenes for EntityState5_WriteUpdate) and skeleton models
static dp_model_t pc_models[4];
static animscene_t pc_scenes[4][6];
dp_model_t *SV_GetModelByIndex(int modelindex) // sv_main.c
{
	return (modelindex > 0 && modelindex < 4) ? pc_models + modelindex : NULL;
}
static dp_model_t pc_skelmodel[2]; // num_bones 1 and 3
static matrix4x4_t pc_bones[8][3];

// ---- the client stubs
#define PC_NCLMODELS 8
static dp_model_t pc_clmodels[PC_NCLMODELS];
dp_model_t *CL_GetModelByIndex(int modelindex) // cl_collision.c
{
	if (modelindex == 1 || modelindex == 2 || modelindex == 3 || modelindex == 7)
		return pc_clmodels + modelindex;
	return NULL;
}
static entity_t pc_entities[MAX_EDICTS];
static unsigned char pc_entactive[MAX_EDICTS];
static int pc_expands[4096], pc_nexpands;
static int pc_lerps[8192], pc_nlerps;
void CL_ExpandEntities(int num) // cl_main.c L279-302 (cl.entities is a static array here)
{
	int i, oldmaxentities;
	if (pc_nexpands < 4096)
		pc_expands[pc_nexpands++] = num;
	if (num >= cl.max_entities)
	{
		if (num >= MAX_EDICTS)
			Host_Error("CL_ExpandEntities: num %i >= %i", num, MAX_EDICTS);
		oldmaxentities = cl.max_entities;
		cl.max_entities = (num & ~255) + 256;
		for (i = oldmaxentities; i < cl.max_entities; i++)
		{
			cl.entities[i].state_baseline = defaultstate;
			cl.entities[i].state_previous = defaultstate;
			cl.entities[i].state_current = defaultstate;
		}
	}
}
void CL_MoveLerpEntityStates(entity_t *ent) // cl_parse.c: logged
{
	if (pc_nlerps < 8192)
		pc_lerps[pc_nlerps++] = (int)(ent - cl.entities);
}
void CL_NewFrameReceived(int num) // cl_input.c L1765-1772 without the print and latestsendnums
{
	cl.latestframenums[cl.latestframenumsposition] = num;
	cl.latestframenumsposition = (cl.latestframenumsposition + 1) % LATESTFRAMENUMS;
}

// ---- random numbers and printing
static uint32_t pc_seed;
static uint32_t pc_rnd(void)
{
	pc_seed = pc_seed * 1664525u + 1013904223u;
	return pc_seed >> 8;
}
static int pc_chance(int percent)
{
	return (int)(pc_rnd() % 100) < percent;
}
static float pc_frand(float lo, float hi)
{
	return lo + (hi - lo) * ((float)(int)(pc_rnd() % 65536) / 65536.0f);
}
static uint32_t pc_fbits(float f)
{
	uint32_t u;
	memcpy(&u, &f, 4);
	if ((u & 0x7F800000u) == 0x7F800000u && (u & 0x007FFFFFu))
		u |= 0x00400000u; // NaN: quiet
	return u;
}
static uint32_t pc_rawfbits(float f)
{
	uint32_t u;
	memcpy(&u, &f, 4);
	return u;
}
static unsigned long long pc_dbits(double d)
{
	unsigned long long u;
	memcpy(&u, &d, 8);
	if ((u & 0x7FF0000000000000ull) == 0x7FF0000000000000ull && (u & 0x000FFFFFFFFFFFFFull))
		u |= 0x0008000000000000ull;
	return u;
}
static void pc_hex(const unsigned char *p, int n)
{
	int i;
	putchar('\t');
	if (n <= 0)
		putchar('-');
	for (i = 0; i < n; i++)
		printf("%02x", p[i]);
}
// xorshift mixing (bit operations only, so the Luau test computes the same values exactly)
static uint32_t pc_mix(uint32_t h, uint32_t v)
{
	h ^= v;
	h ^= h << 13;
	h ^= h >> 17;
	h ^= h << 5;
	return h;
}

// ---- entity state text (59 tab separated fields, each preceded by a tab)
static char pc_textbuf[4096];
static const char *pc_text(const entity_state_t *s)
{
	char *o = pc_textbuf;
	int i, id = 0;
	long count = -1;
	uint32_t h = 0;
	o += sprintf(o, "\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d", s->number, s->active, s->modelindex, s->frame, s->skin, s->effects, s->flags, s->alpha, s->scale, s->colormap, s->tagentity, s->tagindex, s->viewmodelforclient, s->exteriormodelforclient, s->traileffectnum);
	o += sprintf(o, "\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d", s->light[0], s->light[1], s->light[2], s->light[3], s->lightstyle, s->lightpflags, s->glowsize, s->glowcolor);
	o += sprintf(o, "\t%d\t%d\t%d\t%d\t%d\t%d", s->colormod[0], s->colormod[1], s->colormod[2], s->glowmod[0], s->glowmod[1], s->glowmod[2]);
	o += sprintf(o, "\t%u\t%d\t%d\t%d\t%d", s->customizeentityforclient, s->specialvisibilityradius, s->nodrawtoclient, s->drawonlytoclient, s->internaleffects);
	for (i = 0; i < 3; i++)
		o += sprintf(o, "\t%08x", pc_fbits(s->origin[i]));
	for (i = 0; i < 3; i++)
		o += sprintf(o, "\t%08x", pc_fbits(s->angles[i]));
	for (i = 0; i < 3; i++)
		o += sprintf(o, "\t%08x", pc_fbits(s->netcenter[i]));
	o += sprintf(o, "\t%016llx", pc_dbits(s->time));
	for (i = 0; i < 4; i++)
		o += sprintf(o, "\t%d\t%08x\t%016llx", s->framegroupblend[i].frame, pc_fbits(s->framegroupblend[i].lerp), pc_dbits(s->framegroupblend[i].start));
	if (s->skeletonobject.model)
		id = (int)((const dp_model_t *)s->skeletonobject.model - pc_clmodels);
	if (s->skeletonobject.relativetransforms)
	{
		long k;
		int r, c;
		count = pc_allocsize(s->skeletonobject.relativetransforms);
		if (count >= 0)
			count /= (long)sizeof(matrix4x4_t);
		h = 2166136261u;
		for (k = 0; k < count; k++)
			for (r = 0; r < 4; r++)
				for (c = 0; c < 4; c++)
					h = pc_mix(h, pc_rawfbits(s->skeletonobject.relativetransforms[k].m[r][c]));
	}
	o += sprintf(o, "\t%d\t%ld\t%08x", id, count, h);
	return pc_textbuf;
}
static uint32_t pc_texthash(const entity_state_t *s)
{
	const unsigned char *p = (const unsigned char *)pc_text(s);
	uint32_t h = 2166136261u;
	while (*p)
		h = pc_mix(h, *p++);
	return h;
}

// field by field equality (floats and doubles by bits, the skeleton by its pointers)
static int pc_feq(float a, float b)
{
	return !memcmp(&a, &b, 4);
}
static int pc_deq(double a, double b)
{
	return !memcmp(&a, &b, 8);
}
static int pc_same(const entity_state_t *a, const entity_state_t *b)
{
	int i;
	if (!pc_deq(a->time, b->time))
		return 0;
	for (i = 0; i < 3; i++)
		if (!pc_feq(a->netcenter[i], b->netcenter[i]) || !pc_feq(a->origin[i], b->origin[i]) || !pc_feq(a->angles[i], b->angles[i]))
			return 0;
	if (a->effects != b->effects || a->customizeentityforclient != b->customizeentityforclient || a->number != b->number || a->modelindex != b->modelindex || a->frame != b->frame || a->tagentity != b->tagentity || a->specialvisibilityradius != b->specialvisibilityradius || a->viewmodelforclient != b->viewmodelforclient || a->exteriormodelforclient != b->exteriormodelforclient || a->nodrawtoclient != b->nodrawtoclient || a->drawonlytoclient != b->drawonlytoclient || a->traileffectnum != b->traileffectnum)
		return 0;
	for (i = 0; i < 4; i++)
		if (a->light[i] != b->light[i])
			return 0;
	if (a->active != b->active || a->lightstyle != b->lightstyle || a->lightpflags != b->lightpflags || a->colormap != b->colormap || a->skin != b->skin || a->alpha != b->alpha || a->scale != b->scale || a->glowsize != b->glowsize || a->glowcolor != b->glowcolor || a->flags != b->flags || a->internaleffects != b->internaleffects || a->tagindex != b->tagindex)
		return 0;
	for (i = 0; i < 3; i++)
		if (a->colormod[i] != b->colormod[i] || a->glowmod[i] != b->glowmod[i])
			return 0;
	for (i = 0; i < 4; i++)
		if (a->framegroupblend[i].frame != b->framegroupblend[i].frame || !pc_feq(a->framegroupblend[i].lerp, b->framegroupblend[i].lerp) || !pc_deq(a->framegroupblend[i].start, b->framegroupblend[i].start))
			return 0;
	if (a->skeletonobject.model != b->skeletonobject.model || a->skeletonobject.relativetransforms != b->skeletonobject.relativetransforms)
		return 0;
	return 1;
}

// ---- the client: reset, report
static entity_state_t pc_shcur[MAX_EDICTS], pc_shprev[MAX_EDICTS];
static unsigned char pc_shactive[MAX_EDICTS], pc_shquake[MAX_EDICTS];
static int pc_shn;
static unsigned char pc_msgdata[65536];
static void pc_snapshot(void)
{
	int e;
	for (e = 0; e < cl.num_entities; e++)
	{
		pc_shcur[e] = cl.entities[e].state_current;
		pc_shprev[e] = cl.entities[e].state_previous;
		pc_shactive[e] = cl.entities_active[e];
		pc_shquake[e] = cl.isquakeentity[e];
	}
	pc_shn = cl.num_entities;
}
static void pc_reset(protocolversion_t protocol)
{
	int i;
	for (i = 0; i < cl.max_entities; i++)
		memset(pc_entities + i, 0, sizeof(entity_t));
	memset(&cl, 0, sizeof(cl));
	memset(pc_entactive, 0, sizeof(pc_entactive));
	cls.protocol = protocol;
	cls.servermovesequence = 0;
	cl.entities = pc_entities;
	cl.entities_active = pc_entactive;
	cl.max_entities = 256;
	cl.num_entities = 1;
	for (i = 0; i < cl.max_entities; i++)
	{
		cl.entities[i].state_baseline = defaultstate;
		cl.entities[i].state_previous = defaultstate;
		cl.entities[i].state_current = defaultstate;
	}
	printf("RESET\t%s\n", Protocol_NameForEnum(protocol));
	pc_snapshot();
}
static void pc_proto(protocolversion_t protocol)
{
	cls.protocol = protocol;
	printf("PROTO\t%s\n", Protocol_NameForEnum(protocol));
}
static void pc_clt(double t, double mt)
{
	cl.time = t;
	cl.mtime[0] = mt;
	printf("CLT\t%016llx\t%016llx\n", pc_dbits(t), pc_dbits(mt));
}
static void pc_setmsg(const unsigned char *data, int size, int start)
{
	memset(&cl_message, 0, sizeof(cl_message));
	memcpy(pc_msgdata, data, size);
	cl_message.data = pc_msgdata;
	cl_message.cursize = size;
	cl_message.maxsize = size;
	cl_message.readcount = start;
	cl_message.badread = false;
}
static void pc_report(int err)
{
	int e, i;
	for (e = 0; e < cl.num_entities; e++)
	{
		entity_t *ent = cl.entities + e;
		// entities past the previous num_entities are compared with a fresh one (defaultstate, inactive)
		const entity_state_t *rc = e < pc_shn ? &pc_shcur[e] : &defaultstate;
		const entity_state_t *rp = e < pc_shn ? &pc_shprev[e] : &defaultstate;
		int ra = e < pc_shn ? pc_shactive[e] : 0, rq = e < pc_shn ? pc_shquake[e] : 0;
		if (pc_same(&ent->state_current, rc) && pc_same(&ent->state_previous, rp) && cl.entities_active[e] == ra && cl.isquakeentity[e] == rq)
			continue;
		printf("OE\t%d\t%d\t%d", e, cl.entities_active[e], cl.isquakeentity[e]);
		printf("%s", pc_text(&ent->state_current));
		printf("\t%08x\n", pc_texthash(&ent->state_previous));
	}
	printf("OC\t%d\t%d\t%d\t%u\t%d\t%d\t%d\t%d\t", err, cl_message.readcount, (int)cl_message.badread, cls.servermovesequence, cl.num_entities, cl.max_entities, cl.lastquakeentity, cl.latestframenumsposition);
	for (i = 0; i < LATESTFRAMENUMS; i++)
		printf(i ? ",%d" : "%d", cl.latestframenums[i]);
	printf("\t");
	if (!pc_nlerps)
		printf("-");
	for (i = 0; i < pc_nlerps; i++)
		printf(i ? ",%d" : "%d", pc_lerps[i]);
	printf("\t");
	if (!pc_nexpands)
		printf("-");
	for (i = 0; i < pc_nexpands; i++)
		printf(i ? ",%d" : "%d", pc_expands[i]);
	printf("\n");
	pc_nlerps = 0;
	pc_nexpands = 0;
	pc_snapshot();
}

// ---- the client reads
static void pc_read5(const unsigned char *data, int size, int start)
{
	int err = 0;
	printf("I5\t%d", start);
	pc_hex(data, size);
	printf("\n");
	pc_setmsg(data, size, start);
	pc_injump = 1;
	if (setjmp(pc_jb))
		err = 1;
	else
		EntityFrame5_CL_ReadFrame();
	pc_injump = 0;
	pc_report(err);
}
static void pc_readquake(int bits, const unsigned char *data, int size)
{
	int err = 0;
	printf("IQ\t%d", bits);
	pc_hex(data, size);
	printf("\n");
	pc_setmsg(data, size, 0);
	pc_injump = 1;
	if (setjmp(pc_jb))
		err = 1;
	else
		EntityFrameQuake_ReadEntity(bits);
	pc_injump = 0;
	pc_report(err);
}
static void pc_seedead(void)
{
	printf("ID\n");
	EntityFrameQuake_ISeeDeadEntities();
	pc_report(0);
}
static entity_state_t pc_rs;
static void pc_readupdate(int number, const entity_state_t *o, const unsigned char *data, int size, int start)
{
	int err = 0;
	printf("IU\t%d\t%d", number, start);
	pc_hex(data, size);
	printf("%s\n", pc_text(o));
	pc_setmsg(data, size, start);
	pc_rs = *o;
	pc_injump = 1;
	if (setjmp(pc_jb))
		err = 1;
	else
		EntityState5_ReadUpdate(&pc_rs, number);
	pc_injump = 0;
	printf("OU\t%d\t%d\t%d%s\n", err, cl_message.readcount, (int)cl_message.badread, pc_text(&pc_rs));
}
static void pc_readfields(const entity_state_t *o, const unsigned char *data, int size, int start)
{
	int bits;
	printf("IF\t%d", start);
	pc_hex(data, size);
	printf("%s\n", pc_text(o));
	pc_setmsg(data, size, start);
	pc_rs = *o;
	bits = EntityState_ReadExtendBits();
	EntityState_ReadFields(&pc_rs, (unsigned int)bits);
	printf("OF\t0\t%d\t%d\t%d%s\n", bits, cl_message.readcount, (int)cl_message.badread, pc_text(&pc_rs));
}

// a copy of a message with random bytes changed or cut after `from`
static unsigned char pc_mutdata[65536];
static int pc_mutate(const unsigned char *data, int size, int from)
{
	int n, k;
	memcpy(pc_mutdata, data, size);
	if (size <= from)
		return size;
	if (pc_chance(50))
	{
		n = 1 + (int)(pc_rnd() % 4);
		for (k = 0; k < n; k++)
			pc_mutdata[from + (int)(pc_rnd() % (unsigned)(size - from))] = (unsigned char)pc_rnd();
	}
	if (pc_chance(50))
		size = from + (int)(pc_rnd() % (unsigned)(size - from + 1));
	return size;
}

// ---- server side states (as tools/testgen/protocol_vectors.c)
static void pc_skel(int k)
{
	int b;
	for (b = 0; b < 3; b++)
	{
		float x = pc_frand(-1, 1), y = pc_frand(-1, 1), z = pc_frand(-1, 1), w = pc_frand(-1, 1);
		float l = sqrtf(x * x + y * y + z * z + w * w);
		matrix4x4_t *m = &pc_bones[k][b];
		if (l < 0.01f)
		{
			x = 0; y = 0; z = 0; w = 1; l = 1;
		}
		x /= l; y /= l; z /= l; w /= l;
		m->m[0][0] = 1 - 2 * (y * y + z * z); m->m[0][1] = 2 * (x * y - z * w); m->m[0][2] = 2 * (x * z + y * w);
		m->m[1][0] = 2 * (x * y + z * w); m->m[1][1] = 1 - 2 * (x * x + z * z); m->m[1][2] = 2 * (y * z - x * w);
		m->m[2][0] = 2 * (x * z - y * w); m->m[2][1] = 2 * (y * z + x * w); m->m[2][2] = 1 - 2 * (x * x + y * y);
		m->m[0][3] = pc_frand(-300, 300); m->m[1][3] = pc_frand(-300, 300); m->m[2][3] = pc_frand(-300, 300);
		m->m[3][0] = 0; m->m[3][1] = 0; m->m[3][2] = 0; m->m[3][3] = 1;
	}
}
static float pc_coord(void)
{
	static const float edge[] = {-4096.0625f, -4096.0624f, -4096.07f, 4095.9375f, 4095.9374f, 4095.94f, -4095.99f, 4095.0f, 0.0f, -0.0f, 0.0625f, -0.0625f, 1e6f, -1e9f};
	int k = (int)(pc_rnd() % 100);
	if (k < 40)
		return (float)((int)(pc_rnd() % 16000) - 8000) * 0.125f;
	if (k < 75)
		return pc_frand(-4000, 4000);
	if (k < 92)
		return edge[pc_rnd() % (sizeof(edge) / sizeof(edge[0]))];
	if (k < 97)
		return pc_frand(-70000, 70000);
	return (k == 97) ? NAN : ((k == 98) ? INFINITY : -INFINITY);
}
static float pc_angle(void)
{
	int k = (int)(pc_rnd() % 100);
	if (k < 50)
		return pc_frand(-360, 360);
	if (k < 80)
		return (float)((int)(pc_rnd() % 720) - 360);
	if (k < 90)
		return pc_frand(-100000, 100000);
	if (k < 95)
		return pc_frand(-3e9f, 3e9f);
	return (k < 97) ? NAN : ((k < 99) ? INFINITY : -0.0f);
}
static int pc_effects(void)
{
	int k = (int)(pc_rnd() % 10);
	if (k < 4)
		return (int)(pc_rnd() % 256);
	if (k < 6)
		return (int)(pc_rnd() % 65536);
	if (k < 8)
		return (int)((pc_rnd() << 8) ^ pc_rnd());
	return -(int)(pc_rnd() % 70000);
}
static void pc_change(entity_state_t *s, int field, int maxent, int skel)
{
	int i;
	switch (field)
	{
	case 0: s->active = pc_chance(85) ? ACTIVE_NETWORK : (pc_chance(50) ? ACTIVE_NOT : ACTIVE_SHARED); break;
	case 1: for (i = 0; i < 3; i++) if (pc_chance(70)) s->origin[i] = pc_coord(); break;
	case 2: for (i = 0; i < 3; i++) if (pc_chance(70)) s->angles[i] = pc_angle(); break;
	case 3: s->modelindex = pc_chance(70) ? (unsigned short)(pc_rnd() % 256) : (unsigned short)(pc_rnd() % 65536); break;
	case 4: s->frame = pc_chance(70) ? (unsigned short)(pc_rnd() % 256) : (unsigned short)(pc_rnd() % 65536); break;
	case 5: s->skin = (unsigned char)pc_rnd(); break;
	case 6: s->effects = pc_effects(); break;
	case 7: s->flags = (unsigned char)(pc_rnd() & (pc_chance(50) ? 0xFF : (RENDER_LOWPRECISION | RENDER_COMPLEXANIMATION | RENDER_STEP))); break;
	case 8: s->alpha = (unsigned char)pc_rnd(); break;
	case 9: s->scale = (unsigned char)pc_rnd(); break;
	case 10: s->colormap = (unsigned char)pc_rnd(); break;
	case 11:
		s->tagentity = pc_chance(60) ? 0 : (unsigned short)(1 + pc_rnd() % (unsigned)(maxent - 1));
		s->tagindex = (unsigned char)pc_rnd();
		break;
	case 12: for (i = 0; i < 4; i++) s->light[i] = (unsigned short)pc_rnd(); s->lightstyle = (unsigned char)pc_rnd(); s->lightpflags = (unsigned char)pc_rnd(); break;
	case 13: s->glowsize = (unsigned char)pc_rnd(); if (pc_chance(50)) s->glowcolor = (unsigned char)pc_rnd(); break;
	case 14: for (i = 0; i < 3; i++) if (pc_chance(60)) s->colormod[i] = (unsigned char)pc_rnd(); break;
	case 15: for (i = 0; i < 3; i++) if (pc_chance(60)) s->glowmod[i] = (unsigned char)pc_rnd(); break;
	case 16:
		s->flags |= RENDER_COMPLEXANIMATION;
		if (skel && pc_chance(25))
		{
			int k = (int)(pc_rnd() % 8);
			s->skeletonobject.model = pc_skelmodel + (k % 2);
			s->skeletonobject.relativetransforms = pc_bones[k];
			// client models 1 (1 bone) and 2 (3 bones) match, 3 (2 bones) does not (Host_Error)
			if (pc_chance(60))
				s->modelindex = (k % 2) ? 2 : 1;
			else if (pc_chance(10))
				s->modelindex = 3;
		}
		else
		{
			s->skeletonobject.model = NULL;
			s->skeletonobject.relativetransforms = NULL;
			for (i = 0; i < 4; i++)
			{
				if (pc_chance(50))
					s->framegroupblend[i].frame = (int)(pc_rnd() % 9) - 2;
				if (pc_chance(50))
				{
					int k = (int)(pc_rnd() % 10);
					s->framegroupblend[i].lerp = k < 3 ? 0.0f : (k < 8 ? pc_frand(0, 1) : (k < 9 ? 1.0f : pc_frand(-2, 3)));
				}
				if (pc_chance(50))
					s->framegroupblend[i].start = sv.time - (double)pc_frand(-5, 200) - (pc_chance(10) ? 1e-9 : 0);
			}
		}
		break;
	case 17: s->traileffectnum = pc_chance(50) ? 0 : (unsigned short)pc_rnd(); break;
	case 18:
		s->viewmodelforclient = pc_chance(80) ? 0 : (unsigned short)(1 + pc_rnd() % 4);
		s->exteriormodelforclient = pc_chance(80) ? 0 : (unsigned short)(1 + pc_rnd() % 4);
		break;
	case 19: for (i = 0; i < 3; i++) s->netcenter[i] = pc_frand(-3000, 3000); break;
	case 20: s->flags ^= RENDER_VIEWMODEL; break;
	}
}
static void pc_randstate(entity_state_t *s, int number, int maxent, int skel)
{
	int f;
	*s = defaultstate;
	s->number = (unsigned short)number;
	s->active = ACTIVE_NETWORK;
	for (f = 0; f < 21; f++)
		if (pc_chance(f == 20 ? 5 : 35))
			pc_change(s, f, maxent, skel);
	if (pc_chance(80))
		s->active = ACTIVE_NETWORK;
}
// an input state for IU / IF: no skeleton, sometimes a time
static void pc_inputstate(entity_state_t *s, int number)
{
	pc_randstate(s, number, 2048, 0);
	if (pc_chance(30))
		s->time = 100.0 + pc_frand(0, 50);
	if (pc_chance(10))
		s->customizeentityforclient = pc_rnd();
	if (pc_chance(10))
		s->internaleffects = (unsigned char)pc_rnd();
}

// ---- 1: EntityFrame5_WriteFrame sequences read by EntityFrame5_CL_ReadFrame
#define PC_NED 2048
#define PC_NF 4
static prvm_edict_t pc_ed[PC_NED];
static prvm_vec_t pc_fields[PC_NED * PC_NF];
static prvm_vec_t pc_globals[64];
static entity_state_t pc_pop[PC_NED];
static int pc_alive[PC_NED];
static const entity_state_t *pc_states[PC_NED];
static int pc_stats[MAX_CL_STATS];
static sizebuf_t pc_msg;
static unsigned char pc_wdata[8192];
static client_t pc_client;

static void pc_e5_run(int nframes, int maxedicts, int npop, protocolversion_t protocol, int ackrate, int lossrate, int fuzzrate)
{
	prvm_prog_t *prog = SVVM_prog;
	entityframe5_database_t *d;
	int fr, i, numstates, maxsize, pre, ret, need_empty, viewent, framenum;
	unsigned int movesequence;
	double t = 500.0 + pc_frand(0, 100);
	host_client = &pc_client;
	memset(host_client->stats, 0, sizeof(host_client->stats));
	memset(host_client->statsdeltabits, 0, sizeof(host_client->statsdeltabits));
	memset(pc_stats, 0, sizeof(pc_stats));
	d = EntityFrame5_AllocDatabase(NULL);
	sv.protocol = protocol;
	pc_reset(protocol);
	prog->max_edicts = maxedicts;
	memset(pc_alive, 0, sizeof(pc_alive));
	for (i = 0; i < npop; i++)
	{
		int e = 1 + (int)(pc_rnd() % (unsigned)(maxedicts - 1));
		if (pc_alive[e])
			continue;
		pc_alive[e] = 1;
		pc_randstate(&pc_pop[e], e, maxedicts, 1);
		pc_pop[e].number = (unsigned short)e;
	}
	viewent = 1;
	movesequence = pc_rnd();
	for (fr = 0; fr < nframes; fr++)
	{
		if (pc_chance(3) && prog->max_edicts < PC_NED - 300)
			prog->max_edicts += 1 + (int)(pc_rnd() % 300);
		for (i = 1; i < prog->max_edicts; i++)
		{
			if (pc_alive[i])
			{
				if (pc_chance(4))
					pc_alive[i] = 0;
				else if (pc_chance(20))
				{
					int f, nf = 1 + (int)(pc_rnd() % 3);
					for (f = 0; f < nf; f++)
						pc_change(&pc_pop[i], (int)(pc_rnd() % 21), prog->max_edicts, 1);
					pc_pop[i].number = (unsigned short)i;
				}
			}
			else if (pc_chance(npop > 100 ? 2 : 1))
			{
				pc_alive[i] = 1;
				pc_randstate(&pc_pop[i], i, prog->max_edicts, 1);
			}
		}
		if (pc_chance(30))
		{
			int k, nk = 1 + (int)(pc_rnd() % 8);
			for (k = 0; k < nk; k++)
			{
				int s = (int)(pc_rnd() % MAX_CL_STATS);
				int r = (int)(pc_rnd() % 10);
				pc_stats[s] = r < 5 ? (int)(pc_rnd() % 256) : (r < 8 ? (int)((pc_rnd() << 8) ^ pc_rnd()) : -(int)(pc_rnd() % 1000));
			}
			Protocol_UpdateClientStats(pc_stats);
		}
		numstates = 0;
		for (i = 1; i < prog->max_edicts; i++)
			if (pc_alive[i])
				pc_states[numstates++] = pc_pop + i;
		maxsize = pc_chance(70) ? 1400 : 20 + (int)(pc_rnd() % 300);
		pre = pc_chance(70) ? 0 : (int)(pc_rnd() % 30);
		need_empty = pc_chance(50);
		if (pc_chance(10))
			viewent = 1 + (int)(pc_rnd() % 6);
		movesequence += pc_rnd() % 3;
		memset(&pc_msg, 0, sizeof(pc_msg));
		pc_msg.data = pc_wdata;
		pc_msg.maxsize = 1450;
		for (i = 0; i < pre; i++)
			MSG_WriteByte(&pc_msg, i);
		sv.time = t;
		ret = EntityFrame5_WriteFrame(&pc_msg, maxsize, d, numstates, pc_states, viewent, movesequence, need_empty);
		framenum = d->latestframenum;
		t += 0.03 + pc_frand(0, 0.02f);
		if (!ret)
			continue;
		if (pc_chance(lossrate))
		{
			EntityFrame5_LostFrame(d, framenum);
			continue;
		}
		if (pc_chance(ackrate))
			EntityFrame5_AckFrame(d, framenum);
		// the svc_entities payload follows the stats messages (cl_parse.c reads those)
		{
			int o = pre, start = -1;
			while (o < pc_msg.cursize)
			{
				int cmd = pc_msg.data[o];
				if (cmd == svc_updatestatubyte)
					o += 3;
				else if (cmd == svc_updatestat)
					o += 6;
				else
				{
					if (cmd == svc_entities)
						start = o + 1;
					break;
				}
			}
			if (start < 0)
				continue;
			pc_clt(t + pc_frand(0, 0.01f), t);
			if (pc_chance(fuzzrate))
			{
				int size = pc_mutate(pc_msg.data, pc_msg.cursize, start);
				pc_read5(pc_mutdata, size, start);
			}
			else
				pc_read5(pc_msg.data, pc_msg.cursize, start);
		}
	}
	EntityFrame5_FreeDatabase(d);
}

// ---- 2: random well-formed EntityFrame5 frames (field values from random bytes)
static void pc_randfloat(sizebuf_t *m)
{
	if (pc_chance(70))
		MSG_WriteFloat(m, pc_coord());
	else
		MSG_WriteLong(m, (int)((pc_rnd() << 8) ^ pc_rnd()));
}
static void pc_randupdate(sizebuf_t *m)
{
	static const int clbones[8] = {0, 1, 3, 2, 0, 0, 0, 1};
	unsigned int bits = 0;
	int i, k;
	for (i = 0; i < 27; i++)
		if (pc_chance(i == 0 ? 30 : (i == 25 ? 15 : 25)))
			bits |= 1u << i;
	bits &= ~(unsigned)(E5_EXTEND1 | E5_EXTEND2 | E5_EXTEND3);
	if (pc_chance(5))
		bits |= 1u << (27 + pc_rnd() % 5); // unused bits
	if (bits >= 256)
		bits |= E5_EXTEND1;
	if (bits >= 65536)
		bits |= E5_EXTEND2;
	if (bits >= 16777216)
		bits |= E5_EXTEND3;
	MSG_WriteByte(m, bits & 0xFF);
	if (bits & E5_EXTEND1)
		MSG_WriteByte(m, (bits >> 8) & 0xFF);
	if (bits & E5_EXTEND2)
		MSG_WriteByte(m, (bits >> 16) & 0xFF);
	if (bits & E5_EXTEND3)
		MSG_WriteByte(m, (bits >> 24) & 0xFF);
	if (bits & E5_FLAGS)
		MSG_WriteByte(m, pc_rnd() & 0xFF);
	if (bits & E5_ORIGIN)
		for (i = 0; i < 3; i++)
		{
			if (bits & E5_ORIGIN32)
				pc_randfloat(m);
			else
				MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
		}
	if (bits & E5_ANGLES)
		for (i = 0; i < 3; i++)
		{
			if (bits & E5_ANGLES16)
				MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
			else
				MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
		}
	if (bits & E5_MODEL)
	{
		if (bits & E5_MODEL16)
			MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
		else
			MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	}
	if (bits & E5_FRAME)
	{
		if (bits & E5_FRAME16)
			MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
		else
			MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	}
	if (bits & E5_SKIN)
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	if (bits & E5_EFFECTS)
	{
		if (bits & E5_EFFECTS32)
			MSG_WriteLong(m, (int)((pc_rnd() << 8) ^ pc_rnd()));
		else if (bits & E5_EFFECTS16)
			MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
		else
			MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	}
	if (bits & E5_ALPHA)
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	if (bits & E5_SCALE)
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	if (bits & E5_COLORMAP)
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	if (bits & E5_ATTACHMENT)
	{
		MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	}
	if (bits & E5_LIGHT)
	{
		for (i = 0; i < 4; i++)
			MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	}
	if (bits & E5_GLOW)
	{
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
		MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	}
	if (bits & E5_COLORMOD)
		for (i = 0; i < 3; i++)
			MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	if (bits & E5_GLOWMOD)
		for (i = 0; i < 3; i++)
			MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
	if (bits & E5_COMPLEXANIMATION)
	{
		int type = pc_chance(95) ? (int)(pc_rnd() % 5) : (int)(pc_rnd() % 256);
		MSG_WriteByte(m, type);
		if (type <= 3)
		{
			for (k = 0; k <= type; k++)
				MSG_WriteShort(m, pc_chance(80) ? (int)(pc_rnd() % 9) - 2 : (int)(pc_rnd() & 0xFFFF));
			for (k = 0; k <= type; k++)
				MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
			if (type > 0)
				for (k = 0; k <= type; k++)
					MSG_WriteByte(m, (int)(pc_rnd() & 0xFF));
		}
		else if (type == 4)
		{
			static const int picks[] = {1, 2, 3, 7, 0, 5};
			int mi = pc_chance(85) ? picks[pc_rnd() % 6] : (int)(pc_rnd() & 0xFFFF);
			int nb = (mi >= 0 && mi < 8 && clbones[mi] && pc_chance(90)) ? clbones[mi] : (int)(pc_rnd() % 5);
			MSG_WriteShort(m, mi);
			MSG_WriteByte(m, nb);
			for (k = 0; k < nb * 7; k++)
				MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
		}
	}
	if (bits & E5_TRAILEFFECTNUM)
		MSG_WriteShort(m, (int)(pc_rnd() & 0xFFFF));
}
static void pc_randframes(int nframes, protocolversion_t protocol, int maxent, int fuzzrate)
{
	int fr, k, n;
	int framenum = (int)(pc_rnd() % 100000);
	double t = 50.0 + pc_frand(0, 10);
	pc_reset(protocol);
	for (fr = 0; fr < nframes; fr++)
	{
		memset(&pc_msg, 0, sizeof(pc_msg));
		pc_msg.data = pc_wdata;
		pc_msg.maxsize = sizeof(pc_wdata);
		MSG_WriteLong(&pc_msg, framenum);
		framenum += pc_chance(90) ? 1 : (int)(pc_rnd() % 5) - 1;
		if (protocol == PROTOCOL_DARKPLACES7)
			MSG_WriteLong(&pc_msg, (int)(pc_rnd() ^ (pc_rnd() << 8)));
		n = (int)(pc_rnd() % 12);
		for (k = 0; k < n; k++)
		{
			// (far entity numbers only near the end of a run: they make num_entities large for the rest of it)
			int e = (fr < nframes - 3 || pc_chance(90)) ? 1 + (int)(pc_rnd() % (unsigned)maxent) : (int)(pc_rnd() % 32768);
			if (pc_chance(3))
				e = 0;
			if (pc_chance(15))
				MSG_WriteShort(&pc_msg, e | 0x8000);
			else
			{
				MSG_WriteShort(&pc_msg, e);
				pc_randupdate(&pc_msg);
			}
		}
		if (pc_chance(92))
			MSG_WriteShort(&pc_msg, 0x8000);
		t += 0.02 + pc_frand(0, 0.03f);
		pc_clt(t, t - pc_frand(0, 0.02f));
		if (pc_chance(fuzzrate))
		{
			int size = pc_mutate(pc_msg.data, pc_msg.cursize, 0);
			pc_read5(pc_mutdata, size, 0);
		}
		else
			pc_read5(pc_msg.data, pc_msg.cursize, 0);
	}
}

// ---- 3: EntityState5_WriteUpdate of random state pairs read by EntityState5_ReadUpdate
static void pc_updates(int ncases)
{
	static entity_state_t o, n;
	int c, f, k, number, changedbits;
	for (c = 0; c < ncases; c++)
	{
		if (pc_chance(10))
			pc_clt(10.0 + pc_frand(0, 3000), 9.0);
		pc_inputstate(&o, 1 + (int)(pc_rnd() % 600));
		n = o;
		k = (int)(pc_rnd() % 10);
		if (k < 2)
			pc_randstate(&n, o.number, PC_NED, 1);
		else
			for (f = 0; f < 21; f++)
				if (pc_chance(k < 6 ? 8 : 20))
					pc_change(&n, f, PC_NED, 1);
		n.active = ACTIVE_NETWORK;
		if (pc_chance(20))
			o.active = pc_chance(50) ? ACTIVE_NOT : ACTIVE_SHARED;
		number = pc_chance(90) ? n.number : (int)(pc_rnd() % 32768);
		k = (int)(pc_rnd() % 10);
		changedbits = k < 5 ? EntityState5_DeltaBits(&o, &n) : (k < 8 ? (int)(E5_FULLUPDATE | EntityState5_DeltaBits(&defaultstate, &n)) : (int)((pc_rnd() << 8) ^ pc_rnd()));
		memset(&pc_msg, 0, sizeof(pc_msg));
		pc_msg.data = pc_wdata;
		pc_msg.maxsize = sizeof(pc_wdata);
		EntityState5_WriteUpdate(number, &n, changedbits, &pc_msg);
		if (pc_msg.cursize <= 2)
			continue;
		if (pc_chance(15))
		{
			int size = pc_mutate(pc_msg.data, pc_msg.cursize, 2);
			pc_readupdate(number, &o, pc_mutdata, size, 2);
		}
		else
			pc_readupdate(number, &o, pc_msg.data, pc_msg.cursize, 2);
	}
}

// ---- 4: the DP1-4 EntityState_WriteUpdate of random state pairs read by EntityState_ReadExtendBits + ReadFields
static void pc_fieldupdates(int ncases)
{
	static const protocolversion_t protos[] = {PROTOCOL_DARKPLACES1, PROTOCOL_DARKPLACES2, PROTOCOL_DARKPLACES3, PROTOCOL_DARKPLACES4, PROTOCOL_DARKPLACES5, PROTOCOL_DARKPLACES6, PROTOCOL_DARKPLACES7};
	static entity_state_t o, n;
	int c, f, k;
	for (c = 0; c < ncases; c++)
	{
		if (c == 0 || pc_chance(5))
		{
			sv.protocol = protos[pc_rnd() % 7];
			pc_proto(sv.protocol);
		}
		pc_inputstate(&o, 1 + (int)(pc_rnd() % 600));
		n = o;
		k = (int)(pc_rnd() % 10);
		if (k < 3)
			pc_randstate(&n, o.number, PC_NED, 0);
		else
			for (f = 0; f < 21; f++)
				if (pc_chance(k < 6 ? 10 : 25))
					pc_change(&n, f, PC_NED, 0);
		n.active = ACTIVE_NETWORK;
		if (pc_chance(15))
			o.active = ACTIVE_NOT;
		memset(&pc_msg, 0, sizeof(pc_msg));
		pc_msg.data = pc_wdata;
		pc_msg.maxsize = sizeof(pc_wdata);
		EntityState_WriteUpdate(&n, &pc_msg, &o);
		if (pc_msg.cursize < 2 || (pc_msg.data[1] & 0x80))
			continue;
		if (pc_chance(15))
		{
			int size = pc_mutate(pc_msg.data, pc_msg.cursize, 2);
			pc_readfields(&o, pc_mutdata, size, 2);
		}
		else
			pc_readfields(&o, pc_msg.data, pc_msg.cursize, 2);
	}
}

// ---- 5: Quake entity updates (cl_parse.c: cmd & 128, EntityFrameQuake_ReadEntity(cmd & 127)) and the dead check
static void pc_quake(protocolversion_t protocol, int nframes, int maxent, int fuzzrate)
{
	int fr, k, n, i;
	double t = 20.0 + pc_frand(0, 10);
	int bjp = protocol == PROTOCOL_NEHAHRABJP || protocol == PROTOCOL_NEHAHRABJP2 || protocol == PROTOCOL_NEHAHRABJP3;
	int c13 = protocol == PROTOCOL_QUAKE || protocol == PROTOCOL_QUAKEDP || protocol == PROTOCOL_NEHAHRAMOVIE || bjp;
	int c32 = protocol == PROTOCOL_DARKPLACES1;
	pc_reset(protocol);
	for (fr = 0; fr < nframes; fr++)
	{
		t += 0.05;
		pc_clt(t + 0.01, t);
		n = (int)(pc_rnd() % 16);
		for (k = 0; k < n; k++)
		{
			unsigned int bits = 0;
			int e;
			static const unsigned int ubits[] = {U_ORIGIN1, U_ORIGIN2, U_ORIGIN3, U_ANGLE2, U_STEP, U_FRAME, U_ANGLE1, U_ANGLE3, U_MODEL, U_COLORMAP, U_SKIN, U_EFFECTS, U_ALPHA, U_SCALE, U_EFFECTS2, U_GLOWSIZE, U_GLOWCOLOR, U_COLORMOD, U_GLOWTRAIL, U_VIEWMODEL, U_FRAME2, U_MODEL2, U_EXTERIORMODEL, U_UNUSED29, U_UNUSED30};
			for (i = 0; i < (int)(sizeof(ubits) / sizeof(ubits[0])); i++)
				if (pc_chance(25))
					bits |= ubits[i];
			if (pc_chance(50))
				bits |= U_DELTA;
			if (pc_chance(30))
				bits |= U_LONGENTITY;
			if (protocol == PROTOCOL_NEHAHRAMOVIE && pc_chance(40))
				bits |= U_EXTEND1;
			if (bits & 0xFF000000)
				bits |= U_EXTEND2;
			if (bits & 0xFFFF0000)
				bits |= U_EXTEND1;
			if (bits & 0xFFFFFF00)
				bits |= U_MOREBITS;
			memset(&pc_msg, 0, sizeof(pc_msg));
			pc_msg.data = pc_wdata;
			pc_msg.maxsize = sizeof(pc_wdata);
			if (bits & U_MOREBITS)
				MSG_WriteByte(&pc_msg, (bits >> 8) & 0xFF);
			if ((bits & U_EXTEND1) && protocol != PROTOCOL_NEHAHRAMOVIE)
			{
				MSG_WriteByte(&pc_msg, (bits >> 16) & 0xFF);
				if (bits & U_EXTEND2)
					MSG_WriteByte(&pc_msg, (bits >> 24) & 0xFF);
			}
			// (0, and far entity numbers only in the last frame: they make num_entities large for the rest of the run)
			e = pc_chance(95) ? 1 + (int)(pc_rnd() % (unsigned)maxent) : ((fr < nframes - 1 || pc_chance(40)) ? 0 : (int)(pc_rnd() % 65536));
			if (bits & U_LONGENTITY)
				MSG_WriteShort(&pc_msg, e);
			else
				MSG_WriteByte(&pc_msg, e & 0xFF);
#define PC_COORD() do { if (c32) pc_randfloat(&pc_msg); else MSG_WriteShort(&pc_msg, (int)(pc_rnd() & 0xFFFF)); } while (0)
			if (bits & U_MODEL)
			{
				if (bjp)
					MSG_WriteShort(&pc_msg, (int)(pc_rnd() & 0xFFFF));
				else
					MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			}
			if (bits & U_FRAME) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_COLORMAP) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_SKIN) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_EFFECTS) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_ORIGIN1) PC_COORD();
			if (bits & U_ANGLE1) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_ORIGIN2) PC_COORD();
			if (bits & U_ANGLE2) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_ORIGIN3) PC_COORD();
			if (bits & U_ANGLE3) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_ALPHA) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_SCALE) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_EFFECTS2) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_GLOWSIZE) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_GLOWCOLOR) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_COLORMOD) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_FRAME2) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (bits & U_MODEL2) MSG_WriteByte(&pc_msg, (int)(pc_rnd() & 0xFF));
			if (protocol == PROTOCOL_NEHAHRAMOVIE && (bits & U_EXTEND1))
			{
				static const float fi[] = {2.0f, 1.0f, 0.0f, 2.5f, 3.0f};
				static const float fj[] = {0.0f, 0.5f, 1.0f, -0.25f, 0.999f, 2.0f, 0.004f};
				float i0 = pc_chance(90) ? fi[pc_rnd() % 5] : NAN;
				MSG_WriteFloat(&pc_msg, i0);
				MSG_WriteFloat(&pc_msg, pc_chance(90) ? fj[pc_rnd() % 7] : pc_frand(-3, 3));
				if (i0 == 2.0f)
					MSG_WriteFloat(&pc_msg, pc_chance(50) ? 0.0f : (pc_chance(50) ? 1.0f : pc_frand(-2, 2)));
			}
#undef PC_COORD
			(void)c13;
			if (pc_chance(fuzzrate))
			{
				int size = pc_mutate(pc_msg.data, pc_msg.cursize, 0);
				pc_readquake((int)(bits & 127), pc_mutdata, size);
			}
			else
				pc_readquake((int)(bits & 127), pc_msg.data, pc_msg.cursize);
		}
		if (pc_chance(85))
			pc_seedead();
	}
}

int main(void)
{
	prvm_prog_t *prog = SVVM_prog;
	int i, j;
	pc_seed = 20261128u;
	memset(prog, 0, sizeof(*prog));
	prog->edicts = pc_ed;
	prog->max_edicts = PC_NED;
	prog->num_edicts = PC_NED;
	prog->entityfields = PC_NF;
	prog->edictsfields = pc_fields;
	prog->globals.fp = pc_globals;
	prog->fieldoffsets.SendEntity = 0;
	prog->fieldoffsets.classname = 1;
	prog->globaloffsets.self = 28;
	for (i = 0; i < PC_NED; i++)
		pc_ed[i].fields.fp = pc_fields + i * PC_NF;
	svs.clients = &pc_client;
	svs.maxclients = 4;
	sv.time = 1234.5678901234;
	for (i = 1; i < 4; i++)
	{
		pc_models[i].animscenes = pc_scenes[i];
		pc_models[i].numframes = 6;
		for (j = 0; j < 6; j++)
		{
			pc_scenes[i][j].framecount = (int)(pc_rnd() % 40);
			pc_scenes[i][j].framerate = pc_chance(20) ? 0.0f : pc_frand(0.5f, 60);
		}
	}
	pc_skelmodel[0].num_bones = 1;
	pc_skelmodel[1].num_bones = 3;
	for (i = 0; i < 8; i++)
		pc_skel(i);
	pc_clmodels[1].num_bones = 1;
	pc_clmodels[2].num_bones = 3;
	pc_clmodels[3].num_bones = 2;
	pc_clmodels[7].num_bones = 1;
	printf("CM\t1\t1\t2\t3\t3\t2\t7\t1\n");
	cls.levelmempool = NULL;

	pc_e5_run(120, 256, 60, PROTOCOL_DARKPLACES7, 70, 15, 0);
	pc_e5_run(80, 512, 150, PROTOCOL_DARKPLACES7, 40, 25, 5);
	pc_e5_run(70, 300, 40, PROTOCOL_DARKPLACES6, 60, 20, 10);
	pc_e5_run(60, 200, 50, PROTOCOL_DARKPLACES5, 60, 20, 10);
	pc_e5_run(80, 256, 6, PROTOCOL_DARKPLACES7, 90, 5, 0);
	pc_randframes(500, PROTOCOL_DARKPLACES7, 300, 15);
	pc_randframes(300, PROTOCOL_DARKPLACES6, 40, 15);
	pc_randframes(150, PROTOCOL_DARKPLACES5, 1000, 25);
	pc_updates(4000);
	pc_fieldupdates(4000);
	{
		static const protocolversion_t qp[] = {PROTOCOL_QUAKE, PROTOCOL_QUAKEDP, PROTOCOL_NEHAHRAMOVIE, PROTOCOL_NEHAHRABJP, PROTOCOL_NEHAHRABJP2, PROTOCOL_NEHAHRABJP3, PROTOCOL_DARKPLACES1, PROTOCOL_DARKPLACES2, PROTOCOL_DARKPLACES3, PROTOCOL_DARKPLACES4};
		for (i = 0; i < 10; i++)
			pc_quake(qp[i], 40, i < 5 ? 60 : 400, 10);
	}
	printf("END\n");
	return 0;
}
