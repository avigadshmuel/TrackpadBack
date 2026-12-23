// TrackpadBack: two- and three-finger taps send shortcuts.
// A double tap, or a tap with Shift held, sends the second shortcut.
// Four-finger taps, or a four-finger vertical scroll, step through the Cmd+Tab app switcher.
// A three-finger sideways swipe switches windows of the front app (Cmd+`).
import Cocoa
import ApplicationServices
import IOKit

// The system log hides NSLog text as <private>, so keep our own log file.
let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TrackpadBack.log")
let logFile: FileHandle? = {
    // Start fresh once it passes 1 MB.
    if let size = try? logURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 1_000_000 {
        try? FileManager.default.removeItem(at: logURL)
    }
    if !FileManager.default.fileExists(atPath: logURL.path) {
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
    }
    let handle = try? FileHandle(forWritingTo: logURL)
    handle?.seekToEndOfFile()
    return handle
}()
let logTimeFormat: DateFormatter = {
    let format = DateFormatter()
    format.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return format
}()

func note(_ message: String) {
    let line = "\(logTimeFormat.string(from: Date())) \(message)\n"
    logFile?.write(line.data(using: .utf8)!)
}

struct Shortcut {
    let name: String
    let key: CGKeyCode
    let flags: CGEventFlags
    // Zero-based mouse button sent instead of the key, when mouse buttons are on.
    var mouseButton: Int64? = nil
    // Menu item to press instead of the key: its shortcut letter and AX modifier mask.
    var menuChar: String? = nil
    var menuModifiers: Int = 0
}

// Send Back/Forward as mouse buttons 4/5 instead of Cmd+[ / Cmd+].
// Switch back without a rebuild: defaults write local.trackpadback useMouseButtons -bool false
let useMouseButtons = UserDefaults.standard.object(forKey: "useMouseButtons") as? Bool ?? true

// A three-finger sideways swipe this long, in mm, switches windows once per swipe.
// Change it without a rebuild: defaults write local.trackpadback windowSwipeMM -float 20
let windowSwipeFingers = 3
let windowSwipeMM = Float(UserDefaults.standard.object(forKey: "windowSwipeMM") as? Double ?? 15)
let nextWindow = Shortcut(name: "Next window", key: 0x32, flags: .maskCommand)                   // Cmd+`
let previousWindow = Shortcut(name: "Previous window", key: 0x32, flags: [.maskCommand, .maskShift]) // Cmd+Shift+`

let tapActions: [Int: (single: Shortcut, double: Shortcut)] = [
    2: (Shortcut(name: "Back", key: 0x21, flags: .maskCommand, mouseButton: 3),      // Cmd+[
        Shortcut(name: "Forward", key: 0x1E, flags: .maskCommand, mouseButton: 4)),  // Cmd+]
    3: (Shortcut(name: "Close", key: 0x0D, flags: .maskCommand,                      // Cmd+W
                 menuChar: "W"),
        Shortcut(name: "Reopen", key: 0x11, flags: [.maskCommand, .maskShift],       // Cmd+Shift+T
                 menuChar: "T", menuModifiers: 1)), // 1 = Shift (kAXMenuItemModifierShift)
]

// Tap tuning.
let maxTapSeconds = 0.30
// Two fingers resting to stop a scroll look like a tap, so two-finger taps must be quicker.
let maxTwoFingerTapSeconds = 0.15
let ignoreTwoFingerTapsAfterScrollSeconds = 0.5
let maxTapMove: Float = 0.03 // fraction of trackpad width/height

// MultitouchSupport is a private framework, so load it at runtime.
typealias MTDeviceRef = UnsafeMutableRawPointer
typealias MTFrameCallback = @convention(c) (MTDeviceRef?, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32

struct MTPoint { var x: Float; var y: Float }
struct MTVector { var position: MTPoint; var velocity: MTPoint }
struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var fingerID: Int32
    var handID: Int32
    var normalized: MTVector
    var size: Float
    var zero1: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var mm: MTVector
    var zero2: (Int32, Int32)
    var density: Float
}

