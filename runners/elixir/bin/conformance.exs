# Conformance runner for the Elixir SDK.
#
# Emits the same check names as the PHP reference runner, so compare.mjs can
# prove that every language implements the same contract.
#
#   mix run bin/conformance.exs

defmodule PayzumConformance do
  @moduledoc false

  alias Payzum.{Client, Errors, HttpcTransport, JSON, Request, Status, Webhooks}

  @api_key String.duplicate("k", 64)
  @base System.get_env("CONFORMANCE_URL") || "https://localhost:8443"
  @ca_file System.get_env("CONFORMANCE_CA") || "../../certs/ca.crt"

  def main do
    secret =
      System.get_env("CONFORMANCE_WEBHOOK_SECRET") || "payzum_test_webhook_secret_do_not_use_in_production"

    checks =
      try do
        run(secret)
      rescue
        error ->
          IO.puts(:stderr, "runner aborted: #{Exception.message(error)}\n#{Exception.format_stacktrace(__STACKTRACE__)}")
          [{"runner_aborted", false, Exception.message(error)}]
      end

    failed = Enum.count(checks, fn {_name, ok, _detail} -> not ok end)

    for {name, false, detail} <- checks do
      IO.puts(:stderr, "  FAIL #{name} #{detail}")
    end

    report =
      ~s({\n  "sdk": "elixir",\n  "base": #{quote_string(@base)},\n  "total": #{length(checks)},\n) <>
        ~s(  "failed": #{failed},\n  "checks": [\n) <>
        Enum.map_join(checks, ",\n", fn {name, ok, detail} ->
          ~s(    {"name": #{quote_string(name)}, "ok": #{ok}, "detail": #{quote_string(detail || "")}})
        end) <> "\n  ]\n}\n"

    if path = System.get_env("CONFORMANCE_REPORT"), do: File.write!(path, report)

    IO.puts(report)
    IO.puts(:stderr, "[elixir] #{length(checks)} checks, #{failed} failed")

    if failed > 0, do: System.halt(1)
  end

  # Each check is {name, ok, detail}; the list is accumulated in order.
  defp run(secret) do
    []
    |> create_flow()
    |> decimals()
    |> retries()
    |> create_idempotency()
    |> error_shapes()
    |> public_surface()
    |> statuses()
    |> vectors(secret)
    |> local_guards()
  end

  # --- cases --------------------------------------------------------------

  defp create_flow(_checks) do
    reset()
    scenario("create_ok_draft")
    client = client()

    checks =
      case Payzum.Payments.create(client, %{
             price_amount: "49.99",
             price_currency: "usd",
             pay_currency: "all",
             order_id: "conf-draft-1"
           }) do
        {:ok, invoice} ->
          [
            ok(
              "create_draft_payment_id",
              invoice["payment_id"] == "pzi_conf_draft_0001",
              invoice["payment_id"]
            ),
            ok(
              "create_draft_pay_currency_null",
              Map.has_key?(invoice, "pay_currency") and is_nil(invoice["pay_currency"]),
              inspect(invoice["pay_currency"])
            ),
            ok(
              "create_draft_invoice_url",
              is_binary(invoice["invoice_url"]) and String.starts_with?(invoice["invoice_url"], "https://"),
              invoice["invoice_url"]
            )
          ]

        {:error, error} ->
          [
            ok("create_draft_payment_id", false, Exception.message(error)),
            ok("create_draft_pay_currency_null", false, Exception.message(error)),
            ok("create_draft_invoice_url", false, Exception.message(error))
          ]
      end

    last = requests() |> List.last()
    body = last["body"] || ""
    headers = last["headers"] || %{}

    checks ++
      [
        ok(
          "outbound_price_amount_is_json_number",
          String.contains?(body, ~s("price_amount":49.99)),
          body
        ),
        ok("outbound_amount_keeps_digits", not String.contains?(body, ~s("price_amount":")), body),
        ok(
          "outbound_order_id_stays_a_string",
          String.contains?(body, ~s("order_id":"conf-draft-1")),
          body
        ),
        ok("api_key_header_present", header(headers, "x-api-key") == @api_key, ""),
        ok(
          "user_agent_names_the_sdk",
          String.starts_with?(header(headers, "user-agent"), "payzum-elixir/"),
          ""
        )
      ]
  end

  defp decimals(checks) do
    reset()
    scenario("decimals_18")

    case Payzum.Payments.create(client(), %{
           price_amount: "0.123456789012345678",
           price_currency: "usd",
           pay_currency: "all"
         }) do
      {:ok, invoice} ->
        checks ++
          [
            ok(
              "decimals_inbound_preserved",
              invoice["price_amount"] == "0.123456789012345678",
              invoice["price_amount"]
            ),
            ok(
              "bigint_inbound_preserved",
              invoice["actually_paid"] == "12345678901234567890",
              invoice["actually_paid"]
            )
          ]

      {:error, error} ->
        checks ++
          [
            ok("decimals_inbound_preserved", false, Exception.message(error)),
            ok("bigint_inbound_preserved", false, Exception.message(error))
          ]
    end
  end

  defp retries(checks) do
    # rate limit, and the Retry-After it carries
    reset()
    scenario("rate_limit_then_ok")
    clear_sleeps()
    _ = Payzum.Payments.list(client())

    checks =
      checks ++
        [
          ok("retry_rate_limit_then_ok", calls()["rate_limit_then_ok"] == 2, inspect(calls())),
          ok("retry_honours_retry_after", match?([first | _] when first >= 1_000, sleeps()), inspect(sleeps()))
        ]

    # QUOTA_EXCEEDED is a 429 and must NOT be retried
    reset()
    scenario("quota_exceeded")
    error =
      case Payzum.Payments.list(client()) do
        {:error, %Errors.Api{} = api_error} -> api_error
        _ -> nil
      end

    checks =
      checks ++
        [
          ok(
            "quota_exceeded_not_retried",
            calls()["quota_exceeded"] == 1 and not is_nil(error) and not Errors.Api.retryable?(error),
            inspect(calls())
          )
        ]

    checks
    |> retry_case("internal_then_ok", "internal_error_retried")
    |> retry_case("rate_provider_down_then_ok", "rate_provider_down_retried")
  end

  defp retry_case(checks, scenario_name, check_name) do
    reset()
    scenario(scenario_name)
    _ = Payzum.Payments.list(client())

    checks ++ [ok(check_name, calls()[scenario_name] == 2, inspect(calls()))]
  end

  defp create_idempotency(checks) do
    reset()
    scenario("create_500_no_key")
    clear_sleeps()

    _ =
      Payzum.Payments.create(client(), %{
        price_amount: "1.00",
        price_currency: "usd",
        pay_currency: "all"
      })

    checks =
      checks ++
        [
          ok("create_without_key_not_retried", calls()["create_500_no_key"] == 1, inspect(calls())),
          ok("create_without_key_sleeps_not_at_all", sleeps() == [], inspect(sleeps()))
        ]

    reset()
    scenario("create_500_with_key")
    clear_sleeps()

    _ =
      Payzum.Payments.create(client(), %{
        price_amount: "1.00",
        price_currency: "usd",
        pay_currency: "all",
        idempotency_key: "conf-order-1"
      })

    first_request = requests() |> hd()

    checks ++
      [
        ok("create_with_key_retried", calls()["create_500_with_key"] == 2, inspect(calls())),
        ok(
          "create_with_key_waits_consistency_window",
          match?([first | _] when first >= 60_000, sleeps()),
          inspect(sleeps())
        ),
        ok(
          "idempotency_key_header_sent",
          header(first_request["headers"], "idempotency-key") == "conf-order-1",
          ""
        )
      ]
  end

  defp error_shapes(checks) do
    checks
    |> error_case("unknown_code", "unknown_code_surfaced", fn error ->
      error.code == "SOMETHING_NEW" and not Errors.Api.known_code?(error)
    end)
    |> error_case("payment_not_found", "payment_not_found_maps", fn error ->
      error.code == "PAYMENT_NOT_FOUND"
    end)
    |> error_case("legacy_buyer_error", "legacy_buyer_error_slug", fn error ->
      error.legacy_slug == "invalid_invoice_id"
    end)
    |> error_case("html_502", "html_502_is_error", fn error -> error.status_code == 502 end)
    |> timeout_case()
  end

  defp error_case(checks, scenario_name, check_name, assertion) do
    reset()
    scenario(scenario_name)

    error =
      case Payzum.Payments.get(client(), "conf-notfound") do
        {:error, %Errors.Api{} = api_error} -> api_error
        other -> other
      end

    ok = match?(%Errors.Api{}, error) and assertion.(error)
    checks ++ [ok(check_name, ok, inspect(error))]
  end

  defp timeout_case(checks) do
    reset()
    scenario("slow_body")
    result = Payzum.Payments.get(client(), "conf-x")

    checks ++ [ok("timeout_is_transport_error", match?({:error, %Errors.Transport{}}, result), inspect(result))]
  end

  defp public_surface(checks) do
    reset()
    client = client()

    checks =
      case Client.health(client) do
        {:ok, health} ->
          first = requests() |> hd()

          checks ++
            [
              ok(
                "health_is_unauthenticated",
                health["status"] == "ok" and header(first["headers"], "x-api-key") == "",
                ""
              )
            ]

        {:error, error} ->
          checks ++ [ok("health_is_unauthenticated", false, Exception.message(error))]
      end

    checks =
      case Payzum.Currencies.list(client) do
        {:ok, [first | _]} ->
          checks ++
            [
              ok(
                "currencies_reads_detailed",
                first.code == "usdcmatic" and first.network == "matic",
                inspect(first)
              )
            ]

        other ->
          checks ++ [ok("currencies_reads_detailed", false, inspect(other))]
      end

    checks =
      case Payzum.Payments.list(client) do
        {:ok, page} ->
          checks ++ [ok("list_returns_pagination", page["limit"] == "10", inspect(page["limit"]))]

        other ->
          checks ++ [ok("list_returns_pagination", false, inspect(other))]
      end

    case Payzum.Invoices.status(client, "pzi_aaaaaaaaaaaaaaaaaaaaaaaa") do
      {:ok, invoice} ->
        checks ++
          [
            ok(
              "buyer_surface_status",
              invoice["canonical_status"] == "finished" and invoice["payAmount"] == "49.99",
              inspect(invoice["payAmount"])
            )
          ]

      other ->
        checks ++ [ok("buyer_surface_status", false, inspect(other))]
    end
  end

  defp statuses(checks) do
    checks ++
      [
        ok("status_merchant_finished", Status.from_merchant("finished") == {:ok, "finished"}, ""),
        ok("status_buyer_overpaid_is_finished", Status.from_buyer("overpaid") == {:ok, "finished"}, ""),
        ok("status_buyer_cancelled_is_failed", Status.from_buyer("cancelled") == {:ok, "failed"}, ""),
        ok(
          "status_only_finished_is_paid",
          Status.paid?("finished") and not Status.paid?("partially_paid"),
          ""
        ),
        ok(
          "status_finished_is_terminal",
          Status.terminal?("finished") and not Status.terminal?("waiting"),
          ""
        ),
        ok("status_unknown_throws", match?({:error, _}, Status.from_merchant("unconfirmed")), "")
      ]
  end

  defp vectors(checks, _secret) do
    root = System.get_env("CONFORMANCE_SDKS_ROOT") || "../../.."

    corpus =
      Path.join([root, "payzum-openapi", "vectors", "webhook-signatures.json"])
      |> File.read!()
      |> JSON.decode!()

    {:ok, verifier} = Webhooks.new(corpus["secret"], replay_window: corpus["replay_window_seconds"])
    fixed_now = 1_788_000_000

    checks =
      Enum.reduce(
        [
          {"payment_ipn", Webhooks.payment_ipn_header(), :payment},
          {"mass_payout", Webhooks.mass_payout_header(), :payout},
          {"coinpayments_ipn", Webhooks.coinpayments_header(), :coinpayments}
        ],
        checks,
        fn {scheme, header_name, kind}, acc ->
          data = corpus["schemes"][scheme]

          cases_ok =
            Enum.all?(data["cases"], fn test_case ->
              accepts?(verifier, kind, test_case["body"], %{header_name => test_case["signature"]}, fixed_now) ==
                test_case["valid"]
            end)

          replay_ok =
            Enum.all?(data["replay_cases"], fn test_case ->
              accepts?(
                verifier,
                kind,
                test_case["body"],
                %{header_name => test_case["signature"]},
                String.to_integer(test_case["now"])
              ) == test_case["accept"]
            end)

          acc ++ [ok("vectors_#{scheme}", cases_ok and replay_ok, "")]
        end
      )

    valid = hd(corpus["schemes"]["payment_ipn"]["cases"])

    cross_rejected =
      match?(
        {:error, %Errors.Signature{reason: "missing_header"}},
        Webhooks.verify_payment_ipn(
          verifier,
          valid["body"],
          %{Webhooks.mass_payout_header() => valid["signature"]},
          now: fixed_now
        )
      )

    checks = checks ++ [ok("cross_scheme_header_rejected", cross_rejected, "")]

    signed = sign_ipn(%{"scheme" => "payment_ipn", "eventAt" => System.system_time(:second)})

    checks =
      checks ++
        [
          ok(
            "server_signed_ipn_verifies",
            accepts?(verifier, :payment, signed["body"], string_headers(signed["headers"]), nil),
            ""
          )
        ]

    checks =
      Enum.reduce([{"stale_event_rejected", -700}, {"future_event_rejected", 700}], checks, fn {name, offset}, acc ->
        payload =
          sign_ipn(%{"scheme" => "payment_ipn", "eventAt" => System.system_time(:second) + offset})

        rejected =
          match?(
            {:error, %Errors.Signature{reason: "stale_event"}},
            Webhooks.verify_payment_ipn(verifier, payload["body"], string_headers(payload["headers"]))
          )

        acc ++ [ok(name, rejected, "")]
      end)

    cgi_ok =
      Enum.all?(["X-NowPayments-Sig", "x-nowpayments-sig", "HTTP_X_NOWPAYMENTS_SIG"], fn spelling ->
        accepts?(verifier, :payment, valid["body"], %{spelling => valid["signature"]}, fixed_now)
      end)

    checks =
      checks ++
        [
          ok("header_case_and_cgi_variants", cgi_ok, ""),
          ok("event_id_read", Webhooks.event_id(%{"X-Payzum-Event-Id" => "ipn_abc"}) == "ipn_abc", "")
        ]

    forged =
      sign_ipn(%{
        "scheme" => "payment_ipn",
        "eventAt" => System.system_time(:second),
        "headerEventId" => "ipn_forged"
      })

    forged_rejected =
      match?(
        {:error, %Errors.Signature{reason: "bad_signature"}},
        Webhooks.verify_payment_ipn(verifier, forged["body"], string_headers(forged["headers"]))
      )

    checks ++
      [
        ok("unsigned_event_id_rejected", forged_rejected, ""),
        ok(
          "ipn_event_types_are_five",
          length(Webhooks.ipn_event_types()) == 5 and
            Webhooks.ipn_event_type?("wrong_token_received") and
            not Webhooks.ipn_event_type?("invoice.partial"),
          ""
        )
      ]
  end

  defp local_guards(checks) do
    client = client()

    guards =
      match?({:error, _}, Payzum.Config.new("too-short")) and
        match?({:error, _}, Payzum.Config.new(@api_key, base_url: "http://merchant.payzum.com")) and
        match?(
          {:error, %Errors.Validation{}},
          Payzum.Payments.create(client, %{
            price_amount: "49.99",
            price_currency: "usd",
            pay_currency: "all",
            pricing_mode: "direct"
          })
        ) and
        match?({:error, %Errors.Validation{}}, Payzum.Payments.list(client, sort_by: "nonsense")) and
        match?({:error, %Errors.Validation{}}, Payzum.Invoices.status(client, "not-an-id")) and
        match?(
          {:error, %Errors.Validation{}},
          Payzum.Payments.create(client, %{
            price_amount: "not-a-number",
            price_currency: "usd",
            pay_currency: "all"
          })
        )

    checks ++
      [
        ok("short_api_key_rejected", match?({:error, _}, Payzum.Config.new("too-short")), ""),
        ok(
          "plain_http_rejected",
          match?({:error, _}, Payzum.Config.new(@api_key, base_url: "http://merchant.payzum.com")),
          ""
        ),
        ok("resource_guards_reject_bad_input", guards, "")
      ]
  end

  # --- plumbing -----------------------------------------------------------

  defp client do
    {:ok, client} =
      Client.new(@api_key,
        base_url: @base,
        timeout: 2_000,
        transport: fn request -> HttpcTransport.send_request(request, @ca_file) end,
        sleeper: fn ms -> Process.put(:sleeps, [ms | Process.get(:sleeps, [])]) end
      )

    client
  end

  defp clear_sleeps, do: Process.put(:sleeps, [])
  defp sleeps, do: Enum.reverse(Process.get(:sleeps, []))

  defp reset, do: control("POST", "/__reset", %{})
  defp scenario(name), do: control("POST", "/__scenario", %{"names" => [name]})
  defp sign_ipn(payload), do: control("POST", "/__sign-ipn", payload)

  defp calls do
    case control("GET", "/__calls") do
      map when is_map(map) ->
        Map.new(map, fn {key, value} ->
          {key, if(is_binary(value), do: String.to_integer(value), else: value)}
        end)

      _ ->
        %{}
    end
  end

  defp requests do
    case control("GET", "/__requests") do
      %{"rows" => rows} -> rows
      _ -> []
    end
  end

  defp control(method, path, payload \\ nil) do
    headers =
      case System.get_env("CONFORMANCE_CONTROL_TOKEN") do
        nil -> %{}
        "" -> %{}
        token -> %{"x-conformance-token" => token}
      end

    headers = if payload, do: Map.put(headers, "content-type", "application/json"), else: headers

    request = %Request{
      method: method,
      url: @base <> path,
      headers: headers,
      body: payload && encode_control(payload),
      timeout: 30_000
    }

    {:ok, response} = send_control(request)
    trimmed = String.trim_leading(response.body)

    cond do
      trimmed == "" -> %{}
      String.starts_with?(trimmed, "[") ->
        wrapped = "{\"rows\":" <> trimmed <> "}"
        %{"rows" => JSON.decode!(wrapped)["rows"]}
      true -> JSON.decode!(response.body)
    end
  end

  # :httpc wants a bare {url, headers} when there is no body, and some servers
  # reject a GET carrying a content type.
  defp send_control(%Request{} = request) do
    headers = Enum.map(request.headers, fn {name, value} -> {to_string(name), to_string(value)} end)

    if request.body do
      HttpcTransport.send_request(request, @ca_file)
    else
      :inets.start()
      :ssl.start()

      http_opts = [timeout: 30_000, autoredirect: false, ssl: ssl_opts()]

      case :httpc.request(
             String.to_atom(String.downcase(request.method)),
             {String.to_charlist(request.url), headers},
             http_opts,
             body_format: :binary
           ) do
        {:ok, {{_version, status, _reason}, response_headers, body}} ->
          {:ok,
           %Payzum.Response{
             status: status,
             body: body,
             headers: Map.new(response_headers, fn {k, v} -> {k |> to_string() |> String.downcase(), to_string(v)} end)
           }}

        {:error, reason} ->
          {:error, Payzum.Errors.Transport.new("payzum: #{request.url}: #{inspect(reason)}")}
      end
    end
  end

  defp ssl_opts do
    [verify: :verify_peer, cacertfile: String.to_charlist(@ca_file), depth: 3] ++
      [customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]]
  end

  # The control plane takes nested values, which the SDK encoder refuses by
  # design because a create body is flat, so control bodies are written here.
  defp encode_control(payload) do
    "{" <>
      Enum.map_join(payload, ",", fn {key, value} ->
        encoded =
          cond do
            is_list(value) -> "[" <> Enum.map_join(value, ",", &quote_string(&1)) <> "]"
            is_integer(value) -> Integer.to_string(value)
            true -> quote_string(to_string(value))
          end

        quote_string(key) <> ":" <> encoded
      end) <> "}"
  end

  defp accepts?(verifier, :payment, body, headers, now),
    do: match?({:ok, _}, Webhooks.verify_payment_ipn(verifier, body, headers, now: now))

  defp accepts?(verifier, :payout, body, headers, now),
    do: match?({:ok, _}, Webhooks.verify_mass_payout(verifier, body, headers, now: now))

  defp accepts?(verifier, :coinpayments, body, headers, _now),
    do: match?({:ok, _}, Webhooks.verify_coinpayments_ipn(verifier, body, headers))

  defp string_headers(headers) when is_map(headers),
    do: Map.new(headers, fn {key, value} -> {to_string(key), to_string(value)} end)

  defp header(headers, name) when is_map(headers) do
    Enum.find_value(headers, "", fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: to_string(value), else: nil
    end)
  end

  defp header(_headers, _name), do: ""

  defp ok(name, valid, detail), do: {name, valid == true, detail || ""}

  defp quote_string(value) do
    escaped =
      value
      |> to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")

    ~s(") <> escaped <> ~s(")
  end
end

PayzumConformance.main()
