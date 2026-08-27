## 1. Overview

```text
                         Route 53
                             |
                     CloudFront + WAF
                    /                \
           S3 (SPA + assets)     ALB (HTTPS, /api, /ws)
                                        |
                         +--------------+--------------+
                         |              |              |
                    ECS API        ECS WS         NLB (internal)
                    (REST)         (market        |
                                    data)     Matching engine
                                                  (EC2, per-symbol)
                         |              |              |
                         +------+-------+------+-------+
                                |              |
                     Aurora PostgreSQL    ElastiCache Redis
                     (Multi-AZ)           (cluster mode)
                                |
                    MSK (order/fill/market events)
                    S3 (audit, snapshots, cold ticks)
```

| Layer | AWS service | Role |
| --- | --- | --- |
| DNS | Route 53 | Latency-based records to CloudFront; health checks on the origin failover alias |
| Edge | CloudFront | SPA + static assets; cache public tickers (`Cache-Control` + cache key = path only); TLS termination at the edge |
| Edge | AWS WAF | Rate limits, known-bad bots, geo/IP blocks (details in Problem 5) |
| Web | S3 | Immutable hashed SPA objects; origin for CloudFront |
| Ingress | ALB | Path routing `/api/*` → REST, `/ws` → WebSocket target group; stickiness **off** for REST |
| Compute | ECS Fargate | Stateless REST and WebSocket services, 3 AZs, auto scaling on ALB `RequestCountPerTarget` and CPU |
| Matching | ECS on EC2 (or ASG of `c7g`/`r7g`) | In-memory order books, **one active writer per symbol**; EBS gp3 journal |
| Cache | ElastiCache Redis (cluster, Multi-AZ) | Sessions, rate-limit counters, last-trade / best-bid-ask, idempotency keys |
| OLTP | Aurora PostgreSQL Multi-AZ | Accounts, balances, fills, KYC pointers; writer in one AZ, readers for history |
| Stream | Amazon MSK | Durable fan-out: fills → ledger, market data → WS, risk → consumers |
| Async | SQS + EventBridge | Email, withdrawals (manual review), non-hot-path work |
| Auth | Amazon Cognito | JWT for REST; short-lived tokens; API validates locally (JWKS cached) |
| Secrets | Secrets Manager | DB creds, Redis AUTH; rotated; injected via ECS task IAM |
| Observability | CloudWatch + X-Ray + OpenTelemetry | Traces, p99 latency, error rate, matching lag; alarms to SNS / PagerDuty |
| IaC | Terraform | All of the above; no console snowflakes |

At 500 rps this is deliberately **small**. Two Fargate tasks per service already have headroom. The matching engine is the part that does not belong on generic “just add tasks” compute.

## 2. Why each service (and what I rejected)

### Edge and API

**CloudFront + S3 for the SPA** — cheapest global static hosting, origin shield, HTTP/2. **Rejected:** serving the SPA from the ALB/ECS (wastes compute, worse cache, more blast radius).

**ALB in front of ECS, not API Gateway** — 500 rps with p99 < 100 ms including auth and a Redis round-trip is tight if you add API Gateway + Lambda cold starts. ALB is a few milliseconds, supports WebSockets, and has cheap LCU pricing at this volume. **Rejected:** API Gateway HTTP APIs (extra hop, 29 s integration timeout is fine but p99 budget is not); Lambda for order entry (tail latency, connection reuse to Redis/Aurora is painful). **Would revisit API Gateway** for public, cacheable market-data GETs if we wanted per-key quotas without putting that in the app.

**ECS Fargate for REST/WS** — no patching, per-task IAM, enough CPU for JSON + JWT + a couple of network calls. **Rejected:** EKS at this size (control-plane cost and ops for ~4–6 tasks); Elastic Beanstalk (less control over drain/deploy).

### Matching engine

This is the Binance-shaped part. Matching is **stateful, latency-sensitive, and not horizontally scalable per symbol**.

- Run **one primary process per symbol (or symbol shard)** on ECS **EC2 capacity providers** with memory-optimized / compute-optimized Graviton (`c7g.xlarge` is already overkill for 500 rps globally).
- Persist an append-only log to **local nvme or gp3**, ship the same events to **MSK** for consumers.
- Failover: hot standby in a second AZ consuming the journal (or MSK) and not accepting orders until the primary’s lock in DynamoDB (or Redis Redlock-style, with full awareness of Redis fencing limits — DynamoDB conditional write is the lock I would ship).

**Rejected:** putting the book in DynamoDB/Aurora on the hot path (p99 will not hold); Lambda; multi-writer matching; Kinesis instead of MSK (weaker consumer groups / compaction story for this use; MSK is closer to the “replay the book” model).

**SQS is not the matching bus.** It is for withdrawals, notifications, and other work that can wait 100s of ms.

### Data stores

**Aurora PostgreSQL Multi-AZ** — balances and fills need transactions, relational constraints, and point-in-time recovery. Writer handles commits of fills (async from matching via a small, idempotent applier). Readers serve `/orders` history. **Rejected:** DynamoDB as the ledger of record (possible, but financial joins, reporting, and auditors are worse); Aurora Serverless v2 (scale-to-zero and scale events hurt p99). **Alternative I would accept:** Aurora with RDS Proxy if we outgrow ECS connection hygiene.

**ElastiCache Redis cluster mode** — sub-millisecond reads for BBO and rate limits. **Rejected:** MemoryDB unless we need Redis as source of truth (we do not); DynamoDB DAX (another hop, worse fit for sorted sets).

