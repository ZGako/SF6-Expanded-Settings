using System.Numerics;
using SF6_Plugin_Core.Memory;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Eliminates 60Hz judder on battle objects by interpolating projectile transforms,
///     animated projectile skeletons, and character weapon/part motions between 60Hz ticks.
/// </summary>
internal static class BattleObjectsInterpolator
{
    private const float MaxProjStepSq = 6.25f; // Skip teleports/resets >= 2.5 units
    private const float MinPosStepSq = 1e-8f;
    private const float MaxRotAbsDot = 0.999999f;

    private static readonly EntityCache<ProjectileState> _projectiles = new();
    private static readonly EntityCache<ShotState> _shots = new();
    private static readonly EntityCache<PartsState> _parts = new();

    [ThreadStatic] private static ulong _currentProjAddr;
    [ThreadStatic] private static ulong _currentShotAddr;
    [ThreadStatic] private static ulong _currentPartsAddr;

    // Interpolate projectile root transforms across 0-tick render subframes.
    [MethodHook(typeof(app.ProjectileBehavior), nameof(app.ProjectileBehavior.update), MethodHookType.Pre)]
    public static PreHookResult OnProjectileUpdatePre(Span<ulong> args)
    {
        _currentProjAddr = BattleFramerate.IsHighFpsHooksEnabled && args.Length >= 2 ? args[1] : 0;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.ProjectileBehavior), nameof(app.ProjectileBehavior.update), MethodHookType.Post)]
    public static void OnProjectileUpdatePost(ref ulong retval)
    {
        var addr = _currentProjAddr;
        _currentProjAddr = 0;
        if (addr == 0 || !BattleFramerate.IsHighFpsHooksEnabled) return;

        try
        {
            var state = _projectiles.GetOrAdd(addr, static a => new ProjectileState(a));
            if (!state.Behavior.m_Is_Active)
            {
                state.HasTransformState = false;
                state.LastTickId = -1;
                return;
            }

            state.Transform ??= state.Behavior.GameObject?.Transform;
            if (state.Transform == null) return;

            BattleClock.EnsureChronosUpdated();

            var tickId = BattleClock.TickId;
            if (state.LastTickId != tickId)
            {
                state.LastTickId = tickId;

                var pos = HighFpsMath.ReadVec3(state.Transform.Position);
                var rot = HighFpsMath.ReadQuat(state.Transform.Rotation);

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
            }

            if (BattleClock.IsCameraFrozen) return;

            var alpha = BattleClock.Alpha;
            var distSq = Vector3.DistanceSquared(state.PrevPos, state.CurrPos);
            if (distSq >= MaxProjStepSq) return;

            if (distSq > MinPosStepSq)
                state.Transform.Position = state.Scratch.WriteVec3(Vector3.Lerp(state.PrevPos, state.CurrPos, alpha));

            if (HighFpsMath.AbsDot(state.PrevRot, state.CurrRot) < MaxRotAbsDot)
                state.Transform.Rotation =
                    state.Scratch.WriteQuat(HighFpsMath.Nlerp(state.PrevRot, state.CurrRot, alpha));
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleObjectsInterpolator] Exception in OnProjectileUpdatePost: {ex}");
        }
    }

    [MethodHook(typeof(app.ProjectileBehavior), nameof(app.ProjectileBehavior.onDestroy), MethodHookType.Pre)]
    public static PreHookResult OnProjectileDestroyPre(Span<ulong> args)
    {
        if (args.Length >= 2) _projectiles.Remove(args[1]);
        return PreHookResult.Continue;
    }

    // Interpolate animated shot/aura skeletons (e.g. projectiles with via.motion.Motion).
    [MethodHook(typeof(app.ShotBehavior), nameof(app.ShotBehavior.update), MethodHookType.Pre)]
    public static PreHookResult OnShotUpdatePre(Span<ulong> args)
    {
        _currentShotAddr = BattleFramerate.IsHighFpsHooksEnabled && args.Length >= 2 ? args[1] : 0;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.ShotBehavior), nameof(app.ShotBehavior.update), MethodHookType.Post)]
    public static void OnShotUpdatePost(ref ulong retval)
    {
        var addr = _currentShotAddr;
        _currentShotAddr = 0;
        if (addr == 0 || !BattleFramerate.IsHighFpsHooksEnabled) return;

        try
        {
            var state = _shots.GetOrAdd(addr, static a => new ShotState(a));
            state.MotComp ??= state.Behavior.mpMot;
            if (state.MotComp == null) return;

            BattleClock.EnsureChronosUpdated();

            var tickId = BattleClock.TickId;
            if (state.LastTickId != tickId)
            {
                state.LastTickId = tickId;
                state.MotionLayers.Snapshot(state.MotComp);
            }

            if (!BattleClock.IsCameraFrozen)
                state.MotionLayers.Apply(BattleClock.Alpha);
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleObjectsInterpolator] Exception in OnShotUpdatePost: {ex}");
        }
    }

    [MethodHook(typeof(app.ShotBehavior), nameof(app.ShotBehavior.onDestroy), MethodHookType.Pre)]
    public static PreHookResult OnShotDestroyPre(Span<ulong> args)
    {
        if (args.Length >= 2) _shots.Remove(args[1]);
        return PreHookResult.Continue;
    }

    // Interpolate attached character weapon/part skeletons (e.g. fans, canes, props).
    [MethodHook(typeof(app.PartsBehavior), nameof(app.PartsBehavior.update), MethodHookType.Pre)]
    public static PreHookResult OnPartsUpdatePre(Span<ulong> args)
    {
        _currentPartsAddr = BattleFramerate.IsHighFpsHooksEnabled && args.Length >= 2 ? args[1] : 0;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.PartsBehavior), nameof(app.PartsBehavior.update), MethodHookType.Post)]
    public static void OnPartsUpdatePost(ref ulong retval)
    {
        var addr = _currentPartsAddr;
        _currentPartsAddr = 0;
        if (addr == 0 || !BattleFramerate.IsHighFpsHooksEnabled) return;

        try
        {
            var state = _parts.GetOrAdd(addr, static a => new PartsState(a));
            if (!state.Behavior._IsActive) return;

            var infos = state.Behavior.mpMotCompInfos;
            if (infos == null) return;

            var count = infos.Count;
            if (count <= 0) return;

            state.EnsureCacheCapacity(count);
            BattleClock.EnsureChronosUpdated();

            var tickId = BattleClock.TickId;
            if (state.LastTickId != tickId)
            {
                state.LastTickId = tickId;
                for (var i = 0; i < count; i++)
                    state.MotionCaches[i].Snapshot(infos[i]?.pMotComp);
            }

            if (BattleClock.IsCameraFrozen) return;

            var alpha = BattleClock.Alpha;
            for (var i = 0; i < count; i++)
                state.MotionCaches[i].Apply(alpha);
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleObjectsInterpolator] Exception in OnPartsUpdatePost: {ex}");
        }
    }

    [MethodHook(typeof(app.PartsBehavior), nameof(app.PartsBehavior.onDestroy), MethodHookType.Pre)]
    public static PreHookResult OnPartsDestroyPre(Span<ulong> args)
    {
        if (args.Length >= 2) _parts.Remove(args[1]);
        return PreHookResult.Continue;
    }

    internal static void Reset()
    {
        _projectiles.Clear();
        _shots.Clear();
        _parts.Clear();
        _currentProjAddr = 0;
        _currentShotAddr = 0;
        _currentPartsAddr = 0;
    }

    private interface ITrackedEntityState
    {
        ulong Address { get; }
        void ResetState();
    }

    private sealed class EntityCache<TState> where TState : class, ITrackedEntityState
    {
        private readonly List<TState> _items = new(8);
        private readonly object _lock = new();
        private volatile TState[] _snapshot = [];

        public TState GetOrAdd(ulong addr, Func<ulong, TState> factory)
        {
            var snapshot = _snapshot;
            for (var i = 0; i < snapshot.Length; i++)
                if (snapshot[i].Address == addr)
                    return snapshot[i];

            lock (_lock)
            {
                for (var i = 0; i < _items.Count; i++)
                    if (_items[i].Address == addr)
                        return _items[i];

                var created = factory(addr);
                _items.Add(created);
                _snapshot = [.. _items];
                return created;
            }
        }

        public void Remove(ulong addr)
        {
            lock (_lock)
            {
                var removed = false;
                for (var i = _items.Count - 1; i >= 0; i--)
                    if (_items[i].Address == addr)
                    {
                        _items[i].ResetState();
                        _items.RemoveAt(i);
                        removed = true;
                    }

                if (removed) _snapshot = [.. _items];
            }
        }

        public void Clear()
        {
            lock (_lock)
            {
                for (var i = 0; i < _items.Count; i++)
                    _items[i].ResetState();

                _items.Clear();
                _snapshot = [];
            }
        }
    }

    private sealed class ProjectileState(ulong address) : ITrackedEntityState
    {
        public readonly app.ProjectileBehavior Behavior = MemoryHelpers.GetAddressAs<app.ProjectileBehavior>(address);
        public readonly NativeTransformScratch Scratch = new();
        public Vector3 CurrPos;
        public Quaternion CurrRot;
        public bool HasTransformState;
        public int LastTickId = -1;
        public Vector3 PrevPos;
        public Quaternion PrevRot;
        public via.Transform? Transform;

        public ulong Address { get; } = address;

        public void ResetState()
        {
            Scratch.Clear();
        }
    }

    private sealed class ShotState(ulong address) : ITrackedEntityState
    {
        public readonly app.ShotBehavior Behavior = MemoryHelpers.GetAddressAs<app.ShotBehavior>(address);
        public readonly MotionLayerCache MotionLayers = new();
        public int LastTickId = -1;
        public via.motion.Motion? MotComp;

        public ulong Address { get; } = address;

        public void ResetState()
        {
            MotionLayers.Reset();
        }
    }

    private sealed class PartsState(ulong address) : ITrackedEntityState
    {
        public readonly app.PartsBehavior Behavior = MemoryHelpers.GetAddressAs<app.PartsBehavior>(address);
        public int LastTickId = -1;
        public MotionLayerCache[] MotionCaches = [];

        public ulong Address { get; } = address;

        public void ResetState()
        {
            for (var i = 0; i < MotionCaches.Length; i++)
                MotionCaches[i].Reset();

            MotionCaches = [];
        }

        public void EnsureCacheCapacity(int count)
        {
            if (MotionCaches.Length >= count) return;

            var oldLen = MotionCaches.Length;
            Array.Resize(ref MotionCaches, count);
            for (var i = oldLen; i < count; i++)
                MotionCaches[i] = new MotionLayerCache();
        }
    }
}