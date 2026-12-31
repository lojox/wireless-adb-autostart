#!/system/bin/sh
# service.sh - late_start entry and long-running state-driven guardian daemon

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR="."
case "$MODDIR" in
    /*) ;;
    *) MODDIR="$(pwd)/$MODDIR" ;;
esac

export PATH="/system/bin:/system/xbin:/sbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH"

for f in log config net adb_ctl; do
    if [ ! -r "$MODDIR/lib/$f.sh" ]; then
        exit 1
    fi
    . "$MODDIR/lib/$f.sh"
done

load_config
RUN_DIR="$WADB_DIR/run"
LOCK_DIR="$RUN_DIR/lock"
mkdir -p "$RUN_DIR" 2>/dev/null

STOPPING=0
SLEEP_PID=""

on_signal() {
    STOPPING=1
    if [ -n "$SLEEP_PID" ]; then
        kill "$SLEEP_PID" 2>/dev/null
    fi
}

cleanup() {
    # Only remove pid/lock files if they belong to this instance.
    cur_pid_file=$(cat "$RUN_DIR/daemon.pid" 2>/dev/null)
    [ "$cur_pid_file" = "$$" ] && rm -f "$RUN_DIR/daemon.pid" 2>/dev/null
    lock_pid_file=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ "$lock_pid_file" = "$$" ]; then
        rm -f "$LOCK_DIR/pid" 2>/dev/null
        rmdir "$LOCK_DIR" 2>/dev/null
    fi
}

trap 'on_signal' INT TERM
trap 'cleanup' EXIT

acquire_singleton() {
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid"
        return 0
    fi
    oldpid=""
    [ -f "$LOCK_DIR/pid" ] && oldpid=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    case "$oldpid" in
        ''|*[!0-9]*) ;;
        *)
            if [ -d "/proc/$oldpid" ] && [ -r "/proc/$oldpid/cmdline" ]; then
                cmdline=$(tr '\000' ' ' < "/proc/$oldpid/cmdline" 2>/dev/null)
                case "$cmdline" in
                    *service.sh*)
                        exit 0
                        ;;
                esac
            fi
            ;;
    esac
    # Stale lock left by killed process
    rm -f "$LOCK_DIR/pid" 2>/dev/null
    rmdir "$LOCK_DIR" 2>/dev/null
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        printf '%s\n' "$$" > "$LOCK_DIR/pid"
        return 0
    fi
    exit 0
}

acquire_singleton
printf '%s\n' "$$" > "$RUN_DIR/daemon.pid"

interruptible_sleep() {
    sleep "$1" &
    SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null
    SLEEP_PID=""
    [ "$STOPPING" -eq 1 ] && exit 0
    return 0
}

network_eligible() {
    CUR_WIFI_ON=$(settings get global wifi_on 2>/dev/null)
    CUR_TARGET_INFO=$(get_first_matching_iface_ip "$IFACE_REGEX")

    if [ "$CUR_WIFI_ON" = "0" ]; then
        CUR_REASON="Wi-Fi 总开关关闭(wifi_on=0)"
        return 1
    fi
    if [ -z "$CUR_TARGET_INFO" ]; then
        CUR_REASON="未找到匹配 $IFACE_REGEX 的已分配 IPv4 的网卡"
        return 1
    fi

    case "$SCOPE_MODE" in
        any_wifi)
            return 0
            ;;
        only_ssid)
            ssid=$(get_current_ssid)
            if [ -z "$ssid" ]; then
                CUR_REASON="仅白名单模式：读取当前 SSID 失败"
                return 1
            fi
            old_ifs="$IFS"
            IFS=','
            for item in $SSID_WHITELIST; do
                # trim surrounding spaces of item
                item_trim=${item#"${item%%[! ]*}"}
                item_trim=${item_trim%"${item_trim##*[! ]}"}
                if [ "$item_trim" = "$ssid" ]; then
                    IFS="$old_ifs"
                    return 0
                fi
            done
            IFS="$old_ifs"
            CUR_REASON="仅白名单模式：当前 SSID($ssid) 不在白名单"
            return 1
            ;;
        cidr)
            ipaddr=${CUR_TARGET_INFO#* }
            if ip_in_cidr "$ipaddr" "$ALLOW_CIDR"; then
                return 0
            fi
            CUR_REASON="网段限制模式：IP($ipaddr) 不在 $ALLOW_CIDR"
            return 1
            ;;
    esac
    return 0
}

log_i "守护进程启动 (pid $$, Android $(getprop ro.build.version.release) SDK $(getprop ro.build.version.sdk), SELinux $(getenforce 2>/dev/null))"

# Wait for boot completion (max 240s) so system services finish restoring settings.
boot_wait=0
while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ] && [ "$boot_wait" -lt 120 ]; do
    interruptible_sleep 2
    boot_wait=$((boot_wait + 1))
done

if [ "$BOOT_SETTLE_SEC" -gt 0 ]; then
    interruptible_sleep "$BOOT_SETTLE_SEC"
fi

load_config
log_i "进入守护循环：PORT=$PORT PROP_MODE=$PROP_MODE SCOPE_MODE=$SCOPE_MODE IFACE_REGEX=$IFACE_REGEX CHECK_INTERVAL=${CHECK_INTERVAL}s"

fail_count=0
LAST_SIG=""

while [ "$STOPPING" -eq 0 ]; do
    # Hot reload config each tick.
    load_config
    extra_sleep=0

    if [ "$ENABLED" != "1" ]; then
        if disable_tcp_adb "ENABLED=0"; then
            LAST_SIG="DISABLED"
        fi
    elif [ -f "$WADB_DIR/pause" ]; then
        if disable_tcp_adb "手动暂停"; then
            LAST_SIG="PAUSED"
        fi
    elif network_eligible; then
        if [ "$AUTO_RESTORE_KEYS" = "1" ]; then
            sync_adb_keys >/dev/null 2>&1 || true
        fi

        cur_port=$(getprop service.adb.tcp.port 2>/dev/null)
        if [ "$cur_port" = "$PORT" ] && is_port_listening "$PORT"; then
            adb_en=$(settings get global adb_enabled 2>/dev/null)
            if [ "$adb_en" = "1" ]; then
                # Healthy: zero intervention, never restart adbd.
                fail_count=0
                sig="OK:$CUR_TARGET_INFO"
                if [ "$LAST_SIG" != "$sig" ]; then
                    log_i "状态正常：$CUR_TARGET_INFO 已监听 $PORT"
                    LAST_SIG="$sig"
                fi
            else
                if enable_tcp_adb "adb_enabled 被系统改为非1 ($adb_en)"; then
                    fail_count=0
                    LAST_SIG="OK:$CUR_TARGET_INFO"
                else
                    fail_count=$((fail_count + 1))
                    LAST_SIG="FAIL:$fail_count"
                fi
            fi
        else
            # Backoff if a ROM keeps resetting our port quickly.
            if [ "$fail_count" -ge 3 ]; then
                extra_sleep=$(( (fail_count - 2) * 10 ))
                [ "$extra_sleep" -gt 50 ] && extra_sleep=50
            fi
            if enable_tcp_adb "端口未监听或属性不一致(当前=$cur_port)"; then
                fail_count=0
                LAST_SIG="OK:$CUR_TARGET_INFO"
            else
                fail_count=$((fail_count + 1))
                LAST_SIG="FAIL:$fail_count"
            fi
        fi
    else
        if [ "$CLOSE_ON_WIFI_OFF" = "1" ]; then
            disable_tcp_adb "$CUR_REASON"
        fi
        sig="IDLE:$CUR_REASON"
        if [ "$LAST_SIG" != "$sig" ]; then
            log_i "待机等待：$CUR_REASON"
            LAST_SIG="$sig"
        fi
    fi

    [ "$STOPPING" -eq 1 ] && break
    interruptible_sleep $((CHECK_INTERVAL + extra_sleep))
done

exit 0
