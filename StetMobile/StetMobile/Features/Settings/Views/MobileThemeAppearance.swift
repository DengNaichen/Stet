import SwiftUI

@propertyWrapper
struct StoredMobileTheme: DynamicProperty {
    @AppStorage(MobileDictationVisualTheme.mobileStorageKey, store: MobileDictationVisualTheme.mobileDefaults)
    private var theme: MobileDictationVisualTheme = .egg

    var wrappedValue: MobileDictationVisualTheme {
        get { theme }
        nonmutating set { theme = newValue }
    }
}

extension MobileDictationVisualTheme {
    var previewColors: [Color] {
        // Preserve the original leading accent and swatch order.
        let colors = self == .beacon || self == .autumn ? palette.idle : palette.speaking
        return [colors.a, colors.b, colors.c].map { Color(red: $0.0, green: $0.1, blue: $0.2) }
    }

    var accentColor: Color {
        previewColors.first ?? .accentColor
    }
}

struct ThemeOrbSwatch: View {
    let theme: MobileDictationVisualTheme
    var size: CGFloat = 34

    var body: some View {
        Circle()
            .fill(
                AngularGradient(
                    colors: theme.previewColors + [theme.previewColors.first ?? .accentColor],
                    center: .center
                )
            )
            .overlay(
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [.white.opacity(0.45), .clear],
                            center: .topLeading,
                            startRadius: 1,
                            endRadius: size * 0.75
                        )
                    )
            )
            .overlay(
                Circle()
                    .strokeBorder(.primary.opacity(0.12), lineWidth: 0.75)
            )
            .frame(width: size, height: size)
    }
}
