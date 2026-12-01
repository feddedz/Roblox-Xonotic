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
	Port of cd_shared.c @xonotic-v0.8.6, the whole file in C order: the cvars (cdaudioinitialized, cdaudio, the
	music_playlist_* ones), CDAudio_Eject, CDAudio_CloseDoor, CDAudio_GetAudioDiskInfo, CDAudio_Play_real,
	CDAudio_Play_byName (track number -> remap -> sound/cdtracks/track%03u.wav|.ogg ... / named BGM tracks, looping
	with CHANNELFLAG_FORCELOOP), CDAudio_Play, CDAudio_GetPosition, CDAudio_Stop, CDAudio_Pause, CDAudio_Resume, CD_f
	(the `cd` command), CDAudio_SetVolume, CDAudio_StopPlaylistTrack, CDAudio_StartPlaylist, CDAudio_Update,
	CDAudio_Init, CDAudio_Startup, CDAudio_Shutdown.
	The CDAudio_Sys* functions are cd_sdl.c's SDL2 branch (the release's SDL2 build has no CD-ROM support: the same
	stubs as cd_null.c): no disc, no volume, every call fails. So real CD tracks never play and the fake tracks (sound
	files, played through engine/snd_main.luau on a CHANNELFLAG_FULLVOLUME | CHANNELFLAG_LOCALSOUND channel with
	basevolume = bgmvolume) are the music, as in the release.
	Host_StartVideo is engine/snd_main.luau's Host_StartVideo (its sound part). FS_FileExists asks the sound backend
	(the sound files are listed in game/generated/soundinfo), then engine/fs.luau.
	State: cd_shared.state (the file's statics; reset by CDAudio_Init, as a new process).
]]
local cmd = require("./cmd")
local common = require("./common")
local console = require("./console")
local cvar = require("./cvar")
local libc = require("./_port/libc")
local f32 = require("./_port/f32")

local cd_shared = {}

local R = f32.round
local Con_Printf, Con_Print, Con_DPrintf, Con_DPrint =
	console.Con_Printf, console.Con_Print, console.Con_DPrintf, console.Con_DPrint

local lazymods: { [string]: any } = {}
local function lazy(name: string): any
	local m = lazymods[name]
	if not m then
		m = (require :: any)("./" .. name)
		lazymods[name] = m
	end
	return m
end

local MAX_PLAYLISTS = 10
local MAXTRACKS = 256 -- quakedef.h
local MAX_QPATH = 128
local CHANNELFLAG_FORCELOOP, CHANNELFLAG_LOCALSOUND, CHANNELFLAG_PAUSED, CHANNELFLAG_FULLVOLUME = 2, 4, 8, 16

local CVAR_SAVE, CVAR_READONLY = cvar.CVAR_SAVE, cvar.CVAR_READONLY

local cv: any = {}
-- data: cd_shared.c cvar_t L28-87 @xonotic-v0.8.6
local function newcvars()
	cv = {
		cdaudioinitialized = cvar.static(
			CVAR_READONLY,
			"cdaudioinitialized",
			"0",
			"indicates if CD Audio system is active"
		),
		cdaudio = cvar.static(
			CVAR_SAVE,
			"cdaudio",
			"1",
			"CD playing mode (0 = never access CD drive, 1 = play CD tracks if no replacement available, 2 = play fake tracks if no CD track available, 3 = play only real CD tracks, 4 = play real CD tracks even instead of named fake tracks)"
		),
		music_playlist_index = cvar.static(
			0,
			"music_playlist_index",
			"-1",
			"selects which of the music_playlist_ variables is the active one, -1 disables playlists"
		),
		music_playlist_list = {},
		music_playlist_current = {},
		music_playlist_random = {},
		music_playlist_sampleposition = {},
	}
	for i = 0, MAX_PLAYLISTS - 1 do
		cv.music_playlist_list[i] = cvar.static(0, "music_playlist_list" .. i, "", "list of tracks to play")
		cv.music_playlist_current[i] =
			cvar.static(0, "music_playlist_current" .. i, "0", "current track index to play in list")
		cv.music_playlist_random[i] =
			cvar.static(0, "music_playlist_random" .. i, "0", "enables random play order if 1, 0 is sequential play")
		cv.music_playlist_sampleposition[i] = cvar.static(
			0,
			"music_playlist_sampleposition" .. i,
			"-1",
			"resume position for track, -1 restarts every time"
		)
	end
	cd_shared.cv = cv
