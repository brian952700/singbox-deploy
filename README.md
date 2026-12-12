# singbox-deploy

用一个 Bash 脚本在 Linux 上安装 sing-box。部署后以 root 运行 `sb`，管理节点、用户、出口和服务。

## 已安装的服务器

**只更新管理面板**，保留账号、链接参数、端口、出口及原有日志级别，不重启服务。

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/brian952700/singbox-deploy/main/install-singbox-yyds.sh)" -- --update-panel
```

更新后运行 `sb`。新版也可以进入 **6 → 1** 更新面板。更新 sing-box 核心是单独的操作，可能中断连接。

## 首次安装

在有 Bash、curl 和 CA 证书的 Linux 主机上以 root 执行。脚本为 Debian、Ubuntu、RHEL 系及 Alpine 提供安装分支，服务分别使用 systemd 或 OpenRC。

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/brian952700/singbox-deploy/main/install-singbox-yyds.sh)"
```

检测到 `/etc/sing-box/config.json` 时，回车默认只更新面板。**选择重建并确认后，原账号、密钥和出口会被替换，旧链接会失效。** 重建前的备份放在 `/var/backups/sing-box/`，请按需妥善保存。

| 安装编号 | 协议 | 监听 | 多用户 | 个人与共享出口 |
| --- | --- | --- | --- | --- |
| 1 | Shadowsocks | TCP + UDP | 单账号 | — |
| 2 | Hysteria2 | UDP | 支持 | 支持 |
| 3 | TUIC | UDP | 支持 | — |
| 4 | VLESS + REALITY | TCP | 支持 | 支持 |
| 5 | AnyTLS + REALITY | TCP | 支持 | 支持 |

可输入多个编号，例如 `2 4 5`。多用户入站的首个账号名为 `admin`。安装后按需放行所选端口。Hysteria2 和 TUIC 使用自签证书，生成的分享链接会跳过证书校验。

旧版单独 SS 入口 `install-singbox.sh` 复用主脚本的 `--ss-only` 模式。发现已有配置会直接退出。支持 `SINGBOX_PORT` 和 `SINGBOX_PASSWORD`，后者应为 16 字节随机密钥的 Base64 编码。

## 管理面板

| 编号 | 操作 |
| --- | --- |
| 1 | 查看节点链接。多用户时先选账号 |
| 2 | 用户管理。新增、删除、查看个人链接或设置出口 |
| 3 | 按入站修改端口。回车保留原端口 |
| 4 | 查看路径、校验、编辑配置副本或设置连接地址 |
| 5 | 查看状态和日志、启动、停止、重启、切换日志级别 |
| 6 | 更新面板或 sing-box 核心 |
| 7 | 卸载，需单独确认 |
| 0 | 退出或返回上一级 |

- **新增用户**　进入用户列表按 `N`。一次输入多个名字，用空格分隔。整批校验通过后统一应用，运行中的服务只重启一次。每个入站至少保留一个账号。
- **选择账号**　按 `F` 筛选，留空清除筛选。按 `P` / `J` 翻页。使用列表显示的编号进入详情，按 `D` 删除。
- **独立出口**　选择账号，再选「配置独立出口」。可粘贴 `vless://` 或 `ss://` 链接，输入在终端可见，留空取消。移除个人绑定后使用共享出口或默认路由。
- **共享出口**　在用户列表按 `A` 或直接回车。确认导入会清除**当前入站全部**个人绑定，包括筛选隐藏的账号，其他入站保持原样。后续新增账号自动使用该共享出口。可再次为个别用户设置优先的个人出口。
- VLESS 出口支持 TCP、WebSocket、普通 gRPC 和 TLS / REALITY 参数。暂不支持 XHTTP、Xray 专有加密及带 SIP003 插件的 SS 链接。
- 设置 `NO_COLOR=1 sb` 可关闭颜色。分享链接含凭据，请勿公开终端截图或历史记录。

## 维护与恢复

- 用户、端口、日志级别和手工编辑均通过临时副本校验后再应用。运行中的服务会重启，现有连接可能中断。启动检查失败时尝试恢复原配置。原本停止的服务保持停止。
- 最近一次配置变更前的副本位于 `/etc/sing-box/config.json.bak`。新面板从配置读取用户和端口，额外的连接地址、节点后缀保存在 `.sb-meta.json`。旧缓存按数据迁移，新版不再自动写出 `uris.txt`。
- 新部署默认使用 `warn`，排查连接问题可用 **5 → 6** 切换到 `info`。Alpine 新部署安装 logrotate 并写入轮换配置，需系统定时任务正常运行。旧版 Alpine 如未安装 logrotate，可安装后再次更新面板。
- 面板依赖 Bash、jq、openssl、curl 和 flock。安装日志路径会在安装时显示。升级核心失败时按提示检查旧版本备份，使用对应系统包管理器恢复。
