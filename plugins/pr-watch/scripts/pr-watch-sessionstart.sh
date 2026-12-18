#!/bin/bash
# SessionStart hook: give this session its watchlist and tell Claude how to use it.
# Creates a deterministic per-session watchlist (keyed by session_id from the
# hook's stdin JSON) so isolation never depends on the model picking a good
# path. Resumed sessions keep the same id, so their watchlist survives.
# Points the plugin monitor at it: the watcher finds the same claude process
# above itself and reads "$PR_WATCH_DIR/claude-<pid>.current" every cycle.
# Also seeds the watchlist with the current branch's open PR, if any.
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
. "$SCRIPT_DIR/lib.sh"

HAVE_GH=0
command -v gh >/dev/null 2>&1 && HAVE_GH=1
if ! command -v jq >/dev/null 2>&1 || { [ "$HAVE_GH" = 0 ] && ! has_forgejo; }; then
  cat <<EOF
{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"The pr-watch plugin is installed but can't watch anything: it needs jq, plus the gh CLI (authenticated) for GitHub or a Forgejo host in $PR_WATCH_CONFIG. If the user asks about PR watching, tell them that."}}
EOF
  exit 0
fi

INPUT=$(cat)
SESSION_ID=$(printf '%s' "$INPUT" | jq -r '.session_id // empty' 2>/dev/null | tr -cd 'A-Za-z0-9_-')
[ -z "$SESSION_ID" ] && SESSION_ID="fallback-$$-$(date +%s)"
mkdir -p "$PR_WATCH_DIR"
LIST="$PR_WATCH_DIR/$SESSION_ID.watchlist"
touch "$LIST"
find "$PR_WATCH_DIR" \( -name '*.watchlist' -o -name 'claude-*.current' \) -mtime +14 -delete 2>/dev/null

ANC=$(claude_ancestor $$)
[ -n "$ANC" ] && printf '%s\n' "$LIST" > "$PR_WATCH_DIR/claude-$ANC.current"

SEED=""
BRANCH=$(git branch --show-current 2>/dev/null)
REMOTE=$(git remote get-url origin 2>/dev/null)
BRANCH_PR=""
if [ -n "$BRANCH" ] && [ -n "$REMOTE" ]; then
  # host and owner/repo from https://[user@]host/owner/repo(.git) or [ssh://]git@host[:port]/owner/repo
  RHOST=$(printf '%s' "$REMOTE" | sed -nE 's#^[a-z+]+://([^@/]+@)?([^/]+)/.*#\2#p; s#^[^@/:]+@([^:/]+):[^/].*#\1#p' | head -n 1)
  RPATH=$(printf '%s' "$REMOTE" | sed -nE 's#^[a-z+]+://[^/]+/(.*)#\1#p; s#^[^@/:]+@[^:/]+:([^/].*)#\1#p' | head -n 1 | sed -E 's#\.git$##; s#/$##')
  FHOST=$(forgejo_host "$RHOST")
  [ -z "$FHOST" ] && FHOST=$(forgejo_host "${RHOST%%:*}")
  if [ -n "$FHOST" ]; then
    BRANCH_PR=$(forgejo_get "$FHOST" "repos/$RPATH/pulls?state=open&limit=50" "$(forgejo_token "$FHOST")" 2>/dev/null \
      | jq -r --arg b "$BRANCH" '[.[] | select(.head.ref == $b)][0].html_url // empty' 2>/dev/null)
  elif [ "$HAVE_GH" = 1 ]; then
    BRANCH_PR=$(gh pr list --head "$BRANCH" --state open --json url --jq '.[0].url // empty' 2>/dev/null </dev/null)
  fi
fi
if [ -n "$BRANCH_PR" ]; then
  echo "$BRANCH_PR" >> "$LIST"
  SEED=" The current branch's open PR ($BRANCH_PR) is already on it."
fi

FORGES="GitHub ('owner/repo#123' or the PR URL)"
if has_forgejo; then
  FORGES="$FORGES, and Forgejo on $(config_lines forgejo | awk '{print $2}' | paste -sd, - | sed 's/,/, /g') (the PR's URL, e.g. https://<host>/owner/repo/pulls/123)"
  [ "$HAVE_GH" = 0 ] && FORGES="Forgejo on $(config_lines forgejo | awk '{print $2}' | paste -sd, - | sed 's/,/, /g') (the PR's URL, e.g. https://<host>/owner/repo/pulls/123)"
fi

cat <<EOF
{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"The pr-watch plugin is installed. Its watcher runs as a plugin monitor for this whole session; you don't start it. This session's watchlist file is $LIST (already created; unique to this session).$SEED It watches PRs on $FORGES. REGISTRATION (trigger-happy by design): whenever a specific PR comes up in this session — you open one, the user links or mentions one, you review/check/discuss one, or you notice the current branch has one — append a line (the PR's URL) to that watchlist via Bash. WHEN YOU OPEN A PR, give the user its link in your reply, and register it. The watcher re-reads the file each cycle (about a minute), dedupes, and drops merged/closed PRs automatically; MERGED and CLOSED events carry the link. TRIAGE arriving events agentically. COMMENTS events are grouped per PR with a count, but snippets are truncated and more comments may be in flight — before acting on one, fetch ALL recent comments and reviews on that PR (gh api for GitHub; the Forgejo API or tools for Forgejo) so you respond to the complete set, not just the snippet. Human review comments deserve a drafted reply; comments addressed to claude deserve an answer; the user's OWN comments on a watched PR are actionable input, not self-noise — people drive changes by reviewing their own PRs, so treat them as requests to you and address/implement them; red CI and merges are always worth surfacing (after a merge, update your local base branch before further work on it); stay quiet on deploy-preview bots, re-announced resolved findings, and green<->pending CI flips while the user is actively pushing."}}
EOF
