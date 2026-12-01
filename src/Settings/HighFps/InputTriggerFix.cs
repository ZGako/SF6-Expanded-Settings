using SF6_Plugin_Core.Memory;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Fixes missed pause/menu button presses above 60 FPS by tracking button down-state across 60Hz
///     simulation ticks and synthesizing the rising-edge trigger bit when a press lands on a 0-tick frame.
/// </summary>
internal static class InputTriggerFix
{
    private const int MaxDigitalId = 512;
    private const int MaxPlayerSlots = 4;
    private const int TableSize = MaxDigitalId * MaxPlayerSlots;
    private const int DigitalFlagDown = 1;
    private const int DigitalFlagTrigger = 2;

    private static readonly object _stateLock = new();
    private static byte[] _prevDown = new byte[TableSize];
    private static byte[] _currDown = new byte[TableSize];

    private static ulong _cachedLayerAddr;
    private static app.InputLayer? _cachedLayer;

    [ThreadStatic] private static bool _inUpdatePauseMenu;
    [ThreadStatic] private static bool _inOurInputCall;

    [ThreadStatic] private static int _flagsSlot;

    [ThreadStatic] private static int _trigSlot;
    [ThreadStatic] private static ulong _trigLayerAddr;
    [ThreadStatic] private static int _trigId;
    [ThreadStatic] private static int _trigPidx;

    [ThreadStatic] private static int _checkSlot;
    [ThreadStatic] private static ulong _checkLayerAddr;
    [ThreadStatic] private static int _checkId;
    [ThreadStatic] private static int _checkPidx;

