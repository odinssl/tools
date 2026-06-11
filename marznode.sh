#!/bin/bash

# توقف اسکریپت در صورت بروز هرگونه خطا
set -e

# --- دریافت ورودی‌ها ---
read -p "Enter service port [default: 59101]: " SERVICE_PORT
SERVICE_PORT=${SERVICE_PORT:-59101}

read -p "Enter XRAY version [default: 25.3.6]: " XRAY_VERSION
XRAY_VERSION=${XRAY_VERSION:-25.3.6}

read -p "Enter MarzNode project name [default: marznode]: " PROJECT_NAME
PROJECT_NAME=${PROJECT_NAME:-marznode}

# --- تعریف مسیرهای حیاتی ---
# مسیر اصلی فایل‌های دیتا و کانفیگ بر اساس نام پروژه
BASE_DIR="/var/lib/$PROJECT_NAME"
CERTS_DIR="$BASE_DIR/certs"
DATA_DIR="$BASE_DIR/data"
XRAY_BIN="$BASE_DIR/xray"
CONFIG_FILE="$BASE_DIR/xray_config.json"
INSTALL_DIR="$HOME/$PROJECT_NAME"

echo "===================================================="
echo "   MARZNODE INSTALLATION STARTED"
echo "   Project: $PROJECT_NAME"
echo "   Config Path: $CONFIG_FILE"
echo "===================================================="

echo "[+] Installing Docker..."
if ! command -v docker &> /dev/null; then
    curl -fsSL https://get.docker.com | sh
else
    echo "Docker is already installed."
fi

echo "[+] Preparing directory structure at $BASE_DIR..."
# حذف و ساخت مجدد دایرکتوری‌ها برای جلوگیری از تداخل
mkdir -p "$CERTS_DIR"
mkdir -p "$DATA_DIR"

# --- نوشتن سرتیفیکیت‌ها ---
echo "[+] Writing certificates..."
cat > "$CERTS_DIR/fullchain.pem" << 'EOF'
-----BEGIN CERTIFICATE-----
MIIEnDCCA4SgAwIBAgIUOHtHTZUJppakSxnX7kfS/cevQG8wDQYJKoZIhvcNAQEL
BQAwgYsxCzAJBgNVBAYTAlVTMRkwFwYDVQQKExBDbG91ZEZsYXJlLCBJbmMuMTQw
MgYDVQQLEytDbG91ZEZsYXJlIE9yaWdpbiBTU0wgQ2VydGlmaWNhdGUgQXV0aG9y
aXR5MRYwFAYDVQQHEw1TYW4gRnJhbmNpc2NvMRMwEQYDVQQIEwpDYWxpZm9ybmlh
MB4XDTI2MDYxMTA4NDcwMFoXDTQxMDYwNzA4NDcwMFowYjEZMBcGA1UEChMQQ2xv
dWRGbGFyZSwgSW5jLjEdMBsGA1UECxMUQ2xvdWRGbGFyZSBPcmlnaW4gQ0ExJjAk
BgNVBAMTHUNsb3VkRmxhcmUgT3JpZ2luIENlcnRpZmljYXRlMIIBIjANBgkqhkiG
9w0BAQEFAAOCAQ8AMIIBCgKCAQEAqXO9l2Shz7nSNOW4ww3gdDfnSMp0R5RPJ4Ms
SujI4mYh+lP/n28QjTEex+g4EeKCt9LPcTrv/p+xNb8r+M9pyXXZev6knlJlJMOb
yQochIz8ZimxXcjtl9kLY0bA39OsYauePb7/+z5jEmUTUWJSDsXM+77vNlECe2c5
tCWN/s2vOtTpIgpS70tJRb1BxPF6VB7m8gsMcpIPYbICt0uzk2x/OB0wPrd+fuB0
hU6lXtBF5em1tX3vq25ZtwQ+qKU2Cn/rIl+ZTkhHzERGdiSFVoXGHCS5UzU2LJjo
K0211GFWEihib/9SIEPCMIs1UCiQv6kXVy+zTCSwnBQa/+JVgwIDAQABo4IBHjCC
ARowDgYDVR0PAQH/BAQDAgWgMB0GA1UdJQQWMBQGCCsGAQUFBwMCBggrBgEFBQcD
ATAMBgNVHRMBAf8EAjAAMB0GA1UdDgQWBBSBC1JyV0EPzlGRyv7jW7+N0KpcUTAf
BgNVHSMEGDAWgBQk6FNXXXw0QIep65TbuuEWePwppDBABggrBgEFBQcBAQQ0MDIw
MAYIKwYBBQUHMAGGJGh0dHA6Ly9vY3NwLmNsb3VkZmxhcmUuY29tL29yaWdpbl9j
YTAfBgNVHREEGDAWggoqLjQwNTYudG9wggg0MDU2LnRvcDA4BgNVHR8EMTAvMC2g
K6AphidodHRwOi8vY3JsLmNsb3VkZmxhcmUuY29tL29yaWdpbl9jYS5jcmwwDQYJ
KoZIhvcNAQELBQADggEBAGP+UeGpV1CtOe3r+Aw4qrnmwTVEOC4cklrVHd02otQY
n9vEcZyC+Bvs5a1nmt4zLjzAY+5AESEothJQGcW6KwdWuK5e7wajRB7MOXYhJ8Nf
nvWAsSFfHErPS2I8JeleEA41y8O7x4phCKPMlxB1Wgrpvt8E9bHpgaEPXz0gGHMk
LnZs1wHKlqWXJ3V1+im7ZLu4R5OQHzsRuIefVm15Tniz94HD5zwXqvZkatWRFqRi
AkDOQwOpAFo7GijzueSraAbvpKMH0Js8d9FZIZgSNeudUeRkjOItpF7Rx/AX5oWH
D4ouzwrvHXBbl9jZS/ojzKO8730QE5gDYJSt5wOw13U=
-----END CERTIFICATE-----
EOF

