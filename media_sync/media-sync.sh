#!/bin/sh
# media-sync.sh
#
# Keeps a remote server and the local media library in sync, in both directions.
#
# Part of the Media Sync app for Home Assistant.
# Documentation and source: https://github.com/mkerstner/media-sync
#
# DO NOT EDIT THIS COPY. The app rewrites /config/scripts/media-sync.sh every
# time it starts, so any change you make here is lost on the next run. Copy it
# under another name first if you want to customise it.
#
# Every setting below can be overridden from the environment, which is how the
# Media Sync app passes its options in. Run standalone and the defaults apply,
# so the script stays usable from any shell.
#
# Run from anywhere:
#   * inside the Media Sync app            -> syncs directly
#   * HA Core (shell_command/automation)   -> hops into an SSH app
#   * an SSH app terminal (manual)         -> syncs directly
set -eu

usage() {
  cat <<'USAGE'
usage: media-sync.sh [options]

  -n, --dry-run           show what would happen, change nothing
      --scan-only         only look for things to delete, copy nothing
      --pull-only         remote -> local only
      --push-only         local -> remote only
      --yes               assume "yes" to delete confirmations (DANGEROUS)
      --no-delete-check   do not look for things to delete (faster)
      --full              compare everything, even folders the server says
                          have not changed
      --resolve           apply the keep/delete decisions recorded by Home
                          Assistant, then exit
      --force-removal     remove a confirmed folder even when excluded files
                          are still inside it
  -q, --quiet             print totals only
  -v, --verbose           print every file transferred
      --changes           print every file and what changed about it
      --progress          print every file, plus how far along the run is
      --no-hop            internal: we already have rsync here
USAGE
}

# ============================================================================
#  CONFIGURATION
# ============================================================================
# The remote server to synchronize with. REMOTE_BASE is the path the remote
# side of each pair below is relative to; leave it empty for the login's home
# directory. A Hetzner Storage Box, for example, would be reached with
# REMOTE_HOST=<user>.your-storagebox.de, REMOTE_USER=<user>, REMOTE_PORT=23.
REMOTE_USER="${REMOTE_USER:-}"
REMOTE_HOST="${REMOTE_HOST:-}"
REMOTE_PORT="${REMOTE_PORT:-22}"
REMOTE_BASE="${REMOTE_BASE:-}"

# How to reach the remote side: "ssh" drives rsync over SSH, "webdav" drives
# rclone against a WebDAV share such as Nextcloud.
PROTOCOL="${PROTOCOL:-ssh}"
WEBDAV_URL="${WEBDAV_URL:-}"
WEBDAV_USER="${WEBDAV_USER:-}"
WEBDAV_PASS="${WEBDAV_PASS:-}"

# How many WebDAV requests run at once. A share has to be listed one directory
# at a time - the protocol has no recursive form - so this is latency-bound and
# raising it helps more than anything else here. It also loads the server, so
# it is a setting rather than a constant.
WEBDAV_PARALLEL="${WEBDAV_PARALLEL:-16}"

# Speak HTTP/1.1 to a WebDAV share rather than HTTP/2.
#
# Over HTTP/2 every request is a stream on one connection, and a server puts a
# limit on how many streams one connection may carry. Listing a deep tree runs
# to thousands of requests, so the limit is reached and the server sends GOAWAY
# and closes the connection - taking every request still in flight with it:
#
#   http2: server sent GOAWAY and closed the connection; LastStreamID=6623,
#   ErrCode=unknown error code 0xfffffc7a, debug="The user callback function failed"
#
# 0xfffffc7a is -902, which is nghttp2's "callback failure", so this is the
# Apache in front of Nextcloud giving up on the connection rather than rclone
# giving up on a request. Lowering the number of parallel requests does not
# help: the limit counts requests over the life of one connection, not how
# many run at once.
#
# HTTP/1.1 spreads the same work over a pool of connections and recycles them
# as it goes, which is why this is on by default for a protocol whose usual
# server is exactly that Apache.
WEBDAV_HTTP1="${WEBDAV_HTTP1:-1}"

# Skip a folder pair when neither side has changed since it last synced. Only
# meaningful over WebDAV, where finding that out any other way means listing
# the whole tree one directory at a time.
SKIP_UNCHANGED="${SKIP_UNCHANGED:-1}"

# How far to follow the change check down the folder tree before giving up and
# taking a whole subtree. 0 is all-or-nothing at the pair root. Each level
# costs a request per changed folder at that level, and narrows what has to be
# compared afterwards.
CHANGE_DEPTH="${CHANGE_DEPTH:-2}"

MEDIA_DIR="${MEDIA_DIR:-/media}"

# --- what to synchronise ----------------------------------------------------
# One pair per line:
#
#   <label>|<remote subpath>|<local path>|<excludes for this pair>
#
#   remote subpath  relative to REMOTE_BASE; use "." for its root
#   excludes        comma-separated, applied to this pair only
#
SYNC_PAIRS="${SYNC_PAIRS:-
Media|Media|$MEDIA_DIR/Media|
Documents|.|$MEDIA_DIR/Documents|/Media/
}"

# --- folders to include -----------------------------------------------------
# If non-empty, ONLY these top-level folders are synced inside every pair;
# everything else at the pair root is ignored in both directions.
INCLUDE_DIRS="${INCLUDE_DIRS:-}"

# How much rsync prints: quiet, summary, files, changes, progress or debug.
VERBOSITY="${VERBOSITY:-summary}"

# --- never synchronise ------------------------------------------------------
# rsync filter syntax: a leading / anchors the pattern to the pair root,
# otherwise it matches at any depth. A trailing / matches directories only.
EXCLUDE_PATTERNS="${EXCLUDE_PATTERNS:-
.DS_Store
._*
Thumbs.db
desktop.ini
@eaDir/
#recycle/
#snapshot/
lost+found/
.Trash-*/
\$RECYCLE.BIN/
System Volume Information/
*.tmp
*.partial
*.!qB
.stfolder/
.stversions/
.DAV/
}"

# --- transport / bookkeeping ------------------------------------------------
HOP_USER="${HOP_USER:-matthias}"
HOP_HOST="${HOP_HOST:-localhost}"
HOP_PORT="${HOP_PORT:-12488}"

SSH_DIR="${SSH_DIR:-/config/.ssh}"
HOP_KEY="${HOP_KEY:-$SSH_DIR/hass-addon.key}"
REMOTE_KEY="${REMOTE_KEY:-$SSH_DIR/remote.key}"
KNOWN_HOSTS="${KNOWN_HOSTS:-$SSH_DIR/known_hosts}"

STATE_DIR="${STATE_DIR:-/config/media_sync}"
STATE_FILE="${STATE_FILE:-$STATE_DIR/state.json}"
DELETE_REPORT="${DELETE_REPORT:-$STATE_DIR/deletions.txt}"
# Full candidate list, rewritten each run. The review UI groups these by
# folder, but every action resolves back to exact paths from here - a folder
# with two candidates may hold hundreds of properly synced files.
PENDING_TSV="${PENDING_TSV:-$STATE_DIR/pending.tsv}"
# Decisions written by the integration: action 	 label 	 folder
DECISIONS_FILE="${DECISIONS_FILE:-$STATE_DIR/decisions.tsv}"
# Most folder groups to show before rolling up to a shallower level.
MAX_GROUPS="${MAX_GROUPS:-40}"

LOCK_DIR="${LOCK_DIR:-/tmp/media-sync.lock}"
FILTER_FILE="/tmp/media-sync.filter.$$"
PENDING_FILE="/tmp/media-sync.pending.$$"
# What a run moved: "label<tab>verb<tab>path" per item, so the summary can be
# reported afterwards instead of only appearing in the log as it goes by.
CHANGES_FILE="/tmp/media-sync.changes.$$"
# Folders the delete scan could not read. A folder that cannot be listed looks
# exactly like an empty one, so everything inside it appears to be missing.
# The scan runs inside a command substitution and so cannot pass a variable
# back to its caller - it leaves the folders here instead.
UNREADABLE_FILE="/tmp/media-sync.unreadable.$$"
# Paths the review has not answered for yet. Until it does, neither side may
# act on them. Copying one back would undo the very deletion the review is
# asking about, and a later "delete it on the other side" would then leave the
# copy that had just been restored - so the same file comes back round as a
# candidate in the opposite direction, run after run.
HOLD_FILE="/tmp/media-sync.hold.$$"
# rclone announces a missing config file on every invocation. The backend is
# configured through the environment on purpose, so there is nothing to put in
# one - but an empty file it can find is quieter than a notice per command.
RCLONE_CONF="/tmp/media-sync.rclone.$$.conf"
SELF="${SELF:-/config/scripts/media-sync.sh}"
# ============================================================================

# ---- arguments -------------------------------------------------------------
NO_HOP=0; DRY_RUN=0; SCAN_ONLY=0; DO_PULL=1; DO_PUSH=1; ASSUME_YES=0
RESOLVE=0
FORCE_REMOVAL=0
CHECK_DELETES=1
FWD=""

for arg in "$@"; do
  case "$arg" in
    -n|--dry-run)      DRY_RUN=1;       FWD="$FWD --dry-run" ;;
    --scan-only)       SCAN_ONLY=1;     FWD="$FWD --scan-only" ;;
    --pull-only)       DO_PUSH=0;       FWD="$FWD --pull-only" ;;
    --push-only)       DO_PULL=0;       FWD="$FWD --push-only" ;;
    --yes)             ASSUME_YES=1;    FWD="$FWD --yes" ;;
    --no-delete-check) CHECK_DELETES=0; FWD="$FWD --no-delete-check" ;;
    --force-removal)   FORCE_REMOVAL=1; FWD="$FWD --force-removal" ;;
    --full)            SKIP_UNCHANGED=0; FWD="$FWD --full" ;;
    --resolve)         RESOLVE=1;       FWD="$FWD --resolve" ;;
    -q|--quiet)        VERBOSITY=quiet;    FWD="$FWD --quiet" ;;
    -v|--verbose)      VERBOSITY=files;    FWD="$FWD --verbose" ;;
    --changes)         VERBOSITY=changes;  FWD="$FWD --changes" ;;
    --progress)        VERBOSITY=progress; FWD="$FWD --progress" ;;
    --no-hop)          NO_HOP=1 ;;
    -h|--help)         usage; exit 0 ;;
    *) echo "unknown option: $arg" >&2; usage >&2; exit 2 ;;
  esac
done

if [ "$RESOLVE" -eq 1 ];   then MODE="resolve"
elif [ "$SCAN_ONLY" -eq 1 ]; then MODE="scan"
elif [ "$DRY_RUN" -eq 1 ];  then MODE="dry_run"
else                             MODE="sync"; fi

if   [ "$DO_PULL" -eq 1 ] && [ "$DO_PUSH" -eq 1 ]; then DIRECTION="both"
elif [ "$DO_PULL" -eq 1 ];                         then DIRECTION="pull"
else                                                    DIRECTION="push"; fi

now_iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

