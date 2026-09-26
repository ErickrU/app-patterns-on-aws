# Playbook: live video streaming for a rare, massive event

`Dimensions: network/CDN, compute, storage` · `Long-term fix: pattern 27` · Back to the [playbook index](README.md).

## Symptom

A one-off event with a huge, unpredictable, simultaneous audience (a solar eclipse, a championship
final, a product launch) must be streamed live. There is no second chance, the audience may be
millions, and the peak lasts minutes. The question is how to set it up so it does not fall over.

## What is really being asked

Do you understand the live video chain (contribution, encoding, packaging, origin, CDN, player), the
protocols (HLS, DASH, adaptive bitrate), why a CDN is non-negotiable at this scale, how to make every
stage redundant, how to protect the content (DRM, signed URLs, geo restriction), and how to measure
quality during the event so problems are seen before the audience tweets about them?

## Data to collect first (planning inputs)

| Input | Why | Typical source |
|---|---|---|
| Expected peak concurrent viewers and geography | Sizes CDN capacity requests, Regions and Origin Shield placement | Marketing, past events, ticket sales |
| Bitrate ladder (for example 240p to 4K) and target latency | Egress volume equals viewers x bitrate; latency drives protocol choice (standard HLS ~ 20-30 s, low-latency HLS/DASH ~ 3-5 s) | Product requirements |
| Contribution sources | Camera feeds via SRT, RTMP, RTP-FEC or Zixi; how many, from where, with what backup | Production team |
| Monetisation and rights | DRM (Widevine, PlayReady, FairPlay), geo restrictions, ad insertion, authentication | Legal, business |
| Duration and pre/post content | Slate before the event, VOD afterwards (live-to-VOD) | Production |
| Budget and cost ceiling | CDN egress is the dominant cost; know the number | Sponsor |

Ask AWS for a CloudFront capacity reservation or infrastructure event management (IEM) engagement well
in advance for very large events; edge capacity and Regional limits (MediaLive channels, MediaPackage
endpoints) must be raised before the day.

## Architecture: origin versus edge

```mermaid
flowchart LR
    CAM[Cameras / encoder<br/>SRT or RTMP, primary + backup path] --> ML[AWS Elemental MediaLive<br/>standard channel: two pipelines in two AZs<br/>ABR ladder, multi-codec]
    ML --> MP[AWS Elemental MediaPackage<br/>origin: HLS, DASH, CMAF<br/>DRM with SPEKE, time-shift, redundant ingest]
    MP --> OS[CloudFront Origin Shield<br/>one Regional cache in front of the origin]
    OS --> CF[CloudFront edge locations<br/>segments and manifests cached, HTTP/3]
    CF --> P[Players worldwide<br/>HLS.js / dash.js / native<br/>adaptive bitrate selection]
    ML --> S3[(S3 archive<br/>live-to-VOD)]
    CW[CloudWatch alarms<br/>MediaLive, MediaPackage, CloudFront] -.-> SNS[On-call]
```

* **Contribution.** Two encoders on site sending to two MediaLive inputs over different networks
  (bonded cellular plus fibre, or two ISPs). Input failover in MediaLive switches automatically when
  the primary goes silent.
* **Encoding.** MediaLive transcodes each input into an adaptive bitrate (ABR) ladder: several
  renditions at different resolutions and bitrates (and codecs: H.264 for compatibility, HEVC or AV1
  for efficiency). A standard channel runs two pipelines in two AZs, each producing the full ladder.
* **Packaging and origin.** MediaPackage receives both pipelines, packages into HLS and DASH (or CMAF
  for both), applies encryption (DRM keys via SPEKE from a key provider, or AES-128), and serves
  manifests and segments. It is the origin; it is designed to be hit only by the CDN.
* **Edge.** CloudFront caches the segments (2-6 seconds each) and manifests at hundreds of edge
  locations. A million viewers of the same segment become one request to the origin per edge, and with
  Origin Shield one request per Region. This is the whole point: the origin scales to the number of
  edge caches, not to the number of viewers. HTTP/3 and TLS 1.3 shorten start-up; Origin Shield and
  origin failover (two MediaPackage endpoints as an origin group) protect the origin.
* **Players.** Adaptive bitrate: the player measures its download speed and buffer and picks the
  rendition it can sustain, switching up or down every few segments. This is what lets a phone on
  cellular and a TV on fibre watch the same event.
* **Archive.** MediaLive or MediaPackage harvest to S3 for the VOD replay minutes after the event.

Protocols in one paragraph: **HLS** (Apple) and **DASH** (MPEG) both deliver video as a playlist
(manifest) of short media segments over plain HTTP, which is why CDNs can cache them like any file.
HLS is required for Apple devices; DASH is common elsewhere; CMAF lets one set of segments serve both.
Low-Latency HLS and DASH use partial segments to reach 2-5 seconds of glass-to-glass latency at the cost
of more requests per second. **DRM** (Widevine for Chrome/Android, PlayReady for Windows/Xbox,
FairPlay for Apple) encrypts segments and hands keys only to authorised players; **signed URLs or
cookies** on CloudFront restrict who can even fetch the segments; **geo restriction** enforces rights
by country.

