#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Build the client trust bundle for the lore-bench rig and print the export line.
#
# Edge pods present per-instance self-signed certs, and lore (rustls-native-certs)
# REPLACES the system trust store with SSL_CERT_FILE — so the bundle must contain the
# system CAs *plus* every edge pod cert. Re-run this after any edge pod replacement
# (terraform replaces regenerate the cert) or when adding pods.
#
# Usage: client-setup.sh <edge-ip> [edge-ip...]
set -euo pipefail

# NOT ~/.lore — lore treats a .lore directory as a working-copy root, so a bundle there
# makes every command below $HOME think it is inside a repository.
OUT="$HOME/.lore-bench/ca.pem"
mkdir -p "$(dirname "$OUT")"

# System CA bundle (macOS ships /etc/ssl/cert.pem; Linux varies)
for c in /etc/ssl/cert.pem /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/certs/ca-certificates.crt; do
  [[ -f "$c" ]] && { cat "$c" > "$OUT"; SYS="$c"; break; }
done
[[ -n "${SYS:-}" ]] || { echo "ERROR: no system CA bundle found" >&2; exit 1; }

COUNT=0
for ip in "$@"; do
  if echo | openssl s_client -connect "$ip:41337" 2>/dev/null | openssl x509 -outform PEM >> "$OUT" 2>/dev/null; then
    echo "  + $ip"
    COUNT=$((COUNT + 1))
  else
    echo "  ! $ip unreachable (security group? pod still booting?)" >&2
  fi
done

echo "Bundle: $OUT (system CAs from $SYS + $COUNT edge pod cert(s))"
echo
echo "Add to your shell (or run per-session):"
echo "  export SSL_CERT_FILE=$OUT"
