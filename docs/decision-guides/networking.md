# Decision guide: networking on AWS

`Related patterns: 01, 18, 19` · `Related pillars: Security, Reliability, Performance Efficiency`

This guide covers the networking decisions that every pattern in this repository makes implicitly:
how to lay out a VPC, plan CIDRs, choose between security groups and network ACLs, pick a load
balancer, route users with Route 53, accelerate with CloudFront or Global Accelerator, connect many
VPCs, connect to a data centre, resolve DNS across the boundary, and handle IPv6 and MTU.

## 1. VPC design

A VPC is a private, isolated network in one Region with an address range you choose. Inside it,
subnets live in one AZ each, route tables decide where traffic goes, gateways connect to the outside,
and security groups and network ACLs filter. The reference layout used across the patterns:

```
VPC 10.0.0.0/16 (65,536 addresses)
├── Public subnets      10.0.0.0/24, 10.0.1.0/24, 10.0.2.0/24     one per AZ; route 0.0.0.0/0 -> Internet Gateway
│     ALB, NAT gateways, bastion-free (SSM instead)
├── Private app subnets 10.0.10.0/24, 10.0.11.0/24, 10.0.12.0/24  route 0.0.0.0/0 -> NAT gateway (own AZ in prod)
│     EC2 / ECS tasks / Lambda ENIs / EKS nodes
└── Isolated data subnets 10.0.20.0/24, 10.0.21.0/24, 10.0.22.0/24 no internet route at all
      RDS, ElastiCache, OpenSearch; reach AWS APIs via VPC endpoints
```

Design rules:

* **Three tiers of subnets per AZ**, and at least two AZs (three in production). A subnet is a fault
  isolation boundary and a routing boundary; tiers let you say "the database can never reach the
  internet" with a route table rather than a hope.
* **Public means "has a route to an Internet Gateway"**, not "has a public IP". Only load balancers and
  NAT gateways belong there.
* **NAT gateway per AZ in production** so that losing one AZ does not take egress away from the
  others; one shared NAT gateway in dev is a documented cost trade-off.
* **VPC endpoints** keep AWS API traffic off the internet and off the NAT: gateway endpoints for S3
  and DynamoDB (free), interface endpoints (PrivateLink) for everything else (hourly plus per-GB;
  worth it when NAT processing costs more).
* **Flow logs** on the VPC into CloudWatch Logs or S3 with retention; they are the first data source in
  the [network slowness playbook](../playbooks/network-slowness.md).
* **Leave room.** A /16 per VPC with /24 subnets leaves space for new tiers (an EKS node group can eat
  hundreds of addresses because each pod gets an IP).

## 2. CIDR planning

CIDR notation (`10.0.0.0/16`) states a network address and how many leading bits are fixed. `/32` is
one host, `/24` is 256 addresses, `/16` is 65,536. AWS reserves five addresses per subnet (network,
router, DNS, future use, broadcast), so a `/24` gives you 251 usable.

RFC 1918 private ranges are what you use inside VPCs: `10.0.0.0/8`, `172.16.0.0/12`,
`192.168.0.0/16`. The rule that saves years of pain: **no two networks that might ever be connected may
overlap**. Peering, Transit Gateway and VPNs all refuse or misroute overlapping ranges. Before creating
the first VPC, write an allocation plan:

| Purpose | Range | Notes |
|---|---|---|
| On-premises (existing) | 10.0.0.0/12 | Documented from the network team; never reuse |
| AWS us-east-1 | 10.16.0.0/12 | One /16 per VPC gives 16 VPCs per Region |
| AWS us-west-2 (DR) | 10.32.0.0/12 | Same layout as primary so templates are identical |
| Shared services / egress VPC | 10.48.0.0/16 | Hub for Transit Gateway |
| Reserved | 10.64.0.0/10 | Future Regions, acquisitions |

Amazon VPC IP Address Manager (IPAM) can automate this: define pools per Region and environment, and
let VPCs allocate from them; it also finds overlaps and unused space. Secondary CIDR blocks can be added
to a VPC later, but overlapping with a peer cannot be fixed later. The CIDR of each pattern's VPC is a
parameter for this reason.

