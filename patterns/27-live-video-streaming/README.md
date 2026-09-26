# 27. Live video streaming for a large one-off event

`Pillars: Reliability · Performance · Cost` · `Complexity: medium-high` · `Cost tier: $ idle / $$$$ during the event (dev ≈ USD 10/month + USD 2/h while testing; a 1 M-viewer, 2-hour event ≈ USD 85,000 at list price, almost all of it CDN egress)`

A live streaming pipeline built from AWS Elemental MediaLive (encode), AWS Elemental MediaPackage v2
(package and originate) and Amazon CloudFront (deliver), sized for an event that happens once,
cannot be re-run and may attract a million viewers at the same second: a total solar eclipse, a
cup final, a product launch, a national address.

## TL;DR

* A contribution encoder at the venue pushes one RTMP feed (two in prod) into a MediaLive input
  that only accepts the encoder's IP range. MediaLive decodes it once and encodes an adaptive-bitrate
  ladder (1080p/720p/480p/360p H.264 + AAC) in two independent pipelines in two AZs.
* MediaPackage v2 receives the CMAF segments, picks the healthier pipeline per segment and packages
  them just-in-time into HLS, DASH and low-latency HLS, with a start-over window and a delayed feed.
* CloudFront is the only thing viewers talk to. Origin Access Control means only this distribution
  can read the origin; cache policies give manifests a 2-second TTL and segments an hour; error
  responses are cached for one second; Origin Shield (prod) collapses a million viewers into one
  request per object at the origin.
* The channel is created IDLE. Starting it is a deliberate act (CLI or an EventBridge Scheduler
  one-shot before the event) because a running channel bills per hour; a scheduled stop is the
  kill switch, and a "running longer than the event" alarm backs it up.
* Alarms cover the whole media path (input frame rate, encoder alerts, output errors, origin 5xx
  and latency, CDN error rate, cache hit rate), MediaLive alerts and state changes arrive on the
  alarm topic within seconds, and one composite alarm tells the control room whether viewers hurt.
* Four layers, deployed in dependency order: origin (00), encoder (10), CDN (20), observability (30).

## Problem and context

A broadcaster, a sports federation, a university observatory or a company running a launch event
needs to show a live programme to an audience that is (a) enormous compared with its normal
traffic, (b) simultaneous, and (c) unforgiving: the eclipse lasts four minutes and there is no
second take. Traditional broadcast scales for free with the number of receivers; internet delivery
does not: every viewer is a separate stream of 2-5 Mbps, so a million viewers is 2-5 Tbps.

The failure modes are well known. Origin servers that worked in the rehearsal collapse when every
edge location fetches the same manifest at once. A single encoder in a single data centre dies
during the second half. Manifests cached for ten seconds turn a one-second hiccup into a
ten-second stall for everyone. Somebody forgets to stop the encoder and the bill runs for a week.

This pattern separates the pipeline into stages that scale differently: the encoder is a fixed
cost per hour and needs redundancy, not scale; the packager needs to survive pipeline switches;
only the CDN needs to scale with viewers, and it does so without any action from the team.

## When to use it / when not to use it

Use it when:

* One programme (or a handful) goes to a very large audience for a bounded period: events,
  ceremonies, keynotes, matches, town halls, 24/7 linear channels with a known schedule.
* You control the contribution feed (a venue encoder, an OB truck, a studio) and can push RTMP or
  SRT to AWS over the public internet or AWS Direct Connect.
* You need broadcast-style features on top of plain delivery: adaptive bitrate, start-over/DVR,
  a broadcast delay, ad markers, DRM, redundancy across data centres.

Do not use it when:

* You need sub-second interactivity (auctions, betting, video calls): use WebRTC (Amazon IVS
  Real-Time Streaming or Amazon Chime SDK). HLS/DASH bottoms out around 3 seconds.
* The content is user-generated video from thousands of creators: Amazon IVS handles channel
  creation, transcoding and low-latency delivery per creator without you operating encoders.
* The content is pre-recorded: transcode once with AWS Elemental MediaConvert and serve it like a
  [static website with CDN](../04-static-website-cdn/).
* You only need the CDN part for an existing origin: the [static website with CDN](../04-static-website-cdn/)
  pattern covers CloudFront and the [caching strategies](../24-caching-strategies/) pattern covers TTL design.

## Architecture

```mermaid
flowchart LR
    ENC[Contribution encoder<br/>venue / OB truck<br/>RTMP push, 2 feeds] -->|allowlisted CIDR only| ISG[MediaLive input<br/>security group]
    ISG --> IN[MediaLive RTMP input<br/>2 endpoints]

    subgraph ML["AWS Elemental MediaLive channel (STANDARD class in prod)"]
        P0[Pipeline 0 - AZ a<br/>decode + ABR ladder<br/>1080p 720p 480p 360p + AAC]
        P1[Pipeline 1 - AZ b<br/>identical encode]
    end
    IN --> P0
    IN --> P1

    subgraph MP["AWS Elemental MediaPackage v2 channel group"]
        CH[Channel - CMAF ingest<br/>2 ingest endpoints<br/>MQCS input switching]
        EP1[Origin endpoint standard<br/>HLS + DASH, 4 s segments<br/>start-over 4 h, delayed manifest]
        EP2[Origin endpoint low-latency<br/>LL-HLS, 2 s segments + parts]
        CH --> EP1
        CH --> EP2
    end
    P0 -->|CMAF segments + quality score| CH
    P1 -->|CMAF segments + quality score| CH

    subgraph CF["Amazon CloudFront"]
        OS[Origin Shield<br/>prod]
        EDGE[Edge locations<br/>manifests TTL 2 s<br/>segments TTL 1 h<br/>errors TTL 1 s]
        OS --> EDGE
    end
    EP1 -->|OAC SigV4, HTTPS| OS
    EP2 -->|OAC SigV4, HTTPS| OS
    EDGE -->|HTTPS, HTTP/3, signed URLs optional| V([Viewers<br/>hls.js dash.js Safari<br/>smart TVs mobile apps])

    S3[(Media bucket<br/>slate image, MPEG-TS archive)] -.-> P0
    SCH[EventBridge Scheduler<br/>start before / stop after] -.-> ML
    CW[CloudWatch alarms + dashboard<br/>EventBridge state + alert rules] -.-> SNS[SNS alarm topic<br/>control room]
```

