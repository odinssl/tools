#!/usr/bin/env bash
set -euo pipefail

REPO_URL="https://raw.githubusercontent.com/odinssl/tools/main/vtest.sh"
INSTALL_DIR="/opt/vless-speedtester"
CONFIG_FILE="${INSTALL_DIR}/c4s.txt"
IPS_FILE="${INSTALL_DIR}/ips.txt"
TESTER_FILE="${INSTALL_DIR}/tester.py"
SCANNER_FILE="${INSTALL_DIR}/cfscanner.py"
BIN_LINK="/usr/local/bin/vtest"
SCAN_LINK="/usr/local/bin/cfscan"
TUN2SOCKS_BIN="/usr/local/bin/tun2socks"
NS_NAME="vpntest"
PROXY_URL="${FALLBACK_PROXY:-socks5h://odin:Nistdarjahan45@193.186.32.74:3579}"

if [[ $EUID -ne 0 ]]; then
    echo "[!] Please run as root."
    exit 1
fi

dl() {
    local url="$1"
    local out="$2"
    echo "    [*] Downloading: ${url}"
    if curl -fSL --connect-timeout 8 --max-time 45 --progress-bar -o "${out}" "${url}"; then
        return 0
    fi
    echo "    [!] Direct download failed/timed out. Retrying via fallback proxy..."
    curl -fSL -x "${PROXY_URL}" --connect-timeout 15 --max-time 120 --progress-bar -o "${out}" "${url}"
}

uninstall_all() {
    echo "[*] Uninstalling vtest, cfscan and cleaning up all components..."
    ip netns del "${NS_NAME}" 2>/dev/null || true
    ip link del tun_vpn 2>/dev/null || true
    ip link del veth_h 2>/dev/null || true
    rm -rf "${INSTALL_DIR}" "${BIN_LINK}" "${SCAN_LINK}" "${TUN2SOCKS_BIN}" "/etc/netns/${NS_NAME}" /tmp/tun2socks* /tmp/xray* /tmp/speedtest.tgz
    echo "[+] Completely uninstalled."
    echo "    (Note: system packages like python3, curl, unzip, iproute2 and speedtest binary were kept intact.)"
    exit 0
}

if [[ "${1:-}" == "uninstall" || "${1:-}" == "--uninstall" || "${1:-}" == "remove" ]]; then
    uninstall_all
fi

echo "[*] Detecting CPU architecture..."
ARCH=$(uname -m)
case "$ARCH" in
    x86_64|amd64)
        T2S_ARCH="linux-amd64"
        XRAY_ARCH="linux-64"
        ST_ARCH="x86_64"
        ;;
    aarch64|arm64)
        T2S_ARCH="linux-arm64"
        XRAY_ARCH="linux-arm64-v8a"
        ST_ARCH="aarch64"
        ;;
    *)
        echo "[!] Unsupported architecture: $ARCH"
        exit 1
        ;;
esac

echo "[*] Installing system dependencies (including python3-requests for cfscanner)..."
export DEBIAN_FRONTEND=noninteractive
PKGS="curl unzip iproute2 python3 python3-requests python3-socks ca-certificates"

apt-get update -y || true
if ! apt-get install -y --no-install-recommends ${PKGS}; then
    echo "    [!] Direct apt-get install failed. Retrying via fallback proxy..."
    apt-get -o Acquire::http::Proxy="${PROXY_URL}" -o Acquire::https::Proxy="${PROXY_URL}" update -y || true
    apt-get -o Acquire::http::Proxy="${PROXY_URL}" -o Acquire::https::Proxy="${PROXY_URL}" install -y --no-install-recommends ${PKGS}
fi

echo "[*] Preparing installation directory: ${INSTALL_DIR}"
mkdir -p "${INSTALL_DIR}"

echo "[*] Checking official Ookla speedtest CLI..."
if command -v snap >/dev/null 2>&1 && snap list speedtest >/dev/null 2>&1; then
    snap remove speedtest || true
fi

if ! command -v speedtest >/dev/null 2>&1 || [[ "$(command -v speedtest)" == *"/snap/"* ]] || speedtest --version 2>&1 | grep -qi "speedtest-cli"; then
    apt-get remove -y speedtest-cli 2>/dev/null || true
    rm -f /usr/bin/speedtest /tmp/speedtest.tgz
    dl "https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-${ST_ARCH}.tgz" /tmp/speedtest.tgz
    tar -xzf /tmp/speedtest.tgz -C /usr/local/bin speedtest
    chmod +x /usr/local/bin/speedtest
    rm -f /tmp/speedtest.tgz
    hash -r
fi
echo "    [+] speedtest ready at: $(command -v speedtest)"

if [[ ! -x "${TUN2SOCKS_BIN}" ]]; then
    echo "[*] Installing tun2socks..."
    rm -rf /tmp/tun2socks.zip /tmp/tun2socks_ext
    dl "https://github.com/xjasonlyu/tun2socks/releases/latest/download/tun2socks-${T2S_ARCH}.zip" /tmp/tun2socks.zip
    unzip -o /tmp/tun2socks.zip -d /tmp/tun2socks_ext >/dev/null
    mv /tmp/tun2socks_ext/tun2socks-* "${TUN2SOCKS_BIN}"
    chmod +x "${TUN2SOCKS_BIN}"
    rm -rf /tmp/tun2socks.zip /tmp/tun2socks_ext
fi
echo "    [+] tun2socks ready at: ${TUN2SOCKS_BIN}"

if [[ ! -x "${INSTALL_DIR}/xray" ]]; then
    echo "[*] Installing Xray core..."
    rm -f /tmp/xray.zip
    dl "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-${XRAY_ARCH}.zip" /tmp/xray.zip
    unzip -o /tmp/xray.zip -d "${INSTALL_DIR}" xray >/dev/null
    chmod +x "${INSTALL_DIR}/xray"
    rm -f /tmp/xray.zip
fi
echo "    [+] Xray ready at: ${INSTALL_DIR}/xray"

echo "[*] Creating/updating tester.py (VLESS/Reality & Shadowsocks speedtester)..."
cat << 'EOF' > "${TESTER_FILE}"
import base64
import json
import os
import shutil
import signal
import subprocess
import sys
import time
import urllib.parse

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
XRAY_EXECUTABLE = os.path.join(BASE_DIR, "xray")
DEFAULT_CONFIG_FILE = os.path.join(BASE_DIR, "c4s.txt")
SPEEDTEST_BIN = shutil.which("speedtest") or "/usr/local/bin/speedtest"
SPEEDTEST_SERVER_ID = os.environ.get("SPEEDTEST_SERVER_ID", "44081")
SPEEDTEST_TIMEOUT = int(os.environ.get("SPEEDTEST_TIMEOUT", "120"))

NS_NAME = "vpntest"
TUN_DEV = "tun_vpn"
TUN_IP = "198.18.0.1"

