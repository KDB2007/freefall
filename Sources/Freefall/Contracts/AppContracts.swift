import AppKit
import ApplicationServices
import FreefallCore

// Shared contracts between the app's components. Every component codes only against
// these declarations and FreefallCore, so each can be built and checked on its own.
//
// COORDINATES: unless a name says otherwise, every CGPoint/CGRect in these contracts is in
// Quartz global display coordinates — origin at the top-left of the primary display,
// y grows downward, units are points (the space of CGEvent and the Accessibility API).
// Use `ScreenGeometry` to convert to/from Cocoa (AppKit, bottom-left origin) when drawing.

// MARK: - Geometry

enum ScreenGeometry {
    /// Height of the primary display (the one whose Cocoa origin is (0,0)); the pivot between the two spaces.
    static var primaryHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? NSScreen.main?.frame.height ?? 0
    }

    static func cocoaPoint(fromQuartz p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    static func quartzPoint(fromCocoa p: CGPoint) -> CGPoint {
        CGPoint(x: p.x, y: primaryHeight - p.y)
    }

    static func cocoaRect(fromQuartz r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    static func quartzRect(fromCocoa r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
    }

    /// A screen's frame in Quartz global coordinates.
    static func quartzFrame(of screen: NSScreen) -> CGRect {
        quartzRect(fromCocoa: screen.frame)
    }

    /// The screen containing a Quartz point (nil if the point is off every display).
    static func screen(containingQuartz p: CGPoint) -> NSScreen? {
        NSScreen.screens.first { quartzFrame(of: $0).insetBy(dx: -1, dy: -1).contains(p) }
    }

    /// CoreGraphics display id of an NSScreen.
    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }
}

// MARK: - Synthetic input tagging

enum SyntheticInput {
    /// Stamped into `CGEventField.eventSourceUserData` on every event Freefall posts, so the
    /// user-activity monitor can tell the agent's input apart from the user's.
    static let eventTag: Int64 = 0x4652_4545 // "FREE"

    /// `ProcessInfo.processInfo.systemUptime` of the most recent synthetic event (main actor only).
    @MainActor static var lastPostUptime: TimeInterval = 0
}

// MARK: - Perception → Actuation

/// An element from the latest observation, with a live AX handle for re-reading its frame.
struct ResolvedElement {
    var info: UIElementInfo
    var axElement: AXUIElement?
    var pid: pid_t
}

/// Implemented by the perception engine; used by the executor to turn `#12` into a place on screen.
@MainActor
protocol ElementResolving: AnyObject {
    /// Element `id` from the most recent `observe` call, or nil if unknown.
    func resolve(elementID: Int) -> ResolvedElement?
    /// The canvas of the most recent observation (maps model coordinates to the screen).
    var currentCanvas: Canvas { get }
    var lastObservation: ScreenObservation? { get }
}

// MARK: - Overlay

/// A drawing request with everything resolved to Quartz global coordinates.
struct ResolvedAnnotation {
    var kind: Annotation.Kind
    /// The area the annotation refers to (circle/box/highlight around it, arrow points at it, note sits next to it).
    var rect: CGRect?
    /// Polyline points for `.path`.
    var points: [CGPoint]
    var label: String?
    /// nil = the overlay's default accent color.
    var color: NSColor?
}

/// The transparent, click-through layer above every app.
@MainActor
protocol OverlayPresenting: AnyObject {
    @discardableResult func showAnnotation(_ annotation: ResolvedAnnotation) -> UUID
    func removeAnnotation(_ id: UUID)
    func clearAnnotations()
    /// Animate the agent's cursor badge to a point (it follows the real pointer the executor moves).
    func moveAgentCursor(to point: CGPoint, duration: TimeInterval)
    func showClickRipple(at point: CGPoint)
    /// A ring pulse on a click target just before the click lands (the agent is aiming here).
    func showTargetHalo(at point: CGPoint)
    func hideAgentCursor()
    /// A subtle screen-edge glow while the agent is working.
    func setWorking(_ working: Bool)
}

