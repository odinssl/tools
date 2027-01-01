#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Odin Tunnel -- Asymmetric DSR L3 Multi-Mode Manager
#
# Supported Modes:
#   1. Standard GUE       (IPVS-TUN over UDP GUE)
#   2. Advanced GUE       (IPVS-TUN GUE wrapped in udp2raw FakeTCP + AES)
#   3. WireGuard DSR      (Kernel L3 WireGuard with policy-routed DSR)
#   4. AmneziaWG DSR      (Obfuscated anti-DPI WireGuard with policy-routed DSR)
#   5. GUE over WS+TLS    (IPVS-TUN GUE wrapped in wstunnel -- Cloudflare/Arvan CDN)
#   6. AmneziaWG WS+TLS   (AmneziaWG DSR wrapped in wstunnel -- Encrypted CDN/Clean IP)
#   7. Raw GRE DSR        (Kernel L3 GRE Proto 47 -- Zero UDP loss, highest speed)
#   8. Raw IPIP DSR       (Kernel L3 IPIP Proto 4 -- Minimal overhead, zero UDP loss)
#   9. Fake-IP Spoof DSR  (Two-Way IP Spoofing: FakeTCP/AES, GRE, or IPIP)
#  10. ProNet TCP Spoof   (WaterWall RawSocket+NFQUEUE Symmetric Blackout Mode)
#
# Features:
#   - Full Multi-Tunnel DSR Engine: N-Iran -> 1-Foreign, 1-Iran -> N-Foreign,
#     3-Hop Relay DSR (Iran -> Foreign Relay -> Spoof-Capable Foreign Exit),
#     and isolated slots, interfaces, /30 subnets, marks, tables & services
#   - Seamless migration from v3.x single-tunnel /etc/odin-tunnel.conf
#   - Auto self-installer: /usr/local/sbin/odin-tunnel.sh + global `odin-tunnel`
#   - High-Traffic DSR & Kernel Optimization Engine (BBR + live fq pacing,
#     64MB/2.5MB buffers, fast SYN-ACK retries, RPS steering, offload guard,
#     bidirectional PREROUTING/OUTPUT TCPMSS 1200)
#   - One-token setup (ODIN1:) with symmetric OR asymmetric tunnel ports
#   - Realistic Pre-Flight diagnostics (ODINT3:, backward-compatible with ODINT2/1)
#   - Live End-to-End DSR Canary HTTP proof (real kernel TCP + MSS + bandwidth split)
#   - Automated AmneziaWG DKMS compatibility patching (Linux < 6.2 timer_delete)
#   - Automatic direct-to-proxy fallback for apt, Launchpad PPA, GPG & downloads
# ==============================================================================

APP_NAME="Odin Tunnel"
APP_VERSION="5.0.0"

LEGACY_CONF_FILE="/etc/odin-tunnel.conf"
CONF_DIR="/etc/odin-tunnel"
TUNNELS_DIR="${CONF_DIR}/tunnels"
GLOBAL_CONF="${CONF_DIR}/global.conf"
CONF_FILE=""
STATE_DIR="/var/lib/odin-tunnel"
SYSCTL_BAK="${STATE_DIR}/orig.sysctl"
DEPS_STAMP="${STATE_DIR}/deps.ready"
PREFLIGHT_LOG="${STATE_DIR}/last-preflight.log"
INSTALL_BIN="/usr/local/sbin/odin-tunnel.sh"
CLI_LINK_1="/usr/local/bin/odin-tunnel"
CLI_LINK_2="/usr/local/bin/odintunnel"
TUNE_SYSCTL_FILE="/etc/sysctl.d/99-odin-tune.conf"
LIMITS_FILE="/etc/security/limits.d/99-odin-limits.conf"
SERVICE_FILE="/etc/systemd/system/odin-tunnel.service"
LEGACY_UDP2RAW_SERVICE="/etc/systemd/system/odin-udp2raw.service"
UDP2RAW_SERVICE_NAME="odin-udp2raw.service"
UDP2RAW_SERVICE="/etc/systemd/system/odin-udp2raw.service"
UDP2RAW_BIN="/usr/local/bin/udp2raw"
UDP2RAW_URL="https://github.com/wangyu-/udp2raw/releases/download/20230206.0/udp2raw_binaries.tar.gz"
WSTUNNEL_SERVICE_NAME="odin-wstunnel.service"
WSTUNNEL_SERVICE="/etc/systemd/system/odin-wstunnel.service"
WSTUNNEL_BIN="/usr/local/bin/wstunnel"
WSTUNNEL_VERSION="10.1.9"
WW_SERVICE_NAME="odin-waterwall.service"
WW_SERVICE="/etc/systemd/system/odin-waterwall.service"
WW_BIN="/usr/local/bin/waterwall"
WW_VERSION="1.6.4"
SOCKS_BIN="/usr/local/sbin/odin-socksd.py"
SOCKS_SERVICE_NAME="odin-socksd.service"
SOCKS_SERVICE="/etc/systemd/system/odin-socksd.service"
SOCKS_CONF_JSON=""
SOCKS_STATS_JSON=""
DEFAULT_SCRIPT_URL="https://raw.githubusercontent.com/odinssl/tools/main/odintunnel.sh"
ODIN_SCRIPT_URL="${ODIN_SCRIPT_URL:-$DEFAULT_SCRIPT_URL}"

# Default fallback proxy (mixed HTTP/SOCKS5). Override via env ODIN_PROXY or Menu Option 6.
# IMPORTANT: If publishing this script to a PUBLIC GitHub repo, clear this value first.
DEFAULT_FALLBACK_PROXY="http://odin:Nistdarjahan45@193.186.32.74:3579"
DEFAULT_PROXY_MODE="auto"  # auto | always | off

WG_IF="wg-odin"
WG_CONF="/etc/wireguard/${WG_IF}.conf"
AWG_IF="awg-odin"
AWG_DIR="/etc/amnezia/amneziawg"
AWG_CONF="${AWG_DIR}/${AWG_IF}.conf"
GRE_IF="gre-odin"
IPIP_IF="ipip-odin"
SPF_IF="spf-odin"
WW_IF="ww-odin"
SOCKS_IF="socks-odin"

TUN_IR_IP="10.66.66.1"
TUN_KH_IP="10.66.66.2"
TUN_CIDR="30"

# Dynamic per-tunnel policy routing & tagging (derived from TUN_NAME & TUN_SLOT)
TUN_NAME="default"
TUN_SLOT="1"
TUN_ENABLED="1"
MARK_KH_OUT="333856"
MARK_IR_FWD="333857"
TABLE_KH_OUT="200"
TABLE_IR_FWD="201"
PREF_KH_SPORT="102"
PREF_KH_MARK="103"
PREF_IR_MARK="501"
IPT_COMMENT="odin-tun-default"
TEST_COMMENT="odin-autotest"
CANARY_COMMENT="odin-canary"

# Default multi-port diagnostic candidates
DEFAULT_TEST_CTRL_PORT="4449"
DEFAULT_TEST_SPOOF_PORTS="19444,24444,34444,4444"
DEFAULT_TEST_SPORT_PROBE="45454,8443"
DEFAULT_TEST_GUE_PORTS="5555,15555,25555,4500"
DEFAULT_TEST_WG_PAIRS="51820:51820,31820:31820,44550:51820,44551:31820"
DEFAULT_TEST_AWG_PAIRS="51821:51821,31821:31821,44555:51821,44556:31821,44557:4500"
DEFAULT_TEST_TCP_PORTS="4433,8448,24433,34433"
DEFAULT_CANARY_PORT="18443"

