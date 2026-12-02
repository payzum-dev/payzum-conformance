// Conformance runner for the Go SDK.
//
// Emits the same check names as the PHP reference runner so compare.mjs can
// prove both languages implement the same contract.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/payzum-dev/payzum-go"
	"github.com/payzum-dev/payzum-go/webhooks"
)

type check struct {
	Name   string `json:"name"`
	OK     bool   `json:"ok"`
	Detail string `json:"detail,omitempty"`
}

type report struct {
	SDK    string  `json:"sdk"`
	Base   string  `json:"base"`
	Total  int     `json:"total"`
	Failed int     `json:"failed"`
	Checks []check `json:"checks"`
}

var (
	checks  []check
	sleeps  []time.Duration
	baseURL string
	httpc   *http.Client
)

func record(name string, ok bool, detail ...string) {
	text := ""
	if len(detail) > 0 {
		text = detail[0]
	}
	checks = append(checks, check{Name: name, OK: ok, Detail: text})
}

func main() {
	baseURL = envOr("CONFORMANCE_URL", "https://localhost:8443")
	caPath := envOr("CONFORMANCE_CA", filepath.Join("..", "..", "certs", "ca.crt"))
	secret := envOr("CONFORMANCE_WEBHOOK_SECRET", "payzum_test_webhook_secret_do_not_use_in_production")
	apiKey := strings.Repeat("k", 64)

	client, err := clientWithCA(caPath)
	if err == nil {
		httpc = client
		err = safeRun(apiKey, secret)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "runner aborted: %v\n", err)
		fmt.Println(`{"sdk":"go","checks":[],"total":0,"failed":1}`)
		os.Exit(1)
	}

	failed := 0
	for _, c := range checks {
		if !c.OK {
			failed++
			fmt.Fprintf(os.Stderr, "  FAIL %s %s\n", c.Name, c.Detail)
		}
	}

	out := report{SDK: "go", Base: baseURL, Total: len(checks), Failed: failed, Checks: checks}
	encoder := json.NewEncoder(os.Stdout)
	encoder.SetIndent("", "  ")
	if err := encoder.Encode(out); err != nil {
		// No report on stdout means compare.mjs fails it as unreadable; say why.
		fmt.Fprintf(os.Stderr, "runner: write report: %v\n", err)
		os.Exit(1)
	}

	fmt.Fprintf(os.Stderr, "[go] %d checks, %d failed\n", len(checks), failed)

	if failed > 0 {
		os.Exit(1)
	}
}

// safeRun turns a control-plane abort into an error so main can still emit a
// well-formed failing report.
func safeRun(apiKey, secret string) (err error) {
	defer func() {
		if recovered := recover(); recovered != nil {
			controlErr, ok := recovered.(errControl)
			if !ok {
				panic(recovered)
			}
			err = controlErr
		}
	}()

	return run(apiKey, secret)
}

func run(apiKey, secret string) error {
	ctx := context.Background()

	checkCreateFlow(ctx, apiKey)
	checkDecimals(ctx, apiKey)
	checkRetries(ctx, apiKey)
	checkCreateIdempotency(ctx, apiKey)
	checkErrorShapes(ctx, apiKey)
	checkPublicSurface(ctx, apiKey)
	checkStatuses()
	if err := vectors(secret); err != nil {
		return err
	}
	checkLocalGuards(ctx, apiKey)

	return nil
}

