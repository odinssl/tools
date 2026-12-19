#!/usr/bin/env bash
# ==============================================================================
# Odin Tunnel - Asymmetric Layer 3 DSR Tunnel Manager
# Version: 3.0.0
# Supported Modes:
#   - gue          : Standard GUE (IPVS-TUN with UDP GUE encapsulation)
#   - gue-udp2raw  : Advanced GUE (IPVS-TUN GUE wrapped in udp2raw FakeTCP)
#   - wireguard    : WireGuard Layer 3 DSR (wg-odin)
#   - amneziawg    : AmneziaWG Obfuscated Layer 3 DSR (awg-odin)
# Profiles: ECO | TURBO | HYPER
# License: MIT
# ==============================================================================

set -uo pipefail

# ------------------------------------------------------------------------------
# Global Constants
# ------------------------------------------------------------------------------
readonly SCRIPT_VERSION="3.0.0"
readonly SCRIPT_NAME="Odin Tunnel"
readonly ODIN_REPO_URL="${ODIN_REPO_URL:-https://github.com/CIAUB/C-Tunnel}"
readonly INSTALL_BIN="/usr/local/bin/odin-tunnel"
readonly INSTALL_DIR="/etc/odin-tunnel"
readonly CONFIG_FILE="${INSTALL_DIR}/odin-tunnel.conf"
readonly STATE_DIR="/var/lib/odin-tunnel"
readonly SYSCTL_BACKUP="${STATE_DIR}/sysctl.backup"
readonly SYSCTL_FILE="/etc/sysctl.d/99-odin-tunnel.conf"
readonly LOG_FILE="/var/log/odin-tunnel.log"
readonly UNIT_DIR="/etc/systemd/system"
readonly SYSTEMD_UNIT="odin-tunnel.service"
readonly UDP2RAW_UNIT="odin-udp2raw.service"
readonly UDP2RAW_BIN="/usr/local/bin/udp2raw"

readonly WG_CONF_DIR="/etc/wireguard"
readonly AWG_CONF_DIR="/etc/amnezia/amneziawg"
readonly IF_WG="wg-odin"
readonly IF_AWG="awg-odin"
readonly IF_GUE="tunl0"

readonly FWMARK_FOREIGN="333856"
readonly FWMARK_IRAN="333857"
readonly TABLE_FOREIGN="200"
readonly TABLE_IRAN="201"
readonly RULE_PRIO="100"

readonly CHAIN_MANGLE_PRE="ODIN_MANGLE_PRE"
readonly CHAIN_MANGLE_OUT="ODIN_MANGLE_OUT"
readonly CHAIN_NAT_PRE="ODIN_NAT_PRE"
readonly CHAIN_NAT_OUT="ODIN_NAT_OUT"

readonly DEFAULT_GUE_PORT="5555"
readonly DEFAULT_WG_PORT="51820"
readonly DEFAULT_AWG_PORT="51821"
readonly DEFAULT_UDP2RAW_PORT="4096"
readonly DEFAULT_LOCAL_GUE_PORT="15555"
readonly DEFAULT_TUN_IRAN_IP="10.200.200.1"
readonly DEFAULT_TUN_FOREIGN_IP="10.200.200.2"
readonly DEFAULT_TUN_CIDR="30"
readonly DEFAULT_TEST_PORT="49152"

# Colors
if [[ -t 1 ]]; then
    readonly C_RED=$'\033[0;31m'
    readonly C_GRN=$'\033[0;32m'
    readonly C_YLW=$'\033[1;33m'
    readonly C_BLU=$'\033[0;34m'
    readonly C_CYN=$'\033[0;36m'
    readonly C_BLD=$'\033[1m'
    readonly C_RST=$'\033[0m'
else
    readonly C_RED="" C_GRN="" C_YLW="" C_BLU="" C_CYN="" C_BLD="" C_RST=""
fi

# ------------------------------------------------------------------------------
# Runtime Configuration Variables (persisted in CONFIG_FILE)
# ------------------------------------------------------------------------------
ROLE=""
MODE="amneziawg"
PROFILE="TURBO"
IRAN_IP=""
FOREIGN_IP=""
WAN_IF=""
WAN_GW=""
TUN_PORT=""
UDP2RAW_PORT="${DEFAULT_UDP2RAW_PORT}"
LOCAL_GUE_PORT="${DEFAULT_LOCAL_GUE_PORT}"
FORWARD_PORTS="443,8443"
FORWARD_PROTO="tcp"
TUN_IRAN_IP="${DEFAULT_TUN_IRAN_IP}"
TUN_FOREIGN_IP="${DEFAULT_TUN_FOREIGN_IP}"
TUN_CIDR="${DEFAULT_TUN_CIDR}"
TUN_MTU=""

# Crypto / obfuscation parameters
WG_PRIVKEY=""
WG_PUBKEY=""
WG_PEER_PUBKEY=""
WG_PSK=""
IRAN_WG_PRIVKEY=""
FOREIGN_WG_PRIVKEY=""
FOREIGN_WG_PUBKEY=""
IRAN_WG_PUBKEY=""
U2R_KEY=""
AWG_JC=""
AWG_JMIN=""
AWG_JMAX=""
AWG_S1=""
AWG_S2=""
AWG_H1=""
AWG_H2=""
AWG_H3=""
AWG_H4=""

# Fallback proxy engine (empty by default for safe public distribution)
PROXY_MODE="auto"
PROXY_URL="${ODIN_PROXY:-}"

# ------------------------------------------------------------------------------
# Logging & Helpers
# ------------------------------------------------------------------------------
log_msg() {
    local level="$1"
    shift
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    mkdir -p "$(dirname "${LOG_FILE}")" 2>/dev/null || true
    printf '[%s] [%s] %s\n' "${ts}" "${level}" "$*" >> "${LOG_FILE}" 2>/dev/null || true
}

info()  { printf '%s[INFO]%s %s\n' "${C_CYN}" "${C_RST}" "$*"; log_msg "INFO" "$*"; }
ok()    { printf '%s[ OK ]%s %s\n' "${C_GRN}" "${C_RST}" "$*"; log_msg "OK" "$*"; }
warn()  { printf '%s[WARN]%s %s\n' "${C_YLW}" "${C_RST}" "$*"; log_msg "WARN" "$*"; }
err()   { printf '%s[ERR ]%s %s\n' "${C_RED}" "${C_RST}" "$*" >&2; log_msg "ERR" "$*"; }

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        err "This script must be run as root (use sudo)."
        exit 1
    fi
}

ensure_dirs() {
    mkdir -p "${INSTALL_DIR}" "${STATE_DIR}" "${WG_CONF_DIR}" "${AWG_CONF_DIR}"
    chmod 700 "${INSTALL_DIR}" "${STATE_DIR}" "${WG_CONF_DIR}" "${AWG_CONF_DIR}"
}

pause_prompt() {
    echo ""
    read -r -p "Press Enter to continue..." _ || true
}

confirm_yn() {
    local prompt="$1"
    local default="${2:-n}"
    local ans=""
    if [[ "${default}" == "y" ]]; then
        read -r -p "${prompt} [Y/n]: " ans || true
        ans="${ans:-y}"
    else
        read -r -p "${prompt} [y/N]: " ans || true
        ans="${ans:-n}"
    fi
    [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

valid_ipv4() {
    local ip="$1"
    local IFS='.'
    local -a octets
    [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    read -r -a octets <<< "${ip}"
    for o in "${octets[@]}"; do
        (( 10#${o} >= 0 && 10#${o} <= 255 )) || return 1
    done
    return 0
}

valid_port() {
    local p="$1"
    [[ "${p}" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

valid_port_spec() {
    local spec="$1"
    local item p1 p2
    local cleaned="${spec//[[:space:]]/}"
    [[ -n "${cleaned}" ]] || return 1
    IFS=',' read -r -a items <<< "${cleaned}"
    for item in "${items[@]}"; do
        item="${item#tcp:}"
        item="${item#udp:}"
        if [[ "${item}" =~ ^([0-9]+)[-|:]([0-9]+)$ ]]; then
            p1="${BASH_REMATCH[1]}"
            p2="${BASH_REMATCH[2]}"
            valid_port "${p1}" && valid_port "${p2}" && (( p1 <= p2 )) || return 1
        elif [[ "${item}" =~ ^[0-9]+$ ]]; then
            valid_port "${item}" || return 1
        else
            return 1
        fi
    done
    return 0
}

valid_b64_key() {
    [[ "$1" =~ ^[A-Za-z0-9+/=]{32,64}$ ]]
}

detect_wan() {
    local route_line
    route_line="$(ip -4 route show default 2>/dev/null | head -n 1 || true)"
    if [[ -n "${route_line}" ]]; then
        WAN_IF="$(awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' <<< "${route_line}")"
        WAN_GW="$(awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}' <<< "${route_line}")"
    fi
}

detect_public_ip() {
    local ip=""
    ip="$(smart_curl -fsS --connect-timeout 4 --max-time 6 https://api.ipify.org 2>/dev/null || true)"
    if ! valid_ipv4 "${ip}"; then
        ip="$(smart_curl -fsS --connect-timeout 4 --max-time 6 https://ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if ! valid_ipv4 "${ip}" && [[ -n "${WAN_IF}" ]]; then
        ip="$(ip -4 addr show dev "${WAN_IF}" scope global 2>/dev/null | awk '/inet /{split($2,a,"/"); print a[1]; exit}' || true)"
    fi
    printf '%s' "${ip}"
}

detect_os() {
    OS_ID="unknown"
    OS_VERSION=""
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        source /etc/os-release
        OS_ID="${ID:-unknown}"
        OS_VERSION="${VERSION_ID:-}"
    fi
}

get_active_tun_if() {
    case "${MODE}" in
        wireguard)   printf '%s' "${IF_WG}" ;;
        amneziawg)   printf '%s' "${IF_AWG}" ;;
        gue|gue-udp2raw) printf '%s' "${IF_GUE}" ;;
        *)           printf '%s' "" ;;
    esac
}

get_default_tun_port() {
    case "${MODE}" in
        wireguard)       printf '%s' "${DEFAULT_WG_PORT}" ;;
        amneziawg)       printf '%s' "${DEFAULT_AWG_PORT}" ;;
        gue|gue-udp2raw) printf '%s' "${DEFAULT_GUE_PORT}" ;;
        *)               printf '%s' "${DEFAULT_AWG_PORT}" ;;
    esac
}

get_default_mtu() {
    case "${MODE}" in
        wireguard)   printf '%s' "1400" ;;
        amneziawg)   printf '%s' "1380" ;;
        gue)         printf '%s' "1420" ;;
        gue-udp2raw) printf '%s' "1340" ;;
        *)           printf '%s' "1380" ;;
    esac
}

rand_range() {
    local min="$1" max="$2"
    python3 -c "import secrets, sys; lo, hi = int(sys.argv[1]), int(sys.argv[2]); print(lo + secrets.randbelow(hi - lo + 1))" "${min}" "${max}"
}

rand_hex() {
    local bytes="${1:-16}"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex "${bytes}"
    else
        python3 -c "import secrets, sys; print(secrets.token_hex(int(sys.argv[1])))" "${bytes}"
    fi
}

