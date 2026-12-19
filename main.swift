// TelegramPiP — звонки Telegram и FaceTime или «Видеоповтор iPhone»
// в плавающем окне. ScreenCaptureKit захватывает только выбранное окно.

import Cocoa
import Carbon.HIToolbox
import OSLog
@preconcurrency import ScreenCaptureKit
@preconcurrency import AVFoundation
@preconcurrency import CoreMedia

// Приложения для звонков: bundle ID → название для меню.
private let callApps: [String: String] = [
    "ru.keepcoder.Telegram": "Telegram",   // Telegram для macOS
    "org.telegram.desktop": "Telegram",    // Telegram Desktop
    "com.tdesktop.Telegram": "Telegram",
    "com.apple.FaceTime": "FaceTime",
]
private let callTitleKeywords = ["call", "звон", "video", "видео"]

private let appLog = Logger(subsystem: "local.telegram-pip", category: "mirroring")

private let mirroringID = "com.apple.ScreenContinuity"
private let mirroringName = "Видеоповтор iPhone"

private enum Source: Equatable {
    case calls
    case iPhone
    case window(CGWindowID)
}

// Для видеоповтора выбираем основное окно, даже если его заголовок пуст
// или меняется при подключении. Окно может быть перекрыто другими окнами.
private func mirroringWindow(_ windows: [SCWindow]) -> SCWindow? {
    windows.filter { $0.owningApplication?.bundleIdentifier == mirroringID && $0.windowLayer == 0 }.max { a, b in
        let phoneA = isPhoneScreen(a.frame.size), phoneB = isPhoneScreen(b.frame.size)
        if phoneA != phoneB { return phoneB }
        if a.isOnScreen != b.isOnScreen { return b.isOnScreen }
        return a.frame.width * a.frame.height < b.frame.width * b.frame.height
    }
}

// При повороте телефона сохраняем верхний правый угол и видимость всей панели.
private func fittedFrame(_ old: CGRect, width: CGFloat, source: CGSize, screen: CGRect) -> CGRect {
    let ratio = source.width > 0 && source.height > 0 ? source.height / source.width : 0.625
    let w = min(width, screen.width, screen.height / ratio)
    let h = (w * ratio).rounded()
    return CGRect(x: max(screen.minX, min(old.maxX, screen.maxX) - w),
                  y: max(screen.minY, min(old.maxY, screen.maxY) - h),
                  width: w, height: h)
}

// MARK: - Управление окном iPhone

private func isPhoneScreen(_ size: CGSize) -> Bool {
    min(size.width, size.height) >= 120 && max(size.width, size.height) > min(size.width, size.height) * 1.6
}

// Размеры окна в пунктах, начало в левом верхнем углу. В macOS 27
// Видеоповтор резервирует по 8 pt вокруг экрана и 30 pt для панели сверху.
// Не обрезаем тёмные участки самого видео и окна подключения.
private func phoneViewport(_ size: CGSize) -> CGRect {
    if #available(macOS 27, *), isPhoneScreen(size) {
        return CGRect(x: 8, y: 38, width: size.width - 16, height: size.height - 46)
    }
    return CGRect(origin: .zero, size: size)
}

// Радиус в долях короткой стороны. Путь одинаковый для маски видео и кликов.
private func phoneOutline(_ bounds: CGRect) -> CGPath {
    let r = min(bounds.width, bounds.height) * 0.13
    return CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
}

private func phonePoint(_ p: CGPoint, in bounds: CGRect, size: CGSize, clamp: Bool) -> CGPoint? {
    guard bounds.width > 0, bounds.height > 0, size.width > 1, size.height > 1,
          clamp || phoneOutline(bounds).contains(p) else { return nil }
    let x = (p.x - bounds.minX) * size.width / bounds.width
    let y = (bounds.maxY - p.y) * size.height / bounds.height
    return CGPoint(x: min(max(0, x), size.width - 1), y: min(max(0, y), size.height - 1))
}

private struct PhoneTarget: Equatable {
    let pid: pid_t
    let id: CGWindowID
    let frame: CGRect
    var viewport: CGRect { phoneViewport(frame.size) }
    var size: CGSize { viewport.size }

    init?(_ window: SCWindow) {
        guard let app = window.owningApplication, app.bundleIdentifier == mirroringID,
              app.processID > 0, window.windowLayer == 0 else { return nil }
        pid = app.processID
        id = window.windowID
        // Геометрия взята из того же источника, что и кадр. Окно на другом
        // рабочем столе может отсутствовать в списке окон текущего Space.
        frame = window.frame
    }

    static func == (a: Self, b: Self) -> Bool {
        a.pid == b.pid && a.id == b.id && a.frame.size == b.frame.size
    }
}

@MainActor
private final class PhoneInput {
    var target: PhoneTarget? {
        willSet {
            if newValue != target {
                cancel()
                pointer = nil
            }
        }
    }

    private(set) var canPost = false
    private var lastPostPermission: Bool?
    var onPress: ((CGPoint) -> Void)?

    func refreshAccess() {
        guard target != nil else { canPost = false; return }
        let allowed = CGPreflightPostEventAccess()
        if !allowed && canPost { cancel() }
        canPost = allowed
        if lastPostPermission != allowed {
            appLog.info("macOS input permission: \(allowed, privacy: .public)")
            lastPostPermission = allowed
        }
    }

