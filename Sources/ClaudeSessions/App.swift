import SwiftUI
import ServiceManagement

/// Brings an already-running session forward, or starts it in the default terminal.
// ponytail: skipPermissions is opt-in and off by default. Claude bypasses its
//           permission prompts; Codex skips approval prompts but keeps its sandbox.
func resume(_ s: Session, skipPermissions: Bool = false) {
    if s.agent == .antigravity { return openInAntigravity(s) }
    if focusRunningSession(s) { return }

    let quoted = "'" + s.cwd.replacingOccurrences(of: "'", with: "'\\''") + "'"
    // Explain the two ways this can fail, instead of leaving a bare "command not found".
    let script = """
        #!/bin/zsh
        cd \(quoted) 2>/dev/null || {
          echo "That folder is gone: \(s.cwd)"
          read "?Press return to close… "
          exit 1
        }
        if ! command -v \(s.agent.binary) >/dev/null 2>&1; then
          echo "'\(s.agent.binary)' isn't installed, or isn't on your PATH."
          echo "Install it from \(s.agent.installURL), then try again."
          echo
          read "?Press return to close… "
          exit 1
        fi
        \(s.agent.resumeCommand(s.sessionID, skipPermissions: skipPermissions))

        """
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("resume-\(s.sessionID).command")
    try? script.write(to: url, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)

    // ponytail: hand the script to a terminal by name rather than to whatever claims `.command`.
    //           That association is not always a terminal — pointed at a coding agent, the script
    //           is read as a prompt, and you get a new session named after the file instead of
    //           the one you asked to resume.
    let handler = NSWorkspace.shared.urlForApplication(toOpen: url)
    let isTerminal = terminalBundleIDs.contains(handler.flatMap { Bundle(url: $0)?.bundleIdentifier } ?? "")
    NSWorkspace.shared.open([url],
                            withApplicationAt: isTerminal ? handler! : URL(fileURLWithPath: fallbackTerminal),
                            configuration: NSWorkspace.OpenConfiguration())
}

/// Opens an Antigravity conversation's project in the Antigravity IDE.
// ponytail: the folder, not the conversation. No link into a conversation was found, and
//           `agy --conversation` is untested here. Pick it from the agent panel once open.
func openInAntigravity(_ s: Session) {
    let folder = URL(fileURLWithPath: s.cwd)
    // The IDE by its bundle id, then anything installed with Antigravity in its name, in case it
    // is renamed again. Failing both, show the folder rather than do nothing.
    let known = ["com.google.antigravity-ide", "com.google.antigravity"].lazy
        .compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
    let named = ((try? FileManager.default.contentsOfDirectory(atPath: "/Applications")) ?? [])
        .filter { $0.localizedCaseInsensitiveContains("antigravity") && $0.hasSuffix(".app") }
        .sorted { $0.contains("IDE") && !$1.contains("IDE") }   // the editor over the agent app
        .first.map { URL(fileURLWithPath: "/Applications/" + $0) }
    guard let app = known ?? named else { return NSWorkspace.shared.activateFileViewerSelecting([folder]) }
    NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
}

private let fallbackTerminal = "/System/Applications/Utilities/Terminal.app"
private let terminalBundleIDs: Set<String> = [
    "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "net.kovidgoyal.kitty",
    "com.github.wez.wezterm", "org.alacritty", "dev.warp.Warp-Stable", "co.zeit.hyper",
]

/// tty of the agent running this session, or nil if it isn't running — or if we
/// can't tell which of several sessions in the folder is the one on screen.
func runningSessionTTY(_ s: Session) -> String? {
    // Exact: the agent itself says which process is on this session.
    if let pid = runningSessions()[s.sessionID] { return tty(ofPID: "\(pid)") }

    // A folder match only identifies the session when the folder holds exactly one.
    // Guessing between siblings would surface the wrong window.
    guard s.aloneInFolder else { return nil }
    let quoted = "'" + s.cwd.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return tty(ofPID: """
        $(for pid in $(pgrep -x \(s.agent.binary)); do
            if [ "$(lsof -a -p $pid -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')" = \(quoted) ]; then
              echo $pid; break
            fi
          done)
        """)
}

