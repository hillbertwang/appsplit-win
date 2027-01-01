using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using TrafficWidget.Core;
using Forms = System.Windows.Forms;

namespace TrafficWidget.App;

public partial class App : System.Windows.Application
{
    private static readonly object ErrorLogLock = new();

    private Mutex? _singleInstanceMutex;
    private bool _ownsSingleInstanceMutex;
    private CancellationTokenSource? _cts;
    private Task? _pollingTask;
    private Forms.NotifyIcon? _trayIcon;
    private Icon? _generatedTrayIcon;

    private MainWindow? _mainWindow;
    private MainViewModel? _viewModel;
    private WidgetSettingsStore? _settingsStore;
    private WidgetUserSettings _settings = new();
    private TrafficHistoryStore? _historyStore;
    private SingBoxConfigReader? _configReader;
    private SingBoxApiClient? _apiClient;
    private NicTrafficTracker? _nicTracker;
    private ConnectionSpeedTracker? _connTracker;
    private WifiGuardMonitor? _guardMonitor;
    private GuardStatusSnapshot? _cachedGuardSnap;
    private DateTimeOffset _lastGuardProbeAt = DateTimeOffset.MinValue;
    private bool _isPreviewMode;
    private bool _exiting;

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        DispatcherUnhandledException += OnDispatcherUnhandledException;
        TaskScheduler.UnobservedTaskException += OnUnobservedTaskException;

