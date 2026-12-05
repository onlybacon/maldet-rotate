#!/usr/bin/env bash
# maldet-rotate.sh — scan the system in slices, rotating through a parts list
# until every part has been scanned, then start a new cycle. Each run keeps
# scanning parts until DEADLINE (default 05:00), so small parts share a night.
# Meant to be run by maldet-rotate.timer (default 03:30).
# License: GPL-3.0-or-later. https://github.com/onlybacon/maldet-rotate
# Settings: /etc/maldet-rotate/maldet-rotate.conf (optional, see the README).
#
# Incremental: once a part has had one complete scan, later scans of it only
# look at files that are new or changed since its last complete scan. This
# goes by ctime, so files copied or moved in with old dates are still caught.
# Every part still gets a full rescan every FULL_EVERY_DAYS days, so old files
# get checked against new signatures.
#
# Priority: before DEADLINE the scan runs at full normal priority so it
# finishes fast; once DEADLINE passes, anything still running (and anything
# it starts later) drops to idle CPU and disk priority.
#
# Usage (as root):
#   maldet-rotate.sh              scan parts until the deadline (one part if run after it)
#   maldet-rotate.sh --dry-run    show what the next run would scan, change nothing
#   maldet-rotate.sh --list       show every part, whether it's done this cycle,
#                                 and the date of its last complete scan
#   maldet-rotate.sh --reset      start a fresh cycle (forget what's been scanned)
#   maldet-rotate.sh --full       make this run's scans full instead of incremental
#   maldet-rotate.sh --all        scan every part now, ignoring the deadline and the
#                                 rotation (used by maldet-steam.service)
#   maldet-rotate.sh --resume-monitor   restart real-time monitoring if a scan left it
#                                 paused (used by the services' ExecStopPost)
#   --parts FILE  --state DIR     use another parts list / state folder (defaults:
#                                 /etc/maldet-rotate/parts.list, /var/lib/maldet-rotate)
#   Force a full rescan of everything next time:  rm -r <state dir>/stamps
#
# parts.list format (one part per line, '#' lines are comments):
#   /etc /boot /root            several paths scanned together as one part
#   each: /mnt/data/*           every match of the glob becomes its own part
#   skip: /home/alice/.cache     drop this path (and anything under it) from glob results
# Paths are whitespace-separated, so a path containing spaces must be reached
# through a glob (each: or a * in a normal line).

[ -z "${BASH_VERSION:-}" ] && exec bash "$0" "$@"
set -uo pipefail
shopt -s nullglob

PARTS_FILE="/etc/maldet-rotate/parts.list"
STATE_DIR="/var/lib/maldet-rotate"
MALDET="/usr/local/sbin/maldet"
INSPATH="/usr/local/maldetect"
CONF="$INSPATH/conf.maldet"
IGNORE_PATHS_FILE="$INSPATH/ignore_paths"
IGNORE_EXT_FILE="$INSPATH/ignore_file_ext"
# Real-time monitoring is paused while a scheduled scan is running maldet, and
# restarted afterwards with a catch-up scan of whatever arrived meanwhile.
MONITOR_UNIT="maldet.service"
MONITOR_PATHS_FILE="$INSPATH/monitor_paths"
PAUSE_FLAG="/run/maldet-rotate.monitor-paused"   # mtime = when it was paused
ACTIVE_LOCK="/run/maldet-rotate.active"          # held (shared) by every running scan
SEP=$'\x1f'          # separates paths inside one part
DEADLINE="05:00"     # don't start a new part after this time
FULL_EVERY_DAYS=90   # full rescan of each part at least this often
# Both passes: don't add /tmp, /var/tmp, /dev/shm to every scan (maldet's
# scan_tmpdir_paths does that by default). Those folders are watched in real
# time already, and their vanishing files make clamscan error out, which
# makes maldet disable quarantine for the whole run.
USER_PASS_OPTS="scan_tmpdir_paths="
# Pass 2 settings: include root-owned files, never quarantine.
ROOT_PASS_OPTS="scan_tmpdir_paths=,scan_ignore_root=0,quarantine_hits=0"
# Your login name: pass 2 skips your files, since pass 1 already scanned them.
# Leave empty to scan them in both passes.
SCAN_USER=""

