import Combine
import Foundation
import os
import QuartzCore
import SwiftUI
#if os(iOS)
import MetricKit
import UIKit
#else
import AppKit
#endif

/// Where the app's time goes, from launch on (2026-12-14, "the app lags"): a JSON line a second while the app is in
/// front (frames, stutters, the main thread's and the process's CPU, memory, the page, which views redrew and how
/// often), each hang, each server call with its wait and the main thread's decoding, and the launch's milestones.
/// Settings → Performance turns it on (on by default in a debug build) and shows the overlay. The phone's file:
/// `xcrun devicectl device copy from --device <udid> --domain-type appDataContainer --domain-identifier
/// com.filippocappa.aide --source Documents/perf --destination <dir>`; the Mac's in Application Support/Aide/perf.
/// Marks and hangs are signposts too (subsystem `aide.perf`), so they line up in an Instruments trace.
@MainActor
final class PerfLog {
    static let shared = PerfLog()

    nonisolated static var isOn: Bool { UserDefaults.standard.object(forKey: "perfLog") as? Bool ?? onByDefault }

    /// On in a debug build until Settings turns it off; off in a release build until it's turned on.
    nonisolated static var onByDefault: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    static let signposter = OSSignposter(subsystem: "aide.perf", category: .pointsOfInterest)
    private static let logger = Logger(subsystem: "aide.perf", category: "perf")

    /// The page in front, as the app's navigation says it (a tab; a sheet or chat on top when the views say so).
    var screen = "launch"
    /// What the overlay shows, updated once a second.
    let live = PerfLive()

    private var started = false
    private var ticker: DisplayTicker?
    private var file: FileHandle?
    private var second = Second()
    private var lastFrame: CFTimeInterval = 0
    private var marked: Set<String> = []
    private var bodies: [String: Int] = [:]
    private var watches: [AnyCancellable] = []
    private var lastCPU = PerfLog.cpuTimes()
    private var lastWall = CACurrentMediaTime()
    private var active = true

    /// The frames of one second.
    private struct Second {
        var frames = 0, dropped = 0, hitches = 0
        var worst: CFTimeInterval = 0
        var hz: Double = 60
    }

    // MARK: Start

