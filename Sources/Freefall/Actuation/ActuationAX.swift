import AppKit
import ApplicationServices
import FreefallCore

/// Accessibility helpers for the executor.
///
/// Every query sets a short per-element messaging timeout first, so an unresponsive app can
/// stall a call for at most a fraction of a second instead of the 6 s system default. The
/// global (system-wide) timeout is never changed, because that would affect perception too.
enum ActuationAX {
    /// Result of re-reading an element's frame.
    enum FrameReading {
        case frame(CGRect)
        /// The element no longer exists.
        case gone
        /// The frame couldn't be read (timeout, unsupported attribute, no permission).
        case unavailable
    }

    enum PressOutcome: Sendable {
        case performed
        case unsupported
        case failed
    }

    /// Whether the focused element is a password field.
    enum FieldSecurity: Sendable {
        case secure
        case notSecure
        /// The focus couldn't be read (the app didn't answer, or AX failed): it may be secure.
        case unknown
    }

    /// The keyboard focus at one moment.
    struct FocusedField: @unchecked Sendable {
        /// nil when nothing is focused, the focus is in Freefall, or it couldn't be read.
        var element: AXUIElement?
        var role: String?
        var security: FieldSecurity

        /// Both readings name the same (known) element.
        func isSameElement(as other: FocusedField) -> Bool {
            guard let element, let otherElement = other.element else { return false }
            return CFEqual(element, otherElement)
        }
    }

    /// A text element's length (UTF-16 units) and selection, read together.
    struct TextState: Sendable {
        var length: Int?
        var selectionLocation: Int?
        var selectionLength: Int?
    }

    /// The focused text element and its state just before a paste.
    struct TextProbe: @unchecked Sendable {
        let element: AXUIElement
        let state: TextState
    }

    /// Per-element timeout for frame and focus queries.
    static let queryTimeout: Float = 0.3
    /// Second try for a focus read that timed out. Focus reads run off the main thread, so the
    /// longer limit never stalls the UI.
    static let retryTimeout: Float = 1
    /// Per-element timeout for AXPress. Pressing a menu bar item (or an item that opens a modal)
    /// blocks until the menu or modal closes. The request is already delivered when the timeout
    /// hits, so a timeout counts as performed and this short value just bounds the wait.
    static let pressTimeout: Float = 0.1
    private static let textPoll: Duration = .milliseconds(50)

    /// The element's live frame in Quartz global points (position and size read in one round trip).
    static func currentFrame(of element: AXUIElement) -> FrameReading {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values)
        if status == .invalidUIElement { return .gone }
        guard status == .success, let list = values as? [AnyObject], list.count == 2 else { return .unavailable }
        guard let position = axValue(list[0]), let size = axValue(list[1]) else { return .unavailable }

