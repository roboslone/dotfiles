#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Configuration (Optional env vars; WARP license will be prompted if unset)
# ==============================================================================
WARP_LICENSE_KEY="${WARP_LICENSE_KEY:-}"
TS_AUTH_KEY="${TS_AUTH_KEY:-}" # Optional: Leave blank for interactive browser login

if [[ $EUID -ne 0 ]]; then
   echo "Error: This script must be run as root (use sudo)."
   exit 1
fi

# Prompt interactively for WARP+ license key if not already provided via env var
if [[ -z "$WARP_LICENSE_KEY" ]]; then
    read -r -p "Enter Cloudflare WARP+ license key (or press Enter for free WARP): " WARP_LICENSE_KEY
fi

wait_for_warp_daemon() {
    local max_attempts=15
    local attempt=1
    echo "Waiting for warp-svc daemon to accept commands..."
    while (( attempt <= max_attempts )); do
        if warp-cli status >/dev/null 2>&1; then
            echo "warp-svc daemon is ready."
            return 0
        fi
        echo "Attempt ${attempt}/${max_attempts}: daemon not ready yet, retrying in 1s..."
        sleep 1
        ((attempt++))
    done
    echo "Error: warp-svc daemon failed to become ready after ${max_attempts} attempts." >&2
    exit 1
}

wait_for_warp_connection() {
    local max_attempts=20
    local attempt=1
    echo "Waiting for Cloudflare WARP tunnel to establish connection..."
    while (( attempt <= max_attempts )); do
        if warp-cli status 2>/dev/null | grep -q "Status update: Connected"; then
            echo "Cloudflare WARP is connected."
            return 0
        fi
        echo "Attempt ${attempt}/${max_attempts}: tunnel connecting, retrying in 1s..."
        sleep 1
        ((attempt++))
    done
    echo "Error: Cloudflare WARP failed to connect after ${max_attempts} attempts." >&2
    warp-cli status || true
    exit 1
}

echo "==> 1. Installing prerequisites and iptables-persistent..."
export DEBIAN_FRONTEND=noninteractive
apt-get update
echo iptables-persistent iptables-persistent/autosave_v4 boolean true | debconf-set-selections
echo iptables-persistent iptables-persistent/autosave_v6 boolean true | debconf-set-selections
apt-get install -y curl gnupg lsb-release ca-certificates iproute2 iptables iptables-persistent

echo "==> 2. Enabling persistent IPv4 and IPv6 forwarding..."
cat <<EOF > /etc/sysctl.d/99-vpn-forwarding.conf
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF
sysctl -p /etc/sysctl.d/99-vpn-forwarding.conf

echo "==> 3. Installing Tailscale..."
TS_HOST="tailscale.com"
TS_PATH="install.sh"
curl -fsSL "https://${TS_HOST}/${TS_PATH}" | sh
systemctl enable --now tailscaled

echo "==> 4. Installing Cloudflare WARP..."
CF_HOST="cloudflareclient.com"
curl -fsSL "https://${CF_HOST}/pubkey.gpg" | gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://${CF_HOST}/ $(lsb_release -cs) main" > /etc/apt/sources.list.d/cloudflare-client.list

# Fallback to bookworm if Cloudflare hasn't published a release file for the current Debian codename yet
if ! apt-get update 2>/dev/null; then
    echo "Codename $(lsb_release -cs) not found in Cloudflare repo, falling back to bookworm..."
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://${CF_HOST}/ bookworm main" > /etc/apt/sources.list.d/cloudflare-client.list
    apt-get update
fi

apt-get install -y cloudflare-warp
systemctl enable --now warp-svc

wait_for_warp_daemon

echo "==> 5. Registering Cloudflare WARP and applying license..."
yes | warp-cli registration new || true

if [[ -n "$WARP_LICENSE_KEY" ]]; then
    echo "Applying WARP+ license key..."
    warp-cli registration license "$WARP_LICENSE_KEY"
else
    echo "No WARP+ license key entered; continuing with standard free WARP."
fi

echo "==> 6. Configuring WARP split-tunnel exclusions..."
# Exclude Tailscale CGNAT range and control plane domains
warp-cli tunnel ip add-range 100.64.0.0/10
warp-cli tunnel host add tailscale.com || true
warp-cli tunnel host add "*.tailscale.com" || true
warp-cli tunnel host add tailscale.io || true
warp-cli tunnel host add "*.tailscale.io" || true

# Exclude primary interface subnet or host IP so local/direct SSH replies stay reachable
DEFAULT_IFACE=$(ip route show default | awk '/default/ {print $5; exit}')
LOCAL_SUBNET=$(ip -o -f inet route show dev "$DEFAULT_IFACE" | awk '$1 ~ /\// {print $1; exit}')
PRIMARY_IP=$(ip -4 addr show dev "$DEFAULT_IFACE" | awk '/inet / {print $2; exit}' | cut -d/ -f1)

