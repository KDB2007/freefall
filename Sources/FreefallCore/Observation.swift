import CoreGraphics
import Foundation

/// One UI element from the frontmost app's accessibility tree.
public struct UIElementInfo: Sendable, Equatable {
    /// Id the model uses (`#12`). Ids are reassigned on every observation.
    public var id: Int
    /// Raw AX role, e.g. "AXButton".
    public var role: String
    public var subrole: String?
    /// Best human label: title, description, placeholder or help (already trimmed).
    public var label: String
    /// Current value (text field contents, checkbox 0/1, slider value). Nil for secure fields.
    public var value: String?
    /// Frame in Quartz global points.
    public var frame: CGRect
    public var enabled: Bool
    public var focused: Bool
    public var selected: Bool
    /// Top-level item of the app's menu bar ("File", "Edit", …).
    public var isMenuBarItem: Bool
    /// The menu, popover, sheet or dialog the element is in (drawn above the window), if any.
    public var layer: ElementLayer?
    /// The text of the sheet, dialog or popover the element is in (title and message, at most
    /// `ElementLayers.dialogTextLimit` characters), for judging what its buttons confirm.
    public var dialog: String?
    /// The full length of the value (UTF-16 units) when the perception layer knows it: `value` is capped,
    /// so this is what shows an edit past the cap (see `ScreenFingerprint`). Not shown to the model.
    public var valueLength: Int?

    public init(id: Int, role: String, subrole: String? = nil, label: String, value: String? = nil,
                frame: CGRect, enabled: Bool = true, focused: Bool = false, selected: Bool = false,
                isMenuBarItem: Bool = false, layer: ElementLayer? = nil, dialog: String? = nil,
                valueLength: Int? = nil) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.label = label
        self.value = value
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.isMenuBarItem = isMenuBarItem
        self.layer = layer
        self.dialog = dialog
        self.valueLength = valueLength
    }

    public var isSecure: Bool { role == "AXSecureTextField" || subrole == "AXSecureTextField" }
    public var isTextInput: Bool {
        Self.textInputRoles.contains(role) || subrole == "AXSearchField"
    }

    /// Roles that take typed text.
    public static let textInputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSecureTextField", "AXComboBox", "AXSearchField",
    ]
}

/// Everything the model is told about the screen at one moment.
public struct ScreenObservation: Sendable {
    public var appName: String
    public var bundleID: String?
    public var pid: Int32
    public var windowTitle: String?
    public var canvas: Canvas
    public var elements: [UIElementInfo]
    /// Mouse position in Quartz global points.
    public var cursor: CGPoint
    /// JPEG rendered at exactly `canvas.size`, when requested and available.
    public var screenshotJPEG: Data?
    /// Names of regular apps that are running (for `open`).
    public var runningApps: [String]
    /// The element list was cut short (time budget or element cap).
    public var truncated: Bool
    /// False when Accessibility permission is missing (no element list).
    public var accessibilityAvailable: Bool
    /// False when Screen Recording permission is missing (no screenshots).
    public var screenRecordingAvailable: Bool
    /// How long perception took, for latency instrumentation.
    public var captureMilliseconds: Int
    public var timestamp: Date

    public init(appName: String, bundleID: String? = nil, pid: Int32 = 0, windowTitle: String? = nil,
                canvas: Canvas, elements: [UIElementInfo] = [], cursor: CGPoint = .zero,
                screenshotJPEG: Data? = nil, runningApps: [String] = [], truncated: Bool = false,
                accessibilityAvailable: Bool = true, screenRecordingAvailable: Bool = true,
                captureMilliseconds: Int = 0, timestamp: Date = Date()) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.canvas = canvas
        self.elements = elements
        self.cursor = cursor
        self.screenshotJPEG = screenshotJPEG
        self.runningApps = runningApps
        self.truncated = truncated
        self.accessibilityAvailable = accessibilityAvailable
        self.screenRecordingAvailable = screenRecordingAvailable
        self.captureMilliseconds = captureMilliseconds
        self.timestamp = timestamp
    }

    public var focusedElement: UIElementInfo? { elements.first(where: \.focused) }
}

/// Renders an observation as the compact text block the model reads.
public enum ObservationFormatter {

