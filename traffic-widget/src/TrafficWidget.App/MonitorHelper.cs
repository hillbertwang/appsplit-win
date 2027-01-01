using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using TrafficWidget.Core;

namespace TrafficWidget.App;

public static class MonitorHelper
{
    public static (IReadOnlyList<RectD> AllWorkAreas, RectD PrimaryWorkArea) GetMonitorWorkAreasInDips(Window? referenceWindow)
    {
        var (scaleX, scaleY) = GetWindowDpiScale(referenceWindow);
        var list = new List<RectD>();
        RectD? primary = null;

        try
        {
            NativeMethods.EnumDisplayMonitors(
                IntPtr.Zero,
                IntPtr.Zero,
                (IntPtr hMon, IntPtr _, ref NativeMethods.RECT _, IntPtr _) =>
                {
                    var mi = new NativeMethods.MONITORINFO { cbSize = Marshal.SizeOf<NativeMethods.MONITORINFO>() };
                    if (NativeMethods.GetMonitorInfo(hMon, ref mi))
                    {
                        var workDip = new RectD(
                            mi.rcWork.Left / scaleX,
                            mi.rcWork.Top / scaleY,
                            mi.rcWork.Width / scaleX,
                            mi.rcWork.Height / scaleY);
                        list.Add(workDip);
                        if ((mi.dwFlags & 1) != 0) // MONITORINFOF_PRIMARY
                        {
                            primary = workDip;
                        }
                    }
                    return true;
                },
                IntPtr.Zero);
        }
        catch
        {
            // Fall back to SystemParameters.WorkArea below.
        }

        RectD fallbackPrimary = new(
            SystemParameters.WorkArea.Left,
            SystemParameters.WorkArea.Top,
            SystemParameters.WorkArea.Width,
            SystemParameters.WorkArea.Height);

        if (list.Count == 0)
        {
            list.Add(fallbackPrimary);
        }

        return (list, primary ?? list[0]);
    }

    public static RectD GetMonitorWorkAreaForRect(
        Window? referenceWindow,
        double left,
        double top,
        double width,
        double height)
    {
        var (all, primary) = GetMonitorWorkAreasInDips(referenceWindow);
        return WindowPlacementHelper.SelectMonitorWorkArea(left, top, width, height, all, primary);
    }

    public static RectD GetMonitorWorkAreaForWindow(Window window)
    {
        double w = window.ActualWidth > 0 ? window.ActualWidth : window.Width;
        double h = window.ActualHeight > 0 ? window.ActualHeight : window.Height;
        return GetMonitorWorkAreaForRect(window, window.Left, window.Top, w, h);
    }

    public static (double ScaleX, double ScaleY) GetWindowDpiScale(Window? window)
    {
        try
        {
            if (window is not null)
            {
                var source = PresentationSource.FromVisual(window);
                if (source?.CompositionTarget is not null)
                {
                    Matrix m = source.CompositionTarget.TransformToDevice;
                    if (m.M11 > 0.1 && m.M22 > 0.1)
                    {
                        return (m.M11, m.M22);
                    }
                }
            }
        }
        catch
        {
            // Fall back to primary monitor DPI.
        }

        return (1.0, 1.0);
    }

    public static void ApplyToolWindowStyle(Window window)
    {
        try
        {
            IntPtr hwnd = new WindowInteropHelper(window).Handle;
            if (hwnd == IntPtr.Zero) return;
            long exStyle = NativeMethods.GetWindowLongPtr(hwnd, NativeMethods.GWL_EXSTYLE).ToInt64();
            exStyle |= NativeMethods.WS_EX_TOOLWINDOW;
            exStyle &= ~NativeMethods.WS_EX_APPWINDOW;
            NativeMethods.SetWindowLongPtr(hwnd, NativeMethods.GWL_EXSTYLE, new IntPtr(exStyle));
        }
        catch
        {
            // Best-effort hide from Alt+Tab.
        }
    }
}
