using SF6_Plugin_Core.Services;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Temporarily reverts Fighting Ground battles to vanilla 60 FPS whenever Training Mode Game Speed
///     is enabled below 100%, keeping slow-motion frame pacing accurate, or when a non-menu battle pause
///     (spectator/replay pause, 1-frame step, skip forward/back) is active.
/// </summary>
internal static class TrainingSpeedFix
{
    [MethodHook(typeof(app.training.tf_OtherSetting), "ApplyGameSpeed", MethodHookType.Post)]
    public static void OnApplyGameSpeedPost(ref ulong retval)
    {
        SyncFromTrainingData();
    }

    [MethodHook(typeof(app.training.tf_OtherSetting), nameof(app.training.tf_OtherSetting.bBattleStart),
        MethodHookType.Post)]
    public static void OnBattleStartPost(ref ulong retval)
    {
        SyncFromTrainingData();
    }

    [MethodHook(typeof(app.training.tf_OtherSetting), nameof(app.training.tf_OtherSetting.bDispose),
        MethodHookType.Post)]
    public static void OnDisposePost(ref ulong retval)
    {
        BattleFramerate.SetForceVanilla60(Vanilla60Reason.TrainingSpeed | Vanilla60Reason.BattlePause, false);
    }

    // Revert to vanilla 60 FPS during replay/spectator/training non-menu pauses, 1f stepping, and roll-forward skips.
    [MethodHook(typeof(app.training.tf_OtherSetting.FuncData),
        "SetPause(System.Boolean, System.Boolean, System.Int32, System.Boolean, System.Boolean)",
        MethodHookType.Pre)]
    public static PreHookResult OnSetPausePre(Span<ulong> args)
    {
        if (args.Length < 7) return PreHookResult.Continue;

        try
        {
            var isActive = (args[2] & 0xFF) != 0;
            var isMenuOpened = (args[6] & 0xFF) != 0;

            if (!isActive)
                BattleFramerate.SetForceVanilla60(Vanilla60Reason.BattlePause, false);
            else if (!isMenuOpened)
                BattleFramerate.SetForceVanilla60(Vanilla60Reason.BattlePause, true);
        }
        catch (Exception ex)
        {
            API.LogError($"[TrainingSpeedFix] Exception in OnSetPausePre: {ex}");
        }

        return PreHookResult.Continue;
    }

    private static void SyncFromTrainingData()
    {
        try
        {
            var other = GameSingletonManager.TrainingManager?.TData?.OtherSetting;
            if (other == null) return;

            var needVanilla60 = other.Is_Speed_Setting && other.OS_Game_Speed < app.training.GameSpeed.SPEED_100;
            BattleFramerate.SetForceVanilla60(Vanilla60Reason.TrainingSpeed, needVanilla60);
        }
        catch (Exception ex)
        {
            API.LogError($"[TrainingSpeedFix] Exception in SyncFromTrainingData: {ex}");
        }
    }
}