package com.payzum.conformance;

import com.payzum.Json;
import com.payzum.PaymentStatus;
import com.payzum.PayzumApiException;
import com.payzum.PayzumClient;
import com.payzum.PayzumConfig;
import com.payzum.PayzumRequest;
import com.payzum.PayzumResponse;
import com.payzum.PayzumSignatureException;
import com.payzum.PayzumTransport;
import com.payzum.PayzumTransportException;
import com.payzum.PayzumValidationException;
import com.payzum.PaymentsResource;
import com.payzum.WebhookVerifier;
import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.security.SecureRandom;
import java.security.cert.X509Certificate;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import javax.net.ssl.SSLContext;

/**
 * Conformance runner for the Java SDK.
 *
 * <p>Emits the same check names as the PHP reference runner, so compare.mjs can
 * prove that every language implements the same contract.
 */
public final class Runner {

    private static final List<Map<String, Object>> CHECKS = new ArrayList<>();

    private static final List<Duration> SLEEPS = new ArrayList<>();

    private static String baseUrl = "https://localhost:8443";

    private static HttpClient http;

    private Runner() {
    }

    public static void main(final String[] args) throws Exception {
        baseUrl = System.getenv().getOrDefault("CONFORMANCE_URL", "https://localhost:8443");
        final String secret = System.getenv().getOrDefault(
                "CONFORMANCE_WEBHOOK_SECRET", "payzum_test_webhook_secret_do_not_use_in_production");
        final String apiKey = "k".repeat(64);

        http = buildClient();

        try {
            run(apiKey, secret);
        } catch (final Exception exception) {
            System.err.println("runner aborted: " + exception.getClass().getSimpleName() + ": " + exception.getMessage());
            System.out.println("{\"sdk\":\"java\",\"checks\":[],\"total\":0,\"failed\":1}");
            System.exit(1);
        }

        long failed = CHECKS.stream().filter(check -> !Boolean.TRUE.equals(check.get("ok"))).count();

        for (final Map<String, Object> check : CHECKS) {
            if (!Boolean.TRUE.equals(check.get("ok"))) {
                System.err.println("  FAIL " + check.get("name") + " " + check.get("detail"));
            }
        }

        final String report = render(failed);

        // A build tool writes its own banners to stdout, so the report goes to a
        // file when the harness asks for one.
        final String reportPath = System.getenv("CONFORMANCE_REPORT");

        if (reportPath != null && !reportPath.isEmpty()) {
            java.nio.file.Files.writeString(java.nio.file.Path.of(reportPath), report);
        }

        System.out.println(report);
        System.err.println("[java] " + CHECKS.size() + " checks, " + failed + " failed");

        System.exit(failed == 0 ? 0 : 1);
    }

