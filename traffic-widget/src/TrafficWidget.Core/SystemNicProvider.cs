using System.Net.NetworkInformation;

namespace TrafficWidget.Core;

public static class SystemNicProvider
{
    public static IReadOnlyList<NicAdapterSample> CaptureAdapters()
    {
        var list = new List<NicAdapterSample>();
        NetworkInterface[] interfaces;
        try
        {
            interfaces = NetworkInterface.GetAllNetworkInterfaces();
        }
        catch
        {
            return list;
        }

        foreach (var nic in interfaces)
        {
            try
            {
                long rx = 0;
                long tx = 0;
                bool isUp = nic.OperationalStatus == OperationalStatus.Up;
                if (isUp)
                {
                    var stats = nic.GetIPStatistics();
                    rx = Math.Max(0L, stats.BytesReceived);
                    tx = Math.Max(0L, stats.BytesSent);
                }

                list.Add(new NicAdapterSample(
                    Id: nic.Id ?? string.Empty,
                    Name: nic.Name ?? string.Empty,
                    Description: nic.Description ?? string.Empty,
                    InterfaceType: nic.NetworkInterfaceType.ToString(),
                    IsUp: isUp,
                    BytesReceived: rx,
                    BytesSent: tx,
                    SpeedBitsPerSecond: nic.Speed));
            }
            catch
            {
                // Skip transient or inaccessible adapters cleanly without breaking UI.
            }
        }

        return list;
    }
}
