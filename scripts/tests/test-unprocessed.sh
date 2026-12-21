#!/usr/bin/env bash
# =============================================================================
# test-unprocessed.sh — hermetic test for lost-worker recovery  [TEST]
#
# WHAT IT TESTS:  a session-end worker killed during its LLM call (a shutdown
#                 right after the session ends) keeps the metrics it had already
#                 computed, is reported by the next session-start, and is
#                 repaired by `backfill` — while a trivial session whose
#                 narrative is skipped on purpose is never reported.
# HOW IT STAYS HERMETIC: throwaway LOGBOOK_DATA_DIR + HOME, `claude` stubbed.
# HOW TO RUN:     `bash scripts/tests/test-unprocessed.sh`
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # repo scripts/

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAILS=0
assert_eq() {         # <name> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "  PASS: $1"
  else echo "  FAIL: $1"; echo "    expected: $2"; echo "    actual:   $3"; FAILS=$((FAILS + 1)); fi
}

# --- hermetic environment ----------------------------------------------------
export HOME="$TMP/home"
export LOGBOOK_DATA_DIR="$TMP/data"
CLAUDE_PROJECTS_DIR="$HOME/.claude/projects"
DB="$LOGBOOK_DATA_DIR/.state/sessions.db"
PROJ="$TMP/my-app"      # hyphen: must survive backfill recovering the folder
mkdir -p "$LOGBOOK_DATA_DIR/.state" "$CLAUDE_PROJECTS_DIR/-proj" "$PROJ" "$TMP/bin"
echo '[]' > "$LOGBOOK_DATA_DIR/.state/articles-cache.json"   # fresh → no background fetch
export PATH="$TMP/bin:$PATH"

KILLED="testsess-0000-4000-8000-00000000000a"
TRIVIAL="testsess-0000-4000-8000-00000000000b"

stub_claude_kills() {   # the LLM call never returns: the whole worker dies
  printf '#!/usr/bin/env bash\npkill -9 -f "session-end-worker.sh %s"\n' "$KILLED" > "$TMP/bin/claude"
  chmod +x "$TMP/bin/claude"
}
stub_claude_answers() {
  cat > "$TMP/bin/claude" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
jq -n '{result:"## Goal\nTest.\n\n## Outcome\nAnswered.\n{\"task_type\": \"other\", \"outcome\": \"success\"}", total_cost_usd:0.0001}'
STUB
  chmod +x "$TMP/bin/claude"
}

transcript() {          # <session id> <assistant turns>
  local sid="$1" n="$2" i
  printf '{"type":"user","userType":"external","sessionId":"%s","cwd":"%s","timestamp":"2026-10-20T10:00:00.000Z","message":{"role":"user","content":"Can this query be improved"}}\n' "$sid" "$PROJ"
  for i in $(seq 1 "$n"); do
    printf '{"type":"assistant","requestId":"r%s","sessionId":"%s","cwd":"%s","timestamp":"2026-10-20T10:0%s:00.000Z","message":{"id":"m%s","model":"claude-opus-4-8","usage":{"input_tokens":1000,"output_tokens":500},"content":[{"type":"text","text":"Here is a longer answer about the query."}]}}\n' "$i" "$sid" "$PROJ" "$i" "$i"
  done
}
start() { jq -n --arg s "$1" --arg c "$PROJ" '{session_id:$s, cwd:$c}' | bash "$SCRIPT_DIR/session-start.sh"; }
run_worker() { bash "$SCRIPT_DIR/session-end-worker.sh" "$1" "$CLAUDE_PROJECTS_DIR/-proj/$1.jsonl" "$PROJ" >/dev/null 2>&1; }
col() { sqlite3 "$DB" "SELECT $2 FROM sessions WHERE session_id='$1';"; }
note_count() { grep -oP '⚠ \K[0-9]+(?= past session)' <<< "$1" || echo 0; }

transcript "$KILLED" 4 > "$CLAUDE_PROJECTS_DIR/-proj/$KILLED.jsonl"
transcript "$TRIVIAL" 1 > "$CLAUDE_PROJECTS_DIR/-proj/$TRIVIAL.jsonl"

echo "== worker killed during the LLM call =="
stub_claude_kills
start "$KILLED" >/dev/null
if run_worker "$KILLED"; then RC=0; else RC=$?; fi
assert_eq "worker really was killed"      "137" "$RC"
assert_eq "turns survive the kill"        "4"   "$(col "$KILLED" turns)"
assert_eq "cost survives the kill"        "yes" "$(col "$KILLED" "CASE WHEN cost > 0 THEN 'yes' ELSE 'no' END")"
assert_eq "narrative is missing"          ""    "$(col "$KILLED" description)"

echo "== trivial session, narrative skipped on purpose =="
stub_claude_answers
start "$TRIVIAL" >/dev/null
run_worker "$TRIVIAL"
assert_eq "trivial session is processed"  "1"   "$(col "$TRIVIAL" turns)"
assert_eq "trivial session has no narrative" "" "$(col "$TRIVIAL" description)"

echo "== only the killed session is reported, and backfill clears it =="
# A worker may still be running: nothing is reported until the row goes stale.
assert_eq "recent unfinished row not reported" "0" "$(note_count "$(start probe-0)")"
sqlite3 "$DB" "UPDATE sessions SET created_at = datetime('now', '-3 hours') WHERE session_id='$KILLED';"
assert_eq "session-start reports 1"       "1"   "$(note_count "$(start probe-1)")"
bash "$SCRIPT_DIR/backfill-sessions.sh" >/dev/null
assert_eq "backfill writes the narrative" "yes" "$(col "$KILLED" "CASE WHEN description LIKE '%Answered.%' THEN 'yes' ELSE 'no' END")"
assert_eq "backfill keeps the project name" "yes" "$(col "$KILLED" "CASE WHEN name LIKE '[my-app] %' THEN 'yes' ELSE 'no' END")"
assert_eq "session-start reports nothing" "0"   "$(note_count "$(start probe-2)")"

echo ""
if [ "$FAILS" -eq 0 ]; then
  echo "test-unprocessed: ALL PASS"
else
  echo "test-unprocessed: $FAILS FAILURE(S)"; exit 1
fi