    // Доставляем событие только окну Видеоповтора, не активируя приложение,
    // не меняя рабочий стол и не двигая системный курсор.
    private static let windowField = CGEventField(rawValue: 51)!
    private typealias SetLocal = @convention(c) (CGEvent, CGPoint) -> Void
    private static let setLocal: SetLocal? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(symbol, to: SetLocal.self)
    }()

    // Системный фокус и Space не меняем. Пока идёт жест, окну
    // Видеоповтора нужно принимать события как основному окну своего процесса.
    private enum BackgroundWindow {
        typealias Lookup = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
        typealias Notify = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> OSStatus
        static let lookup = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID")
            .map { unsafeBitCast($0, to: Lookup.self) }
        static let notify = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SLPSPostEventRecordTo")
            .map { unsafeBitCast($0, to: Notify.self) }

        // Пока курсор остаётся в PiP, пользователь может сменить приложение.
        // Сохранённое состояние окна при этом устаревает.
        static func hasFocus(_ window: PhoneTarget) -> Bool {
            guard AXIsProcessTrusted() else { return false }
            let app = AXUIElementCreateApplication(window.pid)
            AXUIElementSetMessagingTimeout(app, 0.015)
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &value) == .success
                && value as? Bool == true
        }

        // Локальное уведомление AppKit. Не рассылаем системные клики и не
        // пытаемся активировать приложение, если этот API недоступен.
        static func mark(_ window: PhoneTarget, active: Bool) -> Bool {
            guard let lookup, let notify else { return false }
            var process = ProcessSerialNumber()
            guard lookup(window.pid, &process) == noErr else { return false }
            var record = [UInt8](repeating: 0, count: 0xf8)
            record[4] = UInt8(record.count)
            record[8] = 13
            record[0x8a] = active ? 1 : 2
            withUnsafeBytes(of: window.id.littleEndian) { record.replaceSubrange(0x3c..<0x40, with: $0) }
            guard record.withUnsafeBufferPointer({ notify(&process, $0.baseAddress!) == noErr }) else { return false }
            if active {
                // AppKit различает активное приложение и окно ввода.
                // Адресуем обе части уведомления только окну телефона.
                record[0x8a] = 0
                record[0x3a] = 0x10
                record.replaceSubrange(0x20..<0x30, with: repeatElement(UInt8.max, count: 16))
                for kind: UInt8 in [1, 2] {
                    record[8] = kind
                    _ = record.withUnsafeBufferPointer { notify(&process, $0.baseAddress!) }
                }
            }
            return true
        }
    }

    private var inputWindow: PhoneTarget?
    private var endInputTimer: Timer?
    private var inside = false
    private var readyAt: TimeInterval = 0
    private var primedFor: pid_t?
    private var frontPID: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    private var focusChanged: Bool { inputWindow != nil && primedFor != frontPID }

    private func beginInput(_ window: PhoneTarget) {
        guard canPost else { return }
        let foreground = frontPID
        guard foreground != window.pid else {
            if inputWindow != nil { endInput() }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if inputWindow == nil || primedFor != foreground || (now >= readyAt && !BackgroundWindow.hasFocus(window)) {
            guard BackgroundWindow.mark(window, active: true) else { return }
            primedFor = foreground
            readyAt = ProcessInfo.processInfo.systemUptime + 0.14
            inputWindow = window
        }
        guard inputWindow != nil else { return }
        if let endInputTimer {
            endInputTimer.fireDate = Date(timeIntervalSinceNow: 6)
        } else {
            let timer = Timer(fire: Date(timeIntervalSinceNow: 6), interval: 6, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    if !self.inside && !self.pressed && !self.feeding && self.anchor == nil { self.endInput() }
                }
            }
            endInputTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func endInput() {
        endInputTimer?.invalidate()
        endInputTimer = nil
        inside = false
        defer { inputWindow = nil; readyAt = 0; primedFor = nil }
        guard let window = inputWindow, NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid else { return }
        _ = BackgroundWindow.mark(window, active: false)
    }

    @discardableResult
    private func send(_ event: CGEvent, point: CGPoint, to window: PhoneTarget) -> Bool {
        guard canPost, let current = target, current == window else { return false }
        let local = CGPoint(x: point.x + window.viewport.minX, y: point.y + window.viewport.minY)
        event.location = CGPoint(x: current.frame.minX + local.x, y: current.frame.minY + local.y)
        Self.setLocal?(event, local)
        event.flags = []
        event.setIntegerValueField(Self.windowField, value: Int64(window.id))
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.pid))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.id))
        guard event.getIntegerValueField(Self.windowField) == Int64(window.id) else { return false }
        // Поле 58 совпадает с timestamp. Для новых CGEvent оно может быть
        // нулевым. Видеоповтору нужны отдельные метки времени в наносекундах.
        event.timestamp = DispatchTime.now().uptimeNanoseconds
        event.postToPid(window.pid)
        return true
    }

    private var pointer: CGPoint?
    private var pressed = false
    private var sequence: Int64 = 0
    private var downTimer: Timer?
    private var upTimer: Timer?
    private var downAt: TimeInterval = 0
    private var bufferedDrag: CGPoint?
    private var bufferedUp: CGPoint?

    // При входе с другого рабочего стола ждём готовности принимающего
    // окна асинхронно. После наведения эта пауза уже прошла.
    private func startPress(at point: CGPoint, in window: PhoneTarget, recheck: Bool = true) {
        let delay = readyAt - ProcessInfo.processInfo.systemUptime
        if delay > 0 {
            let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.target == window else { return }
                    if recheck && self.focusChanged {
                        self.beginInput(window)
                        self.startPress(at: point, in: window, recheck: false)
                    } else {
                        self.deliverPress(at: point, in: window)
                    }
                }
            }
            downTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else {
            deliverPress(at: point, in: window)
        }
    }

    private func deliverPress(at point: CGPoint, in window: PhoneTarget) {
        let waited = downTimer != nil
        downTimer?.invalidate()
        downTimer = nil
        if waited { mouse(.mouseMoved, point, window) }
        guard mouse(.leftMouseDown, point, window) else { return }
        downAt = ProcessInfo.processInfo.systemUptime
        if let bufferedDrag { mouse(.leftMouseDragged, bufferedDrag, window) }
        if let bufferedUp { endPress(at: bufferedUp, in: window) }
        bufferedDrag = nil
        bufferedUp = nil
    }

    private func endPress(at point: CGPoint, in window: PhoneTarget) {
        let delay = downAt + 0.073 - ProcessInfo.processInfo.systemUptime
        if delay <= 0 {
            mouse(.leftMouseUp, point, window)
            runPendingInput()
            return
        }
        let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.target == window, self.pressed else { return }
                self.mouse(.leftMouseUp, point, window)
                self.upTimer = nil
                self.runPendingInput()
            }
        }
        upTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    // Быстрый второй клик может прийти до отправки первой пары down/up.
    // Держим только ближайшие нажатия в том же окне и сбрасываем их при отмене.
    private struct Press {
        let start: CGPoint
        let count: Int64
        var drag: CGPoint?
        var end: CGPoint?
    }
    private var presses: [Press] = []
    private var clickCount: Int64 = 1

    @discardableResult
    private func mouse(_ type: CGEventType, _ point: CGPoint, _ window: PhoneTarget) -> Bool {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero,
                                  mouseButton: .left) else { return false }
        if type == .leftMouseDown { sequence = (sequence % 32767) + 1 }
        event.setIntegerValueField(.mouseEventSubtype, value: 3)
        event.setIntegerValueField(.mouseEventNumber, value: sequence)
        event.setIntegerValueField(.mouseEventClickState, value: type == .mouseMoved ? 0 : clickCount)
        event.setDoubleValueField(.mouseEventPressure, value: type == .leftMouseDown || type == .leftMouseDragged ? 1 : 0)
        if let pointer, type == .leftMouseDragged || type == .mouseMoved {
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x.rounded() - pointer.x.rounded()))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y.rounded() - pointer.y.rounded()))
        }
        guard send(event, point: point, to: window) else { return false }
        pointer = point
        if type == .leftMouseDown { pressed = true }
        if type == .leftMouseUp { pressed = false }
        return true
    }

    private func releaseButton() {
        if pressed, let pointer, let target { mouse(.leftMouseUp, pointer, target) }
        pressed = false
    }

    enum ScrollMode: Int, CaseIterable {
        case ordinary, drag, feed

        var title: String {
            switch self {
            case .ordinary: return "Обычная"
            case .drag: return "Прокрутка как свайп"
            case .feed: return "Лента TikTok"
            }
        }
    }

    var scrollMode = ScrollMode.ordinary {
        willSet { if newValue != scrollMode { cancel() } }
    }

    private struct FeedGesture {
        var vertical: CGFloat = 0
        var horizontal: CGFloat = 0
        var lastEvent: TimeInterval = 0
        var fired = false

        mutating func direction(for event: NSEvent) -> CGFloat? {
            guard event.momentumPhase.isEmpty else { return nil }
            let phase = event.phase
            if !phase.intersection([.cancelled, .mayBegin]).isEmpty {
                self = FeedGesture()
                return nil
            }
            defer { if phase.contains(.ended) { self = FeedGesture() } }
            let dy = event.scrollingDeltaY
            let gap = event.timestamp - lastEvent
            if phase.contains(.began) || (gap > 0.4 && !phase.contains(.ended)) ||
                (phase.isEmpty && (gap > 0.14 || dy * vertical < 0)) {
                self = FeedGesture()
            }
            lastEvent = event.timestamp
            guard !fired else { return nil }
            vertical += dy
            horizontal += abs(event.scrollingDeltaX)
            let threshold: CGFloat = event.hasPreciseScrollingDeltas && !phase.isEmpty ? 12 : 1
            guard abs(vertical) >= threshold, abs(vertical) > horizontal * 1.15 else { return nil }
            fired = true
            return vertical < 0 ? -1 : 1
        }
    }

    private var feedGesture = FeedGesture()
    private var feedTimer: Timer?
    private var pendingDirections: [CGFloat] = []
    private var feeding = false

    private func runPendingInput() {
        guard !pressed, downTimer == nil, !feeding, let target, canPost else { return }
        if !presses.isEmpty {
            let press = presses.removeFirst()
            clickCount = press.count
            beginInput(target)
            mouse(.mouseMoved, press.start, target)
            bufferedDrag = press.drag
            bufferedUp = press.end
            startPress(at: press.start, in: target)
        } else if feedTimer == nil && !pendingDirections.isEmpty {
            swipeFeed(direction: pendingDirections.removeFirst())
        }
    }

    // События прокрутки имеют явное начало и конец. При отмене тоже
    // отпускаем жест, иначе телефон может не принимать следующий ввод.
    private func wheel(_ delta: Int32, phase: Int64, momentum: Int64 = 0, at point: CGPoint, to window: PhoneTarget) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                  wheel1: delta, wheel2: 0, wheel3: 0) else { return }
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        event.setIntegerValueField(.scrollWheelEventScrollCount, value: 1)
        send(event, point: point, to: window)
    }

    func swipeFeed(direction: CGFloat) {
        guard canPost, let target else { return }
        if feedTimer != nil || upTimer != nil || bufferedUp != nil {
            // Сохраняем ещё два осознанных жеста, но не бесконечную инерцию.
            if pendingDirections.count < 2 { pendingDirections.append(direction) }
            return
        }
        guard !pressed, downTimer == nil else { return }
        finishScroll()
        beginInput(target)
        let anchor = CGPoint(x: target.size.width * 0.44, y: target.size.height * 0.50)
        mouse(.mouseMoved, anchor, target)
        feeding = true
        let distance = direction * target.size.height * 0.56
        var eligible = max(readyAt, ProcessInfo.processInfo.systemUptime)
        var lastTick = eligible
        var elapsed: TimeInterval = 0
        var refreshPointer = readyAt > ProcessInfo.processInfo.systemUptime
        var checkedFocus = false
        var sent: Int32 = 0
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.target == target, self.feedTimer === timer else { timer.invalidate(); return }
                let now = ProcessInfo.processInfo.systemUptime
                guard now >= eligible else { return }
                if !checkedFocus {
                    checkedFocus = true
                    if self.focusChanged {
                        self.beginInput(target)
                        eligible = max(now, self.readyAt)
                        lastTick = eligible
                        refreshPointer = true
                        return
                    }
                }
                // После задержки главной очереди не отправляем весь свайп одним скачком.
                elapsed += min(now - lastTick, 1.0 / 30)
                lastTick = now
                if self.feeding {
                    if refreshPointer {
                        self.mouse(.mouseMoved, anchor, target)
                        refreshPointer = false
                    }
                    let t = min(1, elapsed / 0.15)
                    let offset = Int32((distance * t * t * (3 - 2 * t)).rounded())
                    if offset != sent { self.wheel(offset - sent, phase: 0, at: anchor, to: target) }
                    sent = offset
                    if t >= 1 {
                        self.feeding = false
                        self.runPendingInput()
                    }
                }
                if elapsed >= 0.31 {
                    timer.invalidate()
                    self.feedTimer = nil
                    self.runPendingInput()
                }
            }
        }
        feedTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private var anchor: CGPoint?
    private var displacement = CGPoint.zero
    private var liftTimer: Timer?
    private var scrollStarted = false
    private var coasting = false

    private func finishScroll() {
        liftTimer?.invalidate()
        liftTimer = nil
        if let anchor, let target {
            if scrollStarted { wheel(0, phase: 4, at: anchor, to: target) }
            if coasting { wheel(0, phase: 0, momentum: 3, at: anchor, to: target) }
            if scrollMode == .drag { releaseButton() }
        }
        anchor = nil
        displacement = .zero
        scrollStarted = false
        coasting = false
    }

    private func scroll(_ event: NSEvent, point: CGPoint?, bounds: CGRect, target: PhoneTarget) {
        if scrollMode == .feed {
            if point != nil || !event.phase.intersection([.ended, .cancelled]).isEmpty {
                if let direction = feedGesture.direction(for: event) { swipeFeed(direction: direction) }
            }
            return
        }
        guard !feeding, downTimer == nil, !pressed || anchor != nil else { return }
        let ends = !event.phase.intersection([.ended, .cancelled]).isEmpty
        if scrollMode == .drag && (ends || !event.momentumPhase.isEmpty) {
            finishScroll()
            return
        }
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) { finishScroll() }
        if anchor == nil {
            guard let point, !ends, event.momentumPhase.isEmpty else { return }
            beginInput(target)
            anchor = point
            mouse(.mouseMoved, point, target)
        }
        guard let anchor else { return }
        if scrollMode == .ordinary {
            if let cg = event.cgEvent?.copy() { send(cg, point: anchor, to: target) }
            scrollStarted = !ends && !event.phase.intersection([.began, .changed]).isEmpty
            coasting = !event.momentumPhase.intersection([.began, .changed]).isEmpty
            if event.momentumPhase.contains(.ended) || event.phase.contains(.cancelled) {
                finishScroll()
                return
            }
        } else {
            let scale = (event.hasPreciseScrollingDeltas ? 1 : 14) * target.size.width / max(1, bounds.width)
            displacement.x += event.scrollingDeltaX * scale
            displacement.y += event.scrollingDeltaY * scale
            let p = CGPoint(x: min(max(anchor.x + displacement.x, 1), target.size.width - 2),
                            y: min(max(anchor.y + displacement.y, 1), target.size.height - 2))
            if !pressed && hypot(p.x - anchor.x, p.y - anchor.y) >= 6 {
                clickCount = 1
                mouse(.leftMouseDown, anchor, target)
            }
            if pressed { mouse(.leftMouseDragged, p, target) }
        }
        let delay = scrollMode == .ordinary ? 0.32 : 0.095
        if let liftTimer {
            liftTimer.fireDate = Date(timeIntervalSinceNow: delay)
        } else {
            let timer = Timer(fire: Date(timeIntervalSinceNow: delay), interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishScroll() }
            }
            liftTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func handle(_ event: NSEvent, at p: CGPoint, in bounds: CGRect) {
        if event.type == .mouseExited { inside = false; return }
        guard canPost, let target else { return }
        if event.type == .mouseEntered || event.type == .mouseMoved { inside = true }
        let clamp = event.type == .leftMouseDragged || event.type == .leftMouseUp
        let point = phonePoint(p, in: bounds, size: target.size, clamp: clamp)
        if event.type == .scrollWheel {
            scroll(event, point: point, bounds: bounds, target: target)
            return
        }
        guard let point else { return }
        switch event.type {
        case .mouseEntered, .mouseMoved:
            if !pressed && downTimer == nil && anchor == nil && !feeding {
                if inputWindow == nil || focusChanged { beginInput(target) }
                mouse(.mouseMoved, point, target)
            }
        case .leftMouseDown:
            let count = Int64(max(1, event.clickCount))
            if feeding || upTimer != nil || bufferedUp != nil || !presses.isEmpty {
                guard presses.count < 2 else { return }
                presses.append(Press(start: point, count: count))
                onPress?(p)
                return
            }
            cancel(keepInput: true)
            beginInput(target)
            clickCount = count
            mouse(.mouseMoved, point, target)
            onPress?(p)
            startPress(at: point, in: target)
        case .leftMouseDragged where anchor == nil:
            if let last = presses.indices.last, presses[last].end == nil { presses[last].drag = point }
            else if downTimer != nil { bufferedDrag = point }
            else if pressed && upTimer == nil { mouse(.leftMouseDragged, point, target) }
        case .leftMouseUp where anchor == nil:
            if let last = presses.indices.last, presses[last].end == nil { presses[last].end = point }
            else if downTimer != nil { bufferedUp = point }
            else if pressed && upTimer == nil { endPress(at: point, in: target) }
        default: break
        }
    }

    func cancel(keepInput: Bool = false) {
        downTimer?.invalidate()
        upTimer?.invalidate()
        downTimer = nil
        upTimer = nil
        bufferedUp = nil
        bufferedDrag = nil
        feedTimer?.invalidate()
        feedTimer = nil
        pendingDirections.removeAll()
        presses.removeAll()
        feeding = false
        feedGesture = FeedGesture()
        finishScroll()
        releaseButton()
        if !keepInput { endInput() }
    }
}

