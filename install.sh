#!/usr/bin/env bash
# =====================================================================
#  WaterWall Tunnel Manager
#  Server = Iran (ports are forwarded here)  |  Client = Foreign (Kharej)
#  Modes : Reverse (Kharej -> Iran)  |  Direct (Iran -> Kharej)
#  Proto : TCP (+ optional UDP)
#  Core  : https://github.com/radkesvat/WaterWall (latest release)
# =====================================================================

WW_DIR="${WW_DIR:-/etc/waterwall}"
SERVICE_NAME="waterwall"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
STATE_FILE="${WW_DIR}/tunnel.env"
REPO="radkesvat/WaterWall"
MAX_PORTS=400
# Pre-opened idle reverse streams per worker (with Mux, uses virtual streams over warm carriers).
MIN_UNUSED="${MIN_UNUSED:-8}"
# Carrier TCP connections per worker for Mux mode (empty = auto-scaled by CPU cores).
MUX_CONNS="${MUX_CONNS:-}"
TRANSPORT="${TRANSPORT:-mux}"
WORKERS="${WORKERS:-0}"
# Optional transport parameters (persisted in tunnel.env).
STRIPE_CONNS="${STRIPE_CONNS:-8}"
PROTO_SECRET="${PROTO_SECRET:-}"
REALITY_SNI="${REALITY_SNI:-www.microsoft.com}"
REALITY_PORT="${REALITY_PORT:-443}"
QUIC_SNI="${QUIC_SNI:-quic.waterwall.local}"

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
  for c in curl unzip jq ss sysctl; do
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
    info "Installing dependencies: ${pkg_list[*]}"
    apt-get update -y >/dev/null 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkg_list[@]}" >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
    for c in "${missing_cmds[@]}"; do
      case "$c" in
        ss)     pkg_list+=("iproute") ;;
        sysctl) pkg_list+=("procps-ng") ;;
        *)      pkg_list+=("$c") ;;
      esac
    done
    info "Installing dependencies: ${pkg_list[*]}"
    if command -v dnf >/dev/null 2>&1; then
      dnf install -y "${pkg_list[@]}" >/dev/null 2>&1
    else
      yum install -y "${pkg_list[@]}" >/dev/null 2>&1
    fi
  fi

  for c in curl unzip jq; do
    command -v "$c" >/dev/null 2>&1 || { err "Could not install '$c'. Install it manually."; return 1; }
  done
  for c in ss sysctl; do
    command -v "$c" >/dev/null 2>&1 || warn "Optional tool '$c' not available; some checks may be skipped."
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
  d=$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)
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

compute_mux_conns() {
  if [[ -n ${MUX_CONNS:-} && ${MUX_CONNS} =~ ^[1-9][0-9]*$ ]]; then
    echo "$MUX_CONNS"
    return
  fi
  local cpus
  cpus=$(cpu_count)
  if   (( cpus <= 1 )); then echo 6
  elif (( cpus == 2 )); then echo 4
  elif (( cpus <= 4 )); then echo 3
  elif (( cpus <= 8 )); then echo 2
  else echo 1
  fi
}

# Populates global arrays:
#   TUNNEL_TCP_PORTS / TUNNEL_UDP_PORTS / TUNNEL_UDP_PROTO (logical user TCP/UDP tunnel ports)
#   TUNNEL_CARRIER_TCP / TUNNEL_CARRIER_UDP (actual L4 listener sockets needed for firewall & overlap checks)
compute_tunnel_ports() {
  local base=${1:-$BASE} udp=${2:-$UDP} mode=${3:-$MODE} transport=${4:-$TRANSPORT}
  local p i=0 low_idx=0 tp utp hd_dn hd_udp_dn
  local need_tcp_consolidated=0 need_udp_consolidated=0
  TUNNEL_TCP_PORTS=()
  TUNNEL_UDP_PORTS=()
  TUNNEL_CARRIER_TCP=()
  TUNNEL_CARRIER_UDP=()
  TUNNEL_UDP_PROTO=$( [[ $mode == reverse ]] && echo tcp || echo udp )

  _add_carrier_l4() { # proto_port secondary_udp_port transport
    local p_main=$1 p_dn=$2 tr=$3
    case "$tr" in
      kcp|kcp-fec|quic)
        TUNNEL_CARRIER_UDP+=("$p_main")
        ;;
      halfduplex)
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
    if [[ $transport == raw ]] || (( p < 10 )); then
      tp=$((base + i))
      TUNNEL_TCP_PORTS+=("$tp")
      if [[ $transport == raw ]]; then
        _add_carrier_l4 "$tp" 0 "raw"
      else
        low_idx=$((low_idx + 1))
        hd_dn=$((base + 450 + low_idx))
        _add_carrier_l4 "$tp" "$hd_dn" "$transport"
      fi
    else
      need_tcp_consolidated=1
    fi

    if [[ $udp == 1 ]]; then
      if [[ $mode == reverse && $transport != raw && $p -ge 10 ]]; then
        need_udp_consolidated=1
      elif [[ $mode == reverse ]]; then
        utp=$((base + 500 + i))
        TUNNEL_UDP_PORTS+=("$utp")
        if [[ $transport == raw ]]; then
          _add_carrier_l4 "$utp" 0 "raw"
        else
          hd_udp_dn=$((base + 950 + low_idx))
          _add_carrier_l4 "$utp" "$hd_udp_dn" "$transport"
        fi
      else
        TUNNEL_UDP_PORTS+=("$((base + i))")
        TUNNEL_CARRIER_UDP+=("$((base + i))")
      fi
    fi
  done

  if (( need_tcp_consolidated )); then
    TUNNEL_TCP_PORTS=("$base" "${TUNNEL_TCP_PORTS[@]}")
    _add_carrier_l4 "$base" "$((base + 450))" "$transport"
  fi
  if (( need_udp_consolidated )); then
    TUNNEL_UDP_PORTS=("$((base + 500))" "${TUNNEL_UDP_PORTS[@]}")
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
  # Verify binary executes on this CPU (catches SIGILL if VM advertises unsupported AVX)
  if ! "$bin" --version >/dev/null 2>&1; then
    warn "Downloaded binary is incompatible with this CPU (failed --version check)."
    return 1
  fi
  install -m 755 "$bin" "$WW_DIR/Waterwall"
  mkdir -p "$WW_DIR/libs" "$WW_DIR/log"
  if [[ -d "$(dirname "$bin")/libs" ]]; then
    cp -r "$(dirname "$bin")/libs/." "$WW_DIR/libs/" 2>/dev/null || true
  fi
  echo "${tag:-unknown}" > "$WW_DIR/VERSION"
  return 0
}

