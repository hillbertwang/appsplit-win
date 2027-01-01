using System.Text.RegularExpressions;

namespace TrafficWidget.Core;

public static class NicClassifier
{
    private static readonly Regex TunTapWordRegex = new(
        @"\b(?:tun|tap)\b",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant | RegexOptions.Compiled);

    private static readonly string[] ExcludedNameTokens =
    [
        "appsplit",
        "vmware",
        "vmnet",
        "vethernet",
        "wsl",
        "hyper-v",
        "wintun",
        "sing-tun",
        "cfw-tap",
        "tap-windows",
        "tap-win32",
        "tun/tap",
        "utun",
        "vnic",
        "npcap",
        "openvpn",
        "softether",
        "mihomo",
        "clash",
        "virtual network",
        "tailscale",
        "zerotier",
        "virtualbox",
        "vboxnet",
        "radmin",
        "hamachi",
        "wireguard",
        "loopback",
        "bluetooth",
        "蓝牙",
        "teredo",
        "isatap",
        "6to4",
        "miniport"
    ];

    private static readonly string[] ExcludedDescriptionTokens =
    [
        "sing-tun",
        "wintun",
        "tap-windows",
        "tap-win32",
        "tun/tap",
        "utun",
        "vnic",
        "npcap",
        "openvpn",
        "softether",
        "mihomo",
        "clash",
        "virtual network",
        "vmware",
        "virtual ethernet",
        "hyper-v",
        "virtualbox",
        "loopback",
        "tunnel",
        "bluetooth",
        "personal area network",
        "wireguard",
        "tailscale",
        "zerotier",
        "microsoft wi-fi direct",
        "wan miniport",
        "kernel debug",
        "vpn",
        "virtual adapter"
    ];

    public static bool IsExcludedVirtualOrTunnel(NicAdapterSample sample)
    {
        if (sample is null) return true;

        var type = sample.InterfaceType ?? string.Empty;
        if (type.Equals("Loopback", StringComparison.OrdinalIgnoreCase) ||
            type.Equals("Tunnel", StringComparison.OrdinalIgnoreCase) ||
            type.Equals("Ppp", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        var name = sample.Name ?? string.Empty;
        var desc = sample.Description ?? string.Empty;

        foreach (var token in ExcludedNameTokens)
        {
            if (name.Contains(token, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        foreach (var token in ExcludedDescriptionTokens)
        {
            if (desc.Contains(token, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        if (TunTapWordRegex.IsMatch(name) || TunTapWordRegex.IsMatch(desc))
        {
            return true;
        }

        return false;
    }

    public static bool IsLikelyWifi(NicAdapterSample sample)
    {
        if (IsExcludedVirtualOrTunnel(sample)) return false;

        if (string.Equals(sample.InterfaceType, "Wireless80211", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        var combined = $"{sample.Name} {sample.Description}";
        return combined.Contains("wi-fi", StringComparison.OrdinalIgnoreCase) ||
               combined.Contains("wifi", StringComparison.OrdinalIgnoreCase) ||
               combined.Contains("wlan", StringComparison.OrdinalIgnoreCase) ||
               combined.Contains("wireless", StringComparison.OrdinalIgnoreCase);
    }

    public static bool IsLikelyWiredEthernet(NicAdapterSample sample)
    {
        if (IsExcludedVirtualOrTunnel(sample)) return false;
        if (IsLikelyWifi(sample)) return false;

        if (string.Equals(sample.InterfaceType, "Ethernet", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(sample.InterfaceType, "GigabitEthernet", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(sample.InterfaceType, "FastEthernetT", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        var combined = $"{sample.Name} {sample.Description}";
        return combined.Contains("ethernet", StringComparison.OrdinalIgnoreCase) ||
               combined.Contains("以太网", StringComparison.OrdinalIgnoreCase) ||
               combined.Contains("gbe", StringComparison.OrdinalIgnoreCase) ||
               combined.Contains("realtek pcie", StringComparison.OrdinalIgnoreCase);
    }

    public static (NicAdapterSample? Wifi, NicAdapterSample? Wired) SelectPhysicalAdapters(
        IReadOnlyList<NicAdapterSample> allAdapters,
        NicPreferredBinding? preferred)
    {
        var physical = allAdapters
            .Where(a => !IsExcludedVirtualOrTunnel(a))
            .ToList();

        var wifi = FindPreferred(physical, preferred?.WifiGuid, preferred?.WifiAlias)
            ?? physical.Where(IsLikelyWifi).OrderByDescending(a => a.IsUp).FirstOrDefault();

        var wired = FindPreferred(physical, preferred?.WiredGuid, preferred?.WiredAlias, excludeId: wifi?.Id)
            ?? physical.Where(a => a.Id != wifi?.Id && IsLikelyWiredEthernet(a))
                       .OrderByDescending(a => a.IsUp)
                       .FirstOrDefault();

        return (wifi, wired);
    }

    private static NicAdapterSample? FindPreferred(
        IReadOnlyList<NicAdapterSample> physical,
        string? preferredGuid,
        string? preferredAlias,
        string? excludeId = null)
    {
        if (!string.IsNullOrWhiteSpace(preferredGuid))
        {
            var byGuid = physical.FirstOrDefault(a =>
                a.Id != excludeId &&
                string.Equals(NormalizeGuid(a.Id), NormalizeGuid(preferredGuid), StringComparison.OrdinalIgnoreCase));
            if (byGuid is not null) return byGuid;
        }

        if (!string.IsNullOrWhiteSpace(preferredAlias))
        {
            var byAlias = physical.FirstOrDefault(a =>
                a.Id != excludeId &&
                string.Equals(a.Name?.Trim(), preferredAlias.Trim(), StringComparison.OrdinalIgnoreCase));
            if (byAlias is not null) return byAlias;
        }

        return null;
    }

    private static string NormalizeGuid(string value)
    {
        return value.Trim().Trim('{', '}');
    }
}