    private static void run(final String apiKey, final String secret) throws Exception {
        // ------------------------------------------------------------ create flow
        reset();
        scenario("create_ok_draft");
        PayzumClient client = newClient(apiKey);

        try {
            final com.payzum.Payment invoice = client.payments().create(
                    new PaymentsResource.CreatePaymentParams()
                            .priceAmount("49.99")
                            .priceCurrency("usd")
                            .payCurrency("all")
                            .orderId("conf-draft-1"));

            record("create_draft_payment_id", "pzi_conf_draft_0001".equals(invoice.paymentId()), invoice.paymentId());
            record("create_draft_pay_currency_null",
                    invoice.raw().containsKey("pay_currency") && invoice.raw().get("pay_currency") == null,
                    String.valueOf(invoice.payCurrency()));
            record("create_draft_invoice_url",
                    invoice.invoiceUrl() != null && invoice.invoiceUrl().startsWith("https://"),
                    invoice.invoiceUrl());
        } catch (final RuntimeException exception) {
            record("create_draft_payment_id", false, exception.getMessage());
            record("create_draft_pay_currency_null", false, exception.getMessage());
            record("create_draft_invoice_url", false, exception.getMessage());
        }

        final List<Map<String, Object>> requests = requests();
        final Map<String, Object> last = requests.get(requests.size() - 1);
        final String body = (String) last.get("body");

        record("outbound_price_amount_is_json_number", body.contains("\"price_amount\":49.99"), body);
        record("outbound_amount_keeps_digits", !body.contains("\"price_amount\":\""), body);
        record("outbound_order_id_stays_a_string", body.contains("\"order_id\":\"conf-draft-1\""), body);
        record("api_key_header_present", apiKey.equals(headerValue(last, "x-api-key")), "");
        record("user_agent_names_the_sdk", headerValue(last, "user-agent").startsWith("payzum-java/"), "");

        // -------------------------------------------------------------- decimals
        reset();
        scenario("decimals_18");

        try {
            final com.payzum.Payment dec = newClient(apiKey).payments().create(
                    new PaymentsResource.CreatePaymentParams()
                            .priceAmount("0.123456789012345678")
                            .priceCurrency("usd")
                            .payCurrency("all"));

            record("decimals_inbound_preserved",
                    "0.123456789012345678".equals(dec.priceAmount()), dec.priceAmount());
            record("bigint_inbound_preserved",
                    "12345678901234567890".equals(dec.actuallyPaid()), dec.actuallyPaid());
        } catch (final RuntimeException exception) {
            record("decimals_inbound_preserved", false, exception.getMessage());
            record("bigint_inbound_preserved", false, exception.getMessage());
        }

        // --------------------------------------------------------------- retries
        reset();
        scenario("rate_limit_then_ok");
        SLEEPS.clear();
        ignore(() -> newClient(apiKey).payments().list());
        record("retry_rate_limit_then_ok", "2".equals(String.valueOf(calls().get("rate_limit_then_ok"))), String.valueOf(calls()));
        record("retry_honours_retry_after",
                !SLEEPS.isEmpty() && SLEEPS.get(0).compareTo(Duration.ofSeconds(1)) >= 0, SLEEPS.toString());

        reset();
        scenario("quota_exceeded");
        PayzumApiException quotaError = null;

        try {
            newClient(apiKey).payments().list();
        } catch (final PayzumApiException error) {
            quotaError = error;
        }

        record("quota_exceeded_not_retried",
                "1".equals(String.valueOf(calls().get("quota_exceeded"))) && quotaError != null && !quotaError.isRetryable(),
                String.valueOf(calls()));

        reset();
        scenario("internal_then_ok");
        ignore(() -> newClient(apiKey).payments().list());
        record("internal_error_retried", "2".equals(String.valueOf(calls().get("internal_then_ok"))), "");

        reset();
        scenario("rate_provider_down_then_ok");
        ignore(() -> newClient(apiKey).payments().list());
        record("rate_provider_down_retried",
                "2".equals(String.valueOf(calls().get("rate_provider_down_then_ok"))), "");

        // ------------------------------------------------ create idempotency rules
        reset();
        scenario("create_500_no_key");
        SLEEPS.clear();
        ignore(() -> newClient(apiKey).payments().create(
                new PaymentsResource.CreatePaymentParams()
                        .priceAmount("1.00").priceCurrency("usd").payCurrency("all")));
        record("create_without_key_not_retried",
                "1".equals(String.valueOf(calls().get("create_500_no_key"))), String.valueOf(calls()));
        record("create_without_key_sleeps_not_at_all", SLEEPS.isEmpty(), SLEEPS.toString());

        reset();
        scenario("create_500_with_key");
        SLEEPS.clear();
        ignore(() -> newClient(apiKey).payments().create(
                new PaymentsResource.CreatePaymentParams()
                        .priceAmount("1.00").priceCurrency("usd").payCurrency("all")
                        .idempotencyKey("conf-order-1")));
        final List<Map<String, Object>> sent = requests();
        record("create_with_key_retried", "2".equals(String.valueOf(calls().get("create_500_with_key"))), "");
        record("create_with_key_waits_consistency_window",
                !SLEEPS.isEmpty() && SLEEPS.get(0).compareTo(Duration.ofSeconds(60)) >= 0, SLEEPS.toString());
        record("idempotency_key_header_sent",
                "conf-order-1".equals(headerValue(sent.get(0), "idempotency-key")), "");

        // ---------------------------------------------------------- error shapes
        final Map<String, PayzumApiException> errors = new LinkedHashMap<>();

        reset();
        scenario("unknown_code");
        errors.put("unknown", capture(() -> newClient(apiKey).payments().get("conf-x")));
        record("unknown_code_surfaced",
                errors.get("unknown") != null && "SOMETHING_NEW".equals(errors.get("unknown").code())
                        && !errors.get("unknown").isKnownCode(), codeOf(errors.get("unknown")));

        reset();
        scenario("payment_not_found");
        errors.put("notfound", capture(() -> newClient(apiKey).payments().get("conf-notfound")));
        record("payment_not_found_maps",
                errors.get("notfound") != null && "PAYMENT_NOT_FOUND".equals(errors.get("notfound").code()), "");

        reset();
        scenario("legacy_buyer_error");
        errors.put("legacy", capture(() -> newClient(apiKey).payments().get("conf-notfound")));
        record("legacy_buyer_error_slug",
                errors.get("legacy") != null && "invalid_invoice_id".equals(errors.get("legacy").legacySlug()), "");

        reset();
        scenario("html_502");
        errors.put("html", capture(() -> newClient(apiKey).payments().get("conf-x")));
        record("html_502_is_error",
                errors.get("html") != null && errors.get("html").statusCode() == 502, "");

        reset();
        scenario("slow_body");
        boolean timedOut = false;
        String timeoutDetail = "";

        final long startedAt = System.nanoTime();

        try {
            newClient(apiKey).payments().get("conf-x");
            timeoutDetail = "no exception after "
                    + ((System.nanoTime() - startedAt) / 1_000_000) + "ms";
        } catch (final PayzumTransportException exception) {
            timedOut = true;
            timeoutDetail = exception.getClass().getSimpleName();
        } catch (final RuntimeException exception) {
            timeoutDetail = exception.getClass().getSimpleName() + ": " + exception.getMessage();
        }

        record("timeout_is_transport_error", timedOut, timeoutDetail);

        // ------------------------------------------------------- public surface
        reset();
        client = newClient(apiKey);
        final Map<String, Object> health = client.health();
        final List<Map<String, Object>> firstRequests = requests();
        record("health_is_unauthenticated",
                "ok".equals(health.get("status")) && headerValue(firstRequests.get(0), "x-api-key").isEmpty(), "");

        final List<com.payzum.Currency> currencies = client.currencies().list();
        record("currencies_reads_detailed",
                !currencies.isEmpty() && "matic".equals(currencies.get(0).network())
                        && "usdcmatic".equals(currencies.get(0).code()), "");

        record("list_returns_pagination", client.payments().list().limit() == 10, "");

        final com.payzum.BuyerInvoice buyer =
                client.invoices().status("pzi_aaaaaaaaaaaaaaaaaaaaaaaa");
        record("buyer_surface_status",
                buyer.status() == PaymentStatus.FINISHED && "49.99".equals(buyer.payAmount()), buyer.payAmount());

        // ------------------------------------------------------------- statuses
        record("status_merchant_finished", PaymentStatus.fromMerchant("finished") == PaymentStatus.FINISHED, "");
        record("status_buyer_overpaid_is_finished", PaymentStatus.fromBuyer("overpaid") == PaymentStatus.FINISHED, "");
        record("status_buyer_cancelled_is_failed", PaymentStatus.fromBuyer("cancelled") == PaymentStatus.FAILED, "");
        record("status_only_finished_is_paid",
                PaymentStatus.FINISHED.isPaid() && !PaymentStatus.PARTIALLY_PAID.isPaid(), "");
        record("status_finished_is_terminal",
                PaymentStatus.FINISHED.isTerminal() && !PaymentStatus.WAITING.isTerminal(), "");

        boolean unknownStatusThrows = false;

        try {
            PaymentStatus.fromMerchant("unconfirmed");
        } catch (final com.payzum.PayzumUnknownStatusException exception) {
            unknownStatusThrows = true;
        }

        record("status_unknown_throws", unknownStatusThrows, "");

        // -------------------------------------------------------------- vectors
        vectors(secret);

        // --------------------------------------------------------- local guards
        record("short_api_key_rejected", throwsValidation(() -> new PayzumConfig("too-short")), "");

        record("plain_http_rejected", throwsValidation(() ->
                new PayzumConfig(apiKey, "http://merchant.payzum.com", Duration.ofSeconds(30), 3)), "");

        final PayzumClient guarded = newClient(apiKey);
        boolean guards = true;
        guards &= throwsValidation(() -> guarded.payments().create(
                new PaymentsResource.CreatePaymentParams()
                        .priceAmount("49.99").priceCurrency("usd").payCurrency("all").pricingMode("direct")));
        guards &= throwsValidation(() -> guarded.payments().list(10, 0, "nonsense", "desc"));
        guards &= throwsValidation(() -> guarded.invoices().status("not-an-id"));
        guards &= throwsValidation(() -> guarded.payments().create(
                new PaymentsResource.CreatePaymentParams()
                        .priceAmount("not-a-number").priceCurrency("usd").payCurrency("all")));

        record("resource_guards_reject_bad_input", guards, "");
    }

