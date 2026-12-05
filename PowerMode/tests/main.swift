import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError(message) }
}

var policy = ThermalPolicy()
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
expect(policy.limits == .init(sustainedWatts: 34, burstWatts: 34, turbo: true), "gradual hot reduction")
_ = policy.update(temperature: 85, age: 0)
expect(policy.limits == .init(sustainedWatts: 34, burstWatts: 34, turbo: true), "wait for the previous reduction to take effect")
for _ in 0..<20 { _ = policy.update(temperature: 85.4, age: 0) }
expect(policy.limits == .init(sustainedWatts: 34, burstWatts: 34, turbo: true), "hold stable power near target")
_ = policy.update(temperature: 86, age: 0)
expect(policy.limits == .init(sustainedWatts: 33, burstWatts: 33, turbo: true), "reduce again above the band")
_ = policy.update(temperature: 86.5, age: 0)
expect(policy.limits == .init(sustainedWatts: 32, burstWatts: 32, turbo: true), "rising heat bypasses the hold")
_ = policy.update(temperature: 87.5, age: 0)
expect(policy.limits == ThermalPolicy.safe, "emergency reduction")
for _ in 0..<20 { _ = policy.update(temperature: 70, age: 0) }
_ = policy.update(temperature: 78, age: 0)
expect(policy.limits == ThermalPolicy.safe, "rapid rise must trigger emergency reduction")
for value in [Double.nan, .infinity, 0, 121] {
    expect(policy.update(temperature: value, age: 0) == .sensorFailure(ThermalPolicy.safe), "invalid sensor")
}
expect(policy.update(temperature: nil, age: 0) == .sensorFailure(ThermalPolicy.safe), "missing sensor")
expect(policy.update(temperature: 75, age: 3) == .sensorFailure(ThermalPolicy.safe), "stale sensor")
expect(policy.update(temperature: 75, age: 0, elapsed: 3) == .sensorFailure(ThermalPolicy.safe), "late controller tick")
expect(policy.update(temperature: 75, age: 0, elapsed: .nan) == .sensorFailure(ThermalPolicy.safe), "invalid tick time")
var fastPolicy = ThermalPolicy()
for _ in 0..<4 { _ = fastPolicy.update(temperature: 70, age: 0, elapsed: 0.25) }
expect(fastPolicy.limits == ThermalPolicy.safe, "frequent polls must not accelerate ramp")
for _ in 0..<2 { _ = fastPolicy.update(temperature: 70, age: 0) }
expect(fastPolicy.limits == .init(sustainedWatts: 10, burstWatts: 14, turbo: true), "faster ramp with three cool seconds")
for _ in 0..<12 { _ = fastPolicy.update(temperature: 70, age: 0) }
expect(fastPolicy.limits.sustainedWatts == 18, "faster ramp is capped at 18 watts")
for _ in 0..<3 { _ = fastPolicy.update(temperature: 70, age: 0) }
expect(fastPolicy.limits.sustainedWatts == 18, "ordinary ramp resumes above the fast cap")
var warmingPolicy = ThermalPolicy()
for temperature in [66.0, 67, 68] { _ = warmingPolicy.update(temperature: temperature, age: 0) }
expect(warmingPolicy.limits == ThermalPolicy.safe, "quickly rising temperature prevents the fast step")
for _ in 0..<30 { _ = fastPolicy.update(temperature: 74, age: 0) }
for temperature in [75.0, 76, 77, 78, 79, 80, 81, 82, 83, 84, 85] { _ = fastPolicy.update(temperature: temperature, age: 0) }
let firstReduction = fastPolicy.limits
for _ in 0..<5 { _ = fastPolicy.update(temperature: 83.8, age: 0) }
_ = fastPolicy.update(temperature: 84.5, age: 0)
_ = fastPolicy.update(temperature: 85, age: 0)
expect(fastPolicy.limits.sustainedWatts == firstReduction.sustainedWatts - 1, "another approach to the band rearms the trim")
print("ThermalPolicy scenarios passed")
