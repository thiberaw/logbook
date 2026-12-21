#!/usr/bin/env bash
# =============================================================================
# test-fetch-articles.sh — Hacker News search in fetch-articles.sh  [TEST]
#
# WHAT IT TESTS:  each phrase is searched separately (Algolia has no OR), results
#                 are merged without duplicates and ordered by votes, one failed
#                 search does not lose the others, and newsletters come first.
# HOW IT STAYS HERMETIC: throwaway LOGBOOK_DATA_DIR, only the `hn` and
#                 `addyo` sources enabled, `curl` stubbed on PATH.
# HOW TO RUN:     `bash scripts/tests/test-fetch-articles.sh`
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export LOGBOOK_DATA_DIR="$TMP/data" LOGBOOK_ARTICLE_SOURCES="hn,addyo" CURL_LOG="$TMP/curl.log"
CACHE="$LOGBOOK_DATA_DIR/.state/articles-cache.json"
mkdir -p "$LOGBOOK_DATA_DIR/.state" "$TMP/bin"

FAILS=0
assert_eq() {  # <name> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "  PASS: $1"
  else echo "  FAIL: $1 (expected '$2', got '$3')"; FAILS=$((FAILS + 1)); fi
}

# "agentic coding" fails; the other two overlap on one URL.
cat > "$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CURL_LOG"
hit() { printf '{"title":"%s","url":"https://example.com/%s","objectID":"1","created_at":"2026-01-01T00:00:00Z","points":%s}' "$1" "$1" "$2"; }
case "$*" in
  *"query=claude code"*)    echo "{\"hits\":[$(hit a-low 6),$(hit shared 20)]}" ;;
  *"query=ai coding"*)      echo "{\"hits\":[$(hit shared 20),$(hit z-top 90)]}" ;;
  *"query=agentic coding"*) exit 28 ;;
  *addyo*) echo "<rss><channel><item><title>newsletter on coding agents</title><link>https://example.com/n</link><pubDate>$(date -R)</pubDate></item></channel></rss>" ;;
esac
STUB
chmod +x "$TMP/bin/curl"

echo "== phrases searched separately, merged, most-voted first =="
PATH="$TMP/bin:$PATH" bash "$SCRIPT_DIR/lib/fetch-articles.sh" >/dev/null 2>&1

assert_eq "one search per phrase"  "3" "$(grep -c "query=" "$CURL_LOG")"
assert_eq "no OR in any search"    "0" "$(grep -c ' OR ' "$CURL_LOG" || true)"
assert_eq "every search is title-only with a vote minimum" "3" \
  "$(grep -c 'points>=[0-9].*restrictSearchableAttributes=title\|restrictSearchableAttributes=title.*points>=[0-9]' "$CURL_LOG")"
assert_eq "newsletter first, then HN merged and ordered by votes" "newsletter on coding agents z-top shared a-low" \
  "$(jq -r '[.articles[].title] | join(" ")' "$CACHE")"

echo ""
if [ "$FAILS" -eq 0 ]; then echo "ALL PASS (test-fetch-articles.sh)"
else echo "FAILED: $FAILS assertion(s) (test-fetch-articles.sh)"; exit 1; fi
