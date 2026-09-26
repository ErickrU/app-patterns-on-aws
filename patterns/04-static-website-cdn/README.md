# 04. Static website / SPA with a CDN

`Pillars: Security · Performance · Cost · Sustainability` · `Complexity: low` · `Cost tier: $ (dev ≈ USD 10/month, prod ≈ USD 25-60/month)`

A website whose pages are files: a marketing site, documentation, a blog built with a static site
generator, or a single-page application whose API lives elsewhere. The files sit in a private S3
bucket and are served by CloudFront from 600+ edge locations with TLS, HTTP/3, compression, security
headers and a small JavaScript function that makes URLs clean. There is no web server to patch, no
instance to scale, and the monthly bill is close to zero until the site is genuinely popular.

## TL;DR

* One template creates a private, versioned, KMS-encrypted S3 bucket and a CloudFront distribution
  that reads it through Origin Access Control. Nobody can reach the bucket directly.
* Two cache policies: hashed assets under `/assets/*` and `/static/*` are cached for a year; HTML and
  everything else for 60 seconds by default, honouring `Cache-Control` headers you set at upload.
* A CloudFront Function rewrites `/about` and `/about/` to `/about/index.html` (or to `/index.html`
  in SPA mode) and redirects `www.example.com` to the apex, at the edge, in microseconds.
* Security headers on every response (CSP, HSTS with preload, X-Frame-Options, Referrer-Policy,
  Permissions-Policy), optional CloudFront-scope WAF, standard logs to CloudWatch (us-east-1).
* Optional failover origin: a second bucket kept identical by S3 replication and used by an origin
  group when the primary answers 403/404/5xx.
* Layer 10 turns on CloudFront's additional metrics and alarms on 5xx rate, origin latency, cache hit
  rate, 4xx rate and WAF blocks, with an optional headless-browser canary.

## Problem and context

Most websites are read far more often than they change. A marketing site changes weekly, a
documentation site with every release, a blog a few times a month. Yet the classic way to serve them
(a web server, or a fleet of them behind a load balancer) keeps compute running around the clock,
needs patching, needs TLS certificates renewed, and gets slower the further the reader is from the
server. When a launch or a news item brings ten times the usual traffic, the server is the first
thing to fall over.

Serving files from object storage through a CDN inverts this: S3 stores the bytes with eleven nines
of durability for cents per gigabyte, and CloudFront copies them to edge locations near the readers.
Capacity is effectively unlimited, the attack surface is a bucket policy and a cache configuration,
and the price follows traffic. The catch is that everything must be a file: any dynamic behaviour
belongs in an API ([serverless web app](../02-serverless-web-app/)) called from the browser, or in
edge functions for the small set of things (redirects, rewrites, headers, A/B cookies) that must
happen on the request path.

## When to use it / when not to use it

Use it when:

* The site can be pre-rendered into files: static site generators (Hugo, Astro, Eleventy, Next.js
  static export, Docusaurus, MkDocs), or a SPA bundle (React, Vue, Angular, Svelte) that calls an
  API.
* You want the cheapest, most secure and fastest way to serve HTML, CSS, JavaScript, images, fonts,
  downloads and documentation.
* Traffic is unpredictable: launches, campaigns, viral posts. The CDN absorbs it without anyone
  being paged.
* Compliance asks "where are the servers?" and the best answer is "there are none".

Do not use it when:

* Pages are personalised per user or must be rendered on every request (server-side rendering with
  live data): use [pattern 01](../01-three-tier-web-app/) or a Lambda/Fargate renderer behind
  CloudFront; or use an SSR framework's adapter that targets Lambda@Edge/Lambda.
* You need authentication in front of the whole site (an intranet): CloudFront plus Lambda@Edge with
  Cognito, or an ALB with OIDC authentication ([pattern 01](../01-three-tier-web-app/)) fit better.
* The "static" site is really an application with server-side state; see the
  [serverless web app](../02-serverless-web-app/) for the API half.

SPA vs SSG vs SSR, briefly: a **static site generator** produces one HTML file per page at build
time (best SEO, fastest first paint, content changes need a rebuild); a **single-page app** ships one
`index.html` and renders in the browser (rich interactivity, slower first paint, SEO needs care);
**server-side rendering** builds HTML per request (dynamic content, needs compute). This pattern
serves the first two; `RoutingMode` switches between them.

## Architecture

