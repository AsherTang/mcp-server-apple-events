# Remote Connector Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Serve the existing Apple Events MCP server over Streamable HTTP behind passkey-backed OAuth so it works as a Claude custom connector via Tailscale Funnel.

**Architecture:** New `src/http/` module. Express app (SDK `createMcpExpressApp`) hosts the SDK `mcpAuthRouter` with a custom file-backed `OAuthServerProvider`; `/authorize` hands off to a WebAuthn login page; `/mcp` is guarded by `requireBearerAuth` and routes to one `createServer()` instance per Streamable HTTP session. A LaunchAgent keeps it running; `tailscale funnel` exposes it.

**Tech Stack:** Node ≥20, TypeScript (NodeNext ESM), express 5 (already via SDK), `@modelcontextprotocol/sdk` 1.32, `@simplewebauthn/server` + `@simplewebauthn/browser` 14.x, jest + swc.

**Spec:** `docs/superpowers/specs/2026-12-13-remote-connector-design.md`

## Global Constraints

- Listen on `CONNECTOR_HOST` default `127.0.0.1`, `CONNECTOR_PORT` default `3030`; `CONNECTOR_PUBLIC_URL` required.
- Data dir default `~/Library/Application Support/apple-events-connector`, dir mode 0700, files 0600.
- Redirect host allow-list default `claude.ai,claude.com,localhost,127.0.0.1`; non-localhost redirects must be https.
- Pending authorize request TTL 10 min; auth code TTL 5 min, single use; access token 1 h; refresh token 30 d, rotated on every use; tokens stored only as SHA-256 hex.
- Enrollment token: one-time, 10 min, stored hashed. No network path may create an enrollment token.
- WebAuthn: rpID = public hostname, origin = public origin, `residentKey: 'required'`, `userVerification: 'required'`.
- `@simplewebauthn/*` is ESM-only: production code imports it only in `src/http/webauthn.ts`; everything else receives it by injection so jest never loads it.
- stdio entry (`src/index.ts`) behaviour unchanged.
- Existing coverage thresholds (`jest.config.mjs`) must still pass; exclude only `src/http/main.ts`, `src/http/admin.ts`, `src/http/webauthn.ts` (thin wiring) from coverage.

## Review Focus

1. Login page opened after the 10-min pending request expired → friendly HTML error telling the user to retry from Claude, never a stack trace (Task 4 test).
2. Corrupt JSON state file at startup → server refuses to start with a clear message instead of silently overwriting credentials; missing file = empty (Task 1 test).
3. Refresh token reused after rotation → `invalid_grant` (Task 2 test).
4. Stale `mcp-session-id` after a restart → 404 so Claude re-initializes (Task 5 test).
5. Request with a Host header other than the public host / localhost → rejected by DNS-rebinding guard (Task 5 test).

---

### Task 1: Config + JSON file store

**Files:** Create `src/http/config.ts`, `src/http/store.ts`, tests `src/http/config.test.ts`, `src/http/store.test.ts`. Modify `package.json` (deps `express`, `@simplewebauthn/server`, `@simplewebauthn/browser`; devDep `@types/express`), `jest.config.mjs` (coverage excludes).

**Interfaces — Produces:**
- `interface ConnectorConfig { publicUrl: URL; host: string; port: number; dataDir: string; allowedRedirectHosts: string[]; requireWriteConfirmation: boolean }`
- `loadConfig(env: NodeJS.ProcessEnv, home?: string): ConnectorConfig` — throws `Error('CONNECTOR_PUBLIC_URL is required')`; rejects non-https public URL unless host is localhost.
- `class JsonStore<T> { constructor(dir: string, file: string, empty: () => T); read(): T; update(fn: (draft: T) => void): void }` — sync, cached in memory after first read, writes via temp file + `renameSync`, mode 0600, creates dir 0700. Corrupt JSON → throws `Error` naming the file.

- [ ] Tests: defaults applied; missing public URL throws; `http://example.com` rejected, `http://localhost:3030` accepted; comma list parsed+trimmed; store returns `empty()` when file missing; update persists and survives a new instance; file mode `0o600`; corrupt file throws `/clients.json/`.
- [ ] Run `pnpm test -- src/http` → FAIL. Implement. Run → PASS. `pnpm add express @simplewebauthn/server @simplewebauthn/browser && pnpm add -D @types/express`. Commit.

### Task 2: OAuth provider

**Files:** Create `src/http/oauthProvider.ts`, test `src/http/oauthProvider.test.ts`.

