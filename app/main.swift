// Agent Huddle: kleines Fenster mit einer Figur je Claude-Code-Sitzung auf diesem Mac.
// Eigene Fassung auf Basis von helloaiwithalex-oss/agent-huddle (MIT, siehe LICENSE).
// Der Hook (hook/main.swift) meldet jedes Ereignis an den lokalen Server unten. PermissionRequest bleibt
// offen, bis im Fenster geantwortet wird.
import Cocoa
import Network
import SwiftUI

// AGENT_HUDDLE_HOME: another state folder (the test harness runs its own copy there, apart from real sessions).
// AGENT_HUDDLE_TEST=1: turns on the /test/* endpoints and mutes sounds. Both unset = normal widget.
let env = ProcessInfo.processInfo.environment
let stateDir = env["AGENT_HUDDLE_HOME"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".agent-huddle")
let testMode = env["AGENT_HUDDLE_TEST"] == "1"
let commandsDir = stateDir.appendingPathComponent("commands")  // jump/close requests for the VS Code helper
let serverFile = stateDir.appendingPathComponent("server.json")
let homeDir = FileManager.default.homeDirectoryForCurrentUser
// Im Test eigene Ordner, damit echte Sitzungen nie auftauchen.
let sessionsDir = testMode ? stateDir.appendingPathComponent("sessions") : homeDir.appendingPathComponent(".claude/sessions")
let projectsDir = testMode ? stateDir.appendingPathComponent("projects") : homeDir.appendingPathComponent(".claude/projects")
let appSessionsDir = testMode ? stateDir.appendingPathComponent("app-sessions")
    : homeDir.appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")

let lime = Color(red: 0xd7 / 255, green: 1, blue: 0x3f / 255)
func rgb(_ hex: Int) -> Color {
    Color(red: Double((hex >> 16) & 0xff) / 255, green: Double((hex >> 8) & 0xff) / 255, blue: Double(hex & 0xff) / 255)
}
let palette: [Color] = [rgb(0x4a86f7), rgb(0xff7aa8), rgb(0xffa64d), rgb(0x9b7bff), rgb(0x3fd6a6), rgb(0xffd23f)]

// MARK: - Model

enum Mood { case idle, working, needsYou, done }

struct Ask: Identifiable {
    let id: String
    let text: String                // einzeiliger, gekürzter Titel; Vollständiges steht in code
    var code: [CodeLine] = []       // the whole command, or the diff of an edit
    var questions: [Question] = []  // AskUserQuestion: answered right here instead of Allow/Deny
    var input: [String: Any] = [:]  // original tool input, echoed back with the answers
    var stats = ""                  // "+12 −3 Zeilen"
    var cut: Bool { code.contains { $0.cut } }
    var key = ""                    // toolKey(name, input): matches the tool's result when it's answered in VS Code
    var suggestions: [[String: Any]] = []  // Claude Code's "Yes, and don't ask again" options (permission_suggestions)
}

/// Nur Dauerregeln, die etwas erlauben und deren Wirkung der Knopf vollständig nennen kann.
func offered(_ s: [String: Any]) -> Bool {
    switch s["type"] as? String ?? "" {
    case "addRules":
        guard s["behavior"] as? String == "allow", let rules = s["rules"] as? [[String: Any]], !rules.isEmpty else { return false }
        return rules.allSatisfy { $0["toolName"] is String }
    case "addDirectories": return !(s["directories"] as? [String] ?? []).isEmpty
    case "setMode": return ["acceptEdits", "auto"].contains(s["mode"] as? String ?? "")
    default: return false
    }
}

/// Beschriftung mit allen Regeln und dem Geltungsbereich, ungekürzt.
func suggestionLabel(_ s: [String: Any]) -> String {
    var text: String
    switch s["type"] as? String ?? "" {
    case "addRules":
        text = "Immer erlauben: " + (s["rules"] as? [[String: Any]] ?? []).map { r -> String in
            let tool = r["toolName"] as? String ?? "?"
            if let c = r["ruleContent"] as? String, !c.isEmpty { return "\(tool)(\(c))" }
            return "\(tool) (alles)"
        }.joined(separator: ", ")
    case "addDirectories": text = "Immer erlauben: Ordner " + (s["directories"] as? [String] ?? []).joined(separator: ", ")
    default: text = s["mode"] as? String == "auto" ? "Ja, und in den Auto-Modus wechseln" : "Ja, und Änderungen ab jetzt automatisch annehmen"
    }
    switch s["destination"] as? String ?? "" {
    case "session": text += " · nur diese Sitzung"
    case "localSettings": text += " · in diesem Projekt"
    case "projectSettings": text += " · in diesem Projekt, für alle Beteiligten"
    case "userSettings": text += " · ÜBERALL auf diesem Mac"
    case let other: text += " · Geltung: \(other.isEmpty ? "unbekannt" : other)"
    }
    return reveal(text)
}

/// Same tool + same input → same key (how a held question is matched to its tool result).
func toolKey(_ name: String, _ input: Any?) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: input ?? [String: Any](), options: [.sortedKeys])) ?? Data()
    return name + "|" + (String(data: data, encoding: .utf8) ?? "")
}

struct Question: Identifiable {
    let id: Int
    let text: String
    let header: String
    let options: [(label: String, desc: String)]
    let multi: Bool
}

func questionsIn(_ input: [String: Any]) -> [Question] {
    let qs = input["questions"] as? [[String: Any]] ?? []
    return qs.enumerated().compactMap { i, q in
        guard let text = q["question"] as? String else { return nil }
        let opts = (q["options"] as? [[String: Any]] ?? []).compactMap { o -> (label: String, desc: String)? in
            guard let l = o["label"] as? String else { return nil }
            return (l, o["description"] as? String ?? "")
        }
        return Question(id: i, text: text, header: q["header"] as? String ?? "", options: opts, multi: q["multiSelect"] as? Bool == true)
    }
}

struct Agent: Identifiable {
    let id: String  // Claude session_id
    var name = "Claude"
    var named = false
    var seen = false  // got a prompt / tool / question / transcript content; VS Code's idle background sessions never do
    var titleRank = 0  // name source: 0 prompt, 1 VS Code's auto title, 2 a tab rename, 3 slash command (Review · X …)
    var mood: Mood = .idle
    var detail = "startet"
    var color: Color
    var seed = Double.random(in: 0...10)
    var claudePid = 0
    var claudePpid = 0
    var panel = false  // VS Code chat panel session (no terminal to type "go" into)
    var desktop = false  // Claude desktop app session (jump = bring the app forward; × just clears the row)
    var appId = ""  // the app the session runs in (Terminal, iTerm, VS Code…), from the hook's environment
    /// Runs outside VS Code and the desktop app (Terminal, iTerm…): ↗ brings that app forward, × clears the row.
    var otherApp: Bool { !desktop && !panel && !appId.isEmpty && appId != "com.microsoft.VSCode" }
    /// Name for the "hand it back" button: "In VS Code", "In Claude app", "In Terminal"…
    var appName: String {
        if desktop { return "Claude" }
        guard otherApp, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appId) else { return "VS Code" }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
    var helpers = 0
    var asks: [Ask] = []
    var endedAt: Date?
    var lastSeen = Date()
    var transcript: String?
    var cwd = ""
    var step: Step?  // from the "▰▰▱ 3/6 · Label" progress lines skills post
    var hostId = ""  // Kennung der Sitzung in der Claude-App (local_…), für den Direktsprung
    var link: URL? {
        guard desktop, hostId.range(of: #"^local_[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "claude://claude.ai/epitaxy/" + hostId)
    }
    var kick = 0  // zählt hoch, wenn die Figur kurz hüpfen soll
    var lastKick = Date.distantPast

    /// Alles, was man im Fenster sieht. Nur wenn sich davon etwas ändert, wird neu gezeichnet.
    var look: Look {
        Look(id: id, name: name, seen: seen, mood: mood, detail: detail, helpers: helpers, asks: asks.map(\.id),
             step: step, kick: kick, ended: endedAt != nil, app: appId, desktop: desktop, panel: panel)
    }
}

struct Look: Equatable {
    let id: String, name: String, seen: Bool, mood: Mood, detail: String, helpers: Int, asks: [String]
    let step: Step?, kick: Int, ended: Bool, app: String, desktop: Bool, panel: Bool
}

struct Step: Equatable {
    let n: Int
    let total: Int
    let label: String
    var fraction: Double { total > 0 ? min(1, Double(n) / Double(total)) : 0 }
}

enum ActState { case running, done, failed }

struct CodeLine: Hashable {
    enum Kind { case plain, add, del, cmd, dim, warn }
    let text: String
    let kind: Kind
    var cut = false  // hier fehlt etwas: dann warnt die Karte
}

struct Action: Identifiable {
    let id: String
    let tool: String
    let title: String  // file name, command description, pattern…
    let path: String   // right-hand label in the code pane
    let lead: [CodeLine]  // from the call itself (diff, command)
    var result = ""
    var state = ActState.running
}

/// Where we are in each transcript file (not published, so polling doesn't redraw).
struct Tail {
    var offset: UInt64 = 0
    var rest = Data()
    var started = false
    var skipFirst = false
}

final class Store: ObservableObject {
    var agents: [Agent] = [] {
        willSet { if newValue.map(\.look) != agents.map(\.look) { objectWillChange.send() } }
        didSet {
            // Verschiebt sich etwas, während jemand klickt, darf der Klick nicht die nächste Anfrage treffen.
            let now = shown.flatMap { [$0.id] + $0.asks.map(\.id) }
            guard now != layout else { return }
            layout = now
            lockBriefly()
        }
    }
    func lockBriefly() {
        lockCount += 1
        let mine = lockCount
        locked = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            if self?.lockCount == mine { self?.locked = false }
        }
    }
    private var layout: [String] = []
    private var lockCount = 0
    @Published var locked = false
    var actions: [String: [Action]] = [:]  // Sitzung -> letzte Werkzeugaufrufe, älteste zuerst
    var dismissed: Set<Int> = []  // Prozesse, deren Zeile entfernt wurde; das nächste Ereignis holt sie zurück
    var titleChecked: [String: Date] = [:]
    @Published var limits: Limits?
    @Published var limitsAge = ""  // ändert sich, sobald ein Wert veraltet oder abläuft, damit neu gezeichnet wird
    @Published var collapsed = UserDefaults.standard.bool(forKey: "collapsed") {
        didSet { UserDefaults.standard.set(collapsed, forKey: "collapsed") }
    }
    /// Nur noch ein schmaler Streifen am Bildschirmrand.
    @Published var mini = testMode ? env["AGENT_HUDDLE_MINI"] == "1" : UserDefaults.standard.bool(forKey: "mini") {
        didSet { if !testMode { UserDefaults.standard.set(mini, forKey: "mini") }; lockBriefly() }
    }
    @Published var muted = UserDefaults.standard.bool(forKey: "muted") {
        didSet { UserDefaults.standard.set(muted, forKey: "muted") }
    }
    var held: [String: NWConnection] = [:]  // ask id -> the hook request waiting for your click
    @Published var openId: String?  // agent shown in the big live view
    @Published var pickedAction: String?  // action picked in that view (nil = follow the latest)
    var tails: [String: Tail] = [:]
    var useKeys: [String: String] = [:]  // transcript tool_use id -> toolKey, to spot results of held questions
    private var nextColor = 0

    var shown: [Agent] {  // seen agents; the ones waiting for you first, otherwise in arrival order
        agents.filter { $0.seen }.enumerated().sorted { x, y in
            let (px, py) = (x.element.mood == .needsYou ? 0 : 1, y.element.mood == .needsYou ? 0 : 1)
            return px != py ? px < py : x.offset < y.offset
        }.map(\.element)
    }
    var needsYouCount: Int { agents.filter { $0.mood == .needsYou }.count }

    private func index(_ sid: String) -> Int {
        if let i = agents.firstIndex(where: { $0.id == sid }) { return i }
        agents.append(Agent(id: sid, color: nextPaletteColor()))
        return agents.count - 1
    }