let mt = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
func sym<T>(_ name: String) -> T {
    guard let p = dlsym(mt, name) else { fatalError("missing \(name)") }
    return unsafeBitCast(p, to: T.self)
}
let MTDeviceCreateList: @convention(c) () -> Unmanaged<CFArray> = sym("MTDeviceCreateList")
let MTRegisterContactFrameCallback: @convention(c) (MTDeviceRef, MTFrameCallback) -> Void = sym("MTRegisterContactFrameCallback")
let MTUnregisterContactFrameCallback: @convention(c) (MTDeviceRef, MTFrameCallback) -> Void = sym("MTUnregisterContactFrameCallback")
let MTDeviceStart: @convention(c) (MTDeviceRef, Int32) -> Void = sym("MTDeviceStart")
let MTDeviceStop: @convention(c) (MTDeviceRef) -> Void = sym("MTDeviceStop")
// Width and height in hundredths of a millimeter.
let MTDeviceGetSensorSurfaceDimensions: @convention(c) (MTDeviceRef, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>) -> Int32 = sym("MTDeviceGetSensorSurfaceDimensions")

precondition(MemoryLayout<MTTouch>.stride == 96, "MTTouch layout changed")

// Tap state for the current touch, from first finger down to last finger up.
let lock = NSLock()
var touchStart = 0.0
var maxFingers = 0
var moved = false
var startPositions: [Int32: MTPoint] = [:]
// Widest gap seen between two fingers in this touch, in mm.
var maxSpreadMM: Float = 0
// Four-finger scroll: where the fingers were at the last switcher step, in mm.
var scrollBase: (x: Float, y: Float)?
var scrolledSwitcher = false
// With the system four-finger swipe off, four fingers also scroll the page; scrollFilter drops that.
var fourFingerTouch = false
var dropMomentum = false
// macOS moves the pointer with three or more fingers once their system swipes are off; pin it there.
var pinPointer = false
var pinLocation = CGPoint.zero
// switcherOpen, for the event filter's thread.
var switcherOpenForFilter = false
// A click dropped during a four-finger touch; its release is dropped too, even after the fingers lift.
var droppedClick = false
// Three-finger sideways swipe: where the fingers started, in mm, and whether it fired already.
var windowSwipeBase: (x: Float, y: Float)?
var windowSwiped = false
// Trackpad size in mm, keyed by device address.
var deviceSizesMM: [Int: (width: Float, height: Float)] = [:]

// Palms resting while typing land far apart; real two-finger taps are close together.
// Change it without a rebuild: defaults write local.trackpadback maxTwoFingerSpreadMM -float 40
let maxTwoFingerSpreadMM = Float(UserDefaults.standard.object(forKey: "maxTwoFingerSpreadMM") as? Double ?? 35)
// Two real fingertips can't be this close; it's one finger or a palm read as two contacts.
let minTwoFingerSpreadMM = Float(UserDefaults.standard.object(forKey: "minTwoFingerSpreadMM") as? Double ?? 10)

func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    axValue(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

// Presses the frontmost app's menu item that has this shortcut; false if the app has none.
func pressMenuItem(for shortcut: Shortcut) -> Bool {
    guard let char = shortcut.menuChar, let app = NSWorkspace.shared.frontmostApplication else { return false }
    let appElement = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(appElement, 0.5)
    guard let menuBar = axValue(appElement, kAXMenuBarAttribute) else { return false }

    // Only top-level menu items: skips huge submenus like Bookmarks and History.
    var found: AXUIElement?
    for barItem in axChildren(menuBar as! AXUIElement) {
        for menu in axChildren(barItem) {
            for item in axChildren(menu) {
                guard (axValue(item, kAXMenuItemCmdCharAttribute) as? String)?.uppercased() == char,
                      axValue(item, kAXMenuItemCmdModifiersAttribute) as? Int == shortcut.menuModifiers
                else { continue }
                if axValue(item, kAXEnabledAttribute) as? Bool == true {
                    AXUIElementPerformAction(item, kAXPressAction as CFString)
                    return true
                }
                found = item
            }
        }
    }
    // A disabled match (say, nothing to reopen) means the key would do nothing either.
    return found != nil
}

// Four-finger taps step through the app switcher: Cmd stays down between taps
// and is released once no tap comes for this long.
// Change it without a rebuild: defaults write local.trackpadback switcherSeconds -float 0.8
let switcherFingers = 4
let switcherSeconds = UserDefaults.standard.object(forKey: "switcherSeconds") as? Double ?? 0.6
var switcherRelease: DispatchWorkItem?
var switcherOpen = false

// A four-finger vertical scroll moves one app per this many mm; lifting the fingers picks it.
// Change it without a rebuild: defaults write local.trackpadback switcherScrollStepMM -float 15
let switcherScrollStepMM = Float(UserDefaults.standard.object(forKey: "switcherScrollStepMM") as? Double ?? 12)

func postKey(_ key: CGKeyCode, down: Bool, flags: CGEventFlags, modifier: Bool = false) {
    let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: key, keyDown: down)
    if modifier { event?.type = .flagsChanged }
    event?.flags = flags
    event?.post(tap: .cghidEventTap)
}