STARTED="$(now_iso)"
FINISHED=0
# Set when a pair got through with some items failing. The run still counts as
# failed at the end, but it finishes first.
RUN_HAD_ERRORS=0
LAST_SUCCESS=""

# ---- state file ------------------------------------------------------------
# Read a single string field back out of the previous state file, so a scan or
# a dry run does not lose the timestamp of the last real sync.
prev_field() {
  [ -f "$STATE_FILE" ] || return 0
  sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$STATE_FILE" | head -1
}

json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Turn the recorded candidates into the two JSON arrays the state file needs.
# Prints exactly two lines: the legacy flat list first, the grouped list
# second.
#
# Grouping exists because a flat list of a few thousand orphans is not
# reviewable, while they almost always sit in a handful of folders. Group by
# directory at the deepest level that still fits MAX_GROUPS, so a run stays
# specific when it can and coarse only when it must.
#
# The groups are only how the list is *shown*. Every action resolves back to
# exact paths from PENDING_TSV, because a folder holding two candidates may
# hold hundreds of correctly synced files as well.
#
# No backslash appears in the awk below on purpose: it travels through several
# quoting layers, so the field separator and the JSON escapes are built by
# code point instead.
# What the run moved, one object per folder pair and direction, for the state
# file. Counts are exact; the examples are a handful, the same compromise the
# deletion groups make - a run can move tens of thousands of files and the
# state file is re-read every few seconds.
changes_json() {
  [ -s "$CHANGES_FILE" ] || return 0
  awk -v EX=5 '
    BEGIN {
      FS = sprintf("%c", 9); BS = sprintf("%c", 92); QT = sprintf("%c", 34)
    }
    function esc(s,   out, i, c) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == BS || c == QT) out = out BS c
        else out = out c
      }
      return out
    }
    function q(s) { return QT esc(s) QT }

    {
      lab = $1; verb = $2; path = $3
      if (!(lab in seenlab)) { seenlab[lab] = 1; order[++nl] = lab }
      n[lab, verb]++
      if (ex[lab] < EX && path != "") { ex[lab]++; sample[lab, ex[lab]] = path }
    }

    END {
      out = ""
      for (i = 1; i <= nl; i++) {
        lab = order[i]
        # The label is "<pair> <direction>"; the direction is the last word.
        d = ""
        p = lab
        k = split(lab, w, " ")
        if (k > 1 && (w[k] == "push" || w[k] == "pull")) {
          d = w[k]
          p = substr(lab, 1, length(lab) - length(d) - 1)
        }
        o = "{" q("label") ":" q(lab) \
            "," q("pair") ":" q(p) \
            "," q("direction") ":" q(d) \
            "," q("new") ":" (n[lab, "new"] + 0) \
            "," q("updated") ":" (n[lab, "updated"] + 0) \
            "," q("deleted") ":" (n[lab, "deleted"] + 0) \
            "," q("timestamp_only") ":" (n[lab, "timestamp"] + 0) \
            "," q("metadata") ":" (n[lab, "metadata"] + 0) \
            "," q("new_folders") ":" (n[lab, "newfolder"] + 0) \
            "," q("failed") ":" (n[lab, "failed"] + 0) \
            "," q("examples") ":["
        for (j = 1; j <= ex[lab]; j++) {
          if (j > 1) o = o ","
          o = o q(sample[lab, j])
        }
        o = o "]}"
        if (out != "") out = out ","
        out = out o
      }
      print out
    }
  ' "$CHANGES_FILE"
}

pending_json() {
  [ -s "$PENDING_FILE" ] || { printf '\n\n'; return 0; }
  awk -v MAX="$MAX_GROUPS" -v LEGACY_MAX=200 -v EX=2 '
    BEGIN {
      FS = sprintf("%c", 9); BS = sprintf("%c", 92); QT = sprintf("%c", 34)
      SEP = sprintf("%c", 31)
    }

    function esc(s,   out, i, c) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == BS || c == QT) out = out BS c
        else out = out c
      }
      return out
    }

    function q(s) { return QT esc(s) QT }

    function key(p, d,   parts, m, i, out) {
      m = split(p, parts, "/")
      if (m <= 1) return "(root)"
      if (d > m - 1) d = m - 1
      out = parts[1]
      for (i = 2; i <= d; i++) out = out "/" parts[i]
      return out
    }

    { label[NR] = $1; side[NR] = $2; path[NR] = $3; n = NR }

    END {
      if (n == 0) { print ""; print ""; exit 0 }
      if (MAX == 0) MAX = 40

      # Older integrations read a flat "label: path" list. Keep feeding them
      # one, capped, so a mismatched pair still shows something rather than
      # silently reporting nothing pending.
      flat = ""
      for (i = 1; i <= n && i <= LEGACY_MAX; i++) {
        if (i > 1) flat = flat ","
        flat = flat q(label[i] ": " path[i])
      }
      print flat

      for (d = 6; d >= 1; d--) {
        delete seen
        groups = 0
        for (i = 1; i <= n; i++) {
          k = label[i] SUBSEP side[i] SUBSEP key(path[i], d)
          if (!(k in seen)) { seen[k] = 1; groups++ }
        }
        if (groups <= MAX) break
      }

      for (i = 1; i <= n; i++) {
        g = key(path[i], d)
        k = label[i] SUBSEP side[i] SUBSEP g
        count[k]++
        if (!(k in order)) { order[k] = ++seq; klist[seq] = k }
        # A folder name alone says nothing when it stands for one file, so
        # carry a couple of real names. Relative to the folder already shown,
        # so the row does not repeat itself.
        if (count[k] <= EX) {
          rel = (g == "(root)") ? path[i] : substr(path[i], length(g) + 2)
          ex[k] = (count[k] == 1) ? rel : ex[k] SEP rel
        }
      }

      out = ""
      for (i = 1; i <= seq; i++) {
        split(klist[i], f, SUBSEP)
        one = "{" q("label") ":" q(f[1])
        one = one "," q("side") ":" q(f[2])
        one = one "," q("folder") ":" q(f[3])
        one = one "," q("count") ":" count[klist[i]]
        one = one "," q("examples") ":["
        m = split(ex[klist[i]], e, SEP)
        for (j = 1; j <= m; j++) {
          if (j > 1) one = one ","
          one = one q(e[j])
        }
        one = one "]}"
        if (i > 1) out = out ","
        out = out one
      }
      print out
    }
  ' "$PENDING_FILE"
}

write_state() {   # $1 = status, $2 = error text (may be empty)
  _pending=""
  _groups=""
  _count=0
  _changes="$(changes_json)"
  if [ -s "$PENDING_FILE" ]; then
    _count="$(wc -l < "$PENDING_FILE" | tr -d ' ')"
    _both="$(pending_json)"
    _pending="$(printf '%s\n' "$_both" | sed -n 1p)"
    _groups="$(printf '%s\n' "$_both" | sed -n 2p)"
    # Keep the full list where a later --resolve can find it. The state file
    # only carries the grouped summary, so it stays small enough to re-read
    # every few seconds.
    mkdir -p "$(dirname "$PENDING_TSV")"
    cp "$PENDING_FILE" "$PENDING_TSV"
  elif [ "$1" = "ok" ]; then
    # Only a run that got to the end can say there is nothing pending.
    #
    # Every run calls this with "running" before it does anything, when the
    # list it has recorded so far is necessarily empty. Clearing the file
    # there deleted the candidates of the previous run - including on a
    # --resolve run, which then had nothing left to act on and threw away the
    # decisions it had been started to carry out.
    #
    # A failed or interrupted run has not established anything either, and the
    # previous list is still the best that is known.
    rm -f "$PENDING_TSV" 2>/dev/null || true
  fi
  [ "$1" = "running" ] && _finished="" || _finished="$(now_iso)"

  mkdir -p "$(dirname "$STATE_FILE")"
  cat > "$STATE_FILE" <<JSON
{
  "status": "$1",
  "mode": "$MODE",
  "direction": "$DIRECTION",
  "started": "$STARTED",
  "finished": "$_finished",
  "last_success": "$LAST_SUCCESS",
  "pending_count": $_count,
  "pending": [$_pending],
  "pending_groups": [$_groups],
  "changes": [$_changes],
  "error": "$(json_escape "${2:-}")"
}
JSON
}

die() {
  log "ERROR: $*"
  FINISHED=1
  write_state failed "$*"
  exit 1
}

cleanup() {
  [ "$FINISHED" -eq 0 ] && write_state failed "interrupted"
  [ "${LOCK_HELD:-0}" -eq 1 ] && rmdir "$LOCK_DIR" 2>/dev/null
  rm -f "$FILTER_FILE" "$PENDING_FILE" "$RCLONE_CONF" "$UNREADABLE_FILE" \
        "$CHANGES_FILE" \
        "$HOLD_FILE" "$FILTER_FILE.hold" \
        /tmp/media-sync.rmlist.$$ /tmp/media-sync.rmrc.$$ \
        /tmp/media-sync.errs.$$ 2>/dev/null
  true
}
LOCK_HELD=0

# /config is frequently 0644 via Samba/VSCode; ssh rejects that. Work on a
# private copy instead of chmod'ing the original, which may not be permitted.
private_copy() {
  _dst="/tmp/$(basename "$1").priv"
  cp "$1" "$_dst" && chmod 600 "$_dst" && echo "$_dst"
}

# Only ever true on a real terminal. Started by the app or an automation this
# returns 1, so deletions are reported and skipped rather than silently applied.
confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  [ -t 0 ] || return 1
  printf '%s [y/N] ' "$1"
  read -r _ans < /dev/tty || return 1
  case "$_ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# strip blank lines, comments and stray whitespace from a config list
clean_list() {
  printf '%s\n' "$1" \
    | sed 's/[[:space:]]*$//; s/^[[:space:]]*//' \
    | grep -v '^$' | grep -v '^#' || true
}

SSH_OPTS="-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$KNOWN_HOSTS -o ConnectTimeout=20"

# ---- step 1: no rsync here? then delegate to an SSH app -------------------
if [ "$NO_HOP" -eq 0 ] && ! command -v rsync >/dev/null 2>&1; then
  log "no rsync here - delegating over SSH"
  [ -f "$HOP_KEY" ] || { log "ERROR: missing $HOP_KEY"; exit 1; }
  command -v ssh >/dev/null 2>&1 || { log "ERROR: no ssh client here"; exit 1; }
  key="$(private_copy "$HOP_KEY")"
  # keep a tty when there is one, so the delete prompt still works over the hop
  if [ -t 0 ] && [ -t 1 ]; then HOPTTY="-t"; else HOPTTY="-T -n"; fi
  exec ssh -p "$HOP_PORT" -i "$key" $SSH_OPTS $HOPTTY \
      "$HOP_USER@$HOP_HOST" "sh $SELF --no-hop$FWD"
fi

# ---- step 2: writing to the media library needs root ----------------------
if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
  exec sudo -n sh "$SELF" --no-hop $FWD
fi