generate_awg_params() {
    AWG_JC="$(rand_range 4 8)"
    AWG_JMIN="$(rand_range 40 60)"
    AWG_JMAX="$(rand_range 80 120)"
    AWG_S1="$(rand_range 20 140)"
    AWG_S2="$(rand_range 20 140)"
    while (( AWG_S1 + 56 == AWG_S2 )); do
        AWG_S2="$(rand_range 20 140)"
    done

    local -a hs=()
    local candidate dup h
    while (( ${#hs[@]} < 4 )); do
        candidate="$(rand_range 5 2147483647)"
        dup=0
        for h in "${hs[@]+"${hs[@]}"}"; do
            if [[ "${h}" == "${candidate}" ]]; then
                dup=1
                break
            fi
        done
        (( dup == 0 )) && hs+=("${candidate}")
    done
    AWG_H1="${hs[0]}"
    AWG_H2="${hs[1]}"
    AWG_H3="${hs[2]}"
    AWG_H4="${hs[3]}"
}

# ------------------------------------------------------------------------------
# Configuration Persistence (Safe key=value parser without eval/source)
# ------------------------------------------------------------------------------
save_config() {
    ensure_dirs
    local tmp_cfg="${CONFIG_FILE}.tmp.$$"
    cat > "${tmp_cfg}" <<EOF
ROLE=${ROLE}
MODE=${MODE}
PROFILE=${PROFILE}
IRAN_IP=${IRAN_IP}
FOREIGN_IP=${FOREIGN_IP}
WAN_IF=${WAN_IF}
WAN_GW=${WAN_GW}
TUN_PORT=${TUN_PORT}
UDP2RAW_PORT=${UDP2RAW_PORT}
LOCAL_GUE_PORT=${LOCAL_GUE_PORT}
FORWARD_PORTS=${FORWARD_PORTS}
FORWARD_PROTO=${FORWARD_PROTO}
TUN_IRAN_IP=${TUN_IRAN_IP}
TUN_FOREIGN_IP=${TUN_FOREIGN_IP}
TUN_CIDR=${TUN_CIDR}
TUN_MTU=${TUN_MTU}
WG_PRIVKEY=${WG_PRIVKEY}
WG_PUBKEY=${WG_PUBKEY}
WG_PEER_PUBKEY=${WG_PEER_PUBKEY}
WG_PSK=${WG_PSK}
IRAN_WG_PRIVKEY=${IRAN_WG_PRIVKEY}
FOREIGN_WG_PRIVKEY=${FOREIGN_WG_PRIVKEY}
FOREIGN_WG_PUBKEY=${FOREIGN_WG_PUBKEY}
IRAN_WG_PUBKEY=${IRAN_WG_PUBKEY}
U2R_KEY=${U2R_KEY}
AWG_JC=${AWG_JC}
AWG_JMIN=${AWG_JMIN}
AWG_JMAX=${AWG_JMAX}
AWG_S1=${AWG_S1}
AWG_S2=${AWG_S2}
AWG_H1=${AWG_H1}
AWG_H2=${AWG_H2}
AWG_H3=${AWG_H3}
AWG_H4=${AWG_H4}
PROXY_MODE=${PROXY_MODE}
PROXY_URL=${PROXY_URL}
EOF
    chmod 600 "${tmp_cfg}"
    mv -f "${tmp_cfg}" "${CONFIG_FILE}"
}

load_config() {
    [[ -f "${CONFIG_FILE}" ]] || return 0
    local line key val
    while IFS= read -r line || [[ -n "${line}" ]]; do
        [[ -z "${line}" || "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ "${line}" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        case "${key}" in
            ROLE) ROLE="${val}" ;;
            MODE) MODE="${val}" ;;
            PROFILE) PROFILE="${val}" ;;
            IRAN_IP) IRAN_IP="${val}" ;;
            FOREIGN_IP) FOREIGN_IP="${val}" ;;
            WAN_IF) WAN_IF="${val}" ;;
            WAN_GW) WAN_GW="${val}" ;;
            TUN_PORT) TUN_PORT="${val}" ;;
            UDP2RAW_PORT) UDP2RAW_PORT="${val}" ;;
            LOCAL_GUE_PORT) LOCAL_GUE_PORT="${val}" ;;
            FORWARD_PORTS) FORWARD_PORTS="${val}" ;;
            FORWARD_PROTO) FORWARD_PROTO="${val}" ;;
            TUN_IRAN_IP) TUN_IRAN_IP="${val}" ;;
            TUN_FOREIGN_IP) TUN_FOREIGN_IP="${val}" ;;
            TUN_CIDR) TUN_CIDR="${val}" ;;
            TUN_MTU) TUN_MTU="${val}" ;;
            WG_PRIVKEY) WG_PRIVKEY="${val}" ;;
            WG_PUBKEY) WG_PUBKEY="${val}" ;;
            WG_PEER_PUBKEY) WG_PEER_PUBKEY="${val}" ;;
            WG_PSK) WG_PSK="${val}" ;;
            IRAN_WG_PRIVKEY) IRAN_WG_PRIVKEY="${val}" ;;
            FOREIGN_WG_PRIVKEY) FOREIGN_WG_PRIVKEY="${val}" ;;
            FOREIGN_WG_PUBKEY) FOREIGN_WG_PUBKEY="${val}" ;;
            IRAN_WG_PUBKEY) IRAN_WG_PUBKEY="${val}" ;;
            U2R_KEY) U2R_KEY="${val}" ;;
            AWG_JC) AWG_JC="${val}" ;;
            AWG_JMIN) AWG_JMIN="${val}" ;;
            AWG_JMAX) AWG_JMAX="${val}" ;;
            AWG_S1) AWG_S1="${val}" ;;
            AWG_S2) AWG_S2="${val}" ;;
            AWG_H1) AWG_H1="${val}" ;;
            AWG_H2) AWG_H2="${val}" ;;
            AWG_H3) AWG_H3="${val}" ;;
            AWG_H4) AWG_H4="${val}" ;;
            PROXY_MODE) PROXY_MODE="${val}" ;;
            PROXY_URL) PROXY_URL="${val}" ;;
        esac
    done < "${CONFIG_FILE}"
}

self_install() {
    local src
    src="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"
    if [[ -f "${src}" && "${src}" != "${INSTALL_BIN}" ]]; then
        cp -f "${src}" "${INSTALL_BIN}"
        chmod 755 "${INSTALL_BIN}"
    fi
}

# ------------------------------------------------------------------------------
# Smart Fallback Proxy Engine (direct / http / socks5h / auto)
# ------------------------------------------------------------------------------
format_proxy_for_mode() {
    local target_mode="$1"
    local raw="${PROXY_URL}"
    [[ -n "${raw}" ]] || { printf ''; return 1; }
    local stripped="${raw#http://}"
    stripped="${stripped#https://}"
    stripped="${stripped#socks5h://}"
    stripped="${stripped#socks5://}"
    case "${target_mode}" in
        http)    printf 'http://%s' "${stripped}" ;;
        socks5h) printf 'socks5h://%s' "${stripped}" ;;
        *)       printf '%s' "${raw}" ;;
    esac
}

direct_probe() {
    curl -fsI --connect-timeout 4 --max-time 6 https://github.com >/dev/null 2>&1
}

choose_effective_proxy() {
    case "${PROXY_MODE}" in
        direct)
            printf ''
            ;;
        http)
            format_proxy_for_mode "http" || printf ''
            ;;
        socks5h)
            format_proxy_for_mode "socks5h" || printf ''
            ;;
        auto|*)
            if direct_probe; then
                printf ''
            elif [[ -n "${PROXY_URL}" ]]; then
                if [[ "${PROXY_URL}" == socks5* ]]; then
                    format_proxy_for_mode "socks5h"
                else
                    printf '%s' "${PROXY_URL}"
                fi
            else
                printf ''
            fi
            ;;
    esac
}

