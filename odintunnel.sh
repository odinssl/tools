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
#
# Features:
#   - One-token setup (ODIN1:) from Iran Director to Foreign Exit
#   - One-token automated diagnostic test suite (ODINT1:) for spoofing & all modes
#   - Automatic direct-to-proxy fallback for apt, Launchpad PPA, GPG & downloads
#   - Safe legacy cleanup for dsr-gue / dsr-tunnel-manager installations
# ==============================================================================

APP_NAME="Odin Tunnel"
APP_VERSION="3.0.0"

CONF_FILE="/etc/odin-tunnel.conf"
STATE_DIR="/var/lib/odin-tunnel"
SYSCTL_BAK="${STATE_DIR}/orig.sysctl"
INSTALL_BIN="/usr/local/sbin/odin-tunnel.sh"
SERVICE_FILE="/etc/systemd/system/odin-tunnel.service"
UDP2RAW_SERVICE="/etc/systemd/system/odin-udp2raw.service"
UDP2RAW_BIN="/usr/local/bin/udp2raw"
UDP2RAW_URL="https://github.com/wangyu-/udp2raw/releases/download/20230206.0/udp2raw_binaries.tar.gz"

# Default fallback proxy (mixed HTTP/SOCKS5). Override via env ODIN_PROXY or Menu Option 6.
# IMPORTANT: If publishing this script to a PUBLIC GitHub repo, clear this value first.
DEFAULT_FALLBACK_PROXY="http://odin:Nistdarjahan45@193.186.32.74:3579"
DEFAULT_PROXY_MODE="auto"  # auto | always | off

WG_IF="wg-odin"
WG_CONF="/etc/wireguard/${WG_IF}.conf"
AWG_IF="awg-odin"
AWG_DIR="/etc/amnezia/amneziawg"
AWG_CONF="${AWG_DIR}/${AWG_IF}.conf"

TUN_IR_IP="10.66.66.1"
TUN_KH_IP="10.66.66.2"
TUN_CIDR="30"

# Policy routing constants (decimal marks for universal compatibility)
MARK_KH_OUT="333856"
MARK_IR_FWD="333857"
TABLE_KH_OUT="200"
TABLE_IR_FWD="201"
IPT_COMMENT="odin-tun"
TEST_COMMENT="odin-autotest"

# Runtime configuration variables
ROLE=""
MODE=""
IR_IP=""
KH_IP=""
PORTS="45454"
PROTO="both"
TUN_PORT="5555"
RAW_PORT="4433"
RAW_KEY=""
MSS="1360"
IFACE=""
FALLBACK_PROXY="${ODIN_PROXY:-$DEFAULT_FALLBACK_PROXY}"
PROXY_MODE="${ODIN_PROXY_MODE:-$DEFAULT_PROXY_MODE}"
USE_PROXY_NOW="0"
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
T_IR_IP=""
T_CTRL_PORT="4449"
T_SPOOF_PORT="4444"
T_P_GUE="5555"
T_P_WG="51820"
T_P_AWG="51821"
T_P_TCP="4433"
T_SECRET=""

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
        (( o >= 0 && o <= 255 )) || return 1
    done
    return 0
}

valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

valid_ports_list() {
    local raw="${1// /}"
    [[ -n "$raw" ]] || return 1
    local -a plist=()
    IFS=',' read -r -a plist <<< "$raw"
    local p
    for p in "${plist[@]}"; do
        valid_port "$p" || return 1
    done
    return 0
}

detect_iface() {
    local dev=""
    dev="$(ip -4 route show default 2>/dev/null | awk '/default/ {for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')"
    if [[ -z "$dev" ]]; then
        dev="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev") {print $(i+1); exit}}')"
    fi
    printf '%s' "$dev"
}

detect_gateway() {
    local dev="${1:-}"
    local gw=""
    if [[ -n "$dev" ]]; then
        gw="$(ip -4 route show default dev "$dev" 2>/dev/null | awk '/default/ {for (i=1; i<=NF; i++) if ($i=="via") {print $(i+1); exit}}')"
    fi
    if [[ -z "$gw" ]]; then
        gw="$(ip -4 route show default 2>/dev/null | awk '/default/ {for (i=1; i<=NF; i++) if ($i=="via") {print $(i+1); exit}}')"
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
        gue)         echo "Standard GUE (IPVS-TUN UDP)" ;;
        gue_udp2raw) echo "Advanced GUE (IPVS-TUN + udp2raw FakeTCP/AES)" ;;
        wireguard)   echo "WireGuard DSR (Kernel L3 Encrypted)" ;;
        amneziawg)   echo "AmneziaWG DSR (Obfuscated Anti-DPI L3)" ;;
        *)           echo "Not configured" ;;
    esac
}

default_mss_for_mode() {
    case "$1" in
        gue)         echo "1360" ;;
        gue_udp2raw) echo "1280" ;;
        wireguard)   echo "1300" ;;
        amneziawg)   echo "1280" ;;
        *)           echo "1340" ;;
    esac
}

default_tun_port_for_mode() {
    case "$1" in
        gue|gue_udp2raw) echo "5555" ;;
        wireguard)       echo "51820" ;;
        amneziawg)       echo "51821" ;;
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

# Executes a command with HTTP/HTTPS/ALL proxy environment variables injected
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

# Curl wrapper: tries direct (unless PROXY_MODE=always or USE_PROXY_NOW=1), then HTTP proxy, then SOCKS5h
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
        return 0
    fi

    local alt_socks
    alt_socks="$(proxy_alt_socks_url "$FALLBACK_PROXY")"
    if [[ "$alt_socks" != "$FALLBACK_PROXY" ]]; then
        warn "apt-get update over HTTP proxy failed. Note: apt supports HTTP proxies natively; retrying once..."
        local -a pxy_opts_http=(-o Acquire::Retries=2 -o Acquire::http::Timeout=25 -o Acquire::https::Timeout=25 -o "Acquire::http::Proxy=${FALLBACK_PROXY}" -o "Acquire::https::Proxy=${FALLBACK_PROXY}")
        timeout 150 env DEBIAN_FRONTEND=noninteractive apt-get "${pxy_opts_http[@]}" update && return 0
    fi
    return 1
}

smart_apt_install() {
    local -a pkgs=("$@")
    [[ ${#pkgs[@]} -eq 0 ]] && return 0

    local -a base_opts=(-o Acquire::Retries=1 -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15)
    local try_direct=1
    if [[ "$PROXY_MODE" == "always" ]]; then
        try_direct=0
    elif [[ "$PROXY_MODE" == "auto" && "$USE_PROXY_NOW" == "1" ]] && proxy_available; then
        try_direct=0
    fi

    if (( try_direct == 1 )); then
        log "Installing package(s) directly: ${pkgs[*]} ..."
        if timeout 120 env DEBIAN_FRONTEND=noninteractive apt-get "${base_opts[@]}" install -y "${pkgs[@]}"; then
            return 0
        fi
        if ! proxy_available; then
            return 1
        fi
        warn "Direct apt-get install failed or timed out. Retrying via proxy ($(mask_proxy_url "$FALLBACK_PROXY"))..."
        USE_PROXY_NOW="1"
    fi

    if ! proxy_available; then
        return 1
    fi

    local -a pxy_opts=()
    mapfile -t pxy_opts < <(apt_proxy_args "$FALLBACK_PROXY")
    log "Installing package(s) via fallback proxy: ${pkgs[*]} ..."
    timeout 300 env DEBIAN_FRONTEND=noninteractive apt-get "${pxy_opts[@]}" install -y "${pkgs[@]}"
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
                    [[ "$PROXY_MODE" == "always" ]] && USE_PROXY_NOW="1"
                    load_config 2>/dev/null || true
                    PROXY_MODE="$pm"
                    [[ -f "$CONF_FILE" ]] && save_config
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
                    [[ -f "$CONF_FILE" ]] && save_config
                    log "Fallback proxy updated: $(mask_proxy_url "$FALLBACK_PROXY")"
                fi
                pause_key
                ;;
            4)
                load_config 2>/dev/null || true
                FALLBACK_PROXY="$DEFAULT_FALLBACK_PROXY"
                PROXY_MODE="$DEFAULT_PROXY_MODE"
                USE_PROXY_NOW="0"
                [[ -f "$CONF_FILE" ]] && save_config
                log "Reset to default fallback proxy."
                pause_key
                ;;
            5)
                load_config 2>/dev/null || true
                FALLBACK_PROXY=""
                PROXY_MODE="off"
                USE_PROXY_NOW="0"
                [[ -f "$CONF_FILE" ]] && save_config
                log "Fallback proxy cleared and disabled."
                pause_key
                ;;
            0) return ;;
            *) err "Invalid selection." ;;
        esac
    done
}

# ==============================================================================
# Package & Dependency Helpers (With Auto-Proxy Fallback)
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
            *)        pkgs+=("$cmd") ;;
        esac
    done

    log "Installing missing packages: ${pkgs[*]}"
    if command -v apt-get >/dev/null 2>&1; then
        smart_apt_update || warn "apt-get update returned non-zero; attempting install anyway..."
        smart_apt_install "${pkgs[@]}" || die "Failed to install packages: ${pkgs[*]}"
    elif command -v dnf >/dev/null 2>&1; then
        if ! timeout 120 dnf install -y "${pkgs[@]}"; then
            if proxy_available; then
                run_with_proxy_env "$FALLBACK_PROXY" dnf install -y "${pkgs[@]}" || die "Failed to install: ${pkgs[*]}"
            else
                die "Failed to install: ${pkgs[*]}"
            fi
        fi
    elif command -v yum >/dev/null 2>&1; then
        if ! timeout 120 yum install -y "${pkgs[@]}"; then
            if proxy_available; then
                run_with_proxy_env "$FALLBACK_PROXY" yum install -y "${pkgs[@]}" || die "Failed to install: ${pkgs[*]}"
            else
                die "Failed to install: ${pkgs[*]}"
            fi
        fi
    else
        die "Unsupported package manager. Please install manually: ${pkgs[*]}"
    fi
}

