# 18. Hub-and-spoke networking

`Pillars: Security · Reliability` · `Complexity: high` · `Cost tier: $$$ (dev ≈ USD 1,200/month, prod ≈ USD 1,900/month before data transfer)`

One AWS Transit Gateway as the regional router, application VPCs ("spokes") that own nothing but
private subnets, and a central inspection VPC where AWS Network Firewall sees every packet that
crosses a VPC boundary before it reaches the internet, another spoke or on-premises. Egress (NAT),
AWS service endpoints and DNS are provided once, in the hub, for everybody.

## TL;DR

* A Transit Gateway (TGW) with default route table association and propagation **disabled**
  replaces the n(n-1)/2 VPC peering mesh. Two TGW route tables implement the segmentation:
  `spoke` (everything goes to inspection) and `inspection` (spoke CIDRs propagate here so
  inspected traffic finds its way back).
* Spokes have no internet gateway, NAT gateway or interface endpoints; their only non-local
  route is `0.0.0.0/0 → TGW`. A spoke is boring, cheap and cannot be misconfigured into a public
  exposure.
* The inspection VPC runs AWS Network Firewall (strict-order stateful policy, default drop with
  alerts, domain allowlist for HTTPS/HTTP egress, Suricata rules for east-west and signature
  blocking), one NAT gateway per AZ, centralised SSM/CloudWatch Logs endpoints and Route 53
  Resolver endpoints. The TGW attachment is in **appliance mode** and every subnet role has
  **one route table per AZ**: that is what keeps stateful flows symmetric.
* Route 53 Resolver DNS Firewall blocks known-bad domains in every VPC, every query is logged and
  a forwarding rule sends `corp.example.com` to on-premises DNS ([hybrid connectivity](../19-hybrid-connectivity/)).
* Alarms on firewall drops, NAT port allocation errors, TGW blackhole/no-route drops and DNS
  Firewall blocks; one dashboard that reads like a packet walk.
* Five CloudFormation layers; `Environment=prod` adds a third AZ everywhere, delete protection on
  the firewall, mutation protection and blocking mode on DNS Firewall, longer log retention.

## Problem and context

An organisation that started with one VPC now has fifteen: one per team, per environment, per
acquisition. Each has its own NAT gateways (USD 33/month each, times two AZs, times fifteen), its
own interface endpoints, its own copy of "the" security group rules, and peering connections to
whichever VPC it needed last quarter. Nobody can say which VPC can talk to which. Security wants
every byte that leaves the network inspected and logged; the network team wants to stop editing
30 route tables per new VPC; finance wants the NAT bill to stop growing with the number of teams.

VPC peering cannot fix this. A peering connection is a point-to-point link with no transitive
routing: if A peers with B and B peers with C, A still cannot reach C. Fifteen VPCs that all need
to talk to each other need 105 peerings and 105 × 2 route entries. And there is nowhere to put a
firewall, because traffic between two peered VPCs never passes through a third one.

Hub-and-spoke is the answer to "we have too many VPCs and no idea what crosses between them".

## When to use it / when not to use it

Use it when:

* You have (or will have) more than four or five VPCs in a Region, especially across accounts.
* Security or compliance requires central inspection and logging of east-west (VPC to VPC) and
  north-south (VPC to internet / on-premises) traffic, with a single egress point whose public
  IPs can be given to partners.
* You want to add on-premises connectivity once (a VPN or Direct Connect attachment to the TGW)
  and have every VPC use it: see [hybrid connectivity](../19-hybrid-connectivity/).
* The NAT and endpoint bill of many small VPCs exceeds the cost of a hub (break-even below).

Do not use it when:

* You have two or three VPCs that only need a few flows between them: VPC peering is free per
  hour (you only pay data transfer) and simpler.
* You need many Regions with segment-aware routing and would rather describe intent than manage
  TGW peering and route tables: AWS Cloud WAN is the managed alternative (see Variations).
* Every workload is serverless and uses no VPC ([serverless web app](../02-serverless-web-app/)):
  there is nothing to route.
* Latency-critical flows cannot afford the extra hops: every inspected packet crosses the TGW
  twice and the firewall once (roughly 1-2 ms of extra round-trip inside a Region).

## Architecture

```mermaid
flowchart TB
    Internet((Internet))
    OnPrem[On-premises<br/>via pattern 19]

    subgraph SpokeA["Spoke A VPC 10.1.0.0/16"]
        A1[App subnets<br/>2-3 AZs, private only]
        AT[TGW subnets /28]
    end
    subgraph SpokeB["Spoke B VPC 10.2.0.0/16"]
        B1[App subnets<br/>2-3 AZs, private only]
        BT[TGW subnets /28]
    end

    TGW{{Transit Gateway<br/>ASN 64512<br/>spoke RT / inspection RT}}

    subgraph Hub["Inspection VPC 10.100.0.0/16 (per AZ: 4 subnets, 4 route tables)"]
        HT[TGW subnet<br/>appliance mode]
        FW[Firewall subnet<br/>Network Firewall endpoint]
        EP[Endpoint subnet<br/>SSM/Logs endpoints<br/>Resolver in/out]
        PUB[Public subnet<br/>NAT gateway]
        IGW[Internet gateway]
    end

    R53[Route 53 private hosted zones<br/>ssm. ssmmessages. ec2messages. logs.]
    DNSFW[Resolver DNS Firewall<br/>blocked domain list]
    CW[CloudWatch<br/>alert + flow logs, query logs<br/>alarms, dashboard]

    A1 --> AT --> TGW
    B1 --> BT --> TGW
    TGW --> HT --> FW
    FW -->|inspected, internet-bound| PUB --> IGW --> Internet
    FW -->|inspected, to another spoke| HT
    FW -->|to endpoints| EP
    TGW -.->|VPN / Direct Connect attachment| OnPrem
    R53 -.-> SpokeA
    R53 -.-> SpokeB
    DNSFW -.-> SpokeA
    DNSFW -.-> SpokeB
    FW -.-> CW
```

