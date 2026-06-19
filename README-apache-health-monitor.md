# Apache Health Monitor Script

A production-ready bash script that monitors an Apache HTTP health endpoint and automatically restarts the service on failure. Includes dry-run capability, thread dump capture, comprehensive logging, and graceful rollback support.

## Features

✅ **Health Monitoring**: Checks HTTP endpoint every 30 seconds  
✅ **Automatic Restart**: Restarts Apache service on non-200 responses  
✅ **Thread Dump Capture**: Captures stack traces before restart (gdb or ps fallback)  
✅ **Comprehensive Logging**: Timestamped logs to `/var/log/payment-monitor.log`  
✅ **Dry-Run Mode**: Test without making actual changes  
✅ **Idempotency**: Prevents duplicate monitors from running  
✅ **Rollback Support**: Graceful shutdown with state restoration  
✅ **Signal Handling**: Clean shutdown on SIGTERM/SIGINT  
✅ **Strict Bash**: `set -euo pipefail` for error handling  
✅ **Quoted Variables**: All variables properly quoted for safety  

## Requirements

- Ubuntu 22.04 with systemd
- Apache2 service installed
- `curl` command-line tool
- `gdb` (optional, for enhanced thread dumps)
- Root or sudo access for service control and log writes
- User account: `labadmin`

## Installation

### 1. Copy Script to System Location

```bash
sudo cp apache-health-monitor.sh /usr/local/bin/
sudo chmod 755 /usr/local/bin/apache-health-monitor.sh
```

### 2. Set Up Log File Permissions

```bash
sudo touch /var/log/payment-monitor.log
sudo chmod 0644 /var/log/payment-monitor.log
sudo chown root:root /var/log/payment-monitor.log
```

### 3. Create Systemd Service Unit (Optional)

For production deployments, create a systemd service file:

```bash
sudo tee /etc/systemd/system/apache-health-monitor.service > /dev/null << 'EOF'
[Unit]
Description=Apache Health Monitor
After=network-online.target apache2.service
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/apache-health-monitor.sh
Restart=on-failure
RestartSec=10
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable apache-health-monitor.service
```

## Usage

### Start Monitoring (Direct Execution)

```bash
# Start monitor (runs in foreground, use & to background)
sudo /usr/local/bin/apache-health-monitor.sh

# Start in background with nohup
sudo nohup /usr/local/bin/apache-health-monitor.sh &

# Start as systemd service
sudo systemctl start apache-health-monitor.service
```

### Dry-Run Test (Safe Preview)

```bash
# Test without making actual changes
sudo /usr/local/bin/apache-health-monitor.sh --dry-run

# Monitor dry-run output
sudo tail -f /var/log/payment-monitor.log
```

### Stop Monitoring

```bash
# Using systemd service
sudo systemctl stop apache-health-monitor.service

# Direct process kill
sudo kill $(cat /var/run/apache-health-monitor.pid)

# Kill by process name
sudo pkill -f apache-health-monitor.sh
```

### View Logs

```bash
# Real-time log monitoring
sudo tail -f /var/log/payment-monitor.log

# View logs for last 100 lines
sudo tail -n 100 /var/log/payment-monitor.log

# Search for errors
sudo grep ERROR /var/log/payment-monitor.log

# View thread dumps
ls -la /var/log/apache-health-monitor-dumps/
sudo cat /var/log/apache-health-monitor-dumps/apache_dump_*.txt
```

### Check Service Status

```bash
# Check if monitor is running
sudo systemctl status apache-health-monitor.service

# Check if PID file exists
cat /var/run/apache-health-monitor.pid

# Verify Apache service status
sudo systemctl status apache2
```

## Configuration

Edit the script to customize these variables:

```bash
HEALTH_ENDPOINT="http://localhost:80"     # Health check URL
CHECK_INTERVAL=30                          # Seconds between checks
LOG_FILE="/var/log/payment-monitor.log"   # Log file path
APACHE_SERVICE="apache2"                   # Service name
MONITOR_PID_FILE="/var/run/apache-health-monitor.pid"
THREAD_DUMP_DIR="/var/log/apache-health-monitor-dumps"
```

## Script Behavior

### Normal Operation

1. **Initialization**
   - Checks if monitor already running (idempotency)
   - Creates/verifies log file and dump directory
   - Saves original Apache service state
   - Sets up signal handlers for graceful shutdown

2. **Health Check Loop**
   - Makes HTTP request to health endpoint
   - Checks for HTTP 200 response
   - Tracks consecutive failures (avoids flapping)
   - Waits 30 seconds before next check

3. **On Failure** (2+ consecutive failures)
   - Logs warning message
   - Captures thread dump (if possible)
   - Restarts Apache service
   - Resets failure counter

4. **On Shutdown**
   - Restores original service state
   - Removes PID file
   - Logs completion
   - Flushes all logs

### Dry-Run Mode

When `--dry-run` flag is used:
- No actual service restarts occur
- No PID file is created
- All actions are logged as "DRY-RUN"
- Perfect for testing configuration

### Idempotency Check

The script prevents duplicate monitors:

```bash
# This will run
sudo /usr/local/bin/apache-health-monitor.sh

# This will fail with error (if first still running)
sudo /usr/local/bin/apache-health-monitor.sh
# ERROR: Monitor already running with PID XXXX
```

## Logging

### Log Format

```
[2026-06-11 14:30:45] [INFO] Starting apache health monitor daemon
[2026-06-11 14:30:45] [INFO] Health endpoint: http://localhost:80
[2026-06-11 14:30:45] [INFO] Check interval: 30 seconds
[2026-06-11 14:31:15] [WARN] Health check failed (attempt 1)
[2026-06-11 14:31:45] [WARN] Health check failed (attempt 2)
[2026-06-11 14:31:45] [WARN] Health check failed. Initiating apache restart sequence
[2026-06-11 14:31:45] [INFO] Capturing apache thread dump
```

### Log Levels

- **INFO**: Normal operations (startup, recovery, status)
- **WARN**: Issues requiring attention (health check failures, restarts)
- **ERROR**: Critical problems (restart failures, permission issues)
- **DRY-RUN**: Test mode actions

## Troubleshooting

### Script won't start with permission denied

```bash
# Fix permissions
sudo chmod 755 /usr/local/bin/apache-health-monitor.sh
```

### "Monitor already running" error

```bash
# Check running process
ps aux | grep apache-health-monitor

# Force stop (if stuck)
sudo kill -9 $(cat /var/run/apache-health-monitor.pid)
sudo rm -f /var/run/apache-health-monitor.pid

# Restart
sudo /usr/local/bin/apache-health-monitor.sh
```

### Can't create log file

```bash
# Verify log directory exists and is writable
sudo ls -la /var/log/ | grep payment

# Create if missing
sudo touch /var/log/payment-monitor.log
sudo chmod 644 /var/log/payment-monitor.log
```

### Health check always fails

```bash
# Test endpoint manually
curl -i http://localhost:80

# Check Apache status
sudo systemctl status apache2

# Verify endpoint responds with 200
curl -w "\nHTTP Status: %{http_code}\n" http://localhost:80
```

### Thread dump capture fails

```bash
# Install gdb for better dumps
sudo apt-get install gdb

# Check available processes
ps auxf | grep apache

# Verify gdb is installed
which gdb
```

## Advanced Usage

### Monitor Multiple Services

Create separate scripts for different endpoints:

```bash
# Edit copy for different port/service
sudo cp /usr/local/bin/apache-health-monitor.sh /usr/local/bin/nginx-health-monitor.sh
# Edit HEALTH_ENDPOINT, APACHE_SERVICE, LOG_FILE variables
sudo nano /usr/local/bin/nginx-health-monitor.sh
```

### Custom Health Endpoint

Modify for your specific health check:

```bash
# Edit health_check function for custom logic
health_check() {
    local response
    response=$(curl -s "${HEALTH_ENDPOINT}" 2>/dev/null)
    
    # Check for specific response
    if echo "${response}" | grep -q "healthy"; then
        return 0
    else
        return 1
    fi
}
```

### Integrate with Monitoring Systems

```bash
# Send alerts on restart
log "WARN" "Apache restart: $(systemctl status apache2 --no-pager)"

# Send to syslog
logger -t apache-health-monitor "Service restarted due to health check failure"

# Send webhook/alert
curl -X POST https://your-alert-system.com/api/alert \
  -d "service=apache&status=restart"
```

## Security Considerations

1. **Log File Permissions**: Readable by monitoring tools but not world-writable
2. **PID File**: Stored in `/var/run` with restricted access
3. **Thread Dumps**: Stored in protected directory
4. **Sudo Access**: Required for service control - use sudoers file for `labadmin`

### Sudo Configuration (Optional)

Add to `/etc/sudoers` (use `visudo`):

```
labadmin ALL=(ALL) NOPASSWD: /bin/systemctl restart apache2
labadmin ALL=(ALL) NOPASSWD: /bin/systemctl start apache2
labadmin ALL=(ALL) NOPASSWD: /bin/systemctl stop apache2
labadmin ALL=(ALL) NOPASSWD: /bin/systemctl status apache2
labadmin ALL=(ALL) NOPASSWD: /usr/bin/tee /var/log/payment-monitor.log
```

## Performance Impact

- **CPU**: Minimal (curl every 30 seconds)
- **Memory**: ~5-10 MB for bash process
- **Disk I/O**: Negligible (log writes every 30 seconds)
- **Network**: One HTTP request per 30 seconds

## Exit Codes

| Code | Meaning |
|------|---------|
| 0    | Clean shutdown/rollback |
| 1    | Fatal error (permissions, dependencies, duplicate monitor) |
| 143  | Killed by SIGTERM |
| 130  | Killed by SIGINT (Ctrl+C) |

## License

Production-ready for use in Apache monitoring systems.

## Support

For issues or feature requests, check:
- Log file: `/var/log/payment-monitor.log`
- Thread dumps: `/var/log/apache-health-monitor-dumps/`
- Service status: `sudo systemctl status apache-health-monitor.service`