    /// From the app's first moment: the display ticker, the file, the launch mark. Nothing when the log is off.
    func start() {
        guard Self.isOn, !started else { return }
        started = true
        Self.mainThread = mach_thread_self()
        openFile()
        APIClient.timings = { kind, fields in
            var line = fields
            line["screen"] = PerfLog.shared.screen
            PerfLog.note(kind, line)
        }
        write(["kind": "launch", "device": Self.deviceName, "os": ProcessInfo.processInfo.operatingSystemVersionString,
               "build": Self.buildKind, "since_start_ms": Self.msSinceProcessStart(),
               "thermal": Self.thermal, "low_power": ProcessInfo.processInfo.isLowPowerModeEnabled,
               "reduce_motion": Self.reduceMotion])
        ticker = DisplayTicker { [weak self] link in self?.frame(link) }
        #if os(iOS)
        MetricKitSink.shared.start(self)
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setActive(false) }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setActive(true) }
        }
        #endif
    }

    private func setActive(_ on: Bool) {
        active = on
        ticker?.paused = !on
        lastFrame = 0
        second = Second()
        bodies = [:]
        lastCPU = Self.cpuTimes()
        lastWall = CACurrentMediaTime()
        write(["kind": on ? "foreground" : "background"])
    }

    private static var reduceMotion: Bool {
        #if os(iOS)
        UIAccessibility.isReduceMotionEnabled
        #else
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
    }

    // MARK: What the app tells it

    /// A milestone, once per name and launch: "first frame", "home chat shown"… with the time since the process began.
    static func mark(_ name: String) {
        guard isOn else { return }
        shared.markOnce(name)
    }

    private func markOnce(_ name: String) {
        guard !marked.contains(name) else { return }
        marked.insert(name)
        let ms = Self.msSinceProcessStart()
        Self.signposter.emitEvent("mark", "\(name, privacy: .public)")
        write(["kind": "mark", "name": name, "since_start_ms": ms])
    }

    /// Call at the top of a view's body (`let _ = PerfLog.body("TodayView")`): how often it's worked out, a second at
    /// a time. A page redrawn while it isn't in front, or many times a second, is where the main thread goes.
    static func body(_ name: String) {
        guard isOn else { return }
        shared.bodies[name, default: 0] += 1
    }

    /// Counts each change `object` announces, as `~name` among the second's bodies: every view that observes it
    /// is worked out again at each, so one changing several times a second redraws all of them.
    static func watch<O: ObservableObject>(_ name: String, _ object: O) where O.ObjectWillChangePublisher == ObservableObjectPublisher {
        guard isOn else { return }
        shared.watches.append(object.objectWillChange.receive(on: DispatchQueue.main).sink { _ in
            MainActor.assumeIsolated { body("~" + name) }
        })
    }

    /// The same for named values (`ChatViewModel.changes`), which say which of an object's values it was.
    static func watch(_ name: String, values: some Publisher<String, Never>) {
        guard isOn else { return }
        shared.watches.append(values.receive(on: DispatchQueue.main).sink { value in
            MainActor.assumeIsolated { body("~\(name).\(value)") }
        })
    }

    /// Times `work` as an interval (a signpost too) and writes it when it took 30 ms or more, or always with `always`.
    static func measure<T>(_ name: String, always: Bool = false, _ work: () async throws -> T) async rethrows -> T {
        guard isOn else { return try await work() }
        let state = signposter.beginInterval("work", "\(name, privacy: .public)")
        let start = CACurrentMediaTime()
        defer {
            signposter.endInterval("work", state)
            let ms = (CACurrentMediaTime() - start) * 1000
            if always || ms >= 30 { shared.write(["kind": "work", "name": name, "ms": Self.round1(ms), "screen": shared.screen]) }
        }
        return try await work()
    }

    /// Anything else worth a line (a MetricKit report arrived, a cache read).
    static func note(_ kind: String, _ fields: [String: Any] = [:]) {
        guard isOn else { return }
        var line = fields
        line["kind"] = kind
        shared.write(line)
    }

    // MARK: Frames

    private func frame(_ link: DisplayTicker.Tick) {
        markOnce("first frame")
        let interval = max(link.duration, 1.0 / 240)
        second.hz = (1 / interval).rounded()
        if lastFrame > 0 {
            let gap = link.timestamp - lastFrame
            let missed = Int((gap / interval).rounded()) - 1
            if missed > 0 {
                second.dropped += missed
                second.hitches += 1
                second.worst = max(second.worst, gap)
            }
            // The main thread was gone a quarter of a second or more: a hang the user felt.
            if gap >= 0.25 {
                Self.signposter.emitEvent("hang", "\(Int(gap * 1000)) ms on \(self.screen, privacy: .public)")
                write(["kind": "hang", "ms": Int(gap * 1000), "screen": screen])
            }
        }
        lastFrame = link.timestamp
        second.frames += 1

        let now = CACurrentMediaTime()
        if now - lastWall >= 1 { flushSecond(now) }
    }

    private func flushSecond(_ now: CFTimeInterval) {
        let wall = now - lastWall
        let cpu = Self.cpuTimes()
        let mainPct = (cpu.main - lastCPU.main) / wall * 100
        let processPct = (cpu.process - lastCPU.process) / wall * 100
        let fps = Double(second.frames) / wall
        var line: [String: Any] = [
            "kind": "second", "screen": screen, "fps": Self.round1(fps), "hz": second.hz,
            "dropped": second.dropped, "hitches": second.hitches,
            "main_cpu": Int(mainPct.rounded()), "cpu": Int(processPct.rounded()), "mem_mb": Self.memoryMB(),
        ]
        if second.worst > 0 { line["worst_ms"] = Int(second.worst * 1000) }
        if !bodies.isEmpty { line["bodies"] = bodies }
        write(line)
        live.update(fps: fps, hz: second.hz, dropped: second.dropped, mainCPU: mainPct, memory: Self.memoryMB(),
                    redraws: bodies.values.reduce(0, +))
        if Int(now) % 30 == 0 { write(["kind": "state", "thermal": Self.thermal,
                                       "low_power": ProcessInfo.processInfo.isLowPowerModeEnabled]) }
        lastCPU = cpu
        lastWall = now
        second = Second()
        bodies = [:]
    }

    // MARK: The file

    nonisolated static var folder: URL {
        #if os(iOS)
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aide", isDirectory: true)
        #endif
        return base.appendingPathComponent("perf", isDirectory: true)
    }

    private func openFile() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        // Three days kept.
        let old = Date().addingTimeInterval(-3 * 86_400)
        for url in (try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .now
            if date < old { try? fm.removeItem(at: url) }
        }
        let stamp = Self.fileStamp.string(from: .now)
        let url = Self.folder.appendingPathComponent("perf-\(stamp).jsonl")
        fm.createFile(atPath: url.path, contents: nil)
        file = try? FileHandle(forWritingTo: url)
        Self.logger.info("perf log at \(url.path, privacy: .public)")
    }

    private func write(_ fields: [String: Any]) {
        guard let file else { return }
        var line = fields
        line["t"] = Self.clock.string(from: .now)
        guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        file.write(data)
        file.write(Data([0x0A]))
    }

    // MARK: Measures

    nonisolated static func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    /// The main thread's Mach port, taken in `start` (which runs on it).
    private static var mainThread = mach_thread_self()

    /// Seconds of CPU so far: the main thread's, and the whole process's.
    private static func cpuTimes() -> (main: Double, process: Double) {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let process = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let thread = mainThread
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard ok == KERN_SUCCESS else { return (0, process) }
        let main = Double(info.user_time.seconds + info.system_time.seconds)
            + Double(info.user_time.microseconds + info.system_time.microseconds) / 1_000_000
        return (main, process)
    }

    /// The memory the system counts against the app (what Xcode's gauge shows), in MB.
    private static func memoryMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return ok == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
    }

    /// Milliseconds since the process began (the kernel's start time), so a launch's marks include what came before
    /// any of our code.
    static func msSinceProcessStart() -> Int {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_un.__p_starttime
        let began = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return Int((Date().timeIntervalSince1970 - began) * 1000)
    }

    private static var thermal: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    private static var deviceName: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static var buildKind: String {
        #if DEBUG
        "debug"
        #else
        "release"
        #endif
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return f
    }()
}

