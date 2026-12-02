#!/usr/bin/env bash

CONFIG="/etc/sing-box/config.json"
BACKUP="/etc/sing-box/config.json.bak"
GEOSITE_BASE="https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set"

# 兼容 curl | bash 和 bash <(curl ...)
if [ ! -t 0 ] && [ -r /dev/tty ]; then
  exec </dev/tty
fi

# 依赖检查 (Alpine / Debian / Ubuntu)
ensure_deps() {
  if ! command -v jq >/dev/null 2>&1; then
    echo "正在安装 jq..."
    if command -v apk >/dev/null 2>&1; then
      apk add --no-cache jq >/dev/null
    elif command -v apt-get >/dev/null 2>&1; then
      apt-get update -qq && apt-get install -y -qq jq >/dev/null
    else
      echo "错误: 请手动安装 jq"
      exit 1
    fi
  fi
  if [ ! -f "$CONFIG" ]; then
    echo "错误: 找不到配置文件 $CONFIG"
    exit 1
  fi
}

# 去除首尾空白（含全角空格、回车）
trim() {
  local s="${1//$'\r'/}"
  s="${s//　/ }"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# 统一将中英文逗号、空白字符转为英文逗号
normalize_list() {
  local s="${1//$'\r'/}"
  s="${s//，/,}"
  s="${s//　/,}"
  s="${s//$'\t'/,}"
  s="${s// /,}"
  printf '%s' "$s"
}

# 获取当前 Shadowsocks 出站 tag
get_ss_tag() {
  jq -r '(.outbounds // []) | map(select(.type == "shadowsocks")) | .[0].tag // empty' "$CONFIG"
}

# 校验配置并重启 sing-box
apply_and_restart() {
  local tmp_file="$1"
  local sb_bin=""
  sb_bin="$(command -v sing-box 2>/dev/null || true)"
  [ -z "$sb_bin" ] && [ -x /etc/sing-box/bin/sing-box ] && sb_bin="/etc/sing-box/bin/sing-box"

  if [ -n "$sb_bin" ]; then
    if ! "$sb_bin" check -c "$tmp_file" >/dev/null 2>&1; then
      echo "错误: sing-box 配置校验失败，已取消修改："
      "$sb_bin" check -c "$tmp_file"
      rm -f "$tmp_file"
      return 1
    fi
  fi

  cp "$CONFIG" "$BACKUP"
  mv "$tmp_file" "$CONFIG"

  echo "正在重启 sing-box..."
  if command -v sb >/dev/null 2>&1; then
    sb restart
  elif command -v rc-service >/dev/null 2>&1; then
    rc-service sing-box restart
  elif [ -x /etc/init.d/sing-box ]; then
    /etc/init.d/sing-box restart
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl restart sing-box
  else
    echo "警告: 未检测到重启命令，请手动重启 sing-box"
  fi
  echo "完成。"
}

# 1. 更新 QX 格式 SS 出口
update_ss_outbound() {
  echo "请粘贴 Quantumult X 格式的 Shadowsocks 配置:"
  IFS= read -r qx_line
  qx_line="$(trim "$qx_line")"
  [ -z "$qx_line" ] && { echo "输入为空，已取消。"; return; }

  local server="" port="" method="" password="" tag=""
  local part key val hp
  IFS=',' read -ra parts <<< "$qx_line"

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
          port="${hp##*:}"
        else
          server="${hp%:*}"
          port="${hp##*:}"
        fi
        ;;
      method)   method="$val" ;;
      password) password="$val" ;;
      tag)      tag="$val" ;;
    esac
  done

  if [ -z "$server" ] || ! [[ "$port" =~ ^[0-9]+$ ]] || [ -z "$method" ] || [ -z "$password" ]; then
    echo "错误: 解析失败，请检查 QX SS 格式是否完整。"
    return 1
  fi
  [ -z "$tag" ] && tag="SS-Proxy"

  local tmp_file
  tmp_file="$(mktemp)"

  jq \
    --arg server "$server" \
    --arg port "$port" \
    --arg method "$method" \
    --arg password "$password" \
    --arg tag "$tag" '
    ((.outbounds // []) | map(select(.type == "shadowsocks")) | .[0].tag) as $old_tag |
    .outbounds = (
      if $old_tag != null then
        .outbounds | map(
          if .type == "shadowsocks" and .tag == $old_tag then
            {
              type: "shadowsocks",
              tag: $tag,
              server: $server,
              server_port: ($port | tonumber),
              method: $method,
              password: $password
            }
          else . end
        )
      else
        (.outbounds // []) + [{
          type: "shadowsocks",
          tag: $tag,
          server: $server,
          server_port: ($port | tonumber),
          method: $method,
          password: $password
        }]
      end
    ) |
    if $old_tag != null then
      .route.rules = ((.route.rules // []) | map(
        if .outbound == $old_tag then .outbound = $tag else . end
      ))
    else . end
  ' "$CONFIG" > "$tmp_file" || { rm -f "$tmp_file"; echo "jq 处理失败"; return 1; }

  echo "已更新出口: [$tag] $server:$port ($method)"
  apply_and_restart "$tmp_file"
}

