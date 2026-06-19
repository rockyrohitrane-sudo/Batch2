# Azure Payment Service — Resilience Test Quick Reference

**Version**: 1.0  
**Last Updated**: 2026-06-16  
**Audience**: Operations, on-call engineers, incident response

---

## One-Line Test Commands

### Scenario A: Memory Exhaustion
```bash
# Trigger memory hog
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'nohup bash -c "while true; do dd if=/dev/zero bs=1M count=1000 >> /tmp/memhog; done" > /dev/null 2>&1 &'

# Verify impact (watch heap pressure)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'free -h && jps -l'

# Recovery (kill hog + restart service)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'pkill -f "dd if=/dev/zero" && rm -f /tmp/memhog && systemctl restart payment-service'
```

---

### Scenario B: Connection Pool Exhaustion
```bash
# Trigger (open 15 held connections)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'for i in {1..15}; do nohup psql -h 10.0.2.10 -U paymentdb -d payments -c "SELECT pg_sleep(600);" > /dev/null 2>&1 & done; sleep 5'

# Verify connections maxed out
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo -u postgres psql -c "SELECT count(*) as active_connections FROM pg_stat_activity;"'

# Recovery (kill slow connections)
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo -u postgres psql -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query ~ \"pg_sleep\";"'
```

---

### Scenario C: NSG Ingress Rule Misconfiguration
```bash
# Trigger (deny SSH from Bastion)
az network nsg rule update --resource-group FinBridge-RG --nsg-name app-nsg --name AllowBastionSSH --access Deny

# Verify no access (will timeout)
timeout 10 az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'hostname' || echo "Access denied as expected"

# Recovery (restore rule)
az network nsg rule update --resource-group FinBridge-RG --nsg-name app-nsg --name AllowBastionSSH --access Allow

# Validate
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'hostname && date'
```

---

### Scenario D: Storage Backup Soft-Delete Loss (View Only)
```bash
# Check soft-delete status
az storage account blob-service-properties show --account-name finbridgesa --resource-group FinBridge-RG --query "deleteRetentionPolicy.{enabled, days:days}"

# List deleted blobs within retention
az storage blob list --account-name finbridgesa --container-name "db-backups" --include d --auth-mode login

# Ensure 7-day retention
az storage account blob-service-properties update --account-name finbridgesa --resource-group FinBridge-RG --enable-delete-retention true --delete-retention-days 7
```

---

### Scenario E: PostgreSQL Replication Lag (Load Test)
```bash
# Trigger (heavy insert load)
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo -u postgres psql -d payments -c "CREATE TABLE IF NOT EXISTS load_test (id BIGSERIAL PRIMARY KEY, data TEXT, created_at TIMESTAMP DEFAULT NOW());" && nohup bash -c "for i in {1..300}; do echo \"INSERT INTO load_test (data) VALUES (INSERT_TEST_$i);\" | sudo -u postgres psql -d payments; done" > /tmp/load_test.log 2>&1 &'

# Monitor load (high CPU/I/O)
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'vmstat 1 3 && iostat -x 1 3'

# Recovery (stop load + cleanup)
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'pkill -f "INSERT_TEST" && sudo -u postgres psql -d payments -c "TRUNCATE load_test;"'
```

---

### Scenario F: Slow Query / Lock Cascade
```bash
# Trigger (120-second sleep in transaction)
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'nohup sudo -u postgres psql -d payments -c "BEGIN; SELECT COUNT(*) FROM transactions; SELECT pg_sleep(120); COMMIT;" > /dev/null 2>&1 &'

# Verify lock (new queries timeout)
sleep 5 && timeout 10 az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'psql -h 10.0.2.10 -U paymentdb -d payments -c "INSERT INTO transactions (amount, customer_id, status) VALUES (99.99, 1, \"pending\");"' || echo "Query timed out as expected"

# Recovery (kill slow query)
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo -u postgres psql -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE query LIKE \"%pg_sleep%\";"'
```

---

### Scenario G: Bastion Service Unavailable (Simulated)
```bash
# Trigger (block Bastion outbound)
az network nsg rule create --resource-group FinBridge-RG --nsg-name bastion-nsg --name DenyAllOutbound --priority 100 --direction Outbound --source-address-prefixes "*" --source-port-ranges "*" --destination-address-prefixes "*" --destination-port-ranges "*" --access Deny

# Verify unreachable
timeout 10 az network bastion ssh --name FinBridge-Bastion --resource-group FinBridge-RG --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-app --query id -o tsv)" --auth-type password --command "hostname" || echo "Bastion unreachable as expected"

# Recovery (remove block)
az network nsg rule delete --resource-group FinBridge-RG --nsg-name bastion-nsg --name DenyAllOutbound

# Validate
az network bastion ssh --name FinBridge-Bastion --resource-group FinBridge-RG --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-app --query id -o tsv)" --auth-type password --command "hostname"
```