        var origin = CGPoint.zero
        var extent = CGSize.zero
        if AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) {
            return .frame(CGRect(origin: origin, size: extent))
        }
        // Per-attribute failures come back as AXValues of type .axError.
        var error = AXError.success
        if AXValueGetValue(position, .axError, &error), error == .invalidUIElement { return .gone }
        return .unavailable
    }

    /// The system-wide keyboard focus and whether it is a password field, read off the main
    /// thread. A read that times out is retried once with a longer limit; a focus that still
    /// can't be read is `.unknown`, never "not secure". Focus inside Freefall counts as not
    /// secure: keys sent there never reach another app's password field (and the executor hands
    /// the keyboard back to the controlled app before it reads the focus).
    ///
    /// Equivalent to `AXFocusedUIElement` of the system-wide element, but asked of the focused
    /// application directly so the query can carry its own short timeout.
    @MainActor
    static func focusedField() async -> FocusedField {
        let context = FocusContext.current()
        return await Task.detached(priority: .userInitiated) { readFocusedField(context) }.value
    }

    /// The element's frame in screen coordinates (top-left origin), nil if unreadable.
    static func frame(of element: AXUIElement) async -> CGRect? {
        await Task.detached(priority: .userInitiated) {
            func axValue(_ attribute: String) -> AXValue? {
                var raw: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
                      let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
                return unsafeBitCast(raw, to: AXValue.self)
            }
            guard let positionValue = axValue(kAXPositionAttribute),
                  let sizeValue = axValue(kAXSizeAttribute) else { return nil }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(positionValue, .cgPoint, &point), AXValueGetValue(sizeValue, .cgSize, &size),
                  point.x.isFinite, point.y.isFinite, size.width.isFinite, size.height.isFinite else { return nil }
            return CGRect(origin: point, size: size)
        }.value
    }

    /// The focused text element and its current length and selection, to notice when a paste
    /// has landed. Nil when there is no readable text element outside Freefall.
    @MainActor
    static func focusedTextProbe() async -> TextProbe? {
        let context = FocusContext.current()
        return await Task.detached(priority: .userInitiated) { () -> TextProbe? in
            guard case .element(let element) = lookUpFocus(context, timeout: queryTimeout),
                  let state = readTextState(element) else { return nil }
            return TextProbe(element: element, state: state)
        }.value
    }

    /// Waits until `probe`'s element shows at least half of `count` inserted UTF-16 units (by its
    /// length, or by caret position when it reports no length), i.e. the app has handled the
    /// paste. Half, because apps may drop characters (newlines in a single-line field), and
    /// because a smaller change can come from earlier keystrokes the app was still processing.
    /// Returns false after `timeout` or on cancellation. Runs off the main thread.
    static func waitForInsertion(of count: Int, into probe: TextProbe, timeout: TimeInterval) async -> Bool {
        let needed = max(1, count / 2)
        let base = probe.state
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            do { try await Task.sleep(for: textPoll) } catch { return false }
            guard let state = readTextState(probe.element) else { continue }
            if let length = state.length, let baseLength = base.length {
                if length - (baseLength - (base.selectionLength ?? 0)) >= needed { return true }
            } else if let caret = state.selectionLocation, let baseCaret = base.selectionLocation,
                      caret - baseCaret >= needed {
                return true
            }
        }
        return false
    }

    /// Performs AXPress off the main thread if the element supports it.
    static func press(_ element: AXUIElement) async -> PressOutcome {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> PressOutcome in
            AXUIElementSetMessagingTimeout(box.element, pressTimeout)
            var names: CFArray?
            guard AXUIElementCopyActionNames(box.element, &names) == .success,
                  let actions = names as? [String], actions.contains(kAXPressAction) else { return .unsupported }
            switch AXUIElementPerformAction(box.element, kAXPressAction as CFString) {
            case .success, .cannotComplete: return .performed
            default: return .failed
            }
        }.value
    }

    // MARK: - Private

    /// AXUIElement is an immutable CF handle that is safe to use from any thread.
    private struct ElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    /// The frontmost app (fallback for the focused-application lookup) and Freefall's own pid,
    /// captured on the main thread for reads that run in the background.
    private struct FocusContext: Sendable {
        let frontmostPID: pid_t?
        let ownPID: pid_t

        @MainActor
        static func current() -> FocusContext {
            FocusContext(frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                         ownPID: ProcessInfo.processInfo.processIdentifier)
        }
    }

    private enum FocusLookup {
        case element(AXUIElement)
        /// Freefall itself has keyboard focus.
        case ownProcess
        /// The app reports no focused element (or doesn't support the attribute).
        case nothing
        /// The app didn't answer in time.
        case timedOut
        /// No focused app, or AX failed (e.g. no permission).
        case failed
    }

    private static func lookUpFocus(_ context: FocusContext, timeout: Float) -> FocusLookup {
        guard let app = focusedApplication(frontmostPID: context.frontmostPID) else { return .failed }
        // Querying our own process could stall until the timeout while the main thread waits.
        var pid: pid_t = 0
        if AXUIElementGetPid(app, &pid) == .success, pid == context.ownPID { return .ownProcess }
        AXUIElementSetMessagingTimeout(app, timeout)
        var focusedRef: CFTypeRef?
        switch AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focusedRef) {
        case .success:
            guard let focused = axElement(focusedRef) else { return .nothing }
            return .element(focused)
        case .cannotComplete:
            return .timedOut
        case .noValue, .attributeUnsupported, .notImplemented, .invalidUIElement:
            return .nothing
        default:
            return .failed
        }
    }

    private static func readFocusedField(_ context: FocusContext) -> FocusedField {
        for timeout in [queryTimeout, retryTimeout] {
            switch lookUpFocus(context, timeout: timeout) {
            case .element(let element):
                if let field = describe(element, timeout: timeout) { return field }
            case .ownProcess, .nothing:
                return FocusedField(element: nil, role: nil, security: .notSecure)
            case .timedOut:
                continue
            case .failed:
                return FocusedField(element: nil, role: nil, security: .unknown)
            }
        }
        return FocusedField(element: nil, role: nil, security: .unknown)
    }

    /// Role and secure-ness of the focused element; nil when it didn't answer in time or went
    /// away mid-read (focus moved), so the caller tries again.
    private static func describe(_ element: AXUIElement, timeout: Float) -> FocusedField? {
        AXUIElementSetMessagingTimeout(element, timeout)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute] as CFArray
        var values: CFArray?
        switch AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) {
        case .success:
            break
        case .cannotComplete, .invalidUIElement:
            return nil
        default:
            return FocusedField(element: element, role: nil, security: .unknown)
        }
        guard let list = values as? [AnyObject], list.count == 2 else {
            return FocusedField(element: element, role: nil, security: .unknown)
        }
        let secure = kAXSecureTextFieldSubrole as String
        let isSecure = list.contains { ($0 as? String) == secure }
        return FocusedField(element: element, role: list[0] as? String, security: isSecure ? .secure : .notSecure)
    }

    /// Length and selection of a text element; nil if it reports neither.
    private static func readTextState(_ element: AXUIElement) -> TextState? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 2 else { return nil }
        let length = (list[0] as? NSNumber)?.intValue
        var range = CFRange()
        var hasRange = false
        if let value = axValue(list[1]) { hasRange = AXValueGetValue(value, .cfRange, &range) }
        guard length != nil || hasRange else { return nil }
        return TextState(length: length,
                         selectionLocation: hasRange ? range.location : nil,
                         selectionLength: hasRange ? range.length : nil)
    }

    private static func focusedApplication(frontmostPID: pid_t?) -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
           let app = axElement(appRef) {
            return app
        }
        guard let frontmostPID else { return nil }
        return AXUIElementCreateApplication(frontmostPID)
    }

    private static func axElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func axValue(_ object: AnyObject) -> AXValue? {
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        return (object as! AXValue)
    }
}

