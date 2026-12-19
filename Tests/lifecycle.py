"""Generate a Swift fixture with simulated windows, permissions and app state."""
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
src = (root / "main.swift").read_text()
windows = r"""
struct MockApp {
    let bundleIdentifier: String
    let processID: pid_t = 177
}
struct MockWindow {
    let windowID: CGWindowID
    let owningApplication: MockApp?
    let title: String?
    let frame: CGRect
    let isOnScreen: Bool
    let windowLayer: Int
    init(_ id: CGWindowID, _ app: String, _ w: Int, _ h: Int, _ title: String? = nil, layer: Int = 0, visible: Bool = true) {
        windowID = id
        owningApplication = MockApp(bundleIdentifier: app)
        self.title = title
        frame = CGRect(x: 0, y: 0, width: w, height: h)
        windowLayer = layer
        isOnScreen = visible
    }
}
"""

fixtures = windows + r"""
enum Access {
    static var phoneRunning = true
    static var phoneLaunches = 0
    static var applications = true
    static var recording = true
    static var input = true
}
final class MockDefaults {
    static let standard = MockDefaults()
    private var values: [String: Any] = ["restorePhoneSource": false, "showWelcome": false]
    func object(forKey key: String) -> Any? { values[key] }
    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func set(_ value: Any?, forKey key: String) { values[key] = value }
}
extension CGEvent {
    func noPostingInTests(_ pid: pid_t) { fatalError("Unexpected event") }
}
struct MockFilter {
    let desktopIndependentWindow: MockWindow
    let pointPixelScale: Float = 2
}
@MainActor fileprivate final class Capturer {
    var profile: CaptureProfile?
    var windowID: CGWindowID?
    var onStop: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    var lastFrameTime: TimeInterval?
    var suspended = false
    var starts = 0
    var stops = 0
    var resizes = 0
    var streamSize = CGSize.zero
    var failNextResize = false
    var duringStop: (() -> Void)?
    init(layer: AVSampleBufferDisplayLayer) {}
    func start(_ w: MockWindow, profile: CaptureProfile) async throws {
        await stop()
        starts += 1
        self.profile = profile
        windowID = w.windowID
        streamSize = w.frame.size
    }
    func stop() async {
        guard windowID != nil else { return }
        stops += 1
        profile = nil
        windowID = nil
        lastFrameTime = nil
        suspended = false
        streamSize = .zero
        let hook = duringStop
        duringStop = nil
        hook?()
    }
    func resize(to size: CGSize, profile: CaptureProfile) async throws {
        precondition(windowID != nil)
        resizes += 1
        if failNextResize {
            failNextResize = false
            throw CancellationError()
        }
        self.profile = profile
        streamSize = size
    }
    func frame() {
        precondition(windowID != nil)
        let notify = lastFrameTime == nil || suspended
        suspended = false
        lastFrameTime = ProcessInfo.processInfo.systemUptime
        if notify { onFirstFrame?() }
    }
}
@MainActor struct MockContent {
    static var test = MockContent(windows: [])
    static var enumerations = 0
    static var beforeReturn: (() -> Void)?
    var windows: [MockWindow]
    static func excludingDesktopWindows(_ exclude: Bool, onScreenWindowsOnly: Bool) async throws -> MockContent {
        precondition(Access.recording, "Enumeration without permission")
        enumerations += 1
        let result = test
        let hook = beforeReturn
        beforeReturn = nil
        hook?()
        return result
    }
}
"""

src = src[:src.index("@MainActor\nfinal class Capturer")] + fixtures + src[src.index("// MARK: - Приложение"):]
src = src[:src.rindex("MainActor.assumeIsolated {")]
src = src.replace("SCWindow", "MockWindow").replace("SCShareableContent", "MockContent")
src = src.replace("SCContentFilter", "MockFilter")
src = src.replace("UserDefaults.standard", "MockDefaults.standard")
src = src.replace("CGPreflightScreenCaptureAccess()", "Access.recording")
src = src.replace("CGPreflightPostEventAccess()", "Access.input")
src = re.sub(r"(?m)^ +appLog\.\w+\(.*$", "", src)
src = src.replace(".postToPid(", ".noPostingInTests(")

