#!/usr/bin/env bash
# sing-box SS2022 + TCP Fast Open 入站 / SS + WARP 分流出口管理（Alpine / OpenRC，兼容 systemd）

CONFIG="/etc/sing-box/config.json"
BACKUP="/etc/sing-box/config.json.bak"
WARP_ACCOUNT="/etc/sing-box/warp.json"
SB_BIN="/usr/local/bin/sing-box"
SELF_BIN="/usr/local/bin/sbss"
SCRIPT_URL="https://raw.githubusercontent.com/jzhaox/Rules/refs/heads/main/sbss.sh"
SB_DATA="/var/lib/sing-box"
SYSCTL_FILE="/etc/sysctl.d/99-ss-tfo.conf"
CWND_FILE="/etc/local.d/initcwnd.start"
CWND_SCRIPT="/usr/local/bin/sbss-initcwnd.sh"
CWND_UNIT="/etc/systemd/system/sbss-initcwnd.service"
IN_TAG="ss-in"
HY2_TAG="hy2-in"
HY2_CERT="/etc/sing-box/hy2.crt"
HY2_KEY="/etc/sing-box/hy2.key"
IN_METHOD="2022-blake3-aes-128-gcm"
WARP_TAG="warp"
WARP_PEER="162.159.192.1"
WARP_PORT=2408
GEOSITE_BASE="https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set"

# 兼容 curl | bash 和 bash <(curl ...)
if [ ! -t 0 ] && [ -r /dev/tty ]; then
  exec </dev/tty
fi

[ "$(id -u)" = "0" ] || { echo "请用 root 运行"; exit 1; }

# ================================================================ 工具函数

ensure_deps() {
  local need="" c
  for c in jq curl tar; do
    command -v "$c" >/dev/null 2>&1 || need="$need $c"
  done
  # busybox 的 ip 不支持 initcwnd，需要 iproute2
  ip route help 2>&1 | grep -q initcwnd || need="$need iproute2"
  [ -z "$need" ] && return 0
  echo "正在安装依赖:$need"
  if command -v apk >/dev/null 2>&1; then
    apk add --no-cache $need >/dev/null
  elif command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y -qq $need >/dev/null
  else
    echo "错误: 请手动安装:$need"
    exit 1
  fi
}

install_shortcut() {
  local src="${BASH_SOURCE[0]:-}" tmp
  mkdir -p "$(dirname "$SELF_BIN")"
  if [ -f "$src" ]; then
    [ "$src" -ef "$SELF_BIN" ] && return 0
    cmp -s "$src" "$SELF_BIN" 2>/dev/null && return 0
    install -m 755 "$src" "$SELF_BIN"
    echo "已安装快捷命令: sbss（以后直接输入 sbss 进入菜单）"
  elif [ -n "$SCRIPT_URL" ]; then
    tmp="$(mktemp)"
    if curl -fsSL "$SCRIPT_URL" -o "$tmp" && head -n1 "$tmp" | grep -q '^#!'; then
      if ! cmp -s "$tmp" "$SELF_BIN" 2>/dev/null; then
        install -m 755 "$tmp" "$SELF_BIN"
        echo "已安装快捷命令: sbss（以后直接输入 sbss 进入菜单）"
      fi
    fi
    rm -f "$tmp"
  fi
}

require_config() {
  if [ ! -f "$CONFIG" ]; then
    echo "错误: 找不到 $CONFIG，请先执行选项 1 安装。"
    return 1
  fi
}

sb_path() {
  local p
  p="$(command -v sing-box 2>/dev/null || true)"
  [ -z "$p" ] && [ -x "$SB_BIN" ] && p="$SB_BIN"
  printf '%s' "$p"
}

# sing-box 存在且能正常运行
sb_ok() {
  local p
  p="$(sb_path)"
  [ -n "$p" ] && "$p" version >/dev/null 2>&1
}

# Alpine 等 musl 系统需要 -musl 版本（默认版本依赖 glibc 动态加载器）
is_musl() {
  ls /lib/ld-musl-* >/dev/null 2>&1 || ldd --version 2>&1 | grep -qi musl
}