smart_curl() {
    local eff
    eff="$(choose_effective_proxy)"
    if [[ "${PROXY_MODE}" == "direct" ]]; then
        curl "$@"
        return $?
    fi
    if [[ -n "${eff}" ]]; then
        if curl --proxy "${eff}" "$@"; then
            return 0
        fi
        # Secondary fallback in auto mode: toggle between http and socks5h
        if [[ "${PROXY_MODE}" == "auto" && -n "${PROXY_URL}" ]]; then
            local alt
            if [[ "${eff}" == socks5h://* ]]; then
                alt="$(format_proxy_for_mode "http")"
            else
                alt="$(format_proxy_for_mode "socks5h")"
            fi
            if [[ -n "${alt}" ]]; then
                curl --proxy "${alt}" "$@" && return 0
            fi
            # Final fallback: try direct
            curl "$@"
            return $?
        fi
        return 1
    else
        curl "$@"
    fi
}

smart_apt() {
    local eff
    eff="$(choose_effective_proxy)"
    local -a opts=(-o "Acquire::Retries=2" -o "Acquire::http::Timeout=15" -o "Acquire::https::Timeout=15")
    if [[ -n "${eff}" ]]; then
        opts+=(-o "Acquire::http::Proxy=${eff}" -o "Acquire::https::Proxy=${eff}")
    fi
    if DEBIAN_FRONTEND=noninteractive apt-get "${opts[@]}" "$@"; then
        return 0
    fi
    if [[ "${PROXY_MODE}" == "auto" && -n "${PROXY_URL}" ]]; then
        warn "apt command failed with current route; retrying with alternate fallback..."
        local alt=""
        if [[ -z "${eff}" ]]; then
            alt="${PROXY_URL}"
        elif [[ "${eff}" == socks5h://* ]]; then
            alt="$(format_proxy_for_mode "http")"
        else
            alt="$(format_proxy_for_mode "socks5h")"
        fi
        if [[ -n "${alt}" ]]; then
            DEBIAN_FRONTEND=noninteractive apt-get \
                -o "Acquire::Retries=2" \
                -o "Acquire::http::Timeout=20" \
                -o "Acquire::https::Timeout=20" \
                -o "Acquire::http::Proxy=${alt}" \
                -o "Acquire::https::Proxy=${alt}" \
                "$@" && return 0
        fi
    fi
    return 1
}

smart_env_cmd() {
    local eff
    eff="$(choose_effective_proxy)"
    if [[ -n "${eff}" ]]; then
        http_proxy="${eff}" https_proxy="${eff}" HTTP_PROXY="${eff}" HTTPS_PROXY="${eff}" \
            all_proxy="${eff}" ALL_PROXY="${eff}" no_proxy="localhost,127.0.0.1,::1" "$@"
    else
        "$@"
    fi
}

test_proxy_connectivity() {
    echo ""
    info "Testing Direct connectivity to GitHub..."
    if curl -fsI --connect-timeout 5 --max-time 8 https://github.com >/dev/null 2>&1; then
        ok "Direct -> github.com: REACHABLE"
    else
        warn "Direct -> github.com: FAILED"
    fi

    info "Testing Direct connectivity to Launchpad..."
    if curl -fsI --connect-timeout 5 --max-time 8 https://launchpad.net >/dev/null 2>&1; then
        ok "Direct -> launchpad.net: REACHABLE"
    else
        warn "Direct -> launchpad.net: FAILED"
    fi

    if [[ -z "${PROXY_URL}" ]]; then
        warn "No proxy URL configured. Set one in menu option 9 or export ODIN_PROXY."
        return 0
    fi

    local p_http p_socks
    p_http="$(format_proxy_for_mode "http")"
    p_socks="$(format_proxy_for_mode "socks5h")"

    info "Testing HTTP proxy mode..."
    local ip_http=""
    ip_http="$(curl -fsS --proxy "${p_http}" --connect-timeout 6 --max-time 10 https://api.ipify.org 2>/dev/null || true)"
    if valid_ipv4 "${ip_http}"; then
        ok "HTTP proxy -> OK (egress IP: ${ip_http})"
    else
        warn "HTTP proxy -> FAILED"
    fi

    info "Testing SOCKS5h proxy mode..."
    local ip_socks=""
    ip_socks="$(curl -fsS --proxy "${p_socks}" --connect-timeout 6 --max-time 10 https://api.ipify.org 2>/dev/null || true)"
    if valid_ipv4 "${ip_socks}"; then
        ok "SOCKS5h proxy -> OK (egress IP: ${ip_socks})"
    else
        warn "SOCKS5h proxy -> FAILED"
    fi
}

# ------------------------------------------------------------------------------
# Dependency Installation
# ------------------------------------------------------------------------------
install_base_deps() {
    info "Checking base packages..."
    local -a pkgs=(iproute2 iptables ipvsadm curl ca-certificates python3 openssl ethtool tar gzip)
    local -a missing=()
    local p cmd
    for p in "${pkgs[@]}"; do
        case "${p}" in
            iproute2) cmd="ip" ;;
            ca-certificates) [[ -f /etc/ssl/certs/ca-certificates.crt ]] && continue || missing+=("${p}"); continue ;;
            *) cmd="${p}" ;;
        esac
        command -v "${cmd}" >/dev/null 2>&1 || missing+=("${p}")
    done

    if (( ${#missing[@]} == 0 )); then
        ok "All base dependencies are already installed."
        return 0
    fi

    info "Installing missing base packages: ${missing[*]}"
    smart_apt update || warn "apt-get update reported errors; attempting install anyway."
    smart_apt install -y "${missing[@]}" || {
        err "Failed to install base packages: ${missing[*]}"
        return 1
    }
    ok "Base dependencies installed."
}

install_wireguard() {
    if command -v wg >/dev/null 2>&1 && command -v wg-quick >/dev/null 2>&1; then
        ok "WireGuard tools already installed."
        return 0
    fi
    info "Installing WireGuard..."
    smart_apt update || true
    smart_apt install -y wireguard wireguard-tools || {
        err "Failed to install WireGuard."
        return 1
    }
    modprobe wireguard 2>/dev/null || true
    ok "WireGuard installed."
}

install_amneziawg() {
    if command -v awg >/dev/null 2>&1 && command -v awg-quick >/dev/null 2>&1; then
        ok "AmneziaWG tools already installed."
        return 0
    fi
    detect_os
    info "Installing AmneziaWG on ${OS_ID} ${OS_VERSION}..."
    if [[ "${OS_ID}" == "ubuntu" ]]; then
        smart_apt update || true
        smart_apt install -y software-properties-common linux-headers-"$(uname -r)" || true
        if ! smart_env_cmd add-apt-repository -y ppa:amnezia/ppa; then
            err "Failed to add ppa:amnezia/ppa. Check proxy fallback settings (menu 9)."
            return 1
        fi
        smart_apt update || true
        if ! smart_apt install -y amneziawg amneziawg-tools; then
            err "Failed to install amneziawg packages. Verify kernel headers or install amneziawg-go manually."
            return 1
        fi
    else
        warn "Automatic PPA installation is tailored for Ubuntu."
        smart_apt update || true
        if ! smart_apt install -y amneziawg amneziawg-tools 2>/dev/null; then
            err "AmneziaWG is not in default repositories for ${OS_ID}. Install amneziawg / amneziawg-tools manually, or select WireGuard/GUE mode."
            return 1
        fi
    fi
    modprobe amneziawg 2>/dev/null || true
    if command -v awg >/dev/null 2>&1; then
        ok "AmneziaWG installed."
        return 0
    fi
    err "awg binary still not found after installation."
    return 1
}

install_udp2raw() {
    if [[ -x "${UDP2RAW_BIN}" ]] || command -v udp2raw >/dev/null 2>&1; then
        ok "udp2raw already installed."
        return 0
    fi
    local arch bin_name
    arch="$(uname -m)"
    case "${arch}" in
        x86_64|amd64)  bin_name="udp2raw_amd64" ;;
        aarch64|arm64) bin_name="udp2raw_arm" ;;
        armv7l)        bin_name="udp2raw_arm" ;;
        *)
            err "Unsupported CPU architecture for prebuilt udp2raw: ${arch}"
            return 1
            ;;
    esac

    local tmpdir
    tmpdir="$(mktemp -d)"
    info "Downloading udp2raw latest release..."
    if ! smart_curl -fSL --connect-timeout 10 --max-time 60 \
        "https://github.com/wangyu-/udp2raw/releases/latest/download/udp2raw_binaries.tar.gz" \
        -o "${tmpdir}/udp2raw_binaries.tar.gz"; then
        rm -rf "${tmpdir}"
        err "Failed to download udp2raw binaries. Check connectivity or proxy fallback (menu 9)."
        return 1
    fi

    tar -xzf "${tmpdir}/udp2raw_binaries.tar.gz" -C "${tmpdir}" || {
        rm -rf "${tmpdir}"
        err "Failed to extract udp2raw archive."
        return 1
    }

    local found
    found="$(find "${tmpdir}" -maxdepth 2 -type f -name "${bin_name}" | head -n 1 || true)"
    if [[ -z "${found}" ]]; then
        found="$(find "${tmpdir}" -maxdepth 2 -type f -name "udp2raw_*" ! -name "*_hw_aes" ! -name "*.tar.gz" | head -n 1 || true)"
    fi
    if [[ -z "${found}" ]]; then
        rm -rf "${tmpdir}"
        err "Could not locate ${bin_name} inside udp2raw archive."
        return 1
    fi

    cp -f "${found}" "${UDP2RAW_BIN}"
    chmod 755 "${UDP2RAW_BIN}"
    rm -rf "${tmpdir}"
    ok "udp2raw installed to ${UDP2RAW_BIN}."
}

ensure_mode_deps() {
    install_base_deps || return 1
    case "${MODE}" in
        wireguard)   install_wireguard ;;
        amneziawg)   install_amneziawg ;;
        gue)         modprobe ip_vs ip_vs_rr fou ipip 2>/dev/null || warn "One or more kernel modules (ip_vs/fou/ipip) failed to load." ;;
        gue-udp2raw)
            modprobe ip_vs ip_vs_rr fou ipip 2>/dev/null || warn "One or more kernel modules (ip_vs/fou/ipip) failed to load."
            install_udp2raw
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Sysctl Backup, Profile Tuning & Restore
# ------------------------------------------------------------------------------
get_profile_values() {
    case "${PROFILE}" in
        ECO)
            SYS_RMEM_MAX="8388608"
            SYS_WMEM_MAX="8388608"
            SYS_TCP_RMEM="4096 87380 8388608"
            SYS_TCP_WMEM="4096 65536 8388608"
            SYS_BACKLOG="16384"
            SYS_SOMAXCONN="8192"
            SYS_CT_MAX="131072"
            ;;
        HYPER)
            SYS_RMEM_MAX="67108864"
            SYS_WMEM_MAX="67108864"
            SYS_TCP_RMEM="4096 262144 67108864"
            SYS_TCP_WMEM="4096 262144 67108864"
            SYS_BACKLOG="131072"
            SYS_SOMAXCONN="65535"
            SYS_CT_MAX="1048576"
            ;;
        TURBO|*)
            PROFILE="TURBO"
            SYS_RMEM_MAX="33554432"
            SYS_WMEM_MAX="33554432"
            SYS_TCP_RMEM="4096 131072 33554432"
            SYS_TCP_WMEM="4096 131072 33554432"
            SYS_BACKLOG="65536"
            SYS_SOMAXCONN="32768"
            SYS_CT_MAX="524288"
            ;;
    esac
}

backup_sysctl_once() {
    ensure_dirs
    [[ -f "${SYSCTL_BACKUP}" ]] && return 0
    local -a keys=(
        net.ipv4.ip_forward
        net.ipv4.conf.all.rp_filter
        net.ipv4.conf.default.rp_filter
        net.ipv4.conf.all.send_redirects
        net.ipv4.conf.default.send_redirects
        net.ipv4.conf.all.accept_redirects
        net.ipv4.conf.all.route_localnet
        net.ipv4.conf.all.arp_ignore
        net.ipv4.conf.all.arp_announce
        net.core.rmem_max
        net.core.wmem_max
        net.ipv4.tcp_rmem
        net.ipv4.tcp_wmem
        net.core.netdev_max_backlog
        net.core.somaxconn
        net.core.default_qdisc
        net.ipv4.tcp_congestion_control
        net.netfilter.nf_conntrack_max
    )
    [[ -n "${WAN_IF}" ]] && keys+=("net.ipv4.conf.${WAN_IF}.rp_filter")

    local k v
    : > "${SYSCTL_BACKUP}"
    for k in "${keys[@]}"; do
        v="$(sysctl -n "${k}" 2>/dev/null || true)"
        if [[ -n "${v}" ]]; then
            printf '%s=%s\n' "${k}" "${v}" >> "${SYSCTL_BACKUP}"
        fi
    done
    chmod 600 "${SYSCTL_BACKUP}"
    info "Original sysctl values backed up to ${SYSCTL_BACKUP}."
}

apply_sysctl() {
    [[ -n "${WAN_IF}" ]] || detect_wan
    backup_sysctl_once
    get_profile_values
    modprobe nf_conntrack 2>/dev/null || true

    {
        echo "# Generated by ${SCRIPT_NAME} v${SCRIPT_VERSION} (Profile: ${PROFILE})"
        echo "net.ipv4.ip_forward = 1"
        echo "net.ipv4.conf.all.rp_filter = 0"
        echo "net.ipv4.conf.default.rp_filter = 0"
        [[ -n "${WAN_IF}" ]] && echo "net.ipv4.conf.${WAN_IF}.rp_filter = 0"
        echo "net.ipv4.conf.all.send_redirects = 0"
        echo "net.ipv4.conf.default.send_redirects = 0"
        echo "net.ipv4.conf.all.accept_redirects = 0"
        echo "net.ipv4.conf.all.route_localnet = 1"
        echo "net.ipv4.conf.all.arp_ignore = 1"
        echo "net.ipv4.conf.all.arp_announce = 2"
        echo "net.core.rmem_max = ${SYS_RMEM_MAX}"
        echo "net.core.wmem_max = ${SYS_WMEM_MAX}"
        echo "net.ipv4.tcp_rmem = ${SYS_TCP_RMEM}"
        echo "net.ipv4.tcp_wmem = ${SYS_TCP_WMEM}"
        echo "net.core.netdev_max_backlog = ${SYS_BACKLOG}"
        echo "net.core.somaxconn = ${SYS_SOMAXCONN}"
        if [[ -r /proc/sys/net/netfilter/nf_conntrack_max ]]; then
            echo "net.netfilter.nf_conntrack_max = ${SYS_CT_MAX}"
        fi
        if grep -qw "bbr" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
            echo "net.core.default_qdisc = fq"
            echo "net.ipv4.tcp_congestion_control = bbr"
        fi
    } > "${SYSCTL_FILE}"

    sysctl -p "${SYSCTL_FILE}" >/dev/null 2>&1 || warn "Some sysctl keys could not be applied on this kernel."
    local tun_if
    tun_if="$(get_active_tun_if)"
    if [[ -n "${tun_if}" && -d "/proc/sys/net/ipv4/conf/${tun_if}" ]]; then
        sysctl -w "net.ipv4.conf.${tun_if}.rp_filter=0" >/dev/null 2>&1 || true
    fi
    ok "Sysctl tuning applied (Profile: ${PROFILE})."
}

restore_sysctl() {
    rm -f "${SYSCTL_FILE}"
    if [[ -f "${SYSCTL_BACKUP}" ]]; then
        local line k v
        while IFS='=' read -r k v; do
            [[ -n "${k}" ]] && sysctl -w "${k}=${v}" >/dev/null 2>&1 || true
        done < "${SYSCTL_BACKUP}"
        rm -f "${SYSCTL_BACKUP}"
        ok "Original sysctl values restored."
    fi
}

# ------------------------------------------------------------------------------
# Port Specification Iterator
# ------------------------------------------------------------------------------
# Calls callback "$1" with (proto, iptables_port_spec) for every expanded item
iterate_forward_rules() {
    local callback="$1"
    local cleaned="${FORWARD_PORTS//[[:space:]]/}"
    local item proto port_expr
    local -a items=()
    IFS=',' read -r -a items <<< "${cleaned}"
    for item in "${items[@]}"; do
        [[ -n "${item}" ]] || continue
        if [[ "${item}" == tcp:* ]]; then
            proto="tcp"
            port_expr="${item#tcp:}"
            port_expr="${port_expr//-/:}"
            "${callback}" "${proto}" "${port_expr}"
        elif [[ "${item}" == udp:* ]]; then
            proto="udp"
            port_expr="${item#udp:}"
            port_expr="${port_expr//-/:}"
            "${callback}" "${proto}" "${port_expr}"
        else
            port_expr="${item//-/:}"
            case "${FORWARD_PROTO}" in
                tcp)  "${callback}" "tcp" "${port_expr}" ;;
                udp)  "${callback}" "udp" "${port_expr}" ;;
                both)
                    "${callback}" "tcp" "${port_expr}"
                    "${callback}" "udp" "${port_expr}"
                    ;;
            esac
        fi
    done
}