    private static void vectors(final String secret) throws Exception {
        final String root = System.getenv().getOrDefault("CONFORMANCE_SDKS_ROOT", "../../..");
        final String path = root + "/payzum-openapi/vectors/webhook-signatures.json";
        final String corpusText = java.nio.file.Files.readString(java.nio.file.Path.of(path));
        final Map<String, Object> corpus = Json.decode(corpusText);

        final String corpusSecret = (String) corpus.get("secret");
        final long window = Long.parseLong(String.valueOf(corpus.get("replay_window_seconds")));
        final WebhookVerifier verifier = new WebhookVerifier(corpusSecret, window);
        final Instant fixedNow = Instant.ofEpochSecond(1_788_000_000L);

        @SuppressWarnings("unchecked")
        final Map<String, Object> schemes = (Map<String, Object>) corpus.get("schemes");

        for (final String[] spec : new String[][] {
            { "payment_ipn", WebhookVerifier.PAYMENT_IPN_HEADER },
            { "mass_payout", WebhookVerifier.MASS_PAYOUT_HEADER },
            { "coinpayments_ipn", WebhookVerifier.COINPAYMENTS_HEADER },
        }) {
            @SuppressWarnings("unchecked")
            final Map<String, Object> scheme = (Map<String, Object>) schemes.get(spec[0]);
            boolean ok = true;

            @SuppressWarnings("unchecked")
            final List<Object> cases = (List<Object>) scheme.get("cases");

            for (final Object rawCase : cases) {
                @SuppressWarnings("unchecked")
                final Map<String, Object> testCase = (Map<String, Object>) rawCase;
                final boolean accepted = accepts(
                        verifier, spec[0],
                        (String) testCase.get("body"),
                        FakeHeaders.of(spec[1], (String) testCase.get("signature")),
                        fixedNow);

                ok &= accepted == Boolean.TRUE.equals(testCase.get("valid"));
            }

            @SuppressWarnings("unchecked")
            final List<Object> replayCases = (List<Object>) scheme.get("replay_cases");

            for (final Object rawCase : replayCases) {
                @SuppressWarnings("unchecked")
                final Map<String, Object> testCase = (Map<String, Object>) rawCase;
                final boolean accepted = accepts(
                        verifier, spec[0],
                        (String) testCase.get("body"),
                        FakeHeaders.of(spec[1], (String) testCase.get("signature")),
                        Instant.ofEpochSecond(Long.parseLong(String.valueOf(testCase.get("now")))));

                ok &= accepted == Boolean.TRUE.equals(testCase.get("accept"));
            }

            record("vectors_" + spec[0], ok, "");
        }

        @SuppressWarnings("unchecked")
        final Map<String, Object> paymentIpn = (Map<String, Object>) schemes.get("payment_ipn");
        @SuppressWarnings("unchecked")
        final List<Object> paymentCases = (List<Object>) paymentIpn.get("cases");
        @SuppressWarnings("unchecked")
        final Map<String, Object> valid = (Map<String, Object>) paymentCases.get(0);

        boolean crossRejected = false;

        try {
            verifier.verifyPaymentIpn(
                    (String) valid.get("body"),
                    FakeHeaders.of(WebhookVerifier.MASS_PAYOUT_HEADER, (String) valid.get("signature")),
                    fixedNow);
        } catch (final PayzumSignatureException error) {
            crossRejected = PayzumSignatureException.MISSING_HEADER.equals(error.reason());
        }

        record("cross_scheme_header_rejected", crossRejected, "");

        final Map<String, Object> signed = signIpn(Map.of(
                "scheme", "payment_ipn", "eventAt", Instant.now().getEpochSecond()));
        record("server_signed_ipn_verifies",
                accepts(verifier, "payment_ipn", (String) signed.get("body"), headersOf(signed), null), "");

        final Map<String, Object> stale = signIpn(Map.of(
                "scheme", "payment_ipn", "eventAt", Instant.now().getEpochSecond() - 700));
        record("stale_event_rejected",
                PayzumSignatureException.STALE_EVENT.equals(reasonOf(() ->
                        verifier.verifyPaymentIpn((String) stale.get("body"), headersOf(stale), null))), "");

        final Map<String, Object> future = signIpn(Map.of(
                "scheme", "payment_ipn", "eventAt", Instant.now().getEpochSecond() + 700));
        record("future_event_rejected",
                PayzumSignatureException.STALE_EVENT.equals(reasonOf(() ->
                        verifier.verifyPaymentIpn((String) future.get("body"), headersOf(future), null))), "");

        boolean cgiOk = true;

        for (final String variant : new String[] {
            "X-NowPayments-Sig", "x-nowpayments-sig", "HTTP_X_NOWPAYMENTS_SIG",
        }) {
            cgiOk &= accepts(verifier, "payment_ipn", (String) valid.get("body"),
                    FakeHeaders.of(variant, (String) valid.get("signature")), fixedNow);
        }

        record("header_case_and_cgi_variants", cgiOk, "");

        record("event_id_read",
                "ipn_abc".equals(WebhookVerifier.eventId(FakeHeaders.of("X-Payzum-Event-Id", "ipn_abc"))), "");

        final Map<String, Object> forged = signIpn(Map.of(
                "scheme", "payment_ipn",
                "eventAt", Instant.now().getEpochSecond(),
                "headerEventId", "ipn_forged"));
        record("unsigned_event_id_rejected",
                PayzumSignatureException.BAD_SIGNATURE.equals(reasonOf(() ->
                        verifier.verifyPaymentIpn((String) forged.get("body"), headersOf(forged), null))), "");

        record("ipn_event_types_are_five",
                WebhookVerifier.IPN_EVENT_TYPES.size() == 5
                        && WebhookVerifier.isIpnEventType("wrong_token_received")
                        && !WebhookVerifier.isIpnEventType("invoice.partial"), "");
    }

