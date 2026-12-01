# SF6 High-FPS Architecture & Technical Notes

Reference documentation for the finalized high-FPS Fighting Ground implementation in `src/Settings/BattleFramerate.cs` + `src/Settings/HighFps/*` and its standalone REFramework Lua equivalent in `lua/framerate.lua`.

---

## 1. How SF6 Operates (In the Battle Subsystems We Touch)

- **Fixed 60Hz sim vs render loop:** Fighting Ground battle simulation (`app.bBattleFlow` / `app.battle.uBattleCore`) runs strictly at **60Hz** driven by `app.bFixedUpdate.updateFrame(System.Int32)`. With `via.Application.FixedFrameRate = false` and a higher `FrameRateFGBattle`, RE Engine renders freely at target FPS (`30`–`240`): `updateFrame(count)` receives `count = 1` on 60Hz tick frames and `count = 0` on intermediate render subframes ("0-tick frames"), while `BattleInputUpdater` (or `_FrameDelta`) holds the sub-frame accumulator remainder.
- **Per-frame execution order (observed in battle):**
  1. `app.bFixedUpdate.updateFrame(count)` — increments the simulation when `count > 0` and updates the sub-frame accumulator.
  2. `app.CameraBehavior.update()` / `UpdateBattle()` — computes target camera framing and applies exponential pursuit smoothing (`HOKAN_X/Y/Z`). Crucially, `UpdateBattle()` runs inside the render `update` loop (every frame, including `count = 0`) unless gated.
  3. `app.PlayerBehavior.update()` — executed **concurrently across worker threads** (e.g. via `Parallel.Invoke`), updating fighter transforms and `via.motion.Motion` (`mpMot`). Because player updates run in parallel, P1 and P2 finish in non-deterministic order and cannot share mutable native scratch buffers across threads.
  4. `app.CameraBehavior.OnLateUpdate()` — applies final camera transform (`CameraObject`) and `FOV` (`CameraComp`) after simulation/player updates.
- **Skeletal animation cross-fades:** Action transitions (e.g. juggle rise → apex → fall) don't just advance `TreeLayer.Frame` on layer `0`; SF6 blends across `TreeLayer`s via `TreeLayer.BlendRate` (e.g. `L1`/`L2` ramping `1.00 -> 0.83 -> ... -> 0.00` over multiple 60Hz ticks, and empty layers using `MotionID = uint.MaxValue`).
- **Time-stop / freeze semantics (`gBattle.Chronos`):** Hitstop, Super freezes, and Drive Impact slowdowns pause simulation via `IsSystemStop()`, per-player `GetDelta(playerId) <= 0`, and `IsDemoWorld()` / `IsDemoLowWorld()` (which bypasses normal freeze logic for cinematic camera sequences).
- **Render-coupled systems that assume 60 FPS:**
  - `via.havok.System.Fps` defaults to `60` (`HavokCloth`).
  - `SoundBattleManager.updateBattleSound`, `bBattleAfterImageControl.UpdateBuffer`, `PlayerBehavior.updateEffect`, and `VfxActorEffectManager.updateMaterialEffects` execute per render frame rather than per sim tick.
  - `app.WorkRateSystem` (`setUserShaderTimerDelta`, `setShaderTimerDelta`, `_CurrentShaderTimer`) and `PlayerBehavior.lateUpdate` (`ClothWave_Offset_Rate` across `mpMeshes` and `mpExtraBodyMeshes`) drive stage billboards and cloth vertex shaders.
  - `app.training.tf_OtherSetting` implements Training Mode slow-motion (`OS_Game_Speed < SPEED_100`) by alternating 60Hz pause toggles.
  - `app.InputLayer` consumes rising-edge digital trigger bits on `bFixedUpdate` ticks / `bBattleFlow.UpdatePauseMenu`; presses that occur during `0-tick` frames can be dropped before the next tick checks `CheckTrigger`.

---

## 2. What We Fixed

