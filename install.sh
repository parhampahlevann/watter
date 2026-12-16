#!/usr/bin/env bash
# =====================================================================
#  WaterWall Tunnel Manager (Pro Edition + BBRv3)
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
    apt-get update -y >/dev/null 2>&1 || warn "apt-get update returned non-zero; continuing..."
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

# ---------------------------------------------------------------------
#  BBRv3 Detection & CPU psABI Level Helpers
# ---------------------------------------------------------------------
detect_bbr_version() {
  local cc ver krel
  cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
  krel=$(uname -r 2>/dev/null || echo "")

  if [[ $cc == "bbr3" ]]; then
    echo "BBRv3 (bbr3)"
    return 0
  fi

  if [[ $cc == "bbr" ]]; then
    ver=$(modinfo -F version tcp_bbr 2>/dev/null || cat /sys/module/tcp_bbr/version 2>/dev/null || true)
    if [[ $ver == 3* ]]; then
      echo "BBRv3 (mod v${ver})"
    elif [[ $krel == *xanmod* || $krel == *bbrv3* || $krel == *bbr3* ]]; then
      echo "BBRv3 (XanMod ${krel})"
    else
      echo "BBRv1 (stock ${krel})"
    fi
    return 0
  fi

  echo "${cc} (${krel})"
}

# Pure-local x86-64 psABI level detector (returns 1, 2, or 3; v4 maps to v3 for XanMod)
detect_x86_64_level() {
  local flags f ok_l2=1 ok_l3=1
  flags=$(awk -F: '/^flags[[:space:]]*:/ {print $2; exit}' /proc/cpuinfo 2>/dev/null)
  [[ -n $flags ]] || { echo 1; return; }

  for f in cx16 lahf_lm popcnt sse4_1 sse4_2 ssse3; do
    [[ " $flags " == *" $f "* ]] || { ok_l2=0; break; }
  done
  if (( ! ok_l2 )); then
    echo 1
    return
  fi

  for f in avx avx2 bmi1 bmi2 f16c fma movbe xsave; do
    [[ " $flags " == *" $f "* ]] || { ok_l3=0; break; }
  done
  if (( ok_l3 )) && [[ " $flags " == *" abm "* || " $flags " == *" lzcnt "* ]]; then
    echo 3
  else
    echo 2
  fi
}

compute_mux_conns() {
  if [[ -n ${MUX_CONNS:-} && ${MUX_CONNS} =~ ^[1-9][0-9]*$ ]]; then
    echo "$MUX_CONNS"
    return
  fi
  local cpus
  cpus=$(cpu_count)
  if   (( cpus <= 1 )); then echo 8
  elif (( cpus == 2 )); then echo 6
  elif (( cpus <= 4 )); then echo 4
  elif (( cpus <= 8 )); then echo 3
  else echo 2
  fi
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

transport_uses_credit_mux() {
  case "${1:-$TRANSPORT}" in
    mux-credit|mux-rotate|quic|halfduplex-quic) return 0 ;;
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
    quic|kcp-tls|stripe-tls|halfduplex-quic|tls|tls-frag|wss|http2|http-split|rtmps) return 0 ;;
    *) return 1 ;;
  esac
}

transport_label() {
  case "${1:-$TRANSPORT}" in
    mux)             echo "Mux (Reactive TCP Pool + Splice)" ;;
    mux-credit)      echo "Credit Mux (Adaptive Window + Anti-Stall)" ;;
    mux-rotate)      echo "Mux Rotate (20s Timer + Credit)" ;;
    tcp)             echo "Plain Fast TCP (0-RTT PreConnect + Unencrypted + Splice)" ;;
    preconnect)      echo "PreConnect Fast-Pool (1:1 warm TCP)" ;;
    raw)             echo "Raw (1:1 plain TCP + native UDP)" ;;
    keepalive)       echo "KeepAlive TCP (1:1 + 10s Dead-Link Watchdog)" ;;
    fisher)          echo "ConnectionFisher (Races ${FISHER_TRIES:-3}x TCP + Mux)" ;;
    kcp)             echo "KCP (Uncapped Window + No-Collapse + Mux)" ;;
    kcp-fec)         echo "KCP + FEC (Reed-Solomon ${FEC_DATA:-10}/${FEC_PARITY:-3} + Mux)" ;;
    kcp-obfs)        echo "KCP + XOR Obfs (Anti-UDP DPI + Mux)" ;;
    kcp-tls)         echo "KCP + TLS 1.3 (Encrypted UDP + Mux)" ;;
    gns)             echo "GNS (Valve AES-256-GCM UDP Uncapped + Mux)" ;;
    gns-obfs)        echo "GNS + XOR Obfs (Anti-0-Pad DPI Uncapped + Mux)" ;;
    enet)            echo "ENet (Reliable UDP 1.3 Uncapped + Mux)" ;;
    quic)            echo "QUIC v1 (TLS 1.3 + BBRv2 UDP + Credit Mux)" ;;
    stripe)          echo "ConnectionStripe (${STRIPE_CONNS:-8}x TCP + Mux)" ;;
    stripe-tls)      echo "ConnectionStripe + TLS 1.3 (${STRIPE_CONNS:-8}x TLS + Mux)" ;;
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
    http2)           echo "HTTP/2 + TLS 1.3 (h2 Chrome Uncapped + Mux)" ;;
    http-split)      echo "HTTP/1.1 Split + TLS 1.3 (POST+GET + Mux)" ;;
    rtmp)            echo "RTMP (Media Stream + Mux)" ;;
    rtmps)           echo "RTMPS (RTMP + TLS 1.3 + Mux)" ;;
    reality)         echo "Reality v2 (Cover-Site TLS 1.3 + AEAD + Mux)" ;;
    *)               echo "${1:-unknown}" ;;
  esac
}

transport_index() {
  case "${1:-$TRANSPORT}" in
    mux)             echo 1 ;;
    mux-credit)      echo 2 ;;
    mux-rotate)      echo 3 ;;
    tcp)             echo 4 ;;
    preconnect)      echo 5 ;;
    raw)             echo 6 ;;
    keepalive)       echo 7 ;;
    fisher)          echo 8 ;;
    kcp)             echo 9 ;;
    kcp-fec)         echo 10 ;;
    kcp-obfs)        echo 11 ;;
    kcp-tls)         echo 12 ;;
    gns)             echo 13 ;;
    gns-obfs)        echo 14 ;;
    enet)            echo 15 ;;
    quic)            echo 16 ;;
    stripe)          echo 17 ;;
    stripe-tls)      echo 18 ;;
    halfduplex)      echo 19 ;;
    halfduplex-quic) echo 20 ;;
    bgp4)            echo 21 ;;
    obfs)            echo 22 ;;
    encryption)      echo 23 ;;
    encryption-aes)  echo 24 ;;
    tls)             echo 25 ;;
    tls-frag)        echo 26 ;;
    ws)              echo 27 ;;
    wss)             echo 28 ;;
    http2)           echo 29 ;;
    http-split)      echo 30 ;;
    rtmp)            echo 31 ;;
    rtmps)           echo 32 ;;
    reality)         echo 33 ;;
    *)               echo 1 ;;
  esac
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
  workers_val=${workers_override:-${WORKERS:-0}}
  [[ ${IPV6:-1} == 0 ]] && dns_strat="only-ipv4"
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

