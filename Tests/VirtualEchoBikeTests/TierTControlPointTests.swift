//
//  TierTControlPointTests.swift
//
//  Tier T on the Control Point captures other than S3.
//

import XCTest
@testable import VirtualEchoBike

final class TierTControlPointTests: XCTestCase {

    // MARK: W1 (212634): a strap on the console, Start, ride, a Control Point Stop on the
    // RUNNING piece; frozen frames keep cadence and heart rate live.

    static var w1: Scenario {
        var s = Scenario(run: "20261001-212634")
        s.burstLines = [18, 19]                       // UNEXPLAINED: 0001 + 0201 after the 800001
        return s
    }

    func testW1_stopWhileRunning_everyNotificationByteEqual() throws {
        let r = try replay(Self.w1)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 61)
        XCTAssertEqual(r.expected["2AD9"]?.count, 3)
        XCTAssertEqual(r.expected["2AD3"]?.count, 3)
        XCTAssertEqual(r.expected["2ADA"]?.count, 3)
        XCTAssertGreaterThan(r.expected["2A37"]?.count ?? 0, 0)
        print("W1 REPLAY: 2AD2 \(r.emitted("2AD2").count)/61 · 2A37 \(r.emitted("2A37").count)/\(r.expected["2A37"]!.count) · fed \(r.integrator.consumed.count) · silent ticks \(r.silentTicks)")
    }

    func testW1_openPausedFramesCarryTheLiveHeartRate() throws {
        let r = try replay(Self.w1)
        let frames = r.emitted("2AD2").compactMap(VirtualEchoBike.IndoorBikeData.init(bytes:))
        XCTAssertEqual(frames.first?.heartRate, 0, "the open frame reads 0 bpm (W1 L24)")
        XCTAssertEqual(frames.dropFirst().first?.heartRate, 115, "the paused frames carry the strap (W1 L27)")
    }

    func testW1_knob_resumeStatusAlways_addsA04() throws {
        var s = Self.w1
        s.config.resumeStatusAfterCPStart = .always
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full W1 replay must go RED with this knob flipped")
        XCTAssertTrue(r.emitted("2ADA").map(hexString).contains("04"))
    }

    func testW1_knob_noBacklog_firstHeartRatePacketCarriesOneInterval() throws {
        var s = Self.w1
        s.config.rrBacklogCap = 1
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full W1 replay must go RED with this knob flipped")
        XCTAssertEqual(r.emitted("2A37").first?.count, 4)
        XCTAssertEqual(r.expected["2A37"]?.first?.bytes.count, 42)
    }

    func testW1_knob_noSubscribeBurst_dropsTheIdleAndStopRows() throws {
        var s = Self.w1
        s.burstLines = []
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full W1 replay must go RED without the UNEXPLAINED burst")
    }

    // MARK: W2 (213034): the stale frame left by W1 on subscribe, Start, ride, a stop on the
    // running piece, then a second stop that changes nothing.

    static var w2: Scenario {
        var s = Scenario(run: "20261001-213034")
        s.staleFromCapture = true
        return s
    }

    func testW2_staleFrameThenDoubleStop_everyNotificationByteEqual() throws {
        let r = try replay(Self.w2)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 36)
        XCTAssertEqual(r.expected["2AD9"]?.count, 4)
        XCTAssertEqual(r.expected["2AD3"]?.count, 2)
        XCTAssertEqual(r.expected["2ADA"]?.count, 2)
        print("W2 REPLAY: 2AD2 \(r.emitted("2AD2").count)/36 · 2A37 \(r.emitted("2A37").count)/\(r.expected["2A37"]!.count) · fed \(r.integrator.consumed.count) · silent ticks \(r.silentTicks)")
    }

    func testW2_knob_staleReplayOff_dropsTheFirstFrame() throws {
        var s = Self.w2
        s.config.staleReplay = false
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full W2 replay must go RED with stale replay off")
        XCTAssertEqual(r.emitted("2AD2").count, 35)
    }

    // MARK: S4 (203321): Start, then a Stop while the piece is still paused; zero frames
    // continue to the disconnect.

    static var s4: Scenario {
        var s = Scenario(run: "20261001-203321")
        s.burstLines = [10, 12]                       // UNEXPLAINED: 0001 + 0201 before the 800001
        return s
    }

    func testS4_stopWhilePaused_everyNotificationByteEqual() throws {
        let r = try replay(Self.s4)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 23)
        XCTAssertEqual(r.expected["2AD9"]?.count, 3)
        XCTAssertEqual(r.expected["2AD3"]?.count, 3)
        XCTAssertEqual(r.expected["2ADA"]?.count, 3)
        print("S4 REPLAY: 2AD2 \(r.emitted("2AD2").count)/23 · fed \(r.integrator.consumed.count) · silent ticks \(r.silentTicks)")
    }

    // MARK: S1 (201917) and S2 (202110): Request Control; a 10 kcal target from none.

    func testS1_requestControl_everyNotificationByteEqual() throws {
        var s = Scenario(run: "20261001-201917")
        s.burstLines = [10]                           // UNEXPLAINED: 0001 on subscribe
        let r = try replay(s)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD9"]?.count, 1)
        XCTAssertEqual(r.expected["2AD2"]?.count, 0)
        XCTAssertGreaterThan(r.silentTicks, 10, "the console's clock ran ~17 s with no session: the bike must stay silent")
        print("S1 REPLAY: 2AD9 \(r.emitted("2AD9").count)/1 · 2AD2 \(r.emitted("2AD2").count)/0 · silent ticks \(r.silentTicks)")
    }

    func testS2_targetFromNone_emitsThe0A() throws {
        let r = try replay(Scenario(run: "20261001-202110"))
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2ADA"]?.map { hexString($0.bytes) }, ["0a0a00"])
    }
}
