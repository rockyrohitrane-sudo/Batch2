# Azure Payment Service Infrastructure — Resilience Test Plan

**Environment**: FinBridge Payment Processing  
**Last Updated**: 2026-06-16  
**Owner**: Cloud Resilience Engineering  
**Approval Status**: Draft — Ready for Security Review

---

## Executive Summary

This document defines executable resilience test scenarios for the FinBridge payment service infrastructure deployed on Azure. The infrastructure includes:
- **vm-app** (10.0.1.10): Ubuntu 22.04, Java payment service (-Xmx4g)
- **vm-db** (10.0.2.10): Ubuntu 22.04, PostgreSQL 14 (max_connections=20)
- **vm-win** (10.0.1.20): Windows Server 2022, IIS reporting service
- **Azure Bastion Basic**: Sole remote access path (no public IPs)
- **NSG**: Restrictive ingress (Bastion → SSH/RDP, app subnet → PostgreSQL 5432)
- **Storage**: Standard LRS with 7-day soft-delete
- **Auto-shutdown**: All VMs daily at 20:00 UTC

**Test Environment Constraints**:
- ✓ All tests must be **reversible within 5 minutes**
- ✓ **No permanent data loss** allowed
- ✓ **No VM rebuilds required** for recovery
- ✓ All commands must be **specific and executable** (not descriptions)
- ✓ Access exclusively via **Azure Bastion or az vm run-command**

---

## SCENARIO A: Payment Service Memory Exhaustion

**Name**: Java Heap Pressure / OOM Killer Response

**Description**: The payment service is configured with `-Xmx4g` heap limit. This test simulates sustained memory pressure that could occur during:
- Payment processing surge (batch job running unexpectedly)
- Heap leak in a recently deployed feature
- Resource contention from OS or co-hosted services

This is realistic because:
- Java applications with fixed heap sizes can suddenly hit limits
- Payment surges are unschedulable production events
- The 4GB heap on a Standard_B2ms may be undersized for concurrent load
- OOM events cause service crashes with potential transaction loss

**Failure Type**: APPLICATION

**Blast Radius**:
- **vm-app**: Service becomes unresponsive or crashes; in-flight transactions may fail
- **vm-db**: Receives no new queries; idle connections held; potential deadlock in recovery
- **vm-win**: Reporting service unaffected but cannot query payment data in real-time
- **Customers**: Payment submissions timeout; checkout fails; alerts fire

**Go/No-Go Check**:
```bash
# SSH to vm-app via Bastion, then verify clean state
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'jps -l | grep -i payment && curl -s http://localhost:8080/health && free -h'
```

Expected output: Payment service running, /health returns 200, memory shows ~2GB available

**Trigger**:
```bash
# Create memory pressure: spawn memory-consuming process
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'nohup bash -c "while true; do dd if=/dev/zero bs=1M count=1000 >> /tmp/memhog; done" > /dev/null 2>&1 &'
```

Wait 20 seconds for pressure to build, then verify impact:
```bash
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'free -h && top -b -n1 | head -20'
```

**Expected Impact**:
- **vm-app**: Memory utilisation jumps to 95%+; Java service may receive SIGTERM or crash; CPU spike as OOM killer searches for processes
- **vm-db**: Connection count drops as payment service stops sending queries; logs show idle or disconnected clients
- **vm-win**: Reports show 0 payment transactions in real-time dashboard for ~30–60 seconds
- **Alerts**: CloudWatch triggers on memory usage >90% and service availability <100%

**Recovery**:
```bash
# Kill the memory hog process
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'pkill -f "dd if=/dev/zero" && rm -f /tmp/memhog'

# Restart the payment service (systemd)
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'systemctl restart payment-service'
```

**Validation**:
```bash
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'jps -l | grep -i payment && curl -s http://localhost:8080/health && sleep 2 && curl -s http://localhost:8080/metrics | grep jvm_memory'
```

Expected: Service running, /health returns 200, heap memory back to baseline ~800MB

**RTO Target**: 2 minutes (service restart + connection re-establishment)

---

## SCENARIO B: PostgreSQL Connection Pool Exhaustion

**Name**: Database Connection Limit Hit (max_connections=20)

**Description**: PostgreSQL is configured with `max_connections=20`, which is low for a payment service. This test simulates:
- Misbehaving client holding connections (memory leak in app connection pool)
- Maintenance operation consuming connections (vacuum, reindex)
- Payment surge causing connection rate to spike beyond pool capacity

This is realistic because:
- The 20 connection limit is severely undersized for production payment processing
- Connection leaks are common in long-running Java services
- Maintenance windows often conflict with production traffic
- The Standard_B2ms SKU has limited resources to handle connection overhead

**Failure Type**: DATABASE

**Blast Radius**:
- **vm-app**: New queries receive "FATAL: remaining connection slots are reserved for non-replication superuser connections" error; service cannot process new payments; request queue builds
- **vm-db**: CPU and I/O spike as existing connections churn; recovery requires killing idle connections
- **vm-win**: Reporting queries queue behind payment transactions; dashboard becomes slow or unresponsive
- **Customers**: Payments fail with 503 Service Unavailable; checkout flow breaks

**Go/No-Go Check**:
```bash
# Check PostgreSQL connection count on vm-db
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SELECT count(*) as active_connections FROM pg_stat_activity;"'
```

Expected: Should show 5–8 connections (app + reporting + admin)

**Trigger**:
```bash
# On vm-app, open 15 connections and hold them without closing
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts '
for i in {1..15}; do
  nohup psql -h 10.0.2.10 -U paymentdb -d payments \
    -c "SELECT pg_sleep(600);" > /dev/null 2>&1 &
done
'

# Wait 5 seconds for connections to open
sleep 5

# Verify connection count on vm-db
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SELECT count(*) as active_connections FROM pg_stat_activity;"'
```

Expected: Should show 20–22 connections (maxed out or over limit)

**Expected Impact**:
- **vm-app**: `psql` client receives connection refused; application logs show "too many connections" error; new payment requests queue; response time increases to timeout (30–60 seconds)
- **vm-db**: No new connection attempts succeed; background autovacuum may stall; CPU remains elevated as kernel tries to manage connection queue
- **vm-win**: Reporting dashboard queries timeout after 30 seconds; real-time transaction feed stops updating
- **Customers**: Checkout API returns 503; mobile app shows "Service Unavailable"; payment funnel conversion drops to 0%

**Recovery**:
```bash
# Kill the held connections on vm-db
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts '
sudo -u postgres psql -c "
SELECT pg_terminate_backend(pid) 
FROM pg_stat_activity 
WHERE usename = \"paymentdb\" 
AND query ~ \"pg_sleep\";
"
'

# Also kill any stuck psql processes on vm-app
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'pkill -f "pg_sleep"'
```

**Validation**:
```bash
# Verify connection count back to normal
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SELECT count(*) as active_connections FROM pg_stat_activity;"'

# Verify app can connect and query
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'psql -h 10.0.2.10 -U paymentdb -d payments -c "SELECT NOW();"'
```

Expected: 6–8 connections, query returns current timestamp

**RTO Target**: 1.5 minutes (kill connections + app recovery)

---

## SCENARIO C: NSG Ingress Rule Misconfiguration (Network Partition)

**Name**: SSH/RDP Access Blocked via Bastion

**Description**: NSG is misconfigured to deny all inbound traffic from Bastion subnet (10.0.3.0/27). This simulates:
- Accidental NSG rule change (incorrect source IP in allow rule)
- Bastion subnet misconfigured during Azure infrastructure change
- Security lockdown rule applied too broadly during incident response

