#!/usr/bin/env bash
# =============================================================================
# sub2api 代理链路 · A 机器安装脚本（总入口 + frps）
# =============================================================================
# 作用：A 是对 sub2api 暴露的入口，同时运行 frps 作为隧道服务端。
#
# 用法：
#   sudo bash install-a.sh                       # 交互式
#   sudo bash install-a.sh \
#     --a-bind 10.0.0.5 --port-c 18080 --port-d 18081 \
#     --auth-user auser --auth-pass 'A端密码' \
#     --b-host 172.16.0.9 --b-port-c 12080 --b-port-d 12081 \
#     --b-user buser --b-pass 'B端密码'
#
# 前置：B 机器已用 install-b.sh 装好，并已配置 frpc 连到本机 frps。
# =============================================================================
set -euo pipefail

GOST_VERSION="${GOST_VERSION:-3.3.3}"
GOST_BIN="/usr/local/bin/gost"
CONF_DIR="/etc/gost"
CONF_FILE="${CONF_DIR}/gost.yml"

FRP_VERSION="${FRP_VERSION:-0.62.1}"
FRPS_CONF="/etc/frp/frps.toml"
FRPC_CONF="/etc/frp/frpc.toml"

# ---- 默认值 ----
A_BIND=""                 # 对 sub2api 的监听地址，空=自动探测内网 IP
PORT_C="18080"
PORT_D="18081"
AUTH_USER="auser"
AUTH_PASS=""

B_HOST="127.0.0.1"        # B 的 frpc visitor 在本地回环
B_PORT_C="12080"
B_PORT_D="12081"
B_USER="buser"
B_PASS=""
B_SECRET_C=""             # 与 B 的 frpc 中 b-exit-c 的 secretKey 一致
B_SECRET_D=""             # 与 B 的 frpc 中 b-exit-d 的 secretKey 一致

FRPS_PORT="7000"
FRPS_TOKEN=""
ENABLE_FRPS="yes"

die() { echo "错误: $*" >&2; exit 1; }
info() { echo -e "\033[32m[+]\033[0m $*"; }
warn() { echo -e "\033[33m[!]\033[0m $*"; }

usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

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
    --b-secret-c) B_SECRET_C="$2"; shift 2 ;;
    --b-secret-d) B_SECRET_D="$2"; shift 2 ;;
    --frps-port)  FRPS_PORT="$2"; shift 2 ;;
    --frps-token) FRPS_TOKEN="$2"; shift 2 ;;
    --no-frps)    ENABLE_FRPS="no"; shift ;;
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
# 2. 安装 frp
# =============================================================================
install_frp() {
  if command -v frps >/dev/null 2>&1; then
    info "frp 已安装: $(frps -v 2>/dev/null || echo 未知版本)"; return
  fi
  info "安装 frp ${FRP_VERSION}..."
  local tmp; tmp="$(mktemp -d)"
  local url="https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/frp_${FRP_VERSION}_linux_${ARCH}.tar.gz"
  curl -fsSL --connect-timeout 15 -o "${tmp}/frp.tar.gz" "$url" \
    || die "frp 下载失败。可去 https://github.com/fatedier/frp/releases 查最新版本号后设置 FRP_VERSION=环境变量"
  tar xzf "${tmp}/frp.tar.gz" -C "$tmp"
  local dir; dir="$(find "$tmp" -maxdepth 1 -type d -name 'frp_*' | head -1)"
  install -m 0755 "${dir}/frps" /usr/local/bin/frps
  install -m 0755 "${dir}/frpc" /usr/local/bin/frpc
  rm -rf "$tmp"
  info "frp 安装完成: $(/usr/local/bin/frps -v)"
}

# =============================================================================
# 3. 补全参数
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
  if [ -z "$AUTH_PASS" ]; then
    AUTH_PASS="$(openssl rand -hex 16 2>/dev/null || head -c16 /dev/urandom | xxd -p)"
    warn "未指定 --auth-pass，已随机生成: ${AUTH_PASS}"
  fi
  if [ -z "$B_PASS" ]; then
    read -rsp "B 机器的 SOCKS5 密码（见 B 安装输出）: " B_PASS; echo
    [ -n "$B_PASS" ] || die "B_PASS 不能为空"
  fi
  if [ -z "$FRPS_TOKEN" ]; then
    FRPS_TOKEN="$(openssl rand -hex 16 2>/dev/null || head -c16 /dev/urandom | xxd -p)"
    warn "未指定 --frps-token，已随机生成: ${FRPS_TOKEN}"
    warn "B 的 frpc 配置需填入同样的 token"
  fi
}

