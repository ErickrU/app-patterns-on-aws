# Playbook: "the network is slow"

`Dimensions: network first, then all` · `Long-term fix: patterns 01, 18, 19, 04` · Back to the [playbook index](README.md).

## Symptom

A senior stakeholder reports that "the network is slow". No ticket details, no time range, no specific
application. Sometimes it comes as "the application is slow from the office but fine from home", or
"file transfers to AWS crawl".

## What is really being asked

Can you turn a vague complaint into a bounded problem (where, when, which flows, which metric), find the
segment that adds the latency or loses the packets (client LAN, ISP, VPN or Direct Connect, NAT, load
balancer, firewall, the server itself), prove it with tools, and then fix the cause rather than the
symptom?

## Data to collect first

Scope before tools:

* **Where:** which users (office, home, one site, one country), which destination (one app, all AWS,
  the internet).
* **When:** always, at certain hours, since a date; does it match a change (new VPN, firewall rule,
  ISP maintenance, new CloudFront distribution)?
* **What:** latency, throughput, packet loss, DNS resolution time, connection resets? "Slow" means
  different things for a video call and a file copy.
* **Baseline:** what did it look like before? Existing monitoring, previous speed tests.

Then measure along the path, from the client outward:

```bash
# DNS: is name resolution slow or wrong?
dig +stats app.example.com                   # Query time; compare against 8.8.8.8 and the VPC resolver
dig @169.254.169.253 app.example.com         # from inside a VPC: Route 53 Resolver
nslookup app.example.com                     # Windows equivalent

# Reachability, latency and loss
ping -c 20 app.example.com                   # min/avg/max/mdev, loss %
traceroute -n app.example.com                # where latency jumps (Linux); tracert on Windows
mtr -rwzc 100 app.example.com                # combined traceroute and loss per hop over 100 probes

# Throughput between two hosts you control (run iperf3 -s on the far end)
iperf3 -c 10.0.10.25 -P 4 -t 30              # 4 parallel streams, 30 s; compare with link speed
iperf3 -c 10.0.10.25 -u -b 100M              # UDP: jitter and loss

# MTU: find the largest unfragmented payload (1472 for 1500 MTU, 8972 for 9001)
ping -M do -s 1472 app.example.com           # Linux; on macOS: ping -D -s 1472; Windows: ping -f -l 1472

# Connection states and per-socket stats
ss -tin dst 10.0.10.25                        # rtt, cwnd, retrans, rcv_space per connection
netstat -s | egrep -i 'retrans|segments'      # retransmission counters
sar -n DEV 1 5; sar -n EDEV 1 5               # interface throughput and errors/drops

# Packet capture for the hard cases (analyse in Wireshark: tcp.analysis.retransmission, dup ack, zero window)
sudo tcpdump -i eth0 -w /tmp/slow.pcap host 10.0.10.25 and port 443 -c 20000
```

On the AWS side:

```bash
# Can A reach B at all, and by which path? (security groups, NACLs, route tables analysed)
aws ec2 create-network-insights-path --source i-0aaa --destination i-0bbb --protocol tcp --destination-port 443
aws ec2 start-network-insights-analysis --network-insights-path-id nip-0123456789abcdef0
aws ec2 describe-network-insights-analyses --network-insights-analysis-ids nia-0123456789abcdef0 \
  --query 'NetworkInsightsAnalyses[0].[Status,NetworkPathFound,Explanations]'

# Flow logs: rejected traffic and top talkers in the last hour (Logs Insights)
aws logs start-query --log-group-name /my-project/prod/vpc/flow-logs --start-time $(date -u -v-1H +%s) --end-time $(date -u +%s) \
  --query-string 'fields @timestamp, srcAddr, dstAddr, dstPort, action, bytes | filter action = "REJECT" | stats count() by srcAddr, dstAddr, dstPort | sort count desc | limit 20'
aws logs start-query --log-group-name /my-project/prod/vpc/flow-logs --start-time $(date -u -v-1H +%s) --end-time $(date -u +%s) \
  --query-string 'stats sum(bytes) as b by srcAddr, dstAddr | sort b desc | limit 20'

# NAT gateway saturation and errors
aws cloudwatch get-metric-statistics --namespace AWS/NATGateway --metric-name ErrorPortAllocation \
  --dimensions Name=NatGatewayId,Value=nat-0123456789abcdef0 --statistics Sum --period 300 \
  --start-time "$(date -u -v-3H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
# Also: BytesOutToDestination, PacketsDropCount, ActiveConnectionCount, IdleTimeoutCount

# Instance network allowance exceeded (ENA metrics from the CloudWatch agent or ethtool -S eth0 | grep exceeded)
# Load balancer: TargetResponseTime vs ProcessedBytes; ELB 5xx; VPN: TunnelState, TunnelDataIn/Out; DX: ConnectionBpsEgress, ConnectionErrorCount
```

