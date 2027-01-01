namespace TrafficWidget.Core;

public static class WindowPlacementHelper
{
    public static (double Left, double Top) ClampToWorkAreas(
        double left,
        double top,
        double width,
        double height,
        IReadOnlyList<RectD> monitorWorkAreas,
        RectD primaryWorkArea,
        double margin = 8.0)
    {
        if (monitorWorkAreas is null || monitorWorkAreas.Count == 0)
        {
            return ClampToSingleRect(left, top, width, height, primaryWorkArea, margin);
        }

        double centerX = left + width / 2.0;
        double centerY = top + height / 2.0;

        RectD? containing = monitorWorkAreas.FirstOrDefault(r =>
            centerX >= r.Left && centerX <= r.Right &&
            centerY >= r.Top && centerY <= r.Bottom);

        if (containing is not null)
        {
            return ClampToSingleRect(left, top, width, height, containing, margin: 0.0);
        }

        // Window center is off all monitors (e.g., monitor unplugged or DPI changed).
        // Pick the nearest monitor if reasonably close, otherwise fall back to primary monitor.
        RectD target = FindNearestMonitor(centerX, centerY, monitorWorkAreas) ?? primaryWorkArea;
        return ClampToSingleRect(left, top, width, height, target, margin);
    }

    public static (double Left, double Top) SnapToEdges(
        double left,
        double top,
        double width,
        double height,
        RectD workArea,
        double snapDistance = 16.0,
        double edgeMargin = 0.0)
    {
        double snappedLeft = left;
        double snappedTop = top;

        if (Math.Abs(left - workArea.Left) <= snapDistance)
        {
            snappedLeft = workArea.Left + edgeMargin;
        }
        else if (Math.Abs((left + width) - workArea.Right) <= snapDistance)
        {
            snappedLeft = workArea.Right - width - edgeMargin;
        }

        if (Math.Abs(top - workArea.Top) <= snapDistance)
        {
            snappedTop = workArea.Top + edgeMargin;
        }
        else if (Math.Abs((top + height) - workArea.Bottom) <= snapDistance)
        {
            snappedTop = workArea.Bottom - height - edgeMargin;
        }

        return ClampToSingleRect(snappedLeft, snappedTop, width, height, workArea, margin: 0.0);
    }

    public static DockedEdge DetectDockedEdge(
        double left,
        double top,
        double width,
        double height,
        RectD workArea,
        IReadOnlyList<RectD>? allMonitors = null,
        double threshold = 10.0)
    {
        bool nearTop = Math.Abs(top - workArea.Top) <= threshold;
        bool nearLeft = Math.Abs(left - workArea.Left) <= threshold;
        bool nearRight = Math.Abs((left + width) - workArea.Right) <= threshold;

        // Prioritize Left/Right edges first when near corners (classic Huorong / side-dock feel),
        // falling back to Top edge; avoid auto-hiding onto an interior edge shared with another monitor.
        if (nearRight && !HasAdjacentMonitorOnRight(workArea, allMonitors))
        {
            return DockedEdge.Right;
        }
        if (nearLeft && !HasAdjacentMonitorOnLeft(workArea, allMonitors))
        {
            return DockedEdge.Left;
        }
        if (nearTop && !HasAdjacentMonitorOnTop(workArea, allMonitors))
        {
            return DockedEdge.Top;
        }

        return DockedEdge.None;
    }