// Holds Cmd down and presses Tab; backwards is Cmd+Shift+Tab.
func switcherStep(backwards: Bool) {
    if !switcherOpen { postKey(0x37, down: true, flags: .maskCommand, modifier: true) }
    switcherOpen = true
    lock.lock(); switcherOpenForFilter = true; lock.unlock()
    switcherRelease?.cancel()
    switcherRelease = nil
    let flags: CGEventFlags = backwards ? [.maskCommand, .maskShift] : .maskCommand
    postKey(0x30, down: true, flags: flags) // Tab
    postKey(0x30, down: false, flags: flags)
}

func switcherTap() {
    switcherStep(backwards: shiftIsDown())
    note("sent Switch")

    let release = DispatchWorkItem { finishSwitcher() }
    switcherRelease = release
    DispatchQueue.main.asyncAfter(deadline: .now() + switcherSeconds, execute: release)
}

// Positive steps move forward, negative ones backwards.
func switcherScroll(_ steps: Int) {
    for _ in 0..<abs(steps) { switcherStep(backwards: steps < 0) }
    note("sent Switch scroll \(steps > 0 ? "+" : "")\(steps)")
}

func finishSwitcher() {
    guard switcherOpen else { return }
    switcherOpen = false
    lock.lock(); switcherOpenForFilter = false; lock.unlock()
    switcherRelease?.cancel()
    switcherRelease = nil
    postKey(0x37, down: false, flags: [], modifier: true)
}

func send(_ shortcut: Shortcut) {
    // Any other action picks the app first, so it doesn't run with Cmd held.
    finishSwitcher()
    // Without permission, macOS drops the key events silently.
    let trusted = AXIsProcessTrusted()
    delegate.statusItem.button?.image = NSImage(
        systemSymbolName: trusted ? "arrow.uturn.backward" : "exclamationmark.triangle",
        accessibilityDescription: "Trackpad Back")
    if !trusted { note("no Accessibility permission") }

    let source = CGEventSource(stateID: .hidSystemState)
    if useMouseButtons, let button = shortcut.mouseButton {
        let location = CGEvent(source: nil)?.location ?? .zero
        for type in [CGEventType.otherMouseDown, .otherMouseUp] {
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location,
                                mouseButton: CGMouseButton(rawValue: UInt32(button))!)
            event?.setIntegerValueField(.mouseEventButtonNumber, value: button)
            event?.post(tap: .cghidEventTap)
        }
        note("sent \(shortcut.name) (mouse button \(button + 1))")
        return
    }
    if pressMenuItem(for: shortcut) {
        note("sent \(shortcut.name) (menu)")
        return
    }
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: shortcut.key, keyDown: down)
        event?.flags = shortcut.flags
        event?.post(tap: .cghidEventTap)
    }
    // Release the modifiers explicitly, or macOS keeps Shift (and Cmd) marked as held.
    for modifierKey: CGKeyCode in [0x38, 0x37] { // Shift, Cmd
        let release = CGEvent(keyboardEventSource: source, virtualKey: modifierKey, keyDown: false)
        release?.type = .flagsChanged
        release?.flags = []
        release?.post(tap: .cghidEventTap)
    }
    note("sent \(shortcut.name)")
}

// A single tap waits this long for the next touch before it fires; 0 turns double tap off.
// Change it without a rebuild: defaults write local.trackpadback doubleTapSeconds -float 0.15
let doubleTapSeconds = UserDefaults.standard.object(forKey: "doubleTapSeconds") as? Double ?? 0.2
// Finger count of a single tap waiting for a possible second tap.
var pendingTap: (fingers: Int, work: DispatchWorkItem)?
// A touch began while a tap was pending; that touch decides single or double.
var heldTap: Int?

