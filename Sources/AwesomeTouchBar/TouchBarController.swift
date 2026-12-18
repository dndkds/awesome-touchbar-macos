import AppKit
import Carbon
import IOKit.pwr_mgt

final class TouchBarController: NSObject, NSTouchBarDelegate {
    static let itemIdentifier = NSTouchBarItem.Identifier("com.arthur.AwesomeTouchBar.main")
    static let trayIdentifier = "com.arthur.AwesomeTouchBar.tray"

    private var touchBar: NSTouchBar?
    private var rootView: AwesomeTouchBarView?
    private var timer: Timer?

    private let telemetry = TelemetryMonitor()
    private(set) var isPresented = false

    func start() {
        let tb = NSTouchBar()
        tb.delegate = self
        tb.defaultItemIdentifiers = [Self.itemIdentifier]
        self.touchBar = tb

        present()

        // Телеметрия (температуры/нагрузка меняются медленно) — опрос раз в 2 сек
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self = self else { return }
                let t = self.telemetry.sample()
                DispatchQueue.main.async {
                    self.rootView?.updateTelemetry(t)
                }
            }
        }
    }

    func present() {
        guard let tb = touchBar else { return }
        ATBSetSystemModalShowsCloseBox(false)
        ATBPresentSystemModalTouchBar(tb, nil)
        isPresented = true
    }

    func dismiss() {
        guard let tb = touchBar else { return }
        ATBDismissSystemModalTouchBar(tb)
        isPresented = false
    }

    func toggle() {
        if isPresented { dismiss() } else { present() }
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard identifier == Self.itemIdentifier else { return nil }
        let item = NSCustomTouchBarItem(identifier: identifier)
        let view = AwesomeTouchBarView()
        self.rootView = view
        item.view = view
        return item
    }
}

// MARK: - Custom Touch Bar View

private enum TouchBarMode {
    case normal
    case brightness
    case volume
}

// MARK: - Unified Design Tokens (macOS / Windows / CachyOS)

private enum TBTheme {
    static let barHeight: CGFloat = 30
    static let segmentGap: CGFloat = 2
    static let bottomBarHeight: CGFloat = 2

    static let bg = NSColor.black
    static let surface = NSColor(srgbRed: 0x12/255.0, green: 0x12/255.0, blue: 0x15/255.0, alpha: 1)
    static let surfaceRaised = NSColor(srgbRed: 0x1D/255.0, green: 0x1D/255.0, blue: 0x22/255.0, alpha: 1)
    static let hairline = NSColor(srgbRed: 0x2A/255.0, green: 0x2A/255.0, blue: 0x30/255.0, alpha: 1)

    static let textPrimary = NSColor(srgbRed: 0xF4/255.0, green: 0xF4/255.0, blue: 0xF5/255.0, alpha: 1)
    static let textSecondary = NSColor(srgbRed: 0xA1/255.0, green: 0xA1/255.0, blue: 0xAA/255.0, alpha: 1)
    static let textMuted = NSColor(srgbRed: 0x71/255.0, green: 0x71/255.0, blue: 0x7A/255.0, alpha: 1)

    static let ok = NSColor(srgbRed: 0x34/255.0, green: 0xD3/255.0, blue: 0x99/255.0, alpha: 1)
    static let warn = NSColor(srgbRed: 0xFB/255.0, green: 0xBF/255.0, blue: 0x24/255.0, alpha: 1)
    static let orange = NSColor(srgbRed: 0xFB/255.0, green: 0x92/255.0, blue: 0x3C/255.0, alpha: 1)
    static let crit = NSColor(srgbRed: 0xF8/255.0, green: 0x71/255.0, blue: 0x71/255.0, alpha: 1)

    static func metricColor(for percent: Double) -> NSColor {
        switch percent {
        case ..<65: return ok
        case ..<85: return warn
        default: return crit
        }
    }

    static func quotaLeftColor(for leftPercent: Double) -> NSColor {
        switch leftPercent {
        case 75...: return ok
        case 40..<75: return warn
        case 20..<40: return orange
        default: return crit
        }
    }

    static func styleSegment(_ view: NSView, raised: Bool = false) {
        view.wantsLayer = true
        view.layer?.backgroundColor = (raised ? surfaceRaised : surface).cgColor
        view.layer?.cornerRadius = 4.5
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 0
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: barHeight).isActive = true
    }
}

final class AwesomeTouchBarView: NSView {
    private var mode: TouchBarMode = .normal

    private var telemetry = SystemTelemetry()

    // Containers
    private let normalStack = NSStackView()
    private let brightnessStack = NSStackView()
    private let volumeStack = NSStackView()

    // Normal mode: Extra Modules
    private let inputWidget = InputSourceWidgetView()

    // Normal mode: Telemetry
    private let gpuScaleWidget = GpuScaleToggleWidgetView()
    private let storageRamWidget = StorageRamWidgetView()
    private let cpuFanWidget = CpuFanWidgetView()
    private var throttleStreak = 0
    private var pulseTimer: Timer?
    private var pulsing = false
    private static let fanModeFile = "/var/tmp/atb_fan_mode"
    // Запрошенный режим показываем сразу, пока SMC не подтвердит: демон опрашивает
    // файл раз в несколько секунд, и без этого виджет «отпрыгивает» назад.
    private var fanPending: (command: String, value: Float, until: Date)?
    private var lastRequestedRpm = -1000

    private var fanRange: (min: Double, max: Double) {
        let lo = ATBReadSMCValue("F0Mn")
        let hi = ATBReadSMCValue("F0Mx")
        let minRpm = lo > 0 ? lo : 1200.0
        let maxRpm = hi > minRpm ? hi : 7200.0
        return (minRpm, maxRpm)
    }

    // В принудительном режиме достоверен целевой F0Tg; в авто SMC держит там
    // устаревшее значение, поэтому смотрим на фактические обороты.
    private var fanLiveValue: Float {
        let range = fanRange
        let rpm = telemetry.fanMode == 1 ? ATBReadSMCValue("F0Tg") : ATBReadSMCValue("F0Ac")
        guard rpm > 0, range.max > range.min else { return 1.0 }
        return Float(max(0.0, min(1.0, (rpm - range.min) / (range.max - range.min))))
    }

    private var fanPendingLive: (command: String, value: Float)? {
        guard let pending = fanPending else { return nil }
        if pending.until < Date() {
            fanPending = nil
            return nil
        }
        let confirmed = pending.command == "auto"
            ? telemetry.fanMode == 0
            : (telemetry.fanMode == 1 && abs(fanLiveValue - pending.value) < 0.05)
        if confirmed {
            fanPending = nil
            return nil
        }
        return (pending.command, pending.value)
    }
    private let batteryWidget = HorizontalBatteryWidgetView()
    private let volBtn = TouchScrubButtonView()
    private let fanBtn = TouchScrubButtonView()
    private let brightBtn = TouchScrubButtonView()
    private let kbdBtn = TouchScrubButtonView()
    private let clockWidget = ClockWidgetView()

    // Brightness
    private let autoBrightBtn = NSButton()
    private let displaySlider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let kbdSlider = NSSlider(value: 0.0, minValue: 0, maxValue: 1, target: nil, action: nil)

