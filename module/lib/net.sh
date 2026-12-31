#!/system/bin/sh
# lib/net.sh - interface IPv4 discovery, CIDR match, /proc/net/tcp LISTEN check

# Output "iface cidr" pairs for all IPv4 addresses (handles both multi-line and -o single-line formats).
get_iface_ipv4_cidrs() {
    ip -4 addr show 2>/dev/null | {
        iface=""
        while IFS= read -r line || [ -n "$line" ]; do
            [ -n "$line" ] || continue
            trimmed=${line#"${line%%[! 	]*}"}
            case "$trimmed" in
                [0-9]*:*)
                    # Drop leading "<index>:" then read next token "<iface>:" or "<iface>@..."
                    rest=${trimmed#*:}
                    rest=${rest#"${rest%%[! 	]*}"}
                    tok=${rest%% *}
                    iface=${tok%:}
                    iface=${iface%%@*}
                    ;;
            esac
            case "$line" in
                *inet\ *)
                    if [ -n "$iface" ]; then
                        rest=${line#*inet }
                        addr=${rest%% *}
                        [ -n "$addr" ] && printf '%s %s\n' "$iface" "$addr"
                    fi
                    ;;
            esac
        done
    }
}

iface_matches_regex() {
    local iface="$1" re="$2"
    [ -n "$re" ] || return 0
    printf '%s\n' "$iface" | grep -E "$re" >/dev/null 2>&1
}

# Output "iface ip" for every interface matching IFACE_REGEX.
get_matching_iface_ips() {
    local re="$1"
    get_iface_ipv4_cidrs | {
        while IFS=' ' read -r iface cidr || [ -n "$iface" ]; do
            [ -n "$iface" ] || continue
            if iface_matches_regex "$iface" "$re"; then
                ipaddr=${cidr%/*}
                printf '%s %s\n' "$iface" "$ipaddr"
            fi
        done
    }
}

get_first_matching_iface_ip() {
    local re="$1"
    get_matching_iface_ips "$re" | {
        IFS= read -r first || first=""
        printf '%s' "$first"
    }
}

# Check TCP port LISTEN (state 0A) in kernel tables /proc/net/tcp and /proc/net/tcp6.
is_port_listening() {
    local port="$1" hex line f
    hex=$(printf ':%04X' "$port" 2>/dev/null) || return 1
    for f in "${WADB_PROC_NET:-/proc/net}/tcp" "${WADB_PROC_NET:-/proc/net}/tcp6"; do
        [ -r "$f" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in
                *local_address*) continue ;;
            esac
            set -- $line
            # $2 = local_address (hexip:hexport), $4 = state
            case "${2:-}" in
                *"$hex")
                    if [ "${4:-}" = "0A" ]; then
                        return 0
                    fi
                    ;;
            esac
        done < "$f"
    done
    return 1
}

ip_to_uint32() {
    local ip="$1" a b c d rest
    case "$ip" in
        *.*.*.*) ;;
        *) return 1 ;;
    esac
    a=${ip%%.*}; rest=${ip#*.}
    b=${rest%%.*}; rest=${rest#*.}
    c=${rest%%.*}; d=${rest#*.}
    case "$d" in *.*) return 1 ;; esac
    for part in "$a" "$b" "$c" "$d"; do
        is_uint "$part" || return 1
        [ "$part" -le 255 ] || return 1
    done
    printf '%s' "$((a * 16777216 + b * 65536 + c * 256 + d))"
}

# Return 0 if IPv4 string belongs to CIDR like 192.168.137.0/24.
ip_in_cidr() {
    local ip="$1" cidr="$2" net bits ipn netn mask
    case "$cidr" in
        */*) ;;
        *) return 1 ;;
    esac
    net=${cidr%/*}
    bits=${cidr#*/}
    is_uint "$bits" || return 1
    [ "$bits" -le 32 ] || return 1
    ipn=$(ip_to_uint32 "$ip") || return 1
    netn=$(ip_to_uint32 "$net") || return 1
    if [ "$bits" -eq 0 ]; then
        mask=0
    else
        mask=$(( (4294967295 << (32 - bits)) & 4294967295 ))
    fi
    [ $((ipn & mask)) -eq $((netn & mask)) ]
}

# Best-effort current Wi-Fi SSID (only used in status / only_ssid scope, not per fast tick).
get_current_ssid() {
    local line s
    line=$(dumpsys wifi 2>/dev/null | grep -m 1 'SSID:' 2>/dev/null)
    [ -n "$line" ] || return 1
    s=${line#*SSID:}
    s=${s#"${s%%[! ]*}"}
    case "$s" in
        \"*\")
            s=${s#\"}
            s=${s%%\"*}
            ;;
        *)
            s=${s%%,*}
            s=${s%%,*}
            ;;
    esac
    [ -n "$s" ] && [ "$s" != "<unknown ssid>" ] || return 1
    printf '%s' "$s"
}