Routing, one line per hop (AZ `a` shown; `b` and `c` are identical with their own endpoint and
NAT gateway):

```
Spoke A app subnet RT      0.0.0.0/0        -> tgw
TGW "spoke" RT             0.0.0.0/0        -> inspection VPC attachment   (static, layer 20)
Inspection tgw-subnet RT a 0.0.0.0/0        -> firewall endpoint a
   Network Firewall: stateless -> stateful (strict order) -> pass / drop+alert
Inspection firewall RT a   10.0.0.0/8       -> tgw                          (east-west, back to spokes)
                           0.0.0.0/0        -> nat gateway a                (north-south)
Inspection public RT a     0.0.0.0/0        -> internet gateway
                           10.0.0.0/8       -> firewall endpoint a          (return traffic re-inspected)
Inspection endpoint RT a   10.0.0.0/8       -> firewall endpoint a          (endpoint replies to spokes)
TGW "inspection" RT        10.1.0.0/16      -> spoke A attachment           (propagated, layer 10)
                           10.2.0.0/16      -> spoke B attachment           (propagated, layer 10)
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| AWS Transit Gateway | Regional hub router. Two route tables (`spoke`, `inspection`) implement "everything from a spoke goes to inspection, inspected traffic goes back to the right spoke". ECMP for VPN, DNS support, security group referencing. | Transitive routing, thousands of attachments, route tables as segmentation domains, one attachment per VPC instead of n-1 peerings. | VPC peering (no transitive routing, no inspection point); AWS Cloud WAN (multi-Region, policy-driven, built on TGW technology). |
| AWS Network Firewall | Stateful inspection of every inter-VPC and internet-bound flow: domain allowlist (TLS SNI / HTTP Host), Suricata rules for east-west allow and signature drops, default drop with alerts. One endpoint per AZ in the inspection VPC. | Managed, scales to 100 Gbps per AZ, Suricata-compatible so existing IDS rules and managed threat feeds work, logs to CloudWatch with the verdict per flow. | Third-party firewall appliances behind a Gateway Load Balancer; security groups and NACLs only (no L7 visibility, no central logging). |
| Amazon VPC (spokes) | Private application subnets in 2-3 AZs, dedicated /28 TGW subnets, default route to the TGW, S3 gateway endpoint, flow logs. No IGW, no NAT. | A spoke that cannot reach the internet on its own cannot be misconfigured into a public exposure. | Per-VPC NAT and endpoints (decentralised; compare costs below). |
| Amazon VPC (inspection) | Hosts the firewall endpoints, TGW attachment in appliance mode, NAT gateways, centralised interface endpoints, Resolver endpoints. Four subnet roles, each with one route table per AZ. | Isolating infrastructure from applications keeps route tables small and reviews simple. | Separate egress VPC and inspection VPC (two hops, more cost; see Variations). |
| NAT gateway (per AZ) | Centralised egress for every spoke. The Elastic IPs are the addresses partners allowlist. | Managed, 100 Gbps, 55,000 connections per destination. One per AZ is mandatory here for flow symmetry (explained below). | NAT instances (cheaper at low volume, you patch them); IPv6 egress-only internet gateway. |
| VPC interface endpoints (central) | SSM, SSM Messages, EC2 Messages and CloudWatch Logs endpoints in the hub, shared through private hosted zones associated with every spoke. | One set of endpoints for N VPCs divides the hourly cost by N and gives one place to attach endpoint policies. | Per-VPC endpoints; going through the firewall and NAT to the public API (works, costs NAT/firewall GB). |
| Amazon Route 53 (private hosted zones) | Zones named `ssm.<region>.amazonaws.com` etc. with alias records to the central endpoints, associated with hub and spokes. | The only way to make a spoke resolve a public service name to a private endpoint in *another* VPC. | Route 53 Profiles (associates zones and rules to many VPCs at once, paid). |
| Route 53 Resolver endpoints | Inbound (on-premises resolves AWS private names) and outbound (spokes resolve `corp.example.com` through a forwarding rule) in the hub endpoint subnets. | Hybrid DNS without running DNS servers; rules are shareable with RAM. | Self-managed DNS forwarders on EC2. |
| Route 53 Resolver DNS Firewall | Domain denylist evaluated on every query in every VPC; BLOCK (NXDOMAIN) in prod, ALERT in dev. | Stops malware beacons and DNS exfiltration at the lookup, before Network Firewall would see a packet. | Network Firewall domain rules only (sees the connection, not the lookup). |
| Route 53 Resolver query logging | Every DNS query of every VPC with source instance, answer and DNS Firewall verdict, to CloudWatch Logs. | The first question in an incident is "who resolved that domain?". | Query logs to S3 + Athena for very high volume. |
| AWS RAM (optional) | Shares the TGW with the Organization so spoke VPCs in other accounts can attach. | Central routing with decentralised VPC ownership. | Manual cross-account attachment acceptance per account. |
| Amazon VPC IPAM (optional) | Free-tier IPAM with a top-level pool for `10.0.0.0/8` and a regional pool; VPCs can allocate non-overlapping CIDRs from it. | Overlapping CIDRs are the most expensive mistake in a hub-and-spoke network (they cannot be routed). | A spreadsheet (until it is wrong). |
| Amazon CloudWatch | Firewall alert/flow logs, VPC flow logs, DNS query logs, metric filters, 8-10 alarms, dashboard. | Native metrics for TGW, firewall, NAT and Resolver; Logs Insights across all logs. | Third-party SIEM fed from the same log groups. |
| AWS Lambda (custom resource) | Resolves "which firewall endpoint is in AZ a" because the firewall's `EndpointIds` attribute is an unordered list. | Without it CloudFormation cannot build the per-AZ routes. | Creating the routes with the CLI after deployment (manual, drifts). |

## Request and data flow

**North-south: an instance in spoke A (AZ a) calls `https://api.github.com`**

