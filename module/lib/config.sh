#!/system/bin/sh
# lib/config.sh - defaults, hot-reload config and validation

WADB_DIR="${WADB_DIR:-/data/adb/wireless-adb}"
CONF_FILE="$WADB_DIR/config.conf"

set_default_config() {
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
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

validate_config() {
    is_uint "$PORT" || PORT=5555
    if [ "$PORT" -lt 1024 ] || [ "$PORT" -gt 65535 ]; then
        PORT=5555
    fi

    is_uint "$CHECK_INTERVAL" || CHECK_INTERVAL=10
    if [ "$CHECK_INTERVAL" -lt 3 ]; then
        CHECK_INTERVAL=10
    fi

    is_uint "$BOOT_SETTLE_SEC" || BOOT_SETTLE_SEC=15

    is_uint "$LOG_MAX_BYTES" || LOG_MAX_BYTES=524288
    if [ "$LOG_MAX_BYTES" -lt 65536 ]; then
        LOG_MAX_BYTES=524288
    fi

    case "$ENABLED" in 0|1) ;; *) ENABLED=1 ;; esac
    case "$AUTO_RESTORE_KEYS" in 0|1) ;; *) AUTO_RESTORE_KEYS=1 ;; esac
    case "$CLOSE_ON_WIFI_OFF" in 0|1) ;; *) CLOSE_ON_WIFI_OFF=1 ;; esac

    case "$PROP_MODE" in
        runtime|auto_persist) ;;
        *) PROP_MODE='runtime' ;;
    esac

    case "$SCOPE_MODE" in
        any_wifi|only_ssid|cidr) ;;
        *) SCOPE_MODE='any_wifi' ;;
    esac

    [ -n "$IFACE_REGEX" ] || IFACE_REGEX='^wlan[0-9]+$'
}

load_config() {
    set_default_config
    if [ -f "$CONF_FILE" ] && [ -r "$CONF_FILE" ]; then
        # Config is root-only (0600) and under /data/adb.
        . "$CONF_FILE" 2>/dev/null || true
    fi
    validate_config
}

# Update or append KEY=VALUE in config.conf atomically (pure shell, no sed dependency).
set_config_kv() {
    local k="$1" v="$2" f="$WADB_DIR/config.conf" t="$WADB_DIR/config.conf.tmp" line found=0
    mkdir -p "$WADB_DIR" 2>/dev/null
    : > "$t" || return 1
    if [ -f "$f" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                "$k="*)
                    printf '%s=%s\n' "$k" "$v" >> "$t"
                    found=1
                    ;;
                *)
                    printf '%s\n' "$line" >> "$t"
                    ;;
            esac
        done < "$f"
    fi
    if [ "$found" -eq 0 ]; then
        printf '%s=%s\n' "$k" "$v" >> "$t"
    fi
    chmod 0600 "$t" 2>/dev/null
    mv -f "$t" "$f"
}