// ------------------------------------------------------------ create flow
func checkCreateFlow(ctx context.Context, apiKey string) {
	reset()
	scenario("create_ok_draft")
	client := newClient(apiKey)

	invoice, err := client.Payments().Create(ctx, payzum.CreatePaymentParams{
		PriceAmount:   "49.99",
		PriceCurrency: "usd",
		PayCurrency:   "all",
		OrderID:       "conf-draft-1",
	})
	if err != nil {
		record("create_draft_payment_id", false, err.Error())
	} else {
		record("create_draft_payment_id", invoice.String("payment_id") == "pzi_conf_draft_0001", invoice.String("payment_id"))
		record("create_draft_pay_currency_null", invoice.IsNull("pay_currency"), fmt.Sprint(invoice["pay_currency"]))
		record("create_draft_invoice_url", strings.HasPrefix(invoice.String("invoice_url"), "https://"), invoice.String("invoice_url"))
	}

	last := lastRequest()
	record("outbound_price_amount_is_json_number", strings.Contains(last.Body, `"price_amount":49.99`), last.Body)
	record("outbound_amount_keeps_digits", !strings.Contains(last.Body, `"price_amount":"`), last.Body)
	record("outbound_order_id_stays_a_string", strings.Contains(last.Body, `"order_id":"conf-draft-1"`), last.Body)
	record("api_key_header_present", last.Headers["x-api-key"] == apiKey)
	record("user_agent_names_the_sdk", strings.HasPrefix(last.Headers["user-agent"], "payzum-go/"))
}

// -------------------------------------------------------------- decimals
func checkDecimals(ctx context.Context, apiKey string) {
	reset()
	scenario("decimals_18")
	client := newClient(apiKey)
	dec, err := client.Payments().Create(ctx, payzum.CreatePaymentParams{
		PriceAmount:   "0.123456789012345678",
		PriceCurrency: "usd",
		PayCurrency:   "all",
	})
	if err != nil {
		record("decimals_inbound_preserved", false, err.Error())
		record("bigint_inbound_preserved", false, err.Error())
	} else {
		record("decimals_inbound_preserved", dec.String("price_amount") == "0.123456789012345678", dec.String("price_amount"))
		record("bigint_inbound_preserved", dec.String("actually_paid") == "12345678901234567890", dec.String("actually_paid"))
	}
}

// --------------------------------------------------------------- retries
func checkRetries(ctx context.Context, apiKey string) {
	reset()
	scenario("rate_limit_then_ok")
	sleeps = nil
	client := newClient(apiKey)
	_, _ = client.Payments().List(ctx, payzum.DefaultListOptions())
	record("retry_rate_limit_then_ok", calls()["rate_limit_then_ok"] == 2, fmt.Sprint(calls()))
	record("retry_honours_retry_after", len(sleeps) > 0 && sleeps[0] >= time.Second, fmt.Sprint(sleeps))

	reset()
	scenario("quota_exceeded")
	client = newClient(apiKey)
	_, err := client.Payments().List(ctx, payzum.DefaultListOptions())
	quotaErr, isAPI := payzum.IsAPIError(err)
	record("quota_exceeded_not_retried",
		calls()["quota_exceeded"] == 1 && isAPI && !quotaErr.IsRetryable(),
		fmt.Sprintf("%v %v", calls(), err))

	reset()
	scenario("internal_then_ok")
	client = newClient(apiKey)
	_, _ = client.Payments().List(ctx, payzum.DefaultListOptions())
	record("internal_error_retried", calls()["internal_then_ok"] == 2, fmt.Sprint(calls()))

	reset()
	scenario("rate_provider_down_then_ok")
	client = newClient(apiKey)
	_, _ = client.Payments().List(ctx, payzum.DefaultListOptions())
	record("rate_provider_down_retried", calls()["rate_provider_down_then_ok"] == 2, fmt.Sprint(calls()))
}

// ------------------------------------------------ create idempotency rules
func checkCreateIdempotency(ctx context.Context, apiKey string) {
	reset()
	scenario("create_500_no_key")
	sleeps = nil
	client := newClient(apiKey)
	_, _ = client.Payments().Create(ctx, payzum.CreatePaymentParams{
		PriceAmount: "1.00", PriceCurrency: "usd", PayCurrency: "all",
	})
	record("create_without_key_not_retried", calls()["create_500_no_key"] == 1, fmt.Sprint(calls()))
	record("create_without_key_sleeps_not_at_all", len(sleeps) == 0, fmt.Sprint(sleeps))

	reset()
	scenario("create_500_with_key")
	sleeps = nil
	client = newClient(apiKey)
	_, _ = client.Payments().Create(ctx, payzum.CreatePaymentParams{
		PriceAmount: "1.00", PriceCurrency: "usd", PayCurrency: "all", IdempotencyKey: "conf-order-1",
	})
	sent := firstRequest()
	record("create_with_key_retried", calls()["create_500_with_key"] == 2, fmt.Sprint(calls()))
	record("create_with_key_waits_consistency_window", len(sleeps) > 0 && sleeps[0] >= 60*time.Second, fmt.Sprint(sleeps))
	record("idempotency_key_header_sent", sent.Headers["idempotency-key"] == "conf-order-1")
}