---

### Scenario H: IIS Memory Leak (Windows VM)
```bash
# Trigger (allocate large memory blocks)
az vm run-command invoke --resource-group FinBridge-RG --name vm-win --command-id RunPowerShellScript --scripts '$MemHog = @(); for ($i = 1; $i -le 1000; $i++) { $MemHog += New-Object System.Object[] (1000000); Write-Host "Allocated $i MB..."; Start-Sleep -Milliseconds 100 }'

# Verify memory spike
az vm run-command invoke --resource-group FinBridge-RG --name vm-win --command-id RunPowerShellScript --scripts 'Get-Process w3wp | Select-Object Name, @{Name="Memory(MB)"; Expression={[math]::Round($_.WorkingSet/1MB, 2)}}'

# Recovery (kill w3wp, IIS restarts it)
az vm run-command invoke --resource-group FinBridge-RG --name vm-win --command-id RunPowerShellScript --scripts 'Stop-Process -Name w3wp -Force; Start-Sleep -Seconds 5'

# Validate
az vm run-command invoke --resource-group FinBridge-RG --name vm-win --command-id RunPowerShellScript --scripts 'Get-Process w3wp | Select-Object Name, @{Name="Memory(MB)"; Expression={[math]::Round($_.WorkingSet/1MB, 2)}}'
```

---

### Scenario I: Data Corruption Detection (Documentation Only)

**Note**: This scenario requires PostgreSQL crash recovery simulation. **Do NOT execute in production.**

```bash
# View recovery procedure (read-only)
cat RESILIENCE-TEST-PLAN.md | grep -A 50 "SCENARIO I"

# Verify backup exists (safe check)
az storage blob list --account-name finbridgesa --container-name "db-backups" --auth-mode login
```

---

### Scenario J: Auto-Shutdown Trigger
```bash
# Verify auto-shutdown schedule
az vm auto-shutdown show --resource-group FinBridge-RG --vm-name vm-app

# Simulate shutdown (DANGEROUS - only in test)
az vm deallocate --resource-group FinBridge-RG --name vm-app --no-wait
az vm deallocate --resource-group FinBridge-RG --name vm-db --no-wait
az vm deallocate --resource-group FinBridge-RG --name vm-win --no-wait

# Wait 60 seconds for VMs to stop
sleep 60

# Restart all VMs
az vm start --resource-group FinBridge-RG --name vm-app --no-wait
az vm start --resource-group FinBridge-RG --name vm-db --no-wait
az vm start --resource-group FinBridge-RG --name vm-win --no-wait

# Wait 5–10 minutes for startup + crash recovery
echo "Waiting 10 minutes for VMs and services to fully start..."
sleep 600

# Validate all services online
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'systemctl status payment-service'
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo -u postgres psql -c "SELECT NOW();"'
```

---

### Scenario K: Network Bandwidth Saturation
```bash
# Trigger (large data transfer)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'nohup bash -c "for i in {1..50}; do dd if=/dev/zero bs=1M count=100 | curl -T - sftp://backup-server/bulkexport_$i.gz & done; wait" > /dev/null 2>&1 &'

# Monitor network spike
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'sar -n DEV 1 5'

# Verify API latency (should spike)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'time curl -s https://api.example.com/health'

# Recovery (kill transfers)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'pkill -f "bulkexport" && pkill -f "curl.*sftp"'

# Validate (network back to baseline)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'sar -n DEV 1 3'
```

---

### Scenario L: Retry Storm / Cascading Failure
```bash
# Trigger (inject 503 errors + retry requests)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'for i in {1..20}; do curl -s http://localhost:8080/api/payments -X POST -d "{\"amount\": 99.99, \"customer_id\": $i}" -H "Content-Type: application/json" --retry 10 --retry-delay 2 > /dev/null 2>&1 & done'

# Monitor thread exhaustion
sleep 10 && az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'curl -s http://localhost:8080/metrics | grep jvm_threads_live'

# Verify connection pool exhaustion
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo -u postgres psql -c "SELECT count(*) FROM pg_stat_activity;"'

# Recovery (stop service + restart)
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'systemctl stop payment-service && sleep 30 && systemctl start payment-service'

# Validate (threads + connections back to normal)
sleep 10 && az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'curl -s http://localhost:8080/metrics | grep jvm_threads_live'
```

---

## Pre-Test Checklist

