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
    printf '%s\n' "${out[@]}"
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
    elif command -v yum >/dev/null 2>&1; then
        timeout 45 yum install -y "${pkgs[@]}" >/dev/null 2>&1 || return 1
    else
        return 1
    fi
    return 0
}

ensure_udp2raw() {
    if [[ -x "$UDP2RAW_BIN" ]]; then
        return 0
    fi
    if command -v udp2raw >/dev/null 2>&1; then
        UDP2RAW_BIN="$(command -v udp2raw)"
        return 0
    fi

    install_pkgs curl tar
    local arch bin_name tmpdir dl_url
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64)   bin_name="udp2raw_amd64" ;;
        aarch64|arm64)  bin_name="udp2raw_arm" ;;
        armv7*|armhf)   bin_name="udp2raw_arm" ;;
        i386|i686)      bin_name="udp2raw_x86" ;;
        *)              die "Unsupported CPU architecture for udp2raw: ${arch}" ;;
    esac

    dl_url="$UDP2RAW_URL"
    tmpdir="$(mktemp -d)"
    log "Downloading udp2raw (${bin_name})..."
    if ! smart_curl -fSL "$dl_url" -o "${tmpdir}/udp2raw.tar.gz"; then
        warn "Failed to download udp2raw automatically (direct and proxy)."
        if [[ -t 0 ]]; then
            read -r -p "Enter custom URL/mirror for udp2raw_binaries.tar.gz (or press Enter to abort): " custom_url
            if [[ -n "$custom_url" ]]; then
                smart_curl -fSL "$custom_url" -o "${tmpdir}/udp2raw.tar.gz" \
                    || { rm -rf "$tmpdir"; return 1; }
            else
                rm -rf "$tmpdir"
                err "Copy udp2raw binary manually to /usr/local/bin/udp2raw (chmod +x) and re-run."
                return 1
            fi
        else
            rm -rf "$tmpdir"
            return 1
        fi
    fi

    tar -xzf "${tmpdir}/udp2raw.tar.gz" -C "$tmpdir"
    [[ -f "${tmpdir}/${bin_name}" ]] || { rm -rf "$tmpdir"; err "Binary ${bin_name} not found inside archive."; return 1; }
    install -m 755 "${tmpdir}/${bin_name}" /usr/local/bin/udp2raw
    UDP2RAW_BIN="/usr/local/bin/udp2raw"
    rm -rf "$tmpdir"
    log "Installed udp2raw to ${UDP2RAW_BIN}"
    return 0
}

ensure_wstunnel() {
    if [[ -x "$WSTUNNEL_BIN" ]]; then
        return 0
    fi
    if command -v wstunnel >/dev/null 2>&1; then
        WSTUNNEL_BIN="$(command -v wstunnel)"
        return 0
    fi

    install_pkgs curl tar
    local arch pkg_arch tmpdir dl_url
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64)   pkg_arch="linux_amd64" ;;
        aarch64|arm64)  pkg_arch="linux_arm64" ;;
        armv7*|armhf)   pkg_arch="linux_armv7" ;;
        *)              die "Unsupported CPU architecture for wstunnel: ${arch}" ;;
    esac

    dl_url="https://github.com/erebe/wstunnel/releases/download/v${WSTUNNEL_VERSION}/wstunnel_${WSTUNNEL_VERSION}_${pkg_arch}.tar.gz"
    tmpdir="$(mktemp -d)"
    log "Downloading wstunnel v${WSTUNNEL_VERSION} (${pkg_arch})..."
    if ! smart_curl -fSL "$dl_url" -o "${tmpdir}/wstunnel.tar.gz"; then
        warn "Failed to download wstunnel automatically (direct and proxy)."
        if [[ -t 0 ]]; then
            local custom_url
            read -r -p "Enter custom URL/mirror for wstunnel tar.gz (or press Enter to abort): " custom_url
            if [[ -n "$custom_url" ]]; then
                smart_curl -fSL "$custom_url" -o "${tmpdir}/wstunnel.tar.gz"                     || { rm -rf "$tmpdir"; return 1; }
            else
                rm -rf "$tmpdir"
                err "Copy wstunnel binary manually to /usr/local/bin/wstunnel (chmod +x) and re-run."
                return 1
            fi
        else
            rm -rf "$tmpdir"
            return 1
        fi
    fi

    tar -xzf "${tmpdir}/wstunnel.tar.gz" -C "$tmpdir"
    local bin_found
    bin_found="$(find "$tmpdir" -type f -name 'wstunnel' | head -n 1 || true)"
    [[ -n "$bin_found" && -f "$bin_found" ]] || { rm -rf "$tmpdir"; err "Binary 'wstunnel' not found inside archive."; return 1; }
    install -m 755 "$bin_found" /usr/local/bin/wstunnel
    WSTUNNEL_BIN="/usr/local/bin/wstunnel"
    rm -rf "$tmpdir"
    log "Installed wstunnel to ${WSTUNNEL_BIN}"
    return 0
}

ensure_waterwall() {
    if [[ -x "$WW_BIN" ]]; then
        return 0
    fi
    local cand
    for cand in /opt/pronet/core/waterwall /usr/local/bin/Waterwall /usr/local/bin/waterwall; do
        if [[ -x "$cand" ]]; then
            if [[ "$cand" != "$WW_BIN" ]]; then
                install -m 755 "$cand" "$WW_BIN"
            fi
            return 0
        fi
    done

    install_pkgs python3 curl
    local arch ww_arch pn_arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64|amd64)   ww_arch="x64"; pn_arch="x64" ;;
        aarch64|arm64)  ww_arch="arm64"; pn_arch="arm64" ;;
        *)              die "Unsupported CPU architecture for WaterWall: ${arch}" ;;
    esac

    # Fast offline extraction if pronet.sh is present locally
    local pn_file=""
    for cand in "./pronet.sh" "/root/pronet.sh" "/usr/local/sbin/pronet.sh" "/opt/pronet/pronet.sh"; do
        if [[ -f "$cand" ]] && grep -q "PRONET_CORE_${pn_arch}" "$cand" 2>/dev/null; then
            pn_file="$cand"
            break
        fi
    done
    if [[ -n "$pn_file" ]]; then
        log "Extracting WaterWall (${pn_arch}) offline from local ${pn_file}..."
        if python3 - "$pn_file" "$pn_arch" "$WW_BIN" <<'PYEOF'
import base64, os, sys, zlib
pn_file, pn_arch, out_bin = sys.argv[1], sys.argv[2], sys.argv[3]
marker = f"\n: <<'PRONET_CORE_{pn_arch}'\n"
text = open(pn_file, "r", encoding="utf-8", errors="ignore").read()
_, sep, tail = text.partition(marker)
if not sep:
    sys.exit(1)
body, sep2, _ = tail.partition(f"\nPRONET_CORE_{pn_arch}\n")
if not sep2:
    body = tail.split(f"\nPRONET_CORE_{pn_arch}", 1)[0]
data = zlib.decompress(base64.b85decode("".join(body.split())))
with open(out_bin, "wb") as f:
    f.write(data)
os.chmod(out_bin, 0o755)
PYEOF
        then
            log "Installed WaterWall from ${pn_file} to ${WW_BIN}"
            return 0
        fi
    fi

    # Online download from official WaterWall GitHub releases (direct + proxy fallback)
    local tmpdir dl_ok=0 url
    tmpdir="$(mktemp -d)"
    local -a urls=(
        "https://github.com/radkesvat/WaterWall/releases/latest/download/Waterwall-linux-gcc-${ww_arch}.zip"
        "https://github.com/radkesvat/WaterWall/releases/download/v${WW_VERSION}/Waterwall-linux-gcc-${ww_arch}.zip"
        "https://github.com/radkesvat/WaterWall/releases/latest/download/Waterwall-linux-gcc-${ww_arch}-old-cpu.zip"
    )
    for url in "${urls[@]}"; do
        log "Downloading WaterWall (${ww_arch}) from ${url}..."
        if smart_curl -fSL "$url" -o "${tmpdir}/waterwall.zip"; then
            dl_ok=1
            break
        fi
    done

    if (( dl_ok == 0 )); then
        warn "Failed to download WaterWall automatically (direct and proxy)."
        if [[ -t 0 ]]; then
            local custom_url
            read -r -p "Enter custom URL for Waterwall zip/binary (or press Enter to abort): " custom_url
            if [[ -n "$custom_url" ]]; then
                if smart_curl -fSL "$custom_url" -o "${tmpdir}/waterwall.zip"; then
                    dl_ok=1
                fi
            fi
        fi
    fi

    if (( dl_ok == 0 )); then
        rm -rf "$tmpdir"
        err "Copy WaterWall binary manually to ${WW_BIN} (chmod +x) or place pronet.sh in /root/pronet.sh and re-run."
        return 1
    fi

    if python3 - "${tmpdir}/waterwall.zip" "$WW_BIN" <<'PYEOF'
import os, sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
if zipfile.is_zipfile(src):
    with zipfile.ZipFile(src, "r") as zf:
        cand = [n for n in zf.namelist() if os.path.basename(n).lower() in ("waterwall", "waterwall-linux-64", "waterwall-linux-arm64") and not n.endswith("/")]
        if not cand:
            cand = [n for n in zf.namelist() if not n.endswith("/") and "waterwall" in os.path.basename(n).lower()]
        if not cand:
            sys.exit(1)
        with zf.open(cand[0]) as fin, open(dst, "wb") as fout:
            fout.write(fin.read())
else:
    with open(src, "rb") as fin, open(dst, "wb") as fout:
        fout.write(fin.read())
os.chmod(dst, 0o755)
PYEOF
    then
        rm -rf "$tmpdir"
        log "Installed WaterWall to ${WW_BIN}"
        return 0
    fi
    rm -rf "$tmpdir"
    err "Failed to extract WaterWall binary."
    return 1
}

ensure_socks_dsr() {
    install_pkgs python3 ip iptables ss
    if ! python3 -c "from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305" >/dev/null 2>&1; then
        log "Installing python3-cryptography for standard AEAD encryption..."
        if command -v apt-get >/dev/null 2>&1; then
            smart_apt_update || true
            smart_apt_install python3-cryptography || true
        fi
        if ! python3 -c "from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305" >/dev/null 2>&1; then
            if command -v pip3 >/dev/null 2>&1; then
                pip3 install --no-cache-dir cryptography >/dev/null 2>&1 || true
            fi
        fi
    fi
    python3 -c "from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305" >/dev/null 2>&1 \
        || die "python3-cryptography is required for socks_dsr AEAD encryption."

    mkdir -p "$(dirname "$SOCKS_BIN")" "${CONF_DIR}/socksd"
    cat > "$SOCKS_BIN" <<'__ODIN_SOCKSD_PY__'
#!/usr/bin/env python3
"""
Odin Tunnel SOCKS5-to-DSR Carrier Daemon (odin-socksd)
Encapsulates raw L3 IPv4 packets from a Linux TUN device over SOCKS5
(UDP ASSOCIATE or length-framed TCP CONNECT) using ChaCha20-Poly1305 AEAD,
enforcing strict destination VIP/port validation on Foreign before TUN injection.
"""
import argparse
import collections
import fcntl
import hashlib
import hmac
import ipaddress
import json
import os
import secrets
import selectors
import signal
import socket
import struct
import sys
import time
from pathlib import Path
from typing import Dict, Optional, Set, Tuple

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

TUNSETIFF = 0x400454CA
IFF_TUN = 0x0001
IFF_NO_PI = 0x1000

MAGIC = b"OS"
PROTO_VER = 1
MSG_DATA = 1
MSG_PING = 2
MSG_PONG = 3
DIR_IR_TO_KH = 1
DIR_KH_TO_IR = 2
HDR_FMT = "!2sBB4s4sQ"
HDR_LEN = struct.calcsize(HDR_FMT)  # 20 bytes
MAX_WIRE_PKT = 4096
MAX_PAYLOAD = 2048
REPLAY_WINDOW = 2048


def derive_key_and_tid(raw_key: str, tun_name: str) -> Tuple[bytes, bytes]:
    hkdf = HKDF(
        algorithm=hashes.SHA256(),
        length=32,
        salt=f"odin-socks-dsr-v1:{tun_name}".encode("utf-8"),
        info=b"chacha20-poly1305-key",
    )
    key = hkdf.derive(raw_key.encode("utf-8"))
    tid = hashlib.sha256(b"odin-tid:" + key).digest()[:4]
    return key, tid


class ReplayWindow:
    def __init__(self, size: int = REPLAY_WINDOW):
        self.size = size
        self.sessions: Dict[bytes, Tuple[int, int]] = {}
        self.order: collections.deque = collections.deque()

    def check_and_update(self, salt: bytes, seq: int) -> bool:
        if seq <= 0:
            return False
        st = self.sessions.get(salt)
        if st is None:
            if len(self.order) >= 8:
                old = self.order.popleft()
                self.sessions.pop(old, None)
            self.order.append(salt)
            self.sessions[salt] = (seq, 1)
            return True

        max_seq, bitmap = st
        if seq > max_seq:
            shift = seq - max_seq
            if shift >= self.size:
                bitmap = 1
            else:
                bitmap = ((bitmap << shift) | 1) & ((1 << self.size) - 1)
            self.sessions[salt] = (seq, bitmap)
            return True

        diff = max_seq - seq
        if diff >= self.size:
            return False
        mask = 1 << diff
        if bitmap & mask:
            return False
        bitmap |= mask
        self.sessions[salt] = (max_seq, bitmap)
        return True


class WireCodec:
    def __init__(self, raw_key: str, tun_name: str, direction: int):
        self.key, self.tid = derive_key_and_tid(raw_key, tun_name)
        self.aead = ChaCha20Poly1305(self.key)
        self.direction = direction
        self.salt = bytes([direction]) + secrets.token_bytes(3)
        self.tx_seq = 0
        self.replay = ReplayWindow()

    def rotate_salt(self):
        self.salt = bytes([self.direction]) + secrets.token_bytes(3)
        self.tx_seq = 0

    def seal(self, msg_type: int, payload: bytes) -> bytes:
        self.tx_seq += 1
        seq = self.tx_seq
        hdr = struct.pack(HDR_FMT, MAGIC, PROTO_VER, msg_type, self.tid, self.salt, seq)
        nonce = self.salt + struct.pack("!Q", seq)
        ct = self.aead.encrypt(nonce, payload, hdr)
        return hdr + ct

    def open(self, wire: bytes, expected_dir: int) -> Tuple[Optional[int], Optional[bytes], str]:
        if len(wire) < HDR_LEN + 16 or len(wire) > MAX_WIRE_PKT:
            return None, None, "auth"
        magic, ver, mtype, tid, dsalt, seq = struct.unpack(HDR_FMT, wire[:HDR_LEN])
        if magic != MAGIC or ver != PROTO_VER or not hmac.compare_digest(tid, self.tid):
            return None, None, "auth"
        if dsalt[0] != expected_dir:
            return None, None, "auth"
        nonce = dsalt + struct.pack("!Q", seq)
        try:
            pt = self.aead.decrypt(nonce, wire[HDR_LEN:], wire[:HDR_LEN])
        except Exception:
            return None, None, "auth"
        if not self.replay.check_and_update(dsalt, seq):
            return None, None, "replay"
        return mtype, pt, "ok"


def validate_ipv4_for_injection(
    pkt: bytes,
    allowed_vips_bytes: Set[bytes],
    allowed_ports: Set[int],
    allowed_protos: Set[int],
) -> Tuple[bool, str]:
    if len(pkt) < 20 or len(pkt) > MAX_PAYLOAD:
        return False, "size"
    ver = pkt[0] >> 4
    ihl = (pkt[0] & 0x0F) * 4
    if ver != 4 or ihl < 20 or len(pkt) < ihl:
        return False, "ipv4_hdr"
    total_len = struct.unpack("!H", pkt[2:4])[0]
    if total_len < ihl or total_len > len(pkt):
        return False, "total_len"
    frag_field = struct.unpack("!H", pkt[6:8])[0]
    frag_off = frag_field & 0x1FFF
    if frag_off != 0:
        return False, "fragment"
    proto = pkt[9]
    if proto not in allowed_protos:
        return False, "proto"
    src_b = pkt[12:16]
    dst_b = pkt[16:20]
    if dst_b not in allowed_vips_bytes:
        return False, "dst_vip"
    if src_b in allowed_vips_bytes:
        return False, "src_vip_loop"
    first_oct = src_b[0]
    if first_oct in (0, 127) or first_oct >= 224:
        return False, "src_invalid"
    if len(pkt) < ihl + 4:
        return False, "l4_short"
    dst_port = struct.unpack("!H", pkt[ihl + 2 : ihl + 4])[0]
    if dst_port not in allowed_ports:
        return False, "dst_port"
    return True, "ok"


def open_tun(ifname: str) -> int:
    fd = os.open("/dev/net/tun", os.O_RDWR)
    ifr = struct.pack("16sH", ifname.encode("ascii"), IFF_TUN | IFF_NO_PI)
    fcntl.ioctl(fd, TUNSETIFF, ifr)
    os.set_blocking(fd, False)
    return fd


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("Unexpected EOF from SOCKS5 server")
        buf.extend(chunk)
    return bytes(buf)


def socks5_handshake(
    socks_host: str,
    socks_port: int,
    user: str = "",
    password: str = "",
    timeout: float = 8.0,
) -> socket.socket:
    sock = socket.create_connection((socks_host, int(socks_port)), timeout=timeout)
    sock.settimeout(timeout)
    try:
        if user or password:
            sock.sendall(b"\x05\x02\x00\x02")
        else:
            sock.sendall(b"\x05\x01\x00")
        ver, method = _recv_exact(sock, 2)
        if ver != 5:
            raise ConnectionError(f"Not a SOCKS5 server (version={ver})")
        if method == 0xFF:
            raise ConnectionError("SOCKS5 server rejected authentication methods")
        if method == 0x02:
            ub = user.encode("utf-8")
            pb = password.encode("utf-8")
            if len(ub) > 255 or len(pb) > 255:
                raise ValueError("SOCKS5 credentials exceed 255 bytes")
            sock.sendall(bytes([1, len(ub)]) + ub + bytes([len(pb)]) + pb)
            aver, astatus = _recv_exact(sock, 2)
            if aver != 1 or astatus != 0:
                raise PermissionError("SOCKS5 username/password authentication failed")
        elif method != 0x00:
            raise ConnectionError(f"Unsupported SOCKS5 auth method: {method}")
        return sock
    except Exception:
        sock.close()
        raise


def _socks5_read_reply(sock: socket.socket) -> Tuple[str, int]:
    hdr = _recv_exact(sock, 4)
    ver, rep, _, atyp = hdr
    if ver != 5:
        raise ConnectionError(f"Invalid SOCKS5 reply version: {ver}")
    if rep != 0:
        rep_map = {
            1: "general SOCKS server failure",
            2: "connection not allowed by ruleset",
            3: "network unreachable",
            4: "host unreachable",
            5: "connection refused",
            6: "TTL expired",
            7: "command not supported",
            8: "address type not supported",
        }
        raise ConnectionError(f"SOCKS5 request rejected (code={rep}: {rep_map.get(rep, 'unknown')})")
    if atyp == 1:
        addr = socket.inet_ntoa(_recv_exact(sock, 4))
    elif atyp == 3:
        alen = _recv_exact(sock, 1)[0]
        addr = _recv_exact(sock, alen).decode("utf-8", errors="replace")
    elif atyp == 4:
        addr = socket.inet_ntop(socket.AF_INET6, _recv_exact(sock, 16))
    else:
        raise ConnectionError(f"Unknown SOCKS5 ATYP: {atyp}")
    port = struct.unpack("!H", _recv_exact(sock, 2))[0]
    return addr, port


def socks5_tcp_connect(
    socks_host: str,
    socks_port: int,
    dst_ip: str,
    dst_port: int,
    user: str = "",
    password: str = "",
    timeout: float = 8.0,
) -> socket.socket:
    sock = socks5_handshake(socks_host, socks_port, user, password, timeout=timeout)
    try:
        req = b"\x05\x01\x00\x01" + socket.inet_aton(dst_ip) + struct.pack("!H", int(dst_port))
        sock.sendall(req)
        _socks5_read_reply(sock)
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return sock
    except Exception:
        sock.close()
        raise


def socks5_udp_associate(
    socks_host: str,
    socks_port: int,
    user: str = "",
    password: str = "",
    timeout: float = 8.0,
) -> Tuple[socket.socket, Tuple[str, int]]:
    ctrl = socks5_handshake(socks_host, socks_port, user, password, timeout=timeout)
    try:
        ctrl.sendall(b"\x05\x03\x00\x01\x00\x00\x00\x00\x00\x00")
        bnd_addr, bnd_port = _socks5_read_reply(ctrl)
        if bnd_addr in ("0.0.0.0", "::", ""):
            bnd_addr = ctrl.getpeername()[0]
        if bnd_port == 0:
            raise ConnectionError("SOCKS5 UDP ASSOCIATE returned relay port 0")
        return ctrl, (bnd_addr, bnd_port)
    except Exception:
        ctrl.close()
        raise


def pack_socks5_udp(dst_ip: str, dst_port: int, payload: bytes) -> bytes:
    return b"\x00\x00\x00\x01" + socket.inet_aton(dst_ip) + struct.pack("!H", int(dst_port)) + payload


def unpack_socks5_udp(dgram: bytes) -> Optional[bytes]:
    if len(dgram) < 10:
        return None
    if dgram[0] != 0 or dgram[1] != 0 or dgram[2] != 0:
        return None
    atyp = dgram[3]
    if atyp == 1:
        off = 10
    elif atyp == 3:
        if len(dgram) < 7:
            return None
        off = 5 + dgram[4] + 2
    elif atyp == 4:
        off = 22
    else:
        return None
    if len(dgram) <= off:
        return None
    return dgram[off:]


def pack_tcp_frame(wire: bytes) -> bytes:
    return struct.pack("!H", len(wire)) + wire


class StreamDeframer:
    def __init__(self):
        self.buf = bytearray()

    def feed(self, data: bytes):
        self.buf.extend(data)
        frames = []
        while len(self.buf) >= 2:
            flen = struct.unpack("!H", self.buf[:2])[0]
            if flen == 0 or flen > MAX_WIRE_PKT:
                raise ValueError(f"Invalid TCP frame length: {flen}")
            if len(self.buf) < 2 + flen:
                break
            frames.append(bytes(self.buf[2 : 2 + flen]))
            del self.buf[: 2 + flen]
        return frames


def write_stats_atomic(path: str, data: dict):
    tmp = f"{path}.tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, separators=(",", ":"))
        os.replace(tmp, path)
    except Exception:
        pass


def run_iran(cfg: dict, stats_path: str):
    tun_name = cfg["tun_name"]
    ifname = cfg["ifname"]
    transport = cfg.get("socks_transport", "socks_udp")
    socks_host = cfg["socks_host"]
    socks_port = int(cfg["socks_port"])
    socks_user = cfg.get("socks_user", "")
    socks_pass = cfg.get("socks_pass", "")
    kh_ip = cfg["kh_ip"]
    kh_port = int(cfg["kh_port"])

    codec = WireCodec(cfg["raw_key"], tun_name, DIR_IR_TO_KH)
    tun_fd = open_tun(ifname)
    sel = selectors.DefaultSelector()
    sel.register(tun_fd, selectors.EVENT_READ, data="tun")

    stop = False

    def _on_sig(*_):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, _on_sig)
    signal.signal(signal.SIGINT, _on_sig)

    start_ts = time.time()
    stats = {
        "role": "iran",
        "tun_name": tun_name,
        "ifname": ifname,
        "transport": transport,
        "socks_host": socks_host,
        "socks_port": socks_port,
        "socks_connected": False,
        "socks_state": "connecting",
        "carrier_ok": False,
        "tx_packets": 0,
        "tx_bytes": 0,
        "rx_packets": 0,
        "rx_bytes": 0,
        "auth_errors": 0,
        "replay_drops": 0,
        "filter_drops": 0,
        "send_errors": 0,
        "reconnects": 0,
        "last_tx_ts": 0,
        "last_rx_ts": 0,
        "last_pong_ts": 0,
        "last_ping_rtt_ms": None,
        "last_error": "",
        "uptime_sec": 0,
    }

    ctrl_sock: Optional[socket.socket] = None
    udp_sock: Optional[socket.socket] = None
    udp_relay: Optional[Tuple[str, int]] = None
    tcp_sock: Optional[socket.socket] = None
    tcp_deframer = StreamDeframer()
    tcp_tx_queue: collections.deque = collections.deque()

    backoff = 1.0
    next_reconnect_at = 0.0
    next_ping_at = 0.0
    next_stats_at = 0.0

    def close_carrier(reason: str = ""):
        nonlocal ctrl_sock, udp_sock, udp_relay, tcp_sock, next_reconnect_at, backoff
        for s in (ctrl_sock, udp_sock, tcp_sock):
            if s is not None:
                try:
                    sel.unregister(s)
                except Exception:
                    pass
                try:
                    s.close()
                except Exception:
                    pass
        ctrl_sock = None
        udp_sock = None
        udp_relay = None
        tcp_sock = None
        tcp_tx_queue.clear()
        tcp_deframer.buf.clear()
        if stats["socks_connected"]:
            stats["reconnects"] += 1
        stats["socks_connected"] = False
        stats["carrier_ok"] = False
        stats["socks_state"] = "disconnected"
        if reason:
            stats["last_error"] = reason[:200]
        next_reconnect_at = time.monotonic() + backoff
        backoff = min(15.0, backoff * 2.0)

    def try_connect():
        nonlocal ctrl_sock, udp_sock, udp_relay, tcp_sock, backoff, next_ping_at
        stats["socks_state"] = "connecting"
        try:
            codec.rotate_salt()
            if transport == "socks_udp":
                cs, relay = socks5_udp_associate(socks_host, socks_port, socks_user, socks_pass, timeout=8.0)
                cs.setblocking(False)
                us = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                us.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
                us.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
                us.bind(("0.0.0.0", 0))
                us.setblocking(False)
                ctrl_sock = cs
                udp_sock = us
                udp_relay = relay
                sel.register(ctrl_sock, selectors.EVENT_READ, data="socks_ctrl")
                sel.register(udp_sock, selectors.EVENT_READ, data="socks_udp")
            else:
                ts = socks5_tcp_connect(socks_host, socks_port, kh_ip, kh_port, socks_user, socks_pass, timeout=8.0)
                ts.setblocking(False)
                tcp_sock = ts
                tcp_deframer.buf.clear()
                tcp_tx_queue.clear()
                sel.register(tcp_sock, selectors.EVENT_READ, data="socks_tcp")
            stats["socks_connected"] = True
            stats["socks_state"] = "connected"
            stats["last_error"] = ""
            backoff = 1.0
            next_ping_at = 0.0
        except Exception as e:
            close_carrier(str(e))

    def send_wire(mtype: int, payload: bytes):
        if not stats["socks_connected"]:
            stats["send_errors"] += 1
            return
        wire = codec.seal(mtype, payload)
        now_wall = int(time.time())
        if transport == "socks_udp" and udp_sock is not None and udp_relay is not None:
            try:
                udp_sock.sendto(pack_socks5_udp(kh_ip, kh_port, wire), udp_relay)
                if mtype == MSG_DATA:
                    stats["tx_packets"] += 1
                    stats["tx_bytes"] += len(payload)
                    stats["last_tx_ts"] = now_wall
            except BlockingIOError:
                stats["send_errors"] += 1
            except Exception as e:
                stats["send_errors"] += 1
                close_carrier(f"UDP send error: {e}")
        elif transport == "socks_tcp" and tcp_sock is not None:
            if len(tcp_tx_queue) >= 2048:
                stats["send_errors"] += 1
                return
            frame = pack_tcp_frame(wire)
            tcp_tx_queue.append(frame)
            if mtype == MSG_DATA:
                stats["tx_packets"] += 1
                stats["tx_bytes"] += len(payload)
                stats["last_tx_ts"] = now_wall
            try:
                sel.modify(tcp_sock, selectors.EVENT_READ | selectors.EVENT_WRITE, data="socks_tcp")
            except Exception:
                pass

    def handle_incoming_wire(wire: bytes):
        mtype, pt, err_kind = codec.open(wire, DIR_KH_TO_IR)
        if mtype is None:
            if err_kind == "replay":
                stats["replay_drops"] += 1
            else:
                stats["auth_errors"] += 1
            return
        now_wall = int(time.time())
        stats["rx_packets"] += 1
        stats["rx_bytes"] += len(pt)
        stats["last_rx_ts"] = now_wall
        if mtype == MSG_PONG and len(pt) >= 8:
            sent_ms = struct.unpack("!Q", pt[:8])[0]
            rtt = max(0.1, (time.monotonic_ns() // 1_000_000) - sent_ms)
            stats["last_pong_ts"] = now_wall
            stats["last_ping_rtt_ms"] = round(float(rtt), 1)
            stats["carrier_ok"] = True

    try:
        while not stop:
            now_m = time.monotonic()
            if not stats["socks_connected"] and now_m >= next_reconnect_at:
                try_connect()

            if stats["socks_connected"] and now_m >= next_ping_at:
                ts_ms = time.monotonic_ns() // 1_000_000
                send_wire(MSG_PING, struct.pack("!Q", ts_ms))
                next_ping_at = now_m + 5.0

            if now_m >= next_stats_at:
                now_wall = int(time.time())
                stats["uptime_sec"] = int(now_wall - start_ts)
                if stats["last_pong_ts"] == 0 or (now_wall - stats["last_pong_ts"]) > 18:
                    stats["carrier_ok"] = False
                write_stats_atomic(stats_path, stats)
                next_stats_at = now_m + 2.0

            events = sel.select(timeout=0.5)
            for key, mask in events:
                tag = key.data
                if tag == "tun":
                    for _ in range(64):
                        try:
                            pkt = os.read(tun_fd, 4096)
                        except BlockingIOError:
                            break
                        if not pkt:
                            break
                        if len(pkt) >= 20 and (pkt[0] >> 4) == 4 and len(pkt) <= MAX_PAYLOAD:
                            send_wire(MSG_DATA, pkt)
                elif tag == "socks_ctrl":
                    try:
                        d = ctrl_sock.recv(64)
                        if not d:
                            close_carrier("SOCKS5 TCP control channel closed by proxy")
                    except BlockingIOError:
                        pass
                    except Exception as e:
                        close_carrier(f"SOCKS5 control error: {e}")
                elif tag == "socks_udp":
                    for _ in range(32):
                        try:
                            dgram, _ = udp_sock.recvfrom(4096)
                        except BlockingIOError:
                            break
                        except Exception as e:
                            close_carrier(f"UDP recv error: {e}")
                            break
                        wire = unpack_socks5_udp(dgram)
                        if wire:
                            handle_incoming_wire(wire)
                elif tag == "socks_tcp":
                    if mask & selectors.EVENT_READ:
                        try:
                            chunk = tcp_sock.recv(65536)
                            if not chunk:
                                close_carrier("SOCKS5 TCP tunnel closed by peer/proxy")
                                continue
                            for wire in tcp_deframer.feed(chunk):
                                handle_incoming_wire(wire)
                        except BlockingIOError:
                            pass
                        except Exception as e:
                            close_carrier(f"TCP tunnel recv error: {e}")
                            continue
                    if tcp_sock is not None and (mask & selectors.EVENT_WRITE):
                        while tcp_tx_queue:
                            head = tcp_tx_queue[0]
                            try:
                                n = tcp_sock.send(head)
                                if n == len(head):
                                    tcp_tx_queue.popleft()
                                else:
                                    tcp_tx_queue[0] = head[n:]
                                    break
                            except BlockingIOError:
                                break
                            except Exception as e:
                                close_carrier(f"TCP tunnel send error: {e}")
                                break
                        if tcp_sock is not None and not tcp_tx_queue:
                            try:
                                sel.modify(tcp_sock, selectors.EVENT_READ, data="socks_tcp")
                            except Exception:
                                pass
    finally:
        close_carrier()
        sel.close()
        os.close(tun_fd)
        stats["socks_state"] = "stopped"
        stats["socks_connected"] = False
        stats["carrier_ok"] = False
        write_stats_atomic(stats_path, stats)


def run_foreign(cfg: dict, stats_path: str):
    tun_name = cfg["tun_name"]
    ifname = cfg["ifname"]
    transport = cfg.get("socks_transport", "socks_udp")
    listen_port = int(cfg["kh_port"])
    allowed_vips_bytes = {socket.inet_aton(ip) for ip in cfg["allowed_vips"] if ip}
    allowed_ports = {int(p) for p in cfg["allowed_in_ports"]}
    proto_mode = cfg.get("proto", "both").lower()
    allowed_protos = set()
    if proto_mode in ("tcp", "both"):
        allowed_protos.add(6)
    if proto_mode in ("udp", "both"):
        allowed_protos.add(17)

    codec = WireCodec(cfg["raw_key"], tun_name, DIR_KH_TO_IR)
    tun_fd = open_tun(ifname)
    sel = selectors.DefaultSelector()
    sel.register(tun_fd, selectors.EVENT_READ, data="tun")

    stop = False

    def _on_sig(*_):
        nonlocal stop
        stop = True

    signal.signal(signal.SIGTERM, _on_sig)
    signal.signal(signal.SIGINT, _on_sig)

    start_ts = time.time()
    stats = {
        "role": "foreign",
        "tun_name": tun_name,
        "ifname": ifname,
        "transport": transport,
        "listen_port": listen_port,
        "socks_connected": True,
        "socks_state": "listening",
        "carrier_ok": False,
        "tx_packets": 0,
        "tx_bytes": 0,
        "rx_packets": 0,
        "rx_bytes": 0,
        "injected_packets": 0,
        "injected_bytes": 0,
        "auth_errors": 0,
        "replay_drops": 0,
        "filter_drops": 0,
        "send_errors": 0,
        "reconnects": 0,
        "last_tx_ts": 0,
        "last_rx_ts": 0,
        "last_pong_ts": 0,
        "last_peer": "",
        "last_error": "",
        "uptime_sec": 0,
    }

    udp_srv: Optional[socket.socket] = None
    tcp_srv: Optional[socket.socket] = None
    tcp_clients: Dict[socket.socket, Tuple[StreamDeframer, str]] = {}

    if transport == "socks_udp":
        udp_srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp_srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        udp_srv.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
        udp_srv.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
        udp_srv.bind(("0.0.0.0", listen_port))
        udp_srv.setblocking(False)
        sel.register(udp_srv, selectors.EVENT_READ, data="udp_srv")
    else:
        tcp_srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp_srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        tcp_srv.bind(("0.0.0.0", listen_port))
        tcp_srv.listen(32)
        tcp_srv.setblocking(False)
        sel.register(tcp_srv, selectors.EVENT_READ, data="tcp_srv")

    def process_wire(wire: bytes, reply_fn, peer_desc: str):
        mtype, pt, err_kind = codec.open(wire, DIR_IR_TO_KH)
        if mtype is None:
            if err_kind == "replay":
                stats["replay_drops"] += 1
            else:
                stats["auth_errors"] += 1
            return
        now_wall = int(time.time())
        stats["rx_packets"] += 1
        stats["rx_bytes"] += len(pt)
        stats["last_rx_ts"] = now_wall
        stats["last_peer"] = peer_desc
        stats["carrier_ok"] = True

        if mtype == MSG_PING:
            pong = codec.seal(MSG_PONG, pt[:16])
            try:
                reply_fn(pong)
                stats["tx_packets"] += 1
                stats["tx_bytes"] += len(pong)
                stats["last_tx_ts"] = now_wall
                stats["last_pong_ts"] = now_wall
            except Exception as e:
                stats["send_errors"] += 1
                stats["last_error"] = str(e)[:200]
            return

        if mtype == MSG_DATA:
            ok, reason = validate_ipv4_for_injection(pt, allowed_vips_bytes, allowed_ports, allowed_protos)
            if not ok:
                stats["filter_drops"] += 1
                return
            try:
                os.write(tun_fd, pt)
                stats["injected_packets"] += 1
                stats["injected_bytes"] += len(pt)
            except BlockingIOError:
                stats["send_errors"] += 1
            except Exception as e:
                stats["send_errors"] += 1
                stats["last_error"] = str(e)[:200]

    next_stats_at = 0.0
    try:
        while not stop:
            now_m = time.monotonic()
            if now_m >= next_stats_at:
                now_wall = int(time.time())
                stats["uptime_sec"] = int(now_wall - start_ts)
                if stats["last_rx_ts"] == 0 or (now_wall - stats["last_rx_ts"]) > 20:
                    stats["carrier_ok"] = False
                write_stats_atomic(stats_path, stats)
                next_stats_at = now_m + 2.0

            events = sel.select(timeout=0.5)
            for key, _ in events:
                tag = key.data
                if tag == "tun":
                    # Drain any stray packets kernel tries to send into TUN (DSR replies exit via eth0)
                    for _ in range(32):
                        try:
                            if not os.read(tun_fd, 4096):
                                break
                        except BlockingIOError:
                            break
                elif tag == "udp_srv":
                    for _ in range(64):
                        try:
                            wire, addr = udp_srv.recvfrom(4096)
                        except BlockingIOError:
                            break
                        process_wire(wire, lambda b, a=addr: udp_srv.sendto(b, a), f"{addr[0]}:{addr[1]}")
                elif tag == "tcp_srv":
                    try:
                        cs, addr = tcp_srv.accept()
                        cs.setblocking(False)
                        cs.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                        tcp_clients[cs] = (StreamDeframer(), f"{addr[0]}:{addr[1]}")
                        sel.register(cs, selectors.EVENT_READ, data="tcp_cli")
                        stats["reconnects"] += 1
                    except Exception:
                        pass
                elif tag == "tcp_cli":
                    cs = key.fileobj
                    deframer, pdesc = tcp_clients.get(cs, (None, ""))
                    if deframer is None:
                        continue
                    try:
                        chunk = cs.recv(65536)
                        if not chunk:
                            raise ConnectionError("EOF")
                        for wire in deframer.feed(chunk):
                            process_wire(wire, lambda b, s=cs: s.sendall(pack_tcp_frame(b)), pdesc)
                    except BlockingIOError:
                        pass
                    except Exception:
                        try:
                            sel.unregister(cs)
                        except Exception:
                            pass
                        try:
                            cs.close()
                        except Exception:
                            pass
                        tcp_clients.pop(cs, None)
    finally:
        for cs in list(tcp_clients.keys()):
            try:
                cs.close()
            except Exception:
                pass
        for s in (udp_srv, tcp_srv):
            if s is not None:
                try:
                    s.close()
                except Exception:
                    pass
        sel.close()
        os.close(tun_fd)
        stats["socks_state"] = "stopped"
        stats["carrier_ok"] = False
        write_stats_atomic(stats_path, stats)


def run_socks_test(args) -> int:
    res = {
        "ok": False,
        "socks_host": args.host,
        "socks_port": args.port,
        "auth_ok": False,
        "tcp_connect_ok": None,
        "udp_associate_ok": None,
        "udp_relay": "",
        "latency_ms": None,
        "error": "",
    }
    t0 = time.monotonic()
    try:
        s = socks5_handshake(args.host, args.port, args.user or "", args.password or "", timeout=args.timeout)
        res["latency_ms"] = round((time.monotonic() - t0) * 1000.0, 1)
        res["auth_ok"] = True
        s.close()
    except Exception as e:
        res["error"] = str(e)
        print(json.dumps(res))
        return 1

    if args.test_udp:
        try:
            cs, relay = socks5_udp_associate(args.host, args.port, args.user or "", args.password or "", timeout=args.timeout)
            res["udp_associate_ok"] = True
            res["udp_relay"] = f"{relay[0]}:{relay[1]}"
            cs.close()
        except Exception as e:
            res["udp_associate_ok"] = False
            res["error"] = str(e)

    if args.target_host and args.target_port:
        try:
            ts = socks5_tcp_connect(
                args.host, args.port, args.target_host, args.target_port,
                args.user or "", args.password or "", timeout=args.timeout
            )
            res["tcp_connect_ok"] = True
            ts.close()
        except Exception as e:
            res["tcp_connect_ok"] = False
            res["error"] = str(e)

    ok_checks = [res["auth_ok"]]
    if args.test_udp:
        ok_checks.append(bool(res["udp_associate_ok"]))
    if args.target_host and args.target_port:
        ok_checks.append(bool(res["tcp_connect_ok"]))
    res["ok"] = all(ok_checks)
    print(json.dumps(res))
    return 0 if res["ok"] else 1


def main():
    p = argparse.ArgumentParser(description="Odin Tunnel SOCKS5-to-DSR Carrier Daemon")
    p.add_argument("--config", help="Path to tunnel JSON config")
    p.add_argument("--stats", help="Path to atomic runtime stats JSON")
    p.add_argument("--test-socks", action="store_true", help="Run SOCKS5 connectivity/UDP test")
    p.add_argument("--host", default="")
    p.add_argument("--port", type=int, default=1080)
    p.add_argument("--user", default="")
    p.add_argument("--password", default="")
    p.add_argument("--password-env", default="")
    p.add_argument("--test-udp", action="store_true")
    p.add_argument("--target-host", default="")
    p.add_argument("--target-port", type=int, default=0)
    p.add_argument("--stdin-json", action="store_true")
    p.add_argument("--timeout", type=float, default=6.0)
    args = p.parse_args()

    if args.password_env and not args.password:
        args.password = os.environ.get(args.password_env, "")

    if args.stdin_json:
        try:
            j = json.loads(sys.stdin.read() or "{}")
            args.host = j.get("host", args.host)
            args.port = int(j.get("port", args.port) or 1080)
            args.user = j.get("user", args.user)
            args.password = j.get("password", args.password)
            args.test_udp = bool(j.get("test_udp", args.test_udp))
            args.target_host = j.get("target_host", args.target_host)
            args.target_port = int(j.get("target_port", args.target_port) or 0)
            args.timeout = float(j.get("timeout", args.timeout) or 6.0)
        except Exception as e:
            print(json.dumps({"ok": False, "error": f"Invalid stdin JSON: {e}"}))
            sys.exit(1)

    if args.test_socks:
        sys.exit(run_socks_test(args))

    if not args.config:
        p.error("--config is required in daemon mode")
    cfg = json.loads(Path(args.config).read_text(encoding="utf-8"))
    stats_path = args.stats or f"/run/odin-socksd-{cfg['tun_name']}.json"
    if cfg["role"] == "iran":
        run_iran(cfg, stats_path)
    elif cfg["role"] == "foreign":
        run_foreign(cfg, stats_path)
    else:
        raise ValueError(f"Unsupported role: {cfg['role']}")


if __name__ == "__main__":
    main()
__ODIN_SOCKSD_PY__
    chmod 755 "$SOCKS_BIN"
    return 0
}

ensure_wireguard() {
    install_pkgs wg ip iptables ss
    if ! modprobe wireguard 2>/dev/null; then
        warn "Kernel module 'wireguard' did not load via modprobe. Checking if built-in..."
        if ! ip link add dev wg-test-probe type wireguard 2>/dev/null; then
            err "WireGuard kernel support not available on this kernel ($(uname -r))."
            return 1
        fi
        ip link del dev wg-test-probe 2>/dev/null || true
    fi
    return 0
}

add_amnezia_ppa_https() {
    local codename="$1"
    install_pkgs curl gpg python3 ca-certificates >/dev/null 2>&1 || true

    log "Fetching Amnezia PPA signing key fingerprint via Launchpad HTTPS API..."
    local json_out fp
    json_out="$(smart_curl -fsS "https://api.launchpad.net/1.0/~amnezia/+archive/ubuntu/ppa" 2>/dev/null || true)"
    fp="$(printf '%s' "$json_out" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("signing_key_fingerprint",""))' 2>/dev/null || true)"
    if [[ -z "$fp" || ! "$fp" =~ ^[A-Fa-f0-9]+$ ]]; then
        err "Could not retrieve Amnezia PPA signing key fingerprint from Launchpad API."
        return 1
    fi

    mkdir -p /etc/apt/keyrings
    local tmpkey
    tmpkey="$(mktemp)"
    log "Downloading GPG key (${fp: -8}) over HTTPS..."
    if ! smart_curl -fsS "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x${fp}" -o "$tmpkey"; then
        rm -f "$tmpkey"
        err "Failed to download Amnezia PPA GPG key over HTTPS."
        return 1
    fi

    rm -f /etc/apt/keyrings/amnezia-ppa.gpg
    gpg --dearmor --yes -o /etc/apt/keyrings/amnezia-ppa.gpg "$tmpkey" || { rm -f "$tmpkey"; return 1; }
    rm -f "$tmpkey"
    chmod 644 /etc/apt/keyrings/amnezia-ppa.gpg

    cat > "/etc/apt/sources.list.d/amnezia-ubuntu-ppa-${codename}.list" <<EOF
deb [signed-by=/etc/apt/keyrings/amnezia-ppa.gpg] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu ${codename} main
EOF
    log "Configured Amnezia PPA source list for Ubuntu ${codename}."
    return 0
}

awg_try_load_module() {
    local out=""
    depmod -a >/dev/null 2>&1 || true
    if out="$(modprobe amneziawg 2>&1)"; then
        return 0
    fi
    if [[ "$out" == *"Operation not permitted"* || "$out" == *"Key was rejected"* ]]; then
        err "Kernel rejected 'amneziawg' module signature (Secure Boot is likely enabled)."
        err "Disable Secure Boot or enroll a MOK key for DKMS, or switch to Mode 2 (Advanced GUE)."
        return 2
    fi
    return 1
}

awg_disable_initrd_remake() {
    local target_dir="${1:-}"
    local conf
    if [[ -n "$target_dir" && -f "${target_dir}/dkms.conf" ]]; then
        sed -i '/^REMAKE_INITRD=/d' "${target_dir}/dkms.conf" 2>/dev/null || true
        echo 'REMAKE_INITRD="no"' >> "${target_dir}/dkms.conf"
        return 0
    fi
    for conf in /usr/src/amneziawg-*/dkms.conf; do
        [[ -f "$conf" ]] || continue
        sed -i '/^REMAKE_INITRD=/d' "$conf" 2>/dev/null || true
        echo 'REMAKE_INITRD="no"' >> "$conf"
    done
}

awg_unstick_dpkg_for_current_kernel() {
    if ! command -v dpkg-query >/dev/null 2>&1; then
        return 0
    fi
    # Only unstick dpkg if amneziawg is already working on the active running kernel
    if ! modprobe amneziawg >/dev/null 2>&1; then
        return 1
    fi
    local pkg st needs_fix=0
    for pkg in amneziawg-dkms amneziawg amneziawg-tools; do
        st="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true)"
        if [[ -n "$st" && "$st" != "install ok installed" ]]; then
            needs_fix=1
            break
        fi
    done
    (( needs_fix == 0 )) && return 0

    awg_disable_initrd_remake
    local postinst="/var/lib/dpkg/info/amneziawg-dkms.postinst"
    if [[ -f "$postinst" ]] && ! grep -q "ODIN_SINGLE_KERNEL_GUARD" "$postinst" 2>/dev/null; then
        log "AmneziaWG is active on $(uname -r); unsticking dpkg from secondary unbooted kernels..."
        cp -p "$postinst" "${postinst}.odin-bak" 2>/dev/null || true
        cat > "$postinst" <<'EOF'
#!/bin/sh
# ODIN_SINGLE_KERNEL_GUARD: module already built and loaded for active kernel
set -e
if modprobe amneziawg >/dev/null 2>&1; then
    exit 0
fi
exit 0
EOF
        chmod 755 "$postinst"
    fi
    rm -f /var/crash/amneziawg-dkms.0.crash 2>/dev/null || true
    DEBIAN_FRONTEND=noninteractive dpkg --configure -a >/dev/null 2>&1 || true
    return 0
}

awg_fix_dpkg_if_needed() {
    if ! command -v dpkg-query >/dev/null 2>&1; then
        return 0
    fi
    if modprobe amneziawg >/dev/null 2>&1; then
        awg_unstick_dpkg_for_current_kernel
        return 0
    fi
    return 0
}

awg_find_latest_src_dir() {
    local d latest=""
    while IFS= read -r d; do
        if [[ -n "$d" && -d "$d" && -f "${d}/dkms.conf" ]]; then
            latest="$d"
        fi
    done < <(ls -1d /usr/src/amneziawg-* 2>/dev/null | sort -V || true)
    printf '%s' "$latest"
}

awg_write_compat_515_header() {
    local kbuild_dir="$1"
    local need_td="$2"
    local need_tds="$3"
    local hdr="${kbuild_dir}/compat_515.h"

    {
        echo "#ifndef __ODIN_COMPAT_515_H__"
        echo "#define __ODIN_COMPAT_515_H__"
        echo "#ifndef __ASSEMBLY__"
        echo "#include <linux/version.h>"
        echo "#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 2, 0)"
        echo "#include <linux/types.h>"
        echo "#include <linux/timer.h>"
        if [[ "$need_td" == "1" ]]; then
            echo "#ifndef timer_delete"
            echo "static inline int timer_delete(struct timer_list *timer)"
            echo "{"
            echo "    return del_timer(timer);"
            echo "}"
            echo "#endif"
        fi
        if [[ "$need_tds" == "1" ]]; then
            echo "#ifndef timer_delete_sync"
            echo "static inline int timer_delete_sync(struct timer_list *timer)"
            echo "{"
            echo "    return del_timer_sync(timer);"
            echo "}"
            echo "#endif"
        fi
        echo "#endif"
        echo "#endif"
        echo "#endif"
    } > "$hdr"

    local build_file=""
    if [[ -f "${kbuild_dir}/Kbuild" ]]; then
        build_file="${kbuild_dir}/Kbuild"
    elif [[ -f "${kbuild_dir}/Makefile" ]]; then
        build_file="${kbuild_dir}/Makefile"
    fi

    if [[ -n "$build_file" ]]; then
        if [[ ! -f "${build_file}.odin-bak" ]]; then
            cp -p "$build_file" "${build_file}.odin-bak"
        fi
        if ! grep -q "compat_515.h" "$build_file"; then
            printf '\n# Added by Odin Tunnel for Linux < 6.2 compatibility\nccflags-y += -include $(src)/compat_515.h\n' >> "$build_file"
        fi
        return 0
    fi
    return 1
}

awg_revert_compat_515_header() {
    local kbuild_dir="$1"
    rm -f "${kbuild_dir}/compat_515.h"
    local f
    for f in "${kbuild_dir}/Kbuild" "${kbuild_dir}/Makefile"; do
        if [[ -f "${f}.odin-bak" ]]; then
            cp -pf "${f}.odin-bak" "$f"
        fi
    done
}

awg_rewrite_timer_calls_direct() {
    local kbuild_dir="$1"
    local need_td="$2"
    local need_tds="$3"
    local f modified=0

    while IFS= read -r -d '' f; do
        [[ "$f" == *.odin-bak || "$(basename "$f")" == "compat_515.h" ]] && continue
        if [[ "$need_tds" == "1" ]] && grep -qE '\btimer_delete_sync[[:space:]]*\(' "$f"; then
            [[ -f "${f}.odin-bak" ]] || cp -p "$f" "${f}.odin-bak"
            sed -i -E 's/\btimer_delete_sync[[:space:]]*\(/del_timer_sync(/g' "$f"
            modified=1
        fi
        if [[ "$need_td" == "1" ]] && grep -qE '\btimer_delete[[:space:]]*\(' "$f"; then
            [[ -f "${f}.odin-bak" ]] || cp -p "$f" "${f}.odin-bak"
            sed -i -E 's/\btimer_delete[[:space:]]*\(/del_timer(/g' "$f"
            modified=1
        fi
    done < <(find "$kbuild_dir" -maxdepth 2 -type f \( -name '*.c' -o -name '*.h' \) -print0)

    (( modified == 1 )) && return 0 || return 1
}

awg_try_install_missing_gcc() {
    local make_log="$1"
    [[ -f "$make_log" ]] || return 1
    local missing_gcc=""
    missing_gcc="$(grep -oE 'gcc-[0-9]+' "$make_log" | head -n 1 || true)"
    if [[ -n "$missing_gcc" ]] && ! command -v "$missing_gcc" >/dev/null 2>&1; then
        warn "Kernel build log indicates missing compiler '${missing_gcc}'. Installing it..."
        smart_apt_install "$missing_gcc" && return 0
    fi
    return 1
}

patch_and_rebuild_amneziawg_dkms() {
    local kver src_dir kbuild_dir pkg_name pkg_ver make_log
    kver="$(uname -r)"

    if ! command -v dkms >/dev/null 2>&1; then
        warn "dkms is not installed yet; cannot rebuild AmneziaWG kernel module."
        return 1
    fi

    if [[ ! -d "/lib/modules/${kver}/build" ]]; then
        err "Kernel headers directory not found: /lib/modules/${kver}/build"
        err "Install 'linux-headers-${kver}' or boot into a kernel with available headers."
        return 1
    fi

    src_dir="$(awg_find_latest_src_dir)"
    if [[ -z "$src_dir" ]]; then
        warn "No AmneziaWG DKMS source directory found under /usr/src/amneziawg-*."
        return 1
    fi

    pkg_name="$(sed -n 's/^PACKAGE_NAME="\?\([^"]*\)"\?/\1/p' "${src_dir}/dkms.conf" | head -n 1 || true)"
    pkg_ver="$(sed -n 's/^PACKAGE_VERSION="\?\([^"]*\)"\?/\1/p' "${src_dir}/dkms.conf" | head -n 1 || true)"
    pkg_name="${pkg_name:-amneziawg}"
    pkg_ver="${pkg_ver:-$(basename "$src_dir" | sed 's/^amneziawg-//')}"

    kbuild_dir="$(find "$src_dir" -maxdepth 2 -type f -name 'Kbuild' -printf '%h\n' | head -n 1 || true)"
    if [[ -z "$kbuild_dir" ]]; then
        kbuild_dir="$(find "$src_dir" -maxdepth 2 -type f -name 'Makefile' -printf '%h\n' | head -n 1 || true)"
    fi
    kbuild_dir="${kbuild_dir:-$src_dir}"
    make_log="/var/lib/dkms/${pkg_name}/${pkg_ver}/build/make.log"

    log "Checking AmneziaWG DKMS (${pkg_name}/${pkg_ver}) for active kernel ${kver} only (REMAKE_INITRD=no)..."
    awg_disable_initrd_remake "$src_dir"
    rm -f /var/crash/amneziawg-dkms.0.crash 2>/dev/null || true

    # Ensure module is registered with DKMS
    if ! dkms status "${pkg_name}/${pkg_ver}" 2>/dev/null | grep -q "${pkg_name}"; then
        dkms add -m "$pkg_name" -v "$pkg_ver" >/dev/null 2>&1 || true
    fi

    # Detect Linux < 6.2 missing timer_delete / timer_delete_sync proactively
    local timer_h="/lib/modules/${kver}/build/include/linux/timer.h"
    local need_td="0" need_tds="0"
    if [[ -f "$timer_h" ]]; then
        if ! grep -qE '\btimer_delete[[:space:]]*\(' "$timer_h" && grep -rqE '\btimer_delete[[:space:]]*\(' "$kbuild_dir" --include='*.c' --include='*.h' 2>/dev/null; then
            need_td="1"
        fi
        if ! grep -qE '\btimer_delete_sync[[:space:]]*\(' "$timer_h" && grep -rqE '\btimer_delete_sync[[:space:]]*\(' "$kbuild_dir" --include='*.c' --include='*.h' 2>/dev/null; then
            need_tds="1"
        fi
    fi

    local compat_applied="0"
    if [[ "$need_td" == "1" || "$need_tds" == "1" ]]; then
        log "Detected kernel ${kver} lacking timer_delete/timer_delete_sync; applying compat_515.h patch..."
        if awg_write_compat_515_header "$kbuild_dir" "$need_td" "$need_tds"; then
            compat_applied="1"
        fi
    fi

    # Attempt 1: build and install via DKMS (active kernel only, no initramfs rebuild)
    log "Building ${pkg_name}/${pkg_ver} for kernel ${kver}..."
    if dkms build -m "$pkg_name" -v "$pkg_ver" -k "$kver" --force && \
       dkms install -m "$pkg_name" -v "$pkg_ver" -k "$kver" --force; then
        if awg_try_load_module; then
            awg_unstick_dpkg_for_current_kernel
            return 0
        fi
        return 1
    fi

    # Attempt 2: inspect make.log for missing compiler (gcc-XX) or timer_delete errors
    if [[ -f "$make_log" ]]; then
        if grep -qE "(implicit declaration of function|undeclared).*timer_delete([^_a-zA-Z0-9]|$)" "$make_log"; then
            need_td="1"
        fi
        if grep -qE "(implicit declaration of function|undeclared).*timer_delete_sync([^_a-zA-Z0-9]|$)" "$make_log"; then
            need_tds="1"
        fi

        if awg_try_install_missing_gcc "$make_log"; then
            log "Retrying DKMS build after installing matching GCC version..."
            if dkms build -m "$pkg_name" -v "$pkg_ver" -k "$kver" --force && \
               dkms install -m "$pkg_name" -v "$pkg_ver" -k "$kver" --force; then
                if awg_try_load_module; then
                    awg_unstick_dpkg_for_current_kernel
                    return 0
                fi
                return 1
            fi
        fi

        if [[ "$need_td" == "1" || "$need_tds" == "1" ]]; then
            if [[ "$compat_applied" == "0" ]]; then
                log "Applying compat_515.h patch based on DKMS build log..."
                if awg_write_compat_515_header "$kbuild_dir" "$need_td" "$need_tds"; then
                    compat_applied="1"
                    if dkms build -m "$pkg_name" -v "$pkg_ver" -k "$kver" --force && \
                       dkms install -m "$pkg_name" -v "$pkg_ver" -k "$kver" --force; then
                        if awg_try_load_module; then
                            awg_unstick_dpkg_for_current_kernel
                            return 0
                        fi
                        return 1
                    fi
                fi
            fi

            warn "compat_515.h build failed; retrying with direct timer_delete -> del_timer source patch..."
            awg_revert_compat_515_header "$kbuild_dir"
            if awg_rewrite_timer_calls_direct "$kbuild_dir" "$need_td" "$need_tds"; then
                if dkms build -m "$pkg_name" -v "$pkg_ver" -k "$kver" --force && \
                   dkms install -m "$pkg_name" -v "$pkg_ver" -k "$kver" --force; then
                    if awg_try_load_module; then
                        awg_unstick_dpkg_for_current_kernel
                        return 0
                    fi
                    return 1
                fi
            fi
        fi

        err "DKMS build failed for ${pkg_name}/${pkg_ver}. Last 35 lines of ${make_log}:"
        tail -n 35 "$make_log" >&2 || true
    else
        err "DKMS build failed and make.log was not created (${make_log})."
    fi
    return 1
}

ensure_amneziawg() {
    install_pkgs ip iptables ss curl
    local load_rc=0

    # Fast path: tools and kernel module already work
    if command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1; then
        load_rc=0
        awg_try_load_module || load_rc=$?
        if (( load_rc == 0 )); then
            awg_fix_dpkg_if_needed
            log "AmneziaWG tools and kernel module are ready."
            return 0
        elif (( load_rc == 2 )); then
            return 1
        fi
    fi

    # Recovery path: if DKMS source is already unpacked (e.g. failed prior apt run), try patching & rebuilding first
    if [[ -n "$(awg_find_latest_src_dir)" ]] && [[ -d "/lib/modules/$(uname -r)/build" ]] && command -v dkms >/dev/null 2>&1; then
        log "Found existing AmneziaWG DKMS source; attempting automated patch & rebuild..."
        if patch_and_rebuild_amneziawg_dkms; then
            awg_fix_dpkg_if_needed
            if command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1; then
                log "AmneziaWG recovered and ready!"
                return 0
            fi
        fi
    fi

    log "AmneziaWG not fully installed yet. Starting smart installation (with auto-proxy fallback & DKMS patching)..."
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        source /etc/os-release
        if [[ "${ID:-}" == "ubuntu" ]]; then
            local codename="${VERSION_CODENAME:-$(lsb_release -cs 2>/dev/null || echo "")}"

            if [[ "$PROXY_MODE" == "auto" ]] && proxy_available; then
                if ! probe_url_direct "https://ppa.launchpadcontent.net"; then
                    warn "ppa.launchpadcontent.net is unreachable directly. Activating fallback proxy ($(mask_proxy_url "$FALLBACK_PROXY"))."
                    USE_PROXY_NOW="1"
                fi
            elif [[ "$PROXY_MODE" == "always" ]] && proxy_available; then
                USE_PROXY_NOW="1"
            fi

            if ! grep -rnq "ppa.launchpadcontent.net/amnezia/ppa" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null; then
                log "[1/4] Adding ppa:amnezia/ppa..."
                local ppa_added=0

                if [[ "$USE_PROXY_NOW" == "1" ]]; then
                    if [[ -n "$codename" ]] && add_amnezia_ppa_https "$codename"; then
                        ppa_added=1
                    fi
                fi

                if (( ppa_added == 0 )); then
                    if ! command -v add-apt-repository >/dev/null 2>&1; then
                        smart_apt_update || true
                        smart_apt_install software-properties-common gnupg ca-certificates || true
                    fi
                    if command -v add-apt-repository >/dev/null 2>&1; then
                        if (( USE_PROXY_NOW == 0 )); then
                            if timeout 35 env DEBIAN_FRONTEND=noninteractive add-apt-repository -y ppa:amnezia/ppa; then
                                ppa_added=1
                            elif proxy_available; then
                                warn "Direct add-apt-repository failed/timed out. Retrying via proxy..."
                                USE_PROXY_NOW="1"
                            fi
                        fi
                        if (( ppa_added == 0 )) && [[ "$USE_PROXY_NOW" == "1" ]] && proxy_available; then
                            if timeout 45 run_with_proxy_env "$FALLBACK_PROXY" env DEBIAN_FRONTEND=noninteractive add-apt-repository -y ppa:amnezia/ppa; then
                                ppa_added=1
                            fi
                        fi
                    fi
                fi

                if (( ppa_added == 0 )) && [[ -n "$codename" ]]; then
                    warn "Falling back to direct HTTPS PPA setup (bypassing HKP port 11371)..."
                    add_amnezia_ppa_https "$codename" || true
                fi
            else
                log "[1/4] Amnezia PPA repository already present."
            fi

            log "[2/4] Updating package lists..."
            smart_apt_update 1 || warn "apt-get update reported errors; continuing to package install attempt..."

            log "[3/4] Ensuring build-essential, DKMS & kernel headers for $(uname -r)..."
            smart_apt_install build-essential dkms "linux-headers-$(uname -r)" || \
                warn "Exact kernel headers/build tools for $(uname -r) reported errors; checking existing headers..."

            log "[4/4] Installing amneziawg-tools & fast single-kernel amneziawg-dkms..."
            smart_apt_install amneziawg-tools || true

            # Pre-disable REMAKE_INITRD if source already exists; otherwise unpack & build ONLY for active kernel
            if [[ -z "$(awg_find_latest_src_dir)" ]]; then
                local awg_dl_dir
                awg_dl_dir="$(mktemp -d)"
                log "Downloading amneziawg-dkms package for fast single-kernel build (skipping initramfs & unbooted kernels)..."
                if (cd "$awg_dl_dir" && timeout 90 apt-get download amneziawg-dkms >/dev/null 2>&1) ||                    (proxy_available && cd "$awg_dl_dir" && timeout 90 apt-get -o "Acquire::http::Proxy=${FALLBACK_PROXY}" -o "Acquire::https::Proxy=${FALLBACK_PROXY}" download amneziawg-dkms >/dev/null 2>&1); then
                    local deb_f
                    deb_f="$(ls -1 "${awg_dl_dir}"/amneziawg-dkms_*.deb 2>/dev/null | head -n 1 || true)"
                    if [[ -n "$deb_f" ]]; then
                        dpkg --unpack "$deb_f" >/dev/null 2>&1 || true
                        awg_disable_initrd_remake
                    fi
                else
                    smart_apt_install amneziawg-dkms || true
                fi
                rm -rf "$awg_dl_dir"
            else
                awg_disable_initrd_remake
            fi

            # Build and install strictly for active kernel $(uname -r) with REMAKE_INITRD=no
            load_rc=0
            awg_try_load_module || load_rc=$?
            if (( load_rc != 0 && load_rc != 2 )) && [[ -n "$(awg_find_latest_src_dir)" ]]; then
                log "Building AmneziaWG kernel module for $(uname -r) only..."
                patch_and_rebuild_amneziawg_dkms || true
            fi

            awg_fix_dpkg_if_needed

            # Ensure amneziawg-tools is installed if earlier dpkg halt prevented it
            if ! command -v awg >/dev/null 2>&1 || ! command -v awg-quick >/dev/null 2>&1; then
                smart_apt_install amneziawg-tools || true
            fi
        else
            warn "Automatic PPA installation is tailored for Ubuntu (detected: ${ID:-unknown})."
        fi
    fi

    if ! command -v awg >/dev/null 2>&1 || ! command -v awg-quick >/dev/null 2>&1; then
        err "AmneziaWG installation failed (awg / awg-quick missing)."
        printf 'Manual check:\n'
        printf '  1) Run Menu Option 6 -> Option 1 (Proxy Connectivity Test) to verify Launchpad/PPA reachability.\n'
        printf '  2) Ubuntu manual command:\n'
        printf '     sudo add-apt-repository ppa:amnezia/ppa && sudo apt update && sudo apt install -y amneziawg amneziawg-tools\n'
        printf '  3) Alternatively, choose Mode 2 (Advanced GUE / udp2raw) which works without kernel DKMS.\n'
        return 1
    fi

    if ! awg_try_load_module; then
        if command -v amneziawg-go >/dev/null 2>&1; then
            warn "Kernel module 'amneziawg' unavailable; falling back to userspace 'amneziawg-go'."
            return 0
        fi
        err "awg-tools is installed, but kernel module 'amneziawg' failed to load (and amneziawg-go not found)."
        printf 'Check:\n'
        printf '  - dkms status\n'
        printf '  - ls -la /lib/modules/%s/build\n' "$(uname -r)"
        printf '  - Or switch to Mode 2 (Advanced GUE / udp2raw), which requires no extra kernel module.\n'
        return 1
    fi

    log "AmneziaWG installed and kernel module loaded!"
    return 0
}

install_all_prerequisites() {
    local force="${1:-0}"
    local with_awg="${2:-0}"
    mkdir -p "$STATE_DIR"

    if [[ "$force" != "1" && "$with_awg" != "1" && -f "$DEPS_STAMP" ]]; then
        return 0
    fi

    load_global_prefs
    printf '\n%s=== ODIN TUNNEL v%s -- FAST PREREQUISITES SETUP ===%s\n' "$C_BOLD$C_CYAN" "$APP_VERSION" "$C_RESET"
    if [[ "$with_awg" == "1" ]]; then
        log "Preparing all prerequisites including AmneziaWG kernel module..."
    else
        log "Preparing fast prerequisites (Base, Diagnostics, GUE, udp2raw, WireGuard)..."
    fi

    # Unstick any prior broken amneziawg-dkms dpkg state before running apt
    awg_fix_dpkg_if_needed || true

    # Step 1: Core + Diagnostic + GUE + WireGuard packages in one lightweight batch (--no-install-recommends)
    log "[1/2] Checking core, diagnostic, GUE & WireGuard packages..."
    local -a base_cmds=(ip ss iptables ipvsadm ethtool curl tar python3 tcpdump hping3 wg)
    local -a missing_cmds=()
    local c
    for c in "${base_cmds[@]}"; do
        if ! command -v "$c" >/dev/null 2>&1; then
            missing_cmds+=("$c")
        fi
    done
    if (( ${#missing_cmds[@]} > 0 )); then
        install_pkgs "${missing_cmds[@]}" || warn "Some base packages failed to install; continuing..."
    else
        log "All base, diagnostic, GUE & WireGuard packages are already installed."
    fi

    # Step 2: udp2raw binary for Mode 2 (Advanced GUE)
    log "[2/2] Checking udp2raw binary (Mode 2: Advanced GUE)..."
    if ! ensure_udp2raw; then
        warn "udp2raw download failed (Mode 2 will retry when selected)."
    fi

    # Optional: AmneziaWG (Mode 4) only when explicitly requested via `deps-awg` or when Mode 4 is selected
    if [[ "$with_awg" == "1" ]]; then
        log "[+] Installing AmneziaWG (Mode 4: fast single-kernel build)..."
        if ! ensure_amneziawg; then
            warn "AmneziaWG setup could not complete on this kernel (Modes 1, 2 & 3 remain fully usable)."
        fi
    fi

    # Summary table
    printf '\n%s--- PREREQUISITES READY SUMMARY ---%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    if command -v ip >/dev/null 2>&1 && command -v iptables >/dev/null 2>&1 && command -v ethtool >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && command -v tcpdump >/dev/null 2>&1; then
        printf '  %s[OK]%s        Base & Diagnostics (ip, iptables, ethtool, python3, tcpdump, hping3)\n' "$C_GREEN" "$C_RESET"
    else
        printf '  %s[WARN]%s      Base & Diagnostics (some tools missing)\n' "$C_YELLOW" "$C_RESET"
    fi
    if command -v ipvsadm >/dev/null 2>&1; then
        printf '  %s[OK]%s        Mode 1: Standard GUE (ipvsadm)\n' "$C_GREEN" "$C_RESET"
    else
        printf '  %s[WARN]%s      Mode 1: Standard GUE (ipvsadm missing)\n' "$C_YELLOW" "$C_RESET"
    fi
    if [[ -x "$UDP2RAW_BIN" ]] || command -v udp2raw >/dev/null 2>&1; then
        printf '  %s[OK]%s        Mode 2: Advanced GUE (udp2raw)\n' "$C_GREEN" "$C_RESET"
    else
        printf '  %s[WARN]%s      Mode 2: Advanced GUE (udp2raw missing)\n' "$C_YELLOW" "$C_RESET"
    fi
    if command -v wg >/dev/null 2>&1 && (modprobe wireguard 2>/dev/null || true); then
        printf '  %s[OK]%s        Mode 3: WireGuard DSR (wg)\n' "$C_GREEN" "$C_RESET"
    else
        printf '  %s[WARN]%s      Mode 3: WireGuard DSR (wg missing)\n' "$C_YELLOW" "$C_RESET"
    fi
    if command -v awg >/dev/null 2>&1 && (modprobe amneziawg 2>/dev/null || command -v amneziawg-go >/dev/null 2>&1); then
        printf '  %s[OK]%s        Mode 4: AmneziaWG DSR (awg + module ready)\n' "$C_GREEN" "$C_RESET"
    else
        printf '  %s[ON-DEMAND]%s Mode 4: AmneziaWG DSR (auto-installs when Mode 4 is chosen, or run: odin-tunnel deps-awg)\n' "$C_CYAN" "$C_RESET"
    fi
    printf '%s-----------------------------------%s\n\n' "$C_CYAN" "$C_RESET"

    date +%s > "$DEPS_STAMP" 2>/dev/null || true
    return 0
}

# ==============================================================================
# Configuration Storage & Tokens (ODIN1 Setup Token + ODINT2/ODINT1 Test Token)
# ==============================================================================

reset_tunnel_vars() {
    TUN_NAME="default"
    TUN_SLOT="1"
    TUN_ENABLED="1"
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
    TUN_IR_IP=""
    TUN_KH_IP=""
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
    IR_PRIV=""; IR_PUB=""; KH_PRIV=""; KH_PUB=""; PSK=""
    AWG_JC=""; AWG_JMIN=""; AWG_JMAX=""; AWG_S1=""; AWG_S2=""
    AWG_H1=""; AWG_H2=""; AWG_H3=""; AWG_H4=""
}

save_config() {
    mkdir -p "$TUNNELS_DIR"
    normalize_tun_ports
    set_tunnel_derived_vars
    cat > "$CONF_FILE" <<EOF
TUN_NAME="${TUN_NAME}"
TUN_SLOT="${TUN_SLOT}"
TUN_ENABLED="${TUN_ENABLED}"
ROLE="${ROLE}"
MODE="${MODE}"
IR_IP="${IR_IP}"
EXTRA_IR_IPS="${EXTRA_IR_IPS}"
KH_IP="${KH_IP}"
PORTS="${PORTS}"
PROTO="${PROTO}"
TUN_PORT="${TUN_PORT}"
IR_TUN_PORT="${IR_TUN_PORT}"
KH_TUN_PORT="${KH_TUN_PORT}"
TUN_IR_IP="${TUN_IR_IP}"
TUN_KH_IP="${TUN_KH_IP}"
RAW_PORT="${RAW_PORT}"
RAW_KEY="${RAW_KEY}"
RELAY_IP="${RELAY_IP}"
WS_HOST="${WS_HOST}"
WS_CONNECT_IP="${WS_CONNECT_IP}"
WS_PORT="${WS_PORT}"
WS_PATH="${WS_PATH}"
WS_USE_TLS="${WS_USE_TLS}"
FAKE_IR_IP="${FAKE_IR_IP}"
FAKE_KH_IP="${FAKE_KH_IP}"
SPOOF_CARRIER="${SPOOF_CARRIER}"
SPOOF_DIR="${SPOOF_DIR}"
SOCKS_TRANSPORT="${SOCKS_TRANSPORT}"
SOCKS_HOST="${SOCKS_HOST}"
SOCKS_PORT="${SOCKS_PORT}"
SOCKS_USER="${SOCKS_USER}"
SOCKS_PASS="${SOCKS_PASS}"
MSS="${MSS}"
IFACE="${IFACE}"
HIGH_TRAFFIC_TUNE="${HIGH_TRAFFIC_TUNE}"
DISABLE_OFFLOAD="${DISABLE_OFFLOAD}"
FALLBACK_PROXY="${FALLBACK_PROXY}"
PROXY_MODE="${PROXY_MODE}"
IR_PRIV="${IR_PRIV}"
IR_PUB="${IR_PUB}"
KH_PRIV="${KH_PRIV}"
KH_PUB="${KH_PUB}"
PSK="${PSK}"
AWG_JC="${AWG_JC}"
AWG_JMIN="${AWG_JMIN}"
AWG_JMAX="${AWG_JMAX}"
AWG_S1="${AWG_S1}"
AWG_S2="${AWG_S2}"
AWG_H1="${AWG_H1}"
AWG_H2="${AWG_H2}"
AWG_H3="${AWG_H3}"
AWG_H4="${AWG_H4}"
EOF
    chmod 600 "$CONF_FILE"
    save_global_prefs
}

load_tunnel() {
    local target="${1:-}"
    migrate_legacy_single_conf
    load_global_prefs
    if [[ -z "$target" ]]; then
        target="$(list_tunnel_names | head -n 1 || true)"
    fi
    [[ -n "$target" ]] || return 1
    local cfile
    cfile="$(tunnel_conf_path "$target")"
    [[ -f "$cfile" ]] || return 1

    reset_tunnel_vars
    # shellcheck disable=SC1090
    source "$cfile"
    TUN_NAME="${TUN_NAME:-$target}"
    FALLBACK_PROXY="${ODIN_PROXY:-${FALLBACK_PROXY:-$DEFAULT_FALLBACK_PROXY}}"
    PROXY_MODE="${ODIN_PROXY_MODE:-${PROXY_MODE:-$DEFAULT_PROXY_MODE}}"
    HIGH_TRAFFIC_TUNE="${HIGH_TRAFFIC_TUNE:-on}"
    DISABLE_OFFLOAD="${DISABLE_OFFLOAD:-on}"
    normalize_tun_ports
    set_tunnel_derived_vars
    return 0
}

load_config() {
    load_tunnel "${1:-}"
}

encode_setup_token() {
    normalize_tun_ports
    set_tunnel_derived_vars
    local payload
    payload=$(cat <<EOF
TUN_NAME=${TUN_NAME}
MODE=${MODE}
IR_IP=${IR_IP}
EXTRA_IR_IPS=${EXTRA_IR_IPS}
KH_IP=${KH_IP}
PORTS=${PORTS}
PROTO=${PROTO}
TUN_PORT=${KH_TUN_PORT}
IR_TUN_PORT=${IR_TUN_PORT}
KH_TUN_PORT=${KH_TUN_PORT}
TUN_IR_IP=${TUN_IR_IP}
TUN_KH_IP=${TUN_KH_IP}
RAW_PORT=${RAW_PORT}
RAW_KEY=${RAW_KEY}
RELAY_IP=${RELAY_IP}
WS_HOST=${WS_HOST}
WS_CONNECT_IP=${WS_CONNECT_IP}
WS_PORT=${WS_PORT}
WS_PATH=${WS_PATH}
WS_USE_TLS=${WS_USE_TLS}
FAKE_IR_IP=${FAKE_IR_IP}
FAKE_KH_IP=${FAKE_KH_IP}
SPOOF_CARRIER=${SPOOF_CARRIER}
SPOOF_DIR=${SPOOF_DIR}
SOCKS_TRANSPORT=${SOCKS_TRANSPORT}
MSS=${MSS}
IR_PUB=${IR_PUB}
KH_PRIV=${KH_PRIV}
KH_PUB=${KH_PUB}
PSK=${PSK}
AWG_JC=${AWG_JC}
AWG_JMIN=${AWG_JMIN}
AWG_JMAX=${AWG_JMAX}
AWG_S1=${AWG_S1}
AWG_S2=${AWG_S2}
AWG_H1=${AWG_H1}
AWG_H2=${AWG_H2}
AWG_H3=${AWG_H3}
AWG_H4=${AWG_H4}
EOF
)
    printf 'ODIN1:%s\n' "$(printf '%s' "$payload" | base64 | tr -d '\n')"
}

decode_setup_token() {
    local token="${1// /}"
    token="${token//$'\n'/}"
    token="${token//$'\r'/}"
    local b64=""
    if [[ "$token" == ODIN1:* ]]; then
        b64="${token#ODIN1:}"
    elif [[ "$token" == DSR1:* ]]; then
        b64="${token#DSR1:}"
    else
        return 1
    fi
    local decoded
    decoded="$(printf '%s' "$b64" | base64 -d 2>/dev/null)" || return 1

    TOKEN_TUN_NAME=""
    IR_TUN_PORT=""
    KH_TUN_PORT=""
    TUN_IR_IP=""
    TUN_KH_IP=""
    local line k v
    while IFS= read -r line; do
        [[ -n "$line" && "$line" == *=* ]] || continue
        k="${line%%=*}"
        v="${line#*=}"
        case "$k" in
            TUN_NAME)    TOKEN_TUN_NAME="$v" ;;
            MODE)        MODE="$v" ;;
            IR_IP)       IR_IP="$v" ;;
            EXTRA_IR_IPS) EXTRA_IR_IPS="$v" ;;
            KH_IP)       KH_IP="$v" ;;
            PORTS)       PORTS="$v" ;;
            PROTO)       PROTO="$v" ;;
            TUN_PORT)    TUN_PORT="$v" ;;
            IR_TUN_PORT) IR_TUN_PORT="$v" ;;
            KH_TUN_PORT) KH_TUN_PORT="$v" ;;
            TUN_IR_IP)   TUN_IR_IP="$v" ;;
            TUN_KH_IP)   TUN_KH_IP="$v" ;;
            RAW_PORT)      RAW_PORT="$v" ;;
            RAW_KEY)       RAW_KEY="$v" ;;
            RELAY_IP)      RELAY_IP="$v" ;;
            WS_HOST)       WS_HOST="$v" ;;
            WS_CONNECT_IP) WS_CONNECT_IP="$v" ;;
            WS_PORT)       WS_PORT="$v" ;;
            WS_PATH)       WS_PATH="$v" ;;
            WS_USE_TLS)    WS_USE_TLS="$v" ;;
            FAKE_IR_IP)    FAKE_IR_IP="$v" ;;
            FAKE_KH_IP)    FAKE_KH_IP="$v" ;;
            SPOOF_CARRIER) SPOOF_CARRIER="$v" ;;
            SPOOF_DIR)     SPOOF_DIR="$v" ;;
            SOCKS_TRANSPORT) SOCKS_TRANSPORT="$v" ;;
            MSS)           MSS="$v" ;;
            IR_PUB)      IR_PUB="$v" ;;
            KH_PRIV)     KH_PRIV="$v" ;;
            KH_PUB)      KH_PUB="$v" ;;
            PSK)         PSK="$v" ;;
            AWG_JC)      AWG_JC="$v" ;;
            AWG_JMIN)    AWG_JMIN="$v" ;;
            AWG_JMAX)    AWG_JMAX="$v" ;;
            AWG_S1)      AWG_S1="$v" ;;
            AWG_S2)      AWG_S2="$v" ;;
            AWG_H1)      AWG_H1="$v" ;;
            AWG_H2)      AWG_H2="$v" ;;
            AWG_H3)      AWG_H3="$v" ;;
            AWG_H4)      AWG_H4="$v" ;;
            *)           ;;
        esac
    done <<< "$decoded"

    [[ "$MODE" == "gue" || "$MODE" == "gue_udp2raw" || "$MODE" == "wireguard" || "$MODE" == "amneziawg" || "$MODE" == "gue_wstunnel" || "$MODE" == "amneziawg_wstunnel" || "$MODE" == "gre" || "$MODE" == "ipip" || "$MODE" == "spoof_fakeip" || "$MODE" == "pronet_spoof" || "$MODE" == "socks_dsr" ]] || return 1
    valid_ipv4 "$IR_IP" || return 1
    valid_ipv4 "$KH_IP" || return 1
    valid_ports_list "$PORTS" || return 1
    normalize_tun_ports
    valid_port "$IR_TUN_PORT" || return 1
    valid_port "$KH_TUN_PORT" || return 1
    if [[ -z "$TUN_IR_IP" || -z "$TUN_KH_IP" ]]; then
        TUN_IR_IP="10.66.66.1"
        TUN_KH_IP="10.66.66.2"
    fi
    return 0
}

encode_test_token() {
    local payload
    payload=$(cat <<EOF
IR_IP=${T_IR_IP}
CTRL_PORT=${T_CTRL_PORT}
SPOOF_PORTS=${T_SPOOF_PORTS}
SPORT_PROBE=${T_SPORT_PROBE}
P_GUE=${T_P_GUE}
WG_PAIRS=${T_WG_PAIRS}
AWG_PAIRS=${T_AWG_PAIRS}
P_TCP=${T_P_TCP}
EXTRA_IPS=${T_EXTRA_IPS}
SECRET=${T_SECRET}
EOF
)
    printf 'ODINT3:%s\n' "$(printf '%s' "$payload" | base64 | tr -d '\n')"
}

ports_to_sym_pairs() {
    local raw="${1// /}"
    local -a arr=()
    local out="" p
    IFS=',' read -r -a arr <<< "$raw"
    for p in "${arr[@]}"; do
        if [[ -z "$p" ]]; then continue; fi
        if [[ -z "$out" ]]; then out="${p}:${p}"; else out="${out},${p}:${p}"; fi
    done
    printf '%s' "$out"
}

decode_test_token() {
    local token="${1// /}"
    token="${token//$'\n'/}"
    token="${token//$'\r'/}"
    local b64=""
    T_VER="3"
    if [[ "$token" == ODINT3:* ]]; then
        b64="${token#ODINT3:}"
        T_VER="3"
    elif [[ "$token" == ODINT2:* ]]; then
        b64="${token#ODINT2:}"
        T_VER="2"
    elif [[ "$token" == ODINT1:* ]]; then
        b64="${token#ODINT1:}"
        T_VER="1"
    elif [[ "$token" == DSRT1:* ]]; then
        b64="${token#DSRT1:}"
        T_VER="1"
    else
        return 1
    fi
    local decoded
    decoded="$(printf '%s' "$b64" | base64 -d 2>/dev/null)" || return 1

    T_IR_IP=""; T_CTRL_PORT=""; T_SPOOF_PORTS=""; T_SPORT_PROBE=""
    T_P_GUE=""; T_P_WG=""; T_P_AWG=""; T_WG_PAIRS=""; T_AWG_PAIRS=""
    T_P_TCP=""; T_EXTRA_IPS=""; T_SECRET=""

    local line k v
    while IFS= read -r line; do
        [[ -n "$line" && "$line" == *=* ]] || continue
        k="${line%%=*}"
        v="${line#*=}"
        case "$k" in
            IR_IP)       T_IR_IP="$v" ;;
            CTRL_PORT)   T_CTRL_PORT="$v" ;;
            SPOOF_PORTS) T_SPOOF_PORTS="$v" ;;
            SPOOF_PORT)  if [[ -z "$T_SPOOF_PORTS" ]]; then T_SPOOF_PORTS="$v"; fi ;;
            SPORT_PROBE) T_SPORT_PROBE="$v" ;;
            P_GUE)       T_P_GUE="$v" ;;
            P_WG)        T_P_WG="$v" ;;
            P_AWG)       T_P_AWG="$v" ;;
            WG_PAIRS)    T_WG_PAIRS="$v" ;;
            AWG_PAIRS)   T_AWG_PAIRS="$v" ;;
            P_TCP)       T_P_TCP="$v" ;;
            EXTRA_IPS)   T_EXTRA_IPS="$v" ;;
            SECRET)      T_SECRET="$v" ;;
            *)           ;;
        esac
    done <<< "$decoded"

    if [[ -z "$T_SPORT_PROBE" ]]; then T_SPORT_PROBE="$DEFAULT_TEST_SPORT_PROBE"; fi
    if [[ -z "$T_WG_PAIRS" && -n "$T_P_WG" ]]; then T_WG_PAIRS="$(ports_to_sym_pairs "$T_P_WG")"; fi
    if [[ -z "$T_AWG_PAIRS" && -n "$T_P_AWG" ]]; then T_AWG_PAIRS="$(ports_to_sym_pairs "$T_P_AWG")"; fi
    if [[ -z "$T_P_WG" && -n "$T_WG_PAIRS" ]]; then
        T_P_WG="$(printf '%s' "$T_WG_PAIRS" | tr ',' '\n' | cut -d: -f2 | sort -nu | paste -sd, -)"
    fi
    if [[ -z "$T_P_AWG" && -n "$T_AWG_PAIRS" ]]; then
        T_P_AWG="$(printf '%s' "$T_AWG_PAIRS" | tr ',' '\n' | cut -d: -f2 | sort -nu | paste -sd, -)"
    fi

    valid_ipv4 "$T_IR_IP" || return 1
    valid_port "$T_CTRL_PORT" || return 1
    valid_ports_list "$T_SPOOF_PORTS" || return 1
    valid_ports_list "$T_SPORT_PROBE" || return 1
    valid_ports_list "$T_P_GUE" || return 1
    valid_port_pairs_list "$T_WG_PAIRS" || return 1
    valid_port_pairs_list "$T_AWG_PAIRS" || return 1
    valid_ports_list "$T_P_TCP" || return 1
    valid_ipv4_list "$T_EXTRA_IPS" || return 1
    [[ -n "$T_SECRET" ]] || return 1
    return 0
}

# ==============================================================================
# Sysctl Backup / Restore, Policy Routing & Legacy Migration
# ==============================================================================

backup_sysctl_keys() {
    mkdir -p "$STATE_DIR"
    touch "$SYSCTL_BAK"
    local key val
    for key in "$@"; do
        if grep -q "^${key}=" "$SYSCTL_BAK" 2>/dev/null; then
            continue
        fi
        if val="$(sysctl -n "$key" 2>/dev/null)"; then
            printf '%s=%s\n' "$key" "$val" >> "$SYSCTL_BAK"
        fi
    done
}

restore_sysctl_backup() {
    [[ -f "$SYSCTL_BAK" ]] || return 0
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        sysctl -w "$line" >/dev/null 2>&1 || true
    done < "$SYSCTL_BAK"
    rm -f "$SYSCTL_BAK"
}

clean_ipt_by_tag() {
    local tag="$1"
    local table
    for table in raw mangle nat filter; do
        iptables -w 5 -t "$table" -S 2>/dev/null \
            | grep -E -- "--comment \"?${tag}\"?([[:space:]]|$)" \
            | sed 's/^-A /-D /' \
            | xargs -r -L1 iptables -w 5 -t "$table" 2>/dev/null || true
    done
}

clean_ipt_comment() {
    clean_ipt_by_tag "$IPT_COMMENT"
}

has_local_rule_at_pref() {
    local pref="$1"
    local rules
    rules="$(ip -4 rule show 2>/dev/null || true)"
    grep -qE "^[[:space:]]*${pref}:[[:space:]]+from all lookup (local|255)([[:space:]]|$)" <<< "$rules"
}

lo_has_ipv4() {
    local ip="$1"
    local addrs
    addrs="$(ip -4 addr show dev lo 2>/dev/null || true)"
    grep -qw "${ip}/32" <<< "$addrs"
}

ensure_local_rule_at_1000() {
    if ! has_local_rule_at_pref 1000; then
        ip -4 rule add pref 1000 lookup local 2>/dev/null || true
    fi
    if ! has_local_rule_at_pref 1000; then
        die "Failed to verify priority 1000 local rule; aborting to preserve connectivity."
    fi

    local attempt=0 del_err=""
    while has_local_rule_at_pref 0; do
        attempt=$((attempt + 1))
        if (( attempt > 5 )); then
            err "Rule '0: from all lookup local' is still present after removal attempts!"
            if [[ -n "$del_err" ]]; then err "Last ip rule error: ${del_err}"; fi
            die "Cannot enforce DSR policy routing while rule 0 stays above rule 90/100."
        fi
        del_err="$(ip -4 rule del pref 0 lookup local 2>&1 || true)"
        if has_local_rule_at_pref 0; then
            del_err="$(ip -4 rule del priority 0 2>&1 || true)"
        fi
    done
    ip -4 route flush cache 2>/dev/null || true
    log "Verified policy routing: rule 0 removed and local lookup moved to priority 1000."
}

restore_local_rule_to_0_if_unused() {
    local exclude_name="${1:-}"
    if any_other_tunnel_needs_policy_routing "$exclude_name"; then
        return 0
    fi
    if ! has_local_rule_at_pref 0; then
        ip -4 rule add pref 0 lookup local 2>/dev/null || true
    fi
    ip -4 rule del pref 1000 lookup local 2>/dev/null || true
    ip -4 route flush cache 2>/dev/null || true
}

restore_local_rule_to_0() {
    if ! has_local_rule_at_pref 0; then
        ip -4 rule add pref 0 lookup local 2>/dev/null || true
    fi
    ip -4 rule del pref 90 2>/dev/null || true
    ip -4 rule del pref 100 2>/dev/null || true
    ip -4 rule del pref 1000 lookup local 2>/dev/null || true
    ip -4 route flush table 200 2>/dev/null || true
    ip -4 route flush table 201 2>/dev/null || true
}

cleanup_tunnel_policy_rules() {
    ip -4 rule del pref "$PREF_KH_SPORT" 2>/dev/null || true
    ip -4 rule del pref "$PREF_KH_MARK" 2>/dev/null || true
    ip -4 rule del pref "$PREF_IR_MARK" 2>/dev/null || true
    ip -4 route flush table "$TABLE_KH_OUT" 2>/dev/null || true
    ip -4 route flush table "$TABLE_IR_FWD" 2>/dev/null || true
}

setup_foreign_bypass_route() {
    local proto_hint="$1"
    local sport_hint="$2"
    local gw
    gw="$(detect_gateway "$IFACE")"

    ip -4 route flush table "$TABLE_KH_OUT" 2>/dev/null || true
    if [[ -n "$gw" ]]; then
        ip -4 route replace "${IR_IP}/32" via "$gw" dev "$IFACE" src "$KH_IP" table "$TABLE_KH_OUT" 2>/dev/null \
            || ip -4 route replace "${IR_IP}/32" via "$gw" dev "$IFACE" onlink src "$KH_IP" table "$TABLE_KH_OUT"
    else
        ip -4 route replace "${IR_IP}/32" dev "$IFACE" src "$KH_IP" table "$TABLE_KH_OUT"
    fi

    ip -4 rule del pref "$PREF_KH_SPORT" 2>/dev/null || true
    ip -4 rule del pref "$PREF_KH_MARK" 2>/dev/null || true

    if [[ -n "$proto_hint" && -n "$sport_hint" ]]; then
        ip -4 rule add pref "$PREF_KH_SPORT" to "${IR_IP}/32" ipproto "$proto_hint" sport "$sport_hint" lookup "$TABLE_KH_OUT" 2>/dev/null || true
    fi
    ip -4 rule add pref "$PREF_KH_MARK" fwmark "$MARK_KH_OUT" lookup "$TABLE_KH_OUT"

    ensure_local_rule_at_1000
}

setup_iran_policy_route() {
    local tun_dev="$1"
    ip -4 route flush table "$TABLE_IR_FWD" 2>/dev/null || true
    ip -4 route replace default dev "$tun_dev" table "$TABLE_IR_FWD"

    ip -4 rule del pref "$PREF_IR_MARK" 2>/dev/null || true
    ip -4 rule add pref "$PREF_IR_MARK" fwmark "$MARK_IR_FWD" lookup "$TABLE_IR_FWD"

    ensure_local_rule_at_1000
}

cleanup_legacy_installations() {
    if [[ -f /etc/dsr-gue.conf || -f /etc/systemd/system/dsr-gue.service ]]; then
        warn "Cleaning up legacy dsr-gue.service..."
        if [[ -x /usr/local/sbin/dsr-gue-setup.sh ]]; then
            /usr/local/sbin/dsr-gue-setup.sh uninstall >/dev/null 2>&1 || true
        else
            systemctl disable --now dsr-gue.service >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/dsr-gue.service /etc/dsr-gue.conf
            systemctl daemon-reload >/dev/null 2>&1 || true
            clean_ipt_by_tag "dsr-gue"
        fi
        log "Legacy dsr-gue setup removed."
    fi

    if [[ -f /etc/dsr-tunnel-manager.conf || -f /etc/systemd/system/dsr-tunnel-manager.service ]]; then
        warn "Cleaning up legacy dsr-tunnel-manager.service..."
        if [[ -x /usr/local/sbin/dsr-tunnel-manager.sh ]]; then
            /usr/local/sbin/dsr-tunnel-manager.sh uninstall >/dev/null 2>&1 || true
        else
            systemctl disable --now dsr-tunnel-manager.service dsr-udp2raw.service >/dev/null 2>&1 || true
            rm -f /etc/systemd/system/dsr-tunnel-manager.service /etc/systemd/system/dsr-udp2raw.service /etc/dsr-tunnel-manager.conf
            systemctl daemon-reload >/dev/null 2>&1 || true
            clean_ipt_by_tag "dsr-mgr"
        fi
        log "Legacy dsr-tunnel-manager setup removed."
    fi
}

# ==============================================================================
# Teardown Functions (Per-Tunnel Safe Isolation)
# ==============================================================================

stop_udp2raw_service() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl stop "$UDP2RAW_SERVICE_NAME" >/dev/null 2>&1 || true
        systemctl disable "$UDP2RAW_SERVICE_NAME" >/dev/null 2>&1 || true
        if [[ "$TUN_NAME" == "default" && -f "$LEGACY_UDP2RAW_SERVICE" ]]; then
            systemctl stop odin-udp2raw.service >/dev/null 2>&1 || true
            systemctl disable odin-udp2raw.service >/dev/null 2>&1 || true
            rm -f "$LEGACY_UDP2RAW_SERVICE"
        fi
    fi
    rm -f "$UDP2RAW_SERVICE"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
}

stop_wstunnel_service() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl stop "$WSTUNNEL_SERVICE_NAME" >/dev/null 2>&1 || true
        systemctl disable "$WSTUNNEL_SERVICE_NAME" >/dev/null 2>&1 || true
    fi
    rm -f "$WSTUNNEL_SERVICE"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
}

stop_waterwall_service() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl stop "$WW_SERVICE_NAME" >/dev/null 2>&1 || true
        systemctl disable "$WW_SERVICE_NAME" >/dev/null 2>&1 || true
    fi
    rm -f "$WW_SERVICE"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if [[ -n "${WW_IF:-}" ]] && ip link show dev "$WW_IF" >/dev/null 2>&1; then
        ip link set dev "$WW_IF" down 2>/dev/null || true
        ip link del dev "$WW_IF" 2>/dev/null || true
    fi
    if [[ -n "${TUN_SLOT:-}" ]]; then
        iptables -t filter -S INPUT 2>/dev/null \
            | grep -F "192.0.2.${TUN_SLOT}/32" \
            | sed 's/^-A /-D /' \
            | xargs -r -L1 iptables -t filter 2>/dev/null || true
    fi
}

stop_socksd_service() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl stop "$SOCKS_SERVICE_NAME" >/dev/null 2>&1 || true
        systemctl disable "$SOCKS_SERVICE_NAME" >/dev/null 2>&1 || true
    fi
    rm -f "$SOCKS_SERVICE" "$SOCKS_STATS_JSON" "${SOCKS_STATS_JSON}.tmp"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    if [[ -n "${SOCKS_IF:-}" ]] && ip link show dev "$SOCKS_IF" >/dev/null 2>&1; then
        ip link set dev "$SOCKS_IF" down 2>/dev/null || true
        ip link del dev "$SOCKS_IF" 2>/dev/null || true
    fi
}

stop_wg_interfaces() {
    if [[ -n "$WG_IF" ]] && ip link show dev "$WG_IF" >/dev/null 2>&1; then
        if command -v wg-quick >/dev/null 2>&1 && [[ -f "$WG_CONF" ]]; then
            wg-quick down "$WG_CONF" >/dev/null 2>&1 || ip link del dev "$WG_IF" 2>/dev/null || true
        else
            ip link del dev "$WG_IF" 2>/dev/null || true
        fi
    fi
    if [[ -n "$AWG_IF" ]] && ip link show dev "$AWG_IF" >/dev/null 2>&1; then
        if command -v awg-quick >/dev/null 2>&1 && [[ -f "$AWG_CONF" ]]; then
            awg-quick down "$AWG_CONF" >/dev/null 2>&1 || ip link del dev "$AWG_IF" 2>/dev/null || true
        else
            ip link del dev "$AWG_IF" 2>/dev/null || true
        fi
    fi
    if [[ -n "$GRE_IF" ]] && ip link show dev "$GRE_IF" >/dev/null 2>&1; then
        ip link set dev "$GRE_IF" down 2>/dev/null || true
        ip link del dev "$GRE_IF" 2>/dev/null || true
    fi
    if [[ -n "$IPIP_IF" ]] && ip link show dev "$IPIP_IF" >/dev/null 2>&1; then
        ip link set dev "$IPIP_IF" down 2>/dev/null || true
        ip link del dev "$IPIP_IF" 2>/dev/null || true
    fi
    if [[ -n "$SPF_IF" ]] && ip link show dev "$SPF_IF" >/dev/null 2>&1; then
        ip link set dev "$SPF_IF" down 2>/dev/null || true
        ip link del dev "$SPF_IF" 2>/dev/null || true
    fi
}

teardown_runtime() {
    set_tunnel_derived_vars
    log "Stopping Odin Tunnel [${TUN_NAME}] (slot ${TUN_SLOT})..."
    clean_ipt_by_tag "$IPT_COMMENT"
    if [[ "$TUN_NAME" == "default" ]]; then
        clean_ipt_by_tag "odin-tun"
    fi
    stop_udp2raw_service
    stop_wstunnel_service
    stop_waterwall_service
    stop_socksd_service
    stop_wg_interfaces
    cleanup_tunnel_policy_rules

    if command -v ipvsadm >/dev/null 2>&1 && [[ "$ROLE" == "iran" && -n "$IR_IP" && -n "$PORTS" ]]; then
        local -a plist=()
        local -a vips=()
        IFS=',' read -r -a plist <<< "$PORTS"
        mapfile -t vips < <(get_all_ir_vips)
        local port pin vip p flag
        for vip in "${vips[@]}"; do
            for port in "${plist[@]}"; do
                pin="$(port_spec_in "$port")"
                for p in tcp udp; do
                    flag="-t"
                    [[ "$p" == "udp" ]] && flag="-u"
                    ipvsadm -D "$flag" "${vip}:${pin}" 2>/dev/null || true
                done
            done
        done
    fi

    if [[ "$ROLE" == "foreign" ]]; then
        normalize_tun_ports
        local -a vips=()
        mapfile -t vips < <(get_all_ir_vips)
        local vip
        for vip in "${vips[@]}"; do
            if [[ -n "$vip" ]] && ! other_active_tunnel_uses_vip "$vip" "$TUN_NAME"; then
                if lo_has_ipv4 "$vip"; then
                    ip addr del "${vip}/32" dev lo 2>/dev/null || true
                fi
            fi
        done
        local fp
        for fp in "$TUN_PORT" "$KH_TUN_PORT"; do
            if [[ -n "$fp" ]] && ! other_active_tunnel_uses_fou_port "$fp" "$TUN_NAME"; then
                if ip fou show 2>/dev/null | grep -qE "port ${fp}([[:space:]]|$)"; then
                    ip fou del port "$fp" 2>/dev/null || true
                fi
            fi
        done
    fi

    restore_local_rule_to_0_if_unused "$TUN_NAME"
}

apply_all_tunnels() {
    local count=0 n
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        if load_tunnel "$n"; then
            if [[ "${TUN_ENABLED:-1}" != "1" ]]; then
                log "Skipping disabled tunnel [${n}]."
                continue
            fi
            if [[ "$ROLE" == "iran" ]]; then
                apply_iran
            elif [[ "$ROLE" == "foreign" ]]; then
                apply_foreign
            elif [[ "$ROLE" == "relay" ]]; then
                apply_relay
            fi
            count=$((count + 1))
        fi
    done < <(list_tunnel_names)
    if (( count == 0 )); then
        warn "No enabled tunnels found to apply."
    fi
}

teardown_all_tunnels() {
    local n
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        if load_tunnel "$n"; then
            teardown_runtime
        fi
    done < <(list_tunnel_names)
    clean_ipt_by_tag "odin-tun"
    restore_local_rule_to_0
}

# ==============================================================================
# Apply Functions -- Iran & Foreign (All 4 Modes)
# ==============================================================================

write_udp2raw_service() {
    local exec_cmd="$1"
    cat > "$UDP2RAW_SERVICE" <<EOF
[Unit]
Description=Odin Tunnel [${TUN_NAME}] udp2raw FakeTCP Wrapper
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${exec_cmd}
LimitNOFILE=1048576
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$UDP2RAW_SERVICE_NAME"
    sleep 1
    if ! systemctl is-active --quiet "$UDP2RAW_SERVICE_NAME"; then
        err "${UDP2RAW_SERVICE_NAME} failed to start. Check: journalctl -u ${UDP2RAW_SERVICE_NAME} -n 20"
        return 1
    fi
    return 0
}

write_socksd_service() {
    local role_now="$1"
    ensure_socks_dsr || die "Failed to prepare odin-socksd."
    mkdir -p "${CONF_DIR}/socksd"
    chmod 700 "${CONF_DIR}/socksd"

    local vips_csv
    vips_csv="$(get_all_ir_vips | paste -sd, -)"
    local in_ports_csv=""
    local -a _plist=()
    IFS=',' read -r -a _plist <<< "$PORTS"
    local _pe _pin
    for _pe in "${_plist[@]}"; do
        _pin="$(port_spec_in "$_pe")"
        if [[ -z "$in_ports_csv" ]]; then in_ports_csv="$_pin"; else in_ports_csv="${in_ports_csv},${_pin}"; fi
    done

    local effective_key="${RAW_KEY}"
    if [[ -z "$effective_key" ]]; then
        effective_key="$(rand_hex 32)"
        RAW_KEY="$effective_key"
    fi

    python3 - "$SOCKS_CONF_JSON" "$role_now" "$TUN_NAME" "$SOCKS_IF" "${SOCKS_TRANSPORT:-socks_udp}"         "$SOCKS_HOST" "${SOCKS_PORT:-1080}" "$SOCKS_USER" "$SOCKS_PASS"         "$KH_IP" "$KH_TUN_PORT" "$effective_key" "$vips_csv" "$in_ports_csv" "$PROTO" <<'PYEOF'
import json, os, sys
(cfg_path, role, tun_name, ifname, transport,
 shost, sport, suser, spass,
 kh_ip, kh_port, raw_key, vips_csv, ports_csv, proto) = sys.argv[1:16]
cfg = {
    "role": role,
    "tun_name": tun_name,
    "ifname": ifname,
    "socks_transport": transport if transport in ("socks_udp", "socks_tcp") else "socks_udp",
    "socks_host": shost,
    "socks_port": int(sport or 1080),
    "socks_user": suser,
    "socks_pass": spass,
    "kh_ip": kh_ip,
    "kh_port": int(kh_port or 38443),
    "raw_key": raw_key,
    "allowed_vips": [x.strip() for x in vips_csv.split(",") if x.strip()],
    "allowed_in_ports": sorted({int(x.strip()) for x in ports_csv.split(",") if x.strip()}),
    "proto": proto or "both",
}
with open(cfg_path, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)
os.chmod(cfg_path, 0o600)
PYEOF

    cat > "$SOCKS_SERVICE" <<EOF
[Unit]
Description=Odin Tunnel [${TUN_NAME}] SOCKS5-to-DSR Carrier (${role_now})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 ${SOCKS_BIN} --config ${SOCKS_CONF_JSON} --stats ${SOCKS_STATS_JSON}
LimitNOFILE=1048576
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$SOCKS_SERVICE_NAME"

    local waited=0
    while (( waited < 40 )); do
        if ip link show dev "$SOCKS_IF" >/dev/null 2>&1; then
            break
        fi
        sleep 0.15
        waited=$((waited + 1))
    done
    if ! ip link show dev "$SOCKS_IF" >/dev/null 2>&1; then
        err "${SOCKS_SERVICE_NAME} did not create TUN interface ${SOCKS_IF}. Check: journalctl -u ${SOCKS_SERVICE_NAME} -n 20"
        return 1
    fi
    return 0
}

write_wstunnel_service() {
    local exec_cmd="$1"
    cat > "$WSTUNNEL_SERVICE" <<EOF
[Unit]
Description=Odin Tunnel [${TUN_NAME}] wstunnel WS+TLS Wrapper
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${exec_cmd}
LimitNOFILE=1048576
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$WSTUNNEL_SERVICE_NAME"
    sleep 1
    if ! systemctl is-active --quiet "$WSTUNNEL_SERVICE_NAME"; then
        err "${WSTUNNEL_SERVICE_NAME} failed to start. Check: journalctl -u ${WSTUNNEL_SERVICE_NAME} -n 20"
        return 1
    fi
    return 0
}

write_wg_or_awg_conf() {
    local is_awg="$1"
    local conf_path="$2"
    local priv_key="$3"
    local peer_pub="$4"
    local local_tun_ip="$5"
    local peer_endpoint_ip="$6"
    local mtu="$7"
    local fwmark_line="$8"
    local listen_port="${9:-$TUN_PORT}"
    local endpoint_port="${10:-$TUN_PORT}"

    mkdir -p "$(dirname "$conf_path")"
    {
        echo "[Interface]"
        echo "PrivateKey = ${priv_key}"
        echo "Address = ${local_tun_ip}/${TUN_CIDR}"
        echo "ListenPort = ${listen_port}"
        echo "MTU = ${mtu}"
        echo "Table = off"
        if [[ -n "$fwmark_line" ]]; then
            echo "FwMark = ${fwmark_line}"
        fi
        if [[ "$is_awg" == "1" ]]; then
            echo "Jc = ${AWG_JC}"
            echo "Jmin = ${AWG_JMIN}"
            echo "Jmax = ${AWG_JMAX}"
            echo "S1 = ${AWG_S1}"
            echo "S2 = ${AWG_S2}"
            echo "H1 = ${AWG_H1}"
            echo "H2 = ${AWG_H2}"
            echo "H3 = ${AWG_H3}"
            echo "H4 = ${AWG_H4}"
        fi
        echo ""
        echo "[Peer]"
        echo "PublicKey = ${peer_pub}"
        if [[ -n "$PSK" ]]; then
            echo "PresharedKey = ${PSK}"
        fi
        if [[ -n "${peer_endpoint_ip:-}" ]]; then
            echo "Endpoint = ${peer_endpoint_ip}:${endpoint_port}"
        fi
        echo "AllowedIPs = 0.0.0.0/0"
        if [[ -n "${peer_endpoint_ip:-}" ]]; then
            echo "PersistentKeepalive = 25"
        fi
    } > "$conf_path"
    chmod 600 "$conf_path"
}

bring_up_awg() {
    if modprobe amneziawg 2>/dev/null; then
        awg-quick up "$AWG_CONF"
    elif command -v amneziawg-go >/dev/null 2>&1; then
        WG_QUICK_USERSPACE_IMPLEMENTATION=amneziawg-go awg-quick up "$AWG_CONF"
    else
        die "Neither amneziawg kernel module nor amneziawg-go binary is available."
    fi
}

apply_pronet_spoof_common() {
    local role_now="$1"
    install_pkgs python3 iptables ip ss
    ensure_waterwall || die "WaterWall binary installation failed."

    local ww_dir="${CONF_DIR}/waterwall/${TUN_NAME}"
    mkdir -p "${ww_dir}/logs"
    chmod 700 "$ww_dir"

    backup_sysctl_keys \
        net.ipv4.conf.all.rp_filter \
        net.ipv4.conf.default.rp_filter \
        "net.ipv4.conf.${IFACE}.rp_filter"

    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
    sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
    sysctl -w "net.ipv4.conf.${IFACE}.rp_filter=0" >/dev/null

    local secret_key="${RAW_KEY}"
    if (( ${#secret_key} != 32 )); then
        secret_key="$(printf '%s' "${secret_key}00000000000000000000000000000000" | cut -c1-32)"
    fi

    python3 - "$ww_dir" "$role_now" "$TUN_NAME" "$TUN_SLOT" "$WW_IF" \
        "$IR_IP" "$KH_IP" "$FAKE_IR_IP" "$FAKE_KH_IP" \
        "$TUN_IR_IP" "$TUN_KH_IP" "$PORTS" "$RAW_PORT" "$secret_key" \
        "${SPOOF_DIR:-reverse}" "$IPT_COMMENT" <<'PYEOF'
import json, os, sys
from pathlib import Path

(ww_dir, role, tun_name, slot_s, ww_if,
 ir_ip, kh_ip, fake_ir, fake_kh,
 tun_ir, tun_kh, ports_s, base_port_s, password,
 spoof_dir, ipt_comment) = sys.argv[1:17]

slot = int(slot_s)
base_port = int(base_port_s)
reverse = (spoof_dir == "reverse")
profile = "spoof-reverse" if reverse else "spoof-direct"
ports = [int(p.strip()) for p in ports_s.split(",") if p.strip()]
ww_path = Path(ww_dir)

def node(name, kind, settings=None, nxt=None):
    v = {"name": name, "type": kind, "settings": settings or {}}
    if nxt:
        v["next"] = nxt
    return v

def crypto(pw, salt):
    return {"algorithm": "chacha20-poly1305", "password": pw, "salt": salt, "kdf-iterations": 20000}

def tcp(address, port, source=None, local_backend=False):
    s = {"address": address, "port": port, "nodelay": True,
         "large-recv-buffer": 131072 if local_backend else False,
         "large-send-buffer": False}
    if source:
        s["source-ip"] = source
    return s

def mux_settings(client=False, connections=2):
    s = {
        "parent-write-buffer-pause-threshold": 2097152,
        "parent-write-buffer-resume-threshold": 1572864,
        "parent-write-buffer-limit": 16777216,
        "child-buffer-limit": 134217728,
        "parent-buffer-limit": 268435456,
    }
    if client:
        s.update({"mode": "fixed-connections-count", "per-worker-connections-count": connections})
    return s

if role == "iran":
    own_tun, peer_tun = tun_ir, tun_kh
    own_real, peer_real = ir_ip, kh_ip
    own_spoof, peer_spoof = fake_ir, fake_kh
else:
    own_tun, peer_tun = tun_kh, tun_ir
    own_real, peer_real = kh_ip, ir_ip
    own_spoof, peer_spoof = fake_kh, fake_ir

link_nodes = [
    node("tun", "TunDevice", {
        "device-name": ww_if,
        "device-ip": f"{own_tun}/30",
        "device-mtu": 1280,
        "gso": False,
        "route-table": "off",
    }, "rewrite"),
    node("rewrite", "IpOverrider", {
        "up": {"source-ip": {"ipv4": own_spoof}, "dest-ip": {"ipv4": peer_real}},
        "down": {"source-ip": {"ipv4": peer_tun}, "dest-ip": {"ipv4": own_tun}},
    }, "raw"),
    node("raw", "RawSocket", {
        "capture-filter-mode": "source-ip",
        "capture-ips": [f"192.0.2.{slot}/32"],
        "skip-sysctl": True,
        "dont-capture-protocols": [x for x in range(256) if x != 6],
    }),
]

fw_nodes = []
carrier_ports = []
for i, p in enumerate(ports):
    cport = base_port + i
    carrier_ports.append(cport)
    def n(name, kind, settings=None, nxt=None):
        return node(f"p{i}-{name}", kind, settings, f"p{i}-{nxt}" if nxt else None)
    enc = crypto(password, f"ww-14696-{profile}-{i}")
    if role == "iran":
        user = n("users", "TcpListener", tcp("0.0.0.0", p), "mux")
        mux = n("mux", "MuxClient", mux_settings(True, 2), "app-bridge" if reverse else "enc")
        if not reverse:
            fw_nodes += [
                user, mux,
                n("enc", "EncryptionClient", enc, "out"),
                n("out", "TcpConnector", tcp(tun_kh, cport, tun_ir)),
            ]
        else:
            rev = {"reverse-secret": password, "reverse-secret-length": 640}
            incoming = tcp(tun_ir, cport)
            incoming["whitelist"] = [f"{tun_kh}/32"]
            fw_nodes += [
                user, mux,
                n("app-bridge", "Bridge", {"pair": f"p{i}-reverse-bridge"}),
                n("reverse-bridge", "Bridge", {"pair": f"p{i}-app-bridge"}),
                n("in", "TcpListener", incoming, "enc"),
                n("enc", "EncryptionServer", enc, "reverse"),
                n("reverse", "ReverseServer", rev, "reverse-bridge"),
            ]
    else:
        backend = n("backend", "TcpConnector", tcp("127.0.0.1", p, local_backend=True))
        demux = n("demux", "MuxServer", mux_settings(), "backend")
        if not reverse:
            incoming = tcp(tun_kh, cport)
            incoming["whitelist"] = [f"{tun_ir}/32"]
            fw_nodes += [
                n("in", "TcpListener", incoming, "enc"),
                n("enc", "EncryptionServer", enc, "demux"),
                demux, backend,
            ]
        else:
            rev = {"reverse-secret": password, "reverse-secret-length": 640}
            fw_nodes += [
                n("app-bridge", "Bridge", {"pair": f"p{i}-reverse-bridge"}, "demux"),
                demux, backend,
                n("reverse-bridge", "Bridge", {"pair": f"p{i}-app-bridge"}, "reverse"),
                n("reverse", "ReverseClient", dict(rev, **{"minimum-unused": 4}), "enc"),
                n("enc", "EncryptionClient", enc, "out"),
                n("out", "TcpConnector", tcp(tun_ir, cport, tun_kh)),
            ]

def wjson(fname, obj):
    fp = ww_path / fname
    fp.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")
    os.chmod(fp, 0o600)

wjson("link.json", {"name": f"{tun_name}-{role}-link", "config-version": 100, "nodes": link_nodes})
wjson("forward.json", {"name": f"{tun_name}-{role}-forward", "config-version": 100, "nodes": fw_nodes})
wjson("core.json", {
    "log": {"path": "logs/", "core": {"loglevel": "INFO", "console": True}, "network": {"loglevel": "WARN", "console": True}},
    "misc": {"workers": 2, "ram-profile": "client-larger", "mtu": 1280, "tcp-tune": False, "try-enabling-bbr": False, "splice": False},
    "configs": ["link.json", "forward.json"],
})
wjson("meta.json", {
    "tun_name": tun_name, "role": role, "slot": slot, "ww_if": ww_if,
    "own_real": own_real, "peer_real": peer_real,
    "own_spoof": own_spoof, "peer_spoof": peer_spoof,
    "reverse": reverse, "carrier_ports": carrier_ports,
    "ipt_comment": ipt_comment,
})
PYEOF

    cat > "${ww_dir}/runner.py" <<'PYRUNNER'
#!/usr/bin/env python3
import json, os, shlex, signal, subprocess, sys, time
from pathlib import Path

ww_dir = Path(sys.argv[1])
ww_bin = sys.argv[2]
meta = json.loads((ww_dir / "meta.json").read_text(encoding="utf-8"))

role = meta["role"]
slot = meta["slot"]
ww_if = meta["ww_if"]
own_real = meta["own_real"]
peer_real = meta["peer_real"]
own_spoof = meta["own_spoof"]
peer_spoof = meta["peer_spoof"]
reverse = meta["reverse"]
carrier_ports = meta["carrier_ports"]
comment = meta["ipt_comment"]
server_side = ((role == "iran") == reverse)
testnet_ip = f"192.0.2.{slot}/32"

def run(*cmd, check=False):
    return subprocess.run(cmd, text=True, capture_output=True, check=check)

def table_rules(table, chain):
    prefix = f"-A {chain} "
    return [shlex.split(x) for x in run("iptables-save", "-t", table).stdout.splitlines() if x.startswith(prefix)]

def cleanup_all():
    for table in ("raw", "filter", "nat"):
        out = run("iptables-save", "-t", table).stdout.splitlines()
        for line in out:
            if not line.startswith("-A "):
                continue
            parts = shlex.split(line)
            if "--comment" in parts and parts[parts.index("--comment") + 1] == comment:
                run("iptables", "-w", "5", "-t", table, "-D", *parts[1:])
            elif table in ("raw", "filter") and "-s" in parts and parts[parts.index("-s") + 1] == testnet_ip:
                run("iptables", "-w", "5", "-t", table, "-D", *parts[1:])

def build_dispatch_specs(dispatch_mode, target_val):
    flag = "--dport" if server_side else "--sport"
    specs = []
    for cp in carrier_ports:
        base = [
            "-s", f"{peer_spoof}/32", "-d", f"{own_real}/32",
            "-p", "tcp", flag, str(cp),
            "-m", "comment", "--comment", comment,
        ]
        if dispatch_mode == "raw_chain":
            specs.append(base + ["-j", target_val])
        else:
            specs.append(base + ["-j", "NFQUEUE", "--queue-num", str(target_val), "--queue-bypass"])
    return specs

def build_nat_specs():
    flag = "--sport" if server_side else "--dport"
    specs = []
    for cp in carrier_ports:
        specs.append([
            "-s", f"{own_spoof}/32", "-d", f"{peer_real}/32",
            "-p", "tcp", flag, str(cp),
            "-m", "comment", "--comment", comment,
            "-j", "ACCEPT"
        ])
    return specs

def ensure_dispatch(dispatch_mode, target_val):
    table = "raw" if dispatch_mode == "raw_chain" else "filter"
    chain = "PREROUTING" if dispatch_mode == "raw_chain" else "INPUT"
    for spec in build_dispatch_specs(dispatch_mode, target_val):
        if run("iptables", "-w", "5", "-t", table, "-C", chain, *spec).returncode != 0:
            run("iptables", "-w", "5", "-t", table, "-I", chain, "1", *spec)

stop = False
def on_sig(*_):
    global stop
    stop = True

signal.signal(signal.SIGTERM, on_sig)
signal.signal(signal.SIGINT, on_sig)

cleanup_all()
for nspec in build_nat_specs():
    run("iptables", "-w", "5", "-t", "nat", "-I", "POSTROUTING", "1", *nspec)

old_raw = table_rules("raw", "PREROUTING")
old_flt = table_rules("filter", "INPUT")
proc = subprocess.Popen([ww_bin], cwd=str(ww_dir))
dispatch_mode = None
target_val = None

try:
    deadline = time.monotonic() + 25.0
    while time.monotonic() < deadline and not stop:
        if proc.poll() is not None:
            sys.exit(proc.returncode or 1)
        if run("ip", "-4", "addr", "show", ww_if).returncode == 0:
            v6 = Path(f"/proc/sys/net/ipv6/conf/{ww_if}/disable_ipv6")
            if v6.exists():
                try:
                    v6.write_text("1")
                except OSError:
                    pass
            # WaterWall v1.6.4+: raw PREROUTING -s 192.0.2.<slot>/32 ... -j WWCAP_<hash>
            cur_raw = table_rules("raw", "PREROUTING")
            for r in cur_raw:
                if "-s" in r and r[r.index("-s") + 1] == testnet_ip and "-j" in r:
                    jt = r[r.index("-j") + 1]
                    if jt.startswith("WWCAP_"):
                        dispatch_mode = "raw_chain"
                        target_val = jt
                        break
            # WaterWall v1.46.96 (legacy pronet): filter INPUT -s 192.0.2.<slot>/32 ... --queue-num N
            if dispatch_mode is None:
                cur_flt = table_rules("filter", "INPUT")
                for r in cur_flt:
                    if "--queue-num" in r and "-s" in r and r[r.index("-s") + 1] == testnet_ip:
                        dispatch_mode = "filter_nfq"
                        target_val = r[r.index("--queue-num") + 1]
                        break
            if dispatch_mode is not None:
                ensure_dispatch(dispatch_mode, target_val)
                print(f"[INFO] ProNet/WaterWall {ww_if} active ({dispatch_mode}={target_val}, dir={'reverse' if reverse else 'direct'})", flush=True)
                break
        time.sleep(0.15)

    if dispatch_mode is None and not stop:
        print("[ERROR] Timed out waiting for WaterWall TUN/NFQUEUE initialization.", file=sys.stderr, flush=True)
        sys.exit(1)

    next_check = time.monotonic() + 10.0
    while not stop and proc.poll() is None:
        time.sleep(0.25)
        if time.monotonic() >= next_check:
            ensure_dispatch(dispatch_mode, target_val)
            next_check = time.monotonic() + 10.0
finally:
    if proc and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    cleanup_all()
PYRUNNER
    chmod 700 "${ww_dir}/runner.py"

    cat > "$WW_SERVICE" <<EOF
[Unit]
Description=Odin Tunnel [${TUN_NAME}] ProNet/WaterWall TCP IP-Spoofing (${role_now})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 ${ww_dir}/runner.py ${ww_dir} ${WW_BIN}
LimitNOFILE=1048576
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now "$WW_SERVICE_NAME"
    sleep 2
    if ! systemctl is-active --quiet "$WW_SERVICE_NAME"; then
        err "${WW_SERVICE_NAME} failed to start. Check: journalctl -u ${WW_SERVICE_NAME} -n 25"
        return 1
    fi
    return 0
}

apply_iran() {
    install_pkgs iptables ip ss
    normalize_tun_ports
    set_tunnel_derived_vars
    if [[ -z "$IFACE" ]]; then
        IFACE="$(detect_iface)"
    fi
    [[ -n "$IFACE" ]] || die "Could not detect main network interface."

    teardown_runtime

    local -a plist=()
    IFS=',' read -r -a plist <<< "$PORTS"
    local -a vips=()
    mapfile -t vips < <(get_all_ir_vips)
    local -a protos=()
    IFS=' ' read -r -a protos <<< "$(get_protos)"
    local port pin vip p flag

    local target_hop="${RELAY_IP:-$KH_IP}"

    case "$MODE" in
        gue|gue_udp2raw|gue_wstunnel)
            install_pkgs ipvsadm
            modprobe ip_vs || die "Failed to load kernel module: ip_vs"
            modprobe ip_vs_rr || die "Failed to load kernel module: ip_vs_rr"

            backup_sysctl_keys \
                net.ipv4.ip_forward \
                net.ipv4.vs.conntrack \
                net.ipv4.conf.all.route_localnet \
                "net.ipv4.conf.${IFACE}.route_localnet"

            sysctl -w net.ipv4.ip_forward=1 >/dev/null
            if [[ -e /proc/sys/net/ipv4/vs/conntrack ]]; then
                sysctl -w net.ipv4.vs.conntrack=0 >/dev/null
            fi

            if [[ "$MODE" == "gue_udp2raw" ]]; then
                ensure_udp2raw || die "udp2raw setup failed."
                sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null
                sysctl -w "net.ipv4.conf.${IFACE}.route_localnet=1" >/dev/null

                iptables -t nat -I OUTPUT 1 -d "$target_hop" -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "127.0.0.1:${TUN_PORT}"
                iptables -I INPUT 1 -i lo -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I OUTPUT 1 -d "$target_hop" -p tcp --dport "$RAW_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT

                write_udp2raw_service "${UDP2RAW_BIN} -c -l 127.0.0.1:${TUN_PORT} -r ${target_hop}:${RAW_PORT} -k ${RAW_KEY} --raw-mode faketcp --cipher-mode aes128cbc --auth-mode hmac_sha1 -a"
            elif [[ "$MODE" == "gue_wstunnel" ]]; then
                ensure_wstunnel || die "wstunnel setup failed."
                sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null
                sysctl -w "net.ipv4.conf.${IFACE}.route_localnet=1" >/dev/null

                iptables -t nat -I OUTPUT 1 -d "$target_hop" -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "127.0.0.1:${TUN_PORT}"
                iptables -I INPUT 1 -i lo -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT

                local ws_scheme="wss"
                if [[ "${WS_USE_TLS:-on}" != "on" ]]; then ws_scheme="ws"; fi
                local ws_dest="${WS_CONNECT_IP:-${WS_HOST:-$target_hop}}"
                local ws_cmd="${WSTUNNEL_BIN} client -L udp://127.0.0.1:${TUN_PORT}:127.0.0.1:${TUN_PORT}?timeout_sec=0"
                if [[ -n "${WS_PATH:-}" ]]; then
                    ws_cmd="${ws_cmd} --http-upgrade-path-prefix ${WS_PATH}"
                fi
                if [[ -n "${WS_HOST:-}" ]]; then
                    ws_cmd="${ws_cmd} -H Host:${WS_HOST}"
                    if [[ "$ws_scheme" == "wss" ]]; then
                        ws_cmd="${ws_cmd} --tls-sni-override ${WS_HOST}"
                    fi
                fi
                ws_cmd="${ws_cmd} ${ws_scheme}://${ws_dest}:${WS_PORT:-443}"
                write_wstunnel_service "$ws_cmd"
            else
                iptables -I OUTPUT 1 -d "$target_hop" -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
            fi

            for vip in "${vips[@]}"; do
                for port in "${plist[@]}"; do
                    pin="$(port_spec_in "$port")"
                    for p in "${protos[@]}"; do
                        flag="-t"
                        [[ "$p" == "udp" ]] && flag="-u"

                        iptables -w 5 -t raw -I PREROUTING 1 -d "$vip" -p "$p" --dport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j CT --notrack
                        iptables -w 5 -t raw -I OUTPUT 1 -s "$vip" -p "$p" --sport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j CT --notrack
                        iptables -w 5 -I INPUT 1 -d "$vip" -p "$p" --dport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j ACCEPT

                        ipvsadm -D "$flag" "${vip}:${pin}" 2>/dev/null || true
                        ipvsadm -A "$flag" "${vip}:${pin}" -s rr
                        ipvsadm -a "$flag" "${vip}:${pin}" -r "${target_hop}:${pin}" -i --tun-type gue --tun-port "$TUN_PORT" \
                            || die "ipvsadm GUE tunneling failed (requires Linux kernel >= 5.2)."
                    done
                done
            done
            ;;

        wireguard|amneziawg|amneziawg_wstunnel)
            local tun_dev mtu is_awg conf_path ep_ip="$target_hop"
            if [[ "$MODE" == "wireguard" ]]; then
                ensure_wireguard || die "WireGuard prerequisites missing."
                tun_dev="$WG_IF"; mtu="1380"; is_awg="0"; conf_path="$WG_CONF"
            else
                ensure_amneziawg || die "AmneziaWG prerequisites missing."
                tun_dev="$AWG_IF"; mtu="1340"; is_awg="1"; conf_path="$AWG_CONF"
            fi

            if [[ "$MODE" == "amneziawg_wstunnel" ]]; then
                ensure_wstunnel || die "wstunnel setup failed."
                ep_ip="127.0.0.1"
                local ws_scheme="wss"
                if [[ "${WS_USE_TLS:-on}" != "on" ]]; then ws_scheme="ws"; fi
                local ws_dest="${WS_CONNECT_IP:-${WS_HOST:-$target_hop}}"
                local ws_cmd="${WSTUNNEL_BIN} client -L udp://127.0.0.1:${KH_TUN_PORT}:127.0.0.1:${KH_TUN_PORT}?timeout_sec=0"
                if [[ -n "${WS_PATH:-}" ]]; then
                    ws_cmd="${ws_cmd} --http-upgrade-path-prefix ${WS_PATH}"
                fi
                if [[ -n "${WS_HOST:-}" ]]; then
                    ws_cmd="${ws_cmd} -H Host:${WS_HOST}"
                    if [[ "$ws_scheme" == "wss" ]]; then
                        ws_cmd="${ws_cmd} --tls-sni-override ${WS_HOST}"
                    fi
                fi
                ws_cmd="${ws_cmd} ${ws_scheme}://${ws_dest}:${WS_PORT:-443}"
                write_wstunnel_service "$ws_cmd"
            fi

            write_wg_or_awg_conf "$is_awg" "$conf_path" "$IR_PRIV" "$KH_PUB" "$TUN_IR_IP" "$ep_ip" "$mtu" "" "$IR_TUN_PORT" "$KH_TUN_PORT"

            if [[ "$is_awg" == "0" ]]; then
                wg-quick up "$conf_path"
            else
                bring_up_awg
            fi

            backup_sysctl_keys \
                net.ipv4.ip_forward \
                net.ipv4.conf.all.rp_filter \
                net.ipv4.conf.default.rp_filter \
                "net.ipv4.conf.${IFACE}.rp_filter" \
                "net.ipv4.conf.${tun_dev}.rp_filter"

            sysctl -w net.ipv4.ip_forward=1 >/dev/null
            sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
            sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
            sysctl -w "net.ipv4.conf.${IFACE}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${tun_dev}.rp_filter=0" >/dev/null

            if [[ "$MODE" == "amneziawg_wstunnel" ]]; then
                iptables -I INPUT 1 -i lo -p udp --dport "$IR_TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I INPUT 1 -i lo -p udp --dport "$KH_TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
            else
                iptables -I INPUT 1 -p udp -s "$target_hop" --dport "$IR_TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I OUTPUT 1 -p udp -d "$target_hop" --dport "$KH_TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
            fi

            for vip in "${vips[@]}"; do
                for port in "${plist[@]}"; do
                    pin="$(port_spec_in "$port")"
                    for p in "${protos[@]}"; do
                        iptables -w 5 -t raw -I PREROUTING 1 -i "$IFACE" -d "$vip" -p "$p" --dport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j CT --notrack
                        iptables -w 5 -t mangle -I PREROUTING 1 -i "$IFACE" -d "$vip" -p "$p" --dport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_IR_FWD"
                        iptables -w 5 -I FORWARD 1 -i "$IFACE" -o "$tun_dev" -d "$vip" -p "$p" --dport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j ACCEPT
                    done
                done
            done

            setup_iran_policy_route "$tun_dev"
            ;;

        gre|ipip)
            local tun_dev ip_proto kmod mtu
            if [[ "$MODE" == "gre" ]]; then
                tun_dev="$GRE_IF"; ip_proto="47"; kmod="ip_gre"; mtu="1450"
            else
                tun_dev="$IPIP_IF"; ip_proto="4"; kmod="ipip"; mtu="1460"
            fi
            modprobe "$kmod" || die "Failed to load kernel module: ${kmod}"
            ip link del dev "$tun_dev" 2>/dev/null || true
            ip link add "$tun_dev" type "$MODE" local "$IR_IP" remote "$target_hop" ttl 255                 || die "Failed to create ${MODE^^} interface ${tun_dev}."
            ip addr add "${TUN_IR_IP}/${TUN_CIDR}" dev "$tun_dev"
            ip link set dev "$tun_dev" mtu "$mtu" up

            backup_sysctl_keys                 net.ipv4.ip_forward                 net.ipv4.conf.all.rp_filter                 net.ipv4.conf.default.rp_filter                 "net.ipv4.conf.${IFACE}.rp_filter"                 "net.ipv4.conf.${tun_dev}.rp_filter"

            sysctl -w net.ipv4.ip_forward=1 >/dev/null
            sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
            sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
            sysctl -w "net.ipv4.conf.${IFACE}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${tun_dev}.rp_filter=0" >/dev/null

            iptables -I INPUT 1 -p "$ip_proto" -s "$target_hop"                 -m comment --comment "$IPT_COMMENT" -j ACCEPT
            iptables -I OUTPUT 1 -p "$ip_proto" -d "$target_hop"                 -m comment --comment "$IPT_COMMENT" -j ACCEPT

            for vip in "${vips[@]}"; do
                for port in "${plist[@]}"; do
                    pin="$(port_spec_in "$port")"
                    for p in "${protos[@]}"; do
                        iptables -w 5 -t raw -I PREROUTING 1 -i "$IFACE" -d "$vip" -p "$p" --dport "$pin" -m comment --comment "$IPT_COMMENT" -j CT --notrack
                        iptables -w 5 -t mangle -I PREROUTING 1 -i "$IFACE" -d "$vip" -p "$p" --dport "$pin" -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_IR_FWD"
                        iptables -w 5 -I FORWARD 1 -i "$IFACE" -o "$tun_dev" -d "$vip" -p "$p" --dport "$pin" -m comment --comment "$IPT_COMMENT" -j ACCEPT
                    done
                done
            done

            setup_iran_policy_route "$tun_dev"
            ;;

        spoof_fakeip)
            local tun_dev="$SPF_IF" carrier="${SPOOF_CARRIER:-gre}" ip_proto kmod mtu break_spf_ir=0
            local f_ir="${FAKE_IR_IP:-$IR_IP}" f_kh="${FAKE_KH_IP:-$target_hop}"
            if [[ "$carrier" == "faketcp" ]]; then
                install_pkgs ipvsadm
                ensure_udp2raw || die "udp2raw setup failed."
                modprobe ip_vs || die "Failed to load kernel module: ip_vs"
                modprobe ip_vs_rr || die "Failed to load kernel module: ip_vs_rr"

                backup_sysctl_keys                     net.ipv4.ip_forward                     net.ipv4.vs.conntrack                     net.ipv4.conf.all.route_localnet                     "net.ipv4.conf.${IFACE}.route_localnet"

                sysctl -w net.ipv4.ip_forward=1 >/dev/null
                if [[ -e /proc/sys/net/ipv4/vs/conntrack ]]; then
                    sysctl -w net.ipv4.vs.conntrack=0 >/dev/null
                fi
                sysctl -w net.ipv4.conf.all.route_localnet=1 >/dev/null
                sysctl -w "net.ipv4.conf.${IFACE}.route_localnet=1" >/dev/null

                # Redirect local GUE UDP to local udp2raw client
                iptables -t nat -I OUTPUT 1 -d "$target_hop" -p udp --dport "$TUN_PORT"                     -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "127.0.0.1:${TUN_PORT}"
                iptables -I INPUT 1 -i lo -p udp --dport "$TUN_PORT"                     -m comment --comment "$IPT_COMMENT" -j ACCEPT

                # Two-way Fake-IP Spoofing on outer FakeTCP: (IR_IP -> FAKE_KH_IP:RAW_PORT) => (FAKE_IR_IP -> target_hop:RAW_PORT)
                if [[ "$f_kh" != "$target_hop" ]]; then
                    iptables -t nat -I OUTPUT 1 -s "$IR_IP" -d "$f_kh" -p tcp --dport "$RAW_PORT"                         -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "${target_hop}:${RAW_PORT}"
                fi
                if [[ "$f_ir" != "$IR_IP" ]]; then
                    iptables -t nat -I POSTROUTING 1 -o "$IFACE" -d "$target_hop" -p tcp --dport "$RAW_PORT"                         -m comment --comment "$IPT_COMMENT" -j SNAT --to-source "$f_ir"
                fi
                iptables -I OUTPUT 1 -d "$target_hop" -p tcp --dport "$RAW_PORT"                     -m comment --comment "$IPT_COMMENT" -j ACCEPT

                if command -v ethtool >/dev/null 2>&1; then
                    ethtool -K "$IFACE" tx off gso off tso off >/dev/null 2>&1 || true
                fi

                write_udp2raw_service "${UDP2RAW_BIN} -c -l 127.0.0.1:${TUN_PORT} -r ${f_kh}:${RAW_PORT} -k ${RAW_KEY} --raw-mode faketcp --cipher-mode aes128cbc --auth-mode hmac_sha1 -a"

                for port in "${plist[@]}"; do
                    for p in "${protos[@]}"; do
                        flag="-t"
                        [[ "$p" == "udp" ]] && flag="-u"

                        iptables -t raw -I PREROUTING 1 -d "$IR_IP" -p "$p" --dport "$port"                             -m comment --comment "$IPT_COMMENT" -j CT --notrack
                        iptables -t raw -I OUTPUT 1 -s "$IR_IP" -p "$p" --sport "$port"                             -m comment --comment "$IPT_COMMENT" -j CT --notrack
                        iptables -I INPUT 1 -d "$IR_IP" -p "$p" --dport "$port"                             -m comment --comment "$IPT_COMMENT" -j ACCEPT

                        ipvsadm -D "$flag" "${IR_IP}:${port}" 2>/dev/null || true
                        ipvsadm -A "$flag" "${IR_IP}:${port}" -s rr
                        ipvsadm -a "$flag" "${IR_IP}:${port}" -r "${target_hop}:${port}" -i --tun-type gue --tun-port "$TUN_PORT"                             || die "ipvsadm GUE tunneling failed (requires Linux kernel >= 5.2)."
                    done
                done
                break_spf_ir=1
            elif [[ "$carrier" == "ipip" ]]; then
                ip_proto="4"; kmod="ipip"; mtu="1460"
            else
                carrier="gre"; ip_proto="47"; kmod="ip_gre"; mtu="1450"
            fi
            if [[ "$break_spf_ir" == "0" ]]; then
            modprobe "$kmod" || die "Failed to load kernel module: ${kmod}"
            ip link del dev "$tun_dev" 2>/dev/null || true
            # Receive packets from Foreign with spoofed src=FAKE_KH_IP -> dst=IR_IP
            ip link add "$tun_dev" type "$carrier" local "$IR_IP" remote "$f_kh" ttl 255                 || die "Failed to create Fake-IP ${carrier^^} interface ${tun_dev}."
            ip addr add "${TUN_IR_IP}/${TUN_CIDR}" dev "$tun_dev"
            ip link set dev "$tun_dev" mtu "$mtu" up

            backup_sysctl_keys                 net.ipv4.ip_forward                 net.ipv4.conf.all.rp_filter                 net.ipv4.conf.default.rp_filter                 "net.ipv4.conf.${IFACE}.rp_filter"                 "net.ipv4.conf.${tun_dev}.rp_filter"

            sysctl -w net.ipv4.ip_forward=1 >/dev/null
            sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
            sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
            sysctl -w "net.ipv4.conf.${IFACE}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${tun_dev}.rp_filter=0" >/dev/null

            # Rewrite outer TX packet: (IR_IP -> FAKE_KH_IP) => (FAKE_IR_IP -> target_hop)
            if [[ "$f_kh" != "$target_hop" ]]; then
                iptables -t nat -I OUTPUT 1 -s "$IR_IP" -d "$f_kh" -p "$ip_proto"                     -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "$target_hop"
            fi
            if [[ "$f_ir" != "$IR_IP" ]]; then
                iptables -t nat -I POSTROUTING 1 -o "$IFACE" -d "$target_hop" -p "$ip_proto"                     -m comment --comment "$IPT_COMMENT" -j SNAT --to-source "$f_ir"
            fi
            iptables -I INPUT 1 -p "$ip_proto" -s "$f_kh"                 -m comment --comment "$IPT_COMMENT" -j ACCEPT
            iptables -I OUTPUT 1 -p "$ip_proto" -d "$target_hop"                 -m comment --comment "$IPT_COMMENT" -j ACCEPT

            for vip in "${vips[@]}"; do
                for port in "${plist[@]}"; do
                    pin="$(port_spec_in "$port")"
                    for p in "${protos[@]}"; do
                        iptables -w 5 -t raw -I PREROUTING 1 -i "$IFACE" -d "$vip" -p "$p" --dport "$pin" -m comment --comment "$IPT_COMMENT" -j CT --notrack
                        iptables -w 5 -t mangle -I PREROUTING 1 -i "$IFACE" -d "$vip" -p "$p" --dport "$pin" -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_IR_FWD"
                        iptables -w 5 -I FORWARD 1 -i "$IFACE" -o "$tun_dev" -d "$vip" -p "$p" --dport "$pin" -m comment --comment "$IPT_COMMENT" -j ACCEPT
                    done
                done
            done

            if command -v ethtool >/dev/null 2>&1; then
                ethtool -K "$IFACE" tx off gso off tso off >/dev/null 2>&1 || true
            fi

            setup_iran_policy_route "$tun_dev"
            fi
            ;;

        pronet_spoof)
            apply_pronet_spoof_common "iran"
            ;;

        socks_dsr)
            [[ -n "${SOCKS_HOST:-}" ]] || die "SOCKS_HOST must be configured for socks_dsr mode."
            write_socksd_service "iran" || die "Failed to start odin-socksd on Iran."

            ip addr replace "${TUN_IR_IP}/${TUN_CIDR}" dev "$SOCKS_IF"
            ip link set dev "$SOCKS_IF" mtu 1340 txqueuelen 5000 up

            backup_sysctl_keys \
                net.ipv4.ip_forward \
                net.ipv4.conf.all.rp_filter \
                net.ipv4.conf.default.rp_filter \
                "net.ipv4.conf.${IFACE}.rp_filter" \
                "net.ipv4.conf.${SOCKS_IF}.rp_filter"

            sysctl -w net.ipv4.ip_forward=1 >/dev/null
            sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
            sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
            sysctl -w "net.ipv4.conf.${IFACE}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${SOCKS_IF}.rp_filter=0" >/dev/null

            for vip in "${vips[@]}"; do
                for port in "${plist[@]}"; do
                    pin="$(port_spec_in "$port")"
                    for p in "${protos[@]}"; do
                        iptables -w 5 -t raw -I PREROUTING 1 -i "$IFACE" -d "$vip" -p "$p" --dport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j CT --notrack
                        iptables -w 5 -t mangle -I PREROUTING 1 -i "$IFACE" -d "$vip" -p "$p" --dport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_IR_FWD"
                        iptables -w 5 -I FORWARD 1 -i "$IFACE" -o "$SOCKS_IF" -d "$vip" -p "$p" --dport "$pin" \
                            -m comment --comment "$IPT_COMMENT" -j ACCEPT
                    done
                done
            done

            setup_iran_policy_route "$SOCKS_IF"
            ;;
        *)
            die "Unknown tunnel mode: ${MODE}"
            ;;
    esac

    apply_high_traffic_tuning "iran"
    log "Odin Tunnel [${TUN_NAME}] (Iran Director) applied: $(mode_label "$MODE") | ${IR_IP} -> ${KH_IP} | Tun: IR:${IR_TUN_PORT}<->KH:${KH_TUN_PORT} | Sub: ${TUN_IR_IP}<->${TUN_KH_IP} | Ports: ${PORTS} (${PROTO})"
}

apply_foreign() {
    install_pkgs iptables ip ss
    normalize_tun_ports
    set_tunnel_derived_vars
    if [[ -z "$IFACE" ]]; then
        IFACE="$(detect_iface)"
    fi
    [[ -n "$IFACE" ]] || die "Could not detect main network interface."

    teardown_runtime

    local -a plist=()
    IFS=',' read -r -a plist <<< "$PORTS"
    local -a vips=()
    mapfile -t vips < <(get_all_ir_vips)
    local -a protos=()
    IFS=' ' read -r -a protos <<< "$(get_protos)"
    local port pin pout vip p decaps_if=""

    backup_sysctl_keys \
        net.ipv4.conf.all.rp_filter \
        net.ipv4.conf.default.rp_filter \
        "net.ipv4.conf.${IFACE}.rp_filter" \
        net.ipv4.conf.all.accept_local \
        "net.ipv4.conf.${IFACE}.accept_local" \
        net.ipv4.conf.all.arp_ignore \
        net.ipv4.conf.all.arp_announce \
        "net.ipv4.conf.${IFACE}.arp_ignore" \
        "net.ipv4.conf.${IFACE}.arp_announce"

    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
    sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
    sysctl -w "net.ipv4.conf.${IFACE}.rp_filter=0" >/dev/null

    sysctl -w net.ipv4.conf.all.accept_local=1 >/dev/null
    sysctl -w "net.ipv4.conf.${IFACE}.accept_local=1" >/dev/null

    sysctl -w net.ipv4.conf.all.arp_ignore=1 >/dev/null
    sysctl -w net.ipv4.conf.all.arp_announce=2 >/dev/null
    sysctl -w "net.ipv4.conf.${IFACE}.arp_ignore=1" >/dev/null
    sysctl -w "net.ipv4.conf.${IFACE}.arp_announce=2" >/dev/null

    local peer_src="${RELAY_IP:-$IR_IP}"

    case "$MODE" in
        gue|gue_udp2raw|gue_wstunnel)
            decaps_if="tunl0"
            modprobe ipip || die "Failed to load kernel module: ipip"
            modprobe fou || die "Failed to load kernel module: fou"
            ip link set dev tunl0 up
            if ! ip fou show 2>/dev/null | grep -qE "port ${TUN_PORT}([[:space:]]|$)"; then
                ip fou add port "$TUN_PORT" gue || die "Failed to create GUE listener on UDP ${TUN_PORT}."
            fi

            backup_sysctl_keys net.ipv4.conf.tunl0.rp_filter net.ipv4.conf.tunl0.accept_local
            sysctl -w net.ipv4.conf.tunl0.rp_filter=0 >/dev/null
            sysctl -w net.ipv4.conf.tunl0.accept_local=1 >/dev/null

            if [[ "$MODE" == "gue_udp2raw" ]]; then
                ensure_udp2raw || die "udp2raw setup failed."
                if [[ -z "${RELAY_IP:-}" ]]; then
                    setup_foreign_bypass_route "tcp" "$RAW_PORT"
                    iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p tcp --sport "$RAW_PORT" \
                        -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                fi
                iptables -I INPUT 1 -i lo -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I INPUT 1 -p tcp -s "$peer_src" --dport "$RAW_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I OUTPUT 1 -d "$peer_src" -p tcp --sport "$RAW_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT

                write_udp2raw_service "${UDP2RAW_BIN} -s -l ${KH_IP}:${RAW_PORT} -r 127.0.0.1:${TUN_PORT} -k ${RAW_KEY} --raw-mode faketcp --cipher-mode aes128cbc --auth-mode hmac_sha1 -a"
            elif [[ "$MODE" == "gue_wstunnel" ]]; then
                ensure_wstunnel || die "wstunnel setup failed."
                setup_foreign_bypass_route "tcp" "${WS_PORT:-443}"
                iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p tcp --sport "${WS_PORT:-443}" \
                    -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                iptables -I INPUT 1 -i lo -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I INPUT 1 -p tcp --dport "${WS_PORT:-443}" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT

                local ws_scheme="wss"
                if [[ "${WS_USE_TLS:-on}" != "on" ]]; then ws_scheme="ws"; fi
                local ws_cmd="${WSTUNNEL_BIN} server --restrict-to 127.0.0.1:${TUN_PORT}"
                if [[ -n "${WS_PATH:-}" ]]; then
                    ws_cmd="${ws_cmd} --restrict-http-upgrade-path-prefix ${WS_PATH}"
                fi
                ws_cmd="${ws_cmd} ${ws_scheme}://0.0.0.0:${WS_PORT:-443}"
                write_wstunnel_service "$ws_cmd"
            else
                iptables -I INPUT 1 -p udp -s "$peer_src" --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
            fi
            ;;

        wireguard|amneziawg|amneziawg_wstunnel)
            local mtu is_awg conf_path
            if [[ "$MODE" == "wireguard" ]]; then
                ensure_wireguard || die "WireGuard prerequisites missing."
                decaps_if="$WG_IF"; mtu="1380"; is_awg="0"; conf_path="$WG_CONF"
            else
                ensure_amneziawg || die "AmneziaWG prerequisites missing."
                decaps_if="$AWG_IF"; mtu="1340"; is_awg="1"; conf_path="$AWG_CONF"
            fi

            if [[ "$MODE" == "amneziawg_wstunnel" ]]; then
                ensure_wstunnel || die "wstunnel setup failed."
                if [[ -z "${RELAY_IP:-}" ]]; then
                    setup_foreign_bypass_route "tcp" "${WS_PORT:-443}"
                    iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p tcp --sport "${WS_PORT:-443}" \
                        -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                fi
                iptables -I INPUT 1 -i lo -p udp --dport "$KH_TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I INPUT 1 -p tcp --dport "${WS_PORT:-443}" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT

                # Passive Foreign peer: learns 127.0.0.1:<ephemeral> from wstunnel server on first Iran packet
                write_wg_or_awg_conf "$is_awg" "$conf_path" "$KH_PRIV" "$IR_PUB" "$TUN_KH_IP" "" "$mtu" "" "$KH_TUN_PORT" "$IR_TUN_PORT"
                bring_up_awg

                local ws_scheme="wss"
                if [[ "${WS_USE_TLS:-on}" != "on" ]]; then ws_scheme="ws"; fi
                local ws_cmd="${WSTUNNEL_BIN} server --restrict-to 127.0.0.1:${KH_TUN_PORT}"
                if [[ -n "${WS_PATH:-}" ]]; then
                    ws_cmd="${ws_cmd} --restrict-http-upgrade-path-prefix ${WS_PATH}"
                fi
                ws_cmd="${ws_cmd} ${ws_scheme}://0.0.0.0:${WS_PORT:-443}"
                write_wstunnel_service "$ws_cmd"
            else
                if [[ -z "${RELAY_IP:-}" ]]; then
                    setup_foreign_bypass_route "udp" "$KH_TUN_PORT"
                    iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p udp --sport "$KH_TUN_PORT" \
                        -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                fi
                iptables -I INPUT 1 -p udp -s "$peer_src" --dport "$KH_TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I OUTPUT 1 -p udp -d "$peer_src" --dport "$IR_TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT

                if [[ -z "${RELAY_IP:-}" ]]; then
                    write_wg_or_awg_conf "$is_awg" "$conf_path" "$KH_PRIV" "$IR_PUB" "$TUN_KH_IP" "$IR_IP" "$mtu" "$MARK_KH_OUT" "$KH_TUN_PORT" "$IR_TUN_PORT"
                else
                    write_wg_or_awg_conf "$is_awg" "$conf_path" "$KH_PRIV" "$IR_PUB" "$TUN_KH_IP" "$peer_src" "$mtu" "" "$KH_TUN_PORT" "$IR_TUN_PORT"
                fi

                if [[ "$is_awg" == "0" ]]; then
                    wg-quick up "$conf_path"
                else
                    bring_up_awg
                fi
            fi

            backup_sysctl_keys "net.ipv4.conf.${decaps_if}.rp_filter" "net.ipv4.conf.${decaps_if}.accept_local"
            sysctl -w "net.ipv4.conf.${decaps_if}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${decaps_if}.accept_local=1" >/dev/null
            ;;

        gre|ipip)
            local ip_proto kmod mtu
            if [[ "$MODE" == "gre" ]]; then
                decaps_if="$GRE_IF"; ip_proto="47"; kmod="ip_gre"; mtu="1450"
            else
                decaps_if="$IPIP_IF"; ip_proto="4"; kmod="ipip"; mtu="1460"
            fi
            modprobe "$kmod" || die "Failed to load kernel module: ${kmod}"

            if [[ -z "${RELAY_IP:-}" ]]; then
                setup_foreign_bypass_route "" ""
                iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p "$ip_proto"                     -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
            fi
            iptables -I INPUT 1 -p "$ip_proto" -s "$peer_src"                 -m comment --comment "$IPT_COMMENT" -j ACCEPT
            iptables -I OUTPUT 1 -p "$ip_proto" -d "$peer_src"                 -m comment --comment "$IPT_COMMENT" -j ACCEPT

            ip link del dev "$decaps_if" 2>/dev/null || true
            ip link add "$decaps_if" type "$MODE" local "$KH_IP" remote "$peer_src" ttl 255                 || die "Failed to create ${MODE^^} interface ${decaps_if}."
            ip addr add "${TUN_KH_IP}/${TUN_CIDR}" dev "$decaps_if"
            ip link set dev "$decaps_if" mtu "$mtu" up

            backup_sysctl_keys "net.ipv4.conf.${decaps_if}.rp_filter" "net.ipv4.conf.${decaps_if}.accept_local"
            sysctl -w "net.ipv4.conf.${decaps_if}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${decaps_if}.accept_local=1" >/dev/null
            ;;

        spoof_fakeip)
            local carrier="${SPOOF_CARRIER:-gre}" ip_proto kmod mtu break_spf_kh=0
            local f_ir="${FAKE_IR_IP:-$peer_src}" f_kh="${FAKE_KH_IP:-$KH_IP}"
            if [[ "$carrier" == "faketcp" ]]; then
                decaps_if="tunl0"
                modprobe ipip || die "Failed to load kernel module: ipip"
                modprobe fou || die "Failed to load kernel module: fou"
                ip link set dev tunl0 up
                if ! ip fou show 2>/dev/null | grep -qE "port ${TUN_PORT}([[:space:]]|$)"; then
                    ip fou add port "$TUN_PORT" gue || die "Failed to create GUE listener on UDP ${TUN_PORT}."
                fi
                backup_sysctl_keys net.ipv4.conf.tunl0.rp_filter net.ipv4.conf.tunl0.accept_local
                sysctl -w net.ipv4.conf.tunl0.rp_filter=0 >/dev/null
                sysctl -w net.ipv4.conf.tunl0.accept_local=1 >/dev/null

                ensure_udp2raw || die "udp2raw setup failed."
                if [[ -z "${RELAY_IP:-}" ]]; then
                    setup_foreign_bypass_route "tcp" "$RAW_PORT"
                    iptables -t mangle -I OUTPUT 1 -s "$KH_IP" -d "$f_ir" -p tcp --sport "$RAW_PORT"                         -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                    if [[ "$f_ir" != "$IR_IP" ]]; then
                        iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p tcp --sport "$RAW_PORT"                             -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                    fi
                fi

                # Two-way Fake-IP Spoofing on outer FakeTCP: (KH_IP:RAW_PORT -> FAKE_IR_IP) => (FAKE_KH_IP:RAW_PORT -> peer_src)
                if [[ "$f_ir" != "$peer_src" ]]; then
                    iptables -t nat -I OUTPUT 1 -s "$KH_IP" -d "$f_ir" -p tcp --sport "$RAW_PORT"                         -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "$peer_src"
                fi
                if [[ "$f_kh" != "$KH_IP" ]]; then
                    iptables -t nat -I POSTROUTING 1 -o "$IFACE" -d "$peer_src" -p tcp --sport "$RAW_PORT"                         -m comment --comment "$IPT_COMMENT" -j SNAT --to-source "$f_kh"
                fi
                iptables -I INPUT 1 -i lo -p udp --dport "$TUN_PORT"                     -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I INPUT 1 -p tcp -s "$f_ir" --dport "$RAW_PORT"                     -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I OUTPUT 1 -d "$peer_src" -p tcp --sport "$RAW_PORT"                     -m comment --comment "$IPT_COMMENT" -j ACCEPT

                write_udp2raw_service "${UDP2RAW_BIN} -s -l ${KH_IP}:${RAW_PORT} -r 127.0.0.1:${TUN_PORT} -k ${RAW_KEY} --raw-mode faketcp --cipher-mode aes128cbc --auth-mode hmac_sha1 -a"
                break_spf_kh=1
            elif [[ "$carrier" == "ipip" ]]; then
                decaps_if="$SPF_IF"; ip_proto="4"; kmod="ipip"; mtu="1460"
            else
                decaps_if="$SPF_IF"; carrier="gre"; ip_proto="47"; kmod="ip_gre"; mtu="1450"
            fi
            if [[ "$break_spf_kh" == "0" ]]; then
            modprobe "$kmod" || die "Failed to load kernel module: ${kmod}"

            if [[ -z "${RELAY_IP:-}" ]]; then
                setup_foreign_bypass_route "" ""
                # Mark BEFORE nat OUTPUT rewrites dst from FAKE_IR_IP -> IR_IP so re-route hits TABLE_KH_OUT
                iptables -t mangle -I OUTPUT 1 -s "$KH_IP" -d "$f_ir" -p "$ip_proto"                     -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                if [[ "$f_ir" != "$IR_IP" ]]; then
                    iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p "$ip_proto"                         -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                fi
            fi

            # Rewrite outer TX packet: (KH_IP -> FAKE_IR_IP) => (FAKE_KH_IP -> peer_src)
            if [[ "$f_ir" != "$peer_src" ]]; then
                iptables -t nat -I OUTPUT 1 -s "$KH_IP" -d "$f_ir" -p "$ip_proto"                     -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "$peer_src"
            fi
            if [[ "$f_kh" != "$KH_IP" ]]; then
                iptables -t nat -I POSTROUTING 1 -o "$IFACE" -d "$peer_src" -p "$ip_proto"                     -m comment --comment "$IPT_COMMENT" -j SNAT --to-source "$f_kh"
            fi
            iptables -I INPUT 1 -p "$ip_proto" -s "$f_ir"                 -m comment --comment "$IPT_COMMENT" -j ACCEPT
            iptables -I OUTPUT 1 -p "$ip_proto" -d "$peer_src"                 -m comment --comment "$IPT_COMMENT" -j ACCEPT

            ip link del dev "$decaps_if" 2>/dev/null || true
            # Receive packets from Iran with spoofed src=FAKE_IR_IP -> dst=KH_IP
            ip link add "$decaps_if" type "$carrier" local "$KH_IP" remote "$f_ir" ttl 255                 || die "Failed to create Fake-IP ${carrier^^} interface ${decaps_if}."
            ip addr add "${TUN_KH_IP}/${TUN_CIDR}" dev "$decaps_if"
            ip link set dev "$decaps_if" mtu "$mtu" up

            backup_sysctl_keys "net.ipv4.conf.${decaps_if}.rp_filter" "net.ipv4.conf.${decaps_if}.accept_local"
            sysctl -w "net.ipv4.conf.${decaps_if}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${decaps_if}.accept_local=1" >/dev/null
            fi
            ;;

        pronet_spoof)
            apply_pronet_spoof_common "foreign"
            apply_high_traffic_tuning "foreign"
            log "Odin Tunnel [${TUN_NAME}] (Foreign ProNet TCP Spoof) applied: $(mode_label "$MODE") | Dir: ${SPOOF_DIR:-reverse} | FakeIR=${FAKE_IR_IP} FakeKH=${FAKE_KH_IP} | CarrierTCP=${RAW_PORT} | Ports: ${PORTS}"
            check_foreign_listeners
            return 0
            ;;

        socks_dsr)
            decaps_if="$SOCKS_IF"
            local carrier_proto="udp"
            [[ "${SOCKS_TRANSPORT:-socks_udp}" == "socks_tcp" ]] && carrier_proto="tcp"

            setup_foreign_bypass_route "$carrier_proto" "$KH_TUN_PORT"
            iptables -w 5 -t mangle -I OUTPUT 1 -d "$IR_IP" -p "$carrier_proto" --sport "$KH_TUN_PORT" \
                -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
            iptables -w 5 -I INPUT 1 -p "$carrier_proto" --dport "$KH_TUN_PORT" \
                -m comment --comment "$IPT_COMMENT" -j ACCEPT

            write_socksd_service "foreign" || die "Failed to start odin-socksd on Foreign."

            ip addr replace "${TUN_KH_IP}/${TUN_CIDR}" dev "$SOCKS_IF"
            ip link set dev "$SOCKS_IF" mtu 1340 txqueuelen 5000 up

            backup_sysctl_keys "net.ipv4.conf.${SOCKS_IF}.rp_filter" "net.ipv4.conf.${SOCKS_IF}.accept_local"
            sysctl -w "net.ipv4.conf.${SOCKS_IF}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${SOCKS_IF}.accept_local=1" >/dev/null
            ;;
        *)
            die "Unknown tunnel mode: ${MODE}"
            ;;
    esac

    for vip in "${vips[@]}"; do
        if ! lo_has_ipv4 "$vip"; then
            ip addr add "${vip}/32" dev lo
        fi
    done

    for vip in "${vips[@]}"; do
        for port in "${plist[@]}"; do
            pin="$(port_spec_in "$port")"
            pout="$(port_spec_out "$port")"
            for p in "${protos[@]}"; do
                if [[ "$pin" != "$pout" ]]; then
                    iptables -w 5 -t nat -I PREROUTING 1 -i "$decaps_if" -d "$vip" -p "$p" --dport "$pin" \
                        -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "${vip}:${pout}"
                fi
                iptables -w 5 -I INPUT 1 -i "$decaps_if" -d "$vip" -p "$p" --dport "$pout" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
            done
            iptables -w 5 -t mangle -I PREROUTING 1 -i "$decaps_if" -d "$vip" -p tcp --dport "$pin" --tcp-flags SYN,RST SYN \
                -m comment --comment "$IPT_COMMENT" -j TCPMSS --set-mss "$MSS"
            iptables -w 5 -t mangle -I OUTPUT 1 -s "$vip" -p tcp --sport "$pout" --tcp-flags SYN,RST SYN \
                -m comment --comment "$IPT_COMMENT" -j TCPMSS --set-mss "$MSS"
            if [[ "$pin" != "$pout" ]]; then
                iptables -w 5 -t mangle -I OUTPUT 1 -s "$vip" -p tcp --sport "$pin" --tcp-flags SYN,RST SYN \
                    -m comment --comment "$IPT_COMMENT" -j TCPMSS --set-mss "$MSS"
            fi
        done
    done

    apply_high_traffic_tuning "foreign"
    log "Odin Tunnel [${TUN_NAME}] (Foreign Exit) applied: $(mode_label "$MODE") | VIP ${IR_IP}/32 on lo | Peer: ${peer_src} | Tun: IR:${IR_TUN_PORT}<->KH:${KH_TUN_PORT} | Ports: ${PORTS} (${PROTO}) | MSS: ${MSS}"
    check_foreign_listeners
}

apply_relay() {
    install_pkgs iptables ip ss
    normalize_tun_ports
    set_tunnel_derived_vars
    if [[ -z "$IFACE" ]]; then
        IFACE="$(detect_iface)"
    fi
    [[ -n "$IFACE" ]] || die "Could not detect main network interface."

    teardown_runtime

    backup_sysctl_keys \
        net.ipv4.ip_forward \
        net.ipv4.conf.all.rp_filter \
        net.ipv4.conf.default.rp_filter \
        "net.ipv4.conf.${IFACE}.rp_filter"

    sysctl -w net.ipv4.ip_forward=1 >/dev/null
    sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null
    sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null
    sysctl -w "net.ipv4.conf.${IFACE}.rp_filter=0" >/dev/null

    if [[ "$MODE" == "gre" || "$MODE" == "ipip" || "$MODE" == "spoof_fakeip" ]]; then
        local ip_proto="47" src_match="$IR_IP"
        if [[ "$MODE" == "ipip" || ( "$MODE" == "spoof_fakeip" && "${SPOOF_CARRIER:-gre}" == "ipip" ) ]]; then
            ip_proto="4"
        fi
        if [[ "$MODE" == "spoof_fakeip" && -n "${FAKE_IR_IP:-}" ]]; then
            src_match="$FAKE_IR_IP"
        fi
        iptables -t nat -I PREROUTING 1 -i "$IFACE" -s "$src_match" -p "$ip_proto"             -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "$KH_IP"
        iptables -t nat -I POSTROUTING 1 -o "$IFACE" -d "$KH_IP" -p "$ip_proto"             -m comment --comment "$IPT_COMMENT" -j MASQUERADE
        iptables -I FORWARD 1 -s "$src_match" -d "$KH_IP" -p "$ip_proto"             -m comment --comment "$IPT_COMMENT" -j ACCEPT
        iptables -I FORWARD 1 -s "$KH_IP" -d "$src_match" -p "$ip_proto"             -m comment --comment "$IPT_COMMENT" -j ACCEPT
        fwd_proto="proto-${ip_proto}"; fwd_port="raw"
    else
        local fwd_proto="udp" fwd_port="$KH_TUN_PORT"
        if [[ "$MODE" == "gue_udp2raw" ]]; then
            fwd_proto="tcp"
            fwd_port="$RAW_PORT"
        elif [[ "$MODE" == "gue_wstunnel" || "$MODE" == "amneziawg_wstunnel" ]]; then
            fwd_proto="tcp"
            fwd_port="${WS_PORT:-443}"
        fi

        iptables -t nat -I PREROUTING 1 -i "$IFACE" -s "$IR_IP" -p "$fwd_proto" --dport "$fwd_port"             -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "${KH_IP}:${fwd_port}"
        iptables -t nat -I POSTROUTING 1 -o "$IFACE" -d "$KH_IP" -p "$fwd_proto" --dport "$fwd_port"             -m comment --comment "$IPT_COMMENT" -j MASQUERADE
        iptables -I FORWARD 1 -s "$IR_IP" -d "$KH_IP" -p "$fwd_proto" --dport "$fwd_port"             -m comment --comment "$IPT_COMMENT" -j ACCEPT
        iptables -I FORWARD 1 -s "$KH_IP" -d "$IR_IP" -p "$fwd_proto" --sport "$fwd_port"             -m comment --comment "$IPT_COMMENT" -j ACCEPT
    fi

    apply_high_traffic_tuning "relay"
    log "Odin Tunnel [${TUN_NAME}] (3-Hop RELAY) applied: ${IR_IP} -> RELAY(${RELAY_IP:-this}) -> EXIT(${KH_IP}) | ${fwd_proto^^}/${fwd_port} | Mode: ${MODE}"
}

check_foreign_listeners() {
    local -a plist=()
    IFS=',' read -r -a plist <<< "$PORTS"
    local portspec port lines
    for portspec in "${plist[@]}"; do
        port="$(port_spec_out "$portspec")"
        lines="$(ss -tulnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)"
        if [[ -z "$lines" ]]; then
            warn "No service listening on port ${port} yet. Ensure your 3x-ui/Xray inbound listens on 0.0.0.0:${port} (or ::)."
        elif echo "$lines" | grep -q '"x-ui"' && ! echo "$lines" | grep -qi 'xray'; then
            warn "Port ${port} is owned by 'x-ui' web panel (NOT Xray inbound)! Remove panel ports via Option 4 to avoid breaking panel access."
            printf '%s\n' "$lines"
        elif echo "$lines" | grep -qE "127\.0\.0\.1:${port}|${KH_IP}:${port}"; then
            if ! echo "$lines" | grep -qE "(0\.0\.0\.0|\*|\[::\]):${port}"; then
                warn "Port ${port} is bound to a specific IP instead of 0.0.0.0/::. Set Listen empty or 0.0.0.0 in 3x-ui."
            fi
        else
            log "Inbound listener OK on port ${port}:"
            printf '%s\n' "$lines"
        fi
    done
}

# ==============================================================================
# Self-Installer (Global `odin-tunnel` CLI) & High-Traffic Optimization Engine
# ==============================================================================

self_install_cli() {
    local quiet="${1:-0}"
    local force_download="${2:-0}"
    local self_path=""
    if [[ -e "$0" ]]; then
        self_path="$(readlink -f "$0" 2>/dev/null || true)"
    fi

    if [[ "$force_download" != "1" && -n "$self_path" && -f "$self_path" && -s "$self_path" && "$self_path" != /dev/fd/* && "$self_path" != /proc/* ]]; then
        mkdir -p "$(dirname "$INSTALL_BIN")"
        if [[ "$self_path" != "$INSTALL_BIN" ]]; then
            if [[ ! -f "$INSTALL_BIN" ]] || ! cmp -s "$self_path" "$INSTALL_BIN" 2>/dev/null; then
                cp -f "$self_path" "$INSTALL_BIN"
                chmod 755 "$INSTALL_BIN"
                if [[ "$quiet" != "1" ]]; then
                    log "Installed Odin Tunnel v${APP_VERSION} to ${INSTALL_BIN} (CLI: odin-tunnel)"
                fi
            fi
        else
            chmod 755 "$INSTALL_BIN" 2>/dev/null || true
        fi
    elif [[ -n "${ODIN_SCRIPT_URL:-}" ]]; then
        mkdir -p "$(dirname "$INSTALL_BIN")"
        local tmpf dl_url old_ver new_ver
        tmpf="$(mktemp)"
        old_ver="$(sed -n 's/^APP_VERSION="\([^"]*\)"/\1/p' "$INSTALL_BIN" 2>/dev/null | head -n 1 || echo "none")"
        if [[ "$ODIN_SCRIPT_URL" == *"?"* ]]; then
            dl_url="${ODIN_SCRIPT_URL}&t=$(date +%s)"
        else
            dl_url="${ODIN_SCRIPT_URL}?t=$(date +%s)"
        fi
        if smart_curl -fsSL -H "Cache-Control: no-cache" -H "Pragma: no-cache" "$dl_url" -o "$tmpf" 2>/dev/null             && [[ -s "$tmpf" ]]             && head -n 1 "$tmpf" | grep -q '^#!/usr/bin/env bash'             && bash -n "$tmpf" 2>/dev/null; then
            new_ver="$(sed -n 's/^APP_VERSION="\([^"]*\)"/\1/p' "$tmpf" 2>/dev/null | head -n 1 || echo "?")"
            if [[ "$force_download" == "1" || ! -f "$INSTALL_BIN" ]] || ! cmp -s "$tmpf" "$INSTALL_BIN" 2>/dev/null; then
                install -m 755 "$tmpf" "$INSTALL_BIN"
                if [[ "$quiet" != "1" ]]; then
                    log "Installed Odin Tunnel v${new_ver} (was v${old_ver}) to ${INSTALL_BIN} (CLI: odin-tunnel)"
                fi
            elif [[ "$force_download" == "1" && "$quiet" != "1" ]]; then
                log "Odin Tunnel at ${INSTALL_BIN} is already up to date (v${new_ver})."
            fi
        elif [[ "$force_download" == "1" ]]; then
            err "Failed to download valid update from ${ODIN_SCRIPT_URL}."
        elif [[ ! -x "$INSTALL_BIN" && "$quiet" != "1" ]]; then
            warn "Auto-download from ${ODIN_SCRIPT_URL} failed; save script to ${INSTALL_BIN} manually for reboot persistence."
        fi
        rm -f "$tmpf"
    elif [[ ! -x "$INSTALL_BIN" && "$quiet" != "1" ]]; then
        warn "Running from a pipe/process substitution; save script to ${INSTALL_BIN} once to enable global 'odin-tunnel' command & reboot persistence."
    fi

    if [[ -x "$INSTALL_BIN" ]]; then
        ln -sf "$INSTALL_BIN" "$CLI_LINK_1" 2>/dev/null || true
        ln -sf "$INSTALL_BIN" "$CLI_LINK_2" 2>/dev/null || true
    fi
}

enable_nic_rps() {
    local dev="$1"
    [[ -n "$dev" && -d "/sys/class/net/${dev}/queues" ]] || return 0
    local cpus mask q
    cpus="$(nproc 2>/dev/null || echo 1)"
    if (( cpus <= 1 )); then
        return 0
    fi
    if (( cpus >= 32 )); then
        mask="ffffffff"
    else
        mask="$(printf '%x' $(( (1 << cpus) - 1 )))"
    fi
    local applied=0
    for q in /sys/class/net/"${dev}"/queues/rx-*/rps_cpus; do
        [[ -w "$q" ]] || continue
        printf '%s' "$mask" > "$q" 2>/dev/null && applied=1 || true
    done
    if (( applied == 1 )); then
        sysctl -w net.core.rps_sock_flow_entries=32768 >/dev/null 2>&1 || true
        for q in /sys/class/net/"${dev}"/queues/rx-*/rps_flow_cnt; do
            [[ -w "$q" ]] || continue
            printf '4096' > "$q" 2>/dev/null || true
        done
    fi
}

has_any_foreign_tunnel() {
    local f role_f en_f
    for f in "${TUNNELS_DIR}"/*.conf; do
        [[ -f "$f" ]] || continue
        role_f="$(sed -n 's/^ROLE="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        en_f="$(sed -n 's/^TUN_ENABLED="\?\([^"]*\)"\?/\1/p' "$f" | head -n 1 || true)"
        if [[ "$role_f" == "foreign" && "${en_f:-1}" == "1" ]]; then
            return 0
        fi
    done
    return 1
}

ensure_live_foreign_tcpmss() {
    (
        local n decaps_if port
        local -a plist=()
        while IFS= read -r n; do
            [[ -n "$n" ]] || continue
            load_tunnel "$n" || continue
            [[ "$ROLE" == "foreign" && "${TUN_ENABLED:-1}" == "1" ]] || continue
            case "$MODE" in
                amneziawg|amneziawg_wstunnel)  decaps_if="$AWG_IF" ;;
                wireguard)                     decaps_if="$WG_IF" ;;
                gue|gue_udp2raw|gue_wstunnel)  decaps_if="tunl0" ;;
                gre)                           decaps_if="$GRE_IF" ;;
                ipip)                          decaps_if="$IPIP_IF" ;;
                spoof_fakeip)                  decaps_if="$([[ "${SPOOF_CARRIER:-gre}" == "faketcp" ]] && echo "tunl0" || echo "$SPF_IF")" ;;
                socks_dsr)                     decaps_if="$SOCKS_IF" ;;
                *)                             continue ;;
            esac
            [[ -n "$decaps_if" ]] && ip link show dev "$decaps_if" >/dev/null 2>&1 || continue
            IFS=',' read -r -a plist <<< "$PORTS"
            for port in "${plist[@]}"; do
                [[ -n "$port" ]] || continue
                iptables -t mangle -C PREROUTING -i "$decaps_if" -d "$IR_IP" -p tcp --dport "$port" --tcp-flags SYN,RST SYN \
                    -m comment --comment "$IPT_COMMENT" -j TCPMSS --set-mss "$MSS" 2>/dev/null || \
                iptables -t mangle -I PREROUTING 1 -i "$decaps_if" -d "$IR_IP" -p tcp --dport "$port" --tcp-flags SYN,RST SYN \
                    -m comment --comment "$IPT_COMMENT" -j TCPMSS --set-mss "$MSS"
                iptables -t mangle -C OUTPUT -s "$IR_IP" -p tcp --sport "$port" --tcp-flags SYN,RST SYN \
                    -m comment --comment "$IPT_COMMENT" -j TCPMSS --set-mss "$MSS" 2>/dev/null || \
                iptables -t mangle -I OUTPUT 1 -s "$IR_IP" -p tcp --sport "$port" --tcp-flags SYN,RST SYN \
                    -m comment --comment "$IPT_COMMENT" -j TCPMSS --set-mss "$MSS"
            done
        done < <(list_tunnel_names)
    )
}

apply_high_traffic_tuning() {
    local role_hint="${1:-${ROLE:-generic}}"
    local effective_role="$role_hint"
    local dev="${IFACE:-$(detect_iface)}"

    if [[ "${HIGH_TRAFFIC_TUNE:-on}" != "on" ]]; then
        log "High-traffic kernel tuning is disabled in config (HIGH_TRAFFIC_TUNE=off)."
        return 0
    fi

    if [[ "$role_hint" == "auto" || "$role_hint" == "generic" ]] && has_any_foreign_tunnel; then
        effective_role="foreign"
    fi

    modprobe tcp_bbr 2>/dev/null || true
    local avail_cc="" use_bbr=0
    avail_cc="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
    if [[ " ${avail_cc} " == *" bbr "* ]]; then
        use_bbr=1
    fi

    mkdir -p /etc/sysctl.d /etc/security/limits.d
    {
        echo "# Managed by Odin Tunnel v${APP_VERSION} -- High-Traffic DSR Tuning"
        if (( use_bbr == 1 )); then
            echo "net.core.default_qdisc = fq"
            echo "net.ipv4.tcp_congestion_control = bbr"
        fi
        echo "net.core.rmem_max = 67108864"
        echo "net.core.wmem_max = 67108864"
        echo "net.core.rmem_default = 2621440"
        echo "net.core.wmem_default = 1048576"
        echo "net.core.optmem_max = 65536"
        echo "net.core.netdev_max_backlog = 65536"
        echo "net.core.netdev_budget = 600"
        echo "net.core.netdev_budget_usecs = 8000"
        echo "net.core.somaxconn = 32768"
        echo "net.ipv4.tcp_max_syn_backlog = 32768"
        echo "net.ipv4.tcp_synack_retries = 2"
        echo "net.ipv4.tcp_rmem = 4096 131072 67108864"
        echo "net.ipv4.tcp_wmem = 4096 65536 67108864"
        echo "net.ipv4.udp_rmem_min = 32768"
        echo "net.ipv4.udp_wmem_min = 32768"
        echo "net.ipv4.tcp_notsent_lowat = 16384"
        echo "net.ipv4.tcp_mtu_probing = 1"
        echo "net.ipv4.tcp_fastopen = 3"
        echo "net.ipv4.tcp_slow_start_after_idle = 0"
        echo "net.ipv4.tcp_tw_reuse = 1"
        echo "net.ipv4.tcp_fin_timeout = 15"
        echo "net.ipv4.tcp_max_tw_buckets = 2000000"
        echo "net.ipv4.tcp_max_orphans = 262144"
        echo "net.ipv4.ip_local_port_range = 10000 65535"
        echo "net.ipv4.tcp_syncookies = 1"
        if [[ -e /proc/sys/net/netfilter/nf_conntrack_max ]]; then
            echo "net.netfilter.nf_conntrack_max = 1048576"
        fi
        if [[ -e /proc/sys/net/netfilter/nf_conntrack_tcp_timeout_established ]]; then
            echo "net.netfilter.nf_conntrack_tcp_timeout_established = 7200"
        fi
        if [[ -e /proc/sys/net/netfilter/nf_conntrack_udp_timeout ]]; then
            echo "net.netfilter.nf_conntrack_udp_timeout = 30"
        fi
    } > "$TUNE_SYSCTL_FILE"

    sysctl -p "$TUNE_SYSCTL_FILE" >/dev/null 2>&1 || true

    cat > "$LIMITS_FILE" <<EOF
# Managed by Odin Tunnel v${APP_VERSION} -- High-Concurrency File Descriptors
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF

    if [[ -n "$dev" ]]; then
        ip link set dev "$dev" txqueuelen 10000 2>/dev/null || true
        if (( use_bbr == 1 )) && command -v tc >/dev/null 2>&1; then
            tc qdisc replace dev "$dev" root fq 2>/dev/null || true
        fi
        enable_nic_rps "$dev"
    fi
    local tdev
    for tdev in $(ip -o link show 2>/dev/null | awk -F': ' '/awg-odin|wg-odin|gre-odin|ipip-odin|spf-odin|socks-odin|tunl0/{print $2}'); do
        if [[ -n "$tdev" ]] && ip link show dev "$tdev" >/dev/null 2>&1; then
            ip link set dev "$tdev" txqueuelen 5000 2>/dev/null || true
        fi
    done

    if [[ "$effective_role" == "foreign" && "${DISABLE_OFFLOAD:-on}" == "on" && -n "$dev" ]]; then
        if ! command -v ethtool >/dev/null 2>&1; then
            install_pkgs_optional ethtool
        fi
        if command -v ethtool >/dev/null 2>&1; then
            ethtool -K "$dev" tx off gso off tso off >/dev/null 2>&1 || true
        fi
    fi

    if [[ "$role_hint" == "auto" || "$role_hint" == "generic" ]] && [[ "$effective_role" == "foreign" ]]; then
        ensure_live_foreign_tcpmss
    fi

    local live_qdisc=""
    if [[ -n "$dev" ]] && command -v tc >/dev/null 2>&1; then
        live_qdisc="$(tc qdisc show dev "$dev" 2>/dev/null | awk 'NR==1{print $2}')"
    fi
    log "High-traffic DSR tuning applied (role=${effective_role}, CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo ?), qdisc=${live_qdisc:-?}, synack_retries=$(sysctl -n net.ipv4.tcp_synack_retries 2>/dev/null || echo ?), dev=${dev:-?})."
}

performance_tuning_menu() {
    while true; do
        load_config 2>/dev/null || true
        local dev="${IFACE:-$(detect_iface)}"
        local cur_cc cur_qdisc live_qdisc cur_rmem cur_synret
        cur_cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"
        cur_qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '?')"
        live_qdisc="$(tc qdisc show dev "${dev:-lo}" 2>/dev/null | awk 'NR==1{print $2}')"
        cur_rmem="$(sysctl -n net.core.rmem_default 2>/dev/null || echo '?')"
        cur_synret="$(sysctl -n net.ipv4.tcp_synack_retries 2>/dev/null || echo '?')"

        printf '\n%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
        printf '%s|         HIGH-TRAFFIC PERFORMANCE & MSS OPTIMIZATION          |%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
        printf '%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
        printf '  Active TCP CC / qdisc : %s / live=%s (default=%s)\n' "$cur_cc" "${live_qdisc:-?}" "$cur_qdisc"
        printf '  UDP rmem_default      : %s bytes | tcp_synack_retries: %s\n' "$cur_rmem" "$cur_synret"
        printf '  Configured MSS        : %s (recommended: 1200, PREROUTING+OUTPUT)\n' "${MSS:-1200}"
        printf '  Auto High-Traffic Tune: %s | Foreign Offload Disable: %s\n' "${HIGH_TRAFFIC_TUNE:-on}" "${DISABLE_OFFLOAD:-on}"
        printf '\n'
        printf '  1) Apply ALL Optimizations Now (BBR + Live fq + SYN/UDP + RPS + Offload + Bi-Dir MSS)\n'
        printf '  2) Change Tunnel TCP MSS (e.g. 1200) & Re-Apply Immediately\n'
        printf '  3) Toggle Foreign NIC Offload Disable (tx/gso/tso off) [%s]\n' "${DISABLE_OFFLOAD:-on}"
        printf '  4) Verify Rule 0 Removal Now (Fix local routing loop)\n'
        printf '  5) Show Current NIC Offload, qdisc, TCPMSS & Kernel Status\n'
        printf '  0) Back to Main Menu\n'
        local choice
        read -r -p "Choose [0-5]: " choice
        case "$choice" in
            1)
                HIGH_TRAFFIC_TUNE="on"
                save_global_prefs
                apply_high_traffic_tuning "auto"
                pause_key
                ;;
            2)
                if ! select_tunnel "Select tunnel to change TCP MSS"; then
                    pause_key
                    continue
                fi
                local new_mss
                read -r -p "Enter new TCP MSS for [${TUN_NAME}] (536-1460) [${MSS:-1200}]: " new_mss
                new_mss="${new_mss:-1200}"
                if [[ "$new_mss" =~ ^[0-9]+$ ]] && (( new_mss >= 536 && new_mss <= 1460 )); then
                    MSS="$new_mss"
                    save_config
                    if [[ "$ROLE" == "foreign" ]]; then
                        apply_foreign
                    else
                        log "MSS=${MSS} saved on Iran config (future ODIN1 tokens will include MSS=${MSS})."
                    fi
                else
                    err "Invalid MSS value."
                fi
                pause_key
                ;;
            3)
                if [[ "${DISABLE_OFFLOAD:-on}" == "on" ]]; then
                    DISABLE_OFFLOAD="off"
                    if [[ -n "$dev" ]] && command -v ethtool >/dev/null 2>&1; then
                        ethtool -K "$dev" tx on gso on tso on >/dev/null 2>&1 || true
                    fi
                else
                    DISABLE_OFFLOAD="on"
                    if [[ -n "$dev" ]] && command -v ethtool >/dev/null 2>&1; then
                        ethtool -K "$dev" tx off gso off tso off >/dev/null 2>&1 || true
                    fi
                fi
                save_global_prefs
                log "Foreign NIC offload disable set to: ${DISABLE_OFFLOAD}"
                pause_key
                ;;
            4)
                ensure_local_rule_at_1000
                ip -4 rule show | head -n 6
                pause_key
                ;;
            5)
                printf '\n--- sysctl High-Traffic Values ---\n'
                sysctl net.core.default_qdisc net.ipv4.tcp_congestion_control net.ipv4.tcp_synack_retries net.ipv4.tcp_max_syn_backlog net.core.rmem_default net.core.rmem_max net.core.wmem_max net.core.netdev_max_backlog net.ipv4.tcp_mtu_probing 2>/dev/null || true
                printf '\n--- Live NIC qdisc (%s) ---\n' "${dev:-?}"
                [[ -n "$dev" ]] && tc qdisc show dev "$dev" 2>/dev/null || true
                printf '\n--- NIC Offload (%s) ---\n' "${dev:-?}"
                check_offload_status "$dev"
                printf '\n--- Active mangle TCPMSS Rules ---\n'
                iptables -t mangle -S PREROUTING 2>/dev/null | grep TCPMSS || true
                iptables -t mangle -S OUTPUT 2>/dev/null | grep TCPMSS || true
                printf '\n--- Policy Rules ---\n'
                ip -4 rule show | head -n 8
                pause_key
                ;;
            0) return ;;
            *) err "Invalid selection." ;;
        esac
    done
}

install_persistence() {
    self_install_cli 1

    if [[ -x "$INSTALL_BIN" ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        local old_unit
        for old_unit in odin-offload-off.service odin-fix-rule0.service; do
            if [[ -f "/etc/systemd/system/${old_unit}" ]]; then
                systemctl disable --now "$old_unit" >/dev/null 2>&1 || true
                rm -f "/etc/systemd/system/${old_unit}"
            fi
        done

        cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Odin Tunnel (DSR Asymmetric L3 Multi-Mode + High-Traffic Tuning)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${INSTALL_BIN} apply
ExecStop=${INSTALL_BIN} stop

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable odin-tunnel.service >/dev/null 2>&1 || true
        log "Systemd persistence enabled: odin-tunnel.service (CLI: odin-tunnel)"
    elif [[ ! -x "$INSTALL_BIN" ]]; then
        warn "Running via process substitution; save script to ${INSTALL_BIN} for reboot persistence & odin-tunnel command."
    else
        warn "systemd not detected; rules are active now but will not persist after reboot."
    fi
}

# ==============================================================================
# Interactive Setup Wizards
# ==============================================================================

prompt_mode() {
    printf '\nSelect Odin Tunnel Mode:\n'
    printf '  1) Standard GUE        (IPVS-TUN over UDP -- lowest overhead, fastest)\n'
    printf '  2) Advanced GUE        (IPVS-TUN GUE + udp2raw FakeTCP/AES -- anti-DPI)\n'
    printf '  3) WireGuard DSR       (Kernel L3 WireGuard -- encrypted & authenticated)\n'
    printf '  4) AmneziaWG DSR       (Obfuscated WireGuard -- encrypted + anti-DPI)\n'
    printf '  5) GUE over WS+TLS     (wstunnel over Cloudflare/Arvan CDN + Clean IP)\n'
    printf '  6) AmneziaWG WS+TLS    (Encrypted Anti-DPI + wstunnel CDN + Clean IP)\n'
    printf '  7) Raw GRE DSR         (Kernel L3 Proto 47 -- Zero UDP loss, highest speed)\n'
    printf '  8) Raw IPIP DSR        (Kernel L3 Proto 4 -- Minimal overhead, zero UDP loss)\n'
    printf '  9) Fake-IP Spoof DSR   (Blackout DSR: FakeTCP/AES, GRE, or IPIP + Fake IPs)\n'
    printf ' 10) ProNet TCP Spoof    (WaterWall RawSocket+NFQUEUE -- Full Blackout Non-DSR)\n'
    printf ' 11) SOCKS5 + DSR        (Upload via SOCKS5 UDP/TCP AEAD + Direct DSR Download)\n'
    local choice
    while true; do
        read -r -p "Choose mode [1-11]: " choice
        case "$choice" in
            1) MODE="gue"; return 0 ;;
            2) MODE="gue_udp2raw"; return 0 ;;
            3) MODE="wireguard"; return 0 ;;
            4) MODE="amneziawg"; return 0 ;;
            5) MODE="gue_wstunnel"; return 0 ;;
            6) MODE="amneziawg_wstunnel"; return 0 ;;
            7) MODE="gre"; return 0 ;;
            8) MODE="ipip"; return 0 ;;
            9) MODE="spoof_fakeip"; return 0 ;;
           10) MODE="pronet_spoof"; return 0 ;;
           11) MODE="socks_dsr"; return 0 ;;
            *) err "Invalid choice. Enter 1 through 10." ;;
        esac
    done
}

prompt_ipv4() {
    local prompt_text="$1" default_val="$2" var_name="$3" input
    while true; do
        if [[ -n "$default_val" ]]; then
            read -r -p "${prompt_text} [${default_val}]: " input
            input="${input:-$default_val}"
        else
            read -r -p "${prompt_text}: " input
        fi
        if valid_ipv4 "$input"; then
            printf -v "$var_name" '%s' "$input"
            return 0
        fi
        err "Invalid IPv4 address: ${input}"
    done
}

prompt_ports_and_proto() {
    local def_ports="${PORTS:-45454}" def_proto="${PROTO:-both}" input
    while true; do
        read -r -p "Inbound port(s) to forward (comma-separated, e.g. 45454 or 45454,8443) [${def_ports}]: " input
        input="${input:-$def_ports}"
        input="${input// /}"
        if valid_ports_list "$input"; then
            PORTS="$input"
            break
        fi
        err "Invalid port list: ${input}"
    done

    while true; do
        read -r -p "Inbound protocol (both / tcp / udp) [${def_proto}]: " input
        input="${input:-$def_proto}"
        input="${input,,}"
        if [[ "$input" == "both" || "$input" == "tcp" || "$input" == "udp" ]]; then
            PROTO="$input"
            break
        fi
        err "Enter 'both', 'tcp', or 'udp'."
    done
}

prompt_tunnel_name() {
    local default_name="$1" var_name="$2" input clean
    while true; do
        read -r -p "Tunnel Name (letters/numbers/-/_) [${default_name}]: " input
        input="${input:-$default_name}"
        clean="$(sanitize_tun_name "$input")"
        if valid_tun_name "$clean"; then
            printf -v "$var_name" '%s' "$clean"
            return 0
        fi
        err "Invalid tunnel name. Use 1-20 chars: a-z, 0-9, '-', '_' (e.g. odin4-sky1)."
    done
}

wizard_iran() {
    printf '\n%s=== ODIN TUNNEL -- ADD / RECONFIGURE IRAN TUNNEL ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    migrate_legacy_single_conf
    load_global_prefs

    local def_name tname is_existing=0
    def_name="$(suggest_next_tun_name "ir")"
    local existing_list
    existing_list="$(list_tunnel_names | paste -sd, - || true)"
    if [[ -n "$existing_list" ]]; then
        printf '%sExisting tunnels on this server:%s %s\n' "$C_DIM" "$C_RESET" "$existing_list"
        printf '%sTip:%s Enter a NEW name to add another tunnel, or an existing name to reconfigure it.\n' "$C_DIM" "$C_RESET"
    fi
    prompt_tunnel_name "$def_name" tname

    if [[ -f "$(tunnel_conf_path "$tname")" ]]; then
        is_existing=1
        load_tunnel "$tname" || true
        log "Reconfiguring existing tunnel [${tname}] (slot ${TUN_SLOT})..."
    else
        reset_tunnel_vars
        TUN_NAME="$tname"
        TUN_SLOT="$(allocate_free_slot "$tname")"
        set_tunnel_derived_vars
        log "Creating NEW tunnel [${TUN_NAME}] (assigned slot ${TUN_SLOT})..."
    fi

    local old_ir="${IR_IP:-}" old_kh="${KH_IP:-}"
    local old_ports="${PORTS:-45454}" old_proto="${PROTO:-both}"
    local old_raw_port="${RAW_PORT:-}"

    prompt_mode

    local auto_ir
    auto_ir="$(detect_public_ip)"
    prompt_ipv4 "Iran Server Public IPv4 (VIP for clients)" "${old_ir:-$auto_ir}" IR_IP
    prompt_ipv4 "Foreign Server Public IPv4 (Exit server)" "${old_kh}" KH_IP
    if [[ "$IR_IP" == "$KH_IP" ]]; then
        err "Iran IP and Foreign IP cannot be identical."
        pause_key
        return
    fi

    local relay_inp=""
    read -r -p "Optional 3-Hop RELAY Server IPv4 (Enter for direct 2-hop DSR) [${RELAY_IP:-}]: " relay_inp
    relay_inp="${relay_inp:-${RELAY_IP:-}}"
    relay_inp="${relay_inp// /}"
    if [[ -n "$relay_inp" ]]; then
        if valid_ipv4 "$relay_inp" && [[ "$relay_inp" != "$IR_IP" && "$relay_inp" != "$KH_IP" ]]; then
            RELAY_IP="$relay_inp"
        else
            err "Invalid Relay IPv4 (must differ from Iran & Foreign IPs). Ignoring."
            RELAY_IP=""
        fi
    else
        RELAY_IP=""
    fi

    PORTS="$old_ports"
    PROTO="$old_proto"
    prompt_ports_and_proto
    check_iran_inbound_port_conflicts "$IR_IP" "$PORTS" "$TUN_NAME"

    local def_ir_tp def_kh_tp input
    if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then
        if (( is_existing == 1 )) && valid_port "${IR_TUN_PORT:-}"; then
            def_ir_tp="$IR_TUN_PORT"
        else
            def_ir_tp="$(pick_free_udp_tun_port "$(default_ir_tun_port_for_mode "$MODE")" "$TUN_NAME")"
        fi
        if (( is_existing == 1 )) && valid_port "${KH_TUN_PORT:-}"; then
            def_kh_tp="$KH_TUN_PORT"
        else
            def_kh_tp="$(( $(default_kh_tun_port_for_mode "$MODE") + TUN_SLOT - 1 ))"
        fi
        printf '%sTip:%s Asymmetric ports (Iran != Foreign) avoid stateful UDP drops.\n' "$C_DIM" "$C_RESET"
        printf '%sTip:%s If multiple Iran servers share ONE Foreign server, use a unique Foreign port per Iran (e.g. 31821, 31822...).\n' "$C_DIM" "$C_RESET"
        while true; do
            read -r -p "Iran Tunnel Listen UDP port [${def_ir_tp}]: " input
            input="${input:-$def_ir_tp}"
            if valid_port "$input"; then
                IR_TUN_PORT="$input"
                break
            fi
            err "Invalid port."
        done
        while true; do
            read -r -p "Foreign Tunnel Listen UDP port [${def_kh_tp}]: " input
            input="${input:-$def_kh_tp}"
            if valid_port "$input"; then
                KH_TUN_PORT="$input"
                TUN_PORT="$input"
                break
            fi
            err "Invalid port."
        done
    elif [[ "$MODE" == "gre" || "$MODE" == "ipip" || "$MODE" == "spoof_fakeip" || "$MODE" == "pronet_spoof" ]]; then
        TUN_PORT="5555"
        IR_TUN_PORT="5555"
        KH_TUN_PORT="5555"
        log "${MODE^^} uses raw IP encapsulation (no UDP/TCP tunnel port needed)."
    elif [[ "$MODE" == "socks_dsr" ]]; then
        :
    else
        if (( is_existing == 1 )) && valid_port "${TUN_PORT:-}"; then
            def_kh_tp="$TUN_PORT"
        else
            def_kh_tp="$(pick_free_udp_tun_port "$(default_tun_port_for_mode "$MODE")" "$TUN_NAME")"
        fi
        while true; do
            read -r -p "Tunnel UDP port [${def_kh_tp}]: " input
            input="${input:-$def_kh_tp}"
            if valid_port "$input"; then
                TUN_PORT="$input"
                IR_TUN_PORT="$input"
                KH_TUN_PORT="$input"
                break
            fi
            err "Invalid port."
        done
    fi

    if [[ "$MODE" == "gue_udp2raw" ]]; then
        local def_rp
        if (( is_existing == 1 )) && valid_port "${old_raw_port:-}"; then
            def_rp="$old_raw_port"
        else
            def_rp="$(pick_free_raw_tcp_port 4433 "$TUN_NAME")"
        fi
        while true; do
            read -r -p "udp2raw External FakeTCP Port [${def_rp}]: " input
            input="${input:-$def_rp}"
            if valid_port "$input"; then
                RAW_PORT="$input"
                break
            fi
            err "Invalid port."
        done
        local gen_key
        gen_key="$(rand_hex 24)"
        read -r -p "udp2raw Encryption Key [${gen_key}]: " input
        RAW_KEY="${input:-$gen_key}"
    elif [[ "$MODE" == "gue_wstunnel" || "$MODE" == "amneziawg_wstunnel" ]]; then
        RAW_PORT="4433"
        RAW_KEY=""
        read -r -p "WS+TLS Domain / Host / SNI (e.g. tun.yourdomain.com, Enter for direct IP) [${WS_HOST:-}]: " input
        WS_HOST="${input:-${WS_HOST:-}}"
        read -r -p "Optional Clean CDN IPv4 (e.g. Cloudflare/Arvan clean IP, Enter to use Host/IP) [${WS_CONNECT_IP:-}]: " input
        WS_CONNECT_IP="${input:-${WS_CONNECT_IP:-}}"
        local def_wsp="${WS_PORT:-443}"
        while true; do
            read -r -p "WS+TLS External Port (e.g. 443, 2053, 2083, 2087, 8443) [${def_wsp}]: " input
            input="${input:-$def_wsp}"
            if valid_port "$input"; then
                WS_PORT="$input"
                break
            fi
            err "Invalid port."
        done
        local def_wspath="${WS_PATH:-odin-$(rand_hex 12)}"
        read -r -p "WS Secret Path Prefix [${def_wspath}]: " input
        WS_PATH="${input:-$def_wspath}"
        local tls_ans
        read -r -p "Use TLS (wss://)? [Y/n]: " tls_ans
        tls_ans="${tls_ans:-Y}"
        if [[ "${tls_ans,,}" == "y" || "${tls_ans,,}" == "yes" ]]; then
            WS_USE_TLS="on"
        else
            WS_USE_TLS="off"
        fi
    elif [[ "$MODE" == "spoof_fakeip" ]]; then
        RAW_PORT="4433"
        RAW_KEY=""
        WS_HOST=""
        WS_CONNECT_IP=""
        WS_PORT="443"
        WS_PATH=""
        WS_USE_TLS="on"
        printf '\n%s--- Two-Way Fake-IP Spoofing Settings ---%s\n' "$C_CYAN" "$C_RESET"
        printf '%sTip:%s Iran sends outer packets with src=FAKE_IR_IP -> dst=KH_IP.\n' "$C_DIM" "$C_RESET"
        printf '%sTip:%s Foreign sends outer packets with src=FAKE_KH_IP -> dst=IR_IP.\n' "$C_DIM" "$C_RESET"
        printf '%sTip:%s If Iran cannot spoof outgoing IPs, set Fake Iran IP = real Iran IP (%s).\n' "$C_DIM" "$C_RESET" "$IR_IP"
        prompt_ipv4 "Fake Source IPv4 for IRAN (spoofed Iran -> Foreign)" "${FAKE_IR_IP:-8.8.8.8}" FAKE_IR_IP
        prompt_ipv4 "Fake Source IPv4 for FOREIGN (spoofed Foreign -> Iran)" "${FAKE_KH_IP:-1.1.1.1}" FAKE_KH_IP
        local c_ans
        read -r -p "Carrier protocol (faketcp / gre / ipip) [${SPOOF_CARRIER:-faketcp}]: " c_ans
        c_ans="${c_ans:-${SPOOF_CARRIER:-faketcp}}"
        c_ans="${c_ans,,}"
        if [[ "$c_ans" == "faketcp" ]]; then
            SPOOF_CARRIER="faketcp"
            local def_rp
            def_rp="$(pick_free_raw_tcp_port 443 "$TUN_NAME")"
            while true; do
                read -r -p "FakeTCP External Port (e.g. 443, 80, 4433) [${def_rp}]: " input
                input="${input:-$def_rp}"
                if valid_port "$input"; then
                    RAW_PORT="$input"
                    break
                fi
                err "Invalid port."
            done
            local gen_key
            gen_key="$(rand_hex 24)"
            read -r -p "FakeTCP Encryption Key [${gen_key}]: " input
            RAW_KEY="${input:-$gen_key}"
            ensure_udp2raw || { pause_key; return; }
        elif [[ "$c_ans" == "ipip" ]]; then
            SPOOF_CARRIER="ipip"
        else
            SPOOF_CARRIER="gre"
        fi
    elif [[ "$MODE" == "socks_dsr" ]]; then
        printf '\n%s--- SOCKS5 Upload + DSR Download Settings ---%s\n' "$C_CYAN" "$C_RESET"
        local st_ans
        read -r -p "SOCKS5 Transport (socks_udp [recommended] / socks_tcp) [${SOCKS_TRANSPORT:-socks_udp}]: " st_ans
        st_ans="${st_ans:-${SOCKS_TRANSPORT:-socks_udp}}"
        if [[ "$st_ans" == "socks_tcp" ]]; then SOCKS_TRANSPORT="socks_tcp"; else SOCKS_TRANSPORT="socks_udp"; fi
        read -r -p "SOCKS5 Proxy Host/IP [${SOCKS_HOST:-}]: " input
        SOCKS_HOST="${input:-${SOCKS_HOST:-}}"
        [[ -n "$SOCKS_HOST" ]] || { err "SOCKS5 Host is required."; pause_key; return; }
        read -r -p "SOCKS5 Proxy Port [${SOCKS_PORT:-1080}]: " input
        SOCKS_PORT="${input:-${SOCKS_PORT:-1080}}"
        valid_port "$SOCKS_PORT" || { err "Invalid SOCKS5 port."; pause_key; return; }
        read -r -p "SOCKS5 Username (optional, Enter for no auth) [${SOCKS_USER:-}]: " input
        SOCKS_USER="${input:-${SOCKS_USER:-}}"
        if [[ -n "$SOCKS_USER" ]]; then
            read -r -s -p "SOCKS5 Password (leave blank to keep existing): " input
            printf '\n'
            [[ -n "$input" ]] && SOCKS_PASS="$input"
        else
            SOCKS_PASS=""
        fi
        local def_kh_p
        def_kh_p="$(pick_free_udp_tun_port 38443 "$TUN_NAME")"
        read -r -p "Foreign Carrier Listen Port [${KH_TUN_PORT:-$def_kh_p}]: " input
        KH_TUN_PORT="${input:-${KH_TUN_PORT:-$def_kh_p}}"
        TUN_PORT="$KH_TUN_PORT"
        IR_TUN_PORT="$KH_TUN_PORT"
        RAW_KEY="${RAW_KEY:-$(rand_hex 32)}"
        ensure_socks_dsr || { pause_key; return; }
    elif [[ "$MODE" == "pronet_spoof" ]]; then
        WS_HOST=""
        WS_CONNECT_IP=""
        WS_PORT="443"
        WS_PATH=""
        WS_USE_TLS="on"
        SPOOF_CARRIER="waterwall"
        printf '\n%s--- ProNet TCP IP-Spoofing Settings (WaterWall RawSocket + NFQUEUE) ---%s\n' "$C_CYAN" "$C_RESET"
        printf '%sTip:%s Use dedicated fake/whitelisted IPs (must NOT equal real Iran or Foreign IPs).\n' "$C_DIM" "$C_RESET"
        while true; do
            prompt_ipv4 "Fake Source IPv4 sent by IRAN (Iran -> Foreign)" "${FAKE_IR_IP:-8.8.8.8}" FAKE_IR_IP
            if [[ "$FAKE_IR_IP" != "$IR_IP" && "$FAKE_IR_IP" != "$KH_IP" ]]; then break; fi
            err "Fake Iran IP must differ from real Iran & Foreign IPs so SSH/management is not captured."
        done
        while true; do
            prompt_ipv4 "Fake Source IPv4 sent by FOREIGN (Foreign -> Iran)" "${FAKE_KH_IP:-1.1.1.1}" FAKE_KH_IP
            if [[ "$FAKE_KH_IP" != "$IR_IP" && "$FAKE_KH_IP" != "$KH_IP" ]]; then break; fi
            err "Fake Foreign IP must differ from real Iran & Foreign IPs so SSH/management is not captured."
        done
        local dir_ans
        read -r -p "Connection direction (reverse / direct) [${SPOOF_DIR:-reverse}]: " dir_ans
        dir_ans="${dir_ans:-${SPOOF_DIR:-reverse}}"
        dir_ans="${dir_ans,,}"
        if [[ "$dir_ans" == "direct" ]]; then
            SPOOF_DIR="direct"
        else
            SPOOF_DIR="reverse"
        fi
        local def_rp
        def_rp="$(pick_free_raw_tcp_port 28443 "$TUN_NAME")"
        while true; do
            read -r -p "Base Carrier TCP Port (e.g. 28443, 443, 8443) [${def_rp}]: " input
            input="${input:-$def_rp}"
            if valid_port "$input"; then
                RAW_PORT="$input"
                break
            fi
            err "Invalid port."
        done
        RAW_KEY="$(rand_hex 32)"
        ensure_waterwall || { pause_key; return; }
    else
        RAW_PORT="4433"
        RAW_KEY=""
        WS_HOST=""
        WS_CONNECT_IP=""
        WS_PORT="443"
        WS_PATH=""
        WS_USE_TLS="on"
        FAKE_IR_IP=""
        FAKE_KH_IP=""
        SPOOF_CARRIER="gre"
        SPOOF_DIR="reverse"
    fi

    local def_mss
    def_mss="$(default_mss_for_mode "$MODE")"
    while true; do
        read -r -p "Foreign TCP MSS Clamp [${def_mss}]: " input
        input="${input:-$def_mss}"
        if [[ "$input" =~ ^[0-9]+$ ]] && (( input >= 536 && input <= 1460 )); then
            MSS="$input"
            break
        fi
        err "MSS must be between 536 and 1460."
    done

    if (( is_existing == 0 )) || [[ -z "${TUN_IR_IP:-}" || -z "${TUN_KH_IP:-}" ]]; then
        generate_unique_tun_subnet "$IR_IP" "$TUN_SLOT"
    fi

    IR_PRIV=""; IR_PUB=""; KH_PRIV=""; KH_PUB=""; PSK=""
    AWG_JC=""; AWG_JMIN=""; AWG_JMAX=""; AWG_S1=""; AWG_S2=""
    AWG_H1=""; AWG_H2=""; AWG_H3=""; AWG_H4=""

    if [[ "$MODE" == "gue_udp2raw" ]]; then
        ensure_udp2raw || { pause_key; return; }
    elif [[ "$MODE" == "gue_wstunnel" ]]; then
        ensure_wstunnel || { pause_key; return; }
    elif [[ "$MODE" == "wireguard" ]]; then
        ensure_wireguard || { pause_key; return; }
        generate_wg_keypair; IR_PRIV="$_GEN_PRIV"; IR_PUB="$_GEN_PUB"
        generate_wg_keypair; KH_PRIV="$_GEN_PRIV"; KH_PUB="$_GEN_PUB"
        PSK="$(generate_wg_psk)"
    elif [[ "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then
        ensure_amneziawg || { pause_key; return; }
        if [[ "$MODE" == "amneziawg_wstunnel" ]]; then
            ensure_wstunnel || { pause_key; return; }
        fi
        generate_wg_keypair; IR_PRIV="$_GEN_PRIV"; IR_PUB="$_GEN_PUB"
        generate_wg_keypair; KH_PRIV="$_GEN_PRIV"; KH_PUB="$_GEN_PUB"
        PSK="$(generate_wg_psk)"
        generate_awg_params
    fi

    cleanup_legacy_installations
    ROLE="iran"
    TUN_ENABLED="1"
    IFACE="$(detect_iface)"
    save_config
    apply_iran
    install_persistence

    local token
    token="$(encode_setup_token)"
    printf '\n%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%sODIN TUNNEL [%s] -- IRAN SERVER READY!%s\n' "$C_BOLD$C_GREEN" "$TUN_NAME" "$C_RESET"
    if [[ -n "${RELAY_IP:-}" ]]; then
        printf '1) On your 3-Hop RELAY server (%s), run: sudo odin-tunnel -> Option 3\n' "$RELAY_IP"
        printf '2) On your FOREIGN Exit server (%s), run: sudo odin-tunnel -> Option 2\n' "$KH_IP"
        printf 'and paste this SAME Setup Token on both:\n\n'
    else
        printf 'On your FOREIGN server (%s), run: sudo odin-tunnel -> Option 2\n' "$KH_IP"
        printf 'and paste this Setup Token:\n\n'
    fi
    printf '%s%s%s\n\n' "$C_BOLD$C_YELLOW" "$token" "$C_RESET"
    printf '%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    pause_key
}

wizard_foreign() {
    printf '\n%s=== ODIN TUNNEL -- ADD / RECONFIGURE FOREIGN TUNNEL ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    migrate_legacy_single_conf
    load_global_prefs
    reset_tunnel_vars

    local use_token token
    read -r -p "Do you have a Setup Token from the Iran server? [Y/n]: " use_token
    use_token="${use_token:-Y}"

    local suggested_name=""
    if [[ "${use_token,,}" == "y" || "${use_token,,}" == "yes" ]]; then
        while true; do
            read -r -p "Paste Setup Token (starts with ODIN1: or DSR1:, '0' to cancel): " token
            if [[ "$token" == "0" || -z "$token" ]]; then
                return
            fi
            if decode_setup_token "$token"; then
                log "Token decoded successfully!"
                printf '  Mode:      %s\n' "$(mode_label "$MODE")"
                printf '  Iran IP:   %s\n' "$IR_IP"
                printf '  Foreign:   %s\n' "$KH_IP"
                printf '  Ports:     %s (%s)\n' "$PORTS" "$PROTO"
                printf '  Tun Ports: Iran=%s <-> Foreign=%s | Sub: %s<->%s | MSS: %s\n' \
                    "$IR_TUN_PORT" "$KH_TUN_PORT" "$TUN_IR_IP" "$TUN_KH_IP" "$MSS"
                if [[ -n "${RELAY_IP:-}" ]]; then printf '  3-Hop Rly: %s\n' "$RELAY_IP"; fi
                if [[ "$MODE" == "gue_udp2raw" ]]; then printf '  FakeTCP:   %s\n' "$RAW_PORT"; fi
                if [[ "$MODE" == "gue_wstunnel" || "$MODE" == "amneziawg_wstunnel" ]]; then printf '  WS+TLS:    %s:%s (Host=%s, Path=%s, TLS=%s)\n' "${WS_CONNECT_IP:-direct}" "${WS_PORT:-443}" "${WS_HOST:-none}" "${WS_PATH:-none}" "${WS_USE_TLS:-on}"; fi
                if [[ "$MODE" == "spoof_fakeip" ]]; then printf '  Fake-IPs:  IranSrc=%s | ForeignSrc=%s | Carrier=%s\n' "${FAKE_IR_IP:-real}" "${FAKE_KH_IP:-real}" "${SPOOF_CARRIER:-gre}"; fi
                if [[ "$MODE" == "pronet_spoof" ]]; then printf '  ProNet:    Dir=%s | FakeIR=%s | FakeKH=%s | CarrierTCP=%s\n' "${SPOOF_DIR:-reverse}" "${FAKE_IR_IP}" "${FAKE_KH_IP}" "${RAW_PORT}"; fi
                suggested_name="$(sanitize_tun_name "${TOKEN_TUN_NAME:-}")"
                break
            else
                err "Invalid Setup Token. Make sure you copied the full ODIN1:... string."
            fi
        done
    else
        prompt_mode
        local auto_kh
        auto_kh="$(detect_public_ip)"
        prompt_ipv4 "Iran Server Public IPv4 (VIP)" "" IR_IP
        prompt_ipv4 "Foreign Server Public IPv4 (this server)" "${auto_kh}" KH_IP
        prompt_ports_and_proto

        local def_ir_tp def_kh_tp input
        if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then
            def_ir_tp="$(default_ir_tun_port_for_mode "$MODE")"
            def_kh_tp="$(pick_free_udp_tun_port "$(default_kh_tun_port_for_mode "$MODE")")"
            read -r -p "Iran Tunnel Listen UDP port [${def_ir_tp}]: " input
            IR_TUN_PORT="${input:-$def_ir_tp}"
            read -r -p "Foreign Tunnel Listen UDP port [${def_kh_tp}]: " input
            KH_TUN_PORT="${input:-$def_kh_tp}"
            TUN_PORT="$KH_TUN_PORT"
        else
            def_kh_tp="$(pick_free_udp_tun_port "$(default_tun_port_for_mode "$MODE")")"
            read -r -p "Tunnel UDP port [${def_kh_tp}]: " input
            TUN_PORT="${input:-$def_kh_tp}"
            IR_TUN_PORT="$TUN_PORT"
            KH_TUN_PORT="$TUN_PORT"
        fi

        if [[ "$MODE" == "gue_udp2raw" ]]; then
            local def_rp
            def_rp="$(pick_free_raw_tcp_port 4433)"
            read -r -p "udp2raw External FakeTCP Port [${def_rp}]: " input
            RAW_PORT="${input:-$def_rp}"
            read -r -p "udp2raw Encryption Key (must match Iran): " RAW_KEY
            [[ -n "$RAW_KEY" ]] || { err "Key cannot be empty."; pause_key; return; }
        fi

        local def_mss
        def_mss="$(default_mss_for_mode "$MODE")"
        read -r -p "TCP MSS Clamp [${def_mss}]: " input
        MSS="${input:-$def_mss}"

        if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then
            read -r -p "Foreign Private Key (from Iran wizard): " KH_PRIV
            read -r -p "Iran Public Key (from Iran wizard): " IR_PUB
            read -r -p "Preshared Key (optional, press Enter if none): " PSK
            if [[ "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then
                read -r -p "AmneziaWG Jc: " AWG_JC
                read -r -p "AmneziaWG Jmin: " AWG_JMIN
                read -r -p "AmneziaWG Jmax: " AWG_JMAX
                read -r -p "AmneziaWG S1: " AWG_S1
                read -r -p "AmneziaWG S2: " AWG_S2
                read -r -p "AmneziaWG H1: " AWG_H1
                read -r -p "AmneziaWG H2: " AWG_H2
                read -r -p "AmneziaWG H3: " AWG_H3
                read -r -p "AmneziaWG H4: " AWG_H4
            fi
        fi
    fi

    if [[ -z "$suggested_name" ]]; then
        suggested_name="$(suggest_next_tun_name "kh")"
    fi
    local existing_list
    existing_list="$(list_tunnel_names | paste -sd, - || true)"
    if [[ -n "$existing_list" ]]; then
        printf '%sExisting tunnels on this server:%s %s\n' "$C_DIM" "$C_RESET" "$existing_list"
    fi
    prompt_tunnel_name "$suggested_name" TUN_NAME

    if [[ -f "$(tunnel_conf_path "$TUN_NAME")" ]]; then
        TUN_SLOT="$(sed -n 's/^TUN_SLOT="\?\([0-9]*\)"\?/\1/p' "$(tunnel_conf_path "$TUN_NAME")" | head -n 1 || echo 1)"
        log "Updating existing Foreign tunnel [${TUN_NAME}] (keeping slot ${TUN_SLOT})..."
    else
        TUN_SLOT="$(allocate_free_slot "$TUN_NAME")"
        log "Creating NEW Foreign tunnel [${TUN_NAME}] (assigned slot ${TUN_SLOT})..."
    fi
    set_tunnel_derived_vars

    # Check local port conflicts with OTHER active tunnels on Foreign
    local used_udp
    used_udp="$(get_used_local_udp_ports "$TUN_NAME")"
    if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then
        if printf '%s\n' "$used_udp" | grep -qx "$KH_TUN_PORT"; then
            err "Foreign UDP ListenPort ${KH_TUN_PORT} is ALREADY used by another tunnel on this server!"
            err "Re-run Iran Option 1 for this tunnel with a unique Foreign UDP port (e.g. $(pick_free_udp_tun_port "$((KH_TUN_PORT + 1))" "$TUN_NAME"))."
            pause_key
            return
        fi
    elif [[ "$MODE" == "gue_udp2raw" ]]; then
        local used_raw
        used_raw="$(get_used_local_raw_ports "$TUN_NAME")"
        if printf '%s\n' "$used_raw" | grep -qx "$RAW_PORT"; then
            err "udp2raw FakeTCP port ${RAW_PORT} is ALREADY used by another tunnel on this server!"
            pause_key
            return
        fi
    fi

    if [[ "$MODE" == "gue_udp2raw" || ( "$MODE" == "spoof_fakeip" && "${SPOOF_CARRIER:-gre}" == "faketcp" ) ]]; then
        ensure_udp2raw || { pause_key; return; }
    elif [[ "$MODE" == "gue_wstunnel" ]]; then
        ensure_wstunnel || { pause_key; return; }
    elif [[ "$MODE" == "wireguard" ]]; then
        ensure_wireguard || { pause_key; return; }
    elif [[ "$MODE" == "amneziawg" ]]; then
        ensure_amneziawg || { pause_key; return; }
    elif [[ "$MODE" == "amneziawg_wstunnel" ]]; then
        ensure_amneziawg || { pause_key; return; }
        ensure_wstunnel || { pause_key; return; }
    elif [[ "$MODE" == "pronet_spoof" ]]; then
        ensure_waterwall || { pause_key; return; }
    elif [[ "$MODE" == "socks_dsr" ]]; then
        ensure_socks_dsr || { pause_key; return; }
    fi

    cleanup_legacy_installations
    ROLE="foreign"
    TUN_ENABLED="1"
    IFACE="$(detect_iface)"
    save_config
    apply_foreign
    install_persistence

    printf '\n%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%sODIN TUNNEL [%s] -- FOREIGN SERVER READY!%s\n' "$C_BOLD$C_GREEN" "$TUN_NAME" "$C_RESET"
    printf '  1) In 3x-ui / Xray on this server, set Inbound Listen to empty or 0.0.0.0\n'
    printf '     on port(s): %s\n' "$PORTS"
    printf '  2) In your client config, set Server Address to: %s\n' "$IR_IP"
    printf '  3) Use Menu Option 5 (Testing & Diagnostics) to verify health & DSR!\n'
    printf '%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    pause_key
}

wizard_relay() {
    printf '\n%s=== ODIN TUNNEL -- ADD / RECONFIGURE 3-HOP RELAY SERVER ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    printf '%s3-Hop DSR Relay forwards Iran -> Relay -> Foreign Exit in pure kernel NAT (no spoofing needed on Relay).%s\n\n' "$C_DIM" "$C_RESET"
    migrate_legacy_single_conf
    load_global_prefs
    reset_tunnel_vars

    local token suggested_name=""
    while true; do
        read -r -p "Paste Setup Token from Iran (ODIN1:..., '0' to cancel): " token
        if [[ "$token" == "0" || -z "$token" ]]; then
            return
        fi
        if decode_setup_token "$token"; then
            log "Token decoded successfully!"
            printf '  Mode:       %s\n' "$(mode_label "$MODE")"
            printf '  Iran IP:    %s\n' "$IR_IP"
            printf '  Relay IP:   %s\n' "${RELAY_IP:-$(detect_public_ip)}"
            printf '  Exit IP:    %s\n' "$KH_IP"
            printf '  Tun Port:   %s (RAW=%s, WS=%s)\n' "$KH_TUN_PORT" "$RAW_PORT" "${WS_PORT:-443}"
            suggested_name="$(sanitize_tun_name "${TOKEN_TUN_NAME:-}")"
            break
        else
            err "Invalid Setup Token. Copy the full ODIN1:... string from the Iran server."
        fi
    done

    if [[ -z "${RELAY_IP:-}" ]]; then
        RELAY_IP="$(detect_public_ip)"
    fi
    if [[ -z "$suggested_name" ]]; then
        suggested_name="$(suggest_next_tun_name "rly")"
    fi
    prompt_tunnel_name "$suggested_name" TUN_NAME

    if [[ -f "$(tunnel_conf_path "$TUN_NAME")" ]]; then
        TUN_SLOT="$(sed -n 's/^TUN_SLOT="\?\([0-9]*\)"\?/\1/p' "$(tunnel_conf_path "$TUN_NAME")" | head -n 1 || echo 1)"
    else
        TUN_SLOT="$(allocate_free_slot "$TUN_NAME")"
    fi
    set_tunnel_derived_vars

    ROLE="relay"
    TUN_ENABLED="1"
    IFACE="$(detect_iface)"
    save_config
    apply_relay
    install_persistence

    printf '\n%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%sODIN TUNNEL [%s] -- 3-HOP RELAY SERVER READY!%s\n' "$C_BOLD$C_GREEN" "$TUN_NAME" "$C_RESET"
    printf '  Forwarding: Iran (%s) -> Relay (%s) -> Exit (%s)\n' "$IR_IP" "$RELAY_IP" "$KH_IP"
    printf '  Now paste the SAME ODIN1 token on your FOREIGN Exit server (%s) via Option 2.\n' "$KH_IP"
    printf '%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    pause_key
}

change_ports_wizard() {
    if ! select_tunnel "Select tunnel to change inbound ports"; then
        pause_key
        return
    fi
    printf '\nTunnel: [%s] | Role: %s | Mode: %s | Ports: %s (%s)\n' "$TUN_NAME" "$ROLE" "$MODE" "$PORTS" "$PROTO"
    prompt_ports_and_proto
    if [[ "$ROLE" == "iran" ]]; then
        check_iran_inbound_port_conflicts "$IR_IP" "$PORTS" "$TUN_NAME"
    fi
    save_config
    if [[ "$ROLE" == "iran" ]]; then
        apply_iran
        printf '\nUpdated Setup Token (re-run or update ports on Foreign too!):\n%s%s%s\n' \
            "$C_YELLOW" "$(encode_setup_token)" "$C_RESET"
    else
        apply_foreign
    fi
    pause_key
}

manage_tunnels_menu() {
    while true; do
        if ! select_tunnel "Manage Tunnels -- Pick a tunnel"; then
            return
        fi
        while true; do
            local st
            st="$(tunnel_runtime_state "$ROLE" "$MODE" "$WG_IF" "$AWG_IF" "$UDP2RAW_SERVICE_NAME" "$IR_IP")"
            printf '\n%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
            printf '%s|  TUNNEL: %-16s  [%s | %s | slot %s]%s\n' "$C_BOLD$C_CYAN" "$TUN_NAME" "${ROLE^^}" "$st" "$TUN_SLOT" "$C_RESET"
            printf '%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
            printf '  Route: %s -> %s | Mode: %s | Ports: %s (%s)\n' "$IR_IP" "$KH_IP" "$MODE" "$PORTS" "$PROTO"
            printf '  Tun:   IR:%s <-> KH:%s | Sub: %s <-> %s | MSS: %s\n\n' "$IR_TUN_PORT" "$KH_TUN_PORT" "$TUN_IR_IP" "$TUN_KH_IP" "$MSS"
            printf '  1) Show Foreign Setup Token (ODIN1:...)\n'
            printf '  2) Change Inbound Ports & Protocol\n'
            printf '  3) Change TCP MSS (currently %s)\n' "$MSS"
            printf '  4) Restart THIS Tunnel Only\n'
            printf '  5) Stop THIS Tunnel Only (Temporary)\n'
            printf '  6) Delete THIS Tunnel Permanently\n'
            printf '  0) Back\n'
            local ch
            read -r -p "Choose [0-6]: " ch
            case "$ch" in
                1)
                    if [[ "$ROLE" == "iran" ]]; then
                        printf '\nForeign Setup Token for [%s]:\n\n%s%s%s\n\n' "$TUN_NAME" "$C_BOLD$C_YELLOW" "$(encode_setup_token)" "$C_RESET"
                    else
                        warn "Setup Token is generated on the IRAN server."
                    fi
                    pause_key
                    ;;
                2)
                    prompt_ports_and_proto
                    if [[ "$ROLE" == "iran" ]]; then
                        check_iran_inbound_port_conflicts "$IR_IP" "$PORTS" "$TUN_NAME"
                    fi
                    save_config
                    if [[ "$ROLE" == "iran" ]]; then
                        apply_iran
                        printf '\nUpdated Setup Token:\n%s%s%s\n' "$C_YELLOW" "$(encode_setup_token)" "$C_RESET"
                    else
                        apply_foreign
                    fi
                    pause_key
                    ;;
                3)
                    local new_mss
                    read -r -p "New TCP MSS for [${TUN_NAME}] (536-1460) [1200]: " new_mss
                    new_mss="${new_mss:-1200}"
                    if [[ "$new_mss" =~ ^[0-9]+$ ]] && (( new_mss >= 536 && new_mss <= 1460 )); then
                        MSS="$new_mss"
                        save_config
                        if [[ "$ROLE" == "foreign" ]]; then
                            apply_foreign
                        else
                            log "Saved MSS=${MSS} for [${TUN_NAME}]."
                        fi
                    else
                        err "Invalid MSS."
                    fi
                    pause_key
                    ;;
                4)
                    TUN_ENABLED="1"
                    save_config
                    if [[ "$ROLE" == "iran" ]]; then apply_iran; elif [[ "$ROLE" == "relay" ]]; then apply_relay; else apply_foreign; fi
                    pause_key
                    ;;
                5)
                    teardown_runtime
                    log "Tunnel [${TUN_NAME}] stopped (other tunnels unaffected)."
                    pause_key
                    ;;
                6)
                    local ans
                    read -r -p "Permanently delete tunnel [${TUN_NAME}]? [y/N]: " ans
                    if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
                        teardown_runtime || true
                        rm -f "$CONF_FILE" "$WG_CONF" "$AWG_CONF"
                        log "Tunnel [${TUN_NAME}] deleted (other tunnels unaffected)."
                        pause_key
                        break
                    fi
                    ;;
                0) break ;;
                *) err "Invalid choice." ;;
            esac
        done
        if (( $(count_tunnels) <= 1 )); then
            return
        fi
    done
}

# ==============================================================================
# Realistic Pre-Flight Suite (ODINT3:) + Live End-to-End DSR Canary Proof
# ==============================================================================

cleanup_ir_test() {
    if (( _ODIN_IR_TEST_CLEANED == 1 )); then return 0; fi
    _ODIN_IR_TEST_CLEANED=1
    trap - INT TERM
    clean_ipt_by_tag "$TEST_COMMENT"
    log "Temporary Iran test rules cleaned up."
}

cleanup_kh_test() {
    if (( _ODIN_KH_TEST_CLEANED == 1 )); then return 0; fi
    _ODIN_KH_TEST_CLEANED=1
    trap - INT TERM
    clean_ipt_by_tag "$TEST_COMMENT"
    if (( _ODIN_KH_RESTORE_VIP == 1 )) && [[ -n "$_ODIN_KH_RESTORE_IP" ]]; then
        if ! lo_has_ipv4 "$_ODIN_KH_RESTORE_IP"; then
            ip addr add "${_ODIN_KH_RESTORE_IP}/32" dev lo 2>/dev/null || true
            log "Restored active DSR VIP ${_ODIN_KH_RESTORE_IP}/32 on lo."
        fi
    fi
    log "Temporary Foreign test rules cleaned up."
}

cleanup_canary() {
    if (( _ODIN_CANARY_CLEANED == 1 )); then return 0; fi
    _ODIN_CANARY_CLEANED=1
    trap - INT TERM
    clean_ipt_by_tag "$CANARY_COMMENT"
    if [[ -n "${_ODIN_CANARY_IPVS_PORT:-}" && -n "${_ODIN_CANARY_IR_IP:-}" ]] && command -v ipvsadm >/dev/null 2>&1; then
        ipvsadm -D -t "${_ODIN_CANARY_IR_IP}:${_ODIN_CANARY_IPVS_PORT}" 2>/dev/null || true
    fi
    _ODIN_CANARY_IPVS_PORT=""
    log "Temporary Canary rules cleaned up."
}

open_test_port_rules_iran() {
    local -a plist=()
    local item p1 p2
    iptables -I INPUT 1 -p tcp --dport "$T_CTRL_PORT" -m comment --comment "$TEST_COMMENT" -j ACCEPT

    IFS=',' read -r -a plist <<< "$T_P_GUE"
    for p1 in "${plist[@]}"; do
        if valid_port "$p1"; then
            iptables -I OUTPUT 1 -p udp --dport "$p1" -m comment --comment "$TEST_COMMENT" -j ACCEPT
        fi
    done

    IFS=',' read -r -a plist <<< "${T_WG_PAIRS},${T_AWG_PAIRS}"
    for item in "${plist[@]}"; do
        [[ -n "$item" && "$item" == *:* ]] || continue
        p1="${item%%:*}"
        p2="${item#*:}"
        if valid_port "$p1"; then
            iptables -I INPUT 1 -p udp --dport "$p1" -m comment --comment "$TEST_COMMENT" -j ACCEPT
        fi
        if valid_port "$p2"; then
            iptables -I OUTPUT 1 -p udp --dport "$p2" -m comment --comment "$TEST_COMMENT" -j ACCEPT
        fi
    done

    IFS=',' read -r -a plist <<< "$T_P_TCP"
    for p1 in "${plist[@]}"; do
        if valid_port "$p1"; then
            iptables -I OUTPUT 1 -p tcp --dport "$p1" -m comment --comment "$TEST_COMMENT" -j ACCEPT
        fi
    done

    iptables -I OUTPUT 1 -p 4 -m comment --comment "$TEST_COMMENT" -j ACCEPT
}

open_test_port_rules_foreign() {
    local -a plist=()
    local item p1 p2

    IFS=',' read -r -a plist <<< "$T_P_GUE"
    for p1 in "${plist[@]}"; do
        if valid_port "$p1"; then
            iptables -I INPUT 1 -p udp -s "$T_IR_IP" --dport "$p1" -m comment --comment "$TEST_COMMENT" -j ACCEPT
        fi
    done

    IFS=',' read -r -a plist <<< "${T_WG_PAIRS},${T_AWG_PAIRS}"
    for item in "${plist[@]}"; do
        [[ -n "$item" && "$item" == *:* ]] || continue
        p1="${item%%:*}"
        p2="${item#*:}"
        if valid_port "$p2"; then
            iptables -I INPUT 1 -p udp -s "$T_IR_IP" --dport "$p2" -m comment --comment "$TEST_COMMENT" -j ACCEPT
        fi
        if valid_port "$p1"; then
            iptables -I OUTPUT 1 -p udp -d "$T_IR_IP" --dport "$p1" -m comment --comment "$TEST_COMMENT" -j ACCEPT
        fi
    done

    IFS=',' read -r -a plist <<< "$T_P_TCP"
    for p1 in "${plist[@]}"; do
        if valid_port "$p1"; then
            iptables -I INPUT 1 -p tcp -s "$T_IR_IP" --dport "$p1" -m comment --comment "$TEST_COMMENT" -j ACCEPT
        fi
    done

    iptables -I INPUT 1 -p 4 -s "$T_IR_IP" -m comment --comment "$TEST_COMMENT" -j ACCEPT
}

build_default_sport_probe() {
    local out="" p
    if [[ -n "${PORTS:-}" ]]; then
        local -a plist=()
        IFS=',' read -r -a plist <<< "$PORTS"
        for p in "${plist[@]}"; do
            if [[ "$p" == "2096" ]]; then continue; fi
            if valid_port "$p"; then
                if [[ -z "$out" ]]; then out="$p"; elif [[ ",${out}," != *",${p},"* ]]; then out="${out},${p}"; fi
                if (( $(printf '%s' "$out" | tr ',' '\n' | wc -l) >= 2 )); then break; fi
            fi
        done
    fi
    if [[ -z "$out" ]]; then
        out="$DEFAULT_TEST_SPORT_PROBE"
    elif [[ ",${out}," != *",8443,"* ]]; then
        out="${out},8443"
    fi
    printf '%s' "$out"
}

token_test_iran() {
    printf '\n%s=== AUTO PRE-FLIGHT TEST v3: IRAN AGENT (GENERATES ODINT3 TOKEN) ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    install_pkgs python3 tcpdump iptables ss

    load_config 2>/dev/null || true
    local auto_ir
    auto_ir="$(detect_public_ip)"
    prompt_ipv4 "Iran Server Public IPv4" "${IR_IP:-$auto_ir}" T_IR_IP

    T_CTRL_PORT="$(pick_free_tcp_port 4449 14449 24449 34449)"
    T_SPOOF_PORTS="$DEFAULT_TEST_SPOOF_PORTS"
    T_SPORT_PROBE="$(build_default_sport_probe)"
    T_P_GUE="$DEFAULT_TEST_GUE_PORTS"
    T_WG_PAIRS="$DEFAULT_TEST_WG_PAIRS"
    T_AWG_PAIRS="$DEFAULT_TEST_AWG_PAIRS"
    T_P_TCP="$DEFAULT_TEST_TCP_PORTS"
    T_EXTRA_IPS=""

    local extra_inp
    read -r -p "Optional: Other Iran IP(s) to spoof-test (e.g. another DC server, Enter to skip): " extra_inp
    extra_inp="${extra_inp// /}"
    if [[ -n "$extra_inp" ]]; then
        if valid_ipv4_list "$extra_inp"; then
            T_EXTRA_IPS="$extra_inp"
        else
            warn "Invalid extra IP list ignored: ${extra_inp}"
        fi
    fi

    printf '\nDefault v3 pre-flight plan:\n'
    printf '  Control TCP  : %s\n' "$T_CTRL_PORT"
    printf '  Spoof Dst    : %s (Control SYN/SYN-ACK/UDP + Spoof matrix)\n' "$T_SPOOF_PORTS"
    printf '  Xray sport(s): %s (tested with real-option SYN-ACK + 1200B PSH+ACK)\n' "$T_SPORT_PROBE"
    printf '  Std GUE UDP  : %s (small + 1200B packets)\n' "$T_P_GUE"
    printf '  WG Pairs     : %s (IR:KH, bound sockets + sustained data)\n' "$T_WG_PAIRS"
    printf '  AWG Pairs    : %s (IR:KH, junk+init bursts + sustained data)\n' "$T_AWG_PAIRS"
    printf '  AdvGUE TCP   : %s (handshake + 2KB echo)\n' "$T_P_TCP"

    local use_def
    read -r -p "Use this test plan? [Y/n]: " use_def
    use_def="${use_def:-Y}"
    if [[ "${use_def,,}" != "y" && "${use_def,,}" != "yes" ]]; then
        local inp
        read -r -p "Control TCP port [${T_CTRL_PORT}]: " inp; inp="${inp:-$T_CTRL_PORT}"; if valid_port "$inp"; then T_CTRL_PORT="$inp"; fi
        read -r -p "Spoof destination port(s) [${T_SPOOF_PORTS}]: " inp; inp="${inp:-$T_SPOOF_PORTS}"; inp="${inp// /}"; if valid_ports_list "$inp"; then T_SPOOF_PORTS="$inp"; fi
        read -r -p "Xray source port(s) for SYN-ACK [${T_SPORT_PROBE}]: " inp; inp="${inp:-$T_SPORT_PROBE}"; inp="${inp// /}"; if valid_ports_list "$inp"; then T_SPORT_PROBE="$inp"; fi
        read -r -p "Standard GUE UDP port(s) [${T_P_GUE}]: " inp; inp="${inp:-$T_P_GUE}"; inp="${inp// /}"; if valid_ports_list "$inp"; then T_P_GUE="$inp"; fi
        read -r -p "WG pairs IR:KH [${T_WG_PAIRS}]: " inp; inp="${inp:-$T_WG_PAIRS}"; inp="${inp// /}"; if valid_port_pairs_list "$inp"; then T_WG_PAIRS="$inp"; fi
        read -r -p "AWG pairs IR:KH [${T_AWG_PAIRS}]: " inp; inp="${inp:-$T_AWG_PAIRS}"; inp="${inp// /}"; if valid_port_pairs_list "$inp"; then T_AWG_PAIRS="$inp"; fi
        read -r -p "Advanced GUE TCP port(s) [${T_P_TCP}]: " inp; inp="${inp:-$T_P_TCP}"; inp="${inp// /}"; if valid_ports_list "$inp"; then T_P_TCP="$inp"; fi
    fi

    if port_is_listening_tcp "$T_CTRL_PORT"; then
        warn "Control TCP port ${T_CTRL_PORT} appears to be in use! Binding may fail."
    fi

    T_SECRET="$(rand_hex 24)"
    local test_token
    test_token="$(encode_test_token)"

    _ODIN_IR_TEST_CLEANED=0
    trap cleanup_ir_test INT TERM
    clean_ipt_by_tag "$TEST_COMMENT"
    open_test_port_rules_iran

    printf '\n%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%sODIN TUNNEL -- IRAN TEST AGENT v3 READY!%s\n' "$C_BOLD$C_GREEN" "$C_RESET"
    printf 'On your FOREIGN server, open Testing Menu -> Option 2\n'
    printf 'and paste this one-time Test Token (waiting up to 5 minutes, Ctrl+C to cancel):\n\n'
    printf '%s%s%s\n\n' "$C_BOLD$C_YELLOW" "$test_token" "$C_RESET"
    printf '%s================================================================%s\n\n' "$C_GREEN" "$C_RESET"

    python3 - "$T_IR_IP" "$T_CTRL_PORT" "$T_SPOOF_PORTS" "$T_SECRET" <<'PYEOF' || true
import json
import os
import re
import select
import socket
import struct
import subprocess
import sys
import threading
import time

ir_ip = sys.argv[1]
ctrl_port = int(sys.argv[2])
spoof_ports = sorted({int(x) for x in sys.argv[3].split(",") if x.strip()})
secret = sys.argv[4]
secret_b = secret.encode()

seq_prefix = int(secret[:8], 16) & 0xFFFF0000
if seq_prefix == 0:
    seq_prefix = 0x5A3C0000

events_lock = threading.Lock()
tcp_events = set()   # (dst_port, src_ip, ftag, seq, tcp_len)
udp_events = set()   # (dst_port, src_ip, sport, udp_len)
stop_event = threading.Event()
sniffer_ready = threading.Event()
td_proc = None

pair_lock = threading.Lock()
pair_stop = threading.Event()
pair_thread = None
pair_socks = {}
pair_rx = {}

def _run_tcpdump(cmd):
    return subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        bufsize=1,
    )

def start_spoof_sniffer():
    global td_proc
    port_expr = " or ".join(f"dst port {p}" for p in spoof_ports)
    bpf = f"dst host {ir_ip} and (tcp or udp) and ({port_expr})"

    cmd_q = ["tcpdump", "-l", "-nn", "-i", "any", "-Q", "in", bpf]
    cmd_plain = ["tcpdump", "-l", "-nn", "-i", "any", bpf]

    try:
        td_proc = _run_tcpdump(cmd_q)
        time.sleep(0.25)
        if td_proc.poll() is not None:
            td_proc = _run_tcpdump(cmd_plain)
            time.sleep(0.25)
    except Exception as e:
        print(f"[WARN] Could not start tcpdump: {e}", flush=True)
        sniffer_ready.set()
        return

    def drain_stderr(pipe):
        try:
            for line in pipe:
                if "listening on" in line.lower():
                    sniffer_ready.set()
        except Exception:
            pass
        sniffer_ready.set()

    if td_proc.stderr is not None:
        threading.Thread(target=drain_stderr, args=(td_proc.stderr,), daemon=True).start()
    else:
        sniffer_ready.set()

    tcp_pat = re.compile(
        r"\bIP\s+(\d+\.\d+\.\d+\.\d+)\.(\d+)\s+>\s+(\d+\.\d+\.\d+\.\d+)\.(\d+):\s+Flags\s+\[([^\]]+)\](?:.*?\bseq\s+(\d+)(?::\d+)?)?(?:.*?\blength\s+(\d+))?"
    )
    udp_pat = re.compile(
        r"\bIP\s+(\d+\.\d+\.\d+\.\d+)\.(\d+)\s+>\s+(\d+\.\d+\.\d+\.\d+)\.(\d+):\s+UDP,\s+length\s+(\d+)",
        re.IGNORECASE,
    )

    assert td_proc.stdout is not None
    for line in td_proc.stdout:
        if stop_event.is_set():
            break
        if " Out " in line:
            continue

        m_tcp = tcp_pat.search(line)
        if m_tcp:
            src_ip = m_tcp.group(1)
            dst_ip = m_tcp.group(3)
            dst_port = int(m_tcp.group(4))
            flags = m_tcp.group(5)
            seq_s = m_tcp.group(6)
            len_s = m_tcp.group(7)
            if dst_ip != ir_ip or dst_port not in spoof_ports or not seq_s:
                continue
            seq = int(seq_s)
            if (seq & 0xFFFF0000) != seq_prefix:
                continue
            tcp_len = int(len_s) if len_s is not None else 0
            if "S" in flags and "." not in flags and "R" not in flags and "F" not in flags:
                ftag = "S"
            elif "S" in flags and "." in flags:
                ftag = "SA"
            elif "P" in flags and "." in flags:
                ftag = "PA"
            else:
                continue
            with events_lock:
                tcp_events.add((dst_port, src_ip, ftag, seq, tcp_len))
            continue

        m_udp = udp_pat.search(line)
        if m_udp:
            src_ip = m_udp.group(1)
            sport = int(m_udp.group(2))
            dst_ip = m_udp.group(3)
            dst_port = int(m_udp.group(4))
            ulen = int(m_udp.group(5))
            if dst_ip != ir_ip or dst_port not in spoof_ports:
                continue
            with events_lock:
                udp_events.add((dst_port, src_ip, sport, ulen))

def close_pair_listeners_fn():
    global pair_thread
    pair_stop.set()
    if pair_thread is not None:
        pair_thread.join(timeout=1.5)
        pair_thread = None
    with pair_lock:
        for s in list(pair_socks.values()):
            try:
                s.close()
            except Exception:
                pass
        pair_socks.clear()

def open_pair_listeners_fn(ir_ports):
    global pair_thread
    close_pair_listeners_fn()
    pair_stop.clear()
    bound = []
    busy = {}
    with pair_lock:
        pair_rx.clear()
        for p in sorted({int(x) for x in ir_ports}):
            try:
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                s.bind(("0.0.0.0", p))
                pair_socks[p] = s
                bound.append(p)
            except Exception as e:
                busy[str(p)] = str(e)

    def responder_loop():
        while not pair_stop.is_set() and not stop_event.is_set():
            with pair_lock:
                slist = list(pair_socks.values())
            if not slist:
                break
            try:
                r, _, _ = select.select(slist, [], [], 0.2)
            except Exception:
                break
            for s in r:
                try:
                    data, addr = s.recvfrom(4096)
                except Exception:
                    continue
                if secret_b not in data:
                    continue
                try:
                    idx = data.index(secret_b)
                    tail = data[idx + len(secret_b):]
                    # Format: <secret>:WG_INIT:<pid>:<seq> | :AWG_INIT:<pid>:<seq> | :DATA:<pid>:<seq>
                    if not tail.startswith(b":"):
                        continue
                    parts = tail.split(b":")
                    if len(parts) < 4:
                        continue
                    kind = parts[1].decode("ascii", errors="ignore")
                    pid = parts[2].decode("ascii", errors="ignore")
                    rseq = parts[3].split(b"\x00", 1)[0].decode("ascii", errors="ignore")
                    key = f"{kind}:{pid}"
                    with pair_lock:
                        pair_rx[key] = pair_rx.get(key, 0) + 1
                    if kind == "WG_INIT":
                        hdr = f"ODIN_WG_R:{secret}:{pid}:{rseq}:".encode()
                        resp = hdr.ljust(92, b"\x00")[:92]
                    elif kind == "AWG_INIT":
                        hdr = f"ODIN_AWG_R:{secret}:{pid}:{rseq}:".encode()
                        resp = hdr.ljust(224, b"\x00")[:224]
                    elif kind == "DATA":
                        hdr = f"ODIN_DATA_R:{secret}:{pid}:{rseq}:".encode()
                        resp = hdr.ljust(128, b"\x00")[:128]
                    else:
                        continue
                    s.sendto(resp, addr)
                except Exception:
                    pass

    if bound:
        pair_thread = threading.Thread(target=responder_loop, daemon=True)
        pair_thread.start()
        time.sleep(0.15)
    return bound, busy

def probe_udp_gue(host, port, sec_b, timeout_s=1.4):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout_s)
    small_ok = 0
    large_ok = 0
    rtts = []
    try:
        for i in range(3):
            pkt = b"\x00\x04\x00\x00\x45\x00\x00\x3c" + os.urandom(12) + sec_b + f":S{i}".encode()
            t0 = time.monotonic()
            try:
                s.sendto(pkt, (host, port))
                data, _ = s.recvfrom(2048)
                if data.startswith(b"PONG_GUE:") and sec_b in data:
                    small_ok += 1
                    rtts.append((time.monotonic() - t0) * 1000.0)
            except Exception:
                pass
            time.sleep(0.12)

        for i in range(3):
            head = b"\x00\x04\x00\x00\x45\x00\x04\xb0" + os.urandom(12) + sec_b + f":L{i}:".encode()
            pkt = head.ljust(1200, b"G")
            try:
                s.sendto(pkt, (host, port))
                data, _ = s.recvfrom(2048)
                if data.startswith(b"PONG_GUE_L:") and sec_b in data:
                    large_ok += 1
            except Exception:
                pass
            time.sleep(0.15)
    finally:
        s.close()
    return {
        "port": port,
        "sent": 3,
        "replies": small_ok,
        "large_replies": large_ok,
        "avg_ms": round(sum(rtts) / len(rtts), 1) if rtts else None,
    }

def probe_udp_legacy(host, port, payloads, expect_prefix, sec_b, junk_packets=0, timeout_s=1.5):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout_s)
    rtts = []
    try:
        for _ in range(junk_packets):
            try:
                s.sendto(os.urandom(64), (host, port))
            except Exception:
                pass
            time.sleep(0.05)
        for payload in payloads:
            t0 = time.monotonic()
            try:
                s.sendto(payload, (host, port))
                data, _ = s.recvfrom(2048)
                if data.startswith(expect_prefix) and sec_b in data:
                    rtts.append((time.monotonic() - t0) * 1000.0)
            except Exception:
                pass
            time.sleep(0.12)
    finally:
        s.close()
    return {
        "port": port,
        "sent": len(payloads),
        "replies": len(rtts),
        "avg_ms": round(sum(rtts) / len(rtts), 1) if rtts else None,
    }

def probe_tcp(host, port, secret_str, attempts=2):
    rtts = []
    bulk_ok = False
    last_err = ""
    for _ in range(attempts):
        t0 = time.monotonic()
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(3.5)
        try:
            s.connect((host, port))
            s.sendall(f"PING_TCP:{secret_str}\n".encode())
            data = s.recv(512)
            rtt = round((time.monotonic() - t0) * 1000.0, 1)
            if f"PONG_TCP:{secret_str}".encode() in data:
                rtts.append(rtt)
                # Also verify 2KB bulk exchange (catches mid-stream RST/DPI)
                payload = (f"BULK:{secret_str}:".encode() + (b"B" * 2048))[:2048] + b"\n"
                s.sendall(payload)
                rx_buf = b""
                while len(rx_buf) < 16:
                    chunk = s.recv(1024)
                    if not chunk:
                        break
                    rx_buf += chunk
                if f"BULK_OK:{secret_str}".encode() in rx_buf:
                    bulk_ok = True
            else:
                last_err = "unexpected reply"
        except Exception as e:
            last_err = str(e)
        finally:
            s.close()
        time.sleep(0.15)
    if rtts:
        return {
            "port": port,
            "ok": True,
            "bulk_ok": bulk_ok,
            "rtt_ms": min(rtts),
            "hits": len(rtts),
            "attempts": attempts,
            "err": "",
        }
    return {"port": port, "ok": False, "bulk_ok": False, "rtt_ms": None, "hits": 0, "attempts": attempts, "err": last_err}

def probe_raw_ipip(host, sec_b):
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_RAW, 4)
        inner_hdr = struct.pack(
            "!BBHHHBBH4s4s",
            0x45, 0, 20 + len(sec_b), 0x1234, 0, 64, 17, 0,
            socket.inet_aton("10.66.66.1"),
            socket.inet_aton("10.66.66.2"),
        )
        pkt = inner_hdr + sec_b
        sent = 0
        for _ in range(3):
            s.sendto(pkt, (host, 0))
            sent += 1
            time.sleep(0.12)
        s.close()
        return {"sent": sent, "err": ""}
    except Exception as e:
        return {"sent": 0, "err": str(e)}

sniffer_thread = threading.Thread(target=start_spoof_sniffer, daemon=True)
sniffer_thread.start()
sniffer_ready.wait(timeout=2.0)

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.settimeout(300.0)
try:
    srv.bind(("0.0.0.0", ctrl_port))
    srv.listen(5)
except Exception as e:
    stop_event.set()
    print(f"[ERROR] Could not bind control port {ctrl_port}: {e}", flush=True)
    sys.exit(1)

print(f"[INFO] Waiting for Foreign Test Runner on {ir_ip}:{ctrl_port} ...", flush=True)

try:
    while True:
        try:
            conn, addr = srv.accept()
        except socket.timeout:
            print("[WARN] Timed out waiting for Foreign server (300s).", flush=True)
            break

        peer_ip = addr[0]
        conn.settimeout(120.0)
        f = conn.makefile("rwb", buffering=0)

        def send_json(obj):
            f.write((json.dumps(obj) + "\n").encode())

        authed = False
        finished = False
        try:
            while True:
                raw_line = f.readline()
                if not raw_line:
                    break
                try:
                    msg = json.loads(raw_line.decode("utf-8", errors="ignore"))
                except Exception:
                    continue

                cmd = msg.get("cmd", "")
                if not authed:
                    if cmd == "hello" and msg.get("secret") == secret:
                        authed = True
                        print(f"[INFO] Foreign server connected & authenticated: {peer_ip}", flush=True)
                        send_json({
                            "ok": True,
                            "proto": 3,
                            "ir_ip": ir_ip,
                            "peer_ip": peer_ip,
                            "seq_prefix": seq_prefix,
                        })
                    else:
                        send_json({"ok": False, "err": "unauthorized"})
                        break
                    continue

                if cmd == "reset_events":
                    with events_lock:
                        tcp_events.clear()
                        udp_events.clear()
                    send_json({"ok": True})

                elif cmd == "get_events":
                    with events_lock:
                        t_snap = [list(x) for x in tcp_events]
                        u_snap = [list(x) for x in udp_events]
                    send_json({"ok": True, "tcp": t_snap, "udp": u_snap})

                elif cmd == "open_pair_listeners":
                    ir_ports = msg.get("ir_ports", [])
                    bound, busy = open_pair_listeners_fn(ir_ports)
                    print(f"[INFO] Bound UDP pair listeners on Iran: {bound} (busy: {list(busy.keys())})", flush=True)
                    send_json({"ok": True, "bound": bound, "busy": busy})

                elif cmd == "get_pair_stats":
                    with pair_lock:
                        snap = dict(pair_rx)
                    send_json({"ok": True, "rx": snap})

                elif cmd == "close_pair_listeners":
                    close_pair_listeners_fn()
                    send_json({"ok": True})

                elif cmd == "run_probes":
                    gue_ports = [int(p) for p in msg.get("gue_ports", [])]
                    wg_ports = [int(p) for p in msg.get("wg_ports", [])]
                    awg_ports = [int(p) for p in msg.get("awg_ports", [])]
                    tcp_ports = [int(p) for p in msg.get("tcp_ports", [])]
                    print(f"[INFO] Running GUE / AdvGUE / IPIP probes to {peer_ip} ...", flush=True)

                    results = {"gue": {}, "wg": {}, "awg": {}, "tcp": {}, "ipip": {}}

                    def worker_gue():
                        for p in gue_ports:
                            results["gue"][str(p)] = probe_udp_gue(peer_ip, p, secret_b)

                    def worker_wg():
                        for p in wg_ports:
                            pkts = [b"\x01\x00\x00\x00" + os.urandom(4) + secret_b + os.urandom(148 - 8 - len(secret_b)) for _ in range(3)]
                            results["wg"][str(p)] = probe_udp_legacy(peer_ip, p, pkts, b"\x02\x00\x00\x00", secret_b)

                    def worker_awg():
                        for p in awg_ports:
                            pkts = [b"\x7a\x3c\x91\x5e" + secret_b + os.urandom(156) for _ in range(3)]
                            results["awg"][str(p)] = probe_udp_legacy(peer_ip, p, pkts, b"\x8b\x4d\xa2\x6f", secret_b, junk_packets=2)

                    def worker_tcp():
                        for p in tcp_ports:
                            results["tcp"][str(p)] = probe_tcp(peer_ip, p, secret, attempts=2)

                    def worker_ipip():
                        results["ipip"] = probe_raw_ipip(peer_ip, secret_b)

                    threads = [
                        threading.Thread(target=worker_gue),
                        threading.Thread(target=worker_tcp),
                        threading.Thread(target=worker_ipip),
                    ]
                    if wg_ports:
                        threads.append(threading.Thread(target=worker_wg))
                    if awg_ports:
                        threads.append(threading.Thread(target=worker_awg))
                    for t in threads:
                        t.start()
                    for t in threads:
                        t.join()

                    send_json({"ok": True, "results": results})

                elif cmd == "finish":
                    report = msg.get("report", "")
                    if report:
                        print("\n" + report, flush=True)
                    send_json({"ok": True})
                    finished = True
                    break
        except Exception as e:
            print(f"[WARN] Session error with {peer_ip}: {e}", flush=True)
        finally:
            close_pair_listeners_fn()
            try:
                f.close()
                conn.close()
            except Exception:
                pass

        if finished:
            break
except KeyboardInterrupt:
    print("\n[INFO] Interrupted by user.", flush=True)
finally:
    stop_event.set()
    close_pair_listeners_fn()
    if td_proc is not None:
        try:
            td_proc.terminate()
            td_proc.wait(timeout=2)
        except Exception:
            try:
                td_proc.kill()
            except Exception:
                pass
    try:
        srv.close()
    except Exception:
        pass
PYEOF

    cleanup_ir_test
    pause_key
}

token_test_foreign() {
    printf '\n%s=== AUTO PRE-FLIGHT TEST v3: FOREIGN RUNNER (PASTE ODINT3 TOKEN) ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    install_pkgs python3 tcpdump iptables

    local token
    while true; do
        read -r -p "Paste Test Token from Iran (ODINT3: / ODINT2: / ODINT1: / DSRT1:, '0' to cancel): " token
        if [[ "$token" == "0" || -z "$token" ]]; then
            return
        fi
        if decode_test_token "$token"; then
            log "Token v${T_VER} decoded: Iran=${T_IR_IP} | Ctrl=${T_CTRL_PORT} | Spoof=[${T_SPOOF_PORTS}]"
            printf '  Xray sport(s)=[%s] | GUE=[%s] | AdvGUE=[%s]\n' "$T_SPORT_PROBE" "$T_P_GUE" "$T_P_TCP"
            printf '  WG Pairs=[%s]\n  AWG Pairs=[%s]\n' "$T_WG_PAIRS" "$T_AWG_PAIRS"
            if [[ -n "$T_EXTRA_IPS" ]]; then printf '  Extra Iran IPs (from token): %s\n' "$T_EXTRA_IPS"; fi
            break
        else
            err "Invalid Test Token. Make sure you copied the full ODINT3:... string."
        fi
    done

    local extra_kh=""
    read -r -p "Optional: Extra Iran IP(s) to spoof-test from Foreign (comma-separated, Enter to skip): " extra_kh
    extra_kh="${extra_kh// /}"
    if [[ -n "$extra_kh" ]]; then
        if valid_ipv4_list "$extra_kh"; then
            if [[ -n "$T_EXTRA_IPS" ]]; then
                T_EXTRA_IPS="${T_EXTRA_IPS},${extra_kh}"
            else
                T_EXTRA_IPS="$extra_kh"
            fi
        else
            warn "Invalid extra IP list ignored: ${extra_kh}"
        fi
    fi

    _ODIN_KH_TEST_CLEANED=0
    _ODIN_KH_RESTORE_VIP=0
    _ODIN_KH_RESTORE_IP="$T_IR_IP"
    trap cleanup_kh_test INT TERM

    if lo_has_ipv4 "$T_IR_IP"; then
        warn "Active DSR VIP (${T_IR_IP}/32) is currently bound on lo on this Foreign server."
        local ans
        read -r -p "Temporarily remove ${T_IR_IP}/32 from lo during this test and restore right after? [Y/n]: " ans
        ans="${ans:-Y}"
        if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
            ip addr del "${T_IR_IP}/32" dev lo 2>/dev/null || true
            _ODIN_KH_RESTORE_VIP=1
            log "Temporarily suspended ${T_IR_IP}/32 on lo for testing (will auto-restore)."
        else
            warn "Keeping ${T_IR_IP}/32 on lo may cause connection to Iran control port to fail."
        fi
    fi

    local loc_rule0="0"
    if has_local_rule_at_pref 0; then
        loc_rule0="1"
    fi
    local loc_if loc_offload
    loc_if="$(detect_iface)"
    loc_offload="$(check_offload_status "$loc_if" | tr '\n' ';')"

    clean_ipt_by_tag "$TEST_COMMENT"
    open_test_port_rules_foreign

    printf '\nRunning Odin Tunnel v%s realistic pre-flight diagnostics...\n\n' "$APP_VERSION"

    python3 - "$APP_VERSION" "$T_IR_IP" "$T_CTRL_PORT" "$T_SPOOF_PORTS" "$T_SPORT_PROBE" "$T_P_GUE" "$T_WG_PAIRS" "$T_AWG_PAIRS" "$T_P_TCP" "$T_EXTRA_IPS" "$T_SECRET" "$loc_rule0" "$loc_offload" <<'PYEOF' || true
import json
import os
import select
import socket
import struct
import subprocess
import sys
import threading
import time

app_version = sys.argv[1]
ir_ip = sys.argv[2]
ctrl_port = int(sys.argv[3])
spoof_ports = [int(x) for x in sys.argv[4].split(",") if x.strip()]
sport_probes = [int(x) for x in sys.argv[5].split(",") if x.strip()]
gue_ports = [int(x) for x in sys.argv[6].split(",") if x.strip()]

def parse_pairs(raw):
    out = []
    seen = set()
    for item in raw.split(","):
        item = item.strip()
        if not item or ":" not in item:
            continue
        a, b = item.split(":", 1)
        pair = (int(a), int(b))
        if pair not in seen:
            seen.add(pair)
            out.append(pair)
    return out

wg_pairs = parse_pairs(sys.argv[7])
awg_pairs = parse_pairs(sys.argv[8])
tcp_ports = [int(x) for x in sys.argv[9].split(",") if x.strip()]
extra_ips_raw = [x.strip() for x in sys.argv[10].split(",") if x.strip()]
secret = sys.argv[11]
loc_rule0 = sys.argv[12] == "1"
loc_offload = sys.argv[13]
secret_b = secret.encode()

extra_ips = []
for ip in extra_ips_raw:
    if ip != ir_ip and ip not in extra_ips:
        extra_ips.append(ip)

def compute_ir_neighbor(ip_str):
    parts = [int(x) for x in ip_str.split(".")]
    last = parts[3]
    if last <= 1:
        parts[3] = 2
    elif last >= 254:
        parts[3] = 253
    else:
        parts[3] = last + 1
    return ".".join(str(x) for x in parts)

def checksum16(data):
    if len(data) % 2 == 1:
        data += b"\x00"
    s = 0
    for i in range(0, len(data), 2):
        s += (data[i] << 8) + data[i + 1]
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return (~s) & 0xFFFF

# Realistic 12-byte Linux TCP options: MSS=1280, NOP, NOP, SACK Permitted, NOP, Window Scale 7
REAL_TCP_OPTS = b"\x02\x04\x05\x00\x01\x01\x04\x02\x01\x03\x03\x07"

def build_raw_tcp(src_ip, dst_ip, sport, dst_port, seq, mode="S", ip_id=1000, use_options=False, payload=b""):
    src_b = socket.inet_aton(src_ip)
    dst_b = socket.inet_aton(dst_ip)
    if mode == "S":
        flags = 0x02
        ack = 0
    elif mode == "SA":
        flags = 0x12
        ack = (seq + 7777) & 0xFFFFFFFF
    elif mode == "PA":
        flags = 0x18
        ack = (seq + 7777) & 0xFFFFFFFF
    else:
        raise ValueError(f"Unsupported TCP mode: {mode}")

    opts = REAL_TCP_OPTS if (use_options and mode in ("S", "SA")) else b""
    doff = ((20 + len(opts)) // 4) << 4
    tcp_zero = struct.pack("!HHLLBBHHH", sport, dst_port, seq & 0xFFFFFFFF, ack, doff, flags, 32120, 0, 0) + opts
    pseudo = struct.pack("!4s4sBBH", src_b, dst_b, 0, socket.IPPROTO_TCP, len(tcp_zero) + len(payload))
    tcp_csum = checksum16(pseudo + tcp_zero + payload)
    tcp_hdr = struct.pack("!HHLLBBHHH", sport, dst_port, seq & 0xFFFFFFFF, ack, doff, flags, 32120, tcp_csum, 0) + opts

    total_len = 20 + len(tcp_hdr) + len(payload)
    ip_zero = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total_len, ip_id & 0xFFFF, 0x4000, 64, socket.IPPROTO_TCP, 0, src_b, dst_b)
    ip_csum = checksum16(ip_zero)
    ip_hdr = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total_len, ip_id & 0xFFFF, 0x4000, 64, socket.IPPROTO_TCP, ip_csum, src_b, dst_b)
    return ip_hdr + tcp_hdr + payload

def build_raw_udp(src_ip, dst_ip, sport, dst_port, payload, ip_id=2000):
    src_b = socket.inet_aton(src_ip)
    dst_b = socket.inet_aton(dst_ip)
    ulen = 8 + len(payload)
    udp_zero = struct.pack("!HHHH", sport, dst_port, ulen, 0)
    pseudo = struct.pack("!4s4sBBH", src_b, dst_b, 0, socket.IPPROTO_UDP, ulen)
    udp_csum = checksum16(pseudo + udp_zero + payload)
    if udp_csum == 0:
        udp_csum = 0xFFFF
    udp_hdr = struct.pack("!HHHH", sport, dst_port, ulen, udp_csum)

    total_len = 20 + ulen
    ip_zero = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total_len, ip_id & 0xFFFF, 0x4000, 64, socket.IPPROTO_UDP, 0, src_b, dst_b)
    ip_csum = checksum16(ip_zero)
    ip_hdr = struct.pack("!BBHHHBBH4s4s", 0x45, 0, total_len, ip_id & 0xFFFF, 0x4000, 64, socket.IPPROTO_UDP, ip_csum, src_b, dst_b)
    return ip_hdr + udp_hdr + payload

recv_counts = {"gue": {}, "gue_l": {}, "tcp": {}, "ipip": 0}
recv_lock = threading.Lock()
stop_event = threading.Event()
busy_ports = []
td_ipip = None

def start_foreign_responders():
    socks = {}

    for p in gue_ports:
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("0.0.0.0", p))
            socks[s] = ("udp_gue", p)
            with recv_lock:
                recv_counts["gue"][str(p)] = 0
                recv_counts["gue_l"][str(p)] = 0
        except Exception as e:
            busy_ports.append(f"GUE {p}/udp busy ({e})")

    for p in tcp_ports:
        try:
            st = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            st.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            st.bind(("0.0.0.0", p))
            st.listen(5)
            socks[st] = ("tcp", p)
            with recv_lock:
                recv_counts["tcp"][str(p)] = 0
        except Exception as e:
            busy_ports.append(f"AdvGUE {p}/tcp busy ({e})")

    while not stop_event.is_set() and socks:
        try:
            r, _, _ = select.select(list(socks.keys()), [], [], 0.25)
        except Exception:
            break
        for s in r:
            kind, port = socks[s]
            try:
                if kind == "udp_gue":
                    data, addr = s.recvfrom(4096)
                    if secret_b in data:
                        if len(data) >= 1000:
                            with recv_lock:
                                recv_counts["gue_l"][str(port)] = recv_counts["gue_l"].get(str(port), 0) + 1
                            s.sendto(b"PONG_GUE_L:" + secret_b, addr)
                        else:
                            with recv_lock:
                                recv_counts["gue"][str(port)] = recv_counts["gue"].get(str(port), 0) + 1
                            s.sendto(b"PONG_GUE:" + secret_b, addr)
                else:
                    conn, _ = s.accept()
                    conn.settimeout(3.0)
                    buf = b""
                    while b"\n" not in buf and len(buf) < 512:
                        c = conn.recv(256)
                        if not c:
                            break
                        buf += c
                    if secret_b in buf and b"PING_TCP:" in buf:
                        with recv_lock:
                            recv_counts["tcp"][str(port)] = recv_counts["tcp"].get(str(port), 0) + 1
                        conn.sendall(b"PONG_TCP:" + secret_b + b"\n")
                        # Handle optional 2KB bulk echo check
                        rest = buf.split(b"\n", 1)[1] if b"\n" in buf else b""
                        while len(rest) < 2048:
                            c = conn.recv(2048)
                            if not c:
                                break
                            rest += c
                        if secret_b in rest and b"BULK:" in rest and len(rest) >= 1900:
                            conn.sendall(b"BULK_OK:" + secret_b + b"\n")
                    conn.close()
            except Exception:
                pass

    for s in list(socks.keys()):
        try:
            s.close()
        except Exception:
            pass

def start_ipip_sniffer():
    global td_ipip
    bpf = f"ip proto 4 and src host {ir_ip}"
    try:
        td_ipip = subprocess.Popen(
            ["tcpdump", "-l", "-nn", "-i", "any", "-Q", "in", bpf],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1
        )
        time.sleep(0.2)
        if td_ipip.poll() is not None:
            td_ipip = subprocess.Popen(
                ["tcpdump", "-l", "-nn", "-i", "any", bpf],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1
            )
    except Exception:
        return
    assert td_ipip.stdout is not None
    for line in td_ipip.stdout:
        if stop_event.is_set():
            break
        if " Out " not in line and ir_ip in line:
            with recv_lock:
                recv_counts["ipip"] += 1

def test_wg_awg_pair(kind, ir_p, kh_p, pair_id, is_awg=False):
    """Exact bound-socket symmetric/asymmetric test with AWG junk+init bursts + sustained data."""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("0.0.0.0", kh_p))
        s.settimeout(0.3)
    except Exception as e:
        return {"ir_p": ir_p, "kh_p": kh_p, "skip": True, "err": f"KH {kh_p}/udp busy ({e})"}

    init_tag = "AWG_INIT" if is_awg else "WG_INIT"
    expect_pref = (b"ODIN_AWG_R:" if is_awg else b"ODIN_WG_R:") + secret_b + f":{pair_id}:".encode()
    data_pref = b"ODIN_DATA_R:" + secret_b + f":{pair_id}:".encode()
    init_len = 229 if is_awg else 148
    hs_ok = 0
    sust_ok = 0
    rtts = []

    try:
        # 3 handshake rounds matching real WG / AWG bursts
        for rnd in range(3):
            if is_awg:
                for _ in range(5):
                    s.sendto(os.urandom(55 + (rnd * 7) % 35), (ir_ip, ir_p))
                    time.sleep(0.005)
            hdr = f"{secret}:{init_tag}:{pair_id}:{rnd}:".encode()
            pkt = hdr.ljust(init_len, b"\x41")[:init_len]
            t0 = time.monotonic()
            s.sendto(pkt, (ir_ip, ir_p))
            deadline = t0 + 1.2
            got = False
            while time.monotonic() < deadline:
                s.settimeout(max(0.05, deadline - time.monotonic()))
                try:
                    data, addr = s.recvfrom(4096)
                    if addr[1] == ir_p and data.startswith(expect_pref):
                        rtts.append((time.monotonic() - t0) * 1000.0)
                        got = True
                        break
                except socket.timeout:
                    break
                except Exception:
                    break
            if got:
                hs_ok += 1
            if rnd < 2:
                time.sleep(0.65)

        # 5 sustained 128B packets (catches stateful drops triggered after handshake)
        for seq in range(5):
            hdr = f"{secret}:DATA:{pair_id}:{seq}:".encode()
            pkt = hdr.ljust(128, b"\x52")[:128]
            t0 = time.monotonic()
            s.sendto(pkt, (ir_ip, ir_p))
            deadline = t0 + 1.2
            got = False
            while time.monotonic() < deadline:
                s.settimeout(max(0.05, deadline - time.monotonic()))
                try:
                    data, addr = s.recvfrom(4096)
                    if addr[1] == ir_p and data.startswith(data_pref):
                        got = True
                        break
                except socket.timeout:
                    break
                except Exception:
                    break
            if got:
                sust_ok += 1
            time.sleep(0.22)
    finally:
        s.close()

    return {
        "ir_p": ir_p,
        "kh_p": kh_p,
        "pair_id": pair_id,
        "init_tag": init_tag,
        "skip": False,
        "hs_ok": hs_ok,
        "hs_sent": 3,
        "sust_ok": sust_ok,
        "sust_sent": 5,
        "avg_ms": round(sum(rtts) / len(rtts), 1) if rtts else None,
        "ok": (hs_ok >= 2 and sust_ok >= 3),
    }

threading.Thread(target=start_foreign_responders, daemon=True).start()
threading.Thread(target=start_ipip_sniffer, daemon=True).start()
time.sleep(0.5)

ctrl = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
ctrl.settimeout(120.0)
try:
    ctrl.connect((ir_ip, ctrl_port))
except Exception as e:
    stop_event.set()
    print(f"[ERROR] Cannot connect to Iran Test Agent at {ir_ip}:{ctrl_port} ({e})", flush=True)
    print("Make sure Option 1 (Iran Pre-Flight Agent v3) is running and Control TCP port is reachable.", flush=True)
    sys.exit(1)

local_ip = ctrl.getsockname()[0]
f = ctrl.makefile("rwb", buffering=0)

def rpc(obj):
    f.write((json.dumps(obj) + "\n").encode())
    line = f.readline()
    if not line:
        raise RuntimeError("Iran Test Agent closed the connection unexpectedly.")
    return json.loads(line.decode("utf-8"))

raw_sock = None
try:
    hello = rpc({"cmd": "hello", "secret": secret})
    if not hello.get("ok"):
        raise RuntimeError(f"Auth failed: {hello.get('err')}")
    ir_proto = int(hello.get("proto", 2))
    kh_seen_ip = hello.get("peer_ip", local_ip)
    seq_prefix = int(hello.get("seq_prefix", int(secret[:8], 16) & 0xFFFF0000))
    if seq_prefix == 0:
        seq_prefix = 0x5A3C0000

    if ir_proto < 3:
        print("[WARN] Iran server appears to be running an older odintunnel.sh (< v3.2.0).", flush=True)
        print("       Update odintunnel.sh on BOTH servers for full ODINT3 pair testing.", flush=True)

    raw_errors = []
    try:
        raw_sock = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
        raw_sock.setsockopt(socket.IPPROTO_IP, socket.IP_HDRINCL, 1)
    except Exception as e:
        raw_errors.append(f"Raw socket init failed: {e}")

    seq_counter = 1
    ip_id_counter = 1000
    def next_seq():
        global seq_counter
        val = seq_prefix | (seq_counter & 0xFFFF)
        seq_counter += 1
        return val

    def send_tcp_batch(group_name, src_ip, dst_port, count, mode="S", fixed_sport=None, use_options=False, payload_len=0, spacing=0.40):
        global ip_id_counter
        expected = []
        if raw_sock is None:
            return expected
        payload = (b"ODIN" + secret_b + b"D" * payload_len)[:payload_len] if payload_len > 0 else b""
        for i in range(count):
            sport = fixed_sport if fixed_sport is not None else (43000 + ((seq_counter * 17) % 15000))
            seq = next_seq()
            ip_id_counter += 1
            pkt = build_raw_tcp(src_ip, ir_ip, sport, dst_port, seq, mode=mode, ip_id=ip_id_counter, use_options=use_options, payload=payload)
            try:
                raw_sock.sendto(pkt, (ir_ip, 0))
            except Exception as e:
                raw_errors.append(f"{group_name} send error: {e}")
            expected.append((dst_port, kh_seen_ip if src_ip == local_ip else src_ip, mode, seq, payload_len))
            if i + 1 < count:
                time.sleep(spacing)
        return expected

    def match_tcp(elist, seen_set, min_len=0):
        hits = 0
        for dst_p, s_ip, m, seq, plen in elist:
            if any(x[0] == dst_p and x[1] == s_ip and x[2] == m and x[3] == seq and x[4] >= min_len for x in seen_set):
                hits += 1
        return (hits, len(elist))

    def send_udp_batch(group_name, src_ip, dst_port, count, payload_len, spacing=0.35):
        global ip_id_counter
        expected = []
        if raw_sock is None:
            return expected
        payload = (b"ODIN" + secret_b)[:payload_len].ljust(payload_len, b"X")
        base_sport = 48000 + ((ip_id_counter * 13) % 12000)
        for i in range(count):
            sport = base_sport + i
            ip_id_counter += 1
            pkt = build_raw_udp(src_ip, ir_ip, sport, dst_port, payload, ip_id=ip_id_counter)
            try:
                raw_sock.sendto(pkt, (ir_ip, 0))
            except Exception as e:
                raw_errors.append(f"{group_name} send error: {e}")
            expected.append((dst_port, kh_seen_ip if src_ip == local_ip else src_ip, sport, payload_len))
            if i + 1 < count:
                time.sleep(spacing)
        return expected

    def send_tcp_spread(group_name, src_ip, dst_ports, total_count, mode="S", fixed_sport=None, use_options=False, payload_len=0, spacing=0.35):
        expected = []
        if not dst_ports:
            return expected
        for i in range(total_count):
            dp = dst_ports[i % len(dst_ports)]
            expected.extend(send_tcp_batch(
                f"{group_name}_{dp}", src_ip, dp, count=1,
                mode=mode, fixed_sport=fixed_sport, use_options=use_options,
                payload_len=payload_len, spacing=0,
            ))
            if i + 1 < total_count:
                time.sleep(spacing)
        return expected

    def send_udp_spread(group_name, src_ip, dst_ports, total_count, payload_len, spacing=0.32):
        expected = []
        if not dst_ports:
            return expected
        for i in range(total_count):
            dp = dst_ports[i % len(dst_ports)]
            expected.extend(send_udp_batch(
                f"{group_name}_{dp}", src_ip, dp, count=1,
                payload_len=payload_len, spacing=0,
            ))
            if i + 1 < total_count:
                time.sleep(spacing)
        return expected

    def match_tcp_detail(elist, seen_set, min_len=0):
        hits = 0
        ok_ports = []
        miss_ports = []
        for dst_p, s_ip, m, seq, plen in elist:
            if any(x[0] == dst_p and x[1] == s_ip and x[2] == m and x[3] == seq and x[4] >= min_len for x in seen_set):
                hits += 1
                ok_ports.append(dst_p)
            else:
                miss_ports.append(dst_p)
        return hits, len(elist), ok_ports, miss_ports

    def unpack_tcp_seen(ev_obj):
        out = set()
        for row in ev_obj.get("tcp", []):
            if len(row) >= 5:
                out.add((row[0], row[1], row[2], row[3], row[4]))
            elif len(row) == 4:
                out.add((row[0], row[1], row[2], row[3], 0))
        return out

    # --- [1/4] Non-spoofed Control Reachability (SYN, SYN-ACK w/ options, UDP) ---
    print(f"[1/4] Probing non-spoofed CONTROL reachability on {spoof_ports} ...", flush=True)
    rpc({"cmd": "reset_events"})
    ctrl_expected = {p: [] for p in spoof_ports}
    for rnd in range(3):
        for p in spoof_ports:
            ctrl_expected[p].extend(send_tcp_batch(f"ctrl_{p}", local_ip, p, count=1, mode="S", spacing=0))
        if rnd < 2:
            time.sleep(0.45)
    time.sleep(1.5)
    tcp_seen = unpack_tcp_seen(rpc({"cmd": "get_events"}))
    ctrl_counts = {p: match_tcp(ctrl_expected[p], tcp_seen)[0] for p in spoof_ports}

    rate_limited_ports = set()
    partial_ports = [p for p in spoof_ports if 0 < ctrl_counts[p] < 3]
    if partial_ports:
        print(f"      Slow-pace retry (1.0s) on partial ports {partial_ports} ...", flush=True)
        retry_expected = {p: [] for p in partial_ports}
        for rnd in range(2):
            for p in partial_ports:
                retry_expected[p].extend(send_tcp_batch(f"ctrl_slow_{p}", local_ip, p, count=1, mode="S", spacing=0))
            if rnd == 0:
                time.sleep(1.0)
        time.sleep(1.5)
        tcp_seen.update(unpack_tcp_seen(rpc({"cmd": "get_events"})))
        for p in partial_ports:
            slow_hits = match_tcp(retry_expected[p], tcp_seen)[0]
            if slow_hits == 2:
                rate_limited_ports.add(p)
            ctrl_counts[p] = max(ctrl_counts[p], slow_hits)

    open_ports = [p for p in spoof_ports if ctrl_counts[p] >= 2]
    lossy_ports = [p for p in spoof_ports if ctrl_counts[p] == 1]
    blocked_ports = [p for p in spoof_ports if ctrl_counts[p] == 0]
    ranked_open = sorted(open_ports, key=lambda p: (-ctrl_counts[p], spoof_ports.index(p)))
    primary_port = ranked_open[0] if ranked_open else (lossy_ports[0] if lossy_ports else None)
    secondary_port = ranked_open[1] if len(ranked_open) >= 2 else None

    ctrl_sa_hits = (0, 0)
    ctrl_pa_hits = (0, 0)
    ctrl_udp_hits = (0, 0)
    spoof_matrix = {}
    sport_results = {}
    sport_details = {}
    neighbor_ip = compute_ir_neighbor(ir_ip)
    spread_ports = ranked_open[:4] if ranked_open else ([primary_port] if primary_port is not None else [])
    spread_count = max(4, len(spread_ports)) if spread_ports else 0

    # --- [2/4] Realistic Multi-Vector Spoofing Matrix (multi-dport spread avoids single-bucket ECMP false FAIL) ---
    if primary_port is not None:
        print(f"[2/4] Testing realistic spoofing matrix across open port(s) {spread_ports} (no single-bucket ECMP bias) ...", flush=True)
        rpc({"cmd": "reset_events"})
        exp_tcp = {}
        exp_udp = {}

        # Non-spoofed controls for SYN-ACK (w/ real opts), 1200B PSH+ACK (clean no-opts), and UDP
        exp_tcp["ctrl_sa"] = send_tcp_spread("ctrl_sa", local_ip, spread_ports, total_count=min(4, max(3, len(spread_ports))), mode="SA", fixed_sport=sport_probes[0], use_options=True, spacing=0.30)
        exp_tcp["ctrl_pa"] = send_tcp_spread("ctrl_pa", local_ip, spread_ports, total_count=min(4, max(3, len(spread_ports))), mode="PA", fixed_sport=sport_probes[0], use_options=False, payload_len=1200, spacing=0.35)
        exp_udp["ctrl_udp"] = send_udp_spread("ctrl_udp", local_ip, spread_ports, total_count=min(4, max(3, len(spread_ports))), payload_len=27, spacing=0.28)

        # External 1.2.3.4 (spread across all open dports so fixed sport is not trapped on one ECMP hash bucket)
        exp_tcp["ext_syn"] = send_tcp_spread("ext_syn", "1.2.3.4", spread_ports, total_count=spread_count, mode="S", spacing=0.35)
        for sp in sport_probes:
            exp_tcp[f"ext_sa_sp_{sp}"] = send_tcp_spread(f"ext_sa_{sp}", "1.2.3.4", spread_ports, total_count=spread_count, mode="SA", fixed_sport=sp, use_options=True, spacing=0.35)
        exp_tcp["ext_sa_var"] = send_tcp_spread("ext_sa_var", "1.2.3.4", spread_ports, total_count=spread_count, mode="SA", fixed_sport=None, use_options=True, spacing=0.35)
        exp_tcp["ext_pa_1200"] = send_tcp_spread("ext_pa_1200", "1.2.3.4", spread_ports, total_count=spread_count, mode="PA", fixed_sport=sport_probes[0], use_options=False, payload_len=1200, spacing=0.40)
        exp_udp["ext_udp"] = send_udp_spread("ext_udp", "1.2.3.4", spread_ports, total_count=spread_count, payload_len=29, spacing=0.32)

        # Iran /24 neighbor spoof (spread across open dports -- tests same-subnet Iran source & real sport)
        exp_tcp["nbr_syn"] = send_tcp_spread("nbr_syn", neighbor_ip, spread_ports, total_count=spread_count, mode="S", spacing=0.35)
        exp_tcp["nbr_sa"] = send_tcp_spread("nbr_sa", neighbor_ip, spread_ports, total_count=spread_count, mode="SA", fixed_sport=sport_probes[0], use_options=True, spacing=0.35)
        exp_tcp["nbr_pa_1200"] = send_tcp_spread("nbr_pa_1200", neighbor_ip, spread_ports, total_count=spread_count, mode="PA", fixed_sport=sport_probes[0], use_options=False, payload_len=1200, spacing=0.40)
        exp_udp["nbr_udp"] = send_udp_spread("nbr_udp", neighbor_ip, spread_ports, total_count=spread_count, payload_len=31, spacing=0.32)

        # Optional cross-DC Iran server IP(s)
        for idx, eip in enumerate(extra_ips):
            print(f"      Testing cross-DC Iran-source spoof: {eip} -> {ir_ip} across {spread_ports} ...", flush=True)
            exp_tcp[f"ex{idx}_syn"] = send_tcp_spread(f"ex{idx}_syn", eip, spread_ports, total_count=spread_count, mode="S", spacing=0.35)
            exp_tcp[f"ex{idx}_sa_fix"] = send_tcp_spread(f"ex{idx}_sa_fix", eip, spread_ports, total_count=spread_count, mode="SA", fixed_sport=sport_probes[0], use_options=True, spacing=0.35)
            exp_tcp[f"ex{idx}_sa_var"] = send_tcp_spread(f"ex{idx}_sa_var", eip, spread_ports, total_count=spread_count, mode="SA", fixed_sport=None, use_options=True, spacing=0.35)
            exp_tcp[f"ex{idx}_pa_1200"] = send_tcp_spread(f"ex{idx}_pa_1200", eip, spread_ports, total_count=spread_count, mode="PA", fixed_sport=sport_probes[0], use_options=False, payload_len=1200, spacing=0.40)
            exp_udp[f"ex{idx}_udp"] = send_udp_spread(f"ex{idx}_udp", eip, spread_ports, total_count=spread_count, payload_len=33 + (idx % 5), spacing=0.32)

        time.sleep(2.4)
        ev_sp = rpc({"cmd": "get_events"})
        t_seen = unpack_tcp_seen(ev_sp)
        u_seen = {tuple(x) for x in ev_sp.get("udp", [])}

        for k, elist in exp_tcp.items():
            min_l = 1150 if ("pa_1200" in k or k == "ctrl_pa") else 0
            hits, tot, ok_p, miss_p = match_tcp_detail(elist, t_seen, min_len=min_l)
            if k == "ctrl_sa":
                ctrl_sa_hits = (hits, tot)
            elif k == "ctrl_pa":
                ctrl_pa_hits = (hits, tot)
            elif k.startswith("ext_sa_sp_"):
                sp_num = int(k.split("ext_sa_sp_", 1)[1])
                sport_results[sp_num] = (hits, tot)
                sport_details[sp_num] = (ok_p, miss_p)
            else:
                spoof_matrix[k] = (hits, tot)
        for k, elist in exp_udp.items():
            hits = (sum(1 for x in elist if x in u_seen), len(elist))
            if k == "ctrl_udp":
                ctrl_udp_hits = hits
            else:
                spoof_matrix[k] = hits
    else:
        print("[2/4] Skipping spoof matrix: all candidate spoof ports failed CONTROL.", flush=True)

    # --- [3/4] GUE / AdvGUE / IPIP + Exact Symmetric vs Asymmetric WG/AWG Pair Tests ---
    print("[3/4] Testing GUE (small+1200B), AdvGUE (TCP+2KB), and exact WG/AWG port pairs ...", flush=True)
    probe_resp = rpc({
        "cmd": "run_probes",
        "gue_ports": gue_ports,
        "wg_ports": [] if ir_proto >= 3 else sorted({b for _, b in wg_pairs}),
        "awg_ports": [] if ir_proto >= 3 else sorted({b for _, b in awg_pairs}),
        "tcp_ports": tcp_ports,
    })
    time.sleep(0.5)

    wg_pair_res = []
    awg_pair_res = []
    pair_rx_stats = {}
    ir_busy_map = {}

    if ir_proto >= 3:
        all_ir_ports = sorted({a for a, _ in wg_pairs + awg_pairs})
        print(f"      Testing {len(wg_pairs)} WG + {len(awg_pairs)} AWG bound-socket pair(s) (burst + sustained) ...", flush=True)
        op = rpc({"cmd": "open_pair_listeners", "ir_ports": all_ir_ports})
        bound_ir = set(op.get("bound", []))
        ir_busy_map = op.get("busy", {})

        for idx, (ir_p, kh_p) in enumerate(wg_pairs):
            if ir_p not in bound_ir:
                wg_pair_res.append({"ir_p": ir_p, "kh_p": kh_p, "skip": True, "err": f"IR {ir_p}/udp busy ({ir_busy_map.get(str(ir_p), 'busy')})"})
            else:
                wg_pair_res.append(test_wg_awg_pair("wg", ir_p, kh_p, f"W{idx}", is_awg=False))

        for idx, (ir_p, kh_p) in enumerate(awg_pairs):
            if ir_p not in bound_ir:
                awg_pair_res.append({"ir_p": ir_p, "kh_p": kh_p, "skip": True, "err": f"IR {ir_p}/udp busy ({ir_busy_map.get(str(ir_p), 'busy')})"})
            else:
                awg_pair_res.append(test_wg_awg_pair("awg", ir_p, kh_p, f"A{idx}", is_awg=True))

        pair_rx_stats = rpc({"cmd": "get_pair_stats"}).get("rx", {})
        rpc({"cmd": "close_pair_listeners"})

    with recv_lock:
        kh_recv = {
            "gue": dict(recv_counts["gue"]),
            "gue_l": dict(recv_counts["gue_l"]),
            "tcp": dict(recv_counts["tcp"]),
            "ipip": recv_counts["ipip"],
        }

    print("[4/4] Compiling realistic pre-flight report...\n", flush=True)

    res = probe_resp["results"]

    def fmt_hits(pair):
        return f"{pair[0]}/{pair[1]}"

    def tag_for(hits, total, warn_only=False):
        if total == 0:
            return "[SKIP]"
        if hits >= max(1, total - 1) and hits > 0:
            return "[PASS]"
        if hits > 0:
            return "[WARN]"
        return "[WARN]" if warn_only else "[FAIL]"

    ext_syn = spoof_matrix.get("ext_syn", (0, 0))
    ext_sa_var = spoof_matrix.get("ext_sa_var", (0, 0))
    ext_pa_1200 = spoof_matrix.get("ext_pa_1200", (0, 0))
    ext_udp = spoof_matrix.get("ext_udp", (0, 0))
    nbr_syn = spoof_matrix.get("nbr_syn", (0, 0))
    nbr_sa = spoof_matrix.get("nbr_sa", (0, 0))
    nbr_pa_1200 = spoof_matrix.get("nbr_pa_1200", (0, 0))
    nbr_udp = spoof_matrix.get("nbr_udp", (0, 0))

    primary_sp = sport_probes[0]
    ext_sa_primary = sport_results.get(primary_sp, (0, 0))
    ext_any_sa = any(h[0] > 0 for h in sport_results.values()) or ext_sa_var[0] > 0
    ext_any_syn = ext_syn[0] > 0
    ext_pa_ok = ext_pa_1200[0] > 0
    nbr_sa_ok = nbr_sa[0] > 0
    nbr_pa_ok = nbr_pa_1200[0] > 0

    ex_any_sa_ok = any(
        spoof_matrix.get(f"ex{i}_sa_fix", (0, 0))[0] > 0 or spoof_matrix.get(f"ex{i}_sa_var", (0, 0))[0] > 0
        for i in range(len(extra_ips))
    )
    ex_any_pa_ok = any(spoof_matrix.get(f"ex{i}_pa_1200", (0, 0))[0] > 0 for i in range(len(extra_ips)))

    any_syn_ok = ext_any_syn or nbr_syn[0] > 0 or any(spoof_matrix.get(f"ex{i}_syn", (0, 0))[0] > 0 for i in range(len(extra_ips)))
    any_sa_ok = ext_any_sa or nbr_sa_ok or ex_any_sa_ok
    any_pa_ok = ext_pa_ok or nbr_pa_ok or ex_any_pa_ok
    primary_sp_ok = (ext_sa_primary[0] > 0) or (nbr_sa[0] > 0) or any(
        spoof_matrix.get(f"ex{i}_sa_fix", (0, 0))[0] > 0 for i in range(len(extra_ips))
    )

    ext_lossy = (
        (ext_sa_var[1] > 0 and 0 < ext_sa_var[0] < ext_sa_var[1])
        or (ext_syn[1] > 0 and 0 < ext_syn[0] < ext_syn[1])
        or (ext_sa_primary[1] > 0 and 0 < ext_sa_primary[0] < ext_sa_primary[1])
        or (ext_any_sa and (ext_sa_primary[0] == 0 or ext_pa_1200[0] == 0))
    )
    ext_filtered_while_nbr_ok = (not ext_any_sa or not ext_pa_ok or ext_sa_primary[0] == 0) and (nbr_sa_ok and nbr_pa_ok)
    ext_clean = (
        ext_syn[0] >= max(1, ext_syn[1] - 1)
        and ext_sa_primary[0] >= max(1, ext_sa_primary[1] - 1)
        and ext_sa_var[0] >= max(1, ext_sa_var[1] - 1)
        and ext_pa_1200[0] >= max(1, ext_pa_1200[1] - 1)
    ) if ext_syn[1] > 0 else False

    best_gue = None
    gue_scored = []
    for p in gue_ports:
        rx_s = kh_recv["gue"].get(str(p), 0)
        rx_l = kh_recv["gue_l"].get(str(p), 0)
        d = res["gue"].get(str(p), {"replies": 0, "avg_ms": None})
        if rx_s > 0 and rx_l > 0:
            gue_scored.append((-rx_l, -rx_s, d["avg_ms"] if d["avg_ms"] is not None else 9999.0, p, d["avg_ms"]))
    gue_scored.sort()
    if gue_scored:
        best_gue = gue_scored[0]

    best_tcp = None
    tcp_scored = []
    for p in tcp_ports:
        d = res["tcp"].get(str(p), {"ok": False, "bulk_ok": False, "rtt_ms": None, "hits": 0})
        if d["ok"]:
            tcp_scored.append((0 if d.get("bulk_ok") else 1, -d.get("hits", 1), d["rtt_ms"] if d["rtt_ms"] is not None else 9999.0, p, d["rtt_ms"], d.get("bulk_ok", False)))
    tcp_scored.sort()
    if tcp_scored:
        best_tcp = tcp_scored[0]

    def pick_best_pair(plist):
        ok_list = [x for x in plist if not x.get("skip") and x.get("ok")]
        ok_list.sort(key=lambda x: (-x["hs_ok"], -x["sust_ok"], 0 if x["ir_p"] != x["kh_p"] else 1, x["avg_ms"] if x["avg_ms"] is not None else 9999.0))
        return ok_list[0] if ok_list else None

    best_wg = pick_best_pair(wg_pair_res)
    best_awg = pick_best_pair(awg_pair_res)
    wg_sym_fail = any((not x.get("skip")) and x["ir_p"] == x["kh_p"] and not x["ok"] for x in wg_pair_res)
    awg_sym_fail = any((not x.get("skip")) and x["ir_p"] == x["kh_p"] and not x["ok"] for x in awg_pair_res)
    wg_asym_ok = any((not x.get("skip")) and x["ir_p"] != x["kh_p"] and x["ok"] for x in wg_pair_res)
    awg_asym_ok = any((not x.get("skip")) and x["ir_p"] != x["kh_p"] and x["ok"] for x in awg_pair_res)
    ipip_ok = kh_recv["ipip"] > 0

    lines = []
    lines.append("========================================================================")
    lines.append(f"  ODIN TUNNEL v{app_version} PRE-FLIGHT  |  Iran {ir_ip} <-> Foreign {kh_seen_ip}")
    lines.append("========================================================================")

    if raw_errors or busy_ports or loc_rule0 or loc_offload:
        lines.append("  Environment & Local Notices:")
        if loc_rule0:
            lines.append("    ! Foreign currently has '0: from all lookup local' (normal if no WG/AWG DSR active yet;")
            lines.append("      v3.2.1 setup strictly verifies its removal).")
        if "tx-checksumming: on" in loc_offload:
            lines.append("    i Foreign NIC has tx-checksumming ON (if live DSR stalls, test ethtool -K <nic> tx off).")
        for e in raw_errors[:4]:
            lines.append(f"    ! {e}")
        for b in busy_ports:
            lines.append(f"    ! {b}")
        lines.append("------------------------------------------------------------------------")

    lines.append("  [A] CONTROL REACHABILITY (NON-SPOOFED REAL IP -> IRAN)")
    for p in spoof_ports:
        c = ctrl_counts[p]
        if c >= 2:
            note = "OPEN (rate-limit noted on burst)" if p in rate_limited_ports else "OPEN"
            st = "[PASS]"
        elif c == 1:
            note = "LOSSY"
            st = "[WARN]"
        else:
            note = "BLOCKED (DC/upstream firewall -- NOT uRPF)"
            st = "[FAIL]"
        lines.append(f"    {st} TCP SYN    port {p:<5} : {c}/3 received -- {note}")
    if primary_port is not None:
        sa_note = "OPEN" if ctrl_sa_hits[0] >= 2 else ("LOSSY" if ctrl_sa_hits[0] == 1 else "BLOCKED (path filters SYN-ACK!)")
        pa_note = "OPEN" if ctrl_pa_hits[0] >= 2 else ("LOSSY" if ctrl_pa_hits[0] == 1 else "BLOCKED (MTU/path drops 1200B TCP!)")
        u_note = "OPEN" if ctrl_udp_hits[0] >= 2 else ("LOSSY" if ctrl_udp_hits[0] == 1 else "BLOCKED/FILTERED")
        lines.append(f"    {tag_for(*ctrl_sa_hits)} TCP SYNACK spread  : {fmt_hits(ctrl_sa_hits)} received -- {sa_note} (w/ TCP opts)")
        lines.append(f"    {tag_for(*ctrl_pa_hits)} TCP 1200B  spread  : {fmt_hits(ctrl_pa_hits)} received -- {pa_note} (no SYN opts)")
        lines.append(f"    {tag_for(*ctrl_udp_hits)} UDP        spread  : {fmt_hits(ctrl_udp_hits)} received -- {u_note}")

    lines.append("------------------------------------------------------------------------")
    lines.append(f"  [B] REALISTIC DSR SPOOFING MATRIX (spread across dports: {spread_ports})")
    if primary_port is None:
        lines.append("    [SKIP] No candidate spoof port passed CONTROL.")
    else:
        lines.append(f"    External 1.2.3.4 TCP SYN                  : {tag_for(*ext_syn, warn_only=(nbr_syn[0]>0))} {fmt_hits(ext_syn)}")
        for sp in sport_probes:
            h = sport_results[sp]
            ok_p, miss_p = sport_details.get(sp, ([], []))
            d_note = ""
            if 0 < h[0] < h[1]:
                d_note = f" (ok={ok_p} drop={miss_p})"
            elif h[0] == 0 and nbr_sa[0] > 0 and sp == primary_sp:
                d_note = " (1.2.3.4 only -- Iran /24 passed!)"
            lines.append(f"    External 1.2.3.4 TCP SYN-ACK (sp={sp:<5}) : {tag_for(*h, warn_only=(nbr_sa[0]>0))} {fmt_hits(h)}{d_note}")
        lines.append(f"    External 1.2.3.4 TCP SYN-ACK (var sport)  : {tag_for(*ext_sa_var, warn_only=(nbr_sa[0]>0))} {fmt_hits(ext_sa_var)}  (ECMP check)")
        lines.append(f"    External 1.2.3.4 TCP PSH+ACK (1200B clean): {tag_for(*ext_pa_1200, warn_only=(nbr_pa_1200[0]>0))} {fmt_hits(ext_pa_1200)}  (MTU/DPI large pkt)")
        lines.append(f"    External 1.2.3.4 UDP                      : {tag_for(*ext_udp, warn_only=(ctrl_udp_hits[0]==0 or nbr_udp[0]>0))} {fmt_hits(ext_udp)}")
        lines.append(f"    Iran /24 ({neighbor_ip:<15}) SYN/SA/1200/UDP : {fmt_hits(nbr_syn)} / {fmt_hits(nbr_sa)} / {fmt_hits(nbr_pa_1200)} / {fmt_hits(nbr_udp)}  (sp={primary_sp})")

        for idx, eip in enumerate(extra_ips):
            es = spoof_matrix.get(f"ex{idx}_syn", (0, 0))
            eaf = spoof_matrix.get(f"ex{idx}_sa_fix", (0, 0))
            eav = spoof_matrix.get(f"ex{idx}_sa_var", (0, 0))
            epa = spoof_matrix.get(f"ex{idx}_pa_1200", (0, 0))
            eu = spoof_matrix.get(f"ex{idx}_udp", (0, 0))
            est = "[PASS]" if (eaf[0] >= max(1, eaf[1]-1) and eav[0] >= max(1, eav[1]-1) and epa[0] >= max(1, epa[1]-1)) else ("[WARN]" if (es[0] > 0 or eaf[0] > 0 or eav[0] > 0) else "[FAIL]")
            lines.append(f"    Cross-DC {eip:<15} : {est} SYN {fmt_hits(es)} | SA-fix {fmt_hits(eaf)} | SA-var {fmt_hits(eav)} | 1200B {fmt_hits(epa)} | UDP {fmt_hits(eu)}")

    lines.append("------------------------------------------------------------------------")
    lines.append("  [C] TUNNEL PROTOCOLS (EXACT BOUND PORT PAIRS + REAL BURSTS)")

    lines.append("    1) Standard GUE (UDP, one-way small + 1200B):")
    for p in gue_ports:
        rx_s = kh_recv["gue"].get(str(p), 0)
        rx_l = kh_recv["gue_l"].get(str(p), 0)
        if any(f"GUE {p}/udp busy" in b for b in busy_ports):
            lines.append(f"      [SKIP] UDP {p:<5} : port busy on Foreign")
        elif rx_s > 0 and rx_l > 0:
            lines.append(f"      [PASS] UDP {p:<5} : Foreign rx small={rx_s}/3, 1200B={rx_l}/3")
        elif rx_s > 0:
            lines.append(f"      [WARN] UDP {p:<5} : small={rx_s}/3 OK, 1200B={rx_l}/3 (MTU/fragmentation risk)")
        else:
            lines.append(f"      [FAIL] UDP {p:<5} : 0/3 received")

    lines.append("    2) Advanced GUE / udp2raw (TCP + 2KB bulk echo):")
    for p in tcp_ports:
        d = res["tcp"].get(str(p), {"ok": False, "bulk_ok": False, "rtt_ms": None, "hits": 0, "attempts": 2, "err": ""})
        if any(f"AdvGUE {p}/tcp busy" in b for b in busy_ports):
            lines.append(f"      [SKIP] TCP {p:<5} : port busy on Foreign")
        elif d["ok"] and d.get("bulk_ok"):
            lines.append(f"      [PASS] TCP {p:<5} : OK ({d['hits']}/{d['attempts']}) + 2KB bulk OK, best {d['rtt_ms']} ms")
        elif d["ok"]:
            lines.append(f"      [WARN] TCP {p:<5} : Ping OK ({d['hits']}/{d['attempts']}), 2KB bulk FAILED")
        else:
            lines.append(f"      [FAIL] TCP {p:<5} : Failed ({d['err']})")

    def render_pairs(title, plist):
        lines.append(f"    {title}")
        if not plist:
            lines.append("      [SKIP] (requires v3.2+ Iran agent)")
            return
        for x in plist:
            kind_lbl = "SYM " if x["ir_p"] == x["kh_p"] else "ASYM"
            if x.get("skip"):
                lines.append(f"      [SKIP] {kind_lbl} IR:{x['ir_p']:<5} <-> KH:{x['kh_p']:<5} : {x['err']}")
                continue
            ir_rx = pair_rx_stats.get(f"{x['init_tag']}:{x['pair_id']}", 0)
            detail = f"IR_rx={ir_rx}/3 | KH_hs={x['hs_ok']}/{x['hs_sent']} | Sust={x['sust_ok']}/{x['sust_sent']}"
            if x["ok"]:
                lines.append(f"      [PASS] {kind_lbl} IR:{x['ir_p']:<5} <-> KH:{x['kh_p']:<5} : {detail}, avg {x['avg_ms']} ms")
            elif ir_rx > 0 and x["hs_ok"] == 0:
                lines.append(f"      [FAIL] {kind_lbl} IR:{x['ir_p']:<5} <-> KH:{x['kh_p']:<5} : {detail} -- IR->KH DROP!")
            elif x["hs_ok"] >= 1 and x["sust_ok"] < 3:
                lines.append(f"      [FAIL] {kind_lbl} IR:{x['ir_p']:<5} <-> KH:{x['kh_p']:<5} : {detail} -- STATEFUL DROP!")
            else:
                lines.append(f"      [FAIL] {kind_lbl} IR:{x['ir_p']:<5} <-> KH:{x['kh_p']:<5} : {detail}")

    render_pairs("3) WireGuard DSR (bound IR:KH pairs, 148B/92B + sustained 128B):", wg_pair_res)
    render_pairs("4) AmneziaWG DSR (bound IR:KH pairs, 5 junk + 229B/224B + sustained 128B):", awg_pair_res)
    lines.append(f"    5) Bonus Raw IPIP (Proto 4): {'[PASS]' if ipip_ok else '[WARN]'} {kh_recv['ipip']}/3 received on Foreign")

    lines.append("------------------------------------------------------------------------")
    lines.append("  [D] HONEST VERDICT & RECOMMENDED CONFIG")

    hard_blockers = []
    warnings = []

    if primary_port is None:
        hard_blockers.append("No spoof test port passed non-spoofed CONTROL (upstream firewall blocks test ports).")
    else:
        if not any_syn_ok and not any_sa_ok:
            hard_blockers.append("All spoofed sources (1.2.3.4, Iran /24, cross-DC) failed SYN and SYN-ACK (likely uRPF).")
        elif any_syn_ok and not any_sa_ok:
            if ctrl_sa_hits[0] == 0:
                hard_blockers.append("Even NON-SPOOFED TCP SYN-ACK failed (path drops inbound SYN-ACK packets!).")
            else:
                hard_blockers.append("Spoofed SYN passed, but ALL spoofed SYN-ACK probes (1.2.3.4 & Iran /24) got 0!")
        elif any_sa_ok and not primary_sp_ok:
            hard_blockers.append(f"SYN-ACK failed across ALL sources & open dports on Xray sport={primary_sp} (change Xray port!).")

        if any_sa_ok and not any_pa_ok:
            if ctrl_pa_hits[0] == 0:
                warnings.append("Even NON-SPOOFED 1200B TCP PSH+ACK failed control (check path MTU / MSS).")
            else:
                hard_blockers.append("ALL spoofed 1200B PSH+ACK probes (1.2.3.4 & Iran /24) failed (large-packet/DPI drop!).")

        if ext_filtered_while_nbr_ok:
            warnings.append(f"1.2.3.4 was filtered/partial, while Iran /24 ({neighbor_ip}) PASSED SYN-ACK & 1200B data (1.2.3.4 is likely rate-limited/filtered on this path).")
        elif ext_lossy and not ext_clean:
            warnings.append("External 1.2.3.4 showed partial/ECMP loss across open ports -- monitor live packet loss.")

        if nbr_syn[0] == 0 and nbr_sa[0] == 0 and ext_any_sa:
            warnings.append(f"Iran /24 neighbor ({neighbor_ip}) got 0/N (often normal due to Iran DC LAN uRPF, verify with Canary!).")

    working_recs = []
    if best_awg:
        kind_s = "asym" if best_awg["ir_p"] != best_awg["kh_p"] else "sym"
        working_recs.append(("AmneziaWG DSR (Mode 4)", f"IR:{best_awg['ir_p']} <-> KH:{best_awg['kh_p']} ({kind_s})", "1200", best_awg["avg_ms"]))
    if best_gue:
        working_recs.append(("Standard GUE (Mode 1)", f"UDP {best_gue[3]}", "1340", best_gue[4]))
    if best_wg:
        kind_s = "asym" if best_wg["ir_p"] != best_wg["kh_p"] else "sym"
        working_recs.append(("WireGuard DSR (Mode 3)", f"IR:{best_wg['ir_p']} <-> KH:{best_wg['kh_p']} ({kind_s})", "1200", best_wg["avg_ms"]))
    if best_tcp:
        lbl = "Advanced GUE / udp2raw (Mode 2)" + ("" if best_tcp[5] else " [WARN: 2KB bulk failed]")
        working_recs.append((lbl, f"TCP {best_tcp[3]}", "1200", best_tcp[4]))

    if hard_blockers:
        lines.append("    [FAIL] PRE-FLIGHT FOUND HARD BLOCKER(S):")
        for b in hard_blockers:
            lines.append(f"      X {b}")
    elif not working_recs:
        lines.append("    [FAIL] Spoofing pre-flight passed, but NO tunnel mode/pair passed burst + sustained checks.")
    elif warnings:
        lines.append("    [WARN - LIKELY USABLE, VERIFY WITH CANARY] Core spoofing + tunnel passed with caveats:")
        for w in warnings:
            lines.append(f"      ! {w}")
    else:
        lines.append("    [PASS - PRE-FLIGHT ONLY] Spoofing (1.2.3.4 + Iran /24) + SYN-ACK + 1200B + tunnel OK.")

    if awg_sym_fail and awg_asym_ok:
        lines.append("    * IMPORTANT: AmneziaWG SYMMETRIC (sport==dport) DROPPED, while ASYMMETRIC PASSED!")
    if wg_sym_fail and wg_asym_ok:
        lines.append("    * IMPORTANT: WireGuard SYMMETRIC (sport==dport) DROPPED, while ASYMMETRIC PASSED!")

    for idx, eip in enumerate(extra_ips):
        es = spoof_matrix.get(f"ex{idx}_syn", (0, 0))
        eaf = spoof_matrix.get(f"ex{idx}_sa_fix", (0, 0))
        eav = spoof_matrix.get(f"ex{idx}_sa_var", (0, 0))
        epa = spoof_matrix.get(f"ex{idx}_pa_1200", (0, 0))
        if es[0] == 0 and eaf[0] == 0 and eav[0] == 0:
            lines.append(f"    ! CROSS-DC BLOCKER: Spoofed source {eip} got 0 packets through!")
        elif eaf[0] >= max(1, eaf[1]-1) and eav[0] >= max(1, eav[1]-1) and epa[0] >= max(1, epa[1]-1):
            lines.append(f"    + CROSS-DC OK: Spoofed source {eip} passed SYN-ACK (fix/var) + 1200B data.")
        else:
            lines.append(f"    ! CROSS-DC LOSSY: Spoofed source {eip} partial (fix {fmt_hits(eaf)}, var {fmt_hits(eav)}, 1200B {fmt_hits(epa)}).")

    if working_recs and not hard_blockers:
        rec_mode, rec_port, rec_mss, rec_rtt = working_recs[0]
        rtt_str = f", ~{rec_rtt} ms" if rec_rtt is not None else ""
        lines.append(f"    * BEST CHOICE  : {rec_mode} | {rec_port}{rtt_str} | MSS: {rec_mss}")
        if len(working_recs) > 1:
            alts = ", ".join(f"{m} ({pt})" for m, pt, _, _ in working_recs[1:])
            lines.append(f"    * Alternatives : {alts}")
        lines.append("    * REALITY CHECK: Confirm real client return path (src=" + ir_ip + ") using")
        lines.append("                     Menu 4 -> Option 3 (Live End-to-End DSR Canary Proof)!")

    if blocked_ports:
        lines.append(f"    * Blocked spoof dst port(s): {', '.join(str(p) for p in blocked_ports)}")

    lines.append("========================================================================")

    full_report_text = "\n".join(lines)
    log_path = "/var/lib/odin-tunnel/last-preflight.log"
    try:
        os.makedirs(os.path.dirname(log_path), exist_ok=True)
        with open(log_path, "w", encoding="utf-8") as lf:
            lf.write(full_report_text + "\n")
    except Exception:
        log_path = ""

    # Build clean, easy-to-read summary report for terminal output
    nbr_passed = (nbr_sa[0] >= 2) or (nbr_syn[0] >= 2)
    ext_passed = ext_any_sa or ext_any_syn
    ex_passed = ex_any_sa_ok

    summary = []
    summary.append("========================================================================")
    summary.append(f"  ODIN TUNNEL v{app_version} PRE-FLIGHT  |  Iran {ir_ip} <-> Foreign {kh_seen_ip}")
    summary.append("========================================================================")

    # 1) Spoofing / DSR Capability
    if primary_port is None:
        spoof_status = "[UNKNOWN] Iran test ports blocked by firewall"
        spoof_detail = "Cannot test spoofing because Iran blocked all probe ports."
    elif hard_blockers:
        spoof_status = "[NO] Spoofing / DSR BLOCKED"
        spoof_detail = hard_blockers[0]
    elif nbr_passed or ex_passed:
        spoof_status = "[YES] Foreign server IS spoof-capable (DSR Ready!)"
        spoof_detail = f"Spoofed Iran IP ({neighbor_ip}) passed: SYN {fmt_hits(nbr_syn)}, SYN-ACK {fmt_hits(nbr_sa)}, UDP {fmt_hits(nbr_udp)}."
    elif ext_passed:
        spoof_status = "[LIKELY YES] Foreign server CAN spoof (verify Iran return with Canary)"
        spoof_detail = f"1.2.3.4 spoof passed (SYN {fmt_hits(ext_syn)}, SYN-ACK {fmt_hits(ext_sa_primary)}); Iran /24 neighbor blocked locally (often normal)."
    else:
        spoof_status = "[NO] Spoofing FAILED"
        spoof_detail = "Foreign datacenter likely enforces uRPF/BCP38."

    summary.append(f"  1) SPOOFING / DSR : {spoof_status}")
    summary.append(f"     -> {spoof_detail}")
    if extra_ips:
        for idx, eip in enumerate(extra_ips):
            es = spoof_matrix.get(f"ex{idx}_syn", (0, 0))
            eaf = spoof_matrix.get(f"ex{idx}_sa_fix", (0, 0))
            if es[0] == 0 and eaf[0] == 0:
                summary.append(f"     -> Extra Iran IP {eip}: [FAIL] Blocked")
            else:
                summary.append(f"     -> Extra Iran IP {eip}: [PASS] SYN {fmt_hits(es)} | SYN-ACK {fmt_hits(eaf)}")

    summary.append("------------------------------------------------------------------------")
    summary.append("  2) WORKING TUNNEL MODES:")

    if best_gue:
        rtt_s = f" (~{best_gue[4]} ms)" if best_gue[4] is not None else ""
        summary.append(f"     [OK]   Mode 1 - Standard GUE      : UDP {best_gue[3]}{rtt_s}  (fastest, lowest CPU)")
    else:
        summary.append("     [FAIL] Mode 1 - Standard GUE      : UDP ports blocked or busy")

    if best_tcp:
        bulk_note = "" if best_tcp[5] else " [WARN: bulk drop]"
        rtt_s = f" (~{best_tcp[4]} ms)" if best_tcp[4] is not None else ""
        summary.append(f"     [OK]   Mode 2 - Adv GUE / udp2raw : TCP {best_tcp[3]}{rtt_s}{bulk_note}  (anti-UDP-filter)")
    else:
        summary.append("     [FAIL] Mode 2 - Adv GUE / udp2raw : TCP ports failed")

    if best_wg:
        rtt_s = f" (~{best_wg['avg_ms']} ms)" if best_wg["avg_ms"] is not None else ""
        summary.append(f"     [OK]   Mode 3 - WireGuard DSR     : IR:{best_wg['ir_p']} <-> KH:{best_wg['kh_p']}{rtt_s}")
    else:
        summary.append("     [FAIL] Mode 3 - WireGuard DSR     : Handshake or sustained UDP dropped")

    if best_awg:
        rtt_s = f" (~{best_awg['avg_ms']} ms)" if best_awg["avg_ms"] is not None else ""
        summary.append(f"     [OK]   Mode 4 - AmneziaWG DSR     : IR:{best_awg['ir_p']} <-> KH:{best_awg['kh_p']}{rtt_s}")
    else:
        summary.append("     [FAIL] Mode 4 - AmneziaWG DSR     : Handshake or sustained UDP dropped")

    summary.append("------------------------------------------------------------------------")
    summary.append("  3) VERDICT & RECOMMENDED SETUP:")

    if hard_blockers:
        summary.append("     [NOT USABLE FOR DSR] Hard blocker detected -- use normal (non-DSR) tunnel.")
    elif not working_recs:
        summary.append("     [NO WORKING TUNNEL] Spoofing passed, but all tunnel ports failed.")
    else:
        rec_mode, rec_port, rec_mss, rec_rtt = working_recs[0]
        rtt_str = f", ~{rec_rtt} ms" if rec_rtt is not None else ""
        verdict_lbl = "[READY FOR DSR]" if (nbr_passed or ex_passed) else "[LIKELY READY -- CONFIRM WITH CANARY]"
        summary.append(f"     {verdict_lbl}")
        summary.append(f"     * Best Choice : {rec_mode} | {rec_port}{rtt_str} | MSS: {rec_mss}")
        if len(working_recs) > 1:
            alts = ", ".join(f"{m} ({pt})" for m, pt, _, _ in working_recs[1:])
            summary.append(f"     * Other OK    : {alts}")
        summary.append("     * Final Check : Create tunnel (Menu 1 & 2), then run Menu 4 -> 3 (Canary).")

    if awg_sym_fail and awg_asym_ok:
        summary.append("     * Note        : Use asymmetric ports for AmneziaWG (same-port pairs dropped).")
    if wg_sym_fail and wg_asym_ok:
        summary.append("     * Note        : Use asymmetric ports for WireGuard (same-port pairs dropped).")

    summary.append("========================================================================")
    if log_path:
        summary.append(f"  Full technical details saved to: {log_path}")

    report_text = "\n".join(summary)
    print(report_text, flush=True)

    try:
        rpc({"cmd": "finish", "report": report_text})
    except Exception:
        pass
finally:
    stop_event.set()
    if raw_sock is not None:
        try:
            raw_sock.close()
        except Exception:
            pass
    if td_ipip is not None:
        try:
            td_ipip.terminate()
            td_ipip.wait(timeout=2)
        except Exception:
            try:
                td_ipip.kill()
            except Exception:
                pass
    try:
        f.close()
        ctrl.close()
    except Exception:
        pass
PYEOF

    cleanup_kh_test
    pause_key
}

# ==============================================================================
# Live End-to-End DSR Canary Proof (Real Kernel TCP + MSS + Bandwidth Split)
# ==============================================================================

canary_iran() {
    printf '\n%s=== LIVE DSR CANARY PROOF -- IRAN SIDE ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    if ! select_tunnel "Select IRAN tunnel for Canary proof" "iran"; then
        pause_key
        return
    fi
    if [[ "$ROLE" != "iran" ]]; then
        err "This option is for the IRAN server (current role: ${ROLE})."
        pause_key
        return
    fi
    normalize_tun_ports
    install_pkgs iptables ip ss

    local tun_dev=""
    if [[ "$MODE" == "wireguard" ]]; then
        tun_dev="$WG_IF"
        if ! wg show "$WG_IF" 2>/dev/null | grep -q "latest handshake"; then
            warn "No WireGuard handshake detected yet! Fix tunnel handshake first before running Canary."
        fi
    elif [[ "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then
        tun_dev="$AWG_IF"
        if ! awg show "$AWG_IF" 2>/dev/null | grep -q "latest handshake"; then
            warn "No AmneziaWG handshake detected yet! Fix tunnel handshake first before running Canary."
        fi
    elif [[ "$MODE" == "gre" ]]; then
        tun_dev="$GRE_IF"
    elif [[ "$MODE" == "ipip" ]]; then
        tun_dev="$IPIP_IF"
    elif [[ "$MODE" == "spoof_fakeip" ]]; then
        tun_dev="$SPF_IF"
    fi

    local cport="$DEFAULT_CANARY_PORT" inp
    read -r -p "Temporary Canary TCP port [${cport}]: " inp
    cport="${inp:-$cport}"
    valid_port "$cport" || { err "Invalid port."; pause_key; return; }
    if port_is_listening_tcp "$cport"; then
        warn "Port ${cport} is already listening locally on Iran; pick an unused port if possible."
    fi

    local dev="${IFACE:-$(detect_iface)}"
    _ODIN_CANARY_CLEANED=0
    _ODIN_CANARY_IR_IP="$IR_IP"
    _ODIN_CANARY_IPVS_PORT=""
    trap cleanup_canary INT TERM
    clean_ipt_by_tag "$CANARY_COMMENT"

    if [[ "$MODE" == "gue" || "$MODE" == "gue_udp2raw" || "$MODE" == "gue_wstunnel" ]]; then
        install_pkgs ipvsadm
        _ODIN_CANARY_IPVS_PORT="$cport"
        iptables -t raw -I PREROUTING 1 -d "$IR_IP" -p tcp --dport "$cport" \
            -m comment --comment "$CANARY_COMMENT" -j CT --notrack
        iptables -t raw -I OUTPUT 1 -s "$IR_IP" -p tcp --sport "$cport" \
            -m comment --comment "$CANARY_COMMENT" -j CT --notrack
        iptables -I INPUT 1 -d "$IR_IP" -p tcp --dport "$cport" \
            -m comment --comment "$CANARY_COMMENT" -j ACCEPT
        ipvsadm -D -t "${IR_IP}:${cport}" 2>/dev/null || true
        ipvsadm -A -t "${IR_IP}:${cport}" -s rr
        ipvsadm -a -t "${IR_IP}:${cport}" -r "${KH_IP}:${cport}" -i --tun-type gue --tun-port "$KH_TUN_PORT" \
            || { cleanup_canary; err "Failed to add temporary IPVS Canary rule."; pause_key; return; }
    else
        iptables -t raw -I PREROUTING 1 -i "$dev" -d "$IR_IP" -p tcp --dport "$cport" \
            -m comment --comment "$CANARY_COMMENT" -j CT --notrack
        iptables -t mangle -I PREROUTING 1 -i "$dev" -d "$IR_IP" -p tcp --dport "$cport" \
            -m comment --comment "$CANARY_COMMENT" -j MARK --set-mark "$MARK_IR_FWD"
        iptables -I FORWARD 1 -i "$dev" -o "$tun_dev" -d "$IR_IP" -p tcp --dport "$cport" \
            -m comment --comment "$CANARY_COMMENT" -j ACCEPT
    fi

    local rx1 tx1
    rx1="$(cat "/sys/class/net/${dev}/statistics/rx_bytes")"
    tx1="$(cat "/sys/class/net/${dev}/statistics/tx_bytes")"

    printf '\n%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%sCANARY FORWARDING ACTIVE ON %s:%s%s\n' "$C_BOLD$C_GREEN" "$IR_IP" "$cport" "$C_RESET"
    printf 'Step 1) On FOREIGN (%s), open Menu 4 -> Option 3 -> 2 (port %s).\n' "$KH_IP" "$cport"
    printf 'Step 2) From a REAL CLIENT (mobile/home PC) OR a 2nd Iran server (e.g. Odin5),\n'
    printf '        run this exact command (tests 1x 2MB + 5x 200KB = 3.00 MB across 6 flows):\n\n'
    printf '%sfor sz in 2048 200 200 200 200 200; do curl -sS -o /dev/null --max-time 15 -w "sz=%%{size_download}B code=%%{http_code} spd=%%{speed_download}B/s\\n" "http://%s:%s/canary?kb=$sz"; done%s\n\n' "$C_BOLD$C_YELLOW" "$IR_IP" "$cport" "$C_RESET"
    printf '%s(Windows PowerShell alternative: curl.exe -sS -o NUL --max-time 15 -w "%%{size_download}B %%{http_code}\\n" "http://%s:%s/canary?kb=2048")%s\n' "$C_DIM" "$IR_IP" "$cport" "$C_RESET"
    printf '%s================================================================%s\n\n' "$C_GREEN" "$C_RESET"

    read -r -p "Press Enter AFTER running the client curl command (Ctrl+C to cancel)..." _ || true

    local rx2 tx2
    rx2="$(cat "/sys/class/net/${dev}/statistics/rx_bytes")"
    tx2="$(cat "/sys/class/net/${dev}/statistics/tx_bytes")"

    printf '\n--- Canary Counters on IRAN (%s) ---\n' "$dev"
    local c_in_bytes=0
    if [[ "$MODE" == "gue" || "$MODE" == "gue_udp2raw" || "$MODE" == "gue_wstunnel" ]]; then
        ipvsadm -Ln --stats 2>/dev/null | grep -E "Prot|:${cport}\b" || true
        c_in_bytes="$(iptables -t raw -nvxL PREROUTING 2>/dev/null | awk -v c="$CANARY_COMMENT" '$0 ~ c {print $2; exit}')"
    else
        iptables -nvxL FORWARD 2>/dev/null | grep "$CANARY_COMMENT" || true
        c_in_bytes="$(iptables -nvxL FORWARD 2>/dev/null | awk -v c="$CANARY_COMMENT" '$0 ~ c {print $2; exit}')"
    fi
    c_in_bytes="${c_in_bytes:-0}"

    awk -v rx=$((rx2 - rx1)) -v tx=$((tx2 - tx1)) -v cin="$c_in_bytes" 'BEGIN {
        printf "\n  Canary Client->Iran bytes : %.2f KB\n", cin/1000
        printf "  Iran NIC delta (all traffic): RX=%.2f MB | TX=%.2f MB | Total=%.2f MB\n", rx/1e6, tx/1e6, (rx+tx)/1e6
        if (cin > 0 && tx < 600000) {
            printf "  [PASS - LOOKS ASYMMETRIC] If client received all 3.00 MB, Iran saved ~%.1f%%!\n", (1 - (tx/3000000))*100
        } else if (cin == 0) {
            printf "  [FAIL] 0 client bytes matched Canary rule on port! Check client IP/port.\n"
        } else {
            printf "  [WARN] Iran TX was %.2f MB (check if background traffic ran during test).\n", tx/1e6
        }
    }'

    cleanup_canary
    pause_key
}

canary_foreign() {
    printf '\n%s=== LIVE DSR CANARY PROOF -- FOREIGN HTTP SERVER ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    if ! select_tunnel "Select FOREIGN tunnel for Canary proof" "foreign"; then
        pause_key
        return
    fi
    if [[ "$ROLE" != "foreign" ]]; then
        err "This option is for the FOREIGN server (current role: ${ROLE})."
        pause_key
        return
    fi
    normalize_tun_ports
    install_pkgs python3 tcpdump iptables ip

    # Pre-check critical Foreign invariants before running Canary
    if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" || "$MODE" == "gue_udp2raw" || "$MODE" == "gue_wstunnel" || "$MODE" == "amneziawg_wstunnel" || "$MODE" == "gre" || "$MODE" == "ipip" || "$MODE" == "spoof_fakeip" ]]; then
        if has_local_rule_at_pref 0; then
            err "CRITICAL TRAP: '0: from all lookup local' is still present on Foreign!"
            err "Run: sudo ip -4 rule del pref 0 lookup local"
            pause_key
            return
        fi
    fi
    if ! lo_has_ipv4 "$IR_IP"; then
        err "VIP ${IR_IP}/32 is NOT bound on lo! Re-run Option 2 or Option 8."
        pause_key
        return
    fi

    local cport="$DEFAULT_CANARY_PORT" inp
    read -r -p "Temporary Canary TCP port [${cport}]: " inp
    cport="${inp:-$cport}"
    valid_port "$cport" || { err "Invalid port."; pause_key; return; }

    local decaps_if="tunl0"
    if [[ "$MODE" == "wireguard" ]]; then decaps_if="$WG_IF"; fi
    if [[ "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then decaps_if="$AWG_IF"; fi
    if [[ "$MODE" == "gre" ]]; then decaps_if="$GRE_IF"; fi
    if [[ "$MODE" == "ipip" ]]; then decaps_if="$IPIP_IF"; fi
    if [[ "$MODE" == "spoof_fakeip" ]]; then decaps_if="$SPF_IF"; fi
    local dev="${IFACE:-$(detect_iface)}"

    _ODIN_CANARY_CLEANED=0
    _ODIN_CANARY_IPVS_PORT=""
    trap cleanup_canary INT TERM
    clean_ipt_by_tag "$CANARY_COMMENT"

    iptables -I INPUT 1 -i "$decaps_if" -p tcp --dport "$cport" \
        -m comment --comment "$CANARY_COMMENT" -j ACCEPT

    printf '\n%sCanary HTTP server listening on 0.0.0.0:%s (VIP %s on lo, MSS %s).%s\n' "$C_GREEN" "$cport" "$IR_IP" "$MSS" "$C_RESET"
    printf 'Run the curl command from your client/Odin5 now, then press Ctrl+C here to see the exact packet verdict.\n\n'

    python3 - "$dev" "$decaps_if" "$IR_IP" "$cport" <<'PYEOF' || true
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
import re
import subprocess
import sys
import threading

ext_if = sys.argv[1]
tun_if = sys.argv[2]
ir_ip = sys.argv[3]
cport = int(sys.argv[4])

stats = {
    "tun_syn": 0,
    "tun_ack_or_get": 0,
    "ext_synack": 0,
    "ext_data_pkts": 0,
    "ext_data_bytes": 0,
    "http_requests": 0,
    "http_bytes_written": 0,
    "http_errors": 0,
}
lock = threading.Lock()
stop_ev = threading.Event()
procs = []

def sniff(iface, bpf, label):
    try:
        p = subprocess.Popen(
            ["tcpdump", "-l", "-nn", "-i", iface, bpf],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1
        )
        procs.append(p)
    except Exception:
        return
    pat = re.compile(r"Flags\s+\[([^\]]+)\](?:.*?\blength\s+(\d+))?")
    assert p.stdout is not None
    for line in p.stdout:
        if stop_ev.is_set():
            break
        m = pat.search(line)
        if not m:
            continue
        flags = m.group(1)
        plen = int(m.group(2)) if m.group(2) else 0
        with lock:
            if label == "tun":
                if "S" in flags and "." not in flags:
                    stats["tun_syn"] += 1
                elif "." in flags and (plen > 0 or "P" in flags):
                    stats["tun_ack_or_get"] += 1
            else:
                if "S" in flags and "." in flags:
                    stats["ext_synack"] += 1
                elif plen > 0:
                    stats["ext_data_pkts"] += 1
                    stats["ext_data_bytes"] += plen

class CanaryHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, fmt, *args):
        pass
    def do_GET(self):
        parsed = urlparse(self.path)
        qs = parse_qs(parsed.query)
        try:
            kb = int(qs.get("kb", ["2048"])[0])
        except Exception:
            kb = 2048
        kb = max(1, min(kb, 20480))
        total = kb * 1024
        with lock:
            stats["http_requests"] += 1
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(total))
            self.send_header("Connection", "close")
            self.end_headers()
            chunk = b"O" * 32768
            rem = total
            while rem > 0:
                n = min(rem, len(chunk))
                self.wfile.write(chunk[:n])
                rem -= n
                with lock:
                    stats["http_bytes_written"] += n
            self.wfile.flush()
            print(f"[INFO] Served {kb} KB to {self.client_address[0]}:{self.client_address[1]}", flush=True)
        except Exception as e:
            with lock:
                stats["http_errors"] += 1
            print(f"[WARN] Transfer interrupted to {self.client_address[0]}: {e}", flush=True)

threading.Thread(target=sniff, args=(tun_if, f"tcp and dst host {ir_ip} and dst port {cport}", "tun"), daemon=True).start()
threading.Thread(target=sniff, args=(ext_if, f"tcp and src host {ir_ip} and src port {cport}", "ext"), daemon=True).start()

httpd = ThreadingHTTPServer(("0.0.0.0", cport), CanaryHandler)
httpd.timeout = 0.5

try:
    while True:
        httpd.handle_request()
except KeyboardInterrupt:
    pass
finally:
    stop_ev.set()
    httpd.server_close()
    for p in procs:
        try:
            p.terminate()
            p.wait(timeout=1.5)
        except Exception:
            try:
                p.kill()
            except Exception:
                pass

    print("\n========================================================================", flush=True)
    print("  FOREIGN DSR CANARY VERDICT", flush=True)
    print("========================================================================", flush=True)
    print(f"  Tunnel RX SYN packets          : {stats['tun_syn']}", flush=True)
    print(f"  Tunnel RX HTTP GET/data pkts   : {stats['tun_ack_or_get']}", flush=True)
    print(f"  eth0 TX spoofed SYN-ACK        : {stats['ext_synack']}", flush=True)
    print(f"  eth0 TX spoofed data packets   : {stats['ext_data_pkts']} ({stats['ext_data_bytes']/1e6:.2f} MB)", flush=True)
    print(f"  HTTP requests served / errors  : {stats['http_requests']} / {stats['http_errors']}", flush=True)
    print("------------------------------------------------------------------------", flush=True)
    if stats["tun_syn"] == 0:
        print("  [FAIL] NO SYN arrived through tunnel. Check Iran forwarding & tunnel health.", flush=True)
    elif stats["ext_synack"] == 0:
        print("  [FAIL] SYN arrived on tunnel, but NO spoofed SYN-ACK left eth0.", flush=True)
        print("         Check VIP on lo, iptables INPUT -i " + tun_if + ", and rule 0 removal.", flush=True)
    elif stats["http_requests"] == 0:
        print("  [FAIL] Spoofed SYN-ACK left eth0, but client NEVER completed TCP handshake!", flush=True)
        print("         Return path blocked (ISP/BCP38/src=" + ir_ip + " filter, SYN-ACK filter, or tx offload).", flush=True)
    elif stats["http_errors"] > 0:
        print("  [WARN] Handshake succeeded, but stream(s) errored mid-transfer (MTU/MSS/ECMP drop?).", flush=True)
    else:
        print("  [PASS] TRUE END-TO-END DSR CONFIRMED! Real TCP handshake + data exited eth0", flush=True)
        print(f"         directly with spoofed src={ir_ip}.", flush=True)
    print("========================================================================", flush=True)
PYEOF

    cleanup_canary
    pause_key
}

canary_client() {
    printf '\n%s=== LIVE DSR CANARY PROOF -- WITNESS / CLIENT RUNNER ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    install_pkgs curl
    local ir_t cport
    prompt_ipv4 "Target Iran Server Public IPv4 (VIP)" "${IR_IP:-}" ir_t
    read -r -p "Canary TCP port [${DEFAULT_CANARY_PORT}]: " cport
    cport="${cport:-$DEFAULT_CANARY_PORT}"
    valid_port "$cport" || { err "Invalid port."; pause_key; return; }

    local passed=0 total=6 sz out code bytes spd
    printf '\nRunning 6 real HTTP flows against http://%s:%s/canary ...\n\n' "$ir_t" "$cport"
    for sz in 2048 200 200 200 200 200; do
        out="$(curl -sS -o /dev/null --connect-timeout 6 --max-time 15 -w "%{http_code} %{size_download} %{speed_download}" "http://${ir_t}:${cport}/canary?kb=${sz}" 2>&1 || true)"
        code="$(printf '%s' "$out" | awk '{print $1}')"
        bytes="$(printf '%s' "$out" | awk '{print $2}')"
        spd="$(printf '%s' "$out" | awk '{print $3}')"
        local expected=$(( sz * 1024 ))
        if [[ "$code" == "200" && "$bytes" == "$expected" ]]; then
            printf '  %s[PASS]%s %4d KB -> HTTP 200, %s B, %s B/s\n' "$C_GREEN" "$C_RESET" "$sz" "$bytes" "$spd"
            passed=$((passed + 1))
        else
            printf '  %s[FAIL]%s %4d KB -> %s\n' "$C_RED" "$C_RESET" "$sz" "$out"
        fi
    done

    printf '\n--- Witness Summary: %d/%d flows passed ---\n' "$passed" "$total"
    if (( passed == total )); then
        printf '%s[PASS] Full end-to-end DSR HTTP transfer succeeded across all 6 flows!%s\n' "$C_GREEN" "$C_RESET"
    elif (( passed > 0 )); then
        printf '%s[WARN] Partial flow success (%d/%d) -- check ECMP multi-uplink drops or MTU/MSS!%s\n' "$C_YELLOW" "$passed" "$total" "$C_RESET"
    else
        printf '%s[FAIL] 0/%d flows succeeded! Check Foreign Canary verdict to see exact drop layer.%s\n' "$C_RED" "$total" "$C_RESET"
    fi
    pause_key
}

canary_menu() {
    while true; do
        printf '\n%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
        printf '%s|         LIVE END-TO-END DSR CANARY PROOF (NO XRAY NEEDED)    |%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
        printf '%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
        printf '  1) Start Canary on IRAN     (Temp forwarding + NIC delta)\n'
        printf '  2) Start Canary on FOREIGN  (Real kernel HTTP + eth0 verdict)\n'
        printf '  3) Run Canary CLIENT        (On 2nd Iran server like Odin5)\n'
        printf '  0) Back\n'
        local ch
        read -r -p "Choose [0-3]: " ch
        case "$ch" in
            1) canary_iran ;;
            2) canary_foreign ;;
            3) canary_client ;;
            0) return ;;
            *) err "Invalid selection." ;;
        esac
    done
}

# ==============================================================================
# Additional Diagnostics (Manual Spoof, Active Health, Bandwidth, tcpdump)
# ==============================================================================

test_spoofing_manual() {
    printf '\n%s=== MANUAL IP SPOOFING TEST (e.g. WITH A 2ND IRAN SERVER) ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    printf '  1) Start RECEIVER / Listener (Run on Iran server or 2nd Iran server)\n'
    printf '  2) Run SENDER / Spoofer      (Run on Foreign server)\n'
    printf '  0) Back\n'
    local choice
    read -r -p "Choose [0-2]: " choice

    case "$choice" in
        1)
            install_pkgs tcpdump
            local tport dur
            read -r -p "Test TCP port to listen on [19444]: " tport
            tport="${tport:-19444}"
            read -r -p "Listen duration in seconds [45]: " dur
            dur="${dur:-45}"
            log "Listening on port ${tport} for ${dur}s (Ctrl+C to stop early)..."
            printf 'Run Option 2 on your Foreign server now!\n\n'
            local capfile
            capfile="$(mktemp)"
            timeout "${dur}" tcpdump -l -nn -i any "tcp and dst port ${tport} and (tcp[tcpflags] & tcp-syn != 0)" 2>/dev/null | tee "$capfile" || true
            printf '\n--- Spoof Receiver Summary ---\n'
            if [[ -s "$capfile" ]]; then
                local srcs
                srcs="$(sed -n 's/.* IP \([0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}\).*/\1/p' "$capfile" | sort -u)"
                printf '%s[PASS]%s Received SYN / SYN-ACK packets from source IP(s):\n' "$C_GREEN" "$C_RESET"
                printf '%s\n' "$srcs"
            else
                printf '%s[FAIL]%s No SYN / SYN-ACK packets received on port %s.\n' "$C_RED" "$C_RESET" "$tport"
            fi
            rm -f "$capfile"
            pause_key
            ;;
        2)
            install_pkgs hping3
            local tport target_ip src_ip sport_arg=""
            read -r -p "Target Iran IP to send spoofed packets to [${IR_IP}]: " target_ip
            target_ip="${target_ip:-$IR_IP}"
            valid_ipv4 "$target_ip" || { err "Invalid target IP."; pause_key; return; }
            read -r -p "Target TCP port [19444]: " tport
            tport="${tport:-19444}"

            printf '\nSelect Spoof Source:\n'
            printf '  1) External IP spoof (1.2.3.4)\n'
            printf '  2) Specific Iran VIP spoof (use a 2nd Iran server as Target!)\n'
            printf '  3) Custom source IP\n'
            local sc
            read -r -p "Choose [1-3]: " sc
            case "$sc" in
                1) src_ip="1.2.3.4" ;;
                2)
                    read -r -p "Iran VIP source IP to spoof [${IR_IP}]: " src_ip
                    src_ip="${src_ip:-$IR_IP}"
                    ;;
                3)
                    read -r -p "Custom source IPv4: " src_ip
                    ;;
                *) return ;;
            esac
            valid_ipv4 "$src_ip" || { err "Invalid source IP."; pause_key; return; }
            if [[ "$src_ip" == "$target_ip" ]]; then
                warn "Source IP equals Target IP! Routers drop this as a LAND attack. Use a 2nd Iran server as Target."
            fi

            read -r -p "Optional fixed source port (e.g. 45454, Enter for random): " sport_arg
            local -a sp_flags=()
            if [[ -n "$sport_arg" ]] && valid_port "$sport_arg"; then
                sp_flags=(-k -s "$sport_arg")
            fi

            log "Sending 3 SYN + 3 SYN-ACK packets: ${src_ip} -> ${target_ip}:${tport} (1s spacing)..."
            hping3 -S "${sp_flags[@]}" -p "$tport" -a "$src_ip" -c 3 -i 1 "$target_ip" >/dev/null 2>&1 || true
            hping3 -S -A "${sp_flags[@]}" -p "$tport" -a "$src_ip" -c 3 -i 1 "$target_ip" >/dev/null 2>&1 || true
            printf '\nCheck the RECEIVER terminal on %s to verify if %s arrived.\n' "$target_ip" "$src_ip"
            pause_key
            ;;
        *) return ;;
    esac
}

test_active_health() {
    printf '\n%s=== ACTIVE TUNNEL HEALTH & TRAP AUDIT ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    if ! select_tunnel "Select tunnel to audit"; then
        pause_key
        return
    fi
    normalize_tun_ports
    local dev="${IFACE:-$(detect_iface)}"

    printf 'Role: %s | Mode: %s | %s -> %s\n' "$ROLE" "$(mode_label "$MODE")" "$IR_IP" "$KH_IP"
    printf 'Tun Ports: Iran=%s <-> Foreign=%s | Ports: %s (%s)\n\n' "$IR_TUN_PORT" "$KH_TUN_PORT" "$PORTS" "$PROTO"

    case "$MODE" in
        wireguard|amneziawg|amneziawg_wstunnel)
            if [[ "$MODE" == "amneziawg_wstunnel" ]]; then
                if systemctl is-active --quiet "$WSTUNNEL_SERVICE_NAME"; then
                    printf '%s[PASS]%s %s is active\n' "$C_GREEN" "$C_RESET" "$WSTUNNEL_SERVICE_NAME"
                else
                    printf '%s[FAIL]%s %s is NOT active\n' "$C_RED" "$C_RESET" "$WSTUNNEL_SERVICE_NAME"
                fi
                printf '\n'
            fi
            local tool tun_dev peer_tun_ip hs_epoch now_epoch hs_age
            if [[ "$MODE" == "wireguard" ]]; then
                tool="wg"; tun_dev="$WG_IF"
            else
                tool="awg"; tun_dev="$AWG_IF"
            fi
            if [[ "$ROLE" == "iran" ]]; then peer_tun_ip="$TUN_KH_IP"; else peer_tun_ip="$TUN_IR_IP"; fi

            if ip link show dev "$tun_dev" >/dev/null 2>&1; then
                printf '%s[PASS]%s Interface %s is UP\n' "$C_GREEN" "$C_RESET" "$tun_dev"
                "$tool" show "$tun_dev" || true
                hs_epoch="$("$tool" show "$tun_dev" latest-handshakes 2>/dev/null | awk '{print $2}' | head -n 1 || echo 0)"
                hs_epoch="${hs_epoch:-0}"
                now_epoch="$(date +%s)"
                if (( hs_epoch == 0 )); then
                    printf '%s[FAIL]%s No handshake completed yet!\n' "$C_RED" "$C_RESET"
                else
                    hs_age=$(( now_epoch - hs_epoch ))
                    if (( hs_age <= 180 )); then
                        printf '%s[PASS]%s Latest handshake is fresh (%ds ago)\n' "$C_GREEN" "$C_RESET" "$hs_age"
                    else
                        printf '%s[WARN]%s Latest handshake is stale (%ds ago)\n' "$C_YELLOW" "$C_RESET" "$hs_age"
                    fi
                fi
            else
                printf '%s[FAIL]%s Interface %s is DOWN\n' "$C_RED" "$C_RESET" "$tun_dev"
            fi

            printf '\nPinging tunnel peer %s ...\n' "$peer_tun_ip"
            if ping -c 3 -W 2 "$peer_tun_ip" >/dev/null 2>&1; then
                printf '%s[PASS]%s Encrypted tunnel connectivity OK (ping %s succeeded!)\n' "$C_GREEN" "$C_RESET" "$peer_tun_ip"
            else
                printf '%s[FAIL]%s Cannot ping %s through tunnel (check IR:%s <-> KH:%s).\n' "$C_RED" "$C_RESET" "$peer_tun_ip" "$IR_TUN_PORT" "$KH_TUN_PORT"
            fi
            ;;

        gue|gue_udp2raw|gue_wstunnel)
            if [[ "$MODE" == "gue_udp2raw" ]]; then
                if systemctl is-active --quiet "$UDP2RAW_SERVICE_NAME"; then
                    printf '%s[PASS]%s %s is active\n' "$C_GREEN" "$C_RESET" "$UDP2RAW_SERVICE_NAME"
                    journalctl -u "$UDP2RAW_SERVICE_NAME" -n 5 --no-pager 2>/dev/null || true
                else
                    printf '%s[FAIL]%s %s is NOT active\n' "$C_RED" "$C_RESET" "$UDP2RAW_SERVICE_NAME"
                fi
                printf '\n'
            elif [[ "$MODE" == "gue_wstunnel" ]]; then
                if systemctl is-active --quiet "$WSTUNNEL_SERVICE_NAME"; then
                    printf '%s[PASS]%s %s is active\n' "$C_GREEN" "$C_RESET" "$WSTUNNEL_SERVICE_NAME"
                    journalctl -u "$WSTUNNEL_SERVICE_NAME" -n 5 --no-pager 2>/dev/null || true
                else
                    printf '%s[FAIL]%s %s is NOT active\n' "$C_RED" "$C_RESET" "$WSTUNNEL_SERVICE_NAME"
                fi
                printf '\n'
            fi

            if [[ "$ROLE" == "iran" ]]; then
                printf 'IPVS Stats (OutBytes should remain 0 when DSR is working):\n'
                ipvsadm -Ln --stats 2>/dev/null || true
            else
                if ip link show dev tunl0 2>/dev/null | grep -q "UP"; then
                    printf '%s[PASS]%s tunl0 is UP\n' "$C_GREEN" "$C_RESET"
                else
                    printf '%s[FAIL]%s tunl0 is DOWN\n' "$C_RED" "$C_RESET"
                fi
                ip fou show 2>/dev/null || true
            fi
            ;;

        pronet_spoof)
            if systemctl is-active --quiet "$WW_SERVICE_NAME"; then
                printf '%s[PASS]%s %s is active\n' "$C_GREEN" "$C_RESET" "$WW_SERVICE_NAME"
            else
                printf '%s[FAIL]%s %s is NOT active\n' "$C_RED" "$C_RESET" "$WW_SERVICE_NAME"
            fi
            if ip link show dev "$WW_IF" >/dev/null 2>&1; then
                printf '%s[PASS]%s TUN interface %s is UP\n' "$C_GREEN" "$C_RESET" "$WW_IF"
                ip -s link show dev "$WW_IF" | head -n 6
            else
                printf '%s[FAIL]%s TUN interface %s is DOWN\n' "$C_RED" "$C_RESET" "$WW_IF"
            fi
            printf '\nNFQUEUE / Raw Dispatch Rules (%s):\n' "$IPT_COMMENT"
            { iptables -t raw -nvL PREROUTING 2>/dev/null | grep "$IPT_COMMENT"; iptables -nvL INPUT 2>/dev/null | grep "$IPT_COMMENT"; } || echo "No dispatch rules found"
            printf '\nRecent WaterWall logs:\n'
            journalctl -u "$WW_SERVICE_NAME" -n 8 --no-pager 2>/dev/null || true
            ;;

        socks_dsr)
            if systemctl is-active --quiet "$SOCKS_SERVICE_NAME"; then
                printf '%s[PASS]%s %s is active\n' "$C_GREEN" "$C_RESET" "$SOCKS_SERVICE_NAME"
            else
                printf '%s[FAIL]%s %s is NOT active\n' "$C_RED" "$C_RESET" "$SOCKS_SERVICE_NAME"
            fi
            if ip link show dev "$SOCKS_IF" >/dev/null 2>&1; then
                printf '%s[PASS]%s TUN interface %s is UP\n' "$C_GREEN" "$C_RESET" "$SOCKS_IF"
            else
                printf '%s[FAIL]%s TUN interface %s is DOWN\n' "$C_RED" "$C_RESET" "$SOCKS_IF"
            fi
            if [[ -f "$SOCKS_STATS_JSON" ]]; then
                printf 'Telemetry (%s):\n' "$SOCKS_STATS_JSON"
                cat "$SOCKS_STATS_JSON"
                printf '\n'
            fi
            ;;

        gre|ipip|spoof_fakeip)
            local tun_dev="$GRE_IF" peer_tun_ip
            [[ "$MODE" == "ipip" ]] && tun_dev="$IPIP_IF"
            [[ "$MODE" == "spoof_fakeip" ]] && tun_dev="$SPF_IF"
            if [[ "$ROLE" == "iran" ]]; then peer_tun_ip="$TUN_KH_IP"; else peer_tun_ip="$TUN_IR_IP"; fi
            if ip link show dev "$tun_dev" >/dev/null 2>&1; then
                printf '%s[PASS]%s Interface %s is UP\n' "$C_GREEN" "$C_RESET" "$tun_dev"
                ip -d link show dev "$tun_dev" | head -n 3
            else
                printf '%s[FAIL]%s Interface %s is DOWN\n' "$C_RED" "$C_RESET" "$tun_dev"
            fi
            printf '\nPinging tunnel peer %s ...\n' "$peer_tun_ip"
            if ping -c 3 -W 2 "$peer_tun_ip" >/dev/null 2>&1; then
                printf '%s[PASS]%s %s tunnel connectivity OK (ping %s succeeded!)\n' "$C_GREEN" "$C_RESET" "${MODE^^}" "$peer_tun_ip"
            else
                printf '%s[FAIL]%s Cannot ping %s through %s tunnel (check Proto %s / firewall).\n' "$C_RED" "$C_RESET" "$peer_tun_ip" "${MODE^^}" "$([[ "$MODE" == "gre" ]] && echo 47 || echo 4)"
            fi
            ;;
    esac

    if [[ "$ROLE" == "foreign" ]]; then
        printf '\nForeign DSR & Trap Audit:\n'
        if lo_has_ipv4 "$IR_IP"; then
            printf '%s[PASS]%s VIP %s/32 is bound on lo\n' "$C_GREEN" "$C_RESET" "$IR_IP"
        else
            printf '%s[FAIL]%s VIP %s/32 is MISSING on lo\n' "$C_RED" "$C_RESET" "$IR_IP"
        fi

        if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" || "$MODE" == "gue_udp2raw" || "$MODE" == "gue_wstunnel" || "$MODE" == "amneziawg_wstunnel" || "$MODE" == "gre" || "$MODE" == "ipip" || "$MODE" == "spoof_fakeip" || "$MODE" == "socks_dsr" ]]; then
            if has_local_rule_at_pref 0; then
                printf '%s[FAIL]%s Rule 0 (lookup local) is STILL PRESENT! Run: sudo ip -4 rule del pref 0 lookup local\n' "$C_RED" "$C_RESET"
            else
                printf '%s[PASS]%s Rule 0 removed (local table moved after policy rules)\n' "$C_GREEN" "$C_RESET"
            fi
            local rget
            rget="$(ip -4 route get "$IR_IP" mark "$MARK_KH_OUT" 2>/dev/null | head -n 1 || true)"
            if echo "$rget" | grep -q "dev ${dev}" && echo "$rget" | grep -q "src ${KH_IP}"; then
                printf '%s[PASS]%s Marked bypass route OK: %s\n' "$C_GREEN" "$C_RESET" "$rget"
            else
                printf '%s[FAIL]%s Marked bypass route wrong: %s\n' "$C_RED" "$C_RESET" "${rget:-empty}"
            fi
        fi

        local rpa rp0 ala al0
        rpa="$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null || echo ?)"
        rp0="$(sysctl -n "net.ipv4.conf.${dev}.rp_filter" 2>/dev/null || echo ?)"
        ala="$(sysctl -n net.ipv4.conf.all.accept_local 2>/dev/null || echo ?)"
        al0="$(sysctl -n "net.ipv4.conf.${dev}.accept_local" 2>/dev/null || echo ?)"
        if [[ "$rpa" == "0" && "$rp0" == "0" && "$ala" == "1" && "$al0" == "1" ]]; then
            printf '%s[PASS]%s sysctl OK (rp_filter=0/0, accept_local=1/1)\n' "$C_GREEN" "$C_RESET"
        else
            printf '%s[FAIL]%s sysctl mismatch (rp_filter all=%s %s=%s, accept_local all=%s %s=%s)\n' "$C_RED" "$C_RESET" "$rpa" "$dev" "$rp0" "$ala" "$dev" "$al0"
        fi

        local off_info
        off_info="$(check_offload_status "$dev")"
        if [[ -n "$off_info" ]]; then
            printf 'NIC Offload (%s):\n' "$dev"
            printf '%s\n' "$off_info" | sed 's/^/  /'
        fi

        printf '\nPolicy routing rules:\n'
        ip -4 rule show | head -n 8
        printf '\nInbound listener check:\n'
        check_foreign_listeners
    else
        printf '\nIran Forwarding Counters:\n'
        iptables -t raw -nvxL PREROUTING 2>/dev/null | grep "$IPT_COMMENT" || true
        if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" || "$MODE" == "gre" || "$MODE" == "ipip" || "$MODE" == "spoof_fakeip" ]]; then
            iptables -nvxL FORWARD 2>/dev/null | grep "$IPT_COMMENT" || true
        fi
    fi

    pause_key
}

test_bandwidth_split() {
    printf '\n%s=== LIVE BANDWIDTH SPLIT TEST (NIC RX/TX DELTA) ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    local dev="${IFACE:-$(detect_iface)}"
    [[ -n "$dev" && -r "/sys/class/net/${dev}/statistics/rx_bytes" ]] || { err "Cannot read NIC stats for ${dev}."; pause_key; return; }

    local rx1 tx1 rx2 tx2
    rx1="$(cat "/sys/class/net/${dev}/statistics/rx_bytes")"
    tx1="$(cat "/sys/class/net/${dev}/statistics/tx_bytes")"
    log "Baseline recorded on ${dev}."
    printf '\nNow download a test file via your VPN client, for example:\n'
    printf '  https://speed.cloudflare.com/__down?bytes=100000000\n\n'
    read -r -p "Press Enter AFTER the download completes..." _ || true

    rx2="$(cat "/sys/class/net/${dev}/statistics/rx_bytes")"
    tx2="$(cat "/sys/class/net/${dev}/statistics/tx_bytes")"

    awk -v rx=$((rx2 - rx1)) -v tx=$((tx2 - tx1)) -v dev="$dev" \
        'BEGIN {
            printf "\nInterface: %s\n", dev
            printf "  RX (Inbound):  %.2f MB\n", rx/1000000
            printf "  TX (Outbound): %.2f MB\n", tx/1000000
            printf "  Total (RX+TX): %.2f MB\n", (rx+tx)/1000000
        }'
    printf '\nExpected on IRAN for a 100 MB download: ~1-5 MB total (~95-98%% saved!).\n'
    pause_key
}

test_tcpdump_helper() {
    install_pkgs tcpdump
    select_tunnel "Select tunnel for tcpdump" 2>/dev/null || load_config 2>/dev/null || true
    local first_port="${PORTS%%,*}"
    first_port="${first_port:-45454}"
    local dev="${IFACE:-$(detect_iface)}"

    printf '\n%s=== PACKET CAPTURE HELPER (tcpdump) ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    printf '  1) Capture client traffic on port %s (main NIC %s)\n' "$first_port" "$dev"
    printf '  2) Capture decapsulated packets on Foreign tunnel (tunl0 / wg-odin / awg-odin)\n'
    printf '  3) Capture spoofed DSR return packets leaving Foreign (src %s on %s)\n' "${IR_IP:-IRAN_IP}" "$dev"
    printf '  0) Back\n'
    local ch
    read -r -p "Choose [0-3]: " ch
    case "$ch" in
        1)
            log "Capturing on ${dev} port ${first_port} (Ctrl+C to stop)..."
            tcpdump -ni "$dev" "port ${first_port}" || true
            ;;
        2)
            local cap_if="tunl0"
            if [[ "$MODE" == "wireguard" ]]; then cap_if="$WG_IF"; fi
            if [[ "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then cap_if="$AWG_IF"; fi
            if [[ "$MODE" == "gre" ]]; then cap_if="$GRE_IF"; fi
            if [[ "$MODE" == "ipip" ]]; then cap_if="$IPIP_IF"; fi
            if [[ "$MODE" == "spoof_fakeip" ]]; then cap_if="$SPF_IF"; fi
            log "Capturing on ${cap_if} port ${first_port} (Ctrl+C to stop)..."
            tcpdump -ni "$cap_if" "port ${first_port}" || true
            ;;
        3)
            local vip="${IR_IP}"
            if [[ -z "$vip" ]]; then
                read -r -p "Iran VIP IPv4: " vip
            fi
            log "Capturing spoofed outbound packets (src ${vip} and port ${first_port}) on ${dev} (Ctrl+C to stop)..."
            tcpdump -ni "$dev" "src host ${vip} and port ${first_port}" || true
            ;;
        *) return ;;
    esac
    pause_key
}

testing_menu() {
    while true; do
        printf '\n%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
        printf '%s|                  TESTING & DIAGNOSTICS MENU                  |%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
        printf '%s+--------------------------------------------------------------+%s\n' "$C_CYAN" "$C_RESET"
        printf '  %s1) Pre-Flight Test v3 -- Start on IRAN   (Generates ODINT3)%s\n' "$C_GREEN" "$C_RESET"
        printf '  %s2) Pre-Flight Test v3 -- Run on FOREIGN  (Real Bursts & Pairs)%s\n' "$C_GREEN" "$C_RESET"
        printf '  %s3) Live End-to-End DSR Canary Proof      (REAL HTTP + %% Saved)%s\n' "$C_YELLOW" "$C_RESET"
        printf '  4) Active Tunnel Health & Trap Audit\n'
        printf '  5) Live Bandwidth Split Measurement (RX/TX Delta)\n'
        printf '  6) Manual IP Spoofing Test (hping3 / tcpdump)\n'
        printf '  7) Packet Capture Helper (tcpdump)\n'
        printf '  0) Back to Main Menu\n'
        local choice
        read -r -p "Select test [0-7]: " choice
        case "$choice" in
            1) token_test_iran ;;
            2) token_test_foreign ;;
            3) canary_menu ;;
            4) test_active_health ;;
            5) test_bandwidth_split ;;
            6) test_spoofing_manual ;;
            7) test_tcpdump_helper ;;
            0) return ;;
            *) err "Invalid selection." ;;
        esac
    done
}

# ==============================================================================
# Status, Uninstall & Main Menu (Multi-Tunnel v4.0)
# ==============================================================================

list_tunnels_table() {
    migrate_legacy_single_conf
    local total
    total="$(count_tunnels)"
    if (( total == 0 )); then
        warn "No tunnels configured yet. Run Option 1 (Iran) or Option 2 (Foreign)."
        return 0
    fi
    printf '\n%-14s %-4s %-7s %-11s %-33s %-15s %-10s\n' "NAME" "SLOT" "ROLE" "MODE" "ROUTE" "PORTS" "STATE"
    printf -- '----------------------------------------------------------------------------------------------------\n'
    local n st
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        load_tunnel "$n" || continue
        st="$(tunnel_runtime_state "$ROLE" "$MODE" "$WG_IF" "$AWG_IF" "$UDP2RAW_SERVICE_NAME" "$IR_IP")"
        printf '%-14s %-4s %-7s %-11s %-33s %-15s %-10s\n' \
            "$TUN_NAME" "$TUN_SLOT" "${ROLE^^}" "$MODE" "${IR_IP} -> ${KH_IP}" "$PORTS" "$st"
    done < <(list_tunnel_names)
}

show_single_tunnel_status() {
    printf '\n%s=== TUNNEL [%s] (SLOT %s) ===%s\n' "$C_BOLD$C_CYAN" "$TUN_NAME" "$TUN_SLOT" "$C_RESET"
    printf 'Role:      %s | Enabled: %s\n' "$ROLE" "$TUN_ENABLED"
    printf 'Mode:      %s\n' "$(mode_label "$MODE")"
    printf 'Route:     Iran %s -> Foreign %s\n' "$IR_IP" "$KH_IP"
    printf 'Ports:     %s (%s)\n' "$PORTS" "$PROTO"
    printf 'Tun Ports: Iran=%s <-> Foreign=%s | Sub: %s <-> %s | MSS: %s | NIC: %s\n' \
        "$IR_TUN_PORT" "$KH_TUN_PORT" "$TUN_IR_IP" "$TUN_KH_IP" "$MSS" "$IFACE"
    if [[ -n "${RELAY_IP:-}" ]]; then printf '3-Hop Rly: %s\n' "$RELAY_IP"; fi
    if [[ "$MODE" == "gue_udp2raw" ]]; then printf 'FakeTCP:   %s (%s)\n' "$RAW_PORT" "$UDP2RAW_SERVICE_NAME"; fi
    if [[ "$MODE" == "gue_wstunnel" || "$MODE" == "amneziawg_wstunnel" ]]; then printf 'WS+TLS:    %s:%s (Host=%s, Path=%s, Svc=%s)\n' "${WS_CONNECT_IP:-direct}" "${WS_PORT:-443}" "${WS_HOST:-none}" "${WS_PATH:-none}" "$WSTUNNEL_SERVICE_NAME"; fi
    if [[ "$MODE" == "spoof_fakeip" ]]; then printf 'Fake-IPs:  IranSrc=%s | ForeignSrc=%s | Carrier=%s (%s)\n' "${FAKE_IR_IP:-real}" "${FAKE_KH_IP:-real}" "${SPOOF_CARRIER:-gre}" "$SPF_IF"; fi
    if [[ "$MODE" == "pronet_spoof" ]]; then printf 'ProNet:    Dir=%s | FakeIR=%s | FakeKH=%s | CarrierTCP=%s | IF=%s (%s)\n' "${SPOOF_DIR:-reverse}" "${FAKE_IR_IP}" "${FAKE_KH_IP}" "${RAW_PORT}" "$WW_IF" "$WW_SERVICE_NAME"; fi

    printf '\n--- Managed iptables Rules (%s) ---\n' "$IPT_COMMENT"
    local t
    for t in raw mangle nat filter; do
        iptables -t "$t" -S 2>/dev/null | grep -E -- "--comment \"?${IPT_COMMENT}\"?" | sed "s/^/[${t}] /" || true
    done

    if [[ "$ROLE" == "iran" && ( "$MODE" == "gue" || "$MODE" == "gue_udp2raw" || "$MODE" == "gue_wstunnel" ) ]]; then
        printf '\n--- IPVS Stats (OutBytes should stay 0) ---\n'
        ipvsadm -Ln --stats 2>/dev/null || true
    elif [[ "$MODE" == "wireguard" ]]; then
        printf '\n--- WireGuard Status (%s) ---\n' "$WG_IF"
        wg show "$WG_IF" 2>/dev/null || echo "${WG_IF} not active"
    elif [[ "$MODE" == "amneziawg" || "$MODE" == "amneziawg_wstunnel" ]]; then
        printf '\n--- AmneziaWG Status (%s) ---\n' "$AWG_IF"
        awg show "$AWG_IF" 2>/dev/null || echo "${AWG_IF} not active"
    elif [[ "$MODE" == "gre" ]]; then
        printf '\n--- GRE Status (%s) ---\n' "$GRE_IF"
        ip -s -d link show dev "$GRE_IF" 2>/dev/null || echo "${GRE_IF} not active"
    elif [[ "$MODE" == "ipip" ]]; then
        printf '\n--- IPIP Status (%s) ---\n' "$IPIP_IF"
        ip -s -d link show dev "$IPIP_IF" 2>/dev/null || echo "${IPIP_IF} not active"
    elif [[ "$MODE" == "spoof_fakeip" ]]; then
        printf '\n--- Two-Way Fake-IP Spoof Status (%s) ---\n' "$SPF_IF"
        ip -s -d link show dev "$SPF_IF" 2>/dev/null || echo "${SPF_IF} not active"
    elif [[ "$MODE" == "socks_dsr" ]]; then
        printf '\n--- SOCKS5-to-DSR Carrier Status (%s | %s) ---\n' "$SOCKS_IF" "${SOCKS_TRANSPORT:-socks_udp}"
        ip -s link show dev "$SOCKS_IF" 2>/dev/null || echo "${SOCKS_IF} not active"
        [[ -f "$SOCKS_STATS_JSON" ]] && cat "$SOCKS_STATS_JSON" && printf '\n'
        systemctl status "$SOCKS_SERVICE_NAME" --no-pager -n 5 2>/dev/null || true
    elif [[ "$MODE" == "pronet_spoof" ]]; then
        printf '\n--- ProNet/WaterWall TCP Spoof Status (%s) ---\n' "$WW_IF"
        ip -s link show dev "$WW_IF" 2>/dev/null || echo "${WW_IF} not active"
        systemctl status "$WW_SERVICE_NAME" --no-pager -n 5 2>/dev/null || true
    fi

    if [[ "$ROLE" == "foreign" ]]; then
        printf '\n--- Foreign VIP & Listeners ---\n'
        ip addr show dev lo | grep -w "${IR_IP}/32" || echo "VIP NOT on lo"
        check_foreign_listeners
    fi
}

show_detailed_status() {
    local target="${1:-}"
    printf '\n%s=== ODIN TUNNEL v%s -- DETAILED STATUS ===%s\n' "$C_BOLD$C_CYAN" "$APP_VERSION" "$C_RESET"
    load_global_prefs
    printf 'Proxy:     %s (%s)\n' "$PROXY_MODE" "$(mask_proxy_url "$FALLBACK_PROXY")"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        printf 'Service:   %s (%s)\n' \
            "$(systemctl is-active odin-tunnel.service 2>/dev/null || echo inactive)" \
            "$(systemctl is-enabled odin-tunnel.service 2>/dev/null || echo disabled)"
    fi

    list_tunnels_table

    printf '\n--- Policy Routing Rules ---\n'
    ip -4 rule show

    if [[ -n "$target" ]]; then
        if load_tunnel "$target"; then
            show_single_tunnel_status
        else
            err "Tunnel not found: ${target}"
        fi
        return 0
    fi

    local n
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        if load_tunnel "$n"; then
            show_single_tunnel_status
        fi
    done < <(list_tunnel_names)
}

uninstall_all() {
    teardown_all_tunnels
    clean_ipt_by_tag "$TEST_COMMENT"
    clean_ipt_by_tag "$CANARY_COMMENT"
    restore_sysctl_backup

    local dev="${IFACE:-$(detect_iface)}"
    if [[ -n "$dev" ]] && command -v ethtool >/dev/null 2>&1; then
        ethtool -K "$dev" tx on gso on tso on >/dev/null 2>&1 || true
    fi
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl disable --now odin-tunnel.service odin-udp2raw.service odin-offload-off.service odin-fix-rule0.service >/dev/null 2>&1 || true
        for _ws_svc in /etc/systemd/system/odin-wstunnel-*.service /etc/systemd/system/odin-waterwall-*.service /etc/systemd/system/odin-socksd-*.service; do
            [[ -f "$_ws_svc" ]] && systemctl disable --now "$(basename "$_ws_svc")" >/dev/null 2>&1 || true
        done
        rm -f "$SERVICE_FILE" "$LEGACY_UDP2RAW_SERVICE" /etc/systemd/system/odin-udp2raw-*.service \
            /etc/systemd/system/odin-wstunnel-*.service /etc/systemd/system/odin-waterwall-*.service /etc/systemd/system/odin-socksd-*.service /etc/systemd/system/odin-offload-off.service /etc/systemd/system/odin-fix-rule0.service
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    rm -rf "$CONF_DIR" /etc/wireguard/wg-odin*.conf "${AWG_DIR}"/awg-odin*.conf
    rm -f "$LEGACY_CONF_FILE" "${LEGACY_CONF_FILE}.v3-migrated" "$INSTALL_BIN" "$SOCKS_BIN" /run/odin-socksd-*.json "$CLI_LINK_1" "$CLI_LINK_2" "$TUNE_SYSCTL_FILE" "$LIMITS_FILE"
    rm -f "$DEPS_STAMP" "$PREFLIGHT_LOG" 2>/dev/null || true
    rmdir "$STATE_DIR" 2>/dev/null || true
    sysctl --system >/dev/null 2>&1 || true
    log "Odin Tunnel completely uninstalled (all tunnels, CLI links & services removed)."
}

print_banner() {
    migrate_legacy_single_conf
    load_global_prefs
    local total svc_state="inactive"
    total="$(count_tunnels)"
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet odin-tunnel.service 2>/dev/null; then
        svc_state="active"
    fi
    printf '\n%s================================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '%s           ODIN TUNNEL v%s  --  MULTI-TUNNEL DSR            %s\n' "$C_BOLD$C_CYAN" "$APP_VERSION" "$C_RESET"
    printf '%s================================================================%s\n' "$C_CYAN" "$C_RESET"
    if (( total == 0 )); then
        printf '  %sNo tunnels configured yet | Service: %s%s\n' "$C_YELLOW" "$svc_state" "$C_RESET"
    else
        printf '  %sConfigured Tunnels (%d) | Service: %s%s\n' "$C_YELLOW" "$total" "$svc_state" "$C_RESET"
        local n st
        while IFS= read -r n; do
            [[ -n "$n" ]] || continue
            load_tunnel "$n" || continue
            st="$(tunnel_runtime_state "$ROLE" "$MODE" "$WG_IF" "$AWG_IF" "$UDP2RAW_SERVICE_NAME" "$IR_IP")"
            printf '    [%s] %-12s | %-7s | %-9s | %s -> %s | P:%s | %s\n' \
                "$TUN_SLOT" "$TUN_NAME" "${ROLE^^}" "$MODE" "$IR_IP" "$KH_IP" "$PORTS" "$st"
        done < <(list_tunnel_names)
    fi
    printf '  %sProxy: %s (%s)%s\n' "$C_DIM" "$PROXY_MODE" "$(mask_proxy_url "$FALLBACK_PROXY")" "$C_RESET"
    printf '%s----------------------------------------------------------------%s\n' "$C_CYAN" "$C_RESET"
}

main_menu() {
    while true; do
        print_banner
        printf '   1) Add / Reconfigure IRAN Tunnel (Director)\n'
        printf '   2) Add / Reconfigure FOREIGN Tunnel (Exit / Real Server)\n'
        printf '   3) Add / Reconfigure 3-Hop RELAY Server (Middle Hop -- No Spoof Needed)\n'
        printf '   4) Manage Tunnels (Token / Ports / MSS / Restart / Stop / Delete)\n'
        printf '   5) Testing & Diagnostics (Pre-Flight v3 / DSR Canary / Audit)\n'
        printf '   6) High-Traffic Performance & MSS Optimization (BBR/fq/SYN/UDP/MSS)\n'
        printf '   7) Fallback Proxy Settings & Connectivity Test\n'
        printf '   8) Show Detailed Status & Counters (All Tunnels)\n'
        printf '   9) Restart ALL Tunnels\n'
        printf '  10) Stop ALL Tunnels (Temporary)\n'
        printf '  11) Uninstall Completely & Restore Defaults\n'
        printf '   0) Exit\n'
        printf '%s================================================================%s\n' "$C_CYAN" "$C_RESET"

        local choice
        read -r -p "Choose an option [0-11]: " choice
        case "$choice" in
            1) wizard_iran ;;
            2) wizard_foreign ;;
            3) wizard_relay ;;
            4) manage_tunnels_menu ;;
            5) testing_menu ;;
            6) performance_tuning_menu ;;
            7) proxy_settings_menu ;;
            8) show_detailed_status; pause_key ;;
            9)
                apply_all_tunnels
                pause_key
                ;;
            10)
                teardown_all_tunnels
                log "All Odin Tunnels stopped temporarily."
                pause_key
                ;;
            11)
                read -r -p "Are you sure you want to uninstall ALL Odin Tunnels completely? [y/N]: " ans
                if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
                    uninstall_all
                fi
                pause_key
                ;;
            0) exit 0 ;;
            *) err "Invalid option." ;;
        esac
    done
}

usage() {
    cat <<EOF
${APP_NAME} v${APP_VERSION} (Multi-Tunnel DSR)

Usage:
  sudo odin-tunnel                  Open interactive multi-tunnel menu
  sudo odin-tunnel list             List all configured tunnels and their status
  sudo odin-tunnel apply [name]     Apply all enabled tunnels (or one by name)
  sudo odin-tunnel stop [name]      Stop all tunnels (or one by name)
  sudo odin-tunnel status [name]    Show detailed status (all or one by name)
  sudo odin-tunnel install          Self-install CLI & pre-install all tunnel prerequisites
  sudo odin-tunnel deps             Install fast prerequisites (Base/GUE/udp2raw/WG)
  sudo odin-tunnel deps-awg         Pre-install AmneziaWG kernel module & tools (Mode 4)
  sudo odin-tunnel update           Download latest version from GitHub & update CLI
  sudo odin-tunnel tune             Apply high-traffic kernel/NIC tuning only
  sudo odin-tunnel fix-rule0        Verify removal of priority-0 local lookup rule
  sudo odin-tunnel fix-awg          Fast-build AmneziaWG for active kernel & unstick dpkg
  sudo odin-tunnel proxy-test       Test direct vs fallback proxy connectivity
  sudo odin-tunnel uninstall        Remove all tunnels, configs, CLI links & services

Environment Overrides:
  ODIN_PROXY="http://user:pass@host:port"   Override fallback proxy URL
  ODIN_PROXY_MODE="auto|always|off"         Override proxy mode
EOF
}

main() {
    local cmd="${1:-menu}"
    local arg2="${2:-}"
    case "$cmd" in
        -h|--help)
            usage
            exit 0
            ;;
        install)
            require_root
            self_install_cli 0
            install_all_prerequisites 1
            log "Ready! Run: sudo odin-tunnel"
            ;;
        deps)
            require_root
            self_install_cli 1
            install_all_prerequisites 1 0
            ;;
        deps-awg)
            require_root
            self_install_cli 1
            install_all_prerequisites 1 1
            ;;
        update)
            require_root
            self_install_cli 0 1
            log "Update complete! Run: sudo odin-tunnel"
            ;;
        list)
            require_root
            list_tunnels_table
            ;;
        menu)
            require_root
            self_install_cli 0
            install_all_prerequisites 0
            main_menu
            ;;
        apply)
            require_root
            self_install_cli 1
            if [[ -n "$arg2" ]]; then
                load_tunnel "$arg2" || die "Tunnel not found: ${arg2}"
                if [[ "$ROLE" == "iran" ]]; then apply_iran; elif [[ "$ROLE" == "relay" ]]; then apply_relay; else apply_foreign; fi
            else
                apply_all_tunnels
            fi
            ;;
        tune)
            require_root
            self_install_cli 1
            load_global_prefs
            HIGH_TRAFFIC_TUNE="on"
            apply_high_traffic_tuning "auto"
            ;;
        fix-rule0)
            require_root
            ensure_local_rule_at_1000
            ;;
        fix-awg)
            require_root
            awg_disable_initrd_remake
            if awg_try_load_module; then
                awg_unstick_dpkg_for_current_kernel
                log "AmneziaWG is already active on $(uname -r) and dpkg is clean."
            else
                patch_and_rebuild_amneziawg_dkms || ensure_amneziawg
            fi
            ;;
        stop)
            require_root
            if [[ -n "$arg2" ]]; then
                load_tunnel "$arg2" || die "Tunnel not found: ${arg2}"
                teardown_runtime
            else
                teardown_all_tunnels
            fi
            ;;
        status)
            require_root
            show_detailed_status "$arg2"
            ;;
        proxy-test)
            require_root
            load_global_prefs
            test_proxy_connectivity
            ;;
        socks-test)
            require_root
            shift
            ensure_socks_dsr
            python3 "$SOCKS_BIN" --test-socks "$@"
            ;;
        socks-status)
            require_root
            if [[ -n "$arg2" ]]; then
                load_tunnel "$arg2" || die "Tunnel not found: ${arg2}"
                if [[ -f "$SOCKS_STATS_JSON" ]]; then
                    cat "$SOCKS_STATS_JSON"
                    printf '\n'
                else
                    echo '{"error":"stats file not found","running":false}'
                fi
            else
                for sf in /run/odin-socksd-*.json; do
                    [[ -f "$sf" ]] || continue
                    cat "$sf"
                    printf '\n'
                done
            fi
            ;;
        uninstall)
            require_root
            uninstall_all
            ;;
        *)
            usage
            exit 1
            ;;
    esac
}

main "$@"
