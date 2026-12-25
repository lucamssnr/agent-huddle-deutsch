# Agent Huddle auf Deutsch

Ein kleines Fenster für den Mac, das alle laufenden Claude-Code-Sitzungen zeigt. Du siehst, wer arbeitet und wer auf dich wartet, und kannst Freigaben direkt dort beantworten.

*A German, extended version of [agent-huddle](https://github.com/helloaiwithalex-oss/agent-huddle): a small macOS window that shows your running Claude Code sessions, answers permission prompts, displays your plan limits and collects open to-dos. The interface is in German.*

<img src="docs/1-Sitzungen.png" alt="Fenster mit zwei Sitzungen, eine fragt nach einer Freigabe; darunter die Erklärung aller Knöpfe" width="480">

## Was es kann

- **Sitzungen:** eine Figur je Sitzung. Wer dich braucht, steht oben.
- **Freigaben:** Befehl oder Änderung ganz lesen, dann erlauben oder ablehnen. Unsichtbare Zeichen und gekürzte Texte werden angezeigt.
- **Direktsprung** zur Sitzung in der Claude-App.
- **Limits:** 5 Stunden und Woche, mit Uhrzeit des Resets.
- **Offene Punkte:** sammelt `- [ ]`-Punkte aus deinen Notizen.
- **Mini-Leiste:** auf Klick bleibt nur ein schmaler Streifen am Bildschirmrand.

<details>
<summary><b>Bilder der anderen Ansichten</b></summary>

<img src="docs/2-Offene-Punkte.png" alt="Offene Punkte aus erfundenen Beispielprojekten, mit Erklärung aller Knöpfe" width="480">
<img src="docs/3-Grosse-Ansicht.png" alt="Große Ansicht einer Sitzung mit der ganzen Anfrage" width="480">
<img src="docs/4-Mini-Leiste.png" alt="Mini-Leiste in Ruhe und mit einer wartenden Sitzung" width="480">

</details>

Alle Projekte und Aufgaben auf den Bildern sind erfunden.

## Installieren

Du brauchst einen Mac, [Claude Code](https://code.claude.com/docs), [Node.js](https://nodejs.org) ab Version 18 und die Command Line Tools von Apple (`xcode-select --install`).

```bash
git clone https://github.com/lucamssnr/agent-huddle-deutsch.git
cd agent-huddle-deutsch
./install.sh
```

Das Programm wird auf deinem Mac gebaut, das dauert etwa zwei Minuten. Danach startet es bei jeder Anmeldung. Limits mit Reset-Uhrzeit erscheinen, sobald eine neu gestartete Sitzung geantwortet hat.

Der Installer:
1. legt das Programm nach `~/Applications`,
2. trägt Hooks in `~/.claude/settings.json` ein (kleine Befehle, die Claude Code bei jedem Schritt aufruft) und sichert die Datei vorher,
3. richtet den Start bei der Anmeldung ein,
4. legt die Erweiterung für die Limits nach `~/.claude/skills/agent-huddle-limits`.

Entfernen: `./uninstall.sh`. Diese Fassung ersetzt ein installiertes Original, weil beide dieselben Orte benutzen.

## Offene Punkte einrichten

Klick auf die Checkliste und wähle einen Ordner. Gelesen werden Markdown-Dateien mit „To-do“ oder „Todo“ im Namen, bis zwei Ebenen tief. Das Fenster ändert deine Notizen nie.

Ordner, die nie geöffnet werden sollen, trägst du in `~/.agent-huddle/einstellungen.json` ein:

```json
{
  "ordner": "/Users/kim/Notizen",
  "ausschliessen": ["Tagebuch"],
  "name": "Kim"
}
```

Punkte mit deinem Namen landen unter „Für dich“. Die Einteilung folgt festen Regeln für deutsche Texte und liegt manchmal daneben. Mit dem Doppelpfeil verschiebst du einen Punkt.

## Datenschutz

- Das Fenster lauscht nur auf `127.0.0.1`, jede Anfrage braucht einen zufälligen Schlüssel. Es schickt nichts ins Internet.
- Es liest die Protokolle der laufenden Sitzungen, um Namen und Schritte zu zeigen, und die Notizen im gewählten Ordner.
- Es liest keine Anmeldedaten. Die Limits kommen von Claude Code selbst oder aus dem lokalen Verlauf der Claude-App.

## Gut zu wissen

- Getestet auf einem Mac mit M2 und macOS 27.3 mit der Claude-App. Andere Versionen sind nicht geprüft.
- Rechenlast in der Messung: etwa 1 % eines Kerns beim Arbeiten, 0,1 % im Leerlauf.
- Direktsprung und Sitzungsliste nutzen Wege, die Anthropic nicht dokumentiert. Nach einem Update können sie ausfallen.
- Der VS-Code-Helfer des Originals ist nicht dabei.
- Kein Produkt von Anthropic. Nutzung auf eigene Verantwortung, ohne Garantie.

Tests: `./build.sh && test/alle.sh`

## Herkunft und Lizenz

Aufgebaut auf [helloaiwithalex-oss/agent-huddle](https://github.com/helloaiwithalex-oss/agent-huddle), danke dafür. Erweitert mit Claude Code. MIT-Lizenz, siehe [LICENSE](LICENSE).
