# Minecraft 基岩版服务器 + 网页管理面板

一条命令在 Linux 上装好 **官方 Bedrock Dedicated Server** 和一套中文网页面板：启动/停止、世界管理、玩家权限、游戏规则、版本切换、备份恢复，全在浏览器里点。

官网:https://www.hfkjvip.cn

> 适合：和朋友开个基岩版服，又不想天天敲命令。

## ✨ 功能

| 模块 | 能力 |
|---|---|
| 概览 | 运行状态、版本、在线人数、内存/CPU/磁盘、启动/重启/停止、最近日志 |
| 世界 | 列出所有世界（大小/修改时间）、切换世界、一键备份、下载备份、上传 `.mcworld`/zip/tar.gz 恢复、删除 |
| 玩家 | 三档权限（管理员/玩家/访客）、踢出、白名单、最后在线时间、累计游玩时长 |
| 配置 | 服务器名称、人数上限、端口、视距、白名单、在线验证、默认权限、挂机踢出、强制资源包 |
| 规则 | 24 条世界规则（火焰蔓延、TNT、生物生成、显示坐标、保留物品栏…）即时生效 + 游戏模式/难度/作弊（需重启） |
| 版本 | 60+ 官方历史版本一键安装/回滚，自动停服 → 备份 → 替换 → 启动 → 校验 |
| 控制台 | 发任意服务端指令并看回显，常用指令快键 |

## 🚀 一键安装

服务器连接工具:https://ssh.hfkjvip.cn/

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/xiebao0715/mcpanel/main/install.sh)
```

或者：

```bash
git clone https://github.com/xiebao0715/mcpanel.git
cd mcpanel
sudo bash install.sh
```

安装完成后终端会直接打印：

```
============================================================
  安装完成
============================================================
  游戏地址    1.2.3.4:19132        （客户端「添加服务器」填这个）
  服务端版本  1.21.100.6   状态 active
  网页面板    http://1.2.3.4:8899
  面板密码    xxxxxxxxxxxx     状态 active
```

## ⚙️ 安装参数

用环境变量覆盖默认值：

```bash
PANEL_PORT=9000 MC_PORT=19200 SERVER_NAME="我的朋友服" bash install.sh
```

| 变量 | 默认 | 说明 |
|---|---|---|
| `PANEL_PORT` | `8899` | 网页面板端口 |
| `MC_PORT` | `19132` | 游戏端口（同时占用 `MC_PORT+1/udp`） |
| `MC_VERSION` | `latest` | 指定服务端版本，如 `1.21.100.6` |
| `SERVER_NAME` | `Bedrock Server` | 服务器显示名 |
| `SERVER_DIR` | `/opt/bedrock` | 服务端目录 |
| `PANEL_DIR` | `/opt/mcpanel` | 面板目录 |
| `MC_SERVICE` | `bedrock` | systemd 服务名 |
| `BDS_MIRROR` | `https://mirrors.coreyun.net` | 服务端下载镜像（官方源在国内很多机房连不上） |

安装过程是**中文向导**，每一步都会询问你（直接回车＝默认是）：

```
? 确认按以上配置开始安装？ [Y/n]
? 安装一份独立的 glibc 兼容层（约 3MB，不会改动系统库）？ [Y/n]
? 自动放行 firewalld 端口（19132/udp、19132/tcp、8899/tcp）？ [Y/n]
```

不想被问、全用默认值：

```bash
bash install.sh -y
```

只看看会做什么、不改动系统：

```bash
bash install.sh --dry-run
```

命令行参数（和上面的环境变量等价）：

```bash
bash install.sh --game-port 19200 --panel-port 9000 --name "朋友服" --version 1.21.100.6 -y
```

下载源也可以指定：

```bash
bash install.sh --mirror https://mirrors.coreyun.net   # 只用镜像（国内推荐）
bash install.sh --official                             # 只用官方 minecraft.net
```

## 🖥 系统要求

- Linux + systemd，`x86_64`（`aarch64` 无官方服务端）
- Ubuntu 20.04+ / Debian 11+ / CentOS 7+ / Rocky / AlmaLinux
- 1 核 1G 起步，2 核 2G 更稳
- Python 3.6+（脚本会自动装；CentOS 7 自带的 3.6.8 就够用）
- 已放行端口：`MC_PORT/udp`、`MC_PORT/tcp`（新版 nethernet 用 TCP 信令）、`PANEL_PORT/tcp`

> **CentOS 7 这类老系统**：新版官方服务端要求 glibc ≥ 2.26，而 CentOS 7 只有 2.17。
> 脚本会自动下载 Debian 12 的 glibc 装到 `/opt/glibc-compat`，用独立的加载器启动服务端，
> **不会改动系统库**（实测 CentOS 7.10 + glibc 2.17 + 内核 3.10 可正常开服）。
> CentOS 7 已 EOL、官方镜像源失效，脚本会先把 yum 源切到 `vault.centos.org` 再装依赖。

