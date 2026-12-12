Analyzed ww_manager.sh:L450-805
Analyzed ww_manager.sh:L1045-1215

اسکریپت شما با دقت (در سطح کد Bash و در سطح رفتار واقعی هسته **WaterWall v1.6.3**) آنالیز، خطایابی و بهینه‌سازی شد. فایل نهایی به همراه تست‌ها در مسیر `/data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager` ذخیره شده است (می‌توانید این پوشه را به‌عنوان workspace فعال تنظیم کنید):

- [ww_manager.sh](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/ww_manager.sh)
- [test_ww_manager.sh](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/test_ww_manager.sh)
- [test_ww_configs_live.sh](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/test_ww_configs_live.sh)

---

### ۱. باگ‌های پیداشده و رفع‌شده در اسکریپت قبلی

1. **باگ جدی `save_state` و `source "$STATE_FILE"` (خرابی Status و Optimize):**
   - در نسخه قبلی `INSTALLED=$(date '+%F %T')` بدون کوتیشن ذخیره می‌شد؛ هنگام خواندن مجدد در `show_status` و `optimize_existing`، Bash آن را با خطای `13:xx:xx: command not found` اجرا می‌کرد و `INSTALLED` خالی می‌ماند.
   - همچنین در صورت اجرای پشت‌سرهم Install و Status در یک نشست، متغیر `PORTS` به‌صورت آرایه با رشته تداخل داشت. با افزودن [save_state](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/ww_manager.sh#L1036-L1055) (فرمت `printf '%q'`) و [load_state](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/ww_manager.sh#L1057-L1063) (`unset` صریح قبل از `source`) کامل رفع شد.

2. **باگ اعتبارسنجی پورت و IP (خطای Octal و JSON نامعتبر):**
   - `valid_port` و `valid_ip` با پیش‌صفر (مثل `080` یا `192.168.08.1`) خطای `value too great for base` می‌دادند و پورت‌هایی مثل `0443` را وارد JSON می‌کردند که در strict JSON نامعتبر است.
   - چک IPv6 بسیار سطحی بود و رشته‌های نامعتبر مثل `:::`, `2001::db8::1`, `1:2:3:4:5:6:7:8:9` را قبول می‌کرد. در [valid_ipv4 / valid_ipv6 / valid_port](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/ww_manager.sh#L84-L144) اصلاح شد. همچنین `parse_ports` اکنون از رنج پورت (`8000-8010`) هم پشتیبانی می‌کند.

3. **باگ لیست فایل‌های Release در `pick_asset_candidates` و Fallback دانلود:**
   - در نسخه `v1.6.3` ریپو `radkesvat/WaterWall` فایل‌هایی با نام `Waterwall-linux-clang-x64-old-cpu.zip` و `Waterwall-linux-clang-arm64.zip` اصلاً وجود ندارند و در مقابل `Waterwall-linux-clang-avx512f-x64.zip` وجود دارد.
   - در حالت fallback (وقتی API گیت‌هاب در دسترس نباشد) فقط کاندید اول تست می‌شد. اکنون در [pick_asset_candidates و download_core](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/ww_manager.sh#L292-L392) تمام کاندیدها به‌ترتیب تست می‌شوند و خروجی با `"$bin" --version` چک می‌شود تا در VPSهای با CPUID ناسازگار (`SIGILL`) به‌صورت خودکار سراغ بیلد `-old-cpu` برود.

4. **باگ تداخل پورت تانل با پورت‌های کاربر (`BASE+i == user_port`) و چک نبودن پورت تانل اشغال‌شده:**
   - اگر کاربر پورت `20001` را با `BASE=20000` وارد می‌کرد، تانل روی خودش تداخل پیدا می‌کرد. تابع [tunnel_port_overlaps_user_ports](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/ww_manager.sh#L264-L276) اضافه شد و پورت‌های تانل هم با `port_in_use` بررسی می‌شوند.

5. **باگ خاموش‌کردن زودهنگام سرویس در `already_installed_check`:**
   - قبلاً سرویس فعال قبل از گرفتن ورودی و دانلود متوقف می‌شد؛ اگر کاربر وسط کار انصراف می‌داد یا دانلود شکست می‌خورد تانل قبلی قطع می‌ماند. اکنون سرویس فقط بلافاصله قبل از نوشتن کانفیگ جدید متوقف می‌شود.

6. **باگ‌های `systemd` / کانتینرها، فایروال و لاگ‌ها:**
   - `Nice=-10` و `IOSchedulingClass` در کانتینرهای LXC/OpenVZ بدون `CAP_SYS_NICE` باعث خطای استارت سرویس می‌شوند؛ اکنون قبل از قرارگیری در unit با `nice -n -10 true` تست می‌شوند ([create_service](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/ww_manager.sh#L801-L828)).
   - `install_deps` ابزارهای `ss` (`iproute2`) و `sysctl` (`procps`) را هم نصب می‌کند؛ `open_firewall` اکنون از `firewalld` هم پشتیبانی می‌کند؛ `tune_sysctl` ماژول `tcp_bbr` را فقط در صورت پشتیبانی هسته در `modules-load.d` می‌نویسد؛ و زدن `Ctrl+C` در `journalctl -f` (منوی Status) دیگر کل اسکریپت را نمی‌بندد.
   - مقادیر پیش‌فرض `rmem_default` / `wmem_default` از `1 MiB` به `256 KiB` کاهش یافت (همراه با حداکثر `64 MiB` برای auto-tuning)، تا در سرورهای کم‌رم روی هزاران سوکت باعث فشار حافظه و OOM نشود.

---

### ۲. بهینه‌سازی‌های سرعت و پایداری برای Reverse و Direct

1. **حل طوفان کانکشن‌های بیکار در Reverse (علت اصلی کندی و افت سرعت):**
   - طبق سورس واقعی `ReverseClient` در WaterWall (`minimum-unused` **به‌ازای هر Worker** است نه کل سرور!)، در اسکریپت قبلی با `MIN_UNUSED=64` و `workers=0` (مثلاً ۴ هسته) و ۵ پورت TCP+UDP، حدود `10 × 64 × 4 = 2,560` سوکت TCP بیکار باز می‌شد که هر ۳۰ ثانیه منقضی (`starved_connections`) و دوباره با ۶۴۰ بایت هندشیک بازسازی می‌شدند. این حجم از SYN/FIN باعث کندی شدید، پرشدن `conntrack` و حساسیت فایروال/ISP می‌شد.

2. **استفاده از `Mux` (`fixed-connections-count`) + تجمیع چند پورت با `HeaderClient`/`HeaderServer` (حالت پیش‌فرض و پیشنهادی در داک رسمی WaterWall):**
   - **در حالت Reverse (`Kharej -> Iran`):**
     - `ReverseClient -> MuxClient -> TcpConnector` (خارج) و `TcpListener -> MuxServer -> ReverseServer` (ایران).
     - به‌جای هزاران TCP سرد، فقط تعداد کنترل‌شده‌ای کانکشن TCP پایدار و گرم (`MUX_CONNS` متناسب با تعداد هسته‌های CPU؛ مجموعاً حدود ۶ تا ۱۶ سوکت برای کل سرور) بین ایران و خارج باز می‌ماند که از فاز TCP Slow-Start عبور کرده‌اند (`cwnd` بالا)، دارای Keepalive داخلی (`ping-interval: 15000`, `tolerance-ms: 45000`) هستند و با `child-buffer-resume-threshold: 1048576` برای RTT بالا بهینه‌سازی شده‌اند.
     - استریم‌های آماده `ReverseClient` (`MIN_UNUSED=8` به‌ازای هر worker) به‌صورت مجازی داخل همین کانال‌های گرم `Mux` بدون نیاز به TCP SYN جدید ایجاد می‌شوند.
   - **در حالت Direct (`Iran -> Kharej`):**
     - دیگر برای هر درخواست کاربر یک TCP Handshake جدید ایران به خارج (+1 RTT تأخیر) زده نمی‌شود؛ کاربر بلافاصله روی کانال‌های گرم `MuxClient -> MuxServer` عبور می‌کند.
     - گزینه **PreConnect** (`PreConnectClient -> TcpConnector` و `TcpListener -> PreConnectServer -> TcpConnector`) هم برای Direct اضافه شده است؛ در این حالت برای کاربرانی که ترافیک سنگین تک‌استریم دارند و نمی‌خواهند Head-of-Line Blocking بین استریم‌ها در Mux وجود داشته باشد، سوکت‌های آماده (Zero-RTT) بدون Muxing استفاده می‌شود (برای پروتکل‌های client-speaks-first مثل TLS/VLESS/VMess/Trojan/HTTP).
     - گزینه **Raw** نیز برای سازگاری کامل با پروتکل‌های server-speaks-first (مثل SMTP/DB) حفظ شده است.
   - **تجمیع پورت‌ها (`HeaderClient` / `HeaderServer`):**
     - وقتی بیش از یک پورت (`>= 10`) فوروارد شود، تمام پورت‌های TCP فقط از **یک پورت تانل (`BASE`)** و در Reverse UDP از **یک پورت تانل (`BASE+500`)** عبور می‌کنند. (پورت‌های زیر `10` چون `HeaderServer` آن‌ها را رد می‌کند، به‌صورت خودکار بدون Header روی `BASE+i` قرار می‌گیرند).
   - **UDP در حالت Direct:** همچنان به‌صورت Native UDP (`UdpListener -> UdpConnector`) با بافرهای بزرگ باقی می‌ماند تا هیچ تأخیر اضافه یا TCP-over-TCP نداشته باشد.

3. **بهینه‌سازی `core.json`:**
   - فعال‌سازی صریح `"splice": true` (انتقال zero-copy کرنل روی لینوکس برای تمام مسیرهای سازگار از جمله Mux و Reverse)، `"mtu": 1500`، `"tcp-tune": true`، `"try-enabling-bbr": true` و محدود کردن لاگ‌های پرحجم (`internal: WARN`, `network/dns: ERROR`) برای جلوگیری از پرشدن دیسک و I/O اضافی.

> **نکته مهم هنگام ارتقا با گزینه ۵ (Optimize Existing Tunnel):** هر دو سرور ایران و خارج را با اسکریپت جدید آپدیت/بهینه‌سازی کنید تا نوع Transport (`mux` / `preconnect` / `raw`) در هر دو طرف یکسان باشد.

---

### ۳. نتایج تست و راستی‌آزمایی

- بررسی نحو Bash با `bash -n`: موفق (exit code `0`).
- اجرای تست‌های واحد [test_ww_manager.sh](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/test_ww_manager.sh): **`SUMMARY: PASS=30 FAIL=0`** (در مقایسه با `PASS=13 FAIL=15` روی اسکریپت اولیه).
- اعتبارسنجی کانفیگ‌ها روی باینری زنده `Waterwall version 1.6.3` با [test_ww_configs_live.sh](file:///data/user/0/com.agy.os/files/home/.gemini/antigravity-cli/scratch/waterwall-manager/test_ww_configs_live.sh): **`LIVE SUMMARY: PASS=16 FAIL=0`** (شامل تمام حالت‌های Reverse/Direct، تک‌پورت و چندپورت، Mux/PreConnect/Raw و TCP+UDP).
- تست تبادل واقعی پکت روی لوپ‌بک با `Waterwall 1.6.3`: عبور پکت‌های TCP (Reverse Mux، Direct Mux، Direct PreConnect) و رفت‌وبرگشت واقعی پکت UDP (Reverse UDP + Mux + Header + UdpOverTcp) روی پورت‌های متعدد با موفقیت تایید شد.

---

### ۴. اسکریپت کامل و نهایی

```bash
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

# Populates global arrays TUNNEL_TCP_PORTS and TUNNEL_UDP_PORTS (and TUNNEL_UDP_PROTO)
# based on global PORTS, BASE, UDP, MODE, TRANSPORT.
compute_tunnel_ports() {
  local base=${1:-$BASE} udp=${2:-$UDP} mode=${3:-$MODE} transport=${4:-$TRANSPORT}
  local p i=0 need_tcp_consolidated=0 need_udp_consolidated=0
  TUNNEL_TCP_PORTS=()
  TUNNEL_UDP_PORTS=()
  TUNNEL_UDP_PROTO=$( [[ $mode == reverse ]] && echo tcp || echo udp )

  for p in "${PORTS[@]}"; do
    i=$((i + 1))
    if [[ $transport == raw ]] || (( p < 10 )); then
      TUNNEL_TCP_PORTS+=("$((base + i))")
    else
      need_tcp_consolidated=1
    fi
    if [[ $udp == 1 ]]; then
      if [[ $mode == reverse && $transport != raw && $p -ge 10 ]]; then
        need_udp_consolidated=1
      elif [[ $mode == reverse ]]; then
        TUNNEL_UDP_PORTS+=("$((base + 500 + i))")
      else
        TUNNEL_UDP_PORTS+=("$((base + i))")
      fi
    fi
  done

  if (( need_tcp_consolidated )); then
    TUNNEL_TCP_PORTS=("$base" "${TUNNEL_TCP_PORTS[@]}")
  fi
  if (( need_udp_consolidated )); then
    TUNNEL_UDP_PORTS=("$((base + 500))" "${TUNNEL_UDP_PORTS[@]}")
  fi
}

tunnel_port_overlaps_user_ports() {
  local base=$1 udp=$2 mode=$3 transport=$4
  compute_tunnel_ports "$base" "$udp" "$mode" "$transport"
  local tp up
  for tp in "${TUNNEL_TCP_PORTS[@]}" "${TUNNEL_UDP_PORTS[@]}"; do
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

write_core_json() {
  local files=("$@") list="" f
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
    "splice": true,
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

# --- Consolidated / Mux / PreConnect TCP configs -----------------------
cfg_rev_server_tcp_smart() { # tag tunnel_port peer_ip use_mux use_header ports...
  local tag=$1 t=$2 peer=$3 use_mux=$4 use_hdr=$5; shift 5
  local port_expr wl="" user_next="bridge2"
  port_expr=$(json_port_expr "$@")
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"

  local hdr_node=""
  if (( use_hdr )); then
    user_next="hdr_c"
    hdr_node=$(cat <<EOF
    { "name": "hdr_c", "type": "HeaderClient",
      "settings": { "data": "src_context->port" }, "next": "bridge2" },
EOF
)
  fi

  local mux_node="" rev_entry="reverse_server"
  if (( use_mux )); then
    rev_entry="mux_s"
    mux_node=$(cat <<EOF
    { "name": "mux_s", "type": "MuxServer", "settings": {}, "next": "reverse_server" },
EOF
)
  fi

  cat <<EOF
{
  "name": "iran_reverse_tcp_$tag",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true }, "next": "$user_next" },
${hdr_node:+${hdr_node}
}    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" } },
    { "name": "reverse_server", "type": "ReverseServer", "settings": {}, "next": "bridge1" },
${mux_node:+${mux_node}
}    { "name": "kharej_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "$rev_entry" }
  ]
}
EOF
}

cfg_rev_client_tcp_smart() { # tag tunnel_port iran_ip use_mux use_header single_port_or_0 mux_conns
  local tag=$1 t=$2 iran=$3 use_mux=$4 use_hdr=$5 single_p=$6 mux_conns=$7
  local out_port bridge1_next="core_out" hdr_node="" rev_next="iran_out" mux_node=""

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node=$(cat <<EOF
    { "name": "hdr_s", "type": "HeaderServer",
      "settings": { "override": "dest_context->port" }, "next": "core_out" },
EOF
)
  else
    out_port="$single_p"
  fi

  if (( use_mux )); then
    rev_next="mux_c"
    mux_node="    $(mux_client_node_json "mux_c" "iran_out" "$mux_conns"),"
  fi

  cat <<EOF
{
  "name": "kharej_reverse_tcp_$tag",
  "nodes": [
    { "name": "core_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port } },
${hdr_node:+${hdr_node}
}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $MIN_UNUSED }, "next": "$rev_next" },
${mux_node:+${mux_node}
}    { "name": "iran_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$iran", "port": $t } }
  ]
}
EOF
}

cfg_dir_server_tcp_smart() { # tag tunnel_port kharej_ip engine(mux|preconnect|raw) use_header mux_conns ports...
  local tag=$1 t=$2 kh=$3 engine=$4 use_hdr=$5 mux_conns=$6; shift 6
  local port_expr user_next mid_nodes=""
  port_expr=$(json_port_expr "$@")

  local engine_node="kharej_out"
  if [[ $engine == mux ]]; then
    engine_node="mux_c"
    mid_nodes+="    $(mux_client_node_json "mux_c" "kharej_out" "$mux_conns"),"$'\n'
  elif [[ $engine == preconnect ]]; then
    engine_node="pre_c"
    mid_nodes+="    { \"name\": \"pre_c\", \"type\": \"PreConnectClient\", \"settings\": { \"minimum-unused\": 4, \"unused-timeout-ms\": 25000 }, \"next\": \"kharej_out\" },"$'\n'
  fi

  if (( use_hdr )); then
    user_next="hdr_c"
    mid_nodes="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"$engine_node\" },"$'\n'"$mid_nodes"
  else
    user_next="$engine_node"
  fi

  cat <<EOF
{
  "name": "iran_direct_tcp_$tag",
  "nodes": [
    { "name": "users_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr, "nodelay": true }, "next": "$user_next" },
${mid_nodes}    { "name": "kharej_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$kh", "port": $t } }
  ]
}
EOF
}

cfg_dir_client_tcp_smart() { # tag tunnel_port iran_ip_opt engine(mux|preconnect|raw) use_header single_port_or_0
  local tag=$1 t=$2 peer=$3 engine=$4 use_hdr=$5 single_p=$6
  local wl="" out_port="\"dest_context->port\"" in_next="core_out" mid_nodes=""
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"
  (( use_hdr )) || out_port="$single_p"

  local after_engine="core_out"
  if (( use_hdr )); then
    after_engine="hdr_s"
    mid_nodes="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"core_out\" },"$'\n'
  fi

  if [[ $engine == mux ]]; then
    in_next="mux_s"
    mid_nodes="    { \"name\": \"mux_s\", \"type\": \"MuxServer\", \"settings\": {}, \"next\": \"$after_engine\" },"$'\n'"$mid_nodes"
  elif [[ $engine == preconnect ]]; then
    in_next="pre_s"
    mid_nodes="    { \"name\": \"pre_s\", \"type\": \"PreConnectServer\", \"settings\": { \"initial-idle-timeout-ms\": 60000 }, \"next\": \"$after_engine\" },"$'\n'"$mid_nodes"
  else
    in_next="$after_engine"
  fi

  cat <<EOF
{
  "name": "kharej_direct_tcp_$tag",
  "nodes": [
    { "name": "iran_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "$in_next" },
${mid_nodes}    { "name": "core_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "127.0.0.1", "port": $out_port } }
  ]
}
EOF
}

# --- Reverse UDP (UdpOverTcp + Reverse + optional Mux/Header) ----------
cfg_rev_server_udp_smart() { # tag tunnel_port peer_ip use_mux use_header ports...
  local tag=$1 t=$2 peer=$3 use_mux=$4 use_hdr=$5; shift 5
  local port_expr wl="" u2t_next="bridge2" hdr_node="" mux_node="" rev_entry="reverse_server"
  port_expr=$(json_port_expr "$@")
  [[ -n $peer ]] && wl=", \"whitelist\": [\"$(cidr_of "$peer")\"]"

  if (( use_hdr )); then
    u2t_next="hdr_c"
    hdr_node="    { \"name\": \"hdr_c\", \"type\": \"HeaderClient\", \"settings\": { \"data\": \"src_context->port\" }, \"next\": \"bridge2\" },"
  fi
  if (( use_mux )); then
    rev_entry="mux_s"
    mux_node="    { \"name\": \"mux_s\", \"type\": \"MuxServer\", \"settings\": {}, \"next\": \"reverse_server\" },"
  fi

  cat <<EOF
{
  "name": "iran_reverse_udp_$tag",
  "nodes": [
    { "name": "users_in_udp", "type": "UdpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $port_expr }, "next": "udp_over_tcp" },
    { "name": "udp_over_tcp", "type": "UdpOverTcpClient", "settings": {}, "next": "$u2t_next" },
${hdr_node:+${hdr_node}
}    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" } },
    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" } },
    { "name": "reverse_server", "type": "ReverseServer", "settings": {}, "next": "bridge1" },
${mux_node:+${mux_node}
}    { "name": "kharej_in", "type": "TcpListener",
      "settings": { "address": "$LISTEN_ADDR", "port": $t, "nodelay": true$wl }, "next": "$rev_entry" }
  ]
}
EOF
}

cfg_rev_client_udp_smart() { # tag tunnel_port iran_ip use_mux use_header single_port_or_0 mux_conns
  local tag=$1 t=$2 iran=$3 use_mux=$4 use_hdr=$5 single_p=$6 mux_conns=$7
  local out_port="$single_p" bridge1_next="udp_over_tcp" hdr_node="" rev_next="iran_out" mux_node=""
  local min_udp=$(( MIN_UNUSED > 4 ? 4 : MIN_UNUSED ))

  if (( use_hdr )); then
    out_port="\"dest_context->port\""
    bridge1_next="hdr_s"
    hdr_node="    { \"name\": \"hdr_s\", \"type\": \"HeaderServer\", \"settings\": { \"override\": \"dest_context->port\" }, \"next\": \"udp_over_tcp\" },"
  fi
  if (( use_mux )); then
    rev_next="mux_c"
    mux_node="    $(mux_client_node_json "mux_c" "iran_out" "$mux_conns"),"
  fi

  cat <<EOF
{
  "name": "kharej_reverse_udp_$tag",
  "nodes": [
    { "name": "core_out_udp", "type": "UdpConnector",
      "settings": { "address": "127.0.0.1", "port": $out_port } },
    { "name": "udp_over_tcp", "type": "UdpOverTcpServer", "settings": {}, "next": "core_out_udp" },
${hdr_node:+${hdr_node}
}    { "name": "bridge1", "type": "Bridge", "settings": { "pair": "bridge2" }, "next": "$bridge1_next" },
    { "name": "bridge2", "type": "Bridge", "settings": { "pair": "bridge1" }, "next": "reverse_client" },
    { "name": "reverse_client", "type": "ReverseClient", "settings": { "minimum-unused": $min_udp }, "next": "$rev_next" },
${mux_node:+${mux_node}
}    { "name": "iran_out", "type": "TcpConnector",
      "settings": { "nodelay": true, "address": "$iran", "port": $t } }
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
  [[ $transport == mux ]] && use_mux=1

  if ipv6_supported; then
    LISTEN_ADDR="::"
    IPV6=1
  else
    LISTEN_ADDR="0.0.0.0"
    IPV6=0
    warn "IPv6 is not available on this kernel; public listeners stay IPv4-only (0.0.0.0)."
  fi
  rm -f "$WW_DIR"/config_*.json

  local files=() consolidated=() low_ports=() i=0 p t f
  for p in "${PORTS[@]}"; do
    i=$((i + 1))
    t=$((base + i))
    if [[ $transport == raw ]] || (( p < 10 )); then
      low_ports+=("$p:$t:$((base + 500 + i))")
    else
      consolidated+=("$p")
    fi
  done

  # 1) Consolidated TCP (>=10) when transport is mux or preconnect
  if (( ${#consolidated[@]} > 0 )); then
    local use_hdr=0 single_p=0
    (( ${#consolidated[@]} > 1 )) && use_hdr=1 || single_p=${consolidated[0]}
    f="config_tcp_tunnel.json"
    case "$role-$mode" in
      server-reverse) cfg_rev_server_tcp_smart "tunnel" "$base" "$peer" "$use_mux" "$use_hdr" "${consolidated[@]}" ;;
      client-reverse) cfg_rev_client_tcp_smart "tunnel" "$base" "$peer" "$use_mux" "$use_hdr" "$single_p" "$mux_conns" ;;
      server-direct)  cfg_dir_server_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_hdr" "$mux_conns" "${consolidated[@]}" ;;
      client-direct)  cfg_dir_client_tcp_smart "tunnel" "$base" "$peer" "$transport" "$use_hdr" "$single_p" ;;
    esac > "$WW_DIR/$f"
    files+=("$f")

    if [[ $udp == 1 && $mode == reverse ]]; then
      f="config_udp_tunnel.json"
      case "$role" in
        server) cfg_rev_server_udp_smart "tunnel" "$((base + 500))" "$peer" "$use_mux" "$use_hdr" "${consolidated[@]}" ;;
        client) cfg_rev_client_udp_smart "tunnel" "$((base + 500))" "$peer" "$use_mux" "$use_hdr" "$single_p" "$mux_conns" ;;
      esac > "$WW_DIR/$f"
      files+=("$f")
    fi
  fi

  # 2) Individual per-port TCP configs (raw mode or ports < 10)
  local entry tp utp
  for entry in "${low_ports[@]}"; do
    IFS=':' read -r p tp utp <<< "$entry"
    f="config_tcp_$p.json"
    case "$role-$mode" in
      server-reverse) cfg_rev_server_tcp_smart "$p" "$tp" "$peer" 0 0 "$p" ;;
      client-reverse) cfg_rev_client_tcp_smart "$p" "$tp" "$peer" 0 0 "$p" "$mux_conns" ;;
      server-direct)  cfg_dir_server_tcp_smart "$p" "$tp" "$peer" "raw" 0 "$mux_conns" "$p" ;;
      client-direct)  cfg_dir_client_tcp_smart "$p" "$tp" "$peer" "raw" 0 "$p" ;;
    esac > "$WW_DIR/$f"
    files+=("$f")

    if [[ $udp == 1 && $mode == reverse ]]; then
      f="config_udp_$p.json"
      case "$role" in
        server) cfg_rev_server_udp_smart "$p" "$utp" "$peer" 0 0 "$p" ;;
        client) cfg_rev_client_udp_smart "$p" "$utp" "$peer" 0 0 "$p" "$mux_conns" ;;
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

  write_core_json "${files[@]}"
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

apply_firewall_rules() {
  local role=$1 mode=$2 udp=$3
  compute_tunnel_ports "$BASE" "$udp" "$mode" "$TRANSPORT"
  if [[ $role == server ]]; then
    open_firewall tcp "${PORTS[@]}"
    [[ $udp == 1 ]] && open_firewall udp "${PORTS[@]}"
    if [[ $mode == reverse ]]; then
      open_firewall tcp "${TUNNEL_TCP_PORTS[@]}"
      [[ $udp == 1 ]] && open_firewall tcp "${TUNNEL_UDP_PORTS[@]}"
    fi
  else
    if [[ $mode == direct ]]; then
      open_firewall tcp "${TUNNEL_TCP_PORTS[@]}"
      [[ $udp == 1 ]] && open_firewall udp "${TUNNEL_UDP_PORTS[@]}"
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
  generate_configs "$ROLE" "$MODE" "$UDP" "$BASE" "$PEER" "$TRANSPORT"
  save_state "$ROLE"
  tune_sysctl
  apply_firewall_rules "$ROLE" "$MODE" "$UDP"
  check_ufw_ipv6
  create_service
  sleep 2
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "Tunnel restarted with optimized settings (transport: $TRANSPORT)."
  else
    err "Service did not start -> journalctl -u $SERVICE_NAME -n 50"
  fi
  info "IPv6 dual-stack listening: $( [[ $IPV6 == 1 ]] && echo enabled || echo 'not available on this kernel')"
  info "Run this option on BOTH servers so transport modes match."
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

choose_transport() {
  echo
  echo -e "${BOLD}Transport optimization:${NC}"
  echo "  1) Mux        (Persistent warm carrier pool, fastest browsing & single tunnel port) [recommended]"
  if [[ $MODE == direct ]]; then
    echo "  2) PreConnect (Pre-warmed dedicated socket per user, zero HOL blocking; client-speaks-first)"
    echo "  3) Raw        (1:1 plain TCP, supports server-speaks-first like SMTP/DB)"
  else
    echo "  2) Raw        (Dedicated socket per user, zero Mux HOL; uses MIN_UNUSED=$MIN_UNUSED/worker)"
  fi
  local c; read -rp "Select [1]: " c
  if [[ $MODE == direct ]]; then
    case "${c:-1}" in
      2) TRANSPORT=preconnect ;;
      3) TRANSPORT=raw ;;
      *) TRANSPORT=mux ;;
    esac
  else
    case "${c:-1}" in
      2) TRANSPORT=raw ;;
      *) TRANSPORT=mux ;;
    esac
  fi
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
  local hint="TCP uses BASE, UDP uses BASE+500"
  [[ $MODE == direct && $UDP == 1 ]] && hint="TCP uses BASE, UDP uses BASE+i"
  [[ $TRANSPORT == raw ]] && hint="port #i uses BASE+i"
  while true; do
    ask "Tunnel base port ($hint)" "${1:-20000}"
    if valid_port "$REPLY"; then
      max_needed=$((10#$REPLY + n + extra))
      if (( max_needed <= 65535 )); then
        if tunnel_port_overlaps_user_ports "$REPLY" "$UDP" "$MODE" "$TRANSPORT"; then
          err "A tunnel port conflicts with one of your forwarded ports (${PORTS[*]}). Choose a different base port."
          continue
        fi
        BASE=$((10#$REPLY))
        break
      fi
    fi
    err "Invalid base port (BASE + ports count + $extra must be <= 65535)."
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
    printf 'INSTALLED=%q\n' "$now"
  } > "$STATE_FILE"
}

load_state() {
  unset ROLE MODE TRANSPORT UDP BASE PEER PORTS IPV6 MIN_UNUSED MUX_CONNS WORKERS INSTALLED
  # shellcheck disable=SC1090
  source "$STATE_FILE"
  MIN_UNUSED="${MIN_UNUSED:-8}"
  WORKERS="${WORKERS:-0}"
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
    for p in "${TUNNEL_TCP_PORTS[@]}" "${TUNNEL_UDP_PORTS[@]}"; do
      port_in_use tcp "$p" && { warn "Tunnel TCP port $p is already in use on this server."; busy=1; }
    done
  fi
  (( busy )) && ! ask_yn "Continue anyway?" n && return

  install_common_core || return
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
  echo
  warn "Use EXACTLY the same mode, transport, ports (same order if Raw), UDP option and base port as the Iran server."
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
    for p in "${TUNNEL_TCP_PORTS[@]}"; do
      port_in_use tcp "$p" && { warn "Tunnel TCP port $p is already in use on this server."; busy=1; }
    done
    if [[ $UDP == 1 ]]; then
      for p in "${TUNNEL_UDP_PORTS[@]}"; do
        port_in_use udp "$p" && { warn "Tunnel UDP port $p is already in use on this server."; busy=1; }
      done
    fi
    (( busy )) && ! ask_yn "Continue anyway?" n && return
  fi

  install_common_core || return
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
  echo -e " Mode         : $MODE ($TRANSPORT)"
  echo -e " Ports        : $(format_ports_preview "${PORTS[@]}")"
  echo -e " UDP          : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo -e " IPv6         : $( [[ $IPV6 == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available on this kernel')"
  echo -e " Base port    : $BASE  (TCP tunnel: $(format_ports_preview "${TUNNEL_TCP_PORTS[@]}"))"
  [[ $UDP == 1 ]] && echo -e " UDP tunnel   : $(format_ports_preview "${TUNNEL_UDP_PORTS[@]}") ($TUNNEL_UDP_PROTO)"
  [[ $TRANSPORT == mux ]] && echo -e " Mux pool     : $(compute_mux_conns) carrier(s)/worker x $(cpu_count) core(s)"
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
  echo " Mode      : $MODE (${TRANSPORT:-raw})"
  echo " Ports     : $PORTS"
  echo " UDP       : $( [[ $UDP == 1 ]] && echo enabled || echo disabled)"
  echo " IPv6      : $( [[ ${IPV6:-0} == 1 ]] && echo 'enabled (dual-stack ::)' || echo 'not available / not recorded (run Optimize to refresh)')"
  echo " Base port : $BASE"
  [[ ${TRANSPORT:-raw} == mux ]] && echo " Mux pool  : $(compute_mux_conns) carrier(s)/worker x $(cpu_count) core(s)"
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
    echo "  0) Exit"
    echo
    local c; read -rp "Select an option: " c
    case $c in
      1) install_server; pause ;;
      2) install_client; pause ;;
      3) show_status ;;
      4) uninstall_tunnel; pause ;;
      5) optimize_existing; pause ;;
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