# =============================================================================
# 4. 写 gost 配置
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
# 5. frps / frpc
# =============================================================================
setup_frp() {
  [ "$ENABLE_FRPS" = "yes" ] || { warn "跳过 frps（--no-frps）"; return; }
  info "写入 frps 配置 ${FRPS_CONF}"
  mkdir -p /etc/frp
  cat > "$FRPS_CONF" <<TOML
# sub2api 代理链路 · frps（A 机器）
bindAddr = "0.0.0.0"
bindPort = ${FRPS_PORT}

# token 认证，防止他人往本 frps 挂隧道
auth.method = "token"
auth.token = "${FRPS_TOKEN}"

transport.tcpMux = true
transport.maxPoolCount = 5

log.to = "console"
log.level = "info"
TOML
  chmod 600 "$FRPS_CONF"

  info "写入 frpc(visitor) 配置 ${FRPC_CONF}"
  cat > "$FRPC_CONF" <<TOML
# sub2api 代理链路 · A 机器 frpc visitor
serverAddr = "127.0.0.1"
serverPort = ${FRPS_PORT}
auth.method = "token"
auth.token = "${FRPS_TOKEN}"

[[visitors]]
name = "b-exit-c"
type = "stcp"
serverName = "b-exit-c"
secretKey = "${B_SECRET_C:-REPLACE_WITH_B_SECRET_C}"
bindAddr = "127.0.0.1"
bindPort = ${B_PORT_C}

[[visitors]]
name = "b-exit-d"
type = "stcp"
serverName = "b-exit-d"
secretKey = "${B_SECRET_D:-REPLACE_WITH_B_SECRET_D}"
bindAddr = "127.0.0.1"
bindPort = ${B_PORT_D}

log.to = "console"
log.level = "info"
TOML
  chmod 600 "$FRPC_CONF"

  cat > /etc/systemd/system/frps.service <<UNIT
[Unit]
Description=frp server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/frps -c ${FRPS_CONF}
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT

  cat > /etc/systemd/system/frpc.service <<UNIT
[Unit]
Description=frp client (visitor)
After=network-online.target frps.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/frpc -c ${FRPC_CONF}
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
UNIT

  systemctl daemon-reload
  systemctl enable frps frpc >/dev/null 2>&1
  systemctl restart frps
  sleep 1
  systemctl restart frpc
  sleep 1
  systemctl is-active --quiet frps || warn "frps 未运行，见 journalctl -u frps"
  systemctl is-active --quiet frpc || warn "frpc 未运行，见 journalctl -u frpc"
}

setup_gost_service() {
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
    die "gost 启动失败"
  }
}

# =============================================================================
# 6. 自检
# =============================================================================
self_check() {
  echo
  info "监听状态:"
  ss -tlnp 2>/dev/null | grep -E ":(${PORT_C}|${PORT_D}|${B_PORT_C}|${B_PORT_D}|${FRPS_PORT})\b" || warn "未找到监听端口"

  echo
  info "B 的 visitor 端口是否就绪:"
  for p in "${B_PORT_C}" "${B_PORT_D}"; do
    if (exec 3<>"/dev/tcp/127.0.0.1/${p}") 2>/dev/null; then
      echo "  127.0.0.1:${p} 可连接"
      exec 3<&- 3>&-
    else
      warn "  127.0.0.1:${p} 不可连接 —— 检查 frpc 的 secretKey 是否与 B 一致"
    fi
  done

  echo
  info "经 A 入口测试（到 sub2api 的地址）:"
  curl -x "socks5h://${AUTH_USER}:${AUTH_PASS}@127.0.0.1:${PORT_C}" \
    -sS --connect-timeout 8 -m 20 https://ipinfo.io/ip 2>/dev/null \
    && echo "  ← 出口 C 的 IP" || warn "  出口 C 测试失败"
  curl -x "socks5h://${AUTH_USER}:${AUTH_PASS}@127.0.0.1:${PORT_D}" \
    -sS --connect-timeout 8 -m 20 https://ipinfo.io/ip 2>/dev/null \
    && echo "  ← 出口 D 的 IP" || warn "  出口 D 测试失败"
  echo
}

# =============================================================================
# main
# =============================================================================
info "=== sub2api 代理链路 · A 总入口 ==="
prompt_missing
install_gost
[ "$ENABLE_FRPS" = "yes" ] && install_frp
write_gost_config
setup_gost_service
setup_frp || true
setup_gost_service >/dev/null 2>&1 || true
self_check

cat <<EOF

$(echo -e "\033[32m=== A 机器安装完成 ===\033[0m")

对 sub2api 监听 : ${A_BIND}:${PORT_C} (→C)  /  ${A_BIND}:${PORT_D} (→D)
入口认证       : ${AUTH_USER} / ${AUTH_PASS}
frps 端口      : ${FRPS_PORT}
frps token     : ${FRPS_TOKEN}

$(echo -e "\033[33msub2api 里这样填:\033[0m")
  出口C: 协议 socks5h  主机 ${A_BIND}  端口 ${PORT_C}  用户 ${AUTH_USER}  密码 ${AUTH_PASS}
  出口D: 协议 socks5h  主机 ${A_BIND}  端口 ${PORT_D}  用户 ${AUTH_USER}  密码 ${AUTH_PASS}

$(echo -e "\033[33mB 机器的 frpc 需要这些值:\033[0m")
  serverAddr = "A的公网IP"
  serverPort = ${FRPS_PORT}
  auth.method = "token"
  auth.token = "${FRPS_TOKEN}"
  # secretKey 用 B 自己生成的，需同步到 ${FRPC_CONF} 的对应字段

$([ "$B_SECRET_C" = "" ] || [ "$B_SECRET_D" = "" ] && cat <<'WARNTXT'

  ⚠️  secretKey 尚未填写！请把 B 机器安装时输出的 secretKey 分别填入：
      /etc/frp/frpc.toml 中的 b-exit-c 和 b-exit-d（替换 REPLACE_WITH_* 占位符）
      然后执行：systemctl restart frpc
      也可以用 --b-secret-c / --b-secret-d 重新运行本脚本自动写入。
WARNTXT
)

$(echo -e "\033[33m防火墙（本机）:\033[0m")
  sudo ufw allow from B的IP to any port ${FRPS_PORT} proto tcp
  sudo ufw deny ${FRPS_PORT}/tcp
  # ${PORT_C}/${PORT_D} 绑在 ${A_BIND}，公网到不了，不需要放行
EOF