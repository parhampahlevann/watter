#!/usr/bin/env bash
# =====================================================================
#  WaterWall Tunnel Manager (Pro Edition)
#  Server = Iran (ports are forwarded here)  |  Client = Foreign (Kharej)
#  Modes : Reverse (Kharej -> Iran)  |  Direct (Iran -> Kharej)
#  Proto : TCP (+ optional UDP)
#  Core  : https://github.com/radkesvat/WaterWall (latest release)
# =====================================================================

WW_DIR="${WW_DIR:-/etc/waterwall}"
SERVICE_NAME="waterwall"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
GRE_SERVICE_NAME="waterwall-gre"
GRE_SERVICE_FILE="/etc/systemd/system/${GRE_SERVICE_NAME}.service"
STATE_FILE="${WW_DIR}/tunnel.env"
REPO="radkesvat/WaterWall"
MAX_PORTS=400

# Tunnel network layer: "default" (direct IP<->IP) or "gre" (10.10.10.1 <-> 10.10.10.2 over GRE)
LINK_MODE="${LINK_MODE:-default}"
GRE_IFACE="${GRE_IFACE:-ww-gre0}"
GRE_LOCAL_IP="${GRE_LOCAL_IP:-}"
GRE_SERVER_IP="${GRE_SERVER_IP:-10.10.10.1}"
GRE_CLIENT_IP="${GRE_CLIENT_IP:-10.10.10.2}"
GRE_MTU="${GRE_MTU:-1420}"

# Minimum warm spare pool size per worker for Reverse / PreConnect 0-RTT (auto-scaled up per protocol).
MIN_UNUSED="${MIN_UNUSED:-16}"
TRANSPORT="${TRANSPORT:-tcp}"
WORKERS="${WORKERS:-0}"

# Optional transport parameters (persisted in tunnel.env).
STRIPE_CONNS="${STRIPE_CONNS:-6}"
FISHER_TRIES="${FISHER_TRIES:-3}"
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
  for c in curl unzip jq openssl ss ip sysctl; do
    command -v "$c" >/dev/null 2>&1 || missing_cmds+=("$c")
  done
  [[ ${#missing_cmds[@]} -eq 0 ]] && return 0

  if command -v apt-get >/dev/null 2>&1; then
    for c in "${missing_cmds[@]}"; do
      case "$c" in
        ss|ip)  pkg_list+=("iproute2") ;;
        sysctl) pkg_list+=("procps") ;;
        *)      pkg_list+=("$c") ;;
      esac
    done
    pkg_list+=("ca-certificates")
    info "Installing dependencies: ${pkg_list[*]}"
    apt-get update -y >/dev/null 2>&1 || warn "apt-get update returned non-zero; continuing..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkg_list[@]}" >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
    for c in "${missing_cmds[@]}"; do
      case "$c" in
        ss|ip)  pkg_list+=("iproute") ;;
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
        ss|ip)  pkg_list+=("iproute2") ;;
        sysctl) pkg_list+=("procps") ;;
        *)      pkg_list+=("$c") ;;
      esac
    done
    pkg_list+=("ca-certificates")
    info "Installing dependencies: ${pkg_list[*]}"
    apk add --no-cache "${pkg_list[@]}" >/dev/null 2>&1 || true
  fi

  for c in curl unzip jq; do
    command -v "$c" >/dev/null 2>&1 || { err "Could not install '$c'. Install it manually."; return 1; }
  done
  for c in openssl ss sysctl; do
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
  [[ $1 =~ ^[1-9][0-9]*$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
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
  PORTS=()
  raw=${raw// /}
  [[ -z $raw ]] && return 1
  IFS=',' read -ra parts <<< "$raw"
  for part in "${parts[@]}"; do
    [[ -z $part ]] && continue
    if [[ $part =~ ^([0-9]+)-([0-9]+)$ ]]; then
      start=${BASH_REMATCH[1]}
      end=${BASH_REMATCH[2]}
      valid_port "$start" || { err "Invalid range start port: $start"; return 1; }
      valid_port "$end"   || { err "Invalid range end port: $end"; return 1; }
      (( 10#$start <= 10#$end )) || { err "Invalid port range: $part"; return 1; }
      (( 10#$end - 10#$start + 1 <= MAX_PORTS )) || { err "Range too large (max $MAX_PORTS ports): $part"; return 1; }
      for (( p = 10#$start; p <= 10#$end; p++ )); do
        [[ " ${PORTS[*]} " == *" $p "* ]] || PORTS+=("$p")
        (( ${#PORTS[@]} <= MAX_PORTS )) || { err "Maximum $MAX_PORTS ports."; return 1; }
      done
    else
      valid_port "$part" || { err "Invalid port: $part"; return 1; }
      [[ " ${PORTS[*]} " == *" $part "* ]] || PORTS+=("$part")
      (( ${#PORTS[@]} <= MAX_PORTS )) || { err "Maximum $MAX_PORTS ports."; return 1; }
    fi
  done
  [[ ${#PORTS[@]} -gt 0 ]]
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
  if [[ -n $def ]]; then read -rp "$prompt [$def]: " REPLY; REPLY=${REPLY:-$def}
  else read -rp "$prompt: " REPLY; fi
}

ask_yn() { # ask_yn "prompt" y|n
  local def=$2 r
  read -rp "$1 [$( [[ $def == y ]] && echo Y/n || echo y/N )]: " r
  r=${r:-$def}
  [[ $r =~ ^[Yy] ]]
}

cpu_count() {
  local n
  n=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
  [[ $n =~ ^[1-9][0-9]*$ ]] || n=2
  echo "$n"
}

# Returns 0 when initiator uses PreConnectClient in Direct mode (0-RTT without Mux).
transport_uses_preconnect_client() {
  case "${1:-$TRANSPORT}" in
    raw|keepalive) return 1 ;;
    *) return 0 ;;
  esac
}

# Returns 0 when responder uses PreConnectServer in Direct mode (matches PreConnectClient).
transport_uses_preconnect_server() {
  case "${1:-$TRANSPORT}" in
    raw|keepalive|halfduplex|halfduplex-quic|http-split) return 1 ;;
    *) return 0 ;;
  esac
}

# Computes per-worker warm spare count for ReverseClient or PreConnectClient (no Mux).
# Usage: compute_pool_spares TRANSPORT [is_udp=0|1] [is_preconnect=0|1]
compute_pool_spares() {
  local tr=${1:-$TRANSPORT} is_udp=${2:-0} is_pre=${3:-0}
  local base_val=16 user_min=${MIN_UNUSED:-16}
  [[ $user_min =~ ^[1-9][0-9]*$ ]] || user_min=16

  if (( is_udp )); then
    case "$tr" in
      stripe|stripe-tls|halfduplex|halfduplex-quic|http-split|fisher) base_val=2 ;;
      tcp|preconnect|encryption|encryption-aes|obfs|bgp4|ws|rtmp)      base_val=8 ;;
      *) base_val=6 ;;
    esac
  else
    case "$tr" in
      stripe|stripe-tls|halfduplex|halfduplex-quic|http-split|fisher)
        base_val=$(( is_pre ? 4 : 6 ))
        ;;
      tcp|encryption|encryption-aes|obfs|bgp4|ws|rtmp)
        base_val=$(( is_pre ? 24 : 32 ))
        ;;
      preconnect)
        base_val=16
        ;;
      *)
        base_val=$(( is_pre ? 12 : 16 ))
        ;;
    esac
  fi

  local out=$base_val
  if (( user_min > out )) && [[ $tr != stripe && $tr != stripe-tls && $tr != halfduplex && $tr != halfduplex-quic && $tr != http-split && $tr != fisher ]]; then
    out=$user_min
  fi
  if (( is_pre && out > 64 )); then
    out=64
  fi
  echo "$out"
}

# Populates global arrays:
#   TUNNEL_TCP_PORTS / TUNNEL_UDP_PORTS / TUNNEL_UDP_PROTO (logical user TCP/UDP tunnel ports)
#   TUNNEL_CARRIER_TCP / TUNNEL_CARRIER_UDP (actual L4 listener sockets needed for firewall & overlap checks)
compute_tunnel_ports() {
  local base=${1:-$BASE} udp=${2:-$UDP} mode=${3:-$MODE} transport=${4:-$TRANSPORT}
  local p i=0 tp utp
  local need_tcp_consolidated=0 need_udp_consolidated=0
  TUNNEL_TCP_PORTS=()
  TUNNEL_UDP_PORTS=()
  TUNNEL_CARRIER_TCP=()
  TUNNEL_CARRIER_UDP=()
  TUNNEL_UDP_PROTO=$( [[ $mode == direct && $transport == raw ]] && echo udp || echo tcp )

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
  for tp in "${TUNNEL_CARRIER_TCP[@]}" "${TUNNEL_CARRIER_UDP[@]}" "${TUNNEL_TCP_PORTS[@]}" "${TUNNEL_UDP_PORTS[@]}"; do
    for up in "${PORTS[@]}"; do
      if (( tp == up )); then
        return 0
      fi
    done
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

extract_and_verify_core() {
  local zip_path=$1 tmp_dir=$2 tag=$3
  local xdir="$tmp_dir/x" bin
  rm -rf "$xdir"
  mkdir -p "$xdir"
  unzip -oq "$zip_path" -d "$xdir" || { err "Invalid zip file."; return 1; }
  bin=$(find "$xdir" -type f -name 'Waterwall' | head -n1)
  if [[ -z $bin ]]; then
    bin=$(find "$xdir" -type f -iname 'Waterwall*' ! -iname '*.zip' ! -iname '*.exe' ! -iname '*.dll' ! -iname '*.so*' ! -iname '*.txt' ! -iname '*.md' | head -n1)
  fi
  [[ -n $bin ]] || { err "WaterWall binary not found in zip."; return 1; }
  chmod +x "$bin"

  # Stage inside WW_DIR (avoid /tmp noexec mounts failing --version)
  mkdir -p "$WW_DIR/libs" "$WW_DIR/log"
  install -m 755 "$bin" "$WW_DIR/.Waterwall.test"
  if ! "$WW_DIR/.Waterwall.test" --version >/dev/null 2>&1; then
    rm -f "$WW_DIR/.Waterwall.test"
    warn "Downloaded binary is incompatible with this CPU/kernel (failed --version check)."
    return 1
  fi
  mv -f "$WW_DIR/.Waterwall.test" "$WW_DIR/Waterwall"
  chmod 755 "$WW_DIR/Waterwall"
  if [[ -d "$(dirname "$bin")/libs" ]]; then
    cp -r "$(dirname "$bin")/libs/." "$WW_DIR/libs/" 2>/dev/null || true
  fi
  echo "${tag:-unknown}" > "$WW_DIR/VERSION"
  return 0
}

download_core() {
  local tmp url tag="" json cand installed=0
  mkdir -p "$WW_DIR"
  tmp="$WW_DIR/.tmp_install"
  rm -rf "$tmp" && mkdir -p "$tmp"

  if ask_yn "Do you already have the WaterWall zip file on this server (offline install)?" n; then
    ask "Full path of the zip file" ""
    [[ -f $REPLY ]] || { err "File not found: $REPLY"; rm -rf "$tmp"; return 1; }
    if extract_and_verify_core "$REPLY" "$tmp" "manual"; then
      installed=1
    fi
  else
    local candidates
    candidates=$(pick_asset_candidates)
    [[ -n $candidates ]] || { err "Unsupported CPU architecture: $(uname -m)"; rm -rf "$tmp"; return 1; }

    info "Fetching latest release info from GitHub..."
    json=$(curl -fsSL --max-time 25 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null || true)
    if [[ -n $json ]]; then
      tag=$(jq -r '.tag_name // empty' <<< "$json" 2>/dev/null || true)
      for cand in $candidates; do
        url=$(jq -r --arg n "$cand" '.assets[]? | select(.name==$n) | .browser_download_url' <<< "$json" 2>/dev/null | head -n1)
        [[ -n $url ]] || continue
        info "Version: ${tag:-latest} ($cand)"
        info "Downloading: $url"
        if curl -fL --retry 2 --max-time 300 -o "$tmp/ww.zip" "$url" && extract_and_verify_core "$tmp/ww.zip" "$tmp" "$tag"; then
          installed=1
          break
        fi
        warn "Trying next compatible build..."
      done
    fi

    if (( ! installed )); then
      warn "GitHub API unavailable or rate-limited; falling back to direct release URLs..."
      for cand in $candidates; do
        url="https://github.com/${REPO}/releases/latest/download/${cand}"
        info "Downloading: $url"
        if curl -fL --retry 2 --max-time 300 -o "$tmp/ww.zip" "$url" && extract_and_verify_core "$tmp/ww.zip" "$tmp" "latest"; then
          installed=1
          break
        fi
      done
    fi
  fi

  rm -rf "$tmp"
  if (( installed )); then
    ok "WaterWall core installed: $WW_DIR/Waterwall ($(cat "$WW_DIR/VERSION" 2>/dev/null))"
    return 0
  fi
  err "Download/install failed. If GitHub is filtered on this server, download the zip"
  err "on another machine, upload it here and choose the offline option."
  return 1
}

# ---------------------------------------------------------------------
#  Config generation & transport metadata
# ---------------------------------------------------------------------
# Returns "true" if kernel socket max >= 16 MiB (allows WaterWall 16 MiB SO_SNDBUF/RCVBUF),
# otherwise "false" (preserves kernel autotuning without setsockopt failure on restricted VMs).
sock_large_buf_val() {
  local wm rm
  wm=$(cat /proc/sys/net/core/wmem_max 2>/dev/null || echo 16777216)
  rm=$(cat /proc/sys/net/core/rmem_max 2>/dev/null || echo 16777216)
  if [[ $wm =~ ^[0-9]+$ && $rm =~ ^[0-9]+$ ]] && (( wm >= 16777216 && rm >= 16777216 )); then
    echo "true"
  else
    echo "false"
  fi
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

whitelist_json() { # peer [bind_addr]
  local peer=$1 bind_addr=${2:-}
  [[ -n $peer ]] || return 0
  if [[ $peer == *:* ]]; then
    printf ', "whitelist": ["%s/128"]' "$peer"
  elif [[ -n $bind_addr && $bind_addr != *:* ]]; then
    printf ', "whitelist": ["%s/32"]' "$peer"
  else
    printf ', "whitelist": ["%s/32", "::ffff:%s/128"]' "$peer" "$peer"
  fi
}

carrier_udp_mtus() { # sets UDP_CARRIER_MTU and QUIC_CARRIER_MTU safely inside link MTU
  UDP_CARRIER_MTU=1380
  QUIC_CARRIER_MTU=1350
  if [[ ${LINK_MODE:-default} == gre ]]; then
    local gmtu=${GRE_MTU:-1436}
    UDP_CARRIER_MTU=$(( gmtu - 80 )); (( UDP_CARRIER_MTU < 604 )) && UDP_CARRIER_MTU=604
    QUIC_CARRIER_MTU=$(( gmtu - 120 )); (( QUIC_CARRIER_MTU < 1200 )) && QUIC_CARRIER_MTU=1200
  fi
}

transport_uses_udp_carrier() {
  case "${1:-$TRANSPORT}" in
    kcp|kcp-fec|kcp-obfs|kcp-tls|gns|gns-obfs|enet|quic) return 0 ;;
    *) return 1 ;;
  esac
}

transport_uses_cert() {
  case "${1:-$TRANSPORT}" in
    quic|kcp-tls|stripe-tls|halfduplex-quic|tls|tls-frag|wss|http2|http-split|rtmps) return 0 ;;
    *) return 1 ;;
  esac
}

transport_label() {
  case "${1:-$TRANSPORT}" in
    tcp)             echo "Plain Fast TCP (0-RTT PreConnect + Kernel Splice)" ;;
    preconnect)      echo "PreConnect TCP (Warm 1:1 Pool + Kernel Splice)" ;;
    raw)             echo "Raw (1:1 plain TCP + native UDP)" ;;
    keepalive)       echo "KeepAlive TCP (1:1 + 20s Dead-Link Watchdog)" ;;
    fisher)          echo "ConnectionFisher (Races ${FISHER_TRIES:-3}x TCP + 0-RTT)" ;;
    kcp)             echo "KCP (Uncapped + 20ms RTO + 0-Delay ACK, MTU 1380)" ;;
    kcp-fec)         echo "KCP + FEC (Reed-Solomon ${FEC_DATA:-10}/${FEC_PARITY:-3}, Direct)" ;;
    kcp-obfs)        echo "KCP + XOR Obfs (Anti-UDP DPI, Direct)" ;;
    kcp-tls)         echo "KCP + TLS 1.3 (Encrypted UDP, 1-pkt X25519)" ;;
    gns)             echo "GNS (Valve AES-256-GCM UDP, 0-Nagle, Uncapped)" ;;
    gns-obfs)        echo "GNS + XOR Obfs (0-Nagle, Anti-0-Pad DPI, Uncapped)" ;;
    enet)            echo "ENet (Reliable UDP 1.3, 32M Buf, Uncapped)" ;;
    quic)            echo "QUIC v1 (TLS 1.3 + BBRv2 UDP, 16M Window)" ;;
    stripe)          echo "ConnectionStripe (${STRIPE_CONNS:-6}x Parallel TCP + Direct)" ;;
    stripe-tls)      echo "ConnectionStripe + TLS 1.3 (${STRIPE_CONNS:-6}x TLS, Direct)" ;;
    halfduplex)      echo "HalfDuplex (TCP up + KCP dn, Direct)" ;;
    halfduplex-quic) echo "HalfDuplex (TLS up + QUIC/BBRv2 dn, Direct)" ;;
    bgp4)            echo "BGP4 (BGP framing camouflage + 0-RTT)" ;;
    obfs)            echo "Obfuscator (XOR+TLS hdr + 0-RTT)" ;;
    encryption)      echo "Encryption (ChaCha20-Poly1305 AEAD + 0-RTT)" ;;
    encryption-aes)  echo "Encryption (AES-256-GCM HW-Accel + 0-RTT)" ;;
    tls)             echo "TLS 1.3 (Chrome FP + 1-pkt X25519 + Tickets)" ;;
    tls-frag)        echo "TLS 1.3 + ClientHello Frag (Anti-SNI DPI + 0-RTT)" ;;
    ws)              echo "WebSocket (HTTP/1.1 WS + 0-RTT)" ;;
    wss)             echo "WebSocket + TLS 1.3 (WSS + 1-pkt X25519)" ;;
    http2)           echo "HTTP/2 + TLS 1.3 (Chrome h2 128M Window + 0-RTT)" ;;
    http-split)      echo "HTTP/1.1 Split + TLS 1.3 (POST+GET Direct)" ;;
    rtmp)            echo "RTMP (Media Stream + 4M Window + 0-RTT)" ;;
    rtmps)           echo "RTMPS (RTMP + TLS 1.3 + 4M Window)" ;;
    reality)         echo "Reality v2 (Cover-Site TLS 1.3 + AEAD + 0-RTT)" ;;
    *)               echo "${1:-unknown}" ;;
  esac
}

