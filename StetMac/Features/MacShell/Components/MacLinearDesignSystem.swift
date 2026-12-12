#if os(macOS)
    import AppKit
    import SwiftUI

    enum MacUI {
        enum Palette {
            static let inkLight = NSColor(srgbRed: 22 / 255, green: 24 / 255, blue: 29 / 255, alpha: 1)
            static let selectionLight = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.05)

            static let inkDark = NSColor(srgbRed: 236 / 255, green: 238 / 255, blue: 242 / 255, alpha: 1)
            static let selectionDark = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)

            static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
                NSColor(name: nil) { appearance in
                    appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
                }
            }
        }

        enum Foreground {
            static let primary = Color.primary
            // Hierarchical secondary follows the enclosing foreground style; Color.secondary is an explicit color.
            static let secondary = HierarchicalShapeStyle.secondary
            static let secondaryColor = Color.secondary
            static let success = Color.green
            static let warning = Color.orange
            static let error = Color.red
        }

        enum Motion {
            static let audioMeter = Animation.easeOut(duration: 0.1)
            static let scrollIndicatorFade = Animation.easeOut(duration: 0.2)
            static let scrollIndicatorHideDelay: Duration = .milliseconds(650)
        }

        enum EditorMetrics {
            static let width: CGFloat = 440
            static let padding: CGFloat = 24
            static let spacing: CGFloat = 16
        }

        enum DictionaryViewMetrics {
            static let gridMinColumnWidth: CGFloat = 160
            static let gridSpacing: CGFloat = 6
            static let chipSpacing: CGFloat = 6
            static let chipTextFont: Font = .system(size: 12, weight: .medium)
            static let chipButtonIconFont: Font = .system(size: 9.5, weight: .semibold)
            static let chipHorizontalPadding: CGFloat = 9
            static let chipVerticalPadding: CGFloat = 6
            static let chipCornerRadius: CGFloat = 6
            static let entryLineLimit: Int = 2
        }

        enum WindowMetrics {
            static let preferencesWidthFactor: CGFloat = 0.56
            static let preferencesHeightFactor: CGFloat = 0.64
            static let preferencesMinimumWidth: CGFloat = 880
            static let preferencesMaximumWidth: CGFloat = 1040
            static let preferencesMinimumHeight: CGFloat = 600
            static let preferencesMaximumHeight: CGFloat = 740

            // Fallback size when screen info isn't available
            static let preferencesFallbackSize = CGSize(width: 940, height: 620)

            /// Compute an adaptive default size for the Preferences window based on the given screen.
            static func preferencesDefaultSize(for screen: NSScreen?) -> CGSize {
                guard let visibleSize = screen?.visibleFrame.size else {
                    return preferencesFallbackSize
                }
                let rawWidth = visibleSize.width * preferencesWidthFactor
                let rawHeight = visibleSize.height * preferencesHeightFactor
                let width = min(
                    visibleSize.width * 0.9,
                    min(preferencesMaximumWidth, max(preferencesMinimumWidth, rawWidth))
                )
                let height = min(
                    visibleSize.height * 0.9,
                    min(preferencesMaximumHeight, max(preferencesMinimumHeight, rawHeight))
                )
                return CGSize(width: width, height: height)
            }
        }

        enum LinearBrand {
            static let orange = Color(red: 252.0 / 255.0, green: 174.0 / 255.0, blue: 62.0 / 255.0)
            /// Restrained Stet warm amber accent for active toggles and subtle data accents.
            static let accentFill = Palette.adaptive(
                light: NSColor(srgbRed: 214 / 255, green: 118 / 255, blue: 10 / 255, alpha: 1),
                dark: NSColor(srgbRed: 230 / 255, green: 152 / 255, blue: 52 / 255, alpha: 1)
            )
            static let accent = Color(nsColor: accentFill)
        }

        enum LinearSurfaces {
            static var ink: Color {
                Color(nsColor: Palette.adaptive(light: Palette.inkLight, dark: Palette.inkDark))
            }
            static var selection: Color {
                Color(nsColor: Palette.adaptive(light: Palette.selectionLight, dark: Palette.selectionDark))
            }

            static let detailCanvas = Color(nsColor: .windowBackgroundColor)

            static let cardFill = Palette.adaptive(
                light: NSColor.white,
                dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.055)
            )
            static let card = Color(nsColor: cardFill)

            static let elevatedFill = Palette.adaptive(
                light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.045),
                dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
            )
            static let elevated = Color(nsColor: elevatedFill)

            static let glassInset = Color(
                nsColor: Palette.adaptive(
                    light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.055),
                    dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.085)
                )
            )

            static let hairlineColor = Palette.adaptive(
                light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.065),
                dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.075)
            )
            static let hairline = Color(nsColor: hairlineColor)

            static let hairlineStrongColor = Palette.adaptive(
                light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.14),
                dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
            )
            static let hairlineStrong = Color(nsColor: hairlineStrongColor)

            static let sidebarActiveFill = Palette.adaptive(
                light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.08),
                dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.13)
            )
            static let sidebarActive = Color(nsColor: sidebarActiveFill)

            static let sidebarHoverFill = Palette.adaptive(
                light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.045),
                dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.045)
            )
            static let sidebarHover = Color(nsColor: sidebarHoverFill)

            static let subtleHover = Color(
                nsColor: Palette.adaptive(
                    light: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.025),
                    dark: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.025)
                )
            )

            static let mutedInk = Color(
                nsColor: Palette.adaptive(
                    light: NSColor(srgbRed: 130 / 255, green: 136 / 255, blue: 148 / 255, alpha: 1),
                    dark: NSColor(srgbRed: 110 / 255, green: 116 / 255, blue: 130 / 255, alpha: 1)
                )
            )
        }

        enum LinearTypography {
            static let fieldLabel: Font = .subheadline
            static let emphasizedFieldLabel: Font = .subheadline.weight(.medium)
            static let status: Font = .callout
            static let caption: Font = .caption
            static let pageTitle = Font.system(size: 16, weight: .semibold)
            static let sectionLabel = Font.system(size: 12, weight: .semibold)
            static let rowTitle = Font.system(size: 13, weight: .regular)
            static let rowSubtitle = Font.system(size: 11.5, weight: .regular)
            static let body = Font.system(size: 12.5, weight: .regular)
            static let sidebarItem = Font.system(size: 12.5, weight: .regular)
            static let sidebarSelected = Font.system(size: 12.5, weight: .medium)
            static let sidebarGroup = Font.system(size: 11, weight: .semibold)
            static let badge = Font.system(size: 11, weight: .medium)
            static let kbd = Font.system(size: 10, weight: .medium)
            static let statValue = Font.system(size: 18, weight: .semibold)
            static let statLabel = Font.system(size: 11, weight: .medium)
            static let code = Font.system(size: 11.5, design: .monospaced)
        }

        enum LinearMetrics {
            static let trafficLightLeading: CGFloat = 14
            static let trafficLightTop: CGFloat = 14
            static let cardContentSpacing: CGFloat = 12
            static let rowContentSpacing: CGFloat = 10
            static let labelSpacing: CGFloat = 6
            static let microphoneTestVerticalPadding: CGFloat = 4
            static let compactProgressScale: CGFloat = 0.68
            static let audioMeterHeight: CGFloat = 5
            static let audioMeterFillOpacity: Double = 0.78
            static let overlayScrollerWidth: CGFloat = 12
            static let overlayScrollerKnobWidth: CGFloat = 7
            static let overlayScrollerMinimumKnobHeight: CGFloat = 24
            static let overlayScrollerLightOpacity: Double = 0.20
            static let overlayScrollerDarkOpacity: Double = 0.28
            static let scrollOverflowTolerance: CGFloat = 1
            static let windowMinWidth: CGFloat = 780
            static let windowMinHeight: CGFloat = 540
            static let sidebarWidth: CGFloat = 204
            static let sidebarTopClearance: CGFloat = 38
            static let sidebarHorizontalPadding: CGFloat = 8
            /// Explicit gap between sidebar items so hover and active selection never touch.
            static let sidebarRowGap: CGFloat = 2
            static let sidebarRowHeight: CGFloat = 28
            static let sidebarRowCornerRadius: CGFloat = 6
            static let sidebarSectionGap: CGFloat = 14
            static let insetMargin: CGFloat = 7
            static let insetCornerRadius: CGFloat = 10
            static let contentHorizontalPadding: CGFloat = 24
            static let contentTopPadding: CGFloat = 16
            static let contentBottomPadding: CGFloat = 24
            static let contentSectionSpacing: CGFloat = 18
            static let contentMaxWidth: CGFloat = 720
            static let cardCornerRadius: CGFloat = 10
            static let rowHorizontalPadding: CGFloat = 14
            static let rowVerticalPadding: CGFloat = 9
            static let rowMinHeight: CGFloat = 42
            static let pickerWidth: CGFloat = 200
        }
    }

    // MARK: - Shell Containers & Navigation

    /// Sidebar navigation item with physical gap separation between hover and active states.
    struct LinearSidebarNavRow: View {
        let title: LocalizedStringKey
        let systemImage: String
        let isSelected: Bool
        var subtitle: LocalizedStringKey?
        var shortcutHint: String?
        let action: () -> Void

        @State private var isHovered = false

        var body: some View {
            Button(action: action) {
                HStack(spacing: 8) {
                    Image(systemName: systemImage)
                        .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(
                            isSelected || isHovered ? MacUI.Foreground.primary : MacUI.Foreground.secondaryColor
                        )
                        .frame(width: 16, alignment: .center)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(
                                isSelected ? MacUI.LinearTypography.sidebarSelected : MacUI.LinearTypography.sidebarItem
                            )
                            .foregroundStyle(
                                isSelected || isHovered ? MacUI.Foreground.primary : MacUI.Foreground.secondaryColor
                            )
                            .lineLimit(1)

                        if let subtitle {
                            Text(subtitle)
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(MacUI.LinearSurfaces.mutedInk)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    if let shortcutHint {
                        LinearKbdHint(
                            text: shortcutHint,
                            fillColor: MacUI.LinearSurfaces.glassInset
                        )
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, subtitle == nil ? 0 : 4)
                .frame(minHeight: MacUI.LinearMetrics.sidebarRowHeight)
                .background(backgroundView)
                .overlay(borderOverlay)
                .contentShape(
                    RoundedRectangle(
                        cornerRadius: MacUI.LinearMetrics.sidebarRowCornerRadius,
                        style: .continuous
                    )
                )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
        }

        @ViewBuilder
        private var backgroundView: some View {
            if isSelected {
                RoundedRectangle(cornerRadius: MacUI.LinearMetrics.sidebarRowCornerRadius, style: .continuous)
                    .fill(MacUI.LinearSurfaces.sidebarActive)
            } else if isHovered {
                RoundedRectangle(cornerRadius: MacUI.LinearMetrics.sidebarRowCornerRadius, style: .continuous)
                    .fill(MacUI.LinearSurfaces.sidebarHover)
            }
        }

        @ViewBuilder
        private var borderOverlay: some View {
            if isSelected {
                RoundedRectangle(cornerRadius: MacUI.LinearMetrics.sidebarRowCornerRadius, style: .continuous)
                    .strokeBorder(MacUI.LinearSurfaces.hairline, lineWidth: 1)
            }
        }
    }

    /// Small keycap badge used for shortcut hints inside sidebar and action rows.
    struct LinearKbdHint: View {
        let text: String
        var fillColor: Color = MacUI.LinearSurfaces.elevated

        var body: some View {
            Text(text)
                .font(MacUI.LinearTypography.kbd)
                .foregroundStyle(MacUI.LinearSurfaces.mutedInk)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .linearCard(radius: 4, fill: fillColor)
        }
    }

    // MARK: - Page & Card Structure

    extension View {
        /// Propagate detail title into the native macOS unified toolbar.
        @ViewBuilder
        func macNativeNavigationChrome(
            title: LocalizedStringKey,
            preservesExpandedToolbar: Bool = true
        ) -> some View {
            let base = navigationTitle(title)
            if preservesExpandedToolbar, #available(macOS 26.0, *) {
                base.toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Color.clear
                            .frame(width: 1, height: 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            } else {
                base
            }
        }

        /// Obscure scrolling content beneath the native unified titlebar on macOS 26+.
        @ViewBuilder
        func macNativeTopScrollEdgeEffect() -> some View {
            if #available(macOS 26.0, *) {
                scrollEdgeEffectStyle(.hard, for: .top)
            } else {
                self
            }
        }
    }

    /// Standard scrollable detail container with native unified toolbar title.
    struct LinearPageContainer<Content: View>: View {
        let title: LocalizedStringKey
        var maxWidth: CGFloat = MacUI.LinearMetrics.contentMaxWidth
        var preservesExpandedToolbar: Bool = true
        var scrollTarget: AnyHashable? = nil
        var scrollTrigger: Int = 0
        @ViewBuilder let content: () -> Content

        init(
            title: LocalizedStringKey,
            maxWidth: CGFloat = MacUI.LinearMetrics.contentMaxWidth,
            preservesExpandedToolbar: Bool = true,
            scrollTarget: AnyHashable? = nil,
            scrollTrigger: Int = 0,
            @ViewBuilder content: @escaping () -> Content
        ) {
            self.title = title
            self.maxWidth = maxWidth
            self.preservesExpandedToolbar = preservesExpandedToolbar
            self.scrollTarget = scrollTarget
            self.scrollTrigger = scrollTrigger
            self.content = content
        }

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: MacUI.LinearMetrics.contentSectionSpacing) {
                        content()
                    }
                    .frame(maxWidth: maxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, MacUI.LinearMetrics.contentHorizontalPadding)
                    .padding(.top, MacUI.LinearMetrics.contentTopPadding)
                    .padding(.bottom, MacUI.LinearMetrics.contentBottomPadding)
                }
                .macNativeTopScrollEdgeEffect()
                .macSettingsScrollIndicator()
                .onAppear {
                    scrollToTargetIfNeeded(using: proxy, animated: false)
                }
                .onChange(of: scrollTarget) { _, _ in
                    scrollToTargetIfNeeded(using: proxy, animated: true)
                }
                .onChange(of: scrollTrigger) { _, _ in
                    scrollToTargetIfNeeded(using: proxy, animated: true)
                }
            }
            .macNativeNavigationChrome(
                title: title,
                preservesExpandedToolbar: preservesExpandedToolbar
            )
        }

        private func scrollToTargetIfNeeded(using proxy: ScrollViewProxy, animated: Bool) {
            guard let scrollTarget else { return }
            DispatchQueue.main.async {
                if animated {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(scrollTarget, anchor: .top)
                    }
                } else {
                    proxy.scrollTo(scrollTarget, anchor: .top)
                }
            }
        }
    }

    /// Compact search box for sidebars and inline list filters.
    struct LinearSearchField: View {
        let placeholder: LocalizedStringKey
        @Binding var text: String
        var height: CGFloat = 28
        var fillColor: Color = MacUI.LinearSurfaces.elevated
        var isBorderless: Bool = false
        var focusBinding: FocusState<Bool>.Binding? = nil
        var onEscape: (() -> Void)? = nil

        var body: some View {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: isBorderless ? 11.5 : 11, weight: .medium))
                    .foregroundStyle(MacUI.LinearSurfaces.mutedInk)

                searchTextField

                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(MacUI.LinearSurfaces.mutedInk)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, isBorderless ? 10 : 8)
            .frame(height: height)
            .background {
                if isBorderless {
                    Capsule()
                        .fill(fillColor)
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(fillColor)
                }
            }
            .overlay {
                if !isBorderless {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(MacUI.LinearSurfaces.hairline, lineWidth: 1)
                }
            }
        }

        @ViewBuilder
        private var searchTextField: some View {
            let baseField = TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(MacUI.LinearTypography.body)
                .foregroundStyle(MacUI.Foreground.primary)

            let focusedField = Group {
                if let focusBinding {
                    baseField.focused(focusBinding)
                } else {
                    baseField
                }
            }

            if let onEscape {
                focusedField.onKeyPress(.escape) {
                    guard !text.isEmpty else { return .ignored }
                    onEscape()
                    return .handled
                }
            } else {
                focusedField
            }
        }
    }

    struct LinearHairlineDivider: View {
        var insetLeading: CGFloat = 0

        var body: some View {
            Rectangle()
                .fill(MacUI.LinearSurfaces.hairline)
                .frame(height: 1)
                .padding(.leading, insetLeading)
        }
    }

    /// Hairline-bordered card grouping related Linear setting rows.
    struct LinearSectionGroup<Content: View>: View {
        private let titleLabel: Text?
        var footer: LocalizedStringKey?
        @ViewBuilder let content: () -> Content

        init(
            _ title: LocalizedStringKey? = nil,
            footer: LocalizedStringKey? = nil,
            @ViewBuilder content: @escaping () -> Content
        ) {
            self.titleLabel = title.map { Text($0) }
            self.footer = footer
            self.content = content
        }

        init(
            titleLabel: Text,
            footer: LocalizedStringKey? = nil,
            @ViewBuilder content: @escaping () -> Content
        ) {
            self.titleLabel = titleLabel
            self.footer = footer
            self.content = content
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                if let titleLabel {
                    titleLabel
                        .font(MacUI.LinearTypography.sectionLabel)
                        .foregroundStyle(MacUI.Foreground.secondary)
                        .padding(.leading, 2)
                }

                VStack(alignment: .leading, spacing: 0) {
                    content()
                }
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .linearCard()

                if let footer {
                    Text(footer)
                        .font(MacUI.LinearTypography.rowSubtitle)
                        .foregroundStyle(MacUI.LinearSurfaces.mutedInk)
                        .padding(.leading, 2)
                }
            }
        }
    }

    /// Two-line preference row with left title + subtitle and right compact control.
    struct LinearSettingRow<Control: View>: View {
        let title: LocalizedStringKey?
        var titleText: String?
        var subtitle: LocalizedStringKey?
        var subtitleText: String?
        @ViewBuilder let control: () -> Control

        init(
            _ title: LocalizedStringKey,
            subtitle: LocalizedStringKey? = nil,
            @ViewBuilder control: @escaping () -> Control
        ) {
            self.title = title
            self.titleText = nil
            self.subtitle = subtitle
            self.subtitleText = nil
            self.control = control
        }

        init(
            _ title: LocalizedStringKey,
            subtitleText: String?,
            @ViewBuilder control: @escaping () -> Control
        ) {
            self.title = title
            self.titleText = nil
            self.subtitle = nil
            self.subtitleText = subtitleText
            self.control = control
        }

        init(
            titleText: String,
            subtitle: LocalizedStringKey? = nil,
            @ViewBuilder control: @escaping () -> Control
        ) {
            self.title = nil
            self.titleText = titleText
            self.subtitle = subtitle
            self.subtitleText = nil
            self.control = control
        }

        var body: some View {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    if let titleText {
                        Text(verbatim: titleText)
                            .font(MacUI.LinearTypography.rowTitle)
                            .foregroundStyle(MacUI.Foreground.primary)
                    } else if let title {
                        Text(title)
                            .font(MacUI.LinearTypography.rowTitle)
                            .foregroundStyle(MacUI.Foreground.primary)
                    }

                    if let subtitle {
                        Text(subtitle)
                            .font(MacUI.LinearTypography.rowSubtitle)
                            .foregroundStyle(MacUI.Foreground.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if let subtitleText {
                        Text(verbatim: subtitleText)
                            .font(MacUI.LinearTypography.rowSubtitle)
                            .foregroundStyle(MacUI.Foreground.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 12)

                control()
            }
            .padding(.horizontal, MacUI.LinearMetrics.rowHorizontalPadding)
            .padding(.vertical, MacUI.LinearMetrics.rowVerticalPadding)
            .frame(minHeight: MacUI.LinearMetrics.rowMinHeight, alignment: .leading)
        }
    }

    /// Compact inline alert banner used inside Linear panels (warnings, errors, callouts).
    struct LinearInlineBanner: View {
        let systemImage: String
        let tint: Color
        let message: LocalizedStringKey
        var detail: String?

        init(systemImage: String, tint: Color, message: LocalizedStringKey) {
            self.systemImage = systemImage
            self.tint = tint
            self.message = message
            self.detail = nil
        }

        init(systemImage: String, tint: Color, text: String) {
            self.systemImage = systemImage
            self.tint = tint
            self.message = LocalizedStringKey(text)
            self.detail = text
        }

        var body: some View {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.top, 1)

                if let detail {
                    Text(detail)
                        .font(MacUI.LinearTypography.rowSubtitle)
                        .foregroundStyle(MacUI.Foreground.primary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(message)
                        .font(MacUI.LinearTypography.rowSubtitle)
                        .foregroundStyle(MacUI.Foreground.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(tint.opacity(0.09))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(tint.opacity(0.24), lineWidth: 1)
            )
        }
    }

    // MARK: - Interactive Styles (Stet Warm Orange)

    struct LinearBadge: View {
        private let label: Text
        var tint: Color
        var showDot: Bool

        init(
            text: LocalizedStringKey,
            tint: Color = MacUI.Foreground.secondaryColor,
            showDot: Bool = false
        ) {
            self.label = Text(text)
            self.tint = tint
            self.showDot = showDot
        }

        init(
            verbatim text: String,
            tint: Color = MacUI.Foreground.secondaryColor,
            showDot: Bool = false
        ) {
            self.label = Text(verbatim: text)
            self.tint = tint
            self.showDot = showDot
        }

        var body: some View {
            HStack(spacing: 5) {
                if showDot {
                    Circle()
                        .fill(tint)
                        .frame(width: 5, height: 5)
                }
                label
                    .font(MacUI.LinearTypography.badge)
                    .foregroundStyle(tint)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(tint.opacity(0.11))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(tint.opacity(0.22), lineWidth: 1)
            )
        }
    }
    struct LinearKPICell<Content: View>: View {
        let label: Text
        @ViewBuilder let content: () -> Content

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                label
                    .font(MacUI.LinearTypography.statLabel)
                    .foregroundStyle(MacUI.Foreground.secondary)
                    .lineLimit(1)

                content()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

    }

    struct LinearSegmentedControl<Option: Identifiable & Equatable, Label: View>: View {
        let options: [Option]
        @Binding var selection: Option
        @ViewBuilder let label: (Option) -> Label

        var body: some View {
            HStack(spacing: 2) {
                ForEach(options) { option in
                    let isSelected = selection == option
                    Button {
                        selection = option
                    } label: {
                        label(option)
                            .foregroundStyle(isSelected ? MacUI.Foreground.primary : MacUI.Foreground.secondaryColor)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                        .fill(MacUI.LinearSurfaces.card)
                                        .shadow(color: .black.opacity(0.06), radius: 1, y: 0.5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .linearCard(radius: 6.5, fill: MacUI.LinearSurfaces.elevated)
        }

    }

    extension View {
        func linearCard(radius: CGFloat = MacUI.LinearMetrics.cardCornerRadius, fill: Color = MacUI.LinearSurfaces.card)
            -> some View
        {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            return background(shape.fill(fill)).overlay(shape.strokeBorder(MacUI.LinearSurfaces.hairline, lineWidth: 1))
        }

        func linearToggle() -> some View {
            labelsHidden().toggleStyle(.switch).tint(MacUI.LinearBrand.accent)
        }
    }
#endif