Text version of the media path:

```
Venue encoder ──RTMP (allowlisted IP)──► MediaLive input ──► pipeline 0 (AZ a) ──┐
                                                         └► pipeline 1 (AZ b) ──┤ CMAF ingest
                                                                                  ▼
                                MediaPackage v2 channel (picks best segment) ──► endpoints: HLS/DASH, LL-HLS
                                                                                  │ SigV4 (OAC) - only this distribution
                                                                                  ▼
                                      CloudFront Origin Shield ──► 600+ edges ──► 1,000,000 players
                                      one origin request per object            2.7 PB in 2 hours
```

Layers are numbered in deployment order, which is the reverse of the media flow: the origin must
exist before the encoder can be pointed at it (like a CloudFront distribution needs its origin).

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| AWS Elemental MediaLive | Ingests the contribution feed, decodes once, encodes the adaptive-bitrate ladder in two pipelines, pushes CMAF to MediaPackage, writes an optional archive, shows a slate on input loss. | Broadcast-grade encoder as a service: pay per hour only while running, redundant pipelines in two AZs, no servers to size for 1080p60 encoding. | Self-managed FFmpeg/OBS on EC2 (you own redundancy and failover), Amazon IVS (simpler, less control), on-premises Elemental Live appliances pushing directly to MediaPackage. |
| MediaLive input security group | Allowlist of source CIDRs permitted to push RTMP into the input. | The only network control on contribution; RTMP has no authentication beyond the stream key. | SRT with passphrase encryption, AWS Elemental MediaConnect over Direct Connect. |
| AWS Elemental MediaPackage v2 | Receives segments from both pipelines, switches to the healthier one per segment (quality score), packages HLS, DASH and LL-HLS just-in-time, keeps a start-over window, serves a delayed manifest, filters ad markers. | Origin that survives an encoder pipeline failing mid-segment, produces every format from one ingest, and is built to sit behind a CDN (SigV4 origin access, CDN authorization). | S3 as origin (MediaLive HLS output group to S3: cheap, no start-over/repackaging, weaker failover), self-managed packager (Shaka Packager, Unified Origin) on ECS. |
| Amazon CloudFront | Terminates TLS and HTTP/3 for viewers, caches manifests for seconds and segments for an hour, caches errors for one second, collapses requests through Origin Shield, enforces signed URLs, hosts the WAF. | The only component that sees the audience; 600+ edges and Tbps of capacity without a capacity request. Origin traffic is independent of viewer count. | Multi-CDN with a steering service (very large events often use two CDNs); third-party CDN with MediaPackage CDN authorization headers. |
| CloudFront Origin Access Control | SigV4-signs origin requests; origin endpoint policies admit only this distribution. | Closes the "bypass the CDN" hole without shared secrets to rotate. | CDN authorization header + Secrets Manager (for CDNs that are not CloudFront). |
| AWS WAF (CloudFront scope) | Rate limit per IP (very high threshold) and IP reputation list, us-east-1 deployments. | Stops scrapers and abusive players before they reach the cache; Shield Standard absorbs volumetric DDoS. | Shield Advanced with proactive engagement for high-profile events. |
| Amazon S3 | Slate image ("we'll be right back") and optional MPEG-TS archive of the event for VOD. | Durable, cheap, MediaLive writes to it natively. | Record on MediaPackage harvest jobs (v1) or re-encode from the archive with MediaConvert. |
| EventBridge Scheduler | One-shot start before the event and stop after it, calling the MediaLive API directly. | The stop schedule guarantees the hourly meter stops; no Lambda to maintain. | Manual CLI (fine, but write it in the runbook), Step Functions for multi-channel events. |
| Amazon CloudWatch + EventBridge + SNS | Alarms per stage, dashboard, MediaLive alerts/state changes forwarded to the control room, one composite alarm. | MediaLive alerts explain input problems in plain language within seconds; metrics catch what alerts do not (latency, cache hit rate). | Media Services Application Mapper (AWS solution) for a visual map of many channels. |
| AWS KMS | Encrypts the alarm topic, media bucket, log groups and scheduler dead-letter queue. | Audit trail and revocation for the few pieces of data at rest in this pattern. | AWS-managed keys. |

## Request and data flow

1. Before the event the operator starts the channel (`aws medialive start-channel`, or the
   scheduled start fires). MediaLive allocates two encoder pipelines in two AZs (one in dev) and
   opens the RTMP listeners; the channel goes IDLE → STARTING → RUNNING and an EventBridge rule
   posts "RUNNING, billing started" to the alarm topic. Until frames arrive the slate is encoded.
