using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Text;
using TrafficWidget.Core;

namespace TrafficWidget.Tests;

internal static class Program
{
    private static int _passed;
    private static int _failed;

    private static async Task<int> Main()
    {
        Console.OutputEncoding = Encoding.UTF8;
        Console.WriteLine("=== TrafficWidget.Core Unit Tests ===");

        Run("01_NicClassifier_ExcludesVirtualAndSelectsPhysical", TestNicClassifier);
        Run("02_NicTrafficTracker_Baseline_Diff_Reset_Gap_DownRecovery", TestNicTrafficTracker);
        Run("03_TrafficHistoryStore_CrossDayRollover_Monthly_Persistence", TestHistoryCrossDayAndPersistence);
        Run("04_ConnectionSpeedTracker_DualOutboundSameApp_And_FirstFrameBaseline", TestDualOutboundAndFirstFrame);
        Run("05_ConnectionSpeedTracker_SameFilenameDifferentPath_And_Unknown", TestSameFilenameDifferentPathAndUnknown);
        Run("06_ConnectionSpeedTracker_ShortFreshConn_Vs_PreExistingConn", TestShortFreshVsPreExisting);
        Run("07_ConnectionSpeedTracker_ReconnectOutageRecovery_NoStaleNoSpike", TestReconnectRecovery);
        await RunAsync("08_SingBoxConfigAndApiClient_Loopback_NoRedirect_ErrorDegrade", TestApiSecurityAndErrors);
        Run("09_WifiGuardMonitor_RealState_NeverFalseProtected", TestWifiGuardMonitor);
        Run("10_WindowPlacementHelper_MultiMonitorClamp_EdgeSnap_FlyoutFlip", TestWindowPlacement);
        Run("11_ByteRateFormatter_And_SettingsStore_RoundTrip", TestFormatterAndSettings);
        Run("12_MockPreviewFactory_PrivacySafeSyntheticData", TestMockPreviewFactory);
        Run("13_SocketProcessResolver_Fallback_Cache_And_LiveLoopback", TestSocketProcessFallback);
        Run("14_NicClassifier_GenericNamedTunTapCapture_And_NoFalsePositives", TestNicClassifierTunTapAndWordBoundaries);
        Run("15_WindowPlacementHelper_ComputeEdgeHiddenPosition_InvalidAndSmallDims", TestEdgeHiddenGuards);
        Run("16_WindowPlacementHelper_SelectMonitorWorkArea_SecondaryMonitorAndFallbacks", TestSelectMonitorWorkArea);
        await RunAsync("17_SingBoxApiClient_StalledBodyRead_TimesOutCleanly", TestApiStalledBodyTimeout);
        Run("18_SocketProcessResolver_WildcardAddressFamily_And_Ambiguity", TestSocketWildcardAddressFamilyAndAmbiguity);

        Console.WriteLine($"=== Summary: {_passed} passed, {_failed} failed ===");
        return _failed == 0 ? 0 : 1;
    }

    private static void Run(string name, Action test)
    {
        try
        {
            test();
            _passed++;
            Console.WriteLine($"[PASS] {name}");
        }
        catch (Exception ex)
        {
            _failed++;
            Console.WriteLine($"[FAIL] {name}: {ex.Message}");
        }
    }

    private static async Task RunAsync(string name, Func<Task> test)
    {
        try
        {
            await test();
            _passed++;
            Console.WriteLine($"[PASS] {name}");
        }
        catch (Exception ex)
        {
            _failed++;
            Console.WriteLine($"[FAIL] {name}: {ex.Message}");
        }
    }

    private static void Assert(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }

    private static void AssertNear(double actual, double expected, double tol, string message)
    {
        if (Math.Abs(actual - expected) > tol)
            throw new Exception($"{message} (expected {expected}, got {actual})");
    }

    private static void TestNicClassifier()
    {
        var adapters = new List<NicAdapterSample>
        {
            new("{1}", "AppSplit", "sing-tun Tunnel", "Unknown", true, 999999, 999999),
            new("{2}", "VMware Network Adapter VMnet8", "VMware Virtual Ethernet Adapter", "Ethernet", true, 100, 100),
            new("{3}", "vEthernet (WSL (Hyper-V firewall))", "Hyper-V Virtual Ethernet Adapter", "Ethernet", true, 200, 200),
            new("{4}", "cfw-tap", "TAP-Windows Adapter V9", "Ethernet", true, 300, 300),
            new("{5}", "本地连接", "Wintun Userspace Tunnel", "Tunnel", true, 400, 400),
            new("{6}", "蓝牙网络连接", "Bluetooth Device (Personal Area Network)", "Ethernet", true, 500, 500),
            new("{C670E775-315E-4434-9ED0-6F7C9D9ED532}", "WLAN", "MediaTek Wi-Fi 6E MT7922", "Wireless80211", true, 1000, 500),
            new("{BABF0F66-8EF2-4FDA-B210-EDF98B03649E}", "以太网", "Realtek PCIe GbE Family Controller", "Ethernet", true, 2000, 1000)
        };

        foreach (var a in adapters.Take(6))
        {
            Assert(NicClassifier.IsExcludedVirtualOrTunnel(a), $"Expected virtual adapter excluded: {a.Name}");
        }

        var (wifi, wired) = NicClassifier.SelectPhysicalAdapters(adapters, null);
        Assert(wifi?.Name == "WLAN", "Should select physical WLAN");
        Assert(wired?.Name == "以太网", "Should select physical Ethernet");

        // Even if preferred binding points to a TUN adapter by mistake, exclusion still blocks it.
        var badPref = new NicPreferredBinding("{1}", "AppSplit", "{3}", "vEthernet (WSL (Hyper-V firewall))");
        var (wifi2, wired2) = NicClassifier.SelectPhysicalAdapters(adapters, badPref);
        Assert(wifi2?.Name == "WLAN", "Preferred TUN must not bypass virtual exclusion");
        Assert(wired2?.Name == "以太网", "Preferred WSL must not bypass virtual exclusion");
    }

