<?php

declare(strict_types=1);

/**
 * Conformance runner for the PHP SDK — the reference implementation of the
 * parity checklist every other language must match.
 *
 * Talks to the conformance server over real HTTPS with the SDK's own transport.
 * Prints a JSON report on stdout so `compare.mjs` can diff languages.
 */

// The runner must work from the harness checkout and from an SDK checkout, so
// the sibling location comes from the environment when it is set.
$sdkRoot = getenv('CONFORMANCE_SDKS_ROOT') ?: __DIR__ . '/../../..';
require $sdkRoot . '/payzum-php/vendor/autoload.php';

use Payzum\Client;
use Payzum\Config;
use Payzum\Errors\ApiException;
use Payzum\Errors\ErrorCode;
use Payzum\Errors\PayzumException;
use Payzum\Errors\SignatureException;
use Payzum\Http\CurlTransport;
use Payzum\Http\TransportException;
use Payzum\Json;
use Payzum\PaymentStatus;
use Payzum\Webhooks\Verifier;

$base = getenv('CONFORMANCE_URL') ?: 'https://localhost:8443';
$ca = getenv('CONFORMANCE_CA') ?: __DIR__ . '/../../certs/ca.crt';
$key = str_repeat('k', 64);
$secret = getenv('CONFORMANCE_WEBHOOK_SECRET') ?: 'payzum_test_webhook_secret_do_not_use_in_production';

$checks = [];
$sleeps = [];

function check(string $name, bool $ok, string $detail = ''): void
{
    global $checks;
    $checks[] = ['name' => $name, 'ok' => $ok, 'detail' => $detail];
}

/**
 * Control-plane call, not part of the SDK.
 *
 * Aborts the run on any failure: a check computed from a control call that
 * silently returned null would report a misleading pass or fail.
 */
function control(string $base, string $ca, string $path, ?array $payload = null): array
{
    $headers = ['Content-Type: application/json'];
    $token = getenv('CONFORMANCE_CONTROL_TOKEN');
    if (is_string($token) && $token !== '') {
        $headers[] = 'x-conformance-token: ' . $token;
    }

    $ch = curl_init($base . $path);
    curl_setopt_array($ch, [
        CURLOPT_RETURNTRANSFER => true,
        CURLOPT_CAINFO => $ca,
        CURLOPT_HTTPHEADER => $headers,
        CURLOPT_TIMEOUT => 30,
    ]);
    if ($payload !== null) {
        curl_setopt($ch, CURLOPT_POST, true);
        curl_setopt($ch, CURLOPT_POSTFIELDS, json_encode($payload, JSON_THROW_ON_ERROR));
    }
    $raw = curl_exec($ch);
    $status = (int) curl_getinfo($ch, CURLINFO_RESPONSE_CODE);
    $error = curl_error($ch);
    curl_close($ch);

    if (!is_string($raw) || $status !== 200) {
        fwrite(STDERR, sprintf("runner aborted: control %s failed (HTTP %d) %s\n", $path, $status, $error));
        echo json_encode(['sdk' => 'php', 'checks' => [], 'total' => 0, 'failed' => 1]), "\n";
        exit(1);
    }

    $decoded = json_decode($raw, true);
    if (!is_array($decoded)) {
        fwrite(STDERR, "runner aborted: control $path returned non-JSON\n");
        echo json_encode(['sdk' => 'php', 'checks' => [], 'total' => 0, 'failed' => 1]), "\n";
        exit(1);
    }

    return $decoded;
}

function scenario(string $base, string $ca, string $name): void
{
    control($base, $ca, '/__scenario', ['names' => [$name]]);
}

function reset_all(string $base, string $ca): void
{
    control($base, $ca, '/__reset', []);
}

/** A client wired to the conformance server, with backoff captured instead of slept. */
function client(string $base, string $key): Client
{
    global $sleeps;
    $sleeper = function (int $seconds) use (&$sleeps): void { $sleeps[] = $seconds; };

    return new Client(new Config($key, $base, 2, 3), new CurlTransport(), $sleeper);
}