## 3. Security groups versus network ACLs

| | Security group | Network ACL |
|---|---|---|
| Attaches to | Elastic network interface (instance, task, load balancer, endpoint, database) | Subnet |
| State | **Stateful**: return traffic for an allowed connection is automatically allowed | **Stateless**: inbound and outbound rules are evaluated independently, so you must allow ephemeral return ports (1024-65535) explicitly |
| Rules | Allow only; no deny | Allow and deny, evaluated in rule-number order |
| Can reference | CIDRs, other security groups, prefix lists | CIDRs only |
| Default | Deny all inbound, allow all outbound | Default NACL allows all; custom NACL denies all |
| Use for | The primary control: "app tier accepts 8080 only from the ALB security group" | Coarse subnet guard rails and explicit denies (block a hostile CIDR, ensure data subnets accept only the VPC CIDR) |

Practical guidance: chain security groups by reference (ALB SG to app SG to data SG) so rules survive
IP changes and scaling; keep NACLs simple (one on the data tier that allows the VPC CIDR and denies
everything else is the common case); remember that NACL changes can break return traffic in ways that
security group changes never do. When something "cannot connect", check the security group first, then
the NACL, then the route table; the [database connection errors playbook](../playbooks/database-connection-errors.md)
walks through it.

## 4. Load balancers: layer 4 versus layer 7

Layer 4 (transport) sees TCP/UDP connections, IPs and ports. Layer 7 (application) sees HTTP: paths,
hosts, headers, cookies, methods.

| | Application Load Balancer (ALB) | Network Load Balancer (NLB) | Gateway Load Balancer (GWLB) |
|---|---|---|---|
| Layer | 7 (HTTP/1.1, HTTP/2, gRPC, WebSocket) | 4 (TCP, UDP, TLS) | 3 (IP packets, GENEVE) |
| Routing | Host, path, header, query, method, source IP; weighted target groups; fixed responses and redirects | By port to a target group; no content awareness | Transparent pass-through to appliances |
| TLS | Terminates TLS (ACM certs, SNI); can re-encrypt to targets | TLS termination optional, or passthrough for end-to-end | Passthrough |
| Static IP | No (use Global Accelerator or an NLB in front) | Yes, one Elastic IP per AZ | Endpoint-based |
| Preserves client IP | Via `X-Forwarded-For` | Yes, natively | Yes |
| Performance | Millions of requests per second with warm-up; scales in minutes | Millions of connections per second, ultra-low latency, handles sudden spikes | Line-rate appliance chaining |
| Integrations | WAF, Cognito and OIDC authentication, Lambda targets, sticky sessions, slow start | PrivateLink endpoint services, ALB as a target | Third-party firewalls and IDS/IPS |
| Use for | Web apps, APIs, microservices, anything HTTP | Non-HTTP protocols, static IPs, extreme performance, TLS passthrough, PrivateLink | Inline security appliances |

Sticky sessions (cookie-based) exist on ALB but defeat horizontal scaling; store session state in
ElastiCache instead. Health checks are per target group; make them test dependencies (a `/health`
that checks the database) rather than just process liveness. Connection draining (deregistration
delay) gives in-flight requests time to finish before a target is removed; set it to your longest
expected request.

## 5. Route 53 routing policies

| Policy | Behaviour | Use |
|---|---|---|
| Simple | One record, one or more values returned randomly | Single endpoint |
| Weighted | Split traffic by weight | Canary releases, gradual migration, A/B |
| Latency | Answer with the Region that has the lowest latency to the resolver | Multi-Region active-active |
| Failover | Primary if healthy, else secondary | Active-passive DR |
| Geolocation | By the user's country or continent | Data residency, localised content |
| Geoproximity | By distance, with bias to shift the boundary | Capacity balancing between Regions |
| Multivalue answer | Up to eight healthy records | Cheap client-side balancing |
| IP-based | By the resolver's CIDR | ISP-specific routing |

