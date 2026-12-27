// Ghostty access: tab list via Apple Events addressed to each Ghostty process by pid, title parsing, focus.
import AppKit

let ghosttyBundleID = "com.mitchellh.ghostty"

enum TabState { case busy, idle, plain }

struct Tab: Equatable {
    let windowID: String
    let id: String
    let index: Int
    let selected: Bool
    let inFrontWindow: Bool
    /// The one tab you are actually in: selected in Ghostty's front window (every window has a selected tab).
    var focused: Bool { selected && inFrontWindow }
    let title: String
    let state: TabState
    let bell: Bool         // title carried Ghostty's 🔔 (bell rang, e.g. Claude asks for permission/input)
    let directory: String  // ~-shortened; for external items the subtitle
    /// External items only (see External.swift): source name, link opened on click, shell command run in a
    /// new Ghostty tab on click (wins over the link), and the source's own timestamp (busy: start,
    /// idle/waiting: when it finished). nil for Ghostty tabs.
    var source: String? = nil
    var url: String? = nil
    var command: String? = nil
    var since: Date? = nil
    /// Ghostty tabs only: pid of the tab's foreground process, and what runs in the background of the
    /// Claude Code session in it (subagents, workflows; see Agents.swift). Not part of the unread logic.
    var pid: Int32? = nil
    var agents: AgentActivity? = nil
    /// Ghostty tabs only: pid of the Ghostty instance that owns the tab (several can run, e.g. after
    /// `open -n`); focus and close go to that instance.
    var appPID: pid_t? = nil

    var isExternal: Bool { source != nil }
    /// Tooltip: what a click does (external) or the working directory.
    var hint: String { isExternal ? (command ?? url ?? directory) : directory }

    func with(selected: Bool, inFrontWindow: Bool) -> Tab {
        Tab(windowID: windowID, id: id, index: index, selected: selected, inFrontWindow: inFrontWindow,
            title: title, state: state, bell: bell, directory: directory, source: source, url: url, command: command,
            since: since,
            pid: pid, agents: agents, appPID: appPID)
    }
}

/// Where tabs come from: the real Ghostty (Apple Events) or the `--demo` fixtures.
@MainActor
protocol TabSource: AnyObject {
    /// The terminal is running (never query it otherwise: an Apple Event could launch it).
    var isRunning: Bool { get }
    /// The terminal is the frontmost app (its visible tab can count as "looked at").
    var isFrontmost: Bool { get }
    /// Running instances of the terminal app (more than one e.g. after `open -n`). Every instance is read.
    var instanceCount: Int { get }
    /// Tab list, delivered on main. [] when not running, nil on an error (caller keeps its state).
    func fetchTabs(_ done: @escaping @MainActor @Sendable ([Tab]?) -> Void)
    /// Bring the tab to the front. `minimizeOthers`: then minimize every other terminal window.
    func focus(_ tab: Tab, minimizeOthers: Bool)
    /// Close the tab (right-click → Close Tab). Ghostty closes it without asking, even while a process
    /// runs in it. `done` runs on main afterwards.
    func close(_ tab: Tab, done: @escaping @MainActor @Sendable () -> Void)
    /// Run a shell command in a new tab of the front terminal window (a new window when there is none),
    /// launching the terminal first when it is not running. For external items with a `command`.
    func openCommand(_ command: String)
}

private let busyGlyphs: Set<Unicode.Scalar> = ["◐", "◑", "◒", "◓"]
private let idleGlyphs: Set<Unicode.Scalar> = ["✳", "✻", "✽", "✶", "✢"]

