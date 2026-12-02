#!/usr/bin/env bash
# =============================================================================
# sub2api 代理链路 · C/D 出口节点安装脚本
# =============================================================================
# 作用：作为最终出口代理，B 转发过来的请求从这里出网。
#       C 和 D 用同一个脚本安装，通过参数区分端口和凭据。
#
# 用法：
#   sudo bash install-exit.sh                      # 交互式
#   sudo bash install-exit.sh --port 1080 --user cu --pass 'cp'
#
# 安装完成后，在 B 上的配置里填本机的 IP 和这里设的端口/账号密码。
# =============================================================================
set -euo pipefail

GOST_VERSION="${GOST_VERSION:-3.3.3}"
GOST_BIN="/usr/local/bin/gost"
CONF_DIR="/etc/gost"
CONF_FILE="${CONF_DIR}/gost.yml"

LISTEN_ADDR="${LISTEN_ADDR:-}"     # 空 = 自动选择
PORT="1080"
AUTH_USER=""
AUTH_PASS=""
UDP_ENABLE="true"

die() { echo "错误: $*" >&2; exit 1; }
info() { echo -e "\033[32m[+]\033[0m $*"; }
warn() { echo -e "\033[33m[!]\033[0m $*"; }

usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --addr) LISTEN_ADDR="$2"; shift 2 ;;
    --port) PORT="$2"; shift 2 ;;
    --user) AUTH_USER="$2"; shift 2 ;;
    --pass) AUTH_PASS="$2"; shift 2 ;;
    --no-udp) UDP_ENABLE="false"; shift ;;
    -h|--help) usage ;;
    *) die "未知参数: $1（用 --help 查看用法）" ;;
  esac
done

[ "$(id -u)" -eq 0 ] || die "请用 root 运行：sudo bash $0"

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

  if command -v dpkg >/dev/null 2>&1 && [ "$ARCH" = "amd64" ]; then
    if curl -fsSL --connect-timeout 15 -o "${tmp}/gost.deb" \
         "${base}/gost_${GOST_VERSION}_linux_${ARCH}.deb" 2>/dev/null; then
      dpkg -i "${tmp}/gost.deb" >/dev/null 2>&1 || true
      if [ -x "$GOST_BIN" ]; then
        info "通过 deb 包安装完成"; rm -rf "$tmp"; return
      fi
    fi
    warn "deb 安装失败，回退到 tar.gz"
  fi

  curl -fsSL --connect-timeout 15 -o "${tmp}/gost.tar.gz" \
    "${base}/gost_${GOST_VERSION}_linux_${ARCH}.tar.gz" \
    || die "下载失败。若在墙内，可设置代理: export https_proxy=http://ip:port"
  tar xzf "${tmp}/gost.tar.gz" -C "$tmp"
  install -m 0755 "$(find "$tmp" -maxdepth 2 -type f -name gost | head -1)" "$GOST_BIN"
  rm -rf "$tmp"
  info "gost 安装完成: $($GOST_BIN -V)"
}

# =============================================================================
# 2. 补全参数
# =============================================================================
prompt_missing() {
  [ -n "$AUTH_USER" ] || read -rp "本机 SOCKS5 用户名: " AUTH_USER
  if [ -z "$AUTH_PASS" ]; then
    read -rsp "本机 SOCKS5 密码（留空自动生成）: " AUTH_PASS; echo
    if [ -z "$AUTH_PASS" ]; then
      AUTH_PASS="$(openssl rand -hex 16 2>/dev/null || head -c16 /dev/urandom | xxd -p)"
      warn "已随机生成密码: ${AUTH_PASS}"
    fi
  fi
  [ -n "$AUTH_USER" ] || die "用户名不能为空"

  # 未指定监听地址时：有公网则监听全部，否则监听内网
  if [ -z "$LISTEN_ADDR" ]; then
    if ip -4 route get 1.1.1.1 >/dev/null 2>&1; then
      local ip; ip="$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -1)"
      if [ -n "$ip" ] && ! echo "$ip" | grep -qE '^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.)'; then
        LISTEN_ADDR="0.0.0.0"
        warn "检测到公网 IP (${ip})，监听 0.0.0.0"
        warn "务必用防火墙限制只允许 B 的 IP 访问 ${PORT} 端口！"
      else
        LISTEN_ADDR="0.0.0.0"
        info "监听 0.0.0.0（内网地址 ${ip:-未知}）"
      fi
    else
      LISTEN_ADDR="0.0.0.0"
    fi
  fi
}

# =============================================================================
# 3. 写配置
# =============================================================================
yaml_quote() { printf '%s' "$1" | sed "s/'/''/g"; }

write_config() {
  info "写入配置 ${CONF_FILE}"
  mkdir -p "$CONF_DIR"
  cat > "$CONF_FILE" <<YAML
# sub2api 代理链路 · 出口节点
# 由 install-exit.sh 生成于 $(date '+%Y-%m-%d %H:%M:%S')
services:
  - name: socks5-exit
    addr: "${LISTEN_ADDR}:${PORT}"
    handler:
      type: socks5
      auth:
        username: '$(yaml_quote "$AUTH_USER")'
        password: '$(yaml_quote "$AUTH_PASS")'
      metadata:
        udp: ${UDP_ENABLE}
    listener:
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
Description=GOST Proxy Exit Node
Documentation=https://gost.run
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/gost -C /etc/gost/gost.yml
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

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
  ss -tlnp 2>/dev/null | grep ":${PORT}\b" || warn "未找到监听端口 ${PORT}"

  echo
  info "本机出口 IP:"
  curl -sS --connect-timeout 8 -m 15 https://ipinfo.io/ip 2>/dev/null || warn "无法获取"

  echo
  info "经本机代理测试:"
  curl -x "socks5h://${AUTH_USER}:${AUTH_PASS}@127.0.0.1:${PORT}" \
    -sS --connect-timeout 8 -m 15 https://ipinfo.io/ip 2>/dev/null \
    || warn "代理测试失败，检查账号密码"

  echo
  info "访问 Anthropic 测试:"
  curl -x "socks5h://${AUTH_USER}:${AUTH_PASS}@127.0.0.1:${PORT}" \
    -sS -o /dev/null -w "HTTP %{http_code}  %{time_total}s\n" \
    --connect-timeout 8 -m 20 https://api.anthropic.com/v1/messages 2>/dev/null \
    || warn "无法访问 api.anthropic.com"
}

# =============================================================================
# main
# =============================================================================
info "=== sub2api 代理链路 · 出口节点 ==="
prompt_missing
install_gost
write_config
setup_systemd
self_check

PUBLIC_IP="$(curl -sS --connect-timeout 5 -m 10 https://ipinfo.io/ip 2>/dev/null || echo '获取失败')"

cat <<EOF

$(echo -e "\033[32m=== 出口节点安装完成 ===\033[0m")

监听地址   : ${LISTEN_ADDR}:${PORT}
用户名     : ${AUTH_USER}
密码       : ${AUTH_PASS}
本机公网IP : ${PUBLIC_IP}
配置文件   : ${CONF_FILE}

$(echo -e "\033[33m把这个信息填到 B 机器的配置里:\033[0m")
  --c-host ${PUBLIC_IP} --c-port ${PORT} --c-user ${AUTH_USER} --c-pass '${AUTH_PASS}'

$(echo -e "\033[33m防火墙建议（只允许 B 访问）:\033[0m")
  sudo ufw allow from B的IP to any port ${PORT} proto tcp
  sudo ufw deny ${PORT}/tcp
EOF