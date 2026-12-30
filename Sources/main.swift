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

// MARK: - Push-to-Talk & System Action Controller

final class PTTController {
    static let shared = PTTController()

    private let source = CGEventSource(stateID: .privateState)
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

    func ensureTrusted() -> Bool {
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

        safetyTimer?.invalidate()
        safetyTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in
            self?.release()
        }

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

    func sendBackspace() { sendKeyTap(keyCode: 51) }
    func sendReturn() { sendKeyTap(keyCode: 36) }

    private func postCmdShortcut(keyCode: CGKeyCode) {
        guard ensureTrusted() else { return }
        let cmdKey: CGKeyCode = 55
        if let modDown = CGEvent(keyboardEventSource: source, virtualKey: cmdKey, keyDown: true) {
            modDown.type = .flagsChanged
            modDown.timestamp = mach_absolute_time()
            modDown.flags = [.maskCommand, .maskNonCoalesced]
            modDown.post(tap: .cghidEventTap)
        }
        if let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
            down.timestamp = mach_absolute_time()
            down.flags = [.maskCommand, .maskNonCoalesced]
            up.timestamp = mach_absolute_time()
            up.flags = [.maskNonCoalesced]
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
        if let modUp = CGEvent(keyboardEventSource: source, virtualKey: cmdKey, keyDown: false) {
            modUp.type = .flagsChanged
            modUp.timestamp = mach_absolute_time()
            modUp.flags = [.maskNonCoalesced]
            modUp.post(tap: .cghidEventTap)
        }
    }

    func sendBack() { postCmdShortcut(keyCode: 33) }      // Cmd + [
    func sendCloseTab() { postCmdShortcut(keyCode: 13) }  // Cmd + W

    // MARK: - Virtual Mouse Helpers (for Full-Gesture On-Screen Trackpad)

    func currentMouseQuartzLocation() -> CGPoint {
        return CGEvent(source: nil)?.location ?? .zero
    }

    @discardableResult
    func moveMouse(byDeltaX dx: CGFloat, deltaY dy: CGFloat, isDragging: Bool) -> CGPoint {
        guard ensureTrusted() else { return currentMouseQuartzLocation() }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let cur = currentMouseQuartzLocation()
        let nx = max(bounds.minX, min(bounds.maxX - 1, cur.x + dx))
        let ny = max(bounds.minY, min(bounds.maxY - 1, cur.y + dy))
        let nextPt = CGPoint(x: nx, y: ny)
        let type: CGEventType = isDragging ? .leftMouseDragged : .mouseMoved
        if let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: nextPt, mouseButton: .left) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
            ev.post(tap: .cghidEventTap)
        }
        return nextPt
    }

    /// Wake and keep the macOS system cursor visible (countering touchscreen / typing auto-hide)
    /// with zero net pointer displacement.
    func revealCursor() {
        guard ensureTrusted() else { return }
        NSCursor.setHiddenUntilMouseMoves(false)
        CGDisplayShowCursor(CGMainDisplayID())
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let cur = currentMouseQuartzLocation()
        let nudgedX = (cur.x + 1.0 < bounds.maxX) ? (cur.x + 1.0) : max(bounds.minX, cur.x - 1.0)
        let nudgedPt = CGPoint(x: nudgedX, y: cur.y)
        let step: Int64 = (nudgedX >= cur.x) ? 1 : -1
        if let ev1 = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: nudgedPt, mouseButton: .left),
           let ev2 = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: cur, mouseButton: .left) {
            ev1.setIntegerValueField(.mouseEventDeltaX, value: step)
            ev2.setIntegerValueField(.mouseEventDeltaX, value: -step)
            ev1.post(tap: .cghidEventTap)
            ev2.post(tap: .cghidEventTap)
        }
    }

    func mouseLeftDown(clickState: Int64 = 1) {
        guard ensureTrusted() else { return }
        let cur = currentMouseQuartzLocation()
        if let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: cur, mouseButton: .left) {
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
            ev.post(tap: .cghidEventTap)
        }
    }

    func mouseLeftUp(clickState: Int64 = 1) {
        guard ensureTrusted() else { return }
        let cur = currentMouseQuartzLocation()
        if let ev = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: cur, mouseButton: .left) {
            ev.setIntegerValueField(.mouseEventClickState, value: clickState)
            ev.post(tap: .cghidEventTap)
        }
    }

    func mouseLeftClick(clickState: Int64 = 1) {
        mouseLeftDown(clickState: clickState)
        mouseLeftUp(clickState: clickState)
    }

    func mouseRightClick() {
        guard ensureTrusted() else { return }
        let cur = currentMouseQuartzLocation()
        if let down = CGEvent(mouseEventSource: source, mouseType: .rightMouseDown, mouseCursorPosition: cur, mouseButton: .right),
           let up = CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: cur, mouseButton: .right) {
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
        }
    }

    static let syntheticScrollTag: Int64 = 0x57545054 // "WTPT"

    func mouseScroll(dx: Double, dy: Double) {
        guard ensureTrusted() else { return }
        let sy = Int32(dy.rounded())
        let sx = Int32(dx.rounded())
        guard sx != 0 || sy != 0 else { return }
        let cur = currentMouseQuartzLocation()
        if let ev = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: sy, wheel2: sx, wheel3: 0) {
            ev.location = cur
            ev.setIntegerValueField(.eventSourceUserData, value: Self.syntheticScrollTag)
            ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(sy))
            ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(sx))
            ev.post(tap: .cgSessionEventTap)
        }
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

// MARK: - Hardware HID Direct Touch Monitor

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

    // Cocoa screen coordinates (origin = bottom-left)
    var onTouchDown: ((UInt, NSPoint) -> Void)?
    var onTouchMove: ((UInt, NSPoint) -> Void)?
    var onTouchUp: ((UInt) -> Void)?
    var onAllFingersUp: (() -> Void)?

    var activeFingerCount: Int { slots.values.filter { $0.tip }.count }

    init() {
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: 13,
            kIOHIDDeviceUsageKey as String: 4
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

        let parentKey: UInt = IOHIDElementGetParent(elem).map { UInt(IOHIDElementGetCookie($0)) } ?? 0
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
            if hi > lo { slot.minX = lo; slot.maxX = hi }
            slot.hasX = true
            if slot.tip && !slot.pendingDown && !slot.pendingUp {
                slot.pendingMove = true
                scheduleFlush()
            }
        } else if isY {
            slot.y = Double(intVal)
            let lo = Double(IOHIDElementGetLogicalMin(elem))
            let hi = Double(IOHIDElementGetLogicalMax(elem))
            if hi > lo { slot.minY = lo; slot.maxY = hi }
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
                    let pt = NSPoint(x: screen.minX + nx * screen.width, y: screen.maxY - ny * screen.height)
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
                    let pt = NSPoint(x: screen.minX + nx * screen.width, y: screen.maxY - ny * screen.height)
                    onTouchMove?(key, pt)
                }
            }
        }
    }
}

// MARK: - Shared UI Helpers

private func makeRoundedMaskImage(size: NSSize, radius: CGFloat) -> NSImage {
    let image = NSImage(size: size, flipped: false) { rect in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        return true
    }
    image.isTemplate = true
    return image
}

final class RoundedBorderView: NSView {
    private let radius: CGFloat
    private let borderAlpha: CGFloat
    init(radius: CGFloat, borderAlpha: CGFloat = 0.24) {
        self.radius = radius
        self.borderAlpha = borderAlpha
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: radius - 0.5, yRadius: radius - 0.5)
        NSColor.white.withAlphaComponent(borderAlpha).setStroke()
        path.lineWidth = 1.0
        path.stroke()
    }
}

// MARK: - Side Hold-to-Close Progress HUD (never blocked by fingertip!)

final class SideProgressHUD: NSPanel {
    private let fillLayer = CALayer()
    private let trackView = NSView()
    private let iconView = NSImageView()

