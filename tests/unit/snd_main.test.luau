--!strict
-- engine/snd_main.luau (snd_main.c / snd_mix.c bookkeeping @xonotic-v0.8.6) and engine/cd_shared.luau with a fake
-- backend and synthetic sfx metadata: channel picking, spatialisation numbers (float32), the volume cvars,
-- end-of-sound timing on the mixer blocks, looping, pause, stop, static combining, commands, cd tracks.
local t = require("../_lib/t")
local client = require("../../engine/client")
local cmd = require("../../engine/cmd")
local console = require("../../engine/console")
local cvar = require("../../engine/cvar")
local f32 = require("../../engine/_port/f32")
local matrixlib = require("../../engine/matrixlib")
local prvm_edict = require("../../engine/prvm_edict")
local snd_main = require("../../engine/snd_main")
local cd_shared = require("../../engine/cd_shared")

local R = f32.round

return function(ctx: t.Ctx)
	local cl, cls = client.cl :: any, client.cls :: any
	local saved = {
		sink = console.sink,
		backend = snd_main.backend,
		realtime = prvm_edict.realtime,
		viewentity = cl.viewentity,
		maxclients = cl.maxclients,
		state = cls.state,
		argv = cmd.com_argv,
	}
	local out: { string } = {}
	console.sink = function(l: string)
		table.insert(out, l)
	end
	cvar.reset()
	cmd.reset()
	cmd.Cmd_Init()
	cmd.Cmd_Init_Commands()
	cmd.com_argv = { "xonotic" }
	cls.state = client.ca_disconnected
	cl.viewentity = 1
	cl.maxclients = 8
	prvm_edict.realtime = 0

	-- synthetic files: { kind, speed, width, channels, pcmtotal, total_length, loopstart, filesize, peak, gaindb }
	local files: { [string]: { number } } = {
		["sound/weapons/a.wav"] = { 1, 44100, 2, 1, 4410, 4410, 4410, 8864, 0, 0 },
		["sound/weapons/long.ogg"] = { 2, 44100, 2, 1, 441000, 441000, 441000, 9000, 0, 0 },
		["sound/weapons/loop.ogg"] = { 2, 44100, 2, 1, 44100, 44100, 22050, 5000, 0, 0 },
		["sound/cdtracks/track003.ogg"] = { 2, 44100, 2, 2, 441000, 441000, 441000, 50000, 0, 0 },
		["sound/cdtracks/neon.ogg"] = { 2, 44100, 2, 2, 441000, 441000, 441000, 50000, 0, -1.87 },
	}
	local log: { { any } } = {}
	snd_main.backend = {
		LoadSfx = function(_sfx: any, filename: string): any
			local r = files[filename]
			if not r then
				return nil
			end
			return {
				kind = r[1],
				speed = r[2],
				width = r[3],
				channels = r[4],
				pcmtotal = r[5],
				total_length = r[6],
				loopstart = r[7],
				filesize = r[8],
				peak = r[9],
				gaindb = r[10],
			}
		end,
		FileExists = function(f: string): boolean
			return files[f] ~= nil
		end,
		ChannelStart = function(i: number, ch: any)
			table.insert(log, { "start", i, ch.sfx.name })
		end,
		ChannelStop = function(i: number, ended: boolean)
			table.insert(log, { "stop", i, ended })
		end,
	}

	snd_main.S_Init()
	cd_shared.CDAudio_Init()
	snd_main.Host_StartVideo()
	local st = snd_main.st
	local channels = snd_main.channels
	t.ok(ctx, st.snd_renderbuffer ~= nil, "S_Startup made the render buffer")
	t.eq(ctx, st.device_blockframes, 2048, "SDL block: CeilPowerOf2(ceil(48000 / 25))")
	t.eq(ctx, snd_main.S_GetSoundRate(), 48000, "snd_speed")
	t.eq(ctx, st.snd_speakerlayout.name, "stereo", "snd_channels 2 -> stereo layout")
	t.ok(ctx, cmd.Cmd_Exists("play") and cmd.Cmd_Exists("cd") and cmd.Cmd_Exists("stopsound"), "commands")

	local ident = matrixlib.new()
	matrixlib.Matrix4x4_CreateIdentity(ident)
	snd_main.S_Update(ident)

	local a = snd_main.S_PrecacheSound("weapons/a.wav", true, true)
	t.ok(ctx, a ~= nil and a.fetcher ~= nil, "precache via sound/ prefix")
	t.eq(ctx, a.total_length, 4410, "total_length")
	t.eq(ctx, a.loopstart, 4410, "loopstart = total_length (not looped)")
	t.eq(ctx, a.memsize, 192 + 8864, "memsize = sizeof(sfx_t) + filesize")
	local long = snd_main.S_PrecacheSound("weapons/long.wav", true, true) -- .wav -> .ogg fallback
	t.ok(ctx, long.fetcher ~= nil and long.format.width == 2, "wav name falls back to the ogg")
	local loop = snd_main.S_PrecacheSound("sound/weapons/loop.ogg", true, true)
	t.eq(ctx, loop.loopstart, 22050, "LOOP_START")
	local missing = snd_main.S_PrecacheSound("weapons/none.wav", false, true)
	t.ok(ctx, missing ~= nil and missing.fetcher == nil, "missing file: sfx without fetcher")
	t.eq(ctx, snd_main.S_StartSound(5, 1, missing, { 0, 0, 0 }, 1, 1), -1, "unloaded sfx does not start")
	t.eq(ctx, snd_main.S_SoundLength("weapons/a.wav"), R(4410 / 48000), "S_SoundLength divides by the OUTPUT rate")

	-- ---------------------------------------------------------------- spatialisation (stereo, listener at origin, +x)
	local vol = R(R(0.7) * R(0.7)) -- volume * mastervolume, basevolume 1
	local function intensity(dist: number, atten: number): number
		local distfade = R(atten / 1200)
		local f = R(dist * distfade)
		return R(vol * (1.0 - (if f > 1 then 1 else f)))
	end
	local function start(ent: number, chn: number, org: { number }, atten: number): number
		return snd_main.S_StartSound(ent, chn, a, org, 1, atten)
	end
	-- left (+y): speaker 0 gets everything, speaker 1 nothing
	local i1 = start(5, 1, { 0, 100, 0 }, 1)
	t.eq(ctx, channels[i1].volume[0], intensity(100, 1), "left source: left speaker")
	t.eq(ctx, channels[i1].volume[1], 0, "left source: right speaker")
	local i2 = start(6, 1, { 0, -300, 0 }, 2)
	t.eq(ctx, channels[i2].volume[0], 0, "right source: left speaker")
	t.eq(ctx, channels[i2].volume[1], intensity(300, 2), "right source: right speaker")
	-- ahead / behind: half to each speaker (cos(90 deg) in float leaves a residue below 1e-7)
	local i3 = start(7, 1, { 200, 0, 0 }, 1)
	t.ok(ctx, math.abs(channels[i3].volume[0] - intensity(200, 1) * 0.5) < 1e-6, "ahead: left half")
	t.ok(ctx, math.abs(channels[i3].volume[1] - intensity(200, 1) * 0.5) < 1e-6, "ahead: right half")
	local i4 = start(8, 1, { -600, 0, 0 }, 0.5)
	t.ok(ctx, math.abs(channels[i4].volume[0] - intensity(600, 0.5) * 0.5) < 1e-6, "behind: left half")
	-- beyond the radius: silent
	local i5 = start(9, 1, { 2000, 0, 0 }, 1)
	t.eq(ctx, channels[i5].volume[0], 0, "past snd_soundradius: silent")
	-- ATTN_NONE and the view entity: no spatialisation, ambientvolume 1
	local i6 = start(10, 1, { 0, 500, 0 }, 0)
	t.eq(ctx, channels[i6].volume[0], vol, "attenuation 0: full left")
	t.eq(ctx, channels[i6].volume[1], vol, "attenuation 0: full right")
	local i7 = start(1, 3, { 0, 500, 0 }, 1)
	t.eq(ctx, channels[i7].volume[1], vol, "view entity: not spatialised")
	-- FULLVOLUME: no volume / channel cvars, mastervolume only
	local i8 = snd_main.S_StartSound_StartPosition_Flags(11, 1, a, { 0, 0, 0 }, 0.5, 0, 0, 16, 1)
	t.eq(ctx, channels[i8].volume[0], R(R(0.5) * R(0.7)), "FULLVOLUME skips volume")
	-- the entity channel cvars: snd_channel1volume, snd_playerchannel1volume (entnum <= maxclients),
	-- snd_channel9volume through Cvar_VariableValueOr (the C default branch)
	cvar.Cvar_Set("snd_channel1volume", "0.5")
	cvar.Cvar_Set("snd_playerchannel1volume", "0.5")
	local i9 = start(12, 1, { 0, 0, 0 }, 0)
	t.eq(ctx, channels[i9].volume[0], R(R(R(0.5) * R(0.7)) * R(0.7)), "snd_channel1volume")
	local i10 = start(2, 1, { 0, 0, 0 }, 0)
	t.eq(ctx, channels[i10].volume[0], R(R(R(R(0.5) * R(0.5)) * R(0.7)) * R(0.7)), "player channel cvar too")
	cvar.Cvar_Set("snd_channel1volume", "1")
	cvar.Cvar_Set("snd_playerchannel1volume", "1")
	cvar.Cvar_Get("snd_channel9volume", "0.25", 0, nil)
	local i11 = start(13, 9, { 0, 0, 0 }, 0)
	t.eq(ctx, channels[i11].volume[0], R(R(R(0.25) * R(0.7)) * R(0.7)), "snd_channel9volume by name")
	local i12 = start(14, -9, { 0, 0, 0 }, 0)
	t.eq(ctx, channels[i12].volume[0], R(R(R(0.25) * R(0.7)) * R(0.7)), "auto channel -9 -> abs: snd_channel9volume")
	snd_main.S_StopAllSounds()

	-- ---------------------------------------------------------------- channel picking
	log = {}
	local c1 = start(5, 1, { 0, 0, 0 }, 1)
	local c2 = start(5, 1, { 0, 0, 0 }, 1)
	t.eq(ctx, c2, c1, "same entity + channel replaces")
	t.ok(ctx, log[2][1] == "stop" and log[2][3] == false, "the replaced channel stops (not ended)")
	local c3 = start(5, 0, { 0, 0, 0 }, 1)
	local c4 = start(5, 0, { 0, 0, 0 }, 1)
	t.ok(ctx, c3 ~= c4 and c3 ~= c1, "entchannel 0 never replaces")
	t.ok(ctx, channels[c4].position > 0, "identical sound in the same frame: random skip")
	snd_main.S_StopAllSounds()
	-- fill every dynamic channel: view entity sounds are protected, the least time left dies first
	local NUM, DYN = snd_main.NUM_AMBIENTS, snd_main.MAX_DYNAMIC_CHANNELS
	for k = 0, DYN - 1 do
		local ix = snd_main.S_StartSound(1, 0, long, { 0, 0, 0 }, 1, 1)
		channels[ix].position = k -- (any distinct positions)
	end
	t.eq(ctx, start(77, 0, { 0, 0, 0 }, 1), -1, "monster sound cannot replace view entity sounds")
	for k = NUM, NUM + DYN - 1 do
		channels[k].entnum = 50 + k
	end
	channels[NUM + 100].position = 400000 -- least life left
	channels[NUM + 7].flags = 2 -- FORCELOOP: never replaced
	channels[NUM + 7].position = 440000
	local picked = start(77, 0, { 0, 0, 0 }, 1)
	t.eq(ctx, picked, NUM + 100, "least time left replaced")
	snd_main.S_StaticSound(loop, { 0, 0, 0 }, 1, 1)
	t.eq(ctx, st.total_channels, NUM + DYN + 1, "static sound appended")
	t.eq(ctx, channels[NUM + DYN].entnum, 0, "static channels are outside the dynamic range")
	snd_main.S_StopAllSounds()
	t.eq(ctx, st.total_channels, NUM + DYN, "stopsound drops the statics")

	-- ---------------------------------------------------------------- end of sound on the mixer blocks
	-- a: 4410 frames at 44100 Hz, output 48000, block 2048: speedd = R(44100 / 48000); blocks advance 1881.6
	-- frames; the third mixed block reaches the end. Started at realtime 0.01 (after the callback at t = 0), its
	-- blocks are callbacks 2 (t = 0.04267), 3 (0.08533), 4 (0.128): it ends at the fourth callback.
	prvm_edict.realtime = 0.01
	log = {}
	local e = start(20, 1, { 0, 0, 0 }, 1)
	prvm_edict.realtime = 0.12
	snd_main.S_Update(ident)
	t.ok(ctx, channels[e].sfx == a, "still playing at 0.12 s")
	t.eq(ctx, channels[e].position, 2 * 2048 * R(44100 / 48000), "position after two blocks")
	prvm_edict.realtime = 0.13
	snd_main.S_Update(ident)
	t.ok(ctx, channels[e].sfx == nil, "ended at the 4th callback (0.128 s)")
	t.ok(ctx, log[#log][1] == "stop" and log[#log][3] == true, "ChannelStop(ended = true)")
	-- looping: FORCELOOP wraps to 0, the LOOP_START sfx wraps to loopstart
	local lp = snd_main.S_StartSound_StartPosition_Flags(21, 1, a, { 0, 0, 0 }, 1, 1, 0, 2, 1)
	local ls = start(22, 1, { 0, 0, 0 }, 1)
	snd_main.S_StartSound(22, 1, loop, { 0, 0, 0 }, 1, 1)
	prvm_edict.realtime = 2.0
	snd_main.S_Update(ident)
	t.ok(ctx, channels[lp].sfx == a and channels[lp].position < 4410, "FORCELOOP keeps playing, wrapped")
	t.ok(
		ctx,
		channels[ls].sfx == loop and channels[ls].position >= 22050 and channels[ls].position < 44100,
		"looped sfx wraps into [loopstart, total)"
	)
	-- pause: no advance; local sounds are not paused
	snd_main.S_PauseGameSounds(true)
	local before = channels[lp].position
	prvm_edict.realtime = 2.5
	snd_main.S_Update(ident)
	t.eq(ctx, channels[lp].position, before, "paused channel does not advance")
	snd_main.S_PauseGameSounds(false)
	-- stop by entity / channel
	snd_main.S_StopSound(21, 1)
	t.ok(ctx, channels[lp].sfx == nil, "S_StopSound")
	t.ok(ctx, snd_main.S_GetEntChannelPosition(22, 1) >= R(22050 / 44100), "S_GetEntChannelPosition in seconds")
	t.eq(ctx, snd_main.S_GetEntChannelPosition(99, 1), -1, "no channel: -1")
	-- delayed start (negative start position) eats the delay first
	local dl = snd_main.S_StartSound_StartPosition_Flags(23, 1, long, { 0, 0, 0 }, 1, 1, -0.05, 0, 1)
	t.eq(ctx, channels[dl].position, -2205, "startpos = (int)(startposition * speed)")
	prvm_edict.realtime = 2.6
	snd_main.S_Update(ident)
	t.ok(ctx, channels[dl].position > 0, "delay consumed")
	snd_main.S_StopAllSounds()

	-- ---------------------------------------------------------------- static sound combining in S_Update
	snd_main.S_StaticSound(loop, { 0, 200, 0 }, 1, 1)
	snd_main.S_StaticSound(loop, { 0, 300, 0 }, 1, 1)
	snd_main.S_StaticSound(loop, { 0, 400, 0 }, 1, 1)
	snd_main.S_Update(ident)
	local base = NUM + DYN
	t.eq(ctx, channels[base + 1].volume[0], 0, "second static merged")
	t.eq(ctx, channels[base + 2].volume[0], 0, "third static merged")
	t.ok(ctx, channels[base].volume[0] > 0, "volumes summed into the first")
	local sv = R(R(0.7) * R(0.7))
	local function sint(d: number): number
		local f = R(d * R(1 / R(64 * 1200)))
		return R(sv * (1 - f))
	end
	t.eq(ctx, channels[base].volume[0], R(R(sint(200) + sint(300)) + sint(400)), "summed left volumes (float)")
	t.eq(ctx, st.soundstats.mixedsounds, 1, "one mixed static")
	snd_main.S_StopAllSounds()

	-- ---------------------------------------------------------------- commands
	log = {}
	cmd.Cbuf_AddText("play2 weapons/a\n")
	cmd.Cbuf_Execute()
	t.ok(ctx, #log == 1 and log[1][3] == "weapons/a.wav", "play2 appends .wav and starts it")
	local pc = log[1][2]
	t.eq(ctx, bit32.band(channels[pc].flags, snd_main.CHANNELFLAG_LOCALSOUND), snd_main.CHANNELFLAG_LOCALSOUND, "local")
	snd_main.S_PauseGameSounds(true)
	t.eq(ctx, bit32.band(channels[pc].flags, snd_main.CHANNELFLAG_PAUSED), 0, "local sounds are not paused")
	snd_main.S_PauseGameSounds(false)
	out = {}
	cmd.Cbuf_AddText("soundlist\n")
	cmd.Cbuf_Execute()
	local found = false
	for _, l in out do
		if l == string.format("   (44100Hz 16b   mono) %8i : weapons/a.wav", 192 + 8864) then
			found = true
		end
	end
	t.ok(ctx, found, "soundlist line")
	t.ok(ctx, out[#out] ~= nil and string.sub(out[#out], 1, 15) == "Total resident:", "soundlist total")
	cmd.Cbuf_AddText("stopsound\n")
	cmd.Cbuf_Execute()
	t.ok(ctx, channels[pc].sfx == nil, "stopsound")

	-- ---------------------------------------------------------------- cd tracks
	log = {}
	cd_shared.CDAudio_Play(3, true)
	local ft = cd_shared.state.faketrack
	t.ok(ctx, ft >= 0 and channels[ft].sfx.name == "sound/cdtracks/track003.ogg", "track 3 -> track003.ogg")
	t.eq(ctx, channels[ft].flags, 2 + 4 + 16 + 8, "FORCELOOP | LOCALSOUND | FULLVOLUME, paused at cdvolume 0")
	cd_shared.CDAudio_Update()
	t.eq(ctx, bit32.band(channels[ft].flags, 8), 0, "bgmvolume 1: resumed")
	t.eq(ctx, channels[ft].basevolume, 1, "basevolume = bgmvolume")
	cmd.Cbuf_AddText("cd remap neon\n")
	cmd.Cbuf_Execute()
	cd_shared.CDAudio_Play(1, false)
	ft = cd_shared.state.faketrack
	t.ok(ctx, ft >= 0 and channels[ft].sfx.name == "sound/cdtracks/neon.ogg", "remap 1 -> named track neon")
	t.eq(ctx, bit32.band(channels[ft].flags, 2), 0, "not looping")
	t.ok(ctx, channels[ft].sfx.volume_peak == 1, "ReplayGain gain without peak: peak 1")
	cmd.Cbuf_AddText("cd stop\n")
	cmd.Cbuf_Execute()
	t.eq(ctx, cd_shared.state.faketrack, -1, "cd stop")

	-- restore
	console.sink = saved.sink
	snd_main.backend = saved.backend
	prvm_edict.realtime = saved.realtime
	cl.viewentity = saved.viewentity
	cl.maxclients = saved.maxclients
	cls.state = saved.state
	cmd.com_argv = saved.argv
	cvar.reset()
	cmd.reset()
	cd_shared.reset()
	snd_main.S_FindName("x") -- (valid(): the cvars are gone, back to the zeroed state)
end
