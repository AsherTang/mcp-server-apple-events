import { loadConfig } from './config.js';

describe('loadConfig', () => {
  const base = { CONNECTOR_PUBLIC_URL: 'https://mini.example.ts.net' };

  it('applies defaults', () => {
    const config = loadConfig(base, '/Users/me');
    expect(config.publicUrl.href).toBe('https://mini.example.ts.net/');
    expect(config.host).toBe('127.0.0.1');
    expect(config.port).toBe(3030);
    expect(config.dataDir).toBe(
      '/Users/me/Library/Application Support/apple-events-connector',
    );
    expect(config.allowedRedirectUris).toEqual([
      'https://claude.ai/api/mcp/auth_callback',
      'https://claude.com/api/mcp/auth_callback',
    ]);
    expect(config.requireWriteConfirmation).toBe(false);
  });

  it('requires a public URL', () => {
    expect(() => loadConfig({}, '/Users/me')).toThrow(
      'CONNECTOR_PUBLIC_URL is required',
    );
  });

  it('rejects a plain-http public URL on a non-local host', () => {
    expect(() =>
      loadConfig({ CONNECTOR_PUBLIC_URL: 'http://example.com' }, '/h'),
    ).toThrow(/https/);
  });

  it('accepts http for localhost', () => {
    const config = loadConfig(
      { CONNECTOR_PUBLIC_URL: 'http://localhost:3030' },
      '/h',
    );
    expect(config.publicUrl.origin).toBe('http://localhost:3030');
  });

  it('parses overrides', () => {
    const config = loadConfig(
      {
        ...base,
        CONNECTOR_PORT: '4000',
        CONNECTOR_HOST: '0.0.0.0',
        CONNECTOR_DATA_DIR: '/tmp/x',
        CONNECTOR_ALLOWED_REDIRECT_URIS:
          ' https://a.com/cb, http://localhost/cb ,',
        CONNECTOR_REQUIRE_WRITE_CONFIRMATION: 'true',
      },
      '/h',
    );
    expect(config.port).toBe(4000);
    expect(config.host).toBe('0.0.0.0');
    expect(config.dataDir).toBe('/tmp/x');
    expect(config.allowedRedirectUris).toEqual([
      'https://a.com/cb',
      'http://localhost/cb',
    ]);
    expect(config.requireWriteConfirmation).toBe(true);
  });

  it('rejects an invalid port', () => {
    expect(() => loadConfig({ ...base, CONNECTOR_PORT: 'abc' }, '/h')).toThrow(
      /CONNECTOR_PORT/,
    );
  });
});

it('rejects a malformed redirect allow-list entry', () => {
  expect(() =>
    loadConfig(
      {
        CONNECTOR_PUBLIC_URL: 'https://mini.example.ts.net',
        CONNECTOR_ALLOWED_REDIRECT_URIS: 'claude.ai',
      },
      '/h',
    ),
  ).toThrow(/CONNECTOR_ALLOWED_REDIRECT_URIS/);
});