if [[ -n "$LOCAL_SUBNET" ]]; then
    echo "Detected primary interface '$DEFAULT_IFACE' with subnet '$LOCAL_SUBNET'. Adding to bypass list..."
    warp-cli tunnel ip add-range "$LOCAL_SUBNET"
elif [[ -n "$PRIMARY_IP" ]]; then
    echo "Detected /32 host IP '$PRIMARY_IP' on '$DEFAULT_IFACE'. Adding to bypass list..."
    warp-cli tunnel ip add "$PRIMARY_IP"
else
    echo "Error: Could not auto-detect local subnet or primary IP. Aborting before connecting WARP." >&2
    exit 1
fi

echo "==> 7. Authenticating Tailscale and advertising Exit Node..."
if [[ -n "$TS_AUTH_KEY" ]]; then
    tailscale up --auth-key="$TS_AUTH_KEY" --advertise-exit-node
else
    echo "Follow the link below to log into Tailscale:"
    tailscale up --advertise-exit-node
fi

echo "==> 8. Connecting Cloudflare WARP..."
warp-cli mode warp
warp-cli connect

wait_for_warp_connection

echo "==> 9. Configuring iptables & ip6tables Kill-Switch..."
setup_killswitch_v4() {
    iptables -N WARP_KILLSWITCH 2>/dev/null || iptables -F WARP_KILLSWITCH

    iptables -A WARP_KILLSWITCH -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    iptables -A WARP_KILLSWITCH -o lo -j ACCEPT
    iptables -A WARP_KILLSWITCH -o CloudflareWARP -j ACCEPT
    iptables -A WARP_KILLSWITCH -o tailscale0 -j ACCEPT
    iptables -A WARP_KILLSWITCH -d 100.64.0.0/10 -j ACCEPT

    if [[ -n "$LOCAL_SUBNET" ]]; then
        iptables -A WARP_KILLSWITCH -d "$LOCAL_SUBNET" -j ACCEPT
    fi

    if id -u warp >/dev/null 2>&1; then
        iptables -A WARP_KILLSWITCH -m owner --uid-owner warp -j ACCEPT
    fi
    iptables -A WARP_KILLSWITCH -m mark --mark 0x10000 -j ACCEPT

    iptables -A WARP_KILLSWITCH -p udp --sport 41641 -j ACCEPT
    iptables -A WARP_KILLSWITCH -p udp --dport 41641 -j ACCEPT

    iptables -A WARP_KILLSWITCH -o "$DEFAULT_IFACE" -j DROP

    iptables -D OUTPUT -j WARP_KILLSWITCH 2>/dev/null || true
    iptables -I OUTPUT 1 -j WARP_KILLSWITCH

    iptables -D FORWARD -j WARP_KILLSWITCH 2>/dev/null || true
    iptables -I FORWARD 1 -j WARP_KILLSWITCH
}

setup_killswitch_v6() {
    ip6tables -N WARP_KILLSWITCH 2>/dev/null || ip6tables -F WARP_KILLSWITCH

    ip6tables -A WARP_KILLSWITCH -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    ip6tables -A WARP_KILLSWITCH -o lo -j ACCEPT
    ip6tables -A WARP_KILLSWITCH -o CloudflareWARP -j ACCEPT
    ip6tables -A WARP_KILLSWITCH -o tailscale0 -j ACCEPT
    ip6tables -A WARP_KILLSWITCH -d fd7a:115c:a1e0::/48 -j ACCEPT
    ip6tables -A WARP_KILLSWITCH -d fe80::/10 -j ACCEPT

    if id -u warp >/dev/null 2>&1; then
        ip6tables -A WARP_KILLSWITCH -m owner --uid-owner warp -j ACCEPT
    fi
    ip6tables -A WARP_KILLSWITCH -m mark --mark 0x10000 -j ACCEPT
    ip6tables -A WARP_KILLSWITCH -p udp --sport 41641 -j ACCEPT
    ip6tables -A WARP_KILLSWITCH -p udp --dport 41641 -j ACCEPT

    ip6tables -A WARP_KILLSWITCH -o "$DEFAULT_IFACE" -j DROP

    ip6tables -D OUTPUT -j WARP_KILLSWITCH 2>/dev/null || true
    ip6tables -I OUTPUT 1 -j WARP_KILLSWITCH

    ip6tables -D FORWARD -j WARP_KILLSWITCH 2>/dev/null || true
    ip6tables -I FORWARD 1 -j WARP_KILLSWITCH
}

setup_killswitch_v4
setup_killswitch_v6

netfilter-persistent save

echo ""
echo "=============================================================================="
echo "Setup & Kill-Switch Complete!"
echo "1. Test Kill-Switch:   sudo warp-cli disconnect && curl -m 5 https://ifconfig.me"
echo "                       (The curl command MUST time out / fail when WARP is off)"
echo "2. Re-enable WARP:     sudo warp-cli connect"
echo "3. View Active Rules:  sudo iptables -L WARP_KILLSWITCH -v -n"
echo "=============================================================================="
