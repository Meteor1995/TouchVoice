import Cocoa
import ApplicationServices
import IOKit.hid

// MARK: - Hotkey Target Configuration

enum HotkeyTarget: Int, CaseIterable {
    case fnKey = 63
    case rightCommand = 54
    case rightOption = 61
    case rightControl = 62

    var title: String {
        switch self {
        case .fnKey: return "Fn 键（默认）"
        case .rightCommand: return "右 Command"
        case .rightOption: return "右 Option"
        case .rightControl: return "右 Control"
        }
    }

    var keyCode: CGKeyCode { CGKeyCode(rawValue) }

    var modifierMask: CGEventFlags {
        switch self {
        case .fnKey: return CGEventFlags.maskSecondaryFn
        case .rightCommand: return CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x00000010)
        case .rightOption: return CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | 0x00000040)
        case .rightControl: return CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x00002000)
        }
    }
}

// MARK: - Launch at Login Helper (LaunchAgent)

enum LaunchAtLogin {
    static let label = "com.touchvoice.app"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        let fm = FileManager.default
        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath],
                "RunAtLoad": true,
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL)
            }
        } else {
            try? fm.removeItem(at: plistURL)
        }
    }
}

// MARK: - Push-to-Talk Key Controller

final class PTTController {
    static let shared = PTTController()

    private let source = CGEventSource(stateID: .combinedSessionState)
    private(set) var isHolding = false
    private(set) var isTrusted = AXIsProcessTrusted()
    private var safetyTimer: Timer?
    private var releaseWatchdog: Timer?
    private let defaults = UserDefaults.standard
    private let targetKeyDefaults = "selectedHotkeyTarget"

    var onStateChanged: ((Bool) -> Void)?
    var onNeedsPermissionPoll: (() -> Void)?
    var isPhysicallyHeldProvider: (() -> Bool)?

    var target: HotkeyTarget {
        get {
            let raw = defaults.integer(forKey: targetKeyDefaults)
            return HotkeyTarget(rawValue: raw) ?? .fnKey
        }
        set {
            if isHolding { release() }
            defaults.set(newValue.rawValue, forKey: targetKeyDefaults)
        }
    }

    var hasAccessibilityPermission: Bool {
        let trusted = AXIsProcessTrusted()
        isTrusted = trusted
        return trusted
    }

    func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func ensureTrusted() -> Bool {
        if isTrusted { return true }
        if hasAccessibilityPermission { return true }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        requestAccessibilityPermission()
        onNeedsPermissionPoll?()
        return false
    }

    func press() {
        guard !isHolding else { return }
        guard ensureTrusted() else { return }
        isHolding = true
        postFlagsChanged(isDown: true)
        onStateChanged?(true)

        // Safety auto-release after 60s so modifier never gets stuck
        safetyTimer?.invalidate()
        safetyTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            self?.release()
        }

        // Watchdog (runs ONLY while holding; 0 wakeups when idle) to catch any dropped up/cancel event
        releaseWatchdog?.invalidate()
        releaseWatchdog = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            guard let self = self, self.isHolding else { return }
            let stillHeld = self.isPhysicallyHeldProvider?() ?? true
            if !stillHeld && NSEvent.pressedMouseButtons == 0 {
                self.release()
            }
        }
    }

    func release() {
        guard isHolding else { return }
        safetyTimer?.invalidate()
        safetyTimer = nil
        releaseWatchdog?.invalidate()
        releaseWatchdog = nil
        isHolding = false
        postFlagsChanged(isDown: false)
        onStateChanged?(false)
    }

    func sendKeyTap(keyCode: CGKeyCode) {
        guard ensureTrusted() else { return }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    func sendBackspace() {
        sendKeyTap(keyCode: 51) // kVK_Delete
    }

    func sendReturn() {
        sendKeyTap(keyCode: 36) // kVK_Return
    }

    private func postFlagsChanged(isDown: Bool) {
        let key = target
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: isDown) else {
            return
        }
        event.type = .flagsChanged
        event.timestamp = mach_absolute_time()
        var newFlags: CGEventFlags = [.maskNonCoalesced]
        if isDown {
            newFlags.insert(key.modifierMask)
        }
        event.flags = newFlags
        event.post(tap: .cghidEventTap)
    }
}