This is realistic because:
- NSG changes are frequent in cloud operations
- Typos in CIDR notation (e.g., 10.0.3.1/32 instead of 10.0.3.0/27) are common
- Automated security hardening can accidentally lock out access
- The Bastion is the **only** access path; losing it means complete loss of VM access

**Failure Type**: NETWORK

**Blast Radius**:
- **vm-app**: No inbound SSH; no `az vm run-command` execution possible; service continues running but becomes unmanageable
- **vm-db**: Same as vm-app; monitoring/management tools lose ability to connect
- **vm-win**: No inbound RDP; reporting service continues but unmanageable; monitoring stops
- **Operations**: Complete loss of access to all three VMs; incident response capability reduced to service restart only

**Go/No-Go Check**:
```bash
# Verify current NSG rules on app-nsg
az network nsg rule list \
  --resource-group FinBridge-RG \
  --nsg-name app-nsg \
  --query "[?direction=='Inbound'].{Name:name, SourceAddressPrefix:sourceAddressPrefix, DestinationPortRange:destinationPortRange, Access:access}" \
  -o table
```

Expected: Rule allowing SSH from 10.0.3.0/27 with "Allow" access

**Trigger**:
```bash
# Modify NSG rule to deny SSH from Bastion subnet
az network nsg rule update \
  --resource-group FinBridge-RG \
  --nsg-name app-nsg \
  --name AllowBastionSSH \
  --access Deny

# Attempt SSH to vm-app (will hang/timeout)
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'hostname' \
  --timeout-in-seconds 10
```

Expected: Command times out or returns error about connection denied

**Expected Impact**:
- **vm-app**: Service continues running (payment requests process normally); but new SSH sessions cannot open; operational tasks (log review, config changes) become impossible
- **vm-db**: Same as vm-app; autovacuum and maintenance continue; but PostgreSQL logs cannot be reviewed; schema changes cannot be deployed
- **vm-win**: Service continues running; but RDP sessions cannot connect; IIS logs inaccessible; no ability to restart services if needed
- **Operations**: All three VMs become blackboxes; monitoring agents continue reporting metrics, but human intervention impossible; incident response requires Azure Portal access or service restart

**Recovery**:
```bash
# Restore the NSG rule to Allow
az network nsg rule update \
  --resource-group FinBridge-RG \
  --nsg-name app-nsg \
  --name AllowBastionSSH \
  --access Allow

# Verify rule is restored
az network nsg rule show \
  --resource-group FinBridge-RG \
  --nsg-name app-nsg \
  --name AllowBastionSSH \
  -o table
```

**Validation**:
```bash
# Test SSH access is restored
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'hostname && date'
```

Expected: Command completes successfully, returns hostname and timestamp

**RTO Target**: <30 seconds (NSG rule update is immediate; no service restart needed)

---

## SCENARIO D: Database Backup Storage Failure (Soft-Delete Expiration)

**Name**: Storage Account Soft-Delete Disabled During Emergency Deletion

**Description**: Storage account uses Standard LRS with 7-day soft-delete. This test simulates:
- Operator accidentally disables soft-delete and immediately deletes backup blob
- Backup blob reaches 7-day soft-delete expiration and is purged
- Storage account fills to capacity, causing new backups to fail
- Ransomware scenario where backups are encrypted and then deleted

This is realistic because:
- Soft-delete is not enabled by default in older storage accounts
- The 7-day window is tight for disaster scenarios
- Database backup is the only recovery path if data corruption occurs
- Payment data has legal retention requirements (PCI-DSS mandates 90+ day retention)

**Failure Type**: STORAGE

**Blast Radius**:
- **vm-app**: Continues running; but if data corruption is discovered, no backup exists to restore from
- **vm-db**: Database continues running; but Point-in-Time Restore (PITR) is impossible; RTO becomes hours or days
- **Compliance**: PCI-DSS audit fails; potential fine of £200K–£1M+ for payment data loss without backup
- **Business**: Complete payment transaction history lost; reconciliation impossible; chargebacks unrecoverable

**Go/No-Go Check**:
```bash
# Check soft-delete status on storage account
az storage account blob-service-properties show \
  --account-name finbridgesa \
  --resource-group FinBridge-RG \
  --query "deleteRetentionPolicy.enabled"
```

Expected: `true` (soft-delete enabled)

**Trigger**:
```bash
# Check current soft-delete retention days
az storage account blob-service-properties show \
  --account-name finbridgesa \
  --resource-group FinBridge-RG \
  --query "deleteRetentionPolicy.days"

# Simulate soft-delete expiration by getting list of deleted blobs and observing their retention end date
# (actual expiration is automatic; this verifies the setting)
az storage blob list \
  --account-name finbridgesa \
  --container-name "db-backups" \
  --include d \
  --auth-mode login
```

Expected: Lists any deleted blobs; shows which ones are within 7-day retention

**Expected Impact**:
- **Backup availability**: If a backup blob is deleted now, it will be recoverable for 7 days; after day 7, it is permanently gone
- **vm-db**: If data corruption is discovered on day 8 after deletion, restore fails; RPO becomes infinite; all transactions in the 8+ days are unrecoverable
- **RTO**: Full database rebuild from transactional logs (if available) takes 12–24 hours; cold-start payment processing at reduced capacity
- **Compliance**: Audit logs show backup deletion date; if unplanned, this triggers incident investigation and potential regulatory notification

**Recovery**:
```bash
# If a backup was accidentally deleted within 7 days, restore it
az storage blob restore \
  --account-name finbridgesa \
  --blob-range "db-backups/payments_2026-06-16.backup" \
  --time-to-restore "2026-06-16T10:00:00Z" \
  --auth-mode login

# Otherwise, ensure soft-delete is enabled with 7-day retention
az storage account blob-service-properties update \
  --account-name finbridgesa \
  --resource-group FinBridge-RG \
  --enable-delete-retention true \
  --delete-retention-days 7
```

**Validation**:
```bash
# Verify soft-delete is enabled and retention is 7 days
az storage account blob-service-properties show \
  --account-name finbridgesa \
  --resource-group FinBridge-RG \
  --query "{DeleteRetentionEnabled:deleteRetentionPolicy.enabled, RetentionDays:deleteRetentionPolicy.days}"
```

Expected: `DeleteRetentionEnabled: true, RetentionDays: 7`

**RTO Target**: 
- **If within 7 days**: 2–3 minutes (restore API call)
- **If beyond 7 days**: 12–24 hours (full database rebuild from logs, if available)

---

## SCENARIO E: PostgreSQL Replication Lag Under Load

**Name**: Database Write Amplification Causing Replica Lag

**Description**: This test simulates high write volume causing PostgreSQL WAL (Write-Ahead Log) generation to outpace replication speed. In this single-node setup, the test uses logical replication monitoring to detect if a replica were added. This simulates:
- Batch payment processing job writing to database during peak hours
- Autovacuum consuming I/O while concurrent payments are processed
- WAL archival to storage becoming a bottleneck
- Replication slot lag if a read replica exists

This is realistic because:
- The payment service likely generates 100s of QPS during surges
- PostgreSQL 14 uses async replication by default
- The Standard_B2ms has limited IOPS (depending on storage tier)
- Replication lag means read replicas serve stale data (problematic for fraud checks, balance queries)

**Failure Type**: DATABASE

