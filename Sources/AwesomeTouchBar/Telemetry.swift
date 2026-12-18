import Foundation
import IOKit
import IOKit.ps

struct SystemTelemetry {
    var cpuPercent: Double = 0
    var cpuGHz: Double = 0
    var cpuTempC: Double = 0
    var ramUsedGB: Double = 0
    var ramTotalGB: Double = 0
    var ramPercent: Double = 0
    var fanRPM: Int = 0
    var batteryPercent: Int = 100
    var isCharging: Bool = false
    var isPluggedIn: Bool = false
    var netDownKBps: Double = 0
    var netUpKBps: Double = 0
    var diskFreeGB: Double = 0
    var diskUsedGB: Double = 0
    var diskTotalGB: Double = 0
    var powerWatts: Double = 0
    var swapUsedGB: Double = 0
    var swapTotalGB: Double = 0
    var compressedGB: Double = 0
    var cpuSpeedLimit: Int = 100
    var batteryTempC: Double = 0
    var coreLoad: [Double] = []
    var fanMode: Int = -1
    var fanTargetRpm: Double = 0
    var cpuPackageW: Double = 0
    var cpuGpuW: Double = 0
    var cpuLimitW: Double = 0
    var systemW: Double = 0
    var adapterW: Double = 0
    var batteryW: Double = 0
}

final class TelemetryMonitor {
    private var prevUser: UInt64 = 0
    private var prevSystem: UInt64 = 0
    private var prevIdle: UInt64 = 0
    private var prevNice: UInt64 = 0
    private var hasPrevCPU = false

    private var prevNetIn: UInt64 = 0
    private var prevNetOut: UInt64 = 0
    private var prevNetTime: Date?

    private let smc = SMCReader()