mux_client_node_json() { # node_name next_node per_worker [transport]
  local name=$1 next=$2 per_worker=$3 tr=${4:-${TRANSPORT:-mux}}
  local mode_fields flow_fields=""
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
  fi
  cat <<EOF
{ "name": "$name", "type": "MuxClient",
      "settings": {
        $mode_fields
        $flow_fields
        "keepalive": true,
        "ping-interval": 5000,
        "tolerance-ms": 15000,
        "child-buffer-resume-threshold": 4194304,
        "parent-write-buffer-pause-threshold": 134217728,
        "parent-write-buffer-resume-threshold": 16777216,
        "parent-write-buffer-limit": 536870912
      }, "next": "$next" }
EOF
}

mux_server_node_json() { # node_name next_node [transport]
  local name=$1 next=$2 tr=${3:-${TRANSPORT:-mux}}
  local flow_fields=""
  if transport_uses_credit_mux "$tr"; then
    flow_fields='"flow-control": "credit",
        "adaptive-window": true,'
  fi
  cat <<EOF
{ "name": "$name", "type": "MuxServer",
      "settings": {
        $flow_fields
        "keepalive": true,
        "parent-write-buffer-pause-threshold": 134217728,
        "parent-write-buffer-resume-threshold": 16777216,
        "parent-write-buffer-limit": 536870912
      }, "next": "$next" }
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
  local tcp_buf="\"nodelay\": true, \"large-send-buffer\": $large_buf, \"large-recv-buffer\": $large_buf"
  local udp_buf="\"large-send-buffer\": $large_buf, \"large-recv-buffer\": $large_buf"
  # Uncapped high-BDP KCP: 8192 window (~10.5 MiB in-flight/session), instant ACK, no cwnd collapse on upload jitter, 1360 MTU
  local kcp_opt='"kcp-nodelay": true, "kcp-interval-ms": 10, "kcp-resend": 2, "kcp-no-congestion-control": true, "kcp-send-window": 8192, "kcp-recv-window": 8192, "kcp-initial-cwnd": 2048, "kcp-rx-minrto-ms": 50, "kcp-ack-batch": 1, "kcp-send-buffer-limit": 0, "send-mtu": 1360'
  local gns_opt="\"send-mtu\": 1360, \"send-rate\": ${GNS_RATE:-104857600}, \"nagle-time-us\": 500, \"send-buffer-limit\": 8388608, \"receive-buffer-limit\": 33554432, \"carrier-queue-limit\": 8192"
  local enet_opt='"send-mtu": 1360, "incoming-bandwidth": 0, "outgoing-bandwidth": 0, "send-buffer-limit": 16777216, "receive-buffer-limit": 33554432, "carrier-queue-limit": 8192'
  local quic_opt="\"cert-file\": \"$cert_esc\", \"key-file\": \"$key_esc\", \"protocol\": \"h3\", \"max-packet-size\": 1350, \"receive-window-bytes\": 16777216, \"max-buffered-bytes\": 67108864, \"max-buffered-buffers\": 8192, \"idle-timeout-ms\": 60000"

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
      "settings": { "fec": false, $kcp_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    kcp-fec)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": true, "fec-data-shards": ${FEC_DATA:-10}, "fec-parity-shards": ${FEC_PARITY:-3}, $kcp_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    kcp-obfs)
      cat <<EOF
    { "name": "kcp_s", "type": "KcpServer",
      "settings": { "fec": false, $kcp_opt }, "next": "$target" },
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
      "settings": { "fec": false, $kcp_opt }, "next": "tls_s" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "kcp_s" }
EOF
      ;;
    gns)
      cat <<EOF
    { "name": "gns_s", "type": "GnsServer",
      "settings": { $gns_opt }, "next": "$target" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "gns_s" }
EOF
      ;;
    gns-obfs)
      cat <<EOF
    { "name": "gns_s", "type": "GnsServer",
      "settings": { $gns_opt }, "next": "$target" },
    { "name": "obf_s", "type": "ObfuscatorServer",
      "settings": { "method": "xor", "xor_key": ${OBFS_KEY:-165}, "skip": "none", "tls_record_header": false }, "next": "gns_s" },
    { "name": "peer_in", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $udp_buf$wl }, "next": "obf_s" }