// ------------------------------------------------------------ create flow

reset_all($base, $ca);
scenario($base, $ca, 'create_ok_draft');
$c = client($base, $key);
$draft = $c->request('POST', '/v1/payment', json: [
    'price_amount' => '49.99',
    'price_currency' => 'usd',
    'pay_currency' => 'all',
    'order_id' => 'conf-draft-1',
], exactNumericFields: ['price_amount'], retryable: false);

check('create_draft_payment_id', ($draft['payment_id'] ?? null) === 'pzi_conf_draft_0001');
check('create_draft_pay_currency_null', array_key_exists('pay_currency', $draft) && $draft['pay_currency'] === null);
check('create_draft_invoice_url', str_starts_with((string) ($draft['invoice_url'] ?? ''), 'https://'));

$requests = control($base, $ca, '/__requests');
$last = end($requests);
$sent = is_array($last) ? $last : ['body' => '', 'headers' => []];
check('outbound_price_amount_is_json_number', str_contains($sent['body'], '"price_amount":49.99'), $sent['body']);
check('outbound_amount_keeps_digits', !str_contains($sent['body'], '"price_amount":"'));
check('outbound_order_id_stays_a_string', str_contains($sent['body'], '"order_id":"conf-draft-1"'), $sent['body']);
check('api_key_header_present', ($sent['headers']['x-api-key'] ?? '') === $key);
check('user_agent_names_the_sdk', str_starts_with($sent['headers']['user-agent'] ?? '', 'payzum-php/'));

// ---------------------------------------------------------------- decimals

reset_all($base, $ca);
scenario($base, $ca, 'decimals_18');
$c = client($base, $key);
$dec = $c->request('POST', '/v1/payment', json: ['price_amount' => '0.123456789012345678', 'price_currency' => 'usd', 'pay_currency' => 'all'], exactNumericFields: ['price_amount'], retryable: false);
check('decimals_inbound_preserved', ($dec['price_amount'] ?? null) === '0.123456789012345678', var_export($dec['price_amount'] ?? null, true));
check('bigint_inbound_preserved', ($dec['actually_paid'] ?? null) === '12345678901234567890', var_export($dec['actually_paid'] ?? null, true));

// ------------------------------------------------------------------ retries

reset_all($base, $ca);
scenario($base, $ca, 'rate_limit_then_ok');
$sleeps = [];
$c = client($base, $key);
$c->request('GET', '/v1/payment');
$calls = control($base, $ca, '/__calls');
check('retry_rate_limit_then_ok', ($calls['rate_limit_then_ok'] ?? 0) === 2, (string) ($calls['rate_limit_then_ok'] ?? 0));
check('retry_honours_retry_after', ($sleeps[0] ?? 0) >= 1, json_encode($sleeps));

reset_all($base, $ca);
scenario($base, $ca, 'quota_exceeded');
$sleeps = [];
$c = client($base, $key);
$quotaRetryable = null;
try {
    $c->request('GET', '/v1/payment');
} catch (ApiException $e) {
    $quotaRetryable = $e->isRetryable();
}
$calls = control($base, $ca, '/__calls');
check('quota_exceeded_not_retried', ($calls['quota_exceeded'] ?? 0) === 1 && $quotaRetryable === false, json_encode($calls));

reset_all($base, $ca);
scenario($base, $ca, 'internal_then_ok');
$c = client($base, $key);
$c->request('GET', '/v1/payment');
$calls = control($base, $ca, '/__calls');
check('internal_error_retried', ($calls['internal_then_ok'] ?? 0) === 2);

reset_all($base, $ca);
scenario($base, $ca, 'rate_provider_down_then_ok');
$c = client($base, $key);
$c->request('GET', '/v1/payment');
$calls = control($base, $ca, '/__calls');
check('rate_provider_down_retried', ($calls['rate_provider_down_then_ok'] ?? 0) === 2);

// --------------------------------------------------- create idempotency rules

