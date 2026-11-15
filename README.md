# VirtualEchoBike

A virtual Rogue Echo Bike console. It reproduces the console's Bluetooth FTMS Indoor Bike surface (2AD2 / 2AD3 / 2AD9 / 2ADA / 2ACC / 2A37) behind a clock the host drives, so every bike test can run without the bike. It was built from real captures of one console (firmware 30.1.61) on 2026-10-01. Licensed under Apache-2.0.

- **Foundation only.** No CoreBluetooth: UUIDs are strings. No dependencies.
- **No timers.** The host calls `frameTick(at:rider:)` once per console frame (~1 Hz), `strapTick(_:)` once per heart-rate packet, and `advance(to:)` to move the clock. Every notification comes out through `emit(characteristic, bytes)`, synchronously.

```bash
swift test    # from the package root; add --scratch-path <dir> to keep build products outside the source tree
```

The tests read the captures from `tools/ble-census/Fixtures/echo-m2-2026-10-01/` under `$SEMPERCLOCK_REPO` if it is set, else under the nearest directory above the test file that has that path.

## What is faithful, and what is modelled

| Class | Fields / behaviour | Basis |
|---|---|---|
| **Byte-faithful** | The 2AD2 layout: 27 B, flags 0x0BFE, resistance 0, kcal/min 0xFF. With a TIME target: 29 B, flags 0x1BFE, Remaining Time = target − elapsed. Every 2AD3 / 2ADA / 2AD9 byte and its order. The open, paused, coasting, frozen-end and stale frames. 2A37 shapes. | Tier T replays: byte equality on every row of 12 captures |
| **Table-faithful** | Instantaneous speed, power and kcal/h as functions of cadence. | 307 frames at 61 cadences (4–83 rpm), single-valued except one kcal/h jitter (cadence 106: 554 ×32, 553 ×1) |
| **Modelled** | Speed/power/kcal-h at cadences never captured: linear between captured neighbours; a power law above the top (power ≈ rpm^2.72). | Tier M hold-out locks below |
| **Modelled, not byte-faithful** | Distance, total energy, elapsed time, and the three averages: the console's own integrators. `ModelIntegrator` approximates them. | Tier M integrator lock below |

**In Tier T the console's integrators are FED** from the capture (`FixtureIntegrator`), on running frames and on the one snapshot frame per pause or end. So are the instantaneous fields of an end snapshot, which the console samples between frames. Everything else the bike synthesises. The bike must ask for exactly one integrator step per integrating frame: asking early shifts every later frame, asking late leaves the queue unconsumed, and both fail.

## Knobs (`VirtualEchoBike.Config`)

Line numbers are `events.jsonl` lines. Run ids: QS 195734, RIDE 200615, S1 201917, S2 202110, S3 202322, S4 203321, H1 203817, H2 204826, W1 212634, W2 213034, R1 215909, R2 220313.

| Knob | Default | Evidence for | Evidence against / unknown | Label |
|---|---|---|---|---|
| `resumeStatusAfterCPStart` | `.unlessStrapPaired` | 2ADA 04 on the first pedal after a Control Point start when no strap fed the console: S3 L40, R1 L30, R2 L32 | no 04 with a 20-RR backlog strap packet: W1, W2 | **HYPOTHESIS** n=3 vs 2. The inherited-target hole is open. `.onlyWithTarget` is **REFUTED by R1 L30** (no target, 04 sent). |
| `targetStatusOnlyOnChange` | true | S2 set 10 kcal from none → 0a0a00 (S2 L20) | S3 set the same 10 kcal → no 0A | **HYPOTHESIS** n=1 each. The target survives a disconnect. |
| `honoursTargets` | true | energy target ends the piece (S3 L106–L109); time target (R2 L77–L80) | distance target: FTMS spec only | captured (energy, time) |
| `autoPauseAfterCoastTicks` | 7 | RIDE L75–L84 coast, then 0202 before L87 | — | **n=1** |
| `framesAfterButtonEnd` | 3 | RIDE L210–L213, then silence until the disconnect | — | n=1 |
| `staleReplay` | true | a replay of the frame after the previous link's last one: RIDE L5, H2 L5, W2 L9, H1 L5, R2 L8 | S4 got none after S3's frozen end | **UNEXPLAINED** clearing rule. R2's replay is R1's end frame (bytes checked); that a Connect-screen visit came between is reported, not captured. |
| `rrBacklogCap` | 20 | first 2A37 after subscribe carries 20 RR: H1 L12, H2 L14, W1 L17, W2 L25 | — | captured |
| `advertisesFromFrozenEnd` | true | scan 213113 after a double stop | after a single stop: an advertising window 2–12 s after disconnect, gone by 95 s (from scans not included here, not re-measured) | scans 192814 / 194630 / 213113, not included; no bytes needed from them |
| `subscribeBurst` | none | 2AD3 0001 on subscribe 6/10 (QS L12, RIDE L13, S1 L10, S4 L10, W1 L18, H2 L9); 2ADA 0201 4/10 (RIDE L14, S4 L12, W1 L19, H2 L11) | neither in S2, S3, H1, W2 | **UNEXPLAINED**, configured per scenario with its captured delay |
| `openFrameIntegrators` | none | RIDE L23 carries the orphan's totals (el 97, 754 m) | H2 L23 zeros | **UNEXPLAINED**, per scenario |
| `initialTarget` / `undeliveredFrame` | none | scenario state from an earlier connection | — | per scenario |

