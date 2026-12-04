# 2026-11-27 Claude-Quartz — STUDIO-BOTMATCH

## Goal
Run the stormkeep bot match (M4-CLIENT) inside Roblox Studio and look at it: first time the ported server
runs in the real Roblox Luau VM, first picture of it.

## Done
- **Packer:** `tools/pk3/pack_runtime.py --also LISTFILE` packs extra files next to the default set (output
  without the option is byte-identical to before). `tools/studio/list_botmatch_files.luau` records what the
  match reads: 756 files, 102.8 MB (496 models, 186 shader scripts, 34 map files; biggest: progs.dat 6.7 MB,
  spider.dpm 4.8, stormkeep.bsp 4.2). Packed: 1,125 files, 141 MB in 1,461 modules.
- **tools/studio/botmatch/BotMatch.luau** (Helper N): boot + frame stepping with dependencies passed in, so
  the same file runs under Lune and as a ModuleScript. Boot is time-sliced: the provider's load, the console
  sink, the QC chunk loader and `model_alias.Mod_Skeletal_AnimateVertices_Generic` (wrapped through the
  module table, no engine edit) call `yield` every ~0.5 s. Longest stretch without a yield point: ~1 s
  (was 12.4 s in Mod_Alias_CalculateBoundingBox of spider.dpm before the wrap).
- **Packed = disk:** two Lune runs (seed 12345, QC time() pinned), 1,500 frames, bot origins every 50
  frames: identical. `tests/integration/sv_botmatch_packed.test.luau` boots from the packed data (skips
  without it).
- **tools/studio/botmatch/ServerView.luau + Run.luau** (debug view, NOT the renderer): sv.worldmodel's
  surfaces as textured MeshParts (EditableMesh), brush-model entities as their surfaces, every other edict
  with a model as its bounding box, players with name + health; chase camera; flat ambient light.
- **In Studio** (`studio-botmatch.project.json` → 84 MB .rbxl, opened as a local file, edit mode,
  `require(game.ReplicatedStorage.BotMatch.Run).start()`): boot 95.5 s, map 37,638 triangles in 47 parts,
  all 47 with their texture; 3,390+ frames without an error, 4 bots moving, taking damage and picking up
  items; server frame + view 4-15 ms; Luau heap 1.96 GB (G-060). Screenshots: work/studio/botmatch_*.jpg.

## Files changed
tools/pk3/pack_runtime.py, tools/studio/list_botmatch_files.luau, tools/studio/botmatch/{BotMatch,ServerView,
Run}.luau, tests/integration/sv_botmatch_packed.test.luau, studio-botmatch.project.json, HANDOFF.md,
docs/log/.

## Tests run and results
- `lune run tests/run.luau sv_botmatch_packed`: PASS, 9 checks (Helper N; 600 frames, 144 yields).
- stylua / selene clean (engine platform tests game tools/studio). No engine file changed.
- Studio run as above (manual, through the Studio MCP).

## Diffs added or closed
None (debug tools only).

## Decisions
- The view runs in Studio **edit mode** (EditableMesh, Heartbeat and screen capture all work there); a
  server-made EditableMesh does not replicate to clients, so the real renderer must build meshes client-side.
- The match's files go into the place as base64 modules for now. This is a test rig: the game needs
  M1-RTVFS proper (models / maps as assets or a compact store), 141 MB of modules and a 1.96 GB heap are
  not shippable.

## Problems / dead ends
- An MCP `execute_luau` call that waits ~100 s times out; poll in calls of ≤ 25 s.
- Without flat ambient light the unlit map is nearly black (its light is in the lightmaps, not drawn here).
- game/generated/progs has CRLF line endings on Windows: c114.luau is 200,239 bytes on disk, but Studio
  counts 0 of 215 chunk modules over 199,999 characters (Rojo normalises line endings).

## Next step
1. M6 / M5 proper: netconn + protocol (SV_SendServerinfo, SV_WriteEntitiesToClient, csqc entities), then the
   client (cl_*, CSQC) and renderer ports, so a player joins and sees models, lightmaps and effects.
2. M1-RTVFS proper (memory: do not hold base64 and decoded copies; drop files after load).
3. Boot time in Roblox (95 s): skeletal bounding boxes of monster models dominate; QC chunk loading.
4. REF-DP bot-match frame-diff; C references for registry / SV_SpawnServer / client code.

---

# Part 2 — M6-SEND (same day)

## Goal
What the server sends to a real client: the entity-frame encoders of protocol.c and the send side of sv_main.c.

## Done
- **engine/protocol.luau** (Helper P): protocol table, defaultstate / entity_state_t, CSQC entity frames
  (EntityFrameCSQC_*), stats (Protocol_UpdateClientStats, Protocol_WriteStatsReliable), DP5+ entity frames
  (EntityFrame5_AllocDatabase .. EntityFrame5_WriteFrame, EntityState5_WriteUpdate / DeltaBits / Priority).
  C reference `tools/testgen/protocol_vectors.c` → `tests/vectors/protocol.tsv` (9.5 MB, equal to the Testgen
  artifact by hash): 7,747 checks, all identical. NOT YET PORTED (logged): EntityFrameQuake_WriteFrame,
  EntityState_Write*, EntityFrame_* (DP1-3), EntityFrame4_* write sides; all client readers.
- **engine/sv_main.luau** (Helper Q): SV_SendServerinfo, SV_PrepareEntityForSending / EntitiesForSending,
  SV_CanSeeBox, SV_MarkWriteEntityStateToClient, SV_AddCameraEyes, SV_WriteEntitiesToClient,
  SV_WriteClientdataToMessage, SV_WriteUnreliableMessages, SV_SendClientDatagram, SV_Prepare_CSQC; csqc upkeep
  in SVVM_free_edict. host_cmd.luau: Host_PreSpawn_f / Host_Spawn_f / Host_Begin_f as
  `host_cmd.CLIENTCOMMANDS` (nothing calls them yet: SV_ReadClientMessage is not ported).
- NetConn is a hook table: `sv_main.netconn = { NetConn_CanSend, NetConn_SendUnreliableMessage }`,
  `sv_main.lhnet = { LHNETADDRESS_GetAddressType }` (nil = logged once; msg.data is reused every frame).
- **Fake client on the stormkeep bot match** (tests/integration/sv_send_client.test.luau): serverinfo
  (protocol 3504, 311 models, 434 sounds, csqc progs info) as a 21,762-byte reliable message, prespawn /
  spawn / begin run, then a datagram every frame for 200 frames: max 1,399 bytes (limit 1,400), average 135;
  per frame ~196 send entities, ~121 visible, 4 entity states + ~117 csqc entities to the encoders.
