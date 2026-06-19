# Apache Health Monitor - Troubleshooting & FAQ

Complete troubleshooting guide and frequently asked questions for the Apache Health Monitor script.

## Table of Contents

1. [Installation Issues](#installation-issues)
2. [Runtime Issues](#runtime-issues)
3. [Logging Issues](#logging-issues)
4. [Service Control Issues](#service-control-issues)
5. [Health Check Issues](#health-check-issues)
6. [Performance Issues](#performance-issues)
7. [FAQ](#faq)
8. [Getting Help](#getting-help)

---

## Installation Issues

### Problem: "Permission denied" when trying to copy script

**Symptom:**
```
cp: cannot open 'apache-health-monitor.sh' for reading: Permission denied
```

**Solution:**
```bash
# Ensure you have read permissions on source file
ls -la apache-health-monitor.sh

# Use sudo for copy operation
sudo cp apache-health-monitor.sh /usr/local/bin/

# Or make it executable first
chmod 755 apache-health-monitor.sh
sudo cp apache-health-monitor.sh /usr/local/bin/
```

---

### Problem: Script shows "command not found" errors

**Symptom:**
```
apache-health-monitor.sh: line 42: curl: command not found
```

**Solution:**
```bash
# Install required packages
sudo apt-get update
sudo apt-get install -y curl

# Optional: install gdb for better thread dumps
sudo apt-get install -y gdb

# Verify installations
which curl
which gdb
```

---

### Problem: "set -euo pipefail" causing errors on older bash

**Symptom:**
```
bash: set: pipefail: invalid option
```

**Solution:**
```bash
# Verify bash version (should be 3.1+)
bash --version

# On Ubuntu 22.04, bash is 5.1+, so this shouldn't happen
# If it does, reinstall bash:
sudo apt-get install --reinstall bash
```

---

## Runtime Issues

### Problem: Monitor won't start - "operation not permitted"

**Symptom:**
```
/var/log/payment-monitor.log: Permission denied
```

**Solution:**
```bash
# Verify log file permissions
ls -la /var/log/payment-monitor.log

# Fix permissions
sudo touch /var/log/payment-monitor.log
sudo chmod 644 /var/log/payment-monitor.log
sudo chown root:root /var/log/payment-monitor.log

# Try starting again
sudo /usr/local/bin/apache-health-monitor.sh --dry-run
```

---

### Problem: "Monitor already running" error

**Symptom:**
```
ERROR: Monitor already running with PID 12345
```

**Solution:**

Option 1 - Monitor is legitimately running:
```bash
# Check if it's actually running
ps aux | grep apache-health-monitor | grep -v grep

# If it is, stop it first
sudo kill $(cat /var/run/apache-health-monitor.pid)

# Wait a moment then start again
sleep 2
sudo /usr/local/bin/apache-health-monitor.sh
```

Option 2 - Stale PID file:
```bash
# Remove stale PID file
sudo rm -f /var/run/apache-health-monitor.pid

# Start monitor again
sudo /usr/local/bin/apache-health-monitor.sh
```

Option 3 - Kill by process name:
```bash
# Find and kill by process name
sudo pkill -f apache-health-monitor.sh

# Start again
sudo /usr/local/bin/apache-health-monitor.sh
```

---

### Problem: Script exits immediately with no error message

**Symptom:**
```bash
$ sudo /usr/local/bin/apache-health-monitor.sh
$ # Exits with no output
```

**Solution:**

1. Check script syntax:
```bash
bash -n /usr/local/bin/apache-health-monitor.sh
```

2. Run in debug mode:
```bash
bash -x /usr/local/bin/apache-health-monitor.sh 2>&1 | head -50
```

3. Check log file:
```bash
sudo tail -f /var/log/payment-monitor.log
```

4. Check for dependencies:
```bash
# Verify all required commands exist
for cmd in curl systemctl grep sed; do
    command -v "$cmd" || echo "Missing: $cmd"
done
```

---

## Logging Issues

### Problem: Log file not being created

**Symptom:**
```
/var/log/payment-monitor.log doesn't exist after running script
```

**Solution:**

1. Check if `/var/log` is writable:
```bash
sudo touch /var/log/payment-monitor.log
sudo chmod 644 /var/log/payment-monitor.log
```

2. Check if script reached logging initialization:
```bash
# Add a test log manually
sudo echo "test" > /var/log/payment-monitor.log

# Then run script again
sudo /usr/local/bin/apache-health-monitor.sh --dry-run

# Check if it appended
cat /var/log/payment-monitor.log
```

3. If still not working, check script permissions:
```bash
ls -la /usr/local/bin/apache-health-monitor.sh
# Should show: -rwxr-xr-x
```

---

### Problem: Logs show "permission denied" errors

**Symptom:**
```
[2026-06-11 14:30:45] [INFO] Health check passed
[2026-06-11 14:31:15] [ERROR] Cannot write to log
```

**Solution:**

```bash
# Check current log file permissions
ls -la /var/log/payment-monitor.log

# Ensure it's world-writable (or at least owner-writable)
sudo chmod 666 /var/log/payment-monitor.log

# Or, if running as non-root, add to sudoers:
sudo visudo

# Add line:
labadmin ALL=(ALL) NOPASSWD: /usr/bin/tee /var/log/payment-monitor.log

# Restart script
sudo /usr/local/bin/apache-health-monitor.sh
```

---

### Problem: Log file is too large

**Symptom:**
```
$ ls -lh /var/log/payment-monitor.log
-rw-r--r-- 1 root root 5.2G  Jun 11 15:00 payment-monitor.log
```

**Solution:**

1. Set up log rotation:
```bash
sudo tee /etc/logrotate.d/apache-health-monitor > /dev/null << 'EOF'
/var/log/payment-monitor.log {
    daily
    rotate 7
    compress
    delaycompress
    notifempty
    create 0644 root root
    sharedscripts
    postrotate
        /bin/systemctl reload-or-restart apache-health-monitor.service > /dev/null 2>&1 || true
    endscript
}
EOF

# Test logrotate
sudo logrotate -f /etc/logrotate.d/apache-health-monitor
```

2. Or manually rotate:
```bash
# Backup current log
sudo mv /var/log/payment-monitor.log /var/log/payment-monitor.log.$(date +%s)

# Restart monitor (creates new log)
sudo systemctl restart apache-health-monitor.service

# Compress old logs
sudo gzip /var/log/payment-monitor.log.*
```

---

## Service Control Issues

### Problem: Systemd service won't start

**Symptom:**
```
$ sudo systemctl start apache-health-monitor.service
Job for apache-health-monitor.service failed. See "systemctl status apache-health-monitor.service" and "journalctl -xe" for details.
```

**Solution:**

1. Check service file syntax:
```bash
sudo systemd-analyze verify /etc/systemd/system/apache-health-monitor.service
```

2. View detailed error:
```bash
sudo systemctl status apache-health-monitor.service -l
sudo journalctl -u apache-health-monitor.service -n 50
```

3. Run script manually to test:
```bash
sudo /usr/local/bin/apache-health-monitor.sh --dry-run
```

4. Check dependencies are running:
```bash
sudo systemctl status apache2
curl http://localhost:80
```

---

### Problem: Service keeps restarting

**Symptom:**
```
Jun 11 14:30:45 host systemd[1]: apache-health-monitor.service: Main process exited, code=exited, status=1/FAILURE
Jun 11 14:30:55 host systemd[1]: apache-health-monitor.service: Service hold-off time over, scheduling restart.
Jun 11 14:31:05 host systemd[1]: apache-health-monitor.service: Scheduled restart job, restart counter is at 5.
```

**Solution:**

1. Check what's causing exit:
```bash
sudo journalctl -u apache-health-monitor.service -b -n 100
```

2. Run script with debugging:
```bash
bash -x /usr/local/bin/apache-health-monitor.sh 2>&1 | tail -30
```

3. Increase restart limits in service file:
```bash
sudo nano /etc/systemd/system/apache-health-monitor.service

# Change:
StartLimitInterval=300      # From 300 to 1200
StartLimitBurst=5           # From 5 to 10
```

4. Reload and test:
```bash
sudo systemctl daemon-reload
sudo systemctl restart apache-health-monitor.service
```

---

### Problem: Can't stop service

**Symptom:**
```
$ sudo systemctl stop apache-health-monitor.service
# Hangs indefinitely
```

**Solution:**

1. Force kill the service:
```bash
sudo systemctl kill -9 apache-health-monitor.service
```

2. Or kill by PID:
```bash
sudo kill -9 $(cat /var/run/apache-health-monitor.pid)
```

3. Clean up:
```bash
sudo rm -f /var/run/apache-health-monitor.pid
```

4. Restart:
```bash
sudo systemctl daemon-reload
sudo systemctl start apache-health-monitor.service
```

---

## Health Check Issues

### Problem: "Cannot reach health endpoint" error

**Symptom:**
```
[2026-06-11 14:31:15] [ERROR] Cannot reach health endpoint: http://localhost:80
```

**Solution:**

1. Verify Apache is running:
```bash
sudo systemctl status apache2
# If not running, start it:
sudo systemctl start apache2
```

2. Test endpoint manually:
```bash
curl -v http://localhost:80
curl -w "\nStatus: %{http_code}\n" http://localhost:80
```

3. Check Apache is listening:
```bash
sudo netstat -tlnp | grep apache
# Or with newer systems:
sudo ss -tlnp | grep apache
```

4. Check firewall isn't blocking:
```bash
sudo iptables -L -n | grep 80
# If blocked, allow it:
sudo ufw allow 80/tcp
```

5. Verify localhost resolves:
```bash
ping localhost
curl -v http://127.0.0.1:80
```

---

### Problem: Health check returns wrong HTTP code

**Symptom:**
```
[2026-06-11 14:31:15] [WARN] Health check failed (attempt 1)
# But curl manually returns 200
```

**Solution:**

1. Test with exact curl command used:
```bash
curl -s -o /dev/null -w "%{http_code}" http://localhost:80
```

2. Check if endpoint returns 200 only for specific requests:
```bash
# Try with header
curl -H "User-Agent: Apache-Monitor" http://localhost:80

# Try with specific path
curl http://localhost:80/index.html

# Try with Host header
curl -H "Host: localhost" http://localhost:80
```

3. Look at Apache logs:
```bash
sudo tail -f /var/log/apache2/access.log
sudo tail -f /var/log/apache2/error.log
```

4. Check Apache configuration:
```bash
sudo apache2ctl -S
sudo apache2ctl configtest
```

---

## Performance Issues

### Problem: High CPU usage

**Symptom:**
```
$ ps aux | grep apache-health-monitor
root  1234  5.5 0.3  123456 45678 ...  apache-health-monitor.sh
```

**Solution:**

1. Increase check interval:
```bash
# Edit the script
sudo nano /usr/local/bin/apache-health-monitor.sh

# Change line:
readonly CHECK_INTERVAL=30    # Change to 60 or higher
```

2. Disable thread dump capture:
```bash
# Comment out the capture_thread_dump line in restart_apache()
# Or modify function to use ps-only mode
```

3. Monitor resource usage:
```bash
watch -n 1 'ps aux | grep apache-health-monitor | head -1'
top -p $(pgrep -f apache-health-monitor.sh)
```

---

### Problem: Memory leak (growing memory usage)

**Symptom:**
```
$ watch -n 10 'ps aux | grep apache-health-monitor'
# RSS column keeps growing
```

**Solution:**

1. Check for log file issues:
```bash
# Log file might be enormous
du -h /var/log/payment-monitor.log

# Rotate/clean it
sudo truncate -s 0 /var/log/payment-monitor.log
```

2. Check for zombie processes:
```bash
ps aux | grep -i defunct
# If found, kill parent process
```

3. Restart service with fresh memory:
```bash
sudo systemctl restart apache-health-monitor.service
ps aux | grep apache-health-monitor | grep -v grep
```

---

## FAQ

### Q: What's the minimum interval for health checks?

**A:** The script uses `sleep 30` between checks. Theoretically you can decrease this to 10 or 5, but:
- Network latency may prevent more frequent checks
- Apache restart takes 2-5 seconds
- Consider your monitoring needs (more frequent = more CPU/network usage)

Example:
```bash
readonly CHECK_INTERVAL=10    # Check every 10 seconds
```

---

### Q: Can I monitor multiple Apache instances?

**A:** Yes, create separate scripts or use systemd instance units:

```bash
# Create template
sudo cp /usr/local/bin/apache-health-monitor.sh /usr/local/bin/apache-health-monitor-8080.sh

# Edit to monitor port 8080:
sudo nano /usr/local/bin/apache-health-monitor-8080.sh
# Change: readonly HEALTH_ENDPOINT="http://localhost:8080"
# Change: readonly LOG_FILE="/var/log/payment-monitor-8080.log"
# Change: readonly APACHE_SERVICE="apache2-8080"

# Run separately
sudo /usr/local/bin/apache-health-monitor-8080.sh
```

---

### Q: How do I disable thread dump capture?

**A:** Comment out or modify the `capture_thread_dump()` call in `restart_apache()`:

```bash
restart_apache() {
    log "WARN" "Health check failed. Initiating apache restart sequence"
    
    if [[ "${DRY_RUN}" == "--dry-run" ]]; then
        log "DRY-RUN" "Would capture thread dump"
        log "DRY-RUN" "Would restart ${APACHE_SERVICE} service"
        return 0
    fi
    
    # Comment out next line to disable thread dump:
    # capture_thread_dump
    
    # ... rest of function
}
```

---

### Q: Can I use a custom health endpoint?

**A:** Yes, edit the script:

```bash
# Option 1: Change in script
sudo nano /usr/local/bin/apache-health-monitor.sh
# Edit line:
readonly HEALTH_ENDPOINT="http://localhost:80/health"
readonly HEALTH_ENDPOINT="https://myapp.local:8443/api/health"
readonly HEALTH_ENDPOINT="http://192.168.1.100:9000/status"
```

---

### Q: How can I exclude certain restarts from logging?

**A:** Modify the logging function or add filtering:

```bash
# Only log errors and warnings:
log() {
    local level="${1}"
    shift
    local message="${*}"
    
    # Skip INFO logs
    [[ "${level}" == "INFO" ]] && return
    
    # ... rest of logging code
}
```

---

### Q: Can I get email alerts when Apache restarts?

**A:** Yes, add email notification to `restart_apache()`:

```bash
restart_apache() {
    # ... existing code ...
    
    if sudo systemctl restart "${APACHE_SERVICE}" 2>/dev/null; then
        log "INFO" "${APACHE_SERVICE} restart successful"
        
        # Add email alert:
        echo "Apache was restarted at $(date)" | \
            mail -s "Alert: Apache Restart on $(hostname)" admin@example.com
    fi
}
```

---

### Q: How do I make the monitor run only during business hours?

**A:** Add time-based logic:

```bash
should_monitor() {
    local hour
    hour=$(date +%H)
    
    # Only monitor Monday-Friday, 9am-5pm
    if [[ $(date +%u) -le 5 ]] && [[ ${hour} -ge 9 ]] && [[ ${hour} -lt 17 ]]; then
        return 0
    fi
    return 1
}

# In monitor_loop:
if should_monitor; then
    # Perform health check
else
    # Skip check
    sleep "${CHECK_INTERVAL}"
fi
```

---

### Q: Can I integrate with PagerDuty or other alerting?

**A:** Yes, add webhook calls:

```bash
send_alert() {
    local severity="${1}"
    local message="${2}"
    
    curl -X POST https://events.pagerduty.com/v2/enqueue \
        -H "Content-Type: application/json" \
        -d "{
            \"routing_key\": \"YOUR_ROUTING_KEY\",
            \"event_action\": \"trigger\",
            \"severity\": \"${severity}\",
            \"payload\": {
                \"summary\": \"${message}\",
                \"source\": \"apache-monitor\",
                \"timestamp\": \"$(date -Iseconds)\"
            }
        }"
}

# In restart_apache():
send_alert "critical" "Apache restarted due to health check failure"
```

---

### Q: How do I backup and restore the monitor?

**A:**

```bash
# Backup
sudo tar czf ~/apache-monitor-$(date +%s).tar.gz \
    /usr/local/bin/apache-health-monitor.sh \
    /etc/systemd/system/apache-health-monitor.service \
    /var/log/payment-monitor.log \
    /var/log/apache-health-monitor-dumps/

# Restore
sudo tar xzf ~/apache-monitor-*.tar.gz -C /
sudo systemctl daemon-reload
sudo systemctl restart apache-health-monitor.service
```

---

## Getting Help

### 1. Check the Logs

```bash
# Real-time logs
sudo tail -f /var/log/payment-monitor.log

# Recent errors
sudo grep ERROR /var/log/payment-monitor.log | tail -20

# Systemd logs
sudo journalctl -u apache-health-monitor.service -n 100
```

### 2. Test Manually

```bash
# Dry-run test
sudo /usr/local/bin/apache-health-monitor.sh --dry-run

# Check endpoint
curl -v http://localhost:80

# Check Apache
sudo systemctl status apache2
sudo apache2ctl configtest
```

### 3. Collect Debug Information

```bash
# Gather diagnostics
mkdir -p ~/apache-monitor-debug
cd ~/apache-monitor-debug

# Copy logs
sudo cp /var/log/payment-monitor.log .
sudo cp -r /var/log/apache-health-monitor-dumps/ .
sudo journalctl -u apache-health-monitor.service > systemd.log

# System info
uname -a > system-info.txt
bash --version >> system-info.txt
systemctl status apache2 >> system-info.txt
ps aux | grep apache-health-monitor >> system-info.txt

# Archive for sharing
tar czf apache-monitor-debug-$(date +%s).tar.gz .
```

### 4. Review Configuration

```bash
# Check installed files
ls -la /usr/local/bin/apache-health-monitor.sh
ls -la /etc/systemd/system/apache-health-monitor.service
ls -la /var/log/payment-monitor.log

# Check permissions
stat /usr/local/bin/apache-health-monitor.sh
stat /var/log/payment-monitor.log

# Check service status
systemctl show apache-health-monitor.service
```

### 5. Contact Support with:

- Error messages from logs
- Output of diagnostic commands above
- Description of what you're trying to do
- Expected vs actual behavior