    private static boolean accepts(
            final WebhookVerifier verifier,
            final String scheme,
            final String body,
            final Map<String, String> headers,
            final Instant now) {
        try {
            switch (scheme) {
                case "payment_ipn":
                    verifier.verifyPaymentIpn(body, headers, now);
                    break;
                case "mass_payout":
                    verifier.verifyMassPayout(body, headers, now);
                    break;
                default:
                    verifier.verifyCoinPaymentsIpn(body, headers);
                    break;
            }

            return true;
        } catch (final PayzumSignatureException exception) {
            return false;
        }
    }

    private static String reasonOf(final Runnable action) {
        try {
            action.run();
            return "";
        } catch (final PayzumSignatureException error) {
            return error.reason();
        }
    }

    private static PayzumApiException capture(final Runnable action) {
        try {
            action.run();
            return null;
        } catch (final PayzumApiException error) {
            return error;
        }
    }

    private static String codeOf(final PayzumApiException error) {
        return error == null ? "" : error.code();
    }

    private static PayzumClient newClient(final String apiKey) {
        return new PayzumClient(
                new PayzumConfig(apiKey, baseUrl, Duration.ofSeconds(2), 3),
                new PayzumTransport() {
                    @Override
                    public PayzumResponse send(final PayzumRequest request) {
                        // The client owns the policy; honour the deadline it passes.
                        final HttpRequest.Builder builder = HttpRequest.newBuilder(URI.create(request.url()))
                                .timeout(request.timeout() == null ? Duration.ofSeconds(30) : request.timeout());

                        request.headers().forEach(builder::header);
                        builder.method(request.method(), request.body() == null
                                ? HttpRequest.BodyPublishers.noBody()
                                : HttpRequest.BodyPublishers.ofString(request.body()));

                        try {
                            final HttpResponse<String> response =
                                    http.send(builder.build(), HttpResponse.BodyHandlers.ofString());

                            final Map<String, String> headers = new LinkedHashMap<>();
                            response.headers().map().forEach((key, values) ->
                                    headers.put(key, String.join(", ", values)));

                            return new PayzumResponse(response.statusCode(), response.body(), headers);
                        } catch (final IOException exception) {
                            throw new PayzumTransportException("payzum: " + request.url(), exception);
                        } catch (final InterruptedException exception) {
                            Thread.currentThread().interrupt();
                            throw new PayzumTransportException("payzum: interrupted", exception);
                        }
                    }
                },
                SLEEPS::add);
    }

