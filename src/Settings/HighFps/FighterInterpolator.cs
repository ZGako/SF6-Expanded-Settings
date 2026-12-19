using System.Numerics;
using SF6_Plugin_Core.Memory;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Eliminates 60Hz character judder at high frame rates by interpolating fighter root position/rotation
///     and skeletal <see cref="via.motion.Motion" /> layers across 0-tick render subframes.
/// </summary>
internal static class FighterInterpolator
{
    private const float MaxPosStepSq = 4.0f; // Skip teleports/resets >= 2.0 units
    private const float MinRotAbsDot = 0.90f; // Skip 180-degree flips

    private static readonly object _fightersLock = new();
    private static readonly List<FighterState> _fighters = new(4);
    private static volatile FighterState[] _fightersSnapshot = [];

    [ThreadStatic] private static ulong _currentPlayerAddr;

    [MethodHook(typeof(app.PlayerBehavior), nameof(app.PlayerBehavior.update), MethodHookType.Pre)]
    public static PreHookResult OnUpdatePre(Span<ulong> args)
    {
        _currentPlayerAddr = BattleFramerate.IsHighFpsHooksEnabled && args.Length >= 2 ? args[1] : 0;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.PlayerBehavior), nameof(app.PlayerBehavior.update), MethodHookType.Post)]
    public static void OnUpdatePost(ref ulong retval)
    {
        var addr = _currentPlayerAddr;
        _currentPlayerAddr = 0;
        if (addr == 0 || !BattleFramerate.IsHighFpsHooksEnabled) return;

        try
        {
            var state = GetOrCreateFighter(addr);
            state.Transform ??= state.Behavior?.GameObject?.Transform;
            state.MotComp ??= state.Behavior?.mpMot;
            if (state.Transform == null) return;

            // Record the phase fighters are rendered at so the late camera update matches them.
            BattleClock.CaptureVisualPhase();
            BattleClock.EnsureChronosUpdated();

            var tickId = BattleClock.TickId;
            if (state.LastTickId != tickId)
            {
                state.LastTickId = tickId;

                var pos = NativeTransform.GetPosition(state.Transform);
                var rot = NativeTransform.GetRotation(state.Transform);

                if (state.HasTransformState)
                {
                    state.PrevPos = state.CurrPos;
                    state.PrevRot = state.CurrRot;
                }
                else
                {
                    state.PrevPos = pos;
                    state.PrevRot = rot;
                    state.HasTransformState = true;
                }

                state.CurrPos = pos;
                state.CurrRot = rot;
                state.MotionLayers.Snapshot(state.MotComp);
            }

            // Hold exact 60Hz pose during hitstop or world-freeze (bypassed during supers/cinematics via IsDemoWorld).
            if (BattleClock.IsPlayerFrozen(state.PlayerId)) return;

            var alpha = BattleClock.Alpha;

            if (Vector3.DistanceSquared(state.PrevPos, state.CurrPos) < MaxPosStepSq)
                NativeTransform.SetPosition(state.Transform, Vector3.Lerp(state.PrevPos, state.CurrPos, alpha));

            if (HighFpsMath.AbsDot(state.PrevRot, state.CurrRot) > MinRotAbsDot)
                NativeTransform.SetRotation(state.Transform, HighFpsMath.Nlerp(state.PrevRot, state.CurrRot, alpha));

            state.MotionLayers.Apply(alpha);
        }
        catch (Exception ex)
        {
            API.LogError($"[FighterInterpolator] Exception in OnUpdatePost: {ex}");
        }
    }

    [MethodHook(typeof(app.PlayerBehavior), nameof(app.PlayerBehavior.onDestroy), MethodHookType.Pre)]
    public static PreHookResult OnDestroyPre(Span<ulong> args)
    {
        if (args.Length < 2) return PreHookResult.Continue;

        var addr = args[1];
        ZeroTickGate.RemovePlayer(addr);
        ShaderTimerFix.RemovePlayer(addr);
        lock (_fightersLock)
        {
            var removed = false;
            for (var i = _fighters.Count - 1; i >= 0; i--)
                if (_fighters[i].Address == addr)
                {
                    _fighters[i].MotionLayers.Reset();
                    _fighters.RemoveAt(i);
                    removed = true;
                }

            if (removed) _fightersSnapshot = [.. _fighters];
        }

        return PreHookResult.Continue;
    }

    // Compensate for fighter poses being interpolated up to 1 tick behind (1 - Alpha) so fast downward
    // impacts (e.g. Akuma's round-win fist slam) don't miss EPVStandard.checkLanding's terrain raycast.
    [MethodHook(typeof(via.effect.script.EPVStandard), "checkLanding", MethodHookType.Pre)]
    public static PreHookResult OnCheckLandingPre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled || args.Length < 5) return PreHookResult.Continue;

        var rewind = 1f - BattleClock.Alpha;
        if (rewind <= 0.01f) return PreHookResult.Continue;

        var dist = BitConverter.UInt32BitsToSingle((uint)args[4]);
        if (dist > 0f && dist < 5f)
            args[4] = BitConverter.SingleToUInt32Bits(dist + 1.2f * rewind);

        return PreHookResult.Continue;
    }

    private static FighterState GetOrCreateFighter(ulong addr)
    {
        var snapshot = _fightersSnapshot;
        for (var i = 0; i < snapshot.Length; i++)
            if (snapshot[i].Address == addr)
                return snapshot[i];

        lock (_fightersLock)
        {
            for (var i = 0; i < _fighters.Count; i++)
                if (_fighters[i].Address == addr)
                    return _fighters[i];

            var pb = MemoryHelpers.GetAddressAs<app.PlayerBehavior>(addr);
            var state = new FighterState
            {
                Address = addr,
                PlayerId = pb._PlayerID,
                Behavior = pb,
                Transform = pb.GameObject?.Transform,
                MotComp = pb.mpMot
            };
            _fighters.Add(state);
            _fightersSnapshot = [.. _fighters];
            return state;
        }
    }

    internal static void Reset()
    {
        lock (_fightersLock)
        {
            for (var i = 0; i < _fighters.Count; i++)
                _fighters[i].MotionLayers.Reset();

            _fighters.Clear();
            _fightersSnapshot = [];
        }

        _currentPlayerAddr = 0;
    }

    private sealed class FighterState
    {
        public readonly MotionLayerCache MotionLayers = new();
        public ulong Address;
        public app.PlayerBehavior? Behavior;
        public Vector3 CurrPos;
        public Quaternion CurrRot;
        public bool HasTransformState;
        public int LastTickId = -1;
        public via.motion.Motion? MotComp;
        public int PlayerId;
        public Vector3 PrevPos;
        public Quaternion PrevRot;
        public via.Transform? Transform;
    }
}