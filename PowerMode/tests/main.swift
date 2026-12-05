import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

var policy = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for _ in 0..<4 { _ = policy.update(temperature: 75, age: 0) }
expect(policy.limits == ThermalPolicy.safe, "increase must wait for five cool samples")
_ = policy.update(temperature: 75, age: 0)
expect(policy.limits == .init(sustainedWatts: 9, burstWatts: 13, turbo: true), "cool increase")
for _ in 0..<200 { _ = policy.update(temperature: 75, age: 0) }
expect(policy.limits == .init(sustainedWatts: 35, burstWatts: 45, turbo: true), "upper bounds")
for temperature in [76.0, 77, 78, 79, 80] { _ = policy.update(temperature: temperature, age: 0) }
expect(policy.limits == .init(sustainedWatts: 35, burstWatts: 35, turbo: true), "trim burst without losing sustained power")
for temperature in [81.0, 82, 83, 84] { _ = policy.update(temperature: temperature, age: 0) }
expect(policy.limits.sustainedWatts == 35, "hold sustained power below the working band")
_ = policy.update(temperature: 85, age: 0)
expect(policy.limits == .init(sustainedWatts: 34, burstWatts: 34, turbo: true), "projection trims before the measured band")
_ = policy.update(temperature: 85, age: 0)
expect(policy.limits == .init(sustainedWatts: 34, burstWatts: 34, turbo: true), "wait for the previous reduction to take effect")
for _ in 0..<20 { _ = policy.update(temperature: 85.4, age: 0) }
expect(policy.limits == .init(sustainedWatts: 34, burstWatts: 34, turbo: true), "hold stable power near target")
_ = policy.update(temperature: 86, age: 0)
expect(policy.limits == .init(sustainedWatts: 33, burstWatts: 33, turbo: true), "reduce again above the band")
for _ in 0..<4 { _ = policy.update(temperature: 86.5, age: 0) }
expect(policy.limits == .init(sustainedWatts: 32, burstWatts: 32, turbo: true), "repeat reduction after the hold")
_ = policy.update(temperature: 87.5, age: 0)
expect(policy.limits == ThermalPolicy.safe, "emergency reduction at the measured ceiling")
for _ in 0..<20 { _ = policy.update(temperature: 70, age: 0) }
_ = policy.update(temperature: 78, age: 0)
expect(policy.limits.sustainedWatts <= 15, "a single rapid sensor sample must not restore high power")
expect(policy.limits != ThermalPolicy.safe, "a single rapid sensor sample must not drop to the emergency floor")
for value in [Double.nan, .infinity, 0, 121] {
    expect(policy.update(temperature: value, age: 0) == .sensorFailure(ThermalPolicy.safe), "invalid sensor")
}
expect(policy.update(temperature: nil, age: 0) == .sensorFailure(ThermalPolicy.safe), "missing sensor")
expect(policy.update(temperature: 75, age: 3) == .sensorFailure(ThermalPolicy.safe), "stale sensor")
expect(policy.update(temperature: 75, age: 0, elapsed: 3) == .sensorFailure(ThermalPolicy.safe), "late controller tick")
expect(policy.update(temperature: 75, age: 0, elapsed: .nan) == .sensorFailure(ThermalPolicy.safe), "invalid tick time")
var fastPolicy = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for _ in 0..<4 { _ = fastPolicy.update(temperature: 70, age: 0, elapsed: 0.25) }
expect(fastPolicy.limits == ThermalPolicy.safe, "frequent polls must not accelerate ramp")
for _ in 0..<2 { _ = fastPolicy.update(temperature: 70, age: 0) }
expect(fastPolicy.limits == .init(sustainedWatts: 10, burstWatts: 14, turbo: true), "faster ramp with three cool seconds")
for _ in 0..<12 { _ = fastPolicy.update(temperature: 70, age: 0) }
expect(fastPolicy.limits.sustainedWatts == 18, "faster ramp is capped at 18 watts")
for _ in 0..<3 { _ = fastPolicy.update(temperature: 70, age: 0) }
expect(fastPolicy.limits.sustainedWatts == 18, "ordinary ramp resumes above the fast cap")
var warmingPolicy = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for temperature in [66.0, 67, 68] { _ = warmingPolicy.update(temperature: temperature, age: 0) }
expect(warmingPolicy.limits == ThermalPolicy.safe, "quickly rising temperature prevents the fast step")
for _ in 0..<30 { _ = fastPolicy.update(temperature: 74, age: 0) }
for temperature in [75.0, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85] { _ = fastPolicy.update(temperature: temperature, age: 0) }
let firstReduction = fastPolicy.limits
for _ in 0..<5 { _ = fastPolicy.update(temperature: 83.8, age: 0) }
_ = fastPolicy.update(temperature: 84.5, age: 0)
_ = fastPolicy.update(temperature: 85, age: 0)
_ = fastPolicy.update(temperature: 85.5, age: 0)
_ = fastPolicy.update(temperature: 86, age: 0)
expect(fastPolicy.limits.sustainedWatts == firstReduction.sustainedWatts - 1, "another approach to the band rearms the trim")

