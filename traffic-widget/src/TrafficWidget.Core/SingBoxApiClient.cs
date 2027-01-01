using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text.Json;

namespace TrafficWidget.Core;

public sealed record ConnectionsFetchResult(
    bool Success,
    ApiHealthState HealthState,
    string ErrorMessage,
    IReadOnlyList<RawConnectionRecord> Connections);

public sealed class SingBoxApiClient : IDisposable
{
    private readonly HttpClient _http;
    private readonly TimeSpan _requestTimeout;
    private readonly bool _ownsHttp;

    public SingBoxApiClient(HttpMessageHandler? customHandler = null, TimeSpan? timeout = null)
    {
        var handler = customHandler ?? new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            UseProxy = false,
            Proxy = null,
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
            ConnectTimeout = TimeSpan.FromMilliseconds(1200)
        };

        _requestTimeout = timeout ?? TimeSpan.FromMilliseconds(1800);
        _http = new HttpClient(handler, disposeHandler: customHandler is null)
        {
            Timeout = Timeout.InfiniteTimeSpan
        };
        _ownsHttp = true;
    }

    public async Task<ConnectionsFetchResult> FetchConnectionsAsync(
        SingBoxApiConfig config,
        CancellationToken cancellationToken = default)
    {
        if (!SingBoxConfigReader.IsStrictLoopbackHost(config.ConnectionsEndpoint.Host))
        {
            return new ConnectionsFetchResult(
                false,
                ApiHealthState.LoopbackViolation,
                "安全拦截：拒绝向非回环地址请求 /connections",
                []);
        }

        using var request = new HttpRequestMessage(HttpMethod.Get, config.ConnectionsEndpoint);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", config.Secret);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutCts.CancelAfter(_requestTimeout);
        var effectiveCt = timeoutCts.Token;

        try
        {
            using var response = await _http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, effectiveCt)
                .ConfigureAwait(false);

            if ((int)response.StatusCode >= 300 && (int)response.StatusCode < 400)
            {
                return new ConnectionsFetchResult(
                    false,
                    ApiHealthState.LoopbackViolation,
                    "安全拦截：控制接口返回重定向，已拒绝跟随",
                    []);
            }

            if (response.StatusCode == HttpStatusCode.Unauthorized || response.StatusCode == HttpStatusCode.Forbidden)
            {
                return new ConnectionsFetchResult(
                    false,
                    ApiHealthState.Unauthorized,
                    "控制接口认证失败（请核对分流配置是否已轮换）",
                    []);
            }

            if (!response.IsSuccessStatusCode)
            {
                return new ConnectionsFetchResult(
                    false,
                    ApiHealthState.Error,
                    $"控制接口返回 HTTP {(int)response.StatusCode}",
                    []);
            }

            await using var stream = await response.Content.ReadAsStreamAsync(effectiveCt).ConfigureAwait(false);
            var parsed = await ParseConnectionsJsonAsync(stream, effectiveCt).ConfigureAwait(false);
            return new ConnectionsFetchResult(true, ApiHealthState.Healthy, string.Empty, parsed);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            return new ConnectionsFetchResult(false, ApiHealthState.EngineOffline, "分流接口响应超时（引擎可能繁忙或未运行）", []);
        }
        catch (HttpRequestException)
        {
            return new ConnectionsFetchResult(false, ApiHealthState.EngineOffline, "分流引擎控制接口不可达（可能已停止）", []);
        }
        catch (JsonException)
        {
            return new ConnectionsFetchResult(false, ApiHealthState.Error, "分流连接数据解析失败", []);
        }
        catch
        {
            return new ConnectionsFetchResult(false, ApiHealthState.Error, "读取分流连接时发生异常", []);
        }
    }

    public static async Task<IReadOnlyList<RawConnectionRecord>> ParseConnectionsJsonAsync(
        Stream utf8Stream,
        CancellationToken cancellationToken = default)
    {
        using var doc = await JsonDocument.ParseAsync(utf8Stream, cancellationToken: cancellationToken).ConfigureAwait(false);
        return ParseConnectionsDocument(doc);
    }

    public static IReadOnlyList<RawConnectionRecord> ParseConnectionsJson(Stream utf8Stream)
    {
        using var doc = JsonDocument.Parse(utf8Stream);
        return ParseConnectionsDocument(doc);
    }

    public static IReadOnlyList<RawConnectionRecord> ParseConnectionsJson(string json)
    {
        using var doc = JsonDocument.Parse(json);
        return ParseConnectionsDocument(doc);
    }

    private static IReadOnlyList<RawConnectionRecord> ParseConnectionsDocument(JsonDocument doc)
    {
        var result = new List<RawConnectionRecord>();
        if (doc.RootElement.ValueKind != JsonValueKind.Object ||
            !doc.RootElement.TryGetProperty("connections", out var connsEl) ||
            connsEl.ValueKind != JsonValueKind.Array)
        {
            return result;
        }

        foreach (var item in connsEl.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object) continue;

            string id = ReadString(item, "id");
            if (string.IsNullOrWhiteSpace(id)) continue;

            long download = ReadInt64(item, "download");
            long upload = ReadInt64(item, "upload");
            DateTimeOffset? startUtc = ReadDateTimeOffset(item, "start");

            var chains = new List<string>();
            if (item.TryGetProperty("chains", out var chainsEl) && chainsEl.ValueKind == JsonValueKind.Array)
            {
                foreach (var c in chainsEl.EnumerateArray())
                {
                    if (c.ValueKind == JsonValueKind.String)
                    {
                        var val = c.GetString();
                        if (!string.IsNullOrWhiteSpace(val)) chains.Add(val);
                    }
                }
            }

            string processPath = string.Empty;
            string processName = string.Empty;
            string host = string.Empty;
            string destIp = string.Empty;
            string destPort = string.Empty;
            string sourceIp = string.Empty;
            string sourcePort = string.Empty;
            string network = string.Empty;

            if (item.TryGetProperty("metadata", out var meta) && meta.ValueKind == JsonValueKind.Object)
            {
                processPath = ReadString(meta, "processPath");
                processName = ReadString(meta, "process");
                host = ReadString(meta, "host");
                destIp = ReadString(meta, "destinationIP");
                destPort = ReadString(meta, "destinationPort");
                sourceIp = ReadString(meta, "sourceIP");
                sourcePort = ReadString(meta, "sourcePort");
                network = ReadString(meta, "network");
            }

            if (string.IsNullOrEmpty(processPath)) processPath = ReadString(item, "processPath");
            if (string.IsNullOrEmpty(host)) host = ReadString(item, "host");

            result.Add(new RawConnectionRecord(
                Id: id,
                ProcessPath: processPath,
                ProcessName: processName,
                Host: host,
                DestinationIp: destIp,
                DestinationPort: destPort,
                Network: network,
                Chains: chains,
                DownloadBytes: download,
                UploadBytes: upload,
                StartUtc: startUtc,
                SourceIp: sourceIp,
                SourcePort: sourcePort));
        }

        return result;
    }

    private static string ReadString(JsonElement obj, string name)
    {
        if (!obj.TryGetProperty(name, out var prop)) return string.Empty;
        return prop.ValueKind switch
        {
            JsonValueKind.String => prop.GetString() ?? string.Empty,
            JsonValueKind.Number => prop.GetRawText(),
            _ => string.Empty
        };
    }

    private static long ReadInt64(JsonElement obj, string name)
    {
        if (!obj.TryGetProperty(name, out var prop)) return 0L;
        if (prop.ValueKind == JsonValueKind.Number)
        {
            if (prop.TryGetInt64(out long l)) return l;
            if (prop.TryGetDouble(out double d)) return (long)Math.Max(0.0, d);
        }
        return 0L;
    }

    private static DateTimeOffset? ReadDateTimeOffset(JsonElement obj, string name)
    {
        string raw = ReadString(obj, name);
        if (string.IsNullOrWhiteSpace(raw)) return null;
        return DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var dto)
            ? dto.ToUniversalTime()
            : null;
    }

    public void Dispose()
    {
        if (_ownsHttp)
        {
            _http.Dispose();
        }
    }
}
