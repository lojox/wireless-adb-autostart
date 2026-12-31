#!/system/bin/sh
# uninstall.sh - executed by root framework on module uninstall

MODDIR=${0%/*}
export PATH="/system/bin:/system/xbin:/sbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH"

WADB_DIR="/data/adb/wireless-adb"

# 1. Stop guardian daemon (verify cmdline before killing to avoid PID reuse accidents).
for pf in "$WADB_DIR/run/daemon.pid" "$WADB_DIR/run/lock/pid"; do
    [ -f "$pf" ] || continue
    p=$(cat "$pf" 2>/dev/null)
    case "$p" in
        ''|*[!0-9]*) continue ;;
    esac
    if [ -r "/proc/$p/cmdline" ]; then
        cmdline=$(tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null)
        case "$cmdline" in
            *service.sh*|*wireless_adb_autostart*)
                kill "$p" 2>/dev/null
                sleep 1
                ;;
        esac
    fi
done

# 2. Restore properties/settings modified by this module.
if [ -f "$WADB_DIR/state/used_persist" ]; then
    setprop persist.adb.tcp.port "" 2>/dev/null
fi

orig_tcp=""
[ -f "$WADB_DIR/state/orig_tcp_port" ] && orig_tcp=$(cat "$WADB_DIR/state/orig_tcp_port" 2>/dev/null | tr -d '\r\n')
case "$orig_tcp" in
    ''|-1|0) setprop service.adb.tcp.port "-1" 2>/dev/null ;;
    *[!0-9]*) setprop service.adb.tcp.port "-1" 2>/dev/null ;;
    *) setprop service.adb.tcp.port "$orig_tcp" 2>/dev/null ;;
esac

if [ "$(getprop init.svc.adbd 2>/dev/null)" = "running" ]; then
    setprop ctl.restart adbd 2>/dev/null || { stop adbd 2>/dev/null; sleep 1; start adbd 2>/dev/null; }
fi

orig_adb=""
[ -f "$WADB_DIR/state/orig_adb_enabled" ] && orig_adb=$(cat "$WADB_DIR/state/orig_adb_enabled" 2>/dev/null | tr -d '\r\n')
case "$orig_adb" in
    0|1) settings put global adb_enabled "$orig_adb" 2>/dev/null ;;
esac

# 3. Clean up our own state/config directory (keep system adb_keys untouched so USB ADB stays authorized).
rm -f "$WADB_DIR/pause" 2>/dev/null
rm -f "$WADB_DIR/adbkey.pub" 2>/dev/null
rm -f "$WADB_DIR/config.conf" "$WADB_DIR/config.conf.tmp" 2>/dev/null
rm -f "$WADB_DIR/wireless-adb.log" "$WADB_DIR/wireless-adb.log.old" 2>/dev/null
rm -f "$WADB_DIR/run/daemon.pid" "$WADB_DIR/run/lock/pid" 2>/dev/null
rmdir "$WADB_DIR/run/lock" 2>/dev/null
rm -f "$WADB_DIR/state/orig_adb_enabled" "$WADB_DIR/state/orig_tcp_port" "$WADB_DIR/state/used_persist" 2>/dev/null
rmdir "$WADB_DIR/run" "$WADB_DIR/state" "$WADB_DIR" 2>/dev/null

exit 0