private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    // Границы рабочего стола проверяем при отпускании ручки.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

// MARK: - Вид с видео

final class VideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let outline = CAShapeLayer()
    private let captureNotice = NSTextField(wrappingLabelWithString: "")
    fileprivate let phone = PhoneInput()
    var phoneSize: CGSize? {
        didSet { if phoneSize != oldValue { needsLayout = true } }
    }
    fileprivate weak var handles: PanelHandles?
    private var moving = false
    var onDoubleClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
        displayLayer.backgroundColor = NSColor.clear.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.frame = bounds
        layer?.addSublayer(displayLayer)
        addTrackingArea(NSTrackingArea(rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
        phone.onPress = { [weak self] point in self?.showPress(at: point) }
        captureNotice.textColor = .white
        captureNotice.font = .systemFont(ofSize: 13, weight: .medium)
        captureNotice.alignment = .center
        captureNotice.wantsLayer = true
        captureNotice.layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.94).cgColor
        captureNotice.layer?.cornerRadius = 9
        captureNotice.isHidden = true
        captureNotice.translatesAutoresizingMaskIntoConstraints = false
        addSubview(captureNotice)
        NSLayoutConstraint.activate([
            captureNotice.centerXAnchor.constraint(equalTo: centerXAnchor),
            captureNotice.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 46),
            captureNotice.widthAnchor.constraint(equalTo: widthAnchor, constant: -42)
        ])
    }

    func showCaptureNotice(_ message: String?) {
        guard captureNotice.stringValue != (message ?? "") else { return }
        captureNotice.stringValue = message ?? ""
        captureNotice.isHidden = message == nil
    }

    // Короткое кольцо отмечает отправку, а не ответ телефона.
    private func showPress(at point: CGPoint) {
        let ring = CAShapeLayer()
        ring.path = CGPath(ellipseIn: CGRect(x: -9, y: -9, width: 18, height: 18), transform: nil)
        ring.position = point
        ring.strokeColor = NSColor.white.cgColor
        ring.fillColor = NSColor.black.withAlphaComponent(0.28).cgColor
        ring.lineWidth = 1.5
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.95
        fade.toValue = 0
        fade.duration = 0.20
        ring.opacity = 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        layer?.addSublayer(ring)
        ring.add(fade, forKey: "tap")
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let full = phoneSize, isPhoneScreen(full) {
            let crop = phoneViewport(full)
            let sx = bounds.width / crop.width, sy = bounds.height / crop.height
            displayLayer.videoGravity = .resize
            displayLayer.frame = CGRect(x: -crop.minX * sx, y: -(full.height - crop.maxY) * sy,
                                        width: full.width * sx, height: full.height * sy)
            outline.frame = bounds
            outline.path = phoneOutline(outline.bounds)
            layer?.mask = outline
        } else {
            displayLayer.videoGravity = .resizeAspect
            displayLayer.frame = bounds
            layer?.mask = nil
        }
        CATransaction.commit()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private func forward(_ event: NSEvent) {
        phone.handle(event, at: convert(event.locationInWindow, from: nil), in: bounds)
    }

    override func mouseDown(with event: NSEvent) {
        if phone.target != nil && !event.modifierFlags.contains(.option) {
            forward(event)
        } else if event.clickCount == 2 && phone.target == nil {
            onDoubleClick?()
        } else {
            guard let window else { return }
            moving = true
            handles?.onBegin?(.move, window.convertPoint(toScreen: event.locationInWindow))
        }
    }

    override func mouseExited(with event: NSEvent) { forward(event) }
    override func mouseEntered(with event: NSEvent) { forward(event) }
    override func mouseMoved(with event: NSEvent) { forward(event) }
    override func mouseDragged(with event: NSEvent) {
        if moving, let window { handles?.onDrag?(window.convertPoint(toScreen: event.locationInWindow)) }
        else { forward(event) }
    }
    override func mouseUp(with event: NSEvent) {
        if moving, let window {
            moving = false
            handles?.onEnd?(window.convertPoint(toScreen: event.locationInWindow))
        } else { forward(event) }
    }
    override func scrollWheel(with event: NSEvent) { forward(event) }
}

// MARK: - Захват окна

// Размер окна для ввода остаётся в пунктах. Уменьшается только разрешение потока.
private struct CaptureProfile: Equatable {
    let width: Int
    let height: Int
    let fps: Int

    init(source: CGSize, phone: Bool, nativeScale: CGFloat, panelWidth: CGFloat,
         backingScale: CGFloat, refresh: Int, lowPower: Bool, thermal: ProcessInfo.ThermalState) {
        let viewport = phone ? phoneViewport(source).width : source.width
        let destinationScale = max(1, panelWidth) * max(1, backingScale) / max(1, viewport)
        let scale = min(max(1, nativeScale), destinationScale)
        func pixels(_ length: CGFloat) -> Int { max(2, 2 * Int((length * scale / 2).rounded())) }
        width = pixels(source.width)
        height = pixels(source.height)
        let budget: Int
        switch thermal {
        case .critical: budget = 15
        case .serious: budget = 24
        default: budget = lowPower ? 30 : 60
        }
        fps = min(phone ? 60 : 30, refresh > 0 ? refresh : 60, budget)
    }
}

// Один ожидающий кадр на главный поток. Если он занят во время изменения
// размера, показываем последний доступный кадр без очереди старых IOSurface.
private final class FrameInbox: @unchecked Sendable {
    enum Update {
        case image(CMSampleBuffer)
        case idle
        case suspended
    }

    private let lock = NSLock()
    private var active: SCStream?
    private var pending: Update?
    private var lastHeartbeat: TimeInterval = 0

    func bind(_ stream: SCStream?) {
        lock.lock()
        defer { lock.unlock() }
        active = stream
        pending = nil
        lastHeartbeat = 0
    }

    func submit(_ update: Update, from stream: SCStream) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard stream === active else { return false }
        if case .idle = update {
            guard pending == nil else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastHeartbeat >= 0.8 else { return false }
            lastHeartbeat = now
        }
        let shouldSchedule = pending == nil
        pending = update
        return shouldSchedule
    }

    func take(from stream: SCStream) -> Update? {
        lock.lock()
        defer { lock.unlock() }
        guard stream === active else { return nil }
        defer { pending = nil }
        return pending
    }
}

