#!/usr/bin/env bash
# Run every conformance runner that is installed locally and compare them.
set -euo pipefail
cd "$(dirname "$0")"

export CONFORMANCE_CA="$PWD/certs/ca.crt"
export CURL_CA_BUNDLE="$PWD/certs/ca.crt"
export NODE_EXTRA_CA_CERTS="$PWD/certs/ca.crt"
export SSL_CERT_FILE="$PWD/certs/ca.crt"
export CONFORMANCE_URL="${CONFORMANCE_URL:-https://localhost:8443}"
CONFORMANCE_SDKS_ROOT="${CONFORMANCE_SDKS_ROOT:-$(cd .. && pwd)}"
export CONFORMANCE_SDKS_ROOT

# Regenerates only when a file (typically the gitignored server.key) is missing.
./certs/gen.sh

mkdir -p reports
: > reports/index.txt

WORKDIR="$(mktemp -d)"
node server/server.mjs > reports/server.log 2>&1 &
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null || true; rm -rf "$WORKDIR"' EXIT

ready=0
for _ in $(seq 1 50); do
  if curl -sS --cacert "$CONFORMANCE_CA" "$CONFORMANCE_URL/v1/status" >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.2
done
if [ "$ready" -ne 1 ]; then
  echo "conformance server did not come up; see reports/server.log" >&2
  exit 1
fi

# A failing runner still writes a report: compare.mjs decides the verdict, so a
# runner's own exit status is deliberately not fatal here.
run() {
  local name="$1"; shift
  if command -v "$1" >/dev/null 2>&1; then
    echo "== $name"
    "$@" > "reports/$name.json" 2> "reports/$name.err" || true
    echo "$name.json" >> reports/index.txt
  else
    echo "== $name: skipped ($1 not installed)"
  fi
}

run php php -d "curl.cainfo=$CONFORMANCE_CA" runners/php/run.php

if command -v go >/dev/null 2>&1; then
  ( cd runners/go && go build -o "$WORKDIR/payzum-conformance-go" . )
  run go "$WORKDIR/payzum-conformance-go"
else
  echo "== go: skipped (go not installed)"
fi

if [ ! -d ../payzum-ruby ]; then
  echo "== ruby: skipped (sdks/payzum-ruby is not checked out)"
elif command -v ruby >/dev/null 2>&1; then
  echo "== ruby"
  CONFORMANCE_SDKS_ROOT="$(cd .. && pwd)" ruby runners/ruby/run.rb > reports/ruby.json 2> reports/ruby.err || true
  echo ruby.json >> reports/index.txt
elif command -v docker >/dev/null 2>&1; then
  echo "== ruby (docker)"
  # The harness binds loopback, so the runner shares the host network.
  docker run --rm --network host -v "$(cd .. && pwd)":/sdks -w /sdks/payzum-conformance \
    -e CONFORMANCE_URL="${CONFORMANCE_URL}" \
    -e CONFORMANCE_CA=/sdks/payzum-conformance/certs/ca.crt \
    -e CONFORMANCE_SDKS_ROOT=/sdks \
    ruby:3.3-slim ruby runners/ruby/run.rb > reports/ruby.json 2> reports/ruby.err || true
  echo ruby.json >> reports/index.txt
else
  echo "== ruby: skipped"
fi

if [ ! -d ../payzum-dotnet ]; then
  echo "== csharp: skipped (sdks/payzum-dotnet is not checked out)"
elif command -v dotnet >/dev/null 2>&1; then
  echo "== csharp"
  CONFORMANCE_SDKS_ROOT="$(cd .. && pwd)" CONFORMANCE_CA="$CONFORMANCE_CA" CONFORMANCE_URL="$CONFORMANCE_URL" \
    dotnet run --project runners/csharp/runner.csproj -c Release --no-build \
    > reports/csharp.json 2> reports/csharp.err || true
  echo csharp.json >> reports/index.txt
