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
# directory. A NAS, for example, would be reached with
# REMOTE_HOST=nas.example.com, REMOTE_USER=<user>, REMOTE_PORT=22.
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
# What happens to a file that is new on one side. copy: it goes to the other
# side without asking. ask: it waits in the review, as deletions always do.
NEW_FILES="${NEW_FILES:-ask}"
case "$NEW_FILES" in copy|ask) ;; *) NEW_FILES=ask ;; esac

# How far to follow the change check down the folder tree before giving up and
# taking a whole subtree. 0 is all-or-nothing at the pair root. Each level
# costs a request per changed folder at that level, and narrows what has to be
# compared afterwards.
CHANGE_DEPTH="${CHANGE_DEPTH:-10}"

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
# The report is for reading, never read back, and it lives in /config, which
# goes into every backup. Past this size only its most recent part is kept.
DELETE_REPORT_MAX_BYTES="${DELETE_REPORT_MAX_BYTES:-5242880}"
# Full candidate list, rewritten each run. The review UI groups these by
# folder, but every action resolves back to exact paths from here - a folder
# with two candidates may hold hundreds of properly synced files.
PENDING_TSV="${PENDING_TSV:-$STATE_DIR/pending.tsv}"
# Decisions written by the integration: action 	 label 	 folder
DECISIONS_FILE="${DECISIONS_FILE:-$STATE_DIR/decisions.tsv}"
# What is known about each item in the review - size, times, and when it was
# deleted on the server. See build_pending_info.
PENDING_INFO="${PENDING_INFO:-$STATE_DIR/pending-info.tsv}"
# Every file the runs have processed, for people to read: one line each, the
# oldest first, kept for as long as the log. See record_processed.
HISTORY_TSV="${HISTORY_TSV:-$STATE_DIR/history.tsv}"
HISTORY_DAYS="${LOG_KEEP_DAYS:-14}"
case "$HISTORY_DAYS" in ''|*[!0-9]*) HISTORY_DAYS=14 ;; esac
# A first sync can bring in a whole library, so the days alone do not bound it.
HISTORY_MAX="${HISTORY_MAX:-20000}"
# Most of them named at the end of a run in the log.
PROCESSED_SHOWN="${PROCESSED_SHOWN:-200}"
# Most items asked about on the server per folder pair and run. The rest are
# asked about on the runs after.
MAX_DETAILS_FETCH="${MAX_DETAILS_FETCH:-2000}"
# Most folder groups to show before rolling up to a shallower level.
MAX_GROUPS="${MAX_GROUPS:-40}"

LOCK_DIR="${LOCK_DIR:-/tmp/media-sync.lock}"
FILTER_FILE="/tmp/media-sync.filter.$$"
PENDING_FILE="/tmp/media-sync.pending.$$"
# What a run moved: "label<tab>verb<tab>path<tab>time" per item, so the summary
# can be reported afterwards instead of only appearing in the log as it goes by.
CHANGES_FILE="/tmp/media-sync.changes.$$"
# The files this run processed, in the format of HISTORY_TSV.
PROCESSED_FILE="/tmp/media-sync.processed.$$"
PROCESSED_DONE=0
# Folders the delete scan could not read. A folder that cannot be listed looks
# exactly like an empty one, so everything inside it appears to be missing.
# The scan runs inside a command substitution and so cannot pass a variable
# back to its caller - it leaves the folders here instead.
UNREADABLE_FILE="/tmp/media-sync.unreadable.$$"
# Why a scan got no answer at all - the pair could not be listed, or the
# server not reached. Empty when the scan worked.
SCAN_FAILED_FILE="/tmp/media-sync.scanfailed.$$"
# The details of the review as this run leaves it, and when each pair was
# last known to be in step before this run began.
INFO_FILE="/tmp/media-sync.info.$$"
SYNCED_BEFORE_FILE="/tmp/media-sync.syncedbefore.$$"
# Telling new files from deleted ones, see open_known. For the pair at hand:
# what the comparison said about each file, what the local folder held before
# anything moved, the new files to copy, which folders were compared, and
# which could not be read. For the run: why each item is in the review.
SIDES_FILE="/tmp/media-sync.sides.$$"
SNAP_FILE="/tmp/media-sync.snap.$$"
ADDED_FILE="/tmp/media-sync.added.$$"
AREA_FILE="/tmp/media-sync.area.$$"
BAD_DIRS_FILE="/tmp/media-sync.baddirs.$$"
REASON_FILE="/tmp/media-sync.reason.$$"
KNOWN_FILE=""; KNOWN_ID=""; KNOWN_OK=0; SNAP_OK=0
AREA_ALL=1; AREA_TOP=1
# Whether the last comparison got to its end, and the last transfer through.
SCAN_COMPLETE=0
TRANSFER_OK=0
# Paths the review has not answered for yet. Until it does, neither side may
# act on them. Copying one back would undo the very deletion the review is
# asking about, and a later "delete it on the other side" would then leave the
# copy that had just been restored - so the same file comes back round as a
# candidate in the opposite direction, run after run.
HOLD_FILE="/tmp/media-sync.hold.$$"
# The review list as the previous run left it. Whatever this run does not look
# at again - a pair skipped as unchanged, a direction this run does not sync -
# is carried over from here, still waiting and still held.
PREV_PENDING="/tmp/media-sync.prevpending.$$"
# Paths in the current pair that did not go through: a transfer that failed, a
# folder that could not be read. Kept with the pair, so the next run looks at
# them again even when nothing around them has changed.
RETRY_FILE="/tmp/media-sync.retry.$$"
# What the server said about the folders the change check visited, and which
# of them have gone. Held back until the pair has synced; see record_pair_state.
SEEN_FILE="/tmp/media-sync.seen.$$"
GONE_FILE="/tmp/media-sync.gone.$$"
# Taken as each pair starts: the time later changes count from, and what the
# top of the local folder held then.
PAIR_MARK="/tmp/media-sync.mark.$$"
PAIR_TOP="/tmp/media-sync.top.$$"
NARROW_FILE="/tmp/media-sync.narrow.$$"
WHY_FILE="/tmp/media-sync.why.$$"
# What a narrowed comparison covers, for the log, and the server folders the
# change check looked at for the first time.
COVER_FILE="/tmp/media-sync.cover.$$"
NEW_DIRS_FILE="/tmp/media-sync.newdirs.$$"
# The status of the change check's last folder request, for the log.
PROPFIND_STATUS=""
# The pair's own excludes, for the change check to skip what the sync skips.
PAIR_EXCLUDES=""
PAIR_ETAG=""
PAIR_TOP_OK=0
STORE_FRESH=0
# Set when a pair could not be synced at all this run. It is then neither
# transferred nor recorded as settled, and the next run tries it again.
PAIR_FAILED=0
# The pairs that could not be synced, for the result Home Assistant shows.
FAILED_PAIRS=""
# What applying the review came to: items carried out, and items that could
# not be and stay in the review.
RESOLVE_DONE=0
RESOLVE_LEFT=0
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
# Compare everything this run, ignoring the server's word that a folder has
# not changed. The records are still written afterwards, and a full
# comparison is the best starting point they can have.
FULL=0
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
    --full)            FULL=1;          FWD="$FWD --full" ;;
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

# Office programs keep a small file next to a document for as long as it is
# open: .~lock.<name># from LibreOffice, ~$<name> from Microsoft Office. It
# comes and goes with every edit, so syncing it would copy it as a new file
# and then ask about it as a deleted one. These are left out whatever the list
# of excludes says, since a list saved in Home Assistant is not changed by an
# update. Not while answers from the review are carried out: one that was
# already waiting there can still be dealt with.
if [ "$MODE" != "resolve" ]; then
  EXCLUDE_PATTERNS="$EXCLUDE_PATTERNS
.~lock.*#
~\$*"
fi

now_iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
TAB="$(printf '\t')"

STARTED="$(now_iso)"
RUN_EPOCH="$(date +%s)"
PAIR_START_EPOCH="$RUN_EPOCH"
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

# The public half of the app's SSH key, for Home Assistant to show on the
# Media Sync device - only over SSH, and only the public half. The private key
# never leaves its folder.
ssh_public_key() {
  [ "${PROTOCOL:-}" = "ssh" ] || return 0
  [ -n "${REMOTE_KEY:-}" ] && [ -r "${REMOTE_KEY}.pub" ] || return 0
  head -n 1 "${REMOTE_KEY}.pub" | tr -d '\r'
}

# Where each folder pair lives, for the review to say: the folder on Home
# Assistant, the folder on the server - as Nextcloud's own file list shows it,
# or as user@host:path over SSH - and, for Nextcloud, the address of its web
# interface. Empty until the connection has been set up.
pairs_json() {
  [ -n "${REMOTE_PREFIX:-}" ] || return 0
  _pj_web=""; _pj_sub=""
  if [ "$PROTOCOL" = "webdav" ]; then
    case "$WEBDAV_URL" in
      */remote.php/dav/files/*)
        _pj_web="${WEBDAV_URL%%/remote.php/dav/files/*}"
        _pj_sub="${WEBDAV_URL#*/remote.php/dav/files/}"
        case "$_pj_sub" in */*) _pj_sub="${_pj_sub#*/}" ;; *) _pj_sub="" ;; esac
        ;;
    esac
  fi
  _pj_sep=""
  while IFS='|' read -r _pj_n _pj_rsub _pj_lloc _pj_x; do
    [ -n "$_pj_n" ] || continue
    case "$_pj_rsub" in
      .|"") _pj_rp="${REMOTE_BASE:+$REMOTE_BASE/}" ;;
      *)    _pj_rp="${REMOTE_BASE:+$REMOTE_BASE/}${_pj_rsub%/}/" ;;
    esac
    if [ "$PROTOCOL" = "webdav" ]; then
      _pj_server="/$_pj_sub$_pj_rp"
    else
      _pj_server="$REMOTE_PREFIX$_pj_rp"
    fi
    printf '%s{"name": "%s", "local": "%s", "server": "%s", "web": "%s"}' "$_pj_sep" \
      "$(json_escape "$_pj_n")" "$(json_escape "${_pj_lloc%/}/")" \
      "$(json_escape "$_pj_server")" "$(json_escape "$_pj_web")"
    _pj_sep=", "
  done <<PAIRS
$SYNC_PAIRS
PAIRS
}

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
      if (verb == "failed" && fx[lab] < EX && path != "") { fx[lab]++; broken[lab, fx[lab]] = path }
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
        # What did not go, each as "path: reason".
        o = o "]," q("failed_examples") ":["
        for (j = 1; j <= fx[lab]; j++) {
          if (j > 1) o = o ","
          o = o q(broken[lab, j])
        }
        o = o "]}"
        if (out != "") out = out ","
        out = out o
      }
      print out
    }
  ' "$CHANGES_FILE"
}

# The review's folder rows, one per line, tab-separated:
#
#   label, side, folder, count, up to two example names joined by \037
#
# Grouped by directory at the deepest level that still fits MAX_GROUPS. Both
# the state file and the end-of-run summary in the log are built from this,
# so the log names exactly the rows the review shows.
pending_groups() {
  [ -s "$PENDING_FILE" ] || return 0
  awk -v MAX="$MAX_GROUPS" -v EX=2 '
    BEGIN { FS = sprintf("%c", 9); OFS = FS; SEP = sprintf("%c", 31) }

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
      if (n == 0) exit 0
      if (MAX == 0) MAX = 40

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

      for (i = 1; i <= seq; i++) {
        split(klist[i], f, SUBSEP)
        print f[1], f[2], f[3], count[klist[i]], ex[klist[i]]
      }
    }
  ' "$PENDING_FILE"
}

pending_json() {
  [ -s "$PENDING_FILE" ] || { printf '\n\n'; return 0; }

  # Older integrations read a flat "label: path" list. Keep feeding them one,
  # capped, so a mismatched pair still shows something rather than silently
  # reporting nothing pending.
  awk -v LEGACY_MAX=200 '
    BEGIN { FS = sprintf("%c", 9); BS = sprintf("%c", 92); QT = sprintf("%c", 34) }
    function esc(s,   out, i, c) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == BS || c == QT) out = out BS c
        else out = out c
      }
      return out
    }
    NR <= LEGACY_MAX {
      if (NR > 1) flat = flat ","
      flat = flat QT esc($1 ": " $3) QT
    }
    END { print flat }
  ' "$PENDING_FILE"

  pending_groups | awk '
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
    {
      one = "{" q("label") ":" q($1)
      one = one "," q("side") ":" q($2)
      one = one "," q("folder") ":" q($3)
      one = one "," q("count") ":" $4
      one = one "," q("examples") ":["
      m = ($5 == "") ? 0 : split($5, e, SEP)
      for (j = 1; j <= m; j++) {
        if (j > 1) one = one ","
        one = one q(e[j])
      }
      one = one "]}"
      out = (NR > 1) ? out "," one : one
    }
    END { print out }
  '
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
    # And what is known about each item, for the review. A run that ends
    # early still carries over what was known.
    if [ "$1" != "running" ]; then
      [ -s "$INFO_FILE" ] || build_pending_info 0 || : > "$INFO_FILE"
      if [ -s "$INFO_FILE" ]; then
        cp "$INFO_FILE" "$PENDING_INFO"
      else
        rm -f "$PENDING_INFO" 2>/dev/null || true
      fi
    fi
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
    rm -f "$PENDING_TSV" "$PENDING_INFO" 2>/dev/null || true
  fi
  # Before the result, so whoever sees a run end finds its files listed.
  [ "$1" = "running" ] || record_processed || true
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
  "pairs": [$(pairs_json)],
  "ssh_public_key": "$(json_escape "$(ssh_public_key)")",
  "error": "$(json_escape "${2:-}")"
}
JSON
}

die() {
  log "ERROR: $*"
  FINISHED=1
  write_state failed "$*"
  show_processed
  exit 1
}

# ---- the files a run processed ---------------------------------------------
# One line per file that was copied, deleted or failed, tab-separated:
#
#   time  action  pair  path  reason
#
# time is in seconds since 1970, action one of uploaded, downloaded, deleted
# and failed, and reason only there for a failure. A file whose content was
# the same on both sides is not in here, whatever became of its date.

# Files an answer from the review was carried out for. They are not part of
# what the run reports as moved, which is about syncing.
note_processed() {   # $1 = action, $2 = pair, $3 = file of paths
  T="$(date +%s)" A="$1" P="$2" awk -v OFS="$TAB" '
    { print ENVIRON["T"], ENVIRON["A"], ENVIRON["P"], $0, "" }
  ' "$3" >> "$PROCESSED_FILE"
}

