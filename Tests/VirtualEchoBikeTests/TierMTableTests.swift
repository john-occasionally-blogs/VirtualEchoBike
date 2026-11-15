//
//  TierMTableTests.swift
//
//  Tier M: the cadence tables. Instantaneous speed / power / kcal-h are claimed to be a pure
//  function of cadence; these tests hold that claim against every capture.
//

import XCTest
@testable import VirtualEchoBike

final class TierMTableTests: XCTestCase {

    /// Running frames of every capture: integrators moved, not an end snapshot (the first frame
    /// after 2AD3 0001), not RIDE's coast (L75-L84), and not a first frame below 5 rpm.
    static func runningFrames() throws -> [(run: String, line: Int, frame: VirtualEchoBike.IndoorBikeData)] {
        let dir = try Fixtures.directory()
        let runs = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("2026") }.sorted()
        var out: [(String, Int, VirtualEchoBike.IndoorBikeData)] = []
        for run in runs {
            let events = try Fixtures.load(String(run.prefix(15)))
            var previous: VirtualEchoBike.IndoorBikeData?
            var afterIdle = false
            for e in events where e.kind == "notify" {
                if e.char == "2AD3" && e.hex == "0001" { afterIdle = true; continue }
                guard e.char == "2AD2", let f = VirtualEchoBike.IndoorBikeData(bytes: e.payload) else { continue }
                defer { previous = f; afterIdle = false }
                let coast = run.hasPrefix("20261001-200615") && (75...84).contains(e.line)
                guard let p = previous, f.integrators != p.integrators, f.instantaneousCadence > 0,
                      !afterIdle, !coast, !(f.elapsedTime == 0 && f.instantaneousCadence < 10) else { continue }
                out.append((String(run.prefix(15)), e.line, f))
            }
        }
        return out
    }

    func testEveryRunningFrameMatchesTheTable_exceptOneKnownKcalPerHourJitter() throws {
        let frames = try Self.runningFrames()
        XCTAssertGreaterThanOrEqual(frames.count, 300, "positive control: the census must see the captures")
        var misses: [String] = []
        for (run, line, f) in frames where VirtualEchoBike.instantaneous(forCadence: f.instantaneousCadence) != f.instantaneous {
            misses.append("\(run) L\(line) cad \(f.instantaneousCadence)")
        }
        XCTAssertEqual(misses, ["20261001-203817 L75 cad 106"], "only the declared 553/554 jitter may differ")
    }

    /// Leave one run out: rebuild the table without that run, and every cadence the other runs
    /// also saw must give that run's bytes. This is what makes "single-valued" a measurement
    /// rather than a table read back against its own source.
    func testLeaveOneRunOut_cadencesSeenElsewhereGiveTheSameBytes() throws {
        let frames = try Self.runningFrames()
        let runs = Set(frames.map(\.run))
        var checked = 0
        var misses: [String] = []
        for held in runs {
            var votes: [UInt16: [VirtualEchoBike.Instantaneous: Int]] = [:]
            for (run, _, f) in frames where run != held { votes[f.instantaneousCadence, default: [:]][f.instantaneous, default: 0] += 1 }
            for (run, line, f) in frames where run == held {
                guard let v = votes[f.instantaneousCadence], let best = v.max(by: { $0.value < $1.value })?.key else { continue }
                checked += 1
                if best != f.instantaneous { misses.append("\(run) L\(line) cad \(f.instantaneousCadence)") }
            }
        }
        XCTAssertGreaterThan(checked, 200)
        XCTAssertEqual(misses, ["20261001-203817 L75 cad 106"])
    }

    /// Hold out the cadences above 140 (70 rpm) and extrapolate them from the rest. MEASURED
    /// 2026-10-01 on R2's cadences 146-166: worst speed +1.11 %, power -0.68 %, kcal/h -2.90 %.
    /// Locked at 1.5 % / 1 % / 3.5 %. The linear extrapolation this replaced missed by -2.6 %,
    /// -8 % and -10.7 % at cadence 166, so it fails this lock.
    func testExtrapolationAbove70rpm_measuredWorst_speed1p11_power0p68_kcalh2p90_pct() throws {
        let full = VirtualEchoBike.cadenceTable
        let truncated = full.filter { $0.cadence <= 140 }
        let held = full.filter { $0.cadence > 140 }
        XCTAssertGreaterThanOrEqual(held.count, 5)
        for row in held {
            let m = VirtualEchoBike.instantaneous(forCadence: row.cadence, table: truncated)
            XCTAssertEqual(Double(m.speed), Double(row.speed), accuracy: Double(row.speed) * 0.015, "speed cad \(row.cadence)")
            XCTAssertEqual(Double(m.power), Double(row.power), accuracy: Double(row.power) * 0.01, "power cad \(row.cadence)")
            XCTAssertEqual(Double(m.energyPerHour), Double(row.energyPerHour), accuracy: Double(row.energyPerHour) * 0.035, "kcal/h cad \(row.cadence)")
        }
    }

    /// Hold out every other captured cadence inside the range (gaps twice the real ones) and
    /// interpolate it. MEASURED 2026-10-01: worst speed 50 (0.5 km/h), power 3 W, kcal/h 41.
    /// Locked at 60 / 4 / 45.
    func testInterpolationEveryOtherCadenceHeldOut_measuredWorst_speed50_power3_kcalh41() throws {
        let full = VirtualEchoBike.cadenceTable
        let kept = full.enumerated().filter { $0.offset % 2 == 0 || $0.offset == full.count - 1 }.map(\.element)
        var worst = (speed: 0, power: 0, perHour: 0)
        for row in full.enumerated().filter({ $0.offset % 2 == 1 && $0.offset != full.count - 1 }).map(\.element) {
            let m = VirtualEchoBike.instantaneous(forCadence: row.cadence, table: kept)
            worst.speed = max(worst.speed, abs(Int(m.speed) - Int(row.speed)))
            worst.power = max(worst.power, abs(Int(m.power) - Int(row.power)))
            worst.perHour = max(worst.perHour, abs(Int(m.energyPerHour) - Int(row.energyPerHour)))
        }
        print("INTERPOLATION worst error: speed \(worst.speed) power \(worst.power) kcal/h \(worst.perHour)")
        XCTAssertLessThanOrEqual(worst.speed, 60)
        XCTAssertLessThanOrEqual(worst.power, 4)
        XCTAssertLessThanOrEqual(worst.perHour, 45)
    }
}
