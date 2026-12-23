//
//  VirtualEchoBike.swift
//
//  SemperClock-xcuv0 — a virtual Rogue Echo Bike console: the FTMS Indoor Bike GATT
//  surface (2AD2 / 2AD3 / 2AD9 / 2ADA / 2ACC / 2A37) behind a deterministic, host-driven
//  clock, built from real console captures (tools/ble-census/Fixtures/echo-m2-2026-10-01,
//  firmware 30.1.61, recorded 2026-10-01). Planned for open source, like VirtualPM5:
//  self-contained, Foundation only (no CoreBluetooth: UUIDs are strings), a public seam,
//  no device identifiers.
//
//  THE HOST DRIVES TIME. There is no Timer. The host calls `frameTick(at:rider:)` once per
//  console frame (the console notifies 2AD2 at ~1 Hz) and `strapTick(_:)` once per heart-rate
//  packet (~2.0 s; ~3.0 s while a second central also holds the strap). Everything the
//  console would notify is delivered through `emit(characteristic, bytes)` synchronously.
//
//  FIDELITY — which bytes are faithful and which are modelled:
//  - BYTE-FAITHFUL (each value seen on the wire): the 2AD2 layout (27 B, flags 0x0BFE,
//    resistance 0, kcal/min 0xFF; 29 B and flags 0x1BFE with Remaining Time = target - elapsed
//    while a TIME target is active, R2 220313); every 2AD3 / 2ADA / 2AD9
//    byte and the order of those rows against the 2AD2 frames; the paused, frozen-end, open
//    and stale frames; 2A37 shapes (no strap = 00 00; strap = flags 0x10, uint8 bpm, RR list,
//    the first packet after subscribing carrying a backlog of up to 20 RR intervals).
//  - TABLE-FAITHFUL: instantaneous speed, power and kcal/h are lookup tables of cadence,
//    harvested from 307 captured frames at 61 cadences (4-83 rpm). All single-valued except one
//    kcal/h jitter (cadence 106: 554 x32, 553 x1; the table keeps 554). Cadences that were never
//    seen are MODELLED: linear between captured neighbours (held-out error <= 2 units), and above
//    the fastest captured cadence a power law fitted on the table's own 50 rpm..top span.
//  - MODELLED, NOT BYTE-FAITHFUL: distance, total energy, elapsed time and the three averages
//    (the console's own integrators; e.g. its distance steps alternate 11 m / 6 m at a steady
//    32.4 km/h). `ModelIntegrator` approximates them. A replay of a capture can instead FEED
//    them through `EchoIntegrator`, which is how the byte-equality tests isolate the console
//    behaviour this file claims.
//
//  UNEXPLAINED (per-scenario knobs, not rules; see Config): the status burst some connections
//  receive on subscribe, the totals carried by a session-open frame, and when the stale-frame
//  cache clears. HYPOTHESES (defaults chosen from too few captures): `resumeStatusAfterCPStart`,
//  `targetStatusOnlyOnChange`, `autoPauseAfterCoastTicks`. SPEC-ONLY (FTMS, never captured):
//  op codes other than 00/07/08 01/09/0D, writes before Request Control, distance targets, the
//  result codes 02/03/05. The time target (0D) IS captured: R2 (220313) 800d01, 2ADA 0e1e00,
//  91 frames at 0x1BFE, console self-end at elapsed 30 (L77-L80).
//

import Foundation

public final class VirtualEchoBike {

    // MARK: - GATT identifiers

    public enum UUIDs {
        public static let fitnessMachineService = "1826"
        public static let indoorBikeData = "2AD2"
        public static let trainingStatus = "2AD3"
        public static let controlPoint = "2AD9"
        public static let machineStatus = "2ADA"
        public static let machineFeature = "2ACC"
        public static let heartRateService = "180D"
        public static let heartRateMeasurement = "2A37"
        public static let bodySensorLocation = "2A38"
        public static let batteryService = "180F"
        public static let batteryLevel = "2A19"
        public static let deviceInformationService = "180A"
        public static let manufacturerName = "2A29"
        public static let modelNumber = "2A24"
        public static let serialNumber = "2A25"
        public static let hardwareRevision = "2A27"
        public static let firmwareRevision = "2A26"
        public static let softwareRevision = "2A28"
        public static let vendorService = "0000FFF0-0000-1000-8000-E50E24DCCA9E"
        public static let vendorNotify = "0000FFF1-0000-1000-8000-E50E24DCCA9E"
        public static let vendorWrite = "0000FFF2-0000-1000-8000-E50E24DCCA9E"
    }

    /// 2ACC as read from the console: machine bits 0,1,2,7,9,10,12,13,14; target bits 5
    /// (expended energy), 8 (distance), 9 (training time).
    public static let machineFeatureBytes: [UInt8] = [0x87, 0x76, 0x00, 0x00, 0x20, 0x03, 0x00, 0x00]
    /// FTMS service data in the console's advertisement: machine available, indoor bike.
    public static let advertisedServiceData: [UInt8] = [0x01, 0x20, 0x00]
    public static let advertisedServices = [UUIDs.heartRateService, UUIDs.fitnessMachineService]

    // MARK: - 2AD2 Indoor Bike Data

