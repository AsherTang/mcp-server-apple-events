#!/usr/bin/env node
/**
 * http/admin.ts
 * Local-only management for the connector. Writes the same state files the
 * server reads, so it works while the LaunchAgent is running.
 *
 *   enroll [name]            print a one-time passkey enrollment link (10 min)
 *   passkeys                 list enrolled passkeys
 *   passkeys remove <id>     delete a passkey
 *   revoke-tokens            drop every OAuth token (forces re-login)
 */

import { loadConfig } from './config.js';
import { loadEnvFile } from './env.js';
import { ConnectorOAuthProvider } from './oauthProvider.js';
import { ENROLL_TTL_MS, PasskeyService, type WebAuthnLib } from './passkeys.js';

loadEnvFile();
const config = loadConfig(process.env);
// The admin CLI never runs a WebAuthn ceremony.
const passkeys = new PasskeyService({
  dataDir: config.dataDir,
  rpId: config.publicUrl.hostname,
  origin: config.publicUrl.origin,
  lib: {} as WebAuthnLib,
});

const [command, ...args] = process.argv.slice(2);
const out = (line = '') => process.stdout.write(`${line}\n`);

switch (command) {
  case 'enroll': {
    const name =
      args.join(' ').trim() ||
      `passkey ${new Date().toISOString().slice(0, 10)}`;
    const token = passkeys.createEnrollmentToken(name);
    const url = new URL('/passkey/enroll', config.publicUrl);
    url.searchParams.set('token', token);
    out(
      `在浏览器里打开下面的链接注册 passkey「${name}」（${ENROLL_TTL_MS / 60000} 分钟内有效，只能用一次）：`,
    );
    out();
    out(url.href);
    break;
  }
  case 'passkeys': {
    if (args[0] === 'remove' && args[1]) {
      if (!passkeys.remove(args[1])) {
        out(`没有找到 ${args[1]}`);
        break;
      }
      // Tokens issued with the removed passkey would otherwise live on.
      const revoked = new ConnectorOAuthProvider({
        dataDir: config.dataDir,
        allowedRedirectUris: config.allowedRedirectUris,
        resourceUrl: new URL('/mcp', config.publicUrl),
      }).revokeAllTokens();
      out(
        `已删除 ${args[1]}，并撤销了 ${revoked} 个令牌（Claude 需要用剩下的 passkey 重新登录）。`,
      );
      break;
    }
    const all = passkeys.list();
    if (all.length === 0)
      out('还没有注册任何 passkey。运行 pnpm connector:enroll 注册一个。');
    for (const p of all) {
      out(
        `${p.id}\t${p.name}\t创建 ${p.createdAt}\t最近使用 ${p.lastUsedAt ?? '从未'}`,
      );
    }
    break;
  }
  case 'revoke-tokens': {
    const provider = new ConnectorOAuthProvider({
      dataDir: config.dataDir,
      allowedRedirectUris: config.allowedRedirectUris,
      resourceUrl: new URL('/mcp', config.publicUrl),
    });
    out(
      `已撤销 ${provider.revokeAllTokens()} 个令牌。Claude 下次调用时需要重新用 passkey 登录。`,
    );
    break;
  }
  default:
    out(
      '用法: admin.js enroll [名称] | passkeys [remove <id>] | revoke-tokens',
    );
    process.exitCode = command ? 1 : 0;
}
