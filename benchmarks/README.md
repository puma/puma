# Puma Benchmarks

Puma uses a **two-tier benchmark suite** to evaluate performance PRs and catch regressions on standard GitHub Actions runners (no dedicated hardware required).

## Two-Tier Architecture

### Tier 1 — Microbenchmarks & Allocation Guards (`duel/`)
* **Runs:** Automatically on every PR touching `lib/` or `ext/` (`.github/workflows/perf.yml`).
* **Tool:** [Duel](https://github.com/sferik/duel-ruby) comparing `main` vs the PR in alternating worker processes.
* **Measures:** Exact per-request object allocations and interleaved process CPU time (plus hardware instruction counts when run locally on Linux `perf` or macOS).
* **Covers:** HTTP parser (`Puma::HttpParser`), `Puma::Client`, `Puma::Response`, `Puma::IOBuffer`, `Puma::Reactor` (0 and 600 idle clients), and single-request `Puma::Server#process_client`.
* **Run locally:** `bundle exec duel`

### Tier 2 — Interleaved A/B Macrobenchmarks (`benchmarks/ab_macro.rb`)
* **Runs:** On demand via GitHub Actions (`.github/workflows/benchmark.yml`) or locally.
* **Tool:** `benchmarks/ab_macro.rb` builds `base` and `head` in side-by-side git worktrees and runs **3 interleaved A/B rounds** (`base`/`head`, `head`/`base`, `base`/`head`) on the same machine to cancel VM noise.
* **Measures:** End-to-end RPS, P50/P99 latency, and cluster behavior over real TCP sockets with `wrk` and `hey`.
* **Workloads:**
  1. `long_tail`: Clustered Puma serving `test/rackup/sleep.ru` (10 ms app delay) at `1.0x` and `2.0x` concurrency via `hey`. Only `2.0x` counts toward the merge bar. The `1.0x` row is diagnostic: with as many keep-alive connections as threads, its result depends on how connections happen to split across workers, which changes from run to run.
  2. `realistic_response`: Clustered Puma serving `test/rackup/realistic_response.ru` (25 headers + 200 KB body) via `wrk`.
  3. `idle_keepalive`: Single-worker Puma serving `test/rackup/hello.ru` with **500 idle keep-alive sockets** held open in `Puma::Reactor` while `wrk` drives active keep-alive traffic.
  4. `chunked_post`: Clustered Puma reading a **16 KB `Transfer-Encoding: chunked` POST** body via `wrk`.
* **Run locally:**
  ```bash
  ruby benchmarks/ab_macro.rb --base main --head HEAD
  ```
* **Run in GitHub Actions:**
  ```bash
  gh workflow run benchmark.yml -f pr_number=4054
  ```

---

## Agreed Metrics & Merge Bar

Puma's primary target is production Rack/Rails applications running behind a reverse proxy or load balancer (10–100 ms app time, persistent keep-alive connections).

### The 5 Agreed Metrics
1. **Per-request allocations & single-request CPU overhead** (Tier 1: Duel).
2. **Cluster P99 tail latency & throughput under realistic app delay** (Tier 2: `long_tail` at `2.0x`).
3. **Idle keep-alive scaling** at 500–600 idle connections (Tier 1: `reactor_duel.rb` + Tier 2: `idle_keepalive`).
4. **Realistic response & request-body I/O throughput** (Tier 2: `realistic_response` + `chunked_post`).
5. **Complexity vs. gain** (below).

### Merge Bar for Performance PRs
* **No regressions:** Do not regress Tier 1 beyond Duel's threshold (unless intentionally accepted with the `duel: accept` label, e.g., for security fixes) or regress Tier 2 P99/RPS by >5% on realistic workloads.
* **Minimum bar to merge a pure performance PR:** Must clear at least one of:
  1. **Meaningful allocation cut:** ≥10% fewer allocations/request on a realistic Tier 1 workload, **or**
  2. **Measurable end-to-end win:** ≥5% RPS or ≥10% P99 improvement on a realistic Tier 2 workload (`hello.ru`-only gains do not count on their own), **or**
  3. **Fixes a scaling or I/O cliff:** e.g., O(N) → O(1) under 500+ idle keep-alive connections, or eliminating disk writes on small request bodies.
* **Complexity bar:** C extension changes and concurrency/timing heuristics require a stronger end-to-end win than small, localized Ruby improvements.

---

## Legacy / Deep-Dive Local Scripts

Additional manual benchmark scripts live in [benchmarks/local/](local/README.md) and `benchmarks/wrk/`.
