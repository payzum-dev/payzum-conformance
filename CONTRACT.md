# Payzum SDK contract

Every official Payzum SDK implements this file. It is the checklist the
`verifier` audit walks row by row; a row that is not implemented is a bug, not
a difference in taste.

The reference implementation is `sdks/payzum-php` (the Python and Rust suites
are documented as ports of it). The conformance check column names the assertion
the runner emits, so `compare.mjs` can prove every language covers every row.

## 1. Construction and configuration

| ID | Invariant | Why | Check |
|---|---|---|---|
| C1 | Production base URL is `https://merchant.payzum.com`; staging is `https://staging.payzum.com` | `api.payzum.com` does not serve the API | — |
| C2 | `sandbox()` / `newSandbox()` points at staging | Staging has isolated data **and separate keys** | — |
| C3 | API key shorter than 32 characters is rejected; 32 is accepted | The server checks `length >= 32` and nothing else | `short_api_key_rejected` |
| C4 | A non-`https://` base URL is rejected | The key travels in a header | `plain_http_rejected` |
| C5 | Timeout defaults to 30 s and never below 1 s | Every external call needs a timeout | — |
| C6 | Max retries defaults to 3 (attempts *after* the first), an explicit 0 disables retries, and negative values are rejected | A negative budget is a caller bug, not "no retries" | — |
| C7 | Transport and sleeper are injectable | Tests must not sleep or open sockets | — |

## 2. Headers

| ID | Invariant | Why | Check |
|---|---|---|---|
| H1 | `x-api-key` is sent only on authenticated calls | Public endpoints must not leak the key | `api_key_header_present`, `health_is_unauthenticated` |
| H2 | `Accept: application/json` always; `Content-Type: application/json` only when there is a body | Proxies reject empty bodies with a content type | — |
| H3 | `User-Agent: payzum-<lang>/<version>` | Support can identify the caller | `user_agent_names_the_sdk` |
| H4 | Redirects are never followed | A redirect would replay the API key at another host | — |
| H5 | Idempotency-Key is sent when supplied, and must be 1–255 chars | The API's dedup window is best-effort | `idempotency_key_header_sent` |

## 3. Money

| ID | Invariant | Why | Check |
|---|---|---|---|
| M1 | Every decoded JSON number arrives as an exact decimal string (or `BigDecimal`/`BigInteger`), never a float | `0.123456789012345678` becomes `...568` silently | `decimals_inbound_preserved` |
| M2 | Integers beyond 2^53 survive decoding | `12345678901234567890` is a real `actually_paid` | `bigint_inbound_preserved` |
| M3 | Digits inside strings are never touched, including escaped quotes | A naive regex corrupts `order_id` | — |
| M4 | `price_amount` is emitted as a JSON **number** with every supplied digit | The API types it as a number; casting to float rounds it | `outbound_price_amount_is_json_number` |
| M5 | Only the named field is unquoted — a lookalike value elsewhere stays a string | `{"order_id":"ORDER-49.99"}` must keep its quotes | `outbound_order_id_stays_a_string` |
| M6 | Outbound amounts are accepted as strings and never parsed as float | Rounding on the way out is the same bug as on the way in | `outbound_amount_keeps_digits` |

## 4. Errors

| ID | Invariant | Why | Check |
|---|---|---|---|
| E1 | Exactly 16 known error codes | The API may add more; unknown ones are surfaced | `unknown_code_surfaced` |
| E2 | Exactly three are retryable: `RATE_LIMIT_EXCEEDED`, `INTERNAL_ERROR`, `RATE_PROVIDER_DOWN` | Everything else is deterministic | `internal_error_retried`, `rate_provider_down_retried` |
| E3 | `QUOTA_EXCEEDED` arrives as 429 and is **not** retryable | Too many open invoices; retrying makes it worse | `quota_exceeded_not_retried` |
| E4 | Branch on `code`, never on `message`; the raw code is always exposed | Messages change between releases | `unknown_code_surfaced` |
| E5 | The canonical envelope is `{statusCode, code, message}`; the buyer surface adds `error` | `invalid_invoice_id` / `rate_limited` / `not_found` | `legacy_buyer_error_slug` |
| E6 | Non-JSON error bodies (proxy HTML) produce a typed error, not a crash | Gateways sit behind proxies | `html_502_is_error` |
| E7 | A transport failure is a distinct type from an API error | The server's state is unknown, which changes retry safety | `timeout_is_transport_error` |