cat > "$CERTS_DIR/key.pem" << 'EOF'
-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCpc72XZKHPudI0
5bjDDeB0N+dIynRHlE8ngyxK6MjiZiH6U/+fbxCNMR7H6DgR4oK30s9xOu/+n7E1
vyv4z2nJddl6/qSeUmUkw5vJChyEjPxmKbFdyO2X2QtjRsDf06xhq549vv/7PmMS
ZRNRYlIOxcz7vu82UQJ7Zzm0JY3+za861OkiClLvS0lFvUHE8XpUHubyCwxykg9h
sgK3S7OTbH84HTA+t35+4HSFTqVe0EXl6bW1fe+rblm3BD6opTYKf+siX5lOSEfM
REZ2JIVWhcYcJLlTNTYsmOgrTbXUYVYSKGJv/1IgQ8IwizVQKJC/qRdXL7NMJLCc
FBr/4lWDAgMBAAECggEAU4MaPkG3SbQP+Ef7Pg5Zv41JrGMy2ZArTpLkQmrljka9
mizJv56yLpO10toMwCu9NrFr0Sc13mx/nriACFjYjxRIwcg8A1ciR/MrlPIpyd3e
Cs+jfVAoYHz0ktHs/qLIwz4cd9vpNr6xfwBXe/WT8Xnko3GfXUqhiYX/N1yG1btl
lO5a9wCX6lQawrbI/fO9GAiaWEmWrLFfqbLqw/X6Oa6Adlba4xZAA4gv2PhH/1L1
VG0vOR8bZW1TAsUOq/9W74pkCoOBNqpn1o+g3rKZoyKazNLgxfCWAQ3R2ULMxSKD
1c+NH8YV93iyiizTBeBzp+RY+d5Uw+MUP7Dc1GoqwQKBgQDZRwFX5GWLRb0YqI0d
Ej+vFPPCNY/b7c7kQyVnnIlle5gRNUGBqJyzETp16cFCDg+VLKx2Lol7NZ6O/NsZ
lcgHBH3Y+uROAzkzZQGETWqmiTN9JM6funH3vB1p2s537F/RJA1S1DbYo4ACKe39
gad3Ixj5H+ftUEP/u10ZTOkeIQKBgQDHpsVbYZVZSUlqcXDCCbk2VgFtH++7nd0L
N4LopR3E2aUgZs9GrX43hB/ysZXcbU1i73LYnUOJLquvjmq6fjyUssqBZUSXZ5hm
jE+URfH9w0sOnKqFu1c4wFyHDFYzd+QnZLrvh5gUsFFQtP1p4JBSUaekrYZqPUin
iPEtzgZXIwKBgAq6etKAMJNj6iZhjDY3RHW8rxyT0Hqnj2Ot/RbUn+Qm6idPXeCt
Fq+w1hYkaKp+Tz6qagmb2qX+y8l7qsXko2/VRPGF0egYOKbVAfIqcG2wsJ4pRxqT
9jSpUTp8110Mit6kzROd7udbi2KP93RhBofXb9A9RxJsuC7UbZBmP8yBAoGAUJuI
uyhfADmSpqM+f1klqkZ3NPPb+sf14v16oStpJX0qKjbYIRUTDJ8PtxD0DJck03kR
yVtVVSG+t5asiLdHBlJZaHzWgLqW0XB9AMRsu6QJvdCLGItW39bqhKv6cbVKLI2C
3ArG4DN/4THxzrmYC2RkZxyYVHSBzQKBPZkc/jkCgYEAhezoi8zsApp1qakIl87k
4wrwE0L8mOw5u5tq5BVCFRVwRqDECiZvqAS11xXhHQthSxZy90qtIcx0C401pLxx
IzSmaXclwW0KqYO4mkwHciRchpowJXFIRD3G5CxMOvFppeYMwtq8kT/ixdcLaKlC
/1RUBOYO+ZGHSlJ01QOAK/U=
-----END PRIVATE KEY-----
EOF