```mermaid
flowchart LR
    User([Browsers]) -->|HTTPS, HTTP/3| R53[Route 53<br/>apex + www aliases]
    R53 --> CF[CloudFront distribution<br/>TLS 1.2+, Brotli/gzip<br/>security headers policy]
    CF -->|viewer request| FN[CloudFront Function<br/>www redirect, /dir/ -> index.html<br/>clean URLs or SPA fallback]
    CF -->|/assets/*, /static/*<br/>cache 1 year| OG{Origin group<br/>failover on 403/404/5xx}
    CF -->|everything else<br/>cache 60 s, honour Cache-Control| OG
    OG -->|primary, OAC SigV4| S3P[(S3 site bucket<br/>private, versioned, SSE-KMS)]
    OG -.->|failover, OAC SigV4| S3F[(S3 failover bucket<br/>kept in sync by S3 replication)]
    S3P -.->|Same-Region Replication| S3F
    WAF[AWS WAF CloudFront scope<br/>rate limit, IP reputation<br/>us-east-1] -.-> CF
    CF -.->|standard logs v2| CWL[CloudWatch Logs]
    CF -.->|metrics, us-east-1| CW[CloudWatch alarms<br/>5xx, origin latency, hit rate]
    CW -.-> SNS[SNS alarm topic]
    KMS[KMS key] -.-> S3P
    KMS -.-> S3F
    CI[CI pipeline<br/>aws s3 sync + invalidation] -->|IAM| S3P
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon S3 | Stores the built site. Private (block public access), bucket owner enforced, versioned, SSE-KMS with a bucket key, lifecycle on old versions. Optional replica bucket. | Durable, cheap, no servers; versioning makes any deploy reversible; replication keeps a failover copy without a second upload. | S3 website hosting (public bucket, no TLS on custom domains, no OAC), EFS + web servers. |
| Amazon CloudFront | Edge delivery: TLS termination, HTTP/2 and HTTP/3, Brotli/gzip, cache policies, response headers policy, origin group failover, custom error pages, access logs. | Moves bytes and TLS handshakes to the edge; first line of DDoS absorption (Shield Standard); free data transfer from S3. | Serve from S3 directly (no TLS on custom domain, one Region, no caching), third-party CDN in front of S3. |
| CloudFront Origin Access Control | CloudFront signs requests to S3 with SigV4; the bucket policy trusts only this distribution. | Keeps the bucket private, supports SSE-KMS objects and all Regions (the older Origin Access Identity does not). | Public bucket (never), OAI (legacy). |
| CloudFront Functions | Viewer-request JavaScript: www-to-apex redirect, directory index rewrite, clean URLs or SPA fallback. | Sub-millisecond, runs at every edge, ~1/6 the price of Lambda@Edge, no cold starts. | Lambda@Edge (network calls, bigger code, body access), S3 website redirect rules (public bucket). |
| CloudFront cache and response headers policies | Long TTL for hashed assets, short TTL for HTML; CSP, HSTS, X-Frame-Options, Referrer-Policy, Permissions-Policy on every response. | Declarative, versioned with the stack, applied without touching files. | Setting headers per object in S3 metadata (fragile), Lambda@Edge. |
| AWS WAF (CloudFront scope) | Rate limiting, IP reputation, common rule set. Count in dev, block in prod. Only in us-east-1. | Stops scrapers and floods before they cost CloudFront requests. | None (Shield Standard alone is often enough for a static site). |
| AWS Certificate Manager + Route 53 | Free public certificate (in us-east-1) and alias records for apex and www. | Alias records work at the zone apex and are free; ACM renews automatically. | Any DNS provider with CNAME (loses apex support). |
| AWS KMS | Customer-managed key for both buckets, the log group and SNS. | Audit trail and revocation; CloudFront OAC works with SSE-KMS. | SSE-S3 (fine for public content; CMK is the repository default). |
| Amazon CloudWatch | Additional CloudFront metrics, 5 alarms, composite alarm, dashboard, standard logs, optional Synthetics canary. | Native CloudFront metrics with a Global dimension in us-east-1; canary sees what users see. | Third-party RUM/synthetics. |
| Amazon SNS | Alarm fan-out. | Decouples alarms from the paging channel. | EventBridge to an incident tool. |

## Request and data flow

1. The browser resolves `example.com` (or `www.example.com`) through Route 53 to the nearest
   CloudFront edge and negotiates TLS 1.2+ over HTTP/3 (QUIC) or HTTP/2.
2. CloudFront runs the routing function. `www.example.com/pricing` gets a 301 to
   `https://example.com/pricing`. `/pricing` has no extension, so the URI becomes
   `/pricing/index.html` (static mode) or `/index.html` (SPA mode). `/assets/app.3f2a1.js` has an
   extension and passes through unchanged.
