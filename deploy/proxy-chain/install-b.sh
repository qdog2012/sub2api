#!/usr/bin/env bash
# =============================================================================
# sub2api 代理链路 · B 机器安装脚本（中转节点，纯 gost）
# =============================================================================
# 作用：B 接收 A 直连转发来的请求，再转发给 C 或 D 两个出口。
#       不安装 frp，监听在 0.0.0.0 供 A 直接连接。
#
# 用法：
#   sudo bash install-b.sh
#   # 或非交互传参：
#   sudo bash install-b.sh \
#     --addr 0.0.0.0 \
#     --c-host 1.2.3.4 --c-port 1080 --c-user cu --c-pass cp \
#     --d-host 5.6.7.8 --d-port 1080 --d-user du --d-pass dp \
#     --auth-user buser --auth-pass 'B端密码'
#
# 监听地址默认 0.0.0.0（A 需要能连进来）。
# 务必用防火墙限制只允许 A 的 IP 访问，或改用 --addr 内网IP。
# =============================================================================
set -euo pipefail

GOST_VERSION="${GOST_VERSION:-3.3.3}"
GOST_BIN="/usr/local/bin/gost"
CONF_DIR="/etc/gost"
CONF_FILE="${CONF_DIR}/gost.yml"

# ---- 默认值（可被参数覆盖）----
LISTEN_ADDR="0.0.0.0"
PORT_C="11080"
PORT_D="11081"
AUTH_USER="buser"
AUTH_PASS=""
C_HOST=""; C_PORT="1080"; C_USER=""; C_PASS=""; C_NOTLS="true"
D_HOST=""; D_PORT="1080"; D_USER=""; D_PASS=""; D_NOTLS="true"

die() { echo "错误: $*" >&2; exit 1; }
info() { echo -e "\033[32m[+]\033[0m $*"; }
warn() { echo -e "\033[33m[!]\033[0m $*"; }

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

# ---- 参数解析 ----
while [ $# -gt 0 ]; do
  case "$1" in
    --addr)       LISTEN_ADDR="$2"; shift 2 ;;
    --port-c)     PORT_C="$2"; shift 2 ;;
    --port-d)     PORT_D="$2"; shift 2 ;;
    --auth-user)  AUTH_USER="$2"; shift 2 ;;
    --auth-pass)  AUTH_PASS="$2"; shift 2 ;;
    --c-host)     C_HOST="$2"; shift 2 ;;
    --c-port)     C_PORT="$2"; shift 2 ;;
    --c-user)     C_USER="$2"; shift 2 ;;
    --c-pass)     C_PASS="$2"; shift 2 ;;
    --d-host)     D_HOST="$2"; shift 2 ;;
    --d-port)     D_PORT="$2"; shift 2 ;;
    --d-user)     D_USER="$2"; shift 2 ;;
    --d-pass)     D_PASS="$2"; shift 2 ;;
    -h|--help)    usage ;;
    *) die "未知参数: $1（用 --help 查看用法）" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "请用 root 运行：sudo bash $0"

# ---- 架构检测 ----
case "$(uname -m)" in
  x86_64)  ARCH="amd64" ;;
  aarch64) ARCH="arm64" ;;
  armv7l)  ARCH="armv7" ;;
  *) die "不支持的架构: $(uname -m)" ;;
esac

