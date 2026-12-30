import Cocoa
import Darwin

// The original DeskCat private multitouch interface. Opt-in only: the ABI
// is undocumented and can change. No raw contacts or coordinates go to disk.
private typealias MTFrame = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
private typealias MTList = @convention(c) () -> UnsafeMutableRawPointer?
private typealias MTRegister = @convention(c) (UnsafeMutableRawPointer, MTFrame) -> Void
private typealias MTStart = @convention(c) (UnsafeMutableRawPointer, Int32) -> Void
private typealias MTStop = @convention(c) (UnsafeMutableRawPointer) -> Void

@MainActor
final class RawTrackpadCapture {
    static let shared = RawTrackpadCapture()
    private var library: UnsafeMutableRawPointer?
    private var devices: CFArray?
    private var device: UnsafeMutableRawPointer?
    private var unregister: MTRegister?
    private var stopDevice: MTStop?
    private var generation = 0
    private var anchor: [Int32: CGPoint] = [:]
    private var classified = false
    private var started: Double?
    private var peak = 0
    private(set) var running = false
    var onFrame: (([Int32: CGPoint], Double, Int32) -> Void)?
    var onGesture: ((String) -> Void)?
    var onContact: ((Int, Double) -> Void)?

    func start() -> Bool {
        if running { return true }
        guard ProcessInfo.processInfo.environment["DESKCAT_DISABLE_RAW_PAD"] != "1" else { return false }
        if library == nil {
            guard let lib = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW) else { return false }
            library = lib // Keep loaded; callbacks may already be in flight.
        }
        guard let lib = library,
              let list = dlsym(lib, "MTDeviceCreateList"),
              let reg = dlsym(lib, "MTRegisterContactFrameCallback"),
              let unreg = dlsym(lib, "MTUnregisterContactFrameCallback"),
              let start = dlsym(lib, "MTDeviceStart"),
              let stop = dlsym(lib, "MTDeviceStop"),
              let raw = unsafeBitCast(list, to: MTList.self)() else { return false }
        let array = Unmanaged<CFArray>.fromOpaque(raw).takeRetainedValue()
        // Original implementation intentionally supports one multitouch device.
        guard CFArrayGetCount(array) == 1, let d = CFArrayGetValueAtIndex(array, 0) else { return false }
        let pointer = UnsafeMutableRawPointer(mutating: d)
        device = pointer; devices = array
        unregister = unsafeBitCast(unreg, to: MTRegister.self)
        stopDevice = unsafeBitCast(stop, to: MTStop.self)
        generation += 1; running = true
        unsafeBitCast(reg, to: MTRegister.self)(pointer, rawTrackpadFrame)
        unsafeBitCast(start, to: MTStart.self)(pointer, 0)
        return true
    }

    func stop() {
        running = false; generation += 1
        if let device { unregister?(device, rawTrackpadFrame); stopDevice?(device) }
        device = nil; devices = nil
        anchor.removeAll(); classified = false; started = nil; peak = 0
    }

    fileprivate func receive(_ points: [Int32: CGPoint], timestamp: Double, frame: Int32) {
        guard running, timestamp.isFinite else { return }
        onFrame?(points, timestamp, frame)
        let count = points.count
        if count == 0 {
            if let began = started, timestamp >= began, timestamp - began <= 3600 {
                onContact?(peak, timestamp - began)
            }
            started = nil; peak = 0; anchor.removeAll(); classified = false
            return
        }
        if started == nil { started = timestamp }
        peak = max(peak, count)
        if Set(anchor.keys) != Set(points.keys) {
            anchor = points; classified = false; return
        }
        guard !classified, count >= 2 else { return }
        let ids = points.keys.sorted()
        let ratio: CGFloat = 114.9 / 160
        var tx: CGFloat = 0, ty: CGFloat = 0
        for id in ids {
            guard let p = points[id], let q = anchor[id] else { return }
            tx += p.x - q.x; ty += p.y - q.y
        }
        tx /= CGFloat(count); ty /= CGFloat(count)
        let translation = hypot(tx, ty * ratio)
        if count == 2 {
            guard let a = points[ids[0]], let b = points[ids[1]],
                  let oa = anchor[ids[0]], let ob = anchor[ids[1]] else { return }
            let dx = b.x-a.x, dy = (b.y-a.y)*ratio, ox = ob.x-oa.x, oy = (ob.y-oa.y)*ratio
            let distance = hypot(dx,dy), old = hypot(ox,oy)
            guard distance > 0.025, old > 0.025 else { return }
            let zoom = log(Double(distance/old))
            let angle = atan2(dy,dx)-atan2(oy,ox)
            let rotation = atan2(sin(angle),cos(angle))
            let scores = [Double(translation/0.025), abs(zoom)/0.12, Double(abs(rotation)/0.22)]
            guard let maxScore = scores.max(), maxScore >= 1 else { return }
            classified = true
            if scores[0] == maxScore { onGesture?("PadVertical") }
            else if scores[1] == maxScore { onGesture?("PadZoom") }
            else { onGesture?("PadRotate") }
        } else if translation > 0.055 {
            classified = true
            let direction = abs(tx) > abs(ty*ratio) ? (tx > 0 ? "Right" : "Left") : (ty > 0 ? "Up" : "Down")
            onGesture?("Pad\(count)Swipe\(direction)")
        }
    }
}
private let rawTrackpadFrame: MTFrame = { _, data, count, timestamp, frame in
    guard (0...16).contains(count), count == 0 || data != nil else { return 0 }
    var points: [Int32: CGPoint] = [:]
    if let data {
        for i in 0..<Int(count) {
            let base = data.advanced(by: i*96)
            let id = base.load(fromByteOffset: 16, as: Int32.self)
            let state = base.load(fromByteOffset: 20, as: Int32.self)
            let x = base.load(fromByteOffset: 32, as: Float.self)
            let y = base.load(fromByteOffset: 36, as: Float.self)
            guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { return 0 }
            if state == 3 || state == 4 { points[id] = CGPoint(x: CGFloat(x), y: CGFloat(y)) }
        }
    }
    let snapshot = points
    DispatchQueue.main.async { RawTrackpadCapture.shared.receive(snapshot, timestamp: timestamp, frame: frame) }
    return 0
}