// Read the physical Shift keys: the Shift flag on our own Cmd+Shift+T sticks in the system flag state.
func shiftIsDown() -> Bool {
    CGEventSource.keyState(.hidSystemState, key: 0x38) || CGEventSource.keyState(.hidSystemState, key: 0x3C)
}

// These run on the main queue.
// A two-finger click is a right-click, not a tap.
var clickedDuringTouch = false
var lastScrollTime = 0.0
var touchSoonAfterScroll = false
var secondsSinceScroll = 0.0

func onTouchBegan() {
    clickedDuringTouch = false
    secondsSinceScroll = ProcessInfo.processInfo.systemUptime - lastScrollTime
    touchSoonAfterScroll = secondsSinceScroll < ignoreTwoFingerTapsAfterScrollSeconds
    if let pending = pendingTap {
        pending.work.cancel()
        pendingTap = nil
        heldTap = pending.fingers
    }
}

func onTouchEnded(tapFingers: Int?) {
    let held = heldTap
    heldTap = nil
    if tapFingers == switcherFingers && !clickedDuringTouch {
        if let held { send(tapActions[held]!.single) }
        switcherTap()
        return
    }
    if let fingers = tapFingers, clickedDuringTouch {
        note("ignored \(fingers)-finger tap: it clicked")
    } else if tapFingers == 2 && touchSoonAfterScroll {
        note(String(format: "ignored two-finger tap: %.2f s after a scroll", secondsSinceScroll))
    }
    guard let fingers = tapFingers, !clickedDuringTouch, !(fingers == 2 && touchSoonAfterScroll),
          let action = tapActions[fingers] else {
        if let held { send(tapActions[held]!.single) }
        return
    }
    if let held, held != fingers { send(tapActions[held]!.single) }

    let shift = shiftIsDown()
    if shift { note("Shift is down") }
    if held == fingers || shift {
        send(action.double)
    } else if doubleTapSeconds <= 0 {
        send(action.single)
    } else {
        let work = DispatchWorkItem {
            pendingTap = nil
            send(action.single)
        }
        pendingTap = (fingers, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapSeconds, execute: work)
    }
}

