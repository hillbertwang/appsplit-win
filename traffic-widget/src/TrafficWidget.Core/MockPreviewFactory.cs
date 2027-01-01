namespace TrafficWidget.Core;

/// <summary>
/// Produces strictly synthetic, privacy-safe mock telemetry frames for UI preview
/// and visual screenshot verification. Contains zero real user domains, paths, or credentials.
/// </summary>
public static class MockPreviewFactory
{
    public static WidgetTelemetryFrame CreatePreviewFrame(DateTimeOffset now)
    {
        var nic = new DualNicSnapshot(
            CapturedAt: now,
            Wifi: new NicSpeedSnapshot(
                Role: NicRole.Wifi,
                DisplayLabel: "手机热点 WLAN",
                AdapterName: "WLAN",
                LinkState: NicLinkState.Up,
                DownloadBytesPerSec: 1_840_000, // ~1.75 MB/s
                UploadBytesPerSec: 215_000,     // ~210 KB/s
                DeltaReceivedBytes: 1_840_000,
                DeltaSentBytes: 215_000,
                IsBaselineSample: false,
                CounterResetDetected: false,
                OfflineGapDetected: false,
                StatusNote: "在线"),
            Wired: new NicSpeedSnapshot(
                Role: NicRole.Wired,
                DisplayLabel: "有线以太网",
                AdapterName: "以太网",
                LinkState: NicLinkState.Up,
                DownloadBytesPerSec: 12_650_000, // ~12.06 MB/s
                UploadBytesPerSec: 486_000,      // ~474 KB/s
                DeltaReceivedBytes: 12_650_000,
                DeltaSentBytes: 486_000,
                IsBaselineSample: false,
                CounterResetDetected: false,
                OfflineGapDetected: false,
                StatusNote: "在线"));

        var wifiApps = new List<AppTrafficItem>
        {
            new(
                AppKey: @"c:\demo\browser\demo-browser.exe",
                DisplayName: "DemoBrowser.exe",
                RawProcessName: "DemoBrowser.exe",
                ProcessPath: @"C:\Demo\Browser\DemoBrowser.exe",
                Disambiguator: string.Empty,
                Outbound: OutboundKind.Wifi,
                DownloadBytesPerSec: 1_120_000,
                UploadBytesPerSec: 118_000,
                ActiveConnectionCount: 6,
                Connections:
                [
                    new("demo-w1", "api.example-ai.test:443", "tcp", OutboundKind.Wifi, 760_000, 82_000, 18_400_000, 2_100_000),
                    new("demo-w2", "cdn.example-docs.test:443", "tcp", OutboundKind.Wifi, 360_000, 36_000, 6_200_000, 540_000)
                ]),
            new(
                AppKey: @"c:\demo\editor\code-studio.exe",
                DisplayName: "CodeStudio.exe",
                RawProcessName: "CodeStudio.exe",
                ProcessPath: @"C:\Demo\Editor\CodeStudio.exe",
                Disambiguator: string.Empty,
                Outbound: OutboundKind.Wifi,
                DownloadBytesPerSec: 465_000,
                UploadBytesPerSec: 62_000,
                ActiveConnectionCount: 3,
                Connections:
                [
                    new("demo-w3", "models.example-cloud.test:443", "tcp", OutboundKind.Wifi, 465_000, 62_000, 9_500_000, 1_100_000)
                ]),
            new(
                AppKey: @"c:\demo\app-a\sync-client.exe",
                DisplayName: "sync-client.exe (AppA)",
                RawProcessName: "sync-client.exe",
                ProcessPath: @"C:\Demo\AppA\sync-client.exe",
                Disambiguator: "AppA",
                Outbound: OutboundKind.Wifi,
                DownloadBytesPerSec: 125_000,
                UploadBytesPerSec: 18_000,
                ActiveConnectionCount: 2,
                Connections:
                [
                    new("demo-w4", "sync.example.org:443", "tcp", OutboundKind.Wifi, 125_000, 18_000, 2_400_000, 310_000)
                ])
        };

        var wiredApps = new List<AppTrafficItem>
        {
            new(
                AppKey: @"c:\demo\pkg\mirror-downloader.exe",
                DisplayName: "MirrorFetch.exe",
                RawProcessName: "MirrorFetch.exe",
                ProcessPath: @"C:\Demo\Pkg\MirrorFetch.exe",
                Disambiguator: string.Empty,
                Outbound: OutboundKind.Wired,
                DownloadBytesPerSec: 9_820_000,
                UploadBytesPerSec: 210_000,
                ActiveConnectionCount: 4,
                Connections:
                [
                    new("demo-e1", "mirror.wired-demo.example.test:443", "tcp", OutboundKind.Wired, 9_820_000, 210_000, 145_000_000, 2_400_000)
                ]),
            new(
                AppKey: @"c:\demo\browser\demo-browser.exe",
                DisplayName: "DemoBrowser.exe",
                RawProcessName: "DemoBrowser.exe",
                ProcessPath: @"C:\Demo\Browser\DemoBrowser.exe",
                Disambiguator: string.Empty,
                Outbound: OutboundKind.Wired,
                DownloadBytesPerSec: 2_310_000,
                UploadBytesPerSec: 195_000,
                ActiveConnectionCount: 5,
                Connections:
                [
                    new("demo-e2", "portal.wired-demo.example.test:443", "tcp", OutboundKind.Wired, 1_950_000, 150_000, 24_000_000, 1_800_000),
                    new("demo-e3", "static.example-cn.test:443", "tcp", OutboundKind.Wired, 360_000, 45_000, 4_200_000, 390_000)
                ]),
            new(
                AppKey: @"d:\demo\app-b\sync-client.exe",
                DisplayName: "sync-client.exe (AppB)",
                RawProcessName: "sync-client.exe",
                ProcessPath: @"D:\Demo\AppB\sync-client.exe",
                Disambiguator: "AppB",
                Outbound: OutboundKind.Wired,
                DownloadBytesPerSec: 220_000,
                UploadBytesPerSec: 48_000,
                ActiveConnectionCount: 1,
                Connections:
                [
                    new("demo-e4", "intranet.wired-demo.example.test:443", "tcp", OutboundKind.Wired, 220_000, 48_000, 3_600_000, 620_000)
                ])
        };

        var apps = new AppTelemetrySnapshot(
            CapturedAt: now,
            HealthState: ApiHealthState.Healthy,
            StatusMessage: "模拟预览数据（无真实域名与凭据）",
            IsBaselineFrame: false,
            WifiApps: wifiApps,
            WiredApps: wiredApps,
            WifiAppSumDownBps: wifiApps.Sum(a => a.DownloadBytesPerSec),
            WifiAppSumUpBps: wifiApps.Sum(a => a.UploadBytesPerSec),
            WiredAppSumDownBps: wiredApps.Sum(a => a.DownloadBytesPerSec),
            WiredAppSumUpBps: wiredApps.Sum(a => a.UploadBytesPerSec),
            WifiConnectionCount: 11,
            WiredConnectionCount: 10,
            OtherConnectionCount: 0);

        var guard = new GuardStatusSnapshot(
            State: GuardHealthState.Running,
            SummaryText: "100 MB 哨兵：运行中（示例状态 · 阈值 100MB · 告警 0）",
            Pid: 34460,
            ConnectionThresholdMb: 100,
            ProcessWindowThresholdMb: 100,
            TotalAlerts: 0,
            LastWifiConnections: 11,
            LastUpdatedAt: now,
            LockHeld: true,
            PidVerified: true);

        var today = new DailyTrafficRecord
        {
            Date = now.ToLocalTime().ToString("yyyy-MM-dd"),
            WifiRxBytes = 84_500_000,
            WifiTxBytes = 12_400_000,
            WiredRxBytes = 1_420_000_000,
            WiredTxBytes = 96_800_000
        };

        var prevDay = new DailyTrafficRecord
        {
            Date = now.ToLocalTime().AddDays(-1).ToString("yyyy-MM-dd"),
            WifiRxBytes = 62_100_000,
            WifiTxBytes = 9_200_000,
            WiredRxBytes = 2_890_000_000,
            WiredTxBytes = 148_000_000
        };

        var month = new MonthlyTrafficSummary(
            Month: now.ToLocalTime().ToString("yyyy-MM"),
            WifiRxBytes: today.WifiRxBytes + prevDay.WifiRxBytes,
            WifiTxBytes: today.WifiTxBytes + prevDay.WifiTxBytes,
            WiredRxBytes: today.WiredRxBytes + prevDay.WiredRxBytes,
            WiredTxBytes: today.WiredTxBytes + prevDay.WiredTxBytes,
            ActiveDays: 2);

        var history = new HistorySummarySnapshot(
            Today: today,
            CurrentMonth: month,
            RecentDays: [today, prevDay],
            RecentMonths: [month],
            FirstRecordedAt: now.AddDays(-1));

        return new WidgetTelemetryFrame(now, nic, apps, guard, history, IsPreviewMode: true);
    }
}