# =============================================================================
# 1. 安装 gost
# =============================================================================
install_gost() {
  if [ -x "$GOST_BIN" ] && "$GOST_BIN" -V 2>/dev/null | grep -q "${GOST_VERSION}"; then
    info "gost ${GOST_VERSION} 已安装，跳过"
    return
  fi

  info "安装 gost ${GOST_VERSION} (${ARCH})..."
  local tmp; tmp="$(mktemp -d)"
  local base="https://github.com/go-gost/gost/releases/download/v${GOST_VERSION}"
  local pkg="gost_${GOST_VERSION}_linux_${ARCH}.tar.gz"

  # 优先用 deb（Debian/Ubuntu），省去手动部署
  if command -v dpkg >/dev/null 2>&1 && [ "$ARCH" = "amd64" ]; then
    if curl -fsSL --connect-timeout 15 -o "${tmp}/gost.deb" \
         "${base}/gost_${GOST_VERSION}_linux_${ARCH}.deb" 2>/dev/null; then
      dpkg -i "${tmp}/gost.deb" >/dev/null 2>&1 || true
      if [ -x "$GOST_BIN" ]; then
        info "通过 deb 包安装完成"
        rm -rf "$tmp"; return
      fi
    fi
    warn "deb 安装失败，回退到 tar.gz"
  fi

  local url="${base}/${pkg}"
  info "下载 ${url}"
  curl -fsSL --connect-timeout 15 -o "${tmp}/gost.tar.gz" "$url" \
    || die "下载失败。若在墙内，可设置代理: export https_proxy=http://ip:port"
  tar xzf "${tmp}/gost.tar.gz" -C "$tmp"
  install -m 0755 "$(find "$tmp" -maxdepth 2 -type f -name gost | head -1)" "$GOST_BIN"
  rm -rf "$tmp"
  info "gost 安装完成: $($GOST_BIN -V)"
}

# =============================================================================
# 2. 交互式补全必要参数
# =============================================================================
prompt_missing() {
  if [ -z "$AUTH_PASS" ]; then
    AUTH_PASS="$(openssl rand -hex 16 2>/dev/null || head -c16 /dev/urandom | xxd -p)"
    warn "未指定 --auth-pass，已随机生成: ${AUTH_PASS}"
  fi
  if [ -z "$C_HOST" ]; then
    read -rp "C 机器 IP: " C_HOST
    read -rp "C 的 SOCKS5 用户名: " C_USER
    read -rsp "C 的 SOCKS5 密码: " C_PASS; echo
  fi
  if [ -z "$D_HOST" ]; then
    read -rp "D 机器 IP: " D_HOST
    read -rp "D 的 SOCKS5 用户名: " D_USER
    read -rsp "D 的 SOCKS5 密码: " D_PASS; echo
  fi
  [ -n "$C_HOST" ] || die "C_HOST 不能为空"
  [ -n "$D_HOST" ] || die "D_HOST 不能为空"
}

# =============================================================================
# 3. 写配置
# =============================================================================
yaml_quote() { printf '%s' "$1" | sed "s/'/''/g"; }

write_config() {
  info "写入配置 ${CONF_FILE}"
  mkdir -p "$CONF_DIR"

  cat > "$CONF_FILE" <<YAML
# sub2api 代理链路 · B 中转节点
# 由 install-b.sh 生成于 $(date '+%Y-%m-%d %H:%M:%S')
services:
  - name: to-c
    addr: "${LISTEN_ADDR}:${PORT_C}"
    handler:
      type: socks5
      auth:
        username: '$(yaml_quote "$AUTH_USER")'
        password: '$(yaml_quote "$AUTH_PASS")'
      chain: chain-c
    listener:
      type: tcp

  - name: to-d
    addr: "${LISTEN_ADDR}:${PORT_D}"
    handler:
      type: socks5
      auth:
        username: '$(yaml_quote "$AUTH_USER")'
        password: '$(yaml_quote "$AUTH_PASS")'
      chain: chain-d
    listener:
      type: tcp

chains:
  - name: chain-c
    hops:
      - name: hop-c
        nodes:
          - name: node-c
            addr: "${C_HOST}:${C_PORT}"
            connector:
              type: socks5
              auth:
                username: '$(yaml_quote "$C_USER")'
                password: '$(yaml_quote "$C_PASS")'
              metadata:
                notls: ${C_NOTLS}
            dialer:
              type: tcp

  - name: chain-d
    hops:
      - name: hop-d
        nodes:
          - name: node-d
            addr: "${D_HOST}:${D_PORT}"
            connector:
              type: socks5
              auth:
                username: '$(yaml_quote "$D_USER")'
                password: '$(yaml_quote "$D_PASS")'
              metadata:
                notls: ${D_NOTLS}
            dialer:
              type: tcp

log:
  level: info
  format: text
  output: stdout
YAML

  chmod 600 "$CONF_FILE"
}

