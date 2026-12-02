// Deterministic scenarios for the Payzum API conformance server.
//
// Each scenario is a list of steps. A request consumes the next step; the last
// step repeats forever once the list is exhausted, so a client that retries
// more than the contract allows keeps getting the same answer instead of
// accidentally succeeding.
//
// `sent` counts attempts of the current scenario so tests can assert exactly
// how many HTTP calls an SDK made.

export const SCENARIOS = {
  // Happy path: pay_currency "all" makes the 201 a draft. pay_address,
  // pay_amount and pay_currency are null; payment_id is final.
  create_ok_draft: [
    {
      status: 201,
      body: {
        payment_id: 'pzi_conf_draft_0001',
        payment_status: 'waiting',
        pay_address: null,
        price_amount: '__ECHO_PRICE__',
        price_currency: '__ECHO_CURRENCY__',
        pay_amount: null,
        pay_currency: null,
        actually_paid: 0,
        amount_received: 0,
        purchase_id: 'pzi_conf_draft_0001',
        network: null,
        network_precision: null,
        time_limit: '20:00:00',
        expiration_estimate_date: '2026-12-01T12:00:00.000Z',
        created_at: '2026-12-01T11:40:00.000Z',
        updated_at: '2026-12-01T11:40:00.000Z',
        order_id: '__ECHO_ORDER_ID__',
        order_description: null,
        ipn_callback_url: null,
        invoice_url: 'https://checkout.example/pzi_conf_draft_0001',
        success_url: null,
        cancel_url: null,
        smart_contract: null,
        burning_percent: null,
        payin_extra_id: null,
      },
    },
  ],

  // Money that a float cannot carry. Built as raw text, never JSON.stringify.
  decimals_18: [
    {
      status: 201,
      rawBody:
        '{"payment_id":"pzi_conf_dec_0001","payment_status":"waiting",' +
        '"price_amount":0.123456789012345678,"price_currency":"usd",' +
        '"pay_amount":0.999999999999999999,"pay_currency":"usdcmatic",' +
        '"actually_paid":12345678901234567890,"amount_received":12345678901234567890,' +
        '"invoice_url":"https://checkout.example/pzi_conf_dec_0001"}',
    },
  ],

  // RATE_LIMIT_EXCEEDED is retryable. Retry-After is honoured over backoff.
  rate_limit_then_ok: [
    {
      status: 429,
      headers: { 'retry-after': '1' },
      body: { statusCode: 429, code: 'RATE_LIMIT_EXCEEDED', message: 'Too many requests' },
    },
    { status: 201, body: { payment_id: 'pzi_conf_rl_0001', payment_status: 'waiting', pay_currency: null } },
  ],

  // QUOTA_EXCEEDED also arrives as a 429 and must NOT be retried.
  quota_exceeded: [
    { status: 429, body: { statusCode: 429, code: 'QUOTA_EXCEEDED', message: 'Too many open invoices' } },
  ],

  internal_then_ok: [
    { status: 500, body: { statusCode: 500, code: 'INTERNAL_ERROR', message: 'boom' } },
    { status: 200, body: { data: [], limit: 10, page: 0, pagesCount: 0, total: 0 } },
  ],

  rate_provider_down_then_ok: [
    { status: 503, body: { statusCode: 503, code: 'RATE_PROVIDER_DOWN', message: 'rates down' } },
    { status: 200, body: { data: [], limit: 10, page: 0, pagesCount: 0, total: 0 } },
  ],

  // A create with no Idempotency-Key must make exactly one call.
  create_500_no_key: [
    { status: 500, body: { statusCode: 500, code: 'INTERNAL_ERROR', message: 'boom' } },
  ],

  // With a key it may retry, but only after the ~60 s consistency window.
  create_500_with_key: [
    { status: 500, body: { statusCode: 500, code: 'INTERNAL_ERROR', message: 'boom' } },
    {
      status: 201,
      body: {
        payment_id: 'pzi_conf_key_0001',
        payment_status: 'waiting',
        pay_currency: null,
        invoice_url: 'https://checkout.example/pzi_conf_key_0001',
      },
    },
  ],

  // The API replayed an earlier idempotent request.
  idempotent_replay: [
    {
      status: 201,
      headers: { 'x-payzum-idempotent-replay': 'true' },
      body: { payment_id: 'pzi_conf_replay_0001', payment_status: 'waiting', pay_currency: null },
    },
  ],

  // A code the SDK has never seen. It must be surfaced, not swallowed.
  unknown_code: [
    { status: 400, body: { statusCode: 400, code: 'SOMETHING_NEW', message: 'undocumented' } },
  ],

  payment_not_found: [
    { status: 404, body: { statusCode: 404, code: 'PAYMENT_NOT_FOUND', message: 'not found' } },
  ],

  // Buyer surface shape: legacy `error` slug alongside the envelope.
  legacy_buyer_error: [
    { status: 404, body: { statusCode: 404, code: 'PAYMENT_NOT_FOUND', error: 'invalid_invoice_id', message: 'nope' } },
  ],

  // A proxy error page. Must become a transport/parse error, never a crash.
  html_502: [
    { status: 502, rawBody: '<html><body><h1>502 Bad Gateway</h1></body></html>', contentType: 'text/html' },
  ],

  // Slower than any sane client timeout.
  slow_body: [
    { status: 200, delayMs: 3000, body: { payment_id: 'pzi_conf_slow', payment_status: 'waiting' } },
  ],
};

export const DEFAULT_SCENARIO = 'create_ok_draft';
