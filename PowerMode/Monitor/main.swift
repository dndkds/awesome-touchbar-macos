import Foundation

guard CommandLine.arguments.count == 2,
      let samples = Int(CommandLine.arguments[1]), (1...3600).contains(samples) else {
    fputs("Usage: thermal-monitor <samples: 1..3600>\n", stderr)
    exit(64)
}

var policy = ThermalPolicy()
var previous = ProcessInfo.processInfo.systemUptime - 1
print("uptime,temperature,sustained_w,burst_w,turbo,status")
fflush(stdout)
for index in 0..<samples {
    let start = ProcessInfo.processInfo.systemUptime
    var temperature = 0.0
    let valid = ATBReadThermalCPUTemp(&temperature)
    let now = ProcessInfo.processInfo.systemUptime
    let decision = policy.update(temperature: valid ? temperature : nil,
                                 age: now - start, elapsed: now - previous)
    previous = now
    let limits: ThermalPolicy.Limits
    let status: String
    switch decision {
    case .regulate(let value):
        limits = value
        status = "ok"
    case .sensorFailure(let value):
        limits = value
        status = "sensor_error"
    }
    let temperatureText = valid ? String(format: "%.2f", temperature) : ""
    print(String(format: "%.3f", now) + ",\(temperatureText),\(limits.sustainedWatts),\(limits.burstWatts),\(limits.turbo ? 1 : 0),\(status)")
    fflush(stdout)
    if index + 1 < samples {
        Thread.sleep(forTimeInterval: max(0, 1 - (ProcessInfo.processInfo.systemUptime - start)))
    }
}
