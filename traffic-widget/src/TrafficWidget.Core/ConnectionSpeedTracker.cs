namespace TrafficWidget.Core;

public sealed class ConnectionSpeedTracker
{
    private sealed record PrevConnState(long DownloadBytes, long UploadBytes);

    private sealed class AppAccumulator
    {
        public required string AppKey { get; init; }
        public required string RawProcessName { get; init; }
        public required string ProcessPath { get; init; }
        public required OutboundKind Outbound { get; init; }
        public double DownBps { get; set; }
        public double UpBps { get; set; }
        public List<ConnectionRateItem> Connections { get; } = [];
    }

    private readonly Dictionary<string, PrevConnState> _prevByConnId = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, ResolvedProcessInfo> _fallbackByConnId = new(StringComparer.OrdinalIgnoreCase);
    private DateTimeOffset? _lastPollTime;
    private bool _needsBaseline = true;
    private readonly TimeSpan _maxContinuityGap;
    private readonly TimeSpan _newConnectionTolerance;
    private readonly ISocketProcessResolver? _socketResolver;

    public ConnectionSpeedTracker(
        TimeSpan? maxContinuityGap = null,
        TimeSpan? newConnectionTolerance = null,
        ISocketProcessResolver? socketResolver = null)
    {
        _maxContinuityGap = maxContinuityGap ?? TimeSpan.FromSeconds(15);
        _newConnectionTolerance = newConnectionTolerance ?? TimeSpan.FromSeconds(1.5);
        _socketResolver = socketResolver;
    }

