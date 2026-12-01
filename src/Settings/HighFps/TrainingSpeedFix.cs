using SF6_Plugin_Core.Services;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Temporarily reverts Fighting Ground battles to vanilla 60 FPS whenever Training Mode Game Speed
///     is enabled below 100%, keeping slow-motion frame pacing accurate.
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
        BattleFramerate.SetForceVanilla60(false);
    }

    private static void SyncFromTrainingData()
    {
        try
        {
            var other = GameSingletonManager.TrainingManager?.TData?.OtherSetting;
            if (other == null) return;

            var needVanilla60 = other.Is_Speed_Setting && other.OS_Game_Speed < app.training.GameSpeed.SPEED_100;
            BattleFramerate.SetForceVanilla60(needVanilla60);
        }
        catch (Exception ex)
        {
            API.LogError($"[TrainingSpeedFix] Exception in SyncFromTrainingData: {ex}");
        }
    }
}