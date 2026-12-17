import AppKit
import ApplicationServices
import Darwin
import Foundation

// rex-mouse-follow-focus: keep the pointer on the Rex pane that has keyboard
// focus, so wheel events scroll the pane you are working in.
//
// It follows every session on the server, matches each session to the Rex
// window that shows it (by comparing pane rectangles with the window's
// accessibility frames), and warps the cursor when focus or layout moves.

// MARK: - Types

struct Rect: Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    var mid: CGPoint { CGPoint(x: x + w / 2, y: y + h / 2) }

    func contains(_ p: CGPoint) -> Bool {
        p.x >= x && p.x <= x + w && p.y >= y && p.y <= y + h
    }

    func approxEqual(_ other: Rect, eps: Double = 1e-4) -> Bool {
        abs(x - other.x) <= eps && abs(y - other.y) <= eps
            && abs(w - other.w) <= eps && abs(h - other.h) <= eps
    }
}

struct AxWindow {
    var frame: Rect
    var terminalFrames: [Rect]
    var isFocused: Bool
}

struct ViewInfo {
    var focused: String?
    var rectByBlock: [String: Rect]
}

struct Settings {
    var anchor = "right"
    var margin = 24.0
}

struct SessionState {
    var seen = false
    var focused: String?
    var lastRect: Rect?
    var lastLayout: [String: Rect] = [:]
    var lastScreenPane: Rect?
    var pendingRect: Rect?
    var pendingScreenPane: Rect?
    var timer: DispatchWorkItem?
}

final class ProcessTracker {
    private let lock = NSLock()
    private var processes: [Int32: Process] = [:]

    func add(_ process: Process) {
        lock.lock()
        processes[process.processIdentifier] = process
        lock.unlock()
    }

    func remove(_ process: Process) {
        lock.lock()
        processes.removeValue(forKey: process.processIdentifier)
        lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        let all = Array(processes.values)
        processes.removeAll()
        lock.unlock()
        for process in all where process.isRunning { process.terminate() }
    }
}

final class PidLock {
    private let path: String
    private var fd: Int32 = -1

    init?(path: String) {
        self.path = path
        let opened = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard opened >= 0 else {
            logInfo("cannot open pid file \(path): \(String(cString: strerror(errno)))")
            exit(1)
        }
        if flock(opened, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                var buf = [UInt8](repeating: 0, count: 64)
                let n = Darwin.read(opened, &buf, buf.count - 1)
                let existing = n > 0
                    ? String(decoding: buf[0..<n], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    : "unknown"
                logInfo("already running as \(existing)")
                close(opened)
                return nil
            }
            logInfo("cannot lock pid file \(path): \(String(cString: strerror(errno)))")
            close(opened)
            exit(1)
        }
        ftruncate(opened, 0)
        lseek(opened, 0, SEEK_SET)
        let line = "\(getpid())\n"
        _ = line.withCString { Darwin.write(opened, $0, strlen($0)) }
        fd = opened
    }

    // Unlink while the lock is still held, so a new instance can never lock a
    // file that is about to disappear.
    func releaseAndUnlink() {
        guard fd >= 0 else { return }
        unlink(path)
        close(fd)
        fd = -1
    }
}

// MARK: - Globals

let workerQueue = DispatchQueue(label: "rex-mouse-follow-focus.worker", qos: .userInteractive)
let tracker = ProcessTracker()

var dryRun = false
var verbose = false
var sessionFilter: String?
var rexExecutable = "rex"
var settings = Settings()
var configFilePath: String?
var pidLock: PidLock?

var logFD: Int32 = STDERR_FILENO
let logQueue = DispatchQueue(label: "rex-mouse-follow-focus.log")

var sessionStates: [String: SessionState] = [:]
var dirtySessions = Set<String>()
var quietSessions = Set<String>()
var drainScheduled = false
var windowCache: (stamp: Date, windows: [AxWindow])?
var axCacheDirty = true
var isShuttingDown = false
var signalSources: [DispatchSourceSignal] = []