    private var cachedDiskTime: Date?
    private var cachedDisk: (freeGB: Double, usedGB: Double, totalGB: Double) = (0, 0, 0)
    private var cachedBatTime: Date?
    private var cachedBat: (percent: Int, charging: Bool, pluggedIn: Bool) = (100, false, false)
    private var cachedSlowTime: Date?
    private var cachedSlow: (speedLimit: Int, batteryTempC: Double) = (100, 0)
    private var prevTicks: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)] = []

    func sample() -> SystemTelemetry {
        var t = SystemTelemetry()
        t.cpuPercent = readCPUPercent()
        t.cpuGHz = readCPUGHz()
        t.cpuTempC = ATBReadCPUTemp()
        let ram = readRAM()
        t.ramUsedGB = ram.usedGB
        t.ramTotalGB = ram.totalGB
        t.ramPercent = ram.percent
        t.compressedGB = ram.compressedGB
        t.fanRPM = Int(ATBReadFanRPM())
        t.coreLoad = readCoreLoad()
        t.fanMode = Int(ATBReadFanMode())
        t.fanTargetRpm = ATBReadFanTargetRPM()
        // Шины питания SMC: PCPT/PCPG — пакет и встройка CPU, PSTR — вся система,
        // ACPW — потолок адаптера, батарея = B0AV * B0AP.
        t.cpuPackageW = max(0, ATBReadSMCValue("PCPT"))
        t.cpuGpuW = max(0, ATBReadSMCValue("PCPG"))
        t.cpuLimitW = max(0, ATBReadSMCValue("CPPL"))
        t.systemW = max(0, ATBReadSMCValue("PSTR"))
        let adapterMw = ATBReadSMCValue("ACPW")
        t.adapterW = adapterMw > 0 ? adapterMw / 1000.0 : 0
        let battVolts = ATBReadSMCValue("B0AV")
        let battAmps = ATBReadSMCValue("B0AP")
        if battVolts > 0 && battAmps >= 0 {
            t.batteryW = (battVolts / 1000.0) * battAmps
        }

        let now = Date()
        if let lastBat = cachedBatTime, now.timeIntervalSince(lastBat) < 5.0 {
            t.batteryPercent = cachedBat.percent
            t.isCharging = cachedBat.charging
            t.isPluggedIn = cachedBat.pluggedIn
        } else {
            let bat = readBattery()
            cachedBat = bat
            cachedBatTime = now
            t.batteryPercent = bat.percent
            t.isCharging = bat.charging
            t.isPluggedIn = bat.pluggedIn
        }

        let swap = readSwap()
        t.swapUsedGB = swap.usedGB
        t.swapTotalGB = swap.totalGB
        if let lastSlow = cachedSlowTime, now.timeIntervalSince(lastSlow) < 5.0 {
            t.cpuSpeedLimit = cachedSlow.speedLimit
            t.batteryTempC = cachedSlow.batteryTempC
        } else {
            cachedSlow = (readSpeedLimit(), ATBReadBatteryTemp())
            cachedSlowTime = now
            t.cpuSpeedLimit = cachedSlow.speedLimit
            t.batteryTempC = cachedSlow.batteryTempC
        }

        if let lastDisk = cachedDiskTime, now.timeIntervalSince(lastDisk) < 15.0 {
            t.diskFreeGB = cachedDisk.freeGB
            t.diskUsedGB = cachedDisk.usedGB
            t.diskTotalGB = cachedDisk.totalGB
        } else {
            let disk = readDiskGB()
            cachedDisk = disk
            cachedDiskTime = now
            t.diskFreeGB = disk.freeGB
            t.diskUsedGB = disk.usedGB
            t.diskTotalGB = disk.totalGB
        }

        t.powerWatts = readPowerWatts()
        return t
    }

    private func readCPUPercent() -> Double {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let err = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCPUInfo
        )
        guard err == KERN_SUCCESS, let info = cpuInfo else { return 0 }
        defer {
            let size = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        var user: UInt64 = 0
        var system: UInt64 = 0
        var idle: UInt64 = 0
        var nice: UInt64 = 0

        for i in 0..<Int(numCPUs) {
            let base = i * Int(CPU_STATE_MAX)
            user += UInt64(info[base + Int(CPU_STATE_USER)])
            system += UInt64(info[base + Int(CPU_STATE_SYSTEM)])
            idle += UInt64(info[base + Int(CPU_STATE_IDLE)])
            nice += UInt64(info[base + Int(CPU_STATE_NICE)])
        }

        defer {
            prevUser = user
            prevSystem = system
            prevIdle = idle
            prevNice = nice
            hasPrevCPU = true
        }

        guard hasPrevCPU else { return 0 }
        let dUser = user - prevUser
        let dSystem = system - prevSystem
        let dIdle = idle - prevIdle
        let dNice = nice - prevNice
        let total = dUser + dSystem + dIdle + dNice
        guard total > 0 else { return 0 }
        return Double(dUser + dSystem + dNice) / Double(total) * 100.0
    }

    private func readCPUGHz() -> Double {
        if let str = try? String(contentsOfFile: "/tmp/atb_cpu_ghz", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let ghz = Double(str), ghz > 0.1 {
            return ghz
        }
        var freq: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        if sysctlbyname("hw.cpufrequency", &freq, &size, nil, 0) == 0, freq > 0 {
            return Double(freq) / 1_000_000_000.0
        }
        return 0
    }

    private func readRAM() -> (usedGB: Double, totalGB: Double, percent: Double, compressedGB: Double) {
        let totalBytes = ProcessInfo.processInfo.physicalMemory
        let totalGB = Double(totalBytes) / 1_073_741_824.0

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return (0, totalGB, 0, 0)
        }

        let pageSize = UInt64(vm_kernel_page_size)
        let active = UInt64(stats.active_count) * pageSize
        let wired = UInt64(stats.wire_count) * pageSize
        let compressed = UInt64(stats.compressor_page_count) * pageSize
        let usedBytes = active + wired + compressed
        let usedGB = Double(usedBytes) / 1_073_741_824.0
        let percent = totalBytes > 0 ? (Double(usedBytes) / Double(totalBytes)) * 100.0 : 0
        let compressedGB = Double(compressed) / 1_073_741_824.0
        return (usedGB, totalGB, percent, compressedGB)
    }

    // Нагрузка по логическим CPU: host_processor_info отдаёт тики состояний,
    // проценты считаем как дельту между опросами.
    private func readCoreLoad() -> [Double] {
        var cpuCount = natural_t(0)
        var infoArray: processor_info_array_t?
        var infoCount = mach_msg_type_number_t(0)

        let result = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                         &cpuCount, &infoArray, &infoCount)
        guard result == KERN_SUCCESS, let info = infoArray else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.stride))
        }

        let count = Int(cpuCount)
        let states = 4 // CPU_STATE_USER, _SYSTEM, _IDLE, _NICE
        if prevTicks.count != count {
            prevTicks = Array(repeating: (0, 0, 0, 0), count: count)
        }

        var loads: [Double] = []
        loads.reserveCapacity(count)
        for i in 0..<count {
            let base = i * states
            let user = UInt32(bitPattern: info[base])
            let system = UInt32(bitPattern: info[base + 1])
            let idle = UInt32(bitPattern: info[base + 2])
            let nice = UInt32(bitPattern: info[base + 3])
            let prev = prevTicks[i]
            let busy = Double((user &- prev.user) + (system &- prev.system) + (nice &- prev.nice))
            let total = busy + Double(idle &- prev.idle)
            prevTicks[i] = (user, system, idle, nice)
            loads.append(total > 0 ? min(100.0, max(0.0, busy / total * 100.0)) : 0)
        }
        return loads
    }

    private struct XswUsage {
        var xsu_total: UInt64 = 0
        var xsu_used: UInt64 = 0
        var xsu_flags: UInt64 = 0
    }

    private func readSwap() -> (usedGB: Double, totalGB: Double) {
        var size = 0
        guard sysctlbyname("vm.swapusage", nil, &size, nil, 0) == 0,
              size >= MemoryLayout<XswUsage>.stride else { return (0, 0) }
        var usage = XswUsage()
        size = MemoryLayout<XswUsage>.stride
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return (0, 0) }
        let total = Double(usage.xsu_total) / 1_073_741_824.0
        let used = Double(usage.xsu_used) / 1_073_741_824.0
        return (used, total)
    }

    private func readSpeedLimit() -> Int {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["-g", "therm"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do { try task.run() } catch { return 100 }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return 100 }
        for line in text.split(separator: "\n") where line.contains("CPU_Speed_Limit") {
            let tail = line.split(separator: "=").last ?? ""
            if let value = Int(tail.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return max(0, min(100, value))
            }
        }
        return 100
    }

    private func readBattery() -> (percent: Int, charging: Bool, pluggedIn: Bool) {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return (100, false, false)
        }
        for source in sources {
            if let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] {
                let capacity = desc[kIOPSCurrentCapacityKey] as? Int ?? 100
                let isCharging = desc[kIOPSIsChargingKey] as? Bool ?? false
                let powerState = desc[kIOPSPowerSourceStateKey] as? String ?? ""
                let pluggedIn = (powerState == kIOPSACPowerValue)
                return (capacity, isCharging, pluggedIn)
            }
        }
        return (100, false, false)
    }

    private func readNetworkSpeed() -> (downKBps: Double, upKBps: Double) {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return (0, 0) }
        defer { freeifaddrs(ifaddr) }

        var totalIn: UInt64 = 0
        var totalOut: UInt64 = 0
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            if cur.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
               let namePtr = cur.pointee.ifa_name,
               let dataPtr = cur.pointee.ifa_data {
                let name = String(cString: namePtr)
                if name.hasPrefix("en") {
                    let data = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                    totalIn += UInt64(data.ifi_ibytes)
                    totalOut += UInt64(data.ifi_obytes)
                }
            }
            ptr = cur.pointee.ifa_next
        }

        let now = Date()
        defer {
            prevNetIn = totalIn
            prevNetOut = totalOut
            prevNetTime = now
        }

        guard let prevTime = prevNetTime else { return (0, 0) }
        let dt = now.timeIntervalSince(prevTime)
        guard dt > 0.05, totalIn >= prevNetIn, totalOut >= prevNetOut else { return (0, 0) }
        let down = Double(totalIn - prevNetIn) / 1024.0 / dt
        let up = Double(totalOut - prevNetOut) / 1024.0 / dt
        return (down, up)
    }

    private func readDiskGB() -> (freeGB: Double, usedGB: Double, totalGB: Double) {
        let url = URL(fileURLWithPath: "/")
        if let vals = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
           let total = vals.volumeTotalCapacity,
           let free = vals.volumeAvailableCapacityForImportantUsage {
            let totalGB = Double(total) / 1_000_000_000.0
            let freeGB = Double(free) / 1_000_000_000.0
            let usedGB = max(0, totalGB - freeGB)
            return (freeGB, usedGB, totalGB)
        }
        return (0, 0, 0)
    }

    private func readPowerWatts() -> Double {
        let smcWatts = ATBReadSystemPowerWatts()
        if smcWatts > 0.1 {
            return smcWatts
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return 0 }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any] else {
            return 0
        }
        let voltageMV = (dict["Voltage"] as? Double) ?? 0
        let ampMA = (dict["InstantAmperage"] as? Double) ?? 0
        return abs(voltageMV * ampMA) / 1_000_000.0
    }
}