**Interfaces — Consumes:** `JsonStore`, `ConnectorConfig`. **Produces:**
- `class ConnectorOAuthProvider implements OAuthServerProvider` with `constructor(opts: { dataDir: string; allowedRedirectHosts: string[]; now?: () => number })`
- `clientsStore.registerClient` throws `InvalidClientMetadataError` (from SDK `server/auth/errors.js`) on disallowed redirect URI.
- `authorize(client, params, res)` → stores pending request, `res.redirect(302, '/passkey/login?req=<id>')`.
- `getPendingRequest(id: string): PendingRequest | undefined` (expired → undefined).
- `completeAuthorization(reqId: string): string` — consumes pending request, mints code, returns redirect URL with `code` and `state`. Throws if missing/expired.
- `exchangeAuthorizationCode`, `exchangeRefreshToken`, `verifyAccessToken`, `revokeToken`, `challengeForAuthorizationCode` per SDK contract; errors use SDK `InvalidGrantError` / `InvalidTokenError`.
- `revokeAllTokens(): number`.

- [ ] Tests: register with `https://claude.ai/api/mcp/auth_callback` ok; `https://evil.com/cb` rejected; `http://claude.ai/cb` rejected; `http://localhost:6274/cb` ok. Authorize → redirect to `/passkey/login?req=`. Complete → URL has code+state; second complete throws. Code exchange returns `token_type: 'Bearer'`, `expires_in: 3600`, refresh token; code reuse → InvalidGrantError; wrong client → InvalidGrantError; expired code (fake clock +6 min) → InvalidGrantError. Refresh rotates; old refresh → InvalidGrantError. verifyAccessToken ok, expired (+61 min) → InvalidTokenError. tokens.json contains no raw token string. New provider instance over same dir still verifies token (persistence). revokeAllTokens empties.
- [ ] FAIL → implement → PASS → commit.

### Task 3: Passkey service

**Files:** Create `src/http/passkeys.ts`, `src/http/webauthn.ts`, test `src/http/passkeys.test.ts`.

**Interfaces — Produces:**
- `interface WebAuthnLib { generateRegistrationOptions; verifyRegistrationResponse; generateAuthenticationOptions; verifyAuthenticationResponse }` (same shapes as `@simplewebauthn/server`); `webauthn.ts` exports `realWebAuthn: WebAuthnLib`.
- `interface StoredPasskey { id: string; publicKey: string /*base64url*/; counter: number; transports?: string[]; name: string; createdAt: string; lastUsedAt?: string }`
- `class PasskeyService { constructor(opts: { dataDir: string; rpId: string; origin: string; lib: WebAuthnLib; now?: () => number }) }`
  - `createEnrollmentToken(name: string): string`; `registrationOptions(token: string): Promise<{ options; flowId: string }>`; `finishRegistration(flowId: string, response): Promise<StoredPasskey>` (consumes token).
  - `authenticationOptions(): Promise<{ options; flowId: string }>`; `finishAuthentication(flowId: string, response): Promise<boolean>` (updates counter/lastUsedAt).
  - `list(): StoredPasskey[]`; `remove(id: string): boolean`.
- Challenges kept in memory keyed by `flowId`, 5-min TTL, single use.

- [ ] Tests with a fake `WebAuthnLib`: enrollment token works once; expired (+11 min) token rejected; unknown token rejected; registration options passed `rpID`, `residentKey: 'required'`, `userVerification: 'required'`, and `excludeCredentials` for existing keys; successful registration stored with name; authentication with unknown credential id → false; verify fails → false; success updates counter; flowId single use; remove works.
- [ ] FAIL → implement → PASS → commit.

### Task 4: Passkey HTTP routes + pages

**Files:** Create `src/http/pages.ts`, `src/http/passkeyRoutes.ts`, test `src/http/passkeyRoutes.test.ts`.

**Interfaces — Consumes:** `ConnectorOAuthProvider.getPendingRequest/completeAuthorization`, `PasskeyService`. **Produces:** `passkeyRouter(deps: { provider: ConnectorOAuthProvider; passkeys: PasskeyService }): express.Router` mounting:
- `GET /passkey/login?req=` → login page (400 HTML "登录请求已过期，请回到 Claude 重新连接" if pending missing).
- `POST /passkey/login/options` `{req}` → `{options, flowId}`; `POST /passkey/login/verify` `{req, flowId, response}` → `{redirect}` or 401 JSON.
- `GET /passkey/enroll?token=` → enrollment page; `POST /passkey/enroll/options` `{token}`; `POST /passkey/enroll/verify` `{flowId, response}` → `{ok:true,name}`.
- `GET /static/webauthn.js` → serves `@simplewebauthn/browser` UMD bundle resolved via `createRequire`.
- Pages: Chinese copy, minimal inline CSS, inline script calling `SimpleWebAuthnBrowser.startAuthentication({optionsJSON})`; CSP header `default-src 'self'; script-src 'self' 'unsafe-inline'`.