let anchorNames: Set<String> = ["right", "center", "left"]
let skipAxRoles: Set<String> = [
    kAXMenuBarRole as String, kAXToolbarRole as String, kAXScrollBarRole as String,
    kAXButtonRole as String, kAXStaticTextRole as String, kAXImageRole as String,
    kAXCheckBoxRole as String, kAXPopUpButtonRole as String, kAXMenuRole as String,
]

// MARK: - Logging

func earlyLog(_ message: String) {
    let line = "[rex-mouse-follow-focus] \(message)\n"
    _ = line.withCString { Darwin.write(STDERR_FILENO, $0, strlen($0)) }
}

func emit(_ message: String) {
    let line = "[rex-mouse-follow-focus] \(message)\n"
    logQueue.sync {
        if logFD != STDERR_FILENO {
            var info = stat()
            if fstat(logFD, &info) == 0 && info.st_size > 65_536 {
                ftruncate(logFD, 0)
                lseek(logFD, 0, SEEK_SET)
            }
        }
        let bytes = Array(line.utf8)
        _ = bytes.withUnsafeBufferPointer { Darwin.write(logFD, $0.baseAddress, $0.count) }
    }
}

func logInfo(_ message: String) { emit(message) }

func logDebug(_ message: @autoclosure () -> String) {
    if verbose || dryRun { emit(message()) }
}

// MARK: - Settings

func reloadConfigFile(announce: Bool) {
    guard let path = configFilePath,
          let data = FileManager.default.contents(atPath: path),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        if announce { logInfo("cannot read config file \(configFilePath ?? "")") }
        return
    }
    if let anchor = object["anchor"] as? String, anchorNames.contains(anchor) {
        settings.anchor = anchor
    }
    if let number = object["margin"] as? NSNumber, number.doubleValue.isFinite, number.doubleValue >= 0 {
        settings.margin = number.doubleValue
    }
    if announce {
        logInfo("reloaded config: anchor=\(settings.anchor) margin=\(settings.margin)")
    }
}

// MARK: - Process control

func resolveExecutable(_ name: String) -> String? {
    if name.contains("/") { return name }
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    for dir in path.split(separator: ":") {
        let candidate = "\(dir)/\(name)"
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    return nil
}

// Bounded, deadlock-free subprocess: never inherit stdin, close the write end,
// read the pipe while the child runs, and kill it after the timeout.
func runRex(_ arguments: [String], timeout: TimeInterval = 2.0) -> Data? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: rexExecutable)
    process.arguments = arguments
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    tracker.add(process)
    defer { tracker.remove(process) }
    do {
        try process.run()
    } catch {
        logDebug("cannot run rex: \(error)")
        return nil
    }
    try? out.fileHandleForWriting.close()

    let timedOutLock = NSLock()
    var timedOut = false
    let deadline = DispatchWorkItem {
        timedOutLock.lock()
        if process.isRunning {
            timedOut = true
            process.terminate()
        }
        timedOutLock.unlock()
    }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)

    let fd = out.fileHandleForReading.fileDescriptor
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while true {
        let n = Darwin.read(fd, &buffer, buffer.count)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        data.append(contentsOf: buffer[0..<n])
    }
    deadline.cancel()
    try? out.fileHandleForReading.close()
    process.waitUntilExit()

    timedOutLock.lock()
    let expired = timedOut
    timedOutLock.unlock()
    if expired {
        logInfo("rex \(arguments.joined(separator: " ")) timed out after \(timeout)s")
        return nil
    }
    guard process.terminationStatus == 0 else { return nil }
    return data
}