record_processed() {
  # Once per run, and only for one that changes something.
  [ "$PROCESSED_DONE" -eq 0 ] || return 0
  [ "$DRY_RUN" -eq 0 ] || return 0
  case "$MODE" in sync|resolve) ;; *) return 0 ;; esac
  PROCESSED_DONE=1
  _pnow="$(date +%s)"

  if [ -s "$CHANGES_FILE" ]; then
    NOW="$_pnow" awk '
      BEGIN { FS = OFS = sprintf("%c", 9) }
      {
        pair = $1; way = ""
        if (match(pair, / (push|pull)$/)) {
          way = substr(pair, RSTART + 1); pair = substr(pair, 1, RSTART - 1)
        }
        path = $3; reason = ""
        if ($2 == "new" || $2 == "updated") act = (way == "pull") ? "downloaded" : "uploaded"
        else if ($2 == "deleted") act = "deleted"
        else if ($2 == "failed") {
          act = "failed"
          if (match(path, /"[^"]+"/)) {
            # rsync names the item in quotes, with its whole path: [sender]
            # send_files failed to open "/media/a.jpg": Permission denied (13)
            reason = substr(path, RSTART + RLENGTH)
            tmp = (path ~ /mkstemp "/)
            path = substr(path, RSTART + 1, RLENGTH - 2)
            # Under the name it has while it arrives: .a.jpg.x7Yz2Q
            if (tmp && match(path, "/[.][^/]*$"))
              path = substr(path, 1, RSTART) substr(path, RSTART + 2, RLENGTH - 9)
          } else if ((i = index(path, ": ")) > 1) {
            reason = substr(path, i + 2); path = substr(path, 1, i - 1)
          }
          sub(/^[: ]+/, "", reason)
          if (length(reason) > 200) reason = substr(reason, 1, 200) "..."
        }
        else next
        print ($4 ~ /^[0-9]+$/ ? $4 : ENVIRON["NOW"]), act, pair, path, reason
      }
    ' "$CHANGES_FILE" >> "$PROCESSED_FILE"
  fi

  if [ -s "$PROCESSED_FILE" ]; then
    # In the order things happened, and without the failures that a later
    # attempt of the same run made good.
    sort -s -n -k1,1 "$PROCESSED_FILE" | awk '
      BEGIN { FS = sprintf("%c", 9) }
      { k = $3 FS $4; n++; line[n] = $0; key[n] = k; bad[n] = ($2 == "failed")
        if (bad[n]) { if (k in fail) drop[n] = 1; fail[k] = 1 } else good[k] = 1 }
      END { for (i = 1; i <= n; i++) if (!(i in drop) && !(bad[i] && (key[i] in good))) print line[i] }
    ' > "$PROCESSED_FILE.s" && mv "$PROCESSED_FILE.s" "$PROCESSED_FILE"
  fi

  # Nothing new, and nothing in the list that is too old: leave it alone.
  _pcut=$(( _pnow - HISTORY_DAYS * 86400 ))
  if [ ! -s "$PROCESSED_FILE" ]; then
    [ -s "$HISTORY_TSV" ] || return 0
    _pold="$(head -n 1 "$HISTORY_TSV" | cut -f1)"
    case "$_pold" in ''|*[!0-9]*) _pold=0 ;; esac
    [ "$_pold" -lt "$_pcut" ] || return 0
  fi
  # A file that cannot be transferred is tried on every run. It is listed when
  # it first fails, and not again until something else has become of it.
  OLD="$HISTORY_TSV" CUT="$_pcut" MAX="$HISTORY_MAX" awk '
    BEGIN {
      FS = sprintf("%c", 9)
      while ((getline l < ENVIRON["OLD"]) > 0) {
        if (split(l, f, FS) < 4 || f[1] + 0 < ENVIRON["CUT"] + 0) continue
        line[++n] = l; last[f[3] FS f[4]] = f[2]
      }
    }
    {
      k = $3 FS $4
      if ($2 == "failed" && last[k] == "failed") next
      last[k] = $2; line[++n] = $0
    }
    END {
      i = n - ENVIRON["MAX"] + 1
      for (i = (i > 1 ? i : 1); i <= n; i++) print line[i]
    }
  ' "$PROCESSED_FILE" > "$HISTORY_TSV.new" && mv "$HISTORY_TSV.new" "$HISTORY_TSV"
}

# The last thing a run says: what became of which file.
show_processed() {
  [ "$VERBOSITY" != "quiet" ] || return 0
  [ -s "$PROCESSED_FILE" ] || return 0
  _pn="$(wc -l < "$PROCESSED_FILE" | tr -d ' ')"
  log "$_pn file(s) processed:"
  head -n "$PROCESSED_SHOWN" "$PROCESSED_FILE" | awk '
    BEGIN { FS = sprintf("%c", 9) }
    {
      act = toupper(substr($2, 1, 1)) substr($2, 2)
      path = (substr($4, 1, 1) == "/") ? $4 : $3 "/" $4
      printf "      %s   %-10s   %s%s\n", strftime("%d %b %H:%M", $1), act, path, ($5 == "" ? "" : " - " $5)
    }
  '
  if [ "$_pn" -gt "$PROCESSED_SHOWN" ]; then
    log "      ... and $(( _pn - PROCESSED_SHOWN )) more, all listed in $HISTORY_TSV"
  fi
}

cleanup() {
  [ "$FINISHED" -eq 0 ] && write_state failed "interrupted"
  [ "${LOCK_HELD:-0}" -eq 1 ] && rmdir "$LOCK_DIR" 2>/dev/null
  rm -f "$FILTER_FILE" "$PENDING_FILE" "$RCLONE_CONF" "$UNREADABLE_FILE" \
        "$CHANGES_FILE" "$PROCESSED_FILE" "$PROCESSED_FILE.s" \
        "$HOLD_FILE" "$FILTER_FILE.hold" \
        "$PREV_PENDING" "$RETRY_FILE" "$SEEN_FILE" "$GONE_FILE" "$SCAN_FAILED_FILE" \
        "$INFO_FILE" "$SYNCED_BEFORE_FILE" \
        "$SIDES_FILE" "$SNAP_FILE" "$ADDED_FILE" "$AREA_FILE" \
        "$BAD_DIRS_FILE" "$REASON_FILE" \
        "$PAIR_MARK" "$PAIR_TOP" "$NARROW_FILE" "$WHY_FILE" \
        "$COVER_FILE" "$NEW_DIRS_FILE" \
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

# Strip blank lines, comments and stray whitespace from a config list. A
# comment is a "#" on its own or followed by a space. Any "#" at all used to
# count, and that dropped real folder names - Synology's #recycle and
# #snapshot among the default excludes - so those folders were synced.
clean_list() {
  printf '%s\n' "$1" \
    | sed 's/[[:space:]]*$//; s/^[[:space:]]*//' \
    | grep -v '^$' | grep -v '^#$' | grep -v '^#[[:space:]]' || true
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
: > "$PROCESSED_FILE"
: > "$PREV_PENDING"
if [ -s "$PENDING_TSV" ]; then
  # Lock files of open documents are not synced any more, so there is nothing
  # left to ask about those that were already waiting.
  awk -F "$TAB" '
    { name = $3; sub("^.*/", "", name) }
    name ~ /^[.]~lock[.].*#$/ || name ~ /^~[$]./ { next }
    { print }
  ' "$PENDING_TSV" > "$PREV_PENDING"
  _locks=$(( $(wc -l < "$PENDING_TSV") - $(wc -l < "$PREV_PENDING") ))
  if [ "$MODE" = "sync" ] && [ "$_locks" -gt 0 ]; then
    log "$_locks lock file(s) of open documents taken off the review - they are not synced any more, and stay where they are"
  fi
fi
: > "$SYNCED_BEFORE_FILE"
: > "$REASON_FILE"
# Whether xargs can take names separated by NUL, which any name can be.
if printf 'x\000' | xargs -0 -r true >/dev/null 2>&1; then XARGS0=1; else XARGS0=0; fi
LAST_SUCCESS="$(prev_field last_success)"

# Neither a dry run nor a scan writes anything, so they take no lock.
if [ "$MODE" = "sync" ]; then
  mkdir "$LOCK_DIR" 2>/dev/null || {
    log "sync already running - skipping"
    FINISHED=1
    exit 0
  }
  LOCK_HELD=1

  # Records from before 2.5.0 meant something slightly different, and the bugs
  # that release fixes may have left them out of step with what is really on
  # either side. Those of 2.5.0 and 2.5.1 could record a pair as synced when
  # the server had refused to list it. The first run compares in full and
  # starts them afresh.
  rm -f "$STATE_DIR"/.pair2-* "$STATE_DIR"/.pair3-* "$STATE_DIR"/.dirs-* \
    "$STATE_DIR"/.pair4-* "$STATE_DIR"/.dirs2-* 2>/dev/null || true

  # Keep the most recent part of an outgrown report, starting at the heading
  # of a scan so no list is cut in half.
  if [ -f "$DELETE_REPORT" ] \
     && [ "$(wc -c < "$DELETE_REPORT" | tr -d ' ')" -gt "$DELETE_REPORT_MAX_BYTES" ]; then
    tail -c "$(( DELETE_REPORT_MAX_BYTES / 2 ))" "$DELETE_REPORT" \
      | awk 'started || /^### [^ ]/ { started = 1; print }' > "$DELETE_REPORT.trim" \
      && mv "$DELETE_REPORT.trim" "$DELETE_REPORT"
    rm -f "$DELETE_REPORT.trim"
    log "NOTE: $DELETE_REPORT had grown past $(( DELETE_REPORT_MAX_BYTES / 1048576 )) MB - kept its most recent part"
  fi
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

# Leave folder times alone. rclone otherwise stamps the folders it passes
# through, all the way up from a file it copies - so one photo pulled into a
# folder four levels down made every folder above it look changed, and the
# next run compared that whole branch again. On the server each of those is a
# request of its own. Older rclone does not know the option, so it is only
# passed when this one does.
if [ "$PROTOCOL" = "webdav" ] \
   && rclone help flags 2>/dev/null | grep -q -- '--no-update-dir-modtime'; then
  RCLONE_BASE="$RCLONE_BASE --no-update-dir-modtime"
fi

# Without these a dead connection is indistinguishable from a slow one, and
# the run waits for ever rather than failing with something to read.
RCLONE_NET="--contimeout 30s --timeout 5m --retries 3 --low-level-retries 5"
[ "$WEBDAV_HTTP1" -eq 1 ] && RCLONE_NET="$RCLONE_NET --disable-http2"

# Whether the per-file lines reach the log. They are always *asked* for, since
# the run summary is counted from them, but at the quieter settings they are
# counted and dropped rather than printed.
#
# The same goes for the totals of rsync and rclone. At summary, rclone's are
# down to a line every five minutes, so a long transfer does not look stuck.
SHOW_FILES=0
if [ "$DRY_RUN" -eq 1 ]; then
  RSYNC_OUT="--dry-run --itemize-changes --stats"
  RCLONE_OUT="--dry-run -v"
  SHOW_FILES=1
else
  case "$VERBOSITY" in
    quiet)    RSYNC_OUT="--info=stats0 --itemize-changes"
              RCLONE_OUT="-v --stats-log-level DEBUG" ;;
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
    *)        RSYNC_OUT="--info=stats0 --itemize-changes"
              RCLONE_OUT="-v --stats 5m --stats-one-line" ;;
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

