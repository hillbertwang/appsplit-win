using System.Globalization;
using System.Text;
using System.Text.Json;

namespace TrafficWidget.Core;

public sealed class TrafficHistoryStore
{
    private sealed class PersistedHistoryDocument
    {
        public int SchemaVersion { get; set; } = 1;
        public string? FirstRecordedAtIso { get; set; }
        public Dictionary<string, DailyTrafficRecord> Days { get; set; } = new(StringComparer.Ordinal);
    }

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase
    };

    private readonly string _filePath;
    private readonly object _sync = new();
    private PersistedHistoryDocument _doc = new();
    private bool _isDirty;

    public TrafficHistoryStore(string filePath)
    {
        _filePath = filePath;
        Load();
    }

    public void RecordSnapshot(DualNicSnapshot snapshot)
    {
        lock (_sync)
        {
            var localTime = snapshot.CapturedAt.ToLocalTime();
            string dayKey = localTime.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

            if (string.IsNullOrWhiteSpace(_doc.FirstRecordedAtIso))
            {
                _doc.FirstRecordedAtIso = localTime.ToString("O", CultureInfo.InvariantCulture);
                _isDirty = true;
            }

            if (!_doc.Days.TryGetValue(dayKey, out var record))
            {
                record = new DailyTrafficRecord { Date = dayKey };
                _doc.Days[dayKey] = record;
                _isDirty = true;
            }

            if (snapshot.Wifi.DeltaReceivedBytes > 0 || snapshot.Wifi.DeltaSentBytes > 0)
            {
                record.WifiRxBytes += snapshot.Wifi.DeltaReceivedBytes;
                record.WifiTxBytes += snapshot.Wifi.DeltaSentBytes;
                _isDirty = true;
            }

            if (snapshot.Wired.DeltaReceivedBytes > 0 || snapshot.Wired.DeltaSentBytes > 0)
            {
                record.WiredRxBytes += snapshot.Wired.DeltaReceivedBytes;
                record.WiredTxBytes += snapshot.Wired.DeltaSentBytes;
                _isDirty = true;
            }

            if (snapshot.Wifi.CounterResetDetected || snapshot.Wired.CounterResetDetected)
            {
                record.CounterResetCount++;
                _isDirty = true;
            }

            if (snapshot.Wifi.OfflineGapDetected || snapshot.Wired.OfflineGapDetected)
            {
                record.OfflineGapCount++;
                _isDirty = true;
            }
        }
    }

    public HistorySummarySnapshot GetSummary(DateTimeOffset now, int maxRecentDays = 14, int maxRecentMonths = 12)
    {
        lock (_sync)
        {
            var localNow = now.ToLocalTime();
            string todayKey = localNow.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            string monthKey = localNow.ToString("yyyy-MM", CultureInfo.InvariantCulture);

            var today = _doc.Days.TryGetValue(todayKey, out var existingToday)
                ? CloneRecord(existingToday)
                : new DailyTrafficRecord { Date = todayKey };

            var recentDays = _doc.Days.Values
                .OrderByDescending(d => d.Date, StringComparer.Ordinal)
                .Take(Math.Max(1, maxRecentDays))
                .Select(CloneRecord)
                .ToList();

            var monthlyGroups = _doc.Days.Values
                .Where(d => d.Date.Length >= 7)
                .GroupBy(d => d.Date[..7], StringComparer.Ordinal)
                .Select(g => new MonthlyTrafficSummary(
                    Month: g.Key,
                    WifiRxBytes: g.Sum(x => x.WifiRxBytes),
                    WifiTxBytes: g.Sum(x => x.WifiTxBytes),
                    WiredRxBytes: g.Sum(x => x.WiredRxBytes),
                    WiredTxBytes: g.Sum(x => x.WiredTxBytes),
                    ActiveDays: g.Count()))
                .OrderByDescending(m => m.Month, StringComparer.Ordinal)
                .ToList();

            var currentMonth = monthlyGroups.FirstOrDefault(m => m.Month == monthKey)
                ?? new MonthlyTrafficSummary(monthKey, 0, 0, 0, 0, 0);

            DateTimeOffset? firstRecorded = null;
            if (!string.IsNullOrWhiteSpace(_doc.FirstRecordedAtIso) &&
                DateTimeOffset.TryParse(_doc.FirstRecordedAtIso, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var parsed))
            {
                firstRecorded = parsed;
            }

            return new HistorySummarySnapshot(
                Today: today,
                CurrentMonth: currentMonth,
                RecentDays: recentDays,
                RecentMonths: monthlyGroups.Take(Math.Max(1, maxRecentMonths)).ToList(),
                FirstRecordedAt: firstRecorded);
        }
    }

    public bool SaveIfDirty(bool force = false)
    {
        string json;
        lock (_sync)
        {
            if (!_isDirty && !force)
            {
                return false;
            }

            json = JsonSerializer.Serialize(_doc, JsonOptions);
            _isDirty = false;
        }

        try
        {
            string? dir = Path.GetDirectoryName(_filePath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            string tempPath = _filePath + ".tmp";
            File.WriteAllText(tempPath, json, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
            File.Move(tempPath, _filePath, overwrite: true);
            return true;
        }
        catch
        {
            lock (_sync)
            {
                _isDirty = true;
            }
            return false;
        }
    }

    private void Load()
    {
        lock (_sync)
        {
            try
            {
                if (!File.Exists(_filePath))
                {
                    _doc = new PersistedHistoryDocument();
                    return;
                }

                string raw = File.ReadAllText(_filePath, Encoding.UTF8);
                if (string.IsNullOrWhiteSpace(raw))
                {
                    _doc = new PersistedHistoryDocument();
                    return;
                }

                var loaded = JsonSerializer.Deserialize<PersistedHistoryDocument>(raw, JsonOptions);
                _doc = loaded ?? new PersistedHistoryDocument();
                _doc.Days ??= new Dictionary<string, DailyTrafficRecord>(StringComparer.Ordinal);
                foreach (var kv in _doc.Days)
                {
                    if (string.IsNullOrWhiteSpace(kv.Value.Date))
                    {
                        kv.Value.Date = kv.Key;
                    }
                }
            }
            catch
            {
                _doc = new PersistedHistoryDocument();
            }
        }
    }

    private static DailyTrafficRecord CloneRecord(DailyTrafficRecord src) => new()
    {
        Date = src.Date,
        WifiRxBytes = src.WifiRxBytes,
        WifiTxBytes = src.WifiTxBytes,
        WiredRxBytes = src.WiredRxBytes,
        WiredTxBytes = src.WiredTxBytes,
        CounterResetCount = src.CounterResetCount,
        OfflineGapCount = src.OfflineGapCount
    };
}