EOF
      ;;
    enet)
      cat <<EOF
    { "name": "enet_s", "type": "EnetServer",
      "settings": { $enet_opt }, "next": "$target" },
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
      "settings": { "max-connections": 32, "receive-window-bytes": 16777216, "max-buffered-bytes": 67108864 }, "next": "$target" },
    { "name": "peer_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, $tcp_buf$wl }, "next": "stripe_s" }
EOF
      ;;
    stripe-tls)
      cat <<EOF
    { "name": "stripe_s", "type": "ConnectionStripeServer",
      "settings": { "max-connections": 32, "receive-window-bytes": 16777216, "max-buffered-bytes": 67108864 }, "next": "$target" },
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
      "settings": { "fec": false, $kcp_opt }, "next": "hd_s_dn" },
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
    http2)
      cat <<EOF
    { "name": "http_s", "type": "HttpServer",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "method": "POST", "http-version": 2, "http2-data-limit": 67108864, "http2-stream-window": 67108864, "http2-connection-window": 134217728 }, "next": "$target" },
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
      "settings": { "address": "$sni_esc", "port": ${REALITY_PORT:-443}, "dns-behaviour": { "resolve": true, "strategy": "$dns_strat" }, $tcp_buf } },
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
  sec_esc=$(json_escape "${PROTO_SECRET:-ww_default_secret_key1}")
  sni_esc=$(json_escape "${REALITY_SNI:-www.microsoft.com}")
  quic_sni_esc=$(json_escape "${QUIC_SNI:-quic.waterwall.local}")
  ws_esc=$(json_escape "${WS_HOST:-www.cloudflare.com}")
  ws_path_esc=$(json_escape "${WS_PATH:-/ws}")
  sc=${STRIPE_CONNS:-8}

  local large_buf; large_buf=$(sock_large_buf_val)
  local tcp_out="\"nodelay\": true, \"fastopen\": false, \"large-send-buffer\": $large_buf, \"large-recv-buffer\": $large_buf"
  local udp_out="\"large-send-buffer\": $large_buf, \"large-recv-buffer\": $large_buf"
  local kcp_opt='"kcp-nodelay": true, "kcp-interval-ms": 10, "kcp-resend": 2, "kcp-no-congestion-control": true, "kcp-send-window": 8192, "kcp-recv-window": 8192, "kcp-initial-cwnd": 2048, "kcp-rx-minrto-ms": 50, "kcp-ack-batch": 1, "kcp-send-buffer-limit": 0, "send-mtu": 1360'
  local gns_opt="\"send-mtu\": 1360, \"send-rate\": ${GNS_RATE:-104857600}, \"nagle-time-us\": 500, \"send-buffer-limit\": 8388608, \"receive-buffer-limit\": 33554432, \"carrier-queue-limit\": 8192"
  local enet_opt='"send-mtu": 1360, "incoming-bandwidth": 0, "outgoing-bandwidth": 0, "send-buffer-limit": 16777216, "receive-buffer-limit": 33554432, "carrier-queue-limit": 8192'
  local quic_opt="\"sni\": \"$quic_sni_esc\", \"verify\": false, \"protocol\": \"h3\", \"max-packet-size\": 1350, \"receive-window-bytes\": 16777216, \"max-buffered-bytes\": 67108864, \"max-buffered-buffers\": 8192, \"idle-timeout-ms\": 60000"

  local rtmp_host=$peer
  [[ $peer == *:* ]] && rtmp_host="[$peer]"

  case "$tr" in
    keepalive)
      cat <<EOF
    { "name": "peer_tx", "type": "KeepAliveClient",
      "settings": { "ping-interval": 10000, "sensitive-mode": true, "tolerance-ms": 30000 }, "next": "peer_sock" },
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
      "settings": { "sni": "$quic_sni_esc", "verify": false, "alpns": ["h2", "http/1.1"] }, "next": "kcp_c" },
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
      "settings": { "sni": "$quic_sni_esc", "verify": false, "alpns": ["h2", "http/1.1"] }, "next": "peer_sock" },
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
      "settings": { "sni": "$quic_sni_esc", "verify": false, "alpns": ["http/1.1"] }, "next": "peer_sock_up" },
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
      "settings": { "sni": "$quic_sni_esc", "verify": false, "alpns": ["h2", "http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    tls-frag)
      cat <<EOF
    { "name": "peer_tx", "type": "TlsClient",
      "settings": { "sni": "$quic_sni_esc", "verify": false, "alpns": ["h2", "http/1.1"], "fragment": { "mode": "counter", "count": 1, "tls-hello-fragment": true, "tls-hello-timeout-ms": 1000, "cuts": [[24, 1, 20], [64, 1, 20]] } }, "next": "peer_sock" },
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
      "settings": { "sni": "$ws_esc", "verify": false, "alpns": ["http/1.1"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    http2)
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "https", "port": 443, "method": "POST", "http-version": 2, "http2-data-limit": 67108864, "http2-stream-window": 67108864, "http2-connection-window": 134217728 }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$ws_esc", "verify": false, "alpns": ["h2"] }, "next": "peer_sock" },
    { "name": "peer_sock", "type": "TcpConnector",
      "settings": { "address": "$peer", "port": $t, $tcp_out } }
EOF
      ;;
    http-split)
      cat <<EOF
    { "name": "peer_tx", "type": "HttpClient",
      "settings": { "host": "$ws_esc", "path": "$ws_path_esc", "scheme": "https", "port": 443, "http-version": 1, "http1-mode": "split", "split": { "upload-method": "POST", "download-method": "GET", "id-placement": "query", "id-name": "sid", "direction-placement": "query", "direction-name": "part" } }, "next": "tls_c" },
    { "name": "tls_c", "type": "TlsClient",
      "settings": { "sni": "$ws_esc", "verify": false, "alpns": ["http/1.1"] }, "next": "peer_sock" },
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
      "settings": { "sni": "$quic_sni_esc", "verify": false, "alpns": ["http/1.1"] }, "next": "peer_sock" },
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

  local large_buf; large_buf=$(sock_large_buf_val)
  cat <<EOF
{
  "name": "iran_reverse_tcp_$tag",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf }, "next": "$user_next" },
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
  local out_port bridge1_next="core_out" hdr_node="" rev_next="peer_tx" mux_node="" min_u=$MIN_UNUSED rev_timeout_json=""
  local large_buf; large_buf=$(sock_large_buf_val)

  [[ $tr == preconnect ]] && (( min_u < 16 )) && min_u=16
  if [[ $tr == tcp ]]; then
    (( min_u < 32 )) && min_u=32
    rev_timeout_json=', "unused-timeout-ms": 60000'
  fi

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"core_out\" },"$'\n'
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
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf } },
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
  local large_buf; large_buf=$(sock_large_buf_val)
  port_expr=$(json_port_expr "$@")

  if (( use_mux )); then
    engine_node="mux_c"
    mid_nodes+="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns" "$tr"),"$'\n'
  elif [[ $tr == preconnect ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 8, \"unused-timeout-ms\": 15000 }, \"next\": \"peer_tx\" },"$'\n'
  elif [[ $tr == tcp ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 32, \"unused-timeout-ms\": 60000 }, \"next\": \"peer_tx\" },"$'\n'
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
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf }, "next": "$user_next" },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_client_tcp_smart() { # tag tunnel_port iran_ip_opt transport use_mux use_header single_port udn
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 single_p=$7 udn=$8
  local wl="" out_port="\"dest_context->port\"" after_engine="core_out" mid_nodes="" target="core_out"
  local large_buf; large_buf=$(sock_large_buf_val)
  wl=$(whitelist_json "$peer")
  (( use_hdr )) || out_port="$single_p"

  if (( use_hdr )); then
    after_engine="hdr_s"
    mid_nodes="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"core_out\" },"$'\n'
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
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf } },
${mid_nodes}${carrier_nodes}
  ]
}
EOF
}