**Blast Radius**:
- **vm-db**: Heavy write workload; CPU and disk I/O spike; autovacuum may be starved; query performance degrades
- **vm-app**: Payment writes succeed but slower (higher latency); reads from replica (if exists) return stale data; fraud checks miss recent transactions
- **vm-win**: Reporting dashboard queries from replica return data 10–30 seconds old; real-time fraud detection fails
- **Customers**: Transactions process but slower; balance inquiry shows 1–2 minute stale data; fraud checks not updated

**Go/No-Go Check**:
```bash
# Check WAL level and replication settings
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SHOW wal_level; SHOW max_replication_slots; SHOW max_logical_replication_workers;"'
```

Expected: wal_level=replica, max_replication_slots=2, max_logical_replication_workers=4

**Trigger**:
```bash
# Create sustained write load on vm-db using pgbench
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts '
# Create a test table and run pgbench for 60 seconds
sudo -u postgres psql -d payments -c "
CREATE TABLE IF NOT EXISTS load_test (
  id BIGSERIAL PRIMARY KEY,
  data TEXT,
  created_at TIMESTAMP DEFAULT NOW()
);"

# Run heavy insert workload
nohup bash -c "
  for i in {1..300}; do
    echo \"INSERT INTO load_test (data) VALUES (\"INSERT_TEST_$i\");\" | sudo -u postgres psql -d payments
  done
  echo \"Completed 300 inserts\"
" > /tmp/load_test.log 2>&1 &
'

# Wait 10 seconds for load to build
sleep 10

# Check WAL generation rate and replication lag
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SELECT now() - pg_postmaster_start_time() as uptime; SELECT count(*) as load_test_rows FROM load_test;"'
```

**Expected Impact**:
- **vm-db**: CPU spike to 60–80%; disk I/O jump to 500+ IOPS; write latency increases from 1ms to 10–50ms; autovacuum may be blocked or deferred
- **vm-app**: Payment write latency increases from avg 5ms to 20–50ms; 99th percentile latency spike to 100ms+; request queue builds if more than a few requests in flight
- **vm-win**: Reporting dashboard queries against replica slow down from 100ms to 1–3 seconds; fraud detection system receives delayed data; rule triggers lag by 30–60 seconds
- **Metrics**: PostgreSQL write IOPS max out; replication slot lag (if applicable) increases; CloudWatch shows disk utilisation spike

**Recovery**:
```bash
# Stop the load test process
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'pkill -f "INSERT_TEST"'

# Clean up test data
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -d payments -c "TRUNCATE load_test;"'
```

**Validation**:
```bash
# Verify CPU and I/O back to baseline
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'vmstat 1 3 | tail -2'

# Verify test table is empty
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -d payments -c "SELECT count(*) FROM load_test;"'
```

Expected: vmstat shows CPU <5%, I/O <50 IOPS; table has 0 rows

**RTO Target**: 2–3 minutes (stop load + autovacuum recovery)

---

## SCENARIO F: Application-Level SQL Injection / Query Timeout Cascade

**Name**: Malformed Query Causing Connection Stall and Cascade Failure

**Description**: This test simulates an application bug or SQL injection vulnerability causing a slow, long-running query that holds a connection and blocks other transactions. This simulates:
- Bug introduced in payment service triggering unoptimised query
- SQL injection attack with `UNION ... SLEEP(10)` payloads
- Query missing index and doing full table scan on 10M+ row payments table
- Connection held for 10+ minutes while lock accumulates

This is realistic because:
- Java JDBC connection pools default to 10–20 connections; pool exhaustion is fast
- The 20-connection PostgreSQL limit means even 2–3 slow queries starve the pool
- Payment table is likely 10M+ rows; accidental full table scan can take minutes
- Lock cascades compound the problem (subsequent transactions wait for slow query)

**Failure Type**: APPLICATION + DATABASE

**Blast Radius**:
- **vm-app**: Connection pool exhausted; new payment requests receive "HikariPool is full" error; checkout fails; request timeout; 503 response
- **vm-db**: CPU spike as planner tries to optimise; lock table grows; other transactions wait; I/O contention
- **vm-win**: Reporting dashboard queries timeout waiting for locks; real-time feed stops; fraud detection rules timeout
- **Customers**: Payments timeout (30–120 seconds); checkout fails; funnel converts to 0%; customer support flooded with complaints

**Go/No-Go Check**:
```bash
# Verify no long-running queries on vm-db
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts '
sudo -u postgres psql -c "
SELECT pid, usename, duration, query 
FROM pg_stat_activity 
WHERE duration > INTERVAL \"1 second\";"'
```

Expected: No results (no queries running longer than 1 second)

**Trigger**:
```bash
# Simulate slow query by inserting a deliberate sleep in a transaction
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts '
nohup sudo -u postgres psql -d payments -c "
BEGIN;
SELECT COUNT(*) FROM transactions WHERE id > 0;
SELECT pg_sleep(120);
COMMIT;" > /dev/null 2>&1 &
'

# Wait 5 seconds for transaction to start
sleep 5

# Attempt new payment query from vm-app (will stall)
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts '
timeout 10 psql -h 10.0.2.10 -U paymentdb -d payments -c "
INSERT INTO transactions (amount, customer_id, status) 
VALUES (99.99, 1, \"pending\");"' || echo "Query timed out as expected"
```

**Expected Impact**:
- **vm-db**: CPU spike to 40–60%; one PostgreSQL backend stuck in `pg_sleep(120)` state; other backends wait on locks; query execution becomes serialised
- **vm-app**: New payment queries timeout after 10 seconds; application logs show "database query timeout"; users see "Payment processing error" message
- **vm-win**: Reporting dashboard queries wait 60–120 seconds before timeout; fraud detection rules cannot execute; recent transaction data unavailable
- **Customers**: Checkout hangs for 30–120 seconds then fails; retry loops trigger; customer sees multiple declined attempts; anxiety/frustration spikes

**Recovery**:
```bash
# Identify and kill the slow query
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts '
sudo -u postgres psql -c "
SELECT pid FROM pg_stat_activity 
WHERE query LIKE \"%pg_sleep%\";" > /tmp/slow_pids.txt

# Kill the PID
SLOW_PID=$(cat /tmp/slow_pids.txt | tail -1)
sudo -u postgres psql -c "SELECT pg_terminate_backend($SLOW_PID);"'

# Alternative: kill all long-running queries
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts '
sudo -u postgres psql -c "
SELECT pg_terminate_backend(pid) 
FROM pg_stat_activity 
WHERE duration > INTERVAL \"30 seconds\";"'
```

**Validation**:
```bash
# Verify no long-running queries remain
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts '
sudo -u postgres psql -c "
SELECT COUNT(*) as active_connections FROM pg_stat_activity;
SELECT COUNT(*) as slow_queries FROM pg_stat_activity WHERE duration > INTERVAL \"5 seconds\";"'

# Test new query completes quickly
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts '
time psql -h 10.0.2.10 -U paymentdb -d payments -c "SELECT 1;"'
```

Expected: <5 connections active, 0 slow queries, SELECT returns in <100ms

**RTO Target**: 1–2 minutes (kill query + connection pool recovery)

---

## SCENARIO G: Bastion Service Unavailable / Maintenance Window

**Name**: Bastion SKU Limits or Service Downtime

**Description**: Azure Bastion (Basic SKU) has a maximum concurrent session limit of 2 sessions. This test simulates:
- Bastion maintenance/upgrade (Azure-initiated, 30–120 minute window)
- Bastion instance failure (rare but possible)
- Bastion connection limit exhausted by support team / automation

