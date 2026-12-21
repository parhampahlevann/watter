#!/usr/bin/env bash
# =====================================================================
#  WaterWall Tunnel Manager (Pro Edition)
#  Server = Iran (ports are forwarded here)  |  Client = Foreign (Kharej)
#  Modes : Reverse (Kharej -> Iran)  |  Direct (Iran -> Kharej)
#  Proto : TCP (+ optional UDP)
#  Core  : https://github.com/radkesvat/WaterWall (tested on v1.6.4)
# =====================================================================

WW_DIR="${WW_DIR:-/etc/waterwall}"
SERVICE_NAME="waterwall"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
STATE_FILE="${WW_DIR}/tunnel.env"
REPO="radkesvat/WaterWall"
MAX_PORTS=400

PROFILE="${PROFILE:-balanced}"
TCP_RX_KIB="${TCP_RX_KIB:-auto}"
TLS_VERIFY="${TLS_VERIFY:-0}"
PROTO_UUID="${PROTO_UUID:-}"
TRANSPORTS=(mux mux-credit mux-rotate tcp preconnect raw keepalive fisher
  kcp kcp-fec kcp-obfs kcp-tls gns gns-obfs enet quic stripe stripe-tls
  halfduplex halfduplex-quic bgp4 obfs encryption encryption-aes tls tls-frag
  ws wss http2 http-split rtmp rtmps reality http1 ws-h2 vmess vless-tls trojan-tls)
BENCH_SPAN=$((10 * ${#TRANSPORTS[@]} + 1))
MIN_UNUSED="${MIN_UNUSED:-4}"
# Carrier TCP connections per worker for Mux mode (empty = balanced default of 2).
MUX_CONNS="${MUX_CONNS:-}"
TRANSPORT="${TRANSPORT:-mux}"
WORKERS="${WORKERS:-0}"

# Optional transport parameters (persisted in tunnel.env).
STRIPE_CONNS="${STRIPE_CONNS:-4}"
FISHER_TRIES="${FISHER_TRIES:-2}"
FEC_DATA="${FEC_DATA:-10}"
FEC_PARITY="${FEC_PARITY:-3}"
GNS_RATE="${GNS_RATE:-104857600}"
PROTO_SECRET="${PROTO_SECRET:-}"
REALITY_SNI="${REALITY_SNI:-www.microsoft.com}"
REALITY_PORT="${REALITY_PORT:-443}"
QUIC_SNI="${QUIC_SNI:-quic.waterwall.local}"
OBFS_KEY="${OBFS_KEY:-165}"
WS_HOST="${WS_HOST:-www.cloudflare.com}"
WS_PATH="${WS_PATH:-/ws}"
BENCH_BASE="${BENCH_BASE:-34000}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()  { echo -e "${CYAN}[i]${NC} $*"; }
ok()    { echo -e "${GREEN}[✓]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
err()   { echo -e "${RED}[✗]${NC} $*" >&2; }
pause() { echo; read -rp "Press Enter to continue..." _; }

# ---------------------------------------------------------------------
#  Helpers
# ---------------------------------------------------------------------
require_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Run this script as root (sudo bash $0)"
    exit 1
  fi
}

install_deps() {
  local missing_cmds=() pkg_list=() c
  for c in curl unzip jq openssl ss sysctl; do
    command -v "$c" >/dev/null 2>&1 || missing_cmds+=("$c")
  done
  [[ ${#missing_cmds[@]} -eq 0 ]] && return 0

  if command -v apt-get >/dev/null 2>&1; then
    for c in "${missing_cmds[@]}"; do
      case "$c" in
        ss)     pkg_list+=("iproute2") ;;
        sysctl) pkg_list+=("procps") ;;
        *)      pkg_list+=("$c") ;;
      esac
    done
    pkg_list+=("ca-certificates")
    info "Installing dependencies: ${pkg_list[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkg_list[@]}" >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
    for c in "${missing_cmds[@]}"; do
      case "$c" in
        ss)     pkg_list+=("iproute") ;;
        sysctl) pkg_list+=("procps-ng") ;;
        *)      pkg_list+=("$c") ;;
      esac
    done
    pkg_list+=("ca-certificates")
    info "Installing dependencies: ${pkg_list[*]}"
    if command -v dnf >/dev/null 2>&1; then
      dnf install -y "${pkg_list[@]}" >/dev/null 2>&1 || true
    else
      yum install -y "${pkg_list[@]}" >/dev/null 2>&1 || true
    fi
  elif command -v apk >/dev/null 2>&1; then
    for c in "${missing_cmds[@]}"; do
      case "$c" in
        ss)     pkg_list+=("iproute2") ;;
        sysctl) pkg_list+=("procps") ;;
        *)      pkg_list+=("$c") ;;
      esac
    done
    pkg_list+=("ca-certificates")
    info "Installing dependencies: ${pkg_list[*]}"
    apk add --no-cache "${pkg_list[@]}" >/dev/null 2>&1 || true
  fi

  for c in curl unzip jq openssl sha256sum timeout; do
    command -v "$c" >/dev/null 2>&1 || { err "Could not install '$c'. Install it manually."; return 1; }
  done
  for c in ss sysctl; do
    command -v "$c" >/dev/null 2>&1 || warn "Optional tool '$c' not available; some checks/features may be skipped."
  done
}

valid_ipv4() {
  local ip=$1 o
  [[ $ip =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do
    [[ $o =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}

valid_ipv6() {
  local ip=$1
  [[ $ip == *:* ]] || return 1
  [[ $ip =~ ^[0-9a-fA-F:]+$ ]] || return 1
  [[ $ip == *:::* ]] && return 1

  if [[ $ip == *::* ]]; then
    local rest=${ip#*::}
    [[ $rest == *::* ]] && return 1
    local left=${ip%%::*} right=${ip#*::}
    [[ $left == :* || $left == *: || $right == :* || $right == *: ]] && return 1
    local -a lparts=() rparts=()
    local p count=0
    if [[ -n $left ]]; then
      IFS=':' read -ra lparts <<< "$left"
      for p in "${lparts[@]}"; do
        [[ $p =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        count=$((count + 1))
      done
    fi
    if [[ -n $right ]]; then
      IFS=':' read -ra rparts <<< "$right"
      for p in "${rparts[@]}"; do
        [[ $p =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        count=$((count + 1))
      done
    fi
    (( count <= 7 )) || return 1
    return 0
  fi

  [[ $ip == :* || $ip == *: ]] && return 1
  local -a parts=()
  local p
  IFS=':' read -ra parts <<< "$ip"
  (( ${#parts[@]} == 8 )) || return 1
  for p in "${parts[@]}"; do
    [[ $p =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
  done
  return 0
}

valid_ip() {
  local ip=$1
  valid_ipv4 "$ip" || valid_ipv6 "$ip"
}

# Rejects leading zeros so numbers are safe for bash arithmetic and strict JSON.
valid_port() {
  [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

# True if this kernel has IPv6 enabled ("::" works as dual-stack wildcard bind).
ipv6_supported() {
  [[ -f /proc/net/if_inet6 ]] || return 1
  local d
  d=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 0)
  [[ $d == 1 ]] && return 1
  return 0
}

# Parses "443,8080, 2053" or ranges "8000-8005" into global array PORTS (unique, ordered)
parse_ports() {
  local raw=$1 part start end p
  local -a parts=() result=()
  local -A seen=()
  [[ ${#raw} -le 16384 && $raw != *$'\n'* && ! $raw =~ [0-9][[:space:]]+[0-9] ]] || return 1
  raw=${raw//[[:space:]]/}
  [[ -n $raw && $raw != ,* && $raw != *, && $raw != *,,* ]] || return 1
  IFS=',' read -ra parts <<< "$raw"
  for part in "${parts[@]}"; do
    start=${part%%-*}; end=${part#*-}
    valid_port "$start" && valid_port "$end" && (( start <= end && end - start < MAX_PORTS )) || return 1
    for ((p=start; p<=end; ++p)); do
      [[ -n ${seen[$p]:-} ]] && continue
      seen[$p]=1; result+=("$p")
      (( ${#result[@]} <= MAX_PORTS )) || return 1
    done
  done
  PORTS=("${result[@]}")
}

port_in_use() {
  local proto=$1 port=$2
  command -v ss >/dev/null 2>&1 || return 1
  if [[ $proto == tcp ]]; then
    ss -Hltn "sport = :$port" 2>/dev/null | grep -q .
  else
    ss -Hlun "sport = :$port" 2>/dev/null | grep -q .
  fi
}

ask() {   # ask "prompt" default -> REPLY
  local prompt=$1 def=$2
  if [[ -n $def ]]; then read -rp "$prompt [$def]: " REPLY || exit 1; REPLY=${REPLY:-$def}
  else read -rp "$prompt: " REPLY || exit 1; fi
}

ask_yn() { # ask_yn "prompt" y|n
  local def=$2 r
  read -rp "$1 [$( [[ $def == y ]] && echo Y/n || echo y/N )]: " r || exit 1
  r=${r:-$def}
  [[ $r =~ ^[Yy] ]]
}

cpu_count() {
  local n
  n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
  [[ $n =~ ^[1-9][0-9]*$ ]] || n=2
  echo "$n"
}

# Tune peer sockets only. Local application sockets retain their kernel defaults.
fast_tcp() {
  [[ $PROFILE == tcp-fast && $1 != halfduplex* ]] && ! transport_uses_udp_carrier "$1"
}

tcp_peer_receive() {
  local tr=$1 kib=$TCP_RX_KIB
  if ! fast_tcp "$tr"; then echo "$TCP_BUF"; return; fi
  if [[ $kib == auto ]]; then
    # Mux parents are long-lived. Let Linux grow each receive window with demand.
    if transport_uses_mux "$tr"; then echo false; return; fi
    kib=4096
  fi
  # A too-small rmem_max should not silently pin a TCP connection to a tiny window.
  if (( kib > 0 && kib * 1024 <= TCP_RX_LIMIT )); then echo "$((kib * 1024))"
  else echo false; fi
}

tcp_spares() {
  local tr=$1 n=$2
  if fast_tcp "$tr" && (( n < 16 )); then n=16; fi
  echo "$n"
}

compute_mux_conns() {
  if [[ -n ${MUX_CONNS:-} && ${MUX_CONNS} =~ ^[1-9][0-9]*$ ]]; then
    echo "$MUX_CONNS"
    return
  fi
  if fast_tcp "${1:-$TRANSPORT}"; then
    # Keep at least four parent slots in total, one or more on each worker.
    local workers=${2:-}
    [[ -n $workers ]] || workers=$(effective_workers "${1:-$TRANSPORT}")
    echo "$(( (4 + workers - 1) / workers ))"
    return
  fi
  # Two warm carrier connections per worker balance throughput and resource use.
  # MUX_CONNS can override this if live benchmarks justify more parallel carriers.
  case "$PROFILE" in lossy) echo 1 ;; bulk) echo 3 ;; *) echo 2 ;; esac
}

# Populates global arrays:
#   TUNNEL_TCP_PORTS / TUNNEL_UDP_PORTS (logical user TCP/UDP tunnel ports)
#   TUNNEL_CARRIER_TCP / TUNNEL_CARRIER_UDP (actual L4 listener sockets needed for firewall & overlap checks)
compute_tunnel_ports() {
  local base=${1:-$BASE} udp=${2:-$UDP} mode=${3:-$MODE} transport=${4:-$TRANSPORT}
  local p i=0 tp utp
  local need_tcp_consolidated=0 need_udp_consolidated=0
  TUNNEL_TCP_PORTS=()
  TUNNEL_UDP_PORTS=()
  TUNNEL_CARRIER_TCP=()
  TUNNEL_CARRIER_UDP=()

  _add_carrier_l4() { # proto_port secondary_udp_port transport
    local p_main=$1 p_dn=$2 tr=$3
    case "$tr" in
      kcp|kcp-fec|kcp-obfs|kcp-tls|gns|gns-obfs|enet|quic)
        TUNNEL_CARRIER_UDP+=("$p_main")
        ;;
      halfduplex|halfduplex-quic)
        TUNNEL_CARRIER_TCP+=("$p_main")
        TUNNEL_CARRIER_UDP+=("$p_dn")
        ;;
      *)
        TUNNEL_CARRIER_TCP+=("$p_main")
        ;;
    esac
  }

  for p in "${PORTS[@]}"; do
    i=$((i + 1))
    if [[ $transport == raw ]]; then
      tp=$((base + i))
      TUNNEL_TCP_PORTS+=("$tp")
      _add_carrier_l4 "$tp" 0 "raw"
      if [[ $udp == 1 ]]; then
        if [[ $mode == direct ]]; then
          TUNNEL_UDP_PORTS+=("$tp")
          TUNNEL_CARRIER_UDP+=("$tp")
        else
          utp=$((base + 500 + i))
          TUNNEL_UDP_PORTS+=("$utp")
          _add_carrier_l4 "$utp" 0 "raw"
        fi
      fi
    else
      need_tcp_consolidated=1
      [[ $udp == 1 ]] && need_udp_consolidated=1
    fi
  done

  if (( need_tcp_consolidated )); then
    TUNNEL_TCP_PORTS=("$base")
    _add_carrier_l4 "$base" "$((base + 450))" "$transport"
  fi
  if (( need_udp_consolidated )); then
    TUNNEL_UDP_PORTS=("$((base + 500))")
    _add_carrier_l4 "$((base + 500))" "$((base + 950))" "$transport"
  fi
}

tunnel_port_overlaps_user_ports() {
  local base=$1 udp=$2 mode=$3 transport=$4
  compute_tunnel_ports "$base" "$udp" "$mode" "$transport"
  local tp up
  local -A used=()
  for up in "${PORTS[@]}"; do used[$up]=1; done
  for tp in "${TUNNEL_CARRIER_TCP[@]}" "${TUNNEL_CARRIER_UDP[@]}"; do
    if ! valid_port "$tp" || [[ -n ${used[$tp]:-} ]]; then return 0; fi
  done
  return 1
}

format_ports_preview() {
  local -a arr=("$@")
  if (( ${#arr[@]} == 0 )); then
    echo "none"
  elif (( ${#arr[@]} <= 12 )); then
    echo "${arr[*]}"
  else
    echo "${arr[0]}..${arr[-1]} (${#arr[@]} ports)"
  fi
}

# ---------------------------------------------------------------------
#  Core download (latest release)
# ---------------------------------------------------------------------
pick_asset_candidates() {
  local arch; arch=$(uname -m)
  local has_avx512=0 has_avx2=0
  grep -qw avx512f /proc/cpuinfo 2>/dev/null && has_avx512=1
  grep -qw avx2 /proc/cpuinfo 2>/dev/null && has_avx2=1
  case "$arch" in
    x86_64|amd64)
      if (( has_avx512 )); then
        echo "Waterwall-linux-clang-avx512f-x64.zip Waterwall-linux-clang-x64.zip Waterwall-linux-gcc-x64.zip Waterwall-linux-gcc-x64-old-cpu.zip"
      elif (( has_avx2 )); then
        echo "Waterwall-linux-clang-x64.zip Waterwall-linux-gcc-x64.zip Waterwall-linux-gcc-x64-old-cpu.zip"
      else
        echo "Waterwall-linux-gcc-x64-old-cpu.zip Waterwall-linux-gcc-x64.zip"
      fi ;;
    aarch64|arm64)
      echo "Waterwall-linux-gcc-arm64.zip Waterwall-linux-gcc-arm64-old-cpu.zip" ;;
    *) echo "" ;;
  esac
}

verify_zip() {
  local sum
  [[ $2 =~ ^[a-fA-F0-9]{64}$ ]] || return 1
  sum=$(sha256sum < "$1") && [[ ${sum%% *} == "${2,,}" ]]
}

stage_binary() {
  local zip=$1 tag=$2 digest=$3 bin="$WW_DIR/Waterwall"
  verify_zip "$zip" "$digest" || { err "Archive SHA-256 mismatch."; return 1; }
  unzip -p "$zip" Waterwall > "$bin" && chmod 755 "$bin" &&
    timeout 10 "$bin" --version >/dev/null 2>&1 || { rm -f "$bin"; return 1; }
  printf '%s\n' "$tag" > "$WW_DIR/VERSION"
}

release_digest() {
  case "$1" in
    Waterwall-linux-clang-avx512f-x64.zip) echo b6177fb9318e41665a20b96650d82ba00be8ab6000f53e95b28843ba8f91b0a8 ;;
    Waterwall-linux-clang-x64.zip) echo 5a75f4c002b98b72e75f0c6ca15d8c1847799b3d8633d30b8e97fb5580a369fd ;;
    Waterwall-linux-gcc-arm64-old-cpu.zip) echo 020e18d963e1175943b43557b2ced18c8083b73f692987841807db7ce04fd3dd ;;
    Waterwall-linux-gcc-arm64.zip) echo 612f67655757e5746c4dd4003f43e3adfbdf6816c925e135cf7c2f3539ea37ea ;;
    Waterwall-linux-gcc-x64-old-cpu.zip) echo 63e4b4dc2dcb646f28380d140b333b052563165603e38ad99e7d11dec21812b3 ;;
    Waterwall-linux-gcc-x64.zip) echo c271b060f65e383ca0ddcb15e7f8687aeee1dca65794ef311505f65242788815 ;;
    *) return 1 ;;
  esac
}

download_core() {
  local zip="$WW_DIR/ww.zip" tag=v1.6.4 cand url candidates digest json="" local_zip
  if ask_yn "Install from a local official Linux zip?" n; then
    ask "Full zip path" ""; local_zip=$REPLY
    [[ -f $local_zip ]] || { err "Archive missing"; return 1; }
    digest=$(release_digest "${local_zip##*/}") || digest=""
    if [[ -z $digest ]] || ! verify_zip "$local_zip" "$digest"; then
      ask "Trusted SHA-256 from the release (64 hex digits)" ""
      digest=$REPLY; tag=manual
    fi
    stage_binary "$local_zip" "$tag" "$digest"
    return
  fi
  candidates=$(pick_asset_candidates)
  [[ -n $candidates ]] || { err "Unsupported CPU architecture."; return 1; }
  if [[ ${1:-install} == update ]]; then
    json=$(curl -q -fsSL --proto '=https' --max-time 25 "https://api.github.com/repos/$REPO/releases/latest") || return 1
    tag=$(jq -er '.tag_name' <<< "$json") || return 1
    [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  fi
  for cand in $candidates; do
    if [[ $tag == v1.6.4 ]]; then
      digest=$(release_digest "$cand") || continue
    else
      digest=$(jq -er --arg n "$cand" '.assets[] | select(.name==$n) | .digest | select(startswith("sha256:")) | .[7:]' <<< "$json") || continue
    fi
    url="https://github.com/$REPO/releases/download/$tag/$cand"
    info "Downloading $tag ($cand)"
    if curl -q -fL --proto '=https' --retry 2 --connect-timeout 12 --max-time 300 -o "$zip" "$url" &&
       stage_binary "$zip" "$tag" "$digest"; then
      rm -f "$zip"; return 0
    fi
    warn "Could not verify or start this build. Trying the next compatible build."
  done
  err "No usable verified binary. Try the offline option."
  return 1
}

# ---------------------------------------------------------------------
#  Config generation & transport metadata
# ---------------------------------------------------------------------
effective_workers() {
  if [[ ${WORKERS:-0} != 0 ]]; then echo "$WORKERS"; return; fi
  # Multi-worker reverse UDP timed out intermittently in loopback testing.
  if [[ ${MODE:-} == reverse && ${UDP:-0} == 1 ]]; then echo 1; return; fi
  local n cap=4
  n=$(cpu_count)
  case "$PROFILE" in lossy) cap=2 ;; bulk) cap=8 ;; esac
  case "${1:-$TRANSPORT}" in
    raw) (( ${#PORTS[@]} > 32 )) && cap=1 ;;
    stripe|stripe-tls|halfduplex|halfduplex-quic) (( cap > 2 )) && cap=2 ;;
  esac
  (( n > cap )) && n=$cap
  echo "$n"
}

set_profile() {
  local wm=0 rm=0 target=4194304
  read -r wm < /proc/sys/net/core/wmem_max 2>/dev/null || wm=0
  read -r rm < /proc/sys/net/core/rmem_max 2>/dev/null || rm=0
  TCP_RX_LIMIT=$rm
  (( wm < target )) && target=$wm
  (( rm < target )) && target=$rm
  UDP_BUF=false; TCP_BUF=false
  (( target >= 524288 )) && UDP_BUF=$target
  [[ ${WW_TCP_LARGE_BUF:-0} != 1 ]] || TCP_BUF=$UDP_BUF
  local mtu=1300 ack=1 window=4096 cwnd=128 bypass=false
  PING_MS=10000; TOL_MS=35000; Q_PACKET=1350; Q_WINDOW=8388608
  MUX_CHILD=16777216; MUX_PARENT=67108864; WRITE_HIGH=4194304
  WRITE_LOW=1048576; WRITE_MAX=16777216; SPARE_MS=40000
  UDP_PING=4000; UDP_DEAD=12000
  case "$PROFILE" in
    lossy)
      mtu=1250; cwnd=32; window=2048; PING_MS=8000; TOL_MS=48000
      UDP_PING=6000; UDP_DEAD=28000
      Q_PACKET=1200; Q_WINDOW=4194304; MUX_CHILD=8388608; MUX_PARENT=33554432
      WRITE_HIGH=2097152; WRITE_LOW=524288; WRITE_MAX=8388608 ;;
    bulk)
      # Use only on managed links with external rate control.
      mtu=1340; window=8192; ack=4; bypass=true; Q_WINDOW=16777216
      MUX_CHILD=33554432; MUX_PARENT=134217728; WRITE_HIGH=8388608
      WRITE_LOW=2097152; WRITE_MAX=33554432; SPARE_MS=45000 ;;
    balanced|tcp-fast) ;;
    *) err "Unknown link profile"; return 1 ;;
  esac
  KCP_OPTIONS="\"kcp-nodelay\": true, \"kcp-interval-ms\": 10, \"kcp-resend\": 2, \"kcp-no-congestion-control\": $bypass, \"kcp-send-window\": $window, \"kcp-recv-window\": $window, \"kcp-initial-cwnd\": $cwnd, \"kcp-rx-minrto-ms\": 30, \"kcp-ack-batch\": $ack, \"send-mtu\": $mtu, \"ping-interval-ms\": $UDP_PING, \"no-recv-timeout-ms\": $UDP_DEAD"
  GNS_OPTIONS="\"send-mtu\": $mtu, \"no-recv-timeout-ms\": $UDP_DEAD, \"send-rate\": $GNS_RATE, \"send-buffer-limit\": 8388608, \"receive-buffer-limit\": 16777216, \"carrier-queue-limit\": 1024"
  ENET_OPTIONS="\"send-mtu\": $mtu, \"ping-interval-ms\": $UDP_PING, \"no-recv-timeout-ms\": $UDP_DEAD, \"incoming-bandwidth\": 0, \"outgoing-bandwidth\": 0, \"send-buffer-limit\": 4194304, \"receive-buffer-limit\": 8388608, \"carrier-queue-limit\": 1024"
}

json_port_expr() {
  local -a ports=("$@")
  if (( ${#ports[@]} == 1 )); then
    echo "${ports[0]}"
  else
    local joined
    joined=$(IFS=,; echo "${ports[*]}")
    echo "[$joined]"
  fi
}

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/}
  s=${s//$'\r'/}
  printf '%s' "$s"
}

whitelist_json() {
  local peer=$1
  [[ -n $peer ]] || return 0
  if [[ $peer == *:* ]]; then
    printf ', "whitelist": ["%s/128"]' "$peer"
  else
    printf ', "whitelist": ["%s/32", "::ffff:%s/128"]' "$peer" "$peer"
  fi
}

transport_uses_mux() {
  case "${1:-$TRANSPORT}" in
    tcp|raw|preconnect|keepalive) return 1 ;;
    *) return 0 ;;
  esac
}

mux_mode_label() {
  if ! transport_uses_credit_mux "$1"; then echo "Reactive+Splice"
  elif fast_tcp "$1"; then echo "Credit+Full window"
  else echo "Credit+Adaptive"; fi
}

transport_uses_credit_mux() {
  case "${1:-$TRANSPORT}" in
    mux-credit|mux-rotate|quic|halfduplex-quic|http1|ws-h2|vmess|vless-tls|trojan-tls) return 0 ;;
    *) return 1 ;;
  esac
}

transport_uses_udp_carrier() {
  case "${1:-$TRANSPORT}" in
    kcp|kcp-fec|kcp-obfs|kcp-tls|gns|gns-obfs|enet|quic) return 0 ;;
    *) return 1 ;;
  esac
}

transport_uses_cert() {
  case "${1:-$TRANSPORT}" in
    quic|kcp-tls|stripe-tls|halfduplex-quic|tls|tls-frag|wss|http2|http-split|rtmps|http1|ws-h2|vless-tls|trojan-tls) return 0 ;;
    *) return 1 ;;
  esac
}

transport_label() {
  case "${1:-$TRANSPORT}" in
    mux)             echo "Mux (Reactive TCP Pool + Splice)" ;;
    mux-credit)      echo "Credit Mux (Adaptive Window + Anti-Stall)" ;;
    mux-rotate)      echo "Mux Rotate (20s Timer + Credit)" ;;
    tcp)             echo "Plain Fast TCP (PreConnect + unencrypted)" ;;
    preconnect)      echo "PreConnect Fast-Pool (1:1 warm TCP)" ;;
    raw)             echo "Raw (1:1 plain TCP + native UDP)" ;;
    keepalive)       echo "KeepAlive TCP (1:1 + ping watchdog)" ;;
    fisher)          echo "ConnectionFisher (Races ${FISHER_TRIES:-2}x TCP + Mux)" ;;
    kcp)             echo "KCP + Mux" ;;
    kcp-fec)         echo "KCP + FEC (Reed-Solomon ${FEC_DATA:-10}/${FEC_PARITY:-3} + Mux)" ;;
    kcp-obfs)        echo "KCP + XOR Obfs (Anti-UDP DPI + Mux)" ;;
    kcp-tls)         echo "KCP + TLS 1.3 (Encrypted UDP + Mux)" ;;
    gns)             echo "GNS (Valve AES-256-GCM UDP + Mux)" ;;
    gns-obfs)        echo "GNS + XOR Obfs (XOR wrapper + Mux)" ;;
    enet)            echo "ENet (Reliable UDP 1.3 + Mux)" ;;
    quic)            echo "QUIC v1 (TLS 1.3 + BBRv2 UDP + Credit Mux)" ;;
    stripe)          echo "ConnectionStripe (${STRIPE_CONNS:-4}x TCP + Mux)" ;;
    stripe-tls)      echo "ConnectionStripe + TLS 1.3 (${STRIPE_CONNS:-4}x TLS + Mux)" ;;
    halfduplex)      echo "HalfDuplex (TCP up + KCP dn + Mux)" ;;
    halfduplex-quic) echo "HalfDuplex (TLS up + QUIC/BBRv2 dn + Credit Mux)" ;;
    bgp4)            echo "BGP4 (BGP framing camouflage + Mux)" ;;
    obfs)            echo "Obfuscator (XOR+TLS hdr + Mux)" ;;
    encryption)      echo "Encryption (ChaCha20-Poly1305 + Mux)" ;;
    encryption-aes)  echo "Encryption (AES-256-GCM HW + Mux)" ;;
    tls)             echo "TLS 1.3 (Chrome FP + Tickets + Mux)" ;;
    tls-frag)        echo "TLS 1.3 + ClientHello Frag (Anti-SNI DPI + Mux)" ;;
    ws)              echo "WebSocket (HTTP/1.1 WS + Mux)" ;;
    wss)             echo "WebSocket + TLS 1.3 (WSS + Mux)" ;;
    http2)           echo "HTTP/2 + TLS 1.3 (h2 POST + Mux)" ;;
    http-split)      echo "HTTP/1.1 Split + TLS 1.3 (POST+GET + Mux)" ;;
    rtmp)            echo "RTMP (Media Stream + Mux)" ;;
    rtmps)           echo "RTMPS (RTMP + TLS 1.3 + Mux)" ;;
    reality)         echo "Reality v2 (Cover-Site TLS 1.3 + AEAD + Mux)" ;;
    http1)           echo "HTTP/1.1 POST over TLS + Credit Mux" ;;
    ws-h2)           echo "WebSocket over HTTP/2 TLS + Credit Mux" ;;
    vmess)           echo "VMess AEAD over TCP + Credit Mux" ;;
    vless-tls)       echo "VLESS over TLS + Credit Mux" ;;
    trojan-tls)      echo "Trojan over TLS + Credit Mux" ;;
    *)               echo "${1:-unknown}" ;;
  esac
}