# --- Tunneled UDP (UdpOverTcp over selected carrier - Reverse & Direct) -
cfg_rev_server_udp_smart() { # tag tunnel_port peer_ip transport use_mux use_header udn ports...
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 udn=$7; shift 7
  local port_expr wl="" u2t_next="bridge2" hdr_node="" mux_node="" rev_entry="reverse_server"
  local large_buf; large_buf=$(sock_large_buf_val)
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
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf }, "next": "udp_over_tcp" },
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
  local large_buf; large_buf=$(sock_large_buf_val)
  local min_udp=$(( MIN_UNUSED > 4 ? 4 : MIN_UNUSED ))
  [[ $tr == tcp ]] && (( min_udp < 8 )) && min_udp=8

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"udp_over_tcp\" },"$'\n'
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
      "settings": { "address": "127.0.0.1", "port": $out_port, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf } },
    { "name": "udp_over_tcp", "type": "UdpOverTcpServer", "settings": {}, "next": "core_out_udp" },
${hdr_node}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $min_udp }, "next": "$rev_next" },
${mux_node}${carrier_nodes}
  ]
}
EOF
}

cfg_dir_server_udp_smart() { # tag tunnel_port kharej_ip transport use_mux use_header mux_conns udn ports...
  local tag=$1 t=$2 kh=$3 tr=$4 use_mux=$5 use_hdr=$6 mux_conns=$7 udn=$8; shift 8
  local port_expr u2t_next mid_nodes="" engine_node="peer_tx"
  local large_buf; large_buf=$(sock_large_buf_val)
  port_expr=$(json_port_expr "$@")

  if (( use_mux )); then
    engine_node="mux_c"
    mid_nodes+="    $(mux_client_node_json "mux_c" "peer_tx" "$mux_conns" "$tr"),"$'\n'
  elif [[ $tr == preconnect ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 4, \"unused-timeout-ms\": 15000 }, \"next\": \"peer_tx\" },"$'\n'
  elif [[ $tr == tcp ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 8, \"unused-timeout-ms\": 60000 }, \"next\": \"peer_tx\" },"$'\n'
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

cfg_dir_client_udp_smart() { # tag tunnel_port iran_ip_opt transport use_mux use_header single_port udn
  local tag=$1 t=$2 peer=$3 tr=$4 use_mux=$5 use_hdr=$6 single_p=$7 udn=$8
  local wl="" out_port="\"dest_context->port\"" after_engine="udp_over_tcp" mid_nodes="" target="udp_over_tcp"
  local large_buf; large_buf=$(sock_large_buf_val)
  wl=$(whitelist_json "$peer")
  (( use_hdr )) || out_port="$single_p"

  if (( use_hdr )); then
    after_engine="hdr_s"
    mid_nodes="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"udp_over_tcp\" },"$'\n'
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
  wl=$(whitelist_json "$peer")
  cat <<EOF
{
  "name": "kharej_direct_udp_$p",
  "nodes": [
    { "name": "iran_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf$wl }, "next": "core_out_udp" },
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $p, "large-send-buffer": $large_buf, "large-recv-buffer": $large_buf } }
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
  rm -f "$WW_DIR"/config_*.json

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
    esac > "$WW_DIR/$f"
    files+=("$f")

    if [[ $udp == 1 ]]; then
      f="config_udp_tunnel.json"
      case "$role-$mode" in
        server-reverse) cfg_rev_server_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$((base + 950))" "${PORTS[@]}" ;;
        client-reverse) cfg_rev_client_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$mux_conns" "$((base + 950))" ;;
        server-direct)  cfg_dir_server_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$mux_conns" "$((base + 950))" "${PORTS[@]}" ;;
        client-direct)  cfg_dir_client_udp_smart "tunnel" "$((base + 500))" "$peer" "$transport" "$use_mux" "$use_hdr" "$single_p" "$((base + 950))" ;;
      esac > "$WW_DIR/$f"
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
      esac > "$WW_DIR/$f"
      files+=("$f")

      if [[ $udp == 1 ]]; then
        f="config_udp_$p.json"
        if [[ $mode == direct ]]; then
          case "$role" in
            server) cfg_dir_server_udp "$p" "$t" "$peer" ;;
            client) cfg_dir_client_udp "$p" "$t" "$peer" ;;
          esac > "$WW_DIR/$f"
        else
          utp=$((base + 500 + i))
          case "$role" in
            server) cfg_rev_server_udp_smart "$p" "$utp" "$peer" "raw" 0 0 0 "$p" ;;
            client) cfg_rev_client_udp_smart "$p" "$utp" "$peer" "raw" 0 0 "$p" "$mux_conns" 0 ;;
          esac > "$WW_DIR/$f"
        fi
        files+=("$f")
      fi
    done
  fi

  write_core_json --transport "$transport" "${files[@]}"
}

# ---------------------------------------------------------------------
#  systemd + firewall + sysctl + BBRv3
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
  local cc_algo="bbr" avail_cc="" def_iface=""
  if modprobe tcp_bbr 2>/dev/null || modinfo tcp_bbr >/dev/null 2>&1; then
    echo tcp_bbr > /etc/modules-load.d/waterwall-bbr.conf
  else
    rm -f /etc/modules-load.d/waterwall-bbr.conf
  fi

  avail_cc=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
  if [[ " $avail_cc " == *" bbr3 "* ]]; then
    cc_algo="bbr3"
  fi

  cat > /etc/sysctl.d/99-waterwall.conf <<EOF
# ---- WaterWall speed, BBRv3 & zero-loss tuning ----
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = ${cc_algo}
# Safe ECN for BBRv3 (accept ECN from peers without breaking strict middleboxes)
net.ipv4.tcp_ecn = 2
net.ipv4.tcp_ecn_fallback = 1
# High max buffers with safe per-socket defaults so Linux autotuning scales up to 64 MiB without OOM
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.optmem_max = 65536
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
net.ipv4.tcp_notsent_lowat = 4294967295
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

  # Apply fq live on default route interface so BBR pacing activates immediately
  if command -v tc >/dev/null 2>&1 && command -v ip >/dev/null 2>&1; then
    def_iface=$(ip -o -4 route show to default 2>/dev/null | awk '{print $5; exit}')
    [[ -n $def_iface ]] && tc qdisc replace dev "$def_iface" root fq 2>/dev/null || true
  fi

  local active_bbr
  active_bbr=$(detect_bbr_version)
  if [[ $active_bbr == BBRv3* ]]; then
    ok "Speed tuning applied (${active_bbr} + fq active)."
  elif [[ $active_bbr == BBR* ]]; then
    ok "Speed tuning applied (${active_bbr} + fq active). Use menu option 10 to upgrade to BBRv3."
  else
    warn "Speed tuning applied, but BBR is not supported by this kernel (${active_bbr})."
  fi
}