install_pkgs_optional() {
    install_pkgs "$@" >/dev/null 2>&1 || true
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
    # Fallback that bypasses add-apt-repository and HKP port 11371 using HTTPS only (proxy-friendly)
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

ensure_amneziawg() {
    install_pkgs ip iptables ss curl
    if command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1; then
        if modprobe amneziawg 2>/dev/null || command -v amneziawg-go >/dev/null 2>&1; then
            log "AmneziaWG tools and module/binary are ready."
            return 0
        fi
    fi

    log "AmneziaWG not fully installed yet. Starting smart installation (with auto-proxy fallback)..."
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        source /etc/os-release
        if [[ "${ID:-}" == "ubuntu" ]]; then
            local codename="${VERSION_CODENAME:-$(lsb_release -cs 2>/dev/null || echo "")}"

            # Step 1: Quick connectivity check to avoid waiting on blocked Launchpad directly
            if [[ "$PROXY_MODE" == "auto" ]] && proxy_available; then
                if ! probe_url_direct "https://ppa.launchpadcontent.net"; then
                    warn "ppa.launchpadcontent.net is unreachable directly. Activating fallback proxy ($(mask_proxy_url "$FALLBACK_PROXY"))."
                    USE_PROXY_NOW="1"
                fi
            elif [[ "$PROXY_MODE" == "always" ]] && proxy_available; then
                USE_PROXY_NOW="1"
            fi

            # Step 2: Ensure PPA is added
            if ! grep -rnq "ppa.launchpadcontent.net/amnezia/ppa" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null; then
                log "[1/4] Adding ppa:amnezia/ppa..."
                local ppa_added=0

                # Try HTTPS API method first when using proxy (avoids blocked HKP keyserver port 11371)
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

                # Final fallback: pure HTTPS Launchpad API + keyserver HTTPS
                if (( ppa_added == 0 )) && [[ -n "$codename" ]]; then
                    warn "Falling back to direct HTTPS PPA setup (bypassing HKP port 11371)..."
                    add_amnezia_ppa_https "$codename" || true
                fi
            else
                log "[1/4] Amnezia PPA repository already present."
            fi

            # Step 3: Refresh apt cache
            log "[2/4] Updating package lists..."
            smart_apt_update || warn "apt-get update reported errors; continuing to package install attempt..."

            # Step 4: Install kernel headers + dkms + amneziawg
            log "[3/4] Checking kernel headers & DKMS for $(uname -r)..."
            smart_apt_install dkms "linux-headers-$(uname -r)" || \
                warn "Exact kernel headers for $(uname -r) could not be installed; trying amneziawg install anyway."

            log "[4/4] Installing amneziawg and amneziawg-tools..."
            smart_apt_install amneziawg amneziawg-tools || \
                smart_apt_install amneziawg-tools || true
        else
            warn "Automatic PPA installation is tailored for Ubuntu (detected: ${ID:-unknown})."
        fi
    fi

    if ! command -v awg >/dev/null 2>&1 || ! command -v awg-quick >/dev/null 2>&1; then
        err "AmneziaWG installation failed."
        printf 'Manual check:\n'
        printf '  1) Run Menu Option 6 -> Option 1 (Proxy Connectivity Test) to verify Launchpad/PPA reachability.\n'
        printf '  2) Ubuntu manual command:\n'
        printf '     sudo add-apt-repository ppa:amnezia/ppa && sudo apt update && sudo apt install -y amneziawg amneziawg-tools\n'
        printf '  3) Alternatively, choose Mode 2 (Advanced GUE / udp2raw) which works without kernel DKMS.\n'
        return 1
    fi

    if ! modprobe amneziawg 2>/dev/null && ! command -v amneziawg-go >/dev/null 2>&1; then
        err "awg-tools is installed, but kernel module 'amneziawg' failed to load (and amneziawg-go not found)."
        printf 'Check:\n'
        printf '  - Secure Boot disabled? dkms status\n'
        printf '  - Headers installed? sudo apt install -y linux-headers-%s amneziawg-dkms\n' "$(uname -r)"
        printf '  - Or switch to Mode 2 (Advanced GUE / udp2raw), which requires no extra kernel module.\n'
        return 1
    fi

    log "AmneziaWG installed and ready!"
    return 0
}

# ==============================================================================
# Configuration Storage & Tokens (ODIN1 Setup Token + ODINT1 Test Token)
# ==============================================================================

save_config() {
    cat > "$CONF_FILE" <<EOF
ROLE="${ROLE}"
MODE="${MODE}"
IR_IP="${IR_IP}"
KH_IP="${KH_IP}"
PORTS="${PORTS}"
PROTO="${PROTO}"
TUN_PORT="${TUN_PORT}"
RAW_PORT="${RAW_PORT}"
RAW_KEY="${RAW_KEY}"
MSS="${MSS}"
IFACE="${IFACE}"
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
}

load_config() {
    [[ -f "$CONF_FILE" ]] || return 1
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    FALLBACK_PROXY="${ODIN_PROXY:-${FALLBACK_PROXY:-$DEFAULT_FALLBACK_PROXY}}"
    PROXY_MODE="${ODIN_PROXY_MODE:-${PROXY_MODE:-$DEFAULT_PROXY_MODE}}"
    return 0
}

encode_setup_token() {
    local payload
    payload=$(cat <<EOF
MODE=${MODE}
IR_IP=${IR_IP}
KH_IP=${KH_IP}
PORTS=${PORTS}
PROTO=${PROTO}
TUN_PORT=${TUN_PORT}
RAW_PORT=${RAW_PORT}
RAW_KEY=${RAW_KEY}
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

    local line k v
    while IFS= read -r line; do
        [[ -n "$line" && "$line" == *=* ]] || continue
        k="${line%%=*}"
        v="${line#*=}"
        case "$k" in
            MODE)     MODE="$v" ;;
            IR_IP)    IR_IP="$v" ;;
            KH_IP)    KH_IP="$v" ;;
            PORTS)    PORTS="$v" ;;
            PROTO)    PROTO="$v" ;;
            TUN_PORT) TUN_PORT="$v" ;;
            RAW_PORT) RAW_PORT="$v" ;;
            RAW_KEY)  RAW_KEY="$v" ;;
            MSS)      MSS="$v" ;;
            IR_PUB)   IR_PUB="$v" ;;
            KH_PRIV)  KH_PRIV="$v" ;;
            KH_PUB)   KH_PUB="$v" ;;
            PSK)      PSK="$v" ;;
            AWG_JC)   AWG_JC="$v" ;;
            AWG_JMIN) AWG_JMIN="$v" ;;
            AWG_JMAX) AWG_JMAX="$v" ;;
            AWG_S1)   AWG_S1="$v" ;;
            AWG_S2)   AWG_S2="$v" ;;
            AWG_H1)   AWG_H1="$v" ;;
            AWG_H2)   AWG_H2="$v" ;;
            AWG_H3)   AWG_H3="$v" ;;
            AWG_H4)   AWG_H4="$v" ;;
            *)        ;;
        esac
    done <<< "$decoded"

    [[ "$MODE" == "gue" || "$MODE" == "gue_udp2raw" || "$MODE" == "wireguard" || "$MODE" == "amneziawg" ]] || return 1
    valid_ipv4 "$IR_IP" || return 1
    valid_ipv4 "$KH_IP" || return 1
    valid_ports_list "$PORTS" || return 1
    return 0
}

encode_test_token() {
    local payload
    payload=$(cat <<EOF
IR_IP=${T_IR_IP}
CTRL_PORT=${T_CTRL_PORT}
SPOOF_PORT=${T_SPOOF_PORT}
P_GUE=${T_P_GUE}
P_WG=${T_P_WG}
P_AWG=${T_P_AWG}
P_TCP=${T_P_TCP}
SECRET=${T_SECRET}
EOF
)
    printf 'ODINT1:%s\n' "$(printf '%s' "$payload" | base64 | tr -d '\n')"
}

decode_test_token() {
    local token="${1// /}"
    token="${token//$'\n'/}"
    token="${token//$'\r'/}"
    local b64=""
    if [[ "$token" == ODINT1:* ]]; then
        b64="${token#ODINT1:}"
    elif [[ "$token" == DSRT1:* ]]; then
        b64="${token#DSRT1:}"
    else
        return 1
    fi
    local decoded
    decoded="$(printf '%s' "$b64" | base64 -d 2>/dev/null)" || return 1

    T_IR_IP=""; T_CTRL_PORT=""; T_SPOOF_PORT=""
    T_P_GUE=""; T_P_WG=""; T_P_AWG=""; T_P_TCP=""; T_SECRET=""

    local line k v
    while IFS= read -r line; do
        [[ -n "$line" && "$line" == *=* ]] || continue
        k="${line%%=*}"
        v="${line#*=}"
        case "$k" in
            IR_IP)      T_IR_IP="$v" ;;
            CTRL_PORT)  T_CTRL_PORT="$v" ;;
            SPOOF_PORT) T_SPOOF_PORT="$v" ;;
            P_GUE)      T_P_GUE="$v" ;;
            P_WG)       T_P_WG="$v" ;;
            P_AWG)      T_P_AWG="$v" ;;
            P_TCP)      T_P_TCP="$v" ;;
            SECRET)     T_SECRET="$v" ;;
            *)          ;;
        esac
    done <<< "$decoded"

    valid_ipv4 "$T_IR_IP" || return 1
    valid_port "$T_CTRL_PORT" || return 1
    valid_port "$T_SPOOF_PORT" || return 1
    valid_port "$T_P_GUE" || return 1
    valid_port "$T_P_WG" || return 1
    valid_port "$T_P_AWG" || return 1
    valid_port "$T_P_TCP" || return 1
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
        iptables -t "$table" -S 2>/dev/null \
            | grep -E -- "--comment \"?${tag}\"?" \
            | sed 's/^-A /-D /' \
            | xargs -r -L1 iptables -t "$table" 2>/dev/null || true
    done
}

clean_ipt_comment() {
    clean_ipt_by_tag "$IPT_COMMENT"
}

ensure_local_rule_at_1000() {
    if ! ip -4 rule show | grep -qE '^1000:[[:space:]]+from all lookup local'; then
        ip -4 rule add pref 1000 lookup local
    fi
    if ip -4 rule show | grep -qE '^1000:[[:space:]]+from all lookup local'; then
        ip -4 rule del pref 0 lookup local 2>/dev/null || true
    else
        die "Failed to add priority 1000 local rule; aborting to preserve connectivity."
    fi
}

