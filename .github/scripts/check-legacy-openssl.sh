#!/usr/bin/env bash
set -euo pipefail

[ $# -eq 1 ] || { echo "usage: check-legacy-openssl.sh OPENSSL_DIR" >&2; exit 1; }
openssl_dir=$(cd "$1" && pwd)
ext=$(cd "$(dirname "$0")/../../ext/puma_http11" && pwd)
build=$(mktemp -d)
trap 'rm -rf "$build"' EXIT
cd "$build"

ruby "$ext/extconf.rb" --with-openssl-include="$openssl_dir/include" --with-openssl-lib="$openssl_dir"
make
ruby -r./puma_http11 -e '
  ssl = Puma::MiniSSL
  abort ssl::OPENSSL_VERSION unless ssl::OPENSSL_VERSION.start_with?("OpenSSL 1.0.2u ")
  abort ssl::OPENSSL_LIBRARY_VERSION unless ssl::OPENSSL_LIBRARY_VERSION == ssl::OPENSSL_VERSION
  ssl::Engine.client
'