    func nextPaletteColor() -> Color {
        nextColor += 1
        return palette[(nextColor - 1) % palette.count]
    }

    /// Returns an ask id when the connection must stay open for a decision.
    func handle(_ e: [String: Any], conn: NWConnection) -> String? {
        guard let sid = e["session_id"] as? String else { return nil }
        let event = e["hook_event_name"] as? String ?? ""
        let i = index(sid)
        var a = agents[i]
        let before = a.mood
        var holdId: String?
        a.lastSeen = Date()
        a.endedAt = nil
        if let p = e["claude_pid"] as? Int, p > 0 { a.claudePid = p }
        if let p = e["claude_ppid"] as? Int, p > 0 { a.claudePpid = p }
        if let p = e["panel"] as? Bool { a.panel = p }
        if let p = e["desktop"] as? Bool { a.desktop = p }
        if let p = e["app_id"] as? String, !p.isEmpty { a.appId = p }
        if let p = e["transcript_path"] as? String, !p.isEmpty { a.transcript = p }
        if let p = e["cwd"] as? String, !p.isEmpty, a.cwd.isEmpty { a.cwd = p }
        if let p = e["host_session_id"] as? String { a.hostId = p }
        dismissed.remove(a.claudePid)
        let detailBefore = a.detail

        switch event {
        case "SessionStart":
            a.mood = .idle
            a.detail = "bereit"
        case "UserPromptSubmit":
            a.seen = true
            settle(&a, a.asks.map(\.id))
            if !a.named, let p = e["prompt"] as? String {
                a.named = true
                if let n = skillName(p) { a.name = n; a.titleRank = 3 } else if a.titleRank == 0 { a.name = nameFor(p) }
            }
            if let s = a.step, s.n >= s.total { a.step = nil }  // finished job's bar → cleared by the new request
            a.mood = .working
            a.detail = "denkt nach…"
        case "PreToolUse":
            a.seen = true
            if a.asks.isEmpty { a.mood = .working }
            a.detail = describe(e)
        case "PostToolUse", "PostToolUseFailure":
            // the tool ran, so its question was answered in VS Code
            let key = toolKey(e["tool_name"] as? String ?? "", e["tool_input"])
            settle(&a, a.asks.filter { $0.key == key }.map(\.id))
            if a.asks.isEmpty && a.mood != .working { a.mood = .working }
        case "SubagentStart":
            a.helpers += 1
        case "SubagentStop":
            a.helpers = max(0, a.helpers - 1)
        case "PermissionRequest":
            a.seen = true
            let id = UUID().uuidString
            held[id] = conn
            let input = e["tool_input"] as? [String: Any] ?? [:]
            let qs = e["tool_name"] as? String == "AskUserQuestion" ? questionsIn(input) : []
            let sugg = (e["permission_suggestions"] as? [[String: Any]] ?? []).filter(offered)
            let code = qs.isEmpty ? askCode(e) : []
            a.asks.append(Ask(id: id, text: reveal(askText(e)), code: code, questions: qs, input: input, stats: changeStats(code),
                              key: toolKey(e["tool_name"] as? String ?? "", input), suggestions: sugg))
            a.mood = .needsYou
            a.detail = qs.isEmpty ? "braucht deine Freigabe" : "hat eine Frage an dich"
            holdId = id
        case "Notification":
            let type = e["notification_type"] as? String ?? ""
            if type == "permission_prompt" && a.asks.isEmpty {
                a.mood = .needsYou
                a.detail = "braucht Freigabe · antworte in \(a.appName)"
            } else if type == "elicitation_dialog" || type == "agent_needs_input" {
                a.mood = .needsYou
                a.detail = "hat eine Frage an dich in \(a.appName)"
            }
        case "Stop":
            a.helpers = 0
            settle(&a, a.asks.map(\.id))
            if a.asks.isEmpty {
                a.mood = .idle
                a.detail = "fertig · wartet auf dich"
            }
        case "StopFailure":
            a.helpers = 0
            settle(&a, a.asks.map(\.id))
            a.mood = .idle
            a.detail = e["error"] as? String == "rate_limit" ? "angehalten · Limit erreicht" : "mit Fehler angehalten"
        case "SessionEnd":
            settle(&a, a.asks.map(\.id))
            a.mood = .done
            a.detail = "Sitzung beendet"
            a.endedAt = Date()
        default:
            break
        }
        if a.mood != before || (a.mood == .working && a.detail != detailBefore && -a.lastKick.timeIntervalSinceNow > 12) {
            a.kick += 1
            a.lastKick = Date()
        }
        agents[i] = a
        if a.mood != before && a.mood == .needsYou && !muted && !testMode {
            NSSound(named: "Glass")?.play()
        }
        return holdId
    }

    /// decision: "allow" / "deny", or nil to hand the question back to VS Code.
    /// always: one of the ask's suggestions, sent back as updatedPermissions ("Yes, and don't ask again").
    func answer(_ askId: String, _ decision: String?, always: [String: Any]? = nil) {
        if let c = held.removeValue(forKey: askId) {
            var body: [String: Any] = [:]
            if let d = decision { body["decision"] = d }
            if decision == "allow", let s = always { body["updatedPermissions"] = [s] }
            let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
            Server.reply(c, String(data: data, encoding: .utf8) ?? "{}")
        }
        clearAsk(askId, detail: decision == "allow" ? (always != nil ? "immer erlaubt · arbeitet weiter" : "erlaubt · arbeitet weiter")
                              : decision == "deny" ? "abgelehnt" : "fragt in %APP%")
    }

    /// AskUserQuestion answered in the widget: allow it with the answers filled in (question text → label(s)).
    func answer(_ askId: String, answers: [String: String]) {
        guard let i = agents.firstIndex(where: { $0.asks.contains { $0.id == askId } }),
              let ask = agents[i].asks.first(where: { $0.id == askId }) else { return }
        if let c = held.removeValue(forKey: askId) {
            var input = ask.input
            input["answers"] = answers
            let body: [String: Any] = ["decision": "allow", "updatedInput": input]
            let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
            Server.reply(c, String(data: data, encoding: .utf8) ?? "{}")
        }
        clearAsk(askId, detail: "beantwortet · arbeitet weiter")
    }

    /// Questions answered in VS Code (their tool ran / was refused, or the turn moved on): let the waiting
    /// hooks go with no decision and take the cards off. Works on the agent copy being edited.
    func settle(_ a: inout Agent, _ ids: [String]) {
        guard !ids.isEmpty else { return }
        for id in ids { if let c = held.removeValue(forKey: id) { Server.reply(c, "{}") } }
        a.asks.removeAll { ids.contains($0.id) }
        if a.asks.isEmpty && a.mood == .needsYou {
            a.mood = .working
            a.detail = "beantwortet in \(a.appName)"
        }
    }

    /// The hook went away without our answer (answered in VS Code, or it timed out).
    func dropAsk(_ askId: String) {
        guard held.removeValue(forKey: askId) != nil else { return }
        clearAsk(askId, detail: "beantwortet in %APP%")
    }

    private func clearAsk(_ askId: String, detail: String) {
        guard let i = agents.firstIndex(where: { $0.asks.contains { $0.id == askId } }) else { return }
        agents[i].asks.removeAll { $0.id == askId }
        if agents[i].asks.isEmpty && agents[i].mood == .needsYou {
            agents[i].mood = .working
            agents[i].detail = detail.replacingOccurrences(of: "%APP%", with: agents[i].appName)
        }
    }

    func focus(_ a: Agent) {
        if a.desktop {
            // Kein dokumentierter Link: Schlägt er fehl, kommt wenigstens die App nach vorn.
            if let url = a.link, NSWorkspace.shared.open(url) { return }
            bringAppForward("com.anthropic.claudefordesktop")
            return
        }
        if a.otherApp { bringAppForward(a.appId); return }
        // Chat-panel tabs: the helper extension opens the session by id through the Claude extension's
        // own command (reveals its tab, or reopens it), so VS Code never asks "allow extension to open URI?".
        if a.panel, a.id.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil {
            writeCommand("focus", a, extra: ["session_id": a.id])
            bringVSCodeForward()
            return
        }
        if a.claudePid > 0 { writeCommand("focus", a) }
        bringVSCodeForward()
    }

    /// × on a row: closes the session's tab in VS Code (terminal tab by pid, chat tab by its title, via the
    /// Agent Huddle helper extension). Already-closed sessions just leave the list.
    func close(_ a: Agent) {
        guard let i = agents.firstIndex(where: { $0.id == a.id }) else { return }
        // desktop app chats can't be closed from outside: × just clears the row (it comes back if the chat is used again)
        if a.desktop || a.otherApp || a.endedAt != nil || a.claudePid == 0 || kill(pid_t(a.claudePid), 0) != 0 {
            for ask in a.asks { answer(ask.id, nil) }
            if a.claudePid > 0 { dismissed.insert(a.claudePid) }
            agents.remove(at: i)
            if openId == a.id { openId = nil }
            return
        }
        for ask in a.asks { answer(ask.id, nil) }
        var extra: [String: Any] = a.titleRank == 1 || a.titleRank == 2 ? ["title": a.name] : [:]
        if a.panel { extra["session_id"] = a.id }  // chat tab: the extension (0.0.10+) closes it by session id
        let file = writeCommand("close", a, extra: extra)
        agents[i].detail = "schließt…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, let j = self.agents.firstIndex(where: { $0.id == a.id }) else { return }
            // gone, or a chat tab whose close the extension picked up (its process can outlive the tab)
            let claimed = a.panel && file.map { !FileManager.default.fileExists(atPath: $0.path) } == true
            if kill(pid_t(a.claudePid), 0) != 0 || claimed {
                self.agents.remove(at: j)
                if self.openId == a.id { self.openId = nil }
            } else if self.agents[j].detail == "schließt…" {
                self.agents[j].detail = "ging nicht · bitte in \(a.appName) schließen"
            }
        }
    }

    @discardableResult
    private func writeCommand(_ action: String, _ a: Agent, extra: [String: Any] = [:]) -> URL? {
        try? FileManager.default.createDirectory(at: commandsDir, withIntermediateDirectories: true)
        let json: [String: Any] = ["action": action, "claude_pid": a.claudePid, "claude_ppid": a.claudePpid,
                                   "session_id": a.id, "cwd": a.cwd, "panel": a.panel,
                                   "at": Date().timeIntervalSince1970].merging(extra) { x, _ in x }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        let name = "\(Int(Date().timeIntervalSince1970 * 1000))-\(Int.random(in: 1000...9999))"
        let tmp = commandsDir.appendingPathComponent(name + ".tmp")
        try? data.write(to: tmp)
        let dest = commandsDir.appendingPathComponent(name + ".json")
        try? FileManager.default.moveItem(at: tmp, to: dest)
        return dest
    }

    private func bringVSCodeForward() { bringAppForward("com.microsoft.VSCode") }

    private func bringAppForward(_ bundleId: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    }

    /// Every few seconds: drop closed sessions, notice killed ones, sweep stale command files.
    func tidy() {
        let now = Date()
        for i in agents.indices where agents[i].endedAt == nil && agents[i].claudePid > 0 && agents[i].asks.isEmpty {
            if kill(pid_t(agents[i].claudePid), 0) != 0 {
                agents[i].mood = .done
                agents[i].detail = "Sitzung beendet"
                agents[i].endedAt = now
            }
        }
        let keep = agents.filter { a in
            if let end = a.endedAt { return now.timeIntervalSince(end) <= 6 }
            return !(a.claudePid == 0 && now.timeIntervalSince(a.lastSeen) > 7200)
        }
        if keep.count != agents.count { agents = keep }
        actions = actions.filter { id, _ in agents.contains { $0.id == id } }
        tails = tails.filter { id, _ in agents.contains { $0.id == id } }
        if let id = openId, !agents.contains(where: { $0.id == id }) { openId = nil }
        if let files = try? FileManager.default.contentsOfDirectory(at: commandsDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for f in files {
                let mod = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
                if now.timeIntervalSince(mod) > 20 { try? FileManager.default.removeItem(at: f) }
            }
        }
    }
}