// ---------------------------------------------------------- error shapes
func checkErrorShapes(ctx context.Context, apiKey string) {
	reset()
	scenario("unknown_code")
	client := newClient(apiKey)
	_, err := client.Payments().Get(ctx, "conf-x")
	apiErr, ok := payzum.IsAPIError(err)
	record("unknown_code_surfaced", ok && apiErr.Code == "SOMETHING_NEW" && apiErr.Known == "")

	reset()
	scenario("payment_not_found")
	client = newClient(apiKey)
	_, err = client.Payments().Get(ctx, "conf-notfound")
	record("payment_not_found_maps", errors.Is(err, payzum.CodePaymentNotFound))

	reset()
	scenario("legacy_buyer_error")
	client = newClient(apiKey)
	_, err = client.Payments().Get(ctx, "conf-notfound")
	apiErr, ok = payzum.IsAPIError(err)
	record("legacy_buyer_error_slug", ok && apiErr.LegacySlug == "invalid_invoice_id")

	reset()
	scenario("html_502")
	client = newClient(apiKey)
	_, err = client.Payments().Get(ctx, "conf-x")
	apiErr, ok = payzum.IsAPIError(err)
	record("html_502_is_error", ok && apiErr.StatusCode == 502)

	reset()
	scenario("slow_body")
	client = newClient(apiKey)
	_, err = client.Payments().Get(ctx, "conf-x")
	_, isTransport := payzum.IsTransportError(err)
	record("timeout_is_transport_error", isTransport, fmt.Sprint(err))
}

// ------------------------------------------------------- public surface
func checkPublicSurface(ctx context.Context, apiKey string) {
	reset()
	client := newClient(apiKey)
	health, err := client.Health(ctx)
	healthRequest := firstRequest()
	record("health_is_unauthenticated", err == nil && health["status"] == "ok" && healthRequest.Path == "/v1/status" && healthRequest.Headers["x-api-key"] == "")

	currencies, err := client.Currencies().List(ctx)
	record("currencies_reads_detailed", err == nil && len(currencies) > 0 && currencies[0].Network == "matic" && currencies[0].Code == "usdcmatic")

	page, err := client.Payments().List(ctx, payzum.DefaultListOptions())
	record("list_returns_pagination", err == nil && page.Limit == 10)

	buyer, err := client.Invoices().Status(ctx, "pzi_aaaaaaaaaaaaaaaaaaaaaaaa")
	record("buyer_surface_status", err == nil && buyer.Status == payzum.StatusFinished && buyer.PayAmount == "49.99", fmt.Sprint(err))
}

// ------------------------------------------------------------- statuses
func checkStatuses() {
	finished, err := payzum.FromMerchant("finished")
	record("status_merchant_finished", err == nil && finished == payzum.StatusFinished)
	overpaid, err := payzum.FromBuyer("overpaid")
	record("status_buyer_overpaid_is_finished", err == nil && overpaid == payzum.StatusFinished)
	cancelled, err := payzum.FromBuyer("cancelled")
	record("status_buyer_cancelled_is_failed", err == nil && cancelled == payzum.StatusFailed)
	record("status_only_finished_is_paid", finished.IsPaid() && !payzum.StatusPartiallyPaid.IsPaid())
	record("status_finished_is_terminal", finished.IsTerminal() && !payzum.StatusWaiting.IsTerminal())
	_, err = payzum.FromMerchant("unconfirmed")
	record("status_unknown_throws", err != nil)
}

