# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
data "aws_region" "current" {}

data "aws_partition" "current" {}

data "aws_caller_identity" "current" {}

data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${local.is_arm64 ? "arm64" : "x86_64"}"
}

locals {
  instance_family = split(".", var.instance_type)[0]
  # lore-bench patch (experiment 02): extended with c6gd–r9gd Graviton generations the
  # stock list misses — an unlisted family silently gets an x86_64 AMI.
  is_arm64        = contains(["c8gd", "c8g", "c7gd", "c7g", "c7gn", "m7g", "m7gd", "m8g", "r7g", "r7gd", "r8g", "t4g", "im4gn", "is4gen", "x2gd", "hpc7g", "c6g", "c6gd", "m6g", "m6gd", "r6g", "r6gd", "m8gd", "r8gd", "c9g", "c9gd", "m9g", "m9gd", "r9g", "r9gd"], local.instance_family)
  ecr_registry    = split("/", var.container_image)[0]
  ecr_repository  = trimprefix(split(":", split("@", var.container_image)[0])[0], "${local.ecr_registry}/")
  hmac_key        = var.hmac_key != null ? var.hmac_key : random_id.hmac[0].hex

  # Auth flags as ONE line: interpolating a multi-line block into the backslash-continued
  # docker run leaves a blank line when auth is off, which truncates the command.
  auth_flags = var.auth_jwk_endpoint != "" ? join(" ", [
    "-e LORE__SERVER__AUTH__JWK__ENDPOINT=${var.auth_jwk_endpoint}",
    "-e LORE__SERVER__AUTH__JWT_ISSUER=${var.auth_jwt_issuer}",
    "-e LORE__ENVIRONMENT__ENDPOINT__AUTH_URL=${var.auth_jwt_issuer}",
  ]) : ""
}

# =============================================================================
# HMAC Key (generated when not provided)
# =============================================================================

resource "random_id" "hmac" {
  count       = var.hmac_key == null ? 1 : 0
  byte_length = 32 # 32 bytes = 64 hex characters
}

# =============================================================================
# TLS — Self-signed cert (CA:FALSE, IP SAN)
# =============================================================================

resource "tls_private_key" "edge" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "edge" {
  private_key_pem = tls_private_key.edge.private_key_pem

  subject {
    common_name = "${var.name_prefix}-edge-pod"
  }

  validity_period_hours = 8760 # 1 year

  allowed_uses = [
    "digital_signature",
    "key_encipherment",
    "server_auth",
  ]

  # IP SAN added after instance creation via userdata (openssl regeneration)
  # This cert is a fallback — userdata generates the real cert with IP SAN
}

# =============================================================================
# Security Group
# =============================================================================