transport_index() {
  local i
  for i in "${!TRANSPORTS[@]}"; do
    if [[ ${TRANSPORTS[i]} == "${1:-$TRANSPORT}" ]]; then echo "$((i+1))"; return; fi
  done
  return 1
}

write_core_json() {
  local transport_mode="mux" workers_override=""
  while [[ ${1:-} == --* ]]; do
    case "$1" in
      --transport) transport_mode=$2; shift 2 ;;
      --workers)   workers_override=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  local files=("$@") list="" f splice_val=true workers_val dns_strat="prefer-ipv4"
  [[ $transport_mode == halfduplex || $transport_mode == halfduplex-quic ]] && splice_val=false
  workers_val=${workers_override:-$(effective_workers "$transport_mode")}
  [[ ${IPV6:-1} == 0 ]] && dns_strat="only-ipv4"
  for f in "${files[@]}"; do list+="\"$f\","; done
  list=${list%,}
  cat > "$WW_DIR/core.json" <<EOF
{
  "log": {
    "path": "log/",
    "internal": { "loglevel": "WARN",  "file": "internal.log", "console": false },
    "core":     { "loglevel": "WARN",  "file": "core.log",     "console": false },
    "network":  { "loglevel": "ERROR", "file": "network.log",  "console": false },
    "dns":      { "loglevel": "ERROR", "file": "dns.log",      "console": false }
  },
  "dns": {
    "domain-strategy": "$dns_strat"
  },
  "misc": {
    "workers": $workers_val,
    "ram-profile": "server",
    "mtu": 1500,
    "splice": $splice_val,
    "tcp-tune": false,
    "try-enabling-bbr": false,
    "libs-path": "libs/"
  },
  "configs": [ $list ]
}
EOF
}

mux_client_node_json() { # node_name next_node per_worker [transport]
  local name=$1 next=$2 per_worker=$3 tr=${4:-${TRANSPORT:-mux}}
  local mode_fields flow_fields="" ping=$PING_MS tolerance=$TOL_MS
  if transport_uses_udp_carrier "$tr" || [[ $tr == halfduplex* ]]; then
    ping=$UDP_PING; tolerance=$UDP_DEAD
  fi
  if [[ $tr == mux-rotate ]]; then
    mode_fields='"mode": "timer",
        "connection-duration-ms": 20000,'
  else
    mode_fields="\"mode\": \"fixed-connections-count\",
        \"per-worker-connections-count\": $per_worker,"
  fi
  if transport_uses_credit_mux "$tr"; then
    flow_fields='"flow-control": "credit",
        "adaptive-window": true,'
    if fast_tcp "$tr"; then flow_fields='"flow-control": "credit",
        "adaptive-window": false,'; fi
  fi
  cat <<EOF
{ "name": "$name", "type": "MuxClient",
      "settings": {
        $mode_fields
        $flow_fields
        "keepalive": true,
        "ping-interval": $ping,
        "tolerance-ms": $tolerance,
        "max-children": $((MUX_PARENT / 65536)),
        "child-buffer-limit": $MUX_CHILD,
        "child-buffer-resume-threshold": $WRITE_LOW,
        "parent-buffer-limit": $MUX_PARENT,
        "parent-write-buffer-pause-threshold": $WRITE_HIGH,
        "parent-write-buffer-resume-threshold": $WRITE_LOW,
        "parent-write-buffer-limit": $WRITE_MAX
      }, "next": "$next" }
EOF
}

mux_server_node_json() { # node_name next_node [transport]
  local name=$1 next=$2 tr=${3:-${TRANSPORT:-mux}}
  local flow_fields=""
  if transport_uses_credit_mux "$tr"; then
    flow_fields='"flow-control": "credit",
        "adaptive-window": true,'
    if fast_tcp "$tr"; then flow_fields='"flow-control": "credit",
        "adaptive-window": false,'; fi
  fi
  cat <<EOF
{ "name": "$name", "type": "MuxServer",
      "settings": {
        $flow_fields
        "keepalive": true,
        "max-children": $((MUX_PARENT / 65536)),
        "child-buffer-limit": $MUX_CHILD,
        "child-buffer-resume-threshold": $WRITE_LOW,
        "parent-buffer-limit": $MUX_PARENT,
        "parent-write-buffer-pause-threshold": $WRITE_HIGH,
        "parent-write-buffer-resume-threshold": $WRITE_LOW,
        "parent-write-buffer-limit": $WRITE_MAX
      }, "next": "$next" }
EOF
}

# Emits responder-side carrier node(s) ending WITHOUT a trailing comma.
# Next target receiving reconstructed byte stream is $target_node.
responder_carrier_nodes() { # t udn wl transport target_node
  local t=$1 udn=$2 wl=$3 tr=$4 target=$5
  local sec_esc sni_esc cert_esc key_esc ws_esc ws_path_esc dns_strat
  sec_esc=$(json_escape "${PROTO_SECRET:-}")
  sni_esc=$(json_escape "${REALITY_SNI:-www.microsoft.com}")
  local cert=quic.crt key=quic.key
  if [[ $TLS_VERIFY == 1 ]]; then cert=fullchain.pem; key=privkey.pem; fi
  cert_esc=$(json_escape "${LIVE_DIR:-$WW_DIR}/certs/$cert")
  key_esc=$(json_escape "${LIVE_DIR:-$WW_DIR}/certs/$key")
  ws_esc=$(json_escape "${WS_HOST:-www.cloudflare.com}")
  ws_path_esc=$(json_escape "${WS_PATH:-/ws}")
  dns_strat=$( [[ ${IPV6:-1} == 0 ]] && echo "only-ipv4" || echo "prefer-ipv4" )

  local peer_rx; peer_rx=$(tcp_peer_receive "$tr")
  local tcp_buf; tcp_buf="\"nodelay\": true, \"large-send-buffer\": $TCP_BUF, \"large-recv-buffer\": $peer_rx"
  local udp_buf="\"large-send-buffer\": $UDP_BUF, \"large-recv-buffer\": $UDP_BUF"
  local quic_opt="\"cert-file\": \"$cert_esc\", \"key-file\": \"$key_esc\", \"protocol\": \"h3\", \"max-packet-size\": $Q_PACKET, \"receive-window-bytes\": $Q_WINDOW, \"max-buffered-bytes\": 33554432, \"max-buffered-buffers\": 4096, \"idle-timeout-ms\": $UDP_DEAD"

  case "$tr" in
    keepalive)
      cat <<EOF
    { "name": "ka_s", "type": "KeepAliveServer",
      "settings": {}, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "ka_s" }
EOF
      ;;
    fisher)
      cat <<EOF
    { "name": "fisher_s", "type": "ConnectionFisherServer",
      "settings": {}, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "fisher_s" }
EOF
      ;;
    kcp)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": false, $KCP_OPTIONS }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    kcp-fec)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": true, "fec-data-shards": ${FEC_DATA:-10}, "fec-parity-shards": ${FEC_PARITY:-3}, $KCP_OPTIONS }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    kcp-obfs)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": false, $KCP_OPTIONS }, "next": "$target" },
    { "name": "obf_s", "type": "ObfuscatorServer",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "kcp_s" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "obf_s" }
EOF
      ;;
    kcp-tls)
      cat <<EOF
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["h2", "http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "$target" },
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": false, $KCP_OPTIONS }, "next": "tls_s" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    gns)
      cat <<EOF
    { "name": "gns_s", "type": "GnsServer",
      "settings": { $GNS_OPTIONS }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "gns_s" }
EOF
      ;;
    gns-obfs)
      cat <<EOF
    { "name": "gns_s", "type": "GnsServer",
      "settings": { $GNS_OPTIONS }, "next": "$target" },
    { "name": "obf_s", "type": "ObfuscatorServer",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "gns_s" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "obf_s" }
EOF
      ;;
    enet)
      cat <<EOF
    { "name": "enet_s", "type": "EnetServer",
      "settings": { $ENET_OPTIONS }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "enet_s" }
EOF
      ;;
    quic)
      cat <<EOF
    { "name": "quic_s", "type": "QuicServer",
      "settings": { $quic_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "quic_s" }
EOF
      ;;
    stripe)
      cat <<EOF
    { "name": "stripe_s", "type": "ConnectionStripeServer",
      "settings": { "max-connections": 32, "receive-window-bytes": 4194304, "max-buffered-bytes": 16777216 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "stripe_s" }
EOF
      ;;
    stripe-tls)
      cat <<EOF
    { "name": "stripe_s", "type": "ConnectionStripeServer",
      "settings": { "max-connections": 32, "receive-window-bytes": 4194304, "max-buffered-bytes": 16777216 }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["h2", "http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "stripe_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    halfduplex)
      cat <<EOF
    { "name": "hd_s_up", "type": "HalfDuplexServer",
      "settings": {}, "next": "$target" },
    { "name": "peer_in_up", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "hd_s_up" },
    { "name": "hd_s_dn", "type": "HalfDuplexServer",
      "settings": { "pair": "hd_s_up" } },
    { "name": "kcp_s_dn", "type": "KcpServer",
      "settings": { "fec": false, $KCP_OPTIONS }, "next": "hd_s_dn" },
    { "name": "peer_in_dn", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $udn, $udp_buf$wl }, "next": "kcp_s_dn" }
EOF
      ;;
    halfduplex-quic)
      cat <<EOF
    { "name": "hd_s_up", "type": "HalfDuplexServer",
      "settings": {}, "next": "$target" },
    { "name": "tls_s_up", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "hd_s_up" },
    { "name": "peer_in_up", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "tls_s_up" },
    { "name": "hd_s_dn", "type": "HalfDuplexServer",
      "settings": { "pair": "hd_s_up" } },
    { "name": "quic_s_dn", "type": "QuicServer",
      "settings": { $quic_opt }, "next": "hd_s_dn" },
    { "name": "peer_in_dn", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $udn, $udp_buf$wl }, "next": "quic_s_dn" }
EOF
      ;;
    bgp4)
      cat <<EOF
    { "name": "bgp_s", "type": "Bgp4Server",
      "settings": {}, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "bgp_s" }
EOF
      ;;
    obfs)
      cat <<EOF
    { "name": "obf_s", "type": "ObfuscatorServer",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": true }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "obf_s" }
EOF
      ;;
    encryption)
      cat <<EOF
    { "name": "enc_s", "type": "EncryptionServer",
      "settings": { "algorithm": "chacha20-poly1305", "password": "$sec_esc", "salt": "ww-tunnel", "kdf-iterations": 1000, "max-frame-size": 16356 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "enc_s" }
EOF
      ;;
    encryption-aes)
      cat <<EOF
    { "name": "enc_s", "type": "EncryptionServer",
      "settings": { "algorithm": "aes-256-gcm", "password": "$sec_esc", "salt": "ww-tunnel", "kdf-iterations": 1000, "max-frame-size": 16356 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "enc_s" }
EOF
      ;;
    tls|tls-frag)
      cat <<EOF
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["h2", "http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    ws)
      cat <<EOF
    { "name": "ws_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "http-version": 1, "websocket": true }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "ws_s" }
EOF
      ;;
    wss)
      cat <<EOF
    { "name": "ws_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "http-version": 1, "websocket": true }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "ws_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    http1|ws-h2)
      local http_opts='"http-version": 1, "method": "POST"' alpn=http/1.1
      if [[ $tr == ws-h2 ]]; then http_opts='"http-version": 2, "websocket": true'; alpn=h2; fi
      cat <<EOF
    { "name": "http_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", $http_opts, "status": 200 }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["$alpn"], "session-tickets": true }, "next": "http_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    vmess|vless-tls|trojan-tls)
      local node_type=VmessServer entry=auth_s auth="\"uuid\": \"$PROTO_UUID\""
      if [[ $tr != vmess ]]; then
        node_type=VlessServer; entry=tls_s
        if [[ $tr == trojan-tls ]]; then node_type=TrojanServer; auth="\"password\": \"$sec_esc\""; fi
        cat <<EOF
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-tickets": true }, "next": "auth_s" },
EOF
      fi
      cat <<EOF
    { "name": "auth_s", "type": "$node_type",
      "settings": { $auth, "connect": true, "udp": false }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "$entry" }
EOF
      ;;
    http2)
      cat <<EOF
    { "name": "http_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "method": "POST", "http-version": 2, "http2-data-limit": 16777216, "http2-stream-window": 16777216, "http2-connection-window": 33554432 }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["h2"], "session-cache": "builtin", "session-tickets": true }, "next": "http_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    http-split)
      cat <<EOF
    { "name": "http_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "http-version": 1, "http1-mode": "split", "no-split-upload-buffering-limit": true, "split": { "upload-method": "POST", "download-method": "GET", "id-placement": "query", "id-name": "sid", "direction-placement": "query", "direction-name": "part" } }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "http_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    rtmp)
      cat <<EOF
    { "name": "rtmp_s", "type": "RtmpServer",
      "settings": { "app": "waterwall", "stream": "tunnel", "peer-bandwidth-window": 4194304 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "rtmp_s" }
EOF
      ;;
    rtmps)
      cat <<EOF
    { "name": "rtmp_s", "type": "RtmpServer",
      "settings": { "app": "waterwall", "stream": "tunnel", "peer-bandwidth-window": 4194304 }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "rtmp_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    reality)
      cat <<EOF
    { "name": "visitor_site", "type": "TcpConnector",
      "settings": { "address": "$sni_esc", "port": ${REALITY_PORT:-443}, "dns-behaviour": { "resolve": true, "strategy": "$dns_strat" }, "nodelay": true, "large-send-buffer": $TCP_BUF, "large-recv-buffer": $TCP_BUF } },
    { "name": "reality_s", "type": "RealityServer",
      "settings": { "destination": "visitor_site", "password": "$sec_esc", "algorithm": "chacha20-poly1305", "sniffing-attempts": 8, "kdf-iterations": 1000 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "reality_s" }
EOF
      ;;
    *)
      cat <<EOF
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "$target" }
EOF
      ;;
  esac
}