## 5. Retry policy

| ID | Invariant | Why | Check |
|---|---|---|---|
| R1 | Retryable API errors are retried up to `maxRetries` | Transient by definition | `retry_rate_limit_then_ok` |
| R2 | `Retry-After` wins over exponential backoff | The server knows better | `retry_honours_retry_after` |
| R3 | Backoff is `max(retryAfter ?? 2^attempt, floor)` plus jitter | A fleet must not resynchronise | `retry_honours_retry_after` |
| R4 | A create **without** an Idempotency-Key is never retried | A blind retry mints a second real invoice | `create_without_key_not_retried` |
| R5 | A create **with** a key may retry, but only after the ~60 s consistency window | Inside the window the dedup may not have converged | `create_with_key_waits_consistency_window` |
| R6 | A transport failure on a create is not retried unless a key was supplied | The invoice may exist | `create_without_key_not_retried` |
| R7 | The consistency window is exposed as a constant/accessor | Integrations assert it | `create_with_key_waits_consistency_window` |

## 6. Payments resource

| ID | Invariant | Why | Check |
|---|---|---|---|
| P1 | `create` posts `price_amount`, `price_currency`, `pay_currency`, `pricing_mode` | The required set | `create_draft_payment_id` |
| P2 | `pay_currency: "all"` makes the 201 a draft: `pay_address`/`pay_amount`/`pay_currency` are null, `payment_id` is final | The buyer picks the coin | `create_draft_pay_currency_null` |
| P3 | `pricing_mode: "direct"` with `pay_currency: "all"` is rejected locally | The API answers 400 | `resource_guards_reject_bad_input` |
| P4 | A non-positive or unreadable `price_amount` is rejected locally | Saves a round trip | `resource_guards_reject_bad_input` |
| P5 | `get` accepts `payment_id` **or** `order_id`, percent-encoded | No mapping table needed | `payment_not_found_maps` |
| P6 | `list` takes `limit` 1–100, `page` ≥ 0, `sortBy` ∈ {created_at, updated_at}, `orderBy` ∈ {asc, desc} and rejects the rest | The server silently falls back, turning a typo into wrong ordering | `resource_guards_reject_bad_input` |
| P7 | `list` returns `data, limit, page, pagesCount, total` | Pagination is page-based, not offset | `list_returns_pagination` |

## 7. Currencies, rates, invoices

| ID | Invariant | Why | Check |
|---|---|---|---|
| S1 | `currencies.list` reads `currencies_detailed` only and caches per client | The flat array loses the chain (`eth` × 4) | `currencies_reads_detailed` |
| S2 | `rates.estimate` and `rates.minAmount` are unauthenticated | Public on the API | — |
| S3 | `invoices.status` validates `^pzi_[a-z0-9]{24,32}$` and is unauthenticated | Buyer surface | `buyer_surface_status` |
| S4 | `health()` hits `/v1/status`, not `/health`, and sends no API key | `/health` is for platform probes only | `health_is_unauthenticated` |

## 8. Statuses

| ID | Invariant | Why | Check |
|---|---|---|---|
| T1 | Canonical set is `waiting, partially_paid, finished, expired, failed` | Five, not nine | — |
| T2 | `fromMerchant` throws on an unknown value, including `unconfirmed` | Guessing credits an order that did not settle | `status_unknown_throws` |
| T3 | `fromBuyer` maps `pending→waiting`, `partial→partially_paid`, `paid`/`overpaid→finished`, `expired→expired`, `cancelled→failed` | Two vocabularies with no name in common | `status_buyer_overpaid_is_finished`, `status_buyer_cancelled_is_failed` |
| T4 | `isTerminal` is true only for finished/expired/failed | Drives reconciliation | `status_finished_is_terminal` |
| T5 | `isPaid` is true only for finished | The only state safe to fulfil | `status_only_finished_is_paid` |
| T6 | `overpaid` is not a canonical status | The merchant surface cannot see it | — |

