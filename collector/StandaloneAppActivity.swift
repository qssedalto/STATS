import Cocoa
import Carbon

// Standalone application activity: bundle identity and category counts only.
// Never read window titles, focused text, or document contents.
@MainActor
final class StandaloneAppActivity {
    private var tokens: [NSObjectProtocol] = []
    private var previous: (pid: pid_t, id: String)?
    private var lastTick = ProcessInfo.processInfo.systemUptime
    private var sleeping = false
    private var screenSleeping = false
    private var sessionActive = true
    private weak var store: DeskCatStatisticsStore?
    private var enabled: () -> Bool = { false }

    static func identity(_ app: NSRunningApplication?) -> (id: String, name: String)? {
        guard let app, app.activationPolicy != .prohibited,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundle = app.bundleIdentifier, !bundle.isEmpty else { return nil }
        let excluded = ["com.apple.loginwindow", "com.apple.dock", "com.apple.WindowManager",
                        "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.Spotlight"]
        guard !excluded.contains(bundle), !bundle.lowercased().contains(".helper"),
              !bundle.lowercased().contains(".updater") else { return nil }
        return (String(bundle.prefix(120)), String((app.localizedName ?? bundle).prefix(100)))
    }
    private var allowed: Bool { enabled() && !sleeping && !screenSleeping && sessionActive && !IsSecureEventInputEnabled() }
    func start(store: DeskCatStatisticsStore, enabled: @escaping () -> Bool) {
        self.store = store; self.enabled = enabled
        guard tokens.isEmpty else { return }
        let ws = NSWorkspace.shared
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification, NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ]
        for name in names {
            tokens.append(ws.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { self?.receive(n) }
            })
        }
        baseline()
    }
    func stop() {
        for token in tokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        tokens.removeAll(); previous = nil; store = nil
    }
    private func baseline() {
        lastTick = ProcessInfo.processInfo.systemUptime
        let app = NSWorkspace.shared.frontmostApplication
        if let app, let identity = Self.identity(app) { previous = (app.processIdentifier, identity.id) }
        else { previous = nil }
    }
    private func receive(_ n: Notification) {
        switch n.name {
        case NSWorkspace.willSleepNotification: sleeping = true; baseline(); return
        case NSWorkspace.didWakeNotification: sleeping = false; baseline(); return
        case NSWorkspace.screensDidSleepNotification: screenSleeping = true; baseline(); return
        case NSWorkspace.screensDidWakeNotification: screenSleeping = false; baseline(); return
        case NSWorkspace.sessionDidResignActiveNotification: sessionActive = false; baseline(); return
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionActive = true; baseline(); return
        default: break
        }
        guard allowed, let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let identity = Self.identity(app) else { return }
        let category: String
        switch n.name {
        case NSWorkspace.didLaunchApplicationNotification: category = "app_event_launch"
        case NSWorkspace.didTerminateApplicationNotification: category = "app_event_terminate"
        case NSWorkspace.didActivateApplicationNotification: category = "app_event_activate"
        case NSWorkspace.didHideApplicationNotification: category = "app_event_hide"
        case NSWorkspace.didUnhideApplicationNotification: category = "app_event_unhide"
        default: return
        }
        store?.record(category, identity.name, identity.id)
        if n.name == NSWorkspace.didActivateApplicationNotification { baseline() }
    }
    func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastTick; lastTick = now
        guard allowed, let app = NSWorkspace.shared.frontmostApplication, let identity = Self.identity(app) else { previous = nil; return }
        defer { previous = (app.processIdentifier, identity.id) }
        guard previous?.pid == app.processIdentifier, previous?.id == identity.id, elapsed > 0, elapsed < 2.5 else { return }
        let count = Int64((elapsed * 1000).rounded())
        let minute = Int64(Date().timeIntervalSince1970 * 1000) / 60000 * 60000
        store?.record("app_foreground_ms", identity.name, identity.id, timeMS: minute, count: count)
        let types: [CGEventType] = [.keyDown,.flagsChanged,.leftMouseDown,.rightMouseDown,.otherMouseDown,.mouseMoved,.scrollWheel]
        let idle = types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
        if idle < 60 { store?.record("app_active_ms", identity.name, identity.id, timeMS: minute, count: count) }
    }
    static func recordInput(
        store: DeskCatStatisticsStore,
        category: String,
        count: Int64
    ) {

        guard !IsSecureEventInputEnabled() else {
            return
        }

        let target: String

        switch category {

        case "keyboard":
            target = "app_input_keyboard"

        case "modifier":
            target = "app_input_modifier"

        case "key_repeat":
            target = "app_input_repeat"

        case "shortcut":
            target = "app_input_shortcut"

        case "mouse_click":
            target = "app_input_mouse"

        case "mouse_scroll":
            target = "app_input_scroll"

        case "trackpad_click":
            target = "app_input_trackpad"

        case "trackpad_gesture":
            target = "app_input_gesture"

        case "clipboard_copy":
            target = "app_input_copy"

        case "clipboard_paste":
            target = "app_input_paste"

        default:
            return
        }

        guard let identity = identity(
            NSWorkspace.shared.frontmostApplication
        ) else {
            return
        }

        let wall = Int64(
            Date().timeIntervalSince1970 * 1000
        )

        let minute = wall / 60000 * 60000

        // Store only category counts.
        // Do not associate actual characters with app identity.
        store.record(
            target,
            identity.name,
            identity.id,
            timeMS: minute,
            count: count
        )
    }

}