1. **FPS Unlock, 30fps Support, & Havok Sync (`BattleFramerate.cs`)**
   - Patches PC entries in `app.bFlowManager.m_fr_settings` (`FrameRateFGBattle`) and forces `via.Application.FixedFrameRate = false` inside `FlowWork.applyFrameRate(eBattleMain)` whenever target FPS `!= 60` (so `30 FPS` runs at real-time speed too, while `>60 FPS` enables decoupled rendering).
   - Enables high-FPS hooks strictly when initialized, inside `eBattleMain`, and `via.Application.MaxFps > 60f`.
   - Syncs `via.havok.System.Fps` to `MathF.Round(MaxFps)` in battle (and restores `60` outside battle / on `Unload()`), and resets all caches on `resetFrameRate` and `uBattleCore` (`resetBattle`, `endBattle`, `startTrainingRound`).

2. **Single 60Hz Clock & Thread-Safe Chronos Cache (`BattleClock.cs`)**
   - Consolidated tick counting and sub-frame `Alpha` computation (`RemainderTime / FrameSec` or `_FrameDelta - count`) into a single Pre/Post hook on `app.bFixedUpdate.updateFrame(System.Int32)`.
   - Reads `gBattle.Chronos` (`IsDemoWorld`, `IsDemoLowWorld`, `IsSystemStop`, `GetDelta(0/1)`) at most once per `TickId` behind a lock.

3. **Fighter Transform & Multi-Layer Skeleton Interpolation (`FighterInterpolator.cs`, `MotionLayerCache.cs`, `HighFpsMath.cs`)**
   - Snapshots root `Position`/`Rotation` and skeletal `mpMot` layers once per `TickId`, then interpolates across `0-tick` frames using per-entity `NativeTransformScratch` buffers (preventing parallel worker-thread races).
   - Guards against teleports (`>= 2.0` units), 180° flips (`|dot| <= 0.90`), and hitstop/freeze (`IsPlayerFrozen`).
   - `MotionLayerCache` interpolates **both** `TreeLayer.Frame` (`0 < df < 3`) and multi-tick `TreeLayer.BlendRate` (`0.0001 < |dBr| < 0.99`, ignoring `uint.MaxValue` empty layers), eliminating 60Hz skeletal pose snaps during action cross-fades.

4. **Camera Pursuit Gate & Phase-Synced Interpolation (`CameraInterpolator.cs`)**
   - Gates `app.CameraBehavior.UpdateBattle` to run at most once per `TickId` (skipping duplicate calls on `0-tick` frames) so `HOKAN_X/Y/Z` pursuit smoothing runs at exact 60Hz speed rather than converging 2–3× too fast.
   - Interpolates `CameraObject.Transform` and `CameraComp.FOV` in `OnLateUpdate` from a tick-indexed ring buffer matched to `(VisTick, VisAlpha)` captured when fighters render, with geometric cut detection (`dist >= 2.5` or `|dot| < 0.90`) and `IsCameraFrozen` support.

5. **Projectiles, Shots, & Character Parts (`BattleObjectsInterpolator.cs`)**
   - Interpolates active `ProjectileBehavior` transforms/rotations (`< 2.5` units), `ShotBehavior.mpMot`, and `PartsBehavior.mpMotCompInfos` using lock-free snapshot-read caches.

6. **0-Tick Side-Effect Gating (`ZeroTickGate.cs`)**
   - Skips duplicate `0-tick` calls on `SoundBattleManager.updateBattleSound` (doubled audio), `bBattleAfterImageControl.UpdateBuffer` (compressed DR/DI afterimages), `PlayerBehavior.updateEffect` (double-spawned VFX), and `VfxActorEffectManager.updateMaterialEffects` (eliminating Drive/OD/Burnout glow flickering).

7. **Shader Timers & ClothWave Hold (`ShaderTimerFix.cs`)**
   - Budgets `app.WorkRateSystem` user (`1..6`) and global shader deltas by `ElapsedSecond * 60` and drips remainders across `0-tick` frames via `updateShaderTimer`, while also scaling direct `_CurrentShaderTimer` increments (e.g. stage `BillboardCrowd`).
   - Scans `mpMeshes` and `mpExtraBodyMeshes` (once `MaterialReady` is true) in `PlayerBehavior.lateUpdate` and holds `ClothWave_Offset_Rate` across single-tick zero drops so cloth shaders don't pop/ghost.

