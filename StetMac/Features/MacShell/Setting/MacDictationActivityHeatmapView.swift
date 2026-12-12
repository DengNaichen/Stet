#if os(macOS)
    import AppKit
    import HeatmapKit
    import SwiftUI

    struct MacDictationActivityHeatmapView: View {
        let details: [Date: DictationDailySummary]
        var now: Date = Date()
        var calendar: Calendar = .current

        private static let trailingAnchorID = "heatmap-trailing-edge"

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                Text("Last 12 months")
                    .font(.headline)

                heatmap
                    .frame(maxWidth: .infinity, alignment: .leading)

                legend
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(MacUI.LinearSurfaces.selection)
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }

        private var heatmap: some View {
            let today = calendar.startOfDay(for: now)
            let start = calendar.date(byAdding: .day, value: -364, to: today) ?? today
            return ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 0) {
                        CalendarHeatmap(
                            contributions: details.mapValues { Double($0.wordCount) },
                            dateRange: start...today
                        )
                        .levels(.orange)
                        .cellSize(12)
                        .cellSpacing(3)
                        .cellCornerRadius(2)
                        .firstWeekday(Weekday(rawValue: calendar.firstWeekday) ?? .sunday)
                        .showMonthLabels(true)
                        .showWeekdayLabels(true)
                        .todayHighlightColor(MacUI.LinearBrand.accent.opacity(0.65))
                        .scrollEnabled(false)
                        .tooltipOnTap(tooltip)
                        .accessibilityCellLabel(tooltip)

                        Color.clear
                            .frame(width: 1, height: 1)
                            .id(Self.trailingAnchorID)
                    }
                    .background(TrailingEdgeInitialScrollFix())
                }
                .defaultScrollAnchor(.trailing)
                .onAppear {
                    proxy.scrollTo(Self.trailingAnchorID, anchor: .trailing)
                }
                .task(id: today) {
                    await Task.yield()
                    proxy.scrollTo(Self.trailingAnchorID, anchor: .trailing)
                }
            }
        }

        private var legend: some View {
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                Text("Less")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                ForEach(0..<5, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(legendFill(for: level))
                        .frame(width: 11, height: 11)
                }
                Text("More")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
        }

        private func legendFill(for level: Int) -> Color {
            switch level {
            case 1:
                return MacUI.LinearBrand.orange.opacity(0.28)
            case 2:
                return MacUI.LinearBrand.orange.opacity(0.48)
            case 3:
                return MacUI.LinearBrand.orange.opacity(0.72)
            case 4:
                return MacUI.LinearBrand.orange
            default:
                return MacUI.LinearSurfaces.ink.opacity(0.08)
            }
        }

        private func tooltip(date: Date, value: Double) -> String {
            let day = date.formatted(date: .abbreviated, time: .omitted)
            let detail = details[calendar.startOfDay(for: date)]
            let words = detail?.formattedWordCount ?? DictationUsageSummary.formatCompactCount(Int(value.rounded()))
            let timeSaved = MacDictationUsageStatsView.localizedDuration(detail?.timeSaved ?? 0)
            return String(localized: "\(day): \(words) words · \(timeSaved) saved")
        }
    }

    /// Ensures the enclosing horizontal `NSScrollView` opens scrolled to its trailing edge (most recent dates)
    /// once AppKit completes initial layout, without interfering with subsequent manual scrolling.
    private struct TrailingEdgeInitialScrollFix: NSViewRepresentable {
        final class Coordinator {
            var didScrollToTrailing = false
            var attempts = 0
        }

        func makeCoordinator() -> Coordinator {
            Coordinator()
        }

        func makeNSView(context: Context) -> NSView {
            let view = NSView(frame: .zero)
            view.isHidden = true
            return view
        }

        func updateNSView(_ nsView: NSView, context: Context) {
            guard !context.coordinator.didScrollToTrailing else { return }
            scheduleScrollAttempt(from: nsView, coordinator: context.coordinator, delay: 0.02)
        }

        private func scheduleScrollAttempt(from view: NSView, coordinator: Coordinator, delay: TimeInterval) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard !coordinator.didScrollToTrailing, coordinator.attempts < 6 else { return }
                coordinator.attempts += 1
                var current: NSView? = view.superview
                while let candidate = current {
                    if let scrollView = candidate as? NSScrollView,
                        let documentView = scrollView.documentView
                    {
                        let maxX = documentView.bounds.width - scrollView.contentView.bounds.width
                        if maxX > 1 {
                            scrollView.contentView.scroll(
                                to: NSPoint(x: maxX, y: scrollView.contentView.bounds.origin.y)
                            )
                            scrollView.reflectScrolledClipView(scrollView.contentView)
                            coordinator.didScrollToTrailing = true
                            return
                        }
                    }
                    current = candidate.superview
                }
                self.scheduleScrollAttempt(from: view, coordinator: coordinator, delay: 0.08)
            }
        }
    }
#endif
