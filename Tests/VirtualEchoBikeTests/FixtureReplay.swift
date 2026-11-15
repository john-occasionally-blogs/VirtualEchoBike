//
//  FixtureReplay.swift
//
//  Replays a real console capture (tools/ble-census/Fixtures/echo-m2-2026-10-01) through
//  VirtualEchoBike and compares every notification the bike emits with the console's.
//
//  INPUTS taken from the capture: the client's actions (connect, subscribe, Control Point
//  writes, disconnect), the rider (cadence + bpm of each captured 2AD2 frame), the strap (each
//  captured 2A37 packet's bpm and RR), console button presses named by the scenario, and the
//  console-integrated fields of RUNNING frames (fed through FixtureIntegrator; see the source
//  header: those are modelled, not claimed).
//  OUTPUTS compared: every 2AD2 / 2AD3 / 2ADA / 2AD9 / 2A37 notification, byte for byte, in
//  order per characteristic, plus the position of each state row among the 2AD2 frames.
//  2AD9 responses are compared against the console's 0x80 NOTIFY rows, never the tool's
//  cp-result events (those are blank on 15 of 16 writes: the indication lands after the
//  write callback).
//

import Foundation
import XCTest
@testable import VirtualEchoBike

enum FixtureError: Error, CustomStringConvertible {
    case repoNotFound
    case runNotFound(String)
    var description: String {
        switch self {
        case .repoNotFound:
            return "fixture directory not found: set SEMPERCLOCK_REPO to the repo root, or run from inside the repo"
        case .runNotFound(let r): return "no fixture run directory starting with \(r)"
        }
    }
}

struct FixtureEvent {
    let line: Int
    let t: Double
    let kind: String
    let char: String?
    let hex: String?
    let bytes: String?

    var payload: [UInt8] { hexBytes(hex ?? "") }
}

