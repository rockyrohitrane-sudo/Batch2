# Apache Health Monitor - Quick Reference

## One-Line Commands

### Installation & Setup
```bash
sudo cp apache-health-monitor.sh /usr/local/bin/ && sudo chmod 755 /usr/local/bin/apache-health-monitor.sh
sudo touch /var/log/payment-monitor.log && sudo chmod 644 /var/log/payment-monitor.log
```

### Start Monitoring
```bash
sudo /usr/local/bin/apache-health-monitor.sh          # Foreground
sudo nohup /usr/local/bin/apache-health-monitor.sh &  # Background
```

### Test Mode
```bash
sudo /usr/local/bin/apache-health-monitor.sh --dry-run
```

### View Logs
```bash
sudo tail -f /var/log/payment-monitor.log           # Real-time
sudo grep -E "ERROR|WARN" /var/log/payment-monitor.log  # Issues only
sudo grep DRY-RUN /var/log/payment-monitor.log     # Dry-run logs
```

### Stop Monitoring
```bash
sudo kill $(cat /var/run/apache-health-monitor.pid)
sudo systemctl stop apache-health-monitor.service
```

### Check Status
```bash
ps aux | grep apache-health-monitor      # Running process
cat /var/run/apache-health-monitor.pid   # PID
sudo systemctl status apache2            # Apache status
curl -i http://localhost:80              # Health endpoint
```

---

## Common Troubleshooting Commands

### Fix "Monitor already running"
```bash
sudo kill -9 $(cat /var/run/apache-health-monitor.pid) 2>/dev/null || true
sudo rm -f /var/run/apache-health-monitor.pid
```

### Verify Health Endpoint
```bash
# Simple test
curl http://localhost:80

# With HTTP status code
curl -w "\nStatus: %{http_code}\n" http://localhost:80

# Verbose output
curl -v http://localhost:80
```

### Check Apache Status
```bash
sudo systemctl status apache2
sudo systemctl restart apache2
sudo apachectl configtest
```

### View Thread Dumps
```bash
ls -lh /var/log/apache-health-monitor-dumps/
sudo tail /var/log/apache-health-monitor-dumps/apache_dump_*.txt
```

---

## Systemd Service Commands

```bash
# Install service
sudo systemctl daemon-reload

# Start/stop/restart
sudo systemctl start apache-health-monitor.service
sudo systemctl stop apache-health-monitor.service
sudo systemctl restart apache-health-monitor.service

# Enable/disable on boot
sudo systemctl enable apache-health-monitor.service
sudo systemctl disable apache-health-monitor.service

# View status
sudo systemctl status apache-health-monitor.service

# View service logs
sudo journalctl -u apache-health-monitor.service -f
sudo journalctl -u apache-health-monitor.service -n 50
```

---

## Configuration Quick Edit

```bash
# Edit script (be careful with these changes)
sudo nano /usr/local/bin/apache-health-monitor.sh

# Key variables to modify:
readonly HEALTH_ENDPOINT="http://localhost:80"        # Line ~12
readonly CHECK_INTERVAL=30                             # Line ~13
readonly LOG_FILE="/var/log/payment-monitor.log"      # Line ~11
readonly APACHE_SERVICE="apache2"                      # Line ~15
```

---

## Log File Locations

| File | Purpose |
|------|---------|
| `/var/log/payment-monitor.log` | Main script logs |
| `/var/log/apache-health-monitor-dumps/` | Thread dumps directory |
| `/var/run/apache-health-monitor.pid` | PID file |

---

## Expected Log Output Examples

### Successful Start
```
[2026-06-11 14:30:45] [INFO] ==========================================
[2026-06-11 14:30:45] [INFO] Apache Health Monitor Starting
[2026-06-11 14:30:45] [INFO] ==========================================
[2026-06-11 14:30:45] [INFO] Original apache2 state: active
[2026-06-11 14:30:45] [INFO] Monitor PID file written: /var/run/apache-health-monitor.pid
[2026-06-11 14:30:45] [INFO] Starting apache health monitor daemon
[2026-06-11 14:30:45] [INFO] Health endpoint: http://localhost:80
[2026-06-11 14:30:45] [INFO] Check interval: 30 seconds
```