# ------------------------------------------------------------------------------
# Firewall & Policy Routing Cleanup / Apply
# ------------------------------------------------------------------------------
cleanup_iptables_and_routes() {
    # Remove jumps from built-in chains
    while iptables -t mangle -D PREROUTING -j "${CHAIN_MANGLE_PRE}" 2>/dev/null; do :; done
    while iptables -t mangle -D OUTPUT -j "${CHAIN_MANGLE_OUT}" 2>/dev/null; do :; done
    while iptables -t nat -D PREROUTING -j "${CHAIN_NAT_PRE}" 2>/dev/null; do :; done
    while iptables -t nat -D OUTPUT -j "${CHAIN_NAT_OUT}" 2>/dev/null; do :; done

    # Flush and delete custom chains
    iptables -t mangle -F "${CHAIN_MANGLE_PRE}" 2>/dev/null || true
    iptables -t mangle -X "${CHAIN_MANGLE_PRE}" 2>/dev/null || true
    iptables -t mangle -F "${CHAIN_MANGLE_OUT}" 2>/dev/null || true
    iptables -t mangle -X "${CHAIN_MANGLE_OUT}" 2>/dev/null || true
    iptables -t nat -F "${CHAIN_NAT_PRE}" 2>/dev/null || true
    iptables -t nat -X "${CHAIN_NAT_PRE}" 2>/dev/null || true
    iptables -t nat -F "${CHAIN_NAT_OUT}" 2>/dev/null || true
    iptables -t nat -X "${CHAIN_NAT_OUT}" 2>/dev/null || true

    # Clean IPVS fwmark virtual service
    if command -v ipvsadm >/dev/null 2>&1; then
        ipvsadm -D -f "${FWMARK_IRAN}" 2>/dev/null || true
    fi

    # Clean policy routing rules and tables
    while ip rule del fwmark "${FWMARK_FOREIGN}" lookup "${TABLE_FOREIGN}" priority "${RULE_PRIO}" 2>/dev/null; do :; done
    while ip rule del fwmark "${FWMARK_IRAN}" lookup "${TABLE_IRAN}" priority "${RULE_PRIO}" 2>/dev/null; do :; done
    ip route flush table "${TABLE_FOREIGN}" 2>/dev/null || true
    ip route flush table "${TABLE_IRAN}" 2>/dev/null || true
}

ensure_custom_chains() {
    iptables -t mangle -N "${CHAIN_MANGLE_PRE}" 2>/dev/null || iptables -t mangle -F "${CHAIN_MANGLE_PRE}"
    iptables -t mangle -N "${CHAIN_MANGLE_OUT}" 2>/dev/null || iptables -t mangle -F "${CHAIN_MANGLE_OUT}"
    iptables -t nat -N "${CHAIN_NAT_PRE}" 2>/dev/null || iptables -t nat -F "${CHAIN_NAT_PRE}"
    iptables -t nat -N "${CHAIN_NAT_OUT}" 2>/dev/null || iptables -t nat -F "${CHAIN_NAT_OUT}"

    iptables -t mangle -C PREROUTING -j "${CHAIN_MANGLE_PRE}" 2>/dev/null || \
        iptables -t mangle -I PREROUTING 1 -j "${CHAIN_MANGLE_PRE}"
    iptables -t mangle -C OUTPUT -j "${CHAIN_MANGLE_OUT}" 2>/dev/null || \
        iptables -t mangle -I OUTPUT 1 -j "${CHAIN_MANGLE_OUT}"
    iptables -t nat -C PREROUTING -j "${CHAIN_NAT_PRE}" 2>/dev/null || \
        iptables -t nat -I PREROUTING 1 -j "${CHAIN_NAT_PRE}"
    iptables -t nat -C OUTPUT -j "${CHAIN_NAT_OUT}" 2>/dev/null || \
        iptables -t nat -I OUTPUT 1 -j "${CHAIN_NAT_OUT}"
}

add_iran_mark_rule() {
    local proto="$1" port_expr="$2"
    iptables -t mangle -A "${CHAIN_MANGLE_PRE}" \
        -i "${WAN_IF}" -d "${IRAN_IP}" -p "${proto}" --dport "${port_expr}" \
        -j MARK --set-mark "${FWMARK_IRAN}"
}

add_foreign_dnat_rule() {
    local proto="$1" port_expr="$2"
    local tun_if
    tun_if="$(get_active_tun_if)"
    iptables -t nat -A "${CHAIN_NAT_PRE}" \
        -i "${tun_if}" -d "${IRAN_IP}" -p "${proto}" --dport "${port_expr}" \
        -j DNAT --to-destination "${FOREIGN_IP}"
}

# ------------------------------------------------------------------------------
# Tunnel Teardown & Startup Helpers
# ------------------------------------------------------------------------------
teardown_tunnels() {
    if command -v awg-quick >/dev/null 2>&1 && ip link show "${IF_AWG}" >/dev/null 2>&1; then
        awg-quick down "${AWG_CONF_DIR}/${IF_AWG}.conf" >/dev/null 2>&1 || ip link del "${IF_AWG}" 2>/dev/null || true
    fi
    if command -v wg-quick >/dev/null 2>&1 && ip link show "${IF_WG}" >/dev/null 2>&1; then
        wg-quick down "${WG_CONF_DIR}/${IF_WG}.conf" >/dev/null 2>&1 || ip link del "${IF_WG}" 2>/dev/null || true
    fi
    if command -v ip >/dev/null 2>&1; then
        ip fou del port "${TUN_PORT:-${DEFAULT_GUE_PORT}}" 2>/dev/null || true
    fi
    if systemctl list-unit-files 2>/dev/null | grep -q "^${UDP2RAW_UNIT}"; then
        systemctl stop "${UDP2RAW_UNIT}" 2>/dev/null || true
    fi
}

write_wg_or_awg_conf() {
    local is_awg="$1"
    local conf_dir conf_file mtu
    mtu="${TUN_MTU:-$(get_default_mtu)}"
    if [[ "${is_awg}" == "1" ]]; then
        conf_dir="${AWG_CONF_DIR}"
        conf_file="${conf_dir}/${IF_AWG}.conf"
    else
        conf_dir="${WG_CONF_DIR}"
        conf_file="${conf_dir}/${IF_WG}.conf"
    fi
    mkdir -p "${conf_dir}"
    chmod 700 "${conf_dir}"

    if [[ "${ROLE}" == "foreign" ]]; then
        cat > "${conf_file}" <<EOF
[Interface]
PrivateKey = ${FOREIGN_WG_PRIVKEY}
Address = ${TUN_FOREIGN_IP}/${TUN_CIDR}
ListenPort = ${TUN_PORT}
MTU = ${mtu}
Table = off
EOF
        if [[ "${is_awg}" == "1" ]]; then
            cat >> "${conf_file}" <<EOF
Jc = ${AWG_JC}
Jmin = ${AWG_JMIN}
Jmax = ${AWG_JMAX}
S1 = ${AWG_S1}
S2 = ${AWG_S2}
H1 = ${AWG_H1}
H2 = ${AWG_H2}
H3 = ${AWG_H3}
H4 = ${AWG_H4}
EOF
        fi
        cat >> "${conf_file}" <<EOF

[Peer]
PublicKey = ${IRAN_WG_PUBKEY}
PresharedKey = ${WG_PSK}
AllowedIPs = 0.0.0.0/0
EOF
    else
        cat > "${conf_file}" <<EOF
[Interface]
PrivateKey = ${IRAN_WG_PRIVKEY}
Address = ${TUN_IRAN_IP}/${TUN_CIDR}
MTU = ${mtu}
Table = off
EOF
        if [[ "${is_awg}" == "1" ]]; then
            cat >> "${conf_file}" <<EOF
Jc = ${AWG_JC}
Jmin = ${AWG_JMIN}
Jmax = ${AWG_JMAX}
S1 = ${AWG_S1}
S2 = ${AWG_S2}
H1 = ${AWG_H1}
H2 = ${AWG_H2}
H3 = ${AWG_H3}
H4 = ${AWG_H4}
EOF
        fi
        cat >> "${conf_file}" <<EOF

[Peer]
PublicKey = ${FOREIGN_WG_PUBKEY}
PresharedKey = ${WG_PSK}
Endpoint = ${FOREIGN_IP}:${TUN_PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
    fi
    chmod 600 "${conf_file}"
}

write_udp2raw_unit() {
    local exec_cmd=""
    if [[ "${ROLE}" == "foreign" ]]; then
        exec_cmd="${UDP2RAW_BIN} -s -l 0.0.0.0:${UDP2RAW_PORT} -r 127.0.0.1:${TUN_PORT} -k '${U2R_KEY}' --raw-mode faketcp --cipher-mode aes128cbc --auth-mode hmac_sha1 -a"
    else
        exec_cmd="${UDP2RAW_BIN} -c -l 127.0.0.1:${LOCAL_GUE_PORT} -r ${FOREIGN_IP}:${UDP2RAW_PORT} -k '${U2R_KEY}' --raw-mode faketcp --cipher-mode aes128cbc --auth-mode hmac_sha1 -a"
    fi

    cat > "${UNIT_DIR}/${UDP2RAW_UNIT}" <<EOF
[Unit]
Description=Odin Tunnel udp2raw FakeTCP wrapper
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${exec_cmd}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${UDP2RAW_UNIT}" >/dev/null 2>&1 || true
}

write_systemd_unit() {
    self_install
    cat > "${UNIT_DIR}/${SYSTEMD_UNIT}" <<EOF
[Unit]
Description=Odin Tunnel L3 Asymmetric DSR Manager
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${INSTALL_BIN} --apply
ExecStop=${INSTALL_BIN} --stop

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${SYSTEMD_UNIT}" >/dev/null 2>&1 || true
}

apply_tunnel() {
    load_config
    if [[ -z "${ROLE}" || -z "${IRAN_IP}" || -z "${FOREIGN_IP}" ]]; then
        err "Incomplete configuration. Run setup first (menu 1 or 2)."
        return 1
    fi
    [[ -n "${WAN_IF}" ]] || detect_wan
    if [[ -z "${WAN_IF}" ]]; then
        err "Could not detect default WAN interface."
        return 1
    fi
    TUN_PORT="${TUN_PORT:-$(get_default_tun_port)}"
    TUN_MTU="${TUN_MTU:-$(get_default_mtu)}"

    teardown_tunnels
    cleanup_iptables_and_routes
    apply_sysctl
    ensure_custom_chains

    case "${MODE}" in
        wireguard)
            modprobe wireguard 2>/dev/null || true
            write_wg_or_awg_conf "0"
            wg-quick up "${WG_CONF_DIR}/${IF_WG}.conf" || { err "wg-quick up failed."; return 1; }
            sysctl -w "net.ipv4.conf.${IF_WG}.rp_filter=0" >/dev/null 2>&1 || true
            ;;
        amneziawg)
            modprobe amneziawg 2>/dev/null || true
            write_wg_or_awg_conf "1"
            awg-quick up "${AWG_CONF_DIR}/${IF_AWG}.conf" || { err "awg-quick up failed."; return 1; }
            sysctl -w "net.ipv4.conf.${IF_AWG}.rp_filter=0" >/dev/null 2>&1 || true
            ;;
        gue)
            modprobe ip_vs ip_vs_rr fou ipip 2>/dev/null || true
            if [[ "${ROLE}" == "foreign" ]]; then
                ip link set "${IF_GUE}" up || true
                sysctl -w "net.ipv4.conf.${IF_GUE}.rp_filter=0" >/dev/null 2>&1 || true
                ip fou add port "${TUN_PORT}" gue || { err "ip fou add failed (is fou module available?)."; return 1; }
            else
                ipvsadm -A -f "${FWMARK_IRAN}" -s rr || { err "ipvsadm failed to add fwmark service."; return 1; }
                ipvsadm -a -f "${FWMARK_IRAN}" -r "${FOREIGN_IP}" -i --tun-type gue --tun-port "${TUN_PORT}" || {
                    err "ipvsadm failed to add GUE realserver."
                    return 1
                }
            fi
            ;;
        gue-udp2raw)
            modprobe ip_vs ip_vs_rr fou ipip 2>/dev/null || true
            write_udp2raw_unit
            systemctl restart "${UDP2RAW_UNIT}" || { err "Failed to start ${UDP2RAW_UNIT}."; return 1; }
            if [[ "${ROLE}" == "foreign" ]]; then
                ip link set "${IF_GUE}" up || true
                sysctl -w "net.ipv4.conf.${IF_GUE}.rp_filter=0" >/dev/null 2>&1 || true
                ip fou add port "${TUN_PORT}" gue || { err "ip fou add failed."; return 1; }
            else
                ipvsadm -A -f "${FWMARK_IRAN}" -s rr || { err "ipvsadm failed."; return 1; }
                ipvsadm -a -f "${FWMARK_IRAN}" -r "${FOREIGN_IP}" -i --tun-type gue --tun-port "${TUN_PORT}" || {
                    err "ipvsadm GUE rule failed."
                    return 1
                }
                # Redirect outer GUE UDP frames into local udp2raw client endpoint
                iptables -t nat -A "${CHAIN_NAT_OUT}" -p udp -d "${FOREIGN_IP}" --dport "${TUN_PORT}" \
                    -j DNAT --to-destination "127.0.0.1:${LOCAL_GUE_PORT}"
            fi
            ;;
        *)
            err "Unknown tunnel mode: ${MODE}"
            return 1
            ;;
    esac

    if [[ "${ROLE}" == "iran" ]]; then
        iterate_forward_rules add_iran_mark_rule
        if [[ "${MODE}" == "wireguard" || "${MODE}" == "amneziawg" ]]; then
            local tun_if
            tun_if="$(get_active_tun_if)"
            ip rule add fwmark "${FWMARK_IRAN}" lookup "${TABLE_IRAN}" priority "${RULE_PRIO}"
            ip route replace default dev "${tun_if}" table "${TABLE_IRAN}"
        fi
    else
        # Foreign DSR delivery via DNAT to local address + CONNMARK bypass out WAN_IF
        local tun_if
        tun_if="$(get_active_tun_if)"
        iterate_forward_rules add_foreign_dnat_rule
        iptables -t mangle -A "${CHAIN_MANGLE_PRE}" \
            -i "${tun_if}" -d "${IRAN_IP}" -j CONNMARK --set-mark "${FWMARK_FOREIGN}"
        iptables -t mangle -A "${CHAIN_MANGLE_OUT}" \
            -m connmark --mark "${FWMARK_FOREIGN}" -j CONNMARK --restore-mark
        ip rule add fwmark "${FWMARK_FOREIGN}" lookup "${TABLE_FOREIGN}" priority "${RULE_PRIO}"
        if [[ -n "${WAN_GW}" ]]; then
            ip route replace default via "${WAN_GW}" dev "${WAN_IF}" table "${TABLE_FOREIGN}"
        else
            ip route replace default dev "${WAN_IF}" table "${TABLE_FOREIGN}"
        fi
    fi

    ok "Odin Tunnel applied (Role: ${ROLE} | Mode: ${MODE} | Profile: ${PROFILE} | Ports: ${FORWARD_PORTS} [${FORWARD_PROTO}])."
}