# The settings are written in rsync's vocabulary, where excluding "Drafts"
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
#
# With "both" as the third argument (WebDAV only) it says how every file
# compares instead, one per line after a mark: "= " the same on both sides,
# "* " different, "+ " only in the source, "- " only in the destination,
# "! " could not be compared. One walk then answers for both directions.
scan_deletes() {   # $1 = source, $2 = destination, $3 = both (optional)
  : > "$SCAN_FAILED_FILE"
  : > "$UNREADABLE_FILE"
  SCAN_COMPLETE=0
  if [ "${3:-}" = "both" ]; then _scan_say=--combined; _scan_mark=2
  else _scan_say=--missing-on-src; _scan_mark=0; fi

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
    rclone check "$1" "$2" --size-only "$_scan_say" - \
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
          /error reading (source|destination) (root )?directory/ { next }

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

    # The pair itself could not be listed, or the server not reached at all.
    # Then there is no answer, only the reason; the caller decides what that
    # means rather than reading the empty list as "nothing is missing".
    grep -E 'error reading (source|destination) root directory|Failed to create file system|couldn.t connect' \
        "$_scan_err" 2>/dev/null \
      | head -n 1 | sed 's/^[^ ]* [^ ]* ERROR : //' > "$SCAN_FAILED_FILE" || true

    # rclone closes with a count of the differences, none included. Without
    # that line it did not get to the end, and a file it does not mention may
    # simply not have been reached.
    if grep -q ' differences found' "$_scan_err" 2>/dev/null; then SCAN_COMPLETE=1; fi

    if [ -s "$SCAN_FAILED_FILE" ]; then
      :
    elif [ -s "$UNREADABLE_FILE" ]; then
      # Drop the unreadable folders and everything below them. Compared by
      # length rather than by pattern, so a name holding regex punctuation is
      # matched as the literal text it is.
      awk -v mark="$_scan_mark" '
        NR == FNR { if ($0 != "") dirs[++n] = $0; next }
        {
          path = substr($0, mark + 1)
          for (i = 1; i <= n; i++)
            if (path == dirs[i] || substr(path, 1, length(dirs[i]) + 1) == dirs[i] "/")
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

    # The server not reached, or the connection lost on the way: no answer.
    grep -E '^ssh: |connection unexpectedly closed|rsync error: .*\(code (5|10|12|255)\)' \
        "$_scan_err" 2>/dev/null | head -n 1 > "$SCAN_FAILED_FILE" || true

    [ -s "$UNREADABLE_FILE" ] || [ -s "$SCAN_FAILED_FILE" ] || cat "$_scan_out"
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
# rclone closes every removal with a block of totals, and repeats it as it
# goes. Unless the log is to have all of that, only how far it is gets through.
removal_progress() {   # $1 = how many there are to remove
  awk -v show="${SHOW_FILES:-1}" -v n="$1" '
    show + 0 == 1 { print; fflush(); next }
    /^Deleted:/ {
      if ($2 + 0 > 0 && $2 + 0 < n + 0) { printf "      %d of %d removed so far\n", $2, n; fflush() }
      next
    }
    /^[^ ]+ [^ ]+ NOTICE: *$/ { next }
    /^(Transferred|Checks|Renamed|Errors|Elapsed time|Checking|Transferring):/ { next }
    /^ [*] / || /^[ ]*$/ { next }
    { print; fflush() }
  '
}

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
      } | removal_progress "$_rmn" | humanize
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
      if (!show && $0 !~ / INFO +: +[0-9.]+ [KMGTP]?i?B \/ [0-9.]+ [KMGTP]?i?B, .*, ETA /) next
      line = $0
      sub(/^[^ ]* [^ ]* INFO +: /, "", line)
      # The line rclone closes with once all is through, or nothing was to do.
      if (line ~ /^ *[0-9.]+ [KMGTP]?i?B \/ [0-9.]+ [KMGTP]?i?B, (100%|-), /) next
      if (match(line, /^.*: /)) {
        path = substr(line, 1, RLENGTH - 2)
        act  = substr(line, RLENGTH + 1)
        sub(/^Multi-thread /, "", act)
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
  # rclone says when it was done with each file, in local time. rsync does not,
  # and what makes no sense is not believed either: then it is now.
  NOW="$(date +%s)" SINCE="$RUN_EPOCH" ZONE="$(date +%z)" awk -v label="$1" "$AWK_EPOCH"'
    BEGIN {
      TAB = sprintf("%c", 9); now = ENVIRON["NOW"] + 0
      z = ENVIRON["ZONE"]
      off = (substr(z, 2, 2) * 60 + substr(z, 4, 2)) * 60
      if (substr(z, 1, 1) == "-") off = -off
    }
    function when(   t) {
      if ($3 != "INFO") return now
      t = epoch($1, $2)
      if (t == "") return now
      t -= off
      return (t < ENVIRON["SINCE"] - 1 || t > now) ? now : t
    }
    function rec(verb, path) {
      printf "%s%s%s%s%s%s%d\n", label, TAB, verb, TAB, path, TAB, when()
    }

    substr($0, 1, 10) == "*deleting " { rec("deleted", substr($0, 13)); next }

    / INFO +: / {
      line = $0
      sub(/^[^ ]* [^ ]* INFO +: /, "", line)
      if (!match(line, /^.*: /)) next
      path = substr(line, 1, RLENGTH - 2)
      act  = substr(line, RLENGTH + 1)
      # A big file goes in several streams at once, and says so first.
      sub(/^Multi-thread /, "", act)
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

# Keep the open items of one label that this run does not look at again: in
# a pair skipped as unchanged, or in a direction this run does not sync. They
# stay in the review and stay held, exactly as the previous run left them.
#
# Without this, anything a run did not scan dropped out of the review - and a
# pull-only run copied back the very files whose deletion the review was
# asking about, answering the question without anyone being asked.
#
# With a list of folders, only the items inside them are kept: those are the
# ones a scan could not read, so it can say nothing about them either way.
carry_pending() {   # $1 = label, $2 = file of folders to limit it to (optional)
  [ -s "$PREV_PENDING" ] || return 0
  _cp="$(LIMIT="${2:-}" awk -F "$TAB" -v l="$1" '
    BEGIN {
      limit = ENVIRON["LIMIT"]
      if (limit != "") while ((getline d < limit) > 0) if (d != "") inside[d] = 1
    }
    $1 != l { next }
    limit == "" { print; next }
    {
      p = $3
      if (p in inside) { print; next }
      while (match(p, "/[^/]*$")) {
        p = substr(p, 1, RSTART - 1)
        if (p in inside) { print; next }
      }
    }
  ' "$PREV_PENDING")"
  [ -n "$_cp" ] || return 0
  printf '%s\n' "$_cp" >> "$PENDING_FILE"
  printf '%s\n' "$_cp" | cut -f3 >> "$HOLD_FILE"
  log "[$1] $(printf '%s\n' "$_cp" | wc -l | tr -d ' ') item(s) still waiting for a decision - kept in the review"
}

# Whether a label turned up exactly the items the review already held for it.
same_as_before() {   # $1 = label, $2 = newline separated paths
  [ -s "$PREV_PENDING" ] || return 1
  _sb="$(awk -F "$TAB" -v l="$1" '$1 == l { print $3 }' "$PREV_PENDING" | sort)"
  [ -n "$_sb" ] || return 1
  [ "$_sb" = "$(printf '%s\n' "$2" | sort)" ]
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
      # class that matches nothing and quietly lets the item through. rclone
      # also reads {a,b} as a choice, so braces are escaped for it - but not
      # for rsync, which takes a backslash literally in a pattern without a
      # wildcard. The escape is built by code point: a literal one does not
      # survive the layers of quoting between here and awk.
      if [ "$PROTOCOL" = "webdav" ]; then _special="*?[]{}"; else _special="*?[]"; fi
      _e="$(printf '%s' "$_h" | awk -v special="$_special" '
        BEGIN { BS = sprintf("%c", 92) }
        {
          out = ""
          for (i = 1; i <= length($0); i++) {
            c = substr($0, i, 1)
            if (index(special BS, c) > 0) out = out BS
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
# Over WebDAV one comparison answers for both directions (compare_pair), and
# this only picks out its own half; rsync has to be asked once each way.
#
# What is new is taken out first and copied, where the settings and the run
# allow it. The rest - deletions, and anything that cannot be told - is asked
# about. The confirmation this step arrives at is left in DEL_OPT for the
# transfer.
compare_pair() {   # $1 = pair name, $2 = remote, $3 = local path
  [ "$CHECK_DELETES" -eq 1 ] && [ "$PROTOCOL" = "webdav" ] || return 0
  label="$1"
  log "[$1] comparing both sides..."
  scan_deletes "$2" "$3" both > "$SIDES_FILE"
  if [ "$DO_PULL" -eq 0 ]; then scan_answered "$1" "$1 push" || true
  elif [ "$DO_PUSH" -eq 0 ]; then scan_answered "$1" "$1 pull" || true
  else scan_answered "$1" "$1 pull" "$1 push" || true
  fi
}

# Whether the comparison got an answer, saying so in the log when it did not
# or only in part. What it could not look at stays in the review.
scan_answered() {   # $1 = how the log names it, $2... = the labels it was for
  _tag="$1"; shift
  # The server would not list the pair at all. An empty answer then means
  # nothing - it is not "nothing is missing" - so the review keeps what it was
  # waiting on, the pair is not synced this time, and the next run tries again.
  # Taking the empty answer at face value cleared the review, and a sync
  # without a scan would put back the very files the review is asking about.
  if [ -s "$SCAN_FAILED_FILE" ]; then
    RUN_HAD_ERRORS=1
    PAIR_FAILED=1
    log "[$_tag] the server would not list this pair: $(head -n 1 "$SCAN_FAILED_FILE")"
    for _for in "$@"; do carry_pending "$_for"; done
    return 1
  fi

  if [ -s "$UNREADABLE_FILE" ]; then
    RUN_HAD_ERRORS=1
    _bad="$(wc -l < "$UNREADABLE_FILE" | tr -d ' ')"
    log "[$_tag] $_bad folder(s) could not be read, so what is inside them is unknown:"
    head -n 10 "$UNREADABLE_FILE" | sed 's/^/      /'
    [ "$_bad" -gt 10 ] && log "      ... and $(( _bad - 10 )) more"
    log "[$_tag] nothing inside them is offered for deletion until they can be read"
    cat "$UNREADABLE_FILE" >> "$RETRY_FILE"
    cat "$UNREADABLE_FILE" >> "$BAD_DIRS_FILE"
    # What was waiting inside them stays waiting. rsync cannot say which
    # folder it failed on in terms of the pair, so there the whole list stays.
    for _for in "$@"; do
      if [ "$PROTOCOL" = "webdav" ]; then
        carry_pending "$_for" "$UNREADABLE_FILE"
      else
        carry_pending "$_for"
      fi
    done
  fi
  return 0
}

scan_one_way() {   # $1 = label, $2 = source, $3 = destination
  label="$1"; src="$2"; dst="$3"
  DEL_OPT=""

  [ "$CHECK_DELETES" -eq 1 ] || return 0

  # A pull finds what only the local side has, a push what only the server has.
  case "$label" in *" pull") _side_mark="- " ;; *) _side_mark="+ " ;; esac
  if [ "$PROTOCOL" = "webdav" ]; then
    [ "$PAIR_FAILED" -eq 0 ] || return 0
    dels="$(MARK="$_side_mark" awk '
      substr($0, 1, 2) == ENVIRON["MARK"] { print substr($0, 3) }
    ' "$SIDES_FILE")"
  else
    log "[$label] looking for items that exist on one side only..."
    dels="$(scan_deletes "$src" "$dst")"
    scan_answered "$label" "$label" || return 0
    [ -z "$dels" ] || printf '%s\n' "$dels" | sed "s/^/$_side_mark/" >> "$SIDES_FILE"
  fi

  [ -n "$dels" ] || return 0

  _one="/tmp/media-sync.onesided.$$"
  _act="$(new_file_action)"
  printf '%s\n' "$dels" > "$_one"
  dels="$(split_new "$label" "$_one" "$_act")"
  if [ -s "$_one.new" ]; then announce_new "$label" "$_one.new" "$_act"; fi
  rm -f "$_one" "$_one.new"

  [ -n "$dels" ] || return 0

  count="$(printf '%s\n' "$dels" | wc -l | tr -d ' ')"
  # A review nobody has answered yet turns up the same list on every run.
  # Printing it in full each time buried everything else in the log, and
  # appending it to the report each time grew that file without bound - so
  # an unchanged list that is going to be left alone again is said in one
  # line. Anything about to be deleted, or asked about on a terminal, is
  # always listed.
  if [ "$ASSUME_YES" -eq 0 ] && { [ "$MODE" != "sync" ] || [ ! -t 0 ]; } \
     && same_as_before "$label" "$dels"; then
    log "[$label] the same $count item(s) as last time are still waiting for a decision"
  else
    log "[$label] $count item(s) present in the destination but not the source:"
    printf '%s\n' "$dels" | sed 's/^/      /'
    {
      echo "### $label  $(now_iso)  -  $count item(s)"
      echo "###   from: $src"
      echo "###   to:   $dst"
      printf '%s\n' "$dels"
      echo
    } >> "$DELETE_REPORT"
  fi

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
  TRANSFER_OK=0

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
  _ops="/tmp/media-sync.ops.$$"
  grep -E '^[0-9/]+ [0-9:]+ ERROR : |^rsync: ' "$_rsync_out" > "$_errs.all" 2>/dev/null || : > "$_errs.all"
  # rclone also reports on the operation as a whole: each retry of it, and a
  # root it could not list or reach. Those name no item - counting them as
  # items turned one refused listing into "6 item(s) could not be
  # transferred". They go to $_ops, the items to $_errs.
  #
  # A date that could not be set goes to $_dates. rclone only tries that once
  # it has found the content to be the same on both sides.
  _dates="/tmp/media-sync.dates.$$"
  : > "$_ops"
  : > "$_dates"
  OPS="$_ops" DATES="$_dates" ROOT="^[A-Za-z0-9]+ root '" awk '
    {
      line = $0
      if (!sub(/^[^ ]* [^ ]* ERROR *: /, "", line)) { if (!seen[$0]++) print; next }
      if (line ~ /: Failed to set modification time: /) {
        if (!seen[line]++) print line > ENVIRON["DATES"]
        next
      }
      if (line ~ /^Attempt [0-9]+\/[0-9]+ / \
          || line ~ /root directory/ \
          || line ~ ENVIRON["ROOT"] \
          || line ~ /file system at / \
          || line ~ /[Ff]ailed to create file system/ \
          || line ~ /couldn.t connect/) { print line > ENVIRON["OPS"]; next }
      # rclone retries the whole run, so one item is named once per attempt.
      if (!seen[line]++) print
    }
  ' "$_errs.all" > "$_errs"
  rm -f "$_errs.all"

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

  # A date that could not be set leaves nothing unsynced. Counting it as a
  # failure had the same file looked at, and reported, on every run for as
  # long as the server refused. It does not count when it is all that went
  # wrong - which takes the last attempt to have had no more errors than that.
  if [ "$_status" -ne 0 ] && [ -s "$_dates" ]; then
    _nd="$(wc -l < "$_dates" | tr -d ' ')"
    log "[$label] the date of $_nd file(s) could not be set - their content is the same on both sides, so nothing is missing:"
    head -n 10 "$_dates" | sed 's/: Failed to set modification time: / - /; s/^/      /'
    [ "$_nd" -gt 10 ] && log "      ... and $(( _nd - 10 )) more"
    if [ "$PROTOCOL" = "webdav" ] && grep -q '403 Forbidden' "$_dates"; then
      log "[$label] a 403 here usually comes from a web application firewall in front of the server - see \"Advanced setup\" in the README"
    fi
    _nl="$(sed -n 's#^Attempt [0-9]*/[0-9]* failed with \([0-9]*\) error.*#\1#p' "$_ops" | tail -n 1)"
    if [ ! -s "$_errs" ] && ! grep -vq '^Attempt [0-9]' "$_ops" && [ "${_nl:-0}" -le "$_nd" ]; then
      _status=0
    fi
  fi
  rm -f "$_dates"

  if [ "$_status" -eq 0 ]; then TRANSFER_OK=1; fi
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
      awk -v label="$label" -v now="$(date +%s)" '
        BEGIN { TAB = sprintf("%c", 9) }
        {
          line = $0
          sub(/^[^ ]* [^ ]* ERROR *: /, "", line)
          sub(/^rsync: /, "", line)
          gsub(TAB, " ", line)
          printf "%s%sfailed%s%s%s%s\n", label, TAB, TAB, line, TAB, now
        }
      ' "$_errs" >> "$CHANGES_FILE"
      # Remember which items they were, so the next run tries them again
      # rather than counting on something else nearby to change first.
      # rclone names the item before the first ": "; its lines about the
      # operation as a whole name no item and are left out.
      awk '
        {
          line = $0
          if (!sub(/^[^ ]* [^ ]* ERROR *: /, "", line)) next
          i = index(line, ": ")
          if (i < 2) next
          p = substr(line, 1, i - 1)
          if (p ~ /^Attempt [0-9]/ || index(p, " root ") > 0 || index(p, "file system at ") > 0) next
          print p
        }
      ' "$_errs" >> "$RETRY_FILE"
    fi
    if [ "$_failed" -gt 0 ]; then
      RUN_HAD_ERRORS=1
      log "[$label] $_failed item(s) could not be transferred:"
      head -n 10 "$_errs" | sed 's/^/      /'
      [ "$_failed" -gt 10 ] && log "      ... and $(( _failed - 10 )) more"
      log "[$label] the rest of this pair went through - the run will be reported as failed"
    fi
    # A root that could not be listed or reached means the pair as a whole
    # did not go through, whatever single items were named besides.
    if grep -vq '^Attempt [0-9]' "$_ops" 2>/dev/null; then
      RUN_HAD_ERRORS=1
      PAIR_FAILED=1
      log "[$label] $_tool could not sync this pair: $(grep -v '^Attempt [0-9]' "$_ops" | head -n 1)"
    elif [ "$_failed" -eq 0 ] && [ -s "$_ops" ]; then
      # Only retries were reported. The reason the last one gave is all
      # there is to go on.
      RUN_HAD_ERRORS=1
      PAIR_FAILED=1
      log "[$label] $_tool could not sync this pair: $(tail -n 1 "$_ops" | sed 's/^Attempt [0-9/]* failed with [0-9]* errors* and: //')"
    elif [ "$_failed" -eq 0 ]; then
      rm -f "$_errs" "$_ops"
      die "[$label] $_tool failed (exit $_status)"
    fi
  fi
  rm -f "$_errs" "$_ops"
}

# ---- telling new files from deleted ones ------------------------------------
# A file on one side only was either added there or deleted on the other side,
# and nothing about the file itself says which: uploads usually keep the date
# a file was made, so an old date proves nothing. What does say it is whether
# the file has ever been on both sides. So each pair keeps the names of the
# files it has seen on both:
#
#   .known-<pair>   a header naming the two folders, then one path per line
#
#   not on the list   it was added          copied to the other side
#   on the list       it was deleted there  waits in the review
#   no list yet       cannot be told        waits in the review
#
# Being wrong costs a question too many, or brings a deleted file back. It
# never deletes anything: the list only decides what is copied and what is
# asked about. A list made for other folders - the pair was pointed somewhere
# else - does not count, and a new one is started.
pair_known() { printf '%s/.known-%s' "$STATE_DIR" "$(pair_key "$1")"; }

# Every file below a local folder, relative to it. Fails when any part of the
# folder could not be read, since a list with holes proves nothing.
local_files() {   # $1 = local path, ending in /
  _lf="/tmp/media-sync.files.$$"
  _lfs=0
  find "$1" \( -type f -o -type l \) -print > "$_lf" 2>/dev/null || _lfs=1
  BASE="$1" awk '
    BEGIN { base = ENVIRON["BASE"] }
    substr($0, 1, length(base)) == base { print substr($0, length(base) + 1) }
  ' "$_lf"
  rm -f "$_lf"
  return "$_lfs"
}

# As a pair starts: whether its list can be used, and - when there is none, or
# over SSH, where the comparison does not name the files that match - what the
# local folder holds before anything is moved.
open_known() {   # $1 = pair name, $2 = remote, $3 = local path
  KNOWN_FILE="$(pair_known "$1")"
  if [ "$PROTOCOL" = "webdav" ]; then _where="$WEBDAV_URL"; else _where=""; fi
  KNOWN_ID="#known1$TAB$PROTOCOL$TAB$_where$TAB$2$TAB$3"
  KNOWN_OK=0; SNAP_OK=0
  : > "$SNAP_FILE"; : > "$SIDES_FILE"; : > "$ADDED_FILE"; : > "$AREA_FILE"
  : > "$BAD_DIRS_FILE"
  AREA_ALL=1; AREA_TOP=1; SCAN_COMPLETE=0
  if [ -f "$KNOWN_FILE" ] && [ "$(head -n 1 "$KNOWN_FILE")" = "$KNOWN_ID" ]; then
    KNOWN_OK=1
  fi
  [ "$MODE" = "sync" ] && [ -d "$3" ] || return 0
  if [ "$KNOWN_OK" -eq 0 ] || [ "$PROTOCOL" != "webdav" ]; then
    local_files "$3" > "$SNAP_FILE" && SNAP_OK=1
  fi
  return 0
}

# What becomes of the new files of one direction. Copying them takes a run
# that goes both ways: they sit on the side the direction copies *to*, so it
# is the opposite direction that moves them.
#
#   copy    the other direction of this run copies them
#   leave   this run goes one way only and cannot, so they stay where they are
#   ask     they wait in the review - as set, or because deletion protection
#           is off and a one-way run is meant to make its target match
new_file_action() {
  if [ "$NEW_FILES" != "copy" ]; then echo ask
  elif [ "$DO_PULL" -eq 1 ] && [ "$DO_PUSH" -eq 1 ]; then echo copy
  elif [ "$ASSUME_YES" -eq 1 ]; then echo ask
  else echo leave
  fi
}

# Take the new files out of what is on one side only. Prints what is left -
# deletions, and anything that cannot be told - notes the new ones in
# ADDED_FILE, and why each remaining item is there in REASON_FILE: "gone" when
# it was on both sides before, "new" when it was not, nothing when unknown.
#
# An item the review already holds without knowing why stays there until it is
# answered for. One it holds as new - from a time when new files were asked
# about - is let go once they are to be copied.
split_new() {   # $1 = label, $2 = file of paths, $3 = copy, leave or ask
  [ "$PROTOCOL" = "webdav" ] && _dirs=0 || _dirs=1
  : > "$2.new"
  LABEL="$1" ACTION="$3" OKAY="$KNOWN_OK" DIRS="$_dirs" KNOWN="$KNOWN_FILE" \
  PREV="$PREV_PENDING" INFO="$PENDING_INFO" NEW="$2.new" WHY="$REASON_FILE" \
  awk '
    BEGIN {
      TAB = sprintf("%c", 9)
      label = ENVIRON["LABEL"]; okay = ENVIRON["OKAY"] == "1"
      take = ENVIRON["ACTION"] != "ask"; dirs = ENVIRON["DIRS"] == "1"
      if (okay) {
        getline l < ENVIRON["KNOWN"]
        while ((getline l < ENVIRON["KNOWN"]) > 0) {
          known[l] = 1
          # rsync names folders as well, so it has to be known which folders
          # held something that was on both sides.
          if (dirs) while ((l = up(l)) != "") {
            if ((l "/") in known) break
            known[l "/"] = 1
          }
        }
        while ((getline l < ENVIRON["PREV"]) > 0) {
          split(l, f, TAB); if (f[1] == label) waiting[f[3]] = 1
        }
        while ((getline l < ENVIRON["INFO"]) > 0) {
          split(l, f, TAB); if (f[1] == label) held[f[2]] = f[8]
        }
      }
    }
    function up(p,   a, n) {
      n = split(p, a, "/")
      return n > 1 ? substr(p, 1, length(p) - length(a[n]) - 1) : ""
    }
    function why(p) {
      if (!okay) return ""
      if (p in known) return "gone"
      if ((p in waiting) && held[p] != "new") return ""
      return "new"
    }
    # Note every folder on the way to a path.
    function above(p, set) {
      while (match(p, "/[^/]*$")) { p = substr(p, 1, RSTART - 1); set[p "/"] = 1 }
    }
    $0 == "" { next }
    {
      n++; P[n] = $0
      if ($0 ~ "/$") next
      R[n] = why($0)
      stay[n] = !(take && R[n] == "new")
      if (stay[n]) above($0, asked); else above($0, fresh)
    }
    END {
      # A folder goes by what is in it: it waits while anything inside waits,
      # and is new when all it holds is. Only an empty one is judged by name.
      for (i = 1; i <= n; i++) if (P[i] ~ "/$") {
        R[i] = why(P[i])
        if (P[i] in asked) stay[i] = 1
        else if (P[i] in fresh) { R[i] = "new"; stay[i] = 0 }
        else stay[i] = !(take && R[i] == "new")
        if (stay[i]) kept[P[i]] = 1
      }
      for (i = 1; i <= n; i++) {
        if (!stay[i]) {
          # A folder that is held back takes everything inside it along, so a
          # new file in one waits with it.
          p = P[i]; sub("/$", "", p)
          while (match(p, "/[^/]*$")) {
            p = substr(p, 1, RSTART - 1)
            if ((p "/") in kept) { stay[i] = 1; break }
          }
        }
        if (stay[i]) { print P[i]; print label TAB P[i] TAB R[i] >> ENVIRON["WHY"] }
        else print P[i] >> ENVIRON["NEW"]
      }
    }
  ' "$2"
  if [ -s "$2.new" ] && [ "$3" = "copy" ]; then
    awk -v l="$1" -v OFS="$TAB" '{ print l, $0 }' "$2.new" >> "$ADDED_FILE"
  fi
}

# Say which files are new, by name, and what happens to them.
announce_new() {   # $1 = label, $2 = file of paths, $3 = copy or leave
  _an="$(wc -l < "$2" | tr -d ' ')"
  case "$1" in
    *" pull") _at="on Home Assistant"; _to="the server" ;;
    *)        _at="on the server";     _to="Home Assistant" ;;
  esac
  _pn="${1% *}"
  if [ "$3" = "leave" ]; then
    log "[$_pn] $_an new file(s) $_at - left there, this run does not copy to $_to"
    return 0
  fi
  if [ "$MODE" = "sync" ]; then _do="copying to $_to"; else _do="would be copied to $_to"; fi
  log "[$_pn] $_an new file(s) $_at - $_do:"
  head -n 20 "$2" | sed 's/^/      /'
  [ "$_an" -gt 20 ] && log "      ... and $(( _an - 20 )) more"
  return 0
}

# The new files of one label went through, with the transfer that moves them.
note_copied() {   # $1 = label, $2 = 1 when they were kept out of the transfer
  [ "$2" -eq 0 ] || return 0
  L="$1" awk -F "$TAB" '$1 == ENVIRON["L"] { print "= " $2 }' "$ADDED_FILE" >> "$SIDES_FILE"
}

# Copy the new files by name. Only for a run that deletes as it goes: there
# they are held back from the sync itself, because a sync that mirrors one
# side would delete the very files it had not copied yet.
copy_new_by_name() {   # $1 = pair name, $2 = remote, $3 = local path
  _cn="/tmp/media-sync.newlist.$$"
  for _way in pull push; do
    if [ "$_way" = "pull" ]; then _from="$2"; _onto="$3"; _held="$1 push"
    else _from="$3"; _onto="$2"; _held="$1 pull"; fi
    L="$_held" awk -F "$TAB" '$1 == ENVIRON["L"] && $2 !~ "/$" { print $2 }' "$ADDED_FILE" > "$_cn"
    [ -s "$_cn" ] || continue
    if transport_copy_files "$_from" "$_onto" "$_cn" > "$_cn.out"; then
      awk -v l="$1 $_way" -v t="$(date +%s)" -v OFS="$TAB" '{ print l, "new", $0, t }' "$_cn" >> "$CHANGES_FILE"
      log "[$1 $_way] $(wc -l < "$_cn" | tr -d ' ') new"
    else
      RUN_HAD_ERRORS=1
      log "[$1 $_way] could not copy the new files - they stay where they are and are tried again:"
      tail -n 3 "$_cn.out" | sed 's/^/      /'
      cat "$_cn" >> "$RETRY_FILE"
    fi
  done
  rm -f "$_cn" "$_cn.out"
}

# Whether the review holds files known to be new that this run would copy. A
# pair where nothing else has changed is still looked at for those, or they
# would wait until something did.
new_files_waiting() {   # $1 = pair name
  [ "$(new_file_action)" = "copy" ] && [ -s "$PENDING_INFO" ] || return 1
  N="$1" awk -F "$TAB" '
    ($1 == ENVIRON["N"] " pull" || $1 == ENVIRON["N"] " push") && $8 == "new" { f = 1; exit }
    END { exit !f }
  ' "$PENDING_INFO"
}

write_known() {   # new list on stdin, sorted or not
  mkdir -p "$STATE_DIR"
  { printf '%s\n' "$KNOWN_ID"; sort -u; } > "$KNOWN_FILE.new" || return 1
  # Most runs change nothing here, and the file can be a few megabytes.
  if cmp -s "$KNOWN_FILE.new" "$KNOWN_FILE" 2>/dev/null; then
    rm -f "$KNOWN_FILE.new"
  else
    mv "$KNOWN_FILE.new" "$KNOWN_FILE"
  fi
}

# Start the list of a pair that is being skipped: nothing has changed since
# both sides were last in step, so everything here is there as well, except
# what the review is holding. This is what spares an existing pair a full
# comparison just to get its list.
start_known() {   # $1 = pair name
  [ "$MODE" = "sync" ] && [ "$KNOWN_OK" -eq 0 ] && [ "$SNAP_OK" -eq 1 ] || return 0
  # An empty folder is more likely one that is not mounted.
  [ -s "$SNAP_FILE" ] || return 0
  L="$1 pull" PREV="$PREV_PENDING" awk '
    BEGIN {
      TAB = sprintf("%c", 9)
      while ((getline l < ENVIRON["PREV"]) > 0) {
        split(l, f, TAB); if (f[1] == ENVIRON["L"]) held[f[3]] = 1
      }
    }
    !($0 in held)
  ' "$SNAP_FILE" | write_known
  said_known "$1"
}

said_known() {   # $1 = pair name
  log "[$1] noted $(( $(wc -l < "$KNOWN_FILE") - 1 )) file(s) as being on both sides - from now on new files are told from deleted ones"
}

# Bring the list up to date once a pair has gone through: what the comparison
# found on both sides and what was copied goes in, what is gone from both
# comes out. Whatever was not compared stays as it was.
update_known() {   # $1 = pair name, $2 = 1 when every transfer went through
  [ "$MODE" = "sync" ] || return 0
  _uk="/tmp/media-sync.known.$$"
  _done="$SCAN_COMPLETE"

  if [ "$PROTOCOL" != "webdav" ]; then
    # rsync says what is missing, not what matches: everything here that is
    # not only here is on both sides. That takes a clean run to conclude.
    [ "$SNAP_OK" -eq 1 ] && [ "$2" -eq 1 ] && [ ! -s "$BAD_DIRS_FILE" ] || return 0
    # A pull that did not look for one-sided files leaves some unmentioned.
    [ "$CHECK_DELETES" -eq 1 ] || [ "$DO_PUSH" -eq 1 ] || return 0
    _done=1
    SIDES="$SIDES_FILE" awk '
      BEGIN {
        while ((getline l < ENVIRON["SIDES"]) > 0)
          if (substr(l, 1, 2) == "- ") only[substr(l, 3)] = 1
      }
      !($0 in only) { print "= " $0 }
    ' "$SNAP_FILE" > "$_uk.same"
    cat "$_uk.same" >> "$SIDES_FILE"
    rm -f "$_uk.same"
  fi

  # A pair compared without looking for one-sided files cannot start a list.
  [ "$KNOWN_OK" -eq 1 ] || { [ "$SNAP_OK" -eq 1 ] && [ "$_done" -eq 1 ]; } || return 0

  if [ "$KNOWN_OK" -eq 1 ]; then sed 1d "$KNOWN_FILE"; else cat "$SNAP_FILE"; fi > "$_uk"

  N="$1" OLD="$KNOWN_OK" DONE="$_done" SIDES="$SIDES_FILE" CHANGES="$CHANGES_FILE" \
  AREA="$AREA_FILE" ALL="$AREA_ALL" TOP="$AREA_TOP" BAD="$BAD_DIRS_FILE" awk '
    # By cutting the path up rather than matching a pattern against it: the
    # pattern is compiled anew for every path, which made this ten times as
    # slow with some ten thousand files.
    function up(p,   a, n) {
      n = split(p, a, "/")
      return n > 1 ? substr(p, 1, length(p) - length(a[n]) - 1) : ""
    }
    function under(p, set) {
      for (; p != ""; p = up(p)) if (p in set) return 1
      return 0
    }
    BEGIN {
      TAB = sprintf("%c", 9)
      old = ENVIRON["OLD"] == "1"; done = ENVIRON["DONE"] == "1"
      all = ENVIRON["ALL"] == "1"; top = ENVIRON["TOP"] == "1"
      while ((getline l < ENVIRON["SIDES"]) > 0) {
        c = substr(l, 1, 1); p = substr(l, 3)
        if (p == "" || p ~ "/$") continue
        if (c == "=" || c == "*") both[p] = 1
        else if (c == "+" || c == "-") one[p] = 1
        else if (c == "!") unsure[p] = 1
      }
      while ((getline l < ENVIRON["CHANGES"]) > 0) {
        split(l, f, TAB)
        if (f[1] != ENVIRON["N"] " pull" && f[1] != ENVIRON["N"] " push") continue
        if (f[2] == "new") both[f[3]] = 1
        else if (f[2] == "deleted") removed[f[3]] = 1
      }
      while ((getline l < ENVIRON["AREA"]) > 0) {
        split(l, f, TAB)
        if (f[1] == "F") files[f[2]] = 1; else whole[f[2]] = 1
      }
      while ((getline l < ENVIRON["BAD"]) > 0) if (l != "") bad[l] = 1
    }
    $0 in removed { next }
    $0 in both    { next }
    $0 in unsure  { if (old) print; next }
    # On one side only: known before, it is a deletion that is being asked
    # about and has to stay known. From the first look at the local folder it
    # is only here, and that is not both.
    $0 in one     { if (old) print; next }
    # The rest goes by its folder, which is judged once for all its files.
    {
      d = up($0)
      if (!(d in judged)) {
        judged[d] = 1
        unread[d] = under(d, bad)
        looked[d] = all || (d == "" ? top : (d in files) || under(d, whole))
      }
      if (unread[d] || ($0 in bad)) { if (old) print; next }
      if (looked[d] || ($0 in whole)) { if (old && !done) print; next }
      print
    }
    END { for (p in both) if (!(p in removed)) print p }
  ' "$_uk" > "$_uk.out" && write_known < "$_uk.out"
  rm -f "$_uk" "$_uk.out"
  [ "$KNOWN_OK" -eq 1 ] || said_known "$1"
}

# ---- skipping a pair that cannot have changed ------------------------------
# Nextcloud gives a folder a new etag whenever anything inside it is updated,
# and the change carries up to the parents. So one request against a pair's
# root answers "has anything changed on the server", where the alternative is
# listing every directory below it.
#
# Each pair keeps a few small files next to the state file:
#
#   .pair5-<pair>   the root etag as of the last sync; its modification time is
#                   when that sync started, which is what the local side gets
#                   compared against
#   .dirs3-<pair>   the etags of the folders the change check has visited
#   .top-<pair>     the names at the top of the local folder at that time
#   .retry-<pair>   anything that did not go through, to be looked at again
#
# Items waiting for a review decision used to make a pair throw its record
# away, so that the pair could not be skipped and the review would be raised
# again. The cost was a full comparison on every run until the review was
# empty - and in both directions every new file waits in the review, so for a
# library that grows on both sides it was very nearly never empty. Those items
# are now carried from one run to the next instead, see carry_pending.

# Not every find understands -quit, and one that does not prints an error and
# gives up. Reading that as "nothing has changed" would hide every deletion
# made on this side, so which form to use is settled once, here.
if find . -maxdepth 0 -quit >/dev/null 2>&1; then FIND_QUIT="-quit"; else FIND_QUIT=""; fi

# Whether this run keeps the records above at all. They only mean something
# over WebDAV, and only when skipping unchanged folders is switched on.
recording_on() {
  [ "$SKIP_UNCHANGED" -eq 1 ] && [ "$PROTOCOL" = "webdav" ] && [ "$MODE" != "resolve" ]
}

pair_key()   { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }
pair_stamp() { printf '%s/.pair5-%s' "$STATE_DIR" "$(pair_key "$1")"; }
pair_dirs()  { printf '%s/.dirs3-%s' "$STATE_DIR" "$(pair_key "$1")"; }
pair_top()   { printf '%s/.top-%s' "$STATE_DIR" "$(pair_key "$1")"; }
pair_retry() { printf '%s/.retry-%s' "$STATE_DIR" "$(pair_key "$1")"; }
# When the pair was last known to be in step: the start of its last sync, in
# seconds since 1970. Kept whatever the transport, for the review's "on one
# side only since".
pair_synced() { printf '%s/.synced-%s' "$STATE_DIR" "$(pair_key "$1")"; }
mark_pair_synced() {   # $1 = pair name
  [ "$MODE" = "sync" ] || return 0
  mkdir -p "$STATE_DIR"
  echo "$PAIR_START_EPOCH" > "$(pair_synced "$1")" 2>/dev/null || true
}

# Why a pair is compared the way it is, for the log line that says so. Written
# to a file because the functions that know are run inside command
# substitutions, where a variable would not survive.
why() { printf '%s' "$1" > "$WHY_FILE"; }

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

# A path as it has to appear in a URL: every byte that is not plain and safe is
# percent-encoded, and the slashes stay. Built from the bytes themselves, so a
# name holding a space or an umlaut is addressed exactly - curl refuses a URL
# with a space in it outright, and that used to stop the change check from
# looking inside any folder whose name had one.
urlencode_path() {   # $1 = path
  printf '%s' "$1" | od -An -v -tx1 | awk '
    BEGIN {
      HEX = "0123456789abcdef"
      KEEP = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/"
      out = ""
    }
    {
      for (i = 1; i <= NF; i++) {
        h = tolower($i)
        d = (index(HEX, substr(h, 1, 1)) - 1) * 16 + index(HEX, substr(h, 2, 1)) - 1
        c = (d > 32 && d < 127) ? sprintf("%c", d) : ""
        if (c != "" && index(KEEP, c) > 0) out = out c
        else out = out "%" toupper(h)
      }
    }
    END { printf "%s", out }
  '
}

# The request body of both PROPFINDs below is XML, and says so. Without the
# header curl labels it as a submitted form, which a web application firewall
# in front of the server may read as an attack and refuse - and a refused
# request here reads as "changed", so the pair is compared in full every run.
PROPFIND_TYPE='Content-Type: application/xml; charset=utf-8'

# The etag of one folder on the server, or nothing if it cannot be read.
remote_etag() {   # $1 = path below the WebDAV root
  command -v curl >/dev/null 2>&1 || return 0
  curl -sS -u "$WEBDAV_USER:$WEBDAV_PASS" -X PROPFIND -H 'Depth: 0' \
      -H "$PROPFIND_TYPE" --max-time 30 \
      --data '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/></d:prop></d:propfind>' \
      "${WEBDAV_URL%/}/$(urlencode_path "$1")" 2>/dev/null \
    | sed -n 's/.*<[A-Za-z0-9]*:*getetag>\(.*\)<\/[A-Za-z0-9]*:*getetag>.*/\1/p' \
    | sed 's/&quot;//g; s/"//g' \
    | head -1
}

# The names directly inside a local folder, one per line, sorted.
top_names() {   # $1 = local path
  [ -d "$1" ] || return 1
  _tn="$(find "$1" -mindepth 1 -maxdepth 1 -print 2>/dev/null)" || return 1
  printf '%s\n' "$_tn" | BASE="${1%/}" awk '
    BEGIN { base = ENVIRON["BASE"] }
    substr($0, 1, length(base) + 1) == base "/" { print substr($0, length(base) + 2) }
  ' | sort
}

# Whether anything in the local half of a pair has been touched since the
# stamp was written. A change moves the time of the file; a deletion moves the
# time of the folder that held it.
#
# Anything this cannot establish counts as changed. That is the rule
# everywhere else in this file, and it matters most here: a find that fails
# prints nothing, and treating nothing as "all quiet" is exactly how files
# deleted on this side go unnoticed.
local_changed() {   # $1 = stamp file, $2 = local path
  [ -f "$1" ] || return 0
  [ -d "$2" ] || return 0
  if _lc="$(find "$2" -newer "$1" -print $FIND_QUIT 2>/dev/null)"; then
    [ -n "$_lc" ] || return 1
    return 0
  fi
  return 0
}

# True when the pair can be skipped. Anything unknown counts as changed, so a
# failure to read the etag costs a comparison rather than a missed sync.
#
# Items waiting for a review decision no longer keep a pair from being skipped:
# nothing about them can have changed while both sides stayed quiet, so the
# caller carries them over as they were.
pair_unchanged() {   # $1 = label, $2 = remote path, $3 = local path
  recording_on || return 1
  [ "$FULL" -eq 0 ] || return 1
  case "$MODE" in sync|dry_run) ;; *) return 1 ;; esac

  _stamp="$(pair_stamp "$1")"
  [ -f "$_stamp" ] || return 1

  # Something that did not go through last time is tried again, however quiet
  # both sides have been since.
  [ -s "$(pair_retry "$1")" ] && return 1

  # So are new files that waited in the review and are now to be copied.
  new_files_waiting "$1" && return 1

  [ -n "$PAIR_ETAG" ] || return 1
  [ "$PAIR_ETAG" = "$(cat "$_stamp" 2>/dev/null)" ] || return 1

  # A local change moves the time of the file, a local deletion the time of
  # the folder that held it, so both are caught.
  local_changed "$_stamp" "$3" && return 1

  return 0
}