### Health Check Pass
```
[2026-06-11 14:31:15] [INFO] Health check recovered after 2 failure(s)
```

### Service Restart
```
[2026-06-11 14:31:45] [WARN] Health check failed (attempt 1)
[2026-06-11 14:32:15] [WARN] Health check failed (attempt 2)
[2026-06-11 14:32:15] [WARN] Health check failed. Initiating apache restart sequence
[2026-06-11 14:32:15] [INFO] Capturing apache thread dump to /var/log/apache-health-monitor-dumps/apache_dump_20260611_143215.txt
[2026-06-11 14:32:15] [INFO] Thread dump completed: /var/log/apache-health-monitor-dumps/apache_dump_20260611_143215.txt
[2026-06-11 14:32:15] [WARN] Restarting apache2 service
[2026-06-11 14:32:16] [INFO] apache2 restart successful
[2026-06-11 14:32:18] [INFO] apache2 is running
```

### Graceful Shutdown
```
[2026-06-11 14:35:00] [WARN] Rolling back to original service state
[2026-06-11 14:35:00] [INFO] Restoring apache2 to active state
[2026-06-11 14:35:01] [INFO] Rollback complete, monitoring stopped
```

---

## Performance Monitoring

```bash
# Monitor script resource usage
watch -n 1 'ps aux | grep apache-health-monitor'

# Check CPU/Memory
ps aux | grep apache-health-monitor | grep -v grep

# Monitor log file growth
watch -n 5 'ls -lh /var/log/payment-monitor.log'

# Count log entries per minute
watch -n 60 'wc -l /var/log/payment-monitor.log'
```

---

## Dry-Run Testing Checklist

Before running in production, test with `--dry-run`:

```bash
# 1. Start in dry-run mode
sudo /usr/local/bin/apache-health-monitor.sh --dry-run

# 2. In another terminal, verify endpoint is up
curl http://localhost:80

# 3. Stop Apache to trigger failure simulation
sudo systemctl stop apache2

# 4. Let script run for a few cycles (watch the logs)
sudo tail -f /var/log/payment-monitor.log

# 5. Verify logs show "DRY-RUN Would restart" (not actual restart)
grep "DRY-RUN" /var/log/payment-monitor.log

# 6. Stop the monitor (Ctrl+C)
# 7. Verify Apache is still stopped (because it was dry-run)
sudo systemctl status apache2

# 8. Manually restart Apache
sudo systemctl start apache2

# 9. Now run in production mode
```

---

## Integration with Monitoring Tools

### Nagios/Icinga Check
```bash
#!/bin/bash
if ps aux | grep -q "[a]pache-health-monitor.sh"; then
    echo "OK - Monitor running"
    exit 0
else
    echo "CRITICAL - Monitor not running"
    exit 2
fi
```

### Prometheus Metrics Export
```bash
# Extract metrics from logs
grep -c ERROR /var/log/payment-monitor.log
grep -c WARN /var/log/payment-monitor.log
cat /var/run/apache-health-monitor.pid
```

### Slack Alert Integration
```bash
# Add to restart_apache() function:
curl -X POST https://hooks.slack.com/services/YOUR/WEBHOOK/URL \
  -d '{"text": "Apache health check failed, restarting..."}'
```

---

## Debug Mode

For troubleshooting, add debug output:

```bash
# Enable bash debug mode
bash -x /usr/local/bin/apache-health-monitor.sh

# Or add 'set -x' to the script after the initial set -euo pipefail
```

---

## Backup & Restore

```bash
# Backup script and logs
sudo tar czf ~/apache-monitor-backup.tar.gz \
    /usr/local/bin/apache-health-monitor.sh \
    /var/log/payment-monitor.log \
    /var/log/apache-health-monitor-dumps/

# Restore
sudo tar xzf ~/apache-monitor-backup.tar.gz -C /
```