// MARK: - AppleSMC Reader via IOKit

private final class SMCReader {
    private var conn: io_connect_t = 0

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        if service != 0 {
            IOServiceOpen(service, mach_task_self_, 0, &conn)
            IOObjectRelease(service)
        }
    }

    deinit {
        if conn != 0 {
            IOServiceClose(conn)
        }
    }

    func readCPUTemp() -> Double? {
        for key in ["TCXC", "TC0E", "TC0P", "TC0D", "TC0F"] {
            if let val = readFloatKey(key), val > 10 && val < 120 {
                return val
            }
        }
        return nil
    }

    func readFanRPM() -> Int? {
        if let f0 = readFloatKey("F0Ac") {
            return Int(f0.rounded())
        }
        return nil
    }

    private func fourCharCode(_ str: String) -> UInt32 {
        var result: UInt32 = 0
        for byte in str.utf8.prefix(4) {
            result = (result << 8) | UInt32(byte)
        }
        return result
    }

    private func readFloatKey(_ key: String) -> Double? {
        guard conn != 0 else { return nil }
        var input = SMCKeyData_t()
        var output = SMCKeyData_t()

        input.key = fourCharCode(key)
        input.data8 = 9 // kSMCGetKeyInfo

        var outputSize = MemoryLayout<SMCKeyData_t>.stride
        let kIOKitErr = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCKeyData_t>.stride, &output, &outputSize)
        guard kIOKitErr == KERN_SUCCESS else { return nil }

        let dataSize = output.keyInfo.dataSize
        let dataType = output.keyInfo.dataType

        input.keyInfo.dataSize = dataSize
        input.data8 = 5 // kSMCReadKey

        let readErr = IOConnectCallStructMethod(conn, 2, &input, MemoryLayout<SMCKeyData_t>.stride, &output, &outputSize)
        guard readErr == KERN_SUCCESS else { return nil }

        let bytes = withUnsafeBytes(of: output.bytes) { Array($0) }
        if dataType == fourCharCode("sp78"), dataSize >= 2 {
            let raw = (Int16(bytes[0]) << 8) | Int16(bytes[1])
            return Double(raw) / 256.0
        } else if dataType == fourCharCode("flt "), dataSize >= 4 {
            var f: Float = 0
            memcpy(&f, bytes, 4)
            return Double(f)
        } else if dataType == fourCharCode("fpe2"), dataSize >= 2 {
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(raw) / 4.0
        }
        return nil
    }
}

private struct SMCKeyData_vers_t {
    var major: UInt8 = 0
    var minor: UInt8 = 0
    var build: UInt8 = 0
    var reserved: UInt8 = 0
    var release: UInt16 = 0
}

private struct SMCKeyData_pLimitData_t {
    var version: UInt16 = 0
    var length: UInt16 = 0
    var cpuPLimit: UInt32 = 0
    var gpuPLimit: UInt32 = 0
    var memPLimit: UInt32 = 0
}

private struct SMCKeyData_keyInfo_t {
    var dataSize: UInt32 = 0
    var dataType: UInt32 = 0
    var dataAttributes: UInt8 = 0
}

private struct SMCKeyData_t {
    var key: UInt32 = 0
    var vers = SMCKeyData_vers_t()
    var pLimitData = SMCKeyData_pLimitData_t()
    var keyInfo = SMCKeyData_keyInfo_t()
    var result: UInt8 = 0
    var status: UInt8 = 0
    var data8: UInt8 = 0
    var data32: UInt32 = 0
    var bytes: (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    ) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
}