exit_program = False


def handle_sigint(sig, frame):
    global exit_program
    print("\n[!] Ctrl+C detected. Stopping tests...", flush=True)
    exit_program = True


signal.signal(signal.SIGINT, handle_sigint)


def run_cmd(cmd, check=False):
    return subprocess.run(cmd, shell=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=check)


def cleanup_netns():
    run_cmd(f"ip netns del {NS_NAME}")
    run_cmd(f"ip link del {TUN_DEV}")
    run_cmd("ip link del veth_h")


def parse_ss(url):
    try:
        raw = url.strip()
        if not raw.startswith("ss://"):
            return None
        body = raw[5:]
        name = ""
        if "#" in body:
            body, frag = body.split("#", 1)
            name = urllib.parse.unquote(frag)
        if "?" in body:
            body = body.split("?", 1)[0]

        def b64dec(s):
            s = s.strip()
            s += "=" * ((4 - len(s) % 4) % 4)
            return base64.urlsafe_b64decode(s).decode("utf-8")

        if "@" in body:
            userinfo, hostport = body.rsplit("@", 1)
            if ":" in userinfo:
                method, password = userinfo.split(":", 1)
            else:
                decoded = b64dec(userinfo)
                method, password = decoded.split(":", 1)
        else:
            decoded = b64dec(body)
            userinfo, hostport = decoded.rsplit("@", 1)
            method, password = userinfo.split(":", 1)

        host, port = hostport.rsplit(":", 1)
        host = host.strip("[]")
        return {
            "protocol": "shadowsocks",
            "raw": raw,
            "address": host,
            "port": int(port),
            "method": method,
            "password": password,
            "host": host,
            "name": name or host,
        }
    except Exception:
        return None


def parse_vless(url):
    try:
        parsed = urllib.parse.urlparse(url.strip())
        if parsed.scheme != "vless":
            return None

        uuid, netloc = parsed.netloc.split("@")
        address, port = netloc.rsplit(":", 1)
        address = address.strip("[]")
        qs = urllib.parse.parse_qs(parsed.query)

        alpn_raw = qs.get("alpn", ["http/1.1"])[0]
        sni = qs.get("sni", [""])[0]
        host = qs.get("host", [""])[0]
        return {
            "protocol": "vless",
            "raw": url.strip(),
            "uuid": uuid,
            "address": address,
            "port": int(port),
            "encryption": qs.get("encryption", ["none"])[0],
            "security": qs.get("security", ["none"])[0],
            "sni": sni,
            "alpn": [a for a in alpn_raw.split(",") if a] if alpn_raw else [],
            "type": qs.get("type", ["tcp"])[0],
            "headerType": qs.get("headerType", ["none"])[0],
            "host": host or sni or address,
            "path": urllib.parse.unquote(qs.get("path", ["/"])[0]),
            "fp": qs.get("fp", ["chrome"])[0],
            "pbk": qs.get("pbk", [""])[0],
            "sid": qs.get("sid", [""])[0],
            "spx": urllib.parse.unquote(qs.get("spx", [""])[0]),
            "flow": qs.get("flow", [""])[0],
            "name": urllib.parse.unquote(parsed.fragment) or address,
        }
    except Exception:
        return None


def generate_xray_config(cfg, local_port):
    config = {
        "log": {"loglevel": "none"},
        "dns": {"servers": ["1.1.1.1", "8.8.8.8"], "queryStrategy": "UseIPv4"},
        "inbounds": [
            {
                "port": local_port,
                "listen": "10.200.200.1",
                "protocol": "socks",
                "settings": {"udp": True},
                "sniffing": {"enabled": True, "destOverride": ["http", "tls"]},
            },
            {
                "port": 53,
                "listen": "10.200.200.1",
                "protocol": "dokodemo-door",
                "settings": {"address": "1.1.1.1", "port": 53, "network": "tcp,udp"},
            },
        ],
        "outbounds": [],
    }

    if cfg.get("protocol") == "shadowsocks":
        config["outbounds"] = [
            {
                "protocol": "shadowsocks",
                "settings": {
                    "servers": [
                        {
                            "address": cfg["address"],
                            "port": cfg["port"],
                            "method": cfg["method"],
                            "password": cfg["password"],
                        }
                    ]
                },
            }
        ]
    else:
        stream_settings = {
            "network": cfg["type"],
            "security": cfg["security"],
        }

        if cfg["security"] == "tls":
            stream_settings["tlsSettings"] = {
                "serverName": cfg["sni"],
                "fingerprint": cfg["fp"],
            }
            if cfg["alpn"]:
                stream_settings["tlsSettings"]["alpn"] = cfg["alpn"]
        elif cfg["security"] == "reality":
            stream_settings["realitySettings"] = {
                "show": False,
                "fingerprint": cfg["fp"] or "chrome",
                "serverName": cfg["sni"],
                "publicKey": cfg.get("pbk", ""),
                "shortId": cfg.get("sid", ""),
                "spiderX": cfg.get("spx", ""),
            }

        if cfg["type"] == "tcp" and cfg["headerType"] == "http":
            hosts = [h.strip() for h in cfg["host"].split(",") if h.strip()]
            stream_settings["tcpSettings"] = {
                "header": {
                    "type": "http",
                    "request": {
                        "version": "1.1",
                        "method": "GET",
                        "path": [cfg["path"] or "/"],
                        "headers": {
                            "Host": hosts,
                            "User-Agent": [
                                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
                            ],
                            "Accept-Encoding": ["gzip, deflate"],
                            "Connection": ["keep-alive"],
                            "Pragma": "no-cache",
                        },
                    },
                }
            }
        elif cfg["type"] == "ws":
            stream_settings["wsSettings"] = {
                "path": cfg["path"],
                "headers": {"Host": cfg["host"]} if cfg["host"] else {},
            }
        elif cfg["type"] == "xhttp":
            stream_settings["xhttpSettings"] = {
                "path": cfg["path"],
                "host": cfg["host"] if cfg["host"] else cfg["sni"],
            }

        user_obj = {
            "id": cfg["uuid"],
            "encryption": cfg["encryption"],
        }
        if cfg.get("flow"):
            user_obj["flow"] = cfg["flow"]

        vless_settings = {
            "address": cfg["address"],
            "port": cfg["port"],
            "id": cfg["uuid"],
            "encryption": cfg["encryption"],
        }
        if cfg.get("flow"):
            vless_settings["flow"] = cfg["flow"]

        config["outbounds"] = [
            {
                "protocol": "vless",
                "settings": vless_settings,
                "streamSettings": stream_settings,
            }
        ]

    config_filename = os.path.join(BASE_DIR, f"temp_xray_{local_port}.json")
    with open(config_filename, "w", encoding="utf-8") as f:
        json.dump(config, f)

    return config_filename