    private static HttpClient buildClient() throws Exception {
        final String caPath = System.getenv().getOrDefault("CONFORMANCE_CA", "../../certs/ca.crt");
        final java.io.File caFile = new java.io.File(caPath);

        // The harness CA is name-constrained to localhost, so trusting it here
        // cannot be used against any real host. It replaces the system trust
        // store rather than adding to it.
        final java.security.KeyStore trustStore = java.security.KeyStore.getInstance("PKCS12");
        trustStore.load(null, null);

        if (caFile.exists()) {
            final java.security.cert.CertificateFactory factory =
                    java.security.cert.CertificateFactory.getInstance("X.509");

            try (java.io.FileInputStream stream = new java.io.FileInputStream(caFile)) {
                trustStore.setCertificateEntry("payzum-conformance", factory.generateCertificate(stream));
            }
        }

        final javax.net.ssl.TrustManagerFactory trustFactory = javax.net.ssl.TrustManagerFactory.getInstance(
                javax.net.ssl.TrustManagerFactory.getDefaultAlgorithm());
        trustFactory.init(trustStore);

        final SSLContext context = SSLContext.getInstance("TLS");
        context.init(null, trustFactory.getTrustManagers(), new SecureRandom());

        return HttpClient.newBuilder()
                .sslContext(context)
                .followRedirects(HttpClient.Redirect.NEVER)
                .connectTimeout(Duration.ofSeconds(10))
                .build();
    }