download_core() {
  local tmp url tag="" json cand installed=0
  tmp=$(mktemp -d)
  mkdir -p "$WW_DIR"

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
    json=$(curl -fsSL --max-time 25 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null)
    if [[ -n $json ]]; then
      tag=$(jq -r '.tag_name // empty' <<< "$json")
      for cand in $candidates; do
        url=$(jq -r --arg n "$cand" '.assets[]? | select(.name==$n) | .browser_download_url' <<< "$json" | head -n1)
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
#  Config generation
# ---------------------------------------------------------------------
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

cidr_of() { [[ $1 == *:* ]] && echo "$1/128" || echo "$1/32"; }

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/}
  s=${s//$'\r'/}
  printf '%s' "$s"
}

transport_uses_mux() {
  case "${1:-$TRANSPORT}" in
    raw|preconnect) return 1 ;;
    *) return 0 ;;
  esac
}

transport_uses_udp_carrier() {
  case "${1:-$TRANSPORT}" in
    kcp|kcp-fec|quic) return 0 ;;
    *) return 1 ;;
  esac
}

transport_label() {
  case "${1:-$TRANSPORT}" in
    mux)        echo "Mux (TCP)" ;;
    preconnect) echo "PreConnect / Fast-Pool (TCP)" ;;
    raw)        echo "Raw (1:1 plain TCP)" ;;
    kcp)        echo "KCP (UDP + Mux)" ;;
    kcp-fec)    echo "KCP + FEC (UDP + Mux)" ;;
    stripe)     echo "ConnectionStripe (${STRIPE_CONNS:-8}x TCP + Mux)" ;;
    halfduplex) echo "HalfDuplex (TCP upload + KCP download + Mux)" ;;
    bgp4)       echo "BGP4 (TCP camouflage + Mux)" ;;
    encryption) echo "Encryption (ChaCha20-Poly1305 TCP + Mux)" ;;
    reality)    echo "Reality v2 (TLS 1.3 camouflage + Mux)" ;;
    quic)       echo "QUIC v1 (TLS 1.3 UDP + Mux)" ;;
    *)          echo "${1:-unknown}" ;;
  esac
}

transport_index() {
  case "${1:-$TRANSPORT}" in
    mux)        echo 1 ;;
    preconnect) echo 2 ;;
    raw)        echo 3 ;;
    kcp)        echo 4 ;;
    kcp-fec)    echo 5 ;;
    stripe)     echo 6 ;;
    halfduplex) echo 7 ;;
    bgp4)       echo 8 ;;
    encryption) echo 9 ;;
    reality)    echo 10 ;;
    quic)       echo 11 ;;
    *)          echo 1 ;;
  esac
}

write_core_json() {
  local transport_mode="mux"
  if [[ ${1:-} == "--transport" ]]; then
    transport_mode=$2
    shift 2
  else
    transport_mode=${TRANSPORT:-mux}
  fi
  local files=("$@") list="" f splice_val=true
  [[ $transport_mode == halfduplex ]] && splice_val=false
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
  "dns": {},
  "misc": {
    "workers": ${WORKERS:-0},
    "ram-profile": "server",
    "mtu": 1500,
    "splice": $splice_val,
    "tcp-tune": true,
    "try-enabling-bbr": true,
    "libs-path": "libs/"
  },
  "configs": [ $list ]
}
EOF
}

mux_client_node_json() { # node_name next_node per_worker
  local name=$1 next=$2 per_worker=$3
  cat <<EOF
{ "name": "$name", "type": "MuxClient",
      "settings": {
        "mode": "fixed-connections-count",
        "per-worker-connections-count": $per_worker,
        "keepalive": true,
        "ping-interval": 15000,
        "tolerance-ms": 45000,
        "child-buffer-resume-threshold": 1048576
      }, "next": "$next" }
EOF
}

# Emits responder-side carrier node(s) ending WITHOUT a trailing comma.
# Next target receiving reconstructed byte stream is $target_node.
responder_carrier_nodes() { # t udn wl transport target_node
  local t=$1 udn=$2 wl=$3 tr=$4 target=$5
  local sec_esc sni_esc cert_esc key_esc stripe_max
  sec_esc=$(json_escape "${PROTO_SECRET:-ww_default_secret_key1}")
  sni_esc=$(json_escape "${REALITY_SNI:-www.microsoft.com}")
  cert_esc=$(json_escape "$WW_DIR/certs/quic.crt")
  key_esc=$(json_escape "$WW_DIR/certs/quic.key")
  stripe_max=$(( ${STRIPE_CONNS:-8} > 16 ? ${STRIPE_CONNS:-8} : 16 ))
  (( stripe_max > 32 )) && stripe_max=32

  case "$tr" in
    kcp)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": false, "kcp-nodelay": true, "kcp-interval-ms": 10, "kcp-resend": 2, "kcp-no-congestion-control": true, "send-mtu": 1400 }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t$wl }, "next": "kcp_s" }