    /// One 2AD2 frame. Units are the wire's: speed 0.01 km/h, cadence 0.5 rpm, distance m
    /// (24-bit), power W, energy kcal, elapsed s.
    public struct IndoorBikeData: Equatable {
        public var instantaneousSpeed: UInt16 = 0
        public var averageSpeed: UInt16 = 0
        public var instantaneousCadence: UInt16 = 0
        public var averageCadence: UInt16 = 0
        public var totalDistance: UInt32 = 0
        public var resistanceLevel: Int16 = 0
        public var instantaneousPower: Int16 = 0
        public var averagePower: Int16 = 0
        public var totalEnergy: UInt16 = 0
        public var energyPerHour: UInt16 = 0
        public var energyPerMinute: UInt8 = 0xFF
        public var heartRate: UInt8 = 0
        public var elapsedTime: UInt16 = 0
        /// Present only while a TIME target is active (R2: 91 of 91 frames after the start,
        /// flags 0x1BFE); absent with an energy target (S3: 242 of 242 at 0x0BFE) or none.
        public var remainingTime: UInt16?

        /// The flags word without a time target: Average Speed, Instantaneous Cadence, Average
        /// Cadence, Total Distance, Resistance Level, Instantaneous Power, Average Power,
        /// Expended Energy, Heart Rate, Elapsed Time.
        public static let baseFlags: UInt16 = 0x0BFE
        /// Bit 12, Remaining Time.
        public static let remainingTimeFlag: UInt16 = 0x1000
        public static let baseByteCount = 27

        public var flags: UInt16 { remainingTime == nil ? Self.baseFlags : Self.baseFlags | Self.remainingTimeFlag }

        public init() {}

        public init?(bytes: [UInt8]) {
            guard bytes.count >= 2 else { return nil }
            let flags = UInt16(bytes[0]) | UInt16(bytes[1]) << 8
            switch (flags, bytes.count) {
            case (Self.baseFlags, Self.baseByteCount), (Self.baseFlags | Self.remainingTimeFlag, Self.baseByteCount + 2): break
            default: return nil
            }
            func u16(_ i: Int) -> UInt16 { UInt16(bytes[i]) | UInt16(bytes[i + 1]) << 8 }
            instantaneousSpeed = u16(2)
            averageSpeed = u16(4)
            instantaneousCadence = u16(6)
            averageCadence = u16(8)
            totalDistance = UInt32(bytes[10]) | UInt32(bytes[11]) << 8 | UInt32(bytes[12]) << 16
            resistanceLevel = Int16(bitPattern: u16(13))
            instantaneousPower = Int16(bitPattern: u16(15))
            averagePower = Int16(bitPattern: u16(17))
            totalEnergy = u16(19)
            energyPerHour = u16(21)
            energyPerMinute = bytes[23]
            heartRate = bytes[24]
            elapsedTime = u16(25)
            if bytes.count == Self.baseByteCount + 2 { remainingTime = u16(27) }
        }

        public func encoded() -> [UInt8] {
            var b: [UInt8] = []
            b.reserveCapacity(Self.baseByteCount + 2)
            func u16(_ v: UInt16) { b.append(UInt8(v & 0xFF)); b.append(UInt8(v >> 8)) }
            u16(flags)
            u16(instantaneousSpeed)
            u16(averageSpeed)
            u16(instantaneousCadence)
            u16(averageCadence)
            b.append(UInt8(totalDistance & 0xFF))
            b.append(UInt8((totalDistance >> 8) & 0xFF))
            b.append(UInt8((totalDistance >> 16) & 0xFF))
            u16(UInt16(bitPattern: resistanceLevel))
            u16(UInt16(bitPattern: instantaneousPower))
            u16(UInt16(bitPattern: averagePower))
            u16(totalEnergy)
            u16(energyPerHour)
            b.append(energyPerMinute)
            b.append(heartRate)
            u16(elapsedTime)
            if let remainingTime { u16(remainingTime) }
            return b
        }

        /// The console-integrated fields of this frame.
        public var integrators: Integrators {
            get {
                Integrators(totalDistance: totalDistance, totalEnergy: totalEnergy, elapsedTime: elapsedTime,
                            averageSpeed: averageSpeed, averageCadence: averageCadence, averagePower: averagePower)
            }
            set {
                totalDistance = newValue.totalDistance
                totalEnergy = newValue.totalEnergy
                elapsedTime = newValue.elapsedTime
                averageSpeed = newValue.averageSpeed
                averageCadence = newValue.averageCadence
                averagePower = newValue.averagePower
            }
        }

        /// The cadence-derived instantaneous fields of this frame.
        public var instantaneous: Instantaneous {
            get { Instantaneous(speed: instantaneousSpeed, power: instantaneousPower, energyPerHour: energyPerHour) }
            set {
                instantaneousSpeed = newValue.speed
                instantaneousPower = newValue.power
                energyPerHour = newValue.energyPerHour
            }
        }
    }

    /// Fields the console integrates over a piece. Modelled, not byte-faithful (see header).
    public struct Integrators: Equatable {
        public var totalDistance: UInt32 = 0
        public var totalEnergy: UInt16 = 0
        public var elapsedTime: UInt16 = 0
        public var averageSpeed: UInt16 = 0
        public var averageCadence: UInt16 = 0
        public var averagePower: Int16 = 0
        public init(totalDistance: UInt32 = 0, totalEnergy: UInt16 = 0, elapsedTime: UInt16 = 0,
                    averageSpeed: UInt16 = 0, averageCadence: UInt16 = 0, averagePower: Int16 = 0) {
            self.totalDistance = totalDistance
            self.totalEnergy = totalEnergy
            self.elapsedTime = elapsedTime
            self.averageSpeed = averageSpeed
            self.averageCadence = averageCadence
            self.averagePower = averagePower
        }
    }