# Emits initiator-side carrier node(s) ending WITHOUT a trailing comma.
# Entry node name is always "peer_tx".
initiator_carrier_nodes() { # peer_ip t udn transport
  local peer=$1 t=$2 udn=$3 tr=$4
  local sec_esc sni_esc quic_sni_esc ws_esc ws_path_esc sc
  sec_esc=$(json_escape "${PROTO_SECRET:-}")
  sni_esc=$(json_escape "${REALITY_SNI:-www.microsoft.com}")
  quic_sni_esc=$(json_escape "${QUIC_SNI:-quic.waterwall.local}")
  ws_esc=$(json_escape "${WS_HOST:-www.cloudflare.com}")
  ws_path_esc=$(json_escape "${WS_PATH:-/ws}")
  sc=${STRIPE_CONNS:-4}

  local peer_rx; peer_rx=$(tcp_peer_receive "$tr")
  local tcp_out; tcp_out="\"nodelay\": true, \"fastopen\": false, \"large-send-buffer\": $TCP_BUF, \"large-recv-buffer\": $peer_rx"
  local udp_out="\"large-send-buffer\": $UDP_BUF, \"large-recv-buffer\": $UDP_BUF"
  local verify=false
  [[ $TLS_VERIFY == 1 ]] && verify=true
  local quic_opt="\"sni\": \"$quic_sni_esc\", \"verify\": $verify, \"protocol\": \"h3\", \"max-packet-size\": $Q_PACKET, \"receive-window-bytes\": $Q_WINDOW, \"max-buffered-bytes\": 33554432, \"max-buffered-buffers\": 4096, \"idle-timeout-ms\": $UDP_DEAD"

  local rtmp_host=$peer
  [[ $peer == *:* ]] && rtmp_host="[$peer]"

  case "$tr" in
    keepalive)
      cat <<EOF
    { "name": "peer_tx", "type": "KeepAliveClient",
      "settings": { "ping-interval": $PING_MS, "sensitive-mode": true, "tolerance-ms": $TOL_MS }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    fisher)
      cat <<EOF
    { "name": "peer_tx", "type": "ConnectionFisherClient",
      "settings": { "simultaneous-tries-perline": ${FISHER_TRIES:-2} }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    kcp)
      cat <<EOF
    { "name": "peer_tx", "type": "KcpClient",
      "settings": { "fec": false, $KCP_OPTIONS }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    kcp-fec)
      cat <<EOF
    { "name": "peer_tx", "type": "KcpClient",
      "settings": { "fec": true, "fec-data-shards": ${FEC_DATA:-10}, "fec-parity-shards": ${FEC_PARITY:-3}, $KCP_OPTIONS }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    kcp-obfs)
      cat <<EOF
    { "name": "peer_tx", "type": "KcpClient",
      "settings": { "fec": false, $KCP_OPTIONS }, "next": "obf_c" },
    { "name": "obf_c", "type": "ObfuscatorClient",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    kcp-tls)
      cat <<EOF
    { "name": "peer_tx", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": $verify, "alpns": ["h2", "http/1.1"] }, "next": "kcp_c" },
    { "name": "kcp_c", "type": "KcpClient",
      "settings": { "fec": false, $KCP_OPTIONS }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    gns)
      cat <<EOF
    { "name": "peer_tx", "type": "GnsClient",
      "settings": { $GNS_OPTIONS }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    gns-obfs)
      cat <<EOF
    { "name": "peer_tx", "type": "GnsClient",
      "settings": { $GNS_OPTIONS }, "next": "obf_c" },
    { "name": "obf_c", "type": "ObfuscatorClient",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    enet)
      cat <<EOF
    { "name": "peer_tx", "type": "EnetClient",
      "settings": { $ENET_OPTIONS }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    quic)
      cat <<EOF
    { "name": "peer_tx", "type": "QuicClient",
      "settings": { $quic_opt }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    stripe)
      cat <<EOF
    { "name": "peer_tx", "type": "ConnectionStripeClient",
      "settings": { "connections": $sc, "receive-window-bytes": 4194304, "max-buffered-bytes": 16777216 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    stripe-tls)
      cat <<EOF
    { "name": "peer_tx", "type": "ConnectionStripeClient",
      "settings": { "connections": $sc, "receive-window-bytes": 4194304, "max-buffered-bytes": 16777216 }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": $verify, "alpns": ["h2", "http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    halfduplex)
      cat <<EOF
    { "name": "peer_tx", "type": "HalfDuplexClient",
      "settings": { "upload": "peer_sock_up", "download": "kcp_c_dn" } },
    { "name": "peer_sock_up", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } },
    { "name": "kcp_c_dn", "type": "KcpClient",
      "settings": { "fec": false, $KCP_OPTIONS }, "next": "peer_sock_dn" },
    { "name": "peer_sock_dn", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $udn, $udp_out } }
EOF
      ;;
    halfduplex-quic)
      cat <<EOF
    { "name": "peer_tx", "type": "HalfDuplexClient",
      "settings": { "upload": "tls_c_up", "download": "quic_c_dn" } },
    { "name": "tls_c_up", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": $verify, "alpns": ["http/1.1"] }, "next": "peer_sock_up" },
    { "name": "peer_sock_up", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } },
    { "name": "quic_c_dn", "type": "QuicClient",
      "settings": { $quic_opt }, "next": "peer_sock_dn" },
    { "name": "peer_sock_dn", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $udn, $udp_out } }
EOF
      ;;
    bgp4)
      cat <<EOF
    { "name": "peer_tx", "type": "Bgp4Client",
      "settings": {}, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    obfs)
      cat <<EOF
    { "name": "peer_tx", "type": "ObfuscatorClient",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": true }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    encryption)
      cat <<EOF
    { "name": "peer_tx", "type": "EncryptionClient",
      "settings": { "algorithm": "chacha20-poly1305", "password": "$sec_esc", "salt": "ww-tunnel", "kdf-iterations": 1000, "max-frame-size": 16356 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    encryption-aes)
      cat <<EOF
    { "name": "peer_tx", "type": "EncryptionClient",
      "settings": { "algorithm": "aes-256-gcm", "password": "$sec_esc", "salt": "ww-tunnel", "kdf-iterations": 1000, "max-frame-size": 16356 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    tls)
      cat <<EOF
    { "name": "peer_tx", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": $verify, "alpns": ["h2", "http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    tls-frag)
      cat <<EOF
    { "name": "peer_tx", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": $verify, "alpns": ["h2", "http/1.1"], "fragment": { "mode": "counter", "count": 1, "tls-hello-fragment": true, "tls-hello-timeout-ms": 1000, "cuts": [[24, 1, 20], [64, 1, 20]] } }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    ws)
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "http", "port": 80, "http-version": 1, "websocket": true }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    wss)
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "https", "port": 443, "http-version": 1, "websocket": true }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$ws_esc", "verify": $verify, "alpns": ["http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    http1|ws-h2)
      local http_opts='"http-version": 1, "method": "POST"' alpn=http/1.1
      if [[ $tr == ws-h2 ]]; then http_opts='"http-version": 2, "websocket": true'; alpn=h2; fi
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "https", "port": 443, $http_opts }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$ws_esc", "verify": $verify, "alpns": ["$alpn"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    vmess|vless-tls|trojan-tls)
      local node_type=VmessClient next=peer_sock auth="\"uuid\": \"$PROTO_UUID\""
      if [[ $tr == vmess ]]; then
        auth+=', "security": "aes-128-gcm", "first-payload-timeout-ms": 0'
      else
        node_type=VlessClient; next=tls_c
        if [[ $tr == trojan-tls ]]; then node_type=TrojanClient; auth="\"password\": \"$sec_esc\""; fi
        cat <<EOF
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": $verify, "alpns": ["http/1.1"] }, "next": "peer_sock" },
EOF
      fi
      cat <<EOF
    { "name": "peer_tx", "type": "$node_type",
      "settings": { $auth, "protocol": "tcp", "address": "127.0.0.1", "port": $t }, "next": "$next" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    http2)
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "https", "port": 443, "method": "POST", "http-version": 2, "http2-data-limit": 16777216, "http2-stream-window": 16777216, "http2-connection-window": 33554432 }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$ws_esc", "verify": $verify, "alpns": ["h2"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    http-split)
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "https", "port": 443, "http-version": 1, "http1-mode": "split", "split": { "upload-method": "POST", "download-method": "GET", "id-placement": "query", "id-name": "sid", "direction-placement": "query", "direction-name": "part" } }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$ws_esc", "verify": $verify, "alpns": ["http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    rtmp)
      cat <<EOF
    { "name": "peer_tx", "type": "RtmpClient",
      "settings": { "tc-url": "rtmp://$rtmp_host:$t/waterwall", "app": "waterwall", "stream": "tunnel", "peer-bandwidth-window": 4194304 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    rtmps)
      cat <<EOF
    { "name": "peer_tx", "type": "RtmpClient",
      "settings": { "tc-url": "rtmps://$rtmp_host:$t/waterwall", "app": "waterwall", "stream": "tunnel", "peer-bandwidth-window": 4194304 }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": $verify, "alpns": ["http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    reality)
      cat <<EOF
    { "name": "peer_tx", "type": "RealityClient",
      "settings": { "sni": "$sni_esc", "verify": true, "password": "$sec_esc", "algorithm": "chacha20-poly1305", "kdf-iterations": 1000 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    *)
      cat <<EOF
    { "name": "peer_tx", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
  esac
}

# --- Consolidated / Smart TCP configs (Reverse & Direct) ---------------
port_policy() {
  local dest=$1
  cat <<EOF
    { "name": "hdr_s", "type": "HeaderServer", "settings": { "override": "dest_context->port" }, "next": "allowed" },
    { "name": "allowed", "type": "Router",
      "settings": { "rules": [ { "destination-port": $(json_port_expr "${PORTS[@]}"), "target": "$dest" } ] },
      "next": "deny" },
    { "name": "deny", "type": "BlackHole", "settings": { "mode": "active" } },
EOF
}

cfg_rev_server_tcp_smart() { # tag tunnel_port peer_ip transport use_mux use_header udn ports...
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 udn=$7; shift 7
  local port_expr wl="" user_next="bridge2"
  port_expr=$(json_port_expr "$@")
  wl=$(whitelist_json "$peer")

  local hdr_node=""
  if (( use_hdr )); then
    user_next="hdr_c"
    hdr_node="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"bridge2\" },"$'\n'
  fi

  local mux_node="" rev_entry="reverse_server"
  if (( use_mux )); then
    rev_entry="mux_s"
    mux_node="    $(mux_server_node_json "mux_s" "reverse_server" "$tr"),"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(responder_carrier_nodes "$t" "$udn" "$wl" "$tr" "$rev_entry")

  cat <<EOF
{
  "name": "iran_reverse_tcp_$tag",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true, "large-send-buffer": $TCP_BUF, "large-recv-buffer": $TCP_BUF }, "next": "$user_next" },
${hdr_node}    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" } },
    { "name": "reverse_server", "type": "ReverseServer", "settings": {}, "next": "bridge1" },
${mux_node}${carrier_nodes}
  ]
}
EOF
}