    // Volume
    private let volMuteBtn = NSButton()
    private let volSlider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let volPctLabel = NSTextField(labelWithString: "50%")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 1000, height: 30))
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        setupUI()
        switchMode(.normal)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: TBTheme.barHeight)
    }

    private func setupUI() {
        for stack in [normalStack, brightnessStack, volumeStack] {
            stack.orientation = .horizontal
            stack.alignment = .centerY
            stack.spacing = TBTheme.segmentGap
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                stack.topAnchor.constraint(equalTo: topAnchor),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }

        cpuFanWidget.onFanToggle = { [weak self] in self?.toggleFanMode() }

        setupNormalMode()
        setupBrightnessMode()
        setupVolumeMode()
    }

    private func makePillButton(_ title: String, width: CGFloat? = nil, action: Selector) -> NSButton {
        let btn = NSButton(title: title, target: self, action: action)
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.backgroundColor = TBTheme.surfaceRaised.cgColor
        btn.layer?.cornerRadius = 0
        btn.contentTintColor = TBTheme.textPrimary
        btn.font = .systemFont(ofSize: 11.5, weight: .semibold)
        btn.heightAnchor.constraint(equalToConstant: TBTheme.barHeight).isActive = true
        if let w = width {
            btn.widthAnchor.constraint(equalToConstant: w).isActive = true
        }
        return btn
    }

    private func stylePillButton(_ btn: NSButton, title: String, width: CGFloat, action: Selector) {
        btn.title = title
        btn.target = self
        btn.action = action
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.backgroundColor = TBTheme.surfaceRaised.cgColor
        btn.layer?.cornerRadius = 0
        btn.contentTintColor = TBTheme.textPrimary
        btn.font = .systemFont(ofSize: 11.5, weight: .semibold)
        btn.heightAnchor.constraint(equalToConstant: TBTheme.barHeight).isActive = true
        btn.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    private func styleSymbolButton(_ btn: NSButton, symbol: String, width: CGFloat, action: Selector) {
        btn.title = ""
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        btn.imagePosition = .imageOnly
        btn.target = self
        btn.action = action
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.backgroundColor = TBTheme.surface.cgColor
        btn.layer?.cornerRadius = 0
        btn.contentTintColor = TBTheme.textPrimary
        btn.heightAnchor.constraint(equalToConstant: TBTheme.barHeight).isActive = true
        btn.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    private func setupNormalMode() {
        volBtn.configure(
            getValue: { SystemAudio.getVolume() },
            setValue: { SystemAudio.setVolume($0) },
            isMutedOrOff: { SystemAudio.isMuted() },
            symbolForState: { v, muted in muted ? "speaker.slash.fill" : (v < 0.01 ? "speaker.fill" : "speaker.wave.2.fill") },
            hudSymbolForState: { v, muted in muted ? "speaker.slash.fill" : (v < 0.01 ? "speaker.fill" : "speaker.wave.3.fill") },
            tintForState: { _, muted in muted ? TBTheme.crit : TBTheme.textPrimary },
            offText: "MUTE",
            onTap: { [weak self] in
                SystemAudio.toggleMute()
                self?.volBtn.update()
                let muted = SystemAudio.isMuted()
                let vol = SystemAudio.getVolume()
                let pct = Int((vol * 100).rounded())
                ScreenHUDController.shared.show(
                    symbol: muted ? "speaker.slash.fill" : (pct == 0 ? "speaker.fill" : "speaker.wave.3.fill"),
                    value: muted ? 0 : vol,
                    text: muted ? "MUTE" : "\(pct)%",
                    accent: muted ? TBTheme.crit : TBTheme.textPrimary
                )
            }
        )

        var lastDisplayLevel: Float = 0.65
        brightBtn.configure(
            getValue: { ATBGetDisplayBrightness() },
            setValue: { val in
                if val > 0.02 { lastDisplayLevel = val }
                ATBSetDisplayBrightness(val)
            },
            isMutedOrOff: { ATBGetDisplayBrightness() <= 0.01 },
            symbolForState: { _, isOff in isOff ? "sun.min" : "sun.max.fill" },
            hudSymbolForState: { _, isOff in isOff ? "sun.min" : "sun.max.fill" },
            tintForState: { _, isOff in isOff ? TBTheme.textPrimary : TBTheme.warn },
            offText: "OFF",
            onTap: { [weak self] in
                let cur = ATBGetDisplayBrightness()
                let next: Float = cur > 0.02 ? 0.0 : max(0.25, lastDisplayLevel)
                if cur > 0.02 { lastDisplayLevel = cur }
                ATBSetDisplayBrightness(next)
                self?.brightBtn.update()
                ScreenHUDController.shared.show(
                    symbol: next <= 0.01 ? "sun.min" : "sun.max.fill",
                    value: next,
                    text: next <= 0.01 ? "OFF" : "\(Int((next * 100).rounded()))%",
                    accent: next <= 0.01 ? TBTheme.textSecondary : TBTheme.warn
                )
            }
        )

        var lastKbdLevel: Float = 0.5
        kbdBtn.configure(
            getValue: { ATBGetKeyboardBrightness() },
            setValue: { val in
                if val > 0.02 { lastKbdLevel = val }
                ATBSetKeyboardBrightness(val)
            },
            isMutedOrOff: { ATBGetKeyboardBrightness() <= 0.01 },
            symbolForState: { _, isOff in isOff ? "keyboard" : "keyboard.fill" },
            hudSymbolForState: { _, isOff in isOff ? "keyboard" : "keyboard.fill" },
            tintForState: { _, isOff in isOff ? TBTheme.textPrimary : TBTheme.warn },
            offText: "OFF",
            onTap: { [weak self] in
                let cur = ATBGetKeyboardBrightness()
                let next: Float = cur > 0.02 ? 0.0 : max(0.25, lastKbdLevel)
                if cur > 0.02 { lastKbdLevel = cur }
                ATBSetKeyboardBrightness(next)
                self?.kbdBtn.update()
                ScreenHUDController.shared.show(
                    symbol: next <= 0.01 ? "keyboard" : "keyboard.fill",
                    value: next,
                    text: next <= 0.01 ? "OFF" : "\(Int((next * 100).rounded()))%",
                    accent: next <= 0.01 ? TBTheme.textSecondary : TBTheme.warn
                )
            }
        )

        // Модуль кулера: тап — авто/максимум, протяжка — конкретные обороты.
        fanBtn.configure(
            getValue: { [weak self] in
                guard let self = self else { return 1.0 }
                if let pending = self.fanPendingLive { return pending.value }
                return self.fanLiveValue
            },
            setValue: { [weak self] v in
                guard let self = self else { return }
                let range = self.fanRange
                let rpm = Int((range.min + Double(v) * (range.max - range.min)).rounded())
                // Протяжка дёргает setValue на каждый кадр.
                if abs(rpm - self.lastRequestedRpm) < 60 { return }
                self.lastRequestedRpm = rpm
                self.setFanMode("set \(rpm)")
            },
            isMutedOrOff: { [weak self] in
                guard let self = self else { return false }
                if let pending = self.fanPendingLive { return pending.command == "auto" }
                return self.telemetry.fanMode == 0
            },
            symbolForState: { _, isOff in isOff ? "fanblades" : "fanblades.fill" },
            hudSymbolForState: { _, isOff in isOff ? "fanblades" : "fanblades.fill" },
            tintForState: { [weak self] _, isOff in
                let temp = self?.telemetry.cpuTempC ?? 0
                if temp >= 92 { return TBTheme.crit }
                if temp >= 85 { return TBTheme.orange }
                return isOff ? TBTheme.textSecondary : TBTheme.textPrimary
            },
            offText: "AUTO",
            // Проценты врали бы: 0 % здесь — это не остановка, а минимум SMC (1200).
            valueText: { [weak self] v in
                guard let self = self else { return "--" }
                let range = self.fanRange
                return "\(Int((range.min + Double(v) * (range.max - range.min)).rounded()))"
            },
            onTap: { [weak self] in self?.toggleFanMode() }
        )

        let powerBtn = NSButton()
        styleSymbolButton(powerBtn, symbol: "power", width: 24, action: #selector(onPowerMenu))
        powerBtn.contentTintColor = TBTheme.crit

        let expandWidth = widthAnchor.constraint(equalToConstant: 1000)
        expandWidth.priority = .defaultLow
        expandWidth.isActive = true

        let leftSpacer = NSView()
        leftSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        leftSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        normalStack.addArrangedSubview(leftSpacer)

        for v in [gpuScaleWidget, cpuFanWidget, storageRamWidget, fanBtn, volBtn, brightBtn, kbdBtn, inputWidget, batteryWidget, clockWidget, powerBtn] {
            v.setContentHuggingPriority(.required, for: .horizontal)
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
            normalStack.addArrangedSubview(v)
        }
    }

    private func makeCapsule() -> (container: NSView, stack: NSStackView) {
        let container = NSView()
        TBTheme.styleSegment(container)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return (container, stack)
    }

    private func setupBrightnessMode() {
        let (leftCap, leftStack) = makeCapsule()
        let closeBtn = NSButton()
        styleSymbolButton(closeBtn, symbol: "chevron.left", width: 24, action: #selector(onCloseBrightness))
        stylePillButton(autoBrightBtn, title: "Auto", width: 48, action: #selector(onToggleAutoBrightness))
        for v in [closeBtn, autoBrightBtn] {
            leftStack.addArrangedSubview(v)
        }

        let (rightCap, rightStack) = makeCapsule()
        let dispIcon = NSImageView()
        dispIcon.image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: nil)
        dispIcon.contentTintColor = .systemYellow
        dispIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true

        displaySlider.target = self
        displaySlider.action = #selector(onDisplayBrightnessChanged)
        displaySlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        let sep = NSView()
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor(white: 0.3, alpha: 1).cgColor
        sep.widthAnchor.constraint(equalToConstant: 1).isActive = true
        sep.heightAnchor.constraint(equalToConstant: 16).isActive = true

        let kbdIcon = NSImageView()
        kbdIcon.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)
        kbdIcon.contentTintColor = NSColor(srgbRed: 0xF2/255.0, green: 0xF2/255.0, blue: 0xF7/255.0, alpha: 1)
        kbdIcon.widthAnchor.constraint(equalToConstant: 16).isActive = true

        kbdSlider.target = self
        kbdSlider.action = #selector(onKeyboardBrightnessChanged)
        kbdSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        for v in [dispIcon, displaySlider, sep, kbdIcon, kbdSlider] {
            rightStack.addArrangedSubview(v)
        }

        for v in [leftCap, rightCap] {
            brightnessStack.addArrangedSubview(v)
        }
    }

    private func setupVolumeMode() {
        let (leftCap, leftStack) = makeCapsule()
        let closeBtn = NSButton()
        styleSymbolButton(closeBtn, symbol: "chevron.left", width: 24, action: #selector(onCloseVolume))
        styleSymbolButton(volMuteBtn, symbol: "speaker.slash.fill", width: 32, action: #selector(onVolumeModeMute))
        for v in [closeBtn, volMuteBtn] {
            leftStack.addArrangedSubview(v)
        }

        let (rightCap, rightStack) = makeCapsule()
        let downBtn = NSButton()
        styleSymbolButton(downBtn, symbol: "minus", width: 28, action: #selector(onVolumeModeDown))

        volSlider.target = self
        volSlider.action = #selector(onVolumeSliderChanged)
        volSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        volSlider.widthAnchor.constraint(greaterThanOrEqualToConstant: 400).isActive = true

        let upBtn = NSButton()
        styleSymbolButton(upBtn, symbol: "plus", width: 28, action: #selector(onVolumeModeUp))

        volPctLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        volPctLabel.textColor = NSColor(srgbRed: 0xF2/255.0, green: 0xF2/255.0, blue: 0xF7/255.0, alpha: 1)
        volPctLabel.widthAnchor.constraint(equalToConstant: 38).isActive = true
        volPctLabel.alignment = .right

        for v in [downBtn, volSlider, upBtn, volPctLabel] {
            rightStack.addArrangedSubview(v)
        }

        for v in [leftCap, rightCap] {
            volumeStack.addArrangedSubview(v)
        }
    }

    private func switchMode(_ next: TouchBarMode) {
        mode = next
        normalStack.isHidden = (next != .normal)
        brightnessStack.isHidden = (next != .brightness)
        volumeStack.isHidden = (next != .volume)

        if next == .brightness {
            displaySlider.floatValue = ATBGetDisplayBrightness()
            kbdSlider.floatValue = ATBGetKeyboardBrightness()
            let autoOn = ATBIsAutoBrightnessEnabled()
            autoBrightBtn.contentTintColor = autoOn ? .systemYellow : .white
        } else if next == .volume {
            refreshVolumeModeUI()
        }
    }

    func updateTelemetry(_ t: SystemTelemetry) {
        self.telemetry = t
        cpuFanWidget.update(
            cpuPercent: t.cpuPercent,
            cpuGHz: t.cpuGHz,
            cpuTempC: t.cpuTempC,
            powerWatts: t.powerWatts,
            fanRPM: t.fanRPM,
            cpuSpeedLimit: t.cpuSpeedLimit,
            coreLoad: t.coreLoad,
            fanMode: t.fanMode
        )
        updateThrottleAlert(limit: t.cpuSpeedLimit)
        storageRamWidget.update(
            diskUsedGB: t.diskUsedGB,
            diskTotalGB: t.diskTotalGB,
            ramUsedGB: t.ramUsedGB,
            ramTotalGB: t.ramTotalGB,
            ramPercent: t.ramPercent,
            swapUsedGB: t.swapUsedGB,
            compressedGB: t.compressedGB
        )
        batteryWidget.updateBattery(percent: t.batteryPercent, isCharging: t.isCharging, tempC: t.batteryTempC)
        fanBtn.update()
        volBtn.update()
        brightBtn.update()
        kbdBtn.update()
        clockWidget.update()
        inputWidget.update()
        gpuScaleWidget.update()
    }

    // MARK: - Throttle alert & fan control

    // Разовое падение лимита — норма. Пульс включаем, только если < 90 держится
    // дольше 10 с: телеметрия опрашивается раз в 2 с, значит нужно 5 подряд.
    private func updateThrottleAlert(limit: Int) {
        if limit < 90 { throttleStreak += 1 } else { throttleStreak = 0 }
        if throttleStreak >= 5 { startThrottlePulse() } else { stopThrottlePulse() }
    }

    private func startThrottlePulse() {
        guard pulseTimer == nil else { return }
        pulsing = false
        let timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.pulsing.toggle()
            self.cpuFanWidget.alphaValue = self.pulsing ? 0.45 : 1.0
        }
        RunLoop.main.add(timer, forMode: .common)
        pulseTimer = timer
    }

    private func stopThrottlePulse() {
        guard pulseTimer != nil else { return }
        pulseTimer?.invalidate()
        pulseTimer = nil
        cpuFanWidget.alphaValue = 1.0
    }

    private func toggleFanMode() {
        lastRequestedRpm = -1000
        let effective = fanPendingLive?.command
            ?? (telemetry.fanMode == 0 ? "auto" : "max")
        setFanMode(effective == "auto" ? "max" : "auto")
    }

    private func setFanMode(_ mode: String) {
        // Писать в SMC пользователю не разрешено (kIOReturnNotPrivileged), поэтому
        // публикуем запрос в файл, а исполняет его root-демон com.arthur.fan100.
        let range = fanRange
        let value: Float
        if mode == "auto" {
            value = fanLiveValue
        } else if let rpm = Int(mode.split(separator: " ").last ?? "") {
            value = range.max > range.min
                ? Float((Double(rpm) - range.min) / (range.max - range.min))
                : 1.0
        } else {
            value = 1.0
        }
        fanPending = (mode, max(0.0, min(1.0, value)), Date().addingTimeInterval(20))
        try? mode.write(toFile: Self.fanModeFile, atomically: true, encoding: .utf8)
        fanBtn.update()

        let isAuto = mode == "auto"
        let text: String
        if isAuto {
            text = "Кулер: авто"
        } else if let rpm = Int(mode.split(separator: " ").last ?? ""), mode.hasPrefix("set") {
            text = "\(rpm) RPM"
        } else {
            text = "Кулер: максимум"
        }
        ScreenHUDController.shared.show(
            symbol: isAuto ? "fanblades" : "fanblades.fill",
            value: isAuto ? 0 : value,
            text: text,
            accent: isAuto ? TBTheme.textSecondary : TBTheme.textPrimary,
            duration: 1.4
        )
    }

    // MARK: - Actions
    @objc private func onOpenBrightness() { switchMode(.brightness) }
    @objc private func onCloseBrightness() { switchMode(.normal) }
    @objc private func onOpenVolume() { switchMode(.volume) }
    @objc private func onCloseVolume() { switchMode(.normal) }

    private func refreshVolumeModeUI() {
        let muted = SystemAudio.isMuted()
        let vol = SystemAudio.getVolume()
        volSlider.floatValue = vol
        volPctLabel.stringValue = muted ? "MUTE" : "\(Int((vol * 100).rounded()))%"
        volMuteBtn.contentTintColor = muted ? .systemRed : NSColor(srgbRed: 0xF2/255.0, green: 0xF2/255.0, blue: 0xF7/255.0, alpha: 1)
        volBtn.update()
    }

    @objc private func onVolumeSliderChanged() {
        SystemAudio.setVolume(volSlider.floatValue)
        refreshVolumeModeUI()
    }

    @objc private func onVolumeModeMute() {
        SystemAudio.toggleMute()
        refreshVolumeModeUI()
    }

    @objc private func onVolumeModeDown() {
        SystemAudio.setVolume(SystemAudio.getVolume() - 0.1)
        refreshVolumeModeUI()
    }

    @objc private func onVolumeModeUp() {
        SystemAudio.setVolume(SystemAudio.getVolume() + 0.1)
        refreshVolumeModeUI()
    }



    @objc private func onDisplayBrightnessChanged() {
        ATBSetDisplayBrightness(displaySlider.floatValue)
    }

    @objc private func onKeyboardBrightnessChanged() {
        ATBSetKeyboardBrightness(kbdSlider.floatValue)
    }

    @objc private func onToggleAutoBrightness() {
        let next = !ATBIsAutoBrightnessEnabled()
        ATBSetAutoBrightnessEnabled(next)
        autoBrightBtn.contentTintColor = next ? .systemYellow : .white
    }

    @objc private func onPowerMenu() {
        PowerMenuController.shared.show()
    }
}

// MARK: - Compact CPU + Fan Widget (Top: CPU %/GHz/°C, Bottom: Fan RPM + Watts)

// MARK: - Per-core load bars

private final class CoreBarsView: NSView {
    var loads: [Double] = []
    var forceCrit = false

    override var isFlipped: Bool { true }

    func update(loads: [Double], forceCrit: Bool) {
        let rounded = loads.map { Int($0.rounded()) }
        let previous = self.loads.map { Int($0.rounded()) }
        let changed = rounded != previous || forceCrit != self.forceCrit
        self.loads = loads
        self.forceCrit = forceCrit
        if changed { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard loads.count > 1 else { return }
        let gap: CGFloat = 1
        let count = CGFloat(loads.count)
        let slot = (bounds.width - gap * (count - 1)) / count
        guard slot > 0 else { return }
        for (index, value) in loads.enumerated() {
            let x = CGFloat(index) * (slot + gap)
            let track = NSRect(x: x, y: 0, width: slot, height: bounds.height)
            TBTheme.hairline.setFill()
            track.fill()
            let fraction = max(0.0, min(1.0, value / 100.0))
            let fill = NSRect(x: x, y: track.height * (1 - CGFloat(fraction)),
                              width: slot, height: track.height * CGFloat(fraction))
            let color = forceCrit ? TBTheme.crit : TBTheme.metricColor(for: value)
            color.setFill()
            fill.fill()
        }
    }
}

private final class CpuFanWidgetView: NSView {
    private let topIcon = NSImageView()
    private let topLabel = NSTextField(labelWithString: "0%")
    private let bottomIcon = NSImageView()
    private let bottomLabel = NSTextField(labelWithString: "0 RPM")
    private let barBg = NSView()
    private let coreBars = CoreBarsView()
    var onFanToggle: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)

        topIcon.image = NSImage(systemSymbolName: "cpu", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        topIcon.contentTintColor = TBTheme.textSecondary
        topIcon.imageScaling = .scaleProportionallyDown
        topIcon.translatesAutoresizingMaskIntoConstraints = false

        topLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        topLabel.textColor = TBTheme.textPrimary
        topLabel.alignment = .left
        topLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topLabel.translatesAutoresizingMaskIntoConstraints = false

        bottomIcon.image = NSImage(systemSymbolName: "fanblades.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        bottomIcon.contentTintColor = TBTheme.textSecondary
        bottomIcon.imageScaling = .scaleProportionallyDown
        bottomIcon.translatesAutoresizingMaskIntoConstraints = false

        bottomLabel.font = .monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        bottomLabel.textColor = TBTheme.textSecondary
        bottomLabel.alignment = .left
        bottomLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bottomLabel.translatesAutoresizingMaskIntoConstraints = false

        barBg.wantsLayer = true
        barBg.layer?.backgroundColor = TBTheme.hairline.cgColor
        barBg.translatesAutoresizingMaskIntoConstraints = false

        coreBars.translatesAutoresizingMaskIntoConstraints = false

        addSubview(topIcon)
        addSubview(topLabel)
        addSubview(bottomIcon)
        addSubview(bottomLabel)
        addSubview(barBg)
        barBg.addSubview(coreBars)

        NSLayoutConstraint.activate([
            topIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            topIcon.centerYAnchor.constraint(equalTo: topLabel.centerYAnchor),
            topIcon.widthAnchor.constraint(equalToConstant: 10),
            topIcon.heightAnchor.constraint(equalToConstant: 10),

            topLabel.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            topLabel.leadingAnchor.constraint(equalTo: topIcon.trailingAnchor, constant: 4),
            topLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),

            bottomIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            bottomIcon.centerYAnchor.constraint(equalTo: bottomLabel.centerYAnchor),
            bottomIcon.widthAnchor.constraint(equalToConstant: 10),
            bottomIcon.heightAnchor.constraint(equalToConstant: 10),

            bottomLabel.topAnchor.constraint(equalTo: topLabel.bottomAnchor, constant: 1),
            bottomLabel.leadingAnchor.constraint(equalTo: bottomIcon.trailingAnchor, constant: 4),
            bottomLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            bottomLabel.bottomAnchor.constraint(equalTo: barBg.topAnchor, constant: -2),

            barBg.leadingAnchor.constraint(equalTo: leadingAnchor),
            barBg.trailingAnchor.constraint(equalTo: trailingAnchor),
            barBg.heightAnchor.constraint(equalToConstant: 4),
            barBg.bottomAnchor.constraint(equalTo: bottomAnchor),

            coreBars.leadingAnchor.constraint(equalTo: barBg.leadingAnchor),
            coreBars.trailingAnchor.constraint(equalTo: barBg.trailingAnchor),
            coreBars.topAnchor.constraint(equalTo: barBg.topAnchor),
            coreBars.bottomAnchor.constraint(equalTo: barBg.bottomAnchor)
        ])

        allowedTouchTypes = [.direct]
        let click = NSClickGestureRecognizer(target: self, action: #selector(onTap))
        click.allowedTouchTypes = [.direct]
        addGestureRecognizer(click)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    @objc private func onTap() { onFanToggle?() }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var lastCacheKey: String = ""
    private var bottomSymbol: String = "fanblades.fill"

    func update(cpuPercent: Double, cpuGHz: Double, cpuTempC: Double, powerWatts: Double, fanRPM: Int,
                cpuSpeedLimit: Int, coreLoad: [Double], fanMode: Int) {
        let coreKey = coreLoad.map { Int($0.rounded()) }.description
        let key = "\(Int(cpuPercent.rounded()))|\(Int((cpuGHz * 10).rounded()))|\(Int(cpuTempC.rounded()))|\(Int((powerWatts * 10).rounded()))|\(fanRPM)|\(cpuSpeedLimit)|\(coreKey)|\(fanMode)"
        if key == lastCacheKey { return }
        lastCacheKey = key

        let color = TBTheme.metricColor(for: cpuPercent)
        let f = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        let fBold = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold)

        let throttled = cpuSpeedLimit < 100
        let hot = cpuTempC >= 92
        let warm = cpuTempC >= 85 && !hot
        let tempColor: NSColor = hot ? TBTheme.crit : (warm ? TBTheme.orange : TBTheme.textPrimary)
        let tempFont = hot ? fBold : f

        let top = NSMutableAttributedString(
            string: String(format: "%.0f%%", cpuPercent),
            attributes: [.font: fBold, .foregroundColor: color]
        )
        top.append(NSAttributedString(
            string: String(format: " · %@%.1fG", throttled ? "↓" : "", cpuGHz),
            attributes: [.font: f, .foregroundColor: throttled ? TBTheme.orange : TBTheme.textPrimary]
        ))
        top.append(NSAttributedString(
            string: String(format: " · %.0f°", cpuTempC),
            attributes: [.font: tempFont, .foregroundColor: tempColor]
        ))
        topLabel.attributedStringValue = top

        if powerWatts > 0.1 {
            bottomLabel.stringValue = String(format: "%d RPM · %.1fW", fanRPM, powerWatts)
        } else {
            bottomLabel.stringValue = "\(fanRPM) RPM"
        }

        // Горячий ноут: вместо вентилятора показываем термометр, пока пользователь
        // не начал искать, почему частота упала.
        let symbol = cpuTempC >= 85 ? "thermometer.medium" : (fanMode == 0 ? "fanblades" : "fanblades.fill")
        if symbol != bottomSymbol {
            bottomSymbol = symbol
            bottomIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        }
        let fanPct = min(100.0, max(0.0, Double(fanRPM) / 6500.0 * 100.0))
        if hot {
            bottomIcon.contentTintColor = TBTheme.crit
        } else if cpuTempC >= 85 {
            bottomIcon.contentTintColor = TBTheme.orange
        } else {
            bottomIcon.contentTintColor = fanPct > 65 ? TBTheme.metricColor(for: fanPct) : TBTheme.textSecondary
        }

        // Логические CPU идут парами (i, i+half) — сворачиваем к физическим ядрам.
        var perCore = coreLoad
        if coreLoad.count >= 2 {
            let half = coreLoad.count / 2
            perCore = (0..<half).map { max(coreLoad[$0], coreLoad[$0 + half]) }
        }
        coreBars.update(loads: perCore, forceCrit: hot)
    }
}

private final class HorizontalBatteryWidgetView: NSView {
    private let percentLabel = NSTextField(labelWithString: "100%")
    private let batBody = NSView()
    private let batStack = NSStackView()
    private var batSegments: [NSView] = []
    private let batTip = NSView()
    private let statusBar = NSView()

    private var lastBatState: (Int, Bool, Int) = (-1, false, -1)
    private var batPercent: Int = 100
    private var batCharging: Bool = false
    private var batTempC: Double = 0

    private var chargeColor: NSColor {
        batPercent <= 15 ? TBTheme.crit : (batPercent <= 30 ? TBTheme.warn : TBTheme.ok)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)
        allowedTouchTypes = [.direct]

        percentLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        percentLabel.setContentHuggingPriority(.required, for: .horizontal)
        percentLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        percentLabel.textColor = TBTheme.textPrimary
        percentLabel.alignment = .center
        percentLabel.translatesAutoresizingMaskIntoConstraints = false

        batTip.wantsLayer = true
        batTip.layer?.backgroundColor = TBTheme.textSecondary.cgColor
        batTip.layer?.cornerRadius = 0.8
        batTip.translatesAutoresizingMaskIntoConstraints = false

        batBody.wantsLayer = true
        batBody.layer?.borderColor = TBTheme.textSecondary.withAlphaComponent(0.55).cgColor
        batBody.layer?.borderWidth = 1.3
        batBody.layer?.cornerRadius = 2.2
        batBody.translatesAutoresizingMaskIntoConstraints = false

        statusBar.wantsLayer = true
        statusBar.isHidden = true
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        addSubview(batTip)
        addSubview(batBody)
        batBody.addSubview(percentLabel)
        addSubview(statusBar)

        NSLayoutConstraint.activate([
            batTip.leadingAnchor.constraint(equalTo: batBody.trailingAnchor, constant: 1),
            batTip.centerYAnchor.constraint(equalTo: batBody.centerYAnchor),
            batTip.widthAnchor.constraint(equalToConstant: 2),
            batTip.heightAnchor.constraint(equalToConstant: 7),

            batBody.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -0.5),
            batBody.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            trailingAnchor.constraint(equalTo: batTip.trailingAnchor, constant: 2),
            batBody.heightAnchor.constraint(equalToConstant: 20),

            percentLabel.leadingAnchor.constraint(equalTo: batBody.leadingAnchor, constant: 3),
            percentLabel.trailingAnchor.constraint(equalTo: batBody.trailingAnchor, constant: -3),
            percentLabel.centerYAnchor.constraint(equalTo: batBody.centerYAnchor),

            statusBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: TBTheme.bottomBarHeight)
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(onTap))
        click.allowedTouchTypes = [.direct]
        addGestureRecognizer(click)

        updateBattery(percent: 100, isCharging: false, tempC: 0)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    func updateBattery(percent: Int, isCharging: Bool, tempC: Double) {
        let clamped = max(0, min(100, percent))
        let tempKey = Int(tempC.rounded())
        if lastBatState.0 == clamped && lastBatState.1 == isCharging && lastBatState.2 == tempKey { return }
        lastBatState = (clamped, isCharging, tempKey)
        batPercent = clamped
        batCharging = isCharging
        batTempC = tempC
        percentLabel.stringValue = "\(clamped)%"
        // Нагретая батарея деградирует даже при нормальном проценте заряда.
        // Порог 40 C, а не 45: в покое этот ноут держит ~39 C, дальше уже износ.
        let edgeColor = tempC > 40.0 ? TBTheme.orange : chargeColor
        batBody.layer?.borderColor = edgeColor.withAlphaComponent(0.95).cgColor
        batTip.layer?.backgroundColor = edgeColor.withAlphaComponent(0.95).cgColor
    }

    @objc private func onTap() {
        let sym = batCharging ? "battery.100.bolt" : "battery.100"
        var text = batCharging ? "\(batPercent)% ⚡" : "\(batPercent)%"
        if batTempC > 0 {
            text += String(format: " · %.0f°", batTempC)
        }
        ScreenHUDController.shared.show(
            symbol: sym,
            value: Float(batPercent) / 100.0,
            text: text,
            accent: chargeColor
        )
    }
}

private final class GpuScaleToggleWidgetView: NSView {
    private static let savedWKey = "atb_gpu_scale_saved_w"
    private static let savedHKey = "atb_gpu_scale_saved_h"

    // Геометрия рычага: 2x — ручка откинута вправо, 1x — влево
    private enum LeverMetrics {
        static let armLength: CGFloat = 12.5
        static let throwAngle: CGFloat = 0.34
        static let knobSize: CGFloat = 8.0
    }

    private let titleLabel = NSTextField(labelWithString: "2x")
    private let subLabel = NSTextField(labelWithString: "GPU")
    private let leverAreaView = NSView()
    private let statusBar = NSView()

    // Слои рычага (рамки считаются вручную в layout())
    private let slotLayer = CAShapeLayer()
    private let ticksLayer = CAShapeLayer()
    private let housingLayer = CAShapeLayer()
    private let armLayer = CAShapeLayer()
    private let pivotLayer = CAShapeLayer()
    private let knobLayer = CAShapeLayer()
    private var leverLayersBuilt = false

    private var isHiDPI: Bool = true
    private var lastIsHiDPI: Bool?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)
        allowedTouchTypes = [.direct]
        widthAnchor.constraint(equalToConstant: 40).isActive = true

        titleLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .bold)
        titleLabel.alignment = .center
        titleLabel.textColor = TBTheme.textPrimary
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subLabel.font = .systemFont(ofSize: 7.5, weight: .semibold)
        subLabel.alignment = .center
        subLabel.textColor = TBTheme.textMuted
        subLabel.translatesAutoresizingMaskIntoConstraints = false

        leverAreaView.wantsLayer = true
        leverAreaView.translatesAutoresizingMaskIntoConstraints = false

        statusBar.wantsLayer = true
        statusBar.isHidden = true
        statusBar.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleLabel)
        addSubview(subLabel)
        addSubview(leverAreaView)
        addSubview(statusBar)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            titleLabel.widthAnchor.constraint(equalToConstant: 18),

            subLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
            subLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: -1),

            leverAreaView.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 2),
            leverAreaView.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -1),
            leverAreaView.widthAnchor.constraint(equalToConstant: 16),
            leverAreaView.heightAnchor.constraint(equalToConstant: 22),

            statusBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: TBTheme.bottomBarHeight)
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(onTap))
        click.allowedTouchTypes = [.direct]
        addGestureRecognizer(click)

        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func layout() {
        super.layout()
        rebuildLeverGeometry()
    }

    private func rebuildLeverGeometry() {
        let b = leverAreaView.bounds
        guard let hostLayer = leverAreaView.layer, b.width > 0, b.height > 0 else { return }

        CATransaction.setDisableActions(true)
        defer { CATransaction.setDisableActions(false) }

        if !leverLayersBuilt {
            leverLayersBuilt = true
            for l in [slotLayer, ticksLayer, housingLayer, armLayer, pivotLayer, knobLayer] {
                hostLayer.addSublayer(l)
            }
        }

        let pivot = leverPivot(in: b)

        // Основание рычага
        let housingSize = CGSize(width: b.width - 2.0, height: 4.5)
        housingLayer.frame = CGRect(x: (b.width - housingSize.width) / 2,
                                    y: b.height - housingSize.height - 1.0,
                                    width: housingSize.width, height: housingSize.height)
        let housingPath = CGMutablePath()
        housingPath.addRoundedRect(in: CGRect(origin: .zero, size: housingSize), cornerWidth: 2.0, cornerHeight: 2.0)
        housingLayer.path = housingPath
        housingLayer.fillColor = NSColor(white: 0.10, alpha: 1).cgColor
        housingLayer.strokeColor = TBTheme.textSecondary.withAlphaComponent(0.45).cgColor
        housingLayer.lineWidth = 0.75

        // Ось-болт (поверх основания рычага)
        pivotLayer.frame = CGRect(x: pivot.x - 1.9, y: pivot.y - 1.9, width: 3.8, height: 3.8)
        let pivotPath = CGMutablePath()
        pivotPath.addEllipse(in: CGRect(origin: .zero, size: pivotLayer.frame.size))
        pivotLayer.path = pivotPath
        pivotLayer.fillColor = NSColor(white: 0.30, alpha: 1).cgColor
        pivotLayer.strokeColor = NSColor.black.withAlphaComponent(0.55).cgColor
        pivotLayer.lineWidth = 0.75

        // Квадрант: дуга хода рычага
        let slotPath = CGMutablePath()
        let steps = 18
        for i in 0...steps {
            let t = -LeverMetrics.throwAngle + 2 * LeverMetrics.throwAngle * CGFloat(i) / CGFloat(steps)
            let p = leverTipPoint(pivot: pivot, angle: t, radius: LeverMetrics.armLength)
            if i == 0 { slotPath.move(to: p) } else { slotPath.addLine(to: p) }
        }
        slotLayer.frame = CGRect(origin: .zero, size: b.size)
        slotLayer.path = slotPath
        slotLayer.fillColor = NSColor.clear.cgColor
        slotLayer.lineCap = .round
        slotLayer.lineWidth = 1.25

        // Упоры на краях хода
        let ticksPath = CGMutablePath()
        for side in [-1.0, 1.0] {
            let dir = CGPoint(x: sin(LeverMetrics.throwAngle * CGFloat(side)),
                              y: -cos(LeverMetrics.throwAngle * CGFloat(side)))
            ticksPath.move(to: CGPoint(x: pivot.x + dir.x * (LeverMetrics.armLength - 2.0),
                                       y: pivot.y + dir.y * (LeverMetrics.armLength - 2.0)))
            ticksPath.addLine(to: CGPoint(x: pivot.x + dir.x * (LeverMetrics.armLength + 2.0),
                                          y: pivot.y + dir.y * (LeverMetrics.armLength + 2.0)))
        }
        ticksLayer.frame = CGRect(origin: .zero, size: b.size)
        ticksLayer.path = ticksPath
        ticksLayer.fillColor = NSColor.clear.cgColor
        ticksLayer.lineCap = .round
        ticksLayer.lineWidth = 1.25

        // Рычаг и шар на конце
        armLayer.frame = CGRect(origin: .zero, size: b.size)
        armLayer.lineCap = .round
        armLayer.lineWidth = 3.0

        knobLayer.bounds = CGRect(x: 0, y: 0, width: LeverMetrics.knobSize, height: LeverMetrics.knobSize)
        let knobPath = CGMutablePath()
        knobPath.addEllipse(in: CGRect(origin: .zero, size: knobLayer.bounds.size))
        knobLayer.path = knobPath
        knobLayer.shadowColor = NSColor.black.cgColor
        knobLayer.shadowOpacity = 0.45
        knobLayer.shadowRadius = 1.5
        knobLayer.shadowOffset = CGSize(width: 0, height: -0.5)

        applyLeverState()
    }

    private func leverPivot(in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.width / 2, y: bounds.height - 4.5)
    }

    private func leverTipPoint(pivot: CGPoint, angle: CGFloat, radius: CGFloat) -> CGPoint {
        CGPoint(x: pivot.x + sin(angle) * radius, y: pivot.y - cos(angle) * radius)
    }

    private func targetDisplayID() -> CGDirectDisplayID {
        var count: UInt32 = 0
        var displays = [CGDirectDisplayID](repeating: 0, count: 8)
        if CGGetActiveDisplayList(8, &displays, &count) == .success {
            for i in 0..<Int(count) where CGDisplayIsBuiltin(displays[i]) != 0 {
                return displays[i]
            }
        }
        return CGMainDisplayID()
    }

    func update() {
        let did = targetDisplayID()
        guard let cur = CGDisplayCopyDisplayMode(did) else { return }
        let nextHiDPI = cur.pixelWidth > cur.width
        if lastIsHiDPI == nextHiDPI { return }
        lastIsHiDPI = nextHiDPI
        isHiDPI = nextHiDPI
        renderState(animated: false)
    }

    private func renderState(animated: Bool) {
        let applyVisuals = {
            self.applyLeverState()
            self.titleLabel.stringValue = self.isHiDPI ? "2x" : "1x"
            self.titleLabel.textColor = self.isHiDPI ? TBTheme.textPrimary : TBTheme.ok
            self.subLabel.textColor = self.isHiDPI ? TBTheme.textMuted : TBTheme.ok.withAlphaComponent(0.75)
            self.statusBar.layer?.backgroundColor = (self.isHiDPI ? TBTheme.hairline : TBTheme.ok).cgColor
        }
        if animated {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.14)
            applyVisuals()
            CATransaction.commit()
        } else {
            CATransaction.setDisableActions(true)
            applyVisuals()
            CATransaction.setDisableActions(false)
        }
    }

    private func applyLeverState() {
        let b = leverAreaView.bounds
        guard b.width > 0, b.height > 0 else { return }
        let pivot = leverPivot(in: b)
        let angle: CGFloat = isHiDPI ? LeverMetrics.throwAngle : -LeverMetrics.throwAngle
        let tip = leverTipPoint(pivot: pivot, angle: angle, radius: LeverMetrics.armLength)

        let armPath = CGMutablePath()
        armPath.move(to: CGPoint(x: pivot.x, y: pivot.y - 1.0))
        armPath.addLine(to: tip)

        let steel = TBTheme.textSecondary
        let ok = TBTheme.ok
        armLayer.path = armPath
        knobLayer.position = tip
        slotLayer.strokeColor = (isHiDPI ? steel.withAlphaComponent(0.30) : ok.withAlphaComponent(0.45)).cgColor
        ticksLayer.strokeColor = (isHiDPI ? steel.withAlphaComponent(0.50) : ok.withAlphaComponent(0.70)).cgColor
        armLayer.strokeColor = (isHiDPI ? steel : ok.withAlphaComponent(0.85)).cgColor
        knobLayer.fillColor = (isHiDPI ? TBTheme.textPrimary : ok).cgColor
    }

    @objc private func onTap() {
        let did = targetDisplayID()
        guard let cur = CGDisplayCopyDisplayMode(did) else { return }
        let opts = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(did, opts) as? [CGDisplayMode] else { return }
        let usable = modes.filter { $0.isUsableForDesktopGUI() }

        let currentlyHiDPI = cur.pixelWidth > cur.width
        let chosen: CGDisplayMode?

        if currentlyHiDPI {
            UserDefaults.standard.set(cur.width, forKey: Self.savedWKey)
            UserDefaults.standard.set(cur.height, forKey: Self.savedHKey)

            let loDPI = usable.filter { $0.pixelWidth == $0.width }
            if let exact = loDPI.first(where: { $0.width == cur.width && $0.height == cur.height }) {
                chosen = exact
            } else if let mode1440 = loDPI.first(where: { $0.width == 1440 && $0.height == 900 }) {
                chosen = mode1440
            } else {
                chosen = loDPI.min(by: { abs($0.width - 1440) < abs($1.width - 1440) })
            }
        } else {
            let savedW = UserDefaults.standard.integer(forKey: Self.savedWKey)
            let savedH = UserDefaults.standard.integer(forKey: Self.savedHKey)
            let hiDPI = usable.filter { $0.pixelWidth > $0.width }
            if savedW > 0, savedH > 0,
               let restored = hiDPI.first(where: { $0.width == savedW && $0.height == savedH }) {
                chosen = restored
            } else if let exact = hiDPI.first(where: { $0.width == cur.width && $0.height == cur.height }) {
                chosen = exact
            } else if let mode1440 = hiDPI.first(where: { $0.width == 1440 && $0.height == 900 }) {
                chosen = mode1440
            } else {
                chosen = hiDPI.min(by: { abs($0.width - 1440) < abs($1.width - 1440) })
            }
        }

        guard let targetMode = chosen else { return }
        var cfg: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg {
            CGConfigureDisplayWithDisplayMode(c, did, targetMode, nil)
            if CGCompleteDisplayConfiguration(c, .permanently) == .success {
                let nextHiDPI = targetMode.pixelWidth > targetMode.width
                isHiDPI = nextHiDPI
                lastIsHiDPI = nextHiDPI
                renderState(animated: true)
                ScreenHUDController.shared.show(
                    symbol: nextHiDPI ? "sparkles" : "bolt.fill",
                    value: nextHiDPI ? 1.0 : 0.5,
                    text: nextHiDPI ? "2x RETINA" : "1x FAST",
                    accent: nextHiDPI ? TBTheme.textPrimary : TBTheme.ok
                )
            }
        }
    }
}

