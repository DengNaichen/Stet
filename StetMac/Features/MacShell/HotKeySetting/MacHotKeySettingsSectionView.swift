import KeyboardShortcuts
import SwiftUI

struct MacHotKeySettingsSectionView: View {
    var hotkey: HotkeyBinding = .dictation
    var subtitle: LocalizedStringKey =
        "Press a modifier-plus-key combination such as Control + Space or Command + K."
    var onChange: ((KeyboardShortcuts.Shortcut?) -> Void)?

    var body: some View {
        LinearSettingRow(
            LocalizedStringKey(hotkey.title),
            subtitle: subtitle
        ) {
            KeyboardShortcuts.Recorder(
                for: hotkey.name,
                onChange: { shortcut in
                    AnalyticsService.track("hotkey_changed")
                    onChange?(shortcut)
                }
            )
        }
    }
}

#Preview {
    MacHotKeySettingsSectionView()
        .padding()
        .frame(width: 520)
}
