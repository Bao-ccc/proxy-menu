#!/usr/bin/env bash
# proxy-menu.sh — VPS 多协议菜单式安装脚本（自用）
# 参考 yonggekkk/sing-box-yg、fscarmen/sing-box、233boy 的做法整合：
# 菜单选装（不全装）、端口随机或自填、证书自动申请续期、伪装目标候选池实测。
# 目标系统：Debian 12/13（amd64/arm64）。核心用官方发布版，自动追最新版 + 校验摘要。
set -uo pipefail

SCRIPT_VERSION="0.4.25"
XRAY_VERSION="${XRAY_VERSION:-}"         # 留空=自动取最新稳定版
XRAY_FALLBACK="26.11.9"        # API 拿不到最新稳定版时的兜底
SINGBOX_VERSION="${SINGBOX_VERSION:-}"   # 留空=安装/更新时自动取 GitHub 最新版（含 beta，用户追更快）
SINGBOX_FALLBACK="1.15.0-beta.2"         # API 拿不到最新版时的兜底

PM_HOME="${PM_HOME:-/etc/proxy-menu}"
PM_BIN_DIR="${PM_BIN_DIR:-/etc/proxy-menu/bin}"  # 独立目录，不碰系统/x-ui 已有核心
PM_SYSTEMD_DIR="${PM_SYSTEMD_DIR:-/etc/systemd/system}"
PM_STATE="$PM_HOME/state.json"
PM_CERT_DIR="$PM_HOME/cert"
PM_ACME_HOME="$PM_HOME/acme"
XRAY_BIN="$PM_BIN_DIR/xray"
SINGBOX_BIN="$PM_BIN_DIR/sing-box"
SUDOKU_BIN="$PM_BIN_DIR/sudoku"

# REALITY / ShadowTLS 伪装目标候选池（定版）。apple/icloud/microsoft 不进默认池：
# 新版 Xray 对偷这些目标打印警告，称极易导致 IP 被封。手动填仍可装，只提醒不拦截。
TARGET_POOL=(
  www.samsung.com www.nvidia.com developer.nvidia.com
  www.ti.com www.autodesk.com www.intel.com addons.mozilla.org
  www.sony.co.jp www.softbank.jp www.asus.com
  www.gigabyte.com www.lg.com www.dell.com www.hp.com
  www.oracle.com www.ibm.com www.cisco.com
  www.mozilla.org www.booking.com www.kddi.com www.tsmc.com
)

# ---------- 输出 ----------
if [[ -n "${NO_COLOR:-}" || ! -t 1 ]]; then
  c_red=""; c_org=""; c_grn=""; c_yel=""; c_cyn=""; c_off=""
