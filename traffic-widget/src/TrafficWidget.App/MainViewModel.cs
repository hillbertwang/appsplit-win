using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Windows;
using System.Windows.Media;
using TrafficWidget.Core;

namespace TrafficWidget.App;

public sealed class ConnectionRowViewModel
{
    public string TargetDisplay { get; init; } = string.Empty;
    public string OutboundTag { get; init; } = string.Empty;
    public System.Windows.Media.Brush OutboundBadgeBrush { get; init; } = System.Windows.Media.Brushes.LightGray;
    public string Network { get; init; } = string.Empty;
    public string DownText { get; init; } = string.Empty;
    public string UpText { get; init; } = string.Empty;
    public string TotalText { get; init; } = string.Empty;
}

public sealed class AppRowViewModel : INotifyPropertyChanged
{
    private bool _isExpanded;

    public string CompositeKey { get; init; } = string.Empty;
    public string DisplayName { get; init; } = string.Empty;
    public string ProcessPathTooltip { get; init; } = string.Empty;
    public ImageSource? Icon { get; init; }
    public string DownText { get; init; } = string.Empty;
    public string UpText { get; init; } = string.Empty;
    public int ConnectionCount { get; init; }
    public string ConnectionBadge => $"{ConnectionCount}";
    public IReadOnlyList<ConnectionRowViewModel> Connections { get; init; } = [];

    public bool IsExpanded
    {
        get => _isExpanded;
        set
        {
            if (_isExpanded == value) return;
            _isExpanded = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(IsExpanded)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(DetailsVisibility)));
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ChevronText)));
        }
    }

    public Visibility DetailsVisibility => _isExpanded ? Visibility.Visible : Visibility.Collapsed;
    public string ChevronText => _isExpanded ? "▾" : "▸";

    public event PropertyChangedEventHandler? PropertyChanged;
}

public sealed class HistoryDayRowViewModel
{
    public string Date { get; init; } = string.Empty;
    public string WifiRxText { get; init; } = string.Empty;
    public string WifiTxText { get; init; } = string.Empty;
    public string WiredRxText { get; init; } = string.Empty;
    public string WiredTxText { get; init; } = string.Empty;
    public string Note { get; init; } = string.Empty;
}

public sealed class HistoryMonthRowViewModel
{
    public string Month { get; init; } = string.Empty;
    public string WifiTotalText { get; init; } = string.Empty;
    public string WiredTotalText { get; init; } = string.Empty;
    public string DaysText { get; init; } = string.Empty;
}

public sealed class MainViewModel : INotifyPropertyChanged
{
    private static readonly SolidColorBrush BrushWifiAccent = Freeze(System.Windows.Media.Color.FromRgb(245, 158, 0));   // P2 Amber-Orange
    private static readonly SolidColorBrush BrushWiredAccent = Freeze(System.Windows.Media.Color.FromRgb(106, 184, 24)); // P2 Leaf-Green
    private static readonly SolidColorBrush BrushInitNeutral = Freeze(System.Windows.Media.Color.FromRgb(161, 161, 170));
    private static readonly SolidColorBrush BrushRed = Freeze(System.Windows.Media.Color.FromRgb(239, 68, 68));
    private static readonly SolidColorBrush BrushGuardGreenBg = Freeze(System.Windows.Media.Color.FromRgb(30, 38, 25));
    private static readonly SolidColorBrush BrushGuardGreenBorder = Freeze(System.Windows.Media.Color.FromRgb(58, 84, 38));
    private static readonly SolidColorBrush BrushGuardAmberBg = Freeze(System.Windows.Media.Color.FromRgb(42, 33, 20));
    private static readonly SolidColorBrush BrushGuardAmberBorder = Freeze(System.Windows.Media.Color.FromRgb(104, 74, 24));
    private static readonly SolidColorBrush BrushGuardRedBg = Freeze(System.Windows.Media.Color.FromRgb(45, 25, 28));
    private static readonly SolidColorBrush BrushGuardRedBorder = Freeze(System.Windows.Media.Color.FromRgb(108, 42, 48));