EOF
      ;;
    kcp-fec)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": true, "fec-data-shards": 10, "fec-parity-shards": 3, "kcp-nodelay": true, "kcp-interval-ms": 10, "kcp-resend": 2, "kcp-no-congestion-control": true, "send-mtu": 1400 }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t$wl }, "next": "kcp_s" }
EOF
      ;;
    stripe)
      cat <<EOF
    { "name": "stripe_s", "type": "ConnectionStripeServer",
      "settings": { "max-connections": $stripe_max }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "stripe_s" }
EOF
      ;;
    halfduplex)
      cat <<EOF
    { "name": "hd_s_up", "type": "HalfDuplexServer",
      "settings": {}, "next": "$target" },
    { "name": "peer_in_up", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "hd_s_up" },
    { "name": "hd_s_dn", "type": "HalfDuplexServer",
      "settings": { "pair": "hd_s_up" } },
    { "name": "kcp_s_dn", "type": "KcpServer",
      "settings": { "fec": false, "kcp-nodelay": true, "kcp-interval-ms": 10, "kcp-resend": 2, "kcp-no-congestion-control": true, "send-mtu": 1400 }, "next": "hd_s_dn" },
    { "name": "peer_in_dn", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $udn$wl }, "next": "kcp_s_dn" }
EOF
      ;;
    bgp4)
      cat <<EOF
    { "name": "bgp_s", "type": "Bgp4Server",
      "settings": {}, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "bgp_s" }
EOF
      ;;
    encryption)
      cat <<EOF
    { "name": "enc_s", "type": "EncryptionServer",
      "settings": { "algorithm": "chacha20-poly1305", "password": "$sec_esc", "salt": "ww-tunnel", "kdf-iterations": 20000 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "enc_s" }
EOF
      ;;
    reality)
      cat <<EOF
    { "name": "visitor_site", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$sni_esc", "port": ${REALITY_PORT:-443} } },
    { "name": "reality_s", "type": "RealityServer",
      "settings": { "destination": "visitor_site", "password": "$sec_esc", "algorithm": "chacha20-poly1305", "sniffing-attempts": 8 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "reality_s" }
EOF
      ;;
    quic)
      cat <<EOF
    { "name": "quic_s", "type": "QuicServer",
      "settings": { "cert-file": "$cert_esc", "key-file": "$key_esc", "protocol": "h3" }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t$wl }, "next": "quic_s" }
EOF
      ;;
    *)
      cat <<EOF
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "$target" }
EOF
      ;;
  esac
}

# Emits initiator-side carrier node(s) ending WITHOUT a trailing comma.
# Entry node name is always "peer_tx".
initiator_carrier_nodes() { # peer_ip t udn transport
  local peer=$1 t=$2 udn=$3 tr=$4
  local sec_esc sni_esc quic_sni_esc sc
  sec_esc=$(json_escape "${PROTO_SECRET:-ww_default_secret_key1}")
  sni_esc=$(json_escape "${REALITY_SNI:-www.microsoft.com}")
  quic_sni_esc=$(json_escape "${QUIC_SNI:-quic.waterwall.local}")
  sc=${STRIPE_CONNS:-8}

  case "$tr" in
    kcp)
      cat <<EOF
    { "name": "peer_tx", "type": "KcpClient",
      "settings": { "fec": false, "kcp-nodelay": true, "kcp-interval-ms": 10, "kcp-resend": 2, "kcp-no-congestion-control": true, "send-mtu": 1400 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t } }
EOF
      ;;
    kcp-fec)
      cat <<EOF
    { "name": "peer_tx", "type": "KcpClient",
      "settings": { "fec": true, "fec-data-shards": 10, "fec-parity-shards": 3, "kcp-nodelay": true, "kcp-interval-ms": 10, "kcp-resend": 2, "kcp-no-congestion-control": true, "send-mtu": 1400 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t } }
EOF
      ;;
    stripe)
      cat <<EOF
    { "name": "peer_tx", "type": "ConnectionStripeClient",
      "settings": { "connections": $sc }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$peer", "port": $t } }
EOF
      ;;
    halfduplex)
      cat <<EOF
    { "name": "peer_tx", "type": "HalfDuplexClient",
      "settings": { "upload": "peer_sock_up", "download": "kcp_c_dn" } },
    { "name": "peer_sock_up", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$peer", "port": $t } },
    { "name": "kcp_c_dn", "type": "KcpClient",
      "settings": { "fec": false, "kcp-nodelay": true, "kcp-interval-ms": 10, "kcp-resend": 2, "kcp-no-congestion-control": true, "send-mtu": 1400 }, "next": "peer_sock_dn" },
    { "name": "peer_sock_dn", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $udn } }