restore_local_rule_to_0() {
    if ! ip -4 rule show | grep -qE '^0:[[:space:]]+from all lookup local'; then
        ip -4 rule add pref 0 lookup local
    fi
    ip -4 rule del pref 90 2>/dev/null || true
    ip -4 rule del pref 100 2>/dev/null || true
    ip -4 rule del pref 1000 lookup local 2>/dev/null || true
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

    ip -4 rule del pref 90 2>/dev/null || true
    ip -4 rule del pref 100 2>/dev/null || true

    if [[ -n "$proto_hint" && -n "$sport_hint" ]]; then
        ip -4 rule add pref 90 to "${IR_IP}/32" ipproto "$proto_hint" sport "$sport_hint" lookup "$TABLE_KH_OUT" 2>/dev/null || true
    fi
    ip -4 rule add pref 100 fwmark "$MARK_KH_OUT" lookup "$TABLE_KH_OUT"

    ensure_local_rule_at_1000
}

setup_iran_policy_route() {
    local tun_dev="$1"
    ip -4 route flush table "$TABLE_IR_FWD" 2>/dev/null || true
    ip -4 route replace default dev "$tun_dev" table "$TABLE_IR_FWD"

    ip -4 rule del pref 100 2>/dev/null || true
    ip -4 rule add pref 100 fwmark "$MARK_IR_FWD" lookup "$TABLE_IR_FWD"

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
# Teardown Functions
# ==============================================================================

stop_udp2raw_service() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl stop odin-udp2raw.service >/dev/null 2>&1 || true
        systemctl disable odin-udp2raw.service >/dev/null 2>&1 || true
    fi
    pkill -f "^${UDP2RAW_BIN} " 2>/dev/null || true
    rm -f "$UDP2RAW_SERVICE"
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
}

stop_wg_interfaces() {
    if ip link show dev "$WG_IF" >/dev/null 2>&1; then
        if command -v wg-quick >/dev/null 2>&1 && [[ -f "$WG_CONF" ]]; then
            wg-quick down "$WG_CONF" >/dev/null 2>&1 || ip link del dev "$WG_IF" 2>/dev/null || true
        else
            ip link del dev "$WG_IF" 2>/dev/null || true
        fi
    fi
    if ip link show dev "$AWG_IF" >/dev/null 2>&1; then
        if command -v awg-quick >/dev/null 2>&1 && [[ -f "$AWG_CONF" ]]; then
            awg-quick down "$AWG_CONF" >/dev/null 2>&1 || ip link del dev "$AWG_IF" 2>/dev/null || true
        else
            ip link del dev "$AWG_IF" 2>/dev/null || true
        fi
    fi
}

teardown_runtime() {
    log "Stopping active Odin Tunnel runtime rules..."
    clean_ipt_comment
    stop_udp2raw_service
    stop_wg_interfaces
    restore_local_rule_to_0

    if command -v ipvsadm >/dev/null 2>&1 && [[ -n "$IR_IP" && -n "$PORTS" ]]; then
        local -a plist=()
        IFS=',' read -r -a plist <<< "$PORTS"
        local port p flag
        for port in "${plist[@]}"; do
            for p in tcp udp; do
                flag="-t"
                [[ "$p" == "udp" ]] && flag="-u"
                ipvsadm -D "$flag" "${IR_IP}:${port}" 2>/dev/null || true
            done
        done
    fi

    if [[ "$ROLE" == "foreign" ]]; then
        if [[ -n "$IR_IP" ]] && ip addr show dev lo 2>/dev/null | grep -qw "${IR_IP}/32"; then
            ip addr del "${IR_IP}/32" dev lo 2>/dev/null || true
        fi
        if [[ -n "$TUN_PORT" ]] && ip fou show 2>/dev/null | grep -qE "port ${TUN_PORT}([[:space:]]|$)"; then
            ip fou del port "$TUN_PORT" 2>/dev/null || true
        fi
    fi
}

# ==============================================================================
# Apply Functions -- Iran & Foreign (All 4 Modes)
# ==============================================================================

write_udp2raw_service() {
    local exec_cmd="$1"
    cat > "$UDP2RAW_SERVICE" <<EOF
[Unit]
Description=Odin Tunnel udp2raw FakeTCP Wrapper
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${exec_cmd}
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now odin-udp2raw.service
    sleep 1
    if ! systemctl is-active --quiet odin-udp2raw.service; then
        err "odin-udp2raw.service failed to start. Check: journalctl -u odin-udp2raw.service -n 20"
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

    mkdir -p "$(dirname "$conf_path")"
    {
        echo "[Interface]"
        echo "PrivateKey = ${priv_key}"
        echo "Address = ${local_tun_ip}/${TUN_CIDR}"
        echo "ListenPort = ${TUN_PORT}"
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
        echo "Endpoint = ${peer_endpoint_ip}:${TUN_PORT}"
        echo "AllowedIPs = 0.0.0.0/0"
        echo "PersistentKeepalive = 25"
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

apply_iran() {
    install_pkgs iptables ip ss
    if [[ -z "$IFACE" ]]; then
        IFACE="$(detect_iface)"
    fi
    [[ -n "$IFACE" ]] || die "Could not detect main network interface."

    teardown_runtime

    local -a plist=()
    IFS=',' read -r -a plist <<< "$PORTS"
    local -a protos=()
    IFS=' ' read -r -a protos <<< "$(get_protos)"
    local port p flag

    case "$MODE" in
        gue|gue_udp2raw)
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

                iptables -t nat -I OUTPUT 1 -d "$KH_IP" -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j DNAT --to-destination "127.0.0.1:${TUN_PORT}"
                iptables -I INPUT 1 -i lo -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I OUTPUT 1 -d "$KH_IP" -p tcp --dport "$RAW_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT

                write_udp2raw_service "${UDP2RAW_BIN} -c -l 127.0.0.1:${TUN_PORT} -r ${KH_IP}:${RAW_PORT} -k ${RAW_KEY} --raw-mode faketcp --cipher-mode aes128cbc --auth-mode hmac_sha1 -a"
            else
                iptables -I OUTPUT 1 -d "$KH_IP" -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
            fi

            for port in "${plist[@]}"; do
                for p in "${protos[@]}"; do
                    flag="-t"
                    [[ "$p" == "udp" ]] && flag="-u"

                    iptables -t raw -I PREROUTING 1 -d "$IR_IP" -p "$p" --dport "$port" \
                        -m comment --comment "$IPT_COMMENT" -j CT --notrack
                    iptables -t raw -I OUTPUT 1 -s "$IR_IP" -p "$p" --sport "$port" \
                        -m comment --comment "$IPT_COMMENT" -j CT --notrack
                    iptables -I INPUT 1 -d "$IR_IP" -p "$p" --dport "$port" \
                        -m comment --comment "$IPT_COMMENT" -j ACCEPT

                    ipvsadm -D "$flag" "${IR_IP}:${port}" 2>/dev/null || true
                    ipvsadm -A "$flag" "${IR_IP}:${port}" -s rr
                    ipvsadm -a "$flag" "${IR_IP}:${port}" -r "${KH_IP}:${port}" -i --tun-type gue --tun-port "$TUN_PORT" \
                        || die "ipvsadm GUE tunneling failed (requires Linux kernel >= 5.2)."
                done
            done
            ;;

        wireguard|amneziawg)
            local tun_dev mtu is_awg conf_path
            if [[ "$MODE" == "wireguard" ]]; then
                ensure_wireguard || die "WireGuard prerequisites missing."
                tun_dev="$WG_IF"; mtu="1380"; is_awg="0"; conf_path="$WG_CONF"
            else
                ensure_amneziawg || die "AmneziaWG prerequisites missing."
                tun_dev="$AWG_IF"; mtu="1340"; is_awg="1"; conf_path="$AWG_CONF"
            fi

            write_wg_or_awg_conf "$is_awg" "$conf_path" "$IR_PRIV" "$KH_PUB" "$TUN_IR_IP" "$KH_IP" "$mtu" ""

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

            iptables -I INPUT 1 -p udp -s "$KH_IP" --dport "$TUN_PORT" \
                -m comment --comment "$IPT_COMMENT" -j ACCEPT
            iptables -I OUTPUT 1 -p udp -d "$KH_IP" --dport "$TUN_PORT" \
                -m comment --comment "$IPT_COMMENT" -j ACCEPT

            for port in "${plist[@]}"; do
                for p in "${protos[@]}"; do
                    iptables -t raw -I PREROUTING 1 -i "$IFACE" -d "$IR_IP" -p "$p" --dport "$port" \
                        -m comment --comment "$IPT_COMMENT" -j CT --notrack
                    iptables -t mangle -I PREROUTING 1 -i "$IFACE" -d "$IR_IP" -p "$p" --dport "$port" \
                        -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_IR_FWD"
                    iptables -I FORWARD 1 -i "$IFACE" -o "$tun_dev" -d "$IR_IP" -p "$p" --dport "$port" \
                        -m comment --comment "$IPT_COMMENT" -j ACCEPT
                done
            done

            setup_iran_policy_route "$tun_dev"
            ;;
        *)
            die "Unknown tunnel mode: ${MODE}"
            ;;
    esac

    log "Odin Tunnel (Iran Director) applied: $(mode_label "$MODE") | ${IR_IP} -> ${KH_IP} | Ports: ${PORTS} (${PROTO})"
}