// MARK: - Hardware HID Direct Touch Monitor (Zero Gesture Delay)

final class DirectHIDTouchMonitor {
    private struct SlotState {
        var tip = false
        var x: Double = 0
        var y: Double = 0
        var minX: Double = 0
        var maxX: Double = 32767
        var minY: Double = 0
        var maxY: Double = 32767
        var hasX = false
        var hasY = false
        var pendingDown = false
        var pendingMove = false
        var pendingUp = false
    }

    private var manager: IOHIDManager?
    private var isScheduled = false
    private var slots: [UInt: SlotState] = [:]
    private var flushScheduled = false

    // Called with Cocoa screen point (origin = bottom-left)
    var onTouchDown: ((UInt, NSPoint) -> Void)?
    var onTouchMove: ((UInt, NSPoint) -> Void)?
    var onTouchUp: ((UInt) -> Void)?
    var onAllFingersUp: (() -> Void)?

    var activeFingerCount: Int { slots.values.filter { $0.tip }.count }

    init() {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: 13, // Digitizer
            kIOHIDDeviceUsageKey as String: 4       // Touch Screen
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)
        let ret = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        guard ret == kIOReturnSuccess else { return }

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(mgr, { ctx, _, _, value in
            guard let ctx = ctx else { return }
            let monitor = Unmanaged<DirectHIDTouchMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.handleInputValue(value)
        }, context)

        self.manager = mgr
    }

    deinit {
        stop()
        if let mgr = manager {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    func start() {
        guard let mgr = manager, !isScheduled else { return }
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        isScheduled = true
    }

    func stop() {
        guard let mgr = manager, isScheduled else { return }
        IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        isScheduled = false
        for (key, slot) in slots where slot.tip {
            onTouchUp?(key)
        }
        slots.removeAll()
    }

    private func handleInputValue(_ value: IOHIDValue) {
        let elem = IOHIDValueGetElement(value)
        let usagePage = IOHIDElementGetUsagePage(elem)
        let usage = IOHIDElementGetUsage(elem)

        let isTip = (usagePage == 13 && usage == 66)
        let isX = (usagePage == 1 && usage == 48)
        let isY = (usagePage == 1 && usage == 49)
        guard isTip || isX || isY else { return }

        let parentKey: UInt
        if let parent = IOHIDElementGetParent(elem) {
            parentKey = UInt(IOHIDElementGetCookie(parent))
        } else {
            parentKey = 0
        }

        var slot = slots[parentKey] ?? SlotState()
        let intVal = IOHIDValueGetIntegerValue(value)

        if isTip {
            let newTip = (intVal != 0)
            if newTip && !slot.tip {
                slot.pendingDown = true
                slot.pendingUp = false
                scheduleFlush()
            } else if !newTip && slot.tip {
                slot.pendingUp = true
                slot.pendingDown = false
                scheduleFlush()
            }
            slot.tip = newTip
        } else if isX {
            slot.x = Double(intVal)
            let lo = Double(IOHIDElementGetLogicalMin(elem))
            let hi = Double(IOHIDElementGetLogicalMax(elem))
            if hi > lo {
                slot.minX = lo
                slot.maxX = hi
            }
            slot.hasX = true
            if slot.tip && !slot.pendingDown && !slot.pendingUp {
                slot.pendingMove = true
                scheduleFlush()
            }
        } else if isY {
            slot.y = Double(intVal)
            let lo = Double(IOHIDElementGetLogicalMin(elem))
            let hi = Double(IOHIDElementGetLogicalMax(elem))
            if hi > lo {
                slot.minY = lo
                slot.maxY = hi
            }
            slot.hasY = true
            if slot.tip && !slot.pendingDown && !slot.pendingUp {
                slot.pendingMove = true
                scheduleFlush()
            }
        }

        slots[parentKey] = slot
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.flush()
        }
    }

    private func flush() {
        flushScheduled = false
        guard let screen = NSScreen.main?.frame else { return }

        for key in Array(slots.keys) {
            guard var slot = slots[key] else { continue }
            if slot.pendingDown {
                slot.pendingDown = false
                slot.pendingMove = false
                slots[key] = slot
                if slot.hasX && slot.hasY {
                    let nx = max(0.0, min(1.0, (slot.x - slot.minX) / (slot.maxX - slot.minX)))
                    let ny = max(0.0, min(1.0, (slot.y - slot.minY) / (slot.maxY - slot.minY)))
                    let pt = NSPoint(
                        x: screen.minX + nx * screen.width,
                        y: screen.maxY - ny * screen.height
                    )
                    onTouchDown?(key, pt)
                }
            } else if slot.pendingUp {
                slot.pendingUp = false
                slot.pendingMove = false
                slots[key] = slot
                onTouchUp?(key)
                if activeFingerCount == 0 {
                    onAllFingersUp?()
                }
            } else if slot.pendingMove {
                slot.pendingMove = false
                slots[key] = slot
                if slot.hasX && slot.hasY {
                    let nx = max(0.0, min(1.0, (slot.x - slot.minX) / (slot.maxX - slot.minX)))
                    let ny = max(0.0, min(1.0, (slot.y - slot.minY) / (slot.maxY - slot.minY)))
                    let pt = NSPoint(
                        x: screen.minX + nx * screen.width,
                        y: screen.maxY - ny * screen.height
                    )
                    onTouchMove?(key, pt)
                }
            }
        }
    }
}