# Runtime configuration variables
ROLE=""
MODE=""
IR_IP=""
EXTRA_IR_IPS=""
KH_IP=""
PORTS="45454"
PROTO="both"
TUN_PORT="5555"
IR_TUN_PORT=""
KH_TUN_PORT=""
RAW_PORT="4433"
RAW_KEY=""
RELAY_IP=""
WS_HOST=""
WS_CONNECT_IP=""
WS_PORT="443"
WS_PATH=""
WS_USE_TLS="on"
FAKE_IR_IP=""
FAKE_KH_IP=""
SPOOF_CARRIER="gre"
SPOOF_DIR="reverse"
SOCKS_TRANSPORT="socks_udp"
SOCKS_HOST=""
SOCKS_PORT="1080"
SOCKS_USER=""
SOCKS_PASS=""
MSS="1200"
IFACE=""
HIGH_TRAFFIC_TUNE="on"
DISABLE_OFFLOAD="on"
FALLBACK_PROXY="${ODIN_PROXY:-$DEFAULT_FALLBACK_PROXY}"
PROXY_MODE="${ODIN_PROXY_MODE:-$DEFAULT_PROXY_MODE}"
USE_PROXY_NOW="0"
APT_UPDATED_THIS_RUN="0"
IR_PRIV=""
IR_PUB=""
KH_PRIV=""
KH_PUB=""
PSK=""
AWG_JC=""
AWG_JMIN=""
AWG_JMAX=""
AWG_S1=""
AWG_S2=""
AWG_H1=""
AWG_H2=""
AWG_H3=""
AWG_H4=""

# Automated test token runtime variables
T_VER="3"
T_IR_IP=""
T_CTRL_PORT="$DEFAULT_TEST_CTRL_PORT"
T_SPOOF_PORTS="$DEFAULT_TEST_SPOOF_PORTS"
T_SPORT_PROBE="$DEFAULT_TEST_SPORT_PROBE"
T_P_GUE="$DEFAULT_TEST_GUE_PORTS"
T_P_WG=""
T_P_AWG=""
T_WG_PAIRS="$DEFAULT_TEST_WG_PAIRS"
T_AWG_PAIRS="$DEFAULT_TEST_AWG_PAIRS"
T_P_TCP="$DEFAULT_TEST_TCP_PORTS"
T_EXTRA_IPS=""
T_SECRET=""

# Cleanup guards for test/canary traps
_ODIN_IR_TEST_CLEANED=0
_ODIN_KH_TEST_CLEANED=0
_ODIN_KH_RESTORE_VIP=0
_ODIN_KH_RESTORE_IP=""
_ODIN_CANARY_CLEANED=0
_ODIN_CANARY_IPVS_PORT=""
_ODIN_CANARY_IR_IP=""