Health checks (endpoint, calculated, CloudWatch alarm based) drive failover and can be attached to any
policy. Keep TTLs short (60 seconds or less) on records you intend to fail over; a 24-hour TTL makes a
five-minute failover into a day. Alias records point at AWS resources (ALB, CloudFront, S3, another
record) for free and work at the zone apex. Route 53 Application Recovery Controller adds routing
controls that are data-plane only, so you can fail over even when control planes are impaired.

## 6. CloudFront versus Global Accelerator

Both use AWS edge locations and the AWS backbone; they solve different problems.

| | Amazon CloudFront | AWS Global Accelerator |
|---|---|---|
| What it is | Content delivery network: caches HTTP(S) responses at the edge | Anycast static IPs that route TCP/UDP to the nearest healthy endpoint over the backbone |
| Protocols | HTTP, HTTPS, WebSocket, gRPC | Any TCP or UDP |
| Caching | Yes, with TTLs, cache keys, invalidation, Origin Shield | No |
| Edge compute | CloudFront Functions and Lambda@Edge | No |
| Security | WAF, Shield, signed URLs/cookies, OAC, geo restriction | Shield; DDoS absorption at the edge |
| Static IPs | No | Yes, two anycast IPs for the life of the accelerator |
| Failover | Origin groups | Health-check-based endpoint failover across Regions in seconds, no DNS wait |
| Use for | Websites, APIs, video, downloads: anything cacheable or HTTP | Gaming, VoIP, IoT, financial feeds, non-HTTP APIs, multi-Region HTTP where you need instant failover and fixed IPs for allowlists |

They can be combined: Global Accelerator in front of ALBs in several Regions for the API, CloudFront
for the static and cacheable parts.

## 7. Connecting VPCs: peering, Transit Gateway, PrivateLink, Cloud WAN

| | VPC peering | Transit Gateway (TGW) | AWS PrivateLink | AWS Cloud WAN |
|---|---|---|---|---|
| Topology | Point to point, non-transitive | Hub and spoke, transitive, up to thousands of attachments | Consumer VPC reaches one service in a provider VPC through an endpoint | Global managed core network with segments and policy |
| Scale | Fine up to a handful of VPCs; N x (N-1) / 2 connections | Hundreds of VPCs, VPNs and Direct Connect in one place | One endpoint per service per consumer | Many Regions and sites with a single policy document |
| Overlapping CIDRs | Not allowed | Not allowed between routed attachments | Allowed (only the endpoint IP is exposed) | Not allowed within a segment |
| Cost | Only data transfer | Per attachment-hour plus per GB | Per endpoint-hour plus per GB | Per core network edge and attachment plus per GB |
| Inspection | None central | Route through an inspection VPC (Network Firewall, GWLB) | None | Segments and inspection policies |
| Use for | Two or three VPCs that must talk fully | Enterprise landing zones; shared egress, DNS, inspection | Exposing a service to many consumers without routing; SaaS; cross-account APIs | Multi-Region, multi-site networks managed as policy |

The [hub-and-spoke networking](../../patterns/18-hub-and-spoke-networking/) pattern builds a
Transit Gateway with an inspection and egress VPC; [multi-tenant SaaS](../../patterns/25-multi-tenant-saas/)
uses PrivateLink to expose a service to customer VPCs.

## 8. Hybrid connectivity: VPN versus Direct Connect

| | AWS Site-to-Site VPN | AWS Direct Connect (DX) |
|---|---|---|
| Path | IPsec tunnels over the internet to a Virtual Private Gateway or Transit Gateway | Dedicated fibre from your router (or a partner) to an AWS DX location; private or transit virtual interfaces |
| Bandwidth | About 1.25 Gbps per tunnel; ECMP over several tunnels with TGW | 1, 10, 100 Gbps dedicated; 50 Mbps to 25 Gbps hosted |
| Latency and jitter | Internet-dependent | Consistent and low |
| Setup time | Minutes to hours | Weeks to months (circuit provisioning) |
| Cost | Per connection-hour plus data transfer out | Port-hour plus lower data transfer out rates; cross-connect fees |
| Encryption | Built in | Not by default; add MACsec on 10/100 Gbps or run a VPN over DX |
| Resilience | Two tunnels per connection by default | Two locations, two routers each for maximum resiliency |
| Use for | Fast start, backup path, low volume, branch offices | Steady high volume, latency-sensitive, regulatory requirement for private connectivity |

