#!/usr/bin/env bash
set -e

# ==============================================================================
# Metered WiFi Setup — Self-contained installer
# ==============================================================================

# --- Root check ---
if [[ $EUID -ne 0 ]]; then
   echo "This script must be run as root. Use: sudo $0"
   exit 1
fi

# --- Step 1: Get target SSID ---
read -rp "Enter the exact SSID to track (e.g. Starlink): " TARGET_SSID
if [[ -z "$TARGET_SSID" ]]; then
    echo "SSID cannot be empty."
    exit 1
fi

# --- Step 2: Detect wireless interface ---
INTERFACE=$(iw dev 2>/dev/null | awk '$1=="Interface"{print $2}' | head -1)
if [[ -z "$INTERFACE" ]]; then
    echo "No wireless interface found."
    read -rp "Please enter the interface name manually (e.g. wlx001ea6d01198): " INTERFACE
    if [[ -z "$INTERFACE" ]]; then
        echo "Interface cannot be empty."
        exit 1
    fi
else
    echo "Detected wireless interface: $INTERFACE"
    read -rp "Is this correct? [Y/n]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$|^$ ]]; then
        read -rp "Enter the correct interface name: " INTERFACE
    fi
fi

# --- Step 3: Install required packages ---
echo "Installing necessary packages..."
apt update -qq
apt install -y -qq iptables iptables-persistent curl coreutils

# --- Step 4: Create dedicated iptables chain (if not exists) ---
iptables -N METERED_TRAFFIC 2>/dev/null || true
iptables -C OUTPUT -j METERED_TRAFFIC 2>/dev/null || iptables -I OUTPUT -j METERED_TRAFFIC
iptables -C INPUT -j METERED_TRAFFIC 2>/dev/null || iptables -I INPUT -j METERED_TRAFFIC
netfilter-persistent save

# --- Step 5: Install the main metering script ---
cat > /usr/local/bin/metered-wifi.sh <<INSIDE
#!/bin/bash
TARGET_SSID="$TARGET_SSID"
CUMUL_FILE="/var/lib/metered/total.dat"
mkdir -p /var/lib/metered
touch "\$CUMUL_FILE"

INTERFACE="\$1"
ACTION="\$2"

if [ "\$ACTION" = "up" ]; then
    sleep 1
    SSID=\$(iwgetid -r "\$INTERFACE")
    if [ "\$SSID" = "\$TARGET_SSID" ]; then
        iptables -A METERED_TRAFFIC -o "\$INTERFACE" -j ACCEPT
        iptables -A METERED_TRAFFIC -i "\$INTERFACE" -j ACCEPT
    fi
elif [ "\$ACTION" = "down" ]; then
    rx=\$(iptables -L METERED_TRAFFIC -v -n -x | grep -E '^[ ]*[0-9]+' | head -1 | awk '{print \$2}')
    tx=\$(iptables -L METERED_TRAFFIC -v -n -x | grep -E '^[ ]*[0-9]+' | tail -1 | awk '{print \$2}')
    [ -z "\$rx" ] && rx=0
    [ -z "\$tx" ] && tx=0

    if [ -f "\$CUMUL_FILE" ]; then
        read old_rx old_tx < "\$CUMUL_FILE"
    else
        old_rx=0; old_tx=0
    fi
    new_rx=\$((old_rx + rx))
    new_tx=\$((old_tx + tx))
    echo "\$new_rx \$new_tx" > "\$CUMUL_FILE"
    iptables -F METERED_TRAFFIC
fi
INSIDE
chmod +x /usr/local/bin/metered-wifi.sh

# --- Step 6: NetworkManager dispatcher hook ---
cat > /etc/NetworkManager/dispatcher.d/99-metered <<'DISPATCH'
#!/bin/bash
INTERFACE="$1"
STATUS="$2"
/usr/local/bin/metered-wifi.sh "$INTERFACE" "$STATUS"
DISPATCH
chmod +x /etc/NetworkManager/dispatcher.d/99-metered

# --- Step 7: Make NetworkManager-dispatcher persistent ---
mkdir -p /etc/systemd/system/NetworkManager-dispatcher.service.d
cat > /etc/systemd/system/NetworkManager-dispatcher.service.d/override.conf <<OVERRIDE
[Service]
RemainAfterExit=yes
OVERRIDE
systemctl daemon-reload
systemctl enable --now NetworkManager-dispatcher 2>/dev/null || true
systemctl restart NetworkManager-dispatcher

# --- Step 8: Install periodic sync script (every 30s, survival across reboots) ---
cat > /usr/local/bin/sync-metered.sh <<SYNC
#!/bin/bash
CUMUL_FILE="/var/lib/metered/total.dat"
LOG_FILE="/var/lib/metered/usage.log"
mkdir -p /var/lib/metered

if iptables -L METERED_TRAFFIC -v -n -x 2>/dev/null | grep -q 'ACCEPT'; then
    rx=\$(iptables -L METERED_TRAFFIC -v -n -x | grep -E '^[ ]*[0-9]+' | head -1 | awk '{print \$2}')
    tx=\$(iptables -L METERED_TRAFFIC -v -n -x | grep -E '^[ ]*[0-9]+' | tail -1 | awk '{print \$2}')
    [ -z "\$rx" ] && rx=0
    [ -z "\$tx" ] && tx=0

    if [ -f "\$CUMUL_FILE" ]; then
        read old_rx old_tx < "\$CUMUL_FILE"
    else
        old_rx=0; old_tx=0
    fi
    new_rx=\$((old_rx + rx))
    new_tx=\$((old_tx + tx))
    echo "\$new_rx \$new_tx" > "\$CUMUL_FILE"
    echo "\$(date '+%Y-%m-%d %H:%M:%S') \$new_rx \$new_tx" >> "\$LOG_FILE"
    iptables -Z METERED_TRAFFIC