func jsonObject(_ data: Data) -> [String: Any]? {
    try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

// MARK: - Sessions

func parseLayout(_ node: [String: Any], into map: inout [String: Rect]) {
    if let block = node["block_id"] as? String,
       let numbers = node["rect"] as? [NSNumber], numbers.count == 4 {
        map[block] = Rect(x: numbers[0].doubleValue, y: numbers[1].doubleValue,
                          w: numbers[2].doubleValue, h: numbers[3].doubleValue)
    }
    if let split = node["split"] as? [String: Any] {
        if let before = split["before"] as? [String: Any] { parseLayout(before, into: &map) }
        if let after = split["after"] as? [String: Any] { parseLayout(after, into: &map) }
    }
}

func fetchView(session: String) -> ViewInfo? {
    guard let data = runRex(["api", "call", "-s", session, "session.view"]),
          let object = jsonObject(data),
          let windows = object["windows"] as? [[String: Any]], !windows.isEmpty else { return nil }
    let active = object["active_window_id"] as? String
    let window = windows.first { ($0["window_id"] as? String) == active } ?? windows[0]
    var map: [String: Rect] = [:]
    for layer in window["layers"] as? [[String: Any]] ?? [] {
        if let layout = layer["layout"] as? [String: Any] { parseLayout(layout, into: &map) }
    }
    return ViewInfo(focused: window["focused_block_id"] as? String, rectByBlock: map)
}

func listSessions() -> [String] {
    guard let data = runRex(["api", "call", "session.list"]),
          let object = jsonObject(data),
          let sessions = object["sessions"] as? [[String: Any]] else { return [] }
    return sessions.compactMap { $0["session_id"] as? String }
}

// MARK: - Accessibility

func rexAppPid() -> pid_t {
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.superlogical.rex").first?.processIdentifier ?? 0
}

func attrMap(_ element: AXUIElement, _ names: [String]) -> [String: AnyObject] {
    var values: CFArray?
    guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values) == .success,
          let array = values as NSArray? else { return [:] }
    var map: [String: AnyObject] = [:]
    for (index, name) in names.enumerated() where index < array.count {
        let value = array[index]
        if value is NSNull { continue }
        map[name] = value as AnyObject
    }
    return map
}

func axPoint(_ value: AnyObject?) -> CGPoint? {
    guard let value, CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return nil }
    let axValue = unsafeBitCast(value, to: AXValue.self)
    guard AXValueGetType(axValue) == .cgPoint else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(axValue, .cgPoint, &point) ? point : nil
}

func axSize(_ value: AnyObject?) -> CGSize? {
    guard let value, CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return nil }
    let axValue = unsafeBitCast(value, to: AXValue.self)
    guard AXValueGetType(axValue) == .cgSize else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(axValue, .cgSize, &size) ? size : nil
}

func collectTerminalFrames(_ element: AXUIElement, into frames: inout [Rect], depth: Int = 0, budget: inout Int) {
    guard depth < 12, budget > 0 else { return }
    budget -= 1
    let map = attrMap(element, [kAXRoleAttribute, kAXChildrenAttribute])
    let role = map[kAXRoleAttribute] as? String ?? ""
    if role == kAXTextAreaRole as String || role == kAXTextFieldRole as String {
        let geometry = attrMap(element, [kAXPositionAttribute, kAXSizeAttribute])
        if let point = axPoint(geometry[kAXPositionAttribute]),
           let size = axSize(geometry[kAXSizeAttribute]), size.width > 0, size.height > 0 {
            frames.append(Rect(x: point.x, y: point.y, w: size.width, h: size.height))
        }
        return
    }
    if skipAxRoles.contains(role) { return }
    if let children = map[kAXChildrenAttribute] as? [AXUIElement] {
        for child in children {
            collectTerminalFrames(child, into: &frames, depth: depth + 1, budget: &budget)
        }
    }
}

