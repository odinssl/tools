#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="/opt/vless-speedtester"
CONFIG_FILE="${INSTALL_DIR}/c4s.txt"
TESTER_FILE="${INSTALL_DIR}/tester.py"
BIN_LINK="/usr/local/bin/vtest"
TUN2SOCKS_BIN="/usr/local/bin/tun2socks"
NS_NAME="vpntest"

if [[ $EUID -ne 0 ]]; then
    echo "[!] Please run as root."
    exit 1
fi

uninstall_all() {
    echo "[*] Uninstalling vtest and cleaning up all components..."
    ip netns del "${NS_NAME}" 2>/dev/null || true
    ip link del tun_vpn 2>/dev/null || true
    ip link del veth_h 2>/dev/null || true
    rm -rf "${INSTALL_DIR}" "${BIN_LINK}" "${TUN2SOCKS_BIN}" "/etc/netns/${NS_NAME}" /tmp/tun2socks* /tmp/xray*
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

echo "[*] Installing system dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y curl unzip iproute2 python3 ca-certificates

echo "[*] Preparing installation directory: ${INSTALL_DIR}"
mkdir -p "${INSTALL_DIR}"

echo "[*] Installing official Ookla speedtest CLI..."
if command -v snap >/dev/null 2>&1 && snap list speedtest >/dev/null 2>&1; then
    snap remove speedtest || true
fi

if ! command -v speedtest >/dev/null 2>&1 || [[ "$(command -v speedtest)" == *"/snap/"* ]] || speedtest --version 2>&1 | grep -qi "speedtest-cli"; then
    apt-get remove -y speedtest-cli 2>/dev/null || true
    rm -f /usr/bin/speedtest
    curl -fSL "https://install.speedtest.net/app/cli/ookla-speedtest-1.2.0-linux-${ST_ARCH}.tgz" | tar -xz -C /usr/local/bin speedtest
    chmod +x /usr/local/bin/speedtest
    hash -r
fi
echo "    [+] speedtest ready at: $(command -v speedtest)"

echo "[*] Installing tun2socks..."
rm -rf /tmp/tun2socks.zip /tmp/tun2socks_ext
curl -fSL --connect-timeout 15 --progress-bar -o /tmp/tun2socks.zip "https://github.com/xjasonlyu/tun2socks/releases/latest/download/tun2socks-${T2S_ARCH}.zip"
unzip -o /tmp/tun2socks.zip -d /tmp/tun2socks_ext >/dev/null
mv /tmp/tun2socks_ext/tun2socks-* "${TUN2SOCKS_BIN}"
chmod +x "${TUN2SOCKS_BIN}"
rm -rf /tmp/tun2socks.zip /tmp/tun2socks_ext
echo "    [+] tun2socks installed at: ${TUN2SOCKS_BIN}"

echo "[*] Installing Xray core..."
rm -f /tmp/xray.zip
curl -fSL --connect-timeout 15 --progress-bar -o /tmp/xray.zip "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-${XRAY_ARCH}.zip"
unzip -o /tmp/xray.zip -d "${INSTALL_DIR}" xray >/dev/null
chmod +x "${INSTALL_DIR}/xray"
rm -f /tmp/xray.zip
echo "    [+] Xray installed at: ${INSTALL_DIR}/xray"

echo "[*] Creating tester.py..."
cat << 'EOF' > "${TESTER_FILE}"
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


def parse_vless(url):
    try:
        parsed = urllib.parse.urlparse(url.strip())
        if parsed.scheme != "vless":
            return None

        uuid, netloc = parsed.netloc.split("@")
        address, port = netloc.split(":")
        qs = urllib.parse.parse_qs(parsed.query)

        alpn_raw = qs.get("alpn", ["http/1.1"])[0]
        return {
            "raw": url.strip(),
            "uuid": uuid,
            "address": address,
            "port": int(port),
            "encryption": qs.get("encryption", ["none"])[0],
            "security": qs.get("security", ["none"])[0],
            "sni": qs.get("sni", [""])[0],
            "alpn": alpn_raw.split(",") if alpn_raw else [],
            "type": qs.get("type", ["tcp"])[0],
            "headerType": qs.get("headerType", ["none"])[0],
            "host": qs.get("host", [""])[0],
            "path": urllib.parse.unquote(qs.get("path", ["/"])[0]),
            "fp": qs.get("fp", ["chrome"])[0],
            "name": urllib.parse.unquote(parsed.fragment) or address,
        }
    except Exception:
        return None


def generate_xray_config(vless_data, local_port):
    config = {
        "log": {"loglevel": "none"},
        "dns": {"servers": ["1.1.1.1", "8.8.8.8"]},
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
        "outbounds": [
            {
                "protocol": "vless",
                "settings": {
                    "vnext": [
                        {
                            "address": vless_data["address"],
                            "port": vless_data["port"],
                            "users": [
                                {
                                    "id": vless_data["uuid"],
                                    "encryption": vless_data["encryption"],
                                }
                            ],
                        }
                    ]
                },
                "streamSettings": {
                    "network": vless_data["type"],
                    "security": vless_data["security"],
                },
            }
        ],
    }

    stream_settings = config["outbounds"][0]["streamSettings"]

    if vless_data["security"] == "tls":
        stream_settings["tlsSettings"] = {
            "serverName": vless_data["sni"],
            "fingerprint": vless_data["fp"],
        }
        if vless_data["alpn"]:
            stream_settings["tlsSettings"]["alpn"] = vless_data["alpn"]

    if vless_data["type"] == "tcp" and vless_data["headerType"] == "http":
        hosts = [h.strip() for h in vless_data["host"].split(",") if h.strip()]
        stream_settings["tcpSettings"] = {
            "header": {
                "type": "http",
                "request": {
                    "version": "1.1",
                    "method": "GET",
                    "path": [vless_data["path"] or "/"],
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
    elif vless_data["type"] == "ws":
        stream_settings["wsSettings"] = {
            "path": vless_data["path"],
            "headers": {"Host": vless_data["host"]} if vless_data["host"] else {},
        }
    elif vless_data["type"] == "xhttp":
        stream_settings["xhttpSettings"] = {
            "path": vless_data["path"],
            "host": vless_data["host"] if vless_data["host"] else vless_data["sni"],
        }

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
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=SPEEDTEST_TIMEOUT)
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout).strip().replace("\n", " ")[:80]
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
            f.write("nameserver 10.200.200.1\n")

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
            parsed = parse_vless(line)
            if parsed:
                configs.append(parsed)
    return configs


def main():
    config_file = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_CONFIG_FILE
    if not os.path.exists(XRAY_EXECUTABLE):
        print(f"[!] Error: Xray core not found at {XRAY_EXECUTABLE}", flush=True)
        return

    configs = load_configs(config_file)
    if not configs:
        print(f"[!] No valid VLESS configs found in {config_file}", flush=True)
        return

    print(
        f"[*] Loaded {len(configs)} configs from {config_file} (Isolated NetNS + tun2socks + Ookla {SPEEDTEST_SERVER_ID})",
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

touch "${CONFIG_FILE}"

cat << EOF > "${BIN_LINK}"
#!/usr/bin/env bash
if [[ "\${1:-}" == "uninstall" || "\${1:-}" == "--uninstall" || "\${1:-}" == "remove" ]]; then
    ip netns del "${NS_NAME}" 2>/dev/null || true
    ip link del tun_vpn 2>/dev/null || true
    ip link del veth_h 2>/dev/null || true
    rm -rf "${INSTALL_DIR}" "${BIN_LINK}" "${TUN2SOCKS_BIN}" "/etc/netns/${NS_NAME}" /tmp/tun2socks* /tmp/xray*
    echo "[+] vtest completely uninstalled."
    exit 0
fi
python3 "${TESTER_FILE}" "\$@"
EOF
chmod +x "${BIN_LINK}"

echo ""
echo "[+] Installation completed successfully!"
echo "    - Put your VLESS links in: ${CONFIG_FILE}"
echo "    - Run tests:               vtest"
echo "    - Custom file:             vtest /path/to/file.txt"
echo "    - Custom Ookla server:     SPEEDTEST_SERVER_ID=44081 vtest"
echo "    - Uninstall everything:    vtest uninstall"