apply_foreign() {
    install_pkgs iptables ip ss
    if [[ -z "$IFACE" ]]; then
        IFACE="$(detect_iface)"
    fi
    [[ -n "$IFACE" ]] || die "Could not detect main network interface."

    teardown_runtime

    local -a plist=()
    IFS=',' read -r -a plist <<< "$PORTS"
    local -a protos=()
    IFS=' ' read -r -a protos <<< "$(get_protos)"
    local port p decaps_if=""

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

    case "$MODE" in
        gue|gue_udp2raw)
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
                setup_foreign_bypass_route "tcp" "$RAW_PORT"
                iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p tcp --sport "$RAW_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
                iptables -I INPUT 1 -i lo -p udp --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
                iptables -I OUTPUT 1 -d "$IR_IP" -p tcp --sport "$RAW_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT

                write_udp2raw_service "${UDP2RAW_BIN} -s -l ${KH_IP}:${RAW_PORT} -r 127.0.0.1:${TUN_PORT} -k ${RAW_KEY} --raw-mode faketcp --cipher-mode aes128cbc --auth-mode hmac_sha1 -a"
            else
                iptables -I INPUT 1 -p udp -s "$IR_IP" --dport "$TUN_PORT" \
                    -m comment --comment "$IPT_COMMENT" -j ACCEPT
            fi
            ;;

        wireguard|amneziawg)
            local mtu is_awg conf_path
            if [[ "$MODE" == "wireguard" ]]; then
                ensure_wireguard || die "WireGuard prerequisites missing."
                decaps_if="$WG_IF"; mtu="1380"; is_awg="0"; conf_path="$WG_CONF"
            else
                ensure_amneziawg || die "AmneziaWG prerequisites missing."
                decaps_if="$AWG_IF"; mtu="1340"; is_awg="1"; conf_path="$AWG_CONF"
            fi

            setup_foreign_bypass_route "udp" "$TUN_PORT"
            iptables -t mangle -I OUTPUT 1 -d "$IR_IP" -p udp --sport "$TUN_PORT" \
                -m comment --comment "$IPT_COMMENT" -j MARK --set-mark "$MARK_KH_OUT"
            iptables -I INPUT 1 -p udp -s "$IR_IP" --dport "$TUN_PORT" \
                -m comment --comment "$IPT_COMMENT" -j ACCEPT
            iptables -I OUTPUT 1 -p udp -d "$IR_IP" --dport "$TUN_PORT" \
                -m comment --comment "$IPT_COMMENT" -j ACCEPT

            write_wg_or_awg_conf "$is_awg" "$conf_path" "$KH_PRIV" "$IR_PUB" "$TUN_KH_IP" "$IR_IP" "$mtu" "$MARK_KH_OUT"

            if [[ "$is_awg" == "0" ]]; then
                wg-quick up "$conf_path"
            else
                bring_up_awg
            fi

            backup_sysctl_keys "net.ipv4.conf.${decaps_if}.rp_filter" "net.ipv4.conf.${decaps_if}.accept_local"
            sysctl -w "net.ipv4.conf.${decaps_if}.rp_filter=0" >/dev/null
            sysctl -w "net.ipv4.conf.${decaps_if}.accept_local=1" >/dev/null
            ;;
        *)
            die "Unknown tunnel mode: ${MODE}"
            ;;
    esac

    for port in "${plist[@]}"; do
        for p in "${protos[@]}"; do
            iptables -I INPUT 1 -i "$decaps_if" -p "$p" --dport "$port" \
                -m comment --comment "$IPT_COMMENT" -j ACCEPT
        done
    done

    if ! ip addr show dev lo | grep -qw "${IR_IP}/32"; then
        ip addr add "${IR_IP}/32" dev lo
    fi

    iptables -t mangle -I OUTPUT 1 -s "$IR_IP" -p tcp --tcp-flags SYN,RST SYN \
        -m comment --comment "$IPT_COMMENT" -j TCPMSS --set-mss "$MSS"

    log "Odin Tunnel (Foreign Exit) applied: $(mode_label "$MODE") | VIP ${IR_IP}/32 on lo | Ports: ${PORTS} (${PROTO}) | MSS: ${MSS}"
    check_foreign_listeners
}

check_foreign_listeners() {
    local -a plist=()
    IFS=',' read -r -a plist <<< "$PORTS"
    local port lines
    for port in "${plist[@]}"; do
        lines="$(ss -tulnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)"
        if [[ -z "$lines" ]]; then
            warn "No service listening on port ${port} yet. Ensure your 3x-ui/Xray inbound listens on 0.0.0.0:${port} (or ::)."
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

install_persistence() {
    local self_path=""
    self_path="$(readlink -f "$0" 2>/dev/null || true)"
    if [[ -n "$self_path" && -f "$self_path" && "$self_path" != "$INSTALL_BIN" ]]; then
        cp -f "$self_path" "$INSTALL_BIN"
        chmod 755 "$INSTALL_BIN"
    fi

    if [[ -x "$INSTALL_BIN" ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Odin Tunnel (DSR Asymmetric L3 Multi-Mode)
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
        log "Systemd persistence enabled: odin-tunnel.service"
    elif [[ ! -x "$INSTALL_BIN" ]]; then
        warn "Running via process substitution; save odin-tunnel.sh to disk for reboot persistence."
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
    local choice
    while true; do
        read -r -p "Choose mode [1-4]: " choice
        case "$choice" in
            1) MODE="gue"; return 0 ;;
            2) MODE="gue_udp2raw"; return 0 ;;
            3) MODE="wireguard"; return 0 ;;
            4) MODE="amneziawg"; return 0 ;;
            *) err "Invalid choice. Enter 1, 2, 3, or 4." ;;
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

wizard_iran() {
    printf '\n%s=== ODIN TUNNEL -- IRAN SERVER (DIRECTOR / RELAY) SETUP ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    load_config 2>/dev/null || true

    local old_role="${ROLE:-}" old_mode="${MODE:-}" old_ir="${IR_IP:-}" old_kh="${KH_IP:-}"
    local old_ports="${PORTS:-45454}" old_proto="${PROTO:-both}"
    local old_raw_port="${RAW_PORT:-4433}"

    prompt_mode

    local auto_ir
    auto_ir="$(detect_public_ip)"
    prompt_ipv4 "Iran Server Public IPv4 (VIP for clients)" "${auto_ir:-$old_ir}" IR_IP
    prompt_ipv4 "Foreign Server Public IPv4 (Exit server)" "${old_kh}" KH_IP
    if [[ "$IR_IP" == "$KH_IP" ]]; then
        err "Iran IP and Foreign IP cannot be identical."
        pause_key
        return
    fi

    PORTS="$old_ports"
    PROTO="$old_proto"
    prompt_ports_and_proto

    local def_tport input
    def_tport="$(default_tun_port_for_mode "$MODE")"
    while true; do
        read -r -p "Tunnel UDP port [${def_tport}]: " input
        input="${input:-$def_tport}"
        if valid_port "$input"; then
            TUN_PORT="$input"
            break
        fi
        err "Invalid port."
    done

    if [[ "$MODE" == "gue_udp2raw" ]]; then
        while true; do
            read -r -p "udp2raw External FakeTCP Port [${old_raw_port}]: " input
            input="${input:-$old_raw_port}"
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
    else
        RAW_PORT="4433"
        RAW_KEY=""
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

    # Install prerequisites FIRST so any existing working tunnel is untouched on failure
    IR_PRIV=""; IR_PUB=""; KH_PRIV=""; KH_PUB=""; PSK=""
    AWG_JC=""; AWG_JMIN=""; AWG_JMAX=""; AWG_S1=""; AWG_S2=""
    AWG_H1=""; AWG_H2=""; AWG_H3=""; AWG_H4=""

    if [[ "$MODE" == "gue_udp2raw" ]]; then
        ensure_udp2raw || { pause_key; return; }
    elif [[ "$MODE" == "wireguard" ]]; then
        ensure_wireguard || { pause_key; return; }
        generate_wg_keypair; IR_PRIV="$_GEN_PRIV"; IR_PUB="$_GEN_PUB"
        generate_wg_keypair; KH_PRIV="$_GEN_PRIV"; KH_PUB="$_GEN_PUB"
        PSK="$(generate_wg_psk)"
    elif [[ "$MODE" == "amneziawg" ]]; then
        ensure_amneziawg || { pause_key; return; }
        generate_wg_keypair; IR_PRIV="$_GEN_PRIV"; IR_PUB="$_GEN_PUB"
        generate_wg_keypair; KH_PRIV="$_GEN_PRIV"; KH_PUB="$_GEN_PUB"
        PSK="$(generate_wg_psk)"
        generate_awg_params
    fi

    # Now safely clean legacy installations and switch to the new setup
    cleanup_legacy_installations
    ROLE="iran"
    IFACE="$(detect_iface)"
    save_config
    apply_iran
    install_persistence

    local token
    token="$(encode_setup_token)"
    printf '\n%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%sODIN TUNNEL -- IRAN SERVER READY!%s\n' "$C_BOLD$C_GREEN" "$C_RESET"
    printf 'Run Odin Tunnel on your FOREIGN server, choose Option 2,\n'
    printf 'and paste this Setup Token:\n\n'
    printf '%s%s%s\n\n' "$C_BOLD$C_YELLOW" "$token" "$C_RESET"
    printf '%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    pause_key
}

wizard_foreign() {
    printf '\n%s=== ODIN TUNNEL -- FOREIGN SERVER (EXIT / REAL SERVER) SETUP ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    load_config 2>/dev/null || true

    local use_token token
    read -r -p "Do you have a Setup Token from the Iran server? [Y/n]: " use_token
    use_token="${use_token:-Y}"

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
                printf '  Tun Port:  %s | MSS: %s\n' "$TUN_PORT" "$MSS"
                [[ "$MODE" == "gue_udp2raw" ]] && printf '  FakeTCP:   %s\n' "$RAW_PORT"
                break
            else
                err "Invalid Setup Token. Make sure you copied the full ODIN1:... string."
            fi
        done
    else
        prompt_mode
        local auto_kh
        auto_kh="$(detect_public_ip)"
        prompt_ipv4 "Iran Server Public IPv4 (VIP)" "${IR_IP}" IR_IP
        prompt_ipv4 "Foreign Server Public IPv4 (this server)" "${auto_kh:-$KH_IP}" KH_IP
        prompt_ports_and_proto

        local def_tport input
        def_tport="$(default_tun_port_for_mode "$MODE")"
        read -r -p "Tunnel UDP port [${def_tport}]: " input
        TUN_PORT="${input:-$def_tport}"

        if [[ "$MODE" == "gue_udp2raw" ]]; then
            read -r -p "udp2raw External FakeTCP Port [${RAW_PORT:-4433}]: " input
            RAW_PORT="${input:-${RAW_PORT:-4433}}"
            read -r -p "udp2raw Encryption Key (must match Iran): " RAW_KEY
            [[ -n "$RAW_KEY" ]] || { err "Key cannot be empty."; pause_key; return; }
        fi

        local def_mss
        def_mss="$(default_mss_for_mode "$MODE")"
        read -r -p "TCP MSS Clamp [${def_mss}]: " input
        MSS="${input:-$def_mss}"

        if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" ]]; then
            read -r -p "Foreign Private Key (from Iran wizard): " KH_PRIV
            read -r -p "Iran Public Key (from Iran wizard): " IR_PUB
            read -r -p "Preshared Key (optional, press Enter if none): " PSK
            if [[ "$MODE" == "amneziawg" ]]; then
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

    # Install prerequisites FIRST before removing any existing working setup
    if [[ "$MODE" == "gue_udp2raw" ]]; then
        ensure_udp2raw || { pause_key; return; }
    elif [[ "$MODE" == "wireguard" ]]; then
        ensure_wireguard || { pause_key; return; }
    elif [[ "$MODE" == "amneziawg" ]]; then
        ensure_amneziawg || { pause_key; return; }
    fi

    cleanup_legacy_installations
    ROLE="foreign"
    IFACE="$(detect_iface)"
    save_config
    apply_foreign
    install_persistence

    printf '\n%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%sODIN TUNNEL -- FOREIGN SERVER READY!%s\n' "$C_BOLD$C_GREEN" "$C_RESET"
    printf '  1) In 3x-ui / Xray on this server, set Inbound Listen to empty or 0.0.0.0\n'
    printf '     on port(s): %s\n' "$PORTS"
    printf '  2) In your client config, set Server Address to: %s\n' "$IR_IP"
    printf '  3) Use Menu Option 5 (Testing & Diagnostics) to verify health & DSR!\n'
    printf '%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    pause_key
}

