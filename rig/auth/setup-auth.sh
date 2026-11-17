#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Generate the RS256 keypair, store the private key in Secrets Manager, and publish
# jwks.json to the JWKS bucket. Idempotent: --rotate forces a new key. Run on the
# orchestrator from rig/auth after terraform apply. Requires: openssl, python3, aws CLI.
set -euo pipefail

KID="lore-bench-1"
BUCKET=$(terraform output -raw jwks_bucket)
SECRET_ARN=$(terraform output -raw signing_key_secret_arn)

if [[ "${1:-}" != "--rotate" ]] && aws secretsmanager get-secret-value --secret-id "$SECRET_ARN" --query SecretString --output text >/dev/null 2>&1; then
  echo "Signing key already present ($SECRET_ARN); use --rotate to replace."
  exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$WORK/key.pem" 2>/dev/null
aws secretsmanager put-secret-value --secret-id "$SECRET_ARN" --secret-string "file://$WORK/key.pem" >/dev/null
echo "Private key stored in $SECRET_ARN"

MODULUS_HEX=$(openssl rsa -in "$WORK/key.pem" -noout -modulus | cut -d= -f2)
python3 - "$MODULUS_HEX" "$KID" > "$WORK/jwks.json" <<'PY'
import base64, json, sys
n = base64.urlsafe_b64encode(bytes.fromhex(sys.argv[1])).rstrip(b"=").decode()
print(json.dumps({"keys": [{"kty": "RSA", "kid": sys.argv[2], "use": "sig", "alg": "RS256", "n": n, "e": "AQAB"}]}))
PY

aws s3 cp "$WORK/jwks.json" "s3://$BUCKET/jwks.json" --content-type application/json --cache-control max-age=300 >/dev/null
echo "JWKS published: $(terraform output -raw jwk_endpoint)"