end

local S: any = {}
local function resetstate()
	S = {
		music_playlist_active = -1,
		music_playlist_playing = 0, -- 0 = not playing, 1 = playing, -1 = tried and failed
		wasPlaying = false,
		initialized = false,
		enabled = false,
		cdvolume = 0.0,
		remap = {} :: { [number]: string },
		maxTrack = 0,
		faketrack = -1,
		saved_vol = 1.0,
		-- exported variables
		cdValid = false,
		cdPlaying = false,
		cdPlayLooping = false,
		cdPlayTrack = 0,
		lastplaylist = -1, -- CDAudio_Update's static
	}
	for i = 0, MAXTRACKS - 1 do
		S.remap[i] = ""
	end
	cd_shared.state = S
end

newcvars()
resetstate()

-- the zeroed statics of a process whose CDAudio_Init has not run (tests)
function cd_shared.reset()
	newcvars()
	resetstate()
end

local function snd(): any
	return lazy("snd_main")
end

-- the bgmvolume cvar_t of snd_main.c (zeroed static before S_Init)
local function bgmvolume(): any
	return snd().cv.bgmvolume
end

local function FS_FileExists(filename: string): boolean
	local b = snd().backend
	if b.FileExists and b.FileExists(filename) then
		return true
	end
	return lazy("fs").FS_FileExists(filename)
end

-- strspn(s, "0123456789") == strlen(s)
local function alldigits(s: string): boolean
	return string.find(s, "^%d*$") ~= nil
end

--[[ cd_sdl.c (SDL2): no CD audio ]]
-- port: cd_sdl.c CDAudio_SysEject L215-217 @xonotic-v0.8.6
local function CDAudio_SysEject() end
-- port: cd_sdl.c CDAudio_SysCloseDoor L220-222 @xonotic-v0.8.6
local function CDAudio_SysCloseDoor() end
-- port: cd_sdl.c CDAudio_SysGetAudioDiskInfo L225-228 @xonotic-v0.8.6
local function CDAudio_SysGetAudioDiskInfo(): number
	return -1
end
-- port: cd_sdl.c CDAudio_SysGetVolume L231-234 @xonotic-v0.8.6
local function CDAudio_SysGetVolume(): number
	return -1.0
end
-- port: cd_sdl.c CDAudio_SysSetVolume L237-239 @xonotic-v0.8.6
local function CDAudio_SysSetVolume(_fvolume: number) end
-- port: cd_sdl.c CDAudio_SysPlay L242-245 @xonotic-v0.8.6
local function CDAudio_SysPlay(_track: number): number
	return -1
end
-- port: cd_sdl.c CDAudio_SysStop L248-251 @xonotic-v0.8.6
local function CDAudio_SysStop(): number
	return -1
end
-- port: cd_sdl.c CDAudio_SysPause L254-257 @xonotic-v0.8.6
local function CDAudio_SysPause(): number
	return -1
end
-- port: cd_sdl.c CDAudio_SysResume L259-262 @xonotic-v0.8.6
local function CDAudio_SysResume(): number
	return -1
end
-- port: cd_sdl.c CDAudio_SysUpdate L264-267 @xonotic-v0.8.6
local function CDAudio_SysUpdate(): number
	return -1
end
-- port: cd_sdl.c CDAudio_SysInit L270-272 @xonotic-v0.8.6
local function CDAudio_SysInit() end
-- port: cd_sdl.c CDAudio_SysStartup L274-277 @xonotic-v0.8.6
local function CDAudio_SysStartup(): number
	return -1
end
-- port: cd_sdl.c CDAudio_SysShutdown L279-281 @xonotic-v0.8.6
local function CDAudio_SysShutdown() end

--[[ cd_shared.c ]]

-- port: cd_shared.c CDAudio_Eject L110-119 @xonotic-v0.8.6
local function CDAudio_Eject()
	if not S.enabled then
		return
	end

	if cv.cdaudio.integer == 0 then
		return
	end

	CDAudio_SysEject()
end

-- port: cd_shared.c CDAudio_CloseDoor L122-131 @xonotic-v0.8.6
local function CDAudio_CloseDoor()
	if not S.enabled then
		return
	end

	if cv.cdaudio.integer == 0 then
		return
	end

	CDAudio_SysCloseDoor()
end

