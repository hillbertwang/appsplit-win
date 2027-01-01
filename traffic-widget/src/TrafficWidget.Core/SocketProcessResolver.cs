using System.Diagnostics;
using System.Net;
using System.Runtime.InteropServices;

namespace TrafficWidget.Core;

public sealed record ResolvedProcessInfo(string ProcessPath, string ProcessName);

public sealed record SocketTableEntry(
    string Network,
    IPAddress LocalAddress,
    int LocalPort,
    uint OwningPid,
    uint TcpState = 0);

public interface ISocketProcessSnapshot
{
    bool TryResolve(string network, string sourceIp, int sourcePort, out ResolvedProcessInfo info);
}

public interface ISocketProcessResolver
{
    ISocketProcessSnapshot CaptureSnapshot(bool needTcp, bool needUdp);
}

public sealed class SocketProcessSnapshot : ISocketProcessSnapshot
{
    private readonly IReadOnlyList<SocketTableEntry> _entries;
    private readonly Func<uint, ResolvedProcessInfo?> _pidLookup;
    private readonly Dictionary<uint, ResolvedProcessInfo?> _pidCache = [];

    public SocketProcessSnapshot(
        IReadOnlyList<SocketTableEntry> entries,
        Func<uint, ResolvedProcessInfo?> pidLookup)
    {
        _entries = entries;
        _pidLookup = pidLookup;
    }

    public bool TryResolve(string network, string sourceIp, int sourcePort, out ResolvedProcessInfo info)
    {
        info = new ResolvedProcessInfo(string.Empty, string.Empty);
        if (sourcePort <= 0 || sourcePort > 65535 || _entries.Count == 0)
        {
            return false;
        }

        string normNet = string.IsNullOrWhiteSpace(network) ? "tcp" : network.Trim().ToLowerInvariant();
        IPAddress? parsedSrcIp = TryParseIp(sourceIp);

        uint? pid = FindBestPid(normNet, parsedSrcIp, sourcePort);
        if (!pid.HasValue || pid.Value == 0)
        {
            return false;
        }

        if (!_pidCache.TryGetValue(pid.Value, out var resolved))
        {
            resolved = _pidLookup(pid.Value);
            _pidCache[pid.Value] = resolved;
        }

        if (resolved is null ||
            (string.IsNullOrWhiteSpace(resolved.ProcessPath) && string.IsNullOrWhiteSpace(resolved.ProcessName)))
        {
            return false;
        }

        info = resolved;
        return true;
    }