cat > "$BASE_DIR/client.pem" << 'EOF'
-----BEGIN CERTIFICATE-----
MIIEnDCCAoQCAQAwDQYJKoZIhvcNAQENBQAwEzERMA8GA1UEAwwIR296YXJnYWgw
IBcNMjUwMjI0MTczNzMwWhgPMjEyNTAxMzExNzM3MzBaMBMxETAPBgNVBAMMCEdv
emFyZ2FoMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEA2XKY68YElXG1
540Hyj7MVt5WJ5/mWdBD4vISX0/GWr0XkKpLTw8l/jeMSZdtVt76PJlAXajeKq6/
BXiWT2jPUoEtEhHoxNxSHwhRqkcC8EBgPwmyxiPTGs4JVX1n2IKekR2Tb3KFUHBj
ldz2uNrklpiO/mTDvEf5qeLze2/dBnyuZT45KpF/HFQB5KJYcOeStL0n5kThLsvk
lyLEnCDP6ma2zGgfLKldcCjM2w55CGH0Ngnmf3+YZEiwjih98bB9EDqFe+f3FL35
AjMlvOhH0xuiVFs2ujr72eC1CRGQYUB1BddUUFzKDSxRP+XUF74WdlNJcrVYe/XJ
/omFkSMek1sMJQDDCsqMO0Fu/UeyYOP/BVtdAmcYj3xFzGtOMu9eHSjHbG23W1sg
mwZ24acv7wzKW9JStu563Gc5DFQh29801ySCwZJ3vb0Hn7jdG8Xl5DlOKv7GJpO8
z/UttAbdhLiPTj/dg1TXB/1bZQbV1J4YSNklk9jRjgX5JJ1dGmygsTT8oi3Mvab0
VlMF5C/NvRRS5yCcPeLWKr/KVPq3K9SsiZ5j174RT3IJF8Zj2XSOY7onGq8XThQj
3Z4qgQXmDvy/vPtI3Z6u9s8J3tHWLQqqVKRDALL1u23+fuo50yAc5bLLN846pU5M
+5lAnMsPalOI/AII13D/JkEFiJRIN6MCAwEAATANBgkqhkiG9w0BAQ0FAAOCAgEA
DZOGa36Qzw+tHd1jxg8D/hp9CX4c6VFeWCOZBgQEVuO0NOutzcBJbJ1Oxyx0jdAn
irVFEvWldSVL3nr0siwe9HZRgGFNFqqNR30AtanR67TvjTpWuXYB50UOu1T3O6Qd
8rqquvm0gKDDQXsVJGjTE3Ifft12kP8MwyUAiDCBgSrqeWZn/E9MdEsZzW8m7L6m
/42nA1c1CsOfPXoOr2Nj00Lnvqf63HtMUYPb36SAaQaWDqOeReLy/7+tdheHPLgI
q0LTxxYqqZVbvWPkz9deRkNOtBO2LtG+Ev9FoFh9JMARhAkhWY9q1iD1JNuRHC0F
WTFHRGnNqAdPS+TWHdopgOwT3EE2EN245enHo2ekB9Y1JaRIYyV1f1pPRtCS8ciq
N9vEJhpkaCH66Ue4kXW2dLwy0nTW8pmCSEBA/pnHcXWBBGmejLsw4sJhhGnPBwTH
QPiIMac7/vR08P8Akf8VXVDUBUo4Df+3fTLt6ztFQInC4An6Nk6WREkGrAJZ3H41
o9aMSncMP+RCQvR3YmcrvkxSR6/0ONLqwqg24TpNwjep3utgGDIG+P8yrtmKCU26
inUT+ZqP+z4zp653zrklVb0LT1hNe7nFtEQ+bA/hNuXEVpimKdzNEQw4yTTEX0+d
PUxV2UWCo6B4ewcKMtECSzoumBlnR355b/4Q6n5STnw=
-----END CERTIFICATE-----
EOF

