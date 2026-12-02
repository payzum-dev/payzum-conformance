// Payzum API conformance server.
//
// A tiny, dependency-free HTTPS server that behaves like the parts of the
// Payzum API the SDKs touch, plus a request recorder. SDKs talk to it with
// their real transport, over TLS, so the things a unit test with a fake
// transport cannot see are actually exercised: header encoding, URL encoding,
// timeouts, Retry-After, keep-alive and the exact bytes of the JSON body.
//
// Control plane (not part of the API):
//   POST /__reset                      clear the scenario queue and request log
//   POST /__scenario                   {"names": [...], "repeatLast": true}
//   GET  /__requests                   recorded requests (raw bodies included)
//   GET  /__calls                      per-scenario attempt counter
//   POST /__sign-ipn                   {"scheme", "eventAt"?, "now"?} -> signed body
//   POST /__deliver-ipn                {"url", "scheme"} -> POSTs a signed IPN
//
// Every API request consumes the next step of the queued scenario.

import https from 'node:https'
import crypto from 'node:crypto'
import { readFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { SCENARIOS, DEFAULT_SCENARIO } from './scenarios.mjs'

const HERE = dirname(fileURLToPath(import.meta.url))
const PORT = Number(process.env.CONFORMANCE_PORT ?? 8443)
// Loopback by default. The harness serves a fake API and an unauthenticated
// control plane; exposing it on every interface is a decision an operator has to
// make explicitly.
const HOST = process.env.CONFORMANCE_HOST ?? '127.0.0.1'
// When set, every /__* request must carry it. Required for any non-loopback bind.
const CONTROL_TOKEN = process.env.CONFORMANCE_CONTROL_TOKEN ?? ''

const state = {
  queue: [],
  repeatLast: true,
  active: null,
  // Only an explicit /__scenario arms the scenario engine. Without this a
  // plain request would consume a scenario set up for a later test.
  armed: false,
  attempts: {},
  requests: [],
  ipnSecret: process.env.CONFORMANCE_WEBHOOK_SECRET ?? 'payzum_test_webhook_secret_do_not_use_in_production',
}

function nextScenario() {
  if (state.queue.length > 0) {
    state.active = state.queue.shift()
  } else if (!state.repeatLast) {
    state.active = DEFAULT_SCENARIO
  }
  state.active = state.active ?? DEFAULT_SCENARIO
  if (!SCENARIOS[state.active]) {
    state.active = DEFAULT_SCENARIO
  }
  state.attempts[state.active] = (state.attempts[state.active] ?? 0) + 1
  const steps = SCENARIOS[state.active]
  const index = Math.min(state.attempts[state.active] - 1, steps.length - 1)
  return { name: state.active, step: steps[index], attempt: state.attempts[state.active] }
}

// Scenario bodies are plain JSON. Amounts that a float cannot carry are written
// as `rawBody` text in scenarios.mjs, never passed through here.
function encodeBody(body) {
  return JSON.stringify(body)
}

// Bodies on the control plane come from the runners. A malformed one must be a
// 400 for that request, not an exception that takes the whole harness down.
class BadRequest extends Error {
  status = 400
}

class PayloadTooLarge extends BadRequest {
  status = 413
}

function parseControlBody(rawBody) {
  if (!rawBody) return {}
  try {
    const parsed = JSON.parse(rawBody)
    if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
      throw new BadRequest('control body must be a JSON object')
    }
    return parsed
  } catch (error) {
    if (error instanceof BadRequest) throw error
    throw new BadRequest(`malformed control body: ${error.message}`)
  }
}

const LOOPBACK_HOSTS = new Set(['127.0.0.1', 'localhost', '[::1]'])
// A test app answers in milliseconds; a hung target must not hang the harness.
const DELIVERY_TIMEOUT_MS = 10_000
// Nothing the SDKs send is anywhere near this.
const MAX_BODY_BYTES = 1 << 20

function sendJson(res, status, payload, extraHeaders = {}) {
  const text = typeof payload === 'string' ? payload : encodeBody(payload)
  res.writeHead(status, {
    'content-type': 'application/json',
    'content-length': Buffer.byteLength(text),
    ...extraHeaders,
  })
  res.end(text)
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = []
    let size = 0
    req.on('data', (c) => {
      size += c.length
      // Keep draining but stop buffering, so the client still gets a 413
      // instead of a reset connection.
      if (size <= MAX_BODY_BYTES) chunks.push(c)
    })
    req.on('end', () => {
      if (size > MAX_BODY_BYTES) {
        reject(new PayloadTooLarge('request body too large'))
        return
      }
      resolve(Buffer.concat(chunks).toString('utf8'))
    })
    req.on('error', reject)
  })
}

