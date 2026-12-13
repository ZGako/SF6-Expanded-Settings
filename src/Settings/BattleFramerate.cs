using SF6_EXS.Settings.HighFps;
using SF6_Plugin_Core.Services;
using SF6_Plugin_Core.UI.InjectionShared;
using SF6_Plugin_Core.UI.Localization;
using SF6_Plugin_Core.UI.OptionsSettings.Core;
using SF6_Plugin_Core.UI.OptionsSettings.CustomOptions;
using SF6_Plugin_Core.UI.OptionsSettings.Requests;

namespace SF6_EXS.Settings;

[Flags]
internal enum Vanilla60Reason
{
    None = 0,
    TrainingSpeed = 1 << 0,
    BattlePause = 1 << 1
}

/// <summary>
///     Applies the configured Fighting Ground battle target frame rate and coordinates the >60 FPS
///     decoupled-rendering fixes (fixed-step timing/interpolation, Havok cloth rate, and battle resets).
/// </summary> 
public static class BattleFramerate
{
    private const int DefaultFramerateIndex = 1; // 60 FPS
    private static readonly Guid FG_BATTLE_FRAMERATE = Guid.NewGuid();
    private static readonly int[] FramerateOptions = [30, 60, 90, 120, 144, 165, 200, 240];

    private static readonly List<IUIModificationRequest> _modificationRequests = [];

    private static bool _isInitialized;
    private static bool _isHighFpsHooksEnabled;
    private static Vanilla60Reason _forceVanilla60Reasons;
    private static bool _isInBattleMain;
    private static bool _isBattleFpsApplied;
    private static bool _materialsReady;

    [ThreadStatic] private static bool _isApplyingBattleMain;
    [ThreadStatic] private static bool _shouldDisableFixedFrameRate;

    /// <summary>
    ///     Indicates whether >60 FPS interpolation and timing hooks should execute (guaranteed to only be true while
    ///     initialized, in <see cref="app.constant.scn.Index.eBattleMain" />, and running above 60 FPS).
    /// </summary>
    internal static bool IsHighFpsHooksEnabled => _isInitialized && _isHighFpsHooksEnabled;