// MARK: - Floating Touch Pill Panel

final class DragHandleView: NSView {
    var onRightClick: ((NSEvent) -> Void)?
    private var didDrag = false
    private var dragStartMouse: NSPoint = .zero
    private var dragStartOrigin: NSPoint = .zero
    private var isHIDDragging = false
    private var hidStartPoint: NSPoint = .zero
    private var hidStartOrigin: NSPoint = .zero
    private var lastHIDDragEndTime: CFTimeInterval = 0

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dotColor = NSColor.secondaryLabelColor.withAlphaComponent(0.55)
        dotColor.setFill()
        let cols = [bounds.midX - 6, bounds.midX, bounds.midX + 6]
        let y = bounds.midY
        for x in cols {
            let dot = NSRect(x: x - 1.2, y: y - 1.2, width: 2.4, height: 2.4)
            NSBezierPath(ovalIn: dot).fill()
        }
    }

    func hidDragBegin(at screenPoint: NSPoint) {
        guard let win = window else { return }
        isHIDDragging = true
        hidStartPoint = screenPoint
        hidStartOrigin = win.frame.origin
    }

    func hidDragMove(to screenPoint: NSPoint) {
        guard isHIDDragging, let win = window else { return }
        let origin = NSPoint(
            x: hidStartOrigin.x + (screenPoint.x - hidStartPoint.x),
            y: hidStartOrigin.y + (screenPoint.y - hidStartPoint.y)
        )
        win.setFrameOrigin(origin)
    }

    func hidDragEnd() {
        guard isHIDDragging else { return }
        isHIDDragging = false
        lastHIDDragEndTime = CACurrentMediaTime()
        if let origin = window?.frame.origin {
            UserDefaults.standard.set(NSStringFromPoint(origin), forKey: "floatingPanelOrigin")
        }
    }

    override func mouseDown(with event: NSEvent) {
        if isHIDDragging || (CACurrentMediaTime() - lastHIDDragEndTime < 0.45) {
            return
        }
        didDrag = false
        if event.modifierFlags.contains(.control) {
            onRightClick?(event)
            return
        }
        if let win = window {
            dragStartMouse = NSEvent.mouseLocation
            dragStartOrigin = win.frame.origin
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if isHIDDragging { return }
        guard let win = window else { return }
        didDrag = true
        let current = NSEvent.mouseLocation
        let origin = NSPoint(
            x: dragStartOrigin.x + (current.x - dragStartMouse.x),
            y: dragStartOrigin.y + (current.y - dragStartMouse.y)
        )
        win.setFrameOrigin(origin)
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag, let origin = window?.frame.origin {
            didDrag = false
            UserDefaults.standard.set(NSStringFromPoint(origin), forKey: "floatingPanelOrigin")
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class HoldButtonView: NSView {
    private let iconView = NSImageView()
    private var isMousePressed = false
    private var isTouchActive = false
    private var lastTouchEndTime: CFTimeInterval = 0

    private let micImage: NSImage?
    private let waveImage: NSImage?
    private let lockImage: NSImage?

    private let idleColor = NSColor(calibratedRed: 0.04, green: 0.68, blue: 0.42, alpha: 0.68).cgColor
    private let activeColor = NSColor.systemRed.withAlphaComponent(0.95).cgColor
    private let lockColor = NSColor.systemOrange.withAlphaComponent(0.75).cgColor

    override init(frame frameRect: NSRect) {
        let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        self.micImage = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "按住说话")?.withSymbolConfiguration(config)
        self.waveImage = NSImage(systemSymbolName: "waveform", accessibilityDescription: "正在说话")?.withSymbolConfiguration(config)
        self.lockImage = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "点此授权")?.withSymbolConfiguration(config)

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 19
        allowedTouchTypes = [.direct]
        wantsRestingTouches = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 19),
            iconView.heightAnchor.constraint(equalToConstant: 19),
        ])

        updateAppearance(active: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateAppearance(active: Bool, trusted: Bool = true) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !trusted {
            iconView.image = lockImage
            iconView.contentTintColor = .white
            layer?.backgroundColor = lockColor
        } else if active {
            iconView.image = waveImage
            iconView.contentTintColor = .white
            layer?.backgroundColor = activeColor
        } else {
            iconView.image = micImage
            iconView.contentTintColor = NSColor.white.withAlphaComponent(0.92)
            layer?.backgroundColor = idleColor
        }
        CATransaction.commit()
    }

    func forceReleaseState() {
        isMousePressed = false
        isTouchActive = false
        lastTouchEndTime = CACurrentMediaTime()
    }

    func hidTouchDown() {
        isTouchActive = true
        PTTController.shared.press()
    }

    func hidTouchUp() {
        guard isTouchActive else { return }
        isTouchActive = false
        lastTouchEndTime = CACurrentMediaTime()
        PTTController.shared.release()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func touchesBegan(with event: NSEvent) {
        let began = event.touches(matching: .began, in: self)
        guard !began.isEmpty, !isTouchActive else { return }
        isTouchActive = true
        PTTController.shared.press()
    }

    override func touchesEnded(with event: NSEvent) {
        guard isTouchActive else { return }
        let remaining = event.touches(matching: .touching, in: self)
        if remaining.isEmpty {
            hidTouchUp()
        }
    }

    override func touchesCancelled(with event: NSEvent) {
        hidTouchUp()
    }

    override func mouseDown(with event: NSEvent) {
        if isTouchActive || (CACurrentMediaTime() - lastTouchEndTime < 0.45) {
            return
        }
        isMousePressed = true
        PTTController.shared.press()
    }

    override func mouseUp(with event: NSEvent) {
        if isMousePressed {
            isMousePressed = false
            PTTController.shared.release()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

final class ActionButtonView: NSView {
    private let iconView = NSImageView()
    private let normalColor: CGColor
    private let pressedColor: CGColor
    private let onPress: () -> Void
    private let repeatsWhileHeld: Bool
    private var repeatDelayTimer: Timer?
    private var repeatTimer: Timer?
    private var isMousePressed = false
    private var isTouchActive = false
    private var lastTouchEndTime: CFTimeInterval = 0

    init(
        symbolName: String,
        accessibilityLabel: String,
        pointSize: CGFloat = 14,
        cornerRadius: CGFloat = 19,
        tintColor: NSColor = .white,
        normalColor: NSColor,
        pressedColor: NSColor,
        repeatsWhileHeld: Bool = false,
        onPress: @escaping () -> Void
    ) {
        self.normalColor = normalColor.cgColor
        self.pressedColor = pressedColor.cgColor
        self.repeatsWhileHeld = repeatsWhileHeld
        self.onPress = onPress
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.backgroundColor = self.normalColor
        allowedTouchTypes = [.direct]
        wantsRestingTouches = false

        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?.withSymbolConfiguration(cfg)
        iconView.contentTintColor = tintColor
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: pointSize + 4),
            iconView.heightAnchor.constraint(equalToConstant: pointSize + 4),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setBackground(_ color: CGColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = color
        CATransaction.commit()
    }

    private func beginPress() {
        setBackground(pressedColor)
        onPress()

        if repeatsWhileHeld {
            repeatDelayTimer?.invalidate()
            repeatTimer?.invalidate()
            repeatDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
                guard let self = self, (self.isMousePressed || self.isTouchActive) else { return }
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    guard let self = self, (self.isMousePressed || self.isTouchActive) else { return }
                    self.onPress()
                }
            }
        }
    }

    private func endPress() {
        repeatDelayTimer?.invalidate()
        repeatDelayTimer = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
        setBackground(normalColor)
    }

    func forceReleaseState() {
        isMousePressed = false
        isTouchActive = false
        lastTouchEndTime = CACurrentMediaTime()
    }

    func hidTouchDown() {
        guard !isTouchActive else { return }
        isTouchActive = true
        beginPress()
    }

    func hidTouchUp() {
        guard isTouchActive else { return }
        isTouchActive = false
        lastTouchEndTime = CACurrentMediaTime()
        endPress()
    }

    override func touchesBegan(with event: NSEvent) {
        let began = event.touches(matching: .began, in: self)
        guard !began.isEmpty, !isTouchActive else { return }
        isTouchActive = true
        beginPress()
    }

    override func touchesEnded(with event: NSEvent) {
        guard isTouchActive else { return }
        let remaining = event.touches(matching: .touching, in: self)
        if remaining.isEmpty {
            hidTouchUp()
        }
    }

    override func touchesCancelled(with event: NSEvent) {
        hidTouchUp()
    }

    override func mouseDown(with event: NSEvent) {
        if isTouchActive || (CACurrentMediaTime() - lastTouchEndTime < 0.45) {
            return
        }
        isMousePressed = true
        beginPress()
    }

    override func mouseUp(with event: NSEvent) {
        if isMousePressed {
            isMousePressed = false
            endPress()
        }
    }
}

private func makePillMaskImage(size: NSSize, radius: CGFloat) -> NSImage {
    let image = NSImage(size: size, flipped: false) { rect in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        return true
    }
    image.isTemplate = true
    return image
}

final class PillBorderView: NSView {
    private let radius: CGFloat
    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: radius - 0.5, yRadius: radius - 0.5)
        NSColor.white.withAlphaComponent(0.28).setStroke()
        path.lineWidth = 1.0
        path.stroke()
    }
}