// One noisy core-sensor sample must shed heat without collapsing to 8 W.
var spikePolicy = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for _ in 0..<200 { _ = spikePolicy.update(temperature: 75, age: 0) }
for temperature in [76.0, 77, 78, 79, 80, 81, 82, 83.5] { _ = spikePolicy.update(temperature: temperature, age: 0) }
let beforeSpike = spikePolicy.limits
_ = spikePolicy.update(temperature: 86, age: 0)
expect(spikePolicy.limits.sustainedWatts == beforeSpike.sustainedWatts - 4, "spike takes a moderate step down")
expect(spikePolicy.limits.burstWatts == spikePolicy.limits.sustainedWatts, "spike trims burst headroom")
expect(spikePolicy.limits != ThermalPolicy.safe, "spike must not drop to the emergency floor")
_ = spikePolicy.update(temperature: 84, age: 0)
expect(spikePolicy.limits.sustainedWatts == beforeSpike.sustainedWatts - 4, "a cleared spike keeps the moderate limit")
expect(spikePolicy.limits != ThermalPolicy.safe, "a cleared spike must not restore emergency limits")

// A projection that stays above the ceiling for a second sample still falls back.
var projectedPolicy = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for _ in 0..<200 { _ = projectedPolicy.update(temperature: 75, age: 0) }
for temperature in [83.0, 84, 85] { _ = projectedPolicy.update(temperature: temperature, age: 0) }
_ = projectedPolicy.update(temperature: 86, age: 0)
expect(projectedPolicy.limits != ThermalPolicy.safe, "unconfirmed projection trims first")
_ = projectedPolicy.update(temperature: 87, age: 0)
expect(projectedPolicy.limits == ThermalPolicy.safe, "confirmed projection falls back")

// An actual ceiling reading falls back without waiting for confirmation.
var ceilingPolicy = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for _ in 0..<200 { _ = ceilingPolicy.update(temperature: 75, age: 0) }
_ = ceilingPolicy.update(temperature: 87.5, age: 0)
expect(ceilingPolicy.limits == ThermalPolicy.safe, "measured ceiling falls back immediately")

// A known OS speed limit tightens the proactive band before the governor reacts.
var preThrottlePolicy = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for _ in 0..<200 { _ = preThrottlePolicy.update(temperature: 75, age: 0, speedLimit: 100) }
for temperature in [76.0, 77, 78, 79, 80, 81] { _ = preThrottlePolicy.update(temperature: temperature, age: 0, speedLimit: 100) }
expect(preThrottlePolicy.limits.sustainedWatts == 34, "known OS limit trims at 81 C before the governor reacts")

// macOS speed-limit feedback reduces the package before the OS caps frequency.
var limitPolicy = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for _ in 0..<200 { _ = limitPolicy.update(temperature: 75, age: 0) }
expect(limitPolicy.limits.sustainedWatts == 35, "speed-limit test starts at full power")
_ = limitPolicy.update(temperature: 78, age: 0, speedLimit: 89)
expect(limitPolicy.limits == .init(sustainedWatts: 31, burstWatts: 31, turbo: true), "speed-limit drop trims the package")
_ = limitPolicy.update(temperature: 78, age: 0, speedLimit: 89)
expect(limitPolicy.limits.sustainedWatts == 31, "speed-limit trim waits for its cooldown")
for _ in 0..<9 { _ = limitPolicy.update(temperature: 78, age: 0, speedLimit: 89) }
expect(limitPolicy.limits.sustainedWatts == 27, "a persistent speed limit trims again after the cooldown")
for _ in 0..<30 { _ = limitPolicy.update(temperature: 78, age: 0, speedLimit: 100) }
expect(limitPolicy.limits.sustainedWatts > 27, "power ramps back after the speed limit recovers")
_ = limitPolicy.update(temperature: 87.5, age: 0, speedLimit: 30)
expect(limitPolicy.limits == ThermalPolicy.safe, "temperature ceiling still wins over a low speed limit")
var throttledStart = ThermalPolicy(sustainedCap: 35, burstCap: 45)
for _ in 0..<10 { _ = throttledStart.update(temperature: 70, age: 0, speedLimit: 80) }
expect(throttledStart.limits == ThermalPolicy.safe, "a low speed limit blocks the power ramp")
var cappedPolicy = ThermalPolicy()
for _ in 0..<400 { _ = cappedPolicy.update(temperature: 75, age: 0) }
expect(cappedPolicy.limits == .init(sustainedWatts: 22, burstWatts: 26, turbo: true), "default cap is 22/26 W")
for _ in 0..<40 { _ = cappedPolicy.update(temperature: 70, age: 0, elapsed: 0.25) }
expect(cappedPolicy.limits == .init(sustainedWatts: 22, burstWatts: 26, turbo: true), "frequent polls never exceed the cap")
print("ThermalPolicy scenarios passed")
