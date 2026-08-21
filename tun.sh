#!/bin/bash

CYAN=$(tput setaf 6)
YELLOW=$(tput setaf 3)
GREEN=$(tput setaf 2)
RED=$(tput setaf 1)
RESET=$(tput sgr0)

if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}[!] Please run this script as root (sudo).${RESET}"
  exit 1
fi

echo -e "${CYAN}"
echo "===================================="
echo "          GitHub: Netplas"
echo " Tunnel v3 (God Mode + IP Updater)"
echo "===================================="
echo -e "${RESET}"

CURRENT_KERNEL=$(uname -r)

# 1. Brutal Purge of Broken Packages (Silent)
dpkg --remove --force-all amneziawg amneziawg-dkms amneziawg-tools > /dev/null 2>&1
rm -rf /var/lib/dkms/amneziawg /var/cache/apt/archives/amneziawg* > /dev/null 2>&1

# 2. Kernel Incompatibility Check
if [[ "$CURRENT_KERNEL" == "5.15.0-46-generic" || "$CURRENT_KERNEL" == *"5.15.0-46"* ]]; then
    echo -e "${RED}[!] Incompatible Kernel Detected: $CURRENT_KERNEL${RESET}"
    echo -e "${YELLOW}[*] AmneziaWG explicitly blocks this kernel version. Forcing kernel upgrade...${RESET}"
    
    read -p "SOCKS5 Proxy Address for Kernel Upgrade (Press Enter to skip): " PROXY_ADDR
    if [[ -n "$PROXY_ADDR" ]]; then
        export http_proxy="socks5h://${PROXY_ADDR}"
        export https_proxy="socks5h://${PROXY_ADDR}"
        echo "Acquire::http::Proxy \"socks5h://${PROXY_ADDR}\";" > /etc/apt/apt.conf.d/99temp-proxy
        echo "Acquire::https::Proxy \"socks5h://${PROXY_ADDR}\";" >> /etc/apt/apt.conf.d/99temp-proxy
    fi

    apt-get update -y
    apt-get install -f -y
    apt-get install -y linux-image-generic linux-headers-generic build-essential
    
    rm -f /etc/apt/apt.conf.d/99temp-proxy
    
    echo -e "${GREEN}[+] Kernel updated successfully!${RESET}"
    echo -e "${RED}==============================================================${RESET}"
    echo -e "${RED}[!] The server MUST reboot now to load the new kernel.${RESET}"
    echo -e "${RED}[!] Please run this script again after the server comes back online.${RESET}"
    echo -e "${RED}==============================================================${RESET}"
    sleep 5
    reboot
    exit 0
fi

# 3. Normal Proxy Prompt for Installation
echo -e "${YELLOW}[?] If you are on the IRAN server and need a proxy for installation, enter it below.${RESET}"
read -p "SOCKS5 Proxy Address (Press Enter to skip): " PROXY_ADDR

if [[ -n "$PROXY_ADDR" ]]; then
    export http_proxy="socks5h://${PROXY_ADDR}"
    export https_proxy="socks5h://${PROXY_ADDR}"
    export ALL_PROXY="socks5h://${PROXY_ADDR}"
    echo "Acquire::http::Proxy \"socks5h://${PROXY_ADDR}\";" > /etc/apt/apt.conf.d/99temp-proxy
    echo "Acquire::https::Proxy \"socks5h://${PROXY_ADDR}\";" >> /etc/apt/apt.conf.d/99temp-proxy
fi

# 4. Check and Install Dependencies
if ! command -v awg &> /dev/null || ! modprobe amneziawg &> /dev/null; then
    echo -e "${YELLOW}[*] Installing dependencies and kernel headers...${RESET}"
    apt-get update -y
    apt-get install -f -y
    apt-get install -y curl wget iptables software-properties-common iproute2 gnupg2 linux-headers-$(uname -r) build-essential
    
    if ! grep -q "^deb .*amnezia" /etc/apt/sources.list /etc/apt/sources.list.d/* 2>/dev/null; then
        add-apt-repository -y ppa:amnezia/ppa < /dev/null
    fi
    
    apt-get update -y
    apt-get install -y amneziawg amneziawg-tools

    if ! command -v awg &> /dev/null || ! modprobe amneziawg &> /dev/null; then
        echo -e "${RED}[!] Fatal Error: Could not compile AmneziaWG module. Network or Proxy issue.${RESET}"
        rm -f /etc/apt/apt.conf.d/99temp-proxy
        unset http_proxy https_proxy ALL_PROXY
        exit 1
    fi
    echo -e "${GREEN}[+] AmneziaWG successfully compiled and injected into Kernel!${RESET}"
fi

# 5. Remove Proxy
if [[ -n "$PROXY_ADDR" ]]; then
    rm -f /etc/apt/apt.conf.d/99temp-proxy
    unset http_proxy https_proxy ALL_PROXY
fi

# 6. Routing Config
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-awg-forward.conf
sysctl -p /etc/sysctl.d/99-awg-forward.conf > /dev/null

MAIN_INTERFACE=$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -1)
AWG_CONF_DIR="/etc/amnezia/amneziawg"
AWG_CONF_FILE="$AWG_CONF_DIR/awg0.conf"

echo ""
echo "Select an option:"
echo "1 - IRAN Server Configuration (New Setup)"
echo "2 - FOREIGN Server Configuration (New Setup)"
echo "3 - Uninstall & Remove Tunnel"
echo "4 - Update Remote Server IP (Without resetting keys)"
read -p "Enter your choice (1, 2, 3 or 4): " LOCATION

# ========== OPTION 3: UNINSTALL ==========
if [[ "$LOCATION" == "3" ]]; then
    echo -e "${RED}[*] Uninstalling and cleaning up AmneziaWG tunnel...${RESET}"
    if systemctl is-active --quiet awg-quick@awg0; then
        systemctl disable --now awg-quick@awg0
    elif ip link show awg0 &> /dev/null; then
        awg-quick down awg0 2>/dev/null
    fi
    rm -f $AWG_CONF_FILE /etc/sysctl.d/99-awg-forward.conf
    sysctl -w net.ipv4.ip_forward=0 > /dev/null
    echo -e "${GREEN}[+] Tunnel removed successfully!${RESET}"
    exit 0

# ========== OPTION 4: UPDATE IP ==========
elif [[ "$LOCATION" == "4" ]]; then
    if [[ ! -f "$AWG_CONF_FILE" ]]; then
        echo -e "${RED}[!] Configuration file not found! Please run setup (Option 1 or 2) first.${RESET}"
        exit 1
    fi
    echo -e "${YELLOW}[*] Updating Remote Server IP...${RESET}"
    read -p "Enter the NEW IP of the remote server: " NEW_IP
    read -p "Enter AmneziaWG Port (Default 51820): " AWG_PORT
    AWG_PORT=${AWG_PORT:-51820}

    # Replace the Endpoint line in the config file
    sed -i -E "s/^Endpoint = .*/Endpoint = $NEW_IP:$AWG_PORT/" "$AWG_CONF_FILE"
    
    systemctl restart awg-quick@awg0
    echo -e "${GREEN}[+] Configuration updated! Tunnel is now pointing to $NEW_IP:$AWG_PORT.${RESET}"
    exit 0