// MARK: - Re-checking a target

extension ActuationAX {
    /// An element's role, name and enabled state as it is now.
    struct Identity {
        var role: String?
        var title: String?
        var description: String?
        /// `AXEnabled`; nil when the element doesn't report it.
        var enabled: Bool?

        /// The name a person sees: the title, else the description.
        var label: String? {
            for candidate in [title, description] {
                if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
            }
            return nil
        }
    }

    /// Reads role, title, description and enabled state in one round trip; nil when the element can't be read.
    static func identity(of element: AXUIElement) -> Identity? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXEnabledAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 4 else { return nil }
        func string(_ object: AnyObject) -> String? { object as? String }
        return Identity(role: string(list[0]), title: string(list[1]), description: string(list[2]),
                        enabled: boolValue(list[3]))
    }

    /// What is on top at `point` compared with the element about to be clicked.
    enum Coverage {
        case clear
        /// Another app's window is on top (a dialog, a notification, a window that moved).
        case coveredByApp(String)
        /// Another window of the same app is on top (a popover, a new window).
        case coveredByWindow(String?)
        /// A sheet of the target's own window is open and takes the click (a sheet reports its parent
        /// as its window, so this is told apart by the elements' top-level elements).
        case coveredBySheet
        /// Couldn't tell (no hit, Freefall's own overlay on top, an element without a window).
        case unknown
    }

    /// Hit-tests `point` and compares the element found there with `element` (of process `pid`).
    static func coverage(at point: CGPoint, of element: AXUIElement, pid: pid_t) -> Coverage {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, queryTimeout)
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              let hit = hitRef else { return .unknown }
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(hit, &hitPID) == .success else { return .unknown }
        if hitPID == ProcessInfo.processInfo.processIdentifier { return .unknown }
        if hitPID != pid {
            let name = NSRunningApplication(processIdentifier: hitPID)?.localizedName ?? "another app"
            // The Dock and the menu bar sit above everything; elements there have their own pid.
            return .coveredByApp(name)
        }
        guard let hitWindow = window(of: hit), let targetWindow = window(of: element) else { return .unknown }
        if CFEqual(hitWindow, targetWindow) {
            // The target itself under the point (the usual click) can't be behind anything.
            return !CFEqual(hit, element) && isBehindSheet(target: element, hit: hit) ? .coveredBySheet : .clear
        }
        AXUIElementSetMessagingTimeout(hitWindow, queryTimeout)
        var titleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(hitWindow, kAXTitleAttribute as CFString, &titleRef)
        let title = (titleRef as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .coveredByWindow(title?.isEmpty == false ? title : nil)
    }

    private static func window(of element: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &ref) == .success else { return nil }
        return axElement(ref)
    }

    /// Whether the point hits a sheet while the target is in the window behind it: their top-level
    /// elements (window, sheet or drawer) differ and the hit's is a sheet. False when a read fails.
    private static func isBehindSheet(target: AXUIElement, hit: AXUIElement) -> Bool {
        guard let hitTop = attributeElement(hit, kAXTopLevelUIElementAttribute),
              let targetTop = attributeElement(target, kAXTopLevelUIElementAttribute),
              !CFEqual(hitTop, targetTop) else { return false }
        return stringAttribute(hitTop, kAXRoleAttribute) == kAXSheetRole
    }

    private static func attributeElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return axElement(ref)
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    /// A boolean attribute value from a batched read (CFBoolean or a number); nil for anything else,
    /// including the in-place error a batched read gives for an unsupported attribute.
    private static func boolValue(_ object: AnyObject) -> Bool? {
        let type = CFGetTypeID(object)
        if type == CFBooleanGetTypeID() { return CFBooleanGetValue((object as! CFBoolean)) }
        if type == CFNumberGetTypeID() { return (object as? NSNumber)?.boolValue }
        return nil
    }
}