    /// Short role names keep the element list small.
    public static func roleName(_ role: String, subrole: String? = nil) -> String {
        if subrole == "AXSearchField" { return "search" }
        if subrole == "AXSecureTextField" { return "password" }
        if subrole == "AXTabButton" { return "tab" }
        if subrole == "AXCloseButton" { return "close-button" }
        if subrole == "AXMinimizeButton" { return "minimize-button" }
        if subrole == "AXFullScreenButton" || subrole == "AXZoomButton" { return "zoom-button" }
        switch role {
        case "AXButton": return "button"
        case "AXTextField": return "field"
        case "AXTextArea": return "textarea"
        case "AXSecureTextField": return "password"
        case "AXCheckBox": return "checkbox"
        case "AXRadioButton": return "radio"
        case "AXPopUpButton": return "popup"
        case "AXComboBox": return "combobox"
        case "AXMenuButton": return "menubutton"
        case "AXLink": return "link"
        case "AXMenuItem": return "menuitem"
        case "AXMenuBarItem": return "menu"
        case "AXStaticText": return "text"
        case "AXHeading": return "heading"
        case "AXImage": return "image"
        case "AXSlider": return "slider"
        case "AXIncrementor", "AXStepper": return "stepper"
        case "AXCell": return "cell"
        case "AXRow": return "row"
        case "AXOutlineRow": return "row"
        case "AXDisclosureTriangle": return "disclosure"
        case "AXTab": return "tab"
        case "AXTabGroup": return "tabs"
        case "AXColorWell": return "color"
        case "AXDateField": return "date"
        case "AXSwitch": return "switch"
        case "AXToolbar": return "toolbar"
        case "AXGroup": return "group"
        case "AXList": return "list"
        case "AXTable": return "table"
        case "AXScrollArea": return "scroll"
        case "AXWebArea": return "webpage"
        case "AXSheet": return "sheet"
        case "AXDialog": return "dialog"
        case "AXWindow": return "window"
        default:
            let trimmed = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
            return clean(trimmed.lowercased(), max: 40)
        }
    }

    /// Formats one element line, e.g. `#7 field "Search" ="cats" @640,52 520x28 (focused)`.
    /// - Parameter showLayer: Adds ` (in sheet)` and the like for an element in a layer (`format`
    ///   leaves it out when nothing is behind the layer, and for menu items in a menu).
    public static func line(for e: UIElementInfo, canvas: Canvas, showLayer: Bool = true) -> String {
        var s = "#\(e.id) \(roleName(e.role, subrole: e.subrole))"
        let label = clean(e.label, max: 70)
        if !label.isEmpty { s += " \"\(label)\"" }
        if let v = e.value, !e.isSecure {
            let vv = clean(v, max: 90)
            let isToggle = ["AXCheckBox", "AXRadioButton", "AXSwitch"].contains(e.role)
            if isToggle {
                if vv == "1" { s += " (on)" } else if vv == "0" { s += " (off)" }
            } else if !vv.isEmpty, vv != label {
                s += " =\"\(vv)\""
            }
        }
        let c = canvas.toCanvas(e.frame)
        s += " @\(Int(c.midX.rounded())),\(Int(c.midY.rounded()))"
        if e.isTextInput || c.width >= 160 || c.height >= 80 {
            s += " \(Int(c.width.rounded()))x\(Int(c.height.rounded()))"
        }
        if e.focused { s += " (focused)" }
        if e.selected { s += " (selected)" }
        if !e.enabled { s += " (disabled)" }
        if showLayer, let layer = e.layer, !(layer == .menu && e.role == "AXMenuItem") {
            s += " (in \(layer.rawValue))"
        }
        return s
    }

    /// Longest sheet or dialog text in the screen header.
    static let layerHeaderLimit = 120

    /// `open sheet: "Delete 3 items? This cannot be undone."` for each distinct sheet, dialog or popover
    /// with text (at most two), so the model reads what the layer asks before its buttons.
    static func layerHeaders(_ elements: [UIElementInfo]) -> [String] {
        var lines: [String] = []
        var seen = Set<String>()
        for e in elements {
            guard let layer = e.layer, layer != .menu, let text = e.dialog, seen.insert(text).inserted else { continue }
            lines.append("open \(layer.rawValue): \"\(clean(text, max: layerHeaderLimit))\"")
            if lines.count == 2 { break }
        }
        return lines
    }

    /// The full `<screen>` block.
    public static func format(_ obs: ScreenObservation, feedback: [String] = []) -> String {
        var out: [String] = []
        let time = timeFormatter.string(from: obs.timestamp)
        out.append("<screen time=\"\(time)\">")
        var header = "app: \(clean(obs.appName, max: 60))"
        if let w = obs.windowTitle, !w.isEmpty { header += "  window: \"\(clean(w, max: 80))\"" }
        out.append(header)
        if let note = AppNotes.note(forBundleID: obs.bundleID) {
            out.append("app notes: " + clean(note, max: 300))
        }
        if let learned = AppNotes.learnedNote(forBundleID: obs.bundleID) {
            out.append("learned in this app: " + clean(learned, max: 400))
        }
        let cur = obs.canvas.toCanvas(obs.cursor)
        out.append("canvas: \(Int(obs.canvas.size.width))x\(Int(obs.canvas.size.height))  cursor: \(Int(cur.x.rounded())),\(Int(cur.y.rounded()))")
        // What the user is pointing at: deictic instructions ("click that", "what's this?")
        // resolve against the smallest element under the cursor.
        if let hit = obs.elements.filter({ !$0.frame.isEmpty && $0.frame.contains(obs.cursor) })
            .min(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }) {
            var pointer = "pointer: over #\(hit.id) \(roleName(hit.role, subrole: hit.subrole))"
            let label = clean(hit.label, max: 40)
            if !label.isEmpty { pointer += " \"\(label)\"" }
            out.append(pointer)
        }

