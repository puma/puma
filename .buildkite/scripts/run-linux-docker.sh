#!/usr/bin/env bash
set -euo pipefail

: "${PUMA_BK_IMAGE:?PUMA_BK_IMAGE must be set}"
MODE="${PUMA_BK_MODE:-test}"
STEP_KEY="${BUILDKITE_STEP_KEY:-linux}"

mkdir -p .bk-cache
CACHE_DIR="$(realpath .bk-cache)"

# Prefer pre-baked image from Buildkite's Hosted Registry when available.
RUN_IMAGE="${PUMA_BK_IMAGE}"
if [[ -n "${BUILDKITE_HOSTED_REGISTRY_URL:-}" ]]; then
  case "$(uname -m)" in
    x86_64|amd64)  BK_ARCH="amd64" ;;
    aarch64|arm64) BK_ARCH="arm64" ;;
    *)             BK_ARCH="" ;;
  esac
  if [[ -n "${BK_ARCH}" ]]; then
    if [[ "${PUMA_BK_RUBY:-}" == "3.0" && "${PUMA_BK_IMAGE}" == "ubuntu:22.04" ]]; then
      PREBAKED_TAG="ubuntu-22.04-ruby30-${BK_ARCH}"
    elif [[ "${PUMA_BK_RUBY:-}" == "truffleruby" && "${PUMA_BK_IMAGE}" == "ubuntu:26.04" ]]; then
      PREBAKED_TAG="ubuntu-26.04-truffleruby-${BK_ARCH}"
    elif [[ "${PUMA_BK_RUBY:-}" == "truffleruby-head" && "${PUMA_BK_IMAGE}" == "ubuntu:26.04" ]]; then
      PREBAKED_TAG="ubuntu-26.04-truffleruby-head-${BK_ARCH}"
    else
      PREBAKED_TAG="$(echo "${PUMA_BK_IMAGE}" | tr '/:' '-')-${BK_ARCH}"
    fi
    PREBAKED_REF="${BUILDKITE_HOSTED_REGISTRY_URL}/puma-ci:${PREBAKED_TAG}"
    if docker pull -q "${PREBAKED_REF}" >/dev/null 2>&1; then
      echo "--- :docker: Using pre-baked image ${PREBAKED_REF}"
      RUN_IMAGE="${PREBAKED_REF}"
    fi
  fi
fi

# Pass only the env vars needed inside the container.
docker_env=(
  -e "CI=true"
  -e "LANG=C.UTF-8"
  -e "LC_ALL=C.UTF-8"
  -e "PUMA_TEST_DEBUG=true"
  -e "TESTOPTS=${TESTOPTS:--v}"
  -e "PUMA_BK_IMAGE=${PUMA_BK_IMAGE}"
  -e "PUMA_BK_MODE=${MODE}"
  -e "PUMA_BK_VARIANT=${PUMA_BK_VARIANT:-default}"
  -e "PUMA_BK_OS=${PUMA_BK_OS:-ubuntu}"
  -e "PUMA_BK_RUBY=${PUMA_BK_RUBY:-}"
  -e "PUMA_BK_LEGACY_OPENSSL=${PUMA_BK_LEGACY_OPENSSL:-false}"
  -e "PUMA_BK_STEP_KEY=${STEP_KEY}"
  -e "BUILDKITE_PARALLEL_JOB=${BUILDKITE_PARALLEL_JOB:-0}"
  -e "BUILDKITE_PARALLEL_JOB_COUNT=${BUILDKITE_PARALLEL_JOB_COUNT:-1}"
)
if [[ "${MODE}" != "rubocop" ]]; then
  docker_env+=(-e "PUMA_NO_RUBOCOP=true")
fi

