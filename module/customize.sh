#!/system/bin/sh
# Magisk / KernelSU / SukiSU / APatch module installer entry (sourced by installer)
# shellcheck disable=SC2034
SKIPMOUNT=true
# shellcheck disable=SC2034
SKIPUNZIP=0
# shellcheck disable=SC2034
PROPFILE=false
# shellcheck disable=SC2034
POSTFSDATA=false
# shellcheck disable=SC2034
LATESTARTSERVICE=true

WADB_EXT_DIR="/data/adb/wireless-adb"

print_msg() {
    if command -v ui_print >/dev/null 2>&1; then
        ui_print "$1"
    else
        echo "$1"
    fi
}

abort_install() {
    if command -v abort >/dev/null 2>&1; then
        abort "$1"
    else
        echo "ERROR: $1"
        exit 1
    fi
}

# Stop any running daemon from a previous installation so hot updates are clean.
stop_old_daemon() {
    local pidfile="$WADB_EXT_DIR/run/daemon.pid"
    local oldpid cmdline
    if [ -f "$pidfile" ]; then
        oldpid=$(cat "$pidfile" 2>/dev/null)
        case "$oldpid" in
            ''|*[!0-9]*) ;;
            *)
                if [ -r "/proc/$oldpid/cmdline" ]; then
                    cmdline=$(tr '\000' ' ' < "/proc/$oldpid/cmdline" 2>/dev/null)
                    case "$cmdline" in
                        *wireless_adb_autostart*|*service.sh*)
                            kill "$oldpid" 2>/dev/null
                            sleep 1
                            ;;
                    esac
                fi
                ;;
        esac
    fi
    rm -f "$WADB_EXT_DIR/run/daemon.pid" 2>/dev/null
    rm -f "$WADB_EXT_DIR/run/lock/pid" 2>/dev/null
    rmdir "$WADB_EXT_DIR/run/lock" 2>/dev/null
}

print_msg "- Wireless ADB AutoStart 安装中"
print_msg "- Android $(getprop ro.build.version.release) (SDK $(getprop ro.build.version.sdk)), 设备: $(getprop ro.product.model)"

if [ -n "${KSU:-}" ] || [ -d /data/adb/ksu ]; then
    print_msg "- 检测到 KernelSU 系环境（SukiSU / KernelSU）"
elif [ -n "${MAGISK_VER:-}" ]; then
    print_msg "- 检测到 Magisk 环境: $MAGISK_VER"
fi

mkdir -p "$WADB_EXT_DIR/state" "$WADB_EXT_DIR/run"
chmod 0700 "$WADB_EXT_DIR"
chmod 0700 "$WADB_EXT_DIR/state" "$WADB_EXT_DIR/run" 2>/dev/null

stop_old_daemon

# Bundled config.conf (if deploy script injected one): only apply when user has no config yet.
if [ -f "$MODPATH/config.conf" ]; then
    if [ ! -f "$WADB_EXT_DIR/config.conf" ]; then
        cp -f "$MODPATH/config.conf" "$WADB_EXT_DIR/config.conf"
        print_msg "- 已写入初始配置文件 config.conf"
    else
        print_msg "- 检测到已有外部配置，保留原 config.conf（升级不覆盖）"
    fi
    rm -f "$MODPATH/config.conf"
elif [ ! -f "$WADB_EXT_DIR/config.conf" ]; then
    cat > "$WADB_EXT_DIR/config.conf" <<'EOF'
ENABLED=1
PORT=5555
IFACE_REGEX='^wlan[0-9]+$'
SCOPE_MODE='any_wifi'
SSID_WHITELIST=''
ALLOW_CIDR=''
PROP_MODE='runtime'
CHECK_INTERVAL=10
BOOT_SETTLE_SEC=15
AUTO_RESTORE_KEYS=1
CLOSE_ON_WIFI_OFF=1
EXTRA_SETPROP=''
LOG_MAX_BYTES=524288
EOF
    print_msg "- 已生成默认配置文件 /data/adb/wireless-adb/config.conf"
fi
chmod 0600 "$WADB_EXT_DIR/config.conf" 2>/dev/null

# Bundled adbkey.pub (from PC): always refresh so re-deploy updates trusted PC key.
if [ -f "$MODPATH/adbkey.pub" ]; then
    cp -f "$MODPATH/adbkey.pub" "$WADB_EXT_DIR/adbkey.pub"
    chmod 0600 "$WADB_EXT_DIR/adbkey.pub"
    rm -f "$MODPATH/adbkey.pub"
    print_msg "- 已导入电脑 ADB 公钥（开机自动免授权信任）"
elif [ -s "$WADB_EXT_DIR/adbkey.pub" ]; then
    print_msg "- 检测到外部目录已配置电脑公钥 adbkey.pub（开机自动补回信任）"
else
    print_msg "- 未附带 adbkey.pub，如需免弹窗可将电脑公钥放到 $WADB_EXT_DIR/adbkey.pub"
fi

# Permissions: executable shell scripts, readable libs, non-system overlay untouched.
if command -v set_perm >/dev/null 2>&1; then
    set_perm "$MODPATH" 0 0 0755
    for f in "$MODPATH"/*.sh; do
        [ -f "$f" ] && set_perm "$f" 0 0 0755
    done
    if [ -d "$MODPATH/lib" ]; then
        set_perm "$MODPATH/lib" 0 0 0755
        for f in "$MODPATH/lib"/*.sh; do
            [ -f "$f" ] && set_perm "$f" 0 0 0755
        done
    fi
    set_perm "$MODPATH/module.prop" 0 0 0644
else
    chmod 0755 "$MODPATH" 2>/dev/null
    chmod 0755 "$MODPATH"/*.sh "$MODPATH/lib" "$MODPATH/lib"/*.sh 2>/dev/null
    chmod 0644 "$MODPATH/module.prop" 2>/dev/null
fi

print_msg "- 安装完成。重启手机后自动生效。"
print_msg "- 立即生效：在模块页点“执行(Action)”按钮，或重启手机。"
print_msg "- 配置文件：/data/adb/wireless-adb/config.conf"