- [ ] Tests (express app + `fetch` on ephemeral port, fake lib): expired req → 400 with 过期 text; login verify success returns redirect containing `code=`; verify failure → 401 and pending request still usable; enroll with bad token → 400.
- [ ] FAIL → implement → PASS → commit.

### Task 5: App assembly, MCP sessions, entry point

**Files:** Create `src/http/mcpSessions.ts`, `src/http/app.ts`, `src/http/main.ts`, test `src/http/app.test.ts`. Modify `package.json` scripts: `"connector": "node dist/http/main.js"`.

**Interfaces — Produces:**
- `createConnectorApp(deps: { config: ConnectorConfig; provider: ConnectorOAuthProvider; passkeys: PasskeyService; serverInfo: { name: string; version: string } }): { app: Express; close(): Promise<void> }`
- Wiring: `createMcpExpressApp({ host: config.host, allowedHosts: [publicHost, 'localhost', '127.0.0.1'] })`, `app.set('trust proxy', 'loopback')`, `mcpAuthRouter({ provider, issuerUrl: publicUrl, resourceServerUrl: new URL('/mcp', publicUrl), scopesSupported: ['mcp'], resourceName: 'Apple Events' })`, passkey router, `GET /healthz` → `{ok:true}`, `/mcp` (POST/GET/DELETE) behind `requireBearerAuth({ verifier: provider, resourceMetadataUrl: getOAuthProtectedResourceMetadataUrl(mcpUrl) })`.
- `McpSessions` holds `Map<sessionId, {transport, server, lastSeen}>`; new session only on an `initialize` POST without session id; unknown session id → 404 JSON-RPC error; idle sweep every 5 min drops sessions idle > 1 h.
- `main.ts`: `loadConfig(process.env)`, build provider/passkeys with `realWebAuthn`, listen, log one startup line, SIGTERM/SIGINT → close.

- [ ] Tests: `/mcp` without token → 401 with `WWW-Authenticate` containing `resource_metadata`; `/.well-known/oauth-authorization-server` lists `/authorize` and `/token`; full flow (register → authorize → complete via provider → token) then `initialize` + `tools/list` returns the same tool names as `TOOLS`; unknown session id → 404; `Host: evil.com` → 403; `/healthz` ok.
- [ ] FAIL → implement → PASS → `pnpm build` succeeds and `dist/http/main.js` exists → commit.

### Task 6: Admin CLI

**Files:** Create `src/http/admin.ts`. Modify `package.json` scripts: `connector:enroll` → `node dist/http/admin.js enroll`, `connector:passkeys` → `node dist/http/admin.js passkeys`, `connector:revoke-tokens` → `node dist/http/admin.js revoke-tokens`.

**Interfaces — Consumes:** `loadConfig`, `PasskeyService.createEnrollmentToken/list/remove`, `ConnectorOAuthProvider.revokeAllTokens`. Config read from the same env vars plus fallback `~/.config/apple-events-connector.env` (written by install script) so admin commands match the LaunchAgent.

- [ ] `enroll [name]` prints the URL and expiry; `passkeys` prints table; `passkeys remove <id>`; `revoke-tokens` prints count. Note: server re-reads store from disk on each request for credentials/enroll tokens (store must expose `reload()` or not cache those two files) — add `JsonStore` option `{ cache: false }` with a test in Task 1's file.
- [ ] Manual check: `CONNECTOR_PUBLIC_URL=http://localhost:3030 node dist/http/admin.js enroll test` prints URL → commit.

### Task 7: LaunchAgent, Funnel, docs, live verification

**Files:** Create `scripts/connector/install.sh`, `scripts/connector/uninstall.sh`, `docs/connector.zh-CN.md`; link from `README.zh-CN.md`.

- [ ] `install.sh`: `pnpm build`; write `~/.config/apple-events-connector.env`; write plist `com.ashertang.apple-events-connector` (ProgramArguments `/opt/homebrew/bin/node <repo>/dist/http/main.js`, EnvironmentVariables from env file, RunAtLoad, KeepAlive, StandardOut/ErrorPath `~/Library/Logs/apple-events-connector.log`); `launchctl bootout` (ignore error) then `bootstrap gui/$UID`; `curl -fsS http://127.0.0.1:3030/healthz`.
- [ ] `tailscale funnel --bg 3030`; `curl https://ex-mac-mini.tail15d049.ts.net/healthz` → `{"ok":true}`; confirm Host header accepted.
- [ ] Enroll a passkey (user, in browser with 1Password); add connector in Claude; list reminders. Verify EventKit permission under launchd.
- [ ] `pnpm check` passes; commit; push `connector` branch.