The recommended production design is Direct Connect with a Site-to-Site VPN as backup, both attached
to a Transit Gateway, with BGP preferring DX. Accelerated Site-to-Site VPN uses Global Accelerator to
enter the AWS backbone at the nearest edge. See [hybrid connectivity](../../patterns/19-hybrid-connectivity/).

## 9. Hybrid DNS

Inside a VPC, the Route 53 Resolver (at VPC base plus two, `.2`) answers for AWS names and private
hosted zones. To make on-premises names resolvable from AWS and AWS private names resolvable from
on-premises:

* **Outbound Resolver endpoint** in the VPC plus forwarding rules: queries for `corp.example.com` go to
  the on-premises DNS servers over VPN or DX.
* **Inbound Resolver endpoint**: on-premises DNS forwards queries for `aws.example.com` (and for
  service endpoint names like `*.rds.amazonaws.com` when using private endpoints) to the endpoint IPs.
* **Private hosted zones** can be associated with many VPCs across accounts; share the forwarding rules
  with Resource Access Manager so every spoke VPC uses the same rules.
* **Route 53 Profiles** bundle hosted zones, rules and DNS Firewall settings for reuse across VPCs.
* Enable **DNS Firewall** to block resolution of known-bad domains and to log queries.

## 10. IPv6

AWS VPCs are dual-stack: add an Amazon-provided `/56` to the VPC and `/64` per subnet, or bring your
own. IPv6 addresses are globally unique and publicly routable, so there is no NAT: an **egress-only
Internet Gateway** allows outbound IPv6 from private subnets while blocking inbound, the role NAT plays
for IPv4. IPv6-only subnets exist for services that support them (EC2 Nitro, ALB/NLB dual-stack,
Lambda, ECS, EKS). Reasons to adopt: IPv4 address exhaustion in large EKS clusters, public IPv4
address charges, and clients on IPv6-only mobile networks. Security groups and NACLs need explicit
IPv6 rules (`::/0` is the IPv6 equivalent of `0.0.0.0/0`).

## 11. MTU and jumbo frames

MTU is the largest packet a link carries without fragmentation. The internet path MTU is 1,500 bytes;
inside a VPC, between instances in the same Region, it is 9,001 (jumbo frames), which cuts per-packet
overhead for storage and replication traffic. Traffic leaving the VPC through an Internet Gateway,
a VPN (1,436 or less because of IPsec overhead), a peering connection to another Region (1,500) or
Direct Connect (1,500 or 9,001 depending on the virtual interface) is limited to the smaller MTU.
Symptoms of MTU problems: small requests work and large transfers hang; `ping -M do -s 8972` fails.
Path MTU Discovery relies on ICMP "fragmentation needed" messages, so security groups and NACLs must
allow ICMP type 3 code 4 inbound, or use TCP MSS clamping on the tunnel. The
[network slowness playbook](../playbooks/network-slowness.md) covers the diagnosis.

## 12. Decision tree

```mermaid
flowchart TD
    A[What do you need to connect?] --> B{Users on the internet to your application?}
    B -->|HTTP and cacheable| CF[CloudFront in front of ALB or S3]
    B -->|Non-HTTP or needs static IPs and instant Regional failover| GA[Global Accelerator in front of NLB or ALB]
    A --> C{Traffic between VPCs?}
    C -->|Two or three VPCs, full mesh is fine| PEER[VPC peering]
    C -->|Many VPCs, shared egress and inspection| TGW[Transit Gateway hub and spoke]
    C -->|One service to many consumers, overlapping CIDRs allowed| PL[PrivateLink endpoint service]
    C -->|Many Regions and sites managed as policy| CWAN[Cloud WAN]
    A --> D{Data centre to AWS?}
    D -->|Start now, low volume, or backup path| VPN[Site-to-Site VPN to TGW]
    D -->|Steady high volume or latency-sensitive| DX[Direct Connect plus VPN backup]
    A --> E{Load balancing inside AWS?}
    E -->|HTTP routing, WAF, auth| ALB[Application Load Balancer]
    E -->|TCP or UDP, static IP, TLS passthrough| NLB[Network Load Balancer]
    E -->|Inline security appliances| GWLB[Gateway Load Balancer]
```

