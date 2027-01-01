using System.Text;

namespace TrafficWidget.App;

public static class FullscreenDetector
{
    private static readonly HashSet<string> IgnoredShellClasses = new(StringComparer.OrdinalIgnoreCase)
    {
        "Progman",
        "WorkerW",
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "DV2ControlHost",
        "Windows.UI.Core.CoreWindow",
        "NotifyIconOverflowWindow"
    };

    public static bool IsOtherAppFullscreen(uint selfProcessId)
    {
        try
        {
            IntPtr fg = NativeMethods.GetForegroundWindow();
            if (fg == IntPtr.Zero || !NativeMethods.IsWindowVisible(fg) || NativeMethods.IsIconic(fg))
            {
                return false;
            }

            _ = NativeMethods.GetWindowThreadProcessId(fg, out uint fgPid);
            if (fgPid == selfProcessId || fgPid == 0)
            {
                return false;
            }

            var classNameBuf = new StringBuilder(128);
            int len = NativeMethods.GetClassName(fg, classNameBuf, classNameBuf.Capacity);
            if (len > 0 && IgnoredShellClasses.Contains(classNameBuf.ToString()))
            {
                return false;
            }

            if (!NativeMethods.GetWindowRect(fg, out var winRect))
            {
                return false;
            }

            IntPtr monitor = NativeMethods.MonitorFromWindow(fg, NativeMethods.MONITOR_DEFAULTTONEAREST);
            if (monitor == IntPtr.Zero)
            {
                return false;
            }

            var info = new NativeMethods.MONITORINFO { cbSize = System.Runtime.InteropServices.Marshal.SizeOf<NativeMethods.MONITORINFO>() };
            if (!NativeMethods.GetMonitorInfo(monitor, ref info))
            {
                return false;
            }

            const int tolerancePx = 2;
            bool coversMonitor =
                winRect.Left <= info.rcMonitor.Left + tolerancePx &&
                winRect.Top <= info.rcMonitor.Top + tolerancePx &&
                winRect.Right >= info.rcMonitor.Right - tolerancePx &&
                winRect.Bottom >= info.rcMonitor.Bottom - tolerancePx;

            return coversMonitor;
        }
        catch
        {
            return false;
        }
    }
}