function rawHeaders(req) {
  const out = {}
  for (const [k, v] of Object.entries(req.headers)) {
    out[k.toLowerCase()] = Array.isArray(v) ? v.join(', ') : String(v ?? '')
  }
  return out
}

function sortedStringify(value) {
  if (value === null || typeof value !== 'object') return JSON.stringify(value)
  if (Array.isArray(value)) return '[' + value.map(sortedStringify).join(',') + ']'
  const keys = Object.keys(value).sort()
  return '{' + keys.map((k) => JSON.stringify(k) + ':' + sortedStringify(value[k])).join(',') + '}'
}

function signPaymentIpn(body, secret) {
  return crypto.createHmac('sha512', secret).update(body, 'utf8').digest('hex')
}

function paymentIpn(ts, headerEventId) {
  const payload = {
    payment_id: 'pzi_conf_ipn_0001',
    payment_status: 'finished',
    price_amount: '49.99',
    price_currency: 'usd',
    pay_amount: '49.99',
    pay_currency: 'usdcmatic',
    actually_paid: '49.99',
    amount_received: '49.99',
    order_id: 'conf-ipn',
    event_at: ts,
    event_id: 'ipn_conf_0001',
  }
  const body = sortedStringify(payload)
  return {
    body,
    headers: {
      'content-type': 'application/json',
      'x-nowpayments-sig': signPaymentIpn(body, state.ipnSecret),
      'x-payzum-event-id': headerEventId ?? payload.event_id,
    },
  }
}

function massPayout(ts, headerEventId) {
  const payload = { eventAt: ts, eventId: 'mpe_conf_0001', status: 'finished', amount: '10.00' }
  const body = JSON.stringify(payload)
  return {
    body,
    headers: {
      'content-type': 'application/json',
      'x-payzum-signature': crypto.createHmac('sha256', state.ipnSecret).update(body, 'utf8').digest('hex'),
      'x-payzum-event-id': headerEventId ?? payload.eventId,
    },
  }
}

function coinpaymentsIpn() {
  const body = 'ipn_version=1.0&ipn_id=cp_conf_0001&status=100&amount1=49.99'
  return {
    body,
    headers: {
      'content-type': 'application/x-www-form-urlencoded',
      hmac: crypto.createHmac('sha512', state.ipnSecret).update(body, 'utf8').digest('hex'),
    },
  }
}

// `headerEventId` overrides the unsigned x-payzum-event-id header, so a runner
// can prove a header that disagrees with the signed id is rejected.
function buildIpn(scheme, eventAt, headerEventId) {
  const ts = eventAt ?? Math.floor(Date.now() / 1000)

  if (scheme === 'payment_ipn') return paymentIpn(ts, headerEventId)
  if (scheme === 'mass_payout') return massPayout(ts, headerEventId)
  if (scheme === 'coinpayments_ipn') return coinpaymentsIpn()

  throw new Error(`unknown scheme: ${scheme}`)
}

function echo(value, body, fallback) {
  if (value === '__ECHO_PRICE__') return body.price_amount ?? fallback
  if (value === '__ECHO_CURRENCY__') return body.price_currency ?? fallback
  if (value === '__ECHO_ORDER_ID__') return body.order_id ?? null
  return value
}

async function handleScenario(req, res, rawBody) {
  const { step } = nextScenario()

  if (step.delayMs) {
    await new Promise((r) => setTimeout(r, step.delayMs))
  }

  const type = step.contentType ?? 'application/json'
  let text

  if (step.rawBody !== undefined) {
    text = step.rawBody
  } else if (typeof step.body === 'string') {
    text = step.body
  } else {
    let body = step.body ?? {}
    try {
      const sent = rawBody ? JSON.parse(rawBody) : {}
      body = Object.fromEntries(
        Object.entries(body).map(([k, v]) => [k, echo(v, sent, null)]),
      )
    } catch {
      // A malformed request body still gets a deterministic response.
    }
    text = encodeBody(body)
  }

  res.writeHead(step.status, {
    'content-type': type,
    'content-length': Buffer.byteLength(text),
    ...(step.headers ?? {}),
  })
  res.end(text)
}

function tokenMatches(provided) {
  const given = Buffer.from(String(provided ?? ''))
  const expected = Buffer.from(CONTROL_TOKEN)
  return given.length === expected.length && crypto.timingSafeEqual(given, expected)
}