# ---- step 3: setup ---------------------------------------------------------
trap cleanup EXIT INT TERM
mkdir -p "$(dirname "$STATE_FILE")"
: > "$PENDING_FILE"
: > "$CHANGES_FILE"
LAST_SUCCESS="$(prev_field last_success)"

# Neither a dry run nor a scan writes anything, so they take no lock.
if [ "$MODE" = "sync" ]; then
  mkdir "$LOCK_DIR" 2>/dev/null || {
    log "sync already running - skipping"
    FINISHED=1
    exit 0
  }
  LOCK_HELD=1
fi

write_state running ""

# ---- transport selection ---------------------------------------------------
# Everything below this point works in terms of REMOTE_PREFIX and the
# transport_* functions, so the sync, review and resolve logic is the same
# whichever protocol is in use.
case "$PROTOCOL" in
  ssh)
    [ -n "$REMOTE_HOST" ] || die "no remote server configured (REMOTE_HOST is empty)"
    [ -n "$REMOTE_USER" ] || die "no remote user configured (REMOTE_USER is empty)"
    [ -f "$REMOTE_KEY" ] || die "missing $REMOTE_KEY"
    remotekey="$(private_copy "$REMOTE_KEY")"
    RSH="ssh -p $REMOTE_PORT -i $remotekey $SSH_OPTS"
    REMOTE_PREFIX="$REMOTE_USER@$REMOTE_HOST:"
    ;;
  webdav)
    command -v rclone >/dev/null 2>&1 || die "rclone is not installed in this image"
    [ -n "$WEBDAV_URL" ]  || die "no WebDAV address configured (WEBDAV_URL is empty)"
    [ -n "$WEBDAV_USER" ] || die "no WebDAV user configured (WEBDAV_USER is empty)"
    [ -n "$WEBDAV_PASS" ] || die "no WebDAV password configured (WEBDAV_PASS is empty)"

    case "$WEBDAV_URL" in
      http://*)
        log "WARNING: the WebDAV address is http, so the password and your files travel in the clear"
        ;;
      https://*) ;;
      *) die "the WebDAV address must start with https:// (got: $WEBDAV_URL)" ;;
    esac

    # The nextcloud vendor needs the files endpoint, which is always
    # <address>/remote.php/dav/files/<user>. Both halves are already known, so
    # build it rather than making someone paste a URL the app can derive. The
    # older /remote.php/webdav address is the same base with the wrong tail.
    case "${WEBDAV_URL%/}" in
      */dav/files/*) ;;
      *)
        _base="${WEBDAV_URL%/}"
        _base="${_base%/remote.php/webdav}"
        _base="${_base%/remote.php}"
        WEBDAV_URL="$_base/remote.php/dav/files/$WEBDAV_USER/"
        log "NOTE: using the WebDAV address $WEBDAV_URL"
        ;;
    esac

    # Over WebDAV the base folder is a path inside the share, not a path on the
    # server's disk. A leading slash is meaningless there and usually means the
    # setting was carried over from an SSH setup.
    case "$REMOTE_BASE" in
      /*)
        _was="$REMOTE_BASE"
        REMOTE_BASE="${REMOTE_BASE#/}"
        REMOTE_BASE="${REMOTE_BASE%/}"
        log "NOTE: the base folder is counted from the WebDAV share, not the server's disk - reading \"$_was\" as \"$REMOTE_BASE\""
        ;;
    esac

    # Only now hand the settled values over. Everything above can still change
    # them, and rclone reads these once.
    : > "$RCLONE_CONF"
    RCLONE_CONFIG="$RCLONE_CONF"
    export RCLONE_CONFIG

    RCLONE_CONFIG_DAV_TYPE=webdav
    RCLONE_CONFIG_DAV_VENDOR=nextcloud
    RCLONE_CONFIG_DAV_URL="$WEBDAV_URL"
    RCLONE_CONFIG_DAV_USER="$WEBDAV_USER"
    # Configure the backend through the environment: rclone writes no config
    # file this way, so the credential never lands in a file of ours. Obscuring
    # is what rclone expects of a stored password, and reading it from stdin
    # keeps the plaintext off the command line. rclone obscures the hyphen
    # itself when stdin is empty, which the check above rules out.
    RCLONE_CONFIG_DAV_PASS="$(printf '%s\n' "$WEBDAV_PASS" | rclone obscure -)"
    export RCLONE_CONFIG_DAV_TYPE RCLONE_CONFIG_DAV_VENDOR RCLONE_CONFIG_DAV_URL
    export RCLONE_CONFIG_DAV_USER RCLONE_CONFIG_DAV_PASS

    RSH=""
    REMOTE_PREFIX="dav:"
    ;;
  *)
    die "unknown protocol: $PROTOCOL (expected ssh or webdav)"
    ;;
esac

# -a  : recursive, preserves times/perms -> transfers only what changed
# -u  : never overwrite a destination file that is newer than the source
# Run in both directions, this yields newest-wins per file.
RSYNC_BASE="-a -u --partial --human-readable --modify-window=1"

# --update is rclone's equivalent of rsync -u: never replace a destination
# file that is newer. Run both ways, that is the same newest-wins merge.
RCLONE_BASE="--update --checkers $WEBDAV_PARALLEL --transfers 4"

# Without these a dead connection is indistinguishable from a slow one, and
# the run waits for ever rather than failing with something to read.
RCLONE_NET="--contimeout 30s --timeout 5m --retries 3 --low-level-retries 5"
[ "$WEBDAV_HTTP1" -eq 1 ] && RCLONE_NET="$RCLONE_NET --disable-http2"

# Whether the per-file lines reach the log. They are always *asked* for, since
# the run summary is counted from them, but at the quieter settings they are
# counted and dropped rather than printed.
SHOW_FILES=0
if [ "$DRY_RUN" -eq 1 ]; then
  RSYNC_OUT="--dry-run --itemize-changes --stats"
  RCLONE_OUT="--dry-run -v"
  SHOW_FILES=1
else
  case "$VERBOSITY" in
    quiet)    RSYNC_OUT="--info=stats0 --itemize-changes";    RCLONE_OUT="-v" ;;
    files)    RSYNC_OUT="-v --itemize-changes --info=stats2"; RCLONE_OUT="-v"
              SHOW_FILES=1 ;;
    changes)  RSYNC_OUT="-v --itemize-changes --info=stats2"; RCLONE_OUT="-v"
              SHOW_FILES=1 ;;
    # A per-file progress bar only makes sense on a terminal. Anywhere else
    # use the single aggregate line, so a log stays readable.
    progress) if [ -t 1 ]; then RSYNC_OUT="-v --itemize-changes --progress --info=stats2"
                                RCLONE_OUT="-v --progress"
              else                RSYNC_OUT="-v --itemize-changes --info=progress2,stats2"
                                RCLONE_OUT="-v --stats 15s"; fi
              SHOW_FILES=1 ;;
    debug)    RSYNC_OUT="-vv --itemize-changes --info=progress2,stats2"
              RCLONE_OUT="-vv"
              SHOW_FILES=1 ;;
    *)        RSYNC_OUT="--info=stats2 --itemize-changes";    RCLONE_OUT="-v" ;;
  esac
fi

# ---- filter compilation ----------------------------------------------------
# One merge file per pair. Order matters: rsync applies the FIRST matching
# rule, so excludes are emitted before the include whitelist.
build_filter() {   # $1 = comma-separated excludes for this pair
  : > "$FILTER_FILE"

  if [ "$PROTOCOL" = "webdav" ]; then
    _rclone_filter "$1"
  else
    _rsync_filter "$1"
  fi
}

_rsync_filter() {   # $1 = comma-separated excludes for this pair
  clean_list "$(printf '%s' "$1" | tr ',' '\n')" | sed 's/^/- /' >> "$FILTER_FILE"
  clean_list "$EXCLUDE_PATTERNS" | sed 's/^/- /' >> "$FILTER_FILE"

  _inc="$(clean_list "$INCLUDE_DIRS")"
  if [ -n "$_inc" ]; then
    printf '%s\n' "$_inc" | sed 's#^/##; s#/*$##' | while IFS= read -r d; do
      printf '+ /%s/\n+ /%s/**\n' "$d" "$d"
    done >> "$FILTER_FILE"
    echo '- /*' >> "$FILTER_FILE"          # block everything not whitelisted
  fi
}

# The settings are written in rsync's vocabulary, where excluding "Anna"
# excludes the folder and everything inside it. rclone reads the same leading
# "+" and "-" but treats a bare name as a *file* pattern, so the same line
# silently matches nothing and the folder syncs anyway. Every pattern is
# therefore emitted twice: once as itself, once as its contents.
_rclone_filter() {   # $1 = comma-separated excludes for this pair
  {
    clean_list "$(printf '%s' "$1" | tr ',' '\n')"
    clean_list "$EXCLUDE_PATTERNS"
  } | while IFS= read -r _p; do
        _b="${_p%/}"
        [ -n "$_b" ] || continue
        printf -- '- %s\n' "$_b"
        printf -- '- %s/\n' "$_b"
        printf -- '- %s/**\n' "$_b"
      done >> "$FILTER_FILE"

  _inc="$(clean_list "$INCLUDE_DIRS")"
  if [ -n "$_inc" ]; then
    printf '%s\n' "$_inc" | sed 's#^/##; s#/*$##' | while IFS= read -r d; do
      printf -- '+ /%s/\n' "$d"
      printf -- '+ /%s/**\n' "$d"
    done >> "$FILTER_FILE"
    # "- *" only covers the top level in rclone's syntax; "- **" is everything.
    echo '- **' >> "$FILTER_FILE"
  fi
}

# ---- deletion handling -----------------------------------------------------
# Lists what --delete *would* remove from the destination, without doing it.
# ---- transport operations --------------------------------------------------
# Four things the sync needs from a protocol. Everything above and below is
# shared: grouping, the review, decisions and the state file do not care how
# bytes move.

# Paths present in the destination but not in the source. These are the
# deletion candidates the review asks about.
# Move the files themselves. A non-empty $3 means deletions were confirmed,
# which is rclone's "sync" rather than "copy".
transport_sync() {   # $1 = source, $2 = destination, $3 = delete option
  if [ "$PROTOCOL" = "webdav" ]; then
    if [ -n "$3" ]; then _verb=sync; else _verb=copy; fi
    rclone $_verb $RCLONE_BASE $RCLONE_NET $RCLONE_OUT \
        --filter-from "$FILTER_FILE" "$1" "$2" < /dev/null 2>&1
  else
    rsync $RSYNC_BASE $RSYNC_OUT $3 "$FILTER_OPT" -e "$RSH" "$1" "$2" \
        < /dev/null 2>&1
  fi
}

# A folder that could not be read is indistinguishable from an empty one, so
# everything inside it comes back as "missing on the source". Those are not
# deletion candidates, they are unknowns, and offering them would propose
# deleting files that are present on the other side after all. rclone's own
# sync refuses to delete when a listing failed; this path reaches deletion
# through "check" and "deletefile" instead, so it has to refuse for itself.
scan_deletes() {   # $1 = source, $2 = destination
  : > "$UNREADABLE_FILE"

  if [ "$PROTOCOL" = "webdav" ]; then
    # --missing-on-src is exactly this question, so there is no output format
    # to parse. --size-only keeps it from hashing a whole library to answer a
    # question about which names exist.
    #
    # The trailing "|| true" is load-bearing: rclone check reports a non-zero
    # status whenever the two sides differ, which is the normal case here. The
    # status says nothing about whether the check worked, and this runs inside
    # a command substitution, so letting it through ends the run under set -e
    # before anything has been logged. A connection that genuinely fails still
    # surfaces at the transfer step.
    #
    # The candidates go to stdout and everything else to stderr, so the two
    # are split here rather than merged: the errors have to be read before the
    # answer can be trusted, while progress still reaches the log. Listing a
    # WebDAV share takes one request per directory, so a large tree can run
    # for minutes with nothing to show otherwise.
    _scan_out="/tmp/media-sync.scan.$$"
    _scan_err="/tmp/media-sync.scanerr.$$"
    # What reaches the log is decided by what is allowed through, not by what
    # is blocked. Naming the noise meant a new kind of noise arrived with
    # every rclone release, and the worst of it read as a failure: with
    # --missing-on-src every one-sided file counts as an "error", so
    # "Failed to check with 3 errors" is rclone's way of saying "3
    # differences" - the very answer this scan exists to produce, which the
    # app then prints properly two lines later.
    #
    # -v and the debug level hand over the stream untouched, for the times
    # when what rclone said matters more than how it reads.
    case "$VERBOSITY" in files|debug) _scan_raw=1 ;; *) _scan_raw=0 ;; esac
    rclone check "$1" "$2" --size-only --missing-on-src - \
        --filter-from "$FILTER_FILE" $RCLONE_NET --stats 30s \
        --stats-log-level NOTICE < /dev/null 2>&1 >"$_scan_out" \
      | tee "$_scan_err" \
      | awk -v raw="$_scan_raw" '
          raw == 1 { print; fflush(); next }

          # Progress. rclone counts a check the moment it makes one and gives
          # the total as whatever it has reached, so its "100%" says nothing
          # while the scan is still running. The count is the useful part.
          /^Checks:/ { printf "compared %s items so far\n", $2; fflush(); next }

          # Every difference rclone finds is reported at error level - that is
          # how it tells whatever called it that the two sides are not
          # identical. A file on one side only, two files of different sizes,
          # two files whose hashes disagree: each of those is the answer this
          # scan exists to produce, not a problem with producing it.
          #
          # Naming only the first of them was the mistake this replaces. The
          # others fell through to the rule below and were announced as
          # "could not compare X: sizes differ", when comparing is precisely
          # what had just happened. A size difference is no business of this
          # scan in any case: both copies exist, so neither is a candidate for
          # deletion, and the sync that follows settles which one wins.
          tolower($0) ~ / error : .*(file not in |differ)/ { next }

          # Reported on its own once the scan has finished, together with what
          # it means for the result, so repeating it here says it twice.
          /error reading (source|destination) directory/ { next }

          # Nothing rclone says at NOTICE adds to a scan: the stats block,
          # "N differences found", "N files missing" and "Failed to check with
          # N errors" all restate the answer, and the last of them reads as a
          # failure when it is the ordinary result.
          / NOTICE: / { next }

          # A problem with one item, which is worth seeing.
          / ERROR : / {
            sub(/^[^ ]* [^ ]* ERROR : /, "")
            printf "could not compare %s\n", $0
            fflush()
            next
          }

          # A problem with the whole operation. The only unrecognised lines
          # that get through, because they are the ones that mean the answer
          # cannot be trusted at all.
          /Failed to create file system|couldn.t connect|CRITICAL|Fatal error/ {
            # Only strip a leading date and time, and only when that is what
            # the first two fields are. Some of these arrive without one, and
            # blindly dropping two words would eat the message.
            if (index($1, "/") > 0 && index($2, ":") > 0) {
              sub(/^[^ ]* [^ ]* /, "")
            }
            print
            fflush()
            next
          }
        ' \
      | while IFS= read -r _scan_line; do
          # Untouched means untouched: in raw mode the tool's own timestamps
          # are already there, and stamping them a second time is exactly the
          # kind of thing this release is getting rid of.
          if [ "$_scan_raw" -eq 1 ]; then
            printf '%s\n' "$_scan_line"
          else
            log "[$label] $_scan_line"
          fi
        done >&2 || true

    # A folder the listing could not read at all:
    #
    #   ERROR : <folder>: error reading source directory: <reason>
    #
    # Only this shape. "file not in <fs>" looks like a failure and is not one:
    # rclone check logs it for every file that is on one side and not the
    # other, which is the answer this scan exists to get. Treating those as
    # unreadable folders held back every deletion candidate there was.
    sed -n \
      -e 's/^[^ ]* [^ ]* ERROR : \(.*\): error reading source directory: .*$/\1/p' \
      -e 's/^[^ ]* [^ ]* ERROR : \(.*\): error reading destination directory: .*$/\1/p' \
      "$_scan_err" | sort -u > "$UNREADABLE_FILE"

    if [ -s "$UNREADABLE_FILE" ]; then
      # Drop the unreadable folders and everything below them. Compared by
      # length rather than by pattern, so a name holding regex punctuation is
      # matched as the literal text it is.
      awk '
        NR == FNR { if ($0 != "") dirs[++n] = $0; next }
        {
          for (i = 1; i <= n; i++)
            if ($0 == dirs[i] || substr($0, 1, length(dirs[i]) + 1) == dirs[i] "/")
              next
          print
        }
      ' "$UNREADABLE_FILE" "$_scan_out"
    else
      cat "$_scan_out"
    fi
    rm -f "$_scan_out" "$_scan_err"
  else
    # rsync names the folder it could not open in its own message, in terms of
    # the source root rather than of the pair, so there is no reliable way to
    # match it against the candidate paths. Hold back the whole list for this
    # pair instead of guessing which part of it is trustworthy.
    _scan_out="/tmp/media-sync.scan.$$"
    _scan_err="/tmp/media-sync.scanerr.$$"
    rsync $RSYNC_BASE --dry-run --delete --itemize-changes "$FILTER_OPT" \
        -e "$RSH" "$1" "$2" < /dev/null 2>"$_scan_err" \
      | sed -n 's/^\*deleting  *//p' > "$_scan_out" || true

    grep -E '^rsync:.*(opendir|change_dir|readdir)' "$_scan_err" \
      > "$UNREADABLE_FILE" 2>/dev/null || : > "$UNREADABLE_FILE"

    [ -s "$UNREADABLE_FILE" ] || cat "$_scan_out"
    rm -f "$_scan_out" "$_scan_err"
  fi
}

