#!/usr/bin/env bash

# Use the same dependencies when baking images and falling back to upstream images.
build_packages=(ca-certificates curl git build-essential pkg-config libssl-dev zlib1g-dev libffi-dev libyaml-dev)

install_packages() {
  if [[ "${PUMA_BK_PREBAKED:-0}" != 1 ]]; then
    set -- "${build_packages[@]}" "$@"
  fi
  if (( $# )); then
    echo "--- :package: Install $*"
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends "$@"
  fi
}

# The weekly bake and the jobs pulling from the hosted registry must agree on tags.
image_tag() {
  local base="$1" ruby="${2:-}" arch
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) return 1 ;;
  esac
  case "${base}/${ruby}" in
    ubuntu:22.04/3.0) base+="-ruby30" ;;
    ubuntu:26.04/truffleruby|ubuntu:26.04/truffleruby-head) base+="-${ruby}" ;;
  esac
  echo "${base//[\/:]/-}-${arch}"
}

# Read the job script from a quoted heredoc so only the container expands it.
run_in_docker() {
  local image="${PUMA_BK_IMAGE}" tag ref
  if [[ -n "${BUILDKITE_HOSTED_REGISTRY_URL:-}" ]] && tag=$(image_tag "$image" "${PUMA_BK_RUBY:-}"); then
    ref="${BUILDKITE_HOSTED_REGISTRY_URL}/puma-ci:${tag}"
    if docker pull -q "$ref" >/dev/null 2>&1; then
      image="$ref"
    fi
  fi

  local gitmirror=()
  if [[ -d /gitmirror ]]; then
    gitmirror=(-v /gitmirror:/gitmirror:ro)
  fi

  echo "--- :docker: Run ${image}"
  mkdir -p .bk-cache
  exec docker run --rm --init \
    "${gitmirror[@]}" \
    -v "${PWD}:/work" \
    -v "$(realpath .bk-cache):/bk-cache" \
    -w /work \
    -e CI=true -e LANG=C.UTF-8 -e LC_ALL=C.UTF-8 \
    -e PUMA_TEST_DEBUG=true -e DEBIAN_FRONTEND=noninteractive \
    "$@" \
    "$image" bash -euo pipefail -c "$(cat)"
}
