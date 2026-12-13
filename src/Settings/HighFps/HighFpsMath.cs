using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace SF6_EXS.Settings.HighFps;

/// <summary>
///     Stateless vector/quaternion math helpers for sub-frame interpolation.
/// </summary>
internal static class HighFpsMath
{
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
///     Reads and writes <see cref="via.Transform" /> and <see cref="via.Joint" /> vectors/quaternions directly
///     via cached <see cref="REFrameworkNET.Method" /> calls, bypassing <see cref="REFrameworkNET.ValueType" />.
///     <para>
///         <see cref="REFrameworkNET.ValueType" /> stores its backing bytes in a movable managed array whose pin
///         expires before native/JIT reads/writes complete, allowing GC compaction on concurrent worker threads
///         to corrupt the managed heap with stale pointer writes. Using stack-allocated <see cref="InvokeRet" />
///         for reads and a Pinned Object Heap (POH) scratch buffer passed as <see cref="IntPtr" /> for writes
///         prevents GC relocation and avoids per-call heap allocations.
///     </para>
/// </summary>
internal static class NativeTransform
{
    private static readonly REFrameworkNET.Method? GetPosMethod = via.Transform.REFType.GetMethod("get_Position");
    private static readonly REFrameworkNET.Method? SetPosMethod = via.Transform.REFType.GetMethod("set_Position");
    private static readonly REFrameworkNET.Method? GetRotMethod = via.Transform.REFType.GetMethod("get_Rotation");
    private static readonly REFrameworkNET.Method? SetRotMethod = via.Transform.REFType.GetMethod("set_Rotation");

    private static readonly REFrameworkNET.Method? GetJointLocalPosMethod =
        via.Joint.REFType.GetMethod("get_LocalPosition");

    private static readonly REFrameworkNET.Method? SetJointLocalPosMethod =
        via.Joint.REFType.GetMethod("set_LocalPosition");

    private static readonly REFrameworkNET.Method? GetJointLocalRotMethod =
        via.Joint.REFType.GetMethod("get_LocalRotation");

    private static readonly REFrameworkNET.Method? SetJointLocalRotMethod =
        via.Joint.REFType.GetMethod("set_LocalRotation");

    private static readonly object[] EmptyArgs = [];

    [ThreadStatic] private static ThreadScratch? _scratch;

    static NativeTransform()
    {
        if (GetPosMethod == null || SetPosMethod == null ||
            GetRotMethod == null || SetRotMethod == null ||
            GetJointLocalPosMethod == null || SetJointLocalPosMethod == null ||
            GetJointLocalRotMethod == null || SetJointLocalRotMethod == null)
        {
            API.LogError(
                $"[NativeTransform] Missing cached method(s): " +
                $"tf({GetPosMethod != null},{SetPosMethod != null},{GetRotMethod != null},{SetRotMethod != null}) " +
                $"joint({GetJointLocalPosMethod != null},{SetJointLocalPosMethod != null},{GetJointLocalRotMethod != null},{SetJointLocalRotMethod != null})");
        }
    }

    internal static Vector3 GetPosition(via.Transform tf)
    {
        if (GetPosMethod == null) return Vector3.Zero;
        var ret = GetPosMethod.Invoke(Unwrap(tf), EmptyArgs);
        return Unsafe.ReadUnaligned<Vector3>(ref ret.Bytes);
    }

    internal static Quaternion GetRotation(via.Transform tf)
    {
        if (GetRotMethod == null) return Quaternion.Identity;
        var ret = GetRotMethod.Invoke(Unwrap(tf), EmptyArgs);
        return Unsafe.ReadUnaligned<Quaternion>(ref ret.Bytes);
    }

    internal static void SetPosition(via.Transform tf, Vector3 v)
    {
        if (SetPosMethod == null) return;
        var scratch = _scratch ??= new ThreadScratch();
        scratch.WriteVec3(v);
        SetPosMethod.Invoke(Unwrap(tf), scratch.VecArg);
        GC.KeepAlive(scratch);
    }

    internal static void SetRotation(via.Transform tf, Quaternion q)
    {
        if (SetRotMethod == null) return;
        var scratch = _scratch ??= new ThreadScratch();
        scratch.WriteQuat(q);
        SetRotMethod.Invoke(Unwrap(tf), scratch.QuatArg);
        GC.KeepAlive(scratch);
    }

    internal static Vector3 GetLocalPosition(via.Joint joint)
    {
        if (GetJointLocalPosMethod == null) return Vector3.Zero;
        var ret = GetJointLocalPosMethod.Invoke(Unwrap(joint), EmptyArgs);
        return Unsafe.ReadUnaligned<Vector3>(ref ret.Bytes);
    }

    internal static Quaternion GetLocalRotation(via.Joint joint)
    {
        if (GetJointLocalRotMethod == null) return Quaternion.Identity;
        var ret = GetJointLocalRotMethod.Invoke(Unwrap(joint), EmptyArgs);
        return Unsafe.ReadUnaligned<Quaternion>(ref ret.Bytes);
    }

    internal static void SetLocalPosition(via.Joint joint, Vector3 v)
    {
        if (SetJointLocalPosMethod == null) return;
        var scratch = _scratch ??= new ThreadScratch();
        scratch.WriteVec3(v);
        SetJointLocalPosMethod.Invoke(Unwrap(joint), scratch.VecArg);
        GC.KeepAlive(scratch);
    }

    internal static void SetLocalRotation(via.Joint joint, Quaternion q)
    {
        if (SetJointLocalRotMethod == null) return;
        var scratch = _scratch ??= new ThreadScratch();
        scratch.WriteQuat(q);
        SetJointLocalRotMethod.Invoke(Unwrap(joint), scratch.QuatArg);
        GC.KeepAlive(scratch);
    }

    private static object Unwrap(object proxy)
    {
        return (proxy is IProxy p ? p.GetInstance() : null) ?? proxy;
    }

    private sealed class ThreadScratch
    {
        private readonly byte[] _pohBuffer = GC.AllocateArray<byte>(48, true);
        private readonly int _quatOffset;
        private readonly int _vecOffset;
        public readonly object[] QuatArg;
        public readonly object[] VecArg;

        public ThreadScratch()
        {
            var baseAddr = (nuint)Marshal.UnsafeAddrOfPinnedArrayElement(_pohBuffer, 0);
            var aligned = (baseAddr + 15u) & ~(nuint)15u;
            _vecOffset = (int)(aligned - baseAddr);
            _quatOffset = _vecOffset + 16;
            VecArg = [(IntPtr)(nint)aligned];
            QuatArg = [(IntPtr)(nint)(aligned + 16u)];
        }

        public void WriteVec3(Vector3 v)
        {
            Unsafe.WriteUnaligned(
                ref Unsafe.Add(ref MemoryMarshal.GetArrayDataReference(_pohBuffer), _vecOffset),
                new Vector4(v.X, v.Y, v.Z, 0f));
        }

        public void WriteQuat(Quaternion q)
        {
            Unsafe.WriteUnaligned(
                ref Unsafe.Add(ref MemoryMarshal.GetArrayDataReference(_pohBuffer), _quatOffset),
                q);
        }
    }
}