## Dimensions to check

| Dimension | Check | Signals |
|---|---|---|
| Network: client side | Wi-Fi vs wired, local switch, DNS server configured, proxy or VPN client, split tunnel | Problem only from one site or one connection type |
| Network: transit | `mtr` shows loss or latency jump at a hop; ISP or VPN tunnel; Direct Connect utilisation | Loss after a specific hop; VPN tunnel near 1.25 Gbps; DX port near capacity |
| Network: AWS edge and VPC | NAT gateway port allocation errors, instance bandwidth allowance exceeded, cross-AZ path, security group or NACL change, Reachability Analyzer path | `ErrorPortAllocation` > 0; `bw_in_allowance_exceeded`; REJECT in flow logs |
| Compute | Server CPU saturated (TLS handshakes are CPU); interrupt handling on one core | High `%sy` or `%si`; see [high CPU](high-cpu-memory.md) |
| Storage | "Network slow" during file copies that are actually disk-bound | `iostat` `%util` high on the target |
| Database | Application "slow over the network" but the wait is in the database | Slow query log; ALB latency high while network metrics normal |
| Operating system | TCP tuning, window scaling disabled, old drivers, MTU mismatch, time skew breaking TLS | `ss -ti` shows tiny `cwnd` or `rcv_space`; ping with DF fails at 1472 |
| Application | Chatty protocol over a high-latency link, no keep-alive, no compression, huge payloads | Many small round trips per operation; `time_appconnect` repeated per request |

Concepts to have ready:

* **Bandwidth versus latency.** Throughput of a single TCP stream is bounded by window size divided
  by round-trip time. A 64 KB window over 100 ms RTT gives at most about 5 Mbps regardless of link
  speed. Window scaling, larger buffers, or parallel streams fix it; more bandwidth does not.
* **MTU and MSS.** If a link in the path has a smaller MTU (VPN tunnels: about 1,436; some ISPs:
  1,492) and ICMP "fragmentation needed" is blocked, large packets are silently dropped: small requests
  work, big transfers hang. Fix with MSS clamping on the tunnel or by allowing ICMP type 3 code 4.
  Inside a VPC, jumbo frames (9,001) help storage and replication traffic; crossing an IGW, VPN or
  inter-Region peering drops back to 1,500.
* **QoS and traffic shaping.** Corporate WAN policies may deprioritise the traffic class your
  application uses; VPN concentrators may shape per tunnel. Ask the network team for the policy.
* **Congestion.** Loss that rises with utilisation at fixed hours is a saturated link, not a fault.

## Likely root causes