// MARK: - Command panel

@MainActor
protocol PanelDelegate: AnyObject {
    func panelSubmitted(_ text: String)
    func panelRequestedStop()
    func panelToggledVoice()
    func panelRequestedNewConversation()
    func panelRequestedSettings()
    func panelSelectedModel(_ modelID: String)
}

/// The floating command bar. Also the agent loop's `AgentUI`.
@MainActor
protocol PanelPresenting: AgentUI {
    var delegate: PanelDelegate? { get set }
    var isVisible: Bool { get }
    func show()
    func hide()
    func toggle()
    /// Show (if needed) and put the caret in the text field.
    func focusInput()
    func setListening(_ listening: Bool)
    /// Microphone level 0…1 for the waveform.
    func setVoiceLevel(_ level: Float)
    /// Words heard but not yet sent; nil to clear.
    func setLiveTranscript(_ text: String?)
    func setModel(_ modelID: String)
    /// A persistent hint such as "Claude Code isn't signed in — run `claude auth login`"; nil to clear.
    func setSetupHint(_ text: String?)
    /// Words the recognizer committed: shown while the task starts (idle), or added as a follow-up (busy).
    func voiceCommitted(_ text: String)
    /// The user asked to stop the running task (it ends as Stopped rather than Done).
    func noteStopRequested()
}

// MARK: - Voice

@MainActor
protocol SpeechListening: AnyObject {
    var isListening: Bool { get }
    /// The current not-yet-committed transcript (replaces the previous value).
    var onPartial: ((String) -> Void)? { get set }
    /// A committed chunk of speech, sent after the user pauses.
    var onUtterance: ((String) -> Void)? { get set }
    /// Input level 0…1, ~20×/s while listening.
    var onLevel: ((Float) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }
    func start() async throws
    func stop()
}

// MARK: - User activity

@MainActor
protocol UserActivityMonitoring: AnyObject {
    /// Set by the app while the agent is working; takeover detection only fires when true.
    var agentActive: Bool { get set }
    /// The user moved the mouse / clicked / typed (real input, not Freefall's) while the agent was active.
    var onUserTakeover: (() -> Void)? { get set }
    /// After a takeover, the user has been still for a moment.
    var onUserIdle: (() -> Void)? { get set }
    /// Escape pressed twice within one second (anywhere).
    var onDoubleEscape: (() -> Void)? { get set }
    func start()
    func stop()
}

// MARK: - Permissions

enum PermissionKind: String, CaseIterable, Identifiable {
    case screenRecording, accessibility, microphone, speechRecognition

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .screenRecording: return "Screen Recording"
        case .accessibility: return "Accessibility"
        case .microphone: return "Microphone"
        case .speechRecognition: return "Speech Recognition"
        }
    }

    var purpose: String {
        switch self {
        case .screenRecording: return "See your screen (screenshots for the model)."
        case .accessibility: return "Read app controls, click and type for you."
        case .microphone: return "Hear your voice instructions (optional)."
        case .speechRecognition: return "Turn speech into text on your Mac (optional)."
        }
    }

    var isRequired: Bool { self == .screenRecording || self == .accessibility }
}

enum PermissionState: Equatable {
    case granted, denied, notDetermined
}

@MainActor
protocol PermissionsProviding: AnyObject {
    func state(_ kind: PermissionKind) -> PermissionState
    /// Shows the system prompt where one exists; otherwise opens System Settings. Returns the new state.
    func request(_ kind: PermissionKind) async -> PermissionState
    func openSystemSettings(_ kind: PermissionKind)
}

// MARK: - Branding

enum Brand {
    static let name = "Freefall"
    /// Warm accent used for the agent cursor, drawings and the working glow.
    static let accent = NSColor(srgbRed: 1.0, green: 0.42, blue: 0.16, alpha: 1.0)
    static let accentSoft = NSColor(srgbRed: 1.0, green: 0.42, blue: 0.16, alpha: 0.18)
}
