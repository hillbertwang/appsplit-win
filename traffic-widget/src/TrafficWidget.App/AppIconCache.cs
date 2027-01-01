using System.Collections.Concurrent;
using System.IO;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace TrafficWidget.App;

public sealed class AppIconCache
{
    private readonly ConcurrentDictionary<string, ImageSource> _cache = new(StringComparer.OrdinalIgnoreCase);
    private readonly ImageSource _fallbackIcon;

    public AppIconCache()
    {
        _fallbackIcon = CreateFallbackIcon();
    }

    public ImageSource GetIcon(string? processPath)
    {
        if (string.IsNullOrWhiteSpace(processPath))
        {
            return _fallbackIcon;
        }

        string key = processPath.Trim();
        return _cache.GetOrAdd(key, ExtractIconOrFallback);
    }

    private ImageSource ExtractIconOrFallback(string path)
    {
        try
        {
            if (!IsValidLocalExecutablePath(path))
            {
                return _fallbackIcon;
            }

            var largeIcons = new IntPtr[1];
            var smallIcons = new IntPtr[1];
            try
            {
                uint extracted = NativeMethods.ExtractIconEx(path, 0, largeIcons, smallIcons, 1);
                if (extracted > 0 && extracted != uint.MaxValue)
                {
                    IntPtr chosenIcon = smallIcons[0] != IntPtr.Zero ? smallIcons[0] : largeIcons[0];
                    if (chosenIcon != IntPtr.Zero)
                    {
                        var img = Imaging.CreateBitmapSourceFromHIcon(
                            chosenIcon,
                            Int32Rect.Empty,
                            BitmapSizeOptions.FromWidthAndHeight(18, 18));
                        img.Freeze();
                        return img;
                    }
                }
            }
            finally
            {
                if (smallIcons[0] != IntPtr.Zero)
                {
                    NativeMethods.DestroyIcon(smallIcons[0]);
                }

                if (largeIcons[0] != IntPtr.Zero && largeIcons[0] != smallIcons[0])
                {
                    NativeMethods.DestroyIcon(largeIcons[0]);
                }
            }
        }
        catch
        {
            // Fallback gracefully for protected Store paths or synthetic preview paths.
        }

        return _fallbackIcon;
    }

    private static bool IsValidLocalExecutablePath(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return false;
        }

        if (path.StartsWith(@"\\", StringComparison.Ordinal) ||
            path.StartsWith("//", StringComparison.Ordinal))
        {
            return false;
        }

        if (!Path.IsPathFullyQualified(path))
        {
            return false;
        }

        if (path.Length < 3 || !char.IsAsciiLetter(path[0]) || path[1] != ':' ||
            (path[2] != '\\' && path[2] != '/'))
        {
            return false;
        }

        if (!string.Equals(Path.GetExtension(path), ".exe", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        return File.Exists(path);
    }

    private static ImageSource CreateFallbackIcon()
    {
        var drawing = new DrawingGroup();
        drawing.Children.Add(new GeometryDrawing(
            new SolidColorBrush(System.Windows.Media.Color.FromRgb(45, 62, 88)),
            new System.Windows.Media.Pen(new SolidColorBrush(System.Windows.Media.Color.FromRgb(96, 165, 250)), 1.0),
            new RectangleGeometry(new Rect(1, 1, 14, 14), 3.5, 3.5)));
        drawing.Children.Add(new GeometryDrawing(
            new SolidColorBrush(System.Windows.Media.Color.FromRgb(148, 163, 184)),
            null,
            new EllipseGeometry(new System.Windows.Point(8, 8), 3.2, 3.2)));

        var image = new DrawingImage(drawing);
        image.Freeze();
        return image;
    }
}
