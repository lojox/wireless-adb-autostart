#!/system/bin/sh
# probe-phone.sh - runs ON PHONE as root, self-contained.
# Tests fixed-port TCP ADB bring-up via standard runtime prop first, then persist prop fallback.
# Must be launched detached on phone because restarting adbd drops the current ADB shell session.
# Usage: sh probe-phone.sh <PORT> <OUT_FILE>

PORT="${1:-5555}"
OUT="${2:-/data/local/tmp/wadb_probe_result.txt}"
TMP="$OUT.tmp"

export PATH="/system/bin:/system/xbin:/sbin:/vendor/bin:$PATH"

ORIG_TCP=$(getprop service.adb.tcp.port 2>/dev/null)
ORIG_PERSIST=$(getprop persist.adb.tcp.port 2>/dev/null)
ORIG_ADB=$(settings get global adb_enabled 2>/dev/null)

is_listening() {
    local port="$1" hex line f
    hex=$(printf ':%04X' "$port" 2>/dev/null) || return 1
    for f in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$f" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in *local_address*) continue ;; esac
            set -- $line
            case "${2:-}" in
                *"$hex") [ "${4:-}" = "0A" ] && return 0 ;;
            esac
        done < "$f"
    done
    return 1
}

restart_adbd() {
    if ! setprop ctl.restart adbd 2>/dev/null; then
        stop adbd 2>/dev/null
        sleep 1
        start adbd 2>/dev/null
    fi
}

wait_listen() {
    local n="$1" i=0
    while [ "$i" -lt "$n" ]; do
        is_listening "$PORT" && return 0
        i=$((i + 1))
        sleep 0.5
    done
    is_listening "$PORT"
}

{
    echo "probe_version=1"
    echo "port=$PORT"
    echo "model=$(getprop ro.product.model)"
    echo "android_release=$(getprop ro.build.version.release)"
    echo "sdk=$(getprop ro.build.version.sdk)"
    echo "rom_incremental=$(getprop ro.build.version.incremental)"
    echo "opporom=$(getprop ro.build.version.opporom)"
    echo "coloros=$(getprop ro.coloros.version)"
    echo "build_type=$(getprop ro.build.type)"
    echo "selinux=$(getenforce 2>/dev/null)"
    echo "orig_tcp_port=$ORIG_TCP"
    echo "orig_persist_tcp_port=$ORIG_PERSIST"
    echo "orig_adb_enabled=$ORIG_ADB"
} > "$TMP"

# Ensure adb enabled
settings put global adb_enabled 1 2>/dev/null

# ---- Stage A: runtime property ----
setprop service.adb.tcp.port "$PORT" 2>/dev/null
rcA=$?
effA=$(getprop service.adb.tcp.port 2>/dev/null)
echo "A_setprop_rc=$rcA" >> "$TMP"
echo "A_prop_immediate=$effA" >> "$TMP"

if wait_listen 6; then
    echo "A_listen_without_restart=1" >> "$TMP"
else
    echo "A_listen_without_restart=0" >> "$TMP"
    restart_adbd
    i=0
    while [ "$i" -lt 10 ]; do
        is_listening "$PORT" && break
        i=$((i + 1))
        sleep 0.5
        if [ "$i" -eq 3 ]; then
            [ "$(getprop service.adb.tcp.port)" != "$PORT" ] && setprop service.adb.tcp.port "$PORT" 2>/dev/null
        fi
    done
    if is_listening "$PORT"; then echo "A_listen_after_restart=1" >> "$TMP"; else echo "A_listen_after_restart=0" >> "$TMP"; fi
fi

# Stability window: 12s
sleep 12
pA=$(getprop service.adb.tcp.port 2>/dev/null)
adbA=$(settings get global adb_enabled 2>/dev/null)
echo "A_prop_after_12s=$pA" >> "$TMP"
echo "A_adb_enabled_after_12s=$adbA" >> "$TMP"
if is_listening "$PORT"; then echo "A_listen_after_12s=1" >> "$TMP"; else echo "A_listen_after_12s=0" >> "$TMP"; fi

if is_listening "$PORT" && [ "$pA" = "$PORT" ]; then
    echo "probe_ok=1" >> "$TMP"
    echo "prop_mode=runtime" >> "$TMP"
    echo "leave_listening=1" >> "$TMP"
    # Ensure we did not leave any persist prop dirty from prior experiments.
    setprop persist.adb.tcp.port "$ORIG_PERSIST" 2>/dev/null
    mv -f "$TMP" "$OUT"
    exit 0
fi

# ---- Stage B: persist property fallback (only when Stage A did not hold) ----
setprop service.adb.tcp.port "" 2>/dev/null
setprop persist.adb.tcp.port "$PORT" 2>/dev/null
echo "B_persist_prop_immediate=$(getprop persist.adb.tcp.port 2>/dev/null)" >> "$TMP"
restart_adbd

i=0
while [ "$i" -lt 10 ]; do
    is_listening "$PORT" && break
    i=$((i + 1))
    sleep 0.5
    [ -z "$(getprop service.adb.tcp.port)" ] || setprop service.adb.tcp.port "" 2>/dev/null
done
if is_listening "$PORT"; then echo "B_listen_after_restart=1" >> "$TMP"; else echo "B_listen_after_restart=0" >> "$TMP"; fi
sleep 12
echo "B_listen_after_12s=$(is_listening "$PORT" && echo 1 || echo 0)" >> "$TMP"
echo "B_prop_service_after_12s=$(getprop service.adb.tcp.port 2>/dev/null)" >> "$TMP"
echo "B_prop_persist_after_12s=$(getprop persist.adb.tcp.port 2>/dev/null)" >> "$TMP"

if is_listening "$PORT"; then
    echo "probe_ok=1" >> "$TMP"
    echo "prop_mode=auto_persist" >> "$TMP"
    echo "leave_listening=1" >> "$TMP"
    mv -f "$TMP" "$OUT"
    exit 0
fi

# Both failed: restore original state cleanly
echo "probe_ok=0" >> "$TMP"
echo "prop_mode=runtime" >> "$TMP"
echo "leave_listening=0" >> "$TMP"
mv -f "$TMP" "$OUT"

setprop persist.adb.tcp.port "$ORIG_PERSIST" 2>/dev/null
setprop service.adb.tcp.port "$ORIG_TCP" 2>/dev/null
case "$ORIG_ADB" in 0|1) settings put global adb_enabled "$ORIG_ADB" 2>/dev/null ;; esac
restart_adbd
exit 1