let onFrame: MTFrameCallback = { device, data, count, timestamp, _ in
    lock.lock()
    defer { lock.unlock() }

    let n = Int(count)
    if n > 0, let data {
        if maxFingers == 0 {
            touchStart = timestamp
            DispatchQueue.main.async(execute: onTouchBegan)
        }
        maxFingers = max(maxFingers, n)
        if maxFingers >= switcherFingers { fourFingerTouch = true }
        if n >= 3 && !pinPointer {
            // Pin it where it is now: moving it back to where the touch began looks like a jump.
            pinPointer = true
            pinLocation = CGEvent(source: nil)?.location ?? .zero
        }
        let touches = data.bindMemory(to: MTTouch.self, capacity: n)
        for i in 0..<n {
            let pos = touches[i].normalized.position
            if let start = startPositions[touches[i].identifier] {
                if hypot(pos.x - start.x, pos.y - start.y) > maxTapMove { moved = true }
            } else {
                startPositions[touches[i].identifier] = pos
            }
        }
        if n == 2, let device, let size = deviceSizesMM[Int(bitPattern: device)] {
            let a = touches[0].normalized.position, b = touches[1].normalized.position
            maxSpreadMM = max(maxSpreadMM, hypot((a.x - b.x) * size.width, (a.y - b.y) * size.height))
        }
        if n == switcherFingers, let device, let size = deviceSizesMM[Int(bitPattern: device)] {
            var x: Float = 0, y: Float = 0
            for i in 0..<n {
                x += touches[i].normalized.position.x * size.width / Float(n)
                y += touches[i].normalized.position.y * size.height / Float(n)
            }
            if let base = scrollBase {
                // y grows upwards, so moving the fingers down steps forward.
                let dy = base.y - y, dx = x - base.x
                let steps = Int(dy / switcherScrollStepMM)
                // The first step needs a clearly vertical move, so a sideways Spaces swipe doesn't open it.
                if steps != 0 && (scrolledSwitcher || abs(dy) > 2 * abs(dx)) {
                    scrolledSwitcher = true
                    scrollBase = (x, base.y - Float(steps) * switcherScrollStepMM)
                    DispatchQueue.main.async { switcherScroll(steps) }
                }
            } else {
                scrollBase = (x, y)
            }
        } else {
            scrollBase = nil
        }
        if n == windowSwipeFingers, !windowSwiped, let device, let size = deviceSizesMM[Int(bitPattern: device)] {
            var x: Float = 0, y: Float = 0
            for i in 0..<n {
                x += touches[i].normalized.position.x * size.width / Float(n)
                y += touches[i].normalized.position.y * size.height / Float(n)
            }
            if let base = windowSwipeBase {
                let dx = x - base.x, dy = y - base.y
                // Clearly sideways, so a Mission Control swipe up or down doesn't fire it.
                if abs(dx) >= windowSwipeMM && abs(dx) > 2 * abs(dy) {
                    windowSwiped = true
                    DispatchQueue.main.async { send(dx < 0 ? nextWindow : previousWindow) }
                }
            } else {
                windowSwipeBase = (x, y)
            }
        } else if n != windowSwipeFingers {
            windowSwipeBase = nil
        }
    } else if maxFingers > 0 {
        var isTap = (tapActions[maxFingers] != nil || maxFingers == switcherFingers) && !moved
            && timestamp - touchStart < (maxFingers == 2 ? maxTwoFingerTapSeconds : maxTapSeconds)
        if isTap && maxFingers == 2 {
            let spread = Int(maxSpreadMM.rounded())
            if maxSpreadMM > maxTwoFingerSpreadMM || maxSpreadMM < minTwoFingerSpreadMM {
                isTap = false
                DispatchQueue.main.async { note("ignored two-finger tap: fingers \(spread) mm apart") }
            } else {
                DispatchQueue.main.async { note("two-finger tap: fingers \(spread) mm apart") }
            }
        }
        let fingers = isTap ? maxFingers : nil
        if scrolledSwitcher {
            DispatchQueue.main.async {
                if let held = heldTap { heldTap = nil; send(tapActions[held]!.single) }
                finishSwitcher()
            }
        } else {
            DispatchQueue.main.async { onTouchEnded(tapFingers: fingers) }
        }
        maxFingers = 0
        moved = false
        maxSpreadMM = 0
        scrollBase = nil
        scrolledSwitcher = false
        windowSwipeBase = nil
        windowSwiped = false
        if fourFingerTouch { dropMomentum = true }
        pinPointer = false
        fourFingerTouch = false
        startPositions.removeAll()
    }
    return 0
}

// Drops scroll events and clicks from four-finger touches, including the scroll momentum after
// the fingers lift, pins the pointer during touches of three or more fingers, and keeps Cmd on
// keys pressed while the switcher is open.
// It runs on its own thread, so a busy main thread can't stall input.
var scrollTap: CFMachPort?
let scrollFilter: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let scrollTap { CGEvent.tapEnable(tap: scrollTap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    lock.lock()
    defer { lock.unlock() }
    switch type {
    case .keyDown, .keyUp:
        // Keys pressed while our switcher is open (Q, H) must carry Cmd, or the switcher closes.
        if switcherOpenForFilter && !event.flags.contains(.maskCommand) {
            let key = event.getIntegerValueField(.keyboardEventKeycode), dir = type == .keyDown ? "down" : "up"
            DispatchQueue.main.async { note("added Cmd to key \(key) \(dir)") }
            event.flags.insert(.maskCommand)
        }
        return Unmanaged.passUnretained(event)
    case .mouseMoved:
        if pinPointer {
            // Dropping the event doesn't stop the pointer, and CGAssociateMouseAndMouseCursorPosition
            // works only for the front app, so move it back.
            if hypot(event.location.x - pinLocation.x, event.location.y - pinLocation.y) > 0.5 {
                CGWarpMouseCursorPosition(pinLocation)
            }
            return nil
        }
        return Unmanaged.passUnretained(event)
    case .leftMouseDown, .rightMouseDown:
        // A click would pick an app or close the switcher before the fingers lift.
        if fourFingerTouch {
            droppedClick = true
            DispatchQueue.main.async { note("ignored click during four-finger touch") }
            return nil
        }
        return Unmanaged.passUnretained(event)
    case .leftMouseUp, .rightMouseUp, .leftMouseDragged, .rightMouseDragged:
        if droppedClick {
            if type == .leftMouseUp || type == .rightMouseUp { droppedClick = false }
            return nil
        }
        return Unmanaged.passUnretained(event)
    default:
        break
    }
    // A new scroll gesture (phase 1 = began) ends the momentum from the last four-finger touch.
    if event.getIntegerValueField(.scrollWheelEventScrollPhase) == 1 { dropMomentum = false }
    let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0
    if fourFingerTouch || (momentum && dropMomentum) { return nil }
    return Unmanaged.passUnretained(event)
}

func startScrollFilter() {
    let types: [CGEventType] = [.scrollWheel, .keyDown, .keyUp, .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                .rightMouseDown, .rightMouseUp, .rightMouseDragged]
    let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: mask, callback: scrollFilter, userInfo: nil) else {
        note("could not filter scroll events (Accessibility permission?)")
        return
    }
    scrollTap = tap
    let thread = Thread {
        CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopRun()
    }
    thread.name = "event filter"
    thread.start()
}

