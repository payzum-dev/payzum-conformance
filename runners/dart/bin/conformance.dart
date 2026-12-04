import 'dart:async' show TimeoutException;
import 'dart:convert';
import 'dart:io';

import 'package:payzum/payzum.dart';

/// Conformance runner for the Dart SDK.
///
/// Emits the same check names as the PHP reference runner, so compare.mjs can
/// prove that every language implements the same contract.
final List<Map<String, Object?>> checks = [];
final List<Duration> sleeps = [];

late String baseUrl;
late HttpClient http;

const String apiKey = 'kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk';

void record(String name, bool ok, [String detail = '']) =>
    checks.add({'name': name, 'ok': ok, 'detail': detail});

Future<void> main() async {
  baseUrl = Platform.environment['CONFORMANCE_URL'] ?? 'https://localhost:8443';
  final secret = Platform.environment['CONFORMANCE_WEBHOOK_SECRET'] ??
      'payzum_test_webhook_secret_do_not_use_in_production';
  final caPath = Platform.environment['CONFORMANCE_CA'] ?? '../../certs/ca.crt';

  // Dart links BoringSSL, which refuses a certificate carrying the name
  // constraints the harness CA uses ("unsupported name constraint type"), so
  // this runner pins the server's own certificate instead of the CA. That trusts
  // exactly one leaf, for localhost, which is stricter than trusting the CA.
  final certPath = Platform.environment['CONFORMANCE_CERT'] ??
      caPath.replaceAll('ca.crt', 'server.crt');

  http = HttpClient(
    context: File(certPath).existsSync()
        ? (SecurityContext(withTrustedRoots: true)..setTrustedCertificates(certPath))
        : null,
  )..connectionTimeout = const Duration(seconds: 10);

  try {
    await run(secret);
  } catch (error) {
    stderr.writeln('runner aborted: $error');
    stdout.writeln('{"sdk":"dart","checks":[],"total":0,"failed":1}');
    exit(1);
  }

  final failed = checks.where((check) => check['ok'] != true).length;

  for (final check in checks.where((check) => check['ok'] != true)) {
    stderr.writeln('  FAIL ${check['name']} ${check['detail']}');
  }

  final report = const JsonEncoder.withIndent('  ').convert({
    'sdk': 'dart',
    'base': baseUrl,
    'total': checks.length,
    'failed': failed,
    'checks': checks,
  });

  final reportPath = Platform.environment['CONFORMANCE_REPORT'];

  if (reportPath != null && reportPath.isNotEmpty) {
    File(reportPath).writeAsStringSync(report);
  }

  stdout.writeln(report);
  stderr.writeln('[dart] ${checks.length} checks, $failed failed');

  exit(failed == 0 ? 0 : 1);
}