/// Returns (clean title, state, bell). Classifies by the first code point, so a trailing variation
/// selector (e.g. "✳\u{FE0F}") doesn't hide the glyph.
/// The ✳-family is only Claude Code's idle glyph: it says nothing about whether you looked at the tab.
/// A leading 🔔 (Ghostty's bell marker) is stripped from the title but reported as `bell`.
func parseTitle(_ raw: String) -> (String, TabState, Bool) {
    var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    var bell = false
    if title.hasPrefix("🔔") {
        bell = true
        title = String(title.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let first = title.unicodeScalars.first else { return ("Terminal", .plain, bell) }
    let rest = String(String.UnicodeScalarView(title.unicodeScalars.dropFirst()))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if busyGlyphs.contains(first) || (0x2800...0x28FF).contains(first.value) {
        return (rest.isEmpty ? "Claude" : rest, .busy, bell)
    }
    if idleGlyphs.contains(first) {
        return (rest.isEmpty ? "Claude" : rest, .idle, bell)
    }
    return (title, .plain, bell)
}

func shortDir(_ path: String) -> String {
    let home = NSHomeDirectory()
    if path.hasPrefix(home) { return "~" + path.dropFirst(home.count) }
    return path
}

/// Fills in `agents` from the pids (file reads, call off the main thread). A tab whose title carries no
/// Claude Code glyph (renamed tab) takes busy/idle from its session file; a title glyph always wins.
func attachAgents(_ tabs: [Tab], reader: AgentReader) -> [Tab] {
    let info = reader.info(for: tabs.compactMap(\.pid))
    guard !info.isEmpty else { return tabs }
    return tabs.map { t in
        guard let i = t.pid.flatMap({ info[$0] }) else { return t }
        var state = t.state
        if state == .plain, let busy = i.busy { state = busy ? .busy : .idle }
        var out = Tab(windowID: t.windowID, id: t.id, index: t.index, selected: t.selected,
                      inFrontWindow: t.inFrontWindow, title: t.title, state: state, bell: t.bell,
                      directory: t.directory, pid: t.pid, appPID: t.appPID)
        out.agents = i.activity
        return out
    }
}

/// One synchronous tab read for `--dump-agents` (before the app runs; blocks the caller).
/// nil when Ghostty is not running or no instance answered (the error goes to stderr).
func fetchTabsOnce() -> [Tab]? {
    let pids = ghosttyPIDs()
    guard !pids.isEmpty else { return nil }
    return readAllTabs(pids: pids, activePID: activeGhosttyPID(pids, lastActive: nil), logError: { log($0) })
}

/// Running Ghostty processes, oldest first (the long-lived main instance leads the list).
func ghosttyPIDs() -> [pid_t] {
    NSWorkspace.shared.runningApplications
        .filter { $0.bundleIdentifier == ghosttyBundleID && !$0.isTerminated }
        .sorted { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }
        .map(\.processIdentifier)
}

/// The instance whose front window holds "the tab you are in": the frontmost Ghostty, else the one
/// that was frontmost last, else the oldest.
func activeGhosttyPID(_ pids: [pid_t], lastActive: pid_t?) -> pid_t? {
    if let f = NSWorkspace.shared.frontmostApplication, f.bundleIdentifier == ghosttyBundleID,
       pids.contains(f.processIdentifier) { return f.processIdentifier }
    if let lastActive, pids.contains(lastActive) { return lastActive }
    return pids.first
}

/// Tabs of every instance. An instance that fails (quit mid-read, no permission) is skipped; nil only
/// when every instance failed.
func readAllTabs(pids: [pid_t], activePID: pid_t?, logError: (String) -> Void) -> [Tab]? {
    var tabs: [Tab] = []
    var anyOK = false
    for pid in pids {
        do {
            tabs += try readTabs(pid: pid, active: pid == activePID)
            anyOK = true
        } catch {
            logError("Ghostty pid \(pid): \(error)")
        }
    }
    return anyOK ? tabs : nil
}

/// Bulk property reads per window (one Apple Event per property instead of ~7 per tab). Windows are
/// read from one snapshot of window ids, each in its own `do`: a window that closes mid-read is skipped.
private func readTabs(pid: pid_t, active: Bool) throws -> [Tab] {
    let ae = GhosttyEvents(pid: pid)
    let frontID = active ? ((try? ae.get(.prop("ID  ", of: .prop("GFWn", of: .app))))?.stringValue ?? "") : ""
    let windowIDs = try ae.get(.prop("ID  ", of: .every("Gwnd", of: .app))).strings
    var tabs: [Tab] = []
    for wid in windowIDs {
        let tabsOf = AESpec.every("Gtab", of: .window(wid))
        let term = AESpec.prop("GTfT", of: tabsOf)
        do {
            let ids = try ae.get(.prop("ID  ", of: tabsOf)).strings
            let idx = try ae.get(.prop("pidx", of: tabsOf)).ints
            let sel = try ae.get(.prop("GTsl", of: tabsOf)).bools
            let names = try ae.get(.prop("pnam", of: tabsOf)).strings
            let n = ids.count
            guard idx.count == n, sel.count == n, names.count == n else { continue }
            var dirs = (try? ae.get(.prop("Gwdr", of: term)).strings) ?? []
            if dirs.count != n { dirs = Array(repeating: "", count: n) }
            var pids = (try? ae.get(.prop("Gpid", of: term)).ints) ?? []
            if pids.count != n { pids = Array(repeating: 0, count: n) }
            for i in 0..<n {
                let (title, state, bell) = parseTitle(names[i])
                tabs.append(Tab(windowID: wid, id: ids[i], index: Int(idx[i]), selected: sel[i],
                                inFrontWindow: wid == frontID, title: title, state: state, bell: bell,
                                directory: shortDir(dirs[i]), pid: pids[i] > 0 ? pids[i] : nil, appPID: pid))
            }
        } catch {
            continue
        }
    }
    return tabs
}

/// The real Ghostty. The main thread never blocks on it: all Apple Events go out from `EventRunner`.
@MainActor
final class GhosttyClient: TabSource {
    private let runner = EventRunner()
    private var inFlight = false
    private var lastActive: pid_t?

    var isRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == ghosttyBundleID }
    }

    var isFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == ghosttyBundleID
    }

    var instanceCount: Int {
        NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == ghosttyBundleID }.count
    }

    /// Skips when the previous fetch is still running (no stacking). nil e.g. when Automation
    /// permission is missing (-1743) for every instance.
    func fetchTabs(_ done: @escaping @MainActor @Sendable ([Tab]?) -> Void) {
        let pids = ghosttyPIDs()
        guard !pids.isEmpty else { done([]); return }
        guard !inFlight else { return }
        inFlight = true
        let active = activeGhosttyPID(pids, lastActive: lastActive)
        lastActive = active
        runner.list(pids: pids, activePID: active) { [weak self] tabs in
            self?.inFlight = false
            done(tabs)
        }
    }

    func focus(_ tab: Tab, minimizeOthers: Bool) {
        guard let pid = tab.appPID ?? ghosttyPIDs().first else { return }
        lastActive = pid
        let (wid, tid) = (tab.windowID, tab.id)
        runner.run {
            let ae = GhosttyEvents(pid: pid)
            ae.command("GhstAcWn", .window(wid))
            ae.command("GhstSlTb", .tab(tid, inWindow: wid))
            ae.command("miscactv", nil)  // AppleScript's `activate`
            if minimizeOthers { minimizeOtherWindows(pid: pid) }
        }
    }
}

