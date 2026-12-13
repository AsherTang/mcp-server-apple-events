#!/usr/bin/env node
/**
 * http/main.ts
 * Process entry for the remote connector (run by the LaunchAgent).
 */

import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { findProjectRoot } from '../utils/projectUtils.js';
import { createConnectorApp } from './app.js';
import { loadConfig } from './config.js';
import { loadEnvFile } from './env.js';
import { ConnectorOAuthProvider } from './oauthProvider.js';
import { PasskeyService } from './passkeys.js';
import { realWebAuthn } from './webauthn.js';

const log = (message: string) =>
  process.stderr.write(`${new Date().toISOString()} ${message}\n`);

try {
  loadEnvFile();
  const config = loadConfig(process.env);
  const root = findProjectRoot();
  const pkg = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8')) as {
    name: string;
    version: string;
  };

  const provider = new ConnectorOAuthProvider({
    dataDir: config.dataDir,
    allowedRedirectUris: config.allowedRedirectUris,
    resourceUrl: new URL('/mcp', config.publicUrl),
  });
  const passkeys = new PasskeyService({
    dataDir: config.dataDir,
    rpId: config.publicUrl.hostname,
    origin: config.publicUrl.origin,
    lib: realWebAuthn,
  });
  // Fail fast on corrupt state instead of at the first request.
  provider.checkState();
  passkeys.checkState();

  const { app, close } = createConnectorApp({
    config,
    provider,
    passkeys,
    browserBundlePath: join(
      root,
      'node_modules/@simplewebauthn/browser/dist/bundle/index.umd.min.js',
    ),
    serverInfo: { name: pkg.name, version: pkg.version },
    log,
  });

  const server = app.listen(config.port, config.host, () => {
    log(
      `connector ${pkg.version} listening on http://${config.host}:${config.port} — public ${new URL('/mcp', config.publicUrl).href} — ${passkeys.list().length} passkey(s)`,
    );
  });
  server.on('error', (error) => {
    log(`listen failed: ${error.message}`);
    process.exit(1);
  });

  const shutdown = (signal: NodeJS.Signals) => {
    log(`received ${signal}, shutting down`);
    void close().finally(() => {
      server.close(() => process.exit(0));
      setTimeout(() => process.exit(0), 3000).unref();
    });
  };
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
} catch (error) {
  log(
    `startup failed: ${error instanceof Error ? error.message : String(error)}`,
  );
  process.exit(1);
}
