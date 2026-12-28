# proxy-menu — VPS 多协议菜单式安装脚本（自用）

菜单选装、端口随机或自填、证书自动申请续期、伪装目标候选池实测。
参考 yonggekkk/sing-box-yg、fscarmen/sing-box、233boy 的做法整合，不 fork 核心。

## 一键安装

Debian 12/13 VPS 上 root 执行，进菜单勾哪个装哪个：

```bash
curl -fsSL https://raw.githubusercontent.com/Bao-ccc/proxy-menu/main/proxy-menu.sh -o proxy-menu.sh && bash proxy-menu.sh
```

没有 curl 时先装：

```bash
apt-get update && apt-get install -y curl
```

或用 wget：

```bash
wget -qO proxy-menu.sh https://raw.githubusercontent.com/Bao-ccc/proxy-menu/main/proxy-menu.sh && bash proxy-menu.sh
```

脚本运行后其余依赖（jq、openssl 等）自动安装。

## 实测版本组合

脚本默认自动取各核心最新版（含 beta）。以下组合已在真实 VPS 上
全协议实测通过（2026-12-27，17 协议 + 订阅 + Sudoku 双伪装）：

| 核心 | 实测版本 |
|---|---|
| sing-box | 1.15.0-beta.6 |
| Xray | 26.12.22 |
| tsudoku | 2.0.0 |

想稳妥可指定版本安装，例如
`SINGBOX_VERSION=1.15.0-beta.6 XRAY_VERSION=26.12.22 ./proxy-menu.sh`；
菜单 23 更新核心前自动备份、失败自动回滚。

## 架构

- **sing-box 是主力核心**，与手机客户端 Rift 同核。版本不写死：安装/更新时
  自动取 GitHub 最新 release（含 beta，追更友好），API 失败才用兜底版本；
  也可 `SINGBOX_VERSION=x.y.z ./proxy-menu.sh` 指定某版。Xray 同理。
  原生入站：VLESS（REALITY+Vision）、VMess、Trojan、Shadowsocks、SOCKS、
  HTTP、ShadowTLS、AnyTLS、Hysteria2、TUIC、Naive。
- **Xray 只在选 VLESS-XHTTP 时才装**（自动取最新稳定版）：官方 sing-box 不支持
  XHTTP 传输；Rift（sing-box 1.15 + 嫁接 XHTTP）可用。
- **SSH**：sing-box 只有 SSH 出站（客户端），服务端用系统 OpenSSH 独立实例，
  不动原有 SSH 登录端口。
- **Snell**：sing-box 入站 version 5、节点链接 version 4。v4/v5 线协议相同
  （v5 只多 QUIC Proxy 模式，sing-box 故意不支持），sing-box 入站只接受
  5/6、出站只接受 4/6，故链接写 4 供 Rift/mihomo 等 v4 客户端直连。
- **Sudoku**：tsudoku v2 独立核心（自动取最新版），TCP+UDP 同端口，
  服务端同时接受无伪装与 HTTP 伪装（httpht），输出两条链接
  （`httpmask_disable=true` / `false`），客户端按支持情况选。
- **WireGuard**：内核 wg-quick + nft NAT；本机禁用 IPv6 时自动只配 IPv4。
- **MASQUE**：sing-box 1.15 的 masque-server 端点（CONNECT-IP/HTTP3），
  客户端片段在节点输出里。切稳定线 1.14.x 时此项不可用。
- 目标系统 Debian 12/13，amd64/arm64。核心官方发布版 + GitHub 摘要校验。
- **没有域名也能用**：需要证书的协议自动自签，链接带 insecure，一路回车即可；有域名则自动申请真证书。
- **内存建议**：只装少数协议 512MB 够用；17 个全装建议 1GB 起
  （实测全装常驻约 200MB，含系统约 470MB）。256MB 机器只建议装
  1-2 个轻量协议（Shadowsocks/Snell/SOCKS），全装会 OOM，不是脚本问题。
  单协议常驻：sing-box 系约 40-60MB，Xray 约 40MB，Sudoku 约 20MB，
  SSH/WireGuard 几乎不占。

## 用法

```bash
./proxy-menu.sh          # 进菜单
./proxy-menu.sh nodes    # 查看节点链接
./proxy-menu.sh mihomo   # 查看 mihomo/Nikki 节点片段
./proxy-menu.sh status   # 状态
./proxy-menu.sh backup   # 备份配置（含密钥，存安全处）
./proxy-menu.sh update   # 更新核心到最新版（先显示目标版本确认，失败回滚）
```

菜单里勾哪个协议装哪个，没勾的不下载、不开端口。再次运行进管理菜单，
可增删协议、改端口、换伪装目标、查看节点，不覆盖已有密钥。

## 约定

- **端口**：回车随机（10000–65535），填数字自定义；被占用当场提示重填。
  只放行选中协议的端口，不关防火墙。云厂商安全组需在后台手动放行，
  装完脚本会列出要放行的端口。
- **证书**：需要证书的协议统一问一次域名，ACME（Let's Encrypt）自动申请、
  systemd 定时器自动续期、多协议共用一张。没域名可用自签（Naive 除外，
  客户端强制真证书）。代理域名建议与博客等主站分开。
- **伪装目标**（REALITY/ShadowTLS）：内置预设目标池（欧美 + 亚太），
  装时在 VPS 上实测挑合格里最快的；也可手动填，只提醒不拦截。
- **密钥**只在 VPS 本地生成（/etc/proxy-menu，权限 600），不进仓库。
  SOCKS/HTTP/SSH 强制账号密码。不带 Web 面板。

## 验证状态

- 2026-12-26 在真实 VPS（Debian 12，洛杉矶）全量试装 17 个协议，
  与已有 x-ui 并存互不干扰。14 个经手机 Rift 实测连接有流量：
  VLESS-Vision、VLESS-XHTTP、VMess、Trojan、Shadowsocks、SOCKS、HTTP、
  ShadowTLS、AnyTLS、Hysteria2、TUIC、Snell、Naive、Sudoku v2。
- SSH、WireGuard、MASQUE 经 sing-box 客户端（ssh 出站 / wireguard 与
  masque-client 端点）实测出口 IP 正确。17 个协议全部验证通过。
  实测发现并修复：无 IPv6 机器上 SSH 独立实例只监听 [::] 导致 IPv4
  连不上，已改为默认双栈监听。
- 生成的 singbox.json 经官方 sing-box 1.15.0-beta.6 `check` 校验通过；
  xray.json 经官方 Xray `run -test` 校验通过。
  新版核心若改配置字段，更新菜单的失败回滚会兜底。
- 试装中已修复：acme.sh 拒绝 ec-256（改 ec-384）、核心二进制隔离到
  /etc/proxy-menu/bin（避免与 x-ui 的 xray 撞名）、ufw 多端口放行、
  无 IPv6 机器的 WireGuard 配置。


## 菜单速览

- 输入 `rec`：推荐三件套（VLESS-REALITY + Hysteria2 + AnyTLS），新手从这里开始
- 输入 `all`：一键全装 17 个；输入多个编号（如 `1 11 16`）：多选安装
- 18 看节点链接 · 26 订阅地址 · 27 状态检查 · 28 BBR 调优 · 29 fail2ban
- 30 中转转发（端口转发到落地机）· 31 更新脚本 · 32 看日志
- 非交互：`PM_INSTALL="1 11 16" bash proxy-menu.sh` 直接装完
- 节点名带机器名；WireGuard/SSH 不在订阅内，去 18 看配置
