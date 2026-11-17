# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# Simulated dev fleet — in-region (us-east-2) clients that generate Lore workload.
#
# Deployed per run and destroyed after (CLAUDE.md cost discipline). Nodes live in the rig
# VPC's PRIVATE subnets and reach edge pods over private IPs: no NAT data charges for Lore
# traffic, and the pod certs already carry the private IP in their SAN. NAT is still used
# for package/CLI downloads at boot.
#
# Remote-region fleets are the same stack with its own VPC and the edge pod EIPs instead
# (see docs/experiments/00-test-rig.md); build those after this one is proven.

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.82"
    }
  }
}

provider "aws" {
  region  = var.region
  profile = var.profile

  default_tags {
    tags = {
      lore-bench-experiment = "00-test-rig-fleet"
      lore-bench-run        = var.run_id
    }
  }
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "profile" {
  type    = string
  default = null
}

variable "run_id" {
  description = "Run identifier; tags every node and prefixes results in S3"
  type        = string
  default     = "adhoc"
}

variable "node_count" {
  description = "Number of client nodes. Start small (2-3) to prove the pattern; tier shapes in workload-profiles.md go to 120."
  type        = number
  default     = 3
}

variable "instance_type" {
  description = <<-EOT
    Client node type. Two hard requirements:
      * Graviton3 or newer (c7g/c7gd/m7g/c8g...): the only published aarch64 lore binary is the
        `neoverse-512tvb` build, which SIGILLs on Graviton2 (t4g) — "Illegal instruction (core
        dumped)" on any invocation.
      * A `d` family with NVMe instance store, so the benchmark data path avoids EBS entirely
        (see the volume notes below).
    c7gd.2xlarge gives 8 vCPU — the previous c7g.large capped commit at ~170 MB/s on client CPU
    (BLAKE3 + FastCDC + QUIC), so smaller nodes measure the client, not the server.
  EOT
  type        = string
  default     = "c7gd.2xlarge"
}

variable "instance_type_overrides" {
  description = <<-EOT
    Per-node instance type overrides by index; nodes beyond the list use var.instance_type.
    Experiment 02 uses this for a mixed fleet: node 1 is an 8-vCPU driver (imports and
    S8 are client-CPU-bound, so the driver must not be the bottleneck when measuring the
    server) while storm/drip clients run 2-vCPU shapes (realistic artist workstations).
  EOT
  type        = list(string)
  default     = []
}

variable "root_volume_size_gb" {
  description = <<-EOT
    Root (OS) volume only — the working copy lives on instance store, not here. Kept small so the
    boot-time full-device read that initializes it stays quick.
  EOT
  type        = number
  default     = 30
}

variable "lore_version" {
  description = "Pinned lore release tag for the client CLI (must match the server series)"
  type        = string
  default     = "v0.10.1"
}

variable "lore_cli_s3_uri" {
  description = <<-EOT
    Optional: install the CLI from this S3 object instead of the published release. Required for
    experiments that patch compile-time constants (fragment sizes — the CLI does the chunking, so
    a stock client silently produces stock fragments no matter what the server runs). Build and
    publish with `rig/build-lore-cli.sh <label>`, and use the SAME source tree as the server image.
  EOT
  type        = string
  default     = null
}

data "terraform_remote_state" "backbone" {
  backend = "local"
  config  = { path = "../backbone/terraform.tfstate" }
}

data "terraform_remote_state" "observability" {
  backend = "local"
  config  = { path = "../observability/terraform.tfstate" }
}

data "terraform_remote_state" "datasets" {
  backend = "local"
  config  = { path = "../datasets/terraform.tfstate" }
}

# Canonical Ubuntu 24.04 (arm64). NOT Amazon Linux 2023: the lore release binaries need
# GLIBC 2.39 and AL2023 ships 2.34, so the CLI refuses to run there.
data "aws_ssm_parameter" "ubuntu_2404_arm64" {
  name = "/aws/service/canonical/ubuntu/server/noble/stable/current/arm64/hvm/ebs-gp3/ami-id"
}

