#if os(macOS)
    import SwiftUI

    struct MacSettingsEditor<Content: View>: View {
        let title: LocalizedStringKey
        let subtitle: LocalizedStringKey
        @ViewBuilder let content: () -> Content

        var body: some View {
            VStack(alignment: .leading, spacing: MacUI.EditorMetrics.spacing) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(MacUI.LinearTypography.pageTitle)
                        .foregroundStyle(MacUI.Foreground.primary)
                    Text(subtitle)
                        .font(MacUI.LinearTypography.rowSubtitle)
                        .foregroundStyle(MacUI.Foreground.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content()
            }
            .padding(MacUI.EditorMetrics.padding)
            .frame(width: MacUI.EditorMetrics.width)
            .background(MacUI.LinearSurfaces.detailCanvas)
            .clipShape(RoundedRectangle(cornerRadius: MacUI.LinearMetrics.insetCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: MacUI.LinearMetrics.insetCornerRadius, style: .continuous)
                    .strokeBorder(MacUI.LinearSurfaces.hairlineStrong, lineWidth: 1)
            )
        }
    }

    extension View {
        func macSettingsScrollIndicator() -> some View {
            modifier(MacSettingsScrollIndicatorModifier())
        }
    }

    private struct MacSettingsScrollMetrics: Equatable {
        var offset: CGFloat = 0
        var viewportHeight: CGFloat = 0
        var contentHeight: CGFloat = 0

        var overflows: Bool {
            contentHeight > viewportHeight + MacUI.SettingsViewMetrics.scrollOverflowTolerance && viewportHeight > 0
        }
    }

    /// Draw outside the Form's margins, without reserving a gutter or changing
    /// its native row layout. Both columns share the same thumb and fade timing.
    private struct MacSettingsScrollIndicatorModifier: ViewModifier {
        @Environment(\.colorScheme) private var colorScheme
        @State private var metrics = MacSettingsScrollMetrics()
        @State private var phase = ScrollPhase.idle
        @State private var isVisible = false
        @State private var activity = 0

        func body(content: Content) -> some View {
            content
                .scrollIndicators(.hidden)
                .onScrollGeometryChange(for: MacSettingsScrollMetrics.self) { geometry in
                    MacSettingsScrollMetrics(
                        offset: geometry.contentOffset.y + geometry.contentInsets.top,
                        viewportHeight: geometry.containerSize.height,
                        contentHeight: geometry.contentSize.height
                            + geometry.contentInsets.top + geometry.contentInsets.bottom
                    )
                } action: { oldValue, newValue in
                    metrics = newValue
                    if newValue.overflows && oldValue.offset != newValue.offset {
                        showIndicator()
                    }
                }
                .onScrollPhaseChange { _, newPhase in
                    phase = newPhase
                    if newPhase.isScrolling && metrics.overflows {
                        showIndicator()
                    } else {
                        activity += 1
                    }
                }
                .overlay(alignment: .topTrailing) {
                    GeometryReader { proxy in
                        let height = min(proxy.size.height, metrics.viewportHeight)
                        let thumbHeight = min(
                            height,
                            max(
                                MacUI.SettingsViewMetrics.overlayScrollerMinimumKnobHeight,
                                height * metrics.viewportHeight / max(1, metrics.contentHeight)))
                        let progress = min(
                            1, max(0, metrics.offset / max(1, metrics.contentHeight - metrics.viewportHeight)))
                        let width = MacUI.SettingsViewMetrics.overlayScrollerKnobWidth

                        Capsule()
                            .fill(
                                MacUI.Foreground.primary.opacity(
                                    colorScheme == .dark
                                        ? MacUI.SettingsViewMetrics.overlayScrollerDarkOpacity
                                        : MacUI.SettingsViewMetrics.overlayScrollerLightOpacity
                                )
                            )
                            .frame(width: width, height: thumbHeight)
                            .offset(y: progress * (height - thumbHeight))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(.trailing, (MacUI.SettingsViewMetrics.overlayScrollerWidth - width) / 2)
                            .opacity(isVisible && metrics.overflows ? 1 : 0)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .task(id: activity) {
                    guard activity > 0 else { return }
                    do {
                        try await Task.sleep(for: MacUI.Motion.scrollIndicatorHideDelay)
                    } catch {
                        return
                    }
                    guard !phase.isScrolling else { return }
                    withAnimation(MacUI.Motion.scrollIndicatorFade) {
                        isVisible = false
                    }
                }
        }

        private func showIndicator() {
            isVisible = true
            activity += 1
        }
    }
#endif