func rexWindows(forceRefresh: Bool) -> [AxWindow] {
    if !forceRefresh, !axCacheDirty, let cache = windowCache,
       Date().timeIntervalSince(cache.stamp) < 3.0 {
        return cache.windows
    }
    let pid = rexAppPid()
    guard pid > 0 else { return [] }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    let top = attrMap(app, [kAXWindowsAttribute, kAXFocusedWindowAttribute])
    guard let windows = top[kAXWindowsAttribute] as? [AXUIElement] else { return [] }
    let focusedValue = top[kAXFocusedWindowAttribute]

    var collected: [AxWindow] = []
    for window in windows {
        let geometry = attrMap(window, [kAXMinimizedAttribute, kAXPositionAttribute, kAXSizeAttribute])
        if let minimized = geometry[kAXMinimizedAttribute] as? Bool, minimized { continue }
        guard let point = axPoint(geometry[kAXPositionAttribute]),
              let size = axSize(geometry[kAXSizeAttribute]),
              size.width > 0, size.height > 0 else { continue }
        let isFocused = focusedValue.map { CFEqual(window as CFTypeRef, $0 as CFTypeRef) } ?? false
        var terminals: [Rect] = []
        var budget = 2_000
        collectTerminalFrames(window, into: &terminals, budget: &budget)
        collected.append(AxWindow(
            frame: Rect(x: point.x, y: point.y, w: size.width, h: size.height),
            terminalFrames: terminals,
            isFocused: isFocused
        ))
    }
    windowCache = (Date(), collected)
    axCacheDirty = false
    return collected
}

// The pane area is where the terminal frames live. The window frame also
// carries app chrome such as a left sidebar, so never assume the panes fill it.
func paneArea(of window: AxWindow) -> Rect {
    guard let first = window.terminalFrames.first else {
        return Rect(x: window.frame.x + 8, y: window.frame.y + 8,
                    w: max(0, window.frame.w - 16), h: max(0, window.frame.h - 16))
    }
    var minX = first.x
    var minY = first.y
    var maxX = first.x + first.w
    var maxY = first.y + first.h
    for frame in window.terminalFrames {
        minX = min(minX, frame.x)
        minY = min(minY, frame.y)
        maxX = max(maxX, frame.x + frame.w)
        maxY = max(maxY, frame.y + frame.h)
    }
    return Rect(x: minX, y: minY, w: maxX - minX, h: maxY - minY)
}

func screenRect(_ normalized: Rect, in window: AxWindow) -> Rect {
    let content = paneArea(of: window)
    return Rect(x: content.x + normalized.x * content.w,
                y: content.y + normalized.y * content.h,
                w: normalized.w * content.w,
                h: normalized.h * content.h)
}

// Pick the Rex window whose terminal frames fall inside this session's panes.
func matchWindow(for view: ViewInfo, forceRefresh: Bool) -> AxWindow? {
    var best: (window: AxWindow, score: Int, focusedRank: Int, paneDelta: Int)?
    for window in rexWindows(forceRefresh: forceRefresh) where !window.terminalFrames.isEmpty {
        var score = 0
        for normalized in view.rectByBlock.values {
            let pane = screenRect(normalized, in: window)
            if window.terminalFrames.contains(where: { pane.contains($0.mid) }) { score += 1 }
        }
        guard score > 0 else { continue }
        let candidate = (window, score, window.isFocused ? 1 : 0,
                         -abs(window.terminalFrames.count - view.rectByBlock.count))
        if best == nil || candidate.1 > best!.score
            || (candidate.1 == best!.score && candidate.2 > best!.focusedRank)
            || (candidate.1 == best!.score && candidate.2 == best!.focusedRank && candidate.3 > best!.paneDelta) {
            best = candidate
        }
    }
    return best?.window
}

// MARK: - Warp

func anchorPoint(_ r: Rect) -> CGPoint {
    let inset = min(settings.margin, max(0, (r.w - 2) / 2))
    switch settings.anchor {
    case "center": return r.mid
    case "left": return CGPoint(x: r.x + inset, y: r.y + r.h / 2)
    default: return CGPoint(x: r.x + r.w - inset, y: r.y + r.h / 2)
    }
}