## 9. Webhooks

| ID | Invariant | Why | Check |
|---|---|---|---|
| W1 | Payment IPN: HMAC-SHA-512, header `x-nowpayments-sig`, key-sorted JSON | The real delivery shape | `vectors_payment_ipn` |
| W2 | CoinPayments IPN: HMAC-SHA-512, header `HMAC`, form-urlencoded | Legacy path | `vectors_coinpayments_ipn` |
| W3 | Mass payout: HMAC-SHA-256, header `X-Payzum-Signature`, body as sent (not sorted) | A different webhook family | `vectors_mass_payout` |
| W4 | All three pass the shared corpus in `payzum-openapi/vectors/webhook-signatures.json`, plus a replay-case block | The corpus is the cross-language oracle | `vectors_*`, `server_signed_ipn_verifies` |
| W5 | The mass-payout header is rejected by the payment verifier with `missing_header` | This bug hit 20 of 21 plugins | `cross_scheme_header_rejected` |
| W6 | Signature is computed over the **raw bytes**, before parsing | Re-serialising reorders keys | `server_signed_ipn_verifies` |
| W7 | Comparison is constant-time and length-checked first | Timing oracle | — |
| W8 | Hex is compared case-insensitively | Senders differ | `vectors_payment_ipn` (`valid_uppercase_hex`) |
| W9 | Header lookup is case-insensitive and accepts the CGI form (`HTTP_X_NOWPAYMENTS_SIG`) | Frameworks normalise differently | `header_case_and_cgi_variants` |
| W10 | Multi-value headers take the first value | Some frameworks pass arrays | — |
| W11 | Replay window is 600 s and bidirectional | A future timestamp is skew or forgery | `stale_event_rejected`, `future_event_rejected` |
| W12 | An unparseable or missing timestamp is `malformed_payload`, not a pass | Fail closed | `stale_event_rejected` |
| W13 | Verification throws; it never returns a bool | A bool can be ignored | `stale_event_rejected` |
| W14 | The four failure reasons are stable strings: `missing_header`, `bad_signature`, `stale_event`, `malformed_payload` | Callers map them to HTTP codes | `stale_event_rejected` |
| W15 | An empty secret is rejected at construction | It would verify nothing | — |
| W16 | `eventId()` reads `x-payzum-event-id` case-insensitively | Deduplication key | `event_id_read` |
| W17 | Exactly five event types, including `wrong_token_received` and `suspicious_token_received`, and no `invoice.partial` | Handling only paid/expired silently drops two security events | `ipn_event_types_are_five` |
| W18 | Deduplicate on the event id **inside the signed body** (`event_id` / `eventId` / `ipn_id`); on the payment IPN and mass payout, a header that disagrees with it is rejected | `x-payzum-event-id` is not covered by the HMAC, so a captured body could be replayed with a fresh id | `unsigned_event_id_rejected` |

## 10. Documentation and packaging

| ID | Invariant | Why | Check |
|---|---|---|---|
| D1 | README has the six standard sections (Charge, Get notified, Statuses, Errors, Amounts are exact, Testing) | Consistency across the family | audit |
| D2 | `llms.txt` mirrors the php/node skeleton | Agents read it before the README | audit |
| D3 | MIT LICENSE and a Keep-a-Changelog `CHANGELOG.md` | Registry hygiene | audit |
| D4 | `SECURITY.md` with a private reporting channel | Scorecard `Security-Policy` | audit |
| D5 | Package works on the minimum supported runtime and is tested on the current one | The README claims it | audit |
| D6 | Published from a signed tag with published provenance | Scorecard `Signed-Releases` | audit |