EOF
      ;;
    bgp4)
      cat <<EOF
    { "name": "peer_tx", "type": "Bgp4Client",
      "settings": {}, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$peer", "port": $t } }
EOF
      ;;
    encryption)
      cat <<EOF
    { "name": "peer_tx", "type": "EncryptionClient",
      "settings": { "algorithm": "chacha20-poly1305", "password": "$sec_esc", "salt": "ww-tunnel", "kdf-iterations": 20000 }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$peer", "port": $t } }
EOF
      ;;
    reality)
      cat <<EOF
    { "name": "peer_tx", "type": "RealityClient",
      "settings": { "sni": "$sni_esc", "verify": true, "password": "$sec_esc", "algorithm": "chacha20-poly1305" }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$peer", "port": $t } }
EOF
      ;;
    quic)
      cat <<EOF
    { "name": "peer_tx", "type": "QuicClient",
      "settings": { "sni": "$quic_sni_esc", "verify": false, "protocol": "h3" }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "UdpConnector",
      "settings": { "address": "$peer", "port": $t } }
EOF
      ;;
    *)
      cat <<EOF
    { "name": "peer_tx", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$peer", "port": $t } }
EOF
      ;;
  esac
}

# --- Consolidated / Smart TCP configs (Reverse & Direct) ---------------
cfg_rev_server_tcp_smart() { # tag tunnel_port peer_ip transport use_mux use_header udn ports...
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 udn=$7; shift 7
  local port_expr wl="" user_next="bridge2"
  port_expr=$(json_port_expr "$@")
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"

  local hdr_node=""
  if (( use_hdr )); then
    user_next="hdr_c"
    hdr_node="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"bridge2\" },"$'\n'
  fi

  local mux_node="" rev_entry="reverse_server"
  if (( use_mux )); then
    rev_entry="mux_s"
    mux_node="    { \"name\": \"mux_s\", \"type\": \"MuxServer\", \"settings\": {}, \"next\": \"reverse_server\" },"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(responder_carrier_nodes "$t" "$udn" "$wl" "$tr" "$rev_entry")

  cat <<EOF
{
  "name": "iran_reverse_tcp_$tag",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true }, "next": "$user_next" },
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
  local out_port bridge1_next="core_out" hdr_node="" rev_next="peer_tx" mux_node="" min_u=$MIN_UNUSED

  [[ $tr == preconnect ]] && (( min_u < 16 )) && min_u=16

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"core_out\" },"$'\n'
  else
    out_port="$single_p"
  fi

  if (( use_mux )); then
    rev_next="mux_c"
    mux_node="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns"),"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$iran" "$t" "$udn" "$tr")

  cat <<EOF
{
  "name": "kharej_reverse_tcp_$tag",
  "nodes": [
    { "name": "core_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port } },
${hdr_node}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $min_u }, "next": "$rev_next" },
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
    mid_nodes+="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns"),"$'\n'
  elif [[ $tr == preconnect ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 4, \"unused-timeout-ms\": 25000 }, \"next\": \"peer_tx\" },"$'\n'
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
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true }, "next": "$user_next" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_client_tcp_smart() { # tag tunnel_port iran_ip_opt transport use_mux use_header single_port udn
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 single_p=$7 udn=$8
  local wl="" out_port="\"dest_context->port\"" after_engine="core_out" mid_nodes="" target="core_out"
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"
  (( use_hdr )) || out_port="$single_p"

  if (( use_hdr )); then
    after_engine="hdr_s"
    mid_nodes="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"core_out\" },"$'\n'
  fi

  if (( use_mux )); then
    target="mux_s"
    mid_nodes+="    { \"name\": \"mux_s\", \"type\": \"MuxServer\", \"settings\": {}, \"next\": \"$after_engine\" },"$'\n'
  elif [[ $tr == preconnect ]]; then
    target="pre_s"
    mid_nodes+="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 60000 }, \"next\": \"$after_engine\" },"$'\n'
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
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port } },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

# --- Reverse UDP (UdpOverTcp + Reverse + selected carrier) -----------
cfg_rev_server_udp_smart() { # tag tunnel_port peer_ip transport use_mux use_header udn ports...
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 udn=$7; shift 7
  local port_expr wl="" u2t_next="bridge2" hdr_node="" mux_node="" rev_entry="reverse_server"
  port_expr=$(json_port_expr "$@")
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"

  if (( use_hdr )); then
    u2t_next="hdr_c"
    hdr_node="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"bridge2\" },"$'\n'
  fi
  if (( use_mux )); then
    rev_entry="mux_s"
    mux_node="    { \"name\": \"mux_s\", \"type\": \"MuxServer\", \"settings\": {}, \"next\": \"reverse_server\" },"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(responder_carrier_nodes "$t" "$udn" "$wl" "$tr" "$rev_entry")

  cat <<EOF
{
  "name": "iran_reverse_udp_$tag",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr }, "next": "udp_over_tcp" },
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

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"udp_over_tcp\" },"$'\n'
  fi
  if (( use_mux )); then
    rev_next="mux_c"
    mux_node="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns"),"$'\n'
  fi

  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$iran" "$t" "$udn" "$tr")

  cat <<EOF
{
  "name": "kharej_reverse_udp_$tag",
  "nodes": [
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $out_port } },
    { "name": "udp_over_tcp", "type": "UdpOverTcpServer", "settings": {}, "next": "core_out_udp" },
${hdr_node}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $min_udp }, "next": "$rev_next" },
${mux_node}${carrier_nodes}
  ]
}
EOF
}

# --- Direct UDP (always native UDP, 0 handshake & 0 HOL) -------------
cfg_dir_server_udp() {
  local p=$1 t=$2 kh=$3
  cat <<EOF
{
  "name": "iran_direct_udp_$p",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $p }, "next": "kharej_out_udp" },
    { "name": "kharej_out_udp", "type": "UdpConnector",
      "settings": { "address": "$kh", "port": $t } }
  ]
}
EOF
}

