#!/usr/bin/env bash
set -euo pipefail

# On PR builds, only run when the PR carries the `perf` label (unless forced via API/UI).
PR_NUM="${PR_NUMBER:-}"
if [[ -z "${PR_NUM}" && "${BUILDKITE_PULL_REQUEST:-false}" != "false" ]]; then
  PR_NUM="${BUILDKITE_PULL_REQUEST}"
fi

if [[ "${BUILDKITE_PULL_REQUEST:-false}" != "false" && "${BUILDKITE_SOURCE:-}" != "ui" && "${BUILDKITE_SOURCE:-}" != "api" ]]; then
  has_perf=false
  if [[ ",${BUILDKITE_PULL_REQUEST_LABELS:-}," == *",perf,"* ]]; then
    has_perf=true
  elif [[ -n "${PR_NUM}" ]]; then
    if curl -fsSL "https://api.github.com/repos/puma/puma/issues/${PR_NUM}/labels" \
      | python3 -c 'import json,sys; sys.exit(0 if any(l["name"]=="perf" for l in json.load(sys.stdin)) else 1)' 2>/dev/null; then
      has_perf=true
    fi
  fi
  if [[ "${has_perf}" != "true" ]]; then
    echo "PR #${PR_NUM} does not have the 'perf' label; skipping A/B macrobenchmark."
    exit 0
  fi
fi

mkdir -p .bk-cache ab-macro-comment
CACHE_DIR="$(realpath .bk-cache)"

if [[ -f .git/shallow ]]; then
  git fetch --quiet --unshallow origin
fi
BASE_REF="${BASE_REF:-${BUILDKITE_PULL_REQUEST_BASE_BRANCH:-main}}"
HEAD_REF="${HEAD_REF:-HEAD}"
WORKLOADS="${WORKLOADS:-long_tail,realistic_response,idle_keepalive,chunked_post}"
ROUNDS="${ROUNDS:-3}"
WORKERS="${WORKERS:-2}"

git fetch --quiet origin "${BASE_REF}"

docker run --rm --init \
  -v "${PWD}:/work" \
  -v "${CACHE_DIR}:/bk-cache" \
  -w /work \
  -e "CI=true" \
  -e "LANG=C.UTF-8" \
  -e "LC_ALL=C.UTF-8" \
  -e "PUMA_NO_RUBOCOP=true" \
  -e "PR_NUMBER=${PR_NUM}" \
  -e "BASE_REF=${BASE_REF}" \
  -e "HEAD_REF=${HEAD_REF}" \
  -e "WORKLOADS=${WORKLOADS}" \
  -e "ROUNDS=${ROUNDS}" \
  -e "WORKERS=${WORKERS}" \
  rubylang/ruby:4.0-noble \
  bash -euo pipefail -c '
    export BUNDLE_PATH="/bk-cache/bundle/benchmark"
    mkdir -p "${BUNDLE_PATH}"
    # Same version as the Ubuntu package. The cache outlives a build, so keep the version in the path.
    HEY_VERSION=v0.1.4
    export PATH="/bk-cache/hey-${HEY_VERSION}:${PATH}"
    export DEBIAN_FRONTEND=noninteractive

    echo "--- :package: Install wrk, hey, and build dependencies"
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      ca-certificates curl git build-essential pkg-config libssl-dev zlib1g-dev libffi-dev libyaml-dev wrk
    if ! command -v hey >/dev/null 2>&1; then
      apt-get install -y -qq --no-install-recommends hey 2>/dev/null || {
        apt-get install -y -qq --no-install-recommends golang-go
        GOBIN="/bk-cache/hey-${HEY_VERSION}" go install "github.com/rakyll/hey@${HEY_VERSION}"
      }
    fi
    wrk --version || true
    which hey

    git config --global --add safe.directory /work
    bundle install --jobs=4 --retry=3

    echo "+++ :stopwatch: Run interleaved A/B macrobenchmarks"
    ruby benchmarks/ab_macro.rb \
      --remote origin \
      --base "${BASE_REF}" \
      --head "${HEAD_REF}" \
      ${PR_NUMBER:+--pr "${PR_NUMBER}"} \
      --workloads "${WORKLOADS}" \
      --rounds "${ROUNDS}" \
      --workers "${WORKERS}" \
      --markdown /work/ab-macro-comment/report.md
  '

if [[ -n "${PR_NUM}" ]]; then
  printf '%s\n' "${PR_NUM}" > ab-macro-comment/pr_number.txt
fi

if [[ -s ab-macro-comment/report.md ]]; then
  buildkite-agent annotate --context "ab-macro-report" --style "info" < ab-macro-comment/report.md || true
fi