-- port: cd_shared.c CDAudio_GetAudioDiskInfo L133-150 @xonotic-v0.8.6
local function CDAudio_GetAudioDiskInfo(): number
	local ret

	S.cdValid = false

	if cv.cdaudio.integer == 0 then
		return -1
	end

	ret = CDAudio_SysGetAudioDiskInfo()
	if ret < 1 then
		return -1
	end

	S.cdValid = true
	S.maxTrack = ret

	return 0
end

-- port: cd_shared.c CDAudio_Play_real L152-186 @xonotic-v0.8.6
local function CDAudio_Play_real(track: number, _looping: boolean, complain: boolean): boolean
	if track < 1 then
		if complain then
			Con_Print("Could not load BGM track.\n")
		end
		return false
	end

	if not S.cdValid then
		CDAudio_GetAudioDiskInfo()
		if not S.cdValid then
			if complain then
				Con_DPrint("No CD in player.\n")
			end
			return false
		end
	end

	if track > S.maxTrack then
		if complain then
			Con_DPrintf("CDAudio: Bad track number %u.\n", track)
		end
		return false
	end

	if CDAudio_SysPlay(track) == -1 then
		return false
	end

	if cv.cdaudio.integer ~= 3 then
		Con_DPrintf("CD track %u playing...\n", track)
	end

	return true
end

-- port: cd_shared.c CDAudio_Play_byName L188-347 @xonotic-v0.8.6
function cd_shared.CDAudio_Play_byName(trackname: string, looping: boolean, tryreal: boolean, startposition: number)
	local track
	local sfx
	local filename

	snd().Host_StartVideo()

	if not S.enabled then
		return
	end

	if tryreal and alldigits(trackname) then
		track = bit32.band(libc.atoi(trackname), 255)
		if track > 0 and track < MAXTRACKS then
			if S.remap[track] ~= "" then
				if alldigits(S.remap[track]) then
					trackname = S.remap[track]
				else
					-- ignore remappings to fake tracks if we're going to play a real track
					local c = cv.cdaudio.integer
					if c == 0 or c == 1 then -- we never access CD / we have a replacement
						trackname = S.remap[track]
					elseif c == 2 then -- we only use fake track replacement if CD track is invalid
						CDAudio_GetAudioDiskInfo()
						if not S.cdValid or track > S.maxTrack then
							trackname = S.remap[track]
						end
					end -- 3: we always play from CD - ignore this remapping then; 4: we randomize anyway
				end
			end
		end
	end

	if tryreal and alldigits(trackname) then
		track = bit32.band(libc.atoi(trackname), 255)
		if track < 1 then
			Con_DPrintf("CDAudio: Bad track number %u.\n", track)
			return
		end
	else
		track = 0
	end

	local function success()
		S.cdPlayLooping = looping
		S.cdPlayTrack = track
		S.cdPlaying = true

		if S.cdvolume == 0.0 or bgmvolume().value == 0 then
			cd_shared.CDAudio_Pause()
		end
	end

	-- div0: I assume this code was intentionally there. Maybe turn it into a cvar?
	if S.cdPlaying and S.cdPlayTrack == track and S.faketrack == -1 then
		return
	end
	cd_shared.CDAudio_Stop()

	if track >= 1 then
		if cv.cdaudio.integer == 3 then -- only play real CD tracks at all
			if CDAudio_Play_real(track, looping, true) then
				success()
			end
			return
		end

		if cv.cdaudio.integer == 2 then -- prefer real CD track over fake
			if CDAudio_Play_real(track, looping, false) then
				success()
				return
			end
		end
	end

	if cv.cdaudio.integer == 4 then -- only play real CD tracks, EVEN instead of fake tracks!
		if CDAudio_Play_real(track, looping, false) then
			success()
			return
		end

		if S.cdValid and S.maxTrack > 0 then
			track = 1 + (libc.rand() % S.maxTrack)
			if CDAudio_Play_real(track, looping, true) then
				success()
				return
			end
		else
			Con_DPrint("No CD in player.\n")
		end
		return
	end

	local function fmt(f: string, v: any): string
		return libc.snprintf(MAX_QPATH, f, v)
	end
	-- Try playing a fake track (sound file) first
	if track >= 1 then
		filename = fmt("sound/cdtracks/track%03u.wav", track)
		if not FS_FileExists(filename) then
			filename = fmt("sound/cdtracks/track%03u.ogg", track)
		end
		if not FS_FileExists(filename) then
			filename = fmt("music/track%03u.ogg", track) -- added by motorsep
		end
		if not FS_FileExists(filename) then
			filename = fmt("music/cdtracks/track%03u.ogg", track) -- added by motorsep
		end
		if not FS_FileExists(filename) then
			filename = fmt("sound/cdtracks/track%02u.wav", track)
		end
		if not FS_FileExists(filename) then
			filename = fmt("sound/cdtracks/track%02u.ogg", track)
		end
		if not FS_FileExists(filename) then
			filename = fmt("music/track%02u.ogg", track) -- added by motorsep
		end
		if not FS_FileExists(filename) then
			filename = fmt("music/cdtracks/track%02u.ogg", track) -- added by motorsep
		end
	else
		filename = fmt("%s", trackname)
		for _, f in
			{
				"%s.wav",
				"%s.ogg",
				"sound/%s",
				"sound/%s.wav",
				"sound/%s.ogg",
				"sound/cdtracks/%s",
				"sound/cdtracks/%s.wav",
				"sound/cdtracks/%s.ogg",
				"music/%s.ogg", -- added by motorsep
				"music/cdtracks/%s.ogg", -- added by motorsep
			}
		do
			if not FS_FileExists(filename) then
				filename = fmt(f, trackname)
			end
		end
	end
	if FS_FileExists(filename) then
		sfx = snd().S_PrecacheSound(filename, false, false)
		if sfx then
			S.faketrack = snd().S_StartSound_StartPosition_Flags(
				-1,
				0,
				sfx,
				{ 0, 0, 0 },
				S.cdvolume,
				0,
				startposition,
				bit32.bor(if looping then CHANNELFLAG_FORCELOOP else 0, CHANNELFLAG_FULLVOLUME, CHANNELFLAG_LOCALSOUND),
				1.0
			)
			if S.faketrack ~= -1 then
				if track >= 1 then
					if cv.cdaudio.integer ~= 0 then -- we don't need these messages if only fake tracks can be played anyway
						Con_DPrintf("Fake CD track %u playing...\n", track)
					end
				else
					Con_DPrintf("BGM track %s playing...\n", trackname)
				end
			end
		end
	end

	-- If we can't play a fake CD track, try the real one
	if S.faketrack == -1 then
		if cv.cdaudio.integer == 0 or track < 1 then
			Con_Print("Could not load BGM track.\n")
			return
		else
			if not CDAudio_Play_real(track, looping, true) then
				return
			end
		end
	end

	success()