cfg_dir_client_udp() {
  local p=$1 t=$2 peer=$3 wl=""
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"
  cat <<EOF
{
  "name": "kharej_direct_udp_$p",
  "nodes": [
    { "name": "iran_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t$wl }, "next": "core_out_udp" },
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $p } }
  ]
}
EOF
}

# generate_configs ROLE MODE UDP BASE PEER_IP [TRANSPORT] (uses global PORTS)
generate_configs() {
  local role=$1 mode=$2 udp=$3 base=$4 peer=$5 transport=${6:-${TRANSPORT:-mux}}
  local mux_conns; mux_conns=$(compute_mux_conns)
  local use_mux=0
  if transport_uses_mux "$transport"; then
    use_mux=1
    [[ $transport == stripe ]] && mux_conns=1
  fi

  if ipv6_supported; then
    LISTEN_ADDR="::"
    IPV6=1
  else
    LISTEN_ADDR="0.0.0.0"
    IPV6=0
    warn "IPv6 is not available on this kernel; public listeners stay IPv4-only (0.0.0.0)."
  fi
  rm -f "$WW_DIR"/config_*.json

  local files=() consolidated=() low_ports=() i=0 low_idx=0 p t utp hd_dn hd_udp_dn f
  for p in "${PORTS[@]}"; do
    i=$((i + 1))
    t=$((base + i))
    if [[ $transport == raw ]] || (( p < 10 )); then
      if [[ $transport == raw ]]; then
        hd_dn=0; hd_udp_dn=0
      else
        low_idx=$((low_idx + 1))
        hd_dn=$((base + 450 + low_idx))
        hd_udp_dn=$((base + 950 + low_idx))
      fi
      low_ports+=("$p:$t:$((base + 500 + i)):$hd_dn:$hd_udp_dn")
    else
      consolidated+=("$p")
    fi
  done

  # 1) Consolidated TCP (>=10) with active outer transport
  if (( ${#consolidated[@]} > 0 )); then
    local use_hdr=0 single_p=0
    (( ${#consolidated[@]} > 1 )) && use_hdr=1 || single_p=${consolidated[0]}
    f="config_tcp_tunnel.json"
    case "$role-$mode" in
      server-reverse) cfg_rev_server_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_mux" "$use_hdr" "$((base + 450))" "${consolidated[@]}" ;;
      client-reverse) cfg_rev_client_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$mux_conns" "$((base + 450))" ;;
      server-direct)  cfg_dir_server_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_mux" "$use_hdr" "$mux_conns" "$((base + 450))" "${consolidated[@]}" ;;
      client-direct)  cfg_dir_client_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$((base + 450))" ;;
    esac > "$WW_DIR/$f"
    files+=("$f")

    if [[ $udp == 1 && $mode == reverse ]]; then
      f="config_udp_tunnel.json"
      case "$role" in
        server) cfg_rev_server_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$((base + 950))" "${consolidated[@]}" ;;
        client) cfg_rev_client_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$mux_conns" "$((base + 950))" ;;
      esac > "$WW_DIR/$f"
      files+=("$f")
    fi
  fi

  # 2) Individual per-port configs (Raw mode or ports < 10 bypassing HeaderClient/Server)
  local entry low_tr
  low_tr="$transport"
  for entry in "${low_ports[@]}"; do
    IFS=':' read -r p t utp hd_dn hd_udp_dn <<< "$entry"
    f="config_tcp_$p.json"
    case "$role-$mode" in
      server-reverse) cfg_rev_server_tcp_smart "$p" "$t" "$peer" "$low_tr" 0 0 "$hd_dn" "$p" ;;
      client-reverse) cfg_rev_client_tcp_smart "$p" "$t" "$peer" "$low_tr" 0 0 "$p" "$mux_conns" "$hd_dn" ;;
      server-direct)  cfg_dir_server_tcp_smart "$p" "$t" "$peer" "$low_tr" 0 0 "$mux_conns" "$hd_dn" "$p" ;;
      client-direct)  cfg_dir_client_tcp_smart "$p" "$t" "$peer" "$low_tr" 0 0 "$p" "$hd_dn" ;;
    esac > "$WW_DIR/$f"
    files+=("$f")

    if [[ $udp == 1 && $mode == reverse ]]; then
      f="config_udp_$p.json"
      case "$role" in
        server) cfg_rev_server_udp_smart "$p" "$utp" "$peer" "$low_tr" 0 0 "$hd_udp_dn" "$p" ;;
        client) cfg_rev_client_udp_smart "$p" "$utp" "$peer" "$low_tr" 0 0 "$p" "$mux_conns" "$hd_udp_dn" ;;
      esac > "$WW_DIR/$f"
      files+=("$f")
    fi
  done

  # 3) Direct UDP is always native per-port UDP for 0 HOL & 0 TCP-over-TCP overhead
  if [[ $udp == 1 && $mode == direct ]]; then
    i=0
    for p in "${PORTS[@]}"; do
      i=$((i + 1))
      t=$((base + i))
      f="config_udp_$p.json"
      case "$role" in
        server) cfg_dir_server_udp "$p" "$t" "$peer" ;;
        client) cfg_dir_client_udp "$p" "$t" "$peer" ;;
      esac > "$WW_DIR/$f"
      files+=("$f")
    done
  fi

  write_core_json --transport "$transport" "${files[@]}"
}

# ---------------------------------------------------------------------
#  systemd + firewall
# ---------------------------------------------------------------------
create_service() {
  local extra_service=""
  if nice -n -10 true >/dev/null 2>&1; then
    extra_service=$'Nice=-10\nIOSchedulingClass=best-effort\nIOSchedulingPriority=0'
  fi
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
${extra_service}

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
  systemctl restart "$SERVICE_NAME"
}