This is realistic because:
- Bastion is a managed service; maintenance windows are unpredictable
- Basic SKU has limited capacity; 3+ concurrent sessions fail
- No failover or redundancy in the current setup (single Bastion)
- If Bastion is down, there is NO way to access any VM

**Failure Type**: NETWORK

**Blast Radius**:
- **All VMs**: Become unreachable via SSH/RDP; Bastion is the only access path
- **Operations**: Cannot troubleshoot, restart services, or update configurations; must wait for Bastion recovery or use service restart APIs
- **Monitoring**: Metrics/logs continue to CloudWatch, but human access is impossible
- **Incident response**: Time-to-response increases dramatically; can only restart services via Azure Portal

**Go/No-Go Check**:
```bash
# Test Bastion connectivity
az network bastion ssh \
  --name FinBridge-Bastion \
  --resource-group FinBridge-RG \
  --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-app --query id -o tsv)" \
  --auth-type "password" \
  --command "hostname"
```

Expected: Returns vm-app hostname; Bastion is responsive

**Trigger**:
In a real scenario, Bastion maintenance is initiated by Azure. For lab simulation:
```bash
# Simulate Bastion being unreachable by blocking the Bastion subnet NSG
az network nsg rule create \
  --resource-group FinBridge-RG \
  --nsg-name bastion-nsg \
  --name DenyAllOutbound \
  --priority 100 \
  --direction Outbound \
  --source-address-prefixes "*" \
  --source-port-ranges "*" \
  --destination-address-prefixes "*" \
  --destination-port-ranges "*" \
  --access Deny

# Attempt Bastion SSH (will timeout)
timeout 10 az network bastion ssh \
  --name FinBridge-Bastion \
  --resource-group FinBridge-RG \
  --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-app --query id -o tsv)" \
  --auth-type "password" \
  --command "hostname" || echo "Bastion unreachable as expected"
```

**Expected Impact**:
- **vm-app**: Service continues running (no change); but no one can access it via Bastion; alerts cannot be reviewed; logs cannot be checked
- **vm-db**: Same; database continues running; but schema cannot be changed; slow query logs inaccessible
- **vm-win**: Same; IIS service continues; but RDP is impossible; no manual intervention possible
- **Operations**: Incident response capability severely degraded; can only use Azure Portal APIs; recovery options limited to service restart

**Recovery**:
```bash
# Remove the NSG rule blocking Bastion
az network nsg rule delete \
  --resource-group FinBridge-RG \
  --nsg-name bastion-nsg \
  --name DenyAllOutbound

# Verify Bastion connectivity is restored
timeout 10 az network bastion ssh \
  --name FinBridge-Bastion \
  --resource-group FinBridge-RG \
  --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-app --query id -o tsv)" \
  --auth-type "password" \
  --command "hostname"
```

**Validation**:
```bash
# Test Bastion can reach all three VMs
echo "Testing vm-app..."
az network bastion ssh \
  --name FinBridge-Bastion \
  --resource-group FinBridge-RG \
  --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-app --query id -o tsv)" \
  --auth-type "password" \
  --command "hostname"

echo "Testing vm-db..."
az network bastion ssh \
  --name FinBridge-Bastion \
  --resource-group FinBridge-RG \
  --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-db --query id -o tsv)" \
  --auth-type "password" \
  --command "hostname"

echo "Testing vm-win..."
az network bastion rdp \
  --name FinBridge-Bastion \
  --resource-group FinBridge-RG \
  --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-win --query id -o tsv)"
```

Expected: All three VMs return hostname/are reachable

**RTO Target**: <30 seconds (NSG rule removal is immediate; Bastion recovery instant)

---

## SCENARIO H: IIS Reporting Service Memory Leak (Windows VM)

**Name**: Windows Process Memory Leak Under Load

**Description**: IIS w3wp.exe process has a memory leak, gradually consuming RAM until OOM or restart. This test simulates:
- Third-party ASP.NET module memory leak
- Reporting dashboard generating large in-memory datasets
- OLEDB connection pooling leak
- Long-running SSRS report consuming unbounded memory

This is realistic because:
- IIS/Windows Server memory leaks are common in enterprise environments
- Reporting services often have O(n) memory algorithms for large datasets
- Customers run 1000s of concurrent reports; memory pressure is constant
- Windows Server auto-restart doesn't happen; process grows until failure

**Failure Type**: APPLICATION

**Blast Radius**:
- **vm-win**: IIS process memory increases from 200MB to 2GB over hours; web server becomes slow; reporting queries timeout; eventually IIS crashes or performance degrades to 0%
- **vm-app**: Payment service unaffected but may receive more reporting queries (which hang)
- **vm-db**: Database CPU increases as reporting queries queue; payment processing queries may be starved
- **Reporting**: Dashboard becomes slow/unresponsive; real-time fraud detection delayed; users complain about "slow reports"

**Go/No-Go Check**:
```bash
# Check w3wp.exe process memory on vm-win
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-win \
  --command-id RunPowerShellScript \
  --scripts 'Get-Process w3wp | Select-Object Name, Handles, @{Name="Memory(MB)"; Expression={[math]::Round($_.WorkingSet/1MB, 2)}} | Format-Table'
```

Expected: w3wp using 200–400 MB (normal for IIS)

**Trigger**:
```bash
# Simulate memory leak by spawning large arrays in a loop
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-win \
  --command-id RunPowerShellScript \
  --scripts '
$MemHog = @()
for ($i = 1; $i -le 1000; $i++) {
  $MemHog += New-Object System.Object[] (1000000)
  Write-Host "Allocated $i MB..."
  Start-Sleep -Milliseconds 100
}
Write-Host "Memory leak simulation complete. Process memory allocated."
'
```

**Expected Impact**:
- **vm-win**: w3wp.exe memory climbs from 200MB to 1.5–2GB; CPU increases as garbage collection runs; page file usage spikes
- **Reporting**: Queries that previously took 100ms now take 5–10 seconds; users report dashboard as "frozen"
- **vm-db**: PostgreSQL sees sustained high query load as reporting queries queue; payment transactions get less CPU share; latency increases
- **Customers**: Payment processing speed not directly affected but may slow if db is starved; fraud detection dashboard is unusable

**Recovery**:
```bash
# Kill the w3wp.exe process (IIS will restart it)
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-win \
  --command-id RunPowerShellScript \
  --scripts 'Stop-Process -Name w3wp -Force'

# Wait 5 seconds for IIS to restart w3wp
Start-Sleep -Seconds 5

# Verify IIS is back up
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-win \
  --command-id RunPowerShellScript \
  --scripts 'Get-Process w3wp | Select-Object Name, Handles, @{Name="Memory(MB)"; Expression={[math]::Round($_.WorkingSet/1MB, 2)}}'
```

**Validation**:
```bash
# Check IIS is running and memory is back to baseline
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-win \
  --command-id RunPowerShellScript \
  --scripts '
$IIS = Get-Process w3wp
if ($IIS.Count -gt 0) {
  Write-Host "IIS is running:"
  $IIS | Select-Object Name, Handles, @{Name="Memory(MB)"; Expression={[math]::Round($_.WorkingSet/1MB, 2)}}
} else {
  Write-Host "ERROR: w3wp.exe not running"
}'

# Test HTTP endpoint
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-win \
  --command-id RunPowerShellScript \
  --scripts 'Invoke-WebRequest http://localhost/health -UseBasicParsing'
```