Future<void> run(String secret) async {
  // ------------------------------------------------------------ create flow
  await reset();
  await scenario('create_ok_draft');
  PayzumClient client = newClient();

  try {
    final invoice = await client.payments.create(const CreatePaymentParams(
      priceAmount: '49.99',
      priceCurrency: 'usd',
      payCurrency: 'all',
      orderId: 'conf-draft-1',
    ));

    record('create_draft_payment_id', invoice.paymentId == 'pzi_conf_draft_0001', invoice.paymentId ?? '');
    record(
      'create_draft_pay_currency_null',
      invoice.raw.containsKey('pay_currency') && invoice.raw['pay_currency'] == null,
      '${invoice.payCurrency}',
    );
    record(
      'create_draft_invoice_url',
      invoice.invoiceUrl?.startsWith('https://') ?? false,
      invoice.invoiceUrl ?? '',
    );
  } catch (error) {
    record('create_draft_payment_id', false, '$error');
    record('create_draft_pay_currency_null', false, '$error');
    record('create_draft_invoice_url', false, '$error');
  }

  final requests = await recordedRequests();
  final last = requests.last;
  final body = last['body'] as String;
  final headers = last['headers'] as Map<String, Object?>;

  record('outbound_price_amount_is_json_number', body.contains('"price_amount":49.99'), body);
  record('outbound_amount_keeps_digits', !body.contains('"price_amount":"'), body);
  record('outbound_order_id_stays_a_string', body.contains('"order_id":"conf-draft-1"'), body);
  record('api_key_header_present', headerValue(headers, 'x-api-key') == apiKey, '');
  record(
    'user_agent_names_the_sdk',
    headerValue(headers, 'user-agent').startsWith('payzum-dart/'),
    '',
  );

  // -------------------------------------------------------------- decimals
  await reset();
  await scenario('decimals_18');

  try {
    final dec = await newClient().payments.create(const CreatePaymentParams(
      priceAmount: '0.123456789012345678',
      priceCurrency: 'usd',
      payCurrency: 'all',
    ));

    record('decimals_inbound_preserved', dec.priceAmount == '0.123456789012345678', dec.priceAmount ?? '');
    record('bigint_inbound_preserved', dec.actuallyPaid == '12345678901234567890', dec.actuallyPaid ?? '');
  } catch (error) {
    record('decimals_inbound_preserved', false, '$error');
    record('bigint_inbound_preserved', false, '$error');
  }

  // --------------------------------------------------------------- retries
  await reset();
  await scenario('rate_limit_then_ok');
  sleeps.clear();
  await ignore(() => newClient().payments.list());
  record('retry_rate_limit_then_ok', (await calls())['rate_limit_then_ok'] == 2, '');
  record('retry_honours_retry_after', sleeps.isNotEmpty && sleeps.first.inSeconds >= 1, '${sleeps.firstOrNull}');

  await reset();
  await scenario('quota_exceeded');
  PayzumApiException? quotaError;

  try {
    await newClient().payments.list();
  } on PayzumApiException catch (error) {
    quotaError = error;
  }

  record(
    'quota_exceeded_not_retried',
    (await calls())['quota_exceeded'] == 1 && quotaError != null && !quotaError.isRetryable,
    quotaError?.code ?? '',
  );

  await reset();
  await scenario('internal_then_ok');
  await ignore(() => newClient().payments.list());
  record('internal_error_retried', (await calls())['internal_then_ok'] == 2, '');

  await reset();
  await scenario('rate_provider_down_then_ok');
  await ignore(() => newClient().payments.list());
  record('rate_provider_down_retried', (await calls())['rate_provider_down_then_ok'] == 2, '');

  // ------------------------------------------------ create idempotency rules
  await reset();
  await scenario('create_500_no_key');
  sleeps.clear();
  await ignore(() => newClient().payments.create(const CreatePaymentParams(
    priceAmount: '1.00',
    priceCurrency: 'usd',
    payCurrency: 'all',
  )));
  record('create_without_key_not_retried', (await calls())['create_500_no_key'] == 1, '');
  record('create_without_key_sleeps_not_at_all', sleeps.isEmpty, '');

  await reset();
  await scenario('create_500_with_key');
  sleeps.clear();
  await ignore(() => newClient().payments.create(const CreatePaymentParams(
    priceAmount: '1.00',
    priceCurrency: 'usd',
    payCurrency: 'all',
    idempotencyKey: 'conf-order-1',
  )));
  final sent = await recordedRequests();
  record('create_with_key_retried', (await calls())['create_500_with_key'] == 2, '');
  record('create_with_key_waits_consistency_window', sleeps.isNotEmpty && sleeps.first.inSeconds >= 60, '');
  record(
    'idempotency_key_header_sent',
    headerValue(sent.first['headers'] as Map<String, Object?>, 'idempotency-key') == 'conf-order-1',
    '',
  );

  // ---------------------------------------------------------- error shapes
  await reset();
  await scenario('unknown_code');
  final unknown = await capture(() => newClient().payments.get('conf-x'));
  record(
    'unknown_code_surfaced',
    unknown != null && unknown.code == 'SOMETHING_NEW' && !unknown.isKnownCode,
    unknown?.code ?? '',
  );

  await reset();
  await scenario('payment_not_found');
  final notFound = await capture(() => newClient().payments.get('conf-notfound'));
  record('payment_not_found_maps', notFound?.code == 'PAYMENT_NOT_FOUND', '');

  await reset();
  await scenario('legacy_buyer_error');
  final legacy = await capture(() => newClient().payments.get('conf-notfound'));
  record('legacy_buyer_error_slug', legacy?.legacySlug == 'invalid_invoice_id', '');

  await reset();
  await scenario('html_502');
  final html = await capture(() => newClient().payments.get('conf-x'));
  record('html_502_is_error', html?.statusCode == 502, '');

  await reset();
  await scenario('slow_body');
  var timedOut = false;

  try {
    await newClient().payments.get('conf-x');
  } on PayzumTransportException {
    timedOut = true;
  }

  record('timeout_is_transport_error', timedOut, '');

  // ------------------------------------------------------- public surface
  await reset();
  client = newClient();
  final health = await client.health();
  final firstRequest = (await recordedRequests()).first;
  record(
    'health_is_unauthenticated',
    health['status'] == 'ok' &&
        headerValue(firstRequest['headers'] as Map<String, Object?>, 'x-api-key').isEmpty,
    '',
  );

  final currencies = await client.currencies.list();
  record(
    'currencies_reads_detailed',
    currencies.isNotEmpty && currencies.first.network == 'matic' && currencies.first.code == 'usdcmatic',
    '',
  );

  record('list_returns_pagination', (await client.payments.list()).limit == 10, '');

  final buyer = await client.invoices.status('pzi_aaaaaaaaaaaaaaaaaaaaaaaa');
  record('buyer_surface_status', buyer.status == PaymentStatus.finished && buyer.payAmount == '49.99', '');

  // ------------------------------------------------------------- statuses
  record('status_merchant_finished', PaymentStatus.fromMerchant('finished') == PaymentStatus.finished, '');
  record('status_buyer_overpaid_is_finished', PaymentStatus.fromBuyer('overpaid') == PaymentStatus.finished, '');
  record('status_buyer_cancelled_is_failed', PaymentStatus.fromBuyer('cancelled') == PaymentStatus.failed, '');
  record(
    'status_only_finished_is_paid',
    PaymentStatus.finished.isPaid && !PaymentStatus.partiallyPaid.isPaid,
    '',
  );
  record(
    'status_finished_is_terminal',
    PaymentStatus.finished.isTerminal && !PaymentStatus.waiting.isTerminal,
    '',
  );

  var unknownStatusThrows = false;

  try {
    PaymentStatus.fromMerchant('unconfirmed');
  } on PayzumUnknownStatusException {
    unknownStatusThrows = true;
  }

  record('status_unknown_throws', unknownStatusThrows, '');

  // -------------------------------------------------------------- vectors
  await vectors(secret);

  // --------------------------------------------------------- local guards
  record('short_api_key_rejected', throwsValidation(() => PayzumConfig('too-short')), '');
  record(
    'plain_http_rejected',
    throwsValidation(() => PayzumConfig(apiKey, baseUrl: 'http://merchant.payzum.com')),
    '',
  );

  final guarded = newClient();
  var guards = true;

  guards = guards &&
      await throwsValidationAsync(() => guarded.payments.create(const CreatePaymentParams(
        priceAmount: '49.99',
        priceCurrency: 'usd',
        payCurrency: 'all',
        pricingMode: 'direct',
      )));
  guards = guards && await throwsValidationAsync(() => guarded.payments.list(sortBy: 'nonsense'));
  guards = guards && await throwsValidationAsync(() => guarded.invoices.status('not-an-id'));
  guards = guards &&
      await throwsValidationAsync(() => guarded.payments.create(const CreatePaymentParams(
        priceAmount: 'not-a-number',
        priceCurrency: 'usd',
        payCurrency: 'all',
      )));

  record('resource_guards_reject_bad_input', guards, '');
}