@MainActor
final class Capturer: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "TelegramPiP.capture", autoreleaseFrequency: .workItem)
    private let inbox = FrameInbox()
    private let layer: AVSampleBufferDisplayLayer
    private(set) var windowID: CGWindowID?
    fileprivate private(set) var profile: CaptureProfile?
    var onStop: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    private(set) var suspended = false
    private(set) var lastFrameTime: TimeInterval?
    private var isPhone = false

    init(layer: AVSampleBufferDisplayLayer) {
        self.layer = layer
    }

    fileprivate func start(_ window: SCWindow, profile: CaptureProfile) async throws {
        await stop()
        isPhone = window.owningApplication?.bundleIdentifier == mirroringID
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let stream = SCStream(filter: filter, configuration: config(profile), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
        inbox.bind(stream)
        windowID = window.windowID
        self.profile = profile
        do {
            try await stream.startCapture()
            guard self.stream === stream else { throw CancellationError() }
        } catch {
            if self.stream === stream { detach(stream) }
            throw error
        }
    }

    fileprivate func resize(to size: CGSize, profile: CaptureProfile) async throws {
        guard let stream else { throw CancellationError() }
        try await stream.updateConfiguration(config(profile))
        guard self.stream === stream else { throw CancellationError() }
        self.profile = profile
    }

    private func detach(_ previous: SCStream) {
        inbox.bind(nil)
        stream = nil
        profile = nil
        windowID = nil
        suspended = false
        lastFrameTime = nil
        try? previous.removeStreamOutput(self, type: .screen)
        layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func stop() async {
        guard let previous = stream else { return }
        detach(previous)
        try? await previous.stopCapture()
    }

    private func config(_ profile: CaptureProfile) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = profile.width
        c.height = profile.height
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(profile.fps))
        c.queueDepth = 3
        c.showsCursor = false
        c.ignoreShadowsSingleWindow = true
        c.ignoreGlobalClipSingleWindow = true
        c.shouldBeOpaque = !isPhone
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.scalesToFit = true
        c.preservesAspectRatio = true
        return c
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false),
              CFArrayGetCount(attachments) > 0 else { return }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        guard let raw = (dict as NSDictionary)[SCStreamFrameInfo.status.rawValue] as? NSNumber,
              let status = SCFrameStatus(rawValue: raw.intValue) else { return }
        let update: FrameInbox.Update
        switch status {
        case .idle: update = .idle
        case .suspended, .blank: update = .suspended
        case .complete:
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            update = .image(sb)
        default: return
        }
        guard inbox.submit(update, from: stream) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stream === stream, let update = self.inbox.take(from: stream) else { return }
            self.present(update)
        }
    }

    private func present(_ update: FrameInbox.Update) {
        let now = ProcessInfo.processInfo.systemUptime
        switch update {
        case .idle:
            if let last = lastFrameTime, !suspended {
                lastFrameTime = now
                if now - last > 3 { onFirstFrame?() }
            }
        case .suspended:
            if !suspended {
                suspended = true
                onStop?()
            }
        case .image(let frame):
            let renderer = layer.sampleBufferRenderer
            if renderer.status == .failed {
                renderer.flush(removingDisplayedImage: false, completionHandler: nil)
            }
            guard renderer.isReadyForMoreMediaData else { return }
            renderer.enqueue(frame)
            let resumed = lastFrameTime == nil || suspended || now - (lastFrameTime ?? 0) > 3
            suspended = false
            lastFrameTime = now
            if resumed { onFirstFrame?() }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stream === stream else { return }
            self.detach(stream)
            self.onStop?()
        }
    }
}

// MARK: - Приложение

import CoreGraphics

// Координаты AppKit: начало внизу слева. Размер панели сохраняется.
private func clampedFrame(_ frame: CGRect, visible: CGRect) -> CGRect {
    guard !visible.isEmpty else { return frame }
    var result = frame
    result.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
    result.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
    return result
}

private enum DockEdge: String {
    case left, right, top, bottom

    // При переносе на другой монитор вызывающий код пропускает эту проверку.
    // Отрицательное расстояние означает, что указатель уже за рабочей областью.
    static func crossed(by frame: CGRect, visible: CGRect, pointer: CGPoint) -> DockEdge? {
        guard !frame.isEmpty, !visible.isEmpty else { return nil }
        let edges: [(edge: DockEdge, over: CGFloat, distance: CGFloat)] = [
            (.left, visible.minX - frame.minX, pointer.x - visible.minX),
            (.right, frame.maxX - visible.maxX, visible.maxX - pointer.x),
            (.top, frame.maxY - visible.maxY, visible.maxY - pointer.y),
            (.bottom, visible.minY - frame.minY, pointer.y - visible.minY)
        ]
        // В углу выбираем ближайший к указателю край. При равенстве
        // учитываем, за какой край окно выдвинули дальше.
        return edges.filter { $0.over >= 28 && $0.distance <= 12 }.min {
            $0.distance == $1.distance ? $0.over > $1.over : $0.distance < $1.distance
        }?.edge
    }

    func tabFrame(for frame: CGRect, visible: CGRect) -> CGRect {
        let side = self == .left || self == .right
        let w = min(visible.width, side ? 24 : 74)
        let h = min(visible.height, side ? 74 : 24)
        let tab = CGRect(x: frame.midX - w / 2, y: frame.midY - h / 2, width: w, height: h)
        return placed(tab, in: visible)
    }

    func restoredFrame(for frame: CGRect, visible: CGRect) -> CGRect {
        // На небольшом экране уменьшаем отступ, чтобы сохранить размер видео.
        let dx = min(8, max(0, (visible.width - frame.width) / 2))
        let dy = min(8, max(0, (visible.height - frame.height) / 2))
        return placed(frame, in: visible.insetBy(dx: dx, dy: dy))
    }

    private func placed(_ frame: CGRect, in area: CGRect) -> CGRect {
        var result = frame
        switch self {
        case .left:   result.origin.x = area.minX
        case .right:  result.origin.x = area.maxX - frame.width
        case .top:    result.origin.y = area.maxY - frame.height
        case .bottom: result.origin.y = area.minY
        }
        return clampedFrame(result, visible: area)
    }
}

// Обе оси мыши управляют одной диагональю. Противоположный верхний угол неподвижен.
private func resizedFrame(_ old: CGRect, right: Bool, dx: CGFloat, dy: CGFloat,
                          source: CGSize, visible: CGRect) -> CGRect {
    guard source.width > 0, source.height > 0 else { return old }
    let ratio = source.height / source.width
    let dw = ((right ? dx : -dx) - dy * ratio) / (1 + ratio * ratio)
    let room = right ? visible.maxX - old.minX : old.maxX - visible.minX
    let limit = min(room, (old.maxY - visible.minY) / ratio)
    guard limit > 0 else { return old }
    let width = min(limit, max(160, (old.width + dw).rounded()))
    let height = (width * ratio).rounded()
    return CGRect(x: right ? old.minX : old.maxX - width, y: old.maxY - height,
                  width: width, height: height)
}


import AppKit

// MARK: - Перемещение и изменение размера панели

private final class PanelHandles: NSView {
    enum Action: CaseIterable { case move, resizeRight, resizeLeft }
    var onBegin: ((Action, CGPoint) -> Void)?
    var onDrag: ((CGPoint) -> Void)?
    var onEnd: ((CGPoint) -> Void)?
    private var active: Action?
    private var hovering = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        alphaValue = 0.56
        addTrackingArea(NSTrackingArea(rect: .zero, options: [
            .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag
        ], owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    private func rect(for action: Action) -> CGRect {
        let side = min(bounds.width, bounds.height)
        if action == .move {
            let w = min(54, max(32, bounds.width * 0.18))
            let h = min(15, max(10, side * 0.046))
            return CGRect(x: bounds.midX - w / 2, y: bounds.maxY - h - 3, width: w, height: h)
        }
        // Центры ручек идут вдоль дуги угла, ниже кнопок вкладок iPhone.
        let corner = side * 0.13
        let r = min(11, max(6, side * 0.036))
        let distance = max(0, corner - r - 2)
        let inset = corner - distance * 0.5
        let x = action == .resizeRight ? bounds.maxX - inset : bounds.minX + inset
        let y = bounds.minY + corner - distance * 0.866
        return CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
    }

    override func draw(_ dirtyRect: NSRect) {
        for action in Action.allCases {
            let box = rect(for: action)
            guard dirtyRect.intersects(box.insetBy(dx: -1, dy: -1)) else { continue }
            let r = box.height / 2
            let plate = NSBezierPath(roundedRect: box, xRadius: r, yRadius: r)
            NSColor(white: 0.04, alpha: active == action ? 0.86 : 0.63).setFill()
            plate.fill()
            NSColor(white: 1, alpha: 0.36).setStroke()
            plate.lineWidth = 0.7
            plate.stroke()

            let lines = NSBezierPath()
            let sign: CGFloat = action == .resizeLeft ? -1 : 1
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: box.midX + x * sign * box.width / 2, y: box.midY + y * r)
            }
            if action == .move {
                for y: CGFloat in [-0.24, 0.24] {
                    lines.move(to: point(-0.42, y))
                    lines.line(to: point(0.42, y))
                }
            } else {
                lines.move(to: point(-0.55, -0.23))
                lines.line(to: point(0.23, 0.55))
                lines.move(to: point(-0.03, -0.53))
                lines.line(to: point(0.53, 0.03))
            }
            lines.lineCapStyle = .round
            lines.lineWidth = min(1.7, max(1.2, r * 0.2))
            NSColor.white.setStroke()
            lines.stroke()
        }
    }

    private func hitRect(_ action: Action) -> CGRect {
        rect(for: action).insetBy(dx: -2, dy: -2)
    }

    private func action(at p: CGPoint) -> Action? {
        Action.allCases.first {
            let rect = hitRect($0)
            let r = rect.height / 2
            return rect.contains(p) && NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).contains(p)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil else { return nil }
        return action(at: convert(point, from: superview)) == nil ? nil : self
    }

    private func cursor(for action: Action) -> NSCursor {
        if action == .move { return active == .move ? .closedHand : .openHand }
        if #available(macOS 15, *) {
            return .frameResize(position: action == .resizeRight ? .bottomRight : .bottomLeft, directions: .all)
        }
        return .resizeLeftRight
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        for action in Action.allCases { addCursorRect(hitRect(action), cursor: cursor(for: action)) }
    }

    private func updateAppearance() {
        alphaValue = active != nil ? 1 : (hovering ? 0.94 : 0.56)
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; updateAppearance() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateAppearance() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func menu(for event: NSEvent) -> NSMenu? { superview?.menu(for: event) }
    override func scrollWheel(with event: NSEvent) { superview?.scrollWheel(with: event) }

    override func mouseDown(with event: NSEvent) {
        guard let window, let action = action(at: convert(event.locationInWindow, from: nil)) else { return }
        active = action
        updateAppearance()
        cursor(for: action).set()
        onBegin?(action, window.convertPoint(toScreen: event.locationInWindow))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let active else { return }
        cursor(for: active).set()
        onDrag?(window.convertPoint(toScreen: event.locationInWindow))
    }

    override func mouseUp(with event: NSEvent) {
        guard let window, active != nil else { return }
        active = nil
        updateAppearance()
        window.invalidateCursorRects(for: self)
        onEnd?(window.convertPoint(toScreen: event.locationInWindow))
    }
}