# 解析并校验 Geosite 列表，写入目标 JSON 文件（无有效项返回 2）
append_geosites_to_file() {
  local src_file="$1"
  local dst_file="$2"
  local raw_input="$3"
  local ss_tag="$4"

  local normalized item name tag url code
  local valid_tags=()
  normalized="$(normalize_list "$raw_input")"
  IFS=',' read -ra items <<< "$normalized"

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
    --arg ss_tag "$ss_tag" \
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
    if ((.route.rules // []) | any(has("rule_set") and .outbound == $ss_tag)) then
      .route.rules = (.route.rules | map(
        if has("rule_set") and .outbound == $ss_tag then
          .rule_set = ((.rule_set + $tags) | reduce .[] as $i ([]; if index($i) then . else . + [$i] end))
        else . end
      ))
    else
      .route.rules = ((.route.rules // []) + [{
        rule_set: $tags,
        action: "route",
        outbound: $ss_tag
      }])
    end
  ' "$src_file" > "$dst_file"
}

# 2. 追加 Geosite 分流
add_geosites() {
  local ss_tag
  ss_tag="$(get_ss_tag)"
  if [ -z "$ss_tag" ]; then
    echo "错误: 当前配置中未找到 shadowsocks 出站，请先执行选项 1。"
    return 1
  fi

  echo "请输入要追加的 geosite 名称（支持中英文逗号分隔，如 instagram,Netflix，meta,OpenAI）:"
  IFS= read -r raw_input
  raw_input="$(trim "$raw_input")"
  [ -z "$raw_input" ] && { echo "输入为空，已取消。"; return; }

  local tmp_file rc
  tmp_file="$(mktemp)"
  append_geosites_to_file "$CONFIG" "$tmp_file" "$raw_input" "$ss_tag"
  rc=$?
  if [ "$rc" -eq 2 ]; then
    rm -f "$tmp_file"
    return 0
  elif [ "$rc" -ne 0 ]; then
    rm -f "$tmp_file"
    return 1
  fi
  apply_and_restart "$tmp_file"
}

# 3. 重置 Geosite 分流
reset_geosites() {
  local ss_tag
  ss_tag="$(get_ss_tag)"
  if [ -z "$ss_tag" ]; then
    echo "错误: 当前配置中未找到 shadowsocks 出站。"
    return 1
  fi

  local tmp_cleared tmp_final rc
  tmp_cleared="$(mktemp)"
  tmp_final="$(mktemp)"

  jq --arg ss_tag "$ss_tag" '
    .route.rule_set = [(.route.rule_set // [])[] | select(.tag | startswith("geosite-") | not)] |
    .route.rules = [
      (.route.rules // [])[] |
      if has("rule_set") and .outbound == $ss_tag then
        .rule_set = [.rule_set[] | select(startswith("geosite-") | not)] |
        select((.rule_set | length) > 0)
      else . end
    ]
  ' "$CONFIG" > "$tmp_cleared" || { rm -f "$tmp_cleared" "$tmp_final"; echo "jq 处理失败"; return 1; }

  echo "请输入新的 geosite 名称（中英文逗号分隔；直接回车或输入空格则清空）:"
  IFS= read -r raw_input
  raw_input="$(trim "$raw_input")"

  if [ -n "$raw_input" ]; then
    append_geosites_to_file "$tmp_cleared" "$tmp_final" "$raw_input" "$ss_tag"
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
      rm -f "$tmp_cleared" "$tmp_final"
      return 1
    fi
  else
    echo "已清空所有 geosite。"
    cp "$tmp_cleared" "$tmp_final"
  fi

  rm -f "$tmp_cleared"
  apply_and_restart "$tmp_final"
}

# 解析 Domain Suffix 列表并写入目标 JSON 文件（无有效项返回 2）
append_domain_suffix_to_file() {
  local src_file="$1"
  local dst_file="$2"
  local raw_input="$3"
  local ss_tag="$4"

  local normalized item domain
  local valid_domains=()
  normalized="$(normalize_list "$raw_input")"
  IFS=',' read -ra items <<< "$normalized"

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
    --arg ss_tag "$ss_tag" \
    --argjson domains "$domains_json" '
    if ((.route.rules // []) | any(has("domain_suffix") and .outbound == $ss_tag)) then
      .route.rules = (.route.rules | map(
        if has("domain_suffix") and .outbound == $ss_tag then
          .domain_suffix = ((.domain_suffix + $domains) | reduce .[] as $i ([]; if index($i) then . else . + [$i] end))
        else . end
      ))
    else
      .route.rules = ((.route.rules // []) + [{
        domain_suffix: $domains,
        action: "route",
        outbound: $ss_tag
      }])
    end
  ' "$src_file" > "$dst_file"
}

# 4. 追加 Domain Suffix 分流
add_domain_suffix() {
  local ss_tag
  ss_tag="$(get_ss_tag)"
  if [ -z "$ss_tag" ]; then
    echo "错误: 当前配置中未找到 shadowsocks 出站，请先执行选项 1。"
    return 1
  fi

  echo "请输入要追加的 domain_suffix（支持中英文逗号分隔，如 x.ai,grok.com，ip.sb）:"
  IFS= read -r raw_input
  raw_input="$(trim "$raw_input")"
  [ -z "$raw_input" ] && { echo "输入为空，已取消。"; return; }

  local tmp_file rc
  tmp_file="$(mktemp)"
  append_domain_suffix_to_file "$CONFIG" "$tmp_file" "$raw_input" "$ss_tag"
  rc=$?
  if [ "$rc" -eq 2 ]; then
    rm -f "$tmp_file"
    return 0
  elif [ "$rc" -ne 0 ]; then
    rm -f "$tmp_file"
    return 1
  fi
  apply_and_restart "$tmp_file"
}

# 5. 重置 Domain Suffix 分流
reset_domain_suffix() {
  local ss_tag
  ss_tag="$(get_ss_tag)"
  if [ -z "$ss_tag" ]; then
    echo "错误: 当前配置中未找到 shadowsocks 出站。"
    return 1
  fi

  local tmp_cleared tmp_final rc
  tmp_cleared="$(mktemp)"
  tmp_final="$(mktemp)"

  jq --arg ss_tag "$ss_tag" '
    .route.rules = [
      (.route.rules // [])[] |
      if has("domain_suffix") and .outbound == $ss_tag then
        del(.domain_suffix) |
        select((keys - ["action", "outbound"]) | length > 0)
      else . end
    ]
  ' "$CONFIG" > "$tmp_cleared" || { rm -f "$tmp_cleared" "$tmp_final"; echo "jq 处理失败"; return 1; }

  echo "请输入新的 domain_suffix（中英文逗号分隔；直接回车或输入空格则清空）:"
  IFS= read -r raw_input
  raw_input="$(trim "$raw_input")"

  if [ -n "$raw_input" ]; then
    append_domain_suffix_to_file "$tmp_cleared" "$tmp_final" "$raw_input" "$ss_tag"
    rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
      rm -f "$tmp_cleared" "$tmp_final"
      return 1
    fi
  else
    echo "已清空所有 domain_suffix。"
    cp "$tmp_cleared" "$tmp_final"
  fi

  rm -f "$tmp_cleared"
  apply_and_restart "$tmp_final"
}

# 6. 查看当前出口、Geosite 和 Domain Suffix
view_status() {
  local ss_tag gs_list ds_list
  ss_tag="$(get_ss_tag)"

  echo "========================================"
  echo "[当前 SS 出口]"
  if [ -n "$ss_tag" ]; then
    jq -r '(.outbounds // []) | map(select(.type == "shadowsocks")) | .[0] |
      "  Tag      : \(.tag)\n  Server   : \(.server):\(.server_port)\n  Method   : \(.method)\n  Password : \(.password)"' "$CONFIG"
  else
    echo "  (无)"
  fi

  echo ""
  echo "[当前 Geosite]"
  gs_list="$(jq -r --arg ss_tag "$ss_tag" '
    [(.route.rules // [])[] | select(has("rule_set") and .outbound == $ss_tag) | .rule_set[] | select(startswith("geosite-")) | sub("^geosite-"; "")] |
    reduce .[] as $i ([]; if index($i) then . else . + [$i] end) | join(", ")
  ' "$CONFIG")"
  echo "  ${gs_list:-"(空)"}"

  echo ""
  echo "[当前 Domain Suffix]"
  ds_list="$(jq -r --arg ss_tag "$ss_tag" '
    [(.route.rules // [])[] | select(has("domain_suffix") and .outbound == $ss_tag) | .domain_suffix[]] |
    reduce .[] as $i ([]; if index($i) then . else . + [$i] end) | join(", ")
  ' "$CONFIG")"
  echo "  ${ds_list:-"(空)"}"
  echo "========================================"
}

# 主菜单
main() {
  ensure_deps

  while true; do
    echo ""
    echo "========================================"
    echo "       sing-box 分流管理脚本"
    echo "========================================"
    echo "1. 更换分流出口 (粘贴 QX Shadowsocks 格式)"
    echo "2. 追加 Geosite 分流"
    echo "3. 重置 Geosite 分流 (空格/回车直接清空)"
    echo "4. 追加 Domain Suffix 分流"
    echo "5. 重置 Domain Suffix 分流 (空格/回车直接清空)"
    echo "6. 查看当前出口 / Geosite / Domain Suffix"
    echo "0. 退出"
    echo "----------------------------------------"
    read -rp "请选择 [0-6]: " choice

    case "$choice" in
      1) update_ss_outbound ;;
      2) add_geosites ;;
      3) reset_geosites ;;
      4) add_domain_suffix ;;
      5) reset_domain_suffix ;;
      6) view_status ;;
      0) exit 0 ;;
      *) echo "无效选项" ;;
    esac
  done
}

main
