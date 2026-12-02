#!/usr/bin/env node
// Compare the JSON reports emitted by every conformance runner.
//
// Two things are asserted:
//   1. Parity — every SDK implements the same check names. A language that
//      silently skips a row of CONTRACT.md is worse than one that fails it.
//   2. Correctness — every check passes.
//
// Usage: node compare.mjs reports/*.json

import { readFileSync } from 'node:fs'

const files = process.argv.slice(2)
if (files.length === 0) {
  console.error('usage: node compare.mjs <report.json>...')
  process.exit(2)
}

function readReport(file) {
  try {
    return JSON.parse(readFileSync(file, 'utf8'))
  } catch (error) {
    // An empty or truncated report means the runner crashed; that is a FAIL
    // with a reason, not an uncaught exception.
    console.error(`FAIL ${file}: unreadable report (${error.message})`)
    return { sdk: file, checks: [], unreadable: true }
  }
}

const reports = files.map((file) => {
  const json = readReport(file)
  const checks = Array.isArray(json.checks) ? json.checks : []
  const failures = checks.filter((c) => !c.ok)

  // Recomputed, never taken from the runner: a runner that reports
  // "failed": 0 alongside failing checks must not pass.
  return {
    sdk: json.sdk ?? file,
    file,
    total: checks.length,
    failed: failures.length,
    names: checks.map((c) => c.name),
    failures,
    unreadable: json.unreadable === true,
  }
})

const union = new Set()
for (const report of reports) {
  for (const name of report.names) union.add(name)
}

let bad = reports.some((report) => report.unreadable)

// CONFORMANCE_EXPECT=php,go makes a skipped runner a failure instead of a
// silently smaller comparison. CI sets it; local runs may omit a runtime.
const expected = (process.env.CONFORMANCE_EXPECT ?? '').split(',').map((s) => s.trim()).filter(Boolean)
for (const sdk of expected) {
  if (!reports.some((report) => report.sdk === sdk)) {
    bad = true
    console.error(`FAIL ${sdk}: expected a report, none was produced`)
  }
}

for (const report of reports) {
  if (report.total === 0) {
    bad = true
    console.error(`FAIL ${report.sdk}: report contains no checks`)
    continue
  }

  const missing = [...union].filter((name) => !report.names.includes(name))
  const dupes = report.names.filter((n, i) => report.names.indexOf(n) !== i)

  if (report.failed > 0) {
    bad = true
    console.error(`FAIL ${report.sdk}: ${report.failed}/${report.total} checks failed`)
    for (const failure of report.failures) {
      console.error(`  - ${failure.name}${failure.detail ? ` — ${failure.detail}` : ''}`)
    }
  }

  if (missing.length > 0) {
    bad = true
    console.error(`FAIL ${report.sdk}: missing ${missing.length} check(s) other SDKs implement:`)
    for (const name of missing) console.error(`  - ${name}`)
  }

  if (dupes.length > 0) {
    bad = true
    console.error(`FAIL ${report.sdk}: duplicate check names: ${[...new Set(dupes)].join(', ')}`)
  }

  if (report.failed === 0 && missing.length === 0 && dupes.length === 0) {
    console.log(`ok   ${report.sdk}: ${report.total}/${union.size} checks, all passing`)
  }
}

if (union.size === 0) {
  bad = true
  console.error('FAIL no checks found')
}

console.log(bad ? '\nconformance: FAIL' : `\nconformance: PASS (${union.size} checks across ${reports.length} SDKs)`)
process.exit(bad ? 1 : 0)
