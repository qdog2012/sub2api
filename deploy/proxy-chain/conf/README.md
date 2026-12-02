# sub2api 代理链路 · 配置文件版部署

纯 gost 方案，不需要 frp。把配置文件复制到服务器即可。

## 文件说明

| 文件 | 目标路径 | 部署到 |
|---|---|---|
| `a-gost.yml` | `/etc/gost/gost.yml` | A 机器 |
| `b-gost.yml` | `/etc/gost/gost.yml` | B 机器 |
| `exit-gost.yml` | `/etc/gost/gost.yml` | C 和 D 机器 |
| `gost.service` | `/etc/systemd/system/gost.service` | 所有机器 |

## 链路

```
sub2api
   │
   ▼
A:18080 ──chain──► B:11080 ──chain──► C:1080 ──► 目标网站
A:18081 ──chain──► B:11081 ──chain──► D:1080 ──► 目标网站
```

三层认证彼此隔离：

- `auser/...` — sub2api 连 A
- `buser/...` — A 连 B
- `cu/...` `du/...` — B 连 C/D

## 一、安装 gost（每台机器都做）

```bash
# 下载最新版（注意架构，ARM 用 arm64）
VERSION=3.3.3
cd /tmp
curl -fsSL -O "https://github.com/go-gost/gost/releases/download/v${VERSION}/gost_${VERSION}_linux_amd64.deb"
sudo dpkg -i "gost_${VERSION}_linux_amd64.deb"

# 验证
gost -V
```

如果 dpkg 失败，用 tar.gz：

```bash
curl -fsSL -O "https://github.com/go-gost/gost/releases/download/v${VERSION}/gost_${VERSION}_linux_amd64.tar.gz"
tar xzf "gost_${VERSION}_linux_amd64.tar.gz"
sudo install -m 0755 gost /usr/local/bin/gost
```

## 二、部署顺序

**先 C/D，再 B，最后 A** —— 后面的配置要填前面的 IP 和密码。

### 1. C 和 D

```bash
sudo mkdir -p /etc/gost
sudo cp exit-gost.yml /etc/gost/gost.yml
sudo chmod 600 /etc/gost/gost.yml
```

编辑 `/etc/gost/gost.yml`：

- **C 机器**：`username: 'cu'`，`password: '你的C密码'`
- **D 机器**：`username: 'du'`，`password: '你的D密码'`（**必须与 C 不同**）

生成强密码：

```bash
openssl rand -hex 16
```

### 2. B

```bash
sudo mkdir -p /etc/gost
sudo cp b-gost.yml /etc/gost/gost.yml
sudo chmod 600 /etc/gost/gost.yml
```

编辑，把 `<C的IP>` `<D的IP>` 和对应密码填进去：

```yaml
addr: "C的IP:1080"          # 两处
username: 'cu'              # 与 C 一致
password: '你的C密码'

addr: "D的IP:1080"
username: 'du'
password: '你的D密码'
```

同时设置 `handler.auth.password`（A 连 B 用），例如 `buser / B的密码`。

### 3. A

```bash
sudo mkdir -p /etc/gost
sudo cp a-gost.yml /etc/gost/gost.yml
sudo chmod 600 /etc/gost/gost.yml
```

编辑两处 `addr`：

```yaml
addr: "B的IP:11080"
addr: "B的IP:11081"
```

以及 `connector.auth`（与 B 的 `handler.auth` 一致）和 `handler.auth`（sub2api 用的）。

## 三、启动服务

每台机器（A/B/C/D）都执行：

```bash
sudo cp gost.service /etc/systemd/system/gost.service
sudo systemctl daemon-reload
sudo systemctl enable --now gost
sudo systemctl status gost

# 看日志
sudo journalctl -u gost -f
```

检查配置语法（启动前建议先跑）：

```bash
gost -C /etc/gost/gost.yml -O yaml > /dev/null && echo "配置正确"
```

## 四、逐段验证

按顺序测，出错能定位到具体一段。

### C 和 D 上

```bash
# 各自验证
curl -x socks5h://cu:C密码@127.0.0.1:1080 -sS https://ipinfo.io/ip
curl -x socks5h://du:D密码@127.0.0.1:1080 -sS https://ipinfo.io/ip
```

### B 上

```bash
# B -> C/D 直连
curl -x socks5h://cu:C密码@C的IP:1080 -sS https://ipinfo.io/ip
curl -x socks5h://du:D密码@D的IP:1080 -sS https://ipinfo.io/ip

# 经 B 自己的 gost 转发 —— 关键：两个 IP 必须不同
curl -x socks5h://buser:B密码@127.0.0.1:11080 -sS https://ipinfo.io/ip
curl -x socks5h://buser:B密码@127.0.0.1:11081 -sS https://ipinfo.io/ip
```

