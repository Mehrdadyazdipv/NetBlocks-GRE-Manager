#!/usr/bin/env bash
set -Euo pipefail
BASE=/etc/gre-manager
TUNNELS=$BASE/tunnels
BACKUPS=$BASE/backups
VERSION=1.0.1
[[ $EUID == 0 ]] || { echo 'Run as root'; exit 1; }
umask 077
mkdir -p "$TUNNELS" "$BACKUPS"
load(){ unset LOCAL_IPV6 REMOTE_IPV6 PREFIX6; source "$TUNNELS/$1.conf"; }
backup(){ cp -a "$TUNNELS/$1.conf" "$BACKUPS/$1.$(date +%Y%m%d-%H%M%S-%N).conf"; }
choose(){ local files i; mapfile -t files < <(find "$TUNNELS" -maxdepth 1 -name '*.conf' -printf '%f\n' | sort); ((${#files[@]})) || { echo 'No tunnels'; return 1; }; select f in "${files[@]}"; do [[ -n ${f:-} ]] && { NAME=${f%.conf}; return; }; echo 'Invalid selection'; done; return 1; }
ask(){ local v; read -r -p "$2 [${3:-}]: " v || return 1; printf -v "$1" '%s' "${v:-${3:-}}"; }
peer(){ echo "Peer name: $NAME"; echo "Local public: $REMOTE_PUBLIC"; echo "Remote public: $LOCAL_PUBLIC"; echo "Local GRE: $REMOTE_GRE"; echo "Remote GRE: $LOCAL_GRE"; echo "Prefix: $PREFIX MTU: $MTU TTL: $TTL"; echo "Local IPv6: ${REMOTE_IPV6:-} Remote IPv6: ${LOCAL_IPV6:-} Prefix6: ${PREFIX6:-64}"; echo "HAProxy: $REMOTE_GRE:PORT"; [[ -z ${REMOTE_IPV6:-} ]] || echo "HAProxy IPv6: [$REMOTE_IPV6]:PORT"; }
configure(){ local edit=$1 old='' tmp idx side default_public a b
 if [[ $edit == yes ]]; then choose || return; load "$NAME"; else
 read -r -p 'Tunnel name: ' NAME; [[ $NAME =~ ^[a-zA-Z0-9_-][a-zA-Z0-9_.-]{0,14}$ ]] || { echo 'Invalid name'; return 1; }; [[ ! -e $TUNNELS/$NAME.conf && ! -e /sys/class/net/$NAME ]] || { echo 'Name already used'; return 1; }
 idx=1; while grep -qs "10\\.70\\.$idx\\." "$TUNNELS"/*.conf 2>/dev/null || ip -4 addr show | grep -q "10\\.70\\.$idx\\."; do ((idx++)); done
 ((idx<=250)) || return 1
 ask side 'Side (1 entry, 2 peer)' 1; case $side in 1) a=1;b=2;;2) a=2;b=1;;*) return 1;;esac
 LOCAL_GRE=10.70.$idx.$a; REMOTE_GRE=10.70.$idx.$b; PREFIX=30; MTU=1400; TTL=255; LOCAL_IPV6=''; REMOTE_IPV6=''; PREFIX6=64; REMOTE_PUBLIC=''; LOCAL_PUBLIC=$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++)if($i=="src"){print $(i+1);exit}}'); fi
 ask LOCAL_PUBLIC 'Local public IPv4' "$LOCAL_PUBLIC"; ask REMOTE_PUBLIC 'Remote public IPv4' "$REMOTE_PUBLIC"; ask LOCAL_GRE 'Local GRE IPv4' "$LOCAL_GRE"; ask REMOTE_GRE 'Remote GRE IPv4' "$REMOTE_GRE"; ask PREFIX 'IPv4 prefix' "$PREFIX"; ask MTU MTU "$MTU"; ask TTL TTL "$TTL"
 ask LOCAL_IPV6 'Local tunnel IPv6 (none to disable)' "${LOCAL_IPV6:-none}"; if [[ $LOCAL_IPV6 == none ]]; then LOCAL_IPV6=''; REMOTE_IPV6=''; PREFIX6=64; else ask REMOTE_IPV6 'Remote tunnel IPv6' "${REMOTE_IPV6:-}"; ask PREFIX6 'IPv6 prefix' "${PREFIX6:-64}"; fi
 python3 - "$NAME" "$LOCAL_PUBLIC" "$REMOTE_PUBLIC" "$LOCAL_GRE" "$REMOTE_GRE" "$PREFIX" "$MTU" "$TTL" "$LOCAL_IPV6" "$REMOTE_IPV6" "$PREFIX6" <<'PY' || return 1
import ipaddress as i,sys,glob,subprocess,json
n,p,q,a,b,k,m,t,x,y,z=sys.argv[1:]
try:
 assert i.IPv4Address(p)!=i.IPv4Address(q)
 assert 576<=int(m)<=9000 and 1<=int(t)<=255
 def pair(a,b,k,cls):
  a,b=cls(a+'/'+k),cls(b+'/'+k)
  assert a.ip!=b.ip and a.network==b.network
  if a.version==4 and a.network.prefixlen<31: assert all(v.ip not in (v.network.network_address,v.network.broadcast_address) for v in (a,b))
  return a.network
 nets=[pair(a,b,k,i.IPv4Interface)]
 if x:
  assert int(m)>=1280
  nets.append(pair(x,y,z,i.IPv6Interface))
 for dev in json.loads(subprocess.check_output(['ip','-j','addr'])):
  if dev['ifname']==n: continue
  for v in dev.get('addr_info',[]):
   net=i.ip_interface(v['local']+'/'+str(v['prefixlen'])).network
   assert not any(net.version==s.version and net.overlaps(s) for s in nets), 'Address overlap: '+dev['ifname']
 for f in glob.glob('/etc/gre-manager/tunnels/*.conf'):
  if f.endswith('/'+n+'.conf'): continue
  d=dict(l.strip().split('=',1) for l in open(f) if '=' in l and not l.startswith('#'))
  assert (p,q)!=(d.get('LOCAL_PUBLIC'),d.get('REMOTE_PUBLIC')), 'Duplicate endpoints'
  for key,pre in [('LOCAL_GRE','PREFIX'),('LOCAL_IPV6','PREFIX6')]:
   if d.get(key) and d[key] != "''":
    net=i.ip_interface(d[key]+'/'+d[pre]).network
    assert not any(net.version==s.version and net.overlaps(s) for s in nets), 'Configured subnet overlap'
except Exception as e:
 print('Invalid configuration:',e);sys.exit(1)
PY
 tmp=$(mktemp "$BASE/config.XXXXXX") || return 1
 for key in NAME LOCAL_PUBLIC REMOTE_PUBLIC LOCAL_GRE REMOTE_GRE PREFIX MTU TTL LOCAL_IPV6 REMOTE_IPV6 PREFIX6; do printf '%s=%q\n' "$key" "${!key}"; done > "$tmp"
 if [[ $edit == yes ]]; then backup "$NAME" || return 1; old=$(mktemp); cp "$TUNNELS/$NAME.conf" "$old"; fi
 mv "$tmp" "$TUNNELS/$NAME.conf"
 if ! systemctl restart "gre-tunnel@$NAME.service"; then echo 'Start failed; restoring previous configuration'; if [[ -n $old ]]; then mv "$old" "$TUNNELS/$NAME.conf"; systemctl restart "gre-tunnel@$NAME.service" || true; else systemctl stop "gre-tunnel@$NAME.service"; ip tunnel del "$NAME" 2>/dev/null || true; rm "$TUNNELS/$NAME.conf"; fi; return 1; fi
 [[ -z $old ]] || rm "$old"; systemctl enable "gre-tunnel@$NAME.service"; peer; ping -I "$NAME" -c 3 -W 2 "$REMOTE_GRE" || true
}
list(){ local f; for f in "$TUNNELS"/*.conf; do [[ -f $f ]] || continue; load "$(basename "$f" .conf)"; echo "$NAME $LOCAL_GRE -> $REMOTE_GRE (${REMOTE_IPV6:-no IPv6})"; ip -s link show "$NAME" 2>/dev/null || echo DOWN; done; }
doctor(){ ip -d tunnel show; ip -br addr; ip route; ip -6 route; sysctl net.ipv4.conf.all.rp_filter; command -v ufw >/dev/null && ufw status verbose; echo 'GRE capture: tcpdump -ni any proto gre'; }
menu(){ while true; do
 if [[ -t 1 ]]; then printf '\033[2J\033[H'; fi
 printf '\033[1;36m%s\033[0m\n' '====================================' '         N E T B L O C K S' '         GRE Tunnel Manager' "         Version $VERSION" '===================================='
 printf '\n\033[1;36mTUNNEL MANAGEMENT\033[0m\n'
 printf '\033[32m[%2s]\033[0m %s\n' 1 'Add new tunnel' 2 'List all tunnels' 3 'Tunnel status & traffic' 4 'Test connectivity' 5 'Restart tunnel' 6 'Restart all tunnels' 7 'Show peer configuration' 8 'Delete tunnel' 11 'Edit tunnel' 12 'Rollback configuration'
 printf '\n\033[1;36mTOOLS & DIAGNOSTICS\033[0m\n'
 printf '\033[32m[%2s]\033[0m %s\n' 9 'GRE diagnostics' 10 'HAProxy Manager'
 printf '\n\033[31m[ 0]\033[0m Exit\n\n'
 read -r -p 'Select an option: ' c || return
 case $c in
1) configure no;; 2) list;; 3) choose && systemctl --no-pager status "gre-tunnel@$NAME.service"; ip -s link show "${NAME:-}";; 4) if choose; then load "$NAME"; ping -I "$NAME" -c 5 -W 2 "$REMOTE_GRE"; [[ -z ${REMOTE_IPV6:-} ]] || ping -6 -I "$NAME" -c 3 -W 2 "$REMOTE_IPV6"; read -r -p 'TCP port (optional): ' port; if [[ $port =~ ^[0-9]{1,5}$ ]] && ((10#$port>=1 && 10#$port<=65535)); then nc -vz -w 5 "$REMOTE_GRE" "$port"; [[ -z ${REMOTE_IPV6:-} ]] || nc -6 -vz -w 5 "$REMOTE_IPV6" "$port"; fi; fi;; 5) choose && systemctl restart "gre-tunnel@$NAME.service";; 6) for f in "$TUNNELS"/*.conf; do [[ -f $f ]] && systemctl restart "gre-tunnel@$(basename "$f" .conf).service"; done;; 7) choose && load "$NAME" && peer;; 8) if choose; then read -r -p 'Type YES: ' yes; if [[ $yes == YES ]]; then backup "$NAME" && systemctl disable --now "gre-tunnel@$NAME.service" && rm "$TUNNELS/$NAME.conf"; fi; fi;; 9) doctor;; 10) /root/haproxy-manager.sh;; 11) configure yes;; 12) if choose; then shopt -s nullglob; files=("$BACKUPS/$NAME."*.conf); if ((${#files[@]})); then select f in "${files[@]}"; do [[ -n ${f:-} ]] || continue; old=$(mktemp); cp "$TUNNELS/$NAME.conf" "$old"; backup "$NAME"; cp "$f" "$TUNNELS/$NAME.conf"; if ! systemctl restart "gre-tunnel@$NAME.service"; then cp "$old" "$TUNNELS/$NAME.conf"; systemctl restart "gre-tunnel@$NAME.service"; fi; rm "$old"; break; done; else echo 'No backups'; fi; shopt -u nullglob; fi;; 0) return;; *) echo 'Invalid option';; esac; read -r -p 'Press Enter...' _ || return; done; }
case ${1:-menu} in menu) menu;; list) list;; doctor) doctor;; *) echo 'Usage: gre-manager [menu|list|doctor]';; esac
