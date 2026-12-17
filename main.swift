import AppKit
import ApplicationServices
import Foundation

// mouse-follow-focus: keep the pointer on the Rex pane that has keyboard focus,
// so wheel events scroll the pane you are working in.
//
// It follows every session on the server, matches each session's layout to the
// Rex window that shows it (by comparing pane rectangles with the window's
// accessibility frames), and warps the cursor when a block gains focus.

struct Rect: Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    var mid: CGPoint { CGPoint(x: x + w / 2, y: y + h / 2) }

    func contains(_ p: CGPoint) -> Bool {
        p.x >= x && p.x <= x + w && p.y >= y && p.y <= y + h
    }
}

struct AxWindow {
    var frame: Rect
    var terminalFrames: [Rect]
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("[rex-mouse-follow-focus] \(message)\n".utf8))
}

// MARK: - Arguments

var dryRun = false
var sessionFilter: String?
var rexPath = "rex"
var anchor = "right"
var margin = 24.0
var pidFile: String?
var args = CommandLine.arguments
var argIndex = 1
while argIndex < args.count {
    switch args[argIndex] {
    case "--dry-run":
        dryRun = true
    case "--session":
        argIndex += 1
        if argIndex < args.count { sessionFilter = args[argIndex] }
    case "--rex":
        argIndex += 1
        if argIndex < args.count { rexPath = args[argIndex] }
    case "--anchor":
        argIndex += 1
        if argIndex < args.count { anchor = args[argIndex] }
    case "--margin":
        argIndex += 1
        if argIndex < args.count { margin = Double(args[argIndex]) ?? margin }
    case "--pid-file":
        argIndex += 1
        if argIndex < args.count { pidFile = args[argIndex] }
    default:
        log("unknown argument: \(args[argIndex])")
        exit(2)
    }
    argIndex += 1
}

// Where inside a pane to park the pointer. The right anchor sits a little in
// from the edge so it neither covers the text nor hugs the border.
func anchorPoint(_ r: Rect) -> CGPoint {
    switch anchor {
    case "center": return r.mid
    case "left": return CGPoint(x: r.x + margin, y: r.y + r.h / 2)
    default: return CGPoint(x: r.x + r.w - margin, y: r.y + r.h / 2)
    }
}

func resolveExecutable(_ name: String) -> String? {
    if name.contains("/") { return name }
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
    for dir in path.split(separator: ":") {
        let candidate = "\(dir)/\(name)"
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    return nil
}

guard let rex = resolveExecutable(rexPath) else {
    log("cannot find \(rexPath) on PATH; pass --rex /path/to/rex")
    exit(1)
}

// One instance only: a stale pid file is overwritten, a live one wins.
if let path = pidFile {
    if let text = try? String(contentsOfFile: path, encoding: .utf8),
       let old = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
       kill(old, 0) == 0 {
        log("already running as \(old)")
        exit(0)
    }
    try? "\(getpid())\n".write(toFile: path, atomically: true, encoding: .utf8)
}

// MARK: - Rex CLI

func runRex(_ arguments: [String]) -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: rex)
    process.arguments = arguments
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        log("cannot run rex: \(error)")
        return Data()
    }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return data
}

func jsonObject(_ data: Data) -> [String: Any]? {
    try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

// MARK: - Session view

struct ViewInfo {
    var focused: String?
    var rectByBlock: [String: Rect]
}

func parseLayout(_ node: [String: Any], into map: inout [String: Rect]) {
    if let block = node["block_id"] as? String,
       let r = node["rect"] as? [Double], r.count == 4 {
        map[block] = Rect(x: r[0], y: r[1], w: r[2], h: r[3])
    }
    if let split = node["split"] as? [String: Any] {
        if let before = split["before"] as? [String: Any] { parseLayout(before, into: &map) }
        if let after = split["after"] as? [String: Any] { parseLayout(after, into: &map) }
    }
}

func fetchView(session: String) -> ViewInfo? {
    let data = runRex(["api", "call", "-s", session, "session.view"])
    guard let obj = jsonObject(data),
          let windows = obj["windows"] as? [[String: Any]], !windows.isEmpty else { return nil }
    let active = obj["active_window_id"] as? String
    let window = windows.first { ($0["window_id"] as? String) == active } ?? windows[0]
    var map: [String: Rect] = [:]
    for layer in window["layers"] as? [[String: Any]] ?? [] {
        if let layout = layer["layout"] as? [String: Any] { parseLayout(layout, into: &map) }
    }
    return ViewInfo(focused: window["focused_block_id"] as? String, rectByBlock: map)
}

func listSessions() -> [String] {
    let data = runRex(["api", "call", "session.list"])
    guard let obj = jsonObject(data), let sessions = obj["sessions"] as? [[String: Any]] else { return [] }
    return sessions.compactMap { $0["session_id"] as? String }
}

// MARK: - Accessibility

func copyAttr(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
        return nil
    }
    return value
}

func axFrame(_ element: AXUIElement) -> Rect? {
    guard let posValue = copyAttr(element, kAXPositionAttribute),
          let sizeValue = copyAttr(element, kAXSizeAttribute) else { return nil }
    var p = CGPoint.zero
    var s = CGSize.zero
    guard AXValueGetValue(posValue as! AXValue, .cgPoint, &p),
          AXValueGetValue(sizeValue as! AXValue, .cgSize, &s) else { return nil }
    return Rect(x: p.x, y: p.y, w: s.width, h: s.height)
}