else
  c_red=$'\033[31m'; c_org=$'\033[1;37m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_cyn=$'\033[1;36m'; c_off=$'\033[0m'
fi
info()  { printf '%s[*]%s %s\n' "$c_cyn" "$c_off" "$*"; }
ok()    { printf '%s[✓]%s %s\n' "$c_grn" "$c_off" "$*"; }
warn()  { printf '%s[!]%s %s\n' "$c_yel" "$c_off" "$*" >&2; }
err()   { printf '%s[x]%s %s\n' "$c_red" "$c_off" "$*" >&2; }
ask()   { local p="$1" v; if ! read -r -p "$p" v; then [[ -n "${PM_INSTALL:-}" ]] && exit 1; exit 0; fi; printf '%s' "$v"; }
ask_secret() { local p="$1" v; read -r -s -p "$p" v; echo >&2; printf '%s' "$v"; }

# ---------- 状态 ----------
state_init() {
  mkdir -p "$PM_HOME" "$PM_CERT_DIR" "$PM_BIN_DIR"
  chmod 700 "$PM_HOME" 2>/dev/null || true
  if [[ ! -f "$PM_STATE" ]]; then
    cat >"$PM_STATE" <<'JSON'
{"version":1,"domain":"","cert_mode":"","cert_insecure":false,
 "public_ipv4":"","public_ipv6":"","protocols":{}}
JSON
    chmod 600 "$PM_STATE"
  elif ! jq -e . "$PM_STATE" >/dev/null 2>&1; then
    err "state.json 已损坏，菜单显示可能不准；请从备份恢复（菜单24）或检查 $PM_HOME/state-before-delete.json"
  fi
}
state_get() { jq -r "$1 // empty" "$PM_STATE" 2>/dev/null; }
state_set() { # state_set <jq路径> <JSON值>
  local tmp; tmp="$(mktemp)"
  jq "$1 = $2" "$PM_STATE" >"$tmp" && mv "$tmp" "$PM_STATE" && chmod 600 "$PM_STATE"
}
state_set_str() { # state_set_str <jq路径> <字符串>
  local tmp; tmp="$(mktemp)"
  jq --arg v "$2" "$1 = \$v" "$PM_STATE" >"$tmp" && mv "$tmp" "$PM_STATE" && chmod 600 "$PM_STATE"
}
proto_exists() { [[ "$(jq -r --arg k "$1" '.protocols | has($k)' "$PM_STATE")" == "true" ]]; }
proto_get() { jq -r --arg k "$1" --arg f "$2" '.protocols[$k][$f] // empty' "$PM_STATE"; }
proto_set() { # proto_set <协议键> <JSON对象>
  local tmp; tmp="$(mktemp)"
  jq --arg k "$1" --argjson v "$2" '.protocols[$k] = $v' "$PM_STATE" >"$tmp" \
    && mv "$tmp" "$PM_STATE" && chmod 600 "$PM_STATE"
}
proto_del() {
  local tmp; tmp="$(mktemp)"
  jq --arg k "$1" 'del(.protocols[$k])' "$PM_STATE" >"$tmp" \
    && mv "$tmp" "$PM_STATE" && chmod 600 "$PM_STATE"
}

# ---------- 系统 ----------
check_system() {
  if [[ "${PM_SKIP_ROOT:-0}" != "1" && $EUID -ne 0 ]]; then
    err "请用 root 运行（sudo -i 后再运行）"; return 1
  fi
  local id="" ver=""
  [[ -r /etc/os-release ]] && { . /etc/os-release; id="${ID:-}"; ver="${VERSION_ID:-}"; }
  if [[ "$id" == "debian" && ( "$ver" == "12" || "$ver" == "13" ) ]]; then
    ok "系统 Debian $ver，符合适配目标"
  else
    warn "系统 ${id:-未知} ${ver:-}，本脚本以 Debian 12/13 为适配目标，其余尽力兼容"
    [[ "$(ask '继续？[回车否/1是] ')" =~ ^1$ ]] || return 1
  fi
  case "$(uname -m)" in
    x86_64) ARCH_XRAY="64"; ARCH_SING="amd64" ;;
    aarch64|arm64) ARCH_XRAY="arm64-v8a"; ARCH_SING="arm64" ;;
    *) err "不支持的架构 $(uname -m)"; return 1 ;;
  esac
}
install_deps() {
  local need=()
  for c in curl jq openssl unzip tar ss nft python3; do
    command -v "$c" >/dev/null 2>&1 || need+=("$c")
  done
  command -v wg >/dev/null 2>&1 || need+=(wireguard-tools)
  command -v socat >/dev/null 2>&1 || need+=(socat)
  command -v qrencode >/dev/null 2>&1 || need+=(qrencode)
  [[ ${#need[@]} -eq 0 ]] && return 0
  info "安装依赖：${need[*]}"
  apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    curl jq openssl unzip tar iproute2 nftables wireguard-tools socat qrencode ca-certificates python3
}

# ---------- 工具 ----------
rand_hex() { openssl rand -hex "${1:-8}"; }
rand_pass() { openssl rand -base64 24 | tr -d '/+=' | cut -c1-24; }
urlenc() { jq -rn --arg v "$1" '$v|@uri'; }
public_ip() { # public_ip 4|6
  local v="$1" ip=""
  ip="$(curl -"$v" -fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"
  [[ -z "$ip" && "$v" == "6" ]] && ip="$(curl -6 -fsS --max-time 8 https://api64.ipify.org 2>/dev/null || true)"
  printf '%s' "$ip"
}
refresh_public_ips() {
  local v4 v6
  v4="$(public_ip 4)"; v6="$(public_ip 6)"
  [[ "$v4" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && state_set_str '.public_ipv4' "$v4"
  [[ "$v6" == *:* ]] && state_set_str '.public_ipv6' "$v6"
  info "公网 IPv4：${v4:-无}  IPv6：${v6:-无}"
}

# ---------- 端口 ----------
port_in_use() { # port_in_use <tcp|udp> <端口>：系统监听或状态里已占用
  local proto="$1" port="$2"
  local flags="t"; [[ "$proto" == "udp" ]] && flags="u"; [[ "$proto" == "both" ]] && flags="tu"
  if ss -ln"$flags" 2>/dev/null | grep -qE "[:.]${port} "; then
    return 0
  fi
  # 保留端口：订阅、伪装站、acme、ShadowTLS 内层、Hy2 跳跃范围
  local subp; subp="$(state_get '.sub_port')"
  [[ "$port" == "$subp" || "$port" == "18080" || "$port" == "80" ]] && return 0
  jq -e --argjson p "$port" '[.protocols[] | .inner_port // empty] | index($p)' "$PM_STATE" >/dev/null 2>&1 && return 0
  local hop; hop="$(state_get '.protocols.hysteria2.hop')"
  if [[ "$hop" =~ ^([0-9]+)-([0-9]+)$ ]] && (( port >= BASH_REMATCH[1] && port <= BASH_REMATCH[2] )); then return 0; fi
  [[ -f "$PM_HOME/relay.txt" ]] && grep -q "^$port " "$PM_HOME/relay.txt" && return 0
  local used
  used="$(jq -r --arg p "$proto" \
    '[.protocols[] | select(.net == $p or .net == "both" or $p == "both") | .port] | .[]' "$PM_STATE" 2>/dev/null)"
  grep -qx "$port" <<<"$used"
}
random_port() { # random_port <tcp|udp>
  local p tries=0
  while (( tries < 100 )); do
    p="$(shuf -i 10000-65535 -n 1)"
    port_in_use "$1" "$p" || { printf '%s' "$p"; return 0; }
    tries=$((tries+1))
  done
  err "随机端口连续冲突，请检查端口占用"; return 1
}
ask_port() { # ask_port <tcp|udp> <协议名> -> 输出端口
  local proto="$1" name="$2" input port
  if [[ -n "${PM_REINSTALL_PORT:-}" ]]; then printf '%s' "$PM_REINSTALL_PORT"; return 0; fi
  if [[ -n "${PM_AUTO:-}" ]]; then random_port "$proto"; return; fi
  while true; do
    input="$(ask "$name 端口（回车/r=随机 10000-65535，填数字=自定义）：")"
    if [[ -z "$input" || "$input" == "r" || "$input" == "R" ]]; then
      port="$(random_port "$proto")" || return 1
    elif [[ "$input" =~ ^[0-9]{1,5}$ ]] && (( 10#$input >= 1 && 10#$input <= 65535 )); then
      port=$((10#$input))
      if port_in_use "$proto" "$port"; then
        warn "$proto/$port 已被占用，换一个"; continue
      fi
    else
      warn "端口无效，请输入 1-65535 或回车随机"; continue
    fi
    printf '%s' "$port"; return 0
  done
}

# ---------- 伪装目标实测 ----------
# 合格条件：TLS1.3 + h2、跳转不去别的域名。输出延迟毫秒，不合格返回非零。
test_target() {
  local d="$1" out ver code loc host t
  out="$(curl -sI --tlsv1.3 --http2 --max-time 10 \
    -o /dev/null -w '%{http_version}|%{http_code}|%{redirect_url}|%{time_appconnect}' \
    "https://$d/" 2>/dev/null)" || return 1
  IFS='|' read -r ver code loc t <<<"$out"
  [[ "$ver" == "2" ]] || return 1
  if [[ -n "${loc:-}" ]]; then
    host="$(sed -E 's#https?://([^/]+)/?.*#\1#' <<<"$loc")"
    [[ "$host" == "$d" ]] || return 1
  fi
  awk -v t="$t" 'BEGIN{printf "%d", t*1000}'
}
target_warn() {
  case "$1" in
    *apple*|*icloud*|*microsoft*|*.cn|*.ru|*.ir)
      warn "$1 在新版 Xray 警告名单里（偷这类目标被指更易封 IP），你确认要用就继续" ;;
  esac
}
pick_target() { # pick_target <已用目标(可空)> -> 输出域名
  if [[ -n "${PM_REINSTALL_TARGET:-}" ]]; then printf '%s' "$PM_REINSTALL_TARGET"; return 0; fi
  local exclude="${1:-}" input d ms best="" best_ms=999999; local -a cand=() cand_ms=()
  if [[ -n "${PM_AUTO:-}" ]]; then input=""; else
  input="$(ask '伪装目标域名（回车=候选池自动实测选最快的，填域名=用你的）：')"
  if [[ -n "$input" ]]; then
    target_warn "$input"
    if ms="$(test_target "$input")"; then
      ok "$input 实测合格，握手约 ${ms}ms"
    else
      warn "$input 实测未通过（TLS1.3/h2/跳转），仍按你的选择使用"
    fi
    printf '%s' "$input"; return 0
  fi
  fi
  info "实测候选池（在 VPS 上测，延迟低者胜）..." >&2
  for d in "${TARGET_POOL[@]}"; do
    [[ "$d" == "$exclude" ]] && continue
    if ms="$(test_target "$d")"; then
      printf '  %-24s %sms\n' "$d" "$ms" >&2
      cand+=("$d"); cand_ms+=("$ms"); if (( ms < best_ms )); then best_ms="$ms"; best="$d"; fi
    else
      printf '  %-24s 不合格\n' "$d" >&2
    fi
  done
  [[ -n "$best" ]] || { err "候选池全部实测失败，请手动填一个域名重试"; return 1; }
  local -a near=(); local i; for i in "${!cand[@]}"; do (( cand_ms[i] * 2 <= best_ms * 3 )) && near+=("${cand[i]}"); done
  (( ${#near[@]} > 0 )) && best="${near[RANDOM % ${#near[@]}]}"
  ok "选中 $best（约 ${best_ms}ms）" >&2
  printf '%s' "$best"
}

# ---------- 证书 ----------
cert_ready() { [[ -s "$PM_CERT_DIR/fullchain.pem" && -s "$PM_CERT_DIR/privkey.pem" ]]; }
sub_https_ready() { [[ -n "$(state_get '.domain')" ]] && cert_ready; }
cert_expiry() {
  cert_ready || { printf '无证书'; return; }
  openssl x509 -in "$PM_CERT_DIR/fullchain.pem" -noout -enddate 2>/dev/null | cut -d= -f2
}
make_selfsigned() { # make_selfsigned <域名或IP>
  local name="${1:-proxy.local}"
  local san="DNS:$name"
  [[ "$name" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$name" == *:* ]] && san="IP:$name"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$PM_CERT_DIR/privkey.pem" -out "$PM_CERT_DIR/fullchain.pem" \
    -days 825 -subj "/CN=$name" -addext "subjectAltName=$san" >/dev/null 2>&1
  chmod 600 "$PM_CERT_DIR/privkey.pem"
  state_set_str '.cert_mode' 'selfsigned'
  state_set '.cert_insecure' 'true'
  warn "已生成自签证书，客户端需跳过验证或固定指纹："
  openssl x509 -in "$PM_CERT_DIR/fullchain.pem" -noout -fingerprint -sha256
}
install_acme() {
  [[ -x "$PM_ACME_HOME/acme.sh" ]] && return 0
  info "安装 acme.sh（证书自动申请/续期）"
  local tmp; tmp="$(mktemp -d)"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$tmp/acme.tgz" \
    https://github.com/acmesh-official/acme.sh/archive/refs/tags/3.1.8.tar.gz \
    || { err "acme.sh 下载失败"; return 1; }
  echo "86aaff8ad8b4fd1c93a3fd376d2f7a90640d904fd84ccb28fdb60bdd72a1a3a7  $tmp/acme.tgz" \
    | sha256sum -c - >/dev/null 2>&1 || { err "acme.sh 校验失败，拒绝安装"; return 1; }
  tar -xzf "$tmp/acme.tgz" -C "$tmp" --strip-components=1 --no-same-owner --no-same-permissions \
    || { err "acme.sh 解包失败"; return 1; }
  (cd "$tmp" && ./acme.sh --install --home "$PM_ACME_HOME" \
     --config-home "$PM_ACME_HOME/config" --cert-home "$PM_ACME_HOME/certs" \
     --no-cron --no-profile >/dev/null) || { err "acme.sh 安装失败"; return 1; }
  rm -rf "$tmp"
  # 续期用 systemd 定时器，不依赖 cron（Debian 13 默认不一定有 cron）
  cat >"$PM_SYSTEMD_DIR/proxy-menu-cert.service" <<EOF
[Unit]
Description=proxy-menu certificate renewal
After=network-online.target
[Service]
Type=oneshot
ExecStart=$PM_ACME_HOME/acme.sh --cron --home $PM_ACME_HOME --config-home $PM_ACME_HOME/config
EOF
  cat >"$PM_SYSTEMD_DIR/proxy-menu-cert.timer" <<'EOF'
[Unit]
Description=Daily proxy-menu certificate renewal check
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable --now proxy-menu-cert.timer 2>/dev/null || true
}
cert_reload_cmd() { # 含订阅服务，续期后刷新证书
  printf 'systemctl restart proxy-menu-xray proxy-menu-singbox proxy-menu-sub 2>/dev/null || true'
}
allow_acme_http() { # 80 端口验证/续期需要本机防火墙放行 80（云安全组仍需手动放行）
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port=80/tcp >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
  # nft 自有表在 apply_firewall 里随 acme-http 一并放行 80，续期时不靠临时规则
}
issue_cert() { # issue_cert <域名> <http|cf>
  local domain="$1" mode="$2"
  install_acme || return 1
  local acme=("$PM_ACME_HOME/acme.sh" --home "$PM_ACME_HOME"
              --config-home "$PM_ACME_HOME/config" --cert-home "$PM_ACME_HOME/certs"
              --server letsencrypt)
  # 已有同域名证书直接复用，避免触发 Let's Encrypt 频率限制
  if [[ ! -f "$PM_ACME_HOME/certs/${domain}_ecc/fullchain.cer" ]]; then
    if [[ "$mode" == "cf" ]]; then
      local token; token="$(ask_secret 'Cloudflare API Token（只存本机，输入不回显）：')"
      [[ -n "$token" ]] || { err "未填 Token"; return 1; }
      CF_Token="$token" "${acme[@]}" --issue --dns dns_cf -d "$domain" \
        --keylength ec-384 || { err "DNS 验证申请失败"; return 1; }
    else
      allow_acme_http
      info "用 80 端口验证申请证书（临时占用，签完即释放；域名若在 Cloudflare 须关代理/灰云，云安全组须放行 80）"
      "${acme[@]}" --issue --standalone -d "$domain" --keylength ec-384 \
        || { err "申请失败：检查域名解析是否指向本机、80 端口是否被占/被安全组拦"; return 1; }
    fi
  else
    info "复用已有证书 $domain"
  fi
  "${acme[@]}" --install-cert -d "$domain" --ecc \
    --fullchain-file "$PM_CERT_DIR/fullchain.pem" \
    --key-file "$PM_CERT_DIR/privkey.pem" \
    --reloadcmd "$(cert_reload_cmd)" >/dev/null \
    || { err "证书安装失败。排查：1) 域名 A 记录是否指向本机公网 IP 2) 云安全组是否放行 TCP 80 3) Cloudflare 是否关了代理（灰云）"; return 1; }
  chmod 600 "$PM_CERT_DIR/privkey.pem"
  state_set_str '.domain' "$domain"
  state_set_str '.cert_mode' "acme-$mode"
  state_set '.cert_insecure' 'false'
  ok "证书就绪：$domain，到期 $(cert_expiry)，自动续期已开"
}
# 需要证书的协议安装前调用：已有证书直接用，没有就问域名。
ensure_cert() {
  cert_ready && { info "使用已有证书（$(state_get '.domain')，到期 $(cert_expiry)）"; return 0; }
  echo "该协议需要证书。填一个已解析到本机的域名自动申请（Let's Encrypt，自动续期）；"
  echo "直接回车则用自签证书（客户端跳过验证）。代理域名建议与博客等主站分开。"
  local domain="${PM_DOMAIN:-}"; [[ -z "$domain" ]] && domain="$(ask '域名：')"
  if [[ -z "$domain" ]]; then
    make_selfsigned "$(state_get '.public_ipv4')"; return 0
  fi
  # 解析检查：域名应指向本机公网 IP
  local resolved my4 my6
  resolved="$(getent ahosts "$domain" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ' ')"
  my4="$(state_get '.public_ipv4')"; my6="$(state_get '.public_ipv6')"
  if [[ -n "$resolved" && "$resolved" != *"$my4"* && ( -z "$my6" || "$resolved" != *"$my6"* ) ]]; then
    warn "域名 $domain 解析到：$resolved，本机公网：$my4 $my6，对不上（Cloudflare 橙云代理也会这样，须改灰云/DNS only）"
    [[ "$(ask '仍继续申请？[回车否/1是] ')" =~ ^1$ ]] || return 1
  fi
  echo "验证方式：1) 80 端口验证（默认）  2) Cloudflare DNS 验证（可签泛域名）"
  local m; m="$(ask '选择 [1]：')"
  if [[ "$m" == "2" ]]; then issue_cert "$domain" cf; else issue_cert "$domain" http; fi
}

# ---------- 核心下载（自动追最新版 + GitHub 摘要校验） ----------
github_digest() { # github_digest <repo> <tag> <资产名>
  curl -fsSL --max-time 20 "https://api.github.com/repos/$1/releases/tags/$2" 2>/dev/null \
    | jq -r --arg n "$3" '.assets[] | select(.name == $n) | .digest // empty' \
    | sed 's/^sha256://'
}
download_verified() { # download_verified <url> <repo> <tag> <资产名> <输出文件>
  local url="$1" repo="$2" tag="$3" name="$4" out="$5" digest actual
  curl -fsSL --max-time 300 -o "$out" "$url" || { err "下载失败 $url"; return 1; }
  digest="$(github_digest "$repo" "$tag" "$name")"
  if [[ -n "$digest" ]]; then
    actual="$(sha256sum "$out" | awk '{print $1}')"
    [[ "$actual" == "$digest" ]] || { err "摘要校验失败 $name，已删除"; rm -f "$out"; return 1; }
    ok "$name 摘要校验通过"
  else
    err "未能取得 $name 的官方摘要，拒绝安装（稍后重试）"; rm -f "$out"; return 1
  fi
}
install_xray() {
  [[ -n "$XRAY_VERSION" ]] || resolve_versions
  # 已有核心不静默升级，升级只走菜单23（带确认与回滚）
  [[ "${PM_FORCE_INSTALL:-0}" != "1" && -x "$XRAY_BIN" ]] && return 0
  info "安装 Xray-core v$XRAY_VERSION"
  local name="Xray-linux-${ARCH_XRAY}.zip" tmp; tmp="$(mktemp -d)"
  download_verified "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/$name" \
    "XTLS/Xray-core" "v$XRAY_VERSION" "$name" "$tmp/$name" || return 1
  unzip -oq "$tmp/$name" -d "$tmp" && install -m 755 "$tmp/xray" "$XRAY_BIN"
  rm -rf "$tmp"
  ok "Xray $("$XRAY_BIN" version | head -1)"
}
# 取 GitHub 最新 release tag；$1=repo $2=兜底版本 $3=pre 含预发布（sing-box 追 beta 用）
latest_release() {
  local tag filter='[.[] | select(.draft|not)][0]'
  [[ "${3:-}" == "pre" ]] || filter='[.[] | select(.draft|not) | select(.prerelease|not)][0]'
  tag="$(curl -fsSL --max-time 15 "https://api.github.com/repos/$1/releases?per_page=10" 2>/dev/null \
        | jq -r "$filter.tag_name // empty" 2>/dev/null)"
  tag="${tag#v}"
  if [[ "$tag" =~ ^[0-9] ]]; then echo "$tag"; else echo "$2"; fi
}
resolve_versions() {
  [[ -z "$SINGBOX_VERSION" ]] && SINGBOX_VERSION="$(latest_release SagerNet/sing-box "$SINGBOX_FALLBACK" pre)"
  [[ -z "$XRAY_VERSION" ]] && XRAY_VERSION="$(latest_release XTLS/Xray-core "$XRAY_FALLBACK")"
}

install_singbox() {
  [[ -n "$SINGBOX_VERSION" ]] || resolve_versions
  [[ "${PM_FORCE_INSTALL:-0}" != "1" && -x "$SINGBOX_BIN" ]] && return 0
  info "安装 sing-box v$SINGBOX_VERSION"
  local name="sing-box-${SINGBOX_VERSION}-linux-${ARCH_SING}.tar.gz" tmp; tmp="$(mktemp -d)"
  download_verified "https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/$name" \
    "SagerNet/sing-box" "v$SINGBOX_VERSION" "$name" "$tmp/$name" || return 1
  tar -xzf "$tmp/$name" -C "$tmp" --strip-components=1 \
    && install -m 755 "$tmp/sing-box" "$SINGBOX_BIN"
  rm -rf "$tmp"
  ok "sing-box $("$SINGBOX_BIN" version | head -1)"
}

# ---------- 防火墙：只放行选中协议的端口 ----------
apply_firewall() {
  local tcp_ports udp_ports
  tcp_ports="$(jq -r '[.protocols[] | select(.net=="tcp" or .net=="both") | .port] | unique | join(",")' "$PM_STATE")"
  udp_ports="$(jq -r '[.protocols[] | select(.net=="udp" or .net=="both") | .port] | unique | join(",")' "$PM_STATE")"
  # acme 80 端口验证续期时也要能进 80，否则证书 60 天后悄悄续不上
  local sub_port; sub_port="$(state_get '.sub_port')"
  if [[ -n "$sub_port" ]]; then
    case ",$tcp_ports," in *",$sub_port,"*) ;; *) tcp_ports="${tcp_ports:+$tcp_ports,}$sub_port" ;; esac
  fi
  if [[ "$(state_get '.cert_mode')" == "acme-http" ]]; then
    case ",$tcp_ports," in *,80,*) ;; *) tcp_ports="${tcp_ports:+$tcp_ports,}80" ;; esac
  fi
  # Hy2 端口跳跃：nft 重定向范围端口到 Hy2 监听端口（与 ufw 并存）
  local hop; hop="$(state_get '.protocols.hysteria2.hop')"
  if [[ -n "$hop" && "${PM_NO_SYSTEMD:-0}" != "1" ]]; then
    local hyport; hyport="$(proto_get hysteria2 port)"
    nft delete table inet proxy_menu_hop 2>/dev/null || true
    nft add table inet proxy_menu_hop
    nft add chain inet proxy_menu_hop prerouting '{ type nat hook prerouting priority -100; }'
    nft add rule inet proxy_menu_hop prerouting udp dport "$hop" counter redirect to ":$hyport" || warn "端口跳跃规则加载失败"
    # 持久化：独立 hop.nft + 服务加载，不依赖 ufw/nft 分支
    cat >"$PM_HOME/hop.nft" <<EOF2
table inet proxy_menu_hop {
  chain prerouting {
    type nat hook prerouting priority -100;
    udp dport $hop counter redirect to :$hyport
  }
}
EOF2
    cat >"$PM_SYSTEMD_DIR/proxy-menu-hop.service" <<EOF2
[Unit]
Description=proxy-menu Hy2 port hopping
Before=network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f $PM_HOME/hop.nft
ExecStop=-/usr/sbin/nft delete table inet proxy_menu_hop
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF2
    systemctl daemon-reload 2>/dev/null || true
    systemctl enable proxy-menu-hop >/dev/null 2>&1 || true
  fi
  if [[ -z "$hop" && "${PM_NO_SYSTEMD:-0}" != "1" ]]; then
    nft delete table inet proxy_menu_hop 2>/dev/null || true
    systemctl disable proxy-menu-hop >/dev/null 2>&1 || true
    rm -f "$PM_HOME/hop.nft"
  fi
  # ufw / firewalld 在管就交给它们
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    # ufw 多端口写法是 "80,443/tcp"（协议只在末尾），逐个放行最稳，也避开单条 15 端口上限
    local p fw_fail=0
    for p in ${tcp_ports//,/ }; do ufw allow "$p/tcp" >/dev/null 2>&1 || fw_fail=1; done
    for p in ${udp_ports//,/ }; do ufw allow "$p/udp" >/dev/null 2>&1 || fw_fail=1; done
    # 回收旧规则：上次记录、本次不再需要的端口删除
    if [[ -f "$PM_HOME/fw_opened.txt" ]]; then
      local cur=" "
      for p in ${tcp_ports//,/ }; do cur+="$p/tcp "; done
      for p in ${udp_ports//,/ }; do cur+="$p/udp "; done
      while read -r old; do
        case "$cur" in *" $old "*) ;; *) ufw delete allow "$old" >/dev/null 2>&1 || true ;; esac
      done < "$PM_HOME/fw_opened.txt"
    fi
    { for p in ${tcp_ports//,/ }; do echo "$p/tcp"; done
      for p in ${udp_ports//,/ }; do echo "$p/udp"; done } > "$PM_HOME/fw_opened.txt"
    if [[ "$fw_fail" == "1" ]]; then warn "ufw 有端口放行失败，请手动检查 ufw status"; else ok "已通过 ufw 放行端口"; fi
  elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    local p
    for p in ${tcp_ports//,/ }; do firewall-cmd --permanent --add-port="$p/tcp" >/dev/null; done
    for p in ${udp_ports//,/ }; do firewall-cmd --permanent --add-port="$p/udp" >/dev/null; done
    firewall-cmd --reload >/dev/null; ok "已通过 firewalld 放行端口"
  else
    # 自有 nft 表 + systemd 开机加载，不动系统原有规则、不关防火墙
    {
      echo "table inet proxy_menu {"
      echo "  chain input {"
      echo "    type filter hook input priority -10; policy accept;"
      [[ -n "$tcp_ports" ]] && echo "    tcp dport { ${tcp_ports//,/, } } accept"
      [[ -n "$udp_ports" ]] && echo "    udp dport { ${udp_ports//,/, } } accept"
      echo "  }"
      echo "}"
    } >"$PM_HOME/firewall.nft"
    cat >"$PM_SYSTEMD_DIR/proxy-menu-firewall.service" <<EOF
[Unit]
Description=proxy-menu firewall rules
Before=network-pre.target
Wants=network-pre.target
[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f $PM_HOME/firewall.nft
ExecStop=/usr/sbin/nft delete table inet proxy_menu
ExecStop=-/usr/sbin/nft delete table inet proxy_menu_hop
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    if [[ "${PM_NO_SYSTEMD:-0}" != "1" ]]; then
      nft delete table inet proxy_menu 2>/dev/null || true
      nft -f "$PM_HOME/firewall.nft" 2>/dev/null || warn "nft 规则加载失败，请手动检查"
      systemctl daemon-reload 2>/dev/null || true
      systemctl enable proxy-menu-firewall >/dev/null 2>&1 || true
    fi
    ok "已放行本机端口（nft 表 proxy_menu）"
  fi
  local hop2; hop2="$(state_get '.protocols.hysteria2.hop')"; [[ -n "$hop2" ]] && udp_ports="${udp_ports:+$udp_ports,}$hop2"; warn "云厂商安全组脚本管不了：请在后台放行 TCP ${tcp_ports:-无} / UDP ${udp_ports:-无}"
}

# ---------- systemd 服务 ----------
write_units() {
  cat >"$PM_SYSTEMD_DIR/proxy-menu-xray.service" <<EOF
[Unit]
Description=proxy-menu Xray
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=$XRAY_BIN run -config $PM_HOME/xray.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
  cat >"$PM_SYSTEMD_DIR/proxy-menu-singbox.service" <<EOF
[Unit]
Description=proxy-menu sing-box
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=$SINGBOX_BIN run -c $PM_HOME/singbox.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
  cat >"$PM_SYSTEMD_DIR/proxy-menu-sudoku.service" <<EOF
[Unit]
Description=proxy-menu Sudoku
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=$SUDOKU_BIN -c $PM_HOME/sudoku.json
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
  cat >"$PM_SYSTEMD_DIR/proxy-menu-decoy.service" <<EOF
[Unit]
Description=proxy-menu decoy site
After=network.target
[Service]
ExecStart=/usr/bin/python3 -m http.server 18080 --bind 127.0.0.1 --directory $PM_HOME/decoy
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload 2>/dev/null || true
}
gen_decoy() { # Sudoku fallback 伪装站：朴素个人小站，每台随机，避免千站一面成指纹
  mkdir -p "$PM_HOME/decoy"
  local f="$PM_HOME/decoy/index.html"
  # 已有自备页面不动；旧版默认页（It works!）升级时换掉
  if [[ -f "$f" ]] && ! grep -q '<h1>It works!</h1>' "$f"; then return 0; fi
  local -a names=("Trail Notes" "Quiet Miles" "The Slow Path" "Notes from the Hills"
    "A Walker's Journal" "Paper Trails" "Northbound Notes" "The Reading Trail")
  local -a authors=(Alex Sam Jordan Robin Casey Jamie Morgan Taylor)
  local -a titles=("A short loop above the river" "Rereading an old favourite"
    "Notes on walking in the rain" "The book I keep lending out"
    "Sunday miles and a thermos" "What I underlined this week"
    "A path I had not taken before" "Slow mornings, long chapters")
  local -a bodies=(
    "Took the lower path this time and found the bench by the bend empty. Sat for a while with the thermos and watched the water. Nothing much to report, which is rather the point."
    "Picked up a novel I first read years ago. Funny how different chapters stand out now. I had forgotten the middle entirely, and it turned out to be the best part."
    "Light rain most of the way, so the trail was quiet. Boots held up fine. I keep meaning to replace the laces before they give up on me halfway up a hill."
    "Lent my copy out again, third time this year. I should probably buy a second one, but then I would lend that out too."
    "Easy miles today, no hurry. Stopped twice to read a few pages where the path widens. Carrying a paperback adds a little weight and a lot of patience."
    "Underlined more than usual this week. Some sentences you read twice, not because they are hard, but because you want them to stay a bit longer."
    "Tried the turn I usually walk past. It adds maybe twenty minutes and one very good view. Noted for next time the weather is clear."
    "Slow start, coffee, then a long chapter before heading out. The walk felt shorter for it. I think the reading sets the pace for the whole day.")
  local name="${names[RANDOM % ${#names[@]}]}" author="${authors[RANDOM % ${#authors[@]}]}"
  # 随机抽 3 篇（顺序随机），日期为过去随机天数、由近到远，绝不写未来
  local -a idx=(0 1 2 3 4 5 6 7) i j t
  for ((i=${#idx[@]}-1; i>0; i--)); do j=$((RANDOM % (i+1))); t=${idx[i]}; idx[i]=${idx[j]}; idx[j]=$t; done
  local d1=$((RANDOM % 20 + 2)) d2=$((RANDOM % 40 + 25)) d3=$((RANDOM % 60 + 70))
  local date1 date2 date3
  date1="$(date -d "-$d1 days" '+%B %-d, %Y' 2>/dev/null || date '+%B %-d, %Y')"
  date2="$(date -d "-$d2 days" '+%B %-d, %Y' 2>/dev/null || date '+%B %-d, %Y')"
  date3="$(date -d "-$d3 days" '+%B %-d, %Y' 2>/dev/null || date '+%B %-d, %Y')"
  cat >"$f" <<HTML
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$name</title>
<style>body{font-family:Georgia,serif;max-width:640px;margin:40px auto;padding:0 16px;color:#333;line-height:1.6}
h1{font-size:26px;margin-bottom:0}h2{font-size:19px;margin-top:32px}
.small{color:#777;font-size:14px}a{color:#555}</style></head>
<body>
<h1>$name</h1>
<p class="small">Occasional notes on walking and reading, by $author.
<a href="#notes">Notes</a> &middot; <a href="#about">About</a></p>
<div id="notes">
<h2>${titles[${idx[0]}]}</h2>
<p class="small">$date1</p>
<p>${bodies[${idx[0]}]}</p>
<h2>${titles[${idx[1]}]}</h2>
<p class="small">$date2</p>
<p>${bodies[${idx[1]}]}</p>
<h2>${titles[${idx[2]}]}</h2>
<p class="small">$date3</p>
<p>${bodies[${idx[2]}]}</p>
</div>
<h2 id="about">About</h2>
<p>I walk most weekends and read most evenings. This page is where the two
habits meet. No schedule, no newsletter, just notes when there is something
worth writing down.</p>
<p class="small">&copy; $author</p>
</body></html>
HTML
}

svc() { # svc <xray|singbox|sudoku> <restart|stop>
  [[ "${PM_NO_SYSTEMD:-0}" == "1" ]] && return 0
  if [[ "$2" == "restart" ]]; then
    systemctl enable "proxy-menu-$1" >/dev/null 2>&1 || true
    systemctl restart "proxy-menu-$1" || { err "proxy-menu-$1 启动失败，日志：journalctl -u proxy-menu-$1 -n 30"; return 1; }
    sleep 1
    systemctl is-active --quiet "proxy-menu-$1" && ok "proxy-menu-$1 运行中" \
      || { err "proxy-menu-$1 未运行，日志：journalctl -u proxy-menu-$1 -n 30"; return 1; }
  else
    systemctl disable --now "proxy-menu-$1" >/dev/null 2>&1 || true
  fi
}

# ---------- 配置生成（由状态重建，增删协议后整体重生成） ----------
# sing-box 是主力核心（与手机 Rift 同核）；Xray 只在选 XHTTP 时才装，
# 因为官方 sing-box 不支持 XHTTP 传输（Rift 已嫁接 XHTTP，可用）。
XRAY_PROTOS=(vless_xhttp)
SING_PROTOS=(vless_vision vmess trojan shadowsocks socks http shadowtls anytls hysteria2 tuic snell naive masque)
has_any() { local k; for k in "$@"; do proto_exists "$k" && return 0; done; return 1; }

gen_xray_config() {
  local inbounds='[]' obj p
  if proto_exists vless_xhttp; then
    p="$(jq -c '.protocols.vless_xhttp' "$PM_STATE")"
    obj="$(jq -n --argjson p "$p" '{
      tag:"vless-xhttp", listen:"::", port:$p.port, protocol:"vless",
      settings:{clients:[{id:$p.uuid}], decryption:"none"},
      streamSettings:{network:"xhttp", security:"reality",
        xhttpSettings:{path:$p.path, mode:"auto"},
        realitySettings:{show:false, dest:($p.target+":443"), xver:0,
          serverNames:[$p.target], privateKey:$p.private_key, shortIds:[$p.short_id]}},
      sniffing:{enabled:true, destOverride:["http","tls","quic"]}}')"
    inbounds="$(jq --argjson o "$obj" '.+[$o]' <<<"$inbounds")"
  fi
  jq -n --argjson inbounds "$inbounds" '{
    log:{loglevel:"warning"},
    inbounds:$inbounds,
    outbounds:[{tag:"direct", protocol:"freedom"}, {tag:"block", protocol:"blackhole"}],
    routing:{rules:[{type:"field", ip:["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","127.0.0.0/8","169.254.0.0/16","100.64.0.0/10","::1/128","fc00::/7","fe80::/10"], outboundTag:"block"}]}
  }' >"$PM_HOME/xray.json"
  chmod 600 "$PM_HOME/xray.json"
}

gen_singbox_config() {
  local inbounds='[]' obj p sni tls_obj
  sni="$(state_get '.domain')"; [[ -n "$sni" ]] || sni="$(state_get '.public_ipv4')"
  tls_obj="$(jq -n --arg sni "$sni" --arg crt "$PM_CERT_DIR/fullchain.pem" \
    --arg key "$PM_CERT_DIR/privkey.pem" \
    '{enabled:true, server_name:$sni, certificate_path:$crt, key_path:$key}')"
  add_in() { inbounds="$(jq --argjson o "$1" '.+[$o]' <<<"$inbounds")"; }

  if proto_exists vless_vision; then
    p="$(jq -c '.protocols.vless_vision' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" '{
      type:"vless", tag:"vless-in", listen:"::", listen_port:$p.port,
      users:[{name:"user", uuid:$p.uuid, flow:"xtls-rprx-vision"}],
      tls:{enabled:true, server_name:$p.target,
        reality:{enabled:true,
          handshake:{server:$p.target, server_port:443},
          private_key:$p.private_key, short_id:[$p.short_id]}}}')"
  fi
  if proto_exists vmess; then
    p="$(jq -c '.protocols.vmess' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" --argjson tls "$tls_obj" '{
      type:"vmess", tag:"vmess-in", listen:"::", listen_port:$p.port,
      users:[{name:"user", uuid:$p.uuid, alterId:0}],
      tls:$tls, transport:{type:"ws", path:$p.path}}')"
  fi
  if proto_exists trojan; then
    p="$(jq -c '.protocols.trojan' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" --argjson tls "$tls_obj" '{
      type:"trojan", tag:"trojan-in", listen:"::", listen_port:$p.port,
      users:[{name:"user", password:$p.password}], tls:$tls}')"
  fi
  if proto_exists shadowsocks; then
    p="$(jq -c '.protocols.shadowsocks' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" '{
      type:"shadowsocks", tag:"ss-in", listen:"::", listen_port:$p.port,
      method:$p.method, password:$p.password}')"
  fi
  if proto_exists socks; then
    p="$(jq -c '.protocols.socks' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" '{
      type:"socks", tag:"socks-in", listen:"::", listen_port:$p.port,
      users:[{username:$p.username, password:$p.password}]}')"
  fi
  if proto_exists http; then
    p="$(jq -c '.protocols.http' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" '{
      type:"http", tag:"http-in", listen:"::", listen_port:$p.port,
      users:[{username:$p.username, password:$p.password}]}')"
  fi
  if proto_exists shadowtls; then
    p="$(jq -c '.protocols.shadowtls' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" '{
      type:"shadowtls", tag:"shadowtls-in", listen:"::", listen_port:$p.port,
      version:3, users:[{name:"user", password:$p.password}],
      handshake:{server:$p.target, server_port:443},
      detour:"ss-inner-in", strict_mode:true}')"
    add_in "$(jq -n --argjson p "$p" '{
      type:"shadowsocks", tag:"ss-inner-in", listen:"127.0.0.1",
      listen_port:$p.inner_port, method:$p.inner_method,
      password:$p.inner_password}')"
  fi
  if proto_exists anytls; then
    p="$(jq -c '.protocols.anytls' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" --argjson tls "$tls_obj" '{
      type:"anytls", tag:"anytls-in", listen:"::", listen_port:$p.port,
      users:[{name:"user", password:$p.password}], tls:$tls}')"
  fi
  if proto_exists hysteria2; then
    # 旧安装没有混淆密码时补生成（salamander 混淆，官方推荐）
    if [[ -z "$(state_get '.protocols.hysteria2.obfs_password')" ]]; then
      state_set_str '.protocols.hysteria2.obfs_password' "$(rand_pass)"
    fi
    p="$(jq -c '.protocols.hysteria2' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" --argjson tls "$tls_obj" '{
      type:"hysteria2", tag:"hy2-in", listen:"::", listen_port:$p.port,
      users:[{name:"user", password:$p.password}],
      obfs:{type:"salamander", password:$p.obfs_password},
      tls:($tls + {alpn:["h3"]})}')"
  fi
  if proto_exists tuic; then
    p="$(jq -c '.protocols.tuic' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" --argjson tls "$tls_obj" '{
      type:"tuic", tag:"tuic-in", listen:"::", listen_port:$p.port,
      users:[{name:"user", uuid:$p.uuid, password:$p.password}],
      congestion_control:"bbr", tls:($tls + {alpn:["h3"]})}')"
  fi
  if proto_exists snell; then
    # sing-box 入站只接受 version 5/6、出站只接受 4/6，v4/v5 线协议相同
    # （v5 只多 QUIC Proxy 模式，sing-box 故意不支持），故服务端写 5、
    # 节点链接写 4，Rift/mihomo 等 v4 客户端直连
    p="$(jq -c '.protocols.snell' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" '{
      type:"snell", tag:"snell-in", listen:"::", listen_port:$p.port,
      version:5, psk:$p.psk}')"
  fi
  if proto_exists naive; then
    p="$(jq -c '.protocols.naive' "$PM_STATE")"
    add_in "$(jq -n --argjson p "$p" --argjson tls "$tls_obj" '{
      type:"naive", tag:"naive-in", listen:"::", listen_port:$p.port,
      network:"tcp",
      users:[{username:$p.username, password:$p.password}], tls:$tls}')"
  fi
  local endpoints='[]'
  if proto_exists masque; then
    p="$(jq -c '.protocols.masque' "$PM_STATE")"
    endpoints="$(jq -n --argjson p "$p" --argjson tls "$tls_obj" '[{
      type:"masque-server", tag:"masque-in", listen:"::", listen_port:$p.port,
      address:["10.77.77.1/24", "fd77:77::1/64"],
      users:[{username:$p.username, password:$p.password}],
      mtu:1280, tls:$tls}]')"
  fi
  jq -n --argjson inbounds "$inbounds" --argjson endpoints "$endpoints" '{
    log:{level:"warn"},
    inbounds:$inbounds,
    endpoints:$endpoints,
    outbounds:[{type:"direct", tag:"direct"}, {type:"block", tag:"block"}],
    route:{rules:[{ip_is_private:true, outbound:"block"}], final:"direct"}
  }' >"$PM_HOME/singbox.json"
  chmod 600 "$PM_HOME/singbox.json"
}

PM_WG_CONF="${PM_WG_CONF:-/etc/wireguard/pm-wg0.conf}"
gen_wg_config() {
  proto_exists wireguard || return 0
  local p iface; p="$(jq -c '.protocols.wireguard' "$PM_STATE")"
  iface="$(ip route show default 2>/dev/null | awk '/default/{print $5; exit}')"
  [[ -n "$iface" ]] || iface="eth0"
  # 本机禁用 IPv6 时只配 IPv4，否则 wg-quick 加 v6 地址直接失败
  local v6addr=", fd66:66::1/64" v6peer=", fd66:66::2/128" v6nat="" v6fwd=" net.ipv6.conf.all.forwarding=1"
  if [[ "$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null)" == "1" ]]; then
    v6addr=""; v6peer=""; v6fwd=""; state_set '.wg_ipv6' 'false'
  else
    state_set '.wg_ipv6' 'true'
    v6nat="; nft add table ip6 pm_wg_nat6 2>/dev/null; nft 'add chain ip6 pm_wg_nat6 postrouting { type nat hook postrouting priority 100; }' 2>/dev/null; nft add rule ip6 pm_wg_nat6 postrouting ip6 saddr fd66:66::/64 oifname \"$iface\" masquerade"
  fi
  mkdir -p "$(dirname "$PM_WG_CONF")"
  cat >"$PM_WG_CONF" <<EOF
[Interface]
Address = 10.66.66.1/24$v6addr
ListenPort = $(jq -r .port <<<"$p")
PrivateKey = $(jq -r .server_private <<<"$p")
PostUp = sysctl -w net.ipv4.ip_forward=1$v6fwd >/dev/null; nft add table ip pm_wg_nat 2>/dev/null; nft 'add chain ip pm_wg_nat postrouting { type nat hook postrouting priority 100; }' 2>/dev/null; nft add rule ip pm_wg_nat postrouting ip saddr 10.66.66.0/24 oifname "$iface" masquerade$v6nat
PostDown = nft delete table ip pm_wg_nat 2>/dev/null; nft delete table ip6 pm_wg_nat6 2>/dev/null; true

[Peer]
PublicKey = $(jq -r .client_public <<<"$p")
PresharedKey = $(jq -r .preshared <<<"$p")
AllowedIPs = 10.66.66.2/32$v6peer
EOF
  chmod 600 "$PM_WG_CONF"
}

rebuild_aux() { # 恢复/换机后补建订阅、中转、续期、pmssh（缺了才建）
  [[ "${PM_NO_SYSTEMD:-0}" == "1" ]] && return 0
  if [[ -n "$(state_get '.sub_token')" && ! -f "$PM_SYSTEMD_DIR/proxy-menu-sub.service" ]]; then
    local _sp; _sp="$(state_get '.sub_port')"
    cat >"$PM_SYSTEMD_DIR/proxy-menu-sub.service" <<EOF
[Unit]
Description=proxy-menu subscription
After=network.target
[Service]
ExecStart=/usr/bin/python3 $PM_HOME/sub_server.py $_sp $PM_HOME/sub $(sub_https_ready && echo 1 || echo 0)
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload 2>/dev/null || true; systemctl enable --now proxy-menu-sub >/dev/null 2>&1 || true
  fi
  if [[ -s "$PM_HOME/relay.txt" && -f "$PM_HOME/relay.nft" && ! -f "$PM_SYSTEMD_DIR/proxy-menu-relay.service" ]]; then
    cat >"$PM_SYSTEMD_DIR/proxy-menu-relay.service" <<EOF
[Unit]
Description=proxy-menu relay
After=network.target
[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f $PM_HOME/relay.nft
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    nft delete table inet proxy_menu_relay 2>/dev/null || true; nft -f "$PM_HOME/relay.nft" 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true; systemctl enable proxy-menu-relay >/dev/null 2>&1 || true
  fi
  if [[ -x "$PM_ACME_HOME/acme.sh" && ! -f "$PM_SYSTEMD_DIR/proxy-menu-cert.timer" ]]; then
    cat >"$PM_SYSTEMD_DIR/proxy-menu-cert.service" <<EOF
[Unit]
Description=proxy-menu certificate renewal
After=network-online.target
[Service]
Type=oneshot
ExecStart=$PM_ACME_HOME/acme.sh --cron --home $PM_ACME_HOME --config-home $PM_ACME_HOME/config
EOF
    cat >"$PM_SYSTEMD_DIR/proxy-menu-cert.timer" <<'EOF'
[Unit]
Description=Daily proxy-menu certificate renewal check
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload 2>/dev/null || true; systemctl enable --now proxy-menu-cert.timer >/dev/null 2>&1 || true
  fi
  if proto_exists ssh && ! id pmssh >/dev/null 2>&1; then
    useradd -m -s /usr/sbin/nologin pmssh && touch "$PM_HOME/.pmssh_created" \
      && printf 'pmssh:%s\n' "$(proto_get ssh password)" | chpasswd && info "已重建 pmssh 账号"
  fi
}
apply_all() {
  write_units
  if has_any "${XRAY_PROTOS[@]}"; then
    install_xray || return 1
    [[ -f "$PM_HOME/xray.json" ]] && cp "$PM_HOME/xray.json" "$PM_HOME/xray.json.bak"
    gen_xray_config
    "$XRAY_BIN" run -test -config "$PM_HOME/xray.json" >/dev/null 2>&1 \
      || { err "Xray 配置校验失败，已恢复旧配置"; [[ -f "$PM_HOME/xray.json.bak" ]] && mv "$PM_HOME/xray.json.bak" "$PM_HOME/xray.json"; return 1; }
    [[ -n "${PM_DEFER:-}" ]] || svc xray restart || return 1
  else
    [[ -n "${PM_DEFER:-}" ]] || svc xray stop
  fi
  if has_any "${SING_PROTOS[@]}"; then
    install_singbox || return 1
    [[ -f "$PM_HOME/singbox.json" ]] && cp "$PM_HOME/singbox.json" "$PM_HOME/singbox.json.bak"
    gen_singbox_config
    "$SINGBOX_BIN" check -c "$PM_HOME/singbox.json" \
      || { err "sing-box 配置校验失败，已恢复旧配置"; [[ -f "$PM_HOME/singbox.json.bak" ]] && mv "$PM_HOME/singbox.json.bak" "$PM_HOME/singbox.json"; return 1; }
    [[ -n "${PM_DEFER:-}" ]] || svc singbox restart || return 1
  else
    [[ -n "${PM_DEFER:-}" ]] || svc singbox stop
  fi
  if proto_exists sudoku; then
    install_sudoku || return 1
    gen_decoy
    [[ -n "${PM_DEFER:-}" ]] || svc decoy restart || return 1
    gen_sudoku_config
    [[ -n "${PM_DEFER:-}" ]] || svc sudoku restart || return 1
  else
    [[ -n "${PM_DEFER:-}" ]] || { svc sudoku stop; svc decoy stop; }
  fi
  if proto_exists wireguard; then
    gen_wg_config
    if [[ "${PM_NO_SYSTEMD:-0}" != "1" && -z "${PM_DEFER:-}" ]]; then
      systemctl enable wg-quick@pm-wg0 >/dev/null 2>&1 || true
      systemctl restart wg-quick@pm-wg0 \
        || { err "WireGuard 启动失败，日志：journalctl -u wg-quick@pm-wg0 -n 30"; return 1; }
      ok "WireGuard 运行中"
    fi
  elif [[ "${PM_NO_SYSTEMD:-0}" != "1" ]]; then
    systemctl disable --now wg-quick@pm-wg0 >/dev/null 2>&1 || true
  fi
  if proto_exists ssh; then
    local sport; sport="$(proto_get ssh port)"
    mkdir -p /run/sshd
    cat >"$PM_HOME/sshd_config" <<EOF
Port $sport
HostKey $PM_HOME/ssh_host_ed25519_key
PasswordAuthentication yes
PubkeyAuthentication yes
PermitRootLogin no
AllowUsers pmssh
AllowTcpForwarding yes
PermitOpen *:*
MaxAuthTries 3
LoginGraceTime 30
PermitTunnel no
AllowAgentForwarding no
GatewayPorts no
X11Forwarding no
PidFile $PM_HOME/sshd.pid
EOF
    cat >"$PM_SYSTEMD_DIR/proxy-menu-sshd.service" <<EOF
[Unit]
Description=proxy-menu SSH proxy
After=network-online.target
[Service]
ExecStart=/usr/sbin/sshd -D -f $PM_HOME/sshd_config
Restart=on-failure
[Install]
WantedBy=multi-user.target
EOF
    if [[ "${PM_NO_SYSTEMD:-0}" != "1" && -z "${PM_DEFER:-}" ]]; then
      systemctl daemon-reload 2>/dev/null || true
      systemctl enable proxy-menu-sshd >/dev/null 2>&1 || true
      systemctl restart proxy-menu-sshd \
        || { err "SSH 代理启动失败，日志：journalctl -u proxy-menu-sshd -n 30"; return 1; }
      ok "SSH 代理运行中"
    fi
  elif [[ "${PM_NO_SYSTEMD:-0}" != "1" ]]; then
    systemctl disable --now proxy-menu-sshd >/dev/null 2>&1 || true
  fi

  if [[ -z "${PM_DEFER:-}" ]]; then
    rebuild_aux
    apply_firewall
    # 订阅已生成则自动刷新内容，避免拉到旧节点
    [[ -n "$(state_get '.sub_token')" ]] && gen_subscription
  fi
  return 0
}

# ---------- 添加协议（第一批） ----------
already() { proto_exists "$1" && { warn "$2 已安装（端口 $(proto_get "$1" port)）：看链接菜单18 · 改端口21 · 删除20 · 重装先删再装"; return 0; }; return 1; }

add_vless() { # add_vless vision|xhttp
  local kind="$1" key="vless_$1" name="VLESS-REALITY-$1"
  already "$key" "$name" && return 0
  if [[ "$kind" == "xhttp" ]]; then
    warn "XHTTP 官方 sing-box 不支持，Rift 已嫁接 XHTTP，可用"
    install_xray || return 1
  else
    install_singbox || return 1
  fi
  local port target other="" uuid keys priv pub
  port="$(ask_port tcp "$name")" || return 1
  [[ "$kind" == "vision" ]] && other="$(proto_get vless_xhttp target)"
  [[ "$kind" == "xhttp" ]] && other="$(proto_get vless_vision target)"
  target="$(pick_target "$other")" || return 1
  uuid="$(cat /proc/sys/kernel/random/uuid)"
  if [[ "$kind" == "xhttp" ]]; then keys="$("$XRAY_BIN" x25519)";
  else keys="$("$SINGBOX_BIN" generate reality-keypair)"; fi
  priv="$(grep -iE 'private' <<<"$keys" | awk -F': ' '{print $2}' | tr -d ' \r')"
  pub="$(grep -iE 'public|password' <<<"$keys" | awk -F': ' '{print $2}' | tr -d ' \r')"
  [[ -n "$priv" && -n "$pub" ]] || { err "REALITY 密钥生成失败：$keys"; return 1; }
  local obj
  obj="$(jq -n --argjson port "$port" --arg uuid "$uuid" --arg priv "$priv" \
    --arg pub "$pub" --arg sid "$(rand_hex 8)" --arg target "$target" \
    --arg path "/$(rand_hex 4)" \
    '{net:"tcp",port:$port,uuid:$uuid,private_key:$priv,public_key:$pub,
      short_id:$sid,target:$target,path:$path}')"
  proto_set "$key" "$obj"
  apply_all && { ok "$name 已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_tls_proto() { # add_tls_proto <键> <名称> <tcp|udp>
  local key="$1" name="$2" net="$3"
  already "$key" "$name" && return 0
  ensure_cert || return 1
  local port; port="$(ask_port "$net" "$name")" || return 1
  if [[ "$key" == "hysteria2" ]]; then
    local hop=""
    if [[ -z "${PM_AUTO:-}" && "$(ask '开启端口跳跃？[回车否/1是] ')" =~ ^1$ ]]; then
      hop="$(ask '跳跃端口范围（如 20000-30000，回车随机一段）：')"
      while [[ -n "$hop" && ! "$hop" =~ ^[0-9]+-[0-9]+$ ]]; do warn "格式不对，如 20000-30000，回车随机"; hop="$(ask '跳跃端口范围：')"; done
      if [[ "$hop" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        local hs="${BASH_REMATCH[1]}" he="${BASH_REMATCH[2]}" used overlap=0 up
        if (( hs < 10000 || he > 65535 || hs >= he || he - hs > 20000 )); then
          err "跳跃范围不合法（需 10000-65535 内、跨度不超过 20000）"; return 1
        fi
        for up in $(jq -r '.protocols[].port' "$PM_STATE") $(ss -ulnH 2>/dev/null | awk '{print $5}' | grep -oE '[0-9]+$' | sort -u); do
          (( up >= hs && up <= he )) && overlap=1
        done
        [[ "$overlap" == "1" ]] && { err "跳跃范围与已装协议端口重叠，换一段"; return 1; }
      else
        local tries=0 hs he up bad
        while (( tries < 20 )); do
          hs=$((RANDOM%15000+20000)); he=$((hs + RANDOM%5000 + 5000)); bad=0
          for up in $(jq -r '.protocols[].port' "$PM_STATE") $(ss -ulnH 2>/dev/null | awk '{print $5}' | grep -oE '[0-9]+$' | sort -u); do
            (( up >= hs && up <= he )) && bad=1
          done
          [[ "$bad" == "0" ]] && break
          tries=$((tries+1))
        done
        [[ "$bad" == "1" ]] && { err "随机跳跃段多次与已装端口重叠，请手动填范围"; return 1; }
        hop="$hs-$he"
      fi
      info "端口跳跃范围 $hop，请在云安全组放行 UDP $hop"
    fi
    proto_set "$key" "$(jq -n --arg net "$net" --argjson port "$port" \
      --arg pw "$(rand_pass)" --arg obfs "$(rand_pass)" --arg hop "$hop" \
      '{net:$net,port:$port,password:$pw,obfs_password:$obfs} + (if $hop=="" then {} else {hop:$hop} end)')"
  else
    proto_set "$key" "$(jq -n --arg net "$net" --argjson port "$port" \
      --arg pw "$(rand_pass)" '{net:$net,port:$port,password:$pw}')"
  fi
  apply_all && { ok "$name 已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_shadowsocks() {
  already shadowsocks "Shadowsocks" && return 0
  local port; port="$(ask_port tcp "Shadowsocks")" || return 1
  proto_set shadowsocks "$(jq -n --argjson port "$port" \
    --arg pw "$(openssl rand -base64 16)" \
    '{net:"both",port:$port,method:"2022-blake3-aes-128-gcm",password:$pw}')"
  apply_all && { ok "Shadowsocks 已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_vmess() {
  already vmess "VMess" && return 0
  ensure_cert || return 1
  local port; port="$(ask_port tcp "VMess-WS-TLS")" || return 1
  proto_set vmess "$(jq -n --argjson port "$port" \
    --arg uuid "$(cat /proc/sys/kernel/random/uuid)" --arg path "/$(rand_hex 4)" \
    '{net:"tcp",port:$port,uuid:$uuid,path:$path}')"
  apply_all && { ok "VMess-WS-TLS 已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_auth_proto() { # add_auth_proto <socks|http>
  local key="$1" name; name="$(tr 'a-z' 'A-Z' <<<"$key")"
  already "$key" "$name" && return 0
  warn "$name 是明文代理协议，强制账号密码，但流量本身不加密，只建议临时/内网式使用"
  local port; port="$(ask_port tcp "$name")" || return 1
  proto_set "$key" "$(jq -n --argjson port "$port" --arg pw "$(rand_pass)" \
    '{net:"tcp",port:$port,username:"user",password:$pw}')"
  apply_all && { ok "$name 已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_tuic() {
  already tuic "TUIC" && return 0
  ensure_cert || return 1
  local port; port="$(ask_port udp "TUIC")" || return 1
  proto_set tuic "$(jq -n --argjson port "$port" \
    --arg uuid "$(cat /proc/sys/kernel/random/uuid)" --arg pw "$(rand_pass)" \
    '{net:"udp",port:$port,uuid:$uuid,password:$pw}')"
  apply_all && { ok "TUIC 已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_snell() {
  already snell "Snell" && return 0
  local port; port="$(ask_port tcp "Snell")" || return 1
  proto_set snell "$(jq -n --argjson port "$port" --arg psk "$(rand_pass)" \
    '{net:"tcp",port:$port,version:4,psk:$psk}')"
  apply_all && { ok "Snell 已安装（sing-box 入站 v5，链接 version=4）"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_naive() {
  already naive "Naive" && return 0
  ensure_cert || return 1
  if [[ "$(state_get '.cert_insecure')" == "true" ]]; then
    err "Naive 客户端强制验证真证书，自签不行，请先用域名申请证书再装"; return 1
  fi
  local port; port="$(ask_port tcp "Naive")" || return 1
  proto_set naive "$(jq -n --argjson port "$port" --arg pw "$(rand_pass)" \
    '{net:"tcp",port:$port,username:"user",password:$pw}')"
  apply_all && { ok "Naive 已安装（sing-box 原生入站）"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_shadowtls() {
  already shadowtls "ShadowTLS" && return 0
  local port inner target other=""
  port="$(ask_port tcp "ShadowTLS")" || return 1
  inner="$(random_port tcp)" || return 1
  other="$(proto_get vless_vision target)"
  target="$(pick_target "$other")" || return 1
  proto_set shadowtls "$(jq -n --argjson port "$port" --argjson inner "$inner" \
    --arg pw "$(rand_pass)" --arg ipw "$(openssl rand -base64 16)" \
    --arg target "$target" \
    '{net:"tcp",port:$port,password:$pw,target:$target,inner_port:$inner,
      inner_method:"2022-blake3-aes-128-gcm",inner_password:$ipw}')"
  apply_all && { ok "ShadowTLS v3 + Shadowsocks 内层已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
add_ssh() {
  already ssh "SSH" && return 0
  command -v /usr/sbin/sshd >/dev/null 2>&1 || { info "安装 openssh-server（仅 SSH 协议需要）"; apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server || { err "openssh-server 安装失败"; return 1; }; }
  warn "sing-box 的 SSH 只有出站（客户端），服务端用系统 OpenSSH 独立实例，不动你现有的 SSH 登录端口"
  local port pw; port="$(ask_port tcp "SSH")" || return 1
  pw="$(rand_pass)"
  if id pmssh >/dev/null 2>&1 && [[ ! -f "$PM_HOME/.pmssh_created" ]]; then
    err "系统已有 pmssh 账号（非脚本创建），拒绝重置其密码，请先改名或删除后重试"; return 1
  fi
  if ! id pmssh >/dev/null 2>&1; then useradd -m -s /usr/sbin/nologin pmssh && touch "$PM_HOME/.pmssh_created"; fi
  printf 'pmssh:%s\n' "$pw" | chpasswd
  [[ -f "$PM_HOME/ssh_host_ed25519_key" ]] || \
    ssh-keygen -t ed25519 -f "$PM_HOME/ssh_host_ed25519_key" -N '' -q
  proto_set ssh "$(jq -n --argjson port "$port" --arg pw "$pw" \
    '{net:"tcp",port:$port,username:"pmssh",password:$pw}')"
  apply_all && { ok "SSH 代理已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}
install_sudoku() { # Sudoku v2 = tsudoku（与 Rift/FlClash 的 v2 对齐）
  [[ "${PM_FORCE_INSTALL:-0}" != "1" && -x "$SUDOKU_BIN" ]] && "$SUDOKU_BIN" keygen >/dev/null 2>&1 && return 0
  local ver arch
  ver="$(latest_release SUDOKU-ASCII/tsudoku "2.0.0")"
  arch="$(uname -m)"; [[ "$arch" == "aarch64" ]] && arch="arm64" || arch="amd64"
  info "下载 tsudoku v$ver ..."
  download_verified "https://github.com/SUDOKU-ASCII/tsudoku/releases/download/v$ver/tsudoku-linux-$arch" \
    "SUDOKU-ASCII/tsudoku" "v$ver" "tsudoku-linux-$arch" "$SUDOKU_BIN.tmp" \
    || { rm -f "$SUDOKU_BIN.tmp"; err "tsudoku 下载/校验失败"; return 1; }
  install -m 755 "$SUDOKU_BIN.tmp" "$SUDOKU_BIN"; rm -f "$SUDOKU_BIN.tmp"
}
gen_sudoku_config() {
  jq -n --argjson p "$(jq -c .protocols.sudoku "$PM_STATE")" '{
    listen:(":" + ($p.port|tostring)),
    "private-key":$p.server_private,
    users:[{alias:"user", key:$p.credential}],
    httpht:{enable:true},
    "padding-rate":0.1,
    fallback:"127.0.0.1:18080"}' >"$PM_HOME/sudoku.json"
  chmod 600 "$PM_HOME/sudoku.json"
}
add_sudoku() {
  already sudoku "Sudoku" && return 0
  install_sudoku || return 1
  local port srv usr spub spriv upriv cred
  port="$(ask_port both "Sudoku v2")" || return 1
  srv="$("$SUDOKU_BIN" keygen)"; usr="$("$SUDOKU_BIN" keygen)"
  spriv="$(awk '/^private-key:/{print $2}' <<<"$srv")"
  spub="$(awk '/^public-key:/{print $2}' <<<"$srv")"
  upriv="$(awk '/^private-key:/{print $2}' <<<"$usr")"
  cred="$(awk '/^credential:/{print $2}' <<<"$usr")"
  [[ -n "$spriv" && -n "$spub" && -n "$upriv" && -n "$cred" ]] \
    || { err "Sudoku 密钥生成失败"; return 1; }
  proto_set sudoku "$(jq -n --argjson port "$port" --arg spriv "$spriv" \
    --arg spub "$spub" --arg upriv "$upriv" --arg cred "$cred" \
    '{net:"both",port:$port,server_private:$spriv,server_public:$spub,
      user_private:$upriv,credential:$cred}')"
  apply_all && { ok "Sudoku v2 已安装（Rift/FlClash 可用，TCP+UDP 同端口）"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}

add_masque() {
  already masque "MASQUE" && return 0
  ensure_cert || return 1
  local port; port="$(ask_port udp "MASQUE(HTTP/3)")" || return 1
  proto_set masque "$(jq -n --argjson port "$port" --arg pw "$(rand_pass)" \
    '{net:"udp",port:$port,username:"user",password:$pw}')"
  apply_all && { ok "MASQUE 已安装（sing-box 1.15 masque-server 端点）"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}

add_wireguard() {
  already wireguard "WireGuard" && return 0
  command -v wg >/dev/null || { err "未找到 wg，请先装 wireguard-tools"; return 1; }
  local port s_priv c_priv
  port="$(ask_port udp "WireGuard")" || return 1
  s_priv="$(wg genkey)"; c_priv="$(wg genkey)"
  proto_set wireguard "$(jq -n --argjson port "$port" \
    --arg sp "$s_priv" --arg spu "$(wg pubkey <<<"$s_priv")" \
    --arg cp "$c_priv" --arg cpu "$(wg pubkey <<<"$c_priv")" \
    --arg psk "$(wg genpsk)" \
    '{net:"udp",port:$port,server_private:$sp,server_public:$spu,
      client_private:$cp,client_public:$cpu,preshared:$psk}')"
  apply_all && { ok "WireGuard 已安装"; [[ -n "${PM_BATCH:-}" ]] || finish_screen; }
}

# ---------- 节点输出 ----------
node_host() { # TLS 协议优先域名（与证书一致），其余公网 IPv4
  local d; d="$(state_get '.domain')"
  if [[ -n "$d" && "$(state_get '.cert_mode')" == acme-* ]]; then printf '%s' "$d";
  else state_get '.public_ipv4'; fi
}
insecure_flag() { [[ "$(state_get '.cert_insecure')" == "true" ]] && printf '1' || printf '0'; }

self_check() {
  echo "装完自测（服务端监听）："
  local hop; hop="$(state_get '.protocols.hysteria2.hop')"
  if [[ -n "$hop" ]]; then local hopout; hopout="$(nft list table inet proxy_menu_hop 2>/dev/null)"; if [[ "$hopout" == *"$hop"* && "$hopout" == *"redirect to :$(proto_get hysteria2 port)"* ]]; then echo "  ✓ Hy2跳跃规则 $hop"; else echo "  ✗ Hy2跳跃规则不在，去菜单33"; fi; fi
  local k port net flags
  for k in $(installed_keys); do
    port="$(proto_get "$k" port)"; net="$(proto_get "$k" net)"
    flags="t"; [[ "$net" == "udp" ]] && flags="u"; [[ "$net" == "both" ]] && flags="tu"
    if ss -ln"$flags" 2>/dev/null | grep -qE "[:.]${port} "; then
      printf '  ✓ %s %s\n' "${PROTO_NAMES[$k]:-$k}" "$port"
    else
      printf '  %s✗ %s %s 未监听，去菜单 32 看日志%s\n' "$c_red" "${PROTO_NAMES[$k]:-$k}" "$port" "$c_off"
    fi
  done
}
print_ports_list() {
  echo "云安全组放行清单（复制对照）："
  local k
  for k in $(installed_keys); do
    printf '  %s %s/%s\n' "${PROTO_NAMES[$k]:-$k}" "$(proto_get "$k" net)" "$(proto_get "$k" port)"
  done
  local sp; sp="$(state_get '.sub_port')"; [[ -n "$sp" ]] && echo "  订阅 tcp/$sp"
  local hop; hop="$(state_get '.protocols.hysteria2.hop')"; [[ -n "$hop" ]] && echo "  Hy2跳跃 udp/$hop"
}
finish_screen() {
  show_nodes; self_check; print_ports_list
  echo "接下来：1) 复制上面链接导入客户端 2) 云安全组放行上面端口 3) 连不上菜单27体检"
  [[ -t 0 ]] && { read -rp "按回车返回菜单..." _ || true; }
}
machine_name() { # 清洗后的机器名：节点链接/订阅/mihomo 片段/菜单头共用
  local mn; mn="$(state_get '.machine_name')"; [[ -n "$mn" ]] || mn="$(hostname -s 2>/dev/null || echo PM)"
  mn="${mn//[^A-Za-z0-9._-]/-}"; mn="${mn:0:24}"; mn="${mn##[-.]}"; mn="${mn%%[-.]}"
  [[ -n "$mn" ]] || mn="PM"; echo "$mn"
}
rename_machine() {
  echo "当前机器名：$(machine_name)（节点名前缀，如 Alphabps-VLESS）"
  local n; n="$(ask '新机器名（商家名等，回车取消）：')"
  [[ -n "$n" ]] || { info "已取消"; return 0; }
  state_set_str '.machine_name' "$n"
  [[ -n "$(state_get '.sub_token')" ]] && gen_subscription
  ok "机器名已改为 $(machine_name)，订阅已重新生成（地址不变，再拉一次生效）"
}
show_nodes() {
  local host v4 v6 ins mn; host="$(node_host)"; v4="$(state_get '.public_ipv4')"
  v6="$(state_get '.public_ipv6')"; ins="$(insecure_flag)"
  mn="$(machine_name)"
  echo; echo "========== 节点信息（请妥善保存，含密钥）=========="
  local links=()
  if proto_exists vless_vision; then
    local p; p="$(jq -c .protocols.vless_vision "$PM_STATE")"
    links+=("vless://$(jq -r .uuid <<<"$p")@${v4}:$(jq -r .port <<<"$p")?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(jq -r .target <<<"$p")&fp=chrome&pbk=$(jq -r .public_key <<<"$p")&sid=$(jq -r .short_id <<<"$p")&type=tcp#PM-VLESS-Vision")
  fi
  if proto_exists vless_xhttp; then
    local p; p="$(jq -c .protocols.vless_xhttp "$PM_STATE")"
    links+=("vless://$(jq -r .uuid <<<"$p")@${v4}:$(jq -r .port <<<"$p")?encryption=none&security=reality&sni=$(jq -r .target <<<"$p")&fp=chrome&pbk=$(jq -r .public_key <<<"$p")&sid=$(jq -r .short_id <<<"$p")&type=xhttp&host=$(jq -r .target <<<"$p")&path=$(urlenc "$(jq -r .path <<<"$p")")&mode=auto#PM-VLESS-XHTTP")
  fi
  if proto_exists hysteria2; then
    local p; p="$(jq -c .protocols.hysteria2 "$PM_STATE")"
    links+=("hysteria2://$(jq -r .password <<<"$p")@${host}:$(jq -r .port <<<"$p")?sni=${host}&insecure=${ins}&allowInsecure=${ins}&alpn=h3&obfs=salamander&obfs-password=$(jq -r .obfs_password <<<"$p")$( [[ -n "$(jq -r '.hop // empty' <<<"$p")" ]] && printf '&mport=%s' "$(jq -r .hop <<<"$p")" )#PM-Hysteria2")
  fi
  if proto_exists anytls; then
    local p; p="$(jq -c .protocols.anytls "$PM_STATE")"
    links+=("anytls://$(jq -r .password <<<"$p")@${host}:$(jq -r .port <<<"$p")?sni=${host}&insecure=${ins}&allowInsecure=${ins}&fp=chrome&alpn=h2%2Chttp%2F1.1#PM-AnyTLS")
  fi
  if proto_exists trojan; then
    local p; p="$(jq -c .protocols.trojan "$PM_STATE")"
    links+=("trojan://$(jq -r .password <<<"$p")@${host}:$(jq -r .port <<<"$p")?sni=${host}&allowInsecure=${ins}&insecure=${ins}&type=tcp&security=tls&fp=chrome&alpn=h2%2Chttp%2F1.1#PM-Trojan")
  fi
  if proto_exists shadowsocks; then
    local p; p="$(jq -c .protocols.shadowsocks "$PM_STATE")"
    links+=("ss://$(jq -r .method <<<"$p"):$(urlenc "$(jq -r .password <<<"$p")")@${v4}:$(jq -r .port <<<"$p")#PM-Shadowsocks")
  fi
  if proto_exists vmess; then
    local p vj; p="$(jq -c .protocols.vmess "$PM_STATE")"
    vj="$(jq -cn --arg add "$host" --argjson port "$(jq -r .port <<<"$p")" \
      --arg id "$(jq -r .uuid <<<"$p")" --arg path "$(jq -r .path <<<"$p")" \
      --arg host "$host" --arg ps "$mn-VMess" \
      --argjson allowInsecure "$([[ "$ins" == "1" ]] && echo true || echo false)" \
      '{v:"2",ps:$ps,add:$add,port:($port|tostring),id:$id,aid:"0",
        scy:"auto",net:"ws",type:"none",host:$host,path:$path,tls:"tls",
        sni:$host,alpn:"h2,http/1.1",fp:"chrome",allowInsecure:$allowInsecure}' | base64 -w0)"
    links+=("vmess://$vj")
  fi
  if proto_exists socks; then
    local p; p="$(jq -c .protocols.socks "$PM_STATE")"
    links+=("socks://$(jq -r .username <<<"$p"):$(jq -r .password <<<"$p")@${v4}:$(jq -r .port <<<"$p")#PM-SOCKS")
  fi
  if proto_exists http; then
    local p; p="$(jq -c .protocols.http "$PM_STATE")"
    links+=("http://$(jq -r .username <<<"$p"):$(jq -r .password <<<"$p")@${v4}:$(jq -r .port <<<"$p")#PM-HTTP")
  fi
  if proto_exists ssh; then
    local p; p="$(jq -c .protocols.ssh "$PM_STATE")"
    links+=("ssh://$(jq -r .username <<<"$p"):$(jq -r .password <<<"$p")@${v4}:$(jq -r .port <<<"$p")#PM-SSH（Rift 不解析 ssh:// 链接，请在 Rift 里新建 SSH 节点手动填服务器/端口/用户名/密码）")
  fi
  if proto_exists shadowtls; then
    local p; p="$(jq -c .protocols.shadowtls "$PM_STATE")"
    links+=("ss://$(jq -r .inner_method <<<"$p"):$(urlenc "$(jq -r .inner_password <<<"$p")")@${v4}:$(jq -r .port <<<"$p")?plugin=$(urlenc "shadow-tls;host=$(jq -r .target <<<"$p");password=$(jq -r .password <<<"$p");version=3")#PM-ShadowTLS")
  fi
  if proto_exists tuic; then
    local p; p="$(jq -c .protocols.tuic "$PM_STATE")"
    links+=("tuic://$(jq -r .uuid <<<"$p"):$(jq -r .password <<<"$p")@${host}:$(jq -r .port <<<"$p")?sni=${host}&alpn=h3&congestion_control=bbr&udp_relay_mode=native&allow_insecure=${ins}&allowInsecure=${ins}&insecure=${ins}#PM-TUIC")
  fi
  if proto_exists snell; then
    local p; p="$(jq -c .protocols.snell "$PM_STATE")"
    links+=("snell://$(jq -r .psk <<<"$p")@$v4:$(jq -r .port <<<"$p")?version=$(jq -r .version <<<"$p")#PM-Snell")
  fi
  if proto_exists naive; then
    local p; p="$(jq -c .protocols.naive "$PM_STATE")"
    links+=("naive+https://$(jq -r .username <<<"$p"):$(jq -r .password <<<"$p")@${host}:$(jq -r .port <<<"$p")?sni=${host}#PM-Naive")
  fi
  if proto_exists masque; then
    local p; p="$(jq -c .protocols.masque "$PM_STATE")"
    links+=("masque://$(jq -r .username <<<"$p"):$(jq -r .password <<<"$p")@${host}:$(jq -r .port <<<"$p")?sni=${host}&allowInsecure=${ins}&insecure=${ins}&mtu=1280&version=3#PM-MASQUE")
  fi

  links=("${links[@]//#PM-/#$mn-}")
  local l; for l in "${links[@]:-}"; do [[ -n "$l" ]] && { echo; echo "$l"; }; done; echo
  [[ -n "$v6" ]] && info "IPv6 可用（$v6）：把链接里的 IPv4 换成 [$v6] 即为 IPv6 节点，TLS 协议用域名则自动双栈"
  if proto_exists wireguard; then
    local p; p="$(jq -c .protocols.wireguard "$PM_STATE")"
    local wgaddr="10.66.66.2/32" wgallow="0.0.0.0/0"
    [[ "$(state_get '.wg_ipv6')" == "false" ]] || { wgaddr="10.66.66.2/32, fd66:66::2/128"; wgallow="0.0.0.0/0, ::/0"; }
    echo "----- WireGuard 客户端配置（存为 pm-wg.conf 导入）-----"
    cat <<EOF
[Interface]
PrivateKey = $(jq -r .client_private <<<"$p")
Address = $wgaddr
MTU = 1280
DNS = 223.5.5.5, 1.1.1.1

[Peer]
PublicKey = $(jq -r .server_public <<<"$p")
PresharedKey = $(jq -r .preshared <<<"$p")
Endpoint = ${v4}:$(jq -r .port <<<"$p")
AllowedIPs = $wgallow
PersistentKeepalive = 25
EOF
  fi
  if proto_exists sudoku; then
    local sp; sp="$(jq -c .protocols.sudoku "$PM_STATE")"
    local payload
    echo "Sudoku v2（无伪装）: sudoku://$(jq -r .user_private <<<"$sp")@$host:$(jq -r .port <<<"$sp")?server_key=$(jq -r .server_public <<<"$sp")&httpmask_disable=true&padding_rate=0.1&table_type=prefer_ascii&udp_mode=on#$mn-Sudoku"
    echo; echo "Sudoku v2（HTTP 伪装）: sudoku://$(jq -r .user_private <<<"$sp")@$host:$(jq -r .port <<<"$sp")?server_key=$(jq -r .server_public <<<"$sp")&httpmask_disable=false&padding_rate=0.1&table_type=prefer_ascii&udp_mode=on#$mn-Sudoku-HTTP"
    echo "  服务器 $host  端口 $(jq -r .port <<<"$sp")  表格类型 prefer_ascii  填充率 0.1  UDP on"
  fi

  if proto_exists masque; then
    local p; p="$(jq -c .protocols.masque "$PM_STATE")"
    echo "----- MASQUE 客户端配置（sing-box/Rift endpoints 片段）-----"
    jq -n --arg host "$host" --argjson port "$(jq -r .port <<<"$p")" \
      --arg user "$(jq -r .username <<<"$p")" --arg pw "$(jq -r .password <<<"$p")" \
      --argjson ins "$([[ "$ins" == "1" ]] && echo true || echo false)" \
      '{endpoints:[{type:"masque-client",tag:"masque-out",server:$host,
        server_port:$port,username:$user,password:$pw,mtu:1280,version:[3],
        tls:{enabled:true,server_name:$host,insecure:$ins}}]}'
  fi

  echo "======================================================"
  if command -v qrencode >/dev/null && [[ -t 0 && ${#links[@]} -gt 0 ]]; then
    [[ -z "${PM_NO_QR:-}" && "$(ask '显示节点二维码？[回车是/n否] ')" =~ ^([Yy]|)$ ]] || return 0
    for l in "${links[@]}"; do echo "$l"; qrencode -t ANSIUTF8 "$l"; done
  fi
}

show_nodes_pick() {
  local keys=($(jq -r '.protocols|keys[]' "$PM_STATE")) i=1 k
  [[ ${#keys[@]} -eq 0 ]] && { warn "还没装任何协议"; return; }
  echo "选择要查看的协议（回车=全部）："
  for k in "${keys[@]}"; do echo "  $i) $k"; i=$((i+1)); done
  local c; c="$(ask '序号：')"
  if [[ "$c" =~ ^[0-9]+$ ]] && (( c>=1 && c<=${#keys[@]} )); then
    local keep="${keys[$((c-1))]}" tmp; tmp="$(mktemp)"
    jq --arg k "$keep" '.protocols |= with_entries(select(.key==$k))' "$PM_STATE" > "$tmp"
    local saved="$PM_STATE"; PM_STATE="$tmp"; show_nodes; PM_STATE="$saved"; rm -f "$tmp"
  else show_nodes; fi
}
show_mihomo() {
  local mn; mn="$(machine_name)"
  _show_mihomo_raw | sed "s/name: PM-/name: $mn-/g"
}
_show_mihomo_raw() {
  local host v4 ins; host="$(node_host)"; v4="$(state_get '.public_ipv4')"
  ins="$(insecure_flag)"; local skip=false; [[ "$ins" == "1" ]] && skip=true
  echo "# mihomo / Nikki 节点片段（粘到 proxies: 下）"
  if proto_exists vless_vision; then local p; p="$(jq -c .protocols.vless_vision "$PM_STATE")"
    cat <<EOF
  - name: PM-VLESS-Vision
    type: vless
    server: $v4
    port: $(jq -r .port <<<"$p")
    uuid: $(jq -r .uuid <<<"$p")
    flow: xtls-rprx-vision
    tls: true
    udp: true
    servername: $(jq -r .target <<<"$p")
    client-fingerprint: chrome
    reality-opts:
      public-key: $(jq -r .public_key <<<"$p")
      short-id: $(jq -r .short_id <<<"$p")
EOF
  fi
  if proto_exists hysteria2; then local p; p="$(jq -c .protocols.hysteria2 "$PM_STATE")"
    cat <<EOF
  - name: PM-Hysteria2
    type: hysteria2
    server: $host
    port: $(jq -r .port <<<"$p")
    password: $(jq -r .password <<<"$p")
    sni: $host
    skip-cert-verify: $skip
    alpn: [h3]
    obfs: salamander
    obfs-password: $(jq -r .obfs_password <<<"$p")
$( [[ -n "$(jq -r '.hop // empty' <<<"$p")" ]] && printf '    ports: "%s"\n    hop-interval: 30\n' "$(jq -r .hop <<<"$p")" )
EOF
  fi
  if proto_exists anytls; then local p; p="$(jq -c .protocols.anytls "$PM_STATE")"
    cat <<EOF
  - name: PM-AnyTLS
    type: anytls
    server: $host
    port: $(jq -r .port <<<"$p")
    password: $(jq -r .password <<<"$p")
    sni: $host
    skip-cert-verify: $skip
    client-fingerprint: chrome
    alpn: [h2, http/1.1]
    udp: true
EOF
  fi
  if proto_exists trojan; then local p; p="$(jq -c .protocols.trojan "$PM_STATE")"
    cat <<EOF
  - name: PM-Trojan
    type: trojan
    server: $host
    port: $(jq -r .port <<<"$p")
    password: $(jq -r .password <<<"$p")
    sni: $host
    skip-cert-verify: $skip
    client-fingerprint: chrome
    alpn: [h2, http/1.1]
    udp: true
EOF
  fi
  if proto_exists shadowsocks; then local p; p="$(jq -c .protocols.shadowsocks "$PM_STATE")"
    cat <<EOF
  - name: PM-Shadowsocks
    type: ss
    server: $v4
    port: $(jq -r .port <<<"$p")
    cipher: $(jq -r .method <<<"$p")
    password: $(jq -r .password <<<"$p")
    udp: true
EOF
  fi

  if proto_exists vmess; then local p; p="$(jq -c .protocols.vmess "$PM_STATE")"
    cat <<EOF
  - name: PM-VMess
    type: vmess
    server: $host
    port: $(jq -r .port <<<"$p")
    uuid: $(jq -r .uuid <<<"$p")
    alterId: 0
    cipher: auto
    udp: true
    tls: true
    skip-cert-verify: $skip
    servername: $host
    client-fingerprint: chrome
    alpn: [h2, http/1.1]
    network: ws
    ws-opts:
      path: $(jq -r .path <<<"$p")
      headers: {Host: $host}
EOF
  fi
  if proto_exists tuic; then local p; p="$(jq -c .protocols.tuic "$PM_STATE")"
    cat <<EOF
  - name: PM-TUIC
    type: tuic
    server: $host
    port: $(jq -r .port <<<"$p")
    uuid: $(jq -r .uuid <<<"$p")
    password: $(jq -r .password <<<"$p")
    sni: $host
    alpn: [h3]
    skip-cert-verify: $skip
    congestion-controller: bbr
    udp-relay-mode: native
EOF
  fi
  if proto_exists snell; then local p; p="$(jq -c .protocols.snell "$PM_STATE")"
    cat <<EOF
  - name: PM-Snell
    type: snell
    server: $v4
    port: $(jq -r .port <<<"$p")
    psk: $(jq -r .psk <<<"$p")
    version: $(jq -r .version <<<"$p")
    udp: true
EOF
  fi
  if proto_exists shadowtls; then local p; p="$(jq -c .protocols.shadowtls "$PM_STATE")"
    cat <<EOF
  - name: PM-ShadowTLS
    type: ss
    server: $v4
    port: $(jq -r .port <<<"$p")
    cipher: $(jq -r .inner_method <<<"$p")
    password: $(jq -r .inner_password <<<"$p")
    udp: true
    plugin: shadow-tls
    plugin-opts:
      host: $(jq -r .target <<<"$p")
      password: $(jq -r .password <<<"$p")
      version: 3
EOF
  fi
  if proto_exists socks; then local p; p="$(jq -c .protocols.socks "$PM_STATE")"
    cat <<EOF
  - name: PM-SOCKS
    type: socks5
    server: $v4
    port: $(jq -r .port <<<"$p")
    username: $(jq -r .username <<<"$p")
    password: $(jq -r .password <<<"$p")
    udp: true
EOF
  fi
  if proto_exists http; then local p; p="$(jq -c .protocols.http "$PM_STATE")"
    cat <<EOF
  - name: PM-HTTP
    type: http
    server: $v4
    port: $(jq -r .port <<<"$p")
    username: $(jq -r .username <<<"$p")
    password: $(jq -r .password <<<"$p")
EOF
  fi
  if proto_exists ssh; then local p; p="$(jq -c .protocols.ssh "$PM_STATE")"
    cat <<EOF
  - name: PM-SSH
    type: ssh
    server: $v4
    port: $(jq -r .port <<<"$p")
    username: $(jq -r .username <<<"$p")
    password: $(jq -r .password <<<"$p")
EOF
  fi
  if proto_exists sudoku; then
    local sp; sp="$(jq -c .protocols.sudoku "$PM_STATE")"
    cat <<EOF
  - name: PM-Sudoku
    type: sudoku
    server: $host
    port: $(jq -r .port <<<"$sp")
    key: "$(jq -r .user_private <<<"$sp")"
    server-key: "$(jq -r .server_public <<<"$sp")"
    table-type: prefer_ascii
    padding-rate: 0.1
    udp-mode: on
    # 服务端同端口同时接受无伪装与 HTTP 伪装；开伪装加下面两行：
    # httpmask:
    #   disable: false
EOF
  fi
  proto_exists naive && warn "Naive 的 mihomo 不支持，请用分享链接导入 sing-box 系客户端（Rift 等）"
  proto_exists masque && warn "MASQUE 的 mihomo 不支持，请用菜单18的客户端 JSON 片段导入 sing-box 系客户端（Rift 等）"
  proto_exists wireguard && warn "WireGuard 无 mihomo 片段，请用菜单18的 pm-wg.conf 配置导入"
  proto_exists vless_xhttp && warn "VLESS-XHTTP 的 mihomo 片段请用分享链接导入（各版本 xhttp 字段不一）"
}


# ---------- 订阅 ----------
gen_subscription() { # 把节点链接打包成 base64 订阅文件（Rift 订阅更新用）
  local token port
  token="$(state_get '.sub_token')"
  [[ -n "$token" ]] || { token="$(openssl rand -hex 16)"; state_set_str '.sub_token' "$token"; }
  port="$(state_get '.sub_port')"
  if [[ -z "$port" ]]; then
    while :; do port=$((RANDOM % 40000 + 20000)); port_in_use tcp "$port" || break; done
    state_set '.sub_port' "$port"
  fi
  mkdir -p "$PM_HOME/sub"
  # 从 show_nodes 输出提取链接行（去掉 Sudoku 前缀说明与 SSH 备注）
  PM_NO_QR=1 show_nodes 2>/dev/null | grep -oE '(vless|vmess|trojan|ss|socks|http|tuic|snell|naive\+https|hysteria2|anytls|masque|sudoku)://[^ ]+' \
    | sed 's/（.*$//' > "$PM_HOME/links.txt"
  base64 -w0 "$PM_HOME/links.txt" > "$PM_HOME/sub/$token.txt"
  rm -f "$PM_HOME/sub/links.txt"
  chmod 600 "$PM_HOME/sub/$token.txt" "$PM_HOME/links.txt"
}
setup_subscription() {
  echo "机器名：$(machine_name)"
  if [[ -n "$(state_get '.sub_token')" ]]; then
    echo "1) 查看/轮换订阅  2) 关闭订阅  3) 改机器名  0) 返回"
  else
    echo "1) 开启订阅  3) 改机器名  0) 返回"
  fi
  case "$(ask '选择：')" in
    2) [[ -n "$(state_get '.sub_token')" ]] && { systemctl disable --now proxy-menu-sub 2>/dev/null || true; state_set_str '.sub_token' ''; rm -rf "$PM_HOME/sub"; rm -f "$PM_HOME/links.txt"; ok "订阅已关闭"; }; return ;;
    3) rename_machine; return ;;
    0) return ;;
  esac
  if ! sub_https_ready; then
    warn "无域名证书，订阅将走明文 HTTP，全部节点密钥明文过网"
    [[ "$(ask '仍要开启明文订阅？输入1确认，回车取消 ')" =~ ^1$ ]] || { info "已取消"; return 0; }
  fi
  if [[ -n "$(state_get '.sub_token')" && "$(ask '已有订阅，轮换 token（旧地址失效）？输入1确认，回车保留 ')" =~ ^1$ ]]; then
    rm -f "$PM_HOME/sub/$(state_get '.sub_token').txt"
    state_set_str '.sub_token' "$(openssl rand -hex 16)"
  fi
  gen_subscription
  local token port domain scheme host
  token="$(state_get '.sub_token')"; port="$(state_get '.sub_port')"
  domain="$(state_get '.domain')"
  cat >"$PM_HOME/sub_server.py" <<'PYEOF'
import http.server, ssl, os, sys
port = int(sys.argv[1]); directory = sys.argv[2]
cert = os.path.join(os.path.dirname(directory), "cert", "fullchain.pem")
key = os.path.join(os.path.dirname(directory), "cert", "privkey.pem")
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        name = self.path.lstrip("/").split("?")[0]
        # 只响应 <token>.txt，其余一律 404，禁止目录列表与明文 links
        if "/" in name or not name.endswith(".txt") or len(name) < 20:
            self.send_error(404); return
        path = os.path.join(directory, name)
        if not os.path.isfile(path):
            self.send_error(404); return
        data = open(path, "rb").read()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers(); self.wfile.write(data)
    def log_message(self, *a): pass
handler = Handler
httpd = http.server.ThreadingHTTPServer(("0.0.0.0", port), handler)
if len(sys.argv) > 3 and sys.argv[3] == "1" and os.path.exists(cert) and os.path.exists(key):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(cert, key)
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
httpd.serve_forever()
PYEOF
  cat >"$PM_SYSTEMD_DIR/proxy-menu-sub.service" <<EOF
[Unit]
Description=proxy-menu subscription
After=network.target
[Service]
ExecStart=/usr/bin/python3 $PM_HOME/sub_server.py $port $PM_HOME/sub $(sub_https_ready && echo 1 || echo 0)
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload 2>/dev/null || true
  svc sub restart || return 1
  apply_firewall
  if sub_https_ready; then
    scheme="https"; host="$domain"
  else
    scheme="http"; host="$(state_get '.public_ipv4')"
  fi
  [[ "$scheme" == "http" ]] && warn "无域名证书，订阅走明文 HTTP，全部节点密钥明文过网！建议绑域名走 HTTPS"
  ok "订阅地址（请勿外传，含全部节点密钥）："
  echo "$scheme://$host:$port/$token.txt"
  info "WireGuard/SSH 不在订阅内，去菜单 18 看配置"
  info "改动协议后重新运行菜单 26 或 bash proxy-menu.sh sub 刷新订阅内容，地址不变"
}

# ---------- 管理 ----------
declare -A PROTO_NAMES=(
  [vless_vision]="VLESS-REALITY-Vision" [vless_xhttp]="VLESS-REALITY-XHTTP"
  [hysteria2]="Hysteria2" [anytls]="AnyTLS" [trojan]="Trojan"
  [shadowsocks]="Shadowsocks" [wireguard]="WireGuard"
  [vmess]="VMess-WS-TLS" [socks]="SOCKS" [http]="HTTP" [ssh]="SSH" [masque]="MASQUE"
  [shadowtls]="ShadowTLS" [tuic]="TUIC" [snell]="Snell" [naive]="Naive" [sudoku]="Sudoku"
)
installed_keys() { jq -r '.protocols | keys[]' "$PM_STATE"; }

show_status() {
  local bad=0 k; for k in $(installed_keys); do ss -lntupH 2>/dev/null | grep -q ":$(proto_get "$k" port) " || bad=$((bad+1)); done
  if [[ -z "$(installed_keys)" ]]; then echo "尚未安装协议"; elif (( bad==0 )); then echo "✓ 体检：全部正常"; else echo "✗ 体检：$bad 个协议没监听，先菜单33重启，还不行菜单32看日志"; fi
  local xv="未安装" sv="未安装"
  [[ -x "$XRAY_BIN" ]] && xv="$("$XRAY_BIN" version 2>/dev/null | head -1)"
  [[ -x "$SINGBOX_BIN" ]] && sv="$("$SINGBOX_BIN" version 2>/dev/null | head -1)"
  echo "proxy-menu v$SCRIPT_VERSION  已装 Xray：$xv  已装 sing-box：$sv"
  [[ -n "$XRAY_VERSION$SINGBOX_VERSION" ]] && \
    echo "目标版本（自动追最新）：Xray v$XRAY_VERSION / sing-box v$SINGBOX_VERSION"
  echo "${c_cyn}公网 IPv4：$(state_get '.public_ipv4')  IPv6：$(state_get '.public_ipv6')${c_off}"
  echo "证书：$(state_get '.cert_mode') $(state_get '.domain') 到期 $(cert_expiry)"
  # 证书剩余天数
  if cert_ready; then
    local end_ts now_ts days
    end_ts="$(date -d "$(cert_expiry)" +%s 2>/dev/null || echo 0)"
    now_ts="$(date +%s)"
    if [[ "$end_ts" -gt 0 ]]; then
      days=$(( (end_ts - now_ts) / 86400 ))
      echo "证书剩余：${days} 天$([[ $days -lt 15 ]] && echo '（不足 15 天，请检查续期）')"
    fi
  fi
  local k
  if [[ -z "$(installed_keys)" ]]; then echo "${c_cyn}尚未安装任何协议${c_off}"; return; fi
  echo "协议与端口监听："
  for k in $(installed_keys); do
    local net port listen="?"
    net="$(proto_get "$k" net)"; port="$(proto_get "$k" port)"
    if command -v ss >/dev/null; then
      if ss -tuln 2>/dev/null | grep -qE "[:.]$port[[:space:]]"; then
        listen="监听中"
      else
        listen="${c_red}未监听!${c_off}"
      fi
    fi
    printf '  %-24s %s/%s  %s\n' "${PROTO_NAMES[$k]:-$k}" "$net" "$port" "$listen"
  done
  echo "服务状态："
  local s
  for s in xray singbox sudoku decoy sub sshd; do
    local st
    st="$(systemctl is-active "proxy-menu-$s" 2>/dev/null || true)"
    [[ -n "$st" && "$st" != "inactive" ]] && printf '  proxy-menu-%s：%s\n' "$s" "$st"
  done
  if proto_exists wireguard; then
    printf '  wg-quick@pm-wg0：%s\n' "$(systemctl is-active wg-quick@pm-wg0 2>/dev/null || echo 未运行)"
  fi
  local tv="未安装"
  [[ -x "$SUDOKU_BIN" ]] && tv="$("$SUDOKU_BIN" --version 2>/dev/null | head -1 || echo 已安装)"
  echo "已装 tsudoku：$tv"
  if [[ -s "$PM_HOME/relay.txt" ]]; then
    echo "中转：$(wc -l < "$PM_HOME/relay.txt") 条，nft 表 $(nft list table inet proxy_menu_relay >/dev/null 2>&1 && echo 在 || echo 不在!)"
  fi
  local sp; sp="$(state_get '.sub_port')"
  [[ -n "$sp" ]] && echo "订阅端口：$sp $(ss -tln 2>/dev/null | grep -qE "[:.]$sp[[:space:]]" && echo 监听中 || echo 未监听!)"
}

pick_installed() { # 输出选中的协议键
  local keys=() k i=1
  for k in $(installed_keys); do keys+=("$k"); echo "  $i) ${PROTO_NAMES[$k]:-$k}（$(proto_get "$k" port)）" >&2; i=$((i+1)); done
  [[ ${#keys[@]} -gt 0 ]] || { warn "尚未安装任何协议"; return 1; }
  local n; while :; do n="$(ask '选择编号（0返回）：')"; [[ "$n" == "0" ]] && return 1
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= ${#keys[@]} )) && break; warn "编号无效，重选"; done
  printf '%s' "${keys[$((n-1))]}"
}
remove_proto() {
  local k; k="$(pick_installed)" || return 1
  [[ "$(ask "确认删除 ${PROTO_NAMES[$k]:-$k}？输入1确认，回车取消 ")" =~ ^1$ ]] || return 0
  cp "$PM_STATE" "$PM_HOME/state-before-delete.json"; proto_del "$k"; apply_all && ok "已删除 ${PROTO_NAMES[$k]:-$k}（旧链接失效，订阅已刷新；误删可恢复 state-before-delete.json）"
}
change_port() {
  local k net port hop="" hop_set=0; k="$(pick_installed)" || return 1
  net="$(proto_get "$k" net)"; port="$(proto_get "$k" port)"
  if [[ "$k" == "hysteria2" ]]; then
    echo "当前主端口 $port，跳跃范围 $(state_get '.protocols.hysteria2.hop' || true)"
    echo "1) 改主端口  2) 改跳跃范围  3) 都改  0) 返回"
    local _c; _c="$(ask '选择：')"
    case "$_c" in
      1) port="$(ask_port "$net" "Hysteria2")" || return 1 ;;
      2|3)
        [[ "$_c" == "3" ]] && { port="$(ask_port "$net" "Hysteria2")" || return 1; }
        hop="$(ask '跳跃范围（如 20000-30000，r=随机，0=关闭跳跃，回车取消）：')"
        [[ -n "$hop" ]] || { info "已取消"; return 0; }
        if [[ "$hop" == "0" ]]; then hop=""; hop_set=1
        elif [[ "$hop" == "r" ]]; then
          local tries=0 hs he up bad
          while (( tries < 20 )); do
            hs=$((RANDOM%15000+20000)); he=$((hs + RANDOM%5000 + 5000)); bad=0
            for up in $(jq -r '.protocols[].port' "$PM_STATE") $(ss -ulnH 2>/dev/null | awk '{print $5}' | grep -oE '[0-9]+$' | sort -u); do
              (( up >= hs && up <= he )) && bad=1
            done
            [[ "$bad" == "0" ]] && break; tries=$((tries+1))
          done
          [[ "$bad" == "1" ]] && { err "随机跳跃段多次重叠，请手动填范围"; return 1; }
          hop="$hs-$he"; hop_set=1
        elif [[ "$hop" =~ ^([0-9]+)-([0-9]+)$ ]]; then
          local hs="${BASH_REMATCH[1]}" he="${BASH_REMATCH[2]}" up overlap=0
          if (( hs < 10000 || he > 65535 || hs >= he || he - hs > 20000 )); then
            err "跳跃范围不合法（需 10000-65535 内、跨度不超过 20000）"; return 1
          fi
          for up in $(jq -r '.protocols[].port' "$PM_STATE") $(ss -ulnH 2>/dev/null | awk '{print $5}' | grep -oE '[0-9]+$' | sort -u); do
            (( up >= hs && up <= he )) && overlap=1
          done
          [[ "$overlap" == "1" ]] && { err "跳跃范围与已装协议端口重叠，换一段"; return 1; }
          hop_set=1
        else err "格式不对，如 20000-30000"; return 1; fi ;;
      0) return 0 ;;
      *) err "选择无效"; return 1 ;;
    esac
  else
    port="$(ask_port "$net" "${PROTO_NAMES[$k]:-$k}")" || return 1
  fi
  cp "$PM_STATE" "$PM_HOME/state-before-change.json"
  local tmp; tmp="$(mktemp)"
  if [[ "$hop_set" == "1" ]]; then
    if [[ -n "$hop" ]]; then
      jq --arg k "$k" --argjson p "$port" --arg hop "$hop" '.protocols[$k].port = $p | .protocols[$k].hop = $hop' "$PM_STATE" >"$tmp"
    else
      jq --arg k "$k" --argjson p "$port" '.protocols[$k].port = $p | del(.protocols[$k].hop)' "$PM_STATE" >"$tmp"
    fi
  else
    jq --arg k "$k" --argjson p "$port" '.protocols[$k].port = $p' "$PM_STATE" >"$tmp"
  fi
  mv "$tmp" "$PM_STATE" && chmod 600 "$PM_STATE"
  if apply_all; then ok "端口已改为 $port，记得更新客户端和安全组"; show_nodes
  else cp "$PM_HOME/state-before-change.json" "$PM_STATE"; apply_all; err "改端口失败，已回滚原端口"; return 1; fi
}
change_target() {
  local k other target
  echo "  1) VLESS-REALITY-Vision"; echo "  2) VLESS-REALITY-XHTTP"; echo "  3) ShadowTLS"
  case "$(ask '选择：')" in
    1) k=vless_vision; other="$(proto_get vless_xhttp target)" ;;
    2) k=vless_xhttp; other="$(proto_get vless_vision target)" ;;
    3) k=shadowtls; other="" ;;
    *) err "选择无效"; return 1 ;;
  esac
  proto_exists "$k" || { err "${PROTO_NAMES[$k]} 未安装"; return 1; }
  target="$(pick_target "$other")" || return 1
  local tmp; tmp="$(mktemp)"
  jq --arg k "$k" --arg t "$target" '.protocols[$k].target = $t' "$PM_STATE" >"$tmp" \
    && mv "$tmp" "$PM_STATE" && chmod 600 "$PM_STATE"
  apply_all && { ok "伪装目标已换为 $target，客户端 SNI 同步更新"; show_nodes; }
}
update_cores() {
  [[ -n "$XRAY_VERSION$SINGBOX_VERSION" ]] || resolve_versions
  info "更新核心到最新版（Xray v$XRAY_VERSION / sing-box v$SINGBOX_VERSION），失败自动回滚"
  [[ "$(ask '确认更新？[回车是/n否] ')" =~ ^([Yy]|)$ ]] || { info "已取消更新"; return 0; }
  local b; b="$(mktemp -d)"
  [[ -x "$XRAY_BIN" ]] && cp "$XRAY_BIN" "$b/xray"
  [[ -x "$SINGBOX_BIN" ]] && cp "$SINGBOX_BIN" "$b/sing-box"
  [[ -x "$SUDOKU_BIN" ]] && cp "$SUDOKU_BIN" "$b/sudoku"
  # 不先删旧二进制：下载校验在临时文件完成，成功才替换，失败服务不停
  if PM_FORCE_INSTALL=1 apply_all; then ok "核心已更新"; else
    warn "更新失败，回滚旧核心"
    [[ -f "$b/xray" ]] && install -m 755 "$b/xray" "$XRAY_BIN"
    [[ -f "$b/sing-box" ]] && install -m 755 "$b/sing-box" "$SINGBOX_BIN"
    [[ -f "$b/sudoku" ]] && install -m 755 "$b/sudoku" "$SUDOKU_BIN"
    apply_all
  fi
  rm -rf "$b"
}
backup_all() {
  local f="/root/proxy-menu-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar -czf "$f" -C / "${PM_HOME#/}" 2>/dev/null && chmod 600 "$f" \
    || { err "备份失败"; return 1; }
  ok "备份完成：$f（含密钥和证书，请存到安全处，不要放共享/云盘明文）"
}
restore_backup() {
  case "$PM_HOME" in /etc/proxy-menu|/etc/proxy-menu/*) ;; *) err "PM_HOME=$PM_HOME 不是 /etc/proxy-menu，拒绝恢复（防误删）"; return 1 ;; esac
  local files=(/root/proxy-menu-backup-*.tar.gz)
  [[ -e "${files[0]}" ]] || { err "没找到 /root/proxy-menu-backup-*.tar.gz"; return 1; }
  local i=1 f
  for f in "${files[@]}"; do echo "  $i) $f"; i=$((i+1)); done
  local n; n="$(ask '恢复哪个编号？ ')"
  [[ "$n" =~ ^[0-9]+$ ]] && (( 10#$n>=1 && 10#$n<=${#files[@]} )) || { err "编号无效"; return 1; }
  f="${files[$((10#$n-1))]}"
  local members; members="$(tar -tzf "$f" 2>/dev/null)" || { err "备份包损坏"; return 1; }
  grep -qx 'etc/proxy-menu/state.json' <<<"$members" || { err "备份包不含 state.json，拒绝恢复"; return 1; }
  if grep -q '\.\.' <<<"$members" || grep -qvE '^etc/proxy-menu(/.*)?$' <<<"$members"; then err "备份包含 etc/proxy-menu 之外的文件，拒绝恢复"; return 1; fi
  if tar -tvzf "$f" 2>/dev/null | grep -qE '^[lhbcps]'; then err "备份包含链接/设备文件，拒绝恢复"; return 1; fi
  [[ "$(ask "确认恢复 $f（覆盖当前配置）？输入1确认，回车取消 ")" =~ ^1$ ]] || return 0
  backup_all || { err "恢复前备份当前配置失败，已取消恢复"; return 1; }
  if [[ "${PM_NO_SYSTEMD:-0}" != "1" ]]; then
    systemctl stop proxy-menu-singbox proxy-menu-xray proxy-menu-sudoku \
      proxy-menu-decoy proxy-menu-sub proxy-menu-sshd wg-quick@pm-wg0 >/dev/null 2>&1 || true
  fi
  local tmpd; tmpd="$(mktemp -d)"
  if ! tar -xzf "$f" -C "$tmpd" || ! jq -e . "$tmpd/etc/proxy-menu/state.json" >/dev/null; then
    err "解包或 state.json 校验失败，未恢复，服务拉回"; rm -rf "$tmpd"; apply_all; return 1
  fi
  local bak="$PM_HOME.bak.$$"
  rm -rf "$bak"; mv "$PM_HOME" "$bak" || { err "旧配置挪走失败，未恢复"; rm -rf "$tmpd"; apply_all; return 1; }
  if ! mv "$tmpd/etc/proxy-menu" "$PM_HOME"; then
    err "恢复写入失败，旧配置移回"; mv "$bak" "$PM_HOME"; rm -rf "$tmpd"; apply_all; return 1
  fi
  rm -rf "$tmpd"; chmod 700 "$PM_HOME"
  if apply_all; then rm -rf "$bak"; ok "已恢复并生效"; self_check; print_ports_list
  else err "恢复后生效失败，旧配置移回并重新生效"; rm -rf "$PM_HOME"; mv "$bak" "$PM_HOME"; apply_all; return 1; fi
}
backup_menu() {
  if [[ -z "$(installed_keys)" && -z "$(state_get '.domain')" && -t 0 ]]; then
    info "首次使用推荐顺序：先配域名证书（Trojan/Naive/AnyTLS 需要）→ 装协议（新手输 rec）→ 菜单 26 开订阅"
  fi
  local a; a="$(ask '1) 备份 2) 恢复 [1] ')"; a="${a:-1}"
  if [[ "$a" == "2" ]]; then restore_backup; else backup_all; fi
}
self_update() {
  [[ "$(ask "当前 v$SCRIPT_VERSION，从 GitHub 拉最新版脚本并重启菜单？[回车是/n否] ")" =~ ^([Yy]|)$ ]] || return 0
  warn "更新来源为 GitHub 仓库 Bao-ccc/proxy-menu（无签名校验，仓库被攻破则更新有风险）"
  local tmp target sha ver; tmp="$(mktemp)"
  target="/usr/local/bin/proxy-menu"
  sha="$(curl -fsSL --max-time 15 https://api.github.com/repos/Bao-ccc/proxy-menu/commits/main 2>/dev/null | jq -r '.sha // empty')"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { err "拿不到仓库最新提交号，未更新"; rm -f "$tmp"; return 1; }
  curl -fsSL "https://raw.githubusercontent.com/Bao-ccc/proxy-menu/$sha/proxy-menu.sh" -o "$tmp" \
    && bash -n "$tmp" || { err "下载或校验失败，未更新"; rm -f "$tmp"; return 1; }
  ver="$(grep -oE 'SCRIPT_VERSION="[0-9.]+"' "$tmp" | head -1 | cut -d'"' -f2)"
  info "将更新到 v$ver（提交 ${sha:0:7}，sha256 $(sha256sum "$tmp" | cut -c1-16)…）"
  if [[ -z "$ver" || "$(printf '%s\n%s\n' "$SCRIPT_VERSION" "$ver" | sort -V | tail -1)" != "$ver" ]]; then
    err "线上版本 v$ver 不比当前 v$SCRIPT_VERSION 新，未更新"; rm -f "$tmp"; return 1
  fi
  [[ -f "$target" ]] && cp "$target" "$target.bak"
  cp "$tmp" "$target" && chmod +x "$target" || { err "写入 $target 失败，未更新"; rm -f "$tmp"; return 1; }
  rm -f "$tmp"
  ok "已更新（旧版留 $target.bak），重启菜单"
  exec bash "$target"
}
show_logs() {
  local svcs=(singbox xray sudoku decoy sub sshd) i=1 x
  local names=(sing-box核心 Xray核心 Sudoku 伪装页 订阅 SSH代理); for x in "${names[@]}"; do echo "  $i) $x"; i=$((i+1)); done
  echo "  $i) WireGuard"
  local n; n="$(ask '看哪个日志编号？ ')"
  [[ "$n" =~ ^[0-9]+$ ]] || { warn "编号无效"; return; }
  if (( 10#$n>=1 && 10#$n<=${#svcs[@]} )); then journalctl -u "proxy-menu-${svcs[$((10#$n-1))]}" -n 50 --no-pager
  elif (( 10#$n==${#svcs[@]}+1 )); then journalctl -u wg-quick@pm-wg0 -n 50 --no-pager; fi
}
uninstall_all() {
  [[ "$(ask '确认卸载 proxy-menu？输入1确认，回车取消 ')" =~ ^1$ ]] || return 0
  svc xray stop; svc singbox stop; svc sudoku stop; svc decoy stop; svc sub stop
  systemctl disable --now wg-quick@pm-wg0 proxy-menu-sshd proxy-menu-cert.timer \
    proxy-menu-firewall >/dev/null 2>&1 || true
  nft delete table inet proxy_menu 2>/dev/null || true
  nft delete table inet proxy_menu_hop 2>/dev/null || true
  nft delete table inet proxy_menu_relay 2>/dev/null || true
  systemctl disable proxy-menu-relay >/dev/null 2>&1 || true
  rm -f /etc/sysctl.d/99-proxy-menu-forward.conf
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
    for pr in $(jq -r '.protocols[] | "\(.port)/\(if .net=="udp" then "udp" else "tcp" end)"' "$PM_STATE" 2>/dev/null); do
      ufw delete allow "$pr" >/dev/null 2>&1 || true
    done
    local sp; sp="$(state_get '.sub_port')"
    [[ -n "$sp" ]] && ufw delete allow "$sp/tcp" >/dev/null 2>&1 || true
  fi
  [[ -f "$PM_HOME/.pmssh_created" ]] && userdel pmssh >/dev/null 2>&1 || true
  rm -f "$PM_SYSTEMD_DIR"/proxy-menu-*.service "$PM_SYSTEMD_DIR"/proxy-menu-*.timer
  rm -f "$XRAY_BIN" "$SINGBOX_BIN" "$SUDOKU_BIN" "$PM_WG_CONF"
  systemctl daemon-reload 2>/dev/null || true
  if [[ "$(ask '连同配置/证书/密钥一起删除？输入1确认，回车保留 ')" =~ ^1$ ]]; then
    if [[ "$PM_HOME" == "/etc/proxy-menu" && ! -L "$PM_HOME" ]]; then
      rm -rf "$PM_HOME"; ok "已全部卸载"
    else
      err "PM_HOME=$PM_HOME 不是预期路径，拒绝递归删除，请手动处理"
    fi
  else
    ok "已卸载，配置保留在 $PM_HOME（重装脚本可恢复）"
  fi
}

# ---------- 自测（本地验证配置生成，不碰系统服务） ----------
selftest() {
  # 强制隔离：绝不碰生产 /etc/proxy-menu
  PM_HOME="$(mktemp -d)"; PM_BIN_DIR="$PM_HOME/bin"; PM_SYSTEMD_DIR="$PM_HOME/systemd"
  PM_STATE="$PM_HOME/state.json"; PM_CERT_DIR="$PM_HOME/cert"; PM_ACME_HOME="$PM_HOME/acme"
  XRAY_BIN="$PM_BIN_DIR/xray"; SINGBOX_BIN="$PM_BIN_DIR/sing-box"; SUDOKU_BIN="$PM_BIN_DIR/sudoku"
  mkdir -p "$PM_SYSTEMD_DIR"
  PM_NO_SYSTEMD=1; export PM_NO_SYSTEMD
  PM_WG_CONF="$PM_HOME/pm-wg0.conf"
  state_init
  state_set_str '.public_ipv4' '203.0.113.10'
  state_set_str '.public_ipv6' '2001:db8::10'
  state_set_str '.domain' 'node.example.com'
  state_set_str '.cert_mode' 'acme-http'
  mkdir -p "$PM_CERT_DIR"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$PM_CERT_DIR/privkey.pem" -out "$PM_CERT_DIR/fullchain.pem" \
    -days 1 -subj "/CN=node.example.com" >/dev/null 2>&1
  proto_set vless_vision '{"net":"tcp","port":23456,"uuid":"11111111-2222-3333-4444-555555555555","private_key":"OLvfs6c8KctMZd7333Rwp3u9sMvEAxC5ugtdKgxMZn4","public_key":"lFfM2tpf4dvXFkrGrj1Mt-tTLsHn6vO_OVK49z1H8jE","short_id":"0123456789abcdef","target":"www.samsung.com","path":"/abcd"}'
  proto_set vless_xhttp '{"net":"tcp","port":23457,"uuid":"11111111-2222-3333-4444-555555555556","private_key":"OLvfs6c8KctMZd7333Rwp3u9sMvEAxC5ugtdKgxMZn4","public_key":"lFfM2tpf4dvXFkrGrj1Mt-tTLsHn6vO_OVK49z1H8jE","short_id":"0123456789abcde0","target":"dl.google.com","path":"/ef01"}'
  proto_set hysteria2 '{"net":"udp","port":23458,"password":"testpass123","obfs_password":"obfspass123","hop":"20000-30000"}'
  proto_set anytls '{"net":"tcp","port":23459,"password":"testpass123"}'
  proto_set trojan '{"net":"tcp","port":23460,"password":"testpass123"}'
  proto_set shadowsocks '{"net":"both","port":23461,"method":"2022-blake3-aes-128-gcm","password":"MDEyMzQ1Njc4OWFiY2RlZg=="}'
  proto_set wireguard '{"net":"udp","port":23462,"server_private":"c2VydmVyLXByaXZhdGUta2V5LWZvci10ZXN0LW9ubHk=","server_public":"c2VydmVyLXB1YmxpYy1rZXktZm9yLXRlc3Qtb25seQ==","client_private":"Y2xpZW50LXByaXZhdGUta2V5LWZvci10ZXN0LW9ubHk=","client_public":"Y2xpZW50LXB1YmxpYy1rZXktZm9yLXRlc3Qtb25seQ==","preshared":"cHJlc2hhcmVkLWtleS1mb3ItdGVzdC1vbmx5LXBzay0="}'
  proto_set vmess '{"net":"tcp","port":23463,"uuid":"dd967647-5ce1-4bd0-9315-e31dd6016f2b","path":"/abcd1234"}'
  proto_set socks '{"net":"tcp","port":23464,"username":"user","password":"testpass123"}'
  proto_set http '{"net":"tcp","port":23465,"username":"user","password":"testpass123"}'
  proto_set ssh '{"net":"tcp","port":23466,"username":"pmssh","password":"testpass123"}'
  proto_set shadowtls '{"net":"tcp","port":23467,"password":"testpass123","target":"www.nvidia.com","inner_port":23477,"inner_method":"2022-blake3-aes-128-gcm","inner_password":"MDEyMzQ1Njc4OWFiY2RlZg=="}'
  proto_set tuic '{"net":"udp","port":23468,"uuid":"dd967647-5ce1-4bd0-9315-e31dd6016f2b","password":"testpass123"}'
  proto_set snell '{"net":"tcp","port":23469,"version":4,"psk":"testpsk123456789"}'
  proto_set naive '{"net":"tcp","port":23470,"username":"user","password":"testpass123"}'

  proto_set masque '{"net":"udp","port":23471,"username":"user","password":"testpass123"}'
  proto_set sudoku '{"net":"both","port":23472,"user_private":"userprivkey123","server_public":"serverpubkey456"}'
  gen_xray_config && jq -e '.inbounds | length == 1' "$PM_HOME/xray.json" >/dev/null \
    && ok "xray.json 生成正确（仅 XHTTP 1 个入站）" || { err "xray.json 失败"; return 1; }
  gen_singbox_config && jq -e '.inbounds | length == 13' "$PM_HOME/singbox.json" >/dev/null \
    && ok "singbox.json 生成正确（13 个入站 + MASQUE 端点）" || { err "singbox.json 失败"; return 1; }
  gen_wg_config && grep -q 'ListenPort = 23462' "$PM_WG_CONF" \
    && ok "WireGuard 配置生成正确" || { err "WireGuard 配置失败"; return 1; }
  port_in_use tcp 23456 && ok "端口占用检测（状态内）正确" || { err "端口检测失败"; return 1; }
  local rp; rp="$(random_port tcp)"
  [[ "$rp" =~ ^[0-9]+$ ]] && (( rp >= 10000 )) && ok "随机端口 $rp" || { err "随机端口失败"; return 1; }
  local nodes_out mihomo_out
  nodes_out="$(show_nodes </dev/null)"; echo "$nodes_out"
  mihomo_out="$(show_mihomo 2>/dev/null)"; echo "$mihomo_out"
  grep -q 'mport=20000-30000' <<<"$nodes_out" && grep -q 'udp_mode=on' <<<"$nodes_out" \
    && grep -q 'ports: "20000-30000"' <<<"$mihomo_out" && grep -q 'hop-interval: 30' <<<"$mihomo_out" \
    && grep -q 'udp-mode: on' <<<"$mihomo_out" && grep -qE 'name: .+-Sudoku$' <<<"$mihomo_out" \
    && ok "节点链接与 mihomo 片段字段完整（Hy2 跳跃/Sudoku）" || { err "链接/片段字段缺失"; return 1; }
  state_set_str '.machine_name' 'Test VPS #1'
  [[ "$(machine_name)" == "Test-VPS--1" ]] && grep -q 'Test-VPS--1-' <<<"$(show_nodes </dev/null)" \
    && ok "机器名清洗一致（链接/片段/菜单头）" || { err "机器名清洗不一致"; return 1; }
  ok "自测通过"
}

# ---------- 菜单 ----------
show_header() { # 菜单顶部精简状态（3-4 行），详细看菜单 27
  local xv="-" sv="-" tv="-"
  [[ -x "$XRAY_BIN" ]] && xv="$("$XRAY_BIN" version 2>/dev/null | awk 'NR==1{print $2}')"
  [[ -x "$SINGBOX_BIN" ]] && sv="$("$SINGBOX_BIN" version 2>/dev/null | awk 'NR==1{print $3}')"
  [[ -x "$SUDOKU_BIN" ]] && tv="已装"
  local cores=""
  [[ "$xv" != "-" ]] && cores+="Xray $xv  "
  [[ "$sv" != "-" ]] && cores+="sing-box $sv  "
  [[ "$tv" != "-" ]] && cores+="tsudoku $tv  "
  printf '%sproxy-menu v%s%s  %s\n' "$c_cyn" "$SCRIPT_VERSION" "$c_off" "${cores:-未装核心}"
  local ip4 ip6 dom
  ip4="$(state_get '.public_ipv4')"; ip6="$(state_get '.public_ipv6')"
  dom="$(state_get '.domain')"
  echo "${c_cyn}机器 $(machine_name)  公网 ${ip4:-?}${ip6:+ / $ip6}${dom:+  域名 $dom}${c_off}"
  local keys; keys="$(installed_keys)"
  if [[ -n "$keys" ]]; then
    local line="" k
    for k in $keys; do
      line+="${PROTO_NAMES[$k]:-$k}:$(proto_get "$k" port)  "
    done
    echo "${c_cyn}已装：$line${c_off}"
  else
    echo "${c_cyn}尚未安装任何协议${c_off}"
  fi
  local cc; cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
  [[ -n "$(state_get '.sub_token')" ]] && echo "${c_cyn}● 订阅：已开启（菜单26查看）${c_off}" || echo "${c_cyn}○ 订阅：未开启（菜单26开启）${c_off}"
  if [[ -f /etc/sysctl.d/99-proxy-menu-bbr.conf ]]; then local buf; buf="$(grep -oE 'rmem_max=[0-9]+' /etc/sysctl.d/99-proxy-menu-bbr.conf | cut -d= -f2)"; echo "${c_cyn}● BBR：已开启（$cc，缓冲 $((buf/1048576))MB 档）${c_off}"; else echo "${c_cyn}○ BBR：未开启（当前 $cc，菜单28开启）${c_off}"; fi
}
pause_menu() { # 查看类操作后停住，方便复制
  [[ -t 0 ]] && read -r -p "按回车返回菜单..." _ || true
}
system_tuning() { # 可选：BBR 分档调优 + fail2ban，选择权在用户
  local cc mem buf
  cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
  mem="$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)"
  echo "当前拥塞控制：$cc  内存：${mem}MB"
  if [[ -f /etc/sysctl.d/99-proxy-menu-bbr.conf ]]; then
    if [[ "$(ask '已开启调优，恢复原厂？[回车否/1是] ')" =~ ^1$ ]]; then
      rm -f /etc/sysctl.d/99-proxy-menu-bbr.conf; sed -i 's/^#pm-disabled //' /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null || true
      sysctl --system >/dev/null 2>&1
      ok "已恢复，重启后完全生效"
      return
    fi
  elif [[ "$(ask '开启 BBR+fq 按内存分档调优？含缓冲/fastopen 等系统级参数，全系统 TCP 生效 [回车是/n否] ')" =~ ^([Yy]|)$ ]]; then
    modprobe tcp_bbr 2>/dev/null || true
    if ! sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
      err "内核无 BBR 模块，无法开启"; return
    fi
    if (( mem < 384 )); then buf=4194304
    elif (( mem < 768 )); then buf=8388608
    elif (( mem < 1536 )); then buf=16777216
    else buf=33554432; fi
    local conflicts; conflicts="$(grep -RlE '^(net\.core\.(default_qdisc|rmem_max|wmem_max|somaxconn|netdev_max_backlog)|net\.ipv4\.(tcp_congestion_control|tcp_rmem|tcp_wmem|tcp_fastopen|tcp_mtu_probing|tcp_notsent_lowat|tcp_slow_start_after_idle|ip_local_port_range|udp_rmem_min|udp_wmem_min|tcp_max_syn_backlog|tcp_tw_reuse))' /etc/sysctl.conf /etc/sysctl.d/*.conf 2>/dev/null | grep -v 99-proxy-menu-bbr || true)"
    if [[ -n "$conflicts" ]]; then
      echo "发现旧调优参数："; echo "$conflicts"
      local c2; c2="$(ask '1备份注释冲突行(推荐) 2只叠加 0取消 [回车=1] ')"
      case "${c2:-1}" in
        1) for f in $conflicts; do cp "$f" "$f.pm-bak"; sed -i -E 's/^((net\.core\.(default_qdisc|rmem_max|wmem_max|somaxconn|netdev_max_backlog)|net\.ipv4\.(tcp_congestion_control|tcp_rmem|tcp_wmem|tcp_fastopen|tcp_mtu_probing|tcp_notsent_lowat|tcp_slow_start_after_idle|ip_local_port_range|udp_rmem_min|udp_wmem_min|tcp_max_syn_backlog|tcp_tw_reuse)).*)/#pm-disabled \1/' "$f"; done ;;
        2) ;;
        *) return ;;
      esac
    fi
    cat > /etc/sysctl.d/99-proxy-menu-bbr.conf <<EOF
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.core.rmem_max=$buf
net.core.wmem_max=$buf
net.ipv4.tcp_rmem=4096 87380 $buf
net.ipv4.tcp_wmem=4096 65536 $buf
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_notsent_lowat=16384
net.ipv4.tcp_slow_start_after_idle=0
net.core.somaxconn=4096
net.ipv4.ip_local_port_range=16384 65535
net.ipv4.udp_rmem_min=8192
net.ipv4.udp_wmem_min=8192
net.core.netdev_max_backlog=5000
net.ipv4.tcp_max_syn_backlog=4096
net.ipv4.tcp_tw_reuse=1
EOF
    sysctl -p /etc/sysctl.d/99-proxy-menu-bbr.conf >/dev/null 2>&1
    if [[ "$(sysctl -n net.ipv4.tcp_congestion_control)" == "bbr" ]]; then
      ok "BBR 已开启，缓冲 $((buf/1048576))MB 档"
    else
      err "BBR 未生效，当前：$(sysctl -n net.ipv4.tcp_congestion_control)"
    fi
  fi
}
reinstall_proto() {
  local k; k="$(pick_installed)" || return 1
  [[ "$(ask "确认重装 ${PROTO_NAMES[$k]:-$k}？原端口保留、密钥重新生成、旧链接失效。输入1确认，回车取消 ")" =~ ^1$ ]] || return 0
  local port target; port="$(proto_get "$k" port)"; target="$(proto_get "$k" target)"
  cp "$PM_STATE" "$PM_HOME/state-before-reinstall.json"
  proto_del "$k"
  local rc=0
  PM_REINSTALL_PORT="$port" PM_REINSTALL_TARGET="$target"
  case "$k" in
    vless_vision) add_vless vision ;; vless_xhttp) add_vless xhttp ;;
    vmess) add_vmess ;; trojan) add_tls_proto trojan Trojan tcp ;;
    shadowsocks) add_shadowsocks ;; socks) add_auth_proto socks ;;
    http) add_auth_proto http ;; ssh) add_ssh ;;
    shadowtls) add_shadowtls ;; anytls) add_tls_proto anytls AnyTLS tcp ;;
    hysteria2) add_tls_proto hysteria2 Hysteria2 udp ;; tuic) add_tuic ;;
    snell) add_snell ;; masque) add_masque ;; naive) add_naive ;;
    sudoku) add_sudoku ;; wireguard) add_wireguard ;;
    *) rc=1 ;;
  esac || rc=$?
  PM_REINSTALL_PORT=""; PM_REINSTALL_TARGET=""
  if (( rc != 0 )) || ! proto_exists "$k"; then
    cp "$PM_HOME/state-before-reinstall.json" "$PM_STATE"; apply_all
    err "重装失败，已恢复原配置"; return 1
  fi
  ok "${PROTO_NAMES[$k]:-$k} 已重装（端口 $port 不变，新链接见菜单18）"
}
installed_menu() {
  local k; for k in $(installed_keys); do echo "  ${PROTO_NAMES[$k]:-$k} $(state_get ".protocols.$k.port")"; done
  echo "1查看链接 2改端口 3删除 4重装 5重新生效 0返回"; case "$(ask '选择：')" in 1) show_nodes ;; 2) change_port ;; 3) remove_proto ;; 4) reinstall_proto ;; 5) apply_all ;; esac
}
cert_menu() {
  echo "证书：$(state_get '.domain') 到期 $(cert_expiry)"
  echo "1) 换域名申请真证书  0) 返回"
  [[ "$(ask '选择：')" == "1" ]] || return
  local _d; _d="$(ask '新域名（回车取消，保留旧证）：')"; [[ -n "$_d" ]] || { info "已取消，旧证保留"; return; }; PM_DOMAIN="$_d"
  mkdir -p "$PM_HOME/.cert-bak"; chmod 700 "$PM_HOME/.cert-bak"; cp "$PM_CERT_DIR/fullchain.pem" "$PM_HOME/.cert-bak/fullchain.pem" 2>/dev/null; cp "$PM_CERT_DIR/privkey.pem" "$PM_HOME/.cert-bak/privkey.pem" 2>/dev/null; chmod 600 "$PM_HOME/.cert-bak/"* 2>/dev/null; rm -f "$PM_CERT_DIR/fullchain.pem" "$PM_CERT_DIR/privkey.pem"; if ensure_cert; then rm -rf "$PM_HOME/.cert-bak"; apply_all; else cp "$PM_HOME/.cert-bak/fullchain.pem" "$PM_CERT_DIR/fullchain.pem" 2>/dev/null; cp "$PM_HOME/.cert-bak/privkey.pem" "$PM_CERT_DIR/privkey.pem" 2>/dev/null; rm -rf "$PM_HOME/.cert-bak"; warn "新证失败，旧证已保留"; fi
}
fail2ban_setup() {
  if [[ "$(ask '安装 fail2ban 保护 SSH？[回车是/n否] ')" =~ ^([Yy]|)$ ]]; then
    apt-get update -qq && apt-get install -y -qq fail2ban >/dev/null 2>&1 \
      && systemctl enable --now fail2ban >/dev/null 2>&1 \
      && ok "fail2ban 已启用" || err "fail2ban 安装失败"
  fi
}
relay_setup() { # 端口转发中转：多台落地，换端口区分
  local file="$PM_HOME/relay.txt"
  touch "$file"
  echo "${c_cyn}当前中转（本地端口 → 落地）：${c_off}"
  if [[ -s "$file" ]]; then local i=0 lp li lport pr nm; while read -r lp li lport pr nm; do i=$((i+1)); printf '  %s%d)%s %s %s → %s:%s (%s)\n' "$c_yel" "$i" "$c_off" "${nm:-未命名}" "$lp" "$li" "$lport" "$pr"; done < "$file"; else echo "  （暂无）"; fi; echo
  local act; act="$(ask '1) 添加 2) 删除 3) 清空 [1] ')"; act="${act:-1}"
  if [[ "$act" == "3" ]]; then
    [[ "$(ask '确认清空全部中转？输入1确认，回车取消 ')" =~ ^1$ ]] || return
    : > "$file"
  elif [[ "$act" == "2" ]]; then
    local lp; lp="$(ask '删哪个本地端口？ ')"
    if [[ "$lp" =~ ^[0-9]+$ ]]; then lp=$((10#$lp)); grep -v "^$lp " "$file" > "$file.tmp" || true; mv "$file.tmp" "$file"
    else err "端口无效"; return; fi
  else
    local lp rip rp proto
    lp="$(ask '本地端口（回车随机）： ')"; [[ -z "$lp" ]] && lp=$((RANDOM%55535+10000))
    rip="$(ask '落地 IP（仅 IPv4）： ')"; rp="$(ask '落地端口： ')"
    proto="$(ask '协议：1)仅TCP 2)仅UDP 3)都要 [3] ')"; case "${proto:-3}" in 1|tcp) proto=tcp;; 2|udp) proto=udp;; 3|both) proto=both;; *) proto=invalid;; esac
    if ! [[ "$lp" =~ ^[0-9]+$ && "$rp" =~ ^[0-9]+$ ]]; then err "端口无效，未添加"; return; fi
    lp=$((10#$lp)); rp=$((10#$rp))
    if (( lp<1 || lp>65535 || rp<1 || rp>65535 )); then err "端口无效，未添加"; return; fi
    if ! [[ "$rip" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || (( 10#${BASH_REMATCH[1]}>255 || 10#${BASH_REMATCH[2]}>255 || 10#${BASH_REMATCH[3]}>255 || 10#${BASH_REMATCH[4]}>255 )); then
      err "落地 IP 无效，未添加"; return
    fi
    if [[ "$proto" != "tcp" && "$proto" != "udp" && "$proto" != "both" ]]; then err "协议无效（tcp/udp/both），未添加"; return; fi
    if grep -q "^$lp " "$file"; then err "本地端口 $lp 已有中转，未添加"; return; fi
    if port_in_use both "$lp"; then err "本地端口 $lp 已被协议/系统占用，未添加"; return; fi
    local rname; rname="$(ask '中转名称（备注，可空）： ')"
    echo "$lp $rip $rp $proto ${rname:-未命名}" >> "$file"
  fi
  if [[ ! -s "$file" ]]; then
    nft delete table inet proxy_menu_relay 2>/dev/null || true
    systemctl disable proxy-menu-relay >/dev/null 2>&1 || true
    rm -f /etc/sysctl.d/99-proxy-menu-forward.conf "$PM_HOME/relay.nft"
    ok "中转已清空"; return
  fi
  # 生成 nft 转发规则并持久化
  {
    echo "table inet proxy_menu_relay {"
    echo "  chain prerouting { type nat hook prerouting priority dstnat; policy accept;"
    while read -r lp rip rp proto rname; do
      [[ -z "$lp" ]] && continue
      [[ "$proto" == "tcp" || "$proto" == "both" ]] && echo "    tcp dport $lp dnat ip to $rip:$rp"
      [[ "$proto" == "udp" || "$proto" == "both" ]] && echo "    udp dport $lp dnat ip to $rip:$rp"
    done < "$file"
    echo "  }"
    echo "  chain postrouting { type nat hook postrouting priority srcnat; policy accept;"
    echo "    masquerade"
    echo "  }"
    echo "}"
  } > "$PM_HOME/relay.nft.tmp"
  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-proxy-menu-forward.conf
  if ! nft -c -f "$PM_HOME/relay.nft.tmp" 2>/dev/null; then err "nft 规则校验失败，未改动现有中转，请删掉刚加那行重试"; rm -f "$PM_HOME/relay.nft.tmp"; return; fi
  mv "$PM_HOME/relay.nft.tmp" "$PM_HOME/relay.nft"
  nft delete table inet proxy_menu_relay 2>/dev/null || true
  if nft -f "$PM_HOME/relay.nft"; then ok "中转已生效"; else err "nft 加载失败"; return; fi
  cat > "$PM_SYSTEMD_DIR/proxy-menu-relay.service" <<EOF2
[Unit]
Description=proxy-menu relay
After=network.target
[Service]
Type=oneshot
ExecStart=/usr/sbin/nft -f $PM_HOME/relay.nft
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF2
  systemctl daemon-reload; systemctl enable proxy-menu-relay >/dev/null 2>&1 || true
  echo "提醒：云安全组放行本地端口；客户端链接改 IP 为本机、端口为本地端口即可"
}

install_shortcut() {
  if [[ "$0" != "/usr/local/bin/proxy-menu" && -f "$0" ]]; then
    local _old; _old="$(grep -oE 'SCRIPT_VERSION="[0-9.]+"' /usr/local/bin/proxy-menu 2>/dev/null | cut -d'"' -f2)"
    if [[ -n "$_old" ]] && [[ "$(printf '%s\n%s\n' "$_old" "$SCRIPT_VERSION" | sort -V | tail -1)" == "$_old" && "$_old" != "$SCRIPT_VERSION" ]]; then :; elif ! cmp -s "$0" /usr/local/bin/proxy-menu; then cp "$0" /usr/local/bin/proxy-menu 2>/dev/null && chmod +x /usr/local/bin/proxy-menu && \
      if [[ ! -e /usr/local/bin/pm || "$(readlink /usr/local/bin/pm 2>/dev/null)" == "/usr/local/bin/proxy-menu" ]]; then ln -sf /usr/local/bin/proxy-menu /usr/local/bin/pm 2>/dev/null; info "已装快捷命令：以后敲 pm 回菜单"; else warn "已有同名 pm 命令，未覆盖；回菜单敲 proxy-menu"; fi; fi
  fi
}
menu() {
  if [[ -t 0 && -z "${PM_INSTALL:-}" && -n "$(installed_keys)" ]]; then
    local _k _port _net _flags _down=""
    for _k in $(installed_keys); do
      _port="$(proto_get "$_k" port)"; _net="$(proto_get "$_k" net)"
      _flags="t"; [[ "$_net" == "udp" ]] && _flags="u"; [[ "$_net" == "both" ]] && _flags="tu"
      ss -ln"$_flags" 2>/dev/null | grep -qE "[:.]${_port} " || _down="$_down ${PROTO_NAMES[$_k]:-$_k}"
    done
    if [[ -n "$_down" ]]; then
      warn "有协议没在监听：$_down（上次安装可能被打断）"
      [[ "$(ask '现在重新生效？[回车是/n否] ')" =~ ^[Nn]$ ]] || apply_all
    fi
  fi
  local _vf="$PM_HOME/.latest_version" _now; _now=$(date +%s)
  if [[ ! -f "$_vf" ]] || (( _now - $(stat -c %Y "$_vf" 2>/dev/null || echo 0) > 3600 )); then
    ( curl -fsSL --max-time 5 https://raw.githubusercontent.com/Bao-ccc/proxy-menu/main/proxy-menu.sh 2>/dev/null | grep -oE 'SCRIPT_VERSION="[0-9.]+"' | head -1 | cut -d'"' -f2 >"$_vf.tmp" && mv "$_vf.tmp" "$_vf" ) >/dev/null 2>&1 &
  fi
  local _lv; _lv="$(cat "$_vf" 2>/dev/null)"
  if [[ -n "$_lv" && "$_lv" != "$SCRIPT_VERSION" && "$(printf '%s\n%s\n' "$SCRIPT_VERSION" "$_lv" | sort -V | tail -1)" == "$_lv" ]]; then echo "有新版脚本 v$_lv（当前 v$SCRIPT_VERSION），菜单31更新"; fi
  install_shortcut; if [[ -f /usr/local/bin/proxy-menu ]] && { [[ ! -e /usr/local/bin/pm ]] || [[ "$(readlink /usr/local/bin/pm 2>/dev/null)" == "/usr/local/bin/proxy-menu" ]]; }; then ln -sf /usr/local/bin/proxy-menu /usr/local/bin/pm 2>/dev/null; fi
  if [[ -z "$(installed_keys)" && -t 0 && -z "${PM_INSTALL:-}" && -z "${PM_WIZARD:-}" && ! -f "$PM_HOME/.wizard_done" ]]; then touch "$PM_HOME/.wizard_done" 2>/dev/null;
    echo "${c_cyn}第一次使用，选一种开始方式：${c_off}"
    echo "  ${c_yel}1)${c_off} 推荐三件套（VLESS + Hysteria2 + AnyTLS，新手选这个）"
    echo "  ${c_yel}2)${c_off} 自己挑协议  ${c_yel}3)${c_off} 从备份恢复  ${c_yel}0)${c_off} 进完整菜单"
    local _mn; _mn="$(ask '给这台机器起个名字（商家名等，回车用主机名）：')"
    [[ -n "$_mn" ]] && state_set_str '.machine_name' "$_mn"
    local w; w="$(ask '选择 [1] ')"; w="${w:-1}"
    case "$w" in
      1) echo '有域名吗？填已解析到本机的域名自动申请证书；没有直接回车，先自签能用。'; PM_DOMAIN="$(ask '域名（回车跳过）：')"; export PM_DOMAIN; PM_WIZARD=1; printf 'rec\n\n' | menu ;;
      3) restore_backup ;;
    esac
  fi
  while true; do
    echo
    show_header
    echo
    local cols; cols="$(tput cols 2>/dev/null || echo 60)"
    if [[ "$cols" -ge 65 ]]; then
      cat <<MENU
${c_cyn}┌──────────────────────────────────────────────────────────────┐${c_off}
${c_cyn}│${c_off}        🚀 PROXY-MENU · 节点及协议管理面板         ${c_cyn}│${c_off}
${c_cyn}└──────────────────────────────────────────────────────────────┘${c_off}

${c_grn}┌─[ 📦 添加协议 / Protocols ]──────────────────────────────────┐${c_off}
${c_grn}│${c_off} ${c_yel}[01]${c_off} $(proto_exists vless_vision && printf '%s' "$c_org")VLESS-Vision${c_off}   ${c_yel}[02]${c_off} $(proto_exists vless_xhttp && printf '%s' "$c_org")VLESS-XHTTP${c_off}    ${c_yel}[03]${c_off} $(proto_exists vmess && printf '%s' "$c_org")VMess${c_off}           ${c_grn}│${c_off}
${c_grn}│${c_off} ${c_yel}[04]${c_off} $(proto_exists trojan && printf '%s' "$c_org")Trojan${c_off}         ${c_yel}[05]${c_off} $(proto_exists shadowsocks && printf '%s' "$c_org")Shadowsocks${c_off}    ${c_yel}[06]${c_off} $(proto_exists socks && printf '%s' "$c_org")SOCKS${c_off}           ${c_grn}│${c_off}
${c_grn}│${c_off} ${c_yel}[07]${c_off} $(proto_exists http && printf '%s' "$c_org")HTTP${c_off}           ${c_yel}[08]${c_off} $(proto_exists ssh && printf '%s' "$c_org")SSH${c_off}            ${c_yel}[09]${c_off} $(proto_exists shadowtls && printf '%s' "$c_org")ShadowTLS${c_off}       ${c_grn}│${c_off}
${c_grn}│${c_off} ${c_yel}[10]${c_off} $(proto_exists anytls && printf '%s' "$c_org")AnyTLS${c_off}         ${c_yel}[11]${c_off} $(proto_exists hysteria2 && printf '%s' "$c_org")Hysteria2${c_off}      ${c_yel}[12]${c_off} $(proto_exists tuic && printf '%s' "$c_org")TUIC${c_off}            ${c_grn}│${c_off}
${c_grn}│${c_off} ${c_yel}[13]${c_off} $(proto_exists snell && printf '%s' "$c_org")Snell${c_off}          ${c_yel}[14]${c_off} $(proto_exists masque && printf '%s' "$c_org")MASQUE${c_off}         ${c_yel}[15]${c_off} $(proto_exists naive && printf '%s' "$c_org")Naive${c_off}           ${c_grn}│${c_off}
${c_grn}│${c_off} ${c_yel}[16]${c_off} $(proto_exists sudoku && printf '%s' "$c_org")Sudoku v2${c_off}      ${c_yel}[17]${c_off} $(proto_exists wireguard && printf '%s' "$c_org")WireGuard${c_off}                           ${c_grn}│${c_off}
${c_grn}└──────────────────────────────────────────────────────────────┘${c_off}

${c_cyn}┌─[ ⚙️ 管理选项 / Management ]─────────────────────────────────┐${c_off}
${c_cyn}│${c_off} ${c_yel}[18]${c_off} 查看节点       ${c_yel}[19]${c_off} mihomo 片段    ${c_yel}[20]${c_off} 删除协议        ${c_cyn}│${c_off}
${c_cyn}│${c_off} ${c_yel}[21]${c_off} 改端口         ${c_yel}[22]${c_off} 换伪装目标     ${c_yel}[23]${c_off} 更新核心        ${c_cyn}│${c_off}
${c_cyn}│${c_off} ${c_yel}[24]${c_off} 备份配置       ${c_red}[25] 卸载!${c_off}          ${c_yel}[26]${c_off} 订阅地址        ${c_cyn}│${c_off}
${c_cyn}│${c_off} ${c_yel}[27]${c_off} 状态检查       ${c_yel}[28]${c_off} BBR 调优       ${c_yel}[29]${c_off} fail2ban        ${c_cyn}│${c_off}
${c_cyn}│${c_off} ${c_yel}[30]${c_off} 中转转发       ${c_yel}[31]${c_off} 更新脚本       ${c_yel}[32]${c_off} 看日志          ${c_cyn}│${c_off}
${c_cyn}│${c_off} ${c_yel}[33]${c_off} 重启服务       ${c_yel}[34]${c_off} 证书管理       ${c_yel}[35]${c_off} 已装协议        ${c_cyn}│${c_off}
${c_cyn}└──────────────────────────────────────────────────────────────┘${c_off}

${c_yel}┌─[ 💡 操作说明 / Instructions ]───────────────────────────────┐${c_off}
${c_yel}│${c_off} ${c_yel}[0]${c_off} 退出 · 多选编号空格隔开 · all=全装 · rec=推荐★          ${c_yel}│${c_off}
${c_yel}└──────────────────────────────────────────────────────────────┘${c_off}
MENU
    else
      cat <<MENU
${c_grn}-- 添加协议 --${c_off}
  1) VLESS-Vision   2) VLESS-XHTTP
  3) VMess          4) Trojan
  5) Shadowsocks    6) SOCKS
  7) HTTP           8) SSH
  9) ShadowTLS      10) AnyTLS
  11) Hysteria2     12) TUIC
  13) Snell         14) MASQUE
  15) Naive         16) Sudoku v2
  17) WireGuard     

${c_yel}-- 管理 --${c_off}
  18) 查看节点          19) mihomo 片段
  20) 删除协议          21) 改端口
  22) 换伪装目标        23) 更新核心
  24) 备份配置          25) 卸载
  26) 订阅地址          27) 状态检查
  28) BBR 调优          29) fail2ban
  30) 中转转发          31) 更新脚本
  32) 看日志            33) 重启服务
  34) 证书管理          35) 已装协议

  0) 退出   多选：编号空格隔开，如 1 11 16；all=一键全装 · rec=推荐★
MENU
    fi
    local choice; read -r -p '选择 [ 0 - 35 / all ]: ' choice || { [[ -n "${PM_INSTALL:-}" ]] && exit 1; [[ -n "${PM_WIZARD:-}" ]] && return 0; exit 0; }
    choice="${choice//,/ }"
    if [[ "${choice,,}" == "rec" || "$choice" == "推荐" ]]; then choice="1 11 10"; fi
    if [[ "${choice,,}" == "all" || "${choice,,}" == "a" || "$choice" == "全部" ]]; then
      local mem; mem="$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)"
      if (( mem < 900 )); then
        warn "内存 ${mem}MB，全装 17 个建议 900MB 起，可能 OOM"
        [[ "$(ask '仍要全装？[回车否/1是] ')" =~ ^1$ ]] || continue
      fi
      choice="1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17"
    fi
    local -a picks; read -ra picks <<<"$choice"
    if (( ${#picks[@]} > 1 )); then
      local valid=1 seen=" " dedup=""
      for one in "${picks[@]}"; do
        if ! [[ "$one" =~ ^[0-9]+$ ]]; then valid=0; break; fi
        one=$((10#$one))
        if (( one < 1 || one > 17 )); then valid=0; break; fi
        [[ "$seen" == *" $one "* ]] || { dedup="$dedup $one"; seen="$seen$one "; }
      done
      if (( ! valid )); then warn "多选只能选 1-17 的协议，管理项请单独选"; continue; fi
      choice="$dedup"; PM_BATCH=1; PM_DEFER=1
      [[ "$(ask '全部随机端口+自动目标？（随机端口需在云安全组逐个放行）[回车是/n否] ')" =~ ^[Nn]$ ]] || PM_AUTO=1
      if [[ -n "${PM_AUTO:-}" ]] && ! cert_ready; then
        case " $choice " in *" 3 "*|*" 4 "*|*" 10 "*|*" 11 "*|*" 12 "*|*" 14 "*|*" 15 "*)
          info "批量含需证书协议，先把证书定下来，后面全自动"
          ensure_cert || warn "证书未就绪，需证书的协议可能装不上" ;;
        esac
      fi
    fi
    local one _snap="" _rc=0
    [[ -n "${PM_BATCH:-}" ]] && { _snap="$(mktemp)"; cp "$PM_STATE" "$_snap"; }
    for one in $choice; do
    [[ "$one" =~ ^[0-9]+$ ]] && one=$((10#$one))
    [[ "$one" =~ ^[0-9]+$ ]] && (( one>=1 && one<=17 )) && cp "$PM_STATE" "$PM_HOME/state-before-add.json"
    case "$one" in
      1) add_vless vision ;; 2) add_vless xhttp ;;
      3) add_vmess ;; 4) add_tls_proto trojan Trojan tcp ;;
      5) add_shadowsocks ;; 6) add_auth_proto socks ;;
      7) add_auth_proto http ;; 8) add_ssh ;;
      9) add_shadowtls ;; 10) add_tls_proto anytls AnyTLS tcp ;;
      11) add_tls_proto hysteria2 Hysteria2 udp ;; 12) add_tuic ;;
      13) add_snell ;; 14) add_masque ;;
      15) add_naive ;; 16) add_sudoku ;; 17) add_wireguard ;;
      18) show_nodes_pick; pause_menu ;; 19) show_mihomo; pause_menu ;;
      20) remove_proto ;; 21) change_port ;; 22) change_target ;;
      23) update_cores ;; 24) backup_menu ;; 25) uninstall_all; [[ -d "$PM_HOME" ]] || { echo '下次敲 pm 回来'; exit 0; } ;;
      26) setup_subscription; pause_menu ;; 27) show_status; pause_menu ;;
      28) system_tuning; pause_menu ;; 29) fail2ban_setup; pause_menu ;; 30) relay_setup; pause_menu ;; 31) self_update ;; 32) show_logs; pause_menu ;; 35) installed_menu; pause_menu ;; 34) cert_menu; pause_menu ;; 33) apply_all; systemctl restart proxy-menu-sub 2>/dev/null || true; systemctl restart proxy-menu-relay 2>/dev/null || true; systemctl restart proxy-menu-hop 2>/dev/null || true; ok '服务已重启'; pause_menu ;;
      0) if [[ -n "${PM_INSTALL:-}" ]]; then
           local _k=(x vless_vision vless_xhttp vmess trojan shadowsocks socks http ssh shadowtls anytls hysteria2 tuic snell masque naive sudoku wireguard) _ok=1
           for _n in $PM_INSTALL; do case "${_n,,}" in all|rec) ;; *) proto_exists "${_k[$_n]}" || _ok=0;; esac; done
           [[ $_ok == 1 ]] && exit 0 || exit 1
         fi; echo '下次敲 pm 回来'; exit 0 ;;
      *) warn "选择无效：$one" ;;
    esac
    _rc=$?
    if [[ "$one" =~ ^[0-9]+$ ]] && (( one>=1 && one<=17 && _rc!=0 )) && [[ -f "$PM_HOME/state-before-add.json" ]]; then
      cp "$PM_HOME/state-before-add.json" "$PM_STATE"
      [[ -z "${PM_DEFER:-}" ]] && apply_all
      warn "编号 $one 安装失败，已回滚到安装前状态"
    fi
    done
    if [[ -n "${PM_BATCH:-}" ]]; then
      PM_BATCH=""; PM_DEFER=""; PM_AUTO=""
      if ! apply_all; then
        warn "统一生效失败，回滚到批量安装前状态"
        [[ -n "$_snap" && -f "$_snap" ]] && { cp "$_snap" "$PM_STATE"; apply_all; }
        [[ -n "${PM_INSTALL:-}" ]] && exit 1
      fi
      [[ -n "$_snap" ]] && rm -f "$_snap"
      local keys=(x vless_vision vless_xhttp vmess trojan shadowsocks socks http ssh shadowtls anytls hysteria2 tuic snell masque naive sudoku wireguard)
      local missing=""
      for one in $choice; do proto_exists "${keys[$one]}" || missing="$missing $one"; done
      echo
      if [[ -n "$missing" ]]; then warn "批量安装部分完成，没装上编号：$missing（Naive 需真域名证书等原因见上面）"
      else ok "批量安装完成"; fi
      show_nodes
      self_check; echo "下一步：18 看节点链接 · 26 开订阅地址"; print_ports_list
      if [[ -n "${PM_INSTALL:-}" ]]; then [[ -z "$missing" ]] && exit 0 || exit 1; fi
      pause_menu
    fi
  done
}

init_env() {
  check_system || exit 1
  install_deps || { err "依赖安装失败"; exit 1; }
  resolve_versions
  state_init
  refresh_public_ips
}

main() {
  case "${1:-menu}" in
    menu) init_env
      if [[ -n "${PM_INSTALL:-}" ]]; then
        for n in $PM_INSTALL; do case "${n,,}" in all|rec) ;; [1-9]|1[0-7]) ;; *) echo "PM_INSTALL invalid: $n" >&2; exit 2;; esac; done
        printf '%s








0
' "$PM_INSTALL" | menu
      else menu; fi ;;
    nodes) state_init; show_nodes ;;
    apply) init_env; apply_all ;;
    mihomo) state_init; show_mihomo ;;
    status) state_init; show_status ;;
    update) init_env; update_cores ;;
    backup) state_init; backup_all ;;
    sub) init_env; setup_subscription ;;
    uninstall) init_env; uninstall_all ;;
    selftest) selftest ;;
    version) resolve_versions; echo "proxy-menu v$SCRIPT_VERSION (Xray v$XRAY_VERSION / sing-box v$SINGBOX_VERSION)" ;;
    *) echo "用法：$0 [menu|nodes|mihomo|status|apply|update|backup|sub|uninstall|selftest|version]" ;;
  esac
}
main "$@"