**Fixed rules, each with its own evidence:**
- A stop on a running piece lands at the next frame: W1 L74, W2 L44, R1 L43.
- A stop on a paused piece lands at once: S4 L29.
- A second stop changes nothing: W2 L54.
- Frozen frames keep only cadence and heart rate live: W1 L78–L121.
- A pedal-open frame carries live cadence and heart rate: H1 L18.
- The first running frame below 5 rpm reads zero speed/power/kcal-h: QS L68, H2 L27; n=2.
- Coasting holds power and kcal/h while speed follows the fan: RIDE L75–L84.
- Coast-only speeds: 20/36/50 → 600/1081/1500.

## Fixture → test map

| Capture | Test | Rows byte-equal |
|---|---|---|
| S1 201917 | `testS1_requestControl_…` | 2AD9 1, 0 frames over 16 silent ticks |
| S2 202110 | `testS2_targetFromNone_emitsThe0A` | 2AD9 2, 2ADA 0a0a00 |
| S3 202322 | `testS3_kcal10Piece_…` | 2AD2 242, 2AD9 3, 2AD3 2, 2ADA 3, 2A37 123 |
| S4 203321 | `testS4_stopWhilePaused_…` | 2AD2 23, 2AD9 3, 2AD3 3, 2ADA 3 |
| W1 212634 | `testW1_stopWhileRunning_…` | 2AD2 61, 2A37 31 (backlog + stall), 2AD9 3, 2AD3 3, 2ADA 3 |
| W2 213034 | `testW2_staleFrameThenDoubleStop_…` | 2AD2 36, 2A37 18, 2AD9 4, 2AD3 2, 2ADA 2 |
| R1 215909 | `testR1_singleStopRunningNoTarget_…` | 2AD2 28 |
| R2 220313 | `testR2_timeTarget30_…` | 2AD2 92 (1 × 0x0BFE stale + 91 × 0x1BFE) |
| RIDE 200615 | `testRIDE_coastPauseButtonEnd_…` | 2AD2 125, plus silence for ~40 s after END |
| H1 203817 | `testH1_pedalOpenWithStrap_…` | 2AD2 79 (L75 kcal/h 553 vs 554 excused, field-limited), 2A37 45 |
| H2 204826 | `testH2_quickStartTwoHolders_…` | 2AD2 71, 2A37 38 (3.0 s packets, stall) |
| QS 195734 | `testQS_connectScreenThenQuickStart_…` | 2AD2 25, 0 frames over 95 silent ticks on the Connect screen |

Not replayed: the two GATT dumps; L-mac-held (220621), after-rogue-app (221257) and the RSSI dump (221346).

Every replay also asserts:
- the exact merged order of the 2AD3 / 2ADA / 2AD9 rows;
- each state row's position among the 2AD2 frames;
- a fully consumed integrator queue.

## Locked tolerances (Tier M), each from a measurement

| Test | Measured worst (2026-10-01) | Lock |
|---|---|---|
| every running frame matches the table | 1 miss: H1 L75, the declared jitter | exactly that miss |
| leave one run out | the same single miss over > 200 checked frames | exactly that miss |
| extrapolation above 70 rpm (hold out cadence > 140, predict R2's 146–166) | speed +1.11 %, power −0.68 %, kcal/h −2.90 % | 1.5 % / 1 % / 3.5 %. The linear model it replaced missed by −2.6 / −8 / −10.7 % and fails. |
| interpolation, every other cadence held out | speed 50, power 3 W, kcal/h 41 | 60 / 4 / 45 |
| `ModelIntegrator` over S3, H1, QS, R2, RIDE | distance 2.1 %–11.1 % LOW (the console's distance outruns the integral of its own speed field); kcal ±1; elapsed ±1 | distance −12 %…0 %, kcal ±1, elapsed ±1 |

## Mutation check

Twenty-one source mutants each turn a byte-equality replay red; a 22nd (+15 % distance) turns the integrator lock red. The mutant script is not part of this package. Knob-flip tests in the suite assert that the full replay goes red with each knob flipped.

## PII

The source and tests embed no console serial, no device identifier, no host path and no OS build string. The serial number defaults to a placeholder. The advertised name is a free string and is never a key: the console's own name changed with a firmware update. The captures carry a host path, a Bluetooth peripheral identifier and the console serial's last six digits in its advertised name; the public copies are scrubbed of all three, line for line (the tests cite line numbers).

The captures are real test rides, so they include the rider's heart-rate and RR-interval readings. Their device identifiers, host paths and console serial digits are replaced.

## Does not prove

- The console's integrators: they are fed in Tier T and only bounded in Tier M.
- FTMS ops never captured: a write before Request Control, unsupported ops, distance targets. These are spec only.
- The subscribe-burst and stale-cache clearing rules.
- Anything about ANT+ or iOS CoreBluetooth: every capture was taken on macOS.

## Trademark & affiliation

This project is **not affiliated with, endorsed, or sponsored by Rogue Fitness.** "Rogue" and "Echo Bike" are trademarks of their owner, used here only to describe interoperability.

## License

Apache-2.0. See `LICENSE`.