// MARK: - Compact Storage + RAM Widget (Top: Disk, Bottom: RAM)

private final class StorageRamWidgetView: NSView {
    private let topIcon = NSImageView()
    private let topLabel = NSTextField(labelWithString: "0/0G")
    private let bottomIcon = NSImageView()
    private let bottomLabel = NSTextField(labelWithString: "0/0G")
    private let barBg = NSView()
    private let barFill = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)

        topIcon.image = NSImage(systemSymbolName: "internaldrive.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        topIcon.contentTintColor = TBTheme.textSecondary
        topIcon.imageScaling = .scaleProportionallyDown
        topIcon.translatesAutoresizingMaskIntoConstraints = false

        topLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        topLabel.textColor = TBTheme.textPrimary
        topLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topLabel.translatesAutoresizingMaskIntoConstraints = false

        bottomIcon.image = NSImage(systemSymbolName: "memorychip", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold))
        bottomIcon.contentTintColor = TBTheme.textSecondary
        bottomIcon.imageScaling = .scaleProportionallyDown
        bottomIcon.translatesAutoresizingMaskIntoConstraints = false

        bottomLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        bottomLabel.textColor = TBTheme.textPrimary
        bottomLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bottomLabel.translatesAutoresizingMaskIntoConstraints = false

        barBg.wantsLayer = true
        barBg.layer?.backgroundColor = TBTheme.hairline.cgColor
        barBg.translatesAutoresizingMaskIntoConstraints = false

        barFill.wantsLayer = true
        barFill.layer?.backgroundColor = TBTheme.ok.cgColor
        barFill.translatesAutoresizingMaskIntoConstraints = false

        addSubview(topIcon)
        addSubview(topLabel)
        addSubview(bottomIcon)
        addSubview(bottomLabel)
        addSubview(barBg)
        barBg.addSubview(barFill)

        let wConstraint = barFill.widthAnchor.constraint(equalToConstant: 0)
        self.fillWidthConstraint = wConstraint

        NSLayoutConstraint.activate([
            topIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            topIcon.centerYAnchor.constraint(equalTo: topLabel.centerYAnchor),
            topIcon.widthAnchor.constraint(equalToConstant: 10),
            topIcon.heightAnchor.constraint(equalToConstant: 10),

            topLabel.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            topLabel.leadingAnchor.constraint(equalTo: topIcon.trailingAnchor, constant: 4),
            topLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),

            bottomIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            bottomIcon.centerYAnchor.constraint(equalTo: bottomLabel.centerYAnchor),
            bottomIcon.widthAnchor.constraint(equalToConstant: 10),
            bottomIcon.heightAnchor.constraint(equalToConstant: 10),

            bottomLabel.topAnchor.constraint(equalTo: topLabel.bottomAnchor, constant: 1),
            bottomLabel.leadingAnchor.constraint(equalTo: bottomIcon.trailingAnchor, constant: 4),
            bottomLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            bottomLabel.bottomAnchor.constraint(equalTo: barBg.topAnchor, constant: -2),

            barBg.leadingAnchor.constraint(equalTo: leadingAnchor),
            barBg.trailingAnchor.constraint(equalTo: trailingAnchor),
            barBg.heightAnchor.constraint(equalToConstant: TBTheme.bottomBarHeight),
            barBg.bottomAnchor.constraint(equalTo: bottomAnchor),

            barFill.leadingAnchor.constraint(equalTo: barBg.leadingAnchor),
            barFill.topAnchor.constraint(equalTo: barBg.topAnchor),
            barFill.bottomAnchor.constraint(equalTo: barBg.bottomAnchor),
            wConstraint
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var lastCacheKey: String = ""

    func update(diskUsedGB: Double, diskTotalGB: Double, ramUsedGB: Double, ramTotalGB: Double, ramPercent: Double, swapUsedGB: Double, compressedGB: Double) {
        let key = "\(Int(diskUsedGB.rounded()))|\(Int((ramUsedGB * 10).rounded()))|\(Int(ramPercent.rounded()))|\(Int((swapUsedGB * 10).rounded()))|\(Int((compressedGB * 10).rounded()))"
        if key == lastCacheKey { return }
        lastCacheKey = key

        let f = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        let fBold = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .bold)

        let diskPct = diskTotalGB > 0 ? (diskUsedGB / diskTotalGB) * 100.0 : 0
        let top = NSMutableAttributedString(
            string: String(format: "%.0f/%.0fG · ", diskUsedGB, diskTotalGB),
            attributes: [.font: f, .foregroundColor: TBTheme.textPrimary]
        )
        top.append(NSAttributedString(
            string: String(format: "%.0f%%", diskPct),
            attributes: [.font: fBold, .foregroundColor: TBTheme.metricColor(for: diskPct)]
        ))
        topLabel.attributedStringValue = top

        let ramColor = TBTheme.metricColor(for: ramPercent)
        let bottom = NSMutableAttributedString(
            string: String(format: "%.1f/%.0fG · ", ramUsedGB, ramTotalGB),
            attributes: [.font: f, .foregroundColor: TBTheme.textPrimary]
        )
        bottom.append(NSAttributedString(
            string: String(format: "%.0f%%", ramPercent),
            attributes: [.font: fBold, .foregroundColor: ramColor]
        ))
        if swapUsedGB >= 0.1 {
            let swapColor = swapUsedGB >= 3.0 ? TBTheme.crit
                : (swapUsedGB >= 1.0 ? TBTheme.orange : TBTheme.textSecondary)
            bottom.append(NSAttributedString(
                string: String(format: " · S%.1f", swapUsedGB),
                attributes: [.font: f, .foregroundColor: swapColor]
            ))
        }
        if compressedGB >= 0.5 {
            bottom.append(NSAttributedString(
                string: String(format: " · Z%.1f", compressedGB),
                attributes: [.font: f, .foregroundColor: TBTheme.textSecondary]
            ))
        }
        bottomLabel.attributedStringValue = bottom

        barFill.layer?.backgroundColor = ramColor.cgColor
        let totalW = max(1, barBg.bounds.width)
        fillWidthConstraint?.constant = totalW * CGFloat(max(0, min(100, ramPercent)) / 100.0)
    }
}

