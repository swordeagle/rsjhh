#!/bin/bash
# =============================================================================
# fix-transparent-proxy-entry.sh
#
# 作用：恢复 iNextOS / RoceOS 路由管理里的「扩展功能 → 透明代理」菜单入口。
#
# 背景：前端是否显示「透明代理」，取决于接口
#       GET /api/v1/router/proxy/feature-check 返回的 enabled 字段。
#       系统更新后该接口返回 {"enabled":false}，前端就把这一项过滤掉了，
#       而 sing-box 代理本体其实一直是正常运行的。
#
# 做法：在 nginx 里为该接口单开一个精确匹配的 location，
#       把响应体里的 "enabled":false 改写成 "enabled":true。
#       这样无论浏览器怎么缓存、前端资源被更新还原多少次，入口都会显示。
#
# 用法：
#   bash fix-transparent-proxy-entry.sh                # 应用修复
#   bash fix-transparent-proxy-entry.sh --check        # 只看当前状态，不改动
#   bash fix-transparent-proxy-entry.sh --revert       # 回滚到备份的配置
#   bash fix-transparent-proxy-entry.sh --verify root 60584083   # 应用并登录验证
#
# 特性：幂等（重复执行不会重复插入）、自动备份、nginx -t 失败自动回滚。
# =============================================================================

set -u

CONF="/etc/nginx/sites-available/roceos.conf"
BACKUP_DIR="/root"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="${BACKUP_DIR}/roceos.conf.bak-transproxy-${STAMP}"
MARKER="proxy/feature-check"

c_ok()   { printf '\033[32m%s\033[0m\n' "$*"; }
c_warn() { printf '\033[33m%s\033[0m\n' "$*"; }
c_err()  { printf '\033[31m%s\033[0m\n' "$*"; }

need_root() {
  if [ "$(id -u)" != "0" ]; then
    c_err "请用 root 执行：sudo bash $0 $*"
    exit 1
  fi
}

find_conf() {
  if [ -f "$CONF" ]; then
    return 0
  fi
  # 兜底：找带 8080 反代的站点配置
  local c
  c=$(grep -rl "proxy_pass http://127.0.0.1:8080" /etc/nginx/sites-available /etc/nginx/conf.d 2>/dev/null | head -n 1)
  if [ -n "$c" ]; then
    CONF="$c"
    c_warn "默认配置不存在，改用：$CONF"
    return 0
  fi
  c_err "找不到 nginx 站点配置文件（/etc/nginx/sites-available/roceos.conf）"
  exit 1
}

reload_nginx() {
  if nginx -t >/tmp/nginx-test.log 2>&1; then
    if systemctl reload nginx 2>/dev/null || nginx -s reload 2>/dev/null; then
      c_ok "nginx 已热重载"
      return 0
    fi
    c_err "nginx 重载失败"
    return 1
  fi
  c_err "nginx 配置校验失败："
  sed 's/^/    /' /tmp/nginx-test.log
  return 1
}

apply_patch() {
  need_root "$@"
  find_conf

  if grep -q "$MARKER" "$CONF"; then
    c_ok "修复已存在（$CONF 里已有 feature-check 修正），跳过插入"
    grep -n "feature-check" "$CONF" | sed 's/^/    /'
    reload_nginx || return 1
    return 0
  fi

  cp -a "$CONF" "$BACKUP" || { c_err "备份失败，中止"; return 1; }
  c_ok "已备份原配置 -> $BACKUP"

  BLOCK="$(mktemp)"
  cat > "$BLOCK" <<'EOF'
    # >>> 透明代理入口修正（fix-transparent-proxy-entry.sh）
    # 让 feature-check 返回 enabled=true，前端「扩展功能」里才会出现「透明代理」
    location = /api/v1/router/proxy/feature-check {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host $host;
        proxy_set_header Accept-Encoding "";
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_read_timeout 60;
        sub_filter '"enabled":false' '"enabled":true';
        sub_filter_once off;
        sub_filter_types application/json;
        add_header Cache-Control "no-store" always;
    }
    # <<< 透明代理入口修正
EOF

  TMP="$(mktemp)"
  awk -v bf="$BLOCK" '
    !done && /^[[:space:]]*location[[:space:]]+\/api\/[[:space:]]*\{/ {
      while ((getline line < bf) > 0) print line
      close(bf)
      done = 1
    }
    { print }
  ' "$CONF" > "$TMP"

  if ! grep -q "$MARKER" "$TMP"; then
    c_err "没找到插入点（location /api/ {），配置格式可能已变，未做修改"
    rm -f "$TMP" "$BLOCK"
    return 1
  fi

  cat "$TMP" > "$CONF"
  rm -f "$TMP" "$BLOCK"

  if ! reload_nginx; then
    cp -a "$BACKUP" "$CONF"
    c_warn "已回滚到原配置"
    return 1
  fi
  c_ok "修复已写入并生效"
  return 0
}

revert_patch() {
  need_root "$@"
  find_conf
  local last
  last=$(ls -1t ${BACKUP_DIR}/roceos.conf.bak-transproxy-* ${BACKUP_DIR}/roceos.conf.bak-20261214 2>/dev/null | head -n 1)
  if [ -z "$last" ]; then
    c_err "找不到备份文件，无法自动回滚"
    exit 1
  fi
  cp -a "$CONF" "${BACKUP_DIR}/roceos.conf.before-revert-${STAMP}"
  cp -a "$last" "$CONF"
  c_ok "已用 $last 覆盖当前配置"
  reload_nginx || exit 1
}

check_status() {
  find_conf
  if grep -q "$MARKER" "$CONF"; then
    c_ok "配置层面：已打补丁"
  else
    c_warn "配置层面：未打补丁"
  fi
  echo "--- 接口实测（需带 token 才是准的，401 属正常）---"
  curl -s -o /dev/null -w "HTTP %{http_code}\n" "http://127.0.0.1/api/v1/router/proxy/feature-check"
}

verify() {
  local user="${1:-root}" pass="${2:-}"
  if [ -z "$pass" ]; then
    c_warn "未提供密码，跳过登录验证"
    return 0
  fi
  local token
  token=$(curl -s -X POST "http://127.0.0.1/api/v1/auth/login" \
      -H "Content-Type: application/json" \
      -d "{\"username\":\"${user}\",\"password\":\"${pass}\"}" \
      | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p')
  if [ -z "$token" ]; then
    c_err "登录失败，无法验证"
    return 1
  fi
  local body
  body=$(curl -s -H "Authorization: Bearer ${token}" "http://127.0.0.1/api/v1/router/proxy/feature-check")
  echo "feature-check -> ${body}"
  case "$body" in
    *'"enabled":true'*) c_ok "验证通过：透明代理入口会显示" ;;
    *) c_err "验证未通过，入口仍会被隐藏" ; return 1 ;;
  esac
}

case "${1:-}" in
  --check)  check_status ;;
  --revert) revert_patch "$@" ;;
  --verify)
    apply_patch "$@" || exit 1
    verify "${2:-root}" "${3:-}" || exit 1
    ;;
  ""|--apply) apply_patch "$@" || exit 1 ;;
  *) echo "用法：bash $0 [--check|--revert|--verify <用户名> <密码>]"; exit 1 ;;
esac

echo
echo "提示：应用后浏览器普通刷新（F5）即可；若「路由管理」窗口一直开着，关掉重开一次。"
