# Playbook: high CPU or memory on a production server

`Dimensions: compute, OS, application` · `Long-term fix: patterns 01, 03, 21, 22` · Back to the [playbook index](README.md).

## Symptom

A production Linux or Windows server shows sustained high CPU, or memory usage climbs until the
application slows, swaps or is killed. Users report slowness or errors; monitoring shows the host
pegged.

## What is really being asked

Can you tell the difference between a server that is busy doing useful work, one that is waiting on
I/O, and one that is thrashing memory; find the process and the reason; relieve it without destroying
evidence; and prevent the recurrence with right-sizing, code fixes or automation rather than a bigger
box and a cron job that restarts the service every night?

## Data to collect first

Before restarting anything, capture the state.

### Linux

```bash
uptime                                   # load average 1/5/15 min; compare with nproc
nproc; cat /proc/pressure/cpu 2>/dev/null # PSI: how much time tasks wait for CPU
top -b -n 1 -o %CPU | head -25            # top CPU consumers (P), then by %MEM (M)
ps -eo pid,ppid,user,%cpu,%mem,rss,etime,cmd --sort=-%cpu | head -15
vmstat 1 10                               # r: run queue; b: blocked on I/O; si/so: swap in/out; us/sy/id/wa/st
mpstat -P ALL 1 5                         # per-core; one core at 100% = single-threaded process
iostat -xz 1 5                            # await, %util, aqu-sz per device -> is it really I/O wait?
sar -u 1 5; sar -r 1 5; sar -B 1 5        # historical CPU, memory, paging (sysstat must be enabled)
free -m                                   # used vs available (buffers/cache are reclaimable)
cat /proc/meminfo | egrep 'MemAvailable|Slab|SUnreclaim|Committed_AS|Swap'
sudo slabtop -o | head -20                # kernel slab usage (dentry, inode caches, leaks in drivers)
sudo dmesg -T | egrep -i 'oom|killed process|out of memory' | tail
sudo journalctl -k --since "-2h" | egrep -i 'oom|hung task|throttl' | tail
ls /proc/*/fd 2>/dev/null | wc -l; ulimit -n   # file descriptor pressure
sudo perf top -g 2>/dev/null                    # where a hot process spends CPU (if perf is installed)
```

On AWS also check the instance type and credits, and pull the CloudWatch agent memory metric:

```bash
TOKEN=$(curl -sX PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 60")
curl -sH "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-type
aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name CPUCreditBalance \
  --dimensions Name=InstanceId,Value=i-0123456789abcdef0 --statistics Minimum --period 300 \
  --start-time "$(date -u -v-6H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
aws cloudwatch get-metric-statistics --namespace CWAgent --metric-name mem_used_percent \
  --dimensions Name=InstanceId,Value=i-0123456789abcdef0 --statistics Average --period 300 \
  --start-time "$(date -u -v-6H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
```

### Windows

* **Task Manager** and **Resource Monitor** for the immediate picture (process, CPU, memory, disk
  queue, network).
* **Performance Monitor** counters, logged to a data collector set over time:
  `Processor(_Total)\% Processor Time`, `System\Processor Queue Length` (sustained above 2 per core is
  saturation), `Memory\Available MBytes`, `Memory\Pages/sec`, `Memory\Committed Bytes` versus
  `Commit Limit`, `Process(*)\Private Bytes` and `Working Set`, `Process(*)\Handle Count` and
  `Thread Count` (leaks), `PhysicalDisk\Avg. Disk Queue Length` and `Avg. Disk sec/Transfer`,
  `.NET CLR Memory(*)\% Time in GC` and `# Gen 2 Collections`, `ASP.NET Applications\Requests Queued`.
* **Event Viewer**: System and Application logs for the period; `Resource-Exhaustion-Detector` events
  (2004) for memory.
* **Process dump** of the offending process (for IIS, the `w3wp.exe` worker) with Task Manager
  "Create dump file" or `procdump -ma <pid>`; two dumps a minute apart show growth. Analyse with
  **WinDbg** (`!analyze -v`, `!threads`, `!dumpheap -stat` with SOS for .NET) or **DebugDiag**
  (automated memory leak and hang analysis reports).
* **PowerShell** for a quick list: `Get-Process | Sort-Object CPU -Descending | Select-Object -First 10`
  and `Get-Counter '\Process(*)\% Processor Time'`.

## Dimensions to check

| Dimension | Check | What it tells you |
|---|---|---|
| Network | Is the box handling far more requests than usual? (`ss -s`, ALB `RequestCountPerTarget`, IIS requests/sec) | High CPU may be legitimate load or an attack; see the [DDoS playbook](ddos-security-event.md) |
| Compute | Load average vs cores; `%us` vs `%sy` vs `%wa` vs `%st`; single core pegged; credit balance | User-space CPU (application), kernel (system calls, interrupts, network), I/O wait, steal (burstable instance out of credits or noisy neighbour on old types) |
| Storage | `%iowait` high with `await` and `%util` high | It is not a CPU problem: processes are blocked on the disk; see [storage I/O bottleneck](storage-io-bottleneck.md) |
| Database | Is the application waiting on slow queries and piling up threads? | Threads waiting on the DB inflate load average and memory without using CPU |
| Operating system | OOM killer, swap in/out, kernel slab growth, a runaway agent or scanner, a stuck cron job | Memory pressure of kernel origin; scheduled tasks |
| Application | Which process, since when, correlation with a deploy, patch or traffic change; GC behaviour; thread counts; connection leaks | Code regression, infinite loop, leak, undersized pool, verbose logging |