final class FloatingPTTPanel: NSPanel {
    let dragHandle = DragHandleView()
    let holdButton = HoldButtonView()
    let deleteButton: ActionButtonView
    let sendButton: ActionButtonView
    var onClose: (() -> Void)?
    var onRightClick: ((NSEvent) -> Void)?

    init() {
        let rect = NSRect(x: 0, y: 0, width: 56, height: 224)
        let radius: CGFloat = 28

        self.deleteButton = ActionButtonView(
            symbolName: "delete.left.fill",
            accessibilityLabel: "回退删除",
            pointSize: 16,
            cornerRadius: 19,
            tintColor: .white,
            normalColor: NSColor(calibratedWhite: 0.22, alpha: 0.80),
            pressedColor: NSColor(calibratedWhite: 0.10, alpha: 0.96),
            repeatsWhileHeld: true,
            onPress: { PTTController.shared.sendBackspace() }
        )

        self.sendButton = ActionButtonView(
            symbolName: "arrow.up",
            accessibilityLabel: "发送",
            pointSize: 16,
            cornerRadius: 19,
            tintColor: NSColor.white.withAlphaComponent(0.95),
            normalColor: NSColor(calibratedRed: 0.08, green: 0.50, blue: 0.98, alpha: 0.78),
            pressedColor: NSColor(calibratedRed: 0.04, green: 0.36, blue: 0.80, alpha: 0.98),
            repeatsWhileHeld: false,
            onPress: { PTTController.shared.sendReturn() }
        )

        super.init(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        alphaValue = 0.84
        hasShadow = true
        hidesOnDeactivate = false
        ignoresMouseEvents = false

        let root = NSView(frame: rect)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        root.layer?.masksToBounds = false
        contentView = root

        let effect = NSVisualEffectView(frame: rect)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = makePillMaskImage(size: rect.size, radius: radius)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = radius
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        root.addSubview(effect)

        let border = PillBorderView(radius: radius)
        border.frame = rect
        border.autoresizingMask = [.width, .height]
        root.addSubview(border)

        dragHandle.translatesAutoresizingMaskIntoConstraints = false
        dragHandle.onRightClick = { [weak self] event in self?.onRightClick?(event) }
        holdButton.translatesAutoresizingMaskIntoConstraints = false
        deleteButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.translatesAutoresizingMaskIntoConstraints = false

        let closeButton = ActionButtonView(
            symbolName: "xmark",
            accessibilityLabel: "隐藏悬浮栏",
            pointSize: 9,
            cornerRadius: 11,
            tintColor: NSColor.white.withAlphaComponent(0.65),
            normalColor: NSColor.white.withAlphaComponent(0.10),
            pressedColor: NSColor.white.withAlphaComponent(0.28),
            repeatsWhileHeld: false,
            onPress: { [weak self] in self?.onClose?() }
        )
        closeButton.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(dragHandle)
        root.addSubview(holdButton)
        root.addSubview(deleteButton)
        root.addSubview(sendButton)
        root.addSubview(closeButton)

        NSLayoutConstraint.activate([
            dragHandle.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            dragHandle.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            dragHandle.widthAnchor.constraint(equalToConstant: 44),
            dragHandle.heightAnchor.constraint(equalToConstant: 20),

            holdButton.topAnchor.constraint(equalTo: dragHandle.bottomAnchor, constant: 6),
            holdButton.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            holdButton.widthAnchor.constraint(equalToConstant: 38),
            holdButton.heightAnchor.constraint(equalToConstant: 38),

            deleteButton.topAnchor.constraint(equalTo: holdButton.bottomAnchor, constant: 14),
            deleteButton.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            deleteButton.widthAnchor.constraint(equalToConstant: 38),
            deleteButton.heightAnchor.constraint(equalToConstant: 38),

            sendButton.topAnchor.constraint(equalTo: deleteButton.bottomAnchor, constant: 14),
            sendButton.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            sendButton.widthAnchor.constraint(equalToConstant: 38),
            sendButton.heightAnchor.constraint(equalToConstant: 38),

            closeButton.topAnchor.constraint(equalTo: sendButton.bottomAnchor, constant: 14),
            closeButton.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),
        ])

        if let saved = UserDefaults.standard.string(forKey: "floatingPanelOrigin") {
            var origin = NSPointFromString(saved)
            if let screen = NSScreen.main?.visibleFrame {
                origin.x = max(screen.minX + 4, min(origin.x, screen.maxX - rect.width - 4))
                origin.y = max(screen.minY + 4, min(origin.y, screen.maxY - rect.height - 4))
            }
            setFrameOrigin(origin)
        } else if let screen = NSScreen.main?.visibleFrame {
            let x = screen.maxX - rect.width - 16
            let y = screen.midY - rect.height / 2
            setFrameOrigin(NSPoint(x: x, y: y))
        }

        invalidateShadow()
    }