3. CloudFront checks its cache. The cache key is the path only (no query strings, cookies or
   headers) plus the compression variant. Hits are served from the edge with the security headers
   added by the response headers policy.
4. On a miss, CloudFront signs a `GetObject` request (SigV4, Origin Access Control) to the primary
   bucket over TLS. S3 decrypts the object with the KMS key (the bucket key keeps KMS calls cheap)
   and returns it with the `Cache-Control` header set at upload time. CloudFront compresses it
   (Brotli or gzip, whichever the browser accepts) and caches it for the TTL derived from the
   header, clamped by the cache policy (1 s to 1 year for assets, 0 to 300 s for HTML).
5. If the primary origin answers 403, 404, 500, 502, 503 or 504 (or times out) and the failover
   origin is enabled, CloudFront retries the same request against the replica bucket and serves
   that response. A missing object on both is a 404 rendered as `/404.html` (static) or the app
   shell with a 404 status (SPA), cached for 60 s.
6. Every request is written to the standard log in CloudWatch Logs (us-east-1) and counted in the
   CloudFront metrics; the WAF (us-east-1) has already evaluated the request before step 2.
7. A deploy is `aws s3 sync` with per-file-type `Cache-Control` headers followed by an invalidation
   of the HTML paths (or of `/*`; the first 1,000 paths per month are free). Replication copies the
   new objects to the failover bucket within minutes (15-minute RTC target).

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** additional metrics turned on, alarms on the four signals that
  matter for a CDN (error rate, origin latency, hit rate, blocks), standard logs in CloudWatch Logs
  for per-request forensics, a dashboard with a runbook widget, an optional canary.
* **OPS 5 (flow into production):** a deploy is a sync and an invalidation; the pipeline needs one
  IAM role with `s3:PutObject` on the bucket and `cloudfront:CreateInvalidation` on the distribution.
  Versioning makes rollback a copy of the previous object versions.
* **OPS 6 (deployment risk):** hashed assets never change once published, so a half-finished sync
  cannot serve mismatched files; HTML is uploaded last and invalidated. Test on a `staging` stack
  with the same template.
* **OPS 7 (readiness):** the Validation section breaks the primary bucket on purpose and shows the
  origin group failing over.

### Security

* **SEC 2/SEC 3 (identities and permissions):** no users, no servers, no keys inside the site. The
  only writer is the deployment identity; the only reader is CloudFront via OAC, scoped to one
  distribution ARN.
* **SEC 4 (detection):** CloudFront standard logs (client IP, URI, status, edge, cache result), WAF
  logs and CloudTrail for bucket and distribution changes.
* **SEC 5 (network protection):** the bucket is not on the internet; requests reach it only from
  CloudFront over TLS. WAF rate limiting and IP reputation at the edge; Shield Standard is always on.
* **SEC 6 (compute protection):** there is no compute to protect. The CloudFront Function runs in a
  sandbox with no network access.
* **SEC 8 (data at rest):** SSE-KMS on both buckets and the log group; block public access; bucket
  owner enforced (no ACLs).
* **SEC 9 (data in transit):** viewers are redirected to HTTPS, TLS 1.2+ (`TLSv1.2_2021` policy with
  a custom domain), HSTS with preload; CloudFront to S3 is TLS; the bucket policy denies non-TLS.
* **SEC 11 (application security):** the response headers policy sets a CSP that blocks inline
  scripts and third-party origins by default, `frame-ancestors 'none'` against clickjacking,
  `X-Content-Type-Options` against MIME sniffing, and removes the `Server` header.

### Reliability

* **REL 2 (topology):** S3 and CloudFront are Regional/global services with built-in multi-AZ
  redundancy; there is no single-AZ component in the pattern.
* **REL 6 (monitoring):** 5xx rate, origin latency, hit rate and canary success; the 5xx alarm and the
  canary feed the composite alarm.
* **REL 9 (backups):** S3 versioning (90 days / 5 versions in prod) is the backup; replication gives
  a second copy. A restore is `aws s3api list-object-versions` + copy.
* **REL 10/REL 11 (fault isolation and component failure):** the origin group retries a failed
  primary against the replica; CloudFront keeps serving cached objects while the origin is down
  (stale objects past TTL are refreshed when the origin returns); custom error responses cache
  errors for only 5-60 s so recovery is quick.
* **REL 13 (DR):** CloudFront is global. The buckets are Regional: for a Regional S3 outage, point
  the failover origin at a replica bucket in another Region (S3 Cross-Region Replication, same
  template with the second bucket in the other Region and the bucket policy statement copied over).

### Performance Efficiency