    private uint? FindBestPid(string normNet, IPAddress? parsedSrcIp, int sourcePort)
    {
        IPAddress? normalizedSrcIp = parsedSrcIp?.IsIPv4MappedToIPv6 == true
            ? parsedSrcIp.MapToIPv4()
            : parsedSrcIp;

        SocketTableEntry? bestExact = null;
        bool exactAmbiguous = false;
        SocketTableEntry? bestWildcard = null;
        bool wildcardAmbiguous = false;
        uint? singlePortPid = null;
        bool portPidAmbiguous = false;

        foreach (var entry in _entries)
        {
            if (entry.OwningPid == 0 || entry.LocalPort != sourcePort)
            {
                continue;
            }

            if (!string.Equals(entry.Network, normNet, StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }

            if (singlePortPid is null)
            {
                singlePortPid = entry.OwningPid;
            }
            else if (singlePortPid.Value != entry.OwningPid)
            {
                portPidAmbiguous = true;
            }

            if (normalizedSrcIp is not null && AddressesEquivalent(entry.LocalAddress, normalizedSrcIp))
            {
                int score = ScoreTcpState(entry.TcpState);
                int bestScore = bestExact is null ? int.MinValue : ScoreTcpState(bestExact.TcpState);
                if (bestExact is null || score > bestScore)
                {
                    bestExact = entry;
                    exactAmbiguous = false;
                }
                else if (score == bestScore && entry.OwningPid != bestExact.OwningPid)
                {
                    exactAmbiguous = true;
                }
            }
            else if (IsWildcardAddress(entry.LocalAddress))
            {
                if (normalizedSrcIp is not null && entry.LocalAddress.AddressFamily != normalizedSrcIp.AddressFamily)
                {
                    continue;
                }

                int score = ScoreTcpState(entry.TcpState);
                int bestScore = bestWildcard is null ? int.MinValue : ScoreTcpState(bestWildcard.TcpState);
                if (bestWildcard is null || score > bestScore)
                {
                    bestWildcard = entry;
                    wildcardAmbiguous = false;
                }
                else if (score == bestScore && entry.OwningPid != bestWildcard.OwningPid)
                {
                    wildcardAmbiguous = true;
                }
            }
        }

        if (bestExact is not null)
        {
            return !exactAmbiguous ? bestExact.OwningPid : null;
        }

        if (bestWildcard is not null)
        {
            return !wildcardAmbiguous ? bestWildcard.OwningPid : null;
        }

        // Unambiguous port-only fallback handles NAT/interface-alias mismatches safely without misattribution.
        return !portPidAmbiguous ? singlePortPid : null;
    }

    private static int ScoreTcpState(uint tcpState) => tcpState switch
    {
        5 => 100, // MIB_TCP_STATE_ESTAB
        3 => 80,  // MIB_TCP_STATE_SYN_SENT
        4 => 80,  // MIB_TCP_STATE_SYN_RCVD
        8 => 60,  // MIB_TCP_STATE_CLOSE_WAIT
        6 => 50,  // MIB_TCP_STATE_FIN_WAIT1
        7 => 50,  // MIB_TCP_STATE_FIN_WAIT2
        9 => 40,  // MIB_TCP_STATE_CLOSING
        10 => 40, // MIB_TCP_STATE_LAST_ACK
        11 => 20, // MIB_TCP_STATE_TIME_WAIT
        2 => 10,  // MIB_TCP_STATE_LISTEN
        _ => 15   // Bound / UDP / other
    };

    private static IPAddress? TryParseIp(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }

        string cleaned = raw.Trim();
        int zoneIdx = cleaned.IndexOf('%');
        if (zoneIdx >= 0)
        {
            cleaned = cleaned[..zoneIdx];
        }

        return IPAddress.TryParse(cleaned, out var ip) ? ip : null;
    }

    private static bool AddressesEquivalent(IPAddress a, IPAddress b)
    {
        if (a.Equals(b))
        {
            return true;
        }

        if (a.IsIPv4MappedToIPv6 && b.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork)
        {
            return a.MapToIPv4().Equals(b);
        }

        if (b.IsIPv4MappedToIPv6 && a.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork)
        {
            return b.MapToIPv4().Equals(a);
        }

        return false;
    }

    private static bool IsWildcardAddress(IPAddress addr) =>
        addr.Equals(IPAddress.Any) || addr.Equals(IPAddress.IPv6Any);
}

public sealed class WindowsSocketProcessResolver : ISocketProcessResolver
{
    private const int AfInet = 2;
    private const int AfInet6 = 23;
    private const int TcpTableOwnerPidAll = 5;
    private const int UdpTableOwnerPid = 1;
    private const uint ErrorSuccess = 0;
    private const uint ErrorInsufficientBuffer = 122;
    private const uint ProcessQueryLimitedInformation = 0x1000;

    public ISocketProcessSnapshot CaptureSnapshot(bool needTcp, bool needUdp)
    {
        var entries = new List<SocketTableEntry>();
        if (needTcp)
        {
            ReadTcp4Entries(entries);
            ReadTcp6Entries(entries);
        }

        if (needUdp)
        {
            ReadUdp4Entries(entries);
            ReadUdp6Entries(entries);
        }

        return new SocketProcessSnapshot(entries, ResolvePidToProcessInfo);
    }

    public static int DecodeNetworkPort(uint rawPort) =>
        ((int)(rawPort & 0xFF) << 8) | (int)((rawPort >> 8) & 0xFF);

    public static IPAddress DecodeIpv4(uint rawAddr) =>
        new IPAddress((long)rawAddr);