1. The instance resolves `api.github.com` through the VPC resolver (`10.1.0.2`). DNS Firewall
   evaluates the name against the blocked domain list (allowed), the query is logged.
2. The packet leaves the app subnet; the only matching route is `0.0.0.0/0 → tgw`. It enters the
   TGW through the spoke A attachment ENI in AZ a.
3. The TGW consults the route table *associated with the source attachment*: the `spoke` table.
   Its only route is `0.0.0.0/0 → inspection attachment`. Because the inspection attachment has
   appliance mode enabled, the TGW picks the ENI in AZ a and will keep this flow in AZ a for its
   whole life.
4. The packet arrives in the inspection VPC's TGW subnet a, whose route table says
   `0.0.0.0/0 → firewall endpoint a`.
5. Network Firewall (stateless engine) forwards to the stateful engine. Strict order: Suricata
   group first (no match for outbound 443 to the internet), then the domain allowlist. The TCP
   handshake is allowed through (`drop_established` only drops *established* flows), the first
   TLS packet carries the SNI `api.github.com`, which matches `.github.com` → **pass**. Had it
   been `example.org`, the flow is dropped and an ALERT log line is written.
6. The firewall endpoint hands the packet to the firewall subnet a route table:
   `0.0.0.0/0 → NAT gateway a`. The NAT gateway translates the source to its Elastic IP and
   sends the packet through the internet gateway.
7. The response comes back to NAT gateway a in public subnet a. The public route table says
   `10.0.0.0/8 → firewall endpoint a`: the response is inspected by the **same** engine that
   holds the flow state (this is why NAT and firewall must be in the same AZ).
8. The firewall subnet a route table sends `10.1.0.0/16` to `10.0.0.0/8 → tgw`. The TGW consults
   the `inspection` table, which learned `10.1.0.0/16 → spoke A attachment` by propagation, and
   delivers the packet to spoke A in AZ a.

**East-west: spoke A calls an internal API in spoke B on port 443**

1. Steps 1-5 as above; the Suricata rule `pass tcp 10.0.0.0/8 any -> 10.0.0.0/8 [443,8443]`
   matches, so the flow is allowed regardless of the domain allowlist.
2. The firewall subnet route table matches `10.0.0.0/8 → tgw` (more specific than the default).
   The TGW `inspection` table has `10.2.0.0/16 → spoke B attachment`; the packet is delivered to
   spoke B, same AZ.
3. Spoke B's reply follows `0.0.0.0/0 → tgw`, the `spoke` table sends it to inspection, appliance
   mode keeps it in AZ a, the same firewall engine matches the existing flow, and the
   `inspection` table returns it to spoke A. Spoke-to-spoke traffic that is not allowed by a rule
   (SSH, RDP, a database port) is dropped and logged.

**Why appliance mode and one route table per AZ**

Without appliance mode the TGW chooses the inspection ENI in the AZ of the *sender* for each
direction. For a flow from spoke A in AZ a to spoke B in AZ b, the request would be inspected by
the engine in AZ a and the reply by the engine in AZ b, which has never seen the flow and drops
it (`StreamExceptionPolicy: DROP`). Appliance mode hashes the 5-tuple and pins both directions
to one AZ. Inside the inspection VPC the same principle requires that the TGW subnet, the
firewall subnet, the public subnet and the endpoint subnet of AZ x all point at the firewall
endpoint and NAT gateway of AZ x, hence four route tables per AZ instead of four route tables in
total. A single "shared" route table cannot express "the endpoint in *my* AZ".

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** firewall alert and flow logs, VPC flow logs and DNS query
  logs land in CloudWatch Logs with retention; metric filters turn DNS Firewall verdicts into
  metrics; the dashboard shows TGW, firewall, NAT and DNS in one page.
* **OPS 5 (flow into production):** adding a spoke changes nothing in the hub; the firewall
  policy is code-reviewed like any change and tested in `dev`, where DNS Firewall alerts instead
  of blocking.
* **OPS 6 (deployment risk):** a bad rule is rolled back by a stack update;
  `FirewallPolicyChangeProtection` is off so CloudFormation can swap the policy.
* **OPS 10 (events):** every alarm description names the first log to open.

### Security

* **SEC 4 (detection):** default drop **with alert** means every denied flow produces evidence;
  DNS query logs answer "who resolved that domain"; flow logs at 1-minute aggregation correlate
  with firewall alerts.
* **SEC 5 (network protection):** spokes have no internet gateway; all inter-VPC traffic passes
  a stateful firewall; egress is limited to an explicit domain allowlist; DNS Firewall blocks
  known-bad names; security groups can reference groups in other spokes through the TGW.
* **SEC 6 (compute protection):** centralised SSM endpoints mean instances are managed through
  Session Manager without inbound ports, from any spoke.
* **SEC 8 (data at rest):** every log group uses the pattern's KMS key.
* **SEC 9 (data in transit):** only approved destinations receive TLS from the network;
  clear-text management protocols (FTP, Telnet, RDP, SSH) are dropped at the edge.
* **SEC 10 (incident response):** DNS Firewall and the Suricata group are the two places to add
  an indicator of compromise in minutes, for every VPC at once; account-level detection lives in
  the [security baseline](../20-security-baseline/).