end

-- port: cd_shared.c CDAudio_Play L349-356 @xonotic-v0.8.6
function cd_shared.CDAudio_Play(track: number, looping: boolean)
	local buf
	if cv.music_playlist_index.integer >= 0 then
		return
	end
	buf = libc.snprintf(20, "%d", libc.toint(track))
	cd_shared.CDAudio_Play_byName(buf, looping, true, 0)
end

-- port: cd_shared.c CDAudio_GetPosition L358-363 @xonotic-v0.8.6
function cd_shared.CDAudio_GetPosition(): number
	if S.faketrack ~= -1 then
		return snd().S_GetChannelPosition(S.faketrack)
	end
	return -1
end

-- port: cd_shared.c CDAudio_Stop L367-391 @xonotic-v0.8.6
function cd_shared.CDAudio_Stop()
	if not S.enabled then
		return
	end

	-- save the playlist position
	cd_shared.CDAudio_StopPlaylistTrack()

	if S.faketrack ~= -1 then
		snd().S_StopChannel(S.faketrack, true, true)
		S.faketrack = -1
	elseif S.cdPlaying and CDAudio_SysStop() == -1 then
		return
	elseif S.wasPlaying then
		cd_shared.CDAudio_Resume() -- needed by SDL - can't stop while paused there (causing pause/stop to fail after play, pause, stop, play otherwise)
		if S.cdPlaying and CDAudio_SysStop() == -1 then
			return
		end
	end

	S.wasPlaying = false
	S.cdPlaying = false
end

-- port: cd_shared.c CDAudio_Pause L393-405 @xonotic-v0.8.6
function cd_shared.CDAudio_Pause()
	if not S.enabled or not S.cdPlaying then
		return
	end

	if S.faketrack ~= -1 then
		snd().S_SetChannelFlag(S.faketrack, CHANNELFLAG_PAUSED, true)
	elseif CDAudio_SysPause() == -1 then
		return
	end

	S.wasPlaying = S.cdPlaying
	S.cdPlaying = false