2. The venue encoder pushes `rtmp://<endpoint-a>:1935/live/primary` and `rtmp://<endpoint-b>:1935/live/backup`
   (same programme, two paths). The input security group drops any other source IP.
3. Each pipeline decodes its feed and produces four video renditions (three in dev) and one AAC
   audio track, 2-second GOPs aligned to 2-second CMAF segments, so every segment starts on a key
   frame and players can switch quality at every segment boundary.
4. Both pipelines push each segment to their own MediaPackage ingest endpoint with a quality score
   (MQCS). MediaPackage stores the segments in the start-over window and, in prod, uses the score to
   pick the better pipeline per segment: a pipeline that stalls or drops frames is replaced without a
   visible glitch.
5. A viewer's player requests `https://live.example.com/out/v1/<group>/live/standard/index.m3u8`.
   CloudFront checks the signed URL if enabled, serves the manifest from the edge cache if it is
   younger than 2 seconds, otherwise asks Origin Shield, which asks MediaPackage once for all edges.
6. MediaPackage builds the manifest just-in-time from the segments it holds (applying the manifest
   window, the delay for `delayed.m3u8`, or the `start`/`end` query for start-over) and returns it
   with CORS headers; CloudFront caches it and fans it out.
7. The player picks a rendition from the manifest, fetches segments (`*.m4s`/`*.mp4`, immutable,
   cached an hour at the edge) and measures download speed to move up or down the ladder. The
   low-latency endpoint additionally serves partial segments and holds blocking playlist requests
   until the next part exists.
8. Optionally a second output group writes a 720p MPEG-TS archive to the media bucket every five
   minutes, the source for a VOD replay after the event.
9. After the event the scheduled stop (or the operator) stops the channel; the state change lands
   on the alarm topic and the hourly meter stops. MediaPackage keeps the start-over window
   available for its duration, then the endpoints simply return 404 until the next event.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** the dashboard follows the media path (contribution → encode →
  origin → CDN) so an operator can attribute a stall to a stage in one look; MediaLive alerts are
  forwarded verbatim (they name the problem: "RTMP Has No Video", "Failed to publish to MediaPackage").
* **OPS 7 (readiness):** the Validation section is the rehearsal script: push a test feed, watch a
  player, kill one pipeline's feed, verify the stop schedule. An event that cannot be re-run needs
  the rehearsal to be the same stacks, the same parameters, days before.
* **OPS 10 (events):** channel state changes and alerts go to the same topic as alarms, so the
  control room has one feed. Set a MediaLive maintenance deadline before the event so AWS never
  schedules maintenance on the day.
* **OPS 11 (evolve):** the event archive and CloudFront real-time logs (see Observability) are the
  post-mortem material: rebuffering by ISP, rendition distribution, error hot spots.

### Security

* **SEC 3/SEC 5 (permissions and network):** contribution is allowlisted by CIDR; the MediaLive
  role can only push to this channel and write to this bucket; the origin admits only this
  distribution (SigV4 + `AWS:SourceArn`); viewers can be gated with signed URLs/cookies.
* **SEC 8/SEC 9 (data):** everything at rest (bucket, topic, logs, queue) uses the pattern's CMK;
  contribution over RTMP is unencrypted by nature, so use SRT or MediaConnect for feeds that must
  not be tapped; delivery is TLS 1.2+ only; content protection for paid events is DRM (below).
* **SEC 10 (incidents):** the WAF rate rule and IP reputation list are in count mode outside prod
  so a campus NAT is never blocked during rehearsal; in prod they block. Shield Standard is on by
  default; consider Shield Advanced with proactive engagement for a high-profile event.

### Reliability

* **REL 1 (quotas):** MediaLive channel and input quotas are per Region and low by default (check
  Service Quotas before the rehearsal). For audiences beyond a few hundred Gbps, open an AWS
  Infrastructure Event Management (IEM) engagement 4-6 weeks ahead so CloudFront capacity is
  planned for your event.
* **REL 6 (monitoring):** input frame rate, encoder alerts, output errors, origin 5xx/latency,
  CDN 5xx rate and cache hit rate, each with a description that says what to look at first.
* **REL 10 (fault isolation):** two encoder pipelines in two AZs, two ingest endpoints, per-segment
  switching at the packager. The CDN has no single point at all.
* **REL 11 (component failure):** losing a pipeline, an AZ, or one of the two contribution paths
  is invisible to viewers in prod; losing the whole contribution feed shows the slate rather than a
  player error. Errors are cached one second so recovery is seen within a segment.
* **REL 13 (DR):** MediaLive and MediaPackage are Regional. For a Region-level plan, run a second
  copy of layers 00-20 in another Region fed by the same encoder and switch playback with Route 53
  (see Variations and [multi-Region active-active](../15-multi-region-active-active/)).

### Performance Efficiency

* **PERF 1 (selection):** just-in-time packaging (one set of segments, three formats) instead of
  encoding each format; QVBR rate control spends bits where the picture needs them.
* **PERF 3 (data):** CMAF segments are immutable and cached long; manifests are tiny and cached
  briefly; query strings are part of the cache key only because LL-HLS and start-over need them.
* **PERF 4 (networking):** HTTP/3 helps players on lossy mobile networks; Origin Shield turns
  hundreds of edge misses into one origin request; `PriceClass_All` puts an edge near every viewer.