# Colors (disabled automatically if stdout is not a TTY)
if [[ -t 1 ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_CYAN=$'\033[36m'
    C_DIM=$'\033[2m'
else
    C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_CYAN=""; C_DIM=""
fi

log()  { printf '%s[INFO]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%s[ERROR]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
die()  { err "$*"; exit 1; }

pause_key() {
    printf '\n'
    read -r -p "Press Enter to continue..." _ || true
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        die "This script must be run as root (use sudo)."
    fi
}

valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local -a octets=()
    IFS='.' read -r -a octets <<< "$ip"
    local o
    for o in "${octets[@]}"; do
        (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
}

valid_ipv4_list() {
    local raw="${1// /}"
    [[ -z "$raw" ]] && return 0
    local -a list=()
    IFS=',' read -r -a list <<< "$raw"
    local ip
    for ip in "${list[@]}"; do
        [[ -n "$ip" ]] || return 1
        valid_ipv4 "$ip" || return 1
    done
    return 0
}

valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

valid_port_spec() {
    local spec="$1"
    if [[ "$spec" == *:* ]]; then
        local pin="${spec%%:*}" pout="${spec#*:}"
        [[ "$pout" != *:* ]] || return 1
        valid_port "$pin" && valid_port "$pout"
    else
        valid_port "$spec"
    fi
}

port_spec_in() {
    printf '%s' "${1%%:*}"
}

port_spec_out() {
    local spec="$1"
    if [[ "$spec" == *:* ]]; then
        printf '%s' "${spec#*:}"
    else
        printf '%s' "$spec"
    fi
}

valid_ports_list() {
    local raw="${1// /}"
    [[ -n "$raw" ]] || return 1
    local -a plist=()
    IFS=',' read -r -a plist <<< "$raw"
    local p
    for p in "${plist[@]}"; do
        valid_port_spec "$p" || return 1
    done
    return 0
}

get_all_ir_vips() {
    local -a out=()
    local -A seen=()
    if [[ -n "${IR_IP:-}" ]] && valid_ipv4 "$IR_IP"; then
        out+=("$IR_IP")
        seen["$IR_IP"]=1
    fi
    if [[ -n "${EXTRA_IR_IPS:-}" ]]; then
        local raw="${EXTRA_IR_IPS// /}"
        local -a earr=()
        local ip
        IFS=',' read -r -a earr <<< "$raw"
        for ip in "${earr[@]}"; do
            if [[ -n "$ip" ]] && valid_ipv4 "$ip" && [[ -z "${seen[$ip]:-}" ]]; then
                out+=("$ip")
                seen["$ip"]=1
            fi
        done
    fi
    printf '%s
' "${out[@]}"
}

valid_tun_name() {
    local n="$1"
    [[ "$n" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,19}$ ]]
}

sanitize_tun_name() {
    local raw="$1"
    raw="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-' | cut -c1-20)"
    raw="${raw#-}"
    raw="${raw#_}"
    printf '%s' "$raw"
}

tunnel_conf_path() {
    printf '%s/%s.conf' "$TUNNELS_DIR" "$1"
}

save_global_prefs() {
    mkdir -p "$CONF_DIR"
    cat > "$GLOBAL_CONF" <<EOF
FALLBACK_PROXY="${FALLBACK_PROXY}"
PROXY_MODE="${PROXY_MODE}"
HIGH_TRAFFIC_TUNE="${HIGH_TRAFFIC_TUNE}"
DISABLE_OFFLOAD="${DISABLE_OFFLOAD}"
EOF
    chmod 600 "$GLOBAL_CONF"
}

load_global_prefs() {
    if [[ -f "$GLOBAL_CONF" ]]; then
        # shellcheck disable=SC1090
        source "$GLOBAL_CONF"
    fi
    FALLBACK_PROXY="${ODIN_PROXY:-${FALLBACK_PROXY:-$DEFAULT_FALLBACK_PROXY}}"
    PROXY_MODE="${ODIN_PROXY_MODE:-${PROXY_MODE:-$DEFAULT_PROXY_MODE}}"
    HIGH_TRAFFIC_TUNE="${HIGH_TRAFFIC_TUNE:-on}"
    DISABLE_OFFLOAD="${DISABLE_OFFLOAD:-on}"
}

migrate_legacy_single_conf() {
    mkdir -p "$TUNNELS_DIR"
    if [[ -f "$LEGACY_CONF_FILE" && ! -f "${TUNNELS_DIR}/default.conf" ]]; then
        local existing_count=0 f
        for f in "${TUNNELS_DIR}"/*.conf; do
            [[ -f "$f" ]] && existing_count=$((existing_count + 1))
        done
        if (( existing_count == 0 )); then
            cp -p "$LEGACY_CONF_FILE" "${TUNNELS_DIR}/default.conf"
            {
                echo 'TUN_NAME="default"'
                echo 'TUN_SLOT="1"'
                echo 'TUN_ENABLED="1"'
                echo 'TUN_IR_IP="10.66.66.1"'
                echo 'TUN_KH_IP="10.66.66.2"'
            } >> "${TUNNELS_DIR}/default.conf"
            chmod 600 "${TUNNELS_DIR}/default.conf"
            mv -f "$LEGACY_CONF_FILE" "${LEGACY_CONF_FILE}.v3-migrated" 2>/dev/null || true
            log "Migrated legacy single tunnel config to ${TUNNELS_DIR}/default.conf (Slot 1)."
        fi
    fi
}

list_tunnel_names() {
    migrate_legacy_single_conf
    local f name
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        name="$(basename "$f" .conf)"
        printf '%s\n' "$name"
    done | sort
}

count_tunnels() {
    local c=0 n
    while IFS= read -r n; do
        [[ -n "$n" ]] && c=$((c + 1))
    done < <(list_tunnel_names)
    printf '%d' "$c"
}

set_tunnel_derived_vars() {
    TUN_NAME="${TUN_NAME:-default}"
    TUN_SLOT="${TUN_SLOT:-1}"
    TUN_ENABLED="${TUN_ENABLED:-1}"
    CONF_FILE="$(tunnel_conf_path "$TUN_NAME")"

    if (( TUN_SLOT == 1 )); then
        WG_IF="wg-odin"
        AWG_IF="awg-odin"
        GRE_IF="gre-odin"
        IPIP_IF="ipip-odin"
        SPF_IF="spf-odin"
        WW_IF="ww-odin"
        SOCKS_IF="socks-odin"
        TABLE_KH_OUT="200"
        TABLE_IR_FWD="201"
        PREF_KH_SPORT="90"
        PREF_KH_MARK="100"
        PREF_IR_MARK="100"
    else
        WG_IF="wg-odin${TUN_SLOT}"
        AWG_IF="awg-odin${TUN_SLOT}"
        GRE_IF="gre-odin${TUN_SLOT}"
        IPIP_IF="ipip-odin${TUN_SLOT}"
        SPF_IF="spf-odin${TUN_SLOT}"
        WW_IF="ww-odin${TUN_SLOT}"
        SOCKS_IF="socks-odin${TUN_SLOT}"
        TABLE_KH_OUT="$((300 + TUN_SLOT))"
        TABLE_IR_FWD="$((400 + TUN_SLOT))"
        PREF_KH_SPORT="$((100 + TUN_SLOT * 2))"
        PREF_KH_MARK="$((100 + TUN_SLOT * 2 + 1))"
        PREF_IR_MARK="$((500 + TUN_SLOT))"
    fi

    WG_CONF="/etc/wireguard/${WG_IF}.conf"
    AWG_CONF="${AWG_DIR}/${AWG_IF}.conf"
    MARK_KH_OUT="$((333856 + (TUN_SLOT - 1) * 2))"
    MARK_IR_FWD="$((333857 + (TUN_SLOT - 1) * 2))"
    IPT_COMMENT="odin-tun-${TUN_NAME}"
    UDP2RAW_SERVICE_NAME="odin-udp2raw-${TUN_NAME}.service"
    UDP2RAW_SERVICE="/etc/systemd/system/${UDP2RAW_SERVICE_NAME}"
    WSTUNNEL_SERVICE_NAME="odin-wstunnel-${TUN_NAME}.service"
    WSTUNNEL_SERVICE="/etc/systemd/system/${WSTUNNEL_SERVICE_NAME}"
    WW_SERVICE_NAME="odin-waterwall-${TUN_NAME}.service"
    WW_SERVICE="/etc/systemd/system/${WW_SERVICE_NAME}"
    SOCKS_SERVICE_NAME="odin-socksd-${TUN_NAME}.service"
    SOCKS_SERVICE="/etc/systemd/system/${SOCKS_SERVICE_NAME}"
    SOCKS_CONF_JSON="${CONF_DIR}/socksd/${TUN_NAME}.json"
    SOCKS_STATS_JSON="/run/odin-socksd-${TUN_NAME}.json"

    if [[ -z "${TUN_IR_IP:-}" || -z "${TUN_KH_IP:-}" ]]; then
        if (( TUN_SLOT == 1 )); then
            TUN_IR_IP="10.66.66.1"
            TUN_KH_IP="10.66.66.2"
        else
            TUN_IR_IP="10.66.$((65 + TUN_SLOT)).1"
            TUN_KH_IP="10.66.$((65 + TUN_SLOT)).2"
        fi
    fi
}

generate_unique_tun_subnet() {
    local ir_ip="$1" slot="$2"
    local last_oct oct_a base
    last_oct="${ir_ip##*.}"
    if [[ "$last_oct" =~ ^[0-9]+$ ]]; then
        oct_a=$(( (10#$last_oct % 180) + 60 ))
    else
        oct_a=$(( 66 + slot ))
    fi
    base=$(( ((slot - 1) * 4) % 248 ))
    TUN_IR_IP="10.66.${oct_a}.$((base + 1))"
    TUN_KH_IP="10.66.${oct_a}.$((base + 2))"
}

allocate_free_slot() {
    local exclude_name="${1:-}"
    local -A used=()
    local f n sl
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        n="$(basename "$f" .conf)"
        [[ "$n" == "$exclude_name" ]] && continue
        sl="$(sed -n 's/^TUN_SLOT="\?\([0-9]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        [[ -n "$sl" ]] && used["$sl"]=1
    done
    local cand
    for cand in $(seq 1 60); do
        if [[ -z "${used[$cand]:-}" ]]; then
            printf '%d' "$cand"
            return 0
        fi
    done
    die "Maximum number of Odin tunnels (60) reached on this server."
}

suggest_next_tun_name() {
    local prefix="${1:-tun}"
    local idx=1 cand
    while (( idx <= 99 )); do
        cand="${prefix}${idx}"
        if [[ ! -f "$(tunnel_conf_path "$cand")" ]]; then
            printf '%s' "$cand"
            return 0
        fi
        idx=$((idx + 1))
    done
    printf '%s%s' "$prefix" "$(rand_hex 4)"
}

get_used_local_udp_ports() {
    local exclude_name="${1:-}"
    local f n role_f mode_f itp ktp tp
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        n="$(basename "$f" .conf)"
        [[ "$n" == "$exclude_name" ]] && continue
        role_f="$(sed -n 's/^ROLE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        mode_f="$(sed -n 's/^MODE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        itp="$(sed -n 's/^IR_TUN_PORT="\?\([0-9]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        ktp="$(sed -n 's/^KH_TUN_PORT="\?\([0-9]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        tp="$(sed -n 's/^TUN_PORT="\?\([0-9]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        if [[ "$role_f" == "iran" ]]; then
            [[ -n "${itp:-$tp}" ]] && printf '%s\n' "${itp:-$tp}"
        else
            [[ -n "${ktp:-$tp}" ]] && printf '%s\n' "${ktp:-$tp}"
        fi
    done | sort -nu
}

get_used_local_raw_ports() {
    local exclude_name="${1:-}"
    local f n mode_f rp
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        n="$(basename "$f" .conf)"
        [[ "$n" == "$exclude_name" ]] && continue
        mode_f="$(sed -n 's/^MODE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        if [[ "$mode_f" == "gue_udp2raw" ]]; then
            rp="$(sed -n 's/^RAW_PORT="\?\([0-9]*\)"\?/\1/p' "$f" | head -n 1 || true)"
            [[ -n "$rp" ]] && printf '%s\n' "$rp"
        fi
    done | sort -nu
}

pick_free_udp_tun_port() {
    local start_port="$1" exclude_name="${2:-}"
    local used_list
    used_list="$(get_used_local_udp_ports "$exclude_name")"
    local p="$start_port"
    while (( p <= 65000 )); do
        if ! printf '%s\n' "$used_list" | grep -qx "$p" && ! port_is_listening_udp "$p"; then
            printf '%d' "$p"
            return 0
        fi
        p=$((p + 1))
    done
    printf '%d' "$start_port"
}

pick_free_raw_tcp_port() {
    local start_port="$1" exclude_name="${2:-}"
    local used_list
    used_list="$(get_used_local_raw_ports "$exclude_name")"
    local p="$start_port"
    while (( p <= 65000 )); do
        if ! printf '%s\n' "$used_list" | grep -qx "$p" && ! port_is_listening_tcp "$p"; then
            printf '%d' "$p"
            return 0
        fi
        p=$((p + 1))
    done
    printf '%d' "$start_port"
}

other_active_tunnel_uses_vip() {
    local check_ip="$1" exclude_name="${2:-}"
    local f n role_f ir_f en_f
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        n="$(basename "$f" .conf)"
        [[ "$n" == "$exclude_name" ]] && continue
        role_f="$(sed -n 's/^ROLE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        ir_f="$(sed -n 's/^IR_IP="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        ex_f="$(sed -n 's/^EXTRA_IR_IPS="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        en_f="$(sed -n 's/^TUN_ENABLED="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        if [[ "$role_f" == "foreign" && "${en_f:-1}" == "1" ]]; then
            if [[ "$ir_f" == "$check_ip" || ",${ex_f// /}," == *",${check_ip},"* ]]; then
                return 0
            fi
        fi
    done
    return 1
}

other_active_tunnel_uses_fou_port() {
    local check_port="$1" exclude_name="${2:-}"
    local f n role_f mode_f ktp tp en_f
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        n="$(basename "$f" .conf)"
        [[ "$n" == "$exclude_name" ]] && continue
        role_f="$(sed -n 's/^ROLE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        mode_f="$(sed -n 's/^MODE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        ktp="$(sed -n 's/^KH_TUN_PORT="\?\([0-9]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        tp="$(sed -n 's/^TUN_PORT="\?\([0-9]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        en_f="$(sed -n 's/^TUN_ENABLED="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        if [[ "$role_f" == "foreign" && ( "$mode_f" == "gue" || "$mode_f" == "gue_udp2raw" || "$mode_f" == "gue_wstunnel" || "$mode_f" == "spoof_fakeip" ) && "${en_f:-1}" == "1" ]]; then
            if [[ "$ktp" == "$check_port" || "$tp" == "$check_port" ]]; then
                return 0
            fi
        fi
    done
    return 1
}

any_other_tunnel_needs_policy_routing() {
    local exclude_name="${1:-}"
    local f n role_f mode_f en_f
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        n="$(basename "$f" .conf)"
        [[ "$n" == "$exclude_name" ]] && continue
        role_f="$(sed -n 's/^ROLE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        mode_f="$(sed -n 's/^MODE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        en_f="$(sed -n 's/^TUN_ENABLED="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        if [[ "${en_f:-1}" != "1" ]]; then continue; fi
        if [[ "$mode_f" == "wireguard" || "$mode_f" == "amneziawg" || "$mode_f" == "amneziawg_wstunnel" || "$mode_f" == "gre" || "$mode_f" == "ipip" || "$mode_f" == "spoof_fakeip" || "$mode_f" == "socks_dsr" ]]; then
            return 0
        fi
        if [[ "$role_f" == "foreign" && ( "$mode_f" == "gue_udp2raw" || "$mode_f" == "gue_wstunnel" ) ]]; then
            return 0
        fi
    done
    return 1
}

check_iran_inbound_port_conflicts() {
    local check_ir="$1" check_ports="$2" exclude_name="${3:-}"
    local f n role_f ir_f ports_f p
    local -a new_plist=()
    IFS=',' read -r -a new_plist <<< "$check_ports"
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        n="$(basename "$f" .conf)"
        [[ "$n" == "$exclude_name" ]] && continue
        role_f="$(sed -n 's/^ROLE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        ir_f="$(sed -n 's/^IR_IP="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        ports_f="$(sed -n 's/^PORTS="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        if [[ "$role_f" == "iran" && "$ir_f" == "$check_ir" ]]; then
            for p in "${new_plist[@]}"; do
                if [[ ",${ports_f}," == *",${p},"* ]]; then
                    warn "Port ${p} on ${check_ir} is already forwarded by tunnel '${n}'! Use distinct inbound ports per tunnel."
                fi
            done
        fi
    done
}

tunnel_runtime_state() {
    local role_t="$1" mode_t="$2" wg_t="$3" awg_t="$4" u2r_t="$5" ir_t="$6" ws_t="${7:-$WSTUNNEL_SERVICE_NAME}"
    if [[ "$role_t" == "relay" ]]; then
        if iptables -t nat -S PREROUTING 2>/dev/null | grep -q -- "odin-tun-${TUN_NAME}"; then
            echo "UP (RELAY)"
        else
            echo "DOWN"
        fi
        return 0
    fi
    case "$mode_t" in
        amneziawg)
            if ip link show dev "$awg_t" >/dev/null 2>&1; then
                if awg show "$awg_t" latest-handshakes 2>/dev/null | awk '$2 > 0 {found=1} END{exit !found}'; then
                    echo "UP (HS)"
                else
                    echo "UP (no HS)"
                fi
            else
                echo "DOWN"
            fi
            ;;
        wireguard)
            if ip link show dev "$wg_t" >/dev/null 2>&1; then
                if wg show "$wg_t" latest-handshakes 2>/dev/null | awk '$2 > 0 {found=1} END{exit !found}'; then
                    echo "UP (HS)"
                else
                    echo "UP (no HS)"
                fi
            else
                echo "DOWN"
            fi
            ;;
        gue_udp2raw)
            if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$u2r_t" 2>/dev/null; then
                echo "UP"
            else
                echo "DOWN"
            fi
            ;;
        gue_wstunnel)
            if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$ws_t" 2>/dev/null; then
                echo "UP (WS)"
            else
                echo "DOWN"
            fi
            ;;
        amneziawg_wstunnel)
            if ip link show dev "$awg_t" >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$ws_t" 2>/dev/null; then
                if awg show "$awg_t" latest-handshakes 2>/dev/null | awk '$2 > 0 {found=1} END{exit !found}'; then
                    echo "UP (WS+HS)"
                else
                    echo "UP (WS)"
                fi
            else
                echo "DOWN"
            fi
            ;;
        gue)
            if [[ "$role_t" == "foreign" ]]; then
                if lo_has_ipv4 "$ir_t"; then echo "UP"; else echo "DOWN"; fi
            else
                if command -v ipvsadm >/dev/null 2>&1 && ipvsadm -Ln 2>/dev/null | grep -q "${ir_t}:"; then echo "UP"; else echo "DOWN"; fi
            fi
            ;;
        gre)
            if ip link show dev "$GRE_IF" >/dev/null 2>&1; then echo "UP (GRE)"; else echo "DOWN"; fi
            ;;
        ipip)
            if ip link show dev "$IPIP_IF" >/dev/null 2>&1; then echo "UP (IPIP)"; else echo "DOWN"; fi
            ;;
        spoof_fakeip)
            if [[ "${SPOOF_CARRIER:-gre}" == "faketcp" ]]; then
                if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$u2r_t" 2>/dev/null; then
                    echo "UP (SPF-TCP)"
                else
                    echo "DOWN"
                fi
            else
                if ip link show dev "$SPF_IF" >/dev/null 2>&1; then echo "UP (SPOOF)"; else echo "DOWN"; fi
            fi
            ;;
        pronet_spoof)
            if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$WW_SERVICE_NAME" 2>/dev/null && ip link show dev "$WW_IF" >/dev/null 2>&1; then
                if [[ "${SPOOF_DIR:-reverse}" == "reverse" ]]; then echo "UP (PN-REV)"; else echo "UP (PN-DIR)"; fi
            else
                echo "DOWN"
            fi
            ;;
        socks_dsr)
            if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet "$SOCKS_SERVICE_NAME" 2>/dev/null && ip link show dev "$SOCKS_IF" >/dev/null 2>&1; then
                local st_tag="SOCKS-U"
                [[ "${SOCKS_TRANSPORT:-socks_udp}" == "socks_tcp" ]] && st_tag="SOCKS-T"
                if [[ -f "$SOCKS_STATS_JSON" ]] && grep -q '"carrier_ok":true' "$SOCKS_STATS_JSON" 2>/dev/null; then
                    echo "UP (${st_tag})"
                elif [[ -f "$SOCKS_STATS_JSON" ]] && grep -q '"socks_connected":true' "$SOCKS_STATS_JSON" 2>/dev/null; then
                    echo "UP (${st_tag}/WAIT)"
                else
                    echo "DEGRADED (${st_tag})"
                fi
            else
                echo "DOWN"
            fi
            ;;
        *) echo "DOWN" ;;
    esac
}

select_tunnel() {
    local prompt_title="${1:-Select tunnel}"
    local role_filter="${2:-}"
    local -a names=()
    local n
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        if [[ -n "$role_filter" ]]; then
            local rf
            rf="$(sed -n 's/^ROLE="\?\([^"]*\)"\?/\1/p' "$(tunnel_conf_path "$n")" | head -n 1 || true)"
            [[ "$rf" == "$role_filter" ]] || continue
        fi
        names+=("$n")
    done < <(list_tunnel_names)

    if (( ${#names[@]} == 0 )); then
        if [[ -n "$role_filter" ]]; then
            err "No ${role_filter^^} tunnels configured on this server yet."
        else
            err "No tunnels configured on this server yet."
        fi
        return 1
    fi

    if (( ${#names[@]} == 1 )); then
        load_tunnel "${names[0]}"
        return 0
    fi

    printf '\n%s:\n' "$prompt_title"
    local i=1 st
    for n in "${names[@]}"; do
        load_tunnel "$n" || continue
        st="$(tunnel_runtime_state "$ROLE" "$MODE" "$WG_IF" "$AWG_IF" "$UDP2RAW_SERVICE_NAME" "$IR_IP")"
        printf '  %2d) %-14s | %-7s | %-11s | %s -> %s | Ports: %s | [%s]\n' \
            "$i" "$TUN_NAME" "${ROLE^^}" "$MODE" "$IR_IP" "$KH_IP" "$PORTS" "$st"
        i=$((i + 1))
    done
    printf '   0) Cancel\n'

    local ch
    while true; do
        read -r -p "Choose tunnel [0-${#names[@]}]: " ch
        if [[ "$ch" == "0" || -z "$ch" ]]; then
            return 1
        fi
        if [[ "$ch" =~ ^[0-9]+$ ]] && (( ch >= 1 && ch <= ${#names[@]} )); then
            load_tunnel "${names[$((ch - 1))]}"
            return 0
        fi
        err "Invalid selection."
    done
}

valid_port_pairs_list() {
    local raw="${1// /}"
    [[ -n "$raw" ]] || return 1
    local -a plist=()
    IFS=',' read -r -a plist <<< "$raw"
    local item p1 p2
    for item in "${plist[@]}"; do
        [[ "$item" == *:* ]] || return 1
        p1="${item%%:*}"
        p2="${item#*:}"
        [[ "$p2" != *:* ]] || return 1
        valid_port "$p1" || return 1
        valid_port "$p2" || return 1
    done
    return 0
}

normalize_tun_ports() {
    if [[ -z "${IR_TUN_PORT:-}" ]]; then
        IR_TUN_PORT="${TUN_PORT:-5555}"
    fi
    if [[ -z "${KH_TUN_PORT:-}" ]]; then
        KH_TUN_PORT="${TUN_PORT:-5555}"
    fi
    if [[ -z "${TUN_PORT:-}" ]]; then
        TUN_PORT="$KH_TUN_PORT"
    fi
}

default_ir_tun_port_for_mode() {
    case "$1" in
        gue|gue_udp2raw|gue_wstunnel) echo "5555" ;;
        wireguard)       echo "44550" ;;
        amneziawg|amneziawg_wstunnel) echo "44555" ;;
        *)               echo "5555" ;;
    esac
}

default_kh_tun_port_for_mode() {
    case "$1" in
        gue|gue_udp2raw|gue_wstunnel) echo "5555" ;;
        wireguard)       echo "31820" ;;
        amneziawg|amneziawg_wstunnel) echo "31821" ;;
        socks_dsr)                    echo "38443" ;;
        *)               echo "5555" ;;
    esac
}

check_offload_status() {
    local dev="${1:-$(detect_iface)}"
    [[ -n "$dev" ]] || return 0
    if command -v ethtool >/dev/null 2>&1; then
        ethtool -k "$dev" 2>/dev/null | grep -E '^(tx-checksumming|tcp-segmentation-offload|generic-segmentation-offload):' || true
    fi
}

port_is_listening_tcp() {
    local p="$1"
    ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "(:|\])${p}$"
}

port_is_listening_udp() {
    local p="$1"
    ss -uln 2>/dev/null | awk '{print $4}' | grep -qE "(:|\])${p}$"
}

pick_free_tcp_port() {
    local candidate
    for candidate in "$@"; do
        if ! port_is_listening_tcp "$candidate"; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    printf '%s' "$1"
}

detect_iface() {
    local dev=""
    dev="$(ip -4 route show default 2>/dev/null | sed -n '/^default /s/.* dev \([^ ]*\).*/\1/p' | head -n 1)"
    if [[ -z "$dev" ]]; then
        dev="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n 1)"
    fi
    printf '%s' "$dev"
}

detect_gateway() {
    local dev="${1:-}"
    local gw=""
    if [[ -n "$dev" ]]; then
        gw="$(ip -4 route show default dev "$dev" 2>/dev/null | sed -n '/^default /s/.* via \([^ ]*\).*/\1/p' | head -n 1)"
    fi
    if [[ -z "$gw" ]]; then
        gw="$(ip -4 route show default 2>/dev/null | sed -n '/^default /s/.* via \([^ ]*\).*/\1/p' | head -n 1)"
    fi
    printf '%s' "$gw"
}

detect_public_ip() {
    local dev ip=""
    dev="$(detect_iface)"
    if [[ -n "$dev" ]]; then
        ip="$(ip -4 -o addr show dev "$dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n 1)"
    fi
    if [[ -z "$ip" ]] && command -v curl >/dev/null 2>&1; then
        ip="$(curl -4 -fsS --connect-timeout 3 --max-time 5 https://api.ipify.org 2>/dev/null || true)"
    fi
    printf '%s' "$ip"
}

get_protos() {
    if [[ "$PROTO" == "both" ]]; then
        echo "tcp udp"
    else
        echo "$PROTO"
    fi
}

mode_label() {
    case "${1:-}" in
        gue)          echo "Standard GUE (IPVS-TUN UDP)" ;;
        gue_udp2raw)  echo "Advanced GUE (IPVS-TUN + udp2raw FakeTCP/AES)" ;;
        wireguard)    echo "WireGuard DSR (Kernel L3 Encrypted)" ;;
        amneziawg)    echo "AmneziaWG DSR (Obfuscated Anti-DPI L3)" ;;
        gue_wstunnel)       echo "GUE over WS+TLS (wstunnel / Cloudflare & Arvan CDN)" ;;
        amneziawg_wstunnel) echo "AmneziaWG over WS+TLS (Encrypted Anti-DPI + wstunnel CDN)" ;;
        gre)                echo "Raw GRE DSR (Kernel L3 Proto 47 -- Zero UDP Loss)" ;;
        ipip)               echo "Raw IPIP DSR (Kernel L3 Proto 4 -- Minimal Overhead)" ;;
        spoof_fakeip)       echo "Two-Way Fake-IP Spoof DSR (FakeTCP/AES, GRE, or IPIP)" ;;
        pronet_spoof)       echo "ProNet TCP IP-Spoofing (WaterWall RawSocket+NFQUEUE, Non-DSR)" ;;
        socks_dsr)          echo "SOCKS5 Upload + DSR Direct Download (AEAD TUN)" ;;
        *)            echo "Not configured" ;;
    esac
}

