using System.Globalization;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using Payzum;

namespace Payzum.Conformance;

/// <summary>
/// Conformance runner for the .NET SDK.
/// </summary>
/// <remarks>
/// Emits the same check names as the PHP reference runner, so compare.mjs can
/// prove that every language implements the same contract rather than a similar
/// one.
/// </remarks>
public static class Program
{
    private static readonly List<(string Name, bool Ok, string Detail)> Checks = new();
    private static readonly List<TimeSpan> Sleeps = new();

    private static string baseUrl = "https://localhost:8443";
    private static string caPath = string.Empty;
    private static HttpClient http = new();

    public static async Task<int> Main()
    {
        baseUrl = Environment.GetEnvironmentVariable("CONFORMANCE_URL") ?? "https://localhost:8443";
        caPath = Environment.GetEnvironmentVariable("CONFORMANCE_CA")
            ?? Path.Combine("..", "..", "certs", "ca.crt");
        var secret = Environment.GetEnvironmentVariable("CONFORMANCE_WEBHOOK_SECRET")
            ?? "payzum_test_webhook_secret_do_not_use_in_production";
        var apiKey = new string('k', 64);

        http = BuildClient(caPath);

        try
        {
            await RunAsync(apiKey, secret);
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine($"runner aborted: {exception.GetType().Name}: {exception.Message}");
            Console.WriteLine(JsonSerializer.Serialize(new { sdk = "csharp", checks = Array.Empty<object>(), total = 0, failed = 1 }));
            return 1;
        }

        var failed = Checks.Count(check => !check.Ok);
        foreach (var check in Checks.Where(check => !check.Ok))
        {
            Console.Error.WriteLine($"  FAIL {check.Name} {check.Detail}");
        }

        var report = new
        {
            sdk = "csharp",
            @base = baseUrl,
            total = Checks.Count,
            failed,
            checks = Checks.Select(check => new { name = check.Name, ok = check.Ok, detail = check.Detail }),
        };

        Console.WriteLine(JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }));
        Console.Error.WriteLine($"[csharp] {Checks.Count} checks, {failed} failed");

        return failed == 0 ? 0 : 1;
    }

    private static async Task RunAsync(string apiKey, string secret)
    {
        // ------------------------------------------------------------ create flow
        await ResetAsync();
        await ScenarioAsync("create_ok_draft");
        var client = NewClient(apiKey);

        try
        {
            var invoice = await client.Payments.CreateAsync(new CreatePaymentParams
            {
                PriceAmount = "49.99",
                PriceCurrency = "usd",
                PayCurrency = "all",
                OrderId = "conf-draft-1",
            });

            Record("create_draft_payment_id", invoice.PaymentId == "pzi_conf_draft_0001", invoice.PaymentId ?? "");
            Record("create_draft_pay_currency_null",
                invoice.Raw.ContainsKey("pay_currency") && invoice.Raw["pay_currency"] is null,
                invoice.PayCurrency ?? "missing");
            Record("create_draft_invoice_url",
                invoice.InvoiceUrl?.StartsWith("https://", StringComparison.Ordinal) == true,
                invoice.InvoiceUrl ?? "");
        }
        catch (Exception exception)
        {
            Record("create_draft_payment_id", false, exception.Message);
            Record("create_draft_pay_currency_null", false, exception.Message);
            Record("create_draft_invoice_url", false, exception.Message);
        }

        var requests = await RequestsAsync();
        var last = requests[^1];
        Record("outbound_price_amount_is_json_number", last.Body.Contains("\"price_amount\":49.99", StringComparison.Ordinal), last.Body);
        Record("outbound_amount_keeps_digits", !last.Body.Contains("\"price_amount\":\"", StringComparison.Ordinal), last.Body);
        Record("outbound_order_id_stays_a_string", last.Body.Contains("\"order_id\":\"conf-draft-1\"", StringComparison.Ordinal), last.Body);
        Record("api_key_header_present", HeaderValue(last.Headers, "x-api-key") == apiKey, "");
        Record("user_agent_names_the_sdk",
            HeaderValue(last.Headers, "user-agent").StartsWith("payzum-dotnet/", StringComparison.Ordinal), "");

        // -------------------------------------------------------------- decimals
        await ResetAsync();
        await ScenarioAsync("decimals_18");

        try
        {
            var dec = await NewClient(apiKey).Payments.CreateAsync(new CreatePaymentParams
            {
                PriceAmount = "0.123456789012345678",
                PriceCurrency = "usd",
                PayCurrency = "all",
            });

            Record("decimals_inbound_preserved", dec.PriceAmount == "0.123456789012345678", dec.PriceAmount ?? "");
            Record("bigint_inbound_preserved", dec.ActuallyPaid == "12345678901234567890", dec.ActuallyPaid ?? "");
        }
        catch (Exception exception)
        {
            Record("decimals_inbound_preserved", false, exception.Message);
            Record("bigint_inbound_preserved", false, exception.Message);
        }

        // --------------------------------------------------------------- retries
        await ResetAsync();
        await ScenarioAsync("rate_limit_then_ok");
        Sleeps.Clear();
        await Ignore(() => NewClient(apiKey).Payments.ListAsync());
        Record("retry_rate_limit_then_ok", (await CallsAsync())["rate_limit_then_ok"] == 2, "");
        Record("retry_honours_retry_after", Sleeps.Count > 0 && Sleeps[0] >= TimeSpan.FromSeconds(1), string.Join(",", Sleeps));

        await ResetAsync();
        await ScenarioAsync("quota_exceeded");
        PayzumApiException? quotaError = null;

        try
        {
            await NewClient(apiKey).Payments.ListAsync();
        }
        catch (PayzumApiException error)
        {
            quotaError = error;
        }

        Record("quota_exceeded_not_retried",
            (await CallsAsync())["quota_exceeded"] == 1 && quotaError is { IsRetryable: false },
            quotaError?.Code ?? "no error");

        await ResetAsync();
        await ScenarioAsync("internal_then_ok");
        await Ignore(() => NewClient(apiKey).Payments.ListAsync());
        Record("internal_error_retried", (await CallsAsync())["internal_then_ok"] == 2, "");

        await ResetAsync();
        await ScenarioAsync("rate_provider_down_then_ok");
        await Ignore(() => NewClient(apiKey).Payments.ListAsync());
        Record("rate_provider_down_retried", (await CallsAsync())["rate_provider_down_then_ok"] == 2, "");

        // ------------------------------------------------ create idempotency rules
        await ResetAsync();
        await ScenarioAsync("create_500_no_key");
        Sleeps.Clear();
        await Ignore(() => NewClient(apiKey).Payments.CreateAsync(new CreatePaymentParams
        {
            PriceAmount = "1.00",
            PriceCurrency = "usd",
            PayCurrency = "all",
        }));
        Record("create_without_key_not_retried", (await CallsAsync())["create_500_no_key"] == 1, "");
        Record("create_without_key_sleeps_not_at_all", Sleeps.Count == 0, string.Join(",", Sleeps));

        await ResetAsync();
        await ScenarioAsync("create_500_with_key");
        Sleeps.Clear();
        await Ignore(() => NewClient(apiKey).Payments.CreateAsync(new CreatePaymentParams
        {
            PriceAmount = "1.00",
            PriceCurrency = "usd",
            PayCurrency = "all",
            IdempotencyKey = "conf-order-1",
        }));
        var sent = await RequestsAsync();
        Record("create_with_key_retried", (await CallsAsync())["create_500_with_key"] == 2, "");
        Record("create_with_key_waits_consistency_window",
            Sleeps.Count > 0 && Sleeps[0] >= TimeSpan.FromSeconds(60), string.Join(",", Sleeps));
        Record("idempotency_key_header_sent", HeaderValue(sent[0].Headers, "idempotency-key") == "conf-order-1", "");

        // ---------------------------------------------------------- error shapes
        await ResetAsync();
        await ScenarioAsync("unknown_code");
        PayzumApiException? unknown = null;

        try
        {
            await NewClient(apiKey).Payments.GetAsync("conf-x");
        }
        catch (PayzumApiException error)
        {
            unknown = error;
        }

        Record("unknown_code_surfaced", unknown is { Code: "SOMETHING_NEW", IsKnownCode: false }, unknown?.Code ?? "");

        await ResetAsync();
        await ScenarioAsync("payment_not_found");
        PayzumApiException? notFound = null;

        try
        {
            await NewClient(apiKey).Payments.GetAsync("conf-notfound");
        }
        catch (PayzumApiException error)
        {
            notFound = error;
        }

        Record("payment_not_found_maps", notFound?.Code == "PAYMENT_NOT_FOUND", notFound?.Code ?? "");

        await ResetAsync();
        await ScenarioAsync("legacy_buyer_error");
        PayzumApiException? legacy = null;

        try
        {
            await NewClient(apiKey).Payments.GetAsync("conf-notfound");
        }
        catch (PayzumApiException error)
        {
            legacy = error;
        }

        Record("legacy_buyer_error_slug", legacy?.LegacySlug == "invalid_invoice_id", legacy?.LegacySlug ?? "");

        await ResetAsync();
        await ScenarioAsync("html_502");
        PayzumApiException? html = null;

        try
        {
            await NewClient(apiKey).Payments.GetAsync("conf-x");
        }
        catch (PayzumApiException error)
        {
            html = error;
        }

        Record("html_502_is_error", html?.StatusCode == 502, html?.StatusCode.ToString(CultureInfo.InvariantCulture) ?? "");

        await ResetAsync();
        await ScenarioAsync("slow_body");
        var timedOut = false;

        try
        {
            await NewClient(apiKey).Payments.GetAsync("conf-x");
        }
        catch (PayzumTransportException)
        {
            timedOut = true;
        }

        Record("timeout_is_transport_error", timedOut, "");

        // ------------------------------------------------------- public surface
        await ResetAsync();
        client = NewClient(apiKey);
        var health = await client.HealthAsync();
        var first = (await RequestsAsync())[0];
        Record("health_is_unauthenticated",
            health["status"] as string == "ok" && HeaderValue(first.Headers, "x-api-key").Length == 0, "");

        var currencies = await client.Currencies.ListAsync();
        Record("currencies_reads_detailed",
            currencies.Count > 0 && currencies[0].Network == "matic" && currencies[0].Code == "usdcmatic", "");

        var page = await client.Payments.ListAsync();
        Record("list_returns_pagination", page.Limit == 10, page.Limit.ToString(CultureInfo.InvariantCulture));

        var buyer = await client.Invoices.StatusAsync("pzi_aaaaaaaaaaaaaaaaaaaaaaaa");
        Record("buyer_surface_status",
            buyer.Status == PaymentStatus.Finished && buyer.PayAmount == "49.99", buyer.PayAmount ?? "");

        // ------------------------------------------------------------- statuses
        Record("status_merchant_finished", PaymentStatuses.FromMerchant("finished") == PaymentStatus.Finished, "");
        Record("status_buyer_overpaid_is_finished", PaymentStatuses.FromBuyer("overpaid") == PaymentStatus.Finished, "");
        Record("status_buyer_cancelled_is_failed", PaymentStatuses.FromBuyer("cancelled") == PaymentStatus.Failed, "");
        Record("status_only_finished_is_paid",
            PaymentStatuses.IsPaid(PaymentStatus.Finished) && !PaymentStatuses.IsPaid(PaymentStatus.PartiallyPaid), "");
        Record("status_finished_is_terminal",
            PaymentStatuses.IsTerminal(PaymentStatus.Finished) && !PaymentStatuses.IsTerminal(PaymentStatus.Waiting), "");

        var unknownStatusThrows = false;
        try
        {
            PaymentStatuses.FromMerchant("unconfirmed");
        }
        catch (PayzumUnknownStatusException)
        {
            unknownStatusThrows = true;
        }

        Record("status_unknown_throws", unknownStatusThrows, "");

        // -------------------------------------------------------------- vectors
        await VectorsAsync(secret);

        // --------------------------------------------------------- local guards
        var shortKeyRejected = false;
        try
        {
            _ = new PayzumConfig("too-short");
        }
        catch (PayzumValidationException)
        {
            shortKeyRejected = true;
        }

        Record("short_api_key_rejected", shortKeyRejected, "");

        var httpRejected = false;
        try
        {
            _ = new PayzumConfig(apiKey, "http://merchant.payzum.com", TimeSpan.FromSeconds(30), 3);
        }
        catch (PayzumValidationException)
        {
            httpRejected = true;
        }

        Record("plain_http_rejected", httpRejected, "");

        var guards = true;
        client = NewClient(apiKey);

        guards &= await ThrowsValidation(() => client.Payments.CreateAsync(new CreatePaymentParams
        {
            PriceAmount = "49.99", PriceCurrency = "usd", PayCurrency = "all", PricingMode = "direct",
        }));
        guards &= await ThrowsValidation(() => client.Payments.ListAsync(sortBy: "nonsense"));
        guards &= await ThrowsValidation(() => client.Invoices.StatusAsync("not-an-id"));
        guards &= await ThrowsValidation(() => client.Payments.CreateAsync(new CreatePaymentParams
        {
            PriceAmount = "not-a-number", PriceCurrency = "usd", PayCurrency = "all",
        }));

        Record("resource_guards_reject_bad_input", guards, "");
    }

    private static async Task VectorsAsync(string secret)
    {
        var root = Environment.GetEnvironmentVariable("CONFORMANCE_SDKS_ROOT")
            ?? Path.Combine("..", "..", "..");
        var path = Path.Combine(root, "payzum-openapi", "vectors", "webhook-signatures.json");

        using var stream = File.OpenRead(path);
        using var corpus = await JsonDocument.ParseAsync(stream);

        var corpusSecret = corpus.RootElement.GetProperty("secret").GetString()!;
        var window = corpus.RootElement.GetProperty("replay_window_seconds").GetInt32();
        var verifier = new WebhookVerifier(corpusSecret, TimeSpan.FromSeconds(window));
        var fixedNow = DateTimeOffset.FromUnixTimeSeconds(1_788_000_000);

        var specs = new (string Scheme, string Header, bool Timed)[]
        {
            ("payment_ipn", "x-nowpayments-sig", true),
            ("mass_payout", "X-Payzum-Signature", true),
            ("coinpayments_ipn", "HMAC", false),
        };

        foreach (var (scheme, header, timed) in specs)
        {
            var spec = corpus.RootElement.GetProperty("schemes").GetProperty(scheme);
            var ok = true;

            foreach (var testCase in spec.GetProperty("cases").EnumerateArray())
            {
                var accepted = Accepts(
                    verifier, scheme,
                    testCase.GetProperty("body").GetString()!,
                    new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
                    {
                        [header] = testCase.GetProperty("signature").GetString()!,
                    },
                    timed ? fixedNow : null);

                ok &= accepted == testCase.GetProperty("valid").GetBoolean();
            }

            foreach (var testCase in spec.GetProperty("replay_cases").EnumerateArray())
            {
                var accepted = Accepts(
                    verifier, scheme,
                    testCase.GetProperty("body").GetString()!,
                    new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
                    {
                        [header] = testCase.GetProperty("signature").GetString()!,
                    },
                    DateTimeOffset.FromUnixTimeSeconds(testCase.GetProperty("now").GetInt64()));

                ok &= accepted == testCase.GetProperty("accept").GetBoolean();
            }

            Record($"vectors_{scheme}", ok, "");
        }

        var valid = corpus.RootElement.GetProperty("schemes").GetProperty("payment_ipn").GetProperty("cases")[0];
        var crossRejected = false;

        try
        {
            verifier.VerifyPaymentIpn(
                valid.GetProperty("body").GetString()!,
                new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
                {
                    ["X-Payzum-Signature"] = valid.GetProperty("signature").GetString()!,
                },
                fixedNow);
        }
        catch (PayzumSignatureException error)
        {
            crossRejected = error.Reason == PayzumSignatureException.MissingHeader;
        }

        Record("cross_scheme_header_rejected", crossRejected, "");

        var signed = await SignIpnAsync(new { scheme = "payment_ipn", eventAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds() });
        Record("server_signed_ipn_verifies", Accepts(verifier, "payment_ipn", signed.Body, signed.Headers, null), "");

        var stale = await SignIpnAsync(new { scheme = "payment_ipn", eventAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - 700 });
        Record("stale_event_rejected", ReasonOf(() => verifier.VerifyPaymentIpn(stale.Body, stale.Headers, null)) == PayzumSignatureException.StaleEvent, "");

        var future = await SignIpnAsync(new { scheme = "payment_ipn", eventAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds() + 700 });
        Record("future_event_rejected", ReasonOf(() => verifier.VerifyPaymentIpn(future.Body, future.Headers, null)) == PayzumSignatureException.StaleEvent, "");

        var cgiOk = true;
        foreach (var variant in new[] { "X-NowPayments-Sig", "x-nowpayments-sig", "HTTP_X_NOWPAYMENTS_SIG" })
        {
            cgiOk &= Accepts(
                verifier, "payment_ipn",
                valid.GetProperty("body").GetString()!,
                new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
                {
                    [variant] = valid.GetProperty("signature").GetString()!,
                },
                fixedNow);
        }

        Record("header_case_and_cgi_variants", cgiOk, "");

        Record("event_id_read",
            WebhookVerifier.EventId(new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
            {
                ["X-Payzum-Event-Id"] = "ipn_abc",
            }) == "ipn_abc", "");

        var forged = await SignIpnAsync(new
        {
            scheme = "payment_ipn",
            eventAt = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            headerEventId = "ipn_forged",
        });
        Record("unsigned_event_id_rejected",
            ReasonOf(() => verifier.VerifyPaymentIpn(forged.Body, forged.Headers, null)) == PayzumSignatureException.BadSignature, "");

        Record("ipn_event_types_are_five",
            WebhookVerifier.IpnEventTypes.Length == 5
            && WebhookVerifier.IsIpnEventType("wrong_token_received")
            && !WebhookVerifier.IsIpnEventType("invoice.partial"), "");
    }

    private static string ReasonOf(Action action)
    {
        try
        {
            action();
            return "";
        }
        catch (PayzumSignatureException error)
        {
            return error.Reason;
        }
    }

    private static bool Accepts(
        WebhookVerifier verifier, string scheme, string body,
        Dictionary<string, string> headers, DateTimeOffset? now)
    {
        try
        {
            switch (scheme)
            {
                case "payment_ipn":
                    verifier.VerifyPaymentIpn(body, headers, now);
                    break;
                case "mass_payout":
                    verifier.VerifyMassPayout(body, headers, now);
                    break;
                default:
                    verifier.VerifyCoinPaymentsIpn(body, headers);
                    break;
            }

            return true;
        }
        catch (PayzumSignatureException)
        {
            return false;
        }
    }

    private static PayzumClient NewClient(string apiKey)
    {
        var handler = new HttpClientHandler
        {
            AllowAutoRedirect = false,
            ServerCertificateCustomValidationCallback = (_, _, _, _) => true,
        };

        _ = handler;

        return new PayzumClient(
            new PayzumConfig(apiKey, baseUrl, TimeSpan.FromSeconds(2), 3),
            new PayzumHttpTransport(http),
            (delay, _) =>
            {
                Sleeps.Add(delay);
                return Task.CompletedTask;
            });
    }

    private static HttpClient BuildClient(string caFile)
    {
        var handler = new HttpClientHandler { AllowAutoRedirect = false };

        if (File.Exists(caFile))
        {
            var pem = File.ReadAllText(caFile);
            handler.ServerCertificateCustomValidationCallback = (_, certificate, _, _) =>
            {
                if (certificate is null)
                {
                    return false;
                }

                using var chain = new System.Security.Cryptography.X509Certificates.X509Chain();
                chain.ChainPolicy.TrustMode = System.Security.Cryptography.X509Certificates.X509ChainTrustMode.CustomRootTrust;
                chain.ChainPolicy.CustomTrustStore.Add(
                    System.Security.Cryptography.X509Certificates.X509Certificate2.CreateFromPem(pem));
                chain.ChainPolicy.RevocationMode = System.Security.Cryptography.X509Certificates.X509RevocationMode.NoCheck;

                return chain.Build(certificate);
            };
        }

        return new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(30) };
    }

    private static void Record(string name, bool ok, string detail) =>
        Checks.Add((name, ok, detail ?? string.Empty));

    private static async Task Ignore(Func<Task> action)
    {
        try
        {
            await action();
        }
        catch (PayzumException)
        {
        }
    }

    private static async Task<bool> ThrowsValidation(Func<Task> action)
    {
        try
        {
            await action();
            return false;
        }
        catch (PayzumValidationException)
        {
            return true;
        }
    }

    // ------------------------------------------------------------ control plane

    private sealed class RecordedRequest
    {
        public string Method { get; set; } = string.Empty;

        public string Path { get; set; } = string.Empty;

        public Dictionary<string, string> Headers { get; set; } = new();

        public string Body { get; set; } = string.Empty;
    }

    private sealed record SignedIpn(string Body, Dictionary<string, string> Headers);

    private static async Task<JsonElement> ControlAsync(HttpMethod method, string path, object? payload = null)
    {
        using var request = new HttpRequestMessage(method, baseUrl + path);

        if (payload is not null)
        {
            request.Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");
        }

        var token = Environment.GetEnvironmentVariable("CONFORMANCE_CONTROL_TOKEN");
        if (!string.IsNullOrEmpty(token))
        {
            request.Headers.Add("x-conformance-token", token);
        }

        using var response = await http.SendAsync(request);
        var text = await response.Content.ReadAsStringAsync();

        return string.IsNullOrEmpty(text) ? default : JsonDocument.Parse(text).RootElement.Clone();
    }

    private static Task ResetAsync() => ControlAsync(HttpMethod.Post, "/__reset", new { });

    private static Task ScenarioAsync(string name) =>
        ControlAsync(HttpMethod.Post, "/__scenario", new { names = new[] { name } });

    private static async Task<Dictionary<string, int>> CallsAsync()
    {
        var document = await ControlAsync(HttpMethod.Get, "/__calls");
        var result = new Dictionary<string, int>(StringComparer.Ordinal);

        foreach (var property in document.EnumerateObject())
        {
            result[property.Name] = property.Value.GetInt32();
        }

        return result;
    }

    private static async Task<List<RecordedRequest>> RequestsAsync()
    {
        var document = await ControlAsync(HttpMethod.Get, "/__requests");
        var result = new List<RecordedRequest>();

        foreach (var entry in document.EnumerateArray())
        {
            var item = new RecordedRequest
            {
                Method = entry.GetProperty("method").GetString() ?? string.Empty,
                Path = entry.GetProperty("path").GetString() ?? string.Empty,
                Body = entry.GetProperty("body").GetString() ?? string.Empty,
            };

            foreach (var header in entry.GetProperty("headers").EnumerateObject())
            {
                item.Headers[header.Name] = header.Value.GetString() ?? string.Empty;
            }

            result.Add(item);
        }

        return result;
    }

    private static async Task<SignedIpn> SignIpnAsync(object payload)
    {
        var document = await ControlAsync(HttpMethod.Post, "/__sign-ipn", payload);
        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        foreach (var header in document.GetProperty("headers").EnumerateObject())
        {
            headers[header.Name] = header.Value.GetString() ?? string.Empty;
        }

        return new SignedIpn(document.GetProperty("body").GetString() ?? string.Empty, headers);
    }

    private static string HeaderValue(Dictionary<string, string> headers, string name) =>
        headers.TryGetValue(name, out var value)
            ? value
            : headers.FirstOrDefault(pair => string.Equals(pair.Key, name, StringComparison.OrdinalIgnoreCase)).Value
              ?? string.Empty;
}