transport_index() {
  case "${1:-$TRANSPORT}" in
    tcp)             echo 1 ;;
    preconnect)      echo 2 ;;
    raw)             echo 3 ;;
    keepalive)       echo 4 ;;
    fisher)          echo 5 ;;
    kcp)             echo 6 ;;
    kcp-fec)         echo 7 ;;
    kcp-obfs)        echo 8 ;;
    kcp-tls)         echo 9 ;;
    gns)             echo 10 ;;
    gns-obfs)        echo 11 ;;
    enet)            echo 12 ;;
    quic)            echo 13 ;;
    stripe)          echo 14 ;;
    stripe-tls)      echo 15 ;;
    halfduplex)      echo 16 ;;
    halfduplex-quic) echo 17 ;;
    bgp4)            echo 18 ;;
    obfs)            echo 19 ;;
    encryption)      echo 20 ;;
    encryption-aes)  echo 21 ;;
    tls)             echo 22 ;;
    tls-frag)        echo 23 ;;
    ws)              echo 24 ;;
    wss)             echo 25 ;;
    http2)           echo 26 ;;
    http-split)      echo 27 ;;
    rtmp)            echo 28 ;;
    rtmps)           echo 29 ;;
    reality)         echo 30 ;;
    *)               echo 1 ;;
  esac
}

write_core_json() {
  local transport_mode="tcp" workers_override=""
  while [[ ${1:-} == --* ]]; do
    case "$1" in
      --transport) transport_mode=$2; shift 2 ;;
      --workers)   workers_override=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  local files=("$@") list="" f splice_val=true workers_val dns_strat="prefer-ipv4" core_mtu
  [[ $transport_mode == halfduplex || $transport_mode == halfduplex-quic ]] && splice_val=false
  workers_val=${workers_override:-${WORKERS:-0}}
  [[ ${IPV6:-1} == 0 ]] && dns_strat="only-ipv4"
  core_mtu=${CORE_MTU:-$( [[ ${LINK_MODE:-default} == gre ]] && echo "${GRE_MTU:-1436}" || echo 1500 )}
  for f in "${files[@]}"; do list+="\"$f\","; done
  list=${list%,}
  cat > "$WW_DIR/core.json" <<EOF
{
  "log": {
    "path": "log/",
    "internal": { "loglevel": "WARN",  "file": "internal.log", "console": false },
    "core":     { "loglevel": "INFO",  "file": "core.log",     "console": true },
    "network":  { "loglevel": "ERROR", "file": "network.log",  "console": false },
    "dns":      { "loglevel": "ERROR", "file": "dns.log",      "console": false }
  },
  "dns": {
    "domain-strategy": "$dns_strat"
  },
  "misc": {
    "workers": $workers_val,
    "ram-profile": "server",
    "mtu": $core_mtu,
    "splice": $splice_val,
    "tcp-tune": true,
    "try-enabling-bbr": true,
    "libs-path": "libs/"
  },
  "configs": [ $list ]
}
EOF
}

# Emits responder-side carrier node(s) ending WITHOUT a trailing comma.
# Next target receiving reconstructed byte stream is $target_node.
responder_carrier_nodes() { # t udn wl transport target_node
  local t=$1 udn=$2 wl=$3 tr=$4 target=$5
  local sec_esc sni_esc quic_sni_esc cert_esc key_esc ws_esc ws_path_esc dns_strat
  sec_esc=$(json_escape "${PROTO_SECRET:-ww_default_secret_key1}")
  sni_esc=$(json_escape "${REALITY_SNI:-www.microsoft.com}")
  quic_sni_esc=$(json_escape "${QUIC_SNI:-quic.waterwall.local}")
  cert_esc=$(json_escape "${CERT_FILE:-$WW_DIR/certs/quic.crt}")
  key_esc=$(json_escape "${KEY_FILE:-$WW_DIR/certs/quic.key}")
  ws_esc=$(json_escape "${WS_HOST:-www.cloudflare.com}")
  ws_path_esc=$(json_escape "${WS_PATH:-/ws}")
  dns_strat=$( [[ ${IPV6:-1} == 0 ]] && echo "only-ipv4" || echo "prefer-ipv4" )

  local large_buf; large_buf=$(sock_large_buf_val)
  local listen_bind=${TUNNEL_LISTEN_ADDR:-$LISTEN_ADDR}
  carrier_udp_mtus
  # TCP sockets omit setsockopt SO_SNDBUF/RCVBUF lock so Linux BBR + tcp_rmem/tcp_wmem autotuning prevents upload bufferbloat.
  local tcp_buf='"nodelay": true, "large-send-buffer": false, "large-recv-buffer": false'
  local udp_buf="\"large-send-buffer\": $large_buf, \"large-recv-buffer\": $large_buf"
  # High-BDP zero-collapse KCP: 8192 window (~11 MiB/session), 20ms minRTO, 4096 initial cwnd, instant ACK.
  local kcp_opt="\"kcp-nodelay\": true, \"kcp-interval-ms\": 10, \"kcp-resend\": 2, \"kcp-no-congestion-control\": true, \"kcp-send-window\": 8192, \"kcp-recv-window\": 8192, \"kcp-initial-cwnd\": 4096, \"kcp-rx-minrto-ms\": 20, \"kcp-ack-batch\": 1, \"kcp-send-buffer-limit\": 0, \"send-mtu\": $UDP_CARRIER_MTU"
  # GNS with 0us Nagle delay (instant TX) and max warning-free 9 MiB send buffer budget.
  local gns_opt="\"send-mtu\": $UDP_CARRIER_MTU, \"send-rate\": ${GNS_RATE:-104857600}, \"nagle-time-us\": 0, \"send-buffer-limit\": 9437184, \"receive-buffer-limit\": 33554432, \"carrier-queue-limit\": 8192"
  local enet_opt="\"send-mtu\": $UDP_CARRIER_MTU, \"incoming-bandwidth\": 0, \"outgoing-bandwidth\": 0, \"send-buffer-limit\": 33554432, \"receive-buffer-limit\": 33554432, \"carrier-queue-limit\": 8192"
  local quic_opt="\"cert-file\": \"$cert_esc\", \"key-file\": \"$key_esc\", \"protocol\": \"h3\", \"max-packet-size\": $QUIC_CARRIER_MTU, \"receive-window-bytes\": 16777216, \"max-buffered-bytes\": 67108864, \"max-buffered-buffers\": 8192, \"idle-timeout-ms\": 90000"

  case "$tr" in
    keepalive)
      cat <<EOF
    { "name": "ka_s", "type": "KeepAliveServer",
      "settings": {}, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "ka_s" }
EOF
      ;;
    fisher)
      cat <<EOF
    { "name": "fisher_s", "type": "ConnectionFisherServer",
      "settings": {}, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "fisher_s" }
EOF
      ;;
    kcp)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": false, $kcp_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    kcp-fec)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": true, "fec-data-shards": ${FEC_DATA:-10}, "fec-parity-shards": ${FEC_PARITY:-3}, $kcp_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    kcp-obfs)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": false, $kcp_opt }, "next": "$target" },
    { "name": "obf_s", "type": "ObfuscatorServer",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "kcp_s" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, $udp_buf$wl }, "next": "obf_s" }
EOF
      ;;
    kcp-tls)
      cat <<EOF
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["h2", "http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "$target" },
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": false, $kcp_opt }, "next": "tls_s" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    gns)
      cat <<EOF
    { "name": "gns_s", "type": "GnsServer",
      "settings": { $gns_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, $udp_buf$wl }, "next": "gns_s" }
EOF
      ;;
    gns-obfs)
      cat <<EOF
    { "name": "gns_s", "type": "GnsServer",
      "settings": { $gns_opt }, "next": "$target" },
    { "name": "obf_s", "type": "ObfuscatorServer",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "gns_s" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, $udp_buf$wl }, "next": "obf_s" }
EOF
      ;;
    enet)
      cat <<EOF
    { "name": "enet_s", "type": "EnetServer",
      "settings": { $enet_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, $udp_buf$wl }, "next": "enet_s" }
EOF
      ;;
    quic)
      cat <<EOF
    { "name": "quic_s", "type": "QuicServer",
      "settings": { $quic_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, $udp_buf$wl }, "next": "quic_s" }
EOF
      ;;
    stripe)
      cat <<EOF
    { "name": "stripe_s", "type": "ConnectionStripeServer",
      "settings": { "max-connections": 32, "receive-window-bytes": 16777216, "max-buffered-bytes": 67108864 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "stripe_s" }
EOF
      ;;
    stripe-tls)
      cat <<EOF
    { "name": "stripe_s", "type": "ConnectionStripeServer",
      "settings": { "max-connections": 32, "receive-window-bytes": 16777216, "max-buffered-bytes": 67108864 }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["h2", "http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "stripe_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    halfduplex)
      cat <<EOF
    { "name": "hd_s_up", "type": "HalfDuplexServer",
      "settings": {}, "next": "$target" },
    { "name": "peer_in_up", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "hd_s_up" },
    { "name": "hd_s_dn", "type": "HalfDuplexServer",
      "settings": { "pair": "hd_s_up" } },
    { "name": "kcp_s_dn", "type": "KcpServer",
      "settings": { "fec": false, $kcp_opt }, "next": "hd_s_dn" },
    { "name": "peer_in_dn", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $udn, $udp_buf$wl }, "next": "kcp_s_dn" }
EOF
      ;;
    halfduplex-quic)
      cat <<EOF
    { "name": "hd_s_up", "type": "HalfDuplexServer",
      "settings": {}, "next": "$target" },
    { "name": "tls_s_up", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "hd_s_up" },
    { "name": "peer_in_up", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "tls_s_up" },
    { "name": "hd_s_dn", "type": "HalfDuplexServer",
      "settings": { "pair": "hd_s_up" } },
    { "name": "quic_s_dn", "type": "QuicServer",
      "settings": { $quic_opt }, "next": "hd_s_dn" },
    { "name": "peer_in_dn", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $udn, $udp_buf$wl }, "next": "quic_s_dn" }
EOF
      ;;
    bgp4)
      cat <<EOF
    { "name": "bgp_s", "type": "Bgp4Server",
      "settings": {}, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "bgp_s" }
EOF
      ;;
    obfs)
      cat <<EOF
    { "name": "obf_s", "type": "ObfuscatorServer",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": true }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "obf_s" }
EOF
      ;;
    encryption)
      cat <<EOF
    { "name": "enc_s", "type": "EncryptionServer",
      "settings": { "algorithm": "chacha20-poly1305", "password": "$sec_esc", "salt": "ww-tunnel", "kdf-iterations": 1000, "max-frame-size": 16356 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "enc_s" }
EOF
      ;;
    encryption-aes)
      cat <<EOF
    { "name": "enc_s", "type": "EncryptionServer",
      "settings": { "algorithm": "aes-256-gcm", "password": "$sec_esc", "salt": "ww-tunnel", "kdf-iterations": 1000, "max-frame-size": 16356 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "enc_s" }
EOF
      ;;
    tls|tls-frag)
      cat <<EOF
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["h2", "http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    ws)
      cat <<EOF
    { "name": "ws_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "http-version": 1, "websocket": true }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "ws_s" }
EOF
      ;;
    wss)
      cat <<EOF
    { "name": "ws_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "http-version": 1, "websocket": true }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "ws_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    http2)
      cat <<EOF
    { "name": "http_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "method": "POST", "http-version": 2, "http2-data-limit": 67108864, "http2-stream-window": 67108864, "http2-connection-window": 134217728 }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["h2"], "session-cache": "builtin", "session-tickets": true }, "next": "http_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    http-split)
      cat <<EOF
    { "name": "http_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "http-version": 1, "http1-mode": "split", "no-split-upload-buffering-limit": true, "split": { "upload-method": "POST", "download-method": "GET", "id-placement": "query", "id-name": "sid", "direction-placement": "query", "direction-name": "part" } }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "http_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    rtmp)
      cat <<EOF
    { "name": "rtmp_s", "type": "RtmpServer",
      "settings": { "app": "waterwall", "stream": "tunnel", "peer-bandwidth-window": 4194304 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "rtmp_s" }
EOF
      ;;
    rtmps)
      cat <<EOF
    { "name": "rtmp_s", "type": "RtmpServer",
      "settings": { "app": "waterwall", "stream": "tunnel", "peer-bandwidth-window": 4194304 }, "next": "$target" },
    { "name": "tls_s", "type": "TlsServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "select-alpns": ["http/1.1"], "session-cache": "builtin", "session-tickets": true }, "next": "rtmp_s" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "tls_s" }
EOF
      ;;
    reality)
      cat <<EOF
    { "name": "visitor_site", "type": "TcpConnector",
      "settings": { "address": "$sni_esc", "port": ${REALITY_PORT:-443}, "dns-behaviour": { "resolve": true, "strategy": "$dns_strat" }, $tcp_buf } },
    { "name": "reality_s", "type": "RealityServer",
      "settings": { "destination": "visitor_site", "password": "$sec_esc", "algorithm": "chacha20-poly1305", "sniffing-attempts": 8, "kdf-iterations": 1000 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "reality_s" }
EOF
      ;;
    *)
      cat <<EOF
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$listen_bind", "port": $t, $tcp_buf$wl }, "next": "$target" }
EOF
      ;;
  esac
}

# Emits initiator-side carrier node(s) ending WITHOUT a trailing comma.
# Entry node name is always "peer_tx".
initiator_carrier_nodes() { # peer_ip t udn transport
  local peer=$1 t=$2 udn=$3 tr=$4
  local sec_esc sni_esc quic_sni_esc ws_esc ws_path_esc sc
  sec_esc=$(json_escape "${PROTO_SECRET:-ww_default_secret_key1}")
  sni_esc=$(json_escape "${REALITY_SNI:-www.microsoft.com}")
  quic_sni_esc=$(json_escape "${QUIC_SNI:-quic.waterwall.local}")
  ws_esc=$(json_escape "${WS_HOST:-www.cloudflare.com}")
  ws_path_esc=$(json_escape "${WS_PATH:-/ws}")
  sc=${STRIPE_CONNS:-6}

  local large_buf; large_buf=$(sock_large_buf_val)
  carrier_udp_mtus
  # Omit SO_SNDBUF/RCVBUF lock on TCP sockets so BBR + tcp_rmem/tcp_wmem autotune cleanly.
  local tcp_out='"nodelay": true, "fastopen": false, "large-send-buffer": false, "large-recv-buffer": false'
  local udp_out="\"large-send-buffer\": $large_buf, \"large-recv-buffer\": $large_buf"
  local kcp_opt="\"kcp-nodelay\": true, \"kcp-interval-ms\": 10, \"kcp-resend\": 2, \"kcp-no-congestion-control\": true, \"kcp-send-window\": 8192, \"kcp-recv-window\": 8192, \"kcp-initial-cwnd\": 4096, \"kcp-rx-minrto-ms\": 20, \"kcp-ack-batch\": 1, \"kcp-send-buffer-limit\": 0, \"send-mtu\": $UDP_CARRIER_MTU"
  local gns_opt="\"send-mtu\": $UDP_CARRIER_MTU, \"send-rate\": ${GNS_RATE:-104857600}, \"nagle-time-us\": 0, \"send-buffer-limit\": 9437184, \"receive-buffer-limit\": 33554432, \"carrier-queue-limit\": 8192"
  local enet_opt="\"send-mtu\": $UDP_CARRIER_MTU, \"incoming-bandwidth\": 0, \"outgoing-bandwidth\": 0, \"send-buffer-limit\": 33554432, \"receive-buffer-limit\": 33554432, \"carrier-queue-limit\": 8192"
  local quic_opt="\"sni\": \"$quic_sni_esc\", \"verify\": false, \"protocol\": \"h3\", \"max-packet-size\": $QUIC_CARRIER_MTU, \"receive-window-bytes\": 16777216, \"max-buffered-bytes\": 67108864, \"max-buffered-buffers\": 8192, \"idle-timeout-ms\": 90000"

  local rtmp_host=$peer
  [[ $peer == *:* ]] && rtmp_host="[$peer]"

  case "$tr" in
    keepalive)
      cat <<EOF
    { "name": "peer_tx", "type": "KeepAliveClient",
      "settings": { "ping-interval": 20000, "sensitive-mode": true, "tolerance-ms": 90000 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    fisher)
      cat <<EOF
    { "name": "peer_tx", "type": "ConnectionFisherClient",
      "settings": { "simultaneous-tries-perline": ${FISHER_TRIES:-3} }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    kcp)
      cat <<EOF
    { "name": "peer_tx", "type": "KcpClient",
      "settings": { "fec": false, $kcp_opt }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    kcp-fec)
      cat <<EOF
    { "name": "peer_tx", "type": "KcpClient",
      "settings": { "fec": true, "fec-data-shards": ${FEC_DATA:-10}, "fec-parity-shards": ${FEC_PARITY:-3}, $kcp_opt }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    kcp-obfs)
      cat <<EOF
    { "name": "peer_tx", "type": "KcpClient",
      "settings": { "fec": false, $kcp_opt }, "next": "obf_c" },
    { "name": "obf_c", "type": "ObfuscatorClient",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    kcp-tls)
      cat <<EOF
    { "name": "peer_tx", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": false, "x25519mlkem768": false, "alpns": ["h2", "http/1.1"] }, "next": "kcp_c" },
    { "name": "kcp_c", "type": "KcpClient",
      "settings": { "fec": false, $kcp_opt }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    gns)
      cat <<EOF
    { "name": "peer_tx", "type": "GnsClient",
      "settings": { $gns_opt }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    gns-obfs)
      cat <<EOF
    { "name": "peer_tx", "type": "GnsClient",
      "settings": { $gns_opt }, "next": "obf_c" },
    { "name": "obf_c", "type": "ObfuscatorClient",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t, $udp_out } }
EOF
      ;;
    enet)
      cat <<EOF
    { "name": "peer_tx", "type": "EnetClient",
      "settings": { $enet_opt }, "next": "peer_sock" },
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
      "settings": { "connections": $sc, "receive-window-bytes": 16777216, "max-buffered-bytes": 67108864 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    stripe-tls)
      cat <<EOF
    { "name": "peer_tx", "type": "ConnectionStripeClient",
      "settings": { "connections": $sc, "receive-window-bytes": 16777216, "max-buffered-bytes": 67108864 }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": false, "x25519mlkem768": false, "alpns": ["h2", "http/1.1"] }, "next": "peer_sock" },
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
      "settings": { "fec": false, $kcp_opt }, "next": "peer_sock_dn" },
    { "name": "peer_sock_dn", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $udn, $udp_out } }