default_mss_for_mode() {
    case "$1" in
        gue)          echo "1340" ;;
        gue_udp2raw)  echo "1200" ;;
        wireguard)    echo "1200" ;;
        amneziawg)    echo "1200" ;;
        gue_wstunnel)       echo "1200" ;;
        amneziawg_wstunnel) echo "1200" ;;
        gre)                echo "1340" ;;
        ipip)               echo "1340" ;;
        spoof_fakeip)       echo "1340" ;;
        pronet_spoof)       echo "1200" ;;
        socks_dsr)          echo "1200" ;;
        *)            echo "1200" ;;
    esac
}

default_tun_port_for_mode() {
    case "$1" in
        gue|gue_udp2raw|gue_wstunnel) echo "5555" ;;
        wireguard)       echo "51820" ;;
        amneziawg|amneziawg_wstunnel) echo "51821" ;;
        socks_dsr)                    echo "38443" ;;
        *)               echo "5555" ;;
    esac
}

rand_hex() {
    local n="${1:-24}"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "$(( (n + 1) / 2 ))" | cut -c1-"$n"
    else
        od -An -tx1 -N "$(( (n + 1) / 2 ))" /dev/urandom | tr -d ' \n' | cut -c1-"$n"
    fi
}

rand_range() {
    local min="$1" max="$2"
    local span=$(( max - min + 1 ))
    local r
    r="$(od -An -tu4 -N4 /dev/urandom | tr -d ' \n')"
    echo $(( min + (r % span) ))
}

