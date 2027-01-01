using System.Net;
using System.Text;
using System.Text.Json;

namespace TrafficWidget.Core;

public sealed record SingBoxApiConfig(
    Uri ConnectionsEndpoint,
    string Secret,
    DateTime LastWriteTimeUtc);

public sealed class SingBoxConfigReader
{
    private readonly string _networkSplitDir;
    private readonly object _sync = new();

    private DateTime _cachedSplitMtimeUtc = DateTime.MinValue;
    private SingBoxApiConfig? _cachedApiConfig;
    private ApiHealthState _cachedApiErrorState = ApiHealthState.ConfigMissing;
    private string _cachedApiErrorMessage = "未读取分流配置";

    private DateTime _cachedSettingsMtimeUtc = DateTime.MinValue;
    private NicPreferredBinding? _cachedNicBinding;

    public SingBoxConfigReader(string networkSplitDir)
    {
        _networkSplitDir = networkSplitDir;
    }

    public string SplitJsonPath => Path.Combine(_networkSplitDir, "split.json");
    public string SettingsJsonPath => Path.Combine(_networkSplitDir, "settings.json");
    public string StateDir => Path.Combine(_networkSplitDir, "state");

    public NicPreferredBinding? ReadPreferredNicBinding()
    {
        lock (_sync)
        {
            try
            {
                if (!File.Exists(SettingsJsonPath))
                {
                    _cachedNicBinding = null;
                    _cachedSettingsMtimeUtc = DateTime.MinValue;
                    return null;
                }

                DateTime mtime = File.GetLastWriteTimeUtc(SettingsJsonPath);
                if (_cachedNicBinding is not null && mtime == _cachedSettingsMtimeUtc)
                {
                    return _cachedNicBinding;
                }

                string raw = File.ReadAllText(SettingsJsonPath, Encoding.UTF8);
                using var doc = JsonDocument.Parse(raw);
                var root = doc.RootElement;

                _cachedNicBinding = new NicPreferredBinding(
                    WifiGuid: GetStringProp(root, "wifiGuid"),
                    WifiAlias: GetStringProp(root, "wifiAlias"),
                    WiredGuid: GetStringProp(root, "wiredGuid"),
                    WiredAlias: GetStringProp(root, "wiredAlias"));
                _cachedSettingsMtimeUtc = mtime;
                return _cachedNicBinding;
            }
            catch
            {
                return _cachedNicBinding;
            }
        }
    }

    public (SingBoxApiConfig? Config, ApiHealthState ErrorState, string ErrorMessage) ReadApiConfig()
    {
        lock (_sync)
        {
            if (!File.Exists(SplitJsonPath))
            {
                _cachedApiConfig = null;
                _cachedSplitMtimeUtc = DateTime.MinValue;
                return (null, ApiHealthState.ConfigMissing, "未找到 network-split\\split.json");
            }

            try
            {
                DateTime mtime = File.GetLastWriteTimeUtc(SplitJsonPath);
                if (mtime == _cachedSplitMtimeUtc)
                {
                    return (_cachedApiConfig, _cachedApiErrorState, _cachedApiErrorMessage);
                }

                string raw = File.ReadAllText(SplitJsonPath, Encoding.UTF8);
                using var doc = JsonDocument.Parse(raw);

                if (!doc.RootElement.TryGetProperty("experimental", out var exp) ||
                    !exp.TryGetProperty("clash_api", out var clashApi))
                {
                    return CacheError(mtime, ApiHealthState.ConfigMissing, "split.json 缺少 clash_api 配置");
                }

                string controller = GetStringProp(clashApi, "external_controller") ?? "127.0.0.1:37191";
                string? secret = GetStringProp(clashApi, "secret");

                if (!TryBuildLoopbackConnectionsUri(controller, out var endpoint, out var uriError))
                {
                    return CacheError(mtime, ApiHealthState.LoopbackViolation, uriError);
                }

                if (string.IsNullOrWhiteSpace(secret))
                {
                    return CacheError(mtime, ApiHealthState.ConfigMissing, "split.json 缺少控制接口凭据");
                }

                _cachedApiConfig = new SingBoxApiConfig(endpoint!, secret, mtime);
                _cachedSplitMtimeUtc = mtime;
                _cachedApiErrorState = ApiHealthState.Healthy;
                _cachedApiErrorMessage = string.Empty;
                return (_cachedApiConfig, ApiHealthState.Healthy, string.Empty);
            }
            catch
            {
                return (null, ApiHealthState.ConfigMissing, "读取 split.json 失败（格式异常或不可访问）");
            }
        }
    }

    public static bool TryBuildLoopbackConnectionsUri(string controller, out Uri? endpoint, out string error)
    {
        endpoint = null;
        error = string.Empty;

        string trimmed = (controller ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            error = "控制接口地址为空";
            return false;
        }

        string candidate = trimmed.Contains("://", StringComparison.Ordinal)
            ? trimmed
            : "http://" + trimmed;

        if (!Uri.TryCreate(candidate, UriKind.Absolute, out var baseUri))
        {
            error = "控制接口地址格式无效";
            return false;
        }

        if (!string.Equals(baseUri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase))
        {
            error = "控制接口仅允许本机 HTTP 回环访问";
            return false;
        }

        if (!IsStrictLoopbackHost(baseUri.Host))
        {
            error = "安全拦截：拒绝向非本机回环地址发送控制凭据";
            return false;
        }

        if (baseUri.Port <= 0 || baseUri.Port > 65535)
        {
            error = "控制接口端口无效";
            return false;
        }

        var builder = new UriBuilder(Uri.UriSchemeHttp, baseUri.Host, baseUri.Port, "/connections");
        endpoint = builder.Uri;
        return true;
    }

    public static bool IsStrictLoopbackHost(string host)
    {
        if (string.IsNullOrWhiteSpace(host)) return false;
        string clean = host.Trim().Trim('[', ']');
        if (clean.Equals("localhost", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        return IPAddress.TryParse(clean, out var ip) && IPAddress.IsLoopback(ip);
    }

    private (SingBoxApiConfig?, ApiHealthState, string) CacheError(DateTime mtime, ApiHealthState state, string msg)
    {
        _cachedApiConfig = null;
        _cachedSplitMtimeUtc = mtime;
        _cachedApiErrorState = state;
        _cachedApiErrorMessage = msg;
        return (null, state, msg);
    }

    private static string? GetStringProp(JsonElement elem, string name)
    {
        if (elem.ValueKind != JsonValueKind.Object) return null;
        if (!elem.TryGetProperty(name, out var prop)) return null;
        return prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;
    }
}