// MARK: - Test endpoints (AGENT_HUDDLE_TEST=1 only)

extension Store {
    /// "state": every agent with its mood and asks. "answer": clicks a button on an ask, as you would:
    /// {session_id, index (which ask, default 0), decision "allow"/"deny"/"vscode", always (suggestion index),
    ///  answers {question: label}}.
    func testCommand(_ cmd: String, _ body: [String: Any]) -> String {
        if cmd == "mini" {
            if let m = body["mini"] as? Bool { mini = m }
            let f = (NSApp.delegate as? AppDelegate)?.panel
            if body["klick"] != nil, let f {  // echter Mausklick, sonst in die Mitte; x und y von links oben
                let ort = NSPoint(x: body["x"] as? Double ?? f.frame.width / 2, y: f.frame.height - (body["y"] as? Double ?? f.frame.height / 2))
                for (art, n) in [(NSEvent.EventType.leftMouseDown, 1), (.leftMouseUp, 2)] {
                    if let e = NSEvent.mouseEvent(with: art, location: ort, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: f.windowNumber, context: nil, eventNumber: n, clickCount: 1, pressure: 1) { NSApp.postEvent(e, atStart: false) }
                }
            }
            let s = f?.screen?.frame ?? .zero, r = f?.frame ?? .zero
            return "{\"mini\":\(mini),\"x\":\(r.minX),\"right\":\(r.maxX),\"top\":\(r.maxY),\"w\":\(r.width),\"h\":\(r.height),\"schirmLinks\":\(s.minX),\"schirmRechts\":\(s.maxX)}"
        }
        if cmd == "punkte" {
            if let o = body["offen"] as? Bool { punkte.offen = o; if !o { lockBriefly() } }
            if let t = (body["tab"] as? String).flatMap(Gruppe.init) { punkte.tab = t }
            if let a = body["auf"] as? [String] { punkte.auf = Set(a) }
            if let t = body["punkt"] as? String, let p = punkte.alle.first(where: { $0.text.contains(t) }) { punkte.setze(p, (body["nach"] as? String).flatMap(Gruppe.init)) }
            let l = punkte.alle.map { ["projekt": $0.projekt, "text": $0.text, "gruppe": punkte.gruppe($0).rawValue, "link": punkte.obsidian($0)?.absoluteString ?? "", "auftrag": punkte.auftrag($0)] }
            let zustand: [String: Any] = ["offen": punkte.offen, "tab": punkte.tab.rawValue, "auf": punkte.auf.sorted(), "geoeffnet": punkte.geoeffnet, "punkte": l]
            return String(data: (try? JSONSerialization.data(withJSONObject: zustand)) ?? Data(), encoding: .utf8) ?? "{}"
        }
        if cmd == "open" { openId = body["session_id"] as? String; return "{}" }
        if cmd == "answer" {
            guard let sid = body["session_id"] as? String, let a = agents.first(where: { $0.id == sid }) else { return #"{"ok":false,"why":"no agent"}"# }
            let n = body["index"] as? Int ?? 0
            guard n < a.asks.count else { return #"{"ok":false,"why":"no ask"}"# }
            let ask = a.asks[n]
            if let ans = body["answers"] as? [String: String] { answer(ask.id, answers: ans) }
            else {
                let d = body["decision"] as? String
                let always = (body["always"] as? Int).flatMap { $0 < ask.suggestions.count ? ask.suggestions[$0] : nil }
                answer(ask.id, d == "vscode" ? nil : d, always: always)
            }
            return #"{"ok":true}"#
        }
        let list: [[String: Any]] = agents.map { a in
            ["id": a.id, "name": a.name, "seen": a.seen, "mood": "\(a.mood)", "detail": a.detail, "helpers": a.helpers,
             "ended": a.endedAt != nil, "panel": a.panel, "pid": a.claudePid,
             "hostId": a.hostId, "desktop": a.desktop, "link": a.link?.absoluteString ?? "",
             "asks": a.asks.map { ["stats": $0.stats, "cut": $0.cut, "text": $0.text, "full": ([$0.text] + $0.code.map(\.text)).joined(separator: "\n"), "questions": $0.questions.count, "suggestions": $0.suggestions.map { suggestionLabel($0) }] }]
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["agents": list, "visible": visibility.on, "locked": locked, "limitsAge": limitsAge, "held": held.count, "order": shown.map(\.id), "limits": limits.map { l in
            ["five": l.five?.percent ?? -1, "week": l.week?.percent ?? -1, "fiveReset": l.five?.reset?.timeIntervalSince1970 ?? 0]
        } ?? NSNull()] as [String: Any])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

// MARK: - Live transcript (steps + actions)

let stepPattern = try! NSRegularExpression(pattern: #"(?m)^[ \t>*_]*[▰▱]{2,}\s*(\d+)\s*/\s*(\d+)\s*·\s*([^\n]+)"#)

extension Store {
    /// Jede Sekunde: Nur Dateien öffnen, die seit dem letzten Mal gewachsen sind.
    func pollTranscripts() {
        for i in agents.indices {
            guard let path = agents[i].transcript, agents[i].endedAt == nil || openId == agents[i].id else { continue }
            let id = agents[i].id
            var info = stat()
            guard stat(path, &info) == 0 else { continue }
            var tail = tails[id] ?? Tail()
            let size = UInt64(max(0, info.st_size))
            if tail.started && size == tail.offset { continue }
            guard let fh = FileHandle(forReadingAtPath: path) else { continue }
            defer { try? fh.close() }
            if !tail.started {  // beim ersten Mal nur die letzten 1,5 MB, ab einem Zeilenumbruch
                tail.started = true
                tail.offset = size > 1_500_000 ? size - 1_500_000 : 0
                tail.skipFirst = tail.offset > 0
            }
            if size < tail.offset { tail = Tail(offset: 0, rest: Data(), started: true, skipFirst: false) }
            guard size > tail.offset else { tails[id] = tail; continue }
            try? fh.seek(toOffset: tail.offset)
            let data = fh.readData(ofLength: Int(min(size - tail.offset, 4_000_000)))
            tail.offset += UInt64(data.count)
            var lines = (tail.rest + data).split(separator: 0x0a, omittingEmptySubsequences: false)
            tail.rest = Data(lines.removeLast())
            if tail.skipFirst, !lines.isEmpty { lines.removeFirst(); tail.skipFirst = false }
            tails[id] = tail
            var a = agents[i]
            var changed = false
            for line in lines where apply(Data(line), to: &a) { changed = true; a.seen = true }
            guard changed else { continue }
            if openId == id { objectWillChange.send() }  // die Live-Ansicht zeigt auch die Werkzeugaufrufe
            agents[i] = a
        }
    }

    private func apply(_ line: Data, to a: inout Agent) -> Bool {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
        // VS Code's tab title: auto ("ai-title") or renamed by you ("custom-title"); a skill name still wins
        for (kind, key, rank) in [("ai-title", "aiTitle", 1), ("custom-title", "customTitle", 2)] where row["type"] as? String == kind {
            guard let t = row[key] as? String, !t.isEmpty, rank >= a.titleRank, a.name != t || a.titleRank != rank else { return false }
            a.name = t
            a.titleRank = rank
            return true
        }
        guard let msg = row["message"] as? [String: Any] else { return false }
        // A new request from you clears a finished progress bar ("6/6 · Done"); an unfinished one stays
        // (a "go" or an answer mid-job carries on the same job).
        if row["type"] as? String == "user", isPrompt(row, msg["content"]), let s = a.step, s.n >= s.total {
            a.step = nil
            return true
        }
        guard let parts = msg["content"] as? [[String: Any]] else { return false }
        var changed = false
        for part in parts {
            switch part["type"] as? String {
            case "text":
                let text = part["text"] as? String ?? ""
                let ns = text as NSString
                // only Claude's own lines: user rows carry CLAUDE.md, whose example bar ends "6/6 · Done"
                if row["type"] as? String == "assistant",
                   let m = stepPattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).last {
                    let label = ns.substring(with: m.range(at: 3)).replacingOccurrences(of: "✅", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    a.step = Step(n: Int(ns.substring(with: m.range(at: 1))) ?? 0,
                                  total: Int(ns.substring(with: m.range(at: 2))) ?? 0, label: label)
                    changed = true
                }
            case "tool_use":
                let id = part["id"] as? String ?? UUID().uuidString
                useKeys[id] = toolKey(part["name"] as? String ?? "", part["input"])  // removed again by its result
                if useKeys.count > 400 { useKeys.removeAll() }
                actions[a.id, default: []].append(makeAction(id, part["name"] as? String ?? "tool", part["input"] as? [String: Any] ?? [:], cwd: a.cwd))
                if actions[a.id]!.count > 40 { actions[a.id]!.removeFirst(actions[a.id]!.count - 40) }
                changed = true
            case "tool_result":
                if let id = part["tool_use_id"] as? String, let key = useKeys.removeValue(forKey: id) {
                    let ids = a.asks.filter { $0.key == key }.map(\.id)
                    if !ids.isEmpty { settle(&a, ids); changed = true }
                }
                guard let id = part["tool_use_id"] as? String, let k = actions[a.id]?.lastIndex(where: { $0.id == id }) else { continue }
                actions[a.id]![k].result = clip(resultText(part["content"]), 20000)
                actions[a.id]![k].state = part["is_error"] as? Bool == true ? .failed : .done
                changed = true
            default:
                break
            }
        }
        return changed
    }
}

// MARK: - Planlimits

struct Window: Equatable { let percent: Double, reset: Date? }
struct Limits: Equatable {
    let five: Window?, week: Window?, at: Date
    /// Abgelaufen: Reset vorbei, oder ohne bekannte Reset-Zeit älter als das Fenster lang ist.
    var fiveOver: Bool { over(five, 5 * 3600) }
    var weekOver: Bool { over(week, 7 * 86400) }
    var stale: Bool { -at.timeIntervalSinceNow > 1800 }
    private func over(_ w: Window?, _ length: Double) -> Bool {
        guard let w else { return false }
        return (w.reset ?? at.addingTimeInterval(length)) <= Date()
    }
}

extension Store {
    /// limits.json schreibt unsere kleine Claude-Code-Erweiterung (limit-mod/) nach jeder Antwort. Ist der
    /// Verlauf der Claude-App neuer (undokumentiert, ohne Reset-Zeit), zählt der. Nie wird etwas geschätzt.
    func readLimits() {
        var best: Limits?
        if let d = try? Data(contentsOf: stateDir.appendingPathComponent("limits.json")),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let t = j["t"] as? Double, let list = j["rateLimits"] as? [[String: Any]] {
            func window(_ kind: String) -> Window? {
                guard let w = list.first(where: { $0["kind"] as? String == kind }), let p = w["percentUsed"] as? Double else { return nil }
                return Window(percent: p, reset: (w["resetsAt"] as? String).flatMap(isoDate))
            }
            best = Limits(five: window("five_hour"), week: window("seven_day"), at: Date(timeIntervalSince1970: t / 1000))
        }
        let history = testMode ? stateDir.appendingPathComponent("plan-usage-history.json")
            : homeDir.appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")
        if let d = try? Data(contentsOf: history), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let s = (j["samples"] as? [[String: Any]])?.last, let t = s["t"] as? Double, let u = s["u"] as? [String: Any] {
            let at = Date(timeIntervalSince1970: t / 1000)
            if at > best?.at ?? .distantPast {
                func window(_ key: String, _ old: Window?) -> Window? {
                    (u[key] as? Double).map { Window(percent: $0, reset: old?.reset.flatMap { $0 > at ? $0 : nil }) }
                }
                best = Limits(five: window("fh", best?.five), week: window("sd", best?.week), at: at)
            }
        }
        if let b = best, b.five != nil || b.week != nil, b != limits { limits = b }
        let age = limits.map { "\($0.stale) \($0.fiveOver) \($0.weekOver)" } ?? ""
        if age != limitsAge { limitsAge = age }
    }
}

func isoDate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.date(from: s)
}

func clock(_ d: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "de_DE")
    f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "EE HH:mm"
    return f.string(from: d)
}

struct LimitBars: View {
    let limits: Limits
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let w = limits.five { bar("5 Std", w, limits.fiveOver) }
            if let w = limits.week { bar("Woche", w, limits.weekOver) }
            if limits.stale {
                Text("Stand \(clock(limits.at))").font(.system(size: 9)).foregroundColor(.white.opacity(0.4))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .help("Verbrauch deines Claude-Plans, Stand \(clock(limits.at))")
    }

    func bar(_ name: String, _ w: Window, _ over: Bool) -> some View {
        let tint = w.percent >= 90 ? rgb(0xff6b6b) : w.percent >= 70 ? rgb(0xffa64d) : lime
        return HStack(spacing: 6) {
            Text(name).foregroundColor(.white.opacity(0.55)).frame(width: 34, alignment: .leading)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.1))
                if !over { Capsule().fill(tint).frame(width: max(3, 110 * min(1, w.percent / 100))) }
            }
            .frame(width: 110, height: 4)
            Text(over ? "–" : "\(Int(w.percent.rounded())) %").foregroundColor(.white.opacity(0.85)).frame(width: 34, alignment: .trailing)
            Text(over ? "zurückgesetzt" : w.reset.map { "bis " + clock($0) } ?? "").foregroundColor(.white.opacity(0.4)).lineLimit(1)
        }
        .font(.system(size: 9.5, weight: .medium)).monospacedDigit()
    }
}