    // ------------------------------------------------------------ control plane

    private static Map<String, Object> control(final String method, final String path, final Map<String, Object> payload)
            throws Exception {
        final HttpRequest.Builder builder = HttpRequest.newBuilder(URI.create(baseUrl + path))
                .timeout(Duration.ofSeconds(30))
                .header("Content-Type", "application/json");

        final String token = System.getenv("CONFORMANCE_CONTROL_TOKEN");

        if (token != null && !token.isEmpty()) {
            builder.header("x-conformance-token", token);
        }

        builder.method(method, payload == null
                ? HttpRequest.BodyPublishers.noBody()
                : HttpRequest.BodyPublishers.ofString(controlBody(payload)));

        final HttpResponse<String> response = http.send(builder.build(), HttpResponse.BodyHandlers.ofString());

        return response.body().isEmpty() ? new LinkedHashMap<>() : Json.decode(response.body());
    }

    /**
     * The control plane takes nested values ({@code names} is an array), which the
     * SDK encoder refuses by design because a create body is flat. So the few
     * control bodies are written out here.
     */
    private static String controlBody(final Map<String, Object> payload) {
        final StringBuilder builder = new StringBuilder("{");
        boolean first = true;

        for (final Map.Entry<String, Object> entry : payload.entrySet()) {
            if (!first) {
                builder.append(',');
            }

            first = false;
            builder.append('"').append(entry.getKey()).append("\":");

            final Object value = entry.getValue();

            if (value instanceof List) {
                builder.append('[');

                boolean firstItem = true;

                for (final Object item : (List<?>) value) {
                    if (!firstItem) {
                        builder.append(',');
                    }

                    firstItem = false;

                    if (item instanceof Number) {
                        builder.append(item);
                    } else {
                        builder.append('"').append(String.valueOf(item).replace("\"", "\\\"")).append('"');
                    }
                }

                builder.append(']');
            } else if (value instanceof Number) {
                builder.append(value);
            } else {
                builder.append('"').append(String.valueOf(value).replace("\"", "\\\"")).append('"');
            }
        }

        return builder.append('}').toString();
    }

    private static void reset() throws Exception {
        control("POST", "/__reset", new LinkedHashMap<>());
    }

    private static void scenario(final String name) throws Exception {
        control("POST", "/__scenario", Map.of("names", List.of(name)));
    }

