# ProxyTun

**ProxyTun** is a professional, systemd-native Linux CLI tool that transparently routes your entire operating system's traffic through any SOCKS5 proxy (like GooseRelay, StormDNS, or SSH tunnels) using a Virtual Network Interface (TUN). 

Instead of configuring proxy settings in individual apps or browsers, ProxyTun clamps down the Linux routing table at the kernel level, ensuring 100% of your traffic—including TCP, UDP, and DNS—is securely tunneled.

## ✨ Features

* **The "Master Switch" Architecture:** ProxyTun natively manages your proxy client (e.g., GooseRelay, StormDNS) and the `tun2socks` bridge under a unified `systemd` Control Group for graceful startups and teardowns.
* **Smart Readiness Probe:** Eliminates the "Chicken-and-Egg" DNS loop. ProxyTun passively waits for your proxy to successfully bind its local port and establish upstream connections *before* hijacking the system routing table.
* **Strict VPN Kill Switch:** Uses `iptables` to guarantee zero data leaks if the tunnel or proxy crashes.
* **LAN & Docker Whitelisting:** Automatically bypasses the VPN for `localhost`, Docker bridge networks (`172.16.x.x`), and local LAN traffic (`192.168.x.x`).
* **Advanced UDP Support:** Automatically handles NAT Masquerading and relaxes Reverse Path Filtering (`rp_filter`) to support complex UDP-based proxy clients.

---

## 📦 Prerequisites

Before installing ProxyTun, ensure you have the following on your Linux machine:

1. **Root Access:** `sudo` privileges are strictly required to modify network tables.
2. **tun2socks:** The core bridging engine. 
   * Download the latest release from the [tun2socks GitHub](https://github.com/xjasonlyu/tun2socks).
   * Extract it, rename it to `tun2socks`, and place it in your system path (e.g., `/usr/local/bin/`).
   * Make it executable: `sudo chmod +x /usr/local/bin/tun2socks`.
3. **A Proxy Client:** A portable proxy binary (like GooseRelay, StormDNS, etc.) that exposes a local SOCKS5 port.

---

## 🚀 Installation

ProxyTun uses a smart, self-installing bash script. 

1. Download the `proxytun.sh` script to your machine.
2. Make the script executable:
   ```bash
   chmod +x proxytun.sh
   ```
3. Run the installer:
   ```bash
   sudo ./proxytun.sh install
   ```

The installer will copy the core engine to `/usr/local/bin/proxytun`, generate a default configuration file, and register a native systemd service.

---

## ⚙️ Configuration

Once installed, edit the TOML configuration file to link ProxyTun to your specific proxy client.

```bash
sudo nano /etc/proxytun/config.toml
```

### Example `config.toml`
```toml
[proxy]
# The exact command to launch your proxy client. 
# ProxyTun will run this in the background and bind it to the bypass group.
provider_cmd = "/path/to/your-proxy-client -config /path/to/config"

[network]
tun_name = "proxytun0"
tun_ip = "198.18.0.1/15"
socks_port = 1080
routing_table = 100

[security]
mark_id = "0x99"
bypass_group = "proxytun-bypass"

[binaries]
tun2socks_cmd = "/usr/local/bin/tun2socks"
```
*Note: Ensure the `socks_port` perfectly matches the local listening port of your `provider_cmd`.*

---

## 💻 Usage

Because ProxyTun registers itself as a native `systemd` service, you manage it using standard Linux commands.

**Start the Tunnel:**
```bash
sudo systemctl start proxytun
```

**Stop the Tunnel:**
```bash
sudo systemctl stop proxytun
```

**Check Tunnel Status:**
```bash
sudo systemctl status proxytun
```

**Start Automatically on Boot:**
```bash
sudo systemctl enable proxytun
```

### 📋 Viewing Live Logs (Troubleshooting)

To watch ProxyTun build the network, execute the Readiness Probe, and view the live traffic logs from your proxy and `tun2socks`, use `journalctl`:

```bash
sudo journalctl -u proxytun -f
```
*(Press `Ctrl+C` to exit the log view).*

---

## 🗑️ Uninstallation

ProxyTun can cleanly remove itself, tearing down all network rules and deleting the systemd service.

```bash
sudo proxytun uninstall
```
*(Your configuration file at `/etc/proxytun/config.toml` will be left intact in case you decide to reinstall later).*