stop_tunnel() {
    load_config
    teardown_tunnels
    cleanup_iptables_and_routes
    ok "Odin Tunnel stopped and rules removed."
}

# ------------------------------------------------------------------------------
# ODIN1 Setup Token & ODINT1 Test Token (Strict JSON + Base64, no eval)
# ------------------------------------------------------------------------------
generate_setup_token() {
    python3 - <<'PY' \
        "${MODE}" "${PROFILE}" "${IRAN_IP}" "${FOREIGN_IP}" "${TUN_PORT}" \
        "${UDP2RAW_PORT}" "${LOCAL_GUE_PORT}" "${FORWARD_PORTS}" "${FORWARD_PROTO}" \
        "${TUN_IRAN_IP}" "${TUN_FOREIGN_IP}" "${TUN_CIDR}" "${TUN_MTU}" \
        "${FOREIGN_WG_PUBKEY}" "${IRAN_WG_PRIVKEY}" "${WG_PSK}" "${U2R_KEY}" \
        "${AWG_JC}" "${AWG_JMIN}" "${AWG_JMAX}" "${AWG_S1}" "${AWG_S2}" \
        "${AWG_H1}" "${AWG_H2}" "${AWG_H3}" "${AWG_H4}" "${SCRIPT_VERSION}"
import base64, json, sys
a = sys.argv[1:]
payload = {
    "v": a[26],
    "mode": a[0],
    "profile": a[1],
    "iran_ip": a[2],
    "foreign_ip": a[3],
    "tun_port": a[4],
    "u2r_port": a[5],
    "local_gue_port": a[6],
    "ports": a[7],
    "proto": a[8],
    "tun_iran_ip": a[9],
    "tun_foreign_ip": a[10],
    "tun_cidr": a[11],
    "mtu": a[12],
    "f_pub": a[13],
    "i_priv": a[14],
    "psk": a[15],
    "u2r_key": a[16],
    "jc": a[17], "jmin": a[18], "jmax": a[19],
    "s1": a[20], "s2": a[21],
    "h1": a[22], "h2": a[23], "h3": a[24], "h4": a[25],
}
raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
print("ODIN1:" + base64.b64encode(raw).decode("ascii"))
PY
}

decode_setup_token() {
    local token="$1"
    token="${token//[[:space:]]/}"
    if [[ "${token}" != ODIN1:* ]]; then
        err "Invalid token prefix. Expected ODIN1:..."
        return 1
    fi
    local b64="${token#ODIN1:}"
    local parsed
    parsed="$(python3 -c '
import base64, json, sys
raw = base64.b64decode(sys.argv[1], validate=True).decode("utf-8")
d = json.loads(raw)
fields = [
    "mode","profile","iran_ip","foreign_ip","tun_port","u2r_port","local_gue_port",
    "ports","proto","tun_iran_ip","tun_foreign_ip","tun_cidr","mtu",
    "f_pub","i_priv","psk","u2r_key","jc","jmin","jmax","s1","s2","h1","h2","h3","h4"
]
for f in fields:
    v = str(d.get(f, "")).replace("\n","").replace("\r","")
    print(f"{f}={v}")
' "${b64}" 2>/dev/null)" || {
        err "Failed to decode ODIN1 token."
        return 1
    }

    local key val
    while IFS='=' read -r key val; do
        case "${key}" in
            mode)
                [[ "${val}" =~ ^(gue|gue-udp2raw|wireguard|amneziawg)$ ]] || { err "Invalid mode in token."; return 1; }
                MODE="${val}" ;;
            profile)
                [[ "${val}" =~ ^(ECO|TURBO|HYPER)$ ]] || { err "Invalid profile in token."; return 1; }
                PROFILE="${val}" ;;
            iran_ip)
                [[ -z "${val}" ]] || valid_ipv4 "${val}" || { err "Invalid iran_ip in token."; return 1; }
                IRAN_IP="${val}" ;;
            foreign_ip)
                valid_ipv4 "${val}" || { err "Invalid foreign_ip in token."; return 1; }
                FOREIGN_IP="${val}" ;;
            tun_port)
                valid_port "${val}" || { err "Invalid tun_port in token."; return 1; }
                TUN_PORT="${val}" ;;
            u2r_port)
                [[ -z "${val}" ]] || valid_port "${val}" || { err "Invalid u2r_port in token."; return 1; }
                UDP2RAW_PORT="${val:-${DEFAULT_UDP2RAW_PORT}}" ;;
            local_gue_port)
                [[ -z "${val}" ]] || valid_port "${val}" || { err "Invalid local_gue_port in token."; return 1; }
                LOCAL_GUE_PORT="${val:-${DEFAULT_LOCAL_GUE_PORT}}" ;;
            ports)
                valid_port_spec "${val}" || { err "Invalid ports in token."; return 1; }
                FORWARD_PORTS="${val}" ;;
            proto)
                [[ "${val}" =~ ^(tcp|udp|both)$ ]] || { err "Invalid proto in token."; return 1; }
                FORWARD_PROTO="${val}" ;;
            tun_iran_ip)
                [[ -z "${val}" ]] || valid_ipv4 "${val}" || { err "Invalid tun_iran_ip in token."; return 1; }
                TUN_IRAN_IP="${val:-${DEFAULT_TUN_IRAN_IP}}" ;;
            tun_foreign_ip)
                [[ -z "${val}" ]] || valid_ipv4 "${val}" || { err "Invalid tun_foreign_ip in token."; return 1; }
                TUN_FOREIGN_IP="${val:-${DEFAULT_TUN_FOREIGN_IP}}" ;;
            tun_cidr)
                [[ "${val}" =~ ^(24|25|26|27|28|29|30)$ ]] && TUN_CIDR="${val}" || TUN_CIDR="${DEFAULT_TUN_CIDR}" ;;
            mtu)
                [[ "${val}" =~ ^[0-9]{3,4}$ ]] && TUN_MTU="${val}" || TUN_MTU="$(get_default_mtu)" ;;
            f_pub)   FOREIGN_WG_PUBKEY="${val}" ;;
            i_priv)  IRAN_WG_PRIVKEY="${val}" ;;
            psk)     WG_PSK="${val}" ;;
            u2r_key) U2R_KEY="${val}" ;;
            jc)      [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_JC="${val}" ;;
            jmin)    [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_JMIN="${val}" ;;
            jmax)    [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_JMAX="${val}" ;;
            s1)      [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_S1="${val}" ;;
            s2)      [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_S2="${val}" ;;
            h1)      [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_H1="${val}" ;;
            h2)      [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_H2="${val}" ;;
            h3)      [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_H3="${val}" ;;
            h4)      [[ -z "${val}" || "${val}" =~ ^[0-9]+$ ]] && AWG_H4="${val}" ;;
        esac
    done <<< "${parsed}"

    if [[ "${MODE}" == "wireguard" || "${MODE}" == "amneziawg" ]]; then
        valid_b64_key "${FOREIGN_WG_PUBKEY}" && valid_b64_key "${IRAN_WG_PRIVKEY}" && valid_b64_key "${WG_PSK}" || {
            err "Missing or malformed WG/AWG keys inside token."
            return 1
        }
    fi
    return 0
}

generate_test_token() {
    local test_port="$1"
    local nonce
    nonce="$(rand_hex 12)"
    python3 -c '
import base64, json, sys, time
payload = {
    "v": sys.argv[1],
    "iran_ip": sys.argv[2],
    "foreign_ip": sys.argv[3],
    "test_port": int(sys.argv[4]),
    "proto": sys.argv[5],
    "nonce": sys.argv[6],
    "ts": int(time.time()),
}
print("ODINT1:" + base64.b64encode(json.dumps(payload, separators=(",",":")).encode()).decode())
' "${SCRIPT_VERSION}" "${IRAN_IP}" "${FOREIGN_IP}" "${test_port}" "${FORWARD_PROTO}" "${nonce}"
}