def run_speedtest_in_ns(name):
    cmd = [
        "ip", "netns", "exec", NS_NAME,
        SPEEDTEST_BIN,
        "--accept-license",
        "--accept-gdpr",
        "-f", "json",
    ]
    if SPEEDTEST_SERVER_ID:
        cmd.extend(["-s", SPEEDTEST_SERVER_ID])

    print(f"    [>] [{name}] Running speedtest inside isolated VPN namespace...", flush=True)
    try:
        clean_env = {k: v for k, v in os.environ.items() if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
        proc = subprocess.run(cmd, env=clean_env, capture_output=True, text=True, timeout=SPEEDTEST_TIMEOUT)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout).strip().replace("\n", " ")[:300]
            print(f"    [x] [{name}] Speedtest failed: {err}", flush=True)
            return False, 0.0, 0.0, 0.0, "", err or f"Exit {proc.returncode}"

        json_line = None
        for line in reversed(proc.stdout.strip().splitlines()):
            if line.strip().startswith("{"):
                json_line = line.strip()
                break

        if not json_line:
            return False, 0.0, 0.0, 0.0, "", "No JSON output"

        data = json.loads(json_line)
        ext_ip = data.get("interface", {}).get("externalIp", "Unknown")
        ping_ms = float(data.get("ping", {}).get("latency", 0.0))
        down_mbps = (float(data.get("download", {}).get("bandwidth", 0.0)) * 8) / 1_000_000.0
        up_mbps = (float(data.get("upload", {}).get("bandwidth", 0.0)) * 8) / 1_000_000.0

        print(
            f"    [+] [{name}] Exit IP: {ext_ip} | Ping: {ping_ms:.1f}ms | Down: {down_mbps:.2f} Mbps | Up: {up_mbps:.2f} Mbps",
            flush=True,
        )
        return True, ping_ms, down_mbps, up_mbps, ext_ip, "OK"

    except subprocess.TimeoutExpired:
        print(f"    [x] [{name}] Speedtest timed out after {SPEEDTEST_TIMEOUT}s", flush=True)
        return False, 0.0, 0.0, 0.0, "", "Timeout"
    except Exception as e:
        err = f"{type(e).__name__}: {str(e)[:60]}"
        print(f"    [x] [{name}] Error: {err}", flush=True)
        return False, 0.0, 0.0, 0.0, "", err