    private readonly AppIconCache _iconCache;
    private readonly HashSet<string> _expandedAppKeys = new(StringComparer.OrdinalIgnoreCase);
    private WidgetTelemetryFrame? _latestFrame;

    public MainViewModel(AppIconCache iconCache)
    {
        _iconCache = iconCache;
    }

    // Compact bar properties
    public string WifiDownText { get; private set; } = "--";
    public string WifiUpText { get; private set; } = "--";
    public string WifiStateTooltip { get; private set; } = "初始化中";
    public System.Windows.Media.Brush WifiDotBrush { get; private set; } = BrushInitNeutral;

    public string WiredDownText { get; private set; } = "--";
    public string WiredUpText { get; private set; } = "--";
    public string WiredStateTooltip { get; private set; } = "初始化中";
    public System.Windows.Media.Brush WiredDotBrush { get; private set; } = BrushInitNeutral;

    // Flyout header & guard
    public string HeaderSubtitle { get; private set; } = "本机只读监测";
    public string GuardSummaryText { get; private set; } = "100 MB 哨兵：检测中…";
    public System.Windows.Media.Brush GuardDotBrush { get; private set; } = BrushInitNeutral;
    public System.Windows.Media.Brush GuardBannerBrush { get; private set; } = BrushGuardAmberBg;
    public System.Windows.Media.Brush GuardBannerBorderBrush { get; private set; } = BrushGuardAmberBorder;

    // API degraded banner
    public bool ShowApiNotice { get; private set; }
    public Visibility ApiNoticeVisibility => ShowApiNotice ? Visibility.Visible : Visibility.Collapsed;
    public string ApiNoticeText { get; private set; } = string.Empty;

    // Column headers
    public string WifiColumnHeader { get; private set; } = "手机热点 WLAN";
    public string WiredColumnHeader { get; private set; } = "有线以太网";
    public string WifiReconcileText { get; private set; } = string.Empty;
    public string WiredReconcileText { get; private set; } = string.Empty;

    // Today & Month summary cards
    public string TodayDateLabel { get; private set; } = "今日累计";
    public string TodayWifiDownText { get; private set; } = "0 B";
    public string TodayWifiUpText { get; private set; } = "0 B";
    public string TodayWiredDownText { get; private set; } = "0 B";
    public string TodayWiredUpText { get; private set; } = "0 B";

    public string MonthLabel { get; private set; } = "本月累计";
    public string MonthWifiTotalText { get; private set; } = "0 B";
    public string MonthWiredTotalText { get; private set; } = "0 B";
    public string FirstRecordedNote { get; private set; } = string.Empty;