exec docker run --rm --init \
  -v "${PWD}:/work" \
  -v "${CACHE_DIR}:/bk-cache" \
  -w /work \
  "${docker_env[@]}" \
  "${RUN_IMAGE}" \
  bash -euo pipefail -c '
    CACHE_BUNDLE_PATH="/bk-cache/bundle/${PUMA_BK_STEP_KEY}"
    export BUNDLE_PATH="/tmp/bundle"
    mkdir -p "${CACHE_BUNDLE_PATH}" "${BUNDLE_PATH}"
    if [[ -n "$(ls -A "${CACHE_BUNDLE_PATH}" 2>/dev/null)" ]]; then
      cp -a "${CACHE_BUNDLE_PATH}/." "${BUNDLE_PATH}/"
    fi

    export DEBIAN_FRONTEND=noninteractive
    if [[ "${PUMA_BK_PREBAKED:-0}" != "1" ]]; then
      echo "--- :package: Install OS build dependencies"
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends \
        ca-certificates curl git build-essential pkg-config ragel libssl-dev zlib1g-dev libffi-dev libyaml-dev
    fi

    # Optional: install Ruby 3.0 from ruby/ruby-builder on ubuntu:22.04 (includes OpenSSL 1.1)
    if [[ "${PUMA_BK_RUBY}" == "3.0" && "${PUMA_BK_IMAGE}" == ubuntu:22.04 ]]; then
      case "$(uname -m)" in
        x86_64)  ARCH="x64" ;;
        aarch64) ARCH="arm64" ;;
        *) echo "Unsupported arch: $(uname -m)" >&2; exit 1 ;;
      esac
      if [[ ! -x "/opt/hostedtoolcache/Ruby/3.0.7/${ARCH}/bin/ruby" ]]; then
        echo "--- :ruby: Install prebuilt Ruby 3.0.7"
        RUBY30_CACHE="/bk-cache/rubies/ruby-3.0.7-ubuntu-22.04-${ARCH}"
        if [[ ! -x "${RUBY30_CACHE}/bin/ruby" ]]; then
          rm -rf "${RUBY30_CACHE}"
          mkdir -p "${RUBY30_CACHE}"
          curl -fsSL --retry 3 "https://github.com/ruby/ruby-builder/releases/download/ruby-3.0.7/ruby-3.0.7-ubuntu-22.04-${ARCH}.tar.gz" \
            | tar -xz -C "${RUBY30_CACHE}" --strip-components=1
        fi
        RUBY30_DIR="/tmp/ruby-3.0.7"
        cp -a "${RUBY30_CACHE}" "${RUBY30_DIR}"
        export PATH="${RUBY30_DIR}/bin:${PATH}"
        export LD_LIBRARY_PATH="${RUBY30_DIR}/lib:${LD_LIBRARY_PATH:-}"
        mkdir -p "/opt/hostedtoolcache/Ruby/3.0.7"
        ln -sfn "${RUBY30_DIR}" "/opt/hostedtoolcache/Ruby/3.0.7/${ARCH}"
      fi
    fi

    # Optional: install TruffleRuby from ruby/ruby-builder or truffleruby-dev-builder
    if [[ "${PUMA_BK_RUBY}" == "truffleruby" && -x "/opt/truffleruby/bin/ruby" ]]; then
      export PATH="/opt/truffleruby/bin:${PATH}"
    elif [[ "${PUMA_BK_RUBY}" == "truffleruby" || "${PUMA_BK_RUBY}" == "truffleruby-head" ]]; then
      echo "--- :ruby: Install ${PUMA_BK_RUBY}"
      if [[ "${PUMA_BK_PREBAKED:-0}" != "1" ]]; then
        apt-get install -y -qq --no-install-recommends libyaml-dev
      fi
      TRUFFLE_DIR="/bk-cache/rubies/${PUMA_BK_RUBY}"
      if [[ "${PUMA_BK_RUBY}" == "truffleruby" ]]; then
        TRUFFLE_VER="40.1.1"
        TRUFFLE_URL="https://github.com/ruby/ruby-builder/releases/download/truffleruby-${TRUFFLE_VER}/truffleruby-${TRUFFLE_VER}-${PUMA_BK_OS}-x64.tar.gz"
        MARKER="${TRUFFLE_DIR}/.version-${TRUFFLE_VER}-${PUMA_BK_OS}"
      else
        TRUFFLE_TAG="$(curl -fsSL https://api.github.com/repos/ruby/truffleruby-dev-builder/releases/latest | sed -n "s/.*\"tag_name\": *\"\([^\"]*\)\".*/\1/p" | head -n1)"
        TRUFFLE_URL="https://github.com/ruby/truffleruby-dev-builder/releases/download/${TRUFFLE_TAG}/truffleruby-head-${PUMA_BK_OS}-x64.tar.gz"
        MARKER="${TRUFFLE_DIR}/.version-${TRUFFLE_TAG}-${PUMA_BK_OS}"
      fi
      if [[ ! -f "${MARKER}" ]]; then
        rm -rf "${TRUFFLE_DIR}"
        mkdir -p "${TRUFFLE_DIR}"
        curl -fsSL --retry 3 "${TRUFFLE_URL}" | tar -xz -C "${TRUFFLE_DIR}" --strip-components=1
        touch "${MARKER}"
      fi
      export PATH="${TRUFFLE_DIR}/bin:${PATH}"
    fi

    git config --global --add safe.directory /work

    ruby -v
    bundle -v

    case "${PUMA_BK_VARIANT}" in
      default|yjit) ;;
      no_ssl) export PUMA_DISABLE_SSL=true ;;
      rack2)  export PUMA_CI_RACK=" rack2" ;;
      *) echo "Unknown PUMA_BK_VARIANT: ${PUMA_BK_VARIANT}" >&2; exit 1 ;;
    esac

    echo "--- :bundler: Bundle install"
    bundle install --jobs=4 --retry=3
    cp -au "${BUNDLE_PATH}/." "${CACHE_BUNDLE_PATH}/"

    if [[ "${PUMA_BK_MODE}" == "rubocop" ]]; then
      echo "+++ :rubocop: Run RuboCop"
      unset PUMA_NO_RUBOCOP
      exec bundle exec rake rubocop
    fi

    if [[ "${PUMA_BK_OS}" != *arm* && "${PUMA_BK_IMAGE}" != ruby:3.0* ]]; then
      export PUMA_MAKE_WARNINGS_INTO_ERRORS=true
    fi

    echo "--- :hammer: Compile Puma"
    bundle exec rake compile

    if [[ "${PUMA_BK_LEGACY_OPENSSL}" == "true" ]]; then
      echo "--- :lock: Legacy OpenSSL 1.0.2u compatibility check"
      OPENSSL_CACHE="/bk-cache/legacy-openssl/1.0.2u-$(uname -m)"
      if [[ ! -f "${OPENSSL_CACHE}/libssl.a" ]]; then
        TMP_OSSL="$(mktemp -d)"
        (cd "${TMP_OSSL}" && bash /work/.github/scripts/build-legacy-openssl.sh)
        mkdir -p "$(dirname "${OPENSSL_CACHE}")"
        rm -rf "${OPENSSL_CACHE}"
        mv "${TMP_OSSL}/legacy-openssl" "${OPENSSL_CACHE}"
        rm -rf "${TMP_OSSL}"
      fi
      /work/.github/scripts/check-legacy-openssl.sh "${OPENSSL_CACHE}"
    fi

    if [[ "${PUMA_BK_VARIANT}" == "yjit" ]]; then
      export RUBYOPT="${RUBYOPT:+$RUBYOPT }--yjit"
    fi

    echo "+++ :test_tube: Run test suite"
    if [[ "${BUILDKITE_PARALLEL_JOB_COUNT:-1}" -gt 1 ]]; then
      SHARD_FILES="$(ruby -e "idx = Integer(ENV.fetch(%q(BUILDKITE_PARALLEL_JOB))); cnt = Integer(ENV.fetch(%q(BUILDKITE_PARALLEL_JOB_COUNT))); files = Dir[%q(test_*.rb), base: %q(test)].sort; print files.each_with_index.select { |_, i| i % cnt == idx }.map(&:first).join(File::PATH_SEPARATOR)")"
      echo "Running shard $((BUILDKITE_PARALLEL_JOB + 1))/${BUILDKITE_PARALLEL_JOB_COUNT}"
      exec test/runner --verbose "${SHARD_FILES}"
    else
      exec test/runner --verbose
    fi
  '