private func tty(ofPID pid: String) -> String? {
    let tty = sh("ps -o tty= -p \(pid) 2>/dev/null | tr -d ' '")
    guard let tty, !tty.isEmpty, tty != "??" else { return nil }
    return "/dev/" + tty
}

/// Bundle path with any Homebrew version baked out of it:
/// …/Cellar/creo/1.3.1/Creo.app → …/opt/creo/Creo.app
func stableBundlePath() -> String {
    let path = Bundle.main.bundleURL.path
    guard let range = path.range(of: "/Cellar/[^/]+/[^/]+/", options: .regularExpression) else { return path }
    let formula = path[range].split(separator: "/")[1]
    return path.replacingCharacters(in: range, with: "/opt/\(formula)/")
}

/// Starts the app at login.
// ponytail: SMAppService records the bundle's literal path, which under a Homebrew formula
//           is a versioned Cellar directory that `brew upgrade` deletes — leaving a login
//           item pointing at nothing. Our own agent can name the stable symlink instead.
func enableLaunchAtLogin() {
    try? SMAppService.mainApp.unregister()   // drop the Cellar-pinned entry older builds made

    let agents = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents")
    let plist: [String: Any] = [
        "Label": "io.github.raazketan.creo",
        "ProgramArguments": ["\(stableBundlePath())/Contents/MacOS/creo"],
        "RunAtLoad": true,
    ]
    guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    else { return }
    try? FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
    try? data.write(to: agents.appendingPathComponent("io.github.raazketan.creo.plist"), options: .atomic)
    try? FileManager.default.removeItem(at: agents.appendingPathComponent("dev.local.claudesessions.plist"))
}

/// Focuses the window already running this session.
// ponytail: only Terminal and iTerm2 expose tty per tab. Any other terminal falls through to a new window.
func focusRunningSession(_ s: Session) -> Bool {
    guard let tty = runningSessionTTY(s) else { return false }
    let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))

    if running.contains("com.apple.Terminal"), osascript("""
        tell application "Terminal"
          repeat with w in windows
            repeat with t in tabs of w
              if tty of t is "\(tty)" then
                set selected of t to true
                set index of w to 1
                activate
                return "ok"
              end if
            end repeat
          end repeat
        end tell
        return "no"
        """) == "ok" { return true }

    if running.contains("com.googlecode.iterm2"), osascript("""
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with ss in sessions of t
                if tty of ss is "\(tty)" then
                  select ss
                  select t
                  select w
                  activate
                  return "ok"
                end if
              end repeat
            end repeat
          end repeat
        end tell
        return "no"
        """) == "ok" { return true }

    return false
}

/// Asks before trashing, and reports failure.
// ponytail: NSAlert, not SwiftUI's .confirmationDialog. The menu bar panel closes the moment a
//           context-menu item is picked, which tears the view down before a SwiftUI dialog can
//           present — so it silently did nothing. An alert outlives the panel.
@MainActor
func confirmAndTrash(_ s: Session) -> Bool {
    NSApp.activate(ignoringOtherApps: true)   // an accessory app has to come forward to show it

    let alert = NSAlert()
    alert.alertStyle = .warning
    // A label like "(no prompt)" identifies nothing, so always spell out which session it is.
    alert.messageText = s.label == "(no prompt)"
        ? "Move this \(s.agent.label) session to the Trash?"
        : "Move “\(s.label)” to the Trash?"
    alert.informativeText = [
        "\(s.agent.label) · \(s.shortPath) · \(s.created.formatted(date: .abbreviated, time: .shortened))",
        s.isRunning ? "It is running right now." : nil,
        "The transcript goes to the Trash, so you can put it back.",
    ].compactMap { $0 }.joined(separator: "\n")
    alert.addButton(withTitle: "Move to Trash")
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return false }

    if trashSession(s) { return true }

    let failed = NSAlert()
    failed.alertStyle = .warning
    failed.messageText = "Couldn't move it to the Trash"
    failed.informativeText = "The file may be open or protected. Nothing was changed."
    failed.runModal()
    return false
}