// MARK: - Laufende Sitzungen finden

/// Lebt der Prozess, und ist es wirklich Claude? Nummern werden wiederverwendet.
func isClaude(_ pid: Int) -> Bool {
    guard pid > 0, kill(pid_t(pid), 0) == 0 else { return false }
    if testMode { return true }
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid_t(pid), &buf, UInt32(buf.count)) > 0 && String(cString: buf).lowercased().contains("claude")
}

extension Store {
    /// Claude Code legt je laufender Sitzung eine kleine Datei ab (nicht dokumentiert, deshalb nur Ergänzung zu
    /// den Hooks). So erscheinen offene Sitzungen sofort, und ein Abbruch mit Esc bleibt nicht als „arbeitet“ stehen.
    func discover() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) else { return }
        var newest: [String: [String: Any]] = [:]  // je App-Sitzung zählt nur der jüngste Stand
        for f in files where f.pathExtension == "json" {
            guard let d = try? Data(contentsOf: f), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let host = j["hostSessionId"] as? String, !host.isEmpty, let pid = j["pid"] as? Int, isClaude(pid) else { continue }
            func stamp(_ x: [String: Any]?) -> Double { x?["statusUpdatedAt"] as? Double ?? 0 }
            if newest[host] == nil || stamp(j) > stamp(newest[host]) { newest[host] = j }
        }
        for j in newest.values.sorted(by: { ($0["startedAt"] as? Double ?? 0) < ($1["startedAt"] as? Double ?? 0) }) {
            guard let sid = j["sessionId"] as? String, let pid = j["pid"] as? Int, pid > 0, kill(pid_t(pid), 0) == 0,
                  let host = j["hostSessionId"] as? String, !host.isEmpty, !dismissed.contains(pid) else { continue }
            let busy = j["status"] as? String == "busy"
            if let i = agents.firstIndex(where: { $0.id == sid }) {
                if agents[i].hostId.isEmpty { agents[i].hostId = host }
                let since = Date(timeIntervalSince1970: (j["statusUpdatedAt"] as? Double ?? 0) / 1000)
                if j["status"] as? String == "idle", agents[i].mood == .working || agents[i].mood == .needsYou, agents[i].asks.isEmpty,
                   since > agents[i].lastSeen, -since.timeIntervalSinceNow > 3 {
                    agents[i].mood = .idle
                    agents[i].detail = "wartet auf dich"
                }
            } else {
                agents.removeAll { $0.hostId == host && $0.asks.isEmpty && ($0.claudePid == pid || !isClaude($0.claudePid)) }  // dieselbe App-Sitzung nach /clear
                var a = Agent(id: sid, color: nextPaletteColor())
                a.hostId = host
                a.desktop = j["entrypoint"] as? String == "claude-desktop"
                a.claudePid = pid
                a.cwd = j["cwd"] as? String ?? ""
                a.name = a.cwd.isEmpty ? "Claude" : base(a.cwd)
                a.mood = busy ? .working : .idle
                a.detail = busy ? "arbeitet" : "wartet auf dich"
                a.seen = true
                let folder = String(a.cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
                let file = projectsDir.appendingPathComponent(folder).appendingPathComponent(sid + ".jsonl")
                if FileManager.default.fileExists(atPath: file.path) { a.transcript = file.path }
                agents.append(a)
            }
        }
        for i in agents.indices where !agents[i].hostId.isEmpty { readAppTitle(i) }
    }

    /// Der Name, den die Sitzung links in der Claude-App trägt. Höchstens einmal je Minute.
    private func readAppTitle(_ i: Int) {
        let host = agents[i].hostId
        if let last = titleChecked[host], -last.timeIntervalSinceNow < 60 { return }
        guard host.range(of: #"^local_[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil else { return }
        titleChecked[host] = Date()
        let fm = FileManager.default
        for account in (try? fm.contentsOfDirectory(at: appSessionsDir, includingPropertiesForKeys: nil)) ?? [] {
            for org in (try? fm.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                guard let d = try? Data(contentsOf: org.appendingPathComponent(host + ".json")),
                      let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                      let title = j["title"] as? String, !title.isEmpty else { continue }
                agents[i].name = title
                agents[i].named = true
                agents[i].titleRank = 4
                return
            }
        }
    }
}

/// A user row you typed (not a tool result, skill text, task notification or compaction summary).
func isPrompt(_ row: [String: Any], _ content: Any?) -> Bool {
    if row["isMeta"] as? Bool == true || row["isCompactSummary"] as? Bool == true { return false }
    var text = content as? String ?? ""
    if let parts = content as? [[String: Any]] {
        if parts.contains(where: { $0["type"] as? String == "tool_result" }) { return false }
        text = parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
    }
    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return !t.isEmpty && !t.hasPrefix("<")
}

func resultText(_ c: Any?) -> String {
    if let s = c as? String { return s }
    if let arr = c as? [[String: Any]] { return arr.compactMap { $0["text"] as? String }.joined(separator: "\n") }
    return ""
}

/// A path as short as it can go: relative to the session's folder, else with ~ for your home folder.
func rel(_ p: String, _ cwd: String = "") -> String {
    let home = homeDir.path + "/"
    let folder = cwd.hasSuffix("/") ? cwd : cwd + "/"
    if folder != "/", p.hasPrefix(folder) { return String(p.dropFirst(folder.count)) }
    return p.hasPrefix(home) ? "~/" + p.dropFirst(home.count) : p
}

/// Macht Zeichen sichtbar, die man nicht sieht oder die die Reihenfolge verdrehen.
func reveal(_ s: String) -> String {
    func hidden(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x09, 0x0a, 0x20: return false
        case 0x115f, 0x1160, 0x2800, 0x3164, 0xffa0, 0x034f, 0x180b...0x180f, 0xe0100...0xe01ef: return true
        default: break
        }
        switch u.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .privateUse, .unassigned: return true
        default: return false
        }
    }
    guard s.unicodeScalars.contains(where: hidden) else { return s }
    // Zusammengesetzte Emojis (Familie, Berufe) enthalten U+200D ganz regulär.
    func emoji(_ u: Unicode.Scalar) -> Bool { u.value > 0x2000 && (u.properties.isEmoji || u.value == 0xfe0f) }
    let all = Array(s.unicodeScalars)
    var out = String.UnicodeScalarView()
    for (i, u) in all.enumerated() {
        let joiner = u.value == 0x200d && i > 0 && i + 1 < all.count && emoji(all[i - 1]) && emoji(all[i + 1])
        if hidden(u), !joiner { out.append(contentsOf: String(format: "⟨U+%04X⟩", u.value).unicodeScalars) } else { out.append(u) }
    }
    return String(out)
}

/// Zerlegt Text in Zeilen. Was über die Grenze geht, fehlt nie stillschweigend, sondern steht als Warnung da.
func lines(_ s: String, _ kind: CodeLine.Kind, max: Int = 60) -> [CodeLine] {
    let all = s.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
    var out = all.prefix(max).map { l -> CodeLine in
        l.utf8.count > 4000 && l.count > 4000
            ? CodeLine(text: "\(l.prefix(4000)) ⚠ \(l.count - 4000) Zeichen nicht gezeigt", kind: kind, cut: true)
            : CodeLine(text: String(l), kind: kind)
    }
    if all.count > max { out.append(CodeLine(text: "⚠ \(all.count - max) weitere Zeilen nicht gezeigt", kind: .warn, cut: true)) }
    return out
}

/// Angaben neben dem Hauptinhalt, die man vor dem Erlauben kennen muss (z. B. replace_all, ohne Sandbox).
func extras(_ input: [String: Any], except known: Set<String>) -> [CodeLine] {
    input.keys.filter { !known.contains($0) }.sorted().map { k in
        let v = input[k]!
        if let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return CodeLine(text: "\(k): \(n.boolValue ? "ja" : "nein")", kind: n.boolValue ? .warn : .dim)
        }
        let text = v as? String ?? (v as? NSNumber)?.stringValue
            ?? String(decoding: (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed])) ?? Data(), as: UTF8.self)
        return CodeLine(text: "\(k): \(text)", kind: .warn)
    }
}

func changeStats(_ code: [CodeLine]) -> String {
    let add = code.filter { $0.kind == .add }.count, del = code.filter { $0.kind == .del }.count
    if add + del > 0 { return "+\(add) −\(del) Zeilen" }
    return "\(code.count) \(code.count == 1 ? "Zeile" : "Zeilen") · \(code.reduce(0) { $0 + $1.text.count }) Zeichen"
}

let cardMax = 5000  // Zeilen je Block auf einer Freigabe-Karte

func makeAction(_ id: String, _ tool: String, _ input: [String: Any], cwd: String = "", full: Bool = false) -> Action {
    let path = input["file_path"] as? String ?? ""
    switch tool {
    case "Read":
        return Action(id: id, tool: tool, title: base(path), path: rel(path, cwd), lead: [])
    case "Edit":
        let lead = lines(input["old_string"] as? String ?? "", .del, max: full ? cardMax : 30) + lines(input["new_string"] as? String ?? "", .add, max: full ? cardMax : 30)
        return Action(id: id, tool: tool, title: base(path), path: rel(path, cwd), lead: lead)
    case "MultiEdit":
        let edits = input["edits"] as? [[String: Any]] ?? []
        let lead = edits.prefix(full ? edits.count : 4).flatMap { (full ? extras($0, except: ["old_string", "new_string"]) : []) + lines($0["old_string"] as? String ?? "", .del, max: full ? cardMax : 12) + lines($0["new_string"] as? String ?? "", .add, max: full ? cardMax : 12) }
        return Action(id: id, tool: tool, title: base(path), path: rel(path, cwd), lead: lead)
    case "Write":
        return Action(id: id, tool: tool, title: base(path), path: rel(path, cwd), lead: lines(input["content"] as? String ?? "", .add, max: full ? cardMax : 60))
    case "Bash":
        return Action(id: id, tool: tool, title: clip(input["description"] as? String ?? "Befehl", 40),
                      path: input["description"] as? String ?? "",
                      lead: lines("$ " + (input["command"] as? String ?? ""), .cmd, max: 12))
    case "Grep", "Glob":
        return Action(id: id, tool: tool, title: clip(input["pattern"] as? String ?? "Suche", 40), path: rel(input["path"] as? String ?? "", cwd), lead: [])
    case "Skill":
        return Action(id: id, tool: tool, title: input["skill"] as? String ?? "skill", path: "Skill",
                      lead: lines(input["args"] as? String ?? "", .dim, max: 8))
    case "Agent", "Task":
        return Action(id: id, tool: tool, title: clip(input["description"] as? String ?? "Helfer", 40), path: "Helfer",
                      lead: lines(input["prompt"] as? String ?? "", .dim, max: 20))
    case "WebFetch", "WebSearch":
        return Action(id: id, tool: tool, title: tool == "WebFetch" ? "Seite laden" : "Websuche",
                      path: clip(input["url"] as? String ?? input["query"] as? String ?? "", 60), lead: [])
    default:
        let data = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        let short = tool.hasPrefix("mcp__") ? mcpName(tool) : tool
        return Action(id: id, tool: tool, title: short, path: tool.hasPrefix("mcp__") ? (tool.components(separatedBy: "__").dropFirst().first ?? "") : "",
                      lead: lines(String(decoding: data, as: UTF8.self), .dim, max: 20))
    }
}

