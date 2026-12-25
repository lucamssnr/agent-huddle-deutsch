#!/bin/bash
# Alle Tests: drei Gruppen gleichzeitig, der Lasttest danach allein (sonst stimmen seine Zeiten nicht).
cd "$(dirname "$0")/.." || exit 1
BIN="$PWD/Agent Huddle.app/Contents/MacOS/AgentHuddle"; OUT=test/results; mkdir -p "$OUT"; code=0
run() { local g=$1; shift; AH_GRUPPE=$g node test/sim.mjs "$BIN" "$@" > "$OUT/$g.log" 2>&1; }
run a "2 at once" "5 at once" "3 in one agent" "questions" "always buttons" "what the card shows" "volle Karten" & A=$!
run b "answered in VS Code" "widget restart" "bad input" "session lifecycle" & B=$!
run c "App-Sitzung" & C=$!
run d "Limits" "sichere Freigaben" & D=$!
run e "Offene Punkte" "Mini-Leiste" & E=$!
run f "Echte Klicks" & F=$!
wait $F || code=1; wait $E || code=1; wait $A || code=1; wait $B || code=1; wait $C || code=1; wait $D || code=1
run last "load" || code=1
grep -hE "^(FAIL|NOTE)|passed" "$OUT"/{a,b,c,d,e,f,last}.log
exit $code
