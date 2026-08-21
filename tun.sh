#!/bin/bash

CYAN=$(tput setaf 6)
YELLOW=$(tput setaf 3)
GREEN=$(tput setaf 2)
RED=$(tput setaf 1)
RESET=$(tput sgr0)

# Check for root privileges
if [ "$EUID" -ne 0 ]; then
  echo -e "${RED}[!] Please run this script as root (sudo).${RESET}"
  exit 1
fi

echo -e "${CYAN}"
echo "===================================="
echo "          GitHub: Netplas"
echo "  Tunnel v3 (Ultimate Auto-Fix)"
echo "===================================="
echo -e "${RESET}"

# Ask for Proxy
echo -e "${YELLOW}[?] If you are on the IRAN server and need a proxy for installation, enter it below.${RESET}"
echo -e "${YELLOW}Examples: 127.0.0.1:1080 or user:pass@127.0.0.1:1080${RESET}"
read -p "SOCKS5 Proxy Address (Press Enter to skip): " PROXY_ADDR

if [[ -n "$PROXY_ADDR" ]]; then
    echo -e "${GREEN}[*] Setting up temporary proxy for installation...${RESET}"
    export http_proxy="socks5h://${PROXY_ADDR}"
    export https_proxy="socks5h://${PROXY_ADDR}"
    export ALL_PROXY="socks5h://${PROXY_ADDR}"
    
    echo "Acquire::http::Proxy \"socks5h://${PROXY_ADDR}\";" > /etc/apt/apt.conf.d/99temp-proxy
    echo "Acquire::https::Proxy \"socks5h://${PROXY_ADDR}\";" >> /etc/apt/apt.conf.d/99temp-proxy
fi

# Advanced Dependency & DKMS Check
if ! command -v awg &> /dev/null || ! modprobe amneziawg &> /dev/null; then
    echo -e "${YELLOW}[*] Missing dependencies or kernel module. Starting Auto-Fix process...${RESET}"
    
    # Fix broken installs first
    dpkg --configure -a > /dev/null 2>&1
    apt-get install -f -y > /dev/null 2>&1

    apt-get update
    apt-get install -y curl wget iptables software-properties-common iproute2 gnupg2 linux-headers-$(uname -r)
    
    if ! grep -q "^deb .*amnezia" /etc/apt/sources.list /etc/apt/sources.list.d/* 2>/dev/null; then
        add-apt-repository -y ppa:amnezia/ppa < /dev/null
    fi
    
    apt-get update
    apt-get install -y amneziawg amneziawg-tools
    
    # Force rebuild DKMS if module still fails to load
    if ! modprobe amneziawg &> /dev/null; then
        echo -e "${YELLOW}[*] Kernel module not found. Forcing DKMS rebuild...${RESET}"
        apt-get install --reinstall -y amneziawg-dkms amneziawg
    fi

    if ! command -v awg &> /dev/null || ! modprobe amneziawg &> /dev/null; then
        echo -e "${RED}[!] Critical Error: Failed to install or load AmneziaWG module. Check proxy/network.${RESET}"
        # Cleanup before exit
        rm -f /etc/apt/apt.conf.d/99temp-proxy
        unset http_proxy https_proxy ALL_PROXY
        exit 1
    fi
    echo -e "${GREEN}[+] AmneziaWG and Kernel modules are successfully installed and loaded!${RESET}"
fi

# Cleanup Proxy after successful installation
if [[ -n "$PROXY_ADDR" ]]; then
    echo -e "${GREEN}[*] Removing temporary installation proxy...${RESET}"
    rm -f /etc/apt/apt.conf.d/99temp-proxy
    unset http_proxy https_proxy ALL_PROXY
fi

# Enable IP Forwarding Permanently
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-awg-forward.conf
sysctl -p /etc/sysctl.d/99-awg-forward.conf > /dev/null

# Get Main Interface Dynamically
MAIN_INTERFACE=$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -1)
AWG_CONF_DIR="/etc/amnezia/amneziawg"
AWG_CONF_FILE="$AWG_CONF_DIR/awg0.conf"

echo ""
echo "Select an option:"
echo "1 - IRAN Server Configuration"
echo "2 - FOREIGN Server Configuration"
echo "3 - Uninstall & Remove Tunnel"
read -p "Enter your choice (1, 2 or 3): " LOCATION

if [[ "$LOCATION" == "3" ]]; then
    echo -e "${RED}[*] Uninstalling and cleaning up AmneziaWG tunnel...${RESET}"
    if systemctl is-active --quiet awg-quick@awg0; then
        systemctl disable --now awg-quick@awg0
    elif ip link show awg0 &> /dev/null; then
        awg-quick down awg0 2>/dev/null
    fi
    
    rm -f $AWG_CONF_FILE
    rm -f /etc/sysctl.d/99-awg-forward.conf
    sysctl -w net.ipv4.ip_forward=0 > /dev/null
    
    echo -e "${GREEN}[+] Tunnel and all configurations removed successfully!${RESET}"
    exit 0
fi

read -p "Enter IRAN server IP: " IP_IRAN
read -p "Enter FOREIGN server IP: " IP_FOREIGN
read -p "Enter AmneziaWG Port (Default 51820): " AWG_PORT
AWG_PORT=${AWG_PORT:-51820}

# Generate Keys
PrivKey=$(awg genkey)
PubKey=$(echo "$PrivKey" | awg pubkey)
mkdir -p $AWG_CONF_DIR

if [[ "$LOCATION" == "1" ]]; then
    echo -e "${YELLOW}[*] Configuring IRAN server with AmneziaWG...${RESET}"
    echo -e "${YELLOW}[?] Please run the Foreign server script first and copy its Public Key.${RESET}"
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
    echo -e "${GREEN}[+] Iran server configured successfully with anti-filter tunnel!${RESET}"
    echo -e "Your Iran Server Public Key (give this to foreign if needed): ${CYAN}$PubKey${RESET}"

elif [[ "$LOCATION" == "2" ]]; then
    echo -e "${YELLOW}[*] Configuring FOREIGN server with AmneziaWG...${RESET}"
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
    echo -e "${GREEN}[+] Foreign server configured successfully with anti-filter tunnel!${RESET}"

else
    echo -e "${RED}[!] Invalid selection. Please enter 1, 2 or 3.${RESET}"
    exit 1
fi