# Taken as a pair starts, before anything is scanned or moved: the time later
# changes count from, what the top of the local folder holds, and the server's
# root etag. Recording these from the end of the run instead would quietly
# absorb whatever changed on either side while the run was going.
snapshot_pair() {   # $1 = remote path, $2 = local path
  PAIR_ETAG=""
  PAIR_TOP_OK=0
  : > "$SEEN_FILE"
  : > "$GONE_FILE"
  STORE_FRESH=0
  recording_on || return 0
  touch "$PAIR_MARK"
  top_names "$2" > "$PAIR_TOP" 2>/dev/null && PAIR_TOP_OK=1
  PAIR_ETAG="$(remote_etag "$1")"
}

# Write down what a pair looked like when it started, now that it has synced.
# Only a real sync does this - a scan or a rehearsal has not made the two
# sides agree. Items that did not go through are kept in the retry list rather
# than holding the whole pair back, so one stubborn file costs a look at that
# file on the next run, not a comparison of everything.
record_pair_state() {   # $1 = label
  [ "$MODE" = "sync" ] || return 0
  recording_on || return 0
  [ -n "$PAIR_ETAG" ] || return 0
  mkdir -p "$STATE_DIR"

  _store="$(pair_dirs "$1")"
  if [ "$STORE_FRESH" -eq 1 ]; then
    # A full comparison starts the folder record afresh, from the top level
    # it saw before it began. Deeper levels fill in as the check visits them.
    sort -u "$SEEN_FILE" > "$_store.new"
  else
    [ -f "$_store" ] || : > "$_store"
    # Folders that have gone are dropped together with everything below them.
    # Keeping them made every later run believe a folder had just vanished.
    GONE="$GONE_FILE" SEEN="$SEEN_FILE" awk -F "$TAB" '
      BEGIN {
        while ((getline l < ENVIRON["GONE"]) > 0) gone[l] = 1
        while ((getline l < ENVIRON["SEEN"]) > 0) {
          split(l, f, FS)
          fresh[f[1]] = l
        }
      }
      function under_gone(k,   j) {
        for (j = 1; j <= length(k); j++)
          if (substr(k, j, 1) == "/" && (substr(k, 1, j) in gone)) return 1
        return 0
      }
      ($1 in fresh) { next }
      under_gone($1) { next }
      { print }
      END { for (k in fresh) if (!under_gone(k)) print fresh[k] }
    ' "$_store" | sort -u > "$_store.new"
  fi
  mv "$_store.new" "$_store"

  if [ "$PAIR_TOP_OK" -eq 1 ]; then
    cp "$PAIR_TOP" "$(pair_top "$1")"
  else
    rm -f "$(pair_top "$1")"
  fi

  if [ -s "$RETRY_FILE" ]; then
    sort -u "$RETRY_FILE" > "$(pair_retry "$1")"
    log "[$1] $(wc -l < "$(pair_retry "$1")" | tr -d ' ') item(s) did not go through - the next run looks at them again"
  else
    rm -f "$(pair_retry "$1")"
  fi

  # The stamp carries the time the pair started, not the time it finished,
  # so anything changed here while the run was going still counts as new.
  # Without that time there is no safe stamp to leave, and the next run
  # compares the pair in full instead.
  printf '%s\n' "$PAIR_ETAG" > "$(pair_stamp "$1")"
  touch -r "$PAIR_MARK" "$(pair_stamp "$1")" 2>/dev/null || rm -f "$(pair_stamp "$1")"
}