# Copy exactly the paths listed in a file, and nothing else.
transport_copy_files() {   # $1 = source, $2 = destination, $3 = list file
  if [ "$PROTOCOL" = "webdav" ]; then
    # --no-traverse: the list says exactly which files to move, so listing the
    # destination to find that out again is the whole cost of the operation
    # for nothing.
    rclone copy $RCLONE_BASE $RCLONE_NET --no-traverse --files-from "$3" \
        "$1" "$2" < /dev/null 2>&1
  else
    rsync $RSYNC_BASE --files-from="$3" -e "$RSH" "$1" "$2" \
        < /dev/null 2>&1
  fi
}

# Remove one recorded path from whichever side still holds it.
# Remove one recorded path from whichever side still holds it. Dispatch is on
# the shape of the root, not the protocol, so a local destination is handled
# the same way under either.
transport_remove_path() {   # $1 = root, $2 = path relative to it
  case "$1" in
    dav:*)
      # deletefile removes a single file, purge a directory and its contents.
      # Which one this path is is not known here, so try the file first.
      rclone deletefile "$1$2" < /dev/null 2>/dev/null \
        || rclone purge "$1$2" < /dev/null 2>/dev/null
      ;;
    *:*)
      _host="${1%%:*}"
      _path="${1#*:}"
      $RSH "$_host" "rm -rf -- $(shell_quote "${_path}$2")" < /dev/null
      ;;
    *)
      rm -rf -- "$1$2"
      ;;
  esac
}

# Record deletion candidates for review. Written as TSV so the review UI can
# say which side holds each file: the candidates of a "pull" live on the local
# side, a "push" leaves them on the server.
record_pending() {   # $1 = label, $2 = newline separated paths
  case "$1" in
    *" pull") _side=local ;;
    *" push") _side=remote ;;
    *)        _side=unknown ;;
  esac
  printf '%s\n' "$2" | while IFS= read -r _p; do
    [ -n "$_p" ] || continue
    printf '%s\t%s\t%s\n' "$1" "$_side" "$_p"
  done >> "$PENDING_FILE"
}

# Wrap a string so a remote shell sees it as one literal argument. Done with
# parameter expansion rather than sed, because the backslash needed to escape
# an embedded quote does not survive the layers of sed quoting.
shell_quote() {
  _in="$1"; _out=""
  while :; do
    case "$_in" in
      *"'"*) _out="${_out}${_in%%\'*}'\''"; _in="${_in#*\'}" ;;
      *)     break ;;
    esac
  done
  printf "'%s'" "${_out}${_in}"
}

# rsync will not delete a directory that still holds excluded files, and says
# so. Finish the job for exactly the paths it named - never anything else.
# The whole list in one operation.
#
# Removing them one at a time meant a separate rclone or ssh invocation per
# file, each paying for process start, connection and authentication before it
# could send a single request - around five seconds each, so a list of 700 took
# an hour that the server could have cleared in a couple of minutes.
#
# Returns non-zero if anything could not be removed, so the caller can leave
# those items in the review rather than recording them as dealt with.
remove_leftovers() {   # $1 = destination root, $2 = file of paths below it
  _rmroot="$1"; _rmlist="$2"
  [ -s "$_rmlist" ] || return 0

  # Nothing downstream looks at these again, so anything that could climb out
  # of the pair root is dropped here rather than checked per item.
  _rmsafe="/tmp/media-sync.rmlist.$$"
  awk '
    $0 == "" { next }
    substr($0, 1, 1) == "/" { next }
    index($0, "..") > 0 { next }
    { print }
  ' "$_rmlist" > "$_rmsafe"

  _rmasked="$(wc -l < "$_rmlist" | tr -d ' ')"
  _rmn="$(wc -l < "$_rmsafe" | tr -d ' ')"
  if [ "$_rmasked" -gt "$_rmn" ]; then
    log "[$label] $(( _rmasked - _rmn )) unexpected path(s) refused"
  fi
  # An empty list is not "nothing to do" for a command that takes a whole
  # folder as its argument - it is "everything". This is the one place where
  # getting that wrong would clear the library, so it is checked again here
  # rather than trusted from above.
  if [ ! -s "$_rmsafe" ]; then
    rm -f "$_rmsafe"
    return 0
  fi

  case "$_rmroot" in
    *:*) log "[$label] removing $_rmn item(s) on the server" ;;
    *)   log "[$label] removing $_rmn item(s)" ;;
  esac
  head -n 10 "$_rmsafe" | sed 's/^/      /'
  [ "$_rmn" -gt 10 ] && log "      ... and $(( _rmn - 10 )) more"

  _rmrc=0
  case "$_rmroot" in
    dav:*)
      _rmrcf="/tmp/media-sync.rmrc.$$"
      {
        rclone delete "$_rmroot" --files-from "$_rmsafe" $RCLONE_NET \
            --checkers "$WEBDAV_PARALLEL" --stats 30s \
            --stats-log-level NOTICE < /dev/null 2>&1
        echo $? > "$_rmrcf"
      } | humanize
      _rmrc="$(cat "$_rmrcf" 2>/dev/null || echo 1)"
      rm -f "$_rmrcf"
      ;;
    *:*)
      _rmhost="${_rmroot%%:*}"
      _rmbase="${_rmroot#*:}"
      # One session, one remote shell, the names arriving on its standard
      # input. Putting 700 of them on a command line would run into the
      # argument limit long before it ran out of names. One name that will not
      # go does not stop the rest, and the status still says so.
      $RSH "$_rmhost" \
          "cd $(shell_quote "$_rmbase") || exit 1
           rc=0
           while IFS= read -r p; do rm -rf -- \"\$p\" || rc=1; done
           exit \$rc" \
          < "$_rmsafe" || _rmrc=$?
      ;;
    *)
      while IFS= read -r _rmp; do
        [ -n "$_rmp" ] || continue
        rm -rf -- "$_rmroot$_rmp" || _rmrc=1
      done < "$_rmsafe"
      ;;
  esac

  rm -f "$_rmsafe"
  if [ "$_rmrc" -ne 0 ]; then
    log "[$label] the removal reported errors - nothing is recorded as done"
    return 1
  fi
  return 0
}