change_ports_wizard() {
    if ! load_config 2>/dev/null; then
        err "No existing configuration found. Run Iran or Foreign setup first."
        pause_key
        return
    fi
    printf '\nCurrent role: %s | Mode: %s | Ports: %s (%s)\n' "$ROLE" "$MODE" "$PORTS" "$PROTO"
    prompt_ports_and_proto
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

# ==============================================================================
# One-Token Automated Testing Suite (ODINT1: Iran -> Foreign)
# ==============================================================================

token_test_iran() {
    printf '\n%s=== AUTO TOKEN TEST: IRAN AGENT (GENERATES ODINT1 TOKEN) ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    install_pkgs python3 tcpdump iptables

    load_config 2>/dev/null || true
    local auto_ir
    auto_ir="$(detect_public_ip)"
    prompt_ipv4 "Iran Server Public IPv4" "${IR_IP:-$auto_ir}" T_IR_IP

    T_CTRL_PORT="4449"
    T_SPOOF_PORT="4444"
    T_P_GUE="5555"
    T_P_WG="51820"
    T_P_AWG="51821"
    T_P_TCP="4433"

    local use_def
    read -r -p "Use default test ports (Ctrl:4449 Spoof:4444 GUE:5555 WG:51820 AWG:51821 AdvGUE:4433)? [Y/n]: " use_def
    use_def="${use_def:-Y}"
    if [[ "${use_def,,}" != "y" && "${use_def,,}" != "yes" ]]; then
        local inp
        read -r -p "Control TCP port [4449]: " inp; T_CTRL_PORT="${inp:-4449}"
        read -r -p "Spoof Test TCP port [4444]: " inp; T_SPOOF_PORT="${inp:-4444}"
        read -r -p "Standard GUE UDP port [5555]: " inp; T_P_GUE="${inp:-5555}"
        read -r -p "WireGuard UDP port [51820]: " inp; T_P_WG="${inp:-51820}"
        read -r -p "AmneziaWG UDP port [51821]: " inp; T_P_AWG="${inp:-51821}"
        read -r -p "Advanced GUE (udp2raw) TCP port [4433]: " inp; T_P_TCP="${inp:-4433}"
    fi

    T_SECRET="$(rand_hex 24)"
    local test_token
    test_token="$(encode_test_token)"

    clean_ipt_by_tag "$TEST_COMMENT"
    iptables -I INPUT 1 -p tcp --dport "$T_CTRL_PORT" -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I OUTPUT 1 -p udp --dport "$T_P_GUE" -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I OUTPUT 1 -p udp --dport "$T_P_WG"  -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I OUTPUT 1 -p udp --dport "$T_P_AWG" -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I OUTPUT 1 -p tcp --dport "$T_P_TCP" -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I OUTPUT 1 -p 4 -m comment --comment "$TEST_COMMENT" -j ACCEPT

    printf '\n%s================================================================%s\n' "$C_GREEN" "$C_RESET"
    printf '%sODIN TUNNEL -- IRAN TEST AGENT READY!%s\n' "$C_BOLD$C_GREEN" "$C_RESET"
    printf 'On your FOREIGN server, open Testing Menu -> Option 2\n'
    printf 'and paste this one-time Test Token (waiting up to 5 minutes, Ctrl+C to cancel):\n\n'
    printf '%s%s%s\n\n' "$C_BOLD$C_YELLOW" "$test_token" "$C_RESET"
    printf '%s================================================================%s\n\n' "$C_GREEN" "$C_RESET"

    python3 - "$T_IR_IP" "$T_CTRL_PORT" "$T_SPOOF_PORT" "$T_SECRET" <<'PYEOF' || true
import json
import os
import re
import socket
import struct
import subprocess
import sys
import threading
import time

ir_ip = sys.argv[1]
ctrl_port = int(sys.argv[2])
spoof_port = int(sys.argv[3])
secret = sys.argv[4]

seen_lock = threading.Lock()
seen_spoof = {}
stop_event = threading.Event()
td_proc = None

def start_spoof_sniffer():
    global td_proc
    bpf = f"tcp and dst port {spoof_port} and (tcp[tcpflags] & tcp-syn != 0) and (tcp[tcpflags] & tcp-ack == 0)"
    try:
        td_proc = subprocess.Popen(
            ["tcpdump", "-l", "-nn", "-i", "any", bpf],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
    except Exception as e:
        print(f"[WARN] Could not start tcpdump: {e}", flush=True)
        return

    pat = re.compile(r"\bIP\s+(\d+\.\d+\.\d+\.\d+)\.\d+\s+>\s+(\d+\.\d+\.\d+\.\d+)\.(\d+):")
    assert td_proc.stdout is not None
    for line in td_proc.stdout:
        if stop_event.is_set():
            break
        m = pat.search(line)
        if m and int(m.group(3)) == spoof_port:
            src = m.group(1)
            with seen_lock:
                seen_spoof[src] = seen_spoof.get(src, 0) + 1

def probe_udp(host, port, payloads, expect_prefix, secret_bytes, junk_packets=0):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(2.2)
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
                if data.startswith(expect_prefix) and secret_bytes in data:
                    rtts.append((time.monotonic() - t0) * 1000.0)
            except socket.timeout:
                pass
            except Exception:
                pass
            time.sleep(0.12)
    finally:
        s.close()

    return {
        "sent": len(payloads),
        "replies": len(rtts),
        "avg_ms": round(sum(rtts) / len(rtts), 1) if rtts else None,
    }

def probe_tcp(host, port, secret_str):
    t0 = time.monotonic()
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(3.5)
    try:
        s.connect((host, port))
        s.sendall(f"PING_TCP:{secret_str}\n".encode())
        data = s.recv(256)
        rtt = round((time.monotonic() - t0) * 1000.0, 1)
        if f"PONG_TCP:{secret_str}".encode() in data:
            return {"ok": True, "rtt_ms": rtt, "err": ""}
        return {"ok": False, "rtt_ms": rtt, "err": "unexpected reply"}
    except Exception as e:
        return {"ok": False, "rtt_ms": None, "err": str(e)}
    finally:
        s.close()

def probe_raw_ipip(host, secret_bytes):
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_RAW, 4)
        inner_hdr = struct.pack(
            "!BBHHHBBH4s4s",
            0x45, 0, 20 + len(secret_bytes), 0x1234, 0, 64, 17, 0,
            socket.inet_aton("10.66.66.1"),
            socket.inet_aton("10.66.66.2"),
        )
        pkt = inner_hdr + secret_bytes
        sent = 0
        for _ in range(3):
            s.sendto(pkt, (host, 0))
            sent += 1
            time.sleep(0.1)
        s.close()
        return {"sent": sent, "err": ""}
    except Exception as e:
        return {"sent": 0, "err": str(e)}

sniffer_thread = threading.Thread(target=start_spoof_sniffer, daemon=True)
sniffer_thread.start()

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.settimeout(300.0)
srv.bind(("0.0.0.0", ctrl_port))
srv.listen(5)

print(f"[INFO] Waiting for Foreign Test Runner on {ir_ip}:{ctrl_port} ...", flush=True)

try:
    while True:
        try:
            conn, addr = srv.accept()
        except socket.timeout:
            print("[WARN] Timed out waiting for Foreign server (300s).", flush=True)
            break

        peer_ip = addr[0]
        conn.settimeout(30.0)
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
                        send_json({"ok": True, "ir_ip": ir_ip, "peer_ip": peer_ip})
                    else:
                        send_json({"ok": False, "err": "unauthorized"})
                        break
                    continue

                if cmd == "reset_spoof":
                    with seen_lock:
                        seen_spoof.clear()
                    send_json({"ok": True})

                elif cmd == "get_spoof":
                    with seen_lock:
                        snap = dict(seen_spoof)
                    send_json({"ok": True, "seen": snap})

                elif cmd == "run_probes":
                    p_gue = int(msg["p_gue"])
                    p_wg = int(msg["p_wg"])
                    p_awg = int(msg["p_awg"])
                    p_tcp = int(msg["p_tcp"])
                    sec_b = secret.encode()
                    print(f"[INFO] Running Iran -> Foreign protocol probes to {peer_ip} ...", flush=True)

                    gue_pkts = [b"\x00\x04\x00\x00" + b"\x45\x00\x00\x3c" + os.urandom(16) + sec_b for _ in range(3)]
                    res_gue = probe_udp(peer_ip, p_gue, gue_pkts, b"PONG_GUE:", sec_b)

                    res_tcp = probe_tcp(peer_ip, p_tcp, secret)

                    wg_pkts = [
                        b"\x01\x00\x00\x00" + os.urandom(4) + sec_b + os.urandom(148 - 8 - len(sec_b))
                        for _ in range(3)
                    ]
                    res_wg = probe_udp(peer_ip, p_wg, wg_pkts, b"\x02\x00\x00\x00", sec_b)

                    awg_pkts = [
                        b"\x7a\x3c\x91\x5e" + sec_b + os.urandom(156)
                        for _ in range(3)
                    ]
                    res_awg = probe_udp(peer_ip, p_awg, awg_pkts, b"\x8b\x4d\xa2\x6f", sec_b, junk_packets=3)

                    res_ipip = probe_raw_ipip(peer_ip, sec_b)

                    send_json({
                        "ok": True,
                        "gue": res_gue,
                        "tcp": res_tcp,
                        "wg": res_wg,
                        "awg": res_awg,
                        "ipip": res_ipip,
                    })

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

    clean_ipt_by_tag "$TEST_COMMENT"
    log "Temporary Iran test rules cleaned up."
    pause_key
}

token_test_foreign() {
    printf '\n%s=== AUTO TOKEN TEST: FOREIGN RUNNER (PASTE ODINT1 TOKEN) ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    install_pkgs python3 tcpdump iptables
    install_pkgs_optional hping3

    local token
    while true; do
        read -r -p "Paste Test Token from Iran (ODINT1: or DSRT1:, '0' to cancel): " token
        if [[ "$token" == "0" || -z "$token" ]]; then
            return
        fi
        if decode_test_token "$token"; then
            log "Test Token decoded: Iran=${T_IR_IP} | Ctrl=${T_CTRL_PORT} | Spoof=${T_SPOOF_PORT} | GUE=${T_P_GUE} | WG=${T_P_WG} | AWG=${T_P_AWG} | AdvGUE=${T_P_TCP}"
            break
        else
            err "Invalid Test Token. Make sure you copied the full ODINT1:... string."
        fi
    done

    local restore_lo_vip=0
    if ip addr show dev lo 2>/dev/null | grep -qw "${T_IR_IP}/32"; then
        warn "Active DSR VIP (${T_IR_IP}/32) is currently bound on lo on this Foreign server."
        local ans
        read -r -p "Temporarily remove ${T_IR_IP}/32 from lo during this test and restore right after? [Y/n]: " ans
        ans="${ans:-Y}"
        if [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]; then
            ip addr del "${T_IR_IP}/32" dev lo 2>/dev/null || true
            restore_lo_vip=1
            log "Temporarily suspended ${T_IR_IP}/32 on lo for testing."
        else
            warn "Keeping ${T_IR_IP}/32 on lo may cause connection to Iran control port to fail."
        fi
    fi

    clean_ipt_by_tag "$TEST_COMMENT"
    iptables -I INPUT 1 -p udp -s "$T_IR_IP" --dport "$T_P_GUE" -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I INPUT 1 -p udp -s "$T_IR_IP" --dport "$T_P_WG"  -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I INPUT 1 -p udp -s "$T_IR_IP" --dport "$T_P_AWG" -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I INPUT 1 -p tcp -s "$T_IR_IP" --dport "$T_P_TCP" -m comment --comment "$TEST_COMMENT" -j ACCEPT
    iptables -I INPUT 1 -p 4   -s "$T_IR_IP" -m comment --comment "$TEST_COMMENT" -j ACCEPT

    printf '\nRunning full automated Odin Tunnel DSR + 4-mode diagnostics...\n\n'

    python3 - "$T_IR_IP" "$T_CTRL_PORT" "$T_SPOOF_PORT" "$T_P_GUE" "$T_P_WG" "$T_P_AWG" "$T_P_TCP" "$T_SECRET" <<'PYEOF' || true
import json
import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import threading
import time

ir_ip = sys.argv[1]
ctrl_port = int(sys.argv[2])
spoof_port = int(sys.argv[3])
p_gue = int(sys.argv[4])
p_wg = int(sys.argv[5])
p_awg = int(sys.argv[6])
p_tcp = int(sys.argv[7])
secret = sys.argv[8]
secret_b = secret.encode()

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

def send_spoof_syn_python(src_ip, dst_ip, dst_port, count=3):
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
    s.setsockopt(socket.IPPROTO_IP, socket.IP_HDRINCL, 1)
    try:
        for i in range(count):
            sport = 42000 + i
            seq = 100000 + i * 1000
            src_b = socket.inet_aton(src_ip)
            dst_b = socket.inet_aton(dst_ip)
            ip_hdr_zero = struct.pack(
                "!BBHHHBBH4s4s",
                0x45, 0, 40, (54321 + i) & 0xFFFF, 0, 64, socket.IPPROTO_TCP, 0, src_b, dst_b
            )
            ip_hdr = struct.pack(
                "!BBHHHBBH4s4s",
                0x45, 0, 40, (54321 + i) & 0xFFFF, 0, 64, socket.IPPROTO_TCP, checksum16(ip_hdr_zero), src_b, dst_b
            )
            tcp_hdr_zero = struct.pack(
                "!HHLLBBHHH",
                sport, dst_port, seq, 0, (5 << 4), 0x02, 64240, 0, 0
            )
            pseudo = struct.pack("!4s4sBBH", src_b, dst_b, 0, socket.IPPROTO_TCP, len(tcp_hdr_zero))
            tcp_hdr = struct.pack(
                "!HHLLBBHHH",
                sport, dst_port, seq, 0, (5 << 4), 0x02, 64240, checksum16(pseudo + tcp_hdr_zero), 0
            )
            s.sendto(ip_hdr + tcp_hdr, (dst_ip, 0))
            time.sleep(0.15)
    finally:
        s.close()

def send_spoof_syn(src_ip, dst_ip, dst_port, count=3):
    try:
        if shutil.which("hping3"):
            subprocess.run(
                ["hping3", "-S", "-p", str(dst_port), "-a", src_ip, "-c", str(count), "-i", "u150000", dst_ip],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            return ""
        send_spoof_syn_python(src_ip, dst_ip, dst_port, count=count)
        return ""
    except Exception as e:
        return str(e)

recv_counts = {"gue": 0, "wg": 0, "awg": 0, "tcp": 0, "ipip": 0}
recv_lock = threading.Lock()
stop_event = threading.Event()
bound_errors = []
td_ipip = None

def start_foreign_responders():
    socks = {}
    def add_udp(port, key, reply_prefix):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(("0.0.0.0", port))
            socks[s] = ("udp", key, reply_prefix)
        except Exception as e:
            bound_errors.append(f"{key.upper()} port {port}/udp busy ({e}) -- stop existing tunnel or pick another test port")

    add_udp(p_gue, "gue", b"PONG_GUE:")
    add_udp(p_wg,  "wg",  b"\x02\x00\x00\x00")
    add_udp(p_awg, "awg", b"\x8b\x4d\xa2\x6f")

    try:
        st = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        st.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        st.bind(("0.0.0.0", p_tcp))
        st.listen(5)
        socks[st] = ("tcp", "tcp", b"PONG_TCP:")
    except Exception as e:
        bound_errors.append(f"TCP port {p_tcp}/tcp busy ({e})")

    while not stop_event.is_set() and socks:
        try:
            r, _, _ = select.select(list(socks.keys()), [], [], 0.3)
        except Exception:
            break
        for s in r:
            kind, key, rpref = socks[s]
            try:
                if kind == "udp":
                    data, addr = s.recvfrom(4096)
                    if secret_b in data:
                        with recv_lock:
                            recv_counts[key] += 1
                        if key == "wg":
                            resp = rpref + os.urandom(4) + secret_b + os.urandom(92 - 8 - len(secret_b))
                        elif key == "awg":
                            resp = rpref + secret_b + os.urandom(120)
                        else:
                            resp = rpref + secret_b
                        s.sendto(resp, addr)
                else:
                    conn, _ = s.accept()
                    conn.settimeout(2.0)
                    data = conn.recv(512)
                    if secret_b in data:
                        with recv_lock:
                            recv_counts["tcp"] += 1
                        conn.sendall(b"PONG_TCP:" + secret_b + b"\n")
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
    try:
        td_ipip = subprocess.Popen(
            ["tcpdump", "-l", "-nn", "-i", "any", f"ip proto 4 and src host {ir_ip}"],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )
    except Exception:
        return
    assert td_ipip.stdout is not None
    for line in td_ipip.stdout:
        if stop_event.is_set():
            break
        if ir_ip in line:
            with recv_lock:
                recv_counts["ipip"] += 1

resp_thread = threading.Thread(target=start_foreign_responders, daemon=True)
ipip_thread = threading.Thread(target=start_ipip_sniffer, daemon=True)
resp_thread.start()
ipip_thread.start()
time.sleep(0.4)

ctrl = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
ctrl.settimeout(25.0)
try:
    ctrl.connect((ir_ip, ctrl_port))
except Exception as e:
    stop_event.set()
    print(f"[ERROR] Cannot connect to Iran Test Agent at {ir_ip}:{ctrl_port} ({e})", flush=True)
    print("Make sure Option 1 (Iran Auto Token Test) is running on Iran and TCP port is reachable.", flush=True)
    sys.exit(1)

f = ctrl.makefile("rwb", buffering=0)

def rpc(obj):
    f.write((json.dumps(obj) + "\n").encode())
    line = f.readline()
    if not line:
        raise RuntimeError("Iran Test Agent closed the connection unexpectedly.")
    return json.loads(line.decode("utf-8"))

try:
    hello = rpc({"cmd": "hello", "secret": secret})
    if not hello.get("ok"):
        raise RuntimeError(f"Auth failed: {hello.get('err')}")
    kh_seen_ip = hello.get("peer_ip", "unknown")

    print("[1/3] Testing IP Spoofing (External 1.2.3.4 & Iran /24 neighbor)...", flush=True)
    rpc({"cmd": "reset_spoof"})
    neighbor_ip = compute_ir_neighbor(ir_ip)
    err1 = send_spoof_syn("1.2.3.4", ir_ip, spoof_port, count=3)
    err2 = send_spoof_syn(neighbor_ip, ir_ip, spoof_port, count=3)
    if err1 or err2:
        bound_errors.append(f"Spoof packet send error: {err1 or err2}")
    time.sleep(1.3)
    spoof_res = rpc({"cmd": "get_spoof"}).get("seen", {})

    ext_spoof_cnt = spoof_res.get("1.2.3.4", 0)
    ir_nbr_cnt = spoof_res.get(neighbor_ip, 0)

    print("[2/3] Running Iran -> Foreign protocol probes (GUE / AdvGUE / WG / AWG / IPIP)...", flush=True)
    probe_res = rpc({
        "cmd": "run_probes",
        "p_gue": p_gue,
        "p_wg": p_wg,
        "p_awg": p_awg,
        "p_tcp": p_tcp,
    })
    time.sleep(0.5)

    with recv_lock:
        kh_recv = dict(recv_counts)

    print("[3/3] Compiling results...\n", flush=True)

    gue = probe_res["gue"]
    tcp = probe_res["tcp"]
    wg = probe_res["wg"]
    awg = probe_res["awg"]

    gue_ok = (gue["replies"] > 0) or (kh_recv["gue"] > 0)
    tcp_ok = bool(tcp["ok"])
    wg_ok = wg["replies"] > 0
    awg_ok = awg["replies"] > 0
    ipip_ok = kh_recv["ipip"] > 0
    spoof_ok = ext_spoof_cnt > 0

    def status_tag(ok, warn_only=False):
        if ok:
            return "[PASS]"
        return "[WARN]" if warn_only else "[FAIL]"

    lines = []
    lines.append("======================================================================")
    lines.append(f"  ODIN TUNNEL DIAGNOSTIC REPORT  |  Iran {ir_ip} <-> Foreign {kh_seen_ip}")
    lines.append("======================================================================")
    if bound_errors:
        lines.append("  Port warnings on Foreign (existing service may occupy test port):")
        for be in bound_errors:
            lines.append(f"    ! {be}")
        lines.append("----------------------------------------------------------------------")

    lines.append("  [A] DSR IP SPOOFING FEASIBILITY")
    lines.append(f"    {status_tag(spoof_ok)} Foreign DC Spoofing (1.2.3.4 -> {ir_ip}:{spoof_port})"
                 f"   : {ext_spoof_cnt}/3 received")
    if ir_nbr_cnt > 0:
        lines.append(f"    [PASS] Iran /24 Prefix Spoof ({neighbor_ip} -> {ir_ip}) : {ir_nbr_cnt}/3 received (Border open!)")
    else:
        lines.append(f"    [WARN] Iran /24 Prefix Spoof ({neighbor_ip} -> {ir_ip}) : 0/3 received"
                     " (Iran DC local uRPF or border filter)")

    lines.append("----------------------------------------------------------------------")
    lines.append("  [B] TUNNEL PROTOCOLS (IRAN -> FOREIGN DIRECTION)")

    if gue["replies"] > 0:
        gue_detail = f"{gue['replies']}/3 bidirectional, avg {gue['avg_ms']} ms (Foreign rx: {kh_recv['gue']}/3)"
    elif kh_recv["gue"] > 0:
        gue_detail = f"One-way OK! Foreign received {kh_recv['gue']}/3 (sufficient for Standard GUE DSR)"
    else:
        gue_detail = "0/3 received on Foreign (UDP blocked, cloud firewall, or port busy)"
    lines.append(f"    {status_tag(gue_ok)} 1) Standard GUE (UDP {p_gue:<5})          : {gue_detail}")

    tcp_detail = f"TCP handshake + echo OK, {tcp['rtt_ms']} ms" if tcp_ok else f"Failed ({tcp['err']})"
    lines.append(f"    {status_tag(tcp_ok)} 2) Advanced GUE / udp2raw (TCP {p_tcp:<5}) : {tcp_detail}")

    if wg_ok:
        wg_detail = f"{wg['replies']}/3 WG handshakes OK, avg {wg['avg_ms']} ms"
    elif kh_recv["wg"] > 0:
        wg_detail = f"Foreign saw {kh_recv['wg']}/3 but replies dropped (asymmetric/DPI)"
    else:
        wg_detail = "0/3 received (WireGuard signature likely blocked by DPI)"
    lines.append(f"    {status_tag(wg_ok)} 3) WireGuard DSR (UDP {p_wg:<5})          : {wg_detail}")

    if awg_ok:
        awg_detail = f"{awg['replies']}/3 obfuscated replies OK, avg {awg['avg_ms']} ms"
    elif kh_recv["awg"] > 0:
        awg_detail = f"Foreign saw {kh_recv['awg']}/3 but replies dropped"
    else:
        awg_detail = "0/3 received (UDP blocked or cloud firewall)"
    lines.append(f"    {status_tag(awg_ok)} 4) AmneziaWG DSR (UDP {p_awg:<5})          : {awg_detail}")

    ipip_detail = f"{kh_recv['ipip']}/3 received on Foreign" if ipip_ok else "0/3 received (Proto 4 filtered)"
    lines.append(f"    {status_tag(ipip_ok, warn_only=True)} 5) Bonus: Raw IPIP (IP Proto 4)       : {ipip_detail}")

    lines.append("----------------------------------------------------------------------")
    lines.append("  [C] RECOMMENDATION")
    if not spoof_ok:
        lines.append("    X Foreign datacenter blocks IP spoofing (uRPF enabled).")
        lines.append("      DSR asymmetric download CANNOT work with this Foreign server.")
    else:
        working = []
        if gue_ok: working.append("Standard GUE")
        if tcp_ok: working.append("Advanced GUE (udp2raw)")
        if wg_ok:  working.append("WireGuard DSR")
        if awg_ok: working.append("AmneziaWG DSR")

        if not working:
            lines.append("    ! Spoofing is OPEN, but all tunnel ports failed.")
            lines.append("      Check Foreign cloud/external firewall for UDP/TCP test ports.")
        else:
            lines.append(f"    + Spoofing is OPEN! Working modes: {', '.join(working)}")
            if awg_ok and not wg_ok:
                lines.append("    * DPI detected on standard WireGuard! Use: AmneziaWG DSR or Advanced GUE.")
            elif awg_ok and gue_ok:
                lines.append("    * Fastest / lowest CPU : Standard GUE")
                lines.append("    * Best security + DPI  : AmneziaWG DSR (or Advanced GUE)")
            elif tcp_ok and not gue_ok:
                lines.append("    * UDP appears restricted; use: Advanced GUE (udp2raw FakeTCP).")
            if ir_nbr_cnt == 0:
                lines.append("    * Tip: Same-/24 spoof didn't reach Iran (often normal due to Iran DC LAN uRPF).")
                lines.append("      After setup, test with a real mobile/home client or 2nd Iran server.")
    lines.append("======================================================================")

    report_text = "\n".join(lines)
    print(report_text, flush=True)

    try:
        rpc({"cmd": "finish", "report": report_text})
    except Exception:
        pass
finally:
    stop_event.set()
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

    clean_ipt_by_tag "$TEST_COMMENT"
    if (( restore_lo_vip == 1 )); then
        if ! ip addr show dev lo 2>/dev/null | grep -qw "${T_IR_IP}/32"; then
            ip addr add "${T_IR_IP}/32" dev lo 2>/dev/null || true
            log "Restored active DSR VIP ${T_IR_IP}/32 on lo."
        fi
    fi
    log "Temporary Foreign test rules cleaned up."
    pause_key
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
            read -r -p "Test TCP port to listen on [4444]: " tport
            tport="${tport:-4444}"
            read -r -p "Listen duration in seconds [45]: " dur
            dur="${dur:-45}"
            log "Listening on port ${tport} for ${dur}s (Ctrl+C to stop early)..."
            printf 'Run Option 2 on your Foreign server now!\n\n'
            local capfile
            capfile="$(mktemp)"
            timeout "${dur}" tcpdump -l -nn -i any "tcp and dst port ${tport} and (tcp[tcpflags] & tcp-syn != 0) and (tcp[tcpflags] & tcp-ack == 0)" 2>/dev/null | tee "$capfile" || true
            printf '\n--- Spoof Receiver Summary ---\n'
            if [[ -s "$capfile" ]]; then
                local srcs
                srcs="$(awk '{for(i=1;i<=NF;i++) if($i=="IP") {print $(i+1)}}' "$capfile" | sed 's/\.[0-9]*$//' | sort -u)"
                printf '%s[PASS]%s Received spoofed SYN packets from source IP(s):\n' "$C_GREEN" "$C_RESET"
                printf '%s\n' "$srcs"
            else
                printf '%s[FAIL]%s No spoofed SYN packets received on port %s.\n' "$C_RED" "$C_RESET" "$tport"
            fi
            rm -f "$capfile"
            pause_key
            ;;
        2)
            install_pkgs hping3
            local tport target_ip src_ip
            read -r -p "Target Iran IP to send spoofed SYN packets to [${IR_IP}]: " target_ip
            target_ip="${target_ip:-$IR_IP}"
            valid_ipv4 "$target_ip" || { err "Invalid target IP."; pause_key; return; }
            read -r -p "Target TCP port [4444]: " tport
            tport="${tport:-4444}"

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

            log "Sending 3 spoofed SYN packets: ${src_ip} -> ${target_ip}:${tport} ..."
            hping3 -S -p "$tport" -a "$src_ip" -c 3 "$target_ip" 2>&1 || true
            printf '\nCheck the RECEIVER terminal on %s to verify if %s arrived.\n' "$target_ip" "$src_ip"
            pause_key
            ;;
        *) return ;;
    esac
}

