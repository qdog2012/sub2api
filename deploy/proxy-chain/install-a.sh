#!/usr/bin/env bash
# =============================================================================
# sub2api 代理链路 · A 机器安装脚本（总入口，纯 gost）
# =============================================================================
# 作用：A 是对 sub2api 暴露的入口，把请求直连转发给 B。
#       不安装 frp，A 直接通过 TCP 连接 B 的 gost 端口。
#
# 用法：
#   sudo bash install-a.sh                                  # 交互式
#   sudo bash install-a.sh \
#     --a-bind 10.0.0.5 --port-c 18080 --port-d 18081 \
#     --auth-user auser --auth-pass 'A端密码' \
#     --b-host 1.2.3.4 --b-port-c 11080 --b-port-d 11081 \
#     --b-user buser --b-pass 'B端密码'
#
# 前置：B 机器已用 install-b.sh 装好，且 B 的 gost 监听在 0.0.0.0（或 A 可达的网卡）。
# =============================================================================
set -euo pipefail

GOST_VERSION="${GOST_VERSION:-3.3.3}"
GOST_BIN="/usr/local/bin/gost"
CONF_DIR="/etc/gost"
CONF_FILE="${CONF_DIR}/gost.yml"

# ---- 默认值 ----
A_BIND=""                 # 对 sub2api 的监听地址，空=自动探测内网 IP
PORT_C="18080"
PORT_D="18081"
AUTH_USER="auser"
AUTH_PASS=""

B_HOST=""                 # B 的 IP（必填）
B_PORT_C="11080"
B_PORT_D="11081"
B_USER="buser"
B_PASS=""

die() { echo "错误: $*" >&2; exit 1; }
info() { echo -e "\033[32m[+]\033[0m $*"; }
warn() { echo -e "\033[33m[!]\033[0m $*"; }

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --a-bind)     A_BIND="$2"; shift 2 ;;
    --port-c)     PORT_C="$2"; shift 2 ;;
    --port-d)     PORT_D="$2"; shift 2 ;;
    --auth-user)  AUTH_USER="$2"; shift 2 ;;
    --auth-pass)  AUTH_PASS="$2"; shift 2 ;;
    --b-host)     B_HOST="$2"; shift 2 ;;
    --b-port-c)   B_PORT_C="$2"; shift 2 ;;
    --b-port-d)   B_PORT_D="$2"; shift 2 ;;
    --b-user)     B_USER="$2"; shift 2 ;;
    --b-pass)     B_PASS="$2"; shift 2 ;;
    -h|--help)    usage ;;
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
    info "gost ${GOST_VERSION} 已安装，跳过"; return
  fi
  info "安装 gost ${GOST_VERSION} (${ARCH})..."
  local tmp; tmp="$(mktemp -d)"
  local base="https://github.com/go-gost/gost/releases/download/v${GOST_VERSION}"

  if command -v dpkg >/dev/null 2>&1 && [ "$ARCH" = "amd64" ]; then
    if curl -fsSL --connect-timeout 15 -o "${tmp}/gost.deb" \
         "${base}/gost_${GOST_VERSION}_linux_${ARCH}.deb" 2>/dev/null; then
      dpkg -i "${tmp}/gost.deb" >/dev/null 2>&1 || true
      if [ -x "$GOST_BIN" ]; then info "通过 deb 包安装完成"; rm -rf "$tmp"; return; fi
    fi
    warn "deb 安装失败，回退 tar.gz"
  fi

  curl -fsSL --connect-timeout 15 -o "${tmp}/gost.tar.gz" \
    "${base}/gost_${GOST_VERSION}_linux_${ARCH}.tar.gz" \
    || die "下载失败。若在墙内: export https_proxy=http://ip:port"
  tar xzf "${tmp}/gost.tar.gz" -C "$tmp"
  install -m 0755 "$(find "$tmp" -maxdepth 2 -type f -name gost | head -1)" "$GOST_BIN"
  rm -rf "$tmp"
  info "gost 安装完成: $($GOST_BIN -V)"
}

# =============================================================================
# 2. 补全参数
# =============================================================================
detect_internal_ip() {
  ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -1
}

prompt_missing() {
  if [ -z "$A_BIND" ]; then
    local ip; ip="$(detect_internal_ip)"
    A_BIND="${ip:-127.0.0.1}"
    info "对 sub2api 监听地址: ${A_BIND}"
  fi
  [ -n "$B_HOST" ] || read -rp "B 机器 IP: " B_HOST
  [ -n "$B_HOST" ] || die "B_HOST 不能为空"
  [ -n "$B_PASS" ] || { read -rsp "B 机器 SOCKS5 密码: " B_PASS; echo; }
  [ -n "$B_PASS" ] || die "B_PASS 不能为空"
  if [ -z "$AUTH_PASS" ]; then
    AUTH_PASS="$(openssl rand -hex 16 2>/dev/null || head -c16 /dev/urandom | xxd -p)"
    warn "未指定 --auth-pass，已随机生成: ${AUTH_PASS}"
  fi
}

