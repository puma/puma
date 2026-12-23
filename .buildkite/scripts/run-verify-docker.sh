#!/usr/bin/env bash
set -euo pipefail

: "${PUMA_BK_VERIFY:?PUMA_BK_VERIFY must be set}"
: "${PUMA_BK_IMAGE:=rubylang/ruby:4.0-noble}"
STEP_KEY="${BUILDKITE_STEP_KEY:-verify-${PUMA_BK_VERIFY}}"

source .buildkite/scripts/docker.sh

FLAY_BASE="${BUILDKITE_PULL_REQUEST_BASE_BRANCH:-}"
if [[ "${PUMA_BK_VERIFY}" == "flay" ]]; then
  if [[ -z "${FLAY_BASE}" && "${BUILDKITE_BRANCH:-}" != "main" ]]; then
    FLAY_BASE="main"
  fi
  if [[ -n "${FLAY_BASE}" ]]; then
    git fetch --quiet origin "${FLAY_BASE}"
  fi
fi

docker_env=(
  -e "PUMA_BK_STEP_KEY=${STEP_KEY}"
  -e "PUMA_NO_RUBOCOP=true"
  -e "PUMA_BK_VERIFY=${PUMA_BK_VERIFY}"
  -e "TLA_CHECKER=${TLA_CHECKER:-tla-rs}"
  -e "BUILDKITE_BRANCH=${BUILDKITE_BRANCH:-}"
  -e "BUILDKITE_COMMIT=${BUILDKITE_COMMIT:-HEAD}"
  -e "BUILDKITE_PULL_REQUEST_BASE_BRANCH=${BUILDKITE_PULL_REQUEST_BASE_BRANCH:-}"
  -e "FLAY_BASE=${FLAY_BASE}"
)