locals {
  vpc_id          = data.terraform_remote_state.backbone.outputs.vpc_id
  private_subnets = data.terraform_remote_state.backbone.outputs.private_subnet_ids
  edge_ips        = data.terraform_remote_state.backbone.outputs.edge_pod_private_ips
  write_tier_dns  = data.terraform_remote_state.backbone.outputs.write_tier_dns
  write_tier_ca   = data.terraform_remote_state.backbone.outputs.ca_certificate_pem
  results_bucket  = data.terraform_remote_state.observability.outputs.results_bucket
  datasets_bucket = data.terraform_remote_state.datasets.outputs.datasets_bucket

  # Round-robin roles from the tier composition in workload-profiles.md (artist-heavy).
  roles = ["artist", "artist", "engineer", "artist", "engineer", "ci", "artist", "engineer", "tech-art", "ci"]

  node_types = [
    for i in range(var.node_count) :
    i < length(var.instance_type_overrides) ? var.instance_type_overrides[i] : var.instance_type
  ]
}

resource "aws_security_group" "client" {
  name_prefix = "lore-bench-client-"
  description = "Lore bench client nodes: egress only"
  vpc_id      = local.vpc_id

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_egress_rule" "client_all" {
  security_group_id = aws_security_group.client.id
  description       = "All outbound (Lore to edge pods, NAT for package installs)"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "client" {
  name_prefix        = "lore-bench-client-"
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.client.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "client" {
  statement {
    sid       = "ReadDatasets"
    actions   = ["s3:GetObject", "s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.datasets_bucket}", "arn:aws:s3:::${local.datasets_bucket}/*"]
  }
  statement {
    # GetObject too: storm syncers download the writer's published check file
    # (storm-check-<tag>.json) from the results bucket before the barrier.
    sid       = "WriteResults"
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["arn:aws:s3:::${local.results_bucket}/*"]
  }
}

resource "aws_iam_role_policy" "client" {
  name   = "datasets-and-results"
  role   = aws_iam_role.client.id
  policy = data.aws_iam_policy_document.client.json
}

resource "aws_iam_instance_profile" "client" {
  name_prefix = "lore-bench-client-"
  role        = aws_iam_role.client.name
}

# An instance_type change alone would apply in place (stop/start): the NVMe instance
# store is silently discarded and cloud-init does NOT re-run, leaving /work on the root
# volume. Force fresh instances when a node's DELIBERATE config changes (shape, client
# binary, lore version). Everything else in user_data — notably the edge-pod private
# IPs baked in at boot — is allowed to drift: pods are replaced every few cells, and
# without ignore_changes below any fleet re-apply would replace EVERY node and destroy
# its instance-store working copies (review finding). The per-cell trust refresh
# re-points /etc/hosts + certs on live nodes; only NEW nodes rely on boot-time values.
resource "terraform_data" "node_shape" {
  count = var.node_count
  triggers_replace = [
    local.node_types[count.index],
    var.lore_cli_s3_uri,
    var.lore_version,
  ]
}

resource "aws_instance" "client" {
  count = var.node_count

  ami                    = data.aws_ssm_parameter.ubuntu_2404_arm64.value
  instance_type          = local.node_types[count.index]
  subnet_id              = local.private_subnets[count.index % length(local.private_subnets)]
  vpc_security_group_ids = [aws_security_group.client.id]
  iam_instance_profile   = aws_iam_instance_profile.client.name

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  # Root volume is AMI-derived, i.e. restored from a snapshot, so its blocks lazy-load from S3
  # on first touch. Two mitigations: the data path never touches it (working copies go on
  # instance store), and userdata reads the whole device once at boot to force initialization.
  root_block_device {
    volume_type = "gp3"
    volume_size = var.root_volume_size_gb
    throughput  = 250
    iops        = 6000
    encrypted   = true
  }

  # Replacement policy: user_data drift (stale edge IPs from backbone remote state) is
  # IGNORED on existing nodes — deliberate changes go through terraform_data.node_shape
  # above, which forces a fresh instance + fresh cloud-init. Never stop/start-update a
  # node in place: the instance store dies and cloud-init won't re-run.
  user_data_replace_on_change = false

  lifecycle {
    replace_triggered_by = [terraform_data.node_shape[count.index]]
    ignore_changes       = [user_data]
  }

  user_data = <<-USERDATA
    #!/bin/bash
    set -euxo pipefail
    export DEBIAN_FRONTEND=noninteractive

    apt-get update -q
    apt-get install -y -q curl unzip jq ca-certificates openssl xfsprogs fio

    # --- DNS caching ---
    # Lore opens many parallel connections, and every lookup that misses a local cache rides
    # the VPC resolver, which hard-caps at 1024 packets/sec per ENI (Route 53 Resolver limit).
    # Ubuntu's systemd-resolved caches by default; pin it explicitly so a base-image change
    # can't silently remove it. Verify on a node with: resolvectl statistics
    mkdir -p /etc/systemd/resolved.conf.d
    printf '[Resolve]\nCache=yes\n' > /etc/systemd/resolved.conf.d/lore-bench.conf
    systemctl restart systemd-resolved

    # --- Instance store for the benchmark data path ---
    # Freshly attached instance store has no S3 backing, so no lazy-loaded blocks and no
    # first-touch stalls. This is where every working copy and dataset extraction lives.
    # Idempotent on purpose: the account's AWS-RunPatchBaseline association patches and reboots
    # every new instance a few minutes after launch, so this script may be
    # re-run by rescue-node.sh after an interrupted first boot, with /work already mounted from
    # fstab. Never reformat a mounted or already-formatted device.
    NVME_DEV=$(lsblk -dpno NAME,MODEL | grep -i "Instance Storage" | awk '{print $1}' | head -1)
    if [ -n "$NVME_DEV" ]; then
      mkdir -p /work
      if ! mountpoint -q /work; then
        blkid -t TYPE=xfs "$NVME_DEV" >/dev/null 2>&1 || mkfs.xfs -f "$NVME_DEV"
        mount -o noatime "$NVME_DEV" /work
      fi
      grep -q " /work " /etc/fstab || echo "$NVME_DEV /work xfs noatime,nofail 0 2" >> /etc/fstab
    else
      mkdir -p /work
      echo "WARNING: no instance store found; /work is on the root volume" > /work/NO_INSTANCE_STORE
    fi
    chown ubuntu:ubuntu /work

    # --- Initialize the AMI-derived root volume ---
    # Sequential full read pulls every block from S3 once, so later first-touch reads of OS files
    # and the lore binary can't add snapshot-fetch latency to a measurement.
    ROOT_DEV=$(lsblk -dpno NAME,MODEL | grep -vi "Instance Storage" | awk '{print $1}' | head -1)
    if [ -n "$ROOT_DEV" ]; then
      fio --rw=read --bs=1M --iodepth=32 --ioengine=libaio --direct=1 --name=init \
          --filename="$ROOT_DEV" --readonly --time_based=0 >/var/log/root-init.log 2>&1 || \
        dd if="$ROOT_DEV" of=/dev/null bs=16M status=none || true
      touch /var/log/root-initialized
    fi

    # AWS CLI v2 (arm64)
    curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip -o /tmp/awscli.zip
    unzip -o -q /tmp/awscli.zip -d /tmp   # -o: idempotent re-runs (unzip otherwise prompts and dies on EOF)
    /tmp/aws/install --update   # idempotent: a re-run after the account's patch reboot finds it installed
    rm -rf /tmp/aws /tmp/awscli.zip

    # SSM agent ships as a snap on Canonical AMIs
    snap start amazon-ssm-agent || snap install amazon-ssm-agent --classic || true

    # Lore CLI. Either the pinned release, or a locally built (patched) binary from S3 — the
    # latter is mandatory for fragment-size experiments, since chunking happens client-side.
    # Only the neoverse-512tvb aarch64 asset is published, so we fetch it directly rather than
    # using install.sh (which looks for the generic triple and fails on arm64).
    mkdir -p /etc/lore-bench
    %{if var.lore_cli_s3_uri != null~}
    aws s3 cp "${var.lore_cli_s3_uri}" /usr/local/bin/lore
    chmod 0755 /usr/local/bin/lore
    aws s3 cp "$(dirname "${var.lore_cli_s3_uri}")/build-info.txt" /etc/lore-bench/client-build-info.txt || true
    %{else~}
    curl -fsSL "https://github.com/EpicGames/lore/releases/download/${var.lore_version}/lore-${var.lore_version}-aarch64-unknown-linux-gnu-neoverse-512tvb.tar.gz" -o /tmp/lore.tgz
    mkdir -p /tmp/lorex && tar -xzf /tmp/lore.tgz -C /tmp/lorex
    install -m0755 "$(find /tmp/lorex -type f -name lore | head -1)" /usr/local/bin/lore
    rm -rf /tmp/lorex /tmp/lore.tgz
    %{endif~}
    # Whatever the source, the CLI must actually run before a node is called ready — a binary
    # built on the wrong base fails here (GLIBC) rather than mid-measurement.
    /usr/local/bin/lore --version || { echo "FATAL: lore CLI does not run" >&2; exit 1; }

    # Stable pod names (experiment 02): working-copy remote URLs use edge-N.lore-bench so
    # they survive pod replacement; the per-cell trust refresh re-points these entries.
    sed -i '/lore-bench$/d' /etc/hosts   # idempotent re-runs: drop stale pod-name lines first
    %{for idx, ip in local.edge_ips~}
    echo "${ip} edge-${idx + 1}.lore-bench" >> /etc/hosts
    %{endfor~}

    # Trust bundle: lore REPLACES the system trust store with SSL_CERT_FILE, so it must hold
    # the system CAs plus each edge pod's per-instance self-signed cert.
    mkdir -p /etc/lore-bench
    cat /etc/ssl/certs/ca-certificates.crt > /etc/lore-bench/ca.pem
    # Write-tier CA: small customers run clients straight against the write tier (no edge
    # pods), so every fleet node must be able to test that path too. Base64 keeps the PEM
    # single-line inside this heredoc — a nested multi-line block would defeat <<- stripping.
    echo "${base64encode(local.write_tier_ca)}" | base64 -d >> /etc/lore-bench/ca.pem
    for ip in ${join(" ", local.edge_ips)}; do
      for attempt in 1 2 3 4 5 6 7 8 9 10; do
        if echo | openssl s_client -connect "$ip:41337" 2>/dev/null | openssl x509 -outform PEM >> /etc/lore-bench/ca.pem; then
          break
        fi
        sleep 10
      done
    done

    cat > /etc/profile.d/lore-bench.sh <<PROFILE
    export SSL_CERT_FILE=/etc/lore-bench/ca.pem
    export LORE_BENCH_RESULTS=s3://${local.results_bucket}/${var.run_id}
    export LORE_BENCH_DATASETS=s3://${local.datasets_bucket}
    export LORE_BENCH_ROLE=${local.roles[count.index % length(local.roles)]}
    export LORE_BENCH_NODE=client-${count.index + 1}
    export LORE_BENCH_EDGE_IPS="${join(" ", local.edge_ips)}"
    export LORE_BENCH_WRITE_TIER=${local.write_tier_dns}
    PROFILE
    sed -i 's/^    //' /etc/profile.d/lore-bench.sh

    # /work is the instance store mount created above
    touch /var/log/lore-bench-ready
  USERDATA

  tags = {
    Name            = "lore-bench-client-${count.index + 1}"
    lore-bench-role = local.roles[count.index % length(local.roles)]
  }
}

output "client_instance_ids" {
  value = aws_instance.client[*].id
}

output "client_roles" {
  value = { for i, inst in aws_instance.client : inst.id => local.roles[i % length(local.roles)] }
}

output "edge_pod_private_ips" {
  value = local.edge_ips
}

output "results_prefix" {
  value = "s3://${local.results_bucket}/${var.run_id}/"
}