# Local settings override the defaults above (DEADLINE, FULL_EVERY_DAYS, SCAN_USER, ...)
CONF_FILE="${MALDET_ROTATE_CONF:-/etc/maldet-rotate/maldet-rotate.conf}"
# shellcheck source=/dev/null
[[ -r $CONF_FILE ]] && . "$CONF_FILE"
[[ -n $SCAN_USER ]] && ROOT_PASS_OPTS+=",scan_ignore_user=$SCAN_USER"

log() { echo "maldet-rotate: $*"; }
die() { log "ERROR: $*" >&2; exit 1; }

MODE="scan"; ALL=0; FORCE_FULL=0
while (( $# )); do
    case "$1" in
        --dry-run)  MODE="dry" ;;
        --list)     MODE="list" ;;
        --reset)    MODE="reset" ;;
        --full)     FORCE_FULL=1 ;;
        --all)      ALL=1 ;;
        --resume-monitor) MODE="resume" ;;   # for ExecStopPost: restart monitoring if a scan left it paused
        --parts)    [[ -n ${2:-} ]] || die "--parts needs a file";   PARTS_FILE="$2"; shift ;;
        --state)    [[ -n ${2:-} ]] || die "--state needs a folder"; STATE_DIR="$2"; shift ;;
        -h|--help)  sed -n '2,/^$/p' "$0"; exit 0 ;;
        *)          die "unknown option: $1 (try --help)" ;;
    esac
    shift
done

DONE_FILE="$STATE_DIR/done"
LOCK_FILE="$STATE_DIR/lock"
STAMP_DIR="$STATE_DIR/stamps"

[[ $EUID -eq 0 ]] || die "run as root"
[[ -r $PARTS_FILE ]] || die "can't read $PARTS_FILE"
[[ $MODE == scan && ! -x $MALDET ]] && die "maldet not found at $MALDET"

mkdir -p "$STATE_DIR" "$STAMP_DIR"
touch "$DONE_FILE"

# --- parse parts.list --------------------------------------------------------
trim() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; printf '%s' "$s"; }