    /// Instantaneous speed / power / kcal-per-hour, which the console derives from cadence.
    public struct Instantaneous: Hashable {
        public var speed: UInt16
        public var power: Int16
        public var energyPerHour: UInt16
        public init(speed: UInt16 = 0, power: Int16 = 0, energyPerHour: UInt16 = 0) {
            self.speed = speed
            self.power = power
            self.energyPerHour = energyPerHour
        }
        public static let zero = Instantaneous()
    }

    // MARK: - Cadence tables

    /// (cadence in 0.5 rpm, speed in 0.01 km/h, power W, kcal/h), harvested from every captured
    /// frame where the piece was running (coast holds and end snapshots excluded), 17 runs.
    public static let cadenceTable: [CadenceRow] = [
        (8, 240, 4, 12), (10, 300, 5, 15), (12, 360, 5, 15), (14, 420, 6, 18), (16, 480, 7, 21),
        (22, 660, 10, 30), (24, 720, 11, 33), (26, 780, 11, 33), (28, 841, 12, 36), (34, 1022, 15, 45),
        (38, 1142, 16, 48), (40, 1200, 17, 51), (42, 1263, 20, 60), (44, 1323, 23, 69), (52, 1565, 34, 102),
        (56, 1682, 40, 120), (58, 1747, 43, 129), (62, 1865, 50, 150), (64, 1925, 54, 162), (66, 1988, 59, 177),
        (68, 2045, 63, 189), (70, 2105, 67, 201), (72, 2168, 71, 213), (74, 2222, 75, 225), (78, 2352, 84, 252),
        (80, 2400, 88, 265), (82, 2465, 95, 286), (84, 2535, 102, 307), (86, 2589, 109, 328), (88, 2647, 116, 349),
        (90, 2706, 123, 370), (92, 2769, 129, 388), (94, 2834, 136, 409), (96, 2880, 143, 430), (98, 2950, 150, 451),
        (100, 3000, 157, 472), (102, 3076, 166, 499), (104, 3130, 175, 526), (106, 3185, 184, 554), (108, 3243, 193, 581),
        (110, 3302, 203, 611), (112, 3364, 212, 638), (114, 3428, 221, 665), (116, 3495, 230, 692), (118, 3564, 239, 719),
        (120, 3600, 248, 746), (122, 3673, 262, 788), (124, 3750, 277, 834), (126, 3789, 291, 876), (128, 3870, 306, 921),
        (130, 3913, 320, 963), (132, 4000, 334, 1005), (134, 4044, 349, 1050), (136, 4090, 363, 1093), (138, 4186, 378, 1138),
        (140, 4235, 392, 1180), (146, 4390, 442, 1331), (156, 4736, 526, 1583), (162, 4864, 581, 1799), (164, 4931, 602, 1864),
        (166, 5000, 624, 1932),
    ]

    public typealias CadenceRow = (cadence: UInt16, speed: UInt16, power: Int16, energyPerHour: UInt16)

    /// Speed at cadences seen only while coasting (RIDE L77/L78/L81), where speed follows the
    /// decaying fan but power and kcal/h hold. At the coast cadences the table also has (70, 26,
    /// 14, 10) the coast speeds equal the table's, byte for byte.
    public static let coastSpeedTable: [(cadence: UInt16, speed: UInt16)] = [(20, 600), (36, 1081), (50, 1500)]

    /// Instantaneous fields for a cadence: the captured value when the cadence was seen,
    /// otherwise MODELLED — linear between captured neighbours, and above the fastest captured
    /// cadence a power law (speed, power and kcal/h each fitted between 50 rpm and the top of
    /// the table; power rises as roughly rpm^2.7). Cadence 0 reads all zero.
    public static func instantaneous(forCadence cadence: UInt16, table: [CadenceRow] = cadenceTable) -> Instantaneous {
        guard cadence > 0, let top = table.last else { return .zero }
        if let hit = table.first(where: { $0.cadence == cadence }) {
            return Instantaneous(speed: hit.speed, power: hit.power, energyPerHour: hit.energyPerHour)
        }
        var modelled = interpolated(cadence, table: table, top: top)
        if let coast = coastSpeedTable.first(where: { $0.cadence == cadence }) { modelled.speed = coast.speed }
        return modelled
    }

    private static func interpolated(_ cadence: UInt16, table: [CadenceRow], top: CadenceRow) -> Instantaneous {
        if cadence > top.cadence {
            let base = table.first(where: { $0.cadence >= 100 }) ?? table[0]
            let ratio = Double(cadence) / Double(top.cadence)
            let span = log(Double(top.cadence) / Double(base.cadence))
            func extend(_ hi: Double, _ lo: Double) -> Int {
                let k = span > 0 && lo > 0 && hi > 0 ? log(hi / lo) / span : 1
                return Int((hi * pow(ratio, k)).rounded())
            }
            return Instantaneous(speed: UInt16(clamping: extend(Double(top.speed), Double(base.speed))),
                                 power: Int16(clamping: extend(Double(top.power), Double(base.power))),
                                 energyPerHour: UInt16(clamping: extend(Double(top.energyPerHour), Double(base.energyPerHour))))
        }
        let b = table.first(where: { $0.cadence > cadence })!
        let a: CadenceRow = table.last(where: { $0.cadence < cadence }) ?? (0, 0, 0, 0)
        let f: Double = (Double(cadence) - Double(a.cadence)) / (Double(b.cadence) - Double(a.cadence))
        func lerp(_ x: Double, _ y: Double) -> Int { Int((x + (y - x) * f).rounded()) }
        let speed: Int = lerp(Double(a.speed), Double(b.speed))
        let power: Int = lerp(Double(a.power), Double(b.power))
        let perHour: Int = lerp(Double(a.energyPerHour), Double(b.energyPerHour))
        return Instantaneous(speed: UInt16(clamping: speed), power: Int16(clamping: power),
                             energyPerHour: UInt16(clamping: perHour))
    }

