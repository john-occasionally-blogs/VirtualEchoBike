//
//  TierTTargetTimeTests.swift
//
//  Tier T on tonight's second bike session: R1 (215909) a single stop on a running piece
//  with no target, R2 (220313) a 30 s time target the console ends itself.
//

import XCTest
@testable import VirtualEchoBike

final class TierTTargetTimeTests: XCTestCase {

    static var r1: Scenario {
        var s = Scenario(run: "20261001-215909")
        s.burstLines = [17]                           // UNEXPLAINED: 0001 after the 800001
        return s
    }

    static var r2: Scenario {
        var s = Scenario(run: "20261001-220313")
        s.staleFromCapture = true                     // R1's end frame, replayed on subscribe (L8)
        return s
    }

    func testR1_singleStopRunningNoTarget_everyNotificationByteEqual() throws {
        let r = try replay(Self.r1)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 28)
        XCTAssertEqual(r.expected["2ADA"]?.map { hexString($0.bytes) }, ["0202", "04", "0201"])
        print("R1 REPLAY: 2AD2 \(r.emitted("2AD2").count)/28 · fed \(r.integrator.consumed.count) · silent ticks \(r.silentTicks)")
    }

    /// The refutation, as a test: under the old default the R1 replay loses its 04.
    func testR1_refutesOnlyWithTarget() throws {
        var s = Self.r1
        s.config.resumeStatusAfterCPStart = .onlyWithTarget
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "R1 sent 04 with no target: .onlyWithTarget must go RED")
        XCTAssertEqual(r.emitted("2ADA").map(hexString), ["0202", "0201"])
    }

    func testR2_timeTarget30_everyNotificationByteEqual() throws {
        let r = try replay(Self.r2)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 92)
        XCTAssertEqual(r.expected["2ADA"]?.map { hexString($0.bytes) }, ["0e1e00", "0202", "04", "0201"])
        print("R2 REPLAY: 2AD2 \(r.emitted("2AD2").count)/92 · fed \(r.integrator.consumed.count) · silent ticks \(r.silentTicks)")
    }

    func testR2_remainingTimeCountsDownAndTheStaleFrameKeepsTheOldFlags() throws {
        let r = try replay(Self.r2)
        let frames = r.emitted("2AD2").compactMap(VirtualEchoBike.IndoorBikeData.init(bytes:))
        XCTAssertEqual(frames.count, 92)
        XCTAssertNil(frames[0].remainingTime, "the stale frame belongs to R1: flags 0x0BFE")
        XCTAssertEqual(frames[1].remainingTime, 30, "the open frame already counts: rem = target")
        XCTAssertTrue(frames.dropFirst().allSatisfy { $0.remainingTime != nil })
        for f in frames.dropFirst() { XCTAssertEqual(Int(f.remainingTime!), max(0, 30 - Int(f.elapsedTime))) }
        XCTAssertEqual(frames.last?.remainingTime, 0)
    }

    func testS3_energyTargetCarriesNoRemainingTime() throws {
        let r = try replay(TierTReplayTests.s3)
        let frames = r.emitted("2AD2").compactMap(VirtualEchoBike.IndoorBikeData.init(bytes:))
        XCTAssertEqual(frames.count, 242)
        XCTAssertTrue(frames.allSatisfy { $0.remainingTime == nil })
    }
}