decode_test_token() {
    local token="$1"
    token="${token//[[:space:]]/}"
    [[ "${token}" == ODINT1:* ]] || { err "Expected ODINT1:... token."; return 1; }
    local b64="${token#ODINT1:}"
    python3 -c '
import base64, json, sys
d = json.loads(base64.b64decode(sys.argv[1], validate=True).decode("utf-8"))
for k in ("iran_ip","foreign_ip","test_port","proto","nonce","ts"):
    v = str(d.get(k, "")).replace("\n", "").replace("\r", "").strip()
    print(k + "=" + v)
' "${b64}" 2>/dev/null || { err "Invalid ODINT1 token."; return 1; }
}

# ------------------------------------------------------------------------------
# Keypair Generation for WireGuard / AmneziaWG
# ------------------------------------------------------------------------------
generate_crypto_material() {
    local tool=""
    case "${MODE}" in
        wireguard) tool="wg" ;;
        amneziawg) tool="awg" ;;
        gue-udp2raw)
            [[ -n "${U2R_KEY}" ]] || U2R_KEY="$(rand_hex 16)"
            return 0
            ;;
        *) return 0 ;;
    esac

    FOREIGN_WG_PRIVKEY="$("${tool}" genkey)"
    FOREIGN_WG_PUBKEY="$(printf '%s' "${FOREIGN_WG_PRIVKEY}" | "${tool}" pubkey)"
    IRAN_WG_PRIVKEY="$("${tool}" genkey)"
    IRAN_WG_PUBKEY="$(printf '%s' "${IRAN_WG_PRIVKEY}" | "${tool}" pubkey)"
    WG_PSK="$("${tool}" genpsk)"
    if [[ "${MODE}" == "amneziawg" ]]; then
        generate_awg_params
    fi
}

# ------------------------------------------------------------------------------
# Interactive Selection Prompts
# ------------------------------------------------------------------------------
prompt_mode() {
    echo ""
    echo "Select Tunnel Mode:"
    echo "  1) Standard GUE        (IPVS-TUN UDP GUE, port ${DEFAULT_GUE_PORT})"
    echo "  2) Advanced GUE        (IPVS-TUN GUE + udp2raw FakeTCP)"
    echo "  3) WireGuard DSR       (${IF_WG}, port ${DEFAULT_WG_PORT})"
    echo "  4) AmneziaWG DSR       (${IF_AWG}, obfuscated, port ${DEFAULT_AWG_PORT})"
    local ch=""
    read -r -p "Choice [1-4] (default 4): " ch || true
    case "${ch:-4}" in
        1) MODE="gue" ;;
        2) MODE="gue-udp2raw" ;;
        3) MODE="wireguard" ;;
        4) MODE="amneziawg" ;;
        *) warn "Invalid selection; defaulting to amneziawg."; MODE="amneziawg" ;;
    esac
}

prompt_profile() {
    echo ""
    echo "Select Concurrency / Tuning Profile:"
    echo "  1) ECO   (low RAM VPS, 128k conntrack)"
    echo "  2) TURBO (balanced production, 512k conntrack)"
    echo "  3) HYPER (high PPS / large RAM, 1M conntrack)"
    local ch=""
    read -r -p "Choice [1-3] (default 2): " ch || true
    case "${ch:-2}" in
        1) PROFILE="ECO" ;;
        2) PROFILE="TURBO" ;;
        3) PROFILE="HYPER" ;;
        *) PROFILE="TURBO" ;;
    esac
}

prompt_ports_and_proto() {
    local p_in="" pr_in=""
    echo ""
    read -r -p "Forwarded ports (e.g. 443,8443,45454 or 20000-20010) [${FORWARD_PORTS}]: " p_in || true
    p_in="${p_in:-${FORWARD_PORTS}}"
    while ! valid_port_spec "${p_in}"; do
        warn "Invalid port specification."
        read -r -p "Forwarded ports: " p_in || true
    done
    FORWARD_PORTS="${p_in//[[:space:]]/}"

    read -r -p "Protocol (tcp / udp / both) [${FORWARD_PROTO}]: " pr_in || true
    pr_in="${pr_in:-${FORWARD_PROTO}}"
    case "${pr_in,,}" in
        tcp|udp|both) FORWARD_PROTO="${pr_in,,}" ;;
        *) warn "Defaulting protocol to tcp."; FORWARD_PROTO="tcp" ;;
    esac
}

# ------------------------------------------------------------------------------
# Menu Workflows
# ------------------------------------------------------------------------------
setup_foreign() {
    echo ""
    printf '%s=== Setup Foreign Server (Exit Node) ===%s\n' "${C_BLD}" "${C_RST}"
    ROLE="foreign"
    detect_wan
    local detected_ip
    detected_ip="$(detect_public_ip)"

    read -r -p "Foreign public IPv4 [${detected_ip}]: " FOREIGN_IP || true
    FOREIGN_IP="${FOREIGN_IP:-${detected_ip}}"
    valid_ipv4 "${FOREIGN_IP}" || { err "Invalid Foreign IPv4."; return 1; }

    read -r -p "Iran relay public IPv4: " IRAN_IP || true
    valid_ipv4 "${IRAN_IP}" || { err "Invalid Iran IPv4."; return 1; }

    prompt_mode
    prompt_profile
    prompt_ports_and_proto

    local def_port tp=""
    def_port="$(get_default_tun_port)"
    read -r -p "Outer tunnel UDP port [${def_port}]: " tp || true
    TUN_PORT="${tp:-${def_port}}"
    valid_port "${TUN_PORT}" || { err "Invalid tunnel port."; return 1; }

    if [[ "${MODE}" == "gue-udp2raw" ]]; then
        local u_in=""
        read -r -p "udp2raw FakeTCP outer port [${DEFAULT_UDP2RAW_PORT}]: " u_in || true
        UDP2RAW_PORT="${u_in:-${DEFAULT_UDP2RAW_PORT}}"
        valid_port "${UDP2RAW_PORT}" || { err "Invalid udp2raw port."; return 1; }
    fi

    TUN_MTU="$(get_default_mtu)"
    ensure_mode_deps || return 1
    generate_crypto_material || return 1
    save_config
    apply_tunnel || return 1
    write_systemd_unit

    echo ""
    printf '%s=== One-Token Setup (Copy & Paste on Iran Server) ===%s\n' "${C_GRN}" "${C_RST}"
    generate_setup_token
    echo ""
    warn "Keep this token secret: it contains the tunnel keys and PSK."
}

setup_iran() {
    echo ""
    printf '%s=== Setup Iran Server (Relay Node) ===%s\n' "${C_BLD}" "${C_RST}"
    ROLE="iran"
    detect_wan

    echo "  1) Automated setup via ODIN1 token (recommended)"
    echo "  2) Manual configuration"
    local ch=""
    read -r -p "Choice [1-2] (default 1): " ch || true

    if [[ "${ch:-1}" == "1" ]]; then
        local tok=""
        read -r -p "Paste ODIN1:... token: " tok || true
        decode_setup_token "${tok}" || return 1
        local detected_ip
        detected_ip="$(detect_public_ip)"
        local ip_prompt="${IRAN_IP:-${detected_ip}}" in_ip=""
        read -r -p "Confirm Iran public IPv4 [${ip_prompt}]: " in_ip || true
        IRAN_IP="${in_ip:-${ip_prompt}}"
        valid_ipv4 "${IRAN_IP}" || { err "Invalid Iran IPv4."; return 1; }
    else
        local detected_ip
        detected_ip="$(detect_public_ip)"
        read -r -p "Iran public IPv4 [${detected_ip}]: " IRAN_IP || true
        IRAN_IP="${IRAN_IP:-${detected_ip}}"
        valid_ipv4 "${IRAN_IP}" || { err "Invalid Iran IPv4."; return 1; }

        read -r -p "Foreign exit public IPv4: " FOREIGN_IP || true
        valid_ipv4 "${FOREIGN_IP}" || { err "Invalid Foreign IPv4."; return 1; }

        prompt_mode
        prompt_profile
        prompt_ports_and_proto

        local def_port tp=""
        def_port="$(get_default_tun_port)"
        read -r -p "Outer tunnel UDP port [${def_port}]: " tp || true
        TUN_PORT="${tp:-${def_port}}"
        valid_port "${TUN_PORT}" || { err "Invalid tunnel port."; return 1; }
        TUN_MTU="$(get_default_mtu)"

        if [[ "${MODE}" == "wireguard" || "${MODE}" == "amneziawg" ]]; then
            read -r -p "Foreign Public Key: " FOREIGN_WG_PUBKEY || true
            read -r -p "Iran Private Key: " IRAN_WG_PRIVKEY || true
            read -r -p "Preshared Key: " WG_PSK || true
            if [[ "${MODE}" == "amneziawg" ]]; then
                read -r -p "Jc: " AWG_JC || true
                read -r -p "Jmin: " AWG_JMIN || true
                read -r -p "Jmax: " AWG_JMAX || true
                read -r -p "S1: " AWG_S1 || true
                read -r -p "S2: " AWG_S2 || true
                read -r -p "H1: " AWG_H1 || true
                read -r -p "H2: " AWG_H2 || true
                read -r -p "H3: " AWG_H3 || true
                read -r -p "H4: " AWG_H4 || true
            fi
        elif [[ "${MODE}" == "gue-udp2raw" ]]; then
            read -r -p "udp2raw outer port [${DEFAULT_UDP2RAW_PORT}]: " UDP2RAW_PORT || true
            UDP2RAW_PORT="${UDP2RAW_PORT:-${DEFAULT_UDP2RAW_PORT}}"
            read -r -p "udp2raw PSK: " U2R_KEY || true
        fi
    fi

    ensure_mode_deps || return 1
    save_config
    apply_tunnel || return 1
    write_systemd_unit
    ok "Iran relay node configured and started."
}

menu_show_token() {
    load_config
    if [[ "${ROLE}" != "foreign" ]]; then
        warn "ODIN1 setup tokens are generated from the Foreign server configuration."
        if [[ -n "${FOREIGN_IP}" && -n "${IRAN_IP}" ]]; then
            echo "Current config summary: Role=${ROLE}, Mode=${MODE}, Foreign=${FOREIGN_IP}:${TUN_PORT}, Iran=${IRAN_IP}"
        fi
        return 0
    fi
    echo ""
    echo "  1) Show current ODIN1 setup token"
    echo "  2) Regenerate keys/obfuscation params & print new token"
    local ch=""
    read -r -p "Choice [1-2] (default 1): " ch || true
    if [[ "${ch:-1}" == "2" ]]; then
        generate_crypto_material || return 1
        save_config
        apply_tunnel || return 1
    fi
    echo ""
    generate_setup_token
    echo ""
}

menu_manage_ports() {
    load_config
    if [[ -z "${ROLE}" ]]; then
        warn "Run server setup first."
        return 0
    fi
    echo ""
    echo "Current ports: ${FORWARD_PORTS} (protocol: ${FORWARD_PROTO})"
    echo "  1) Replace forwarded ports & protocol"
    echo "  2) Append a port/range"
    local ch=""
    read -r -p "Choice [1-2]: " ch || true
    case "${ch}" in
        1)
            prompt_ports_and_proto
            ;;
        2)
            local addp=""
            read -r -p "Port or range to add (e.g. 8080 or tcp:2083): " addp || true
            valid_port_spec "${addp}" || { err "Invalid port spec."; return 1; }
            FORWARD_PORTS="${FORWARD_PORTS},${addp//[[:space:]]/}"
            ;;
        *) return 0 ;;
    esac
    save_config
    apply_tunnel
    warn "Remember to update the matching port list on the peer server as well."
}