# One folder's immediate children, as the server lists them:
#
#   ok
#   <isdir><tab><name><tab><etag>
#
# The first line is "ok" whenever the server answered at all, so an empty
# folder and a failed request can be told apart. The folder itself is the
# entry with the fewest path segments and its children have one more, which
# holds however the server chose to encode the addresses.
#
# Names are decoded from the bytes: each %XX becomes an octal escape that
# printf turns back into exactly that byte. awk cannot be relied on to rebuild
# a multi-byte character identically on every implementation, and a name
# rebuilt wrongly would name the wrong folder. Anything that cannot be decoded
# safely - a slash or a control character hiding in a name, a broken escape -
# comes back as an empty name, and the caller treats that child as changed.
propfind_children() {   # $1 = folder below the WebDAV root, "" or ending in /
  _pcb="/tmp/media-sync.pcbody.$$"
  # The status is kept for the log, should the folder turn out unreadable.
  PROPFIND_STATUS="$(curl -sS -o "$_pcb" -w '%{http_code}' \
      -u "$WEBDAV_USER:$WEBDAV_PASS" -X PROPFIND -H 'Depth: 1' \
      -H "$PROPFIND_TYPE" --max-time 60 \
      --data '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:getetag/><d:resourcetype/></d:prop></d:propfind>' \
      "${WEBDAV_URL%/}/$(urlencode_path "$1")" 2>/dev/null)" || true
  _pc="$(awk '
        BEGIN {
          QT = sprintf("%c", 34); BS = sprintf("%c", 92); TAB = sprintf("%c", 9)
          AP = sprintf("%c", 39); HEX = "0123456789abcdef"
        }
        function field(block, name,   v) {
          if (!match(block, "<[a-zA-Z0-9]*:*" name ">[^<]*")) return ""
          v = substr(block, RSTART, RLENGTH)
          sub("^<[a-zA-Z0-9]*:*" name ">", "", v)
          return v
        }
        function replace_all(s, from, to,   i, out) {
          out = ""
          while ((i = index(s, from)) > 0) {
            out = out substr(s, 1, i - 1) to
            s = substr(s, i + length(from))
          }
          return out s
        }
        function unentity(s) {
          s = replace_all(s, "&lt;", "<"); s = replace_all(s, "&gt;", ">")
          s = replace_all(s, "&quot;", QT); s = replace_all(s, "&apos;", AP)
          s = replace_all(s, "&#39;", AP)
          return replace_all(s, "&amp;", "&")
        }
        # Octal escapes for printf %b. A literal backslash is escaped too, so
        # every backslash printf sees is one this function wrote.
        function decode(s,   out, i, c, h, d) {
          out = ""
          for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (c == "%") {
              h = tolower(substr(s, i + 1, 2))
              if (length(h) < 2 || index(HEX, substr(h, 1, 1)) == 0 \
                  || index(HEX, substr(h, 2, 1)) == 0) return ""
              d = (index(HEX, substr(h, 1, 1)) - 1) * 16 + index(HEX, substr(h, 2, 1)) - 1
              if (d < 32 || d == 47 || d == 127) return ""
              out = out BS sprintf("0%03o", d)
              i += 2
            } else if (c == BS) {
              out = out BS "0134"
            } else if (c == TAB) {
              return ""
            } else {
              out = out c
            }
          }
          return out
        }
        { buf = buf $0 }
        END {
          n = split(buf, part, "</[a-zA-Z0-9]*:*response>")
          m = 0; least = -1
          for (i = 1; i <= n; i++) {
            href = unentity(field(part[i], "href"))
            if (href == "") continue
            sub("^[a-zA-Z]+://[^/]*", "", href)
            sub("/+$", "", href)
            k = split(href, seg, "/")
            tag = field(part[i], "getetag")
            tag = replace_all(replace_all(tag, "&quot;", ""), QT, "")
            tag = replace_all(tag, BS, "")
            m++
            DIR[m] = (part[i] ~ "<[a-zA-Z0-9]*:*collection[ ]*/>") ? 1 : 0
            SEGS[m] = k; NAME[m] = seg[k]; TAG[m] = tag
            if (least < 0 || k < least) least = k
          }
          if (m == 0) exit 0
          print "ok"
          for (i = 1; i <= m; i++)
            if (SEGS[i] == least + 1)
              print DIR[i] TAB decode(NAME[i]) TAB TAG[i]
        }
      ' "$_pcb" 2>/dev/null)" || true
  rm -f "$_pcb"
  [ -n "$_pc" ] || return 0
  printf '%b\n' "$_pc"
}

# Everything below turns "what changed" into entries, one per line:
#
#   T<tab>folder   the folder and everything below it
#   F<tab>folder   only the files directly inside the folder
#   E<tab>path     one item by name, whether file or folder
#
# emit_rules turns those into the filter. Paths are relative to the pair root,
# with no leading or trailing slash; the root itself is the empty path.