EOF
      ;;
    halfduplex-quic)
      cat <<EOF
    { "name": "peer_tx", "type": "HalfDuplexClient",
      "settings": { "upload": "tls_c_up", "download": "quic_c_dn" } },
    { "name": "tls_c_up", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": false, "x25519mlkem768": false, "alpns": ["http/1.1"] }, "next": "peer_sock_up" },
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
      "settings": { "sni": "$quic_sni_esc", "verify": false, "x25519mlkem768": false, "alpns": ["h2", "http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    tls-frag)
      cat <<EOF
    { "name": "peer_tx", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": false, "x25519mlkem768": false, "alpns": ["h2", "http/1.1"], "fragment": { "mode": "counter", "count": 1, "tls-hello-fragment": true, "tls-hello-timeout-ms": 1000, "cuts": [[16, 1, 10], [48, 1, 10]] } }, "next": "peer_sock" },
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
      "settings": { "sni": "$ws_esc", "verify": false, "x25519mlkem768": false, "alpns": ["http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    http2)
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "https", "port": 443, "method": "POST", "http-version": 2, "http2-data-limit": 67108864, "http2-stream-window": 67108864, "http2-connection-window": 134217728 }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$ws_esc", "verify": false, "x25519mlkem768": false, "alpns": ["h2"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    http-split)
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "https", "port": 443, "http-version": 1, "http1-mode": "split", "split": { "upload-method": "POST", "download-method": "GET", "id-placement": "query", "id-name": "sid", "direction-placement": "query", "direction-name": "part" } }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$ws_esc", "verify": false, "x25519mlkem768": false, "alpns": ["http/1.1"] }, "next": "peer_sock" },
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
      "settings": { "sni": "$quic_sni_esc", "verify": false, "x25519mlkem768": false, "alpns": ["http/1.1"] }, "next": "peer_sock" },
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

# --- Consolidated / Smart TCP configs (Reverse & Direct, Zero Mux) ----
cfg_rev_server_tcp_smart() { # tag tunnel_port peer_ip transport use_header udn ports...
  local tag=$1 t=$2 peer=$3 tr=$4 use_hdr=$5 udn=$6; shift 6
  local port_expr wl="" user_next="bridge2"
  port_expr=$(json_port_expr "$@")
  wl=$(whitelist_json "$peer" "${TUNNEL_LISTEN_ADDR:-$LISTEN_ADDR}")

  local hdr_node=""
  if (( use_hdr )); then
    user_next="hdr_c"
    hdr_node="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"bridge2\" },"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(responder_carrier_nodes "$t" "$udn" "$wl" "$tr" "reverse_server")

  cat <<EOF
{
  "name": "iran_reverse_tcp_$tag",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true, "large-send-buffer": false, "large-recv-buffer": false }, "next": "$user_next" },
${hdr_node}    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" } },
    { "name": "reverse_server", "type": "ReverseServer", "settings": { "activation-min-size": 4, "activation-max-size": 16 }, "next": "bridge1" },
${carrier_nodes}
  ]
}
EOF
}

cfg_rev_client_tcp_smart() { # tag tunnel_port iran_ip transport use_header single_port udn
  local tag=$1 t=$2 iran=$3 tr=$4 use_hdr=$5 single_p=$6 udn=$7
  local out_port bridge1_next="core_out" hdr_node="" min_u
  min_u=$(compute_pool_spares "$tr" 0 0)

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"core_out\" },"$'\n'
  else
    out_port="$single_p"
  fi

  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$iran" "$t" "$udn" "$tr")

  cat <<EOF
{
  "name": "kharej_reverse_tcp_$tag",
  "nodes": [
    { "name": "core_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port, "large-send-buffer": false, "large-recv-buffer": false } },
${hdr_node}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $min_u, "unused-timeout-ms": 60000 }, "next": "peer_tx" },
${carrier_nodes}
  ]
}
EOF
}

cfg_dir_server_tcp_smart() { # tag tunnel_port kharej_ip transport use_header udn ports...
  local tag=$1 t=$2 kh=$3 tr=$4 use_hdr=$5 udn=$6; shift 6
  local port_expr user_next mid_nodes="" engine_node="peer_tx" pre_u pre_to=60000
  port_expr=$(json_port_expr "$@")

  if transport_uses_preconnect_client "$tr"; then
    engine_node="pre_c"
    pre_u=$(compute_pool_spares "$tr" 0 1)
    case "$tr" in
      halfduplex|halfduplex-quic|http-split) pre_to=45000 ;;
    esac
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": $pre_u, \"unused-timeout-ms\": $pre_to }, \"next\": \"peer_tx\" },"$'\n'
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
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true, "large-send-buffer": false, "large-recv-buffer": false }, "next": "$user_next" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_client_tcp_smart() { # tag tunnel_port iran_ip_opt transport use_header single_port udn
  local tag=$1 t=$2 peer=$3 tr=$4 use_hdr=$5 single_p=$6 udn=$7
  local wl="" out_port="\"dest_context->port\"" after_engine="core_out" mid_nodes="" target="core_out"
  wl=$(whitelist_json "$peer" "${TUNNEL_LISTEN_ADDR:-$LISTEN_ADDR}")
  (( use_hdr )) || out_port="$single_p"

  if (( use_hdr )); then
    after_engine="hdr_s"
    mid_nodes="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"core_out\" },"$'\n'
  fi

  if transport_uses_preconnect_server "$tr"; then
    target="pre_s"
    mid_nodes+="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 90000 }, \"next\": \"$after_engine\" },"$'\n'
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
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port, "large-send-buffer": false, "large-recv-buffer": false } },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

# --- Tunneled UDP (UdpOverTcp over selected carrier - Reverse & Direct) -
cfg_rev_server_udp_smart() { # tag tunnel_port peer_ip transport use_header udn ports...
  local tag=$1 t=$2 peer=$3 tr=$4 use_hdr=$5 udn=$6; shift 6
  local port_expr wl="" u2t_next="bridge2" hdr_node=""
  local large_buf; large_buf=$(sock_large_buf_val)
  port_expr=$(json_port_expr "$@")
  wl=$(whitelist_json "$peer" "${TUNNEL_LISTEN_ADDR:-$LISTEN_ADDR}")

  if (( use_hdr )); then
    u2t_next="hdr_c"
    hdr_node="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"bridge2\" },"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(responder_carrier_nodes "$t" "$udn" "$wl" "$tr" "reverse_server")

  cat <<EOF
{
  "name": "iran_reverse_udp_$tag",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf }, "next": "udp_over_tcp" },
    { "name": "udp_over_tcp", "type": "UdpOverTcpClient", "settings": {}, "next": "$u2t_next" },
${hdr_node}    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" } },
    { "name": "reverse_server", "type": "ReverseServer", "settings": { "activation-min-size": 4, "activation-max-size": 16 }, "next": "bridge1" },
${carrier_nodes}
  ]
}
EOF
}

cfg_rev_client_udp_smart() { # tag tunnel_port iran_ip transport use_header single_port udn
  local tag=$1 t=$2 iran=$3 tr=$4 use_hdr=$5 single_p=$6 udn=$7
  local out_port="$single_p" bridge1_next="udp_over_tcp" hdr_node="" min_udp
  local large_buf; large_buf=$(sock_large_buf_val)
  min_udp=$(compute_pool_spares "$tr" 1 0)

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"udp_over_tcp\" },"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$iran" "$t" "$udn" "$tr")

  cat <<EOF
{
  "name": "kharej_reverse_udp_$tag",
  "nodes": [
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf } },
    { "name": "udp_over_tcp", "type": "UdpOverTcpServer", "settings": {}, "next": "core_out_udp" },
${hdr_node}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $min_udp, "unused-timeout-ms": 60000 }, "next": "peer_tx" },
${carrier_nodes}
  ]
}
EOF
}

cfg_dir_server_udp_smart() { # tag tunnel_port kharej_ip transport use_header udn ports...
  local tag=$1 t=$2 kh=$3 tr=$4 use_hdr=$5 udn=$6; shift 6
  local port_expr u2t_next mid_nodes="" engine_node="peer_tx" pre_udp pre_to=60000
  local large_buf; large_buf=$(sock_large_buf_val)
  port_expr=$(json_port_expr "$@")

  if transport_uses_preconnect_client "$tr"; then
    engine_node="pre_c"
    pre_udp=$(compute_pool_spares "$tr" 1 1)
    case "$tr" in
      halfduplex|halfduplex-quic|http-split) pre_to=45000 ;;
    esac
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": $pre_udp, \"unused-timeout-ms\": $pre_to }, \"next\": \"peer_tx\" },"$'\n'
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
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf }, "next": "udp_over_tcp" },
    { "name": "udp_over_tcp", "type": "UdpOverTcpClient", "settings": {}, "next": "$u2t_next" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_client_udp_smart() { # tag tunnel_port iran_ip_opt transport use_header single_port udn
  local tag=$1 t=$2 peer=$3 tr=$4 use_hdr=$5 single_p=$6 udn=$7
  local wl="" out_port="\"dest_context->port\"" after_engine="udp_over_tcp" mid_nodes="" target="udp_over_tcp"
  local large_buf; large_buf=$(sock_large_buf_val)
  wl=$(whitelist_json "$peer" "${TUNNEL_LISTEN_ADDR:-$LISTEN_ADDR}")
  (( use_hdr )) || out_port="$single_p"

  if (( use_hdr )); then
    after_engine="hdr_s"
    mid_nodes="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"udp_over_tcp\" },"$'\n'
  fi

  if transport_uses_preconnect_server "$tr"; then
    target="pre_s"
    mid_nodes+="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 90000 }, \"next\": \"$after_engine\" },"$'\n'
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
      "settings": { "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf } },
    { "name": "udp_over_tcp", "type": "UdpOverTcpServer", "settings": {}, "next": "core_out_udp" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

# --- Direct Raw UDP (native per-port UDP for raw mode) ----------------
cfg_dir_server_udp() {
  local p=$1 t=$2 kh=$3
  local large_buf; large_buf=$(sock_large_buf_val)
  cat <<EOF
{
  "name": "iran_direct_udp_$p",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $p, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf }, "next": "kharej_out_udp" },
    { "name": "kharej_out_udp", "type": "UdpConnector",
      "settings": { "address": "$kh", "port": $t, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf } }
  ]
}
EOF
}

cfg_dir_client_udp() {
  local p=$1 t=$2 peer=$3 wl=""
  local large_buf; large_buf=$(sock_large_buf_val)
  local listen_bind=${TUNNEL_LISTEN_ADDR:-$LISTEN_ADDR}
  wl=$(whitelist_json "$peer" "$listen_bind")
  cat <<EOF
{
  "name": "kharej_direct_udp_$p",
  "nodes": [
    { "name": "iran_in_udp", "type": "UdpListener",
      "settings": { "address": "$listen_bind", "port": $t, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf$wl }, "next": "core_out_udp" },
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $p, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf } }
  ]
}
EOF
}

# generate_configs ROLE MODE UDP BASE PEER_IP [TRANSPORT] (uses global PORTS)
generate_configs() {
  local role=$1 mode=$2 udp=$3 base=$4 peer=$5 transport=${6:-${TRANSPORT:-tcp}}

  if ipv6_supported; then
    LISTEN_ADDR="::"
    IPV6=1
  else
    LISTEN_ADDR="0.0.0.0"
    IPV6=0
    warn "IPv6 is not available on this kernel; public listeners stay IPv4-only (0.0.0.0)."
  fi

  local peer_tunnel=$peer
  if [[ ${LINK_MODE:-default} == gre ]]; then
    if [[ $role == server ]]; then
      TUNNEL_LISTEN_ADDR=${GRE_SERVER_IP:-10.10.10.1}
      peer_tunnel=${GRE_CLIENT_IP:-10.10.10.2}
    else
      TUNNEL_LISTEN_ADDR=${GRE_CLIENT_IP:-10.10.10.2}
      peer_tunnel=${GRE_SERVER_IP:-10.10.10.1}
    fi
    CORE_MTU=${GRE_MTU:-1436}
  else
    TUNNEL_LISTEN_ADDR=$LISTEN_ADDR
    CORE_MTU=1500
  fi
  rm -f "$WW_DIR"/config_*.json

  local files=() i=0 p t utp f
  if [[ $transport != raw ]]; then
    local use_hdr=0 single_p=0
    (( ${#PORTS[@]} > 1 )) && use_hdr=1 || single_p=${PORTS[0]}
    f="config_tcp_tunnel.json"
    case "$role-$mode" in
      server-reverse) cfg_rev_server_tcp_smart "tunnel" "$base" "$peer_tunnel" "$transport" "$use_hdr" "$((base + 450))" "${PORTS[@]}" ;;
      client-reverse) cfg_rev_client_tcp_smart "tunnel" "$base" "$peer_tunnel" "$transport" "$use_hdr" "$single_p" "$((base + 450))" ;;
      server-direct)  cfg_dir_server_tcp_smart "tunnel" "$base" "$peer_tunnel" "$transport" "$use_hdr" "$((base + 450))" "${PORTS[@]}" ;;
      client-direct)  cfg_dir_client_tcp_smart "tunnel" "$base" "$peer_tunnel" "$transport" "$use_hdr" "$single_p" "$((base + 450))" ;;
    esac > "$WW_DIR/$f"
    files+=("$f")

    if [[ $udp == 1 ]]; then
      f="config_udp_tunnel.json"
      case "$role-$mode" in
        server-reverse) cfg_rev_server_udp_smart "tunnel" "$((base + 500))" "$peer_tunnel" "$transport" "$use_hdr" "$((base + 950))" "${PORTS[@]}" ;;
        client-reverse) cfg_rev_client_udp_smart "tunnel" "$((base + 500))" "$peer_tunnel" "$transport" "$use_hdr" "$single_p" "$((base + 950))" ;;
        server-direct)  cfg_dir_server_udp_smart "tunnel" "$((base + 500))" "$peer_tunnel" "$transport" "$use_hdr" "$((base + 950))" "${PORTS[@]}" ;;
        client-direct)  cfg_dir_client_udp_smart "tunnel" "$((base + 500))" "$peer_tunnel" "$transport" "$use_hdr" "$single_p" "$((base + 950))" ;;
      esac > "$WW_DIR/$f"
      files+=("$f")
    fi
  else
    for p in "${PORTS[@]}"; do
      i=$((i + 1))
      t=$((base + i))
      f="config_tcp_$p.json"
      case "$role-$mode" in
        server-reverse) cfg_rev_server_tcp_smart "$p" "$t" "$peer_tunnel" "raw" 0 0 "$p" ;;
        client-reverse) cfg_rev_client_tcp_smart "$p" "$t" "$peer_tunnel" "raw" 0 "$p" 0 ;;
        server-direct)  cfg_dir_server_tcp_smart "$p" "$t" "$peer_tunnel" "raw" 0 0 "$p" ;;
        client-direct)  cfg_dir_client_tcp_smart "$p" "$t" "$peer_tunnel" "raw" 0 "$p" 0 ;;
      esac > "$WW_DIR/$f"
      files+=("$f")

      if [[ $udp == 1 ]]; then
        f="config_udp_$p.json"
        if [[ $mode == direct ]]; then
          case "$role" in
            server) cfg_dir_server_udp "$p" "$t" "$peer_tunnel" ;;
            client) cfg_dir_client_udp "$p" "$t" "$peer_tunnel" ;;
          esac > "$WW_DIR/$f"
        else
          utp=$((base + 500 + i))
          case "$role" in
            server) cfg_rev_server_udp_smart "$p" "$utp" "$peer_tunnel" "raw" 0 0 "$p" ;;
            client) cfg_rev_client_udp_smart "$p" "$utp" "$peer_tunnel" "raw" 0 "$p" 0 ;;
          esac > "$WW_DIR/$f"
        fi
        files+=("$f")
      fi
    done
  fi

  write_core_json --transport "$transport" "${files[@]}"
}

# ---------------------------------------------------------------------
#  GRE underlay (10.10.10.1 <-> 10.10.10.2) + systemd + firewall + sysctl
# ---------------------------------------------------------------------
gre_vip_for_role() {
  [[ ${1:-$ROLE} == server ]] && echo "${GRE_SERVER_IP:-10.10.10.1}" || echo "${GRE_CLIENT_IP:-10.10.10.2}"
}

gre_remote_vip_for_role() {
  [[ ${1:-$ROLE} == server ]] && echo "${GRE_CLIENT_IP:-10.10.10.2}" || echo "${GRE_SERVER_IP:-10.10.10.1}"
}