    private static Map<String, Object> calls() throws Exception {
        return control("GET", "/__calls", null);
    }

    @SuppressWarnings("unchecked")
    private static List<Map<String, Object>> requests() throws Exception {
        final List<Map<String, Object>> collected = new ArrayList<>();

        // The control plane answers with an array, which the SDK decoder does not
        // accept by contract, so this one call is read as text and wrapped.
        final HttpRequest request = HttpRequest.newBuilder(URI.create(baseUrl + "/__requests"))
                .GET()
                .timeout(Duration.ofSeconds(30))
                .build();

        final HttpResponse<String> response = http.send(request, HttpResponse.BodyHandlers.ofString());
        final Object parsed = JsonArrayReader.read(response.body());

        for (final Object entry : (List<Object>) parsed) {
            collected.add((Map<String, Object>) entry);
        }

        return collected;
    }

    private static Map<String, Object> signIpn(final Map<String, Object> payload) throws Exception {
        return control("POST", "/__sign-ipn", payload);
    }

    @SuppressWarnings("unchecked")
    private static Map<String, String> headersOf(final Map<String, Object> signed) {
        final Map<String, String> headers = new LinkedHashMap<>();
        ((Map<String, Object>) signed.get("headers")).forEach((key, value) ->
                headers.put(key, String.valueOf(value)));
        return headers;
    }

    @SuppressWarnings("unchecked")
    private static String headerValue(final Map<String, Object> request, final String name) {
        final Map<String, Object> headers = (Map<String, Object>) request.get("headers");

        for (final Map.Entry<String, Object> header : headers.entrySet()) {
            if (header.getKey().toLowerCase(Locale.ROOT).equals(name)) {
                return String.valueOf(header.getValue());
            }
        }

        return "";
    }

    private static boolean throwsValidation(final Runnable action) {
        try {
            action.run();
            return false;
        } catch (final PayzumValidationException exception) {
            return true;
        }
    }

    private static void ignore(final Runnable action) {
        try {
            action.run();
        } catch (final com.payzum.PayzumException exception) {
            // Expected: the scenario under test is a failure.
        }
    }

    private static void record(final String name, final boolean ok, final String detail) {
        final Map<String, Object> check = new LinkedHashMap<>();
        check.put("name", name);
        check.put("ok", ok);
        check.put("detail", detail == null ? "" : detail);
        CHECKS.add(check);
    }

    private static String render(final long failed) {
        final StringBuilder builder = new StringBuilder();
        builder.append("{\n  \"sdk\": \"java\",\n  \"base\": ").append(quote(baseUrl))
                .append(",\n  \"total\": ").append(CHECKS.size())
                .append(",\n  \"failed\": ").append(failed)
                .append(",\n  \"checks\": [\n");

        for (int index = 0; index < CHECKS.size(); index++) {
            final Map<String, Object> check = CHECKS.get(index);
            builder.append("    {\"name\": ").append(quote((String) check.get("name")))
                    .append(", \"ok\": ").append(check.get("ok"))
                    .append(", \"detail\": ").append(quote((String) check.get("detail")))
                    .append(index + 1 < CHECKS.size() ? "},\n" : "}\n");
        }

        builder.append("  ]\n}");
        return builder.toString();
    }

    private static String quote(final String value) {
        final StringBuilder builder = new StringBuilder("\"");

        for (final char character : value.toCharArray()) {
            switch (character) {
                case '"':
                    builder.append("\\\"");
                    break;
                case '\\':
                    builder.append("\\\\");
                    break;
                case '\n':
                    builder.append("\\n");
                    break;
                case '\r':
                    builder.append("\\r");
                    break;
                case '\t':
                    builder.append("\\t");
                    break;
                default:
                    if (character < ' ') {
                        builder.append(String.format("\\u%04x", (int) character));
                    } else {
                        builder.append(character);
                    }
            }
        }

        return builder.append('"').toString();
    }

    /** Header maps for tests, case-insensitive on lookup. */
    static final class FakeHeaders {
        private FakeHeaders() {
        }

        static Map<String, String> of(final String name, final String value) {
            final Map<String, String> headers = new java.util.TreeMap<>(String.CASE_INSENSITIVE_ORDER);
            headers.put(name, value);
            return headers;
        }
    }
}