# What changed on the server. The check walks down from the pair root, one
# level at a time, into the folders whose etag moved, as far as "How deep to
# look for changes" allows. A folder that was there last time and is not now
# is named, so its counterpart on this side is compared too.
#
# What the server said is not written into the folder record here. It is
# staged, and only folded in once the pair has actually synced - recording it
# up front made a run that failed partway forget what it had found.
#
# Prints nothing and returns non-zero, with the reason in WHY_FILE, when it
# cannot give an answer worth having.
server_entries() {   # $1 = label, $2 = pair root below the WebDAV root
  _known="$(pair_dirs "$1")"
  if [ ! -s "$_known" ]; then
    why "there is no record of the server's folders yet"
    return 1
  fi

  _lvl="/tmp/media-sync.level.$$"
  _nxt="/tmp/media-sync.next.$$"
  _kids="/tmp/media-sync.kids.$$"
  printf '\n' > "$_lvl"
  : > "$NEW_DIRS_FILE"
  # What the sync leaves out, the change check leaves out too: a folder the
  # pair excludes changes nothing the pair syncs. Looking into it anyway
  # cost requests on every change there, and named it as compared.
  _excl="/tmp/media-sync.excl.$$"
  {
    clean_list "$(printf '%s' "$PAIR_EXCLUDES" | tr ',' '\n')"
    clean_list "$EXCLUDE_PATTERNS"
  } | sed 's#/*$##' | grep -v '^$' > "$_excl" || true

  # The walk follows a change down, one request per folder, until it reaches
  # the folder the change is in. CHANGE_DEPTH bounds how deep it goes and
  # MAX_CHANGE_REQUESTS how many requests it makes; what either leaves
  # unvisited is compared whole. Stopping at a fixed shallow depth instead
  # meant one changed file deep in a big folder compared all of that folder.
  _depth="$CHANGE_DEPTH"
  _asked=0
  CHANGE_UNASKED=0
  while [ "$_depth" -gt 0 ] && [ -s "$_lvl" ]; do
    : > "$_nxt"
    while IFS= read -r _p; do
      if [ -n "$_p" ] && [ "$_asked" -ge "$MAX_CHANGE_REQUESTS" ]; then
        printf 'T\t%s\n' "${_p%/}"
        CHANGE_UNASKED=$(( CHANGE_UNASKED + 1 ))
        continue
      fi
      _asked=$(( _asked + 1 ))
      propfind_children "$2$_p" > "$_kids"
      if [ "$(head -n 1 "$_kids")" != "ok" ]; then
        if [ -z "$_p" ]; then
          rm -f "$_lvl" "$_nxt" "$_kids" "$_excl"
          why "the server did not answer the change check"
          return 1
        fi
        # This folder cannot be looked into, so all of it is compared - and
        # the log says so. Doing that silently hid why a run was slow.
        log "[$1] could not look into ${_p%/} on the server ($(status_words "$PROPFIND_STATUS")) - all of it is compared" >&2
        printf 'T\t%s\n' "${_p%/}"
        continue
      fi

      sed 1d "$_kids" | P="$_p" STORE="$_known" SEEN="$SEEN_FILE" GONE="$GONE_FILE" \
          NEXT="$_nxt" NEW="$NEW_DIRS_FILE" EXCL="$_excl" awk -F "$TAB" -v depth="$_depth" '
        # An exclude pattern as a regular expression, read the way rclone
        # reads it: * within a name, ** across names, ? one character, [...]
        # a class, {a,b} alternatives, a backslash escaping what follows.
        function literal(c) {
          if (c == BS) return BS BS
          if (c == "^") return BS c
          if (index(".+()|$", c) > 0) return "[" c "]"
          return c
        }
        function glob(g,   out, i, c, j, cls, alt, parts, m, k, s) {
          out = ""
          for (i = 1; i <= length(g); i++) {
            c = substr(g, i, 1)
            if (c == "*") {
              if (substr(g, i + 1, 1) == "*") { out = out ".*"; i++ }
              else out = out "[^/]*"
            } else if (c == "?") {
              out = out "[^/]"
            } else if (c == "[" && (j = index(substr(g, i + 1), "]")) > 0) {
              cls = substr(g, i + 1, j - 1)
              if (substr(cls, 1, 1) == "!") cls = "^" substr(cls, 2)
              out = out "[" cls "]"; i += j
            } else if (c == "{" && (j = index(substr(g, i + 1), "}")) > 0) {
              alt = substr(g, i + 1, j - 1)
              m = split(alt, parts, ",")
              s = ""
              for (k = 1; k <= m; k++) s = s (k > 1 ? "|" : "") glob(parts[k])
              out = out "(" s ")"; i += j
            } else if (c == BS && i < length(g)) {
              i++; out = out literal(substr(g, i, 1))
            } else if (c == "[" || c == "{" || c == "}") {
              out = out "[" c "]"
            } else {
              out = out literal(c)
            }
          }
          return out
        }
        # A leading / ties a pattern to the top of the pair; otherwise it
        # matches the end of the path, at a whole name.
        function excluded(path,   i) {
          for (i = 1; i <= ne; i++) {
            if (ANCH[i]) { if (path ~ ("^" RE[i] "$")) return 1 }
            else if (path ~ ("(^|/)" RE[i] "$")) return 1
          }
          return 0
        }
        BEGIN {
          OFS = FS
          BS = sprintf("%c", 92)
          while ((getline e < ENVIRON["EXCL"]) > 0) {
            ne++
            ANCH[ne] = (substr(e, 1, 1) == "/")
            sub("^/+", "", e)
            RE[ne] = glob(e)
          }
          close(ENVIRON["EXCL"])
          p = ENVIRON["P"]
          seen = ENVIRON["SEEN"]; gone = ENVIRON["GONE"]; nxt = ENVIRON["NEXT"]
          here = p; sub("/$", "", here)
          while ((getline line < ENVIRON["STORE"]) > 0) {
            split(line, f, FS)
            if (substr(f[1], 1, length(p)) != p) continue
            rest = substr(f[1], length(p) + 1)
            if (rest !~ "^[^/]+/$") continue
            was[rest] = f[2]
          }
          close(ENVIRON["STORE"])
          # The folder is here because its tag moved, and a file sitting
          # directly in it may be the reason.
          print "F", here
        }
        $1 != 1 { next }
        $2 == "" { unreadable = 1; next }
        {
          key = $2 "/"
          now[key] = 1
          if (excluded(p $2)) next
          print p key, $3 >> seen
          if ((key in was) && was[key] == $3) next
          # Not on record yet: looked into all the same, so that the whole
          # branch is learned in one go and the next change there narrows.
          # Comparing it whole and learning one level per run would cost one
          # big comparison per level instead.
          if (!(key in was)) print p key >> ENVIRON["NEW"]
          if (depth > 1) print p key >> nxt
          else print "T", p $2
        }
        END {
          # A name that could not be read safely cannot be named in a rule,
          # so the whole folder holding it is compared instead.
          if (unreadable) print "T", here
          for (k in was) {
            if (k in now) continue
            g = k; sub("/$", "", g)
            if (excluded(p g)) continue
            print p k >> gone
            print "E", p g
          }
        }
      '
    done < "$_lvl"
    mv "$_nxt" "$_lvl"
    _depth=$(( _depth - 1 ))
  done

  rm -f "$_excl"

  # Whatever the walk still held when it ran out of depth.
  while IFS= read -r _p; do
    [ -n "$_p" ] || continue
    printf 'T\t%s\n' "${_p%/}"
  done < "$_lvl"

  rm -f "$_lvl" "$_nxt" "$_kids"
  return 0
}

# Before a full comparison, note what the server's top level looks like, so
# the record written afterwards gives the next run something to compare with.
stage_root_level() {   # $1 = pair root below the WebDAV root
  [ "$MODE" = "sync" ] || return 0
  recording_on || return 0
  _kids="/tmp/media-sync.kids.$$"
  propfind_children "$1" > "$_kids"
  if [ "$(head -n 1 "$_kids")" = "ok" ]; then
    : > "$SEEN_FILE"
    sed 1d "$_kids" | awk -F "$TAB" -v OFS="$TAB" '$1 == 1 && $2 != "" { print $2 "/", $3 }' \
      >> "$SEEN_FILE"
    STORE_FRESH=1
  fi
  rm -f "$_kids"
}

# What changed in the local half since the stamp: the folder each change sits
# in, as a whole. Deleting a file moves the folder holding it, deleting a
# folder moves its parent, and changing a file in place moves only the file -
# taking the folder covers all three.
#
# The pair folder itself is the exception, because the whole of it is
# everything. When it moved, what came and went at the top is worked out by
# name, against the list taken when the stamp was written, and only those
# names are compared. Until now this either gave up and compared everything,
# or - when a run had other changes as well - missed a top-level folder that
# had been deleted here, so its deletion was never offered.
local_entries() {   # $1 = stamp file, $2 = local path, $3 = top-level names then
  _lfd="/tmp/media-sync.lfd.$$"
  _lff="/tmp/media-sync.lff.$$"
  if ! find "$2" -newer "$1" -type d -print > "$_lfd" 2>/dev/null \
     || ! find "$2" -newer "$1" ! -type d -print > "$_lff" 2>/dev/null; then
    rm -f "$_lfd" "$_lff"
    why "the local folder could not be read completely"
    return 1
  fi

  _lfo="$(
    { cat "$_lfd"; sed 's|/[^/]*$||' "$_lff"; } | sort -u | BASE="${2%/}" awk '
      BEGIN { base = ENVIRON["BASE"]; TAB = sprintf("%c", 9) }
      $0 == base || $0 == base "/" { root = 1; next }
      substr($0, 1, length(base) + 1) != base "/" { next }
      {
        rel = substr($0, length(base) + 2)
        sub("/+$", "", rel)
        if (rel != "") print "T" TAB rel
      }
      END { if (root) print "ROOT" }
    '
  )"
  rm -f "$_lfd" "$_lff"

  case "$_lfo" in
    ROOT|*"
ROOT")
      if [ ! -f "$3" ]; then
        why "something was added or removed directly in $2, and what it held before is not on record"
        return 1
      fi
      _lfn="/tmp/media-sync.lfn.$$"
      if ! top_names "$2" > "$_lfn"; then
        rm -f "$_lfn"
        why "the local folder could not be read completely"
        return 1
      fi
      # Names on one list and not the other came or went since then.
      awk -v OFS="$TAB" '
        NR == FNR { was[$0] = 1; next }
        { now[$0] = 1 }
        END {
          for (k in was) if (!(k in now)) print "E", k
          for (k in now) if (!(k in was)) print "E", k
        }
      ' "$3" "$_lfn"
      rm -f "$_lfn"
      ;;
  esac
  printf '%s\n' "$_lfo" | grep -v '^ROOT$' || true
}

# The items still waiting for a decision in this pair, for the directions this
# run compares. They are looked at again on every narrowed run, so the review
# stays exactly as current as it was when every run compared everything.
pending_entries() {   # $1 = pair name
  [ -s "$PREV_PENDING" ] || return 0
  awk -F "$TAB" -v OFS="$TAB" -v a="$1 pull" -v b="$1 push" \
      -v pull="$DO_PULL" -v push="$DO_PUSH" '
    ($1 == a && pull == 1) || ($1 == b && push == 1) { print "E", $3 }
  ' "$PREV_PENDING"
}

# Items that did not go through last time.
retry_entries() {   # $1 = pair name
  [ -s "$(pair_retry "$1")" ] || return 0
  awk -v OFS="$TAB" '$0 != "" { print "E", $0 }' "$(pair_retry "$1")"
}

# Most folders worth naming. Past this the entries are rolled up to their
# parent folders, a level at a time, until they fit.
MAX_NARROW_DIRS="${MAX_NARROW_DIRS:-200}"
# Most folder requests the change check makes per pair and run. It follows a
# change down one request per folder, so a big change - or a first look at a
# branch it has no record of - could otherwise cost more than comparing.
# Whatever the budget does not reach is compared whole.
MAX_CHANGE_REQUESTS="${MAX_CHANGE_REQUESTS:-1000}"

# What a request's status means, for the log.
status_words() {   # $1 = HTTP status, or 000 when there was no answer
  case "$1" in
    ""|000) echo "no answer" ;;
    *)      echo "HTTP $1" ;;
  esac
}

# Make entry paths safe to put in a filter rule. Characters a filter reads as
# wildcards are escaped. Anything outside plain ASCII becomes a wildcard
# itself: the server and the local disk do not always store a name in the same
# Unicode form - Nextcloud's external storage is known not to - and a rule
# that matched only one of the two would quietly leave the other out of the
# comparison. A wildcard can only ever take in a little more.
#
# Done on the bytes, from od, because awk implementations disagree about what
# a character is once it is not ASCII.
rule_safe() {   # entries on stdin
  od -An -v -tx1 | awk '
    BEGIN { HEX = "0123456789abcdef"; BS = sprintf("%c", 92); line = ""; high = 0 }
    {
      for (i = 1; i <= NF; i++) {
        h = tolower($i)
        d = (index(HEX, substr(h, 1, 1)) - 1) * 16 + index(HEX, substr(h, 2, 1)) - 1
        if (d == 10) { print line; line = ""; high = 0; continue }
        if (d >= 128) { if (!high) line = line "*"; high = 1; continue }
        high = 0
        c = sprintf("%c", d)
        if (index("*?[]{}" BS, c) > 0) line = line BS
        line = line c
      }
    }
    END { if (line != "") print line }
  '
}

# Turn entries into the include rules that narrow a comparison. Returns 2 when
# an entry covers the whole pair, and 3 when even the top level holds more
# folders than are worth naming; the caller compares everything then.
emit_rules() {   # $1 = file of entries
  rule_safe < "$1" > "$1.safe"
  : > "$1.cover"
  _er=0
  # The rules need names escaped; what is covered is told with the real ones,
  # read line for line from the original - rule_safe keeps the lines.
  RAW="$1" COVER="$1.cover" awk -F "$TAB" -v cap="$MAX_NARROW_DIRS" '
    function depth(p,   a) { return (p == "") ? 0 : split(p, a, "/") }
    function prefix(p, d,   a, n, i, out) {
      n = split(p, a, "/")
      out = a[1]
      for (i = 2; i <= d && i <= n; i++) out = out "/" a[i]
      return out
    }
    function parent(p) { return match(p, "/[^/]*$") ? substr(p, 1, RSTART - 1) : "" }
    {
      if ((getline raw < ENVIRON["RAW"]) <= 0) raw = $0
      split(raw, rf, FS); r = rf[2]
      sub("^/+", "", r); sub("/+$", "", r)
      k = $1; p = $2
      sub("^/+", "", p); sub("/+$", "", p)
      if (k == "T" && p == "") whole = 1
      if (k == "F" && p == "") next
      if (k != "T" && k != "F" && k != "E") next
      n++; K[n] = k; P[n] = p; R[n] = r
    }
    END {
      if (whole) exit 2
      deepest = 0
      for (i = 1; i <= n; i++) if (depth(P[i]) > deepest) deepest = depth(P[i])
      for (d = deepest; ; d--) {
        split("", seen); split("", tree); m = 0
        for (i = 1; i <= n; i++) {
          k = K[i]; p = P[i]; r = R[i]
          if (depth(p) > d) { p = prefix(p, d); r = prefix(r, d); k = "T" }
          if ((k SUBSEP p) in seen) continue
          seen[k, p] = 1
          m++; MK[m] = k; MP[m] = p; MR[m] = r
          if (k == "T") tree[p] = 1
        }
        # Anything inside a folder that is already taken whole adds nothing.
        count = 0
        for (i = 1; i <= m; i++) {
          inside = (MK[i] != "T" && (MP[i] in tree))
          q = MP[i]
          while (!inside && q != "") {
            q = parent(q)
            if (q != "" && (q in tree)) inside = 1
          }
          KEEP[i] = !inside
          if (!inside) count++
        }
        if (count <= cap || d <= 1) break
      }
      if (count > cap) exit 3
      print "+ /*"
      for (i = 1; i <= m; i++) {
        if (!KEEP[i]) continue
        k = MK[i]; p = MP[i]
        printf "%s\t%s\n", k, MR[i] > ENVIRON["COVER"]
        if (k == "T")      { print "+ /" p "/"; print "+ /" p "/**" }
        else if (k == "F") { print "+ /" p "/"; print "+ /" p "/*" }
        else               { print "+ /" p; print "+ /" p "/"; print "+ /" p "/**" }
        # Everything on the way to it has to stay traversable.
        s = split(p, seg, "/")
        acc = ""
        for (j = 1; j < s; j++) {
          acc = acc seg[j] "/"
          print "+ /" acc
        }
      }
    }
  ' "$1.safe" > "$1.rules" || _er=$?
  rm -f "$1.safe"
  if [ "$_er" -ne 0 ]; then
    rm -f "$1.rules"
    return "$_er"
  fi
  sort -u "$1.rules"
  rm -f "$1.rules"
}