func rexIsFrontmost() -> Bool {
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.superlogical.rex"
}

func mouseButtonDown() -> Bool {
    CGEventSource.buttonState(.combinedSessionState, button: .left)
        || CGEventSource.buttonState(.combinedSessionState, button: .right)
        || CGEventSource.buttonState(.combinedSessionState, button: .center)
}

func anchorIfNeeded(session: String, focused: String, normalized: Rect, view: ViewInfo,
                    previous: Rect?, previousScreenPane: Rect?, forceAXRefresh: Bool) {
    if dryRun {
        logInfo("focus -> \(focused) at \(normalized) (anchor \(settings.anchor))")
        return
    }
    guard rexIsFrontmost() else { return }
    if mouseButtonDown() {
        logDebug("skip warp for \(focused): mouse button pressed")
        return
    }
    guard let window = matchWindow(for: view, forceRefresh: forceAXRefresh) else {
        logDebug("focus -> \(focused), no matching Rex window")
        return
    }
    let pane = screenRect(normalized, in: window)
    // The terminal frame is the real text area: anchor against it, not the
    // geometry approximation, so app chrome cannot shift the pointer.
    let terminal = window.terminalFrames.first { pane.contains($0.mid) } ?? pane
    let target = anchorPoint(terminal)
    guard target.x.isFinite, target.y.isFinite else { return }
    var display: CGDirectDisplayID = 0
    var displayCount: UInt32 = 0
    guard CGGetDisplaysWithPoint(target, 1, &display, &displayCount) == .success,
          displayCount > 0 else {
        logDebug("skip warp for \(focused): target \(target) is off-screen")
        return
    }
    guard let mouse = CGEvent(source: nil)?.location else { return }

    if let previous {
        // A layout change: only re-anchor if the pointer is still where the
        // old layout left it. If the user went elsewhere, leave them alone.
        let oldPane = previousScreenPane ?? screenRect(previous, in: window)
        if !oldPane.contains(mouse) {
            logDebug("layout moved for \(focused), pointer is elsewhere; leaving it")
            return
        }
    } else if pane.contains(mouse) {
        logDebug("focus -> \(focused), pointer already inside")
        return
    }

    if hypot(mouse.x - target.x, mouse.y - target.y) < 4 { return }
    sessionStates[session]?.lastScreenPane = pane
    CGWarpMouseCursorPosition(target)
    CGAssociateMouseAndMouseCursorPosition(1)
    logInfo("focus -> \(focused), warped to \(target)")
}

// MARK: - Worker state

func layoutsApproxEqual(_ a: [String: Rect], _ b: [String: Rect]) -> Bool {
    guard a.count == b.count else { return false }
    for (key, value) in a {
        guard let other = b[key], value.approxEqual(other) else { return false }
    }
    return true
}

func refreshBaseline(_ session: String) {
    guard let view = fetchView(session: session) else { return }
    var state = sessionStates[session] ?? SessionState()
    state.seen = true
    state.focused = view.focused
    state.lastRect = view.focused.flatMap { view.rectByBlock[$0] }
    state.lastLayout = view.rectByBlock
    sessionStates[session] = state
}

func enqueueSessionChange(_ session: String) {
    if let sessionFilter, session != sessionFilter { return }
    guard rexIsFrontmost() else {
        quietSessions.insert(session)
        return
    }
    dirtySessions.insert(session)
    guard !drainScheduled else { return }
    drainScheduled = true
    workerQueue.async { drainSessions() }
}

func drainSessions() {
    drainScheduled = false
    guard rexIsFrontmost() else {
        quietSessions.formUnion(dirtySessions)
        dirtySessions.removeAll()
        return
    }
    // Catch up on what changed in the background without warping for it.
    for session in quietSessions { refreshBaseline(session) }
    quietSessions.removeAll()
    while let session = dirtySessions.popFirst() { processSessionChange(session) }
}

