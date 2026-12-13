# 远程连接器（Remote MCP Connector）设计

日期：2026-12-13 · 分支：`connector` · 状态：已批准

## 目的

让本项目（Apple 提醒事项 / 日历 MCP 服务器）能作为 Claude 的**自定义连接器**使用：
服务常驻在一台常年开机的 Mac mini 上，通过公网 HTTPS 地址访问，
这样任何设备上的 Claude（网页、手机、桌面）都能读写这台 Mac 上的同一套提醒和日历。

## 目标

- 新增 Streamable HTTP 入口，工具 / 提示词与 stdio 版完全一致（复用 `createServer`）。
- 公网地址：Tailscale Funnel，`https://ex-mac-mini.tail15d049.ts.net/mcp`。
- 鉴权：服务器自带 OAuth 2.1（Claude 连接器要求），登录方式为 **passkey（WebAuthn）**，
  passkey 存在用户的 1Password。
- launchd 常驻（LaunchAgent，登录后启动、崩溃自动拉起），日志写入 `~/Library/Logs`。
- 中文部署说明。

## 非目标

- 多用户。只有一个主人，所有 passkey 都属于他。
- 密码登录或其他备用登录方式。
- 修改工具行为。stdio 模式保持原样，可继续用于本地 Claude Desktop。

## 反目标（即使能跑也算失败）

- 公网上存在任何无需本机操作就能注册 passkey 或拿到令牌的入口。
- 凭据或令牌明文写进仓库。
- 服务重启后 Claude 需要重新登录。

## 方案取舍

| 方案 | 说明 | 结论 |
|---|---|---|
| 公网暴露：Tailscale Funnel | 免费、地址固定，本机已装 Tailscale | **选用**（用户决定） |
| 公网暴露：Cloudflare Tunnel + 自有域名 | 地址好看，需要域名 | 未选 |
| 鉴权：内置 OAuth + passkey | 符合连接器的 OAuth 要求；1Password 可存 passkey | **选用**（用户决定） |
| 鉴权：内置 OAuth + 密码（存钥匙串） | 更简单，但比 passkey 弱 | 被 passkey 替代 |
| 鉴权：URL 里放秘密 token | 不安全，链接一泄露就失守 | 否 |

## 架构

```
Claude (云端) ──HTTPS──> Tailscale Funnel :443 ──> 127.0.0.1:3030 (Node/Express)
                                                    ├─ /.well-known/oauth-*   (SDK mcpAuthRouter)
                                                    ├─ /register /authorize /token /revoke
                                                    ├─ /passkey/*             (WebAuthn 登录 / 注册)
                                                    ├─ /mcp                   (Bearer 鉴权 → StreamableHTTP → createServer())
                                                    └─ /healthz
```

新代码放在 `src/http/`，入口 `src/http/main.ts` → `dist/http/main.js`。

### 配置（环境变量）

| 变量 | 默认值 | 说明 |
|---|---|---|
| `CONNECTOR_PUBLIC_URL` | 必填 | 例如 `https://ex-mac-mini.tail15d049.ts.net`。WebAuthn 的 rpID / origin 与 OAuth issuer 都从这里推导 |
| `CONNECTOR_PORT` | `3030` | |
| `CONNECTOR_HOST` | `127.0.0.1` | 只监听本机，外部流量只能经 Funnel 进来 |
| `CONNECTOR_DATA_DIR` | `~/Library/Application Support/apple-events-connector` | 状态文件目录，权限 0700，文件 0600 |
| `CONNECTOR_ALLOWED_REDIRECT_URIS` | `https://claude.ai/api/mcp/auth_callback,https://claude.com/api/mcp/auth_callback` | 动态注册的客户端，其 redirect_uri 必须精确匹配其中一项（审查后由主机列表收紧为完整回调地址） |
| `CONNECTOR_REQUIRE_WRITE_CONFIRMATION` | `false` | 透传给 `createServer` |