// --------------------------------------------------------- local guards
func checkLocalGuards(ctx context.Context, apiKey string) {
	_, err := payzum.New("too-short")
	record("short_api_key_rejected", err != nil)

	_, err = payzum.NewWithConfig(payzum.Config{
		APIKey: apiKey, BaseURL: "http://merchant.payzum.com",
	})
	record("plain_http_rejected", err != nil)

	guards := true
	client := newClient(apiKey)
	if _, err := client.Payments().Create(ctx, payzum.CreatePaymentParams{
		PriceAmount: "49.99", PriceCurrency: "usd", PayCurrency: "all", PricingMode: "direct",
	}); err == nil {
		guards = false
	}
	if _, err := client.Payments().List(ctx, payzum.ListOptions{Limit: 10, Page: 0, SortBy: "nonsense", OrderBy: "desc"}); err == nil {
		guards = false
	}
	if _, err := client.Invoices().Status(ctx, "not-an-id"); err == nil {
		guards = false
	}
	if _, err := client.Payments().Create(ctx, payzum.CreatePaymentParams{
		PriceAmount: "not-a-number", PriceCurrency: "usd", PayCurrency: "all",
	}); err == nil {
		guards = false
	}
	record("resource_guards_reject_bad_input", guards)
}

// vectorCorpus is the shared webhook signature corpus from payzum-openapi.
type vectorCorpus struct {
	Secret              string `json:"secret"`
	ReplayWindowSeconds int    `json:"replay_window_seconds"`
	Schemes             map[string]struct {
		Cases []struct {
			Name      string `json:"name"`
			Body      string `json:"body"`
			Signature string `json:"signature"`
			Valid     bool   `json:"valid"`
		} `json:"cases"`
		ReplayCases []struct {
			Name      string `json:"name"`
			Body      string `json:"body"`
			Signature string `json:"signature"`
			Now       int64  `json:"now"`
			Accept    bool   `json:"accept"`
		} `json:"replay_cases"`
	} `json:"schemes"`
}

// fixedNow is the instant the corpus signatures were generated for.
var fixedNow = time.Unix(1788000000, 0)

func loadCorpus() (vectorCorpus, error) {
	// runners/go -> runners -> payzum-conformance -> sdks
	root := envOr("CONFORMANCE_SDKS_ROOT", filepath.Join("..", "..", ".."))
	path := filepath.Join(root, "payzum-openapi", "vectors", "webhook-signatures.json")

	var corpus vectorCorpus
	raw, err := os.ReadFile(path) //nolint:gosec // G304: the corpus path is operator config, not request data
	if err != nil {
		return corpus, err
	}
	if err := json.Unmarshal(raw, &corpus); err != nil {
		return corpus, err
	}
	if len(corpus.Schemes["payment_ipn"].Cases) == 0 {
		return corpus, errors.New("vector corpus has no payment_ipn cases")
	}
	return corpus, nil
}

func vectors(secret string) error {
	corpus, err := loadCorpus()
	if err != nil {
		return err
	}

	verifier, err := webhooks.NewWithWindow(secret, time.Duration(corpus.ReplayWindowSeconds)*time.Second)
	if err != nil {
		return err
	}

	checkCorpus(verifier, corpus)
	checkServerSigned(verifier, corpus)

	return nil
}

type schemeSpec struct {
	name   string
	header string
	verify func([]byte, http.Header, time.Time) error
}