remove_leftover() {   # $1 = destination root, $2 = path relative to it
  _root="$1"; _rel="$2"

  case "$_rel" in
    ''|/*|*..*)
      log "[$label] refusing to remove an unexpected path: $_rel"
      return 0
      ;;
  esac

  case "$_root" in
    *:*) log "[$label] removing leftover on the server: $_rel" ;;
    *)   log "[$label] removing leftover: $_rel" ;;
  esac
  transport_remove_path "$_root" "$_rel" \
    || log "[$label] could not remove $_rel"
}

# ---- readable output -------------------------------------------------------
# rsync's --itemize-changes codes are meant for scripts, not people. Turn them
# into words. The eleven columns are YXcstpoguax: Y is how the item was
# updated, X is what kind of item it is, and the rest say which attributes
# differ ('.' same, letter differs, '+' newly created).
#
# Written without regex intervals, because busybox awk is what runs this.
# Both transports are asked for a line per file, because the run summary is
# counted from them. At the quieter settings those lines are dropped here
# rather than never asked for, so the log reads as it always did.
humanize() {
  awk -v show="${SHOW_FILES:-1}" '
    # rsync says a deletion like this.
    substr($0, 1, 10) == "*deleting " {
      if (show) printf "       %-10s %s\n", "deleted", substr($0, 13)
      next
    }

    # rclone says what it did to each file at info level: "<date> <time>
    # INFO  : <path>: <what>". Everything it says at that level is per-file
    # chatter as far as a sync log is concerned.
    / INFO +: / {
      if (!show) next
      line = $0
      sub(/^[^ ]* [^ ]* INFO +: /, "", line)
      if (match(line, /^.*: /)) {
        path = substr(line, 1, RLENGTH - 2)
        act  = substr(line, RLENGTH + 1)
        if (index(act, "Copied (new)") == 1)                   verb = "new"
        else if (index(act, "Copied (replaced existing)") == 1) verb = "updated"
        else if (index(act, "Updated modification time") == 1)  verb = "timestamp"
        else if (index(act, "Deleted") == 1)                    verb = "deleted"
        else { print line; next }
        printf "  %s %-10s %s\n", "    ", verb, path
        next
      }
      print line
      next
    }

    {
      ok = 0
      if (length($0) > 12 && substr($0,12,1) == " ") {
        y = substr($0,1,1); x = substr($0,2,1); a = substr($0,3,9)
        if (index("<>ch.", y) > 0 && index("fdLDS", x) > 0) {
          ok = 1
          for (i = 1; i <= 9; i++)
            if (index(".+cstpoguax", substr(a,i,1)) == 0) { ok = 0; break }
        }
      }
      if (!ok) { print; next }
      if (!show) next

      arrow = (y == "<") ? "up  " : (y == ">") ? "down" : "    "
      if (a == "+++++++++")                  verb = (x == "d") ? "new folder" : "new"
      else if (y == ".")                     verb = "metadata"
      else if (index(a,"s") || index(a,"c")) verb = "updated"
      else                                   verb = "timestamp"

      printf "  %s %-10s %s\n", arrow, verb, substr($0,13)
    }
  '
}

# Count what a run actually did, from the same captured output. Silent unless
# rsync was asked to itemize, since otherwise there is nothing to count.
# Count what a transfer did, record it, and say so once.
#
# Both transports are read: rsync itemises with a nine-column code, rclone
# says it in words at info level. Until now only the first was understood, so
# a WebDAV run never reported what it had moved at all.
#
# Every item is written to the changes file as "label<tab>verb<tab>path", so
# the run can be summarised afterwards rather than only as it goes past.
tally() {   # $1 = label, $2 = captured raw transfer output
  [ -s "$2" ] || return 0
  awk -v label="$1" '
    BEGIN { TAB = sprintf("%c", 9) }
    function rec(verb, path) { printf "%s%s%s%s%s\n", label, TAB, verb, TAB, path }

    substr($0, 1, 10) == "*deleting " { rec("deleted", substr($0, 13)); next }

    / INFO +: / {
      line = $0
      sub(/^[^ ]* [^ ]* INFO +: /, "", line)
      if (!match(line, /^.*: /)) next
      path = substr(line, 1, RLENGTH - 2)
      act  = substr(line, RLENGTH + 1)
      if (index(act, "Copied (new)") == 1)                    rec("new", path)
      else if (index(act, "Copied (replaced existing)") == 1) rec("updated", path)
      else if (index(act, "Updated modification time") == 1)  rec("timestamp", path)
      else if (index(act, "Deleted") == 1)                    rec("deleted", path)
      next
    }

    {
      if (length($0) <= 12 || substr($0,12,1) != " ") next
      y = substr($0,1,1); x = substr($0,2,1); a = substr($0,3,9)
      if (index("<>ch.", y) == 0 || index("fdLDS", x) == 0) next
      for (i = 1; i <= 9; i++)
        if (index(".+cstpoguax", substr(a,i,1)) == 0) next

      path = substr($0, 13)
      if (a == "+++++++++")                  rec((x == "d") ? "newfolder" : "new", path)
      else if (y == ".")                     rec("metadata", path)
      else if (index(a,"s") || index(a,"c")) rec("updated", path)
      else                                   rec("timestamp", path)
    }
  ' "$2" >> "$CHANGES_FILE"

  # Say it once, in the same words as before.
  awk -v label="$1" '
    BEGIN { FS = sprintf("%c", 9) }
    $1 != label { next }
    { n[$2]++ }
    END {
      total = n["new"] + n["updated"] + n["timestamp"] + n["metadata"] \
            + n["newfolder"] + n["deleted"]
      if (total == 0) exit 0
      out = (n["new"]+0) " new, " (n["updated"]+0) " updated"
      if (n["timestamp"] > 0) out = out ", " n["timestamp"] " timestamp-only"
      if (n["metadata"]  > 0) out = out ", " n["metadata"] " metadata"
      if (n["newfolder"] > 0) out = out ", " n["newfolder"] " new folder(s)"
      if (n["deleted"]   > 0) out = out ", " n["deleted"] " deleted"
      printf "[%s] %s\n", label, out

      # When nothing really changed but files moved anyway, the destination is
      # almost certainly not preserving times or permissions. Say so once,
      # rather than leaving it buried in the per-file lines.
      if (n["timestamp"] > 20 && n["timestamp"] > n["new"] + n["updated"])
        printf "[%s] %d file(s) were re-sent only because their timestamps or permissions differ, not their contents.\n[%s] That usually means the destination cannot preserve them - see the app documentation.\n", label, n["timestamp"], label
    }
  ' "$CHANGES_FILE"
}

# ---- items awaiting a decision ---------------------------------------------

# Remember paths the review still has to answer for.
hold_paths() {   # $1 = newline separated paths
  printf '%s\n' "$1" >> "$HOLD_FILE"
}

# Turn those into filter rules and put them at the *front* of the filter file.
# rsync and rclone both act on the first rule that matches, so an include
# whitelist further down would otherwise win and the item would move anyway.
apply_holds() {
  [ -s "$HOLD_FILE" ] || return 0
  _tmp="$FILTER_FILE.hold"
  {
    sort -u "$HOLD_FILE" | while IFS= read -r _h; do
      _h="${_h#/}"; _h="${_h%/}"
      [ -n "$_h" ] || continue
      # These are names, not patterns. Both tools read the same escape, so a
      # folder called "Season [2020]" is held rather than read as a character
      # class that matches nothing and quietly lets the item through. The
      # escape is built by code point: a literal one does not survive the
      # layers of quoting between here and awk.
      _e="$(printf '%s' "$_h" | awk '
        BEGIN { BS = sprintf("%c", 92) }
        {
          out = ""
          for (i = 1; i <= length($0); i++) {
            c = substr($0, i, 1)
            if (index("*?[]" BS, c) > 0) out = out BS
            out = out c
          }
          print out
        }')"
      printf -- '- /%s\n- /%s/\n- /%s/**\n' "$_e" "$_e" "$_e"
    done
    cat "$FILTER_FILE"
  } > "$_tmp" && mv "$_tmp" "$FILTER_FILE"
}

# Finding what is missing and moving the files are two steps, not one, because
# in "both" mode every scan has to happen before any transfer.
#
# Run as one step, the pull copied back whatever had been deleted locally, and
# the push that followed then found nothing missing and reported nothing. A
# deletion made on the local side was undone before anything ever looked for
# it. Deletions on the remote side were reported - the pull scan runs first -
# and then put back by the push.
#
# The confirmation this step arrives at is left in DEL_OPT for the transfer.
scan_one_way() {   # $1 = label, $2 = source, $3 = destination
  label="$1"; src="$2"; dst="$3"
  DEL_OPT=""

  [ "$CHECK_DELETES" -eq 1 ] || return 0

  log "[$label] looking for items that exist on one side only..."
  dels="$(scan_deletes "$src" "$dst")"

  if [ -s "$UNREADABLE_FILE" ]; then
    RUN_HAD_ERRORS=1
    _bad="$(wc -l < "$UNREADABLE_FILE" | tr -d ' ')"
    log "[$label] $_bad folder(s) could not be read, so what is inside them is unknown:"
    head -n 10 "$UNREADABLE_FILE" | sed 's/^/      /'
    [ "$_bad" -gt 10 ] && log "      ... and $(( _bad - 10 )) more"
    log "[$label] nothing inside them is offered for deletion until they can be read"
  fi

  [ -n "$dels" ] || return 0

  count="$(printf '%s\n' "$dels" | wc -l | tr -d ' ')"
  log "[$label] $count item(s) present in the destination but not the source:"
  printf '%s\n' "$dels" | sed 's/^/      /'
  {
    echo "### $label  $(now_iso)  -  $count item(s)"
    echo "###   from: $src"
    echo "###   to:   $dst"
    printf '%s\n' "$dels"
    echo
  } >> "$DELETE_REPORT"

  if [ "$MODE" != "sync" ]; then
    record_pending "$label" "$dels"
    hold_paths "$dels"
    log "[$label] $MODE - $count item(s) would be deleted, left alone"
  elif confirm "[$label] Delete these $count item(s) from the destination?"; then
    DEL_OPT="--delete"
    log "[$label] deletions confirmed"
  else
    record_pending "$label" "$dels"
    hold_paths "$dels"
    log "[$label] not confirmed - $count item(s) left alone"
  fi
}

transfer_one_way() {   # $1 = label, $2 = source, $3 = destination, $4 = deletes
  label="$1"; src="$2"; dst="$3"; del_opt="$4"

  [ "$SCAN_ONLY" -eq 1 ] && return 0

  log "[$label] syncing..."

  # Keep the output streaming while also capturing it, so leftovers can be
  # picked out afterwards. $? of a pipeline is tee's, so stash rsync's own.
  _rsync_out="/tmp/media-sync.out.$$"
  _rsync_rc="/tmp/media-sync.rc.$$"
  {
    transport_sync "$src" "$dst" "$del_opt"
    echo $? > "$_rsync_rc"
  } | tee "$_rsync_out" | humanize
  _status="$(cat "$_rsync_rc" 2>/dev/null || echo 1)"
  rm -f "$_rsync_rc"

  # Raw output stays in $_rsync_out, so the leftover check below still reads
  # rsync's own wording. Only what reaches the log is rewritten.
  # rclone reports a failed item as "ERROR : path: reason", rsync as
  # "rsync: ...". Either way these are the items, not the run.
  _errs="/tmp/media-sync.errs.$$"
  grep -E '^[0-9/]+ [0-9:]+ ERROR : |^rsync: ' "$_rsync_out" > "$_errs" 2>/dev/null || : > "$_errs"

  tally "$label" "$_rsync_out"

  # rsync leaves a folder behind when excluded files are still inside it.
  # Only clear those up when asked to, and only for the paths rsync named.
  if [ -n "$del_opt" ] && [ -s "$_rsync_out" ]; then
    _stuck="$(sed -n 's/^cannot delete non-empty directory: //p' "$_rsync_out")"
    if [ -n "$_stuck" ]; then
      if [ "$FORCE_REMOVAL" -eq 1 ]; then
        printf '%s\n' "$_stuck" | while IFS= read -r leftover; do
          remove_leftover "$dst" "$leftover"
        done
      else
        _n="$(printf '%s\n' "$_stuck" | wc -l | tr -d ' ')"
        log "[$label] $_n folder(s) stayed behind because excluded files are still inside:"
        printf '%s\n' "$_stuck" | sed 's/^/      /'
        log "[$label] turn on \"Remove leftover folders\" in the settings to clear these"
      fi
    fi
  fi
  rm -f "$_rsync_out"

  if [ "$_status" -ne 0 ]; then
    if [ "$PROTOCOL" = "webdav" ]; then _tool=rclone; else _tool=rsync; fi
    # A failure that names the items it could not handle is not the same as
    # one that could not start. Aborting on the first meant a single
    # unreadable path stopped every other file, and every later folder pair,
    # from syncing at all.
    _failed=0
    if [ -s "$_errs" ]; then
      _failed="$(wc -l < "$_errs" | tr -d ' ')"
      # Record them with the rest of what the run did, so the summary can say
      # what did not go as well as what did.
      awk -v label="$label" '
        BEGIN { TAB = sprintf("%c", 9) }
        {
          line = $0
          sub(/^[^ ]* [^ ]* ERROR *: /, "", line)
          sub(/^rsync: /, "", line)
          printf "%s%sfailed%s%s\n", label, TAB, TAB, line
        }
      ' "$_errs" >> "$CHANGES_FILE"
    fi
    if [ "$_failed" -gt 0 ]; then
      RUN_HAD_ERRORS=1
      log "[$label] $_failed item(s) could not be transferred:"
      head -n 10 "$_errs" | sed 's/^/      /'
      [ "$_failed" -gt 10 ] && log "      ... and $(( _failed - 10 )) more"
      log "[$label] the rest of this pair went through - the run will be reported as failed"
    else
      rm -f "$_errs"
      die "[$label] $_tool failed (exit $_status)"
    fi
  fi
  rm -f "$_errs"
}

# ---- skipping a pair that cannot have changed ------------------------------
# Nextcloud gives a folder a new etag whenever anything inside it is updated,
# and the change carries up to the parents. So one request against a pair's
# root answers "has anything changed on the server", where the alternative is
# listing every directory below it.
#
# Each pair keeps one small file: its contents are the etag as of the last
# completed sync, and its modification time is when that sync happened, which
# is what the local side gets compared against.

# Not every find understands -quit, and one that does not prints an error and
# gives up. Reading that as "nothing has changed" would hide every deletion
# made on this side, so which form to use is settled once, here.
if find . -maxdepth 0 -quit >/dev/null 2>&1; then FIND_QUIT="-quit"; else FIND_QUIT=""; fi

# Whether anything in the local half of a pair has been touched since the
# stamp was written. A change moves the time of the file; a deletion moves the
# time of the folder that held it.
#
# Anything this cannot establish counts as changed. That is the rule
# everywhere else in this file, and it matters most here: a find that fails
# prints nothing, and treating nothing as "all quiet" is exactly how files
# deleted on this side go unnoticed.
LOCAL_CHANGE=""
local_changed() {   # $1 = stamp file, $2 = local path
  LOCAL_CHANGE=""
  [ -f "$1" ] || return 0
  [ -d "$2" ] || return 0
  if LOCAL_CHANGE="$(find "$2" -newer "$1" -print $FIND_QUIT 2>/dev/null)"; then
    [ -n "$LOCAL_CHANGE" ] || return 1
    return 0
  fi
  LOCAL_CHANGE=""
  return 0
}

# Most changed folders worth naming. Past this the filter stops being cheaper
# than the comparison it saves, so the whole pair is compared instead.
MAX_NARROW_DIRS="${MAX_NARROW_DIRS:-200}"

# Include rules covering the folders that changed on this side.
#
# The server-side descent cannot see these - a deletion here moves nothing
# there - and until now that meant comparing the whole pair whenever anything
# here had moved, which on a large share is the slowest thing the app does.
#
# One walk gives every path whose time moved. What matters is the folder each
# one sits in: deleting a file moves the folder holding it, deleting a folder
# moves its parent, and changing a file in place moves only the file. Taking
# the folder in all three cases covers all three.
#
# Prints nothing and returns non-zero when it cannot narrow usefully. The
# caller then compares the whole pair, which is what it would have done anyway.
local_filter() {   # $1 = stamp file, $2 = local path
  [ -f "$1" ] || return 1
  [ -d "$2" ] || return 1

  _lfd="/tmp/media-sync.lfd.$$"
  _lff="/tmp/media-sync.lff.$$"
  _lfa="/tmp/media-sync.lfa.$$"
  if ! find "$2" -newer "$1" -type d -print > "$_lfd" 2>/dev/null; then
    rm -f "$_lfd" "$_lff"; return 1
  fi
  if ! find "$2" -newer "$1" -type f -print > "$_lff" 2>/dev/null; then
    rm -f "$_lfd" "$_lff"; return 1
  fi
  { cat "$_lfd"; sed 's|/[^/]*$||' "$_lff"; } | sort -u > "$_lfa"
  rm -f "$_lfd" "$_lff"

  _lfout="$(awk -v base="${2%/}" -v cap="$MAX_NARROW_DIRS" '
    BEGIN { BS = sprintf("%c", 92); n = 0 }
    # A name is a literal here, not a pattern, so the characters a filter
    # reads as wildcards are escaped by code point.
    function esc(s,   out, i, c) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (index("*?[]" BS, c) > 0) out = out BS
        out = out c
      }
      return out
    }
    # The pair root itself moving means something was added or removed
    # directly in it. A top-level folder that has gone leaves nothing to name,
    # so that case gives up and the whole pair is compared.
    $0 == base { root = 1; next }
    substr($0, 1, length(base) + 1) != base "/" { next }
    {
      rel = substr($0, length(base) + 2)
      if (rel == "" || (rel in seen)) next
      seen[rel] = 1
      order[++n] = rel
    }
    END {
      if (root || n == 0 || n > cap) exit 1
      print "+ /*"
      for (i = 1; i <= n; i++) {
        e = esc(order[i])
        print "+ /" e "/"
        print "+ /" e "/**"
        # Everything on the way to it has to stay traversable.
        m = split(order[i], seg, "/")
        acc = ""
        for (j = 1; j < m; j++) {
          if (seg[j] == "") continue
          acc = acc seg[j] "/"
          print "+ /" esc(acc)
        }
      }
    }
  ' "$_lfa")" || { rm -f "$_lfa"; return 1; }
  rm -f "$_lfa"

  [ -n "$_lfout" ] || return 1
  printf '%s\n' "$_lfout" | sort -u
}

pair_stamp() {   # $1 = pair label
  printf '%s/.pair3-%s' "$STATE_DIR" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
}

# When a pair last synced, taken from the stamp's own modification time.
# Prints nothing if it cannot be read, so callers can leave it out.
stamp_time() {   # $1 = stamp file
  [ -f "$1" ] || return 1
  date -r "$1" '+%Y-%m-%d %H:%M' 2>/dev/null && return 0
  # Not every date understands -r; fall back to the timestamp itself.
  _epoch="$(stat -c %Y "$1" 2>/dev/null)" || return 1
  [ -n "$_epoch" ] || return 1
  date -d "@$_epoch" '+%Y-%m-%d %H:%M' 2>/dev/null
}

# The etag of one folder on the server, or nothing if it cannot be read.
remote_etag() {   # $1 = path below the WebDAV root
  command -v curl >/dev/null 2>&1 || return 0
  curl -sS -u "$WEBDAV_USER:$WEBDAV_PASS" -X PROPFIND -H 'Depth: 0'       --max-time 30       --data '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>'       "${WEBDAV_URL%/}/$1" 2>/dev/null     | sed -n 's/.*<[A-Za-z0-9]*:*getetag>\(.*\)<\/[A-Za-z0-9]*:*getetag>.*/\1/p' \
    | sed 's/&quot;//g; s/"//g' \
    | head -1
}

