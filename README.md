# claude-pr-watch

> A fork of [RobHannay/claude-pr-watch](https://github.com/RobHannay/claude-pr-watch) that also watches PRs on Forgejo (and Gitea), and runs its watcher as a plugin monitor.

Live GitHub and Forgejo PR watching **inside your Claude Code session**. Each session registers the PRs it actually touches — ones you open, link, review, or discuss — and a background monitor pushes their events into the running session. Claude wakes on each one, with your full working context, and triages:

- 💬 **Comments** — new issue/inline comments, grouped into one event per PR per cycle with a count (a five-comment review arrives as one event saying five). Claude drafts replies to human review comments, treats your own comments as change requests (reviewing your own PR is a great way to drive Claude), answers anything addressed to it, and quietly ignores bot noise.
- 🚦 **CI transitions** — passing / failing / pending (red is always surfaced; green↔pending flapping while you push is self-throttled)
- 🎉 **Merges and closes** — detected from PR state, then the PR drops off the watchlist automatically
- 👀 **WATCHING confirmations** — one event when a PR joins the list

The watcher runs as a [plugin monitor](https://code.claude.com/docs/en/plugins/components#monitors) for the whole session. A `SessionStart` hook gives each session its own watchlist and tells Claude to register PRs liberally as they come up, and to give you the link of any PR it opens. It also checks whether your current branch has an open PR (`gh pr list --head`, or the Forgejo API for a Forgejo remote) and seeds the watchlist with it — so the PR you're working on is watched from the first minute, zero-touch.

## Why session-scoped?

Watching *all* your open PRs sounds nice and is mostly noise: with dozens of PRs across repos you drown in bot chatter and CI flaps from work you're not thinking about. Scoping to the PRs this session has interacted with keeps events relevant to what you and Claude are actually doing. It also avoids GitHub's flaky search index entirely — the watcher only ever does direct PR lookups.

## Why this instead of the GitHub App / webhooks?

Nothing event-driven can reach a local process, and the GitHub App responds on GitHub with fresh context. This plugin is the "push into the session that has my context" equivalent: polling under the hood (60s, a few API calls per cycle), push from the session's perspective.

## Requirements

- [`gh`](https://cli.github.com) CLI, authenticated (`gh auth status`), for GitHub PRs
- a config line per Forgejo or Gitea host, for theirs (below)
- `jq` and `curl`
- macOS or Linux (the script is bash-3.2 compatible)

## Install

In Claude Code:

```
/plugin marketplace add Serisium/claude-pr-watch
/plugin install pr-watch@claude-pr-watch
```

## Forgejo and Gitea

Declare each host in `~/.config/claude-pr-watch/forges` (or the file `PR_WATCH_CONFIG` names):

```
# kind    host              API base                         token command (run by sh)
forgejo   git.example.com   https://git.example.com/api/v1   printf 'protocol=https\nhost=git.example.com\n\n' | git credential fill | sed -n 's/^password=//p'
# hosts in git remotes or URLs that are the same instance
alias     git.internal:3000 git.example.com
```

The token command prints a token that can read the repositories and their pull requests (`read:repository`, `read:issue`). A PR is registered by its web link (`https://git.example.com/owner/repo/pulls/12`) or as `git.example.com/owner/repo#12`. CI is the head commit's combined status, which Forgejo Actions reports. Reviews (approved, changes requested, comments) arrive as COMMENTS events. Without the file, the plugin is GitHub-only, as upstream.

## Usage

- It just runs: mention a PR, open a PR, review a PR — Claude registers it, and its events appear in your session as they happen.
- Ask Claude to "watch this PR" / "watch MetaviewAI/web-app#1234" to register one explicitly.
- `/pr-watch` — register a PR, or arm the watcher by hand where plugin monitors don't run (e.g. `claude -p`).
- Each session gets its own watchlist (`$TMPDIR/claude-pr-watch/<session-id>.watchlist`, created by the hook) — sessions never see each other's PRs, and a resumed session keeps its list. It's a plain text file (one `owner/repo#num` or PR URL per line), re-read every cycle — you can edit it yourself.

## Tuning

Environment variables read by `scripts/watch-pr-activity.sh`:

| Var | Default | Purpose |
| --- | --- | --- |
| `WATCH_LIST` | the session's | Path to the watchlist file; unset, the watcher follows the one the hook made for its session |
| `PR_WATCH_CONFIG` | `~/.config/claude-pr-watch/forges` | Forgejo/Gitea hosts |
| `PR_WATCH_DIR` | `$TMPDIR/claude-pr-watch` | Watchlists and the per-session pointers |
| `WATCH_INTERVAL` | `60` | Poll interval in seconds |
| `WATCH_STATE_DIR` | temp dir | Persistent state dir (pre-seeded state diffs on the first cycle) |
| `WATCH_MAX_CYCLES` | `0` (forever) | Stop after N cycles — useful for testing |

## Limitations

- **Session-scoped**: nothing watches while no Claude Code session is open. For always-on coverage, pair with the [Claude Code GitHub App](https://code.claude.com/docs/en/github-actions) (`@claude` mentions).
- GitHub: review-level bodies (a bare "LGTM" approval with no comments) use a different API and aren't covered; issue comments and inline review comments are. Forgejo: reviews are covered, inline review comments only through their review.
- Polling: comments/CI can lag up to one interval (~60s).

## License

MIT