elif command -v docker >/dev/null 2>&1; then
  echo "== csharp (docker)"
  docker run --rm --network host -v "$(cd .. && pwd)":/sdks -w /sdks/payzum-conformance/runners/csharp \
    -e CONFORMANCE_URL="${CONFORMANCE_URL}" \
    -e CONFORMANCE_CA=/sdks/payzum-conformance/certs/ca.crt \
    -e CONFORMANCE_SDKS_ROOT=/sdks \
    -e DOTNET_CLI_TELEMETRY_OPTOUT=1 -e DOTNET_NOLOGO=1 \
    mcr.microsoft.com/dotnet/sdk:8.0 \
    bash -lc "dotnet build -c Release -p:EnableSourceLink=false >/dev/null && dotnet run -c Release --no-build" \
    > reports/csharp.json 2> reports/csharp.err || true
  echo csharp.json >> reports/index.txt
else
  echo "== csharp: skipped"
fi

if [ ! -d ../payzum-java ]; then
  echo "== java: skipped (sdks/payzum-java is not checked out)"
elif command -v mvn >/dev/null 2>&1; then
  echo "== java"
  ( cd ../payzum-java && mvn -q -Dmaven.repo.local="${MAVEN_REPO:-$HOME/.m2/repository}" install -DskipTests >/dev/null )
  ( cd runners/java && CONFORMANCE_REPORT="$(cd ../.. && pwd)/reports/java.json" \
      mvn -q -Dmaven.repo.local="${MAVEN_REPO:-$HOME/.m2/repository}" compile exec:java \
      >/dev/null 2> "$(cd ../.. && pwd)/reports/java.err" ) || true
  echo java.json >> reports/index.txt
elif command -v docker >/dev/null 2>&1; then
  echo "== java (docker)"
  # A bind-mounted cache the current user owns: a named volume is created as
  # root and Maven cannot write its own metadata into it.
  M2_CACHE="${M2_CACHE:-${TMPDIR:-/tmp}/pz-m2}"
  mkdir -p "$M2_CACHE/home"
  docker run --rm -v "$M2_CACHE":/m2 alpine chown -R "$(id -u):$(id -g)" /m2 >/dev/null 2>&1 || true

  # The runner reads the SDK through the local Maven repository, so the checkout
  # beside the harness is installed first.
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/m2/home -v "$(cd .. && pwd)":/sdks -v "$M2_CACHE":/m2 \
    -w /sdks/payzum-java maven:3.9-eclipse-temurin-21 \
    mvn -q -Dmaven.repo.local=/m2 install -DskipTests >/dev/null 2>&1 || true
  # HOME lives inside the writable cache, otherwise Maven writes a warning to
  # stdout and the JSON report cannot be parsed.
  docker run --rm --network host -u "$(id -u):$(id -g)" -e HOME=/m2/home \
    -v "$(cd .. && pwd)":/sdks -v "$M2_CACHE":/m2 \
    -w /sdks/payzum-conformance/runners/java \
    -e CONFORMANCE_URL="${CONFORMANCE_URL}" \
    -e CONFORMANCE_CA=/sdks/payzum-conformance/certs/ca.crt \
    -e CONFORMANCE_SDKS_ROOT=/sdks \
    -e CONFORMANCE_REPORT=/sdks/payzum-conformance/reports/java.json \
    maven:3.9-eclipse-temurin-21 \
    mvn -q -Dmaven.repo.local=/m2 compile exec:java \
    >/dev/null 2> reports/java.err || true
  echo java.json >> reports/index.txt
else
  echo "== java: skipped"
fi

if [ ! -d ../payzum-dart ]; then
  echo "== dart: skipped (sdks/payzum-dart is not checked out)"
elif command -v dart >/dev/null 2>&1; then
  echo "== dart"
  ( cd runners/dart && CONFORMANCE_REPORT="$(cd ../.. && pwd)/reports/dart.json" \
      dart run bin/conformance.dart >/dev/null 2> "$(cd ../.. && pwd)/reports/dart.err" ) || true
  echo dart.json >> reports/index.txt