    [MethodHook(typeof(app.battle.bBattleFlow), "UpdatePauseMenu", MethodHookType.Pre)]
    public static PreHookResult OnUpdatePauseMenuPre(Span<ulong> args)
    {
        _inUpdatePauseMenu = BattleFramerate.IsHighFpsHooksEnabled;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.battle.bBattleFlow), "UpdatePauseMenu", MethodHookType.Post)]
    public static void OnUpdatePauseMenuPost(ref ulong retval)
    {
        _inUpdatePauseMenu = false;
    }

    [MethodHook(typeof(app.InputLayer), "GetFlags(app.InputAssign.Digital.Id, System.Int32)", MethodHookType.Pre)]
    public static PreHookResult OnGetFlagsPre(Span<ulong> args)
    {
        _flagsSlot = ShouldTrackInput() && args.Length >= 4
            ? TryGetSlot((int)args[2], (int)args[3])
            : -1;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.InputLayer), "GetFlags(app.InputAssign.Digital.Id, System.Int32)", MethodHookType.Post)]
    public static void OnGetFlagsPost(ref ulong retval)
    {
        var slot = _flagsSlot;
        _flagsSlot = -1;
        if (slot < 0) return;

        var flags = (byte)(retval & 0xFF);
        var isDown = (flags & DigitalFlagDown) != 0;
        var hasTrigger = (flags & DigitalFlagTrigger) != 0;

        if (RecordAndShouldSynthesize(slot, isDown, hasTrigger))
            retval = (ulong)(flags | DigitalFlagTrigger);
    }

    [MethodHook(typeof(app.InputLayer), "CheckTrigger(app.InputAssign.Digital.Id, System.Int32)", MethodHookType.Pre)]
    public static PreHookResult OnCheckTriggerPre(Span<ulong> args)
    {
        _trigSlot = -1;
        if (!ShouldTrackInput() || args.Length < 4) return PreHookResult.Continue;

        var id = (int)args[2];
        var pidx = (int)args[3];
        var slot = TryGetSlot(id, pidx);
        if (slot < 0) return PreHookResult.Continue;

        _trigSlot = slot;
        _trigLayerAddr = args[1];
        _trigId = id;
        _trigPidx = pidx;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.InputLayer), "CheckTrigger(app.InputAssign.Digital.Id, System.Int32)", MethodHookType.Post)]
    public static void OnCheckTriggerPost(ref ulong retval)
    {
        var slot = _trigSlot;
        var layerAddr = _trigLayerAddr;
        var id = _trigId;
        var pidx = _trigPidx;
        _trigSlot = -1;
        _trigLayerAddr = 0;

        if (slot < 0 || layerAddr == 0) return;

        try
        {
            var hasTrigger = (retval & 1) != 0;
            var isDown = QueryCheckDown(layerAddr, id, pidx);
            if (RecordAndShouldSynthesize(slot, isDown, hasTrigger))
                retval = 1;
        }
        catch (Exception ex)
        {
            API.LogError($"[InputTriggerFix] Exception in OnCheckTriggerPost: {ex}");
        }
    }

    [MethodHook(typeof(app.InputLayer), "Check(app.InputAssign.Digital.Id, app.InputDigitalFlag, System.Int32)",
        MethodHookType.Pre)]
    public static PreHookResult OnCheckPre(Span<ulong> args)
    {
        _checkSlot = -1;
        if (!ShouldTrackInput() || args.Length < 5) return PreHookResult.Continue;

        var reqFlags = (int)args[3];
        if ((reqFlags & DigitalFlagTrigger) == 0) return PreHookResult.Continue;

        var id = (int)args[2];
        var pidx = (int)args[4];
        var slot = TryGetSlot(id, pidx);
        if (slot < 0) return PreHookResult.Continue;

        _checkSlot = slot;
        _checkLayerAddr = args[1];
        _checkId = id;
        _checkPidx = pidx;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.InputLayer), "Check(app.InputAssign.Digital.Id, app.InputDigitalFlag, System.Int32)",
        MethodHookType.Post)]
    public static void OnCheckPost(ref ulong retval)
    {
        var slot = _checkSlot;
        var layerAddr = _checkLayerAddr;
        var id = _checkId;
        var pidx = _checkPidx;
        _checkSlot = -1;
        _checkLayerAddr = 0;

        if (slot < 0 || layerAddr == 0) return;

        try
        {
            var hasTrigger = (retval & 1) != 0;
            var isDown = QueryCheckDown(layerAddr, id, pidx);
            if (RecordAndShouldSynthesize(slot, isDown, hasTrigger))
                retval = 1;
        }
        catch (Exception ex)
        {
            API.LogError($"[InputTriggerFix] Exception in OnCheckPost: {ex}");
        }
    }

    internal static void RotateTickState()
    {
        lock (_stateLock)
        {
            (_prevDown, _currDown) = (_currDown, _prevDown);
            Array.Clear(_currDown);
        }
    }

    internal static void Reset()
    {
        lock (_stateLock)
        {
            Array.Clear(_prevDown);
            Array.Clear(_currDown);
            _cachedLayerAddr = 0;
            _cachedLayer = null;
        }

        _inUpdatePauseMenu = false;
        _inOurInputCall = false;
        _flagsSlot = -1;
        _trigSlot = -1;
        _trigLayerAddr = 0;
        _checkSlot = -1;
        _checkLayerAddr = 0;
    }

    // Scope input tracking strictly to 60Hz battle ticks and UpdatePauseMenu so menu navigation
    // (e.g. pause tab switching) never gets duplicate synthesized triggers on 0-tick frames.
    private static bool ShouldTrackInput()
    {
        return BattleFramerate.IsHighFpsHooksEnabled && (BattleClock.IsInUpdateFrame || _inUpdatePauseMenu) &&
               !_inOurInputCall;
    }

    private static int TryGetSlot(int digitalId, int playerIdx)
    {
        return (uint)digitalId < MaxDigitalId && (uint)playerIdx < MaxPlayerSlots
            ? digitalId * MaxPlayerSlots + playerIdx
            : -1;
    }

    private static bool RecordAndShouldSynthesize(int slot, bool isDown, bool hasTrigger)
    {
        lock (_stateLock)
        {
            _currDown[slot] = isDown ? (byte)2 : (byte)1;
            if (isDown && !hasTrigger && _prevDown[slot] == 1)
            {
                // Mark as down in _prevDown so multiple queries on the same tick cannot double-synthesize.
                _prevDown[slot] = 2;
                return true;
            }

            return false;
        }
    }

    private static bool QueryCheckDown(ulong layerAddr, int digitalId, int playerIdx)
    {
        if (layerAddr != _cachedLayerAddr || _cachedLayer == null)
        {
            _cachedLayer = MemoryHelpers.GetAddressAs<app.InputLayer>(layerAddr);
            _cachedLayerAddr = layerAddr;
        }

        _inOurInputCall = true;
        try
        {
            return _cachedLayer.CheckDown((app.InputAssign.Digital.Id)digitalId, playerIdx);
        }
        finally
        {
            _inOurInputCall = false;
        }
    }
}