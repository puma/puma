#!/usr/bin/env bash
set -euo pipefail

mkdir -p .bk-cache
CACHE_DIR="$(realpath .bk-cache)"

# Ensure full git history & tags for Duel baseline comparison
if [[ -f .git/shallow ]]; then
  git fetch --quiet --unshallow origin
fi
git fetch --quiet --tags origin
git fetch --quiet origin "+refs/heads/duel/*:refs/remotes/origin/duel/*" || true

BASE_BRANCH="${BUILDKITE_PULL_REQUEST_BASE_BRANCH:-}"
if [[ -n "${BASE_BRANCH}" ]]; then
  git fetch --quiet origin "${BASE_BRANCH}"
fi

# Fetch PR labels via public GitHub API (zero secrets required on public repo)
DUEL_LABELS_JSON="[]"
if [[ "${BUILDKITE_PULL_REQUEST:-false}" != "false" && -n "${BUILDKITE_PULL_REQUEST:-}" ]]; then
  DUEL_LABELS_JSON="$(curl -fsSL "https://api.github.com/repos/puma/puma/issues/${BUILDKITE_PULL_REQUEST}/labels" \
    | python3 -c 'import json,sys; print(json.dumps([l["name"] for l in json.load(sys.stdin)]))' 2>/dev/null || echo '[]')"
elif [[ -n "${BUILDKITE_COMMIT:-}" ]]; then
  DUEL_LABELS_JSON="$(curl -fsSL "https://api.github.com/repos/puma/puma/commits/${BUILDKITE_COMMIT}/pulls" \
    | python3 -c 'import json,sys; prs=json.load(sys.stdin); print(json.dumps([l["name"] for l in (prs[0].get("labels",[]) if prs else [])]))' 2>/dev/null || echo '[]')"
fi

# Determine baseline when not explicitly provided
RESOLVED_BASE="${DUEL_BASE:-}"
if [[ -z "${RESOLVED_BASE}" ]]; then
  if [[ "${BUILDKITE_SOURCE:-}" == "schedule" ]]; then
    RESOLVED_BASE="last-release"
  elif [[ -n "${BASE_BRANCH}" ]]; then
    RESOLVED_BASE="origin/${BASE_BRANCH}"
  else
    RESOLVED_BASE="HEAD~1"
  fi
fi

RESOLVED_FORCE="${DUEL_FORCE:-}"
if [[ -z "${RESOLVED_FORCE}" && ( "${BUILDKITE_SOURCE:-}" == "ui" || "${BUILDKITE_SOURCE:-}" == "api" ) ]]; then
  RESOLVED_FORCE="1"
fi

echo "Duel config: base=${RESOLVED_BASE} force=${RESOLVED_FORCE:-0} labels=${DUEL_LABELS_JSON}"

status=0
docker run --rm --init \
  -v "${PWD}:/work" \
  -v "${CACHE_DIR}:/bk-cache" \
  -w /work \
  -e "CI=true" \
  -e "LANG=C.UTF-8" \
  -e "LC_ALL=C.UTF-8" \
  -e "PUMA_NO_RUBOCOP=true" \
  -e "DUEL_BASE=${RESOLVED_BASE}" \
  -e "DUEL_LABELS=${DUEL_LABELS_JSON}" \
  -e "DUEL_FORCE=${RESOLVED_FORCE}" \
  -e "DUEL_OUTPUT=/work/duel.env" \
  rubylang/ruby:4.0-noble \
  bash -euo pipefail -c '
    export BUNDLE_PATH="/bk-cache/bundle/duel"
    mkdir -p "${BUNDLE_PATH}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      ca-certificates curl git build-essential pkg-config libssl-dev zlib1g-dev libffi-dev libyaml-dev
    git config --global --add safe.directory /work
    bundle install --jobs=4 --retry=3
    echo "+++ :crossed_swords: Run Duel performance comparison"
    exec bundle exec duel --markdown /work/duel.md
  ' || status=$?

if [[ -s duel.md ]]; then
  style="info"
  [[ "${status}" -eq 3 ]] && style="warning"
  [[ "${status}" -ne 0 && "${status}" -ne 3 ]] && style="error"
  buildkite-agent annotate --context "duel-report" --style "${style}" < duel.md || true
fi

exit "${status}"