// MARK: - Compact RAM Widget (Top: Used / Total GB, Bottom: % used)

private final class RamWidgetView: NSView {
    private let iconView = NSImageView()
    private let topLabel = NSTextField(labelWithString: "0/0G")
    private let bottomLabel = NSTextField(labelWithString: "0% used")
    private let barBg = NSView()
    private let barFill = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)

        iconView.image = NSImage(systemSymbolName: "memorychip", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold))
        iconView.contentTintColor = TBTheme.textSecondary
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        topLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        topLabel.textColor = TBTheme.textPrimary
        topLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topLabel.translatesAutoresizingMaskIntoConstraints = false

        bottomLabel.font = .monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        bottomLabel.textColor = TBTheme.textSecondary
        bottomLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bottomLabel.translatesAutoresizingMaskIntoConstraints = false

        barBg.wantsLayer = true
        barBg.layer?.backgroundColor = TBTheme.hairline.cgColor
        barBg.translatesAutoresizingMaskIntoConstraints = false

        barFill.wantsLayer = true
        barFill.layer?.backgroundColor = TBTheme.ok.cgColor
        barFill.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(topLabel)
        addSubview(bottomLabel)
        addSubview(barBg)
        barBg.addSubview(barFill)

        let wConstraint = barFill.widthAnchor.constraint(equalToConstant: 0)
        self.fillWidthConstraint = wConstraint

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -1),
            iconView.widthAnchor.constraint(equalToConstant: 11),
            iconView.heightAnchor.constraint(equalToConstant: 11),

            topLabel.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            topLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            topLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),

            bottomLabel.topAnchor.constraint(equalTo: topLabel.bottomAnchor, constant: 1),
            bottomLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            bottomLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            bottomLabel.bottomAnchor.constraint(equalTo: barBg.topAnchor, constant: -2),

            barBg.leadingAnchor.constraint(equalTo: leadingAnchor),
            barBg.trailingAnchor.constraint(equalTo: trailingAnchor),
            barBg.heightAnchor.constraint(equalToConstant: TBTheme.bottomBarHeight),
            barBg.bottomAnchor.constraint(equalTo: bottomAnchor),

            barFill.leadingAnchor.constraint(equalTo: barBg.leadingAnchor),
            barFill.topAnchor.constraint(equalTo: barBg.topAnchor),
            barFill.bottomAnchor.constraint(equalTo: barBg.bottomAnchor),
            wConstraint
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(usedGB: Double, totalGB: Double, percent: Double) {
        topLabel.stringValue = String(format: "%.1f / %.0f GB", usedGB, totalGB)
        let color = TBTheme.metricColor(for: percent)
        let f = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        let fBold = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .bold)
        let attr = NSMutableAttributedString(
            string: String(format: "%.0f%%", percent),
            attributes: [.font: fBold, .foregroundColor: color]
        )
        attr.append(NSAttributedString(string: " used", attributes: [.font: f, .foregroundColor: TBTheme.textSecondary]))
        bottomLabel.attributedStringValue = attr

        barFill.layer?.backgroundColor = color.cgColor
        let totalW = max(1, barBg.bounds.width)
        fillWidthConstraint?.constant = totalW * CGFloat(max(0, min(100, percent)) / 100.0)
    }
}

