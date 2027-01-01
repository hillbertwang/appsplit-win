using System.Globalization;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using Microsoft.Win32;
using TrafficWidget.Core;

namespace TrafficWidget.App;

public partial class MainWindow : Window
{
    private static readonly SolidColorBrush NormalBorderBrush = Freeze(System.Windows.Media.Color.FromRgb(61, 61, 69));
    private static readonly SolidColorBrush PeekBorderBrush = Freeze(System.Windows.Media.Color.FromRgb(245, 158, 0));

    private readonly MainViewModel _viewModel;
    private readonly WidgetUserSettings _settings;
    private readonly Action _saveSettings;
    private readonly Action _requestExit;

    private FlyoutWindow? _flyout;
    private readonly DispatcherTimer _hoverOpenTimer;
    private readonly DispatcherTimer _hoverCloseTimer;
    private readonly DispatcherTimer _edgeHideTimer;
    private bool _isHiddenByFullscreen;
    private bool _isDragging;
    private bool _isContextMenuOpen;
    private DockedEdge _dockedEdge = DockedEdge.None;
    private bool _isEdgeHidden;
    private double _revealedLeft;
    private double _revealedTop;
    private double _revealedWidth;
    private double _revealedHeight;

    public MainWindow(
        MainViewModel viewModel,
        WidgetUserSettings settings,
        Action saveSettings,
        Action requestExit)
    {
        InitializeComponent();
        _viewModel = viewModel;
        _settings = settings;
        _saveSettings = saveSettings;
        _requestExit = requestExit;
        DataContext = _viewModel;

        _hoverOpenTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(220) };
        _hoverOpenTimer.Tick += (_, _) =>
        {
            _hoverOpenTimer.Stop();
            if (!_isEdgeHidden && !_isDragging && !_isContextMenuOpen)
            {
                ShowFlyout();
            }
        };

