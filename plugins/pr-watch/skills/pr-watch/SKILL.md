---
description: Register a PR with the session-scoped PR watcher (GitHub or Forgejo), or arm it by hand where its plugin monitor isn't running. Use when the user asks to watch a PR, or if the watcher was stopped and should be restarted.
---

# Session-scoped PR watcher

The watcher monitors only the PRs **this session registers** — not all of the user's open PRs. Events (new comments, CI transitions, merges/closes) arrive as notifications in this session.

## Arming

The plugin's monitor runs the watcher for the whole session and follows the watchlist the session-start hook named, so usually there is nothing to arm: just register PRs (below). Arm by hand only when that monitor isn't running (for example with `claude -p`, where plugin monitors don't start):

1. If a monitor or Monitor running `watch-pr-activity.sh` is already active in this session, don't arm another — just register PRs (below).
2. Check dependencies: `jq`, plus `gh` (authenticated) for GitHub or a Forgejo host in `~/.config/claude-pr-watch/forges`. If missing, tell the user and stop.
3. Use the per-session watchlist path from the session-start hook context if present; otherwise create an empty file in your scratchpad.
4. Call the Monitor tool with:
   - `command`: `WATCH_LIST=<absolute watchlist path> bash "${CLAUDE_PLUGIN_ROOT}/scripts/watch-pr-activity.sh"`
   - `description`: `PR activity on session-registered PRs`
   - `persistent`: `true` if your Monitor tool offers it; otherwise the longest `timeout_ms` it allows, re-armed with the same command when it expires

## Registering PRs — be trigger-happy

Append a line (the PR URL, or `owner/repo#123` for GitHub) to the watchlist whenever a specific PR comes up. When you open a PR, give the user its link too:

- you open or update a PR
- the user links, mentions, or asks about one
- you review one, check its CI, or discuss it
- the current branch has an open PR

The watcher re-reads the file every cycle: registration takes effect within one interval, duplicates are deduped, and merged/closed PRs are dropped automatically (a `WATCHING:` confirmation event fires once per new PR).

## Handling events

Triage agentically — surface and act on what matters, stay quiet on noise:

- **Always surface**: red CI, merges/closes, human review comments (draft a reply where sensible), any comment addressed to Claude, and the user's own comments — people drive changes by reviewing their own PRs, so treat those as change requests, never skip them as self-noise. Before acting on a COMMENTS event, fetch ALL recent comments on that PR — event snippets are truncated and more may be in flight.
- **Stay quiet on**: deploy-preview bot posts, bots re-announcing resolved findings, repeated green↔pending CI flips while the user is actively pushing (mention once, then only report terminal changes).

## Tuning

Env vars: `WATCH_INTERVAL` (poll seconds, default 60), `WATCH_STATE_DIR` (pre-seeded state), `WATCH_MAX_CYCLES` (testing). The comment stream is deliberately unfiltered — filtering is the consuming session's job.