    init() {
        let rect = NSRect(x: 0, y: 0, width: 112, height: 34)
        super.init(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = true

        let root = NSView(frame: rect)
        root.wantsLayer = true
        root.layer?.cornerRadius = 17
        root.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.88).cgColor
        root.layer?.borderWidth = 0.75
        root.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.55).cgColor
        contentView = root

        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .bold)
        iconView.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        iconView.contentTintColor = .systemRed
        iconView.frame = NSRect(x: 10, y: 9, width: 16, height: 16)
        root.addSubview(iconView)

        trackView.frame = NSRect(x: 32, y: 13, width: 68, height: 8)
        trackView.wantsLayer = true
        trackView.layer?.cornerRadius = 4
        trackView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        trackView.layer?.masksToBounds = true
        root.addSubview(trackView)

        fillLayer.backgroundColor = NSColor.systemRed.cgColor
        fillLayer.cornerRadius = 4
        fillLayer.frame = NSRect(x: 0, y: 0, width: 0, height: 8)
        trackView.layer?.addSublayer(fillLayer)
    }

    func start(besidePanelFrame panelFrame: NSRect, buttonMidY: CGFloat, duration: TimeInterval) {
        if let screen = NSScreen.main?.frame {
            let showOnLeft = panelFrame.midX > screen.midX
            let x = showOnLeft ? (panelFrame.minX - frame.width - 12) : (panelFrame.maxX + 12)
            let y = max(screen.minY + 12, min(screen.maxY - frame.height - 12, buttonMidY - frame.height / 2))
            setFrameOrigin(NSPoint(x: x, y: y))
        }
        orderFrontRegardless()

        fillLayer.removeAllAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.frame = NSRect(x: 0, y: 0, width: 0, height: 8)
        CATransaction.commit()

        let anim = CABasicAnimation(keyPath: "bounds.size.width")
        anim.fromValue = 0.0
        anim.toValue = trackView.bounds.width
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        fillLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        fillLayer.position = CGPoint(x: 0, y: 4)
        fillLayer.add(anim, forKey: "fill")
    }

    func stop() {
        fillLayer.removeAllAnimations()
        orderOut(nil)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Drag Handle & Resize Corner Handle

final class DragHandleView: NSView {
    var onRightClick: ((NSEvent) -> Void)?
    var onActivity: (() -> Void)?
    private let defaultsKey: String
    private var didDrag = false
    private var dragStartMouse: NSPoint = .zero
    private var dragStartOrigin: NSPoint = .zero
    private var isHIDDragging = false
    private var hidStartPoint: NSPoint = .zero
    private var hidStartOrigin: NSPoint = .zero
    private var lastHIDDragEndTime: CFTimeInterval = 0

    init(defaultsKey: String) {
        self.defaultsKey = defaultsKey
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dotColor = NSColor.white.withAlphaComponent(0.42)
        dotColor.setFill()
        let cols = [bounds.midX - 8, bounds.midX, bounds.midX + 8]
        let y = bounds.midY
        for x in cols {
            let dot = NSRect(x: x - 1.4, y: y - 1.4, width: 2.8, height: 2.8)
            NSBezierPath(ovalIn: dot).fill()
        }
    }

    func hidDragBegin(at screenPoint: NSPoint) {
        guard let win = window else { return }
        onActivity?()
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
            UserDefaults.standard.set(NSStringFromPoint(origin), forKey: defaultsKey)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if isHIDDragging || (CACurrentMediaTime() - lastHIDDragEndTime < 0.45) { return }
        onActivity?()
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
        win.setFrameOrigin(NSPoint(
            x: dragStartOrigin.x + (current.x - dragStartMouse.x),
            y: dragStartOrigin.y + (current.y - dragStartMouse.y)
        ))
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag, let origin = window?.frame.origin {
            didDrag = false
            UserDefaults.standard.set(NSStringFromPoint(origin), forKey: defaultsKey)
        }
    }

    override func rightMouseDown(with event: NSEvent) { onRightClick?(event) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class ResizeGripView: NSView {
    var onResizeDrag: ((CGFloat, CGFloat) -> Void)?
    var onResizeEnd: (() -> Void)?
    private var lastPoint: NSPoint = .zero
    private var isResizing = false

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.white.withAlphaComponent(0.38).setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        // Two subtle diagonal grip lines at bottom-right corner
        path.move(to: NSPoint(x: bounds.maxX - 13, y: bounds.minY + 4))
        path.line(to: NSPoint(x: bounds.maxX - 4, y: bounds.minY + 13))
        path.move(to: NSPoint(x: bounds.maxX - 8, y: bounds.minY + 4))
        path.line(to: NSPoint(x: bounds.maxX - 4, y: bounds.minY + 8))
        path.stroke()
    }

    func hidBegin(at pt: NSPoint) {
        isResizing = true
        lastPoint = pt
    }

    func hidMove(to pt: NSPoint) {
        guard isResizing else { return }
        let dx = pt.x - lastPoint.x
        let dy = pt.y - lastPoint.y
        lastPoint = pt
        onResizeDrag?(dx, dy)
    }

    func hidEnd() {
        guard isResizing else { return }
        isResizing = false
        onResizeEnd?()
    }

    override func mouseDown(with event: NSEvent) {
        isResizing = true
        lastPoint = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        guard isResizing else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - lastPoint.x
        let dy = cur.y - lastPoint.y
        lastPoint = cur
        onResizeDrag?(dx, dy)
    }

    override func mouseUp(with event: NSEvent) {
        if isResizing {
            isResizing = false
            onResizeEnd?()
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - L-Shaped Enter/Send Button wrapping Delete in Top-Left Notch

final class LShapeEnterButtonView: NSView {
    private let shapeLayer = CAShapeLayer()
    private let iconView = NSImageView()
    private let normalColor: CGColor
    private let pressedColor: CGColor
    private let onPress: () -> Void
    private var lPath: CGPath = CGPath(rect: .zero, transform: nil)

    private var isMousePressed = false
    private var isTouchActive = false
    private var lastTouchEndTime: CFTimeInterval = 0
    var onActivity: (() -> Void)?

    // Notch dimensions matching the nested Delete button + 6pt gap
    private let notchW: CGFloat = 52
    private let notchH: CGFloat = 50

    init(normalColor: NSColor, pressedColor: NSColor, onPress: @escaping () -> Void) {
        self.normalColor = normalColor.cgColor
        self.pressedColor = pressedColor.cgColor
        self.onPress = onPress
        super.init(frame: .zero)

        wantsLayer = true
        allowedTouchTypes = [.direct]
        wantsRestingTouches = false

        shapeLayer.fillColor = self.normalColor
        layer?.addSublayer(shapeLayer)

        let cfg = NSImage.SymbolConfiguration(pointSize: 19, weight: .bold)
        iconView.image = NSImage(systemSymbolName: "return", accessibilityDescription: "发送")?.withSymbolConfiguration(cfg)
        iconView.contentTintColor = .white
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        guard w > notchW + 10, h > notchH + 10 else { return }

        // Cocoa coords (y=0 bottom, y=h top):
        // Notch is in top-left: x in [0, notchW], y in [h - notchH, h]
        // L-shape occupies: right vertical arm [notchW..w, 0..h] + bottom horizontal bar [0..w, 0..(h - notchH)]
        let rOuter: CGFloat = 15
        let rInner: CGFloat = 10
        let nx = notchW
        let ny = h - notchH

        let p = CGMutablePath()
        p.move(to: CGPoint(x: nx + rOuter, y: h))
        // Top-right corner
        p.addArc(tangent1End: CGPoint(x: w, y: h), tangent2End: CGPoint(x: w, y: 0), radius: rOuter)
        // Bottom-right corner
        p.addArc(tangent1End: CGPoint(x: w, y: 0), tangent2End: CGPoint(x: 0, y: 0), radius: rOuter)
        // Bottom-left corner
        p.addArc(tangent1End: CGPoint(x: 0, y: 0), tangent2End: CGPoint(x: 0, y: ny), radius: rOuter)
        // Top-left of bottom horizontal bar
        p.addArc(tangent1End: CGPoint(x: 0, y: ny), tangent2End: CGPoint(x: nx, y: ny), radius: rOuter)
        // Smooth concave inner corner wrapping Delete button
        p.addArc(tangent1End: CGPoint(x: nx, y: ny), tangent2End: CGPoint(x: nx, y: h), radius: rInner)
        // Top-left of right vertical arm
        p.addArc(tangent1End: CGPoint(x: nx, y: h), tangent2End: CGPoint(x: w, y: h), radius: rOuter)
        p.closeSubpath()

        lPath = p
        shapeLayer.frame = bounds
        shapeLayer.path = p

        // Position return symbol neatly in the lower-right bend of the L
        let iconSize: CGFloat = 24
        let cx = nx + (w - nx) * 0.48
        let cy = ny * 0.62
        iconView.frame = NSRect(x: cx - iconSize / 2, y: cy - iconSize / 2, width: iconSize, height: iconSize)
    }

    func containsScreenPoint(_ screenPt: NSPoint) -> Bool {
        guard let win = window else { return false }
        let inWin = win.convertPoint(fromScreen: screenPt)
        let inSelf = convert(inWin, from: nil)
        return lPath.contains(inSelf)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return lPath.contains(local) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setFill(_ color: CGColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shapeLayer.fillColor = color
        CATransaction.commit()
    }

    func hidTouchDown() {
        guard !isTouchActive else { return }
        onActivity?()
        isTouchActive = true
        setFill(pressedColor)
        onPress()
    }

    func hidTouchUp() {
        guard isTouchActive else { return }
        isTouchActive = false
        lastTouchEndTime = CACurrentMediaTime()
        setFill(normalColor)
    }

    override func touchesBegan(with event: NSEvent) {
        guard !event.touches(matching: .began, in: self).isEmpty, !isTouchActive else { return }
        hidTouchDown()
    }
    override func touchesEnded(with event: NSEvent) {
        if isTouchActive && event.touches(matching: .touching, in: self).isEmpty { hidTouchUp() }
    }
    override func touchesCancelled(with event: NSEvent) { hidTouchUp() }

    override func mouseDown(with event: NSEvent) {
        if isTouchActive || (CACurrentMediaTime() - lastTouchEndTime < 0.45) { return }
        onActivity?()
        isMousePressed = true
        setFill(pressedColor)
        onPress()
    }
    override func mouseUp(with event: NSEvent) {
        if isMousePressed {
            isMousePressed = false
            setFill(normalColor)
        }
    }
}

// MARK: - Standard Buttons

final class HoldButtonView: NSView {
    private let iconView = NSImageView()
    private var isMousePressed = false
    private var isTouchActive = false
    private var lastTouchEndTime: CFTimeInterval = 0
    var onActivity: (() -> Void)?

    private let micImage: NSImage?
    private let waveImage: NSImage?
    private let lockImage: NSImage?

    private let idleColor = NSColor(calibratedRed: 0.04, green: 0.68, blue: 0.42, alpha: 0.80).cgColor
    private let activeColor = NSColor.systemRed.withAlphaComponent(0.96).cgColor
    private let lockColor = NSColor.systemOrange.withAlphaComponent(0.82).cgColor

    override init(frame frameRect: NSRect) {
        let config = NSImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
        self.micImage = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "按住说话")?.withSymbolConfiguration(config)
        self.waveImage = NSImage(systemSymbolName: "waveform", accessibilityDescription: "正在说话")?.withSymbolConfiguration(config)
        self.lockImage = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "点此授权")?.withSymbolConfiguration(config)

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 18
        allowedTouchTypes = [.direct]
        wantsRestingTouches = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),
        ])
        updateAppearance(active: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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
            iconView.contentTintColor = .white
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
        onActivity?()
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
        guard !event.touches(matching: .began, in: self).isEmpty, !isTouchActive else { return }
        hidTouchDown()
    }
    override func touchesEnded(with event: NSEvent) {
        if isTouchActive && event.touches(matching: .touching, in: self).isEmpty { hidTouchUp() }
    }
    override func touchesCancelled(with event: NSEvent) { hidTouchUp() }

    override func mouseDown(with event: NSEvent) {
        if isTouchActive || (CACurrentMediaTime() - lastTouchEndTime < 0.45) { return }
        onActivity?()
        isMousePressed = true
        PTTController.shared.press()
    }
    override func mouseUp(with event: NSEvent) {
        if isMousePressed {
            isMousePressed = false
            PTTController.shared.release()
        }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class ActionButtonView: NSView {
    private let iconView = NSImageView()
    private var normalColor: CGColor
    private var activeColor: CGColor
    private let pressedColor: CGColor
    private let onPress: () -> Void
    private let repeatsWhileHeld: Bool
    private var repeatDelayTimer: Timer?
    private var repeatTimer: Timer?
    private var isMousePressed = false
    private var isTouchActive = false
    private var lastTouchEndTime: CFTimeInterval = 0
    var onActivity: (() -> Void)?
    var isToggledOn = false {
        didSet { setBackground(isToggledOn ? activeColor : normalColor) }
    }

    init(
        symbolName: String,
        accessibilityLabel: String,
        pointSize: CGFloat = 17,
        cornerRadius: CGFloat = 16,
        tintColor: NSColor = .white,
        normalColor: NSColor,
        pressedColor: NSColor,
        activeColor: NSColor? = nil,
        repeatsWhileHeld: Bool = false,
        onPress: @escaping () -> Void
    ) {
        self.normalColor = normalColor.cgColor
        self.pressedColor = pressedColor.cgColor
        self.activeColor = (activeColor ?? pressedColor).cgColor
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
            iconView.widthAnchor.constraint(equalToConstant: pointSize + 6),
            iconView.heightAnchor.constraint(equalToConstant: pointSize + 6),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(convert(point, from: superview)) ? self : nil }

    func setSymbol(_ symbolName: String, pointSize: CGFloat = 13, accessibilityLabel: String? = nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?.withSymbolConfiguration(cfg)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setBackground(_ color: CGColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = color
        CATransaction.commit()
    }

    private func beginPress() {
        onActivity?()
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
        repeatDelayTimer?.invalidate(); repeatDelayTimer = nil
        repeatTimer?.invalidate(); repeatTimer = nil
        setBackground(isToggledOn ? activeColor : normalColor)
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
        guard !event.touches(matching: .began, in: self).isEmpty, !isTouchActive else { return }
        hidTouchDown()
    }
    override func touchesEnded(with event: NSEvent) {
        if isTouchActive && event.touches(matching: .touching, in: self).isEmpty { hidTouchUp() }
    }
    override func touchesCancelled(with event: NSEvent) { hidTouchUp() }

    override func mouseDown(with event: NSEvent) {
        if isTouchActive || (CACurrentMediaTime() - lastTouchEndTime < 0.45) { return }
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

final class HoldToConfirmButtonView: NSView {
    private let iconView = NSImageView()
    private let normalColor: CGColor
    private let holdingColor: CGColor
    private let firedColor: CGColor
    private let holdDuration: TimeInterval
    private let onConfirm: () -> Void

    var onActivity: (() -> Void)?
    var onHoldStart: ((TimeInterval) -> Void)?
    var onHoldEnd: (() -> Void)?

    private var holdTimer: Timer?
    private var isMousePressed = false
    private var isTouchActive = false
    private var didFire = false
    private var lastTouchEndTime: CFTimeInterval = 0

    init(
        symbolName: String,
        accessibilityLabel: String,
        pointSize: CGFloat = 16,
        cornerRadius: CGFloat = 16,
        holdDuration: TimeInterval = 0.55,
        normalColor: NSColor,
        holdingColor: NSColor,
        firedColor: NSColor,
        onConfirm: @escaping () -> Void
    ) {
        self.normalColor = normalColor.cgColor
        self.holdingColor = holdingColor.cgColor
        self.firedColor = firedColor.cgColor
        self.holdDuration = holdDuration
        self.onConfirm = onConfirm
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.backgroundColor = self.normalColor
        allowedTouchTypes = [.direct]
        wantsRestingTouches = false

        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?.withSymbolConfiguration(cfg)
        iconView.contentTintColor = .white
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

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { bounds.contains(convert(point, from: superview)) ? self : nil }

    func setSymbol(_ symbolName: String, pointSize: CGFloat = 13, accessibilityLabel: String? = nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel)?.withSymbolConfiguration(cfg)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func setBackground(_ color: CGColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = color
        CATransaction.commit()
    }

    private func beginHold() {
        onActivity?()
        didFire = false
        holdTimer?.invalidate()
        setBackground(holdingColor)
        onHoldStart?(holdDuration)

        holdTimer = Timer.scheduledTimer(withTimeInterval: holdDuration, repeats: false) { [weak self] _ in
            guard let self = self, (self.isTouchActive || self.isMousePressed), !self.didFire else { return }
            self.didFire = true
            self.setBackground(self.firedColor)
            self.onHoldEnd?()
            self.onConfirm()
        }
    }

    private func endHold() {
        holdTimer?.invalidate()
        holdTimer = nil
        onHoldEnd?()
        setBackground(normalColor)
        didFire = false
    }

    func hidTouchDown() {
        guard !isTouchActive else { return }
        isTouchActive = true
        beginHold()
    }

    func hidTouchMove(screenPoint: NSPoint, allowedRect: NSRect) {
        if isTouchActive && !allowedRect.insetBy(dx: -14, dy: -14).contains(screenPoint) {
            hidTouchUp()
        }
    }

    func hidTouchUp() {
        guard isTouchActive else { return }
        isTouchActive = false
        lastTouchEndTime = CACurrentMediaTime()
        endHold()
    }

    override func touchesBegan(with event: NSEvent) {
        guard !event.touches(matching: .began, in: self).isEmpty, !isTouchActive else { return }
        hidTouchDown()
    }
    override func touchesEnded(with event: NSEvent) {
        if isTouchActive && event.touches(matching: .touching, in: self).isEmpty { hidTouchUp() }
    }
    override func touchesCancelled(with event: NSEvent) { hidTouchUp() }

    override func mouseDown(with event: NSEvent) {
        if isTouchActive || (CACurrentMediaTime() - lastTouchEndTime < 0.45) { return }
        isMousePressed = true
        beginHold()
    }
    override func mouseUp(with event: NSEvent) {
        if isMousePressed {
            isMousePressed = false
            endHold()
        }
    }
}

// MARK: - Plan A Floating Control Panel (Hero Mic + L-Enter Wrapping Delete + Nav Group)

final class FloatingPTTPanel: NSPanel {
    let dragHandle = DragHandleView(defaultsKey: "floatingPanelOrigin")
    let holdButton = HoldButtonView()
    let deleteButton: ActionButtonView
    let sendButton: LShapeEnterButtonView
    let backButton: ActionButtonView
    let closePageButton: HoldToConfirmButtonView
    let trackpadButton: ActionButtonView
    let sideHUD = SideProgressHUD()

    var onRightClick: ((NSEvent) -> Void)?
    var onToggleTrackpad: (() -> Void)?

    private var idleFadeTimer: Timer?
    private let activeAlpha: CGFloat = 0.80
    private let idleAlpha: CGFloat = 0.38

    init() {
        let rect = NSRect(x: 0, y: 0, width: 124, height: 326)
        let radius: CGFloat = 24

        self.deleteButton = ActionButtonView(
            symbolName: "delete.left.fill",
            accessibilityLabel: "回退删除",
            pointSize: 16,
            cornerRadius: 14,
            tintColor: .white,
            normalColor: NSColor(calibratedWhite: 0.22, alpha: 0.86),
            pressedColor: NSColor(calibratedWhite: 0.10, alpha: 0.98),
            repeatsWhileHeld: true,
            onPress: { PTTController.shared.sendBackspace() }
        )

        self.sendButton = LShapeEnterButtonView(
            normalColor: NSColor(calibratedRed: 0.08, green: 0.50, blue: 0.98, alpha: 0.86),
            pressedColor: NSColor(calibratedRed: 0.04, green: 0.36, blue: 0.80, alpha: 0.98),
            onPress: { PTTController.shared.sendReturn() }
        )

        self.backButton = ActionButtonView(
            symbolName: "chevron.backward",
            accessibilityLabel: "全局返回",
            pointSize: 19,
            cornerRadius: 16,
            tintColor: .white,
            normalColor: NSColor(calibratedRed: 0.42, green: 0.34, blue: 0.84, alpha: 0.84),
            pressedColor: NSColor(calibratedRed: 0.30, green: 0.22, blue: 0.70, alpha: 0.98),
            repeatsWhileHeld: false,
            onPress: { PTTController.shared.sendBack() }
        )

        self.closePageButton = HoldToConfirmButtonView(
            symbolName: "xmark",
            accessibilityLabel: "长按关闭当前页面",
            pointSize: 18,
            cornerRadius: 16,
            holdDuration: 0.55,
            normalColor: NSColor(calibratedRed: 0.84, green: 0.24, blue: 0.26, alpha: 0.76),
            holdingColor: NSColor(calibratedRed: 0.94, green: 0.18, blue: 0.20, alpha: 0.95),
            firedColor: NSColor(calibratedRed: 1.0, green: 0.28, blue: 0.28, alpha: 1.0),
            onConfirm: { PTTController.shared.sendCloseTab() }
        )

        var toggleRef: (() -> Void)?
        self.trackpadButton = ActionButtonView(
            symbolName: "cursorarrow.motionlines",
            accessibilityLabel: "虚拟触摸板",
            pointSize: 17,
            cornerRadius: 15,
            tintColor: .white,
            normalColor: NSColor.white.withAlphaComponent(0.16),
            pressedColor: NSColor(calibratedRed: 0.10, green: 0.62, blue: 0.78, alpha: 0.96),
            activeColor: NSColor(calibratedRed: 0.08, green: 0.58, blue: 0.76, alpha: 0.88),
            repeatsWhileHeld: false,
            onPress: { toggleRef?() }
        )

        super.init(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        toggleRef = { [weak self] in self?.onToggleTrackpad?() }

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        alphaValue = activeAlpha
        hasShadow = true
        hidesOnDeactivate = false
        ignoresMouseEvents = false

        let root = NSView(frame: rect)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = root

        let effect = NSVisualEffectView(frame: rect)
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.maskImage = makeRoundedMaskImage(size: rect.size, radius: radius)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = radius
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        root.addSubview(effect)

        let border = RoundedBorderView(radius: radius)
        border.frame = rect
        border.autoresizingMask = [.width, .height]
        root.addSubview(border)

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false

        dragHandle.translatesAutoresizingMaskIntoConstraints = false
        holdButton.translatesAutoresizingMaskIntoConstraints = false
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        deleteButton.translatesAutoresizingMaskIntoConstraints = false
        backButton.translatesAutoresizingMaskIntoConstraints = false
        closePageButton.translatesAutoresizingMaskIntoConstraints = false
        trackpadButton.translatesAutoresizingMaskIntoConstraints = false

        dragHandle.onRightClick = { [weak self] ev in self?.onRightClick?(ev) }
        let wake: () -> Void = { [weak self] in self?.markActive() }
        dragHandle.onActivity = wake
        holdButton.onActivity = wake
        deleteButton.onActivity = wake
        sendButton.onActivity = wake
        backButton.onActivity = wake
        closePageButton.onActivity = wake
        trackpadButton.onActivity = wake

        closePageButton.onHoldStart = { [weak self] dur in
            guard let self = self else { return }
            let btnRect = self.screenRect(for: self.closePageButton)
            self.sideHUD.start(besidePanelFrame: self.frame, buttonMidY: btnRect.midY, duration: dur)
        }
        closePageButton.onHoldEnd = { [weak self] in
            self?.sideHUD.stop()
        }

        root.addSubview(dragHandle)
        root.addSubview(holdButton)
        root.addSubview(sendButton)
        root.addSubview(deleteButton)
        root.addSubview(divider)
        root.addSubview(backButton)
        root.addSubview(closePageButton)
        root.addSubview(trackpadButton)

        NSLayoutConstraint.activate([
            dragHandle.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            dragHandle.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            dragHandle.widthAnchor.constraint(equalToConstant: 80),
            dragHandle.heightAnchor.constraint(equalToConstant: 18),

            // Input Group: Hero Mic + L-Shaped Enter wrapping Delete
            holdButton.topAnchor.constraint(equalTo: dragHandle.bottomAnchor, constant: 6),
            holdButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            holdButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            holdButton.heightAnchor.constraint(equalToConstant: 48),

            sendButton.topAnchor.constraint(equalTo: holdButton.bottomAnchor, constant: 10),
            sendButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            sendButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            sendButton.heightAnchor.constraint(equalToConstant: 88),

            // Delete tucked into top-left notch of L-shaped Enter
            deleteButton.topAnchor.constraint(equalTo: sendButton.topAnchor),
            deleteButton.leadingAnchor.constraint(equalTo: sendButton.leadingAnchor),
            deleteButton.widthAnchor.constraint(equalToConstant: 46),
            deleteButton.heightAnchor.constraint(equalToConstant: 44),

            // Visual Group Divider
            divider.topAnchor.constraint(equalTo: sendButton.bottomAnchor, constant: 13),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            divider.heightAnchor.constraint(equalToConstant: 1),

            // Navigation Group (larger & taller Back / Close buttons)
            backButton.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 13),
            backButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            backButton.widthAnchor.constraint(equalToConstant: 48),
            backButton.heightAnchor.constraint(equalToConstant: 54),

            closePageButton.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 13),
            closePageButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            closePageButton.widthAnchor.constraint(equalToConstant: 48),
            closePageButton.heightAnchor.constraint(equalToConstant: 54),

            trackpadButton.topAnchor.constraint(equalTo: backButton.bottomAnchor, constant: 12),
            trackpadButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            trackpadButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            trackpadButton.heightAnchor.constraint(equalToConstant: 40),
        ])

        if let saved = UserDefaults.standard.string(forKey: "floatingPanelOrigin") {
            var origin = NSPointFromString(saved)
            if let screen = NSScreen.main?.visibleFrame {
                origin.x = max(screen.minX + 4, min(origin.x, screen.maxX - rect.width - 4))
                origin.y = max(screen.minY + 4, min(origin.y, screen.maxY - rect.height - 4))
            }
            setFrameOrigin(origin)
        } else if let screen = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.maxX - rect.width - 16, y: screen.midY - rect.height / 2))
        }

        invalidateShadow()
        scheduleIdleFade()
    }

    func markActive() {
        idleFadeTimer?.invalidate()
        idleFadeTimer = nil
        if alphaValue < activeAlpha - 0.01 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                self.animator().alphaValue = activeAlpha
            }
        }
        scheduleIdleFade()
    }

    private func scheduleIdleFade() {
        idleFadeTimer?.invalidate()
        idleFadeTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            guard let self = self, !PTTController.shared.isHolding else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.45
                self.animator().alphaValue = self.idleAlpha
            }
        }
    }

    func screenRect(for subview: NSView) -> NSRect {
        let inWindow = subview.convert(subview.bounds, to: nil)
        return convertToScreen(inWindow)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Large Full-Gesture On-Screen Virtual Trackpad (1-Finger Move/Tap/Double-Tap, 2-Finger Scroll/Right-Click, 3-Finger Drag!)

final class VirtualTrackpadPanel: NSPanel {
    let dragHandle = DragHandleView(defaultsKey: "virtualTrackpadOrigin")
    let gestureShieldBtn: ActionButtonView
    let closeBtn: ActionButtonView
    let padSurface = NSView()
    let resizeGrip = ResizeGripView()
    private let effectView: NSVisualEffectView

    var onClose: (() -> Void)?
    var onGestureShieldChanged: ((Bool) -> Void)?

    private let normalAlpha: CGFloat = 0.42
    private let cursorInsideAlpha: CGFloat = 0.22
    private let radius: CGFloat = 24

    // Multi-touch gesture state inside padSurface (Cocoa screen points)
    private var activePadTouches: [UInt: NSPoint] = [:]
    private var startPadPoints: [UInt: NSPoint] = [:]
    private var padTouchDownTime: CFTimeInterval = 0
    private var padMaxMoveDist: CGFloat = 0
    private var padMaxFingerCount = 0
    private var lastSingleTapTime: CFTimeInterval = 0

    // Three-finger drag state (Apple-native lift-grace relay window!)
    private var isThreeFingerDragging = false
    private var threeFingerPendingMove: CGFloat = 0
    private var threeFingerReleaseTimer: Timer?
    private let threeFingerLiftGrace: TimeInterval = 0.50

    // Two-finger momentum scroll & native touchscreen scroll suppression
    private var scrollMomentumTimer: Timer?
    private var scrollVelX: Double = 0
    private var scrollVelY: Double = 0
    private var lastScrollTime: CFTimeInterval = 0
    private var lastPadTouchEndTime: CFTimeInterval = 0
    private var scrollSuppressTap: CFMachPort?
    private var scrollSuppressRunLoopSource: CFRunLoopSource?

    var invertTwoFingerScroll: Bool {
        get {
            if UserDefaults.standard.object(forKey: "trackpadInvertScroll") == nil {
                return true // Default inverted per user preference
            }
            return UserDefaults.standard.bool(forKey: "trackpadInvertScroll")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "trackpadInvertScroll")
        }
    }

    var blockSystemGestures: Bool {
        get {
            if UserDefaults.standard.object(forKey: "trackpadBlockSystemGestures") == nil {
                return true // Default ON: shield Mission Control / Spaces / App Expose while using pad
            }
            return UserDefaults.standard.bool(forKey: "trackpadBlockSystemGestures")
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "trackpadBlockSystemGestures")
            updateGestureShieldAppearance()
            onGestureShieldChanged?(newValue)
        }
    }

    // Passthrough timer & cursor keep-visible helpers
    private var passthroughRestoreTimer: Timer?
    private var cursorRevealWorkItems: [DispatchWorkItem] = []
    private var lastScrollRevealTime: CFTimeInterval = 0
    private var keyDownCursorMonitor: Any?

    init() {
        let savedW = UserDefaults.standard.double(forKey: "virtualTrackpadWidth")
        let savedH = UserDefaults.standard.double(forKey: "virtualTrackpadHeight")
        let initW = savedW >= 320 ? CGFloat(savedW) : 760
        let initH = savedH >= 220 ? CGFloat(savedH) : 460
        let rect = NSRect(x: 0, y: 0, width: initW, height: initH)

        var gestureToggleRef: (() -> Void)?
        self.gestureShieldBtn = ActionButtonView(
            symbolName: "hand.raised.slash.fill",
            accessibilityLabel: "屏蔽系统多指手势",
            pointSize: 12,
            cornerRadius: 11,
            tintColor: NSColor.white.withAlphaComponent(0.92),
            normalColor: NSColor.white.withAlphaComponent(0.14),
            pressedColor: NSColor(calibratedRed: 0.10, green: 0.62, blue: 0.78, alpha: 0.96),
            activeColor: NSColor(calibratedRed: 0.08, green: 0.58, blue: 0.76, alpha: 0.88),
            onPress: { gestureToggleRef?() }
        )

        var closeRef: (() -> Void)?
        self.closeBtn = ActionButtonView(
            symbolName: "xmark",
            accessibilityLabel: "收起触摸板",
            pointSize: 12,
            cornerRadius: 11,
            tintColor: NSColor.white.withAlphaComponent(0.82),
            normalColor: NSColor.white.withAlphaComponent(0.14),
            pressedColor: NSColor.white.withAlphaComponent(0.32),
            onPress: { closeRef?() }
        )

        self.effectView = NSVisualEffectView(frame: rect)

        super.init(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        gestureToggleRef = { [weak self] in
            guard let self = self else { return }
            self.blockSystemGestures.toggle()
        }
        closeRef = { [weak self] in self?.onClose?() }
        updateGestureShieldAppearance()

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isOpaque = false
        backgroundColor = .clear
        alphaValue = normalAlpha
        hasShadow = true
        hidesOnDeactivate = false
        ignoresMouseEvents = false

        let root = NSView(frame: rect)
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.clear.cgColor
        contentView = root

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.maskImage = makeRoundedMaskImage(size: rect.size, radius: radius)
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = radius
        effectView.layer?.masksToBounds = true
        effectView.autoresizingMask = [.width, .height]
        root.addSubview(effectView)

        let border = RoundedBorderView(radius: radius, borderAlpha: 0.30)
        border.frame = rect
        border.autoresizingMask = [.width, .height]
        root.addSubview(border)

        dragHandle.translatesAutoresizingMaskIntoConstraints = false
        gestureShieldBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        resizeGrip.translatesAutoresizingMaskIntoConstraints = false

        padSurface.translatesAutoresizingMaskIntoConstraints = false
        padSurface.wantsLayer = true
        padSurface.layer?.cornerRadius = 16
        padSurface.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        padSurface.layer?.borderWidth = 0.75
        padSurface.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        resizeGrip.onResizeDrag = { [weak self] dx, dy in
            self?.resizeBy(dx: dx, dy: dy)
        }
        resizeGrip.onResizeEnd = { [weak self] in
            self?.saveFrame()
        }

        root.addSubview(dragHandle)
        root.addSubview(gestureShieldBtn)
        root.addSubview(closeBtn)
        root.addSubview(padSurface)
        root.addSubview(resizeGrip)

        NSLayoutConstraint.activate([
            dragHandle.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            dragHandle.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            dragHandle.widthAnchor.constraint(equalToConstant: 140),
            dragHandle.heightAnchor.constraint(equalToConstant: 20),

            gestureShieldBtn.topAnchor.constraint(equalTo: root.topAnchor, constant: 5),
            gestureShieldBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            gestureShieldBtn.widthAnchor.constraint(equalToConstant: 28),
            gestureShieldBtn.heightAnchor.constraint(equalToConstant: 22),

            closeBtn.topAnchor.constraint(equalTo: root.topAnchor, constant: 5),
            closeBtn.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            closeBtn.widthAnchor.constraint(equalToConstant: 22),
            closeBtn.heightAnchor.constraint(equalToConstant: 22),

            padSurface.topAnchor.constraint(equalTo: dragHandle.bottomAnchor, constant: 4),
            padSurface.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            padSurface.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            padSurface.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),

            resizeGrip.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            resizeGrip.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -4),
            resizeGrip.widthAnchor.constraint(equalToConstant: 24),
            resizeGrip.heightAnchor.constraint(equalToConstant: 24),
        ])

        if let saved = UserDefaults.standard.string(forKey: "virtualTrackpadOrigin") {
            var origin = NSPointFromString(saved)
            if let screen = NSScreen.main?.visibleFrame {
                origin.x = max(screen.minX + 8, min(origin.x, screen.maxX - rect.width - 8))
                origin.y = max(screen.minY + 8, min(origin.y, screen.maxY - rect.height - 8))
            }
            setFrameOrigin(origin)
        } else if let screen = NSScreen.main?.visibleFrame {
            setFrameOrigin(NSPoint(x: screen.midX - rect.width / 2, y: screen.minY + 28))
        }

        invalidateShadow()
    }

    private func resizeBy(dx: CGFloat, dy: CGFloat) {
        // Bottom-right corner resize: keep top-left fixed (Cocoa y=bottom)
        let newW = max(360, min(1300, frame.width + dx))
        let newH = max(240, min(850, frame.height - dy))
        let newY = frame.maxY - newH
        let newFrame = NSRect(x: frame.minX, y: newY, width: newW, height: newH)
        setFrame(newFrame, display: true)
        effectView.maskImage = makeRoundedMaskImage(size: newFrame.size, radius: radius)
        invalidateShadow()
    }

    private func saveFrame() {
        UserDefaults.standard.set(NSStringFromPoint(frame.origin), forKey: "virtualTrackpadOrigin")
        UserDefaults.standard.set(Double(frame.width), forKey: "virtualTrackpadWidth")
        UserDefaults.standard.set(Double(frame.height), forKey: "virtualTrackpadHeight")
    }

    func screenRect(for subview: NSView) -> NSRect {
        let inWindow = subview.convert(subview.bounds, to: nil)
        return convertToScreen(inWindow)
    }

    private func setDragBorderHighlight(_ active: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if active {
            padSurface.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.85).cgColor
            padSurface.layer?.borderWidth = 2.0
        } else {
            padSurface.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            padSurface.layer?.borderWidth = 0.75
        }
        CATransaction.commit()
    }

    private func finishThreeFingerDragNow() {
        threeFingerReleaseTimer?.invalidate()
        threeFingerReleaseTimer = nil
        if isThreeFingerDragging {
            isThreeFingerDragging = false
            setDragBorderHighlight(false)
            PTTController.shared.mouseLeftUp()
            ignoresMouseEvents = false
            if isVisible {
                scheduleCursorReveal(delays: [0.03, 0.14])
            }
        }
    }

    func cancelCursorReveal() {
        for item in cursorRevealWorkItems {
            item.cancel()
        }
        cursorRevealWorkItems.removeAll()
    }

    func scheduleCursorReveal(delays: [TimeInterval] = [0.02, 0.10, 0.24]) {
        guard isVisible else { return }
        cancelCursorReveal()
        for delay in delays {
            let item = DispatchWorkItem { [weak self] in
                guard let self = self, self.isVisible, !self.isThreeFingerDragging else { return }
                PTTController.shared.revealCursor()
            }
            cursorRevealWorkItems.append(item)
            if delay <= 0 {
                DispatchQueue.main.async(execute: item)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }
    }

    private func updateGestureShieldAppearance() {
        let blocked = blockSystemGestures
        gestureShieldBtn.isToggledOn = blocked
        gestureShieldBtn.setSymbol(
            blocked ? "hand.raised.slash.fill" : "hand.raised.fill",
            pointSize: 12,
            accessibilityLabel: blocked ? "已屏蔽系统多指手势（点此放行）" : "已放行系统多指手势（点此屏蔽）"
        )
        gestureShieldBtn.toolTip = blocked
            ? "已屏蔽系统多指手势（如三指上滑任务界面）— 点此放行"
            : "已放行系统多指手势 — 点此屏蔽"
    }

    func setNativeScrollSuppressionEnabled(_ enabled: Bool) {
        if enabled {
            if scrollSuppressTap == nil {
                let mask: CGEventMask =
                    (1 << CGEventType.scrollWheel.rawValue) |
                    (1 << 29) | // NSEventTypeGesture (Mission Control / Spaces / App Expose fluid gestures)
                    (1 << 30) | // NSEventTypeMagnify / DockControl
                    (1 << 31) | // NSEventTypeSwipe
                    (1 << 32) | // NSEventTypeRotate
                    (1 << 37)   // NSEventTypeDirectTouch
                let ctx = Unmanaged.passUnretained(self).toOpaque()
                let callback: CGEventTapCallBack = { _, type, event, userInfo in
                    guard let userInfo = userInfo else {
                        return Unmanaged.passUnretained(event)
                    }
                    let panel = Unmanaged<VirtualTrackpadPanel>.fromOpaque(userInfo).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        if let tap = panel.scrollSuppressTap, panel.isVisible {
                            CGEvent.tapEnable(tap: tap, enable: true)
                        }
                        return Unmanaged.passUnretained(event)
                    }
                    let touchingPad = panel.isVisible && (!panel.activePadTouches.isEmpty || (CACurrentMediaTime() - panel.lastPadTouchEndTime) < 0.75)
                    guard touchingPad else {
                        return Unmanaged.passUnretained(event)
                    }
                    if type == .scrollWheel {
                        // Always allow our own synthetic trackpad scroll events
                        if event.getIntegerValueField(.eventSourceUserData) == PTTController.syntheticScrollTag {
                            return Unmanaged.passUnretained(event)
                        }
                        // Suppress macOS native touchscreen 2-finger scroll (and its post-lift inertia)
                        return nil
                    }
                    let raw = type.rawValue
                    if panel.blockSystemGestures && (raw == 29 || raw == 30 || raw == 31 || raw == 32 || raw == 37) {
                        // Shield system multi-finger gestures (e.g. 3-finger swipe up for Mission Control)
                        return nil
                    }
                    return Unmanaged.passUnretained(event)
                }
                let tap = CGEvent.tapCreate(
                    tap: .cghidEventTap,
                    place: .headInsertEventTap,
                    options: .defaultTap,
                    eventsOfInterest: mask,
                    callback: callback,
                    userInfo: ctx
                ) ?? CGEvent.tapCreate(
                    tap: .cgSessionEventTap,
                    place: .headInsertEventTap,
                    options: .defaultTap,
                    eventsOfInterest: mask,
                    callback: callback,
                    userInfo: ctx
                )
                guard let validTap = tap else { return }
                let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, validTap, 0)
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
                scrollSuppressTap = validTap
                scrollSuppressRunLoopSource = src
            }
            if let tap = scrollSuppressTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            if keyDownCursorMonitor == nil {
                keyDownCursorMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
                    self?.scheduleCursorReveal(delays: [0.06, 0.18])
                }
            }
        } else {
            if let tap = scrollSuppressTap {
                CGEvent.tapEnable(tap: tap, enable: false)
            }
            if let mon = keyDownCursorMonitor {
                NSEvent.removeMonitor(mon)
                keyDownCursorMonitor = nil
            }
            cancelCursorReveal()
        }
    }

    func cancelActiveGestures() {
        scrollMomentumTimer?.invalidate()
        scrollMomentumTimer = nil
        finishThreeFingerDragNow()
        activePadTouches.removeAll()
        startPadPoints.removeAll()
        passthroughRestoreTimer?.invalidate()
        ignoresMouseEvents = false
    }

    /// Check whether the current mouse cursor (Quartz coords) lies underneath the trackpad window
    private func isCursorUnderTrackpad() -> Bool {
        guard let screen = NSScreen.main?.frame else { return false }
        let q = PTTController.shared.currentMouseQuartzLocation()
        let cocoaPt = NSPoint(x: q.x, y: screen.maxY - q.y)
        return frame.contains(cocoaPt)
    }

    private func updateAutoDimForCursor() {
        let targetAlpha = isCursorUnderTrackpad() ? cursorInsideAlpha : normalAlpha
        if abs(alphaValue - targetAlpha) > 0.02 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                self.animator().alphaValue = targetAlpha
            }
        }
    }

    /// Perform a mouse action; if the cursor is underneath the trackpad, briefly pass through
    /// so the click lands cleanly on the underlying app / submenu!
    private func performWithPassthrough(_ action: @escaping () -> Void, keepOpen: Bool = false) {
        if isCursorUnderTrackpad() {
            passthroughRestoreTimer?.invalidate()
            ignoresMouseEvents = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) { [weak self] in
                action()
                guard let self = self, !keepOpen else { return }
                self.passthroughRestoreTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: false) { [weak self] _ in
                    guard let self = self, !self.isThreeFingerDragging else { return }
                    self.ignoresMouseEvents = false
                }
            }
        } else {
            action()
        }
    }

    private func stopScrollMomentum() {
        scrollMomentumTimer?.invalidate()
        scrollMomentumTimer = nil
        scrollVelX = 0
        scrollVelY = 0
    }

    // MARK: - Direct HID Multi-Touch Handling on Trackpad Surface

    func handlePadTouchDown(slot: UInt, pt: NSPoint) {
        stopScrollMomentum()
        if activePadTouches.isEmpty {
            padTouchDownTime = CACurrentMediaTime()
            padMaxMoveDist = 0
            padMaxFingerCount = 0
            threeFingerPendingMove = 0
        }
        activePadTouches[slot] = pt
        startPadPoints[slot] = pt
        padMaxFingerCount = max(padMaxFingerCount, activePadTouches.count)

        // Pre-arm passthrough on 2-finger touchdown when cursor is under the trackpad
        // so the very first synthetic scroll frame lands cleanly on the underlying window
        // (native OS touchscreen scroll is suppressed by scrollSuppressTap).
        if activePadTouches.count == 2 && !isThreeFingerDragging && isCursorUnderTrackpad() {
            ignoresMouseEvents = true
        }

        // If 3 fingers return during the 0.50s lift-grace window, seamlessly continue dragging!
        if isThreeFingerDragging && activePadTouches.count >= 3 {
            threeFingerReleaseTimer?.invalidate()
            threeFingerReleaseTimer = nil
        }
    }

    func handlePadTouchMove(slot: UInt, pt: NSPoint) {
        guard let prev = activePadTouches[slot] else { return }
        let dx = pt.x - prev.x
        let dyQuartz = -(pt.y - prev.y)
        activePadTouches[slot] = pt

        if let start = startPadPoints[slot] {
            padMaxMoveDist = max(padMaxMoveDist, hypot(pt.x - start.x, pt.y - start.y))
        }

        let count = activePadTouches.count

        if count == 1 && !isThreeFingerDragging {
            // macOS-style nonlinear cursor acceleration:
            // slow move -> 1.25x precision for tiny buttons/submenus; fast flick -> up to 2.8x
            let speed = hypot(dx, dyQuartz)
            let gain: CGFloat
            if speed < 3.0 {
                gain = 1.25
            } else if speed < 12.0 {
                gain = 1.65
            } else {
                gain = min(2.8, 1.65 + (speed - 12.0) * 0.08)
            }
            PTTController.shared.moveMouse(byDeltaX: dx * gain, deltaY: dyQuartz * gain, isDragging: false)
            updateAutoDimForCursor()
        } else if count == 2 && !isThreeFingerDragging {
            // Two-finger smooth scroll with gentle axis stabilization.
            // Note: 2 fingers both report moves per frame, so 0.65x per finger ≈ 1.3x combined.
            let sign: Double = invertTwoFingerScroll ? -1.0 : 1.0
            var sdx = Double(dx) * 0.65 * sign
            var sdy = Double(dyQuartz) * 0.65 * sign
            if abs(sdy) > abs(sdx) * 2.4 {
                sdx = 0
            } else if abs(sdx) > abs(sdy) * 2.4 {
                sdy = 0
            }
            let now = CACurrentMediaTime()
            let elapsed = now - lastScrollTime
            if elapsed >= 0.008 {
                let dt = min(0.1, elapsed)
                lastScrollTime = now
                scrollVelX = scrollVelX * 0.5 + (sdx * (0.016 / dt)) * 0.5
                scrollVelY = scrollVelY * 0.5 + (sdy * (0.016 / dt)) * 0.5
            } else {
                scrollVelX += sdx * 0.4
                scrollVelY += sdy * 0.4
            }
            if isCursorUnderTrackpad() {
                ignoresMouseEvents = true
            }
            PTTController.shared.mouseScroll(dx: sdx, dy: sdy)
            if now - lastScrollRevealTime >= 0.15 {
                lastScrollRevealTime = now
                PTTController.shared.revealCursor()
            }
        } else if count >= 3 {
            // Three-finger drag! (div by ~2 since 3 fingers report moves)
            let stepX = dx * 0.55
            let stepY = dyQuartz * 0.55
            if !isThreeFingerDragging {
                threeFingerPendingMove += hypot(stepX, stepY)
                if threeFingerPendingMove >= 4.0 {
                    isThreeFingerDragging = true
                    threeFingerReleaseTimer?.invalidate()
                    threeFingerReleaseTimer = nil
                    setDragBorderHighlight(true)
                    performWithPassthrough({
                        PTTController.shared.mouseLeftDown()
                    }, keepOpen: true)
                }
            } else {
                threeFingerReleaseTimer?.invalidate()
                threeFingerReleaseTimer = nil
                PTTController.shared.moveMouse(byDeltaX: stepX, deltaY: stepY, isDragging: true)
                updateAutoDimForCursor()
            }
        }
    }

    func handlePadTouchUp(slot: UInt) {
        activePadTouches.removeValue(forKey: slot)
        startPadPoints.removeValue(forKey: slot)

        // Apple-native three-finger drag lift grace:
        // When lifting fingers mid-drag, hold leftMouseDown for 0.50s so you can reposition
        // your 3 fingers and continue dragging seamlessly!
        if isThreeFingerDragging && activePadTouches.count < 3 {
            if threeFingerReleaseTimer == nil {
                threeFingerReleaseTimer = Timer.scheduledTimer(withTimeInterval: threeFingerLiftGrace, repeats: false) { [weak self] _ in
                    self?.finishThreeFingerDragNow()
                }
            }
        }

        if activePadTouches.isEmpty {
            lastPadTouchEndTime = CACurrentMediaTime()
            if !isThreeFingerDragging {
                ignoresMouseEvents = false
            }
            let now = CACurrentMediaTime()
            let duration = now - padTouchDownTime

            // A quick 1-finger tap during the 0.50s drag grace window immediately drops the drag (exact Apple Trackpad behavior!)
            if isThreeFingerDragging && padMaxFingerCount == 1 && padMaxMoveDist < 9.0 && duration < 0.25 {
                finishThreeFingerDragNow()
            } else if !isThreeFingerDragging && padMaxMoveDist < 9.0 && duration < 0.28 {
                if padMaxFingerCount >= 2 {
                    performWithPassthrough {
                        PTTController.shared.mouseRightClick()
                    }
                } else {
                    let isDouble = (now - lastSingleTapTime) < 0.32
                    lastSingleTapTime = isDouble ? 0 : now
                    let clicks: Int64 = isDouble ? 2 : 1
                    performWithPassthrough {
                        PTTController.shared.mouseLeftClick(clickState: clicks)
                    }
                }
            } else if !isThreeFingerDragging && padMaxFingerCount == 2 && hypot(scrollVelX, scrollVelY) > 2.5 {
                startScrollMomentum()
            }

            padMaxFingerCount = 0
            padMaxMoveDist = 0
            threeFingerPendingMove = 0
        }
    }

    private func startScrollMomentum() {
        scrollVelX *= 1.2
        scrollVelY *= 1.2
        let under = isCursorUnderTrackpad()
        if under { ignoresMouseEvents = true }
        scrollMomentumTimer?.invalidate()
        scrollMomentumTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self = self, self.isVisible else { t.invalidate(); return }
            self.scrollVelX *= 0.93
            self.scrollVelY *= 0.93
            if hypot(self.scrollVelX, self.scrollVelY) < 0.5 {
                self.stopScrollMomentum()
                self.ignoresMouseEvents = false
                return
            }
            PTTController.shared.mouseScroll(dx: self.scrollVelX, dy: self.scrollVelY)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - App Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var floatingPanel: FloatingPTTPanel!
    private var trackpadPanel: VirtualTrackpadPanel!
    private var hidMonitor: DirectHIDTouchMonitor!
    private var hidSlotTarget: [UInt: String] = [:]
    private var contextMenu: NSMenu!
    private var toggleFloatItem: NSMenuItem!
    private var toggleTrackpadItem: NSMenuItem!
    private var invertScrollItem: NSMenuItem!
    private var blockGesturesItem: NSMenuItem!
    private var launchAtLoginItem: NSMenuItem!
    private var permissionItem: NSMenuItem!
    private var trustPollTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        setupMenu()
        setupPanels()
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

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { _ in
            PTTController.shared.release()
        }

        floatingPanel.orderFrontRegardless()
        hidMonitor.start()
        updateMenuTitles()

        if !trusted {
            PTTController.shared.requestAccessibilityPermission()
            startTrustPollIfNeeded()
        }
    }

    private func setupPanels() {
        floatingPanel = FloatingPTTPanel()
        floatingPanel.onRightClick = { [weak self] event in
            guard let self = self, let view = self.floatingPanel.contentView else { return }
            self.refreshMenuStates()
            NSMenu.popUpContextMenu(self.contextMenu, with: event, for: view)
        }
        floatingPanel.onToggleTrackpad = { [weak self] in
            self?.toggleTrackpad()
        }

        trackpadPanel = VirtualTrackpadPanel()
        trackpadPanel.onClose = { [weak self] in
            self?.setTrackpadVisible(false)
        }
        trackpadPanel.onGestureShieldChanged = { [weak self] blocked in
            self?.blockGesturesItem.state = blocked ? .on : .off
        }
    }

    private func setTrackpadVisible(_ visible: Bool) {
        if visible {
            trackpadPanel.setNativeScrollSuppressionEnabled(true)
            trackpadPanel.orderFrontRegardless()
            floatingPanel.trackpadButton.isToggledOn = true
            hidMonitor.start()
            trackpadPanel.scheduleCursorReveal(delays: [0.0, 0.08, 0.22, 0.40])
        } else {
            trackpadPanel.setNativeScrollSuppressionEnabled(false)
            trackpadPanel.cancelActiveGestures()
            trackpadPanel.orderOut(nil)
            floatingPanel.trackpadButton.isToggledOn = false
            if !floatingPanel.isVisible {
                hidMonitor.stop()
            }
        }
        updateMenuTitles()
    }

    private func setupHIDTouchMonitor() {
        hidMonitor = DirectHIDTouchMonitor()
        hidMonitor.onTouchDown = { [weak self] slot, pt in
            guard let self = self else { return }
            if self.trackpadPanel.isVisible {
                self.trackpadPanel.scheduleCursorReveal(delays: [0.02, 0.10])
            }

            // 1. Check main floating control panel first (higher priority when overlapping)
            if self.floatingPanel.isVisible && self.floatingPanel.frame.insetBy(dx: -6, dy: -6).contains(pt) {
                self.floatingPanel.markActive()

                if self.floatingPanel.screenRect(for: self.floatingPanel.dragHandle).insetBy(dx: -6, dy: -6).contains(pt) {
                    self.hidSlotTarget[slot] = "drag"
                    self.floatingPanel.dragHandle.hidDragBegin(at: pt)
                } else if self.floatingPanel.screenRect(for: self.floatingPanel.holdButton).insetBy(dx: -4, dy: -4).contains(pt) {
                    self.hidSlotTarget[slot] = "mic"
                    self.floatingPanel.holdButton.hidTouchDown()
                } else if self.floatingPanel.screenRect(for: self.floatingPanel.deleteButton).insetBy(dx: -3, dy: -3).contains(pt) {
                    self.hidSlotTarget[slot] = "delete"
                    self.floatingPanel.deleteButton.hidTouchDown()
                } else if self.floatingPanel.sendButton.containsScreenPoint(pt) {
                    self.hidSlotTarget[slot] = "send"
                    self.floatingPanel.sendButton.hidTouchDown()
                } else if self.floatingPanel.screenRect(for: self.floatingPanel.backButton).insetBy(dx: -4, dy: -4).contains(pt) {
                    self.hidSlotTarget[slot] = "back"
                    self.floatingPanel.backButton.hidTouchDown()
                } else if self.floatingPanel.screenRect(for: self.floatingPanel.closePageButton).insetBy(dx: -4, dy: -4).contains(pt) {
                    self.hidSlotTarget[slot] = "closePage"
                    self.floatingPanel.closePageButton.hidTouchDown()
                } else if self.floatingPanel.screenRect(for: self.floatingPanel.trackpadButton).insetBy(dx: -4, dy: -4).contains(pt) {
                    self.hidSlotTarget[slot] = "trackpad"
                    self.floatingPanel.trackpadButton.hidTouchDown()
                }
                return
            }

            // 2. Check Large Virtual Trackpad if visible
            if self.trackpadPanel.isVisible && self.trackpadPanel.frame.insetBy(dx: -4, dy: -4).contains(pt) {
                if self.trackpadPanel.screenRect(for: self.trackpadPanel.dragHandle).insetBy(dx: -6, dy: -6).contains(pt) {
                    self.hidSlotTarget[slot] = "tp_drag"
                    self.trackpadPanel.dragHandle.hidDragBegin(at: pt)
                } else if self.trackpadPanel.screenRect(for: self.trackpadPanel.gestureShieldBtn).insetBy(dx: -8, dy: -6).contains(pt) {
                    self.hidSlotTarget[slot] = "tp_gesture"
                    self.trackpadPanel.gestureShieldBtn.hidTouchDown()
                } else if self.trackpadPanel.screenRect(for: self.trackpadPanel.closeBtn).insetBy(dx: -6, dy: -6).contains(pt) {
                    self.hidSlotTarget[slot] = "tp_close"
                    self.trackpadPanel.closeBtn.hidTouchDown()
                } else if self.trackpadPanel.screenRect(for: self.trackpadPanel.resizeGrip).insetBy(dx: -8, dy: -8).contains(pt) {
                    self.hidSlotTarget[slot] = "tp_resize"
                    self.trackpadPanel.resizeGrip.hidBegin(at: pt)
                } else if self.trackpadPanel.screenRect(for: self.trackpadPanel.padSurface).contains(pt) {
                    self.hidSlotTarget[slot] = "tp_pad"
                    self.trackpadPanel.handlePadTouchDown(slot: slot, pt: pt)
                }
                return
            }

            // Touch outside all panels -> immediately release any held PTT modifier
            if PTTController.shared.isHolding {
                PTTController.shared.release()
            }
        }

        hidMonitor.onTouchMove = { [weak self] slot, pt in
            guard let self = self, let target = self.hidSlotTarget[slot] else { return }
            switch target {
            case "drag":
                self.floatingPanel.dragHandle.hidDragMove(to: pt)
            case "closePage":
                let btnRect = self.floatingPanel.screenRect(for: self.floatingPanel.closePageButton)
                self.floatingPanel.closePageButton.hidTouchMove(screenPoint: pt, allowedRect: btnRect)
            case "tp_drag":
                self.trackpadPanel.dragHandle.hidDragMove(to: pt)
            case "tp_resize":
                self.trackpadPanel.resizeGrip.hidMove(to: pt)
            case "tp_pad":
                self.trackpadPanel.handlePadTouchMove(slot: slot, pt: pt)
            default:
                break
            }
        }

        hidMonitor.onTouchUp = { [weak self] slot in
            guard let self = self, let target = self.hidSlotTarget.removeValue(forKey: slot) else { return }
            switch target {
            case "drag": self.floatingPanel.dragHandle.hidDragEnd()
            case "mic": self.floatingPanel.holdButton.hidTouchUp()
            case "delete": self.floatingPanel.deleteButton.hidTouchUp()
            case "send": self.floatingPanel.sendButton.hidTouchUp()
            case "back": self.floatingPanel.backButton.hidTouchUp()
            case "closePage": self.floatingPanel.closePageButton.hidTouchUp()
            case "trackpad": self.floatingPanel.trackpadButton.hidTouchUp()
            case "tp_drag": self.trackpadPanel.dragHandle.hidDragEnd()
            case "tp_gesture": self.trackpadPanel.gestureShieldBtn.hidTouchUp()
            case "tp_close": self.trackpadPanel.closeBtn.hidTouchUp()
            case "tp_resize": self.trackpadPanel.resizeGrip.hidEnd()
            case "tp_pad": self.trackpadPanel.handlePadTouchUp(slot: slot)
            default: break
            }
        }

        hidMonitor.onAllFingersUp = { [weak self] in
            guard let self = self else { return }
            if self.trackpadPanel.isVisible {
                self.trackpadPanel.scheduleCursorReveal(delays: [0.02, 0.10, 0.24])
            }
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
        trackpadPanel?.cancelActiveGestures()
        PTTController.shared.release()
    }

    private func setupMenu() {
        let menu = NSMenu()

        toggleFloatItem = NSMenuItem(title: "隐藏悬浮栏", action: #selector(toggleFloatingPanel), keyEquivalent: "")
        toggleFloatItem.target = self
        menu.addItem(toggleFloatItem)

        toggleTrackpadItem = NSMenuItem(title: "显示虚拟触摸板", action: #selector(toggleTrackpad), keyEquivalent: "")
        toggleTrackpadItem.target = self
        menu.addItem(toggleTrackpadItem)

        invertScrollItem = NSMenuItem(title: "触摸板双指滚动反向", action: #selector(toggleInvertScroll), keyEquivalent: "")
        invertScrollItem.target = self
        menu.addItem(invertScrollItem)

        blockGesturesItem = NSMenuItem(title: "屏蔽触摸板系统手势", action: #selector(toggleBlockGestures), keyEquivalent: "")
        blockGesturesItem.target = self
        menu.addItem(blockGesturesItem)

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

        let quitItem = NSMenuItem(title: "退出 TouchVoice", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        contextMenu = menu
    }

    private func updateMenuTitles() {
        toggleFloatItem.title = floatingPanel.isVisible ? "隐藏悬浮栏" : "显示悬浮栏"
        toggleTrackpadItem.title = trackpadPanel.isVisible ? "收起虚拟触摸板" : "显示虚拟触摸板"
    }

    private func refreshMenuStates() {
        updateMenuTitles()
        invertScrollItem.state = trackpadPanel.invertTwoFingerScroll ? .on : .off
        blockGesturesItem.state = trackpadPanel.blockSystemGestures ? .on : .off
        launchAtLoginItem.state = LaunchAtLogin.isEnabled ? .on : .off
        permissionItem.title = PTTController.shared.hasAccessibilityPermission
            ? "辅助功能权限：已开启"
            : "辅助功能权限：未开启（点此前往设置）"
    }

    @objc private func toggleFloatingPanel() {
        if floatingPanel.isVisible {
            PTTController.shared.release()
            floatingPanel.sideHUD.stop()
            floatingPanel.orderOut(nil)
            if !trackpadPanel.isVisible {
                hidMonitor.stop()
            }
        } else {
            floatingPanel.orderFrontRegardless()
            floatingPanel.markActive()
            hidMonitor.start()
        }
        updateMenuTitles()
    }

    @objc private func toggleTrackpad() {
        setTrackpadVisible(!trackpadPanel.isVisible)
    }

    @objc private func toggleInvertScroll() {
        trackpadPanel.invertTwoFingerScroll.toggle()
        invertScrollItem.state = trackpadPanel.invertTwoFingerScroll ? .on : .off
    }

    @objc private func toggleBlockGestures() {
        trackpadPanel.blockSystemGestures.toggle()
        blockGesturesItem.state = trackpadPanel.blockSystemGestures ? .on : .off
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
