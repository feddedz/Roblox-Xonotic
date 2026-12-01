--!strict
-- platform/sound (the Roblox backend of engine/snd_main.luau) with a fake env: pooling, start / update / stop,
-- volume and balance, loop / playback regions, start offsets, the resync threshold.
local t = require("../_lib/t")
local snd_main = require("../../engine/snd_main")
local sound = require("../../platform/sound")

return function(ctx: t.Ctx)
	local saved = snd_main.backend
	local clock = 0
	local created: { [string]: number } = {}
	local wires: { any } = {}
	local function newinst(className: string): any
		created[className] = (created[className] or 0) + 1
		local o: any = { ClassName = className, TimePosition = 0, IsReady = true, playing = false, plays = 0 }
		function o.Play(self: any)
			self.playing = true
			self.plays += 1
		end
		function o.Stop(self: any)
			self.playing = false
		end
		return o
	end
	local env: any = {
		soundinfo = {
			["sound/a.ogg"] = { 2, 44100, 2, 1, 44100, 44100, 44100, 1000, 0, 0 },
			["sound/st.ogg"] = { 2, 48000, 2, 2, 96000, 96000, 96000, 1000, 0, 0 },
			-- LOOP_START 1289185 + LOOP_END (total_length < pcmtotal), as heavymetal.ogg
			["sound/music.ogg"] = { 2, 48000, 2, 2, 19495424, 19334633, 1289185, 1, 0, 0 },
			["sound/noasset.ogg"] = { 2, 44100, 2, 1, 100, 100, 100, 1, 0, 0 },
		},
		assets = { ["sound/a.ogg"] = 11, ["sound/st.ogg"] = 22, ["sound/music.ogg"] = 33 },
		new = newinst,
		parent = { ClassName = "Folder" },
		now = function(): number
			return clock
		end,
		range = function(a: number, b: number): any
			return { Min = a, Max = b }
		end,
		layout = { Mono = "Mono", Stereo = "Stereo" },
		wire = function(src: any, sp: string, dst: any, dp: string): any
			local w = { SourceInstance = src, SourceName = sp, TargetInstance = dst, TargetName = dp }
			table.insert(wires, w)
			return w
		end,
	}
	local b = sound.install(env)
	t.eq(ctx, snd_main.backend, b, "install sets the engine backend")

	-- LoadSfx: the data record + asset id; FileExists
	local info = b.LoadSfx(nil, "sound/a.ogg")
	t.ok(ctx, info.speed == 44100 and info.channels == 1 and info.assetid == 11, "LoadSfx")
	t.eq(ctx, b.LoadSfx(nil, "sound/none.ogg"), nil, "missing file")
	t.ok(ctx, b.FileExists("sound/music.ogg") and not b.FileExists("x"), "FileExists")

	local function sfx(name: string): any
		local i = b.LoadSfx(nil, name)
		return { name = name, info = i, loopstart = i.loopstart, total_length = i.total_length }
	end
	local function chan(s: any, serial: number, flags: number?, pos: number?): any
		return {
			sfx = s,
			serial = serial,
			flags = flags or 0,
			position = pos or 0,
			mixspeed = 1,
			volume = (function(): any
				local v: { [number]: number } = {}
				for k = 0, 7 do
					v[k] = 0
				end
				v[0], v[1] = 0.3, 0.6
				return v
			end)(),
		}
	end
	b.Frame({ lead = 0, blocked = false, speakers = 2, time = 0 })

	-- mono start: graph, gains, asset, regions
	local A = sfx("sound/a.ogg")
	local c5 = chan(A, 1)
	b.ChannelStart(5, c5)
	local v = b.voices[5]
	t.ok(ctx, v ~= nil and v.player.playing, "voice playing")
	t.eq(ctx, v.player.Asset, "rbxassetid://11", "asset")
	t.eq(ctx, v.faderL.Volume, 0.3, "left gain = volume[0]")
	t.eq(ctx, v.faderR.Volume, 0.6, "right gain = volume[1]")
	t.eq(ctx, v.player.Volume, 1, "player volume 1 (the engine's gains only)")
	t.eq(ctx, v.split1.Layout, "Mono", "mono splitter")
	t.ok(ctx, v.w_l.SourceInstance == v.split1 and v.w_l.SourceName == "Center", "mono: splitter 1 center -> L")
	t.ok(ctx, v.w_r.SourceInstance == v.split2 and v.w_r.SourceName == "Center", "mono: splitter 2 center -> R")
	t.ok(ctx, v.w_copy.SourceName == "Output" and v.w_copy.TargetInstance == v.split2, "copy chain, one wire per pin")
	t.eq(ctx, v.player.Looping, false, "not looping")
	t.eq(ctx, v.player.PlaybackRegion.Max, 0, "full playback region")
	-- stereo start: splitter Left / Right
	local S = sfx("sound/st.ogg")
	b.ChannelStart(6, chan(S, 1))
	local v6 = b.voices[6]
	t.ok(ctx, v6.split1.Layout == "Stereo" and v6.w_l.SourceName == "Left" and v6.w_r.SourceName == "Right", "stereo")
	-- loop + LOOP_END regions; start offset from ch.position
	local M = sfx("sound/music.ogg")
	b.ChannelStart(7, chan(M, 1, 2, 480000))
	local v7 = b.voices[7]
	t.eq(ctx, v7.player.Looping, true, "looped by LOOP_START")
	t.eq(ctx, v7.player.LoopRegion.Min, 1289185 / 48000, "LoopRegion.Min = loopstart / speed")
	t.eq(ctx, v7.player.LoopRegion.Max, 19334633 / 48000, "LoopRegion.Max = total_length / speed")
	t.eq(ctx, v7.player.PlaybackRegion.Max, 19334633 / 48000, "LOOP_END cuts the playback region")
	t.eq(ctx, v7.player.TimePosition, 10, "start offset = position / speed")
	-- FORCELOOP of an unlooped sound loops from 0
	b.ChannelStart(8, chan(A, 1, 2))
	t.ok(ctx, b.voices[8].player.Looping and b.voices[8].player.LoopRegion.Max == 0, "FORCELOOP: whole sound")
	-- no asset: nothing created, counted
	local nvoices = b.stats.voices
	b.ChannelStart(9, chan(sfx("sound/noasset.ogg"), 1))
	t.ok(ctx, b.voices[9] == nil and b.stats.missing == 1 and b.stats.voices == nvoices, "no asset id")
	t.eq(ctx, b.stats.peak, 4, "peak active voices")

	-- update: gains, clamp, speed, pause / resume
	c5.volume[0], c5.volume[1] = 12, -1
	c5.mixspeed = 1.5
	b.ChannelUpdate(5, c5)
	t.eq(ctx, v.faderL.Volume, 10, "fader clamped to 10")
	t.eq(ctx, v.faderR.Volume, 0, "negative clamped to 0")
	t.eq(ctx, v.player.PlaybackSpeed, 1.5, "PlaybackSpeed = mixspeed")
	c5.flags = 8
	b.ChannelUpdate(5, c5)
	t.eq(ctx, v.player.playing, false, "paused")
	c5.flags = 0
	b.ChannelUpdate(5, c5)
	t.eq(ctx, v.player.playing, true, "resumed")
	-- resync: within the threshold nothing happens, past it TimePosition jumps to the heard position
	c5.mixspeed = 1
	c5.position = 44100 * 0.5
	b.Frame({ lead = 0.04, blocked = false, speakers = 2, time = 1 })
	v.player.TimePosition = 0.46 - 0.05
	b.ChannelUpdate(5, c5)
	t.eq(ctx, b.stats.resyncs, 0, "0.05 s off: no seek")
	v.player.TimePosition = 0.2
	b.ChannelUpdate(5, c5)
	t.eq(ctx, b.stats.resyncs, 1, "0.26 s off: seek")
	t.ok(ctx, math.abs(v.player.TimePosition - 0.46) < 1e-9, "seek to position / speed - lead")
	-- blocked: muted
	b.Frame({ lead = 0, blocked = true, speakers = 2, time = 1 })
	b.ChannelUpdate(5, c5)
	t.eq(ctx, v.faderL.Volume, 0, "snd_blocked mutes")
	-- mono output layout: both speakers get volume[0] / 2
	c5.volume[0], c5.volume[1] = 0.8, 0
	b.Frame({ lead = 0, blocked = false, speakers = 1, time = 1 })
	b.ChannelUpdate(5, c5)
	t.ok(ctx, v.faderL.Volume == 0.4 and v.faderR.Volume == 0.4, "mono device: (s0 + s1) / 2")
	b.Frame({ lead = 0, blocked = false, speakers = 2, time = 1 })

	-- stop: forced stops at once (voice back to the pool); ended plays out first
	b.ChannelStop(6, false)
	t.ok(ctx, b.voices[6] == nil and not v6.player.playing and #b.pool == 1, "forced stop -> pool")
	b.ChannelStop(5, true)
	t.ok(ctx, v.player.playing, "ended: keeps playing out")
	clock = 0.2
	b.Frame({ lead = 0.05, blocked = false, speakers = 2, time = 2 })
	t.ok(ctx, not v.player.playing and #b.pool == 2, "released after the remaining time")
	-- pooled voices are reused
	local before = b.stats.voices
	b.ChannelStart(10, chan(A, 1))
	t.eq(ctx, b.stats.voices, before, "reused from the pool")
	-- a new serial on the same slot restarts the voice
	local c10 = chan(S, 2)
	b.ChannelUpdate(10, c10)
	t.eq(ctx, b.voices[10].player.Asset, "rbxassetid://22", "serial change -> new start")
	-- delayed start: plays when the delay is over
	local cd = chan(A, 1, 0, -4410)
	b.ChannelStart(11, cd)
	t.eq(ctx, b.voices[11].player.playing, false, "delayed")
	clock = 0.25
	b.Frame({ lead = 0, blocked = false, speakers = 2, time = 3 })
	t.eq(ctx, b.voices[11].player.playing, false, "0.05 s < 0.1 s delay")
	clock = 0.31
	b.Frame({ lead = 0, blocked = false, speakers = 2, time = 3 })
	t.eq(ctx, b.voices[11].player.playing, true, "started after 0.1 s")

	t.ok(ctx, created.AudioPlayer == created.AudioFader / 2 and created.Wire == nil, "graph per voice")
	t.eq(ctx, #wires, 7 * b.stats.voices, "seven wires per voice")
	snd_main.backend = saved
end