**这一步最重要**：如果两个 IP 相同，说明 `chain-c` 和 `chain-d` 的 `addr` 写重复了。

### A 上

```bash
# A -> B
curl -x socks5h://buser:B密码@B的IP:11080 -sS https://ipinfo.io/ip

# 经 A 入口
curl -x socks5h://auser:A密码@127.0.0.1:18080 -sS https://ipinfo.io/ip
curl -x socks5h://auser:A密码@127.0.0.1:18081 -sS https://ipinfo.io/ip
```

### sub2api 机器上

```bash
# 全链路
curl -x socks5h://auser:A密码@A的IP:18080 -sS https://ipinfo.io/ip
curl -x socks5h://auser:A密码@A的IP:18081 -sS https://ipinfo.io/ip

# 顺便测 Anthropic 连通性
curl -x socks5h://auser:A密码@A的IP:18080 -sS -o /dev/null -w "%{http_code}\n" \
  https://api.anthropic.com/v1/messages
```

## 五、sub2api 配置

后台 **Proxies** 页面建两条：

| 名称 | 协议 | 主机 | 端口 | 用户名 | 密码 |
|---|---|---|---|---|---|
| 出口C | `socks5h` | A 的 IP | 18080 | auser | A密码 |
| 出口D | `socks5h` | A 的 IP | 18081 | auser | A密码 |

然后在 **Accounts** 页面把不同上游账号绑定到这两个代理。

> 用 `socks5h` 而不是 `socks5`，让代理端解析 DNS，避免 sub2api 所在机器的 DNS 问题。

## 六、防火墙

### A

```bash
# 对 sub2api 开放（如果 A 和 sub2api 同内网，用内网 IP 监听则不需要）
sudo ufw allow from sub2api的IP to any port 18080 proto tcp
sudo ufw allow from sub2api的IP to any port 18081 proto tcp
sudo ufw deny 18080/tcp
sudo ufw deny 18081/tcp
```

### B

```bash
# 只允许 A 访问
sudo ufw allow from A的IP to any port 11080 proto tcp
sudo ufw allow from A的IP to any port 11081 proto tcp
sudo ufw deny 11080/tcp
sudo ufw deny 11081/tcp
```

### C 和 D

```bash
# 只允许 B 访问
sudo ufw allow from B的IP to any port 1080 proto tcp
sudo ufw deny 1080/tcp
```

### 更安全的做法

如果 A、B 在同一内网，直接改配置文件里的 `addr` 为内网 IP，端口不出公网：

```yaml
addr: "192.168.1.10:11080"
```

## 七、关于 notls

`b-gost.yml` 里 C/D 的 `connector.metadata.notls: true`。

| C/D 是什么 | notls 设置 |
|---|---|
| 3proxy / dante / ssh -D 等标准 SOCKS5 | `true`（必须） |
| 也是 gost | `false`（可启用协商加密，更快更安全） |

**设错的表现**：`认证失败` 或协议错误，gost 日志里能看到。

如果 C/D 也是用 `exit-gost.yml` 装的，把 B 配置里的两处改成 `notls: false`，然后：

```bash
sudo systemctl restart gost
```

## 八、常见问题

| 现象 | 原因 | 解决 |
|---|---|---|
| A 连 B 超时 | B 防火墙 / 监听地址 | B 上 `ss -tlnp \| grep 110`，确认是 `0.0.0.0` 不是 `127.0.0.1` |
| `认证失败` | notls 设置错，或密码不一致 | 对照两端配置 |
| 两个端口出口 IP 相同 | chain 的 addr 写重了 | 检查 `chain-c` / `chain-d` |
| gost 启动失败 | YAML 语法 | `gost -C ... -O yaml` 验证 |
| 能连但很慢 | B→C 或 B→D 链路差 | 在 B 上测各段延迟 |

### 看日志定位

```bash
# gost 日志（各机器分别看）
sudo journalctl -u gost -f

# 确认监听
ss -tlnp | grep -E '1080|11080|11081|18080|18081'

# 测单段连通（不经代理，纯 TCP）
nc -zv B的IP 11080
```

## 九、更新配置

改完 `/etc/gost/gost.yml` 后：

```bash
# 先验证语法
gost -C /etc/gost/gost.yml -O yaml > /dev/null && echo OK

# 重启
sudo systemctl restart gost

# 确认活着
sudo systemctl is-active gost
```

gost 3.1.0+ 支持热加载，也可以不发重启：

```bash
sudo kill -HUP $(pgrep -f 'gost -C')
```