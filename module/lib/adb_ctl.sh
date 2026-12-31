#!/system/bin/sh
# lib/adb_ctl.sh - adb keys sync, property/settings control, init-managed adbd restart

STATE_DIR="${WADB_DIR:-/data/adb/wireless-adb}/state"

save_original_state() {
    mkdir -p "$WADB_DIR/state" 2>/dev/null
    if [ ! -f "$WADB_DIR/state/orig_adb_enabled" ]; then
        settings get global adb_enabled 2>/dev/null > "$WADB_DIR/state/orig_adb_enabled"
    fi
    if [ ! -f "$WADB_DIR/state/orig_tcp_port" ]; then
        getprop service.adb.tcp.port 2>/dev/null > "$WADB_DIR/state/orig_tcp_port"
    fi
}

# Ensure PC public key is present in adbd's authorized key file.
# Returns 0 on success/present, 1 if no pubkey configured or write failed.
sync_adb_keys() {
    local key_src="$WADB_DIR/adbkey.pub" key_dst="${WADB_ADB_KEYS_FILE:-/data/misc/adb/adb_keys}"
    local pubkey dir_created=0 file_created=0
    KEY_JUST_ADDED=0
    [ -f "$key_src" ] && [ -r "$key_src" ] || return 1

    pubkey=$(head -n 1 "$key_src" 2>/dev/null | tr -d '\r')
    pubkey=${pubkey#"${pubkey%%[! ]*}"}
    if [ ${#pubkey} -lt 64 ]; then
        log_w "adbkey.pub 内容无效（长度异常），跳过公钥写入"
        return 1
    fi

    if [ -f "$key_dst" ] && grep -Fq "$pubkey" "$key_dst" 2>/dev/null; then
        return 0
    fi

    if [ ! -d /data/misc/adb ]; then
        mkdir -p /data/misc/adb 2>/dev/null && dir_created=1
    fi
    [ -f "$key_dst" ] || file_created=1

    # Leading newline prevents concatenation if previous last line had no trailing newline;
    # adbd skips blank lines safely.
    if ! printf '\n%s\n' "$pubkey" >> "$key_dst" 2>/dev/null; then
        log_e "无法写入 $key_dst（权限或文件系统错误）"
        return 1
    fi

    if [ "$file_created" -eq 1 ]; then
        chown shell:shell "$key_dst" 2>/dev/null || chown 2000:2000 "$key_dst" 2>/dev/null
        chmod 0640 "$key_dst" 2>/dev/null || chmod 0644 "$key_dst" 2>/dev/null
    else
        # Ensure adbd (shell uid) can still read after root append (umask safety).
        chmod 0640 "$key_dst" 2>/dev/null || chmod 0644 "$key_dst" 2>/dev/null
    fi
    if [ "$dir_created" -eq 1 ]; then
        chmod 0755 /data/misc/adb 2>/dev/null
    fi
    if command -v restorecon >/dev/null 2>&1; then
        restorecon "$key_dst" >/dev/null 2>&1 || true
        [ "$dir_created" -eq 1 ] && restorecon /data/misc/adb >/dev/null 2>&1
    fi

    KEY_JUST_ADDED=1
    log_i "已补写电脑 ADB 公钥到 adb_keys（防止撤销授权/弹窗失联）"
    return 0
}

apply_extra_props() {
    local kv k v cur
    [ -n "$EXTRA_SETPROP" ] || return 0
    for kv in $EXTRA_SETPROP; do
        k=${kv%%=*}
        v=${kv#*=}
        [ -n "$k" ] && [ "$k" != "$kv" ] || continue
        cur=$(getprop "$k" 2>/dev/null)
        if [ "$cur" != "$v" ]; then
            setprop "$k" "$v" 2>/dev/null || log_w "额外属性 $k 设置失败"
        fi
    done
}

restart_adbd_via_init() {
    # Always restart through init so adbd runs in native u:r:adbd:s0 SELinux domain.
    if setprop ctl.restart adbd 2>/dev/null; then
        return 0
    fi
    stop adbd 2>/dev/null
    sleep 1
    start adbd 2>/dev/null
}

wait_port_listen() {
    # $1 = port, $2 = max iterations (each 0.5s), $3 = reassert prop after iter N (0=never)
    local port="$1" iters="$2" reassert_after="${3:-0}" i
    i=0
    while [ "$i" -lt "$iters" ]; do
        if is_port_listening "$port"; then
            return 0
        fi
        i=$((i + 1))
        sleep 0.5
        if [ "$reassert_after" -gt 0 ] && [ "$i" -eq "$reassert_after" ]; then
            cur_p=$(getprop service.adb.tcp.port 2>/dev/null)
            if [ "$cur_p" != "$port" ]; then
                setprop service.adb.tcp.port "$port" 2>/dev/null
            fi
        fi
    done
    is_port_listening "$port"
}

enable_tcp_adb() {
    local reason="${1:-自动巡检}" cur_port cur_p adb_en ok
    save_original_state

    adb_en=$(settings get global adb_enabled 2>/dev/null)
    if [ "$adb_en" != "1" ]; then
        settings put global adb_enabled 1 2>/dev/null || log_w "settings put global adb_enabled 1 返回失败"
    fi

    apply_extra_props

    if [ "$PROP_MODE" = "auto_persist" ]; then
        cur_p=$(getprop persist.adb.tcp.port 2>/dev/null)
        if [ "$cur_p" != "$PORT" ]; then
            setprop persist.adb.tcp.port "$PORT" 2>/dev/null
        fi
        touch "$WADB_DIR/state/used_persist" 2>/dev/null
    fi

    cur_port=$(getprop service.adb.tcp.port 2>/dev/null)
    if [ "$cur_port" != "$PORT" ]; then
        if ! setprop service.adb.tcp.port "$PORT" 2>/dev/null; then
            log_w "setprop service.adb.tcp.port 返回失败（可能被 SELinux 拦截），尝试继续重启 adbd"
        fi
    fi

    # Some ROMs have an init trigger on service.adb.tcp.port that restarts adbd automatically.
    if wait_port_listen "$PORT" 4 0; then
        ok=1
    else
        restart_adbd_via_init
        if wait_port_listen "$PORT" 10 3; then
            ok=1
        else
            ok=0
        fi
    fi

    if [ "$ok" = "1" ]; then
        log_i "TCP ADB 已就绪：端口 $PORT 正在监听（触发原因：$reason）"
        return 0
    fi

    log_w "拉起 TCP ADB 未确认监听：目标端口=$PORT 当前属性=$(getprop service.adb.tcp.port 2>/dev/null) PROP_MODE=$PROP_MODE SELinux=$(getenforce 2>/dev/null)"
    return 1
}

disable_tcp_adb() {
    local reason="${1:-条件不满足}" cur_port listening
    cur_port=$(getprop service.adb.tcp.port 2>/dev/null)
    listening=0
    is_port_listening "$PORT" && listening=1

    # Nothing managed/open -> do not touch adbd at all.
    if [ "$listening" -eq 0 ] && [ "$cur_port" != "$PORT" ] && [ ! -f "$WADB_DIR/state/used_persist" ]; then
        return 0
    fi

    if [ -f "$WADB_DIR/state/used_persist" ]; then
        setprop persist.adb.tcp.port "" 2>/dev/null
        rm -f "$WADB_DIR/state/used_persist" 2>/dev/null
    fi

    # -1 is non-empty, which prevents adbd from falling back to persist.adb.tcp.port.
    setprop service.adb.tcp.port "-1" 2>/dev/null

    if [ "$listening" -eq 1 ] || [ "$(getprop init.svc.adbd 2>/dev/null)" = "running" ]; then
        restart_adbd_via_init
    fi
    log_i "已收起 TCP ADB 监听（触发原因：$reason）"
    return 0
}