> **下载源**：官方 `minecraft.net` 在部分国内机房会直接卡住不动，脚本默认先试国内镜像
> `mirrors.coreyun.net`，下完用官方 SHA1 校验，镜像没有的版本自动回退官方源。
> 镜像同步会慢一两天，所以最新版可能不在镜像上——这时脚本会自动选镜像上最新的版本，并提示你。

> **云服务器**：还要去控制台「安全组」放行同样端口，否则外网连不上。

## 📖 用面板做什么

1. 浏览器打开 `http://服务器IP:8899`，用安装时打印的密码登录
2. **世界**：切换/备份/恢复世界 —— 换世界后记得重启（面板会自动重启）
3. **玩家**：玩家进服后自动出现，下拉把权限改成管理员/访客；离线玩家改权限会自动重启生效
4. **规则**：火焰蔓延、TNT、生物生成、显示坐标等即时生效；游戏模式/难度/作弊需重启
5. **版本**：点「安装」自动切换服务端版本，世界和配置保留

## 🔐 安全提示

- 面板默认 **HTTP**，公网暴露时密码是明文传输。建议用 Nginx 反代加 HTTPS，或仅在内网/白名单 IP 访问
- 面板以 root 运行（需要操作 systemd 和服务端文件）
- 默认 `online-mode=false`：任何人都能进服，XUID 可伪造。玩家固定后建议在配置页打开「在线验证」
- 登录失败 8 次会锁定 5 分钟；密码加盐 SHA256 存储

## 🧩 目录结构

```
/opt/bedrock      服务端（bedrock_server、worlds/、server.properties）
/opt/mcpanel      面板（app.py、static/index.html、backups/、players.json）
/opt/glibc-compat 老系统兼容层（仅必要时）
/etc/systemd/system/bedrock.service
/etc/systemd/system/mcpanel.service
```

## 🛠 常用命令

```bash
systemctl status bedrock        # 服务端状态
systemctl restart bedrock       # 重启服务端（会存档）
journalctl -u bedrock -f        # 服务端日志
systemctl restart mcpanel       # 重启面板
echo "list" > /opt/bedrock/console.fifo   # 直接发控制台指令
cat /opt/mcpanel/初始密码.txt    # 忘了面板密码
```

## ❓常见问题

**客户端连不上？**
基岩版客户端版本必须与服务端一致。面板「版本」页看当前版本，把客户端升级/降级到同版本，或把服务端点「安装」切到客户端对应版本。

**改完配置没生效？**
端口、游戏模式、难度、作弊、在线验证这些要重启；世界规则（火焰蔓延等）即时生效。

**忘了密码？**
`cat /opt/mcpanel/初始密码.txt`；改过密码后忘了就删掉 `/opt/mcpanel/config.json` 里的 `password_hash` 字段再重启面板。

**换机器怎么迁移？**
备份 `/opt/bedrock/worlds/` 和 `/opt/mcpanel/`，新机器装好后覆盖回去。

**下载卡住不动 / 下载失败？**
官方 `minecraft.net` 在国内部分机房会连不上（能打开首页、但下载 0 字节不动）。脚本默认先走国内镜像，
如果镜像也慢，可以换一个：`bash install.sh --mirror https://mirrors.coreyun.net`，或者
自己把 zip 下好放到 `/tmp/bedrock-server-<版本>.zip` 再跑一遍（会校验 SHA1 后直接用）。

**面板「版本」页里没有最新版？**
镜像同步比官方慢一两天。要么等镜像更新，要么用 `--official` 直接从官方源装最新的。

**重复安装会不会清掉我的世界和设置？**
不会。`worlds/` 不在安装包里，会原样保留；`server.properties` 会先备份成 `.bak`，装完再恢复，
面板里改过的玩法/安全设置不会被重置（端口和服务器名仍按本次参数更新）。

**CentOS 7 上服务端起不来？**
先看 `journalctl -u bedrock -n 50`。如果是 `GLIBC_2.xx not found`，说明兼容层没装好，
删掉 `/opt/glibc-compat` 重跑安装脚本即可。开了 SELinux 的机器如果报权限错误，可以临时
`setenforce 0` 排查（不建议长期关闭）。

**面板打不开？**
`systemctl status mcpanel` 看状态，`journalctl -u mcpanel -n 50` 看报错；再确认云控制台安全组放行了 `PANEL_PORT`。

## 📁 客户端文件

游戏文件下载:https://mcdl.xbu.hk/be/stable

## 🧧 打赏支持

可以请喝杯咖啡吗

| 支付宝 | 微信 |
| --- | --- |
| ![支付宝](img/支付宝.png) | ![微信](img/微信.png) |

## 📜 许可

MIT