# --- دانلود کانفیگ اولیه ---
echo "[+] Downloading initial config..."
curl -L https://github.com/marzneshin/marznode/raw/master/xray_config.json > "$CONFIG_FILE"

# --- کلون کردن ریپو و مدیریت فایل‌های داکر ---
echo "[+] Preparing project directory at: $INSTALL_DIR"
if [ -d "$INSTALL_DIR" ]; then
    echo "Directory '$INSTALL_DIR' already exists. Cleaning up..."
    rm -rf "$INSTALL_DIR"
fi

git clone https://github.com/marzneshin/marznode "$INSTALL_DIR"
cd "$INSTALL_DIR"
COMPOSE_FILE="$INSTALL_DIR/compose.yml"

echo "[+] Configuring docker-compose.yml..."
# تزریق متغیرها
sed -i "/^\s*environment:/a \ \ \ \ \ \ SERVICE_PORT: \"$SERVICE_PORT\"\n\ \ \ \ \ \ INSECURE: \"True\"\n\ \ \ \ \ \ XRAY_RESTART_ON_FAILURE: \"True\"\n\ \ \ \ \ \ XRAY_RESTART_ON_FAILURE_INTERVAL: \"5\"" "$COMPOSE_FILE"

# تغییر حیاتی: تغییر مسیر ولوم‌ها به مسیر پروژه فعلی
# این دستور باعث می‌شود داکر فایل‌های کانفیگ را از پوشه پروژه جدید بخواند
sed -i "s|/var/lib/marznode|$BASE_DIR|g" "$COMPOSE_FILE"

echo "[+] Starting MarzNode container ($PROJECT_NAME)..."
docker compose -f "$COMPOSE_FILE" -p "$PROJECT_NAME" up -d
cd "$HOME"

# --- نصب WARP (اختیاری) ---
read -p "Do you want to install and configure WARP? [y/N]: " INSTALL_WARP
if [[ "$INSTALL_WARP" =~ ^[Yy]$ ]]; then
  echo "[+] Installing and configuring wgcf..."
  if [ ! -f /usr/bin/wgcf ]; then
      wget https://github.com/ViRb3/wgcf/releases/download/v2.2.27/wgcf_2.2.27_linux_amd64
      chmod +x wgcf_2.2.27_linux_amd64
      mv wgcf_2.2.27_linux_amd64 /usr/bin/wgcf
  fi
  
  wgcf register --accept-tos || true
  wgcf generate

  apt update && apt install -y wireguard-dkms wireguard-tools resolvconf
  sed -i '/MTU = 1280/a Table = off' wgcf-profile.conf
  mkdir -p /etc/wireguard
  cp wgcf-profile.conf /etc/wireguard/warp.conf
  systemctl enable --now wg-quick@warp
else
  echo "[!] Skipping WARP installation."
fi

echo "[+] Configuring Docker DNS..."
echo '{"dns": ["1.1.1.1", "1.0.0.1"]}' > /etc/docker/daemon.json
systemctl restart docker
docker restart "$PROJECT_NAME-marznode-1"

# --- آپدیت هسته Xray ---
echo "[+] Updating Xray binary to $XRAY_VERSION..."

# توقف کانتینر برای جلوگیری از ارور Text file busy
cd "$INSTALL_DIR"
docker compose -f "$COMPOSE_FILE" -p "$PROJECT_NAME" stop

XRAY_ZIP="Xray-linux-64.zip"
XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/$XRAY_ZIP"

mkdir -p "$DATA_DIR"
cd "$DATA_DIR"
apt update && apt install -y unzip wget
wget -O "$XRAY_ZIP" "$XRAY_URL"
unzip -o "$XRAY_ZIP"
rm "$XRAY_ZIP"
cp "$DATA_DIR/xray" "$XRAY_BIN"
chmod +x "$XRAY_BIN"