    private static void TestNicTrafficTracker()
    {
        var tracker = new NicTrafficTracker(maxContinuityGap: TimeSpan.FromSeconds(15));
        var t0 = new DateTimeOffset(2026, 12, 26, 11, 0, 0, TimeSpan.FromHours(8));
        var pref = new NicPreferredBinding("{W}", "WLAN", "{E}", "以太网");

        List<NicAdapterSample> Make(bool wifiUp, long wrx, long wtx, bool ethUp, long erx, long etx) =>
        [
            new("{W}", "WLAN", "Wi-Fi", "Wireless80211", wifiUp, wrx, wtx),
            new("{E}", "以太网", "Realtek PCIe GbE", "Ethernet", ethUp, erx, etx)
        ];

        // 1. First sample -> baseline only (no boot-cumulative bytes counted, null speed)
        var s0 = tracker.Update(Make(true, 500_000_000, 100_000_000, true, 900_000_000, 200_000_000), pref, t0);
        Assert(s0.Wifi.IsBaselineSample && s0.Wifi.DownloadBytesPerSec is null && s0.Wifi.DeltaReceivedBytes == 0, "First WLAN sample must be baseline only");
        Assert(s0.Wired.IsBaselineSample && s0.Wired.DownloadBytesPerSec is null && s0.Wired.DeltaReceivedBytes == 0, "First Wired sample must be baseline only");

        // 2. Normal 2-second diff
        var s1 = tracker.Update(Make(true, 500_200_000, 100_040_000, true, 902_000_000, 200_200_000), pref, t0.AddSeconds(2));
        Assert(s1.Wifi.LinkState == NicLinkState.Up, "WLAN should be Up");
        AssertNear(s1.Wifi.DownloadBytesPerSec!.Value, 100_000, 0.1, "WLAN down speed");
        AssertNear(s1.Wifi.UploadBytesPerSec!.Value, 20_000, 0.1, "WLAN up speed");
        Assert(s1.Wired.DeltaReceivedBytes == 2_000_000, "Wired delta rx");
        AssertNear(s1.Wired.DownloadBytesPerSec!.Value, 1_000_000, 0.1, "Wired down speed");

        // 3. Counter reset on WLAN (curr < prev) -> re-baseline, no negative speed
        var s2 = tracker.Update(Make(true, 10_000, 5_000, true, 903_000_000, 200_300_000), pref, t0.AddSeconds(3));
        Assert(s2.Wifi.CounterResetDetected && s2.Wifi.DownloadBytesPerSec is null && s2.Wifi.DeltaReceivedBytes == 0, "Counter reset must re-baseline without negative");
        AssertNear(s2.Wired.DownloadBytesPerSec!.Value, 1_000_000, 0.1, "Wired stays unaffected by WLAN reset");

        // 4. Offline gap (>15s) -> re-baseline both
        var s3 = tracker.Update(Make(true, 50_000, 9_000, true, 910_000_000, 205_000_000), pref, t0.AddSeconds(30));
        Assert(s3.Wifi.OfflineGapDetected && s3.Wifi.DeltaReceivedBytes == 0, "Offline gap must re-baseline WLAN");
        Assert(s3.Wired.OfflineGapDetected && s3.Wired.DeltaReceivedBytes == 0, "Offline gap must re-baseline Wired");

        // 5. Single-NIC disconnect -> Down shows null speed (not fake 0), recovery re-baselines
        var s4 = tracker.Update(Make(false, 0, 0, true, 911_000_000, 205_100_000), pref, t0.AddSeconds(31));
        Assert(s4.Wifi.LinkState == NicLinkState.Down && s4.Wifi.DownloadBytesPerSec is null, "Disconnected WLAN must not report fake 0 B/s");
        Assert(s4.Wired.LinkState == NicLinkState.Up && s4.Wired.DeltaReceivedBytes == 1_000_000, "Wired continues working in single-NIC mode");

        var s5 = tracker.Update(Make(true, 80_000, 12_000, true, 912_000_000, 205_200_000), pref, t0.AddSeconds(32));
        Assert(s5.Wifi.IsBaselineSample && s5.Wifi.DeltaReceivedBytes == 0, "Recovered WLAN must re-baseline cleanly");
    }