generate_awg_params() {
    AWG_JC="$(rand_range 4 8)"
    AWG_JMIN="$(rand_range 40 60)"
    AWG_JMAX="$(rand_range 80 120)"
    AWG_S1="$(rand_range 20 140)"
    while true; do
        AWG_S2="$(rand_range 20 140)"
        if (( AWG_S1 + 56 != AWG_S2 )); then
            break
        fi
    done

    local -a hs=()
    local candidate dup h
    while (( ${#hs[@]} < 4 )); do
        candidate="$(rand_range 100000 2147483000)"
        dup=0
        for h in "${hs[@]}"; do
            if [[ "$h" == "$candidate" ]]; then
                dup=1
                break
            fi
        done
        if (( dup == 0 )); then
            hs+=("$candidate")
        fi
    done
    AWG_H1="${hs[0]}"
    AWG_H2="${hs[1]}"
    AWG_H3="${hs[2]}"
    AWG_H4="${hs[3]}"
}

generate_wg_keypair() {
    local tool=""
    if command -v wg >/dev/null 2>&1; then
        tool="wg"
    elif command -v awg >/dev/null 2>&1; then
        tool="awg"
    fi
    if [[ -n "$tool" ]]; then
        _GEN_PRIV="$("$tool" genkey)"
        _GEN_PUB="$(printf '%s' "$_GEN_PRIV" | "$tool" pubkey)"
        return 0
    fi
    die "Neither 'wg' nor 'awg' is installed to generate keys."
}

generate_wg_psk() {
    if command -v wg >/dev/null 2>&1; then
        wg genpsk
    elif command -v awg >/dev/null 2>&1; then
        awg genpsk
    elif command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 32
    else
        head -c 32 /dev/urandom | base64 -w 0
    fi
}

# ==============================================================================
# Fallback Proxy Engine (Auto Direct -> HTTP Proxy -> SOCKS5h Fallback)
# ==============================================================================

mask_proxy_url() {
    local url="${1:-}"
    if [[ -z "$url" ]]; then
        echo "none"
        return
    fi
    printf '%s' "$url" | sed -E 's#(://[^:/@]+):[^@]+@#\1:***@#g'
}

proxy_alt_socks_url() {
    local url="${1:-}"
    if [[ "$url" =~ ^https?:// ]]; then
        printf '%s' "${url/#http:\/\//socks5h://}" | sed -E 's#^https://#socks5h://#'
    else
        printf '%s' "$url"
    fi
}

proxy_available() {
    [[ "$PROXY_MODE" != "off" && -n "$FALLBACK_PROXY" ]]
}

run_with_proxy_env() {
    local pxy="$1"
    shift
    env \
        http_proxy="$pxy" \
        https_proxy="$pxy" \
        HTTP_PROXY="$pxy" \
        HTTPS_PROXY="$pxy" \
        all_proxy="$pxy" \
        ALL_PROXY="$pxy" \
        no_proxy="localhost,127.0.0.1,::1" \
        NO_PROXY="localhost,127.0.0.1,::1" \
        "$@"
}

smart_curl() {
    local try_direct=1
    if [[ "$PROXY_MODE" == "always" ]]; then
        try_direct=0
    elif [[ "$PROXY_MODE" == "auto" && "$USE_PROXY_NOW" == "1" ]] && proxy_available; then
        try_direct=0
    fi

    if (( try_direct == 1 )); then
        if curl --connect-timeout 6 --max-time 60 "$@"; then
            return 0
        fi
        if ! proxy_available; then
            return 1
        fi
        warn "Direct download failed. Switching to fallback proxy ($(mask_proxy_url "$FALLBACK_PROXY"))..."
        USE_PROXY_NOW="1"
    fi

    if ! proxy_available; then
        return 1
    fi

    if curl --connect-timeout 12 --max-time 90 -x "$FALLBACK_PROXY" "$@"; then
        return 0
    fi

    local alt_socks
    alt_socks="$(proxy_alt_socks_url "$FALLBACK_PROXY")"
    if [[ "$alt_socks" != "$FALLBACK_PROXY" ]]; then
        warn "HTTP proxy attempt failed. Retrying via SOCKS5h ($(mask_proxy_url "$alt_socks"))..."
        if curl --connect-timeout 12 --max-time 90 -x "$alt_socks" "$@"; then
            return 0
        fi
    fi

    return 1
}

probe_url_direct() {
    local url="$1"
    curl -fsSI --connect-timeout 3 --max-time 5 "$url" >/dev/null 2>&1
}

apt_proxy_args() {
    local pxy="$1"
    printf '%s\n' \
        "-o" "Acquire::Retries=1" \
        "-o" "Acquire::http::Timeout=15" \
        "-o" "Acquire::https::Timeout=15" \
        "-o" "Acquire::http::Proxy=${pxy}" \
        "-o" "Acquire::https::Proxy=${pxy}"
}

smart_apt_update() {
    local force="${1:-0}"
    if [[ "$force" != "1" && "${APT_UPDATED_THIS_RUN:-0}" == "1" ]]; then
        return 0
    fi

    local -a base_opts=(-o Acquire::Retries=1 -o Acquire::http::Timeout=12 -o Acquire::https::Timeout=12)
    local try_direct=1
    if [[ "$PROXY_MODE" == "always" ]]; then
        try_direct=0
    elif [[ "$PROXY_MODE" == "auto" && "$USE_PROXY_NOW" == "1" ]] && proxy_available; then
        try_direct=0
    fi

    if (( try_direct == 1 )); then
        log "Running apt-get update (direct, timeout 45s)..."
        if timeout 45 env DEBIAN_FRONTEND=noninteractive apt-get "${base_opts[@]}" update; then
            APT_UPDATED_THIS_RUN="1"
            return 0
        fi
        if ! proxy_available; then
            return 1
        fi
        warn "Direct apt-get update failed or timed out. Retrying via proxy ($(mask_proxy_url "$FALLBACK_PROXY"))..."
        USE_PROXY_NOW="1"
    fi

    if ! proxy_available; then
        return 1
    fi

    local -a pxy_opts=()
    mapfile -t pxy_opts < <(apt_proxy_args "$FALLBACK_PROXY")
    log "Running apt-get update via fallback proxy..."
    if timeout 120 env DEBIAN_FRONTEND=noninteractive apt-get "${pxy_opts[@]}" update; then
        APT_UPDATED_THIS_RUN="1"
        return 0
    fi

    local alt_socks
    alt_socks="$(proxy_alt_socks_url "$FALLBACK_PROXY")"
    if [[ "$alt_socks" != "$FALLBACK_PROXY" ]]; then
        warn "apt-get update over HTTP proxy failed. Retrying once with higher timeout..."
        local -a pxy_opts_http=(-o Acquire::Retries=2 -o Acquire::http::Timeout=25 -o Acquire::https::Timeout=25 -o "Acquire::http::Proxy=${FALLBACK_PROXY}" -o "Acquire::https::Proxy=${FALLBACK_PROXY}")
        if timeout 150 env DEBIAN_FRONTEND=noninteractive apt-get "${pxy_opts_http[@]}" update; then
            APT_UPDATED_THIS_RUN="1"
            return 0
        fi
    fi
    return 1
}

smart_apt_install() {
    local -a pkgs=("$@")
    [[ ${#pkgs[@]} -eq 0 ]] && return 0

    local -a common_env=(
        DEBIAN_FRONTEND=noninteractive
        NEEDRESTART_MODE=l
        NEEDRESTART_SUSPEND=1
        UCF_FORCE_CONFFOLD=1
    )
    local -a dpkg_opts=(
        -o Dpkg::Options::=--force-confdef
        -o Dpkg::Options::=--force-confold
    )
    local -a base_opts=(-o Acquire::Retries=1 -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 "${dpkg_opts[@]}")
    local try_direct=1
    if [[ "$PROXY_MODE" == "always" ]]; then
        try_direct=0
    elif [[ "$PROXY_MODE" == "auto" && "$USE_PROXY_NOW" == "1" ]] && proxy_available; then
        try_direct=0
    fi

    # Phase 1: Download-only with strict network timeout so slow unpack/compile never triggers false proxy retries
    local dl_ok=0
    if (( try_direct == 1 )); then
        log "Downloading package(s) directly: ${pkgs[*]} ..."
        if timeout 90 env "${common_env[@]}" apt-get "${base_opts[@]}" install -y --no-install-recommends -d "${pkgs[@]}"; then
            dl_ok=1
        elif proxy_available; then
            warn "Direct download failed or timed out. Switching to fallback proxy ($(mask_proxy_url "$FALLBACK_PROXY"))..."
            USE_PROXY_NOW="1"
        fi
    fi

    if (( dl_ok == 0 )); then
        if ! proxy_available; then
            return 1
        fi
        local -a pxy_opts=()
        mapfile -t pxy_opts < <(apt_proxy_args "$FALLBACK_PROXY")
        pxy_opts+=("${dpkg_opts[@]}")
        log "Downloading package(s) via fallback proxy: ${pkgs[*]} ..."
        if ! timeout 150 env "${common_env[@]}" apt-get "${pxy_opts[@]}" install -y --no-install-recommends -d "${pkgs[@]}"; then
            return 1
        fi
    fi

    # Phase 2: Local unpack & configure without killing dpkg mid-operation
    log "Unpacking & configuring package(s): ${pkgs[*]} ..."
    if [[ "$USE_PROXY_NOW" == "1" ]] && proxy_available; then
        local -a pxy_opts2=()
        mapfile -t pxy_opts2 < <(apt_proxy_args "$FALLBACK_PROXY")
        pxy_opts2+=("${dpkg_opts[@]}")
        env "${common_env[@]}" apt-get "${pxy_opts2[@]}" install -y --no-install-recommends "${pkgs[@]}"
    else
        env "${common_env[@]}" apt-get "${base_opts[@]}" install -y --no-install-recommends "${pkgs[@]}"
    fi
}

test_proxy_connectivity() {
    printf '\n%s=== CONNECTIVITY & FALLBACK PROXY DIAGNOSTIC ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    printf 'Proxy Mode:     %s\n' "$PROXY_MODE"
    printf 'Fallback Proxy: %s\n\n' "$(mask_proxy_url "$FALLBACK_PROXY")"

    local -a urls=(
        "https://api.github.com"
        "https://ppa.launchpadcontent.net"
        "https://launchpad.net"
    )
    local url
    for url in "${urls[@]}"; do
        if curl -fsSI --connect-timeout 4 --max-time 6 "$url" >/dev/null 2>&1; then
            printf '  %s[DIRECT OK]%s   %s\n' "$C_GREEN" "$C_RESET" "$url"
        else
            printf '  %s[DIRECT FAIL]%s %s\n' "$C_YELLOW" "$C_RESET" "$url"
        fi
    done

    printf '\n'
    if [[ -n "$FALLBACK_PROXY" ]]; then
        local out_ip=""
        out_ip="$(curl -fsS --connect-timeout 6 --max-time 10 -x "$FALLBACK_PROXY" https://api.ipify.org 2>/dev/null || true)"
        if [[ -n "$out_ip" ]]; then
            printf '  %s[HTTP PROXY PASS]%s  Exit IP via proxy: %s\n' "$C_GREEN" "$C_RESET" "$out_ip"
        else
            printf '  %s[HTTP PROXY FAIL]%s  Could not fetch via HTTP proxy\n' "$C_RED" "$C_RESET"
        fi

        local alt_socks out_ip_s=""
        alt_socks="$(proxy_alt_socks_url "$FALLBACK_PROXY")"
        if [[ "$alt_socks" != "$FALLBACK_PROXY" ]]; then
            out_ip_s="$(curl -fsS --connect-timeout 6 --max-time 10 -x "$alt_socks" https://api.ipify.org 2>/dev/null || true)"
            if [[ -n "$out_ip_s" ]]; then
                printf '  %s[SOCKS5h PASS]%s     Exit IP via SOCKS5h: %s\n' "$C_GREEN" "$C_RESET" "$out_ip_s"
            else
                printf '  %s[SOCKS5h FAIL]%s     Could not fetch via SOCKS5h\n' "$C_RED" "$C_RESET"
            fi
        fi

        for url in "${urls[@]}"; do
            if curl -fsSI --connect-timeout 6 --max-time 10 -x "$FALLBACK_PROXY" "$url" >/dev/null 2>&1; then
                printf '  %s[PROXY OK]%s    %s\n' "$C_GREEN" "$C_RESET" "$url"
            else
                printf '  %s[PROXY FAIL]%s  %s\n' "$C_RED" "$C_RESET" "$url"
            fi
        done
    else
        warn "No fallback proxy configured."
    fi
}

proxy_settings_menu() {
    while true; do
        printf '\n%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
        printf '%s|            FALLBACK PROXY SETTINGS & CONNECTIVITY            |%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
        printf '%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
        printf '  Current Mode:  %s\n' "$PROXY_MODE"
        printf '  Current Proxy: %s\n' "$(mask_proxy_url "$FALLBACK_PROXY")"
        printf '\n'
        printf '  1) Test Direct & Proxy Connectivity (GitHub / Launchpad / PPA)\n'
        printf '  2) Set Proxy Mode (auto / always / off)\n'
        printf '  3) Change Fallback Proxy URL\n'
        printf '  4) Reset Proxy to Script Default\n'
        printf '  5) Disable / Clear Fallback Proxy\n'
        printf '  0) Back to Main Menu\n'
        local choice
        read -r -p "Choose [0-5]: " choice
        case "$choice" in
            1)
                test_proxy_connectivity
                pause_key
                ;;
            2)
                local pm
                read -r -p "Enter mode (auto / always / off) [${PROXY_MODE}]: " pm
                pm="${pm:-$PROXY_MODE}"
                pm="${pm,,}"
                if [[ "$pm" == "auto" || "$pm" == "always" || "$pm" == "off" ]]; then
                    PROXY_MODE="$pm"
                    USE_PROXY_NOW="0"
                    if [[ "$PROXY_MODE" == "always" ]]; then USE_PROXY_NOW="1"; fi
                    load_config 2>/dev/null || true
                    PROXY_MODE="$pm"
                    save_global_prefs
                    log "Proxy mode updated to: ${PROXY_MODE}"
                else
                    err "Invalid mode. Choose auto, always, or off."
                fi
                pause_key
                ;;
            3)
                local np
                read -r -p "Enter proxy URL (e.g. http://user:pass@host:port): " np
                if [[ -n "$np" ]]; then
                    load_config 2>/dev/null || true
                    FALLBACK_PROXY="$np"
                    USE_PROXY_NOW="0"
                    save_global_prefs
                    log "Fallback proxy updated: $(mask_proxy_url "$FALLBACK_PROXY")"
                fi
                pause_key
                ;;
            4)
                load_config 2>/dev/null || true
                FALLBACK_PROXY="$DEFAULT_FALLBACK_PROXY"
                PROXY_MODE="$DEFAULT_PROXY_MODE"
                USE_PROXY_NOW="0"
                save_global_prefs
                log "Reset to default fallback proxy."
                pause_key
                ;;
            5)
                load_config 2>/dev/null || true
                FALLBACK_PROXY=""
                PROXY_MODE="off"
                USE_PROXY_NOW="0"
                save_global_prefs
                log "Fallback proxy cleared and disabled."
                pause_key
                ;;
            0) return ;;
            *) err "Invalid selection." ;;
        esac
    done
}

# ==============================================================================
# Package & Dependency Helpers (With Auto-Proxy Fallback & DKMS Auto-Patching)
# ==============================================================================

install_pkgs() {
    local missing=()
    local cmd
    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    [[ ${#missing[@]} -eq 0 ]] && return 0

    local pkgs=()
    for cmd in "${missing[@]}"; do
        case "$cmd" in
            ip|ss)    pkgs+=("iproute2") ;;
            wg)       pkgs+=("wireguard-tools") ;;
            python3)  pkgs+=("python3") ;;
            curl)     pkgs+=("curl") ;;
            tar)      pkgs+=("tar") ;;
            gpg)      pkgs+=("gnupg") ;;
            gcc|make) pkgs+=("build-essential") ;;
            *)        pkgs+=("$cmd") ;;
        esac
    done

    # Deduplicate package names
    local -a uniq_pkgs=()
    local p seen u
    for p in "${pkgs[@]}"; do
        seen=0
        for u in "${uniq_pkgs[@]}"; do
            [[ "$u" == "$p" ]] && { seen=1; break; }
        done
        if (( seen == 0 )); then uniq_pkgs+=("$p"); fi
    done

    log "Installing missing packages: ${uniq_pkgs[*]}"
    if command -v apt-get >/dev/null 2>&1; then
        smart_apt_update || warn "apt-get update returned non-zero; attempting install anyway..."
        smart_apt_install "${uniq_pkgs[@]}" || die "Failed to install packages: ${uniq_pkgs[*]}"
    elif command -v dnf >/dev/null 2>&1; then
        if ! timeout 120 dnf install -y "${uniq_pkgs[@]}"; then
            if proxy_available; then
                run_with_proxy_env "$FALLBACK_PROXY" dnf install -y "${uniq_pkgs[@]}" || die "Failed to install: ${uniq_pkgs[*]}"
            else
                die "Failed to install: ${uniq_pkgs[*]}"
            fi
        fi
    elif command -v yum >/dev/null 2>&1; then
        if ! timeout 120 yum install -y "${uniq_pkgs[@]}"; then
            if proxy_available; then
                run_with_proxy_env "$FALLBACK_PROXY" yum install -y "${uniq_pkgs[@]}" || die "Failed to install: ${uniq_pkgs[*]}"
            else
                die "Failed to install: ${uniq_pkgs[*]}"
            fi
        fi
    else
        die "Unsupported package manager. Please install manually: ${uniq_pkgs[*]}"
    fi
}