func icon(_ tool: String) -> String {
    switch tool {
    case "Read": return "doc.text"
    case "Edit", "MultiEdit", "Write", "NotebookEdit": return "pencil"
    case "Bash": return "apple.terminal"
    case "Grep", "Glob": return "magnifyingglass"
    case "Skill": return "sparkles"
    case "Agent", "Task": return "person.2"
    case "WebFetch", "WebSearch": return "globe"
    default: return tool.contains("firecrawl") || tool.contains("chrome") ? "globe" : "wrench.and.screwdriver"
    }
}

// MARK: - Naming and descriptions

/// "Review · auth flow" when the prompt starts with a slash command (/review auth flow); nil otherwise.
/// A command name beats the chat's auto title, since it says what the session is for.
func skillName(_ prompt: String) -> String? {
    let p = firstLine(prompt)
    guard p.hasPrefix("/"), let m = p.range(of: #"^/([A-Za-z0-9][A-Za-z0-9:_-]*)"#, options: .regularExpression) else { return nil }
    let cmd = String(p[m].dropFirst()).split(separator: ":").last.map(String.init) ?? ""
    let label = cmd.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
    let rest = p[m.upperBound...].trimmingCharacters(in: .whitespaces)
    return rest.isEmpty ? label : "\(label) · " + clip(rest.split(separator: " ").prefix(4).joined(separator: " "), 24)
}

/// The first line you actually typed (skips injected blocks like <browser_instruction>…).
func firstLine(_ prompt: String) -> String {
    let lines = prompt.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    return lines.first(where: { !$0.isEmpty && !$0.hasPrefix("<") && !$0.hasPrefix("#") }) ?? (lines.first ?? prompt)
}

func nameFor(_ prompt: String) -> String {
    clip(firstLine(prompt).split(separator: " ").prefix(5).joined(separator: " "), 30)
}

/// mcp__github__create_issue → "github · create issue" (server, then the tool with spaces).
func mcpName(_ t: String) -> String {
    let parts = t.components(separatedBy: "__").dropFirst()
    guard let server = parts.first else { return t }
    let tool = parts.dropFirst().joined(separator: " ").replacingOccurrences(of: "_", with: " ")
    let srv = server.replacingOccurrences(of: "claude_ai_", with: "").replacingOccurrences(of: "_", with: " ")
    return tool.isEmpty ? srv : "\(srv) · \(tool)"
}

func clip(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n - 1)) + "…" : s }

func base(_ path: Any?) -> String { ((path as? String) ?? "").split(separator: "/").last.map(String.init) ?? "eine Datei" }

func toolName(_ e: [String: Any]) -> String {
    let t = e["tool_name"] as? String ?? "tool"
    if t.hasPrefix("mcp__") { return mcpName(t) }
    return t
}

/// Short status line for PreToolUse.
func describe(_ e: [String: Any]) -> String {
    let input = e["tool_input"] as? [String: Any] ?? [:]
    switch e["tool_name"] as? String ?? "" {
    case "Bash": return clip((input["description"] as? String) ?? (input["command"] as? String) ?? "führt einen Befehl aus", 60)
    case "Edit", "Write", "MultiEdit", "NotebookEdit": return "bearbeitet \(base(input["file_path"]))"
    case "Read": return "liest \(base(input["file_path"]))"
    case "Grep", "Glob": return "durchsucht Dateien"
    case "Skill": return "nutzt Skill \(input["skill"] as? String ?? "")"
    case "Agent", "Task": return "Helfer: " + clip(input["description"] as? String ?? "arbeitet", 40)
    case "WebFetch", "WebSearch": return "ist im Web"
    default:
        let t = e["tool_name"] as? String ?? ""
        if t.contains("firecrawl") || t.contains("chrome") { return "ist im Web" }
        return "nutzt \(toolName(e))"
    }
}

/// Title line of the permission card.
func askText(_ e: [String: Any]) -> String {
    let input = e["tool_input"] as? [String: Any] ?? [:]
    let tool = e["tool_name"] as? String ?? "tool"
    switch tool {
    case "Bash": return clip(input["description"] as? String ?? "Befehl ausführen", 120)
    case "Edit", "Write", "MultiEdit", "NotebookEdit", "Read":
        let path = rel(input["file_path"] as? String ?? input["notebook_path"] as? String ?? "", e["cwd"] as? String ?? "")
        return "\(tool) · \(clip(path, 200))"
    case "WebFetch": return "Seite laden · " + clip(input["url"] as? String ?? "", 200)
    default: return toolName(e)
    }
}

/// Everything the card shows under the title: the whole command, the edit as a red/green diff, or the input.
func askCode(_ e: [String: Any]) -> [CodeLine] {
    var odd = false
    let input = e["tool_input"] as? [String: Any] ?? [:]
    func crlf(_ v: Any) -> Bool {
        if let s = v as? String { return s.contains("\r\n") }
        if let l = v as? [Any] { return l.contains(where: crlf) }
        return (v as? [String: Any])?.values.contains(where: crlf) ?? false
    }
    let windows = crlf(input)
    var code = rawAskCode(e).map { l -> CodeLine in
        let shown = reveal(l.text)
        if shown != l.text { odd = true }
        return CodeLine(text: shown, kind: l.kind, cut: l.cut)
    }
    if windows { code.insert(CodeLine(text: "Windows-Zeilenenden (CRLF)", kind: .dim), at: 0) }
    if odd { code.insert(CodeLine(text: "⚠ Enthält unsichtbare Zeichen, unten als ⟨U+…⟩ gezeigt", kind: .warn), at: 0) }
    return code
}

private func rawAskCode(_ e: [String: Any]) -> [CodeLine] {
    let input = e["tool_input"] as? [String: Any] ?? [:]
    let tool = e["tool_name"] as? String ?? "tool"
    // Titel sind gekürzt, deshalb steht das Ziel hier noch einmal ganz.
    func target(_ key: String) -> [CodeLine] { [CodeLine(text: input[key] as? String ?? "(kein Ziel angegeben)", kind: .cmd)] }
    switch tool {
    case "Bash":
        return extras(input, except: ["command", "description"]) + lines("$ " + (input["command"] as? String ?? ""), .cmd, max: cardMax)
    case "Edit", "MultiEdit", "Write":
        return target("file_path") + extras(input, except: ["file_path", "old_string", "new_string", "content", "edits"])
            + makeAction("", tool, input, cwd: e["cwd"] as? String ?? "", full: true).lead
    case "NotebookEdit":
        return target("notebook_path") + extras(input, except: ["notebook_path", "new_source"]) + lines(input["new_source"] as? String ?? "", .add, max: cardMax)
    case "Read": return target("file_path") + extras(input, except: ["file_path"])
    case "WebFetch": return target("url") + extras(input, except: ["url", "prompt"]) + lines(input["prompt"] as? String ?? "", .dim, max: cardMax)
    default:
        let data = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .prettyPrinted])) ?? Data()
        return lines(String(decoding: data, as: UTF8.self), .dim, max: cardMax)
    }
}

// MARK: - Local server (127.0.0.1 only, bearer token)

final class Server {
    let store: Store
    let token = UUID().uuidString
    var listener: NWListener!

    init(store: Store) { self.store = store }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            self?.read(c, Data())
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let self, let port = self.listener.port?.rawValue { self.writeServerFile(Int(port)) }
        }
        listener.start(queue: .main)
    }

    private func writeServerFile(_ port: Int) {
        // The folder and the token file are only ever readable by you: the file is created 0600 from the start
        // (in a temp file, then moved into place), never written first and locked down after.
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        chmod(stateDir.path, 0o700)
        let json = "{\"port\":\(port),\"token\":\"\(token)\",\"pid\":\(getpid())}"
        let tmp = stateDir.appendingPathComponent(".server.json.tmp")
        unlink(tmp.path)
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return }
        _ = json.withCString { write(fd, $0, strlen($0)) }
        close(fd)
        rename(tmp.path, serverFile.path)
    }

    private func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = soFar
            if let data { buf.append(data) }
            if let (head, body) = Server.parse(buf) { self.respond(c, head, body); return }
            if done || err != nil || buf.count > 4_000_000 { c.cancel(); return }
            self.read(c, buf)
        }
    }

    static func parse(_ buf: Data) -> (String, Data)? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buf[buf.startIndex..<end.lowerBound], as: UTF8.self)
        var length = 0
        for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
            length = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
        }
        let body = buf[end.upperBound...]
        return body.count >= length ? (head, Data(body.prefix(length))) : nil
    }

    private func respond(_ c: NWConnection, _ head: String, _ body: Data) {
        let lower = head.lowercased()
        if testMode, lower.hasPrefix("post /test/"), lower.contains("authorization: bearer \(token.lowercased())") {
            Server.reply(c, store.testCommand(lower.hasPrefix("post /test/answer ") ? "answer" : lower.hasPrefix("post /test/open ") ? "open"
                : lower.hasPrefix("post /test/punkte ") ? "punkte" : lower.hasPrefix("post /test/mini ") ? "mini" : "state",
                                              (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]))
            return
        }
        guard lower.hasPrefix("post /event "), lower.contains("authorization: bearer \(token.lowercased())"),
              let e = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { Server.reply(c, "{}", status: "403 Forbidden"); return }
        guard let askId = store.handle(e, conn: c) else { Server.reply(c, "{}"); return }
        // Held open for your click. If the hook goes away first (answered in VS Code / timeout), forget it.
        c.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, done, err in
            if done || err != nil { self?.store.dropAsk(askId) }
        }
    }

    static func reply(_ c: NWConnection, _ body: String, status: String = "200 OK") {
        let text = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        c.send(content: Data(text.utf8), completion: .contentProcessed { _ in c.cancel() })
    }
}

// MARK: - The blob

struct Pose { var lift = 0.0, sx = 1.0, sy = 1.0, rot = 0.0, look = 0.0 }

let burst = 1.0  // so lange bewegt sich die Figur, danach steht sie still und kostet nichts

/// t: Sekunden seit Beginn der Bewegung; ab `burst` Ruhehaltung.
func pose(_ mood: Mood, _ t: Double) -> Pose {
    guard t < burst, mood == .working || mood == .needsYou else { return Pose() }
    let hops = mood == .working ? 2.0 : 3.0
    let ph = (t / burst * hops).truncatingRemainder(dividingBy: 1)
    let ground = max(0, 1 - min(ph, 1 - ph) * 7)
    var p = Pose()
    p.lift = sin(ph * .pi) * (mood == .working ? 8 : 11)
    p.sx = 1 + 0.16 * ground
    p.sy = 1 - 0.16 * ground + 0.05 * (1 - ground)
    if mood == .needsYou { p.rot = sin(t * 9) * 7 * (1 - t / burst) }
    return p
}

// Cursor bots: each agent is a terminal block cursor with pixel eyes and two little legs.
// Working = steps and types (code glyphs drift out), needs you = jumps with a lime outline + "?",
// plan ready = "!" badge, idle = classic cursor blink, done = hollow outline, "– –" eyes, z.
let ink = rgb(0x0b0b0b)
let glyphs = [">_", "{}", "01", "</>", "$", "=>", "fn", "[]"]