/// The overlay's numbers: its own object, so a second's update redraws only the overlay.
@MainActor
final class PerfLive: ObservableObject {
    @Published private(set) var text = ""
    @Published private(set) var bad = false

    func update(fps: Double, hz: Double, dropped: Int, mainCPU: Double, memory: Int, redraws: Int) {
        text = "\(Int(fps.rounded()))/\(Int(hz)) fps · \(dropped) dropped · main \(Int(mainCPU.rounded()))% · "
            + "\(memory) MB · \(redraws) redraws"
        bad = dropped > 2 || mainCPU > 60
    }
}

/// Settings → Performance → Overlay: the last second's numbers at the top of the screen, over everything.
struct PerfOverlay: View {
    @AppStorage("perfHUD") private var shown = false
    @ObservedObject private var live = PerfLog.shared.live

    var body: some View {
        if shown && PerfLog.isOn {
            Text(live.text.isEmpty ? "measuring…" : live.text)
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(live.bad ? .red : .green)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.black.opacity(0.75), in: Capsule())
                .allowsHitTesting(false)
                .padding(.top, 2)
        }
    }
}

/// The screen's refresh as a callback: CADisplayLink on the phone, the screen's display link on the Mac. A tick
/// that comes late means the main thread was busy: the frames the user saw stutter.
@MainActor
final class DisplayTicker: NSObject {
    struct Tick { let timestamp: CFTimeInterval; let duration: CFTimeInterval }

    private let onTick: (Tick) -> Void
    private var link: CADisplayLink?

    init(_ onTick: @escaping (Tick) -> Void) {
        self.onTick = onTick
        super.init()
        #if os(iOS)
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        // As fast as the screen goes (120 Hz on ProMotion), so what's measured is what could be shown.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        #else
        guard let link = NSScreen.main?.displayLink(target: self, selector: #selector(tick(_:))) else { return }
        #endif
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    var paused: Bool {
        get { link?.isPaused ?? true }
        set { link?.isPaused = newValue }
    }

    @objc private func tick(_ link: CADisplayLink) {
        onTick(Tick(timestamp: link.timestamp, duration: link.targetTimestamp - link.timestamp))
    }
}

#if os(iOS)
/// The system's own reports (MetricKit): hangs with their call stacks, launches, CPU and memory, delivered once a day
/// or at the next launch. Each kept beside the log as JSON.
final class MetricKitSink: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = MetricKitSink()

    @MainActor func start(_ log: PerfLog) { MXMetricManager.shared.add(self) }

    nonisolated func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads { save(payload.jsonRepresentation(), "metrics") }
    }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads { save(payload.jsonRepresentation(), "diagnostics") }
    }

    private nonisolated func save(_ data: Data, _ kind: String) {
        let stamp = Int(Date().timeIntervalSince1970)
        let url = PerfLog.folder.appendingPathComponent("\(kind)-\(stamp).json")
        try? data.write(to: url)
        Task { @MainActor in PerfLog.note("metrickit", ["file": url.lastPathComponent]) }
    }
}

#endif
