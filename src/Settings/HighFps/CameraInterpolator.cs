using System.Numerics;
using SF6_Plugin_Core.Memory;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Fixes battle camera pursuit speed and 60Hz camera judder above 60 FPS by gating
///     <see cref="app.CameraBehavior.UpdateBattle" /> to 60Hz and interpolating camera transform/FOV phase-synced to
///     fighters.
/// </summary>
internal static class CameraInterpolator
{
    private const float CutPosDistSq = 6.25f; // >= 2.5 units treated as camera cut
    private const float CutRotAbsDot = 0.90f;
    private const int HistoryMask = 7;

    private static readonly object _camLock = new();
    private static readonly CamSnapshot[] _history = new CamSnapshot[8];
    private static readonly NativeTransformScratch _scratch = new();
    private static readonly NativeTransformScratch _jointScratch = new();

    private static ulong _cachedCamAddr;
    private static app.CameraBehavior? _cachedBehavior;
    private static via.Transform? _cachedTransform;
    private static via.Joint? _cachedCamJoint;
    private static via.Camera? _cachedCameraComp;
    private static int _lastSnapTick = -1;
    private static ulong _lastUpdateBattleAddr;
    private static int _lastUpdateBattleTick = -1;
    private static CamSnapshot _latest;
    private static bool _hasLatest;

    [ThreadStatic] private static ulong _currentCamAddr;

    static CameraInterpolator()
    {
        ClearHistoryLocked();
    }