// MARK: - Metric Widget (Text + 2px Progress Bar)

private final class MetricWidgetView: NSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let barBg = NSView()
    private let barFill = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?

    init(title: String, symbol: String? = nil) {
        super.init(frame: .zero)
        TBTheme.styleSegment(self)

        iconView.image = symbol.flatMap {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
        }
        iconView.contentTintColor = TBTheme.textSecondary
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        label.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = TBTheme.textPrimary
        label.stringValue = title
        label.alignment = .center
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false

        barBg.wantsLayer = true
        barBg.layer?.backgroundColor = TBTheme.hairline.cgColor
        barBg.translatesAutoresizingMaskIntoConstraints = false

        barFill.wantsLayer = true
        barFill.layer?.backgroundColor = TBTheme.ok.cgColor
        barFill.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(label)
        addSubview(barBg)
        barBg.addSubview(barFill)

        let wConstraint = barFill.widthAnchor.constraint(equalToConstant: 0)
        self.fillWidthConstraint = wConstraint

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -1),
            iconView.widthAnchor.constraint(equalToConstant: symbol == nil ? 0 : 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),

            label.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: symbol == nil ? 2 : 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),

            barBg.leadingAnchor.constraint(equalTo: leadingAnchor),
            barBg.trailingAnchor.constraint(equalTo: trailingAnchor),
            barBg.heightAnchor.constraint(equalToConstant: TBTheme.bottomBarHeight),
            barBg.bottomAnchor.constraint(equalTo: bottomAnchor),

            barFill.leadingAnchor.constraint(equalTo: barBg.leadingAnchor),
            barFill.topAnchor.constraint(equalTo: barBg.topAnchor),
            barFill.bottomAnchor.constraint(equalTo: barBg.bottomAnchor),
            wConstraint
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(text: String, percent: Double) {
        label.stringValue = text
        let color = TBTheme.metricColor(for: percent)
        barFill.layer?.backgroundColor = color.cgColor
        let totalW = max(1, barBg.bounds.width)
        fillWidthConstraint?.constant = totalW * CGFloat(max(0, min(100, percent)) / 100.0)
    }
}

// MARK: - Fan Widget (Capsule + Icon + RPM)

private final class FanWidgetView: NSView {
    private let iconView = NSImageView()
    private let rpmLabel = NSTextField(labelWithString: "0")
    private let barBg = NSView()
    private let barFill = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)

        iconView.image = NSImage(systemSymbolName: "fanblades.fill", accessibilityDescription: nil)
        iconView.contentTintColor = TBTheme.textSecondary
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        rpmLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        rpmLabel.textColor = TBTheme.textPrimary
        rpmLabel.alignment = .center
        rpmLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        rpmLabel.translatesAutoresizingMaskIntoConstraints = false

        barBg.wantsLayer = true
        barBg.layer?.backgroundColor = TBTheme.hairline.cgColor
        barBg.translatesAutoresizingMaskIntoConstraints = false

        barFill.wantsLayer = true
        barFill.layer?.backgroundColor = TBTheme.ok.cgColor
        barFill.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(rpmLabel)
        addSubview(barBg)
        barBg.addSubview(barFill)

        let wConstraint = barFill.widthAnchor.constraint(equalToConstant: 0)
        self.fillWidthConstraint = wConstraint

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -1),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),

            rpmLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            rpmLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            rpmLabel.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),

            barBg.leadingAnchor.constraint(equalTo: leadingAnchor),
            barBg.trailingAnchor.constraint(equalTo: trailingAnchor),
            barBg.heightAnchor.constraint(equalToConstant: TBTheme.bottomBarHeight),
            barBg.bottomAnchor.constraint(equalTo: bottomAnchor),

            barFill.leadingAnchor.constraint(equalTo: barBg.leadingAnchor),
            barFill.topAnchor.constraint(equalTo: barBg.topAnchor),
            barFill.bottomAnchor.constraint(equalTo: barBg.bottomAnchor),
            wConstraint
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(rpm: Int) {
        rpmLabel.stringValue = "\(rpm)"
        let pct = min(100.0, max(0.0, Double(rpm) / 6500.0 * 100.0))
        let color = TBTheme.metricColor(for: pct)
        iconView.contentTintColor = pct > 65 ? color : TBTheme.textSecondary
        barFill.layer?.backgroundColor = color.cgColor
        let totalW = max(1, barBg.bounds.width)
        fillWidthConstraint?.constant = totalW * CGFloat(pct / 100.0)
    }
}

// MARK: - Battery Widget (Icon + Fill + %)

private final class BatteryWidgetView: NSView {
    private let bodyView = NSView()
    private let fillView = NSView()
    private let tipView = NSView()
    private let pctLabel = NSTextField(labelWithString: "100%")
    private var fillWidthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)
        widthAnchor.constraint(equalToConstant: 32).isActive = true

        bodyView.wantsLayer = true
        bodyView.layer?.borderColor = TBTheme.textSecondary.cgColor
        bodyView.layer?.borderWidth = 1.0
        bodyView.layer?.cornerRadius = 2.0
        bodyView.translatesAutoresizingMaskIntoConstraints = false

        fillView.wantsLayer = true
        fillView.layer?.backgroundColor = TBTheme.textPrimary.cgColor
        fillView.layer?.cornerRadius = 0.8
        fillView.translatesAutoresizingMaskIntoConstraints = false

        tipView.wantsLayer = true
        tipView.layer?.backgroundColor = TBTheme.textSecondary.cgColor
        tipView.layer?.cornerRadius = 0.8
        tipView.translatesAutoresizingMaskIntoConstraints = false

        pctLabel.font = .monospacedDigitSystemFont(ofSize: 8.0, weight: .semibold)
        pctLabel.textColor = TBTheme.textPrimary
        pctLabel.alignment = .center
        pctLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(bodyView)
        bodyView.addSubview(fillView)
        addSubview(tipView)
        addSubview(pctLabel)

        let wConstraint = fillView.widthAnchor.constraint(equalToConstant: 13)
        self.fillWidthConstraint = wConstraint

        NSLayoutConstraint.activate([
            bodyView.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            bodyView.centerXAnchor.constraint(equalTo: centerXAnchor, constant: -1),
            bodyView.widthAnchor.constraint(equalToConstant: 16),
            bodyView.heightAnchor.constraint(equalToConstant: 8.5),

            fillView.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor, constant: 1.5),
            fillView.topAnchor.constraint(equalTo: bodyView.topAnchor, constant: 1.5),
            fillView.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor, constant: -1.5),
            wConstraint,

            tipView.leadingAnchor.constraint(equalTo: bodyView.trailingAnchor, constant: 1),
            tipView.centerYAnchor.constraint(equalTo: bodyView.centerYAnchor),
            tipView.widthAnchor.constraint(equalToConstant: 1.5),
            tipView.heightAnchor.constraint(equalToConstant: 4),

            pctLabel.topAnchor.constraint(equalTo: bodyView.bottomAnchor, constant: 2),
            pctLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            pctLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            pctLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var lastBatteryState: (Int, Bool) = (-1, false)

    func update(percent: Int, isCharging: Bool, isPluggedIn: Bool) {
        let clamped = max(0, min(100, percent))
        if lastBatteryState.0 == clamped && lastBatteryState.1 == isCharging { return }
        lastBatteryState = (clamped, isCharging)
        let fillColor: NSColor
        if isCharging {
            fillColor = TBTheme.textPrimary
        } else if clamped <= 15 {
            fillColor = TBTheme.textMuted
        } else {
            fillColor = TBTheme.textSecondary
        }

        fillView.layer?.backgroundColor = fillColor.cgColor
        fillWidthConstraint?.constant = 13.0 * CGFloat(clamped) / 100.0
        pctLabel.stringValue = isCharging ? "\(clamped)%⚡" : "\(clamped)%"
        pctLabel.textColor = isCharging ? TBTheme.textPrimary : TBTheme.textSecondary
    }
}