open_firewall() { # proto port...
  local proto=$1; shift
  (( $# > 0 )) || return 0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    for p in "$@"; do ufw allow "$p/$proto" >/dev/null 2>&1; done
    info "ufw: opened $proto ports: $(format_ports_preview "$@")"
  elif command -v firewall-cmd >/dev/null 2>&1 && [[ $(firewall-cmd --state 2>/dev/null) == running ]]; then
    for p in "$@"; do firewall-cmd --permanent --add-port="$p/$proto" >/dev/null 2>&1; done
    firewall-cmd --reload >/dev/null 2>&1 || true
    info "firewalld: opened $proto ports: $(format_ports_preview "$@")"
  fi
}

check_ufw_ipv6() {
  [[ $IPV6 == 1 ]] || return 0
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    if grep -q '^IPV6=no' /etc/default/ufw 2>/dev/null; then
      warn "ufw has IPv6 disabled (IPV6=no in /etc/default/ufw)."
      warn "Set IPV6=yes there and run 'ufw reload', or IPv6 clients won't reach the opened ports."
    fi
  fi
}

tune_sysctl() {
  # Load BBR only if kernel supports the module (avoid systemd-modules-load boot failures)
  if modprobe tcp_bbr 2>/dev/null || modinfo tcp_bbr >/dev/null 2>&1; then
    echo tcp_bbr > /etc/modules-load.d/waterwall-bbr.conf
  else
    rm -f /etc/modules-load.d/waterwall-bbr.conf
  fi
  cat > /etc/sysctl.d/99-waterwall.conf <<'EOF'
# ---- WaterWall speed tuning ----
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
# high max buffers with safe per-socket defaults so Linux autotuning scales without OOM
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.ipv4.tcp_rmem = 4096 262144 67108864
net.ipv4.tcp_wmem = 4096 262144 67108864
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.netdev_max_backlog = 65536
# let a socket bound to :: also accept IPv4 clients (dual-stack)
net.ipv6.bindv6only = 0
# fixes stalls caused by broken PMTU / MTU black holes on the route
net.ipv4.tcp_mtu_probing = 1
# do not drop speed after short idle periods
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
# many concurrent connections
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.ip_local_port_range = 10240 65000
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
fs.file-max = 2097152
EOF
  sysctl -p /etc/sysctl.d/99-waterwall.conf >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
  if [[ $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null) == bbr ]]; then
    ok "Speed tuning applied (BBR active)."
  else
    warn "Speed tuning applied, but BBR is not supported by this kernel."
  fi
}

ensure_quic_cert() {
  local role=$1 mode=$2 tr=$3
  [[ $tr == quic ]] || return 0
  # Only responder runs QuicServer (server-reverse or client-direct)
  [[ "$role-$mode" == "server-reverse" || "$role-$mode" == "client-direct" ]] || return 0
  mkdir -p "$WW_DIR/certs"
  if [[ -s $WW_DIR/certs/quic.crt && -s $WW_DIR/certs/quic.key ]]; then
    return 0
  fi
  if ! command -v openssl >/dev/null 2>&1; then
    info "Installing openssl for QUIC self-signed certificate..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -y >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y openssl >/dev/null 2>&1
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y openssl >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
      yum install -y openssl >/dev/null 2>&1
    fi
  fi
  command -v openssl >/dev/null 2>&1 || { err "openssl is required for QUIC self-signed cert generation."; return 1; }
  local sni=${QUIC_SNI:-quic.waterwall.local}
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$WW_DIR/certs/quic.key" -out "$WW_DIR/certs/quic.crt" \
    -days 3650 -subj "/CN=$sni" >/dev/null 2>&1 || { err "Failed to generate QUIC certificate."; return 1; }
  chmod 600 "$WW_DIR/certs/quic.key" 2>/dev/null || true
  ok "QUIC self-signed TLS certificate ready ($WW_DIR/certs/quic.crt)."
}

apply_firewall_rules() {
  local role=$1 mode=$2 udp=$3
  compute_tunnel_ports "$BASE" "$udp" "$mode" "$TRANSPORT"
  if [[ $role == server ]]; then
    open_firewall tcp "${PORTS[@]}"
    [[ $udp == 1 ]] && open_firewall udp "${PORTS[@]}"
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
  if [[ -z ${TRANSPORT:-} ]]; then
    warn "Existing config uses legacy Raw mode (no Mux)."
    if ask_yn "Upgrade transport to Mux (much faster browsing & connection reuse; run Optimize on BOTH servers)?" y; then
      TRANSPORT=mux
    else
      TRANSPORT=raw
    fi
  fi
  ensure_quic_cert "$ROLE" "$MODE" "$TRANSPORT" || return
  generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state "$ROLE"
  tune_sysctl
  apply_firewall_rules "$ROLE" "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  sleep 2
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "Tunnel restarted with optimized settings (protocol: $(transport_label "$TRANSPORT"))."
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
  echo -e " Role             : ${GREEN}$ROLE${NC} ($MODE)"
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

  ensure_quic_cert "$ROLE" "$MODE" "$TRANSPORT" || return
  generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state "$ROLE"
  tune_sysctl
  apply_firewall_rules "$ROLE" "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  sleep 2
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "Protocol switched: $old_tr -> $TRANSPORT ($(transport_label "$TRANSPORT"))."
  else
    err "Service did not start -> journalctl -u $SERVICE_NAME -n 50"
  fi
  if [[ $TRANSPORT == encryption || $TRANSPORT == reality ]]; then
    info "Shared password: $PROTO_SECRET"
    [[ $TRANSPORT == reality ]] && info "Reality SNI: $REALITY_SNI"
  fi
  warn "IMPORTANT: Run 'Change Tunnel Protocol' on the OTHER server with the exact same protocol${PROTO_SECRET:+ and password}!"
}

# ---------------------------------------------------------------------
#  Install flow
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

choose_transport() { # [default_choice]
  local def=${1:-1}
  echo
  echo -e "${BOLD}Tunnel protocol / transport ($MODE mode):${NC}"
  echo "   1) Mux              (Persistent warm TCP pool, fastest browsing & single port) [recommended]"
  if [[ $MODE == direct ]]; then
    echo "   2) PreConnect       (Pre-warmed 1:1 sockets per user, zero HOL blocking; client-speaks-first)"
  else
    echo "   2) PreConnect Pool  (Dedicated pre-warmed sockets MIN_UNUSED>=16, zero Mux HOL blocking)"
  fi
  echo "   3) Raw              (1:1 plain TCP, supports server-speaks-first like SMTP/DB)"
  echo "   4) KCP              (Fast reliable UDP with nodelay; bypasses TCP throttling/jitter)"
  echo "   5) KCP + FEC        (UDP + Reed-Solomon FEC; recovers ~20% packet loss automatically)"
  echo "   6) ConnectionStripe (Stripes across N parallel TCP sockets; beats per-conn speed caps)"
  echo "   7) HalfDuplex       (Split TCP upload + KCP/UDP download; beats asymmetric shaping)"
  echo "   8) BGP4             (BGP-like TCP framing camouflage; zero certs/keys)"
  echo "   9) Encryption       (Fast ChaCha20-Poly1305 AEAD TLS-like records; shared password)"
  echo "  10) Reality v2       (TLS 1.3 handshake camouflage + AEAD encryption; shared SNI & password)"
  echo "  11) QUIC v1          (Encrypted TLS 1.3 over UDP via Google QUICHE; auto self-signed cert)"
  local c; read -rp "Select [$def]: " c
  case "${c:-$def}" in
    2)  TRANSPORT=preconnect ;;
    3)  TRANSPORT=raw ;;
    4)  TRANSPORT=kcp ;;
    5)  TRANSPORT=kcp-fec ;;
    6)  TRANSPORT=stripe ;;
    7)  TRANSPORT=halfduplex ;;
    8)  TRANSPORT=bgp4 ;;
    9)  TRANSPORT=encryption ;;
    10) TRANSPORT=reality ;;
    11) TRANSPORT=quic ;;
    *)  TRANSPORT=mux ;;
  esac
}