    // MARK: - Integration seam

    public enum IntegratorStep: Equatable {
        /// A frame while the athlete pedals.
        case running
        /// A frame after pedalling stopped: elapsed ticks on, distance and energy hold.
        case coasting
        /// The one frame taken when the console auto-pauses (averages recompute once).
        case pauseSnapshot
        /// The one frame taken when a piece ends at a target or by a Control Point stop.
        case endSnapshot
    }

    public struct IntegratorResult {
        public var integrators: Integrators
        /// For `.endSnapshot` only: the instantaneous fields at the end instant, which the
        /// console samples between frames. nil means "use the cadence table".
        public var endInstantaneous: Instantaneous?
        public init(integrators: Integrators, endInstantaneous: Instantaneous? = nil) {
            self.integrators = integrators
            self.endInstantaneous = endInstantaneous
        }
    }

    /// Supplies the console-integrated fields. `ModelIntegrator` approximates them; a capture
    /// replay feeds the captured values. The bike asks for exactly one step per frame that
    /// integrates (running and coasting frames, plus one snapshot per pause or end).
    public protocol EchoIntegrator: AnyObject {
        func reset()
        func step(_ step: IntegratorStep, cadence: UInt16, instantaneous: Instantaneous, dt: Double) -> IntegratorResult
    }

    /// Approximates the console's integrators. NOT byte-faithful. Measured over five captured
    /// pieces: distance reads 2-11 % LOW (the console's distance outruns the integral of its own
    /// speed field), kcal and elapsed within 1. Locked by TierMIntegratorTests.
    public final class ModelIntegrator: EchoIntegrator {
        private var meters = 0.0
        private var kcal = 0.0
        private var seconds = 0.0
        private var cadenceSum = 0.0
        private var powerSum = 0.0
        private var samples = 0.0

        public init() {}

        public func reset() {
            meters = 0; kcal = 0; seconds = 0; cadenceSum = 0; powerSum = 0; samples = 0
        }

        public func step(_ step: IntegratorStep, cadence: UInt16, instantaneous: Instantaneous, dt: Double) -> IntegratorResult {
            switch step {
            case .running:
                meters += Double(instantaneous.speed) / 100 / 3.6 * dt
                kcal += Double(instantaneous.energyPerHour) / 3600 * dt
                seconds += dt
                sample(cadence: cadence, power: Double(instantaneous.power))
            case .coasting:
                seconds += dt
                sample(cadence: cadence, power: 0)
            case .pauseSnapshot, .endSnapshot:
                break
            }
            let end: Instantaneous? = step == .endSnapshot ? VirtualEchoBike.instantaneous(forCadence: cadence) : nil
            return IntegratorResult(integrators: current, endInstantaneous: end)
        }

        private func sample(cadence: UInt16, power: Double) {
            cadenceSum += Double(cadence)
            powerSum += power
            samples += 1
        }

        private var current: Integrators {
            Integrators(totalDistance: UInt32(meters.rounded(.down)),
                        totalEnergy: UInt16(clamping: Int(kcal.rounded(.down))),
                        elapsedTime: UInt16(clamping: Int(seconds.rounded(.down))),
                        averageSpeed: seconds > 0 ? UInt16(clamping: Int((meters / seconds * 3.6 * 100).rounded())) : 0,
                        averageCadence: samples > 0 ? UInt16(clamping: Int((cadenceSum / samples).rounded())) : 0,
                        averagePower: samples > 0 ? Int16(clamping: Int((powerSum / samples).rounded())) : 0)
        }
    }

    // MARK: - Inputs

    /// The athlete at one frame: cadence in 0.5 rpm (the console reads the fan, so it keeps
    /// decaying after the legs stop), whether the legs are driving it, and the bpm the console
    /// holds from a paired strap (0 with none).
    public struct Rider: Equatable {
        public var cadence: UInt16
        public var pedalling: Bool
        public var heartRate: UInt8
        public init(cadence: UInt16 = 0, pedalling: Bool = false, heartRate: UInt8 = 0) {
            self.cadence = cadence
            self.pedalling = pedalling
            self.heartRate = heartRate
        }
    }

    /// One heart-rate packet from a strap paired to the console: its bpm and the RR intervals
    /// (1/1024 s) received since the last packet.
    public struct StrapPacket: Equatable {
        public var bpm: UInt8
        public var rr: [UInt16]
        public init(bpm: UInt8, rr: [UInt16]) {
            self.bpm = bpm
            self.rr = rr
        }
    }

    public enum Button {
        case quickStart
        case end
        case leaveToConnect
    }

    public enum Target: Equatable {
        case energy(UInt16)       // kcal (captured)
        case distance(UInt32)     // m (FTMS spec only)
        case time(UInt16)         // s (captured: R2 220313, 2ADA 0e1e00)
    }

    public enum ResumeStatusPolicy {
        case always
        case never
        /// REFUTED by R1 (215909 L30): a start with no target write still sent 04.
        case onlyWithTarget
        /// Separates all five captured starts: no 04 when a strap has fed the console on this
        /// link (W1, W2: a 20-RR backlog packet), 04 otherwise (S3, R1, R2: 2A37 = 00 00 only).
        case unlessStrapPaired
    }