run_in_docker "${docker_env[@]}" <<'BASH'
    export BUNDLE_PATH="/bk-cache/bundle/${PUMA_BK_STEP_KEY}"
    mkdir -p "${BUNDLE_PATH}"

    source .buildkite/scripts/docker.sh
    packages=()
    case "${PUMA_BK_VERIFY}" in
      memcheck) packages+=(valgrind libc6-dbg) ;;
      ragel) command -v ragel >/dev/null || packages+=(ragel) ;;
      tla)
        if [[ "${TLA_CHECKER}" == tlc ]]; then
          packages+=(openjdk-21-jre-headless)
        fi
        ;;
      turbo_rails) packages+=(nodejs npm libsqlite3-dev gnupg) ;;
    esac
    install_packages "${packages[@]}"

    git config --global --add safe.directory /work

    case "${PUMA_BK_VERIFY}" in
      memcheck)
        export PUMA_MEMCHECK=true
        bundle install --jobs=4 --retry=3
        valgrind --version
        echo "+++ :test_tube: Run ruby_memcheck"
        exec bundle exec rake test:memcheck
        ;;

      ragel)
        bundle install --jobs=4 --retry=3
        echo "+++ :gear: Check Ragel parser generation"
        exec bundle exec rake ragel:check
        ;;

      flay)
        bundle install --jobs=4 --retry=3
        echo "+++ :mag: Run Flay duplication ratchet"
        if [[ -n "${FLAY_BASE}" ]]; then
          exec bundle exec .github/scripts/flay_ratchet.rb --base "origin/${FLAY_BASE}"
        else
          exec bundle exec .github/scripts/flay_ratchet.rb
        fi
        ;;

      tla)
        echo "--- :mag: Check modeled code fingerprints"
        ruby test/tla/check_drift.rb

        TLA_CACHE="/bk-cache/tla"
        mkdir -p "${TLA_CACHE}"
        if [[ "${TLA_CHECKER}" == "tla-rs" ]]; then
          TLA_RS_VERSION="v0.3.0"
          TLA_RS_SHA256="1de391defd5609edd127440926e5a176cc071df430c0f7351a722462bc058449"
          BIN_DIR="${TLA_CACHE}/tla-rs-${TLA_RS_VERSION}-x86_64-unknown-linux-gnu"
          if [[ ! -x "${BIN_DIR}/tla-rs" ]]; then
            archive="tla-rs-${TLA_RS_VERSION}-x86_64-unknown-linux-gnu.tar.gz"
            curl -fsSL -o "${TLA_CACHE}/${archive}" "https://github.com/bbcvc/tla-rs/releases/download/${TLA_RS_VERSION}/${archive}"
            echo "${TLA_RS_SHA256}  ${TLA_CACHE}/${archive}" | sha256sum -c -
            tar -xzf "${TLA_CACHE}/${archive}" -C "${TLA_CACHE}"
            rm -f "${TLA_CACHE}/${archive}"
          fi
          export PATH="${BIN_DIR}:${PATH}"
        else
          TLA2TOOLS_VERSION="v1.7.4"
          TLA2TOOLS_SHA256="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"
          JAR="${TLA_CACHE}/tla2tools-${TLA2TOOLS_VERSION}.jar"
          if [[ ! -f "${JAR}" ]]; then
            curl -fsSL -o "${JAR}" "https://github.com/tlaplus/tlaplus/releases/download/${TLA2TOOLS_VERSION}/tla2tools.jar"
            echo "${TLA2TOOLS_SHA256}  ${JAR}" | sha256sum -c -
          fi
          export TLA2TOOLS_JAR="${JAR}"
        fi
        echo "+++ :checkered_flag: Check TLA+ models (${TLA_CHECKER})"
        exec ruby test/tla/check_models.rb
        ;;

      rack_conform)
        echo "--- :hammer: Compile Puma native extension"
        rm -rf tmp/ext-build
        mkdir -p tmp/ext-build
        (cd tmp/ext-build && ruby /work/ext/puma_http11/extconf.rb && make -j"$(nproc)" && cp puma_http11.so /work/lib/puma/)
        rm -rf tmp/rack-conform
        git clone --quiet https://github.com/socketry/rack-conform.git tmp/rack-conform
        git -C tmp/rack-conform checkout --quiet f7b96a7d7fa40566775dd530a19b7b49bcdef1ac
        ruby .github/scripts/patch_downstream.rb rack-conform tmp/rack-conform --puma-path /work
        export BUNDLE_GEMFILE=gems/puma-head-rack-v3.rb
        export RACK_CONFORM_SERVER=puma
        export RACK_CONFORM_ENDPOINT=http://localhost:9292
        cd tmp/rack-conform
        bundle install --jobs=4 --retry=3
        cat gems/puma-head-rack-v3.rb.lock
        echo "+++ :test_tube: Run rack-conform"
        status=0
        bundle exec bake test || status=$?
        [[ -f server.log ]] && cat server.log
        exit "${status}"
        ;;

      rack_proof)
        rm -rf tmp/rack-proof
        git clone --quiet https://github.com/nateberkopec/rack-proof.git tmp/rack-proof
        git -C tmp/rack-proof checkout --quiet 1dbfd26cfc2a6a07849baa99e04d9f17d62ab5be
        echo "--- :package: Set up Lean 4 via mise"
        export MISE_DATA_DIR="/bk-cache/mise"
        export MISE_CACHE_DIR="/bk-cache/mise-cache"
        mkdir -p "${MISE_DATA_DIR}" "${MISE_CACHE_DIR}"
        if [[ ! -x /bk-cache/bin/mise ]]; then
          mkdir -p /bk-cache/bin
          curl -fsSL https://mise.run | MISE_INSTALL_PATH=/bk-cache/bin/mise sh
        fi
        export PATH="/bk-cache/bin:${PATH}"
        (cd tmp/rack-proof && mise trust && mise install github:leanprover/lean4)
        eval "$(cd tmp/rack-proof && mise env -s bash)"
        mkdir -p /bk-cache/rack-proof-lake
        ln -sfn /bk-cache/rack-proof-lake tmp/rack-proof/formal/.lake
        bundle install --jobs=4 --retry=3
        bundle exec rake compile
        echo "+++ :test_tube: Run rack-proof"
        exec test/rack_proof/run tmp/rack-proof
        ;;

      turbo_rails)
        echo "--- :package: Install Yarn and Google Chrome for turbo-rails"
        npm install -g yarn --silent
        CHROME_DEB="/bk-cache/google-chrome-stable_current_amd64.deb"
        if [[ ! -f "${CHROME_DEB}" ]]; then
          curl -fsSL --retry 3 -o "${CHROME_DEB}" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb
        fi
        apt-get install -y -qq --no-install-recommends "${CHROME_DEB}"
        cat > /usr/local/bin/chrome-no-sandbox <<'EOF'
#!/usr/bin/env bash
exec /usr/bin/google-chrome-stable --no-sandbox --disable-dev-shm-usage "$@"
EOF
        chmod +x /usr/local/bin/chrome-no-sandbox
        export BROWSER_PATH=/usr/local/bin/chrome-no-sandbox
        echo "--- :hammer: Compile Puma native extension"
        rm -rf tmp/ext-build
        mkdir -p tmp/ext-build
        (cd tmp/ext-build && ruby /work/ext/puma_http11/extconf.rb && make -j"$(nproc)" && cp puma_http11.so /work/lib/puma/)
        rm -rf tmp/turbo-rails
        git clone --quiet https://github.com/hotwired/turbo-rails.git tmp/turbo-rails
        git -C tmp/turbo-rails checkout --quiet 37530c08780fa6f6dbb56a633de4b81169bdd174
        ruby .github/scripts/patch_downstream.rb turbo-rails tmp/turbo-rails --puma-path /work
        export FERRUM_PROCESS_TIMEOUT=60
        export FERRUM_DEFAULT_TIMEOUT=60
        export RAILS_VERSION="8.1"
        cd tmp/turbo-rails
        bundle install --jobs=4 --retry=3
        cat Gemfile.lock
        echo "+++ :test_tube: Run turbo-rails test suite"
        exec bin/test test/**/*_test.rb -v
        ;;

      *)
        echo "Unknown PUMA_BK_VERIFY: ${PUMA_BK_VERIFY}" >&2
        exit 1
        ;;
    esac
BASH