# True when the pair can be skipped. Anything unknown counts as changed, so a
# failure to read the etag costs a full scan rather than a missed sync.
pair_unchanged() {   # $1 = label, $2 = remote path, $3 = local path
  [ "$SKIP_UNCHANGED" -eq 1 ] || return 1
  [ "$PROTOCOL" = "webdav" ] || return 1
  case "$MODE" in sync|dry_run) ;; *) return 1 ;; esac

  _stamp="$(pair_stamp "$1")"
  [ -f "$_stamp" ] || return 1

  # Items still waiting for a review decision keep the pair live, however
  # quiet both sides have been. They have to be reported again, and a skipped
  # pair contributes nothing to the state file - so skipping here would clear
  # the very notification that is asking about them.
  if [ -s "$PENDING_TSV" ] && awk -F "$TAB" -v a="$1 pull" -v b="$1 push" \
       '$1 == a || $1 == b { hit = 1; exit } END { exit hit ? 0 : 1 }' \
       "$PENDING_TSV"; then
    return 1
  fi

  _now="$(remote_etag "$2")"
  [ -n "$_now" ] || return 1
  [ "$_now" = "$(cat "$_stamp" 2>/dev/null)" ] || return 1

  # A local change moves the time of the file, a local deletion the time of
  # the folder that held it, so both are caught.
  local_changed "$_stamp" "$3" && return 1

  return 0
}