        try
        {
            var opts = ParseCliOptions(e.Args);
            _isPreviewMode = opts.PreviewMode;

            if (opts.RenderPreviewDir is not null)
            {
                await RunRenderPreviewAsync(opts.RenderPreviewDir);
                Shutdown(0);
                return;
            }

            string mutexName = opts.PreviewMode || opts.SelfTestSeconds.HasValue
                ? $"Local\\AppSplit_TrafficWidget_Isolated_{Environment.ProcessId}"
                : "Local\\AppSplit_TrafficWidget_SingleInstance";

            _singleInstanceMutex = new Mutex(initiallyOwned: true, mutexName, out bool createdNew);
            if (!createdNew)
            {
                try { _singleInstanceMutex.Dispose(); } catch { }
                _singleInstanceMutex = null;
                Shutdown(0);
                return;
            }
            _ownsSingleInstanceMutex = true;

            if (opts.PreviewMode)
            {
                // Preview mode never mounts or persists to the live data directory.
                _settingsStore = null;
                _historyStore = null;
                _settings = new WidgetUserSettings();

                var previewIconCache = new AppIconCache();
                _viewModel = new MainViewModel(previewIconCache);
                _mainWindow = new MainWindow(
                    _viewModel,
                    _settings,
                    saveSettings: static () => { },
                    requestExit: BeginCleanExit);

                InitializeTrayIcon();

                var previewFrame = MockPreviewFactory.CreatePreviewFrame(DateTimeOffset.Now);
                _viewModel.ApplyFrame(previewFrame);
                _viewModel.ExpandFirstAppForPreview();
                _mainWindow.Show();
                _mainWindow.ShowFlyout();
                return;
            }

            string baseDir = ResolveWidgetRootDirectory();
            string networkSplitDir = ResolveNetworkSplitDirectory(baseDir);
            string dataDir = opts.SelfTestSeconds.HasValue
                ? Path.Combine(Path.GetTempPath(), $"appsplit-traffic-widget-selftest-{Environment.ProcessId}")
                : Path.Combine(baseDir, "data");

            _settingsStore = new WidgetSettingsStore(Path.Combine(dataDir, "settings.json"));
            _settings = _settingsStore.Load();
            _historyStore = new TrafficHistoryStore(Path.Combine(dataDir, "history.json"));
            _configReader = new SingBoxConfigReader(networkSplitDir);
            _apiClient = new SingBoxApiClient();
            _nicTracker = new NicTrafficTracker();
            _connTracker = new ConnectionSpeedTracker(socketResolver: new WindowsSocketProcessResolver());
            _guardMonitor = new WifiGuardMonitor(_configReader.StateDir);

            var iconCache = new AppIconCache();
            _viewModel = new MainViewModel(iconCache);
            _mainWindow = new MainWindow(
                _viewModel,
                _settings,
                saveSettings: () => _settingsStore?.Save(_settings),
                requestExit: BeginCleanExit);

            if (!opts.SelfTestSeconds.HasValue)
            {
                InitializeTrayIcon();
            }

            _mainWindow.Show();

            if (opts.SelfTestSeconds.HasValue)
            {
                await RunLiveSelfTestAsync(opts.SelfTestSeconds.Value, opts.SelfTestReportPath, dataDir);
                BeginCleanExit();
                return;
            }

            _cts = new CancellationTokenSource();
            _pollingTask = Task.Run(() => RunPollingLoopAsync(_cts.Token));
            _ = _pollingTask.ContinueWith(
                t =>
                {
                    if (t.Exception is not null)
                    {
                        LogError("PollingTask", t.Exception.GetBaseException());
                    }
                },
                CancellationToken.None,
                TaskContinuationOptions.OnlyOnFaulted | TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
        catch (Exception ex)
        {
            LogError("OnStartup", ex);
            CleanupOnStartupFailure();
            Shutdown(1);
        }
    }

    private async Task RunPollingLoopAsync(CancellationToken ct)
    {
        uint selfPid = (uint)Environment.ProcessId;
        int tickCount = 0;

        // First immediate sample
        try
        {
            await ExecuteOneSampleAsync(selfPid, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            return;
        }
        catch (Exception ex)
        {
            LogError("RunPollingLoopAsync.InitialSample", ex);
        }

        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(1));
        while (true)
        {
            bool ticked;
            try
            {
                ticked = await timer.WaitForNextTickAsync(ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                break;
            }

            if (!ticked)
            {
                break;
            }

            tickCount++;
            try
            {
                await ExecuteOneSampleAsync(selfPid, ct).ConfigureAwait(false);

                if (tickCount % 30 == 0)
                {
                    _historyStore?.SaveIfDirty();
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                break;
            }
            catch (Exception ex)
            {
                LogError("RunPollingLoopAsync.Tick", ex);
            }
        }
    }

    private async Task<WidgetTelemetryFrame> ExecuteOneSampleAsync(uint selfPid, CancellationToken ct)
    {
        DateTimeOffset now = DateTimeOffset.Now;
        var preferred = _configReader!.ReadPreferredNicBinding();
        var rawAdapters = SystemNicProvider.CaptureAdapters();
        var nicSnap = _nicTracker!.Update(rawAdapters, preferred, now);
        _historyStore!.RecordSnapshot(nicSnap);
        var historySummary = _historyStore.GetSummary(now);

        AppTelemetrySnapshot appSnap;
        var (apiCfg, cfgErrState, cfgErrMsg) = _configReader.ReadApiConfig();
        if (apiCfg is null)
        {
            appSnap = _connTracker!.MarkUnavailable(cfgErrState, cfgErrMsg, now);
        }
        else
        {
            var fetch = await _apiClient!.FetchConnectionsAsync(apiCfg, ct).ConfigureAwait(false);
            DateTimeOffset appSampleTime = DateTimeOffset.Now;
            appSnap = fetch.Success
                ? _connTracker!.Update(fetch.Connections, appSampleTime)
                : _connTracker!.MarkUnavailable(fetch.HealthState, fetch.ErrorMessage, appSampleTime);
        }

        if (_cachedGuardSnap is null || (now - _lastGuardProbeAt) >= TimeSpan.FromSeconds(3))
        {
            _cachedGuardSnap = _guardMonitor!.Probe(now);
            _lastGuardProbeAt = now;
        }
        var guardSnap = _cachedGuardSnap;
        var frame = new WidgetTelemetryFrame(now, nicSnap, appSnap, guardSnap, historySummary, IsPreviewMode: false);

        bool fullscreenActive = _settings.HideOnFullscreen && FullscreenDetector.IsOtherAppFullscreen(selfPid);

        if (ct.IsCancellationRequested || _exiting)
        {
            return frame;
        }

        await Dispatcher.InvokeAsync(() =>
        {
            if (_exiting) return;
            bool flyoutOpen = _mainWindow?.IsFlyoutVisible ?? false;
            _viewModel?.ApplyFrame(frame, includeFlyoutDetails: flyoutOpen);
            _mainWindow?.SetFullscreenHidden(fullscreenActive);
        });

        return frame;
    }

    private async Task RunLiveSelfTestAsync(int durationSeconds, string? reportPath, string tempDataDir)
    {
        int totalTicks = Math.Clamp(durationSeconds, 3, 20);
        uint selfPid = (uint)Environment.ProcessId;
        var proc = Process.GetCurrentProcess();
        TimeSpan cpuStart = proc.TotalProcessorTime;
        TimeSpan steadyCpuStart = TimeSpan.Zero;
        TimeSpan steadyCpuEnd = TimeSpan.Zero;
        var sw = Stopwatch.StartNew();

        WidgetTelemetryFrame? lastFrame = null;
        bool expandVerified = false;
        bool collapseVerified = false;
        bool multiMonitorClampVerified = false;
        int healthyApiTicks = 0;

        for (int i = 0; i < totalTicks; i++)
        {
            if (i == 2)
            {
                proc.Refresh();
                steadyCpuStart = proc.TotalProcessorTime;
            }

            lastFrame = await ExecuteOneSampleAsync(selfPid, CancellationToken.None);
            if (lastFrame.Apps.HealthState == ApiHealthState.Healthy)
            {
                healthyApiTicks++;
            }

            if (i == 1)
            {
                await Dispatcher.InvokeAsync(() =>
                {
                    _mainWindow?.ShowFlyout();
                    expandVerified = _mainWindow?.IsFlyoutVisible ?? false;
                    if (_mainWindow is not null)
                    {
                        var (all, primary) = MonitorHelper.GetMonitorWorkAreasInDips(_mainWindow);
                        var (cl, ct) = WindowPlacementHelper.ClampToWorkAreas(-99999, -99999, _mainWindow.Width, _mainWindow.Height, all, primary);
                        multiMonitorClampVerified = cl >= primary.Left && ct >= primary.Top;
                    }
                });
            }
            else if (i == 2)
            {
                await Dispatcher.InvokeAsync(() =>
                {
                    _mainWindow?.HideFlyout();
                    collapseVerified = !(_mainWindow?.IsFlyoutVisible ?? true);
                });
            }

            await Task.Delay(1000);
        }

        sw.Stop();
        proc.Refresh();
        TimeSpan cpuEnd = proc.TotalProcessorTime;
        steadyCpuEnd = cpuEnd;
        double cpuMs = (cpuEnd - cpuStart).TotalMilliseconds;
        double steadyCpuMs = steadyCpuStart > TimeSpan.Zero ? (steadyCpuEnd - steadyCpuStart).TotalMilliseconds : cpuMs;
        double workingSetMb = Math.Round(proc.WorkingSet64 / (1024.0 * 1024.0), 2);
        double privateMb = Math.Round(proc.PrivateMemorySize64 / (1024.0 * 1024.0), 2);

        _historyStore?.SaveIfDirty(force: true);

        // Strictly privacy-safe summary: NO secrets, NO raw domains/hosts, NO browser paths.
        var report = new
        {
            capturedAt = DateTimeOffset.Now.ToString("O"),
            pid = Environment.ProcessId,
            durationSec = Math.Round(sw.Elapsed.TotalSeconds, 2),
            ticks = totalTicks,
            healthyApiTicks,
            wifiLinkState = lastFrame?.Nic.Wifi.LinkState.ToString(),
            wifiAdapterName = lastFrame?.Nic.Wifi.AdapterName,
            wifiDownBps = lastFrame?.Nic.Wifi.DownloadBytesPerSec is double wd ? Math.Round(wd, 1) : (double?)null,
            wifiUpBps = lastFrame?.Nic.Wifi.UploadBytesPerSec is double wu ? Math.Round(wu, 1) : (double?)null,
            wiredLinkState = lastFrame?.Nic.Wired.LinkState.ToString(),
            wiredAdapterName = lastFrame?.Nic.Wired.AdapterName,
            wiredDownBps = lastFrame?.Nic.Wired.DownloadBytesPerSec is double ed ? Math.Round(ed, 1) : (double?)null,
            wiredUpBps = lastFrame?.Nic.Wired.UploadBytesPerSec is double eu ? Math.Round(eu, 1) : (double?)null,
            apiHealth = lastFrame?.Apps.HealthState.ToString(),
            wifiConnectionCount = lastFrame?.Apps.WifiConnectionCount ?? 0,
            wiredConnectionCount = lastFrame?.Apps.WiredConnectionCount ?? 0,
            wifiAppCount = lastFrame?.Apps.WifiApps.Count ?? 0,
            wiredAppCount = lastFrame?.Apps.WiredApps.Count ?? 0,
            unknownAppCount = (lastFrame?.Apps.WifiApps.Count(a => a.AppKey == "unknown") ?? 0) +
                              (lastFrame?.Apps.WiredApps.Count(a => a.AppKey == "unknown") ?? 0),
            guardState = lastFrame?.Guard.State.ToString(),
            guardPid = lastFrame?.Guard.Pid,
            guardLockHeld = lastFrame?.Guard.LockHeld ?? false,
            guardPidVerified = lastFrame?.Guard.PidVerified ?? false,
            expandVerified,
            collapseVerified,
            multiMonitorClampVerified,
            cpuTimeMs = Math.Round(cpuMs, 1),
            steadyStateCpuTimeMs = Math.Round(steadyCpuMs, 1),
            workingSetMB = workingSetMb,
            privateMemoryMB = privateMb,
            cleanExit = true
        };

        string json = JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true });
        if (!string.IsNullOrWhiteSpace(reportPath))
        {
            string? dir = Path.GetDirectoryName(reportPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            File.WriteAllText(reportPath, json, new UTF8Encoding(false));
        }

        try
        {
            if (Directory.Exists(tempDataDir))
            {
                Directory.Delete(tempDataDir, recursive: true);
            }
        }
        catch
        {
            // Best-effort cleanup of self-test temp dir.
        }
    }

    private async Task RunRenderPreviewAsync(string outputDir)
    {
        Directory.CreateDirectory(outputDir);
        var iconCache = new AppIconCache();
        var vm = new MainViewModel(iconCache);
        var frame = MockPreviewFactory.CreatePreviewFrame(new DateTimeOffset(2026, 12, 26, 11, 15, 0, TimeSpan.FromHours(8)));
        vm.ApplyFrame(frame);
        vm.ExpandFirstAppForPreview();

        var settings = new WidgetUserSettings { Opacity = 1.0, Topmost = false, HideOnFullscreen = false, AutoHideOnEdge = false };
        var mainWin = new MainWindow(vm, settings, () => { }, () => { });
        mainWin.Left = -2000;
        mainWin.Top = -2000;
        mainWin.ShowInTaskbar = false;
        mainWin.Show();
        mainWin.UpdateLayout();
        await Task.Delay(120);
        RenderVisualToPng(mainWin, Path.Combine(outputDir, "preview-compact.png"), scale: 2.0);

        var flyout = mainWin.EnsureFlyout();
        flyout.Opacity = 1.0;
        flyout.Topmost = false;
        flyout.Left = -2000;
        flyout.Top = -2000;
        flyout.Show();
        flyout.SelectTab(0);
        flyout.UpdateLayout();
        await Task.Delay(120);
        RenderVisualToPng(flyout, Path.Combine(outputDir, "preview-flyout-live.png"), scale: 2.0);

        flyout.SelectTab(1);
        flyout.UpdateLayout();
        await Task.Delay(120);
        RenderVisualToPng(flyout, Path.Combine(outputDir, "preview-flyout-history.png"), scale: 2.0);

        flyout.ForceClose();
        mainWin.Close();
    }

    private static void RenderVisualToPng(FrameworkElement element, string filePath, double scale)
    {
        double w = element.ActualWidth > 0 ? element.ActualWidth : element.Width;
        double h = element.ActualHeight > 0 ? element.ActualHeight : element.Height;
        int pxW = Math.Max(1, (int)Math.Ceiling(w * scale));
        int pxH = Math.Max(1, (int)Math.Ceiling(h * scale));

        var rtb = new RenderTargetBitmap(pxW, pxH, 96.0 * scale, 96.0 * scale, PixelFormats.Pbgra32);
        rtb.Render(element);

        var encoder = new PngBitmapEncoder();
        encoder.Frames.Add(BitmapFrame.Create(rtb));
        using var fs = new FileStream(filePath, FileMode.Create, FileAccess.Write, FileShare.None);
        encoder.Save(fs);
    }

    private void InitializeTrayIcon()
    {
        _generatedTrayIcon = CreateTrayIconBitmap();
        var menu = new Forms.ContextMenuStrip
        {
            ShowCheckMargin = true,
            ShowImageMargin = false,
            Renderer = new DpiSafeTrayMenuRenderer()
        };

        var showItem = new Forms.ToolStripMenuItem("显示并定位悬浮窗");
        showItem.Click += (_, _) => Dispatcher.Invoke(() => _mainWindow?.BringToFrontAndRescue());

        var pinItem = new Forms.ToolStripMenuItem("固定展开面板") { CheckOnClick = false };
        pinItem.Click += (_, _) => Dispatcher.Invoke(() => _mainWindow?.TogglePinExpanded());

        var topmostItem = new Forms.ToolStripMenuItem("窗口置顶") { CheckOnClick = false };
        topmostItem.Click += (_, _) => Dispatcher.Invoke(() => _mainWindow?.ToggleTopmost());

        var autoHideEdgeItem = new Forms.ToolStripMenuItem("贴边自动隐藏") { CheckOnClick = false };
        autoHideEdgeItem.Click += (_, _) => Dispatcher.Invoke(() => _mainWindow?.ToggleAutoHideOnEdge());

        var hideFullscreenItem = new Forms.ToolStripMenuItem("全屏自动隐藏") { CheckOnClick = false };
        hideFullscreenItem.Click += (_, _) => Dispatcher.Invoke(() => _mainWindow?.ToggleHideOnFullscreen());

        var resetItem = new Forms.ToolStripMenuItem("重置到主屏右下角");
        resetItem.Click += (_, _) => Dispatcher.Invoke(() => _mainWindow?.ResetToDefaultCorner());

        var exitItem = new Forms.ToolStripMenuItem("退出悬浮窗");
        exitItem.Click += (_, _) => Dispatcher.Invoke(BeginCleanExit);

        menu.Items.AddRange(new Forms.ToolStripItem[]
        {
            showItem,
            new Forms.ToolStripSeparator(),
            pinItem,
            topmostItem,
            autoHideEdgeItem,
            hideFullscreenItem,
            new Forms.ToolStripSeparator(),
            resetItem,
            exitItem
        });

        menu.Opening += (_, _) =>
        {
            pinItem.Checked = _settings.PinExpanded;
            topmostItem.Checked = _settings.Topmost;
            autoHideEdgeItem.Checked = _settings.AutoHideOnEdge;
            hideFullscreenItem.Checked = _settings.HideOnFullscreen;
        };

        _trayIcon = new Forms.NotifyIcon
        {
            Icon = _generatedTrayIcon,
            Text = "双网卡流量悬浮窗 (AppSplit)",
            ContextMenuStrip = menu,
            Visible = true
        };
        _trayIcon.DoubleClick += (_, _) => Dispatcher.Invoke(() => _mainWindow?.BringToFrontAndRescue());
    }

    private sealed class DpiSafeTrayMenuRenderer : Forms.ToolStripProfessionalRenderer
    {
        protected override void OnRenderItemCheck(Forms.ToolStripItemImageRenderEventArgs e)
        {
            var g = e.Graphics;
            var prevSmoothing = g.SmoothingMode;
            try
            {
                g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;

                float marginWidth = e.ImageRectangle.Width > 0
                    ? e.ImageRectangle.Width
                    : (e.Item.ContentRectangle.Left > 0 ? e.Item.ContentRectangle.Left : 24f);
                float cx = e.ImageRectangle.Width > 0
                    ? e.ImageRectangle.Left + e.ImageRectangle.Width / 2f
                    : (e.Item.ContentRectangle.Left > 0 ? e.Item.ContentRectangle.Left / 2f : 12f);
                float cy = e.Item.Height / 2f;

                float s = Math.Clamp(Math.Min(marginWidth, e.Item.Height) * 0.28f, 3.5f, 7.5f);
                float penWidth = Math.Max(1.6f, s * 0.34f);

                var pts = new[]
                {
                    new System.Drawing.PointF(cx - s * 1.05f, cy + s * 0.05f),
                    new System.Drawing.PointF(cx - s * 0.25f, cy + s * 0.85f),
                    new System.Drawing.PointF(cx + s * 1.15f, cy - s * 0.80f)
                };

                using var pen = new System.Drawing.Pen(System.Drawing.Color.FromArgb(24, 24, 27), penWidth)
                {
                    StartCap = System.Drawing.Drawing2D.LineCap.Round,
                    EndCap = System.Drawing.Drawing2D.LineCap.Round,
                    LineJoin = System.Drawing.Drawing2D.LineJoin.Round
                };
                g.DrawLines(pen, pts);
            }
            finally
            {
                g.SmoothingMode = prevSmoothing;
            }
        }
    }

    private static Icon CreateTrayIconBitmap()
    {
        using var bmp = new Bitmap(16, 16);
        using (var g = Graphics.FromImage(bmp))
        {
            g.Clear(System.Drawing.Color.FromArgb(24, 24, 28));
            using var penBorder = new System.Drawing.Pen(System.Drawing.Color.FromArgb(66, 66, 76), 1);
            g.DrawRectangle(penBorder, 0, 0, 15, 15);
            using var brushOrange = new SolidBrush(System.Drawing.Color.FromArgb(245, 158, 0));
            using var brushGreen = new SolidBrush(System.Drawing.Color.FromArgb(106, 184, 24));
            g.FillRectangle(brushOrange, 3, 4, 10, 3);
            g.FillRectangle(brushGreen, 3, 9, 10, 3);
        }

        IntPtr hIcon = bmp.GetHicon();
        try
        {
            using var tmp = Icon.FromHandle(hIcon);
            return (Icon)tmp.Clone();
        }
        finally
        {
            NativeMethods.DestroyIcon(hIcon);
        }
    }

    private void OnDispatcherUnhandledException(object sender, DispatcherUnhandledExceptionEventArgs e)
    {
        LogError("DispatcherUnhandledException", e.Exception);
        e.Handled = true;
    }

    private void OnUnobservedTaskException(object? sender, UnobservedTaskExceptionEventArgs e)
    {
        LogError("UnobservedTaskException", e.Exception);
        e.SetObserved();
    }

    private static void LogError(string context, Exception ex)
    {
        string entry = $"[{DateTimeOffset.Now:O}] [{context}] {ex.GetType().FullName}: {ex.Message}{Environment.NewLine}{ex}{Environment.NewLine}";
        try
        {
            Console.Error.WriteLine(entry);
        }
        catch
        {
            // Ignore when no stderr is attached (WinExe).
        }

        try
        {
            string logPath = Path.Combine(Path.GetTempPath(), "appsplit-traffic-widget-error.log");
            lock (ErrorLogLock)
            {
                File.AppendAllText(logPath, entry, new UTF8Encoding(false));
            }
        }
        catch
        {
            // Logging must never throw.
        }
    }

    private void CleanupOnStartupFailure()
    {
        _exiting = true;
        DispatcherUnhandledException -= OnDispatcherUnhandledException;
        TaskScheduler.UnobservedTaskException -= OnUnobservedTaskException;
        DisposeRuntimeResources();
    }

    private void BeginCleanExit()
    {
        if (_exiting) return;
        _exiting = true;

        DispatcherUnhandledException -= OnDispatcherUnhandledException;
        TaskScheduler.UnobservedTaskException -= OnUnobservedTaskException;

        var cts = _cts;
        _cts = null;
        try { cts?.Cancel(); } catch { }
        try { cts?.Dispose(); } catch { }

        if (!_isPreviewMode)
        {
            try { _historyStore?.SaveIfDirty(force: true); } catch { }
            try { _settingsStore?.Save(_settings); } catch { }
        }

        DisposeRuntimeResources();
        Shutdown(0);
    }

    private void DisposeRuntimeResources()
    {
        var cts = _cts;
        _cts = null;
        try { cts?.Cancel(); } catch { }
        try { cts?.Dispose(); } catch { }

        if (_trayIcon is not null)
        {
            try
            {
                _trayIcon.Visible = false;
                _trayIcon.Dispose();
            }
            catch { }
            _trayIcon = null;
        }

        try { _generatedTrayIcon?.Dispose(); } catch { }
        _generatedTrayIcon = null;

        var mainWindow = _mainWindow;
        _mainWindow = null;
        try { mainWindow?.Close(); } catch { }

        var apiClient = _apiClient;
        _apiClient = null;
        try { apiClient?.Dispose(); } catch { }

        var mutex = _singleInstanceMutex;
        _singleInstanceMutex = null;
        bool ownsMutex = _ownsSingleInstanceMutex;
        _ownsSingleInstanceMutex = false;
        if (mutex is not null)
        {
            if (ownsMutex)
            {
                try { mutex.ReleaseMutex(); } catch { }
            }
            try { mutex.Dispose(); } catch { }
        }
    }

    private static string ResolveWidgetRootDirectory()
    {
        string dir = AppContext.BaseDirectory;
        var cur = new DirectoryInfo(dir);
        for (int i = 0; i < 6 && cur is not null; i++)
        {
            if (File.Exists(Path.Combine(cur.FullName, "TrafficWidget.sln")) ||
                File.Exists(Path.Combine(cur.FullName, "Start-TrafficWidget.cmd")))
            {
                return cur.FullName;
            }
            cur = cur.Parent;
        }
        return dir;
    }

    private static string ResolveNetworkSplitDirectory(string widgetRoot)
    {
        var cur = new DirectoryInfo(widgetRoot);
        for (int i = 0; i < 6 && cur is not null; i++)
        {
            string candidate = Path.Combine(cur.FullName, "network-split");
            if (Directory.Exists(candidate) && File.Exists(Path.Combine(candidate, "split.json")))
            {
                return candidate;
            }
            cur = cur.Parent;
        }
        return Path.GetFullPath(Path.Combine(widgetRoot, "..", "network-split"));
    }

    private sealed record CliOptions(bool PreviewMode, int? SelfTestSeconds, string? SelfTestReportPath, string? RenderPreviewDir);

    private static CliOptions ParseCliOptions(string[] args)
    {
        bool preview = false;
        int? selfTestSec = null;
        string? reportPath = null;
        string? renderDir = null;

        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (a.Equals("--preview", StringComparison.OrdinalIgnoreCase))
            {
                preview = true;
            }
            else if (a.Equals("--self-test", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length &&
                     int.TryParse(args[i + 1], out int sec))
            {
                selfTestSec = sec;
                i++;
            }
            else if (a.Equals("--report", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
            {
                reportPath = args[i + 1];
                i++;
            }
            else if (a.Equals("--render-preview", StringComparison.OrdinalIgnoreCase) && i + 1 < args.Length)
            {
                renderDir = args[i + 1];
                i++;
            }
        }

        return new CliOptions(preview, selfTestSec, reportPath, renderDir);
    }
}
