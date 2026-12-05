import AppKit

final class PowerModeController {
    struct State {
        var backend: String
        var mode: CPUPowerMode?
        var outcome: String
        var reason: String

        var hasHardwareLimits: Bool { backend == "hardware" }
        var canApply: Bool { outcome == "ok" || outcome == "error" || (outcome == "partial" && reason == "rollback") }

        var message: String {
            switch reason {
            case "busy": return "Переключение уже выполняется"
            case "setup": return "Требуется настройка Power Mode"
            case "driver": return "Драйверы питания недоступны"
            case "controller": return "Контроль температуры недоступен"
            case "locked": return "Лимиты мощности заблокированы"
            case "lowpower": return "Режим энергосбережения недоступен"
            case "no_baseline": return "Исходные настройки ещё не сохранены"
            case "storage": return "Ошибка сохранения настроек"
            case "apply_failed": return "Настройки не применены"
            case "execution": return "Ошибка запуска Power Mode"
            default: return "Режим не определён"
            }
        }
    }

    private enum Operation {
        case status, apply(CPUPowerMode), restore

        var arguments: [String] {
            switch self {
            case .status: return ["status"]
            case .apply(let mode): return ["apply", mode.rawValue]
            case .restore: return ["restore"]
            }
        }
    }

    static let shared = PowerModeController()
    static let didChange = Notification.Name("AwesomeTouchBarPowerModeDidChange")
    private static let helper = "/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/current/apply_mode.sh"
    private static let preferencesKey = "atb_cpu_power_mode"

    private let queue = DispatchQueue(label: "com.arthur.AwesomeTouchBar.power-mode", qos: .userInitiated)
    private var wakeObserver: NSObjectProtocol?
    private var statusTimer: Timer?
    private var needsRefresh = false

    private(set) var state = State(backend: "none", mode: nil, outcome: "checking", reason: "none")
    private(set) var isBusy = false
    private(set) var operationMessage: String?
    private(set) var preferredMode = UserDefaults.standard.string(forKey: preferencesKey)
        .flatMap(CPUPowerMode.init(migratingRaw:))

    private init() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        refresh()
    }

    func toggle() {
        guard !isBusy else { return }
        guard state.canApply else {
            run(.status, showStatusError: true)
            return
        }
        run(.apply(state.mode == .eco ? .max : .eco))
    }

    func restore() {
        guard !isBusy else { return }
        run(.restore)
    }

    private func refresh() {
        if isBusy {
            needsRefresh = true
        } else {
            run(.status)
        }
    }

    private func run(_ operation: Operation, showStatusError: Bool = false) {
        isBusy = true
        operationMessage = nil
        publish()
        queue.async {
            let result = Self.execute(operation)
            DispatchQueue.main.async {
                self.state = result
                self.isBusy = false
                switch operation {
                case .status:
                    if showStatusError && result.outcome != "ok" {
                        self.operationMessage = result.outcome == "partial" ? "Применено частично" : result.message
                    }
                case .apply(let mode):
                    if result.outcome == "ok" && result.mode == mode {
                        self.preferredMode = mode
                        UserDefaults.standard.set(mode.rawValue, forKey: Self.preferencesKey)
                        self.operationMessage = result.hasHardwareLimits ? "\(mode.shortTitle) · \(mode.shortPower)" : mode.shortTitle
                    } else {
                        self.operationMessage = result.outcome == "partial" ? "Применено частично" : result.message
                    }
                case .restore:
                    self.operationMessage = result.outcome == "ok" ? "Настройки питания восстановлены" :
                        (result.outcome == "partial" ? "Восстановлено частично" : result.message)
                }
                self.publish()
                if self.needsRefresh {
                    self.needsRefresh = false
                    self.refresh()
                }
            }
        }
    }

    private func publish() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private static func execute(_ operation: Operation) -> State {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", helper] + operation.arguments
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            NSLog("Power Mode: %@", String(describing: error))
            return State(backend: "none", mode: nil, outcome: "unavailable", reason: "execution")
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        let result = output.split(separator: "\n").last { $0.hasPrefix("ATB_POWER_MODE\t") }
        if let result {
            let fields = result.split(separator: "\t").map(String.init)
            if fields.count == 5 && (fields[1] == "ok") == (process.terminationStatus == 0) {
                if process.terminationStatus != 0 {
                    NSLog("Power Mode: %@", output.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return State(backend: fields[2], mode: CPUPowerMode(rawValue: fields[3]),
                             outcome: fields[1], reason: fields[4])
            }
        }

        NSLog("Power Mode: %@", output.trimmingCharacters(in: .whitespacesAndNewlines))
        let needsSetup = !FileManager.default.isExecutableFile(atPath: helper) ||
            output.split(separator: "\n").contains { $0.hasPrefix("sudo:") }
        return State(backend: "none", mode: nil, outcome: "unavailable",
                     reason: needsSetup ? "setup" : "execution")
    }
}