extension GhosttyClient {
    func close(_ tab: Tab, done: @escaping @MainActor @Sendable () -> Void) {
        guard let pid = tab.appPID ?? ghosttyPIDs().first else { done(); return }
        let (wid, tid) = (tab.windowID, tab.id)
        runner.run {
            GhosttyEvents(pid: pid).command("GhstClTb", .tab(tid, inWindow: wid))
            DispatchQueue.main.async { MainActor.assumeIsolated { done() } }
        }
    }

    func openCommand(_ command: String) {
        let running = ghosttyPIDs()
        if running.isEmpty, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ghosttyBundleID) {
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
        let preferred = activeGhosttyPID(running, lastActive: lastActive)
        runner.run {
            // Freshly launched: wait (up to ~5 s) for the process and its first window.
            var pid = preferred
            for _ in 0..<50 where pid == nil {
                usleep(100_000)
                pid = ghosttyPIDs().first
            }
            guard let pid else { log("open command: Ghostty did not start"); return }
            if preferred == nil { usleep(700_000) }
            openCommandTab(pid: pid, command: command)
        }
    }
}

/// `new tab in front window with configuration {command: …, wait after command: true}`, or `new window`
/// when Ghostty has no window. Ghostty runs the command through the user's shell; the tab stays open after
/// the command exits, so its last output (or error) stays readable.
func openCommandTab(pid: pid_t, command: String) {
    let ae = GhosttyEvents(pid: pid)
    do {
        let cfg = try ae.call("GhstNSCf")
        cfg.setDescriptor(NSAppleEventDescriptor(string: command), forKeyword: fourCC("GScC"))
        cfg.setDescriptor(NSAppleEventDescriptor(boolean: true), forKeyword: fourCC("GScW"))
        let hasWindow = ((try? ae.get(.prop("ID  ", of: .every("Gwnd", of: .app))))?.strings ?? []).isEmpty == false
        if hasWindow {
            _ = try ae.call("GhstNTab", params: ["GNtW": AESpec.prop("GFWn", of: .app).descriptor, "GNtS": cfg])
        } else {
            _ = try ae.call("GhstNWin", params: ["GNwS": cfg])
        }
        ae.command("miscactv", nil)
    } catch {
        log("open command in Ghostty pid \(pid): \(error)")
    }
}

