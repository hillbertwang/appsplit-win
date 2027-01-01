using System.Globalization;

namespace TrafficWidget.Core;

public static class ByteRateFormatter
{
    private static readonly string[] SpeedUnits = ["B/s", "KB/s", "MB/s", "GB/s"];
    private static readonly string[] SizeUnits = ["B", "KB", "MB", "GB", "TB"];

    public static string FormatSpeed(double? bytesPerSecond, string unavailableText = "--")
    {
        if (!bytesPerSecond.HasValue || double.IsNaN(bytesPerSecond.Value) || double.IsInfinity(bytesPerSecond.Value))
        {
            return unavailableText;
        }

        double value = Math.Max(0.0, bytesPerSecond.Value);
        int unitIndex = 0;
        while (value >= 1024.0 && unitIndex < SpeedUnits.Length - 1)
        {
            value /= 1024.0;
            unitIndex++;
        }

        return unitIndex == 0
            ? string.Format(CultureInfo.InvariantCulture, "{0:0} {1}", value, SpeedUnits[unitIndex])
            : value >= 100.0
                ? string.Format(CultureInfo.InvariantCulture, "{0:0.0} {1}", value, SpeedUnits[unitIndex])
                : string.Format(CultureInfo.InvariantCulture, "{0:0.00} {1}", value, SpeedUnits[unitIndex]);
    }

    public static string FormatBytes(long bytes)
    {
        double value = Math.Max(0L, bytes);
        int unitIndex = 0;
        while (value >= 1024.0 && unitIndex < SizeUnits.Length - 1)
        {
            value /= 1024.0;
            unitIndex++;
        }

        return unitIndex == 0
            ? string.Format(CultureInfo.InvariantCulture, "{0:0} {1}", value, SizeUnits[unitIndex])
            : value >= 100.0
                ? string.Format(CultureInfo.InvariantCulture, "{0:0.0} {1}", value, SizeUnits[unitIndex])
                : string.Format(CultureInfo.InvariantCulture, "{0:0.00} {1}", value, SizeUnits[unitIndex]);
    }
}