    private static void ReadTcp4Entries(List<SocketTableEntry> target)
    {
        if (!TryCaptureTable(
            (IntPtr ptr, ref int size) => GetExtendedTcpTable(ptr, ref size, bOrder: false, AfInet, TcpTableOwnerPidAll, 0),
            out IntPtr buffer,
            out int bufferSize))
        {
            return;
        }

        try
        {
            if (bufferSize < 4) return;
            int count = Marshal.ReadInt32(buffer);
            const int rowSize = 24; // 6 x DWORD
            int offset = 4;

            for (int i = 0; i < count && offset + rowSize <= bufferSize; i++, offset += rowSize)
            {
                uint state = (uint)Marshal.ReadInt32(buffer, offset);
                uint localAddr = (uint)Marshal.ReadInt32(buffer, offset + 4);
                uint localPortRaw = (uint)Marshal.ReadInt32(buffer, offset + 8);
                uint owningPid = (uint)Marshal.ReadInt32(buffer, offset + 20);

                if (owningPid == 0) continue;
                int localPort = DecodeNetworkPort(localPortRaw);
                if (localPort <= 0) continue;

                target.Add(new SocketTableEntry("tcp", DecodeIpv4(localAddr), localPort, owningPid, state));
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    private static void ReadTcp6Entries(List<SocketTableEntry> target)
    {
        if (!TryCaptureTable(
            (IntPtr ptr, ref int size) => GetExtendedTcpTable(ptr, ref size, bOrder: false, AfInet6, TcpTableOwnerPidAll, 0),
            out IntPtr buffer,
            out int bufferSize))
        {
            return;
        }

        try
        {
            if (bufferSize < 4) return;
            int count = Marshal.ReadInt32(buffer);
            const int rowSize = 56; // 16 + 4 + 4 + 16 + 4 + 4 + 4 + 4
            int offset = 4;
            byte[] ipBytes = new byte[16];

            for (int i = 0; i < count && offset + rowSize <= bufferSize; i++, offset += rowSize)
            {
                uint localPortRaw = (uint)Marshal.ReadInt32(buffer, offset + 20);
                uint state = (uint)Marshal.ReadInt32(buffer, offset + 48);
                uint owningPid = (uint)Marshal.ReadInt32(buffer, offset + 52);

                if (owningPid == 0) continue;
                int localPort = DecodeNetworkPort(localPortRaw);
                if (localPort <= 0) continue;

                Marshal.Copy(IntPtr.Add(buffer, offset), ipBytes, 0, 16);
                target.Add(new SocketTableEntry("tcp", new IPAddress(ipBytes), localPort, owningPid, state));
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    private static void ReadUdp4Entries(List<SocketTableEntry> target)
    {
        if (!TryCaptureTable(
            (IntPtr ptr, ref int size) => GetExtendedUdpTable(ptr, ref size, bOrder: false, AfInet, UdpTableOwnerPid, 0),
            out IntPtr buffer,
            out int bufferSize))
        {
            return;
        }

        try
        {
            if (bufferSize < 4) return;
            int count = Marshal.ReadInt32(buffer);
            const int rowSize = 12; // 3 x DWORD
            int offset = 4;

            for (int i = 0; i < count && offset + rowSize <= bufferSize; i++, offset += rowSize)
            {
                uint localAddr = (uint)Marshal.ReadInt32(buffer, offset);
                uint localPortRaw = (uint)Marshal.ReadInt32(buffer, offset + 4);
                uint owningPid = (uint)Marshal.ReadInt32(buffer, offset + 8);

                if (owningPid == 0) continue;
                int localPort = DecodeNetworkPort(localPortRaw);
                if (localPort <= 0) continue;

                target.Add(new SocketTableEntry("udp", DecodeIpv4(localAddr), localPort, owningPid, 0));
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    private static void ReadUdp6Entries(List<SocketTableEntry> target)
    {
        if (!TryCaptureTable(
            (IntPtr ptr, ref int size) => GetExtendedUdpTable(ptr, ref size, bOrder: false, AfInet6, UdpTableOwnerPid, 0),
            out IntPtr buffer,
            out int bufferSize))
        {
            return;
        }

        try
        {
            if (bufferSize < 4) return;
            int count = Marshal.ReadInt32(buffer);
            const int rowSize = 28; // 16 + 4 + 4 + 4
            int offset = 4;
            byte[] ipBytes = new byte[16];

            for (int i = 0; i < count && offset + rowSize <= bufferSize; i++, offset += rowSize)
            {
                uint localPortRaw = (uint)Marshal.ReadInt32(buffer, offset + 20);
                uint owningPid = (uint)Marshal.ReadInt32(buffer, offset + 24);

                if (owningPid == 0) continue;
                int localPort = DecodeNetworkPort(localPortRaw);
                if (localPort <= 0) continue;

                Marshal.Copy(IntPtr.Add(buffer, offset), ipBytes, 0, 16);
                target.Add(new SocketTableEntry("udp", new IPAddress(ipBytes), localPort, owningPid, 0));
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    private delegate uint TableQueryDelegate(IntPtr buffer, ref int size);

    private static bool TryCaptureTable(TableQueryDelegate query, out IntPtr buffer, out int bufferSize)
    {
        buffer = IntPtr.Zero;
        bufferSize = 0;

        int requiredSize = 0;
        uint status = query(IntPtr.Zero, ref requiredSize);
        if (status != ErrorInsufficientBuffer && status != ErrorSuccess)
        {
            return false;
        }

        if (requiredSize <= 0)
        {
            return false;
        }

        for (int attempt = 0; attempt < 3; attempt++)
        {
            int allocSize = requiredSize + 4096;
            IntPtr mem = Marshal.AllocHGlobal(allocSize);
            try
            {
                int actualSize = allocSize;
                status = query(mem, ref actualSize);
                if (status == ErrorSuccess)
                {
                    buffer = mem;
                    bufferSize = allocSize;
                    return true;
                }

                Marshal.FreeHGlobal(mem);
                mem = IntPtr.Zero;

                if (status == ErrorInsufficientBuffer && actualSize > requiredSize)
                {
                    requiredSize = actualSize;
                    continue;
                }

                return false;
            }
            catch
            {
                if (mem != IntPtr.Zero)
                {
                    Marshal.FreeHGlobal(mem);
                }
                return false;
            }
        }

        return false;
    }

    private static ResolvedProcessInfo? ResolvePidToProcessInfo(uint pid)
    {
        if (pid == 0)
        {
            return null;
        }

        string fullPath = TryQueryProcessImagePath(pid);
        if (!string.IsNullOrWhiteSpace(fullPath))
        {
            string fileName = string.Empty;
            try
            {
                fileName = Path.GetFileName(fullPath);
            }
            catch
            {
                fileName = string.Empty;
            }

            return new ResolvedProcessInfo(fullPath, fileName);
        }

        try
        {
            using var proc = Process.GetProcessById((int)pid);
            string name = proc.ProcessName;
            if (!string.IsNullOrWhiteSpace(name))
            {
                string displayName = name.Equals("System", StringComparison.OrdinalIgnoreCase)
                    ? "System"
                    : (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) ? name : $"{name}.exe");
                return new ResolvedProcessInfo(string.Empty, displayName);
            }
        }
        catch
        {
            // Process may have exited or be inaccessible.
        }

        return null;
    }

    private static string TryQueryProcessImagePath(uint pid)
    {
        IntPtr handle = OpenProcess(ProcessQueryLimitedInformation, bInheritHandle: false, pid);
        if (handle == IntPtr.Zero)
        {
            return string.Empty;
        }

        try
        {
            char[] buf = new char[1024];
            uint len = (uint)buf.Length;
            if (QueryFullProcessImageNameW(handle, 0, buf, ref len) && len > 0)
            {
                return new string(buf, 0, (int)len);
            }
        }
        catch
        {
            // Ignore Win32 failures and allow ProcessName fallback.
        }
        finally
        {
            CloseHandle(handle);
        }

        return string.Empty;
    }

    [DllImport("iphlpapi.dll", SetLastError = true)]
    private static extern uint GetExtendedTcpTable(
        IntPtr pTcpTable,
        ref int pdwSize,
        [MarshalAs(UnmanagedType.Bool)] bool bOrder,
        int ulAf,
        int tableClass,
        uint reserved);

    [DllImport("iphlpapi.dll", SetLastError = true)]
    private static extern uint GetExtendedUdpTable(
        IntPtr pUdpTable,
        ref int pdwSize,
        [MarshalAs(UnmanagedType.Bool)] bool bOrder,
        int ulAf,
        int tableClass,
        uint reserved);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(
        uint dwDesiredAccess,
        [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle,
        uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryFullProcessImageNameW(
        IntPtr hProcess,
        uint dwFlags,
        [Out] char[] lpExeName,
        ref uint lpdwSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr hObject);
}
