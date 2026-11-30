#!/usr/bin/env bash
set -euo pipefail

curl --fail --location --retry 3 --output openssl.tar.gz https://archive.debian.org/debian/pool/main/o/openssl1.0/openssl1.0_1.0.2u.orig.tar.gz
echo 'ecd0c6ffb493dd06707d38b14bb4d8c2288bb7033735606569d8f90f89669d16  openssl.tar.gz' | sha256sum --check
tar xf openssl.tar.gz
cd openssl-1.0.2u
./config -fPIC no-shared no-asm
make -s -j2 build_libs
mkdir ../legacy-openssl
cp -RL include libssl.a libcrypto.a ../legacy-openssl/