* **PERF 1/PERF 4 (selection and networking):** every response comes from the edge after the first
  request; HTTP/3 reduces connection setup on lossy mobile networks; Brotli cuts text assets by
  15-20% over gzip; cache keys ignore query strings and cookies so the hit rate stays high.
* **PERF 3 (data):** immutable hashed assets cached for a year mean returning visitors download only
  the HTML; `Cache-Control: no-cache` on HTML keeps deploys visible immediately without invalidations.
* **PERF 5 (process):** the cache hit rate alarm catches TTL regressions; the dashboard shows
  origin latency (misses only) next to hit rate, which is where most performance bugs show up.

### Cost Optimization

* **COST 5/COST 6 (selection and sizing):** no compute; S3 storage in cents; CloudFront's free tier
  (1 TB and 10 million requests per month) covers most small sites entirely.
* **COST 8 (data transfer):** S3 to CloudFront transfer is free; `PriceClass_100` in dev serves from
  the cheapest edge locations; invalidations are free up to 1,000 paths per month (versioned
  filenames avoid the need for them).
* **COST 3 (monitoring):** the additional metrics subscription and the canary are the only
  recurring observability costs (a few dollars); both are optional.

### Sustainability

* **SUS 2/SUS 3 (align to demand, patterns):** nothing runs when nobody is reading; edge caching
  means each byte is fetched from the origin once and served thousands of times.
* **SUS 4 (data management):** lifecycle expiry of old versions, log retention, compressed
  responses (fewer bytes moved).

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Bucket policy broken or OAC removed (bad change) | Cache misses return 403 | `site-5xx-rate` stays quiet (403 is 4xx), `site-4xx-rate`, canary fails | Origin group fails over to the replica bucket (403 is a failover code); cached objects keep serving |
| Object deleted or overwritten by mistake | One page broken | 4xx rate, canary (if home page) | Versioning: restore the previous version; replication of delete markers means the replica follows, so restore from versions, not from the replica |
| Bad deploy (broken HTML/JS) | Site broken until fixed | Canary, 4xx rate for missing assets | Re-sync the previous build or restore versions; HTML TTL is 60 s so the fix is live within a minute plus invalidation |
| S3 Regional degradation | Misses fail or slow down; hits keep serving | `site-5xx-rate`, `site-origin-latency-p90` | Origin group (same Region as shipped: limited help); Cross-Region replica as the failover origin for true Regional resilience |
| CloudFront edge issue | Users near that edge see errors | Canary from a different location, 5xx rate | CloudFront routes around unhealthy edges automatically |
| Traffic spike / hotlinking / scraper | Higher CloudFront bill | `Requests` on the dashboard, WAF `BlockedRequests` | Edge cache absorbs it; WAF rate limit (block in prod); referer-based rule if hotlinked |
| Certificate expiry | TLS errors for everyone | ACM renewal failure e-mail / EventBridge | ACM renews DNS-validated certificates automatically as long as the CNAME exists |
| Cache poisoning via query strings or headers | Wrong content served | Reports | Cache key ignores query strings, cookies and headers; the function normalises paths |
| Low cache hit rate after a change | Higher origin load and latency | `site-cache-hit-rate-low` | Check `Cache-Control` at upload; keep hashed assets under `/assets/` or `/static/` |

Recovery objectives as shipped: **RPO = 0** (S3 versioning keeps every deployed version), **RTO ≈ 0**
for origin failure with the failover bucket (automatic), **RTO ≈ 1-2 minutes** for a bad deploy
(re-sync + invalidation), **RTO ≈ minutes** for a Regional S3 event if the failover bucket is a
Cross-Region replica.

## Scaling and performance

* **Capacity.** There is nothing to scale. CloudFront handles hundreds of Tbps globally; S3 scales
  request rates per prefix automatically. A launch that brings 100x traffic changes the bill, not
  the architecture.
* **Cache lifetimes.** Put a content hash in every asset filename (bundlers do this by default) and
  upload them with `Cache-Control: public, max-age=31536000, immutable`. Upload HTML with
  `Cache-Control: no-cache` (always revalidate; CloudFront still serves it from the edge while it
  revalidates) or `max-age=60`. With this discipline you never need an invalidation: new HTML
  references new asset names; old assets stay cached harmlessly.
* **Invalidations vs versioned filenames.** Invalidations (`/*` or specific paths) purge the edge
  cache within a minute or two; the first 1,000 paths per month are free, then USD 0.005 each. They
  are a safety net for HTML and un-hashed files, not the deployment mechanism.
* **Compression.** `Compress: true` on every behaviour plus Brotli/gzip in the cache key: text assets
  shrink 70-80%. Pre-compressed uploads are unnecessary.