# Work out what a pair has to compare: what changed here, what changed on the
# server, what is still waiting for a decision, and what did not go through
# last time. Prints the include rules and leaves a summary in WHY_FILE;
# returns non-zero with the reason there instead when only the whole pair
# will do.
narrow_pair() {   # $1 = pair name, $2 = remote path, $3 = local path
  _stamp="$(pair_stamp "$1")"
  if [ ! -f "$_stamp" ]; then
    why "there is no record of an earlier sync to compare against yet"
    return 1
  fi
  if [ -n "$(clean_list "$INCLUDE_DIRS")" ]; then
    # An include list is already a whitelist, and two of them combined is a
    # good way to sync the wrong thing.
    why "the include list is in use"
    return 1
  fi
  if [ "$CHANGE_DEPTH" -le 0 ]; then
    why "How deep to look for changes is set to 0"
    return 1
  fi
  if [ -z "$PAIR_ETAG" ]; then
    why "the server did not answer the change check"
    return 1
  fi

  _ent="/tmp/media-sync.entries.$$"
  : > "$_ent"
  : > "$COVER_FILE"
  _here=0; _there=0; _wait=0; _again=0; _first=0

  if local_changed "$_stamp" "$3"; then
    local_entries "$_stamp" "$3" "$(pair_top "$1")" > "$_ent.part" \
      || { rm -f "$_ent" "$_ent.part"; return 1; }
    _here="$(grep -c . "$_ent.part" || true)"
    cat "$_ent.part" >> "$_ent"
  fi

  if [ "$PAIR_ETAG" != "$(cat "$_stamp" 2>/dev/null)" ]; then
    server_entries "$1" "$2" > "$_ent.part" \
      || { rm -f "$_ent" "$_ent.part"; return 1; }
    # A change moves the tag of every folder above it as well, so only the
    # deepest are counted: one new file three folders down is one change.
    _there="$(awk -F "$TAB" '
      $1 == "F" && $2 == "" { next }
      { p[++n] = $2 }
      END {
        c = 0
        for (i = 1; i <= n; i++) {
          below = 0
          for (j = 1; j <= n; j++)
            if (j != i && substr(p[j], 1, length(p[i]) + 1) == p[i] "/") { below = 1; break }
          if (!below) c++
        }
        print c
      }
    ' "$_ent.part")"
    cat "$_ent.part" >> "$_ent"
    _first="$(grep -c . "$NEW_DIRS_FILE" 2>/dev/null || true)"
    [ -n "$_first" ] || _first=0
    if [ "$CHANGE_UNASKED" -gt 0 ]; then
      log "[$1] the change check stopped after $MAX_CHANGE_REQUESTS folder requests - $CHANGE_UNASKED folder(s) not looked into are compared whole" >&2
    fi
  fi

  pending_entries "$1" > "$_ent.part"
  _wait="$(grep -c . "$_ent.part" || true)"
  cat "$_ent.part" >> "$_ent"

  retry_entries "$1" > "$_ent.part"
  _again="$(grep -c . "$_ent.part" || true)"
  cat "$_ent.part" >> "$_ent"
  rm -f "$_ent.part"

  _nr=0
  emit_rules "$_ent" || _nr=$?
  # What the comparison covers, at most five folders by name. A folder on the
  # way to a deeper one is in only for the files directly inside it, so it
  # is left out here - as it is from the count above.
  if [ "$_nr" -eq 0 ]; then
    cp "$_ent.cover" "$AREA_FILE"
    AREA_ALL=0
    if [ -s "$_ent.cover" ]; then
      # Only a folder the server no longer has is called gone. Items looked at
      # one by one are also here for waiting in the review, or for not having
      # gone through last time.
      sort -t "$TAB" -k2 "$_ent.cover" | GONE="$GONE_FILE" awk -F "$TAB" '
        BEGIN {
          while ((getline l < ENVIRON["GONE"]) > 0) { sub("/$", "", l); gone[l] = 1 }
        }
        { n++; K[n] = $1; P[n] = $2 }
        END {
          shown = 0; more = 0
          for (i = 1; i <= n; i++) {
            below = 0
            for (j = 1; j <= n; j++)
              if (j != i && substr(P[j], 1, length(P[i]) + 1) == P[i] "/") { below = 1; break }
            if (below) continue
            if (shown == 5) { more++; continue }
            s = P[i]
            if (K[i] == "F") s = s " (only the files directly in it)"
            else if (K[i] == "E" && (P[i] in gone)) s = s " (gone)"
            out = out (out == "" ? "" : ", ") s
            shown++
          }
          if (more) out = out ", and " more " more"
          print out
        }
      ' > "$COVER_FILE"
    else
      echo "only the files at the top of the pair" > "$COVER_FILE"
    fi
  fi
  rm -f "$_ent" "$_ent.cover"
  case "$_nr" in
    0) ;;
    2) why "a change covers the whole pair"; return 1 ;;
    3) why "more than $MAX_NARROW_DIRS folders at the top of the pair changed"; return 1 ;;
    *) why "the change check could not be completed"; return 1 ;;
  esac

  _sum=""
  [ "$_here" -gt 0 ]  && _sum="$_here folder(s) changed here"
  [ "$_there" -gt 0 ] && _sum="${_sum:+$_sum, }$_there on the server"
  [ "$_wait" -gt 0 ]  && _sum="${_sum:+$_sum, }$_wait item(s) waiting for a decision"
  [ "$_again" -gt 0 ] && _sum="${_sum:+$_sum, }$_again that did not go through last time"
  [ "$_first" -gt 0 ] && _sum="${_sum:+$_sum, }$_first server folder(s) looked at for the first time"
  why "${_sum:-only the top of the pair changed}"
  return 0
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
    printf '%s\t%s\t%s\n' "${REMOTE_PREFIX}${_rp}" "${_lloc%/}/" "$_x"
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
    # A decision names either a folder the review showed, which takes every
    # candidate inside it, or one candidate by its own path, picked file by
    # file. Looked up by the path and each folder above it, so thousands of
    # single-file decisions cost no more than a handful of folder ones.
    $1 == label {
      p = $3
      if (p in grp) { print p; next }
      if (index(p, "/") == 0) {
        if ("(root)" in grp) print p
        next
      }
      q = p
      while (match(q, "/[^/]*$")) {
        q = substr(q, 1, RSTART - 1)
        if (q in grp) { print p; next }
      }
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
  # One count per decision that could not be carried out. The loop below runs
  # in a pipeline, so the counts go through a file rather than a variable.
  _left="/tmp/media-sync.left.$$"
  : > "$_left"

  awk 'BEGIN { FS = sprintf("%c", 9) } { print $2 }' "$DECISIONS_FILE" \
    | sort -u | while IFS= read -r label; do
    [ -n "$label" ] || continue

    _name="${label% *}"
    _dir="${label##* }"
    _pp="$(pair_paths "$_name")"
    if [ -z "$_pp" ]; then
      log "[$label] that folder pair no longer exists - skipped"
      { select_paths "$label" keep; select_paths "$label" delete; } | wc -l >> "$_left"
      continue
    fi
    _remote="$(printf '%s' "$_pp" | cut -f1)"
    _local="$(printf '%s' "$_pp" | cut -f2)"
    case "$_dir" in
      pull) _holder="$_local";  _other="$_remote"; _kept=uploaded ;;
      push) _holder="$_remote"; _other="$_local";  _kept=downloaded ;;
      *)    log "[$label] unrecognised direction - skipped"
            { select_paths "$label" keep; select_paths "$label" delete; } | wc -l >> "$_left"
            continue ;;
    esac

    # The pair's own excludes as well as the global ones: the re-check below
    # has to see the pair the way its sync does.
    build_filter "$(printf '%s' "$_pp" | cut -f3)"

    # --- keep: copy the candidates to the side that is missing them ---------
    _keep="/tmp/media-sync.keep.$$"
    select_paths "$label" keep > "$_keep"
    if [ -s "$_keep" ]; then
      _n="$(wc -l < "$_keep" | tr -d ' ')"
      log "[$label] keeping $_n item(s) - copying to the other side"
      if [ "$DRY_RUN" -eq 1 ]; then
        log "[$label] dry run - nothing copied"
      else
        # The pipeline ends with the status of humanize, which always works,
        # so the one that counts goes through a file. Items that had not been
        # copied used to be taken off the review for want of that.
        { transport_copy_files "$_holder" "$_other" "$_keep" && _krc=0 || _krc=$?
          echo "$_krc" > "$_keep.rc"; } | humanize
        if [ "$(cat "$_keep.rc" 2>/dev/null || echo 1)" -eq 0 ]; then
          awk -v l="$label" 'BEGIN{T=sprintf("%c",9)} {print l T $0}' "$_keep" >> "$_acted"
          note_processed "$_kept" "$_name" "$_keep"
        else
          log "[$label] could not copy the kept items - these stay in the review and can be tried again"
          echo "$_n" >> "$_left"
        fi
      fi
    fi
    rm -f "$_keep" "$_keep.rc"

    # --- delete: only what is still genuinely missing on the other side -----
    _del="/tmp/media-sync.del.$$"
    select_paths "$label" delete > "$_del"
    if [ -s "$_del" ]; then
      _n="$(wc -l < "$_del" | tr -d ' ')"
      log "[$label] $_n item(s) marked for deletion - re-checking before removing"
      _still="/tmp/media-sync.still.$$"
      scan_deletes "$_other" "$_holder" > "$_still" 2>/dev/null || : > "$_still"
      # No answer at all is not "nothing is missing any more" - but deleting
      # without the re-check is not safe either. They stay in the review.
      if [ -s "$SCAN_FAILED_FILE" ]; then
        log "[$label] the re-check got no answer: $(head -n 1 "$SCAN_FAILED_FILE")"
        log "[$label] nothing deleted - these stay in the review and can be tried again"
        echo "$_n" >> "$_left"
        rm -f "$_still" "$_del"
        continue
      fi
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
        note_processed deleted "$_name" "$_go"
      else
        log "[$label] these stay in the review and can be tried again"
        wc -l < "$_go" >> "$_left"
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
  RESOLVE_DONE="$(wc -l < "$_acted" | tr -d ' ')"
  RESOLVE_LEFT="$(awk '{ n += $1 } END { print n + 0 }' "$_left")"
  rm -f "$_acted" "$_left"
  [ "$DRY_RUN" -eq 1 ] || rm -f "$DECISIONS_FILE"
}

# ---- details of what is waiting ---------------------------------------------
# Next to the review list the app keeps what it knows about each item, so the
# review can show it: size and modification time from the side that has it,
# when the item became one-sided, and - for a file deleted on the server
# through Nextcloud - when that was, from the trash bin. It is a file of its
# own because integrations before 1.10.0 read pending.tsv by position.
#
#   label  path  size  modified  since_from  since_to  deleted  reason
#
# size is in bytes, "dir" for a folder, "?" while it has not been looked up,
# and empty when the item could not be found. Times are seconds since 1970,
# empty when unknown. deleted is "?" while the trash bin has not been asked.
# since_from and since_to bound when the item became one-sided: the pair was
# last known to be in step at since_from, and the item was first found at
# since_to. Items already waiting when this was introduced have neither.
# reason is "gone" when the item was on both sides before, "new" when it was
# not, and empty when that is not known, see split_new.
#
# The server is asked about an item once, when it first turns up, so a list
# nobody has answered yet does not cost a request on every run. Items on the
# local side are looked at afresh each time, which costs next to nothing.

# Seconds since 1970 for a UTC date and time, as rclone and rsync print them
# ("2026-12-04 21:10:20" or "2026/12/04 21:10:20"). Plain arithmetic, so no
# date implementation has to understand the format.
AWK_EPOCH='
  function epoch(d, t,   a, y, m, dd, era, yoe, doy, doe) {
    gsub("/", "-", d)
    if (split(d, a, "-") != 3) return ""
    y = a[1] + 0; m = a[2] + 0; dd = a[3] + 0
    if (y < 1970 || m < 1 || m > 12 || dd < 1 || dd > 31) return ""
    if (split(t, a, ":") < 2) return ""
    if (m <= 2) { y--; m += 12 }
    era = int(y / 400)
    yoe = y - era * 400
    doy = int((153 * (m - 3) + 2) / 5) + dd - 1
    doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
    return (era * 146097 + doe - 719468) * 86400 + a[1] * 3600 + a[2] * 60 + int(a[3])
  }
'

# Size, modification time and kind of local items. Relative paths on stdin,
# "path<TAB>size<TAB>modified" out, size being "dir" for a folder. Items that
# do not exist are simply not printed.
local_details() {   # $1 = local root, ending in /
  if [ "$XARGS0" -eq 1 ]; then
    ROOT="$1" awk '{ print ENVIRON["ROOT"] $0 }' \
      | tr '\n' '\000' \
      | xargs -0 -r stat -c "%F$TAB%s$TAB%Y$TAB%n" 2>/dev/null
  else
    while IFS= read -r _ld; do
      stat -c "%F$TAB%s$TAB%Y$TAB%n" "$1$_ld" 2>/dev/null
    done
  fi | ROOT="$1" awk -F "$TAB" '
    BEGIN { OFS = FS; r = ENVIRON["ROOT"] }
    NF >= 4 {
      n = $4
      for (i = 5; i <= NF; i++) n = n FS $i
      if (substr(n, 1, length(r)) == r) n = substr(n, length(r) + 1)
      print n, ($1 == "directory" ? "dir" : $2), $3
    }'
}

# The same for items on the server, listed in a file. Fails only when the
# server gave no answer at all; items it does not have are left out.
remote_details() {   # $1 = remote root, $2 = file of relative paths
  _rd="/tmp/media-sync.rdetails.$$"
  : > "$_rd"
  if [ "$PROTOCOL" = "webdav" ]; then
    # In UTC, so the times need no time zone to be read back.
    TZ=UTC rclone lsf -R --files-from "$2" --format pst --separator "$TAB" \
        $RCLONE_NET "$1" < /dev/null > "$_rd" 2>/dev/null
    _rs=$?
    [ "$_rs" -eq 0 ] || [ -s "$_rd" ] || { rm -f "$_rd"; return 1; }
    awk -F "$TAB" "$AWK_EPOCH"'
      BEGIN { OFS = FS }
      NF >= 3 {
        split($3, dt, " ")
        p = $1; size = $2
        if (p ~ /\/$/) { sub(/\/$/, "", p); size = "dir" }
        print p, size, epoch(dt[1], dt[2])
      }' "$_rd"
  else
    # -8 leaves names with umlauts as they are rather than escaping them.
    # rsync groups the digits of a size with commas; they are dropped.
    TZ=UTC rsync --list-only -8 --files-from="$2" -e "$RSH" "$1" \
        < /dev/null > "$_rd" 2>/dev/null
    _rs=$?
    [ "$_rs" -eq 0 ] || [ "$_rs" -eq 23 ] || [ -s "$_rd" ] || { rm -f "$_rd"; return 1; }
    awk "$AWK_EPOCH"'
      BEGIN { OFS = sprintf("%c", 9) }
      NF >= 5 {
        line = $0
        for (i = 1; i <= 4; i++) sub(/^[^ ]+ +/, "", line)
        size = $2; gsub(",", "", size)
        if (substr($1, 1, 1) == "d") size = "dir"
        print line, size, epoch($3, $4)
      }' "$_rd"
  fi
  rm -f "$_rd"
}

