#!/bin/bash
# Watch a session-registered list of PRs and emit one line per event on stdout
# (consumed by a Claude Code plugin monitor, or a Monitor tool call):
#   WATCHING — a PR was added to the watchlist (confirmation, emitted once)
#   COMMENTS — new comments and reviews, grouped per PR per cycle with a
#              count (unfiltered snippets; the consuming Claude session
#              should fetch the full comments before acting)
#   CI       — a PR's checks changed (passing/failing/pending/no-checks)
#   MERGED / CLOSED — the PR's state changed (watching then stops)
#
# PRs live on GitHub (through gh) or on a Forgejo/Gitea host declared in the
# config file (see lib.sh). One PR per watchlist line, any of:
#   owner/repo#123                              (GitHub)
#   https://github.com/owner/repo/pull/123
#   host/owner/repo#123                         (a configured forgejo host)
#   https://host/owner/repo/pulls/123
# The file is re-read every cycle, so appending a line starts watching that PR
# within one interval — no restart needed. Duplicates are fine.
#
# The watchlist: WATCH_LIST, or else the one the SessionStart hook named for
# the claude process this runs under (the plugin monitor's way).
#
# Env overrides (for testing): WATCH_INTERVAL, WATCH_MAX_CYCLES (0 = forever),
# WATCH_STATE_DIR (pre-seeded state diffs on the first cycle).
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SCRIPT_DIR/lib.sh"

INTERVAL="${WATCH_INTERVAL:-60}"
MAX_CYCLES="${WATCH_MAX_CYCLES:-0}"

POINTER=""
if [ -n "${WATCH_LIST:-}" ]; then
  LIST=$WATCH_LIST
  LOCK="$LIST.lock"
else
  ANC=$(claude_ancestor $$) || {
    echo "pr-watch: WATCH_LIST is unset and no claude process is above this one — nothing to watch."
    exit 0
  }
  mkdir -p "$PR_WATCH_DIR"
  POINTER="$PR_WATCH_DIR/claude-$ANC.current"
  LIST=""
  LOCK="$PR_WATCH_DIR/claude-$ANC.lock"
fi
# The watchlist now: a /clear gives the session a new one, so re-read the pointer.
current_list() {
  if [ -n "$POINTER" ]; then head -n 1 "$POINTER" 2>/dev/null; else echo "$LIST"; fi
}

STATE_DIR="${WATCH_STATE_DIR:-}"
CLEANUP=0
if [ -z "$STATE_DIR" ]; then
  STATE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pr-watch.XXXXXX") || exit 1
  CLEANUP=1
else
  mkdir -p "$STATE_DIR"
fi
trap '[ "$CLEANUP" = 1 ] && rm -rf "$STATE_DIR"' EXIT

PREV="$STATE_DIR/prev.tsv"   # lines: key <TAB> state <TAB> ci <TAB> title
CUR="$STATE_DIR/cur.tsv"
DONE="$STATE_DIR/done.keys"  # merged/closed keys — skipped on every later cycle
[ -f "$PREV" ] || : > "$PREV"   # an empty baseline: PRs seen on the first cycle get WATCHING too
touch "$DONE"
TAB=$(printf '\t')

# Singleton per watchlist (or per claude process, for the plugin monitor): /clear
# re-fires the SessionStart hook while the old watcher is still running, and a
# plugin reload restarts monitors, so a duplicate watcher may start. The lock
# makes that harmless — the newcomer sees a live owner and exits immediately.
if ! ( set -C; echo $$ > "$LOCK" ) 2>/dev/null; then
  owner=$(cat "$LOCK" 2>/dev/null)
  if [ -n "$owner" ] && ps -p "$owner" -o command= 2>/dev/null | grep -q watch-pr-activity; then
    echo "DUPLICATE: a watcher (pid $owner) is already active for this watchlist — exiting; events continue from the existing one."
    exit 0
  fi
  rm -f "$LOCK"
  # Can't create a lock (e.g. unwritable dir): run unlocked rather than not at all.
  ( set -C; echo $$ > "$LOCK" ) 2>/dev/null || LOCK=""
fi
trap '[ "$CLEANUP" = 1 ] && rm -rf "$STATE_DIR"; [ -n "$LOCK" ] && rm -f "$LOCK"' EXIT
trap 'exit 0' TERM   # superseded watchers stop cleanly, not as failures

