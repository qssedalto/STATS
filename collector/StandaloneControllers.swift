import Foundation
import GameController

// Read-only controller events through Apple's GameController framework.
// No USB activation, virtual controller, keyboard injection or exclusive open.
@MainActor
final class StandaloneControllers {
    private var timer: Timer?
    private var store: DeskCatStatisticsStore?
    private var allowed: () -> Bool = { false }
    private var previous: [ObjectIdentifier: Set<String>] = [:]
    private var lastSample: TimeInterval?
    func start(store: DeskCatStatisticsStore, allowed: @escaping () -> Bool) {
        self.store = store; self.allowed = allowed
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0/30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.005
        RunLoop.main.add(t, forMode: .common); timer = t
    }
    func stop() {
        timer?.invalidate(); timer = nil
        previous.removeAll(); lastSample = nil; store = nil
    }
    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = lastSample.map { now - $0 } ?? 0
        lastSample = now
        guard allowed() else { previous.removeAll(); return }
        var seen = Set<ObjectIdentifier>()
        for controller in GCController.controllers() {
            guard let pad = controller.extendedGamepad else { continue }
            let id = ObjectIdentifier(controller)
            seen.insert(id)
            var current = Set<String>()
            let buttons: [(String, GCControllerButtonInput?)] = [
                ("A", pad.buttonA), ("B", pad.buttonB), ("X", pad.buttonX), ("Y", pad.buttonY),
                ("L", pad.leftShoulder), ("R", pad.rightShoulder), ("ZL", pad.leftTrigger), ("ZR", pad.rightTrigger),
                ("Minus", pad.buttonOptions), ("Plus", pad.buttonMenu), ("Home", pad.buttonHome),
                ("L3", pad.leftThumbstickButton), ("R3", pad.rightThumbstickButton),
                ("Up", pad.dpad.up), ("Down", pad.dpad.down), ("Left", pad.dpad.left), ("Right", pad.dpad.right)
            ]
            for (name, button) in buttons where button?.isPressed == true { current.insert(name) }
            let source = "gamecontroller"
            if let old = previous[id] {
                for name in current.subtracting(old) { store?.record("controller_button", name, source) }
                if elapsed > 0, elapsed < 0.25 {
                    let time = Int64(Date().timeIntervalSince1970 * 1000) / 1000 * 1000
                    let count = Int64((elapsed * 1000).rounded())
                    for (name, stick) in [("Left stick", pad.leftThumbstick), ("Right stick", pad.rightThumbstick)] {
                        if hypot(Double(stick.xAxis.value), Double(stick.yAxis.value)) > 0.18, count > 0 {
                            store?.record("controller_stick_active_ms", name, source, timeMS: time, count: count)
                        }
                    }
                }
            }
            previous[id] = current
        }
        previous = previous.filter { seen.contains($0.key) }
    }
}