install_bbrv3() {
  clear; echo -e "${BOLD}=== Install / Enable BBRv3 (XanMod Kernel) ===${NC}"
  local cur_bbr arch level branch_choice pkg_name
  cur_bbr=$(detect_bbr_version)
  arch=$(uname -m)

  echo -e " Current Kernel : ${CYAN}$(uname -r)${NC}"
  echo -e " Current BBR    : ${GREEN}${cur_bbr}${NC}"
  echo -e " Active qdisc   : $(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
  echo

  if [[ $cur_bbr == BBRv3* ]]; then
    ok "BBRv3 is already active on this server!"
    if ask_yn "Re-apply BBRv3 + fq sysctl tuning now?" y; then
      tune_sysctl
    fi
    return 0
  fi

  if [[ $arch != "x86_64" && $arch != "amd64" ]]; then
    err "XanMod BBRv3 kernel packages only support x86_64/amd64 (detected: $arch)."
    return 1
  fi

  if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet 2>/dev/null; then
    err "Container virtualization detected ($(systemd-detect-virt --container 2>/dev/null))."
    err "Cannot replace kernel inside LXC/OpenVZ containers; only KVM/dedicated servers support BBRv3 kernel upgrades."
    return 1
  fi

  if ! command -v apt-get >/dev/null 2>&1; then
    err "Automatic XanMod BBRv3 installation supports Debian/Ubuntu (apt) systems only."
    return 1
  fi

  if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi "enabled"; then
    warn "UEFI Secure Boot appears to be ENABLED. XanMod kernels are unsigned and will not boot with Secure Boot on."
    ask_yn "Continue anyway?" n || return 1
  fi

  level=$(detect_x86_64_level)
  info "Detected CPU instruction level: x86-64-v${level}"

  echo
  echo "  1) Install XanMod LTS + BBRv3 (Recommended for Debian/Ubuntu VPS stability)"
  echo "  2) Install XanMod MAIN + BBRv3 (Latest kernel, requires x86-64-v2+)"
  echo "  3) Offline install from local XanMod .deb directory (for filtered servers)"
  echo "  4) Apply sysctl tuning only (keep current kernel)"
  echo "  0) Back"
  echo
  read -rp "Select [1]: " branch_choice
  branch_choice=${branch_choice:-1}

  case "$branch_choice" in
    4)
      tune_sysctl
      return 0
      ;;
    0)
      return 0
      ;;
    3)
      ask "Directory containing linux-image-*xanmod*.deb (and optional headers)" "/root"
      local deb_dir=$REPLY
      shopt -s nullglob
      local debs=("$deb_dir"/linux-image-*xanmod*.deb "$deb_dir"/linux-headers-*xanmod*.deb)
      shopt -u nullglob
      if (( ${#debs[@]} == 0 )); then
        err "No XanMod .deb files found in: $deb_dir"
        return 1
      fi
      info "Installing local packages: ${debs[*]}"
      dpkg -i "${debs[@]}" || apt-get install -f -y || { err "Offline .deb installation failed."; return 1; }
      ;;
    1|2)
      if [[ $branch_choice == 2 && $level -lt 2 ]]; then
        warn "XanMod MAIN requires x86-64-v2+; switching automatically to LTS x64v1."
        branch_choice=1
      fi
      if [[ $branch_choice == 1 ]]; then
        pkg_name="linux-xanmod-lts-x64v${level}"
      else
        pkg_name="linux-xanmod-x64v${level}"
      fi

      info "Installing prerequisites (ca-certificates, gnupg, curl)..."
      apt-get update -y >/dev/null 2>&1 || true
      DEBIAN_FRONTEND=noninteractive apt-get install -y ca-certificates gnupg curl >/dev/null 2>&1 || true

      mkdir -p /etc/apt/keyrings
      info "Adding official XanMod GPG key..."
      if ! curl -fsSL --max-time 30 https://dl.xanmod.org/archive.key | gpg --dearmor --yes -o /etc/apt/keyrings/xanmod-archive-keyring.gpg; then
        err "Failed to download XanMod GPG key. If filtered, use Option 3 (Offline .deb install)."
        return 1
      fi

      echo "deb [signed-by=/etc/apt/keyrings/xanmod-archive-keyring.gpg] http://deb.xanmod.org releases main" > /etc/apt/sources.list.d/xanmod-release.list
      info "Updating XanMod apt repository..."
      if ! apt-get update -y; then
        err "Failed to update XanMod apt repo. If filtered, use Option 3 (Offline .deb install)."
        return 1
      fi

      info "Installing package: ${pkg_name} (this may take 1-2 minutes)..."
      if ! DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg_name"; then
        err "Failed to install ${pkg_name}. Check 'apt-cache search linux-xanmod' for available packages."
        return 1
      fi
      ;;
    *)
      return 0
      ;;
  esac

  command -v update-grub >/dev/null 2>&1 && update-grub >/dev/null 2>&1 || true
  tune_sysctl

  echo
  ok "XanMod BBRv3 kernel installed and sysctl configured!"
  warn "A REBOOT is required to boot into the new BBRv3 kernel."
  info "After reboot, verify with: uname -r && sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc"
  if ask_yn "Reboot server now?" y; then
    reboot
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
  if [[ ( $TRANSPORT == gns || $TRANSPORT == gns-obfs ) && ${GNS_RATE:-104857600} -lt 104857600 ]]; then
    if ask_yn "Current GNS send-rate ($GNS_RATE B/s) limits bandwidth. Set to uncapped max (104857600 B/s)?" y; then
      GNS_RATE=104857600
    fi
  fi
  tune_sysctl
  ensure_quic_cert "$ROLE" "$MODE" "$TRANSPORT" || return
  generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state "$ROLE"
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

  if [[ ( $TRANSPORT == gns || $TRANSPORT == gns-obfs ) && ${GNS_RATE:-104857600} -lt 104857600 ]]; then
    if ask_yn "Current GNS send-rate ($GNS_RATE B/s) limits bandwidth. Set to uncapped max (104857600 B/s)?" y; then
      GNS_RATE=104857600
    fi
  fi
  tune_sysctl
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
  echo "mux mux-credit mux-rotate tcp preconnect raw keepalive fisher kcp kcp-fec kcp-obfs kcp-tls gns gns-obfs enet quic stripe stripe-tls halfduplex halfduplex-quic bgp4 obfs encryption encryption-aes tls tls-frag ws wss http2 http-split rtmp rtmps reality"
}

bench_quick_protocols_list() {
  echo "mux mux-credit mux-rotate tcp preconnect kcp kcp-fec gns-obfs quic stripe-tls halfduplex-quic encryption-aes tls-frag wss http2 http-split reality"
}

