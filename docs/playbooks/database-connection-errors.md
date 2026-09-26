# Playbook: "Error establishing a database connection"

`Dimensions: network, database, application, OS` · `Long-term fix: patterns 01, 24, 20` · Back to the [playbook index](README.md).

## Symptom

The website shows "Error establishing a database connection" (or the equivalent for the framework:
`SQLSTATE[HY000] [2002]`, `ECONNREFUSED`, `Connection timed out`, `Too many connections`,
`Access denied for user`). Sometimes for every request, sometimes intermittently.

## What is really being asked

Can you work through the connection path methodically, from the application's configuration to the
database's acceptance of the session, and tell apart the five very different things this one message
hides: wrong credentials, an unreachable port, a name that does not resolve, a database that is full of
connections, and a database that is in the middle of a failover?

## Data to collect first

The exact error text matters; read the application log, not the browser page.

| Error text | Meaning | Where to look |
|---|---|---|
| `Connection timed out` / `ETIMEDOUT` | Packets are dropped: security group, NACL, route, wrong host or port | Network |
| `Connection refused` / `ECONNREFUSED` | Host reachable but nothing listens on the port: wrong port, engine down or restarting | Database process |
| `Unknown host` / `ENOTFOUND` / `getaddrinfo` | DNS: wrong endpoint name, resolver failure | DNS |
| `Access denied for user` / `password authentication failed` | Credentials or grants | Secrets, users |
| `Too many connections` / `FATAL: remaining connection slots are reserved` | `max_connections` reached | Pool sizing, leaks |
| `SSL connection is required` / certificate errors | TLS enforcement or CA mismatch | TLS configuration |
| `The MySQL server is running with the --read-only option` | Connected to a replica or a demoted primary | Endpoint / failover |

From an application host (use SSM Session Manager):

```bash
ENDPOINT=my-project-prod-mysql.abcdefgh.us-east-1.rds.amazonaws.com; PORT=3306

# 1. DNS: does it resolve, and to a private IP inside the VPC?
dig +short $ENDPOINT; getent hosts $ENDPOINT
# 2. Port: is TCP open? (timeout = network; refused = engine)
nc -zv -w 5 $ENDPOINT $PORT   # or: timeout 5 bash -c "</dev/tcp/$ENDPOINT/$PORT" && echo open
# 3. Credentials: fetch the real secret and try to log in
aws secretsmanager get-secret-value --secret-id my-project-prod-db-secret --query SecretString --output text | jq .
mysql -h $ENDPOINT -P $PORT -u appuser -p --ssl-mode=REQUIRED -e 'SELECT 1'      # MySQL
psql "host=$ENDPOINT port=5432 dbname=app user=appuser sslmode=require" -c 'SELECT 1'  # PostgreSQL
# 4. Compare with what the application actually uses
cat /etc/app.env | egrep -i 'db_|database' ; env | egrep -i 'db_|database'
```

On the AWS side:

```bash
DB=my-project-prod-mysql
aws rds describe-db-instances --db-instance-identifier $DB \
  --query 'DBInstances[0].[DBInstanceStatus,Endpoint.Address,Endpoint.Port,PubliclyAccessible,VpcSecurityGroups[*].VpcSecurityGroupId,DBParameterGroups[0].DBParameterGroupName]'
aws rds describe-events --source-identifier $DB --source-type db-instance --duration 120 --query 'Events[].[Date,Message]' --output table
aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name DatabaseConnections \
  --dimensions Name=DBInstanceIdentifier,Value=$DB --statistics Maximum --period 60 \
  --start-time "$(date -u -v-1H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --query 'Datapoints|sort_by(@,&Timestamp)[-5:]'
aws rds describe-db-parameters --db-parameter-group-name default.mysql8.0 --query "Parameters[?ParameterName=='max_connections'].[ParameterValue]"

# Security group of the database: does it allow the app tier's security group on the port?
aws ec2 describe-security-groups --group-ids sg-0db --query 'SecurityGroups[0].IpPermissions'
# NACL of the data subnets: inbound port and outbound ephemeral ports (1024-65535) allowed?
aws ec2 describe-network-acls --filters Name=association.subnet-id,Values=subnet-0data --query 'NetworkAcls[0].Entries'
# Reachability from an app instance to the DB ENI
aws ec2 create-network-insights-path --source i-0app --destination eni-0db --protocol tcp --destination-port $PORT

# Who changed what recently?
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=RevokeSecurityGroupIngress --max-results 10
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=ModifyDBInstance --max-results 10
aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=RotateSecret --max-results 10
```

## Dimensions to check

Work outward from the application in this order; stop when you find the break.

| Order | Dimension | Check |
|---|---|---|
| 1 | Application configuration | Endpoint name, port, database name, user, password source (Secrets Manager or a stale file?), TLS settings, pool size and timeouts |
| 2 | DNS | Endpoint resolves from the app host to a private IP; after a failover the IP changes; JVM or driver DNS caching (`networkaddress.cache.ttl`) |
| 3 | Network | Security group on the database allows the app security group on the port; NACL allows inbound port and outbound ephemeral ports; route table; database in the expected subnets; `PubliclyAccessible` false and app inside the VPC |
| 4 | Database state | Status `available`? Events show failover, reboot, modification, storage full? |
| 5 | Database limits | `DatabaseConnections` vs `max_connections`; `FreeableMemory` (memory per connection); idle connections from leaked pools |
| 6 | Credentials and grants | Secret rotated but application caches the old one; user's host mask (`'appuser'@'10.0.%'`); grants on the database; password policy; IAM authentication token expiry (15 min) |
| 7 | TLS | `require_secure_transport` or `rds.force_ssl` on, client without TLS; CA bundle out of date (RDS CA rotation) |
| 8 | Operating system | Ephemeral port exhaustion on the app host (`ss -s`, `net.ipv4.ip_local_port_range`); conntrack table full; time skew breaking TLS |