// MARK: - Network Widget

private final class NetWidgetView: NSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "↓0 ↑0")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0x1C/255.0, green: 0x1C/255.0, blue: 0x1E/255.0, alpha: 1).cgColor
        layer?.cornerRadius = 8

        iconView.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
        iconView.contentTintColor = .systemBlue
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        label.textColor = NSColor(srgbRed: 0xF2/255.0, green: 0xF2/255.0, blue: 0xF7/255.0, alpha: 1)
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 12),
            iconView.heightAnchor.constraint(equalToConstant: 12),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    private static func makeOpenAIIcon(size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let cx = rect.midX
            let cy = rect.midY
            let r = size * 0.24
            ctx.setStrokeColor(NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1).cgColor)
            ctx.setLineWidth(1.35)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            for i in 0..<6 {
                let angle = CGFloat(i) * (.pi / 3.0)
                ctx.saveGState()
                ctx.translateBy(x: cx, y: cy)
                ctx.rotate(by: angle)
                let path = CGMutablePath()
                path.addRoundedRect(
                    in: CGRect(x: -r * 0.55, y: 0.6, width: r * 1.1, height: size * 0.38),
                    cornerWidth: r * 0.55,
                    cornerHeight: r * 0.55
                )
                ctx.addPath(path)
                ctx.strokePath()
                ctx.restoreGState()
            }
            return true
        }
        return img
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(downKBps: Double, upKBps: Double) {
        label.stringValue = "↓\(fmtSpeed(downKBps)) ↑\(fmtSpeed(upKBps))"
    }

    private func fmtSpeed(_ kbps: Double) -> String {
        if kbps >= 1024.0 {
            return String(format: "%.1fM", kbps / 1024.0)
        }
        return String(format: "%.0fK", kbps)
    }
}

// MARK: - Disk Widget (Top: Used / Total GB, Bottom: % used + 2px Bar)

private final class DiskWidgetView: NSView {
    private let iconView = NSImageView()
    private let topLabel = NSTextField(labelWithString: "0/0 GB")
    private let bottomLabel = NSTextField(labelWithString: "0% used")
    private let barBg = NSView()
    private let barFill = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)

        iconView.image = NSImage(systemSymbolName: "internaldrive.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold))
        iconView.contentTintColor = TBTheme.textSecondary
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        topLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        topLabel.textColor = TBTheme.textPrimary
        topLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topLabel.translatesAutoresizingMaskIntoConstraints = false

        bottomLabel.font = .monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        bottomLabel.textColor = TBTheme.textSecondary
        bottomLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bottomLabel.translatesAutoresizingMaskIntoConstraints = false

        barBg.wantsLayer = true
        barBg.layer?.backgroundColor = TBTheme.hairline.cgColor
        barBg.translatesAutoresizingMaskIntoConstraints = false

        barFill.wantsLayer = true
        barFill.layer?.backgroundColor = TBTheme.ok.cgColor
        barFill.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(topLabel)
        addSubview(bottomLabel)
        addSubview(barBg)
        barBg.addSubview(barFill)

        let wConstraint = barFill.widthAnchor.constraint(equalToConstant: 0)
        self.fillWidthConstraint = wConstraint

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -1),
            iconView.widthAnchor.constraint(equalToConstant: 11),
            iconView.heightAnchor.constraint(equalToConstant: 11),

            topLabel.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            topLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            topLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),

            bottomLabel.topAnchor.constraint(equalTo: topLabel.bottomAnchor, constant: 1),
            bottomLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            bottomLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            bottomLabel.bottomAnchor.constraint(equalTo: barBg.topAnchor, constant: -2),

            barBg.leadingAnchor.constraint(equalTo: leadingAnchor),
            barBg.trailingAnchor.constraint(equalTo: trailingAnchor),
            barBg.heightAnchor.constraint(equalToConstant: TBTheme.bottomBarHeight),
            barBg.bottomAnchor.constraint(equalTo: bottomAnchor),

            barFill.leadingAnchor.constraint(equalTo: barBg.leadingAnchor),
            barFill.topAnchor.constraint(equalTo: barBg.topAnchor),
            barFill.bottomAnchor.constraint(equalTo: barBg.bottomAnchor),
            wConstraint
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(usedGB: Double, totalGB: Double) {
        topLabel.stringValue = String(format: "%.0f / %.0f GB", usedGB, totalGB)
        let pct = totalGB > 0 ? (usedGB / totalGB) * 100.0 : 0
        let freeGB = max(0, totalGB - usedGB)
        let color = TBTheme.metricColor(for: pct)
        let f = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        let fBold = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .bold)
        let attr = NSMutableAttributedString(
            string: String(format: "%.0f%%", pct),
            attributes: [.font: fBold, .foregroundColor: color]
        )
        attr.append(NSAttributedString(
            string: String(format: " · %.0fG free", freeGB),
            attributes: [.font: f, .foregroundColor: TBTheme.textSecondary]
        ))
        bottomLabel.attributedStringValue = attr

        barFill.layer?.backgroundColor = color.cgColor
        let totalW = max(1, barBg.bounds.width)
        fillWidthConstraint?.constant = totalW * CGFloat(max(0, min(100, pct)) / 100.0)
    }
}

// MARK: - On-Screen HUD Overlay (Volume / Brightness / Keyboard)

private final class ScreenHUDController {
    static let shared = ScreenHUDController()

    private var panel: NSPanel?
    private let iconView = NSImageView()
    private let pctLabel = NSTextField(labelWithString: "50%")
    private let detailLabel = NSTextField(labelWithString: "")
    private let barBg = NSView()
    private let barFill = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?
    private var hideWorkItem: DispatchWorkItem?

    private func ensurePanel() -> NSPanel {
        if let p = panel { return p }
        let w: CGFloat = 180
        let h: CGFloat = 158
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: w, height: h),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .screenSaver
        p.ignoresMouseEvents = true
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let root = NSView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 0x14/255.0, green: 0x14/255.0, blue: 0x18/255.0, alpha: 0.92).cgColor
        root.layer?.cornerRadius = 16
        root.layer?.borderWidth = 1
        root.layer?.borderColor = TBTheme.hairline.cgColor

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        pctLabel.font = .monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        pctLabel.textColor = TBTheme.textPrimary
        pctLabel.alignment = .center
        pctLabel.lineBreakMode = .byTruncatingTail
        pctLabel.translatesAutoresizingMaskIntoConstraints = false

        barBg.wantsLayer = true
        barBg.layer?.backgroundColor = TBTheme.hairline.cgColor
        barBg.layer?.cornerRadius = 3
        barBg.translatesAutoresizingMaskIntoConstraints = false

        barFill.wantsLayer = true
        barFill.layer?.backgroundColor = TBTheme.textPrimary.cgColor
        barFill.layer?.cornerRadius = 3
        barFill.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        detailLabel.textColor = TBTheme.textSecondary
        detailLabel.alignment = .center
        detailLabel.maximumNumberOfLines = 2
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.isHidden = true
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(iconView)
        root.addSubview(pctLabel)
        root.addSubview(detailLabel)
        root.addSubview(barBg)
        barBg.addSubview(barFill)

        let wc = barFill.widthAnchor.constraint(equalTo: barBg.widthAnchor, multiplier: 0.001)
        self.fillWidthConstraint = wc

        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            iconView.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 44),
            iconView.heightAnchor.constraint(equalToConstant: 44),

            pctLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 8),
            pctLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            pctLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            detailLabel.topAnchor.constraint(equalTo: pctLabel.bottomAnchor, constant: 4),
            detailLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            detailLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),

            barBg.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            barBg.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            barBg.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -18),
            barBg.heightAnchor.constraint(equalToConstant: 6),

            barFill.leadingAnchor.constraint(equalTo: barBg.leadingAnchor),
            barFill.topAnchor.constraint(equalTo: barBg.topAnchor),
            barFill.bottomAnchor.constraint(equalTo: barBg.bottomAnchor),
            wc
        ])

        p.contentView = root
        self.panel = p
        return p
    }

    func show(symbol: String, value: Float, text: String, accent: NSColor,
              detail: String? = nil, duration: TimeInterval = 0.9) {
        let p = ensurePanel()
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let sf = screen.visibleFrame
            let x = sf.midX - p.frame.width / 2
            let y = sf.minY + 120
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }

        let clamped = max(0.0, min(1.0, value))
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 36, weight: .regular))
        iconView.contentTintColor = accent
        pctLabel.stringValue = text
        pctLabel.textColor = TBTheme.textPrimary
        detailLabel.stringValue = detail ?? ""
        detailLabel.isHidden = (detail == nil)
        barFill.layer?.backgroundColor = accent.cgColor
        // Ширина привязана к треку, а не к зашитым 140 pt: иначе на 100 %
        // полоска недотягивает до края, если трек оказался другого размера.
        if let old = fillWidthConstraint {
            barBg.removeConstraint(old)
        }
        let width = barFill.widthAnchor.constraint(equalTo: barBg.widthAnchor,
                                                   multiplier: max(0.001, CGFloat(clamped)))
        width.isActive = true
        fillWidthConstraint = width

        p.alphaValue = 1.0
        p.orderFrontRegardless()

        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.panel?.orderOut(nil)
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: item)
    }
}

// MARK: - Full-Size Touch Scrub Button (Tap: Action, Drag: Scrub Value + OSD)

private final class TouchScrubButtonView: NSView {
    private var getValue: () -> Float = { 0 }
    private var setValue: (Float) -> Void = { _ in }
    private var isMutedOrOff: () -> Bool = { false }
    private var symbolForState: (Float, Bool) -> String = { _, _ in "circle" }
    private var hudSymbolForState: (Float, Bool) -> String = { _, _ in "circle" }
    private var tintForState: (Float, Bool) -> NSColor = { _, _ in TBTheme.textPrimary }
    private var offText: String = "OFF"
    private var valueText: (Float) -> String = { "\(Int(($0 * 100).rounded()))%" }
    private var scrubDistance: CGFloat = 69.0
    private var onTapAction: (() -> Void)?

    private let iconView = NSImageView()
    private let pctLabel = NSTextField(labelWithString: "50%")
    private var startVal: Float = 0.5

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)
        widthAnchor.constraint(equalToConstant: 34).isActive = true
        allowedTouchTypes = [.direct]

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        pctLabel.font = .monospacedDigitSystemFont(ofSize: 8.0, weight: .semibold)
        pctLabel.alignment = .center
        pctLabel.textColor = TBTheme.textSecondary
        pctLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(pctLabel)

        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            pctLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 1),
            pctLabel.leadingAnchor.constraint(equalTo: leadingAnchor),
            pctLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
            pctLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(onTap))
        click.allowedTouchTypes = [.direct]
        addGestureRecognizer(click)

        let pan = NSPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.allowedTouchTypes = [.direct]
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        getValue: @escaping () -> Float,
        setValue: @escaping (Float) -> Void,
        isMutedOrOff: @escaping () -> Bool,
        symbolForState: @escaping (Float, Bool) -> String,
        hudSymbolForState: @escaping (Float, Bool) -> String,
        tintForState: @escaping (Float, Bool) -> NSColor,
        offText: String,
        scrubDistance: CGFloat = 69.0,
        valueText: ((Float) -> String)? = nil,
        onTap: @escaping () -> Void
    ) {
        self.getValue = getValue
        self.setValue = setValue
        self.isMutedOrOff = isMutedOrOff
        self.symbolForState = symbolForState
        self.hudSymbolForState = hudSymbolForState
        self.tintForState = tintForState
        self.offText = offText
        self.scrubDistance = scrubDistance
        if let valueText = valueText { self.valueText = valueText }
        self.onTapAction = onTap
        update()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    @objc private func onTap() {
        onTapAction?()
    }

    @objc private func onPan(_ gr: NSPanGestureRecognizer) {
        switch gr.state {
        case .began:
            startVal = getValue()
            layer?.backgroundColor = TBTheme.surfaceRaised.cgColor
            showHUD(for: startVal)
        case .changed:
            let dx = gr.translation(in: self).x
            let next = max(0.0, min(1.0, startVal + Float(dx / scrubDistance)))
            setValue(next)
            update()
            pctLabel.textColor = TBTheme.textPrimary
            showHUD(for: next)
        case .ended, .cancelled, .failed:
            layer?.backgroundColor = TBTheme.surface.cgColor
            update()
        default:
            break
        }
    }

    private func showHUD(for val: Float) {
        let off = isMutedOrOff()
        ScreenHUDController.shared.show(
            symbol: hudSymbolForState(val, off),
            value: off ? 0 : val,
            text: off ? offText : valueText(val),
            accent: tintForState(val, off)
        )
    }

    private var lastRenderedKey: String = ""

    func update() {
        let val = getValue()
        let off = isMutedOrOff()
        let sym = symbolForState(val, off)
        let text = off ? offText : valueText(val)
        let key = "\(sym)|\(text)|\(off)"
        if key == lastRenderedKey { return }
        lastRenderedKey = key

        iconView.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .medium))
        iconView.contentTintColor = tintForState(val, off)
        pctLabel.stringValue = text
        pctLabel.textColor = (off && offText == "MUTE") ? TBTheme.crit : TBTheme.textPrimary
    }
}

