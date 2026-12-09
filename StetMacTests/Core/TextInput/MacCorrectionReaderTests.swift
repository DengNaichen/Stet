import AppKit
import ApplicationServices
import Foundation
import os
import Testing
@testable import Stet

struct MacCorrectionReaderTests {
    @Test(arguments: [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable", "dev.herdr.app",
    ])
    func routesTerminalBundleIdentifiers(_ id: String) {
        #expect(MacCorrectionReader.isTerminal(id))
        #expect(!MacCorrectionReader.isTerminal(id + ".other"))
    }

    @Test func systemFocusMustBelongToTargetAndFallsBackToApp() {
        let system = AXUIElementCreateSystemWide()
        let pid = getpid()
        let app = AXUIElementCreateApplication(pid)
        let wrong = AXUIElementCreateApplication(1)
        for foreign in [false, true] {
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let ax = CorrectionAX(copy: { root, name in
                guard name == kAXFocusedUIElementAttribute else { return (.attributeUnsupported, nil) }
                if CFEqual(root, system) { return (.success, foreign ? wrong : app) }
                reads.withLock { $0 += 1 }
                return (.success, app)
            })
            let focus = ax.focused(pid: pid, app: app, system: system)
            #expect(focus.map { CFEqual($0, app) } == true)
            #expect(reads.withLock { $0 } == (foreign ? 1 : 0))
        }
    }

    @Test func manualAccessibilityWakesReaderAndCachesAttemptPerProcess() async throws {
        let app = NSRunningApplication.current
        let pid = app.processIdentifier
        let wakes = OSAllocatedUnfairLock(initialState: 0)
        let ax = CorrectionAX(
            copy: { _, name in
                switch name {
                case kAXFocusedUIElementAttribute where wakes.withLock({ $0 }) > 0:
                    return (.success, AXUIElementCreateApplication(pid))
                case kAXRoleAttribute: return (.success, kAXTextFieldRole as CFString)
                case kAXValueAttribute: return (.success, "" as CFString)
                case kAXSelectedTextRangeAttribute:
                    var stale = CFRange(location: 3, length: 1)
                    return (.success, AXValueCreate(.cfRange, &stale))
                default: return (.attributeUnsupported, nil)
                }
            }, wake: { _ in wakes.withLock { $0 += 1 } })
        let reader = MacCorrectionReader(ax: ax, frontmostPID: { pid })
        let capture = try await reader.capture(app: app, inserted: "herder")
        #expect(capture.strategy == "selectionless")
        let root = AXUIElementCreateApplication(pid)
        let now = ProcessInfo.processInfo.systemUptime
        await reader.wakeIfNeeded(root, pid: pid, now: now)
        #expect(wakes.withLock { $0 } == 1)
        await reader.wakeIfNeeded(root, pid: pid, now: now + 61)
        #expect(wakes.withLock { $0 } == 2)
    }

    @Test(arguments: ["secureSubrole", "protected", "attributeError"])
    func protectionStopsEveryContentPath(_ mode: String) {
        let ax = CorrectionAX(
            copy: { _, name in
                switch name {
                case kAXSubroleAttribute:
                    return mode == "secureSubrole"
                        ? (.success, kAXSecureTextFieldSubrole as CFString) : (.attributeUnsupported, nil)
                case "AXProtectedContent":
                    return mode == "protected" ? (.success, kCFBooleanTrue) : (.cannotComplete, nil)
                default: Issue.record("Unexpected content read"); return (.failure, nil)
                }
            },
            parameterized: { _, _, _ in
                Issue.record("Unexpected ranged read"); return nil
            })
        for terminal in [false, true] {
            #expect(ax.text(AXUIElementCreateApplication(getpid()), terminal: terminal) == nil)
        }
    }

    @Test func fallsBackToWebKitMarkerPairOnSameElement() {
        let ax = CorrectionAX(
            copy: { _, name in
                guard ["AXStartTextMarker", "AXEndTextMarker"].contains(name) else {
                    return (.attributeUnsupported, nil)
                }
                var bytes: UInt8 = name == "AXStartTextMarker" ? 0 : 1
                return (.success, AXTextMarkerCreate(nil, &bytes, 1))
            },
            parameterized: { _, name, parameter in
                #expect(name == "AXStringForTextMarkerRange")
                #expect(CFGetTypeID(parameter) == AXTextMarkerRangeGetTypeID())
                return NSAttributedString(string: "WebKit")
            })
        #expect(ax.text(AXUIElementCreateApplication(getpid()), terminal: false) == "WebKit")
    }

    @Test(arguments: [false, true])
    func readsBoundedTerminalRangeWithoutSelectionOrFullValue(_ viewport: Bool) {
        let ax = CorrectionAX(
            copy: { _, name in
                switch name {
                case kAXVisibleCharacterRangeAttribute where viewport:
                    var range = CFRange(location: 90_000, length: 1_000)
                    return (.success, AXValueCreate(.cfRange, &range))
                case kAXNumberOfCharactersAttribute: return (.success, NSNumber(value: 100_000))
                case kAXValueAttribute, kAXSelectedTextRangeAttribute:
                    Issue.record("Unexpected full value or selection read")
                default: break
                }
                return (.attributeUnsupported, nil)
            },
            parameterized: { _, name, parameter in
                var range = CFRange()
                #expect(name == kAXStringForRangeParameterizedAttribute)
                #expect(AXValueGetValue(unsafeBitCast(parameter, to: AXValue.self), .cfRange, &range))
                #expect(range.location == (viewport ? 90_000 : 100_000 - 32_768))
                #expect(range.length == (viewport ? 1000 : 32_768))
                return "prompt" as CFString
            })
        #expect(ax.text(AXUIElementCreateApplication(getpid()), terminal: true) == "prompt")
    }
}

extension MacCorrectionReaderTests {
    @Test func protectedParentStopsDescendantContentReads() {
        let child = AXUIElementCreateApplication(getpid())
        let parent = AXUIElementCreateApplication(1)
        let ax = CorrectionAX(copy: { element, name in
            if name == kAXParentAttribute && CFEqual(element, child) { return (.success, parent) }
            if name == "AXProtectedContent" && CFEqual(element, parent) { return (.success, kCFBooleanTrue) }
            if name == kAXValueAttribute { Issue.record("Read protected descendant") }
            return (.attributeUnsupported, nil)
        })
        #expect(ax.text(child, terminal: true) == nil)
    }
}
