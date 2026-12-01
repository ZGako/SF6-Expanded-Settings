using System.Numerics;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Stateless vector/quaternion math helpers for sub-frame interpolation.
/// </summary>
internal static class HighFpsMath
{
    internal static Vector3 ReadVec3(via.vec3 v)
    {
        return new Vector3(v.x, v.y, v.z);
    }

    internal static Quaternion ReadQuat(via.Quaternion q)
    {
        return new Quaternion(q.x, q.y, q.z, q.w);
    }

    internal static float AbsDot(Quaternion a, Quaternion b)
    {
        return MathF.Abs(Quaternion.Dot(a, b));
    }

    internal static Quaternion Nlerp(Quaternion a, Quaternion b, float t)
    {
        if (Quaternion.Dot(a, b) < 0f)
            b = new Quaternion(-b.X, -b.Y, -b.Z, -b.W);

        var r = new Quaternion(
            a.X + (b.X - a.X) * t,
            a.Y + (b.Y - a.Y) * t,
            a.Z + (b.Z - a.Z) * t,
            a.W + (b.W - a.W) * t);
        var lenSq = r.LengthSquared();
        return lenSq > 0f ? Quaternion.Multiply(r, 1f / MathF.Sqrt(lenSq)) : b;
    }
}

/// <summary>
///     Per-entity reusable native <see cref="via.vec3" /> and <see cref="via.Quaternion" /> scratch buffers.
///     Kept per instance rather than static because RE Engine updates entities concurrently across worker threads.
/// </summary>
internal sealed class NativeTransformScratch
{
    private via.Quaternion? _quat;
    private REFrameworkNET.ValueType? _quatVt;
    private via.vec3? _vec3;
    private REFrameworkNET.ValueType? _vec3Vt;

    internal via.vec3 WriteVec3(Vector3 v)
    {
        if (_vec3 == null)
        {
            _vec3Vt = via.vec3.REFType.CreateValueType();
            _vec3 = _vec3Vt.As<via.vec3>();
        }

        _vec3.x = v.X;
        _vec3.y = v.Y;
        _vec3.z = v.Z;
        return _vec3;
    }

    internal via.Quaternion WriteQuat(Quaternion q)
    {
        if (_quat == null)
        {
            _quatVt = via.Quaternion.REFType.CreateValueType();
            _quat = _quatVt.As<via.Quaternion>();
        }

        _quat.x = q.X;
        _quat.y = q.Y;
        _quat.z = q.Z;
        _quat.w = q.W;
        return _quat;
    }

    internal void Clear()
    {
        _vec3 = null;
        _vec3Vt = null;
        _quat = null;
        _quatVt = null;
    }
}