* **PERF 5 (process):** the additional CloudFront metrics (cache hit rate, origin latency) plus
  MediaPackage response time show, per minute, whether the CDN is absorbing the audience.

### Cost Optimization

* **COST 2/COST 4 (govern and decommission):** the channel is created IDLE; scheduled stop and the
  "running too long" alarm make the expensive resource self-decommissioning. Between events the
  pattern costs pocket money.
* **COST 5/COST 6 (selection and size):** SINGLE_PIPELINE and three renditions in dev, STANDARD
  and four in prod, from one template; the input bitrate tier is a parameter.
* **COST 8 (data transfer):** the bill is CDN egress. Levers: bitrate ladder caps (top rendition
  5 Mbps, not 8), CloudFront private pricing for large commitments, `PriceClass` per audience
  geography, and never letting viewers reach the origin (origin egress is billed too).
* **COST 3 (monitor):** budgets/alerts on CloudFront data transfer during the event window;
  every resource is tagged `Project`, `Environment`, `Pattern`.

### Sustainability

* **SUS 2 (align to demand):** encoders run only during the event window; the CDN scales to zero
  between events; dev is a single pipeline.
* **SUS 3 (patterns):** one encode feeds every format and every viewer; caching means bytes are
  moved from the origin once, not a million times.
* **SUS 4 (data):** archive goes to Intelligent-Tiering, logs have short retention, old versions
  expire.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Contribution encoder or its uplink dies | Everyone (slate) | `InputVideoFrameRate` = 0 alarm; MediaLive alert "RTMP Has No Video" on the topic within seconds | Channel keeps running and encodes the slate; players do not error. Fix the encoder or fail over to the backup uplink. prod: two feeds, either keeps the programme on air |
| One MediaLive pipeline fails (host, AZ) | None for viewers (prod) | `ActiveAlerts` pipeline 1 alarm, alert "Pipeline Failure" | MediaPackage keeps serving from the surviving pipeline (quality-score switching); MediaLive restarts the pipeline. dev: outage until restart |
| MediaLive cannot write to MediaPackage | Everyone within one segment | `Output4xxErrors`/`Output5xxErrors` alarm, alert "Failed to publish" | 4xx: channel role or endpoint policy; 5xx: MediaPackage side. Stale-manifest error config makes players fall back to their own slate instead of looping |
| MediaPackage returns 5xx | Cache misses for that object (amplified by edges without Origin Shield) | `EgressRequestCount 5xx` alarm, CloudFront `5xxErrorRate` | Errors cached 1 s so retries happen within a segment; Origin Shield reduces concurrency at the origin |
| CDN cache key too wide (players add random query strings) | Origin load scales with viewers | `CacheHitRate` low alarm, MediaPackage egress climbs with audience | Fix the player or tighten the cache policy (allowlist query strings); Origin Shield caps the damage |
| Segment requested before it exists (clock skew, aggressive player) | That viewer | 404s in CloudFront metrics | 404 cached only 1 s; player retries per HLS/DASH spec |
| Wrong stream key / unknown source IP | No programme | Frame rate 0, encoder shows connection refused | Input security group and stream name are in the runbook; rehearse from the venue IP |
| Traffic far above forecast | None if CDN; origin unaffected | CloudFront `Requests`, `BytesDownloaded` | CloudFront scales without action; contact AWS via IEM for planned very large events |
| Someone forgets to stop the channel | Bill, not viewers | `medialive-running-too-long` alarm; RUNNING/STOPPED state events | Scheduled stop (`AutoStopAtUtc`), alarm after `MaxEventDurationHours`, stop command in the outputs |
| Regional outage | Full outage | Everything alarms | Not covered as shipped: second Region + Route 53 (Variations) |

Recovery objectives as shipped (prod): a pipeline or AZ loss costs **0 seconds of viewer-visible
outage**; a contribution loss shows the slate until the feed returns (**RTO = time to fix the
encoder**); a MediaPackage error is retried by every edge within **1 second**. There is no RPO in the
usual sense: live video is not stored except in the start-over window (4 h) and the optional archive.

## Scaling and performance

* **Viewers.** CloudFront scales horizontally with no configuration; the origin is shielded from
  the audience twice (edge caches, then Origin Shield). The math that matters is the cache hit
  rate: at 99% hit rate a million viewers generate the same origin load as ten thousand. Cache keys
  therefore contain only what changes the response (path, query string), never cookies or headers.
* **Bitrate ladder.** Four renditions capped at 5/3/1.5/0.8 Mbps cover TVs to phones. Every
  extra rendition costs encoder hours and origin storage but nothing in CDN cost (viewers watch
  one rendition at a time). Codec choices: H.264 plays everywhere; HEVC halves bitrate for 1080p+
  but not every browser plays it; AV1 saves more and is supported by MediaLive, at higher encode
  cost. Serve H.264 as the baseline and add HEVC/AV1 renditions for devices that can use them.
* **Latency classes.** Standard HLS/DASH with 4 s segments: 20-30 s behind live (three segments
  of buffer plus encode/package). LL-HLS with 2 s segments and parts: 3-6 s. Lower latency means
  smaller buffers means more rebuffering on bad networks; offer both and let the product decide.
  Sub-second needs WebRTC (Amazon IVS Real-Time), a different pattern.
* **Encoder.** MediaLive pipelines are fixed capacity per channel; a channel encodes one
  programme. More programmes (multi-camera, multiple languages) mean more channels, not bigger
  ones. `InputMaximumBitrate` must exceed the contribution bitrate or the input is rejected.