def test_single_config(cfg, local_port):
    name = cfg["name"]
    config_file = generate_xray_config(cfg, local_port)
    xray_proc = None
    t2s_proc = None

    try:
        cleanup_netns()
        run_cmd(f"ip netns add {NS_NAME}", check=True)
        run_cmd(f"ip netns exec {NS_NAME} ip link set lo up", check=True)
        run_cmd(f"ip netns exec {NS_NAME} sysctl -w net.ipv6.conf.all.disable_ipv6=1")
        run_cmd(f"ip netns exec {NS_NAME} sysctl -w net.ipv6.conf.default.disable_ipv6=1")
        run_cmd("ip link add veth_h type veth peer name veth_n", check=True)
        run_cmd(f"ip link set veth_n netns {NS_NAME}", check=True)
        run_cmd("ip addr add 10.200.200.1/30 dev veth_h", check=True)
        run_cmd("ip link set veth_h up", check=True)
        run_cmd(f"ip netns exec {NS_NAME} ip addr add 10.200.200.2/30 dev veth_n", check=True)
        run_cmd(f"ip netns exec {NS_NAME} ip link set veth_n up", check=True)

        print(f"    [*] [{name}] Starting Xray on 10.200.200.1:{local_port} ...", flush=True)
        xray_proc = subprocess.Popen(
            [XRAY_EXECUTABLE, "run", "-c", config_file],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        time.sleep(1.5)
        if xray_proc.poll() is not None:
            return False, 0.0, 0.0, 0.0, "", "Xray exited immediately"

        run_cmd(f"ip netns exec {NS_NAME} ip tuntap add mode tun dev {TUN_DEV}", check=True)
        run_cmd(f"ip netns exec {NS_NAME} ip addr add {TUN_IP}/30 dev {TUN_DEV}", check=True)
        run_cmd(f"ip netns exec {NS_NAME} ip link set {TUN_DEV} up", check=True)
        run_cmd(f"ip netns exec {NS_NAME} ip route add 10.200.200.1/32 dev veth_n", check=True)
        run_cmd(f"ip netns exec {NS_NAME} ip route add default dev {TUN_DEV}", check=True)

        ns_dir = f"/etc/netns/{NS_NAME}"
        os.makedirs(ns_dir, exist_ok=True)
        with open(f"{ns_dir}/resolv.conf", "w", encoding="utf-8") as f:
            f.write("nameserver 10.200.200.1\nnameserver 1.1.1.1\noptions single-request-reopen timeout:2 attempts:2\n")

        t2s_proc = subprocess.Popen(
            [
                "ip", "netns", "exec", NS_NAME,
                "tun2socks",
                "--device", TUN_DEV,
                "--proxy", f"socks5://10.200.200.1:{local_port}",
                "--interface", "veth_n",
                "--loglevel", "silent",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        time.sleep(1.2)

        return run_speedtest_in_ns(name)

    except Exception as e:
        return False, 0.0, 0.0, 0.0, "", f"{type(e).__name__}: {str(e)[:50]}"
    finally:
        if t2s_proc:
            t2s_proc.terminate()
            t2s_proc.wait()
        if xray_proc:
            xray_proc.terminate()
            xray_proc.wait()
        cleanup_netns()
        if os.path.exists(config_file):
            try:
                os.remove(config_file)
            except OSError:
                pass
        print(f"    [*] [{name}] Cleaned up.\n", flush=True)


def load_configs(filename):
    if not os.path.exists(filename):
        return []
    configs = []
    with open(filename, "r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if not s:
                continue
            parsed = parse_ss(s) if s.startswith("ss://") else parse_vless(s)
            if parsed:
                configs.append(parsed)
    return configs


def select_configs(configs):
    print(f"\n[*] Available configs ({len(configs)}):")
    print("-" * 80)
    for idx, cfg in enumerate(configs, start=1):
        proto = cfg.get("protocol", "vless").upper()
        sec = cfg.get("security", "")
        tag = f"{proto}/{sec.upper()}" if sec and sec != "none" else proto
        print(f"  {idx:2d}. [{tag:<13}] {cfg['name']} ({cfg['host']}:{cfg['port']})")
    print("-" * 80)

    try:
        choice = input("Enter config number(s) to test (e.g. 1,3,5 or 1-3, or ENTER/all for all): ").strip()
    except (EOFError, KeyboardInterrupt):
        return []

    if not choice or choice.lower() in ("all", "a", "*"):
        return configs

    selected_indices = []
    seen = set()
    tokens = choice.replace(",", " ").split()
    for token in tokens:
        if "-" in token:
            parts = token.split("-", 1)
            if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
                start_i, end_i = int(parts[0]), int(parts[1])
                step = 1 if start_i <= end_i else -1
                for i in range(start_i, end_i + step, step):
                    if 1 <= i <= len(configs) and i not in seen:
                        selected_indices.append(i)
                        seen.add(i)
            else:
                print(f"[!] Ignoring invalid range: {token}")
        elif token.isdigit():
            i = int(token)
            if 1 <= i <= len(configs) and i not in seen:
                selected_indices.append(i)
                seen.add(i)
            else:
                print(f"[!] Ignoring out-of-range index: {token}")
        else:
            print(f"[!] Ignoring invalid input: {token}")

    return [configs[i - 1] for i in selected_indices]


def main():
    config_file = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_CONFIG_FILE
    if not os.path.exists(XRAY_EXECUTABLE):
        print(f"[!] Error: Xray core not found at {XRAY_EXECUTABLE}", flush=True)
        return

    all_configs = load_configs(config_file)
    if not all_configs:
        print(f"[!] No valid VLESS/Shadowsocks configs found in {config_file}", flush=True)
        return

    configs = select_configs(all_configs)
    if not configs:
        print("[!] No configs selected. Exiting.", flush=True)
        return

    print(
        f"\n[*] Testing {len(configs)} selected config(s) from {config_file} (Isolated NetNS + tun2socks + Ookla {SPEEDTEST_SERVER_ID})",
        flush=True,
    )
    print("-" * 100, flush=True)
    results = []

    for idx, cfg in enumerate(configs, start=1):
        if exit_program:
            break

        local_port = 26000 + idx
        name = cfg["name"]
        print(f"[{idx}/{len(configs)}] Testing: {name} (Host: {cfg['host']})", flush=True)
        ok, ping_ms, down_mbps, up_mbps, ext_ip, reason = test_single_config(cfg, local_port)

        if ok:
            print(
                f"[+] OK   | {name:<38} | IP: {ext_ip:<15} | Ping: {ping_ms:5.1f}ms | Down: {down_mbps:6.2f} | Up: {up_mbps:6.2f} Mbps",
                flush=True,
            )
            results.append(
                {
                    "name": name,
                    "host": cfg["host"],
                    "ip": ext_ip,
                    "ping": ping_ms,
                    "down": down_mbps,
                    "up": up_mbps,
                    "score": down_mbps + up_mbps,
                }
            )
        else:
            print(f"[-] FAIL | {name:<38} | Reason: {reason}", flush=True)

    print("\n" + "=" * 100, flush=True)
    print(f"SUMMARY: {len(results)}/{len(configs)} configs passed.", flush=True)
    if results:
        results.sort(key=lambda x: x["score"], reverse=True)
        print("\nTop Performing Hosts (Sorted by Total Mbps):", flush=True)
        for rank, item in enumerate(results, start=1):
            print(
                f"  {rank:2d}. {item['host']:<38} | IP: {item['ip']:<15} | Ping: {item['ping']:5.1f}ms | Down: {item['down']:6.2f} | Up: {item['up']:6.2f} Mbps",
                flush=True,
            )
    print("=" * 100, flush=True)


if __name__ == "__main__":
    main()
EOF

echo "[*] Creating/updating cfscanner.py (Cloudflare Clean IP Scanner)..."
cat << 'EOF' > "${SCANNER_FILE}"
import os
import sys
import csv
import json
import time
import uuid
import shutil
import socket
import signal
import atexit
import threading
import subprocess
import ipaddress
import concurrent.futures
import requests

BASE_DIR = os.path.dirname(os.path.abspath(__file__))

# Configuration constants based on Cloudflare VLESS link
UUID = "54ed88e6-a404-43d4-d84c-7a3905e4d90e"
PORT = 443
SNI = "apide63.cd2-ger1.ir"
HOST = "apide63.cd2-ger1.ir"
PATH = "/odin-ssl/"
ALPN = ["http/1.1"]
FINGERPRINT = "chrome"

XRAY_EXECUTABLE = os.path.join(BASE_DIR, "xray")
DEFAULT_IPS_FILE = os.path.join(BASE_DIR, "ips.txt")
TEMP_DIR = os.path.join(BASE_DIR, "temp_configs")

CSV_OUTPUT_FILE = os.path.join(BASE_DIR, "working_ips.csv")
CLEAN_IPS_FILE = os.path.join(BASE_DIR, "clean_ips.txt")

CSV_HEADERS = [
    "ip",
    "ping_ms",
    "jitter_ms",
    "ping_ok",
    "ping_total",
    "https_mux_ok",
    "download_mbps",
    "upload_mbps",
    "dl_latency_ms",
    "ul_latency_ms",
    "scan_mode"
]

TIMEOUT_PING = 4
TIMEOUT_SPEED = 10
PING_COUNT = 3
CONCURRENT_HTTPS_STREAMS = 5
XRAY_STARTUP_TIMEOUT = 2.5
DOUBLE_CTRL_C_WINDOW = 1.5

ENABLE_SCAN_MUX = True
MUX_CONCURRENCY = 8

ENABLE_TLS_FRAGMENT = False
FRAGMENT_PACKETS = "1-3"
FRAGMENT_LENGTH = "10-30"
FRAGMENT_INTERVAL = "1-3"

MAX_PING_MS = 1200
MAX_JITTER_MS = 350
MIN_DOWNLOAD_MBPS = 0.4
MIN_UPLOAD_MBPS = 0.15

DOWNLOAD_MAX_KB = 1024
UPLOAD_MAX_KB = 256

REAL_DELAY_URL = "https://www.gstatic.com/generate_204"
FALLBACK_PING_URL = "https://cp.cloudflare.com/generate_204"
DOWNLOAD_URL = "https://speed.cloudflare.com/__down?bytes=2000000"
UPLOAD_URL = "https://speed.cloudflare.com/__up"

skip_current_range = False
exit_program = False
last_sigint_time = 0.0

port_lock = threading.Lock()
used_ports = set()

process_lock = threading.Lock()
active_processes = set()


def handle_sigint(sig, frame):
    global skip_current_range, exit_program, last_sigint_time
    now = time.time()
    if skip_current_range or (now - last_sigint_time) <= DOUBLE_CTRL_C_WINDOW:
        if not exit_program:
            print("\n[!] Second Ctrl+C detected. Exiting program completely...")
        exit_program = True
        skip_current_range = True
    else:
        print("\n[!] Ctrl+C detected. Skipping current target... (Press Ctrl+C again to exit)")
        skip_current_range = True
    last_sigint_time = now


signal.signal(signal.SIGINT, handle_sigint)


def register_process(proc):
    with process_lock:
        active_processes.add(proc)


def unregister_process(proc):
    with process_lock:
        active_processes.discard(proc)


def terminate_active_processes():
    with process_lock:
        procs = list(active_processes)
    for proc in procs:
        try:
            proc.kill()
        except Exception:
            pass


def prepare_temp_dir():
    if os.path.exists(TEMP_DIR):
        shutil.rmtree(TEMP_DIR, ignore_errors=True)
    os.makedirs(TEMP_DIR, exist_ok=True)


def cleanup_temp_dir():
    if os.path.exists(TEMP_DIR):
        shutil.rmtree(TEMP_DIR, ignore_errors=True)


atexit.register(cleanup_temp_dir)


def allocate_port():
    with port_lock:
        while True:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                s.bind(("127.0.0.1", 0))
                port = s.getsockname()[1]
            if port not in used_ports:
                used_ports.add(port)
                return port


def release_port(port):
    with port_lock:
        used_ports.discard(port)


def wait_for_port(port, process, timeout=XRAY_STARTUP_TIMEOUT):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if skip_current_range or exit_program:
            return False
        if process.poll() is not None:
            return False
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                return True
        except OSError:
            time.sleep(0.05)
    return False


def calculate_optimal_threads(test_mode):
    print("Running initial speed test to calculate optimal threads...")
    try:
        start_time = time.time()
        res = requests.get(DOWNLOAD_URL, timeout=TIMEOUT_SPEED)
        dl_time = time.time() - start_time

        if res.status_code == 200 and dl_time > 0:
            speed_mbps = (len(res.content) * 8 / 1000000) / dl_time
            print(f"Detected baseline speed: {speed_mbps:.2f} Mbps")
            speed_kbps = speed_mbps * 125

            if test_mode in (1, 5):
                total_payload_kb = 25
            elif test_mode == 2:
                total_payload_kb = DOWNLOAD_MAX_KB
            elif test_mode == 3:
                total_payload_kb = UPLOAD_MAX_KB
            else:
                total_payload_kb = DOWNLOAD_MAX_KB + UPLOAD_MAX_KB

            if total_payload_kb <= 0:
                total_payload_kb = 1

            calculated_threads = int((speed_kbps * 0.8) / total_payload_kb)
            return max(4, min(50, calculated_threads)), speed_mbps
    except Exception:
        print("Speed test failed. Defaulting to safe thread count (10).")
        return 10, 0.0

    return 10, 0.0


def generate_xray_config(ip_address, local_port):
    os.makedirs(TEMP_DIR, exist_ok=True)

    proxy_outbound = {
        "tag": "proxy",
        "protocol": "vless",
        "settings": {
            "address": ip_address,
            "port": PORT,
            "id": UUID,
            "encryption": "none"
        },
        "streamSettings": {
            "network": "ws",
            "security": "tls",
            "tlsSettings": {
                "serverName": SNI,
                "alpn": ALPN,
                "fingerprint": FINGERPRINT
            },
            "wsSettings": {
                "path": PATH,
                "headers": {"Host": HOST}
            }
        }
    }

    if ENABLE_SCAN_MUX:
        proxy_outbound["mux"] = {
            "enabled": True,
            "concurrency": MUX_CONCURRENCY
        }

    outbounds = [proxy_outbound]

    if ENABLE_TLS_FRAGMENT:
        proxy_outbound["streamSettings"]["sockopt"] = {
            "dialerProxy": "fragment",
            "tcpNoDelay": True
        }
        outbounds.append({
            "tag": "fragment",
            "protocol": "freedom",
            "settings": {
                "fragment": {
                    "packets": FRAGMENT_PACKETS,
                    "length": FRAGMENT_LENGTH,
                    "interval": FRAGMENT_INTERVAL
                }
            }
        })

    config = {
        "log": {"loglevel": "none"},
        "inbounds": [{
            "port": local_port,
            "listen": "127.0.0.1",
            "protocol": "socks",
            "settings": {"udp": True}
        }],
        "outbounds": outbounds
    }

    unique_id = uuid.uuid4().hex[:8]
    config_filename = os.path.join(TEMP_DIR, f"temp_config_{local_port}_{unique_id}.json")
    with open(config_filename, "w", encoding="utf-8") as f:
        json.dump(config, f)

    return config_filename


def verify_concurrent_https_mux(proxies, count=CONCURRENT_HTTPS_STREAMS):
    if count <= 1:
        return True

    def single_tls_probe(idx):
        if skip_current_range or exit_program:
            return False
        target = REAL_DELAY_URL if idx % 2 == 0 else FALLBACK_PING_URL
        try:
            r = requests.get(target, proxies=proxies, timeout=TIMEOUT_PING)
            ok = (r.status_code == 204)
            r.close()
            return ok
        except Exception:
            return False

    with concurrent.futures.ThreadPoolExecutor(max_workers=count) as pool:
        outcomes = list(pool.map(single_tls_probe, range(count)))
    return all(outcomes)


def test_ip(ip_address, test_mode, min_dl_mbps=MIN_DOWNLOAD_MBPS):
    global skip_current_range, exit_program

    if skip_current_range or exit_program:
        return None

    local_port = allocate_port()
    config_file = None
    xray_process = None
    session = None

    result = {
        "ip": ip_address,
        "status": "failed",
        "ping_ms": 0,
        "jitter_ms": 0,
        "ping_ok": 0,
        "ping_success": f"0/{PING_COUNT}",
        "https_mux_ok": 0,
        "download_mbps": 0.0,
        "upload_mbps": 0.0,
        "dl_latency_ms": 0,
        "ul_latency_ms": 0
    }

    try:
        config_file = generate_xray_config(ip_address, local_port)
        xray_process = subprocess.Popen(
            [XRAY_EXECUTABLE, "run", "-c", config_file],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL
        )
        register_process(xray_process)

        if not wait_for_port(local_port, xray_process):
            if skip_current_range or exit_program:
                return None
            return result

        proxies = {
            "http": f"socks5h://127.0.0.1:{local_port}",
            "https": f"socks5h://127.0.0.1:{local_port}"
        }

        session = requests.Session()
        session.proxies.update(proxies)

        try:
            warm_res = session.get(REAL_DELAY_URL, timeout=TIMEOUT_PING)
            if warm_res.status_code != 204:
                warm_res.close()
                return result
            warm_res.close()
        except Exception:
            return result

        if skip_current_range or exit_program:
            return None

        ping_times = []
        for _ in range(PING_COUNT):
            if skip_current_range or exit_program:
                return None
            try:
                start_time = time.time()
                res = session.get(REAL_DELAY_URL, timeout=TIMEOUT_PING)
                if res.status_code == 204:
                    ping_times.append((time.time() - start_time) * 1000)
                res.close()
            except Exception:
                pass
            time.sleep(0.1)

        if skip_current_range or exit_program:
            return None

        if ping_times:
            result["ping_ok"] = len(ping_times)
            result["ping_ms"] = round(sum(ping_times) / len(ping_times))
            result["jitter_ms"] = round(max(ping_times) - min(ping_times))
            result["ping_success"] = f"{len(ping_times)}/{PING_COUNT}"
        else:
            return result

        ping_stable = (
            len(ping_times) == PING_COUNT
            and result["ping_ms"] <= MAX_PING_MS
            and result["jitter_ms"] <= MAX_JITTER_MS
        )
        if not ping_stable:
            return result

        if not verify_concurrent_https_mux(proxies, CONCURRENT_HTTPS_STREAMS):
            return result
        result["https_mux_ok"] = 1

        if skip_current_range or exit_program:
            return None

        if test_mode == 1:
            result["status"] = "success"
            return result

        if test_mode in [2, 4]:
            try:
                start_time = time.time()
                with session.get(DOWNLOAD_URL, timeout=TIMEOUT_SPEED, stream=True) as res:
                    downloaded_bytes = 0
                    if res.status_code == 200:
                        for chunk in res.iter_content(chunk_size=16384):
                            if skip_current_range or exit_program:
                                return None
                            if chunk:
                                downloaded_bytes += len(chunk)
                            if downloaded_bytes >= DOWNLOAD_MAX_KB * 1024 or (time.time() - start_time > TIMEOUT_SPEED):
                                break

                dl_time = time.time() - start_time
                if dl_time > 0 and downloaded_bytes > 0:
                    result["download_mbps"] = round(((downloaded_bytes * 8) / 1000000) / dl_time, 2)
            except Exception:
                pass

        if skip_current_range or exit_program:
            return None

        if test_mode in [3, 4]:
            try:
                dummy_data = os.urandom(UPLOAD_MAX_KB * 1024)
                start_time = time.time()
                ul_res = session.post(UPLOAD_URL, data=dummy_data, timeout=TIMEOUT_SPEED)
                ul_time = time.time() - start_time
                if ul_time > 0 and ul_res.status_code == 200:
                    result["upload_mbps"] = round(((UPLOAD_MAX_KB * 1024 * 8) / 1000000) / ul_time, 2)
                ul_res.close()
            except Exception:
                pass

        if skip_current_range or exit_program:
            return None

        if test_mode == 5:
            try:
                start_time = time.time()
                with session.get(DOWNLOAD_URL, timeout=TIMEOUT_SPEED, stream=True) as res:
                    if res.status_code == 200:
                        result["dl_latency_ms"] = int((time.time() - start_time) * 1000)
            except Exception:
                pass

            if skip_current_range or exit_program:
                return None

            try:
                start_time = time.time()
                ul_res = session.post(UPLOAD_URL, data=b"0", timeout=TIMEOUT_SPEED)
                if ul_res.status_code == 200:
                    result["ul_latency_ms"] = int((time.time() - start_time) * 1000)
                ul_res.close()
            except Exception:
                pass

        if skip_current_range or exit_program:
            return None

        if test_mode == 2 and result["download_mbps"] >= min_dl_mbps:
            result["status"] = "success"
        elif test_mode == 3 and result["upload_mbps"] >= MIN_UPLOAD_MBPS:
            result["status"] = "success"
        elif (
            test_mode == 4
            and result["download_mbps"] >= min_dl_mbps
            and result["upload_mbps"] >= MIN_UPLOAD_MBPS
        ):
            result["status"] = "success"
        elif test_mode == 5 and result["dl_latency_ms"] > 0 and result["ul_latency_ms"] > 0:
            result["status"] = "success"

    except Exception:
        pass
    finally:
        if session:
            session.close()
        if xray_process:
            unregister_process(xray_process)
            try:
                xray_process.terminate()
                xray_process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                xray_process.kill()
                xray_process.wait()
            except Exception:
                pass
        if config_file and os.path.exists(config_file):
            try:
                os.remove(config_file)
            except OSError:
                pass
        release_port(local_port)

    return result


def load_raw_lines_from_file(filename):
    with open(filename, "r", encoding="utf-8") as f:
        return [line.strip() for line in f if line.strip() and not line.strip().startswith("#")]


def init_output_files():
    active_csv = CSV_OUTPUT_FILE
    try:
        with open(active_csv, "w", newline="", encoding="utf-8") as f:
            writer = csv.writer(f)
            writer.writerow(CSV_HEADERS)
    except PermissionError:
        timestamp = time.strftime("%Y%m%d_%H%M%S")
        active_csv = os.path.join(BASE_DIR, f"working_ips_{timestamp}.csv")
        print(f"[!] '{CSV_OUTPUT_FILE}' is locked. Saving results to '{active_csv}' instead.")
        with open(active_csv, "w", newline="", encoding="utf-8") as f:
            writer = csv.writer(f)
            writer.writerow(CSV_HEADERS)

    with open(CLEAN_IPS_FILE, "w", encoding="utf-8") as f:
        pass

    return active_csv


def append_result_to_files(res, test_mode, csv_file=CSV_OUTPUT_FILE):
    with open(csv_file, "a", newline="", encoding="utf-8") as f:
        writer = csv.writer(f)
        writer.writerow([
            res["ip"],
            res["ping_ms"],
            res["jitter_ms"],
            res["ping_ok"],
            PING_COUNT,
            res["https_mux_ok"],
            res["download_mbps"],
            res["upload_mbps"],
            res["dl_latency_ms"],
            res["ul_latency_ms"],
            test_mode
        ])

    with open(CLEAN_IPS_FILE, "a", encoding="utf-8") as f:
        f.write(f"{res['ip']}\n")


def sort_final_outputs(csv_file, test_mode):
    if not os.path.exists(csv_file):
        return
    try:
        with open(csv_file, "r", newline="", encoding="utf-8") as f:
            rows = list(csv.DictReader(f))
        if len(rows) <= 1:
            return

        if test_mode in (2, 4):
            rows.sort(
                key=lambda r: (
                    -float(r.get("upload_mbps", 0)),
                    -float(r.get("download_mbps", 0)),
                    int(r.get("jitter_ms", 99999)),
                    int(r.get("ping_ms", 99999))
                )
            )
        elif test_mode == 3:
            rows.sort(
                key=lambda r: (
                    -float(r.get("upload_mbps", 0)),
                    int(r.get("jitter_ms", 99999)),
                    int(r.get("ping_ms", 99999))
                )
            )
        else:
            rows.sort(
                key=lambda r: (
                    int(r.get("jitter_ms", 99999)),
                    int(r.get("ping_ms", 99999))
                )
            )

        with open(csv_file, "w", newline="", encoding="utf-8") as f:
            writer = csv.DictWriter(f, fieldnames=CSV_HEADERS)
            writer.writeheader()
            writer.writerows(rows)

        with open(CLEAN_IPS_FILE, "w", encoding="utf-8") as f:
            for r in rows:
                f.write(f"{r['ip']}\n")
    except Exception:
        pass


def print_table_header(test_mode):
    print("-" * 96)
    if test_mode == 1:
        print(f"{'IP ADDRESS':<16} | {'PING':<7} | {'JITTER':<7} | {'SUCC':<5} | {'HTTPS_MUX':<9} | {'STATUS'}")
    elif test_mode == 2:
        print(f"{'IP ADDRESS':<16} | {'DL(Mbps)':<10} | {'PING':<7} | {'JITTER':<7} | {'SUCC':<5} | {'STATUS'}")
    elif test_mode == 3:
        print(f"{'IP ADDRESS':<16} | {'UL(Mbps)':<10} | {'PING':<7} | {'JITTER':<7} | {'SUCC':<5} | {'STATUS'}")
    elif test_mode == 4:
        print(f"{'IP ADDRESS':<16} | {'DL/UL(Mbps)':<13} | {'PING':<7} | {'JITTER':<7} | {'SUCC':<5} | {'STATUS'}")
    elif test_mode == 5:
        print(f"{'IP ADDRESS':<16} | {'DL_LAT':<8} | {'UL_LAT':<8} | {'PING':<7} | {'JITTER':<7} | {'STATUS'}")
    print("-" * 96)


def print_result_row(res, test_mode):
    if test_mode == 1:
        mux_str = "PASS" if res["https_mux_ok"] else "FAIL"
        print(f"{res['ip']:<16} | {res['ping_ms']:<5}ms | {res['jitter_ms']:<5}ms | {res['ping_success']:<5} | {mux_str:<9} | {res['status']}")
    elif test_mode == 2:
        print(f"{res['ip']:<16} | {res['download_mbps']:<10} | {res['ping_ms']:<5}ms | {res['jitter_ms']:<5}ms | {res['ping_success']:<5} | {res['status']}")
    elif test_mode == 3:
        print(f"{res['ip']:<16} | {res['upload_mbps']:<10} | {res['ping_ms']:<5}ms | {res['jitter_ms']:<5}ms | {res['ping_success']:<5} | {res['status']}")
    elif test_mode == 4:
        speed_str = f"{res['download_mbps']}/{res['upload_mbps']}"
        print(f"{res['ip']:<16} | {speed_str:<13} | {res['ping_ms']:<5}ms | {res['jitter_ms']:<5}ms | {res['ping_success']:<5} | {res['status']}")
    elif test_mode == 5:
        print(f"{res['ip']:<16} | {res['dl_latency_ms']:<6}ms | {res['ul_latency_ms']:<6}ms | {res['ping_ms']:<5}ms | {res['jitter_ms']:<5}ms | {res['status']}")


def parse_scan_targets(raw_lines):
    scan_targets = []
    total_ips = 0
    single_ip_batch = []

    def flush_single_ips():
        nonlocal single_ip_batch
        if single_ip_batch:
            label = (
                single_ip_batch[0]
                if len(single_ip_batch) == 1
                else f"Single IPs batch ({len(single_ip_batch)} IPs)"
            )
            scan_targets.append((label, single_ip_batch))
            single_ip_batch = []

    for line in raw_lines:
        try:
            net = ipaddress.ip_network(line, strict=False)
            if net.num_addresses == 1:
                single_ip_batch.append(str(net.network_address))
                total_ips += 1
            else:
                flush_single_ips()
                ip_list = [str(ip) for ip in net.hosts()]
                if ip_list:
                    scan_targets.append((line, ip_list))
                    total_ips += len(ip_list)
        except ValueError:
            print(f"Warning: Invalid IP/range format -> {line}")

    flush_single_ips()
    return scan_targets, total_ips


def main():
    global skip_current_range, exit_program

    ips_file = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_IPS_FILE

    if not os.path.exists(XRAY_EXECUTABLE):
        print(f"Error: Xray core executable not found at {XRAY_EXECUTABLE}")
        return

    if not os.path.exists(ips_file):
        print(f"Error: {ips_file} file not found.")
        return

    raw_lines = load_raw_lines_from_file(ips_file)
    if not raw_lines:
        print(f"Error: {ips_file} is empty.")
        return

    print("Select Scan Mode:")
    print("1. HTTPS Real-Delay + Mux Concurrency Check (Fastest)")
    print("2. HTTPS Real-Delay + Mux + Download Speed Test")
    print("3. HTTPS Real-Delay + Mux + Upload Speed Test")
    print("4. HTTPS Real-Delay + Mux + Download & Upload Speed Test [Recommended]")
    print("5. Latency Only (DL/UL Latency without payload download/upload)")

    try:
        test_mode = int(input("Enter choice (1-5) [Default: 4]: ").strip() or 4)
        if test_mode not in [1, 2, 3, 4, 5]:
            test_mode = 4
    except ValueError:
        test_mode = 4

    baseline_dl_mbps = 0.0
    try:
        thread_input = input("Enter max threads (0 for Auto) [Default: 0]: ").strip() or "0"
        max_threads = int(thread_input)
        if max_threads <= 0:
            max_threads, baseline_dl_mbps = calculate_optimal_threads(test_mode)
    except ValueError:
        max_threads, baseline_dl_mbps = calculate_optimal_threads(test_mode)

    effective_min_dl = MIN_DOWNLOAD_MBPS
    if baseline_dl_mbps > 0:
        effective_min_dl = max(0.3, min(MIN_DOWNLOAD_MBPS, round(baseline_dl_mbps * 0.25, 2)))

    scan_targets, total_ips = parse_scan_targets(raw_lines)
    if not scan_targets:
        print(f"Error: No valid IPs or ranges found in {ips_file}.")
        return

    active_csv = init_output_files()

    print(f"\nLoaded {len(scan_targets)} target group(s) ({total_ips} total IPs) from {ips_file}.")
    print(f"Scan Mode: {test_mode} | Threads: {max_threads} | Mux: {'ON' if ENABLE_SCAN_MUX else 'OFF'} | HTTPS Streams: {CONCURRENT_HTTPS_STREAMS} | Temp: {TEMP_DIR}/")
    print(f"Filters: Max Ping <= {MAX_PING_MS}ms | Max Jitter <= {MAX_JITTER_MS}ms | Min DL >= {effective_min_dl} Mbps | Min UL >= {MIN_UPLOAD_MBPS} Mbps")
    print("Tip: Press Ctrl+C once to skip the current target/range, or twice to exit.")

    print_table_header(test_mode)

    found_count = 0
    skipped_count = 0
    total_targets = len(scan_targets)

    prepare_temp_dir()

    try:
        for idx, (target_label, ip_list) in enumerate(scan_targets, start=1):
            if exit_program:
                break

            skip_current_range = False
            print(f"\n>>> [{idx}/{total_targets}] Scanning: {target_label} ({len(ip_list)} IP(s))")

            workers = min(max_threads, len(ip_list))
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as executor:
                pending = {executor.submit(test_ip, ip, test_mode, effective_min_dl): ip for ip in ip_list}

                while pending:
                    if exit_program or skip_current_range:
                        for f in pending:
                            f.cancel()
                        terminate_active_processes()
                        break

                    done, pending = concurrent.futures.wait(
                        pending,
                        timeout=0.2,
                        return_when=concurrent.futures.FIRST_COMPLETED
                    )

                    for future in done:
                        if future.cancelled():
                            continue
                        res = future.result()
                        if res is None:
                            continue

                        print_result_row(res, test_mode)

                        if res["status"] == "success":
                            found_count += 1
                            append_result_to_files(res, test_mode, active_csv)

            if skip_current_range and not exit_program:
                skipped_count += 1
                print(f"[!] Skipped target: {target_label}")

    finally:
        terminate_active_processes()
        cleanup_temp_dir()
        sort_final_outputs(active_csv, test_mode)

    print("\n" + "-" * 96)
    print(f"Scan finished. Working IPs found: {found_count} | Skipped targets: {skipped_count}")
    print(f"Sorted CSV results saved to: {active_csv}")
    print(f"Sorted IP list saved to: {CLEAN_IPS_FILE}")


if __name__ == "__main__":
    main()
EOF

touch "${CONFIG_FILE}"
touch "${IPS_FILE}"

echo ""
echo "[*] Config setup (${CONFIG_FILE})"
read -r -p "    Do you want to paste your VLESS/SS configs or a subscription URL now? [y/N]: " PASTE_CHOICE < /dev/tty || PASTE_CHOICE="n"
if [[ "${PASTE_CHOICE,,}" == "y" || "${PASTE_CHOICE,,}" == "yes" ]]; then
    echo "    Paste your configs (one per line) or a subscription link (http:// or https://)."
    echo "    Press ENTER on an empty line (or Ctrl+D) when done:"
    TMP_RAW=$(mktemp)
    while IFS= read -r line < /dev/tty; do
        [[ -z "$line" ]] && break
        echo "$line" >> "${TMP_RAW}"
    done
    if [[ -s "${TMP_RAW}" ]]; then
        export PROXY_URL
        python3 - "${TMP_RAW}" "${CONFIG_FILE}" << 'PYEOF'
import base64
import os
import subprocess
import sys

raw_path, out_path = sys.argv[1], sys.argv[2]
proxy_url = os.environ.get("PROXY_URL", "")

def fetch_url(url):
    cmds = [
        ["curl", "-fsSL", "-A", "v2rayN/7.0", "--connect-timeout", "8", "--max-time", "25", url],
    ]
    if proxy_url:
        cmds.append(["curl", "-fsSL", "-A", "v2rayN/7.0", "-x", proxy_url, "--connect-timeout", "15", "--max-time", "45", url])
    for cmd in cmds:
        try:
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode == 0 and r.stdout.strip():
                return r.stdout.strip()
        except Exception:
            pass
    return ""

def try_decode_b64(text):
    t = "".join(text.split())
    if not t:
        return ""
    if "vless://" in text or "ss://" in text:
        return text
    t += "=" * ((4 - len(t) % 4) % 4)
    for decoder in (base64.b64decode, base64.urlsafe_b64decode):
        try:
            decoded = decoder(t).decode("utf-8", errors="ignore")
            if "vless://" in decoded or "ss://" in decoded:
                return decoded
        except Exception:
            pass
    return text

results = []
with open(raw_path, "r", encoding="utf-8") as f:
    lines = [l.strip() for l in f if l.strip()]

for line in lines:
    if line.startswith("http://") or line.startswith("https://"):
        print(f"    [*] Fetching subscription: {line}")
        body = fetch_url(line)
        if not body:
            print(f"    [!] Failed to fetch subscription: {line}")
            continue
        decoded = try_decode_b64(body)
        sub_count = 0
        for sub_line in decoded.splitlines():
            s = sub_line.strip()
            if s.startswith("vless://") or s.startswith("ss://"):
                results.append(s)
                sub_count += 1
        print(f"    [+] Decoded {sub_count} config(s) from subscription.")
    elif line.startswith("vless://") or line.startswith("ss://"):
        results.append(line)
    else:
        decoded = try_decode_b64(line)
        for sub_line in decoded.splitlines():
            s = sub_line.strip()
            if s.startswith("vless://") or s.startswith("ss://"):
                results.append(s)

if results:
    with open(out_path, "w", encoding="utf-8") as f:
        for r in results:
            f.write(r + "\n")
    print(f"    [+] Saved {len(results)} config(s) to {out_path}")
else:
    print("    [*] No valid VLESS/SS configs found. Keeping existing file.")
PYEOF
        rm -f "${TMP_RAW}"
    else
        rm -f "${TMP_RAW}"
        echo "    [*] No configs entered. Keeping existing file."
    fi
fi

cat << EOF > "${BIN_LINK}"
#!/usr/bin/env bash
case "\${1:-}" in
    uninstall|--uninstall|remove)
        ip netns del "${NS_NAME}" 2>/dev/null || true
        ip link del tun_vpn 2>/dev/null || true
        ip link del veth_h 2>/dev/null || true
        rm -rf "${INSTALL_DIR}" "${BIN_LINK}" "${SCAN_LINK}" "${TUN2SOCKS_BIN}" "/etc/netns/${NS_NAME}" /tmp/tun2socks* /tmp/xray* /tmp/speedtest.tgz
        echo "[+] vtest and cfscan completely uninstalled."
        exit 0
        ;;
    update|--update)
        echo "[*] Updating vtest and cfscan (preserving c4s.txt and ips.txt)..."
        if curl -fsSL --connect-timeout 8 -o /tmp/vtest_update.sh "${REPO_URL}"; then
            bash /tmp/vtest_update.sh
        else
            curl -fsSL -x "${PROXY_URL}" --connect-timeout 15 -o /tmp/vtest_update.sh "${REPO_URL}"
            bash /tmp/vtest_update.sh
        fi
        rm -f /tmp/vtest_update.sh
        exit 0
        ;;
    scan|cfscan|ip)
        shift
        python3 "${SCANNER_FILE}" "\$@"
        exit \$?
        ;;
    *)
        python3 "${TESTER_FILE}" "\$@"
        exit \$?
        ;;
esac
EOF
chmod +x "${BIN_LINK}"

cat << EOF > "${SCAN_LINK}"
#!/usr/bin/env bash
python3 "${SCANNER_FILE}" "\$@"
EOF
chmod +x "${SCAN_LINK}"

echo ""
echo "[+] Installation / Update completed successfully!"
echo "    - VLESS/SS configs:      ${CONFIG_FILE}"
echo "    - Cloudflare IPs file:   ${IPS_FILE}"
echo "    - Run VLESS/SS tester:   vtest"
echo "    - Run CF IP scanner:     cfscan   (or: vtest scan)"
echo "    - Update in place:       vtest update"
echo "    - Uninstall everything:  vtest uninstall"
