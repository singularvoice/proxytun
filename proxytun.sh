#!/usr/bin/env bash

# ==============================================================================
# PROXYTUN - System-wide Transparent SOCKS5 Tunnel (Version 1.0)
# ==============================================================================
# This script acts as a self-installing CLI tool that routes all Linux OS traffic
# through a specified SOCKS5 proxy using a TUN interface and Policy-Based Routing.
# ==============================================================================

# Exit immediately if any command fails. This is a bash best practice to prevent
# the script from cascading errors if a critical step (like ip rules) fails.
set -e

# Core system paths
CONFIG_FILE="/etc/proxytun/config.toml"
EXECUTABLE="/usr/local/bin/proxytun"
SERVICE_FILE="/etc/systemd/system/proxytun.service"

# ==========================================
# 1. Helper: TOML Configuration Parser
# ==========================================
get_config() {
    local key="$1"
    # This safely extracts values from the TOML file.
    # It finds the key, grabs the value after the '=', trims whitespace, and removes quotes.
    grep -E "^[[:space:]]*${key}[[:space:]]*=" "$CONFIG_FILE" | \
    cut -d '=' -f2- | \
    sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//'
}

# ==========================================
# 2. Command: Install
# ==========================================
cmd_install() {
    echo "[+] Starting proxytun installation..."

    # Prerequisite Check: Ensure tun2socks is installed on the host machine.
    # We send errors to standard error (>&2) per CLI best practices.
    if ! command -v tun2socks >/dev/null 2>&1; then
        echo "[-] ERROR: 'tun2socks' is not installed or not in your PATH." >&2
        echo "[-] Please download tun2socks, place it in /usr/local/bin/, and make it executable." >&2
        exit 1
    fi

    # Create the configuration directory safely
    mkdir -p /etc/proxytun

    # Generate the default TOML configuration if it doesn't already exist.
    # This ensures idempotency (running install twice won't overwrite user settings).
    if [ ! -f "$CONFIG_FILE" ]; then
        cat <<EOF > "$CONFIG_FILE"
# proxytun configuration file (TOML format)

[proxy]
# Master Switch: The exact command to launch your proxy client (e.g., GooseRelay, StormDNS).
# proxytun will run this in the background under the bypass group automatically.
provider_cmd = "/path/to/your/proxy/client -config /path/to/config"

[network]
tun_name = "proxytun0"
tun_ip = "198.18.0.1/15"
socks_port = 1080
routing_table = 100

[dns]
enable_dot = "true"
dot_servers = "1.1.1.1 8.8.8.8"

[security]
mark_id = "0x99"
bypass_group = "proxytun-bypass"

[binaries]
# We dynamically inject the tun2socks path during installation
tun2socks_cmd = "$(command -v tun2socks)"
EOF
        echo "[+] Created default configuration at $CONFIG_FILE"
    else
        echo "[*] Configuration file already exists at $CONFIG_FILE. Skipping creation."
    fi

    # Install the CLI executable into the system binaries path
    cp "$0" "$EXECUTABLE"
    chmod +x "$EXECUTABLE"

    # Generate the systemd service file.
    # We use 'Type=simple' because our script runs processes in the foreground.
    # Systemd will capture all stdout/stderr from our script and store it in journalctl.
    cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=ProxyTun Transparent SOCKS5 Bridge
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
# Launch the engine
ExecStart=$EXECUTABLE run
# When stopping, run the network cleanup safely
ExecStop=$EXECUTABLE stop-rules
# Automatically restart if the proxy or tun2socks crashes
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

    # Tell systemd to read the new service file
    systemctl daemon-reload
    echo "[+] Installation complete!"
    echo "[+] Next step: Edit your proxy command in -> sudo nano $CONFIG_FILE"
    echo "[+] To start the tunnel run:               sudo systemctl start proxytun"
}

# ==========================================
# 3. Command: Uninstall
# ==========================================
cmd_uninstall() {
    echo "[+] Removing proxytun..."
    
    # Silently stop and disable the service if it's running (|| true prevents crash if stopped)
    systemctl stop proxytun 2>/dev/null || true
    systemctl disable proxytun 2>/dev/null || true
    
    # Remove system files
    rm -f "$SERVICE_FILE"
    rm -f "$EXECUTABLE"
    systemctl daemon-reload

    echo "[+] Core executables and services removed."
    echo "[!] Configuration left at $CONFIG_FILE (delete manually if desired)."
}

