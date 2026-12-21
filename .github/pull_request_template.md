## Summary
<!-- Briefly describe what this PR changes and why -->

## Category
- [ ] Infrastructure (`template.yaml` / `params/`)
- [ ] Automation (`scripts/lifecycle.ps1` / `scripts/lifecycle.sh`)
- [ ] Dashboard UI (`site/`)
- [ ] CI/CD or Documentation (`.github/` / `README.md` / `docs/`)

## Verification Checklist
- [ ] `cfn-lint` passes against both `params/dev-v1.json` and `params/dev-v2.json`
- [ ] Template and script changes tested end-to-end (`validate` -> `deploy` -> `update` -> `teardown`)
- [ ] `site/config.json` and AWS credentials are **not** committed
- [ ] Clean teardown confirmed (zero leftover AWS resources)