import AppKit
import SwiftUI

// MARK: - Быстрые настройки

@MainActor
private final class StartPanel: NSPanel {
    var onDismiss: (() -> Void)?
    var onPhone: (() -> Void)?
    var onCalls: (() -> Void)?
    var onControl: (() -> Void)?
    var onPassThrough: (() -> Void)?
    var onPermissions: (() -> Void)?
    var onStartup: ((Bool) -> Void)?

    private struct Options: Equatable {
        var phone = false
        var control = true
        var passThrough = false
        var startup = true
        var status = "Поиск окна…"
        var needsPermission = false
        var passKey = "⌃⌥T"
    }

    private final class Host: NSHostingView<SettingsView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    init() {
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "TelegramPiP · Быстрый старт"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = Host(rootView: SettingsView(panel: self, options: Options()))
        contentView = host
        setContentSize(host.fittingSize)
    }

    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }
    override func close() {
        super.close()
        onDismiss?()
    }

    func refresh(phone: Bool, control: Bool, passThrough: Bool, startup: Bool,
                 status: String, needsPermission: Bool, passKey: String) {
        let options = Options(phone: phone, control: control, passThrough: passThrough,
                              startup: startup, status: status, needsPermission: needsPermission, passKey: passKey)
        guard let host = contentView as? Host, host.rootView.options != options else { return }
        host.rootView = SettingsView(panel: self, options: options)
    }

    private struct SourceButton: View {
        let title: String
        let icon: String
        let selected: Bool
        let select: () -> Void

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
            Button(action: select) {
                VStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        .frame(height: 25)
                    Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 72)
                .background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay(shape.fill(Color.accentColor.opacity(selected ? 0.1 : 0)))
                .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.13),
                                            lineWidth: selected ? 1.5 : 1))
                .overlay(alignment: .topTrailing) {
                    if selected {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor).padding(8)
                    }
                }
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private struct SettingsView: View {
        weak var panel: StartPanel?
        let options: Options

        private func key(_ text: String) -> some View {
            Text(text)
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.75)
                .padding(.horizontal, 7).frame(height: 20)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
        }

        private func tip(_ symbol: String, _ text: String) -> some View {
            GridRow {
                Image(systemName: symbol).foregroundStyle(.secondary)
                Text(text)
            }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Источник видео").font(.title3.bold())
                        Text(options.status)
                            .font(.callout).foregroundStyle(.secondary)
                            .lineLimit(2).help(options.status)
                    }
                    Spacer(minLength: 0)
                    if options.needsPermission {
                        Button("Разрешения…") { panel?.onPermissions?() }
                    }
                }
                .frame(height: 50, alignment: .leading)

                HStack(spacing: 10) {
                    SourceButton(title: "Видеоповтор iPhone", icon: "iphone", selected: options.phone) {
                        panel?.onPhone?()
                    }.help("Выбрать или открыть «Видеоповтор iPhone»")
                    SourceButton(title: "Звонки Telegram и FaceTime", icon: "video", selected: !options.phone) {
                        panel?.onCalls?()
                    }
                }

                HStack(spacing: 7) {
                    Toggle("Управлять iPhone", isOn: Binding(get: { options.control }, set: { _ in panel?.onControl?() }))
                        .help("Передавать нажатия и прокрутку на iPhone")
                    Spacer(minLength: 6)
                    Toggle("Пропускать клики", isOn: Binding(get: { options.passThrough }, set: { _ in panel?.onPassThrough?() }))
                        .help("Нажатия будут попадать в окно под плавающей панелью")
                    if !options.passKey.isEmpty { key(options.passKey) }
                }

                Divider()
                Text("Как управлять окном").font(.headline)
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                    GridRow {
                        key("⌃⌥P").gridColumnAlignment(.center)
                        Text("Показать или скрыть окно")
                    }
                    GridRow {
                        HStack(spacing: 4) {
                            key("⌃⌥↑")
                            key("⌃⌥↓")
                        }
                        Text("Предыдущий или следующий ролик")
                    }
                    tip("arrow.up.and.down.and.arrow.left.and.right", "Тяните за верхнюю ручку или удерживайте ⌥ при перетаскивании.")
                    tip("arrow.up.left.and.arrow.down.right", "Тяните за нижний угол, чтобы изменить размер.")
                    tip("rectangle.trailinghalf.inset.filled", "Сдвиньте окно к краю экрана, чтобы спрятать. Нажмите на стрелку, чтобы вернуть.")
                }
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

                Divider()
                HStack {
                    Toggle("Показывать при запуске", isOn: Binding(get: { options.startup }, set: { panel?.onStartup?($0) }))
                    Spacer()
                    Button("Готово") { panel?.close() }.keyboardShortcut(.defaultAction)
                }
            }
            .toggleStyle(.checkbox)
            .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 18)
            .frame(width: 472)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}


// MARK: - Глобальные сочетания

private enum Shortcut: UInt32, CaseIterable {
    case nextVideo = 1, previousVideo, toggleWindow, togglePassThrough

    var keyCode: UInt32 {
        switch self {
        case .nextVideo: return UInt32(kVK_DownArrow)
        case .previousVideo: return UInt32(kVK_UpArrow)
        case .toggleWindow: return UInt32(kVK_ANSI_P)
        case .togglePassThrough: return UInt32(kVK_ANSI_T)
        }
    }

    var keys: String {
        switch self {
        case .nextVideo: return "⌃⌥↓"
        case .previousVideo: return "⌃⌥↑"
        case .toggleWindow: return "⌃⌥P"
        case .togglePassThrough: return "⌃⌥T"
        }
    }
}

@MainActor
private final class GlobalShortcuts {
    private static let signature: OSType = 0x54504950 // TPIP
    private var handler: EventHandlerRef?
    private var registered: [Shortcut: EventHotKeyRef] = [:]
    private var pressed: Set<Shortcut> = []
    private let action: (Shortcut) -> Void

    init(action: @escaping (Shortcut) -> Void) {
        self.action = action
        let target = GetApplicationEventTarget()
        let events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let status = events.withUnsafeBufferPointer {
            InstallEventHandler(target, { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                return MainActor.assumeIsolated {
                    Unmanaged<GlobalShortcuts>.fromOpaque(context).takeUnretainedValue().receive(event)
                }
            }, events.count, $0.baseAddress, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        guard status == noErr else { return }

        for shortcut in Shortcut.allCases {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: shortcut.rawValue)
            let result = RegisterEventHotKey(shortcut.keyCode, UInt32(controlKey | optionKey),
                                             id, target, 0, &ref)
            if result == noErr, let ref { registered[shortcut] = ref }
        }
    }

    func isAvailable(_ shortcut: Shortcut) -> Bool { registered[shortcut] != nil }

    private func receive(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID), nil,
                                       MemoryLayout<EventHotKeyID>.size, nil, &id)
        guard status == noErr, id.signature == Self.signature,
              let shortcut = Shortcut(rawValue: id.id), isAvailable(shortcut)
        else { return OSStatus(eventNotHandledErr) }

