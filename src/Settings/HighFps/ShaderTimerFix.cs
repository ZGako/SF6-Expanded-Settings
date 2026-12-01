using SF6_Plugin_Core.Memory;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Fixes high-FPS shader speedups and 0-tick flickering by scaling <see cref="app.WorkRateSystem" /> shader
///     timer deltas across render frames and holding <c>ClothWave_Offset_Rate</c> over single-tick zero resets.
/// </summary>
internal static class ShaderTimerFix
{
    private const int MaxUserTimerIndex = 6;

    private static readonly object _wrLock = new();
    private static readonly TimerBudget[] _userBudgets = new TimerBudget[MaxUserTimerIndex + 1];
    private static TimerBudget _globalBudget;
    private static ulong _cachedWorkRateAddr;
    private static app.WorkRateSystem? _cachedWorkRate;

    private static readonly object _clothLock = new();
    private static readonly List<ClothWaveState> _clothStates = new(4);
    private static volatile ClothWaveState[] _clothSnapshot = [];

    [ThreadStatic] private static bool _inOurCall;
    [ThreadStatic] private static bool _hadUpdateShaderTimerWork;
    [ThreadStatic] private static bool _hadGlobalDeltaThisFrame;
    [ThreadStatic] private static float _prevGlobalTimer;
    [ThreadStatic] private static float _stepRatio;
    [ThreadStatic] private static ulong _currentLatePlayerAddr;

