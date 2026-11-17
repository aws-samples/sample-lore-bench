#!/usr/bin/env bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Mint an RS256 JWT for the lore-bench deployment (auth_mode = external).
# Usage: mint-token.sh <subject> [ttl-seconds] [resource-id] [aud-domains]
#   subject      identity (e.g. operator, sim-dev-042)
#   ttl-seconds  default 43200 (12h)
#   resource-id  default "urc-*" (all repositories)
#   aud-domains  comma-separated remote domains/IPs the token may be sent to.
#                The CLI refuses to send a token whose aud/iss doesn't cover the
#                remote's domain ("JWT 'aud' does not specify remote domain"), so
#                edge pod IPs and the write-tier DNS name belong here.
# Run on the orchestrator from rig/auth. Requires: openssl, python3, aws CLI.
set -euo pipefail

SUB="${1:?usage: mint-token.sh <subject> [ttl-seconds] [resource-id] [aud-domains]}"
TTL="${2:-43200}"
RESOURCE="${3:-urc-*}"
AUD_DOMAINS="${4:-write-tier.lore-dev.internal}"
KID="lore-bench-1"

ISSUER=$(terraform output -raw jwt_issuer)
SECRET_ARN=$(terraform output -raw signing_key_secret_arn)

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
aws secretsmanager get-secret-value --secret-id "$SECRET_ARN" --query SecretString --output text > "$WORK/key.pem"

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

NOW=$(date +%s)
EXP=$((NOW + TTL))

HEADER=$(printf '{"alg":"RS256","typ":"JWT","kid":"%s"}' "$KID" | b64url)
PAYLOAD=$(python3 - "$SUB" "$ISSUER" "$NOW" "$EXP" "$RESOURCE" "$AUD_DOMAINS" <<'PY' | b64url
import json, sys
sub, iss, now, exp, res = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
aud = ["lore-server"] + [d for d in sys.argv[6].split(",") if d]
print(json.dumps({
    "sub": sub, "iss": iss, "iat": now, "exp": exp,
    "aud": aud,
    "env": "dev", "name": sub, "preferred_username": sub,
    "idp": "lore-bench-jwks", "is_service_account": True,
    "resources": [{"resource_id": res,
                   "permission": ["read", "write", "create", "admin", "owner", "migrate", "obliterate"]}],
}), end="")
PY
)

SIG=$(printf '%s.%s' "$HEADER" "$PAYLOAD" | openssl dgst -sha256 -sign "$WORK/key.pem" -binary | b64url)
echo "$HEADER.$PAYLOAD.$SIG"