func hexBytes(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex, let j = s.index(i, offsetBy: 2, limitedBy: s.endIndex) {
        out.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return out
}

func hexString(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

enum Fixtures {
    static let relativeDir = "tools/ble-census/Fixtures/echo-m2-2026-10-01"

    static func directory(file: String = #filePath) throws -> URL {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let root = ProcessInfo.processInfo.environment["SEMPERCLOCK_REPO"] {
            candidates.append(URL(fileURLWithPath: root))
        }
        var dir = URL(fileURLWithPath: file).deletingLastPathComponent()
        while dir.path != "/" {
            candidates.append(dir)
            dir = dir.deletingLastPathComponent()
        }
        for c in candidates {
            let d = c.appendingPathComponent(relativeDir)
            if fm.fileExists(atPath: d.path) { return d }
        }
        throw FixtureError.repoNotFound
    }

    static func load(_ runPrefix: String) throws -> [FixtureEvent] {
        let dir = try directory()
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        guard let name = names.first(where: { $0.hasPrefix(runPrefix) }) else { throw FixtureError.runNotFound(runPrefix) }
        let text = try String(contentsOf: dir.appendingPathComponent(name).appendingPathComponent("events.jsonl"), encoding: .utf8)
        var events: [FixtureEvent] = []
        for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where !line.isEmpty {
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            events.append(FixtureEvent(line: i + 1, t: obj["t"] as? Double ?? 0, kind: obj["kind"] as? String ?? "",
                                       char: obj["char"] as? String, hex: obj["hex"] as? String,
                                       bytes: obj["bytes"] as? String))
        }
        return events
    }
}

/// Feeds the captured integrator fields of the frames the scenario classifies as integrating,
/// in order. The bike must ask exactly once per such frame: asking early shifts every later
/// frame, asking late leaves the queue unconsumed, and both fail.
final class FixtureIntegrator: VirtualEchoBike.EchoIntegrator {
    private var queue: [(line: Int, frame: VirtualEchoBike.IndoorBikeData)]
    private(set) var underflows = 0
    private(set) var consumed: [Int] = []
    var remaining: [Int] { queue.map(\.line) }

    init(_ frames: [(line: Int, frame: VirtualEchoBike.IndoorBikeData)]) { queue = frames }

    func reset() {}

    func step(_ step: VirtualEchoBike.IntegratorStep, cadence: UInt16,
              instantaneous: VirtualEchoBike.Instantaneous, dt: Double) -> VirtualEchoBike.IntegratorResult {
        guard !queue.isEmpty else {
            underflows += 1
            return VirtualEchoBike.IntegratorResult(integrators: VirtualEchoBike.Integrators())
        }
        let next = queue.removeFirst()
        consumed.append(next.line)
        return VirtualEchoBike.IntegratorResult(integrators: next.frame.integrators,
                                                endInstantaneous: step == .endSnapshot || step == .running ? next.frame.instantaneous : nil)
    }
}

struct Scenario {
    var run: String
    var config = VirtualEchoBike.Config()
    /// Console buttons, pressed just before the given capture line's time.
    var buttons: [(line: Int, button: VirtualEchoBike.Button)] = []
    /// The capture line from which the legs stop driving the fan (coast).
    var coastFromLine: Int?
    /// Capture lines of the UNEXPLAINED subscribe burst; each becomes a scheduled notification
    /// at its captured delay after its characteristic was subscribed.
    var burstLines: [Int] = []
    /// Take the bike's undelivered (stale) frame from the capture's stale row (FED: its content
    /// belongs to the previous connection; the test proves when it is notified).
    var staleFromCapture = false
    /// UNEXPLAINED: the session-open frame carries the totals of this capture line's frame.
    var openFrameFromLine: Int?
    /// Capture lines where the console's kcal/h differs by exactly 1 from its own value at the
    /// same cadence elsewhere (H1 L75: 553 vs 554 x32). Only that field, only by 1, is excused.
    var kcalPerHourJitterLines: Set<Int> = []
}

struct Emission {
    let char: String
    let bytes: [UInt8]
    let framesBefore: Int
}

struct ReplayResult {
    var expected: [String: [(line: Int, bytes: [UInt8])]] = [:]
    var emitted: [Emission] = []
    var integrator: FixtureIntegrator
    var events: [FixtureEvent]
    var tickLines: [Int] = []
    var silentTicks = 0
    var kcalPerHourJitterLines: Set<Int> = []
    var stateRowPositions: [(char: String, index: Int, line: Int, framesBefore: Int, nearFrame: Bool)] = []

    func emitted(_ char: String) -> [[UInt8]] { emitted.filter { $0.char == char }.map(\.bytes) }
}

let notifiedChars = [VirtualEchoBike.UUIDs.indoorBikeData, VirtualEchoBike.UUIDs.trainingStatus,
                     VirtualEchoBike.UUIDs.machineStatus, VirtualEchoBike.UUIDs.controlPoint,
                     VirtualEchoBike.UUIDs.heartRateMeasurement]

func replay(_ scenario: Scenario) throws -> ReplayResult {
    let events = try Fixtures.load(scenario.run)
    let ibd = VirtualEchoBike.UUIDs.indoorBikeData
    let notifies = events.filter { $0.kind == "notify" }
    let frames = notifies.filter { $0.char == ibd }
    let subscribe2AD2 = events.first { $0.kind == "notify-state" && $0.char == ibd }?.t
    let openStatusTimes = notifies.filter { $0.char == VirtualEchoBike.UUIDs.trainingStatus && $0.hex == "000d" }.map(\.t)

    // Classify the 2AD2 rows: the stale replay and the session-open frames are emitted by the
    // bike from subscribe / open events; every other row is a frame tick.
    var tickRows: [FixtureEvent] = []
    var pedalOpenLines: Set<Int> = []
    for f in frames {
        let stale = subscribe2AD2.map { f.t - $0 >= 0 && f.t - $0 < 0.1 } ?? false
            && openStatusTimes.allSatisfy { f.t < $0 }
        // A frame just before 000d with the fan already turning is a pedal-open TICK (H1 L18,
        // RIDE L23); otherwise a frame within 0.3 s of 000d is the open frame a start emits.
        let pedalOpen = (VirtualEchoBike.IndoorBikeData(bytes: f.payload)?.instantaneousCadence ?? 0) > 0
            && openStatusTimes.contains { $0 - f.t > 0 && $0 - f.t <= 0.3 }
        let open = !pedalOpen && openStatusTimes.contains { abs(f.t - $0) <= 0.3 }
        if pedalOpen { pedalOpenLines.insert(f.line) }
        if !stale && !open { tickRows.append(f) }
    }

    // Integrating frames: the console-integrated fields moved since the previous 2AD2 row.
    var queue: [(line: Int, frame: VirtualEchoBike.IndoorBikeData)] = []
    var previous: VirtualEchoBike.IndoorBikeData?
    let tickLineSet = Set(tickRows.map(\.line))
    for f in frames {
        guard let d = VirtualEchoBike.IndoorBikeData(bytes: f.payload) else { continue }
        // A pedal-open frame opens the session; it does not integrate.
        if tickLineSet.contains(f.line), !pedalOpenLines.contains(f.line), let p = previous,
           d.integrators != p.integrators { queue.append((f.line, d)) }
        previous = d
    }
    let integrator = FixtureIntegrator(queue)

    var config = scenario.config
    for line in scenario.burstLines {
        guard let row = events.first(where: { $0.line == line }), let c = row.char,
              let sub = events.first(where: { $0.kind == "notify-state" && $0.char == c }) else { continue }
        config.subscribeBurst.append(.init(characteristic: c, bytes: row.payload, secondsAfterSubscribe: row.t - sub.t))
    }
    if scenario.staleFromCapture, let staleRow = frames.first(where: { !tickLineSet.contains($0.line) }),
       openStatusTimes.allSatisfy({ staleRow.t < $0 - 0.3 }) {
        config.undeliveredFrame = VirtualEchoBike.IndoorBikeData(bytes: staleRow.payload)
    }

    if let line = scenario.openFrameFromLine, let row = events.first(where: { $0.line == line }),
       let f = VirtualEchoBike.IndoorBikeData(bytes: row.payload) {
        config.openFrameIntegrators = f.integrators
    }

    var result = ReplayResult(integrator: integrator, events: events)
    for c in notifiedChars {
        result.expected[c] = notifies.filter { $0.char == c }.map { ($0.line, $0.payload) }
    }
    result.tickLines = tickRows.map(\.line)
    result.kcalPerHourJitterLines = scenario.kcalPerHourJitterLines

    var framesEmitted = 0
    let bike = VirtualEchoBike(config: config, integrator: integrator) { char, bytes in
        result.emitted.append(Emission(char: char, bytes: bytes, framesBefore: framesEmitted))
        if char == ibd { framesEmitted += 1 }
    }

    // Build the input timeline.
    var actions: [(t: Double, order: Int, run: () -> Void)] = []
    func add(_ t: Double, _ order: Int, _ f: @escaping () -> Void) {
        actions.append((t, order, { bike.advance(to: t); f() }))
    }
    var lastFrameTime: Double?
    for e in events {
        switch e.kind {
        case "connected":
            add(e.t, e.line) { bike.connect() }
        case "disconnected":
            add(e.t, e.line) { bike.disconnect() }
        case "notify-state":
            if let c = e.char { add(e.t, e.line) { bike.subscribe(c) } }
        case "cp-write":
            let b = hexBytes(e.bytes ?? "")
            add(e.t, e.line) { bike.write(VirtualEchoBike.UUIDs.controlPoint, b) }
        case "notify" where e.char == VirtualEchoBike.UUIDs.heartRateMeasurement:
            let p = e.payload
            let packet: VirtualEchoBike.StrapPacket? = p.count >= 2 && p[0] & 0x10 != 0
                ? VirtualEchoBike.StrapPacket(bpm: p[1], rr: stride(from: 2, to: p.count - 1, by: 2).map { UInt16(p[$0]) | UInt16(p[$0 + 1]) << 8 })
                : nil
            add(e.t, e.line) { bike.strapTick(packet) }
        case "notify" where e.char == ibd && tickLineSet.contains(e.line):
            let d = VirtualEchoBike.IndoorBikeData(bytes: e.payload)!
            let coasting = scenario.coastFromLine.map { e.line >= $0 } ?? false
            let rider = VirtualEchoBike.Rider(cadence: d.instantaneousCadence,
                                              pedalling: d.instantaneousCadence > 0 && !coasting,
                                              heartRate: d.heartRate)
            add(e.t, e.line) { bike.frameTick(at: e.t, rider: rider) }
            lastFrameTime = e.t
        default:
            break
        }
    }
    _ = lastFrameTime
    for (line, button) in scenario.buttons {
        guard let t = events.first(where: { $0.line == line })?.t else { continue }
        add(t - 0.001, 0) { bike.press(button) }
    }

    // Silent ticks: the console's frame clock keeps running where no frame was notified.
    // Inserted at 1 s steps inside every gap longer than 1.5 s between the link's frame
    // instants, so a bike that notifies where the console stayed silent fails. Not inserted
    // where elapsed advanced by 2+ between two ticked frames: the console computed a frame
    // there and the radio lost it (W1 L45-L47, H2 L82-L84).
    let connectT = events.first { $0.kind == "connected" }?.t ?? 0
    let disconnectT = events.first { $0.kind == "disconnected" }?.t ?? (events.last?.t ?? 0)
    let instants = [connectT] + frames.map(\.t) + [disconnectT]
    let lineAt = Dictionary(frames.map { ($0.t, $0.line) }, uniquingKeysWith: { a, _ in a })
    for (a, b) in zip(instants, instants.dropFirst()) where b - a > 1.5 {
        let la = lineAt[a] ?? 0, lb = lineAt[b] ?? Int.max
        if tickLineSet.contains(la), tickLineSet.contains(lb),
           let fa = frames.first(where: { $0.line == la }).flatMap({ VirtualEchoBike.IndoorBikeData(bytes: $0.payload) }),
           let fb = frames.first(where: { $0.line == lb }).flatMap({ VirtualEchoBike.IndoorBikeData(bytes: $0.payload) }),
           Int(fb.elapsedTime) - Int(fa.elapsedTime) >= 2 { continue }
        var t = a + 1.0
        while t < b - 0.5 {
            let tt = t
            add(tt, 0) { bike.frameTick(at: tt, rider: VirtualEchoBike.Rider()) }
            result.silentTicks += 1
            t += 1.0
        }
    }

    actions.sort { $0.t != $1.t ? $0.t < $1.t : $0.order < $1.order }
    actions.forEach { $0.run() }
    bike.advance(to: disconnectT + 1)

    // Position of each captured state row among the captured 2AD2 frames.
    for c in [VirtualEchoBike.UUIDs.trainingStatus, VirtualEchoBike.UUIDs.machineStatus, VirtualEchoBike.UUIDs.controlPoint] {
        for (k, row) in notifies.filter({ $0.char == c }).enumerated() {
            let before = frames.filter { $0.line < row.line }.count
            let near = frames.contains { abs($0.t - row.t) <= 0.3 }
            result.stateRowPositions.append((c, k, row.line, before, near))
        }
    }
    return result
}

/// Every way the bike's notifications differ from the console's: bytes per characteristic,
/// the position of each state row among the 2AD2 frames, and the integrator queue.
func replayMismatches(_ r: ReplayResult) -> [String] {
    var out: [String] = []
    for c in notifiedChars {
        let want = r.expected[c] ?? []
        let got = r.emitted(c)
        for (i, w) in want.enumerated() {
            guard i < got.count else {
                out.append("\(c): console row #\(i) (L\(w.line)) \(hexString(w.bytes)) was never emitted (bike emitted \(got.count))")
                break
            }
            if got[i] != w.bytes, r.kcalPerHourJitterLines.contains(w.line),
               var a = VirtualEchoBike.IndoorBikeData(bytes: w.bytes), let b = VirtualEchoBike.IndoorBikeData(bytes: got[i]),
               abs(Int(a.energyPerHour) - Int(b.energyPerHour)) == 1 {
                a.energyPerHour = b.energyPerHour
                if a == b { continue }
            }
            if got[i] != w.bytes {
                out.append("\(c): row #\(i) (L\(w.line)) console \(hexString(w.bytes)) != bike \(hexString(got[i]))")
                break
            }
        }
        if got.count > want.count {
            out.append("\(c): bike emitted \(got.count - want.count) extra row(s), first \(hexString(got[want.count]))")
        }
    }
    for p in r.stateRowPositions {
        let mine = r.emitted.filter { $0.char == p.char }
        guard p.index < mine.count else { continue }
        let d = abs(mine[p.index].framesBefore - p.framesBefore)
        if d > (p.nearFrame ? 1 : 0) {
            out.append("\(p.char) row #\(p.index) (L\(p.line)): console after \(p.framesBefore) frames, bike after \(mine[p.index].framesBefore)")
        }
    }
    // State rows keep one relative order in every capture (a response before its status,
    // 0001 before 0201, 000d before 0202 before 04), so their merged order must match exactly.
    let stateChars: Set<String> = [VirtualEchoBike.UUIDs.trainingStatus, VirtualEchoBike.UUIDs.machineStatus,
                                   VirtualEchoBike.UUIDs.controlPoint]
    let wantOrder = r.events.filter { $0.kind == "notify" && stateChars.contains($0.char ?? "") }
        .map { "\($0.char!):\($0.hex!)" }
    let gotOrder = r.emitted.filter { stateChars.contains($0.char) }.map { "\($0.char):\(hexString($0.bytes))" }
    if wantOrder != gotOrder {
        out.append("state-row order: console \(wantOrder) != bike \(gotOrder)")
    }
    if r.integrator.underflows > 0 { out.append("integrator asked \(r.integrator.underflows) time(s) past the console's integrating frames") }
    if !r.integrator.remaining.isEmpty { out.append("integrating frames never asked for: lines \(r.integrator.remaining.prefix(5))") }
    return out
}

func assertReplayMatches(_ r: ReplayResult, file: StaticString = #filePath, line: UInt = #line) {
    let m = replayMismatches(r)
    XCTAssertEqual(m, [], "\(m.count) mismatch(es)", file: file, line: line)
}
