import Foundation
import Darwin
import OSLog

private let thermalLogger = Logger(subsystem: "com.arthur.AwesomeTouchBar.PowerMode", category: "thermal-controller")

private let base = "/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode"
#if THERMAL_TESTING
private let stateDirectory = ProcessInfo.processInfo.environment["ATB_TEST_STATE"] ?? ""
private let helper = ProcessInfo.processInfo.environment["ATB_TEST_HELPER"] ?? ""
#else
private let stateDirectory = base + "/state"
private let helper = base + "/current/apply_mode.sh"
#endif
private let active = stateDirectory + "/thermal.active"
private let controllerHeartbeat = stateDirectory + "/thermal.controller"
private let watchdogHeartbeat = stateDirectory + "/thermal.watchdog"

private func heartbeat(_ path: String) -> Bool {
    do {
        try Data("\(getpid())\n".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        return true
    } catch {
        fputs("thermal: cannot write heartbeat: \(error)\n", stderr)
        return false
    }
}

private func alive(_ path: String) -> Bool {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
          let modified = attributes[.modificationDate] as? Date,
          let text = try? String(contentsOfFile: path, encoding: .utf8),
          let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else { return false }
    let age = Date().timeIntervalSince(modified)
    guard age >= 0, age < 4 else { return false }
    return kill(pid, 0) == 0 || errno == EPERM
}

private enum HelperResult { case success, busy, failure }

private func invoke(_ arguments: [String]) -> HelperResult {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: helper)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = FileHandle.standardError
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch {
        fputs("thermal: cannot start helper: \(error)\n", stderr)
        thermalLogger.error("Cannot start helper operation \(arguments.first ?? "unknown", privacy: .public): \(String(describing: error), privacy: .public)")
        return .failure
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 3.0
    while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    if process.isRunning {
        fputs("thermal: helper timed out\n", stderr)
        thermalLogger.error("Helper operation \(arguments.first ?? "unknown", privacy: .public) exceeded its deadline")
        // Let the shell retain its lock until its child exits. Killing the
        // shell could leave an in-flight hardware write racing the watchdog.
        process.terminate()
        process.waitUntilExit()
        return .failure
    }
    process.waitUntilExit()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    let response = String(decoding: data, as: UTF8.self)
    if process.terminationReason == .exit && process.terminationStatus == 0 { return .success }
    if response.hasPrefix("ATB_POWER_MODE\tbusy\t") { return .busy }
    thermalLogger.error("Helper operation \(arguments.first ?? "unknown", privacy: .public) failed with status \(process.terminationStatus, privacy: .public): \(response.trimmingCharacters(in: .whitespacesAndNewlines), privacy: .public)")
    return .failure
}

private func failsafe(_ session: String, reason: String) {
    thermalLogger.error("Requesting safe limits for session \(session, privacy: .public): \(reason, privacy: .public)")
    if case .failure = invoke(["thermal-failsafe", session]) {
        fputs("thermal: failsafe request failed\n", stderr)
        thermalLogger.critical("Safe-limit operation failed for session \(session, privacy: .public)")
    }
}

private func readTemperature() -> Double? {
    #if THERMAL_TESTING
    guard let path = ProcessInfo.processInfo.environment["ATB_TEST_SENSOR"],
          let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
    #else
    var value = 0.0
    return ATBReadThermalCPUTemp(&value) ? value : nil
    #endif
}

// macOS can cap the CPU below the package power limit. This read-only hint
// lets the policy reduce power before the cap collapses frequency to a low
// fixed value. Failures are ignored; temperature control still protects.
private func readSpeedLimit() -> Int? {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    process.arguments = ["-g", "therm"]
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let deadline = ProcessInfo.processInfo.systemUptime + 0.5
    while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    if process.isRunning {
        process.terminate()
        process.waitUntilExit()
        return nil
    }
    process.waitUntilExit()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    let text = String(decoding: data, as: UTF8.self)
    for line in text.split(separator: "\n") where line.contains("CPU_Speed_Limit") {
        let digits = line.filter(\.isNumber)
        if let value = Int(digits), (1...100).contains(value) { return value }
    }
    return nil
}

guard CommandLine.arguments.count == 2,
      ["controller", "watchdog"].contains(CommandLine.arguments[1]),
      !stateDirectory.isEmpty, !helper.isEmpty else {
    fputs("Usage: thermal-controller controller|watchdog\n", stderr)
    exit(64)
}
#if !THERMAL_TESTING
guard geteuid() == 0 else { fputs("thermal: root required\n", stderr); exit(77) }
#endif

let isController = CommandLine.arguments[1] == "controller"
let ownHeartbeat = isController ? controllerHeartbeat : watchdogHeartbeat
let peerHeartbeat = isController ? watchdogHeartbeat : controllerHeartbeat
var policy = ThermalPolicy()
var session = ""
var lastAppliedLimits: ThermalPolicy.Limits?
var previous = ProcessInfo.processInfo.systemUptime - 1
var speedLimit: Int?
var nextSpeedLimitRead: TimeInterval = 0

while true {
    let start = ProcessInfo.processInfo.systemUptime
    let activeExists = FileManager.default.fileExists(atPath: active)
    let contents = try? String(contentsOfFile: active, encoding: .utf8)
    let activeSession = (contents ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if activeExists && (contents == nil || activeSession.isEmpty ||
                        activeSession.range(of: "^[A-Za-z0-9._-]{1,80}$", options: .regularExpression) == nil) {
        thermalLogger.critical("Thermal session marker is unreadable or invalid")
        if case .failure = invoke(["thermal-recover"]) {
            fputs("thermal: cannot recover invalid session\n", stderr)
            thermalLogger.critical("Recovery of invalid session marker failed")
        }
        Thread.sleep(forTimeInterval: 1)
        continue
    }
    if activeSession.isEmpty {
        session = ""
        policy = ThermalPolicy()
        lastAppliedLimits = nil
        if !heartbeat(ownHeartbeat) { exit(1) }
    } else if !alive(peerHeartbeat) {
        failsafe(activeSession, reason: "peer heartbeat expired")
    } else if isController {
        if session != activeSession {
            policy = ThermalPolicy()
            lastAppliedLimits = nil
            previous = start - 1
            session = activeSession
        }
        let temperature = readTemperature()
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextSpeedLimitRead {
            speedLimit = readSpeedLimit()
            nextSpeedLimitRead = now + 2
        }
        let elapsed = now - previous
        if elapsed > 2 {
            thermalLogger.error("Controller loop overran its one-second period by \(String(format: "%.1f", elapsed), privacy: .public) s; clamping the policy tick")
        }
        let decision = policy.update(temperature: temperature, age: now - start,
                                     elapsed: min(elapsed, 2.0), speedLimit: speedLimit)
        previous = now
        switch decision {
        case .sensorFailure:
            fputs("thermal: sensor or timing failure\n", stderr)
            thermalLogger.error("Sensor read or controller timing failed; applying fallback")
            failsafe(activeSession, reason: "sensor or timing failure")
        case .regulate(let limits):
            if limits == lastAppliedLimits {
                if !heartbeat(ownHeartbeat) { failsafe(activeSession, reason: "cannot write heartbeat"); exit(1) }
            } else {
                switch invoke(["thermal", activeSession, "\(limits.sustainedWatts)", "\(limits.burstWatts)", limits.turbo ? "1" : "0"]) {
                case .success:
                    lastAppliedLimits = limits
                    thermalLogger.info("Applied thermal limits PL1=\(limits.sustainedWatts, privacy: .public) W, PL2=\(limits.burstWatts, privacy: .public) W, Turbo=\(limits.turbo, privacy: .public), OS speed limit=\(speedLimit.map(String.init) ?? "unknown", privacy: .public)")
                    if !heartbeat(ownHeartbeat) { failsafe(activeSession, reason: "cannot write heartbeat"); exit(1) }
                case .busy:
                    if !heartbeat(ownHeartbeat) { failsafe(activeSession, reason: "cannot write heartbeat after helper contention"); exit(1) }
                case .failure:
                    failsafe(activeSession, reason: "thermal helper operation failed")
                }
            }
        }
    } else if !heartbeat(ownHeartbeat) {
        failsafe(activeSession, reason: "cannot write watchdog heartbeat")
        exit(1)
    }
    Thread.sleep(forTimeInterval: max(0.01, 1 - (ProcessInfo.processInfo.systemUptime - start)))
}