fi
SYNC
chmod +x /usr/local/bin/sync-metered.sh

cat > /etc/systemd/system/sync-metered.service <<SVC
[Unit]
Description=Metered traffic disk sync

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sync-metered.sh
SVC

cat > /etc/systemd/system/sync-metered.timer <<TMR
[Unit]
Description=Run sync-metered every 30 seconds

[Timer]
OnBootSec=10
OnUnitActiveSec=30
AccuracySec=5

[Install]
WantedBy=timers.target
TMR

systemctl daemon-reload
systemctl enable --now sync-metered.timer

# --- Step 9: User-facing convenience scripts ---
# metered-total.sh
cat > /usr/local/bin/metered-total.sh <<'USAGE'
#!/bin/bash
CUMUL="/var/lib/metered/total.dat"
read old_rx old_tx < "$CUMUL" 2>/dev/null || { old_rx=0; old_tx=0; }
rx_line=$(sudo iptables -L METERED_TRAFFIC -v -n -x 2>/dev/null | grep -E "^[ ]*[0-9]+" | head -1)
tx_line=$(sudo iptables -L METERED_TRAFFIC -v -n -x 2>/dev/null | grep -E "^[ ]*[0-9]+" | tail -1)
cur_rx=$(echo "$rx_line" | awk '{print $2}'); cur_rx=${cur_rx:-0}
cur_tx=$(echo "$tx_line" | awk '{print $2}'); cur_tx=${cur_tx:-0}
total_dl=$((old_rx + cur_rx)); total_ul=$((old_tx + cur_tx))
echo "Download: $(numfmt --to=iec-i --suffix=B $total_dl)"
echo "Upload:   $(numfmt --to=iec-i --suffix=B $total_ul)"
echo "Total:    $(numfmt --to=iec-i --suffix=B $((total_dl+total_ul)))"
USAGE
chmod +x /usr/local/bin/metered-total.sh

# show-metered.sh (live monitor)
cat > /usr/local/bin/show-metered.sh <<'LIVE'
#!/bin/bash
CUMUL_FILE="/var/lib/metered/total.dat"
INTERFACE=$(iw dev | awk '$1=="Interface"{print $2}' | head -1)

while true; do
    if [ -f "$CUMUL_FILE" ]; then
        read old_rx old_tx < "$CUMUL_FILE" 2>/dev/null || { old_rx=0; old_tx=0; }
    else
        old_rx=0; old_tx=0
    fi
    rx_line=$(sudo iptables -L METERED_TRAFFIC -v -n -x 2>/dev/null | grep -E "^[ ]*[0-9]+" | head -1)
    tx_line=$(sudo iptables -L METERED_TRAFFIC -v -n -x 2>/dev/null | grep -E "^[ ]*[0-9]+" | tail -1)
    cur_rx=$(echo "$rx_line" | awk '{print $2}' 2>/dev/null); cur_rx=${cur_rx:-0}
    cur_tx=$(echo "$tx_line" | awk '{print $2}' 2>/dev/null); cur_tx=${cur_tx:-0}
    total_dl=$((old_rx + cur_rx))
    total_ul=$((old_tx + cur_tx))
    total=$((total_dl + total_ul))
    clear
    echo "======================================"
    echo "  Network Usage: $TARGET_SSID"
    echo "======================================"
    echo "Download:  $(numfmt --to=iec-i --suffix=B $total_dl)"
    echo "Upload:    $(numfmt --to=iec-i --suffix=B $total_ul)"
    echo "Total:     $(numfmt --to=iec-i --suffix=B $total)"
    echo ""
    echo "Updating every 1s (Ctrl+C to quit)"
    sleep 1
done
LIVE
chmod +x /usr/local/bin/show-metered.sh

# usage-between.sh (date range report)
cat > /usr/local/bin/usage-between.sh <<'RANGE'
#!/bin/bash
LOG="/var/lib/metered/usage.log"
if [ $# -ne 2 ]; then
    echo "Usage: $0 '2026-05-09 12:45:00' '2026-05-09 12:47:00'"
    exit 1
fi
start="$1"
end="$2"
if [ ! -f "$LOG" ]; then
    echo "No log file found."
    exit 1
fi
awk -v s="$start" -v e="$end" '
    $1" "$2 >= s && $1" "$2 <= e {
        if (first_rx == "") { first_rx=$3; first_tx=$4 }
        last_rx=$3; last_tx=$4
    }
    END {
        if (first_rx == "") {
            print "No data for this interval."
        } else {
            dl = last_rx - first_rx
            ul = last_tx - first_tx
            printf "Download: %d bytes (%.2f MB)\n", dl, dl/1048576
            printf "Upload:   %d bytes (%.2f MB)\n", ul, ul/1048576
            printf "Total:    %d bytes (%.2f MB)\n", dl+ul, (dl+ul)/1048576
        }
    }
' "$LOG"
RANGE
chmod +x /usr/local/bin/usage-between.sh

# --- Done ---
echo ""
echo "=================================================="
echo " Setup complete. Tracked WiFi: $TARGET_SSID"
echo "=================================================="
echo ""
echo "Available commands (all in /usr/local/bin):"
echo "  metered-total.sh         → show total usage since installation"
echo "  show-metered.sh          → live monitor (1s refresh)"
echo "  usage-between.sh <start> <end>  → usage in a time range"
echo "  sync-metered.sh          → manual disk sync (auto runs every 30s)"
echo ""
echo "Just connect to '$TARGET_SSID' — tracking starts automatically."
echo "=================================================="
