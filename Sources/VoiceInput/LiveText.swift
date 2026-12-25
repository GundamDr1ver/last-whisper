import AppKit
import ApplicationServices
import Carbon

/// One paste per recording. Capture the caret at stop and never rewrite existing text.
@MainActor
final class DictationDelivery {
    private static let maxVerifiedValueLength = 2048

    private var target: NSRunningApplication?
    private var focus: AXUIElement?
    private var selection: NSRange?
    private var characterCount: Int?
    private var value: String?
    private var changed = false
    private var monitors: [Any] = []
    private var activation: NSObjectProtocol?
    private let eventTag: Int64 = 0x564F494345
    private var clipboardRestore: Task<Void, Never>?
    private var pendingClipboard: (snapshot: ClipboardSnapshot, change: Int)?
    private var preCapturedClipboard: (snapshot: ClipboardSnapshot, change: Int)?
    private(set) var appName = ""
    private(set) var windowTitle = ""

    var polishingContext: PolishPrompt.Context {
        PolishPrompt.makeContext(appName: appName, windowTitle: windowTitle)
    }

    func capture() throws {
        end()
        guard !IsSecureEventInputEnabled(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw Failure("请先点击目标文字框，再按 F13。") }
        guard AccessibilityPermission.canControl(app) else {
            throw Failure(AccessibilityPermission.deniedMessage(for: app))
        }
        target = app
        appName = app.localizedName ?? app.bundleIdentifier ?? ""
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)