/// Prompts for a custom session name. An empty name restores the title read from the transcript.
// Like the delete confirmation, this is an NSAlert because selecting a context-menu item closes
// the menu-bar panel before a SwiftUI sheet can be presented.
@MainActor
func promptToRename(_ s: Session) -> Bool {
    NSApp.activate(ignoringOtherApps: true)

    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
    field.stringValue = s.name ?? ""
    field.placeholderString = s.title

    let alert = NSAlert()
    alert.messageText = "Rename session"
    alert.informativeText = "Enter a custom name. Leave it empty to use the automatic title."
    alert.accessoryView = field
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field

    guard alert.runModal() == .alertFirstButtonReturn else { return false }
    Names.set(field.stringValue, for: s.sessionID)
    return true
}

// MARK: - UI

private func puzzlePiece(_ rect: NSRect, radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
}

/// Creo's four-piece mark, redrawn as paths so the menu-bar version stays crisp.
private func drawCreoMark(in bounds: NSRect) {
    let unit = min(bounds.width, bounds.height)
    let x = bounds.midX - unit / 2, y = bounds.midY - unit / 2
    let r = unit * 0.10
    let pieces = [
        puzzlePiece(NSRect(x: x + unit * 0.46, y: y + unit * 0.51,
                           width: unit * 0.44, height: unit * 0.41), radius: r),
        puzzlePiece(NSRect(x: x + unit * 0.10, y: y + unit * 0.09,
                           width: unit * 0.42, height: unit * 0.42), radius: r),
        puzzlePiece(NSRect(x: x + unit * 0.28, y: y + unit * 0.54,
                           width: unit * 0.18, height: unit * 0.18), radius: unit * 0.07),
        puzzlePiece(NSRect(x: x + unit * 0.53, y: y + unit * 0.27,
                           width: unit * 0.20, height: unit * 0.23), radius: unit * 0.07),
    ]
    NSColor.black.setFill()
    pieces.forEach { $0.fill() }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current?.compositingOperation = .clear
    [NSPoint(x: x + unit * 0.68, y: y + unit * 0.92),
     NSPoint(x: x + unit * 0.10, y: y + unit * 0.30),
     NSPoint(x: x + unit * 0.63, y: y + unit * 0.27)].forEach { center in
        let radius = unit * 0.052
        NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                    width: radius * 2, height: radius * 2)).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
}

let statusIcon = makeStatusIcon(badged: false)
/// The same mark with a dot in its top-right corner, shown while an update is waiting.
let badgedStatusIcon = makeStatusIcon(badged: true)

private func makeStatusIcon(badged: Bool) -> NSImage {
    let icon = NSImage(size: NSSize(width: 19, height: 19), flipped: false) { bounds in
        drawCreoMark(in: bounds.insetBy(dx: 0.5, dy: 0.5))
        if badged {
            let center = NSPoint(x: bounds.maxX - 2.5, y: bounds.maxY - 2.5)
            func circle(_ r: CGFloat) -> NSBezierPath {
                NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
            }
            // Cut a gap around the dot so it reads as a badge, not part of the mark.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.compositingOperation = .clear
            circle(3.6).fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.black.setFill()
            circle(2.4).fill()
        }
        return true
    }
    icon.isTemplate = true   // white on a dark menu bar, black on a light one
    return icon
}

struct SessionList: View {
    @State private var sessions: [Session] = []
    @State private var loadingSessions = true
    @State private var query = ""
    @AppStorage("skipPermissions") private var skipPermissions = false
    @State private var hovered: String?
    @State private var insideMatches: [String: String] = [:]   // session id -> the passage that matched
    @State private var searchingInside = false
    @State private var updateAvailable: String?
    @State private var updating = false
    @State private var updateFailure: String?
    @AppStorage("agentFilterRaw") private var agentFilterRaw = ""
    @AppStorage("activeOnly") private var activeOnly = false
    private var agentFilter: Agent? {
        get { Agent(rawValue: agentFilterRaw) }
        nonmutating set { agentFilterRaw = newValue?.rawValue ?? "" }
    }