func deviceList(_ array: CFArray) -> [MTDeviceRef] {
    (0..<CFArrayGetCount(array)).map { UnsafeMutableRawPointer(mutating: CFArrayGetValueAtIndex(array, $0)!) }
}

// Keep the array so the devices stay alive.
var devices: CFArray?

func startDevices() {
    if let old = devices {
        for d in deviceList(old) {
            MTUnregisterContactFrameCallback(d, onFrame)
            MTDeviceStop(d)
        }
    }
    let list = MTDeviceCreateList().takeRetainedValue()
    for d in deviceList(list) {
        var width: Int32 = 0, height: Int32 = 0
        _ = MTDeviceGetSensorSurfaceDimensions(d, &width, &height)
        lock.lock()
        deviceSizesMM[Int(bitPattern: d)] = (Float(width) / 100, Float(height) / 100)
        lock.unlock()
        note("device \(width / 100) x \(height / 100) mm")
        MTRegisterContactFrameCallback(d, onFrame)
        MTDeviceStart(d, 0)
    }
    devices = list
    note("listening on \(CFArrayGetCount(list)) device(s)")
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Posting key events needs Accessibility permission; this shows the prompt once.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        note("Accessibility permission \(trusted ? "on" : "off")")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: "Trackpad Back")
        let menu = NSMenu()
        menu.addItem(withTitle: "Two-finger tap = Back", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "Three-finger tap = Close", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "Double tap or Shift+tap = Forward / Reopen", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "Four-finger taps = Cmd+Tab, once per tap", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "Four-finger vertical scroll = pick an app in Cmd+Tab", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "Three-finger sideways swipe = next window (Cmd+`)", action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu

        startDevices()
        startScrollFilter()

        // Pick up a trackpad that reconnects, or devices reset by sleep.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            startDevices()
        }
        watchForNewTrackpads()
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
            clickedDuringTouch = true
        }
        // Zero-delta scroll events come from fingers merely landing, so skip them.
        // Skip momentum too: it keeps going after the fingers lift, and a tap then is a real tap.
        NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { event in
            if event.momentumPhase.isEmpty && (event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0) {
                lastScrollTime = ProcessInfo.processInfo.systemUptime
            }
        }
    }
}

// A cable swaps the Bluetooth trackpad for a USB one and back, so restart on every new device.
var notifyPort: IONotificationPortRef?
var addedIterator: io_iterator_t = 0
var pendingRestart: DispatchWorkItem?

func drain(_ iterator: io_iterator_t) {
    while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
}

func watchForNewTrackpads() {
    notifyPort = IONotificationPortCreate(kIOMainPortDefault)
    IONotificationPortSetDispatchQueue(notifyPort, .main)
    IOServiceAddMatchingNotification(notifyPort, kIOFirstMatchNotification, IOServiceMatching("AppleMultitouchDevice"), { _, iterator in
        drain(iterator)
        // Give the new device a moment to come up, and fold bursts into one restart.
        pendingRestart?.cancel()
        let restart = DispatchWorkItem { startDevices() }
        pendingRestart = restart
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: restart)
    }, nil, &addedIterator)
    drain(addedIterator) // arms the notification; these devices are already running
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
