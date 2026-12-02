# Payzum SDK conformance harness

One fake Payzum API, every SDK, real HTTP over real TLS. It exists because the
four SDK unit suites all use a fake transport, and a fake transport cannot see
the failures that actually break integrations: a header encoded on the wrong
case, an id that was not percent-encoded, a body whose amount went through a
float, a `Retry-After` that was ignored, a timeout that never fired.

`CONTRACT.md` is the specification this harness enforces, row by row.

## Run it

```bash
# server (HTTPS, test CA in certs/)
node server/server.mjs

# one SDK
CURL_CA_BUNDLE=$PWD/certs/ca.crt CONFORMANCE_CA=$PWD/certs/ca.crt \
  php -d curl.cainfo=$PWD/certs/ca.crt runners/php/run.php > /tmp/php.json

# or all of them, then compare
./run-all.sh
```

The server binds **127.0.0.1 by default**. The control plane (`/__reset`,
`/__scenario`, `/__requests`) is unauthenticated, so any non-loopback bind
requires `CONFORMANCE_CONTROL_TOKEN`, and the runners send it:

```bash
CONFORMANCE_HOST=0.0.0.0 CONFORMANCE_CONTROL_TOKEN=$(openssl rand -hex 16) \
  node server/server.mjs
```

To run the server and both runners inside Docker:

```bash
docker compose up --abort-on-container-exit
```

Compose binds the server to the container network, so it sets
`CONFORMANCE_CONTROL_TOKEN` for the server and the runners (override it in the
environment). The server refuses a non-loopback bind without one, and the
published port stays on host loopback.

## Why HTTPS and a CA

The SDKs refuse a `http://` base URL on purpose: the API key travels in a
header. Rather than add an exception that production code could reach, the
harness serves real TLS from a throwaway CA committed in `certs/`. Each runtime
trusts it through the mechanism it already supports:

| Runtime | Variable |
|---|---|
| curl / PHP | `CURL_CA_BUNDLE`, or `curl.cainfo` |
| Node | `NODE_EXTRA_CA_CERTS` |
| Go | `SSL_CERT_FILE` |
| Ruby | `SSL_CERT_FILE` or `cert_store` |
| .NET | `SSL_CERT_FILE` / mounted bundle |
| Java | `javax.net.ssl.trustStore` |

The certificates are test-only. `certs/gen.sh` generates them (run automatically
by `run-all.sh` when missing) and the CA is **name-constrained to
`localhost`/`conformance`/`127.0.0.1`**, so even its private key cannot
impersonate a real host. Never install `ca.crt` in a system trust store: the
runners build an isolated cert pool that contains only this CA.

## Control plane

| Endpoint | Purpose |
|---|---|
| `POST /__reset` | clear scenarios, counters and the request log |
| `POST /__scenario` | `{"names":["create_500_with_key"],"repeatLast":true}` arms the engine |
| `GET /__requests` | every request, with method, path, headers and **raw body** |
| `GET /__calls` | attempts per scenario, to assert exact call counts |
| `POST /__sign-ipn` | `{"scheme":"payment_ipn","eventAt":<epoch>}` → signed body + headers |
| `POST /__deliver-ipn` | POSTs a signed IPN to a **loopback** URL (for example apps) |

While a scenario is armed it owns every `/v1/*` response, so a retry test works
against whichever endpoint the SDK calls.

## Adding a language

1. Write `runners/<lang>/run.<ext>` against the SDK's public API.
2. Emit `{"sdk":"<lang>","checks":[{"name","ok","detail"}]}` on stdout.
3. Use the same check names as PHP — `compare.mjs` fails a language that skips one,
   so parity cannot rot silently.