    // Interactive flags
    private bool _isPinned;
    public bool IsPinned
    {
        get => _isPinned;
        set
        {
            if (_isPinned == value) return;
            _isPinned = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(PinButtonLabel));
        }
    }
    public string PinButtonLabel => _isPinned ? "取消固定" : "固定展开";

    private bool _isTopmost = true;
    public bool IsTopmost
    {
        get => _isTopmost;
        set
        {
            if (_isTopmost == value) return;
            _isTopmost = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(TopmostButtonLabel));
        }
    }
    public string TopmostButtonLabel => _isTopmost ? "已置顶" : "未置顶";

    private int _selectedTabIndex;
    public int SelectedTabIndex
    {
        get => _selectedTabIndex;
        set
        {
            if (_selectedTabIndex == value) return;
            _selectedTabIndex = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(LiveTabVisibility));
            OnPropertyChanged(nameof(HistoryTabVisibility));
            OnPropertyChanged(nameof(MethodologyTabVisibility));
        }
    }

    public Visibility LiveTabVisibility => _selectedTabIndex == 0 ? Visibility.Visible : Visibility.Collapsed;
    public Visibility HistoryTabVisibility => _selectedTabIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
    public Visibility MethodologyTabVisibility => _selectedTabIndex == 2 ? Visibility.Visible : Visibility.Collapsed;

    public ObservableCollection<AppRowViewModel> WifiApps { get; } = [];
    public ObservableCollection<AppRowViewModel> WiredApps { get; } = [];
    public ObservableCollection<HistoryDayRowViewModel> RecentDays { get; } = [];
    public ObservableCollection<HistoryMonthRowViewModel> RecentMonths { get; } = [];

    public Visibility WifiEmptyVisibility => WifiApps.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    public Visibility WiredEmptyVisibility => WiredApps.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

    public void ToggleAppExpanded(AppRowViewModel row)
    {
        if (row is null) return;
        row.IsExpanded = !row.IsExpanded;
        if (row.IsExpanded) _expandedAppKeys.Add(row.CompositeKey);
        else _expandedAppKeys.Remove(row.CompositeKey);
    }

    public void ExpandFirstAppForPreview()
    {
        if (WifiApps.Count > 0)
        {
            WifiApps[0].IsExpanded = true;
            _expandedAppKeys.Add(WifiApps[0].CompositeKey);
        }
        if (WiredApps.Count > 1)
        {
            WiredApps[1].IsExpanded = true;
            _expandedAppKeys.Add(WiredApps[1].CompositeKey);
        }
    }

    public void RefreshFlyoutFromLatest()
    {
        if (_latestFrame is not null)
        {
            ApplyFrame(_latestFrame, includeFlyoutDetails: true);
        }
    }

    public void ApplyFrame(WidgetTelemetryFrame frame, bool includeFlyoutDetails = true)
    {
        _latestFrame = frame;

        // Compact bar NICs (always updated, lightweight)
        WifiDownText = FormatNicSpeed(frame.Nic.Wifi, isDownload: true);
        WifiUpText = FormatNicSpeed(frame.Nic.Wifi, isDownload: false);
        WifiStateTooltip = $"{frame.Nic.Wifi.DisplayLabel} ({frame.Nic.Wifi.AdapterName ?? "无"}) · {frame.Nic.Wifi.StatusNote}";
        WifiDotBrush = GetNicBrush(frame.Nic.Wifi.LinkState, isWifi: true);

        WiredDownText = FormatNicSpeed(frame.Nic.Wired, isDownload: true);
        WiredUpText = FormatNicSpeed(frame.Nic.Wired, isDownload: false);
        WiredStateTooltip = $"{frame.Nic.Wired.DisplayLabel} ({frame.Nic.Wired.AdapterName ?? "无"}) · {frame.Nic.Wired.StatusNote}";
        WiredDotBrush = GetNicBrush(frame.Nic.Wired.LinkState, isWifi: false);

        if (!includeFlyoutDetails)
        {
            OnPropertyChanged(nameof(WifiDownText));
            OnPropertyChanged(nameof(WifiUpText));
            OnPropertyChanged(nameof(WifiStateTooltip));
            OnPropertyChanged(nameof(WifiDotBrush));
            OnPropertyChanged(nameof(WiredDownText));
            OnPropertyChanged(nameof(WiredUpText));
            OnPropertyChanged(nameof(WiredStateTooltip));
            OnPropertyChanged(nameof(WiredDotBrush));
            return;
        }

        HeaderSubtitle = frame.IsPreviewMode
            ? "无隐私模拟预览模式"
            : $"更新于 {frame.CapturedAt.ToLocalTime():HH:mm:ss} · 本机只读";

        // Guard real status
        GuardSummaryText = frame.Guard.SummaryText;
        (GuardDotBrush, GuardBannerBrush, GuardBannerBorderBrush) = frame.Guard.State switch
        {
            GuardHealthState.Running => (BrushWiredAccent, BrushGuardGreenBg, BrushGuardGreenBorder),
            GuardHealthState.Stale => (BrushWifiAccent, BrushGuardAmberBg, BrushGuardAmberBorder),
            _ => (BrushRed, BrushGuardRedBg, BrushGuardRedBorder)
        };

        // API degraded notice
        ShowApiNotice = frame.Apps.HealthState != ApiHealthState.Healthy;
        ApiNoticeText = frame.Apps.StatusMessage;

        // Column headers
        WifiColumnHeader = $"手机热点 WLAN · {frame.Nic.Wifi.StatusNote} ({frame.Apps.WifiConnectionCount} 连接)";
        WiredColumnHeader = $"有线以太网 · {frame.Nic.Wired.StatusNote} ({frame.Apps.WiredConnectionCount} 连接)";

        WifiReconcileText = BuildReconcileNote(frame.Nic.Wifi, frame.Apps.WifiAppSumDownBps, frame.Apps.WifiAppSumUpBps, frame.Apps.HealthState);
        WiredReconcileText = BuildReconcileNote(frame.Nic.Wired, frame.Apps.WiredAppSumDownBps, frame.Apps.WiredAppSumUpBps, frame.Apps.HealthState);

        // App rankings (top 14 per side for crisp readability)
        ReplaceCollection(WifiApps, frame.Apps.WifiApps.Take(14).Select(ToAppRow));
        ReplaceCollection(WiredApps, frame.Apps.WiredApps.Take(14).Select(ToAppRow));

        // History
        var today = frame.History.Today;
        TodayDateLabel = $"今日 ({today.Date})";
        TodayWifiDownText = ByteRateFormatter.FormatBytes(today.WifiRxBytes);
        TodayWifiUpText = ByteRateFormatter.FormatBytes(today.WifiTxBytes);
        TodayWiredDownText = ByteRateFormatter.FormatBytes(today.WiredRxBytes);
        TodayWiredUpText = ByteRateFormatter.FormatBytes(today.WiredTxBytes);

        var month = frame.History.CurrentMonth;
        MonthLabel = $"本月 ({month.Month} · {month.ActiveDays} 天)";
        MonthWifiTotalText = $"{ByteRateFormatter.FormatBytes(month.WifiRxBytes + month.WifiTxBytes)} (↓{ByteRateFormatter.FormatBytes(month.WifiRxBytes)} / ↑{ByteRateFormatter.FormatBytes(month.WifiTxBytes)})";
        MonthWiredTotalText = $"{ByteRateFormatter.FormatBytes(month.WiredRxBytes + month.WiredTxBytes)} (↓{ByteRateFormatter.FormatBytes(month.WiredRxBytes)} / ↑{ByteRateFormatter.FormatBytes(month.WiredTxBytes)})";
        FirstRecordedNote = frame.History.FirstRecordedAt.HasValue
            ? $"首次记录：{frame.History.FirstRecordedAt.Value.ToLocalTime():yyyy-MM-dd HH:mm}（仅统计本悬浮窗运行期间的双物理网卡增量）"
            : "首次启用建立基线后开始记录双物理网卡增量。";

        ReplaceCollection(RecentDays, frame.History.RecentDays.Select(d => new HistoryDayRowViewModel
        {
            Date = d.Date,
            WifiRxText = ByteRateFormatter.FormatBytes(d.WifiRxBytes),
            WifiTxText = ByteRateFormatter.FormatBytes(d.WifiTxBytes),
            WiredRxText = ByteRateFormatter.FormatBytes(d.WiredRxBytes),
            WiredTxText = ByteRateFormatter.FormatBytes(d.WiredTxBytes),
            Note = BuildDayNote(d)
        }));

        ReplaceCollection(RecentMonths, frame.History.RecentMonths.Select(m => new HistoryMonthRowViewModel
        {
            Month = m.Month,
            WifiTotalText = $"↓{ByteRateFormatter.FormatBytes(m.WifiRxBytes)}  ↑{ByteRateFormatter.FormatBytes(m.WifiTxBytes)}",
            WiredTotalText = $"↓{ByteRateFormatter.FormatBytes(m.WiredRxBytes)}  ↑{ByteRateFormatter.FormatBytes(m.WiredTxBytes)}",
            DaysText = $"{m.ActiveDays} 天"
        }));

        OnPropertyChanged(string.Empty);
    }

    private AppRowViewModel ToAppRow(AppTrafficItem item)
    {
        string compositeKey = $"{item.Outbound}|{item.AppKey}";
        string outboundLabel = item.Outbound == OutboundKind.Wifi ? "WLAN" : "有线";
        var badgeBrush = item.Outbound == OutboundKind.Wifi ? BrushWifiAccent : BrushWiredAccent;
        return new AppRowViewModel
        {
            CompositeKey = compositeKey,
            DisplayName = item.DisplayName,
            ProcessPathTooltip = string.IsNullOrWhiteSpace(item.ProcessPath)
                ? $"{item.DisplayName}（路径未知）"
                : item.ProcessPath,
            Icon = _iconCache.GetIcon(item.ProcessPath),
            DownText = "↓ " + ByteRateFormatter.FormatSpeed(item.DownloadBytesPerSec),
            UpText = "↑ " + ByteRateFormatter.FormatSpeed(item.UploadBytesPerSec),
            ConnectionCount = item.ActiveConnectionCount,
            IsExpanded = _expandedAppKeys.Contains(compositeKey),
            Connections = item.Connections.Take(12).Select(c => new ConnectionRowViewModel
            {
                TargetDisplay = c.TargetDisplay,
                OutboundTag = outboundLabel,
                OutboundBadgeBrush = badgeBrush,
                Network = c.Network.ToUpperInvariant(),
                DownText = "↓" + ByteRateFormatter.FormatSpeed(c.DownloadBytesPerSec),
                UpText = "↑" + ByteRateFormatter.FormatSpeed(c.UploadBytesPerSec),
                TotalText = ByteRateFormatter.FormatBytes(c.TotalDownloadBytes + c.TotalUploadBytes)
            }).ToList()
        };
    }

    private static string FormatNicSpeed(NicSpeedSnapshot nic, bool isDownload)
    {
        return nic.LinkState switch
        {
            NicLinkState.Up => ByteRateFormatter.FormatSpeed(isDownload ? nic.DownloadBytesPerSec : nic.UploadBytesPerSec),
            NicLinkState.Initializing => "基线…",
            NicLinkState.Down => "已断开",
            NicLinkState.Missing => "未接入",
            _ => "--"
        };
    }

    private static System.Windows.Media.Brush GetNicBrush(NicLinkState state, bool isWifi) => state switch
    {
        NicLinkState.Up => isWifi ? BrushWifiAccent : BrushWiredAccent,
        NicLinkState.Initializing => BrushInitNeutral,
        _ => BrushRed
    };

    private static string BuildReconcileNote(NicSpeedSnapshot nic, double appDown, double appUp, ApiHealthState apiHealth)
    {
        if (nic.LinkState != NicLinkState.Up)
        {
            return $"网卡状态：{nic.StatusNote}";
        }

        if (apiHealth != ApiHealthState.Healthy)
        {
            return $"网卡实时 ↓{ByteRateFormatter.FormatSpeed(nic.DownloadBytesPerSec)} ↑{ByteRateFormatter.FormatSpeed(nic.UploadBytesPerSec)} · 应用明细待引擎恢复";
        }

        double nicDown = nic.DownloadBytesPerSec ?? 0;
        double nicUp = nic.UploadBytesPerSec ?? 0;
        double diffDown = Math.Max(0, nicDown - appDown);
        double diffUp = Math.Max(0, nicUp - appUp);
        if (diffDown > 8192 || diffUp > 8192)
        {
            return $"应用汇总 ↓{ByteRateFormatter.FormatSpeed(appDown)} ↑{ByteRateFormatter.FormatSpeed(appUp)} · 差额 ↓{ByteRateFormatter.FormatSpeed(diffDown)}（短连接/协议开销/绕行）";
        }

        return $"应用汇总 ↓{ByteRateFormatter.FormatSpeed(appDown)} ↑{ByteRateFormatter.FormatSpeed(appUp)}";
    }

    private static string BuildDayNote(DailyTrafficRecord d)
    {
        var parts = new List<string>();
        if (d.CounterResetCount > 0) parts.Add($"归零{d.CounterResetCount}");
        if (d.OfflineGapCount > 0) parts.Add($"缺口{d.OfflineGapCount}");
        return parts.Count == 0 ? "连续" : string.Join(" / ", parts);
    }

    private static void ReplaceCollection<T>(ObservableCollection<T> target, IEnumerable<T> items)
    {
        target.Clear();
        foreach (var item in items)
        {
            target.Add(item);
        }
    }

    private static SolidColorBrush Freeze(System.Windows.Media.Color color)
    {
        var b = new SolidColorBrush(color);
        b.Freeze();
        return b;
    }

    public event PropertyChangedEventHandler? PropertyChanged;

    private void OnPropertyChanged([CallerMemberName] string? name = null) =>
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}
