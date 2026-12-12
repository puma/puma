#!/usr/bin/env bash
set -euo pipefail

# Build and push pre-baked Puma CI Docker images into Buildkite's Hosted Registry
# ($BUILDKITE_HOSTED_REGISTRY_URL/puma-ci:<tag>) so test/verify jobs skip apt-get
# and Ruby 3.0 / TruffleRuby tarball extraction on every build.

if [[ -z "${BUILDKITE_HOSTED_REGISTRY_URL:-}" ]]; then
  echo "ERROR: BUILDKITE_HOSTED_REGISTRY_URL is not set." >&2
  exit 1
fi

ARCH="$(uname -m)"
case "${ARCH}" in
  x86_64|amd64)   BK_ARCH="amd64"; RUBY_BUILDER_ARCH="x64" ;;
  aarch64|arm64)  BK_ARCH="arm64"; RUBY_BUILDER_ARCH="arm64" ;;
  *) echo "Unsupported arch: ${ARCH}" >&2; exit 1 ;;
esac

REPO="${BUILDKITE_HOSTED_REGISTRY_URL}/puma-ci"
COMMON_PKGS="build-essential libssl-dev libffi-dev libyaml-dev zlib1g-dev git curl pkg-config ca-certificates"

bake_image() {
  local tag="$1"
  local dockerfile="$2"
  local full="${REPO}:${tag}"
  echo "--- :docker: Bake ${full}"
  docker build --pull -t "${full}" - <<< "${dockerfile}"
  docker push "${full}"
}

if [[ "${BK_ARCH}" == "amd64" ]]; then
  # Ruby 3.0 on Ubuntu 22.04 (ruby-builder tarball preinstalled)
  bake_image "ubuntu-22.04-ruby30-amd64" "
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive PUMA_BK_PREBAKED=1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ${COMMON_PKGS} && rm -rf /var/lib/apt/lists/*
RUN mkdir -p /opt/hostedtoolcache/Ruby/3.0.7/x64 && \
    curl -fsSL --retry 3 https://github.com/ruby/ruby-builder/releases/download/ruby-3.0.7/ruby-3.0.7-ubuntu-22.04-x64.tar.gz \
      | tar -xz -C /opt/hostedtoolcache/Ruby/3.0.7/x64 --strip-components=1
ENV PATH=/opt/hostedtoolcache/Ruby/3.0.7/x64/bin:\$PATH \
    LD_LIBRARY_PATH=/opt/hostedtoolcache/Ruby/3.0.7/x64/lib
"

  # MRI rubylang/ruby images
  for base in \
    "rubylang/ruby:3.1-noble" \
    "rubylang/ruby:3.2-noble" \
    "rubylang/ruby:3.3-noble" \
    "rubylang/ruby:3.4-noble" \
    "rubylang/ruby:4.0-noble" \
    "rubylang/ruby:4.0-resolute" \
    "rubylang/ruby:master-resolute"
  do
    slug="$(echo "${base}" | tr '/:' '-')"
    bake_image "${slug}-amd64" "
FROM ${base}
ENV DEBIAN_FRONTEND=noninteractive PUMA_BK_PREBAKED=1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ${COMMON_PKGS} && rm -rf /var/lib/apt/lists/*
"
  done

  # JRuby images
  for base in "jruby:10-jdk21" "jruby:10.1-dev-jdk21"; do
    slug="$(echo "${base}" | tr '/:' '-')"
    bake_image "${slug}-amd64" "
FROM ${base}
ENV DEBIAN_FRONTEND=noninteractive PUMA_BK_PREBAKED=1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ${COMMON_PKGS} && rm -rf /var/lib/apt/lists/*
"
  done

  # TruffleRuby on Ubuntu 26.04 (40.1.1 preinstalled)
  bake_image "ubuntu-26.04-truffleruby-amd64" "
FROM ubuntu:26.04
ENV DEBIAN_FRONTEND=noninteractive PUMA_BK_PREBAKED=1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ${COMMON_PKGS} && rm -rf /var/lib/apt/lists/*
RUN mkdir -p /opt/truffleruby && \
    curl -fsSL --retry 3 https://github.com/ruby/ruby-builder/releases/download/truffleruby-40.1.1/truffleruby-40.1.1-ubuntu-26.04-x64.tar.gz \
      | tar -xz -C /opt/truffleruby --strip-components=1
ENV PATH=/opt/truffleruby/bin:\$PATH
"

  # TruffleRuby-head base on Ubuntu 26.04 (OS deps preinstalled; head tarball fetched at runtime)
  bake_image "ubuntu-26.04-truffleruby-head-amd64" "
FROM ubuntu:26.04
ENV DEBIAN_FRONTEND=noninteractive PUMA_BK_PREBAKED=1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ${COMMON_PKGS} && rm -rf /var/lib/apt/lists/*
"
else
  # ARM64 images: Ruby 3.0 on Ubuntu 22.04 + Ruby 4.0 on Ubuntu 26.04
  bake_image "ubuntu-22.04-ruby30-arm64" "
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive PUMA_BK_PREBAKED=1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ${COMMON_PKGS} && rm -rf /var/lib/apt/lists/*
RUN mkdir -p /opt/hostedtoolcache/Ruby/3.0.7/arm64 && \
    curl -fsSL --retry 3 https://github.com/ruby/ruby-builder/releases/download/ruby-3.0.7/ruby-3.0.7-ubuntu-22.04-arm64.tar.gz \
      | tar -xz -C /opt/hostedtoolcache/Ruby/3.0.7/arm64 --strip-components=1
ENV PATH=/opt/hostedtoolcache/Ruby/3.0.7/arm64/bin:\$PATH \
    LD_LIBRARY_PATH=/opt/hostedtoolcache/Ruby/3.0.7/arm64/lib
"

  bake_image "rubylang-ruby-4.0-resolute-arm64" "
FROM rubylang/ruby:4.0-resolute
ENV DEBIAN_FRONTEND=noninteractive PUMA_BK_PREBAKED=1
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends ${COMMON_PKGS} && rm -rf /var/lib/apt/lists/*
"
fi

echo "+++ :white_check_mark: Baked all ${BK_ARCH} CI images to ${REPO}"