// MARK: - What Return or Space would press

extension ActuationAX {
    /// Children of a window looked at for an open sheet.
    private static let maxSheetSearchChildren = 16
    /// Elements visited, and texts kept, while reading a sheet's or window's text.
    private static let maxTextVisits = 60
    private static let maxTexts = 40
    /// Total time the key check may spend reading. Each read is capped by `queryTimeout`, but the
    /// sheet search and the text walk make up to 80 of them; past this the check stops reading and
    /// judges what it has (an app that slow gets no question from here, the risk gate's check stands).
    private static let keyTargetBudget: UInt64 = 400_000_000

    /// A deadline for the key check's reads.
    private struct ReadBudget {
        let deadline: UInt64

        init(nanoseconds: UInt64) { deadline = DispatchTime.now().uptimeNanoseconds + nanoseconds }

        var isSpent: Bool { DispatchTime.now().uptimeNanoseconds >= deadline }
    }

    /// The focused element and the default button of the sheet or window the keys go to, read live
    /// off the main thread with the short query timeout. The container's text is read only when it
    /// could change the answer (`LiveKeyCheck.needsContainerText`). Nil when the focus couldn't be
    /// read (the app didn't answer, AX failed, or Freefall itself has focus): the caller then relies
    /// on the risk gate's check from when the batch was sent.
    @MainActor
    static func keyTarget(for key: String) async -> LiveKeyCheck.Target? {
        let context = FocusContext.current()
        return await Task.detached(priority: .userInitiated) { readKeyTarget(context, key: key) }.value
    }