**MSK** — durable, ordered partitions keyed by `symbol` so fills and market-data consumers stay aligned. **Rejected:** Kinesis Data Streams (cheaper at tiny volume, weaker replay/compaction); EventBridge on the hot path (no ordering).

### Latency budget (p99 < 100 ms)

Target for `POST /api/orders` **ack** (accepted/rejected by matching, not “settled in the bank”):

| Step | Budget |
| --- | --- |
| CloudFront → ALB (same region origin, cache miss) | ~5–15 ms |
| JWT validate (local JWKS) | < 1 ms |
| Redis idempotency + rate limit | 1–3 ms |
| Network to matching (same VPC, NLB or service connect) | 1–2 ms |
| Match + journal fsync (or group commit) | 5–20 ms |
| Enqueue fill to MSK (async after ack if we accept “ack then persist consumers”) | not on ack path |
| Remaining slack | ~50 ms for GC, AZ jitter, retries |

**Ack-before-MSK** is a product decision: I would **ack after local journal fsync**, then publish to MSK. I would **not** wait for Aurora on the order-ack path. The ledger applier is idempotent on `(engine_seq, symbol)`.

Public `GET /api/ticker` is served from Redis via the API, or from CloudFront with 100–500 ms TTL if the product accepts slightly stale prints. That is how you keep p99 down when browsers poll.

Cognito is **not** on the request path after login. Token issue is allowed to be slower.

## 3. High availability

- **3 AZs** in `ap-southeast-1` (or the user’s primary region). No dual-region active-active matching — clock and book divergence is worse than a regional outage at this stage.
- **ALB + ECS**: `minimumHealthyPercent` 100, `maximumPercent` 200, connection draining. Tasks in private subnets.
- **Aurora**: Multi-AZ writer failover (~30–60 s). During failover, order **acks still succeed** if matching and Redis are up; history reads degrade. That is an explicit trade: trading > statement pages.
- **Redis**: automatic failover; API fails **closed** on rate-limit Redis errors (reject orders) and **open** on cache-miss for tickers (hit a tiny in-process cache).
- **Matching**: per-symbol lock in DynamoDB; standby in another AZ. RPO for a symbol is “last fsynced journal record”. RTO: tens of seconds, not zero. **I will not pretend multi-AZ active-active matching.**
- **MSK**: 3 AZ brokers, `min.insync.replicas=2`, producer `acks=all` for fills.
- **Backups**: Aurora PITR 7–35 days; matching snapshots to S3 every N minutes as a disaster recovery aid, not the hot path.

## 4. Cost (this size)

500 rps sustained is ~1.8M requests/hour. Realistic trading traffic is spiky, so I size for **peak 500 rps**, not 24×7 peak.

Rough monthly order of magnitude (ap-southeast-1, on-demand, not a quote):

- CloudFront + S3: tens of dollars
- ALB + ~4× Fargate (0.5–1 vCPU): low hundreds
- 2× `c7g.xlarge` matching (primary + standby): a few hundred
- Aurora `r6g.large` Multi-AZ + storage: several hundred
- Redis `cache.r6g.large` with replica: a few hundred
- MSK small 3-broker: a few hundred
- NAT Gateway: watch this — **VPC endpoints** for S3, ECR, Secrets Manager, CloudWatch to cut NAT

**Not** spending on: EKS, Global Accelerator, Aurora Serverless, a second region, Kafka on self-managed EC2.

Savings: Graviton everywhere it is supported, Compute Savings Plans once traffic is stable, Aurora storage autoscaling, Redis reserved nodes.

## 5. Scaling beyond the current setup

| Pressure | What I would do |
| --- | --- |
| More REST QPS (2k–10k) | Scale Fargate on ALB request count; add RDS Proxy; shard Redis; keep matching separate |
| More symbols | More matching processes; partition MSK by symbol; **do not** put two hot symbols on one noisy neighbour without measuring |
| One hot symbol (BTC-USDT) | Vertical scale that shard first; then **shard the book** (price bands or engine pipelining) — this is a product/eng project, not an ASG checkbox |
| Market-data fan-out (many WS clients) | Dedicated WS fleet; Redis Pub/Sub or MSK → WS gateways; CloudFront does **not** help raw WS well |
| Multi-region users | CloudFront + regional API for reads; **matching stays single-region**; if you need a second region, it is a new book or an active-passive DR with a runbook, not two live books |
| Regulatory / reporting load | Offload to Redshift/Athena on S3 events; never to the Aurora writer |
| 10× traffic | Revisit ALB vs NLB for matching; consider kernel-bypass / dedicated hosts only if p99 is matching-bound (it will be) |

**Trigger to leave this design:** when a single symbol’s matching CPU is hot, or Aurora writer commit lag from the fill applier grows. Horizontal ECS scaling will not fix either.

## 6. What I would not ship in this pass

- Multi-region active-active matching
- Serving the order book from DynamoDB
- Lambda on the order path
- A “shared Kubernetes cluster for everything” without a matching isolation story
- Optimizing for 50k rps when the spec is 500 — that spend is not cost-effective

## 7. Facts I do not have (assumptions)

| Unknown | Assumed | How I would get the real number |
| --- | --- | --- |
| Primary region / user geo | `ap-southeast-1`, users nearby | Product + Route 53 latency maps |
| Order vs read mix | 10% `POST /orders`, 90% market data | Access logs after week 1 |
| Persistence vs speed for ack | Journal fsync on ack, Aurora async | Legal/compliance workshop |
| WebSocket vs REST for book | Both; WS for public tape | Frontend contract |
| Peak vs average | Design for 500 rps peak | Load test (k6) against staging |

Those assumptions are enough to pick services. They are not enough to sign a latency SLO in writing without a load test against a matching prototype.
