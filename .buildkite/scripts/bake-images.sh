#!/usr/bin/env bash
set -euo pipefail

source .buildkite/scripts/docker.sh
: "${BUILDKITE_HOSTED_REGISTRY_URL:?BUILDKITE_HOSTED_REGISTRY_URL must be set}"

bake_image() {
  local base="$1" ruby="${2:-}" extra="${3:-}" tag ref
  local packages="${build_packages[*]}"
  if [[ "$base" == rubylang/ruby:master-jammy ]]; then
    packages+=" ragel"
  fi
  tag=$(image_tag "$base" "$ruby")
  ref="${BUILDKITE_HOSTED_REGISTRY_URL}/puma-ci:${tag}"
  echo "--- :docker: Bake ${ref}"
  docker build --pull --push -t "$ref" - <<EOF
FROM ${base}
ENV DEBIAN_FRONTEND=noninteractive PUMA_BK_PREBAKED=1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ${packages} && rm -rf /var/lib/apt/lists/*
${extra}
EOF
}

case "$(uname -m)" in
  x86_64|amd64)  arch=x64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

ruby_dir="/opt/hostedtoolcache/Ruby/3.0.7/${arch}"
bake_image ubuntu:22.04 3.0 "
RUN mkdir -p ${ruby_dir} && \
    curl -fsSL --retry 3 https://github.com/ruby/ruby-builder/releases/download/ruby-3.0.7/ruby-3.0.7-ubuntu-22.04-${arch}.tar.gz \
      | tar -xz -C ${ruby_dir} --strip-components=1
ENV PATH=${ruby_dir}/bin:\$PATH LD_LIBRARY_PATH=${ruby_dir}/lib
"
bake_image rubylang/ruby:4.0-resolute

if [[ "$arch" == x64 ]]; then
  for base in \
    rubylang/ruby:{3.1,3.2,3.3,3.4,4.0}-noble \
    rubylang/ruby:master-resolute \
    rubylang/ruby:master-jammy \
    jruby:{10,10.1-dev}-jdk21
  do
    bake_image "$base"
  done

  bake_image ubuntu:26.04 truffleruby "
RUN mkdir -p /opt/truffleruby && \
    curl -fsSL --retry 3 https://github.com/ruby/ruby-builder/releases/download/truffleruby-40.1.1/truffleruby-40.1.1-ubuntu-26.04-x64.tar.gz \
      | tar -xz -C /opt/truffleruby --strip-components=1
ENV PATH=/opt/truffleruby/bin:\$PATH
"
  # Fetch the latest head tarball at test time.
  bake_image ubuntu:26.04 truffleruby-head
fi