    private static func readKeyTarget(_ context: FocusContext, key: String) -> LiveKeyCheck.Target? {
        let budget = ReadBudget(nanoseconds: keyTargetBudget)
        var focused: UIElementInfo?
        var container: AXUIElement?
        switch lookUpFocus(context, timeout: queryTimeout) {
        case .element(let element):
            guard let read = readFocusedForKeys(element) else { return nil }
            focused = read.info
            container = read.topLevel
        case .nothing:
            break
        case .ownProcess, .timedOut, .failed:
            return nil
        }
        // Space, or Return in a text area, presses at most the focused element: when that is not a
        // button that could accept a warning, nothing more can change the answer (typing a note line
        // by line, or Space to scroll, costs two reads).
        let wantsDefault = LiveKeyCheck.defaultButtonCounts(key: key, focused: focused)
        guard wantsDefault || LiveKeyCheck.needsContainerText(key: key, focused: focused, defaultButton: nil) else {
            return LiveKeyCheck.Target(focused: focused, defaultButton: nil)
        }
        if container == nil, !budget.isSpent, let app = focusedApplication(frontmostPID: context.frontmostPID) {
            container = attributeElement(app, kAXFocusedWindowAttribute)
        }
        guard var container, !budget.isSpent else { return LiveKeyCheck.Target(focused: focused, defaultButton: nil) }
        // A sheet takes the keys of its window.
        if stringAttribute(container, kAXRoleAttribute) == kAXWindowRole, let sheet = openSheet(of: container, budget: budget) {
            container = sheet
        }
        guard !budget.isSpent else { return LiveKeyCheck.Target(focused: focused, defaultButton: nil) }
        let defaultButton = wantsDefault ? attributeElement(container, kAXDefaultButtonAttribute).flatMap(buttonInfo) : nil
        var target = LiveKeyCheck.Target(focused: focused, defaultButton: defaultButton)
        if !budget.isSpent, LiveKeyCheck.needsContainerText(key: key, focused: focused, defaultButton: defaultButton) {
            target.containerText = containerText(container, budget: budget)
        }
        return target
    }

    /// The focused element as the key check sees it, and its top-level element (window or sheet).
    private static func readFocusedForKeys(_ element: AXUIElement) -> (info: UIElementInfo, topLevel: AXUIElement?)? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                          kAXEnabledAttribute, kAXTopLevelUIElementAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 6 else { return nil }
        let identity = Identity(role: list[0] as? String, title: list[2] as? String, description: list[3] as? String,
                                enabled: boolValue(list[4]))
        let info = UIElementInfo(id: 0, role: identity.role ?? "", subrole: list[1] as? String, label: identity.label ?? "",
                                 frame: .zero, enabled: identity.enabled ?? true, focused: true)
        return (info, axElement(list[5]))
    }

    /// A button's role, name and enabled state, for the default button.
    private static func buttonInfo(_ element: AXUIElement) -> UIElementInfo? {
        guard let identity = identity(of: element), let role = identity.role else { return nil }
        return UIElementInfo(id: 0, role: role, label: identity.label ?? "", frame: .zero, enabled: identity.enabled ?? true)
    }

    /// The sheet open on `window`, if any (sheets usually come last among its children).
    private static func openSheet(of window: AXUIElement, budget: ReadBudget) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(window, queryTimeout)
        var array: CFArray?
        guard AXUIElementCopyAttributeValues(window, kAXChildrenAttribute as CFString, 0, maxSheetSearchChildren,
                                             &array) == .success,
              let children = array as? [AnyObject] else { return nil }
        for child in children.reversed() {
            guard !budget.isSpent else { return nil }
            guard let element = axElement(child) else { continue }
            if stringAttribute(element, kAXRoleAttribute) == kAXSheetRole { return element }
        }
        return nil
    }

    /// The title and first texts of a sheet or window (`ElementLayers.dialogText`), from a bounded
    /// breadth-first walk that never enters a password field or a web page. Nil when it has none.
    private static func containerText(_ container: AXUIElement, budget: ReadBudget) -> String? {
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute,
                          kAXChildrenAttribute] as CFArray
        var title: String?
        var texts: [String] = []
        var queue = [container]
        var head = 0
        while head < queue.count, head < maxTextVisits, texts.count < maxTexts, !budget.isSpent {
            let element = queue[head]
            head += 1
            AXUIElementSetMessagingTimeout(element, queryTimeout)
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
                  let list = values as? [AnyObject], list.count == 5 else { continue }
            let role = list[0] as? String
            let subrole = list[1] as? String
            if role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole || role == "AXWebArea" { continue }
            if head == 1 {
                title = list[3] as? String
            } else if role == kAXStaticTextRole, let text = (list[2] as? String) ?? (list[3] as? String) {
                texts.append(text)
            }
            let room = maxTextVisits - queue.count
            if room > 0, let children = list[4] as? [AnyObject] {
                queue.append(contentsOf: children.lazy.compactMap(axElement).prefix(room))
            }
        }
        return ElementLayers.dialogText(title: title, texts: texts)
    }
}