// MARK: - Combined Compact Battery + Clock Widget (Left: HH:mm:ss / dd.MM.yy, Right: % / Battery)

private final class BatteryClockWidgetView: NSView {
    private let timeLabel = NSTextField(labelWithString: "00:00:00")
    private let dateLabel = NSTextField(labelWithString: "01.01.26")
    private let pctLabel = NSTextField(labelWithString: "100%")
    private let bodyView = NSView()
    private let fillView = NSView()
    private let tipView = NSView()
    private var fillWidthConstraint: NSLayoutConstraint?

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd.MM.yy"
        return f
    }()

    private var lastSecond: Int = -1
    private var lastBatState: (Int, Bool) = (-1, false)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        timeLabel.textColor = TBTheme.textPrimary
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        dateLabel.font = .monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
        dateLabel.textColor = TBTheme.textSecondary
        dateLabel.translatesAutoresizingMaskIntoConstraints = false

        pctLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        pctLabel.textColor = TBTheme.textPrimary
        pctLabel.alignment = .right
        pctLabel.translatesAutoresizingMaskIntoConstraints = false

        bodyView.wantsLayer = true
        bodyView.layer?.borderColor = TBTheme.textSecondary.cgColor
        bodyView.layer?.borderWidth = 1.0
        bodyView.layer?.cornerRadius = 2.0
        bodyView.translatesAutoresizingMaskIntoConstraints = false

        fillView.wantsLayer = true
        fillView.layer?.backgroundColor = TBTheme.ok.cgColor
        fillView.layer?.cornerRadius = 1.0
        fillView.translatesAutoresizingMaskIntoConstraints = false

        tipView.wantsLayer = true
        tipView.layer?.backgroundColor = TBTheme.textSecondary.cgColor
        tipView.layer?.cornerRadius = 0.8
        tipView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(timeLabel)
        addSubview(dateLabel)
        addSubview(pctLabel)
        addSubview(bodyView)
        bodyView.addSubview(fillView)
        addSubview(tipView)

        let wc = fillView.widthAnchor.constraint(equalToConstant: 18)
        self.fillWidthConstraint = wc

        NSLayoutConstraint.activate([
            timeLabel.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            timeLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),

            dateLabel.topAnchor.constraint(equalTo: timeLabel.bottomAnchor, constant: 1),
            dateLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            dateLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),

            pctLabel.centerYAnchor.constraint(equalTo: timeLabel.centerYAnchor),
            pctLabel.leadingAnchor.constraint(equalTo: timeLabel.trailingAnchor, constant: 7),
            pctLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            pctLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),

            bodyView.centerYAnchor.constraint(equalTo: dateLabel.centerYAnchor),
            bodyView.trailingAnchor.constraint(equalTo: tipView.leadingAnchor, constant: -1),
            bodyView.widthAnchor.constraint(equalToConstant: 22),
            bodyView.heightAnchor.constraint(equalToConstant: 9),

            fillView.leadingAnchor.constraint(equalTo: bodyView.leadingAnchor, constant: 1.5),
            fillView.topAnchor.constraint(equalTo: bodyView.topAnchor, constant: 1.5),
            fillView.bottomAnchor.constraint(equalTo: bodyView.bottomAnchor, constant: -1.5),
            wc,

            tipView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            tipView.centerYAnchor.constraint(equalTo: bodyView.centerYAnchor),
            tipView.widthAnchor.constraint(equalToConstant: 2),
            tipView.heightAnchor.constraint(equalToConstant: 4)
        ])

        update(percent: 100, isCharging: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(percent: Int, isCharging: Bool) {
        let now = Date()
        let sec = Int(now.timeIntervalSince1970)
        if sec != lastSecond {
            lastSecond = sec
            timeLabel.stringValue = timeFormatter.string(from: now)
            dateLabel.stringValue = dateFormatter.string(from: now)
        }

        let clamped = max(0, min(100, percent))
        if lastBatState.0 != clamped || lastBatState.1 != isCharging {
            lastBatState = (clamped, isCharging)
            let color: NSColor
            if isCharging {
                color = TBTheme.warn
            } else if clamped <= 20 {
                color = TBTheme.crit
            } else if clamped <= 45 {
                color = TBTheme.warn
            } else {
                color = TBTheme.ok
            }
            fillView.layer?.backgroundColor = color.cgColor
            fillWidthConstraint?.constant = 19.0 * CGFloat(clamped) / 100.0
            pctLabel.stringValue = isCharging ? "\(clamped)%⚡" : "\(clamped)%"
            pctLabel.textColor = isCharging ? TBTheme.warn : TBTheme.textPrimary
        }
    }
}

// MARK: - Clock Widget (Top: HH:mm:ss, Bottom: dd.MM.yy)

private final class ClockWidgetView: NSView {
    private let timeLabel = NSTextField(labelWithString: "00:00:00")
    private let dateLabel = NSTextField(labelWithString: "01.01.26")
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd.MM.yy"
        return f
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10.0, weight: .semibold)
        timeLabel.alignment = .center
        timeLabel.textColor = TBTheme.textPrimary
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        dateLabel.font = .monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        dateLabel.alignment = .center
        dateLabel.textColor = TBTheme.textSecondary
        dateLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(timeLabel)
        addSubview(dateLabel)
        NSLayoutConstraint.activate([
            timeLabel.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            timeLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),

            dateLabel.topAnchor.constraint(equalTo: timeLabel.bottomAnchor, constant: 0),
            dateLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            dateLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            dateLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
        update()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var lastSecond: Int = -1

    func update() {
        let now = Date()
        let sec = Int(now.timeIntervalSince1970)
        if sec == lastSecond { return }
        lastSecond = sec
        timeLabel.stringValue = timeFormatter.string(from: now)
        dateLabel.stringValue = dateFormatter.string(from: now)
    }
}

// MARK: - Input Source Widget (RU/EN)

private final class InputSourceWidgetView: NSButton {
    private var notifObserver: NSObjectProtocol?

    override var intrinsicContentSize: NSSize {
        let textWidth = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 15)]).width
        return NSSize(width: ceil(textWidth) + 10, height: TBTheme.barHeight)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        TBTheme.styleSegment(self)
        font = .systemFont(ofSize: 15)
        target = self
        action = #selector(onTap)
        update()

        notifObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.update()
        }
    }

    deinit {
        if let obs = notifObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update() {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else {
            if title != "🇺🇸" {
                title = "🇺🇸"
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
            return
        }
        let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
        let nextTitle: String
        if id.lowercased().contains("russian") {
            nextTitle = "🇷🇺"
        } else if id.lowercased().contains("abc") || id.lowercased().contains("us") || id.lowercased().contains("english") {
            nextTitle = "🇺🇸"
        } else {
            nextTitle = String(id.split(separator: ".").last?.prefix(2) ?? "🇺🇸").uppercased()
        }
        if title != nextTitle {
            title = nextTitle
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    @objc private func onTap() {
        let filter = [kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
              let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return }
        let enabled = list.filter { src in
            guard let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled) else { return false }
            return Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue() == kCFBooleanTrue
        }
        guard enabled.count > 1,
              let curPtr = TISGetInputSourceProperty(current, kTISPropertyInputSourceID) else { return }
        let curId = Unmanaged<CFString>.fromOpaque(curPtr).takeUnretainedValue() as String
        if let idx = enabled.firstIndex(where: {
            guard let p = TISGetInputSourceProperty($0, kTISPropertyInputSourceID) else { return false }
            return (Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String) == curId
        }) {
            let next = enabled[(idx + 1) % enabled.count]
            TISSelectInputSource(next)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.update()
            }
        }
    }
}

// MARK: - Pomodoro Widget (25:00)

private final class PomodoroWidgetView: NSButton {
    private var remaining = 25 * 60
    private var isRunning = false
    private var timer: Timer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0x1C/255.0, green: 0x1C/255.0, blue: 0x1E/255.0, alpha: 1).cgColor
        layer?.cornerRadius = 8
        font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        imagePosition = .imageLeading
        contentTintColor = NSColor(srgbRed: 0xF2/255.0, green: 0xF2/255.0, blue: 0xF7/255.0, alpha: 1)
        target = self
        action = #selector(onTap)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 26).isActive = true
        widthAnchor.constraint(greaterThanOrEqualToConstant: 70).isActive = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        refreshTitle()
    }

    private static func makeOpenAIIcon(size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let cx = rect.midX
            let cy = rect.midY
            let r = size * 0.24
            ctx.setStrokeColor(NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1).cgColor)
            ctx.setLineWidth(1.35)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            for i in 0..<6 {
                let angle = CGFloat(i) * (.pi / 3.0)
                ctx.saveGState()
                ctx.translateBy(x: cx, y: cy)
                ctx.rotate(by: angle)
                let path = CGMutablePath()
                path.addRoundedRect(
                    in: CGRect(x: -r * 0.55, y: 0.6, width: r * 1.1, height: size * 0.38),
                    cornerWidth: r * 0.55,
                    cornerHeight: r * 0.55
                )
                ctx.addPath(path)
                ctx.strokePath()
                ctx.restoreGState()
            }
            return true
        }
        return img
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func onTap() {
        isRunning.toggle()
        if isRunning {
            contentTintColor = .systemOrange
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                if self.remaining > 0 {
                    self.remaining -= 1
                } else {
                    NSSound.beep()
                    self.isRunning = false
                    self.timer?.invalidate()
                    self.timer = nil
                    self.remaining = 25 * 60
                    self.contentTintColor = NSColor(srgbRed: 0xF2/255.0, green: 0xF2/255.0, blue: 0xF7/255.0, alpha: 1)
                }
                self.refreshTitle()
            }
        } else {
            timer?.invalidate()
            timer = nil
            contentTintColor = .systemYellow
        }
    }

    private func refreshTitle() {
        title = String(format: "%02d:%02d", remaining / 60, remaining % 60)
    }
}

// MARK: - Caffeine Widget (Prevent Sleep)

// MARK: - Wattage Widget (W)

private final class WattageWidgetView: NSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "0.0W")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0x1C/255.0, green: 0x1C/255.0, blue: 0x1E/255.0, alpha: 1).cgColor
        layer?.cornerRadius = 8

        iconView.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)
        iconView.contentTintColor = .systemYellow
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        label.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        label.textColor = NSColor(srgbRed: 0xF2/255.0, green: 0xF2/255.0, blue: 0xF7/255.0, alpha: 1)
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 11),
            iconView.heightAnchor.constraint(equalToConstant: 12),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 3),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    private static func makeOpenAIIcon(size: CGFloat) -> NSImage {
        let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let cx = rect.midX
            let cy = rect.midY
            let r = size * 0.24
            ctx.setStrokeColor(NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1).cgColor)
            ctx.setLineWidth(1.35)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            for i in 0..<6 {
                let angle = CGFloat(i) * (.pi / 3.0)
                ctx.saveGState()
                ctx.translateBy(x: cx, y: cy)
                ctx.rotate(by: angle)
                let path = CGMutablePath()
                path.addRoundedRect(
                    in: CGRect(x: -r * 0.55, y: 0.6, width: r * 1.1, height: size * 0.38),
                    cornerWidth: r * 0.55,
                    cornerHeight: r * 0.55
                )
                ctx.addPath(path)
                ctx.strokePath()
                ctx.restoreGState()
            }
            return true
        }
        return img
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(watts: Double) {
        label.stringValue = String(format: "%.1fW", watts)
    }
}

// MARK: - Power Menu (Keyboard Arrows + Enter + Esc + Mouse)

private struct GraphiteMenuItem {
    let title: String
    let symbol: String
    let accent: NSColor?
    let isActive: Bool
    let action: () -> Void
}

private final class GraphitePopupMenu {
    static let shared = GraphitePopupMenu()