### Reliability

* **REL 1 (quotas):** the defaults that matter are 5,000 attachments per TGW, 10,000 routes per
  TGW route table, 20 route tables per TGW, 50 routes per VPC route table (raise to 1,000) and
  the firewall rule group capacity (fixed at creation: 100 and 200 here). Watch `BytesDropCountNoRoute`.
* **REL 2 (network topology):** non-overlapping CIDRs (IPAM optional), two AZs everywhere and
  three in prod, one firewall endpoint and one NAT gateway per AZ, dedicated TGW subnets.
* **REL 6 (monitoring):** alarms on firewall drops, NAT port allocation, TGW blackhole and
  no-route drops, DNS blocks.
* **REL 10/REL 11 (fault isolation, component failure):** an AZ failure removes that AZ's
  firewall endpoint and NAT gateway; the TGW re-hashes new flows to surviving AZs (existing flows
  in the failed AZ are lost, as with any stateful device). Endpoints, NAT gateways and Resolver
  ENIs are managed and self-healing within an AZ.
* **REL 13 (DR):** a second Region is a second hub; connect them with TGW peering or Cloud WAN and
  advertise summary routes (see [multi-Region active-active](../15-multi-region-active-active/)).

### Performance Efficiency

* **PERF 4 (networking):** TGW attachments burst to 50 Gbps, the firewall and NAT gateways to
  100 Gbps per AZ; MTU is 8,500 bytes on the TGW path (1,500 towards the internet). Only
  *inter*-VPC traffic pays the two extra hops, so keep chatty tiers inside one VPC.
* **PERF 1 (selection):** DNS Firewall and the domain allowlist do L7 filtering without a proxy
  in the data path; the S3 gateway endpoint keeps bulk data off the firewall and NAT.

### Cost Optimization

* **COST 5/COST 8 (service selection, data transfer):** the cost table shows the hourly floor
  (~USD 1,200/month in dev) and the per-GB stack (TGW 0.02 + firewall 0.065 + NAT 0.045).
  Centralisation wins on hourly cost with many spokes; inspection is a control, not a saving;
  S3 gateway endpoints and centralised interface endpoints remove the avoidable GB charges.
* **COST 6 (right number):** the firewall rule group capacity, the number of Resolver endpoint
  IPs and the number of centralised endpoints are parameters and conditions, not constants.
* **COST 3 (monitoring):** everything is tagged `Project`, `Environment`, `Pattern`; TGW data
  processing appears per attachment in Cost Explorer.

### Sustainability

* **SUS 2 (align to demand):** two AZs and shorter log retention in non-prod; shared managed
  infrastructure instead of one NAT and one endpoint set per VPC.
* **SUS 4 (data management):** flow-log retention is short (14 days dev, 90 prod); alerts and
  DNS logs are what you keep longer.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Firewall endpoint in one AZ unavailable | New flows from that AZ fail until the TGW re-hashes; existing flows in that AZ drop | `DroppedPackets`/`PassedPackets` for the AZ go to zero, firewall drops alarm on the other AZs | Appliance mode + per-AZ symmetric routing: the other AZs keep working; Network Firewall replaces the endpoint automatically |
| NAT gateway failure in one AZ | Internet egress from that AZ | NAT `PacketsDropCount`, `ErrorPortAllocation`, application timeouts | One NAT per AZ (mandatory here); AWS replaces the NAT; flows re-establish |
| Firewall rule change drops legitimate traffic | Every spoke, immediately | Firewall drops alarm, alert log shows the signature and destination | Test in `dev` first (same templates); roll back the rule group with a stack update; `dev` DNS Firewall runs in ALERT mode |
| Domain not on the allowlist (new dependency) | One application | ALERT log `event.alert.action = blocked`, `tls.sni` shows the name | Add the domain to `AllowedEgressDomains` and update layer 20 (minutes) |
| Spoke added without propagation | Return traffic to the new spoke has no route | `BytesDropCountNoRoute` alarm | Layer 10 always creates association + propagation together; Reachability Analyzer shows the missing hop |
| Attachment deleted while routes reference it | Traffic to that CIDR blackholed | `BytesDropCountBlackhole` alarm | Static routes become blackholes; remove them or restore the attachment |
| Overlapping CIDR between a new spoke and an existing one | The new spoke is unreachable from the hub (TGW rejects the overlapping propagation) | Propagation fails, `describe-transit-gateway-route-tables` shows one CIDR | IPAM pool allocation prevents it; otherwise re-address (NAT tricks are not supported through TGW) |
| DNS Firewall blocks a legitimate domain (false positive) | Resolution fails in every VPC | `DnsFirewallBlockedQueries` metric, query logs show `query_name` | Remove from `BlockedDomains`; in prod `MutationProtection` prevents accidental deletion of the association |
| Whole AZ down | 1/2 (dev) or 1/3 (prod) of inspection and egress capacity | Everything for that AZ flat-lines | Other AZs carry the load; TGW hashes new flows away from the failed AZ |
| Regional outage | Whole hub | All alarms | Not covered here: build a second hub in another Region and peer them (DR patterns 12-15) |

Recovery objectives as shipped: **RTO ≈ seconds to 1-2 minutes** for an AZ-level failure (new
flows re-hash, existing flows reconnect), **RPO not applicable** (no data at rest beyond logs).
Rule mistakes are recovered by a stack rollback in 2-5 minutes.

## Scaling and performance

* **Transit Gateway.** Bandwidth is per attachment (50 Gbps burst per VPC attachment, 1.25 Gbps
  per VPN tunnel, ECMP adds tunnels); 10,000 routes per route table, so prefer summary routes;
  5,000 attachments per TGW. More Regions = more TGWs peered (or Cloud WAN).
