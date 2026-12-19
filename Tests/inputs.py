from pathlib import Path
src=(Path(__file__).resolve().parents[1] / 'main.swift').read_text()
section=src[src.index('// MARK: - Управление'):src.index('private final class FloatingPanel')]
section=section.replace('SCWindow','TestWindow').replace('CGPreflightPostEventAccess()', 'permissionGranted()').replace('event.postToPid(window.pid)', 'record(event,window.pid)')
section = section[:section.index('    private enum BackgroundWindow')] + '''
    private var inside = false
    var focusChanged = false
    private var inputWindow: PhoneTarget?
    private var readyAt: TimeInterval = 0
    private func beginInput(_ window: PhoneTarget) {
        if initialDelay { readyAt = ProcessInfo.processInfo.systemUptime + 0.14 }
    }
    private func endInput() { readyAt = 0 }
''' + section[section.index('    @discardableResult\n    private func send'):]
assert '.postToPid(' not in section and 'SLPS' not in section
print(r"""import Cocoa
import OSLog
private let appLog = Logger(.disabled)
private let mirroringID = "com.apple.ScreenContinuity"
private struct TestApp { let processID = getpid(); let bundleIdentifier = mirroringID }
private struct TestWindow {
    var owningApplication: TestApp? = TestApp()
    var windowLayer = 0
    var windowID: CGWindowID = 99
    var frame = CGRect(x: 930, y: 39, width: 436, height: 955)
}
@MainActor private var permission = true
@MainActor private var initialDelay = false
@MainActor private func permissionGranted() -> Bool { permission }
@MainActor private var delivered: [CGEvent] = []
@MainActor private func record(_ event: CGEvent, _ pid: pid_t) {
    precondition(pid == getpid() && event.getIntegerValueField(CGEventField(rawValue:51)!) == 99)
    delivered.append(event)
}
""" + section + r"""
@MainActor func runTests() {
    let driver = PhoneInput()
    let target = PhoneTarget(TestWindow())!
    let bounds = CGRect(x:0,y:0,width:320,height:693)
    let center = CGPoint(x:160,y:346.5)
    func wait(_ interval: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow:interval)) }
    driver.target = target
    driver.refreshAccess()
    @MainActor func press(_ type: NSEvent.EventType,_ p: CGPoint) {
        let o = NSEvent.mouseEvent(with:type, location:p, modifierFlags:[], timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:0,context:nil,eventNumber:1,clickCount:1,pressure:type == .leftMouseUp ? 0 : 1)!
        driver.handle(o, at:p, in:bounds)
    }
    press(.leftMouseDown,.zero)
    precondition(delivered.isEmpty)
    for delay in [false,true] {
        initialDelay = delay
        press(.leftMouseDown,center)
        press(.leftMouseUp,center)
        wait(0.3)
        let moves: [CGEventType] = delay ? [.mouseMoved, .mouseMoved] : [.mouseMoved]
        precondition(delivered.map(\.type) == moves + [.leftMouseDown,.leftMouseUp])
        precondition(delivered[moves.count].location == CGPoint(x:1148,y:531.5))
        precondition(delivered[moves.count+1].timestamp > delivered[moves.count].timestamp + 60_000_000)
        delivered.removeAll()
        driver.cancel()
    }
    press(.leftMouseDown,center)
    driver.target = nil
    wait(0.22)
    precondition(delivered.map(\.type) == [.mouseMoved])
    delivered.removeAll()
    initialDelay = false
    driver.target = target
    driver.refreshAccess()
    press(.leftMouseDown,center)
    press(.leftMouseDragged,CGPoint(x:-100,y:1200))
    driver.cancel()
    precondition(delivered.last?.type == .leftMouseUp && delivered.last!.location == CGPoint(x:938,y:77))
    delivered.removeAll()
    print("PASS tap, quick tap, cancelled pending tap, rounded corners, cropped coordinates and drag release")
    initialDelay = true
    press(.leftMouseDown,center)
    press(.leftMouseUp,center)
    press(.leftMouseDown,CGPoint(x:120,y:220))
    press(.leftMouseUp,CGPoint(x:120,y:220))
    let swapped = PhoneTarget(TestWindow(frame:CGRect(x:100, y:150, width:436, height:955)))!
    driver.target = swapped
    initialDelay = false
    wait(0.42)
    let pair = delivered.filter { $0.type != .mouseMoved }
    precondition(pair.map(\.type) == [.leftMouseDown,.leftMouseUp,.leftMouseDown,.leftMouseUp])
    precondition(pair[0].location == CGPoint(x:318,y:642.5))
    precondition(pair[2].location != pair[0].location)
    driver.target = target
    delivered.removeAll()
    driver.cancel()
    print("PASS two fast taps during warmup; moved source tracked without cancelling or duplicating")
    driver.scrollMode = .feed
    @MainActor func scroll(_ delta:Int32,_ phase:Int64,_ momentum:Int64=0,_ horizontal:Int32=0) {
        let event = CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:2,wheel1:delta,wheel2:horizontal,wheel3:0)!
        event.setIntegerValueField(.scrollWheelEventScrollPhase,value:phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase,value:momentum)
        driver.handle(NSEvent(cgEvent:event)!,at:center,in:bounds)
    }
    scroll(0,1)
    for _ in 1...8 { scroll(-8,2) }
    scroll(0,4)
    for _ in 1...6 { scroll(-22,0,2) }
    scroll(0,0,3)
    wait(0.045)
    scroll(0,1)
    scroll(45,2)
    scroll(0,4)
    wait(0.74)
    let timestamps = delivered.map(\.timestamp)
    precondition(timestamps.first! > 0 && zip(timestamps,timestamps.dropFirst()).allSatisfy{ $0 < $1 })
    let values = delivered.filter { $0.type == .scrollWheel }.map { $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) }
    precondition(delivered.filter { $0.type == .scrollWheel }.allSatisfy {
        $0.getIntegerValueField(.scrollWheelEventScrollPhase) == 0 &&
        $0.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0
    }, "Regression: the feed on this Mac requires plain wheel deltas")
    let pixels = Int64((target.size.height * 0.56).rounded())
    precondition(values.filter{$0 < 0}.reduce(0,+) == -pixels)
    precondition(values.filter{$0 > 0}.reduce(0,+) == pixels)
    precondition(delivered.filter{$0.type == .mouseMoved}.count == 2)
    delivered.removeAll()
    scroll(0,1)
    scroll(8,2,0,70)
    scroll(0,4)
    wait(0.1)
    precondition(delivered.isEmpty)
    driver.swipeFeed(direction: -1)
    driver.swipeFeed(direction: 1)
    wait(0.04)
    driver.target = nil
    let before=delivered.count
    wait(0.4)
    precondition(delivered.count == before)
    print("PASS two fast opposite swipes, momentum and horizontal rejection, cancellation, no extra events")
    delivered.removeAll()
    driver.target = target
    driver.refreshAccess()
    press(.leftMouseDown,center)
    press(.leftMouseUp,center)
    driver.swipeFeed(direction: -1)
    wait(0.45)
    let wheelIndex = delivered.firstIndex(where: { $0.type == .scrollWheel })!
    let upIndex = delivered.firstIndex(where: { $0.type == .leftMouseUp })!
    precondition(upIndex < wheelIndex)
    print("PASS swipe directly after tap and timestamps in strict order")
    delivered.removeAll()
    driver.scrollMode = .ordinary
    scroll(0,1)
    scroll(-70,2)
    driver.cancel()
    precondition(delivered.last?.getIntegerValueField(.scrollWheelEventScrollPhase) == 4)
    driver.scrollMode = .drag
    delivered.removeAll()
    scroll(0,1)
    scroll(-50,2)
    wait(0.04)
    precondition(delivered.last?.type == .leftMouseDragged)
    wait(0.12)
    precondition(delivered.last?.type == .leftMouseUp)
    delivered.removeAll()
    permission=false
    driver.refreshAccess()
    press(.leftMouseDown,center)
    press(.leftMouseUp,center)
    driver.swipeFeed(direction: -1)
    wait(0.2)
    precondition(delivered.isEmpty)
    print("PASS ordinary scroll end, delayed drag lift and input access denial")
}
MainActor.assumeIsolated { runTests() }
""")