def stub_method(source, name):
    decl = re.search(r"(?m)^    private func " + name + r"\([^\n]*?\)[^{\n]*\{", source)
    if not decl:
        raise RuntimeError(f"Unable to isolate {name}")
    depth = 1
    for i in range(decl.end(), len(source)):
        if source[i] == "{":
            depth += 1
        elif source[i] == "}":
            depth -= 1
            if not depth:
                return source[:decl.end()] + " /* manual polls */ }" + source[i+1:]
    raise RuntimeError(f"Unclosed {name}")

for method in ["requestPoll", "schedulePoll"]:
    src = stub_method(src, method)
src = stub_method(src, "sourceAppsRunning").replace("private func sourceAppsRunning() -> Bool { /* manual polls */ }", "private func sourceAppsRunning() -> Bool { Access.applications }")
# Exercise the actual initialization code (including its first-frame callback),
# with no status bar item, global key registrations, display or automatic polls.
src = src.replace("        setupStatusItem()\n", "")
src = src.replace("NSApp.mainMenu = mainMenu", "_ = mainMenu")
src = src.replace("NSWorkspace.shared.notificationCenter", "NotificationCenter()")
src = src.replace("NotificationCenter.default", "NotificationCenter()")
src = src.replace("statusItem.button?", "statusItem?.button?")
src = src.replace("guard let screen = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }","let screen = CGRect(x: 0, y: 0, width: 1710, height: 1074)")
src = re.sub(r"(?m)^ +shortcuts = GlobalShortcuts .*?$", "", src)
src = re.sub(r"(?m)^ +let phoneOpen = .*?$", "        let phoneOpen = false", src)
src = src.replace("NSRunningApplication.runningApplications(withBundleIdentifier: mirroringID).isEmpty", "!Access.phoneRunning")
src = stub_method(src, "activateSourceApp").replace("private func activateSourceApp() { /* manual polls */ }",
                                                    "private func activateSourceApp() { Access.phoneLaunches += 1 }")
# Preserve visibility semantics without showing a real window. Only rewrite
# AppController references, leaving views and access to NSPanel untouched.
head, controller = src.split("final class AppController:", 1)
controller = controller.replace("    private var panel: NSPanel!", """    private var panel: NSPanel!
    private var testVisible = false
    private var testTabVisible = false""")
controller = controller.replace("tab.orderFrontRegardless()", "testTabVisible = true")
controller = controller.replace("tabPanel?.orderOut(nil)", "testTabVisible = false")
controller = controller.replace("panel.isVisible", "testVisible")
controller = controller.replace("panel.orderOut(nil)", "testVisible = false")
controller = controller.replace("panel.orderFrontRegardless()", "testVisible = true")
controller = controller.replace("startPanel.orderFrontRegardless()", 'fatalError("Unexpected settings panel")')
src = head + "final class AppController:" + controller
src = src.replace("Task { await poll() }", "/* explicit polls only */")
for api in ["CGRequest", "CGEventPost", "CGPreflight", ".postToPid(", ".post(tap:", "UserDefaults.standard",
            ".orderFrontRegardless()", ".makeKeyAndOrderFront("]:
    assert api not in src, f"Unmocked API: {api}"