# Everything in the Nextcloud trash bin: "original location<TAB>deleted".
# The location is relative to the user's files, like the paths of the pairs.
# Fails when the trash bin cannot be read, or this is not Nextcloud.
trash_entries() {
  case "$WEBDAV_URL" in */remote.php/dav/files/*) ;; *) return 1 ;; esac
  _tb="${WEBDAV_URL%%/remote.php/dav/files/*}"
  _tu="${WEBDAV_URL#*/remote.php/dav/files/}"
  _tu="${_tu%%/*}"
  _tr="/tmp/media-sync.trash.$$"
  curl -sS -f -u "$WEBDAV_USER:$WEBDAV_PASS" -X PROPFIND -H 'Depth: 1' \
      -H "$PROPFIND_TYPE" --max-time 120 \
      --data '<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns"><d:prop><nc:trashbin-original-location/><nc:trashbin-deletion-time/></d:prop></d:propfind>' \
      "$_tb/remote.php/dav/trashbin/$(urlencode_path "$_tu")/trash/" \
      < /dev/null > "$_tr" 2>/dev/null || { rm -f "$_tr"; return 1; }
  # Read tag by tag, so it does not matter how the answer is laid out or which
  # prefixes the server gives its namespaces.
  awk '
    BEGIN { RS = "<"; QT = sprintf("%c", 34); AP = sprintf("%c", 39) }
    function unescape(s) {
      gsub("&lt;", "<", s); gsub("&gt;", ">", s); gsub("&quot;", QT, s)
      gsub("&#0*39;", AP, s); gsub("&apos;", AP, s); gsub("&amp;", "\\&", s)
      return s
    }
    {
      tag = $0; sub(/>.*/, "", tag)
      text = $0; sub(/^[^>]*>/, "", text)
      gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", text)
      if (tag ~ /^\//) {
        if (tag ~ /^\/([A-Za-z0-9]+:)?response$/) {
          if (loc != "" && when ~ /^[0-9]+$/) printf "%s\t%s\n", unescape(loc), when
          loc = ""; when = ""
        }
        next
      }
      name = tag; sub(/[ \t\r\n].*/, "", name); sub(/^.*:/, "", name)
      if (name == "trashbin-original-location") { loc = text; sub(/^\//, "", loc) }
      else if (name == "trashbin-deletion-time") when = text
    }' "$_tr"
  rm -f "$_tr"
}

# Write $INFO_FILE for everything in $PENDING_FILE. Never fatal: whatever
# cannot be found out is left unknown, and the review shows less.
build_pending_info() {   # $1 = 1 to look things up, 0 to carry over what is known
  : > "$INFO_FILE"
  [ -s "$PENDING_FILE" ] || return 0
  _iw="/tmp/media-sync.infowork.$$"
  _res="/tmp/media-sync.infores.$$"
  _req="/tmp/media-sync.inforeq.$$"
  _pre="/tmp/media-sync.infopre.$$"
  _bin="/tmp/media-sync.infobin.$$"
  : > "$_res"; : > "$_req"; : > "$_pre"; : > "$_bin"
  if [ "$PROTOCOL" = "webdav" ]; then _dav=1; else _dav=0; fi

  # What is already known, and what is new. An item that was waiting before
  # this run but has no details yet was waiting before they were recorded,
  # so when it became one-sided is not known.
  OLD="$PENDING_INFO" PREV="$PREV_PENDING" SYNCED="$SYNCED_BEFORE_FILE" WHY="$REASON_FILE" \
  NOW="$RUN_EPOCH" DAV="$_dav" awk -F "$TAB" '
    BEGIN {
      OFS = FS
      while ((getline l < ENVIRON["OLD"]) > 0) { split(l, f, FS); old[f[1] FS f[2]] = l }
      while ((getline l < ENVIRON["PREV"]) > 0) { split(l, f, FS); prev[f[1] FS f[3]] = 1 }
      while ((getline l < ENVIRON["SYNCED"]) > 0) { split(l, f, FS); synced[f[1]] = f[2] }
      while ((getline l < ENVIRON["WHY"]) > 0) { split(l, f, FS); reason[f[1] FS f[2]] = f[3] }
    }
    {
      k = $1 FS $3
      if (seen[k]++) next
      if (k in old) {
        split(old[k], f, FS)
        # What this run found out, or else what was known before - a run that
        # skipped the pair, or could not tell, has nothing to add.
        r = ((k in reason) && reason[k] != "") ? reason[k] : f[8]
        print $1, $2, $3, f[3], f[4], f[5], f[6], f[7], r
        next
      }
      pair = $1; sub(/ (pull|push)$/, "", pair)
      if (k in prev) { from = ""; to = "" } else { from = synced[pair]; to = ENVIRON["NOW"] }
      del = ($2 == "local" && ENVIRON["DAV"] == "1") ? "?" : ""
      print $1, $2, $3, "?", "", from, to, del, reason[k]
    }
  ' "$PENDING_FILE" > "$_iw"

  _bin_ok=0
  if [ "$1" = "1" ]; then
    _asked=0
    awk -F "$TAB" '{ print $1 FS $2 }' "$_iw" | sort -u > "$_iw.labels"
    while IFS="$TAB" read -r _label _side; do
      _pp="$(pair_paths "${_label% *}")"
      [ -n "$_pp" ] || continue
      _remote="$(printf '%s' "$_pp" | cut -f1)"
      _local="$(printf '%s' "$_pp" | cut -f2)"
      _list="/tmp/media-sync.infolist.$$"
      case "$_side" in
        local)
          # A local folder that is not there at all (a share not mounted, say)
          # says nothing about the items in it.
          [ -d "$_local" ] || continue
          L="$_label" awk -F "$TAB" '$1 == ENVIRON["L"] { print $3 }' "$_iw" \
            | local_details "$_local" \
            | L="$_label" awk -v OFS="$TAB" '{ print ENVIRON["L"], $0 }' >> "$_res"
          printf '#local\t%s\n' "$_label" >> "$_res"
          # Where these would be in the trash bin, if they were deleted there.
          _sub="${WEBDAV_URL#*/remote.php/dav/files/}"
          case "$_sub" in */*) _sub="${_sub#*/}" ;; *) _sub="" ;; esac
          printf '%s\t%s%s\n' "$_label" "$_sub" "${_remote#dav:}" >> "$_pre"
          ;;
        remote)
          L="$_label" MAX="$MAX_DETAILS_FETCH" awk -F "$TAB" '
            $1 == ENVIRON["L"] && $4 == "?" && n < ENVIRON["MAX"] + 0 { print $3; n++ }
          ' "$_iw" > "$_list"
          if [ -s "$_list" ]; then
            if remote_details "$_remote" "$_list" > "$_list.out"; then
              L="$_label" awk -v OFS="$TAB" '{ print ENVIRON["L"], $0 }' "$_list" >> "$_req"
              L="$_label" awk -v OFS="$TAB" '{ print ENVIRON["L"], $0 }' "$_list.out" >> "$_res"
              _asked=$(( _asked + $(wc -l < "$_list" | tr -d ' ') ))
            else
              log "[$_label] the server did not say anything about the waiting items - asked again next run"
            fi
          fi
          rm -f "$_list" "$_list.out"
          ;;
      esac
    done < "$_iw.labels"
    rm -f "$_iw.labels"
    [ "$_asked" -gt 0 ] && log "looked up $_asked waiting item(s) on the server, for the review"

    if [ "$_dav" -eq 1 ] && awk -F "$TAB" '$2 == "local" && $8 == "?" { f = 1; exit } END { exit !f }' "$_iw"; then
      if trash_entries > "$_bin"; then
        _bin_ok=1
      else
        log "the Nextcloud trash bin could not be read - asked again next run"
      fi
    fi
  fi

  # Put it together. A lookup that ran answers for every item it covered:
  # what it did not find is no longer there.
  RES="$_res" REQ="$_req" PRE="$_pre" BIN="$_bin" BINOK="$_bin_ok" \
  awk -F "$TAB" '
    BEGIN {
      OFS = FS
      while ((getline l < ENVIRON["RES"]) > 0) {
        n = split(l, f, FS)
        if (f[1] == "#local") { statted[f[2]] = 1; continue }
        if (n < 4) continue
        size[f[1] FS f[2]] = f[3]; mod[f[1] FS f[2]] = f[4]
      }
      while ((getline l < ENVIRON["REQ"]) > 0) { split(l, f, FS); asked[f[1] FS f[2]] = 1 }
      while ((getline l < ENVIRON["PRE"]) > 0) { split(l, f, FS); prefix[f[1]] = f[2] }
      while ((getline l < ENVIRON["BIN"]) > 0) {
        split(l, f, FS)
        if (!(f[1] in bin) || f[2] + 0 > bin[f[1]] + 0) bin[f[1]] = f[2]
      }
      binok = ENVIRON["BINOK"] == "1"
    }
    {
      label = $1; side = $2; path = $3; s = $4; m = $5; from = $6; to = $7; del = $8
      k = label FS path
      if (k in size) { s = size[k]; m = mod[k] }
      else if ((side == "local" && (label in statted)) || (k in asked)) { s = ""; m = "" }
      if (side == "local" && del == "?" && binok && (label in prefix)) {
        # The item itself, or a folder above it that went to the trash whole.
        p = prefix[label] path; sub(/\/$/, "", p)
        t = ""
        while (p != "") {
          if (p in bin) { t = bin[p]; break }
          if (!match(p, "/[^/]*$")) break
          p = substr(p, 1, RSTART - 1)
        }
        # A deletion from before the pair was last in step is about an
        # earlier copy of the same name, not about this one.
        if (t != "" && from != "" && t + 0 < from + 0) t = ""
        del = t
      }
      print label, path, s, m, from, to, del, $9
    }
  ' "$_iw" > "$INFO_FILE"
  rm -f "$_iw" "$_res" "$_req" "$_pre" "$_bin"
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
  build_pending_info 0 || : > "$INFO_FILE"
  FINISHED=1
  # Say what actually happened. A run that could carry out nothing used to end
  # on "Review decisions applied" and count as a success.
  if [ "$RESOLVE_LEFT" -gt 0 ]; then
    write_state failed "$RESOLVE_LEFT reviewed item(s) could not be carried out - see the log"
    if [ "$RESOLVE_DONE" -gt 0 ]; then
      log "Review decisions carried out for $RESOLVE_DONE item(s) - $RESOLVE_LEFT could not be and stay in the review"
    else
      log "Review decisions not carried out - $RESOLVE_LEFT item(s) stay in the review"
    fi
  else
    write_state ok ""
    if [ "$RESOLVE_DONE" -gt 0 ]; then
      log "Review decisions applied - $RESOLVE_DONE item(s) carried out"
    elif [ "$DRY_RUN" -eq 1 ]; then
      log "Dry run - review decisions not carried out"
    else
      log "Review decisions applied - nothing needed doing"
    fi
  fi
  show_processed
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
  PAIR_EXCLUDES="$pair_excl"
  [ "$MODE" = "sync" ] && mkdir -p "$lpath"
  PAIR_FAILED=0
  # When the pair was last in step, before this run - the start of what the
  # review calls "on one side only since" for anything found now.
  PAIR_START_EPOCH="$(date +%s)"
  _was="$(cat "$(pair_synced "$name")" 2>/dev/null || true)"
  if [ -z "$_was" ] && [ -f "$(pair_stamp "$name")" ]; then
    _was="$(date -r "$(pair_stamp "$name")" +%s 2>/dev/null || true)"
  fi
  printf '%s\t%s\n' "$name" "$_was" >> "$SYNCED_BEFORE_FILE"
  : > "$HOLD_FILE"
  : > "$RETRY_FILE"
  snapshot_pair "$rpath" "$lpath"
  open_known "$name" "$remote" "$lpath"

  # Deletions are resolved per direction *before* the merge: once both sides
  # have been merged, nothing looks deleted any more.
  # Nothing changed at all is decided first, and costs one request.
  if pair_unchanged "$name" "$rpath" "$lpath"; then
    _when="$(stamp_time "$(pair_stamp "$name")" || true)"
    log "[$name] nothing has changed on either side since the last sync${_when:+ at $_when} - skipped"
    log "      the server tag is unchanged and nothing under $lpath is newer than then"
    carry_pending "$name pull"
    carry_pending "$name push"
    mark_pair_synced "$name"
    start_known "$name"
    continue
  fi

  # Something changed. Work out how much of the tree that covers, so the
  # comparison is limited to it rather than to everything: what moved on
  # either side, what is still waiting for a decision, and what did not go
  # through last time. When that cannot be worked out the whole pair is
  # compared, and the log says why.
  if recording_on && [ "$FULL" -eq 0 ]; then
    if narrow_pair "$name" "$rpath" "$lpath" > "$NARROW_FILE"; then
      log "[$name] comparing only what changed: $(cat "$WHY_FILE")"
      [ -s "$COVER_FILE" ] && log "      covers $(cat "$COVER_FILE")"
      cat "$NARROW_FILE" >> "$FILTER_FILE"
      printf -- '- **\n' >> "$FILTER_FILE"
    else
      log "[$name] comparing the whole pair - $(cat "$WHY_FILE")"
      stage_root_level "$rpath"
    fi
  elif [ "$PROTOCOL" = "webdav" ]; then
    if [ "$FULL" -eq 1 ]; then
      log "[$name] comparing the whole pair - a full comparison was asked for"
      stage_root_level "$rpath"
    fi
  fi

  # An include list limits the comparison to its folders, however it was
  # narrowed otherwise.
  if [ -n "$(clean_list "$INCLUDE_DIRS")" ]; then
    AREA_ALL=0; AREA_TOP=0
    clean_list "$INCLUDE_DIRS" | sed "s#^/*#T$TAB#; s#/*\$##" > "$AREA_FILE"
  fi

  # A direction this run does not sync cannot answer for the items waiting on
  # it. They are kept in the review and held back from the direction that
  # does run - otherwise a pull would copy back the very files whose deletion
  # here the review is asking about, and drop the question with them.
  if [ "$CHECK_DELETES" -eq 1 ]; then
    [ "$DO_PULL" -eq 1 ] || carry_pending "$name pull"
    [ "$DO_PUSH" -eq 1 ] || carry_pending "$name push"
  fi

  # Every scan runs before any transfer, so that what one direction is about
  # to ask about is not quietly put back by the other. See scan_one_way.
  _pull_del=""; _push_del=""
  compare_pair "$name" "$remote" "$lpath"
  if [ "$DO_PULL" -eq 1 ]; then scan_one_way "$name pull" "$remote" "$lpath"; _pull_del="$DEL_OPT"; fi
  if [ "$DO_PUSH" -eq 1 ]; then scan_one_way "$name push" "$lpath"  "$remote"; _push_del="$DEL_OPT"; fi

  # A sync that deletes makes one side match the other, new files included.
  # Those are kept out of it and copied by name afterwards.
  _by_name=0
  if [ -n "$_pull_del$_push_del" ] && [ -s "$ADDED_FILE" ]; then
    cut -f2- "$ADDED_FILE" >> "$HOLD_FILE"
    _by_name=1
  fi
  apply_holds

  # A pair whose comparison got no answer is not synced at all: without the
  # scan, a transfer would copy back the very items the review is waiting on.
  if [ "$PAIR_FAILED" -eq 1 ]; then
    FAILED_PAIRS="${FAILED_PAIRS:+$FAILED_PAIRS, }$name"
    log "[$name] not synced this time - the next run tries it again"
    continue
  fi

  _went=1
  if [ "$DO_PULL" -eq 1 ]; then
    transfer_one_way "$name pull" "$remote" "$lpath" "$_pull_del"
    if [ "$TRANSFER_OK" -eq 1 ]; then note_copied "$name push" "$_by_name"; else _went=0; fi
  fi
  if [ "$DO_PUSH" -eq 1 ]; then
    transfer_one_way "$name push" "$lpath"  "$remote" "$_push_del"
    if [ "$TRANSFER_OK" -eq 1 ]; then note_copied "$name pull" "$_by_name"; else _went=0; fi
  fi
  if [ "$_by_name" -eq 1 ] && [ "$MODE" = "sync" ] && [ "$PAIR_FAILED" -eq 0 ]; then
    copy_new_by_name "$name" "$remote" "$lpath"
  fi

  # Only a pair that went through is recorded as settled. Recording one that
  # failed made later runs skip it as unchanged, so the change that had not
  # been synced never was.
  if [ "$PAIR_FAILED" -eq 1 ]; then
    FAILED_PAIRS="${FAILED_PAIRS:+$FAILED_PAIRS, }$name"
    log "[$name] not recorded as synced - the next run compares it again"
    continue
  fi
  record_pair_state "$name"
  mark_pair_synced "$name"
  update_known "$name" "$_went"
done <<EOF
$SYNC_PAIRS
EOF

[ "$MODE" = "sync" ] && [ "$RUN_HAD_ERRORS" -eq 0 ] && LAST_SUCCESS="$(now_iso)"
build_pending_info 1 || : > "$INFO_FILE"
FINISHED=1
if [ -n "$FAILED_PAIRS" ]; then
  write_state failed "could not sync $FAILED_PAIRS - see the log"
elif [ "$RUN_HAD_ERRORS" -eq 1 ]; then
  write_state failed "some items could not be transferred - see the log"
else
  write_state ok ""
fi

# Close every run with what was found, so the outcome is readable without
# scrolling back through the whole run or opening the report file.
summarise_pending() {
  if [ ! -s "$PENDING_FILE" ]; then
    # Only a run that went through can say so. One that failed may simply
    # not have been able to look.
    [ -s "$PREV_PENDING" ] && [ "$MODE" = "sync" ] && [ "$RUN_HAD_ERRORS" -eq 0 ] \
      && log "Nothing is waiting for a decision any more"
    return 0
  fi
  _total="$(wc -l < "$PENDING_FILE" | tr -d ' ')"
  # An unanswered review is the same list run after run. Saying so in one
  # line keeps the Log tab readable; the folders are listed whenever the list
  # has changed.
  if [ -s "$PREV_PENDING" ] \
     && [ "$(sort "$PENDING_FILE")" = "$(sort "$PREV_PENDING")" ]; then
    log "$_total item(s) are still waiting for a decision, the same as after the last run"
  else
    log "$_total item(s) exist on one side only and were left alone:"
    # The same rows the review shows, so the two can be read side by side.
    pending_groups | awk '
      BEGIN { FS = sprintf("%c", 9) }
      {
        where = ($2 == "local") ? "on Home Assistant only" \
              : ($2 == "remote") ? "on the server only" : "on one side only"
        folder = ($3 == "(root)") ? "top level" : $3
        printf "      %s - %s: %d %s, %s\n", $1, folder, $4, ($4 == 1 ? "file" : "files"), where
      }
    '
    log "Full list: $DELETE_REPORT"
  fi
  [ "$MODE" = "sync" ] && log "Decide on them under Settings > Repairs in Home Assistant."
  true
}

case "$MODE" in
  dry_run) log "Dry run complete - nothing was changed" ;;
  scan)    log "Scan complete" ;;
  *)       log "Done" ;;
esac

summarise_pending
show_processed
