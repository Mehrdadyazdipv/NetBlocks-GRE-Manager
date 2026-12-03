#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Run as root'; exit 1; }
apt-get update
apt-get install -y iproute2 iputils-ping python3 kmod tcpdump netcat-openbsd curl
modprobe ip_gre
umask 077
mkdir -p /etc/gre-manager/{tunnels,backups} /usr/local/sbin
base=https://raw.githubusercontent.com/Mehrdadyazdipv/NetBlocks-GRE-Manager/main
tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
curl -fsSL "$base/gre-manager.sh" -o "$tmp"
bash -n "$tmp"
[[ ! -f /root/gre-manager.sh ]] || cp -a /root/gre-manager.sh "/etc/gre-manager/backups/manager.$(date +%s).sh"
cat > /usr/local/sbin/gre-tunnel-up <<'UP'
#!/usr/bin/env bash
set -euo pipefail
NAME=${1:?}
source "/etc/gre-manager/tunnels/$NAME.conf"
modprobe ip_gre
ip tunnel del "$NAME" 2>/dev/null || true
ip tunnel add "$NAME" mode gre local "$LOCAL_PUBLIC" remote "$REMOTE_PUBLIC" ttl "$TTL"
trap 'ip tunnel del "$NAME" 2>/dev/null || true' ERR
ip addr add "$LOCAL_GRE/$PREFIX" dev "$NAME"
ip link set "$NAME" mtu "$MTU" up
if [[ -n ${LOCAL_IPV6:-} ]]; then ip -6 addr add "$LOCAL_IPV6/${PREFIX6:-64}" dev "$NAME"; fi
sysctl -qw "net.ipv4.conf.$NAME.rp_filter=0" || true
UP
cat > /usr/local/sbin/gre-tunnel-down <<'DOWN'
#!/usr/bin/env bash
ip tunnel del "${1:?}" 2>/dev/null || true
DOWN
chmod 755 /usr/local/sbin/gre-tunnel-{up,down}
cat > /etc/systemd/system/gre-tunnel@.service <<'UNIT'
[Unit]
Description=GRE IPv4 Tunnel %i
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/gre-tunnel-up %i
ExecStop=/usr/local/sbin/gre-tunnel-down %i
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
install -m 755 "$tmp" /root/gre-manager.sh
ln -sf /root/gre-manager.sh /usr/local/bin/gre-manager
systemctl daemon-reload
echo 'Installed. Existing tunnels were not restarted. Run gre-manager.'
