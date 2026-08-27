## 1. What I would refuse to ship

These are not “phase 2”:

1. **Public matching engine, Redis, Aurora, MSK, or SSH.** No public IP, no security group `0.0.0.0/0` to 5432/6379/9092/22. Order entry only through the API in private subnets.
2. **Long-lived AWS keys on ECS tasks or in GitHub.** Task roles + OIDC (Problem 4).
3. **Unencrypted volumes or MSK without encryption in transit.** KMS CMKs for Aurora, Redis, MSK, S3 audit bucket.
4. **Trade/fill path without an append-only audit trail** (journal + MSK + S3 object lock or WORM-style bucket). This is a financial system; “we log to CloudWatch sometimes” is not enough.
5. **Admin APIs on the public ALB** (force-cancel, credit balance, KYC override). Separate listener, VPN/SSM, or private ALB + SSO.
6. **Customer funds movement (withdrawals) without a second channel** (allow-list, delay, step-up auth). I would ship spot trading without withdrawals before I would ship withdrawals with email-only confirmation.

If a launch date fights this list, the date moves.

## 2. Updated architecture (security changes marked)

`[+]` added vs Problem 1. `[~]` changed. `[ok]` kept, risk accepted.

```text
                         Route 53 (DNSSEC [+])
                              |
                    CloudFront + WAF [+] + Shield Standard [ok]
                    |                              |
            S3 OAC only [+]                 ALB HTTPS (TLS1.2+)
            (no public bucket)                     |
                                      AWS WAF on ALB too [+]
                                      (defense in depth; CF can be bypassed
                                       if someone finds the ALB DNS)
                                               |
                                    public subnets: ALB only [~]
                                    private subnets: ECS API/WS [~]
                                    isolated subnets: Aurora, Redis, MSK [+]
                                               |
                                    VPC endpoints [+]
                                    (S3, ECR, Logs, STS, Secrets, KMS)
                                               |
                         NLB internal [+]  →  matching (no ingress SG from 0.0.0.0/0)
                                               |
                    Cognito [~]  Secrets Manager [+]  KMS [+]
                    GuardDuty / CloudTrail / Config [+]
                    AWS Backup + S3 Object Lock on audit [+]
```

Network path for an order: **browser → CloudFront → ALB (TLS) → ECS (JWT) → Redis (auth + TLS) → internal NLB → matching**. Matching never sees the public internet.

## 3. Priority order (what I secure first)

### P0 — identity, isolation, money path

| Change | Protects against | Why first |
| --- | --- | --- |
| Three-tier subnets + SGs: ALB→ECS:443/3000, ECS→Redis 6379, ECS→Aurora 5432, ECS→NLB, **no ECS→world except VPC endpoints** | Direct-to-data-store attacks, ransomware scanning | Default AWS VPC is too flat |
| Aurora/Redis/MSK **not** in public subnets; `PubliclyAccessible=false` | The most common “we got pwned” RDS headline | Cheap, non-negotiable |
| Cognito (or IdP) JWT; **authorization in the API** (user can only touch their account); matching trusts **API service identity** (mTLS or signed token with engine audience), not the user’s JWT | Confused deputy: forged user JWT on the matching port | Matching must not be a second public API |
| Secrets Manager + rotation; IAM `GetSecretValue` on the task role only | Creds in images/env in the console | |
| KMS encryption at rest; Redis `transit_encryption_enabled`; Aurora `rds.force_ssl` | Passive tap, snapshot theft | TLS to Redis costs microseconds, not 100 ms |
| CloudTrail org trail → S3 (Object Lock) + CloudWatch; **no console without IAM Identity Center** | Undeniable admin actions | Forensics after a bad deploy |

### P1 — edge and application abuse

| Change | Protects against |
| --- | --- |
| WAF on CloudFront: AWS managed core + known bad inputs; **rate limit per IP** on `/api/orders` (token bucket in Redis still required — WAF is coarse) | Layer-7 floods, obvious SQLi/XSS noise |
| WAF on ALB with **IP allowlist empty** but matching CF custom header secret (or prefix list) so origin is not a cheap bypass | Skipping CloudFront/WAF |
| Shield Standard (free). Shield Advanced **deferred** (cost vs 500 rps) unless we have a business-driven DDoS story | Volumetric; Standard covers a lot for this size |
| Strict security headers on CloudFront/S3 SPA: CSP, HSTS, `frame-ancestors 'none'` | XSS, clickjacking of the trading UI |
| S3 Block Public Access + OAC; no `s3:GetObject` for `Principal: *` | Accidental public dumps of sourcemaps / env in the SPA |
| Per-user and per-IP Redis rate limits **inside** the API (WAF does not know `sub` of the JWT) | Credential stuffing, order spam |