src += r"""
extension AppController {
    func exercise() async {
        applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        precondition(!panel.isVisible && !testVisible && !testTabVisible && statusItem == nil && shortcuts == nil)
        let tg = MockWindow(1, "ru.keepcoder.Telegram", 900, 600, "Telegram")
        let call = MockWindow(2, "com.apple.FaceTime", 640, 480, "Видеозвонок")
        let phone = MockWindow(3, mirroringID, 436, 955)
        let away = MockWindow(3, mirroringID, 436, 955, visible: false)
        let prefs = MockWindow(4, mirroringID, 720, 660)
        let overlay = MockWindow(5, mirroringID, 1200, 900, layer: 5)
        let landscape = MockWindow(3, mirroringID, 925, 466)
        let crop = phoneViewport(phone.frame.size)
        if #available(macOS 27, *) {
            precondition(crop == CGRect(x: 8, y: 38, width: 420, height: 909))
        }
        precondition(phoneViewport(prefs.frame.size) == prefs.frame)
        func quality(_ lowPower: Bool, _ thermal: ProcessInfo.ThermalState, _ refresh: Int,
                     width: CGFloat = 233, scale: CGFloat = 2, forPhone: Bool = true) -> CaptureProfile {
            CaptureProfile(source: forPhone ? phone.frame.size : call.frame.size, phone: forPhone,
                           nativeScale: 2, panelWidth: width, backingScale: scale, refresh: refresh,
                           lowPower: lowPower, thermal: thermal)
        }
        let standard = quality(false, .nominal, 120)
        precondition(standard.fps == 60 && quality(false, .nominal, 0).fps == 60)
        precondition(quality(false, .nominal, 120, forPhone: false).fps == 30)
        precondition(quality(false, .nominal, 25).fps == 25)
        precondition(quality(true, .nominal, 60).fps == 30)
        precondition(quality(false, .serious, 60).fps == 24)
        precondition(quality(true, .critical, 60).fps == 15)
        precondition(standard.width.isMultiple(of: 2) && standard.height.isMultiple(of: 2))
        precondition(abs(CGFloat(standard.width) * crop.width / phone.frame.width - 466) <= 1)
        precondition(abs(CGFloat(standard.height) * crop.width / phone.frame.height - 466) <= 1)
        let single = quality(false, .nominal, 60, scale: 1)
        precondition(single.width < standard.width && single.height < standard.height)
        let largest = quality(false, .nominal, 60, width: 1800)
        precondition(largest.width == 872 && largest.height == 1910)
        print("PASS capture sizing, native resolution cap, 1×/2× displays, refresh, thermal and low power limits")
        for list in [[away, prefs, overlay], [prefs, overlay, away], [prefs, phone], [landscape, prefs]] {
            precondition(mirroringWindow(list)?.windowID == 3, "Settings or overlay outranked the phone")
        }
        let screen = CGRect(x: -1536, y: 20, width: 1536, height: 768)
        for size in [crop.size, phoneViewport(landscape.frame.size).size, call.frame.size] {
            for width: CGFloat in [240, 360, 520, 2000] {
                for pos in [CGRect(x: -400,y: 500,width: 320,height: 200), CGRect(x: -1500,y: 25,width: 320,height: 200)] {
                    let f = fittedFrame(pos, width: width, source: size, screen: screen)
                    precondition(screen.contains(f) && abs(f.height - f.width * size.height / size.width) < 1)
                }
            }
        }
        print("PASS viewport, phone selection, 24 fitting cases")
        Access.applications = false
        let absentReads = MockContent.enumerations
        for _ in 0..<50 { await poll() }
        precondition(noApplications && MockContent.enumerations == absentReads && capturer.windowID == nil)
        Access.applications = true
        MockContent.test.windows = []
        await poll()
        MockContent.test.windows = [tg, away, prefs, overlay]
        await poll()
        precondition(capturer.windowID == nil)
        let contact = MockWindow(10, "ru.keepcoder.Telegram", 640, 480, "Контакт")
        let otherApp = MockWindow(11, "com.apple.FaceTime", 640, 480, "FaceTime")
        MockContent.test.windows.append(contact)
        await poll()
        precondition(capturer.windowID == 10, "Missed second window after delayed app launch")
        MockContent.test.windows = [otherApp, away]
        await poll()
        precondition(capturer.windowID == nil)
        MockContent.test.windows.append(tg)
        await poll()
        precondition(capturer.windowID == nil, "First Telegram window is not a call")
        MockContent.test.windows.append(contact)
        await poll()
        precondition(capturer.windowID == 10)
        MockContent.test.windows = [otherApp, MockWindow(12, "ru.keepcoder.Telegram", 900, 600, "Telegram")]
        await poll()
        precondition(capturer.windowID == nil, "Main window was recreated")
        MockContent.test.windows = [tg, away, prefs, overlay]
        await poll()
        precondition(capturer.windowID == nil)
        print("PASS late launch and restart with FaceTime running, second call window without a keyword")
        MockContent.test.windows.append(call)
        await poll()
        precondition(capturer.windowID == 2 && videoView.phone.target == nil)
        select(.iPhone)
        await poll()
        precondition(MockDefaults.standard.bool(forKey: "restorePhoneSource"))
        precondition(phoneWindow?.windowID == 3 && videoView.phone.target == nil)
        MockContent.test.windows = [tg, phone, prefs, call]
        await poll()
        precondition(capturer.windowID == 3 && videoView.phone.target == nil)
        let starts = capturer.starts
        capturer.frame()
        precondition(videoView.phone.target?.id == 3 && videoView.phone.canPost, "First frame did not enable input immediately")
        await poll()
        precondition(capturer.starts == starts && panel.frame.height > panel.frame.width)
        capturer.suspended = true
        capturer.onStop?()
        precondition(videoView.phone.target == nil)
        capturer.frame()
        precondition(videoView.phone.target?.id == 3 && videoView.phone.canPost)
        toggleControl()
        precondition(videoView.phone.target == nil)
        precondition(MockDefaults.standard.object(forKey: "controlPhone") as? Bool == false)
        toggleControl()
        precondition(videoView.phone.target?.id == 3 && videoView.phone.canPost)
        print("PASS source selection, first frame, suspend/resume and persisted control toggle")

        let visible = CGRect(x: 0, y: 0, width: 1710, height: 1074)
        let sizeBefore = panel.frame.size
        guard let handles = videoView.handles else { fatalError("no handles") }
        videoView.layoutSubtreeIfNeeded()
        let b = videoView.bounds
        precondition(videoView.hitTest(CGPoint(x:b.midX, y:b.midY)) === videoView)
        precondition(videoView.hitTest(CGPoint(x:b.midX, y:b.maxY - 10)) === handles)
        precondition(videoView.hitTest(CGPoint(x:27, y:17)) === handles)
        precondition(videoView.hitTest(CGPoint(x:b.width - 27, y:17)) === handles)
        precondition(testVisible && canTogglePanel && !paused)
        for edge in [DockEdge.right, .left, .top, .bottom] {
            let reads = MockContent.enumerations
            let previousStarts = capturer.starts
            let previousStops = capturer.stops
            dockPanel(at: edge, frame: panel.frame, visible: visible)
            await poll()
            precondition(paused && canTogglePanel && !testVisible && testTabVisible)
            precondition(dockedEdge == edge && videoView.phone.target == nil && capturer.windowID == nil)
            precondition(visible.contains(tabPanel!.frame) && panel.frame.size == sizeBefore)
            if edge == .right {
                setSleep(.display, active: true)
                await poll()
                setSleep(.display, active: false)
                await poll()
                precondition(paused && dockedEdge == edge && testTabVisible)
            }
            for _ in 0..<20 { await poll() }
            precondition(MockContent.enumerations == reads && capturer.stops == previousStops + 1,
                         "Parked window continued enumerating or stopping its source")
            if edge == .left { restorePanel() } else { runShortcut(.toggleWindow) }
            await poll()
            precondition(!paused && dockedEdge == nil && !testTabVisible)
            precondition(capturer.windowID == 3 && capturer.starts == previousStarts + 1)
            precondition(videoView.phone.target == nil, "Input enabled before the first restored frame")
            capturer.frame()
            precondition(testVisible && videoView.phone.target?.id == 3)
        }
        runShortcut(.togglePassThrough)
        await poll()
        precondition(panel.ignoresMouseEvents && handles.isHidden && controlEnabled && videoView.phone.target != nil)
        runShortcut(.togglePassThrough)
        precondition(!panel.ignoresMouseEvents && !handles.isHidden && controlEnabled)
        let liveStarts = capturer.starts
        let liveResizes = capturer.resizes
        MockContent.test.windows = [tg, away, prefs, call]
        await poll()
        MockContent.test.windows = [tg, phone, prefs, call]
        capturer.frame()
        await poll()
        precondition(capturer.starts == liveStarts && videoView.phone.target != nil)
        precondition(capturer.resizes == liveResizes, "Re-submitted unchanged capture profile")
        print("PASS hit tests, stop/restart on all four edges, no parked enumeration, click-through, live Space return")

        let hiddenReads = MockContent.enumerations
        let hiddenStarts = capturer.starts
        runShortcut(.toggleWindow)
        for _ in 0..<20 { await poll() }
        precondition(paused && canTogglePanel && !testVisible && !testTabVisible)
        precondition(capturer.windowID == nil && videoView.phone.target == nil)
        precondition(MockContent.enumerations == hiddenReads)
        runShortcut(.toggleWindow)
        await poll()
        precondition(!paused && capturer.starts == hiddenStarts + 1 && capturer.windowID == 3)
        capturer.frame()
        precondition(testVisible && videoView.phone.target?.id == 3)

        for systemFirst in [false, true] {
            let reads = MockContent.enumerations
            let previousStarts = capturer.starts
            setSleep(.display, active: true)
            setSleep(.system, active: true)
            await poll()
            precondition(paused && capturer.windowID == nil && videoView.phone.target == nil)
            setSleep(systemFirst ? .system : .display, active: false)
            await poll()
            precondition(paused && capturer.windowID == nil && MockContent.enumerations == reads)
            setSleep(systemFirst ? .display : .system, active: false)
            await poll()
            precondition(!paused && capturer.windowID == 3 && videoView.phone.target == nil)
            capturer.frame()
            await poll()
            precondition(capturer.starts == previousStarts + 1 && videoView.phone.target?.id == 3 && testVisible)
        }
        print("PASS hidden shortcut restore and overlapping display/system sleep in both wake orders")

        // Emulate callbacks during awaited operations. The two manual polls
        // stand in for the in-flight task and the queued reconciliation.
        let raceStarts = capturer.starts
        MockContent.beforeReturn = { self.toggleVisible() }
        await poll()
        await poll()
        precondition(MockContent.beforeReturn == nil && paused && !testVisible)
        precondition(capturer.windowID == nil && capturer.starts == raceStarts && videoView.phone.target == nil)
        toggleVisible()
        await poll()
        capturer.frame()
        capturer.duringStop = { self.toggleVisible() }
        toggleVisible()
        await poll()
        await poll()
        precondition(capturer.duringStop == nil && !paused && capturer.windowID == 3)
        capturer.frame()
        precondition(testVisible && videoView.phone.target?.id == 3 && capturer.starts == raceStarts + 2)
        print("PASS hide during enumeration and restore during stop")

        Access.input = false
        await poll()
        precondition(!videoView.phone.canPost && capturer.windowID == 3)
        Access.input = true
        await poll()
        precondition(videoView.phone.canPost)
        let reads = MockContent.enumerations
        Access.recording = false
        await poll()
        await poll()
        precondition(MockContent.enumerations == reads && capturer.windowID == nil)
        precondition(videoView.phone.target == nil)
        Access.recording = true
        await poll()
        precondition(capturer.windowID == 3 && videoView.phone.target == nil)
        capturer.frame()
        precondition(videoView.phone.target?.id == 3)
        print("PASS independent permission revocation and restoration, no enumeration on denial")

        MockContent.test.windows = [tg, call, landscape]
        await poll()
        precondition(capturer.streamSize == landscape.frame.size && panel.frame.width > panel.frame.height)
        capturer.frame()
        precondition(videoView.phone.target?.id == 3)
        capturer.failNextResize = true
        MockContent.test.windows = [tg, call, phone]
        await poll()
        await poll()
        precondition(capturer.streamSize == phone.frame.size && panel.frame.height > panel.frame.width,
                     "Resize failure left the stream at the previous orientation")
        dockPanel(at: .top, frame: panel.frame, visible: visible)
        await poll()
        precondition(paused && testTabVisible && canTogglePanel)
        MockContent.test.windows = [tg, call]
        toggleVisible()
        await poll()
        precondition(capturer.windowID == nil && source == .iPhone && videoView.phone.target == nil)
        precondition(!paused && !testVisible && !testTabVisible && dockedEdge == nil)
        MockContent.test.windows.append(MockWindow(6, mirroringID, 436, 955))
        await poll()
        precondition(capturer.windowID == 6 && videoView.phone.target == nil)
        capturer.frame()
        precondition(videoView.phone.target?.id == 6)
        select(.calls)
        await poll()
        precondition(capturer.windowID == 2 && videoView.phone.target == nil)
        toggleVisible()
        await poll()
        precondition(paused && capturer.windowID == nil)
        // Even if another candidate is first in the new list, resuming a
        // paused automatic call should keep the selected window if alive.
        let second = MockWindow(7, "ru.keepcoder.Telegram", 840, 620, "Звонок")
        MockContent.test.windows = [second, tg, call]
        toggleVisible()
        await poll()
        precondition(!paused && capturer.windowID == 2 && source == .calls)
        precondition(testVisible && videoView.phone.target == nil)
        MockContent.test.windows = [tg, second]
        await poll()
        precondition(capturer.windowID == 7)
        select(.window(1))
        await poll()
        precondition(capturer.windowID == 1 && testVisible && !panel.isVisible)
        print("PASS rotation, resize retry, docked source loss, reconnect, automatic call identity and manual calls")
        select(.iPhone)
        MockContent.test.windows = [phone]
        await poll()
        capturer.frame()
        let startedCount = capturer.starts
        let loopCount = 7200
        for i in 1...loopCount {
            if i % 120 == 0 {
                setSleep(.system, active: true)
                await poll()
                setSleep(.system, active: false)
            } else if i % 20 == 0 {
                toggleVisible()
                await poll()
                precondition(capturer.windowID == nil && paused)
                toggleVisible()
            }
            await poll()
            capturer.frame()
            precondition(capturer.windowID == 3 && !paused && testVisible && videoView.phone.target != nil)
        }
        precondition(capturer.starts - startedCount == 360)
        toggleVisible()
        await poll()
        Access.phoneRunning = false
        MockContent.test.windows = []
        precondition(paused && phoneWindow != nil)
        choosePhone()
        await poll()
        precondition(!paused && Access.phoneLaunches == 1 && capturer.windowID == nil)
        Access.phoneRunning = true
        MockContent.test.windows = [away]
        await poll()
        toggleVisible()
        await poll()
        choosePhone()
        await poll()
        precondition(!paused && Access.phoneLaunches == 1 && capturer.windowID == 3)
        print("PASS explicit phone choice after app quit during pause, no activation on another Space")
        print("PASS 7200 synthetic polls, 300 hides and 60 sleep/wake cycles. Zero duplicate starts")
        print("PASS no window enumeration if source apps are absent and no capture on normal Telegram launch")
    }
}
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
        await AppController().exercise()
        exit(0)
    }
    app.run()
}
"""
print(src)
