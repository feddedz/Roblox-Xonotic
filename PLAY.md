# How to run the game in Roblox Studio (state: 2026-12-03)

This runs the ported Xonotic server and client together inside Studio and shows the player's own view:
map, models, HUD, sound, particles. It is a test rig, not the finished game (see "What is missing").

## What you need once
- The game data and compiled game code on this PC (already there on the owner's PC: `work/vfs-high`,
  `game/generated/`). On another PC: see CLAUDE.md "Session protocol" step 1, then
  `python tools/qcaot/compile.py work/vfs-high/progs.dat game/generated/progs` and the same for `csprogs.dat`,
  and `python tools/pk3/pack_runtime.py --also work/studio/botmatch_files.txt --also work/studio/clientmatch_files.txt`.
- Roblox Studio, signed in.
- About 3 GB of free memory. Close other Studio windows, browsers and games first.

## Run it (works: checked in Studio on 2026-12-01 and 2026-12-02)
1. Build the place file (PowerShell, in this folder):

   ```powershell
   $env:PATH = "$env:USERPROFILE\.rokit\bin;$env:PATH"; rojo build studio-clientview.project.json -o work/studio/clientview.rbxl
   ```

2. Double-click `work/studio/clientview.rbxl`. It opens in Studio as a local file (nothing is uploaded; do not publish it).
3. In Studio open View → Command Bar, paste this line and press Enter:

   ```lua
   require(game.ReplicatedStorage.ClientView.Run).start({ input = true })
   ```

4. Wait about a minute and a half. The 3D view switches to the player's eyes on the map "stormkeep".
5. Click inside the 3D view. W A S D = move, mouse = look, left click = fire, Space = jump (and respawn after a death).
6. To stop: `require(game.ReplicatedStorage.ClientView.Run).stop()` in the command bar, or close the window
   without saving.

Options: `start({ input = true, bots = 0 })` for an empty map, `start({ spectate = true })` to watch the bots.
Progress and numbers are attributes of `Workspace.XonoticScene` (Status, Error, Frames, HostFrameMs ...).

## The Play button (not working on a small PC yet)
`studio-play.project.json` → `work/studio/xonotic-play.rbxl` starts the same thing from Studio's Play button
(everything runs on the Roblox client). On the owner's 7.7 GB laptop it stops with "not enough memory" while
loading models, because Play mode keeps the game data twice (server and client side). It needs the memory
work listed below, or a PC with more memory.

## What is missing (the honest list)
- Lighting: the map's baked lighting, model shading, glow and shine are not drawn (flat light).
- Text: the HUD uses a stand-in font (Roblox cannot load the game's fonts; HANDOFF Q-015).
- No sky from the game, no fog, no decals, no explosion shells or beams; additive effects look flatter.
- 23 small textures have no image (shell casings, some sprites); thin white lines can appear in fights.
- The main menu, the console, gamepad and touch input are not ported.
- Speed and memory: about 50-170 ms per frame and 1.5-1.7 GB on the owner's laptop. The game files are
  stored as text modules inside the place (about 100 MB), which is also why the place cannot be published.
- A real multiplayer split (server and separate players over Roblox networking) is built and tested in
  pieces (`studio-nettest.project.json`) but the full client does not run that way yet.
- Whether keyboard and mouse reach the game in Studio's edit mode has not been confirmed by a person yet.

Everything else — what is proven identical to the original, what is open, and the owner's pending
decisions — is in `HANDOFF.md` and `docs/log/`.