Two concepts to keep straight:

* **Load average versus cores.** Load average counts runnable *and* uninterruptible (I/O-blocked)
  tasks. A load of 8 on 8 cores with `%wa` near zero is a fully busy CPU; a load of 8 on 8 cores with
  `%wa` at 40% is a disk problem wearing a CPU costume.
* **Paging versus swapping.** Paging is normal: the kernel moves individual pages between RAM and
  disk (including file-backed pages, which is how the page cache works). Swapping (`si`/`so` non-zero
  in `vmstat`, `Pages/sec` high with low `Available MBytes` on Windows) means anonymous memory is being
  pushed out because RAM is exhausted; sustained swapping is thrashing and precedes the OOM killer.

## Likely root causes

| Cause | Confirm | Fix |
|---|---|---|
| Legitimate traffic growth | Request rate up in proportion; CPU flat per request | Scale out (Auto Scaling), right-size, cache |
| Code regression after a deploy | Started at deploy time; one endpoint or job dominates in traces | Roll back; fix; canary deployments |
| Infinite loop or busy retry | One core at 100%, `perf top` or thread dump shows the loop | Fix the code; add backoff |
| Memory leak (application) | RSS or Private Bytes grows monotonically until restart; dumps show the growing type | Fix; meanwhile schedule recycling and add a memory alarm |
| .NET or JVM GC thrash | `% Time in GC` high; frequent Gen 2 or full GCs; heap near max | Increase heap, fix allocation hot spots, tune GC |
| Undersized thread or connection pool | Requests queue while CPU is low; `Requests Queued` high | Size pools; fix slow dependency |
| Burstable instance out of credits | `CPUCreditBalance` zero; `%st` high; CPU capped | Unlimited mode, larger instance, or a non-burstable family |
| I/O wait | `%wa` high, `await` high | Storage playbook |
| Runaway agent, scanner or backup | Process name; scheduled time | Reschedule, throttle, exclude paths |
| Kernel slab or file descriptor leak | `SUnreclaim` growing; fd count near `ulimit` | Update kernel or driver; fix the leak |
| Windows update or indexing at peak | `TiWorker.exe`, `SearchIndexer.exe` in Task Manager | Schedule maintenance windows |

## Short-term mitigation

1. Capture evidence first (commands above, a process dump, a thread dump: `jstack`, `py-spy dump`,
   `procdump`).
2. Remove the instance from the load balancer (deregister) so users stop hitting it; Auto Scaling
   replaces it if you terminate it.
3. Restart the offending process or recycle the application pool if the leak is confirmed and the
   evidence is saved.
4. Scale out if the cause is load; roll back if the cause is a deploy.
5. For burstable instances, switch to unlimited credits or change the instance type.

## Long-term architecture fix

* Stateless instances in an Auto Scaling group with target tracking, so a hot instance is replaced and
  load is spread: [three-tier web app](../../patterns/01-three-tier-web-app/).
* Containers with CPU and memory limits, so one process cannot take the host down, and Fargate so
  there is no host: [microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/).
* Right-sizing from Compute Optimizer and Graviton for price-performance:
  [cost optimization](../../patterns/22-cost-optimization/).
* Move I/O-heavy or CPU-heavy background work off the web tier into workers behind a queue:
  [queue-based load leveling](../../patterns/07-queue-based-load-leveling/).

## Automation and monitoring to add

* CloudWatch agent on every instance publishing `mem_used_percent`, `swap_used_percent`,
  `disk_used_percent`, `processes_running`, and per-process metrics for the main service (`procstat`).
* Alarms: CPU > 85% for 10 min; memory > 85%; swap > 0; `CPUCreditBalance` < 20; `StatusCheckFailed`.
* Auto Scaling on the right metric, plus an unhealthy-host alarm so replacement is visible.
* A Systems Manager Automation runbook that, on the memory alarm, runs the collection commands, stores
  the output and a process dump in S3, then recycles the service: evidence without a human at 3 a.m.
* Deployment markers on dashboards (CodeDeploy events) so "did it start with the release?" is one look.
* Application-level metrics: GC time, pool utilisation, request queue length, published with EMF. See
  [observability stack](../../patterns/21-observability-stack/).

## Level-of-depth notes

* **Basic:** Opens `top` or Task Manager, finds the process, restarts it.
* **Solid:** Uses `vmstat`, `iostat`, `sar`, `free` or PerfMon counters to distinguish CPU, I/O wait
  and memory pressure; reads load average against cores; checks `dmesg` and Event Viewer; correlates
  with deploys and cron; takes a dump before restarting; fixes the pool or the leak.
* **Expert:** All of the above, explains paging versus swapping and the OOM killer, uses `perf`,
  WinDbg or DebugDiag to read the dump, identifies GC behaviour, and prevents recurrence with Auto
  Scaling, container limits, right-sizing and an automated evidence-collection runbook.
