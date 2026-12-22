#!/usr/bin/env bash
# =============================================================================
# test-concurrent-writes.sh — sessions ending together are all kept  [TEST]
#
# WHAT IT TESTS:  a write that meets a locked DB waits for the lock instead of
#                 failing with "database is locked" and losing the session.
# HOW IT STAYS HERMETIC:
#                 LOGBOOK_DATA_DIR points at a throwaway dir (own DB).
# HOW TO RUN:     `bash scripts/tests/test-concurrent-writes.sh`
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"   # repo scripts/

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export LOGBOOK_DATA_DIR="$TMP/data"

source "$SCRIPT_DIR/config.sh"
source "$SCRIPT_DIR/lib/sessions-db.sh"
init_sessions_db

# Hold the write lock for a second, as another session's worker would.
mkfifo "$TMP/hold"
command sqlite3 "$DB_PATH" < "$TMP/hold" > "$TMP/holder.out" &
exec 3> "$TMP/hold"
echo "BEGIN IMMEDIATE; SELECT 'locked';" >&3
until grep -q locked "$TMP/holder.out"; do sleep 0.05; done
( sleep 1; echo "COMMIT;" ) >&3 &
exec 3>&-

db_insert_session "waits-for-lock" "my-app" "2020-01-01" "main" 2>"$TMP/err" || true
wait

COUNT=$(sqlite3 "$DB_PATH" "SELECT count(*) FROM sessions WHERE session_id = 'waits-for-lock';")
if [ "$COUNT" = 1 ]; then
  echo "  PASS: a write waits for a locked DB"
else
  echo "  FAIL: the session was lost: $(cat "$TMP/err")"
  exit 1
fi