    // Scale user shader timer deltas to real-time dt and spread remainders across the tick's subframes.
    [MethodHook(typeof(app.WorkRateSystem),
        "setUserShaderTimerDelta(app.WorkRateSystem.UserShaderTimerIndex, System.Single)",
        MethodHookType.Pre)]
    public static PreHookResult OnSetUserShaderTimerDeltaPre(Span<ulong> args)
    {
        if (_inOurCall || !BattleFramerate.IsHighFpsHooksEnabled || args.Length < 4) return PreHookResult.Continue;

        var idx = (int)args[2];
        if (idx < 1 || idx > MaxUserTimerIndex) return PreHookResult.Continue;

        var tickId = BattleClock.TickId;
        if (tickId <= 0) return PreHookResult.Continue;

        var delta = BitConverter.UInt32BitsToSingle((uint)args[3]);
        var ratio = GetShaderStepRatio();
        var step = delta * ratio;

        lock (_wrLock)
        {
            ref var b = ref _userBudgets[idx];
            b.SeenThisFrame = true;
            b.FullDelta = delta;
            b.Remainder = delta - step;
            b.TickId = tickId;
        }

        args[3] = BitConverter.SingleToUInt32Bits(step);
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.WorkRateSystem), "setShaderTimerDelta(System.Single)", MethodHookType.Pre)]
    public static PreHookResult OnSetShaderTimerDeltaPre(Span<ulong> args)
    {
        if (_inOurCall || !BattleFramerate.IsHighFpsHooksEnabled || args.Length < 3) return PreHookResult.Continue;

        var tickId = BattleClock.TickId;
        if (tickId <= 0) return PreHookResult.Continue;

        var delta = BitConverter.UInt32BitsToSingle((uint)args[2]);
        var ratio = GetShaderStepRatio();
        var step = delta * ratio;

        lock (_wrLock)
        {
            _globalBudget.SeenThisFrame = true;
            _globalBudget.FullDelta = delta;
            _globalBudget.Remainder = delta - step;
            _globalBudget.TickId = tickId;
        }

        args[2] = BitConverter.SingleToUInt32Bits(step);
        return PreHookResult.Continue;
    }

    // Drip buffered WorkRateSystem deltas across render frames and scale direct global timer advances (e.g. stage crowds).
    [MethodHook(typeof(app.WorkRateSystem), "updateShaderTimer", MethodHookType.Pre)]
    public static PreHookResult OnUpdateShaderTimerPre(Span<ulong> args)
    {
        _hadUpdateShaderTimerWork = false;
        if (!BattleFramerate.IsHighFpsHooksEnabled || args.Length < 2) return PreHookResult.Continue;

        try
        {
            var wrAddr = args[1];
            if (wrAddr != _cachedWorkRateAddr || _cachedWorkRate == null)
            {
                _cachedWorkRate = MemoryHelpers.GetAddressAs<app.WorkRateSystem>(wrAddr);
                _cachedWorkRateAddr = wrAddr;
            }

            var ratio = GetShaderStepRatio();
            _stepRatio = ratio;
            _prevGlobalTimer = _cachedWorkRate._CurrentShaderTimer;
            _hadUpdateShaderTimerWork = true;

            var tickId = BattleClock.TickId;
            if (tickId <= 0) return PreHookResult.Continue;

            Span<float> pendingUserSteps = stackalloc float[MaxUserTimerIndex + 1];
            var hasAnyUserStep = false;
            var pendingGlobalStep = 0f;

            lock (_wrLock)
            {
                _hadGlobalDeltaThisFrame = _globalBudget.SeenThisFrame;

                for (var idx = 1; idx <= MaxUserTimerIndex; idx++)
                {
                    ref var b = ref _userBudgets[idx];
                    if (!b.SeenThisFrame && b.TickId == tickId && MathF.Abs(b.Remainder) > 1e-6f)
                    {
                        var step = ClampBudgetStep(b.Remainder, b.FullDelta * ratio);
                        if (MathF.Abs(step) > 1e-6f)
                        {
                            b.Remainder -= step;
                            pendingUserSteps[idx] = step;
                            hasAnyUserStep = true;
                        }
                    }
                }

                if (!_globalBudget.SeenThisFrame && _globalBudget.TickId == tickId &&
                    MathF.Abs(_globalBudget.Remainder) > 1e-6f)
                {
                    var step = ClampBudgetStep(_globalBudget.Remainder, _globalBudget.FullDelta * ratio);
                    if (MathF.Abs(step) > 1e-6f)
                    {
                        _globalBudget.Remainder -= step;
                        pendingGlobalStep = step;
                    }
                }
            }

            if (hasAnyUserStep || pendingGlobalStep != 0f)
            {
                _inOurCall = true;
                try
                {
                    if (hasAnyUserStep)
                        for (var idx = 1; idx <= MaxUserTimerIndex; idx++)
                            if (pendingUserSteps[idx] != 0f)
                                _cachedWorkRate.setUserShaderTimerDelta(
                                    (app.WorkRateSystem.UserShaderTimerIndex)idx,
                                    pendingUserSteps[idx]);

                    if (pendingGlobalStep != 0f)
                        _cachedWorkRate.setShaderTimerDelta(pendingGlobalStep);
                }
                finally
                {
                    _inOurCall = false;
                }
            }
        }
        catch (Exception ex)
        {
            API.LogError($"[ShaderTimerFix] Exception in OnUpdateShaderTimerPre: {ex}");
        }

        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.WorkRateSystem), "updateShaderTimer", MethodHookType.Post)]
    public static void OnUpdateShaderTimerPost(ref ulong retval)
    {
        lock (_wrLock)
        {
            for (var idx = 1; idx <= MaxUserTimerIndex; idx++)
                _userBudgets[idx].SeenThisFrame = false;

            _globalBudget.SeenThisFrame = false;
        }

        if (!_hadUpdateShaderTimerWork) return;
        _hadUpdateShaderTimerWork = false;

        if (!BattleFramerate.IsHighFpsHooksEnabled || _cachedWorkRate == null || BattleClock.TickId <= 0) return;

        try
        {
            if (!_hadGlobalDeltaThisFrame)
            {
                var curG = _cachedWorkRate._CurrentShaderTimer;
                var dg = curG - _prevGlobalTimer;
                if (dg > 0f && dg < 1f)
                    _cachedWorkRate._CurrentShaderTimer = _prevGlobalTimer + dg * _stepRatio;
            }
        }
        catch (Exception ex)
        {
            API.LogError($"[ShaderTimerFix] Exception in OnUpdateShaderTimerPost: {ex}");
        }
    }

    // Hold ClothWave_Offset_Rate across 0-tick render frames when cleared between 60Hz updates (prevents cloth ghosting).
    [MethodHook(typeof(app.PlayerBehavior), nameof(app.PlayerBehavior.lateUpdate), MethodHookType.Pre)]
    public static PreHookResult OnPlayerLateUpdatePre(Span<ulong> args)
    {
        _currentLatePlayerAddr = BattleFramerate.IsHighFpsHooksEnabled && args.Length >= 2 ? args[1] : 0;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.PlayerBehavior), nameof(app.PlayerBehavior.lateUpdate), MethodHookType.Post)]
    public static void OnPlayerLateUpdatePost(ref ulong retval)
    {
        var addr = _currentLatePlayerAddr;
        _currentLatePlayerAddr = 0;
        if (addr == 0 || !BattleFramerate.IsHighFpsHooksEnabled) return;

        var tickId = BattleClock.TickId;
        if (tickId <= 0) return;

        try
        {
            var state = GetOrCreateClothState(addr);
            if (!state.Scanned) ScanMeshes(state);

            var entries = state.Entries;
            if (entries.Length == 0) return;

            for (var i = 0; i < entries.Length; i++)
            {
                ref var e = ref entries[i];
                var v = e.Mesh.getMaterialFloat(e.MaterialIndex, e.VariableIndex);
                if (v > 0.0001f)
                {
                    e.LastNonZero = v;
                    e.ZeroTicks = 0;
                    e.LastZeroTick = -1;
                }
                else
                {
                    if (e.LastZeroTick != tickId)
                    {
                        e.LastZeroTick = tickId;
                        e.ZeroTicks++;
                    }

                    if (e.ZeroTicks < 2 && e.LastNonZero > 0.0001f)
                        e.Mesh.setMaterialFloat(e.MaterialIndex, e.VariableIndex, e.LastNonZero);
                    else if (e.ZeroTicks >= 2)
                        e.LastNonZero = 0f;
                }
            }
        }
        catch (Exception ex)
        {
            API.LogError($"[ShaderTimerFix] Exception in OnPlayerLateUpdatePost: {ex}");
        }
    }

    private static float GetShaderStepRatio()
    {
        var dt = via.Application.ElapsedSecond;
        if (dt > 0.0001f && dt < 0.05f)
            return MathF.Min(1f, dt * 60f);

        return MathF.Min(1f, 60f / MathF.Max(60f, via.Application.MaxFps));
    }

    private static float ClampBudgetStep(float rem, float want)
    {
        return rem > 0f ? MathF.Min(rem, want) : MathF.Max(rem, want);
    }

    private static ClothWaveState GetOrCreateClothState(ulong addr)
    {
        var snap = _clothSnapshot;
        for (var i = 0; i < snap.Length; i++)
            if (snap[i].Address == addr)
                return snap[i];

        lock (_clothLock)
        {
            for (var i = 0; i < _clothStates.Count; i++)
                if (_clothStates[i].Address == addr)
                    return _clothStates[i];

            var state = new ClothWaveState(addr);
            _clothStates.Add(state);
            _clothSnapshot = [.. _clothStates];
            return state;
        }
    }

    private static void ScanMeshes(ClothWaveState state)
    {
        var pb = state.Behavior;
        var primaryMeshes = pb.mpMeshes;
        if (primaryMeshes == null || primaryMeshes.Count == 0) return;

        var extraMeshes = pb.mpExtraBodyMeshes;
        if (!AreMaterialsReady(primaryMeshes) || (extraMeshes != null && !AreMaterialsReady(extraMeshes)))
            return;

        var found = new List<ClothWaveEntry>(4);
        CollectClothWaveEntries(primaryMeshes, found);
        if (extraMeshes != null) CollectClothWaveEntries(extraMeshes, found);

        state.Entries = [.. found];
        state.Scanned = true;
    }

    private static bool AreMaterialsReady(REFrameworkNET.Collections.IList<via.render.Mesh> meshes)
    {
        for (var i = 0; i < meshes.Count; i++)
        {
            var mesh = meshes[i];
            if (mesh != null && !mesh.MaterialReady)
                return false;
        }

        return true;
    }

    private static void CollectClothWaveEntries(REFrameworkNET.Collections.IList<via.render.Mesh> meshes,
        List<ClothWaveEntry> found)
    {
        for (var i = 0; i < meshes.Count; i++)
        {
            var mesh = meshes[i];
            if (mesh == null) continue;

            var matCount = mesh.MaterialNum;
            for (uint mi = 0; mi < matCount; mi++)
            {
                var varCount = mesh.getMaterialVariableNum(mi);
                for (uint vi = 0; vi < varCount; vi++)
                    if (mesh.getMaterialVariableName(mi, vi) == "ClothWave_Offset_Rate")
                        found.Add(new ClothWaveEntry
                        {
                            Mesh = mesh,
                            MaterialIndex = mi,
                            VariableIndex = vi,
                            LastZeroTick = -1
                        });
            }
        }
    }

    internal static void RemovePlayer(ulong addr)
    {
        lock (_clothLock)
        {
            var removed = false;
            for (var i = _clothStates.Count - 1; i >= 0; i--)
                if (_clothStates[i].Address == addr)
                {
                    _clothStates.RemoveAt(i);
                    removed = true;
                }

            if (removed) _clothSnapshot = [.. _clothStates];
        }
    }

    internal static void Reset()
    {
        lock (_wrLock)
        {
            Array.Clear(_userBudgets);
            _globalBudget = default;
            _cachedWorkRateAddr = 0;
            _cachedWorkRate = null;
        }

        lock (_clothLock)
        {
            _clothStates.Clear();
            _clothSnapshot = [];
        }

        _inOurCall = false;
        _hadUpdateShaderTimerWork = false;
        _hadGlobalDeltaThisFrame = false;
        _prevGlobalTimer = 0f;
        _stepRatio = 1f;
        _currentLatePlayerAddr = 0;
    }

    private struct TimerBudget
    {
        public float FullDelta;
        public float Remainder;
        public int TickId;
        public bool SeenThisFrame;
    }

    private struct ClothWaveEntry
    {
        public via.render.Mesh Mesh;
        public uint MaterialIndex;
        public uint VariableIndex;
        public float LastNonZero;
        public int ZeroTicks;
        public int LastZeroTick;
    }

    private sealed class ClothWaveState(ulong address)
    {
        public readonly ulong Address = address;
        public readonly app.PlayerBehavior Behavior = MemoryHelpers.GetAddressAs<app.PlayerBehavior>(address);
        public ClothWaveEntry[] Entries = [];
        public bool Scanned;
    }
}