// checkCorpus runs every corpus case through the matching verifier. A slice,
// not a map, so the checks are emitted in the same order on every run.
func checkCorpus(verifier *webhooks.Verifier, corpus vectorCorpus) {
	specs := []schemeSpec{
		{"payment_ipn", "x-nowpayments-sig", func(body []byte, h http.Header, now time.Time) error {
			_, err := verifier.VerifyPaymentIPN(body, h, now)
			return err
		}},
		{"coinpayments_ipn", "HMAC", func(body []byte, h http.Header, _ time.Time) error {
			_, err := verifier.VerifyCoinPaymentsIPN(body, h)
			return err
		}},
		{"mass_payout", "X-Payzum-Signature", func(body []byte, h http.Header, now time.Time) error {
			_, err := verifier.VerifyMassPayout(body, h, now)
			return err
		}},
	}

	for _, spec := range specs {
		scheme := corpus.Schemes[spec.name]
		var failures []string

		for _, tc := range scheme.Cases {
			verifyErr := spec.verify([]byte(tc.Body), http.Header{spec.header: {tc.Signature}}, fixedNow)
			if (verifyErr == nil) != tc.Valid {
				failures = append(failures, tc.Name)
			}
		}

		for _, tc := range scheme.ReplayCases {
			verifyErr := spec.verify([]byte(tc.Body), http.Header{spec.header: {tc.Signature}}, time.Unix(tc.Now, 0))
			if (verifyErr == nil) != tc.Accept {
				failures = append(failures, tc.Name)
			}
		}

		ok := len(failures) == 0 && len(scheme.Cases) > 0
		record("vectors_"+spec.name, ok, strings.Join(failures, ", "))
	}
}

// checkServerSigned covers what the corpus cannot: deliveries signed live by
// the harness, header handling, and the unsigned event-id cross-check.
func checkServerSigned(verifier *webhooks.Verifier, corpus vectorCorpus) {
	valid := corpus.Schemes["payment_ipn"].Cases[0]
	var sigErr *webhooks.Error

	_, crossErr := verifier.VerifyPaymentIPN([]byte(valid.Body), http.Header{"X-Payzum-Signature": {valid.Signature}}, fixedNow)
	record("cross_scheme_header_rejected", errors.As(crossErr, &sigErr) && sigErr.Reason == webhooks.ReasonMissingHeader, fmt.Sprint(crossErr))

	now := time.Now()
	verifySigned := func(payload map[string]any) error {
		signed := controlSign(payload)
		_, err := verifier.VerifyPaymentIPN([]byte(signed.Body), httpHeaders(signed.Headers), now)
		return err
	}

	err := verifySigned(map[string]any{"scheme": "payment_ipn", "eventAt": now.Unix()})
	record("server_signed_ipn_verifies", err == nil, fmt.Sprint(err))

	err = verifySigned(map[string]any{"scheme": "payment_ipn", "eventAt": now.Unix() - 700})
	record("stale_event_rejected", errors.As(err, &sigErr) && sigErr.Reason == webhooks.ReasonStaleEvent, fmt.Sprint(err))

	err = verifySigned(map[string]any{"scheme": "payment_ipn", "eventAt": now.Unix() + 700})
	record("future_event_rejected", errors.As(err, &sigErr) && sigErr.Reason == webhooks.ReasonStaleEvent, fmt.Sprint(err))

	cgiOK := true
	for _, variant := range []string{"X-NowPayments-Sig", "x-nowpayments-sig", "HTTP_X_NOWPAYMENTS_SIG"} {
		if _, err := verifier.VerifyPaymentIPN([]byte(valid.Body), http.Header{variant: {valid.Signature}}, fixedNow); err != nil {
			cgiOK = false
		}
	}
	record("header_case_and_cgi_variants", cgiOK, "")

	// The deprecated header accessor is still part of the contract (W16), so it
	// is exercised here on purpose.
	headerID := verifier.EventID(http.Header{"X-Payzum-Event-Id": {"ipn_abc"}}) //nolint:staticcheck // SA1019: W16 covers the deprecated accessor
	record("event_id_read", headerID == "ipn_abc", "")

	err = verifySigned(map[string]any{"scheme": "payment_ipn", "eventAt": now.Unix(), "headerEventId": "ipn_forged"})
	record("unsigned_event_id_rejected", errors.As(err, &sigErr) && sigErr.Reason == webhooks.ReasonBadSignature, fmt.Sprint(err))

	record("ipn_event_types_are_five", len(webhooks.IPNEventTypes) == 5 &&
		webhooks.IsIPNEventType("wrong_token_received") &&
		!webhooks.IsIPNEventType("invoice.partial"), "")
}