elif command -v docker >/dev/null 2>&1; then
  echo "== dart (docker)"
  # Dart links BoringSSL, which refuses the harness CA's name constraints, so the
  # runner pins the server certificate instead of the CA.
  PUB_CACHE_DIR="${PUB_CACHE_DIR:-${TMPDIR:-/tmp}/pz-pub}"
  mkdir -p "$PUB_CACHE_DIR/home"
  docker run --rm -v "$PUB_CACHE_DIR":/pub alpine chown -R "$(id -u):$(id -g)" /pub >/dev/null 2>&1 || true
  docker run --rm --network host -u "$(id -u):$(id -g)" -e HOME=/pub/home -e PUB_CACHE=/pub \
    -v "$(cd .. && pwd)":/sdks -v "$PUB_CACHE_DIR":/pub \
    -w /sdks/payzum-conformance/runners/dart \
    -e CONFORMANCE_URL="${CONFORMANCE_URL}" \
    -e CONFORMANCE_SDKS_ROOT=/sdks \
    -e CONFORMANCE_REPORT=/sdks/payzum-conformance/reports/dart.json \
    dart:stable sh -c "dart pub get >/dev/null 2>&1; dart run bin/conformance.dart" \
    >/dev/null 2> reports/dart.err || true
  echo dart.json >> reports/index.txt
else
  echo "== dart: skipped"
fi

if [ ! -d ../payzum-elixir ]; then
  echo "== elixir: skipped (sdks/payzum-elixir is not checked out)"
elif command -v mix >/dev/null 2>&1; then
  echo "== elixir"
  ( cd runners/elixir && CONFORMANCE_REPORT="$(cd ../.. && pwd)/reports/elixir.json" \
      mix run bin/conformance.exs >/dev/null 2> "$(cd ../.. && pwd)/reports/elixir.err" ) || true
  echo elixir.json >> reports/index.txt
elif command -v docker >/dev/null 2>&1; then
  echo "== elixir (docker)"
  HEX_CACHE_DIR="${HEX_CACHE_DIR:-${TMPDIR:-/tmp}/pz-hex}"
  mkdir -p "$HEX_CACHE_DIR/.hex" "$HEX_CACHE_DIR/.mix"
  docker run --rm -v "$HEX_CACHE_DIR":/h alpine chown -R "$(id -u):$(id -g)" /h >/dev/null 2>&1 || true
  docker run --rm --network host -u "$(id -u):$(id -g)" -e HOME=/h -e HEX_HOME=/h/.hex -e MIX_HOME=/h/.mix \
    -v "$(cd .. && pwd)":/sdks -v "$HEX_CACHE_DIR":/h \
    -w /sdks/payzum-conformance/runners/elixir \
    -e CONFORMANCE_URL="${CONFORMANCE_URL}" \
    -e CONFORMANCE_CA=/sdks/payzum-conformance/certs/ca.crt \
    -e CONFORMANCE_SDKS_ROOT=/sdks \
    -e CONFORMANCE_REPORT=/sdks/payzum-conformance/reports/elixir.json \
    elixir:1.17 bash -lc "mix deps.get >/dev/null 2>&1; mix run bin/conformance.exs" \
    >/dev/null 2> reports/elixir.err || true
  echo elixir.json >> reports/index.txt
else
  echo "== elixir: skipped"
fi

# Drop empty or invalid reports: a runtime that is not installed here is a skip,
# not a failure — but CONFORMANCE_EXPECT can demand one.
VALID=()
while read -r report; do
  [ -s "reports/$report" ] || { echo "   (no report from $report)"; continue; }
  node -e "JSON.parse(require('fs').readFileSync('reports/$report','utf8'))" 2>/dev/null \
    || { echo "   (invalid report from $report)"; continue; }
  VALID+=("reports/$report")
done < reports/index.txt

if [ -n "${CONFORMANCE_EXPECT:-}" ]; then
  for want in ${CONFORMANCE_EXPECT//,/ }; do
    [ -f "reports/$want.json" ] || { echo "FAIL expected a report from $want"; exit 1; }
  done
fi

mapfile -t FILES < <(printf '%s\n' "${VALID[@]:-}")
if [ "${#FILES[@]}" -eq 0 ]; then
  echo "no runner produced a report" >&2
  exit 1
fi

node compare.mjs "${FILES[@]}"
