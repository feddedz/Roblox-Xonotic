--!strict
--[[
	platform/sound: the Roblox backend of engine/snd_main.luau (M8-SOUND). Not a port: it plays, per engine channel,
	exactly what DarkPlaces' software mixer (snd_mix.c S_MixToBuffer) would mix from that channel_t, with the
	per-speaker volumes the engine computed itself (snd_main.c SND_Spatialize_WithSfx: DarkPlaces' attenuation and
	stereo separation; no Roblox distance model, nothing is 3D).

	sound.install(env) sets engine/snd_main.luau's backend (see its header for the calls) and returns the backend.
	env (injected, so the logic runs under Lune with a fake env):
	  soundinfo: { [vpath]: { kind, speed, width, channels, pcmtotal, total_length, loopstart, filesize, peak,
	    gaindb } } (game/generated/soundinfo, tools/sounds/sound_info.py);
	  assets: { [vpath]: number } (platform/sound/audio_assets.luau);
	  new(className): Instance (Instance.new); parent: Instance (where the audio graph lives, e.g. SoundService);
	  now(): number (seconds, os.clock); range(min, max) (NumberRange.new); layout = { Mono, Stereo }
	  (Enum.AudioChannelLayout); wire(src, srcPin, dst, dstPin): Instance (a Wire).
	sound.robloxEnv(soundinfo, assets, { Instance, NumberRange, Enum, game }) builds that env on Roblox.

	Mechanism (Audio API, creator-docs read 2026-12-01, see the M8-SOUND gotcha): one voice per engine channel,
	pooled (a voice is reused only once its player has stopped):
	  AudioPlayer -> AudioChannelSplitter (Layout = the sfx's channel count) -> AudioFader L / AudioFader R
	    -> AudioChannelMixer (Layout Stereo, pins Left / Right) -> AudioDeviceOutput.
	  Stereo sfx: splitter pins Left -> fader L, Right -> fader R (snd_mix.c: sample[0] * vol[0], sample[1] * vol[1]).
	  Mono sfx: splitter 1 Center -> fader L; splitter 1 Output (a copy of the input) -> splitter 2, Center -> fader R
	  (sample * vol[0], sample * vol[1]); every pin carries one wire (the docs do not say whether a pin may fan
	  out or sum several wires, so the graph never relies on it).
	  Fader L / R Volume = ch.volume[0] / [1] (C's per-speaker gain; Roblox range 0..10, clamped); the player's
	  Volume stays 1. PlaybackSpeed = ch.mixspeed (DarkPlaces resamples sfx rate -> output rate x mixspeed; Roblox
	  plays the asset at its own rate x PlaybackSpeed: the same pitch; Roblox range 0..20).
	  Output speaker layouts: 2 speakers (snd_channels 2, the default): exact gains. 1 speaker: DarkPlaces' mono
	  output is (sample[0] + sample[1]) / 2 with vol[1] = 0, so both faders get vol[0] / 2. 4 / 6 / 8 speakers: only
	  the front left / right gains (vol[0], vol[1]) are used: Roblox exposes no device speaker layout.
	  Loops (from the data, = sfx->loopstart / total_length): Looping = loopstart < total_length or FORCELOOP;
	  LoopRegion = [loopstart, total_length] / speed (FORCELOOP of an unlooped sound: [0, total_length]); when
	  LOOP_END / LOOP_LENGTH cut the sound (total_length < pcmtotal) PlaybackRegion = [0, total_length] / speed.
	  Audio assets hold one sound each (no packs: audio_assets.luau, G-036), so no slice offsets are added.
	  Start offset: TimePosition = ch.position / speed at the start (a delayed start, position < 0, plays when the
	  delay has run out). Resync: each frame the heard position C has is ch.position / speed minus the time the mixer
	  is ahead of the device (info.lead x mixspeed); when the player is ready and differs by more than
	  sound.RESYNC_THRESHOLD (0.1 s: more than two 2048-frame mixer blocks at 48 kHz, the engine's own position
	  granularity, plus a 60 Hz frame; smaller seeks would only add clicks) TimePosition is set to it.
	  End of sound: ChannelStop(index, true) (the mixer reached the end; C still plays the mixed audio) lets the
	  player run out (its voice returns to the pool after the remaining time); ChannelStop(index, false) stops at once.
	  Paused channels: AudioPlayer:Stop() keeps TimePosition (docs: "Stops playback at the current TimePosition"),
	  Play() resumes. snd_blocked (C mutes the device output, positions advance): faders 0.
	Not matched (Roblox has no API for it): sample-exact block timing (Roblox starts a player at its own next audio
	block, positions are resynced only past the threshold), DarkPlaces' 16-bit clipping of the summed mix (no
	snd_softclip by default; Roblox's own mix bus may limit differently), the linear-interpolation resampler of
	snd_mix.c (Roblox resamples with its own filter), more than 2 output speakers, prologic phase inversion
	(ch.prologic_invert = -1 negates the right channel: a fader has no negative gain). No documented limit on
	simultaneous AudioPlayers was found.
]]
local snd_main = require("../engine/snd_main") -- (init.luau: "../" is the parent of platform/)

local sound = {}

sound.RESYNC_THRESHOLD = 0.1
sound.MAXVOLUME = 10 -- AudioFader.Volume "Ranges from 0 to 10."
sound.MAXSPEED = 20 -- AudioPlayer.PlaybackSpeed "Ranges from 0 to 20."

local CHANNELFLAG_FORCELOOP, CHANNELFLAG_PAUSED = 2, 8

export type Env = {
	soundinfo: { [string]: { number } },
	assets: { [string]: number },
	new: (className: string) -> any,
	parent: any,
	now: () -> number,
	range: (number, number) -> any,
	layout: { Mono: any, Stereo: any },
	wire: (src: any, srcPin: string, dst: any, dstPin: string) -> any,
}

local function clamp(v: number, hi: number): number
	if v ~= v or v < 0 then
		return 0
	end
	return if v > hi then hi else v
end

function sound.install(env: Env): any
	local voices: { [number]: any } = {} -- engine channel index -> voice
	local pool: { any } = {} -- idle voices
	local draining: { any } = {} -- voices playing out after a natural end
	local pending: { any } = {} -- delayed starts
	local frame = { lead = 0, blocked = false, speakers = 2, time = 0 }
	local stats = { voices = 0, starts = 0, stops = 0, ended = 0, resyncs = 0, missing = 0, peak = 0, active = 0 }

	local function newvoice(): any
		local v: any = {}
		v.player = env.new("AudioPlayer")
		v.split1 = env.new("AudioChannelSplitter")
		v.split2 = env.new("AudioChannelSplitter")
		v.faderL = env.new("AudioFader")
		v.faderR = env.new("AudioFader")
		v.mixer = env.new("AudioChannelMixer")
		v.out = env.new("AudioDeviceOutput")
		v.mixer.Layout = env.layout.Stereo
		v.split2.Layout = env.layout.Mono
		for _, i in { v.player, v.split1, v.split2, v.faderL, v.faderR, v.mixer, v.out } do
			i.Parent = env.parent
		end
		v.player.Volume = 1
		v.w_in = env.wire(v.player, "Output", v.split1, "Input")
		v.w_copy = env.wire(v.split1, "Output", v.split2, "Input")
		v.w_l = env.wire(v.split1, "Center", v.faderL, "Input")
		v.w_r = env.wire(v.split2, "Center", v.faderR, "Input")
		v.w_ml = env.wire(v.faderL, "Output", v.mixer, "Left")
		v.w_mr = env.wire(v.faderR, "Output", v.mixer, "Right")
		v.w_out = env.wire(v.mixer, "Output", v.out, "Input")
		stats.voices += 1
		return v
	end

	local function acquire(): any
		local v = table.remove(pool)
		return v or newvoice()
	end

	local function release(v: any)
		v.player:Stop()
		v.index = nil
		v.playing = false
		table.insert(pool, v)
	end

	local function setgains(v: any, ch: any)
		local l, r = ch.volume[0], ch.volume[1]
		if frame.speakers == 1 then
			l = ch.volume[0] * 0.5
			r = l
		end
		if frame.blocked then
			l, r = 0, 0
		end
		v.faderL.Volume = clamp(l, sound.MAXVOLUME)
		v.faderR.Volume = clamp(r, sound.MAXVOLUME)
		v.player.PlaybackSpeed = clamp(ch.mixspeed, sound.MAXSPEED)
	end

	-- the heard position (seconds into the asset) of C's channel, wrapped into the loop
	local function expected(v: any, ch: any): number
		local info = v.info
		local t = ch.position / info.speed - frame.lead * ch.mixspeed
		local total = info.total_length / info.speed
		if v.looping and t >= total then
			local ls = v.loopstart / info.speed
			local len = total - ls
			if len > 0 then
				t = ls + (t - ls) % len
			end
		end
		return if t < 0 then 0 else t
	end

	local backend: any = {}

	function backend.LoadSfx(_sfx: any, filename: string): any
		local r = env.soundinfo[filename]
		if r == nil then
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
			vpath = filename,
			assetid = env.assets[filename],
		}
	end

	function backend.FileExists(filename: string): boolean
		return env.soundinfo[filename] ~= nil
	end

	function backend.ChannelStart(index: number, ch: any)
		local old = voices[index]
		if old then
			voices[index] = nil
			release(old)
		end
		local sfx = ch.sfx
		local info = sfx and sfx.info
		if not info or not info.assetid then
			stats.missing += 1
			return
		end
		local v = acquire()
		v.index = index
		v.serial = ch.serial
		v.info = info
		local total, pcmtotal, speed = info.total_length, info.pcmtotal, info.speed
		local forceloop = bit32.band(ch.flags, CHANNELFLAG_FORCELOOP) ~= 0
		-- snd_mix.c: loopstart = sfx->loopstart < total ? sfx->loopstart : (FORCELOOP ? 0 : total)
		v.loopstart = if sfx.loopstart < total then sfx.loopstart else (if forceloop then 0 else total)
		v.looping = v.loopstart < total
		local p = v.player
		p.Asset = "rbxassetid://" .. tostring(info.assetid)
		p.Looping = v.looping
		p.PlaybackRegion = if total < pcmtotal then env.range(0, total / speed) else env.range(0, 0)
		p.LoopRegion = if v.looping and (v.loopstart > 0 or total < pcmtotal)
			then env.range(v.loopstart / speed, total / speed)
			else env.range(0, 0)
		if info.channels == 2 then
			v.split1.Layout = env.layout.Stereo
			v.w_l.SourceInstance, v.w_l.SourceName = v.split1, "Left"
			v.w_r.SourceInstance, v.w_r.SourceName = v.split1, "Right"
		else
			v.split1.Layout = env.layout.Mono
			v.w_l.SourceInstance, v.w_l.SourceName = v.split1, "Center"
			v.w_r.SourceInstance, v.w_r.SourceName = v.split2, "Center"
		end
		setgains(v, ch)
		voices[index] = v
		stats.starts += 1
		v.paused = bit32.band(ch.flags, CHANNELFLAG_PAUSED) ~= 0
		if ch.position < 0 then
			-- a delayed start (snd_mix.c eats into the delay first)
			p.TimePosition = 0
			v.startat = env.now() + (-ch.position / speed) / (if ch.mixspeed > 0 then ch.mixspeed else 1)
			table.insert(pending, v)
		else
			p.TimePosition = ch.position / speed
			if not v.paused then
				p:Play()
				v.playing = true
			end
		end
		local n = 0
		for _ in voices do
			n += 1
		end
		stats.active = n
		if n > stats.peak then
			stats.peak = n
		end
	end

	function backend.ChannelUpdate(index: number, ch: any)
		local v = voices[index]
		if v == nil or v.serial ~= ch.serial then
			backend.ChannelStart(index, ch)
			return
		end
		setgains(v, ch)
		local paused = bit32.band(ch.flags, CHANNELFLAG_PAUSED) ~= 0
		if paused ~= v.paused then
			v.paused = paused
			if v.startat == nil then
				if paused then
					v.player:Stop()
					v.playing = false
				else
					v.player:Play()
					v.playing = true
				end
			end
		end
		if v.playing and not paused and v.player.IsReady ~= false then
			local want = expected(v, ch)
			if math.abs(v.player.TimePosition - want) > sound.RESYNC_THRESHOLD then
				v.player.TimePosition = want
				stats.resyncs += 1
			end
		end
	end

	function backend.ChannelStop(index: number, ended: boolean)
		local v = voices[index]
		if v == nil then
			return
		end
		voices[index] = nil
		stats.stops += 1
		stats.active -= 1
		if ended then
			stats.ended += 1
			-- C still plays what the mixer already mixed: let the player run out
			v.releaseat = env.now() + frame.lead + 0.05
			table.insert(draining, v)
		else
			v.startat = nil
			release(v)
		end
	end

	function backend.Frame(info: any)
		frame.lead = if info.lead > 0 then info.lead else 0
		frame.blocked = info.blocked
		frame.speakers = info.speakers
		frame.time = info.time
		local now = env.now()
		for i = #pending, 1, -1 do
			local v = pending[i]
			if v.index == nil then
				table.remove(pending, i)
			elseif v.startat <= now then
				table.remove(pending, i)
				v.startat = nil
				if not v.paused then
					v.player:Play()
					v.playing = true
				end
			end
		end
		for i = #draining, 1, -1 do
			local v = draining[i]
			if v.releaseat <= now then
				table.remove(draining, i)
				release(v)
			end
		end
	end

	backend.voices = voices
	backend.pool = pool
	backend.stats = stats
	snd_main.backend = backend
	return backend
end

-- the env of a Roblox client (never called under Lune); rbx = { Instance, NumberRange, Enum, game } (the Roblox
-- globals, passed by the boot script)
function sound.robloxEnv(soundinfo: { [string]: { number } }, assets: { [string]: number }, rbx: any): Env
	local Instance, NumberRange, Enum, game = rbx.Instance, rbx.NumberRange, rbx.Enum, rbx.game
	local folder = Instance.new("Folder")
	folder.Name = "XonoticAudio"
	folder.Parent = game:GetService("SoundService")
	return {
		soundinfo = soundinfo,
		assets = assets,
		new = function(className: string): any
			return Instance.new(className)
		end,
		parent = folder,
		now = os.clock,
		range = function(a: number, b: number): any
			return NumberRange.new(a, b)
		end,
		layout = { Mono = Enum.AudioChannelLayout.Mono, Stereo = Enum.AudioChannelLayout.Stereo },
		wire = function(src: any, srcPin: string, dst: any, dstPin: string): any
			local w = Instance.new("Wire")
			w.SourceInstance = src
			w.SourceName = srcPin
			w.TargetInstance = dst
			w.TargetName = dstPin
			w.Parent = dst
			return w
		end,
	}
end

return sound