- C quirks kept (list in the helpers' reports): qsort with swapped count / size in EntityFrame5_LostFrame
  (no-op), csqcentityversion as unsigned char, RENDER_LOWPRECISION against the previous client's entity
  number, SV_AddCameraEyes off-by-one, host_client->ping where client->ping is meant.

## Files changed
engine/protocol.luau (new), engine/sv_main.luau, engine/server.luau, engine/host_cmd.luau,
tools/testgen/protocol_vectors.{c,sh}, .github/workflows/testgen.yml, tests/vectors/protocol.tsv,
tests/unit/{protocol_ref,sv_send}.test.luau, tests/integration/sv_send_client.test.luau.

## Tests run and results
- unit folder: 28 files, 0 failed (protocol_ref 7,747; sv_send 89). sv_send_client 42 checks, sv_botmatch
  (600 frames) 13 checks, sv_spawnserver pass. stylua / selene clean, check_port_lines 0 wrong.
- sv_botmatch with BOTMATCH_FRAMES below ~450 fails "every bot moves" (warmup): use 600 or more.

## Problems / dead ends
- Not checked against C: the send side of sv_main.c (next: a Testgen generator around sv_main.c, as for
  sv_phys.c). Custom stats (VM_SV_UpdateCustomStats) are not filled in: the HUD needs them.
- No PVS culling yet (Mod_Q1BSP_FatPVS, FindBoxClusters); progs crc sent as 0 (prog->filecrc).

## Next step
1. netconn.c on RemoteEvents (platform/net) + SV_ReadClientMessage / SV_ExecuteClientMoves (sv_user.c), so a
   connection can sign on and move by packets; VM_SV_UpdateCustomStats, FatPVS, filecrc, SV_SetIdealPitch.
2. C reference for the send side. 3. Client: cl_parse.c + cl_ents*.c readers, CSQC VM (csprogs.c,
   clvm_cmds.c), then the renderer.
---

# Part 3 — M6-CONN (2026-11-28)

## Goal
The connection layer (netconn.c, lhnet.c, server side) and reading what a client sends (sv_user.c).

## Done
- **engine/netconn.luau, engine/lhnet.luau** (Helper S): packet layer (NetConn_SendUnreliableMessage and
  NetConn_ReceivedMessage NQ/DP branches complete: fragments, acks, resend, rate / burst), sockets,
  challenge / status responses, NetConn_ServerParsePacket (getchallenge, connect, getinfo / getstatus,
  CCREQ_*, routing to SV_ReadClientMessage), NetConn_ServerFrame, Heartbeat, net_stats; crypto entry points
  as a build without d0_blind_id; lhnet addresses + the loopback packet list. C reference
  `tools/testgen/netconn_vectors.c` → `tests/vectors/netconn.tsv`: 6,921 rows, all identical.
  NOT YET PORTED (logged): QW branches, rcon / srcon, authenticated crypto, DNS / IPv6, the whole client side.
- **Socket backend for Roblox** = `lhnet.backend = { open(address) -> handle?, err?; close(handle);
  read(handle, buf, maxlen, address) -> n; write(handle, buf, len, address) -> n }` (to be implemented by
  platform/net on RemoteEvents). Without it INET sockets open, read nothing and swallow writes.
- **engine/sv_user.luau** (Helper R): SV_SetIdealPitch, SV_ReadClientMove, SV_ExecuteClientMoves,
  SV_FrameLost / Ack, SV_ReadClientMessage (all clc_ cases). **common.luau:** MSG_BeginReading + all
  MSG_Read* (sizebuf fields readcount / badread). **svvm_cmds.luau:** VM_SV_UpdateCustomStats.
  **prvm_edict.luau:** prog.filecrc. **model_brush.luau:** Mod_Q1BSP_FatPVS, Mod_Q1BSP_FindBoxClusters.
  host_cmd.Host_InitClientCommands (client-source command table; prespawn / spawn / begin wired).
- host.luau: NetConn_Init, UpdateSockets, ServerFrame, Heartbeat in the host frame; SV_DropClient sends
  svc_disconnect and closes the connection. sv_main.luau: NetConn_OpenServerPorts in SV_SpawnServer.
- **End to end over loopback** (tests/integration/netconn_client.test.luau): getchallenge → connect →
  accept; serverinfo (21,766 bytes, 22 fragments); prespawn / spawn / begin as reliable stringcmds; then
  150 frames of clc_move + clc_ackframe: 152 datagrams, 147 reliable messages, no loss. With clc_move
  through SV_ReadClientMessage (sv_readclient_match): the client's player walks 3,678 units, 80 custom
  stats non-zero, PVS culls ~14 entities per frame.

## Files changed
engine/{netconn,lhnet}.luau (new), engine/{sv_user,common,svvm_cmds,prvm_edict,model_brush,cmd,host_cmd,host,
sv_main}.luau, tools/testgen/netconn_vectors.{c,sh}, .github/workflows/testgen.yml, tests/vectors/netconn.tsv,
tests/unit/{netconn_ref,msg_read,sv_readclient,pvs,sv_send}.test.luau,
tests/integration/{netconn_client,sv_readclient_match}.test.luau.

## Tests run and results
Full suite with BOTMATCH_FRAMES=600: see the PR (all files pass). netconn_ref 6,922 checks, msg_read 129,
sv_readclient 100, pvs 27, netconn_client 27, sv_readclient_match 26. tests/unit/sv_send switches
SV_SetIdealPitch off (its synthetic server has no world to trace).

## Problems / dead ends
- Things the loopback client showed, to look at next: `name` / `rate` stringcmds have no effect yet
  (Host_Name_f, Host_Rate_f ... not ported: the player stays "unconnected"); 149 of 151 datagrams carry
  svc_setangle and a small reliable message goes out every frame (check against the real engine: may be
  normal for Xonotic's QC during the first seconds, may be a bug).
- Not checked against C: sv_user.c, the sv_main.c send side, FatPVS (unit tests only).
- All loopback peers share one connect-flood slot (C quirk): a second local client within 5 s is dropped.

## Next step
1. platform/net: the `lhnet.backend` on RemoteEvents (server + client ends), then run it in Studio.
2. Host_Name_f / Color_f / Rate_f / Playermodel_f / Playerskin_f; the setangle / per-frame reliable question.
3. Client: cl_parse.c, cl_ents*.c readers, cl_input.c, CSQC VM (csprogs.c, clvm_cmds.c), then the renderer.
4. C reference for sv_user.c and the send side.
---

# Part 4 — M6-RBXNET + M5-CLCORE (2026-11-28)

## Goal
Packets over Roblox remotes, and the client's connection spine.

## Done
- **platform/net** (Helper T; G-061): `lhnet.backend` on ONE UnreliableRemoteEvent
  (ReplicatedStorage.XonoticNet), both directions. Datagram → chunks of at most 900 bytes (7-byte header:
  magic, packet id, index, count, port), reassembled in any order, an incomplete packet dropped whole after
  1 s (what IP fragmentation does). Server 10.0.0.1, players 10.64.0.0 + n : 40000 (n never reused; the
  sender is always the Player the event came from). Server-side validation, per-player budgets (300 fires/s,
  128 KiB/s), bounded receive queue (256 datagrams / 212,992 bytes, new datagram dropped when full).
  `platform/net/roblox.luau` is the only file touching `game:`; `fake.luau` is the Lune stand-in.
- **In Studio** (studio-nettest.project.json → nettest.rbxl, Play mode, engine from origin/main): the
  Roblox client (tools/studio/nettest/SignonClient.luau, a scripted test client) got challenge → accept →
  serverinfo (21,690 bytes) → in game; 163 datagrams at ~30 per second, largest packet 1,408 bytes, 0 dropped,
  0 malformed, 0 resends. Server: boot 155 s (another place was running a play test on the same PC), frame
  18.7 ms, 4 bots + 1 client.
- **engine/protocol.luau client readers** (Helper U): EntityFrameQuake_ReadEntity / ISeeDeadEntities,
  EntityState_ReadExtendBits / ReadFields, EntityState5_ReadUpdate, EntityFrame5_CL_ReadFrame. C reference
  `tools/testgen/protocolcl_vectors.c` → tests/vectors/protocolcl.tsv (13.4 MB, equal to the Testgen artifact):
  32,043 checks identical. NOT YET PORTED: EntityFrame_CL_ReadFrame, EntityFrame4_CL_ReadFrame (DP1-4), QW.
- **Client spine** (Helper V): engine/client.luau (cls / cl; cl.entities[i] 0-based C index),
  engine/cl_main.luau (cvars, CL_ClearState, CL_Disconnect, CL_EstablishConnection, CL_ExpandEntities,
  CL_Init), engine/cl_parse.luau (the full NQ/DP svc dispatcher; sound / particle / screen calls are
  `cl_parse.hooks.<CName>`), engine/cl_input.luau (CL_Input, CL_SendMove, CL_NewFrameReceived; input through
  `cl_input.hooks`), netconn client side (NetConn_ClientParsePacket, NetConn_ClientFrame,
  NetConn_ConnectionEstablished), host.Host_Client_Frame (host.c L935-1056), `connect` / `reconnect`,
  Cmd_ForwardToServer.
- **tests/integration/cl_signon.test.luau:** `connect local:1` → challenge, accept, serverinfo parsed by
  CL_ParseServerMessage (maxclients, world model, every model / sound precache name equal the server's),
  signon 1 and 2 answered by CL_SignonReply, cl.time follows svc_time.

## Problems / dead ends
- **A Xonotic server cannot be followed without the CSQC VM** (as in C, where it is a Host_Error): the reply
  to "spawn" carries svc_temp_entity with QC types before svc_signonnum 3, and every in-game datagram has
  svc_csqcentities before svc_entities. The parse of such a message ends there (logged NOT YET PORTED:
  CSQC_Parse_TempEntity / CSQC_ReadEntities), so signon 3 / 4 are not reached; the test stands in for signon
  3 (marked KNOWN GAP) and `CLSIGNON_STRICT=1` turns signon 4 into a hard check for when CSQC lands.
- `client.renderer_available = false` keeps cvar.cls_state_dedicated true on a non-dedicated host (the model
  loaders' renderer branches need R_SkinFrame_*): the client still loads models the server way.
- Q3BSP world models have no `Draw` set (model_brush gap; CL_BeginDownloads takes the download loop instead).
- Client-side NOT YET PORTED list of the run: see the goal test's output (S_*, SCR_*, CL_UpdateWorld,
  CL_VM_Init, IN_Move, V_StopPitchDrift, Curl_*, R_Modules_NewMap, ...).

## Files changed
platform/net/{init,roblox,fake}.luau, tools/studio/nettest/**, studio-nettest.project.json,
engine/{client,cl_main,cl_parse,cl_input}.luau (new), engine/{protocol,netconn,host,host_cmd,cmd}.luau,
tools/testgen/protocolcl_vectors.{c,sh}, .github/workflows/testgen.yml, tests/vectors/protocolcl.tsv,
tests/unit/{platform_net,protocolcl_ref,cl_parse,cl_input}.test.luau,
tests/integration/{platform_net_signon,cl_signon}.test.luau.

## Tests run and results
Full suite with BOTMATCH_FRAMES=600: all files pass (see PR). protocolcl_ref 32,043 checks, platform_net 90,
platform_net_signon 24, cl_parse 115, cl_input 43, cl_signon 21. Lint clean, check_port_lines 0 wrong.

## Next step
1. **M5-CSQC:** csprogs.c + clvm_cmds.c (the client QuakeC VM: CL_VM_Init, CSQC_ReadEntities,
   CSQC_Parse_TempEntity, CL_VM_UpdateView, input events), compiled csprogs (game/generated/csprogs is empty
   locally: `python tools/qcaot/compile.py work/vfs-high/csprogs.dat game/generated/csprogs`).
2. Host_Name_f / Color_f / Rate_f / Playermodel_f / Playerskin_f (server side of the userinfo commands).
3. The ported client through platform/net in Studio (replaces the scripted test client), then the renderer.
4. Boot time in Roblox (95-155 s) and memory; C reference for sv_user.c, the send side, cl_parse / cl_input.
---

# Part 5 — M5-CSQC + M4-CLCMD (2026-11-29)

## Goal
The client QuakeC VM, so the ported client can follow a Xonotic server; the server's client commands.

## Done
- **engine/csprogs.luau** (Helper W): all of csprogs.c (CL_VM_Init with the compiled csprogs through
  `csprogs.vm_setup_opts = { install, onStub }`, CLVM_* hooks, CSQC_ReadEntities, CL_VM_Parse_*, CL_VM_UpdateView,
  CSQC_AddRenderEdict, input events ...). CLVM_prog = `cvar.prvm_prog_list[1]`. **engine/cl_collision.luau:**
  all of cl_collision.c (CL_TraceBox / Line / Point equal the SV_ twins on 400 random traces).
- **engine/clvm_cmds.luau** (Helper X): `vm_cl_builtins` (644 entries, 311 non-NULL), every one ported: ~85
  pure state, ~80 with hooks for drawing / sound / particles / renderer (`clvm_cmds.hooks`, `prvm_cmds.hooks`,
  `cl_parse.hooks`: nil = NOT YET PORTED once + the value C gives when the subsystem is missing). 42 shared VM_*
  builtins added to prvm_cmds.luau as `prvm_cmds.CLIENT_BUILTINS` (the server table is unchanged).
- **Goal reached** (tests/integration/cl_signon.test.luau): CL_VM_Init loads csprogs.dat (crc 18349 = the
  server's), CSQC_Init runs, signon 1 / 2 / 3 / 4 at frames 24 / 26 / 27 / 28, then 300 in-game frames: 1,568
  CSQC_Ent_Update (210 new entities), 216 removes, server cmd.sequence 0 → 299 and latestframenum 0 → 300, the
  client's own player origin within 1/8 of the server's, 0 builtins hit as stubs, 0 QC warnings, 18.7 ms per
  frame for server + client.
- **engine/host_cmd.luau** (Helper Y): every Cmd_AddCommand_WithClientCommand function + status, ping(s), say /
  say_team / tell, name, playermodel / playerskin, color, rate, kill, pause, kick, give, changelevel, restart,
  user(s), fullserverinfo, fullinfo, setinfo, sendcvar, maxplayers. On the real match the connected client is
  "netclient" (was "unconnected"), rate 25000, colors 76 through QC SV_ChangeTeam, playermodel set.

## Files changed
engine/{csprogs,clvm_cmds,cl_collision}.luau (new), engine/{prvm_cmds,svvm_cmds,cl_parse,cl_main,client,host_cmd,
common,cmd}.luau, tests/unit/{clvm_cmds,cl_collision,host_clientcmd}.test.luau,
tests/integration/{cl_signon,sv_clientcmd_match}.test.luau.

## Tests run and results
Whole suite in one process, BOTMATCH_FRAMES=600: all files pass (see PR). clvm_cmds 172 checks, cl_collision 41,
host_clientcmd 172, sv_clientcmd_match 21, cl_signon 30+. Lint clean, check_port_lines 0 wrong.
Not checked against C: csprogs.c, clvm_cmds.c, cl_collision.c, host_cmd.c (unit + match tests only).

## Problems / dead ends
- CL_VM_UpdateView is ported but nothing calls it (the screen update is not ported), so CSQC_Think / Predraw /
  AddRenderEdict and all drawing builtins do not run in the frame yet. CL_VM_PreventInformationLeaks belongs
  in Host_Main_Frame before Cbuf_Frame (host.luau L685 comment) and is not called yet.
- cmd.luau's csqc command dispatch (CL_VM_ConsoleCommand) and Cmd_ClearCsqcFuncs are NOT YET PORTED: `cl_cmd`
  hits host.luau's stub (which prints every time, not once). cvar.luau does not send changed userinfo cvars
  (CL_SetInfo ... CVAR_NQUSERINFOHACK). `download` / `sv_startdownload` client commands (sv_main.c) are stubs.
- The test harness registers client cvars after the configs ran and re-applies `cl_movement 1` by hand.
- NOT YET PORTED lines of the goal run = the remaining client work: screen / renderer (CL_UpdateScreen,
  CL_UpdateWorld, R_Modules_NewMap, CL_UpdateRenderEntity, Draw_CachePic_Flags, DrawQ_*, Sbar_SortFrags),
  sound (S_Update, S_PrecacheSound, S_StaticSound, CDAudio_Play), input / view (IN_Move, V_StopPitchDrift,
  V_CalcRefdefUsing), collision cache, World_Start / physics, Curl_*.

## Next step
1. The frame the client draws: cl_screen.c CL_UpdateScreen → CL_VM_UpdateView → R_RenderView path with the
   Roblox renderer behind the hooks (platform/render): world surfaces, entity models, 2D HUD (DrawQ_*).
2. The ported client in Studio through platform/net (server + client DataModels), replacing the scripted client.
3. cmd.luau csqc commands, CL_SetInfo from cvars, CL_VM_PreventInformationLeaks call, view.c, input (platform/input).
4. C references: csprogs / clvm_cmds / cl_collision / host_cmd / sv_user / send side.
---

# Pause — 2026-11-29 (owner asked for a pausing point)

`main` is complete and green up to PR 21 (M5-CSQC + M4-CLCMD). The next round was started and stopped a few
minutes in; its partial files are a WIP commit on branch `M5-SCENE-render` (not merged, not tested):
- M5-SCENE (engine: engine/render.luau r_refdef, cl_screen.c frame path, view.c, cl_main.c lerp / relink
  functions, wiring CL_UpdateWorld / CL_UpdateScreen into Host_Client_Frame) — only an additive
  engine/matrixlib.luau edit exists.
- M5-RENDER (platform/render 3D backend: world + entity models from r_refdef as Roblox instances, camera;
  tools/studio/clientview harness; studio-clientview.project.json) — platform/render/coords.luau and
  skins.luau started.
- M7-DRAW2D (engine/gl_draw.luau + ft2 metric path + engine/sbar.luau; platform/render/draw2d.luau;
  tools/fonts metric extractor) — tools/fonts started.
The three tasks stay claimed by Claude-Quartz in HANDOFF §TASKS. To continue: resume the three helpers of
this session (their briefs are in the session transcript) or re-brief from the task descriptions above and
Part 5's "Next step".
Open owner decisions that will come up: an uploaded glyph-atlas image for exact HUD text (Roblox cannot load
the game's TTF fonts), and how animated models ship in a published game (runtime EditableMesh needs the
owner's account to be ID-verified with the Mesh / Image APIs enabled; uploading meshes is the alternative).
---

# Part 6 — M5-SCENE + M5-RENDER + M7-DRAW2D (2026-11-29 / 30)

## Goal
From "the client has the game state" to a drawn frame in Roblox: scene, 3D backend, 2D backend.

## Done
- **Engine scene path** (Helper A): engine/render.luau (`r_refdef` with the render.h members, the 168
  gl_rmain.c cvars, Render_Init, R_UpdateVariables, R_RenderView → `render.backend.*`, palette.c tables; no
  visibility culling: Roblox draws what exists), engine/cl_screen.luau (CL_UpdateScreen, SCR_DrawScreen: view
  size / fov / frustum, then CL_VM_UpdateView), engine/view.luau (all of view.c, trig through libm),
  cl_main.luau render side (CL_UpdateNetworkEntity lerp / tags / viewmodel, CL_Relink*, CSQC_RelinkAllEntities,
  CL_UpdateWorld, CL_UpdateEntityShading, beams / light flashes / temp entities). host.Host_Client_Frame calls
  CL_UpdateWorld + CL_UpdateScreen; CL_VM_PreventInformationLeaks before Cbuf_Frame. csprogs shares
  `render.r_refdef` / `render.vid`; the platform sets `render.vid.width / height`.
  In cl_signon: one R_RenderView per frame, 61 scene entities in the first view (items, weapons, brush models,
  the player model), view origin within 64 units of the player's eye, 22,631 2D calls in 300 frames.
- **platform/render 3D backend** (Helper B; G-062): coords.luau (Quake (x, y, z) → Roblox (x, z, −y) × SCALE,
  the one stud constant, provisional 0.1), skins.luau (image.c's name / extension order, companions kept),
  meshdata.luau, scene.luau: world MeshParts per texture (engine surface flags), brush submodels, alias models
  as shared (static) / pose (shared still pose) / private (per-entity, engine AnimateVertices, written only
  when the pose key changes) EditableMeshes, sprites as decals, camera + fov from r_refdef.view, the visibility
  flag rules of R_View_UpdateEntityVisible. Counters on Workspace.XonoticScene.
- **2D** (Helper C; G-063): engine/gl_draw.luau (gl_draw.c logic complete: cachepics, fonts, loadfont, the
  DrawQ_String color-code state machine; ft2.c metric path with metrics from the font tables via
  tools/fonts/extract_metrics.py), engine/sbar.luau (Sbar_SortFrags, ShowFPS, the parts of Sbar_Draw that run
  with CSQC), platform/render/draw2d.luau (pooled ScreenGui primitives, a property is written only when it
  changed; glyphs placed at the engine's positions). tools/textures/pic_sizes.py → game/generated/picsizes
  (2,634 images), tools/fonts/make_atlas.py (builds glyph atlases, uploads nothing).
- **tools/studio/clientview** (Run.luau, ClientMatch.luau): server + ported client in one VM over loopback,
  both backends installed, boot order of a listen server (backends before CL_Init, CL_Init before `map`, so
  259 alias models load with skin frames). `studio-clientview.project.json` → 106 MB .rbxl.
  pack_runtime.py: generated provider releases base64 after decoding (`--reads` releases big files after their
  recorded number of loads). Lune run from packed data: boot 73 s, 58 entities drawn (55 shared alias, 2 brush,
  1 private), 47 world parts, 0.46 ms backend time per frame, ~300 2D primitives and ~30 GUI property writes
  per frame, heap ~2 GB.

## Files changed
engine/{render,cl_screen,view,gl_draw,sbar}.luau (new), engine/{cl_main,client,csprogs,host,matrixlib}.luau,
platform/render/{init,coords,skins,meshdata,scene,draw2d}.luau, tools/studio/clientview/**,
tools/studio/list_clientmatch_files.luau, studio-clientview.project.json, tools/pk3/pack_runtime.py,
tools/fonts/**, tools/textures/pic_sizes.py, tests/_lib/fakeroblox.luau,
tests/unit/{view,cl_entities,platform_render,gl_draw,platform_draw2d,sbar}.test.luau,
tests/integration/cl_signon.test.luau.

## Decisions
- No port of DarkPlaces' visibility culling (PVS / frustum / trace): the engine hands the whole scene to
  the backend. The renderer's flag rules (EXTERIORMODEL, VIEWMODEL, NODRAW) are kept.
- Text: the engine computes every glyph's position and size; the backend only draws the shape. Stock font
  until the owner decides Q-015.
- The owner's laptop has 7.7 GB RAM: helpers run one at a time, one Lune process at a time.

## Problems / dead ends
- Visual gaps (each logs NOT YET PORTED once): lightmaps (flat light), dynamic lights, model lighting
  (R_CompleteLightPoint), sky, fog, particles, decals, beams, view blends, cubemaps, shader stages beyond the
  base texture, glow / gloss / normal maps, pants / shirt colours, additive and custom blending (drawn as
  alpha), alpha-JPEG merge, NODEPTHTEST (viewmodel can clip into walls), overbright colormod, embedded sprite
  pixels, per-corner 2D colours, 2D blend modes, exact glyph shapes.
- A CSQC gib (models/gibs/chunk.mdl) was thousands of units outside the map about 21 times in 300 frames:
  CSQC's own client physics, possibly a cl_collision gap (to check).
- FreeType's autohinter is not reproduced: advances can differ by ~1 px (186 of 3,135 ASCII advances in a
  proxy comparison). `stringwidth` pins in tests are NOT verified against the real engine.
- The place is 106 MB (base64 module sources are the bulk): over the 100 MB publish limit; fine as a local
  file. 223 .ogg files are really read by CSQC (VM_fopen), so they stay packed.
- pack_runtime.py `--reads` (release a file after its recorded number of loads) is fragile: the packed data then only fits the recorded run (sv_botmatch_packed failed on models/player/ignis.iqm being read once more). The shipped pack is made WITHOUT it; the safe saving (base64 dropped after decoding) stays.
- Not checked against C: render / cl_screen / view / cl_main render side / gl_draw / sbar (unit + match tests).

## Next step
1. Lightmaps (M1-LMAP: Mod_Q3BSP_LoadLightmaps + a second texture / vertex light in the backend), model
   lighting, sky. 2. Input (platform/input → cl_input.hooks, IN_Move, key binds) so a person can play.
3. The client in Play mode through platform/net (server and client DataModels; client-side data delivery).
4. Sound (snd_main.c + platform/sound), particles, prediction (CL_ClientMovement_Replay).
5. Place size / memory: denser encoding than base64 modules, release files after load.
---

# Part 7 — M5-INPUT (2026-12-01)

## Done
- **Studio run of the client view: not possible this night.** A new Studio process stops at
  `RBX::Studio::LoginDialog` (seen in %LOCALAPPDATA%\Roblox\logs\*_Studio_*_last.log): the owner must sign in.
  A window titled only "Roblox Studio" that never appears in the Studio MCP list = stuck on a dialog.
- **engine/keys.luau** (Helper D): all of keys.c in C order (key names checked against the C table, bind maps,
  every bind command, Key_Event routing for game / console / message / menu, edit and chat lines, history).
  `keys.key_dest` / `key_consoleactive` are the owners (cl_input aliases them). Unported callees are
  `keys.hooks` (console toggle / completion, clipboard, menu key event, CL_Video_KeyEvent).
- **engine/cl_input.luau:** KeyDown / KeyUp, every IN_*Down / Up, impulse, the bestweapon table.
  **engine/vid_shared.luau:** VID_Shared_Init cvars, VID_SetMouse, IN_Move (mouse → view angles), joystick
  logic over a state table; device calls on `vid_shared.backend`. cl_screen uses C's mouse-grab rules.
- **platform/input:** `input.install(env)`: 118 KeyCodes → K_* as vid_sdl.c's MapKey, mouse buttons / wheel,
  relative motion while grabbed, key auto-repeat, typed text through a TextBox (G-064). Touch / gamepad NOT
  YET PORTED.
- Init order: `host.Host_Init_Dedicated({ client = true })` runs VID_Shared_Init + Key_Init before the configs,
  as C's Host_Init does, so `bind` lines of the configs create real bindings (w / s / a / d, SPACE, MOUSE1 → +fire).
- **tests/integration/cl_play_input.test.luau** (only Key_Event and mouse deltas drive the client): +forward
  for 60 frames moves the player 720.7 units (682.9 along its yaw), the mouse turns it 89.962 of 90 degrees and
  the server's v_angle follows, +jump lifts it from z 152.0 to 194.3.

## Problems / dead ends
- **BUG-NOWEAPON:** +attack reaches the server (button0 set in 40 of 40 frames) but nothing fires: the
  player's `weapon` field is 0. Bots do get weapons. Suspects: the replicated client cvars (sendcvar /
  sentcvar: cl_weaponpriority ...), a client command still stubbed, the spawn path of a real client.
- Roblox reserved keys are undocumented (does Escape reach InputBegan?): to check in Studio.
---

# Part 8 — BUG-NOWEAPON (2026-12-01)

## Done (Helper E)
- **Root cause:** `cl_cmd` was still host.luau's NOT YET PORTED stub. Xonotic's client QC replicates its
  settings with `localcmd("cl_cmd sendcvar X")` (lib/replicate.qh) → `cmd sentcvar X ...` → server GetCvars.
  Without it the server's `cvar_cl_weaponpriority` stayed "", `w_getbestweapon` gave WEP_Null and
  W_WeaponFrame returned early. Bots pick weapons another way, so only a real client was affected. (The
  player's `.weapon` field being 0 is normal in 0.8.6: the weapon lives on the weapon entity.)
- **Ported:** prvm_edict.c PRVM_ProgFromString, PRVM_FriendlyProgFromString, PRVM_GameCommand and the
  sv_cmd / cl_cmd / menu_cmd wrappers; cmd.c's csqcfunc dispatch in Cmd_ExecuteString (CL_VM_ConsoleCommand
  first) and Cmd_ClearCsqcFuncs.
- **Client init as C:** `Host_Init_Dedicated{ client = true }` follows host.c (Host_ServerOptions client
  branch; Palette_Init, VID_Shared_Init, Render_Init, Key_Init, CL_Init before the configs), so
  xonotic-client.cfg sets the client cvars itself. Host_Map_f got its client lines (CL_Disconnect, key_dest,
  CL_EstablishConnection("local:1", -2)): a listen server's `map` connects by itself.
- **Proof** (tests/integration/cl_play_input.test.luau, firing is now a hard check): weapon priority reaches
  the server, shotgun selected, shells 15 → 13, projectile / effect entities appear, no QC warning. With the
  stub put back the test fails.
- **Not port bugs, traced to the QC:** (a) svc_setangle every frame only happens to a SPECTATOR
  (SpectateCopy sets fixangle each frame, client.qc L1774); the netconn_client test's scripted client presses
  attack as an observer and becomes one. While playing: 0 of 200 frames. (b) The far-away gibs are written
  by the SERVER: a Vortex hit sets the gib origin to the beam's end point (tracing.qc L271, player.qc L332),
  which can lie outside the map in real Xonotic too. Client gib physics is fine (new unit test).

## Problems / left open
- `Unknown command "cd"` / `"cl_particles_reloadeffects"`: CDAudio_Init and CL_Particles_Init are not ported,
  so their commands and cvars do not exist yet. CL_SetInfo userinfo propagation (cvar.c) not ported.
  Host_ShutdownServer in Host_Map_f not ported. The spectator's per-frame 14-byte reliable message is a QC
  temp entity (net id 108), not identified further.
---

# Part 9 — M8-SOUND (2026-12-01)

## Done (Helper F)
- **engine/snd_main.luau:** all of snd_main.c in C order (cvars, play / stopsound / soundlist commands, sfx
  list, SND_PickChannel, SND_Spatialize with every per-channel volume cvar, ReplayGain and the SPATIAL_*
  methods, S_StartSound*, static sounds, S_Update), plus metadata-only parts of snd_mem.c / snd_wav.c /
  snd_ogg.c and snd_mix.c's play-position bookkeeping. DarkPlaces' software mixer and the decoders are not
  ported: Roblox mixes. The mixer clock is simulated as the release's SDL2 callbacks (2,048 frames at 48 kHz),
  so positions, loops and ends fall on C's block boundaries (callbacks are tied to the client frame's
  realtime instead of running asynchronously).
- **engine/cd_shared.luau:** all of cd_shared.c (`cd` command, fake tracks from sound/cdtracks, playlists).
- **Backend** `snd_main.backend = { LoadSfx, FileExists, ChannelStart, ChannelUpdate, ChannelStop, Frame }`;
  **platform/sound** (G-065): one pooled voice per engine channel, the engine's own left / right volumes,
  pitch, loop regions, start offsets, pause; Roblox's distance model is not used.
- **tools/sounds/sound_info.py → game/generated/soundinfo:** rate / channels / frames / loop start /
  ReplayGain of 849 sound files read from the file headers as snd_wav.c / snd_ogg.c read them; 0 mismatches
  against assets/manifest/audio-plan.tsv.
- host.luau: S_Init + CDAudio_Init after Render_Init, S_Startup at the end of the client init, S_Update +
  CDAudio_Update in the client frame. All S_* / CDAudio_* hooks are set by `snd_main.install()`.
- cl_play_input run: 33 channel starts (15 static map sounds, music `sound/cdtracks/stairs.ogg` at 0.2386,
  spawn, footsteps, `weapons/shotgun_fire.wav` twice, ricochets and casings panned), 23 voices at peak, no
  `NOT YET PORTED: S_*` line left.

## Problems / left open
- PVS occlusion of sounds needs Mod_BSP_PointInLeaf (model_brush.luau): logged once, sounds behind walls are
  not halved yet. Video-capture sound not ported.
- Not heard yet: the Roblox side ran only against a fake env. Boot scripts must call
  `sound.install(sound.robloxEnv(soundinfo, audio_assets, {...}))` and the Rojo projects must map
  game/generated/soundinfo.
- Not checked against C: snd_main / cd_shared (unit + match tests; expected volumes derived by hand).
---

# Part 10 — M5-PARTICLES (2026-12-01)

## Done (Helper G)
- **engine/cl_particles.luau:** all of cl_particles.c in C order: particle types, the effectinfo.txt parser
  (745 effect blocks, 256 names after the 36 standard ones), CL_NewParticle, every EFFECT_* fallback branch,
  the effectinfo path (trails, counts, jitter, dlights → CL_AllocLightFlash), old decals, R_DrawParticles (the
  whole simulation: gravity, friction by contents, bounce and impact traces, fades), and the per-particle
  geometry of the draw callback as `ParticleQuad(p, out)` / `DecalQuad(d, out)` (5 orientations, 3 blend
  modes), the particle font layout and particles/particlefont.txt, meshqueue.c's transparent ordering.
  Random-argument evaluation order follows GCC x86-64 (right to left), as the release build.
- **engine/r_explosion.luau** (all of r_explosion.c + fractalnoisequick), **engine/r_lightning.luau** (beam
  geometry of CL_Beam_AddPolygons), **model_brush:** Mod_Q1BSP_PointInLeaf (sound PVS occlusion now works).
- R_DrawParticles runs in render.R_RenderView right after the backend drew world + models, in the order of
  gl_rmain.c L7364-7426 (decals, particles, explosions, then the sorted transparent list → backend.DrawFrame).
- **platform/render/particles.luau** (G-066): quads batched per (texture image, blend mode) in dynamic
  EditableMeshes of 4,096 quads, rewritten each frame with batch setters. Client view harness installs
  particles AND sound; studio-clientview.project.json maps platform/sound and game/generated/soundinfo.
- cl_play_input run: shotgun_impact x44, shotgun_muzzleflash x2, sparks x12, tr_bullet_weak x34,
  spawn_point_neutral x943; 722 particles alive at peak, 44 decal requests. Client-view driver (Lune, fake
  Roblox): boot 67 s, 37 particle quads per frame, 34 sound voices at peak, heap ~1.4 GB. Place 106.5 MB.

## Problems / left open
- **Particle font alpha (Q-016):** particlefont.jpg's alpha is a separate _alpha.jpg upload; without a merged
  RGBA image every particle is an opaque square. Additive and inverse-modulate blending do not exist on Roblox.
- NOT YET PORTED: R_DecalSystem_SplatEntities (the new decal system, Xonotic's default), explosion shell and
  lightning beam drawing (Mod_Mesh_*), fog on particles, generated particle textures, sRGB conversions.
- To check in Studio: whether vertex alpha and colour x texture render on a MeshPart at all.
- Not checked against C: cl_particles / r_explosion / r_lightning (unit tests with hand-derived values).
---

# Part 11 — M1-TEX-ALPHA (2026-12-01), prepared only: nothing uploaded

## Done (Helper H)
- image.c's rule, mirrored: the `_alpha` companion is tried only when the loaded file is a JPEG; alpha =
  byte 0 of the decoded BGRA pixel (blue); a companion that fails to decode or differs in size leaves the
  image opaque. The -high VFS has only .jpg textures (13,676), so no companion is shadowed.
- **tools/textures/merge_alpha.py** → work/textures/merged/*.png (3,681 lossless PNGs) + tracked
  assets/manifest/alpha-merge.tsv. Sources are the approved upload-ready bytes (sha256 checked); 56 pairs
  include a Roblox-safe replaced half (13 with only one half replaced, flagged). 692 pairs duplicate another
  merged image. To upload: 2,989 files, 766.5 MB; by role: base 1,478 (179 MB), norm 1,358, gloss 84, glow 63,
  reflect 3, shirt 2, pants 1. The renderer draws only the base layer today.
- Decoder: Pillow 12.3.0 with libjpeg-turbo 3.1.4.1 at libjpeg defaults; 0 differing bytes against Windows
  GDI+ on 8 files incl. the particle font. Not verifiable against the exact libjpeg Xonotic ships.
- **Review sheets:** tools/textures/merge_review.py → work/textures/merge_review/p001..p094.jpg + index.html
  (before | alpha | after on a checkerboard; flags R / H / L).
- **Upload side, not run:** `python tools/upload/upload_images.py --user-id 0 --set alpha-merge [--roles base]
  --batch 100 --dry-run` (no network). Rows are refused when a source is unreviewed or Rejected.
- **Runtime:** asset_index.py also writes platform/render/texture_merged.luau (`ids` empty, `hasalpha` from
  the files); skins.luau / draw2d.luau / particles.luau prefer a merged id when one exists. The five
  texture_assets*.luau files are byte-identical.

## Problems / left open
- 45 merged images are over 1024 px (30 at 2048x2048 incl. particles/particlefont): Q-002 (does Roblox
  downscale?) decides between single uploads (as the 248 originals over 1024 px) and tiling (plan: 158 tiles).
- gfx/menu/luminos/background_ingame: colour 1x1, alpha 4x4 after the content_fix4 replacement → C would
  reject the pair; real Xonotic merges the 1x1 originals. Needs a 4x4 merged image by decision.
- assets/manifest/texture-assets.tsv's state column is stale for 53 rows (asset_index.py --write would
  refresh it): separate commit.
- run_unattended.ps1 / .sh need a `--set` passthrough before the gated run.
## Review of the merged images (2026-12-01, the owner asked us to review)
- Reviewer helper viewed all 94 pages (2,989 tiles; duplicates share a tile): 2,987 ok, 0 hold, 2 fix-needed.
  Record: assets/manifest/alpha-merge-review.tsv (all 43 R / H rows + the 2 flagged), notes and zoom crops in
  work/textures/merge_review/.
- All 43 replaced-source images (35 R, 8 H) are clear of the reason they were replaced (blood splats → grey
  blobs, 'PILLS', 'CP', URL text, sun-cross lenses, pentagram ...): checked against the fix lists.
- **Fix-needed:** gfx/hud/luma/dom_icon_yellow and -highlighted (ring + equal-armed cross: the motif DIFF-010
  turned 45 degrees in the luminos / old skins; luma was missed and its halves are live). Q-017.
- Closest call left ok: gfx/menu/wickedx/background_ingame (#895): two tiny engraved pseudo-text lines,
  unreadable enlarged, identical to the approved live colour half.
- Technical: 9 merged images are fully transparent because their source mask is all black (#26, #36, #358,
  #512, #605, #773, #941, #1367, #2404); textures/terrain01x/ground/goopit_norm's colour half is a moss
  picture, not a normal map (source data oddity).
- Uploader gate added: `merged_review_held()`; a held image's identical duplicates are held too.
## Upload of the reviewed base set (2026-12-01, owner: "k post it pls don't get me banned")
- Gated uploader, batches of 100, `--set alpha-merge --roles base`: batch 1 alone first (100 ok, all approved),
  then the rest. Batches 1-7 uploaded 700 images; the gate stopped in the 7th on
  `gate: asset 102311624286025 REJECTED`. State read back afterwards: 699 Approved, 1 Rejected.
- The rejected image is gfx/hud/luminos_xhair/ammo_current_bg: 4x4, fully transparent (69-byte PNG). The
  reviewer had listed the 9 fully transparent merged images as "probably pointless to upload"; they were
  left in the set (my decision: a transparent image looked harmless). That was the mistake. All 9 are now
  held in alpha-merge-review.tsv (4 of them were already uploaded and approved).
- Not done: the remaining 773 base images; the merged-id table (texture_merged.luau) is still empty.- Later the same day the owner said to upload the rest: a local scan held 3 more blank-looking images (a 1x1 and two flat single-colour squares), then 770 images went up in 8 gated batches, all Approved. Totals: 1,470 merged uploads, 1,469 Approved, 1 Rejected. texture_merged.luau regenerated.

---

# Part 12 — M5-PREDICT (2026-12-01)

## Done (Helper J)
- engine/cl_input.luau: cl_clientmovement_state_t, CL_ClientMovement_Unstick, UpdateStatus, Move,
  Physics_Swim, CL_IsMoveInDirection, CL_GeomLerp, Physics_CPM_PM_Aircontrol, AdjustAirAccelQW, PM_Accelerate,
  PM_AirAccelerate, Physics_Walk, PlayerMove, PlayerMove_Frame, Replay. Both NOT YET PORTED hooks are gone.
- **C reference:** tools/testgen/clmove_vectors.c builds the real cl_input.c + cl_collision.c + collision
  code against a synthetic Q3BSP world (floor, walls, stairs, slopes, low ceiling, water / slime / lava,
  one network player) → tests/vectors/clmove.tsv. `clmove_ref: 4112 states, 13040 steps, 240 replays,
  0 mismatches` with Xonotic, CPMA, Warsow, Quake and random physics settings. Matched on the first run; three
  deliberately added extra roundings produced 629 mismatches, so the test does catch float errors.
- In real Xonotic the engine's replay is off (CSQC sets cl_movement_replay 0 and predicts the player with
  its own code through the runplayerphysics builtin = CL_ClientMovement_PlayerMove_Frame, now real). The play
  test forces one measured Replay per frame: prediction stays within one frame of movement of the server.
- Fixed on the way (found by the helper, fixed by Quartz): CL_AdjustAngles used the old 16-bit ANGLEMOD;
  0.8.6's mathlib.h L84 is `a - 360.0 * floor(a / 360.0)`.

## Problems
- The play test's predicted-vs-server comparison is about one frame of travel off while moving (measurement
  window, not physics): the bit-exact proof is clmove_ref. C quirks kept (water jump can never trigger with
  a zero hit mask; Unstick always uses the crouch box; ...): listed in the code comments.
---

# Part 13 — first run of the client view in real Studio (2026-12-01)

## Done
- The owner signed in to Studio; `work/studio/clientview.rbxl` opened as a local file (edit mode),
  `require(game.ReplicatedStorage.ClientView.Run).start()`. Numbers and findings: G-069.
- **Bug 1 (engine, fixed by Quartz):** the view pitched to -90 and the yaw span. With no input backend
  vid_sdl's IN_Move stick path read the cursor at (0, 0) every frame (x - win_half_width = -50): found by
  trapping writes to cl.viewangles (cl_input CL_Input L1015-1017). vid_shared now stands for a pointer that
  never moves when the backend has no mouse functions.
- **Bug 2 (backend, fixed by Helper B with Studio access):** every mesh was wound the wrong way for Roblox:
  invisible floors, visible undersides, and models seen from the inside (black). `scene.FLIP_WINDING = true`
  with the C citation; DoubleSided only where C disables culling.
- Not bugs: the red tint and low camera of a dead player are the client QC's own death overlay
  (gfx/blood full screen) and death view; g_strength's black look comes from its QC colormod (-1 -1 -1), as in C
  (DarkPlaces adds specular / glow on top, which is not drawn yet).
- Screenshots: work/studio/clientview_first.jpg (before), clientview_fixed.jpg, clientview_player_model.jpg,
  clientview_dead_fixed.jpg.

## Problems / left open
- MeshRebuilds is high (315 in 360 frames): animated entities flip between private and pose meshes.
- No model light / glow / specular, no lightmaps, sprite decal facing unverified, 23 skins without an image
  (embedded MDL / SPR pixels, particles/nexbeam), thin white lines in fights (tracer particles?), additive
  blending, view-model depth range. HUD text is still the stand-in font.
- Host frame 46-175 ms on the owner's laptop (memory nearly full): performance work needed.
- Not yet done in Studio: playing with real keyboard / mouse (`start({ input = true })`), hearing the sound.
---

# Part 14 — sound + input in Studio, Play button attempt, PLAY.md (2026-12-02 / 03)

- 2026-12-02, clientview with `start({ input = true })` in real Studio: boot 93 s, no error, platform/sound
  created 46 Audio API voices (36 playing, 45 ready), platform/input installed its mouse backend, view angles
  stable (the vid_shared fix). The owner had to leave before trying the keys: input in edit mode is still
  unconfirmed by a person.
- 2026-12-03, `studio-play.project.json` + tools/studio/play/XonoticPlay.client.luau: the same rig started by
  the Play button, all on the client (game data under ReplicatedStorage, HUD in PlayerGui). Result on the
  owner's laptop: `not enough memory` in Mod_Skeletal_AnimateVertices while the server QC precaches models
  (Play mode holds the data on the server and the client side). Kept as is; needs the memory work.
- PLAY.md at the repo root: the working way to run it (build, open, one command-bar line) and the honest
  list of what is missing.
- The owner is short on tokens: stop here. Suggested order for whoever continues is in HANDOFF §STATUS.