* **Network Firewall.** Scales automatically to 100 Gbps per AZ endpoint; put an endpoint in
  every AZ that has workloads. Rule group capacity is fixed at creation (100 and 200 here): size
  it for the rules of two years from now. Inspection adds well under a millisecond.
* **NAT gateways.** 100 Gbps each and 55,000 simultaneous connections per destination IP:port
  per Elastic IP; `ErrorPortAllocation` means more EIPs on the NAT (up to 8) or connection
  pooling on the client.
* **Resolver and interface endpoints.** ~10,000 DNS queries per second per Resolver ENI; 10 Gbps
  (burst 100) per interface endpoint ENI. One ENI per AZ is enough for most fleets.
* **Adding a spoke.** Copy the spoke A resources with a new CIDR (or attach from another account
  through the RAM share), associate/propagate its attachment in the hub, then add its VPC id to
  the private hosted zones, forwarding rule, query-log and DNS Firewall associations (layers 30
  and 40). Nothing changes in the firewall or NAT layers.

## Security controls

| Layer | Control |
|---|---|
| Segmentation | TGW default association/propagation disabled; spokes propagate only into the `inspection` table, so spoke-to-spoke traffic cannot bypass the firewall; add `prod` / `nonprod` / `shared` tables for stricter domains (a nonprod table without a route to prod CIDRs makes prod unreachable from nonprod by construction) |
| Internet exposure | One internet gateway (inspection VPC); spokes have none and cannot create a public path without a route to an IGW that does not exist in their VPC |
| Egress filtering | Domain allowlist on TLS SNI and HTTP Host (default drop); Suricata drops for FTP/SSH/Telnet/RDP to the internet; alert on external DNS servers; default `drop_established` + `alert_established` for everything else |
| East-west | Suricata pass rules for HTTPS/DNS/ICMP between private ranges; anything else between spokes is dropped and logged; security groups still apply inside each spoke |
| DNS | DNS Firewall denylist in every VPC (BLOCK in prod), query logging, Resolver endpoints only accept 53 from private ranges |
| Endpoints | Central interface endpoints accept 443 only from private ranges; attach endpoint policies (for example `aws:PrincipalOrgID`) to scope which principals may use them |
| Protections | Firewall delete protection and subnet change protection in prod; DNS Firewall association mutation protection in prod; TGW attachments are not auto-accepted unless you opt in |
| Keys and logs | All log groups encrypted with the pattern's CMK; flow logs for every VPC; firewall alert + flow logs; DNS query logs |
| Multi-account | RAM share of the TGW to the Organization only (`AllowExternalPrincipals: false`); route tables stay in the hub account |

