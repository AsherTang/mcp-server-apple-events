# 远程连接器：在 Claude 里使用这台 Mac 的提醒事项和日历

这个分支在原版 stdio MCP 服务器的基础上，加了一个 **远程 MCP（Streamable HTTP）** 入口。
服务常驻在 Mac mini 上，通过 Tailscale Funnel 提供公网 HTTPS 地址，
可以在网页、手机、桌面版 Claude 里作为**自定义连接器**添加。
登录用 passkey（可以存在 1Password 里）。

```
Claude（云端）──HTTPS──> Tailscale Funnel :443 ──> 127.0.0.1:3030（本服务）──> bin/event ──> EventKit
```

工具和原版完全一致：reminders_tasks、reminders_lists、reminders_subtasks、calendar_events、calendar_calendars。

## 一次性准备

1. **Tailscale Funnel**：在 Tailscale 管理后台为 tailnet 启用 HTTPS 证书和 Funnel。
   直接运行 `/Applications/Tailscale.app/Contents/MacOS/Tailscale funnel 3030`，按它打印的链接操作即可，完成后按 Ctrl-C 退出。
2. **Node 与 pnpm**：`brew install node pnpm`。
3. **建议开启自动登录**（系统设置 → 用户与群组）。读写日历需要用户会话：
   停电或重启之后，如果没人登录，服务不会启动。也建议在「系统设置 → 能源」里开启「断电后自动启动」。

## 安装 / 更新

```bash
scripts/connector/install.sh
```

这个脚本会：

- 首次运行时生成 `~/.config/apple-events-connector.env`。公网地址自动取自 Tailscale，也可以作为第一个参数传入。
- 先编译到临时目录，成功后才替换 `dist`，构建失败不会影响正在运行的服务。只编译 TypeScript，不重新编译 `bin/event`。重新编译会改变它的签名，可能让 macOS 已授予的日历 / 提醒权限失效。
- 安装并启动 LaunchAgent `com.ashertang.apple-events-connector`：登录后自动启动，崩溃后自动拉起。
- 执行 `tailscale funnel --bg 3030`。这个配置会持久保存，重启后依然有效。

`git pull` 之后重新运行同一条命令即可完成更新。

## 注册 passkey

```bash
pnpm connector:enroll "1Password"
```

命令会打印一个 10 分钟内有效、只能用一次的链接。在浏览器里打开它，点「创建 passkey」，在 1Password 弹窗里选择保存。
想再加一个 passkey（比如换了密码管理器）就再跑一次这条命令。
**注册入口只能在这台 Mac 上生成，公网上没有任何注册入口。**

## 在 Claude 里添加连接器

Claude → 设置 → 连接器 → 添加自定义连接器：

- 名称：随意，比如「Mac 提醒和日历」
- URL：`https://ex-mac-mini.tail15d049.ts.net/mcp`
- 高级设置（OAuth Client ID / Secret）留空。服务器支持动态注册。

点「连接」后会打开授权页，点「用 passkey 登录」，用 1Password 确认即可。
之后 Claude 会自动续期令牌：access token 1 小时，refresh token 30 天，每次刷新都会轮换。

## 日常管理

| 操作 | 命令 |
|---|---|
| 查看日志 | `tail -f ~/Library/Logs/apple-events-connector.log` |
| 查看 passkey | `pnpm connector:passkeys` |
| 删除 passkey（同时撤销所有令牌，Claude 需重新登录） | `pnpm connector:passkeys remove <id>` |
| 让所有已登录的 Claude 失效 | `pnpm connector:revoke-tokens` |
| 重启服务 | `launchctl kickstart -k gui/$UID/com.ashertang.apple-events-connector` |
| 健康检查 | `curl https://ex-mac-mini.tail15d049.ts.net/healthz` |
| 卸载（保留数据） | `scripts/connector/uninstall.sh` |

状态文件保存在 `~/Library/Application Support/apple-events-connector/`，目录权限 0700，文件权限 0600：

- `clients.json`：Claude 动态注册的客户端
- `tokens.json`：令牌，只存 SHA-256 哈希
- `credentials.json`：passkey 公钥
- `enroll-tokens.json`：未使用的注册链接，只存哈希

## 配置项（`~/.config/apple-events-connector.env`）

| 变量 | 默认值 | 说明 |
|---|---|---|
| `CONNECTOR_PUBLIC_URL` | 必填 | 公网 origin，passkey 绑定这个域名 |
| `CONNECTOR_PORT` | `3030` | |
| `CONNECTOR_HOST` | `127.0.0.1` | 只监听本机 |
| `CONNECTOR_DATA_DIR` | 见上 | |
| `CONNECTOR_ALLOWED_REDIRECT_URIS` | `https://claude.ai/api/mcp/auth_callback,https://claude.com/api/mcp/auth_callback` | 允许注册的 OAuth 回调地址（精确匹配路径；`http://localhost/...` 条目匹配任意端口，用于本地调试） |
| `CONNECTOR_REQUIRE_WRITE_CONFIRMATION` | `false` | 设为 `true` 时，每次写操作都要通过 MCP 表单确认 |

修改后运行 `launchctl kickstart -k gui/$UID/com.ashertang.apple-events-connector`。
**注意**：修改 `CONNECTOR_PUBLIC_URL` 之后，已有的 passkey 都会失效，需要重新注册。

## 安全模型

- 服务只监听 127.0.0.1，公网流量只能经过 Funnel 进来。Host 头只接受公网域名和 localhost。
- passkey 相关接口按 IP 限流（每分钟 30 次），内存中的待处理请求、注册客户端数量都有上限；从未完成登录的客户端 24 小时后自动清理。
- `/mcp` 必须带有效的 Bearer 令牌。令牌只能通过 passkey 登录拿到，passkey 要求用户验证（Touch ID 或 1Password 解锁）。
- 动态注册的客户端，回调地址只能是 Claude 的 `/api/mcp/auth_callback`；授权页会显示授权后返回到哪个网站，不是你刚发起的连接就关掉页面。
- 令牌只对本服务的 `/mcp` 有效（resource 绑定），权限范围固定为 `mcp`。
- 日历和提醒的内容会被当作不可信数据交给 Claude，与原版行为一致。

## 常见问题

- **工具调用返回权限错误**：macOS 要求授予「node」访问提醒事项 / 日历的权限。
  第一次调用时 Mac 上会弹窗，需要有人在 Mac 前点「允许」。
  也可以在「系统设置 → 隐私与安全性 → 提醒事项 / 日历」里手动打开。
- **授权页提示「已过期」**：登录页从打开起 10 分钟内有效。回到 Claude 重新点「连接」即可。
- **Claude 提示连接失败**：先检查 `curl https://…/healthz`。如果失败，看 `tailscale funnel status` 和日志。
- **仓库在外置硬盘上**：如果开机时硬盘晚于登录挂载，launchd 会每 10 秒重试一次，挂载后服务会自动起来。
