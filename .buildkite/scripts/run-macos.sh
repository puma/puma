#!/usr/bin/env bash
set -euo pipefail

: "${PUMA_BK_RUBY:?PUMA_BK_RUBY must be set (e.g. 3.0.7 or 4.0.10)}"
STEP_KEY="${BUILDKITE_STEP_KEY:-macos}"

mkdir -p .bk-cache/rubies ".bk-cache/bundle/${STEP_KEY}"
CACHE_DIR="$(realpath .bk-cache)"

echo "--- :wrench: Tune macOS TCP TIME_WAIT (net.inet.tcp.msl=1000) and file descriptor limit"
sudo -n sysctl -w net.inet.tcp.msl=1000
ulimit -n 10240
ulimit -a

RUBY_DIR="${CACHE_DIR}/rubies/ruby-${PUMA_BK_RUBY}-darwin-arm64"
if [[ ! -x "${RUBY_DIR}/bin/ruby" ]]; then
  echo "--- :ruby: Download prebuilt Ruby ${PUMA_BK_RUBY} (darwin-arm64)"
  rm -rf "${RUBY_DIR}"
  mkdir -p "${RUBY_DIR}"
  URL="https://github.com/ruby/ruby-builder/releases/download/ruby-${PUMA_BK_RUBY}/ruby-${PUMA_BK_RUBY}-darwin-arm64.tar.gz"
  curl -fsSL --retry 3 "${URL}" | tar -xz -C "${RUBY_DIR}" --strip-components=1
fi

# ruby-builder macOS binaries reference /Users/runner/hostedtoolcache/Ruby/<ver>/arm64/lib/libruby.*.dylib
TOOLCACHE_RUBY="/Users/runner/hostedtoolcache/Ruby/${PUMA_BK_RUBY}/arm64"
sudo -n mkdir -p "$(dirname "${TOOLCACHE_RUBY}")"
sudo -n ln -sfn "${RUBY_DIR}" "${TOOLCACHE_RUBY}"

export PATH="${TOOLCACHE_RUBY}/bin:/opt/homebrew/bin:${PATH}"
export CI=true
export PUMA_TEST_DEBUG=true
export TESTOPTS="${TESTOPTS:--v}"
export PUMA_NO_RUBOCOP=true
export PUMA_MAKE_WARNINGS_INTO_ERRORS=true
export BUNDLE_PATH="${CACHE_DIR}/bundle/${STEP_KEY}"
export MT_CPU="${MT_CPU:-2}"

# Ensure OpenSSL headers/libs are discoverable via Homebrew if needed
if [[ -d /opt/homebrew/opt/openssl@3 ]]; then
  export PKG_CONFIG_PATH="/opt/homebrew/opt/openssl@3/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
fi

ruby -v
bundle -v

echo "--- :bundler: Bundle install"
bundle install --jobs=6 --retry=3

echo "--- :hammer: Compile Puma"
bundle exec rake compile

echo "+++ :test_tube: Run test suite"
exec test/runner --verbose