8. **Training Mode Game Speed Compatibility (`TrainingSpeedFix.cs`)**
   - Temporarily reverts to vanilla 60 FPS whenever `tf_OtherSetting` (`ApplyGameSpeed`, `bBattleStart`) has `Is_Speed_Setting && OS_Game_Speed < SPEED_100`, restoring high FPS on `bDispose` or leaving battle.

9. **Pause Menu Trigger Synthesis (`InputTriggerFix.cs`)**
   - Tracks button down-state across 60Hz ticks (`RotateTickState` on `bFixedUpdate.updateFrame` Post) and synthesizes rising-edge trigger bits (`DigitalFlagTrigger`) in `InputLayer.GetFlags`/`CheckTrigger`/`Check` strictly while inside `bFixedUpdate.updateFrame` or `bBattleFlow.UpdatePauseMenu`.

---

## 3. What Didn't Work / Unneeded Hooks & Gotchas

- **Unnecessary hooks dropped from the early prototype:**
  - `Pre`-hook transform/motion restores (`PlayerBehavior.update`, `ProjectileBehavior`, `ShotBehavior`, `PartsBehavior`, `CameraBehavior`) — unnecessary once `UpdateBattle` was gated and snapshots were keyed to `TickId`.
  - `mpFace` facial interpolation, `CameraBehavior.update` motion camera interpolation, and `WarpFlagKeep`/`HokanCancel` cut checks (geometric cut thresholds handle normal cuts + Super cinematics cleanly).
  - `_CurrentUIShaderTimer` scaling and `tf_OtherSetting.UpdateGameSpeed` (`ApplyGameSpeed` + `bBattleStart` + `bDispose` suffice).
  - `BattleInputLayer.GetTMState` and `TrainingManager.OpenMenu`.
- **Broken or counterproductive approaches avoided:**
  - **Broad `VfxActorEffectManager.update` gating:** broke Drive/OD/Burnout VFX cleanly; gating only `VfxActorEffectManager.updateMaterialEffects` fixed the glow flicker without breaking VFX lifetimes.
  - **Unscoped `InputLayer` tracking:** synthesizing triggers outside `(IsInUpdateFrame || _inUpdatePauseMenu)` caused double-presses when navigating menus (e.g. pause tab switching skipping two tabs).
  - **Dead-end cloth shader attempts:** `via.havok.System.update_1st` skipping (deadlocks `update_2nd`), `ShaderTimerScale`, `ShaderTimerManager`, halving `ClothWave_Speed`, and 60Hz gating of `UpdateMesh`/`WrinkleControl`/`MuscleControl`/`WindSystem` did not fix cloth pop-in/speedups cleanly.
- **REFramework / REFramework.NET & Lua pitfalls:**
  - `app.BattleChronos` defines a virtual `Dispose()` method that collides with `IDisposable` in REFramework.NET's `DispatchProxy` (`.As<app.BattleChronos>()` throws `TypeLoadException`); read it via cached TDB `Field`/`Method` handles and `InvokeBoxed(typeof(float), ...)` for `GetDelta(int)`.
  - Never modify shared static `via.vec3` / `via.Quaternion` scratch wrappers inside `PlayerBehavior.update` — SF6 runs player updates concurrently.
  - In Lua (`framerate.lua`), `thread.get_hook_storage()` persists per OS thread across hooks and invocations, so every hook uses a unique key prefix cleared unconditionally in Pre and Post.
  - When loading `framerate.lua` mid-battle, `bFlowManager.applyFrameRate()` may not trigger the `FlowWork.applyFrameRate(Index)` hook, so `patch_flow_manager_fps` explicitly applies `FixedFrameRate`, high-FPS enablement, and `Havok.Fps`.