func newClient(apiKey string) *payzum.Client {
	transport := payzum.NewHTTPTransport()
	transport.Client = httpc

	client, err := payzum.New(apiKey,
		payzum.WithBaseURL(baseURL),
		payzum.WithTimeout(2*time.Second),
		payzum.WithTransport(transport),
		payzum.WithSleeper(func(_ context.Context, d time.Duration) error {
			sleeps = append(sleeps, d)
			return nil
		}),
	)
	if err != nil {
		abort(err)
	}

	return client
}

// ---------------------------------------------------------------- control plane

type recordedRequest struct {
	Method  string            `json:"method"`
	Path    string            `json:"path"`
	Headers map[string]string `json:"headers"`
	Body    string            `json:"body"`
}

type signedIpn struct {
	Body    string            `json:"body"`
	Headers map[string]string `json:"headers"`
}

// errControl aborts the run. A check computed from a control call that silently
// failed would report a misleading pass or fail, so the runner stops instead.
type errControl struct{ err error }

func (e errControl) Error() string { return "control plane: " + e.err.Error() }

func abort(err error) {
	panic(errControl{err: err})
}

func control(method, path string, payload any) []byte {
	var body []byte
	if payload != nil {
		encoded, err := json.Marshal(payload)
		if err != nil {
			abort(err)
		}
		body = encoded
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(ctx, method, baseURL+path, bytes.NewReader(body))
	if err != nil {
		abort(err)
	}
	req.Header.Set("Content-Type", "application/json")
	if token := os.Getenv("CONFORMANCE_CONTROL_TOKEN"); token != "" {
		req.Header.Set("x-conformance-token", token)
	}

	resp, err := httpc.Do(req)
	if err != nil {
		abort(err)
	}
	defer resp.Body.Close()

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		abort(err)
	}
	if resp.StatusCode != http.StatusOK {
		abort(fmt.Errorf("%s %s: HTTP %d: %s", method, path, resp.StatusCode, raw))
	}

	return raw
}

func controlJSON(method, path string, payload, out any) {
	if err := json.Unmarshal(control(method, path, payload), out); err != nil {
		abort(fmt.Errorf("%s %s: %w", method, path, err))
	}
}

func reset() {
	control(http.MethodPost, "/__reset", map[string]any{})
}

func scenario(name string) {
	control(http.MethodPost, "/__scenario", map[string]any{"names": []string{name}})
}

func calls() map[string]int {
	var out map[string]int
	controlJSON(http.MethodGet, "/__calls", nil, &out)
	return out
}

func controlRequests() []recordedRequest {
	var out []recordedRequest
	controlJSON(http.MethodGet, "/__requests", nil, &out)
	return out
}

// lastRequest is the most recent recorded request, or a zero value when the SDK
// made none — which the checks then report as a failure instead of panicking.
func lastRequest() recordedRequest {
	requests := controlRequests()
	if len(requests) == 0 {
		return recordedRequest{Headers: map[string]string{}}
	}
	return requests[len(requests)-1]
}

func firstRequest() recordedRequest {
	requests := controlRequests()
	if len(requests) == 0 {
		return recordedRequest{Headers: map[string]string{}}
	}
	return requests[0]
}

func controlSign(payload map[string]any) signedIpn {
	var out signedIpn
	controlJSON(http.MethodPost, "/__sign-ipn", payload, &out)
	return out
}

func httpHeaders(in map[string]string) http.Header {
	out := http.Header{}
	for key, value := range in {
		out.Set(key, value)
	}
	return out
}

func clientWithCA(caPath string) (*http.Client, error) {
	pem, err := os.ReadFile(caPath) //nolint:gosec // G304: the CA path is operator config, not request data
	if err != nil {
		return nil, err
	}

	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(pem) {
		return nil, fmt.Errorf("no certificate found in %s", caPath)
	}

	return &http.Client{
		Timeout: 30 * time.Second,
		Transport: &http.Transport{TLSClientConfig: &tls.Config{
			RootCAs:    pool,
			MinVersion: tls.VersionTLS12,
		}},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}, nil
}

func envOr(key, fallback string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return fallback
}