    public enum Screen: Equatable {
        case connect
        case workout
        case frozenEnd
        case exited
    }

    public enum EndCause: Equatable {
        case target
        case controlPointStop
        case consoleButton
    }

    public enum Phase: Equatable {
        case idle
        case openPaused
        case running
        case coasting(ticks: Int)
        case autoPaused
        case ended(EndCause)
    }

    /// A notification the console sends on its own schedule (see `Config.subscribeBurst`).
    public struct ScheduledNotification: Equatable {
        public var characteristic: String
        public var bytes: [UInt8]
        public var secondsAfterSubscribe: Double
        public init(characteristic: String, bytes: [UInt8], secondsAfterSubscribe: Double) {
            self.characteristic = characteristic
            self.bytes = bytes
            self.secondsAfterSubscribe = secondsAfterSubscribe
        }
    }

    // MARK: - Config (every knob names its evidence)

    public struct Config {
        /// The advertised name. NEVER key on it: the console's name changed with a firmware update.
        public var name = "Virtual Echo Bike"
        public var serialNumber = "000000000"
        public var firmwareRevision = "30.1.61"
        public var hardwareRevision = "1.3.3"
        public var batteryLevel: UInt8 = 100

        /// Advertising: on the Connect screen (scan 192814; connect timeout 194630) and, after
        /// a stop, on the frozen-end screen (scan 213113 after a double stop, n=1). Those three
        /// are gitignored captures, not repo fixtures; no bytes are taken from them.
        public var advertisesFromFrozenEnd = true

        /// HYPOTHESIS, n=3 vs 2: 2ADA 04 on the first pedal after a Control Point start. S3,
        /// R1 and R2, with 2A37 = 00 00 only, sent it (S3 L40, R1 L30, R2 L32); W1 and W2, each
        /// with a 20-RR backlog packet from a strap on the console, did not. The inherited-target
        /// hole is open: R1 may have carried a target set on the console itself. A console Quick
        /// Start or a pedal-open always sends it (4/4).
        public var resumeStatusAfterCPStart: ResumeStatusPolicy = .unlessStrapPaired

        /// HYPOTHESIS n=1 each: 2ADA 0A only when the energy target CHANGES. S2 set 10 kcal from
        /// none and got 0a0a00 (S2 L20); S3 set the same 10 kcal and got no 0A.
        public var targetStatusOnlyOnChange = true

        /// End the piece when the integrated energy reaches an energy target (S3 L106-L109) or the
        /// elapsed time reaches a time target (R2 L77-L80).
        public var honoursTargets = true

        /// Frames of coasting before the console auto-pauses (RIDE L75-L84 then 0202, n=1).
        /// nil never auto-pauses.
        public var autoPauseAfterCoastTicks: Int? = 7

        /// Frames still notified after the console's END button (RIDE L210-L213).
        public var framesAfterButtonEnd = 3

        /// Cache the first frame computed after the 2AD2 subscriber left and notify it on the
        /// next subscribe (4/4: RIDE L5, H2 L5, W2 L9, H1 L5). UNEXPLAINED: when the console
        /// clears it (S4 got none).
        public var staleReplay = true

        /// RR intervals carried by the first 2A37 packet after subscribing (H1 L12, H2 L14,
        /// W1 L17, W2 L25: 20 each).
        public var rrBacklogCap = 20

        // Scenario state carried in from an earlier connection.
        /// A target the console still holds (S3 inherited S2's 10 kcal).
        public var initialTarget: Target?
        /// The undelivered frame a previous subscriber left behind (see `staleReplay`).
        public var undeliveredFrame: IndoorBikeData?
        /// UNEXPLAINED (2AD3 0001 on subscribe 6/10, 2ADA 0201 4/10, landing 0.1-2.2 s after the
        /// subscription, once before and once after the Request Control response): bytes to
        /// notify once, a set time after the given characteristic is subscribed.
        public var subscribeBurst: [ScheduledNotification] = []
        /// UNEXPLAINED (RIDE L23 carried the earlier piece's totals; H2 L23 was zeros): totals
        /// the next session-open frame carries.
        public var openFrameIntegrators: Integrators?

        /// Seconds between the two signals of an END, 2AD3 0001 and then 2ADA 0201. Captured: 0.001 to
        /// 0.60 s (W1 0.600, R2 0.224, S3 0.149). 0 sends them together. Needs `advance(to:)` between frames.
        public var secondEndSignalDelay = 0.0
        /// NEVER SEEN, faults for testing a client: the console answers a stop with success and does
        /// nothing; or ends the session only this many seconds later; or opens the next session with
        /// the old session's numbers instead of 0.
        public var ignoresStop = false
        public var stopLandsAfter: Double?
        public var keepsNumbersAcrossSessions = false

        public init() {}
    }

    // MARK: - State

    public private(set) var config: Config
    public private(set) var screen: Screen = .connect
    public private(set) var phase: Phase = .idle
    public private(set) var target: Target?
    public private(set) var isConnected = false
    public private(set) var subscribed: Set<String> = []

    private let integrator: EchoIntegrator
    private let emitter: (String, [UInt8]) -> Void
    private var controlGranted = false
    private var openedViaControlPoint = false
    private var targetAtOpen: Target?
    private var strapSeenThisLink = false
    private var firstRunningFrame = false
    private var stopPending = false
    private var endSnapshotPending = false
    private var buttonEndFramesLeft = 0
    private var basis = IndoorBikeData()      // the frame the next tick builds on
    private var heldInstantaneous = Instantaneous.zero
    private var lastTick: Double?
    private var lastRider = Rider()
    private var undelivered: IndoorBikeData?
    private var rrHistory: [UInt16] = []
    private var heartRateFresh = true         // next 2A37 is the first since subscribe
    private var trainingStatus: UInt8 = 0x01  // Idle
    private var now = 0.0
    private var scheduled: [(due: Double, char: String, bytes: [UInt8])] = []