## 13. Common mistakes

* Overlapping CIDRs discovered the day the peering request is made.
* Databases in public subnets, or a `0.0.0.0/0` route in a data subnet route table.
* One NAT gateway for a production VPC spanning three AZs.
* NACL that allows inbound 443 but blocks the ephemeral return ports; "works from one host, not another".
* Security groups with the whole VPC CIDR instead of the calling tier's security group.
* S3 traffic through NAT because nobody created the free gateway endpoint.
* DNS TTL of 3,600 on the record that failover depends on.
* Sticky sessions instead of a session store, then a hot instance nobody can drain.
* ALB where an NLB was needed (static IP for a partner allowlist) or the reverse (path routing on NLB).
* VPN as the only link for a production database replication stream.
* Forgetting IPv6 rules in security groups when enabling dual-stack.
* MTU mismatch across a VPN with ICMP blocked, producing hangs on large transfers only.

## 14. Related material

* Patterns: [01 three-tier web app](../../patterns/01-three-tier-web-app/),
  [18 hub-and-spoke networking](../../patterns/18-hub-and-spoke-networking/),
  [19 hybrid connectivity](../../patterns/19-hybrid-connectivity/).
* Playbooks: [network slowness](../playbooks/network-slowness.md),
  [database connection errors](../playbooks/database-connection-errors.md),
  [DDoS security event](../playbooks/ddos-security-event.md).
* Pillars: [security](../well-architected/security.md) (SEC 5),
  [reliability](../well-architected/reliability.md) (REL 2).
* [Glossary](../glossary.md): CIDR, NAT, L4/L7, CDN, stateful/stateless.

## References

* [Amazon VPC user guide](https://docs.aws.amazon.com/vpc/latest/userguide/what-is-amazon-vpc.html)
* [VPC CIDR blocks and subnet sizing](https://docs.aws.amazon.com/vpc/latest/userguide/subnet-sizing.html)
* [Amazon VPC IP Address Manager](https://docs.aws.amazon.com/vpc/latest/ipam/what-it-is-ipam.html)
* [Security groups vs network ACLs](https://docs.aws.amazon.com/vpc/latest/userguide/infrastructure-security.html)
* [NAT gateways](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-nat-gateway.html)
* [VPC endpoints and PrivateLink](https://docs.aws.amazon.com/vpc/latest/privatelink/what-is-privatelink.html)
* [Elastic Load Balancing: choosing a load balancer](https://docs.aws.amazon.com/elasticloadbalancing/latest/userguide/what-is-load-balancing.html)
* [Route 53 routing policies](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/routing-policy.html)
* [Route 53 Application Recovery Controller](https://docs.aws.amazon.com/r53recovery/latest/dg/what-is-route53-recovery.html)
* [Amazon CloudFront developer guide](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/Introduction.html)
* [AWS Global Accelerator](https://docs.aws.amazon.com/global-accelerator/latest/dg/what-is-global-accelerator.html)
* [AWS Transit Gateway](https://docs.aws.amazon.com/vpc/latest/tgw/what-is-transit-gateway.html)
* [AWS Cloud WAN](https://docs.aws.amazon.com/network-manager/latest/cloudwan/what-is-cloudwan.html)
* [AWS Site-to-Site VPN](https://docs.aws.amazon.com/vpn/latest/s2svpn/VPC_VPN.html)
* [AWS Direct Connect](https://docs.aws.amazon.com/directconnect/latest/UserGuide/Welcome.html)
* [Route 53 Resolver endpoints for hybrid DNS](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resolver.html)
* [IPv6 in Amazon VPC](https://docs.aws.amazon.com/vpc/latest/userguide/vpc-migrate-ipv6.html)
* [Network MTU for EC2 instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/network_mtu.html)
* [VPC Reachability Analyzer](https://docs.aws.amazon.com/vpc/latest/reachability/what-is-reachability-analyzer.html)