# /clear hands the SAME session process a NEW session_id — new watchlist, new
# lock — so the per-watchlist lock can't see the pre-clear watcher. Supersede
# instead: stop any other watcher descended from the same claude session
# process (newest wins). Watchers of other sessions have different ancestors
# and are left alone. (The plugin monitor follows the pointer instead.)
if [ -z "$POINTER" ]; then
  MY_ANC=$(claude_ancestor $$)
  if [ -n "$MY_ANC" ]; then
    for opid in $(ps ax -o pid=,command= | awk '$2 == "bash" && $3 ~ /watch-pr-activity/ {print $1}'); do
      [ "$opid" = "$$" ] && continue
      oanc=$(claude_ancestor "$opid") || continue
      if [ "$oanc" = "$MY_ANC" ]; then
        kill "$opid" 2>/dev/null && echo "SUPERSEDED: stopped an older watcher (pid $opid) from before a /clear of this session."
      fi
    done
  fi
fi

# Emits TSV: key <TAB> author[ on path] <TAB> snippet — aggregated per PR below.
# Forgejo leaves issue_url empty on a pull request's comments.
COMMENT_FILTER='
  .[]
  | ((if (.issue_url // "") != "" then .issue_url else .pull_request_url end) | capture("/(?<n>[0-9]+)$").n) as $n
  | select(($numlist | split(",")) | index($n))
  | select(.created_at > $last)
  | "\($repo)#\($n)\t\(.user.login)\(if .path then " on \(.path)" else "" end)\t\((.body // "") | gsub("[\\r\\n\\t]+"; " ") | .[0:120])"
'

# Forgejo reviews of one PR: approvals and requested changes carry no comment.
REVIEW_FILTER='
  .[]
  | select(.state != "PENDING")
  | select((.submitted_at // "") > $last)
  | "\($key)\t\(.user.login) (\(.state | ascii_downcase | gsub("_"; " ")))\t\((.body // "") | gsub("[\\r\\n\\t]+"; " ") | .[0:120])"
'

PR_FILTER='
  ([.statusCheckRollup[]? | (.conclusion // .state // .status // "PENDING") | ascii_upcase]) as $s
  | (if ($s | length) == 0 then "no-checks"
     elif ($s | any(. == "FAILURE" or . == "ERROR" or . == "TIMED_OUT" or . == "CANCELLED" or . == "STARTUP_FAILURE")) then "failing"
     elif ($s | any(. == "PENDING" or . == "IN_PROGRESS" or . == "QUEUED" or . == "EXPECTED" or . == "WAITING" or . == "ACTION_REQUIRED" or . == "REQUESTED")) then "pending"
     else "passing" end) as $ci
  | "\($key)\t\(.state)\t\($ci)\t\(.title | gsub("[\\r\\n\\t]+"; " "))"
'

# A forgejo PR, as a PR_FILTER line: the pull, then its head commit's combined status.
forgejo_pr_line() {
  fk=$1 fhost=${1%%/*} frest=${1#*/}
  frepo=${frest%#*} fnum=${1##*#}
  ftok=$(token_for "$fhost")
  fpr=$(forgejo_get "$fhost" "repos/$frepo/pulls/$fnum" "$ftok") || return 1
  fsha=$(printf '%s' "$fpr" | jq -r '.head.sha // empty')
  [ -n "$fsha" ] || return 1
  fst=$(forgejo_get "$fhost" "repos/$frepo/commits/$fsha/status" "$ftok") || return 1
  printf '%s' "$fpr" | jq -r --arg key "$fk" --argjson st "$fst" '
    (if .merged then "MERGED" elif .state == "open" then "OPEN" else "CLOSED" end) as $state
    | (if ($st.total_count // 0) == 0 then "no-checks"
       elif ($st.state == "failure" or $st.state == "error") then "failing"
       elif $st.state == "pending" then "pending"
       else "passing" end) as $ci
    | "\($key)\t\($state)\t\($ci)\t\(.title | gsub("[\\r\\n\\t]+"; " "))"'
}

# Tokens are read once per cycle, for the forgejo hosts being watched.
HOST_TOKENS=""
token_for() { printf '%s\n' "$HOST_TOKENS" | awk -v h="$1" '$1 == h {print $2; exit}'; }

# key -> link, for the events that name a PR.
URL_AWK='function url(k,  a, p) { split(k, a, "#"); if (split(a[1], p, "/") == 3) return "https://" p[1] "/" p[2] "/" p[3] "/pulls/" a[2]; return "https://github.com/" a[1] "/pull/" a[2] }'

cycle=0
last=$(date -u +%Y-%m-%dT%H:%M:%SZ)

while true; do
  [ "$cycle" -gt 0 ] && sleep "$INTERVAL"
  cycle=$((cycle + 1))
  now=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  # Normalize the watchlist (URLs -> keys), dedupe, drop finished PRs.
  keys=""
  list=$(current_list)
  if [ -n "$list" ] && [ -f "$list" ]; then
    keys=$(while IFS= read -r line || [ -n "$line" ]; do normalize_key "$line"; done < "$list" \
      | sort -u | grep -vxF -f "$DONE" || true)
  fi
  if [ -z "$keys" ]; then
    [ "$MAX_CYCLES" != 0 ] && [ "$cycle" -ge "$MAX_CYCLES" ] && exit 0
    continue
  fi

  HOST_TOKENS=""
  for host in $(printf '%s\n' $keys | awk -F'#' '{n = split($1, p, "/"); if (n == 3) print p[1]}' | sort -u); do
    HOST_TOKENS="$HOST_TOKENS
$host $(forgejo_token "$host")"
  done

  : > "$CUR"
  for key in $keys; do
    repo=${key%#*}
    num=${key##*#}
    case "$repo" in
      */*/*) line=$(forgejo_pr_line "$key") ;;
      *) line=$(gh pr view "$num" --repo "$repo" --json state,title,statusCheckRollup 2>/dev/null </dev/null \
           | jq -r --arg key "$key" "$PR_FILTER") ;;
    esac
    if [ -n "$line" ]; then
      printf '%s\n' "$line" >> "$CUR"
    else
      awk -F'\t' -v k="$key" '$1 == k' "$PREV" 2>/dev/null >> "$CUR"   # transient fetch failure: carry forward
    fi
  done
  sort -o "$CUR" "$CUR"

  if [ -f "$PREV" ]; then
    JOINED="$STATE_DIR/joined.tsv"   # key, prev-state, prev-ci, prev-title, cur-state, cur-ci, cur-title
    join -t "$TAB" -j 1 "$PREV" "$CUR" 2>/dev/null > "$JOINED"

    # Newly watched PRs (in cur, not prev)
    join -t "$TAB" -j 1 -v 2 "$PREV" "$CUR" 2>/dev/null \
      | awk -F'\t' "$URL_AWK"' {printf "WATCHING: %s — %s (%s, CI: %s) %s\n", $1, $4, tolower($2), $3, url($1)}'

    # State transitions and CI changes
    awk -F'\t' "$URL_AWK"'
                $2 == "OPEN" && $5 == "MERGED" {printf "MERGED: %s — %s %s\n", $1, $7, url($1)}
                $2 == "OPEN" && $5 == "CLOSED" {printf "CLOSED without merge: %s — %s %s\n", $1, $7, url($1)}
                $2 == "OPEN" && $5 == "OPEN" && $3 != $6 {printf "CI: %s — now %s (was %s) — %s\n", $1, $6, $3, $7}' "$JOINED"

    # New comments, per repo, only on still-open PRs — collected first, then
    # emitted as ONE event line per PR so a burst of review comments can't
    # split across notifications.
    COLLECTED="$STATE_DIR/comments.tsv"
    : > "$COLLECTED"
    for repo in $(printf '%s\n' $keys | sed 's|#.*||' | sort -u); do
      nums=$(awk -F'\t' -v r="$repo" '$2 == "OPEN" {split($1, a, "#"); if (a[1] == r) print a[2]}' "$CUR" | paste -sd, -)
      [ -z "$nums" ] && continue
      case "$repo" in
        */*/*)
          host=${repo%%/*}
          tok=$(token_for "$host")
          forgejo_get "$host" "repos/${repo#*/}/issues/comments?since=$last&limit=50" "$tok" \
            | jq -r --arg numlist "$nums" --arg repo "$repo" --arg last "$last" "$COMMENT_FILTER" >> "$COLLECTED" \
            || true
          for n in $(printf '%s' "$nums" | tr ',' ' '); do
            forgejo_get "$host" "repos/${repo#*/}/pulls/$n/reviews" "$tok" \
              | jq -r --arg key "$repo#$n" --arg last "$last" "$REVIEW_FILTER" >> "$COLLECTED" \
              || true
          done ;;
        *)
          for kind in issues pulls; do
            gh api "repos/$repo/$kind/comments?since=$last&per_page=100" 2>/dev/null </dev/null \
              | jq -r --arg numlist "$nums" --arg repo "$repo" --arg last "$last" "$COMMENT_FILTER" >> "$COLLECTED" \
              || true
          done ;;
      esac
    done
    awk -F'\t' '
      { c[$1]++; if (t[$1] != "") t[$1] = t[$1] " ¦ "; t[$1] = t[$1] $2 ": " $3 }
      END { for (k in c) printf "COMMENTS %s — %d new: %s\n", k, c[k], substr(t[k], 1, 500) }
    ' "$COLLECTED"
  fi

  # Anything not OPEN is finished: skip it on all later cycles.
  awk -F'\t' '$2 != "OPEN" {print $1}' "$CUR" >> "$DONE"
  sort -u -o "$DONE" "$DONE"

  cp "$CUR" "$PREV"
  last=$now
  [ "$MAX_CYCLES" != 0 ] && [ "$cycle" -ge "$MAX_CYCLES" ] && exit 0
done