# ==========================================
# 4. Engine: Proactive Network Cleanup
# ==========================================
cleanup() {
    # We use fallback variables (${VAR:-default}) just in case the TOML parser 
    # fails to load the config file during an emergency teardown.
    local mark=${MARK_ID:-"0x99"}
    local table=${ROUTING_TABLE:-100}
    local tun=${TUN_NAME:-"proxytun0"}
    local group=${TEMP_GROUP:-"proxytun-bypass"}

    echo "[+] Cleaning up network routing and firewall rules..."
    
    # 1. Remove the iptables Kill Switch
    iptables -D OUTPUT -j PROXYTUN_KILLSWITCH 2>/dev/null || true
    iptables -F PROXYTUN_KILLSWITCH 2>/dev/null || true
    iptables -X PROXYTUN_KILLSWITCH 2>/dev/null || true

    # 2. Remove the NAT Masquerade (Fixes UDP Source IP selection)
    iptables -t nat -D POSTROUTING -m mark --mark "$mark" -j MASQUERADE 2>/dev/null || true

    # 3. Remove Local Area Network (LAN) bypass rules
    ip rule del to 127.0.0.0/8 table main pref 500 2>/dev/null || true
    ip rule del to 10.0.0.0/8 table main pref 500 2>/dev/null || true
    ip rule del to 172.16.0.0/12 table main pref 500 2>/dev/null || true
    ip rule del to 192.168.0.0/16 table main pref 500 2>/dev/null || true

    # 4. Remove the primary VPN trap rule
    ip rule del not fwmark "$mark" table "$table" pref 2000 2>/dev/null || true
    
    # 5. Remove the VIP bypass marker rule
    iptables -t mangle -D OUTPUT -m owner --gid-owner "$group" -j MARK --set-mark "$mark" 2>/dev/null || true

    # 6. Destroy the Virtual Network Interface (TUN)
    ip link set dev "$tun" down 2>/dev/null || true
    ip tuntap del dev "$tun" mode tun 2>/dev/null || true

    # 7. Restore the kernel's default strict anti-spoofing security (rp_filter)
    sysctl -w net.ipv4.conf.all.rp_filter=1 > /dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.default.rp_filter=1 > /dev/null 2>&1 || true
    for i in /proc/sys/net/ipv4/conf/*/rp_filter; do
        # Check if the file actually exists before writing to it to avoid errors
        if [ -f "$i" ]; then
            echo 1 > "$i" 2>/dev/null || true
        fi
    done

    # 8. Rollback DNS over TLS (DoT)
    if [ -f "/etc/systemd/resolved.conf.d/99-proxytun-dot.conf" ]; then
        echo "[+] Rolling back DNS over TLS settings..."
        rm -f /etc/systemd/resolved.conf.d/99-proxytun-dot.conf
        # Restart resolved to flush caches and revert to ISP DNS
        systemctl restart systemd-resolved 2>/dev/null || true
    fi
}

# ==========================================
# 5. Engine: Run (The Core Tunnel Logic)
# ==========================================
cmd_run() {
    # Ensure config exists
    if [ ! -f "$CONFIG_FILE" ]; then
        echo "[-] ERROR: Config file not found. Please run 'proxytun install' first." >&2
        exit 1
    fi

    # Parse TOML values
    PROVIDER_CMD=$(get_config "provider_cmd")
    TUN_NAME=$(get_config "tun_name")
    TUN_IP=$(get_config "tun_ip")
    SOCKS_PORT=$(get_config "socks_port")
    ROUTING_TABLE=$(get_config "routing_table")
    MARK_ID=$(get_config "mark_id")
    TEMP_GROUP=$(get_config "bypass_group")
    TUN2SOCKS_CMD=$(get_config "tun2socks_cmd")
    ENABLE_DOT=$(get_config "enable_dot")
    DOT_SERVERS=$(get_config "dot_servers")
    MAX_RETRIES=$(get_config "max_wait_for_proxy")	

    if [ -z "$PROVIDER_CMD" ] || [ "$PROVIDER_CMD" = '""' ]; then
        echo "[-] ERROR: 'provider_cmd' is empty in config.toml." >&2
        exit 1
    fi

    # Idempotency: Always clean the network slate before starting
    cleanup
    groupadd -f "$TEMP_GROUP"

    # ==================================================
    # STEP 1: Launch The Proxy Backend (Master Switch)
    # ==================================================
    echo "[+] Launching proxy provider under group: $TEMP_GROUP"
    sg "$TEMP_GROUP" -c "$PROVIDER_CMD" &
    PROXY_PID=$!

    # ==================================================
    # STEP 2: The Readiness Probe (Passive Port-Bind)
    # ==================================================
    echo "[+] Waiting for proxy provider to open local port $SOCKS_PORT..."
    ATTEMPT=1

    while [ $ATTEMPT -le "$MAX_RETRIES" ]; do
        if ss -tln | grep -q ":$SOCKS_PORT "; then
            echo "[+] Local port $SOCKS_PORT is active and listening!"
            # We exit the loop and proceed to network setup
            break
        fi
        sleep 1
        ATTEMPT=$((ATTEMPT + 1))
    done

    if [ $ATTEMPT -gt "$MAX_RETRIES" ]; then
        echo "[-] ERROR: Proxy failed to open port $SOCKS_PORT within $MAX_RETRIES seconds." >&2
        cleanup
        exit 1
    fi

    # Give the proxy a brief 3-second runway to finish upstream TLS handshakes
    # using the normal, unrestricted internet before we slam the firewall shut.
    echo "[+] Giving proxy 3 seconds to complete upstream handshakes..."
    sleep 3

    # ==================================================
    # STEP 3: Network Infrastructure & Security
    # ==================================================
    if [ "$ENABLE_DOT" = "true" ]; then
        echo "[+] Securing System DNS (Enabling DNS over TLS)..."
        mkdir -p /etc/systemd/resolved.conf.d
        cat <<EOF > /etc/systemd/resolved.conf.d/99-proxytun-dot.conf
[Resolve]
DNS=$DOT_SERVERS
DNSOverTLS=yes
EOF
        systemctl restart systemd-resolved
    fi

    echo "[+] Building Virtual Network Adapter ($TUN_NAME)..."
    ip tuntap add dev "$TUN_NAME" mode tun
    ip addr add "$TUN_IP" dev "$TUN_NAME"
    ip link set dev "$TUN_NAME" up

    echo "[+] Applying core routing tables & whitelists..."
    iptables -t mangle -A OUTPUT -m owner --gid-owner "$TEMP_GROUP" -j MARK --set-mark "$MARK_ID"
    ip route add default dev "$TUN_NAME" table "$ROUTING_TABLE"

    ip rule add to 127.0.0.0/8 table main pref 500
    ip rule add to 10.0.0.0/8 table main pref 500
    ip rule add to 172.16.0.0/12 table main pref 500
    ip rule add to 192.168.0.0/16 table main pref 500

    echo "[+] Activating strict VPN Kill Switch..."
    iptables -N PROXYTUN_KILLSWITCH
    iptables -I OUTPUT 1 -j PROXYTUN_KILLSWITCH
    iptables -A PROXYTUN_KILLSWITCH -o lo -j RETURN
    iptables -A PROXYTUN_KILLSWITCH -d 192.168.0.0/16 -j RETURN
    iptables -A PROXYTUN_KILLSWITCH -d 10.0.0.0/8 -j RETURN
    iptables -A PROXYTUN_KILLSWITCH -d 127.0.0.0/8 -j RETURN
    iptables -A PROXYTUN_KILLSWITCH -d 172.16.0.0/12 -j RETURN
    iptables -A PROXYTUN_KILLSWITCH -o "$TUN_NAME" -j RETURN
    iptables -A PROXYTUN_KILLSWITCH -m owner --gid-owner "$TEMP_GROUP" -j RETURN
    iptables -A PROXYTUN_KILLSWITCH -j DROP

    echo "[+] Relaxing Kernel security for UDP & Masquerading IP..."
    sysctl -w net.ipv4.conf.all.rp_filter=2 > /dev/null
    sysctl -w net.ipv4.conf.default.rp_filter=2 > /dev/null
    for i in /proc/sys/net/ipv4/conf/*/rp_filter; do
        if [ -f "$i" ]; then echo 2 > "$i" 2>/dev/null || true; fi
    done
    iptables -t nat -A POSTROUTING -m mark --mark "$MARK_ID" -j MASQUERADE

    # ==================================================
    # STEP 4: Launch Tun2Socks Bridge & Hijack Traffic
    # ==================================================
    echo "[+] Connecting the tun2socks bridge..."
    $TUN2SOCKS_CMD -device "$TUN_NAME" -proxy socks5://127.0.0.1:"$SOCKS_PORT" &
    TUN2SOCKS_PID=$!

    echo "[+] Hijacking system routing table..."
    ip rule add not fwmark "$MARK_ID" table "$ROUTING_TABLE" pref 2000

    echo "[========================================================]"
    echo "[+] SYSTEM FULLY SECURED. Traffic routing via $TUN_NAME"
    echo "[========================================================]"

    wait -n $TUN2SOCKS_PID $PROXY_PID
}

# ==========================================
# CLI Argument Router
# ==========================================
# Prevent standard users from executing network-altering commands
if [ "$EUID" -ne 0 ]; then
  echo "[-] ERROR: proxytun requires root privileges. Run with sudo." >&2
  exit 1
fi

# Route the user's input to the correct function
case "$1" in
    install)
        cmd_install
        ;;
    uninstall)
        cmd_uninstall
        ;;
    run)
        cmd_run
        ;;
    stop-rules)
        # This is executed by systemd's 'ExecStop' hook
        source "$CONFIG_FILE" 2>/dev/null || true
        cleanup
        ;;
    *)
        echo "ProxyTun CLI - Transparent SOCKS5 Wrapper"
        echo "-----------------------------------------"
        echo "Usage: sudo proxytun {install|uninstall}"
        echo "Usage (Once installed):"
        echo "  sudo systemctl start proxytun"
        echo "  sudo systemctl stop proxytun"
        echo "  sudo systemctl status proxytun"
        echo "  sudo journalctl -u proxytun -f  (View Live Logs)"
        exit 1
        ;;
esac