    func screenRect(for subview: NSView) -> NSRect {
        let inWindow = subview.convert(subview.bounds, to: nil)
        return convertToScreen(inWindow)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var floatingPanel: FloatingPTTPanel!
    private var hidMonitor: DirectHIDTouchMonitor!
    private var hidSlotTarget: [UInt: String] = [:]
    private var contextMenu: NSMenu!
    private var toggleFloatItem: NSMenuItem!
    private var launchAtLoginItem: NSMenuItem!
    private var permissionItem: NSMenuItem!
    private var trustPollTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        setupMenu()
        setupFloatingPanel()
        setupHIDTouchMonitor()

        let trusted = PTTController.shared.hasAccessibilityPermission
        applyUIState(active: false, trusted: trusted)

        PTTController.shared.onStateChanged = { [weak self] active in
            guard let self = self else { return }
            if !active {
                self.floatingPanel.holdButton.forceReleaseState()
            }
            self.applyUIState(active: active, trusted: PTTController.shared.isTrusted)
        }
        PTTController.shared.onNeedsPermissionPoll = { [weak self] in
            self?.startTrustPollIfNeeded()
        }
        PTTController.shared.isPhysicallyHeldProvider = { [weak self] in
            guard let self = self else { return false }
            return self.hidMonitor.activeFingerCount > 0 || NSEvent.pressedMouseButtons != 0
        }

        // Release modifier immediately whenever the user switches apps (e.g. clicking Dock)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { _ in
            PTTController.shared.release()
        }