        // Batch focus + focused window lookup in a single Mach IPC round-trip.
        // Only enable AXManualAccessibility when focus lookup initially returns nil.
        var appAttrs = multipleAttributes(application, [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute])
        var focusedElement = asAXElement(appAttrs[kAXFocusedUIElementAttribute])
        if focusedElement == nil {
            AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            appAttrs = multipleAttributes(application, [kAXFocusedUIElementAttribute, kAXFocusedWindowAttribute])
            focusedElement = asAXElement(appAttrs[kAXFocusedUIElementAttribute])
        }
        if let window = asAXElement(appAttrs[kAXFocusedWindowAttribute]) {
            windowTitle = attribute(window, kAXTitleAttribute) as? String ?? ""
        } else {
            windowTitle = ""
        }
        focus = focusedElement
        if let focus {
            let attrs = multipleAttributes(focus, [
                kAXSubroleAttribute,
                kAXSelectedTextRangeAttribute,
                kAXNumberOfCharactersAttribute
            ])
            guard attrs[kAXSubroleAttribute] as? String != kAXSecureTextFieldSubrole else {
                throw Failure("无法向密码框输入。")
            }
            selection = parseRange(attrs[kAXSelectedTextRangeAttribute])
            characterCount = (attrs[kAXNumberOfCharactersAttribute] as? NSNumber)?.intValue
            // Only copy full text content for short fields; large documents use characterCount + selection + event monitors.
            if characterCount == nil || (characterCount ?? 0) <= Self.maxVerifiedValueLength {
                value = attribute(focus, kAXValueAttribute) as? String
            }
        }
        changed = false
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
        }) { monitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }; return event
        }) { monitors.append(monitor) }
        activation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.changed = true }
        }
    }

    /// Captures the current pasteboard while ASR/Polish is in flight so `deliver(_:)`
    /// does not stall on rich/image clipboard serialization right before Cmd+V.
    func prepareClipboardSnapshot() {
        let clipboard = NSPasteboard.general
        let change = clipboard.changeCount
        if pendingClipboard?.change == change || preCapturedClipboard?.change == change { return }
        preCapturedClipboard = (ClipboardSnapshot(clipboard), change)
    }

    private func observe(_ event: NSEvent) {
        guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != eventTag else { return }
        if event.type == .keyDown && [UInt16(kVK_F13), UInt16(kVK_F5)].contains(event.keyCode) { return }
        changed = true
    }

    func deliver(_ text: String) async throws {
        try Task.checkCancellation()
        guard !changed, let target, !target.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
            throw Failure("识别期间输入位置已改变，取消自动输入。")
        }
        guard AccessibilityPermission.canControl(target) else {
            throw Failure(AccessibilityPermission.deniedMessage(for: target))
        }
        guard !IsSecureEventInputEnabled() else {
            throw Failure("当前输入环境已锁定，取消自动输入。")
        }
        let application = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.2)
        let current = focused(application)
        if let focus {
            guard let current, CFEqual(current, focus) else {
                throw Failure("目标文字框已改变，取消自动输入。")
            }
            var needed: [String] = []
            if selection != nil { needed.append(kAXSelectedTextRangeAttribute) }
            if characterCount != nil { needed.append(kAXNumberOfCharactersAttribute) }
            if value != nil { needed.append(kAXValueAttribute) }
            if !needed.isEmpty {
                let attrs = multipleAttributes(focus, needed)
                if let selection {
                    let currentSelection = parseRange(attrs[kAXSelectedTextRangeAttribute]) ?? selected(focus)
                    guard currentSelection == selection else {
                        throw Failure("光标已改变，取消自动输入。")
                    }
                }
                if let characterCount {
                    let currentCount = (attrs[kAXNumberOfCharactersAttribute] as? NSNumber)?.intValue
                    if let currentCount, currentCount != characterCount {
                        throw Failure("文字已被编辑，取消自动输入。")
                    }
                }
                if let value {
                    let currentValue = (attrs[kAXValueAttribute] as? String) ?? (attribute(focus, kAXValueAttribute) as? String)
                    guard currentValue == value else {
                        throw Failure("文字已被编辑，取消自动输入。")
                    }
                }
            }
        } else if let current, attribute(current, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
            throw Failure("无法向密码框输入。")
        }

        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            throw Failure("无法发送输入事件。")
        }
        let clipboard = NSPasteboard.general
        let currentChange = clipboard.changeCount
        let saved: ClipboardSnapshot
        if let pendingClipboard, currentChange == pendingClipboard.change {
            saved = pendingClipboard.snapshot
        } else if let preCapturedClipboard, currentChange == preCapturedClipboard.change {
            saved = preCapturedClipboard.snapshot
        } else {
            saved = ClipboardSnapshot(clipboard)
        }
        clipboardRestore?.cancel()
        pendingClipboard = nil
        preCapturedClipboard = nil
        clipboard.clearContents()
        guard clipboard.setString(text, forType: .string) else { throw Failure("无法准备输入文字。") }
        let ownChange = clipboard.changeCount
        for event in [down, up] {
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: eventTag)
            event.postToPid(target.processIdentifier)
        }
        // Restoration must not keep dictation busy after the text is already pasted.
        pendingClipboard = (saved, ownChange)
        clipboardRestore = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            guard let self, self.pendingClipboard?.change == ownChange else { return }
            if clipboard.changeCount == ownChange { saved.restore(to: clipboard) }
            self.pendingClipboard = nil
            self.clipboardRestore = nil
        }
    }

    func end() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        target = nil
        focus = nil
        selection = nil
        characterCount = nil
        value = nil
        preCapturedClipboard = nil
        appName = ""
        windowTitle = ""
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private func multipleAttributes(_ element: AXUIElement, _ names: [String]) -> [String: CFTypeRef] {
        guard !names.isEmpty else { return [:] }
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values)
        guard status == .success, let array = values as? [AnyObject], array.count == names.count else {
            var fallback: [String: CFTypeRef] = [:]
            for name in names {
                if let value = attribute(element, name) { fallback[name] = value }
            }
            return fallback
        }
        var result: [String: CFTypeRef] = [:]
        result.reserveCapacity(names.count)
        for (index, name) in names.enumerated() {
            let item = array[index]
            if CFGetTypeID(item) == AXValueGetTypeID(),
               AXValueGetType(item as! AXValue) == .axError {
                continue
            }
            result[name] = item
        }
        return result
    }

    private func asAXElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func focused(_ application: AXUIElement) -> AXUIElement? {
        asAXElement(attribute(application, kAXFocusedUIElementAttribute))
    }

    private func selected(_ element: AXUIElement) -> NSRange? {
        parseRange(attribute(element, kAXSelectedTextRangeAttribute))
    }

    private func parseRange(_ value: CFTypeRef?) -> NSRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
}