function resetState() {
  state.queue = []
  state.repeatLast = true
  state.active = null
  state.armed = false
  state.attempts = {}
  state.requests = []
}

function armScenario(parsed) {
  const names = Array.isArray(parsed.names) ? parsed.names.filter((n) => typeof n === 'string') : []
  const unknown = names.filter((n) => !SCENARIOS[n])
  if (unknown.length > 0) {
    // A typo would otherwise silently fall back to the default scenario and
    // turn a retry test into a happy-path test that "passes".
    throw new BadRequest(`unknown scenario(s): ${unknown.join(', ')}`)
  }
  state.queue = [...names]
  state.repeatLast = parsed.repeatLast !== false
  state.active = state.queue.shift() ?? DEFAULT_SCENARIO
  state.attempts = {}
  state.armed = true
  return state.active
}

function signedFrom(parsed) {
  try {
    return buildIpn(parsed.scheme ?? 'payment_ipn', parsed.eventAt, parsed.headerEventId)
  } catch (error) {
    throw new BadRequest(error.message)
  }
}

async function deliverIpn(res, parsed) {
  const signed = signedFrom(parsed)

  let target
  try {
    target = new URL(String(parsed.url ?? ''))
  } catch {
    return sendJson(res, 400, { delivered: false, error: 'url is not a valid absolute URL' })
  }

  // A delivery target is a test app on this host, never an arbitrary URL:
  // without this the harness is an SSRF primitive. (WHATWG URL keeps the
  // brackets on an IPv6 hostname, hence "[::1]".)
  if (!['http:', 'https:'].includes(target.protocol) || !LOOPBACK_HOSTS.has(target.hostname)) {
    return sendJson(res, 400, { delivered: false, error: 'delivery target must be loopback' })
  }

  try {
    const response = await fetch(target, {
      method: 'POST',
      headers: signed.headers,
      body: signed.body,
      redirect: 'manual',
      signal: AbortSignal.timeout(DELIVERY_TIMEOUT_MS),
    })
    return sendJson(res, 200, { delivered: true, status: response.status, body: await response.text() })
  } catch (error) {
    return sendJson(res, 502, { delivered: false, error: String(error) })
  }
}

// Control plane. Returns true when it handled the request.
async function handleControl(req, res, pathname, rawBody) {
  if (CONTROL_TOKEN && !tokenMatches(req.headers['x-conformance-token'])) {
    sendJson(res, 401, { error: 'control plane requires x-conformance-token' })
    return true
  }

  switch (pathname) {
    case '/__reset':
      resetState()
      sendJson(res, 200, { ok: true })
      return true
    case '/__scenario':
      sendJson(res, 200, { active: armScenario(parseControlBody(rawBody)) })
      return true
    case '/__requests':
      sendJson(res, 200, state.requests)
      return true
    case '/__calls':
      sendJson(res, 200, state.attempts)
      return true
    case '/__sign-ipn':
      sendJson(res, 200, signedFrom(parseControlBody(rawBody)))
      return true
    case '/__deliver-ipn':
      await deliverIpn(res, parseControlBody(rawBody))
      return true
    default:
      sendJson(res, 404, { error: `unknown control endpoint ${pathname}` })
      return true
  }
}

const CURRENCIES = {
  currencies: ['usdcmatic', 'usdttrc20', 'btc'],
  currencies_detailed: [
    { code: 'usdcmatic', symbol: 'usdc', chain: 'matic', standard: 'erc20', min_amount_usd: '2', decimals: '6', contract_address: '0x2791bca1f2de4661ed88a30c99a7a9449aa84174' },
    { code: 'usdttrc20', symbol: 'usdt', chain: 'tron', standard: 'trc20', min_amount_usd: '100', decimals: '6', contract_address: 'TXLAQ63Xg1NAzckPwKHvzw7CSEmLMEqcdj' },
    { code: 'btc', symbol: 'btc', chain: 'bitcoin', standard: 'native', min_amount_usd: '250', decimals: '8', contract_address: null },
  ],
}