menu_switch_mode_profile() {
    load_config
    if [[ -z "${ROLE}" ]]; then
        warn "Run server setup first."
        return 0
    fi
    echo ""
    echo "Current: Mode=${MODE} | Profile=${PROFILE} | Port=${TUN_PORT}"
    echo "  1) Switch Profile only (ECO / TURBO / HYPER)"
    echo "  2) Switch Tunnel Mode (requires re-sharing ODIN1 token if Foreign)"
    local ch=""
    read -r -p "Choice [1-2]: " ch || true
    case "${ch}" in
        1)
            prompt_profile
            save_config
            apply_tunnel
            ;;
        2)
            prompt_mode
            prompt_profile
            TUN_PORT="$(get_default_tun_port)"
            TUN_MTU="$(get_default_mtu)"
            ensure_mode_deps || return 1
            if [[ "${ROLE}" == "foreign" ]]; then
                generate_crypto_material || return 1
            fi
            save_config
            apply_tunnel || return 1
            if [[ "${ROLE}" == "foreign" ]]; then
                echo ""
                echo "New ODIN1 token for Iran server:"
                generate_setup_token
            fi
            ;;
    esac
}

menu_service_control() {
    echo ""
    echo "  1) Start / Re-apply tunnel"
    echo "  2) Stop tunnel"
    echo "  3) Restart tunnel"
    echo "  4) Enable at boot (systemd)"
    echo "  5) View recent logs"
    local ch=""
    read -r -p "Choice [1-5]: " ch || true
    case "${ch}" in
        1) systemctl start "${SYSTEMD_UNIT}" 2>/dev/null || apply_tunnel ;;
        2) systemctl stop "${SYSTEMD_UNIT}" 2>/dev/null || stop_tunnel ;;
        3) systemctl restart "${SYSTEMD_UNIT}" 2>/dev/null || { stop_tunnel; apply_tunnel; } ;;
        4) write_systemd_unit; ok "Enabled ${SYSTEMD_UNIT} at boot." ;;
        5)
            echo "--- ${LOG_FILE} (last 30 lines) ---"
            tail -n 30 "${LOG_FILE}" 2>/dev/null || echo "(no log file yet)"
            echo "--- systemd journal ---"
            journalctl -u "${SYSTEMD_UNIT}" -u "${UDP2RAW_UNIT}" -n 25 --no-pager 2>/dev/null || true
            ;;
    esac
}

show_status() {
    load_config
    echo ""
    printf '%s=== Odin Tunnel v%s Status ===%s\n' "${C_BLD}" "${SCRIPT_VERSION}" "${C_RST}"
    echo "  Role          : ${ROLE:-not configured}"
    echo "  Mode          : ${MODE}"
    echo "  Profile       : ${PROFILE}"
    echo "  Iran IP       : ${IRAN_IP:-unset}"
    echo "  Foreign IP    : ${FOREIGN_IP:-unset}"
    echo "  Tunnel Port   : ${TUN_PORT:-unset}"
    echo "  Forward Ports : ${FORWARD_PORTS} (${FORWARD_PROTO})"
    echo "  WAN IF / GW   : ${WAN_IF:-?} / ${WAN_GW:-direct}"
    echo "  Proxy Mode    : ${PROXY_MODE} (configured: $([[ -n "${PROXY_URL}" ]] && echo "yes" || echo "no"))"
    echo "  Systemd Unit  : $(systemctl is-active "${SYSTEMD_UNIT}" 2>/dev/null || echo "inactive")"

    local tun_if
    tun_if="$(get_active_tun_if)"
    echo ""
    echo "--- Tunnel Interface & Handshake ---"
    case "${MODE}" in
        wireguard)   wg show "${IF_WG}" 2>/dev/null || echo "${IF_WG} not active" ;;
        amneziawg)   awg show "${IF_AWG}" 2>/dev/null || echo "${IF_AWG} not active" ;;
        gue|gue-udp2raw)
            ip fou show 2>/dev/null || true
            ipvsadm -ln --stats 2>/dev/null || true
            [[ "${MODE}" == "gue-udp2raw" ]] && echo "udp2raw unit: $(systemctl is-active "${UDP2RAW_UNIT}" 2>/dev/null || echo "inactive")"
            ;;
    esac

    echo ""
    echo "--- Policy Routing ---"
    ip rule show | grep -E "${FWMARK_FOREIGN}|${FWMARK_IRAN}" || echo "(no odin ip rules)"
    ip route show table "${TABLE_FOREIGN}" 2>/dev/null | sed 's/^/  table 200: /' || true
    ip route show table "${TABLE_IRAN}" 2>/dev/null | sed 's/^/  table 201: /' || true

    echo ""
    echo "--- Packet Counters ---"
    iptables -t mangle -L "${CHAIN_MANGLE_PRE}" -nv 2>/dev/null || true
    iptables -t nat -L "${CHAIN_NAT_PRE}" -nv 2>/dev/null || true
    [[ -n "${tun_if}" ]] && ip -s link show dev "${tun_if}" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# Diagnostic Suite (ODINT1 Tokens, Spoofing Feasibility, Probes, Health)
# ------------------------------------------------------------------------------
run_spoof_listener() {
    local listen_port="$1" expected_nonce="$2" duration="${3:-20}"
    info "Listening on UDP port ${listen_port} for ${duration}s (nonce: ${expected_nonce})..."
    local orig_accept_local=""
    if [[ -n "${WAN_IF}" && -r "/proc/sys/net/ipv4/conf/${WAN_IF}/accept_local" ]]; then
        orig_accept_local="$(sysctl -n "net.ipv4.conf.${WAN_IF}.accept_local" 2>/dev/null || echo 0)"
        sysctl -w "net.ipv4.conf.${WAN_IF}.accept_local=1" >/dev/null 2>&1 || true
    fi

    python3 - "${listen_port}" "${expected_nonce}" "${duration}" <<'PY'
import socket, sys, time
port, nonce, dur = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.bind(("0.0.0.0", port))
sock.settimeout(1.0)
deadline = time.time() + dur
hits = 0
while time.time() < deadline:
    try:
        data, addr = sock.recvfrom(2048)
        text = data.decode("utf-8", errors="ignore")
        if nonce in text:
            hits += 1
            print(f"[HIT #{hits}] from={addr[0]}:{addr[1]} payload={text.strip()}")
    except socket.timeout:
        continue
sock.close()
print(f"RESULT: received {hits} matching spoof probe packet(s).")
PY

    if [[ -n "${orig_accept_local}" && -n "${WAN_IF}" ]]; then
        sysctl -w "net.ipv4.conf.${WAN_IF}.accept_local=${orig_accept_local}" >/dev/null 2>&1 || true
    fi
}

run_spoof_sender() {
    local src_ip="$1" dst_ip="$2" dst_port="$3" nonce="$4" count="${5:-5}"
    info "Sending ${count} raw UDP DSR feasibility probes: spoofed src=${src_ip} -> dst=${dst_ip}:${dst_port}"
    python3 - "${src_ip}" "${dst_ip}" "${dst_port}" "${nonce}" "${count}" <<'PY'
import socket, struct, sys, time

def ip_checksum(header):
    if len(header) % 2:
        header += b"\x00"
    total = sum(struct.unpack("!" + "H" * (len(header) // 2), header))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return (~total) & 0xFFFF

src_ip, dst_ip, dst_port, nonce, count = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], int(sys.argv[5])
payload = f"ODIN_DSR_PROBE:{nonce}".encode("utf-8")
sock = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
sock.setsockopt(socket.IPPROTO_IP, socket.IP_HDRINCL, 1)

for i in range(count):
    udp_len = 8 + len(payload)
    udp_hdr = struct.pack("!HHHH", 40000 + i, dst_port, udp_len, 0)
    ip_total = 20 + udp_len
    ip_hdr = struct.pack(
        "!BBHHHBBH4s4s",
        0x45, 0, ip_total, 1000 + i, 0, 64, socket.IPPROTO_UDP, 0,
        socket.inet_aton(src_ip), socket.inet_aton(dst_ip)
    )
    csum = ip_checksum(ip_hdr)
    ip_hdr = ip_hdr[:10] + struct.pack("!H", csum) + ip_hdr[12:]
    sock.sendto(ip_hdr + udp_hdr + payload, (dst_ip, 0))
    time.sleep(0.15)
sock.close()
print(f"Sent {count} probe packet(s). Check the authorized peer listener for hits.")
PY
}

show_kernel_health() {
    echo ""
    printf '%s=== Kernel / NIC Health Snapshot ===%s\n' "${C_BLD}" "${C_RST}"
    python3 - <<'PY'
def read_snmp(proto, keys):
    with open("/proc/net/snmp") as f:
        lines = [l.strip() for l in f if l.startswith(proto + ":")]
    if len(lines) >= 2:
        h = lines[0].split()[1:]
        v = lines[1].split()[1:]
        m = dict(zip(h, v))
        for k in keys:
            print(f"  {proto}{k:12s}: {m.get(k, 'n/a')}")
read_snmp("Ip", ["InDiscards", "OutDiscards"])
read_snmp("Udp", ["InErrors", "RcvbufErrors"])
read_snmp("Tcp", ["RetransSegs", "InErrs"])
PY
    if [[ -n "${WAN_IF}" && -r "/sys/class/net/${WAN_IF}/statistics/rx_dropped" ]]; then
        echo "  NIC ${WAN_IF} rx_drop: $(cat "/sys/class/net/${WAN_IF}/statistics/rx_dropped")"
        echo "  NIC ${WAN_IF} tx_drop: $(cat "/sys/class/net/${WAN_IF}/statistics/tx_dropped")"
    fi
}

menu_diagnostics() {
    load_config
    echo ""
    printf '%s=== Diagnostic Suite ===%s\n' "${C_BLD}" "${C_RST}"
    echo "  1) Generate ODINT1 diagnostic test token"
    echo "  2) Spoofing feasibility test (authorized peer listener)"
    echo "  3) Spoofing feasibility test (sender via ODINT1 or manual)"
    echo "  4) Protocol / port reachability probe to peer"
    echo "  5) Live interface throughput (2s sample)"
    echo "  6) Kernel & NIC health snapshot"
    local ch=""
    read -r -p "Choice [1-6]: " ch || true
    case "${ch}" in
        1)
            local tp=""
            read -r -p "UDP test port [${DEFAULT_TEST_PORT}]: " tp || true
            tp="${tp:-${DEFAULT_TEST_PORT}}"
            valid_port "${tp}" || { err "Invalid port."; return 1; }
            echo ""
            generate_test_token "${tp}"
            echo ""
            ;;
        2)
            local tok=""
            read -r -p "Paste ODINT1:... token: " tok || true
            local kv port="" nonce=""
            kv="$(decode_test_token "${tok}")" || return 1
            port="$(awk -F= '/^test_port=/{print $2}' <<< "${kv}")"
            nonce="$(awk -F= '/^nonce=/{print $2}' <<< "${kv}")"
            [[ -n "${port}" && -n "${nonce}" ]] || { err "Missing test_port or nonce."; return 1; }
            run_spoof_listener "${port}" "${nonce}" 20
            ;;
        3)
            warn "Only run spoofing tests against your own authorized peer servers."
            local tok=""
            read -r -p "Paste ODINT1:... token (leave empty for manual): " tok || true
            local src_ip="${IRAN_IP}" dst_ip="${IRAN_IP}" port="${DEFAULT_TEST_PORT}" nonce="manual"
            if [[ -n "${tok}" ]]; then
                local kv
                kv="$(decode_test_token "${tok}")" || return 1
                src_ip="$(awk -F= '/^iran_ip=/{print $2}' <<< "${kv}")"
                dst_ip="$(awk -F= '/^iran_ip=/{print $2}' <<< "${kv}")"
                port="$(awk -F= '/^test_port=/{print $2}' <<< "${kv}")"
                nonce="$(awk -F= '/^nonce=/{print $2}' <<< "${kv}")"
            else
                read -r -p "Spoofed Source IPv4 [${IRAN_IP}]: " src_ip || true
                src_ip="${src_ip:-${IRAN_IP}}"
                read -r -p "Authorized Listener IPv4 [${IRAN_IP}]: " dst_ip || true
                dst_ip="${dst_ip:-${IRAN_IP}}"
                read -r -p "UDP Test Port [${DEFAULT_TEST_PORT}]: " port || true
                port="${port:-${DEFAULT_TEST_PORT}}"
                read -r -p "Nonce string [manual]: " nonce || true
                nonce="${nonce:-manual}"
            fi
            valid_ipv4 "${src_ip}" && valid_ipv4 "${dst_ip}" && valid_port "${port}" || {
                err "Invalid IP or port."
                return 1
            }
            run_spoof_sender "${src_ip}" "${dst_ip}" "${port}" "${nonce}" 5
            ;;
        4)
            local target_ip=""
            if [[ "${ROLE}" == "iran" ]]; then
                target_ip="${FOREIGN_IP}"
            else
                target_ip="${IRAN_IP}"
            fi
            local t_in=""
            read -r -p "Target IPv4 [${target_ip}]: " t_in || true
            target_ip="${t_in:-${target_ip}}"
            valid_ipv4 "${target_ip}" || { err "Invalid target IP."; return 1; }
            local p="${TUN_PORT:-${DEFAULT_AWG_PORT}}"
            info "ICMP ping test -> ${target_ip}..."
            ping -c 3 -W 2 "${target_ip}" || warn "ICMP ping failed or filtered."
            info "Sending UDP probe to ${target_ip}:${p}..."
            python3 -c '
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(2)
s.sendto(b"ODIN_PING", (sys.argv[1], int(sys.argv[2])))
print("UDP datagram dispatched to", sys.argv[1], sys.argv[2])
' "${target_ip}" "${p}"
            if [[ "${MODE}" == "gue-udp2raw" ]]; then
                info "TCP FakeTCP port check -> ${target_ip}:${UDP2RAW_PORT}..."
                timeout 3 bash -c "echo > /dev/tcp/${target_ip}/${UDP2RAW_PORT}" 2>/dev/null \
                    && ok "TCP port ${UDP2RAW_PORT} reachable." \
                    || warn "TCP handshake did not complete (expected if udp2raw drops kernel RSTs)."
            fi
            ;;
        5)
            [[ -n "${WAN_IF}" ]] || detect_wan
            local tun_if
            tun_if="$(get_active_tun_if)"
            info "Sampling RX/TX over 2 seconds..."
            python3 - "${WAN_IF}" "${tun_if}" <<'PY'