reset_all($base, $ca);
scenario($base, $ca, 'create_500_no_key');
$sleeps = [];
$c = client($base, $key);
$createFailed = false;
try {
    $c->createPayment(['price_amount' => '1.00', 'price_currency' => 'usd', 'pay_currency' => 'all']);
} catch (ApiException) {
    // Expected: the scenario answers 500 and, without a key, it must surface.
    $createFailed = true;
}
$calls = control($base, $ca, '/__calls');
check('create_without_key_not_retried', $createFailed && ($calls['create_500_no_key'] ?? 0) === 1, json_encode($calls));
check('create_without_key_sleeps_not_at_all', $sleeps === [], json_encode($sleeps));

reset_all($base, $ca);
scenario($base, $ca, 'create_500_with_key');
$sleeps = [];
$c = client($base, $key);
$c->createPayment(['price_amount' => '1.00', 'price_currency' => 'usd', 'pay_currency' => 'all'], 'conf-order-1');
$calls = control($base, $ca, '/__calls');
$requests = control($base, $ca, '/__requests');
check('create_with_key_retried', ($calls['create_500_with_key'] ?? 0) === 2, json_encode($calls));
check('create_with_key_waits_consistency_window', ($sleeps[0] ?? 0) >= Client::consistencyWindowSeconds(), json_encode($sleeps));
check('idempotency_key_header_sent', ($requests[0]['headers']['idempotency-key'] ?? null) === 'conf-order-1');

// --------------------------------------------------------------- error shapes

reset_all($base, $ca);
scenario($base, $ca, 'unknown_code');
$c = client($base, $key);
$unknown = null;
try {
    $c->request('GET', '/v1/payment/conf-x');
} catch (ApiException $e) {
    $unknown = $e;
}
check('unknown_code_surfaced', $unknown !== null && $unknown->rawCode === 'SOMETHING_NEW' && $unknown->errorCode === null);

reset_all($base, $ca);
scenario($base, $ca, 'payment_not_found');
$c = client($base, $key);
$notFound = null;
try {
    $c->request('GET', '/v1/payment/conf-notfound');
} catch (ApiException $e) {
    $notFound = $e;
}
check('payment_not_found_maps', $notFound?->errorCode === ErrorCode::PaymentNotFound && $notFound?->statusCode === 404);

reset_all($base, $ca);
scenario($base, $ca, 'legacy_buyer_error');
$c = client($base, $key);
$legacy = null;
try {
    $c->request('GET', '/v1/payment/conf-notfound');
} catch (ApiException $e) {
    $legacy = $e;
}
check('legacy_buyer_error_slug', $legacy?->legacySlug === 'invalid_invoice_id');

reset_all($base, $ca);
scenario($base, $ca, 'html_502');
$c = client($base, $key);
$htmlFailed = false;
try {
    $c->request('GET', '/v1/payment/conf-x');
} catch (ApiException|PayzumException) {
    $htmlFailed = true;
}
check('html_502_is_error', $htmlFailed);

reset_all($base, $ca);
scenario($base, $ca, 'slow_body');
$c = client($base, $key);
$timedOut = false;
try {
    $c->request('GET', '/v1/payment/conf-x', retryable: false);
} catch (TransportException) {
    $timedOut = true;
} catch (PayzumException) {
    $timedOut = true;
}
check('timeout_is_transport_error', $timedOut);

// ------------------------------------------------------------ public surface

reset_all($base, $ca);
$c = client($base, $key);
$status = $c->request('GET', '/v1/status', authenticated: false);
$requests = control($base, $ca, '/__requests');
check('health_is_unauthenticated', ($status['status'] ?? null) === 'ok' && !isset($requests[0]['headers']['x-api-key']));

$currencies = $c->request('GET', '/v1/currencies', authenticated: false);
check('currencies_reads_detailed', isset($currencies['currencies_detailed'][0]['chain'], $currencies['currencies_detailed'][0]['code']));

$list = $c->request('GET', '/v1/payment');
check('list_returns_pagination', isset($list['pagesCount'], $list['total']));

$invoice = $c->request('GET', '/v1/invoices/pzi_conf_draft_0001/status', authenticated: false);
check('buyer_surface_status', ($invoice['status'] ?? null) === 'paid');