// Fixed public endpoints, unauthenticated on the real API.
function handlePublic(req, res, pathname, query) {
  if (pathname === '/v1/status') {
    return sendJson(res, 200, { status: 'ok', version: 'conformance' })
  }

  if (pathname === '/v1/currencies') {
    return sendJson(res, 200, CURRENCIES)
  }

  if (pathname === '/v1/estimate') {
    return sendJson(res, 200, {
      amount: query.amount ?? '0',
      currency_from: query.currency_from ?? 'usd',
      currency_to: query.currency_to ?? 'usdcmatic',
      estimated_amount: '1',
      min_amount_usd: '2',
      below_minimum: false,
    })
  }

  if (pathname === '/v1/min-amount') {
    return sendJson(res, 200, {
      currency_from: query.currency_from ?? 'usd',
      currency_to: query.currency_to ?? 'usdcmatic',
      min_amount: '2',
      min_amount_usd: '2',
    })
  }

  if (pathname.startsWith('/v1/invoices/') && pathname.endsWith('/status')) {
    return sendJson(res, 200, {
      id: pathname.split('/')[3] ?? '',
      status: 'paid',
      payAddress: '0xconf',
      payAmount: '49.99',
      payCurrency: 'usdcmatic',
      priceAmount: '49.99',
      priceCurrency: 'usd',
      amountReceived: '49.99',
      amountRemaining: '0',
      expiresAt: '2026-12-01T12:00:00.000Z',
    })
  }

  return null
}

// Merchant-surface payment endpoints.
function handlePayments(req, res, pathname, rawBody) {
  if (pathname === '/v1/payment' && req.method === 'GET') {
    return sendJson(res, 200, { data: [], limit: 10, page: 0, pagesCount: 0, total: 0 })
  }

  if (pathname === '/v1/payment' && req.method === 'POST') {
    return handleScenario(req, res, rawBody)
  }

  if (pathname.startsWith('/v1/payment/')) {
    let id
    try {
      id = decodeURIComponent(pathname.slice('/v1/payment/'.length))
    } catch {
      return sendJson(res, 400, { statusCode: 400, code: 'INVALID_REQUEST', message: 'malformed percent-encoding' })
    }
    if (id.includes('conf-notfound')) {
      return sendJson(res, 404, { statusCode: 404, code: 'PAYMENT_NOT_FOUND', message: 'not found' })
    }
    return sendJson(res, 200, {
      payment_id: id,
      payment_status: 'waiting',
      price_amount: 49.99,
      price_currency: 'usd',
      pay_currency: null,
    })
  }

  return null
}

async function route(req, res) {
  const url = new URL(req.url ?? '/', 'https://localhost')
  const pathname = url.pathname
  const query = Object.fromEntries(url.searchParams)
  const rawBody = await readBody(req)

  if (pathname.startsWith('/__')) {
    await handleControl(req, res, pathname, rawBody)
    return
  }

  state.requests.push({
    at: new Date().toISOString(),
    method: req.method,
    path: pathname,
    query,
    headers: rawHeaders(req),
    body: rawBody,
    scenario: state.active,
  })

  // While a scenario is armed it owns every /v1 response, so a retry test
  // works against any endpoint the SDK chooses to call.
  if (state.armed && pathname.startsWith('/v1/')) {
    await handleScenario(req, res, rawBody)
    return
  }

  if (handlePublic(req, res, pathname, query) !== null) return
  if ((await handlePayments(req, res, pathname, rawBody)) !== null) return

  sendJson(res, 404, { statusCode: 404, code: 'PAYMENT_NOT_FOUND', message: 'no such route' })
}

const LOOPBACK_BINDS = new Set(['127.0.0.1', 'localhost', '::1'])
if (!LOOPBACK_BINDS.has(HOST) && !CONTROL_TOKEN) {
  // The control plane can reset state and sign webhooks with the test secret.
  // Exposing it beyond loopback without a token is refused, not warned about.
  console.error(`[conformance] refusing to bind ${HOST} without CONFORMANCE_CONTROL_TOKEN`)
  process.exit(2)
}

const server = https.createServer(
  {
    key: readFileSync(process.env.CONFORMANCE_TLS_KEY ?? join(HERE, '..', 'certs', 'server.key')),
    cert: readFileSync(process.env.CONFORMANCE_TLS_CERT ?? join(HERE, '..', 'certs', 'server.crt')),
  },
  (req, res) => {
    route(req, res).catch((error) => {
      // One bad request must never take the harness down mid-run.
      const status = error instanceof BadRequest ? error.status : 500
      if (status === 500) console.error('[conformance] handler error:', error)
      if (!res.headersSent) {
        sendJson(res, status, { error: error instanceof Error ? error.message : String(error) })
      } else {
        res.destroy()
      }
    })
  },
)

server.listen(PORT, HOST, () => {
  console.log(`[conformance] listening on https://${HOST}:${PORT}`)
})