func collectTerminalFrames(_ element: AXUIElement, into frames: inout [Rect], depth: Int = 0) {
    guard depth < 12 else { return }
    if let role = copyAttr(element, kAXRoleAttribute) as? String,
       role == kAXTextAreaRole as String || role == kAXTextFieldRole as String,
       let frame = axFrame(element) {
        frames.append(frame)
    }
    if let children = copyAttr(element, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children { collectTerminalFrames(child, into: &frames, depth: depth + 1) }
    }
}

func rexWindows() -> [AxWindow] {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.superlogical.rex").first else {
        return []
    }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    guard let windows = copyAttr(ax, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
    return windows.compactMap { window in
        guard let frame = axFrame(window) else { return nil }
        var terminals: [Rect] = []
        collectTerminalFrames(window, into: &terminals)
        return AxWindow(frame: frame, terminalFrames: terminals)
    }
}

// The pane area is where the terminal frames live. The window frame also
// carries app chrome such as a left sidebar, so never assume the panes fill it.
func paneArea(of window: AxWindow) -> Rect {
    guard let first = window.terminalFrames.first else {
        return Rect(x: window.frame.x + 8, y: window.frame.y + 8, w: window.frame.w - 16, h: window.frame.h - 16)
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
func matchWindow(for view: ViewInfo) -> AxWindow? {
    var best: (window: AxWindow, score: Int)?
    for window in rexWindows() {
        var score = 0
        for normalized in view.rectByBlock.values {
            let pane = screenRect(normalized, in: window)
            if window.terminalFrames.contains(where: { pane.contains($0.mid) }) { score += 1 }
        }
        if score > (best?.score ?? 0) { best = (window, score) }
    }
    return best?.window
}

// MARK: - Warp

func warp(to point: CGPoint) {
    CGWarpMouseCursorPosition(point)
    CGAssociateMouseAndMouseCursorPosition(1)
}

// MARK: - State

var lastFocused: [String: String] = [:]
for session in listSessions() where sessionFilter == nil || session == sessionFilter {
    lastFocused[session] = fetchView(session: session)?.focused
}

log("watching \(lastFocused.count) session(s)\(dryRun ? " (dry run)" : "")")

var lastRect: [String: Rect] = [:]

func anchorIfNeeded(focused: String, normalized: Rect, view: ViewInfo, previous: Rect?) {
    if dryRun {
        log("focus -> \(focused) at \(normalized) (anchor \(anchor))")
        return
    }
    guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.superlogical.rex" else { return }
    guard let window = matchWindow(for: view) else {
        log("focus -> \(focused), no matching Rex window")
        return
    }
    let pane = screenRect(normalized, in: window)
    // The terminal frame is the real text area: anchor against it, not the
    // geometry approximation, so app chrome cannot shift the pointer.
    let terminal = window.terminalFrames.first { pane.contains($0.mid) } ?? pane
    let target = anchorPoint(terminal)
    let mouse = CGEvent(source: nil)?.location ?? .zero

    if let previous {
        // A layout change: only re-anchor if the pointer is still where the
        // old layout left it. If the user went elsewhere, leave them alone.
        let oldPane = screenRect(previous, in: window)
        if !oldPane.contains(mouse) {
            log("layout moved for \(focused), pointer is elsewhere; leaving it")
            return
        }
    } else if pane.contains(mouse) {
        log("focus -> \(focused), pointer already inside")
        return
    }

    if hypot(mouse.x - target.x, mouse.y - target.y) < 4 { return }
    warp(to: target)
    log("focus -> \(focused), warped to \(target)")
}

func handleViewChanged(session: String) {
    guard sessionFilter == nil || session == sessionFilter else { return }
    guard let view = fetchView(session: session) else { return }
    guard let focused = view.focused else { return }
    guard let normalized = view.rectByBlock[focused] else {
        log("focus -> \(focused), no layout rectangle")
        return
    }

    let focusChanged = focused != lastFocused[session]
    lastFocused[session] = focused

    if !focusChanged {
        // The layout moved under the same focus: a sidebar opened, a pane was
        // resized. Settle first so a drag is not fought, then re-anchor.
        guard lastRect[focused] != normalized else { return }
        Thread.sleep(forTimeInterval: 0.3)
        guard let again = fetchView(session: session), again.focused == focused,
              again.rectByBlock[focused] == normalized else { return }
        let previous = lastRect[focused]
        lastRect[focused] = normalized
        anchorIfNeeded(focused: focused, normalized: normalized, view: again, previous: previous)
        return
    }

    lastRect[focused] = normalized
    anchorIfNeeded(focused: focused, normalized: normalized, view: view, previous: nil)
}

// MARK: - Event loop

while true {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: rex)
    process.arguments = ["events", "--all", "--json"]
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        log("cannot start rex events: \(error)")
        exit(1)
    }

    let handle = out.fileHandleForReading
    var buffer = Data()
    while true {
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            guard let obj = jsonObject(Data(line)),
                  obj["type"] as? String == "session_event",
                  let payload = obj["payload"] as? [String: Any],
                  let event = payload["event"] as? [String: Any],
                  event["type"] as? String == "session_view_changed",
                  let session = payload["session_id"] as? String else { continue }
            handleViewChanged(session: session)
        }
    }
    process.waitUntilExit()
    Thread.sleep(forTimeInterval: 1)
}