gen_random_secret() {
  local s=""
  if [[ -r /dev/urandom ]]; then
    s=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c 20)
  fi
  [[ -n $s ]] || s="WaterWallSecret$(date +%s)"
  printf '%s' "${s:0:24}"
}

configure_transport_params() { # role mode transport
  local role=${1:-$ROLE} mode=${2:-$MODE} tr=${3:-$TRANSPORT}
  case "$tr" in
    stripe)
      while true; do
        ask "Parallel TCP connections per carrier (2-32)" "${STRIPE_CONNS:-8}"
        if [[ $REPLY =~ ^[0-9]+$ ]] && (( 10#$REPLY >= 2 && 10#$REPLY <= 32 )); then
          STRIPE_CONNS=$((10#$REPLY))
          break
        fi
        err "Enter an integer between 2 and 32."
      done
      ;;
    encryption|reality)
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
    quic)
      while true; do
        ask "QUIC SNI label (must match on both servers)" "${QUIC_SNI:-quic.waterwall.local}"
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
  [[ $UDP == 1 && $MODE == reverse ]] && extra=500
  [[ $TRANSPORT == halfduplex ]] && extra=$(( UDP == 1 && MODE == reverse ? 960 : 460 ))
  local hint="TCP uses BASE"
  if transport_uses_udp_carrier "$TRANSPORT"; then
    hint="UDP carrier uses BASE"
  elif [[ $TRANSPORT == halfduplex ]]; then
    hint="TCP BASE + UDP BASE+450"
  elif [[ $TRANSPORT == raw ]]; then
    hint="port #i uses BASE+i"
  fi
  [[ $UDP == 1 && $MODE == reverse ]] && hint+=", user-UDP +500"
  [[ $UDP == 1 && $MODE == direct ]] && hint+=", user-UDP BASE+i"
  while true; do
    ask "Tunnel base port ($hint)" "${1:-20000}"
    if valid_port "$REPLY"; then
      max_needed=$((10#$REPLY + (n > extra ? n : extra) + (UDP == 1 && MODE == reverse && TRANSPORT != halfduplex ? n : 0)))
      (( max_needed < 10#$REPLY + n )) && max_needed=$((10#$REPLY + n))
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
  local now ports_csv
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
    printf 'STRIPE_CONNS=%q\n' "${STRIPE_CONNS:-8}"
    printf 'PROTO_SECRET=%q\n' "${PROTO_SECRET:-}"
    printf 'REALITY_SNI=%q\n' "${REALITY_SNI:-www.microsoft.com}"
    printf 'REALITY_PORT=%q\n' "${REALITY_PORT:-443}"
    printf 'QUIC_SNI=%q\n' "${QUIC_SNI:-quic.waterwall.local}"
    printf 'INSTALLED=%q\n' "$now"
  } > "$STATE_FILE"
}

load_state() {
  unset ROLE MODE TRANSPORT UDP BASE PEER PORTS IPV6 MIN_UNUSED MUX_CONNS WORKERS STRIPE_CONNS PROTO_SECRET REALITY_SNI REALITY_PORT QUIC_SNI INSTALLED
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  MIN_UNUSED="${MIN_UNUSED:-8}"
  WORKERS="${WORKERS:-0}"
  STRIPE_CONNS="${STRIPE_CONNS:-8}"
  REALITY_SNI="${REALITY_SNI:-www.microsoft.com}"
  REALITY_PORT="${REALITY_PORT:-443}"
  QUIC_SNI="${QUIC_SNI:-quic.waterwall.local}"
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

install_server() {
  clear; echo -e "${BOLD}=== Install SERVER (Iran) ===${NC}"
  confirm_overwrite_if_installed || return
  choose_mode
  choose_transport
  configure_transport_params server "$MODE" "$TRANSPORT"
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port 20000

  if [[ $MODE == reverse ]]; then
    read_ip "Kharej server IP (for whitelist, empty = allow all)" 1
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

  install_common_core || return
  ensure_quic_cert server "$MODE" "$TRANSPORT" || return
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  generate_configs server "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state server
  tune_sysctl
  apply_firewall_rules server "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  print_summary server
}

install_client() {
  clear; echo -e "${BOLD}=== Install CLIENT (Kharej) ===${NC}"
  confirm_overwrite_if_installed || return
  choose_mode
  choose_transport
  configure_transport_params client "$MODE" "$TRANSPORT"
  echo
  warn "Use EXACTLY the same mode, protocol, secret/SNI (if any), ports (same order if Raw), UDP option and base port as the Iran server."
  read_ports
  UDP=0; ask_yn "Forward UDP on these ports too?" y && UDP=1
  read_base_port 20000

  if [[ $MODE == reverse ]]; then
    read_ip "Iran server IP" 0
  else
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
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  generate_configs client "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state client
  tune_sysctl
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
  echo -e " Protocol     : $(transport_label "$TRANSPORT")"
  echo -e " Ports        : $(format_ports_preview "${PORTS[@]}")"
  echo -e " UDP          : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo -e " IPv6         : $( [[ $IPV6 == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available on this kernel')"
  echo -e " Base port    : $BASE"
  (( ${#TUNNEL_CARRIER_TCP[@]} > 0 )) && echo -e " Tunnel TCP   : $(format_ports_preview "${TUNNEL_CARRIER_TCP[@]}")"
  (( ${#TUNNEL_CARRIER_UDP[@]} > 0 )) && echo -e " Tunnel UDP   : $(format_ports_preview "${TUNNEL_CARRIER_UDP[@]}")"
  if transport_uses_mux "$TRANSPORT"; then
    local mc; mc=$(compute_mux_conns); [[ $TRANSPORT == stripe ]] && mc=1
    echo -e " Mux pool     : $mc carrier(s)/worker x $(cpu_count) core(s)"
  fi
  [[ $TRANSPORT == encryption || $TRANSPORT == reality ]] && echo -e " Secret       : $PROTO_SECRET"
  [[ $TRANSPORT == reality ]] && echo -e " Reality SNI  : $REALITY_SNI"
  [[ $TRANSPORT == quic ]]    && echo -e " QUIC SNI     : $QUIC_SNI"
  echo -e " Peer IP      : ${PEER:-any}"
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
  load_state
  echo " Role      : $ROLE"
  echo " Mode      : $MODE"
  echo " Protocol  : $(transport_label "${TRANSPORT:-raw}")"
  echo " Ports     : $PORTS"
  echo " UDP       : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo " IPv6      : $( [[ ${IPV6:-0} == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available / not recorded (run Optimize to refresh)')"
  echo " Base port : $BASE"
  if transport_uses_mux "${TRANSPORT:-raw}"; then
    local mc; mc=$(compute_mux_conns); [[ ${TRANSPORT:-raw} == stripe ]] && mc=1
    echo " Mux pool  : $mc carrier(s)/worker x $(cpu_count) core(s)"
  fi
  [[ ${TRANSPORT:-raw} == reality ]] && echo " SNI       : ${REALITY_SNI:-www.microsoft.com}"
  [[ ${TRANSPORT:-raw} == quic ]]    && echo " QUIC SNI  : ${QUIC_SNI:-quic.waterwall.local}"
  echo " Peer IP   : ${PEER:-any}"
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
  systemctl stop "$SERVICE_NAME" 2>/dev/null
  systemctl disable "$SERVICE_NAME" >/dev/null 2>&1
  rm -f "$SERVICE_FILE"
  systemctl daemon-reload
  rm -rf "$WW_DIR"
  rm -f /etc/sysctl.d/99-waterwall.conf /etc/modules-load.d/waterwall-bbr.conf
  sysctl --system >/dev/null 2>&1 || true
  ok "Tunnel removed and WaterWall uninstalled."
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
    echo -e "${CYAN}╔══════════════════════════════════════════╗${NC}"
    echo -e "${CYAN}║${NC}${BOLD}        WaterWall Tunnel Manager          ${NC}${CYAN}║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════╝${NC}"
    echo -e "  Tunnel: $st"
    echo
    echo "  1) Install Server  (Iran)"
    echo "  2) Install Client  (Kharej)"
    echo "  3) Status"
    echo "  4) Remove & Uninstall Tunnel"
    echo "  5) Optimize Existing Tunnel (speed fix, no reinstall)"
    echo "  6) Change Tunnel Protocol / Transport (no reinstall)"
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
```