```bash
# 1. Verify all VMs running
az vm list --resource-group FinBridge-RG --query "[].{Name:name, PowerState:powerState}" -o table

# 2. Verify Bastion connectivity
az network bastion ssh --name FinBridge-Bastion --resource-group FinBridge-RG --target-resource-id "$(az vm show -d -g FinBridge-RG -n vm-app --query id -o tsv)" --auth-type password --command "hostname"

# 3. Verify database is healthy
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo -u postgres psql -c "SELECT datname, pg_database_size(datname) FROM pg_database WHERE datname = \"payments\";"'

# 4. Verify payment service running
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'jps -l | grep -i payment && curl -s http://localhost:8080/health'

# 5. Disable auto-remediation (if exists)
# - Disable any CloudWatch alarms that auto-trigger remediation
# - Notify ops that alerts are expected

# 6. Verify monitoring is active
az monitor metrics list --resource /subscriptions/{SUB_ID}/resourceGroups/FinBridge-RG/providers/Microsoft.Compute/virtualMachines/vm-app
```

---

## Post-Test Validation

```bash
# 1. All VMs running
az vm list --resource-group FinBridge-RG --query "[].{Name:name, PowerState:powerState}" -o table

# 2. All services healthy
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'jps -l && curl http://localhost:8080/health'
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo systemctl status postgresql && sudo -u postgres psql -c "SELECT NOW();"'
az vm run-command invoke --resource-group FinBridge-RG --name vm-win --command-id RunPowerShellScript --scripts 'Get-Service W3SVC | Select-Object Name, Status'

# 3. No long-running processes
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'ps aux | grep -E "dd|memhog|sleep" | grep -v grep || echo "No stray processes"'

# 4. Resource metrics back to baseline
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'free -h && top -b -n1 | head -3'
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'vmstat 1 1 && sudo -u postgres psql -c "SELECT count(*) FROM pg_stat_activity;"'

# 5. Database consistency check
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo -u postgres psql -d payments -c "SELECT COUNT(*) FROM transactions; SELECT SUM(amount) FROM transactions;"'

# 6. Review logs for errors
az vm run-command invoke --resource-group FinBridge-RG --name vm-app --command-id RunShellScript --scripts 'journalctl -u payment-service -n 20'
az vm run-command invoke --resource-group FinBridge-RG --name vm-db --command-id RunShellScript --scripts 'sudo tail -20 /var/log/postgresql/postgresql.log'
```

---

## Recommended Test Sequence

1. **Day 1** (Foundation):
   - [ ] Scenario C (NSG rule) — Ensure access works
   - [ ] Scenario G (Bastion) — Ensure remote access restored
   - [ ] Scenario A (Memory) — Baseline resource behavior

2. **Day 2** (Application):
   - [ ] Scenario F (Slow query) — Most likely real failure
   - [ ] Scenario B (Connection pool) — Low 20-connection limit
   - [ ] Scenario L (Retry storm) — Cascading failure detection

3. **Day 3** (Database):
   - [ ] Scenario E (Replication lag) — Load behavior
   - [ ] Scenario D (Backup soft-delete) — Read-only verification

4. **Day 4** (Infrastructure):
   - [ ] Scenario K (Bandwidth) — Network limits
   - [ ] Scenario H (IIS memory) — Windows service recovery
   - [ ] Scenario J (Auto-shutdown) — Cost-saving risk

5. **Post-execution**:
   - [ ] Scenario I (Data corruption) — Documentation review (no execution)
   - [ ] Run full post-test validation
   - [ ] Document all findings in incident log

---

## Emergency Quick Reference

| Scenario | What's Broken | Quick Fix | RTO |
|----------|--------------|----------|-----|
| **A** — Memory | Payment service slow | `systemctl restart payment-service` | 1 min |
| **B** — DB Connections | "Too many connections" error | `SELECT pg_terminate_backend(...)` | 1.5 min |
| **C** — NSG Rule | No SSH access | `az network nsg rule update ... --access Allow` | <30 sec |
| **D** — Backup Lost | Data cannot be restored | Restore from 7-day soft-delete | 2–3 min |
| **E** — Replication Lag | Reports stale by 30+ sec | Stop load, wait for catch-up | 2–3 min |
| **F** — Slow Query | Payments hanging | `SELECT pg_terminate_backend(...)` | 1 min |
| **G** — Bastion Down | Cannot access VMs | Contact Azure / restart Bastion | <1 min |
| **H** — IIS Leak | Dashboard slow | `Stop-Process -Name w3wp -Force` | 1 min |
| **I** — DB Corrupt | Data lost / unbootable | Restore from backup | 4+ hours |
| **J** — Auto-Shutdown | All VMs powered off | `az vm start ...` | 5–10 min |
| **K** — Bandwidth Full | External APIs timeout | Kill bulk transfer | <1 min |
| **L** — Retry Storm | All requests fail | `systemctl restart payment-service` | 2–3 min |

---

## Resources

- **Full Test Plan**: [RESILIENCE-TEST-PLAN.md](RESILIENCE-TEST-PLAN.md)
- **Scenario Details**: Click scenario letter (A–L) in full plan
- **Known Gaps**: [Section "Known Gaps"](RESILIENCE-TEST-PLAN.md#known-gaps-resilience-risks-not-safely-testable)
- **Approval Gate**: Security & Operations review required before first execution
