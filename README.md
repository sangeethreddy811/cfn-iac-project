# Project 09 — Infrastructure-as-Code (IaC) with AWS CloudFormation

![Validate IaC & Dashboard](https://github.com/sangeethreddy811/cfn-iac-project/actions/workflows/validate.yml/badge.svg)

Declarative, repeatable AWS infrastructure defined in **one parameterized CloudFormation template** (`template.yaml`) with automated Change Set updates, CloudFormation Drift Detection, cross-platform CLI scripts (PowerShell & Bash), GitHub Actions CI validation, and a live S3-hosted **Cloud Console Verification Dashboard**.

---

## Architecture Overview

```mermaid
flowchart TB
    Dev["Developer / CLI<br/>lifecycle.ps1 · lifecycle.sh"] --> CFN["AWS CloudFormation Stack<br/>template.yaml + params/dev-v1|v2.json"]

    subgraph Public["Public Zone · HTTP Read Only"]
        SB["SiteBucket (AWS::S3::Bucket)<br/>Static Dashboard (index.html / error.html)"]
        SBP["SiteBucketPolicy<br/>Allow s3:GetObject on SiteBucket/*"]
        SBP -.-> SB
    end

    subgraph Private["Private Zone · Locked & Cost-Capped"]
        DB["DataBucket (AWS::S3::Bucket)<br/>AES-256 · All Public Access Blocked<br/>Lifecycle Expiry: 7d -> 3d (<5 GB)"]
        DDB["ItemsTable (AWS::DynamoDB::Table)<br/>PAY_PER_REQUEST · PK: pk<br/>TTL: Off -> expires_at (v2)"]
    end

    CFN --> SB
    CFN --> SBP
    CFN --> DB
    CFN --> DDB
    Dev -. "verify / drift -> config.json" .-> SB
```

---

## Objectives-to-Evidence Mapping

| # | Objective | Implementation | Verified Result |
|---|---|---|---|
| 1 | Define core AWS resources in CloudFormation | Single `template.yaml` provisioning `DataBucket` (S3) + `ItemsTable` (DynamoDB) + conditional `SiteBucket` & `SiteBucketPolicy` | `CREATE_COMPLETE` in `ap-southeast-2` |
| 2 | Use reusable parameters & outputs | 6 validated parameters (`ProjectName`, `EnvName`, `ConfigVersion`, `ExpirationDays`, `EnableTtl`, `EnablePublicSite`) + 10 outputs & exports | Parameterized via `params/dev-v1.json` & `params/dev-v2.json` |
| 3 | Validate template before deployment | `aws cloudformation validate-template` + `cfn-lint` locally and in GitHub Actions CI | Exit code `0` for both v1 & v2 |
| 4 | Deploy stack & verify live resources | Automated `deploy` + `verify` smoke tests (S3 Put, DynamoDB Put/Get, HTTP 200 public site, HTTP 403 private bucket) | All 5 checks green on live dashboard |
| 5 | Apply configuration update cleanly | Explicit CloudFormation Change Set (`create-change-set` -> preview table -> `execute-change-set`) | `DataBucket` (7d -> 3d) & `ItemsTable` (TTL On), `Replacement: False` |
| 6 | Delete stack for clean teardown | Empties both S3 buckets, waits for `DELETE_COMPLETE`, verifies Not Found across stack/buckets/table | Zero leftover resources · `$0.00` idle cost |

---

## Repository Structure

```text
cfn-iac-project/
├── .github/
│   ├── workflows/validate.yml      # Zero-credential CI: cfn-lint, JSON, Bash, PowerShell, JS checks
│   └── pull_request_template.md    # Team PR verification checklist
├── docs/
│   └── evidence/                   # 8 screenshots covering validate, deploy, update, drift & teardown
├── params/
│   ├── dev-v1.json                 # Initial deploy: ExpirationDays=7, EnableTtl=false
│   └── dev-v2.json                 # In-place update: ExpirationDays=3, EnableTtl=true
├── scripts/
│   ├── lifecycle.ps1               # Native Windows PowerShell lifecycle CLI
│   └── lifecycle.sh                # Linux / macOS / Git Bash lifecycle CLI
├── site/
│   ├── index.html                  # Cloud Console Verification Dashboard (Dark/Light + Offline Preview)
│   ├── style.css                   # Responsive console styles + print support
│   ├── app.js                      # Live config.json loader, interactive SVG/YAML sync, copy & Console links
│   └── error.html                  # Matching S3 404 page
├── .cfnlintrc.yaml                 # cfn-lint region & template configuration
├── .gitignore                      # Excludes generated site/config.json & credentials
├── template.yaml                   # Unified CloudFormation template
└── README.md
```

---

## Quickstart

### Prerequisites
- **AWS CLI v2** authenticated (`aws login --region ap-southeast-2` or configured profile)
- **Python 3.10+** and **`cfn-lint`** (`pip install cfn-lint`)
- Account-level S3 Block Public Access must allow public bucket policies for `SiteBucketPolicy` *(or set `"EnablePublicSite": "false"` in `params/*.json` to deploy private resources only)*.

### Windows PowerShell
```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\lifecycle.ps1 validate
powershell -ExecutionPolicy Bypass -File .\scripts\lifecycle.ps1 deploy
powershell -ExecutionPolicy Bypass -File .\scripts\lifecycle.ps1 verify
powershell -ExecutionPolicy Bypass -File .\scripts\lifecycle.ps1 update
powershell -ExecutionPolicy Bypass -File .\scripts\lifecycle.ps1 drift
powershell -ExecutionPolicy Bypass -File .\scripts\lifecycle.ps1 teardown
```

### Linux / macOS / Git Bash
```bash
chmod +x scripts/lifecycle.sh
./scripts/lifecycle.sh validate
./scripts/lifecycle.sh deploy
./scripts/lifecycle.sh verify
./scripts/lifecycle.sh update
./scripts/lifecycle.sh drift
./scripts/lifecycle.sh teardown
```

> **Offline Dashboard Preview:** Run `python -m http.server 8080 --directory site` and open `http://localhost:8080`. When `config.json` is absent, the dashboard automatically launches in **Local Preview Mode** with a live v1/v2 toggle.

---

## v1 -> v2 Change Set Summary

Running `update` previews and applies `params/dev-v2.json` via a CloudFormation Change Set:

| Logical ID | Resource Type | Action | Replacement | Change Applied |
|---|---|---|---|---|
| `DataBucket` | `AWS::S3::Bucket` | `Modify` | `False` | Lifecycle expiration tightened from `7` -> `3` days |
| `ItemsTable` | `AWS::DynamoDB::Table` | `Modify` | `False` | DynamoDB TTL enabled on attribute `expires_at` |

Both updates execute **in place** with zero resource recreation and zero data loss.

---

## Security & Cost Guardrails

- **Strict Public/Private Separation:** `DataBucket` enforces SSE-S3 (`AES256`) and all four S3 Public Access Block flags (verified with an automated HTTP `403` probe). Only `SiteBucket` allows public read-only `s3:GetObject`.
- **Lifecycle-Capped Storage:** Objects in `DataBucket` expire automatically after 7 days (v1) / 3 days (v2), and incomplete multipart uploads abort after 1 day—keeping usage well under 5 GB.
- **Zero Idle Cost:** `ItemsTable` runs in `PAY_PER_REQUEST` mode, no always-on compute is provisioned, and `DeletionPolicy: Delete` + automated bucket emptying guarantee clean teardown.
- **Drift Detection:** The `drift` command detects unauthorized manual console edits via `detect-stack-drift` and surfaces `IN_SYNC` / `DRIFTED` directly on the dashboard.

---

## Captured Evidence (`docs/evidence/`)

| Step | Evidence File | What It Verifies |
|---|---|---|
| 1 | [`01-validate.png`](docs/evidence/01-validate.png) | AWS `validate-template`, `cfn-lint` (v1 & v2), `deploy` outputs, and v1 `verify` smoke tests |
| 2 | [`02-stack-v1-console.png`](docs/evidence/02-stack-v1-console.png) | AWS CloudFormation Console showing `iac-demo-stack` at `CREATE_COMPLETE` |
| 3 | [`03-s3-buckets-console.png`](docs/evidence/03-s3-buckets-console.png) | AWS S3 Console confirming both provisioned buckets (`DataBucket` and `SiteBucket`) |
| 4 | [`04-changeset-update.png`](docs/evidence/04-changeset-update.png) | Change Set preview (`Modify`, `Replacement: False`), `UPDATE_COMPLETE`, and v2 `verify` |
| 5 | [`05-dashboard-v2-live.png`](docs/evidence/05-dashboard-v2-live.png) | Live S3 dashboard after v2 update (`3d` expiry, TTL On, `403 Locked`) |
| 6 | [`06-dashboard-v2-in-sync.png`](docs/evidence/06-dashboard-v2-in-sync.png) | Live S3 dashboard with all 5 verification checks green including `CloudFormation Drift: IN_SYNC` |
| 7 | [`07-drift-and-teardown-cli.png`](docs/evidence/07-drift-and-teardown-cli.png) | PowerShell CLI Drift Detection table (`IN_SYNC`) and stack teardown emptying both S3 buckets |
| 8 | [`08-teardown-verified.png`](docs/evidence/08-teardown-verified.png) | Clean teardown verification confirming zero active CloudFormation stacks remaining |

---

## Team & Contributions (Team of 4)

| Member | GitHub | Role & Area of Ownership |
|---|---|---|
| **G Sangeeth Reddy** | `@sangeethreddy811` | IaC Architecture (`template.yaml`, `params/*.json`, Conditions & Guardrails) |
| **Teammate 2** | `@username2` | Automation & Verification (`scripts/lifecycle.ps1`, `lifecycle.sh`, Change Sets, Drift) |
| **Teammate 3** | `@username3` | Cloud Console Dashboard (`site/index.html`, `style.css`, `app.js`, SVG Inspector) |
| **Teammate 4** | `@username4` | CI/CD, Testing & Documentation (`.github/workflows/validate.yml`, `README.md`, Evidence) |

---

## 5-Minute Live Presentation Script

1. **Repository & Architecture (45s):** Open GitHub to highlight the green CI badge, Mermaid architecture diagram, and single parameterized `template.yaml`.
2. **Validate & Deploy (60s):** Run `lifecycle.ps1 validate` and `deploy`, explaining why `DataBucket` (private/encrypted/capped) is separated from `SiteBucket` (public read-only).
3. **Live Dashboard & Verification (60s):** Run `verify`, open the S3 `WebsiteURL`, show the 5 green checks (`HTTP 200`, `HTTP 403 Blocked`, DynamoDB `PASSED`), click the SVG nodes to sync YAML lines, and jump into the AWS Console via **Console ↗**.
4. **In-Place Change Set & Drift (75s):** Run `update`, pause on the Change Set table (`Action: Modify`, `Replacement: False`), refresh the dashboard to show `v2` (`3d`, TTL On), then run `drift` to show `IN_SYNC`.
5. **Clean Teardown (60s):** Run `teardown`, confirm `DELETE_COMPLETE` and Not Found checks, emphasizing cost control and repeatability.