end

-- port: cd_shared.c CDAudio_Resume L408-418 @xonotic-v0.8.6
function cd_shared.CDAudio_Resume()
	if not S.enabled or S.cdPlaying or not S.wasPlaying then
		return
	end

	if S.faketrack ~= -1 then
		snd().S_SetChannelFlag(S.faketrack, CHANNELFLAG_PAUSED, false)
	elseif CDAudio_SysResume() == -1 then
		return
	end
	S.cdPlaying = true
end

-- port: cd_shared.c CD_f L420-569 @xonotic-v0.8.6
local function CD_f()
	local command
	local ret
	local function is(s: string): boolean
		return libc.strcasecmp(command, s) == 0
	end

	command = cmd.Cmd_Argv(1)

	if not is("remap") then
		snd().Host_StartVideo()
	end

	if is("on") then
		S.enabled = true
		return
	end

	if is("off") then
		cd_shared.CDAudio_Stop()
		S.enabled = false
		return
	end

	if is("reset") then
		S.enabled = true
		cd_shared.CDAudio_Stop()
		for n = 0, MAXTRACKS - 1 do
			S.remap[n] = "" -- empty string, that is, unremapped
		end
		CDAudio_GetAudioDiskInfo()
		return
	end

	if is("rescan") then
		cd_shared.CDAudio_Shutdown()
		cd_shared.CDAudio_Startup()
		return
	end

	if is("remap") then
		ret = cmd.Cmd_Argc() - 2
		if ret <= 0 then
			for n = 1, MAXTRACKS - 1 do
				if S.remap[n] ~= "" then
					Con_Printf("  %u -> %s\n", n, S.remap[n])
				end
			end
			return
		end
		for n = 1, ret do
			-- strlcpy(remap[n], Cmd_Argv(n+1), sizeof(*remap)) (n can pass MAXTRACKS - 1 in C: out of bounds)
			S.remap[n] = string.sub(cmd.Cmd_Argv(n + 1), 1, MAX_QPATH - 1)
		end
		return
	end

	if is("close") then
		CDAudio_CloseDoor()
		return
	end

	if is("play") then
		if cv.music_playlist_index.integer >= 0 then
			return
		end
		cd_shared.CDAudio_Play_byName(
			cmd.Cmd_Argv(2),
			false,
			true,
			if cmd.Cmd_Argc() > 3 then libc.atof(cmd.Cmd_Argv(3)) else 0
		)
		return
	end

	if is("loop") then
		if cv.music_playlist_index.integer >= 0 then
			return
		end
		cd_shared.CDAudio_Play_byName(
			cmd.Cmd_Argv(2),
			true,
			true,
			if cmd.Cmd_Argc() > 3 then libc.atof(cmd.Cmd_Argv(3)) else 0
		)
		return
	end

	if is("stop") then
		if cv.music_playlist_index.integer >= 0 then
			return
		end
		cd_shared.CDAudio_Stop()
		return
	end

	if is("pause") then
		if cv.music_playlist_index.integer >= 0 then
			return
		end
		cd_shared.CDAudio_Pause()
		return
	end

	if is("resume") then
		if cv.music_playlist_index.integer >= 0 then
			return
		end
		cd_shared.CDAudio_Resume()
		return
	end

	if is("eject") then
		if S.faketrack == -1 then
			cd_shared.CDAudio_Stop()
		end
		CDAudio_Eject()
		S.cdValid = false
		return
	end

	if is("info") then
		CDAudio_GetAudioDiskInfo()
		if S.cdValid then
			Con_Printf("%u tracks on CD.\n", S.maxTrack)
		else
			Con_Print("No CD in player.\n")
		end
		if S.cdPlaying then
			Con_Printf("Currently %s track %u\n", if S.cdPlayLooping then "looping" else "playing", S.cdPlayTrack)
		elseif S.wasPlaying then
			Con_Printf("Paused %s track %u\n", if S.cdPlayLooping then "looping" else "playing", S.cdPlayTrack)
		end
		if S.cdvolume >= 0 then
			Con_Printf("Volume is %f\n", S.cdvolume)
		else
			Con_Printf("Can't get CD volume\n")
		end
		return
	end

	Con_Printf("CD commands:\n")
	Con_Printf("cd on - enables CD audio system\n")
	Con_Printf("cd off - stops and disables CD audio system\n")
	Con_Printf("cd reset - resets CD audio system (clears track remapping and re-reads disc information)\n")
	Con_Printf("cd rescan - rescans disks in drives (to use another disc)\n")
	Con_Printf(
		"cd remap <remap1> [remap2] [remap3] [...] - chooses (possibly emulated) CD tracks to play when a map asks for a particular track, this has many uses\n"
	)
	Con_Printf("cd close - closes CD tray\n")
	Con_Printf("cd eject - stops playing music and opens CD tray to allow you to change disc\n")
	Con_Printf("cd play <tracknumber> <startposition> - plays selected track in remapping table\n")
	Con_Printf("cd loop <tracknumber> <startposition> - plays and repeats selected track in remapping table\n")
	Con_Printf("cd stop - stops playing current CD track\n")
	Con_Printf("cd pause - pauses CD playback\n")
	Con_Printf("cd resume - unpauses CD playback\n")
	Con_Printf("cd info - prints basic disc information (number of tracks, currently playing track, volume level)\n")
