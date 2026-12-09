import ApplicationServices
import Foundation

/// All content reads go through the same protection check, including ranged
/// and WebKit reads. Keep AX errors distinct from unsupported attributes.
nonisolated struct CorrectionAX: Sendable {
    var copy: @Sendable (AXUIElement, String) -> (AXError, CFTypeRef?) = { element, name in
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return (status, value)
    }
    var parameterized: @Sendable (AXUIElement, String, CFTypeRef) -> CFTypeRef? = { element, name, parameter in
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &value) == .success
        else { return nil }
        return value
    }
    var wake: @Sendable (AXUIElement) -> Void = { app in
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        let (status, value) = copy(element, name)
        return status == .success ? value : nil
    }

    func permitsContent(_ element: AXUIElement) -> Bool {
        var node = element
        for _ in 0..<48 {
            guard flagsPermitContent(node) else { return false }
            let (status, parent) = copy(node, kAXParentAttribute)
            if status == .attributeUnsupported || status == .noValue { return true }
            guard status == .success, let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            node = unsafeBitCast(parent, to: AXUIElement.self)
        }
        return false
    }

    private func flagsPermitContent(_ element: AXUIElement) -> Bool {
        for name in [kAXSubroleAttribute, "AXProtectedContent"] {
            let (status, flag) = copy(element, name)
            switch status {
            case .attributeUnsupported, .noValue: continue
            case .success:
                if name == kAXSubroleAttribute {
                    guard let subrole = flag as? String, subrole != kAXSecureTextFieldSubrole else { return false }
                } else {
                    guard let protected = flag as? NSNumber, !protected.boolValue else { return false }
                }
            default: return false
            }
        }
        return true
    }

    func focused(
        pid: pid_t, app: AXUIElement, system: AXUIElement = AXUIElementCreateSystemWide(), traverseWindow: Bool = true
    ) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(system, 0.08)
        func owned(_ raw: CFTypeRef?) -> AXUIElement? {
            guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            let field = unsafeBitCast(raw, to: AXUIElement.self)
            var owner: pid_t = 0
            guard AXUIElementGetPid(field, &owner) == .success, owner == pid else { return nil }
            AXUIElementSetMessagingTimeout(field, 0.08)
            return field
        }
        var container: AXUIElement?
        for root in [system, app] {
            guard let field = owned(value(root, kAXFocusedUIElementAttribute)) else { continue }
            let role = value(field, kAXRoleAttribute) as? String
            if role != kAXWindowRole && role != kAXGroupRole && role != kAXApplicationRole { return field }
            guard permitsContent(field) else { return field }
            container = field
        }
        guard traverseWindow else { return container }
        guard let window = owned(value(app, kAXFocusedWindowAttribute)) else { return container }
        guard permitsContent(window) else { return window }
        if let field = owned(value(window, kAXFocusedUIElementAttribute)) { return field }
        // AppKit field editors sometimes report AXFocused only on the child.
        // Inspect focus flags, never read values from candidate siblings.
        var queue = [window]
        var index = 0
        while index < queue.count && index < 48 && !Task.isCancelled {
            let node = queue[index]
            index += 1
            if !CFEqual(node, window), (value(node, kAXFocusedAttribute) as? NSNumber)?.boolValue == true {
                return node
            }
            guard flagsPermitContent(node), queue.count < 48,
                let children = value(node, kAXChildrenAttribute) as? [AXUIElement]
            else { continue }
            queue.append(contentsOf: children.prefix(48 - queue.count).compactMap { owned($0) })
        }
        return container
    }

    func range(_ field: AXUIElement, _ name: String) -> NSRange? {
        guard let raw = value(field, name), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axValue = unsafeBitCast(raw, to: AXValue.self)
        var range = CFRange()
        guard AXValueGetType(axValue) == .cfRange, AXValueGetValue(axValue, .cfRange, &range),
            range.location >= 0, range.length >= 0, range.location <= Int.max - range.length
        else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    func text(_ field: AXUIElement, terminal: Bool) -> String? {
        guard permitsContent(field) else { return nil }
        let limit = 32_768
        func string(_ raw: CFTypeRef?) -> String? {
            guard let text = (raw as? String) ?? (raw as? NSAttributedString)?.string else { return nil }
            return terminal ? String(decoding: text.utf16.suffix(limit), as: UTF16.self) : text
        }
        func ranged(_ range: NSRange) -> String? {
            let length = terminal ? min(limit, range.length) : range.length
            var slice = CFRange(location: NSMaxRange(range) - length, length: length)
            guard let parameter = AXValueCreate(.cfRange, &slice) else { return nil }
            return string(parameterized(field, kAXStringForRangeParameterizedAttribute, parameter))
        }

        if terminal, let viewport = range(field, kAXVisibleCharacterRangeAttribute), viewport.length > 0,
            let text = ranged(viewport), !text.isEmpty
        {
            return text
        }
        var empty: String?
        if !terminal, let text = string(value(field, kAXValueAttribute)) {
            if !text.isEmpty { return text }
            empty = text
        }
        if let count = (value(field, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue,
            count >= 0, terminal || count <= 96_000,
            let text = ranged(NSRange(location: 0, length: count))
        {
            if !text.isEmpty { return text }
            if count == 0 { empty = text }
        }
        if terminal, let text = string(value(field, kAXValueAttribute)) {
            if !text.isEmpty { return text }
            empty = text
        }
        guard let start = value(field, "AXStartTextMarker"), CFGetTypeID(start) == AXTextMarkerGetTypeID(),
            let end = value(field, "AXEndTextMarker"), CFGetTypeID(end) == AXTextMarkerGetTypeID()
        else { return empty }
        let markers = AXTextMarkerRangeCreate(
            nil, unsafeBitCast(start, to: AXTextMarker.self), unsafeBitCast(end, to: AXTextMarker.self))
        return string(parameterized(field, "AXStringForTextMarkerRange", markers)) ?? empty
    }
}
