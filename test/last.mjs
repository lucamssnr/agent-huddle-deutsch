// Misst die Rechenlast bei einer arbeitenden Sitzung (alle 2 s ein neuer Schritt) und im Leerlauf, je 20 s.
//   node test/last.mjs <Programm> [Hook-Befehl…]
import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs"; import http from "node:http"; import os from "node:os"; import path from "node:path";
const [bin, ...cmd] = process.argv.slice(2);
const hook = cmd.length ? cmd : [path.join(path.dirname(bin), "hook")];
const home = fs.mkdtempSync(path.join(os.tmpdir(), "huddle-last-"));
const { CLAUDE_CODE_HOST_SESSION_ID, ...plain } = process.env;
const env = { ...plain, AGENT_HUDDLE_HOME: home, AGENT_HUDDLE_TEST: "1" };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const w = spawn(bin, [], { env, stdio: "ignore" });
while (!fs.existsSync(path.join(home, "server.json"))) await sleep(100);
const log = path.join(home, "t.jsonl"); fs.writeFileSync(log, "");
const fire = (event, extra) => new Promise((r) => { const p = spawn(hook[0], hook.slice(1), { env, stdio: ["pipe", "ignore", "ignore"] });
  p.on("exit", r); p.stdin.end(JSON.stringify({ session_id: "last", hook_event_name: event, cwd: "/tmp", transcript_path: log, ...extra })); });
const cpu = () => { const [m, s] = execFileSync("ps", ["-o", "cputime=", "-p", String(w.pid)], { encoding: "utf8" }).trim().split(":"); return +m * 60 + +s; };
const visible = () => new Promise((r) => { const s = JSON.parse(fs.readFileSync(path.join(home, "server.json")));
  http.request({ port: s.port, host: "127.0.0.1", method: "POST", path: "/test/state", headers: { Authorization: "Bearer " + s.token } }, (x) => {
    let o = ""; x.on("data", (c) => (o += c)); x.on("end", () => r(JSON.parse(o).visible)); }).on("error", () => r("?")).end(); });
async function measure(name, work) {
  const c = cpu(), t = Date.now(); let i = 0;
  while (Date.now() - t < 20000) { if (work) { await fire("PreToolUse", { tool_name: "Read", tool_input: { file_path: `/tmp/datei${i++}` } });
    fs.appendFileSync(log, JSON.stringify({ type: "assistant", message: { content: [{ type: "tool_use", id: "t" + i, name: "Read", input: { file_path: "/tmp/x" } }] } }) + "\n"); } await sleep(2000); }
  console.log(`${name}: ${((cpu() - c) / ((Date.now() - t) / 1000) * 100).toFixed(1)} % eines Kerns (Fenster sichtbar: ${await visible()})`);
}
await fire("UserPromptSubmit", { prompt: "los" }); await sleep(2500);
await measure("arbeitet", true);
await fire("Stop", {}); await sleep(2500);
await measure("Leerlauf", false);
w.kill(); fs.rmSync(home, { recursive: true, force: true });
