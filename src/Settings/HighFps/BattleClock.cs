using SF6_Plugin_Core.Memory;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Tracks the 60Hz battle simulation tick counter, sub-frame interpolation <see cref="Alpha" />,
///     and per-tick <see cref="app.BattleChronos" /> freeze/demo flags so all interpolators stay in sync.
/// </summary>
internal static class BattleClock
{
    private static readonly TDB Tdb = API.GetTDB();
    private static readonly TypeDefinition? BattleType = Tdb.FindType("gBattle");
    private static readonly Field? BattleChronosField = BattleType?.GetField("Chronos");
    private static readonly TypeDefinition? ChronosType = Tdb.FindType("app.BattleChronos");
    private static readonly Method? ChronosIsDemoWorld = ChronosType?.GetMethod("IsDemoWorld");
    private static readonly Method? ChronosIsDemoLowWorld = ChronosType?.GetMethod("IsDemoLowWorld");
    private static readonly Method? ChronosIsSystemStop = ChronosType?.GetMethod("IsSystemStop");
    private static readonly Method? ChronosGetDelta = ChronosType?.GetMethod("GetDelta");

    private static readonly object[] EmptyArgs = [];
    private static readonly object[] P0Arg = [0];
    private static readonly object[] P1Arg = [1];
    private static readonly object _chronosLock = new();

    private static ulong _cachedFixedUpdateAddr;
    private static app.bFixedUpdate? _cachedFixedUpdate;
    private static app.battle.BattleInputUpdater? _cachedUpdater;

    private static ManagedObject? _cachedChronosMo;
    private static int _chronosTickId = -1;
    private static bool _isSystemStop;
    private static bool _isP0Frozen;
    private static bool _isP1Frozen;

    internal static int TickId { get; private set; }
    internal static bool IsInUpdateFrame { get; private set; }
    internal static float Alpha { get; private set; } = 1f;
    internal static int VisTick { get; private set; } = -1;
    internal static float VisAlpha { get; private set; } = 1f;

    internal static bool IsDemoWorld { get; private set; }

    internal static bool IsCameraFrozen => !IsDemoWorld && _isSystemStop;

    internal static bool IsPlayerFrozen(int playerId)
    {
        return playerId switch
        {
            0 => _isP0Frozen,
            1 => _isP1Frozen,
            _ => !IsDemoWorld && _isSystemStop
        };
    }

    // Snapshot the active fighter interpolation phase so late camera updates align with fighters.
    internal static void CaptureVisualPhase()
    {
        VisTick = TickId;
        VisAlpha = Alpha;
    }

    // Refresh BattleChronos freeze/demo flags at most once per 60Hz battle tick across worker threads.
    internal static void EnsureChronosUpdated()
    {
        var tickId = TickId;
        if (Volatile.Read(ref _chronosTickId) == tickId) return;

        lock (_chronosLock)
        {
            if (_chronosTickId == tickId) return;
            UpdateChronosLocked();
            Volatile.Write(ref _chronosTickId, tickId);
        }
    }

    private static void UpdateChronosLocked()
    {
        if (_cachedChronosMo == null || !IsValidManagedObject(_cachedChronosMo))
            _cachedChronosMo = GetChronosManagedObject();

        if (_cachedChronosMo == null || !IsValidManagedObject(_cachedChronosMo))
        {
            _cachedChronosMo = null;
            IsDemoWorld = false;
            _isSystemStop = false;
            _isP0Frozen = false;
            _isP1Frozen = false;
            return;
        }

        IsDemoWorld =
            (ChronosIsDemoWorld != null && ChronosIsDemoWorld.Invoke(_cachedChronosMo, EmptyArgs).Byte != 0) ||
            (ChronosIsDemoLowWorld != null && ChronosIsDemoLowWorld.Invoke(_cachedChronosMo, EmptyArgs).Byte != 0);
        if (IsDemoWorld)
        {
            _isSystemStop = false;
            _isP0Frozen = false;
            _isP1Frozen = false;
            return;
        }

        _isSystemStop = ChronosIsSystemStop != null &&
                        ChronosIsSystemStop.Invoke(_cachedChronosMo, EmptyArgs).Byte != 0;
        if (_isSystemStop)
        {
            _isP0Frozen = true;
            _isP1Frozen = true;
            return;
        }

        _isP0Frozen = ReadPlayerDelta(_cachedChronosMo, P0Arg) <= 0f;
        _isP1Frozen = ReadPlayerDelta(_cachedChronosMo, P1Arg) <= 0f;
    }