test_active_health() {
    printf '\n%s=== ACTIVE TUNNEL HEALTH & DSR VERIFICATION ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    if ! load_config 2>/dev/null; then
        err "No active configuration found at ${CONF_FILE}."
        pause_key
        return
    fi

    printf 'Role: %s | Mode: %s | %s -> %s | Ports: %s (%s)\n\n' \
        "$ROLE" "$(mode_label "$MODE")" "$IR_IP" "$KH_IP" "$PORTS" "$PROTO"

    case "$MODE" in
        wireguard|amneziawg)
            local tool tun_dev peer_tun_ip
            if [[ "$MODE" == "wireguard" ]]; then
                tool="wg"; tun_dev="$WG_IF"
            else
                tool="awg"; tun_dev="$AWG_IF"
            fi
            [[ "$ROLE" == "iran" ]] && peer_tun_ip="$TUN_KH_IP" || peer_tun_ip="$TUN_IR_IP"

            if ip link show dev "$tun_dev" >/dev/null 2>&1; then
                printf '%s[PASS]%s Interface %s is UP\n' "$C_GREEN" "$C_RESET" "$tun_dev"
                "$tool" show "$tun_dev" || true
            else
                printf '%s[FAIL]%s Interface %s is DOWN\n' "$C_RED" "$C_RESET" "$tun_dev"
            fi

            printf '\nPinging tunnel peer %s ...\n' "$peer_tun_ip"
            if ping -c 3 -W 2 "$peer_tun_ip" >/dev/null 2>&1; then
                printf '%s[PASS]%s Encrypted tunnel connectivity OK (ping %s succeeded!)\n' "$C_GREEN" "$C_RESET" "$peer_tun_ip"
            else
                printf '%s[FAIL]%s Cannot ping %s through tunnel. Check firewall UDP %s on both servers.\n' "$C_RED" "$C_RESET" "$peer_tun_ip" "$TUN_PORT"
            fi
            ;;

        gue|gue_udp2raw)
            if [[ "$MODE" == "gue_udp2raw" ]]; then
                if systemctl is-active --quiet odin-udp2raw.service; then
                    printf '%s[PASS]%s odin-udp2raw.service is active\n' "$C_GREEN" "$C_RESET"
                    journalctl -u odin-udp2raw.service -n 5 --no-pager 2>/dev/null || true
                else
                    printf '%s[FAIL]%s odin-udp2raw.service is NOT active\n' "$C_RED" "$C_RESET"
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
    esac

    if [[ "$ROLE" == "foreign" ]]; then
        printf '\nForeign DSR Checks:\n'
        if ip addr show dev lo | grep -qw "${IR_IP}/32"; then
            printf '%s[PASS]%s VIP %s/32 is bound on lo\n' "$C_GREEN" "$C_RESET" "$IR_IP"
        else
            printf '%s[FAIL]%s VIP %s/32 is MISSING on lo\n' "$C_RED" "$C_RESET" "$IR_IP"
        fi
        printf 'Policy routing rules:\n'
        ip -4 rule show | head -n 6
        printf '\nInbound listener check:\n'
        check_foreign_listeners
    else
        printf '\nIran Forwarding Counters:\n'
        iptables -t raw -nvxL PREROUTING 2>/dev/null | grep "$IPT_COMMENT" || true
        if [[ "$MODE" == "wireguard" || "$MODE" == "amneziawg" ]]; then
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
    load_config 2>/dev/null || true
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
            [[ "$MODE" == "wireguard" ]] && cap_if="$WG_IF"
            [[ "$MODE" == "amneziawg" ]] && cap_if="$AWG_IF"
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
        printf '  %s1) Auto Token Test -- Start on IRAN    (Generates ODINT1 Token)%s\n' "$C_GREEN" "$C_RESET"
        printf '  %s2) Auto Token Test -- Run on FOREIGN   (Paste Token -> Tests ALL)%s\n' "$C_GREEN" "$C_RESET"
        printf '  3) Active Tunnel Health & DSR Verification\n'
        printf '  4) Live Bandwidth Split Measurement (RX/TX Delta)\n'
        printf '  5) Manual IP Spoofing Test (e.g. with 2nd Iran Server)\n'
        printf '  6) Packet Capture Helper (tcpdump)\n'
        printf '  0) Back to Main Menu\n'
        local choice
        read -r -p "Select test [0-6]: " choice
        case "$choice" in
            1) token_test_iran ;;
            2) token_test_foreign ;;
            3) test_active_health ;;
            4) test_bandwidth_split ;;
            5) test_spoofing_manual ;;
            6) test_tcpdump_helper ;;
            0) return ;;
            *) err "Invalid selection." ;;
        esac
    done
}

