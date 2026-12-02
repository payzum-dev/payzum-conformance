# frozen_string_literal: true

# Conformance runner for the Ruby SDK.
#
# Emits the same check names as the PHP reference runner so compare.mjs can prove
# both languages implement the same contract.

require 'json'
require 'net/http'
require 'uri'
require 'openssl'

$LOAD_PATH.unshift(File.expand_path(ENV['CONFORMANCE_SDKS_ROOT'] ? File.join(ENV['CONFORMANCE_SDKS_ROOT'], 'payzum-ruby/lib') : '../../../../payzum-ruby/lib', __dir__))
require 'payzum'

BASE = ENV['CONFORMANCE_URL'] || 'https://localhost:8443'
CA = ENV['CONFORMANCE_CA'] || File.expand_path('../../certs/ca.crt', __dir__)
CONTROL_TOKEN = ENV['CONFORMANCE_CONTROL_TOKEN']
SECRET = ENV['CONFORMANCE_WEBHOOK_SECRET'] || 'payzum_test_webhook_secret_do_not_use_in_production'
API_KEY = 'k' * 64

checks = []
sleeps = []

def record(checks, name, ok, detail = '')
  checks << { name: name, ok: ok, detail: detail.to_s }
end

def http
  @http ||= begin
    uri = URI.parse(BASE)
    client = Net::HTTP.new(uri.host, uri.port)
    client.use_ssl = uri.scheme == 'https'
    client.ca_file = CA
    client.verify_mode = OpenSSL::SSL::VERIFY_PEER
    client.open_timeout = 10
    client.read_timeout = 30
    client
  end
end

def control(method, path, payload = nil)
  uri = URI.parse("#{BASE}#{path}")
  request = method == 'GET' ? Net::HTTP::Get.new(uri) : Net::HTTP::Post.new(uri)
  request['Content-Type'] = 'application/json'
  request['x-conformance-token'] = CONTROL_TOKEN if CONTROL_TOKEN && !CONTROL_TOKEN.empty?
  request.body = JSON.generate(payload) if payload

  response = http.request(request)
  body = response.body.to_s
  body.empty? ? {} : JSON.parse(body)
end

def reset!
  control('POST', '/__reset', {})
end

def scenario(name)
  control('POST', '/__scenario', { names: [name] })
end

def calls
  control('GET', '/__calls')
end

def recorded_requests
  control('GET', '/__requests')
end

def sign_ipn(payload)
  control('POST', '/__sign-ipn', payload)
end

def build_client(sleeps)
  Payzum::Payzum.new(
    API_KEY,
    base_url: BASE,
    timeout: 2,
    transport: Payzum::HTTPTransport.new(ca_file: CA),
    sleeper: ->(seconds) { sleeps << seconds }
  )
rescue Payzum::Error => e
  warn "client build failed: #{e.message}"
  raise
end

def headers_from(hash)
  hash.transform_keys(&:downcase)
end