        if GetEventKind(event) == UInt32(kEventHotKeyReleased) {
            pressed.remove(shortcut)
        } else if pressed.insert(shortcut).inserted {
            action(shortcut)
        }
        return noErr
    }

    func unregister() {
        for ref in registered.values { UnregisterEventHotKey(ref) }
        registered.removeAll()
        pressed.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var panel: NSPanel!
    private var drag: PanelDrag?
    private var tabPanel: NSPanel?
    private var dockedEdge: DockEdge?
    private var passThrough = false
    private var startPanel: StartPanel?
    private var statusIcon = "pip"
    private var videoView: VideoView!
    private var capturer: Capturer!
    private var statusItem: NSStatusItem!
    private var shortcuts: GlobalShortcuts?
    private var pollTimer: Timer?
    private var isPolling = false

    private var callWindows: [SCWindow] = []
    private var launchWindowIDs = Set<CGWindowID>()   // окна, которые были до звонка
    private var source = Source.calls
    private var sourceChanged = false
    private var phoneWindow: SCWindow?
    private var controlEnabled = true
    private var capturedSize: CGSize = .zero
    private var statusText = ""
    private var phoneWasOnScreen: Bool?
    private var reportedCapture: String?
    private var recordingAccess: Bool?
    private var userHidden = false                  // окошко скрыто вручную до окончания показа

    private enum SleepReason { case system, display }
    private var sleepReasons = Set<SleepReason>()
    private var paused: Bool { userHidden || dockedEdge != nil || !sleepReasons.isEmpty }
    private var canTogglePanel: Bool { userHidden || dockedEdge != nil || capturer.windowID != nil }
    private var resumeWindowID: CGWindowID?
    private var mustStop = false
    private var pollAgain = false
    private var pollScheduled = false
    private var idlePolls = 0
    private var noApplications = false
    private var nativeScale: CGFloat = 2
    private var resizingUntil: TimeInterval = 0

    private func observePower() {
        let center = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                      NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                      NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            center.addObserver(self, selector: #selector(workspaceChanged(_:)), name: event, object: nil)
        }
        let local = NotificationCenter.default
        for event in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            local.addObserver(self, selector: #selector(powerChanged), name: event, object: nil)
        }
        for event in [NSWindow.didResizeNotification, NSWindow.didChangeBackingPropertiesNotification,
                      NSWindow.didChangeScreenNotification] {
            local.addObserver(self, selector: #selector(panelSizeChanged), name: event, object: panel)
        }
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        switch notification.name {
        case NSWorkspace.willSleepNotification: setSleep(.system, active: true)
        case NSWorkspace.didWakeNotification: setSleep(.system, active: false)
        case NSWorkspace.screensDidSleepNotification: setSleep(.display, active: true)
        case NSWorkspace.screensDidWakeNotification: setSleep(.display, active: false)
        default:
            guard !paused,
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let id = app.bundleIdentifier, id == mirroringID || callApps[id] != nil else { return }
            idlePolls = 0
            requestPoll()
        }
    }

    @objc nonisolated private func powerChanged() {
        Task { @MainActor [weak self] in
            guard let self, !self.paused, self.capturer?.windowID != nil else { return }
            self.requestPoll()
        }
    }

    @objc private func panelSizeChanged() {
        guard !paused, capturer?.windowID != nil else { return }
        resizingUntil = ProcessInfo.processInfo.systemUptime + 0.22
        schedulePoll(after: 0.25)
    }

    private func setSleep(_ reason: SleepReason, active: Bool) {
        let wasPaused = paused
        if active { sleepReasons.insert(reason) } else { sleepReasons.remove(reason) }
        if paused != wasPaused {
            // После сна система может пересоздать основное окно Telegram.
            // Не принимаем новый идентификатор за входящий звонок.
            if !paused { launchWindowIDs.removeAll() }
            visibilityChanged()
        }
    }

    private func visibilityChanged() {
        if paused {
            drag = nil
            videoView.phone.target = nil
            resumeWindowID = capturer.windowID ?? resumeWindowID
            mustStop = true
            panel.orderOut(nil)
            let message = dockedEdge != nil ? "Окошко свёрнуто к краю экрана" : "Показ приостановлен"
            setStatus(message, icon: "pause.rectangle", active: true)
        } else {
            idlePolls = 0
        }
        requestPoll()
    }

    // Остановка и запуск не выполняются параллельно. События во время
    // асинхронного запроса сводятся к одной повторной проверке.
    private func requestPoll() {
        pollTimer?.invalidate()
        pollTimer = nil
        if isPolling { pollAgain = true; return }
        guard !pollScheduled else { return }
        pollScheduled = true
        Task { [weak self] in
            guard let self else { return }
            self.pollScheduled = false
            await self.poll()
        }
    }

    private func schedulePoll(after seconds: TimeInterval) {
        pollTimer?.invalidate()
        pollTimer = nil
        guard !paused else { return }
        let timer = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestPoll() }
        }
        timer.tolerance = min(1.0, seconds * 0.15)
        pollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishPoll() {
        isPolling = false
        if pollAgain || sourceChanged || mustStop {
            pollAgain = false
            requestPoll()
            return
        }
        guard !paused else { return }
        if capturer.windowID != nil {
            idlePolls = 0
            let remaining = resizingUntil - ProcessInfo.processInfo.systemUptime
            schedulePoll(after: remaining > 0 ? remaining + 0.04 : 1.5)
        } else {
            idlePolls = min(12, idlePolls + 1)
            // Первое подключение и повторная попытка остаются быстрыми.
            let delay: TimeInterval = idlePolls < 3 ? 1.5 : (idlePolls < 6 ? 3 : 5)
            schedulePoll(after: noApplications && recordingAccess == true ? 30 : delay)
        }
    }

    private func captureProfile(_ window: SCWindow) -> CaptureProfile {
        let phone = source == .iPhone
        let image = phone ? phoneViewport(window.frame.size).size : window.frame.size
        let screen = panel.screen ?? NSScreen.main
        var width = panel.frame.width
        if let screen, capturedSize != window.frame.size || capturer.windowID == nil {
            width = fittedFrame(panel.frame, width: width, source: image,
                                screen: screen.visibleFrame.insetBy(dx: 8, dy: 8)).width
        }
        let info = ProcessInfo.processInfo
        return CaptureProfile(source: window.frame.size, phone: phone, nativeScale: nativeScale,
                              panelWidth: width, backingScale: screen?.backingScaleFactor ?? 2,
                              refresh: screen?.maximumFramesPerSecond ?? 60,
                              lowPower: info.isLowPowerModeEnabled, thermal: info.thermalState)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupPanel()
        setupStatusItem()
        let mainMenu = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "Выйти из TelegramPiP", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let item = NSMenuItem()
        item.submenu = app
        mainMenu.addItem(item)
        NSApp.mainMenu = mainMenu
        shortcuts = GlobalShortcuts { [weak self] in self?.runShortcut($0) }
        let defaults = UserDefaults.standard
        let phoneOpen = !NSRunningApplication.runningApplications(withBundleIdentifier: mirroringID).isEmpty
        let restorePhone = defaults.object(forKey: "restorePhoneSource") as? Bool ?? phoneOpen
        source = restorePhone ? .iPhone : .calls
        controlEnabled = defaults.object(forKey: "controlPhone") as? Bool ?? true
        let mode = defaults.object(forKey: "phoneScrollMode") as? Int ?? PhoneInput.ScrollMode.feed.rawValue
        videoView.phone.scrollMode = PhoneInput.ScrollMode(rawValue: mode) ?? .feed

        capturer = Capturer(layer: videoView.displayLayer)
        capturer.onStop = { [weak self] in
            guard let self, !self.paused, !self.sourceChanged else { return }
            if self.capturer.suspended && self.source == .iPhone {
                self.updatePhoneStatus()
            } else {
                self.showWaiting()
            }
        }
        capturer.onFirstFrame = { [weak self] in self?.updatePhoneStatus() }

        observePower()
        requestPoll()
        if showAtStartup { showStartPanel() }
    }

    private func setupPanel() {
        let size = NSSize(width: 320, height: 200)
        panel = FloatingPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .resizable, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.title = "TelegramPiP"
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.minSize = NSSize(width: 160, height: 74)

        videoView = VideoView(frame: NSRect(origin: .zero, size: size))
        videoView.onDoubleClick = { [weak self] in
            guard let self, self.source != .iPhone else { return }
            self.activateSourceApp()
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        videoView.menu = menu
        panel.contentView = videoView
        setupHandles()

        // Правый верхний угол, сразу под строкой меню.
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.maxX - size.width - 12, y: screen.maxY - size.height - 8))
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "pip", accessibilityDescription: "TelegramPiP")
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
    }

    private func showWaiting() {
        let text = source == .iPhone ? "Ожидание окна «Видеоповтор iPhone»…"
                                     : "Ожидание звонка в Telegram или FaceTime…"
        setStatus(text, icon: "pip")
    }

    /// Обновляет значок в строке меню. Панель видна только при активном захвате.
    private func setStatus(_ text: String, icon: String, active: Bool = false) {
        if statusText != text || statusIcon != icon {
            statusText = text
            statusIcon = icon
            updateStatusIcon()
        }
        if startPanel?.isVisible == true { refreshStartPanel() }
        if active {
            if !paused && !panel.isVisible { panel.orderFrontRegardless() }
        } else {
            drag = nil
            dockedEdge = nil
            if tabPanel?.isVisible == true { tabPanel?.orderOut(nil) }
            videoView.phone.target = nil
            if panel.isVisible { panel.orderOut(nil) }
        }
    }

    // MARK: Выбор источника

    private func sourceAppsRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            guard let id = app.bundleIdentifier else { return false }
            return id == mirroringID || callApps[id] != nil
        }
    }

    private func poll() async {
        guard !isPolling else { pollAgain = true; return }
        isPolling = true
        defer { finishPoll() }
        if sourceChanged || mustStop {
            sourceChanged = false
            mustStop = false
            await capturer.stop()
        }
        guard !paused, !sourceChanged, !mustStop else { return }

        let allowed = CGPreflightScreenCaptureAccess()
        if recordingAccess != allowed {
            appLog.info("macOS recording permission: \(allowed, privacy: .public)")
            recordingAccess = allowed
        }
        // Без доступа перечисление окон через ScreenCaptureKit само
        // инициирует запрос. Здесь разрешено только тихо ждать переключателя.
        guard allowed else {
            phoneWindow = nil
            callWindows.removeAll()
            setStatus("Нет доступа к записи экрана. Откройте «Разрешения TelegramPiP…».",
                      icon: "exclamationmark.triangle")
            await capturer.stop()
            return
        }

        // Если все приложения-источники закрыты, ждём уведомления NSWorkspace.
        // Редкая запасная проверка не запрашивает список окон.
        noApplications = capturer.windowID == nil && !sourceAppsRunning()
        if noApplications {
            phoneWindow = nil
            callWindows.removeAll()
            launchWindowIDs.removeAll()
            resumeWindowID = nil
            phoneWasOnScreen = nil
            if case .window = source { source = .calls }
            showWaiting()
            return
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else {
            guard !paused, !sourceChanged else { return }
            await capturer.stop()
            guard !paused, !sourceChanged else { return }
            setStatus("macOS не удалось получить список окон.",
                      icon: "exclamationmark.triangle")
            return
        }

        guard !paused, !sourceChanged, !mustStop else { return }
        let windows = content.windows.filter { w in
            w.frame.width >= 120 && w.frame.height >= 120
        }
        phoneWindow = mirroringWindow(windows)
        callWindows = windows.filter { w in
            guard let id = w.owningApplication?.bundleIdentifier else { return false }
            return w.windowLayer == 0 && callApps[id] != nil
        }
        let ids = Set(callWindows.map(\.windowID))
        // Запоминаем первые окна каждого приложения отдельно. Telegram может
        // запуститься позднее FaceTime или пересоздать своё главное окно.
        launchWindowIDs.formIntersection(ids)
        let knownApps = Set(callWindows.compactMap { window in
            launchWindowIDs.contains(window.windowID) ? window.owningApplication?.bundleIdentifier : nil
        })
        for window in callWindows {
            if let owner = window.owningApplication?.bundleIdentifier, !knownApps.contains(owner) {
                launchWindowIDs.insert(window.windowID)
            }
        }
        if case .window(let id) = source, !ids.contains(id) { source = .calls }

        guard let target = pickTarget() else {
            resumeWindowID = nil
            phoneWasOnScreen = nil
            videoView.showCaptureNotice(nil)
            videoView.phone.target = nil
            await capturer.stop()
            if !paused && !sourceChanged { showWaiting() }
            return
        }

        let returningToScreen = source == .iPhone && phoneWasOnScreen == false && target.isOnScreen
        phoneWasOnScreen = source == .iPhone ? target.isOnScreen : nil
        let stale = capturer.suspended || (capturer.lastFrameTime.map { ProcessInfo.processInfo.systemUptime - $0 > 3 } ?? true)
        let restart = target.windowID != capturer.windowID || (returningToScreen && stale)
        if restart || target.frame.size != capturedSize {
            videoView.phone.target = nil
            panel.hasShadow = source != .iPhone
        }
        if restart || capturedSize != target.frame.size {
            nativeScale = CGFloat(SCContentFilter(desktopIndependentWindow: target).pointPixelScale)
        }
        let profile = captureProfile(target)
        if restart {
            do {
                try await capturer.start(target, profile: profile)
                guard !paused, !sourceChanged, !mustStop else { return }
                capturedSize = target.frame.size
                fitPanelToAspect()
            } catch {
                guard !paused, !sourceChanged else { return }
                setStatus("Не удалось захватить окно: \(error.localizedDescription)", icon: "exclamationmark.triangle")
                return
            }
        } else {
            let changedSize = target.frame.size != capturedSize
            let settled = drag == nil && !panel.inLiveResize && ProcessInfo.processInfo.systemUptime >= resizingUntil
            if changedSize || (settled && profile != capturer.profile) {
                do {
                    try await capturer.resize(to: target.frame.size, profile: profile)
                    guard !paused, !sourceChanged, !mustStop, capturer.windowID == target.windowID else { return }
                    if changedSize {
                        capturedSize = target.frame.size
                        fitPanelToAspect()
                    }
                } catch {
                    // Если поменялось только качество, сохраняем работающий поток.
                    if changedSize {
                        await capturer.stop()
                        if !paused && !sourceChanged { showWaiting() }
                        return
                    }
                }
            }
        }
        guard !paused, !sourceChanged, !mustStop, capturer.windowID == target.windowID else { return }
        resumeWindowID = nil
        let app = target.owningApplication.flatMap { callApps[$0.bundleIdentifier] } ?? mirroringName
        if source == .iPhone {
            updatePhoneStatus()
            return
        }
        updateControls()
        videoView.showCaptureNotice(nil)
        setStatus("Показывается «\(app)»", icon: "pip.fill", active: true)
    }

    private func updatePhoneStatus() {
        guard source == .iPhone, !paused, !mustStop, !sourceChanged, let w = phoneWindow,
              w.windowID == capturer.windowID, w.frame.size == capturedSize else { return }
        let notice = phoneCaptureNotice(for: w)
        if reportedCapture != notice || statusText.isEmpty {
            appLog.info("iPhone window: visible=\(w.isOnScreen, privacy: .public), capture=\(notice == nil ? "live" : "waiting", privacy: .public)")
        }
        reportedCapture = notice
        updateControls()
        videoView.showCaptureNotice(notice)
        setStatus(notice ?? "Показывается «\(mirroringName)»",
                  icon: notice == nil ? "pip.fill" : "pause.rectangle", active: true)
    }

    private func phoneCaptureNotice(for window: SCWindow) -> String? {
        if capturer.suspended { return "Показ iPhone приостановлен macOS." }
        let age = capturer.lastFrameTime.map { ProcessInfo.processInfo.systemUptime - $0 }
        if !window.isOnScreen && (age ?? .infinity) > 3 {
            return "Видеоповтор вне текущего рабочего стола."
        }
        if age == nil { return "Ожидаем первый кадр iPhone…" }
        return nil
    }

    private func updateControls() {
        let w = phoneWindow
        let enabled = source == .iPhone && controlEnabled && !sourceChanged && !paused && !mustStop
                      && w.map { isPhoneScreen($0.frame.size) } == true
                      && w?.windowID == capturer.windowID && w?.frame.size == capturedSize
                      && w.map { phoneCaptureNotice(for: $0) == nil } == true
        videoView.phone.target = enabled ? w.flatMap(PhoneTarget.init) : nil
        videoView.phone.refreshAccess()
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        shortcuts?.unregister()
        videoView.phone.cancel()
    }

    private func runShortcut(_ shortcut: Shortcut) {
        switch shortcut {
        case .nextVideo: videoView.phone.swipeFeed(direction: -1)
        case .previousVideo: videoView.phone.swipeFeed(direction: 1)
        case .toggleWindow: toggleVisible()
        case .togglePassThrough: togglePassThrough()
        }
    }

    private func pickTarget() -> SCWindow? {
        if source == .iPhone { return phoneWindow }
        let windows = callWindows
        if case .window(let id) = source { return windows.first { $0.windowID == id } }
        if let cur = capturer.windowID ?? resumeWindowID, let w = windows.first(where: { $0.windowID == cur }) { return w }
        if let w = windows.first(where: { w in
            let t = (w.title ?? "").lowercased()
            return callTitleKeywords.contains { t.contains($0) }
        }) { return w }
        // Обычное окно чатов может открыться после запуска или сна.
        // Для звонка без узнаваемого заголовка ищем второе окно того же приложения.
        let fresh = windows.filter { !launchWindowIDs.contains($0.windowID) }
        return fresh.max(by: { $0.windowID < $1.windowID })
    }

    // MARK: Окошко

    private struct PanelDrag {
        let action: PanelHandles.Action
        let pointer: CGPoint
        let frame: CGRect
        let screen: NSScreen
    }

    private func setupHandles() {
        let handles = PanelHandles(frame: videoView.bounds)
        videoView.addSubview(handles)
        videoView.handles = handles
        handles.onBegin = { [weak self] action, pointer in
            guard let self, !self.passThrough, let screen = self.panel.screen ?? NSScreen.main else { return }
            self.videoView.phone.cancel()
            self.drag = PanelDrag(action: action, pointer: pointer, frame: self.panel.frame, screen: screen)
        }
        handles.onDrag = { [weak self] pointer in self?.dragPanel(to: pointer, finished: false) }
        handles.onEnd = { [weak self] pointer in self?.dragPanel(to: pointer, finished: true) }
    }

    private func dragPanel(to p: CGPoint, finished: Bool) {
        guard let drag else { return }
        defer { if finished { self.drag = nil } }
        let dx = p.x - drag.pointer.x, dy = p.y - drag.pointer.y
        let old = drag.frame
        var visible = drag.screen.visibleFrame
        if drag.action == .move {
            var frame = old.offsetBy(dx: dx, dy: dy)
            if finished {
                let destination = NSScreen.screens.first { $0.frame.contains(p) } ?? drag.screen
                visible = destination.visibleFrame
                if destination == drag.screen, hypot(dx, dy) > 4,
                   let edge = DockEdge.crossed(by: frame, visible: visible, pointer: p) {
                    dockPanel(at: edge, frame: frame, visible: visible)
                    return
                }
                if frame.height > visible.height || frame.width > visible.width {
                    frame = fittedFrame(frame, width: frame.width, source: displaySize, screen: visible)
                }
                frame = clampedFrame(frame, visible: visible)
            }
            panel.setFrame(frame, display: true)
        } else {
            let frame = resizedFrame(old, right: drag.action == .resizeRight,
                                     dx: dx, dy: dy, source: displaySize, visible: visible)
            panel.setFrame(frame, display: true)
        }
    }

    private func dockPanel(at edge: DockEdge, frame: CGRect, visible: CGRect) {
        guard !userHidden, canTogglePanel else { return }
        let tab = tabPanel ?? makeTab()
        tabPanel = tab
        dockedEdge = edge
        visibilityChanged()
        panel.setFrame(edge.restoredFrame(for: frame, visible: visible), display: false)
        tab.setFrame(edge.tabFrame(for: frame, visible: visible), display: true)
        let symbol: String
        switch edge {
        case .left: symbol = "chevron.right"
        case .right: symbol = "chevron.left"
        case .top: symbol = "chevron.down"
        case .bottom: symbol = "chevron.up"
        }
        (tab.contentView as? NSButton)?.image = NSImage(systemSymbolName: symbol,
                                                        accessibilityDescription: "Вернуть окошко")
        tab.orderFrontRegardless()
    }

    private func makeTab() -> NSPanel {
        let tab = FloatingPanel(contentRect: CGRect(x: 0, y: 0, width: 24, height: 74),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        tab.title = "Вернуть окошко TelegramPiP"
        tab.level = panel.level
        tab.collectionBehavior = panel.collectionBehavior
        tab.hidesOnDeactivate = false
        tab.backgroundColor = .clear
        tab.isOpaque = false
        tab.isMovableByWindowBackground = false
        let button = NSButton(title: "Вернуть окошко", target: self, action: #selector(restorePanel))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.contentTintColor = .white
        button.wantsLayer = true
        button.layer?.cornerRadius = 11
        button.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.84).cgColor
        button.layer?.borderWidth = 1
        button.layer?.borderColor = NSColor(white: 1, alpha: 0.25).cgColor
        button.toolTip = "Вернуть окошко TelegramPiP"
        button.menu = videoView.menu
        tab.contentView = button
        return tab
    }

    @objc private func restorePanel() {
        dockedEdge = nil
        tabPanel?.orderOut(nil)
        userHidden = false
        visibilityChanged()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        guard let panel, let area = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        drag = nil
        setPanelWidth(panel.frame.width)
        if let edge = dockedEdge { dockPanel(at: edge, frame: panel.frame, visible: area) }
    }

    @objc private func dockNearest() {
        guard let visible = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let edge: DockEdge = panel.frame.midX < visible.midX ? .left : .right
        dockPanel(at: edge, frame: panel.frame, visible: visible)
    }

    @objc private func togglePassThrough() {
        passThrough.toggle()
        drag = nil
        videoView.phone.cancel()
        videoView.handles?.isHidden = passThrough
        panel.ignoresMouseEvents = passThrough
        updateStatusIcon()
        refreshStartPanel()
    }

    private var needsPermission: Bool {
        !CGPreflightScreenCaptureAccess() || (source == .iPhone && controlEnabled && !CGPreflightPostEventAccess())
    }

    private var showAtStartup: Bool {
        UserDefaults.standard.object(forKey: "showWelcome") as? Bool ?? true
    }

    private func refreshStartPanel() {
        guard let startPanel else { return }
        let key = shortcuts?.isAvailable(.togglePassThrough) == true ? Shortcut.togglePassThrough.keys : ""
        startPanel.refresh(phone: source == .iPhone, control: controlEnabled, passThrough: passThrough,
                           startup: showAtStartup, status: statusText, needsPermission: needsPermission, passKey: key)
    }

    @objc private func showStartPanel() {
        if startPanel == nil {
            let start = StartPanel()
            start.onDismiss = { [weak self] in self?.startPanel = nil }
            start.onPhone = { [weak self] in self?.choosePhone() }
            start.onCalls = { [weak self] in self?.select(.calls) }
            start.onControl = { [weak self] in self?.toggleControl() }
            start.onPassThrough = { [weak self] in self?.togglePassThrough() }
            start.onPermissions = { [weak self] in self?.showPermissions() }
            start.onStartup = { [weak self] value in
                UserDefaults.standard.set(value, forKey: "showWelcome")
                self?.refreshStartPanel()
            }
            startPanel = start
        }
        refreshStartPanel()
        if let startPanel {
            if !startPanel.isVisible { startPanel.center() }
            startPanel.orderFrontRegardless()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showStartPanel()
        return true
    }

    private func updateStatusIcon() {
        let text = passThrough ? "Пропускать клики · " + statusText : statusText
        statusItem.button?.image = NSImage(systemSymbolName: passThrough ? "cursorarrow.rays" : statusIcon,
                                            accessibilityDescription: text)
        statusItem.button?.toolTip = text
    }

    private var displaySize: CGSize {
        source == .iPhone ? phoneViewport(capturedSize).size : capturedSize
    }

    private func fitPanelToAspect() {
        guard capturedSize.width > 0, capturedSize.height > 0 else { return }
        videoView.phoneSize = source == .iPhone ? capturedSize : nil
        panel.contentAspectRatio = displaySize
        drag = nil
        setPanelWidth(panel.frame.width)
        videoView.layoutSubtreeIfNeeded()
    }

    private func setPanelWidth(_ width: CGFloat) {
        guard let screen = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let frame = fittedFrame(panel.frame, width: width, source: displaySize,
                                screen: screen.insetBy(dx: 8, dy: 8))
        panel.setFrame(frame, display: true, animate: false)
    }

    private func activateSourceApp() {
        if source == .iPhone {
            let workspace = NSWorkspace.shared
            guard let url = workspace.urlForApplication(withBundleIdentifier: mirroringID) else {
                let alert = NSAlert()
                alert.messageText = "«Видеоповтор iPhone» не найден"
                alert.informativeText = "Для этой функции требуется macOS 15 или новее."
                alert.runModal()
                return
            }
            workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error { DispatchQueue.main.async { NSApp.presentError(error) } }
            }
        } else if let app = callWindows.first(where: { $0.windowID == (capturer.windowID ?? resumeWindowID) })?.owningApplication {
            NSRunningApplication(processIdentifier: app.processID)?.activate()
        } else {
            for id in callApps.keys {
                NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.activate()
            }
        }
    }

    // MARK: Меню

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        let start = NSMenuItem(title: "Быстрый старт и настройки…", action: #selector(showStartPanel), keyEquivalent: "")
        start.target = self
        start.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        menu.addItem(start)
        let pass = NSMenuItem(title: "Пропускать клики", action: #selector(togglePassThrough), keyEquivalent: "")
        pass.target = self
        pass.state = passThrough ? .on : .off
        menu.addItem(pass)
        menu.addItem(.separator())

        let windowsItem = NSMenuItem(title: "Источник", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let auto = NSMenuItem(title: "Автоматически (Telegram и FaceTime)", action: #selector(chooseWindow(_:)), keyEquivalent: "")
        auto.target = self
        auto.state = source == .calls ? .on : .off
        sub.addItem(auto)
        let phone = NSMenuItem(title: mirroringName, action: #selector(choosePhone), keyEquivalent: "")
        phone.target = self
        phone.image = NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)
        phone.state = source == .iPhone ? .on : .off
        sub.addItem(phone)
        sub.addItem(.separator())
        if callWindows.isEmpty {
            sub.addItem(NSMenuItem(title: "Окна Telegram и FaceTime не найдены", action: nil, keyEquivalent: ""))
        }
        for w in callWindows {
            let app = w.owningApplication.flatMap { callApps[$0.bundleIdentifier] } ?? "?"
            let title = (w.title?.isEmpty == false ? w.title! : "Без названия")
            let item = NSMenuItem(title: "\(app): \(title)  —  \(Int(w.frame.width))×\(Int(w.frame.height))",
                                  action: #selector(chooseWindow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: w.windowID)
            item.state = source == .window(w.windowID) ? .on : .off
            sub.addItem(item)
        }
        windowsItem.submenu = sub
        menu.addItem(windowsItem)

        if source == .iPhone {
            let controls = NSMenuItem(title: "Управлять iPhone в окошке", action: #selector(toggleControl), keyEquivalent: "")
            controls.target = self
            controls.state = controlEnabled ? .on : .off
            menu.addItem(controls)
            if controlEnabled {
                let scrolling = NSMenuItem(title: "Прокрутка", action: nil, keyEquivalent: "")
                let modes = NSMenu()
                for mode in PhoneInput.ScrollMode.allCases {
                    let item = NSMenuItem(title: mode.title, action: #selector(chooseScrollMode(_:)), keyEquivalent: "")
                    item.target = self
                    item.tag = mode.rawValue
                    item.state = videoView.phone.scrollMode == mode ? .on : .off
                    modes.addItem(item)
                }
                scrolling.submenu = modes
                menu.addItem(scrolling)
                let hint = NSMenuItem(title: "⌥ + перетаскивание двигает окошко", action: nil, keyEquivalent: "")
                hint.isEnabled = false
                menu.addItem(hint)
            }
            menu.addItem(.separator())
        }

        let sizeItem = NSMenuItem(title: "Размер", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for (name, width) in [("Маленький", 240), ("Средний", 360), ("Большой", 520)] {
            let it = NSMenuItem(title: name, action: #selector(chooseSize(_:)), keyEquivalent: "")
            it.target = self
            it.tag = width
            sizeMenu.addItem(it)
        }
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)

        let alphaItem = NSMenuItem(title: "Прозрачность", action: nil, keyEquivalent: "")
        let alphaMenu = NSMenu()
        for percent in [100, 85, 70, 50] {
            let it = NSMenuItem(title: "\(percent)%", action: #selector(chooseAlpha(_:)), keyEquivalent: "")
            it.target = self
            it.tag = percent
            it.state = Int((panel.alphaValue * 100).rounded()) == percent ? .on : .off
            alphaMenu.addItem(it)
        }
        alphaItem.submenu = alphaMenu
        menu.addItem(alphaItem)

        menu.addItem(.separator())
        let keys = NSMenuItem(title: "Горячие клавиши", action: nil, keyEquivalent: "")
        let shortcutMenu = NSMenu()
        shortcutMenu.autoenablesItems = false
        let toggleTitle = dockedEdge != nil ? "Вернуть окошко" : (panel.isVisible ? "Скрыть окошко" : "Показать окошко")
        for (shortcut, label) in [(Shortcut.nextVideo, "Следующий ролик"),
                                  (.previousVideo, "Предыдущий ролик"), (.toggleWindow, toggleTitle),
                                  (.togglePassThrough, "Пропускать клики")] {
            let displayKeys = shortcuts?.isAvailable(shortcut) == true ? shortcut.keys : "сочетание недоступно"
            let item = NSMenuItem(title: "\(label) (\(displayKeys))", action: #selector(useShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(shortcut.rawValue)
            item.isEnabled = shortcut == .togglePassThrough ||
                (shortcut == .toggleWindow ? canTogglePanel : videoView.phone.target != nil)
            shortcutMenu.addItem(item)
        }
        keys.submenu = shortcutMenu
        menu.addItem(keys)
        let show = NSMenuItem(title: toggleTitle, action: #selector(toggleVisible), keyEquivalent: "")
        show.target = self
        show.isEnabled = canTogglePanel
        menu.addItem(show)
        if panel.isVisible {
            let tuck = NSMenuItem(title: "Свернуть к краю экрана", action: #selector(dockNearest), keyEquivalent: "")
            tuck.target = self
            menu.addItem(tuck)
        }
        let open = NSMenuItem(title: source == .iPhone ? "Открыть «Видеоповтор iPhone»" : "Открыть приложение звонка",
                              action: #selector(openSourceApp), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        if needsPermission {
            let permissions = NSMenuItem(title: "Разрешения TelegramPiP…", action: #selector(showPermissions), keyEquivalent: "")
            permissions.target = self
            menu.addItem(permissions)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Выход", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func select(_ newSource: Source) {
        userHidden = false
        resumeWindowID = nil
        idlePolls = 0
        source = newSource
        phoneWasOnScreen = nil
        reportedCapture = nil
        UserDefaults.standard.set(newSource == .iPhone, forKey: "restorePhoneSource")
        sourceChanged = true
        showWaiting()
        requestPoll()
    }

    @objc private func choosePhone() {
        if source == .iPhone && canTogglePanel { restorePanel() }
        else { select(.iPhone) }
        // При паузе список окон не обновляется. Запускаем приложение только
        // по явному запросу и только если оно не работает на другом столе.
        if NSRunningApplication.runningApplications(withBundleIdentifier: mirroringID).isEmpty {
            activateSourceApp()
        }
    }

    @objc private func chooseWindow(_ sender: NSMenuItem) {
        let id = (sender.representedObject as? NSNumber)?.uint32Value
        select(id.map(Source.window) ?? .calls)
    }

    @objc private func chooseScrollMode(_ item: NSMenuItem) {
        guard let mode = PhoneInput.ScrollMode(rawValue: item.tag) else { return }
        videoView.phone.scrollMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "phoneScrollMode")
    }
    @objc private func showPermissions() {
        let needsRecording = !CGPreflightScreenCaptureAccess()
        let pane = needsRecording ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        let name = needsRecording ? "Запись экрана" : "Универсальный доступ"
        let alert = NSAlert()
        alert.messageText = name
        alert.informativeText = "Добавьте TelegramPiP из открытой папки с приложением."
        alert.addButton(withTitle: "Открыть настройки")
        alert.addButton(withTitle: "Закрыть")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func toggleControl() {
        controlEnabled.toggle()
        UserDefaults.standard.set(controlEnabled, forKey: "controlPhone")
        refreshStartPanel()
        updateControls()
    }

    @objc private func chooseSize(_ sender: NSMenuItem) { setPanelWidth(CGFloat(sender.tag)) }
    @objc private func chooseAlpha(_ sender: NSMenuItem) { panel.alphaValue = CGFloat(sender.tag) / 100 }
    @objc private func openSourceApp() { activateSourceApp() }

    @objc private func useShortcut(_ item: NSMenuItem) {
        if let shortcut = Shortcut(rawValue: UInt32(item.tag)) { runShortcut(shortcut) }
    }

    @objc private func toggleVisible() {
        guard canTogglePanel else { return }
        if dockedEdge != nil || userHidden { restorePanel(); return }
        userHidden = true
        visibilityChanged()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    app.run()
}