## Likely root causes

| Cause | Confirm | Fix |
|---|---|---|
| Wrong credentials after rotation | `Access denied`; secret `LastRotatedDate` recent; app uses a cached value | Application reads the secret at connect time or on auth failure; use the Secrets Manager caching client; RDS-managed rotation |
| Security group rule removed or wrong source | `Connection timed out`; CloudTrail `RevokeSecurityGroupIngress`; Reachability Analyzer shows the SG | Restore the rule referencing the app SG; manage SGs in CloudFormation |
| NACL blocks return traffic | Timeout only on some hosts or ports; NACL lacks outbound 1024-65535 | Fix the NACL; keep NACLs simple |
| Wrong endpoint or port in config | Name does not resolve; refused | Use stack exports for endpoint and port (`DbEndpoint`, `DbPort`) |
| DNS cached across failover | Errors persist for minutes after the RDS failover event | Set DNS cache TTL ≤ 30 s; validate connections on borrow; retry with backoff |
| `max_connections` exhausted | `Too many connections`; `DatabaseConnections` at the ceiling | RDS Proxy; right-size pools (total pool size across all instances must fit); kill idle sessions; larger instance class raises the default |
| Connection leak in the application | Connections grow after each deploy and never drop | Fix code; set `wait_timeout`/`idle_in_transaction_session_timeout`; pool max lifetime |
| Failover or reboot in progress | Events: "Multi-AZ failover started"; 60-120 s of refusals | Retry logic; RDS Proxy keeps client connections open across failover |
| Storage full or instance down | Status not `available`; `FreeStorageSpace` 0 | See [database cluster outage](database-cluster-outage.md) |
| TLS enforcement mismatch | "SSL connection is required"; certificate verify failed | Enable TLS in the client; update the RDS CA bundle |
| Lambda concurrency storm | Thousands of functions each opening a connection | RDS Proxy; limit reserved concurrency; reuse connections outside the handler |
| Ephemeral ports or conntrack exhausted on the app host | `ss -s` shows tens of thousands of `TIME-WAIT`; `nf_conntrack: table full` in `dmesg` | Keep-alive and pooling; raise limits; more app instances |

## Short-term mitigation

1. Fix the configuration or rule that changed (CloudTrail points to it) and redeploy or restart the
   application tier in waves so you do not create a connection storm.
2. If connections are exhausted: kill idle sessions (`SELECT id FROM information_schema.processlist
   WHERE command='Sleep' AND time > 300` then `CALL mysql.rds_kill(id)`), lower pool sizes, and scale
   the instance class if memory allows more connections.
3. If a failover is in progress, wait for the event "failover completed", then restart pools that did
   not recover.
4. If rotation broke authentication, roll the secret to the previous version
   (`aws secretsmanager update-secret-version-stage --move-to-version-id <previous>`) while the
   application is fixed to reload secrets.

## Long-term architecture fix

* **RDS Proxy** between the application and the database: pools and multiplexes connections, absorbs
  connection storms, keeps client sessions alive across failover (cutting application-visible failover
  time by up to about two thirds), authenticates with IAM or Secrets Manager. See
  [caching strategies](../../patterns/24-caching-strategies/).
* **Secrets from Secrets Manager at runtime** with the caching client and RDS-managed rotation, as in
  the [three-tier web app](../../patterns/01-three-tier-web-app/); never a password in a file or a
  template.
* **Endpoints and ports from stack exports** (`DbEndpoint`, `DbPort`, `DbSecretArn`) so configuration
  cannot drift from infrastructure.
* **Security groups by reference** (data SG allows the app SG), NACLs kept simple, everything in
  CloudFormation with drift detection; guard rails from the [security baseline](../../patterns/20-security-baseline/).
* **Client resilience:** connection validation on borrow, short DNS caching, exponential backoff with
  jitter on connect, per-request timeouts, and a health check that tests the database so unhealthy
  instances leave the load balancer.

## Automation and monitoring to add

* Alarms: `DatabaseConnections` > 80% of `max_connections` (compute the threshold from the instance
  class); RDS event subscription for failover and failure categories; ALB `HTTPCode_Target_5XX_Count`.
* Metric filter on application logs for the connection error string, with an alarm; this is often the
  earliest signal.
* Config rules: `rds-instance-public-access-check`, security group rules restricted to the app SG,
  `secretsmanager-rotation-enabled-check`, `secretsmanager-secret-unused`.
* A Synthetics canary that executes `SELECT 1` through the application's health endpoint.
* A pre-deployment check in the pipeline that resolves the endpoint and opens the port from the app
  subnet (Reachability Analyzer run or a one-off task).
* Secrets Manager rotation with a test step: the rotation Lambda verifies the new password before
  finishing (`testSecret` stage).

## Level-of-depth notes

* **Basic:** Checks the username and password, checks that the database is up, checks that the port is
  open from the web server.
* **Solid:** Reads the exact error, walks configuration, DNS, security group, NACL, database state,
  `max_connections` and credentials in order, confirms with `nc`, `dig` and the CLI, correlates with
  CloudTrail and RDS events, and fixes the cause.
* **Expert:** Distinguishes timeout from refused from DNS from auth from limits, recognises a failover
  in progress and cached DNS, sizes connection pools against `max_connections` across the fleet,
  introduces RDS Proxy and runtime secrets, and adds the alarms, Config rules and pipeline checks that
  prevent the change from reaching production next time.