    private var window: NSPanel?
    private var items: [GraphiteMenuItem] = []
    private var rows: [(container: NSView, icon: NSImageView, title: NSTextField, keycap: NSTextField)] = []
    private var selectedIndex = 0
    private var keyMonitor: Any?
    private var clickMonitor: Any?

    func show(items: [GraphiteMenuItem], width: CGFloat = 248, initialIndex: Int = 0) {
        if window != nil {
            close()
            return
        }
        self.items = items
        self.selectedIndex = max(0, min(items.count - 1, initialIndex))

        let rowH: CGFloat = 36
        let h: CGFloat = 8 + CGFloat(items.count) * rowH + CGFloat(max(0, items.count - 1)) * 4 + 28
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: h),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let bg = NSView(frame: NSRect(x: 0, y: 0, width: width, height: h))
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor(srgbRed: 0x14/255.0, green: 0x14/255.0, blue: 0x18/255.0, alpha: 0.94).cgColor
        bg.layer?.cornerRadius = 16
        bg.layer?.borderWidth = 1
        bg.layer?.borderColor = TBTheme.hairline.cgColor
        panel.contentView = bg

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: bg.topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -8)
        ])

        rows.removeAll()
        for (idx, item) in items.enumerated() {
            let rowView = NSView()
            rowView.wantsLayer = true
            rowView.layer?.cornerRadius = 8
            rowView.translatesAutoresizingMaskIntoConstraints = false
            rowView.heightAnchor.constraint(equalToConstant: rowH).isActive = true
            rowView.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(onRowClick(_:))))

            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
            icon.imageScaling = .scaleProportionallyDown
            icon.translatesAutoresizingMaskIntoConstraints = false

            let labelText = item.isActive ? "\(item.title)  ✓" : item.title
            let title = NSTextField(labelWithString: labelText)
            title.font = .systemFont(ofSize: 13, weight: .medium)
            title.textColor = TBTheme.textPrimary
            title.translatesAutoresizingMaskIntoConstraints = false

            let keycap = NSTextField(labelWithString: "\(idx + 1)")
            keycap.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
            keycap.textColor = TBTheme.textMuted
            keycap.alignment = .center
            keycap.wantsLayer = true
            keycap.layer?.backgroundColor = NSColor(srgbRed: 0x1F/255.0, green: 0x1F/255.0, blue: 0x25/255.0, alpha: 1).cgColor
            keycap.layer?.cornerRadius = 4
            keycap.translatesAutoresizingMaskIntoConstraints = false

            rowView.addSubview(icon)
            rowView.addSubview(title)
            rowView.addSubview(keycap)
            stack.addArrangedSubview(rowView)
            NSLayoutConstraint.activate([
                rowView.widthAnchor.constraint(equalTo: stack.widthAnchor),
                icon.leadingAnchor.constraint(equalTo: rowView.leadingAnchor, constant: 12),
                icon.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
                title.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
                keycap.trailingAnchor.constraint(equalTo: rowView.trailingAnchor, constant: -10),
                keycap.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
                keycap.widthAnchor.constraint(equalToConstant: 18),
                keycap.heightAnchor.constraint(equalToConstant: 18)
            ])
            rows.append((rowView, icon, title, keycap))
        }

        let footer = NSTextField(labelWithString: "↑↓ выбор  ·  ↵ подтвердить  ·  Esc")
        footer.font = .systemFont(ofSize: 10, weight: .regular)
        footer.textColor = TBTheme.textMuted
        footer.alignment = .center
        footer.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(footer)
        NSLayoutConstraint.activate([
            footer.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 6),
            footer.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 8),
            footer.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -8),
            footer.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -8)
        ])

        updateSelection()

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - width / 2, y: f.midY - h / 2))
        }

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        self.window = panel

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            guard let self = self else { return ev }
            switch ev.keyCode {
            case 126:
                self.selectedIndex = (self.selectedIndex - 1 + self.items.count) % self.items.count
                self.updateSelection()
                return nil
            case 125:
                self.selectedIndex = (self.selectedIndex + 1) % self.items.count
                self.updateSelection()
                return nil
            case 18, 19, 20, 21, 23: // 1..5
                let map = [18: 0, 19: 1, 20: 2, 21: 3, 23: 4]
                if let idx = map[Int(ev.keyCode)], idx < self.items.count {
                    self.trigger(index: idx)
                    return nil
                }
                return ev
            case 36, 76:
                self.trigger(index: self.selectedIndex)
                return nil
            case 53:
                self.close()
                return nil
            default:
                return ev
            }
        }

        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.close()
        }
    }

    private func updateSelection() {
        let activeBorder = NSColor(srgbRed: 0x3F/255.0, green: 0x3F/255.0, blue: 0x46/255.0, alpha: 1).cgColor
        for (i, row) in rows.enumerated() {
            let sel = (i == selectedIndex)
            let accent = items[i].accent
            row.container.layer?.backgroundColor = sel ? TBTheme.surfaceRaised.cgColor : NSColor.clear.cgColor
            row.container.layer?.borderWidth = sel ? 1 : 0
            row.container.layer?.borderColor = sel ? activeBorder : nil
            row.icon.contentTintColor = accent ?? (sel ? TBTheme.textPrimary : TBTheme.textSecondary)
            row.title.textColor = sel ? TBTheme.textPrimary : TBTheme.textSecondary
            row.keycap.stringValue = sel ? "↵" : "\(i + 1)"
            row.keycap.textColor = sel ? TBTheme.textPrimary : TBTheme.textMuted
        }
    }

    @objc private func onRowClick(_ gr: NSClickGestureRecognizer) {
        guard let v = gr.view,
              let idx = rows.firstIndex(where: { $0.container === v }) else { return }
        trigger(index: idx)
    }

    private func trigger(index: Int) {
        guard index >= 0 && index < items.count else { return }
        let action = items[index].action
        close()
        action()
    }

    func close() {
        if let m = keyMonitor {
            NSEvent.removeMonitor(m)
            keyMonitor = nil
        }
        if let cm = clickMonitor {
            NSEvent.removeMonitor(cm)
            clickMonitor = nil
        }
        window?.orderOut(nil)
        window = nil
        rows.removeAll()
        items.removeAll()
    }
}

private final class PowerMenuController {
    static let shared = PowerMenuController()

    private let items: [GraphiteMenuItem] = [
        GraphiteMenuItem(title: "Заблокировать", symbol: "lock.fill", accent: nil, isActive: false) {
            let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY)
            if let sym = dlsym(handle, "SACLockScreenImmediate") {
                unsafeBitCast(sym, to: (@convention(c) () -> Void).self)()
            }
        },
        GraphiteMenuItem(title: "Сон", symbol: "moon.fill", accent: nil, isActive: false) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["sleepnow"]
            try? p.run()
        },
        GraphiteMenuItem(title: "Перезагрузка", symbol: "arrow.clockwise", accent: TBTheme.warn, isActive: false) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "tell application \"System Events\" to restart"]
            try? p.run()
        },
        GraphiteMenuItem(title: "Выключить", symbol: "power", accent: TBTheme.crit, isActive: false) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "tell application \"System Events\" to shut down"]
            try? p.run()
        }
    ]

    func show() {
        GraphitePopupMenu.shared.show(items: items, width: 248, initialIndex: 0)
    }
}

// MARK: - Unified AI Limits Widget (Top: Antigravity, Bottom: Codex)

private final class AILimitsWidgetView: NSView {
    private let topIcon = NSImageView()
    private let topLabel = NSTextField(labelWithString: "5h. --, 7d. --")
    private let bottomIcon = NSImageView()
    private let bottomLabel = NSTextField(labelWithString: "5h. --, 7d. --")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        TBTheme.styleSegment(self)

        topIcon.image = Self.makeGeminiIcon(size: 11)
        topIcon.imageScaling = .scaleProportionallyDown
        topIcon.translatesAutoresizingMaskIntoConstraints = false

        topLabel.font = .monospacedDigitSystemFont(ofSize: 9.0, weight: .semibold)
        topLabel.textColor = TBTheme.textPrimary
        topLabel.translatesAutoresizingMaskIntoConstraints = false

        bottomIcon.image = Self.makeOpenAIIcon(size: 11)
        bottomIcon.imageScaling = .scaleProportionallyDown
        bottomIcon.translatesAutoresizingMaskIntoConstraints = false

        bottomLabel.font = .monospacedDigitSystemFont(ofSize: 9.0, weight: .semibold)
        bottomLabel.textColor = TBTheme.textSecondary
        bottomLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(topIcon)
        addSubview(topLabel)
        addSubview(bottomIcon)
        addSubview(bottomLabel)

        NSLayoutConstraint.activate([
            topIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            topIcon.centerYAnchor.constraint(equalTo: topLabel.centerYAnchor),
            topIcon.widthAnchor.constraint(equalToConstant: 10),
            topIcon.heightAnchor.constraint(equalToConstant: 10),

            topLabel.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            topLabel.leadingAnchor.constraint(equalTo: topIcon.trailingAnchor, constant: 4),
            topLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),

            bottomIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            bottomIcon.centerYAnchor.constraint(equalTo: bottomLabel.centerYAnchor),
            bottomIcon.widthAnchor.constraint(equalToConstant: 10),
            bottomIcon.heightAnchor.constraint(equalToConstant: 10),

            bottomLabel.topAnchor.constraint(equalTo: topLabel.bottomAnchor, constant: 1),
            bottomLabel.leadingAnchor.constraint(equalTo: bottomIcon.trailingAnchor, constant: 4),
            bottomLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            bottomLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Configurable local token budgets for estimating Antigravity % left
    private static let agy5hTokenBudget: Double = 3_000_000
    private static let agy7dTokenBudget: Double = 30_000_000

    func update(codex5hUsed: Double?, codex7dUsed: Double?, agy5hTokens: Int, agy7dTokens: Int) {
        let agy5Left = max(0, min(100, 100.0 - (Double(agy5hTokens) / Self.agy5hTokenBudget) * 100.0))
        let agy7Left = max(0, min(100, 100.0 - (Double(agy7dTokens) / Self.agy7dTokenBudget) * 100.0))
        topLabel.attributedStringValue = Self.formatQuotaLine(left5: agy5Left, left7: agy7Left)

        let c5Left = codex5hUsed.map { max(0, min(100, 100 - $0)) }
        let c7Left = codex7dUsed.map { max(0, min(100, 100 - $0)) }
        bottomLabel.attributedStringValue = Self.formatQuotaLine(left5: c5Left, left7: c7Left)
    }

    private static func formatQuotaLine(left5: Double?, left7: Double?) -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .semibold)
        let numFont = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .bold)
        let baseAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: TBTheme.textPrimary]
        let mutedAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: TBTheme.textSecondary]

        let result = NSMutableAttributedString()
        let entries: [(prefix: String, value: Double?)] = [("5h. ", left5), ("7d. ", left7)]

        for (i, entry) in entries.enumerated() {
            if i > 0 {
                result.append(NSAttributedString(string: ", ", attributes: mutedAttrs))
            }
            result.append(NSAttributedString(string: entry.prefix, attributes: baseAttrs))
            if let v = entry.value {
                let pctColor = TBTheme.quotaLeftColor(for: v)
                result.append(NSAttributedString(
                    string: String(format: "%.0f%%", v),
                    attributes: [.font: numFont, .foregroundColor: pctColor]
                ))
                result.append(NSAttributedString(string: " left", attributes: mutedAttrs))
            } else {
                result.append(NSAttributedString(string: "--", attributes: mutedAttrs))
            }
        }
        return result
    }

    private static func makeOpenAIIcon(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let cx = rect.midX
            let cy = rect.midY
            let r = size * 0.24
            ctx.setStrokeColor(TBTheme.textSecondary.cgColor)
            ctx.setLineWidth(1.15)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            for i in 0..<6 {
                let angle = CGFloat(i) * (.pi / 3.0)
                ctx.saveGState()
                ctx.translateBy(x: cx, y: cy)
                ctx.rotate(by: angle)
                let path = CGMutablePath()
                path.addRoundedRect(
                    in: CGRect(x: -r * 0.55, y: 0.5, width: r * 1.1, height: size * 0.38),
                    cornerWidth: r * 0.55,
                    cornerHeight: r * 0.55
                )
                ctx.addPath(path)
                ctx.strokePath()
                ctx.restoreGState()
            }
            return true
        }
    }

    private static func makeGeminiIcon(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let cx = rect.midX
            let cy = rect.midY
            let r = size * 0.44
            let path = CGMutablePath()
            path.move(to: CGPoint(x: cx, y: cy + r))
            path.addQuadCurve(to: CGPoint(x: cx + r, y: cy), control: CGPoint(x: cx + r * 0.12, y: cy + r * 0.12))
            path.addQuadCurve(to: CGPoint(x: cx, y: cy - r), control: CGPoint(x: cx + r * 0.12, y: cy - r * 0.12))
            path.addQuadCurve(to: CGPoint(x: cx - r, y: cy), control: CGPoint(x: cx - r * 0.12, y: cy - r * 0.12))
            path.addQuadCurve(to: CGPoint(x: cx, y: cy + r), control: CGPoint(x: cx - r * 0.12, y: cy + r * 0.12))
            path.closeSubpath()
            ctx.setFillColor(TBTheme.textPrimary.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            return true
        }
    }
}