    // Gate UpdateBattle so exponential HOKAN_X/Y/Z pursuit smoothing only steps once per 60Hz battle tick.
    [MethodHook(typeof(app.CameraBehavior), "UpdateBattle", MethodHookType.Pre)]
    public static PreHookResult OnUpdateBattlePre(Span<ulong> args)
    {
        if (!BattleFramerate.IsHighFpsHooksEnabled || args.Length < 2) return PreHookResult.Continue;

        var addr = args[1];
        var tickId = BattleClock.TickId;
        if (addr == _lastUpdateBattleAddr && _lastUpdateBattleTick == tickId)
            return PreHookResult.Skip;

        _lastUpdateBattleAddr = addr;
        _lastUpdateBattleTick = tickId;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.CameraBehavior), nameof(app.CameraBehavior.OnLateUpdate), MethodHookType.Pre)]
    public static PreHookResult OnLateUpdatePre(Span<ulong> args)
    {
        _currentCamAddr = BattleFramerate.IsHighFpsHooksEnabled && args.Length >= 2 ? args[1] : 0;
        return PreHookResult.Continue;
    }

    [MethodHook(typeof(app.CameraBehavior), nameof(app.CameraBehavior.OnLateUpdate), MethodHookType.Post)]
    public static void OnLateUpdatePost(ref ulong retval)
    {
        var addr = _currentCamAddr;
        _currentCamAddr = 0;
        if (addr == 0 || !BattleFramerate.IsHighFpsHooksEnabled) return;

        try
        {
            lock (_camLock)
            {
                if (addr != _cachedCamAddr || _cachedBehavior == null)
                {
                    ClearHistoryLocked();
                    _cachedBehavior = MemoryHelpers.GetAddressAs<app.CameraBehavior>(addr);
                    _cachedCamAddr = addr;
                    _cachedTransform = _cachedBehavior.CameraObject?.Transform;
                    _cachedCamJoint = ResolveCamJoint(_cachedTransform);
                    _cachedCameraComp = _cachedBehavior.CameraComp;
                }

                _cachedTransform ??= _cachedBehavior.CameraObject?.Transform;
                if (_cachedCamJoint == null || !_cachedCamJoint.Valid)
                    _cachedCamJoint = ResolveCamJoint(_cachedTransform);
                _cachedCameraComp ??= _cachedBehavior.CameraComp;
                if (_cachedTransform == null || _cachedCameraComp == null) return;

                BattleClock.EnsureChronosUpdated();

                var tickId = BattleClock.TickId;
                if (_lastSnapTick != tickId)
                {
                    _lastSnapTick = tickId;
                    var hasJoint = _cachedCamJoint != null && _cachedCamJoint.Valid;
                    var snap = new CamSnapshot
                    {
                        Tick = tickId,
                        Pos = HighFpsMath.ReadVec3(_cachedTransform.Position),
                        Rot = HighFpsMath.ReadQuat(_cachedTransform.Rotation),
                        Fov = _cachedCameraComp.FOV,
                        HasJoint = hasJoint,
                        JointLocalPos = hasJoint ? HighFpsMath.ReadVec3(_cachedCamJoint!.LocalPosition) : Vector3.Zero,
                        JointLocalRot = hasJoint ? HighFpsMath.ReadQuat(_cachedCamJoint!.LocalRotation) : Quaternion.Identity
                    };
                    _history[tickId & HistoryMask] = snap;
                    _latest = snap;
                    _hasLatest = true;
                }

                if (!_hasLatest) return;

                // Match the exact (VisTick, VisAlpha) phase used when rendering fighters this frame.
                var hasVisTick = BattleClock.VisTick >= 0;
                var targetTick = hasVisTick ? BattleClock.VisTick : tickId;
                var targetAlpha = hasVisTick ? BattleClock.VisAlpha : BattleClock.Alpha;

                var currSlot = _history[targetTick & HistoryMask];
                var curr = currSlot.Tick == targetTick ? currSlot : _latest;
                var prevSlot = _history[(targetTick - 1) & HistoryMask];
                var prev = prevSlot.Tick == targetTick - 1 ? prevSlot : curr;

                var distSq = Vector3.DistanceSquared(prev.Pos, curr.Pos);
                var absDot = HighFpsMath.AbsDot(prev.Rot, curr.Rot);
                var isRootCut = distSq >= CutPosDistSq || absDot < CutRotAbsDot;
                var isJointCut = prev.HasJoint != curr.HasJoint ||
                                 (curr.HasJoint &&
                                  (Vector3.DistanceSquared(prev.JointLocalPos, curr.JointLocalPos) >= CutPosDistSq ||
                                   HighFpsMath.AbsDot(prev.JointLocalRot, curr.JointLocalRot) < CutRotAbsDot));
                var isCut = isRootCut || isJointCut;

                if (!isCut && !BattleClock.IsCameraFrozen && prev.Tick != curr.Tick)
                {
                    _cachedTransform.Position = _scratch.WriteVec3(Vector3.Lerp(prev.Pos, curr.Pos, targetAlpha));
                    _cachedTransform.Rotation =
                        _scratch.WriteQuat(HighFpsMath.Nlerp(prev.Rot, curr.Rot, targetAlpha));
                    _cachedCameraComp.FOV = prev.Fov + (curr.Fov - prev.Fov) * targetAlpha;
                    if (curr.HasJoint && prev.HasJoint && _cachedCamJoint != null && _cachedCamJoint.Valid)
                    {
                        _cachedCamJoint.LocalPosition =
                            _jointScratch.WriteVec3(Vector3.Lerp(prev.JointLocalPos, curr.JointLocalPos, targetAlpha));
                        _cachedCamJoint.LocalRotation =
                            _jointScratch.WriteQuat(HighFpsMath.Nlerp(prev.JointLocalRot, curr.JointLocalRot,
                                targetAlpha));
                    }
                }
                else
                {
                    _cachedTransform.Position = _scratch.WriteVec3(curr.Pos);
                    _cachedTransform.Rotation = _scratch.WriteQuat(curr.Rot);
                    _cachedCameraComp.FOV = curr.Fov;
                    if (curr.HasJoint && _cachedCamJoint != null && _cachedCamJoint.Valid)
                    {
                        _cachedCamJoint.LocalPosition = _jointScratch.WriteVec3(curr.JointLocalPos);
                        _cachedCamJoint.LocalRotation = _jointScratch.WriteQuat(curr.JointLocalRot);
                    }
                }
            }
        }
        catch (Exception ex)
        {
            API.LogError($"[CameraInterpolator] Exception in OnLateUpdatePost: {ex}");
        }
    }

    [MethodHook(typeof(app.CameraBehavior), nameof(app.CameraBehavior.onDestroy), MethodHookType.Pre)]
    public static PreHookResult OnDestroyPre(Span<ulong> args)
    {
        Reset();
        return PreHookResult.Continue;
    }

    internal static void Reset()
    {
        lock (_camLock)
        {
            _cachedCamAddr = 0;
            _cachedBehavior = null;
            _cachedTransform = null;
            _cachedCamJoint = null;
            _cachedCameraComp = null;
            _scratch.Clear();
            _jointScratch.Clear();
            ClearHistoryLocked();
        }

        _lastUpdateBattleAddr = 0;
        _lastUpdateBattleTick = -1;
        _currentCamAddr = 0;
    }

    private static void ClearHistoryLocked()
    {
        _lastSnapTick = -1;
        _hasLatest = false;
        _latest = default;
        for (var i = 0; i < _history.Length; i++)
            _history[i].Tick = -1;
    }

    private static via.Joint? ResolveCamJoint(via.Transform? tf)
    {
        var joints = tf?.Joints;
        return joints is { Length: > 0 } ? joints[0] : null;
    }

    private struct CamSnapshot
    {
        public int Tick;
        public Vector3 Pos;
        public Quaternion Rot;
        public float Fov;
        public bool HasJoint;
        public Vector3 JointLocalPos;
        public Quaternion JointLocalRot;
    }
}