* **Origin Shield.** When many edge locations miss on the same objects (global audience, large
  catalogue), enable Origin Shield in the Region of the bucket to collapse those misses into one
  request; it costs per request and is not needed for small sites.
* **Edge logic: CloudFront Functions vs Lambda@Edge.** CloudFront Functions: JavaScript only, < 1 ms,
  10 KB of code, no network or filesystem, viewer request/response events, ~USD 0.10 per million;
  ideal for redirects, rewrites, header manipulation, cache key normalisation, simple auth token
  checks. Lambda@Edge: Node.js or Python, up to 30 s (origin events), network calls allowed, origin
  request/response events, ~USD 0.60 per million plus duration; needed for dynamic origin selection,
  server-side rendering at the edge, calling an auth service or manipulating bodies. Start with
  CloudFront Functions; move to Lambda@Edge only for what they cannot do.
* **HTTP/3.** Enabled (`http2and3`). Browsers that support QUIC use it after the first response
  advertises it; the rest fall back to HTTP/2.

## Security controls

| Layer | Control |
|---|---|
| Edge | TLS 1.2+ (`TLSv1.2_2021` with a custom domain), HTTP to HTTPS redirect, HSTS 2 years with preload, HTTP/3; CloudFront-scope WAF (rate limit, IP reputation, common rules) in us-east-1; Shield Standard |
| Headers | CSP (parameter; default allows only same-origin scripts and styles, inline styles for CSS-in-JS frameworks, data: images/fonts), X-Content-Type-Options, X-Frame-Options DENY, Referrer-Policy, Permissions-Policy, Cross-Origin-Opener-Policy, `Server` removed |
| Origin | Buckets never public (block public access), bucket owner enforced, OAC-only read scoped to the distribution ARN, TLS-only bucket policy, SSE-KMS with a customer-managed key and bucket key |
| Edge logic | CloudFront Function normalises paths; the cache key excludes query strings, cookies and headers, so a viewer cannot poison the cache for others |
| Durability | Versioning, lifecycle keeping at least 5 versions (90 days in prod), optional replicated failover bucket |
| Audit | CloudFront standard logs v2 and WAF logs in CloudWatch Logs (us-east-1), CloudTrail for S3 and CloudFront API calls |