    public init(config: Config = Config(),
                integrator: EchoIntegrator = ModelIntegrator(),
                emit: @escaping (String, [UInt8]) -> Void) {
        self.config = config
        self.integrator = integrator
        self.emitter = emit
        self.target = config.initialTarget
        self.undelivered = config.undeliveredFrame
    }

    /// The console advertises only from its Connect screen, and from a frozen-end screen.
    public var isAdvertising: Bool {
        screen == .connect || (screen == .frozenEnd && config.advertisesFromFrozenEnd)
    }

    // MARK: - Link

    public func connect() {
        isConnected = true
        strapSeenThisLink = false
    }

    /// The link drops; the console keeps running its piece.
    public func disconnect() {
        isConnected = false
        subscribed.removeAll()
        controlGranted = false
    }

    /// Moves the host clock forward, delivering any notification that falls due.
    public func advance(to t: Double) {
        now = max(now, t)
        while let i = scheduled.indices.min(by: { scheduled[$0].due < scheduled[$1].due }), scheduled[i].due <= now {
            let n = scheduled.remove(at: i)
            emit(n.char, n.bytes)
        }
    }

    public func subscribe(_ uuid: String) {
        subscribed.insert(uuid)
        if uuid == UUIDs.indoorBikeData, config.staleReplay, let frame = undelivered {
            undelivered = nil
            emit(uuid, frame.encoded())
        }
        if uuid == UUIDs.heartRateMeasurement { heartRateFresh = true }
        for n in config.subscribeBurst where n.characteristic == uuid {
            scheduled.append((now + n.secondsAfterSubscribe, n.characteristic, n.bytes))
        }
        config.subscribeBurst.removeAll { $0.characteristic == uuid }
    }

    public func unsubscribe(_ uuid: String) {
        subscribed.remove(uuid)
    }

    public func read(_ uuid: String) -> [UInt8]? {
        switch uuid {
        case UUIDs.machineFeature: return Self.machineFeatureBytes
        case UUIDs.trainingStatus: return [0x00, trainingStatus]
        case UUIDs.batteryLevel: return [config.batteryLevel]
        case UUIDs.bodySensorLocation: return [0x01]
        case UUIDs.manufacturerName: return Array("ROGUE".utf8)
        case UUIDs.modelNumber: return Array("IP0500".utf8)
        case UUIDs.serialNumber: return Array(config.serialNumber.utf8)
        case UUIDs.hardwareRevision: return Array(config.hardwareRevision.utf8)
        case UUIDs.firmwareRevision, UUIDs.softwareRevision: return Array(config.firmwareRevision.utf8)
        default: return nil
        }
    }

    // MARK: - Control Point (2AD9)

    public func write(_ uuid: String, _ bytes: [UInt8]) {
        guard uuid == UUIDs.controlPoint, let op = bytes.first else { return }
        func respond(_ result: UInt8) { emit(UUIDs.controlPoint, [0x80, op, result]) }
        if op == 0x00 {
            controlGranted = true
            respond(0x01)
            return
        }
        guard controlGranted else { respond(0x05); return }              // spec only
        switch op {
        case 0x07:
            respond(0x01)
            startFromControlPoint()
        case 0x08:
            guard bytes.count == 2, bytes[1] == 0x01 || bytes[1] == 0x02 else { respond(0x03); return }
            respond(0x01)
            stopFromControlPoint()
        case 0x09:
            guard bytes.count == 3 else { respond(0x03); return }
            setTarget(.energy(UInt16(bytes[1]) | UInt16(bytes[2]) << 8), status: 0x0A, value: Array(bytes[1...2]))
            respond(0x01)
            flushTargetStatus()
        case 0x0C:                                                        // spec only
            guard bytes.count == 4 else { respond(0x03); return }
            let m = UInt32(bytes[1]) | UInt32(bytes[2]) << 8 | UInt32(bytes[3]) << 16
            setTarget(.distance(m), status: 0x0D, value: Array(bytes[1...3]))
            respond(0x01)
            flushTargetStatus()
        case 0x0D:                                                        // captured: R2 800d01
            guard bytes.count == 3 else { respond(0x03); return }
            setTarget(.time(UInt16(bytes[1]) | UInt16(bytes[2]) << 8), status: 0x0E, value: Array(bytes[1...2]))
            respond(0x01)
            flushTargetStatus()
        default:
            respond(0x02)                                                 // spec only
        }
    }

    private var pendingTargetStatus: [UInt8]?

    private func setTarget(_ new: Target, status: UInt8, value: [UInt8]) {
        let changed = new != target
        target = new
        if changed || !config.targetStatusOnlyOnChange { pendingTargetStatus = [status] + value }
    }

    private func flushTargetStatus() {
        if let s = pendingTargetStatus { emit(UUIDs.machineStatus, s) }
        pendingTargetStatus = nil
    }

    private func startFromControlPoint() {
        switch phase {
        case .idle, .ended:
            openSession(viaControlPoint: true)
        default:
            break                                                         // measured 2026-12-22: an open session goes on counting
        }
    }

    private var stopDueAt: Double?

