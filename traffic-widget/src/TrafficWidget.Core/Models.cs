namespace TrafficWidget.Core;

public enum OutboundKind
{
    Wifi,
    Wired,
    Other
}

public enum NicRole
{
    Wifi,
    Wired
}

public enum NicLinkState
{
    Up,
    Down,
    Missing,
    Initializing
}

public enum ApiHealthState
{
    Healthy,
    Initializing,
    ConfigMissing,
    LoopbackViolation,
    EngineOffline,
    Unauthorized,
    Error
}

public enum GuardHealthState
{
    Running,
    Stale,
    LockOnlyUnverified,
    Stopped,
    Missing
}

public sealed record NicAdapterSample(
    string Id,
    string Name,
    string Description,
    string InterfaceType,
    bool IsUp,
    long BytesReceived,
    long BytesSent,
    long SpeedBitsPerSecond = 0);

public sealed record NicPreferredBinding(
    string? WifiGuid,
    string? WifiAlias,
    string? WiredGuid,
    string? WiredAlias);

public sealed record NicSpeedSnapshot(
    NicRole Role,
    string DisplayLabel,
    string? AdapterName,
    NicLinkState LinkState,
    double? DownloadBytesPerSec,
    double? UploadBytesPerSec,
    long DeltaReceivedBytes,
    long DeltaSentBytes,
    bool IsBaselineSample,
    bool CounterResetDetected,
    bool OfflineGapDetected,
    string StatusNote);

public sealed record DualNicSnapshot(
    DateTimeOffset CapturedAt,
    NicSpeedSnapshot Wifi,
    NicSpeedSnapshot Wired);

public sealed record RawConnectionRecord(
    string Id,
    string ProcessPath,
    string ProcessName,
    string Host,
    string DestinationIp,
    string DestinationPort,
    string Network,
    IReadOnlyList<string> Chains,
    long DownloadBytes,
    long UploadBytes,
    DateTimeOffset? StartUtc,
    string SourceIp = "",
    string SourcePort = "");

public sealed record ConnectionRateItem(
    string ConnectionId,
    string TargetDisplay,
    string Network,
    OutboundKind Outbound,
    double DownloadBytesPerSec,
    double UploadBytesPerSec,
    long TotalDownloadBytes,
    long TotalUploadBytes);

public sealed record AppTrafficItem(
    string AppKey,
    string DisplayName,
    string RawProcessName,
    string ProcessPath,
    string Disambiguator,
    OutboundKind Outbound,
    double DownloadBytesPerSec,
    double UploadBytesPerSec,
    int ActiveConnectionCount,
    IReadOnlyList<ConnectionRateItem> Connections)
{
    public double TotalBytesPerSec => DownloadBytesPerSec + UploadBytesPerSec;
}

public sealed record AppTelemetrySnapshot(
    DateTimeOffset CapturedAt,
    ApiHealthState HealthState,
    string StatusMessage,
    bool IsBaselineFrame,
    IReadOnlyList<AppTrafficItem> WifiApps,
    IReadOnlyList<AppTrafficItem> WiredApps,
    double WifiAppSumDownBps,
    double WifiAppSumUpBps,
    double WiredAppSumDownBps,
    double WiredAppSumUpBps,
    int WifiConnectionCount,
    int WiredConnectionCount,
    int OtherConnectionCount);

public sealed record GuardStatusSnapshot(
    GuardHealthState State,
    string SummaryText,
    int? Pid,
    double ConnectionThresholdMb,
    double ProcessWindowThresholdMb,
    int TotalAlerts,
    int LastWifiConnections,
    DateTimeOffset? LastUpdatedAt,
    bool LockHeld,
    bool PidVerified);

public sealed record DailyTrafficRecord
{
    public string Date { get; set; } = string.Empty;
    public long WifiRxBytes { get; set; }
    public long WifiTxBytes { get; set; }
    public long WiredRxBytes { get; set; }
    public long WiredTxBytes { get; set; }
    public int CounterResetCount { get; set; }
    public int OfflineGapCount { get; set; }
}

public sealed record MonthlyTrafficSummary(
    string Month,
    long WifiRxBytes,
    long WifiTxBytes,
    long WiredRxBytes,
    long WiredTxBytes,
    int ActiveDays);

public sealed record HistorySummarySnapshot(
    DailyTrafficRecord Today,
    MonthlyTrafficSummary CurrentMonth,
    IReadOnlyList<DailyTrafficRecord> RecentDays,
    IReadOnlyList<MonthlyTrafficSummary> RecentMonths,
    DateTimeOffset? FirstRecordedAt);

public enum DockedEdge
{
    None,
    Left,
    Right,
    Top
}

public sealed class WidgetUserSettings
{
    public double? WindowLeft { get; set; }
    public double? WindowTop { get; set; }
    public double Opacity { get; set; } = 0.92;
    public bool Topmost { get; set; } = true;
    public bool HideOnFullscreen { get; set; } = true;
    public bool SnapToEdge { get; set; } = true;
    public bool AutoHideOnEdge { get; set; } = true;
    public bool PinExpanded { get; set; } = false;
    public bool SortByTotalTraffic { get; set; } = true;
}

public sealed record RectD(double Left, double Top, double Width, double Height)
{
    public double Right => Left + Width;
    public double Bottom => Top + Height;
}

public sealed record WidgetTelemetryFrame(
    DateTimeOffset CapturedAt,
    DualNicSnapshot Nic,
    AppTelemetrySnapshot Apps,
    GuardStatusSnapshot Guard,
    HistorySummarySnapshot History,
    bool IsPreviewMode);
