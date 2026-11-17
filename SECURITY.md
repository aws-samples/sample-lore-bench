## Overview

This project is maintained by members of the AWS for Games technical community within AWS (i.e. Solutions Architects, Technical Account Managers, Software Engineers) who support the gaming industry. It is a **sample**: a benchmarking rig and set of experiment designs for running [Lore](https://github.com/EpicGames/lore) on AWS, published so studios can reproduce our measurements against their own deployments. Design decisions and tradeoffs made throughout this project reflect our experiences working with game studios to build and maintain their development infrastructure and tools in the cloud. We encourage contributions from the community via Pull Requests, which are manually reviewed and tested by the core maintainers of the project before they are merged.

The rig deploys real infrastructure into an AWS account you control. Review the security notes in the [README](README.md) before deploying: no security group opens ingress to `0.0.0.0/0` (one Amazon CloudFront endpoint is public: it serves a JWKS file), secrets live in AWS Secrets Manager rather than in code, and no account identifiers or `*.tfvars` files are committed.

## Reporting a vulnerability

If you discover a potential security issue in this project, we ask that you notify AWS/Amazon Security via our [vulnerability reporting page](http://aws.amazon.com/security/vulnerability-reporting/) or directly via email to <aws-security@amazon.com>.

Please do **not** create a public GitHub issue.