record_pair_state() {   # $1 = label, $2 = remote path
  [ "$SKIP_UNCHANGED" -eq 1 ] || return 0
  [ "$PROTOCOL" = "webdav" ] || return 0
  [ "$MODE" = "sync" ] || return 0

  _now="$(remote_etag "$2")"
  [ -n "$_now" ] || return 0
  mkdir -p "$STATE_DIR"
  printf '%s\n' "$_now" > "$(pair_stamp "$1")"
  seed_pair_dirs "$1" "$2"
}

TAB="$(printf '\t')"

# Where a pair's per-folder tags are remembered: "path<tab>tag" per folder.
pair_dirs() {   # $1 = pair label
  printf '%s/.dirs-%s' "$STATE_DIR" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_')"
}

# One folder's immediate children: "isdir<tab>raw<tab>tag<tab>name".
#
# The name is empty when the raw form holds anything outside plain ASCII. awk
# cannot be relied on to rebuild a multi-byte character identically on every
# implementation, and a name rebuilt wrongly would name the wrong folder. An
# empty name is treated as "changed" by the caller, so such a folder is synced
# rather than guessed at.
propfind_children() {   # $1 = path below the WebDAV root
  _b="${WEBDAV_URL#*://}"
  _b="/${_b#*/}"
  curl -sS -u "$WEBDAV_USER:$WEBDAV_PASS" -X PROPFIND -H 'Depth: 1' \
      --max-time 60 \
      --data '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/><d:resourcetype/></d:prop></d:propfind>' \
      "${WEBDAV_URL%/}/$1" 2>/dev/null \
    | awk -v prefix="${_b%/}/$1" '
        BEGIN { QT = sprintf("%c", 34) }
        function hex2dec(h,   d, i, c, v) {
          d = 0
          for (i = 1; i <= length(h); i++) {
            c = tolower(substr(h, i, 1))
            v = index("0123456789abcdef", c) - 1
            if (v < 0) return -1
            d = d * 16 + v
          }
          return d
        }
        function urldecode(s,   out, i, c, n) {
          out = ""
          i = 1
          while (i <= length(s)) {
            c = substr(s, i, 1)
            if (c == "%") {
              if (i + 2 > length(s)) return ""
              n = hex2dec(substr(s, i + 1, 2))
              if (n < 32 || n > 126) return ""
              out = out sprintf("%c", n)
              i = i + 3
            } else {
              out = out c
              i = i + 1
            }
          }
          return out
        }
        function field(block, name,   v) {
          if (!match(block, "<[a-zA-Z0-9]*:*" name ">[^<]*")) return ""
          v = substr(block, RSTART, RLENGTH)
          sub("^<[a-zA-Z0-9]*:*" name ">", "", v)
          return v
        }
        { buf = buf $0 }
        END {
          n = split(buf, part, "</[a-zA-Z0-9]*:*response>")
          for (i = 1; i <= n; i++) {
            href = field(part[i], "href")
            if (href == "") continue
            etag = field(part[i], "getetag")
            gsub("&quot;", "", etag)
            gsub(QT, "", etag)
            isdir = (part[i] ~ "<[a-zA-Z0-9]*:*collection[ ]*/>") ? 1 : 0
            if (substr(href, 1, length(prefix)) != prefix) continue
            rest = substr(href, length(prefix) + 1)
            sub("/$", "", rest)
            if (rest == "") continue
            if (index(rest, "/") > 0) continue
            printf "%d\t%s\t%s\t%s\n", isdir, rest, etag, urldecode(rest)
          }
        }
      '
}

# Fold what was just seen into what was remembered, keeping entries for folders
# this run had no reason to visit. Replacing the file outright would make every
# unvisited folder look new next time, which is the opposite of the point.
merge_dirs() {   # $1 = seen file, $2 = store
  [ -s "$1" ] || return 0
  _tmp="$2.new"
  awk -F "$TAB" '
    NR == FNR { fresh[$1] = $0; next }
    !($1 in fresh) { print }
    END { for (k in fresh) print fresh[k] }
  ' "$1" "$2" > "$_tmp" 2>/dev/null && mv "$_tmp" "$2"
  rm -f "$_tmp"
}

# Filter lines limiting a run to the folders that changed, or nothing at all
# when that cannot be worked out - in which case the caller does the full scan
# it would have done anyway.
changed_filter() {   # $1 = label, $2 = pair root below the WebDAV root
  [ "$PROTOCOL" = "webdav" ] || return 1
  [ "$CHANGE_DEPTH" -gt 0 ] || return 1
  command -v curl >/dev/null 2>&1 || return 1
  # An include list is already a whitelist. Combining two is a good way to
  # sync the wrong thing, so the descent stands aside.
  [ -z "$(clean_list "$INCLUDE_DIRS")" ] || return 1

  _known="$(pair_dirs "$1")"
  [ -s "$_known" ] || return 1

  _seen="/tmp/media-sync.seen.$"
  _inc="/tmp/media-sync.inc.$"
  _level="/tmp/media-sync.level.$"
  _next="/tmp/media-sync.next.$"
  : > "$_seen"; : > "$_inc"; : > "$_next"
  printf '\n' > "$_level"

  _depth="$CHANGE_DEPTH"
  while [ "$_depth" -gt 0 ] && [ -s "$_level" ]; do
    : > "$_next"
    while IFS= read -r _p; do
      _kids="$(propfind_children "$2$_p")"
      if [ -z "$_kids" ]; then
        printf -- '+ /%s**\n' "$_p" >> "$_inc"
        continue
      fi

      # This folder's own tag moved, and a file sitting directly in it may be
      # the reason.
      printf -- '+ /%s*\n' "$_p" >> "$_inc"

      # A child that was remembered and is no longer listed has been removed.
      # Take the subtree rather than work out which one it was.
      _before="$(awk -F "$TAB" -v p="$_p" '
        substr($1, 1, length(p)) == p && index(substr($1, length(p) + 1), "/") == 0 { c++ }
        END { print c + 0 }' "$_known")"
      _nowc="$(printf '%s\n' "$_kids" | wc -l | tr -d ' ')"
      if [ "$_before" -gt "$_nowc" ]; then
        printf -- '+ /%s**\n' "$_p" >> "$_inc"
        continue
      fi

      printf '%s\n' "$_kids" | while IFS="$TAB" read -r _isdir _raw _tag _name; do
        [ -n "$_raw" ] || continue
        _path="$_p$_raw"
        printf '%s\t%s\n' "$_path" "$_tag" >> "$_seen"
        [ "$_isdir" = "1" ] || continue

        _was="$(awk -F "$TAB" -v k="$_path" '$1 == k { print $2; exit }' "$_known")"
        [ "$_was" = "$_tag" ] && continue

        if [ "$_depth" -gt 1 ] && [ -n "$_name" ]; then
          printf '%s%s/\n' "$_p" "$_name" >> "$_next"
        else
          printf -- '+ /%s%s/**\n' "$_p" "${_name:-$_raw}" >> "$_inc"
        fi
      done
    done < "$_level"
    mv "$_next" "$_level"
    _depth=$(( _depth - 1 ))
  done

  # Whatever the descent still held when it ran out of depth.
  while IFS= read -r _p; do
    [ -n "$_p" ] || continue
    printf -- '+ /%s**\n' "$_p" >> "$_inc"
  done < "$_level"

  rm -f "$_level" "$_next"

  if [ ! -s "$_inc" ]; then
    rm -f "$_inc" "$_seen"
    return 1
  fi

  # Every folder on the way to an included one has to be traversable.
  awk '
    {
      print
      if (substr($0, 1, 3) != "+ /") next
      path = substr($0, 4)
      n = split(path, seg, "/")
      acc = ""
      for (i = 1; i < n; i++) {
        if (seg[i] == "") continue
        acc = acc seg[i] "/"
        print "+ /" acc
      }
    }
  ' "$_inc" | sort -u

  merge_dirs "$_seen" "$_known"
  rm -f "$_inc" "$_seen"
  return 0
}

# Remember the top level of a pair, so a later run has something to compare
# against. Deeper levels fill in as the descent visits them; until they do they
# read as changed, which costs a wider sync and never a missed one.
seed_pair_dirs() {   # $1 = label, $2 = pair root
  [ "$PROTOCOL" = "webdav" ] || return 0
  [ "$CHANGE_DEPTH" -gt 0 ] || return 0
  command -v curl >/dev/null 2>&1 || return 0

  _kids="$(propfind_children "$2")"
  [ -n "$_kids" ] || return 0
  _seed="/tmp/media-sync.seed.$"
  printf '%s\n' "$_kids" | awk -F "$TAB" '$2 != "" { print $2 "\t" $3 }' > "$_seed"
  mkdir -p "$STATE_DIR"
  _store="$(pair_dirs "$1")"
  [ -f "$_store" ] || : > "$_store"
  merge_dirs "$_seed" "$_store"
  rm -f "$_seed"
}

# ---- applying review decisions ---------------------------------------------
# Home Assistant records one line per reviewed folder: action, label, folder.
# "keep" copies the candidates back to the side that is missing them, "delete"
# removes them from the side that still has them.
#
# Decisions name folders because that is what a person can review. Actions
# always resolve back to the exact paths recorded in PENDING_TSV - a folder
# holding two candidates may hold hundreds of correctly synced files as well,
# and those must not be touched.

# Locate a pair by name. Prints "<remote spec><tab><local path>".
pair_paths() {   # $1 = pair name
  while IFS='|' read -r _n _rsub _lloc _x; do
    [ "$_n" = "$1" ] || continue
    case "$_rsub" in
      .|"") _rp="${REMOTE_BASE:+$REMOTE_BASE/}" ;;
      *)    _rp="${REMOTE_BASE:+$REMOTE_BASE/}${_rsub%/}/" ;;
    esac
    printf '%s\t%s\n' "${REMOTE_PREFIX}${_rp}" "${_lloc%/}/"
    return 0
  done <<PAIRS