trim() {
  local s="${1//$'\r'/}"
  s="${s//　/ }"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

normalize_list() {
  local s="${1//$'\r'/}"
  s="${s//，/,}"
  s="${s//　/,}"
  s="${s//$'\t'/,}"
  s="${s// /,}"
  printf '%s' "$s"
}

urldecode() { printf '%b' "${1//%/\\x}"; }
urlencode() { jq -rn --arg s "$1" '$s | @uri'; }

# 兼容 base64url、缺 padding
b64d() {
  local s="$1"
  s="${s//-/+}"
  s="${s//_//}"
  while [ $((${#s} % 4)) -ne 0 ]; do s="${s}="; done
  printf '%s' "$s" | base64 -d 2>/dev/null
}

b64e() { printf '%s' "$1" | base64 | tr -d '\n'; }

public_ip() {
  curl -s4 --max-time 5 https://api.ipify.org 2>/dev/null ||
    curl -s4 --max-time 5 https://ip.sb 2>/dev/null
}

restart_service() {
  echo "正在重启 sing-box..."
  if command -v rc-service >/dev/null 2>&1; then
    rc-service sing-box restart >/dev/null 2>&1
    sleep 1
    rc-service sing-box status 2>/dev/null | grep -q started &&
      echo "sing-box 运行中。" || echo "警告: sing-box 未正常运行，请检查 $CONFIG"
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl restart sing-box
    sleep 1
    echo "sing-box: $(systemctl is-active sing-box)"
  else
    echo "警告: 未检测到服务管理器，请手动重启 sing-box"
  fi
}

# 校验配置并重启 sing-box
apply_and_restart() {
  local tmp_file="$1" sb
  sb="$(sb_path)"
  if [ -n "$sb" ]; then
    if ! "$sb" check -c "$tmp_file" >/dev/null 2>&1; then
      echo "错误: sing-box 配置校验失败，已取消修改："
      "$sb" check -c "$tmp_file"
      rm -f "$tmp_file"
      return 1
    fi
  fi
  mkdir -p "$(dirname "$CONFIG")"
  [ -f "$CONFIG" ] && cp "$CONFIG" "$BACKUP"
  mv "$tmp_file" "$CONFIG"
  chmod 600 "$CONFIG"
  restart_service
}

# 清理没有任何规则引用的 rule_set
JQ_PRUNE='([(.route.rules // [])[] | (.rule_set // [])[]] | unique) as $used |
  .route.rule_set = [(.route.rule_set // [])[] | select(.tag as $t | $used | index($t))]'

get_ss_tag() {
  jq -r '(.outbounds // []) | map(select(.type == "shadowsocks")) | .[0].tag // empty' "$CONFIG"
}

has_warp() {
  jq -e --arg t "$WARP_TAG" '(.endpoints // []) | any(.tag == $t)' "$CONFIG" >/dev/null 2>&1
}

# 选择分流目标出口，结果写入全局变量 TARGET
pick_target() {
  local ss_tag opts=() i choice
  TARGET=""
  ss_tag="$(get_ss_tag)"
  [ -n "$ss_tag" ] && opts+=("$ss_tag")
  has_warp && opts+=("$WARP_TAG")
  if [ "${#opts[@]}" -eq 0 ]; then
    echo "错误: 还没有任何分流出口，请先执行选项 4（SS）或 5（WARP）。"
    return 1
  fi
  if [ "${#opts[@]}" -eq 1 ]; then
    TARGET="${opts[0]}"
    echo "目标出口: ${TARGET}"
    return 0
  fi
  echo "选择目标出口:"
  for i in "${!opts[@]}"; do
    echo "  $((i + 1)). ${opts[$i]}"
  done
  read -rp "请选择 [1-${#opts[@]}]: " choice
  if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#opts[@]}" ]; then
    TARGET="${opts[$((choice - 1))]}"
    echo "目标出口: ${TARGET}"
  else
    echo "无效选项"
    return 1
  fi
}

# ================================================================ 安装

get_arch() {
  case "$(uname -m)" in
    x86_64 | amd64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    armv7l) echo armv7 ;;
    *) return 1 ;;
  esac
}

install_singbox_bin() {
  local arch ver tmp
  arch="$(get_arch)" || { echo "错误: 不支持的架构 $(uname -m)"; return 1; }
  is_musl && arch="${arch}-musl"
  ver="$(curl -fsSLo /dev/null -w '%{url_effective}' https://github.com/SagerNet/sing-box/releases/latest | sed 's#.*/v##')"
  [ -n "$ver" ] || { echo "错误: 获取 sing-box 版本失败"; return 1; }
  echo "正在下载 sing-box v${ver} (${arch})..."
  tmp="$(mktemp -d)"
  if ! curl -fsSL "https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz" | tar -xz -C "$tmp"; then
    rm -rf "$tmp"
    echo "错误: 下载或解压失败"
    return 1
  fi
  install -m 755 "$tmp"/sing-box-*/sing-box "$SB_BIN"
  rm -rf "$tmp"
  if ! "$SB_BIN" version >/dev/null 2>&1; then
    echo "错误: sing-box 无法运行："
    "$SB_BIN" version
    return 1
  fi
  echo "已安装: $("$SB_BIN" version | head -n1)"
}

write_service() {
  mkdir -p "$SB_DATA"
  if command -v openrc-run >/dev/null 2>&1 || [ -x /sbin/openrc-run ]; then
    cat >/etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
name="sing-box"
command="$SB_BIN"
command_args="run -c $CONFIG -D $SB_DATA"
supervisor="supervise-daemon"
respawn_delay=2
respawn_max=0
rc_ulimit="-n 1048576"

depend() {
  need net
  after firewall
}
EOF
    chmod +x /etc/init.d/sing-box
    rc-update add sing-box default >/dev/null 2>&1
  elif command -v systemctl >/dev/null 2>&1; then
    cat >/etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box
After=network-online.target
[Service]
ExecStart=$SB_BIN run -c $CONFIG -D $SB_DATA
Restart=on-failure
RestartSec=2
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable sing-box >/dev/null 2>&1
  fi
}

# 内核：TFO 服务端+客户端、BBR、空闲不重置拥塞窗口、低发送缓冲水位、initcwnd 32（全部开机持久）
tune_kernel() {
  echo "正在优化内核参数..."
  mkdir -p /etc/sysctl.d
  cat >"$SYSCTL_FILE" <<'EOF'
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_fastopen_blackhole_timeout_sec=0
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_notsent_lowat=16384
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
  if modprobe tcp_bbr 2>/dev/null && [ -f /etc/modules ]; then
    grep -qx tcp_bbr /etc/modules || echo tcp_bbr >>/etc/modules
  fi
  local line
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    sysctl -w "$line" >/dev/null 2>&1 || echo "  [跳过] $line（内核不支持）"
  done <"$SYSCTL_FILE"
  command -v rc-update >/dev/null 2>&1 && rc-update add sysctl boot >/dev/null 2>&1

  # initcwnd 32：Alpine 用 local.d，Debian 用 systemd oneshot，开机自动生效
  cat >"$CWND_SCRIPT" <<'EOF'
#!/bin/sh
R=$(ip route show default | head -n1 | sed 's/ initcwnd [0-9]*//;s/ initrwnd [0-9]*//')
[ -n "$R" ] && ip route change $R initcwnd 32 initrwnd 32
exit 0
EOF
  chmod +x "$CWND_SCRIPT"
  if command -v rc-update >/dev/null 2>&1; then
    mkdir -p /etc/local.d
    printf '#!/bin/sh\n%s\n' "$CWND_SCRIPT" >"$CWND_FILE"
    chmod +x "$CWND_FILE"
    rc-update add local default >/dev/null 2>&1
  elif command -v systemctl >/dev/null 2>&1; then
    cat >"$CWND_UNIT" <<EOF
[Unit]
Description=sbss initcwnd
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$CWND_SCRIPT
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable sbss-initcwnd >/dev/null 2>&1
  fi
  "$CWND_SCRIPT" 2>/dev/null
  ip route show default | head -n1 | grep -q 'initcwnd 32' || echo "  [跳过] initcwnd 设置失败"
}

# 1. 安装 / 重装 SS2022-TFO 入站（保留 SS / WARP 出口和分流规则）
install_ss_inbound() {
  if sb_ok; then
    echo "已检测到 sing-box: $("$(sb_path)" version | head -n1)"
  else
    install_singbox_bin || return 1
  fi

  local old_ok=0 def_port="" def_pw="" port pw
  [ -f "$CONFIG" ] && jq empty "$CONFIG" >/dev/null 2>&1 && old_ok=1

  if [ "$old_ok" = 1 ]; then
    def_port="$(jq -r --arg m "$IN_METHOD" '[(.inbounds // [])[] | select(.type=="shadowsocks" and .method==$m)][0].listen_port // empty' "$CONFIG")"
    def_pw="$(jq -r --arg m "$IN_METHOD" '[(.inbounds // [])[] | select(.type=="shadowsocks" and .method==$m)][0].password // empty' "$CONFIG")"
  fi
  [ -z "$def_port" ] && def_port="$(((RANDOM % 20000) + 20000))"
  [ -z "$def_pw" ] && def_pw="$(head -c 16 /dev/urandom | base64)"

  read -rp "入站端口 [回车默认 ${def_port}]: " port
  port="$(trim "$port")"
  [ -z "$port" ] && port="$def_port"
  if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    echo "错误: 端口无效"
    return 1
  fi
  pw="$def_pw"

  local base tmp_file
  base="$(jq -n \
    --arg tag "$IN_TAG" --argjson port "$port" --arg method "$IN_METHOD" --arg pw "$pw" --arg data "$SB_DATA" '
    {
      log: { level: "warn", timestamp: true },
      dns: {
        servers: [ { type: "local", tag: "local" } ],
        strategy: "ipv4_only"
      },
      inbounds: [ {
        type: "shadowsocks",
        tag: $tag,
        listen: "0.0.0.0",
        listen_port: $port,
        tcp_fast_open: true,
        method: $method,
        password: $pw
      } ],
      outbounds: [ { type: "direct", tag: "direct" } ],
      route: {
        default_domain_resolver: "local",
        rules: [ { port: [80, 443], action: "sniff" } ],
        rule_set: [],
        final: "direct"
      },
      experimental: { cache_file: { enabled: true, path: ($data + "/cache.db") } }
    }')"

  tmp_file="$(mktemp)"
  if [ "$old_ok" = 1 ]; then
    # 保留旧配置里的 SS 出口、WARP endpoint、指向它们的规则及引用的规则集
    jq -n --argjson base "$base" --arg warp "$WARP_TAG" --slurpfile old "$CONFIG" '
      $old[0] as $o |
      [($o.outbounds // [])[] | select(.type == "shadowsocks")] as $ss |
      [($o.endpoints // [])[] | select(.tag == $warp)] as $eps |
      (($ss | map(.tag)) + ($eps | map(.tag))) as $keep |
      $base
      | .inbounds += [($o.inbounds // [])[] | select(.type == "hysteria2")]
      | .outbounds += $ss
      | (if ($eps | length) > 0 then .endpoints = $eps else . end)
      | .route.rules += [($o.route.rules // [])[] | select(.outbound != null and (.outbound as $t | $keep | index($t)))]
      | .route.rule_set = ($o.route.rule_set // [])
    ' >"$tmp_file" || { rm -f "$tmp_file"; echo "jq 处理失败"; return 1; }
    jq "$JQ_PRUNE" "$tmp_file" >"$tmp_file.2" && mv "$tmp_file.2" "$tmp_file"
  else
    printf '%s\n' "$base" >"$tmp_file"
  fi

  tune_kernel
  write_service
  apply_and_restart "$tmp_file" || return 1
  echo ""
  show_node
}

has_hy2() {
  jq -e --arg t "$HY2_TAG" '(.inbounds // []) | any(.tag == $t)' "$CONFIG" >/dev/null 2>&1
}

# 2. Hysteria2 入站：开启 / 关闭（同一个 sing-box 进程，不额外占内存）
hy2_menu() {
  require_config || return 1
  local choice port def_port ss_port pw tmp_file
  if has_hy2; then
    echo "Hysteria2 入站已开启。"
    echo "  1. 关闭 Hysteria2 入站"
    echo "  0. 返回"
    read -rp "请选择: " choice
    [ "$choice" = "1" ] || return
    tmp_file="$(mktemp)"
    jq --arg t "$HY2_TAG" '.inbounds = [(.inbounds // [])[] | select(.tag != $t)]' "$CONFIG" >"$tmp_file" ||
      { rm -f "$tmp_file"; echo "jq 处理失败"; return 1; }
    rm -f "$HY2_CERT" "$HY2_KEY"
    echo "已关闭 Hysteria2 入站。"
    apply_and_restart "$tmp_file"
    return
  fi

  if ! command -v openssl >/dev/null 2>&1; then
    echo "正在安装 openssl（生成小体积 ECDSA 证书）..."
    if command -v apk >/dev/null 2>&1; then
      apk add --no-cache openssl >/dev/null
    elif command -v apt-get >/dev/null 2>&1; then
      apt-get install -y -qq openssl >/dev/null
    fi
    command -v openssl >/dev/null 2>&1 || { echo "错误: openssl 安装失败"; return 1; }
  fi

  ss_port="$(jq -r --arg t "$IN_TAG" '(.inbounds // [])[] | select(.tag == $t) | .listen_port' "$CONFIG")"
  def_port="$(((RANDOM % 20000) + 40000))"
  [ "$def_port" = "$ss_port" ] && def_port=$((def_port + 1))
  read -rp "Hysteria2 UDP 端口 [回车默认 ${def_port}]: " port
  port="$(trim "$port")"
  [ -z "$port" ] && port="$def_port"
  if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    echo "错误: 端口无效"
    return 1
  fi
  if [ "$port" = "$ss_port" ]; then
    echo "错误: 不能和 SS 入站同端口（SS 也占用 UDP）"
    return 1
  fi
  pw="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"

  # ECDSA P-256 + 极短 CN：握手包最小，保证 QUIC 握手 1 RTT 完成
  mkdir -p "$(dirname "$HY2_CERT")"
  if ! openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$HY2_KEY" -out "$HY2_CERT" -days 3650 -subj "/CN=a" >/dev/null 2>&1; then
    echo "错误: 证书生成失败"
    return 1
  fi
  chmod 600 "$HY2_KEY"

  tmp_file="$(mktemp)"
  jq --arg t "$HY2_TAG" --argjson port "$port" --arg pw "$pw" --arg crt "$HY2_CERT" --arg key "$HY2_KEY" '
    .inbounds = ([(.inbounds // [])[] | select(.tag != $t)] + [{
      type: "hysteria2",
      tag: $t,
      listen: "0.0.0.0",
      listen_port: $port,
      users: [ { password: $pw } ],
      tls: { enabled: true, alpn: ["h3"], certificate_path: $crt, key_path: $key },
      idle_timeout: "120s"
    }]) |
    .route.rules = [(.route.rules // [])[] | if .action == "sniff" then del(.inbound) else . end]
  ' "$CONFIG" >"$tmp_file" || { rm -f "$tmp_file"; echo "jq 处理失败"; return 1; }

  echo "已开启 Hysteria2 入站（UDP ${port}）。"
  apply_and_restart "$tmp_file" || return 1
  echo ""
  show_node
}

# ================================================================ 查看

tfo_stats() {
  awk '/^TcpExt:/ { if (!h) { split($0, k); h = 1 } else { split($0, v); for (i in k) if (k[i] ~ /^TCPFastOpen(Passive|Active|PassiveFail|ActiveFail|CookieReqd)$/) printf "  %-26s %s\n", k[i], v[i] } }' /proc/net/netstat 2>/dev/null
}

# 生成 ss:// 链接 (SIP002)
ss_uri() {
  local method="$1" pw="$2" host="$3" port="$4" tag="$5" ui
  ui="$(b64e "${method}:${pw}" | tr -d '=' | tr '+/' '-_')"
  [[ "$host" == *:* ]] && host="[${host}]"
  printf 'ss://%s@%s:%s#%s' "$ui" "$host" "$port" "$(urlencode "$tag")"
}

# 3. 输出入站节点（QX / 链接）
show_node() {
  require_config || return 1
  local port pw ip
  port="$(jq -r --arg t "$IN_TAG" '(.inbounds // [])[] | select(.tag == $t) | .listen_port' "$CONFIG")"
  pw="$(jq -r --arg t "$IN_TAG" '(.inbounds // [])[] | select(.tag == $t) | .password' "$CONFIG")"
  if [ -z "$port" ] || [ -z "$pw" ]; then
    echo "未找到 SS2022-TFO 入站，请先执行选项 1。"
    return 1
  fi
  ip="$(public_ip)"
  [ -z "$ip" ] && ip="你的IP"
  echo "========================================"
  echo "[Quantumult X]"
  echo "shadowsocks=${ip}:${port}, method=${IN_METHOD}, password=${pw}, fast-open=true, udp-relay=true, tag=ss2022-tfo"
  echo ""
  echo "[ss:// 链接]（其他客户端需手动开启 TFO）"
  ss_uri "$IN_METHOD" "$pw" "$ip" "$port" "ss2022-tfo"
  echo ""
  if has_hy2; then
    local hport hpw
    hport="$(jq -r --arg t "$HY2_TAG" '.inbounds[] | select(.tag == $t) | .listen_port' "$CONFIG")"
    hpw="$(jq -r --arg t "$HY2_TAG" '.inbounds[] | select(.tag == $t) | .users[0].password' "$CONFIG")"
    echo ""
    echo "[Quantumult X - Hysteria2]（晚高峰丢包大可追加 download-bandwidth=实际下行Mbps 切到 Brutal）"
    echo "hysteria2=${ip}:${hport}, password=${hpw}, tls-verification=false, udp-relay=true, tag=hy2"
    echo ""
    echo "[hysteria2:// 链接]"
    echo "hysteria2://${hpw}@${ip}:${hport}?insecure=1&sni=a#hy2"
  fi
  echo ""
  echo "[服务端 TFO 计数] Passive 增长 = 客户端 TFO 生效"
  tfo_stats
  echo "========================================"
}

# ================================================================ 分流出口

# 解析 ss:// 链接：SIP002(base64 / 明文 userinfo) 与旧版整段 base64
parse_ss_uri() {
  local u="${1#ss://}" frag="" ui hp
  if [[ "$u" == *"#"* ]]; then
    frag="${u#*#}"
    u="${u%%#*}"
  fi
  u="${u%%\?*}"
  u="${u%/}"
  [[ "$u" != *"@"* ]] && u="$(b64d "$u")"
  ui="${u%@*}"
  hp="${u##*@}"
  ui="$(urldecode "$ui")"
  [[ "$ui" != *":"* ]] && ui="$(b64d "$ui")"
  method="${ui%%:*}"
  password="${ui#*:}"
  if [[ "$hp" == \[*\]* ]]; then
    server="${hp#\[}"
    server="${server%%\]*}"
  else
    server="${hp%:*}"
  fi
  port="${hp##*:}"
  tag="$(urldecode "$frag")"
}

# 解析 QX shadowsocks= 格式
parse_qx_ss() {
  local part key val hp parts
  IFS=',' read -ra parts <<<"$1"
  for part in "${parts[@]}"; do
    part="$(trim "$part")"
    [[ "$part" != *"="* ]] && continue
    key="$(trim "${part%%=*}" | tr '[:upper:]' '[:lower:]')"
    val="$(trim "${part#*=}")"
    case "$key" in
      shadowsocks)
        hp="$val"
        if [[ "$hp" == \[*\]* ]]; then
          server="${hp#\[}"
          server="${server%%\]*}"
        else
          server="${hp%:*}"
        fi
        port="${hp##*:}"
        ;;
      method) method="$val" ;;
      password) password="$val" ;;
      tag) tag="$val" ;;
      fast-open) [ "$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')" = "true" ] && tfo="true" ;;
    esac
  done
}

# 4. 更换 SS 分流出口（支持 QX shadowsocks= 和 ss://）
update_ss_outbound() {
  require_config || return 1
  echo "请粘贴 SS 出口（Quantumult X 的 shadowsocks= 格式，或 ss:// 链接）:"
  IFS= read -r line
  line="$(trim "$line")"
  [ -z "$line" ] && { echo "输入为空，已取消。"; return; }

  server="" port="" method="" password="" tag="" tfo="false"
  if [[ "$line" == ss://* ]]; then
    parse_ss_uri "$line"
    read -rp "出口是否开启 TFO（对端不支持会自动回落）？[Y/n]: " yn
    [[ "$yn" =~ ^[nN]$ ]] || tfo="true"
  else
    parse_qx_ss "$line"
  fi

  if [ -z "$server" ] || ! [[ "$port" =~ ^[0-9]+$ ]] || [ -z "$method" ] || [ -z "$password" ]; then
    echo "错误: 解析失败，请检查格式是否完整。"
    return 1
  fi
  [ -z "$tag" ] && tag="SS-Proxy"
  if [ "$tag" = "$WARP_TAG" ] || [ "$tag" = "direct" ]; then
    tag="SS-${tag}"
  fi

  local tmp_file
  tmp_file="$(mktemp)"
  jq \
    --arg server "$server" \
    --arg port "$port" \
    --arg method "$method" \
    --arg password "$password" \
    --arg tag "$tag" \
    --arg tfo "$tfo" '
    ({
      type: "shadowsocks",
      tag: $tag,
      server: $server,
      server_port: ($port | tonumber),
      method: $method,
      password: $password
    } + (if $tfo == "true" then { tcp_fast_open: true } else {} end)) as $new |
    ((.outbounds // []) | map(select(.type == "shadowsocks")) | .[0].tag) as $old_tag |
    .outbounds = (
      if $old_tag != null then
        .outbounds | map(if .type == "shadowsocks" and .tag == $old_tag then $new else . end)
      else
        (.outbounds // []) + [$new]
      end
    ) |
    if $old_tag != null then
      .route.rules = ((.route.rules // []) | map(
        if .outbound == $old_tag then .outbound = $tag else . end
      ))
    else . end
  ' "$CONFIG" >"$tmp_file" || { rm -f "$tmp_file"; echo "jq 处理失败"; return 1; }

  echo "已更新出口: [$tag] $server:$port ($method, TFO: $tfo)"
  apply_and_restart "$tmp_file"
}

# 注册 WARP 免费账户，输出账户 JSON
warp_register() {
  local sb keys priv pub resp cid reserved
  sb="$(sb_path)"
  [ -z "$sb" ] && { echo "错误: 未安装 sing-box" >&2; return 1; }
  keys="$("$sb" generate wg-keypair)"
  priv="$(printf '%s\n' "$keys" | awk '/PrivateKey/ {print $2}')"
  pub="$(printf '%s\n' "$keys" | awk '/PublicKey/ {print $2}')"
  resp="$(curl -fsS --max-time 15 -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
    -H "CF-Client-Version: a-6.10-2158" \
    -H "User-Agent: okhttp/3.12.1" \
    -H "Content-Type: application/json" \
    -d "{\"key\":\"${pub}\",\"install_id\":\"\",\"fcm_token\":\"\",\"tos\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"model\":\"PC\",\"serial_number\":\"\",\"locale\":\"en_US\"}")" || {
    echo "错误: WARP 注册请求失败" >&2
    return 1
  }
  cid="$(printf '%s' "$resp" | jq -r '.config.client_id // empty')"
  reserved="[0,0,0]"
  if [ -n "$cid" ]; then
    reserved="$(b64d "$cid" | od -An -tu1 | tr -s ' \n' ' ' | sed 's/^ //;s/ $//;s/ /,/g')"
    reserved="[${reserved}]"
  fi
  printf '%s' "$resp" | jq --arg priv "$priv" --argjson reserved "$reserved" '{
    private_key: $priv,
    peer_public_key: .config.peers[0].public_key,
    v4: .config.interface.addresses.v4,
    v6: .config.interface.addresses.v6,
    reserved: $reserved,
    id: .id,
    token: .token
  }' | jq -e 'select(.peer_public_key != null and .v4 != null)' || {
    echo "错误: WARP 返回内容无效" >&2
    return 1
  }
}

# 5. WARP 出口：开启 / 重新注册 / 关闭
warp_menu() {
  require_config || return 1
  local choice acct tmp_file
  if has_warp; then
    echo "WARP 出口已开启。"
    echo "  1. 重新注册账户"
    echo "  2. 关闭 WARP（同时删除走 WARP 的分流规则）"
    echo "  0. 返回"
    read -rp "请选择: " choice
    case "$choice" in
      1) rm -f "$WARP_ACCOUNT" ;;
      2)
        tmp_file="$(mktemp)"
        jq --arg t "$WARP_TAG" '
          .endpoints = [(.endpoints // [])[] | select(.tag != $t)] |
          (if (.endpoints | length) == 0 then del(.endpoints) else . end) |
          .route.rules = [(.route.rules // [])[] | select(.outbound != $t)]
        ' "$CONFIG" | jq "$JQ_PRUNE" >"$tmp_file" || { rm -f "$tmp_file"; echo "jq 处理失败"; return 1; }
        echo "已关闭 WARP 出口。"
        apply_and_restart "$tmp_file"
        return
        ;;
      *) return ;;
    esac
  fi

  if [ -s "$WARP_ACCOUNT" ] && jq -e '.private_key' "$WARP_ACCOUNT" >/dev/null 2>&1; then
    echo "使用已保存的 WARP 账户。"
  else
    echo "正在注册 WARP 免费账户..."
    acct="$(warp_register)" || return 1
    mkdir -p "$(dirname "$WARP_ACCOUNT")"
    printf '%s\n' "$acct" >"$WARP_ACCOUNT"
    chmod 600 "$WARP_ACCOUNT"
    echo "注册成功: $(jq -r '.v4' "$WARP_ACCOUNT")"
  fi

  tmp_file="$(mktemp)"
  jq --slurpfile a "$WARP_ACCOUNT" --arg t "$WARP_TAG" --arg peer "$WARP_PEER" --argjson pport "$WARP_PORT" '
    $a[0] as $w |
    {
      type: "wireguard",
      tag: $t,
      mtu: 1280,
      address: ([($w.v4 + "/32")] + (if $w.v6 then [($w.v6 + "/128")] else [] end)),
      private_key: $w.private_key,
      peers: [ {
        address: $peer,
        port: $pport,
        public_key: $w.peer_public_key,
        allowed_ips: ["0.0.0.0/0", "::/0"],
        reserved: $w.reserved,
        persistent_keepalive_interval: 25
      } ]
    } as $ep |
    .endpoints = ([(.endpoints // [])[] | select(.tag != $t)] + [$ep])
  ' "$CONFIG" >"$tmp_file" || { rm -f "$tmp_file"; echo "jq 处理失败"; return 1; }

  echo "已开启 WARP 出口。用选项 6 / 8 选择哪些 geosite 和域名走 WARP。"
  apply_and_restart "$tmp_file"
}

# ================================================================ 分流规则

# 解析并校验 Geosite 列表，写入目标 JSON 文件（无有效项返回 2）
append_geosites_to_file() {
  local src_file="$1" dst_file="$2" raw_input="$3" target="$4"
  local normalized item name tag url code
  local valid_tags=()
  normalized="$(normalize_list "$raw_input")"
  IFS=',' read -ra items <<<"$normalized"

  for item in "${items[@]}"; do
    name="$(printf '%s' "$item" | tr '[:upper:]' '[:lower:]')"
    name="${name#geosite-}"
    [ -z "$name" ] && continue
    tag="geosite-${name}"
    url="${GEOSITE_BASE}/${tag}.srs"
    code="$(curl -sL -o /dev/null -w "%{http_code}" --max-time 6 -I "$url" 2>/dev/null || echo "000")"
    if [ "$code" = "404" ]; then
      echo "  [跳过] ${tag} (SagerNet 仓库不存在，404)"
      continue
    elif [ "$code" = "200" ]; then
      echo "  [添加] ${tag}"
    else
      echo "  [添加] ${tag} (校验超时/状态 ${code}，仍写入)"
    fi
    valid_tags+=("$tag")
  done

  if [ "${#valid_tags[@]}" -eq 0 ]; then
    echo "未添加任何有效的 geosite。"
    cp "$src_file" "$dst_file"
    return 2
  fi

  local tags_json
  tags_json="$(printf '%s\n' "${valid_tags[@]}" | jq -R . | jq -s 'reduce .[] as $i ([]; if index($i) then . else . + [$i] end)')"

  jq \
    --arg target "$target" \
    --argjson tags "$tags_json" '
    .route.rule_set = (
      (.route.rule_set // []) as $existing |
      ($existing | map(.tag)) as $existing_tags |
      $existing + [
        $tags[] | select(. as $t | $existing_tags | index($t) | not) |
        {
          tag: .,
          type: "remote",
          format: "binary",
          url: ("https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/" + . + ".srs"),
          download_detour: "direct",
          update_interval: "7d"
        }
      ]
    ) |
    if ((.route.rules // []) | any(has("rule_set") and .outbound == $target)) then
      .route.rules = (.route.rules | map(
        if has("rule_set") and .outbound == $target then
          .rule_set = ((.rule_set + $tags) | reduce .[] as $i ([]; if index($i) then . else . + [$i] end))
        else . end
      ))
    else
      .route.rules = ((.route.rules // []) + [{
        rule_set: $tags,
        action: "route",
        outbound: $target
      }])
    end
  ' "$src_file" >"$dst_file"
}

# 6. 追加 Geosite 分流
add_geosites() {
  require_config || return 1
  pick_target || return 1

  echo "请输入要追加到 [${TARGET}] 的 geosite（支持中英文逗号分隔，如 instagram,Netflix，meta,OpenAI）:"
  IFS= read -r raw_input
  raw_input="$(trim "$raw_input")"
  [ -z "$raw_input" ] && { echo "输入为空，已取消。"; return; }

  local tmp_file rc
  tmp_file="$(mktemp)"
  append_geosites_to_file "$CONFIG" "$tmp_file" "$raw_input" "$TARGET"
  rc=$?
  if [ "$rc" -eq 2 ]; then rm -f "$tmp_file"; return 0
  elif [ "$rc" -ne 0 ]; then rm -f "$tmp_file"; return 1; fi
  apply_and_restart "$tmp_file"
}

# 7. 重置 Geosite 分流
reset_geosites() {
  require_config || return 1
  pick_target || return 1

  local tmp_cleared tmp_final rc
  tmp_cleared="$(mktemp)"
  tmp_final="$(mktemp)"

  jq --arg target "$TARGET" '
    .route.rules = [
      (.route.rules // [])[] |
      if has("rule_set") and .outbound == $target then
        .rule_set = [.rule_set[] | select(startswith("geosite-") | not)] |
        select((.rule_set | length) > 0)
      else . end
    ]
  ' "$CONFIG" | jq "$JQ_PRUNE" >"$tmp_cleared" || { rm -f "$tmp_cleared" "$tmp_final"; echo "jq 处理失败"; return 1; }

  echo "请输入 [${TARGET}] 新的 geosite（中英文逗号分隔；直接回车或输入空格则清空）:"
  IFS= read -r raw_input
  raw_input="$(trim "$raw_input")"

  if [ -n "$raw_input" ]; then
    append_geosites_to_file "$tmp_cleared" "$tmp_final" "$raw_input" "$TARGET"
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
      rm -f "$tmp_cleared" "$tmp_final"
      return 1
    fi
  else
    echo "已清空 [${TARGET}] 的所有 geosite。"
    cp "$tmp_cleared" "$tmp_final"
  fi
  rm -f "$tmp_cleared"
  apply_and_restart "$tmp_final"
}

# 解析 Domain Suffix 列表并写入目标 JSON 文件（无有效项返回 2）
append_domain_suffix_to_file() {
  local src_file="$1" dst_file="$2" raw_input="$3" target="$4"
  local normalized item domain
  local valid_domains=()
  normalized="$(normalize_list "$raw_input")"
  IFS=',' read -ra items <<<"$normalized"

  for item in "${items[@]}"; do
    domain="$(printf '%s' "$item" | tr '[:upper:]' '[:lower:]')"
    domain="${domain#http://}"
    domain="${domain#https://}"
    domain="${domain%%/*}"
    [ -z "$domain" ] && continue
    echo "  [添加] ${domain}"
    valid_domains+=("$domain")
  done

  if [ "${#valid_domains[@]}" -eq 0 ]; then
    echo "未添加任何有效的 domain_suffix。"
    cp "$src_file" "$dst_file"
    return 2
  fi

  local domains_json
  domains_json="$(printf '%s\n' "${valid_domains[@]}" | jq -R . | jq -s 'reduce .[] as $i ([]; if index($i) then . else . + [$i] end)')"

  jq \
    --arg target "$target" \
    --argjson domains "$domains_json" '
    if ((.route.rules // []) | any(has("domain_suffix") and .outbound == $target)) then
      .route.rules = (.route.rules | map(
        if has("domain_suffix") and .outbound == $target then
          .domain_suffix = ((.domain_suffix + $domains) | reduce .[] as $i ([]; if index($i) then . else . + [$i] end))
        else . end
      ))
    else
      .route.rules = ((.route.rules // []) + [{
        domain_suffix: $domains,
        action: "route",
        outbound: $target
      }])
    end
  ' "$src_file" >"$dst_file"
}

# 8. 追加 Domain Suffix 分流
add_domain_suffix() {
  require_config || return 1
  pick_target || return 1

  echo "请输入要追加到 [${TARGET}] 的 domain_suffix（支持中英文逗号分隔，如 x.ai,grok.com，ip.sb）:"
  IFS= read -r raw_input
  raw_input="$(trim "$raw_input")"
  [ -z "$raw_input" ] && { echo "输入为空，已取消。"; return; }

  local tmp_file rc
  tmp_file="$(mktemp)"
  append_domain_suffix_to_file "$CONFIG" "$tmp_file" "$raw_input" "$TARGET"
  rc=$?
  if [ "$rc" -eq 2 ]; then rm -f "$tmp_file"; return 0
  elif [ "$rc" -ne 0 ]; then rm -f "$tmp_file"; return 1; fi
  apply_and_restart "$tmp_file"
}

# 9. 重置 Domain Suffix 分流
reset_domain_suffix() {
  require_config || return 1
  pick_target || return 1

  local tmp_cleared tmp_final rc
  tmp_cleared="$(mktemp)"
  tmp_final="$(mktemp)"

  jq --arg target "$TARGET" '
    .route.rules = [
      (.route.rules // [])[] |
      if has("domain_suffix") and .outbound == $target then
        del(.domain_suffix) |
        select((keys - ["action", "outbound"]) | length > 0)
      else . end
    ]
  ' "$CONFIG" >"$tmp_cleared" || { rm -f "$tmp_cleared" "$tmp_final"; echo "jq 处理失败"; return 1; }

  echo "请输入 [${TARGET}] 新的 domain_suffix（中英文逗号分隔；直接回车或输入空格则清空）:"
  IFS= read -r raw_input
  raw_input="$(trim "$raw_input")"

  if [ -n "$raw_input" ]; then
    append_domain_suffix_to_file "$tmp_cleared" "$tmp_final" "$raw_input" "$TARGET"
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
      rm -f "$tmp_cleared" "$tmp_final"
      return 1
    fi
  else
    echo "已清空 [${TARGET}] 的所有 domain_suffix。"
    cp "$tmp_cleared" "$tmp_final"
  fi
  rm -f "$tmp_cleared"
  apply_and_restart "$tmp_final"
}

print_rules_of() {
  local target="$1" gs ds
  gs="$(jq -r --arg t "$target" '
    [(.route.rules // [])[] | select(has("rule_set") and .outbound == $t) | .rule_set[] | select(startswith("geosite-")) | sub("^geosite-"; "")] | unique | join(", ")
  ' "$CONFIG")"
  ds="$(jq -r --arg t "$target" '
    [(.route.rules // [])[] | select(has("domain_suffix") and .outbound == $t) | .domain_suffix[]] | unique | join(", ")
  ' "$CONFIG")"
  echo "  Geosite       : ${gs:-"(空)"}"
  echo "  Domain Suffix : ${ds:-"(空)"}"
}

# 10. 查看状态
view_status() {
  require_config || return 1
  local ss_tag
  ss_tag="$(get_ss_tag)"

  echo "========================================"
  echo "[入站]"
  jq -r --arg t "$IN_TAG" '(.inbounds // [])[] | select(.tag == $t) |
    "  SS2022     端口 \(.listen_port)  \(.method)  TFO: \(.tcp_fast_open // false)"' "$CONFIG"
  jq -r --arg t "$HY2_TAG" '(.inbounds // [])[] | select(.tag == $t) |
    "  Hysteria2  端口 \(.listen_port)/udp"' "$CONFIG"

  echo ""
  echo "[SS 出口]"
  if [ -n "$ss_tag" ]; then
    local s_server s_port s_method s_pw s_tfo
    s_server="$(jq -r '[.outbounds[] | select(.type == "shadowsocks")][0].server' "$CONFIG")"
    s_port="$(jq -r '[.outbounds[] | select(.type == "shadowsocks")][0].server_port' "$CONFIG")"
    s_method="$(jq -r '[.outbounds[] | select(.type == "shadowsocks")][0].method' "$CONFIG")"
    s_pw="$(jq -r '[.outbounds[] | select(.type == "shadowsocks")][0].password' "$CONFIG")"
    s_tfo="$(jq -r '[.outbounds[] | select(.type == "shadowsocks")][0].tcp_fast_open // false' "$CONFIG")"
    echo "  Tag  : ${ss_tag}   TFO: ${s_tfo}"
    echo "  QX   : shadowsocks=${s_server}:${s_port}, method=${s_method}, password=${s_pw}, fast-open=${s_tfo}, udp-relay=true, tag=${ss_tag}"
    echo "  URI  : $(ss_uri "$s_method" "$s_pw" "$s_server" "$s_port" "$ss_tag")"
    print_rules_of "$ss_tag"
  else
    echo "  (无)"
  fi

  echo ""
  echo "[WARP 出口]"
  if has_warp; then
    echo "  地址 : $(jq -r --arg t "$WARP_TAG" '.endpoints[] | select(.tag == $t) | .address | join(", ")' "$CONFIG")"
    print_rules_of "$WARP_TAG"
  else
    echo "  (未开启)"
  fi

  echo ""
  echo "[TFO 计数]"
  tfo_stats
  echo "========================================"
}

# ================================================================ 维护

# 11. 更新 sing-box 内核
update_core() {
  install_singbox_bin || return 1
  [ -f "$CONFIG" ] && restart_service
}

# 12. 卸载（不动防火墙）
uninstall_all() {
  read -rp "确认卸载 sing-box、配置、WARP 账户和内核优化？[y/N]: " yn
  [[ "$yn" =~ ^[yY]$ ]] || { echo "已取消。"; return; }
  if command -v rc-service >/dev/null 2>&1; then
    rc-service sing-box stop >/dev/null 2>&1
    rc-update del sing-box default >/dev/null 2>&1
    rm -f /etc/init.d/sing-box
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl disable --now sing-box >/dev/null 2>&1
    rm -f /etc/systemd/system/sing-box.service
    systemctl daemon-reload
  fi
  command -v systemctl >/dev/null 2>&1 && systemctl disable sbss-initcwnd >/dev/null 2>&1
  rm -f "$SB_BIN" "$SELF_BIN" "$SYSCTL_FILE" "$CWND_FILE" "$CWND_SCRIPT" "$CWND_UNIT"
  rm -rf /etc/sing-box "$SB_DATA"
  sysctl -w net.ipv4.tcp_fastopen=1 >/dev/null 2>&1
  sysctl -w net.ipv4.tcp_slow_start_after_idle=1 >/dev/null 2>&1
  local r
  r="$(ip route show default | head -n1 | sed 's/ initcwnd [0-9]*//;s/ initrwnd [0-9]*//')"
  [ -n "$r" ] && ip route change $r >/dev/null 2>&1
  echo "已卸载（BBR 保留）。"
  exit 0
}

# ================================================================ 菜单

main() {
  ensure_deps
  install_shortcut
  while true; do
    echo ""
    echo "========================================"
    echo "   sing-box SS2022-TFO + 分流管理脚本"
    echo "========================================"
    echo " 1. 安装 / 重装 SS2022-TFO 入站（保留出口和分流）"
    echo " 2. Hysteria2 入站（开启 / 关闭）"
    echo " 3. 查看节点（QX / 链接）+ TFO 计数"
    echo "---------------- 分流出口 ----------------"
    echo " 4. 更换 SS 出口（粘贴 QX shadowsocks= 或 ss://）"
    echo " 5. WARP 出口（开启 / 重新注册 / 关闭）"
    echo "---------------- 分流规则 ----------------"
    echo " 6. 追加 Geosite（选择走 SS 或 WARP）"
    echo " 7. 重置 Geosite（空格/回车直接清空）"
    echo " 8. 追加 Domain Suffix（选择走 SS 或 WARP）"
    echo " 9. 重置 Domain Suffix（空格/回车直接清空）"
    echo "10. 查看入站 / 出口 / 分流规则"
    echo "------------------------------------------"
    echo "11. 更新 sing-box 内核"
    echo "12. 卸载"
    echo " 0. 退出"
    echo "------------------------------------------"
    read -rp "请选择 [0-12]: " choice
    case "$choice" in
      1) install_ss_inbound ;;
      2) hy2_menu ;;
      3) show_node ;;
      4) update_ss_outbound ;;
      5) warp_menu ;;
      6) add_geosites ;;
      7) reset_geosites ;;
      8) add_domain_suffix ;;
      9) reset_domain_suffix ;;
      10) view_status ;;
      11) update_core ;;
      12) uninstall_all ;;
      0) exit 0 ;;
      *) echo "无效选项" ;;
    esac
  done
}

main