    private func stopFromControlPoint() {
        if config.ignoresStop { return }
        if let wait = config.stopLandsAfter { stopDueAt = now + wait; return }
        landStop()
    }

    private func landStop() {
        switch phase {
        case .running, .coasting:
            stopPending = true                                            // lands at the next frame (W1 L74, W2 L44)
        case .openPaused, .autoPaused:
            endSession(.controlPointStop)                                 // S4 L29-L30
        case .idle, .ended:
            break                                                         // W2 L54: success, no status
        }
    }

    // MARK: - Console buttons

    public func press(_ button: Button) {
        switch button {
        case .quickStart:
            if case .idle = phase { openSession(viaControlPoint: false) }
            else if case .ended = phase { openSession(viaControlPoint: false) }
        case .end:
            switch phase {
            case .openPaused, .running, .coasting, .autoPaused:
                endSession(.consoleButton)
                screen = .exited
                buttonEndFramesLeft = config.framesAfterButtonEnd
            case .idle, .ended:
                break
            }
        case .leaveToConnect:
            screen = .connect
            phase = .idle
            setTrainingStatus(0x01, notify: false)
        }
    }

    // MARK: - Frames

    /// One console frame instant. The bike decides whether to notify a 2AD2 frame and what
    /// state rows precede it.
    public func frameTick(at t: Double, rider: Rider) {
        advance(to: t)
        if let due = stopDueAt, t >= due { stopDueAt = nil; landStop() }
        let dt = lastTick.map { t - $0 } ?? 1.0
        lastTick = t
        lastRider = rider
        var frame: IndoorBikeData?

        switch phase {
        case .idle:
            // Pedalling with a client connected opens a session with no button (H1 L18-L22).
            if screen == .connect, isConnected, rider.pedalling, rider.cadence > 0 {
                openSession(viaControlPoint: false, pedalOpen: rider)
            }
        case .openPaused:
            if rider.pedalling, rider.cadence > 0 {
                if shouldSendResume { emit(UUIDs.machineStatus, [0x04]) }
                phase = .running
                frame = runningFrame(rider, dt: dt)
            } else {
                frame = live(basis, rider)
            }
        case .running:
            if stopPending {
                stopPending = false
                frame = runningFrame(rider, dt: dt)
                if case .ended = phase {} else {
                    deliver(frame)
                    frame = nil
                    endSession(.controlPointStop)
                    endSnapshotPending = true
                }
            } else if rider.pedalling {
                frame = runningFrame(rider, dt: dt)
            } else {
                phase = .coasting(ticks: 1)
                frame = coastingFrame(rider, dt: dt)
            }
        case .coasting(let ticks):
            if stopPending {
                stopPending = false
                frame = coastingFrame(rider, dt: dt)
                deliver(frame)
                frame = nil
                endSession(.controlPointStop)
                endSnapshotPending = true
            } else if rider.pedalling {                                   // unmeasured
                phase = .running
                frame = runningFrame(rider, dt: dt)
            } else if let limit = config.autoPauseAfterCoastTicks, ticks >= limit {
                emit(UUIDs.machineStatus, [0x02, 0x02])
                let r = integrator.step(.pauseSnapshot, cadence: rider.cadence, instantaneous: .zero, dt: dt)
                basis.integrators = r.integrators
                basis.instantaneous = .zero
                phase = .autoPaused
                frame = live(basis, rider)
            } else {
                phase = .coasting(ticks: ticks + 1)
                frame = coastingFrame(rider, dt: dt)
            }
        case .autoPaused:
            if rider.pedalling, rider.cadence > 0 {                       // unmeasured
                emit(UUIDs.machineStatus, [0x04])
                phase = .running
                frame = runningFrame(rider, dt: dt)
            } else {
                frame = live(basis, rider)
            }
        case .ended(let cause):
            if endSnapshotPending {
                endSnapshotPending = false
                let table = Self.instantaneous(forCadence: rider.cadence)
                let r = integrator.step(.endSnapshot, cadence: rider.cadence, instantaneous: table, dt: dt)
                basis.integrators = r.integrators
                basis.instantaneous = r.endInstantaneous ?? table
            }
            if cause == .consoleButton {
                if buttonEndFramesLeft > 0 {
                    buttonEndFramesLeft -= 1
                    frame = live(basis, rider)
                }
            } else {
                frame = live(basis, rider)
            }
        }
        deliver(frame)
    }

    /// One heart-rate packet instant. nil = no strap paired to the console (00 00).
    public func strapTick(_ packet: StrapPacket?) {
        guard let packet else {
            if subscribed.contains(UUIDs.heartRateMeasurement) {
                emit(UUIDs.heartRateMeasurement, [0x00, 0x00])
                heartRateFresh = false
            }
            return
        }
        strapSeenThisLink = true
        rrHistory.append(contentsOf: packet.rr)
        if rrHistory.count > 64 { rrHistory.removeFirst(rrHistory.count - 64) }
        guard subscribed.contains(UUIDs.heartRateMeasurement) else { return }
        let rr: [UInt16]
        if heartRateFresh {
            rr = Array(rrHistory.suffix(config.rrBacklogCap))
        } else {
            rr = Array(packet.rr.suffix(1))
        }
        heartRateFresh = false
        var bytes: [UInt8] = [0x10, packet.bpm]
        for v in rr { bytes.append(UInt8(v & 0xFF)); bytes.append(UInt8(v >> 8)) }
        emit(UUIDs.heartRateMeasurement, bytes)
    }

    // MARK: - Session machinery