    private static float ReadPlayerDelta(ManagedObject chronosMo, object[] arg)
    {
        if (ChronosGetDelta == null) return 1f;
        var boxed = ChronosGetDelta.InvokeBoxed(typeof(float), chronosMo, arg);
        return boxed is float f ? f : 1f;
    }

    private static ManagedObject? GetChronosManagedObject()
    {
        if (BattleChronosField != null)
            return BattleChronosField.GetDataBoxed(0, false) as ManagedObject;

        return BattleType?.Statics?.GetField("Chronos") as ManagedObject;
    }

    private static bool IsValidManagedObject(ManagedObject mo)
    {
        var addr = mo.GetAddress();
        return addr != 0 && ManagedObject.IsManagedObject(addr);
    }

    [MethodHook(typeof(app.bFixedUpdate), "updateFrame(System.Int32)", MethodHookType.Pre)]
    public static PreHookResult OnUpdateFramePre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled || args.Length < 3) return PreHookResult.Continue;

        try
        {
            var fixedUpdateAddr = args[1];
            if (fixedUpdateAddr != _cachedFixedUpdateAddr || _cachedFixedUpdate == null)
            {
                _cachedFixedUpdate = MemoryHelpers.GetAddressAs<app.bFixedUpdate>(fixedUpdateAddr);
                _cachedFixedUpdateAddr = fixedUpdateAddr;
                _cachedUpdater = _cachedFixedUpdate.updater;
            }

            var count = (int)args[2];
            IsInUpdateFrame = count > 0;
            if (count > 0) TickId++;

            // Compute fractional progress toward the next 60Hz tick from the active fixed-step accumulator.
            if (_cachedFixedUpdate.IsEnableBattleInputUpdater)
            {
                var updater = _cachedUpdater ??= _cachedFixedUpdate.updater;
                if (updater != null && updater.FrameSec > 0f)
                    Alpha = Math.Clamp(updater.RemainderTime / updater.FrameSec, 0f, 1f);
            }
            else
            {
                var delta = _cachedFixedUpdate._FrameDelta;
                // Handle both orderings: whether bFixedUpdate subtracts count before or after updateFrame(count)
                Alpha = Math.Clamp(delta >= 1f ? delta - count : delta, 0f, 1f);
            }
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleClock] Exception in OnUpdateFramePre: {ex}");
        }

        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.bFixedUpdate), "updateFrame(System.Int32)", MethodHookType.Post)]
    public static void OnUpdateFramePost(ref ulong retval)
    {
        if (!IsInUpdateFrame) return;
        IsInUpdateFrame = false;
        // Advance the rising-edge input history once a simulation tick completes.
        InputTriggerFix.RotateTickState();
    }

    internal static void Reset()
    {
        lock (_chronosLock)
        {
            _cachedChronosMo = null;
            Volatile.Write(ref _chronosTickId, -1);
            IsDemoWorld = false;
            _isSystemStop = false;
            _isP0Frozen = false;
            _isP1Frozen = false;
        }

        _cachedFixedUpdateAddr = 0;
        _cachedFixedUpdate = null;
        _cachedUpdater = null;
        TickId = 0;
        IsInUpdateFrame = false;
        Alpha = 1f;
        VisTick = -1;
        VisAlpha = 1f;
    }
}