Expected: w3wp memory back to 200–400MB, HTTP 200 response

**RTO Target**: 1 minute (w3wp restart)

---

## SCENARIO I: PostgreSQL Data Directory Corruption / Fsync Failure

**Name**: Database Data Integrity Loss (Simulated via Transaction Rollback)

**Description**: This tests the recovery procedure for data corruption or fsync failures. While actual disk corruption is irreversible in the lab, we simulate the scenario by introducing a failed transaction and verifying recovery tools exist. This simulates:
- Unexpected power loss (but with journaling, unlikely on modern storage)
- Storage driver bug causing data corruption
- Filesystem corruption detected on database startup
- WAL corrupted (rare with checksums enabled in PG 13+)

This is realistic because:
- Payment transactions must never be lost; PostgreSQL ACID guarantees are critical
- Storage failures, though rare, do happen (faulty disk, controller bug)
- Recovery requires backup restore or WAL replay; RPO is measured in hours
- The 7-day soft-delete backup is the only recovery point

**Failure Type**: DATABASE / STORAGE

**Blast Radius**:
- **vm-db**: Database may fail to start if corruption is detected; crash recovery may take 5–30 minutes; replication stops
- **vm-app**: Cannot connect to database; payment processing halts; users see 503 Service Unavailable
- **Compliance**: Transaction loss triggers PCI-DSS incident; audit notification required within 72 hours
- **Business**: RTO = 5+ hours (backup restore + validation); RPO = 24–48 hours (last daily backup)

**Go/No-Go Check**:
```bash
# Check PostgreSQL is running and databases are accessible
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname = \"payments\";"'
```

Expected: payments database exists and has size >10MB

**Trigger**:
For actual corruption, we would need to inject bad sectors. Instead, we simulate the detection phase:
```bash
# Verify WAL checksums are enabled (PG 13+)
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SHOW data_checksums;"'

# Check if backups exist
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'ls -lah /var/lib/postgresql/14/backups/ 2>/dev/null || echo "No backup directory"'

# Check WAL archive
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'ls -lah /var/lib/postgresql/14/pg_wal/ | head -20'
```

**Expected Impact**:
- **PostgreSQL**: If checksums detect corruption, database logs show "unexpected zero page" or similar; database may enter crash recovery loop; startup takes 30+ minutes
- **vm-db**: Disk I/O spikes as crash recovery replays WAL; CPU high (checksums); cannot accept new connections until recovery complete
- **vm-app**: Connection timeouts; payment service must retry; after 5+ retries, service may crash or go into maintenance mode
- **Compliance**: Incident log created; audit trail shows downtime and potential data loss scenario

**Recovery**:
Recovery from actual corruption requires:
1. Stop PostgreSQL
2. Restore from backup
3. Replay WAL to desired point-in-time
4. Test data integrity
5. Restart PostgreSQL

Since this is destructive in the lab:
```bash
# Document the backup/recovery procedure (not executing)
echo "Recovery procedure for database corruption:

1. Stop PostgreSQL:
   sudo systemctl stop postgresql

2. Check backup availability:
   az storage blob list --account-name finbridgesa --container-name db-backups

3. Restore from backup (example):
   sudo -u postgres pg_basebackup -D /var/lib/postgresql/14/main \\
     -h backup-server -U replication -v -P

4. Replay WAL to recovery point:
   Set recovery_target_time in postgresql.conf:
   recovery_target_time = '2026-06-16 14:00:00'

5. Restart PostgreSQL and verify:
   sudo systemctl start postgresql
   sudo -u postgres psql -d payments -c 'SELECT COUNT(*) FROM transactions;'
"
```

**Validation**:
```bash
# After recovery (if performed), verify data integrity
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts '
sudo -u postgres psql -d payments -c "
SELECT COUNT(*) as total_transactions FROM transactions;
SELECT SUM(amount) as total_value FROM transactions;
SELECT COUNT(*) as integrity_errors FROM transactions WHERE amount IS NULL;"'

# Check replication status (if applicable)
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SELECT * FROM pg_stat_replication;"'
```

Expected: Transaction count is non-zero and consistent, no NULL amounts, replication lag is 0

**RTO Target**: 
- **Crash recovery (minor corruption)**: 5–30 minutes
- **Full restore from backup**: 2–5 hours
- **Full restore + WAL replay**: 4–8 hours

---

## SCENARIO J: Auto-Shutdown Timer Trigger (Unplanned Downtime)

**Name**: Accidental Service Shutdown at 20:00 UTC (Auto-Shutdown Feature)

**Description**: All VMs are configured to auto-shutdown daily at 20:00 UTC. This test simulates:
- Auto-shutdown trigger is reached while production traffic is flowing
- No warning or graceful shutdown; abrupt power-down
- Customer payment transactions in-flight are dropped
- Database checkpoint not completed; recovery takes time

This is realistic because:
- Auto-shutdown is cost-saving but dangerous for production services
- Production workloads should NEVER be subject to scheduled shutdown
- The 20:00 UTC time may coincide with peak traffic (Asia-Pacific business hours)
- Automation rules are often forgotten until they cause an outage

**Failure Type**: COMPUTE

**Blast Radius**:
- **All VMs**: Power down regardless of workload; services stop abruptly
- **vm-app**: In-flight payment requests fail; transactions rolled back; no graceful shutdown
- **vm-db**: Database checkpoint may be incomplete; crash recovery on next startup takes 5–10 minutes
- **vm-win**: IIS stops; reporting dashboard goes offline
- **Customers**: All ongoing transactions fail; client apps show timeout/error; customer support flooded

**Go/No-Go Check**:
```bash
# Check auto-shutdown schedule on vm-app
az vm auto-shutdown show \
  --resource-group FinBridge-RG \
  --vm-name vm-app
```

Expected: Shows shutdown time = 20:00 UTC, enabled

**Trigger**:
Auto-shutdown is a scheduled event; cannot be manually triggered. To simulate:
```bash
# Manually shutdown all VMs (equivalent to auto-shutdown event)
az vm deallocate --resource-group FinBridge-RG --name vm-app --no-wait
az vm deallocate --resource-group FinBridge-RG --name vm-db --no-wait
az vm deallocate --resource-group FinBridge-RG --name vm-win --no-wait

# Verify VMs are stopping
sleep 10
az vm get-instance-view --resource-group FinBridge-RG --name vm-app --query "instanceView.statuses[?starts_with(code, 'PowerState')]"
```

Expected: VM PowerState changes to deallocating/deallocated

**Expected Impact**:
- **All VMs**: Power state transitions to "deallocated" over 30–60 seconds; no graceful shutdown
- **vm-app**: In-flight payment requests fail with connection reset; Java exceptions logged; any open transactions rolled back
- **vm-db**: PostgreSQL is forcibly killed; crash recovery begins on restart; database unavailable for 5–10 minutes
- **vm-win**: IIS stop event not sent; active HTTP connections dropped; RDP sessions disconnected
- **Customers**: All active checkouts fail; API calls timeout; customer sees "Something went wrong" message
- **Monitoring**: CloudWatch detects VM downtime; alerts fire immediately; on-call engineer paged

**Recovery**:
```bash
# Restart all VMs
az vm start --resource-group FinBridge-RG --name vm-app --no-wait
az vm start --resource-group FinBridge-RG --name vm-db --no-wait
az vm start --resource-group FinBridge-RG --name vm-win --no-wait

# Wait for VMs to start (5–10 minutes)
echo "Waiting for VMs to start..."
sleep 300

# Verify VMs are running
az vm get-instance-view --resource-group FinBridge-RG --name vm-app --query "instanceView.statuses[?starts_with(code, 'PowerState')]"
```

