//
//  TierMIntegratorTests.swift
//
//  Tier M: ModelIntegrator against the console's own integrators over whole running pieces.
//  The console's integrators are NOT byte-faithful in this package; these locks bound how far
//  the model may drift from them.
//

import XCTest
@testable import VirtualEchoBike

final class TierMIntegratorTests: XCTestCase {

    struct PieceError { let run: String; let frames: Int; let seconds: Double; let distance: (model: Int, console: Int); let energy: (model: Int, console: Int); let elapsed: (model: Int, console: Int) }

    /// Drive ModelIntegrator through a capture's running frames (from the first moving frame to
    /// the last frame before 2AD3 0001 or the disconnect), cadence from each frame, dt from
    /// the frame times, and compare its totals with the console's last running frame.
    static func piece(_ run: String, endLine: Int? = nil) throws -> PieceError {
        let events = try Fixtures.load(run)
        let idle = events.first { $0.kind == "notify" && $0.char == "2AD3" && $0.hex == "0001" && $0.line > 20 }?.line ?? Int.max
        let frames = events.filter { $0.kind == "notify" && $0.char == "2AD2" && $0.line < min(idle, endLine ?? Int.max) }
            .compactMap { e in VirtualEchoBike.IndoorBikeData(bytes: e.payload).map { (e.t, $0) } }
        guard let start = frames.firstIndex(where: { $0.1.instantaneousCadence > 0 && $0.1.elapsedTime == 0 && $0.1.totalDistance == 0 }) else {
            throw FixtureError.runNotFound("no running piece in \(run)")
        }
        let model = VirtualEchoBike.ModelIntegrator()
        var last = VirtualEchoBike.Integrators()
        var previousT = frames[start].0 - 1
        for (t, f) in frames[start...] {
            let inst = VirtualEchoBike.instantaneous(forCadence: f.instantaneousCadence)
            last = model.step(.running, cadence: f.instantaneousCadence, instantaneous: inst, dt: t - previousT).integrators
            previousT = t
        }
        let console = frames.last!.1
        return PieceError(run: run, frames: frames.count - start, seconds: frames.last!.0 - frames[start].0,
                          distance: (Int(last.totalDistance), Int(console.totalDistance)),
                          energy: (Int(last.totalEnergy), Int(console.totalEnergy)),
                          elapsed: (Int(last.elapsedTime), Int(console.elapsedTime)))
    }

    /// MEASURED 2026-10-01 over five pieces (S3, H1, QS, R2, RIDE to its coast): the model's
    /// distance reads LOW by 2.1 % (H1) to 11.1 % (R2: 272 vs 306 m) — the console's distance
    /// runs ahead of the integral of its own instantaneous speed (R2's average-speed field says
    /// 38.1 km/h; its frames average 33.8). kcal within 1 (S3 10 vs 9), elapsed within 1.
    /// Locked: distance between -12 % and 0 %, kcal and elapsed within 1. A model change that
    /// drifts past these fails; one that removes the low bias must re-measure and re-lock.
    func testModelIntegrator_measuredWorst_distanceLow11pct_kcal1_elapsed1() throws {
        let pieces = try [Self.piece("20261001-202322"), Self.piece("20261001-203817"), Self.piece("20261001-195734"),
                          Self.piece("20261001-220313"), Self.piece("20261001-200615", endLine: 75)]
        XCTAssertEqual(pieces.count, 5)
        XCTAssertGreaterThan(pieces.map(\.frames).reduce(0, +), 150, "positive control: the pieces were read")
        for p in pieces {
            let err = Double(p.distance.model - p.distance.console) / Double(p.distance.console)
            XCTAssertLessThanOrEqual(err, 0, "\(p.run): the model now reads distance HIGH — re-measure")
            XCTAssertGreaterThanOrEqual(err, -0.12, "\(p.run): distance \(p.distance)")
            XCTAssertLessThanOrEqual(abs(p.energy.model - p.energy.console), 1, "\(p.run): kcal \(p.energy)")
            XCTAssertLessThanOrEqual(abs(p.elapsed.model - p.elapsed.console), 1, "\(p.run): elapsed \(p.elapsed)")
            print("INTEGRATOR \(p.run): \(p.frames) frames / \(String(format: "%.1f", p.seconds)) s · distance model \(p.distance.model) console \(p.distance.console) · kcal model \(p.energy.model) console \(p.energy.console) · elapsed model \(p.elapsed.model) console \(p.elapsed.console)")
        }
    }
}
