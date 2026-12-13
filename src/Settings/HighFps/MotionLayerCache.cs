namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Caches <see cref="via.motion.TreeLayer" /> proxies and interpolates 60Hz animation frames and blend weights
///     between simulation ticks so skeletal playback and action cross-fades stay smooth above 60 FPS.
/// </summary>
internal sealed class MotionLayerCache
{
    private const uint EmptyMotionId = uint.MaxValue;

    private LayerState[] _layers = [];

    private via.motion.Motion? _mot;

    internal void Snapshot(via.motion.Motion? mot)
    {
        if (mot == null)
        {
            _mot = null;
            _layers = [];
            return;
        }

        var count = (int)mot.getLayerCount();
        if (count <= 0)
        {
            _mot = mot;
            _layers = [];
            return;
        }

        if (!ReferenceEquals(mot, _mot) || _layers.Length != count)
        {
            _mot = mot;
            _layers = new LayerState[count];
            for (var i = 0; i < count; i++)
                _layers[i].Layer = mot.getLayer((uint)i);
        }

        for (var i = 0; i < count; i++)
        {
            ref var entry = ref _layers[i];
            var layer = entry.Layer ??= mot.getLayer((uint)i);
            if (layer == null) continue;

            var bank = layer.MotionBankID;
            var mid = layer.MotionID;
            var frame = layer.Frame;
            var blendRate = layer.BlendRate;

            if (entry.HasState && entry.BankId == bank && entry.MotionId == mid && mid != EmptyMotionId)
            {
                entry.PrevFrame = entry.CurrFrame;
                entry.CurrFrame = frame;
                entry.PrevBlendRate = entry.CurrBlendRate;
                entry.CurrBlendRate = blendRate;
            }
            else
            {
                entry.BankId = bank;
                entry.MotionId = mid;
                entry.PrevFrame = frame;
                entry.CurrFrame = frame;
                entry.PrevBlendRate = blendRate;
                entry.CurrBlendRate = blendRate;
                entry.HasState = mid != EmptyMotionId;
            }
        }
    }

    internal bool Apply(float alpha)
    {
        var appliedAny = false;
        var layers = _layers;
        for (var i = 0; i < layers.Length; i++)
        {
            ref readonly var entry = ref layers[i];
            if (!entry.HasState || entry.Layer == null) continue;

            // Interpolate forward frame progression while skipping animation loops/rewinds.
            var df = entry.CurrFrame - entry.PrevFrame;
            if (df > 0f && df < 3f)
            {
                entry.Layer.Frame = entry.PrevFrame + df * alpha;
                appliedAny = true;
            }

            // Interpolate multi-tick layer cross-fades while skipping instant 0 <-> 1 cuts.
            var dBr = entry.CurrBlendRate - entry.PrevBlendRate;
            if (MathF.Abs(dBr) > 0.0001f && MathF.Abs(dBr) < 0.99f)
            {
                entry.Layer.BlendRate = entry.PrevBlendRate + dBr * alpha;
                appliedAny = true;
            }
        }

        return appliedAny;
    }

    internal void Reset()
    {
        _mot = null;
        _layers = [];
    }

    private struct LayerState
    {
        public via.motion.TreeLayer? Layer;
        public uint BankId;
        public uint MotionId;
        public float PrevFrame;
        public float CurrFrame;
        public float PrevBlendRate;
        public float CurrBlendRate;
        public bool HasState;
    }
}