bench_tcp_protocols_list() {
  echo "mux mux-credit mux-rotate tcp preconnect raw keepalive fisher stripe stripe-tls bgp4 obfs encryption encryption-aes tls tls-frag ws wss http2 http-split rtmp rtmps reality"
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
  local orig_qsni=${QUIC_SNI:-quic.waterwall.local} orig_sc=${STRIPE_CONNS:-8}
  local orig_obfs=${OBFS_KEY:-165} orig_ws=${WS_HOST:-www.cloudflare.com} orig_wsp=${WS_PATH:-/ws}
  local orig_fec_d=${FEC_DATA:-10} orig_fec_p=${FEC_PARITY:-3} orig_gns=${GNS_RATE:-104857600} orig_fisher=${FISHER_TRIES:-3}

  # Preserve real certificate path before switching WW_DIR to $bdir!
  local CERT_FILE="$orig_ww/certs/quic.crt"
  local KEY_FILE="$orig_ww/certs/quic.key"

  PROTO_SECRET="BenchSecret2026"
  REALITY_SNI="www.microsoft.com"
  QUIC_SNI="quic.waterwall.local"
  STRIPE_CONNS=8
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
  local wl; wl=$(whitelist_json "$peer")
  local files=() k=0 tr tp udn target mid_nodes carrier_nodes

  for tr in $protos_str; do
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
      "settings": { "address": "127.0.0.1", "port": $sink_p, "nodelay": true, "large-send-buffer": $(sock_large_buf_val), "large-recv-buffer": $(sock_large_buf_val) } },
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
}