$SYNC_PAIRS
PAIRS
}

# Candidate paths for one label whose folder was marked with one action.
# A path belongs to a folder when the folder is its prefix, which holds
# whatever depth the grouping happened to pick.
select_paths() {   # $1 = label, $2 = keep|delete
  awk -v label="$1" -v action="$2" -v dec="$DECISIONS_FILE" '
    BEGIN {
      FS = sprintf("%c", 9)
      while ((getline line < dec) > 0) {
        split(line, f, FS)
        if (f[1] == action && f[2] == label) grp[f[3]] = 1
      }
      close(dec)
    }
    function in_group(p, g) {
      if (g == "(root)") return (index(p, "/") == 0)
      return (substr(p, 1, length(g) + 1) == g "/")
    }
    $1 == label {
      for (g in grp) if (in_group($3, g)) { print $3; next }
    }
  ' "$PENDING_TSV"
}

resolve_decisions() {
  if [ ! -s "$DECISIONS_FILE" ]; then
    log "no decisions to apply"
    return 0
  fi
  if [ ! -s "$PENDING_TSV" ]; then
    log "no recorded candidates left to act on"
    rm -f "$DECISIONS_FILE"
    return 0
  fi

  _acted="/tmp/media-sync.acted.$$"
  : > "$_acted"

  awk 'BEGIN { FS = sprintf("%c", 9) } { print $2 }' "$DECISIONS_FILE" \
    | sort -u | while IFS= read -r label; do
    [ -n "$label" ] || continue

    _name="${label% *}"
    _dir="${label##* }"
    _pp="$(pair_paths "$_name")"
    if [ -z "$_pp" ]; then
      log "[$label] that folder pair no longer exists - skipped"
      continue
    fi
    _remote="$(printf '%s' "$_pp" | cut -f1)"
    _local="$(printf '%s' "$_pp" | cut -f2)"
    case "$_dir" in
      pull) _holder="$_local";  _other="$_remote" ;;
      push) _holder="$_remote"; _other="$_local" ;;
      *)    log "[$label] unrecognised direction - skipped"; continue ;;
    esac

    build_filter ""

    # --- keep: copy the candidates to the side that is missing them ---------
    _keep="/tmp/media-sync.keep.$$"
    select_paths "$label" keep > "$_keep"
    if [ -s "$_keep" ]; then
      _n="$(wc -l < "$_keep" | tr -d ' ')"
      log "[$label] keeping $_n item(s) - copying to the other side"
      if [ "$DRY_RUN" -eq 1 ]; then
        log "[$label] dry run - nothing copied"
      elif transport_copy_files "$_holder" "$_other" "$_keep" | humanize; then
        awk -v l="$label" 'BEGIN{T=sprintf("%c",9)} {print l T $0}' "$_keep" >> "$_acted"
      else
        log "[$label] could not copy the kept items"
      fi
    fi
    rm -f "$_keep"

    # --- delete: only what is still genuinely missing on the other side -----
    _del="/tmp/media-sync.del.$$"
    select_paths "$label" delete > "$_del"
    if [ -s "$_del" ]; then
      _n="$(wc -l < "$_del" | tr -d ' ')"
      log "[$label] $_n item(s) marked for deletion - re-checking before removing"
      _still="/tmp/media-sync.still.$$"
      scan_deletes "$_other" "$_holder" > "$_still" 2>/dev/null || : > "$_still"
      if [ -s "$UNREADABLE_FILE" ]; then
        log "[$label] $(wc -l < "$UNREADABLE_FILE" | tr -d ' ') folder(s) could not be read on the other side - anything inside them stays"
      fi
      _go="/tmp/media-sync.go.$$"
      awk 'NR==FNR { want[$0]=1; next } ($0 in want)' "$_del" "$_still" > "$_go"
      _skipped=$(( _n - $(wc -l < "$_go" | tr -d ' ') ))
      [ "$_skipped" -gt 0 ] && log "[$label] $_skipped no longer missing on the other side - left alone"
      if [ "$DRY_RUN" -eq 1 ]; then
        log "[$label] dry run - nothing deleted"
      elif remove_leftovers "$_holder" "$_go"; then
        awk -v l="$label" 'BEGIN { T = sprintf("%c", 9) } { print l T $0 }' \
          "$_go" >> "$_acted"
      else
        log "[$label] these stay in the review and can be tried again"
      fi
      rm -f "$_still" "$_go"
    fi
    rm -f "$_del"
  done

  # Whatever was not acted on is still pending, so the review list shrinks
  # instead of emptying.
  if [ -s "$_acted" ]; then
    awk 'BEGIN { FS = sprintf("%c", 9); OFS = FS }
         NR == FNR { done[$1 FS $2] = 1; next }
         !(($1 FS $3) in done)' "$_acted" "$PENDING_TSV" > "$PENDING_FILE"
  else
    cp "$PENDING_TSV" "$PENDING_FILE"
  fi
  rm -f "$_acted"
  [ "$DRY_RUN" -eq 1 ] || rm -f "$DECISIONS_FILE"
}

# ---- step 4: run both directions for every pair ----------------------------
[ "$DRY_RUN" -eq 1 ] && log "DRY RUN - no files will be written"
[ "$SCAN_ONLY" -eq 1 ] && log "SCAN ONLY - looking for deletion candidates"
log "direction: $DIRECTION"
[ -n "$(clean_list "$INCLUDE_DIRS")" ] \
  && log "include filter active: $(clean_list "$INCLUDE_DIRS" | tr '\n' ' ')"

FILTER_OPT="--exclude-from=$FILTER_FILE"

# A resolve run only applies decisions - it never syncs.
if [ "$RESOLVE" -eq 1 ]; then
  resolve_decisions
  FINISHED=1
  write_state ok ""
  log "Review decisions applied"
  exit 0
fi

while IFS='|' read -r name rsub lloc pair_excl; do
  [ -n "$name" ] || continue

  case "$rsub" in
    .|"") rpath="${REMOTE_BASE:+$REMOTE_BASE/}" ;;
    *)    rpath="${REMOTE_BASE:+$REMOTE_BASE/}${rsub%/}/" ;;
  esac
  lpath="${lloc%/}/"
  remote="${REMOTE_PREFIX}${rpath}"
  log "[$name] remote is $remote"

  build_filter "$pair_excl"
  [ "$MODE" = "sync" ] && mkdir -p "$lpath"

  # Deletions are resolved per direction *before* the merge: once both sides
  # have been merged, nothing looks deleted any more.
  # Nothing changed at all is decided first, and costs one request.
  if pair_unchanged "$name" "$rpath" "$lpath"; then
    _when="$(stamp_time "$(pair_stamp "$name")" || true)"
    log "[$name] nothing has changed on either side since the last sync${_when:+ at $_when} - skipped"
    log "      the server tag is unchanged and nothing under $lpath is newer than then"
    continue
  fi

  # Something changed. Work out how much of the tree that actually covers, so
  # the comparison is limited to it rather than to everything.
  #
  # Both sides have to be accounted for. The server-side descent follows
  # folders whose tag moved there, and a change made here moves nothing there,
  # so narrowing by that alone would leave out the very folder that changed on
  # this side. The two answers are added together, and if either side cannot
  # give one the pair is compared in full.
  _narrow=""
  if local_changed "$(pair_stamp "$name")" "$lpath"; then
    if _lf="$(local_filter "$(pair_stamp "$name")" "$lpath")" && [ -n "$_lf" ] \
       && _rf="$(changed_filter "$name" "$rpath")" && [ -n "$_rf" ]; then
      _narrow="$(printf '%s\n%s\n' "$_rf" "$_lf" | sort -u)"
      _here="$(printf '%s\n' "$_lf" | grep -c -- '/[*][*]$' || true)"
      _there="$(printf '%s\n' "$_rf" | grep -c -- '/[*][*]$' || true)"
      log "[$name] $_here folder(s) changed here and $_there on the server - comparing only those"
    else
      log "[$name] this side has changed too widely to narrow - comparing the whole pair"
    fi
  elif _rf="$(changed_filter "$name" "$rpath")" && [ -n "$_rf" ]; then
    _narrow="$_rf"
    _there="$(printf '%s\n' "$_rf" | grep -c -- '/[*][*]$' || true)"
    log "[$name] $_there folder(s) changed on the server and nothing here - comparing only those"
  fi
  if [ -n "$_narrow" ]; then
    printf '%s\n' "$_narrow" >> "$FILTER_FILE"
    printf -- '- **\n' >> "$FILTER_FILE"
  fi

  # Every scan runs before any transfer, so that what one direction is about
  # to ask about is not quietly put back by the other. See scan_one_way.
  : > "$HOLD_FILE"
  _pull_del=""; _push_del=""
  if [ "$DO_PULL" -eq 1 ]; then scan_one_way "$name pull" "$remote" "$lpath"; _pull_del="$DEL_OPT"; fi
  if [ "$DO_PUSH" -eq 1 ]; then scan_one_way "$name push" "$lpath"  "$remote"; _push_del="$DEL_OPT"; fi
  apply_holds

  if [ "$DO_PULL" -eq 1 ]; then transfer_one_way "$name pull" "$remote" "$lpath" "$_pull_del"; fi
  if [ "$DO_PUSH" -eq 1 ]; then transfer_one_way "$name push" "$lpath"  "$remote" "$_push_del"; fi

  # A pair still holding items the review has not answered for has not settled,
  # so it must not be stamped as done: the next run would see two quiet sides,
  # skip the pair, and the report would never be raised again. Clearing the
  # stamp also undoes one left behind by an earlier run in that state.
  if [ -s "$HOLD_FILE" ]; then
    rm -f "$(pair_stamp "$name")" 2>/dev/null || true
  else
    record_pair_state "$name" "$rpath"
  fi
done <<EOF
$SYNC_PAIRS
EOF

[ "$MODE" = "sync" ] && [ "$RUN_HAD_ERRORS" -eq 0 ] && LAST_SUCCESS="$(now_iso)"
FINISHED=1
if [ "$RUN_HAD_ERRORS" -eq 1 ]; then
  write_state failed "some items could not be transferred - see the log"
else
  write_state ok ""
fi

# Close every run with what was found, so the outcome is readable without
# scrolling back through the whole run or opening the report file.
summarise_pending() {
  [ -s "$PENDING_FILE" ] || return 0
  _total="$(wc -l < "$PENDING_FILE" | tr -d ' ')"
  log "$_total item(s) exist on one side only and were left alone:"
  awk 'BEGIN { FS = sprintf("%c", 9) } { print $1 }' "$PENDING_FILE" | sort | uniq -c \
    | while read -r _n _label; do
        printf '      %s in [%s]\n' "$_n" "$_label"
      done
  log "Full list: $DELETE_REPORT"
  [ "$MODE" = "sync" ] && log "Confirm or dismiss them from the repair notification in Home Assistant."
  true
}

case "$MODE" in
  dry_run) log "Dry run complete - nothing was changed" ;;
  scan)    log "Scan complete" ;;
  *)       log "Done" ;;
esac

summarise_pending