        floatingPanel.orderFrontRegardless()
        hidMonitor.start()
        updateToggleTitle()

        if !trusted {
            PTTController.shared.requestAccessibilityPermission()
            startTrustPollIfNeeded()
        }
    }

    private func setupHIDTouchMonitor() {
        hidMonitor = DirectHIDTouchMonitor()
        hidMonitor.onTouchDown = { [weak self] slot, pt in
            guard let self = self, self.floatingPanel.isVisible else { return }
            let panelRect = self.floatingPanel.frame.insetBy(dx: -6, dy: -6)
            guard panelRect.contains(pt) else {
                // Touching outside the pill (e.g. Dock or another window) immediately releases any held key
                if PTTController.shared.isHolding {
                    PTTController.shared.release()
                }
                return
            }

            if self.floatingPanel.screenRect(for: self.floatingPanel.dragHandle).insetBy(dx: -6, dy: -6).contains(pt) {
                self.hidSlotTarget[slot] = "drag"
                self.floatingPanel.dragHandle.hidDragBegin(at: pt)
            } else if self.floatingPanel.screenRect(for: self.floatingPanel.holdButton).insetBy(dx: -4, dy: -4).contains(pt) {
                self.hidSlotTarget[slot] = "mic"
                self.floatingPanel.holdButton.hidTouchDown()
            } else if self.floatingPanel.screenRect(for: self.floatingPanel.deleteButton).insetBy(dx: -4, dy: -4).contains(pt) {
                self.hidSlotTarget[slot] = "delete"
                self.floatingPanel.deleteButton.hidTouchDown()
            } else if self.floatingPanel.screenRect(for: self.floatingPanel.sendButton).insetBy(dx: -4, dy: -4).contains(pt) {
                self.hidSlotTarget[slot] = "send"
                self.floatingPanel.sendButton.hidTouchDown()
            }
        }
        hidMonitor.onTouchMove = { [weak self] slot, pt in
            guard let self = self, self.hidSlotTarget[slot] == "drag" else { return }
            self.floatingPanel.dragHandle.hidDragMove(to: pt)
        }
        hidMonitor.onTouchUp = { [weak self] slot in
            guard let self = self, let target = self.hidSlotTarget.removeValue(forKey: slot) else { return }
            switch target {
            case "drag": self.floatingPanel.dragHandle.hidDragEnd()
            case "mic": self.floatingPanel.holdButton.hidTouchUp()
            case "delete": self.floatingPanel.deleteButton.hidTouchUp()
            case "send": self.floatingPanel.sendButton.hidTouchUp()
            default: break
            }
        }
        hidMonitor.onAllFingersUp = { [weak self] in
            guard let self = self else { return }
            if PTTController.shared.isHolding && NSEvent.pressedMouseButtons == 0 {
                self.hidSlotTarget.removeAll()
                PTTController.shared.release()
            }
        }
    }

    private func startTrustPollIfNeeded() {
        guard trustPollTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            if PTTController.shared.hasAccessibilityPermission {
                t.invalidate()
                self.trustPollTimer = nil
                self.applyUIState(active: PTTController.shared.isHolding, trusted: true)
            }
        }
        timer.tolerance = 0.5
        trustPollTimer = timer
    }

    private func applyUIState(active: Bool, trusted: Bool) {
        floatingPanel.holdButton.updateAppearance(active: active, trusted: trusted)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        toggleFloatingPanel()
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        refreshMenuStates()
        return contextMenu
    }

    func applicationWillTerminate(_ notification: Notification) {
        trustPollTimer?.invalidate()
        hidMonitor?.stop()
        PTTController.shared.release()
    }

    private func setupFloatingPanel() {
        floatingPanel = FloatingPTTPanel()
        floatingPanel.onClose = { [weak self] in
            PTTController.shared.release()
            self?.hidMonitor.stop()
            self?.floatingPanel.orderOut(nil)
            self?.updateToggleTitle()
        }
        floatingPanel.onRightClick = { [weak self] event in
            guard let self = self, let view = self.floatingPanel.contentView else { return }
            self.refreshMenuStates()
            NSMenu.popUpContextMenu(self.contextMenu, with: event, for: view)
        }
    }

    private func setupMenu() {
        let menu = NSMenu()

        toggleFloatItem = NSMenuItem(title: "隐藏悬浮栏", action: #selector(toggleFloatingPanel), keyEquivalent: "")
        toggleFloatItem.target = self
        menu.addItem(toggleFloatItem)

        launchAtLoginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        launchAtLoginItem.state = LaunchAtLogin.isEnabled ? .on : .off
        menu.addItem(launchAtLoginItem)

        menu.addItem(NSMenuItem.separator())

        let hotkeyMenu = NSMenu()
        for target in HotkeyTarget.allCases {
            let item = NSMenuItem(title: target.title, action: #selector(selectHotkey(_:)), keyEquivalent: "")
            item.tag = target.rawValue
            item.target = self
            item.state = (target == PTTController.shared.target) ? .on : .off
            hotkeyMenu.addItem(item)
        }
        let hotkeyRoot = NSMenuItem(title: "触发按键（匹配输入法）", action: nil, keyEquivalent: "")
        hotkeyRoot.submenu = hotkeyMenu
        menu.addItem(hotkeyRoot)

        permissionItem = NSMenuItem(title: "检查辅助功能权限…", action: #selector(openAccessibility), keyEquivalent: "")
        permissionItem.target = self
        menu.addItem(permissionItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "退出触控语音", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        contextMenu = menu
    }

    private func updateToggleTitle() {
        toggleFloatItem.title = floatingPanel.isVisible ? "隐藏悬浮栏" : "显示悬浮栏"
    }

    private func refreshMenuStates() {
        updateToggleTitle()
        launchAtLoginItem.state = LaunchAtLogin.isEnabled ? .on : .off
        if PTTController.shared.hasAccessibilityPermission {
            permissionItem.title = "辅助功能权限：已开启"
        } else {
            permissionItem.title = "辅助功能权限：未开启（点此前往设置）"
        }
    }

    @objc private func toggleFloatingPanel() {
        if floatingPanel.isVisible {
            PTTController.shared.release()
            hidMonitor.stop()
            floatingPanel.orderOut(nil)
        } else {
            floatingPanel.orderFrontRegardless()
            hidMonitor.start()
        }
        updateToggleTitle()
    }

    @objc private func toggleLaunchAtLogin() {
        let next = !LaunchAtLogin.isEnabled
        LaunchAtLogin.setEnabled(next)
        launchAtLoginItem.state = next ? .on : .off
    }

    @objc private func selectHotkey(_ sender: NSMenuItem) {
        guard let target = HotkeyTarget(rawValue: sender.tag) else { return }
        PTTController.shared.target = target
        if let submenu = sender.menu {
            for item in submenu.items {
                item.state = (item.tag == target.rawValue) ? .on : .off
            }
        }
    }

    @objc private func openAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        PTTController.shared.requestAccessibilityPermission()
        startTrustPollIfNeeded()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