// Ein Canvas je Figur statt vieler SwiftUI-Formen.
/// false while the panel can't be seen (covered, screen off): bots stop animating, so no CPU is spent.
let punkte = Punkte(einstellung: stateDir.appendingPathComponent("einstellungen.json"),
                    ablage: stateDir.appendingPathComponent("punkte.json"))
final class Visibility: ObservableObject { @Published var on = true }
let visibility = Visibility()
struct Blob: View {
    let mood: Mood
    let color: Color
    let seed: Double
    var size: CGFloat = 52
    var kick = 0
    @ObservedObject private var vis = visibility
    @State private var start: Date?  // läuft gerade eine Bewegung? nil = Stillstand, ohne Zeitgeber
    @State private var runs = 0

    var body: some View {
        Group {
            if let start, vis.on {
                TimelineView(.periodic(from: start, by: 1.0 / 12)) { tl in figure(tl.date.timeIntervalSince(start)) }
            } else {
                figure(burst)
            }
        }
        .onAppear { if mood == .needsYou { runs += 1 } }
        .onChange(of: kick) { _ in runs += 1 }
        .onChange(of: mood) { _ in runs += 1 }
        .task(id: runs) {
            guard runs > 0 else { return }
            // Wartet die Sitzung auf eine Antwort, wiederholt sich die Bewegung alle 8 s, höchstens 10 Minuten lang.
            for _ in 0..<(mood == .needsYou ? 75 : 1) {
                start = Date()
                try? await Task.sleep(nanoseconds: UInt64((burst + 0.05) * 1e9))
                if Task.isCancelled { return }
                start = nil
                if mood != .needsYou { return }
                try? await Task.sleep(nanoseconds: 7_000_000_000)
                if Task.isCancelled { return }
            }
        }
        .frame(width: 52, height: 52)
        .scaleEffect(size / 52)
        .frame(width: size, height: size)
        .opacity(mood == .done ? 0.55 : mood == .idle ? 0.7 : 1)
    }

    // größer als das Feld von 52×52, damit Hüpfer, „?“ und „z“ nicht abgeschnitten werden
    func figure(_ t: Double) -> some View {
        Canvas { ctx, _ in ctx.translateBy(x: 10, y: 14); draw(&ctx, t, pose(mood, t)) }.frame(width: 72, height: 80)
    }

    func draw(_ ctx: inout GraphicsContext, _ t: Double, _ p: Pose) {
        let alert = mood == .needsYou
        let moving = t < burst
        let hollow = mood == .done
        let step = mood == .working && moving ? sin(t * 10) : 0
        func rr(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> Path {
            Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r, style: .continuous)
        }
        // shadow on the ground
        let sw = 24 * (1 - p.lift / 40)
        ctx.fill(Path(ellipseIn: CGRect(x: 26 - sw / 2, y: 47.25, width: sw, height: 3.5)), with: .color(.black.opacity(0.3)))
        if mood == .working {  // typed characters drifting up-right and fading
            for k in 0..<2 {
                let ph = ((moving ? t * 0.9 : 0.2) + Double(k) * 0.4).truncatingRemainder(dividingBy: 1)
                let g = glyphs[(Int(seed * 7) + kick + k) % glyphs.count]
                ctx.draw(Text(g).font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(lime.opacity(0.9 * (1 - ph))),
                         at: CGPoint(x: 43 + ph * 6, y: 24 - ph * 16))
            }
        }
        // the bot: offset (hop), then rotate + squash around its bottom edge
        var b = ctx
        b.translateBy(x: 0, y: -1 - p.lift)
        b.translateBy(x: 26, y: 45)
        b.rotate(by: .degrees(p.rot * 0.6))
        b.scaleBy(x: p.sx, y: p.sy)
        b.translateBy(x: -26, y: -45)
        // legs
        b.fill(rr(19, 41 + (step > 0 ? -1.5 : 0), 3, 6, 1.5), with: .color(color))
        b.fill(rr(30, 41 + (step < 0 ? -1.5 : 0), 3, 6, 1.5), with: .color(color))
        // the cursor block
        let block = rr(13, 10, 26, 32, 3.5)
        if hollow { b.stroke(block, with: .color(color), lineWidth: 2.2) } else { b.fill(block, with: .color(color)) }
        if alert { b.stroke(rr(10, 7, 32, 38, 5), with: .color(lime.opacity(moving ? 0.6 + 0.4 * sin(t * 8) : 1)), lineWidth: 2) }
        // eyes
        let blink = moving && t > 0.45 && t < 0.6
        let ew: CGFloat, eh: CGFloat
        switch mood {
        case .done: (ew, eh) = (5.5, 1.8)  // asleep – –
        case .needsYou: (ew, eh) = (5, blink ? 1 : 6.5)  // wide
        default: (ew, eh) = (4, blink ? 1 : 5)
        }
        let eye = Color(white: hollow ? 1 : 0.043).opacity(hollow ? 0.75 : 1)
        for side in [-1.0, 1.0] {
            let cx = 26 + p.look + side * (ew / 2 + 3)
            b.fill(rr(cx - ew / 2, 22 - eh / 2, ew, eh, mood == .done ? 0 : 1), with: .color(eye))
        }
        // underscore "prompt" line at the bottom of the block while working
        if mood == .working {
            b.fill(Path(CGRect(x: 18.5, y: 34, width: 9, height: 2)), with: .color(ink.opacity(0.85)))
        }
        if mood == .done {
            let z = 0.3
            ctx.draw(Text("z").font(.system(size: 9 + z * 4, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.7 * (1 - z))),
                     at: CGPoint(x: 43 + z * 5, y: 14 - z * 10))
        }
        if alert {
            let y = 9 - p.lift
            ctx.fill(rr(36.5, y - 7.5, 15, 15, 3), with: .color(lime))
            ctx.draw(Text("?").font(.system(size: 11, weight: .heavy, design: .monospaced)).foregroundColor(.black), at: CGPoint(x: 44, y: y))
        }
    }
}

// MARK: - Panel content

struct DragHandle: NSViewRepresentable {
    final class V: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> NSView { V() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct Pill: View {
    let title: String
    var filled = false
    var wraps = false  // Dauerregeln stehen immer ganz da
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(wraps ? nil : 1).truncationMode(.middle)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .foregroundColor(filled ? .black : .white)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 11).fill(filled ? lime : Color.white.opacity(0.12)))
        }
        .buttonStyle(.plain)
    }
}

struct Row: View {
    let a: Agent
    @ObservedObject var store: Store
    @State private var armed = false  // × clicked once; a second click within 3 s closes

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Blob(mood: a.mood, color: a.color, seed: a.seed, kick: a.kick)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(a.name).font(.system(size: 12, weight: .semibold)).foregroundColor(.white).lineLimit(1)
                        if a.helpers > 0 {
                            Text("+\(a.helpers)").font(.system(size: 9, weight: .bold)).foregroundColor(.black)
                                .padding(.horizontal, 4).padding(.vertical, 1).background(Capsule().fill(a.color))
                        }
                    }
                    Text(a.detail).font(.system(size: 11)).foregroundColor(.white.opacity(0.6)).lineLimit(2)
                    if let s = a.step { StepBar(step: s, color: a.color).padding(.top, 3) }
                }
                Spacer(minLength: 0)
                VStack(spacing: 2) {
                    IconButton(symbol: "arrow.up.forward.app") { store.focus(a) }.help("Zu dieser Sitzung in \(a.appName) springen")
                    if armed {
                        Button { armed = false; store.close(a) } label: {
                            Text("Entfernen").font(.system(size: 9.5, weight: .bold)).foregroundColor(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(rgb(0xe5484d)))
                        }
                        .buttonStyle(.plain).help(a.otherApp || a.desktop ? "Nochmal klicken: aus der Liste nehmen" : "Nochmal klicken: Sitzung in VS Code schließen")
                    } else {
                        IconButton(symbol: "xmark") {
                            armed = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { armed = false }
                        }
                        .help(a.endedAt == nil ? "Aus der Liste nehmen (fragt einmal nach)" : "Aus der Liste nehmen")
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { store.pickedAction = nil; store.openId = a.id }
            .help("Klicken, um live zuzusehen")
            if let ask = a.asks.first, !ask.questions.isEmpty {
                QuestionCard(ask: ask, store: store, more: a.asks.count - 1, appName: a.appName) { store.answer(ask.id, nil); store.focus(a) }
                    .id(ask.id)
            } else if let ask = a.asks.first {
                AskBody(ask: ask, more: a.asks.count - 1) { store.openId = a.id }.id(ask.id)
                Group {
                HStack(spacing: 6) {
                    Pill(title: "Erlauben", filled: true) { store.answer(ask.id, "allow") }
                    Pill(title: "Ablehnen") { store.answer(ask.id, "deny") }
                    Pill(title: "In " + a.appName) { store.answer(ask.id, nil); store.focus(a) }
                }
                ForEach(Array(ask.suggestions.enumerated()), id: \.offset) { _, s in
                    Pill(title: suggestionLabel(s), wraps: true) { store.answer(ask.id, "allow", always: s) }
                        .help("Erlauben und dafür nicht mehr fragen")
                }
                }
                .disabled(store.locked).opacity(store.locked ? 0.45 : 1)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 11).fill(Color.white.opacity(a.mood == .needsYou ? 0.08 : 0.04)))
    }
}

/// AskUserQuestion in the widget: tap options (several when multi-select), then Send.
struct QuestionCard: View {
    let ask: Ask
    @ObservedObject var store: Store
    let more: Int
    var appName = "VS Code"
    let inVSCode: () -> Void
    @State private var picked: [Int: [String]] = [:]
    @State private var page = 0  // one question at a time; tabs + Back to move around

