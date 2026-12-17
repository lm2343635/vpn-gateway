# vpn-gateway

把一台 Mac 变成 VPN 网关：Mac 上连着 VPN，再用 macOS 自带的「互联网共享」分出 Wi-Fi 或有线网络。所有连上来的设备都自动走 VPN，不用在设备上装任何东西。

## 适用哪些 VPN

只要 VPN 在 Mac 上创建虚拟网卡（utun），就可以用这个脚本：

- **Clash 系客户端**：例如 5UF VPN（已实测）、Clash Verge、FlClash、ClashX。需要开启 TUN 模式。脚本会自动识别，并把 DNS 交给客户端自带的 DNS。
- **其他 VPN**：例如 WireGuard、OpenVPN、sing-box、各种商业 VPN。脚本按「去往公网的路由走哪块 utun 网卡」来识别，DNS 转到公共 DNS（默认 1.1.1.1），这个查询本身也走 VPN。

以下情况不适用：

- 只提供系统代理（HTTP/SOCKS）、不创建虚拟网卡的模式，例如 Clash 系只开「System Proxy」。
- 只代理浏览器的插件。

除 5UF VPN 外，其他 VPN 还没有实测过。

## 一键安装

先满足两个前提：

1. **VPN 已连接**。Clash 系客户端的模式选 `TUN` 或 `System proxy+TUN`。
2. **互联网共享已开启**：系统设置 → 通用 → 共享 → 互联网共享。共享来源选接上级路由的网口（例如 Ethernet），共享给 Wi-Fi 或其他网口。

然后在这台 Mac 的终端里运行：

```bash
curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash
```

过程中会要求输入本机登录密码。安装完成后规则立即生效，并注册一个开机自启的系统服务。之后开机、VPN 重连、互联网共享开关，规则都会自动重新加载。

## 常用命令

安装后可以直接使用 `vpngw` 命令：

```bash
sudo vpngw status
```

```bash
sudo vpngw stop
```

```bash
sudo vpngw start
```

```bash
sudo vpngw uninstall
```

| 命令 | 作用 |
|---|---|
| `status` | 查看互联网共享、VPN TUN、规则和服务状态，列出已连接设备 |
| `start` | 加载规则 |
| `stop` | 移除规则（共享仍在，但设备不再走 VPN） |
| `install` | 安装开机自启服务并加载规则 |
| `uninstall` | 卸载服务并移除规则 |
| `rules` | 只打印将要加载的 pf 规则，不需要 root |

不安装也可以直接通过一键命令执行某个动作，例如：

```bash
curl -fsSL https://raw.githubusercontent.com/lm2343635/vpn-gateway/main/install.sh | bash -s -- status
```

## 原理

只开互联网共享是不够的，原因有两个：

- **流量绕开 VPN**：macOS 会把共享设备的流量直接从上级网口转发出去，不经过 VPN 的 TUN 网卡。
- **DNS 被污染**：共享设备的 DNS 查询会被转给上级路由，拿到的是被污染的地址。

脚本在 pf 防火墙的独立锚点 `com.apple/100.vpngw` 里加了两条规则：

```
rdr on bridge100 ... to 192.168.2.1 port 53 -> 192.168.2.1 port 1053
pass in quick on bridge100 route-to (utunX 198.18.0.1) ... to ! <局域网地址> keep state
```

- **DNS**：共享设备发给网关的 DNS 查询，本机有 Clash DNS（1053 端口）时转给它，否则转到公共 DNS（经 VPN）。
- **流量**：共享设备去往公网的流量，强制送进 VPN 的虚拟网卡。Clash 系客户端还会按规则分流：国内直连，国外走代理。

规则不修改 `/etc/pf.conf`。`stop` 或 `uninstall` 后完全恢复原状。

## 可调参数

通过环境变量调整，例如 `sudo VPNGW_DNS_PORT=1053 vpngw start`：

| 变量 | 默认值 | 说明 |
|---|---|---|
| `VPNGW_TUN` | 自动识别 | 手动指定 VPN 网卡，例如 `utun5` |
| `VPNGW_DNS_PORT` | `1053` | 本机 DNS（Clash）监听端口，没有程序在监听时自动改用公共 DNS |
| `VPNGW_DNS_UPSTREAM` | `1.1.1.1` | 没有本机 DNS 时使用的公共 DNS |
| `VPNGW_BRIDGE` | `bridge100` | 互联网共享创建的网桥 |

VPN 网卡的识别顺序：

1. 手动指定的 `VPNGW_TUN`；
2. IP 为 `198.18.0.1` 的 utun 网卡（Clash 系默认地址）；
3. 去往 8.8.8.8 的路由所在的 utun、ipsec 或 ppp 网卡。

## 长期运行建议

- **自动登录**：VPN 客户端是图形界面程序，需要用户登录后才会启动。请开启自动登录，并让 VPN 客户端开机自启、自动连接。
- **断电后自动开机**：

  ```bash
  sudo pmset autorestart 1
  ```

- **热点信号**：互联网共享的 Wi-Fi 热点默认是 2.4GHz，可以在「Wi-Fi 选项」里调整频道。

## 日志

开机自启服务的日志在 `/var/log/vpngw.log`。
