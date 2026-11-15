//
//  TierTReplayTests.swift
//
//  Tier T: byte equality against real console captures. The console-integrated fields of
//  running frames are FED (FixtureIntegrator); everything else the bike synthesises.
//

import XCTest
@testable import VirtualEchoBike

final class TierTReplayTests: XCTestCase {

    /// S3 (202322): Request Control, a 10 kcal target the console already held from S2, Start;
    /// the piece opens paused, runs on pedalling, the console ends it itself at 10 kcal, and
    /// frozen frames with live cadence run to the disconnect.
    static var s3: Scenario {
        var s = Scenario(run: "20261001-202322")
        s.config.initialTarget = .energy(10)
        return s
    }

    func testS3_kcal10Piece_everyNotificationByteEqual() throws {
        let r = try replay(Self.s3)
        assertReplayMatches(r)
        // The capture's own row counts, so a vacuous replay cannot pass.
        XCTAssertEqual(r.expected["2AD2"]?.count, 242)
        XCTAssertEqual(r.expected["2AD9"]?.count, 3)
        XCTAssertEqual(r.expected["2AD3"]?.count, 2)
        XCTAssertEqual(r.expected["2ADA"]?.count, 3)
        XCTAssertEqual(r.expected["2A37"]?.count, 123)
        print("S3 REPLAY: 2AD2 \(r.emitted("2AD2").count)/242 · fed integrating frames \(r.integrator.consumed.count) · silent ticks \(r.silentTicks)")
    }

    // MARK: Each knob must move S3's bytes (a test that passes with a knob flipped is not a test)

    func testS3_knob_resumeStatusNever_dropsThe04() throws {
        var s = Self.s3
        s.config.resumeStatusAfterCPStart = .never
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full S3 replay must go RED with this knob flipped")
        XCTAssertEqual(r.emitted("2ADA").map(hexString), ["0202", "0201"])
        XCTAssertEqual(r.expected["2ADA"]?.map { hexString($0.bytes) }, ["0202", "04", "0201"])
    }

    func testS3_knob_targetStatusOnEveryWrite_addsA0A() throws {
        var s = Self.s3
        s.config.targetStatusOnlyOnChange = false
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full S3 replay must go RED with this knob flipped")
        XCTAssertEqual(r.emitted("2ADA").first.map(hexString), "0a0a00")
    }

    func testS3_knob_noInheritedTarget_addsA0A_04Stays() throws {
        var s = Self.s3
        s.config.initialTarget = nil
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full S3 replay must go RED with this knob flipped")
        // The write now changes the target (0A appears) and the start had a target: 04 stays.
        XCTAssertEqual(r.emitted("2ADA").map(hexString), ["0a0a00", "0202", "04", "0201"])
    }

    func testS3_knob_targetsIgnored_theConsoleNeverEnds() throws {
        var s = Self.s3
        s.config.honoursTargets = false
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full S3 replay must go RED with this knob flipped")
        XCTAssertFalse(r.emitted("2AD3").map(hexString).contains("0001"))
        XCTAssertGreaterThan(r.integrator.underflows, 0, "frozen frames were taken as running")
    }

    func testS3_frozenFramesKeepOnlyCadenceAndHeartRateLive() throws {
        let r = try replay(Self.s3)
        let frozen = r.emitted("2AD2").suffix(170).compactMap(VirtualEchoBike.IndoorBikeData.init(bytes:))
        XCTAssertEqual(frozen.count, 170)
        let snapshot = frozen[0]
        for f in frozen {
            var g = f
            g.instantaneousCadence = snapshot.instantaneousCadence
            g.heartRate = snapshot.heartRate
            XCTAssertEqual(g, snapshot)
        }
        XCTAssertEqual(snapshot.totalEnergy, 10)
        XCTAssertEqual(snapshot.instantaneousSpeed, 3600, "the end snapshot holds the end-instant speed, not the live cadence's")
    }
}