        if obs.screenshotJPEG != nil {
            out.append("screenshot: attached (same coordinate space as the canvas)")
        }
        if !obs.accessibilityAvailable {
            out.append("elements: unavailable (Accessibility permission missing) — use screenshot coordinates")
        } else {
            let menu = obs.elements.filter(\.isMenuBarItem)
            if !menu.isEmpty {
                out.append("menu: " + menu.map { "#\($0.id) \(clean($0.label, max: 24))" }.joined(separator: "  "))
            }
            let rest = obs.elements.filter { !$0.isMenuBarItem }
            out.append(contentsOf: layerHeaders(rest))
            if rest.isEmpty {
                out.append("elements: none found — use a screenshot (`look screenshot`) and click by coordinates")
            } else {
                out.append("elements:")
                // When everything is in one layer (a dialog window), there's nothing behind to tell it from.
                let showLayer = rest.contains { $0.layer == nil } || Set(rest.map(\.layer)).count > 1
                for e in rest { out.append(line(for: e, canvas: obs.canvas, showLayer: showLayer)) }
                if obs.truncated { out.append("… (list truncated; scroll or take a screenshot to see more)") }
            }
        }
        if !obs.runningApps.isEmpty {
            out.append("running apps: " + obs.runningApps.prefix(30).map { clean($0, max: 60) }.joined(separator: ", "))
        }
        if !feedback.isEmpty {
            out.append("results of your last commands:")
            for f in feedback.suffix(12) { out.append("- " + clean(f, max: 200)) }
        }
        out.append("</screen>")
        return out.joined(separator: "\n")
    }

    /// Makes screen text (labels, values, titles, app names, feedback) safe to quote on one line:
    /// every line break, control character and run of spaces becomes a single space, `"` becomes `'`,
    /// and a `<` that could open a tag becomes `‹`, so on-screen text can never look like the end of
    /// the `<screen>` block or a `<user>` message. Truncated to `max` characters.
    static func clean(_ s: String, max: Int) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingSpace = false
        var iterator = s.unicodeScalars.makeIterator()
        var next = iterator.next()
        while let scalar = next {
            next = iterator.next()
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator, .spaceSeparator:
                pendingSpace = !scalars.isEmpty // Leading and trailing spaces are dropped.
                continue
            case .format:
                // Invisible (zero-width space, joiners, direction marks): dropped, so "Se\u{200B}nd" reads
                // as "Send" to the model and to the risk gate.
                continue
            default:
                break
            }
            if pendingSpace {
                scalars.append(" ")
                pendingSpace = false
            }
            switch scalar {
            case "\"": scalars.append("'")
            case "<" where next.map(startsTag) ?? false: scalars.append("‹")
            default: scalars.append(scalar)
            }
        }
        var t = String(scalars)
        if t.count > max { t = String(t.prefix(max - 1)) + "…" }
        return t
    }

    /// `<` followed by this could read as a tag (`<screen>`, `</user>`, `<!--`, `<?xml`).
    private static func startsTag(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "/" || scalar == "!" || scalar == "?" || scalar.properties.isAlphabetic
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

/// A hash of what an observation shows (app, window, every element's role, label, value, state, layer and
/// rounded frame), to notice that commands changed nothing. nil when the screen has too few elements to tell.
public enum ScreenFingerprint {
    public static func of(_ observation: ScreenObservation) -> Int? {
        guard observation.accessibilityAvailable, observation.elements.count >= 3 else { return nil }
        var hasher = Hasher()
        hasher.combine(observation.appName)
        hasher.combine(observation.windowTitle)
        for element in observation.elements {
            hasher.combine(element.role)
            hasher.combine(element.label)
            hasher.combine(element.value)
            hasher.combine(element.valueLength)
            hasher.combine(element.focused)
            hasher.combine(element.selected)
            hasher.combine(element.enabled)
            hasher.combine(element.layer)
            hasher.combine(Int(element.frame.minX.rounded()))
            hasher.combine(Int(element.frame.minY.rounded()))
            hasher.combine(Int(element.frame.width.rounded()))
            hasher.combine(Int(element.frame.height.rounded()))
        }
        return hasher.finalize()
    }
}