end
cd_shared.CD_f = CD_f

-- port: cd_shared.c CDAudio_SetVolume L571-593 @xonotic-v0.8.6
local function CDAudio_SetVolume(newvol: number)
	-- If the volume hasn't changed
	if newvol == S.cdvolume then
		return
	end

	-- If the CD has been muted
	if newvol == 0.0 then
		cd_shared.CDAudio_Pause()
	else
		-- If the CD has been unmuted
		if S.cdvolume == 0.0 then
			cd_shared.CDAudio_Resume()
		end

		if S.faketrack ~= -1 then
			snd().S_SetChannelVolume(S.faketrack, newvol)
		else
			CDAudio_SysSetVolume(R(newvol * snd().cv.mastervolume.value))
		end
	end

	S.cdvolume = newvol
end

-- port: cd_shared.c CDAudio_StopPlaylistTrack L595-605 @xonotic-v0.8.6
function cd_shared.CDAudio_StopPlaylistTrack()
	local a = S.music_playlist_active
	if a >= 0 and a < MAX_PLAYLISTS and cv.music_playlist_sampleposition[a].value >= 0 then
		-- save position for resume
		local position = cd_shared.CDAudio_GetPosition()
		cvar.Cvar_SetValueQuick(cv.music_playlist_sampleposition[a], if position >= 0 then position else 0)
	end
	S.music_playlist_active = -1
	S.music_playlist_playing = 0 -- not playing
end

-- port: cd_shared.c CDAudio_StartPlaylist L607-680 @xonotic-v0.8.6
function cd_shared.CDAudio_StartPlaylist(resume: boolean)
	local list
	local t
	local index
	local current
	local randomplay
	local count
	local listindex
	local position
	local trackname
	cd_shared.CDAudio_Stop()
	index = cv.music_playlist_index.integer
	if index >= 0 and index < MAX_PLAYLISTS and bgmvolume().value > 0 then
		list = cv.music_playlist_list[index].string.str
		current = cv.music_playlist_current[index].integer
		randomplay = cv.music_playlist_random[index].integer
		position = cv.music_playlist_sampleposition[index].value
		count = 0
		trackname = ""
		if list and list ~= "" then
			t = 1
			while true do
				local ok
				ok, t = common.COM_ParseToken_Console(list, t)
				if not ok then
					break
				end
				-- if we don't find the desired track, use the first one
				if count == 0 then
					trackname = string.sub(common.com_token, 1, MAX_QPATH - 1)
				end
				count += 1
			end
		end
		if count > 0 then
			-- position < 0 means never resume track
			if position < 0 then
				position = 0
			end
			-- advance to next track in playlist if the last one ended
			if not resume then
				position = 0
				current += 1
				if randomplay ~= 0 then
					current = libc.toint(lazy("prvm_cmds").lhrandom(0, count))
				end
			end
			-- wrap playlist position if needed
			if current >= count then
				current = 0
			end
			-- set current
			cvar.Cvar_SetValueQuick(cv.music_playlist_current[index], current)
			-- get the Nth trackname
			if current >= 0 and current < count then
				listindex = 0
				t = 1
				while true do
					local ok
					ok, t = common.COM_ParseToken_Console(list, t)
					if not ok then
						break
					end
					if listindex == current then
						trackname = string.sub(common.com_token, 1, MAX_QPATH - 1)
						break
					end
					listindex += 1
				end
			end
			if trackname ~= "" then
				cd_shared.CDAudio_Play_byName(trackname, false, false, position)
				if S.faketrack ~= -1 then
					S.music_playlist_active = index
				end
			end
		end
	end
	S.music_playlist_playing = if S.music_playlist_active >= 0 then 1 else -1
