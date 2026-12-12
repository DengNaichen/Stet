#if os(macOS)
    import Combine
    import Foundation
    import Testing

    @testable import Stet

    @MainActor
    @Suite("Mac App Session Controller Settings", .serialized)
    struct MacAppSessionControllerSettingsTests {
        @Test func applyDockVisibilityForwardsValueToPresentationController() {
            let defaults = TestSupport.makeUserDefaults()
            let subject = SessionFixture(defaults: defaults)

            subject.session.applyDockVisibility(showInDock: true)
            subject.session.applyDockVisibility(showInDock: false)

            #expect(subject.shell.applyDockVisibilityCalls == [true, false])
        }

        @Test func openSettingsForwardsCurrentPreferenceAndRunsAction() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.showInDock)
            let subject = SessionFixture(defaults: defaults)
            var actionDidRun = false

            subject.session.openSettings {
                actionDidRun = true
            }

            #expect(subject.shell.openSettingsCalls == [true])
            #expect(actionDidRun)
        }

        @Test func settingsDidAppearForwardsCurrentPreference() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(false, forKey: MacPreferences.showInDock)
            let subject = SessionFixture(defaults: defaults)

            subject.session.settingsDidAppear()

            #expect(subject.shell.settingsDidAppearCalls == [false])
        }

        @Test func settingsDidDisappearForwardsCurrentPreference() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.showInDock)
            let subject = SessionFixture(defaults: defaults)

            subject.session.settingsDidDisappear()

            #expect(subject.shell.settingsDidDisappearCalls == [true])
        }

        @Test func refreshRuntimeFromSettingsAppliesDockSettingAndNotifiesChange() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.showInDock)
            let subject = SessionFixture(defaults: defaults)
            var onChangeCount = 0
            subject.session.onChange = {
                onChangeCount += 1
            }

            subject.session.refreshRuntimeFromSettings()

            #expect(subject.shell.applyDockVisibilityCalls == [true])
            #expect(onChangeCount == 1)
        }

        @Test func applyOnboardingAppearanceThemePersistsSelectedThemeImmediately() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(false, forKey: MacPreferences.onboardingCompleted)
            let subject = SessionFixture(defaults: defaults)

            let appearance = MacAppearanceSettingsViewModel(defaults: defaults)
            appearance.updateShaderTheme(.autumn, persist: false)
            appearance.applySelectedTheme()

            #expect(
                defaults.string(forKey: MacPreferences.shaderTheme)
                    == MacDictationVisualTheme.autumn.rawValue
            )
            #expect(appearance.hasAppliedSelectedTheme)

            subject.session.finishOnboarding()

            #expect(defaults.bool(forKey: MacPreferences.onboardingCompleted))
            #expect(
                defaults.string(forKey: MacPreferences.shaderTheme)
                    == MacDictationVisualTheme.autumn.rawValue
            )
        }

        @Test func finishOnboardingDoesNotPersistThemeWithoutApply() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(false, forKey: MacPreferences.onboardingCompleted)
            let subject = SessionFixture(defaults: defaults)

            let appearance = MacAppearanceSettingsViewModel(defaults: defaults)
            appearance.updateShaderTheme(.autumn, persist: false)
            subject.session.finishOnboarding()

            #expect(defaults.bool(forKey: MacPreferences.onboardingCompleted))
            #expect(defaults.string(forKey: MacPreferences.shaderTheme) == nil)
        }

        @Test func disablingDebugForceOnboardingRestoresCompletedOnboardingInDebugBuilds() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(false, forKey: MacPreferences.onboardingCompleted)
            defaults.set(true, forKey: MacPreferences.debugForceOnboarding)
            let subject = SessionFixture(defaults: defaults)

            subject.session.setDebugForceOnboardingEnabled(false)

            #expect(defaults.bool(forKey: MacPreferences.debugForceOnboarding) == false)
            #expect(defaults.bool(forKey: MacPreferences.onboardingCompleted))
            #expect(subject.session.onboardingStep == .done)
        }
    }
#endif