cfg_rev_client_tcp_smart() { # tag tunnel_port iran_ip transport use_mux use_header single_port mux_conns udn
  local tag=$1 t=$2 iran=$3 tr=$4 use_mux=$5 use_hdr=$6 single_p=$7 mux_conns=$8 udn=$9
  local out_port bridge1_next="core_out" hdr_node="" rev_next="peer_tx" mux_node="" min_u=$MIN_UNUSED rev_timeout_json=", \"unused-timeout-ms\": $SPARE_MS"

  if [[ $tr == tcp || $tr == preconnect ]]; then
    (( min_u < 8 )) && min_u=8
    min_u=$(tcp_spares "$tr" "$min_u")
  fi

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="$(port_policy core_out)"$'\n'
  else
    out_port="$single_p"
  fi

  if (( use_mux )); then
    rev_next="mux_c"
    mux_node="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns" "$tr"),"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$iran" "$t" "$udn" "$tr")

  cat <<EOF
{
  "name": "kharej_reverse_tcp_$tag",
  "nodes": [
    { "name": "core_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $TCP_BUF, "large-recv-buffer": $TCP_BUF } },
${hdr_node}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $min_u$rev_timeout_json }, "next": "$rev_next" },
${mux_node}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_server_tcp_smart() { # tag tunnel_port kharej_ip transport use_mux use_header mux_conns udn ports...
  local tag=$1 t=$2 kh=$3 tr=$4 use_mux=$5 use_hdr=$6 mux_conns=$7 udn=$8; shift 8
  local port_expr user_next mid_nodes="" engine_node="peer_tx"
  port_expr=$(json_port_expr "$@")

  if (( use_mux )); then
    engine_node="mux_c"
    mid_nodes+="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns" "$tr"),"$'\n'
  elif [[ $tr == preconnect ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": $(tcp_spares "$tr" 4), \"unused-timeout-ms\": 15000 }, \"next\": \"peer_tx\" },"$'\n'
  elif [[ $tr == tcp ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": $(tcp_spares "$tr" 8), \"unused-timeout-ms\": $SPARE_MS }, \"next\": \"peer_tx\" },"$'\n'
  fi

  if (( use_hdr )); then
    user_next="hdr_c"
    mid_nodes="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"$engine_node\" },"$'\n'"$mid_nodes"
  else
    user_next="$engine_node"
  fi

  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$kh" "$t" "$udn" "$tr")

  cat <<EOF
{
  "name": "iran_direct_tcp_$tag",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true, "large-send-buffer": $TCP_BUF, "large-recv-buffer": $TCP_BUF }, "next": "$user_next" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_client_tcp_smart() { # tag tunnel_port iran_ip_opt transport use_mux use_header single_port udn
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 single_p=$7 udn=$8
  local wl="" out_port="\"dest_context->port\"" after_engine="core_out" mid_nodes="" target="core_out"
  wl=$(whitelist_json "$peer")
  (( use_hdr )) || out_port="$single_p"

  if (( use_hdr )); then
    after_engine="hdr_s"
    mid_nodes="$(port_policy core_out)"$'\n'
  fi

  if (( use_mux )); then
    target="mux_s"
    mid_nodes+="    $(mux_server_node_json "mux_s" "$after_engine" "$tr"),"$'\n'
  elif [[ $tr == preconnect ]]; then
    target="pre_s"
    mid_nodes+="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 30000 }, \"next\": \"$after_engine\" },"$'\n'
  elif [[ $tr == tcp ]]; then
    target="pre_s"
    mid_nodes+="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 65000 }, \"next\": \"$after_engine\" },"$'\n'
  else
    target="$after_engine"
  fi

  local carrier_nodes
  carrier_nodes=$(responder_carrier_nodes "$t" "$udn" "$wl" "$tr" "$target")

  cat <<EOF
{
  "name": "kharej_direct_tcp_$tag",
  "nodes": [
    { "name": "core_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $TCP_BUF, "large-recv-buffer": $TCP_BUF } },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

# --- Tunneled UDP (UdpOverTcp over selected carrier - Reverse & Direct) -
cfg_rev_server_udp_smart() { # tag tunnel_port peer_ip transport use_mux use_header udn ports...
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 udn=$7; shift 7
  local port_expr wl="" u2t_next="bridge2" hdr_node="" mux_node="" rev_entry="reverse_server"
  port_expr=$(json_port_expr "$@")
  wl=$(whitelist_json "$peer")

  if (( use_hdr )); then
    u2t_next="hdr_c"
    hdr_node="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"bridge2\" },"$'\n'
  fi
  if (( use_mux )); then
    rev_entry="mux_s"
    mux_node="    $(mux_server_node_json "mux_s" "reverse_server" "$tr"),"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(responder_carrier_nodes "$t" "$udn" "$wl" "$tr" "$rev_entry")

  cat <<EOF
{
  "name": "iran_reverse_udp_$tag",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "large-send-buffer": $UDP_BUF, "large-recv-buffer": $UDP_BUF }, "next": "udp_over_tcp" },
    { "name": "udp_over_tcp", "type": "UdpOverTcpClient", "settings": {}, "next": "$u2t_next" },
${hdr_node}    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" } },
    { "name": "reverse_server", "type": "ReverseServer", "settings": {}, "next": "bridge1" },
${mux_node}${carrier_nodes}
  ]
}
EOF
}

cfg_rev_client_udp_smart() { # tag tunnel_port iran_ip transport use_mux use_header single_port mux_conns udn
  local tag=$1 t=$2 iran=$3 tr=$4 use_mux=$5 use_hdr=$6 single_p=$7 mux_conns=$8 udn=$9
  local out_port="$single_p" bridge1_next="udp_over_tcp" hdr_node="" rev_next="peer_tx" mux_node=""
  local min_udp=$(( MIN_UNUSED > 4 ? 4 : MIN_UNUSED ))
  [[ $tr == tcp ]] && (( min_udp < 8 )) && min_udp=8

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="$(port_policy udp_over_tcp)"$'\n'
  fi
  if (( use_mux )); then
    rev_next="mux_c"
    mux_node="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns" "$tr"),"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$iran" "$t" "$udn" "$tr")

  cat <<EOF
{
  "name": "kharej_reverse_udp_$tag",
  "nodes": [
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $UDP_BUF, "large-recv-buffer": $UDP_BUF } },
    { "name": "udp_over_tcp", "type": "UdpOverTcpServer", "settings": {}, "next": "core_out_udp" },
${hdr_node}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $min_udp, "unused-timeout-ms": $SPARE_MS }, "next": "$rev_next" },
${mux_node}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_server_udp_smart() { # tag tunnel_port kharej_ip transport use_mux use_header mux_conns udn ports...
  local tag=$1 t=$2 kh=$3 tr=$4 use_mux=$5 use_hdr=$6 mux_conns=$7 udn=$8; shift 8
  local port_expr u2t_next mid_nodes="" engine_node="peer_tx"
  port_expr=$(json_port_expr "$@")

  if (( use_mux )); then
    engine_node="mux_c"
    mid_nodes+="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns" "$tr"),"$'\n'
  elif [[ $tr == preconnect ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 4, \"unused-timeout-ms\": 15000 }, \"next\": \"peer_tx\" },"$'\n'
  elif [[ $tr == tcp ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 4, \"unused-timeout-ms\": $SPARE_MS }, \"next\": \"peer_tx\" },"$'\n'
  fi

  if (( use_hdr )); then
    u2t_next="hdr_c"
    mid_nodes="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"$engine_node\" },"$'\n'"$mid_nodes"
  else
    u2t_next="$engine_node"
  fi

  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$kh" "$t" "$udn" "$tr")

  cat <<EOF
{
  "name": "iran_direct_udp_$tag",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "large-send-buffer": $UDP_BUF, "large-recv-buffer": $UDP_BUF }, "next": "udp_over_tcp" },
    { "name": "udp_over_tcp", "type": "UdpOverTcpClient", "settings": {}, "next": "$u2t_next" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_client_udp_smart() { # tag tunnel_port iran_ip_opt transport use_mux use_header single_port udn
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 single_p=$7 udn=$8
  local wl="" out_port="\"dest_context->port\"" after_engine="udp_over_tcp" mid_nodes="" target="udp_over_tcp"
  wl=$(whitelist_json "$peer")
  (( use_hdr )) || out_port="$single_p"

  if (( use_hdr )); then
    after_engine="hdr_s"
    mid_nodes="$(port_policy udp_over_tcp)"$'\n'
  fi

  if (( use_mux )); then
    target="mux_s"
    mid_nodes+="    $(mux_server_node_json "mux_s" "$after_engine" "$tr"),"$'\n'
  elif [[ $tr == preconnect ]]; then
    target="pre_s"
    mid_nodes+="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 30000 }, \"next\": \"$after_engine\" },"$'\n'
  elif [[ $tr == tcp ]]; then
    target="pre_s"
    mid_nodes+="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 65000 }, \"next\": \"$after_engine\" },"$'\n'
  else
    target="$after_engine"
  fi

  local carrier_nodes
  carrier_nodes=$(responder_carrier_nodes "$t" "$udn" "$wl" "$tr" "$target")

  cat <<EOF
{
  "name": "kharej_direct_udp_$tag",
  "nodes": [
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $UDP_BUF, "large-recv-buffer": $UDP_BUF } },
    { "name": "udp_over_tcp", "type": "UdpOverTcpServer", "settings": {}, "next": "core_out_udp" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

# --- Direct Raw UDP (native per-port UDP for raw mode) ----------------
cfg_dir_server_udp() {
  local p=$1 t=$2 kh=$3
  cat <<EOF
{
  "name": "iran_direct_udp_$p",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $p, "large-send-buffer": $UDP_BUF, "large-recv-buffer": $UDP_BUF }, "next": "kharej_out_udp" },
    { "name": "kharej_out_udp", "type": "UdpConnector",
      "settings": { "address": "$kh", "port": $t, "large-send-buffer": $UDP_BUF, "large-recv-buffer": $UDP_BUF } }
  ]
}
EOF
}

cfg_dir_client_udp() {
  local p=$1 t=$2 peer=$3 wl=""
  wl=$(whitelist_json "$peer")
  cat <<EOF
{
  "name": "kharej_direct_udp_$p",
  "nodes": [
    { "name": "iran_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "large-send-buffer": $UDP_BUF, "large-recv-buffer": $UDP_BUF$wl }, "next": "core_out_udp" },
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $p, "large-send-buffer": $UDP_BUF, "large-recv-buffer": $UDP_BUF } }
  ]
}
EOF
}

# generate_configs ROLE MODE UDP BASE PEER_IP [TRANSPORT] (uses global PORTS)
in_range() {
  [[ $1 =~ ^(0|[1-9][0-9]{0,8})$ ]] && (( 10#$1 >= $2 && 10#$1 <= $3 ))
}

valid_host() {
  local host=$1 label
  local -a labels=()
  [[ ${#host} -le 253 && $host =~ ^[a-zA-Z0-9.-]+$ && $host != .* && $host != *. && $host != *..* ]] || return 1
  IFS=. read -ra labels <<< "$host"
  for label in "${labels[@]}"; do
    [[ ${#label} -le 63 && $label != -* && $label != *- ]] || return 1
  done
}

valid_uuid() {
  [[ $1 =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

valid_secret() {
  local LC_ALL=C
  [[ ${#1} -ge $2 && ${#1} -le 32 && $1 =~ ^[[:print:]]+$ ]]
}

validate_settings() {
  local role=$1 mode=$2 udp=$3 base=$4 peer=$5 transport=$6 p
  case "$role-$mode" in
    server-reverse|client-direct) [[ -z $peer ]] || valid_ip "$peer" || return 1 ;;
    server-direct|client-reverse) valid_ip "$peer" || return 1 ;;
    *) return 1 ;;
  esac
  [[ $udp =~ ^[01]$ && $TLS_VERIFY =~ ^[01]$ && $PROFILE =~ ^(balanced|lossy|bulk|tcp-fast)$ ]] || return 1
  [[ $TCP_RX_KIB == auto || $TCP_RX_KIB == 0 ]] || in_range "$TCP_RX_KIB" 512 32768 || return 1
  transport_index "$transport" >/dev/null && valid_port "$base" || return 1
  (( ${#PORTS[@]} && ${#PORTS[@]} <= MAX_PORTS )) || return 1
  for p in "${PORTS[@]}"; do valid_port "$p" || return 1; done
  if tunnel_port_overlaps_user_ports "$base" "$udp" "$mode" "$transport"; then
    err "Carrier port overlap or overflow."; return 1
  fi
  in_range "$MIN_UNUSED" 1 64 && in_range "${MUX_CONNS:-2}" 1 32 &&
    in_range "$WORKERS" 0 64 && in_range "$STRIPE_CONNS" 2 32 &&
    in_range "$FISHER_TRIES" 2 8 && in_range "$FEC_DATA" 1 128 &&
    in_range "$FEC_PARITY" 1 64 && in_range "$GNS_RATE" 65536 104857600 &&
    in_range "$OBFS_KEY" 1 255 && valid_port "$REALITY_PORT" || return 1
  valid_host "$REALITY_SNI" && valid_host "$QUIC_SNI" && valid_host "$WS_HOST" || return 1
  [[ $WS_PATH == /* && ! $WS_PATH =~ [[:cntrl:][:space:]] && ${#WS_PATH} -le 1024 ]] || return 1
  if [[ -n $PROTO_SECRET ]] && ! valid_secret "$PROTO_SECRET" 1; then return 1; fi
  if [[ -n $PROTO_UUID ]] && ! valid_uuid "$PROTO_UUID"; then return 1; fi
  case "$transport" in
    encryption|encryption-aes|reality|trojan-tls) valid_secret "$PROTO_SECRET" 1 || return 1 ;;
    vmess|vless-tls) valid_uuid "$PROTO_UUID" || return 1 ;;
  esac
  return 0
}

generate_configs() {
  local role=$1 mode=$2 udp=$3 base=$4 peer=$5 transport=${6:-${TRANSPORT:-mux}}
  validate_settings "$role" "$mode" "$udp" "$base" "$peer" "$transport" || { err "Invalid configuration."; return 1; }
  [[ $peer != *:* ]] || ipv6_supported || { err "Peer requires IPv6."; return 1; }
  local MODE=$mode UDP=$udp TRANSPORT=$transport
  set_profile || return 1
  local mux_conns; mux_conns=$(compute_mux_conns)
  local use_mux=0
  if transport_uses_mux "$transport"; then
    use_mux=1
    [[ $transport == stripe || $transport == stripe-tls ]] && mux_conns=1
  fi

  if ipv6_supported; then
    LISTEN_ADDR="::"
    IPV6=1
  else
    LISTEN_ADDR="0.0.0.0"
    IPV6=0
    warn "IPv6 is not available on this kernel; public listeners stay IPv4-only (0.0.0.0)."
  fi

  local files=() i=0 p t utp f
  if [[ $transport != raw ]]; then
    local use_hdr=0 single_p=0
    (( ${#PORTS[@]} > 1 )) && use_hdr=1 || single_p=${PORTS[0]}
    f="config_tcp_tunnel.json"
    case "$role-$mode" in
      server-reverse) cfg_rev_server_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_mux" "$use_hdr" "$((base + 450))" "${PORTS[@]}" ;;
      client-reverse) cfg_rev_client_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$mux_conns" "$((base + 450))" ;;
      server-direct)  cfg_dir_server_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_mux" "$use_hdr" "$mux_conns" "$((base + 450))" "${PORTS[@]}" ;;
      client-direct)  cfg_dir_client_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$((base + 450))" ;;
    esac > "$WW_DIR/$f" || return 1
    files+=("$f")

    if [[ $udp == 1 ]]; then
      f="config_udp_tunnel.json"
      case "$role-$mode" in
        server-reverse) cfg_rev_server_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$((base + 950))" "${PORTS[@]}" ;;
        client-reverse) cfg_rev_client_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$mux_conns" "$((base + 950))" ;;
        server-direct)  cfg_dir_server_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$mux_conns" "$((base + 950))" "${PORTS[@]}" ;;
        client-direct)  cfg_dir_client_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$((base + 950))" ;;
      esac > "$WW_DIR/$f" || return 1
      files+=("$f")
    fi
  else
    for p in "${PORTS[@]}"; do
      i=$((i + 1))
      t=$((base + i))
      f="config_tcp_$p.json"
      case "$role-$mode" in
        server-reverse) cfg_rev_server_tcp_smart "$p" "$t" "$peer" "raw" 0 0 0 "$p" ;;
        client-reverse) cfg_rev_client_tcp_smart "$p" "$t" "$peer" "raw" 0 0 "$p" "$mux_conns" 0 ;;
        server-direct)  cfg_dir_server_tcp_smart "$p" "$t" "$peer" "raw" 0 0 "$mux_conns" 0 "$p" ;;
        client-direct)  cfg_dir_client_tcp_smart "$p" "$t" "$peer" "raw" 0 0 "$p" 0 ;;
      esac > "$WW_DIR/$f" || return 1
      files+=("$f")

      if [[ $udp == 1 ]]; then
        f="config_udp_$p.json"
        if [[ $mode == direct ]]; then
          case "$role" in
            server) cfg_dir_server_udp "$p" "$t" "$peer" ;;
            client) cfg_dir_client_udp "$p" "$t" "$peer" ;;
          esac > "$WW_DIR/$f" || return 1
        else
          utp=$((base + 500 + i))
          case "$role" in
            server) cfg_rev_server_udp_smart "$p" "$utp" "$peer" "raw" 0 0 0 "$p" ;;
            client) cfg_rev_client_udp_smart "$p" "$utp" "$peer" "raw" 0 0 "$p" "$mux_conns" 0 ;;
          esac > "$WW_DIR/$f" || return 1
        fi
        files+=("$f")
      fi
    done
  fi

  write_core_json --transport "$transport" "${files[@]}" || return 1
  local -a paths=()
  for f in "${files[@]}"; do paths+=("$WW_DIR/$f"); done
  jq -se 'length == (.[0].configs | length) + 1 and
    all(.[1:][]; (.nodes|length) > 0 and
    ([.nodes[].name] as $n | ($n|unique|length)==($n|length) and
      all(.nodes[]; .next == null or (.next as $v | $n|index($v)!=null))))' \
    "$WW_DIR/core.json" "${paths[@]}" >/dev/null || { err "Configuration validation failed."; return 1; }
}

# ---------------------------------------------------------------------
#  systemd + firewall + sysctl
# ---------------------------------------------------------------------
create_service() {
  # Keep normal CPU scheduling; negative nice values can starve other VPS services.
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=WaterWall Tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$WW_DIR
ExecStart=$WW_DIR/Waterwall --config:$WW_DIR/core.json
Restart=always
RestartSec=3
LimitNOFILE=1048576
TasksMax=infinity
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
TimeoutStopSec=15

[Install]
WantedBy=multi-user.target
EOF
}

healthy_service() {
  local before after
  before=$(systemctl show "$SERVICE_NAME" -p MainPID --value) || return 1
  [[ $before =~ ^[1-9][0-9]*$ ]] || return 1
  sleep 3
  systemctl is-active --quiet "$SERVICE_NAME" || return 1
  after=$(systemctl show "$SERVICE_NAME" -p MainPID --value) && [[ $before == "$after" ]]
}

# Stage files under the installation directory. Roll back on activation failure.
deploy() (
  umask 077
  local action=$1 stage backup changed=0 active=0 enabled=0 unit_changed=0
  local -a managed=()
  local name path failed=0
  mkdir -p "$WW_DIR/log" "$WW_DIR/libs" "$WW_DIR/certs" || return 1
  chmod 700 "$WW_DIR" || return 1
  stage=$(mktemp -d "$WW_DIR/.deploy.XXXXXXXX") || return 1
  backup=$stage/previous
  mkdir -p "$backup/certs" "$stage/certs" || { rm -rf "$stage"; return 1; }
  systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && active=1
  systemctl is-enabled --quiet "$SERVICE_NAME" 2>/dev/null && enabled=1
  finish_deploy() {
    local rc=$? n
    trap - EXIT INT TERM HUP
    if (( changed )); then
      err "Activation failed. Restoring previous installation."
      if (( unit_changed && ! enabled )); then systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true; fi
      for n in "${managed[@]}"; do
        if [[ -e $backup/$n ]]; then
          mv -fT -- "$backup/$n" "$WW_DIR/$n" || failed=1
        else rm -f -- "$WW_DIR/$n" || failed=1; fi
      done
      if (( unit_changed )); then
        if [[ -f $backup/unit ]]; then
          install -m 644 "$backup/unit" "$SERVICE_FILE" || failed=1
        else rm -f -- "$SERVICE_FILE" || failed=1; fi
        systemctl daemon-reload || failed=1
      fi
      if (( active )); then systemctl restart "$SERVICE_NAME" && healthy_service || failed=1
      elif (( unit_changed )); then systemctl stop "$SERVICE_NAME" 2>/dev/null || true; fi
      rc=1
    fi
    if (( failed )); then err "Check service manually. Remaining backup: $backup"
    else rm -rf -- "$stage"; fi
    exit "$rc"
  }
  trap finish_deploy EXIT
  trap 'exit 130' INT TERM HUP
  if [[ $action == update || ! -x $WW_DIR/Waterwall ]]; then
    ( WW_DIR=$stage; download_core "$action" ) || return 1
    managed+=(Waterwall VERSION)
  fi
  if [[ $action == config ]]; then
    if [[ -f $SERVICE_FILE ]]; then cp -p "$SERVICE_FILE" "$backup/unit" || return 1; fi
    for name in certs/quic.crt certs/quic.key certs/.sni; do
      if [[ -f $WW_DIR/$name ]]; then cp -p "$WW_DIR/$name" "$stage/$name" || return 1; fi
    done
    if [[ $TLS_VERIFY == 1 ]]; then
      ensure_quic_cert "$ROLE" "$MODE" "$TRANSPORT" || return 1
    else
      ( WW_DIR=$stage; ensure_quic_cert "$ROLE" "$MODE" "$TRANSPORT" ) || return 1
    fi
    (
      LIVE_DIR=$WW_DIR; WW_DIR=$stage; STATE_FILE=$stage/tunnel.env
      generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT" &&
        save_state "$ROLE"
    ) || return 1
    ( SERVICE_FILE=$stage/unit; create_service ) || return 1
    for path in "$stage"/config_*.json "$stage"/certs/{quic.crt,quic.key,.sni}; do
      [[ -f $path ]] && managed+=("${path#"$stage/"}")
    done
    managed+=(core.json tunnel.env)
  fi
  for name in "${managed[@]}"; do
    [[ ! -L $WW_DIR/$name ]] || { err "Refusing managed symlink $name."; return 1; }
    if [[ -e $WW_DIR/$name ]]; then
      [[ -f $WW_DIR/$name ]] && cp -p -- "$WW_DIR/$name" "$backup/$name" || return 1
    fi
  done
  changed=1
  for name in "${managed[@]}"; do mv -fT -- "$stage/$name" "$WW_DIR/$name" || return 1; done
  if [[ $action == config ]]; then
    unit_changed=1
    install -m 644 "$stage/unit" "$SERVICE_FILE" && systemctl daemon-reload &&
      systemctl enable "$SERVICE_NAME" >/dev/null || return 1
  fi
  if [[ $action == config || ( $action == update && $active == 1 ) ]]; then
    systemctl restart "$SERVICE_NAME" && healthy_service || return 1
  fi
  changed=0
  if [[ $action == config && -s $backup/core.json ]]; then
    while IFS= read -r name; do
      if [[ $name =~ ^config_(tcp|udp)_(tunnel|[0-9]+)\.json$ && ! -L $WW_DIR/$name ]]; then
        rm -f -- "$WW_DIR/$name"
      fi
    done < <(jq -rs '(.[0].configs - .[1].configs)[]' "$backup/core.json" "$WW_DIR/core.json")
  fi
  return 0
)

activate() {
  ROLE=$1
  validate_settings "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT" || { err "Invalid settings."; return 1; }
  if [[ -z $PEER ]]; then read_ip "Enter the other machine's public source IP for the allowlist" 0; fi
  if [[ $MODE == reverse && $UDP == 1 && $WORKERS != 0 && $WORKERS != 1 ]]; then
    warn "Multiple workers caused intermittent reverse UDP loss in loopback tests. Auto uses one worker here."
  fi
  deploy config || return 1
  if ipv6_supported; then IPV6=1; else IPV6=0; fi
  apply_firewall_rules "$ROLE" "$MODE" "$UDP" || warn "Check firewall rules before connecting."
  check_ufw_ipv6
  ok "Local service running. Profile $PROFILE. Verify end-to-end traffic after updating both sides."
}

# Collapses integer ports into contiguous ranges ("80" or "8000:8399")
compress_port_ranges() {
  local sep=${1:-:}
  shift
  local -a sorted=()
  mapfile -t sorted < <(printf '%s\n' "$@" | sort -nu)
  (( ${#sorted[@]} > 0 )) || return 0
  local start=${sorted[0]} prev=${sorted[0]} p
  for p in "${sorted[@]:1}"; do
    if (( p == prev + 1 )); then
      prev=$p
    else
      if (( start == prev )); then echo "$start"; else echo "${start}${sep}${prev}"; fi
      start=$p
      prev=$p
    fi
  done
  if (( start == prev )); then echo "$start"; else echo "${start}${sep}${prev}"; fi
}

open_firewall() {
  local proto=$1 source_ip=$2 r family=ipv4 failed=0
  local -a spec
  shift 2
  (( $# > 0 )) || return 0
  [[ $source_ip == *:* ]] && family=ipv6
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    while read -r r; do
      if [[ -n $source_ip ]]; then
        ufw allow proto "$proto" from "$source_ip" to any port "$r" >/dev/null || failed=1
      else
        ufw allow "$r/$proto" >/dev/null || failed=1
      fi
    done < <(compress_port_ranges ":" "$@")
  elif command -v firewall-cmd >/dev/null 2>&1 && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
    while read -r r; do
      spec=("--add-port=$r/$proto")
      if [[ -n $source_ip ]]; then
        spec=("--add-rich-rule=rule family=$family source address=$source_ip port port=$r protocol=$proto accept")
      fi
      firewall-cmd --permanent "${spec[@]}" >/dev/null || failed=1
      firewall-cmd "${spec[@]}" >/dev/null || failed=1
    done < <(compress_port_ranges "-" "$@")
  else
    info "Check firewall for $proto ports $(format_ports_preview "$@"), source ${source_ip:-any}."
  fi
  return "$failed"
}

check_ufw_ipv6() {
  [[ ${IPV6:-0} == 1 ]] || return 0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    if grep -q '^IPV6=no' /etc/default/ufw 2>/dev/null; then
      warn "ufw has IPv6 disabled (IPV6=no in /etc/default/ufw)."
      warn "Set IPV6=yes there and run 'ufw reload', or IPv6 clients won't reach the opened ports."
    fi
  fi
}

ensure_quic_cert() {
  local role=$1 mode=$2 tr=$3 force_cert=${4:-0}
  if (( ! force_cert )); then
    transport_uses_cert "$tr" || return 0
    # Only responder runs TLS/QUIC Server (server-reverse or client-direct)
    [[ "$role-$mode" == "server-reverse" || "$role-$mode" == "client-direct" ]] || return 0
  fi
  local sni
  sni=$(tls_name "$tr")
  valid_host "$sni" || return 1
  if [[ $TLS_VERIFY == 1 && $force_cert == 0 ]]; then
    local crt="$WW_DIR/certs/fullchain.pem" key="$WW_DIR/certs/privkey.pem" cpub kpub
    openssl x509 -in "$crt" -noout -checkend 3600 >/dev/null 2>&1 &&
      openssl x509 -in "$crt" -noout -checkhost "$sni" 2>/dev/null | grep -q 'does match certificate' ||
      { err "Missing, expired or mismatched certificate for $sni."; return 1; }
    cpub=$(openssl x509 -in "$crt" -pubkey -noout) || return 1
    kpub=$(openssl pkey -in "$key" -passin pass: -pubout) || return 1
    [[ -n $cpub && $cpub == "$kpub" ]] || { err "Certificate and key do not match."; return 1; }
    return 0
  fi
  mkdir -p "$WW_DIR/certs" || return 1
  if [[ -s $WW_DIR/certs/quic.crt && -s $WW_DIR/certs/quic.key ]]; then
    local prev_sni=""
    prev_sni=$(cat "$WW_DIR/certs/.sni" 2>/dev/null || true)
    if [[ $prev_sni == "$sni" ]] && openssl x509 -in "$WW_DIR/certs/quic.crt" -noout -checkend 86400 >/dev/null 2>&1 &&
      openssl pkey -in "$WW_DIR/certs/quic.key" -passin pass: -pubout 2>/dev/null |
        diff -q - <(openssl x509 -in "$WW_DIR/certs/quic.crt" -pubkey -noout) >/dev/null; then
      return 0
    fi
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    info "Installing openssl for self-signed TLS/QUIC certificate..."
    if command -v apt-get >/dev/null 2>&1; then
      DEBIAN_FRONTEND=noninteractive apt-get install -y openssl >/dev/null 2>&1 || true
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y openssl >/dev/null 2>&1 || true
    elif command -v yum >/dev/null 2>&1; then
      yum install -y openssl >/dev/null 2>&1 || true
    elif command -v apk >/dev/null 2>&1; then
      apk add --no-cache openssl >/dev/null 2>&1 || true
    fi
  fi
  command -v openssl >/dev/null 2>&1 || { err "openssl is required for self-signed TLS/QUIC cert generation."; return 1; }
  if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout "$WW_DIR/certs/quic.key" -out "$WW_DIR/certs/quic.crt" \
      -days 3650 -subj "/CN=$sni" -addext "subjectAltName=DNS:$sni" >/dev/null 2>&1; then
    # Fallback for older OpenSSL without -addext
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout "$WW_DIR/certs/quic.key" -out "$WW_DIR/certs/quic.crt" \
      -days 3650 -subj "/CN=$sni" >/dev/null 2>&1 || { err "Failed to generate self-signed certificate."; return 1; }
  fi
  chmod 600 "$WW_DIR/certs/quic.key" 2>/dev/null || true
  printf '%s' "$sni" > "$WW_DIR/certs/.sni"
  ok "Self-signed TLS/QUIC certificate ready ($WW_DIR/certs/quic.crt, CN=$sni)."
}

apply_firewall_rules() {
  local role=$1 mode=$2 udp=$3 failed=0
  compute_tunnel_ports "$BASE" "$udp" "$mode" "$TRANSPORT"
  if [[ $role == server ]]; then
    open_firewall tcp "" "${PORTS[@]}" || failed=1
    if [[ $udp == 1 ]]; then open_firewall udp "" "${PORTS[@]}" || failed=1; fi
  fi
  if [[ $role-$mode == server-reverse || $role-$mode == client-direct ]]; then
    valid_ip "$PEER" || return 1
    open_firewall tcp "$PEER" "${TUNNEL_CARRIER_TCP[@]}" || failed=1
    open_firewall udp "$PEER" "${TUNNEL_CARRIER_UDP[@]}" || failed=1
  fi
  return "$failed"
}

optimize_existing() {
  load_state || { err "No valid saved tunnel."; return 1; }
  info "Current transport $TRANSPORT. Workers $WORKERS, Mux carriers ${MUX_CONNS:-auto}."
  echo "balanced = normal links, lossy = smaller packets and queues, bulk = managed high-bandwidth links."
  echo "tcp-fast = worker-aware Mux and more warm TCP connections. May increase socket and memory use."
  ask "Link profile (balanced/lossy/bulk/tcp-fast)" "$PROFILE"
  case $REPLY in balanced|lossy|bulk|tcp-fast) PROFILE=$REPLY ;; *) err "Invalid profile."; return 1 ;; esac
  if [[ $PROFILE == tcp-fast ]]; then
    fast_tcp "$TRANSPORT" || { err "Choose a TCP carrier for tcp-fast."; return 1; }
    echo "Peer receive buffer in KiB. auto = 4096 for non-Mux TCP if supported. 0 = Linux autotuning."
    echo "Keep 0 for large bandwidth-delay products. Local application sockets keep their default settings."
    ask "Receive buffer (auto, 0, or 512..32768 KiB)" "$TCP_RX_KIB"
    [[ $REPLY == auto || $REPLY == 0 ]] || in_range "$REPLY" 512 32768 || return 1
    TCP_RX_KIB=$REPLY
    set_profile || return 1
    info "Peer receive bytes $(tcp_peer_receive "$TRANSPORT") (false = kernel default). Kernel request limit $TCP_RX_LIMIT."
  fi
  ask "Workers (0 for auto, 1..64 manual)" "$WORKERS"
  in_range "$REPLY" 0 64 || return 1
  WORKERS=$REPLY
  if transport_uses_mux "$TRANSPORT" && [[ $TRANSPORT != stripe* && $TRANSPORT != mux-rotate ]]; then
    ask "Mux carriers per worker (auto or 1..32)" "${MUX_CONNS:-auto}"
    if [[ $REPLY == auto ]]; then MUX_CONNS=""
    else in_range "$REPLY" 1 32 || return 1; MUX_CONNS=$REPLY; fi
  fi
  activate "$ROLE"
}

# Change tunnel protocol/transport without reinstalling (keeps Role/Mode/Ports/UDP/Base/Peer)
switch_protocol() {
  clear; echo -e "${BOLD}=== Change Tunnel Protocol / Transport (no reinstall) ===${NC}"
  if [[ ! -f $STATE_FILE ]]; then
    warn "No tunnel installed. Run Install Server or Install Client first."
    return
  fi
  load_state || return 1

  local old_tr=${TRANSPORT:-raw}
  echo -e " Role             : ${GREEN}$ROLE${NC} ($MODE)"
  echo -e " Current protocol : ${CYAN}$(transport_label "$old_tr")${NC}"
  echo -e " Forwarded ports  : $(format_ports_preview "${PORTS[@]}")"
  echo -e " Base port        : $BASE"
  echo -e " Peer IP          : ${PEER:-any}"

  choose_transport "$(transport_index "$old_tr")"
  configure_transport_params "$ROLE" "$MODE" "$TRANSPORT" || return 1
  if tunnel_port_overlaps_user_ports "$BASE" "$UDP" "$MODE" "$TRANSPORT"; then
    warn "New protocol ports conflict with your forwarded ports (${PORTS[*]}). Choose another base port."
    read_base_port "$BASE"
  fi
  activate "$ROLE" || return 1
  ok "Protocol switched: $old_tr -> $TRANSPORT"
  warn "Review obsolete firewall rules after changing carriers."
  case "$TRANSPORT" in
    encryption|encryption-aes|reality)
      [[ $TRANSPORT == reality ]] && info "Reality SNI: $REALITY_SNI"
      ;;
    obfs|kcp-obfs|gns-obfs)
      info "Obfuscator XOR key: $OBFS_KEY"
      ;;
    kcp-fec)
      info "KCP FEC shards: ${FEC_DATA:-10}/${FEC_PARITY:-3}"
      ;;
    ws|wss|http2|http-split|http1|ws-h2)
      info "HTTP/WS Host/Path: $WS_HOST$WS_PATH"
      ;;
  esac
  warn "IMPORTANT: Run 'Change Tunnel Protocol' on the OTHER server with the exact same protocol & settings!"
}

# ---------------------------------------------------------------------
#  Protocol Benchmark Engine (Server <-> Client live speed + ping test)
# ---------------------------------------------------------------------
bench_all_protocols_list() { echo "${TRANSPORTS[*]}"; }

bench_quick_protocols_list() {
  echo "mux mux-credit mux-rotate tcp preconnect kcp kcp-fec gns-obfs quic stripe-tls halfduplex-quic encryption-aes tls-frag wss http2 http-split reality"
}

bench_tcp_protocols_list() {
  local tr
  for tr in "${TRANSPORTS[@]}"; do
    transport_uses_udp_carrier "$tr" || [[ $tr == halfduplex* ]] || printf '%s ' "$tr"
  done
}

bench_udp_protocols_list() {
  echo "kcp kcp-fec kcp-obfs kcp-tls gns gns-obfs enet quic"
}

# Score favors throughput (55% download, 45% upload) divided by latency penalty (ping + 20ms)
bench_compute_score() { # ping_ms down_mbps up_mbps -> int score
  local ping=${1:-9999} down=${2:-0} up=${3:-0}
  awk -v p="$ping" -v d="$down" -v u="$up" 'BEGIN {
    if (p < 0 || d <= 0 || u <= 0) { print 0; exit }
    thr = d * 0.55 + u * 0.45
    sc = int((thr * 1000.0) / (p + 20.0))
    if (sc < 1 && thr > 0) sc = 1
    print sc
  }'
}

# Reads stdin lines: proto|status|ping_ms|down_mbps|up_mbps|score|note
# Emits sorted lines: OK first descending by score, then ascending ping_ms; FAIL last
bench_rank_results() {
  awk -F'|' '{print (($2 == "OK") ? 0 : 1) "|" $0}' |
    LC_ALL=C sort -t'|' -k1,1n -k7,7nr -k4,4n -k2,2 | cut -d'|' -f2-
}

bench_defaults() {
  local token=${BENCH_TOKEN:-}
  [[ $token =~ ^[0-9a-f]{32}$ ]] || return 1
  PROTO_SECRET=$token
  PROTO_UUID="${token:0:8}-${token:8:4}-${token:12:4}-${token:16:4}-${token:20:12}"
  REALITY_SNI=www.microsoft.com; REALITY_PORT=443
  QUIC_SNI=quic.waterwall.local; TLS_VERIFY=0
  STRIPE_CONNS=4; FISHER_TRIES=2; FEC_DATA=10; FEC_PARITY=3
  GNS_RATE=104857600; OBFS_KEY=165; WS_HOST=www.cloudflare.com; WS_PATH=/ws
  unset LIVE_DIR
  mkdir -p "$WW_DIR/log" "$WW_DIR/libs" && set_profile
}

bench_write_responder_configs() ( # bench_dir bench_base sink_port peer_ip protos_space_sep
  local bdir=$1 bbase=$2 sink_p=$3 peer=$4 protos_str=$5
  WW_DIR=$bdir
  valid_ip "$peer" && bench_defaults && ensure_quic_cert server reverse quic 1 >/dev/null || return 1
  if ipv6_supported; then LISTEN_ADDR="::"; IPV6=1; else LISTEN_ADDR="0.0.0.0"; IPV6=0; fi
  local wl; wl=$(whitelist_json "$peer")
  local files=() k=0 tr tp udn target mid_nodes carrier_nodes core_transport=mux

  for tr in $protos_str; do
    [[ $tr != halfduplex* ]] || core_transport=halfduplex
    k=$(transport_index "$tr")
    tp=$((bbase + k * 10))
    udn=$((tp + 1))
    mid_nodes=""
    target="sink_out"
    if transport_uses_mux "$tr"; then
      target="mux_s"
      mid_nodes="    $(mux_server_node_json "mux_s" "sink_out" "$tr"),"$'\n'
    elif [[ $tr == preconnect || $tr == tcp ]]; then
      target="pre_s"
      mid_nodes="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 60000 }, \"next\": \"sink_out\" },"$'\n'
    fi
    carrier_nodes=$(responder_carrier_nodes "$tp" "$udn" "$wl" "$tr" "$target")
    cat > "$bdir/bench_${tr}.json" <<EOF
{
  "name": "bench_srv_${tr}",
  "nodes": [
    { "name": "sink_out", "type": "TcpConnector",
      "settings": { "address": "127.0.0.1", "port": $sink_p, "nodelay": true, "large-send-buffer": $TCP_BUF, "large-recv-buffer": $TCP_BUF } },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
    files+=("bench_${tr}.json")
  done

  local bench_workers=2
  (( $(cpu_count) < 2 )) && bench_workers=1
  if [[ ${bench_single:-0} == 1 ]]; then bench_workers=$(effective_workers "$tr"); fi
  write_core_json --transport "$core_transport" --workers "$bench_workers" "${files[@]}"

)

bench_write_initiator_config() ( # dir tr peer tp udn local_port
  local bdir=$1 tr=$2 peer=$3 tp=$4 udn=$5 lp=$6
  WW_DIR=$bdir
  valid_ip "$peer" && transport_index "$tr" >/dev/null && bench_defaults || return 1
  if ipv6_supported; then IPV6=1; else IPV6=0; fi

  local mid_nodes="" entry="peer_tx" mc=2
  case "$tr" in
    stripe|stripe-tls|halfduplex|halfduplex-quic|http-split) mc=1 ;;
  esac
  local bench_workers=2
  (( $(cpu_count) < 2 )) && bench_workers=1
  if [[ ${bench_single:-0} == 1 ]]; then bench_workers=$(effective_workers "$tr"); fi
  if [[ $tr != stripe* ]] && { fast_tcp "$tr" || [[ ${bench_single:-0} == 1 ]]; }; then mc=$(compute_mux_conns "$tr" "$bench_workers"); fi
  if transport_uses_mux "$tr"; then
    entry="mux_c"
    mid_nodes="    $(mux_client_node_json "mux_c" "peer_tx" "$mc" "$tr"),"$'\n'
  elif [[ $tr == preconnect || $tr == tcp ]]; then
    entry="pre_c"
    mid_nodes="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": $(tcp_spares "$tr" 4), \"unused-timeout-ms\": 30000 }, \"next\": \"peer_tx\" },"$'\n'
  fi
  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$peer" "$tp" "$udn" "$tr")

  cat > "$bdir/bench_cli.json" <<EOF
{
  "name": "bench_cli_${tr}",
  "nodes": [
    { "name": "local_in", "type": "TcpListener",
      "settings": { "address": "127.0.0.1", "port": $lp, "nodelay": true, "large-send-buffer": $TCP_BUF, "large-recv-buffer": $TCP_BUF }, "next": "$entry" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
  write_core_json --transport "$tr" --workers "$bench_workers" "bench_cli.json"

)

bench_ensure_python3() {
  command -v python3 >/dev/null 2>&1 && return 0
  info "Installing python3 for accurate speed/ping benchmark..."
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y python3 >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y python3 >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y python3 >/dev/null 2>&1 || true
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache python3 >/dev/null 2>&1 || true
  fi
  command -v python3 >/dev/null 2>&1 || { err "python3 is required for benchmark mode."; return 1; }
}

bench_pick_local_port() { # [bench_base]
  local bbase=${1:-34000}
  python3 - "$bbase" "$BENCH_SPAN" <<'PY'
import socket, sys
bbase = int(sys.argv[1]) if len(sys.argv) > 1 else 34000
for p in list(range(31000, 32000)) + list(range(41000, 42000)):
    if bbase <= p <= bbase + int(sys.argv[2]):
        continue
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(('127.0.0.1', p))
        s.close()
        print(p)
        break
    except OSError:
        s.close()
else:
    for _ in range(20):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.bind(('127.0.0.1', 0))
        p = s.getsockname()[1]
        s.close()
        if not (bbase <= p <= bbase + int(sys.argv[2])):
            print(p)
            break
    else:
        raise SystemExit(1)
PY
}

# Sliding credit-window benchmark sink: prevents bufferbloat timeouts on slow WANs while saturating fast WANs
bench_run_sink_py() { # sink_port report_file
  local sink_p=$1 rep_file=$2
  exec python3 - "$sink_p" "$rep_file" <<'PY'
import base64, socket, sys, threading, time

port = int(sys.argv[1])
rep_file = sys.argv[2]
CHUNK = b'Z' * 65536
ACK_STEP = 65536
MIN_WIN = 524288       # 512 KiB floor: fits under HalfDuplex 2 MiB limit while keeping RTT responsive
MAX_WIN = 16777216     # 16 MiB ceiling: saturates multi-gigabit BDP links
MAX_BYTES = 536870912  # 512 MiB safety cap per test

def recv_line(conn, buf):
    while b'\n' not in buf:
        if len(buf) > 16384: raise ValueError("header too long")
        d = conn.recv(65536)
        if not d:
            raise EOFError('closed')
        buf += d
    line, rest = buf.split(b'\n', 1)
    if len(line) > 16384: raise ValueError('oversized line')
    return line.decode('utf-8', 'replace').strip(), rest

def drain_exact(conn, buf, n):
    got = len(buf)
    if got >= n:
        return buf[n:]
    rem = n - got
    while rem > 0:
        d = conn.recv(min(65536, rem))
        if not d:
            raise EOFError('truncated')
        rem -= len(d)
    return b''

def handle(conn):
    conn.settimeout(25.0)
    try:
        conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except Exception:
        pass
    buf = b''
    try:
        for _ in range(12):
            try:
                line, buf = recv_line(conn, buf)
            except EOFError:
                break
            cmd = line.split()
            if not cmd:
                continue
            if cmd[0] == 'PING':
                conn.sendall(b'PONG\n')
            elif cmd[0] == 'DOWN':
                max_b = int(cmd[1]) if len(cmd) > 1 else MAX_BYTES
                max_s = float(cmd[2]) if len(cmd) > 2 else 2.5
                if not (0 < max_b <= MAX_BYTES and 0 < max_s <= 15): break
                lock = threading.Condition()
                state = {'acked': 0, 'stop': False, 'client_done': False}

                def ack_reader(init_buf):
                    abuf = init_buf
                    try:
                        while True:
                            aline, abuf = recv_line(conn, abuf)
                            if aline.startswith('K '):
                                val = int(aline.split()[1])
                                with lock:
                                    state['acked'] = val
                                    lock.notify_all()
                            elif aline in ('D', 'DONE', 'STOP'):
                                with lock:
                                    state['stop'] = True
                                    state['client_done'] = True
                                    lock.notify_all()
                                break
                    except Exception:
                        with lock:
                            state['stop'] = True
                            state['client_done'] = True
                            lock.notify_all()

                rt = threading.Thread(target=ack_reader, args=(buf,), daemon=True)
                buf = b''
                rt.start()

                sent = 0
                t0 = time.monotonic()
                while sent < max_b and (time.monotonic() - t0) < max_s:
                    with lock:
                        while not state['stop']:
                            elapsed = max(0.05, time.monotonic() - t0)
                            acked = state['acked']
                            bw = acked / elapsed if acked > 0 else 0.0
                            win = max(MIN_WIN, min(MAX_WIN, int(bw * 0.40)))
                            if (sent - acked) < win or (time.monotonic() - t0) >= max_s:
                                break
                            lock.wait(timeout=0.05)
                        if state['stop'] or (time.monotonic() - t0) >= max_s:
                            break
                    n = min(len(CHUNK), max_b - sent)
                    conn.sendall(f'C {n}\n'.encode('ascii') + CHUNK[:n])
                    sent += n

                conn.sendall(b'E\n')
                # Wait for Runner to finish reading E\n and acknowledge (D\n or EOF)
                # BEFORE closing conn, preventing TCP RST from aborting in-flight DOWN data!
                with lock:
                    end_wait = time.monotonic() + 4.0
                    while not state['client_done']:
                        rem = end_wait - time.monotonic()
                        if rem <= 0:
                            break
                        lock.wait(timeout=rem)
                    state['stop'] = True
                rt.join(timeout=0.5)
                break
            elif cmd[0] == 'UP':
                total = 0
                since_ack = 0
                t_first = None
                while True:
                    hline, buf = recv_line(conn, buf)
                    if hline == 'E':
                        break
                    if hline.startswith('C '):
                        sz = int(hline.split()[1])
                        if not 0 < sz <= 65536 or total+sz > MAX_BYTES: return
                        if t_first is None:
                            t_first = time.monotonic()
                        buf = drain_exact(conn, buf, sz)
                        total += sz
                        since_ack += sz
                        if since_ack >= ACK_STEP:
                            since_ack = 0
                            conn.sendall(f'K {total}\n'.encode('ascii'))
                dt = max(0.02, (time.monotonic() - t_first) if t_first is not None else 0.02)
                conn.sendall(f'UP_OK {total} {dt:.4f}\n'.encode('ascii'))
                # Wait briefly for Runner to close after reading UP_OK (prevents premature RST)
                try:
                    conn.settimeout(1.5)
                    while conn.recv(64):
                        pass
                except Exception:
                    pass
                break
            elif cmd[0] == 'REPORT' and len(cmd) > 1:
                txt = base64.b64decode(cmd[1],validate=True).decode('ascii')
                if not txt.startswith('===== WaterWall ') or any(not (c.isprintable() or c=='\n') for c in txt): break
                with open(rep_file, 'w') as f:
                    f.write(txt + '\n')
                print('\n' + txt + '\n', flush=True)
                conn.sendall(b'REPORT_OK\n')
                break
    except Exception:
        pass
    finally:
        try:
            conn.close()
        except Exception:
            pass

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('127.0.0.1', port))
srv.listen(128)
while True:
    c, _ = srv.accept()
    if threading.active_count() > 32:
        c.close()
        continue
    threading.Thread(target=handle, args=(c,), daemon=True).start()
PY
}

bench_measure_py() { # local_port dur_sec -> prints "OK|ping_ms|down_mbps|up_mbps|note" or "FAIL|9999|0.00|0.00|reason"
  local lp=$1 dur=$2
  python3 - "$lp" "$dur" <<'PY'
import socket, sys, threading, time

port = int(sys.argv[1])
dur = float(sys.argv[2])
CHUNK = b'U' * 65536
HDR_CHUNK = f'C {len(CHUNK)}\n'.encode('ascii') + CHUNK
ACK_STEP = 65536
MIN_WIN = 524288
MAX_WIN = 16777216
MAX_BYTES = 536870912

def dial_ready(timeout=12.0, wait_listen=5.0):
    deadline = time.monotonic() + wait_listen
    last_err = None
    while True:
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(timeout)
        try:
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except Exception:
            pass
        try:
            s.connect(('127.0.0.1', port))
            return s
        except ConnectionRefusedError as e:
            s.close()
            last_err = e
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.05)

def recv_line(conn, buf):
    while b'\n' not in buf:
        if len(buf) > 16384: raise ValueError("header too long")
        d = conn.recv(65536)
        if not d:
            raise EOFError('closed')
        buf += d
    line, rest = buf.split(b'\n', 1)
    if len(line) > 16384: raise ValueError('oversized line')
    return line.decode('utf-8', 'replace').strip(), rest

def read_exact_discard(conn, buf, n):
    got = len(buf)
    if got >= n:
        return buf[n:]
    rem = n - got
    while rem > 0:
        d = conn.recv(min(65536, rem))
        if not d:
            raise EOFError('truncated')
        rem -= len(d)
    return b''

class ZeroBytesError(Exception):
    pass

stage = 'CONNECT'
try:
    # 1. Warmup + 5 steady-state RTT Ping probes on one stream (separates handshake from RTT)
    stage = 'PING'
    s = dial_ready(timeout=12.0, wait_listen=5.0)
    buf = b''
    # Probe 0: handshake warmup
    s.sendall(b'PING\n')
    line, buf = recv_line(s, buf)
    if 'PONG' not in line:
        raise RuntimeError('NO_PONG')
    rtts = []
    for _ in range(5):
        t0 = time.monotonic()
        s.sendall(b'PING\n')
        line, buf = recv_line(s, buf)
        dt = (time.monotonic() - t0) * 1000.0
        if 'PONG' not in line:
            raise RuntimeError('NO_PONG')
        rtts.append(dt)
    s.close()
    ping_ms = sum(rtts) / len(rtts)

    # 2. Download Mbps (adaptive credit-ACKed stream with clean end handshake)
    stage = 'DOWN'
    s = dial_ready(timeout=max(20.0, dur + 18.0), wait_listen=3.0)
    s.sendall(f'DOWN {MAX_BYTES} {dur:.2f}\n'.encode('ascii'))
    down_bytes = 0
    since_ack = 0
    buf = b''
    t_first = None
    while True:
        hline, buf = recv_line(s, buf)
        if hline == 'E':
            break
        if hline.startswith('C '):
            sz = int(hline.split()[1])
            if not 0 < sz <= 65536 or down_bytes+sz > MAX_BYTES: raise ValueError()
            if t_first is None:
                t_first = time.monotonic()
            buf = read_exact_discard(s, buf, sz)
            down_bytes += sz
            since_ack += sz
            if since_ack >= ACK_STEP:
                since_ack = 0
                try:
                    s.sendall(f'K {down_bytes}\n'.encode('ascii'))
                except Exception:
                    pass
    down_dt = max(0.02, (time.monotonic() - t_first) if t_first is not None else 0.02)
    try:
        s.sendall(b'D\n')
    except Exception:
        pass
    s.close()
    if down_bytes <= 0:
        raise ZeroBytesError('DOWN_ZERO')
    down_mbps = (down_bytes * 8.0) / (down_dt * 1_000_000.0)

    # 3. Upload Mbps (adaptive credit-ACKed stream)
    stage = 'UP'
    s = dial_ready(timeout=max(20.0, dur + 18.0), wait_listen=3.0)
    s.sendall(b'UP\n')
    lock = threading.Condition()
    state = {'acked': 0, 'up_ok': None, 'err': None}

    def up_reader():
        rbuf = b''
        try:
            while True:
                rline, rbuf = recv_line(s, rbuf)
                if rline.startswith('K '):
                    val = int(rline.split()[1])
                    with lock:
                        state['acked'] = val
                        lock.notify_all()
                elif rline.startswith('UP_OK '):
                    parts = rline.split()
                    with lock:
                        state['up_ok'] = (int(parts[1]), float(parts[2]))
                        lock.notify_all()
                    break
        except Exception as e:
            with lock:
                state['err'] = e
                lock.notify_all()

    rt = threading.Thread(target=up_reader, daemon=True)
    rt.start()

    sent = 0
    t0 = time.monotonic()
    while sent < MAX_BYTES and (time.monotonic() - t0) < dur:
        with lock:
            while state['err'] is None and state['up_ok'] is None:
                elapsed = max(0.05, time.monotonic() - t0)
                acked = state['acked']
                bw = acked / elapsed if acked > 0 else 0.0
                win = max(MIN_WIN, min(MAX_WIN, int(bw * 0.40)))
                if (sent - acked) < win or (time.monotonic() - t0) >= dur:
                    break
                lock.wait(timeout=0.05)
            if state['err'] is not None or state['up_ok'] is not None or (time.monotonic() - t0) >= dur:
                break
        s.sendall(HDR_CHUNK)
        sent += len(CHUNK)

    s.sendall(b'E\n')
    with lock:
        wait_deadline = time.monotonic() + max(18.0, dur + 16.0)
        while state['up_ok'] is None and state['err'] is None:
            rem = wait_deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError('UP_DRAIN_TIMEOUT')
            lock.wait(timeout=rem)
        if state['up_ok'] is None:
            raise RuntimeError(str(state['err'] or 'UP_READ_ERR'))
        up_bytes, up_dt = state['up_ok']
    s.close()
    if up_bytes != sent: raise ValueError('upload count mismatch')
    if up_bytes <= 0:
        raise ZeroBytesError('UP_ZERO')
    up_mbps = (up_bytes * 8.0) / (max(0.02, up_dt) * 1_000_000.0)

    print(f'OK|{ping_ms:.3f}|{down_mbps:.2f}|{up_mbps:.2f}|OK')
except ZeroBytesError:
    print(f'FAIL|9999|0.00|0.00|{stage}_ZERO')
except socket.timeout:
    print(f'FAIL|9999|0.00|0.00|{stage}_TIMEOUT')
except ConnectionRefusedError:
    print(f'FAIL|9999|0.00|0.00|{stage}_REFUSED')
except EOFError:
    print(f'FAIL|9999|0.00|0.00|{stage}_CLOSED')
except Exception as e:
    msg = type(e).__name__
    print(f'FAIL|9999|0.00|0.00|{stage}_{msg}')
PY
}

bench_send_report_py() { # local_port report_text
  local lp=$1 txt=$2
  python3 - "$lp" "$txt" <<'PY'
import base64, socket, sys, time
port = int(sys.argv[1])
b64 = base64.b64encode(sys.argv[2].encode('utf-8')).decode('ascii')
deadline = time.monotonic() + 5.0
while True:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(6.0)
    try:
        s.connect(('127.0.0.1', port))
        break
    except ConnectionRefusedError:
        s.close()
        if time.monotonic() >= deadline:
            raise
        time.sleep(0.05)
s.sendall(f'REPORT {b64}\n'.encode('ascii'))
if s.makefile('rb').readline(64) != b'REPORT_OK\n': raise RuntimeError('missing confirmation')
s.close()
PY
}

bench_firewall() {
  local peer=$1 base=$2 tr n port proto family=ipv4 rule out
  shift 2
  local -a sockets=()
  [[ $peer == *:* ]] && family=ipv6
  for tr in "$@"; do
    n=$(transport_index "$tr") || return 1
    port=$((base+n*10))
    if transport_uses_udp_carrier "$tr"; then sockets+=("udp/$port")
    else sockets+=("tcp/$port"); fi
    if [[ $tr == halfduplex* ]]; then sockets+=("udp/$((port+1))"); fi
  done
  info "Benchmark sockets for $peer: ${sockets[*]}"
  if command -v firewall-cmd >/dev/null && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
    for n in "${sockets[@]}"; do
      proto=${n%/*}; port=${n#*/}
      rule="rule family=$family source address=$peer port port=$port protocol=$proto accept"
      firewall-cmd --query-rich-rule="$rule" >/dev/null 2>&1 && continue
      if firewall-cmd --add-rich-rule="$rule" --timeout=1800 >/dev/null; then
        bench_fw_rules+=("$rule")
      else warn "Check $n on the firewall."; fi
    done
  elif command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
    for n in "${sockets[@]}"; do
      proto=${n%/*}; port=${n#*/}
      if ufw show added | grep -F "from $peer to any port $port" | grep -Fq "proto $proto"; then continue; fi
      out=$(ufw allow proto "$proto" from "$peer" to any port "$port" comment "$bench_tag") || { warn "Check $n."; continue; }
      if [[ $out == *"Rule added"* ]]; then bench_ufw+=("$n"); fi
    done
  fi
}

stop_bench_process() {
  local pid=${1:-} i
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 0
  kill -TERM "$pid" 2>/dev/null || true
  for ((i=0;i<15;i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# Preflights and filters out any protocols unsupported by an older local Waterwall binary
# Populates global BENCH_SUPPORTED_PROTOS without subshell stdout capture
bench_filter_supported_protos() { # bdir bbase sink_p wl_peer protos...
  local bdir=$1 bbase=$2 sink_p=$3 wl_peer=$4; shift 4
  local tr
  BENCH_SUPPORTED_PROTOS=()
  bench_write_responder_configs "$bdir" "$bbase" "$sink_p" "$wl_peer" "$*" || return 1
  ( cd "$bdir" && exec "$WW_DIR/Waterwall" --config:"$bdir/core.json" >"$bdir/log/startup.log" 2>&1 ) &
  test_pid=$!
  sleep 1.2
  if kill -0 "$test_pid" 2>/dev/null; then
    kill -TERM "$test_pid" 2>/dev/null || true
    wait "$test_pid" 2>/dev/null || true
    BENCH_SUPPORTED_PROTOS=("$@")
    return 0
  fi
  wait "$test_pid" 2>/dev/null || true

  warn "One or more protocols failed startup (possibly older WaterWall core); probing supported subset..." >&2
  for tr in "$@"; do
    rm -rf "$bdir" && mkdir -p "$bdir/log" "$bdir/libs"
    bench_write_responder_configs "$bdir" "$bbase" "$sink_p" "$wl_peer" "$tr" || return 1
    ( cd "$bdir" && exec "$WW_DIR/Waterwall" --config:"$bdir/core.json" >/dev/null 2>&1 ) &
    test_pid=$!
    sleep 0.55
    if kill -0 "$test_pid" 2>/dev/null; then
      BENCH_SUPPORTED_PROTOS+=("$tr")
      kill -TERM "$test_pid" 2>/dev/null || true
      wait "$test_pid" 2>/dev/null || true
    else
      wait "$test_pid" 2>/dev/null || true
      warn "Skipped unsupported protocol on this binary: $tr" >&2
    fi
  done
}

benchmark_protocols() (
  clear; echo -e "${BOLD}=== Multi-Protocol Live Speed & Ping Benchmark ===${NC}"
  if [[ ! -x $WW_DIR/Waterwall ]]; then
    warn "WaterWall core is not installed yet at $WW_DIR/Waterwall."
    if ask_yn "Install dependencies & download WaterWall core now?" y; then
      install_common_core || return
    else
      return
    fi
  fi
  bench_ensure_python3 || return

  local mode_def=1 side_def=1 peer_def=""
  if [[ -f $STATE_FILE ]]; then
    load_state || return 1
    [[ ${MODE:-reverse} == direct ]] && mode_def=2
    if [[ ${MODE:-reverse} == reverse ]]; then
      [[ ${ROLE:-server} == server ]] && side_def=1 || side_def=2
    else
      [[ ${ROLE:-server} == client ]] && side_def=1 || side_def=2
    fi
    peer_def=${PEER:-}
  fi

  echo
  echo -e "${BOLD}1) Which tunnel direction are you benchmarking?${NC}"
  echo "   1) Reverse (Kharej connects to Iran)"
  echo "   2) Direct  (Iran connects to Kharej)"
  local mc; read -rp "Select [$mode_def]: " mc
  [[ ${mc:-$mode_def} == 2 ]] && MODE=direct || MODE=reverse

  echo
  echo -e "${BOLD}2) Role of THIS server in the benchmark:${NC}"
  if [[ $MODE == reverse ]]; then
    echo "   1) Responder (Iran server — run THIS FIRST)"
    echo "   2) Runner    (Kharej server — run SECOND to test protocols)"
  else
    echo "   1) Responder (Kharej server — run THIS FIRST)"
    echo "   2) Runner    (Iran server — run SECOND to test protocols)"
  fi
  local sc; read -rp "Select [$side_def]: " sc
  sc=${sc:-$side_def}
  [[ $sc =~ ^[12]$ ]] || return 1

  local suite_choice=1 suite_protos bench_single=0
  if [[ $sc == 2 ]]; then
    echo
    echo -e "${BOLD}3) Select benchmark suite:${NC}"
    echo "   1) Quick suite (17 carriers)"
    echo "   2) Full suite (${#TRANSPORTS[@]} carriers)"
    echo "   3) TCP carriers only"
    echo "   4) UDP carriers only (measures a TCP stream inside each carrier)"
    echo "   5) Current TCP carrier only (select 5 on both machines)"
    read -rp "Select [1]: " suite_choice
  else
    echo "   2) All carriers (default)"
    echo "   3) TCP carriers only (select 3 on both machines for splice)"
    echo "   5) Current TCP carrier only (select 5 on both machines)"
    read -rp "Select [2]: " suite_choice || return 1
    suite_choice=${suite_choice:-2}
    [[ $suite_choice =~ ^[235]$ ]] || return 1
  fi
  case "${suite_choice:-1}" in
    2) suite_protos=$(bench_all_protocols_list) ;;
    3) suite_protos=$(bench_tcp_protocols_list) ;;
    4) suite_protos=$(bench_udp_protocols_list) ;;
    5)
      if [[ ! -f $STATE_FILE || $TRANSPORT == halfduplex* ]] || transport_uses_udp_carrier "$TRANSPORT"; then
        err "This test needs a saved TCP carrier."; return 1
      fi
      suite_protos=$TRANSPORT; bench_single=1 ;;
    *) suite_protos=$(bench_quick_protocols_list) ;;
  esac

  if [[ $suite_choice == 3 || $suite_choice == 5 ]]; then
    echo "Test temporary TCP settings without changing the saved tunnel. Match the profile on both machines."
    ask "Test profile (balanced/tcp-fast)" "$( [[ $PROFILE == tcp-fast ]] && echo tcp-fast || echo balanced )"
    [[ $REPLY == balanced || $REPLY == tcp-fast ]] || return 1
    PROFILE=$REPLY
    info "Testing $suite_protos with $PROFILE"
  fi
  info "Uses separate sockets. Existing sessions stay up. Test traffic can saturate the link."
  warn "Use a trusted peer. Benchmark TLS uses temporary self-signed certificates."
  ask "Benchmark base port (range BASE..BASE+$BENCH_SPAN)" "${BENCH_BASE:-34000}"
  if ! valid_port "$REPLY" || (( 10#$REPLY > 65000 )); then
    err "Invalid benchmark base port (must be 1..65000)."
    return 1
  fi
  local bbase=$((10#$REPLY))

  local bdir
  bdir=$(mktemp -d "$WW_DIR/.bench.XXXXXXXX") || return 1
  local avail_protos=() tr wl_peer="" sink_pid="" ww_pid="" test_pid="" bench_tag="ww-test-${BASHPID}"
  local -a bench_fw_rules=() bench_ufw=()
  cleanup_bench() {
    trap - EXIT INT TERM HUP
    local item
    stop_bench_process "$ww_pid"
    stop_bench_process "$test_pid"
    stop_bench_process "$sink_pid"
    for item in "${bench_fw_rules[@]}"; do
      firewall-cmd --remove-rich-rule="$item" >/dev/null || warn "Check temporary test firewall rule."
    done
    for item in "${bench_ufw[@]}"; do
      ufw delete allow proto "${item%/*}" from "$wl_peer" to any port "${item#*/}" comment "$bench_tag" >/dev/null ||
        warn "Check UFW rule $bench_tag for $item."
    done
    rm -rf -- "$bdir"
  }
  trap cleanup_bench EXIT
  trap 'exit 130' INT TERM HUP
  if [[ $sc == 1 ]]; then
    ask "Runner's public source IP (required)" "$peer_def"
    wl_peer=${REPLY#[}; wl_peer=${wl_peer%]}
    valid_ip "$wl_peer" || { err "A valid allowlisted IP is required."; return 1; }
    BENCH_TOKEN=$(gen_random_secret) || return 1
    read -ra avail_protos <<< "$suite_protos"
    if port_in_use tcp "$((bbase + 2))"; then err "Sink port already in use."; return 1; fi
    local sink_p=$((bbase + 2)) rep_file="$WW_DIR/last_benchmark.txt"
    rm -f "$rep_file"

    bench_filter_supported_protos "$bdir" "$bbase" "$sink_p" "$wl_peer" "${avail_protos[@]}" || return 1
    test_pid=""
    avail_protos=("${BENCH_SUPPORTED_PROTOS[@]}")
    if (( ${#avail_protos[@]} == 0 )); then
      err "No protocols could start on Responder. Check $WW_DIR/Waterwall --version or run Option 8 (Update Core)."
      cleanup_bench
      return 1
    fi

    bench_firewall "$wl_peer" "$bbase" "${avail_protos[@]}" || return 1
    bench_run_sink_py "$sink_p" "$rep_file" &
    sink_pid=$!
    sleep 0.3
    kill -0 "$sink_pid" 2>/dev/null || { err "Benchmark sink failed."; return 1; }

    rm -rf "$bdir" && mkdir -p "$bdir/log" "$bdir/libs"
    bench_write_responder_configs "$bdir" "$bbase" "$sink_p" "$wl_peer" "${avail_protos[*]}" || return 1
    ( cd "$bdir" && exec "$WW_DIR/Waterwall" --config:"$bdir/core.json" >"$bdir/log/startup.log" 2>&1 ) &
    ww_pid=$!
    sleep 1.2

    if kill -0 "$ww_pid" 2>/dev/null; then
      ok "Benchmark Responder listening for ${#avail_protos[@]} protocols (ports $((bbase+10))..$((bbase + BENCH_SPAN)))."
      info "Now choose Option 7 -> Runner on the other server. Enter this temporary code:"
      printf '%s\n' "$BENCH_TOKEN"
      info "Results will appear here automatically when finished (type 'q' + Enter to abort early)."
      # Drain any buffered stdin before waiting
      while read -rt 0.05 -n 1000 _; do :; done
      local k_in="" deadline=$((SECONDS+1800))
      while kill -0 "$ww_pid" 2>/dev/null && kill -0 "$sink_pid" 2>/dev/null && [[ ! -s $rep_file ]] && (( SECONDS < deadline )); do
        if read -rt 1 k_in; then
          [[ $k_in == q || $k_in == Q ]] && break
        elif (( $? == 1 )); then break; fi
      done
      if [[ -s $rep_file ]]; then
        ok "Benchmark finished! Report saved to $rep_file."
      elif ! kill -0 "$ww_pid" 2>/dev/null; then
        err "Responder process exited unexpectedly."
        tail -n 15 "$bdir/log/startup.log" "$bdir/log/core.log" "$bdir/log/network.log" 2>/dev/null || true
      fi
    else
      err "Failed to start benchmark responder."
      tail -n 15 "$bdir/log/startup.log" "$bdir/log/core.log" "$bdir/log/network.log" 2>/dev/null || true
    fi
    cleanup_bench
    return
  fi

  # --- Runner Side ---
  while true; do
    ask "Responder server IP" "$peer_def"
    REPLY=${REPLY#[}; REPLY=${REPLY%]}
    valid_ip "$REPLY" && { PEER=$REPLY; break; }
    err "Invalid IP address."
  done

  read -rsp "Temporary code from responder: " BENCH_TOKEN || return 1
  echo
  [[ $BENCH_TOKEN =~ ^[0-9a-f]{32}$ ]] || { err "Invalid temporary code."; return 1; }
  read -ra avail_protos <<< "$suite_protos"
  local dur_sec=2
  ask "Seconds per protocol test (2=quick, 4=thorough)" "2"
  [[ $REPLY =~ ^[1-9][0-9]?$ ]] && (( 10#$REPLY <= 15 )) && dur_sec=$((10#$REPLY))

  local local_p; local_p=$(bench_pick_local_port "$bbase")
  if [[ ! $local_p =~ ^[1-9][0-9]*$ ]]; then
    err "Could not allocate local benchmark port."
    cleanup_bench
    return 1
  fi
  local k=0 raw_rows=() res status ping_ms down_mbps up_mbps note sc_val err_log="$WW_DIR/last_bench_errors.log" has_fail=0
  : > "$err_log"
  echo
  printf "%-16s | %-6s | %-9s | %-11s | %-11s | %s\n" "Protocol" "Status" "Ping (ms)" "Download" "Upload" "Note"
  echo "-----------------+--------+-----------+-------------+-------------+----------------"

  for tr in "${avail_protos[@]}"; do
    k=$(transport_index "$tr")
    local tp=$((bbase + k * 10)) udn=$((bbase + k * 10 + 1))
    rm -rf "$bdir" && mkdir -p "$bdir/log" "$bdir/libs"
    bench_write_initiator_config "$bdir" "$tr" "$PEER" "$tp" "$udn" "$local_p" || return 1
    ( cd "$bdir" && exec "$WW_DIR/Waterwall" --config:"$bdir/core.json" >"$bdir/log/startup.log" 2>&1 ) &
    ww_pid=$!
    case "$tr" in
      stripe|stripe-tls|reality|quic|halfduplex|halfduplex-quic|kcp-tls|gns|gns-obfs|tls|tls-frag|wss|http2|http-split|rtmp|rtmps) sleep 1.0 ;;
      *) sleep 0.6 ;;
    esac

    if kill -0 "$ww_pid" 2>/dev/null; then
      res=$(bench_measure_py "$local_p" "$dur_sec") || res="FAIL|9999|0.00|0.00|MEASUREMENT_ERROR"
    else
      res="FAIL|9999|0.00|0.00|STARTUP_ERR"
    fi
    stop_bench_process "$ww_pid"
    ww_pid=""

    IFS='|' read -r status ping_ms down_mbps up_mbps note <<< "$res"
    sc_val=$(bench_compute_score "$ping_ms" "$down_mbps" "$up_mbps")
    raw_rows+=("${tr}|${status}|${ping_ms}|${down_mbps}|${up_mbps}|${sc_val}|${note}")
    if [[ $status == OK ]]; then
      printf "%-16s | ${GREEN}%-6s${NC} | %7s ms | %6s Mbps | %6s Mbps | %s\n" "$tr" "OK" "$ping_ms" "$down_mbps" "$up_mbps" "-"
    else
      has_fail=1
      {
        echo "=== $tr ($note) ==="
        tail -n 8 "$bdir/log/startup.log" "$bdir/log/core.log" "$bdir/log/network.log" 2>/dev/null || true
      } >> "$err_log"
      printf "%-16s | ${RED}%-6s${NC} | %9s | %11s | %11s | %s\n" "$tr" "FAIL" "-" "-" "-" "${note:-ERR}"
    fi
  done

  local sorted_rows
  sorted_rows=$(printf '%s\n' "${raw_rows[@]}" | bench_rank_results)

  local winner="" win_ping="" win_down="" win_up="" best_low_ping_tr="" best_low_ping_ms="99999"
  local report_txt="" rank=0
  report_txt+="===== WaterWall Protocol Benchmark Leaderboard ($MODE, $PROFILE) ====="$'\n'
  report_txt+=$(printf "%-4s | %-16s | %-9s | %-11s | %-11s | %-6s | %s" "Rank" "Protocol" "Ping" "Download" "Upload" "Score" "Status/Note")$'\n'
  report_txt+="-----+------------------+-----------+-------------+-------------+--------+--------------"$'\n'

  while IFS='|' read -r tr status ping_ms down_mbps up_mbps sc_val note; do
    [[ -n $tr ]] || continue
    rank=$((rank + 1))
    if [[ $status == OK ]]; then
      if [[ -z $winner ]]; then
        winner=$tr; win_ping=$ping_ms; win_down=$down_mbps; win_up=$up_mbps
      fi
      if awk -v a="$ping_ms" -v b="$best_low_ping_ms" 'BEGIN{exit !(a < b)}'; then
        best_low_ping_ms=$ping_ms; best_low_ping_tr=$tr
      fi
      report_txt+=$(printf "%-4s | %-16s | %6s ms | %6s Mbps | %6s Mbps | %-6s | %s" "#$rank" "$tr" "$ping_ms" "$down_mbps" "$up_mbps" "$sc_val" "OK")$'\n'
    else
      report_txt+=$(printf "%-4s | %-16s | %9s | %11s | %11s | %-6s | %s" "#$rank" "$tr" "-" "-" "-" "0" "FAIL (${note:-ERR})")$'\n'
    fi
  done <<< "$sorted_rows"

  if [[ -n $winner ]]; then
    report_txt+=$'\n'"RECOMMENDED BEST PROTOCOL: $winner (option #$(transport_index "$winner"): $(transport_label "$winner"))"$'\n'
    report_txt+=" -> Speed: Down=${win_down} Mbps / Up=${win_up} Mbps | Avg Ping: ${win_ping} ms"$'\n'
    if [[ -n $best_low_ping_tr && $best_low_ping_tr != "$winner" ]]; then
      report_txt+=" -> Lowest Ping alternative: $best_low_ping_tr (${best_low_ping_ms} ms)"$'\n'
    fi
  else
    report_txt+=$'\n'"NO PROTOCOL SUCCEEDED. Check Peer IP ($PEER), firewall ports $((bbase+10))..$((bbase+BENCH_SPAN)), or Responder status."$'\n'
  fi

  clear
  echo -e "${BOLD}$report_txt${NC}"
  printf '%s\n' "$report_txt" > "$WW_DIR/last_benchmark.txt" 2>/dev/null || true
  if (( has_fail )); then
    info "Failure logs saved to: $err_log"
  else
    rm -f "$err_log"
  fi

  if [[ -n $winner ]]; then
    local wk_k
    wk_k=$(transport_index "$winner")
    local wtp=$((bbase + wk_k * 10)) wudn=$((bbase + wk_k * 10 + 1))
    rm -rf "$bdir" && mkdir -p "$bdir/log" "$bdir/libs"
    bench_write_initiator_config "$bdir" "$winner" "$PEER" "$wtp" "$wudn" "$local_p" || return 1
    ( cd "$bdir" && exec "$WW_DIR/Waterwall" --config:"$bdir/core.json" >/dev/null 2>&1 ) &
    ww_pid=$!
    sleep 0.6
    bench_send_report_py "$local_p" "$report_txt" >/dev/null 2>&1 || warn "Report delivery failed. Results saved locally."
    stop_bench_process "$ww_pid"
    ww_pid=""
  fi

  cleanup_bench

  if [[ $bench_single == 1 ]]; then
    info "Test complete. Option 5 applies a profile to this tunnel. No saved settings changed."
    return
  fi
  if [[ -n $winner ]]; then
    info "Best measured carrier: $winner. Check security and reliability before switching BOTH sides with option 6."
    if [[ -f $STATE_FILE ]] && ask_yn "Apply $winner locally now? The other endpoint must be changed too." n; then
      load_state || return 1
      TRANSPORT=$winner
      configure_transport_params "$ROLE" "$MODE" "$TRANSPORT" || return 1
      if tunnel_port_overlaps_user_ports "$BASE" "$UDP" "$MODE" "$TRANSPORT"; then read_base_port 20000; fi
      activate "$ROLE" || return 1
    fi
  fi
)

# ---------------------------------------------------------------------
#  Install / Configuration flow
# ---------------------------------------------------------------------
choose_mode() {
  echo
  echo -e "${BOLD}Tunnel mode:${NC}"
  echo "  1) Reverse  (Kharej connects to Iran)  [recommended]"
  echo "  2) Direct   (Iran connects to Kharej)"
  while true; do
    ask "Select" 1
    case "$REPLY" in
      1) MODE=reverse; break ;;
      2) MODE=direct; break ;;
      *) err "Choose 1 or 2." ;;
    esac
  done
}

choose_transport() { # [default_choice]
  local def=${1:-1}
  echo
  echo -e "${BOLD}Tunnel protocol / transport ($MODE mode):${NC}"
  local i c tr
  for i in "${!TRANSPORTS[@]}"; do
    tr=${TRANSPORTS[i]}
    printf ' %2d) %-16s %s\n' "$((i+1))" "$tr" "$(transport_label "$tr")"
  done
  while true; do
    ask "Select number or name" "$def"
    c=$REPLY
    if [[ $c =~ ^[1-9][0-9]?$ ]] && (( c <= ${#TRANSPORTS[@]} )); then
      TRANSPORT=${TRANSPORTS[c-1]}; break
    elif transport_index "$c" >/dev/null; then
      TRANSPORT=$c; break
    fi
    err "Unknown transport."
  done
}

gen_random_secret() { openssl rand -hex 16; }

ask_credential() {
  local kind=$1 existing=$2 role=$3 val=""
  local prompt="Enter matching $kind"
  [[ -n $existing ]] && prompt+=" (Enter keeps current value)"
  [[ -z $existing && $role == server ]] && prompt+=" (Enter generates a new value)"
  while true; do
    IFS= read -rs -p "$prompt: " val || return 1
    printf '\n'
    if [[ -z $val && -n $existing ]]; then val=$existing; fi
    if [[ -z $val && $role == server ]]; then
      if [[ $kind == UUID ]]; then
        read -r val < /proc/sys/kernel/random/uuid || return 1
      else
        val=$(gen_random_secret) || return 1
      fi
      printf 'Copy this %s privately to the client now. It will not be displayed again.\n%s\n' "$kind" "$val"
    fi
    if [[ $kind == UUID ]]; then
      if valid_uuid "$val"; then PROTO_UUID=$val; break; fi
      err "A valid dashed UUID is required."
    else
      if valid_secret "$val" 16 || { [[ $val == "$existing" ]] && valid_secret "$val" 1; }; then
        PROTO_SECRET=$val; break
      fi
      err "Enter a shared password of 16 to 32 printable ASCII characters."
    fi
  done
}

tls_name() {
  case "$1" in
    wss|ws-h2|http1|http2|http-split) echo "$WS_HOST" ;;
    *) echo "$QUIC_SNI" ;;
  esac
}

configure_transport_params() { # role mode transport
  local role=${1:-$ROLE} mode=${2:-$MODE} tr=${3:-$TRANSPORT}
  case "$tr" in
    vmess|vless-tls) ask_credential UUID "$PROTO_UUID" "$role" || return 1 ;;
    encryption|encryption-aes|reality|trojan-tls) ask_credential password "$PROTO_SECRET" "$role" || return 1 ;;
  esac
  case "$tr" in
    stripe|stripe-tls)
      while true; do
        ask "Parallel TCP connections per carrier (2-32)" "${STRIPE_CONNS:-4}"
        if [[ $REPLY =~ ^[0-9]{1,9}$ ]] && (( 10#$REPLY >= 2 && 10#$REPLY <= 32 )); then
          STRIPE_CONNS=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 2 and 32."
      done
      if [[ $tr == stripe-tls ]]; then
        while true; do
          ask "TLS SNI label (must match on both servers)" "${QUIC_SNI:-quic.waterwall.local}"
          if valid_host "$REPLY"; then
            QUIC_SNI=$REPLY
            break
          fi
          err "Enter a valid SNI string without spaces."
        done
      fi
      ;;
    fisher)
      while true; do
        ask "Parallel race attempts per connection (2-8)" "${FISHER_TRIES:-2}"
        if [[ $REPLY =~ ^[0-9]{1,9}$ ]] && (( 10#$REPLY >= 2 && 10#$REPLY <= 8 )); then
          FISHER_TRIES=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 2 and 8."
      done
      ;;
    kcp-fec)
      while true; do
        ask "FEC data shards (default 10, MUST match other server)" "${FEC_DATA:-10}"
        if [[ $REPLY =~ ^[0-9]{1,9}$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= 128 )); then
          FEC_DATA=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 1 and 128."
      done
      while true; do
        ask "FEC parity shards (default 3 -> recovers ~23% loss, MUST match)" "${FEC_PARITY:-3}"
        if [[ $REPLY =~ ^[0-9]{1,9}$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= 64 && FEC_DATA + 10#$REPLY <= 255 )); then
          FEC_PARITY=$((10#$REPLY))
          break
        fi
        err "Enter an integer >= 1 (data + parity <= 255)."
      done
      ;;
    gns|gns-obfs)
      while true; do
        ask "GNS max send-rate bytes/sec per carrier (maximum 104857600 B/s; lower to measured link capacity if packet loss appears)" "${GNS_RATE:-104857600}"
        if [[ $REPLY =~ ^[0-9]{1,9}$ ]] && (( 10#$REPLY >= 65536 && 10#$REPLY <= 104857600 )); then
          GNS_RATE=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 65536 and 104857600."
      done
      if [[ $tr == gns-obfs ]]; then
        while true; do
          ask "Obfuscator XOR key (1-255, MUST match other server)" "${OBFS_KEY:-165}"
          if [[ $REPLY =~ ^[0-9]{1,9}$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= 255 )); then
            OBFS_KEY=$((10#$REPLY))
            break
          fi
          err "Enter an integer between 1 and 255."
        done
      fi
      ;;
    obfs|kcp-obfs)
      while true; do
        ask "Obfuscator XOR key (1-255, MUST match other server)" "${OBFS_KEY:-165}"
        if [[ $REPLY =~ ^[0-9]{1,9}$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= 255 )); then
          OBFS_KEY=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 1 and 255."
      done
      ;;
    ws|wss|http2|http-split|http1|ws-h2)
      while true; do
        ask "HTTP/WS Host header (e.g. www.cloudflare.com)" "${WS_HOST:-www.cloudflare.com}"
        if valid_host "$REPLY"; then
          WS_HOST=$REPLY
          ask "HTTP path (same on both sides)" "$WS_PATH"
          [[ $REPLY == /* && ! $REPLY =~ [[:space:][:cntrl:]] && ${#REPLY} -le 1024 ]] || { err "Invalid path."; continue; }
          WS_PATH=$REPLY
          break
        fi
        err "Enter a valid hostname without spaces."
      done
      ;;
    reality)
      if [[ $tr == reality ]]; then
        while true; do
          ask "Reality cover domain SNI (TLS 1.3 site on port 443)" "${REALITY_SNI:-www.microsoft.com}"
          if valid_host "$REPLY"; then
            REALITY_SNI=$REPLY
            break
          fi
          err "Enter a valid cover hostname without spaces."
        done
      fi
      ;;
    quic|kcp-tls|halfduplex-quic|tls|tls-frag|rtmps|vless-tls|trojan-tls)
      while true; do
        ask "TLS/QUIC SNI label (must match on both servers)" "${QUIC_SNI:-quic.waterwall.local}"
        if valid_host "$REPLY"; then
          QUIC_SNI=$REPLY
          break
        fi
        err "Enter a valid SNI string without spaces."
      done
      ;;
  esac
  if transport_uses_cert "$tr"; then
    local default=y
    [[ $TLS_VERIFY == 0 && $tr != vless-tls && $tr != trojan-tls ]] && default=n
    info "CA mode requires a public certificate for $(tls_name "$tr") on the responder."
    if [[ $role-$mode == server-reverse || $role-$mode == client-direct ]]; then
      info "Provide $WW_DIR/certs/fullchain.pem and $WW_DIR/certs/privkey.pem for CA mode."
    fi
    if ask_yn "Use CA-verified TLS on both peers?" "$default"; then
      TLS_VERIFY=1
    else
      warn "Self-signed mode does not authenticate the remote endpoint. Use only on trusted paths."
      TLS_VERIFY=0
    fi
  fi
  return 0
}

read_ports() {
  while true; do
    ask "Ports to forward, comma or range (e.g. 443,8080,2053 or 8000-8010)" ""
    parse_ports "$REPLY" && break
    err "Please enter valid ports."
  done
}

read_base_port() {
  local n=${#PORTS[@]} max_needed extra=0
  if [[ $TRANSPORT == raw ]]; then
    extra=$n; [[ $UDP == 1 && $MODE == reverse ]] && extra=$((500 + n))
  else
    case "$TRANSPORT" in
      halfduplex|halfduplex-quic) extra=$(( UDP == 1 ? 950 : 450 )) ;;
      *) extra=$(( UDP == 1 ? 500 : 0 )) ;;
    esac
  fi
  local hint="TCP uses BASE"
  if transport_uses_udp_carrier "$TRANSPORT"; then
    hint="UDP carrier uses BASE"
  elif [[ $TRANSPORT == halfduplex || $TRANSPORT == halfduplex-quic ]]; then
    hint="TCP BASE + UDP BASE+450"
  elif [[ $TRANSPORT == raw ]]; then
    hint="port #i uses BASE+i"
  fi
  [[ $UDP == 1 && ! ($MODE == direct && $TRANSPORT == raw) ]] && hint+=", user-UDP +500"
  [[ $UDP == 1 && $MODE == direct && $TRANSPORT == raw ]] && hint+=", user-UDP BASE+i"
  while true; do
    ask "Tunnel base port ($hint)" "${1:-20000}"
    if valid_port "$REPLY"; then
      max_needed=$((10#$REPLY + extra))
      if (( max_needed <= 65535 )); then
        if tunnel_port_overlaps_user_ports "$REPLY" "$UDP" "$MODE" "$TRANSPORT"; then
          err "A tunnel port conflicts with one of your forwarded ports (${PORTS[*]}). Choose a different base port."
          continue
        fi
        BASE=$((10#$REPLY))
        break
      fi
    fi
    err "Invalid base port (range exceeds 65535)."
  done
}

read_ip() { # prompt allow_empty
  while true; do
    ask "$1" ""
    REPLY=${REPLY#[}; REPLY=${REPLY%]}
    [[ -z $REPLY && $2 == 1 ]] && break
    valid_ip "$REPLY" && break
    err "Invalid IP address."
  done
  PEER=$REPLY
}

save_state() {
  local role=$1
  local now ports_csv temp
  temp=$(mktemp "$STATE_FILE.XXXXXX") || return 1
  now=$(date '+%F %T')
  ports_csv=$(IFS=,; echo "${PORTS[*]}")
  {
    printf 'ROLE=%q\n' "$role"
    printf 'MODE=%q\n' "$MODE"
    printf 'TRANSPORT=%q\n' "${TRANSPORT:-mux}"
    printf 'UDP=%q\n' "$UDP"
    printf 'BASE=%q\n' "$BASE"
    printf 'PEER=%q\n' "${PEER:-}"
    printf 'PORTS=%q\n' "$ports_csv"
    printf 'IPV6=%q\n' "${IPV6:-0}"
    printf 'MIN_UNUSED=%q\n' "$MIN_UNUSED"
    printf 'MUX_CONNS=%q\n' "${MUX_CONNS:-}"
    printf 'WORKERS=%q\n' "${WORKERS:-0}"
    printf 'STRIPE_CONNS=%q\n' "${STRIPE_CONNS:-4}"
    printf 'FISHER_TRIES=%q\n' "${FISHER_TRIES:-2}"
    printf 'FEC_DATA=%q\n' "${FEC_DATA:-10}"
    printf 'FEC_PARITY=%q\n' "${FEC_PARITY:-3}"
    printf 'GNS_RATE=%q\n' "${GNS_RATE:-104857600}"
    printf 'PROTO_SECRET=%q\n' "${PROTO_SECRET:-}"
    printf 'REALITY_SNI=%q\n' "${REALITY_SNI:-www.microsoft.com}"
    printf 'REALITY_PORT=%q\n' "${REALITY_PORT:-443}"
    printf 'QUIC_SNI=%q\n' "${QUIC_SNI:-quic.waterwall.local}"
    printf 'OBFS_KEY=%q\n' "${OBFS_KEY:-165}"
    printf 'WS_HOST=%q\n' "${WS_HOST:-www.cloudflare.com}"
    printf 'WS_PATH=%q\n' "${WS_PATH:-/ws}"
    printf 'PROFILE=%q\n' "$PROFILE"
    if [[ $PROFILE == tcp-fast && $TCP_RX_KIB != auto ]]; then printf 'TCP_RX_KIB=%q\n' "$TCP_RX_KIB"; fi
    printf 'TLS_VERIFY=%q\n' "$TLS_VERIFY"
    printf 'PROTO_UUID=%q\n' "$PROTO_UUID"
    printf 'INSTALLED=%q\n' "$now"
  } > "$temp" && chmod 600 "$temp" && mv -f -- "$temp" "$STATE_FILE" || {
    rm -f -- "$temp"; return 1
  }
}

# Decode only plain or backslash-quoted printf %q output. Never execute state.
decode_state_word() {
  local raw=$1 c i escaped=0 canonical
  REPLY=""
  [[ $raw == "''" || -z $raw ]] && return 0
  for ((i=0; i<${#raw}; ++i)); do
    c=${raw:i:1}
    if (( escaped )); then REPLY+=$c; escaped=0
    elif [[ $c == \\ ]]; then escaped=1
    else REPLY+=$c; fi
  done
  (( ! escaped )) && [[ ! $REPLY =~ [[:cntrl:]] ]] || return 1
  printf -v canonical '%q' "$REPLY"
  [[ $canonical == "$raw" ]]
}

load_state() {
  local key line raw csv=""
  local -A seen=()
  [[ -f $STATE_FILE && ! -L $STATE_FILE ]] || return 1
  ROLE="" MODE="" TRANSPORT=raw UDP="" BASE="" PEER="" IPV6=0 MIN_UNUSED=4 MUX_CONNS="" WORKERS=0
  STRIPE_CONNS=4 FISHER_TRIES=2 FEC_DATA=10 FEC_PARITY=3 GNS_RATE=104857600
  PROFILE=balanced TCP_RX_KIB=auto TLS_VERIFY=0 PROTO_SECRET="" PROTO_UUID="" INSTALLED=""
  REALITY_SNI=www.microsoft.com REALITY_PORT=443 QUIC_SNI=quic.waterwall.local
  OBFS_KEY=165 WS_HOST=www.cloudflare.com WS_PATH=/ws
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -n $line ]] || continue
    [[ ${#line} -le 8192 && $line == *=* ]] || return 1
    key=${line%%=*}; raw=${line#*=}
    case "$key" in
      ROLE|MODE|TRANSPORT|UDP|BASE|PEER|PORTS|IPV6|MIN_UNUSED|MUX_CONNS|WORKERS|STRIPE_CONNS|FISHER_TRIES|FEC_DATA|FEC_PARITY|GNS_RATE|PROTO_SECRET|REALITY_SNI|REALITY_PORT|QUIC_SNI|OBFS_KEY|WS_HOST|WS_PATH|INSTALLED|PROFILE|TCP_RX_KIB|TLS_VERIFY|PROTO_UUID) ;;
      *) err "Unexpected setting in state file."; return 1 ;;
    esac
    [[ -z ${seen[$key]:-} ]] && decode_state_word "$raw" || { err "Invalid saved field $key"; return 1; }
    seen[$key]=1
    if [[ $key == PORTS ]]; then csv=$REPLY; else printf -v "$key" '%s' "$REPLY"; fi
  done < "$STATE_FILE"
  parse_ports "$csv" && validate_settings "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT" ||
    { err "Invalid saved configuration. No changes applied."; return 1; }
}

confirm_overwrite_if_installed() {
  if [[ -f $STATE_FILE ]]; then
    warn "A tunnel is already installed on this server."
    ask_yn "Overwrite it with a new configuration?" n || return 1
  fi
  return 0
}

install_common_core() {
  install_deps && deploy bootstrap
}

update_core() {
  install_deps && deploy update || { err "Core update failed."; return 1; }
  ok "Installed core $(cat "$WW_DIR/VERSION")"
}

install_server() {
  clear; echo -e "${BOLD}=== Install SERVER (Iran) ===${NC}"
  confirm_overwrite_if_installed || return
  choose_mode
  choose_transport
  install_deps || return 1
  configure_transport_params server "$MODE" "$TRANSPORT" || return 1
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port 20000

  if [[ $MODE == reverse ]]; then
    read_ip "Kharej server IP (allowlist)" 0
  else
    read_ip "Kharej server IP" 0
  fi

  local p busy=0
  for p in "${PORTS[@]}"; do
    port_in_use tcp "$p" && { warn "TCP port $p is already in use on this server."; busy=1; }
    [[ $UDP == 1 ]] && port_in_use udp "$p" && { warn "UDP port $p is already in use on this server."; busy=1; }
  done
  if [[ $MODE == reverse ]]; then
    compute_tunnel_ports "$BASE" "$UDP" "$MODE" "$TRANSPORT"
    for p in "${TUNNEL_CARRIER_TCP[@]}"; do
      port_in_use tcp "$p" && { warn "Tunnel TCP port $p is already in use on this server."; busy=1; }
    done
    for p in "${TUNNEL_CARRIER_UDP[@]}"; do
      port_in_use udp "$p" && { warn "Tunnel UDP port $p is already in use on this server."; busy=1; }
    done
  fi
  (( busy )) && ! ask_yn "Continue anyway?" n && return

  activate server || return 1
  print_summary server
}

install_client() {
  clear; echo -e "${BOLD}=== Install CLIENT (Kharej) ===${NC}"
  confirm_overwrite_if_installed || return
  choose_mode
  choose_transport
  install_deps || return 1
  configure_transport_params client "$MODE" "$TRANSPORT" || return 1
  echo
  warn "Use EXACTLY the same mode, protocol, secret/SNI/XOR/FEC (if any), ports (same order if Raw), UDP option and base port as the Iran server."
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port 20000

  if [[ $MODE == reverse ]]; then
    read_ip "Iran server IP" 0
  else
    read_ip "Iran server IP (allowlist)" 0
  fi

  if [[ $MODE == direct ]]; then
    local busy=0 p
    compute_tunnel_ports "$BASE" "$UDP" "$MODE" "$TRANSPORT"
    for p in "${TUNNEL_CARRIER_TCP[@]}"; do
      port_in_use tcp "$p" && { warn "Tunnel TCP port $p is already in use on this server."; busy=1; }
    done
    for p in "${TUNNEL_CARRIER_UDP[@]}"; do
      port_in_use udp "$p" && { warn "Tunnel UDP port $p is already in use on this server."; busy=1; }
    done
    (( busy )) && ! ask_yn "Continue anyway?" n && return
  fi

  activate client || return 1
  print_summary client
}

show_pair_id() {
  local match
  match=$(
    {
      printf '%s\n' "$MODE" "$TRANSPORT" "$UDP" "$BASE" "${PORTS[*]}"
      case "$TRANSPORT" in
        kcp-fec) echo "$FEC_DATA/$FEC_PARITY" ;;
        reality) echo "$REALITY_SNI" ;;
        ws|wss|http1|http2|http-split|ws-h2) echo "$WS_HOST$WS_PATH" ;;
      esac
      if transport_uses_cert "$TRANSPORT"; then echo "$TLS_VERIFY/$(tls_name "$TRANSPORT")"; fi
    } | sha256sum
  ) || return 1
  echo " Profile      : $PROFILE"
  if fast_tcp "$TRANSPORT"; then
    ( set_profile && echo " Peer TCP RX  : $(tcp_peer_receive "$TRANSPORT") bytes (false = Linux autotuning)" )
  fi
  echo " Pair ID      : ${match:0:16} (compare on both sides, excludes credentials and tuning)"
}

print_summary() {
  local role=$1
  compute_tunnel_ports "$BASE" "$UDP" "$MODE" "$TRANSPORT"
  echo
  echo -e "${BOLD}================ Summary ================${NC}"
  echo -e " Role         : ${GREEN}$role$( [[ $role == server ]] && echo ' (Iran)' || echo ' (Kharej)')${NC}"
  echo -e " Mode         : $MODE"
  echo -e " Protocol     : $(transport_label "$TRANSPORT")"
  echo -e " Ports        : $(format_ports_preview "${PORTS[@]}")"
  echo -e " UDP          : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo -e " IPv6         : $( [[ $IPV6 == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available on this kernel')"
  echo -e " Base port    : $BASE"
  (( ${#TUNNEL_CARRIER_TCP[@]} > 0 )) && echo -e " Tunnel TCP   : $(format_ports_preview "${TUNNEL_CARRIER_TCP[@]}")"
  (( ${#TUNNEL_CARRIER_UDP[@]} > 0 )) && echo -e " Tunnel UDP   : $(format_ports_preview "${TUNNEL_CARRIER_UDP[@]}")"
  if transport_uses_mux "$TRANSPORT"; then
    local flow_str; flow_str=$(mux_mode_label "$TRANSPORT")
    if [[ $TRANSPORT == mux-rotate ]]; then
      echo -e " Mux pool     : Timer rotation (20s flow refresh, $flow_str)"
    else
      local mc; mc=$(compute_mux_conns); [[ $TRANSPORT == stripe || $TRANSPORT == stripe-tls ]] && mc=1
      echo -e " Mux pool     : $mc carrier(s)/worker x $(effective_workers) worker(s) ($flow_str)"
    fi
  fi
  [[ $TRANSPORT == obfs || $TRANSPORT == kcp-obfs || $TRANSPORT == gns-obfs ]] && echo -e " Obfs XOR key : $OBFS_KEY"
  [[ $TRANSPORT == kcp-fec ]] && echo -e " FEC shards   : ${FEC_DATA:-10}/${FEC_PARITY:-3}"
  [[ $TRANSPORT == gns || $TRANSPORT == gns-obfs ]] && echo -e " GNS rate     : ${GNS_RATE:-104857600} B/s"
  [[ $TRANSPORT == ws || $TRANSPORT == wss || $TRANSPORT == http2 || $TRANSPORT == http-split || $TRANSPORT == http1 || $TRANSPORT == ws-h2 ]] && echo -e " HTTP/WS Host : $WS_HOST$WS_PATH"
  [[ $TRANSPORT == reality ]] && echo -e " Reality SNI  : $REALITY_SNI"
  [[ $TRANSPORT == quic || $TRANSPORT == kcp-tls || $TRANSPORT == stripe-tls || $TRANSPORT == halfduplex-quic || $TRANSPORT == tls || $TRANSPORT == tls-frag || $TRANSPORT == rtmps ]] && echo -e " TLS/QUIC SNI : $QUIC_SNI"
  echo -e " Peer IP      : ${PEER:-any}"
  show_pair_id
  echo -e " Core version : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo -e " Service      : ${GREEN}running${NC}"
  else
    echo -e " Service      : ${RED}not running${NC}  -> journalctl -u $SERVICE_NAME -n 50"
  fi
  echo -e "${BOLD}=========================================${NC}"
  if [[ $role == server ]]; then
    info "Now run this script on the Kharej server and choose 'Install Client' with the same values."
    info "Users connect to this Iran server IP on ports: $(format_ports_preview "${PORTS[@]}")"
  else
    info "Your service (e.g. Xray/V2Ray) must listen on 127.0.0.1 (or 0.0.0.0) on ports: $(format_ports_preview "${PORTS[@]}")"
  fi
}

# ---------------------------------------------------------------------
#  Status
# ---------------------------------------------------------------------
show_status() {
  clear; echo -e "${BOLD}=== Tunnel Status ===${NC}"
  if [[ ! -f $STATE_FILE ]]; then
    warn "No tunnel installed."
    return
  fi
  load_state || return 1
  local tr=${TRANSPORT:-raw}
  echo " Role      : $ROLE"
  echo " Mode      : $MODE"
  echo " Protocol  : $(transport_label "$tr")"
  echo " Ports     : ${PORTS[*]}"
  echo " UDP       : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo " IPv6      : $( [[ ${IPV6:-0} == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available / not recorded (run Optimize to refresh)')"
  echo " Base port : $BASE"
  if transport_uses_mux "$tr"; then
    local flow_str; flow_str=$(mux_mode_label "$tr")
    if [[ $tr == mux-rotate ]]; then
      echo " Mux pool  : Timer rotation (20s flow refresh, $flow_str)"
    else
      local mc; mc=$(compute_mux_conns "$tr"); [[ $tr == stripe || $tr == stripe-tls ]] && mc=1
      echo " Mux pool  : $mc carrier(s)/worker x $(effective_workers) worker(s) ($flow_str)"
    fi
  fi
  [[ $tr == obfs || $tr == kcp-obfs || $tr == gns-obfs ]] && echo " XOR key   : ${OBFS_KEY:-165}"
  [[ $tr == kcp-fec ]] && echo " FEC       : ${FEC_DATA:-10}/${FEC_PARITY:-3}"
  [[ $tr == gns || $tr == gns-obfs ]] && echo " GNS rate  : ${GNS_RATE:-104857600} B/s"
  [[ $tr == ws || $tr == wss || $tr == http2 || $tr == http-split || $tr == http1 || $tr == ws-h2 ]] && echo " HTTP Host : ${WS_HOST:-www.cloudflare.com}${WS_PATH:-/ws}"
  [[ $tr == reality ]] && echo " SNI       : ${REALITY_SNI:-www.microsoft.com}"
  [[ $tr == quic || $tr == kcp-tls || $tr == stripe-tls || $tr == halfduplex-quic || $tr == tls || $tr == tls-frag || $tr == rtmps ]] && echo " SNI       : ${QUIC_SNI:-quic.waterwall.local}"
  echo " Peer IP   : ${PEER:-any}"
  show_pair_id
  echo " Core      : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  echo " Installed : ${INSTALLED:-unknown}"
  echo
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo -e " Service   : ${GREEN}● running${NC} (since $(systemctl show -p ActiveEnterTimestamp --value "$SERVICE_NAME"))"
  else
    echo -e " Service   : ${RED}● stopped${NC}"
  fi
  echo
  echo -e "${BOLD}Listening sockets (Waterwall):${NC}"
  ss -tulnp 2>/dev/null | grep -i waterwall || echo "  none"
  echo
  echo -e "${BOLD}Established tunnel connections:${NC}"
  local cnt
  cnt=$(ss -tnp state established 2>/dev/null | grep -ci waterwall || true)
  echo "  $cnt"
  echo
  echo -e "${BOLD}Last log lines:${NC}"
  journalctl -u "$SERVICE_NAME" -n 15 --no-pager 2>/dev/null | tail -n 15
  if [[ -s $WW_DIR/log/network.log ]]; then
    echo
    echo -e "${BOLD}Recent network errors:${NC}"
    tail -n 5 "$WW_DIR/log/network.log" 2>/dev/null
  fi
  echo
  echo "  r) Restart service   l) Live log   Enter) Back"
  local c; read -rp "> " c
  case $c in
    r|R) systemctl restart "$SERVICE_NAME" && ok "Restarted." ; sleep 1 ;;
    l|L)
      trap ':' INT
      journalctl -u "$SERVICE_NAME" -f
      trap - INT
      ;;
  esac
}

# ---------------------------------------------------------------------
#  Remove / Uninstall
# ---------------------------------------------------------------------
uninstall_tunnel() {
  clear; echo -e "${BOLD}=== Remove & Uninstall Tunnel ===${NC}"
  if [[ ! -d $WW_DIR && ! -f $SERVICE_FILE ]]; then
    warn "Nothing to remove."
    return
  fi
  ask_yn "This stops the tunnel and deletes $WW_DIR and the service. Continue?" n || return
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload
  local name
  if [[ -f $WW_DIR/core.json ]]; then
    while IFS= read -r name; do
      if [[ $name =~ ^config_(tcp|udp)_(tunnel|[0-9]+)\.json$ ]]; then rm -f -- "$WW_DIR/$name"; fi
    done < <(jq -r '.configs[]' "$WW_DIR/core.json")
  fi
  rm -f -- "$WW_DIR"/{core.json,Waterwall,VERSION,tunnel.env,last_benchmark.txt,last_bench_errors.log}
  rm -f -- "$WW_DIR"/certs/{quic.crt,quic.key,.sni}
  rmdir -- "$WW_DIR"/{libs,log,certs} "$WW_DIR" 2>/dev/null || true
  warn "Review remaining logs, firewall rules and legacy /etc/sysctl.d/99-waterwall.conf separately."
  ok "Tunnel removed and WaterWall uninstalled."
}

# ---------------------------------------------------------------------
#  Edit / Add / Remove Forwarded Ports (without reinstalling)
# ---------------------------------------------------------------------
edit_ports() {
  clear; echo -e "${BOLD}=== Add / Edit Forwarded Ports (No Reinstall) ===${NC}"
  if [[ ! -f $STATE_FILE ]]; then
    warn "No tunnel installed. Run Install Server or Install Client first."
    return
  fi
  load_state || return 1
  local old_udp=$UDP old_tr=${TRANSPORT:-mux}
  local -a old_ports=("${PORTS[@]}") new_ports=() added_ports=() removed_ports=()
  local changed=0 p q found

  echo -e " Role            : ${GREEN}$ROLE$( [[ $ROLE == server ]] && echo ' (Iran)' || echo ' (Kharej)' )${NC}"
  echo -e " Mode            : $MODE | Protocol: $(transport_label "$old_tr")"
  echo -e " Base port       : $BASE"
  echo -e " UDP forwarding  : $( [[ $UDP == 1 ]] && echo -e "${GREEN}enabled${NC}" || echo -e "${YELLOW}disabled${NC}" )"
  echo -e " Current ports   : ${CYAN}${old_ports[*]}${NC} (${#old_ports[@]} port(s))"
  echo
  echo "  1) Add new port(s) or range (e.g. 2083, 8443-8445)"
  echo "  2) Remove port(s) or range"
  echo "  3) Replace full port list"
  echo "  4) Toggle UDP forwarding (currently $( [[ $UDP == 1 ]] && echo enabled || echo disabled ))"
  echo "  0) Back"
  echo
  local choice
  read -rp "Select [1]: " choice
  choice=${choice:-1}

  case "$choice" in
    1)
      local raw_add
      while true; do
        ask "Port(s) to ADD (comma/range, max total $MAX_PORTS)" ""
        [[ -n $REPLY ]] || { info "Cancelled."; return; }
        raw_add=$REPLY
        if parse_ports "$raw_add"; then
          local -a req_add=("${PORTS[@]}")
          new_ports=("${old_ports[@]}")
          for p in "${req_add[@]}"; do
            found=0
            for q in "${new_ports[@]}"; do
              if (( q == p )); then found=1; break; fi
            done
            if (( ! found )); then
              (( ${#new_ports[@]} < MAX_PORTS )) || { err "Maximum $MAX_PORTS ports exceeded."; PORTS=("${old_ports[@]}"); return 1; }
              new_ports+=("$p")
              added_ports+=("$p")
            fi
          done
          if (( ${#added_ports[@]} == 0 )); then
            warn "All entered port(s) are already in the forwarded list."
            PORTS=("${old_ports[@]}")
            return
          fi
          PORTS=("${new_ports[@]}")
          changed=1
          break
        fi
        err "Invalid port specification."
      done
      ;;
    2)
      local raw_del
      while true; do
        ask "Port(s) to REMOVE (comma/range)" ""
        [[ -n $REPLY ]] || { info "Cancelled."; return; }
        raw_del=$REPLY
        if parse_ports "$raw_del"; then
          local -a req_del=("${PORTS[@]}")
          new_ports=()
          for q in "${old_ports[@]}"; do
            found=0
            for p in "${req_del[@]}"; do
              if (( q == p )); then found=1; break; fi
            done
            if (( found )); then
              removed_ports+=("$q")
            else
              new_ports+=("$q")
            fi
          done
          if (( ${#removed_ports[@]} == 0 )); then
            warn "None of the entered ports were present."
            PORTS=("${old_ports[@]}")
            return
          fi
          if (( ${#new_ports[@]} == 0 )); then
            err "Cannot remove all ports (at least 1 forwarded port is required)."
            PORTS=("${old_ports[@]}")
            return
          fi
          PORTS=("${new_ports[@]}")
          changed=1
          break
        fi
        err "Invalid port specification."
      done
      ;;
    3)
      local raw_repl def_csv
      def_csv=$(IFS=,; echo "${old_ports[*]}")
      while true; do
        ask "New complete port list (comma/range, e.g. 443,8080,8443)" "$def_csv"
        raw_repl=$REPLY
        if parse_ports "$raw_repl"; then
          new_ports=("${PORTS[@]}")
          for p in "${new_ports[@]}"; do
            found=0; for q in "${old_ports[@]}"; do (( q == p )) && { found=1; break; }; done
            (( found )) || added_ports+=("$p")
          done
          for q in "${old_ports[@]}"; do
            found=0; for p in "${new_ports[@]}"; do (( q == p )) && { found=1; break; }; done
            (( found )) || removed_ports+=("$q")
          done
          changed=1
          break
        fi
        err "Invalid port list."
      done
      ;;
    4)
      if [[ $UDP == 1 ]]; then UDP=0; else UDP=1; fi
      PORTS=("${old_ports[@]}")
      changed=1
      ;;
    0|*)
      return
      ;;
  esac

  (( changed )) || return

  # Check port conflicts on server for newly added ports or freshly enabled UDP
  if [[ $ROLE == server ]]; then
    local busy=0 check_list=()
    if (( ${#added_ports[@]} > 0 )); then
      check_list=("${added_ports[@]}")
    elif [[ $old_udp == 0 && $UDP == 1 ]]; then
      check_list=("${PORTS[@]}")
    fi
    for p in "${check_list[@]}"; do
      if (( ${#added_ports[@]} > 0 )); then
        port_in_use tcp "$p" && { warn "TCP port $p is already in use on this server."; busy=1; }
      fi
      [[ $UDP == 1 ]] && port_in_use udp "$p" && { warn "UDP port $p is already in use on this server."; busy=1; }
    done
    if (( busy )) && ! ask_yn "Continue anyway?" n; then
      PORTS=("${old_ports[@]}")
      UDP=$old_udp
      return
    fi
  fi

  # Re-check base port range / overlaps (especially important if raw count grew or new ports hit BASE)
  local max_needed extra=0 n=${#PORTS[@]}
  if [[ $old_tr == raw ]]; then
    extra=$n; [[ $UDP == 1 && $MODE == reverse ]] && extra=$((500 + n))
  else
    case "$old_tr" in
      halfduplex|halfduplex-quic) extra=$(( UDP == 1 ? 950 : 450 )) ;;
      *) extra=$(( UDP == 1 ? 500 : 0 )) ;;
    esac
  fi
  max_needed=$((BASE + extra))
  if (( max_needed > 65535 )) || tunnel_port_overlaps_user_ports "$BASE" "$UDP" "$MODE" "$old_tr"; then
    warn "Updated ports overlap or exceed range with current base port ($BASE). Choose a new base port."
    read_base_port 20000
  fi

  activate "$ROLE" || return 1
  if [[ $ROLE == server && $old_udp == 1 && $UDP == 0 ]]; then
    warn "Review obsolete UDP firewall rules for ${old_ports[*]}."
  fi
  if (( ${#removed_ports[@]} )); then warn "Review firewall rules for removed ports: ${removed_ports[*]}"; fi
  warn "Use option 9 on BOTH peers. The client permits only matching destination ports."
}

# ---------------------------------------------------------------------
#  Menu
# ---------------------------------------------------------------------
main_menu() {
  while true; do
    clear
    local st="${RED}not installed${NC}"
    if [[ -f $STATE_FILE ]]; then
      if systemctl is-active --quiet "$SERVICE_NAME"; then st="${GREEN}running${NC}"; else st="${YELLOW}stopped${NC}"; fi
    fi
    echo -e "${CYAN}╔══════════════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}${BOLD}        WaterWall Tunnel Manager (Pro)            ${NC}${CYAN}║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════╝${NC}"
    echo -e "  Tunnel: $st"
    echo
    echo "  1) Install Server  (Iran)"
    echo "  2) Install Client  (Kharej)"
    echo "  3) Status"
    echo "  4) Remove & Uninstall Tunnel"
    echo "  5) Optimize Existing Tunnel (speed & latency tuning)"
    echo "  6) Change Tunnel Protocol / Transport (${#TRANSPORTS[@]} options)"
    echo "  7) Test & Rank Protocols (Live Speed & Ping Benchmark)"
    echo "  8) Update WaterWall Core (latest release)"
    echo "  9) Add / Edit Forwarded Ports (Iran / Client)"
    echo "  0) Exit"
    echo
    local c; read -rp "Select an option: " c || return 0
    case $c in
      1) ( install_server ); pause ;;
      2) ( install_client ); pause ;;
      3) ( show_status ) ;;
      4) ( uninstall_tunnel ); pause ;;
      5) ( optimize_existing ); pause ;;
      6) ( switch_protocol ); pause ;;
      7) ( benchmark_protocols ); pause ;;
      8) ( update_core ); pause ;;
      9) ( edit_ports ); pause ;;
      0) exit 0 ;;
      *) err "Invalid option"; sleep 1 ;;
    esac
  done
}

# Allow sourcing for tests without running the menu
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  require_root
  umask 077
  export LC_ALL=C
  if [[ ! $WW_DIR =~ ^/[a-zA-Z0-9_./-]+/[a-zA-Z0-9_.-]+$ || $(realpath -m -- "$WW_DIR") != "$WW_DIR" ]]; then
    err "Use a dedicated absolute path without spaces, traversal or symlinks."; exit 1
  fi
  if [[ -d $WW_DIR && ! -e $STATE_FILE && ! -e $WW_DIR/Waterwall ]] &&
     [[ -n $(find "$WW_DIR" -mindepth 1 -maxdepth 1 ! -name certs -print -quit) ]]; then
    err "Use an empty dedicated directory for installation."; exit 1
  fi
  for path in "$WW_DIR"/{certs,libs,log,Waterwall,tunnel.env,core.json} "$SERVICE_FILE"; do
    [[ ! -L $path ]] || { err "Refusing managed symlink $path."; exit 1; }
  done
  command -v systemctl >/dev/null && [[ -d /run/systemd/system ]] || { err "Linux with systemd is required."; exit 1; }
  exec 9>/run/waterwall-manager.lock || exit 1
  command -v flock >/dev/null || { err "Install util-linux (flock)."; exit 1; }
  flock -n 9 || { err "Another manager is running."; exit 1; }
  main_menu
fi
