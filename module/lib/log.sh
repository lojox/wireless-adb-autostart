#!/system/bin/sh
# lib/log.sh - size-bounded logger, POSIX sh / Android mksh compatible

wadb_log_file() {
    printf '%s/wireless-adb.log' "${WADB_DIR:-/data/adb/wireless-adb}"
}

wadb_log() {
    local lvl="$1"
    shift
    local msg="$*"
    local dir logf maxb cur
    dir="${WADB_DIR:-/data/adb/wireless-adb}"
    logf=$(wadb_log_file)
    maxb="${LOG_MAX_BYTES:-524288}"
    case "$maxb" in
        ''|*[!0-9]*) maxb=524288 ;;
    esac

    [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null

    # Rotate when exceeding max size (keep one .old file).
    if [ -f "$logf" ]; then
        cur=$(wc -c < "$logf" 2>/dev/null)
        case "$cur" in
            ''|*[!0-9]*) cur=0 ;;
        esac
        if [ "$cur" -gt "$maxb" ]; then
            mv -f "$logf" "$logf.old" 2>/dev/null
        fi
    fi

    # Collapse newlines in message to keep one event per line.
    msg=$(printf '%s' "$msg" | tr '\n' ' ')
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$lvl" "$msg" >> "$logf" 2>/dev/null
}

log_i() { wadb_log "INFO" "$*"; }
log_w() { wadb_log "WARN" "$*"; }
log_e() { wadb_log "ERROR" "$*"; }