/// Focus mode: minimize every standard window of the app except its main window (the one the
/// focus script just raised). Native tab groups count as one window. Needs Accessibility
/// permission; without it nothing happens. Runs on the script queue, after the focus script.
private func minimizeOtherWindows(pid: pid_t) {
    guard AXIsProcessTrusted() else { return }
    let app = AXUIElementCreateApplication(pid)
    func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }
    // Ghostty raises the window asynchronously; wait until it is main (max ~0.5 s).
    var main: AXUIElement?
    for _ in 0..<10 {
        if let m = attr(app, kAXMainWindowAttribute), CFGetTypeID(m) == AXUIElementGetTypeID() {
            main = (m as! AXUIElement)
            break
        }
        usleep(50_000)
    }
    guard let main, let list = attr(app, kAXWindowsAttribute) as? [AXUIElement] else { return }
    for w in list where !CFEqual(w, main) {
        guard attr(w, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
              attr(w, kAXMinimizedAttribute) as? Bool != true else { continue }
        AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
    }
}

/// All Apple Events go out from one serial background queue (one poll at a time, focus/close in order).
private final class EventRunner: @unchecked Sendable {
    private let queue = DispatchQueue(label: "GhosttyBar.appleevents", qos: .utility)
    // queue-confined state
    private var lastErrorLogged: String?
    private let agents = AgentReader()

    /// Tab list of every instance with agent activity, both read here on the background queue.
    func list(pids: [pid_t], activePID: pid_t?, _ done: @escaping @MainActor @Sendable ([Tab]?) -> Void) {
        queue.async { [self] in
            var errors: [String] = []
            let tabs = readAllTabs(pids: pids, activePID: activePID, logError: { errors.append($0) })
                .map { attachAgents($0, reader: agents) }
            logOnce(errors.joined(separator: "; "))
            DispatchQueue.main.async { MainActor.assumeIsolated { done(tabs) } }
        }
    }

    func run(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// Logs an error once until it changes; "" (no error) resets.
    private func logOnce(_ msg: String) {
        if msg.isEmpty { lastErrorLogged = nil; return }
        if msg != lastErrorLogged {
            log(msg)
            lastErrorLogged = msg
        }
    }
}