detect_gre_local_ip() {
  local remote=$1 ip_found="" dev=""
  command -v ip >/dev/null 2>&1 || return 0
  if [[ $remote == *:* ]]; then
    ip_found=$(ip -6 -o route get "$remote" 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p' | head -n1)
    if [[ -z $ip_found ]]; then
      dev=$(ip -6 -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
      [[ -n $dev ]] && ip_found=$(ip -6 -o addr show dev "$dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
    fi
  else
    ip_found=$(ip -4 -o route get "$remote" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1)
    if [[ -z $ip_found ]]; then
      # Fallback matching vatanhost Hetzner/cloud primary interface detection
      ip_found=$(ip -4 route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -n1)
    fi
    if [[ -z $ip_found ]]; then
      dev=$(ip -4 -o route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
      [[ -n $dev ]] && ip_found=$(ip -4 -o addr show dev "$dev" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
    fi
  fi
  printf '%s' "$ip_found"
}

remove_gre_tunnel() {
  local iface=${GRE_IFACE:-ww-gre0}
  systemctl stop "$GRE_SERVICE_NAME" 2>/dev/null || true
  systemctl disable "$GRE_SERVICE_NAME" >/dev/null 2>&1 || true
  [[ -x $WW_DIR/gre-down.sh ]] && "$WW_DIR/gre-down.sh" >/dev/null 2>&1 || true
  if command -v ip >/dev/null 2>&1; then
    ip link set dev "$iface" down 2>/dev/null || true
    ip tunnel del "$iface" 2>/dev/null || true
    ip -6 tunnel del "$iface" 2>/dev/null || true
  fi
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow in on "$iface" >/dev/null 2>&1 || true
    ufw delete allow out on "$iface" >/dev/null 2>&1 || true
  fi
  if command -v firewall-cmd >/dev/null 2>&1 && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
    firewall-cmd --permanent --remove-protocol=gre >/dev/null 2>&1 || true
    firewall-cmd --permanent --zone=trusted --remove-interface="$iface" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
  rm -f "$GRE_SERVICE_FILE" "$WW_DIR/gre-up.sh" "$WW_DIR/gre-down.sh" "$WW_DIR/gre.conf" /etc/modules-load.d/waterwall-gre.conf /etc/sysctl.d/99-waterwall-gre.conf
  systemctl daemon-reload >/dev/null 2>&1 || true
}

gre_link_counters() { # iface -> prints "rx_pkts tx_pkts"
  local iface=${1:-${GRE_IFACE:-ww-gre0}}
  if ! command -v ip >/dev/null 2>&1; then
    echo "0 0"
    return
  fi
  ip -s link show dev "$iface" 2>/dev/null | awk '
    /RX:/ { rx_next=1; next }
    rx_next { rx=$2+0; rx_next=0; next }
    /TX:/ { tx_next=1; next }
    tx_next { tx=$2+0; tx_next=0; next }
    END { printf "%d %d\n", rx+0, tx+0 }
  '
}

gre_print_diag() { # role
  local role=${1:-$ROLE}
  local iface=${GRE_IFACE:-ww-gre0}
  local lvip rvip udev rx=0 tx=0
  lvip=$(gre_vip_for_role "$role")
  rvip=$(gre_remote_vip_for_role "$role")
  if ! ip link show dev "$iface" >/dev/null 2>&1; then
    warn "GRE interface '$iface' is missing -> journalctl -u $GRE_SERVICE_NAME -n 20 --no-pager"
    return
  fi
  read -r rx tx <<< "$(gre_link_counters "$iface")"
  if command -v ping >/dev/null 2>&1 && ping -c 2 -W 1 -I "$iface" "$rvip" >/dev/null 2>&1; then
    ok "GRE link verified: $lvip <-> $rvip is reachable (RX=$rx TX=$tx pkts)"
    return
  fi
  udev=""
  if [[ -n ${PEER:-} ]]; then
    udev=$(ip -o route get "$PEER" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  fi
  warn "GRE peer $rvip is NOT answering ping yet (interface $iface: RX=$rx TX=$tx pkts)."
  if (( rx == 0 )); then
    info "Cause hint (RX=0): either the other server is not set up yet, OR ISP / datacenter / cloud firewall / NAT is blocking IP Protocol 47 (GRE)."
    [[ -n $udev ]] && info "Quick test: tcpdump -ni $udev proto 47  (run ping $rvip on the other server; 0 inbound packets = blocked upstream)."
  else
    info "Cause hint (RX=$rx > 0): GRE packets are arriving, check rp_filter/firewall/VIP mismatch or logs: journalctl -u $GRE_SERVICE_NAME -u $SERVICE_NAME -n 30 --no-pager"
  fi
}

setup_gre_tunnel() { # role
  local role=${1:-$ROLE}
  local iface=${GRE_IFACE:-ww-gre0}
  local local_u=${GRE_LOCAL_IP:-}
  local remote_u=${PEER:-}
  local vip; vip=$(gre_vip_for_role "$role")
  local gmtu=${GRE_MTU:-1436}
  local had_active=0
  systemctl is-active --quiet "$GRE_SERVICE_NAME" 2>/dev/null && had_active=1

  [[ -n $remote_u ]] || { err "GRE mode requires Peer server IP."; return 1; }
  if [[ -z $local_u ]]; then
    local_u=$(detect_gre_local_ip "$remote_u")
    GRE_LOCAL_IP=$local_u
  fi
  [[ -n $local_u ]] || { err "Could not detect local underlay IP for GRE."; return 1; }

  if command -v ip >/dev/null 2>&1; then
    if ! ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$local_u"; then
      warn "Local GRE IP '$local_u' is not assigned to any interface on this server. If behind 1:1 NAT (e.g. Hetzner/Cloud), use the primary NIC IP."
    fi
  fi

  local gre_mode="gre" ipt_bin="iptables" ufw_in_chain="ufw-before-input" ufw_out_chain="ufw-before-output"
  local mods_file="/etc/modules-load.d/waterwall-gre.conf"
  local -a load_mods=()
  if [[ $remote_u == *:* ]]; then
    [[ $local_u == *:* ]] || { err "GRE local ($local_u) and remote ($remote_u) must match IPv6 family."; return 1; }
    gre_mode="ip6gre"
    ipt_bin="ip6tables"
    ufw_in_chain="ufw6-before-input"
    ufw_out_chain="ufw6-before-output"
    modprobe ip6_gre >/dev/null 2>&1 || true
    modinfo ip6_gre >/dev/null 2>&1 && load_mods+=("ip6_gre")
    if [[ ${GRE_MTU:-1436} == 1436 || ${GRE_MTU:-1436} == 1420 ]]; then
      gmtu=1400
      GRE_MTU=1400
    fi
  else
    [[ $local_u != *:* ]] || { err "GRE local ($local_u) and remote ($remote_u) must match IPv4 family."; return 1; }
    modprobe gre >/dev/null 2>&1 || true
    modprobe ip_gre >/dev/null 2>&1 || true
    modinfo gre >/dev/null 2>&1 && load_mods+=("gre")
    modinfo ip_gre >/dev/null 2>&1 && load_mods+=("ip_gre")
  fi
  modprobe nf_conntrack_proto_gre >/dev/null 2>&1 || true
  if (( ${#load_mods[@]} > 0 )); then
    printf '%s\n' "${load_mods[@]}" > "$mods_file"
  else
    rm -f "$mods_file"
  fi

  mkdir -p "$WW_DIR"
  # Persist GRE endpoints just like vatanhost gre.conf (read by gre-up.sh on boot).
  cat > "$WW_DIR/gre.conf" <<EOF
ROLE=$(printf '%q' "$role")
IFACE=$(printf '%q' "$iface")
MODE=$(printf '%q' "$gre_mode")
LOCAL_IP=$(printf '%q' "$local_u")
REMOTE_IP=$(printf '%q' "$remote_u")
DETECTED_LOCAL_IP=$(printf '%q' "$local_u")
VIP_CIDR=$(printf '%q' "${vip}/30")
GRE_MTU=$(printf '%q' "$gmtu")
IPT_BIN=$(printf '%q' "$ipt_bin")
UFW_IN=$(printf '%q' "$ufw_in_chain")
UFW_OUT=$(printf '%q' "$ufw_out_chain")
EOF
  chmod 600 "$WW_DIR/gre.conf"

  cat > "$WW_DIR/gre-up.sh" <<EOF
#!/usr/bin/env bash
set -u
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
GRE_CONF_FILE="$WW_DIR/gre.conf"
[[ -f "\$GRE_CONF_FILE" ]] || exit 0
# shellcheck disable=SC1090
source "\$GRE_CONF_FILE"
FW_ONLY=0
[[ "\${1:-}" == "--fw-only" ]] && FW_ONLY=1

apply_gre_firewall() {
  modprobe nf_conntrack_proto_gre >/dev/null 2>&1 || true

  # vatanhost GRE firewall & MSS clamping (no -s peer restriction so NAT/multi-IP peers pass)
  if command -v iptables >/dev/null 2>&1; then
    iptables -C INPUT -p gre -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p gre -j ACCEPT 2>/dev/null || true
    iptables -C OUTPUT -p gre -j ACCEPT 2>/dev/null || iptables -I OUTPUT 1 -p gre -j ACCEPT 2>/dev/null || true
    iptables -C INPUT -i "\$IFACE" -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i "\$IFACE" -j ACCEPT 2>/dev/null || true
    iptables -C OUTPUT -o "\$IFACE" -j ACCEPT 2>/dev/null || iptables -I OUTPUT 1 -o "\$IFACE" -j ACCEPT 2>/dev/null || true

    if iptables -L ufw-before-input -n >/dev/null 2>&1; then
      iptables -C ufw-before-input -p gre -j ACCEPT 2>/dev/null || iptables -I ufw-before-input 1 -p gre -j ACCEPT 2>/dev/null || true
      iptables -C ufw-before-input -i "\$IFACE" -j ACCEPT 2>/dev/null || iptables -I ufw-before-input 1 -i "\$IFACE" -j ACCEPT 2>/dev/null || true
    fi
    if iptables -L ufw-before-output -n >/dev/null 2>&1; then
      iptables -C ufw-before-output -p gre -j ACCEPT 2>/dev/null || iptables -I ufw-before-output 1 -p gre -j ACCEPT 2>/dev/null || true
      iptables -C ufw-before-output -o "\$IFACE" -j ACCEPT 2>/dev/null || iptables -I ufw-before-output 1 -o "\$IFACE" -j ACCEPT 2>/dev/null || true
    fi

    # Clamp MSS on FORWARD (vatanhost) and POSTROUTING -o IFACE (local WaterWall sockets)
    iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \\
      || iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
    iptables -t mangle -C POSTROUTING -o "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \\
      || iptables -t mangle -I POSTROUTING 1 -o "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
  fi

  # Outer ip6gre (IPv6 Next Header 47) rules
  if [[ \$MODE == ip6gre ]] && command -v "\$IPT_BIN" >/dev/null 2>&1; then
    "\$IPT_BIN" -C INPUT -p 47 -j ACCEPT 2>/dev/null || "\$IPT_BIN" -I INPUT 1 -p 47 -j ACCEPT 2>/dev/null || true
    "\$IPT_BIN" -C OUTPUT -p 47 -j ACCEPT 2>/dev/null || "\$IPT_BIN" -I OUTPUT 1 -p 47 -j ACCEPT 2>/dev/null || true
    if "\$IPT_BIN" -L "\$UFW_IN" -n >/dev/null 2>&1; then
      "\$IPT_BIN" -C "\$UFW_IN" -p 47 -j ACCEPT 2>/dev/null || "\$IPT_BIN" -I "\$UFW_IN" 1 -p 47 -j ACCEPT 2>/dev/null || true
    fi
    if "\$IPT_BIN" -L "\$UFW_OUT" -n >/dev/null 2>&1; then
      "\$IPT_BIN" -C "\$UFW_OUT" -p 47 -j ACCEPT 2>/dev/null || "\$IPT_BIN" -I "\$UFW_OUT" 1 -p 47 -j ACCEPT 2>/dev/null || true
    fi
  fi

  # Pure nftables (inet filter) fallback for Debian 12+/Ubuntu 24.04 servers without ufw/firewalld
  if command -v nft >/dev/null 2>&1; then
    local nft_tag="ww-gre-\${IFACE}" nft_proto
    if [[ \$MODE == ip6gre ]]; then
      nft_proto="meta l4proto gre"
    else
      nft_proto="ip protocol gre"
    fi
    if nft list chain inet filter input >/dev/null 2>&1; then
      nft list chain inet filter input 2>/dev/null | grep -Fq "\${nft_tag}-in-p47" \\
        || nft insert rule inet filter input \$nft_proto accept comment "\${nft_tag}-in-p47" >/dev/null 2>&1 || true
      nft list chain inet filter input 2>/dev/null | grep -Fq "\${nft_tag}-in-if" \\
        || nft insert rule inet filter input iifname "\$IFACE" accept comment "\${nft_tag}-in-if" >/dev/null 2>&1 || true
    fi
    if nft list chain inet filter output >/dev/null 2>&1; then
      nft list chain inet filter output 2>/dev/null | grep -Fq "\${nft_tag}-out-p47" \\
        || nft insert rule inet filter output \$nft_proto accept comment "\${nft_tag}-out-p47" >/dev/null 2>&1 || true
      nft list chain inet filter output 2>/dev/null | grep -Fq "\${nft_tag}-out-if" \\
        || nft insert rule inet filter output oifname "\$IFACE" accept comment "\${nft_tag}-out-if" >/dev/null 2>&1 || true
    fi
  fi
}

if (( FW_ONLY )); then
  apply_gre_firewall
  exit 0
fi

# Exact vatanhost GRE kernel setup (adapted for 10.10.10.1/30 <-> 10.10.10.2/30 WaterWall IPs)
if [[ \$MODE == ip6gre ]]; then
  modprobe ip6_gre 2>/dev/null || true
else
  modprobe gre 2>/dev/null || true
  modprobe ip_gre 2>/dev/null || true
fi

for _ in 1 2 3 4 5 6 7 8 9 10; do
  ip route get "\$REMOTE_IP" >/dev/null 2>&1 && break
  sleep 1
done

ip link set "\$IFACE" down 2>/dev/null || true
ip tunnel del "\$IFACE" 2>/dev/null || true
ip -6 tunnel del "\$IFACE" 2>/dev/null || true

sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
sysctl -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
sysctl -w net.ipv4.conf.default.rp_filter=0 >/dev/null 2>&1 || true

apply_gre_firewall

LOCAL_BIND="\${DETECTED_LOCAL_IP:-\$LOCAL_IP}"
if [[ \$MODE == ip6gre ]]; then
  CONFLICT=\$(ip -6 tunnel show 2>/dev/null | grep -F "remote \$REMOTE_IP" | grep -F "local \$LOCAL_BIND" | head -n1 || true)
  if ! ip -6 tunnel add "\$IFACE" mode ip6gre local "\$LOCAL_BIND" remote "\$REMOTE_IP" ttl 64; then
    [[ -n \$CONFLICT ]] && echo "Conflicting IPv6 tunnel already exists: \$CONFLICT" >&2
    exit 1
  fi
else
  CONFLICT=\$(ip tunnel show 2>/dev/null | grep -F "remote \$REMOTE_IP" | grep -F "local \$LOCAL_BIND" | head -n1 || true)
  if ! ip tunnel add "\$IFACE" mode gre local "\$LOCAL_BIND" remote "\$REMOTE_IP" ttl 64; then
    [[ -n \$CONFLICT ]] && echo "Conflicting IPv4 tunnel already exists: \$CONFLICT" >&2
    exit 1
  fi
fi

ip link set "\$IFACE" up || exit 1
ip addr add "\$VIP_CIDR" dev "\$IFACE" || exit 1
ip link set dev "\$IFACE" mtu "\$GRE_MTU" || exit 1
sysctl -w "net.ipv4.conf.\${IFACE}.rp_filter=0" >/dev/null 2>&1 || true
EOF
  chmod 700 "$WW_DIR/gre-up.sh"

  cat > "$WW_DIR/gre-down.sh" <<EOF
#!/usr/bin/env bash
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
IFACE="$iface"
REMOTE_IP="$remote_u"
IPT_BIN="$ipt_bin"
UFW_IN="$ufw_in_chain"
UFW_OUT="$ufw_out_chain"
if command -v iptables >/dev/null 2>&1; then
  iptables -t mangle -D FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
  iptables -t mangle -D POSTROUTING -o "\$IFACE" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
  iptables -D ufw-before-input -p gre -j ACCEPT 2>/dev/null || true
  iptables -D ufw-before-output -p gre -j ACCEPT 2>/dev/null || true
  iptables -D ufw-before-input -i "\$IFACE" -j ACCEPT 2>/dev/null || true
  iptables -D ufw-before-output -o "\$IFACE" -j ACCEPT 2>/dev/null || true
  iptables -D INPUT -p gre -j ACCEPT 2>/dev/null || true
  iptables -D OUTPUT -p gre -j ACCEPT 2>/dev/null || true
  iptables -D INPUT -i "\$IFACE" -j ACCEPT 2>/dev/null || true
  iptables -D OUTPUT -o "\$IFACE" -j ACCEPT 2>/dev/null || true
fi
if command -v "\$IPT_BIN" >/dev/null 2>&1; then
  "\$IPT_BIN" -D "\$UFW_IN" -p 47 -j ACCEPT 2>/dev/null || true
  "\$IPT_BIN" -D "\$UFW_OUT" -p 47 -j ACCEPT 2>/dev/null || true
  "\$IPT_BIN" -D INPUT -p 47 -j ACCEPT 2>/dev/null || true
  "\$IPT_BIN" -D OUTPUT -p 47 -j ACCEPT 2>/dev/null || true
  # Legacy cleanup from older versions
  "\$IPT_BIN" -D "\$UFW_IN" -p 47 -s "\$REMOTE_IP" -j ACCEPT 2>/dev/null || true
  "\$IPT_BIN" -D "\$UFW_OUT" -p 47 -d "\$REMOTE_IP" -j ACCEPT 2>/dev/null || true
  "\$IPT_BIN" -D INPUT -p 47 -s "\$REMOTE_IP" -j ACCEPT 2>/dev/null || true
  "\$IPT_BIN" -D OUTPUT -p 47 -d "\$REMOTE_IP" -j ACCEPT 2>/dev/null || true
fi
if command -v nft >/dev/null 2>&1; then
  local_tag="ww-gre-\${IFACE}"
  for ch in input output; do
    if nft list chain inet filter "\$ch" >/dev/null 2>&1; then
      while read -r h; do
        [[ -n \$h ]] && nft delete rule inet filter "\$ch" handle "\$h" >/dev/null 2>&1 || true
      done < <(nft -a list chain inet filter "\$ch" 2>/dev/null | awk -v tag="\$local_tag" 'index(\$0, tag) {for(i=1;i<=NF;i++) if(\$i=="handle"){print \$(i+1); break}}')
    fi
  done
fi
ip link set dev "\$IFACE" down 2>/dev/null || true
ip tunnel del "\$IFACE" 2>/dev/null || true
ip -6 tunnel del "\$IFACE" 2>/dev/null || true
exit 0
EOF
  chmod 700 "$WW_DIR/gre-down.sh"

  cat > /etc/sysctl.d/99-waterwall-gre.conf <<EOF
# ---- WaterWall GRE (vatanhost algorithm) ----
net.ipv4.ip_forward = 1
net.ipv4.ip_nonlocal_bind = 1
net.ipv4.conf.all.rp_filter = 0
net.ipv4.conf.default.rp_filter = 0
net.ipv4.conf.${iface}.rp_filter = 0
net.ipv4.conf.${iface}.send_redirects = 0
EOF
  sysctl -e -p /etc/sysctl.d/99-waterwall-gre.conf >/dev/null 2>&1 || true

  cat > "$GRE_SERVICE_FILE" <<EOF
[Unit]
Description=WaterWall GRE Virtual Link ($iface: $vip)
After=network-online.target ufw.service firewalld.service netfilter-persistent.service nftables.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$WW_DIR/gre-up.sh
ExecStop=$WW_DIR/gre-down.sh

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$GRE_SERVICE_NAME" >/dev/null 2>&1 || true
  if systemctl restart "$GRE_SERVICE_NAME"; then
    sysctl -w "net.ipv4.conf.all.rp_filter=0" "net.ipv4.conf.default.rp_filter=0" "net.ipv4.conf.${iface}.rp_filter=0" >/dev/null 2>&1 || true
    ok "GRE tunnel active: $iface ($vip/30 <-> $(gre_remote_vip_for_role "$role"), MTU $gmtu, ttl 64)"
  else
    err "Failed to start $GRE_SERVICE_NAME (check kernel ip_gre support, LXC/OpenVZ limits, conflicting tunnel, or local IP '$local_u')."
    journalctl -u "$GRE_SERVICE_NAME" -n 20 --no-pager >&2 2>/dev/null || true
    if (( ! had_active )); then
      systemctl disable "$GRE_SERVICE_NAME" >/dev/null 2>&1 || true
      rm -f "$GRE_SERVICE_FILE" "$WW_DIR/gre-up.sh" "$WW_DIR/gre-down.sh" "$WW_DIR/gre.conf" "$mods_file" /etc/sysctl.d/99-waterwall-gre.conf
      systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    return 1
  fi
}

create_service() {
  local extra_service="" unit_after="network-online.target" unit_req=""
  if [[ ${LINK_MODE:-default} == gre ]]; then
    unit_after="network-online.target ${GRE_SERVICE_NAME}.service"
    unit_req="Requires=${GRE_SERVICE_NAME}.service"
  elif [[ -f $GRE_SERVICE_FILE || -f $WW_DIR/gre-up.sh ]]; then
    remove_gre_tunnel
  fi
  if nice -n -10 true >/dev/null 2>&1; then
    extra_service=$'Nice=-10\nIOSchedulingClass=best-effort\nIOSchedulingPriority=0'
  fi
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=WaterWall Tunnel
After=$unit_after
Wants=network-online.target
${unit_req}

[Service]
Type=simple
WorkingDirectory=$WW_DIR
ExecStart=$WW_DIR/Waterwall --config:$WW_DIR/core.json
Restart=always
RestartSec=3
LimitNOFILE=1048576
TasksMax=infinity
${extra_service}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
  systemctl restart "$SERVICE_NAME"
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

open_firewall() { # proto port...
  local proto=$1; shift
  (( $# > 0 )) || return 0
  local r
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    while read -r r; do
      [[ -n $r ]] && ufw allow "$r/$proto" >/dev/null 2>&1 || true
    done < <(compress_port_ranges ":" "$@")
    info "ufw: opened $proto ports: $(format_ports_preview "$@")"
  elif command -v firewall-cmd >/dev/null 2>&1 && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
    while read -r r; do
      [[ -n $r ]] && firewall-cmd --permanent --add-port="$r/$proto" >/dev/null 2>&1 || true
    done < <(compress_port_ranges "-" "$@")
    firewall-cmd --reload >/dev/null 2>&1 || true
    info "firewalld: opened $proto ports: $(format_ports_preview "$@")"
  fi
}

close_firewall() { # proto port...
  local proto=$1; shift
  (( $# > 0 )) || return 0
  local r
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    while read -r r; do
      [[ -n $r ]] && ufw delete allow "$r/$proto" >/dev/null 2>&1 || true
    done < <(compress_port_ranges ":" "$@")
    info "ufw: closed removed $proto ports: $(format_ports_preview "$@")"
  elif command -v firewall-cmd >/dev/null 2>&1 && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
    while read -r r; do
      [[ -n $r ]] && firewall-cmd --permanent --remove-port="$r/$proto" >/dev/null 2>&1 || true
    done < <(compress_port_ranges "-" "$@")
    firewall-cmd --reload >/dev/null 2>&1 || true
    info "firewalld: closed removed $proto ports: $(format_ports_preview "$@")"
  fi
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

tune_sysctl() {
  if modprobe tcp_bbr 2>/dev/null || modinfo tcp_bbr >/dev/null 2>&1; then
    echo tcp_bbr > /etc/modules-load.d/waterwall-bbr.conf
  else
    rm -f /etc/modules-load.d/waterwall-bbr.conf
  fi
  cat > /etc/sysctl.d/99-waterwall.conf <<'EOF'
# ---- WaterWall speed & zero-loss tuning ----
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# High max buffers with safe per-socket defaults so Linux autotuning scales up to 64 MiB without OOM
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.optmem_max = 131072
net.ipv4.tcp_rmem = 4096 262144 67108864
net.ipv4.tcp_wmem = 4096 262144 67108864
net.ipv4.udp_rmem_min = 65536
net.ipv4.udp_wmem_min = 65536
net.core.netdev_max_backlog = 65536
net.core.netdev_budget = 600
# Let a socket bound to :: accept IPv4 clients too (dual-stack)
net.ipv6.bindv6only = 0
# Prevent PMTU blackhole stalls
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_base_mss = 1024
# Keep full cwnd after idle & avoid upload write stalls / bufferbloat
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 524288
net.ipv4.tcp_autocorking = 0
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_retries2 = 8
# High concurrency & fast keepalive/recycle
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 10240 65000
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 120
net.ipv4.tcp_keepalive_intvl = 15
net.ipv4.tcp_keepalive_probes = 4
fs.file-max = 2097152
EOF
  sysctl -e -p /etc/sysctl.d/99-waterwall.conf >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
  if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) == bbr ]]; then
    ok "Speed tuning applied (BBR + fq active)."
  else
    warn "Speed tuning applied, but BBR is not supported by this kernel."
  fi
}

ensure_quic_cert() {
  local role=$1 mode=$2 tr=$3 force_cert=${4:-0}
  if (( ! force_cert )); then
    transport_uses_cert "$tr" || return 0
    # Only responder runs TLS/QUIC Server (server-reverse or client-direct)
    [[ "$role-$mode" == "server-reverse" || "$role-$mode" == "client-direct" ]] || return 0
  fi
  local sni=${QUIC_SNI:-quic.waterwall.local}
  mkdir -p "$WW_DIR/certs"
  if [[ -s $WW_DIR/certs/quic.crt && -s $WW_DIR/certs/quic.key ]]; then
    local prev_sni=""
    prev_sni=$(cat "$WW_DIR/certs/.sni" 2>/dev/null || true)
    if [[ $prev_sni == "$sni" || ( -z $prev_sni && $force_cert == 1 ) ]]; then
      return 0
    fi
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    info "Installing openssl for self-signed TLS/QUIC certificate..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -y >/dev/null 2>&1 || true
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
  local role=$1 mode=$2 udp=$3
  compute_tunnel_ports "$BASE" "$udp" "$mode" "$TRANSPORT"
  if [[ $role == server ]]; then
    open_firewall tcp "${PORTS[@]}"
    [[ $udp == 1 ]] && open_firewall udp "${PORTS[@]}"
  fi
  if [[ ${LINK_MODE:-default} == gre ]]; then
    local iface=${GRE_IFACE:-ww-gre0}
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
      ufw allow in on "$iface" >/dev/null 2>&1 || true
      ufw allow out on "$iface" >/dev/null 2>&1 || true
      info "ufw: allowed GRE virtual interface $iface (carriers isolated inside 10.10.10.0/30)"
    elif command -v firewall-cmd >/dev/null 2>&1 && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
      firewall-cmd --permanent --add-protocol=gre >/dev/null 2>&1 || true
      firewall-cmd --permanent --zone=trusted --add-interface="$iface" >/dev/null 2>&1 || true
      firewall-cmd --reload >/dev/null 2>&1 || true
      info "firewalld: allowed GRE protocol 47 + trusted interface $iface"
    fi
    # Restore mangle TCPMSS & runtime proto-47 rules in case ufw/firewalld reloaded above.
    [[ -x $WW_DIR/gre-up.sh ]] && "$WW_DIR/gre-up.sh" --fw-only >/dev/null 2>&1 || true
    return 0
  fi
  if [[ $role == server ]]; then
    if [[ $mode == reverse ]]; then
      (( ${#TUNNEL_CARRIER_TCP[@]} > 0 )) && open_firewall tcp "${TUNNEL_CARRIER_TCP[@]}"
      (( ${#TUNNEL_CARRIER_UDP[@]} > 0 )) && open_firewall udp "${TUNNEL_CARRIER_UDP[@]}"
    fi
  else
    if [[ $mode == direct ]]; then
      (( ${#TUNNEL_CARRIER_TCP[@]} > 0 )) && open_firewall tcp "${TUNNEL_CARRIER_TCP[@]}"
      (( ${#TUNNEL_CARRIER_UDP[@]} > 0 )) && open_firewall udp "${TUNNEL_CARRIER_UDP[@]}"
    fi
  fi
}

# Re-apply tuning and regenerate configs of an existing tunnel
optimize_existing() {
  clear; echo -e "${BOLD}=== Optimize Existing Tunnel ===${NC}"
  if [[ ! -f $STATE_FILE ]]; then
    warn "No tunnel installed."
    return
  fi
  load_state
  local saved_ports=$PORTS
  parse_ports "$saved_ports" || { err "Saved ports are invalid."; return; }
  if [[ -n ${LEGACY_MUX_MIGRATED:-} ]]; then
    warn "Legacy Mux ($LEGACY_MUX_MIGRATED) removed to eliminate connection lag & upload bottleneck -> migrated to Fast 0-RTT 'tcp'."
  elif [[ -z ${TRANSPORT:-} ]]; then
    warn "Existing config uses legacy Raw mode."
    if ask_yn "Upgrade transport to Plain Fast 0-RTT TCP (much faster connections + kernel splice; run Optimize on BOTH servers)?" y; then
      TRANSPORT=tcp
    else
      TRANSPORT=raw
    fi
  fi
  if [[ ( $TRANSPORT == gns || $TRANSPORT == gns-obfs ) && ${GNS_RATE:-104857600} -lt 104857600 ]]; then
    if ask_yn "Current GNS send-rate ($GNS_RATE B/s) limits bandwidth. Set to uncapped max (104857600 B/s)?" y; then
      GNS_RATE=104857600
    fi
  fi
  tune_sysctl
  if [[ ${LINK_MODE:-default} == gre ]]; then
    setup_gre_tunnel "$ROLE" || return
  fi
  ensure_quic_cert "$ROLE" "$MODE" "$TRANSPORT" || return
  generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state "$ROLE"
  apply_firewall_rules "$ROLE" "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  sleep 2
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "Tunnel restarted with optimized settings (protocol: $(transport_label "$TRANSPORT"), link: ${LINK_MODE:-default})."
  else
    err "Service did not start -> journalctl -u $SERVICE_NAME -n 50"
  fi
  info "IPv6 dual-stack listening: $( [[ $IPV6 == 1 ]] && echo enabled || echo 'not available on this kernel')"
  info "Run this option on BOTH servers so transport modes match."
}

# Change tunnel protocol/transport without reinstalling (keeps Role/Mode/Ports/UDP/Base/Peer)
switch_protocol() {
  clear; echo -e "${BOLD}=== Change Tunnel Protocol / Transport (no reinstall) ===${NC}"
  if [[ ! -f $STATE_FILE ]]; then
    warn "No tunnel installed. Run Install Server or Install Client first."
    return
  fi
  load_state
  local saved_ports=$PORTS
  parse_ports "$saved_ports" || { err "Saved ports are invalid."; return; }
  local old_tr=${TRANSPORT:-raw}
  echo -e " Role             : ${GREEN}$ROLE${NC} ($MODE | Link: ${LINK_MODE:-default})"
  echo -e " Current protocol : ${CYAN}$(transport_label "$old_tr")${NC}"
  echo -e " Forwarded ports  : $(format_ports_preview "${PORTS[@]}")"
  echo -e " Base port        : $BASE"
  echo -e " Peer IP          : ${PEER:-any}"

  choose_transport "$(transport_index "$old_tr")"
  configure_transport_params "$ROLE" "$MODE" "$TRANSPORT"

  if tunnel_port_overlaps_user_ports "$BASE" "$UDP" "$MODE" "$TRANSPORT"; then
    warn "New protocol ports conflict with your forwarded ports (${PORTS[*]}). Choose another base port."
    read_base_port "$BASE"
  fi

  if [[ ( $TRANSPORT == gns || $TRANSPORT == gns-obfs ) && ${GNS_RATE:-104857600} -lt 104857600 ]]; then
    if ask_yn "Current GNS send-rate ($GNS_RATE B/s) limits bandwidth. Set to uncapped max (104857600 B/s)?" y; then
      GNS_RATE=104857600
    fi
  fi
  tune_sysctl
  if [[ ${LINK_MODE:-default} == gre ]]; then
    setup_gre_tunnel "$ROLE" || return
  fi
  ensure_quic_cert "$ROLE" "$MODE" "$TRANSPORT" || return
  generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state "$ROLE"
  apply_firewall_rules "$ROLE" "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  sleep 2
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "Protocol switched: $old_tr -> $TRANSPORT ($(transport_label "$TRANSPORT"))."
  else
    err "Service did not start -> journalctl -u $SERVICE_NAME -n 50"
  fi
  case "$TRANSPORT" in
    encryption|encryption-aes|reality)
      info "Shared password: $PROTO_SECRET"
      [[ $TRANSPORT == reality ]] && info "Reality SNI: $REALITY_SNI"
      ;;
    obfs|kcp-obfs|gns-obfs)
      info "Obfuscator XOR key: $OBFS_KEY"
      ;;
    kcp-fec)
      info "KCP FEC shards: ${FEC_DATA:-10}/${FEC_PARITY:-3}"
      ;;
    ws|wss|http2|http-split)
      info "HTTP/WS Host/Path: $WS_HOST$WS_PATH"
      ;;
  esac
  warn "IMPORTANT: Run 'Change Tunnel Protocol' on the OTHER server with the exact same protocol & settings!"
}

# ---------------------------------------------------------------------
#  Protocol Benchmark Engine (Server <-> Client live speed + ping test)
# ---------------------------------------------------------------------
bench_all_protocols_list() {
  echo "tcp preconnect raw keepalive fisher kcp kcp-fec kcp-obfs kcp-tls gns gns-obfs enet quic stripe stripe-tls halfduplex halfduplex-quic bgp4 obfs encryption encryption-aes tls tls-frag ws wss http2 http-split rtmp rtmps reality"
}

bench_quick_protocols_list() {
  echo "tcp preconnect fisher kcp kcp-fec gns-obfs quic stripe-tls halfduplex-quic encryption-aes tls tls-frag wss http2 reality"
}

bench_tcp_protocols_list() {
  echo "tcp preconnect raw keepalive fisher stripe stripe-tls bgp4 obfs encryption encryption-aes tls tls-frag ws wss http2 http-split rtmp rtmps reality"
}

bench_udp_protocols_list() {
  echo "kcp kcp-fec kcp-obfs kcp-tls gns gns-obfs enet quic"
}

# Score favors throughput (55% download, 45% upload) divided by latency penalty (ping + 20ms)
bench_compute_score() { # ping_ms down_mbps up_mbps -> int score
  local ping=${1:-9999} down=${2:-0} up=${3:-0}
  awk -v p="$ping" -v d="$down" -v u="$up" 'BEGIN {
    if (p <= 0 || (d <= 0 && u <= 0)) { print 0; exit }
    thr = d * 0.55 + u * 0.45
    sc = int((thr * 1000.0) / (p + 20.0))
    if (sc < 1 && thr > 0) sc = 1
    print sc
  }'
}

# Reads stdin lines: proto|status|ping_ms|down_mbps|up_mbps|score|note
# Emits sorted lines: OK first descending by score, then ascending ping_ms; FAIL last
bench_rank_results() {
  awk -F'|' '
    {
      st = ($2 == "OK") ? 0 : 1
      sc = $6 + 0
      pn = $3 + 0
      printf "%d|%012d|%012d|%s\n", st, 999999999999 - sc, int(pn * 100), $0
    }
  ' | LC_ALL=C sort -t'|' -k1,1n -k2,2n -k3,3n | cut -d'|' -f4-
}

bench_write_responder_configs() { # bench_dir bench_base sink_port peer_ip protos_space_sep
  local bdir=$1 bbase=$2 sink_p=$3 peer=$4 protos_str=$5
  local orig_ww=$WW_DIR orig_secret=${PROTO_SECRET:-} orig_sni=${REALITY_SNI:-www.microsoft.com}
  local orig_qsni=${QUIC_SNI:-quic.waterwall.local} orig_sc=${STRIPE_CONNS:-6}
  local orig_obfs=${OBFS_KEY:-165} orig_ws=${WS_HOST:-www.cloudflare.com} orig_wsp=${WS_PATH:-/ws}
  local orig_fec_d=${FEC_DATA:-10} orig_fec_p=${FEC_PARITY:-3} orig_gns=${GNS_RATE:-104857600} orig_fisher=${FISHER_TRIES:-3}
  local orig_link=${LINK_MODE:-default} orig_tla=${TUNNEL_LISTEN_ADDR:-} orig_cmtu=${CORE_MTU:-}

  # Preserve real certificate path before switching WW_DIR to $bdir!
  local CERT_FILE="$orig_ww/certs/quic.crt"
  local KEY_FILE="$orig_ww/certs/quic.key"

  PROTO_SECRET="BenchSecret2026"
  REALITY_SNI="www.microsoft.com"
  QUIC_SNI="quic.waterwall.local"
  STRIPE_CONNS=6
  FISHER_TRIES=3
  FEC_DATA=10
  FEC_PARITY=3
  GNS_RATE=104857600
  OBFS_KEY=165
  WS_HOST="www.cloudflare.com"
  WS_PATH="/ws"
  WW_DIR="$bdir"
  mkdir -p "$bdir/log" "$bdir/libs"
  if [[ -d "$orig_ww/libs" ]]; then
    cp -r "$orig_ww/libs/." "$bdir/libs/" 2>/dev/null || true
  fi

  if ipv6_supported; then LISTEN_ADDR="::"; IPV6=1; else LISTEN_ADDR="0.0.0.0"; IPV6=0; fi
  # Benchmark Responder listens on wildcard so both direct peer IPs and GRE VIPs (10.10.10.1/2) connect cleanly.
  TUNNEL_LISTEN_ADDR=$LISTEN_ADDR
  if [[ ${orig_link} != gre ]]; then
    LINK_MODE=default
    CORE_MTU=1500
  else
    LINK_MODE=gre
    CORE_MTU=${GRE_MTU:-1436}
  fi
  local wl; wl=$(whitelist_json "$peer" "$TUNNEL_LISTEN_ADDR")
  local files=() k=0 tr tp udn target mid_nodes carrier_nodes

  for tr in $protos_str; do
    k=$(transport_index "$tr")
    tp=$((bbase + k * 10))
    udn=$((tp + 1))
    mid_nodes=""
    target="sink_out"
    if transport_uses_preconnect_server "$tr"; then
      target="pre_s"
      mid_nodes="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 90000 }, \"next\": \"sink_out\" },"$'\n'
    fi
    carrier_nodes=$(responder_carrier_nodes "$tp" "$udn" "$wl" "$tr" "$target")
    cat > "$bdir/bench_${tr}.json" <<EOF
{
  "name": "bench_srv_${tr}",
  "nodes": [
    { "name": "sink_out", "type": "TcpConnector",
      "settings": { "address": "127.0.0.1", "port": $sink_p, "nodelay": true, "large-send-buffer": false, "large-recv-buffer": false } },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
    files+=("bench_${tr}.json")
  done

  local bench_workers=2
  (( $(cpu_count) < 2 )) && bench_workers=1
  write_core_json --transport "halfduplex" --workers "$bench_workers" "${files[@]}"

  WW_DIR="$orig_ww"
  PROTO_SECRET="$orig_secret"
  REALITY_SNI="$orig_sni"
  QUIC_SNI="$orig_qsni"
  STRIPE_CONNS="$orig_sc"
  FISHER_TRIES="$orig_fisher"
  FEC_DATA="$orig_fec_d"
  FEC_PARITY="$orig_fec_p"
  GNS_RATE="$orig_gns"
  OBFS_KEY="$orig_obfs"
  WS_HOST="$orig_ws"
  WS_PATH="$orig_wsp"
  LINK_MODE="$orig_link"
  TUNNEL_LISTEN_ADDR="$orig_tla"
  CORE_MTU="$orig_cmtu"
}

bench_write_initiator_config() { # dir tr peer tp udn local_port
  local bdir=$1 tr=$2 peer=$3 tp=$4 udn=$5 lp=$6
  local orig_ww=$WW_DIR orig_secret=${PROTO_SECRET:-} orig_sni=${REALITY_SNI:-www.microsoft.com}
  local orig_qsni=${QUIC_SNI:-quic.waterwall.local} orig_sc=${STRIPE_CONNS:-6}
  local orig_obfs=${OBFS_KEY:-165} orig_ws=${WS_HOST:-www.cloudflare.com} orig_wsp=${WS_PATH:-/ws}
  local orig_fec_d=${FEC_DATA:-10} orig_fec_p=${FEC_PARITY:-3} orig_gns=${GNS_RATE:-104857600} orig_fisher=${FISHER_TRIES:-3}
  local orig_link=${LINK_MODE:-default} orig_cmtu=${CORE_MTU:-}

  PROTO_SECRET="BenchSecret2026"
  REALITY_SNI="www.microsoft.com"
  QUIC_SNI="quic.waterwall.local"
  STRIPE_CONNS=6
  FISHER_TRIES=3
  FEC_DATA=10
  FEC_PARITY=3
  GNS_RATE=104857600
  OBFS_KEY=165
  WS_HOST="www.cloudflare.com"
  WS_PATH="/ws"
  WW_DIR="$bdir"
  mkdir -p "$bdir/log" "$bdir/libs"
  if [[ -d "$orig_ww/libs" ]]; then
    cp -r "$orig_ww/libs/." "$bdir/libs/" 2>/dev/null || true
  fi
  if ipv6_supported; then IPV6=1; else IPV6=0; fi
  if [[ $peer == 10.10.10.* || $orig_link == gre ]]; then
    LINK_MODE=gre
    CORE_MTU=${GRE_MTU:-1436}
  else
    LINK_MODE=default
    CORE_MTU=1500
  fi

  local mid_nodes="" entry="peer_tx" bench_spares=4
  if transport_uses_preconnect_client "$tr"; then
    entry="pre_c"
    [[ $tr == tcp || $tr == preconnect ]] && bench_spares=6
    case "$tr" in
      stripe|stripe-tls|halfduplex|halfduplex-quic|http-split|fisher) bench_spares=2 ;;
    esac
    mid_nodes="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": $bench_spares, \"unused-timeout-ms\": 45000 }, \"next\": \"peer_tx\" },"$'\n'
  fi
  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$peer" "$tp" "$udn" "$tr")

  cat > "$bdir/bench_cli.json" <<EOF
{
  "name": "bench_cli_${tr}",
  "nodes": [
    { "name": "local_in", "type": "TcpListener",
      "settings": { "address": "127.0.0.1", "port": $lp, "nodelay": true, "large-send-buffer": false, "large-recv-buffer": false }, "next": "$entry" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
  local bench_workers=2
  (( $(cpu_count) < 2 )) && bench_workers=1
  write_core_json --transport "$tr" --workers "$bench_workers" "bench_cli.json"

  WW_DIR="$orig_ww"
  PROTO_SECRET="$orig_secret"
  REALITY_SNI="$orig_sni"
  QUIC_SNI="$orig_qsni"
  STRIPE_CONNS="$orig_sc"
  FISHER_TRIES="$orig_fisher"
  FEC_DATA="$orig_fec_d"
  FEC_PARITY="$orig_fec_p"
  GNS_RATE="$orig_gns"
  OBFS_KEY="$orig_obfs"
  WS_HOST="$orig_ws"
  WS_PATH="$orig_wsp"
  LINK_MODE="$orig_link"
  CORE_MTU="$orig_cmtu"
}

bench_ensure_python3() {
  command -v python3 >/dev/null 2>&1 && return 0
  info "Installing python3 for accurate speed/ping benchmark..."
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -y >/dev/null 2>&1 || true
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
  python3 - "$bbase" <<'PY'
import socket, sys
bbase = int(sys.argv[1]) if len(sys.argv) > 1 else 34000
for p in list(range(31000, 32000)) + list(range(41000, 42000)):
    if bbase <= p <= bbase + 350:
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
        if not (bbase <= p <= bbase + 350):
            print(p)
            break
    else:
        print(31999)
PY
}

# Sliding credit-window benchmark sink: prevents bufferbloat timeouts on slow WANs while saturating fast WANs
bench_run_sink_py() { # sink_port report_file
  local sink_p=$1 rep_file=$2
  python3 - "$sink_p" "$rep_file" <<'PY'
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
        d = conn.recv(65536)
        if not d:
            raise EOFError('closed')
        buf += d
    line, rest = buf.split(b'\n', 1)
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
        while True:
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
                        buf = drain_exact(conn, buf, sz)
                        if t_first is None:
                            t_first = time.monotonic()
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
                txt = base64.b64decode(cmd[1]).decode('utf-8', 'replace')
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
        d = conn.recv(65536)
        if not d:
            raise EOFError('closed')
        buf += d
    line, rest = buf.split(b'\n', 1)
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
            buf = read_exact_discard(s, buf, sz)
            if t_first is None:
                t_first = time.monotonic()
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
    if up_bytes <= 0:
        raise ZeroBytesError('UP_ZERO')
    up_mbps = (up_bytes * 8.0) / (max(0.02, up_dt) * 1_000_000.0)

    print(f'OK|{ping_ms:.1f}|{down_mbps:.2f}|{up_mbps:.2f}|OK')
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
s.recv(64)
s.close()
PY
}

bench_open_range_fw() { # proto start end
  local proto=$1 start=$2 end=$3
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "${start}:${end}/${proto}" >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null 2>&1 && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
    firewall-cmd --add-port="${start}-${end}/${proto}" >/dev/null 2>&1 || true
  fi
}

bench_close_range_fw() { # proto start end
  local proto=$1 start=$2 end=$3
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw delete allow "${start}:${end}/${proto}" >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null 2>&1 && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
    firewall-cmd --remove-port="${start}-${end}/${proto}" >/dev/null 2>&1 || true
  fi
}

# Preflights and filters out any protocols unsupported by an older local Waterwall binary
# Populates global BENCH_SUPPORTED_PROTOS without subshell stdout capture
bench_filter_supported_protos() { # bdir bbase sink_p wl_peer protos...
  local bdir=$1 bbase=$2 sink_p=$3 wl_peer=$4; shift 4
  local tr test_pid
  BENCH_SUPPORTED_PROTOS=()
  bench_write_responder_configs "$bdir" "$bbase" "$sink_p" "$wl_peer" "$*"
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
    bench_write_responder_configs "$bdir" "$bbase" "$sink_p" "$wl_peer" "$tr"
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

benchmark_protocols() {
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

  # Preserve any active saved state variables so benchmark cancels don't clobber globals
  local orig_ROLE=${ROLE:-} orig_MODE=${MODE:-} orig_TR=${TRANSPORT:-tcp} orig_PEER=${PEER:-}
  local orig_LINK=${LINK_MODE:-default} orig_GRE_LOCAL=${GRE_LOCAL_IP:-}
  local mode_def=1 side_def=1 peer_def="" was_active=0
  if [[ -f $STATE_FILE ]]; then
    load_state
    orig_LINK=${LINK_MODE:-default}
    orig_GRE_LOCAL=${GRE_LOCAL_IP:-}
    [[ ${MODE:-reverse} == direct ]] && mode_def=2
    if [[ ${MODE:-reverse} == reverse ]]; then
      [[ ${ROLE:-server} == server ]] && side_def=1 || side_def=2
    else
      [[ ${ROLE:-server} == client ]] && side_def=1 || side_def=2
    fi
    if [[ $orig_LINK == gre ]]; then
      peer_def=$(gre_remote_vip_for_role "$ROLE")
    else
      peer_def=${PEER:-}
    fi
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

  local suite_choice=1 suite_protos
  if [[ $sc == 2 ]]; then
    echo
    echo -e "${BOLD}3) Select benchmark suite:${NC}"
    echo "   1) Quick Recommended Suite (15 best fast/stealth/UDP protocols, ~45s)"
    echo "   2) Full Suite (All 30 protocols, ~95s)"
    echo "   3) TCP-only Suite (20 TCP/TLS/HTTP/Reality protocols)"
    echo "   4) UDP-only Suite (8 KCP/GNS/ENet/QUIC protocols)"
    read -rp "Select [1]: " suite_choice
  fi
  case "${suite_choice:-1}" in
    2) suite_protos=$(bench_all_protocols_list) ;;
    3) suite_protos=$(bench_tcp_protocols_list) ;;
    4) suite_protos=$(bench_udp_protocols_list) ;;
    *) suite_protos=$(bench_quick_protocols_list) ;;
  esac

  ask "Benchmark base port (range BASE..BASE+310)" "${BENCH_BASE:-34000}"
  if ! valid_port "$REPLY" || (( 10#$REPLY > 65000 )); then
    err "Invalid benchmark base port (must be 1..65000)."
    ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER; LINK_MODE=$orig_LINK; GRE_LOCAL_IP=$orig_GRE_LOCAL
    return 1
  fi
  local bbase=$((10#$REPLY))

  local bdir="$WW_DIR/bench_tmp"
  rm -rf "$bdir" && mkdir -p "$bdir/log" "$bdir/libs"
  systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && was_active=1

  local avail_protos=() tr
  if [[ $sc == 1 ]]; then
    ensure_quic_cert server reverse quic 1 >/dev/null 2>&1 || true
    # Responder always listens for ALL 30 protocols so any Runner suite works seamlessly!
    for tr in $(bench_all_protocols_list); do
      if transport_uses_cert "$tr" && [[ ! -s $WW_DIR/certs/quic.crt ]]; then
        continue
      fi
      avail_protos+=("$tr")
    done
  else
    for tr in $suite_protos; do
      avail_protos+=("$tr")
    done
  fi

  local sink_pid="" ww_pid=""
  cleanup_bench() {
    if [[ -n $ww_pid ]]; then
      kill -TERM "$ww_pid" 2>/dev/null || true
      sleep 0.2
      kill -9 "$ww_pid" 2>/dev/null || true
    fi
    [[ -n $sink_pid ]] && kill -9 "$sink_pid" 2>/dev/null || true
    rm -rf "$bdir"
    if [[ $sc == 1 ]]; then
      bench_close_range_fw tcp "$((bbase + 10))" "$((bbase + 310))"
      bench_close_range_fw udp "$((bbase + 10))" "$((bbase + 310))"
    fi
    if (( was_active )) && [[ -f $STATE_FILE ]]; then
      systemctl start "$SERVICE_NAME" 2>/dev/null || true
    fi
    trap - EXIT INT TERM
  }
  trap cleanup_bench EXIT INT TERM

  if [[ $sc == 1 ]]; then
    local wl_peer=""
    if [[ -n $peer_def ]]; then
      ask "Allow peer IP (empty = allow all during test)" "$peer_def"
    else
      ask "Allow peer IP (empty = allow all during test)" ""
    fi
    REPLY=${REPLY#[}; REPLY=${REPLY%]}
    [[ -n $REPLY ]] && valid_ip "$REPLY" && wl_peer=$REPLY

    (( was_active )) && { info "Pausing active tunnel for clean bandwidth test..."; systemctl stop "$SERVICE_NAME" 2>/dev/null || true; }
    tune_sysctl
    bench_open_range_fw tcp "$((bbase + 10))" "$((bbase + 310))"
    bench_open_range_fw udp "$((bbase + 10))" "$((bbase + 310))"

    local sink_p=$((bbase + 2)) rep_file="$WW_DIR/last_benchmark.txt"
    rm -f "$rep_file"

    bench_filter_supported_protos "$bdir" "$bbase" "$sink_p" "$wl_peer" "${avail_protos[@]}"
    avail_protos=("${BENCH_SUPPORTED_PROTOS[@]}")
    if (( ${#avail_protos[@]} == 0 )); then
      err "No protocols could start on Responder. Check $WW_DIR/Waterwall --version or run Option 8 (Update Core)."
      cleanup_bench
      ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER; LINK_MODE=$orig_LINK; GRE_LOCAL_IP=$orig_GRE_LOCAL
      return 1
    fi

    bench_run_sink_py "$sink_p" "$rep_file" &
    sink_pid=$!

    rm -rf "$bdir" && mkdir -p "$bdir/log" "$bdir/libs"
    bench_write_responder_configs "$bdir" "$bbase" "$sink_p" "$wl_peer" "${avail_protos[*]}"
    ( cd "$bdir" && exec "$WW_DIR/Waterwall" --config:"$bdir/core.json" >"$bdir/log/startup.log" 2>&1 ) &
    ww_pid=$!
    sleep 1.2

    if kill -0 "$ww_pid" 2>/dev/null; then
      ok "Benchmark Responder listening for ${#avail_protos[@]} protocols (ports $((bbase+10))..$((bbase + 310)))."
      info "Now choose Option 7 -> 'Runner' on the OTHER server."
      info "Results will appear here automatically when finished (type 'q' + Enter to abort early)."
      # Drain any buffered stdin before waiting
      while read -rt 0.05 -n 1000 _; do :; done
      local k_in=""
      while kill -0 "$ww_pid" 2>/dev/null && [[ ! -s $rep_file ]]; do
        if read -rt 1 k_in; then
          [[ $k_in == q || $k_in == Q ]] && break
        fi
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
    ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER; LINK_MODE=$orig_LINK; GRE_LOCAL_IP=$orig_GRE_LOCAL
    return
  fi

  # --- Runner Side ---
  [[ $orig_LINK == gre ]] && info "GRE active: enter ${peer_def} to test over GRE or public IP for direct test."
  while true; do
    ask "Responder server IP" "$peer_def"
    REPLY=${REPLY#[}; REPLY=${REPLY%]}
    valid_ip "$REPLY" && { PEER=$REPLY; break; }
    err "Invalid IP address."
  done

  local dur_sec=2
  ask "Seconds per protocol test (2=quick, 4=thorough)" "2"
  [[ $REPLY =~ ^[1-9][0-9]*$ ]] && (( 10#$REPLY <= 15 )) && dur_sec=$((10#$REPLY))

  (( was_active )) && { info "Pausing active tunnel for clean bandwidth test..."; systemctl stop "$SERVICE_NAME" 2>/dev/null || true; }
  tune_sysctl

  local local_p; local_p=$(bench_pick_local_port "$bbase")
  if [[ ! $local_p =~ ^[1-9][0-9]*$ ]]; then
    err "Could not allocate local benchmark port."
    cleanup_bench
    ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER; LINK_MODE=$orig_LINK; GRE_LOCAL_IP=$orig_GRE_LOCAL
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
    bench_write_initiator_config "$bdir" "$tr" "$PEER" "$tp" "$udn" "$local_p"
    ( cd "$bdir" && exec "$WW_DIR/Waterwall" --config:"$bdir/core.json" >"$bdir/log/startup.log" 2>&1 ) &
    ww_pid=$!
    case "$tr" in
      stripe|stripe-tls|reality|quic|halfduplex|halfduplex-quic|kcp-tls|gns|gns-obfs|tls|tls-frag|wss|http2|http-split|rtmp|rtmps) sleep 0.9 ;;
      *) sleep 0.5 ;;
    esac

    if kill -0 "$ww_pid" 2>/dev/null; then
      res=$(bench_measure_py "$local_p" "$dur_sec")
    else
      res="FAIL|9999|0.00|0.00|STARTUP_ERR"
    fi
    kill -TERM "$ww_pid" 2>/dev/null || true
    sleep 0.1
    kill -9 "$ww_pid" 2>/dev/null || true
    wait "$ww_pid" 2>/dev/null || true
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
  report_txt+="===== WaterWall Protocol Benchmark Leaderboard ($MODE) ====="$'\n'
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
    report_txt+=$'\n'"NO PROTOCOL SUCCEEDED. Check Peer IP ($PEER), firewall ports $((bbase+10))..$((bbase+310)), or Responder status."$'\n'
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
    bench_write_initiator_config "$bdir" "$winner" "$PEER" "$wtp" "$wudn" "$local_p"
    ( cd "$bdir" && exec "$WW_DIR/Waterwall" --config:"$bdir/core.json" >/dev/null 2>&1 ) &
    ww_pid=$!
    sleep 0.25
    bench_send_report_py "$local_p" "$report_txt" >/dev/null 2>&1 || true
    kill -TERM "$ww_pid" 2>/dev/null || true
    sleep 0.1
    kill -9 "$ww_pid" 2>/dev/null || true
    wait "$ww_pid" 2>/dev/null || true
    ww_pid=""
  fi

  cleanup_bench

  local switched=0
  if [[ -n $winner && -f $STATE_FILE ]]; then
    echo
    if ask_yn "Switch this server's tunnel to recommended protocol '$winner' now?" y; then
      switched=1
      load_state
      local saved_ports=$PORTS
      if ! parse_ports "$saved_ports"; then
        err "Saved ports invalid."
        ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER; LINK_MODE=$orig_LINK; GRE_LOCAL_IP=$orig_GRE_LOCAL
        return
      fi
      TRANSPORT=$winner
      if [[ $winner == encryption || $winner == encryption-aes || $winner == reality ]] && [[ -z ${PROTO_SECRET:-} ]]; then
        PROTO_SECRET=$(gen_random_secret)
      fi
      configure_transport_params "$ROLE" "$MODE" "$TRANSPORT"
      if [[ ${LINK_MODE:-default} == gre ]]; then
        if ! setup_gre_tunnel "$ROLE"; then
          ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER; LINK_MODE=$orig_LINK; GRE_LOCAL_IP=$orig_GRE_LOCAL
          return
        fi
      fi
      ensure_quic_cert "$ROLE" "$MODE" "$TRANSPORT" || return
      generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
      save_state "$ROLE"
      apply_firewall_rules "$ROLE" "$MODE" "$UDP"
      create_service
      ok "Applied winner protocol: $winner! Remember to select option #$(transport_index "$winner") on the OTHER server too (Option 6)."
    fi
  elif [[ -n $winner ]]; then
    info "When installing with Options 1 & 2, select protocol #$(transport_index "$winner") ($winner)."
  fi
  if (( ! switched )); then
    ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER; LINK_MODE=$orig_LINK; GRE_LOCAL_IP=$orig_GRE_LOCAL
  fi
}

# ---------------------------------------------------------------------
#  Install / Configuration flow
# ---------------------------------------------------------------------
choose_mode() {
  echo
  echo -e "${BOLD}Tunnel mode:${NC}"
  echo "  1) Reverse  (Kharej connects to Iran)  [recommended]"
  echo "  2) Direct   (Iran connects to Kharej)"
  local c; read -rp "Select [1]: " c
  case "${c:-1}" in
    2) MODE=direct ;;
    *) MODE=reverse ;;
  esac
}

choose_link_mode() { # [default_choice]
  local def=${1:-1}
  echo
  echo -e "${BOLD}Tunnel connection layer ($MODE mode):${NC}"
  echo "  1) Default         (Direct Server IP <-> Server IP)"
  echo "  2) WaterWall + GRE (Virtual IPs ${GRE_SERVER_IP:-10.10.10.1} <-> ${GRE_CLIENT_IP:-10.10.10.2} over GRE)"
  local c; read -rp "Select [$def]: " c
  case "${c:-$def}" in
    2|gre|GRE) LINK_MODE=gre ;;
    *)         LINK_MODE=default ;;
  esac
  if [[ $LINK_MODE == gre ]]; then
    info "WaterWall + GRE: Iran=${GRE_SERVER_IP:-10.10.10.1}/30 <-> Kharej=${GRE_CLIENT_IP:-10.10.10.2}/30 (MTU ${GRE_MTU:-1436})"
  fi
}

choose_transport() { # [default_choice]
  local def=${1:-1}
  echo
  echo -e "${BOLD}Tunnel protocol / transport ($MODE mode, Zero-Mux Fast Engine):${NC}"
  echo -e "${CYAN} -- Plain Fast TCP & Zero-HOL Core (Fastest / Lowest Latency) --${NC}"
  echo "   1) tcp              - Plain Fast TCP (0-RTT PreConnect + Kernel Splice, NO encryption) [recommended]"
  echo "   2) preconnect       - PreConnect TCP (Lighter warm 1:1 pool + Kernel Splice)"
  echo "   3) raw              - Raw (1:1 plain TCP + native UDP, server-speaks-first safe)"
  echo "   4) keepalive        - KeepAlive TCP (1:1 + 20s dead-link watchdog)"
  echo "   5) fisher           - ConnectionFisher (races parallel TCP paths + 0-RTT pool)"
  echo -e "${CYAN} -- Reliable UDP & Anti-Packet-Loss --${NC}"
  echo "   6) kcp              - KCP (Uncapped, 20ms RTO, 0-delay ACK, 1380 MTU + 0-RTT)"
  echo "   7) kcp-fec          - KCP + Reed-Solomon FEC (recovers packet loss without retransmit)"
  echo "   8) kcp-obfs         - KCP + XOR Obfuscation (anti-UDP DPI)"
  echo "   9) kcp-tls          - KCP + TLS 1.3 (encrypted reliable UDP, fast 1-pkt X25519)"
  echo "  10) gns              - GNS (Valve AES-256-GCM UDP, 0-Nagle, uncapped)"
  echo "  11) gns-obfs         - GNS + XOR Obfuscation (0-Nagle, anti-0-pad UDP DPI, uncapped)"
  echo "  12) enet             - ENet (Lightweight reliable UDP 1.3, 32M buf, uncapped)"
  echo "  13) quic             - QUIC v1 (TLS 1.3 + BBRv2 UDP, 16M recv window)"
  echo -e "${CYAN} -- Multi-Connection Striping & Split Paths --${NC}"
  echo "  14) stripe           - ConnectionStripe (N parallel TCP sockets, direct)"
  echo "  15) stripe-tls       - ConnectionStripe + TLS 1.3 (N parallel encrypted TLS)"
  echo "  16) halfduplex       - HalfDuplex (TCP upload + KCP/UDP download)"
  echo "  17) halfduplex-quic  - HalfDuplex (TLS 1.3 upload + QUIC/BBRv2 download)"
  echo -e "${CYAN} -- Stealth, Encryption & Anti-DPI --${NC}"
  echo "  18) bgp4             - BGP4 (BGP-like TCP camouflage + 0-RTT pool)"
  echo "  19) obfs             - Obfuscator (XOR + TLS record headers + 0-RTT pool)"
  echo "  20) encryption       - Encryption (ChaCha20-Poly1305 AEAD + 0-RTT pool)"
  echo "  21) encryption-aes   - Encryption (AES-256-GCM hardware-accel AEAD + 0-RTT pool)"
  echo "  22) tls              - TLS 1.3 (Chrome fingerprint, 1-pkt X25519, tickets + 0-RTT)"
  echo "  23) tls-frag         - TLS 1.3 + ClientHello Fragment (anti-SNI DPI + 0-RTT)"
  echo "  24) ws               - WebSocket (HTTP/1.1 WS framing + 0-RTT)"
  echo "  25) wss              - WebSocket + TLS 1.3 (WSS + 1-pkt X25519 + 0-RTT)"
  echo "  26) http2            - HTTP/2 + TLS 1.3 (Chrome h2 uncapped + 0-RTT)"
  echo "  27) http-split       - HTTP/1.1 Split + TLS 1.3 (POST up / GET dn)"
  echo "  28) rtmp             - RTMP (Media stream camouflage + 4M window + 0-RTT)"
  echo "  29) rtmps            - RTMPS (RTMP inside TLS 1.3 + 4M window)"
  echo "  30) reality          - Reality v2 (Cover-site TLS 1.3 handshake + AEAD + 0-RTT)"
  local c; read -rp "Select number or name [$def]: " c
  c=${c:-$def}
  case "$c" in
    1|tcp)              TRANSPORT=tcp ;;
    2|preconnect)       TRANSPORT=preconnect ;;
    3|raw)              TRANSPORT=raw ;;
    4|keepalive)        TRANSPORT=keepalive ;;
    5|fisher)           TRANSPORT=fisher ;;
    6|kcp)              TRANSPORT=kcp ;;
    7|kcp-fec)          TRANSPORT=kcp-fec ;;
    8|kcp-obfs)         TRANSPORT=kcp-obfs ;;
    9|kcp-tls)          TRANSPORT=kcp-tls ;;
    10|gns)             TRANSPORT=gns ;;
    11|gns-obfs)        TRANSPORT=gns-obfs ;;
    12|enet)            TRANSPORT=enet ;;
    13|quic)            TRANSPORT=quic ;;
    14|stripe)          TRANSPORT=stripe ;;
    15|stripe-tls)      TRANSPORT=stripe-tls ;;
    16|halfduplex)      TRANSPORT=halfduplex ;;
    17|halfduplex-quic) TRANSPORT=halfduplex-quic ;;
    18|bgp4)            TRANSPORT=bgp4 ;;
    19|obfs)            TRANSPORT=obfs ;;
    20|encryption)      TRANSPORT=encryption ;;
    21|encryption-aes)  TRANSPORT=encryption-aes ;;
    22|tls)             TRANSPORT=tls ;;
    23|tls-frag)        TRANSPORT=tls-frag ;;
    24|ws)              TRANSPORT=ws ;;
    25|wss)             TRANSPORT=wss ;;
    26|http2)           TRANSPORT=http2 ;;
    27|http-split)      TRANSPORT=http-split ;;
    28|rtmp)            TRANSPORT=rtmp ;;
    29|rtmps)           TRANSPORT=rtmps ;;
    30|reality)         TRANSPORT=reality ;;
    mux|mux-credit|mux-rotate)
      warn "Mux has been removed for speed; using 'tcp' (0-RTT PreConnect + Kernel Splice)."
      TRANSPORT=tcp ;;
    *)                  TRANSPORT=tcp ;;
  esac
}