# =============================================================================
# 3. 写配置
# =============================================================================
yaml_quote() { printf '%s' "$1" | sed "s/'/''/g"; }

write_gost_config() {
  info "写入 gost 配置 ${CONF_FILE}"
  mkdir -p "$CONF_DIR"
  cat > "$CONF_FILE" <<YAML
# sub2api 代理链路 · A 总入口
# 由 install-a.sh 生成于 $(date '+%Y-%m-%d %H:%M:%S')
services:
  - name: entry-c
    addr: "${A_BIND}:${PORT_C}"
    handler:
      type: socks5
      auth:
        username: '$(yaml_quote "$AUTH_USER")'
        password: '$(yaml_quote "$AUTH_PASS")'
      chain: chain-c
    listener:
      type: tcp

  - name: entry-d
    addr: "${A_BIND}:${PORT_D}"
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
      - name: hop-b-c
        nodes:
          - name: node-b-c
            addr: "${B_HOST}:${B_PORT_C}"
            connector:
              type: socks5
              auth:
                username: '$(yaml_quote "$B_USER")'
                password: '$(yaml_quote "$B_PASS")'
            dialer:
              type: tcp

  - name: chain-d
    hops:
      - name: hop-b-d
        nodes:
          - name: node-b-d
            addr: "${B_HOST}:${B_PORT_D}"
            connector:
              type: socks5
              auth:
                username: '$(yaml_quote "$B_USER")'
                password: '$(yaml_quote "$B_PASS")'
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
  info "配置 gost systemd 服务"
  cat > /etc/systemd/system/gost.service <<'UNIT'
[Unit]
Description=GOST Proxy Entry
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
  ss -tlnp 2>/dev/null | grep -E ":(${PORT_C}|${PORT_D})\b" || warn "未找到监听端口"

  echo
  info "测试 A -> B (${B_HOST}:${B_PORT_C}) ..."
  curl -x "socks5h://${B_USER}:${B_PASS}@${B_HOST}:${B_PORT_C}" \
    -sS --connect-timeout 8 -m 15 https://ipinfo.io/ip 2>/dev/null \
    && echo "  ← 出口 C 的 IP" \
    || warn "  A -> B 不通，检查 B 的 IP/端口/凭据，以及 B 的 gost 是否监听 0.0.0.0"

  echo
  info "测试 A -> B (${B_HOST}:${B_PORT_D}) ..."
  curl -x "socks5h://${B_USER}:${B_PASS}@${B_HOST}:${B_PORT_D}" \
    -sS --connect-timeout 8 -m 15 https://ipinfo.io/ip 2>/dev/null \
    && echo "  ← 出口 D 的 IP" \
    || warn "  A -> B 不通"

  echo
  info "测试经 A 入口 (${PORT_C}) ..."
  curl -x "socks5h://${AUTH_USER}:${AUTH_PASS}@127.0.0.1:${PORT_C}" \
    -sS --connect-timeout 8 -m 20 https://ipinfo.io/ip 2>/dev/null \
    || warn "  A 入口测试失败"

  echo
  info "测试经 A 入口 (${PORT_D}) ..."
  curl -x "socks5h://${AUTH_USER}:${AUTH_PASS}@127.0.0.1:${PORT_D}" \
    -sS --connect-timeout 8 -m 20 https://ipinfo.io/ip 2>/dev/null \
    || warn "  A 入口测试失败"
  echo
}

# =============================================================================
# main
# =============================================================================
info "=== sub2api 代理链路 · A 总入口（纯 gost）==="
prompt_missing
install_gost
write_gost_config
setup_systemd
self_check

cat <<EOF

$(echo -e "\033[32m=== A 机器安装完成 ===\033[0m")

对 sub2api 监听 : ${A_BIND}:${PORT_C} (→C)  /  ${A_BIND}:${PORT_D} (→D)
入口认证       : ${AUTH_USER} / ${AUTH_PASS}
上游 B         : ${B_HOST}:${B_PORT_C} / ${B_PORT_D}
配置文件       : ${CONF_FILE}

$(echo -e "\033[33msub2api 里这样填:\033[0m")
  出口C: 协议 socks5h  主机 ${A_BIND}  端口 ${PORT_C}  用户 ${AUTH_USER}  密码 ${AUTH_PASS}
  出口D: 协议 socks5h  主机 ${A_BIND}  端口 ${PORT_D}  用户 ${AUTH_USER}  密码 ${AUTH_PASS}

$(echo -e "\033[33m注意:\033[0m")
  · ${PORT_C}/${PORT_D} 绑在 ${A_BIND}，若为内网地址则公网不可达
  · B 的 gost 必须监听 0.0.0.0 或 A 可达的网卡，否则 A 连不上
  · 如果 A 到 B 需要加密，两端都是 gost，默认已启用协商加密
EOF