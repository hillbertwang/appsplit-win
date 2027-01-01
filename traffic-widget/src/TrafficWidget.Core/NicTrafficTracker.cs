namespace TrafficWidget.Core;

public sealed class NicTrafficTracker
{
    private sealed class ChannelState
    {
        public string? AdapterId { get; set; }
        public long LastRx { get; set; }
        public long LastTx { get; set; }
        public DateTimeOffset? LastTimestamp { get; set; }
    }

    private readonly ChannelState _wifiState = new();
    private readonly ChannelState _wiredState = new();
    private readonly TimeSpan _maxContinuityGap;

    public NicTrafficTracker(TimeSpan? maxContinuityGap = null)
    {
        _maxContinuityGap = maxContinuityGap ?? TimeSpan.FromSeconds(15);
    }

    public DualNicSnapshot Update(
        IReadOnlyList<NicAdapterSample> adapters,
        NicPreferredBinding? preferred,
        DateTimeOffset now)
    {
        var (wifiAdapter, wiredAdapter) = NicClassifier.SelectPhysicalAdapters(adapters, preferred);

        var wifiSnap = UpdateChannel(
            NicRole.Wifi,
            "手机热点 WLAN",
            wifiAdapter,
            _wifiState,
            now);

        var wiredSnap = UpdateChannel(
            NicRole.Wired,
            "有线以太网",
            wiredAdapter,
            _wiredState,
            now);

        return new DualNicSnapshot(now, wifiSnap, wiredSnap);
    }

    public void Reset()
    {
        ClearState(_wifiState);
        ClearState(_wiredState);
    }

    private NicSpeedSnapshot UpdateChannel(
        NicRole role,
        string displayLabel,
        NicAdapterSample? adapter,
        ChannelState state,
        DateTimeOffset now)
    {
        if (adapter is null)
        {
            ClearState(state);
            return new NicSpeedSnapshot(
                role,
                displayLabel,
                null,
                NicLinkState.Missing,
                null,
                null,
                0,
                0,
                IsBaselineSample: false,
                CounterResetDetected: false,
                OfflineGapDetected: false,
                StatusNote: "未检测到物理网卡");
        }

        if (!adapter.IsUp)
        {
            ClearState(state);
            return new NicSpeedSnapshot(
                role,
                displayLabel,
                adapter.Name,
                NicLinkState.Down,
                null,
                null,
                0,
                0,
                IsBaselineSample: false,
                CounterResetDetected: false,
                OfflineGapDetected: false,
                StatusNote: "已断开");
        }

        bool isFirstOrSwitched =
            !state.LastTimestamp.HasValue ||
            !string.Equals(state.AdapterId, adapter.Id, StringComparison.OrdinalIgnoreCase);

        if (isFirstOrSwitched)
        {
            SetBaseline(state, adapter, now);
            return new NicSpeedSnapshot(
                role,
                displayLabel,
                adapter.Name,
                NicLinkState.Initializing,
                null,
                null,
                0,
                0,
                IsBaselineSample: true,
                CounterResetDetected: false,
                OfflineGapDetected: false,
                StatusNote: "建立基线中");
        }

        TimeSpan elapsed = now - state.LastTimestamp!.Value;
        if (elapsed <= TimeSpan.Zero)
        {
            SetBaseline(state, adapter, now);
            return new NicSpeedSnapshot(
                role,
                displayLabel,
                adapter.Name,
                NicLinkState.Initializing,
                null,
                null,
                0,
                0,
                IsBaselineSample: true,
                CounterResetDetected: false,
                OfflineGapDetected: true,
                StatusNote: "时钟跳变，重设基线");
        }

        if (elapsed > _maxContinuityGap)
        {
            SetBaseline(state, adapter, now);
            return new NicSpeedSnapshot(
                role,
                displayLabel,
                adapter.Name,
                NicLinkState.Initializing,
                null,
                null,
                0,
                0,
                IsBaselineSample: true,
                CounterResetDetected: false,
                OfflineGapDetected: true,
                StatusNote: "离线缺口后重设基线");
        }

        long deltaRx = adapter.BytesReceived - state.LastRx;
        long deltaTx = adapter.BytesSent - state.LastTx;

        if (deltaRx < 0 || deltaTx < 0)
        {
            SetBaseline(state, adapter, now);
            return new NicSpeedSnapshot(
                role,
                displayLabel,
                adapter.Name,
                NicLinkState.Initializing,
                null,
                null,
                0,
                0,
                IsBaselineSample: true,
                CounterResetDetected: true,
                OfflineGapDetected: false,
                StatusNote: "计数器归零，重设基线");
        }

        SetBaseline(state, adapter, now);

        double seconds = elapsed.TotalSeconds;
        double downBps = deltaRx / seconds;
        double upBps = deltaTx / seconds;

        return new NicSpeedSnapshot(
            role,
            displayLabel,
            adapter.Name,
            NicLinkState.Up,
            downBps,
            upBps,
            deltaRx,
            deltaTx,
            IsBaselineSample: false,
            CounterResetDetected: false,
            OfflineGapDetected: false,
            StatusNote: "在线");
    }

    private static void SetBaseline(ChannelState state, NicAdapterSample adapter, DateTimeOffset now)
    {
        state.AdapterId = adapter.Id;
        state.LastRx = adapter.BytesReceived;
        state.LastTx = adapter.BytesSent;
        state.LastTimestamp = now;
    }

    private static void ClearState(ChannelState state)
    {
        state.AdapterId = null;
        state.LastRx = 0;
        state.LastTx = 0;
        state.LastTimestamp = null;
    }
}