    private static void TestHistoryCrossDayAndPersistence()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"tw-test-hist-{Guid.NewGuid():N}");
        string histFile = Path.Combine(tempDir, "history.json");
        try
        {
            var store = new TrafficHistoryStore(histFile);
            // Use the machine's local offset so the day keys match what RecordSnapshot
            // derives via ToLocalTime() regardless of the runner's time zone.
            TimeSpan localOffset = TimeZoneInfo.Local.GetUtcOffset(DateTimeOffset.UtcNow);
            var day1 = new DateTimeOffset(2026, 12, 26, 23, 59, 55, localOffset);
            var day2 = new DateTimeOffset(2026, 12, 27, 0, 0, 5, localOffset);
            var nextMonth = new DateTimeOffset(2027, 1, 1, 0, 1, 0, localOffset);

            store.RecordSnapshot(MakeDualNic(day1, 1000, 200, 5000, 600, reset: true));
            store.RecordSnapshot(MakeDualNic(day2, 3000, 400, 7000, 800, gap: true));
            store.RecordSnapshot(MakeDualNic(nextMonth, 500, 100, 900, 50));

            Assert(store.SaveIfDirty(), "History save must succeed");

            // Reload from disk into a fresh instance
            var reloaded = new TrafficHistoryStore(histFile);
            var sumDay2 = reloaded.GetSummary(day2);
            Assert(sumDay2.Today.Date == "2026-12-27", "Today should be 2026-12-27");
            Assert(sumDay2.Today.WifiRxBytes == 3000 && sumDay2.Today.WiredRxBytes == 7000, "Day 2 bytes mismatch");
            Assert(sumDay2.CurrentMonth.Month == "2026-12", "Month should be 2026-12");
            Assert(sumDay2.CurrentMonth.WifiRxBytes == 4000 && sumDay2.CurrentMonth.WiredRxBytes == 12000 && sumDay2.CurrentMonth.ActiveDays == 2,
                "Monthly aggregation across cross-day rollover failed");

            var sumJan = reloaded.GetSummary(nextMonth);
            Assert(sumJan.CurrentMonth.Month == "2027-01" && sumJan.CurrentMonth.WifiRxBytes == 500, "Cross-month rollover failed");
            Assert(sumJan.RecentMonths.Count == 2, "Should list both 2027-01 and 2026-12 months");
        }
        finally
        {
            if (Directory.Exists(tempDir)) Directory.Delete(tempDir, true);
        }
    }

    private static DualNicSnapshot MakeDualNic(DateTimeOffset at, long wrx, long wtx, long erx, long etx, bool reset = false, bool gap = false) =>
        new(
            at,
            new NicSpeedSnapshot(NicRole.Wifi, "WLAN", "WLAN", NicLinkState.Up, wrx, wtx, wrx, wtx, false, reset, gap, "在线"),
            new NicSpeedSnapshot(NicRole.Wired, "以太网", "以太网", NicLinkState.Up, erx, etx, erx, etx, false, false, false, "在线"));

    private static void TestDualOutboundAndFirstFrame()
    {
        var tracker = new ConnectionSpeedTracker();
        var t0 = new DateTimeOffset(2026, 12, 26, 11, 0, 0, TimeSpan.FromHours(8));

        // Same Chrome process simultaneously has wifi and wired connections with pre-existing bytes
        var frame0 = new List<RawConnectionRecord>
        {
            new("c-wifi-1", @"C:\Program Files\Google\Chrome\Application\chrome.exe", "", "gemini.google.com", "", "443", "tcp", ["wifi"], 50_000_000, 5_000_000, t0.AddMinutes(-10)),
            new("c-wired-1", @"C:\Program Files\Google\Chrome\Application\chrome.exe", "", "mirror.example.org", "", "443", "tcp", ["wired"], 120_000_000, 8_000_000, t0.AddMinutes(-5))
        };

        var snap0 = tracker.Update(frame0, t0);
        Assert(snap0.IsBaselineFrame && snap0.HealthState == ApiHealthState.Initializing, "First frame must be baseline");
        Assert(snap0.WifiAppSumDownBps == 0 && snap0.WiredAppSumDownBps == 0, "First frame must NOT count historical bytes");
        Assert(snap0.WifiApps.Count == 1 && snap0.WiredApps.Count == 1, "Chrome must appear on BOTH outbounds simultaneously");

        // Second frame 2 seconds later
        var frame1 = new List<RawConnectionRecord>
        {
            new("c-wifi-1", @"C:\Program Files\Google\Chrome\Application\chrome.exe", "", "gemini.google.com", "", "443", "tcp", ["wifi"], 50_400_000, 5_060_000, t0.AddMinutes(-10)),
            new("c-wired-1", @"C:\Program Files\Google\Chrome\Application\chrome.exe", "", "mirror.example.org", "", "443", "tcp", ["wired"], 122_000_000, 8_100_000, t0.AddMinutes(-5))
        };

        var snap1 = tracker.Update(frame1, t0.AddSeconds(2));
        Assert(!snap1.IsBaselineFrame && snap1.HealthState == ApiHealthState.Healthy, "Second frame should be healthy");
        AssertNear(snap1.WifiApps[0].DownloadBytesPerSec, 200_000, 0.1, "Chrome wifi down");
        AssertNear(snap1.WifiApps[0].UploadBytesPerSec, 30_000, 0.1, "Chrome wifi up");
        AssertNear(snap1.WiredApps[0].DownloadBytesPerSec, 1_000_000, 0.1, "Chrome wired down");
        AssertNear(snap1.WiredApps[0].UploadBytesPerSec, 50_000, 0.1, "Chrome wired up");
        Assert(snap1.WifiApps[0].Connections[0].TargetDisplay == "gemini.google.com:443", "Wifi connection domain mismatch");
        Assert(snap1.WiredApps[0].Connections[0].TargetDisplay == "mirror.example.org:443", "Wired connection domain mismatch");
    }

    private static void TestSameFilenameDifferentPathAndUnknown()
    {
        var tracker = new ConnectionSpeedTracker();
        var t0 = new DateTimeOffset(2026, 12, 26, 11, 0, 0, TimeSpan.FromHours(8));

        var f0 = new List<RawConnectionRecord>
        {
            new("1", @"C:\App1\client.exe", "client.exe", "a.test", "", "443", "tcp", ["wifi"], 1000, 100, t0.AddSeconds(-30)),
            new("2", @"D:\App2\client.exe", "client.exe", "b.test", "", "443", "tcp", ["wifi"], 2000, 200, t0.AddSeconds(-30)),
            new("3", "", "", "c.test", "1.2.3.4", "443", "udp", ["wifi"], 3000, 300, t0.AddSeconds(-30))
        };
        tracker.Update(f0, t0);

        var f1 = new List<RawConnectionRecord>
        {
            new("1", @"C:\App1\client.exe", "client.exe", "a.test", "", "443", "tcp", ["wifi"], 2000, 100, t0.AddSeconds(-30)),
            new("2", @"D:\App2\client.exe", "client.exe", "b.test", "", "443", "tcp", ["wifi"], 7000, 200, t0.AddSeconds(-30)),
            new("3", "", "", "c.test", "1.2.3.4", "443", "udp", ["wifi"], 3500, 300, t0.AddSeconds(-30))
        };
        var s1 = tracker.Update(f1, t0.AddSeconds(1));

        Assert(s1.WifiApps.Count == 3, $"Expected 3 distinct entries (App1, App2, Unknown), got {s1.WifiApps.Count}");
        var app2 = s1.WifiApps.First(a => a.AppKey == @"d:\app2\client.exe");
        var app1 = s1.WifiApps.First(a => a.AppKey == @"c:\app1\client.exe");
        var unknown = s1.WifiApps.First(a => a.AppKey == "unknown");

        Assert(app1.DisplayName != app2.DisplayName && app1.DisplayName.Contains("App1") && app2.DisplayName.Contains("App2"),
            $"Same filename different path must be disambiguated: {app1.DisplayName} vs {app2.DisplayName}");
        AssertNear(app2.DownloadBytesPerSec, 5000, 0.1, "App2 speed");
        AssertNear(app1.DownloadBytesPerSec, 1000, 0.1, "App1 speed");
        Assert(unknown.DisplayName == "未知应用" && Math.Abs(unknown.DownloadBytesPerSec - 500) < 0.1, "Unknown grouping failed");
    }

    private static void TestShortFreshVsPreExisting()
    {
        var tracker = new ConnectionSpeedTracker();
        var t0 = new DateTimeOffset(2026, 12, 26, 11, 0, 0, TimeSpan.FromHours(8));
        tracker.Update([], t0);

        // At t0 + 1s: one truly fresh short connection (started 0.3s ago) + one pre-existing connection (started 10m ago)
        var t1 = t0.AddSeconds(1);
        var f1 = new List<RawConnectionRecord>
        {
            new("fresh-1", @"C:\Tools\fetch.exe", "", "short.test", "", "443", "tcp", ["wifi"], 40_000, 2_000, t1.AddMilliseconds(-300)),
            new("old-1", @"C:\Tools\legacy.exe", "", "old.test", "", "443", "tcp", ["wifi"], 90_000_000, 5_000_000, t1.AddMinutes(-10))
        };

        var s1 = tracker.Update(f1, t1);
        var fresh = s1.WifiApps.First(a => a.RawProcessName == "fetch.exe");
        var old = s1.WifiApps.First(a => a.RawProcessName == "legacy.exe");

        AssertNear(fresh.DownloadBytesPerSec, 40_000, 0.1, "Fresh short connection within poll window should be counted");
        AssertNear(old.DownloadBytesPerSec, 0, 0.1, "Pre-existing newly seen connection must NOT spike with historical bytes");
    }

    private static void TestReconnectRecovery()
    {
        var tracker = new ConnectionSpeedTracker();
        var t0 = new DateTimeOffset(2026, 12, 26, 11, 0, 0, TimeSpan.FromHours(8));
        var c0 = new List<RawConnectionRecord>
        {
            new("id1", @"C:\App\a.exe", "", "h.test", "", "443", "tcp", ["wifi"], 1000, 0, t0.AddSeconds(-10))
        };
        tracker.Update(c0, t0);

        var c1 = new List<RawConnectionRecord>
        {
            new("id1", @"C:\App\a.exe", "", "h.test", "", "443", "tcp", ["wifi"], 6000, 0, t0.AddSeconds(-10))
        };
        var s1 = tracker.Update(c1, t0.AddSeconds(1));
        AssertNear(s1.WifiApps[0].DownloadBytesPerSec, 5000, 0.1, "Before outage speed");

        // Engine goes offline -> must clear stale app list immediately
        var offline = tracker.MarkUnavailable(ApiHealthState.EngineOffline, "分流引擎已停止", t0.AddSeconds(2));
        Assert(offline.HealthState == ApiHealthState.EngineOffline && offline.WifiApps.Count == 0, "Outage must clear stale apps");

        // Engine restarts/reconnects with a brand new connection carrying large cumulative bytes -> must re-seed baseline
        var c2 = new List<RawConnectionRecord>
        {
            new("id2", @"C:\App\a.exe", "", "h.test", "", "443", "tcp", ["wifi"], 80_000_000, 0, t0.AddSeconds(3))
        };
        var s2 = tracker.Update(c2, t0.AddSeconds(4));
        Assert(s2.IsBaselineFrame && s2.WifiAppSumDownBps == 0, "Reconnect first frame must re-seed baseline with 0 speed");

        var c3 = new List<RawConnectionRecord>
        {
            new("id2", @"C:\App\a.exe", "", "h.test", "", "443", "tcp", ["wifi"], 80_010_000, 0, t0.AddSeconds(3))
        };
        var s3 = tracker.Update(c3, t0.AddSeconds(5));
        Assert(s3.HealthState == ApiHealthState.Healthy, "Second frame after reconnect should be healthy");
        AssertNear(s3.WifiApps[0].DownloadBytesPerSec, 10_000, 0.1, "Recovered speed should be accurate");
    }

    private sealed class StubHttpHandler(Func<HttpRequestMessage, HttpResponseMessage> responder) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
            => Task.FromResult(responder(request));
    }

    private static async Task TestApiSecurityAndErrors()
    {
        // 1. Reject non-loopback hosts
        Assert(!SingBoxConfigReader.TryBuildLoopbackConnectionsUri("192.168.1.5:37191", out _, out _), "LAN IP must be rejected");
        Assert(!SingBoxConfigReader.TryBuildLoopbackConnectionsUri("example.com:37191", out _, out _), "External domain must be rejected");
        Assert(SingBoxConfigReader.TryBuildLoopbackConnectionsUri("127.0.0.1:37191", out var okUri, out _) && okUri!.AbsoluteUri == "http://127.0.0.1:37191/connections",
            "Loopback 127.0.0.1 should be accepted");

        var dummyCfg = new SingBoxApiConfig(okUri!, "test-secret-only-in-memory", DateTime.UtcNow);

        // 2. Reject HTTP 302 redirect (never follow!)
        using (var client = new SingBoxApiClient(new StubHttpHandler(_ =>
        {
            var resp = new HttpResponseMessage(HttpStatusCode.Redirect);
            resp.Headers.Location = new Uri("https://attacker.example/steal");
            return resp;
        })))
        {
            var r = await client.FetchConnectionsAsync(dummyCfg);
            Assert(!r.Success && r.HealthState == ApiHealthState.LoopbackViolation, "HTTP redirect must be rejected");
        }

        // 3. Handle HTTP 401 cleanly
        using (var client = new SingBoxApiClient(new StubHttpHandler(_ => new HttpResponseMessage(HttpStatusCode.Unauthorized))))
        {
            var r = await client.FetchConnectionsAsync(dummyCfg);
            Assert(!r.Success && r.HealthState == ApiHealthState.Unauthorized, "401 must map to Unauthorized");
        }

        // 4. Handle malformed JSON cleanly
        using (var client = new SingBoxApiClient(new StubHttpHandler(_ =>
            new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("{bad json") })))
        {
            var r = await client.FetchConnectionsAsync(dummyCfg);
            Assert(!r.Success && r.HealthState == ApiHealthState.Error, "Malformed JSON must degrade cleanly");
        }

        // 5. Handle valid JSON cleanly
        string sampleJson = """
        {
          "connections": [
            {
              "id": "abc-1",
              "download": 1234,
              "upload": 567,
              "chains": ["wifi"],
              "start": "2026-12-26T03:00:00Z",
              "metadata": {
                "host": "api.test",
                "destinationPort": "443",
                "network": "tcp",
                "processPath": "C:\\Demo\\app.exe"
              }
            }
          ]
        }
        """;
        using (var client = new SingBoxApiClient(new StubHttpHandler(req =>
        {
            Assert(req.Headers.Authorization?.Parameter == "test-secret-only-in-memory", "Bearer header should be passed to loopback");
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(sampleJson, Encoding.UTF8, "application/json") };
        })))
        {
            var r = await client.FetchConnectionsAsync(dummyCfg);
            Assert(r.Success && r.Connections.Count == 1 && r.Connections[0].Host == "api.test", "Valid JSON parsing failed");
        }
    }

    private sealed class FakeGuardInspector(bool pidAlive, bool lockHeld) : IGuardProcessInspector
    {
        public bool IsGuardProcessAlive(int pid) => pidAlive;
        public bool IsLockFileHeld(string lockPath) => lockHeld;
    }

    private static void TestWifiGuardMonitor()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"tw-test-guard-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        try
        {
            var now = new DateTimeOffset(2026, 12, 26, 11, 10, 0, TimeSpan.FromHours(8));

            // Missing status & no lock -> Missing
            var mMissing = new WifiGuardMonitor(tempDir, new FakeGuardInspector(false, false));
            Assert(mMissing.Probe(now).State == GuardHealthState.Missing, "Missing files should report Missing");

            // Write fresh running status
            string statusPath = Path.Combine(tempDir, "wifi-guard-status.json");
            File.WriteAllText(statusPath, $$"""
            {
              "state": "running",
              "pid": 34460,
              "at": "{{now.AddSeconds(-4):O}}",
              "connectionThresholdMB": 100,
              "processWindowThresholdMB": 100,
              "lastWifiConnections": 42,
              "totalAlerts": 0
            }
            """);

            // Fresh + alive + lock held -> Running
            var mOk = new WifiGuardMonitor(tempDir, new FakeGuardInspector(true, true));
            var rOk = mOk.Probe(now);
            Assert(rOk.State == GuardHealthState.Running && rOk.PidVerified && rOk.LockHeld, "Healthy guard should report Running");

            // Status says running, but PID dead & lock NOT held -> MUST report Stopped (never false protected!)
            var mDead = new WifiGuardMonitor(tempDir, new FakeGuardInspector(false, false));
            Assert(mDead.Probe(now).State == GuardHealthState.Stopped, "Dead guard must NOT falsely report Running");

            // Status stale (2 min old) + lock held -> LockOnlyUnverified
            var mStale = new WifiGuardMonitor(tempDir, new FakeGuardInspector(true, true));
            Assert(mStale.Probe(now.AddMinutes(2)).State == GuardHealthState.LockOnlyUnverified, "Stale heartbeat must NOT report Running");
        }
        finally
        {
            if (Directory.Exists(tempDir)) Directory.Delete(tempDir, true);
        }
    }

    private static void TestWindowPlacement()
    {
        var mon1 = new RectD(0, 0, 1920, 1040);
        var mon2 = new RectD(1920, 0, 1440, 860);
        IReadOnlyList<RectD> mons = [mon1, mon2];

        // Off-screen coordinates rescued cleanly inside valid monitor
        var (cl, ct) = WindowPlacementHelper.ClampToWorkAreas(-5000, -3000, 248, 60, mons, mon1);
        Assert(cl >= mon1.Left && ct >= mon1.Top && cl + 248 <= mon1.Right && ct + 60 <= mon1.Bottom, "Off-screen negative coords must clamp into screen");

        var (cl2, ct2) = WindowPlacementHelper.ClampToWorkAreas(9999, 9999, 248, 60, mons, mon1);
        Assert(cl2 >= mon2.Left && cl2 + 248 <= mon2.Right && ct2 + 60 <= mon2.Bottom, "Off-screen far-right coords must clamp into nearest monitor");

        // Edge snap near right/bottom edge
        var (sl, st) = WindowPlacementHelper.SnapToEdges(1920 - 248 - 10, 1040 - 60 - 8, 248, 60, mon1, snapDistance: 16, edgeMargin: 6);
        AssertNear(sl, 1920 - 248 - 6, 0.01, "Right edge snap");
        AssertNear(st, 1040 - 60 - 6, 0.01, "Bottom edge snap");

        // Flyout flips above anchor when anchor is near bottom edge
        var anchorBottom = new RectD(1650, 960, 216, 70);
        var (fl, ft) = WindowPlacementHelper.ComputeFlyoutPosition(anchorBottom, 664, 516, mon1);
        Assert(ft + 516 <= anchorBottom.Top, "Flyout should open above anchor when near bottom");
        Assert(fl >= mon1.Left && fl + 664 <= mon1.Right, "Flyout should stay horizontally inside monitor");

        // Huorong-style edge docking & auto-hide peek geometry (respecting shared multi-monitor boundary)
        Assert(WindowPlacementHelper.DetectDockedEdge(0, 300, 216, 70, mon1, mons) == DockedEdge.Left, "Outer left edge of mon1 should dock Left");
        Assert(WindowPlacementHelper.DetectDockedEdge(1920 - 216, 300, 216, 70, mon1, mons) == DockedEdge.None, "Interior edge shared with mon2 must NOT auto-hide");
        Assert(WindowPlacementHelper.DetectDockedEdge(1920 + 1440 - 216, 300, 216, 70, mon2, mons) == DockedEdge.Right, "Outer right edge of mon2 should dock Right");
        Assert(WindowPlacementHelper.DetectDockedEdge(500, 0, 216, 70, mon1, mons) == DockedEdge.Top, "Outer top edge of mon1 should dock Top");

        var (hl, ht) = WindowPlacementHelper.ComputeEdgeHiddenPosition(1920 + 1440 - 216, 300, 216, 70, mon2, DockedEdge.Right, peekDip: 6.0);
        AssertNear(hl, 1920 + 1440 - 6.0, 0.01, "Right-docked hidden X should leave 6 DIP peek");
        AssertNear(ht, 300, 0.01, "Right-docked hidden Y unchanged");

        var (rl, rt) = WindowPlacementHelper.ComputeEdgeRevealedPosition(hl, ht, 216, 70, mon2, DockedEdge.Right);
        AssertNear(rl, 1920 + 1440 - 216, 0.01, "Right-docked revealed X");
        AssertNear(rt, 300, 0.01, "Right-docked revealed Y");
    }

    private static void TestFormatterAndSettings()
    {
        Assert(ByteRateFormatter.FormatSpeed(null) == "--", "Null speed must format as --");
        Assert(ByteRateFormatter.FormatSpeed(512) == "512 B/s", "B/s format");
        Assert(ByteRateFormatter.FormatSpeed(1536) == "1.50 KB/s", "KB/s format");
        Assert(ByteRateFormatter.FormatSpeed(2.5 * 1024 * 1024) == "2.50 MB/s", "MB/s format");
        Assert(ByteRateFormatter.FormatBytes(1024L * 1024 * 1024) == "1.00 GB", "GB bytes format");

        string tempDir = Path.Combine(Path.GetTempPath(), $"tw-test-set-{Guid.NewGuid():N}");
        try
        {
            var store = new WidgetSettingsStore(Path.Combine(tempDir, "settings.json"));
            var s = new WidgetUserSettings { WindowLeft = 100, WindowTop = 200, Opacity = 0.75, Topmost = false, HideOnFullscreen = false, SnapToEdge = true, PinExpanded = true };
            Assert(store.Save(s), "Settings save failed");
            var loaded = store.Load();
            Assert(loaded.WindowLeft == 100 && loaded.WindowTop == 200 && Math.Abs(loaded.Opacity - 0.75) < 0.001 && !loaded.Topmost && loaded.PinExpanded,
                "Settings round-trip mismatch");
        }
        finally
        {
            if (Directory.Exists(tempDir)) Directory.Delete(tempDir, true);
        }
    }

    private static void TestMockPreviewFactory()
    {
        var frame = MockPreviewFactory.CreatePreviewFrame(DateTimeOffset.Now);
        Assert(frame.IsPreviewMode, "Must mark IsPreviewMode");
        Assert(frame.Apps.WifiApps.Any(a => a.RawProcessName == "DemoBrowser.exe") &&
               frame.Apps.WiredApps.Any(a => a.RawProcessName == "DemoBrowser.exe"),
            "Preview should demonstrate same app simultaneously on both outbounds");
        Assert(frame.Apps.WifiApps.Any(a => a.Disambiguator == "AppA") &&
               frame.Apps.WiredApps.Any(a => a.Disambiguator == "AppB"),
            "Preview should demonstrate same-name different-path disambiguation");
    }

    private sealed class CountingStubSocketResolver(
        IReadOnlyList<SocketTableEntry> entries,
        Func<uint, ResolvedProcessInfo?> pidLookup) : ISocketProcessResolver
    {
        public int CaptureCallCount { get; private set; }
        public bool LastNeedTcp { get; private set; }
        public bool LastNeedUdp { get; private set; }

        public ISocketProcessSnapshot CaptureSnapshot(bool needTcp, bool needUdp)
        {
            CaptureCallCount++;
            LastNeedTcp = needTcp;
            LastNeedUdp = needUdp;
            return new SocketProcessSnapshot(entries, pidLookup);
        }
    }

    private static void TestSocketProcessFallback()
    {
        // 1. Network byte-order port & IPv4 decoding (including high ports >= 32768)
        uint EncodeNetPort(int port) => (uint)(((port & 0xFF) << 8) | ((port >> 8) & 0xFF));
        Assert(WindowsSocketProcessResolver.DecodeNetworkPort(EncodeNetPort(443)) == 443, "Port 443 decode failed");
        Assert(WindowsSocketProcessResolver.DecodeNetworkPort(EncodeNetPort(3577)) == 3577, "Port 3577 decode failed");
        Assert(WindowsSocketProcessResolver.DecodeNetworkPort(EncodeNetPort(58745)) == 58745, "High port 58745 decode failed");

        uint ipRaw = BitConverter.ToUInt32([172, 30, 250, 1], 0);
        Assert(WindowsSocketProcessResolver.DecodeIpv4(ipRaw).ToString() == "172.30.250.1", "IPv4 decode failed");

        // 2. SingBoxApiClient parses sourceIP & sourcePort from metadata
        string rawJson = """
        {
          "connections": [
            {
              "id": "gd-1",
              "download": 8308,
              "upload": 1773,
              "chains": ["wifi"],
              "start": "2026-12-26T04:08:05Z",
              "metadata": {
                "host": "signaler-pa.googleapis.com",
                "destinationPort": "443",
                "sourceIP": "172.30.250.1",
                "sourcePort": "3577",
                "network": "tcp",
                "processPath": "",
                "process": ""
              }
            }
          ]
        }
        """;
        var parsed = SingBoxApiClient.ParseConnectionsJson(rawJson);
        Assert(parsed.Count == 1 && parsed[0].SourceIp == "172.30.250.1" && parsed[0].SourcePort == "3577",
            "SingBoxApiClient must parse sourceIP and sourcePort");

        // 3. SocketProcessSnapshot matching rules: exact > wildcard > unambiguous port-only; ambiguous rejected
        var entries = new List<SocketTableEntry>
        {
            new("tcp", IPAddress.Any, 3577, 49480, TcpState: 1),
            new("tcp", IPAddress.Parse("172.30.250.1"), 3577, 49480, TcpState: 5),
            new("udp", IPAddress.Any, 55889, 44728, TcpState: 0),
            new("tcp", IPAddress.Parse("10.0.0.1"), 9000, 1111, TcpState: 5),
            new("tcp", IPAddress.Parse("10.0.0.2"), 9000, 2222, TcpState: 5),
            new("tcp", IPAddress.Parse("172.30.250.1"), 9001, 0, TcpState: 5) // PID 0 ignored
        };
        var pidMap = new Dictionary<uint, ResolvedProcessInfo>
        {
            [49480] = new(@"C:\Program Files\Google\Drive File Stream\135.0.1.0\GoogleDriveFS.exe", "GoogleDriveFS.exe"),
            [44728] = new(@"C:\Program Files\Google\Chrome\Application\chrome.exe", "chrome.exe"),
            [1111] = new(@"C:\A\a.exe", "a.exe"),
            [2222] = new(@"C:\B\b.exe", "b.exe")
        };

        var snap = new SocketProcessSnapshot(entries, pid => pidMap.TryGetValue(pid, out var p) ? p : null);
        Assert(snap.TryResolve("tcp", "172.30.250.1", 3577, out var r1) && r1.ProcessName == "GoogleDriveFS.exe",
            "Exact TCP socket match failed");
        Assert(snap.TryResolve("udp", "172.30.250.1", 55889, out var r2) && r2.ProcessName == "chrome.exe",
            "Wildcard UDP socket match failed");
        Assert(!snap.TryResolve("tcp", "172.30.250.1", 9000, out _),
            "Ambiguous multi-PID port must not misattribute");
        Assert(!snap.TryResolve("tcp", "172.30.250.1", 9001, out _),
            "PID 0 must be ignored");

        // 4. ConnectionSpeedTracker integration: merges fallback connection into existing app & caches per ConnectionId
        var stubResolver = new CountingStubSocketResolver(entries, pid => pidMap.TryGetValue(pid, out var p) ? p : null);
        var tracker = new ConnectionSpeedTracker(socketResolver: stubResolver);
        var t0 = new DateTimeOffset(2026, 12, 26, 12, 10, 0, TimeSpan.FromHours(8));

        // Known connections only -> 0 resolver calls
        var knownOnly = new List<RawConnectionRecord>
        {
            new("gd-known", @"C:\Program Files\Google\Drive File Stream\135.0.1.0\GoogleDriveFS.exe", "", "drive.googleapis.com", "", "443", "tcp", ["wifi"], 1000, 500, t0.AddMinutes(-1), "172.30.250.1", "4000")
        };
        tracker.Update(knownOnly, t0);
        Assert(stubResolver.CaptureCallCount == 0, "Should not query socket table when all connections have processPath");

        // Add missing-processPath connection belonging to GoogleDriveFS.exe -> resolves & merges into single app!
        var withMissing = new List<RawConnectionRecord>
        {
            new("gd-known", @"C:\Program Files\Google\Drive File Stream\135.0.1.0\GoogleDriveFS.exe", "", "drive.googleapis.com", "", "443", "tcp", ["wifi"], 1500, 600, t0.AddMinutes(-1), "172.30.250.1", "4000"),
            new("gd-missing", "", "", "signaler-pa.googleapis.com", "", "443", "tcp", ["wifi"], 2000, 300, t0.AddSeconds(-1), "172.30.250.1", "3577")
        };
        var s1 = tracker.Update(withMissing, t0.AddSeconds(1));
        Assert(stubResolver.CaptureCallCount == 1 && stubResolver.LastNeedTcp && !stubResolver.LastNeedUdp,
            "Should capture TCP-only snapshot once for missing TCP connection");
        Assert(s1.WifiApps.Count == 1 && s1.WifiApps[0].RawProcessName == "GoogleDriveFS.exe" && s1.WifiApps[0].ActiveConnectionCount == 2,
            $"Fallback connection must merge into GoogleDriveFS.exe (got {s1.WifiApps.Count} apps)");

        // Next tick with same connection ID -> served from ConnectionId cache, 0 extra OS queries
        var withMissing2 = new List<RawConnectionRecord>
        {
            new("gd-known", @"C:\Program Files\Google\Drive File Stream\135.0.1.0\GoogleDriveFS.exe", "", "drive.googleapis.com", "", "443", "tcp", ["wifi"], 2500, 600, t0.AddMinutes(-1), "172.30.250.1", "4000"),
            new("gd-missing", "", "", "signaler-pa.googleapis.com", "", "443", "tcp", ["wifi"], 2500, 300, t0.AddSeconds(-1), "172.30.250.1", "3577")
        };
        var s2 = tracker.Update(withMissing2, t0.AddSeconds(2));
        Assert(stubResolver.CaptureCallCount == 1, "Cached ConnectionId should not trigger another socket table capture");
        Assert(s2.WifiApps.Count == 1 && s2.WifiApps[0].ActiveConnectionCount == 2, "Cached fallback app should remain merged");
        AssertNear(s2.WifiApps[0].DownloadBytesPerSec, 1500, 0.1, "Merged app speed should sum both connections");

        // 5. Real Windows P/Invoke smoke test against a live ephemeral loopback TCP socket owned by this process
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        int boundPort = ((IPEndPoint)listener.LocalEndpoint).Port;
        var realResolver = new WindowsSocketProcessResolver();
        var realSnap = realResolver.CaptureSnapshot(needTcp: true, needUdp: false);
        Assert(realSnap.TryResolve("tcp", "127.0.0.1", boundPort, out var selfInfo),
            $"Live WindowsSocketProcessResolver failed to resolve own TCP socket on port {boundPort}");
        string? selfPath = Environment.ProcessPath;
        Assert(!string.IsNullOrWhiteSpace(selfInfo.ProcessPath) &&
               (string.IsNullOrWhiteSpace(selfPath) || string.Equals(selfInfo.ProcessPath, selfPath, StringComparison.OrdinalIgnoreCase)),
            $"Expected self process path '{selfPath}', got '{selfInfo.ProcessPath}'");
    }

    private static void TestNicClassifierTunTapAndWordBoundaries()
    {
        var excludedAdapters = new List<NicAdapterSample>
        {
            new("{e1}", "Ethernet 3", "TAP-Win32 Adapter V9", "Ethernet", true, 100, 100),
            new("{e2}", "Ethernet 3", "Generic TAP Adapter", "Ethernet", true, 100, 100),
            new("{e3}", "Ethernet 3", "Custom TUN Driver", "Ethernet", true, 100, 100),
            new("{e4}", "Ethernet TUN", "Generic Ethernet Controller", "Ethernet", true, 100, 100),
            new("{e5}", "Ethernet 3", "Npcap Packet Driver (NPCAP)", "Ethernet", true, 100, 100),
            new("{e6}", "Ethernet 3", "OpenVPN Data Channel Offload", "Ethernet", true, 100, 100),
            new("{e7}", "Ethernet 3", "SoftEther Virtual Network Adapter", "Ethernet", true, 100, 100),
            new("{e8}", "Ethernet 3", "Mihomo Meta Adapter", "Ethernet", true, 100, 100),
            new("{e9}", "Ethernet 3", "Clash Meta Adapter", "Ethernet", true, 100, 100),
            new("{e10}", "utun0", "Generic Interface", "Ethernet", true, 100, 100),
            new("{e11}", "Ethernet 3", "Parallels vNIC Adapter", "Ethernet", true, 100, 100),
            new("{e12}", "Ethernet 3", "TUN/TAP Device", "Ethernet", true, 100, 100),
            new("{e13}", "TAP", "Generic Network Interface", "Ethernet", true, 100, 100)
        };

        foreach (var a in excludedAdapters)
        {
            Assert(NicClassifier.IsExcludedVirtualOrTunnel(a), $"Expected TUN/TAP/capture adapter excluded: {a.Name} / {a.Description}");
            Assert(!NicClassifier.IsLikelyWiredEthernet(a), $"Excluded adapter must not match IsLikelyWiredEthernet: {a.Name} / {a.Description}");
        }

        // Physical NICs (including names/descriptions with substrings like Neptune, Saturn, NetApp, Bootstrap) must NOT be excluded.
        var physicalAdapters = new List<NicAdapterSample>
        {
            new("{p1}", "Ethernet", "Intel(R) Ethernet Connection (17) I219-V", "Ethernet", true, 2000, 1000),
            new("{p2}", "以太网", "Realtek PCIe GbE Family Controller", "Ethernet", true, 2000, 1000),
            new("{p3}", "Neptune LAN", "Neptune Gigabit Ethernet Controller", "Ethernet", true, 2000, 1000),
            new("{p4}", "NetApp NIC", "NetApp Saturn Bootstrap PCIe GbE", "Ethernet", true, 2000, 1000)
        };

        foreach (var p in physicalAdapters)
        {
            Assert(!NicClassifier.IsExcludedVirtualOrTunnel(p), $"Physical adapter must NOT be excluded: {p.Name} / {p.Description}");
            Assert(NicClassifier.IsLikelyWiredEthernet(p), $"Physical adapter must match IsLikelyWiredEthernet: {p.Name} / {p.Description}");
        }

        // When virtual generic-named adapters are listed before real physical Ethernet, physical is selected.
        var combined = excludedAdapters.Concat([physicalAdapters[0]]).ToList();
        var (_, wired) = NicClassifier.SelectPhysicalAdapters(combined, null);
        Assert(wired?.Id == "{p1}", $"Should select physical Intel Ethernet instead of generic-named TUN/TAP/capture adapters, got {wired?.Id}");
    }

    private static void TestEdgeHiddenGuards()
    {
        var mon = new RectD(0, 0, 1920, 1040);

        // Non-positive or non-finite width/height must never throw and must return (revealedLeft, revealedTop).
        var zeroW = WindowPlacementHelper.ComputeEdgeHiddenPosition(100, 200, 0, 70, mon, DockedEdge.Right);
        AssertNear(zeroW.Left, 100, 0.001, "width=0 should return revealedLeft");
        AssertNear(zeroW.Top, 200, 0.001, "width=0 should return revealedTop");

        var negH = WindowPlacementHelper.ComputeEdgeHiddenPosition(100, 200, 216, -5, mon, DockedEdge.Left);
        AssertNear(negH.Left, 100, 0.001, "height=-5 should return revealedLeft");
        AssertNear(negH.Top, 200, 0.001, "height=-5 should return revealedTop");

        var nanW = WindowPlacementHelper.ComputeEdgeHiddenPosition(100, 200, double.NaN, 70, mon, DockedEdge.Top);
        AssertNear(nanW.Left, 100, 0.001, "width=NaN should return revealedLeft");
        AssertNear(nanW.Top, 200, 0.001, "width=NaN should return revealedTop");

        var infH = WindowPlacementHelper.ComputeEdgeHiddenPosition(100, 200, 216, double.PositiveInfinity, mon, DockedEdge.Right);
        AssertNear(infH.Left, 100, 0.001, "height=+Inf should return revealedLeft");
        AssertNear(infH.Top, 200, 0.001, "height=+Inf should return revealedTop");

        // Small width=6 -> maxPeek=3.0 <= 4.0 must clamp safely without throwing ArgumentException.
        var smallRight = WindowPlacementHelper.ComputeEdgeHiddenPosition(1914, 300, 6, 70, mon, DockedEdge.Right, peekDip: 6.0);
        AssertNear(smallRight.Left, 1920 - 3.0, 0.001, "Small width=6 right hide should clamp peek to 3.0");
        AssertNear(smallRight.Top, 300, 0.001, "Small width=6 top unchanged");

        var smallLeft = WindowPlacementHelper.ComputeEdgeHiddenPosition(0, 300, 6, 70, mon, DockedEdge.Left, peekDip: 2.0);
        AssertNear(smallLeft.Left, 0 - 6 + 3.0, 0.001, "Small width=6 left hide should clamp peek safely to 3.0");

        // Non-finite peekDip must fall back cleanly to finite peek (6.0) without throwing or returning NaN.
        var nanPeek = WindowPlacementHelper.ComputeEdgeHiddenPosition(1704, 300, 216, 70, mon, DockedEdge.Right, peekDip: double.NaN);
        Assert(double.IsFinite(nanPeek.Left) && double.IsFinite(nanPeek.Top), "NaN peekDip must produce finite coordinates");
        AssertNear(nanPeek.Left, 1920 - 6.0, 0.001, "NaN peekDip should fall back to default 6 DIP peek");

        var infPeek = WindowPlacementHelper.ComputeEdgeHiddenPosition(1704, 300, 216, 70, mon, DockedEdge.Right, peekDip: double.PositiveInfinity);
        Assert(double.IsFinite(infPeek.Left), "+Inf peekDip must produce finite coordinate");
        AssertNear(infPeek.Left, 1920 - 6.0, 0.001, "+Inf peekDip should fall back to default 6 DIP peek");
    }

    private static void TestSelectMonitorWorkArea()
    {
        var primary = new RectD(0, 0, 1920, 1040);
        var secondaryRight = new RectD(1920, 0, 1440, 860);
        var secondaryLeft = new RectD(-1440, 0, 1440, 900);
        IReadOnlyList<RectD> mons = [primary, secondaryRight, secondaryLeft];

        // 1. Saved _revealedLeft/_revealedTop on secondary monitor's outer right edge resolves to secondaryRight, not primary.
        double revealedLeftRight = secondaryRight.Right - 216;
        double revealedTopRight = 300;
        var resolvedRight = WindowPlacementHelper.SelectMonitorWorkArea(revealedLeftRight, revealedTopRight, 216, 70, mons, primary);
        Assert(resolvedRight == secondaryRight, $"Expected secondaryRight for saved outer-right reveal coords, got {resolvedRight}");

        // 2. Saved _revealedLeft/_revealedTop on left secondary monitor's outer left edge resolves to secondaryLeft.
        var resolvedLeft = WindowPlacementHelper.SelectMonitorWorkArea(secondaryLeft.Left, 250, 216, 70, mons, primary);
        Assert(resolvedLeft == secondaryLeft, $"Expected secondaryLeft for saved outer-left reveal coords, got {resolvedLeft}");

        // 3. Edge-hidden rect on secondaryRight (center is off-screen to the right, only 6 DIP overlaps secondaryRight) -> overlap fallback picks secondaryRight.
        var (hiddenX, hiddenY) = WindowPlacementHelper.ComputeEdgeHiddenPosition(revealedLeftRight, revealedTopRight, 216, 70, secondaryRight, DockedEdge.Right, peekDip: 6.0);
        var resolvedHidden = WindowPlacementHelper.SelectMonitorWorkArea(hiddenX, hiddenY, 216, 70, mons, primary);
        Assert(resolvedHidden == secondaryRight, $"Expected secondaryRight for edge-hidden overlap fallback, got {resolvedHidden}");

        // 4. Completely off-screen far right -> nearest monitor fallback picks secondaryRight.
        var resolvedNearest = WindowPlacementHelper.SelectMonitorWorkArea(5000, 300, 216, 70, mons, primary);
        Assert(resolvedNearest == secondaryRight, $"Expected secondaryRight for nearest fallback, got {resolvedNearest}");

        // 5. Empty monitor list or non-finite coordinates -> falls back to primary.
        var resolvedEmpty = WindowPlacementHelper.SelectMonitorWorkArea(revealedLeftRight, revealedTopRight, 216, 70, [], primary);
        Assert(resolvedEmpty == primary, "Empty monitor list must fall back to primary");

        var resolvedNan = WindowPlacementHelper.SelectMonitorWorkArea(double.NaN, 300, 216, 70, mons, primary);
        Assert(resolvedNan == primary, "NaN coordinates must fall back to primary");
    }

    private sealed class StallingStream : Stream
    {
        public override bool CanRead => true;
        public override bool CanSeek => false;
        public override bool CanWrite => false;
        public override long Length => throw new NotSupportedException();
        public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
        public override void Flush() { }
        public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            await Task.Delay(Timeout.InfiniteTimeSpan, cancellationToken);
            return 0;
        }

        public override async Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        {
            await Task.Delay(Timeout.InfiniteTimeSpan, cancellationToken);
            return 0;
        }
    }

    private sealed class StalledBodyHttpHandler : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var response = new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StreamContent(new StallingStream())
            };
            return Task.FromResult(response);
        }
    }

    private static async Task TestApiStalledBodyTimeout()
    {
        var cfg = new SingBoxApiConfig(new Uri("http://127.0.0.1:37191/connections"), "secret", DateTime.UtcNow);
        using var handler = new StalledBodyHttpHandler();
        using var client = new SingBoxApiClient(customHandler: handler, timeout: TimeSpan.FromMilliseconds(150));

        var sw = System.Diagnostics.Stopwatch.StartNew();
        var res = await client.FetchConnectionsAsync(cfg, CancellationToken.None);
        sw.Stop();

        Assert(!res.Success, "Stalled body read must fail with timeout");
        Assert(res.HealthState == ApiHealthState.EngineOffline, $"Expected EngineOffline on body timeout, got {res.HealthState}");
        Assert(sw.Elapsed < TimeSpan.FromSeconds(2), $"Stalled body read did not honor timeout (elapsed={sw.Elapsed.TotalMilliseconds:F0}ms)");
    }

    private static void TestSocketWildcardAddressFamilyAndAmbiguity()
    {
        var entries = new List<SocketTableEntry>
        {
            new("udp", IPAddress.Any, 5353, 1001),
            new("udp", IPAddress.IPv6Any, 5353, 2002),
            new("udp", IPAddress.Any, 5354, 3001),
            new("udp", IPAddress.Any, 5354, 3002),
            new("udp", IPAddress.Any, 5355, 4001)
        };
        var pidMap = new Dictionary<uint, ResolvedProcessInfo>
        {
            [1001] = new(@"C:\Apps\ipv4.exe", "ipv4.exe"),
            [2002] = new(@"C:\Apps\ipv6.exe", "ipv6.exe"),
            [3001] = new(@"C:\Apps\dupA.exe", "dupA.exe"),
            [3002] = new(@"C:\Apps\dupB.exe", "dupB.exe"),
            [4001] = new(@"C:\Apps\v4only.exe", "v4only.exe")
        };

        var snap = new SocketProcessSnapshot(entries, pid => pidMap.TryGetValue(pid, out var p) ? p : null);

        Assert(snap.TryResolve("udp", "2001:db8::10", 5353, out var v6Info) && v6Info.ProcessName == "ipv6.exe",
            $"IPv6 source must match IPv6 wildcard PID 2002, not IPv4 PID 1001 (got '{v6Info.ProcessName}')");
        Assert(snap.TryResolve("udp", "192.168.1.10", 5353, out var v4Info) && v4Info.ProcessName == "ipv4.exe",
            $"IPv4 source must match IPv4 wildcard PID 1001 (got '{v4Info.ProcessName}')");
        Assert(snap.TryResolve("udp", "::ffff:192.168.1.10", 5353, out var mappedInfo) && mappedInfo.ProcessName == "ipv4.exe",
            $"IPv4-mapped IPv6 source must match IPv4 wildcard PID 1001 (got '{mappedInfo.ProcessName}')");
        Assert(!snap.TryResolve("udp", "", 5353, out _),
            "Missing source IP with both 0.0.0.0 and :: owned by different PIDs must be rejected as ambiguous");
        Assert(!snap.TryResolve("udp", "192.168.1.10", 5354, out _),
            "Two different PIDs bound on 0.0.0.0:5354 must be rejected as ambiguous");
        Assert(snap.TryResolve("udp", "192.168.1.10", 5355, out var singleV4) && singleV4.ProcessName == "v4only.exe",
            "Single IPv4 wildcard must resolve cleanly for IPv4 source");
    }
}