    public AppTelemetrySnapshot Update(
        IReadOnlyList<RawConnectionRecord> connections,
        DateTimeOffset now)
    {
        bool isBaseline = _needsBaseline || !_lastPollTime.HasValue;
        TimeSpan elapsed = _lastPollTime.HasValue ? now - _lastPollTime.Value : TimeSpan.Zero;

        if (!isBaseline && (elapsed <= TimeSpan.Zero || elapsed > _maxContinuityGap))
        {
            isBaseline = true;
        }

        double dtSeconds = isBaseline ? 0.0 : elapsed.TotalSeconds;
        DateTimeOffset prevPoll = _lastPollTime ?? now;

        var nextByConnId = new Dictionary<string, PrevConnState>(connections.Count, StringComparer.OrdinalIgnoreCase);
        var wifiBuckets = new Dictionary<string, AppAccumulator>(StringComparer.OrdinalIgnoreCase);
        var wiredBuckets = new Dictionary<string, AppAccumulator>(StringComparer.OrdinalIgnoreCase);

        int wifiConnCount = 0;
        int wiredConnCount = 0;
        int otherConnCount = 0;
        double wifiSumDown = 0.0;
        double wifiSumUp = 0.0;
        double wiredSumDown = 0.0;
        double wiredSumUp = 0.0;

        ISocketProcessSnapshot? socketSnapshot = CaptureSocketFallbackSnapshotIfNeeded(connections);

        foreach (var conn in connections)
        {
            if (conn is null || string.IsNullOrWhiteSpace(conn.Id))
            {
                continue;
            }

            long safeDown = Math.Max(0L, conn.DownloadBytes);
            long safeUp = Math.Max(0L, conn.UploadBytes);
            nextByConnId[conn.Id] = new PrevConnState(safeDown, safeUp);

            var outbound = ClassifyOutbound(conn.Chains);
            if (outbound == OutboundKind.Wifi) wifiConnCount++;
            else if (outbound == OutboundKind.Wired) wiredConnCount++;
            else otherConnCount++;

            if (outbound == OutboundKind.Other)
            {
                continue;
            }

            double downBps = 0.0;
            double upBps = 0.0;

            if (!isBaseline && dtSeconds > 0.0)
            {
                if (_prevByConnId.TryGetValue(conn.Id, out var prev))
                {
                    long deltaDown = safeDown >= prev.DownloadBytes ? safeDown - prev.DownloadBytes : 0L;
                    long deltaUp = safeUp >= prev.UploadBytes ? safeUp - prev.UploadBytes : 0L;
                    downBps = deltaDown / dtSeconds;
                    upBps = deltaUp / dtSeconds;
                }
                else if (conn.StartUtc.HasValue && conn.StartUtc.Value >= prevPoll - _newConnectionTolerance)
                {
                    // Truly fresh connection created after the previous poll window.
                    // Attribute its bytes over the current elapsed window instead of dropping it.
                    downBps = safeDown / dtSeconds;
                    upBps = safeUp / dtSeconds;
                }
                // Otherwise: newly observed pre-existing connection (or missing StartUtc) -> seed baseline only (0 delta)
                // so historical bytes never spike the live speed.
            }

            var (effectivePath, effectiveName) = ResolveWithSocketFallback(conn, socketSnapshot);
            var (appKey, rawName, normPath) = ResolveAppIdentity(effectivePath, effectiveName);
            var targetBuckets = outbound == OutboundKind.Wifi ? wifiBuckets : wiredBuckets;

            if (!targetBuckets.TryGetValue(appKey, out var acc))
            {
                acc = new AppAccumulator
                {
                    AppKey = appKey,
                    RawProcessName = rawName,
                    ProcessPath = normPath,
                    Outbound = outbound
                };
                targetBuckets[appKey] = acc;
            }

            acc.DownBps += downBps;
            acc.UpBps += upBps;

            if (outbound == OutboundKind.Wifi)
            {
                wifiSumDown += downBps;
                wifiSumUp += upBps;
            }
            else
            {
                wiredSumDown += downBps;
                wiredSumUp += upBps;
            }

            acc.Connections.Add(new ConnectionRateItem(
                ConnectionId: conn.Id,
                TargetDisplay: FormatTarget(conn.Host, conn.DestinationIp, conn.DestinationPort),
                Network: string.IsNullOrWhiteSpace(conn.Network) ? "tcp" : conn.Network.ToLowerInvariant(),
                Outbound: outbound,
                DownloadBytesPerSec: downBps,
                UploadBytesPerSec: upBps,
                TotalDownloadBytes: safeDown,
                TotalUploadBytes: safeUp));
        }

        _prevByConnId.Clear();
        foreach (var kv in nextByConnId)
        {
            _prevByConnId[kv.Key] = kv.Value;
        }

        if (_fallbackByConnId.Count > 0)
        {
            List<string>? staleFallbackIds = null;
            foreach (var key in _fallbackByConnId.Keys)
            {
                if (!nextByConnId.ContainsKey(key))
                {
                    staleFallbackIds ??= [];
                    staleFallbackIds.Add(key);
                }
            }

            if (staleFallbackIds is not null)
            {
                foreach (var key in staleFallbackIds)
                {
                    _fallbackByConnId.Remove(key);
                }
            }
        }

        _lastPollTime = now;
        _needsBaseline = false;

        var allNamesByPathCount = wifiBuckets.Values
            .Concat(wiredBuckets.Values)
            .GroupBy(a => a.RawProcessName, StringComparer.OrdinalIgnoreCase)
            .ToDictionary(
                g => g.Key,
                g => g.Select(x => x.AppKey).Distinct(StringComparer.OrdinalIgnoreCase).Count(),
                StringComparer.OrdinalIgnoreCase);

        var wifiApps = BuildAppList(wifiBuckets.Values, allNamesByPathCount);
        var wiredApps = BuildAppList(wiredBuckets.Values, allNamesByPathCount);

        return new AppTelemetrySnapshot(
            CapturedAt: now,
            HealthState: isBaseline ? ApiHealthState.Initializing : ApiHealthState.Healthy,
            StatusMessage: isBaseline ? "应用速率基线建立中（首帧不计历史流量）" : "本机分流连接正常",
            IsBaselineFrame: isBaseline,
            WifiApps: wifiApps,
            WiredApps: wiredApps,
            WifiAppSumDownBps: wifiSumDown,
            WifiAppSumUpBps: wifiSumUp,
            WiredAppSumDownBps: wiredSumDown,
            WiredAppSumUpBps: wiredSumUp,
            WifiConnectionCount: wifiConnCount,
            WiredConnectionCount: wiredConnCount,
            OtherConnectionCount: otherConnCount);
    }