* **Origin.** MediaPackage v2 scales per channel group; you do not size it. Egress from the origin
  is limited by how much CloudFront misses, so watch `EgressRequestCount` against `Requests`.
* **Load testing.** You cannot simulate a million players cheaply, and you do not need to: test
  that the cache hit rate stays above 95% with a few hundred synthetic players (they will show the
  same request pattern), and rely on CloudFront for the rest. Rehearse the *operations* instead.

## Security controls

| Layer | Control |
|---|---|
| Contribution | MediaLive input security group allowlists the encoder CIDR; RTMP stream names are not guessable defaults; use SRT (passphrase) or MediaConnect (Direct Connect) when the feed is sensitive |
| Encoder | Channel role scoped to one MediaPackage channel, one bucket, one key and its own log group; trust policy limited to this account; no VPC, SSM or MediaConnect permissions because none are used |
| Origin | Origin endpoint policies allow `mediapackagev2:GetObject`/`GetHeadObject` only to `cloudfront.amazonaws.com` acting for this distribution (`AWS:SourceArn`); no anonymous access |
| CDN | TLS 1.2+ (custom domain), HTTP/3, CORS headers from a managed policy, signed URLs/cookies via a key group when `SigningPublicKeyPem` is set, CloudFront-scope WAF (rate + reputation) in us-east-1, Shield Standard |
| Content | DRM for paid/premium content: MediaPackage v2 encrypts segments with keys from a SPEKE v2 (CPIX) key provider (Widevine, PlayReady, FairPlay) - configured on the endpoint's `Segment.Encryption`, not templated here because it requires a key server URL, role and certificate |
| Data at rest | Media bucket, alarm topic, scheduler DLQ and log groups encrypted with the pattern's CMK; bucket policy denies non-TLS; public access blocked |
| Operations | Start/stop through IAM-controlled API calls (CLI or Scheduler role scoped to one channel); every state change is notified |

Signed URLs in one paragraph: your entitlement service checks the viewer (ticket, subscription,
country), then signs the playback URL (or sets three signed cookies) with the private key whose
public half is in the key group. CloudFront rejects unsigned or expired requests with 403 at the
edge, so a leaked URL dies with its expiry. Signed cookies suit HLS/DASH better than signed URLs
because a manifest references hundreds of segment URLs.

Not included deliberately: DRM (needs a key provider), Shield Advanced, geo restriction
(`Restrictions.GeoRestriction` on the distribution, one line when you need it), and a second CDN.

## Cost model

Indicative, `us-east-1`, on-demand list prices, excluding taxes. Live streaming cost has two
parts: a small standing cost and a large per-event cost dominated by CDN egress.

**Standing cost (nothing running):**

| Component | dev | prod | Notes |
|---|---|---|---|
| MediaLive channel + input (IDLE) | 0 | 0 | Billed per hour only while RUNNING (check the pricing page for idle-input exceptions of other input types) |
| MediaPackage v2 (no traffic) | 0 | 0 | Billed per GB ingested and egressed |
| CloudFront (no traffic) | 0 | 0 | Additional real-time metrics ≈ 2-3/month |
| AWS WAF (us-east-1) | ≈ 7 | ≈ 7 | Web ACL 5 + rules 1 each; count mode still costs |
| CloudWatch alarms + composite + dashboard | ≈ 5 | ≈ 6 | ~13 alarms x 0.10, composite 0.50, dashboard 3 |
| KMS, SNS, SSM, S3 (slate) | ≈ 2 | ≈ 2 | |
| **Total per month, idle** | **≈ USD 10-15** | **≈ USD 15-20** | |

**Per event, worked example: 1,000,000 concurrent viewers for 2 hours at an average 3 Mbps**

```
Per viewer:   3 Mbit/s x 7,200 s = 21,600 Mbit = 2,700 MB ≈ 2.7 GB
Audience:     2.7 GB x 1,000,000 = 2.7 PB delivered by CloudFront in two hours

CloudFront data transfer out (US/EU tiers, list): 
  first 10 TB @ 0.085 =    850      next 40 TB @ 0.080 =  3,200
  next 100 TB @ 0.060 =  6,000      next 350 TB @ 0.040 = 14,000
  next 524 TB @ 0.030 = 15,720      remaining 1,676 TB @ 0.025 = 41,900
  ≈ USD 81,700
CloudFront HTTPS requests: ~0.5 req/s per viewer (manifest + segment every 4 s)
  = 3,600 per viewer x 1,000,000 = 3.6 billion @ 0.010 per 10,000 ≈ USD 3,600
AWS WAF: 3.6 billion requests @ 0.60 per million ≈ USD 2,200 (rate rule + reputation list)
MediaLive: STANDARD channel, HD input + 4 video outputs + audio, ≈ USD 3-4 per hour
  x 5 hours (rehearsal, event, buffer) ≈ USD 20
MediaPackage v2: ingest ≈ 10 Mbit/s x 5 h ≈ 22 GB; origin egress = cache misses only,
  ≈ 100-500 GB behind Origin Shield -> ≈ USD 10-30
Origin Shield: per 10,000 requests to the shield, negligible at 99% edge hit rate
Total (list) ≈ USD 87,000, of which 98% is CDN egress
```

Cost levers, in order of impact:

1. **CloudFront private pricing.** Commitments above ~10 TB/month get negotiated rates; events of
   this size routinely pay a fraction of list. Talk to your account team weeks ahead.
2. **Bitrate ladder caps.** The average viewer bitrate (3 Mbps here) is set by the ladder and the
   audience's devices, not by the video. Capping the top rendition at 5 Mbps instead of 8 and
   using HEVC/AV1 for capable devices can cut egress by 30-40%.
3. **Price class.** `PriceClass_All` is right for a global eclipse; a national final may be fine
   with `PriceClass_100`/`200`.
4. **Encoder hours.** Start 30-60 minutes before, stop right after (the schedules). Use
   SINGLE_PIPELINE for rehearsals that do not test redundancy.
5. **Do not log every request.** Standard logs for 3.6 billion requests cost more than the
   encoder. Use sampled real-time logs (1-5%) for QoE analysis.

## Observability

**Metrics that matter, by stage**

| Stage | Metric | Healthy looks like | Alarm in layer 30 |
|---|---|---|---|
| Contribution | `AWS/MediaLive InputVideoFrameRate` (per pipeline) | Steady 25/30/50/60 | < 1 fps for 2 min |
| Contribution | `AWS/MediaLive NetworkIn` | Steady at the contribution bitrate | Dashboard only |
| Encode | `AWS/MediaLive ActiveAlerts` | 0 | > 0 for 2 min (pipeline 0; pipeline 1 in prod) |
| Encode | `AWS/MediaLive DroppedFrames` | 0 | > 0 for 3 min |
| Encode → origin | `AWS/MediaLive Output4xxErrors` + `Output5xxErrors` | 0 | > 0 (2 of 3 min) |
| Cost | `AWS/MediaLive ActiveOutputs` | Present only during the event | ≥ 1 for `MaxEventDurationHours` consecutive hours |
| Origin | `AWS/MediaPackage EgressRequestCount` (StatusCode 5xx) | 0 | > 10/min (3 of 5) per endpoint |
| Origin | `AWS/MediaPackage EgressResponseTime` p99 | < 200 ms | > 1,000 ms |
| Origin | `AWS/MediaPackage IngressBytes` | ≈ ladder bitrate | Dashboard only |
| CDN | `AWS/CloudFront 5xxErrorRate` | < 0.1% | > 1% (3 of 5), us-east-1 only |
| CDN | `AWS/CloudFront OriginLatency` p99 (additional metrics) | < 300 ms | > 1,000 ms |
| CDN | `AWS/CloudFront CacheHitRate` | > 95% at scale | < 85% for 15 min |

**Composite alarm.** `<project>-<env>-STREAM-UNHEALTHY` = any of {encoder alerts p0, no input
frames, output errors, origin 5xx (either endpoint), CDN 5xx rate}. Page the control room on this;
the rest is diagnosis.

**Events.** `MediaLive Channel State Change` (STARTING/RUNNING/STOPPING/STOPPED) and
`MediaLive Channel Alert` (SET/CLEARED with alert type and pipeline) are forwarded to the alarm
topic with a human-readable message. These arrive in seconds and often before any metric alarm.

**Logs.** MediaLive writes encoder logs to the `ElementalMediaLive` log group (created by MediaLive
on first start; set retention once with `aws logs put-retention-policy --log-group-name
ElementalMediaLive --retention-in-days 30`). CloudFront standard logs (v2) go to
`/<project>/<env>/live-streaming/cloudfront` only when `EnableAccessLogs=true` in us-east-1.

**Quality of experience.** Server-side metrics cannot see rebuffering. For QoE, either enable
CloudFront real-time logs (sampled, to Kinesis Data Streams) and analyse response time, status and
rendition per viewer, or collect player beacons (hls.js/dash.js expose buffer and bitrate switch
events) into the [real-time streaming](../08-real-time-streaming/) pattern. CloudFront regions are not
in this pattern's dashboard; add the additional metrics by country when the audience is global.

## Deployment

Prerequisites:

* AWS CLI v2, permissions to create MediaLive, MediaPackage, CloudFront, WAF, IAM, KMS, SNS,
  Scheduler resources (admin in a sandbox account is simplest).
* A contribution encoder to test with. OBS Studio works: Settings → Stream → Custom, Server
  `rtmp://<endpoint-ip>:1935/live`, Stream key `primary`. Your public IP goes into `ContributorCidr`.
* Optional: Route 53 hosted zone + ACM certificate in us-east-1 for a custom playback domain;
  an RSA-2048 key pair for signed URLs; a PNG slate uploaded to the media bucket.
* Region: any Region with MediaLive, MediaPackage v2 and (for Origin Shield) an Origin Shield
  location. CloudFront alarms and WAF exist only when deploying in us-east-1.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-origin-package.yaml` | `-00-origin-package` | KMS key, SNS topic, MediaPackage channel group, channel, two origin endpoints | 2 min |
| `10-ingest-encode.yaml` | `-10-ingest-encode` | Media bucket, input security group, RTMP input, channel role, MediaLive channel (IDLE), optional start/stop schedules + DLQ | 3-5 min |
| `20-delivery.yaml` | `-20-delivery` | OAC, cache policies, endpoint policies, CloudFront distribution, real-time metrics, optional key group / WAF / logs / DNS, playback URL parameters | 5-10 min |
| `30-observability.yaml` | `-30-observability` | Alarms, EventBridge rules, composite alarm, dashboard | 2 min |

Deploy dev with defaults (nobody can push until you set your IP):

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/27-live-video-streaming dev ContributorCidr=$(curl -s https://checkip.amazonaws.com)/32
```