# ==============================================================================
# Status, Uninstall & Main Menu
# ==============================================================================

show_detailed_status() {
    printf '\n%s=== ODIN TUNNEL -- DETAILED STATUS ===%s\n' "$C_BOLD$C_CYAN" "$C_RESET"
    if ! load_config 2>/dev/null; then
        warn "No configuration saved at ${CONF_FILE}."
        return 0
    fi
    printf 'Role:      %s\n' "$ROLE"
    printf 'Mode:      %s\n' "$(mode_label "$MODE")"
    printf 'Iran IP:   %s\n' "$IR_IP"
    printf 'Foreign:   %s\n' "$KH_IP"
    printf 'Ports:     %s (%s)\n' "$PORTS" "$PROTO"
    printf 'Tun Port:  %s | MSS: %s | NIC: %s\n' "$TUN_PORT" "$MSS" "$IFACE"
    printf 'Proxy:     %s (%s)\n' "$PROXY_MODE" "$(mask_proxy_url "$FALLBACK_PROXY")"
    [[ "$MODE" == "gue_udp2raw" ]] && printf 'FakeTCP:   %s\n' "$RAW_PORT"

    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        printf 'Service:   %s (%s)\n' \
            "$(systemctl is-active odin-tunnel.service 2>/dev/null || echo inactive)" \
            "$(systemctl is-enabled odin-tunnel.service 2>/dev/null || echo disabled)"
    fi

    printf '\n--- Policy Routing Rules ---\n'
    ip -4 rule show

    printf '\n--- Managed iptables Rules ---\n'
    local t
    for t in raw mangle nat filter; do
        iptables -t "$t" -S 2>/dev/null | grep -E -- "--comment \"?${IPT_COMMENT}\"?" | sed "s/^/[${t}] /" || true
    done

    if [[ "$ROLE" == "iran" && ( "$MODE" == "gue" || "$MODE" == "gue_udp2raw" ) ]]; then
        printf '\n--- IPVS Stats (OutBytes should stay 0) ---\n'
        ipvsadm -Ln --stats 2>/dev/null || true
    elif [[ "$MODE" == "wireguard" ]]; then
        printf '\n--- WireGuard Status ---\n'
        wg show "$WG_IF" 2>/dev/null || echo "${WG_IF} not active"
    elif [[ "$MODE" == "amneziawg" ]]; then
        printf '\n--- AmneziaWG Status ---\n'
        awg show "$AWG_IF" 2>/dev/null || echo "${AWG_IF} not active"
    fi

    if [[ "$ROLE" == "foreign" ]]; then
        printf '\n--- Foreign VIP & Listeners ---\n'
        ip addr show dev lo | grep -w "${IR_IP}/32" || echo "VIP NOT on lo"
        check_foreign_listeners
    fi
}

