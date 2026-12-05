import Foundation

// Experimental policy: values must be calibrated on the target machine before use.
struct ThermalPolicy {
    struct Limits: Equatable {
        var sustainedWatts: Int
        var burstWatts: Int
        var turbo: Bool
    }

    enum Decision: Equatable {
        case regulate(Limits)
        case sensorFailure(Limits)
    }

    static let safe = Limits(sustainedWatts: 8, burstWatts: 12, turbo: false)
    private let sustainedCap: Int
    private let burstCap: Int
    private(set) var limits = safe
    private var coolSeconds: TimeInterval = 0
    private var fastCoolSeconds: TimeInterval = 0
    private var reductionHold: TimeInterval = 0
    private var reducedNearTarget = false
    private var previousTemperature: Double?
    private var projectedCeilingSeconds: TimeInterval = 0
    private var speedLimitCooldown: TimeInterval = 0

    init(sustainedCap: Int = 22, burstCap: Int = 26) {
        self.sustainedCap = max(8, sustainedCap)
        self.burstCap = max(self.sustainedCap, burstCap)
    }

    mutating func update(temperature: Double?, age: TimeInterval, elapsed: TimeInterval = 1,
                         speedLimit: Int? = nil) -> Decision {
        guard let temperature = temperature, temperature.isFinite,
              (10...120).contains(temperature), age.isFinite, age >= 0, age <= 2,
              elapsed.isFinite, (0.1...2).contains(elapsed) else {
            coolSeconds = 0
            fastCoolSeconds = 0
            reductionHold = 0
            reducedNearTarget = false
            previousTemperature = nil
            projectedCeilingSeconds = 0
            speedLimitCooldown = 0
            limits = Self.safe
            return .sensorFailure(limits)
        }
        let osSpeedLimit = speedLimit.flatMap { (1...100).contains($0) ? $0 : nil }

        // Measurements on the target machine changed by over 5 °C between
        // consecutive sensor updates. A single core sensor can also jump 2-3 °C
        // for one sample. Act on the projection immediately, but require a
        // second sample before giving up most of the power budget. A measured
        // value at or above the hard ceiling still falls back immediately.
        let rise = max(0, temperature - (previousTemperature ?? temperature)) / elapsed
        let projected = temperature + 2 * rise
        previousTemperature = temperature

        if temperature >= 87.5 {
            coolSeconds = 0
            fastCoolSeconds = 0
            reductionHold = 4
            reducedNearTarget = true
            projectedCeilingSeconds = 0
            limits = Self.safe
            return .regulate(limits)
        }
        if projected >= 88 {
            projectedCeilingSeconds += elapsed
            if projectedCeilingSeconds >= 1.5 {
                projectedCeilingSeconds = 0
                coolSeconds = 0
                fastCoolSeconds = 0
                reductionHold = 4
                reducedNearTarget = true
                limits = Self.safe
            } else {
                // Unconfirmed one-sample spike: shed heat now without dropping
                // the package to the emergency floor.
                coolSeconds = 0
                fastCoolSeconds = 0
                reductionHold = 4
                reducedNearTarget = true
                let sustained = limits.sustainedWatts > 12 ? limits.sustainedWatts - 4 : limits.sustainedWatts
                limits = Limits(sustainedWatts: sustained,
                                burstWatts: max(sustained, min(limits.burstWatts, sustained)),
                                turbo: limits.turbo)
            }
            return .regulate(limits)
        }
        projectedCeilingSeconds = 0

        // macOS can cap the CPU below the PL when the board or power delivery
        // gets hot. Catch the first few percent of that limit and reduce the
        // package before the OS drops to a low fixed speed.
        if let osSpeedLimit = osSpeedLimit {
            speedLimitCooldown = max(0, speedLimitCooldown - elapsed)
            if osSpeedLimit < 90 {
                coolSeconds = 0
                fastCoolSeconds = 0
                if speedLimitCooldown == 0 {
                    speedLimitCooldown = 8
                    if limits.sustainedWatts > 12 {
                        let drop = osSpeedLimit < 70 ? 6 : 4
                        let sustained = max(12, limits.sustainedWatts - drop)
                        limits = Limits(sustainedWatts: sustained,
                                        burstWatts: max(sustained, min(limits.burstWatts, sustained + 2)),
                                        turbo: limits.turbo)
                    }
                }
            }
        }
        // Reducing starts below 90%, but ramping waits for 95% so the policy
        // does not fight a marginal OS limit up and down every cycle.
        let speedLimited = osSpeedLimit.map { $0 < 95 } ?? false
        let preThrottle = osSpeedLimit.map { $0 >= 90 } ?? false

        // Stay below the temperature where macOS starts cutting its own CPU
        // speed limit. The 88 °C ceiling remains the emergency backstop.
        if preThrottle && temperature >= 81 && reductionHold == 0 {
            reductionHold = 6
            reducedNearTarget = true
            let sustained = limits.sustainedWatts > 15 ? limits.sustainedWatts - 1 : limits.sustainedWatts
            limits = Limits(sustainedWatts: sustained,
                            burstWatts: max(sustained, min(limits.burstWatts, sustained)),
                            turbo: limits.turbo)
        }

        let rampBelow = preThrottle ? 79.0 : 82.0
        let rampProjected = preThrottle ? 81.0 : 84.0
        let canRampFaster = temperature < 72 && rise <= 0.5 && limits.sustainedWatts < min(18, sustainedCap) && !speedLimited
        fastCoolSeconds = canRampFaster ? fastCoolSeconds + elapsed : 0
        reductionHold = max(0, reductionHold - elapsed)
        if temperature < 84 { reducedNearTarget = false }
        if temperature >= 86 || projected >= 87 {
            coolSeconds = 0
            // Trim once on entry. Repeat if heat keeps building, but hold
            // power if temperature settles inside the target band.
            let needsReduction = !reducedNearTarget || temperature >= 86.5 || projected >= 87
            if needsReduction && reductionHold == 0 {
                reductionHold = 4
                reducedNearTarget = true
                let sustained = limits.sustainedWatts > 15 ? limits.sustainedWatts - 1 : limits.sustainedWatts
                limits = Limits(sustainedWatts: sustained,
                                burstWatts: max(sustained, min(limits.burstWatts, sustained)),
                                turbo: limits.turbo)
            }
        } else if temperature < rampBelow && projected < rampProjected && !speedLimited {
            coolSeconds += elapsed
            let fastStep = fastCoolSeconds >= 3
            if fastStep || coolSeconds >= 5 {
                coolSeconds = 0
                fastCoolSeconds = 0
                let step = fastStep ? min(2, min(18, sustainedCap) - limits.sustainedWatts) : 1
                let sustained = min(sustainedCap, limits.sustainedWatts + step)
                limits = Limits(sustainedWatts: sustained,
                                burstWatts: min(burstCap, max(sustained, limits.burstWatts + step)), turbo: true)
            }
        } else {
            coolSeconds = 0
        }
        // A warm package can sustain power without extra burst headroom.
        // Apply this cap after the ramp so it holds on an increase tick too.
        if temperature >= 80 || projected >= 82 {
            limits.burstWatts = min(limits.burstWatts, max(12, limits.sustainedWatts))
        }
        return .regulate(limits)
    }
}
