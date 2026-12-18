#!/bin/bash
# Shared helpers for the SessionStart hook and the watcher. Sourced, not run.
# bash 3.2 compatible (macOS /bin/bash): no associative arrays.
#
# Forges other than github.com are declared in a config file, one per line:
#   forgejo <host> <api base URL> <command that prints a token>
#   alias   <host as it appears in git remotes or URLs> <configured host>
# e.g.
#   forgejo git.example.com https://git.example.com/api/v1 printf 'protocol=https\nhost=git.example.com\n\n' | git credential fill | sed -n 's/^password=//p'
#   alias   git.internal:3000 git.example.com
# Without the file, everything is GitHub through gh, as before.

PR_WATCH_CONFIG="${PR_WATCH_CONFIG:-$HOME/.config/claude-pr-watch/forges}"
PR_WATCH_DIR="${PR_WATCH_DIR:-${TMPDIR:-/tmp}/claude-pr-watch}"

# Config lines of one kind, comments and blanks dropped.
config_lines() {
  [ -f "$PR_WATCH_CONFIG" ] || return 0
  sed -e 's/^[[:space:]]*//' -e '/^#/d' -e '/^$/d' "$PR_WATCH_CONFIG" | awk -v k="$1" '$1 == k'
}

has_forgejo() { [ -n "$(config_lines forgejo)" ]; }

# A host as written in a URL or remote -> the configured forgejo host, or nothing.
forgejo_host() {
  h=$(printf '%s' "$1" | tr 'A-Z' 'a-z')
  a=$(config_lines alias | awk -v h="$h" 'tolower($2) == h {print tolower($3); exit}')
  [ -n "$a" ] && h=$a
  config_lines forgejo | awk -v h="$h" 'tolower($2) == h {print tolower($2); exit}'
}

forgejo_api() { config_lines forgejo | awk -v h="$1" 'tolower($2) == h {print $3; exit}'; }

# The token for a configured forgejo host: the rest of its line, run by sh.
forgejo_token() {
  cmd=$(config_lines forgejo | awk -v h="$1" 'tolower($2) == h {$1 = $2 = $3 = ""; sub(/^ +/, ""); print; exit}')
  [ -n "$cmd" ] && sh -c "$cmd" 2>/dev/null </dev/null | head -n 1 | tr -d '\r\n'
}

# GET a forgejo API path (after the API base) with a token. Prints the body;
# fails on a network error or a non-2xx answer.
forgejo_get() {
  fg_host=$1 fg_path=$2 fg_token=$3
  fg_api=$(forgejo_api "$fg_host")
  [ -n "$fg_api" ] || return 1
  curl -sf -m 20 -H "Authorization: token $fg_token" -H 'Accept: application/json' "$fg_api/$fg_path"
}

# Turn one watchlist line into a key: owner/repo#N (GitHub) or host/owner/repo#N (forgejo).
# Unknown hosts and junk print nothing.
normalize_key() {
  line=$(printf '%s' "$1" | tr -d ' \r')
  case "$line" in
    https://github.com/*/pull/*|http://github.com/*/pull/*)
      printf '%s\n' "$line" | sed -nE 's|^https?://github\.com/([^/]+)/([^/]+)/pull/([0-9]+).*|\1/\2#\3|p' ;;
    http://*|https://*)
      h=$(printf '%s' "$line" | sed -nE 's|^https?://([^/]+)/.*|\1|p')
      fh=$(forgejo_host "$h")
      [ -n "$fh" ] && printf '%s\n' "$line" | sed -nE "s|^https?://[^/]+/([^/]+)/([^/]+)/pulls/([0-9]+).*|$fh/\1/\2#\3|p" ;;
    */*/*#*)
      h=${line%%/*}; rest=${line#*/}
      fh=$(forgejo_host "$h")
      [ -n "$fh" ] && printf '%s\n' "$fh/$rest" | grep -E '^[^/ ]+/[^/ ]+/[^/# ]+#[0-9]+$' ;;
    */*#*)
      printf '%s\n' "$line" | grep -E '^[^/ ]+/[^/# ]+#[0-9]+$' ;;
  esac
}

# The web link for a key.
key_url() {
  k=$1 num=${1##*#} repo=${1%#*}
  case "$repo" in
    */*/*) echo "https://${repo%%/*}/${repo#*/}/pulls/$num" ;;
    *) echo "https://github.com/$repo/pull/$num" ;;
  esac
}

# Nearest ancestor that is the claude process (the hook and the plugin monitor
# both run under it, so it ties a monitor to its session's watchlist).
claude_ancestor() {
  ca_pid=$1
  while [ -n "$ca_pid" ] && [ "$ca_pid" != "1" ] && [ "$ca_pid" != "0" ]; do
    ca_cmd=$(ps -p "$ca_pid" -o comm= 2>/dev/null | tr -d ' ')
    [ -z "$ca_cmd" ] && return 1
    case "$(basename "$ca_cmd")" in claude*|node*) echo "$ca_pid"; return 0 ;; esac
    ca_pid=$(ps -p "$ca_pid" -o ppid= 2>/dev/null | tr -d ' ')
  done
  return 1
}
