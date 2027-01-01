using System.Windows;
using System.Windows.Input;
using System.Windows.Media;

namespace TrafficWidget.App;

public partial class FlyoutWindow : Window
{
    private static readonly SolidColorBrush ActiveTabBg = Freeze(System.Windows.Media.Color.FromRgb(42, 42, 50));
    private static readonly SolidColorBrush ActiveTabBorder = Freeze(System.Windows.Media.Color.FromRgb(74, 74, 86));
    private static readonly SolidColorBrush ActiveTabFg = Freeze(System.Windows.Media.Color.FromRgb(244, 244, 245));
    private static readonly SolidColorBrush InactiveTabBg = Freeze(System.Windows.Media.Color.FromArgb(0, 0, 0, 0));
    private static readonly SolidColorBrush InactiveTabBorder = Freeze(System.Windows.Media.Color.FromArgb(0, 0, 0, 0));
    private static readonly SolidColorBrush InactiveTabFg = Freeze(System.Windows.Media.Color.FromRgb(161, 161, 170));

    private readonly MainViewModel _viewModel;
    private readonly Action _onMouseEnter;
    private readonly Action _onMouseLeave;
    private readonly Action _onTogglePin;
    private readonly Action _onToggleTopmost;
    private readonly Action _onRequestExit;
    private bool _allowClose;

    public FlyoutWindow(
        MainViewModel viewModel,
        Action onMouseEnter,
        Action onMouseLeave,
        Action onTogglePin,
        Action onToggleTopmost,
        Action onRequestExit)
    {
        InitializeComponent();
        _viewModel = viewModel;
        _onMouseEnter = onMouseEnter;
        _onMouseLeave = onMouseLeave;
        _onTogglePin = onTogglePin;
        _onToggleTopmost = onToggleTopmost;
        _onRequestExit = onRequestExit;
        DataContext = _viewModel;

        SourceInitialized += (_, _) => MonitorHelper.ApplyToolWindowStyle(this);
        Closing += (_, e) =>
        {
            if (!_allowClose)
            {
                e.Cancel = true;
                Hide();
            }
        };

        UpdateTabStyles();
    }

    public void ForceClose()
    {
        _allowClose = true;
        Close();
    }

    public void SelectTab(int index)
    {
        _viewModel.SelectedTabIndex = index;
        UpdateTabStyles();
    }

    private void Flyout_MouseEnter(object sender, System.Windows.Input.MouseEventArgs e) => _onMouseEnter();
    private void Flyout_MouseLeave(object sender, System.Windows.Input.MouseEventArgs e) => _onMouseLeave();
    private void BtnPin_Click(object sender, RoutedEventArgs e) => _onTogglePin();
    private void BtnTopmost_Click(object sender, RoutedEventArgs e) => _onToggleTopmost();
    private void BtnExit_Click(object sender, RoutedEventArgs e) => _onRequestExit();

    private void BtnTabLive_Click(object sender, RoutedEventArgs e) => SelectTab(0);
    private void BtnTabHistory_Click(object sender, RoutedEventArgs e) => SelectTab(1);
    private void BtnTabMethod_Click(object sender, RoutedEventArgs e) => SelectTab(2);

    private void AppRowHeader_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (sender is FrameworkElement fe && fe.DataContext is AppRowViewModel row)
        {
            _viewModel.ToggleAppExpanded(row);
        }
    }

    private void UpdateTabStyles()
    {
        SetTabButton(BtnTabLive, _viewModel.SelectedTabIndex == 0);
        SetTabButton(BtnTabHistory, _viewModel.SelectedTabIndex == 1);
        SetTabButton(BtnTabMethod, _viewModel.SelectedTabIndex == 2);
    }

    private static void SetTabButton(System.Windows.Controls.Button btn, bool active)
    {
        btn.Background = active ? ActiveTabBg : InactiveTabBg;
        btn.BorderBrush = active ? ActiveTabBorder : InactiveTabBorder;
        btn.Foreground = active ? ActiveTabFg : InactiveTabFg;
        btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
    }

    private static SolidColorBrush Freeze(System.Windows.Media.Color color)
    {
        var b = new SolidColorBrush(color);
        b.Freeze();
        return b;
    }
}