bench_write_initiator_config() { # dir tr peer tp udn local_port
  local bdir=$1 tr=$2 peer=$3 tp=$4 udn=$5 lp=$6
  local orig_ww=$WW_DIR orig_secret=${PROTO_SECRET:-} orig_sni=${REALITY_SNI:-www.microsoft.com}
  local orig_qsni=${QUIC_SNI:-quic.waterwall.local} orig_sc=${STRIPE_CONNS:-8}
  local orig_obfs=${OBFS_KEY:-165} orig_ws=${WS_HOST:-www.cloudflare.com} orig_wsp=${WS_PATH:-/ws}
  local orig_fec_d=${FEC_DATA:-10} orig_fec_p=${FEC_PARITY:-3} orig_gns=${GNS_RATE:-104857600} orig_fisher=${FISHER_TRIES:-3}

  PROTO_SECRET="BenchSecret2026"
  REALITY_SNI="www.microsoft.com"
  QUIC_SNI="quic.waterwall.local"
  STRIPE_CONNS=8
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

  local mid_nodes="" entry="peer_tx" mc=2
  case "$tr" in
    stripe|stripe-tls|halfduplex|halfduplex-quic|http-split) mc=1 ;;
  esac
  if transport_uses_mux "$tr"; then
    entry="mux_c"
    mid_nodes="    $(mux_client_node_json "mux_c" "peer_tx" "$mc" "$tr"),"$'\n'
  elif [[ $tr == preconnect || $tr == tcp ]]; then
    entry="pre_c"
    mid_nodes="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 4, \"unused-timeout-ms\": 30000 }, \"next\": \"peer_tx\" },"$'\n'
  fi
  local carrier_nodes
  carrier_nodes=$(initiator_carrier_nodes "$peer" "$tp" "$udn" "$tr")

  cat > "$bdir/bench_cli.json" <<EOF
{
  "name": "bench_cli_${tr}",
  "nodes": [
    { "name": "local_in", "type": "TcpListener",
      "settings": { "address": "127.0.0.1", "port": $lp, "nodelay": true, "large-send-buffer": $(sock_large_buf_val), "large-recv-buffer": $(sock_large_buf_val) }, "next": "$entry" },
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
  local orig_ROLE=${ROLE:-} orig_MODE=${MODE:-} orig_TR=${TRANSPORT:-mux} orig_PEER=${PEER:-}
  local mode_def=1 side_def=1 peer_def="" was_active=0
  if [[ -f $STATE_FILE ]]; then
    load_state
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

  local suite_choice=1 suite_protos
  if [[ $sc == 2 ]]; then
    echo
    echo -e "${BOLD}3) Select benchmark suite:${NC}"
    echo "   1) Quick Recommended Suite (17 best fast/stealth/UDP protocols, ~50s)"
    echo "   2) Full Suite (All 33 protocols, ~105s)"
    echo "   3) TCP-only Suite (23 TCP/TLS/HTTP/Reality protocols)"
    echo "   4) UDP-only Suite (8 KCP/GNS/ENet/QUIC protocols)"
    read -rp "Select [1]: " suite_choice
  fi
  case "${suite_choice:-1}" in
    2) suite_protos=$(bench_all_protocols_list) ;;
    3) suite_protos=$(bench_tcp_protocols_list) ;;
    4) suite_protos=$(bench_udp_protocols_list) ;;
    *) suite_protos=$(bench_quick_protocols_list) ;;
  esac

  ask "Benchmark base port (range BASE..BASE+340)" "${BENCH_BASE:-34000}"
  if ! valid_port "$REPLY" || (( 10#$REPLY > 65000 )); then
    err "Invalid benchmark base port (must be 1..65000)."
    ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER
    return 1
  fi
  local bbase=$((10#$REPLY))

  local bdir="$WW_DIR/bench_tmp"
  rm -rf "$bdir" && mkdir -p "$bdir/log" "$bdir/libs"
  systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && was_active=1

  local avail_protos=() tr
  if [[ $sc == 1 ]]; then
    ensure_quic_cert server reverse quic 1 >/dev/null 2>&1 || true
    # Responder always listens for ALL 33 protocols so any Runner suite works seamlessly!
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
      bench_close_range_fw tcp "$((bbase + 10))" "$((bbase + 340))"
      bench_close_range_fw udp "$((bbase + 10))" "$((bbase + 340))"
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
    bench_open_range_fw tcp "$((bbase + 10))" "$((bbase + 340))"
    bench_open_range_fw udp "$((bbase + 10))" "$((bbase + 340))"

    local sink_p=$((bbase + 2)) rep_file="$WW_DIR/last_benchmark.txt"
    rm -f "$rep_file"

    bench_filter_supported_protos "$bdir" "$bbase" "$sink_p" "$wl_peer" "${avail_protos[@]}"
    avail_protos=("${BENCH_SUPPORTED_PROTOS[@]}")
    if (( ${#avail_protos[@]} == 0 )); then
      err "No protocols could start on Responder. Check $WW_DIR/Waterwall --version or run Option 8 (Update Core)."
      cleanup_bench
      ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER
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
      ok "Benchmark Responder listening for ${#avail_protos[@]} protocols (ports $((bbase+10))..$((bbase + 340)))."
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
    ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER
    return
  fi

  # --- Runner Side ---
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
    ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER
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
      stripe|stripe-tls|reality|quic|halfduplex|halfduplex-quic|kcp-tls|gns|gns-obfs|tls|tls-frag|wss|http2|http-split|rtmp|rtmps) sleep 1.0 ;;
      *) sleep 0.6 ;;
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
    report_txt+=$'\n'"NO PROTOCOL SUCCEEDED. Check Peer IP ($PEER), firewall ports $((bbase+10))..$((bbase+340)), or Responder status."$'\n'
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
        ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER
        return
      fi
      TRANSPORT=$winner
      if [[ $winner == encryption || $winner == encryption-aes || $winner == reality ]] && [[ -z ${PROTO_SECRET:-} ]]; then
        PROTO_SECRET=$(gen_random_secret)
      fi
      configure_transport_params "$ROLE" "$MODE" "$TRANSPORT"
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
    ROLE=$orig_ROLE; MODE=$orig_MODE; TRANSPORT=$orig_TR; PEER=$orig_PEER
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

choose_transport() { # [default_choice]
  local def=${1:-1}
  echo
  echo -e "${BOLD}Tunnel protocol / transport ($MODE mode):${NC}"
  echo -e "${CYAN} -- TCP Pool, Plain Fast TCP & Zero-HOL Core --${NC}"
  echo "   1) mux              - Mux (Reactive TCP pool + Linux splice, fastest multi-stream)"
  echo "   2) mux-credit       - Credit Mux + Adaptive Window (anti-bufferbloat, best multi-user)"
  echo "   3) mux-rotate       - Mux Rotate (20s flow refresh + Credit; defeats per-flow throttling)"
  echo "   4) tcp              - Plain Fast TCP (0-RTT PreConnect, no encryption & no Mux overhead) [low-latency]"
  echo "   5) preconnect       - PreConnect Fast-Pool (warm 1:1 sockets, zero HOL blocking)"
  echo "   6) raw              - Raw (1:1 plain TCP + native UDP, server-speaks-first safe)"
  echo "   7) keepalive        - KeepAlive TCP (1:1 + 10s dead-link watchdog)"
  echo "   8) fisher           - ConnectionFisher + Mux (races parallel TCP paths, keeps fastest)"
  echo -e "${CYAN} -- Reliable UDP & Anti-Packet-Loss --${NC}"
  echo "   9) kcp              - KCP (Uncapped window, 0-delay ACK, 1360 MTU + Mux)"
  echo "  10) kcp-fec          - KCP + Reed-Solomon FEC (recovers packet loss without retransmit + Mux)"
  echo "  11) kcp-obfs         - KCP + XOR Obfuscation (anti-UDP DPI + Mux)"
  echo "  12) kcp-tls          - KCP + TLS 1.3 (encrypted reliable UDP + Mux)"
  echo "  13) gns              - GNS (Valve AES-256-GCM UDP uncapped + Mux)"
  echo "  14) gns-obfs         - GNS + XOR Obfuscation uncapped (fixes 0-pad UDP DPI drops + Mux)"
  echo "  15) enet             - ENet (Lightweight reliable UDP 1.3 uncapped + Mux)"
  echo "  16) quic             - QUIC v1 (TLS 1.3 + BBRv2 UDP + Credit Mux)"
  echo -e "${CYAN} -- Multi-Connection Striping & Split Paths --${NC}"
  echo "  17) stripe           - ConnectionStripe (N parallel TCP sockets + Mux)"
  echo "  18) stripe-tls       - ConnectionStripe + TLS 1.3 (N parallel encrypted TLS + Mux)"
  echo "  19) halfduplex       - HalfDuplex (TCP upload + KCP/UDP download + Mux)"
  echo "  20) halfduplex-quic  - HalfDuplex (TLS 1.3 upload + QUIC/BBRv2 download + Credit Mux)"
  echo -e "${CYAN} -- Stealth, Encryption & Anti-DPI --${NC}"
  echo "  21) bgp4             - BGP4 (BGP-like TCP camouflage + Mux)"
  echo "  22) obfs             - Obfuscator (XOR + TLS record headers + Mux)"
  echo "  23) encryption       - Encryption (ChaCha20-Poly1305 AEAD + Mux)"
  echo "  24) encryption-aes   - Encryption (AES-256-GCM hardware-accelerated AEAD + Mux)"
  echo "  25) tls              - TLS 1.3 (Chrome fingerprint + session tickets + Mux)"
  echo "  26) tls-frag         - TLS 1.3 + ClientHello Fragment (anti-SNI DPI + Mux)"
  echo "  27) ws               - WebSocket (HTTP/1.1 WS framing + Mux)"
  echo "  28) wss              - WebSocket + TLS 1.3 (WSS + Mux)"
  echo "  29) http2            - HTTP/2 + TLS 1.3 (Chrome h2 uncapped + Mux)"
  echo "  30) http-split       - HTTP/1.1 Split + TLS 1.3 (POST up / GET dn + Mux)"
  echo "  31) rtmp             - RTMP (Media stream camouflage + Mux)"
  echo "  32) rtmps            - RTMPS (RTMP inside TLS 1.3 + Mux)"
  echo "  33) reality          - Reality v2 (Cover-site TLS 1.3 handshake + AEAD + Mux)"
  local c; read -rp "Select number or name [$def]: " c
  c=${c:-$def}
  case "$c" in
    1|mux)              TRANSPORT=mux ;;
    2|mux-credit)       TRANSPORT=mux-credit ;;
    3|mux-rotate)       TRANSPORT=mux-rotate ;;
    4|tcp)              TRANSPORT=tcp ;;
    5|preconnect)       TRANSPORT=preconnect ;;
    6|raw)              TRANSPORT=raw ;;
    7|keepalive)        TRANSPORT=keepalive ;;
    8|fisher)           TRANSPORT=fisher ;;
    9|kcp)              TRANSPORT=kcp ;;
    10|kcp-fec)         TRANSPORT=kcp-fec ;;
    11|kcp-obfs)        TRANSPORT=kcp-obfs ;;
    12|kcp-tls)         TRANSPORT=kcp-tls ;;
    13|gns)             TRANSPORT=gns ;;
    14|gns-obfs)        TRANSPORT=gns-obfs ;;
    15|enet)            TRANSPORT=enet ;;
    16|quic)            TRANSPORT=quic ;;
    17|stripe)          TRANSPORT=stripe ;;
    18|stripe-tls)      TRANSPORT=stripe-tls ;;
    19|halfduplex)      TRANSPORT=halfduplex ;;
    20|halfduplex-quic) TRANSPORT=halfduplex-quic ;;
    21|bgp4)            TRANSPORT=bgp4 ;;
    22|obfs)            TRANSPORT=obfs ;;
    23|encryption)      TRANSPORT=encryption ;;
    24|encryption-aes)  TRANSPORT=encryption-aes ;;
    25|tls)             TRANSPORT=tls ;;
    26|tls-frag)        TRANSPORT=tls-frag ;;
    27|ws)              TRANSPORT=ws ;;
    28|wss)             TRANSPORT=wss ;;
    29|http2)           TRANSPORT=http2 ;;
    30|http-split)      TRANSPORT=http-split ;;
    31|rtmp)            TRANSPORT=rtmp ;;
    32|rtmps)           TRANSPORT=rtmps ;;
    33|reality)         TRANSPORT=reality ;;
    *)                  TRANSPORT=mux ;;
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
        ask "Parallel TCP connections per carrier (2-32)" "${STRIPE_CONNS:-8}"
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
  unset ROLE MODE TRANSPORT UDP BASE PEER PORTS IPV6 MIN_UNUSED MUX_CONNS WORKERS STRIPE_CONNS FISHER_TRIES FEC_DATA FEC_PARITY GNS_RATE PROTO_SECRET REALITY_SNI REALITY_PORT QUIC_SNI OBFS_KEY WS_HOST WS_PATH INSTALLED
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  MIN_UNUSED="${MIN_UNUSED:-8}"
  WORKERS="${WORKERS:-0}"
  STRIPE_CONNS="${STRIPE_CONNS:-8}"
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
  tune_sysctl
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
  choose_transport
  configure_transport_params client "$MODE" "$TRANSPORT"
  echo
  warn "Use EXACTLY the same mode, protocol, secret/SNI/XOR/FEC (if any), ports (same order if Raw), UDP option and base port as the Iran server."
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
  tune_sysctl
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
  echo -e " Protocol     : $(transport_label "$TRANSPORT")"
  echo -e " Ports        : $(format_ports_preview "${PORTS[@]}")"
  echo -e " UDP          : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo -e " IPv6         : $( [[ $IPV6 == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available on this kernel')"
  echo -e " Base port    : $BASE"
  (( ${#TUNNEL_CARRIER_TCP[@]} > 0 )) && echo -e " Tunnel TCP   : $(format_ports_preview "${TUNNEL_CARRIER_TCP[@]}")"
  (( ${#TUNNEL_CARRIER_UDP[@]} > 0 )) && echo -e " Tunnel UDP   : $(format_ports_preview "${TUNNEL_CARRIER_UDP[@]}")"
  if transport_uses_mux "$TRANSPORT"; then
    local flow_str; flow_str=$(transport_uses_credit_mux "$TRANSPORT" && echo "Credit+Adaptive" || echo "Reactive+Splice")
    if [[ $TRANSPORT == mux-rotate ]]; then
      echo -e " Mux pool     : Timer rotation (20s flow refresh, $flow_str)"
    else
      local mc; mc=$(compute_mux_conns); [[ $TRANSPORT == stripe || $TRANSPORT == stripe-tls ]] && mc=1
      echo -e " Mux pool     : $mc carrier(s)/worker x $(cpu_count) core(s) ($flow_str)"
    fi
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
  echo -e " BBR          : $(detect_bbr_version) (qdisc: $(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown))"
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
  local tr=${TRANSPORT:-raw}
  echo " Role      : $ROLE"
  echo " Mode      : $MODE"
  echo " Protocol  : $(transport_label "$tr")"
  echo " Ports     : $PORTS"
  echo " UDP       : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo " IPv6      : $( [[ ${IPV6:-0} == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available / not recorded (run Optimize to refresh)')"
  echo " Base port : $BASE"
  if transport_uses_mux "$tr"; then
    local flow_str; flow_str=$(transport_uses_credit_mux "$tr" && echo "Credit+Adaptive" || echo "Reactive+Splice")
    if [[ $tr == mux-rotate ]]; then
      echo " Mux pool  : Timer rotation (20s flow refresh, $flow_str)"
    else
      local mc; mc=$(compute_mux_conns); [[ $tr == stripe || $tr == stripe-tls ]] && mc=1
      echo " Mux pool  : $mc carrier(s)/worker x $(cpu_count) core(s) ($flow_str)"
    fi
  fi
  [[ $tr == obfs || $tr == kcp-obfs || $tr == gns-obfs ]] && echo " XOR key   : ${OBFS_KEY:-165}"
  [[ $tr == kcp-fec ]] && echo " FEC       : ${FEC_DATA:-10}/${FEC_PARITY:-3}"
  [[ $tr == gns || $tr == gns-obfs ]] && echo " GNS rate  : ${GNS_RATE:-104857600} B/s"
  [[ $tr == ws || $tr == wss || $tr == http2 || $tr == http-split ]] && echo " HTTP Host : ${WS_HOST:-www.cloudflare.com}${WS_PATH:-/ws}"
  [[ $tr == reality ]] && echo " SNI       : ${REALITY_SNI:-www.microsoft.com}"
  [[ $tr == quic || $tr == kcp-tls || $tr == stripe-tls || $tr == halfduplex-quic || $tr == tls || $tr == tls-frag || $tr == rtmps ]] && echo " SNI       : ${QUIC_SNI:-quic.waterwall.local}"
  echo " Peer IP   : ${PEER:-any}"
  echo " Core      : $(cat "$WW_DIR/VERSION" 2>/dev/null)"
  echo " BBR       : $(detect_bbr_version) (qdisc: $(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown))"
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
  local saved_ports=$PORTS old_udp=$UDP old_tr=${TRANSPORT:-mux}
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
    echo -e "${CYAN}║${NC}${BOLD}       WaterWall Tunnel Manager (Pro + BBRv3)     ${NC}${CYAN}║${NC}"
    echo -e "${CYAN}╚══════════════════════════════════════════════════╝${NC}"
    echo -e "  Tunnel: $st  |  BBR: ${CYAN}$(detect_bbr_version)${NC}"
    echo
    echo "  1) Install Server  (Iran)"
    echo "  2) Install Client  (Kharej)"
    echo "  3) Status"
    echo "  4) Remove & Uninstall Tunnel"
    echo "  5) Optimize Existing Tunnel (speed & zero-loss tuning)"
    echo "  6) Change Tunnel Protocol / Transport (33 protocols)"
    echo "  7) Test & Rank Protocols (Live Speed & Ping Benchmark)"
    echo "  8) Update WaterWall Core (latest release)"
    echo "  9) Add / Edit Forwarded Ports (Iran / Client)"
    echo " 10) Install / Enable BBRv3 (XanMod Kernel)"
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
      10) install_bbrv3; pause ;;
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