func processSessionChange(_ session: String) {
    guard let view = fetchView(session: session) else { return }
    guard let focused = view.focused, let normalized = view.rectByBlock[focused] else { return }

    var state = sessionStates[session] ?? SessionState()
    if !state.seen {
        state.seen = true
        state.focused = focused
        state.lastRect = normalized
        state.lastLayout = view.rectByBlock
        sessionStates[session] = state
        return
    }

    if state.focused != focused {
        state.timer?.cancel()
        state.timer = nil
        state.pendingRect = nil
        state.pendingScreenPane = nil
        let layoutChanged = !layoutsApproxEqual(state.lastLayout, view.rectByBlock)
        state.focused = focused
        state.lastRect = normalized
        state.lastLayout = view.rectByBlock
        sessionStates[session] = state
        anchorIfNeeded(session: session, focused: focused, normalized: normalized, view: view,
                       previous: nil, previousScreenPane: nil, forceAXRefresh: layoutChanged)
        return
    }

    if let previous = state.lastRect, normalized.approxEqual(previous) {
        state.lastLayout = view.rectByBlock
        sessionStates[session] = state
        return
    }

    if state.pendingRect == nil {
        state.pendingRect = state.lastRect
        state.pendingScreenPane = state.lastScreenPane
    }
    state.timer?.cancel()
    let work = DispatchWorkItem { handleLayoutSettled(session: session, expectedFocused: focused) }
    state.timer = work
    sessionStates[session] = state
    workerQueue.asyncAfter(deadline: .now() + 0.2, execute: work)
}

func handleLayoutSettled(session: String, expectedFocused: String) {
    guard var state = sessionStates[session] else { return }
    state.timer = nil
    guard rexIsFrontmost() || dryRun else {
        state.pendingRect = nil
        state.pendingScreenPane = nil
        sessionStates[session] = state
        return
    }
    guard let view = fetchView(session: session), view.focused == expectedFocused,
          let current = view.rectByBlock[expectedFocused] else {
        sessionStates[session] = state
        return
    }
    let previous = state.pendingRect
    let previousScreen = state.pendingScreenPane
    state.pendingRect = nil
    state.pendingScreenPane = nil
    state.lastRect = current
    state.lastLayout = view.rectByBlock
    sessionStates[session] = state
    if let previous, !current.approxEqual(previous) {
        anchorIfNeeded(session: session, focused: expectedFocused, normalized: current, view: view,
                       previous: previous, previousScreenPane: previousScreen, forceAXRefresh: true)
    }
}

// MARK: - Lifecycle

func shutdown(_ code: Int32) -> Never {
    if isShuttingDown { exit(code) }
    isShuttingDown = true
    logInfo("shutting down")
    tracker.terminateAll()
    pidLock?.releaseAndUnlink()
    exit(code)
}

func installSignals() {
    signal(SIGPIPE, SIG_IGN)
    for sig in [SIGTERM, SIGINT, SIGHUP] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: workerQueue)
        source.setEventHandler { shutdown(0) }
        source.resume()
        signalSources.append(source)
    }
    signal(SIGUSR1, SIG_IGN)
    let reload = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: workerQueue)
    reload.setEventHandler { reloadConfigFile(announce: true) }
    reload.resume()
    signalSources.append(reload)
}

// MARK: - Arguments

