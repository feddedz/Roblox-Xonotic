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