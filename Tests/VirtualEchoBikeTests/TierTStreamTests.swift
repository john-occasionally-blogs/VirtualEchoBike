//
//  TierTStreamTests.swift
//
//  Tier T on the stream captures: the console run from its own buttons or by pedalling.
//

import XCTest
@testable import VirtualEchoBike

final class TierTStreamTests: XCTestCase {

    /// RIDE (200615): stale frame on subscribe; the orphan closed (UNEXPLAINED burst); a
    /// pedal-open whose frame carries the orphan's totals (UNEXPLAINED); a ride; the legs stop
    /// at L75 (coast); auto-pause after 7 coasting frames; the console's END button; 3 frames
    /// then silence.
    static var ride: Scenario {
        var s = Scenario(run: "20261001-200615")
        s.staleFromCapture = true
        s.burstLines = [13, 14]
        s.coastFromLine = 75
        s.buttons = [(208, .end)]
        s.openFrameFromLine = 23
        return s
    }

    func testRIDE_coastPauseButtonEnd_everyNotificationByteEqual() throws {
        let r = try replay(Self.ride)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 125)
        XCTAssertGreaterThan(r.silentTicks, 30, "the console notified nothing for ~40 s after END: the bike must stay silent")
        print("RIDE REPLAY: 2AD2 \(r.emitted("2AD2").count)/125 · fed \(r.integrator.consumed.count) · silent ticks \(r.silentTicks)")
    }

    func testRIDE_knob_noAutoPause_coastsOn() throws {
        var s = Self.ride
        s.config.autoPauseAfterCoastTicks = nil
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the full RIDE replay must go RED without the auto-pause")
        XCTAssertFalse(r.emitted("2ADA").map(hexString).contains("0202") && r.emitted("2ADA").map(hexString).filter { $0 == "0202" }.count == 2)
    }

    func testRIDE_knob_framesAfterButtonEnd_zeroAndFive() throws {
        for n in [0, 5] {
            var s = Self.ride
            s.config.framesAfterButtonEnd = n
            let r = try replay(s)
            XCTAssertFalse(replayMismatches(r).isEmpty, "framesAfterButtonEnd=\(n) must go RED")
            XCTAssertEqual(r.emitted("2AD2").count, 125 - 3 + n)
        }
    }

    func testRIDE_knob_noOrphanTotals_openFrameIsZeros() throws {
        var s = Self.ride
        s.openFrameFromLine = nil
        let r = try replay(s)
        XCTAssertFalse(replayMismatches(r).isEmpty, "the UNEXPLAINED orphan-totals knob must move RIDE's bytes")
    }

    /// H1 (203817): stale zero frame; a strap on the console (20-RR backlog); pedalling with
    /// the client connected opens the session with no button.
    func testH1_pedalOpenWithStrap_everyNotificationByteEqual() throws {
        var s = Scenario(run: "20261001-203817")
        s.staleFromCapture = true
        s.kcalPerHourJitterLines = [75]               // 553 vs 554 at cadence 106 (declared)
        let r = try replay(s)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 79)
        var strict = s
        strict.kcalPerHourJitterLines = []
        XCTAssertEqual(replayMismatches(try replay(strict)).count, 1, "without the excuse, exactly the jitter row differs")
        print("H1 REPLAY: 2AD2 \(r.emitted("2AD2").count)/79 · 2A37 \(r.emitted("2A37").count)/\(r.expected["2A37"]!.count) · fed \(r.integrator.consumed.count)")
    }

    /// H2 (204826): stale frame with HR; the orphan closed (UNEXPLAINED burst); the console's
    /// Quick Start; a strap held by the phone and the console (3.0 s packets, a stall); a frame
    /// lost to the radio (L82-L84).
    func testH2_quickStartTwoHolders_everyNotificationByteEqual() throws {
        var s = Scenario(run: "20261001-204826")
        s.staleFromCapture = true
        s.burstLines = [9, 11]
        s.buttons = [(23, .quickStart)]
        let r = try replay(s)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 71)
        print("H2 REPLAY: 2AD2 \(r.emitted("2AD2").count)/71 · 2A37 \(r.emitted("2A37").count)/\(r.expected["2A37"]!.count) · fed \(r.integrator.consumed.count)")
    }

    /// QS (195734): 94 s on the Connect screen with no frame; the console's Quick Start.
    func testQS_connectScreenThenQuickStart_everyNotificationByteEqual() throws {
        var s = Scenario(run: "20261001-195734")
        s.burstLines = [12]
        s.buttons = [(63, .quickStart)]
        let r = try replay(s)
        assertReplayMatches(r)
        XCTAssertEqual(r.expected["2AD2"]?.count, 25)
        XCTAssertGreaterThan(r.silentTicks, 80, "94 s of Connect screen: the bike must stay silent on every tick")
        print("QS REPLAY: 2AD2 \(r.emitted("2AD2").count)/25 · fed \(r.integrator.consumed.count) · silent ticks \(r.silentTicks)")
    }
}
