## Assumptions (and why)

| Assumption | Why |
| --- | --- |
| Monorepo: `apps/backend`, `apps/frontend` | The prompt does not give a tree. Paths are easy to change. Workflows `paths:` filter so a CSS change does not redeploy the API. |
| **OIDC to AWS, not `AWS_ACCESS_KEY_ID` in GitHub secrets** | Long-lived keys in Actions are how these pipelines get pwned. Role trust: `token.actions.githubusercontent.com`, bound to this repo and `environment`. |
| Staging deploys on `main`; production deploys only after a **GitHub Environment** approval | “Production ready” includes a human gate and a separate IAM role (`arn:aws:iam::ACCOUNT:role/gha-deploy-prod`). |
| Backend is a **systemd unit on EC2 behind an ALB**, deployed with **CodeDeploy** (in-place, ALB traffic shifting) | Raw `scp` + `ssh` from Actions works until someone leaves port 22 open to the world. CodeDeploy gives appspec hooks, drain, and rollback. The workflow still **uploads a bundle to S3** so you can see every artifact. |
| Frontend is hashed assets + `index.html`; CloudFront in front of S3 | Uploading `index.html` **after** hashed JS avoids clients fetching a new HTML that points at objects not yet in S3. |
| Node 20, `npm ci`, unit tests must pass | If there is no test script, `npm test` should fail closed once the app exists. Until then the workflow shows the step; a real repo must not `|| true`. |
| `CODEDEPLOY_APP`, `S3_BUCKET`, `CLOUDFRONT_DISTRIBUTION_ID` live as **GitHub Environment variables**, not hard-coded | Same workflow file, different accounts/buckets per env. |
| No Kubernetes, no Elastic Beanstalk, no “just kubectl apply from main” | Out of scope for the prompt (EC2 + S3). |
| `ap-southeast-1` as default `AWS_REGION` | Change per environment variable. |
| Protected branches: no deploy workflow_dispatch to prod without environment | Stops a compromised PR from using `pull_request_target` tricks; these workflows do **not** run deploy on `pull_request`. |

Deliberately **not** assumed: a real test suite, golden AMIs, or that EC2 has a public IP.

## What “production ready” means here

1. **PRs never deploy.** `pull_request` → lint/test only (`ci.yml`).
2. **OIDC, least-privilege roles**, separate staging/prod.
3. **Immutable artifacts**: backend zip named with `github.sha`; frontend `dist/` uploaded as that SHA so you can roll back by redeploying an old SHA.
4. **Concurrency**: one deploy per environment (`cancel-in-progress: false` for prod so we do not cancel a half-finished CodeDeploy).
5. **Health / rollback**: CodeDeploy `AfterAllowTraffic` hits `GET /health` on the ALB. Failed deploy → automatic rollback (CodeDeploy config, not a markdown wish).
6. **Approvals** on the `production` environment.
7. **No `--no-verify` culture**: `npm ci` + `npm test` + a backend image/zip provenance (`actions/attest-build-provenance` is optional; I left it out to keep IAM/attest setup from blocking the exercise).
8. **Secrets not in logs**: `aws` CLI, no `echo` of tokens.
9. **Least blast radius**: path filters; frontend `--delete` only inside the asset prefix, not a second product sharing the bucket.

## How the pipelines work

```text
PR / branch ── ci.yml (test both apps if touched)
main ── backend.yml ── test ── zip (sha) ── S3 ── CodeDeploy ── ALB health
main ── frontend.yml ── test ── build ── S3 sync hashed files ── sync index.html ── CF invalidation
production ── same jobs, environment: production (reviewer) ── different role/bucket/app
```

### Backend (`backend.yml`)

- Checkout, Node, `npm ci`, `npm test` in `apps/backend`.
- Pack `appspec.yml` + `scripts/` + app into `backend-${SHA}.zip`.
- `configure-aws-credentials` (OIDC).
- `aws s3 cp` the zip to `s3://$DEPLOY_BUCKET/backend/$SHA.zip`.
- `aws deploy create-deployment` with that revision; `aws deploy wait`.
- On failure, the job fails; CodeDeploy rolls back the ASG/instances according to the deployment group (this is configured in AWS, referenced not reinvented in YAML).

`appspec.yml` and hook scripts in `src/problem4/apps/backend/` are what CodeDeploy would execute: stop unit, install, start, `curl -f http://127.0.0.1:8080/health`.

### Frontend (`frontend.yml`)

- `npm ci` + `npm test` + `npm run build`.
- Sync `dist/assets/` first (`Cache-Control: max-age=31536000,immutable`).
- Sync `index.html` and others with `max-age=60`.
- Invalidate `/index.html` and `/` only — not `/*` (that is a latency and cost footgun).

### What I left out (on purpose)

| Omitted | Trade-off |
| --- | --- |
| Blue/green **with two ASGs** or Launch Templates fully defined in Terraform | Would be the real backend story; YAML cannot create the ALB. I describe CodeDeploy + ALB instead of fake `ssh ubuntu@`. |
| Canary (10% traffic) | Needs weighted target groups / CodeDeploy canary config in AWS. Staging can stay all-at-once. |
| Database migrations as a gated job | Order of migrate vs. binary is product-specific; a wrong default wipes people. Call it out: **expand/contract migrations in a separate workflow**. |
| `pull_request` deploy previews | Extra S3 prefix + auth; nice, not required to ship twice. |
| Containerizing the API onto ECS | Prompt said EC2. |
| Slack/PagerDuty | Wire `slackapi` after the company has a webhook. |
| Cosign / npm provenance | Worth it; needs keys and a policy people will actually verify. |
| Matrix of Node versions | One version in prod; test that. |
| Self-hosted runners | Only if OIDC + egress to AWS is blocked; they become another fleet to patch. |

## What you must create in AWS / GitHub before this runs

1. GitHub environments `staging` and `production` (prod: required reviewers).
2. IAM OIDC provider + roles with trust on `repo:ORG/REPO:environment:staging` (and prod).
3. S3 artifact bucket, CodeDeploy app + deployment group (ASG + ALB target group).
4. CloudFront distribution; S3 bucket with OAC (not public `s3:PutObject` from the world).
5. Replace `ACCOUNT` and env vars in the workflow `env:` block.

Until those exist, Actions will fail at `configure-aws-credentials` or `aws deploy` — that is honest. The jobs are not stubbed with `echo deploy`.