SKIPS=()
RAW_LINES=()
while IFS= read -r line || [[ -n $line ]]; do
    line="$(trim "$line")"
    [[ -z $line || $line == \#* ]] && continue
    if [[ $line == skip:* ]]; then
        s="$(trim "${line#skip:}")"; SKIPS+=("${s%/}")
    else
        RAW_LINES+=("$line")
    fi
done < "$PARTS_FILE"

is_skipped() {
    local p="${1%/}" s
    for s in "${SKIPS[@]}"; do
        [[ $p == "$s" || $p == "$s"/* ]] && return 0
    done
    return 1
}

# Expand one token: globs expand (minus skips); plain paths pass through as-is
# so a missing path can be reported at scan time.
expand_token() {
    local tok="$1" m
    if [[ $tok == *[\*\?\[]* ]]; then
        local IFS=$'\n'
        # shellcheck disable=SC2206
        local -a matches=( $tok )
        for m in "${matches[@]}"; do
            is_skipped "$m" || printf '%s\n' "$m"
        done
    else
        printf '%s\n' "$tok"
    fi
}

PARTS=()
for line in "${RAW_LINES[@]}"; do
    if [[ $line == each:* ]]; then
        read -r -a toks <<< "${line#each:}"
        for t in "${toks[@]}"; do
            while IFS= read -r p; do
                [[ -n $p ]] && PARTS+=("$p")
            done < <(expand_token "$t")
        done
    else
        read -r -a toks <<< "$line"
        part=""
        for t in "${toks[@]}"; do
            while IFS= read -r p; do
                [[ -n $p ]] && part+="${part:+$SEP}$p"
            done < <(expand_token "$t")
        done
        [[ -n $part ]] && PARTS+=("$part")
    fi
done

(( ${#PARTS[@]} )) || die "no parts found in $PARTS_FILE"

pretty() { printf '%s' "${1//$SEP/  }"; }
is_done() { grep -Fxq -- "$1" "$DONE_FILE"; }

# --- scan history (stamps) ---------------------------------------------------
# $STAMP_DIR/<key>       mtime = start of the part's last complete scan
# $STAMP_DIR/<key>.full  mtime = start of the part's last complete FULL scan
part_key() { printf '%s' "$1" | sha1sum | cut -c1-16; }

# True if the part had a complete full scan within FULL_EVERY_DAYS.
recent_full() {
    local k="$1"
    [[ -e $STAMP_DIR/$k && -e $STAMP_DIR/$k.full ]] || return 1
    [[ -n $(find "$STAMP_DIR/$k.full" -maxdepth 0 -mtime "-$FULL_EVERY_DAYS" 2>/dev/null) ]]
}

# Does this maldet accept a file list (-f / --file-list)? Without it, every
# scan has to be a full one.
HAVE_FILELIST=0
if [[ -x $MALDET ]] && "$MALDET" --help 2>&1 | grep -q -- '--file-list'; then
    HAVE_FILELIST=1
fi

needs_full() {  # $1 = part key
    (( FORCE_FULL )) || (( ! HAVE_FILELIST )) || ! recent_full "$1"
}

# --- simple modes ------------------------------------------------------------
if [[ $MODE == reset ]]; then
    : > "$DONE_FILE"; log "cycle reset; next run starts from part 1"; exit 0
fi

if [[ $MODE == list ]]; then
    i=0
    for p in "${PARTS[@]}"; do
        i=$((i+1))
        if is_done "$p"; then mark="done"; else mark="    "; fi
        k="$(part_key "$p")"
        if [[ -e $STAMP_DIR/$k ]]; then when="$(date -r "$STAMP_DIR/$k" +%F)"; else when="never"; fi
        printf '%3d [%s] last complete scan: %-10s  %s\n' "$i" "$mark" "$when" "$(pretty "$p")"
    done
    exit 0
fi

# --- pick the next part ------------------------------------------------------
pick_next() {
    local p
    for p in "${PARTS[@]}"; do
        is_done "$p" || { printf '%s' "$p"; return; }
    done
}

if [[ $MODE == dry ]]; then
    if (( ALL )); then next="${PARTS[0]}"; else next="$(pick_next)"; [[ -z $next ]] && next="${PARTS[0]}"; fi
    k="$(part_key "$next")"
    if needs_full "$k"; then
        how="full scan"
    else
        how="incremental: files new or changed since $(date -r "$STAMP_DIR/$k" '+%F %R')"
    fi
    log "next run starts with: $(pretty "$next") — $how"
    (( HAVE_FILELIST )) || log "note: this maldet has no --file-list option, so every scan is a full one"
    exit 0
fi

# --- scan (one run at a time) ------------------------------------------------
exec 9> "$LOCK_FILE"
flock -n 9 || { log "previous scan still running; skipping this run"; exit 0; }

rm -f "$STAMP_DIR"/new.*   # leftovers from a run that was killed
LIST_USER="$(mktemp "$STATE_DIR/list-user.XXXXXX")"
LIST_ROOT="$(mktemp "$STATE_DIR/list-root.XXXXXX")"

(( HAVE_FILELIST )) || log "this maldet has no --file-list option; doing full scans only"

# maldet's own size limit, applied to the file lists too (e.g. 200M -> find -size -200M)
MAXSIZE="$(sed -n 's/^scan_max_filesize="\{0,1\}\([0-9][0-9]*[kMG]\{0,1\}\)"\{0,1\}.*/\1/p' "$CONF" 2>/dev/null | tail -n1)"
[[ $MAXSIZE =~ ^[0-9]+$ ]] && MAXSIZE+="c"

# Keep starting new parts until the deadline. A part already running when the
# deadline passes is allowed to finish. Started after the deadline (e.g. by
# hand in the afternoon), only one part is scanned.
deadline=$(date -d "$DEADLINE" +%s)
(( $(date +%s) >= deadline )) && ONE_ONLY=1

# maldet applies its own scan_cpunice/scan_ionice to the scanners it starts,
# so each maldet run is told which priority to use for the current time.
with_prio() {
    if (( $(date +%s) < deadline )); then
        printf '%s,scan_cpunice=0,scan_ionice=0' "$1"
    else
        printf '%s,scan_cpunice=19,scan_ionice=7' "$1"
    fi
}

# From the deadline on, keep this scan's whole process group at idle priority
# (re-applied every 30s so scanners started later are caught too).
PGID="$(ps -o pgid= -p $$ | tr -d ' ')"
idle_after_deadline() {
    local now; now=$(date +%s)
    (( now < deadline )) && sleep $((deadline - now))
    log "past $DEADLINE — dropping the scan to idle priority"
    while kill -0 $$ 2>/dev/null; do
        renice -n 19 -g "$PGID" >/dev/null 2>&1
        ionice -c3 -P "$PGID" >/dev/null 2>&1
        sleep 30
    done
}
idle_after_deadline &
WATCHER=$!
exec 8> "$ACTIVE_LOCK"; flock -s 8
trap 'declare -F resume_monitor >/dev/null && resume_monitor; kids=$(pgrep -P "$WATCHER"); kill "$WATCHER" 2>/dev/null; [[ -n $kids ]] && kill $kids 2>/dev/null; rm -f "$LIST_USER" "$LIST_ROOT"' EXIT

# Run one maldet scan; returns 1 only if maldet itself failed to run.
run_maldet() {
    local label="$1"; shift
    local rc
    pause_monitor
    "$MALDET" "$@"
    rc=$?
    if (( rc >= 126 )); then
        log "maldet failed during $label (exit $rc); part will be retried next run"
        return 1
    fi
    return 0
}

# Full scan of comma-joined paths, two passes over the same paths:
#   1. normal config: non-root files are scanned and hits QUARANTINED
#      (conf.maldet has scan_ignore_root=1, quarantine_hits=1)
#   2. root-owned files only (user files skipped so they aren't scanned twice):
#      hits are REPORTED/EMAILED, never quarantined
scan_target() {
    local target="$1" failed=0
    log "pass 1 (user files, quarantine on): $target"
    run_maldet "pass 1" -co "$(with_prio "$USER_PASS_OPTS")" -a "$target" || failed=1
    log "pass 2 (root files, report only): $target"
    run_maldet "pass 2" -co "$(with_prio "$ROOT_PASS_OPTS")" -a "$target" || failed=1
    return "$failed"
}

# Write the files to scan into two lists: root-owned and everyone else's.
# $1 = stamp file (only files changed after it) or "" (every file); rest = paths.
# maldet's ignore_paths, ignore_file_ext and size limit are applied here too.
build_lists() {
    local stamp="$1"; shift
    local -a newer=() size=()
    [[ -n $stamp ]] && newer=(-cnewer "$stamp")
    [[ -n $MAXSIZE ]] && size=(-size "-$MAXSIZE")
    : > "$LIST_USER"; : > "$LIST_ROOT"
    find "$@" -type f "${newer[@]}" "${size[@]}" -printf '%u\t%p\n' 2>/dev/null \
    | awk -v ipf="$IGNORE_PATHS_FILE" -v ief="$IGNORE_EXT_FILE" \
          -v ul="$LIST_USER" -v rl="$LIST_ROOT" '
        BEGIN {
            while ((getline l < ipf) > 0) {
                gsub(/^[ \t]+|[ \t]+$/, "", l)
                if (l != "" && l !~ /^#/) { sub(/\/$/, "", l); ip[++np] = l }
            }
            while ((getline l < ief) > 0) {
                gsub(/^[ \t]+|[ \t]+$/, "", l)
                if (l != "" && l !~ /^#/) { l = tolower(l); if (substr(l, 1, 1) != ".") l = "." l; ie[++ne] = l }
            }
        }
        {
            t = index($0, "\t"); owner = substr($0, 1, t - 1); p = substr($0, t + 1); lp = tolower(p)
            # ignore_paths lines are folder paths or regexes (e.g. /drive_c/windows/.../d3d12core\.dll$)
            for (i = 1; i <= np; i++) if (p == ip[i] || index(p, ip[i] "/") == 1 || p ~ ip[i]) next
            for (i = 1; i <= ne; i++) {
                e = ie[i]
                if (length(lp) > length(e) && substr(lp, length(lp) - length(e) + 1) == e) next
            }
            if (owner == "root") print p > rl; else print p > ul
        }'
}

# Scan the two lists built by build_lists (same two passes as scan_target).
scan_lists() {
    local failed=0 nu nr
    nu=$(grep -c . "$LIST_USER"); nr=$(grep -c . "$LIST_ROOT")
    if (( nu + nr == 0 )); then
        log "no new or changed files — nothing to scan"
        return 0
    fi
    if (( nu )); then
        log "pass 1 (user files, quarantine on): $nu file(s)"
        run_maldet "pass 1" -co "$(with_prio "$USER_PASS_OPTS")" -f "$LIST_USER" || failed=1
    fi
    if (( nr )); then
        log "pass 2 (root files, report only): $nr file(s)"
        run_maldet "pass 2" -co "$(with_prio "$ROOT_PASS_OPTS")" -f "$LIST_ROOT" || failed=1
    fi
    return "$failed"
}

# --- pausing real-time monitoring ---------------------------------------------
NO_PAUSE=0
pause_monitor() {
    (( NO_PAUSE )) && return 0
    [[ -n $MONITOR_UNIT ]] || return 0                          # pausing turned off
    systemctl is-active --quiet "$MONITOR_UNIT" || return 0   # not running (or already paused)
    [[ -e $PAUSE_FLAG ]] || touch "$PAUSE_FLAG"   # keep an older pause time if one exists
    log "pausing real-time monitoring ($MONITOR_UNIT) while scanning"
    systemctl stop "$MONITOR_UNIT" || log "WARNING: couldn't stop $MONITOR_UNIT"
}

# Drop files from the lists that have disappeared since (temp files).
prune_missing() {
    local f p
    for f in "$LIST_USER" "$LIST_ROOT"; do
        while IFS= read -r p; do [[ -e $p ]] && printf '%s\n' "$p"; done < "$f" > "$f.tmp"
        mv -f "$f.tmp" "$f"
    done
}

resume_monitor() {
    [[ -e $PAUSE_FLAG ]] || return 0
    NO_PAUSE=1
    # Another scheduled scan still running? It will restart monitoring when it ends.
    if ! flock -n -x 8; then
        log "another scheduled scan is still running; it will restart real-time monitoring"
        return 0
    fi
    flock -s 8
    log "restarting real-time monitoring ($MONITOR_UNIT)"
    systemctl start "$MONITOR_UNIT" \
        || log "WARNING: couldn't start $MONITOR_UNIT — start it by hand: sudo systemctl start $MONITOR_UNIT"
    # Catch up on files that arrived in the watched folders while it was paused.
    local l
    local -a mpaths=()
    if [[ -r $MONITOR_PATHS_FILE ]]; then
        while IFS= read -r l || [[ -n $l ]]; do
            l="$(trim "$l")"
            [[ -z $l || $l == \#* ]] && continue
            [[ -e $l ]] && mpaths+=("$l")
        done < "$MONITOR_PATHS_FILE"
    fi
    if (( ${#mpaths[@]} && HAVE_FILELIST )); then
        log "catch-up: scanning files that arrived in watched folders since $(date -r "$PAUSE_FLAG" '+%F %R')"
        build_lists "$PAUSE_FLAG" "${mpaths[@]}"
        prune_missing
        scan_lists
    fi
    rm -f "$PAUSE_FLAG"
}

mark_done() {
    (( ALL )) && return 0
    is_done "$1" && return 0
    local tmp
    tmp="$(mktemp "$STATE_DIR/done.XXXXXX")"
    { cat "$DONE_FILE"; printf '%s\n' "$1"; } > "$tmp" && mv -f "$tmp" "$DONE_FILE"
}

scan_part() {
    local part="$1" path failed=0 all_present=1 full=0
    local -a paths present=()
    IFS="$SEP" read -r -a paths <<< "$part"
    for path in "${paths[@]}"; do
        if [[ -e $path ]]; then
            present+=("$path")
        else
            log "skipping $path (not present — drive unplugged?)"
            all_present=0
        fi
    done
    if (( ${#present[@]} == 0 )); then
        log "nothing present in this part"
        mark_done "$part"
        return 0
    fi

    local key stamp new_stamp
    key="$(part_key "$part")"
    stamp="$STAMP_DIR/$key"
    new_stamp="$(mktemp "$STAMP_DIR/new.XXXXXX")"   # its mtime marks the start of this scan
    needs_full "$key" && full=1

    if (( full )); then
        log "full scan"
        # maldet takes a comma-separated path list, so most of the part is one
        # run per pass (each run has several minutes of startup cost). Paths that
        # contain a comma go through a file list instead.
        local -a joinable=() commas=()
        for path in "${present[@]}"; do
            if [[ $path == *,* ]]; then commas+=("$path"); else joinable+=("$path"); fi
        done
        if (( ${#joinable[@]} )); then
            scan_target "$(IFS=,; printf '%s' "${joinable[*]}")" || failed=1
        fi
        if (( ${#commas[@]} )); then
            if (( HAVE_FILELIST )); then
                build_lists "" "${commas[@]}"
                scan_lists || failed=1
            else
                for path in "${commas[@]}"; do
                    log "WARNING: can't scan '$path' — maldet splits paths on commas; rename it or scan it by hand"
                done
            fi
        fi
    else
        log "incremental: files new or changed since $(date -r "$stamp" '+%F %R')"
        build_lists "$stamp" "${present[@]}"
        scan_lists || failed=1
    fi

    # Only record a complete scan if it finished and nothing was missing
    # (otherwise an unplugged drive's files would be skipped later).
    if (( failed == 0 && all_present )); then
        mv -f "$new_stamp" "$stamp"
        (( full )) && touch -r "$stamp" "$stamp.full"
    else
        rm -f "$new_stamp"
    fi
    (( failed == 0 )) && mark_done "$part"
    return "$failed"
}

# --- --resume-monitor: only restart monitoring (the EXIT trap does it) -------
[[ $MODE == resume ]] && exit 0

# --- --all: every part, now -------------------------------------------------
if (( ALL )); then
    rc=0; i=0
    for p in "${PARTS[@]}"; do
        i=$((i+1))
        log "part $i of ${#PARTS[@]}: $(pretty "$p")"
        scan_part "$p" || rc=1
    done
    log "finished all ${#PARTS[@]} part(s)"
    exit "$rc"
fi

# --- rotation ---------------------------------------------------------------
scanned=0
while :; do
    next="$(pick_next)"
    if [[ -z $next ]]; then
        log "all ${#PARTS[@]} parts scanned — cycle complete; next run starts a new cycle"
        : > "$DONE_FILE"
        break
    fi
    done_count=$(grep -c . "$DONE_FILE" || true)
    log "part $((done_count+1)) of ${#PARTS[@]}: $(pretty "$next")"
    scan_part "$next" || { log "stopping for tonight after a failure"; exit 1; }
    scanned=$((scanned+1))
    [[ ${ONE_ONLY:-0} == 1 ]] && break
    (( $(date +%s) >= deadline )) && { log "reached $DEADLINE; stopping for tonight"; break; }
done

log "scanned $scanned part(s) this run; $(grep -c . "$DONE_FILE" || true) of ${#PARTS[@]} done this cycle"
exit 0