    /// Matches on the visible label and path, plus anything found inside the transcripts.
    var filtered: [Session] {
        sessions.filter { s in
            guard agentFilter == nil || s.agent == agentFilter else { return false }
            guard !activeOnly || s.isActive else { return false }
            guard !query.isEmpty else { return true }
            return (s.cwd + " " + s.label).localizedCaseInsensitiveContains(query)
                || insideMatches[s.sessionID] != nil
        }
    }

    /// How many sessions each agent has, on purpose not narrowed by the Active toggle or the
    /// search box.
    ///
    // ponytail: these counts also decide whether a pill is disabled. Narrowing them by Active
    //           made "All" read 1 of 15, and greyed out Codex whenever no Codex session happened
    //           to be active — stranding you on a filter with no way back to the other agent.
    func count(_ agent: Agent?) -> Int {
        agent == nil ? sessions.count : sessions.filter { $0.agent == agent }.count
    }

    /// Says which filter emptied the list, so it never just looks broken.
    var emptyReason: String {
        if loadingSessions { return "Loading sessions…" }
        if sessions.isEmpty { return "No sessions yet." }
        if !query.isEmpty { return searchingInside ? "Searching…" : "Nothing matches “\(query)”." }
        if activeOnly {
            return agentFilter.map { "No \($0.label) session is active right now." }
                ?? "Nothing is active right now."
        }
        return agentFilter.map { "No \($0.label) sessions." } ?? "No sessions."
    }

    var activeCount: Int {
        sessions.filter { $0.isActive && (agentFilter == nil || $0.agent == agentFilter) }.count
    }