Not included, deliberately: Lambda@Edge authentication for private sites, signed URLs/cookies for
paid content (both are variations below), AWS Shield Advanced, and S3 Object Lock for regulatory
"write once" content.

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing. Dev assumes 50 GB transferred and 1
million requests (all within the CloudFront free tier); prod assumes 2 TB transferred, 20 million
requests, 5 GB stored, failover bucket, WAF and a 5-minute canary. Use the
[AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| S3 storage + requests | ≈ 0.20 | ≈ 0.50 (x2 with the replica) | 0.023/GB-month; a site is rarely more than a few GB |
| S3 replication | 0 (disabled) | ≈ 0.50 + RTC 0.015/GB | Same-Region Replication transfer is free |
| CloudFront data transfer | 0 (first 1 TB free) | ≈ 1 TB x 0.085 ≈ 85 minus free tier ≈ 85 | PriceClass_All in prod; 0.085/GB North America/Europe, more elsewhere |
| CloudFront requests | 0 (first 10M free) | ≈ 10M x 0.0075 per 10k ≈ 8 | HTTPS requests |
| CloudFront Functions | ≈ 0 | ≈ 2 | 0.10 per million invocations, 2M free |
| AWS WAF (us-east-1) | ≈ 8 | ≈ 8 + 20M x 0.60/M ≈ 20 | 5 per ACL, 1 per rule, 0.60 per million requests |
| Additional metrics | ≈ 2.40 | ≈ 2.40 | 8 custom metrics |
| CloudWatch alarms, logs, dashboard | ≈ 1 | ≈ 5 | 20M log lines ≈ 5 GB ingested |
| Synthetics canary | 0 (disabled) | ≈ 10 | 8,640 runs x 0.0012 |
| Route 53 hosted zone | 0.50 (if you create one) | 0.50 + queries ≈ 1 | |
| KMS, SNS | ≈ 1 | ≈ 2 | Bucket key keeps KMS requests negligible |
| **Total** | **≈ USD 10-12** | **≈ USD 50-60 at 2 TB; ≈ 25 at 500 GB** | The web-server equivalent (2 instances + ALB) starts at ≈ 60 before any traffic |

Cost levers: drop the WAF if Shield Standard is enough (saves USD 8); keep the canary at 5 minutes or
off; use `PriceClass_100` when the audience is in North America and Europe; keep assets hashed so
invalidations stay free; compress images at build time (bytes are the only thing that scales the bill).

## Observability

**Metrics that matter** (namespace `AWS/CloudFront`, dimensions `DistributionId` and `Region=Global`,
Region `us-east-1`)

| Metric | Healthy looks like | Alarm in layer 10 |
|---|---|---|
| `Requests`, `BytesDownloaded` | Follows your audience | Dashboard |
| `5xxErrorRate` | 0% | > 1% (parameter; 0.5% in prod params) for 2 of 3 x 5 min |
| `4xxErrorRate` | < 5% (scanners, old links) | > 20% for 15 min |
| `OriginLatency` p90 (additional metric, misses only) | 20-100 ms for S3 | > 1,000 ms for 2 of 3 x 5 min |
| `CacheHitRate` (additional metric) | > 90% for a static site | < 80% (parameter; 90% in prod) for 30 min |
| `AWS/WAFV2 BlockedRequests` (Region=Global) | Low, flat | > 1,000 in 5 min |
| `CloudWatchSynthetics SuccessPercent` (optional) | 100 | < 90% for 10 min |

**Composite alarm.** `<project>-<env>-SITE-UNHEALTHY` = 5xx rate OR canary failed. Created only in
us-east-1, because that is where CloudFront metrics exist: deploy this pattern in us-east-1 (which
the WAF and ACM certificate need anyway) to get the alarms.

**Logs.** `/<project>/<env>/static-site/cloudfront` (standard logs v2, JSON: `c-ip`, `cs-uri-stem`,
`sc-status`, `x-edge-result-type` (Hit/Miss/Error), `x-edge-location`, `time-taken`, `cs-user-agent`),
`aws-waf-logs-*` if you add WAF logging, CloudTrail for bucket changes.

Useful Logs Insights queries (us-east-1):

```
# Hit ratio by result type over the last day
stats count() by `x-edge-result-type`

# Top 404 paths (broken links after a deploy)
filter `sc-status` = 404
| stats count() as hits by `cs-uri-stem` | sort hits desc | limit 25
```

**Dashboard.** `<project>-<env>-static-site`: requests, error rates, cache hit rate, origin latency,
bytes, WAF, S3 request metrics (enable a bucket metrics configuration to populate them) and a runbook
text widget. Widgets point at `us-east-1` explicitly, so the dashboard works from any Region.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources. Deploy in `us-east-1` to get the WAF, the
  CloudFront logs and the alarms (the templates deploy elsewhere too, without those).
* Optional for a custom domain: a Route 53 hosted zone and an ACM certificate in `us-east-1` that
  covers the apex and `www.` (request it for `example.com` with `www.example.com` as an additional
  name, DNS-validated).
* A built site: any directory with an `index.html` (and `404.html` for static mode).

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-main.yaml` | `-00-main` | KMS key, SNS topic, site bucket (+ failover bucket, replication role), OAC, bucket policies, cache and response headers policies, CloudFront Function, WAF (us-east-1), distribution, logs (us-east-1), Route 53 records | 5-10 min |
| `10-observability.yaml` | `-10-observability` | Additional metrics subscription, alarms (us-east-1), optional canary, composite alarm, dashboard | 2 min |

Deploy dev with defaults:

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/04-static-website-cdn dev
# or: make deploy PATTERN=patterns/04-static-website-cdn ENV=dev
```

Deploy prod with a domain and the failover bucket (edit `parameters/prod/*.json` first):

```bash
scripts/deploy-pattern.sh patterns/04-static-website-cdn prod
```

Publish a site. The order matters: assets first (with long cache lifetimes), HTML last (no-cache),
then an invalidation for the HTML paths:

```bash
STACK=app-patterns-dev-static-website-cdn-00-main
BUCKET=$(aws cloudformation describe-stacks --stack-name $STACK --query "Stacks[0].Outputs[?OutputKey=='SiteBucketName'].OutputValue" --output text)
DIST=$(aws cloudformation describe-stacks --stack-name $STACK --query "Stacks[0].Outputs[?OutputKey=='DistributionId'].OutputValue" --output text)

# 1. Hashed assets: immutable, one year
aws s3 sync dist/ "s3://$BUCKET/" --exclude "*" --include "assets/*" --include "static/*" \
  --cache-control "public, max-age=31536000, immutable"
# 2. Everything else except HTML: one day (images, fonts, robots.txt, sitemap.xml without hashes)
aws s3 sync dist/ "s3://$BUCKET/" --exclude "assets/*" --exclude "static/*" --exclude "*.html" \
  --cache-control "public, max-age=86400"
# 3. HTML: always revalidate; delete files that no longer exist in the build
aws s3 sync dist/ "s3://$BUCKET/" --exclude "*" --include "*.html" --delete \
  --cache-control "no-cache" --content-type "text/html; charset=utf-8"
# 4. Purge HTML from the edge (first 1,000 paths per month are free)
aws cloudfront create-invalidation --distribution-id $DIST --paths "/*.html" "/" "/index.html"
```

Notes:

* `RoutingMode=static` expects `<dir>/index.html` files and a `/404.html`; `RoutingMode=spa` sends
  every extension-less path to `/index.html`. Changing the parameter republishes the function.
* Changing the CSP: pass `ContentSecurityPolicy=...` on the command line or in the parameter file;
  CloudFront applies it to new responses within minutes, no invalidation needed.
* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on
  export names. Use a different `PROJECT_NAME` per pattern.

## Validation

Functional:

```bash
URL=$(aws cloudformation describe-stacks --stack-name $STACK --query "Stacks[0].Outputs[?OutputKey=='SiteUrl'].OutputValue" --output text)
# Minimal site for the lab
mkdir -p /tmp/site/about /tmp/site/assets
echo '<!doctype html><title>home</title><h1>app-patterns 04</h1><script src="/assets/app.abc123.js"></script>' > /tmp/site/index.html
echo '<!doctype html><title>about</title><h1>about</h1>' > /tmp/site/about/index.html
echo '<!doctype html><title>404</title><h1>not found</h1>' > /tmp/site/404.html
echo 'console.log("hello")' > /tmp/site/assets/app.abc123.js
aws s3 sync /tmp/site/ "s3://$BUCKET/" --cache-control "no-cache" --exclude "assets/*"
aws s3 sync /tmp/site/ "s3://$BUCKET/" --exclude "*" --include "assets/*" --cache-control "public, max-age=31536000, immutable"

curl -sI "$URL" | grep -iE 'HTTP/|strict-transport|content-security|x-cache'   # 200, HSTS, CSP, Miss then Hit
curl -sI "${URL}about" | grep -iE 'HTTP/|x-cache'                               # 200: rewritten to /about/index.html
curl -sI "${URL}about/" | grep HTTP/                                            # 200
curl -sI "${URL}missing-page" | grep HTTP/                                      # 404 with /404.html body
curl -sI -H 'Accept-Encoding: br' "${URL}assets/app.abc123.js" | grep -iE 'content-encoding|cache-control'   # br, max-age=31536000
curl -sI "http://$(echo $URL | sed 's#https://##')" | grep -iE 'HTTP/|location'  # 301 to https
curl -s -o /dev/null -w '%{http_code}\n' "https://$BUCKET.s3.amazonaws.com/index.html"  # 403: bucket is private
```

Resilience (game day; do these in dev first, with `EnableFailoverOrigin=true`):

```bash
# 1. Break the primary origin: remove CloudFront's read permission from the primary bucket policy.
#    Cache misses now get 403 from the primary; the origin group retries the replica and the site
#    keeps working. Watch x-cache / the CloudFront logs' x-edge-result-type, then restore the stack.
aws s3api put-bucket-policy --bucket $BUCKET --policy '{"Version":"2012-10-17","Statement":[{"Sid":"DenyAll","Effect":"Deny","Principal":"*","Action":"s3:GetObject","Resource":"arn:aws:s3:::'$BUCKET'/*","Condition":{"Bool":{"aws:SecureTransport":"false"}}}]}'
aws cloudfront create-invalidation --distribution-id $DIST --paths "/*"
curl -s -o /dev/null -w '%{http_code}\n' "$URL"        # still 200, served from the failover bucket
ONLY=00-main scripts/deploy-pattern.sh patterns/04-static-website-cdn dev   # restores the bucket policy

# 2. Delete the home page and restore it from a previous version.
aws s3 rm "s3://$BUCKET/index.html"
VERSION=$(aws s3api list-object-versions --bucket $BUCKET --prefix index.html --query 'Versions[0].VersionId' --output text)
aws s3api copy-object --bucket $BUCKET --key index.html --copy-source "$BUCKET/index.html?versionId=$VERSION" --cache-control no-cache --content-type text/html
aws cloudfront create-invalidation --distribution-id $DIST --paths "/" "/index.html"

# 3. Load: 200 concurrent clients for 2 minutes; the hit rate climbs to ~100% and no alarm fires.
hey -z 2m -c 200 "$URL"                                # https://github.com/rakyll/hey
```

Expected: test 1 raises `site-4xx-rate` briefly (the primary's 403s are counted) while the canary and
`site-5xx-rate` stay OK; test 2 shows a 404 for a minute (error caching TTL) and then 200; test 3 shows
`OriginLatency` only during the first seconds (misses) and `CacheHitRate` near 100%.

## Cleanup

```bash
aws s3 rm "s3://$BUCKET" --recursive
aws s3api delete-objects --bucket $BUCKET --delete "$(aws s3api list-object-versions --bucket $BUCKET \
  --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}}' --output json)"   # versioned objects too
# repeat for the failover and canary buckets if they exist
scripts/destroy-pattern.sh patterns/04-static-website-cdn dev
```

In prod the KMS key (30-day pending deletion) and both buckets are retained by design.

## Variations and related patterns

* **Cross-Region failover origin:** create the replica bucket in a second Region (a copy of the
  bucket resource in a small stack there), switch the replication rule to Cross-Region Replication,
  point the `failover` origin at its Regional domain name and add its bucket policy statement. The
  distribution needs no other change.
* **Private site (intranet, staging preview):** add a Lambda@Edge viewer-request function that
  validates a Cognito JWT or basic credentials, or put the site behind an ALB with OIDC. A
  CloudFront Function can also check a signed cookie for simple gating.
* **Paid or member content:** CloudFront signed URLs or signed cookies with a key group; the
  bucket stays private and CloudFront enforces expiry.
* **Multiple sites, one distribution:** path-based behaviours (`/docs/*`, `/blog/*`) pointing at
  different origins or prefixes; or one distribution per site with a shared WAF and headers policy.
* **API on the same domain:** add a `/api/*` behaviour to API Gateway or an ALB, as the
  [serverless web app](../02-serverless-web-app/) does; no CORS needed.
* **CI/CD:** a pipeline that builds, syncs and invalidates, with a `staging` stack for previews;
  see [CI/CD pipeline](../23-ci-cd-pipeline/). AWS Amplify Hosting packages this whole pattern
  with pull-request previews if you prefer a managed product over templates.
* **Caching deep dive:** Origin Shield, cache key design and edge functions in
  [caching strategies](../24-caching-strategies/).

## Real-world examples

* **Corporate and product marketing sites:** Hugo or Astro builds, deployed from CI on every merge;
  campaign spikes are invisible; legal asks for HSTS and CSP and gets them from one policy.
* **Documentation portals:** Docusaurus/MkDocs output with versioned paths (`/v2/...`), long-lived
  assets, `404.html` with search; a `staging` stack previews the next release.
* **Software / SaaS front-ends:** the SPA half of a product (`RoutingMode=spa`), with the API on
  API Gateway or an ALB under `/api/*` or a separate domain; feature flags via a JSON file with a
  short TTL.
* **Media and publishing:** article archives pre-rendered to HTML with images under `/assets/`;
  Origin Shield and `PriceClass_All` for a global audience.
* **Public sector and education:** information sites that must stay up during emergencies or
  enrolment day; no servers to overload, failover bucket for peace of mind.

## References

* [Amazon CloudFront developer guide](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/Introduction.html)
* [Restricting access to an S3 origin with Origin Access Control](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-s3.html)
* [CloudFront cache policies and how TTLs are determined](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/Expiration.html)
* [CloudFront response headers policies](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/adding-response-headers.html)
* [CloudFront Functions](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/cloudfront-functions.html)
* [Choosing between CloudFront Functions and Lambda@Edge](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/edge-functions-choosing.html)
* [CloudFront origin groups (origin failover)](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/high_availability_origin_failover.html)
* [Serving compressed files (Brotli and gzip)](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/ServingCompressedFiles.html)
* [CloudFront HTTP/3 support](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/distribution-web-values-specify.html#DownloadDistValuesSupportedHTTPVersions)
* [CloudFront invalidations](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/Invalidation.html)
* [CloudFront standard logging (v2)](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/standard-logging.html)
* [CloudFront additional metrics and alarms](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/viewing-cloudfront-metrics.html)
* [Amazon S3 replication](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication.html)
* [Amazon S3 versioning](https://docs.aws.amazon.com/AmazonS3/latest/userguide/Versioning.html)
* [AWS WAF for CloudFront distributions](https://docs.aws.amazon.com/waf/latest/developerguide/cloudfront-features.html)
* [Requesting a public certificate with ACM](https://docs.aws.amazon.com/acm/latest/userguide/gs-acm-request-public.html)
* [MDN: Content Security Policy](https://developer.mozilla.org/en-US/docs/Web/HTTP/CSP)