resource "aws_security_group" "edge" {
  name_prefix = "${var.name_prefix}-edge-"
  description = "Edge pod - QUIC/gRPC ingress, write tier egress"
  vpc_id      = var.vpc_id

  tags = merge(var.tags, { Name = "${var.name_prefix}-edge" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "client_quic_grpc_tcp" {
  for_each = toset(var.allowed_ingress_cidrs)

  security_group_id = aws_security_group.edge.id
  description       = "Client gRPC TCP (${each.value})"
  cidr_ipv4         = each.value
  from_port         = 41337
  to_port           = 41337
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "client_quic_grpc_udp" {
  for_each = toset(var.allowed_ingress_cidrs)

  security_group_id = aws_security_group.edge.id
  description       = "Client QUIC UDP (${each.value})"
  cidr_ipv4         = each.value
  from_port         = 41337
  to_port           = 41337
  ip_protocol       = "udp"
}

resource "aws_vpc_security_group_ingress_rule" "client_http" {
  for_each = toset(var.allowed_ingress_cidrs)

  security_group_id = aws_security_group.edge.id
  description       = "Client HTTP (${each.value})"
  cidr_ipv4         = each.value
  from_port         = 41339
  to_port           = 41339
  ip_protocol       = "tcp"
}

resource "aws_vpc_security_group_egress_rule" "all" {
  security_group_id = aws_security_group.edge.id
  description       = "All outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# Allow edge pod to reach write tier's security group on replication + gRPC ports
resource "aws_vpc_security_group_ingress_rule" "write_tier_from_edge" {
  security_group_id            = var.server_security_group_id
  description                  = "Edge pod replication + gRPC"
  referenced_security_group_id = aws_security_group.edge.id
  from_port                    = 41337
  to_port                      = 41340
  ip_protocol                  = "tcp"
}

resource "aws_vpc_security_group_ingress_rule" "write_tier_from_edge_udp" {
  security_group_id            = var.server_security_group_id
  # lore-bench patch: stock module allowed UDP 41340 (replication) only, but the edge
  # pod's mutable-store proxy dials lores://write-tier:41337 = QUIC over UDP 41337.
  description                  = "Edge pod QUIC (UDP): mutable-store proxy + replication"
  referenced_security_group_id = aws_security_group.edge.id
  from_port                    = 41337
  to_port                      = 41340
  ip_protocol                  = "udp"
}

# =============================================================================
# IAM Role + Instance Profile (ECR pull + SSM)
# =============================================================================

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "edge" {
  name_prefix        = "${var.name_prefix}-edge-"
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.edge.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# The pull is limited to the repository named in var.container_image, in this account and
# Region. That is where rig/build-loreserver.sh pushes the image, and the login in the user
# data below uses this Region. An image in another account needs that repository's ARN here.
data "aws_iam_policy_document" "ecr" {
  # ecr:GetAuthorizationToken does not support resource-level permissions, so it is granted on "*". The pull actions are scoped to one repository.
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    actions = [
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [
      "arn:${data.aws_partition.current.partition}:ecr:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:repository/${local.ecr_repository}",
    ]
  }
}

resource "aws_iam_role_policy" "ecr" {
  name   = "ecr-pull"
  role   = aws_iam_role.edge.id
  policy = data.aws_iam_policy_document.ecr.json
}

# lore-bench patch (experiment 02): pods upload resource-sampler output (CPU/net/disk
# time series per scenario window) to the results bucket for bottleneck attribution.
data "aws_iam_policy_document" "results" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["arn:aws:s3:::lore-bench-results-*/*"]
  }
}

resource "aws_iam_role_policy" "results" {
  name   = "results-upload"
  role   = aws_iam_role.edge.id
  policy = data.aws_iam_policy_document.results.json
}

resource "aws_iam_instance_profile" "edge" {
  name_prefix = "${var.name_prefix}-edge-"
  role        = aws_iam_role.edge.name
  tags        = var.tags
}

# =============================================================================
# EC2 Instance
# =============================================================================

# lore-bench patch (experiment 02): an instance_type change alone would be applied
# in place (stop/start), which silently discards the NVMe instance store while
# cloud-init does NOT re-run — the cache would land on the root EBS volume. Force a
# fresh instance (and a fresh cloud-init) whenever the shape changes.
resource "terraform_data" "shape" {
  triggers_replace = var.instance_type
}

resource "aws_instance" "edge" {
  #checkov:skip=CKV_AWS_126: Detailed monitoring optional — adds cost, basic monitoring sufficient for cache nodes
  #checkov:skip=CKV_AWS_135: EBS optimization not applicable — NVMe instance store is the primary storage, not EBS
  ami                    = var.ami_id != null ? var.ami_id : data.aws_ssm_parameter.al2023_ami.value
  instance_type          = var.instance_type
  subnet_id              = var.subnet_id
  iam_instance_profile   = aws_iam_instance_profile.edge.name
  vpc_security_group_ids = [aws_security_group.edge.id]

  # lore-bench patch: the pod's entire config is its userdata, and cloud-init only runs
  # user scripts once per instance — an in-place user_data update (stop/start) yields a
  # pod running stale config. Force replacement instead.
  user_data_replace_on_change = true

  # lore-bench patch: script inlined (was templatefile(userdata.sh.tpl)) — Terraform
  # 1.15.9 rejects the templatefile call at apply time with "function returned an
  # inconsistent result"; inline interpolation sidesteps the function purity check.
  user_data_base64 = base64encode(<<USERDATA
#!/bin/bash
set -euo pipefail

# --- NVMe setup ---
# lore-bench patch (experiment 02): missing instance store now FAILS the boot instead
# of silently landing the cache on the root EBS volume — a benchmark-integrity hazard
# (and exactly what happens after a stop/start, which is why instance_type changes
# force replacement via terraform_data below).
NVME_DEV=$(lsblk -dpno NAME,MODEL | grep "Instance Storage" | awk '{print $1}' | head -1)
[[ -n "$NVME_DEV" ]] || { echo "FATAL: no NVMe instance store on this instance type"; exit 1; }
mkfs.xfs -f "$NVME_DEV"
mkdir -p /srv/urc
mount "$NVME_DEV" /srv/urc
chown 65534:65534 /srv/urc

# Cache cap: explicit var, or 80% of the actual mounted instance store. The stock
# module hardcoded 800 GB, which overflows every shape below 2xlarge.
CACHE_BYTES=${var.cache_max_size_bytes}
if [[ "$CACHE_BYTES" == "0" ]]; then
  CACHE_BYTES=$(( $(df -B1 --output=size /srv/urc | tail -1) * 80 / 100 ))
fi
echo "edge cache max size: $CACHE_BYTES bytes"

# --- DNS caching on the host ---
# One fragment = one S3 object, so a busy pod's request stream can push DNS traffic past the
# VPC resolver's 1024 packets/sec/ENI cap (Route 53 Resolver limit). AL2023 does not cache DNS
# by default. The container runs --network host, so it shares this cache. Detection signal for
# hitting the cap anyway: ethtool -S eth0 | grep linklocal_allowance_exceeded
dnf install -y systemd-resolved
systemctl enable --now systemd-resolved
ln -sf ../run/systemd/resolve/stub-resolv.conf /etc/resolv.conf

# --- Docker + ECR login (retry: no egress until the EIP association lands) ---
dnf clean all
dnf install -y docker
systemctl enable --now docker
ECR_OK=0
for i in $(seq 1 60); do
  aws ecr get-login-password --region ${data.aws_region.current.region} | docker login --username AWS --password-stdin ${local.ecr_registry} && { ECR_OK=1; break; }
  echo "ECR login attempt $i failed, retrying in 10s..."
  sleep 10
done
[[ $ECR_OK -eq 1 ]] || { echo "FATAL: ECR login failed after 60 attempts"; exit 1; }

# --- Write tier CA cert ---
mkdir -p /opt/edge/certs
cat > /opt/edge/certs/write-tier-ca.pem <<'CACERT'
${var.ca_certificate_pem}
CACERT

# --- Self-signed cert with IP SANs (private IP + EIP so external clients pass TLS) ---
INSTANCE_IP=$(TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60") && \
  curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/local-ipv4)
[[ -n "$INSTANCE_IP" ]] || { echo "FATAL: Could not retrieve instance IP from IMDS"; exit 1; }

# lore-bench patch (experiment 02): a stable DNS SAN (<name_prefix>.lore-bench) so
# client working copies can use a remote URL that survives pod replacement — fleet
# nodes map the name to the pod's current private IP in /etc/hosts (the trust-refresh
# step re-points it after every replacement). IP SANs kept for direct-by-IP clients.
SAN_LIST="IP:$INSTANCE_IP,DNS:${var.name_prefix}.lore-bench"
if [[ -n "${var.public_ip}" ]]; then
  SAN_LIST="$SAN_LIST,IP:${var.public_ip}"
fi

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
  -keyout /opt/edge/certs/server.key -out /opt/edge/certs/server.crt \
  -days 365 -nodes -subj "/CN=edge-pod" \
  -addext "subjectAltName=$SAN_LIST" \
  -addext "basicConstraints=critical,CA:FALSE"

cat /opt/edge/certs/server.crt > /opt/edge/certs/fullchain.crt

# --- Combined CA bundle ---
cat /etc/pki/tls/certs/ca-bundle.crt /opt/edge/certs/write-tier-ca.pem > /opt/edge/certs/combined-ca.pem

# --- Run edge pod ---
# lore-bench patch: mutable-store remote uses grpcs:// instead of lores:// — at v0.8.6
# the QUIC mutable-store proxy sends a legacy PING (opcode 4) that the write tier's v4
# QUIC service rejects; the gRPC storage service implements ping properly.
docker run -d --name edge-pod \
  --restart unless-stopped \
  --network host \
  -v /srv/urc:/srv/urc \
  -v /opt/edge/certs:/certs:ro \
  -e LORE_ENV=docker \
  -e SSL_CERT_FILE=/certs/combined-ca.pem \
  -e LORE__SERVER__HTTP__PRESIGNED_URL_HMAC_KEY=${local.hmac_key} \
  -e LORE__SERVER__QUIC__CERTIFICATE__CERT_FILE=/certs/fullchain.crt \
  -e LORE__SERVER__QUIC__CERTIFICATE__PKEY_FILE=/certs/server.key \
  -e LORE__SERVER__GRPC__CERTIFICATE__CERT_FILE=/certs/fullchain.crt \
  -e LORE__SERVER__GRPC__CERTIFICATE__PKEY_FILE=/certs/server.key \
  -e LORE__SERVER__GRPC__VERIFY_CLIENT_CERTS=false \
  -e LORE__IMMUTABLE_STORE__MODE=composite \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__LOCAL__MODE=local \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__LOCAL__LOCAL__PATH=/srv/urc \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__LOCAL__LOCAL__MAX_SIZE=$CACHE_BYTES \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__LOCAL__LOCAL__FLUSH_DELAY_SECONDS=10 \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__DURABLE__MODE=replicated \
  -e "LORE__IMMUTABLE_STORE__COMPOSITE__DURABLE__REPLICATED__REMOTE_URL=lore://${var.write_tier_dns}:41340" \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__DURABLE__REPLICATED__REGENERATE_RETRY__INITIAL_BACKOFF_MS=100 \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__DURABLE__REPLICATED__REGENERATE_RETRY__MAX_BACKOFF_MS=1000 \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__DURABLE__REPLICATED__REGENERATE_RETRY__MAX_ATTEMPTS=10 \
  -e LORE__IMMUTABLE_STORE__COMPOSITE__DURABLE__REPLICATED__PERIODIC_CLIENT_REFRESH_SECS=180 \
  -e LORE__MUTABLE_STORE__MODE=remote \
  -e "LORE__MUTABLE_STORE__REMOTE__REMOTE_URL=grpcs://${var.write_tier_dns}:41337" \
  -e LORE__LOCK_STORE__MODE=local \
  ${local.auth_flags} ${var.container_image}
USERDATA
  )

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required" # IMDSv2 only
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 30
    encrypted   = true
  }

  lifecycle {
    replace_triggered_by = [terraform_data.shape]
  }

  tags = merge(var.tags, { Name = "${var.name_prefix}-edge-pod" })
}
