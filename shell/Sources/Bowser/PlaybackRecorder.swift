import Darwin
import Foundation

/// WebKit's XPC helpers are launched by launchd. Sample same-user GPU candidates
/// separately, never attribute another browser's surfaces to this tab. A mapping
/// is neither a unique surface nor physical RAM. No memory contents are read.
struct PlaybackGPU: Codable, Sendable {
    let pid: Int32
    let surfaceRegions: Int
    let mappedBytes: UInt64
    let partial: Bool

    static func candidates() -> [PlaybackGPU] {
        var ids = [pid_t](repeating: 0, count: 8192)
        let bytes = ids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), getuid(), $0.baseAddress, Int32($0.count))
        }
        var name = [CChar](repeating: 0, count: 128)
        var result = [PlaybackGPU]()
        for pid in ids.prefix(max(0, Int(bytes) / MemoryLayout<pid_t>.stride)) where pid > 0 {
            guard proc_name(pid, &name, 128) > 0,
                  String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == "com.apple.WebKit.GPU"
            else { continue }
            result.append(measure(pid))
            if result.count == 16 { break }
        }
        return result
    }

    static func measure(_ pid: pid_t) -> PlaybackGPU {
        var info = proc_regioninfo(), address: UInt64 = 0, count = 0, bytes: UInt64 = 0
        let size = Int32(MemoryLayout<proc_regioninfo>.size)
        var partial = true
        for i in 0..<100_000 {
            guard proc_pidinfo(pid, PROC_PIDREGIONINFO, address, &info, size) == size else {
                partial = i == 0 || errno != EINVAL
                break
            }
            let next = info.pri_address &+ info.pri_size
            guard next > address else { break }
            address = next
            if info.pri_user_tag == VM_MEMORY_IOSURFACE {
                count += 1
                bytes &+= info.pri_size
            }
        }
        return PlaybackGPU(pid: pid, surfaceRegions: count, mappedBytes: bytes, partial: partial)
    }
}

struct PlaybackTrace: Codable, Sendable {
    enum Kind: String, Codable {
        case open, sleep, wake, close, terminated
        case historyPreview, thumbnail, screenshot, restorePreview, watchPreview, snapshotDone, snapshotFailed
        case playing, pause, ended, quality, decodeError, allDropped
        case freeformEnter, freeformExit
        case pipEnter, pipExit, pipQuality, pipDecodeError, pipAllDropped
        case mcpListTabs, mcpOpenOrFocus, mcpActivateTab, mcpPageText

        var mediaEvent: Bool {
            switch self {
            case .playing, .pause, .ended, .quality, .decodeError, .allDropped,
                 .pipEnter, .pipExit, .pipQuality, .pipDecodeError, .pipAllDropped: true
            default: false
            }
        }

        var savesIncident: Bool {
            switch self {
            case .allDropped, .decodeError, .pipAllDropped, .pipDecodeError: true
            default: false
            }
        }
    }
    struct Event: Codable {
        let time: Date
        let kind: Kind
        let tab: UInt64?
        let total: UInt32?
        let dropped: UInt32?
    }
    struct Sample: Codable {
        let time: Date
        let candidates: [PlaybackGPU]
    }

    var build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    var browserPID = getpid()
    var events = [Event]()
    var samples = [Sample]()

    mutating func append(_ event: Event) {
        if events.count >= 1024 { events.removeFirst(128) }
        events.append(event)
    }

    mutating func sample() {
        if samples.count >= 61 { samples.removeFirst() }
        samples.append(Sample(time: Date(), candidates: PlaybackGPU.candidates()))
    }

    func save(in folder: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(self)
        let slots = (0..<4).map { folder.appendingPathComponent("incident-\($0).json") }
        func modified(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        }
        if let target = slots.min(by: { modified($0) < modified($1) }) {
            try data.write(to: target, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
    }
}

/// All mutable state is confined to the utility queue. Healthy sessions stay in RAM.
final class PlaybackRecorder: @unchecked Sendable {
    static let shared = PlaybackRecorder()
    private let queue = DispatchQueue(label: "bowser.playback.diagnostics", qos: .utility)
    private var trace = PlaybackTrace()
    private var lastIncident = -Double.infinity
    private var timer: DispatchSourceTimer?

    func record(_ kind: PlaybackTrace.Kind, tab: UInt64? = nil, total: UInt32? = nil, dropped: UInt32? = nil) {
        let event = PlaybackTrace.Event(time: Date(), kind: kind, tab: tab, total: total, dropped: dropped)
        queue.async { [self] in
            trace.append(event)
            if timer == nil {
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.schedule(deadline: .now() + 5, repeating: 120, leeway: .seconds(5))
                source.setEventHandler { [weak self] in self?.trace.sample() }
                timer = source
                source.resume()
            }
            // Take an extra surface sample on transitions, bounded even if
            // the page repeatedly changes presentation mode.
            if kind == .pipEnter || kind == .pipExit,
               event.time.timeIntervalSince(trace.samples.last?.time ?? .distantPast) >= 10 {
                trace.sample()
            }
            guard kind.savesIncident else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastIncident >= 60 else { return }
            lastIncident = now
            trace.sample()
            do { try trace.save(in: BowserPaths.home.appendingPathComponent("diagnostics/playback")) }
            catch { NSLog("Bowser: could not save playback diagnostics") }
        }
    }
}