fi

# ========== OPTIONS 1 & 2: NEW SETUP ==========
PrivKey=$(awg genkey)
PubKey=$(echo "$PrivKey" | awg pubkey)
mkdir -p $AWG_CONF_DIR

if [[ "$LOCATION" == "1" ]]; then
    echo -e "${YELLOW}[*] Configuring IRAN server...${RESET}"
    read -p "Enter FOREIGN server IP: " IP_FOREIGN
    read -p "Enter AmneziaWG Port (Default 51820): " AWG_PORT
    AWG_PORT=${AWG_PORT:-51820}
    read -p "Enter FOREIGN server Public Key: " FOREIGN_PUBKEY

    cat <<EOF > $AWG_CONF_FILE
[Interface]
PrivateKey = $PrivKey
Address = 10.0.0.2/30
ListenPort = $AWG_PORT
Table = off
Jc = 6
Jmin = 40
Jmax = 800
S1 = 60
S2 = 90
H1 = 12345678
H2 = 87654321
H3 = 13579246
H4 = 24681357

PostUp = iptables -t nat -A PREROUTING -i $MAIN_INTERFACE -p tcp -m multiport ! --dports 22,80,10052 -j DNAT --to-destination 10.0.0.1; iptables -t nat -A PREROUTING -i $MAIN_INTERFACE -p udp -j DNAT --to-destination 10.0.0.1; iptables -t nat -A POSTROUTING -o awg0 -j MASQUERADE; iptables -t nat -A POSTROUTING -o $MAIN_INTERFACE -j MASQUERADE
PostDown = iptables -t nat -D PREROUTING -i $MAIN_INTERFACE -p tcp -m multiport ! --dports 22,80,10052 -j DNAT --to-destination 10.0.0.1; iptables -t nat -D PREROUTING -i $MAIN_INTERFACE -p udp -j DNAT --to-destination 10.0.0.1; iptables -t nat -D POSTROUTING -o awg0 -j MASQUERADE; iptables -t nat -D POSTROUTING -o $MAIN_INTERFACE -j MASQUERADE

[Peer]
PublicKey = $FOREIGN_PUBKEY
Endpoint = $IP_FOREIGN:$AWG_PORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

    systemctl enable --now awg-quick@awg0
    echo -e "${GREEN}[+] Iran server configured!${RESET}"
    echo -e "Your Iran Server Public Key: ${CYAN}$PubKey${RESET}"

elif [[ "$LOCATION" == "2" ]]; then
    echo -e "${YELLOW}[*] Configuring FOREIGN server...${RESET}"
    read -p "Enter IRAN server IP: " IP_IRAN
    read -p "Enter AmneziaWG Port (Default 51820): " AWG_PORT
    AWG_PORT=${AWG_PORT:-51820}
    
    echo -e "Your Foreign Server Public Key is: ${CYAN}$PubKey${RESET}"
    read -p "Press Enter after you have saved this key..."
    read -p "Enter IRAN server Public Key: " IRAN_PUBKEY

    cat <<EOF > $AWG_CONF_FILE
[Interface]
PrivateKey = $PrivKey
Address = 10.0.0.1/30
ListenPort = $AWG_PORT
Table = off
Jc = 6
Jmin = 40
Jmax = 800
S1 = 60
S2 = 90
H1 = 12345678
H2 = 87654321
H3 = 13579246
H4 = 24681357

PostUp = iptables -A FORWARD -i awg0 -j ACCEPT; iptables -A FORWARD -o awg0 -j ACCEPT; iptables -t nat -A POSTROUTING -o $MAIN_INTERFACE -j MASQUERADE
PostDown = iptables -D FORWARD -i awg0 -j ACCEPT; iptables -D FORWARD -o awg0 -j ACCEPT; iptables -t nat -D POSTROUTING -o $MAIN_INTERFACE -j MASQUERADE

[Peer]
PublicKey = $IRAN_PUBKEY
Endpoint = $IP_IRAN:$AWG_PORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

    systemctl enable --now awg-quick@awg0
    echo -e "${GREEN}[+] Foreign server configured!${RESET}"
else
    echo -e "${RED}[!] Invalid selection.${RESET}"
    exit 1
fi