    var body: some View {
        VStack(spacing: 8) {
            TextField("Search sessions and conversations", text: $query)
                .textFieldStyle(.roundedBorder)
                // Debounced, and .task(id:) cancels the previous scan when the query changes.
                .task(id: query) {
                    guard query.count >= 2 else { insideMatches = [:]; return }
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                    searchingInside = true
                    let text = query
                    let hits: [String: String] = await Task.detached(priority: .userInitiated) {
                        sessionsContaining(text)
                    }.value
                    guard !Task.isCancelled else { return }
                    insideMatches = hits
                    searchingInside = false
                }

            HStack(spacing: 6) {
                ForEach([nil] + Agent.allCases.map { Optional($0) }, id: \.self) { agent in
                    let selected = agentFilter == agent
                    Button {
                        agentFilter = agent
                    } label: {
                        HStack(spacing: 4) {
                            Text(agent?.label ?? "All")
                            Text("\(count(agent))")
                                .foregroundStyle(.secondary)
                                .font(.system(size: 10))
                        }
                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(selected ? AnyShapeStyle(.selection) : AnyShapeStyle(.quaternary),
                                    in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(count(agent) == 0 && agent != nil)
                    .opacity(count(agent) == 0 && agent != nil ? 0.4 : 1)
                }
                Spacer()
                // The ones you are still in: running now, or written to within the hour.
                Button { activeOnly.toggle() } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(activeOnly ? AnyShapeStyle(.black.opacity(0.65)) : AnyShapeStyle(.green))
                            .frame(width: 5, height: 5)
                        Text("Active")
                        Text("\(activeCount)")
                            .foregroundStyle(activeOnly ? AnyShapeStyle(.black.opacity(0.55))
                                                        : AnyShapeStyle(.secondary))
                            .font(.system(size: 10))
                    }
                    .font(.system(size: 11, weight: activeOnly ? .semibold : .regular))
                    // Filled green when it is on: the one filter that hides rows should be
                    // obvious at a glance, or an empty list looks like a broken app.
                    // Dark text, because white on system green is barely legible.
                    .foregroundStyle(activeOnly ? AnyShapeStyle(.black.opacity(0.85))
                                                : AnyShapeStyle(.primary))
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(activeOnly ? AnyShapeStyle(Color.green) : AnyShapeStyle(.quaternary),
                                in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                // Nothing active means the filter has nothing to show; the newest rows are already
                // at the top of the list, which is where you look once everything is closed.
                .disabled(activeCount == 0 && !activeOnly)   // still clickable when it is how you got here
                .opacity(activeCount == 0 ? 0.4 : 1)
                .help("Only sessions running now or touched in the last hour")
            }

            ScrollView {
                if filtered.isEmpty {
                    Text(emptyReason)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 28)
                }
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filtered) { s in
                        Button { resume(s, skipPermissions: skipPermissions) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    if s.isRunning {
                                        Circle().fill(.green).frame(width: 6, height: 6)
                                            .help("Running now")
                                    } else if s.isActive {
                                        // Nobody is on it this second, but you were, minutes ago.
                                        Circle().strokeBorder(.green, lineWidth: 1).frame(width: 6, height: 6)
                                            .help("Active in the last hour")
                                    }
                                    Text(s.label)
                                        .lineLimit(1)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(s.exists ? .primary : .secondary)
                                }

                                HStack(spacing: 6) {
                                    if agentFilter == nil {
                                        Text(s.agent.label)
                                            .font(.system(size: 9, weight: .medium))
                                            .padding(.horizontal, 4).padding(.vertical, 1)
                                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 3))
                                    }
                                    Text(s.shortPath)
                                        .lineLimit(1).truncationMode(.head)
                                    Text("·")
                                    Text(s.when)
                                    // Enough of the id to recognise it; the menu copies the whole thing.
                                    Text(s.sessionID.prefix(8))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .textSelection(.enabled)
                                        .help(s.sessionID)
                                    if !s.exists {
                                        Text("folder missing")
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(.quaternary, in: Capsule())
                                    }
                                }
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)

                                // What the search found inside the conversation, in its own words.
                                if let passage = insideMatches[s.sessionID], !query.isEmpty {
                                    HStack(spacing: 4) {
                                        Image(systemName: "text.magnifyingglass")
                                        Text(passage).lineLimit(1).truncationMode(.tail)
                                    }
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 6).padding(.horizontal, 8)
                            .background(hovered == s.id ? AnyShapeStyle(.selection) : AnyShapeStyle(.clear),
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!s.exists)
                        .onHover { hovered = $0 ? s.id : (hovered == s.id ? nil : hovered) }
                        .contextMenu {
                            Button("Rename…") {
                                if promptToRename(s) {
                                    Task {
                                        sessions = await Task.detached(priority: .userInitiated) {
                                            loadSessions()
                                        }.value
                                    }
                                }
                            }
                            Divider()
                            // Antigravity keeps its own record of a conversation; trashing one file leaves it listed.
                            if s.agent != .antigravity {
                                Button("Move to Trash…", role: .destructive) {
                                    if confirmAndTrash(s) { sessions = loadSessions() }
                                }
                            }
                            Button("Copy session id") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(s.sessionID, forType: .string)
                            }
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.id)])
                            }
                        }
                        .help(s.exists ? """
                                         Resume — switches to its window if it is already open
                                         Started \(s.created.formatted(date: .abbreviated, time: .shortened))
                                         """
                                       : "That folder no longer exists")
                    }
                }
            }
            .frame(height: 360)

            Toggle("Run without approval prompts", isOn: $skipPermissions)
                .toggleStyle(.checkbox)
                .font(.caption)
                .foregroundStyle(skipPermissions ? .primary : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help("Applies to Claude and Codex. Codex sandbox limits still apply.")

            if let newer = updateAvailable {
                Button {
                    guard !updating else { return }
                    updating = true
                    updateFailure = nil
                    Task {
                        if let failure = await Update.install(newer) {
                            updating = false
                            updateFailure = failure
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: updating ? "arrow.triangle.2.circlepath" : "arrow.down.circle")
                        Text(updating ? "Updating Creo…"
                             : updateFailure == nil ? "Update to version \(newer)"
                             : "Update failed — click to retry")
                        Spacer()
                    }
                    .font(.caption)
                    .padding(.vertical, 5).padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(updating)
                .help(updateFailure ?? "Install the update automatically and reopen Creo")
            }

            HStack {
                Text(searchingInside ? "searching…" : "\(filtered.count) sessions")
                    .font(.caption).foregroundStyle(.secondary)
                // Visible version, so "did the upgrade land?" is answerable at a glance.
                Text("v\(Update.current)")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain).font(.caption)
            }
        }
        .padding(10)
        .frame(width: 340)
        // Reading transcripts and inspecting live agent processes takes a noticeable fraction
        // of a second. Keep it off the main actor so clicking the menu-bar icon opens the panel
        // immediately, then fill in the rows when the scan finishes.
        .task {
            loadingSessions = true
            sessions = await Task.detached(priority: .userInitiated) { loadSessions() }.value
            loadingSessions = false
        }
        .task { updateAvailable = await Update.newerVersion() }
    }
}