### P2 — detection and supply chain

| Change | Protects against |
| --- | --- |
| GuardDuty, Security Hub, Inspector on ECR images | Malware, known CVEs in node base images |
| ECS: readonly root FS, drop Linux caps, not privileged, secrets not in env dump in CI logs | Container breakout blast radius |
| Private ECR; image digest pins in task def, not `:latest` | Tag mutability |
| VPC Flow Logs (rejected traffic) on the isolated subnets | East-west probing |
| Macie **deferred** until we store documents (KYC images). If KYC is in S3, Macie + bucket policy in the same PR as the bucket | PII sprawl |

## 4. Latency vs security (explicit)

p99 < 100 ms means I **will not** put on the order-ack path:

- Lambda authorizers at API Gateway (we already rejected API Gateway)
- Synchronous call to a third-party WAF API
- Per-request KMS `Decrypt` (cache data keys)
- GuardDuty (async by design — fine)

I **will** keep on path: JWT local verify, Redis TLS, SG, WAF (inline, typically < 2 ms).

## 5. What I left out, and accepted risk

| Left out | Trade-off |
| --- | --- |
| **mTLS everywhere** (service mesh) | At 4–6 tasks, mesh is ops weight. I would do **mTLS only API↔matching** (NLB + TLS or Envoy sidecar on those two). REST ECS between AZ without mesh: SG + IAM is the accepted risk. |
| **Shield Advanced + 24/7 SRT** | Price vs 500 rps hobby-to-startup traffic. Revisit after a real DDoS or a listing event. |
| **Dedicated HSM / CloudHSM for the matching journal** | KMS + local disk encryption is enough until a regulator says otherwise. I would need the compliance mapping (which I do not have). |
| **Customer-managed devices / step-up for every order** | Kills UX and HFT-ish users. Step-up for **withdrawals and API key create** only. |
| **Multi-region active-active** | Integrity of the book > a regional outage. Accepted: regional blast radius. |
| **Runtime WAF rules written by a vendor SIEM on day one** | Unmanaged rules become outage. Start with AWS managed + rate limit; tune from logs. |
| **EKS network policies / Istio** | We are on ECS. |
| **Bug bounty** | Process, not architecture; I would still want one before marketing “Binance-like.” |
| **Full PCI** if we never store PAN | If we add fiat cards, this design is wrong; that is a different system. |

Accepted residual: a **stolen valid user JWT** can place orders until expiry. Mitigation: short TTL, refresh rotation, device binding later — not blocking launch.

## 6. Facts I do not have

| Need | How I would get it | Meanwhile |
| --- | --- | --- |
| Jurisdiction / license (MAS, etc.) | Legal | Design as if audit logs are evidence |
| Whether we custody assets | Product | Assume **yes** → withdrawal controls are P0 |
| KYC document storage | Product | No KYC bucket until there is a policy |
| Threat model workshop output | 1 day with eng + security | STRIDE above is the stand-in |
| Existing org SCPs / landing zone | Platform team | Assume a single account; **I would split prod/log archive accounts** as soon as there is an org |

## 7. What changed in the Problem 1 service list

- Added: WAF (CF + ALB), isolated subnets, VPC endpoints, KMS CMKs, CloudTrail, GuardDuty, Inspector, Identity Center, S3 Object Lock audit bucket, origin-verify header, mTLS or signed service tokens to matching, ALB access logs.
- Changed: Cognito is not just “login”; it is the only public identity. S3 is private + OAC. ALB is in public subnets; **nothing else is**.
- Unchanged on purpose: MSK + journal as source of truth; single-region matching; Fargate for stateless API.

That is the castle: the walls are SGs and IAM, the moat is “matching is not on the internet,” and the thing I will not pretend is solved is a determined insider with `iam:*` — that is org SCPs and dual control, not another AWS product icon.
