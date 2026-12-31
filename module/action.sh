#!/system/bin/sh
# action.sh - Action button entry for SukiSU / KernelSU / Magisk / APatch
# Usage:
#   (no args)        status summary + one immediate reconcile
#   status           status summary
#   on | resume      resume and apply immediately
#   off | pause      pause and close TCP listener immediately
#   restart          restart background guardian daemon without phone reboot
#   reload           force adbd reload onto configured TCP port now

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR="."
case "$MODDIR" in
    /*) ;;
    *) MODDIR="$(pwd)/$MODDIR" ;;
esac

export PATH="/system/bin:/system/xbin:/sbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH"

for f in log config net adb_ctl; do
    [ -r "$MODDIR/lib/$f.sh" ] && . "$MODDIR/lib/$f.sh"
done

load_config
ACTION="${1:-ui}"

is_daemon_running() {
    DAEMON_PID=""
    for pf in "$WADB_DIR/run/daemon.pid" "$WADB_DIR/run/lock/pid"; do
        [ -f "$pf" ] || continue
        p=$(cat "$pf" 2>/dev/null)
        case "$p" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ -d "/proc/$p" ] && [ -r "/proc/$p/cmdline" ]; then
            cmdline=$(tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null)
            case "$cmdline" in
                *service.sh*)
                    DAEMON_PID="$p"
                    return 0
                    ;;
            esac
        fi
    done
    return 1
}

stop_daemon() {
    if is_daemon_running; then
        kill "$DAEMON_PID" 2>/dev/null
        i=0
        while [ -d "/proc/$DAEMON_PID" ] && [ "$i" -lt 20 ]; do
            sleep 0.2
            i=$((i + 1))
        done
        if [ -d "/proc/$DAEMON_PID" ]; then
            kill -9 "$DAEMON_PID" 2>/dev/null
        fi
    fi
    rm -f "$WADB_DIR/run/daemon.pid" 2>/dev/null
    rm -f "$WADB_DIR/run/lock/pid" 2>/dev/null
    rmdir "$WADB_DIR/run/lock" 2>/dev/null
}

start_daemon_detached() {
    if command -v setsid >/dev/null 2>&1; then
        setsid sh "$MODDIR/service.sh" </dev/null >/dev/null 2>&1 &
    else
        nohup sh "$MODDIR/service.sh" </dev/null >/dev/null 2>&1 &
    fi
    sleep 1
}

reconcile_now() {
    load_config
    if [ "$ENABLED" != "1" ]; then
        disable_tcp_adb "Action 手动检查 (ENABLED=0)"
        return 0
    fi
    if [ -f "$WADB_DIR/pause" ]; then
        disable_tcp_adb "Action 手动检查 (暂停中)"
        return 0
    fi
    if [ "$AUTO_RESTORE_KEYS" = "1" ]; then
        sync_adb_keys >/dev/null 2>&1 || true
    fi
    if [ "$(getprop service.adb.tcp.port 2>/dev/null)" = "$PORT" ] && is_port_listening "$PORT"; then
        return 0
    fi
    enable_tcp_adb "Action 手动检查"
}

print_status() {
    load_config
    ver=$(grep '^version=' "$MODDIR/module.prop" 2>/dev/null | head -n 1 | cut -d= -f2-)

    echo "=============================="
    echo " Wireless ADB AutoStart 状态"
    echo " 版本: ${ver:-未知}   模块路径: $MODDIR"
    echo "=============================="

    if is_daemon_running; then
        echo "后台守护进程: 运行中 (PID $DAEMON_PID)"
    else
        echo "后台守护进程: 未运行 (点 restart 或重启手机启动)"
    fi

    pause_state="正常"
    [ -f "$WADB_DIR/pause" ] && pause_state="已暂停 (pause 文件存在)"
    echo "启用配置 ENABLED=$ENABLED | 当前状态: $pause_state"
    echo "目标端口 PORT=$PORT | 属性模式 PROP_MODE=$PROP_MODE | 网络范围 SCOPE_MODE=$SCOPE_MODE"
    echo "巡检间隔 ${CHECK_INTERVAL}s | 自动补回公钥 AUTO_RESTORE_KEYS=$AUTO_RESTORE_KEYS"

    echo "------------------------------"
    wifi_on=$(settings get global wifi_on 2>/dev/null)
    echo "Wi-Fi 开关 wifi_on=$wifi_on | SSID: $(get_current_ssid 2>/dev/null || echo 未连接/未知)"
    echo "匹配网卡 IPv4 ($IFACE_REGEX):"
    ips=$(get_matching_iface_ips "$IFACE_REGEX")
    if [ -n "$ips" ]; then
        printf '%s\n' "$ips" | while IFS=' ' read -r iface ipaddr; do
            echo "  - $iface: $ipaddr"
        done
    else
        echo "  (当前无匹配网卡分配到 IPv4 地址)"
    fi

    cur_prop=$(getprop service.adb.tcp.port 2>/dev/null)
    cur_persist=$(getprop persist.adb.tcp.port 2>/dev/null)
    adb_en=$(settings get global adb_enabled 2>/dev/null)
    if is_port_listening "$PORT"; then
        listen_txt="正在监听 (LISTEN)"
    else
        listen_txt="未监听"
    fi
    echo "端口 $PORT 状态: $listen_txt"
    echo "service.adb.tcp.port = '$cur_prop' | persist.adb.tcp.port = '$cur_persist'"
    echo "global.adb_enabled = '$adb_en'"

    echo "------------------------------"
    key_cnt=0
    [ -f /data/misc/adb/adb_keys ] && key_cnt=$(grep -c 'Q' /data/misc/adb/adb_keys 2>/dev/null)
    echo "adb_keys 已授权条目数: ${key_cnt:-0}"
    if [ -s "$WADB_DIR/adbkey.pub" ]; then
        pk=$(head -n 1 "$WADB_DIR/adbkey.pub" 2>/dev/null | tr -d '\r')
        if [ -n "$pk" ] && grep -Fq "$pk" /data/misc/adb/adb_keys 2>/dev/null; then
            echo "本模块附带的电脑公钥: 已写入信任列表"
        else
            echo "本模块附带的电脑公钥: 尚未写入（将在下次巡检写入）"
        fi
    else
        echo "本模块附带的电脑公钥: 未配置 ($WADB_DIR/adbkey.pub 不存在)"
    fi

    logf=$(wadb_log_file)
    if [ -f "$logf" ]; then
        echo "------------------------------"
        echo "最近 12 行日志 ($logf):"
        tail -n 12 "$logf" 2>/dev/null
    fi
    echo "------------------------------"
}

case "$ACTION" in
    on|resume)
        rm -f "$WADB_DIR/pause" 2>/dev/null
        set_config_kv ENABLED 1
        if ! is_daemon_running; then
            start_daemon_detached
        fi
        reconcile_now
        echo "已恢复无线 ADB 自动守护。"
        print_status
        ;;
    off|pause)
        touch "$WADB_DIR/pause"
        disable_tcp_adb "Action 手动暂停"
        echo "已暂停无线 ADB 并关闭 TCP 监听（守护进程保持待命）。"
        print_status
        ;;
    restart)
        stop_daemon
        start_daemon_detached
        reconcile_now
        echo "已重启后台守护进程。"
        print_status
        ;;
    reload)
        save_original_state
        settings put global adb_enabled 1 2>/dev/null
        setprop service.adb.tcp.port "$PORT" 2>/dev/null
        restart_adbd_via_init
        wait_port_listen "$PORT" 10 3 >/dev/null 2>&1
        echo "已强制重载 adbd 并尝试拉起端口 $PORT。"
        print_status
        ;;
    status)
        print_status
        ;;
    ui|*)
        reconcile_now
        print_status
        exit 0
        ;;
esac

exit 0
