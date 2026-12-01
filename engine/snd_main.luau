--!strict
--[[
Copyright (C) 1996-1997 Id Software, Inc.

This program is free software; you can redistribute it and/or
modify it under the terms of the GNU General Public License
as published by the Free Software Foundation; either version 2
of the License, or (at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.

See the GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program; if not, write to the Free Software
Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
]]
--[[
	Port of snd_main.c @xonotic-v0.8.6 (main control for the sound output), the whole file in C order: the speaker
	layouts, the cvars, S_Play_Common / S_Play_f / S_Play2_f / S_PlayVol_f, S_SoundList_f, S_SoundInfo_f,
	S_GetSoundRate, S_GetSoundChannels, S_ChooseCheaperFormat, S_SetChannelLayout, S_Startup, S_Shutdown,
	S_Restart_f, S_Init, S_Terminate, S_UnloadAllSounds_f, S_FindName, S_FreeSfx, S_ClearUsed, S_PurgeUnused,
	S_PrecacheSound, S_SoundLength, S_IsSoundPrecached, S_BlockSound, S_UnblockSound, SND_PickChannel,
	SND_Spatialize_WithSfx, SND_Spatialize, S_PlaySfxOnChannel, S_StartSound_StartPosition_Flags, S_StartSound,
	S_StopChannel, S_SetChannelFlag, S_StopSound, S_StopAllSounds, S_PauseGameSounds, S_SetChannelVolume,
	S_SetChannelSpeed, S_GetChannelPosition, S_GetEntChannelPosition, S_StaticSound, S_UpdateAmbientSounds,
	S_PaintAndSubmit, S_Update, S_ExtraUpdate, S_LocalSound.
	Also here, because they decide WHEN a channel ends and WHAT a sfx_t is:
	  * snd_mem.c Snd_CreateRingBuffer (the ring buffer bookkeeping, no sample memory) and S_LoadSound (the file
	    name rules: "sound/" prefix, .wav -> .ogg fallback);
	  * snd_wav.c S_LoadWavFile and snd_ogg.c OGG_LoadVorbisFile, their sfx_t part only (format, total_length,
	    loopstart, memsize, SFXFLAG_STREAMED, ReplayGain): the file header values come from
	    game/generated/soundinfo (tools/sounds/sound_info.py ports GetWavinfo / the vorbis header reads /
	    OGG_DecodeTags), handed in by backend.LoadSfx; nothing is decoded;
	  * snd_mix.c S_MixToBuffer WITHOUT the sample math: the play position bookkeeping (ch->position advanced by the
	    mixed frames x speed, the delayed-start skip, the S_FETCHBUFFERSIZE fetch splitting, looping at
	    loopstart, the end-of-sound S_StopChannel), so a channel ends in the engine on the mixer block where C ends it;
	  * snd_sdl.c SndSys_Init / Buffer_Callback / SndSys_GetSoundTime / SndSys_LockRenderBuffer (the SDL2 audio
	    device of the Linux / Windows release: snd_threaded = true, a device callback of CeilPowerOf2(ceil(speed /
	    25)) sample frames mixes with S_MixToBuffer on the audio thread). The device clock is simulated: callback k
	    runs at snd_starttime + k * blockframes / speed of prvm_edict.realtime, and every callback due by "now" is run
	    (SndSys_RunDevice) at the entry of each function that reads or changes the channels, as the real audio thread
	    would have run them before the main thread gets there.
	Timing differences from C (the only ones): C's audio thread runs its callbacks asynchronously in real time, so a
	callback can fall between two statements of a frame; here all callbacks due at the frame's realtime run before
	the frame's first sound operation (realtime is quantised to client frames). The mixer block size and the 48 kHz
	output rate (snd_speed) are C's, so channel positions and channel ends land on the same block boundaries.
	SDL's obtained buffer size is assumed to equal the requested one (SDL may return another size on some drivers).

	The output: what snd_mix.c would read from the channel list goes to snd_main.backend (platform/sound sets it):
	  backend.LoadSfx(sfx, filename) -> { kind (1 wav, 2 ogg, 0 not loadable), speed, width, channels, pcmtotal,
	    total_length, loopstart, filesize, peak, gaindb } | nil  (nil: the file does not exist; one call per file
	    name S_LoadSound tries, standing for FS_LoadFile in S_LoadWavFile / OGG_LoadVorbisFile);
	  backend.FileExists(filename) -> boolean (FS_FileExists for sound files; nil = engine/fs.luau);
	  backend.ChannelStart(index, ch)  -- the sfx pointer of channels[index] was just set (S_PlaySfxOnChannel);
	  backend.ChannelUpdate(index, ch) -- every S_Update, after the respatialisation, for each channel with a
	    loaded sfx: ch.volume[0..7] (C's per-speaker volumes), ch.position (sample frames, double), ch.mixspeed,
	    ch.flags (CHANNELFLAG_PAUSED ...), ch.sfx;
	  backend.ChannelStop(index, ended) -- the channel's sfx is cleared; ended = the mixer reached the end of a
	    non-looping sound (the audio already mixed still plays out in C);
	  backend.Frame(info) -- once per S_Update: { time = realtime, speed = output rate, blockframes, lead = seconds
	    the mixer is ahead of real time, blocked = snd_blocked > 0, listener_origin, speakers = snd_speakerlayout
	    channels }.
	A channel_t is { sfx, basevolume, flags, entnum, entchannel, origin, distfade, prologic_invert, basespeed,
	mixspeed, volume = {[0..7]}, position, serial } (serial: port addition, counts S_PlaySfxOnChannel uses of the
	slot). channels / listener matrices are 0-based like C. sfx_t is { name, next, memsize, format = { speed, width,
	channels }, flags, loopstart, total_length, fetcher (true when loaded, nil = NULL), volume_mult, volume_peak,
	info (the backend's record) }. known_sfx is C's linked list (sfx.next); snd_main.sfxhash is a name index for
	S_FindName's search (same result as the strcmp walk: names are unique in the list).
	cvars: snd_main.cv.<C variable name>, new records at every S_Init (before it: unregistered zeroed cvar_t, as
	C's statics; a host reset without S_Init brings the zeroed state back, see valid()).
	NOT YET PORTED (logged once when reached): the PVS occlusion test needs the world model's brush.PointInLeaf
	(model_brush.c Mod_BSP_PointInLeaf is not ported: listener_pvs stays NULL, as C's S_Update leaves it when the
	model has no PointInLeaf); video capture sound (cls.capturevideo.soundrate is 0 here).
]]
local client = require("./client")
local cmd = require("./cmd")
local console = require("./console")
local cvar = require("./cvar")
local f32 = require("./_port/f32")
local libc = require("./_port/libc")
local libm = require("./_port/libm")
local mathlib = require("./mathlib")
local matrixlib = require("./matrixlib")

local snd_main = {}

local R = f32.round
local toint = libc.toint
local band, bor, bnot = bit32.band, bit32.bor, bit32.bnot
local Con_Printf, Con_Print, Con_DPrintf, Con_DPrint =
	console.Con_Printf, console.Con_Print, console.Con_DPrintf, console.Con_DPrint

local warned: { [string]: boolean } = {}
local function notPorted(what: string)
	if not warned[what] then
		warned[what] = true
		print("NOT YET PORTED: " .. what)
	end
end

-- modules that require this one, or would be a load cycle, resolved on first use
local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end

-- quakedef.h (not DP_SMALLMEMORY) / bspfile.h / sound.h / snd_main.h
local MAX_QPATH = 128
local MAX_EDICTS = 32768
local MAX_SOUNDS = 4096
local NUM_AMBIENTS = 4
local MAX_DYNAMIC_CHANNELS = 512
local MAX_CHANNELS = 8192 + 4
local PAINTBUFFER_SIZE = 2048
local S_FETCHBUFFERSIZE = 4096 -- snd_mix.c S_MixToBuffer
local SND_LISTENERS = 8
local SND_MIN_SPEED, SND_MAX_SPEED = 8000, 192000
local SND_MIN_WIDTH, SND_MAX_WIDTH = 1, 2
local SND_MIN_CHANNELS, SND_MAX_CHANNELS = 1, 8
local SND_CHANNELLAYOUT_AUTO, SND_CHANNELLAYOUT_STANDARD, SND_CHANNELLAYOUT_ALSA = 0, 1, 2
local SFXFLAG_FILEMISSING, SFXFLAG_LEVELSOUND, SFXFLAG_STREAMED, SFXFLAG_MENUSOUND = 1, 2, 4, 8
local CHANNELFLAG_NONE, CHANNELFLAG_FORCELOOP, CHANNELFLAG_LOCALSOUND = 0, 2, 4
local CHANNELFLAG_PAUSED, CHANNELFLAG_FULLVOLUME = 8, 16
local CHAN_MIN_SINGLE, CHAN_MAX_SINGLE = 1, 127
local PROTOCOL_QUAKE, PROTOCOL_QUAKEWORLD = 10, 11 -- engine/common.luau common.PROTOCOL
-- sizeof on the LP64 release build (Linux x86_64): sfx_t, ogg_stream_persfx_t, ogg_stream_perchannel_t
local SIZEOF_SFX_T = 192
local SIZEOF_OGG_PERSFX = 16
local SIZEOF_OGG_PERCHANNEL = 66520
local M_PI = 3.14159265358979323846
local SQRT_HALF = math.sqrt(0.5)

snd_main.MAX_CHANNELS = MAX_CHANNELS
snd_main.MAX_DYNAMIC_CHANNELS = MAX_DYNAMIC_CHANNELS
snd_main.NUM_AMBIENTS = NUM_AMBIENTS
snd_main.CHANNELFLAG_FORCELOOP = CHANNELFLAG_FORCELOOP
snd_main.CHANNELFLAG_LOCALSOUND = CHANNELFLAG_LOCALSOUND
snd_main.CHANNELFLAG_PAUSED = CHANNELFLAG_PAUSED
snd_main.CHANNELFLAG_FULLVOLUME = CHANNELFLAG_FULLVOLUME
snd_main.SFXFLAG_LEVELSOUND = SFXFLAG_LEVELSOUND
snd_main.SFXFLAG_MENUSOUND = SFXFLAG_MENUSOUND
snd_main.SFXFLAG_STREAMED = SFXFLAG_STREAMED

-- the backend (see the header); nil members are skipped
snd_main.backend = {} :: any

local function listener(c: number, yaw: number, ds: number, db: number, amb: number): any
	return { channel_unswapped = c, yawangle = R(yaw), dotscale = R(ds), dotbias = R(db), ambientvolume = R(amb) }
end
-- a 0-based C array from a list
local function arr0(list: { any }): { [number]: any }
	local r = {}
	for i, v in list do
		r[i - 1] = v
	end
	return r
end

local function L0(): any
	return listener(0, 0, 0, 0, 0)
end

-- data: snd_main.c snd_speakerlayouts L49-120 @xonotic-v0.8.6 (listeners 0-based)
local snd_speakerlayouts = {
	{
		name = "surround71",
		channels = 8,
		listeners = arr0({
			listener(0, 45, 0.2, 0.2, 0.5), -- front left
			listener(1, 315, 0.2, 0.2, 0.5), -- front right
			listener(2, 135, 0.2, 0.2, 0.5), -- rear left
			listener(3, 225, 0.2, 0.2, 0.5), -- rear right
			listener(4, 0, 0.2, 0.2, 0.5), -- front center
			listener(5, 0, 0, 0, 0), -- lfe
			listener(6, 90, 0.2, 0.2, 0.5), -- side left
			listener(7, 180, 0.2, 0.2, 0.5), -- side right
		}),
	},
	{
		name = "surround51",
		channels = 6,
		listeners = arr0({
			listener(0, 45, 0.2, 0.2, 0.5),
			listener(1, 315, 0.2, 0.2, 0.5),
			listener(2, 135, 0.2, 0.2, 0.5),
			listener(3, 225, 0.2, 0.2, 0.5),
			listener(4, 0, 0.2, 0.2, 0.5),
			listener(5, 0, 0, 0, 0),
			L0(),
			L0(),
		}),
	},
	{
		name = "surround40",
		channels = 4,
		listeners = arr0({
			listener(0, 45, 0.3, 0.3, 0.8),
			listener(1, 315, 0.3, 0.3, 0.8),
			listener(2, 135, 0.3, 0.3, 0.8),
			listener(3, 225, 0.3, 0.3, 0.8),
			L0(),
			L0(),
			L0(),
			L0(),
		}),
	},
	{
		name = "stereo",
		channels = 2,
		listeners = arr0({
			listener(0, 90, 0.5, 0.5, 1), -- side left
			listener(1, 270, 0.5, 0.5, 1), -- side right
			L0(),
			L0(),
			L0(),
			L0(),
			L0(),
			L0(),
		}),
	},
	{
		name = "mono",
		channels = 1,
		listeners = arr0({ listener(0, 0, 0, 1, 1), L0(), L0(), L0(), L0(), L0(), L0(), L0() }),
	},
}
local SND_SPEAKERLAYOUTS = #snd_speakerlayouts

local function copylayout(l: any): any
	local ls = {}
	for i = 0, SND_LISTENERS - 1 do
		local s = l.listeners[i]
		ls[i] = {
			channel_unswapped = s.channel_unswapped,
			yawangle = s.yawangle,
			dotscale = s.dotscale,
			dotbias = s.dotbias,
			ambientvolume = s.ambientvolume,
		}
	end
	return { name = l.name, channels = l.channels, listeners = ls }
end

--[[ cvars (C variable name, flags, name, default, description), in the C file's order ]]
local CVAR_SAVE, CVAR_READONLY = cvar.CVAR_SAVE, cvar.CVAR_READONLY
-- data: snd_main.c cvar_t L164-253 @xonotic-v0.8.6
local CVARS: { { any } } = {
	{
		"bgmvolume",
		CVAR_SAVE,
		"bgmvolume",
		"1",
		"volume of background music (such as CD music or replacement files such as sound/cdtracks/track002.ogg)",
	},
	{ "mastervolume", CVAR_SAVE, "mastervolume", "0.7", "master volume" },
	{ "volume", CVAR_SAVE, "volume", "0.7", "volume of sound effects" },
	{ "snd_initialized", CVAR_READONLY, "snd_initialized", "0", "indicates the sound subsystem is active" },
	{
		"snd_staticvolume",
		CVAR_SAVE,
		"snd_staticvolume",
		"1",
		"volume of ambient sound effects (such as swampy sounds at the start of e1m2)",
	},
	{
		"snd_soundradius",
		CVAR_SAVE,
		"snd_soundradius",
		"1200",
		"radius of weapon sounds and other standard sound effects (monster idle noises are half this radius and flickering light noises are one third of this radius)",
	},
	{
		"snd_attenuation_exponent",
		CVAR_SAVE,
		"snd_attenuation_exponent",
		"1",
		"Exponent of (1-radius) in sound attenuation formula",
	},
	{
		"snd_attenuation_decibel",
		CVAR_SAVE,
		"snd_attenuation_decibel",
		"0",
		"Decibel sound attenuation per sound radius distance",
	},
	{
		"snd_spatialization_min_radius",
		CVAR_SAVE,
		"snd_spatialization_min_radius",
		"10000",
		"use minimum spatialization above to this radius",
	},
	{
		"snd_spatialization_max_radius",
		CVAR_SAVE,
		"snd_spatialization_max_radius",
		"100",
		"use maximum spatialization below this radius",
	},
	{ "snd_spatialization_min", CVAR_SAVE, "snd_spatialization_min", "0.70", "minimum spatializazion of sounds" },
	{ "snd_spatialization_max", CVAR_SAVE, "snd_spatialization_max", "0.95", "maximum spatialization of sounds" },
	{
		"snd_spatialization_power",
		CVAR_SAVE,
		"snd_spatialization_power",
		"0",
		"exponent of the spatialization falloff curve (0: logarithmic)",
	},
	{
		"snd_spatialization_control",
		CVAR_SAVE,
		"snd_spatialization_control",
		"0",
		"enable spatialization control (headphone friendly mode)",
	},
	{
		"snd_spatialization_prologic",
		CVAR_SAVE,
		"snd_spatialization_prologic",
		"0",
		"use dolby prologic (I, II or IIx) encoding (snd_channels must be 2)",
	},
	{
		"snd_spatialization_prologic_frontangle",
		CVAR_SAVE,
		"snd_spatialization_prologic_frontangle",
		"30",
		"the angle between the front speakers and the center speaker",
	},
	{
		"snd_spatialization_occlusion",
		CVAR_SAVE,
		"snd_spatialization_occlusion",
		"1",
		"enable occlusion testing on spatialized sounds, which simply quiets sounds that are blocked by the world; 1 enables PVS method, 2 enables LineOfSight method, 3 enables both",
	},
	{ "_snd_mixahead", CVAR_SAVE, "_snd_mixahead", "0.15", "how much sound to mix ahead of time" },
	{
		"snd_streaming",
		CVAR_SAVE,
		"snd_streaming",
		"1",
		"enables keeping compressed ogg sound files compressed, decompressing them only as needed, otherwise they will be decompressed completely at load (may use a lot of memory); when set to 2, streaming is performed even if this would waste memory",
	},
	{
		"snd_streaming_length",
		CVAR_SAVE,
		"snd_streaming_length",
		"1",
		"decompress sounds completely if they are less than this play time when snd_streaming is 1",
	},
	{
		"snd_swapstereo",
		CVAR_SAVE,
		"snd_swapstereo",
		"0",
		"swaps left/right speakers for old ISA soundblaster cards",
	},
	{
		"snd_channellayout",
		0,
		"snd_channellayout",
		"0",
		"channel layout. Can be 0 (auto - snd_restart needed), 1 (standard layout), or 2 (ALSA layout)",
	},
	{
		"snd_mutewhenidle",
		CVAR_SAVE,
		"snd_mutewhenidle",
		"1",
		"whether to disable sound output when game window is inactive",
	},
	{ "snd_maxchannelvolume", CVAR_SAVE, "snd_maxchannelvolume", "10", "maximum volume of a single sound" },
	{
		"snd_softclip",
		CVAR_SAVE,
		"snd_softclip",
		"0",
		"Use soft-clipping. Soft-clipping can make the sound more smooth if very high volume levels are used. Enable this option if the dynamic range of the loudspeakers is very low. WARNING: This feature creates distortion and should be considered a last resort.",
	},
}
do
	local function chan(kind: string, i: number, desc: string)
		table.insert(CVARS, {
			"snd_" .. kind .. "channel" .. i .. "volume",
			CVAR_SAVE,
			"snd_" .. kind .. "channel" .. i .. "volume",
			"1",
			desc,
		})
	end
	local nth = { "1st", "2nd", "3rd", "4th", "5th", "6th", "7th" }
	local function group(kind: string, what: string, deprecated: boolean)
		local tail = if deprecated then " (DEPRECATED)" else ""
		chan(kind, 0, "volume multiplier of the auto-allocate entity channel" .. what .. tail)
		for i = 1, 7 do
			chan(kind, i, "volume multiplier of the " .. nth[i] .. " entity channel" .. what .. tail)
		end
	end
	group("ent", " of regular entities", true)
	group("player", " of player entities", true)
	group("world", " of the world entity", true)
	-- (the csqc descriptions read "... channel CSQC entities" for channel 0 and "... channel of CSQC entities")
	chan("csqc", 0, "volume multiplier of the auto-allocate entity channel CSQC entities (DEPRECATED)")
	for i = 1, 7 do
		chan("csqc", i, "volume multiplier of the " .. nth[i] .. " entity channel of CSQC entities (DEPRECATED)")
	end
	group("", "", false)
end
for _, d in
	{
		{ "nosound", 0, "nosound", "0", "disables sound" },
		{ "snd_precache", 0, "snd_precache", "1", "loads sounds before they are used" },
		{ "ambient_level", 0, "ambient_level", "0.3", "volume of environment noises (water and wind)" },
		{
			"ambient_fade",
			0,
			"ambient_fade",
			"100",
			"rate of volume fading when moving from one environment to another",
		},
		{
			"snd_noextraupdate",
			0,
			"snd_noextraupdate",
			"0",
			"disables extra sound mixer calls that are meant to reduce the chance of sound breakup at very low framerates",
		},
		{ "snd_show", 0, "snd_show", "0", "shows some statistics about sound mixing" },
		{ "snd_speed", CVAR_SAVE, "snd_speed", "48000", "sound output frequency, in hertz" },
		{ "snd_width", CVAR_SAVE, "snd_width", "2", "sound output precision, in bytes (1 and 2 supported)" },
		{
			"snd_channels",
			CVAR_SAVE,
			"snd_channels",
			"2",
			"number of channels for the sound output (2 for stereo; up to 8 supported for 3D sound)",
		},
		{
			"snd_startloopingsounds",
			0,
			"snd_startloopingsounds",
			"1",
			"whether to start sounds that would loop (you want this to be 1); existing sounds are not affected",
		},
		{
			"snd_startnonloopingsounds",
			0,
			"snd_startnonloopingsounds",
			"1",
			"whether to start sounds that would not loop (you want this to be 1); existing sounds are not affected",
		},
		{
			"snd_identicalsoundrandomization_time",
			0,
			"snd_identicalsoundrandomization_time",
			"0.1",
			"how much seconds to randomly skip (positive) or delay (negative) sounds when multiple identical sounds are started on the same frame",
		},
		{
			"snd_identicalsoundrandomization_tics",
			0,
			"snd_identicalsoundrandomization_tics",
			"0",
			"if nonzero, how many tics to limit sound randomization as defined by snd_identicalsoundrandomization_time",
		},
	} :: { { any } }
do
	table.insert(CVARS, d)
end

local cv: { [string]: cvar.Cvar } = {}
local function newcvars()
	cv = {}
	for _, d in CVARS do
		cv[d[1]] = cvar.static(d[2], d[3], d[4], d[5])
	end
	snd_main.cv = cv
end
snd_main.cv = cv

-- a C cvar_t of another file: the registered one, else the zeroed static (value 0)
local function CVopt(name: string): any
	local c = cvar.Cvar_FindVar(name)
	if c then
		return c
	end
	return { value = 0, integer = 0, string = { str = "" } }
end

--[[ the file's globals ]]
local function newchannel(): any
	return {
		sfx = nil,
		basevolume = 0,
		flags = 0,
		entnum = 0,
		entchannel = 0,
		origin = { 0, 0, 0 },
		distfade = 0,
		fetcher_data = nil,
		prologic_invert = 0,
		basespeed = 0,
		mixspeed = 0,
		volume = arr0({ 0, 0, 0, 0, 0, 0, 0, 0 }),
		position = 0,
		serial = 0,
	}
end
-- memset(ch, 0, sizeof(*ch)) (serial is kept: it counts the uses of the slot)
local function clearchannel(ch: any)
	ch.sfx = nil
	ch.basevolume = 0
	ch.flags = 0
	ch.entnum = 0
	ch.entchannel = 0
	ch.origin[1], ch.origin[2], ch.origin[3] = 0, 0, 0
	ch.distfade = 0
	ch.fetcher_data = nil
	ch.prologic_invert = 0
	ch.basespeed = 0
	ch.mixspeed = 0
	for i = 0, SND_LISTENERS - 1 do
		ch.volume[i] = 0
	end
	ch.position = 0
end

local st: any = {}
local channels: { [number]: any } = {}

local function resetstate()
	st = {
		snd_speakerlayout = copylayout(snd_speakerlayouts[SND_SPEAKERLAYOUTS]),
		total_channels = 0,
		snd_renderbuffer = nil,
		soundtime = 0,
		oldpaintedtime = 0,
		extrasoundtime = 0,
		snd_starttime = 0.0,
		snd_threaded = false,
		snd_usethreadedmixing = false,
		listener_origin = { 0, 0, 0 },
		listener_basematrix = matrixlib.new(),
		listener_pvs = nil,
		listener_pvsbytes = 0,
		listener_matrix = {},
		known_sfx = nil,
		sound_spatialized = false,
		simsound = false,
		recording_sound = false,
		snd_blocked = 0,
		current_swapstereo = false,
		current_channellayout = SND_CHANNELLAYOUT_AUTO,
		current_channellayout_used = SND_CHANNELLAYOUT_AUTO,
		spatialpower = 0,
		spatialmin = 0,
		spatialdiff = 0,
		spatialoffset = 0,
		spatialfactor = 0,
		spatialmethod = 0,
		ambient_sfxs = { [0] = nil, [1] = nil } :: any,
		prev_render_format = { speed = 0, width = 0, channels = 0 },
		soundtimehack = -1, -- S_PaintAndSubmit's statics
		oldsoundtime = 0,
		-- snd_sdl.c
		sdlaudiotime = 0,
		audio_device = 0,
		-- port: the simulated device clock (callbacks run so far, block size in sample frames)
		device_callbacks = 0,
		device_blockframes = 0,
		-- host.c Host_StartVideo's vid_opened (the sound part: S_Startup, CDAudio_Startup)
		vid_opened = false,
		soundstats = { totalsounds = 0, mixedsounds = 0, latency_milliseconds = 0 },
	}
	for j = 0, SND_LISTENERS - 1 do
		st.listener_matrix[j] = matrixlib.new()
	end
	snd_main.sfxhash = {} :: { [string]: any }
	channels = {}
	for i = 0, MAX_CHANNELS - 1 do
		channels[i] = newchannel()
	end
	snd_main.channels = channels
	snd_main.st = st
end

-- changevolume_sfx (snd_main.c L978): sfx_t changevolume_sfx = {""};
local function newsfx(name: string): any
	return {
		name = name,
		next = nil,
		memsize = 0,
		format = { speed = 0, width = 0, channels = 0 },
		flags = 0,
		loopstart = 0,
		total_length = 0,
		fetcher = nil,
		fetcher_data = nil,
		volume_mult = 0,
		volume_peak = 0,
		info = nil,
	}
end
local changevolume_sfx = newsfx("")
snd_main.changevolume_sfx = changevolume_sfx

-- the cvars this module registered are the host's (Host_Init_Dedicated resets the cvar list): else back to the
-- zeroed statics and the startup state (a host without S_Init, as a process whose S_Init never ran)
local function valid(): boolean
	local c = cvar.Cvar_FindVar("snd_initialized")
	if c ~= nil and c == cv.snd_initialized then
		return true
	end
	if cv.snd_initialized == nil or cv.snd_initialized.integer ~= 0 or st.snd_renderbuffer ~= nil then
		newcvars()
		resetstate()
	end
	return false
end

newcvars()
resetstate()

local function realtime(): number
	return lazy("prvm_edict").realtime or 0
end

--[[ snd_sdl.c: the SDL2 device of the release ]]

-- CeilPowerOf2 (mathlib.c)
local function CeilPowerOf2(value: number): number
	local p = 1
	while p < value do
		p = p * 2
	end
	return p
end

-- port: snd_mem.c Snd_CreateRingBuffer L37-71 @xonotic-v0.8.6 (no sample memory: only the frame bookkeeping)
function snd_main.Snd_CreateRingBuffer(format: any, sampleframes: number, buffer: any): any
	local ringbuffer
	-- If the caller provides a buffer, it must give us its size
	if sampleframes == 0 and buffer ~= nil then
		return nil
	end
	ringbuffer = {
		format = { speed = format.speed, width = format.width, channels = format.channels },
		maxframes = 0,
		startframe = 0,
		endframe = 0,
	}
	if buffer == nil then
		local maxframes
		if sampleframes == 0 then
			maxframes = (format.speed + 1) // 2 -- Make the sound buffer large enough for containing 0.5 sec of sound
		else
			maxframes = sampleframes
		end
		ringbuffer.maxframes = maxframes
	else
		ringbuffer.maxframes = sampleframes
	end
	return ringbuffer
end

-- port: snd_sdl.c SndSys_Init L105-180 @xonotic-v0.8.6 (the device accepts the requested format: Roblox mixes)
local function SndSys_Init(requested: any, _suggested: any): boolean
	local buffersize
	st.snd_threaded = false
	Con_DPrint("SndSys_Init: using the SDL module\n")
	buffersize = math.ceil(requested.speed / 25.0) -- 2048 bytes on 24kHz to 48kHz
	-- wantspec.samples = CeilPowerOf2(buffersize); (obtainspec assumed equal)
	st.device_blockframes = CeilPowerOf2(buffersize)
	st.audio_device = 1
	st.snd_threaded = true
	st.snd_renderbuffer = snd_main.Snd_CreateRingBuffer(requested, 0, nil)
	if cv.snd_channellayout.integer == SND_CHANNELLAYOUT_AUTO then
		cvar.Cvar_SetValueQuick(cv.snd_channellayout, SND_CHANNELLAYOUT_STANDARD)
	end
	st.sdlaudiotime = 0
	-- SDL_PauseAudioDevice(audio_device, 0): the device clock starts (the first callback runs at once)
	st.device_callbacks = 0
	st.device_starttime = realtime()
	return true
end

-- port: snd_sdl.c SndSys_Shutdown L190-202 @xonotic-v0.8.6
local function SndSys_Shutdown()
	if st.audio_device > 0 then
		st.audio_device = 0
	end
	if st.snd_renderbuffer ~= nil then
		st.snd_renderbuffer = nil
	end
end

local S_MixToBuffer: (number) -> ()

-- port: snd_sdl.c Buffer_Callback L32-94 @xonotic-v0.8.6 (len in sample frames; no sample data)
local function Buffer_Callback(RequestedFrames: number)
	local rb = st.snd_renderbuffer
	local MaxFrames, FrameCount
	-- (SndSys_LockRenderBuffer always succeeds)
	if st.snd_usethreadedmixing then
		S_MixToBuffer(RequestedFrames)
		return
	end
	-- Transfert up to a chunk of samples from snd_renderbuffer to stream
	MaxFrames = rb.endframe - rb.startframe
	if MaxFrames > RequestedFrames then
		FrameCount = RequestedFrames
	else
		FrameCount = MaxFrames
	end
	rb.startframe += FrameCount
	st.sdlaudiotime += RequestedFrames
end

-- port: snd_sdl.c SndSys_GetSoundTime L225-228 @xonotic-v0.8.6
local function SndSys_GetSoundTime(): number
	return st.sdlaudiotime
end

-- the audio thread (port): runs the device callbacks due by now (see the header)
local function SndSys_RunDevice()
	local rb = st.snd_renderbuffer
	if rb == nil or st.simsound or st.audio_device == 0 then
		return
	end
	local block = st.device_blockframes
	local due = math.floor((realtime() - st.device_starttime) * rb.format.speed / block) + 1
	if due - st.device_callbacks > 100000 then
		st.device_callbacks = due - 100000
	end
	while st.device_callbacks < due do
		st.device_callbacks += 1
		Buffer_Callback(block)
		if st.snd_renderbuffer == nil then
			return
		end
	end
end
snd_main.SndSys_RunDevice = SndSys_RunDevice

--[[ snd_main.c ]]

-- port: snd_main.c S_Play_Common L266-300 @xonotic-v0.8.6
local function S_Play_Common(fvol: number, attenuation: number)
	local i, ch_ind
	local name
	local sfx

	i = 1
	while i < cmd.Cmd_Argc() do
		-- Get the name, and appends ".wav" as an extension if there's none
		name = string.sub(cmd.Cmd_Argv(i), 1, MAX_QPATH - 1)
		if not string.find(name, ".", 1, true) then
			name = string.sub(name .. ".wav", 1, MAX_QPATH - 1)
		end
		i += 1

		-- If we need to get the volume from the command line
		if fvol == R(-1.0) then
			fvol = R(libc.atof(cmd.Cmd_Argv(i)))
			i += 1
		end

		sfx = snd_main.S_PrecacheSound(name, true, true)
		if sfx then
			ch_ind = snd_main.S_StartSound(-1, 0, sfx, st.listener_origin, fvol, attenuation)

			-- Free the sfx if the file didn't exist
			if not sfx.fetcher then
				snd_main.S_FreeSfx(sfx, false)
			elseif ch_ind >= 0 then -- (C writes channels[-1] when no channel was free: out of bounds, skipped)
				channels[ch_ind].flags = bor(channels[ch_ind].flags, CHANNELFLAG_LOCALSOUND)
			end
		end
	end
end

-- port: snd_main.c S_Play_f L302-305 @xonotic-v0.8.6
local function S_Play_f()
	S_Play_Common(1.0, 1.0)
end

-- port: snd_main.c S_Play2_f L307-310 @xonotic-v0.8.6
local function S_Play2_f()
	S_Play_Common(1.0, 0.0)
end

-- port: snd_main.c S_PlayVol_f L312-315 @xonotic-v0.8.6
local function S_PlayVol_f()
	S_Play_Common(-1.0, 0.0)
end

-- port: snd_main.c S_SoundList_f L317-346 @xonotic-v0.8.6
local function S_SoundList_f()
	local i
	local sfx
	local total

	total = 0
	sfx = st.known_sfx
	i = 0
	while sfx ~= nil do
		if sfx.fetcher ~= nil then
			local size
			size = sfx.memsize
			Con_Printf(
				"%c%c%c(%5iHz %2db %6s) %8i : %s\n",
				string.byte(if sfx.loopstart < sfx.total_length then "L" else " "),
				string.byte(if band(sfx.flags, SFXFLAG_STREAMED) ~= 0 then "S" else " "),
				string.byte(if band(sfx.flags, SFXFLAG_MENUSOUND) ~= 0 then "P" else " "),
				sfx.format.speed,
				sfx.format.width * 8,
				if sfx.format.channels == 1 then "mono" else "stereo",
				size,
				sfx.name
			)
			total += size
		else
			Con_Printf("    (  unknown  ) unloaded : %s\n", sfx.name)
		end
		sfx = sfx.next
		i += 1
	end
	Con_Printf("Total resident: %i\n", total)
end
snd_main.S_SoundList_f = S_SoundList_f

-- port: snd_main.c S_SoundInfo_f L349-362 @xonotic-v0.8.6
local function S_SoundInfo_f()
	local rb = st.snd_renderbuffer
	if rb == nil then
		Con_Print("sound system not started\n")
		return
	end
	Con_Printf("%5d speakers\n", rb.format.channels)
	Con_Printf("%5d frames\n", rb.maxframes)
	Con_Printf("%5d samplebits\n", rb.format.width * 8)
	Con_Printf("%5d speed\n", rb.format.speed)
	Con_Printf("%5u total_channels\n", st.total_channels)
end
snd_main.S_SoundInfo_f = S_SoundInfo_f

-- port: snd_main.c S_GetSoundRate L365-368 @xonotic-v0.8.6
function snd_main.S_GetSoundRate(): number
	return if st.snd_renderbuffer then st.snd_renderbuffer.format.speed else 0
end

-- port: snd_main.c S_GetSoundChannels L370-373 @xonotic-v0.8.6
function snd_main.S_GetSoundChannels(): number
	return if st.snd_renderbuffer then st.snd_renderbuffer.format.channels else 0
end

-- (snd_main.h has no S_GetSoundWidth; the output width for the backend)
function snd_main.S_GetSoundWidth(): number
	return if st.snd_renderbuffer then st.snd_renderbuffer.format.width else 0
end

-- port: snd_main.c S_ChooseCheaperFormat L376-444 @xonotic-v0.8.6
local function S_ChooseCheaperFormat(
	format: any,
	fixed_speed: boolean,
	fixed_width: boolean,
	fixed_channels: boolean
): boolean
	local thresholds = arr0({
		{ speed = SND_MIN_SPEED, width = SND_MIN_WIDTH, channels = SND_MIN_CHANNELS },
		{ speed = 11025, width = 1, channels = 2 },
		{ speed = 22050, width = 2, channels = 2 },
		{ speed = 44100, width = 2, channels = 2 },
		{ speed = 48000, width = 2, channels = 6 },
		{ speed = 96000, width = 2, channels = 6 },
		{ speed = SND_MAX_SPEED, width = SND_MAX_WIDTH, channels = SND_MAX_CHANNELS },
	}) :: { [number]: any }
	local nb_thresholds = 7
	local level: { [string]: number } = {}

	-- If we have reached the minimum values, there's nothing more we can do
	if
		(format.speed == thresholds[0].speed or fixed_speed)
		and (format.width == thresholds[0].width or fixed_width)
		and (format.channels == thresholds[0].channels or fixed_channels)
	then
		return false
	end

	-- Check the min and max values
	for _, param in { "speed", "width", "channels" } do
		if format[param] < thresholds[0][param] then
			format[param] = thresholds[0][param]
			return true
		end
		if format[param] > thresholds[nb_thresholds - 1][param] then
			format[param] = thresholds[nb_thresholds - 1][param]
			return true
		end
	end

	-- Find the level of each parameter
	for _, param in { "speed", "width", "channels" } do
		local l = 0
		while l < nb_thresholds - 1 do
			if format[param] <= thresholds[l][param] then
				break
			end
			l += 1
		end
		level[param] = l
	end

	-- Decrease the parameter with the highest level to the previous level
	if level.channels >= level.speed and level.channels >= level.width and not fixed_channels then
		format.channels = thresholds[level.channels - 1].channels
		return true
	end
	if level.speed >= level.width and not fixed_speed then
		format.speed = thresholds[level.speed - 1].speed
		return true
	end

	format.width = thresholds[level.width - 1].width
	return true
end

local function boolxor(a: number, b: number): boolean
	return (a == 0) ~= (b == 0)
end

-- port: snd_main.c S_SetChannelLayout L449-527 @xonotic-v0.8.6
local function S_SetChannelLayout()
	local i
	local listeners
	local layout
	local rb = st.snd_renderbuffer

	i = 0
	while i < SND_SPEAKERLAYOUTS do
		if snd_speakerlayouts[i + 1].channels == rb.format.channels then
			break
		end
		i += 1
	end
	if i >= SND_SPEAKERLAYOUTS then
		Con_Printf(
			"S_SetChannelLayout: can't find the speaker layout for %u channels. Defaulting to mono output\n",
			rb.format.channels
		)
		i = SND_SPEAKERLAYOUTS - 1
	end

	st.snd_speakerlayout = copylayout(snd_speakerlayouts[i + 1])
	listeners = st.snd_speakerlayout.listeners
	local function swap(a: number, b: number)
		listeners[a], listeners[b] = listeners[b], listeners[a]
	end

	-- Swap the left and right channels if snd_swapstereo is set
	if boolxor(cv.snd_swapstereo.integer, CVopt("v_flipped").integer) then
		local n = st.snd_speakerlayout.channels
		if n == 8 then
			swap(6, 7)
		end
		if n == 8 or n == 4 or n == 6 then
			swap(2, 3)
		end
		if n == 8 or n == 4 or n == 6 or n == 2 then
			swap(0, 1)
		end
	end

	-- Sanity check
	if
		cv.snd_channellayout.integer < SND_CHANNELLAYOUT_AUTO
		or cv.snd_channellayout.integer > SND_CHANNELLAYOUT_ALSA
	then
		cvar.Cvar_SetValueQuick(cv.snd_channellayout, SND_CHANNELLAYOUT_STANDARD)
	end

	if cv.snd_channellayout.integer == SND_CHANNELLAYOUT_AUTO then
		-- If we're in the sound engine initialization
		if st.current_channellayout_used == SND_CHANNELLAYOUT_AUTO then
			layout = SND_CHANNELLAYOUT_STANDARD
			cvar.Cvar_SetValueQuick(cv.snd_channellayout, layout)
		else
			layout = st.current_channellayout_used
		end
	else
		layout = cv.snd_channellayout.integer
	end

	-- Convert our layout (= ALSA) to the standard layout if necessary
	if st.snd_speakerlayout.channels == 6 or st.snd_speakerlayout.channels == 8 then
		if layout == SND_CHANNELLAYOUT_STANDARD then
			swap(2, 4)
			swap(3, 5)
		end
		Con_Printf(
			"S_SetChannelLayout: using %s speaker layout for 3D sound\n",
			if layout == SND_CHANNELLAYOUT_ALSA then "ALSA" else "standard"
		)
	end

	st.current_swapstereo = boolxor(cv.snd_swapstereo.integer, CVopt("v_flipped").integer)
	st.current_channellayout = cv.snd_channellayout.integer
	st.current_channellayout_used = layout
end

-- COM_CheckParm (common.c) over the command line
local function COM_CheckParm(parm: string): number
	local argv = cmd.com_argv
	for i = 2, #argv do
		if argv[i] == parm then
			return i - 1
		end
	end
	return 0
end

-- port: snd_main.c S_Startup L530-760 @xonotic-v0.8.6
-- (getenv QUAKE_SOUND_*: no environment on Roblox, the variables are unset)
function snd_main.S_Startup()
	local fixed_speed, fixed_width, fixed_channels
	local chosen_fmt = { speed = 0, width = 0, channels = 0 }
	local i
	valid()

	if cv.snd_initialized.integer == 0 then
		return
	end

	fixed_speed = false
	fixed_width = false
	fixed_channels = false

	-- Get the starting sound format from the cvars
	chosen_fmt.speed = cv.snd_speed.integer
	chosen_fmt.width = cv.snd_width.integer
	chosen_fmt.channels = cv.snd_channels.integer

	-- Parse the command line to see if the player wants a particular sound format
	if COM_CheckParm("-sndquad") ~= 0 then
		chosen_fmt.channels = 4
		fixed_channels = true
	elseif COM_CheckParm("-sndstereo") ~= 0 then
		chosen_fmt.channels = 2
		fixed_channels = true
	elseif COM_CheckParm("-sndmono") ~= 0 then
		chosen_fmt.channels = 1
		fixed_channels = true
	end
	local argv = cmd.com_argv
	i = COM_CheckParm("-sndspeed")
	if 0 < i and i < #argv - 1 then
		chosen_fmt.speed = libc.atoi(argv[i + 2])
		fixed_speed = true
	end
	i = COM_CheckParm("-sndbits")
	if 0 < i and i < #argv - 1 then
		chosen_fmt.width = libc.atoi(argv[i + 2]) // 8
		fixed_width = true
	end

	-- Sanity checks
	if chosen_fmt.speed < SND_MIN_SPEED then
		chosen_fmt.speed = SND_MIN_SPEED
		fixed_speed = false
	elseif chosen_fmt.speed > SND_MAX_SPEED then
		chosen_fmt.speed = SND_MAX_SPEED
		fixed_speed = false
	end

	if chosen_fmt.width < SND_MIN_WIDTH then
		chosen_fmt.width = SND_MIN_WIDTH
		fixed_width = false
	elseif chosen_fmt.width > SND_MAX_WIDTH then
		chosen_fmt.width = SND_MAX_WIDTH
		fixed_width = false
	end

	if chosen_fmt.channels < SND_MIN_CHANNELS then
		chosen_fmt.channels = SND_MIN_CHANNELS
		fixed_channels = false
	elseif chosen_fmt.channels > SND_MAX_CHANNELS then
		chosen_fmt.channels = SND_MAX_CHANNELS
		fixed_channels = false
	end

	-- create the sound buffer used for sumitting the samples to the plaform-dependent module
	if not st.simsound then
		local suggest_fmt
		local accepted

		accepted = false
		repeat
			Con_Printf(
				"S_Startup: initializing sound output format: %dHz, %d bit, %d channels...\n",
				chosen_fmt.speed,
				chosen_fmt.width * 8,
				chosen_fmt.channels
			)

			suggest_fmt = { speed = 0, width = 0, channels = 0 }
			accepted = SndSys_Init(chosen_fmt, suggest_fmt)

			if not accepted then
				Con_Printf("S_Startup: sound output initialization FAILED\n")

				-- If the module is suggesting another one
				if suggest_fmt.speed ~= 0 then
					chosen_fmt.speed, chosen_fmt.width, chosen_fmt.channels =
						suggest_fmt.speed, suggest_fmt.width, suggest_fmt.channels
					Con_Printf(
						"           Driver has suggested %dHz, %d bit, %d channels. Retrying...\n",
						suggest_fmt.speed,
						suggest_fmt.width * 8,
						suggest_fmt.channels
					)
				-- Else, try to find a less resource-demanding format
				elseif not S_ChooseCheaperFormat(chosen_fmt, fixed_speed, fixed_width, fixed_channels) then
					break
				end
			end
		until accepted

		-- If we haven't found a suitable format
		if not accepted then
			Con_Print("S_Startup: SndSys_Init failed.\n")
			st.sound_spatialized = false
			return
		end
	else
		st.snd_renderbuffer = snd_main.Snd_CreateRingBuffer(chosen_fmt, 0, nil)
		Con_Print("S_Startup: simulating sound output\n")
	end

	local rb = st.snd_renderbuffer
	st.prev_render_format = { speed = rb.format.speed, width = rb.format.width, channels = rb.format.channels }
	Con_Printf(
		"Sound format: %dHz, %d channels, %d bits per sample\n",
		chosen_fmt.speed,
		chosen_fmt.channels,
		chosen_fmt.width * 8
	)

	-- Update the cvars
	if cv.snd_speed.integer ~= chosen_fmt.speed then
		cvar.Cvar_SetValueQuick(cv.snd_speed, chosen_fmt.speed)
	end
	if cv.snd_width.integer ~= chosen_fmt.width then
		cvar.Cvar_SetValueQuick(cv.snd_width, chosen_fmt.width)
	end
	if cv.snd_channels.integer ~= chosen_fmt.channels then
		cvar.Cvar_SetValueQuick(cv.snd_channels, chosen_fmt.channels)
	end

	st.current_channellayout_used = SND_CHANNELLAYOUT_AUTO
	S_SetChannelLayout()

	st.snd_starttime = realtime()

	-- If the sound module has already run, add an extra time to make sure
	-- the sound time doesn't decrease, to not confuse playing SFXs
	if st.oldpaintedtime ~= 0 then
		-- The extra time must be a multiple of the render buffer size
		-- to avoid modifying the current position in the buffer,
		-- some modules write directly to a shared (DMA) buffer
		st.extrasoundtime = st.oldpaintedtime + rb.maxframes - 1
		st.extrasoundtime -= st.extrasoundtime % rb.maxframes
		Con_Printf("S_Startup: extra sound time = %u\n", st.extrasoundtime)

		st.soundtime = st.extrasoundtime
	else
		st.extrasoundtime = 0
	end
	rb.startframe = st.soundtime
	rb.endframe = st.soundtime
	st.recording_sound = false
end

-- port: snd_main.c S_Shutdown L762-779 @xonotic-v0.8.6
function snd_main.S_Shutdown()
	if st.snd_renderbuffer == nil then
		return
	end

	st.oldpaintedtime = st.snd_renderbuffer.endframe

	if st.simsound then
		st.snd_renderbuffer = nil
	else
		SndSys_Shutdown()
	end

	st.sound_spatialized = false
end

-- port: snd_main.c S_Restart_f L781-793 @xonotic-v0.8.6
local function S_Restart_f()
	-- NOTE: we can't free all sounds if we are running a map (this frees sfx_t that are still referenced by precaches)
	-- So, refuse to do this if we are connected.
	if client.cls.state == client.ca_connected then
		Con_Printf("snd_restart would wreak havoc if you do that while connected!\n")
		return
	end

	snd_main.S_Shutdown()
	snd_main.S_Startup()
end

local function RegisterVariable(var: string)
	cvar.Cvar_RegisterVariable(cv[var])
end

local function Host_NoOperation_f() end

--[[
================
S_Init
================
]]
-- port: snd_main.c S_Init L800-919 @xonotic-v0.8.6
function snd_main.S_Init()
	-- (the static cvar_t records and the file's globals of a fresh process: Host_Init_Dedicated reset the cvars)
	newcvars()
	resetstate()

	RegisterVariable("volume")
	RegisterVariable("bgmvolume")
	RegisterVariable("mastervolume")
	RegisterVariable("snd_staticvolume")
	for _, kind in { "ent", "world", "player", "csqc", "" } do
		for i = 0, 7 do
			RegisterVariable("snd_" .. kind .. "channel" .. i .. "volume")
		end
	end

	RegisterVariable("snd_attenuation_exponent")
	RegisterVariable("snd_attenuation_decibel")

	RegisterVariable("snd_spatialization_min_radius")
	RegisterVariable("snd_spatialization_max_radius")
	RegisterVariable("snd_spatialization_min")
	RegisterVariable("snd_spatialization_max")
	RegisterVariable("snd_spatialization_power")
	RegisterVariable("snd_spatialization_control")
	RegisterVariable("snd_spatialization_occlusion")
	RegisterVariable("snd_spatialization_prologic")
	RegisterVariable("snd_spatialization_prologic_frontangle")

	RegisterVariable("snd_speed")
	RegisterVariable("snd_width")
	RegisterVariable("snd_channels")
	RegisterVariable("snd_mutewhenidle")
	RegisterVariable("snd_maxchannelvolume")
	RegisterVariable("snd_softclip")

	RegisterVariable("snd_startloopingsounds")
	RegisterVariable("snd_startnonloopingsounds")

	RegisterVariable("snd_identicalsoundrandomization_time")
	RegisterVariable("snd_identicalsoundrandomization_tics")

	-- COMMANDLINEOPTION: Sound: -nosound disables sound (including CD audio)
	if COM_CheckParm("-nosound") ~= 0 then
		-- dummy out Play and Play2 because mods stuffcmd that
		cmd.Cmd_AddCommand("play", Host_NoOperation_f, "does nothing because -nosound was specified")
		cmd.Cmd_AddCommand("play2", Host_NoOperation_f, "does nothing because -nosound was specified")
		return
	end

	-- COMMANDLINEOPTION: Sound: -simsound runs sound mixing but with no output
	if COM_CheckParm("-simsound") ~= 0 then
		st.simsound = true
	end

	cmd.Cmd_AddCommand("play", S_Play_f, "play a sound at your current location (not heard by anyone else)")
	cmd.Cmd_AddCommand("play2", S_Play2_f, "play a sound globally throughout the level (not heard by anyone else)")
	cmd.Cmd_AddCommand(
		"playvol",
		S_PlayVol_f,
		"play a sound at the specified volume level at your current location (not heard by anyone else)"
	)
	cmd.Cmd_AddCommand("stopsound", function()
		snd_main.S_StopAllSounds()
	end, "silence")
	cmd.Cmd_AddCommand("soundlist", S_SoundList_f, "list loaded sounds")
	cmd.Cmd_AddCommand("soundinfo", S_SoundInfo_f, "print sound system information (such as channels and speed)")
	cmd.Cmd_AddCommand("snd_restart", S_Restart_f, "restart sound system")
	cmd.Cmd_AddCommand("snd_unloadallsounds", function()
		snd_main.S_UnloadAllSounds_f()
	end, "unload all sound files")

	RegisterVariable("nosound")
	RegisterVariable("snd_precache")
	RegisterVariable("snd_initialized")
	RegisterVariable("snd_streaming")
	RegisterVariable("snd_streaming_length")
	RegisterVariable("ambient_level")
	RegisterVariable("ambient_fade")
	RegisterVariable("snd_noextraupdate")
	RegisterVariable("snd_show")
	RegisterVariable("_snd_mixahead")
	RegisterVariable("snd_swapstereo") -- for people with backwards sound wiring
	RegisterVariable("snd_channellayout")
	RegisterVariable("snd_soundradius")

	cvar.Cvar_SetValueQuick(cv.snd_initialized, 1)

	st.known_sfx = nil

	st.total_channels = MAX_DYNAMIC_CHANNELS + NUM_AMBIENTS -- no statics
	for i = 0, MAX_CHANNELS - 1 do
		clearchannel(channels[i])
	end

	-- OGG_OpenLibrary (): the Vorbis headers are read offline (tools/sounds/sound_info.py)
end

--[[
================
S_Terminate

Shutdown and free all resources
================
]]
-- port: snd_main.c S_Terminate L929-940 @xonotic-v0.8.6
function snd_main.S_Terminate()
	snd_main.S_Shutdown()
	-- OGG_CloseLibrary ()

	-- Free all SFXs
	while st.known_sfx ~= nil do
		snd_main.S_FreeSfx(st.known_sfx, true)
	end

	cvar.Cvar_SetValueQuick(cv.snd_initialized, 0)
end

--[[
==================
S_UnloadAllSounds_f
==================
]]
-- port: snd_main.c S_UnloadAllSounds_f L948-970 @xonotic-v0.8.6
function snd_main.S_UnloadAllSounds_f()
	-- NOTE: we can't free all sounds if we are running a map (this frees sfx_t that are still referenced by precaches)
	-- So, refuse to do this if we are connected.
	if client.cls.state == client.ca_connected then
		Con_Printf("snd_unloadallsounds would wreak havoc if you do that while connected!\n")
		return
	end

	-- stop any active sounds
	snd_main.S_StopAllSounds()

	-- because the ambient sounds will be freed, clear the pointers
	for i = 0, 1 do
		st.ambient_sfxs[i] = nil
	end

	-- now free all sounds
	while st.known_sfx ~= nil do
		snd_main.S_FreeSfx(st.known_sfx, true)
	end
end

--[[
==================
S_FindName
==================
]]
-- port: snd_main.c S_FindName L979-1019 @xonotic-v0.8.6
function snd_main.S_FindName(name: string): any
	local sfx

	valid()
	if cv.snd_initialized.integer == 0 then
		return nil
	end

	if name == changevolume_sfx.name then
		return changevolume_sfx
	end

	if #name >= MAX_QPATH then
		Con_Printf("S_FindName: sound name too long (%s)\n", name)
		return nil
	end

	-- Look for this sound in the list of known sfx
	sfx = snd_main.sfxhash[name]
	if sfx then
		return sfx
	end

	-- check for # in the beginning, try lookup by soundindex
	if string.sub(name, 1, 1) == "#" and #name > 1 then
		local soundindex = libc.atoi(string.sub(name, 2))
		if soundindex > 0 and soundindex < MAX_SOUNDS then
			local p = client.cl.sound_precache[soundindex]
			if p and p.name ~= "" then
				return p
			end
		end
	end

	-- Add a sfx_t struct for this sound
	sfx = newsfx(name)
	sfx.memsize = SIZEOF_SFX_T
	sfx.next = st.known_sfx
	st.known_sfx = sfx
	snd_main.sfxhash[name] = sfx

	return sfx
end

--[[
==================
S_FreeSfx
==================
]]
-- port: snd_main.c S_FreeSfx L1027-1072 @xonotic-v0.8.6
function snd_main.S_FreeSfx(sfx: any, force: boolean)
	-- Do not free a precached sound during purge
	if not force and band(sfx.flags, bor(SFXFLAG_LEVELSOUND, SFXFLAG_MENUSOUND)) ~= 0 then
		return
	end

	if CVopt("developer_loading").integer ~= 0 then
		Con_Printf("unloading sound %s\n", sfx.name)
	end

	-- Remove it from the list of known sfx
	if sfx == st.known_sfx then
		st.known_sfx = st.known_sfx.next
	else
		local prev_sfx = st.known_sfx
		while prev_sfx ~= nil do
			if prev_sfx.next == sfx then
				prev_sfx.next = sfx.next
				break
			end
			prev_sfx = prev_sfx.next
		end
		if prev_sfx == nil then
			Con_Printf("S_FreeSfx: Can't find SFX %s in the list!\n", sfx.name)
			return
		end
	end
	if snd_main.sfxhash[sfx.name] == sfx then
		snd_main.sfxhash[sfx.name] = nil
	end

	-- Stop all channels using this sfx
	for i = 0, st.total_channels - 1 do
		if channels[i].sfx == sfx then
			Con_Printf('S_FreeSfx: stopping channel %i for sfx "%s"\n', i, sfx.name)
			snd_main.S_StopChannel(i, true, false)
		end
	end

	-- Free it (the fetcher's freesfx: nothing to free here)
	sfx.fetcher = nil
end

--[[
==================
S_ClearUsed
==================
]]
-- port: snd_main.c S_ClearUsed L1080-1105 @xonotic-v0.8.6
function snd_main.S_ClearUsed()
	local sfx
	local ambient_names = { [0] = "sound/ambience/water1.wav", [1] = "sound/ambience/wind2.wav" }

	-- Start the ambient sounds and make them loop
	for i = 0, 1 do
		-- Precache it if it's not done (and pass false for levelsound because these are permanent)
		if st.ambient_sfxs[i] == nil then
			st.ambient_sfxs[i] = snd_main.S_PrecacheSound(ambient_names[i], false, false)
		end
		if st.ambient_sfxs[i] ~= nil then
			local ch = channels[i]
			local had = ch.sfx
			ch.sfx = st.ambient_sfxs[i]
			ch.sfx.flags = bor(ch.sfx.flags, SFXFLAG_MENUSOUND)
			ch.flags = bor(ch.flags, CHANNELFLAG_FORCELOOP)
			ch.basevolume = 0.0
			ch.basespeed = 1.0
			ch.mixspeed = 1.0
			-- (the channel becomes valid for the mixer: the backend hears of it when the sfx is loaded)
			if had ~= ch.sfx and ch.sfx.fetcher and snd_main.backend.ChannelStart then
				ch.serial += 1
				snd_main.backend.ChannelStart(i, ch)
			end
		end
	end

	-- Clear SFXFLAG_LEVELSOUND flag so that sounds not precached this level will be purged
	sfx = st.known_sfx
	while sfx ~= nil do
		sfx.flags = band(sfx.flags, bnot(SFXFLAG_LEVELSOUND))
		sfx = sfx.next
	end
end

--[[
==================
S_PurgeUnused
==================
]]
-- port: snd_main.c S_PurgeUnused L1112-1124 @xonotic-v0.8.6
function snd_main.S_PurgeUnused()
	local sfx
	local sfxnext

	-- Free all not-precached per-level sfx
	sfx = st.known_sfx
	while sfx do
		sfxnext = sfx.next
		if band(sfx.flags, bor(SFXFLAG_LEVELSOUND, SFXFLAG_MENUSOUND)) == 0 then
			snd_main.S_FreeSfx(sfx, false)
		end
		sfx = sfxnext
	end
end

--[[ snd_wav.c / snd_ogg.c / snd_mem.c: the sfx_t part of the loaders (see the header) ]]

-- port: snd_wav.c S_LoadWavFile L268-348 @xonotic-v0.8.6 (header values from backend.LoadSfx)
local function S_LoadWavFile(filename: string, sfx: any): boolean
	-- Already loaded?
	if sfx.fetcher ~= nil then
		return true
	end

	-- Load the file
	local info = if snd_main.backend.LoadSfx then snd_main.backend.LoadSfx(sfx, filename) else nil
	if not info then
		return false
	end

	-- Don't try to load it if it's not a WAV file
	if info.kind ~= 1 then
		return false
	end

	if CVopt("developer_loading").integer >= 2 then
		Con_Printf('Loading WAV file "%s"\n', filename)
	end

	if info.channels < 1 or info.channels > 2 then -- Stereo sounds are allowed (intended for music)
		Con_Printf("%s has an unsupported number of channels (%i)\n", sfx.name, info.channels)
		return false
	end

	sfx.format.speed = info.speed
	sfx.format.width = info.width
	sfx.format.channels = info.channels
	sfx.fetcher = true
	sfx.info = info
	sfx.total_length = info.total_length
	sfx.memsize += info.filesize
	-- (loopstart: GetWavinfo's -1 -> total_length and the min() are applied by sound_info.py, L340-344)
	sfx.loopstart = info.loopstart
	sfx.loopstart = if sfx.loopstart < sfx.total_length then sfx.loopstart else sfx.total_length
	sfx.flags = band(sfx.flags, bnot(SFXFLAG_STREAMED))

	return true
end

-- exp(x): libm has no exp; pow(e, x) (double, may differ from glibc exp in the last ulp before the float store)
local function cexp(x: number): number
	return libm.pow(2.718281828459045, x)
end

-- port: snd_ogg.c OGG_LoadVorbisFile L603-718 @xonotic-v0.8.6 (header values from backend.LoadSfx)
local function OGG_LoadVorbisFile(filename: string, sfx: any): boolean
	local peak, gaindb

	-- Return if already loaded
	if sfx.fetcher ~= nil then
		return true
	end

	-- Load the file completely
	local info = if snd_main.backend.LoadSfx then snd_main.backend.LoadSfx(sfx, filename) else nil
	if info == nil then
		return false
	end

	if CVopt("developer_loading").integer >= 2 then
		Con_Printf('Loading Ogg Vorbis file "%s"\n', filename)
	end

	-- Open it with the VorbisFile API
	if info.kind ~= 2 then
		Con_Printf('error while opening Ogg Vorbis file "%s"\n', filename)
		return false
	end

	-- Get the stream information
	if info.channels < 1 or info.channels > 2 then
		Con_Printf("%s has an unsupported number of channels (%i)\n", sfx.name, info.channels)
		return false
	end

	sfx.format.speed = info.speed
	sfx.format.channels = info.channels
	sfx.format.width = 2 -- We always work with 16 bits samples

	sfx.total_length = info.pcmtotal

	local streamlen = R(cv.snd_streaming_length.value * sfx.format.speed)
	local lim = if SIZEOF_OGG_PERCHANNEL > streamlen then SIZEOF_OGG_PERCHANNEL else streamlen
	if cv.snd_streaming.integer ~= 0 and (cv.snd_streaming.integer >= 2 or sfx.total_length > lim) then
		-- large sounds use the OGG fetcher to decode the file on demand (but the entire file is held in memory)
		if CVopt("developer_loading").integer >= 2 then
			Con_Printf('Ogg sound file "%s" will be streamed\n', filename)
		end
		sfx.memsize += SIZEOF_OGG_PERSFX
		sfx.memsize += info.filesize
		sfx.fetcher = true
		sfx.flags = bor(sfx.flags, SFXFLAG_STREAMED)
	else
		-- small sounds are entirely loaded and use the PCM fetcher
		if CVopt("developer_loading").integer >= 2 then
			Con_Printf('Ogg sound file "%s" will be cached\n', filename)
		end
		local len = sfx.total_length * sfx.format.channels * sfx.format.width
		sfx.flags = band(sfx.flags, bnot(SFXFLAG_STREAMED))
		sfx.memsize += len
		sfx.fetcher = true
	end
	-- OGG_DecodeTags (tools/sounds/sound_info.py)
	sfx.loopstart = info.loopstart
	sfx.total_length = info.total_length
	peak, gaindb = info.peak, info.gaindb
	sfx.info = info

	if peak ~= 0 then
		local a = 1.0 / peak
		local b = cexp(gaindb * R(0.05) * libm.log(10.0))
		sfx.volume_mult = R(if a < b then a else b)
		sfx.volume_peak = R(peak)
		if CVopt("developer_loading").integer >= 2 then
			Con_Printf(
				'Ogg sound file "%s" uses ReplayGain (gain %f, peak %f)\n',
				filename,
				sfx.volume_mult,
				sfx.volume_peak
			)
		end
	elseif gaindb ~= 0 then
		local a = 1.0 / peak -- (peak is 0: +inf)
		local b = cexp(gaindb * R(0.05) * libm.log(10.0))
		sfx.volume_mult = R(if a < b then a else b)
		sfx.volume_peak = 1.0 -- if peak is not defined, we won't trust it
		if CVopt("developer_loading").integer >= 2 then
			Con_Printf(
				'Ogg sound file "%s" uses ReplayGain (gain %f, peak not defined and assumed to be %f)\n',
				filename,
				sfx.volume_mult,
				sfx.volume_peak
			)
		end
	end

	return true
end

-- port: snd_mem.c S_LoadSound L304-377 @xonotic-v0.8.6
function snd_main.S_LoadSound(sfx: any, complain: boolean): boolean
	local namebuffer
	local len

	-- See if already loaded
	if sfx.fetcher ~= nil then
		return true
	end

	-- If we weren't able to load it previously, no need to retry
	-- Note: S_PrecacheSound clears this flag to cause a retry
	if band(sfx.flags, SFXFLAG_FILEMISSING) ~= 0 then
		return false
	end

	-- No sound?
	if st.snd_renderbuffer == nil then
		return false
	end

	-- Initialize volume peak to 0; if ReplayGain is supported, the loader will change this away
	sfx.volume_peak = 0.0

	if CVopt("developer_loading").integer ~= 0 then
		Con_Printf("loading sound %s\n", sfx.name)
	end

	-- SCR_PushLoadingScreen(true, sfx->name, 1) / SCR_PopLoadingScreen(false): the loading screen progress
	-- (cl_screen.c), not shown for sounds by the port

	local function ext(s: string): string
		return string.lower(string.sub(s, -4))
	end
	-- LordHavoc: if the sound filename does not begin with sound/, try adding it
	if string.lower(string.sub(sfx.name, 1, 6)) ~= "sound/" then
		namebuffer = string.sub("sound/" .. sfx.name, 1, MAX_QPATH + 16 - 1)
		len = #namebuffer
		if len >= 4 and ext(namebuffer) == ".wav" then
			if S_LoadWavFile(namebuffer, sfx) then
				return true
			end
			namebuffer = string.sub(namebuffer, 1, len - 3) .. "ogg"
		end
		if len >= 4 and ext(namebuffer) == ".ogg" then
			if OGG_LoadVorbisFile(namebuffer, sfx) then
				return true
			end
		end
	end

	-- LordHavoc: then try without the added sound/ as wav and ogg
	namebuffer = sfx.name
	len = #namebuffer
	-- request foo.wav: tries foo.wav, then foo.ogg
	-- request foo.ogg: tries foo.ogg only
	-- request foo.mod: tries foo.mod only
	if len >= 4 and ext(namebuffer) == ".wav" then
		if S_LoadWavFile(namebuffer, sfx) then
			return true
		end
		namebuffer = string.sub(namebuffer, 1, len - 3) .. "ogg"
	end
	if len >= 4 and ext(namebuffer) == ".ogg" then
		if OGG_LoadVorbisFile(namebuffer, sfx) then
			return true
		end
	end

	-- Can't load the sound!
	sfx.flags = bor(sfx.flags, SFXFLAG_FILEMISSING)
	if complain then
		Con_DPrintf('failed to load sound "%s"\n', sfx.name)
	end

	return false
end

--[[
==================
S_PrecacheSound
==================
]]
-- port: snd_main.c S_PrecacheSound L1132-1161 @xonotic-v0.8.6
function snd_main.S_PrecacheSound(name: string?, complain: boolean, levelsound: boolean): any
	local sfx

	valid()
	if cv.snd_initialized.integer == 0 then
		return nil
	end

	if name == nil or name == "" then
		return nil
	end

	sfx = snd_main.S_FindName(name)

	if sfx == nil then
		return nil
	end

	-- clear the FILEMISSING flag so that S_LoadSound will try again on a
	-- previously missing file
	sfx.flags = band(sfx.flags, bnot(SFXFLAG_FILEMISSING))

	-- set a flag to indicate this has been precached for this level or permanently
	if levelsound then
		sfx.flags = bor(sfx.flags, SFXFLAG_LEVELSOUND)
	else
		sfx.flags = bor(sfx.flags, SFXFLAG_MENUSOUND)
	end

	if cv.nosound.integer == 0 and cv.snd_precache.integer ~= 0 then
		snd_main.S_LoadSound(sfx, complain)
	end

	return sfx
end

--[[
==================
S_SoundLength
==================
]]
-- port: snd_main.c S_SoundLength L1169-1182 @xonotic-v0.8.6
-- (C divides by the OUTPUT rate S_GetSoundRate(), not the sfx's own rate: kept)
function snd_main.S_SoundLength(name: string?): number
	local sfx

	valid()
	if cv.snd_initialized.integer == 0 then
		return -1
	end
	if name == nil or name == "" then
		return -1
	end

	sfx = snd_main.S_FindName(name)
	if sfx == nil then
		return -1
	end
	return R(sfx.total_length / R(snd_main.S_GetSoundRate()))
end

--[[
==================
S_IsSoundPrecached
==================
]]
-- port: snd_main.c S_IsSoundPrecached L1189-1192 @xonotic-v0.8.6
function snd_main.S_IsSoundPrecached(sfx: any): boolean
	return (sfx ~= nil and sfx.fetcher ~= nil) or (sfx == changevolume_sfx)
end

--[[
==================
S_BlockSound
==================
]]
-- port: snd_main.c S_BlockSound L1199-1202 @xonotic-v0.8.6
function snd_main.S_BlockSound()
	st.snd_blocked += 1
end

--[[
==================
S_UnblockSound
==================
]]
-- port: snd_main.c S_UnblockSound L1210-1213 @xonotic-v0.8.6
function snd_main.S_UnblockSound()
	st.snd_blocked -= 1
end

-- csprogs.c CL_VM_GetViewEntity (cl.viewentity when the module is missing)
local function CL_VM_GetViewEntity(): number
	local m = lazy("csprogs")
	return m.CL_VM_GetViewEntity()
end

--[[
=================
SND_PickChannel

Picks a channel based on priorities, empty slots, number of channels
=================
]]
-- port: snd_main.c SND_PickChannel L1223-1286 @xonotic-v0.8.6
local function SND_PickChannel(entnum: number, entchannel: number): number?
	local ch_idx
	local first_to_die
	local first_life_left, life_left
	local ch
	local sfx -- use this instead of ch->sfx->, because that is volatile.
	local cl = client.cl

	-- Check for replacement sound, or find the best one to replace
	first_to_die = -1
	first_life_left = 0x7fffffff

	-- entity channels try to replace the existing sound on the channel
	-- channels <= 0 are autochannels
	if entchannel >= CHAN_MIN_SINGLE and entchannel <= CHAN_MAX_SINGLE then
		for idx = NUM_AMBIENTS, NUM_AMBIENTS + MAX_DYNAMIC_CHANNELS - 1 do
			ch = channels[idx]
			if ch.entnum == entnum and ch.entchannel == entchannel then
				-- always override sound from same entity
				snd_main.S_StopChannel(idx, true, false)
				return idx
			end
		end
	end

	-- there was no channel to override, so look for the first empty one
	local viewent = cl.viewentity
	local vmviewent = CL_VM_GetViewEntity()
	ch_idx = NUM_AMBIENTS
	while ch_idx < NUM_AMBIENTS + MAX_DYNAMIC_CHANNELS do
		ch = channels[ch_idx]
		sfx = ch.sfx -- fetch the volatile variable
		if not sfx then
			-- no sound on this channel
			return ch_idx -- goto emptychan_found
		end

		-- don't let monster sounds override player sounds
		if (ch.entnum == viewent or ch.entnum == vmviewent) and not (entnum == viewent or entnum == vmviewent) then
			ch_idx += 1
			continue
		end

		-- don't override looped sounds
		if band(ch.flags, CHANNELFLAG_FORCELOOP) ~= 0 or sfx.loopstart < sfx.total_length then
			ch_idx += 1
			continue
		end
		life_left = toint(sfx.total_length - ch.position)

		if life_left < first_life_left then
			first_life_left = life_left
			first_to_die = ch_idx
		end
		ch_idx += 1
	end

	if first_to_die == -1 then
		return nil
	end

	snd_main.S_StopChannel(first_to_die, true, false)

	return first_to_die
end

-- VectorLength(a) (sqrt((double)DotProduct(a,a))) into a vec_t
local function DotProduct(a: { number }, b: { number }): number
	return R(R(R(a[1] * b[1]) + R(a[2] * b[2])) + R(a[3] * b[3]))
end

-- mathlib.h bound(min, num, max)
local function bound(lo: number, num: number, hi: number): number
	return if num >= lo then (if num < hi then num else hi) else lo
end

local SPATIAL_NONE, SPATIAL_LOG, SPATIAL_POW, SPATIAL_THRESH = 0, 1, 2, 3

--[[
=================
SND_Spatialize

Spatializes a channel
=================
]]
-- port: snd_main.c SND_Spatialize_WithSfx L1296-1607 @xonotic-v0.8.6
local function SND_Spatialize_WithSfx(ch: any, isstatic: boolean, sfx: any)
	local f
	local angle_side, angle_front, angle_factor, mixspeed
	local dist, mastervol, intensity
	local source_vec = { 0, 0, 0 }
	local cl = client.cl
	local cls = client.cls
	local listeners = st.snd_speakerlayout.listeners
	local vol = ch.volume

	-- update sound origin if we know about the entity
	if
		ch.entnum > 0
		and cls.state == client.ca_connected
		and CVopt("cl_gameplayfix_soundsmovewithentities").integer ~= 0
	then
		if ch.entnum >= MAX_EDICTS then
			if ch.entnum > MAX_EDICTS then
				if not lazy("csprogs").CL_VM_GetEntitySoundOrigin(ch.entnum, ch.origin) then
					ch.entnum = MAX_EDICTS -- entity was removed, disown sound
				end
			end
		else
			local ent = cl.entities[ch.entnum]
			if ent and ent.state_current.active ~= 0 then
				local model = lazy("cl_collision").CL_GetModelByIndex(ent.state_current.modelindex)
				if model and model.soundfromcenter then
					local mins, maxs = ent.render.mins, ent.render.maxs
					for k = 1, 3 do
						ch.origin[k] = R(R(0.5 * mins[k]) + R(0.5 * maxs[k]))
					end
				else
					lazy("cl_collision").Matrix4x4_OriginFromMatrix(ent.render.matrix, ch.origin)
				end
			elseif (cl.csqc_server2csqcentitynumber[ch.entnum] or 0) ~= 0 then
				if
					not lazy("csprogs").CL_VM_GetEntitySoundOrigin(
						cl.csqc_server2csqcentitynumber[ch.entnum] + MAX_EDICTS,
						ch.origin
					)
				then
					ch.entnum = MAX_EDICTS -- entity was removed, disown sound
				end
			end
		end
	end

	mastervol = ch.basevolume
	mixspeed = ch.basespeed

	-- TODO: implement doppler based on origin change relative to viewer and time of recent origin changes

	-- Adjust volume of static sounds
	if isstatic then
		mastervol = R(mastervol * cv.snd_staticvolume.value)
	elseif band(ch.flags, CHANNELFLAG_FULLVOLUME) == 0 then -- same as SND_PaintChannel uses
		-- old legacy separated cvars
		local ec = ch.entchannel
		local kind
		if ch.entnum >= MAX_EDICTS then
			kind = "snd_csqcchannel"
		elseif ch.entnum == 0 then
			kind = "snd_worldchannel"
		elseif ch.entnum > 0 and ch.entnum <= cl.maxclients then
			kind = "snd_playerchannel"
		else
			kind = "snd_entchannel"
		end
		if ec >= 0 and ec <= 7 then
			mastervol = R(mastervol * cv[kind .. ec .. "volume"].value)
		end

		if ec >= 0 and ec <= 7 then
			mastervol = R(mastervol * cv["snd_channel" .. ec .. "volume"].value)
		else
			mastervol = R(mastervol * cvar.Cvar_VariableValueOr(
				libc.snprintf(1024, "snd_channel%dvolume", math.abs(ec)), -- CHAN_ENGINE2CVAR
				1.0
			))
		end
	end

	-- If this channel does not manage its own volume (like CD tracks)
	if band(ch.flags, CHANNELFLAG_FULLVOLUME) == 0 then
		mastervol = R(mastervol * cv.volume.value)
	end

	local maxch = cv.snd_maxchannelvolume.value
	if maxch > 0 then
		-- clamp HERE to allow to go at most 10dB past mastervolume (before clamping), when mastervolume < -10dB (so relative volumes don't get too messy)
		mastervol = bound(0.0, mastervol, R(10.0 * maxch))
	end

	-- always apply "master"
	mastervol = R(mastervol * cv.mastervolume.value)

	-- add in ReplayGain very late; prevent clipping when close
	if sfx then
		if sfx.volume_peak > 0 then
			-- Replaygain support
			mastervol = R(mastervol * sfx.volume_mult)
			if maxch > 0 then
				if R(mastervol * sfx.volume_peak) > maxch then
					mastervol = R(maxch / sfx.volume_peak)
				end
			end
		end
	end

	if maxch > 0 then
		-- clamp HERE to keep relative volumes of the channels correct
		mastervol = if mastervol < maxch then mastervol else maxch
	end

	mastervol = if 0.0 > mastervol then 0.0 else mastervol

	ch.mixspeed = mixspeed

	-- anything coming from the view entity will always be full volume
	-- LordHavoc: make sounds with ATTN_NONE have no spatialization
	if ch.entnum == cl.viewentity or ch.entnum == CL_VM_GetViewEntity() or ch.distfade == 0 then
		ch.prologic_invert = 1
		if cv.snd_spatialization_prologic.integer ~= 0 then
			vol[0] = R(R(mastervol * listeners[0].ambientvolume) * SQRT_HALF)
			vol[1] = R(R(mastervol * listeners[1].ambientvolume) * SQRT_HALF)
			for i = 2, SND_LISTENERS - 1 do
				vol[i] = 0
			end
		else
			for i = 0, SND_LISTENERS - 1 do
				vol[i] = R(mastervol * listeners[i].ambientvolume)
			end
		end
	else
		-- calculate stereo seperation and distance attenuation
		local lo = st.listener_origin
		source_vec[1] = R(lo[1] - ch.origin[1])
		source_vec[2] = R(lo[2] - ch.origin[2])
		source_vec[3] = R(lo[3] - ch.origin[3])
		dist = R(math.sqrt(DotProduct(source_vec, source_vec)))
		f = R(dist * ch.distfade)

		local ex = cv.snd_attenuation_exponent.value
		local db = cv.snd_attenuation_decibel.value
		f = (if ex == 0 then 1.0 else libm.pow(1.0 - (if 1.0 < f then 1.0 else f), ex))
			* (if db == 0 then 1.0 else libm.pow(0.1, 0.1 * db * f))

		intensity = R(mastervol * f)
		if intensity > 0 then
			local occluded = false
			local occ = cv.snd_spatialization_occlusion.integer
			if occ ~= 0 then
				local wm = cl.worldmodel
				if band(occ, 1) ~= 0 then
					if st.listener_pvs and wm then
						local leaf = wm.brush.PointInLeaf(wm, ch.origin)
						local cluster = leaf.clusterindex
						if
							cluster >= 0
							and cluster < 8 * st.listener_pvsbytes
							and band(
									buffer.readu8(st.listener_pvs, bit32.rshift(cluster, 3)),
									bit32.lshift(1, band(cluster, 7))
								)
								== 0
						then
							occluded = true
						end
					end
				end

				if band(occ, 2) ~= 0 then
					if not occluded then
						if
							wm
							and wm.brush.TraceLineOfSight
							and not wm.brush.TraceLineOfSight(wm, lo, ch.origin, ch.origin, ch.origin)
						then
							occluded = true
						end
					end
				end
			end
			if occluded then
				intensity = R(intensity * 0.5)
			end

			ch.prologic_invert = 1
			local method = st.spatialmethod
			local smin, sdiff, soff, sfac = st.spatialmin, st.spatialdiff, st.spatialoffset, st.spatialfactor
			local function spatialscale()
				if method == SPATIAL_LOG then
					if dist == 0 then
						f = R(smin + R(sdiff * (if sfac < 0 then 1 else 0))) -- avoid log(0), but do the right thing
					else
						f = smin + sdiff * bound(0, (libm.log(dist) - soff) * sfac, 1)
					end
				elseif method == SPATIAL_POW then
					f = (libm.pow(dist, st.spatialpower) - soff) * sfac
					f = smin + sdiff * bound(0, f, 1)
				elseif method == SPATIAL_THRESH then
					f = R(smin + R(sdiff * (if dist < soff then 1 else 0)))
				else
					return
				end
				source_vec[1] = R(source_vec[1] * f)
				source_vec[2] = R(source_vec[2] * f)
				source_vec[3] = R(source_vec[3] * f)
			end
			if cv.snd_spatialization_prologic.integer ~= 0 then
				if dist == 0 then
					angle_factor = R(0.5)
				else
					matrixlib.Matrix4x4_Transform(st.listener_basematrix, ch.origin, source_vec)
					mathlib.VectorNormalize(source_vec)

					spatialscale()

					-- the z axis needs to be removed and normalized because otherwise the volume would get lower as the sound source goes higher or lower then normal
					source_vec[3] = 0
					mathlib.VectorNormalize(source_vec)
					angle_side = R(libm.acos(source_vec[1]) / M_PI * 180) -- angle between 0 and 180 degrees
					angle_front = R(libm.asin(source_vec[2]) / M_PI * 180) -- angle between -90 and 90 degrees
					local fa = cv.snd_spatialization_prologic_frontangle.value
					if angle_side > fa then
						ch.prologic_invert = -1 -- this will cause the right channel to do a 180 degrees phase shift (turning the sound wave upside down),
						-- but the best would be 90 degrees phase shift left and a -90 degrees phase shift right.
						angle_factor = R(R(angle_side - fa) / R(360 - R(2 * fa)))
						-- angle_factor is between 0 and 1 and represents the angle range from the front left, to all the surround speakers (amount may vary,
						-- 1 in prologic I 2 in prologic II and 3 or 4 in prologic IIx) to the front right speaker.
						if angle_front > 0 then
							angle_factor = R(1 - angle_factor)
						end
					else
						angle_factor = R(R(angle_front / fa) / 2.0 + 0.5)
						--angle_factor is between 0 and 1 and represents the angle range from the front left to the center to the front right speaker
					end
				end

				vol[0] = R(intensity * math.sqrt(angle_factor))
				vol[1] = R(intensity * math.sqrt(R(1 - angle_factor)))
				for i = 2, SND_LISTENERS - 1 do
					vol[i] = 0
				end
			else
				for i = 0, SND_LISTENERS - 1 do
					matrixlib.Matrix4x4_Transform(st.listener_matrix[i], ch.origin, source_vec)
					mathlib.VectorNormalize(source_vec)

					spatialscale()

					local d = R(R(source_vec[1] * listeners[i].dotscale) + listeners[i].dotbias)
					vol[i] = R(intensity * (if 0 > d then 0 else d))
				end
			end
		else
			for i = 0, SND_LISTENERS - 1 do
				vol[i] = 0
			end
		end
	end
end
snd_main.SND_Spatialize_WithSfx = SND_Spatialize_WithSfx

-- port: snd_main.c SND_Spatialize L1608-1612 @xonotic-v0.8.6
local function SND_Spatialize(ch: any, isstatic: boolean)
	local sfx = ch.sfx
	SND_Spatialize_WithSfx(ch, isstatic, sfx)
end

-- =======================================================================
-- Start a sound effect
-- =======================================================================

-- port: snd_main.c S_PlaySfxOnChannel L1619-1673 @xonotic-v0.8.6
local function S_PlaySfxOnChannel(
	sfx: any,
	target_index: number,
	flags: number,
	origin: { number },
	fvol: number,
	attenuation: number,
	isstatic: boolean,
	entnum: number,
	entchannel: number,
	startpos: number,
	fspeed: number
)
	local target_chan = channels[target_index]
	if not sfx then
		Con_Printf("S_PlaySfxOnChannel called with NULL??\n")
		return
	end

	if sfx.loopstart < sfx.total_length or band(flags, CHANNELFLAG_FORCELOOP) ~= 0 then
		if cv.snd_startloopingsounds.integer == 0 then
			return
		end
	else
		if cv.snd_startnonloopingsounds.integer == 0 then
			return
		end
	end

	-- Initialize the channel
	-- a crash was reported on an in-use channel, so check here...
	if target_chan.sfx then
		local channelindex = target_index
		Con_Printf("S_PlaySfxOnChannel(%s): channel %i already in use??  Clearing.\n", sfx.name, channelindex)
		snd_main.S_StopChannel(channelindex, true, false)
	end
	-- We MUST set sfx LAST because otherwise we could crash a threaded mixer
	-- (otherwise we'd have to call SndSys_LockRenderBuffer here)
	clearchannel(target_chan)
	target_chan.origin[1], target_chan.origin[2], target_chan.origin[3] = origin[1], origin[2], origin[3]
	target_chan.flags = flags
	target_chan.position = startpos -- start of the sound
	target_chan.entnum = entnum
	target_chan.entchannel = entchannel

	-- If it's a static sound
	if isstatic then
		local proto = client.cls.protocol
		if sfx.loopstart >= sfx.total_length and (proto == PROTOCOL_QUAKE or proto == PROTOCOL_QUAKEWORLD) then
			Con_DPrintf('Quake compatibility warning: Static sound "%s" is not looped\n', sfx.name)
		end
		target_chan.distfade = R(attenuation / R(64.0 * cv.snd_soundradius.value))
	else
		target_chan.distfade = R(attenuation / cv.snd_soundradius.value)
	end

	-- set the listener volumes
	snd_main.S_SetChannelVolume(target_index, fvol)
	snd_main.S_SetChannelSpeed(target_index, fspeed)
	SND_Spatialize_WithSfx(target_chan, isstatic, sfx)

	-- finally, set the sfx pointer, so the channel becomes valid for playback
	-- and will be noticed by the mixer
	target_chan.sfx = sfx
	target_chan.serial += 1
	if snd_main.backend.ChannelStart then
		snd_main.backend.ChannelStart(target_index, target_chan)
	end
end

-- port: snd_main.c S_StartSound_StartPosition_Flags L1676-1746 @xonotic-v0.8.6
function snd_main.S_StartSound_StartPosition_Flags(
	entnum: number,
	entchannel: number,
	sfx: any,
	origin: { number },
	fvol: number,
	attenuation: number,
	startposition: number,
	flags: number,
	fspeed: number
): number
	local target_chan, check, ch
	local startpos

	valid()
	if st.snd_renderbuffer == nil or sfx == nil or cv.nosound.integer ~= 0 then
		return -1
	end
	SndSys_RunDevice()

	if sfx == changevolume_sfx then
		if not (entchannel >= CHAN_MIN_SINGLE and entchannel <= CHAN_MAX_SINGLE) then
			return -1
		end
		for ch_idx = NUM_AMBIENTS, NUM_AMBIENTS + MAX_DYNAMIC_CHANNELS - 1 do
			ch = channels[ch_idx]
			if ch.entnum == entnum and ch.entchannel == entchannel then
				snd_main.S_SetChannelVolume(ch_idx, fvol)
				snd_main.S_SetChannelSpeed(ch_idx, fspeed)
				local i = 1
				while i > 0 and (i <= flags or i <= channels[ch_idx].flags) do
					if band(bit32.bxor(flags, channels[ch_idx].flags), i) ~= 0 then
						snd_main.S_SetChannelFlag(ch_idx, i, band(flags, i) ~= 0)
					end
					i = band(i * 2, 0xFFFFFFFF)
					if i >= 0x80000000 then -- (int)i <<= 1 overflows to a negative int: the loop ends
						break
					end
				end
				ch.distfade = R(attenuation / cv.snd_soundradius.value)
				SND_Spatialize(ch, false)
				return ch_idx
			end
		end
		return -1
	end

	if sfx.fetcher == nil then
		return -1
	end

	-- Pick a channel to play on
	target_chan = SND_PickChannel(entnum, entchannel)
	if not target_chan then
		return -1
	end

	-- if an identical sound has also been started this frame, offset the pos
	-- a bit to keep it from just making the first one louder
	startpos = toint(R(startposition * sfx.format.speed))
	if startpos == 0 then
		for ch_idx = NUM_AMBIENTS, NUM_AMBIENTS + MAX_DYNAMIC_CHANNELS - 1 do
			if ch_idx == target_chan then
				continue
			end
			check = channels[ch_idx]
			if check.sfx == sfx and check.position == 0 and check.basespeed == fspeed then
				-- calculate max offset
				local cls, cl = client.cls, client.cl
				local maxtime = cv.snd_identicalsoundrandomization_time.value
				local maxtics = cv.snd_identicalsoundrandomization_tics.value
				local maxticsdelta =
					R(if cls.state == client.ca_connected then maxtics * (cl.mtime[1] - cl.mtime[2]) else 0)
				local maxdelta = 0
				if maxticsdelta == 0 or math.abs(maxticsdelta) > math.abs(maxtime) then
					maxdelta = maxtime
				else
					maxdelta = R(math.abs(maxticsdelta) * (if maxtime > 0 then 1 else -1))
				end

				-- use negative pos offset to delay this sound effect
				startpos = toint(lazy("prvm_cmds").lhrandom(0, R(maxdelta * sfx.format.speed)))
				break
			end
		end
	end

	S_PlaySfxOnChannel(sfx, target_chan, flags, origin, fvol, attenuation, false, entnum, entchannel, startpos, fspeed)

	return target_chan
end

-- port: snd_main.c S_StartSound L1748-1751 @xonotic-v0.8.6
function snd_main.S_StartSound(
	entnum: number,
	entchannel: number,
	sfx: any,
	origin: { number },
	fvol: number,
	attenuation: number
): number
	return snd_main.S_StartSound_StartPosition_Flags(
		entnum,
		entchannel,
		sfx,
		origin,
		fvol,
		attenuation,
		0,
		CHANNELFLAG_NONE,
		1.0
	)
end

local stop_ended = false -- set by the mixer around its end-of-sound S_StopChannel (backend.ChannelStop's `ended`)

-- port: snd_main.c S_StopChannel L1753-1781 @xonotic-v0.8.6
function snd_main.S_StopChannel(channel_ind: number, _lockmutex: boolean, freesfx: boolean)
	local ch
	local sfx

	if channel_ind < 0 or channel_ind >= st.total_channels then
		return
	end

	-- (SndSys_LockRenderBuffer: no audio thread)
	ch = channels[channel_ind]
	sfx = ch.sfx
	if sfx ~= nil then
		-- (the fetcher's stopchannel: per-channel decoder state, none here)
		ch.fetcher_data = nil
		ch.sfx = nil
		if snd_main.backend.ChannelStop then
			snd_main.backend.ChannelStop(channel_ind, stop_ended)
		end
		if freesfx then
			snd_main.S_FreeSfx(sfx, true)
		end
	end
end

-- port: snd_main.c S_SetChannelFlag L1784-1801 @xonotic-v0.8.6
function snd_main.S_SetChannelFlag(ch_ind: number, flag: number, value: boolean): boolean
	if ch_ind < 0 or ch_ind >= st.total_channels then
		return false
	end

	if
		flag ~= CHANNELFLAG_FORCELOOP
		and flag ~= CHANNELFLAG_PAUSED
		and flag ~= CHANNELFLAG_FULLVOLUME
		and flag ~= CHANNELFLAG_LOCALSOUND
	then
		return false
	end

	if value then
		channels[ch_ind].flags = bor(channels[ch_ind].flags, flag)
	else
		channels[ch_ind].flags = band(channels[ch_ind].flags, bnot(flag))
	end

	return true
end

-- port: snd_main.c S_StopSound L1803-1813 @xonotic-v0.8.6
-- (C scans channels 0 .. MAX_DYNAMIC_CHANNELS - 1: the ambient slots and not the last NUM_AMBIENTS dynamic ones)
function snd_main.S_StopSound(entnum: number, entchannel: number)
	SndSys_RunDevice()
	for i = 0, MAX_DYNAMIC_CHANNELS - 1 do
		if channels[i].entnum == entnum and channels[i].entchannel == entchannel then
			snd_main.S_StopChannel(i, true, false)
			return
		end
	end
end

-- port: snd_main.c S_StopAllSounds L1815-1848 @xonotic-v0.8.6
function snd_main.S_StopAllSounds()
	valid()
	-- TOCHECK: is this test necessary?
	if st.snd_renderbuffer == nil then
		return
	end
	SndSys_RunDevice()

	-- stop CD audio because it may be using a faketrack
	lazy("cd_shared").CDAudio_Stop()

	-- (simsound or SndSys_LockRenderBuffer: always)
	for i = 0, st.total_channels - 1 do
		if channels[i].sfx then
			snd_main.S_StopChannel(i, false, false)
		end
	end

	st.total_channels = MAX_DYNAMIC_CHANNELS + NUM_AMBIENTS -- no statics
	for i = 0, MAX_CHANNELS - 1 do
		clearchannel(channels[i])
	end

	-- Mute the contents of the submittion buffer (no sample memory)
end

-- port: snd_main.c S_PauseGameSounds L1850-1862 @xonotic-v0.8.6
function snd_main.S_PauseGameSounds(toggle: boolean)
	SndSys_RunDevice()
	for i = 0, st.total_channels - 1 do
		local ch = channels[i]
		if ch.sfx ~= nil and band(ch.flags, CHANNELFLAG_LOCALSOUND) == 0 then
			snd_main.S_SetChannelFlag(i, CHANNELFLAG_PAUSED, toggle)
		end
	end
end

-- port: snd_main.c S_SetChannelVolume L1864-1867 @xonotic-v0.8.6
function snd_main.S_SetChannelVolume(ch_ind: number, fvol: number)
	channels[ch_ind].basevolume = R(fvol)
end

-- port: snd_main.c S_SetChannelSpeed L1869-1872 @xonotic-v0.8.6
function snd_main.S_SetChannelSpeed(ch_ind: number, fspeed: number)
	channels[ch_ind].basespeed = R(fspeed)
end

-- port: snd_main.c S_GetChannelPosition L1874-1889 @xonotic-v0.8.6
function snd_main.S_GetChannelPosition(ch_ind: number): number
	-- note: this is NOT accurate yet
	local s
	local ch = channels[ch_ind]
	local sfx = ch.sfx
	if not sfx then
		return -1
	end

	s = ch.position / sfx.format.speed
	return R(s)
end

-- port: snd_main.c S_GetEntChannelPosition L1891-1903 @xonotic-v0.8.6
function snd_main.S_GetEntChannelPosition(entnum: number, entchannel: number): number
	local ch
	SndSys_RunDevice()
	for i = 0, st.total_channels - 1 do
		ch = channels[i]
		if ch.entnum == entnum and ch.entchannel == entchannel then
			return snd_main.S_GetChannelPosition(i)
		end
	end
	return -1 -- no playing sound in this channel
end

--[[
=================
S_StaticSound
=================
]]
-- port: snd_main.c S_StaticSound L1910-1930 @xonotic-v0.8.6
function snd_main.S_StaticSound(sfx: any, origin: { number }, fvol: number, attenuation: number)
	local target_chan

	valid()
	if st.snd_renderbuffer == nil or sfx == nil or cv.nosound.integer ~= 0 then
		return
	end
	if not sfx.fetcher then
		Con_Printf('S_StaticSound: "%s" hasn\'t been precached\n', sfx.name)
		return
	end
	SndSys_RunDevice()

	if st.total_channels == MAX_CHANNELS then
		Con_Print("S_StaticSound: total_channels == MAX_CHANNELS\n")
		return
	end

	target_chan = st.total_channels
	st.total_channels += 1
	S_PlaySfxOnChannel(sfx, target_chan, CHANNELFLAG_FORCELOOP, origin, fvol, attenuation, true, 0, 0, 0, 1.0)
end

--[[
===================
S_UpdateAmbientSounds
===================
]]
-- port: snd_main.c S_UpdateAmbientSounds L1938-1992 @xonotic-v0.8.6
local function S_UpdateAmbientSounds()
	local i
	local vol
	local cl = client.cl
	local dt = cl.time - cl.oldtime
	local fade = R(R(R(if 0.0 > dt then 0.0 else dt) * cv.ambient_fade.value) / 256.0)
	local chan
	local ambientlevels = arr0({ 0, 0, 0, 0 })
	local sfx
	local listeners = st.snd_speakerlayout.listeners

	if cl.worldmodel and cl.worldmodel.brush.AmbientSoundLevelsForPoint then
		cl.worldmodel.brush.AmbientSoundLevelsForPoint(cl.worldmodel, st.listener_origin, ambientlevels, NUM_AMBIENTS)
	end

	-- Calc ambient sound levels
	for ambient_channel = 0, NUM_AMBIENTS - 1 do
		chan = channels[ambient_channel]
		sfx = chan.sfx -- fetch the volatile variable
		if sfx == nil or sfx.fetcher == nil then
			continue
		end

		i = ambientlevels[ambient_channel]
		if i < 8 then
			i = 0
		end
		vol = R(i * (1.0 / 256.0))

		-- Don't adjust volume too fast
		if chan.basevolume < vol then
			chan.basevolume = R(chan.basevolume + fade)
			if chan.basevolume > vol then
				chan.basevolume = vol
			end
		elseif chan.basevolume > vol then
			chan.basevolume = R(chan.basevolume - fade)
			if chan.basevolume < vol then
				chan.basevolume = vol
			end
		end

		local base = R(R(R(chan.basevolume * cv.ambient_level.value) * cv.volume.value) * cv.mastervolume.value)
		if cv.snd_spatialization_prologic.integer ~= 0 then
			chan.volume[0] = R(R(base * listeners[0].ambientvolume) * SQRT_HALF)
			chan.volume[1] = R(R(base * listeners[1].ambientvolume) * SQRT_HALF)
			for k = 2, SND_LISTENERS - 1 do
				chan.volume[k] = 0.0
			end
		else
			for k = 0, SND_LISTENERS - 1 do
				chan.volume[k] = R(base * listeners[k].ambientvolume)
			end
		end
	end
end

--[[ snd_mix.c ]]

-- port: snd_mix.c S_MixToBuffer L263-536 @xonotic-v0.8.6 (the position bookkeeping only: no fetch, no paint)
S_MixToBuffer = function(bufferframes: number)
	local ch
	local totalmixframes
	local sfx
	local wantframes
	local count
	local fetched
	local fetch
	local istartframe
	local iendframe
	local ilengthframes
	local totallength
	local loopstart
	local posd
	local speedd
	local looping
	local outspeed = st.snd_renderbuffer.format.speed

	-- mix as many times as needed to fill the requested buffer
	while bufferframes > 0 do
		-- limit to the size of the paint buffer
		totalmixframes = if bufferframes < PAINTBUFFER_SIZE then bufferframes else PAINTBUFFER_SIZE

		-- paint in the channels.
		-- channels with zero volumes still advance in time but don't paint.
		for channelindex = 0, st.total_channels - 1 do
			ch = channels[channelindex]
			sfx = ch.sfx
			if sfx == nil then
				continue
			end
			if not snd_main.S_LoadSound(sfx, true) then
				continue
			end
			if band(ch.flags, CHANNELFLAG_PAUSED) ~= 0 then
				continue
			end
			if sfx.total_length == 0 then
				continue
			end

			posd = ch.position
			speedd = R(R(ch.mixspeed * sfx.format.speed) / outspeed)

			-- get some sfx info in a consistent form
			totallength = sfx.total_length
			loopstart = if sfx.loopstart < totallength
				then sfx.loopstart
				else (if band(ch.flags, CHANNELFLAG_FORCELOOP) ~= 0 then 0 else totallength)
			looping = loopstart < totallength

			-- do the actual paint now (may skip work if silent)
			istartframe = 0
			wantframes = totalmixframes
			while wantframes > 0 do
				-- check if this is a delayed sound
				if posd < 0 then
					-- for a delayed sound we have to eat into the delay first
					count = toint(math.floor(-posd / speedd)) + 1
					count = bound(1, count, wantframes)
					-- let the for loop iterator apply the skip
					posd += count * speedd
					wantframes -= count
					continue
				end

				-- compute a fetch size that won't overflow our buffer
				count = wantframes
				while true do
					istartframe = toint(math.floor(posd))
					iendframe = toint(math.floor(posd + (count - 1) * speedd))
					ilengthframes = if count > 1 then (iendframe - istartframe + 2) else 2
					if ilengthframes <= S_FETCHBUFFERSIZE then
						break
					end
					-- reduce count by 25% and try again
					count -= bit32.rshift(count, 2)
				end

				-- if looping, do multiple fetches
				fetched = 0
				while true do
					fetch = ilengthframes - fetched
					if totallength - istartframe < fetch then
						fetch = totallength - istartframe
					end
					if fetch > 0 then
						istartframe += fetch
						fetched += fetch
					end
					if istartframe == totallength and looping and fetched < ilengthframes then
						-- loop and fetch some more
						posd += loopstart - totallength
						istartframe = loopstart
					else
						break
					end
				end

				posd += count * speedd
				wantframes -= count
			end
			ch.position = posd
			if not looping and istartframe == totallength then
				stop_ended = true
				snd_main.S_StopChannel(channelindex, false, false)
				stop_ended = false
			end
		end

		-- (S_SoftClipPaintBuffer, S_CaptureAVISound, S_ConvertPaintBuffer: sample work, Roblox mixes)
		bufferframes -= totalmixframes
	end
end
snd_main.S_MixToBuffer = function(frames: number)
	S_MixToBuffer(frames)
end

-- port: snd_main.c S_PaintAndSubmit L1994-2137 @xonotic-v0.8.6
local function S_PaintAndSubmit()
	local newsoundtime, paintedtime, endtime, maxtime, usedframes
	local usesoundtimehack
	local rb = st.snd_renderbuffer
	local cls, cl = client.cls, client.cl
	local capsoundrate = cls.capturevideo.soundrate or 0

	if rb == nil or cv.nosound.integer ~= 0 then
		return
	end

	-- Update sound time
	st.snd_usethreadedmixing = false
	usesoundtimehack = 1
	if cls.timedemo then -- SUPER NASTY HACK to mix non-realtime sound for more reliable benchmarking
		usesoundtimehack = 1
		newsoundtime = toint(cl.mtime[1] * rb.format.speed) % 4294967296
	elseif capsoundrate ~= 0 and not cls.capturevideo.realtime then -- SUPER NASTY HACK to record non-realtime sound
		usesoundtimehack = 2
		newsoundtime = toint((cls.capturevideo.frame or 0) * rb.format.speed / cls.capturevideo.framerate) % 4294967296
	elseif st.simsound then
		usesoundtimehack = 3
		newsoundtime = toint((realtime() - st.snd_starttime) * rb.format.speed) % 4294967296
	else
		st.snd_usethreadedmixing = st.snd_threaded and capsoundrate == 0
		usesoundtimehack = 0
		newsoundtime = SndSys_GetSoundTime()
	end
	-- if the soundtimehack state changes we need to reset the soundtime
	if st.soundtimehack ~= usesoundtimehack then
		st.soundtime = newsoundtime
		rb.startframe = newsoundtime
		rb.endframe = newsoundtime
		-- Mute the contents of the submission buffer (no sample memory)
	end
	st.soundtimehack = usesoundtimehack

	if st.soundtimehack == 0 and st.snd_blocked > 0 then
		return
	end

	if st.snd_usethreadedmixing then
		return -- the audio thread will mix its own data
	end

	newsoundtime += st.extrasoundtime
	if newsoundtime < st.soundtime then
		if (capsoundrate ~= 0) ~= st.recording_sound then
			local additionaltime

			-- add some time to extrasoundtime make newsoundtime higher

			-- The extra time must be a multiple of the render buffer size
			-- to avoid modifying the current position in the buffer,
			-- some modules write directly to a shared (DMA) buffer
			additionaltime = (st.soundtime - newsoundtime) + rb.maxframes - 1
			additionaltime -= additionaltime % rb.maxframes

			st.extrasoundtime += additionaltime
			newsoundtime += additionaltime
			Con_DPrintf("S_PaintAndSubmit: new extra sound time = %u\n", st.extrasoundtime)
		elseif st.soundtimehack == 0 then
			Con_Printf("S_PaintAndSubmit: WARNING: newsoundtime < soundtime (%u < %u)\n", newsoundtime, st.soundtime)
		end
	end
	st.soundtime = newsoundtime
	st.recording_sound = capsoundrate ~= 0

	-- Check to make sure that we haven't overshot
	paintedtime = rb.endframe
	if paintedtime < st.soundtime then
		paintedtime = st.soundtime
	end

	-- mix ahead of current position
	local mixahead = R(cv._snd_mixahead.value * R(rb.format.speed))
	if st.soundtimehack ~= 0 then
		endtime = st.soundtime + toint(mixahead)
	else
		local a = (3 * ((st.soundtime - st.oldsoundtime) % 4294967296)) % 4294967296 -- unsigned int arithmetic
		local b = 0.3 * R(rb.format.speed)
		local m = if a < b then a else b
		endtime = st.soundtime + toint(if mixahead > m then mixahead else m)
	end
	usedframes = rb.endframe - rb.startframe
	maxtime = paintedtime + rb.maxframes - usedframes
	endtime = if endtime < maxtime then endtime else maxtime

	while paintedtime < endtime do
		local startoffset
		local nbframes

		-- see how much we can fit in the paint buffer
		nbframes = endtime - paintedtime
		-- limit to the end of the ring buffer (in case of wrapping)
		startoffset = paintedtime % rb.maxframes
		nbframes = if nbframes < rb.maxframes - startoffset then nbframes else rb.maxframes - startoffset

		-- mix into the buffer
		S_MixToBuffer(nbframes)

		paintedtime += nbframes
		rb.endframe = paintedtime
	end

	-- Remove outdated samples from the ring buffer, if any
	if rb.startframe < st.soundtime then
		rb.startframe = st.soundtime
	end

	if st.simsound then
		rb.startframe = rb.endframe
	end -- else SndSys_Submit (): nothing to submit

	st.oldsoundtime = st.soundtime

	st.soundstats.latency_milliseconds = (rb.endframe - rb.startframe) * 1000 // rb.format.speed
end

local warnedpil = false

--[[
============
S_Update

Called once each time through the main loop
============
]]
-- port: snd_main.c S_Update L2146-2306 @xonotic-v0.8.6
function snd_main.S_Update(listenermatrix: any)
	local i, j, k
	local ch, combine
	local rotatematrix = matrixlib.new()
	local cl, cls = client.cl, client.cls

	valid()
	if st.snd_renderbuffer == nil or cv.nosound.integer ~= 0 then
		return
	end
	SndSys_RunDevice()
	if st.snd_renderbuffer == nil then
		return
	end

	do
		local mindist_trans, maxdist_trans

		st.spatialmin = cv.snd_spatialization_min.value
		st.spatialdiff = R(cv.snd_spatialization_max.value - st.spatialmin)

		if cv.snd_spatialization_control.value ~= 0 then
			st.spatialpower = cv.snd_spatialization_power.value

			local minr, maxr = cv.snd_spatialization_min_radius.value, cv.snd_spatialization_max_radius.value
			if st.spatialpower == 0 then
				st.spatialmethod = SPATIAL_LOG
				mindist_trans = libm.log(if 1 > minr then 1 else minr)
				maxdist_trans = libm.log(if 1 > maxr then 1 else maxr)
			else
				st.spatialmethod = SPATIAL_POW
				mindist_trans = libm.pow(minr, st.spatialpower)
				maxdist_trans = libm.pow(maxr, st.spatialpower)
			end

			if mindist_trans - maxdist_trans == 0 then
				st.spatialmethod = SPATIAL_THRESH
				mindist_trans = minr -- (not stored: spatialoffset keeps its previous value)
			else
				st.spatialoffset = R(mindist_trans)
				st.spatialfactor = R(1 / (maxdist_trans - mindist_trans))
			end
		else
			st.spatialmethod = SPATIAL_NONE
		end
	end

	-- If snd_swapstereo or snd_channellayout has changed, recompute the channel layout
	if
		st.current_swapstereo ~= boolxor(cv.snd_swapstereo.integer, CVopt("v_flipped").integer)
		or st.current_channellayout ~= cv.snd_channellayout.integer
	then
		S_SetChannelLayout()
	end

	matrixlib.Matrix4x4_Invert_Simple(st.listener_basematrix, listenermatrix)
	lazy("cl_collision").Matrix4x4_OriginFromMatrix(listenermatrix, st.listener_origin)
	local wm = cl.worldmodel
	if wm and wm.brush.FatPVS and (wm.brush.num_pvsclusterbytes or 0) ~= 0 and wm.brush.PointInLeaf then
		if wm.brush.num_pvsclusterbytes ~= st.listener_pvsbytes then
			st.listener_pvsbytes = wm.brush.num_pvsclusterbytes
			st.listener_pvs = buffer.create(st.listener_pvsbytes)
		end
		wm.brush.FatPVS(wm, st.listener_origin, 2, st.listener_pvs, st.listener_pvsbytes, false)
	else
		if wm and wm.brush.FatPVS and not wm.brush.PointInLeaf and not warnedpil then
			warnedpil = true
			notPorted("model_brush.c Mod_BSP_PointInLeaf (snd_spatialization_occlusion PVS test in S_Update)")
		end
		if st.listener_pvs then
			st.listener_pvs = nil
		end
		st.listener_pvsbytes = 0
	end

	-- calculate the current matrices
	local listeners = st.snd_speakerlayout.listeners
	for jj = 0, SND_LISTENERS - 1 do
		matrixlib.Matrix4x4_CreateFromQuakeEntity(rotatematrix, 0, 0, 0, 0, -listeners[jj].yawangle, 0, 1)
		matrixlib.Matrix4x4_Concat(st.listener_matrix[jj], rotatematrix, st.listener_basematrix)
	end

	-- update general area ambient sound sources
	S_UpdateAmbientSounds()

	combine = nil

	-- update spatialization for static and dynamic sounds
	local stats = st.soundstats
	cls.soundstats = stats
	stats.totalsounds = 0
	stats.mixedsounds = 0
	local firststatic = MAX_DYNAMIC_CHANNELS + NUM_AMBIENTS
	i = NUM_AMBIENTS
	while i < st.total_channels do
		ch = channels[i]
		if not ch.sfx then
			i += 1
			continue
		end
		stats.totalsounds += 1

		-- respatialize channel
		SND_Spatialize(ch, i >= firststatic)

		-- try to combine static sounds with a previous channel of the same
		-- sound effect so we don't mix five torches every frame
		if i > firststatic then
			-- no need to merge silent channels
			j = 0
			while j < SND_LISTENERS do
				if ch.volume[j] ~= 0 then
					break
				end
				j += 1
			end
			if j == SND_LISTENERS then
				i += 1
				continue
			end
			-- if the last combine chosen isn't suitable, find a new one
			if not (combine and combine ~= ch and combine.sfx == ch.sfx) then
				-- search for one
				combine = nil
				for jj = firststatic, i - 1 do
					if channels[jj].sfx == ch.sfx then
						combine = channels[jj]
						break
					end
				end
			end
			if combine and combine ~= ch and combine.sfx == ch.sfx then
				for jj = 0, SND_LISTENERS - 1 do
					combine.volume[jj] = R(combine.volume[jj] + ch.volume[jj])
					ch.volume[jj] = 0
				end
			end
		end
		k = 0
		while k < SND_LISTENERS do
			if ch.volume[k] ~= 0 then
				break
			end
			k += 1
		end
		if k < SND_LISTENERS then
			stats.mixedsounds += 1
		end
		i += 1
	end

	st.sound_spatialized = true

	-- debugging output
	if cv.snd_show.integer ~= 0 then
		Con_Printf("----(%u)----\n", stats.mixedsounds)
	end

	S_PaintAndSubmit()

	-- (port) what the mixer reads from the channel list this frame: the backend
	local b = snd_main.backend
	if b.Frame then
		local rb = st.snd_renderbuffer
		local now = (realtime() - (st.device_starttime or 0)) * rb.format.speed
		b.Frame({
			time = realtime(),
			speed = rb.format.speed,
			blockframes = st.device_blockframes,
			lead = if st.snd_usethreadedmixing
				then (st.device_callbacks * st.device_blockframes - now) / rb.format.speed
				else (rb.endframe - st.soundtime) / rb.format.speed,
			blocked = st.snd_blocked > 0,
			listener_origin = st.listener_origin,
			speakers = st.snd_speakerlayout.channels,
		})
	end
	if b.ChannelUpdate then
		for idx = 0, st.total_channels - 1 do
			local c = channels[idx]
			if c.sfx and c.sfx.fetcher then
				b.ChannelUpdate(idx, c)
			end
		end
	end
end

-- port: snd_main.c S_ExtraUpdate L2308-2314 @xonotic-v0.8.6
function snd_main.S_ExtraUpdate()
	if cv.snd_noextraupdate.integer ~= 0 or not st.sound_spatialized then
		return
	end

	SndSys_RunDevice()
	S_PaintAndSubmit()
end

-- port: snd_main.c S_LocalSound L2316-2343 @xonotic-v0.8.6
function snd_main.S_LocalSound(sound: string): boolean
	local sfx
	local ch_ind

	valid()
	if cv.snd_initialized.integer == 0 or cv.nosound.integer ~= 0 then
		return true
	end

	sfx = snd_main.S_PrecacheSound(sound, true, false)
	if not sfx then
		Con_Printf("S_LocalSound: can't precache %s\n", sound)
		return false
	end

	-- menu sounds must not be freed on level change
	sfx.flags = bor(sfx.flags, SFXFLAG_MENUSOUND)

	-- fun fact: in Quake 1, this used -1 "replace any entity channel",
	-- which we no longer support anyway
	-- changed by Black in r4297 "Changed S_LocalSound to play multiple sounds at a time."
	ch_ind = snd_main.S_StartSound(client.cl.viewentity, 0, sfx, { 0, 0, 0 }, 1, 0)
	if ch_ind < 0 then
		return false
	end

	channels[ch_ind].flags = bor(channels[ch_ind].flags, CHANNELFLAG_LOCALSOUND)
	return true
end

--[[ host.c: the sound part of Host_StartVideo and the client frame ]]

-- host.c Host_StartVideo L1082-1094: VID_Start -> VID_OpenSystems -> S_Startup (vid_shared.c), then
-- CDAudio_Startup; the video part is the platform's
function snd_main.Host_StartVideo()
	valid()
	if not st.vid_opened and client.cls.state ~= client.ca_dedicated then
		st.vid_opened = true
		snd_main.S_Startup()
		lazy("cd_shared").CDAudio_Startup()
	end
end

-- host.c Host_Main L1029-1041: the audio update of the client frame
function snd_main.Host_UpdateAudio()
	local cl = client.cl
	if cl.csqc_usecsqclistener then
		snd_main.S_Update(cl.csqc_listenermatrix)
		cl.csqc_usecsqclistener = false
	else
		snd_main.S_Update(lazy("render").r_refdef.view.matrix)
	end
	lazy("cd_shared").CDAudio_Update()
end

-- the engine's sound hooks (cl_parse.hooks is also read by cl_main, csprogs and clvm_cmds; prvm_cmds has its own)
function snd_main.install()
	local cl_parse = lazy("cl_parse")
	local prvm_cmds = lazy("prvm_cmds")
	local cd = lazy("cd_shared")
	local h = cl_parse.hooks
	h.S_StartSound_StartPosition_Flags = snd_main.S_StartSound_StartPosition_Flags
	h.S_StartSound = snd_main.S_StartSound
	h.S_StopSound = snd_main.S_StopSound
	h.S_StaticSound = snd_main.S_StaticSound
	h.S_PrecacheSound = snd_main.S_PrecacheSound
	h.S_IsSoundPrecached = snd_main.S_IsSoundPrecached
	h.S_ClearUsed = snd_main.S_ClearUsed
	h.S_PurgeUnused = snd_main.S_PurgeUnused
	h.S_StopAllSounds = snd_main.S_StopAllSounds
	h.S_PauseGameSounds = snd_main.S_PauseGameSounds
	h.S_FindName = snd_main.S_FindName
	h.S_LocalSound = snd_main.S_LocalSound
	h.CDAudio_Play = cd.CDAudio_Play
	h.CDAudio_Pause = cd.CDAudio_Pause
	h.CDAudio_Resume = cd.CDAudio_Resume
	local p = prvm_cmds.hooks
	p.S_PrecacheSound = snd_main.S_PrecacheSound
	p.S_GetEntChannelPosition = snd_main.S_GetEntChannelPosition
	p.S_SoundLength = snd_main.S_SoundLength
	p.S_LocalSound = snd_main.S_LocalSound
end

snd_main.install()

return snd_main