Not included, to keep the pattern deployable in a fresh account: TLS inspection (decrypt with an
ACM certificate; doubles firewall cost and needs the CA on every client), AWS managed Suricata
rule groups for threat signatures (add their ARNs to `StatefulRuleGroupReferences`), DNS Firewall
AWS managed domain lists (ids are account-specific: `aws route53resolver list-firewall-domain-lists`)
and GuardDuty (see [security baseline](../20-security-baseline/)).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out. Use the
[AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (2 AZs, as shipped) | prod (3 AZs, as shipped) | Notes |
|---|---|---|---|
| Transit Gateway attachments | 3 x ≈ 36 = 108 | 3 x ≈ 36 = 108 | 0.05/h per attachment + 0.02/GB processed (charged on the sending attachment) |
| AWS Network Firewall endpoints | 2 x ≈ 288 = 576 | 3 x ≈ 288 = 864 | 0.395/h per endpoint + 0.065/GB inspected; the largest line item |
| NAT gateways | 2 x ≈ 33 = 66 | 3 x ≈ 33 = 99 | 0.045/h + 0.045/GB processed |
| Interface endpoints (4 services) | 4 x 2 x ≈ 7.3 = 58 | 4 x 3 x ≈ 7.3 = 88 | 0.01/h per AZ + 0.01/GB; divided by the number of spokes that use them |
| Route 53 Resolver endpoints | 2 endpoints x 2 IPs x ≈ 91 = 365 | 2 x 3 x ≈ 91 = 548 | 0.125/h per ENI; the second-largest item, size the IP count deliberately |
| DNS Firewall | ≈ 5 | ≈ 20 | 0.60 per million queries (first 1 billion), domain lists included |
| Resolver query logs, firewall logs, flow logs | ≈ 15 | ≈ 60 | 0.50/GB ingested; flow logs dominate |
| CloudWatch alarms, dashboard, KMS | ≈ 6 | ≈ 8 | |
| **Hourly floor total** | **≈ USD 1,200** | **≈ USD 1,800** | plus per-GB charges below |
| Per GB through inspection to the internet | 0.02 (TGW) + 0.065 (firewall) + 0.045 (NAT) = 0.13/GB | same | 1 TB/month ≈ USD 130; S3 and interface endpoints avoid it |
| Per GB spoke-to-spoke | 0.02 (TGW) + 0.065 (firewall) + 0.01 cross-AZ if applicable | same | |

Break-even and levers:

1. **Centralised vs per-VPC NAT.** Per-VPC NAT costs ≈ USD 66/month per VPC (two AZs) plus
   0.045/GB. Centralised NAT costs ≈ USD 66-99/month once, plus 0.045/GB, plus 0.02/GB of TGW
   processing. Hourly cost breaks even at two spokes; per GB, centralised is always 0.02 more.
   With 20 spokes pushing 500 GB each: per-VPC ≈ 1,320 + 450 = 1,770; centralised ≈
   99 + 450 + 200 = 749, and you get one set of egress IPs.
2. **Centralised vs per-VPC interface endpoints.** Four endpoints in two AZs cost ≈ USD 58/month
   per VPC; five spokes = 290 decentralised vs 58 centralised (plus 0.02/GB). Break-even at two
   spokes; endpoint-heavy accounts (20+ services) benefit most.
3. **Inspection** (USD 576-864/month + 0.065/GB) is a control, not a lever. Reduce inspected GB
   with S3 gateway endpoints and by keeping intra-VPC traffic inside the VPC.
4. Destroy `dev` at night; keep Resolver endpoints at two IPs until `InboundQueryVolume` nears
   10,000 queries/second per IP; drop firewall FLOW logs in dev if the log bill matters.

## Observability

**Metrics that matter**

| Component | Metric (namespace) | Healthy looks like | Alarm in layer 40 |
|---|---|---|---|
| TGW | `BytesDropCountBlackhole`, `BytesDropCountNoRoute` | 0 | > 0 in 5 min |
| Network Firewall | `PassedPackets`, `DroppedPackets`, `RejectedPackets` per AZ (`AWS/NetworkFirewall`) | Drops low and flat | Drops > 500 (dev) / 2,000 (prod) in 5 min per AZ |
| NAT | `ErrorPortAllocation`, `PacketsDropCount`, `ActiveConnectionCount` (`AWS/NATGateway`) | 0 errors | Port allocation errors > 0 for 3 of 5 min |
| Resolver | `InboundQueryVolume`, `OutboundQueryVolume` (`AWS/Route53Resolver`) | Follows business hours | - (dashboard) |
| DNS Firewall | `DnsFirewallBlockedQueries`, `DnsFirewallAlertedQueries` (metric filters) | Near 0 | > 50 (dev 20) in 5 min |

**Logs.** `/<project>/<env>/network-firewall/alert` (every drop/alert with signature, SNI, host,
5-tuple), `/<project>/<env>/network-firewall/flow` (every flow), `/<project>/<env>/vpc/flow-logs/{spoke-a,spoke-b,inspection}`,
`/<project>/<env>/dns/resolver-query-logs` (query name, type, answer, source instance, firewall
verdict).

Useful Logs Insights queries:

```
# Which destinations are being dropped, by whom
fields @timestamp, event.src_ip, event.tls.sni, event.http.hostname, event.dest_ip, event.alert.signature
| filter event.alert.action = "blocked"
| stats count() as drops by event.src_ip, coalesce(event.tls.sni, event.http.hostname, event.dest_ip) as dest
| sort drops desc | limit 25

# Domains a specific instance resolved in the last hour (incident triage)
fields @timestamp, query_name, rcode, firewall_rule_action
| filter srcids.instance = "i-0123456789abcdef0" | sort @timestamp desc
```

**Dashboard** `<project>-<env>-hub-and-spoke`: TGW bytes per attachment and drops, firewall
passed/dropped per AZ with a top-blocked-flows table, NAT bytes and errors, Resolver volume and
DNS Firewall verdicts with a top-blocked-names table.

**Traces.** Not applicable; for path analysis use VPC Reachability Analyzer (USD 0.10 per run).

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources (admin in a sandbox account is simplest),
  including the `logs:CreateLogDelivery` family used for vended logs.
* A Region with at least three AZs for `prod`; quotas for 3 VPCs and 2-3 Elastic IPs.
* Optional: an AWS Organization and RAM sharing enabled
  (`aws ram enable-sharing-with-aws-organization` from the management account).

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-transit-gateway.yaml` | `-00-transit-gateway` | TGW, two TGW route tables, optional RAM share and IPAM, KMS key, alarm topic | 3-5 min |
| `10-spoke-vpcs.yaml` | `-10-spoke-vpcs` | Two spoke VPCs, subnets, routes, attachments + association + propagation, S3 endpoints, flow logs | 5-8 min |
| `20-inspection-vpc.yaml` | `-20-inspection-vpc` | Inspection VPC, rule groups, policy, firewall (5-10 min on its own), endpoint lookup, appliance-mode attachment, spoke default route, per-AZ route tables | 12-18 min |
| `30-egress.yaml` | `-30-egress` | IGW, NAT gateways, public route tables, firewall default routes, central endpoints + private hosted zones | 5-8 min |
| `40-dns-observability.yaml` | `-40-dns-observability` | Resolver endpoints, forwarding rule, query logging, DNS Firewall, alarms, dashboard | 6-10 min |

Deploy dev with defaults (use a `PROJECT_NAME` that no other pattern in the account uses, because
export names are `${ProjectName}-${Environment}-*` and would collide):

```bash
export AWS_REGION=us-east-1
export PROJECT_NAME=hubnet
scripts/deploy-pattern.sh patterns/18-hub-and-spoke-networking dev
```

Deploy prod (edit `parameters/prod/*.json` first: alarm e-mail, Organization ARN, on-premises
DNS servers, allowlisted domains):

```bash
PROJECT_NAME=hubnet scripts/deploy-pattern.sh patterns/18-hub-and-spoke-networking prod
```

Update only the firewall rules after adding a domain:

```bash
ONLY=20-inspection-vpc PROJECT_NAME=hubnet scripts/deploy-pattern.sh patterns/18-hub-and-spoke-networking dev \
  AllowedEgressDomains=".amazonaws.com,.amazon.com,.github.com,.githubusercontent.com,.amazonlinux.com,.pypi.org"
```

Notes:

* Layer 20 takes the longest: Network Firewall provisions an endpoint per AZ (5-10 minutes),
  then the custom resource resolves the endpoint ids and the route tables are built. Spokes have
  **no internet path until layer 30 is deployed**; that is expected.
* Multi-account: after deploying `00` with `OrganizationArn`, spoke accounts see the TGW id and
  create their own `AWS::EC2::TransitGatewayVpcAttachment`; the hub account associates it with
  the `spoke` table and propagates it into `inspection`. Private hosted zones need
  `aws route53 create-vpc-association-authorization` (hub) and `associate-vpc-with-hosted-zone`
  (spoke account).
* To reuse this hub from [hybrid connectivity](../19-hybrid-connectivity/), attach the VPN or
  Direct Connect gateway to this TGW and associate it with the `spoke` table (on-premises is
  treated like a spoke and inspected).

## Validation

Control plane (no instances needed):

```bash
P=hubnet; E=dev
TGW=$(aws cloudformation list-exports --query "Exports[?Name=='$P-$E-TransitGatewayId'].Value" --output text)
SPOKE_RT=$(aws cloudformation list-exports --query "Exports[?Name=='$P-$E-TgwSpokeRouteTableId'].Value" --output text)
INSP_RT=$(aws cloudformation list-exports --query "Exports[?Name=='$P-$E-TgwInspectionRouteTableId'].Value" --output text)

# 1. The spoke table has exactly one route: default to the inspection attachment
aws ec2 search-transit-gateway-routes --transit-gateway-route-table-id $SPOKE_RT \
  --filters Name=state,Values=active --query 'Routes[].[DestinationCidrBlock,Type,TransitGatewayAttachments[0].ResourceType]' --output table
# 2. The inspection table learned both spoke CIDRs by propagation
aws ec2 search-transit-gateway-routes --transit-gateway-route-table-id $INSP_RT \
  --filters Name=type,Values=propagated --query 'Routes[].[DestinationCidrBlock,TransitGatewayAttachments[0].ResourceId]' --output table
# 3. One firewall endpoint per AZ, all READY
aws network-firewall describe-firewall --firewall-name $P-$E-inspection \
  --query 'FirewallStatus.SyncStates' --output json
# 4. Reachability Analyzer: from a spoke A ENI/instance to 8.8.8.8 shows tgw -> firewall endpoint -> nat -> igw
aws ec2 create-network-insights-path --source <spoke-a-instance-or-eni> --destination-ip 8.8.8.8 --protocol tcp --destination-port 443
```

Data plane (launch one Amazon Linux 2023 instance per spoke in the exported
`Spoke{A,B}PrivateAppSubnetIds` with an `AmazonSSMManagedInstanceCore` instance profile, no public
IP, no key pair; connect with Session Manager, which works through the centralised endpoints):

```bash
curl -sI https://aws.amazon.com | head -1            # 200: allowlisted domain
curl -sI --max-time 5 https://example.org            # timeout: not allowlisted, dropped + ALERT log
curl -s  --max-time 5 http://testmyids.com           # timeout: Suricata signature drop + ALERT log
dig +short malware.example.net                       # dev: resolves + ALERT in query logs; prod: NXDOMAIN
ping -c 3 <spoke-b-instance-ip>                      # ICMP allowed east-west
curl -s --max-time 5 http://<spoke-b-instance-ip>:8080  # timeout: only 443/8443 allowed east-west
ssh -o ConnectTimeout=5 <spoke-b-instance-ip>        # timeout: dropped (use Session Manager)
```

Then open the dashboard's "Top blocked flows" table (or run the first Logs Insights query from
the Observability section): every timeout above appears as a `blocked` alert with its signature.

Failure injection (game day, do it in dev):

```bash
# A. Blackhole the spoke default route: every spoke loses connectivity and the TGW blackhole
#    alarm fires within 5 minutes. Restore by recreating the static route.
INSP_ATT=$(aws cloudformation list-exports --query "Exports[?Name=='$P-$E-InspectionAttachmentId'].Value" --output text)
aws ec2 delete-transit-gateway-route --transit-gateway-route-table-id $SPOKE_RT --destination-cidr-block 0.0.0.0/0
aws ec2 create-transit-gateway-route --transit-gateway-route-table-id $SPOKE_RT --destination-cidr-block 0.0.0.0/0 --blackhole
#    ... observe, then restore:
aws ec2 delete-transit-gateway-route --transit-gateway-route-table-id $SPOKE_RT --destination-cidr-block 0.0.0.0/0
aws ec2 create-transit-gateway-route --transit-gateway-route-table-id $SPOKE_RT --destination-cidr-block 0.0.0.0/0 --transit-gateway-attachment-id $INSP_ATT

# B. Break symmetry: disable appliance mode on the inspection attachment and run cross-AZ
#    curl from spoke A (AZ a) to spoke B (AZ b). Roughly half of the flows hang; the firewall
#    flow logs show TCP flows with no reply. Re-enable and everything recovers.
aws ec2 modify-transit-gateway-vpc-attachment --transit-gateway-attachment-id $INSP_ATT --options ApplianceModeSupport=disable
aws ec2 modify-transit-gateway-vpc-attachment --transit-gateway-attachment-id $INSP_ATT --options ApplianceModeSupport=enable

# C. Egress storm: from a spoke instance open 60,000 connections to one destination and watch
#    ErrorPortAllocation on the NAT alarm (add a second EIP to the NAT to fix it).
```

Expected observations: in A every spoke loses connectivity within seconds and the blackhole alarm
fires; in B only cross-AZ flows break (the whole argument for appliance mode); in C the NAT alarm
fires while traffic to other destinations is unaffected.

## Cleanup

```bash
PROJECT_NAME=hubnet scripts/destroy-pattern.sh patterns/18-hub-and-spoke-networking dev
```

Layer 20 deletion waits for the firewall endpoints to be removed (5-10 minutes); in prod turn
off `DeleteProtection` first (`aws network-firewall update-firewall-delete-protection
--no-delete-protection`). The KMS key stays in pending deletion (7 days dev, 30 prod). Terminate
validation instances first or the spoke stacks cannot delete their subnets.

## Variations and related patterns

* **AWS Cloud WAN instead of a hand-built TGW hub.** A core network policy (JSON) declares
  segments (`prod`, `nonprod`, `shared`) and attachment rules across Regions; "network function
  groups" send segment traffic through the same inspection VPC design. Choose it for several
  Regions or policy-as-intent; the cost is a core network edge per Region (≈ USD 0.50/h) plus
  attachments.
* **Network Firewall attached directly to the TGW.** Since 2025 a firewall can be a TGW
  attachment itself (`TransitGatewayId` on `AWS::NetworkFirewall::Firewall`), removing the
  TGW/firewall subnets and the endpoint-lookup custom resource. Egress still needs a VPC with
  NAT gateways; the routing concepts here still apply.
* **Separate egress VPC.** NAT gateways in a dedicated egress VPC reached through the TGW: a
  second hop and attachment (≈ USD 36/month + 0.02/GB) in exchange for isolating the
  internet-facing part under another team. Combining egress with inspection, as done here, is
  cheaper and has one less hop.
* **Inspect east-west only, decentralise egress.** Keep the firewall for spoke-to-spoke and
  on-premises traffic but give each spoke its own NAT gateways (`0.0.0.0/0` local, `10.0.0.0/8`
  to the TGW): less inspected GB, more NAT hours, no single set of egress IPs.
* **Third-party firewalls** (Palo Alto, Fortinet, Check Point) behind a Gateway Load Balancer in
  the same inspection VPC: identical routing, the firewall endpoint becomes a GWLB endpoint.
* **More segmentation.** Add `prod` and `nonprod` TGW route tables: nonprod routes to inspection
  but never learns prod CIDRs, so prod is unroutable from nonprod by construction. A
  `shared-services` table propagates into both.
* **Inter-Region.** Peer two TGWs (`AWS::EC2::TransitGatewayPeeringAttachment`) with static
  summary routes; inspect in the local hub before the peering. See the DR patterns
  [12](../12-dr-backup-restore/) to [15](../15-multi-region-active-active/).
* **Related:** [hybrid connectivity](../19-hybrid-connectivity/) attaches VPN and Direct Connect
  to a TGW like this one; [security baseline](../20-security-baseline/) adds GuardDuty and
  account-level controls; [three-tier web app](../01-three-tier-web-app/) is a typical spoke
  workload (remove its NAT gateways and point its private route tables at the TGW);
  [observability stack](../21-observability-stack/) centralises the logs produced here.

## Real-world examples

* **Banking / financial services:** dozens of application VPCs across business units, one
  inspected egress with fixed IPs that payment networks allowlist, prod/nonprod TGW route tables
  so a test environment can never reach production databases, DNS queries retained for a year.
* **Healthcare:** hospitals connected over Direct Connect to the hub; patient-data spokes reach
  on-premises systems and approved SaaS domains only; DNS Firewall stops exfiltration over DNS;
  the logs answer HIPAA audit requests.
* **Retail / e-commerce:** hundreds of microservice VPCs created from a landing zone; the TGW is
  shared by RAM and spokes attach themselves; the hub team owns one firewall policy and one
  allowlist; Black Friday traffic stays inside each VPC and never crosses the hub.
* **Telco:** network functions in isolated VPCs per partner, east-west inspection between partner
  segments, centralised endpoints so thousands of instances are patched through SSM offline.
* **Public sector:** mandated egress filtering and full packet accounting; alert and flow logs are
  the evidence; agencies own their VPCs while a central team owns connectivity.

## References

* [AWS Transit Gateway: how it works, route tables, associations and propagations](https://docs.aws.amazon.com/vpc/latest/tgw/how-transit-gateways-work.html)
* [Transit Gateway VPC attachments and appliance mode](https://docs.aws.amazon.com/vpc/latest/tgw/tgw-vpc-attachments.html)
* [Centralized inspection architecture with AWS Network Firewall and Transit Gateway](https://docs.aws.amazon.com/network-firewall/latest/developerguide/arch-tgw-igw.html)
* [Network Firewall: stateful rule groups, strict order and default actions](https://docs.aws.amazon.com/network-firewall/latest/developerguide/suricata-rule-evaluation-order.html)
* [Network Firewall: domain list rule groups and HOME_NET](https://docs.aws.amazon.com/network-firewall/latest/developerguide/stateful-rule-groups-domain-names.html)
* [Network Firewall logging and monitoring](https://docs.aws.amazon.com/network-firewall/latest/developerguide/firewall-logging.html)
* [Network Firewall pricing](https://aws.amazon.com/network-firewall/pricing/)
* [NAT gateways: quotas, connection limits and metrics](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-nat-gateway.html)
* [Centralized access to VPC private endpoints (whitepaper)](https://docs.aws.amazon.com/whitepapers/latest/building-scalable-secure-multi-vpc-network-infrastructure/centralized-access-to-vpc-private-endpoints.html)
* [Route 53 Resolver endpoints, forwarding rules, DNS Firewall and query logging](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resolver.html)
* [Amazon VPC IP Address Manager (IPAM)](https://docs.aws.amazon.com/vpc/latest/ipam/what-it-is-ipam.html)
* [Sharing a transit gateway with AWS RAM](https://docs.aws.amazon.com/vpc/latest/tgw/tgw-transit-gateways.html#tgw-sharing)
* [AWS Cloud WAN](https://docs.aws.amazon.com/network-manager/latest/cloudwan/what-is-cloudwan.html)