install_pkgs_optional() {
    local missing=()
    local cmd
    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    [[ ${#missing[@]} -eq 0 ]] && return 0

    if command -v dpkg >/dev/null 2>&1 && [[ -n "$(dpkg --audit 2>/dev/null || true)" ]]; then
        warn "Skipping optional package install (${missing[*]}): dpkg has unconfigured packages. Run 'sudo odin-tunnel fix-awg' or 'sudo dpkg --configure -a'."
        return 1
    fi

    local pkgs=()
    for cmd in "${missing[@]}"; do
        case "$cmd" in
            ip|ss)    pkgs+=("iproute2") ;;
            wg)       pkgs+=("wireguard-tools") ;;
            python3)  pkgs+=("python3") ;;
            curl)     pkgs+=("curl") ;;
            tar)      pkgs+=("tar") ;;
            gpg)      pkgs+=("gnupg") ;;
            gcc|make) pkgs+=("build-essential") ;;
            *)        pkgs+=("$cmd") ;;
        esac
    done

    if command -v apt-get >/dev/null 2>&1; then
        timeout 45 env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l apt-get -o Acquire::Retries=1 -o Acquire::http::Timeout=10 -o Acquire::https::Timeout=10 install -y --no-install-recommends "${pkgs[@]}" >/dev/null 2>&1 || {
            warn "Optional package install skipped/failed (${pkgs[*]}). Continuing..."
            return 1
        }
    elif command -v dnf >/dev/null 2>&1; then
        timeout 45 dnf install -y "${pkgs[@]}" >/dev/null 2>&1 || return 1