end

-- port: cd_shared.c CDAudio_Update L682-705 @xonotic-v0.8.6
function cd_shared.CDAudio_Update()
	if not S.enabled then
		return
	end

	CDAudio_SetVolume(bgmvolume().value)
	if S.music_playlist_playing > 0 and cd_shared.CDAudio_GetPosition() < 0 then
		-- this track ended, start a new track from the beginning
		cd_shared.CDAudio_StartPlaylist(false)
		S.lastplaylist = cv.music_playlist_index.integer
	elseif
		S.lastplaylist ~= cv.music_playlist_index.integer
		or (bgmvolume().value > 0 and S.music_playlist_playing == 0 and cv.music_playlist_index.integer >= 0)
	then
		-- active playlist changed, save position and switch track
		cd_shared.CDAudio_StartPlaylist(true)
		S.lastplaylist = cv.music_playlist_index.integer
	end

	if S.faketrack == -1 and cv.cdaudio.integer ~= 0 and bgmvolume().value ~= 0 then
		CDAudio_SysUpdate()
	end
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

-- port: cd_shared.c CDAudio_Init L707-742 @xonotic-v0.8.6
function cd_shared.CDAudio_Init(): number
	-- (the file's statics and cvar_t records of a fresh process)
	newcvars()
	resetstate()

	if lazy("client").cls.state == lazy("client").ca_dedicated then
		return -1
	end

	-- COMMANDLINEOPTION: Sound: -nocdaudio disables CD audio support
	if COM_CheckParm("-nocdaudio") ~= 0 then
		return -1
	end

	CDAudio_SysInit()

	for i = 0, MAXTRACKS - 1 do
		S.remap[i] = ""
	end

	cvar.Cvar_RegisterVariable(cv.cdaudio)
	cvar.Cvar_RegisterVariable(cv.cdaudioinitialized)
	cvar.Cvar_SetValueQuick(cv.cdaudioinitialized, 1)
	S.enabled = true

	cvar.Cvar_RegisterVariable(cv.music_playlist_index)
	for i = 0, MAX_PLAYLISTS - 1 do
		cvar.Cvar_RegisterVariable(cv.music_playlist_list[i])
		cvar.Cvar_RegisterVariable(cv.music_playlist_current[i])
		cvar.Cvar_RegisterVariable(cv.music_playlist_random[i])
		cvar.Cvar_RegisterVariable(cv.music_playlist_sampleposition[i])
	end

	cmd.Cmd_AddCommand(
		"cd",
		CD_f,
		"execute a CD drive command (cd on/off/reset/remap/close/play/loop/stop/pause/resume/eject/info) - use cd by itself for usage"
	)

	return 0
end

-- port: cd_shared.c CDAudio_Startup L744-771 @xonotic-v0.8.6
function cd_shared.CDAudio_Startup(): number
	if COM_CheckParm("-nocdaudio") ~= 0 then
		return -1
	end

	CDAudio_SysStartup()

	if CDAudio_GetAudioDiskInfo() ~= 0 then
		Con_Print("CDAudio_Init: No CD in player.\n")
		S.cdValid = false
	end

	S.saved_vol = CDAudio_SysGetVolume()
	if S.saved_vol < 0.0 then
		Con_Print("Can't get initial CD volume\n")
		S.saved_vol = 1.0
	else
		Con_Printf("Initial CD volume: %g\n", S.saved_vol)
	end

	S.initialized = true

	Con_Print("CD Audio Initialized\n")

	return 0
end

-- port: cd_shared.c CDAudio_Shutdown L773-783 @xonotic-v0.8.6
function cd_shared.CDAudio_Shutdown()
	if not S.initialized then
		return
	end

	CDAudio_SysSetVolume(S.saved_vol)

	cd_shared.CDAudio_Stop()
	CDAudio_SysShutdown()
	S.initialized = false
end

return cd_shared