begin
  # ---------------------------------------------------------------- create flow
  reset!
  scenario('create_ok_draft')
  client = build_client(sleeps)

  begin
    invoice = client.payments.create(price_amount: '49.99', price_currency: 'usd',
                                     pay_currency: 'all', order_id: 'conf-draft-1')
    record(checks, 'create_draft_payment_id', invoice['payment_id'] == 'pzi_conf_draft_0001', invoice['payment_id'])
    record(checks, 'create_draft_pay_currency_null',
           invoice.key?('pay_currency') && invoice['pay_currency'].nil?, invoice['pay_currency'].inspect)
    record(checks, 'create_draft_invoice_url',
           invoice['invoice_url'].to_s.start_with?('https://'), invoice['invoice_url'])
  rescue StandardError => e
    record(checks, 'create_draft_payment_id', false, e.message)
    record(checks, 'create_draft_pay_currency_null', false, e.message)
    record(checks, 'create_draft_invoice_url', false, e.message)
  end

  last = recorded_requests.last
  record(checks, 'outbound_price_amount_is_json_number', last['body'].include?('"price_amount":49.99'), last['body'])
  record(checks, 'outbound_amount_keeps_digits', !last['body'].include?('"price_amount":"'), last['body'])
  record(checks, 'outbound_order_id_stays_a_string', last['body'].include?('"order_id":"conf-draft-1"'), last['body'])
  record(checks, 'api_key_header_present', last['headers']['x-api-key'] == API_KEY, last['headers']['x-api-key'])
  record(checks, 'user_agent_names_the_sdk', last['headers']['user-agent'].to_s.start_with?('payzum-ruby/'))

  # ------------------------------------------------------------------- decimals
  reset!
  scenario('decimals_18')
  begin
    dec = build_client(sleeps).payments.create(price_amount: '0.123456789012345678',
                                               price_currency: 'usd', pay_currency: 'all')
    record(checks, 'decimals_inbound_preserved', dec['price_amount'] == '0.123456789012345678', dec['price_amount'])
    record(checks, 'bigint_inbound_preserved', dec['actually_paid'] == '12345678901234567890', dec['actually_paid'])
  rescue StandardError => e
    record(checks, 'decimals_inbound_preserved', false, e.message)
    record(checks, 'bigint_inbound_preserved', false, e.message)
  end

  # -------------------------------------------------------------------- retries
  reset!
  scenario('rate_limit_then_ok')
  sleeps.clear
  begin
    build_client(sleeps).payments.list
  rescue StandardError => e
    warn "rate_limit: #{e.message}"
  end
  record(checks, 'retry_rate_limit_then_ok', calls['rate_limit_then_ok'] == 2, calls.inspect)
  record(checks, 'retry_honours_retry_after', sleeps.first.to_i >= 1, sleeps.inspect)

  reset!
  scenario('quota_exceeded')
  quota_error = nil
  begin
    build_client(sleeps).payments.list
  rescue Payzum::APIError => e
    quota_error = e
  rescue StandardError => e
    warn "quota: #{e.class}: #{e.message}"
  end
  record(checks, 'quota_exceeded_not_retried',
         calls['quota_exceeded'] == 1 && !quota_error.nil? && !quota_error.retryable?,
         "#{calls.inspect} #{quota_error.inspect}")

  reset!
  scenario('internal_then_ok')
  begin
    build_client(sleeps).payments.list
  rescue StandardError => e
    warn "internal: #{e.message}"
  end
  record(checks, 'internal_error_retried', calls['internal_then_ok'] == 2, calls.inspect)

  reset!
  scenario('rate_provider_down_then_ok')
  begin
    build_client(sleeps).payments.list
  rescue StandardError => e
    warn "rate_provider_down: #{e.message}"
  end
  record(checks, 'rate_provider_down_retried', calls['rate_provider_down_then_ok'] == 2, calls.inspect)

  # ------------------------------------------------ create idempotency rules
  reset!
  scenario('create_500_no_key')
  sleeps.clear
  begin
    build_client(sleeps).payments.create(price_amount: '1.00', price_currency: 'usd', pay_currency: 'all')
  rescue StandardError
    nil
  end
  record(checks, 'create_without_key_not_retried', calls['create_500_no_key'] == 1, calls.inspect)
  record(checks, 'create_without_key_sleeps_not_at_all', sleeps.empty?, sleeps.inspect)

  reset!
  scenario('create_500_with_key')
  sleeps.clear
  begin
    build_client(sleeps).payments.create(price_amount: '1.00', price_currency: 'usd', pay_currency: 'all',
                                         idempotency_key: 'conf-order-1')
  rescue StandardError => e
    warn "create_with_key: #{e.message}"
  end
  sent = recorded_requests
  record(checks, 'create_with_key_retried', calls['create_500_with_key'] == 2, calls.inspect)
  record(checks, 'create_with_key_waits_consistency_window', sleeps.first.to_i >= 60, sleeps.inspect)
  record(checks, 'idempotency_key_header_sent',
         sent.first && sent.first['headers']['idempotency-key'] == 'conf-order-1')

  # --------------------------------------------------------------- error shapes
  reset!
  scenario('unknown_code')
  unknown = nil
  begin
    build_client(sleeps).payments.get('conf-x')
  rescue Payzum::APIError => e
    unknown = e
  end
  record(checks, 'unknown_code_surfaced', !unknown.nil? && unknown.code == 'SOMETHING_NEW' && unknown.known_code.nil?)

  reset!
  scenario('payment_not_found')
  not_found = nil
  begin
    build_client(sleeps).payments.get('conf-notfound')
  rescue Payzum::APIError => e
    not_found = e
  end
  record(checks, 'payment_not_found_maps', !not_found.nil? && not_found.code == 'PAYMENT_NOT_FOUND')

  reset!
  scenario('legacy_buyer_error')
  legacy = nil
  begin
    build_client(sleeps).payments.get('conf-notfound')
  rescue Payzum::APIError => e
    legacy = e
  end
  record(checks, 'legacy_buyer_error_slug', !legacy.nil? && legacy.legacy_slug == 'invalid_invoice_id')

  reset!
  scenario('html_502')
  html = nil
  begin
    build_client(sleeps).payments.get('conf-x')
  rescue Payzum::APIError => e
    html = e
  end
  record(checks, 'html_502_is_error', !html.nil? && html.status_code == 502)

  reset!
  scenario('slow_body')
  timed_out = false
  begin
    build_client(sleeps).payments.get('conf-x')
  rescue Payzum::TransportError
    timed_out = true
  rescue StandardError => e
    warn "slow_body: #{e.class}: #{e.message}"
  end
  record(checks, 'timeout_is_transport_error', timed_out)

  # ----------------------------------------------------------- public surface
  reset!
  client = build_client(sleeps)
  health = client.health
  first_request = recorded_requests.first
  record(checks, 'health_is_unauthenticated',
         health['status'] == 'ok' && first_request['headers']['x-api-key'].to_s.empty?)

  currencies = client.currencies.list
  record(checks, 'currencies_reads_detailed',
         !currencies.empty? && currencies.first.network == 'matic' && currencies.first.code == 'usdcmatic')

  page = client.payments.list
  record(checks, 'list_returns_pagination', page.limit == 10, page.inspect)

  buyer = client.invoices.status('pzi_aaaaaaaaaaaaaaaaaaaaaaaa')
  record(checks, 'buyer_surface_status', buyer.status == 'finished' && buyer.pay_amount == '49.99', buyer.status)

  # ------------------------------------------------------------------ statuses
  record(checks, 'status_merchant_finished', Payzum::Status.from_merchant('finished') == 'finished')
  record(checks, 'status_buyer_overpaid_is_finished', Payzum::Status.from_buyer('overpaid') == 'finished')
  record(checks, 'status_buyer_cancelled_is_failed', Payzum::Status.from_buyer('cancelled') == 'failed')
  record(checks, 'status_only_finished_is_paid',
         Payzum::Status.paid?('finished') && !Payzum::Status.paid?('partially_paid'))
  record(checks, 'status_finished_is_terminal',
         Payzum::Status.terminal?('finished') && !Payzum::Status.terminal?('waiting'))
  record(checks, 'status_unknown_throws', begin
    Payzum::Status.from_merchant('unconfirmed')
    false
  rescue Payzum::UnknownStatusError
    true
  end)

  # ------------------------------------------------------------------- vectors
  vectors_path = File.join(ENV['CONFORMANCE_SDKS_ROOT'] || File.expand_path('../../..', __dir__),
                           'payzum-openapi', 'vectors', 'webhook-signatures.json')
  corpus = JSON.parse(File.read(vectors_path))
  verifier = Payzum::Verifier.new(corpus['secret'], replay_window: corpus['replay_window_seconds'])
  fixed_now = 1_788_000_000

  {
    'payment_ipn' => [:verify_payment_ipn, 'x-nowpayments-sig', true],
    'mass_payout' => [:verify_mass_payout, 'X-Payzum-Signature', true],
    'coinpayments_ipn' => [:verify_coinpayments_ipn, 'HMAC', false]
  }.each do |scheme, (method, header, timed)|
    ok = true
    corpus['schemes'][scheme]['cases'].each do |test_case|
      accepted = begin
        timed ? verifier.public_send(method, test_case['body'], { header => test_case['signature'] }, now: fixed_now) : verifier.public_send(method, test_case['body'], { header => test_case['signature'] })
        true
      rescue Payzum::SignatureError
        false
      end
      ok &&= accepted == test_case['valid']
    end
    corpus['schemes'][scheme]['replay_cases'].each do |test_case|
      accepted = begin
        verifier.public_send(method, test_case['body'], { header => test_case['signature'] }, now: test_case['now'])
        true
      rescue Payzum::SignatureError
        false
      end
      ok &&= accepted == test_case['accept']
    end
    record(checks, "vectors_#{scheme}", ok)
  end

  valid_ipn = corpus['schemes']['payment_ipn']['cases'][0]
  cross = begin
    verifier.verify_payment_ipn(valid_ipn['body'], { 'X-Payzum-Signature' => valid_ipn['signature'] }, now: fixed_now)
    nil
  rescue Payzum::SignatureError => e
    e
  end
  record(checks, 'cross_scheme_header_rejected',
         !cross.nil? && cross.reason == Payzum::SignatureError::MISSING_HEADER, cross&.reason)

  signed = sign_ipn(scheme: 'payment_ipn', eventAt: Time.now.to_i)
  record(checks, 'server_signed_ipn_verifies', begin
    verifier.verify_payment_ipn(signed['body'], headers_from(signed['headers']), now: Time.now.to_i)
    true
  rescue Payzum::SignatureError
    false
  end)

  stale = sign_ipn(scheme: 'payment_ipn', eventAt: Time.now.to_i - 700)
  stale_error = begin
    verifier.verify_payment_ipn(stale['body'], headers_from(stale['headers']), now: Time.now.to_i)
    nil
  rescue Payzum::SignatureError => e
    e
  end
  record(checks, 'stale_event_rejected', stale_error&.reason == Payzum::SignatureError::STALE_EVENT, stale_error&.reason)

  future = sign_ipn(scheme: 'payment_ipn', eventAt: Time.now.to_i + 700)
  future_error = begin
    verifier.verify_payment_ipn(future['body'], headers_from(future['headers']), now: Time.now.to_i)
    nil
  rescue Payzum::SignatureError => e
    e
  end
  record(checks, 'future_event_rejected', future_error&.reason == Payzum::SignatureError::STALE_EVENT, future_error&.reason)

  cgi_ok = ['X-NowPayments-Sig', 'x-nowpayments-sig', 'HTTP_X_NOWPAYMENTS_SIG'].all? do |variant|
    verifier.verify_payment_ipn(valid_ipn['body'], { variant => valid_ipn['signature'] }, now: fixed_now)
    true
  rescue Payzum::SignatureError
    false
  end
  record(checks, 'header_case_and_cgi_variants', cgi_ok)
  record(checks, 'event_id_read', verifier.event_id('X-Payzum-Event-Id' => 'ipn_abc') == 'ipn_abc')

  forged = sign_ipn(scheme: 'payment_ipn', eventAt: Time.now.to_i, headerEventId: 'ipn_forged')
  forged_error = begin
    verifier.verify_payment_ipn(forged['body'], headers_from(forged['headers']), now: Time.now.to_i)
    nil
  rescue Payzum::SignatureError => e
    e
  end
  record(checks, 'unsigned_event_id_rejected',
         forged_error&.reason == Payzum::SignatureError::BAD_SIGNATURE, forged_error&.reason)

  record(checks, 'ipn_event_types_are_five',
         Payzum::Verifier::IPN_EVENT_TYPES.length == 5 &&
         Payzum::Verifier::IPN_EVENT_TYPES.include?('wrong_token_received') &&
         !Payzum::Verifier::IPN_EVENT_TYPES.include?('invoice.partial'))

  # ------------------------------------------------------------- local guards
  record(checks, 'short_api_key_rejected', begin
    Payzum::Config.new('too-short')
    false
  rescue Payzum::ValidationError
    true
  end)

  record(checks, 'plain_http_rejected', begin
    Payzum::Config.new(API_KEY, base_url: 'http://merchant.payzum.com')
    false
  rescue Payzum::ValidationError
    true
  end)

  guards = true
  client = build_client(sleeps)
  guards &&= begin
    client.payments.create(price_amount: '49.99', price_currency: 'usd', pay_currency: 'all', pricing_mode: 'direct')
    false
  rescue Payzum::ValidationError
    true
  end
  guards &&= begin
    client.payments.list(sort_by: 'nonsense')
    false
  rescue Payzum::ValidationError
    true
  end
  guards &&= begin
    client.invoices.status('not-an-id')
    false
  rescue Payzum::ValidationError
    true
  end
  guards &&= begin
    client.payments.create(price_amount: 'not-a-number', price_currency: 'usd', pay_currency: 'all')
    false
  rescue Payzum::ValidationError
    true
  end
  record(checks, 'resource_guards_reject_bad_input', guards)
rescue StandardError => e
  warn "runner aborted: #{e.class}: #{e.message}"
  warn e.backtrace.first(5).join("\n")
  puts JSON.generate(sdk: 'ruby', checks: checks, total: checks.length, failed: checks.length + 1)
  exit 1
end

failed = checks.count { |check| !check[:ok] }
checks.each { |check| warn "  FAIL #{check[:name]} #{check[:detail]}" unless check[:ok] }

puts JSON.pretty_generate(sdk: 'ruby', base: BASE, total: checks.length, failed: failed,
                          checks: checks.map { |check| { name: check[:name], ok: check[:ok], detail: check[:detail] } })

warn "[ruby] #{checks.length} checks, #{failed} failed"
exit(failed.zero? ? 0 : 1)