**Validation**:
```bash
# Verify all VMs are running and services are up
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'systemctl status payment-service && curl http://localhost:8080/health'

az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-db \
  --command-id RunShellScript \
  --scripts 'sudo -u postgres psql -c "SELECT NOW();"'

az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-win \
  --command-id RunPowerShellScript \
  --scripts 'Get-Service W3SVC | Select-Object Name, Status'
```

Expected: All services running, database responsive, IIS running

**RTO Target**: 5–10 minutes (VM restart + database crash recovery + service startup)

**CRITICAL REMEDIATION**: This scenario should NOT occur in production. Recommendations:
- Disable auto-shutdown on production VMs
- If cost control is needed, add auto-shutdown exemption for production resource group
- Use Azure Automation/DevOps to trigger shutdown only during designated maintenance windows (e.g., Sunday 02:00 UTC)

---

## SCENARIO K: Network Link Saturation (Egress Bandwidth Limit)

**Name**: Azure Network Bandwidth Exhaustion

**Description**: This test simulates sustained high-volume data transfer consuming available egress bandwidth. On Standard_B2ms VMs, egress is typically throttled at the platform level. This simulates:
- Large bulk data export request (month of transactions)
- Replication sync with offsite backup consuming all bandwidth
- Unintended data exfiltration (security breach)
- Backup tool running amok and uploading multiple copies of database

This is realistic because:
- Payment transaction data is large (multiple GB per month)
- Backup tools sometimes malfunction and create multiple copies
- Bulk reporting exports can consume 100s of GB
- Network bandwidth is a shared resource; no QoS between payment app and reporting

**Failure Type**: NETWORK

**Blast Radius**:
- **vm-app**: Outbound requests slow dramatically (500ms–10s latency to external APIs); payment service may timeout calling card processor or fraud check service
- **vm-db**: Replication or backup egress competes with payment traffic; latency variance increases
- **vm-win**: Reporting exports slow to crawl; users cancel downloads; reporting tools timeout
- **External services**: Card processor API may see timeouts and decline transactions as timeout = payment failure risk

**Go/No-Go Check**:
```bash
# Check baseline network metrics
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'sar -n DEV 1 3 | grep -E "IFACE|eth0"'
```

Expected: Network RX/TX <1 Mbps (idle)

**Trigger**:
```bash
# Generate sustained outbound traffic on vm-app
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts '
nohup bash -c "
for i in {1..50}; do
  dd if=/dev/zero bs=1M count=100 | gzip | curl -T - sftp://backup-server/bulkexport_$i.gz &
done
wait
" > /dev/null 2>&1 &
'

# Monitor network utilisation
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'watch -n 1 "sar -n DEV 1 1 | tail -2"'
```

**Expected Impact**:
- **vm-app**: Network egress spike to 100 Mbps+ (if available); payment API calls to external services (card processor) see 5–20 second latency (vs 200ms baseline)
- **Payment processing**: Card authorization calls timeout (typically 5–10 second timeout); payment marked as failed; customer sees "Transaction declined"
- **Fraud detection**: Real-time fraud scoring API calls timeout; high-risk transactions not detected; fraud losses increase
- **vm-db**: Replication bandwidth reduces; logical replication lag increases; read replica (if exists) falls further behind
- **Network**: Baseline bandwidth consumption increases from 0.5 Mbps to 50+ Mbps; if platform limit is 100 Mbps, headroom is consumed

**Recovery**:
```bash
# Kill the data transfer processes
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'pkill -f "bulkexport" && pkill -f "curl.*sftp"'

# Clear any stalled connections
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'ss -K dst 10.0.2.10'  # Kill old connections
```

**Validation**:
```bash
# Verify network traffic back to baseline
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'sar -n DEV 1 3 | grep -E "IFACE|eth0"'

# Test external API call latency
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'time curl -s https://api.example.com/health > /dev/null'
```

Expected: Network <1 Mbps, API call latency <500ms

**RTO Target**: <1 minute (kill data transfer processes)

---

## SCENARIO L: Application-Level Cascading Failure (Retry Storms)

**Name**: Exponential Backoff Failure Causing Resource Exhaustion

**Description**: This tests the failure scenario where a misbehaving payment service (or third-party service dependency) enters an exponential backoff retry loop, consuming all available resources. This simulates:
- Payment service bug causing all transactions to fail with 503
- Each failed transaction retries 10x with exponential backoff
- Payment service (Java) spawns thread per retry; thread pool exhausted
- vm-db receives 100x more queries than normal

This is realistic because:
- Exponential backoff is standard practice (AWS SDK, Spring Cloud, etc.)
- A bug affecting 1 endpoint can cascade to affect entire payment pipeline
- Thread pool exhaustion is common in resource-constrained Java applications
- Retry storms are a known cause of cascading failures in microservices

**Failure Type**: APPLICATION

**Blast Radius**:
- **vm-app**: Thread pool exhausted; all new requests rejected with 503; memory climbs as pending requests queue; Java heap pressure; service becomes unresponsive
- **vm-db**: Connection pool exhausted by retries; legitimate payment transactions cannot connect; database queue grows
- **vm-win**: Reporting service queries from failed retries; I/O contention; dashboard becomes slow
- **Customers**: All payment transactions fail; checkout is non-functional; revenue impact immediate

**Go/No-Go Check**:
```bash
# Verify payment service thread pool is healthy
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'curl -s http://localhost:8080/metrics | grep jvm_threads_live'
```

Expected: <50 threads (normal for idle service)

**Trigger**:
```bash
# Inject a 503 error into the payment endpoint
# (Simulated by modifying the health check to fail)
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts '
# Create a stub response file that returns 503
mkdir -p /tmp/payment-stub
echo "HTTP/1.1 503 Service Unavailable
Content-Length: 0

" > /tmp/payment-stub/503.txt

# Use iptables to redirect traffic to a stub server (or use application configuration)
# For now, simulate by causing the application to log errors
nohup bash -c "
  while true; do
    echo \"TRIGGERED: Simulating 503 errors for all payment requests\"
    sleep 10
  done
" > /dev/null 2>&1 &
'

# Trigger payment requests that will fail and retry
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts '
# Simulate 20 concurrent payment requests that will retry
for i in {1..20}; do
  curl -s http://localhost:8080/api/payments \
    -X POST \
    -d "{\"amount\": 99.99, \"customer_id\": $i}" \
    -H "Content-Type: application/json" \
    --retry 10 \
    --retry-delay 2 > /dev/null 2>&1 &
done
'

# Wait 30 seconds for retries to accumulate
sleep 30

# Check thread count and queue size
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'curl -s http://localhost:8080/metrics | grep -E "jvm_threads|tomcat_threads_busy"'
```

**Expected Impact**:
- **vm-app**: Thread count climbs from 50 to 1000+; memory climbs to 2GB+; CPU spike to 80%+; new requests receive 503 "Thread pool exhausted"
- **vm-db**: Connection pool jumps from 5 to 15+ connections; legitimate payment transactions from vm-app cannot connect; database queue grows to 100+
- **vm-win**: Reporting queries queue behind the retry requests; dashboard becomes unresponsive
- **Customers**: Payment funnel converts to 0%; customer support receives complaints