    public static RectD SelectMonitorWorkArea(
        double left,
        double top,
        double width,
        double height,
        IReadOnlyList<RectD> allMonitors,
        RectD primary)
    {
        if (allMonitors is null || allMonitors.Count == 0 ||
            !double.IsFinite(left) || !double.IsFinite(top))
        {
            return primary;
        }

        double safeWidth = double.IsFinite(width) && width > 0.0 ? width : 0.0;
        double safeHeight = double.IsFinite(height) && height > 0.0 ? height : 0.0;
        double centerX = left + safeWidth / 2.0;
        double centerY = top + safeHeight / 2.0;

        // 1. Prefer monitor strictly containing rect center (half-open on right/bottom to avoid shared-edge ambiguity),
        // then inclusive containment for points lying exactly on an outer right/bottom edge.
        RectD? containing = allMonitors.FirstOrDefault(r =>
            centerX >= r.Left && centerX < r.Right &&
            centerY >= r.Top && centerY < r.Bottom);
        if (containing is not null)
        {
            return containing;
        }

        containing = allMonitors.FirstOrDefault(r =>
            centerX >= r.Left && centerX <= r.Right &&
            centerY >= r.Top && centerY <= r.Bottom);
        if (containing is not null)
        {
            return containing;
        }

        // 2. Fallback: monitor with largest overlap area (e.g. edge-hidden window whose center is off-screen).
        if (safeWidth > 0.0 && safeHeight > 0.0)
        {
            RectD? bestOverlap = null;
            double bestOverlapArea = 0.0;
            double right = left + safeWidth;
            double bottom = top + safeHeight;

            foreach (var r in allMonitors)
            {
                double overlapW = Math.Min(right, r.Right) - Math.Max(left, r.Left);
                double overlapH = Math.Min(bottom, r.Bottom) - Math.Max(top, r.Top);
                if (overlapW > 0.0 && overlapH > 0.0)
                {
                    double area = overlapW * overlapH;
                    if (area > bestOverlapArea)
                    {
                        bestOverlapArea = area;
                        bestOverlap = r;
                    }
                }
            }

            if (bestOverlap is not null)
            {
                return bestOverlap;
            }
        }

        // 3. Fallback: nearest monitor to the rect's center, then primary.
        return FindNearestMonitor(centerX, centerY, allMonitors) ?? primary;
    }

    public static (double Left, double Top) ComputeEdgeHiddenPosition(
        double revealedLeft,
        double revealedTop,
        double width,
        double height,
        RectD workArea,
        DockedEdge edge,
        double peekDip = 6.0)
    {
        if (edge == DockedEdge.None ||
            !double.IsFinite(width) || !double.IsFinite(height) ||
            width <= 0.0 || height <= 0.0)
        {
            return (revealedLeft, revealedTop);
        }

        double maxPeek = Math.Min(width, height) / 2.0;
        double minPeek = Math.Min(4.0, maxPeek);
        double normalizedPeek = double.IsFinite(peekDip) ? peekDip : 6.0;
        double safePeek = Math.Clamp(normalizedPeek, minPeek, maxPeek);
        return edge switch
        {
            DockedEdge.Left => (workArea.Left - width + safePeek, revealedTop),
            DockedEdge.Right => (workArea.Right - safePeek, revealedTop),
            DockedEdge.Top => (revealedLeft, workArea.Top - height + safePeek),
            _ => (revealedLeft, revealedTop)
        };
    }

    public static (double Left, double Top) ComputeEdgeRevealedPosition(
        double currentLeft,
        double currentTop,
        double width,
        double height,
        RectD workArea,
        DockedEdge edge)
    {
        return edge switch
        {
            DockedEdge.Left => (workArea.Left, Math.Clamp(currentTop, workArea.Top, Math.Max(workArea.Top, workArea.Bottom - height))),
            DockedEdge.Right => (workArea.Right - width, Math.Clamp(currentTop, workArea.Top, Math.Max(workArea.Top, workArea.Bottom - height))),
            DockedEdge.Top => (Math.Clamp(currentLeft, workArea.Left, Math.Max(workArea.Left, workArea.Right - width)), workArea.Top),
            _ => ClampToSingleRect(currentLeft, currentTop, width, height, workArea, margin: 0.0)
        };
    }

    private static bool HasAdjacentMonitorOnLeft(RectD current, IReadOnlyList<RectD>? all)
    {
        if (all is null || all.Count <= 1) return false;
        return all.Any(m => m != current && Math.Abs(m.Right - current.Left) <= 4.0 && RangesOverlap(m.Top, m.Bottom, current.Top, current.Bottom));
    }

