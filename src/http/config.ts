/**
 * http/config.ts
 * Environment-driven configuration for the remote connector.
 */

import { homedir } from 'node:os';
import { join } from 'node:path';

export interface ConnectorConfig {
  /** Public origin Claude reaches us at (Tailscale Funnel). */
  publicUrl: URL;
  host: string;
  port: number;
  dataDir: string;
  /** Exact OAuth callback URLs clients may register (loopback: any port). */
  allowedRedirectUris: string[];
  requireWriteConfirmation: boolean;
}

const LOCAL_HOSTS = new Set(['localhost', '127.0.0.1', '[::1]']);

export const isLocalHost = (hostname: string): boolean =>
  LOCAL_HOSTS.has(hostname) || hostname.endsWith('.localhost');

export function loadConfig(
  env: NodeJS.ProcessEnv,
  home: string = homedir(),
): ConnectorConfig {
  const rawUrl = env.CONNECTOR_PUBLIC_URL?.trim();
  if (!rawUrl) throw new Error('CONNECTOR_PUBLIC_URL is required');
  const publicUrl = new URL(rawUrl);
  if (publicUrl.protocol !== 'https:' && !isLocalHost(publicUrl.hostname)) {
    throw new Error('CONNECTOR_PUBLIC_URL must use https (except localhost)');
  }

  const port = Number(env.CONNECTOR_PORT ?? '3030');
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`CONNECTOR_PORT is invalid: ${env.CONNECTOR_PORT}`);
  }

  const allowedRedirectUris = (
    env.CONNECTOR_ALLOWED_REDIRECT_URIS ??
    'https://claude.ai/api/mcp/auth_callback,https://claude.com/api/mcp/auth_callback'
  )
    .split(',')
    .map((u) => u.trim())
    .filter(Boolean);
  for (const uri of allowedRedirectUris) {
    if (!URL.canParse(uri) || !/^https?:$/.test(new URL(uri).protocol)) {
      throw new Error(
        `CONNECTOR_ALLOWED_REDIRECT_URIS has an invalid URL: ${uri}`,
      );
    }
  }

  return {
    publicUrl,
    host: env.CONNECTOR_HOST?.trim() || '127.0.0.1',
    port,
    dataDir:
      env.CONNECTOR_DATA_DIR?.trim() ||
      join(home, 'Library', 'Application Support', 'apple-events-connector'),
    allowedRedirectUris,
    requireWriteConfirmation:
      env.CONNECTOR_REQUIRE_WRITE_CONFIRMATION === 'true',
  };
}