        _hoverCloseTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(300) };
        _hoverCloseTimer.Tick += (_, _) =>
        {
            _hoverCloseTimer.Stop();
            if (!_viewModel.IsPinned && !IsMouseOver && (_flyout is null || !_flyout.IsMouseOver))
            {
                HideFlyout();
                ScheduleEdgeHide();
            }
        };

        _edgeHideTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(520) };
        _edgeHideTimer.Tick += (_, _) =>
        {
            _edgeHideTimer.Stop();
            TryHideToEdge();
        };

        SourceInitialized += MainWindow_SourceInitialized;
        Loaded += MainWindow_Loaded;
        DpiChanged += MainWindow_DpiChanged;
        SystemEvents.DisplaySettingsChanged += SystemEvents_DisplaySettingsChanged;
        Closed += MainWindow_Closed;
    }

    public FlyoutWindow EnsureFlyout()
    {
        if (_flyout is null)
        {
            _flyout = new FlyoutWindow(
                _viewModel,
                onMouseEnter: CancelHoverAndEdgeTimers,
                onMouseLeave: ScheduleFlyoutClose,
                onTogglePin: TogglePinExpanded,
                onToggleTopmost: ToggleTopmost,
                onRequestExit: _requestExit);
            _flyout.Topmost = Topmost;
            _flyout.Opacity = Math.Clamp(_settings.Opacity + 0.04, 0.55, 1.0);
        }
        return _flyout;
    }

    public bool IsFlyoutVisible => _flyout is not null && _flyout.IsVisible;
    public bool IsEdgeHidden => _isEdgeHidden;
    public DockedEdge CurrentDockedEdge => _dockedEdge;

    public void ShowFlyout()
    {
        if (_isHiddenByFullscreen || !IsVisible) return;
        if (_isEdgeHidden)
        {
            RevealFromEdge(animate: false);
        }
        _edgeHideTimer.Stop();
        _viewModel.RefreshFlyoutFromLatest();
        var flyout = EnsureFlyout();
        flyout.Topmost = Topmost;
        flyout.Opacity = Math.Clamp(_settings.Opacity + 0.04, 0.55, 1.0);
        PositionFlyout(flyout);
        if (!flyout.IsVisible)
        {
            flyout.Show();
        }
    }

    public void HideFlyout()
    {
        _hoverOpenTimer.Stop();
        _hoverCloseTimer.Stop();
        if (_flyout is not null && _flyout.IsVisible)
        {
            _flyout.Hide();
        }
    }

    public void ApplySettingsToWindow()
    {
        Opacity = Math.Clamp(_settings.Opacity, 0.35, 1.0);
        Topmost = _settings.Topmost;
        _viewModel.IsTopmost = _settings.Topmost;
        _viewModel.IsPinned = _settings.PinExpanded;
        if (_flyout is not null)
        {
            _flyout.Topmost = Topmost;
            _flyout.Opacity = Math.Clamp(_settings.Opacity + 0.04, 0.55, 1.0);
        }
    }

    public void ResetToDefaultCorner()
    {
        CancelEdgeAnimation();
        _isEdgeHidden = false;
        RootCard.BorderBrush = NormalBorderBrush;

        var (all, primary) = MonitorHelper.GetMonitorWorkAreasInDips(this);
        var (w, h) = GetValidWindowDimensions();
        double margin = _settings.AutoHideOnEdge ? 0.0 : 14.0;
        double left = primary.Right - w - margin;
        double top = primary.Bottom - h - 24.0;
        (left, top) = WindowPlacementHelper.ClampToSingleRect(left, top, w, h, primary, margin: 0.0);

        Left = left;
        Top = top;
        _revealedLeft = left;
        _revealedTop = top;
        _revealedWidth = w;
        _revealedHeight = h;
        _dockedEdge = WindowPlacementHelper.DetectDockedEdge(left, top, w, h, primary, all);

        _settings.WindowLeft = _revealedLeft;
        _settings.WindowTop = _revealedTop;
        _saveSettings();

        if (IsFlyoutVisible && _flyout is not null)
        {
            PositionFlyout(_flyout);
        }

        ScheduleEdgeHide();
    }

    public void BringToFrontAndRescue()
    {
        _isHiddenByFullscreen = false;
        if (_isEdgeHidden)
        {
            RevealFromEdge(animate: true);
        }
        else
        {
            ClampPositionIntoVisibleMonitors();
        }

        if (!IsVisible)
        {
            Show();
        }
        Activate();
    }

    public void SetFullscreenHidden(bool shouldHide)
    {
        if (!_settings.HideOnFullscreen)
        {
            shouldHide = false;
        }

        if (_isHiddenByFullscreen == shouldHide) return;
        _isHiddenByFullscreen = shouldHide;

        if (shouldHide)
        {
            _edgeHideTimer.Stop();
            HideFlyout();
            Hide();
        }
        else
        {
            if (!_isEdgeHidden)
            {
                ClampPositionIntoVisibleMonitors();
            }
            Show();
            if (_viewModel.IsPinned)
            {
                ShowFlyout();
            }
            else
            {
                ScheduleEdgeHide();
            }
        }
    }

    public void SetOpacityLevel(double opacity)
    {
        _settings.Opacity = Math.Clamp(opacity, 0.35, 1.0);
        ApplySettingsToWindow();
        _saveSettings();
    }

    public void ToggleTopmost()
    {
        _settings.Topmost = !_settings.Topmost;
        ApplySettingsToWindow();
        _saveSettings();
    }

    public void TogglePinExpanded()
    {
        _settings.PinExpanded = !_settings.PinExpanded;
        _viewModel.IsPinned = _settings.PinExpanded;
        _saveSettings();
        if (_viewModel.IsPinned)
        {
            ShowFlyout();
        }
        else if (!IsMouseOver && (_flyout is null || !_flyout.IsMouseOver))
        {
            HideFlyout();
            ScheduleEdgeHide();
        }
    }

    public void ToggleHideOnFullscreen()
    {
        _settings.HideOnFullscreen = !_settings.HideOnFullscreen;
        if (!_settings.HideOnFullscreen && _isHiddenByFullscreen)
        {
            SetFullscreenHidden(false);
        }
        _saveSettings();
    }

    public void ToggleSnapToEdge()
    {
        _settings.SnapToEdge = !_settings.SnapToEdge;
        _saveSettings();
    }

    public void ToggleAutoHideOnEdge()
    {
        _settings.AutoHideOnEdge = !_settings.AutoHideOnEdge;
        _saveSettings();

        if (!_settings.AutoHideOnEdge)
        {
            _edgeHideTimer.Stop();
            if (_isEdgeHidden)
            {
                RevealFromEdge(animate: true);
            }
        }
        else
        {
            RefreshDockedEdgeFromRevealedPosition();
            ScheduleEdgeHide();
        }
    }

    private void MainWindow_SourceInitialized(object? sender, EventArgs e)
    {
        MonitorHelper.ApplyToolWindowStyle(this);
    }

    private void MainWindow_Loaded(object sender, RoutedEventArgs e)
    {
        ApplySettingsToWindow();
        RestoreAndClampPosition();
        if (_settings.PinExpanded)
        {
            ShowFlyout();
        }
        else
        {
            ScheduleEdgeHide();
        }
    }

    private void MainWindow_DpiChanged(object sender, System.Windows.DpiChangedEventArgs e)
    {
        Dispatcher.BeginInvoke(ClampPositionIntoVisibleMonitors, DispatcherPriority.Background);
    }

    private void SystemEvents_DisplaySettingsChanged(object? sender, EventArgs e)
    {
        Dispatcher.BeginInvoke(ClampPositionIntoVisibleMonitors, DispatcherPriority.Background);
    }

    private void MainWindow_Closed(object? sender, EventArgs e)
    {
        SystemEvents.DisplaySettingsChanged -= SystemEvents_DisplaySettingsChanged;
        _hoverOpenTimer.Stop();
        _hoverCloseTimer.Stop();
        _edgeHideTimer.Stop();
        if (_flyout is not null)
        {
            _flyout.ForceClose();
            _flyout = null;
        }
        _requestExit();
    }

    private (double Width, double Height) GetValidWindowDimensions()
    {
        double w = ActualWidth > 0 ? ActualWidth : Width;
        if (double.IsNaN(w) || double.IsInfinity(w) || w <= 0)
        {
            w = _revealedWidth > 0 ? _revealedWidth : 0.0;
        }

        double h = ActualHeight > 0 ? ActualHeight : Height;
        if (double.IsNaN(h) || double.IsInfinity(h) || h <= 0)
        {
            h = _revealedHeight > 0 ? _revealedHeight : 0.0;
        }

        return (w, h);
    }

    private void RestoreAndClampPosition()
    {
        var (all, primary) = MonitorHelper.GetMonitorWorkAreasInDips(this);
        var (w, h) = GetValidWindowDimensions();
        if (_settings.WindowLeft.HasValue && _settings.WindowTop.HasValue)
        {
            var (left, top) = WindowPlacementHelper.ClampToWorkAreas(
                _settings.WindowLeft.Value,
                _settings.WindowTop.Value,
                w,
                h,
                all,
                primary);
            Left = left;
            Top = top;
        }
        else
        {
            // Default: dock flush to right edge (lower right) so Huorong-style edge auto-hide works naturally out of the box.
            double left = primary.Right - w;
            double top = primary.Bottom - h - 24.0;
            (left, top) = WindowPlacementHelper.ClampToSingleRect(left, top, w, h, primary, margin: 0.0);
            Left = left;
            Top = top;
        }

        _revealedLeft = Left;
        _revealedTop = Top;
        _revealedWidth = w;
        _revealedHeight = h;
        RefreshDockedEdgeFromRevealedPosition();
    }

    private void ClampPositionIntoVisibleMonitors()
    {
        CancelEdgeAnimation();
        _isEdgeHidden = false;
        RootCard.BorderBrush = NormalBorderBrush;

        var (all, primary) = MonitorHelper.GetMonitorWorkAreasInDips(this);
        var (w, h) = GetValidWindowDimensions();
        double baseL = _revealedLeft != 0 || _revealedTop != 0 ? _revealedLeft : Left;
        double baseT = _revealedLeft != 0 || _revealedTop != 0 ? _revealedTop : Top;
        var (left, top) = WindowPlacementHelper.ClampToWorkAreas(baseL, baseT, w, h, all, primary);
        Left = left;
        Top = top;
        _revealedLeft = left;
        _revealedTop = top;
        _revealedWidth = w;
        _revealedHeight = h;
        RefreshDockedEdgeFromRevealedPosition();

        if (IsFlyoutVisible && _flyout is not null)
        {
            PositionFlyout(_flyout);
        }
    }

    private void RefreshDockedEdgeFromRevealedPosition()
    {
        var (all, _) = MonitorHelper.GetMonitorWorkAreasInDips(this);
        var (w, h) = GetValidWindowDimensions();
        var mon = MonitorHelper.GetMonitorWorkAreaForRect(this, _revealedLeft, _revealedTop, w, h);
        _dockedEdge = WindowPlacementHelper.DetectDockedEdge(_revealedLeft, _revealedTop, w, h, mon, all);
    }

    private void PositionFlyout(FlyoutWindow flyout)
    {
        var (anchorW, anchorH) = GetValidWindowDimensions();
        double flyW = flyout.ActualWidth > 0 ? flyout.ActualWidth : flyout.Width;
        double flyH = flyout.ActualHeight > 0 ? flyout.ActualHeight : flyout.Height;

        double anchorL = _isEdgeHidden ? _revealedLeft : Left;
        double anchorT = _isEdgeHidden ? _revealedTop : Top;
        var workArea = MonitorHelper.GetMonitorWorkAreaForRect(this, anchorL, anchorT, anchorW, anchorH);

        var (left, top) = WindowPlacementHelper.ComputeFlyoutPosition(
            new RectD(anchorL, anchorT, anchorW, anchorH),
            flyW,
            flyH,
            workArea);

        flyout.Left = left;
        flyout.Top = top;
    }

    private void RootCard_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ClickCount == 2)
        {
            TogglePinExpanded();
            return;
        }

        if (_isEdgeHidden)
        {
            RevealFromEdge(animate: false);
        }

        CancelEdgeAnimation();
        _isDragging = true;
        _hoverOpenTimer.Stop();
        _edgeHideTimer.Stop();
        try
        {
            DragMove();
        }
        catch
        {
            // Ignore drag cancel when mouse released abruptly.
        }
        finally
        {
            _isDragging = false;
            FinishDragSnapAndSave();
        }
    }

    private void RootCard_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_isDragging)
        {
            _isDragging = false;
            FinishDragSnapAndSave();
        }
    }

    private void FinishDragSnapAndSave()
    {
        var (all, primary) = MonitorHelper.GetMonitorWorkAreasInDips(this);
        var (w, h) = GetValidWindowDimensions();
        var (clampedL, clampedT) = WindowPlacementHelper.ClampToWorkAreas(Left, Top, w, h, all, primary);

        if (_settings.SnapToEdge)
        {
            var mon = MonitorHelper.GetMonitorWorkAreaForRect(this, clampedL, clampedT, w, h);
            double edgeMargin = _settings.AutoHideOnEdge ? 0.0 : 6.0;
            (clampedL, clampedT) = WindowPlacementHelper.SnapToEdges(clampedL, clampedT, w, h, mon, snapDistance: 16.0, edgeMargin: edgeMargin);
        }

        Left = clampedL;
        Top = clampedT;
        _revealedLeft = clampedL;
        _revealedTop = clampedT;
        _revealedWidth = w;
        _revealedHeight = h;
        _isEdgeHidden = false;
        RootCard.BorderBrush = NormalBorderBrush;
        RefreshDockedEdgeFromRevealedPosition();

        _settings.WindowLeft = _revealedLeft;
        _settings.WindowTop = _revealedTop;
        _saveSettings();

        if (IsFlyoutVisible && _flyout is not null)
        {
            PositionFlyout(_flyout);
        }

        ScheduleEdgeHide();
    }

    private void Window_MouseEnter(object sender, System.Windows.Input.MouseEventArgs e)
    {
        if (_isDragging) return;
        _hoverCloseTimer.Stop();
        _edgeHideTimer.Stop();

        if (_isEdgeHidden)
        {
            RevealFromEdge(animate: true);
        }

        if (!IsFlyoutVisible)
        {
            _hoverOpenTimer.Start();
        }
    }

    private void Window_MouseLeave(object sender, System.Windows.Input.MouseEventArgs e)
    {
        _hoverOpenTimer.Stop();
        if (IsFlyoutVisible)
        {
            ScheduleFlyoutClose();
        }
        else
        {
            ScheduleEdgeHide();
        }
    }

    private void CancelHoverAndEdgeTimers()
    {
        _hoverCloseTimer.Stop();
        _edgeHideTimer.Stop();
    }

    private void ScheduleFlyoutClose()
    {
        if (_viewModel.IsPinned) return;
        _hoverCloseTimer.Stop();
        _hoverCloseTimer.Start();
    }

    private void ScheduleEdgeHide()
    {
        if (!_settings.AutoHideOnEdge || _dockedEdge == DockedEdge.None || _isEdgeHidden)
        {
            return;
        }
        if (_isDragging || _isContextMenuOpen || _viewModel.IsPinned || IsFlyoutVisible || IsMouseOver)
        {
            return;
        }

        _edgeHideTimer.Stop();
        _edgeHideTimer.Start();
    }

    private void TryHideToEdge()
    {
        if (!_settings.AutoHideOnEdge || _dockedEdge == DockedEdge.None || _isEdgeHidden)
        {
            return;
        }
        if (_isDragging || _isContextMenuOpen || _viewModel.IsPinned || IsFlyoutVisible || IsMouseOver)
        {
            return;
        }

        var (w, h) = GetValidWindowDimensions();
        _revealedLeft = Left;
        _revealedTop = Top;
        _revealedWidth = w;
        _revealedHeight = h;

        var mon = MonitorHelper.GetMonitorWorkAreaForRect(this, _revealedLeft, _revealedTop, w, h);
        var (hiddenL, hiddenT) = WindowPlacementHelper.ComputeEdgeHiddenPosition(
            _revealedLeft, _revealedTop, w, h, mon, _dockedEdge, peekDip: 6.0);

        _isEdgeHidden = true;
        RootCard.BorderBrush = PeekBorderBrush;
        AnimateWindowPosition(hiddenL, hiddenT, durationMs: 180);
    }

    private void RevealFromEdge(bool animate)
    {
        if (!_isEdgeHidden) return;
        var (w, h) = GetValidWindowDimensions();
        var mon = MonitorHelper.GetMonitorWorkAreaForRect(this, _revealedLeft, _revealedTop, w, h);
        var (revL, revT) = WindowPlacementHelper.ComputeEdgeRevealedPosition(
            _revealedLeft, _revealedTop, w, h, mon, _dockedEdge);

        _revealedLeft = revL;
        _revealedTop = revT;
        _revealedWidth = w;
        _revealedHeight = h;
        _isEdgeHidden = false;
        RootCard.BorderBrush = NormalBorderBrush;

        if (animate)
        {
            AnimateWindowPosition(revL, revT, durationMs: 140);
        }
        else
        {
            CancelEdgeAnimation();
            Left = revL;
            Top = revT;
        }
    }

    private void AnimateWindowPosition(double targetLeft, double targetTop, int durationMs)
    {
        CancelEdgeAnimation();
        var ease = new CubicEase { EasingMode = EasingMode.EaseOut };

        if (Math.Abs(targetLeft - Left) > 0.5)
        {
            var animX = new DoubleAnimation(Left, targetLeft, TimeSpan.FromMilliseconds(durationMs))
            {
                EasingFunction = ease,
                FillBehavior = FillBehavior.HoldEnd
            };
            animX.Completed += (_, _) =>
            {
                BeginAnimation(LeftProperty, null);
                Left = targetLeft;
            };
            BeginAnimation(LeftProperty, animX);
        }
        else
        {
            Left = targetLeft;
        }

        if (Math.Abs(targetTop - Top) > 0.5)
        {
            var animY = new DoubleAnimation(Top, targetTop, TimeSpan.FromMilliseconds(durationMs))
            {
                EasingFunction = ease,
                FillBehavior = FillBehavior.HoldEnd
            };
            animY.Completed += (_, _) =>
            {
                BeginAnimation(TopProperty, null);
                Top = targetTop;
            };
            BeginAnimation(TopProperty, animY);
        }
        else
        {
            Top = targetTop;
        }
    }

    private void CancelEdgeAnimation()
    {
        double curL = Left;
        double curT = Top;
        BeginAnimation(LeftProperty, null);
        BeginAnimation(TopProperty, null);
        Left = curL;
        Top = curT;
    }

    private void WidgetContextMenu_Opened(object sender, RoutedEventArgs e)
    {
        _isContextMenuOpen = true;
        _edgeHideTimer.Stop();
        MenuPinExpanded.IsChecked = _settings.PinExpanded;
        MenuTopmost.IsChecked = _settings.Topmost;
        MenuHideFullscreen.IsChecked = _settings.HideOnFullscreen;
        MenuSnapEdge.IsChecked = _settings.SnapToEdge;
        MenuAutoHideEdge.IsChecked = _settings.AutoHideOnEdge;
    }

    private void WidgetContextMenu_Closed(object sender, RoutedEventArgs e)
    {
        _isContextMenuOpen = false;
        ScheduleEdgeHide();
    }

    private void MenuPinExpanded_Click(object sender, RoutedEventArgs e) => TogglePinExpanded();
    private void MenuTopmost_Click(object sender, RoutedEventArgs e) => ToggleTopmost();
    private void MenuHideFullscreen_Click(object sender, RoutedEventArgs e) => ToggleHideOnFullscreen();
    private void MenuSnapEdge_Click(object sender, RoutedEventArgs e) => ToggleSnapToEdge();
    private void MenuAutoHideEdge_Click(object sender, RoutedEventArgs e) => ToggleAutoHideOnEdge();
    private void MenuResetPosition_Click(object sender, RoutedEventArgs e) => ResetToDefaultCorner();
    private void MenuExit_Click(object sender, RoutedEventArgs e) => _requestExit();

    private void MenuOpacity_Click(object sender, RoutedEventArgs e)
    {
        if (sender is System.Windows.Controls.MenuItem mi && mi.Tag is string tag &&
            double.TryParse(tag, CultureInfo.InvariantCulture, out double val))
        {
            SetOpacityLevel(val);
        }
    }

    private static SolidColorBrush Freeze(System.Windows.Media.Color color)
    {
        var b = new SolidColorBrush(color);
        b.Freeze();
        return b;
    }
}