    private static bool HasAdjacentMonitorOnRight(RectD current, IReadOnlyList<RectD>? all)
    {
        if (all is null || all.Count <= 1) return false;
        return all.Any(m => m != current && Math.Abs(m.Left - current.Right) <= 4.0 && RangesOverlap(m.Top, m.Bottom, current.Top, current.Bottom));
    }

    private static bool HasAdjacentMonitorOnTop(RectD current, IReadOnlyList<RectD>? all)
    {
        if (all is null || all.Count <= 1) return false;
        return all.Any(m => m != current && Math.Abs(m.Bottom - current.Top) <= 4.0 && RangesOverlap(m.Left, m.Right, current.Left, current.Right));
    }

    private static bool RangesOverlap(double a1, double a2, double b1, double b2) => a1 < b2 && b1 < a2;

    public static (double Left, double Top) ComputeDefaultCornerPosition(
        double width,
        double height,
        RectD primaryWorkArea,
        double margin = 18.0)
    {
        double left = primaryWorkArea.Right - width - margin;
        double top = primaryWorkArea.Bottom - height - margin;
        return ClampToSingleRect(left, top, width, height, primaryWorkArea, margin: 0.0);
    }

    public static (double Left, double Top) ComputeFlyoutPosition(
        RectD anchorWindow,
        double flyoutWidth,
        double flyoutHeight,
        RectD monitorWorkArea,
        double gap = 6.0)
    {
        // Prefer aligning right edges if anchor is on right half of screen, else left edges.
        bool anchorOnRightHalf = (anchorWindow.Left + anchorWindow.Width / 2.0) > (monitorWorkArea.Left + monitorWorkArea.Width / 2.0);
        double left = anchorOnRightHalf
            ? anchorWindow.Right - flyoutWidth
            : anchorWindow.Left;

        // Prefer opening below anchor; if not enough space below, open above anchor.
        double belowTop = anchorWindow.Bottom + gap;
        double aboveTop = anchorWindow.Top - flyoutHeight - gap;

        double top;
        if (belowTop + flyoutHeight <= monitorWorkArea.Bottom)
        {
            top = belowTop;
        }
        else if (aboveTop >= monitorWorkArea.Top)
        {
            top = aboveTop;
        }
        else
        {
            // Pick whichever side has more room and clamp.
            double spaceBelow = monitorWorkArea.Bottom - anchorWindow.Bottom;
            double spaceAbove = anchorWindow.Top - monitorWorkArea.Top;
            top = spaceAbove > spaceBelow ? aboveTop : belowTop;
        }

        return ClampToSingleRect(left, top, flyoutWidth, flyoutHeight, monitorWorkArea, margin: 4.0);
    }

    public static (double Left, double Top) ClampToSingleRect(
        double left,
        double top,
        double width,
        double height,
        RectD bounds,
        double margin)
    {
        double minLeft = bounds.Left + margin;
        double maxLeft = Math.Max(minLeft, bounds.Right - width - margin);
        double minTop = bounds.Top + margin;
        double maxTop = Math.Max(minTop, bounds.Bottom - height - margin);

        double clampedLeft = Math.Clamp(left, minLeft, maxLeft);
        double clampedTop = Math.Clamp(top, minTop, maxTop);
        return (clampedLeft, clampedTop);
    }

    private static RectD? FindNearestMonitor(double x, double y, IReadOnlyList<RectD> monitors)
    {
        RectD? best = null;
        double bestDistSq = double.MaxValue;
        foreach (var r in monitors)
        {
            double cx = Math.Clamp(x, r.Left, r.Right);
            double cy = Math.Clamp(y, r.Top, r.Bottom);
            double dx = x - cx;
            double dy = y - cy;
            double distSq = dx * dx + dy * dy;
            if (distSq < bestDistSq)
            {
                bestDistSq = distSq;
                best = r;
            }
        }
        return best;
    }
}