Deploy prod (edit `parameters/prod/*.json` first: encoder CIDR, slate URI, event window, domain,
certificate, hosted zone):

```bash
scripts/deploy-pattern.sh patterns/27-live-video-streaming prod
```

Update a single layer, for example to set the event window a week before:

```bash
ONLY=10-ingest-encode scripts/deploy-pattern.sh patterns/27-live-video-streaming prod \
  AutoStartAtUtc=2026-08-12T16:30:00 AutoStopAtUtc=2026-08-12T21:00:00
```

Notes:

* Two patterns deployed with the same `ProjectName` in the same account/Region collide on export
  names (`KmsKeyArn`, `AlarmTopicArn`, `DistributionId`...). Use a different `PROJECT_NAME` per pattern.
* MediaPackage v2 channel group names are unique per account and Region; the template uses
  `<project>-<env>`.
* The channel is never started by CloudFormation. Start it with the `StartCommand` output of layer
  10 or let the schedule do it. `ScheduleDlqAlarm=true` on layer 30 adds an alarm on failed
  scheduled calls.
* If you deploy outside us-east-1 and want the CloudFront alarms, deploy layer 30 a second time in
  us-east-1 with `ONLY=30-observability` (it only needs the exports it can import; the MediaLive and
  MediaPackage alarms in that copy will have no data). Simpler: deploy the whole pattern in us-east-1.

## Validation

Functional (dev, from a laptop running OBS or FFmpeg):

```bash
STACK=app-patterns-dev-live-video-streaming
CH=$(aws cloudformation describe-stacks --stack-name $STACK-10-ingest-encode \
  --query "Stacks[0].Outputs[?OutputKey=='ChannelId'].OutputValue" --output text)
aws cloudformation describe-stacks --stack-name $STACK-10-ingest-encode \
  --query "Stacks[0].Outputs[?OutputKey=='RtmpEndpoints'].OutputValue" --output text   # rtmp://.../live/primary

# 1. Start the channel (billing starts now) and wait for RUNNING (~2 min).
aws medialive start-channel --channel-id $CH
aws medialive wait channel-running --channel-id $CH

# 2. Push a test feed (colour bars + tone) to the primary endpoint.
ffmpeg -re -f lavfi -i "testsrc2=size=1280x720:rate=30" -f lavfi -i "sine=frequency=440" \
  -c:v libx264 -preset veryfast -b:v 3000k -g 60 -keyint_min 60 -c:a aac -b:a 128k \
  -f flv "rtmp://<endpoint-ip>:1935/live/primary"

# 3. Play it. The URL is also in SSM: /app-patterns/dev/live-streaming/hls-url
HLS=$(aws cloudformation describe-stacks --stack-name $STACK-20-delivery \
  --query "Stacks[0].Outputs[?OutputKey=='HlsPlaybackUrl'].OutputValue" --output text)
curl -s "$HLS" | head        # multivariant playlist listing the renditions
ffplay "$HLS"                # or paste into Safari / https://hlsjs.video-dev.org/demo/

# 4. Prove the origin is closed: direct access to MediaPackage is refused without SigV4.
ORIGIN=$(aws cloudformation describe-stacks --stack-name $STACK-00-origin-package \
  --query "Stacks[0].Outputs[?OutputKey=='OriginHlsManifestUrl'].OutputValue" --output text)
curl -s -o /dev/null -w '%{http_code}\n' "$ORIGIN"   # 403

# 5. Cache behaviour: two requests within 2 s hit the same cached manifest.
curl -sI "$HLS" | grep -i -E 'x-cache|age'
```

Resilience (game day, do it in the rehearsal, not on the day):

```bash
# 6. Kill the contribution feed (Ctrl-C ffmpeg). Within ~10 s: MediaLive alert "RTMP Has No Video"
#    on the alarm topic, the player shows the slate (or black), no player error. Restart ffmpeg:
#    the programme resumes, the alert clears.

# 7. prod only: push to both endpoints (live/primary and live/backup), then stop the primary.
#    MediaPackage switches to pipeline 1 per segment; the player does not notice; pipeline 0
#    alarms fire, STREAM-UNHEALTHY fires (input loss on p0), viewers are fine - that is the point.

# 8. Kill switch: schedule a stop 3 minutes from now and watch the STOPPED event arrive.
ONLY=10-ingest-encode scripts/deploy-pattern.sh patterns/27-live-video-streaming dev \
  AutoStopAtUtc=$(date -u -v+3M +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -d '+3 minutes' +%Y-%m-%dT%H:%M:%S)

# 9. Stop the channel when done. Billing stops here.
aws medialive stop-channel --channel-id $CH
```

Expected observations: `ActiveOutputs` appears on the dashboard while RUNNING and disappears
after STOPPED; `CacheHitRate` climbs above 90% as soon as more than one player watches; the
delayed manifest lags `TimeDelaySeconds` behind `index.m3u8`; `EgressRequestCount 5xx` stays at 0.

## Cleanup

```bash
CH=...  # channel id from above
aws medialive stop-channel --channel-id $CH && aws medialive wait channel-stopped --channel-id $CH
# dev: the media bucket is deleted with the stack, but only if empty
aws s3 rm s3://app-patterns-dev-media-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/27-live-video-streaming dev
```