@main
struct CreoApp: App {
    @NSApplicationDelegateAdaptor(CreoDelegate.self) private var delegate

    init() {
        // Local visual check without changing login items or shell settings.
        if CommandLine.arguments.contains("--notch-preview") {
            return
        }
        // runnable check: `swift run creo --list`
        // runnable check: `swift run creo --search <text>`
        if let i = CommandLine.arguments.firstIndex(of: "--search"), i + 1 < CommandLine.arguments.count {
            let hits = sessionsContaining(CommandLine.arguments[i + 1])
            let rows = loadSessions().filter { hits[$0.sessionID] != nil }
            rows.forEach { print("\($0.agent.label)  \($0.label.prefix(40))\n    \(hits[$0.sessionID] ?? "")") }
            assert(rows.allSatisfy { !($0.label.isEmpty) }, "matched a session with no label")
            print("\(rows.count) of \(hits.count) matches are sessions you can open")
            exit(0)
        }
        if CommandLine.arguments.contains("--list") {
            let s = loadSessions()
            s.forEach { print("\($0.exists ? " " : "!")\($0.when)  \($0.cwd)  \($0.agent.label)  \($0.sessionID)  \($0.isRunning ? "[running] " : "")\($0.name == nil ? "" : "[named] ")\($0.label.prefix(50))") }
            assert(s.allSatisfy { !$0.cwd.isEmpty && !$0.id.isEmpty }, "parsed session missing cwd/id")
            print("\(s.count) sessions")
            exit(0)
        }
        if CommandLine.arguments.contains("--usage") {
            func secret(_ oauth: String) -> Data { Data("{\"claudeAiOauth\":{\(oauth)}}".utf8) }
            precondition(PlanUsage.claudeToken(Data()).token == nil)
            precondition(PlanUsage.claudeToken(secret(#""accessToken":"t","expiresAt":1000"#)).token == nil)
            precondition(PlanUsage.claudeToken(secret(#""accessToken":"t","expiresAt":99999999999999"#)).token == "t")
            precondition(PlanUsage.claudeToken(secret(#""accessToken":"t""#)).token == "t")
            precondition(PlanUsage.planName("max", tier: "default_claude_max_20x") == "Ultra")
            precondition(PlanUsage.planName("max", tier: "default_claude_max_5x") == "Max")
            precondition(PlanUsage.planName("ultra") == "Ultra")
            precondition(PlanUsage.planName("plus") == "Plus")
            precondition(PlanUsage.planName("") == nil && PlanUsage.planName(nil) == nil)
            for (id, name) in [("plus", "Plus"), ("pro", "Pro"), ("prolite", "Pro"), ("promax", "Pro"), ("go", "Go"), ("free", "Free"),
                               ("team", "Team"), ("business", "Business"), ("self_serve_business_usage_based", "Business"),
                               ("ent26", "Enterprise"), ("enterprise_cbp_automation", "Enterprise"), ("edu_plus", "Edu"), ("education", "Edu")] {
                precondition(PlanUsage.codexPlanName(id) == name, id)
            }
            precondition(PlanUsage.codexPlanName("something_new") == "Something New" && PlanUsage.codexPlanName(nil) == nil)
            precondition(PlanUsage.codexPlanName("self_serve_something_usage_based_v2") == nil)
            func codex(_ limits: String) -> PlanUsage? {
                ((try? JSONSerialization.jsonObject(with: Data(#"{"rateLimits":\#(limits)}"#.utf8))) as? [String: Any]).flatMap { PlanUsage(codex: $0) }
            }
            let short = #"{"usedPercent":10,"windowDurationMins":300,"resetsAt":4000000000}"#
            let long = #"{"usedPercent":20,"windowDurationMins":10080,"resetsAt":4000000000}"#
            let bare = #"{"usedPercent":30,"resetsAt":4000000000}"#
            for (limits, five, week) in [(#"{"primary":\#(short),"secondary":\#(long)}"#, 90, 80),   // Plus today
                                         (#"{"primary":\#(long),"secondary":null}"#, nil, 80),        // no 5-hour limit
                                         (#"{"primary":null,"secondary":\#(long)}"#, nil, 80),
                                         (#"{"primary":\#(long),"secondary":\#(short)}"#, 90, 80),   // swapped
                                         (#"{"primary":\#(short),"secondary":null}"#, 90, nil),
                                         (#"{"primary":\#(bare),"secondary":\#(bare)}"#, 70, 70)] as [(String, Int?, Int?)] {
                precondition(codex(limits)?.fiveHour?.remaining == five && codex(limits)?.weekly?.remaining == week, limits)
            }
            let status = #"{"userStatus":{"userTier":{"name":"Google AI Pro"},"cascadeModelConfigData":{"clientModelConfigs":[{"modelId":"no-label","quotaInfo":{"remainingFraction":1,"resetTime":"2999-01-01T00:00:00Z"}},{"label":"A","quotaInfo":{"remainingFraction":0.25,"resetTime":"2999-01-01T00:00:00Z"}},{"label":"Used up","quotaInfo":{"resetTime":"2999-01-01T00:00:00Z"}},{"label":"No quota","quotaInfo":{}}]}}}"#
            let ag = (try? JSONSerialization.jsonObject(with: Data(status.utf8)) as? [String: Any]).flatMap { AntigravityUsage(status: $0) }
            precondition(ag?.plan == "Pro" && ag?.models.map(\.name) == ["no-label", "A", "Used up"])
            precondition(ag?.models.map(\.window.remaining) == [100, 25, 0] && ag?.lowest?.remaining == 0)
            func model(_ name: String, _ left: Int, _ reset: Double = 4e9) -> AntigravityUsage.Model {
                .init(name: name, window: UsageWindow(remaining: left, resetsAt: Date(timeIntervalSince1970: reset)))
            }
            let flash = AntigravityUsage(plan: nil, models: [model("Flash (High)", 100), model("Flash (Medium)", 100),
                                                              model("Flash (Low)", 100), model("Opus (Thinking)", 40),
                                                              model("Pro (High)", 90), model("Pro (Low)", 50)])
            precondition(flash.grouped.map(\.name) == ["Flash", "Opus", "Pro (High)", "Pro (Low)"])
            precondition(AntigravityUsage(plan: nil, models: [model("A (x)", 9, 1), model("A (y)", 9, 2)]).grouped.count == 2)
            // Least left first; on a tie, the most tokens (a grouped name collects its variants), then the original order.
            let picks = AntigravityUsage(plan: nil, models: [model("A", 100), model("B (x)", 100), model("B (y)", 100),
                                                             model("C", 40), model("D", 100)])
            precondition(picks.ordered(byTokens: ["D": 5, "B (x)": 3, "B (y)": 4]).map(\.name) == ["C", "B", "D", "A"])
            precondition(picks.ordered(byTokens: [:]).map(\.name) == ["C", "A", "B", "D"])
            let reply = #"{"generatorMetadata":[{"chatModel":{"modelDisplayName":"M","retryInfos":[{"usage":{"inputTokens":"100","outputTokens":"7"}},{"traceId":"x"}]}},{"chatModel":{"retryInfos":[{"usage":{"inputTokens":"50","outputTokens":"3"}}]}}]}"#
            let used = (try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any]).flatMap(AntigravityUsage.tokens(in:))
            precondition(used?.input == 150 && used?.output == 10 && used?.byModel == ["M": 107] && AntigravityUsage.tokens(in: [:]) == nil)
            let keep = AntigravityUsage(plan: "Pro", models: [model("Live", 40, 4e9), model("Reset already", 10, 1)])
            let kept = { () -> Data? in
                let d = UserDefaults.standard.data(forKey: AntigravityUsage.savedKey); keep.save()
                defer { UserDefaults.standard.set(d, forKey: AntigravityUsage.savedKey) }   // leave the real one alone
                return UserDefaults.standard.data(forKey: AntigravityUsage.savedKey)
            }()
            let back = AntigravityUsage.saved(kept)
            precondition(back?.plan == "Pro" && back?.models.map(\.name) == ["Live"] && back?.models.first?.window.remaining == 40)
            precondition(AntigravityUsage.saved(nil) == nil)
            precondition(tokenCount(62593) == "62.6k" && tokenCount(950) == "950" && tokenCount(1_200_000) == "1.2M")
            func saved(_ stamp: String) -> PlanUsage? {
                PlanUsage.savedClaude(Data(#"{"five_hour":null,"seven_day":{"utilization":52.0,"resets_at":"\#(stamp)"}}"#.utf8))
            }
            precondition(saved("2999-01-01T00:00:00.5+00:00")?.weekly?.remaining == 48)
            precondition(saved("2000-01-01T00:00:00+00:00") == nil)
            precondition(PlanUsage.savedClaude(nil) == nil)
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached {
                let (claude, claudePlan) = await PlanUsage.readClaude()
                if let claudePlan { print("Claude plan: \(claudePlan)") }
                var claudeUsage: PlanUsage?
                if case .usage(let usage) = claude { claudeUsage = usage }
                if let ag = await AntigravityUsage.read() {
                    if let plan = ag.plan { print("Antigravity plan: \(plan)") }
                    for model in ag.models {
                        print("Antigravity \(model.name): \(model.window.remaining)% remaining, resets \(model.window.resetsAt.formatted())")
                    }
                } else { print("Antigravity usage unavailable. Open Antigravity to see it.") }
                for (title, usage) in [("Codex", PlanUsage.readCodex()), ("Claude", claudeUsage)] {
                    guard let usage else { print("\(title) usage unavailable. \(title == "Claude" ? claude.note ?? "" : "")"); continue }
                    if let plan = usage.plan { print("\(title) plan: \(plan)") }
                    for (name, window) in [("5h", usage.fiveHour), ("Weekly", usage.weekly)] {
                        if let window {
                            print("\(title) \(name): \(window.remaining)% remaining, resets \(window.resetsAt.formatted())")
                        }
                    }
                }
                semaphore.signal()
            }
            semaphore.wait()
            exit(0)
        }
        // runnable check: `swift run creo --update`
        if CommandLine.arguments.contains("--update") {
            assert(Update.isNewer("1.10.0", than: "1.9.0") && !Update.isNewer("1.9.0", than: "1.10.0"),
                   "version compare is doing a string comparison")
            assert(!Update.isNewer(Update.current, than: Update.current), "a version is newer than itself")
            var latest: String?
            let done = DispatchSemaphore(value: 0)   // init() is not async; the check still asks GitHub
            // Detached: init() is main-actor bound, so an inherited Task would wait on the
            // very thread the semaphore is holding.
            Task.detached { latest = await Update.newerVersion(); done.signal() }
            done.wait()
            print("running \(Update.current), \(latest.map { "\($0) is out" } ?? "up to date")")
            let disk = Update.installedVersion(at: URL(fileURLWithPath: stableBundlePath()))
            print("installed on disk: \(disk ?? "not an app bundle")")
            print("upgrade with: \(Update.upgradeCommand)")
            print("shell notice: \(Update.noticeFile.path)")
            exit(0)
        }
        enableLaunchAtLogin()
        Update.installShellNotice()
        Update.watch()
        DispatchQueue.main.async { NotchController.shared.start() }
    }

    var body: some Scene {
        Settings { EmptyView() }
    }
}

@MainActor
final class CreoDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = statusIcon
        item.button?.toolTip = "Creo — sessions and usage"
        item.button?.target = self
        item.button?.action = #selector(toggleNotch)
        statusItem = item
        NotchController.shared.statusButton = item.button
        NotchController.shared.start()
        if CommandLine.arguments.contains("--open-preview") {
            // macOS places the icon a moment after launch; before that the panel opens off screen.
            // ponytail: fixed delay, watch the button's window for a move if a slow Mac misses it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { NotchController.shared.show() }
        }
    }

    @objc private func toggleNotch() {
        NotchController.shared.toggle()
    }
}