### MCP 传输

- 使用有状态的 `StreamableHTTPServerTransport`：每个会话一个 `Server` 实例（`createServer(config)`），
  按 `mcp-session-id` 存进 Map；会话关闭或空闲 1 小时后清理。
- 用 SDK 的 `createMcpExpressApp` 做 Host 头校验，`allowedHosts` 为公网主机名加 localhost 系列。
- 设置 `trust proxy` 为 loopback，让限流按真实客户端 IP 计算。

### OAuth（SDK `mcpAuthRouter` + 自定义 `OAuthServerProvider`）

- **动态客户端注册（DCR）**：开放注册（Claude 会自动注册），但 redirect_uri 必须为 https，
  且主机在允许列表内（localhost 例外，可用 http）。客户端持久化到 `clients.json`。
- **authorize**：校验通过后，把待处理请求（client、redirect_uri、PKCE challenge、state、scopes、resource）
  存进内存并分配随机 id，有效期 10 分钟；返回 passkey 登录页 `/passkey/login?req=<id>`。
- **passkey 登录**：页面调用 `POST /passkey/login/options`，再调用 `POST /passkey/login/verify`。
  验证成功后签发授权码（一次性，5 分钟有效），返回重定向 URL，由页面跳转回 Claude。
- **令牌**：随机的不透明令牌。access token 1 小时，refresh token 30 天，每次刷新都轮换。
  磁盘上只存 SHA-256 哈希（`tokens.json`）。PKCE 校验由 SDK 完成。
- 支持撤销（revoke）。

### Passkey（`@simplewebauthn/server`，浏览器端用 `@simplewebauthn/browser`，由服务器本地托管，不走 CDN）

- rpID = 公网主机名，origin = 公网 origin。
- 注册时要求可发现凭据（`residentKey: required`）且 `userVerification: required`；
  登录时不需要用户名（discoverable）。
- 凭据存在 `credentials.json`（包含 id、公钥、counter、transports、名称、创建时间），登录时更新 counter。
- **注册入口只能在本机生成**：运行 `pnpm connector:enroll [名称]`，生成一次性随机 token，
  把哈希和 10 分钟有效期写进 `enroll-tokens.json`，并打印 `<PUBLIC_URL>/passkey/enroll?token=…`。
  服务器校验 token 后才给注册选项；注册成功即作废。
- 管理命令：`pnpm connector:passkeys`（列出）、`pnpm connector:passkeys remove <id>`、
  `pnpm connector:revoke-tokens`（清空所有令牌，强制重新登录）。

### 常驻与暴露

- `scripts/connector/install.sh`：先构建，生成 `~/Library/LaunchAgents/com.ashertang.apple-events-connector.plist`
  （绝对路径 node、`RunAtLoad`、`KeepAlive`、环境变量、stdout/stderr 写到
  `~/Library/Logs/apple-events-connector.log`），然后 `launchctl bootstrap`。
  另配 `uninstall.sh`。
- Funnel：`tailscale funnel --bg 3030`（配置会持久保存）。
- EventKit 权限：首次调用时 macOS 可能弹窗，需要在 Mac 上点允许一次。部署时实测。

## 测试

- 单元测试：存储层（原子写入、权限）、OAuth provider（注册时 redirect 校验、授权码一次性、
  过期、刷新轮换、撤销、哈希存储）、注册 token（一次性、过期）。
- 集成测试：起一个 app 跑完整 OAuth 流程（WebAuthn 验证打桩），验证 `/mcp` 无令牌返回 401、
  带令牌能 `initialize` 和 `tools/list`。
- 部署后实测：Claude 里添加连接器 → passkey 登录 → 列出提醒。

## 留给实施者的事

- 文件拆分、具体命名。
- HTML 页面样式（保持简洁）。
- 是否把 `bin` 加进 package.json（不发布到 npm，非必要）。
