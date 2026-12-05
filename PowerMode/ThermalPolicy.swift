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
    private(set) var limits = safe
    private var coolSeconds: TimeInterval = 0
    private var fastCoolSeconds: TimeInterval = 0
    private var reductionHold: TimeInterval = 0
    private var reducedNearTarget = false
    private var previousTemperature: Double?

    mutating func update(temperature: Double?, age: TimeInterval, elapsed: TimeInterval = 1) -> Decision {
        guard let temperature = temperature, temperature.isFinite,
              (10...120).contains(temperature), age.isFinite, age >= 0, age <= 2,
              elapsed.isFinite, (0.1...2).contains(elapsed) else {
            coolSeconds = 0
            fastCoolSeconds = 0
            reductionHold = 0
            reducedNearTarget = false
            previousTemperature = nil
            limits = Self.safe
            return .sensorFailure(limits)
        }

        // Measurements on the target machine changed by over 5 °C between
        // consecutive sensor updates. Anticipate a continuing rise rather than
        // waiting for the measured temperature to reach the ceiling.
        let rise = max(0, temperature - (previousTemperature ?? temperature)) / elapsed
        let projected = temperature + 2 * rise
        previousTemperature = temperature
        let canRampFaster = temperature < 72 && rise <= 0.5 && limits.sustainedWatts < 18
        fastCoolSeconds = canRampFaster ? fastCoolSeconds + elapsed : 0
        reductionHold = max(0, reductionHold - elapsed)
        if temperature < 84 { reducedNearTarget = false }
        if temperature >= 87.5 || projected >= 88 {
            coolSeconds = 0
            reductionHold = 4
            reducedNearTarget = true
            limits = Self.safe
        } else if temperature >= 85 || projected >= 86.5 {
            coolSeconds = 0
            // Trim once on entry. Repeat if heat keeps building, but hold
            // power if temperature settles or falls within the target band.
            let needsReduction = !reducedNearTarget || temperature >= 86 || projected >= 86.5
            if temperature >= 86.5 || projected >= 87 || (reductionHold == 0 && needsReduction) {
                reductionHold = 4
                reducedNearTarget = true
                let sustained = max(8, limits.sustainedWatts - 1)
                limits = Limits(sustainedWatts: sustained,
                                burstWatts: max(12, sustained, limits.burstWatts - 2), turbo: limits.turbo)
            }
        } else if temperature < 82 && projected < 84 {
            coolSeconds += elapsed
            let fastStep = fastCoolSeconds >= 3
            if fastStep || coolSeconds >= 5 {
                coolSeconds = 0
                fastCoolSeconds = 0
                let step = fastStep ? min(2, 18 - limits.sustainedWatts) : 1
                let sustained = min(35, limits.sustainedWatts + step)
                limits = Limits(sustainedWatts: sustained,
                                burstWatts: min(45, max(sustained, limits.burstWatts + step)), turbo: true)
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