// MARK: - Focusing a field

extension ActuationAX {
    /// Asks the app to give `element` keyboard focus (`AXFocused` = true), off the main thread.
    /// True when the app accepted the request; the caller still reads the focus back, because
    /// accepting doesn't always mean the element got it (and AX focus never activates an app).
    static func setFocused(_ element: AXUIElement) async -> Bool {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> Bool in
            AXUIElementSetMessagingTimeout(box.element, queryTimeout)
            return AXUIElementSetAttributeValue(box.element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        }.value
    }

    /// How `focused` relates to `target`: the same element, inside it or around it (within
    /// `maxHops` parents: a combo box and its inner text field), different, or unknown when no
    /// focused element was read. The parent walks run off the main thread and stop at the window.
    static func relation(of focused: AXUIElement?, to target: AXUIElement,
                         maxHops: Int = 4) async -> SetFocusCheck.FocusRelation {
        guard let focused else { return .unknown }
        if CFEqual(focused, target) { return .same }
        let focusedBox = ElementBox(element: focused)
        let targetBox = ElementBox(element: target)
        return await Task.detached(priority: .userInitiated) { () -> SetFocusCheck.FocusRelation in
            if hasAncestor(focusedBox.element, equalTo: targetBox.element, maxHops: maxHops) { return .inside }
            if hasAncestor(targetBox.element, equalTo: focusedBox.element, maxHops: maxHops) { return .around }
            return .different
        }.value
    }

    /// Whether `element` sits inside a web page (an `AXWebArea` among its parents, up to the
    /// window). Nil when the walk couldn't finish: a read failed or it took more than `maxHops`
    /// parents (web form fields sit deep). Callers treat nil as "maybe inside a page".
    static func isInsideWebArea(_ element: AXUIElement, maxHops: Int = 30) async -> Bool? {
        let box = ElementBox(element: element)
        return await Task.detached(priority: .userInitiated) { () -> Bool? in
            var current = box.element
            for _ in 0..<maxHops {
                guard let step = roleAndParent(of: current) else { return nil }
                if step.role == "AXWebArea" { return true }
                if step.role == kAXWindowRole || step.role == kAXApplicationRole { return false }
                // The chain broke before reaching the window: unknown, not "outside a page".
                guard let parent = step.parent else { return nil }
                current = parent
            }
            return nil
        }.value
    }

    /// The process that owns `element` (no round trip to the app).
    static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    /// Walks up from `element` (at most `maxHops` parents, stopping at the window) looking for
    /// `ancestor`.
    private static func hasAncestor(_ element: AXUIElement, equalTo ancestor: AXUIElement, maxHops: Int) -> Bool {
        var current = element
        for _ in 0..<maxHops {
            guard let step = roleAndParent(of: current),
                  step.role != kAXWindowRole, step.role != kAXApplicationRole,
                  let parent = step.parent else { return false }
            if CFEqual(parent, ancestor) { return true }
            current = parent
        }
        return false
    }

    /// Role and parent in one round trip; nil when the element can't be read.
    private static func roleAndParent(of element: AXUIElement) -> (role: String?, parent: AXUIElement?)? {
        AXUIElementSetMessagingTimeout(element, queryTimeout)
        let attributes = [kAXRoleAttribute, kAXParentAttribute] as CFArray
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes, AXCopyMultipleAttributeOptions(), &values) == .success,
              let list = values as? [AnyObject], list.count == 2 else { return nil }
        return (role: list[0] as? String, parent: axElement(list[1]))
    }
}