import os, sys, time
ifaces = [i for i in sys.argv[1:] if i and os.path.exists(f"/sys/class/net/{i}")]
def read_stat(iface):
    rx = int(open(f"/sys/class/net/{iface}/statistics/rx_bytes").read())
    tx = int(open(f"/sys/class/net/{iface}/statistics/tx_bytes").read())
    return rx, tx
a = {i: read_stat(i) for i in ifaces}
time.sleep(2)
b = {i: read_stat(i) for i in ifaces}
for i in ifaces:
    drx = (b[i][0] - a[i][0]) * 8 / 2 / 1e6
    dtx = (b[i][1] - a[i][1]) * 8 / 2 / 1e6
    print(f"  {i:12s} | RX: {drx:8.2f} Mbps | TX: {dtx:8.2f} Mbps")
PY
            ;;
        6)
            show_kernel_health
            ;;
    esac
}

menu_proxy_config() {
    load_config
    echo ""
    printf '%s=== Fallback Proxy Configuration ===%s\n' "${C_BLD}" "${C_RST}"
    echo "  Current mode : ${PROXY_MODE}"
    echo "  Current URL  : $([[ -n "${PROXY_URL}" ]] && echo "${PROXY_URL//:*@/:***@}" || echo "(not set)")"
    echo ""
    echo "  1) Set mode to auto    (Direct first, proxy fallback if blocked)"
    echo "  2) Set mode to direct  (Disable proxy)"
    echo "  3) Set mode to http    (Force HTTP proxy)"
    echo "  4) Set mode to socks5h (Force SOCKS5h proxy)"
    echo "  5) Set / Clear Proxy URL"
    echo "  6) Test connectivity (Direct / HTTP / SOCKS5h)"
    local ch=""
    read -r -p "Choice [1-6]: " ch || true
    case "${ch}" in
        1) PROXY_MODE="auto"; save_config; ok "Proxy mode set to auto." ;;
        2) PROXY_MODE="direct"; save_config; ok "Proxy mode set to direct." ;;
        3) PROXY_MODE="http"; save_config; ok "Proxy mode set to http." ;;
        4) PROXY_MODE="socks5h"; save_config; ok "Proxy mode set to socks5h." ;;
        5)
            local u=""
            echo "Format example: http://user:pass@host:port or socks5h://host:port (empty to clear)"
            read -r -p "Proxy URL: " u || true
            PROXY_URL="${u}"
            save_config
            ok "Proxy URL updated."
            ;;
        6) test_proxy_connectivity ;;
    esac
}

menu_info_and_deps() {
    echo ""
    printf '%s=== Dependencies & Repository Info ===%s\n' "${C_BLD}" "${C_RST}"
    echo "  Script Version : ${SCRIPT_VERSION}"
    echo "  Repository URL : ${ODIN_REPO_URL}"
    echo "  Config File    : ${CONFIG_FILE}"
    echo "  Install Binary : ${INSTALL_BIN}"
    echo ""
    for bin in ip iptables ipvsadm wg wg-quick awg awg-quick udp2raw curl python3 ethtool; do
        if command -v "${bin}" >/dev/null 2>&1; then
            printf '  %-12s : %sOK%s (%s)\n' "${bin}" "${C_GRN}" "${C_RST}" "$(command -v "${bin}")"
        else
            printf '  %-12s : %smissing%s\n' "${bin}" "${C_YLW}" "${C_RST}"
        fi
    done
    echo ""
    if confirm_yn "Install/verify dependencies for current mode (${MODE})?" "n"; then
        ensure_mode_deps
    fi
}

complete_uninstall() {
    echo ""
    warn "This will stop Odin Tunnel, remove systemd units, firewall chains, policy routes, and restore backed-up sysctl values."
    confirm_yn "Proceed with complete uninstall?" "n" || { info "Uninstall cancelled."; return 0; }

    load_config
    systemctl stop "${SYSTEMD_UNIT}" 2>/dev/null || true
    systemctl disable "${SYSTEMD_UNIT}" 2>/dev/null || true
    systemctl stop "${UDP2RAW_UNIT}" 2>/dev/null || true
    systemctl disable "${UDP2RAW_UNIT}" 2>/dev/null || true
    rm -f "${UNIT_DIR}/${SYSTEMD_UNIT}" "${UNIT_DIR}/${UDP2RAW_UNIT}"
    systemctl daemon-reload 2>/dev/null || true

    teardown_tunnels
    cleanup_iptables_and_routes
    restore_sysctl

    rm -f "${WG_CONF_DIR}/${IF_WG}.conf" "${AWG_CONF_DIR}/${IF_AWG}.conf"
    if confirm_yn "Remove config directory (${INSTALL_DIR}), state (${STATE_DIR}), and ${INSTALL_BIN}?" "y"; then
        rm -rf "${INSTALL_DIR}" "${STATE_DIR}" "${INSTALL_BIN}"
        ok "Configuration and installed binary removed."
    fi
    ok "Odin Tunnel uninstall completed."
}

# ------------------------------------------------------------------------------
# Interactive Menu Loop
# ------------------------------------------------------------------------------
print_banner() {
    clear 2>/dev/null || true
    printf '%s====================================================================%s\n' "${C_BLU}" "${C_RST}"
    printf '  %s%s v%s%s  -  Asymmetric Layer 3 DSR Manager\n' "${C_BLD}" "${SCRIPT_NAME}" "${SCRIPT_VERSION}" "${C_RST}"
    printf '  Role: %s | Mode: %s | Profile: %s | Proxy: %s\n' \
        "${ROLE:-unset}" "${MODE}" "${PROFILE}" "${PROXY_MODE}"
    printf '%s====================================================================%s\n' "${C_BLU}" "${C_RST}"
}

interactive_menu() {
    while true; do
        load_config
        print_banner
        echo "   1) Setup Foreign Server (Exit Node)"
        echo "   2) Setup Iran Server (Relay Node / ODIN1 Token)"
        echo "   3) Show / Regenerate ODIN1 Setup Token"
        echo "   4) Manage Forwarded Ports & Protocol"
        echo "   5) Switch Tunnel Mode / Profile (ECO | TURBO | HYPER)"
        echo "   6) Service Control (Start / Stop / Restart / Enable / Logs)"
        echo "   7) Status & Counters"
        echo "   8) Diagnostic Suite (ODINT1, Spoofing Test, Probes, Health)"
        echo "   9) Proxy Fallback Configuration & Test"
        echo "  10) Dependencies & Info"
        echo "  11) Complete Uninstall & Restore System State"
        echo "   0) Exit"
        echo ""
        local choice=""
        read -r -p "Select an option [0-11]: " choice || exit 0
        case "${choice}" in
            1)  setup_foreign; pause_prompt ;;
            2)  setup_iran; pause_prompt ;;
            3)  menu_show_token; pause_prompt ;;
            4)  menu_manage_ports; pause_prompt ;;
            5)  menu_switch_mode_profile; pause_prompt ;;
            6)  menu_service_control; pause_prompt ;;
            7)  show_status; pause_prompt ;;
            8)  menu_diagnostics; pause_prompt ;;
            9)  menu_proxy_config; pause_prompt ;;
            10) menu_info_and_deps; pause_prompt ;;
            11) complete_uninstall; pause_prompt ;;
            0)  exit 0 ;;
            *)  warn "Invalid option."; sleep 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# CLI Entrypoint
# ------------------------------------------------------------------------------
usage() {
    cat <<EOF
${SCRIPT_NAME} v${SCRIPT_VERSION}
Usage: $0 [option]

Options:
  (no args)                 Launch interactive menu
  --apply                   Apply configured tunnel, sysctl, and routing rules
  --stop                    Stop tunnel and clean up firewall/routing rules
  --status                  Display tunnel status and counters
  --token                   Print current ODIN1 setup token (Foreign role)
  --setup-from-token TOKEN  Non-interactive Iran setup from ODIN1 token
  --uninstall               Remove tunnel, services, rules, and restore sysctl
  --version                 Show version
  --help                    Show this help message

Environment:
  ODIN_PROXY                Optional fallback proxy URL (e.g. http://host:port)
  ODIN_REPO_URL             Override repository URL (${ODIN_REPO_URL})
EOF
}

main() {
    case "${1:-}" in
        --help|-h)
            usage
            exit 0
            ;;
        --version|-v)
            echo "${SCRIPT_NAME} v${SCRIPT_VERSION}"
            exit 0
            ;;
    esac

    require_root
    ensure_dirs
    detect_wan
    load_config

    case "${1:-}" in
        "")
            interactive_menu
            ;;
        --apply)
            apply_tunnel
            ;;
        --stop)
            stop_tunnel
            ;;
        --status)
            show_status
            ;;
        --token)
            [[ "${ROLE}" == "foreign" ]] || { err "Token generation requires Foreign role."; exit 1; }
            generate_setup_token
            ;;
        --setup-from-token)
            [[ -n "${2:-}" ]] || { err "Missing ODIN1 token argument."; exit 1; }
            ROLE="iran"
            decode_setup_token "$2" || exit 1
            if [[ -z "${IRAN_IP}" ]]; then
                IRAN_IP="$(detect_public_ip)"
            fi
            valid_ipv4 "${IRAN_IP}" || { err "Could not determine Iran IPv4."; exit 1; }
            ensure_mode_deps || exit 1
            save_config
            apply_tunnel || exit 1
            write_systemd_unit
            ;;
        --uninstall)
            complete_uninstall
            ;;
        *)
            err "Unknown argument: $1"
            usage
            exit 1
            ;;
    esac
}

main "$@"