# =============================================================================
# 4. systemd
# =============================================================================
setup_systemd() {
  info "配置 systemd 服务"
  cat > /etc/systemd/system/gost.service <<'UNIT'
[Unit]
Description=GOST Proxy Relay
Documentation=https://gost.run
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/gost -C /etc/gost/gost.yml
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

# 基础加固
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable gost >/dev/null 2>&1
  systemctl restart gost
  sleep 1
  systemctl is-active --quiet gost || {
    journalctl -u gost -n 30 --no-pager
    die "gost 启动失败，见上方日志"
  }
}

# =============================================================================
# 5. 自检
# =============================================================================
self_check() {
  echo
  info "监听状态:"
  ss -tlnp 2>/dev/null | grep -E ":(${PORT_C}|${PORT_D})\b" || warn "未找到监听端口"

  echo
  info "测试 B -> C ..."
  if curl -x "socks5h://${C_USER}:${C_PASS}@${C_HOST}:${C_PORT}" \
       -sS --connect-timeout 8 -m 15 https://ipinfo.io/ip 2>/dev/null; then
    :
  else
    warn "B -> C 直连失败，检查 C 的 IP/端口/凭据，或 C 未启动"
  fi

  echo
  info "测试 B -> D ..."
  if curl -x "socks5h://${D_USER}:${D_PASS}@${D_HOST}:${D_PORT}" \
       -sS --connect-timeout 8 -m 15 https://ipinfo.io/ip 2>/dev/null; then
    :
  else
    warn "B -> D 直连失败"
  fi

  echo
  info "测试经本地 gost 转发到 C (${PORT_C}) ..."
  curl -x "socks5h://${AUTH_USER}:${AUTH_PASS}@127.0.0.1:${PORT_C}" \
    -sS --connect-timeout 8 -m 15 https://ipinfo.io/ip 2>/dev/null \
    || warn "本地中转测试失败"

  echo
  info "测试经本地 gost 转发到 D (${PORT_D}) ..."
  curl -x "socks5h://${AUTH_USER}:${AUTH_PASS}@127.0.0.1:${PORT_D}" \
    -sS --connect-timeout 8 -m 15 https://ipinfo.io/ip 2>/dev/null \
    || warn "本地中转测试失败"
  echo
}

# =============================================================================
# main
# =============================================================================
info "=== sub2api 代理链路 · B 中转节点 ==="
prompt_missing
install_gost
write_config
setup_systemd
self_check

PUBLIC_IP="$(curl -sS --connect-timeout 5 -m 10 https://ipinfo.io/ip 2>/dev/null || echo '获取失败')"

cat <<EOF

$(echo -e "\033[32m=== B 机器安装完成 ===\033[0m")

监听地址   : ${LISTEN_ADDR}:${PORT_C} (→C)  /  ${LISTEN_ADDR}:${PORT_D} (→D)
认证账号   : ${AUTH_USER}
认证密码   : ${AUTH_PASS}
本机公网IP : ${PUBLIC_IP}
配置文件   : ${CONF_FILE}

$(echo -e "\033[33m在 A 机器的脚本里这样填:\033[0m")
  --b-host ${PUBLIC_IP} --b-port-c ${PORT_C} --b-port-d ${PORT_D} \
  --b-user ${AUTH_USER} --b-pass '${AUTH_PASS}'

$(echo -e "\033[33m务必限制来源 IP（只允许 A 访问）:\033[0m")
  sudo ufw allow from A的IP to any port ${PORT_C} proto tcp
  sudo ufw allow from A的IP to any port ${PORT_D} proto tcp
  sudo ufw deny ${PORT_C}/tcp
  sudo ufw deny ${PORT_D}/tcp

$(echo -e "\033[33m如果 A 和 B 在同一内网，用 --addr 内网IP 重跑本脚本更安全。\033[0m")
EOF