## Dimensions to check

| Dimension | Risk | Mitigation |
|---|---|---|
| Network (contribution) | Venue uplink fails or is saturated | Two independent paths; SRT with FEC; MediaLive input failover; a slate to switch to |
| Network (delivery) | Edge saturated, origin overwhelmed, ISP peering congested | CloudFront with Origin Shield and capacity planning; ABR so viewers drop bitrate instead of stalling; HTTP/3 |
| Compute (encoding) | Pipeline failure, wrong ladder | Standard channel (two pipelines, two AZs); pre-event rehearsal with the real encoders |
| Storage (origin) | MediaPackage endpoint unavailable | Two endpoints or channel groups in an origin group; redundant ingest from both pipelines |
| Operating system / client | Old players, unsupported codecs | H.264 baseline rendition in the ladder; test matrix of devices |
| Application | Player misconfiguration, DRM licence server overloaded, authentication service as a bottleneck | Load-test the licence and auth path; cache tokens; fail open to a lower-security stream if the business accepts it |
| Cost | Egress at scale | Compress efficiently (HEVC/AV1 where supported), cap the top rendition, use a price class matching the audience |

## Likely failure points

| Failure | Detection | Response |
|---|---|---|
| Contribution feed lost | MediaLive `InputVideoFrameRate` drops to 0; `InputLossSeconds` | Automatic input failover; slate; on-site team switches encoder |
| One pipeline down | `ActiveAlerts` on the channel; MediaPackage ingest from one source only | Standard channel keeps the other pipeline; investigate after the event |
| Origin errors | MediaPackage `EgressResponseTime`, 5xx; CloudFront `5xxErrorRate` | Origin group failover to the second endpoint |
| Edge cache misses spike | CloudFront `CacheHitRate` falls; `OriginLatency` rises | Check cache key (query strings, headers), TTLs on manifests vs segments, Origin Shield enabled |
| Viewers buffering | Player QoE metrics (rebuffer ratio, bitrate distribution), CloudWatch RUM or a QoE vendor | ABR handles most; if widespread, reduce the top rendition or segment length |
| DRM licence failures | Licence server error rate | Scale the key provider; verify SPEKE integration before the event |
| Post-event VOD missing | Harvest job failed | Re-harvest from the MediaPackage time-shift window (set it to cover the whole event) |

## Short-term (event-day) runbook

1. T-7 days: rehearsal with real encoders, full ladder, DRM, players on all target devices; load test
   the auth and licence path; confirm quota increases and CloudFront capacity engagement.
2. T-1 day: freeze changes; start channels early (start-up takes minutes); verify both pipelines and
   both inputs; verify alarms page the right people; publish the slate.
3. T-0: watch the dashboard (input health, pipeline alerts, origin latency, cache hit rate, 5xx rate,
   viewer QoE). One person owns communication with production; one owns the AWS side.
4. Incidents: follow the failure table; never restart a channel that is serving viewers unless both
   pipelines are gone.
5. T+1 hour: harvest VOD; scale down; keep logs; write the review.

## Long-term architecture fix

The [live video streaming](../../patterns/27-live-video-streaming/) pattern deploys this chain with
MediaLive, MediaPackage, CloudFront with Origin Shield and origin failover, DRM hooks, WAF, and the
dashboards and alarms listed here, with the dev shape (single pipeline) and prod shape (standard
channel, two endpoints) switched by `Environment`. For the static parts of the event site, use the
[static website with CDN](../../patterns/04-static-website-cdn/) pattern; the site and the stream
should not share an origin.

## Automation and monitoring to add

* Alarms: MediaLive `InputLossSeconds` > 0, `ActiveAlerts` > 0, `DroppedFrames`; MediaPackage
  `IngressBytes` per pipeline (both non-zero), `EgressRequestCount` 5xx ratio; CloudFront
  `5xxErrorRate` > 1%, `CacheHitRate` < 90%, `OriginLatency` p99; licence server error rate.
* A dashboard with the chain left to right and viewer QoE (from the player SDK via CloudWatch RUM or a
  QoE vendor) as the top row.
* EventBridge rules on MediaLive alert events to the on-call channel.
* Pre-event automated checks (Step Functions): channels running, both inputs healthy, both endpoints
  answering, DRM licence round trip, CloudFront distribution deployed, alarms in OK.
* Post-event automation: harvest VOD, stop channels (they bill per hour), archive logs, produce the
  QoE report.

## Level-of-depth notes

* **Basic:** "Use a streaming server and a CDN."
* **Solid:** Describes origin versus edge, HLS/DASH and adaptive bitrate, MediaLive to MediaPackage to
  CloudFront, redundant inputs and pipelines, DRM, and a monitoring dashboard.
* **Expert:** Adds multi-codec ladders and low-latency trade-offs, Origin Shield and origin groups,
  signed URLs and geo restriction, capacity planning with AWS, rehearsal and event-day runbooks,
  quota and cost planning (egress dominates), live-to-VOD, and QoE measurement from the player, so
  quality is managed rather than hoped for.