// ------------------------------------------------------------------ statuses

check('status_merchant_finished', PaymentStatus::fromMerchant('finished') === PaymentStatus::Finished);
check('status_buyer_overpaid_is_finished', PaymentStatus::fromBuyer('overpaid') === PaymentStatus::Finished);
check('status_buyer_cancelled_is_failed', PaymentStatus::fromBuyer('cancelled') === PaymentStatus::Failed);
check('status_only_finished_is_paid', PaymentStatus::Finished->isPaid() && !PaymentStatus::PartiallyPaid->isPaid());
check('status_finished_is_terminal', PaymentStatus::Finished->isTerminal() && !PaymentStatus::Waiting->isTerminal());
$unknownStatusThrows = false;
try {
    PaymentStatus::fromMerchant('unconfirmed');
} catch (PayzumException) {
    $unknownStatusThrows = true;
}
check('status_unknown_throws', $unknownStatusThrows);

// ------------------------------------------------------------------- vectors

$sdksRoot = getenv('CONFORMANCE_SDKS_ROOT') ?: __DIR__ . '/../../..';
$vectorsPath = $sdksRoot . '/payzum-openapi/vectors/webhook-signatures.json';
$corpusText = is_file($vectorsPath) ? file_get_contents($vectorsPath) : false;
$corpus = is_string($corpusText) ? json_decode($corpusText, true) : null;
if (!is_array($corpus)) {
    fwrite(STDERR, "runner aborted: cannot read the vector corpus at $vectorsPath\n");
    echo json_encode(['sdk' => 'php', 'checks' => [], 'total' => 0, 'failed' => 1]), "\n";
    exit(1);
}
$verifier = new Verifier($corpus['secret'], $corpus['replay_window_seconds']);
$now = 1788000000;

$map = [
    'payment_ipn' => ['verifyPaymentIpn', 'x-nowpayments-sig'],
    'coinpayments_ipn' => ['verifyCoinPaymentsIpn', 'HMAC'],
    'mass_payout' => ['verifyMassPayout', 'X-Payzum-Signature'],
];

foreach ($map as $scheme => [$method, $header]) {
    $allOk = true;
    foreach ($corpus['schemes'][$scheme]['cases'] as $case) {
        try {
            $scheme === 'coinpayments_ipn'
                ? $verifier->{$method}($case['body'], [$header => $case['signature']])
                : $verifier->{$method}($case['body'], [$header => $case['signature']], $now);
            $accepted = true;
        } catch (SignatureException) {
            $accepted = false;
        }
        if ($accepted !== $case['valid']) {
            $allOk = false;
        }
    }
    foreach ($corpus['schemes'][$scheme]['replay_cases'] as $case) {
        try {
            $verifier->{$method}($case['body'], [$header => $case['signature']], $case['now']);
            $accepted = true;
        } catch (SignatureException) {
            $accepted = false;
        }
        if ($accepted !== $case['accept']) {
            $allOk = false;
        }
    }
    check('vectors_' . $scheme, $allOk && $corpus['schemes'][$scheme]['cases'] !== []);
}

$validIpn = $corpus['schemes']['payment_ipn']['cases'][0];
$crossRejected = false;
try {
    $verifier->verifyPaymentIpn($validIpn['body'], ['X-Payzum-Signature' => $validIpn['signature']], $now);
} catch (SignatureException $e) {
    $crossRejected = $e->reason === SignatureException::REASON_MISSING_HEADER;
}
check('cross_scheme_header_rejected', $crossRejected);

$sign = control($base, $ca, '/__sign-ipn', ['scheme' => 'payment_ipn', 'eventAt' => time()]);
try {
    $fromServer = $verifier->verifyPaymentIpn($sign['body'], $sign['headers'], time());
    check('server_signed_ipn_verifies', ($fromServer['payment_status'] ?? null) === 'finished');
} catch (SignatureException $e) {
    check('server_signed_ipn_verifies', false, $e->getMessage());
}

