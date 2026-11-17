# rig/backbone — the shared test-rig deployment

Wrapper around the CGDT Lore module per [`docs/experiments/00-test-rig.md`](../../docs/experiments/00-test-rig.md):
write tier (ECS on EC2, private subnets) + S3/DynamoDB backend, plus edge pods in **public
subnets with EIPs** (patched module copy in [`../modules/edge-pod`](../modules/edge-pod) adds the
EIP to the TLS cert SAN), plus the VPC Block Public Access exclusion this account requires.

**Phase 1**: `auth_mode = "none"`, exposure gated by `allowed_ingress_cidrs` only.
**Phase 2** (separate change): external auth via the self-hosted JWKS rig.

## Running (on the orchestrator)

This directory is synced to `/lore-bench/rig/backbone` on the orchestration host and run
there with the instance role (no profile). The module is the patched copy in `../modules/lore`
(see its README).

```bash
cd /lore-bench/rig/backbone
cp terraform.tfvars.example terraform.tfvars   # fill in image URI + CIDRs
terraform init
terraform plan -out backbone.tfplan
terraform apply backbone.tfplan
```

Teardown when idle: `terraform destroy` (state stays on the orchestrator, out of git).

## Notes

- `terraform.tfvars` is gitignored — CIDRs and account-specific URIs never get committed.
- The provider lock file is gitignored because init happens per-machine (arm64 orchestrator
  vs local); pin provider versions in `versions.tf` instead.
- Edge pod count defaults to 2 (one per public subnet/AZ).