| Cause | Confirm | Fix |
|---|---|---|
| DNS slow or wrong resolver | `dig` query time > 100 ms; different answers by resolver | Fix resolver order; Route 53 Resolver endpoints for hybrid; conditional forwarders |
| Saturated VPN tunnel | `TunnelDataIn/Out` near 1.25 Gbps; loss under load | ECMP with multiple tunnels via Transit Gateway; Direct Connect; see [hybrid connectivity](../../patterns/19-hybrid-connectivity/) |
| Direct Connect port at capacity | `ConnectionBpsEgress` near port speed | Upgrade port; LAG; second connection |
| NAT gateway port exhaustion | `ErrorPortAllocation` > 0 | More NAT gateways per AZ; VPC endpoints for AWS services; fewer connections per destination (keep-alive) |
| Instance network allowance exceeded | ENA `bw_out_allowance_exceeded`, `pps_allowance_exceeded`, `conntrack_allowance_exceeded` | Larger instance or network-optimised family; fewer tracked connections |
| Security group or NACL change | REJECT in flow logs from the affected source; CloudTrail `AuthorizeSecurityGroupIngress`/`RevokeSecurityGroupIngress` | Revert; put rules in CloudFormation |
| MTU black hole | `ping -M do` fails above a size; hangs on large transfers only | MSS clamping; allow ICMP fragmentation needed; consistent MTU |
| Small TCP window | `ss -ti` shows small `rcv_space`; throughput matches window/RTT | Enable window scaling; tune `net.ipv4.tcp_rmem`/`tcp_wmem`; parallel streams |
| Congested ISP or transit hop | `mtr` loss at one hop that persists downstream, at fixed hours | Escalate to the ISP with `mtr` evidence; Global Accelerator to enter the AWS backbone earlier |
| Cross-Region or cross-AZ chattiness | Flow logs show large volumes between AZs or Regions | Co-locate; CloudFront; read replicas near consumers |
| Application chattiness | Many round trips per transaction in a capture | Batch requests, keep-alive, compression, HTTP/2 |

## Short-term mitigation

1. If a rule change caused it, revert it (CloudTrail tells you who and when).
2. Add NAT gateway capacity or move AWS API traffic to VPC endpoints.
3. Add a VPN tunnel and enable ECMP; or shift bulk transfers to off-peak.
4. Clamp MSS on the tunnel to stop the MTU black hole.
5. Put CloudFront or Global Accelerator in front of the endpoint to shorten the internet path.

## Long-term architecture fix

* Hybrid connectivity built for the load: Direct Connect with VPN backup on a Transit Gateway,
  Route 53 Resolver endpoints for DNS, monitoring on every link:
  [hybrid connectivity](../../patterns/19-hybrid-connectivity/).
* Centralised, well-monitored egress and inspection instead of ad hoc NAT gateways:
  [hub-and-spoke networking](../../patterns/18-hub-and-spoke-networking/).
* Edge delivery so users never traverse the whole path for static content:
  [static website with CDN](../../patterns/04-static-website-cdn/), and per-AZ NAT with VPC endpoints
  as in the [three-tier web app](../../patterns/01-three-tier-web-app/).
* The [networking decision guide](../decision-guides/networking.md) covers CIDR planning, L4 versus
  L7, CloudFront versus Global Accelerator, MTU and IPv6.

## Automation and monitoring to add

* Flow logs to CloudWatch Logs with saved queries for REJECT and top talkers; Contributor Insights
  rules for top source/destination pairs.
* Alarms: NAT `ErrorPortAllocation` > 0, `PacketsDropCount` > 0; VPN `TunnelState` < 1 per tunnel;
  DX `ConnectionState`, `ConnectionBpsEgress` > 80% of port; ENA allowance-exceeded counters via the
  CloudWatch agent (`ethtool` plugin).
* Route 53 health checks and CloudWatch Synthetics from several locations, with latency recorded per
  step (DNS, connect, TLS, first byte) so the segment that regressed is visible.
* Network Manager and Transit Gateway Network Manager for topology and utilisation views; Reachability
  Analyzer runs in CI for critical paths after every network change.
* Internet Monitor for CloudFront and Regional endpoints to see ISP-level problems by city.

## Level-of-depth notes

* **Basic:** Runs `ping` and `traceroute`, reports "some latency", blames the ISP.
* **Solid:** Scopes the complaint (who, when, what), measures DNS, latency, loss and throughput with
  `dig`, `mtr`, `iperf3` and `ss`, checks flow logs, NAT and VPN metrics, locates the segment, and
  fixes the rule, tunnel or resolver.
* **Expert:** Adds MTU/MSS analysis, TCP window versus RTT reasoning, jumbo frame boundaries, QoS
  policies and congestion patterns, uses packet captures and Reachability Analyzer, and proposes the
  architecture (Direct Connect with VPN backup, hub-and-spoke egress, CDN, Global Accelerator) plus
  the monitoring that makes the next complaint arrive with a graph attached.
