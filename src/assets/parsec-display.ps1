param([ValidateSet('probe', 'mount')][string]$Mode)
$ErrorActionPreference = 'Stop'
if ($Mode -eq 'mount' -and [System.Diagnostics.Process]::GetCurrentProcess().SessionId -eq 0) {
  [Console]::Error.WriteLine('Mounting the virtual display requires an interactive Windows session.')
  exit 1
}
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

public static class MascParsecDisplay {
    // Parsec VDD device interface and IOCTLs documented by nomi-san/parsec-vdd.
    private static Guid adapter = new Guid("00B41627-04C4-429E-A26E-0265CF50C8FA");
    private const uint Add = 0x0022E004, Remove = 0x0022A008, Update = 0x0022A00C, Version = 0x0022E010;
    private static readonly IntPtr Invalid = new IntPtr(-1);

    [StructLayout(LayoutKind.Sequential)]
    private struct InterfaceData { public uint Size; public Guid ClassGuid; public uint Flags; public IntPtr Reserved; }
    [StructLayout(LayoutKind.Sequential)]
    private struct Overlapped { public IntPtr Internal, InternalHigh; public uint Offset, OffsetHigh; public IntPtr Event; }

    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr SetupDiGetClassDevs(ref Guid guid, string enumerator, IntPtr parent, uint flags);
    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiEnumDeviceInterfaces(IntPtr set, IntPtr device, ref Guid guid, uint index, ref InterfaceData data);
    [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetupDiGetDeviceInterfaceDetail(IntPtr set, ref InterfaceData data, IntPtr detail, uint size, out uint required, IntPtr device);
    [DllImport("setupapi.dll", SetLastError = true)]
    private static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFile(string name, uint access, uint sharing, IntPtr security, uint creation, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateEvent(IntPtr attributes, bool manualReset, bool initialState, IntPtr name);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(SafeFileHandle handle, uint code, IntPtr input, uint inputLength, IntPtr output, uint outputLength, out uint received, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetOverlappedResultEx(SafeFileHandle handle, IntPtr overlapped, out uint received, uint timeout, bool alertable);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CancelIoEx(SafeFileHandle handle, IntPtr overlapped);

    private static string FindDevice() {
        IntPtr set = SetupDiGetClassDevs(ref adapter, null, IntPtr.Zero, 0x12);
        if (set == Invalid) throw new Win32Exception(Marshal.GetLastWin32Error());
        try {
            for (uint index = 0; ; index++) {
                InterfaceData data = new InterfaceData();
                data.Size = (uint)Marshal.SizeOf(typeof(InterfaceData));
                if (!SetupDiEnumDeviceInterfaces(set, IntPtr.Zero, ref adapter, index, ref data)) {
                    int error = Marshal.GetLastWin32Error();
                    if (error == 259) break;
                    throw new Win32Exception(error);
                }
                uint size;
                SetupDiGetDeviceInterfaceDetail(set, ref data, IntPtr.Zero, 0, out size, IntPtr.Zero);
                if (size == 0) continue;
                IntPtr detail = Marshal.AllocHGlobal((int)size);
                try {
                    Marshal.WriteInt32(detail, IntPtr.Size == 8 ? 8 : 6);
                    if (SetupDiGetDeviceInterfaceDetail(set, ref data, detail, size, out size, IntPtr.Zero))
                        return Marshal.PtrToStringUni(IntPtr.Add(detail, 4));
                } finally { Marshal.FreeHGlobal(detail); }
            }
        } finally { SetupDiDestroyDeviceInfoList(set); }
        throw new InvalidOperationException("Parsec VDD driver not found");
    }

    private static uint Request(SafeFileHandle handle, uint code, ushort index = 0) {
        IntPtr evt = CreateEvent(IntPtr.Zero, true, false, IntPtr.Zero);
        if (evt == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        IntPtr request = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(Overlapped)));
        IntPtr input = Marshal.AllocHGlobal(32);
        IntPtr output = Marshal.AllocHGlobal(4);
        uint received;
        try {
            byte[] bytes = new byte[32];
            bytes[0] = (byte)(index >> 8);
            bytes[1] = (byte)index;
            Marshal.Copy(bytes, 0, input, bytes.Length);
            Marshal.StructureToPtr(new Overlapped { Event = evt }, request, false);
            if (!DeviceIoControl(handle, code, input, 32, output, 4, out received, request)) {
                int error = Marshal.GetLastWin32Error();
                if (error != 997) throw new Win32Exception(error);
                if (!GetOverlappedResultEx(handle, request, out received, 5000, false)) {
                    error = Marshal.GetLastWin32Error();
                    CancelIoEx(handle, request);
                    // The driver may still write into these buffers until cancellation completes.
                    GetOverlappedResultEx(handle, request, out received, 0xFFFFFFFF, false);
                    throw new Win32Exception(error);
                }
            }
            if ((code == Add || code == Version) && received < 4) throw new InvalidOperationException("Incomplete Parsec VDD response");
            return received >= 4 ? unchecked((uint)Marshal.ReadInt32(output)) : 0;
        } finally {
            Marshal.FreeHGlobal(output);
            Marshal.FreeHGlobal(input);
            Marshal.FreeHGlobal(request);
            CloseHandle(evt);
        }
    }

    public static void Run(string mode) {
        using (SafeFileHandle handle = CreateFile(FindDevice(), 0xC0000000, 3, IntPtr.Zero, 3, 0xE0000080, IntPtr.Zero)) {
            if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            if (mode == "probe") {
                Console.WriteLine("ready:" + Request(handle, Version));
                return;
            }
            uint rawIndex = Request(handle, Add);
            if (rawIndex > UInt16.MaxValue) throw new InvalidOperationException("Invalid Parsec VDD monitor index");
            ushort index = (ushort)rawIndex;
            try {
                Request(handle, Update);
                // Pipe EOF also arrives when the hosting backend exits unexpectedly.
                Task<string> finished = Task.Run(() => Console.ReadLine());
                Console.WriteLine("ready:" + index);
                while (!finished.Wait(50)) Request(handle, Update);
            } finally {
                Request(handle, Remove, index);
                Request(handle, Update);
                Console.WriteLine("removed");
            }
        }
    }
}
'@
try { [MascParsecDisplay]::Run($Mode) }
catch {
  [Console]::Error.WriteLine($_.Exception.GetBaseException().Message)
  exit 1
}