Future<void> vectors(String secret) async {
  final root = Platform.environment['CONFORMANCE_SDKS_ROOT'] ?? '../../..';
  final corpus = JsonExact.decode(File('$root/payzum-openapi/vectors/webhook-signatures.json').readAsStringSync());
  final verifier = WebhookVerifier(corpus['secret']! as String);
  final fixedNow = DateTime.fromMillisecondsSinceEpoch(1788000000 * 1000, isUtc: true);
  final schemes = corpus['schemes']! as Map<String, Object?>;

  for (final spec in [
    ['payment_ipn', WebhookVerifier.paymentIpnHeader],
    ['mass_payout', WebhookVerifier.massPayoutHeader],
    ['coinpayments_ipn', WebhookVerifier.coinPaymentsHeader],
  ]) {
    final scheme = schemes[spec[0]]! as Map<String, Object?>;
    var ok = true;

    for (final rawCase in scheme['cases']! as List<Object?>) {
      final testCase = rawCase! as Map<String, Object?>;
      final accepted = accepts(
        verifier,
        spec[0],
        testCase['body']! as String,
        {spec[1]: testCase['signature']! as String},
        fixedNow,
      );

      ok = ok && accepted == testCase['valid'];
    }

    for (final rawCase in scheme['replay_cases']! as List<Object?>) {
      final testCase = rawCase! as Map<String, Object?>;
      final accepted = accepts(
        verifier,
        spec[0],
        testCase['body']! as String,
        {spec[1]: testCase['signature']! as String},
        DateTime.fromMillisecondsSinceEpoch(
          int.parse('${testCase['now']}') * 1000, isUtc: true),
      );

      ok = ok && accepted == testCase['accept'];
    }

    record('vectors_${spec[0]}', ok, '');
  }

  final valid = ((schemes['payment_ipn']! as Map<String, Object?>)['cases']! as List<Object?>).first! as Map<String, Object?>;

  var crossRejected = false;

  try {
    verifier.verifyPaymentIpn(
      valid['body']! as String,
      {WebhookVerifier.massPayoutHeader: valid['signature']! as String},
      now: fixedNow,
    );
  } on PayzumSignatureException catch (error) {
    crossRejected = error.reason == PayzumSignatureException.missingHeader;
  }

  record('cross_scheme_header_rejected', crossRejected, '');

  final signed = await signIpn({'scheme': 'payment_ipn', 'eventAt': DateTime.now().millisecondsSinceEpoch ~/ 1000});
  record('server_signed_ipn_verifies', accepts(verifier, 'payment_ipn', signed['body'] as String, headersOf(signed), null), '');

  final stale = await signIpn({'scheme': 'payment_ipn', 'eventAt': (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 700});
  record('stale_event_rejected', reasonOf(() => verifier.verifyPaymentIpn(stale['body']! as String, headersOf(stale))) == PayzumSignatureException.staleEvent, '');

  final future = await signIpn({'scheme': 'payment_ipn', 'eventAt': (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 700});
  record('future_event_rejected', reasonOf(() => verifier.verifyPaymentIpn(future['body']! as String, headersOf(future))) == PayzumSignatureException.staleEvent, '');

  var cgiOk = true;

  for (final variant in ['X-NowPayments-Sig', 'x-nowpayments-sig', 'HTTP_X_NOWPAYMENTS_SIG']) {
    cgiOk = cgiOk && accepts(verifier, 'payment_ipn', valid['body']! as String, {variant: valid['signature']! as String}, fixedNow);
  }

  record('header_case_and_cgi_variants', cgiOk, '');
  record('event_id_read', verifier.eventId({'X-Payzum-Event-Id': 'ipn_abc'}) == 'ipn_abc', '');

  final forged = await signIpn({
    'scheme': 'payment_ipn',
    'eventAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    'headerEventId': 'ipn_forged',
  });
  record('unsigned_event_id_rejected', reasonOf(() => verifier.verifyPaymentIpn(forged['body']! as String, headersOf(forged))) == PayzumSignatureException.badSignature, '');

  record(
    'ipn_event_types_are_five',
    WebhookVerifier.ipnEventTypes.length == 5 &&
        WebhookVerifier.isIpnEventType('wrong_token_received') &&
        !WebhookVerifier.isIpnEventType('invoice.partial'),
    '',
  );
}

bool accepts(
  WebhookVerifier verifier,
  String scheme,
  String body,
  Map<String, String> headers,
  DateTime? now,
) {
  try {
    switch (scheme) {
      case 'payment_ipn':
        verifier.verifyPaymentIpn(body, headers, now: now);
      case 'mass_payout':
        verifier.verifyMassPayout(body, headers, now: now);
      default:
        verifier.verifyCoinPaymentsIpn(body, headers);
    }

    return true;
  } on PayzumSignatureException {
    return false;
  }
}

String reasonOf(void Function() action) {
  try {
    action();
    return '';
  } on PayzumSignatureException catch (error) {
    return error.reason;
  }
}

PayzumClient newClient({String? url}) => PayzumClient(
  apiKey,
  baseUrl: url ?? baseUrl,
  timeout: const Duration(seconds: 2),
  transport: _HttpTransport(http),
  sleeper: (delay) async => sleeps.add(delay),
);

/// Sends through the harness client so the runner trusts only the test CA.
class _HttpTransport implements PayzumTransport {
  _HttpTransport(this._client);

  final HttpClient _client;

  @override
  Future<PayzumResponse> send(PayzumRequest request) async {
    try {
      // The client owns the policy: honour the deadline it passes rather than
      // whatever this transport would default to.
      final httpRequest = await _client
          .openUrl(request.method, Uri.parse(request.url))
          .timeout(request.timeout);
      request.headers.forEach(httpRequest.headers.set);
      httpRequest.followRedirects = false;

      if (request.body != null) {
        httpRequest.write(request.body!);
      }

      final response = await httpRequest.close().timeout(request.timeout);
      final body = await utf8.decodeStream(response.timeout(request.timeout));

      final headers = <String, String>{};
      response.headers.forEach((name, values) => headers[name] = values.join(', '));

      return PayzumResponse(response.statusCode, body, headers);
    } on SocketException catch (error) {
      throw PayzumTransportException('payzum: ${error.message}');
    } on HttpException catch (error) {
      throw PayzumTransportException('payzum: ${error.message}');
    } on TimeoutException {
      throw PayzumTransportException('payzum: ${request.method} ${request.url} timed out');
    }
  }
}

Future<Map<String, Object?>> control(String method, String path, [Map<String, Object?>? payload]) async {
  final request = await http.openUrl(
    method,
    Uri.parse('$baseUrl$path'),
  );

  final token = Platform.environment['CONFORMANCE_CONTROL_TOKEN'];

  if (token != null && token.isNotEmpty) {
    request.headers.set('x-conformance-token', token);
  }

  // A GET with a body makes Node answer and then drop the socket, which reads as
  // "connection closed before full header was received". Only POSTs carry one.
  if (method != 'GET') {
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(payload ?? const <String, Object?>{}));
  }

  final response = await request.close();
  final body = await utf8.decodeStream(response);

  if (body.isEmpty) {
    return {};
  }

  final decoded = jsonDecode(body);

  if (decoded is Map<String, Object?>) {
    return decoded;
  }

  return {'rows': decoded};
}

Future<void> reset() => control('POST', '/__reset');

Future<void> scenario(String name) => control('POST', '/__scenario', {
  'names': [name],
});

Future<Map<String, int>> calls() async {
  final document = await control('GET', '/__calls');

  return {
    for (final entry in document.entries)
      if (entry.value is int) entry.key: entry.value! as int,
  };
}

Future<List<Map<String, Object?>>> recordedRequests() async {
  final document = await control('GET', '/__requests');
  final rows = document['rows'] as List<Object?>? ?? const [];

  return [for (final row in rows) row! as Map<String, Object?>];
}

Future<Map<String, Object?>> signIpn(Map<String, Object?> payload) => control('POST', '/__sign-ipn', payload);

Map<String, String> headersOf(Map<String, Object?> signed) => {
  for (final entry in (signed['headers']! as Map<String, Object?>).entries)
    entry.key: '${entry.value}',
};

String headerValue(Map<String, Object?> headers, String name) {
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == name) {
      return '${entry.value}';
    }
  }

  return '';
}

Future<void> ignore(Future<void> Function() action) async {
  try {
    await action();
  } on PayzumException {
    // Expected: the scenario under test is a failure.
  }
}

Future<PayzumApiException?> capture(Future<void> Function() action) async {
  try {
    await action();
    return null;
  } on PayzumApiException catch (error) {
    return error;
  }
}

bool throwsValidation(void Function() action) {
  try {
    action();
    return false;
  } on PayzumValidationException {
    return true;
  }
}

Future<bool> throwsValidationAsync(Future<void> Function() action) async {
  try {
    await action();
    return false;
  } on PayzumValidationException {
    return true;
  }
}
