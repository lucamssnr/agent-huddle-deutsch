// Hook von Agent Huddle: reicht jedes Claude-Code-Ereignis an das Fenster weiter (app/main.swift).
// Läuft das Fenster nicht, endet er still mit Code 0. Nur PermissionRequest wartet auf eine Antwort;
// ohne Antwort schreibt er nichts, und Claude zeigt seine normale Nachfrage.
import Darwin
import Foundation

let env = ProcessInfo.processInfo.environment
let home = env["AGENT_HUDDLE_HOME"] ?? NSHomeDirectory() + "/.agent-huddle"
let waitSeconds = 570.0  // knapp unter den 600 s, die hooks.mjs für PermissionRequest einträgt

struct Target { let port: UInt16, token: String, pid: Int }

func object(_ data: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: data) as? [String: Any] }

func target() -> Target? {
    guard let d = FileManager.default.contents(atPath: home + "/server.json"), let j = object(d),
          let port = j["port"] as? Int, let p = UInt16(exactly: port), let t = j["token"] as? String else { return nil }
    return Target(port: p, token: t, pid: j["pid"] as? Int ?? 0)
}

func parent(of pid: pid_t) -> pid_t {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : 0
}

func executable(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 4096)
    return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : ""
}

func claudeProcess() -> pid_t {
    var pid = getppid()
    for _ in 0..<8 where pid > 1 {
        let exe = executable(pid)
        if exe.hasSuffix("/claude") || exe.contains("/share/claude/versions/") { return pid }
        pid = parent(of: pid)
    }
    return pid_t(env["CLAUDE_PID"] ?? "") ?? 0
}

func post(_ t: Target, _ body: Data, timeout: Double) -> Data {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return Data() }
    defer { close(fd) }
    var tv = timeval(tv_sec: Int(max(1, timeout)), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var out = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &out, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = t.port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard ok == 0 else { return Data() }
    var request = Data(("POST /event HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n"
        + "Authorization: Bearer \(t.token)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
    request.append(body)
    let sent = request.withUnsafeBytes { raw -> Bool in
        var at = 0
        while at < raw.count {
            let n = write(fd, raw.baseAddress! + at, raw.count - at)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            at += n
        }
        return true
    }
    guard sent else { return Data() }
    var reply = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(fd, &chunk, chunk.count)
        if n < 0 && errno == EINTR { continue }
        if n < 0 { return Data() }
        if n == 0 { break }
        reply.append(contentsOf: chunk[0..<n])
    }
    guard reply.starts(with: Data("HTTP/1.1 200".utf8)), let end = reply.range(of: Data("\r\n\r\n".utf8)) else { return Data() }
    return Data(reply[end.upperBound...])
}

signal(SIGPIPE, SIG_IGN)
let input = FileHandle.standardInput.readDataToEndOfFile()
guard var server = target(), var event = object(input) else { exit(0) }

let pid = claudeProcess()
event["claude_pid"] = Int(pid)
event["claude_ppid"] = Int(pid > 1 ? parent(of: pid) : 0)
let entry = env["CLAUDE_CODE_ENTRYPOINT"] ?? ""
event["desktop"] = entry == "claude-desktop" || executable(pid).contains("/Application Support/Claude/claude-code/")
event["panel"] = entry == "claude-vscode"
if let id = env["CLAUDE_CODE_HOST_SESSION_ID"] { event["host_session_id"] = id }
if let id = env["__CFBundleIdentifier"] { event["app_id"] = id }
guard let body = try? JSONSerialization.data(withJSONObject: event) else { exit(0) }

guard event["hook_event_name"] as? String == "PermissionRequest" else {
    _ = post(server, body, timeout: 2)
    exit(0)
}

let until = Date().addingTimeInterval(waitSeconds)
var reply = object(post(server, body, timeout: waitSeconds)) ?? [:]
// Fenster wurde neu gestartet, während die Frage offen war: bis zu 30 s auf das neue warten und erneut fragen.
var gone = Date()
while reply["retry"] as? Bool == true, until.timeIntervalSinceNow > 5, -gone.timeIntervalSinceNow < 30 {
    Thread.sleep(forTimeInterval: 1)
    guard let next = target(), next.pid != server.pid else { continue }
    server = next
    reply = object(post(server, body, timeout: until.timeIntervalSinceNow)) ?? [:]
    gone = Date()
}

guard let decision = reply["decision"] as? String, decision == "allow" || decision == "deny" else { exit(0) }
var result: [String: Any] = ["behavior": decision]
if decision == "allow" {
    if let changed = reply["updatedInput"] as? [String: Any] { result["updatedInput"] = changed }
    if let rules = reply["updatedPermissions"] as? [Any], !rules.isEmpty { result["updatedPermissions"] = rules }
} else {
    result["message"] = "Denied from the Agent Huddle widget."
}
let output: [String: Any] = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": result]]
if let data = try? JSONSerialization.data(withJSONObject: output) { FileHandle.standardOutput.write(data) }
exit(0)