    var ready: Bool { ask.questions.allSatisfy { !(picked[$0.id] ?? []).isEmpty } }
    var q: Question { ask.questions[min(page, ask.questions.count - 1)] }
    var last: Bool { page >= ask.questions.count - 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if ask.questions.count > 1 {  // tabs: lime = answered, outlined = this one
                HStack(spacing: 4) {
                    ForEach(ask.questions) { x in
                        let done = !(picked[x.id] ?? []).isEmpty
                        Button { page = x.id } label: {
                            Text(x.header.isEmpty ? "Frage \(x.id + 1)" : x.header.uppercased())
                                .font(.system(size: 8.5, weight: .heavy)).lineLimit(1)
                                .foregroundColor(done ? .black : .white.opacity(x.id == page ? 1 : 0.55))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(Capsule().fill(done ? lime : Color.white.opacity(x.id == page ? 0.18 : 0.07)))
                                .overlay(Capsule().stroke(x.id == page ? lime : .clear, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                    Text("\(page + 1) von \(ask.questions.count)").font(.system(size: 9)).foregroundColor(.white.opacity(0.45))
                }
            } else if !q.header.isEmpty {
                Text(q.header.uppercased()).font(.system(size: 8.5, weight: .heavy)).foregroundColor(.black)
                    .padding(.horizontal, 5).padding(.vertical, 1.5).background(Capsule().fill(lime))
            }
            Text(q.text).font(.system(size: 11, weight: .semibold)).foregroundColor(.white)
                .fixedSize(horizontal: false, vertical: true)
            if q.multi { Text("mehrere möglich").font(.system(size: 9)).foregroundColor(.white.opacity(0.45)) }
            ForEach(Array(q.options.enumerated()), id: \.offset) { _, o in option(q, o.label, o.desc) }
            HStack(spacing: 6) {
                if page > 0 { Pill(title: "‹ Zurück") { page -= 1 } }
                if last {
                    Pill(title: "Senden", filled: ready) {
                        guard ready else {  // jump to the first unanswered question
                            if let x = ask.questions.first(where: { (picked[$0.id] ?? []).isEmpty }) { page = x.id }
                            return
                        }
                        var answers: [String: String] = [:]
                        for x in ask.questions { answers[x.text] = (picked[x.id] ?? []).joined(separator: ", ") }
                        store.answer(ask.id, answers: answers)
                    }
                    .disabled(store.locked).opacity(ready && !store.locked ? 1 : 0.5)
                } else {
                    Pill(title: "Weiter ›", filled: !(picked[q.id] ?? []).isEmpty) { page += 1 }
                }
                Pill(title: "In \(appName) tippen", action: inVSCode)
                if more > 0 { Text("+\(more) weitere").font(.system(size: 10)).foregroundColor(.white.opacity(0.5)) }
            }
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.07)))
        .animation(.easeOut(duration: 0.15), value: page)
    }

    func option(_ q: Question, _ label: String, _ desc: String) -> some View {
        let on = (picked[q.id] ?? []).contains(label)
        return Button {
            var cur = picked[q.id] ?? []
            if q.multi { if on { cur.removeAll { $0 == label } } else { cur.append(label) } } else { cur = [label] }
            picked[q.id] = cur
            if !q.multi && !last {  // single choice: move on by itself after a beat
                let at = q.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { if page == at { page += 1 } }
            }
        } label: {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: on ? (q.multi ? "checkmark.square.fill" : "largecircle.fill.circle") : (q.multi ? "square" : "circle"))
                    .font(.system(size: 11)).foregroundColor(on ? lime : .white.opacity(0.4)).padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.system(size: 11, weight: .medium)).foregroundColor(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    if !desc.isEmpty {
                        Text(desc).font(.system(size: 9.5)).foregroundColor(.white.opacity(0.5)).lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(on ? lime.opacity(0.12) : Color.white.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(on ? lime.opacity(0.7) : .clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Permission card body: the title, then the whole command / diff, scrolling once it gets long.
struct AskBody: View {
    let ask: Ask
    let more: Int
    let showAll: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(ask.text).font(.system(size: 10.5, weight: .semibold)).foregroundColor(.white.opacity(0.9)).lineLimit(2)
            if more > 0 { Text("danach noch \(more) weitere").font(.system(size: 9.5)).foregroundColor(.white.opacity(0.5)) }
            if !ask.code.isEmpty {
                HStack {
                    Text(ask.stats).font(.system(size: 9.5, weight: .medium)).foregroundColor(.white.opacity(0.5))
                    Spacer()
                    Button("Groß ansehen", action: showAll).buttonStyle(.plain).font(.system(size: 9.5, weight: .semibold)).foregroundColor(lime)
                }
                if ask.cut {
                    Text("⚠ Nicht alles passt hier hinein. Prüf den Rest in Claude, bevor du erlaubst.")
                        .font(.system(size: 10, weight: .semibold)).foregroundColor(rgb(0xffa64d)).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView(.vertical, showsIndicators: height >= maxHeight) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(ask.code.enumerated()), id: \.offset) { _, l in codeLine(l) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: height)
                if fullHeight > maxHeight {
                    Text("↓ Hier geht es weiter: scrollen oder groß ansehen").font(.system(size: 10, weight: .semibold))
                        .foregroundColor(rgb(0xffa64d))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(7).background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.07)))
    }

    let maxHeight: CGFloat = 240
    /// Gemessen statt geschätzt: SwiftUI bricht an Wörtern um. Etwas schmaler gerechnet, also eher zu hoch.
    var fullHeight: CGFloat {
        let font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        var h: CGFloat = 4
        for l in ask.code {
            let box = ("+ " + l.text as NSString).boundingRect(with: NSSize(width: 248, height: 100_000),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
            h += ceil(box.height) + 2
            if h > maxHeight { return h }
        }
        return h
    }
    var height: CGFloat { min(maxHeight, fullHeight) }

    func codeLine(_ l: CodeLine) -> some View {
        let color: Color = l.kind == .add ? rgb(0x8ee59b) : l.kind == .del ? rgb(0xff8a8a) : l.kind == .warn ? rgb(0xffa64d) : l.kind == .dim ? .white.opacity(0.6) : .white.opacity(0.9)
        let bg: Color = l.kind == .add ? rgb(0x2ea043).opacity(0.15) : l.kind == .del ? rgb(0xf85149).opacity(0.15) : .clear
        let mark = l.kind == .add ? "+ " : l.kind == .del ? "- " : ""
        return Text(mark + (l.text.isEmpty ? " " : l.text)).font(.system(size: 10.5, design: .monospaced)).foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).background(bg)
    }
}

struct StepBar: View {
    let step: Step
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text("\(step.n)/\(step.total)").font(.system(size: 10, weight: .bold, design: .rounded)).foregroundColor(lime)
                Text(step.label).font(.system(size: 10)).foregroundColor(.white.opacity(0.7)).lineLimit(1)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule().fill(lime).frame(width: max(4, g.size.width * step.fraction))
                }
            }
            .frame(height: 4)
            .animation(.easeOut(duration: 0.4), value: step.fraction)
        }
    }
}

/// Spinner / tick / cross in front of each action.
struct StateIcon: View {
    let state: ActState
    var body: some View {
        switch state {
        case .running:
            Image(systemName: "circle.dotted").font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundColor(.white.opacity(0.35))
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundColor(rgb(0xff6b6b))
        }
    }
}

/// The big live view: blob + step + recent actions on the left, the picked action's code on the right.
struct Detail: View {
    let a: Agent
    @ObservedObject var store: Store

    var acts: [Action] { store.actions[a.id] ?? [] }
    var shown: Action? {
        if let id = store.pickedAction, let x = acts.first(where: { $0.id == id }) { return x }
        return acts.last
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ScrollView(.vertical, showsIndicators: true) { left.frame(width: 178, alignment: .topLeading) }
                .frame(width: 184, height: 340)
                .id(a.asks.first?.id ?? a.id)
            CodePane(action: shown, ask: a.asks.first.flatMap { $0.questions.isEmpty ? $0 : nil })
        }
        .padding(10)
        .frame(width: 660, height: 360, alignment: .top)
        .clipped()
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.04)))
    }

    var left: some View {
        VStack(alignment: .leading, spacing: 6) {
            Blob(mood: a.mood, color: a.color, seed: a.seed, size: 76, kick: a.kick).padding(.leading, -4)
            Text(a.name).font(.system(size: 14, weight: .bold)).foregroundColor(.white).lineLimit(2)
            Text(a.detail).font(.system(size: 11)).foregroundColor(.white.opacity(0.55)).lineLimit(2)
            if let s = a.step { StepBar(step: s, color: a.color) }
            if let ask = a.asks.first, !ask.questions.isEmpty {
                Pill(title: "Frage beantworten", filled: true) { store.openId = nil }
            } else if let ask = a.asks.first {
                Text(ask.text).font(.system(size: 9.5, design: .monospaced)).foregroundColor(.white.opacity(0.85)).lineLimit(3)
                Text("Rechts steht alles, auch weiter unten").font(.system(size: 9)).foregroundColor(.white.opacity(0.5))
                Group {
                HStack(spacing: 4) {
                    Pill(title: "Erlauben", filled: true) { store.answer(ask.id, "allow") }
                    Pill(title: "Ablehnen") { store.answer(ask.id, "deny") }
                }
                ForEach(Array(ask.suggestions.enumerated()), id: \.offset) { _, s in
                    Pill(title: suggestionLabel(s), wraps: true) { store.answer(ask.id, "allow", always: s) }
                }
                }
                .disabled(store.locked).opacity(store.locked ? 0.45 : 1)
            }
            Divider().background(Color.white.opacity(0.1)).padding(.vertical, 2)
            ForEach(acts.suffix(6).reversed()) { act in
                Button { store.pickedAction = act.id } label: {
                    HStack(spacing: 7) {
                        StateIcon(state: act.state)
                        Image(systemName: icon(act.tool)).font(.system(size: 10)).foregroundColor(.white.opacity(0.5)).frame(width: 12)
                        Text(act.title).font(.system(size: 11.5, weight: act.id == shown?.id ? .semibold : .regular))
                            .foregroundColor(.white.opacity(act.id == shown?.id ? 1 : act.state == .running ? 0.9 : 0.5)).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
    }
}

struct CodePane: View {
    let action: Action?
    var ask: Ask?  // offene Freigabe: dann steht hier vollständig, worum es geht

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let ask {
                    Text("Freigabe · \(ask.text)").font(.system(size: 11.5, weight: .semibold)).foregroundColor(lime).lineLimit(2)
                    Spacer()
                    Text(ask.stats).font(.system(size: 10)).foregroundColor(.white.opacity(0.5))
                } else if let a = action {
                    HStack(spacing: 5) {
                        Image(systemName: icon(a.tool)).font(.system(size: 10)).foregroundColor(lime)
                        Text(a.tool == "Bash" ? "Terminal" : a.title).font(.system(size: 11.5, design: .monospaced)).foregroundColor(.white.opacity(0.9)).lineLimit(1)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.07)))
                    Spacer()
                    Text(a.path).font(.system(size: 10, design: .monospaced)).foregroundColor(.white.opacity(0.35)).lineLimit(1).truncationMode(.head)
                } else {
                    Text("Wartet auf den ersten Schritt…").font(.system(size: 11)).foregroundColor(.white.opacity(0.4))
                    Spacer()
                }
            }
            .padding(8)
            ScrollViewReader { proxy in
                ScrollView([.vertical], showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array((ask?.code ?? content(action)).enumerated()), id: \.offset) { i, line in
                            row(i, line)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 8).padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: action?.result.count ?? 0) { _ in
                    if action?.tool == "Bash" { proxy.scrollTo("end", anchor: .bottom) }
                }
            }
        }
        .id(ask?.id ?? "live")
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.45)))
    }

    /// What to show: the call (diff / command) then the result.
    func content(_ a: Action?) -> [CodeLine] {
        guard let a else { return [] }
        var out = a.lead
        let result = a.result.replacingOccurrences(of: "→", with: "  ")
        switch a.tool {
        case "Edit", "MultiEdit", "Write":
            if a.state == .failed { out += lines(result, .del, max: 10) }
        case "Bash":
            let all = result.split(separator: "\n", omittingEmptySubsequences: false)
            out += all.suffix(80).map { CodeLine(text: String($0), kind: a.state == .failed ? .del : .plain) }
            if a.state == .running { out.append(CodeLine(text: "…", kind: .dim)) }
        default:
            out += lines(result, .plain, max: 120)
        }
        return out
    }

    func row(_ i: Int, _ line: CodeLine) -> some View {
        let color: Color = {
            switch line.kind {
            case .add: return rgb(0x8ee59b)
            case .del: return rgb(0xff8a8a)
            case .cmd: return lime
            case .dim: return .white.opacity(ask == nil ? 0.45 : 0.75)
            case .warn: return rgb(0xffa64d)
            case .plain: return .white.opacity(0.85)
            }
        }()
        let bg: Color = line.kind == .add ? rgb(0x2ea043).opacity(0.15) : line.kind == .del ? rgb(0xf85149).opacity(0.15) : .clear
        let mark = line.kind == .add ? "+ " : line.kind == .del ? "- " : ""
        return Text(mark + (line.text.isEmpty ? " " : ask != nil ? line.text : clip(line.text, line.kind == .cmd ? 600 : 220)))
            .font(.system(size: 11, design: .monospaced)).foregroundColor(color)
            .lineLimit(ask != nil ? nil : line.kind == .cmd ? 6 : 1).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4).background(bg)
    }
}

struct IconButton: View {
    let symbol: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundColor(.white.opacity(0.6))
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.plain)
    }
}