$stale = control($base, $ca, '/__sign-ipn', ['scheme' => 'payment_ipn', 'eventAt' => time() - 700]);
$staleRejected = null;
try {
    $verifier->verifyPaymentIpn($stale['body'], $stale['headers'], time());
} catch (SignatureException $e) {
    $staleRejected = $e->reason;
}
check('stale_event_rejected', $staleRejected === SignatureException::REASON_STALE_EVENT, (string) $staleRejected);

$future = control($base, $ca, '/__sign-ipn', ['scheme' => 'payment_ipn', 'eventAt' => time() + 700]);
$futureRejected = null;
try {
    $verifier->verifyPaymentIpn($future['body'], $future['headers'], time());
} catch (SignatureException $e) {
    $futureRejected = $e->reason;
}
check('future_event_rejected', $futureRejected === SignatureException::REASON_STALE_EVENT, (string) $futureRejected);

$cgiOk = true;
foreach (['X-NowPayments-Sig', 'x-nowpayments-sig', 'HTTP_X_NOWPAYMENTS_SIG'] as $variant) {
    try {
        $verifier->verifyPaymentIpn($validIpn['body'], [$variant => $validIpn['signature']], $now);
    } catch (SignatureException) {
        $cgiOk = false;
    }
}
check('header_case_and_cgi_variants', $cgiOk);
check('event_id_read', $verifier->eventId(['X-Payzum-Event-Id' => 'ipn_abc']) === 'ipn_abc');

$mismatch = control($base, $ca, '/__sign-ipn', ['scheme' => 'payment_ipn', 'eventAt' => time(), 'headerEventId' => 'ipn_forged']);
$mismatchRejected = false;
try {
    $verifier->verifyPaymentIpn($mismatch['body'], $mismatch['headers'], time());
} catch (SignatureException $e) {
    $mismatchRejected = $e->reason === SignatureException::REASON_BAD_SIGNATURE;
}
check('unsigned_event_id_rejected', $mismatchRejected);
check('ipn_event_types_are_five', count(Verifier::IPN_EVENT_TYPES) === 5
    && in_array('wrong_token_received', Verifier::IPN_EVENT_TYPES, true)
    && !in_array('invoice.partial', Verifier::IPN_EVENT_TYPES, true));

// -------------------------------------------------------------- local guards

$shortKey = false;
try {
    new Config('too-short');
} catch (PayzumException) {
    $shortKey = true;
}
check('short_api_key_rejected', $shortKey);

$httpRejected = false;
try {
    new Config($key, 'http://merchant.payzum.com');
} catch (PayzumException) {
    $httpRejected = true;
}
check('plain_http_rejected', $httpRejected);

$payzum = new \Payzum\Payzum($key, $base, new CurlTransport());

/** True when the call is rejected locally with a PayzumException. */
function rejects(callable $call): bool
{
    try {
        $call();
    } catch (PayzumException) {
        return true;
    }

    return false;
}

$guards = rejects(fn () => $payzum->payments->create('49.99', 'usd', 'all', pricingMode: 'direct'))
    && rejects(fn () => $payzum->payments->list(sortBy: 'nonsense'))
    && rejects(fn () => $payzum->invoices->status('not-an-id'))
    && rejects(fn () => $payzum->payments->create('not-a-number', 'usd', 'all'));
check('resource_guards_reject_bad_input', $guards);

// -------------------------------------------------------------------- report

$failed = array_values(array_filter($checks, static fn (array $c): bool => !$c['ok']));
$report = [
    'sdk' => 'php',
    'base' => $base,
    'total' => count($checks),
    'failed' => count($failed),
    'checks' => $checks,
];

fwrite(STDERR, sprintf("[php] %d checks, %d failed\n", count($checks), count($failed)));
foreach ($failed as $f) {
    fwrite(STDERR, "  FAIL {$f['name']} {$f['detail']}\n");
}

echo json_encode($report, JSON_PRETTY_PRINT | JSON_UNESCAPED_SLASHES), "\n";
exit(count($failed) === 0 ? 0 : 1);