uninstall_all() {
    if load_config 2>/dev/null; then
        teardown_runtime
    else
        clean_ipt_comment
        clean_ipt_by_tag "$TEST_COMMENT"
        stop_udp2raw_service
        stop_wg_interfaces
        restore_local_rule_to_0
    fi
    restore_sysctl_backup

    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl disable --now odin-tunnel.service >/dev/null 2>&1 || true
        rm -f "$SERVICE_FILE" "$UDP2RAW_SERVICE"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    rm -f "$CONF_FILE" "$INSTALL_BIN" "$WG_CONF" "$AWG_CONF"
    rmdir "$STATE_DIR" 2>/dev/null || true
    log "Odin Tunnel completely uninstalled and sysctl values restored."
}

print_banner() {
    local status_line="Not configured yet"
    local svc_state="inactive"
    if load_config 2>/dev/null; then
        if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet odin-tunnel.service 2>/dev/null; then
            svc_state="active"
        fi
        status_line="Role: ${ROLE^^} | Mode: ${MODE} | ${IR_IP} -> ${KH_IP} | Ports: ${PORTS} | Service: ${svc_state}"
    fi
    printf '\n%s================================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '%s              ODIN TUNNEL v%s  --  DSR L3 MANAGER             %s\n' "$C_BOLD$C_CYAN" "$APP_VERSION" "$C_RESET"
    printf '%s================================================================%s\n' "$C_CYAN" "$C_RESET"
    printf '  %s%s%s\n' "$C_YELLOW" "$status_line" "$C_RESET"
    printf '  %sProxy: %s (%s)%s\n' "$C_DIM" "$PROXY_MODE" "$(mask_proxy_url "$FALLBACK_PROXY")" "$C_RESET"
    printf '%s----------------------------------------------------------------%s\n' "$C_CYAN" "$C_RESET"
}

main_menu() {
    while true; do
        print_banner
        printf '   1) Setup / Reconfigure IRAN Server (Director / Relay)\n'
        printf '   2) Setup / Reconfigure FOREIGN Server (Exit / Real Server)\n'
        printf '   3) Show Foreign Setup Token (ODIN1:...)\n'
        printf '   4) Add / Change Inbound Ports\n'
        printf '   5) Testing & Diagnostics Menu (Auto Token Test / Health / BW)\n'
        printf '   6) Fallback Proxy Settings & Connectivity Test\n'
        printf '   7) Show Detailed Status & Counters\n'
        printf '   8) Restart Tunnel Service\n'
        printf '   9) Stop Tunnel (Temporary)\n'
        printf '  10) Uninstall Completely & Restore Defaults\n'
        printf '   0) Exit\n'
        printf '%s================================================================%s\n' "$C_CYAN" "$C_RESET"

        local choice
        read -r -p "Choose an option [0-10]: " choice
        case "$choice" in
            1) wizard_iran ;;
            2) wizard_foreign ;;
            3)
                if load_config 2>/dev/null && [[ "$ROLE" == "iran" ]]; then
                    printf '\nForeign Setup Token:\n\n%s%s%s\n\n' "$C_BOLD$C_YELLOW" "$(encode_setup_token)" "$C_RESET"
                else
                    warn "Setup Token is generated on the IRAN server after running Option 1."
                fi
                pause_key
                ;;
            4) change_ports_wizard ;;
            5) testing_menu ;;
            6) proxy_settings_menu ;;
            7) show_detailed_status; pause_key ;;
            8)
                if load_config 2>/dev/null; then
                    [[ "$ROLE" == "iran" ]] && apply_iran || apply_foreign
                else
                    err "No saved config found."
                fi
                pause_key
                ;;
            9)
                load_config 2>/dev/null || true
                teardown_runtime
                log "Odin Tunnel stopped temporarily."
                pause_key
                ;;
            10)
                read -r -p "Are you sure you want to uninstall Odin Tunnel completely? [y/N]: " ans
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
${APP_NAME} v${APP_VERSION}

Usage:
  sudo bash $0              Open interactive setup & testing menu
  sudo bash $0 apply        Apply saved configuration (used by systemd)
  sudo bash $0 stop         Stop active runtime rules
  sudo bash $0 status       Show detailed status and counters
  sudo bash $0 proxy-test   Test direct vs fallback proxy connectivity
  sudo bash $0 uninstall    Remove all rules, configs, and systemd services

Environment Overrides:
  ODIN_PROXY="http://user:pass@host:port"   Override fallback proxy URL
  ODIN_PROXY_MODE="auto|always|off"         Override proxy mode
EOF
}

main() {
    local cmd="${1:-menu}"
    case "$cmd" in
        -h|--help)
            usage
            exit 0
            ;;
        menu)
            require_root
            main_menu
            ;;
        apply)
            require_root
            load_config || die "Config file not found: ${CONF_FILE}"
            if [[ "$ROLE" == "iran" ]]; then
                apply_iran
            elif [[ "$ROLE" == "foreign" ]]; then
                apply_foreign
            else
                die "Invalid ROLE in ${CONF_FILE}: ${ROLE}"
            fi
            ;;
        stop)
            require_root
            load_config 2>/dev/null || true
            teardown_runtime
            ;;
        status)
            require_root
            show_detailed_status
            ;;
        proxy-test)
            require_root
            load_config 2>/dev/null || true
            test_proxy_connectivity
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