gen_random_secret() {
  local s=""
  if [[ -r /dev/urandom ]]; then
    s=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 20 || true)
  fi
  [[ -n $s ]] || s="WaterWallSecret$(date +%s)"
  printf '%s' "${s:0:24}"
}

configure_transport_params() { # role mode transport
  local role=${1:-$ROLE} mode=${2:-$MODE} tr=${3:-$TRANSPORT}
  case "$tr" in
    stripe|stripe-tls)
      while true; do
        ask "Parallel TCP connections per carrier (2-32)" "${STRIPE_CONNS:-6}"
        if [[ $REPLY =~ ^[0-9]+$ ]] && (( 10#$REPLY >= 2 && 10#$REPLY <= 32 )); then
          STRIPE_CONNS=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 2 and 32."
      done
      if [[ $tr == stripe-tls ]]; then
        while true; do
          ask "TLS SNI label (must match on both servers)" "${QUIC_SNI:-quic.waterwall.local}"
          if [[ -n $REPLY && $REPLY != *[[:space:]]* ]]; then
            QUIC_SNI=$REPLY
            break
          fi
          err "Enter a valid SNI string without spaces."
        done
      fi
      ;;
    fisher)
      while true; do
        ask "Parallel race attempts per connection (2-8)" "${FISHER_TRIES:-3}"
        if [[ $REPLY =~ ^[0-9]+$ ]] && (( 10#$REPLY >= 2 && 10#$REPLY <= 8 )); then
          FISHER_TRIES=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 2 and 8."
      done
      ;;
    kcp-fec)
      while true; do
        ask "FEC data shards (default 10, MUST match other server)" "${FEC_DATA:-10}"
        if [[ $REPLY =~ ^[0-9]+$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= 128 )); then
          FEC_DATA=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 1 and 128."
      done
      while true; do
        ask "FEC parity shards (default 3 -> recovers ~23% loss, MUST match)" "${FEC_PARITY:-3}"
        if [[ $REPLY =~ ^[0-9]+$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= 64 && FEC_DATA + 10#$REPLY <= 255 )); then
          FEC_PARITY=$((10#$REPLY))
          break
        fi
        err "Enter an integer >= 1 (data + parity <= 255)."
      done
      ;;
    gns|gns-obfs)
      while true; do
        ask "GNS max send-rate bytes/sec per carrier (default 104857600 = uncapped max)" "${GNS_RATE:-104857600}"
        if [[ $REPLY =~ ^[0-9]+$ ]] && (( 10#$REPLY >= 65536 && 10#$REPLY <= 104857600 )); then
          GNS_RATE=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 65536 and 104857600."
      done
      if [[ $tr == gns-obfs ]]; then
        while true; do
          ask "Obfuscator XOR key (1-255, MUST match other server)" "${OBFS_KEY:-165}"
          if [[ $REPLY =~ ^[0-9]+$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= 255 )); then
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
        if [[ $REPLY =~ ^[0-9]+$ ]] && (( 10#$REPLY >= 1 && 10#$REPLY <= 255 )); then
          OBFS_KEY=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 1 and 255."
      done
      ;;
    ws|wss|http2|http-split)
      while true; do
        ask "HTTP/WS Host header (e.g. www.cloudflare.com)" "${WS_HOST:-www.cloudflare.com}"
        if [[ -n $REPLY && $REPLY != *[[:space:]]* ]]; then
          WS_HOST=$REPLY
          break
        fi
        err "Enter a valid hostname without spaces."
      done
      ;;
    encryption|encryption-aes|reality)
      local def_sec=${PROTO_SECRET:-}
      [[ -z $def_sec ]] && def_sec=$(gen_random_secret)
      while true; do
        ask "Shared secret password (1-32 chars, MUST match other server)" "$def_sec"
        if [[ -n $REPLY ]] && (( ${#REPLY} <= 32 )); then
          PROTO_SECRET=$REPLY
          break
        fi
        err "Password must be 1 to 32 characters."
      done
      if [[ $tr == reality ]]; then
        while true; do
          ask "Reality cover domain SNI (TLS 1.3 site on port 443)" "${REALITY_SNI:-www.microsoft.com}"
          if [[ -n $REPLY && $REPLY != *[[:space:]]* ]]; then
            REALITY_SNI=$REPLY
            break
          fi
          err "Enter a valid cover hostname without spaces."
        done
      fi
      ;;
    quic|kcp-tls|halfduplex-quic|tls|tls-frag|rtmps)
      while true; do
        ask "TLS/QUIC SNI label (must match on both servers)" "${QUIC_SNI:-quic.waterwall.local}"
        if [[ -n $REPLY && $REPLY != *[[:space:]]* ]]; then
          QUIC_SNI=$REPLY
          break
        fi
        err "Enter a valid SNI string without spaces."
      done
      ;;
  esac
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
    extra=$(( UDP == 1 && MODE == reverse ? 500 + n : n ))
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

read_gre_endpoints() { # role
  local role=$1 other_label det_local
  other_label=$( [[ $role == server ]] && echo "Kharej" || echo "Iran" )
  command -v ip >/dev/null 2>&1 || install_deps >/dev/null 2>&1 || true
  while true; do
    read_ip "$other_label server public/underlay IP (for GRE tunnel)" 0
    if [[ $PEER == 10.10.10.* ]]; then
      err "Enter the real server IP here, NOT virtual IP $PEER."
      continue
    fi
    break
  done
  det_local=$(detect_gre_local_ip "$PEER")
  while true; do
    ask "THIS server's local underlay IP for GRE (use NIC IP if behind NAT)" "$det_local"
    REPLY=${REPLY#[}; REPLY=${REPLY%]}
    if ! valid_ip "$REPLY"; then
      err "Invalid IP address."
      continue
    fi
    if [[ $REPLY == "$PEER" ]]; then
      err "Local GRE IP cannot equal peer IP."
      continue
    fi
    if [[ ( $PEER == *:* && $REPLY != *:* ) || ( $PEER != *:* && $REPLY == *:* ) ]]; then
      err "Local IP and Peer IP must both be IPv4 or both be IPv6."
      continue
    fi
    if command -v ip >/dev/null 2>&1; then
      if ! ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$REPLY"; then
        warn "IP '$REPLY' is not assigned on this server's interfaces; if behind NAT, enter your local NIC IP (${det_local:-check 'ip addr'})."
      fi
    fi
    GRE_LOCAL_IP=$REPLY
    break
  done
}

save_state() {
  local role=$1
  local now ports_csv
  now=$(date '+%F %T')
  ports_csv=$(IFS=,; echo "${PORTS[*]}")
  {
    printf 'ROLE=%q\n' "$role"
    printf 'MODE=%q\n' "$MODE"
    printf 'LINK_MODE=%q\n' "${LINK_MODE:-default}"
    printf 'GRE_IFACE=%q\n' "${GRE_IFACE:-ww-gre0}"
    printf 'GRE_LOCAL_IP=%q\n' "${GRE_LOCAL_IP:-}"
    printf 'GRE_SERVER_IP=%q\n' "${GRE_SERVER_IP:-10.10.10.1}"
    printf 'GRE_CLIENT_IP=%q\n' "${GRE_CLIENT_IP:-10.10.10.2}"
    printf 'GRE_MTU=%q\n' "${GRE_MTU:-1436}"
    printf 'TRANSPORT=%q\n' "${TRANSPORT:-tcp}"
    printf 'UDP=%q\n' "$UDP"
    printf 'BASE=%q\n' "$BASE"
    printf 'PEER=%q\n' "${PEER:-}"
    printf 'PORTS=%q\n' "$ports_csv"
    printf 'IPV6=%q\n' "${IPV6:-0}"
    printf 'MIN_UNUSED=%q\n' "$MIN_UNUSED"
    printf 'WORKERS=%q\n' "${WORKERS:-0}"
    printf 'STRIPE_CONNS=%q\n' "${STRIPE_CONNS:-6}"
    printf 'FISHER_TRIES=%q\n' "${FISHER_TRIES:-3}"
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
    printf 'INSTALLED=%q\n' "$now"
  } > "$STATE_FILE"
}

load_state() {
  unset ROLE MODE LINK_MODE GRE_IFACE GRE_LOCAL_IP GRE_SERVER_IP GRE_CLIENT_IP GRE_MTU TRANSPORT UDP BASE PEER PORTS IPV6 MIN_UNUSED MUX_CONNS WORKERS STRIPE_CONNS FISHER_TRIES FEC_DATA FEC_PARITY GNS_RATE PROTO_SECRET REALITY_SNI REALITY_PORT QUIC_SNI OBFS_KEY WS_HOST WS_PATH INSTALLED LEGACY_MUX_MIGRATED
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  LINK_MODE="${LINK_MODE:-default}"
  GRE_IFACE="${GRE_IFACE:-ww-gre0}"
  GRE_LOCAL_IP="${GRE_LOCAL_IP:-}"
  GRE_SERVER_IP="${GRE_SERVER_IP:-10.10.10.1}"
  GRE_CLIENT_IP="${GRE_CLIENT_IP:-10.10.10.2}"
  GRE_MTU="${GRE_MTU:-1436}"
  MIN_UNUSED="${MIN_UNUSED:-16}"
  WORKERS="${WORKERS:-0}"
  STRIPE_CONNS="${STRIPE_CONNS:-6}"
  FISHER_TRIES="${FISHER_TRIES:-3}"
  FEC_DATA="${FEC_DATA:-10}"
  FEC_PARITY="${FEC_PARITY:-3}"
  GNS_RATE="${GNS_RATE:-104857600}"
  REALITY_SNI="${REALITY_SNI:-www.microsoft.com}"
  REALITY_PORT="${REALITY_PORT:-443}"
  QUIC_SNI="${QUIC_SNI:-quic.waterwall.local}"
  OBFS_KEY="${OBFS_KEY:-165}"
  WS_HOST="${WS_HOST:-www.cloudflare.com}"
  WS_PATH="${WS_PATH:-/ws}"
  LEGACY_MUX_MIGRATED=""
  case "${TRANSPORT:-}" in
    mux|mux-credit|mux-rotate)
      LEGACY_MUX_MIGRATED=${TRANSPORT}
      TRANSPORT=tcp
      ;;
  esac
}

confirm_overwrite_if_installed() {
  if [[ -f $STATE_FILE ]]; then
    warn "A tunnel is already installed on this server."
    ask_yn "Overwrite it with a new configuration?" n || return 1
  fi
  return 0
}

install_common_core() {
  install_deps || return 1
  if [[ -x $WW_DIR/Waterwall ]] && ! ask_yn "Core already exists ($(cat "$WW_DIR/VERSION" 2>/dev/null)). Re-download latest?" n; then
    return 0
  fi
  download_core
}

update_core() {
  clear; echo -e "${BOLD}=== Update WaterWall Core (latest release) ===${NC}"
  install_deps || return 1
  local was_active=0
  systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && was_active=1
  if [[ -x $WW_DIR/Waterwall ]]; then
    info "Current core version: $(cat "$WW_DIR/VERSION" 2>/dev/null || echo unknown)"
    cp -f "$WW_DIR/Waterwall" "$WW_DIR/Waterwall.bak" 2>/dev/null || true
  fi
  if download_core; then
    rm -f "$WW_DIR/Waterwall.bak"
    if (( was_active )); then
      systemctl restart "$SERVICE_NAME"
      sleep 2
      if systemctl is-active --quiet "$SERVICE_NAME"; then
        ok "Service restarted successfully on new WaterWall core!"
      else
        err "Service failed after update -> journalctl -u $SERVICE_NAME -n 50"
      fi
    fi
  else
    if [[ -f $WW_DIR/Waterwall.bak ]]; then
      mv -f "$WW_DIR/Waterwall.bak" "$WW_DIR/Waterwall"
      warn "Restored previous WaterWall binary."
    fi
  fi
}

install_server() {
  clear; echo -e "${BOLD}=== Install SERVER (Iran) ===${NC}"
  confirm_overwrite_if_installed || return
  choose_mode
  choose_link_mode
  choose_transport
  configure_transport_params server "$MODE" "$TRANSPORT"
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port 20000

  if [[ $LINK_MODE == gre ]]; then
    read_gre_endpoints server
  elif [[ $MODE == reverse ]]; then
    GRE_LOCAL_IP=""
    read_ip "Kharej server IP (for whitelist, empty = allow all)" 1
  else
    GRE_LOCAL_IP=""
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

  install_common_core || return
  ensure_quic_cert server "$MODE" "$TRANSPORT" || return
  tune_sysctl
  if [[ $LINK_MODE == gre ]]; then
    setup_gre_tunnel server || return
  fi
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  generate_configs server "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state server
  apply_firewall_rules server "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  print_summary server
}

install_client() {
  clear; echo -e "${BOLD}=== Install CLIENT (Kharej) ===${NC}"
  confirm_overwrite_if_installed || return
  choose_mode
  choose_link_mode
  choose_transport
  configure_transport_params client "$MODE" "$TRANSPORT"
  echo
  warn "Use EXACTLY the same mode, link layer (Default vs GRE), protocol, secret/SNI/XOR/FEC (if any), ports, UDP option and base port as Iran."
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port 20000

  if [[ $LINK_MODE == gre ]]; then
    read_gre_endpoints client
  elif [[ $MODE == reverse ]]; then
    GRE_LOCAL_IP=""
    read_ip "Iran server IP" 0
  else
    GRE_LOCAL_IP=""
    read_ip "Iran server IP (for whitelist, empty = allow all)" 1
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

  install_common_core || return
  ensure_quic_cert client "$MODE" "$TRANSPORT" || return
  tune_sysctl
  if [[ $LINK_MODE == gre ]]; then
    setup_gre_tunnel client || return
  fi
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  generate_configs client "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state client
  apply_firewall_rules client "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  print_summary client
}

print_summary() {
  local role=$1
  compute_tunnel_ports "$BASE" "$UDP" "$MODE" "$TRANSPORT"
  sleep 2
  echo
  echo -e "${BOLD}================ Summary ================${NC}"
  echo -e " Role         : ${GREEN}$role$( [[ $role == server ]] && echo ' (Iran)' || echo ' (Kharej)')${NC}"
  echo -e " Mode         : $MODE"
  if [[ ${LINK_MODE:-default} == gre ]]; then
    echo -e " Link Layer   : ${CYAN}WaterWall + GRE${NC} (${GRE_IFACE:-ww-gre0}, MTU ${GRE_MTU:-1436})"
    echo -e " GRE Tunnel   : $(gre_vip_for_role "$role") (local) <-> $(gre_remote_vip_for_role "$role") (peer)"
    echo -e " GRE Underlay : ${GRE_LOCAL_IP:-auto} <-> ${PEER:-}"
  else
    echo -e " Link Layer   : Default (Direct IP <-> IP)"
  fi
  echo -e " Protocol     : $(transport_label "$TRANSPORT")"
  echo -e " Ports        : $(format_ports_preview "${PORTS[@]}")"
  echo -e " UDP          : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo -e " IPv6         : $( [[ $IPV6 == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available on this kernel')"
  echo -e " Base port    : $BASE"
  (( ${#TUNNEL_CARRIER_TCP[@]} > 0 )) && echo -e " Tunnel TCP   : $(format_ports_preview "${TUNNEL_CARRIER_TCP[@]}")"
  (( ${#TUNNEL_CARRIER_UDP[@]} > 0 )) && echo -e " Tunnel UDP   : $(format_ports_preview "${TUNNEL_CARRIER_UDP[@]}")"
  if [[ $MODE == reverse ]]; then
    echo -e " 0-RTT Pool   : Reverse $(compute_pool_spares "$TRANSPORT" 0 0) spares/worker (Mux removed, fast activation)"
  elif transport_uses_preconnect_client "$TRANSPORT"; then
    echo -e " 0-RTT Pool   : PreConnect $(compute_pool_spares "$TRANSPORT" 0 1) spares/worker (Mux removed, direct 1:1)"
  else
    echo -e " 0-RTT Pool   : Direct 1:1 (zero Mux)"
  fi
  [[ $TRANSPORT == encryption || $TRANSPORT == encryption-aes || $TRANSPORT == reality ]] && echo -e " Secret       : $PROTO_SECRET"
  [[ $TRANSPORT == obfs || $TRANSPORT == kcp-obfs || $TRANSPORT == gns-obfs ]] && echo -e " Obfs XOR key : $OBFS_KEY"
  [[ $TRANSPORT == kcp-fec ]] && echo -e " FEC shards   : ${FEC_DATA:-10}/${FEC_PARITY:-3}"
  [[ $TRANSPORT == gns || $TRANSPORT == gns-obfs ]] && echo -e " GNS rate     : ${GNS_RATE:-104857600} B/s"
  [[ $TRANSPORT == ws || $TRANSPORT == wss || $TRANSPORT == http2 || $TRANSPORT == http-split ]] && echo -e " HTTP/WS Host : $WS_HOST$WS_PATH"
  [[ $TRANSPORT == reality ]] && echo -e " Reality SNI  : $REALITY_SNI"
  [[ $TRANSPORT == quic || $TRANSPORT == kcp-tls || $TRANSPORT == stripe-tls || $TRANSPORT == halfduplex-quic || $TRANSPORT == tls || $TRANSPORT == tls-frag || $TRANSPORT == rtmps ]] && echo -e " TLS/QUIC SNI : $QUIC_SNI"
  echo -e " Peer IP      : ${PEER:-any}"
  echo -e " Core version : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo -e " Service      : ${GREEN}running${NC}"
  else
    echo -e " Service      : ${RED}not running${NC}  -> journalctl -u $SERVICE_NAME -n 50"
  fi
  echo -e "${BOLD}=========================================${NC}"
  if [[ ${LINK_MODE:-default} == gre ]]; then
    gre_print_diag "$role"
  fi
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
  load_state
  local tr=${TRANSPORT:-raw}
  echo " Role      : $ROLE"
  echo " Mode      : $MODE"
  if [[ ${LINK_MODE:-default} == gre ]]; then
    echo " Link      : WaterWall + GRE (${GRE_IFACE:-ww-gre0}, MTU ${GRE_MTU:-1436})"
    echo " GRE VIPs  : $(gre_vip_for_role "$ROLE") (local) <-> $(gre_remote_vip_for_role "$ROLE") (peer)"
    echo " Underlay  : ${GRE_LOCAL_IP:-auto} <-> ${PEER:-}"
  else
    echo " Link      : Default (Direct IP <-> IP)"
  fi
  echo " Protocol  : $(transport_label "$tr")$( [[ -n ${LEGACY_MUX_MIGRATED:-} ]] && echo " [migrated from $LEGACY_MUX_MIGRATED]" )"
  echo " Ports     : $PORTS"
  echo " UDP       : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo " IPv6      : $( [[ ${IPV6:-0} == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available / not recorded (run Optimize to refresh)')"
  echo " Base port : $BASE"
  if [[ $MODE == reverse ]]; then
    echo " Zero-RTT  : Reverse $(compute_pool_spares "$tr" 0 0) spares/worker (no Mux)"
  elif transport_uses_preconnect_client "$tr"; then
    echo " Zero-RTT  : PreConnect $(compute_pool_spares "$tr" 0 1) spares/worker (no Mux)"
  else
    echo " Zero-RTT  : Direct 1:1 (no Mux)"
  fi
  [[ $tr == obfs || $tr == kcp-obfs || $tr == gns-obfs ]] && echo " XOR key   : ${OBFS_KEY:-165}"
  [[ $tr == kcp-fec ]] && echo " FEC       : ${FEC_DATA:-10}/${FEC_PARITY:-3}"
  [[ $tr == gns || $tr == gns-obfs ]] && echo " GNS rate  : ${GNS_RATE:-104857600} B/s"
  [[ $tr == ws || $tr == wss || $tr == http2 || $tr == http-split ]] && echo " HTTP Host : ${WS_HOST:-www.cloudflare.com}${WS_PATH:-/ws}"
  [[ $tr == reality ]] && echo " SNI       : ${REALITY_SNI:-www.microsoft.com}"
  [[ $tr == quic || $tr == kcp-tls || $tr == stripe-tls || $tr == halfduplex-quic || $tr == tls || $tr == tls-frag || $tr == rtmps ]] && echo " SNI       : ${QUIC_SNI:-quic.waterwall.local}"
  echo " Peer IP   : ${PEER:-any}"
  echo " Core      : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  echo " Installed : ${INSTALLED:-unknown}"
  echo
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo -e " Service   : ${GREEN}● running${NC} (since $(systemctl show -p ActiveEnterTimestamp --value "$SERVICE_NAME"))"
  else
    echo -e " Service   : ${RED}● stopped${NC}"
  fi
  if [[ ${LINK_MODE:-default} == gre ]]; then
    if systemctl is-active --quiet "$GRE_SERVICE_NAME" 2>/dev/null; then
      echo -e " GRE Link  : ${GREEN}● active${NC} ($(ip -brief addr show "${GRE_IFACE:-ww-gre0}" 2>/dev/null | xargs || echo "${GRE_IFACE:-ww-gre0}"))"
      gre_print_diag "$ROLE"
    else
      echo -e " GRE Link  : ${RED}● down${NC} -> journalctl -u $GRE_SERVICE_NAME -n 20"
      journalctl -u "$GRE_SERVICE_NAME" -n 10 --no-pager 2>/dev/null | tail -n 10
    fi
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
  if [[ ! -d $WW_DIR && ! -f $SERVICE_FILE && ! -f $GRE_SERVICE_FILE ]]; then
    warn "Nothing to remove."
    return
  fi
  ask_yn "This stops the tunnel and deletes $WW_DIR and the service. Continue?" n || return
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true
  rm -f "$SERVICE_FILE"
  remove_gre_tunnel
  systemctl daemon-reload
  rm -rf "$WW_DIR"
  rm -f /etc/sysctl.d/99-waterwall.conf /etc/modules-load.d/waterwall-bbr.conf
  sysctl --system >/dev/null 2>&1 || true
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
  load_state
  local saved_ports=$PORTS old_udp=$UDP old_tr=${TRANSPORT:-tcp}
  parse_ports "$saved_ports" || { err "Saved ports are invalid."; return; }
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
        raw_repl=${REPLY// /,}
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
    extra=$(( UDP == 1 && MODE == reverse ? 500 + n : n ))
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

  if [[ $ROLE == server && ${#removed_ports[@]} -gt 0 ]]; then
    if ask_yn "Remove firewall rules for deleted port(s) (${removed_ports[*]})?" y; then
      close_firewall tcp "${removed_ports[@]}"
      [[ $old_udp == 1 ]] && close_firewall udp "${removed_ports[@]}"
    fi
  fi

  ensure_quic_cert "$ROLE" "$MODE" "$old_tr" || return
  tune_sysctl
  [[ ${LINK_MODE:-default} == gre ]] && { setup_gre_tunnel "$ROLE" || return; }
  generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$old_tr"
  save_state "$ROLE"
  apply_firewall_rules "$ROLE" "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  sleep 2
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "Ports updated! Active forwarded ports: ${PORTS[*]} (UDP: $( [[ $UDP == 1 ]] && echo enabled || echo disabled ))"
  else
    err "Service failed to restart -> journalctl -u $SERVICE_NAME -n 50"
  fi
  if [[ $old_tr == raw ]] || [[ $UDP != "$old_udp" ]] || { (( ${#old_ports[@]} == 1 )) && (( ${#PORTS[@]} > 1 )); } || { (( ${#old_ports[@]} > 1 )) && (( ${#PORTS[@]} == 1 )); }; then
    warn "IMPORTANT: Run Option 9 on the OTHER server too (single<->multi port, UDP toggle, or raw mode requires matching configs)!"
  else
    info "Multi-port HeaderServer on Kharej already forwards dynamic ports automatically; matching ports via Option 9 on Kharej is recommended."
  fi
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
    echo -e "${CYAN}║${NC}${BOLD}   WaterWall Tunnel Manager (Pro | Zero-Mux | GRE)${NC}${CYAN}║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════╝${NC}"
    echo -e "  Tunnel: $st"
    echo
    echo "  1) Install Server  (Iran)"
    echo "  2) Install Client  (Kharej)"
    echo "  3) Status"
    echo "  4) Remove & Uninstall Tunnel"
    echo "  5) Optimize Existing Tunnel (speed & zero-loss tuning)"
    echo "  6) Change Tunnel Protocol / Transport (30 fast Mux-free protocols)"
    echo "  7) Test & Rank Protocols (Live Speed & Ping Benchmark)"
    echo "  8) Update WaterWall Core (latest release)"
    echo "  9) Add / Edit Forwarded Ports (Iran / Client)"
    echo "  0) Exit"
    echo
    local c; read -rp "Select an option: " c
    case $c in
      1) install_server; pause ;;
      2) install_client; pause ;;
      3) show_status ;;
      4) uninstall_tunnel; pause ;;
      5) optimize_existing; pause ;;
      6) switch_protocol; pause ;;
      7) benchmark_protocols; pause ;;
      8) update_core; pause ;;
      9) edit_ports; pause ;;
      0) exit 0 ;;
      *) err "Invalid option"; sleep 1 ;;
    esac
  done
}

# Allow sourcing for tests without running the menu
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  require_root
  main_menu
fi