    public static void Init()
    {
        if (_isInitialized) return;
        _isInitialized = true;

        var titleMessage = new CustomMessage("FG Battle Target Frame Rate")
            .AddTranslation(via.Language.Japanese, "FGバトル 目標フレームレート")
            .AddTranslation(via.Language.English, "FG Battle Target Frame Rate")
            .AddTranslation(via.Language.French, "Fréquence d'images cible (FG)")
            .AddTranslation(via.Language.Italian, "Frame rate obiettivo (FG)")
            .AddTranslation(via.Language.German, "Ziel-Bildrate (FG-Kampf)")
            .AddTranslation(via.Language.Spanish, "Tasa de fotogramas objetivo (FG)")
            .AddTranslation(via.Language.Russian, "Целевая частота кадров (FG)")
            .AddTranslation(via.Language.Polish, "Docelowa liczba klatek (FG)")
            .AddTranslation(via.Language.Dutch, "Doelframerate (FG-gevecht)")
            .AddTranslation(via.Language.Portuguese, "Taxa de fotogramas alvo (FG)")
            .AddTranslation(via.Language.PortugueseBr, "Taxa de quadros alvo (FG)")
            .AddTranslation(via.Language.Korean, "FG 배틀 목표 프레임 레이트")
            .AddTranslation(via.Language.TransitionalChinese, "FG 對戰目標幀率")
            .AddTranslation(via.Language.SimplelifiedChinese, "FG 对战目标帧率")
            .AddTranslation(via.Language.Finnish, "FG-taistelun tavoitekuvataajuus")
            .AddTranslation(via.Language.Swedish, "Målbildfrekvens (FG-strid)")
            .AddTranslation(via.Language.Danish, "Målbilledhastighed (FG-kamp)")
            .AddTranslation(via.Language.Norwegian, "Målbildefrekvens (FG-kamp)")
            .AddTranslation(via.Language.Czech, "Cílová snímková frekvence (FG)")
            .AddTranslation(via.Language.Hungarian, "FG-harc célképkockaszám")
            .AddTranslation(via.Language.Slovak, "Cieľová snímková frekvencia (FG)")
            .AddTranslation(via.Language.Arabic, "معدل الإطارات المستهدف لقتالات FG")
            .AddTranslation(via.Language.Turkish, "FG Savaş Hedef Kare Hızı")
            .AddTranslation(via.Language.Bulgarian, "Целева кадрова честота (FG)")
            .AddTranslation(via.Language.Greek, "Στόχος ρυθμού καρέ (FG)")
            .AddTranslation(via.Language.Romanian, "Rată de cadre țintă (FG)")
            .AddTranslation(via.Language.Thai, "อัตราเฟรมเป้าหมายการต่อสู้ FG")
            .AddTranslation(via.Language.Ukrainian, "Цільова частота кадрів (FG)")
            .AddTranslation(via.Language.Vietnamese, "Tốc độ khung hình mục tiêu (FG)")
            .AddTranslation(via.Language.Indonesian, "Target Frame Rate Pertarungan FG")
            .AddTranslation(via.Language.Fiction, "FG Battle Target Frame Rate")
            .AddTranslation(via.Language.Hindi, "FG बैटल लक्ष्य फ़्रेम दर")
            .AddTranslation(via.Language.LatinAmericanSpanish, "Tasa de cuadros objetivo (FG)");

        var descriptionMessage =
            new CustomMessage(
                    "Set the target frame rate for Fighting Ground (FG) battles. This includes online battles.")
                .AddTranslation(via.Language.Japanese,
                    "ファイティンググラウンド（FG）のバトル目標フレームレートを設定します。オンライン対戦も含まれます。")
                .AddTranslation(via.Language.English,
                    "Set the target frame rate for Fighting Ground (FG) battles. This includes online battles.")
                .AddTranslation(via.Language.French,
                    "Définissez la fréquence d'images cible pour les combats de Fighting Ground (FG). Cela inclut les combats en ligne.")
                .AddTranslation(via.Language.Italian,
                    "Imposta il frame rate obiettivo per gli scontri di Fighting Ground (FG). Include anche gli scontri online.")
                .AddTranslation(via.Language.German,
                    "Legt die Ziel-Bildrate für Kämpfe im Fighting Ground (FG) fest. Dies umfasst auch Online-Kämpfe.")
                .AddTranslation(via.Language.Spanish,
                    "Establece la tasa de fotogramas objetivo para los combates de Fighting Ground (FG). Esto incluye los combates en línea.")
                .AddTranslation(via.Language.Russian,
                    "Установите целевую частоту кадров для боев в Fighting Ground (FG). Это также относится к сетевым боям.")
                .AddTranslation(via.Language.Polish,
                    "Ustaw docelową liczbę klatek na sekundę dla walk w Fighting Ground (FG). Dotyczy to również walk online.")
                .AddTranslation(via.Language.Dutch,
                    "Stel de doelframerate in voor gevechten in Fighting Ground (FG). Dit geldt ook voor online gevechten.")
                .AddTranslation(via.Language.Portuguese,
                    "Defina a taxa de fotogramas alvo para os combates em Fighting Ground (FG). Isto inclui combates online.")
                .AddTranslation(via.Language.PortugueseBr,
                    "Defina a taxa de quadros alvo para as lutas em Fighting Ground (FG). Isso inclui lutas online.")
                .AddTranslation(via.Language.Korean,
                    "파이팅 그라운드(FG) 배틀의 목표 프레임 레이트를 설정합니다. 온라인 대전도 포함됩니다.")
                .AddTranslation(via.Language.TransitionalChinese,
                    "設定格鬥之地（FG）對戰的目標幀率。這包含線上對戰。")
                .AddTranslation(via.Language.SimplelifiedChinese,
                    "设置格斗之地（FG）对战的目标帧率。这包括在线对战。")
                .AddTranslation(via.Language.Finnish,
                    "Aseta tavoitekuvataajuus Fighting Ground (FG) -taisteluille. Tämä koskee myös verkkotaisteluita.")
                .AddTranslation(via.Language.Swedish,
                    "Ställ in målbildfrekvensen för strider i Fighting Ground (FG). Detta inkluderar onlinestrider.")
                .AddTranslation(via.Language.Danish,
                    "Indstil målbilledhastigheden for kampe i Fighting Ground (FG). Dette inkluderer onlinekampe.")
                .AddTranslation(via.Language.Norwegian,
                    "Angi målbildefrekvensen for kamper i Fighting Ground (FG). Dette inkluderer kamper på nett.")
                .AddTranslation(via.Language.Czech,
                    "Nastavte cílovou snímkovou frekvenci pro souboje v Fighting Ground (FG). Zahrnuje i online souboje.")
                .AddTranslation(via.Language.Hungarian,
                    "Állítsa be a Fighting Ground (FG) harcok célképkockaszámát. Ez az online harcokra is vonatkozik.")
                .AddTranslation(via.Language.Slovak,
                    "Nastavte cieľovú snímkovú frekvenciu pre súboje v Fighting Ground (FG). Zahŕňa to aj online súboje.")
                .AddTranslation(via.Language.Arabic,
                    "اضبط معدل الإطارات المستهدف لقتالات Fighting Ground (FG). يشمل ذلك القتالات عبر الإنترنت.")
                .AddTranslation(via.Language.Turkish,
                    "Fighting Ground (FG) savaşları için hedef kare hızını ayarlayın. Çevrimiçi savaşlar da buna dahildir.")
                .AddTranslation(via.Language.Bulgarian,
                    "Задайте целевата кадрова честота за битките в Fighting Ground (FG). Това включва и онлайн битките.")
                .AddTranslation(via.Language.Greek,
                    "Ορίστε τον στόχο ρυθμού καρέ για τις μάχες στο Fighting Ground (FG). Αυτό περιλαμβάνει και τις διαδικτυακές μάχες.")
                .AddTranslation(via.Language.Romanian,
                    "Setați rata de cadre țintă pentru luptele din Fighting Ground (FG). Aceasta include și luptele online.")
                .AddTranslation(via.Language.Thai,
                    "ตั้งค่าอัตราเฟรมเป้าหมายสำหรับการต่อสู้ใน Fighting Ground (FG) ซึ่งรวมถึงการต่อสู้ออนไลน์ด้วย")
                .AddTranslation(via.Language.Ukrainian,
                    "Встановіть цільову частоту кадрів для боїв у Fighting Ground (FG). Це також стосується онлайн-боїв.")
                .AddTranslation(via.Language.Vietnamese,
                    "Đặt tốc độ khung hình mục tiêu cho các trận đấu Fighting Ground (FG). Bao gồm cả các trận đấu trực tuyến.")
                .AddTranslation(via.Language.Indonesian,
                    "Atur target frame rate untuk pertarungan Fighting Ground (FG). Ini termasuk pertarungan online.")
                .AddTranslation(via.Language.Fiction,
                    "Set the target frame rate for Fighting Ground (FG) battles. This includes online battles.")
                .AddTranslation(via.Language.Hindi,
                    "Fighting Ground (FG) बैटल के लिए लक्ष्य फ़्रेम दर सेट करें। इसमें ऑनलाइन बैटल भी शामिल हैं।")
                .AddTranslation(via.Language.LatinAmericanSpanish,
                    "Configura la tasa de cuadros objetivo para las peleas de Fighting Ground (FG). Esto incluye las peleas en línea.");

        var currentIndex = Array.IndexOf(FramerateOptions, ModConfig.Instance.BattleFramerate);
        if (currentIndex < 0) currentIndex = DefaultFramerateIndex;

        BFlowHooks.RegisterFlowTransitionCallback(OnFlowTransition);
        // Set the singleton to override the data upon startup
        GameSingletonManager.RegisterBFlowManager(OnBFlowManagerReady);

        var framerateNode = new UICustomOptionsValueNode(FG_BATTLE_FRAMERATE, new SpinBoxOptionInitializer(
            titleMessage,
            descriptionMessage,
            [.. FramerateOptions.Select(fps => new CustomMessage(fps.ToString()))],
            currentIndex, DefaultFramerateIndex
        ));

        framerateNode.AddHook(new OnValueTypeEventHookRequest((_, value, _) =>
        {
            if (value < 0 || value >= FramerateOptions.Length) return;

            ModConfig.Instance.BattleFramerate = FramerateOptions[value];
            ModConfig.Save();

            // Keep FrameRateFGBattle at 60 during load; once materials are ready, apply immediately in battle.
            if (_isInBattleMain && _materialsReady)
                ApplyEffectiveBattleFrameRate();
        }));

        var appendReq = new OptionsAppendElementsRequest([(4, framerateNode)]);

        try
        {
            OptionsSettingsManager.RegisterModification([(int)app.Option.TabType.Graphic, 5], appendReq);
            _modificationRequests.Add(appendReq);
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleFramerate] Failed to register framerate option: {ex}");
        }
    }

    [MethodHook(typeof(app.bFlowManager.FlowWork), "applyFrameRate(app.constant.scn.Index)", MethodHookType.Pre)]
    public static PreHookResult OnApplyFrameRatePre(Span<ulong> args)
    {
        _isApplyingBattleMain = false;
        _shouldDisableFixedFrameRate = false;

        if (!_isInitialized || args.Length < 3) return PreHookResult.Continue;

        try
        {
            var curIdx = (app.constant.scn.Index)(int)args[2];
            var isBattleMain = curIdx == app.constant.scn.Index.eBattleMain;
            _isInBattleMain = isBattleMain;

            if (!isBattleMain)
            {
                _isBattleFpsApplied = false;
                _materialsReady = false;
                _forceVanilla60Reasons = Vanilla60Reason.None;
                UpdateBFlowFrameRateSettings(60);
                SetHighFpsHooksEnabled(false);
            }
            else
            {
                // Keep FrameRateFGBattle at 60 (and FixedFrameRate = true) during battle/costume load
                // until uBattleCore.isMaterialReady() confirms fighter assets have finished loading.
                var targetFps = _isBattleFpsApplied ? GetEffectiveTargetFps() : 60;
                UpdateBFlowFrameRateSettings(targetFps);
                _isApplyingBattleMain = true;
                _shouldDisableFixedFrameRate = targetFps != 60;
            }
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleFramerate] Exception in OnApplyFrameRatePre: {ex}");
        }

        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.bFlowManager.FlowWork), "applyFrameRate(app.constant.scn.Index)", MethodHookType.Post)]
    public static void OnApplyFrameRatePost(ref ulong retval)
    {
        var isBattleMain = _isApplyingBattleMain;
        var shouldDisableFixedFrameRate = _shouldDisableFixedFrameRate;
        _isApplyingBattleMain = false;
        _shouldDisableFixedFrameRate = false;

        try
        {
            if (!_isInitialized)
            {
                SetHighFpsHooksEnabled(false);
                return;
            }

            // Disable FixedFrameRate whenever target FPS != 60 so 30 FPS still runs at real-time speed
            // and >60 FPS unlocks decoupled rendering while bFixedUpdate keeps battle logic at 60Hz.
            if (shouldDisableFixedFrameRate)
                via.Application.FixedFrameRate = false;
            else if (isBattleMain && !via.Application.FixedFrameRate)
                via.Application.FixedFrameRate = true;

            var maxFps = via.Application.MaxFps;
            var isHighFps = isBattleMain && _isBattleFpsApplied && maxFps > 60f;
            SetHighFpsHooksEnabled(isHighFps);
            // Match Havok cloth simulation rate to MaxFps so character cloth/hair animates smoothly.
            SetHavokFps(isHighFps ? (int)MathF.Round(maxFps) : 60);
        }
        catch (Exception ex)
        {
            SetHighFpsHooksEnabled(false);
            API.LogError($"[BattleFramerate] Exception in OnApplyFrameRatePost: {ex}");
        }
    }

    [MethodHook(typeof(app.bFlowManager.FlowWork), nameof(app.bFlowManager.FlowWork.resetFrameRate),
        MethodHookType.Post)]
    public static void OnResetFrameRatePost(ref ulong retval)
    {
        _isInBattleMain = false;
        _isBattleFpsApplied = false;
        _materialsReady = false;
        SetHighFpsHooksEnabled(false);
        UpdateBFlowFrameRateSettings(60);
        SetHavokFps(60);
    }

    private static void OnFlowTransition(app.bFlowManager.FlowWork flowWork)
    {
        if (!_isInitialized || flowWork == null || flowWork.SceneId != app.constant.scn.Index.eBattleMain)
        {
            _isInBattleMain = false;
            _isBattleFpsApplied = false;
            _materialsReady = false;
            SetHighFpsHooksEnabled(false);
            UpdateBFlowFrameRateSettings(60);
        }
    }

    private static void SetHighFpsHooksEnabled(bool enabled)
    {
        if (_isHighFpsHooksEnabled == enabled) return;
        _isHighFpsHooksEnabled = enabled;

        if (!enabled)
        {
            SetHavokFps(60);
            ResetHighFpsState();
        }
    }

    private static void SetHavokFps(int fps)
    {
        try
        {
            if (via.havok.System.Fps != fps)
                via.havok.System.Fps = fps;
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleFramerate] Failed to set via.havok.System.Fps to {fps}: {ex}");
        }
    }

    // Unlock non-60 battle FPS only after fighter costume meshes and materials finish loading.
    [MethodHook(typeof(app.battle.uBattleCore), "isMaterialReady", MethodHookType.Post)]
    public static void OnIsMaterialReadyPost(ref ulong retval)
    {
        if (!_isInitialized || !_isInBattleMain || _materialsReady || (retval & 0xFF) == 0) return;

        try
        {
            _materialsReady = true;
            ApplyEffectiveBattleFrameRate();
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleFramerate] Exception in OnIsMaterialReadyPost: {ex}");
        }
    }

    // Clear interpolated history whenever a match, round, or training mode reset occurs.
    [MethodHook(typeof(app.battle.uBattleCore), nameof(app.battle.uBattleCore.resetBattle), MethodHookType.Pre)]
    public static PreHookResult OnResetBattlePre(Span<ulong> args)
    {
        if (IsHighFpsHooksEnabled) ResetHighFpsState();
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.battle.uBattleCore), "endBattle(System.Boolean)", MethodHookType.Pre)]
    public static PreHookResult OnEndBattlePre(Span<ulong> args)
    {
        if (IsHighFpsHooksEnabled) ResetHighFpsState();
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.battle.uBattleCore), nameof(app.battle.uBattleCore.startTrainingRound),
        MethodHookType.Pre)]
    public static PreHookResult OnStartTrainingRoundPre(Span<ulong> args)
    {
        if (IsHighFpsHooksEnabled) ResetHighFpsState();
        return PreHookResult.Continue;
    }

    private static void ResetHighFpsState()
    {
        BattleClock.Reset();
        FighterInterpolator.Reset();
        CameraInterpolator.Reset();
        BattleObjectsInterpolator.Reset();
        ZeroTickGate.Reset();
        ShaderTimerFix.Reset();
        InputTriggerFix.Reset();
    }

    private static void ApplyEffectiveBattleFrameRate()
    {
        if (!_isInitialized || !_isInBattleMain) return;

        var targetFps = GetEffectiveTargetFps();
        var wantApplied = targetFps != 60;
        if (!wantApplied && !_isBattleFpsApplied) return;

        var bFlow = GameSingletonManager.BFlowManager;
        if (bFlow == null || bFlow.MainFlowID != app.constant.scn.Index.eBattleMain) return;

        _isBattleFpsApplied = wantApplied;
        UpdateBFlowFrameRateSettings(targetFps);
        bFlow.applyFrameRate();
    }

    internal static void SetForceVanilla60(Vanilla60Reason reason, bool force60)
    {
        if (!_isInitialized) return;

        var next = force60 ? _forceVanilla60Reasons | reason : _forceVanilla60Reasons & ~reason;
        if (next == _forceVanilla60Reasons) return;

        var wasForced = _forceVanilla60Reasons != Vanilla60Reason.None;
        _forceVanilla60Reasons = next;
        var isForced = _forceVanilla60Reasons != Vanilla60Reason.None;

        if (wasForced != isForced && _isInBattleMain && _materialsReady)
            ApplyEffectiveBattleFrameRate();
    }

    private static int GetEffectiveTargetFps()
    {
        return _forceVanilla60Reasons != Vanilla60Reason.None ? 60 : ModConfig.Instance?.BattleFramerate ?? 60;
    }

    private static void OnBFlowManagerReady()
    {
        if (!_isInitialized || ModConfig.Instance == null) return;

        var bFlow = GameSingletonManager.BFlowManager;
        if (bFlow != null && bFlow.MainFlowID == app.constant.scn.Index.eBattleMain)
        {
            _isInBattleMain = true;
            _materialsReady = true;
            ApplyEffectiveBattleFrameRate();
            return;
        }

        UpdateBFlowFrameRateSettings(60);
        bFlow?.applyFrameRate();
    }

    private static void UpdateBFlowFrameRateSettings(float targetFps)
    {
        var frameRateList = GameSingletonManager.BFlowManager?.m_fr_settings;
        if (frameRateList == null) return;

        for (var i = 0; i < frameRateList.Count; i++)
        {
            var frameRate = frameRateList[i];
            if (frameRate != null &&
                (frameRate.PlatformType & via.Application.RuntimeTargetType.TargetMachine_Mask) ==
                via.Application.RuntimeTargetType.TargetMachine_PC)
                frameRate.FrameRateFGBattle = targetFps;
        }
    }

    public static void Unload()
    {
        if (!_isInitialized) return;

        _isInitialized = false;
        _forceVanilla60Reasons = Vanilla60Reason.None;
        _isInBattleMain = false;
        _isBattleFpsApplied = false;
        _materialsReady = false;
        _isApplyingBattleMain = false;
        _shouldDisableFixedFrameRate = false;
        SetHighFpsHooksEnabled(false);
        SetHavokFps(60);
        ResetHighFpsState();

        try
        {
            BFlowHooks.UnregisterFlowTransitionCallback(OnFlowTransition);
            foreach (var mod in _modificationRequests) OptionsSettingsManager.UnregisterModification(mod);
            _modificationRequests.Clear();

            UpdateBFlowFrameRateSettings(60f);
            GameSingletonManager.BFlowManager?.applyFrameRate();
        }
        catch (Exception ex)
        {
            API.LogError($"[BattleFramerate] Exception in Unload: {ex}");
        }
    }
}