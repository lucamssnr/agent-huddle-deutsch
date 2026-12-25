// Offene Punkte: sammelt „- [ ]“-Punkte aus den To-do-Dateien eines Ordners. Liest nur, und nur wenn die Ansicht offen ist.
// Welcher Ordner, und welche Unterordner nie geöffnet werden, steht in ~/.agent-huddle/einstellungen.json:
//   {"ordner": "/Pfad/zu/Notizen", "ausschliessen": ["privat"], "name": "Vorname"}
// Ausgeschlossenes bleibt auch über eine Verknüpfung mit anderem Namen zu.
import Cocoa
import SwiftUI

enum Gruppe: String, CaseIterable {
    case du, claude, alt, wartet, weg
    var titel: String {
        switch self {
        case .du: return "Für dich"
        case .claude: return "Claude"
        case .alt: return "Veraltet?"
        case .wartet: return "Wartet"
        case .weg: return "Ausgeblendet"
        }
    }
}

struct Punkt: Identifiable {
    let projekt: String, datei: String, text: String
    let datum: Date?   // jüngstes genanntes Datum, das nicht in der Zukunft liegt
    let frist: Date?   // nächstes genanntes Datum ab heute
    let gruppe: Gruppe
    let id: String
}

// MARK: - Lesen

private func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
private func hat(_ r: NSRegularExpression, _ s: String) -> Bool { r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
private func ersetze(_ s: String, _ p: String, _ mit: String) -> String {
    s.replacingOccurrences(of: p, with: mit, options: .regularExpression)
}

private let isoRx = rx(#"(?<!\d)(20\d\d)-(\d\d)-(\d\d)(?!\d)"#)
private let deRx = rx(#"(?<![\d.])(\d{1,2})\.(\d{1,2})\.(?:(20\d\d)(?!\d)|(?!\d))"#)
private let monatRx = rx(#"\b(Januar|Februar|März|April|Mai|Juni|Juli|August|September|Oktober|November|Dezember) (20\d\d)\b"#)
private let fristRx = rx(#"\b(bis|spätestens|heute|klausur)\b[^.;:]{0,22}$"#)
private let wartetRx = rx(#"\bVORAUSSETZUNG:|^\W*(ab (Januar|Februar|März|April|Mai|Juni|Juli|August|September|Oktober|November|Dezember)\b)|zurückgestellt|auf (eine )?Antwort warten"#)
/// Punkte, die den Menschen brauchen: Name genannt, direkte Anrede oder eine Entscheidung.
private func duRegel(_ name: String) -> NSRegularExpression {
    let n = name.isEmpty ? "(?!)" : NSRegularExpression.escapedPattern(for: name)
    return rx(#"^\W*(\#(n)\b|Klären|Entscheiden)|\bnur \#(n)\b|\bmit \#(n)\b|\bbraucht \#(n)\b|\b\#(n) (prüft|schaut|entscheidet|wählt|testet|sagt|trägt)|\bUnterschrift\b|\b\#(n)s (Urteil|Entscheidung|Angaben|Antwort|Antworten|Ja|Wort|Wahl|zweite|Blick)|\b(du|dir|dich|dein|deine|deiner|deinem|deinen)\b|\b(ansehen|unterschreiben|unterschreibst|anmelden|entscheiden|auswählen|wählen|festlegen|üben)\b|löschen\?"#)
}
private let monate = ["januar", "februar", "märz", "april", "mai", "juni", "juli", "august", "september", "oktober", "november", "dezember"]

private func tag(_ j: Int, _ m: Int, _ t: Int) -> Date? {
    guard (1...12).contains(m), (1...31).contains(t) else { return nil }
    return Calendar.current.date(from: DateComponents(year: j, month: m, day: t))
}

/// Alle genannten Daten. Ohne Jahr zählt das Jahr, mit dem das Datum am nächsten an heute liegt.
func datenIn(_ s: String, heute: Date) -> [(tag: Date, frist: Bool)] {
    let ns = s as NSString, ganz = NSRange(location: 0, length: ns.length)
    let jahr = Calendar.current.component(.year, from: heute)
    func fristDavor(_ m: NSTextCheckingResult) -> Bool {
        let von = max(0, m.range.location - 40)
        let davor = ns.substring(with: NSRange(location: von, length: m.range.location - von)).replacingOccurrences(of: "*", with: "")
        return hat(fristRx, davor)
    }
    var liste: [(tag: Date, frist: Bool)] = []
    for m in isoRx.matches(in: s, range: ganz) {
        let z = (1...3).map { Int(ns.substring(with: m.range(at: $0)))! }
        if let d = tag(z[0], z[1], z[2]) { liste.append((d, fristDavor(m))) }
    }
    for m in deRx.matches(in: s, range: ganz) {
        let t = Int(ns.substring(with: m.range(at: 1)))!, mo = Int(ns.substring(with: m.range(at: 2)))!
        let jahre = m.range(at: 3).location == NSNotFound ? [jahr - 1, jahr, jahr + 1] : [Int(ns.substring(with: m.range(at: 3)))!]
        if let d = jahre.compactMap({ tag($0, mo, t) }).min(by: { abs($0.timeIntervalSince(heute)) < abs($1.timeIntervalSince(heute)) }) {
            liste.append((d, fristDavor(m)))
        }
    }
    for m in monatRx.matches(in: s, range: ganz) {
        let mo = monate.firstIndex(of: ns.substring(with: m.range(at: 1)).lowercased())! + 1
        if let d = tag(Int(ns.substring(with: m.range(at: 2)))!, mo, 28) { liste.append((d, false)) }
    }
    return liste
}

func ohneMarkdown(_ s: String) -> String {
    var t = ersetze(s, #"~~[^~]*~~"#, "")
    t = ersetze(t, #"\s*→\s*(\[\[[^\]]*\]\][,; ]*)+$"#, "")
    t = ersetze(t, #"\[\[[^\]|]*\|([^\]]*)\]\]"#, "$1")
    t = ersetze(t, #"\[\[([^\]]*)\]\]"#, "$1")
    t = ersetze(t, #"\[([^\]]*)\]\([^)]*\)"#, "$1")
    t = t.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
    return ersetze(t, #"\s+"#, " ").trimmingCharacters(in: .whitespaces)
}

func punkteIn(_ inhalt: String, projekt: String, datei: String, name: String, heute: Date) -> [Punkt] {
    let duRx = duRegel(name)
    var roh: [String] = [], offen = false, zaun = false, aus = false
    for z in inhalt.components(separatedBy: .newlines) {
        let t = z.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("```") { zaun.toggle(); offen = false; continue }
        if zaun { continue }
        if t.hasPrefix("#") {
            aus = t.contains("~~") || t.lowercased().contains("verworfen") || t.lowercased().contains("erledigt")
            offen = false
        } else if t.hasPrefix("- [ ] ") || t.hasPrefix("* [ ] ") {
            offen = !aus
            if offen { roh.append(String(t.dropFirst(6))) }
        } else if t.isEmpty || t.hasPrefix("- ") || t.hasPrefix("* ") || !(z.hasPrefix(" ") || z.hasPrefix("\t")) {
            offen = false
        } else if offen { roh[roh.count - 1] += " " + t }  // umgebrochene Zeile gehört noch dazu
    }
    let beginn = Calendar.current.startOfDay(for: heute)
    var gesehen: [String: Int] = [:]
    return roh.compactMap { r in
        let text = ohneMarkdown(r)
        guard !text.isEmpty, !text.hasPrefix("(noch keine eigenen Punkte") else { return nil }
        let daten = datenIn(r, heute: beginn)
        let kuenftig = daten.map(\.tag).filter { $0 >= beginn }.min()
        let letztes = daten.map(\.tag).filter { $0 < beginn }.max()
        let vorbei = daten.contains { $0.frist && $0.tag < beginn }
        let alter = letztes.map { beginn.timeIntervalSince($0) / 86400 } ?? 0
        let g: Gruppe = hat(wartetRx, text) ? .wartet
            : kuenftig == nil && (vorbei || alter > 45) ? .alt
            : hat(duRx, text) ? .du : .claude
        let schluessel = projekt + "|" + text
        gesehen[schluessel, default: 0] += 1
        return Punkt(projekt: projekt, datei: datei, text: text, datum: letztes, frist: kuenftig, gruppe: g,
                     id: schluessel + "|\(gesehen[schluessel]!)")
    }
}

struct Einstellungen: Codable {
    var ordner: String?
    var ausschliessen: [String]?
    var name: String?
    /// Fehlt die Datei oder ist sie kaputt, gibt es keinen Ordner und es wird nichts gelesen.
    static func lies(_ u: URL) -> Einstellungen {
        (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(Einstellungen.self, from: $0) } ?? Einstellungen()
    }
    var vorname: String { name ?? NSFullUserName().split(separator: " ").first.map(String.init) ?? "" }
}

/// Dateien wie „TODO.md“ oder „Garten – To-do.md“ im Ordner selbst und bis zu zwei Ebenen darunter.
func punkteLesen(_ e: Einstellungen, heute: Date = Date()) -> [Punkt] {
    guard let pfad = e.ordner, !pfad.isEmpty else { return [] }
    let fm = FileManager.default
    func gleich(_ s: String) -> String { s.precomposedStringWithCanonicalMapping.lowercased() }
    let gesperrt = Set((e.ausschliessen ?? []).map(gleich))
    func zu(_ u: URL) -> Bool {
        u.pathComponents.contains { gesperrt.contains(gleich($0)) }
            || u.resolvingSymlinksInPath().pathComponents.contains { gesperrt.contains(gleich($0)) }
    }
    var alle: [Punkt] = [], gesehen: Set<String> = []
    func lies(_ ordner: URL, _ name: String, _ tiefe: Int) {
        guard !zu(ordner) else { return }
        let echt = ordner.resolvingSymlinksInPath()
        guard gesehen.insert(echt.path).inserted else { return }
        var unter: [String] = []
        for f in ((try? fm.contentsOfDirectory(atPath: echt.path)) ?? []).sorted() where !f.hasPrefix(".") && f != "node_modules" {
            let u = echt.appendingPathComponent(f), klein = gleich(f)
            if klein.hasSuffix(".md") {
                guard klein.contains("to-do") || klein.contains("todo"), !zu(u), let s = try? String(contentsOf: u, encoding: .utf8) else { continue }
                let projekt = name.hasSuffix(" brain") ? String(name.dropLast(6)) : name
                alle += punkteIn(s, projekt: projekt.prefix(1).uppercased() + projekt.dropFirst(), datei: u.path, name: e.vorname, heute: heute)
            } else { unter.append(f) }
        }
        guard tiefe < 2 else { return }
        for f in unter {
            let u = echt.appendingPathComponent(f)
            var istOrdner: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &istOrdner), istOrdner.boolValue { lies(u, f, tiefe + 1) }
        }
    }
    let wurzel = URL(fileURLWithPath: (pfad as NSString).expandingTildeInPath)
    lies(wurzel, wurzel.lastPathComponent, 0)
    return alle
}

// MARK: - Zustand

/// Was hier umsortiert oder ausgeblendet wird, steht nur in punkte.json bei Agent Huddle, nie in den Notizen.
final class Punkte: ObservableObject {
    let einstellung: URL, ablage: URL
    @Published var offen = false { didSet { if offen { laden() } else { alle = []; auf = [] } } }
    @Published var alle: [Punkt] = []
    @Published var tab = Gruppe.du { didSet { auf = [] } }
    @Published var auf: Set<String> = []  // aufgeklappte Projekte
    @Published var laedt = false
    @Published var ohneOrdner = false
    @Published var kopiert: String?
    @Published private(set) var eigene: [String: String] = [:]  // Punkt -> selbst gewählte Gruppe

    init(einstellung: URL, ablage: URL) {
        self.einstellung = einstellung; self.ablage = ablage
        if let d = try? Data(contentsOf: ablage), let j = try? JSONDecoder().decode([String: String].self, from: d) { eigene = j }
    }

    func laden() {
        laedt = true
        let e = Einstellungen.lies(einstellung)
        ohneOrdner = (e.ordner ?? "").isEmpty
        DispatchQueue.global(qos: .userInitiated).async {
            let p = punkteLesen(e)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.laedt = false
                if self.offen { self.alle = p }
            }
        }
    }

    func ordnerWaehlen() {
        let d = NSOpenPanel()
        d.canChooseDirectories = true; d.canChooseFiles = false
        d.message = "Ordner mit deinen To-do-Dateien wählen"; d.prompt = "Wählen"
        NSApp.activate(ignoringOtherApps: true)
        d.begin { [weak self] antwort in
            guard let self, antwort == .OK, let u = d.url else { return }
            // Eine vorhandene, aber kaputte Datei bleibt liegen, sonst gingen die Ausschlüsse verloren.
            if FileManager.default.fileExists(atPath: self.einstellung.path),
               (try? JSONDecoder().decode(Einstellungen.self, from: Data(contentsOf: self.einstellung))) == nil { NSSound.beep(); return }
            var e = Einstellungen.lies(self.einstellung)
            e.ordner = u.path
            let j = JSONEncoder(); j.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            if let daten = try? j.encode(e) { try? daten.write(to: self.einstellung, options: .atomic) }
            self.laden()
        }
    }

    func gruppe(_ p: Punkt) -> Gruppe { eigene[p.id].flatMap(Gruppe.init) ?? p.gruppe }
    func setze(_ p: Punkt, _ g: Gruppe?) {
        eigene[p.id] = g?.rawValue
        if let d = try? JSONEncoder().encode(eigene) { try? d.write(to: ablage, options: .atomic) }
    }
    func anzahl(_ g: Gruppe) -> Int { alle.reduce(0) { $0 + (gruppe($1) == g ? 1 : 0) } }
    /// Projekte mit ihren Punkten; wer eine Frist vor sich hat, steht oben.
    var projekte: [(name: String, punkte: [Punkt])] {
        var folge: [String] = [], je: [String: [Punkt]] = [:]
        for p in alle where gruppe(p) == tab {
            if je[p.projekt] == nil { folge.append(p.projekt) }
            je[p.projekt, default: []].append(p)
        }
        return folge.map { n in
            (n, je[n]!.enumerated().sorted {
                let (x, y) = ($0.element.frist ?? .distantFuture, $1.element.frist ?? .distantFuture)
                return x != y ? x < y : $0.offset < $1.offset
            }.map(\.element))
        }
    }
    func auftrag(_ p: Punkt) -> String { "Bitte kümmere dich um diesen offenen Punkt aus „\(p.datei)“:\n\n\(p.text)" }
    private(set) var geoeffnet = ""  // im Test: was geöffnet oder kopiert worden wäre
    func oeffne(_ p: Punkt) {
        guard let u = obsidian(p) else { return }
        if testMode { geoeffnet = u.absoluteString } else { NSWorkspace.shared.open(u) }
    }
    func kopiere(_ p: Punkt) {
        if testMode { geoeffnet = auftrag(p) } else {  // die echte Zwischenablage bleibt beim Testen unberührt
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(auftrag(p), forType: .string)
        }
        kopiert = p.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in if self?.kopiert == p.id { self?.kopiert = nil } }
    }
    func obsidian(_ p: Punkt) -> URL? {
        var erlaubt = CharacterSet.alphanumerics; erlaubt.insert(charactersIn: "-._~")
        return p.datei.addingPercentEncoding(withAllowedCharacters: erlaubt).flatMap { URL(string: "obsidian://open?path=" + $0) }
    }
}

// MARK: - Ansicht

struct PunkteView: View {
    @ObservedObject var p: Punkte
    let hoehe: CGFloat
    @State private var inhalt: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                ForEach(Gruppe.allCases, id: \.self) { g in
                    if g != .weg || p.anzahl(.weg) > 0 || p.tab == .weg {
                        Button { p.tab = g } label: {
                            HStack(spacing: 4) {
                                if g == .weg { Image(systemName: "eye.slash") } else { Text(g.titel) }
                                Text("\(p.anzahl(g))").opacity(0.6)
                            }
                            .font(.system(size: 11, weight: .semibold)).foregroundColor(p.tab == g ? .black : .white)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Capsule().fill(p.tab == g ? lime : Color.white.opacity(0.1)))
                        }
                        .buttonStyle(.plain).help(g.titel)
                    }
                }
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 6) {
                    let liste = p.projekte, wenig = p.anzahl(p.tab) <= 8
                    if p.ohneOrdner {
                        Text("Wähle den Ordner mit deinen Notizen. Gelesen werden Markdown-Dateien mit „To-do“ oder „Todo“ im Namen.")
                            .font(.system(size: 11)).foregroundColor(.white.opacity(0.6)).padding(.horizontal, 8)
                        Pill(title: "Ordner wählen", filled: true) { p.ordnerWaehlen() }.padding(.horizontal, 8)
                    } else if liste.isEmpty {
                        Text(p.laedt ? "Wird gelesen …" : "Hier ist nichts offen.").font(.system(size: 11)).foregroundColor(.white.opacity(0.5)).padding(8)
                    }
                    ForEach(liste, id: \.name) { projekt in
                        let auf = wenig || p.auf.contains(projekt.name)
                        Button { if auf { p.auf.remove(projekt.name) } else { p.auf.insert(projekt.name) } } label: {
                            HStack(spacing: 6) {
                                Image(systemName: auf ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).frame(width: 10)
                                Text(projekt.name).font(.system(size: 12, weight: .semibold))
                                Spacer()
                                Text("\(projekt.punkte.count)").font(.system(size: 11)).opacity(0.5)
                            }
                            .foregroundColor(.white).padding(.horizontal, 8).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.07)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).allowsHitTesting(!wenig)
                        if auf { ForEach(projekt.punkte) { PunktZeile(punkt: $0, p: p) } }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { g in
                    Color.clear.onAppear { inhalt = g.size.height }.onChange(of: g.size.height) { inhalt = $0 }
                })
            }
            .frame(height: min(max(inhalt, 40), hoehe))
        }
        .padding(.horizontal, 6).frame(width: 420, alignment: .leading)
    }
}

struct PunktZeile: View {
    let punkt: Punkt
    @ObservedObject var p: Punkte
    @State private var ganz = false

    var body: some View {
        let g = p.gruppe(punkt)
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(punkt.text).font(.system(size: 11.5)).foregroundColor(.white.opacity(0.9)).lineLimit(ganz ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                if let f = punkt.frist { Text("nennt \(kurz(f))").font(.system(size: 9.5, weight: .semibold)).foregroundColor(lime) }
                else if let d = punkt.datum { Text("zuletzt \(kurz(d))").font(.system(size: 9.5)).foregroundColor(.white.opacity(0.4)) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .onTapGesture { ganz.toggle() }.help("Klicken für den ganzen Text")
            HStack(spacing: 0) {
                IconButton(symbol: p.kopiert == punkt.id ? "checkmark" : "doc.on.doc") { p.kopiere(punkt) }.help("Als Auftrag für Claude kopieren")
                IconButton(symbol: "arrow.up.forward.app") { p.oeffne(punkt) }.help("In Obsidian öffnen")
                if g == .weg {
                    IconButton(symbol: "arrow.uturn.backward") { p.setze(punkt, nil) }.help("Wieder anzeigen")
                } else {
                    IconButton(symbol: "arrow.left.arrow.right") { p.setze(punkt, g == .du ? .claude : .du) }
                        .help(g == .du ? "Zu „Claude“ verschieben" : "Zu „Für dich“ verschieben")
                    IconButton(symbol: "eye.slash") { p.setze(punkt, .weg) }.help("Hier ausblenden (in der Notiz bleibt der Punkt offen)")
                }
            }
        }
        .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 3)
    }

    func kurz(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "de_DE"); f.dateFormat = "dd.MM.yyyy"
        return f.string(from: d)
    }
}