**Recovery**:
```bash
# Kill the retry storm by stopping the payment service
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'systemctl stop payment-service'

# Wait 30 seconds for connections to close and threads to drain
sleep 30

# Identify and fix the root cause (in this case, the 503 trigger)
# Remove the trigger
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'pkill -f "Simulating 503"'

# Restart the payment service
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'systemctl start payment-service'
```

**Validation**:
```bash
# Verify thread count back to normal
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts '
sleep 10 && curl -s http://localhost:8080/metrics | grep -E "jvm_threads_live|jvm_memory_used_bytes"'

# Test payment API is responsive
az vm run-command invoke \
  --resource-group FinBridge-RG \
  --name vm-app \
  --command-id RunShellScript \
  --scripts 'curl -s http://localhost:8080/health'
```

Expected: <50 threads, memory <1.5GB, /health returns 200

**RTO Target**: 2–3 minutes (stop service + fix root cause + restart)

---

## SUMMARY: SCENARIO COMPARISON MATRIX

| Scenario | Failure Type | Blast Radius | Severity | Recovery Time | Detectability |
|----------|--------------|--------------|----------|---------------|---------------|
| **A** – Memory Exhaustion | Application | vm-app | HIGH | 2 min | Immediate (alerts) |
| **B** – Connection Pool | Database | vm-app, vm-db | CRITICAL | 1.5 min | Immediate (connection errors) |
| **C** – NSG Rule | Network | All VMs (access) | CRITICAL | <30 sec | Delayed (alerts only) |
| **D** – Storage Soft-Delete | Storage | Data recovery | CRITICAL | 2 min (if <7 days) | Very delayed (days later) |
| **E** – Replication Lag | Database | vm-db, read-heavy | MEDIUM | 2–3 min | Delayed (10–30 sec lag) |
| **F** – Slow Query | Application + DB | vm-app, vm-db | CRITICAL | 1–2 min | Immediate (query timeout) |
| **G** – Bastion Unavailable | Network (Access) | All VMs (access) | CRITICAL | <30 sec | Immediate (connection fail) |
| **H** – Memory Leak (IIS) | Application | vm-win, vm-db | MEDIUM | 1 min | Delayed (30 min to manifest) |
| **I** – Data Corruption | Database / Storage | vm-db, Data | CRITICAL | 4–8 hours | Delayed (detected at startup) |
| **J** – Auto-Shutdown | Compute | All VMs | CRITICAL | 5–10 min | Scheduled (predictable) |
| **K** – Bandwidth | Network (Egress) | vm-app, vm-db | HIGH | <1 min | Immediate (latency spike) |
| **L** – Retry Storm | Application | vm-app, vm-db | CRITICAL | 2–3 min | Immediate (thread pool) |

---

## PRIORITY ORDER: Risk to Payment Service

### Tier 1 — CRITICAL (Immediate customer impact, complete payment halt)
1. **Scenario F** (Slow Query / Lock) — Fastest to occur, hardest to debug, direct payment block
2. **Scenario B** (Connection Pool) — Most likely in current config (20 connections is extremely low)
3. **Scenario L** (Retry Storm) — Cascading effect; service becomes unusable within minutes
4. **Scenario D** (Storage Backup Loss) — Long-tail event but unrecoverable; compliance disaster
5. **Scenario I** (Data Corruption) — Rare but permanent; RTO = hours

### Tier 2 — HIGH (Service degradation, functional impact)
6. **Scenario J** (Auto-Shutdown) — Scheduled outage; easily fixed by disabling feature
7. **Scenario A** (Memory Exhaustion) — Affects payment processing latency; not always catastrophic
8. **Scenario K** (Bandwidth Saturation) — Affects external API calls (card processor); failures cascade

### Tier 3 — MEDIUM (Access or operational degradation)
9. **Scenario C** (NSG Rule Misconfiguration) — No service impact, but operational paralysis
10. **Scenario G** (Bastion Unavailable) — Same as above; operations cannot respond
11. **Scenario E** (Replication Lag) — Affects read-heavy operations (fraud detection); not immediate
12. **Scenario H** (IIS Memory Leak) — Affects reporting, not payment processing directly

---

## DEPENDENCY MAP: Test Execution Order

**Phase 1 — Foundation Checks** (Run first, independently)
- ✓ Scenario A (Memory) — Establish baseline VM resource limits
- ✓ Scenario C (NSG) — Ensure network access is available for subsequent tests
- ✓ Scenario G (Bastion) — Confirm access path works

**Phase 2 — Application Layer** (After Phase 1)
- ✓ Scenario F (Slow Query) — Test application resilience to database issues
- ✓ Scenario L (Retry Storm) — Test thread pool limits
- ✓ Scenario H (IIS Memory) — Test Windows service recovery

**Phase 3 — Database Layer** (After Phase 2)
- ✓ Scenario B (Connection Pool) — Test PostgreSQL limits under load
- ✓ Scenario E (Replication Lag) — Test replication behavior (if configured)

**Phase 4 — Infrastructure Layer** (After Phase 3)
- ✓ Scenario K (Bandwidth) — Test network limits
- ✓ Scenario D (Storage Backup) — Verify backup integrity (read-only test, no recovery needed)

**Phase 5 — Scheduled/Rare Events** (Last, after all others pass)
- ✓ Scenario I (Data Corruption) — Document recovery procedure; do not execute in production
- ✓ Scenario J (Auto-Shutdown) — Execute during designated maintenance window only

**Dependencies** (Must complete before others):
- C (NSG) → All other tests (no access without NSG rule)
- G (Bastion) → All other tests (Bastion is access path)
- A (Memory baseline) → F, L (needed to understand normal resource levels)

---

## KNOWN GAPS: Resilience Risks NOT Safely Testable

### 1. **Actual Disk Failure / Corruption** (Scenario I – Partial Test Only)
**Risk**: Undetected filesystem corruption or storage controller failure  
**Why untestable**: Corrupting real data would require restore; too risky  
**Current mitigation**: Soft-delete backup (7 days); no long-term protection  
**Recommendation**:
- Implement Azure Site Recovery (ASR) replication to secondary region
- Test disaster recovery drills quarterly (off-production infrastructure)
- Enable PostgreSQL WAL archiving to separate storage account (for PITR beyond 7 days)
- Increase soft-delete retention from 7 to 30 days (compliance + safety margin)

### 2. **Multi-Region Failover / Geo-Redundancy**
**Risk**: Data centre failure, region-wide outage, or Azure regional event  
**Why untestable**: Requires redundant infrastructure in second region; not deployed  
**Current single-region deployment**: No redundancy; RTO = infinite for region-wide outage  
**Recommendation**:
- Deploy standby PostgreSQL replica in secondary region (passive, not active-active)
- Configure Azure Traffic Manager to route to secondary region on primary failure (auto-failover)
- Test quarterly: failover to secondary region, validate data freshness, failback

### 3. **Replication Failure / Split-Brain Scenario**
**Risk**: Primary and replica diverge; writes go to replica, causing data loss on failover  
**Why untestable**: Requires actual replication setup; single-node deployment  
**Current mitigation**: None; no replica exists  
**Recommendation**:
- Implement PostgreSQL streaming replication to secondary VM (or RDS read replica)
- Set up synchronous replication for payment transactions (higher RPO safety)
- Implement connection pooling failover logic in application (PgBouncer)
- Test quarterly: kill primary, verify replica promotion, validate no data loss