let arguments = CommandLine.arguments
var argIndex = 1
while argIndex < arguments.count {
    let flag = arguments[argIndex]
    func value() -> String {
        argIndex += 1
        guard argIndex < arguments.count else {
            earlyLog("missing value for \(flag)")
            exit(2)
        }
        return arguments[argIndex]
    }
    switch flag {
    case "--dry-run":
        dryRun = true
    case "--verbose":
        verbose = true
    case "--session":
        sessionFilter = value()
    case "--rex":
        rexExecutable = value()
    case "--anchor":
        let anchor = value()
        guard anchorNames.contains(anchor) else {
            earlyLog("bad --anchor \(anchor): use right, center or left")
            exit(2)
        }
        settings.anchor = anchor
    case "--margin":
        let text = value()
        guard let margin = Double(text), margin.isFinite, margin >= 0 else {
            earlyLog("bad --margin \(text): use a finite number of points >= 0")
            exit(2)
        }
        settings.margin = margin
    case "--pid-file":
        let path = value()
        pidLock = PidLock(path: path) ?? { exit(0) }()
    case "--log-file":
        let path = value()
        let fd = open(path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o644)
        if fd < 0 {
            earlyLog("cannot open log file \(path): \(String(cString: strerror(errno)))")
        } else {
            logFD = fd
        }
    case "--config-file":
        configFilePath = value()
    default:
        earlyLog("unknown argument: \(flag)")
        exit(2)
    }
    argIndex += 1
}

if configFilePath != nil { reloadConfigFile(announce: false) }

guard AXIsProcessTrusted() else {
    logInfo("accessibility access is not granted; run it from a terminal that has it")
    exit(1)
}

guard let resolvedRex = resolveExecutable(rexExecutable) else {
    logInfo("cannot find \(rexExecutable) on PATH; pass --rex /path/to/rex")
    exit(1)
}
rexExecutable = resolvedRex

installSignals()

for session in listSessions() where sessionFilter == nil || session == sessionFilter {
    refreshBaseline(session)
}
logInfo("watching \(sessionStates.count) session(s)\(dryRun ? " (dry run)" : "")")

// MARK: - Event loop

let viewChangedNeedle = Data("session_view_changed".utf8)
var restartDelay = 1.0

while true {
    let streamStart = Date()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: rexExecutable)
    process.arguments = ["events", "--all", "--json"]
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    tracker.add(process)
    do {
        try process.run()
    } catch {
        tracker.remove(process)
        logInfo("cannot start rex events: \(error)")
        Thread.sleep(forTimeInterval: restartDelay)
        restartDelay = min(restartDelay * 2, 10)
        continue
    }

    let fd = out.fileHandleForReading.fileDescriptor
    var buffer = Data()
    var cursor = buffer.startIndex
    var chunk = [UInt8](repeating: 0, count: 16_384)

    while true {
        let n = Darwin.read(fd, &chunk, chunk.count)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        buffer.append(contentsOf: chunk[0..<n])

        while let newline = buffer[cursor...].firstIndex(of: 0x0A) {
            let line = buffer[cursor..<newline]
            cursor = buffer.index(after: newline)
            // Cheap byte filter before paying for JSON.
            guard line.range(of: viewChangedNeedle) != nil else { continue }
            guard let object = jsonObject(Data(line)),
                  object["type"] as? String == "session_event",
                  let payload = object["payload"] as? [String: Any],
                  let event = payload["event"] as? [String: Any],
                  event["type"] as? String == "session_view_changed",
                  let session = payload["session_id"] as? String else { continue }
            workerQueue.async { enqueueSessionChange(session) }
        }

        // Compact once per read instead of shifting the buffer per line.
        if cursor == buffer.endIndex {
            buffer.removeAll(keepingCapacity: true)
        } else if cursor > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<cursor)
        }
        cursor = buffer.startIndex

        // A runaway line must not grow without bound.
        if buffer.count > 4 * 1024 * 1024 {
            buffer.removeAll(keepingCapacity: false)
            cursor = buffer.startIndex
        }
    }

    try? out.fileHandleForReading.close()
    process.waitUntilExit()
    tracker.remove(process)
    axCacheDirty = true

    // Back off while the server stays unreachable, but recover quickly
    // after a long healthy stream.
    if Date().timeIntervalSince(streamStart) < 5 {
        Thread.sleep(forTimeInterval: restartDelay)
        restartDelay = min(restartDelay * 2, 10)
    } else {
        restartDelay = 1
        Thread.sleep(forTimeInterval: 1)
    }
}