A RUNNING channel cannot be deleted; stop it first. In prod the KMS key (30-day pending deletion)
and the media bucket with the archive are retained by design.

## Variations and related patterns

* **SRT or MediaConnect contribution.** Replace the RTMP input with an SRT caller/listener input
  (encrypted, packet-loss recovery) or an AWS Elemental MediaConnect flow over Direct Connect for
  broadcast-grade contribution; MediaConnect also distributes the feed to partners.
* **Automatic input failover.** Attach two inputs (venue + backup studio) to the channel with
  `AutomaticInputFailoverSettings`; MediaLive switches on input loss or black/frozen video and the
  `PrimaryInputActive` metric tells you which is live.
* **Two Regions.** Deploy layers 00-20 in a second Region from the same encoder (four RTMP pushes)
  and put both distributions behind Route 53 failover or a player-side manifest fallback; see
  [multi-Region active-active](../15-multi-region-active-active/).
* **HEVC / AV1 ladder.** Add `H265Settings`/`Av1Settings` renditions for capable devices and let
  the player choose by codec; halves egress for the same quality.
* **DRM.** Add `Segment.Encryption` with a SPEKE v2 key provider to the endpoints; pair with
  signed cookies for entitlement.
* **Server-side ad insertion.** AWS Elemental MediaTailor between CloudFront and MediaPackage
  replaces SCTE-35 marked breaks with personalised ads.
* **VOD after the event.** Transcode the MPEG-TS archive with MediaConvert into a VOD ladder and
  serve it with the [static website with CDN](../04-static-website-cdn/) pattern.
* **Many creators instead of one event.** Amazon IVS: per-channel ingest, transcoding and
  low-latency delivery as one managed service.
* Related: [static website with CDN](../04-static-website-cdn/) (CloudFront fundamentals),
  [caching strategies](../24-caching-strategies/) (TTL design), [real-time streaming](../08-real-time-streaming/)
  (player QoE analytics), [resilience testing](../17-resilience-testing/) (game days).

## Real-world examples

* **Astronomy / science outreach:** an observatory streams a total solar eclipse to a global
  audience for four minutes of totality; `PriceClass_All`, LL-HLS for the countdown, delayed
  manifest for a partner broadcaster, archive for the documentary.
* **Sports:** a federation streams a cup final to ticket holders; signed cookies for entitlement,
  DRM for the premium rendition, two contribution paths from the stadium, second Region as a
  hedge, IEM engagement with AWS for the audience forecast.
* **Corporate:** a company's product launch keynote to customers and press; 60-second delay feed
  for the moderated Q&A page, archive published as VOD an hour later.
* **Government / public sector:** a national address or election-night results with unknown
  audience size; WAF and Shield Advanced, no signed URLs (public), archive for the record.
* **Education:** a university's graduation ceremony; single pipeline, PriceClass_100, family
  audience on TVs and phones (the 360p rendition matters more than 1080p).
* **Media / broadcast:** a broadcaster's 24/7 linear channel uses the same pattern with the
  channel permanently RUNNING and reserved MediaLive pricing instead of on-demand.

## References

* [AWS Well-Architected Framework](https://docs.aws.amazon.com/wellarchitected/latest/framework/welcome.html)
* [AWS Elemental MediaLive user guide](https://docs.aws.amazon.com/medialive/latest/ug/what-is.html)
* [MediaLive: channel classes and pipeline redundancy](https://docs.aws.amazon.com/medialive/latest/ug/pipeline-redundancy.html)
* [MediaLive: input security groups](https://docs.aws.amazon.com/medialive/latest/ug/inputsecuritygroups.html)
* [MediaLive: monitoring with CloudWatch metrics](https://docs.aws.amazon.com/medialive/latest/ug/monitoring-eml-metrics.html)
* [MediaLive: monitoring with CloudWatch events (alerts and state changes)](https://docs.aws.amazon.com/medialive/latest/ug/monitoring-eventbridge.html)
* [MediaLive: trusted entity (IAM role) requirements](https://docs.aws.amazon.com/medialive/latest/ug/trusted-entity-requirements.html)
* [AWS Elemental MediaPackage v2 user guide](https://docs.aws.amazon.com/mediapackage/latest/userguide/what-is.html)
* [MediaPackage v2: CloudWatch metrics](https://docs.aws.amazon.com/mediapackage/latest/userguide/monitoring-cloudwatch.html)
* [MediaPackage v2: origin endpoint authorization and policies](https://docs.aws.amazon.com/mediapackage/latest/userguide/endpoint-auth.html)
* [CloudFront: restrict access to a MediaPackage v2 origin (OAC)](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-mediapackage.html)
* [CloudFront: Origin Shield](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/origin-shield.html)
* [CloudFront: serving private content with signed URLs and signed cookies](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/PrivateContent.html)
* [CloudFront: additional (real-time) metrics](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/viewing-cloudfront-metrics.html)
* [CloudFront: real-time logs](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/real-time-logs.html)
* [Amazon EventBridge Scheduler: universal targets](https://docs.aws.amazon.com/scheduler/latest/UserGuide/managing-targets-universal.html)
* [HTTP Live Streaming (RFC 8216) and Low-Latency HLS](https://developer.apple.com/documentation/http-live-streaming)
* [AWS Infrastructure Event Management](https://aws.amazon.com/premiumsupport/programs/iem/)
* [Live Streaming on AWS (reference solution)](https://aws.amazon.com/solutions/implementations/live-streaming-on-aws/)