    private var shouldSendResume: Bool {
        guard openedViaControlPoint else { return true }
        switch config.resumeStatusAfterCPStart {
        case .always: return true
        case .never: return false
        case .onlyWithTarget: return targetAtOpen != nil
        case .unlessStrapPaired: return !strapSeenThisLink
        }
    }

    private func openSession(viaControlPoint: Bool, pedalOpen: Rider? = nil) {
        let kept = config.keepsNumbersAcrossSessions ? basis.integrators : nil
        if kept == nil { integrator.reset() }
        openedViaControlPoint = viaControlPoint
        targetAtOpen = target
        stopPending = false
        endSnapshotPending = false
        screen = .workout
        firstRunningFrame = true
        basis = IndoorBikeData()
        heldInstantaneous = .zero
        var open = IndoorBikeData()
        if let carried = config.openFrameIntegrators {
            open.integrators = carried
            config.openFrameIntegrators = nil
        }
        if let kept { open.integrators = kept; basis.integrators = kept }
        open = withRemainingTime(open)
        if let rider = pedalOpen {
            // The pedal-open frame carries the live cadence and bpm and precedes 000d (H1 L18).
            open.instantaneousCadence = rider.cadence
            open.heartRate = rider.heartRate
            deliver(open)
            setTrainingStatus(0x0D, notify: true)
            emit(UUIDs.machineStatus, [0x02, 0x02])
            emit(UUIDs.machineStatus, [0x04])
            phase = .running
        } else {
            setTrainingStatus(0x0D, notify: true)
            deliver(open)
            emit(UUIDs.machineStatus, [0x02, 0x02])
            phase = .openPaused
        }
    }

    private func endSession(_ cause: EndCause) {
        setTrainingStatus(0x01, notify: true)
        if config.secondEndSignalDelay > 0 {
            scheduled.append((now + config.secondEndSignalDelay, UUIDs.machineStatus, [0x02, 0x01]))
        } else {
            emit(UUIDs.machineStatus, [0x02, 0x01])
        }
        phase = .ended(cause)
        if cause != .consoleButton { screen = .frozenEnd }
        if cause == .target { target = nil }                              // unmeasured: the target is spent
    }

    private func runningFrame(_ rider: Rider, dt: Double) -> IndoorBikeData {
        // The first running frame reads zero speed/power/kcal-h below 5 rpm (QS L68, H2 L27:
        // cadence 8 -> 0/0/0; the same cadence a frame later reads 240/4/12, H2 L29). n=2.
        let inst = firstRunningFrame && rider.cadence < 10 ? .zero : Self.instantaneous(forCadence: rider.cadence)
        firstRunningFrame = false
        let r = integrator.step(.running, cadence: rider.cadence, instantaneous: inst, dt: dt)
        basis.integrators = r.integrators
        basis.instantaneous = inst
        heldInstantaneous = inst
        if config.honoursTargets, targetReached(r.integrators) {
            // The frame that carries the target value lands after 0001 + 0201 and becomes the
            // frozen snapshot (S3 L106-L109).
            endSession(.target)
            basis.instantaneous = r.endInstantaneous ?? inst
        }
        return live(basis, rider)
    }

    private func coastingFrame(_ rider: Rider, dt: Double) -> IndoorBikeData {
        let inst = Self.instantaneous(forCadence: rider.cadence)
        let r = integrator.step(.coasting, cadence: rider.cadence, instantaneous: inst, dt: dt)
        basis.integrators = r.integrators
        // Speed follows the decaying fan; power and kcal/h hold the last stroke (RIDE L75-L84).
        basis.instantaneous = Instantaneous(speed: inst.speed, power: heldInstantaneous.power,
                                            energyPerHour: heldInstantaneous.energyPerHour)
        return live(basis, rider)
    }

    private func targetReached(_ i: Integrators) -> Bool {
        switch target {
        case .energy(let kcal)?: return i.totalEnergy >= kcal
        case .distance(let m)?: return i.totalDistance >= m
        case .time(let s)?: return i.elapsedTime >= s
        case nil: return false
        }
    }

    /// A frame with the live cadence and bpm over the given basis. Paused and frozen frames
    /// keep cadence and heart rate live (W1 L78-L121).
    private func live(_ frame: IndoorBikeData, _ rider: Rider) -> IndoorBikeData {
        var f = withRemainingTime(frame)
        f.instantaneousCadence = rider.cadence
        f.heartRate = rider.heartRate
        return f
    }

    /// A session opened with a TIME target counts its remaining seconds in every frame,
    /// from the open frame (rem = target) to the end frame (rem 0) (R2 L28-L80).
    private func withRemainingTime(_ frame: IndoorBikeData) -> IndoorBikeData {
        var f = frame
        if case .time(let s)? = targetAtOpen {
            f.remainingTime = f.elapsedTime >= s ? 0 : s - f.elapsedTime
        } else {
            f.remainingTime = nil
        }
        return f
    }

    private func setTrainingStatus(_ status: UInt8, notify: Bool) {
        trainingStatus = status
        if notify { emit(UUIDs.trainingStatus, [0x00, status]) }
    }

    private func deliver(_ frame: IndoorBikeData?) {
        guard let frame else { return }
        if subscribed.contains(UUIDs.indoorBikeData) && isConnected {
            emitter(UUIDs.indoorBikeData, frame.encoded())
        } else if config.staleReplay, undelivered == nil {
            undelivered = frame
        }
    }

    private func emit(_ uuid: String, _ bytes: [UInt8]) {
        guard isConnected, subscribed.contains(uuid) || uuid == UUIDs.controlPoint else { return }
        emitter(uuid, bytes)
    }
}