    public AppTelemetrySnapshot MarkUnavailable(ApiHealthState state, string statusMessage, DateTimeOffset now)
    {
        // Clear previous state so recovery will cleanly re-seed baseline and never display stale speeds.
        _prevByConnId.Clear();
        _fallbackByConnId.Clear();
        _lastPollTime = null;
        _needsBaseline = true;

        return new AppTelemetrySnapshot(
            CapturedAt: now,
            HealthState: state,
            StatusMessage: statusMessage,
            IsBaselineFrame: false,
            WifiApps: [],
            WiredApps: [],
            WifiAppSumDownBps: 0,
            WifiAppSumUpBps: 0,
            WiredAppSumDownBps: 0,
            WiredAppSumUpBps: 0,
            WifiConnectionCount: 0,
            WiredConnectionCount: 0,
            OtherConnectionCount: 0);
    }

    public static OutboundKind ClassifyOutbound(IReadOnlyList<string>? chains)
    {
        if (chains is null || chains.Count == 0)
        {
            return OutboundKind.Other;
        }

        foreach (var c in chains)
        {
            if (string.Equals(c?.Trim(), "wifi", StringComparison.OrdinalIgnoreCase))
            {
                return OutboundKind.Wifi;
            }
        }

        foreach (var c in chains)
        {
            if (string.Equals(c?.Trim(), "wired", StringComparison.OrdinalIgnoreCase))
            {
                return OutboundKind.Wired;
            }
        }

        return OutboundKind.Other;
    }

    public static (string AppKey, string RawName, string NormalizedPath) ResolveAppIdentity(
        string? processPath,
        string? processName)
    {
        string trimmedPath = (processPath ?? string.Empty).Trim().Replace('/', '\\');
        string trimmedName = (processName ?? string.Empty).Trim();

        if (!string.IsNullOrEmpty(trimmedPath))
        {
            string fileName = trimmedName;
            if (string.IsNullOrEmpty(fileName))
            {
                try
                {
                    fileName = Path.GetFileName(trimmedPath);
                }
                catch
                {
                    fileName = string.Empty;
                }
            }

            if (string.IsNullOrEmpty(fileName))
            {
                fileName = "未知应用";
            }

            return (trimmedPath.ToLowerInvariant(), fileName, trimmedPath);
        }

        if (!string.IsNullOrEmpty(trimmedName))
        {
            return ($"name:{trimmedName.ToLowerInvariant()}", trimmedName, string.Empty);
        }

        return ("unknown", "未知应用", string.Empty);
    }

    private static IReadOnlyList<AppTrafficItem> BuildAppList(
        IEnumerable<AppAccumulator> accumulators,
        Dictionary<string, int> distinctKeysPerName)
    {
        var list = new List<AppTrafficItem>();
        foreach (var acc in accumulators)
        {
            bool needsDisambig =
                distinctKeysPerName.TryGetValue(acc.RawProcessName, out int count) && count > 1;
            string disambig = needsDisambig ? ExtractParentFolderLabel(acc.ProcessPath) : string.Empty;
            string displayName = string.IsNullOrEmpty(disambig)
                ? acc.RawProcessName
                : $"{acc.RawProcessName} ({disambig})";

            var orderedConns = acc.Connections
                .OrderByDescending(c => c.DownloadBytesPerSec + c.UploadBytesPerSec)
                .ThenByDescending(c => c.TotalDownloadBytes + c.TotalUploadBytes)
                .ThenBy(c => c.TargetDisplay, StringComparer.OrdinalIgnoreCase)
                .ToList();

            list.Add(new AppTrafficItem(
                AppKey: acc.AppKey,
                DisplayName: displayName,
                RawProcessName: acc.RawProcessName,
                ProcessPath: acc.ProcessPath,
                Disambiguator: disambig,
                Outbound: acc.Outbound,
                DownloadBytesPerSec: acc.DownBps,
                UploadBytesPerSec: acc.UpBps,
                ActiveConnectionCount: orderedConns.Count,
                Connections: orderedConns));
        }

        return list
            .OrderByDescending(a => a.TotalBytesPerSec)
            .ThenByDescending(a => a.ActiveConnectionCount)
            .ThenBy(a => a.DisplayName, StringComparer.OrdinalIgnoreCase)
            .ToList();
    }