struct RowsKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Streifen am Bildschirmrand: ein Punkt je Sitzung. Wartet eine auf Antwort, wird er hell und zeigt die Anzahl.
struct MiniLeiste: View {
    @ObservedObject var store: Store
    var body: some View {
        let wartet = store.needsYouCount
        Button { store.mini = false } label: {
            VStack(spacing: 5) {
                if wartet > 0 { Text("\(wartet)").font(.system(size: 11, weight: .heavy)).foregroundColor(.black) }
                ForEach(store.shown.prefix(8)) { a in
                    Circle().fill(wartet > 0 ? Color.black.opacity(a.mood == .needsYou ? 0.9 : 0.3) : a.color.opacity(a.mood == .working ? 1 : 0.45))
                        .frame(width: 5, height: 5)
                }
            }
            .frame(width: wartet > 0 ? 20 : 11).frame(minHeight: 44).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(wartet > 0 ? lime : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(wartet > 0 ? "\(wartet) × wartet Claude auf dich. Klicken zum Öffnen" : "Agent Huddle öffnen")
    }
}

struct Root: View {
    @State private var rowsHeight: CGFloat = 0
    @ObservedObject var store: Store
    @ObservedObject var offene = punkte

    var body: some View {
        Group {
            if store.mini { MiniLeiste(store: store) } else if store.collapsed { collapsed } else { expanded }
        }
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.05).opacity(0.94)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.1), lineWidth: 1))
        .fixedSize()
    }

    var header: some View {
        HStack(spacing: 6) {
            if open != nil {
                IconButton(symbol: "chevron.left") { store.openId = nil }.help("Zurück zu allen Sitzungen")
                ForEach(store.shown) { a in  // switch agents without going back
                    Blob(mood: a.mood, color: a.color, seed: a.seed, size: 24, kick: a.kick)
                        .opacity(a.id == store.openId ? 1 : 0.55)
                        .onTapGesture { store.pickedAction = nil; store.openId = a.id }
                }
            } else if offene.offen {
                IconButton(symbol: "chevron.left") { zurSitzungsliste() }.help("Zurück zu allen Sitzungen")
                Text("Offene Punkte").font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(0.85))
                if store.needsYouCount > 0 {
                    Pill(title: store.needsYouCount == 1 ? "1 Sitzung wartet auf dich" : "\(store.needsYouCount) Sitzungen warten auf dich", filled: true) { zurSitzungsliste() }
                }
            } else {
                Circle().fill(lime).frame(width: 6, height: 6)
                Text("Agent Huddle").font(.system(size: 11, weight: .semibold)).foregroundColor(.white.opacity(0.85))
                if !store.shown.isEmpty {
                    Text("\(store.shown.count)").font(.system(size: 10, weight: .medium)).foregroundColor(.white.opacity(0.45))
                }
            }
            Spacer()
            if let a = open { IconButton(symbol: "arrow.up.forward.app") { store.focus(a) }.help("Zu dieser Sitzung in \(a.appName) springen") }
            if open == nil {
                if offene.offen { IconButton(symbol: "arrow.clockwise") { offene.laden() }.help("Neu einlesen") }
                else { IconButton(symbol: "checklist") { offene.offen = true }.help("Offene Punkte aus allen Projekten") }
            }
            IconButton(symbol: store.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") { store.muted.toggle() }
            IconButton(symbol: "chevron.up") { store.collapsed = true }.help("Einklappen")
            IconButton(symbol: "arrow.right.to.line") { store.mini = true }.help("An den Rand: nur ein schmaler Streifen bleibt")
            IconButton(symbol: "xmark") { NSApp.terminate(nil) }.help("Beenden bis zur nächsten Anmeldung")
        }
        .padding(.horizontal, 10).padding(.top, 9).padding(.bottom, 6)
        .background(DragHandle())
    }

    /// Die Knöpfe der Freigaben sind danach kurz gesperrt, damit ein Doppelklick nichts erlaubt.
    func zurSitzungsliste() { store.lockBriefly(); offene.offen = false }

    var open: Agent? { store.openId.flatMap { id in store.agents.first { $0.id == id } } }

    @ViewBuilder var expanded: some View {
        if let a = open {
            VStack(spacing: 6) {
                header
                Detail(a: a, store: store)
            }
            .padding(.horizontal, 6).padding(.bottom, 8)
        } else if offene.offen {
            VStack(spacing: 6) {
                header
                PunkteView(p: offene, hoehe: min(460, maxRows))
            }
            .padding(.horizontal, 6).padding(.bottom, 8)
        } else {
            list
        }
    }

    var list: some View {
        VStack(spacing: 6) {
            header
            if store.shown.isEmpty {
                HStack(spacing: 8) {
                    Blob(mood: .idle, color: Color(white: 0.5), seed: 0)
                    Text("Keine Sitzung offen").font(.system(size: 11)).foregroundColor(.white.opacity(0.5))
                    Spacer()
                }
                .padding(.horizontal, 8)
            }
            // Rows scroll once they'd run past ~85% of the screen; the panel stays content-sized below that.
            ScrollView(.vertical, showsIndicators: rowsHeight > maxRows) {
                VStack(spacing: 6) { ForEach(store.shown) { a in Row(a: a, store: store) } }
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { g in
                        Color.clear.onAppear { rowsHeight = g.size.height }
                            .onChange(of: g.size.height) { rowsHeight = $0 }
                    })
            }
            .frame(height: min(max(rowsHeight, 1), maxRows))
            if let l = store.limits { LimitBars(limits: l).id(store.limitsAge) }
        }
        .padding(.horizontal, 6).padding(.bottom, 8)
        .frame(width: 300)
    }

    var maxRows: CGFloat { ((NSScreen.main?.visibleFrame.height ?? 900) * 0.85) - 110 }

    var collapsed: some View {
        HStack(spacing: 2) {
            if store.shown.isEmpty {
                Blob(mood: .idle, color: Color(white: 0.5), seed: 0, size: 30)
            }
            ForEach(store.shown) { a in
                Blob(mood: a.mood, color: a.color, seed: a.seed, size: 30, kick: a.kick)
                    .onTapGesture { store.pickedAction = nil; store.openId = a.id; store.collapsed = false }
            }
            if store.needsYouCount > 0 {
                Text("\(store.needsYouCount)").font(.system(size: 10, weight: .heavy)).foregroundColor(.black)
                    .frame(width: 16, height: 16).background(Circle().fill(lime))
            }
            if let l = store.limits, let w = l.week, !l.weekOver {
                Text("Woche \(Int(w.percent.rounded())) %" + (l.stale ? " (\(clock(l.at)))" : "")).font(.system(size: 9.5, weight: .medium)).foregroundColor(.white.opacity(0.6)).padding(.leading, 4)
            }
            IconButton(symbol: "chevron.down") { store.collapsed = false }.help("Ausklappen")
            IconButton(symbol: "arrow.right.to.line") { store.mini = true }.help("An den Rand: nur ein schmaler Streifen bleibt")
        }
        .padding(.leading, 8).padding(.trailing, 6).padding(.vertical, 4)
        .background(DragHandle())
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let store = Store()
    var panel: NSPanel!
    var server: Server!
    var timer: Timer?
    var tailTimer: Timer?
    var signals: [DispatchSourceSignal] = []
    var letzter = NSRect.zero  // Rahmen vor der nächsten Größenänderung
    var passt = false
    var vorMini: NSRect?  // Platz des Fensters, bevor es an den Rand ging

    func applicationDidFinishLaunching(_ note: Notification) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: Root(store: store))
        placeAtStart()
        letzter = panel.frame
        if store.mini {  // gleich an den Rand, mit dem normalen Platz als Rückweg
            letzter = NSRect(x: panel.frame.maxX - 300, y: panel.frame.maxY - 80, width: 300, height: 80)
            windowDidResize(Notification(name: NSWindow.didResizeNotification))
        }
        panel.orderFrontRegardless()

        server = Server(store: store)
        do { try server.start() } catch { NSLog("agent-huddle: server failed: \(error)"); NSApp.terminate(nil) }
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.store.tidy()
            self?.store.discover()
            self?.store.readLimits()
        }
        timer?.tolerance = 1
        store.discover()
        store.readLimits()
        tailTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.store.pollTranscripts() }
        tailTimer?.tolerance = 0.3

        for sig in [SIGTERM, SIGINT] {  // launchd stops us with SIGTERM: clean up server.json first
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { NSApp.terminate(nil) }
            s.resume()
            signals.append(s)
        }
        // `kill -USR1 <pid>` saves the panel to ~/.agent-huddle/snapshot.png (for checking the look).
        signal(SIGUSR1, SIG_IGN)
        let snap = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        snap.setEventHandler { [weak self] in self?.snapshot() }
        snap.resume()
        signals.append(snap)
        // `kill -USR2 <pid>` opens the live view of the busiest agent (or closes it), for checking without a click.
        signal(SIGUSR2, SIG_IGN)
        let peek = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        peek.setEventHandler { [weak self] in
            guard let s = self?.store else { return }
            s.collapsed = false
            s.openId = s.openId == nil ? s.agents.max(by: { s.actions[$0.id, default: []].count < s.actions[$1.id, default: []].count })?.id : nil
        }
        peek.resume()
        signals.append(peek)
    }

    private func snapshot() {
        // Always at 2x, whatever screen the window is on, so screenshots stay sharp.
        guard let view = panel.contentView,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * 2),
                                         pixelsHigh: Int(view.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                         bitsPerPixel: 0) else { return }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: stateDir.appendingPathComponent("snapshot.png"))
    }

    func applicationWillTerminate(_ note: Notification) {
        for c in store.held.values { Server.reply(c, "{\"retry\":true}") }  // hook re-asks the next widget (VS Code still shows it)
        try? FileManager.default.removeItem(at: serverFile)
    }

    /// Restore the saved top-right corner, or start in the screen's top-right.
    private func placeAtStart() {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var corner = NSPoint(x: screen.maxX - 16, y: screen.maxY - 16)
        if let s = UserDefaults.standard.string(forKey: "corner") {
            let p = NSPointFromString(s)
            if NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(p) }) { corner = p }
        }
        var f = panel.frame
        f.origin = NSPoint(x: corner.x - f.width, y: corner.y - f.height)
        panel.setFrame(f, display: false)
    }

    /// Der Inhalt bestimmt die Größe des Fensters. Danach bleibt die Oberkante fest, auf der rechten Hälfte
    /// des Bildschirms auch die rechte Kante. Als Mini-Leiste sitzt es direkt am näheren Rand.
    func windowDidResize(_ note: Notification) {
        guard !passt, let panel, panel.frame.size != letzter.size else { return }
        let size = panel.frame.size
        panel.isMovable = !store.mini
        var bezug = letzter
        if store.mini {
            bezug = vorMini ?? letzter
            vorMini = bezug  // ab hier merkt sich windowDidMove die Ecke nicht
        } else if let v = vorMini {
            bezug = v
            vorMini = nil
        }
        let mitte = NSPoint(x: bezug.midX, y: bezug.midY)
        let schirm = (NSScreen.screens.first { $0.frame.contains(mitte) } ?? NSScreen.main)?.frame ?? bezug
        let rechts = bezug.midX > schirm.midX
        var f = NSRect(x: rechts ? bezug.maxX - size.width : bezug.minX, y: bezug.maxY - size.height, width: size.width, height: size.height)
        if store.mini { f.origin.x = rechts ? schirm.maxX - size.width : schirm.minX }
        if !schirm.intersects(f) { f.origin = NSPoint(x: schirm.maxX - size.width - 16, y: schirm.maxY - size.height - 40) }  // Bildschirm abgesteckt
        passt = true
        panel.setFrame(f, display: true)
        passt = false
        letzter = panel.frame
        panel.invalidateShadow()
    }

    func windowDidChangeOcclusionState(_ note: Notification) {
        visibility.on = panel.occlusionState.contains(.visible)
    }

    func windowDidMove(_ note: Notification) {
        guard !passt, panel.frame.size == letzter.size else { return }  // sonst kümmert sich windowDidResize
        letzter = panel.frame
        if !testMode, vorMini == nil, !store.mini { UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)), forKey: "corner") }
    }
}

// `AgentHuddle --punkte` gibt die offenen Punkte als Text aus und endet (zum Prüfen der Einteilung).
if CommandLine.arguments.contains("--punkte") {
    for p in punkteLesen(.lies(punkte.einstellung)) { print("\(punkte.gruppe(p).rawValue)\t\(p.projekt)\t\(p.text)") }
    exit(0)
}

// One widget at a time.
if let data = try? Data(contentsOf: serverFile),
   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let pid = json["pid"] as? Int, pid != Int(getpid()), kill(pid_t(pid), 0) == 0 {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
