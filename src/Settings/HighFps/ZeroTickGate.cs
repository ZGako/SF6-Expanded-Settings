namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Skips duplicate 0-tick render updates for battle audio, DR/DI afterimage buffering,
///     player VFX requests, actor material effects (e.g. Drive/OD/Burnout glow flicker),
///     and cinematic super timeline lighting updates.
/// </summary>
internal static class ZeroTickGate
{
    private static readonly AddressTickGate _afterImageGate = new();
    private static readonly AddressTickGate _playerVfxGate = new();
    private static readonly AddressTickGate _vfxMaterialGate = new();
    private static int _lastSoundTick = -1;

    // Prevent audio managers from queuing duplicate SFX/voice calls on 0-tick render frames.
    [MethodHook(typeof(app.sound.SoundBattleManager), nameof(app.sound.SoundBattleManager.updateBattleSound),
        MethodHookType.Pre)]
    public static PreHookResult OnUpdateBattleSoundPre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled) return PreHookResult.Continue;

        var tickId = BattleClock.TickId;
        if (_lastSoundTick == tickId) return PreHookResult.Skip;

        _lastSoundTick = tickId;
        return PreHookResult.Continue;
    }

    // Prevent Drive Rush / Drive Impact afterimage trails from filling and aging ~2-4x too fast.
    [MethodHook(typeof(app.esports.bBattleAfterImageControl), "UpdateBuffer", MethodHookType.Pre)]
    public static PreHookResult OnUpdateAfterImageBufferPre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled || args.Length < 2) return PreHookResult.Continue;
        return _afterImageGate.ShouldSkip(args[1], BattleClock.TickId) ? PreHookResult.Skip : PreHookResult.Continue;
    }

    [MethodHook(typeof(app.esports.bBattleAfterImageControl), nameof(app.esports.bBattleAfterImageControl.onDestroy),
        MethodHookType.Pre)]
    public static PreHookResult OnAfterImageDestroyPre(Span<ulong> args)
    {
        if (args.Length >= 2) _afterImageGate.Remove(args[1]);
        return PreHookResult.Continue;
    }

    // Prevent double-spawning one-shot player VFX requests on 0-tick render subframes.
    [MethodHook(typeof(app.PlayerBehavior), "updateEffect", MethodHookType.Pre)]
    public static PreHookResult OnUpdateEffectPre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled || args.Length < 2) return PreHookResult.Continue;
        return _playerVfxGate.ShouldSkip(args[1], BattleClock.TickId) ? PreHookResult.Skip : PreHookResult.Continue;
    }

    // Prevent 0-tick material effect clears/re-applies that make Drive, OD, and Burnout glows flicker.
    [MethodHook(typeof(app.vfx.VfxActorEffectManager), "updateMaterialEffects", MethodHookType.Pre)]
    public static PreHookResult OnUpdateMaterialEffectsPre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled || args.Length < 2) return PreHookResult.Continue;
        return _vfxMaterialGate.ShouldSkip(args[1], BattleClock.TickId) ? PreHookResult.Skip : PreHookResult.Continue;
    }

    [MethodHook(typeof(app.vfx.VfxActorEffectManager), nameof(app.vfx.VfxActorEffectManager.onDestroy),
        MethodHookType.Pre)]
    public static PreHookResult OnVfxManagerDestroyPre(Span<ulong> args)
    {
        if (args.Length >= 2) _vfxMaterialGate.Remove(args[1]);
        return PreHookResult.Continue;
    }

    // Prevent SF6 from disabling UIBattleAnnounceHud updates on 0-tick render subframes (fixes Round/Fight/KO running slow).
    [MethodHook(typeof(app.UIBattleAnnounceHud), "SetUpdateSelf(System.Boolean)", MethodHookType.Pre)]
    public static PreHookResult OnAnnounceSetUpdateSelfPre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled || args.Length < 3) return PreHookResult.Continue;
        if ((args[2] & 0xFF) == 0 && BattleClock.FramesSinceLastTick <= 8)
            args[2] = 1;
        return PreHookResult.Continue;
    }

    // Prevent BattleTimeLineManager.TimeLineUpdate from turning directional/follow lights OFF
    // on 0-tick render subframes while a cinematic super's light blend is ramping at 60Hz.
    [MethodHook(typeof(app.esports.BattleTimeLineManager), "TimeLineUpdate", MethodHookType.Pre)]
    public static PreHookResult OnTimeLineUpdatePre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled) return PreHookResult.Continue;
        return BattleClock.FramesSinceLastTick is > 0 and <= 8
            ? PreHookResult.Skip
            : PreHookResult.Continue;
    }

    internal static void RemovePlayer(ulong addr)
    {
        _playerVfxGate.Remove(addr);
    }

    internal static void Reset()
    {
        _lastSoundTick = -1;
        _afterImageGate.Clear();
        _playerVfxGate.Clear();
        _vfxMaterialGate.Clear();
    }

    private sealed class Slot(ulong address, int lastTick)
    {
        public readonly ulong Address = address;
        public int LastTick = lastTick;
    }

    private sealed class AddressTickGate
    {
        private readonly object _lock = new();
        private readonly List<Slot> _slots = new(4);
        private volatile Slot[] _snapshot = [];

        public bool ShouldSkip(ulong addr, int tickId)
        {
            var snap = _snapshot;
            for (var i = 0; i < snap.Length; i++)
            {
                var slot = snap[i];
                if (slot.Address != addr) continue;

                if (slot.LastTick == tickId) return true;
                slot.LastTick = tickId;
                return false;
            }

            lock (_lock)
            {
                for (var i = 0; i < _slots.Count; i++)
                {
                    var slot = _slots[i];
                    if (slot.Address != addr) continue;

                    if (slot.LastTick == tickId) return true;
                    slot.LastTick = tickId;
                    return false;
                }

                _slots.Add(new Slot(addr, tickId));
                _snapshot = [.. _slots];
                return false;
            }
        }

        public void Remove(ulong addr)
        {
            lock (_lock)
            {
                var removed = false;
                for (var i = _slots.Count - 1; i >= 0; i--)
                    if (_slots[i].Address == addr)
                    {
                        _slots.RemoveAt(i);
                        removed = true;
                    }

                if (removed) _snapshot = [.. _slots];
            }
        }

        public void Clear()
        {
            lock (_lock)
            {
                _slots.Clear();
                _snapshot = [];
            }
        }
    }
}