    private static string ExtractParentFolderLabel(string processPath)
    {
        if (string.IsNullOrWhiteSpace(processPath))
        {
            return "无路径";
        }

        try
        {
            string? dir = Path.GetDirectoryName(processPath);
            if (string.IsNullOrEmpty(dir)) return processPath;
            string leaf = Path.GetFileName(dir.TrimEnd('\\', '/'));
            string? grandDir = Path.GetDirectoryName(dir.TrimEnd('\\', '/'));
            string grandLeaf = string.IsNullOrEmpty(grandDir) ? string.Empty : Path.GetFileName(grandDir.TrimEnd('\\', '/'));
            if (string.IsNullOrEmpty(leaf)) return dir;
            if (leaf.Equals("bin", StringComparison.OrdinalIgnoreCase) ||
                leaf.Equals("app", StringComparison.OrdinalIgnoreCase) ||
                leaf.Equals("Application", StringComparison.OrdinalIgnoreCase))
            {
                return string.IsNullOrEmpty(grandLeaf) ? leaf : $"{grandLeaf}\\{leaf}";
            }
            return leaf;
        }
        catch
        {
            return "路径已区分";
        }
    }

    private ISocketProcessSnapshot? CaptureSocketFallbackSnapshotIfNeeded(IReadOnlyList<RawConnectionRecord> connections)
    {
        if (_socketResolver is null)
        {
            return null;
        }

        bool needTcp = false;
        bool needUdp = false;

        foreach (var conn in connections)
        {
            if (conn is null || string.IsNullOrWhiteSpace(conn.Id)) continue;
            if (!string.IsNullOrWhiteSpace(conn.ProcessPath) || !string.IsNullOrWhiteSpace(conn.ProcessName)) continue;
            if (_fallbackByConnId.ContainsKey(conn.Id)) continue;
            if (ClassifyOutbound(conn.Chains) == OutboundKind.Other) continue;
            if (!int.TryParse(conn.SourcePort, out int port) || port <= 0) continue;

            if (string.Equals(conn.Network?.Trim(), "udp", StringComparison.OrdinalIgnoreCase))
            {
                needUdp = true;
            }
            else
            {
                needTcp = true;
            }

            if (needTcp && needUdp)
            {
                break;
            }
        }

        if (!needTcp && !needUdp)
        {
            return null;
        }

        try
        {
            return _socketResolver.CaptureSnapshot(needTcp, needUdp);
        }
        catch
        {
            return null;
        }
    }

    private (string ProcessPath, string ProcessName) ResolveWithSocketFallback(
        RawConnectionRecord conn,
        ISocketProcessSnapshot? socketSnapshot)
    {
        if (!string.IsNullOrWhiteSpace(conn.ProcessPath) || !string.IsNullOrWhiteSpace(conn.ProcessName))
        {
            return (conn.ProcessPath, conn.ProcessName);
        }

        if (_fallbackByConnId.TryGetValue(conn.Id, out var cached))
        {
            return (cached.ProcessPath, cached.ProcessName);
        }

        if (socketSnapshot is not null &&
            int.TryParse(conn.SourcePort, out int srcPort) &&
            srcPort > 0 &&
            socketSnapshot.TryResolve(conn.Network, conn.SourceIp, srcPort, out var resolved))
        {
            _fallbackByConnId[conn.Id] = resolved;
            return (resolved.ProcessPath, resolved.ProcessName);
        }

        return (conn.ProcessPath, conn.ProcessName);
    }

    private static string FormatTarget(string? host, string? destIp, string? destPort)
    {
        string target = !string.IsNullOrWhiteSpace(host)
            ? host.Trim()
            : !string.IsNullOrWhiteSpace(destIp)
                ? destIp.Trim()
                : "unknown";

        if (!string.IsNullOrWhiteSpace(destPort) && !target.Contains(':'))
        {
            return $"{target}:{destPort.Trim()}";
        }

        return target;
    }
}