# تنظیم مجدد فایل کامپوز برای باینری جدید
sed -i '/XRAY_EXECUTABLE_PATH:/d' "$COMPOSE_FILE"
sed -i '/XRAY_ASSETS_PATH:/d' "$COMPOSE_FILE"

# استفاده از awk برای جایگذاری دقیق مسیرها
awk -v binary="$XRAY_BIN" -v assets="$DATA_DIR" '
/environment:/ {
  print;
  print "      XRAY_EXECUTABLE_PATH: \"" binary "\"";
  print "      XRAY_ASSETS_PATH: \"" assets "\"";
  next
}
{ print }
' "$COMPOSE_FILE" > "${COMPOSE_FILE}.tmp" && mv "${COMPOSE_FILE}.tmp" "$COMPOSE_FILE"

echo "[+] Starting container with new Xray binary..."
cd "$INSTALL_DIR"
docker compose -f "$COMPOSE_FILE" -p "$PROJECT_NAME" up -d
cd "$HOME"

# --- بهینه‌سازی شبکه ---
echo "[+] Applying BBR..."
apt-get -o Acquire::ForceIPv4=true update
apt-get -o Acquire::ForceIPv4=true install -y sudo curl jq
bash <(curl -Ls --ipv4 https://raw.githubusercontent.com/develfishere/Linux_NetworkOptimizer/main/bbr.sh)

# --- تولید و تزریق کلیدها ---
echo "[+] Waiting for Xray to initialize..."
sleep 5

echo "[+] Generating Reality keys..."
KEYS=$(docker exec "$PROJECT_NAME-marznode-1" xray x25519)

# استخراج دقیق کلیدها
PRIVATE_KEY=$(echo "$KEYS" | grep 'Private key:' | awk '{print $3}')
PUBLIC_KEY=$(echo "$KEYS" | grep 'Public key:' | awk '{print $3}')
SHORT_ID=$(openssl rand -hex 8)

# بررسی اینکه کلیدها خالی نباشند
if [ -z "$PRIVATE_KEY" ]; then
    echo "❌ Error: Failed to generate Private Key. Container might not be running correctly."
    exit 1
fi

echo "----------------------------------------"
echo "🔑 Public Key: $PUBLIC_KEY"
echo "🔑 Private Key: $PRIVATE_KEY"
echo "🔒 Short ID: $SHORT_ID"
echo "----------------------------------------"

echo "[+] Overwriting config at: $CONFIG_FILE"

# بازنویسی کامل فایل کانفیگ
cat > "$CONFIG_FILE" <<EOF
{
    "log": {
        "loglevel": "warning"
    },
    "dns": {
        "servers": [
            "https+local://1.1.1.1/dns-query",
            "https+local://1.0.0.1/dns-query"
        ]
    },
    "routing": {
        "domainStrategy": "IPIfNonMatch",
        "rules": [
            {
                "type": "field",
                "outboundTag": "warp",
                "ip": [
                    "geoip:ir"
                ]
            },
            {
                "type": "field",
                "outboundTag": "warp",
                "domain": [
                    "domain:0g.ai",
                    "domain:9anime.me",
                    "domain:adbtc.top",
                    "domain:adobe.com",
                    "domain:ai.com",
                    "domain:alfafrens.com",
                    "domain:alldatasheet.com",
                    "domain:alliedmods.net",
                    "domain:allora.network",
                    "domain:angle.money",
                    "domain:app-measurment.com",
                    "domain:aptosfoundation.org",
                    "domain:axieinfinity.com",
                    "domain:babylonchain.io",
                    "domain:battle.net",
                    "domain:beamable.network",
                    "domain:behance.net",
                    "domain:berachain.com",
                    "domain:binance.org",
                    "domain:bitavatar.io",
                    "domain:bscscan.com",
                    "domain:caldera.dev",
                    "domain:caldera.xyz",
                    "domain:chainbase.com",
                    "domain:civic.com",
                    "domain:clubhouse.com",
                    "domain:clutchplay.ai",
                    "domain:codefi.network",
                    "domain:coingecko.com",
                    "domain:cookie.community",
                    "domain:cryptocompare.com",
                    "domain:dcounter.space",
                    "domain:defisaver.com",
                    "domain:developer.mozilla.org",
                    "domain:dimension.xyz",
                    "domain:drip.haus",
                    "domain:eclipse.xyz",
                    "domain:eigenfoundation.org",
                    "domain:ethermail.io",
                    "domain:etherpillar.org",
                    "domain:etherscan.io",
                    "domain:evolution-x.org",
                    "domain:flaticon.com",
                    "domain:flutter.dev",
                    "domain:freepik.com",
                    "domain:galaxy.eco",
                    "domain:gamebanana.com",
                    "domain:gamic.app",
                    "domain:getgrass.io",
                    "domain:giglio.com",
                    "domain:gitcoin.co",
                    "domain:gleam.io",
                    "domain:gmx.io",
                    "domain:guild.xyz",
                    "domain:gv2.com",
                    "domain:herokuapp.com",
                    "domain:homedepot.com",
                    "domain:illuvium.io",
                    "domain:immutable.com",
                    "domain:infura.io",
                    "domain:initia.xyz",
                    "domain:instagram.com",
                    "domain:intract.io",
                    "domain:iog.net",
                    "domain:ip.gs",
                    "domain:ipinfo.io",
                    "domain:iq.space",
                    "domain:jumper.exchange",
                    "domain:kenvyra.xyz",
                    "domain:kinto.xyz",
                    "domain:kmplayer.com",
                    "domain:lagrangefoundation.org",
                    "domain:layer3.xyz",
                    "domain:layeredge.foundation",
                    "domain:livechart.me",
                    "domain:lookmovie2.to",
                    "domain:lumoz.org",
                    "domain:mantra.zone",
                    "domain:metamask.io",
                    "domain:mintpad.co",
                    "domain:mql5.com",
                    "domain:myanimelist.net",
                    "domain:myshell.ai",
                    "domain:namada.net",
                    "domain:nfprompt.io",
                    "domain:nillion.com",
                    "domain:ntp.org",
                    "domain:nubit.org",
                    "domain:okx.com",
                    "domain:omegle.com",
                    "domain:openai.com",
                    "domain:openledger.xyz",
                    "domain:over.network",
                    "domain:pagespeed.web.dev",
                    "domain:passport.gitcoin.co",
                    "domain:pixelexperience.org",
                    "domain:pixelos.net",
                    "domain:plumenetwork.xyz",
                    "domain:polygon-rpc.com",
                    "domain:qna3.ai",
                    "domain:remini.com",
                    "domain:saharalabs.ai",
                    "domain:sandbox.game",
                    "domain:segment.io",
                    "domain:sending.me",
                    "domain:signetfaucet.com",
                    "domain:snapchat.com",
                    "domain:sonic.game",
                    "domain:sonorus.network",
                    "domain:sourcemod.net",
                    "domain:spark-os.live",
                    "domain:spectrallabs.xyz",
                    "domain:spotify.com",
                    "domain:story.foundation",
                    "domain:sunriselayer.io",
                    "domain:superrare.com",
                    "domain:synonai.net",
                    "domain:thadfiscella.com",
                    "domain:theblock.co",
                    "domain:tiktok.com",
                    "domain:trustalabs.ai",
                    "domain:tunetank.com",
                    "domain:unity3d.com",
                    "domain:universalx.app",
                    "domain:venom.network",
                    "domain:viem.sh",
                    "domain:walletconnect.com",
                    "domain:walrus.site",
                    "domain:warpcast.com",
                    "domain:xally.ai",
                    "domain:xda-developers.com",
                    "domain:yooldo.gg",
                    "domain:zkbridge.com",
                    "domain:zknation.io",
                    "domain:zksync.io",
                    "domain:zora.co",
                    "domain:zora.energy",
                    "geosite:bytedance",
                    "geosite:google",
                    "geosite:netflix",
                    "geosite:nvidia",
                    "geosite:openai",
                    "geosite:reddit",
                    "geosite:spotify",
                    "geosite:tiktok",
                    "geosite:unity",
                    "tld-ir"
                ]
            },
            {
                "type": "field",
                "ip": [
                    "geoip:private"
                ],
                "outboundTag": "block"
            }
        ]
    },
    "inbounds": [
        {
            "tag": "C1",
            "listen": "0.0.0.0",
            "port": 6690,
            "protocol": "vless",
            "settings": {
                "clients": [],
                "decryption": "none"
            },
            "streamSettings": {
                "network": "tcp",
                "tcpSettings": {},
                "security": "reality",
                "realitySettings": {
                    "show": false,
                    "dest": "mdundo.com:443",
                    "xver": 0,
                    "serverNames": [
                        "refersion.com"
                    ],
                    "privateKey": "$PRIVATE_KEY",
                    "publicKey": "$PUBLIC_KEY",
                    "shortIds": [
                        "$SHORT_ID"
                    ]
                }
            },
            "sniffing": {
                "enabled": false,
                "destOverride": [
                    "http",
                    "tls"
                ]
            }
        },
                {
            "tag": "C11",
            "listen": "0.0.0.0",
            "port": 30678,
            "protocol": "vless",
            "settings": {
                "clients": [],
                "decryption": "none"
            },
            "streamSettings": {
                "network": "grpc",
                "grpcSettings": {
                    "serviceName": ""
                },
                "security": "reality",
                "realitySettings": {
                    "show": false,
                    "dest": "yahoo.com:443",
                    "xver": 0,
                    "serverNames": [
                        "yahoo.com"
                    ],
                    "privateKey": "$PRIVATE_KEY",
                    "publicKey": "$PUBLIC_KEY",
                    "shortIds": [
                        "$SHORT_ID"
                    ]
                }
            },
            "sniffing": {
                "enabled": false,
                "destOverride": [
                    "http",
                    "tls"
                ]
            }
        },
                {
            "tag": "fastlyyyy",
            "listen": "0.0.0.0",
            "port": 80,
            "protocol": "vless",
            "settings": {
                "clients": [],
                "decryption": "none",
                "fallbacks": []
            },
            "streamSettings": {
                "network": "xhttp",
                "security": "none",
                "xhttpSettings": {
                    "path": "/",
                    "host": "",
                    "headers": {},
                    "scMaxBufferedPosts": 30,
                    "scMaxEachPostBytes": "1000000",
                    "noSSEHeader": false,
                    "xPaddingBytes": "100-1000",
                    "mode": "auto"
                }
            },
            "sniffing": {
                "enabled": false,
                "destOverride": [
                    "http",
                    "tls",
                    "quic",
                    "fakedns"
                ],
                "metadataOnly": false,
                "routeOnly": false
            }
        },
        {
            "tag": "C4",
            "listen": "0.0.0.0",
            "port": 443,
            "protocol": "vless",
            "settings": {
                "clients": [],
                "decryption": "none"
            },
            "streamSettings": {
                "network": "ws",
                "wsSettings": {
                    "path": "/odin-ssl/"
                },
                "security": "tls",
                "tlsSettings": {
                    "serverName": "",
                    "certificates": [
                        {
                            "ocspStapling": 3600,
                            "certificateFile": "/var/lib/marznode/certs/fullchain.pem",
                            "keyFile": "/var/lib/marznode/certs/key.pem"
                        }
                    ],
                    "minVersion": "1.1",
                    "cipherSuites": "TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256:TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256:TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384:TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384:TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256:TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"
                }
            },
            "sniffing": {
                "enabled": false,
                "destOverride": [
                    "http",
                    "tls"
                ]
            }
        },
        {
            "tag": "C3",
            "listen": "0.0.0.0",
            "port": 9000,
            "protocol": "vless",
            "settings": {
                "clients": [],
                "decryption": "none"
            },
            "streamSettings": {
                "network": "tcp",
                "tcpSettings": {
                    "header": {
                        "request": {
                            "method": "GET",
                            "path": [
                                "/"
                            ],
                            "headers": {
                                "Host": [
                                    "fast.com"
                                ]
                            }
                        },
                        "response": {},
                        "type": "http"
                    }
                },
                "security": "none"
            }
        }
        ],
    "outbounds": [
        {
            "protocol": "freedom",
            "tag": "direct"
        },
        {
            "tag": "warp",
            "protocol": "freedom",
            "streamSettings": {
                "sockopt": {
                    "tcpFastOpen": true,
                    "interface": "warp"
                }
            }
        },
        {
            "protocol": "blackhole",
            "tag": "block"
        }
    ]
}
EOF

echo "[+] Applying new config (Restarting Container)..."
docker restart "$PROJECT_NAME-marznode-1"

echo ""
echo "===================================================="
echo "✅ INSTALLATION SUCCESSFUL"
echo "===================================================="
echo "Project Name: $PROJECT_NAME"
echo "Config File:  $CONFIG_FILE"
echo "===================================================="