### 4. **Network Partition / Split-Brain (App ↔ DB)**
**Risk**: vm-app and vm-db cannot communicate, but both continue running  
**Why untestable**: Requires NSG partition that also breaks monitoring; operationally dangerous  
**Current mitigation**: None; NSG is restrictive but symmetric  
**Recommendation**:
- Implement database-level heartbeat monitoring (PostgreSQL pg_stat_replication)
- Add circuit breaker in payment service: if DB unreachable >5 seconds, fail fast (don't queue)
- Implement queuing (RabbitMQ/Event Hubs) for payment requests; retry only if connected

### 5. **Ransomware / Malicious Deletion with Backups**
**Risk**: Attacker encrypts vm-db data, deletes backups, demands ransom  
**Why untestable**: Requires simulating attacker access; too risky  
**Current mitigation**: Soft-delete backup (7 days); NSG restricts inbound  
**Recommendation**:
- Enable Azure Defender for Storage (detects mass deletion anomalies)
- Implement RBAC: separate storage account for backups, limit deletion permissions
- Add immutable backup policy: blobs locked for 30 days (cannot delete)
- Test quarterly: simulate deletion of backup blobs, verify immutability prevents purge

### 6. **Cascading Failure: vm-app → vm-db → External API**
**Risk**: Payment service fails, retries queue, db becomes unavailable, fraud API timeouts  
**Why partially testable**: Scenario L tests internal cascade; external API failure requires mock  
**Current mitigation**: Timeouts on external API calls; circuit breaker (if implemented)  
**Recommendation**:
- Implement bulkhead pattern: separate thread pools for payment vs fraud check calls
- Add chaos injection framework (Gremlin, Chaos Toolkit) for external dependency failures
- Test quarterly: kill external fraud detection API, verify payment service degrades gracefully

### 7. **Application Bug in Deployment (Blue/Green Failure)**
**Risk**: New version of payment service deployed with a bug; all requests fail instantly  
**Why untestable**: Requires actual buggy deployment; too risky  
**Current mitigation**: No automated rollback; manual fix required  
**Recommendation**:
- Implement health checks in deployment pipeline (e.g., 50 synthetic transactions post-deploy)
- Set up automated rollback: if error rate >5% for 2 min, rollback to previous version
- Test quarterly: deploy a broken version, verify automated rollback works

### 8. **Certificate / TLS Expiration**
**Risk**: HTTPS certificate on payment API expires; clients cannot connect  
**Why untestable**: Cannot safely set cert expiration to test  
**Current mitigation**: Certificate auto-renewal (Azure Key Vault); monitoring alerts  
**Recommendation**:
- Set alert for certificate expiration 30 days before (non-breaking test)
- Implement certificate pinning in clients (prevents MITM)
- Test quarterly: rotate certificate, verify no service disruption

### 9. **Insufficient Storage Space (Full Disk)**
**Risk**: vm-db /var/lib/postgresql grows to capacity; inserts fail  
**Why untestable**: Requires filling disk to capacity; could corrupt data  
**Current mitigation**: Standard LRS storage (elastic); no quota  
**Recommendation**:
- Monitor disk usage; set alert at 80% capacity
- Implement automated log rotation and old transaction purge policy
- Test yearly: create large table, grow to 80%, verify alerting works, then purge

### 10. **Load Testing Beyond Design (Capacity Limits)**
**Risk**: Payment processing during holiday season (10x normal volume) causes failure  
**Why partially testable**: Scenario B, E, K test individual limits; not combined  
**Current mitigation**: None; VM SKU not sized for peak load  
**Recommendation**:
- Conduct annual load test: ramp to 10x baseline traffic, identify breaking point
- Resize vm-app to Standard_D2s_v3 (4 vCPU, 8GB RAM) if tests show bottleneck
- Implement auto-scaling: launch second vm-app during peak hours (requires load balancer)

### 11. **PostgreSQL Major Version Upgrade (pg14 → pg15)**
**Risk**: Upgrade introduces breaking changes; payment queries fail; rollback is risky  
**Why untestable**: Requires major version installation and upgrade; risky  
**Current mitigation**: Manual upgrade procedure; tested offline  
**Recommendation**:
- Build standby replica with target version (pg15) in a test environment
- Test payment workload against pg15 for 1 week (non-production)
- Use logical replication to switch from pg14 to pg15 with zero downtime
- Document rollback procedure (demote pg15 replica, promote pg14 primary)

### 12. **Java GC Pause / Stop-the-World Event**
**Risk**: Full garbage collection pause for 10+ seconds; payment requests timeout  
**Why untestable**: GC behavior depends on heap size, live object count; hard to trigger  
**Current mitigation**: `-Xmx4g` is low; high GC frequency expected  
**Recommendation**:
- Add GC logging: `-Xloggc:/var/log/payment-service-gc.log -XX:+PrintGCDetails`
- Monitor GC pause time (should be <100ms per pause)
- If pauses >1 sec, increase heap to 6GB or switch to low-pause GC (`-XX:+UseG1GC`)
- Test quarterly: load test while monitoring GC; verify no pause >500ms

---

## APPENDICES

### A. Pre-Test Checklist
- [ ] Verify all VMs are running and healthy
- [ ] Confirm Bastion connectivity to all VMs
- [ ] Verify database backups are current and restorable
- [ ] Confirm monitoring alerts are active (CloudWatch, Application Insights)
- [ ] Notify on-call team that resilience tests are running (no page on expected alerts)
- [ ] Disable auto-remediation (if any) that could interfere with testing
- [ ] Document test execution time for audit trail

### B. Post-Test Validation
- [ ] All VMs returned to normal state (no stuck processes, memory, connections)
- [ ] All services responding to health checks
- [ ] Database consistency verified (transaction count, data checksum)
- [ ] Logs reviewed for errors/warnings during test and recovery
- [ ] Metrics baseline restored (CPU, memory, network, disk I/O)
- [ ] Backups completed successfully post-test

### C. Tools and Commands Reference

**Azure CLI Quick Commands**:
```bash
# List all VMs in resource group
az vm list --resource-group FinBridge-RG -o table

# Execute command on VM
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'command here'

# Check VM status
az vm get-instance-view --resource-group FinBridge-RG --name vm-app --query "instanceView.statuses[?starts_with(code, 'PowerState')]"

# Start/stop VM
az vm start --resource-group FinBridge-RG --name vm-app
az vm deallocate --resource-group FinBridge-RG --name vm-app
```

**PostgreSQL Commands**:
```bash
# Check connections
sudo -u postgres psql -c "SELECT count(*) FROM pg_stat_activity;"

# Kill long-running query
sudo -u postgres psql -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE duration > INTERVAL '1 minute';"

# Backup database
sudo -u postgres pg_dump -d payments -F c -f /tmp/payments_backup.dump

# Restore database
sudo -u postgres pg_restore -d payments -c /tmp/payments_backup.dump
```

**System Monitoring**:
```bash
# CPU, memory, I/O
top -b -n 1 | head -20
vmstat 1 3
iostat -x 1 3

# Network
netstat -tulpn | grep LISTEN
ss -tulpn | grep :5432

# Logs
journalctl -u payment-service -n 50 -f
sudo tail -f /var/log/postgresql/postgresql.log
```

---

## DOCUMENT HISTORY

| Date | Author | Change | Approval |
|------|--------|--------|----------|
| 2026-06-16 | Cloud Resilience Engineering | Initial draft: 12 scenarios | Pending |
| | | | |

---

**Next Review**: 2026-09-16 (Quarterly)  
**Last Tested**: Never (document is draft)  
**Approval Gate**: Security, Compliance, Operations review required before execution
