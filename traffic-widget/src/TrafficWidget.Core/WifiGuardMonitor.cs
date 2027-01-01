using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace TrafficWidget.Core;

public interface IGuardProcessInspector
{
    bool IsGuardProcessAlive(int pid);
    bool IsLockFileHeld(string lockPath);
}

public sealed class DefaultGuardProcessInspector : IGuardProcessInspector
{
    public bool IsGuardProcessAlive(int pid)
    {
        if (pid <= 0) return false;
        try
        {
            using var proc = Process.GetProcessById(pid);
            if (proc.HasExited) return false;
            string name = proc.ProcessName;
            return name.Equals("pwsh", StringComparison.OrdinalIgnoreCase) ||
                   name.Equals("powershell", StringComparison.OrdinalIgnoreCase);
        }
        catch
        {
            return false;
        }
    }

    public bool IsLockFileHeld(string lockPath)
    {
        if (!File.Exists(lockPath)) return false;
        try
        {
            using var stream = new FileStream(lockPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
            return false;
        }
        catch (IOException)
        {
            return true;
        }
        catch
        {
            return false;
        }
    }
}

public sealed class WifiGuardMonitor
{
    private readonly string _stateDir;
    private readonly IGuardProcessInspector _inspector;
    private readonly TimeSpan _staleThreshold;

    public WifiGuardMonitor(
        string stateDir,
        IGuardProcessInspector? inspector = null,
        TimeSpan? staleThreshold = null)
    {
        _stateDir = stateDir;
        _inspector = inspector ?? new DefaultGuardProcessInspector();
        _staleThreshold = staleThreshold ?? TimeSpan.FromSeconds(30);
    }

    public GuardStatusSnapshot Probe(DateTimeOffset now)
    {
        string statusPath = Path.Combine(_stateDir, "wifi-guard-status.json");
        string lockPath = Path.Combine(_stateDir, "wifi-guard.lock");

        bool lockHeld = _inspector.IsLockFileHeld(lockPath);

        if (!File.Exists(statusPath))
        {
            return lockHeld
                ? new GuardStatusSnapshot(
                    GuardHealthState.LockOnlyUnverified,
                    "100 MB 哨兵：锁被占用但缺少状态文件（未核实）",
                    null, 100, 100, 0, 0, null, true, false)
                : new GuardStatusSnapshot(
                    GuardHealthState.Missing,
                    "100 MB 哨兵：未检测到状态（未运行）",
                    null, 100, 100, 0, 0, null, false, false);
        }

        try
        {
            string raw = File.ReadAllText(statusPath, Encoding.UTF8);
            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;

            string stateStr = GetString(root, "state");
            int? pid = GetInt(root, "pid");
            double connMb = GetDouble(root, "connectionThresholdMB", 100);
            double procMb = GetDouble(root, "processWindowThresholdMB", 100);
            int totalAlerts = GetInt(root, "totalAlerts") ?? 0;
            int lastWifiConns = GetInt(root, "lastWifiConnections") ?? 0;
            DateTimeOffset? at = GetDateTime(root, "at");

            bool pidAlive = pid.HasValue && _inspector.IsGuardProcessAlive(pid.Value);
            bool fresh = at.HasValue && (now - at.Value) <= _staleThreshold && (now - at.Value) >= TimeSpan.FromMinutes(-5);
            bool stateRunning = stateStr.Equals("running", StringComparison.OrdinalIgnoreCase);

            if (stateRunning && pidAlive && lockHeld && fresh)
            {
                return new GuardStatusSnapshot(
                    GuardHealthState.Running,
                    $"100 MB 哨兵：运行中（PID {pid} · 阈值 {connMb:0}MB · 告警 {totalAlerts}）",
                    pid, connMb, procMb, totalAlerts, lastWifiConns, at, lockHeld, pidAlive);
            }

            if (stateStr.Equals("engine-offline", StringComparison.OrdinalIgnoreCase) && pidAlive && lockHeld && fresh)
            {
                return new GuardStatusSnapshot(
                    GuardHealthState.Stale,
                    $"100 MB 哨兵：待命（引擎离线，PID {pid}）",
                    pid, connMb, procMb, totalAlerts, lastWifiConns, at, lockHeld, pidAlive);
            }

            if (lockHeld && (!pidAlive || !fresh))
            {
                return new GuardStatusSnapshot(
                    GuardHealthState.LockOnlyUnverified,
                    $"100 MB 哨兵：状态异常（锁占用但心跳/进程未核实）",
                    pid, connMb, procMb, totalAlerts, lastWifiConns, at, lockHeld, pidAlive);
            }

            if (stateRunning && (!pidAlive || !lockHeld))
            {
                return new GuardStatusSnapshot(
                    GuardHealthState.Stopped,
                    "100 MB 哨兵：已停止（进程未运行，当前无自动拦截保护）",
                    pid, connMb, procMb, totalAlerts, lastWifiConns, at, lockHeld, pidAlive);
            }

            if (stateRunning && !fresh)
            {
                return new GuardStatusSnapshot(
                    GuardHealthState.Stale,
                    $"100 MB 哨兵：心跳超时（上次更新 {at?.ToLocalTime():HH:mm:ss}）",
                    pid, connMb, procMb, totalAlerts, lastWifiConns, at, lockHeld, pidAlive);
            }

            return new GuardStatusSnapshot(
                GuardHealthState.Stopped,
                $"100 MB 哨兵：未运行（状态：{stateStr}）",
                pid, connMb, procMb, totalAlerts, lastWifiConns, at, lockHeld, pidAlive);
        }
        catch
        {
            return new GuardStatusSnapshot(
                GuardHealthState.Stale,
                "100 MB 哨兵：状态文件读取异常（未核实保护）",
                null, 100, 100, 0, 0, null, lockHeld, false);
        }
    }

    private static string GetString(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out var p) && p.ValueKind == JsonValueKind.String ? p.GetString() ?? string.Empty : string.Empty;

    private static int? GetInt(JsonElement obj, string name) =>
        obj.TryGetProperty(name, out var p) && p.ValueKind == JsonValueKind.Number && p.TryGetInt32(out int v) ? v : null;

    private static double GetDouble(JsonElement obj, string name, double fallback) =>
        obj.TryGetProperty(name, out var p) && p.ValueKind == JsonValueKind.Number && p.TryGetDouble(out double v) ? v : fallback;

    private static DateTimeOffset? GetDateTime(JsonElement obj, string name)
    {
        string raw = GetString(obj, name);
        if (string.IsNullOrWhiteSpace(raw)) return null;
        return DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var dto)
            ? dto
            : null;
    }
}
