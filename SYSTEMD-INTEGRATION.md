# Apache Health Monitor - Systemd Integration Guide

Complete guide for deploying the Apache Health Monitor as a systemd service.

## Quick Start: Production Deployment

### Step 1: Install Script and Service Files

```bash
# Copy monitoring script to system location
sudo cp apache-health-monitor.sh /usr/local/bin/
sudo chmod 755 /usr/local/bin/apache-health-monitor.sh

# Copy systemd service file
sudo cp apache-health-monitor.service /etc/systemd/system/
sudo chmod 644 /etc/systemd/system/apache-health-monitor.service

# Create log file with proper permissions
sudo touch /var/log/payment-monitor.log
sudo chmod 644 /var/log/payment-monitor.log
sudo chown root:root /var/log/payment-monitor.log
```

### Step 2: Enable and Start Service

```bash
# Reload systemd daemon to recognize new service
sudo systemctl daemon-reload

# Verify service file syntax
sudo systemd-analyze verify apache-health-monitor.service

# Enable service to start on boot
sudo systemctl enable apache-health-monitor.service

# Start the service
sudo systemctl start apache-health-monitor.service

# Verify service is running
sudo systemctl status apache-health-monitor.service
```

### Step 3: Verify Functionality

```bash
# Watch service in real-time
sudo journalctl -u apache-health-monitor.service -f

# View latest service logs
sudo journalctl -u apache-health-monitor.service -n 50

# Check log file directly
sudo tail -f /var/log/payment-monitor.log

# Confirm process is running
ps aux | grep apache-health-monitor | grep -v grep
```

---

## Service Configuration Details

### Service File Breakdown

The provided `apache-health-monitor.service` file includes:

```ini
[Unit]
# Service metadata
Description=Apache Health Monitor          # Friendly name
After=network-online.target apache2.service  # Start after Apache
Wants=network-online.target               # Wait for network
```

```ini
[Service]
Type=simple                               # Simple daemon type
User=root                                 # Run as root for restarts
ExecStart=/usr/local/bin/apache-health-monitor.sh  # Main script
ExecStop=/bin/kill -TERM $MAINPID         # Graceful shutdown
ExecReload=/bin/kill -HUP $MAINPID        # Reload signal
```

```ini
Restart=on-failure                        # Auto-restart on error
RestartSec=10                             # Wait 10s before restart
StartLimitInterval=300                    # Restart limit: 300s window
StartLimitBurst=5                         # Max 5 restarts in interval
```

```ini
StandardOutput=journal                    # Log to journald
StandardError=journal                     # Error logging to journald
SyslogIdentifier=apache-health-monitor    # Log tag identifier
```

### Customizing the Service File

Edit `/etc/systemd/system/apache-health-monitor.service`:

```bash
sudo nano /etc/systemd/system/apache-health-monitor.service
```

Common modifications:

```ini
# Change restart behavior (off, always, on-failure)
Restart=on-failure

# Change restart wait time (default 10 seconds)
RestartSec=30

# Add environment variables
Environment="HEALTH_ENDPOINT=http://localhost:8080"
Environment="LOG_FILE=/var/log/apache-monitor.log"

# Change user (if not running as root)
User=labadmin
Group=labadmin

# Add dependency on other services
After=network-online.target apache2.service mysql.service

# Add pre/post start hooks
ExecStartPre=/usr/bin/logger Starting apache health monitor
ExecStartPost=/usr/bin/logger Apache health monitor started
```

After editing, reload systemd:

```bash
sudo systemctl daemon-reload
sudo systemctl restart apache-health-monitor.service
```

---

## Common Systemd Operations

### Service Status and Control

```bash
# Check if service is enabled
sudo systemctl is-enabled apache-health-monitor.service

# Check if service is active
sudo systemctl is-active apache-health-monitor.service

# Get detailed service status
sudo systemctl status apache-health-monitor.service

# Get service properties
sudo systemctl show apache-health-monitor.service

# Restart service
sudo systemctl restart apache-health-monitor.service

# Reload configuration (if service supports it)
sudo systemctl reload apache-health-monitor.service

# Disable service (prevent auto-start on boot)
sudo systemctl disable apache-health-monitor.service

# Enable service again
sudo systemctl enable apache-health-monitor.service
```

### Logging and Debugging

```bash
# View service logs in real-time (last 10 lines + follow)
sudo journalctl -u apache-health-monitor.service -f

# View last 100 log lines
sudo journalctl -u apache-health-monitor.service -n 100

# View logs since last boot
sudo journalctl -u apache-health-monitor.service -b

# View logs for specific time range
sudo journalctl -u apache-health-monitor.service --since "2026-06-11 14:00:00" --until "2026-06-11 15:00:00"

# View only errors
sudo journalctl -u apache-health-monitor.service -p err

# View with full timestamps
sudo journalctl -u apache-health-monitor.service -o short-iso

# Export logs to file
sudo journalctl -u apache-health-monitor.service > /tmp/monitor_logs.txt
```

### Monitoring and Metrics

```bash
# Get service resource usage
systemctl status apache-health-monitor.service

# Monitor CPU/Memory over time
watch -n 1 'ps aux | grep apache-health-monitor | grep -v grep'

# Get service uptime
sudo systemctl show apache-health-monitor.service -p ActiveEnterTimestamp -p ActiveEnterTimestampMonotonic

# List all service dependencies
sudo systemctl list-dependencies apache-health-monitor.service

# Check service ordering
sudo systemd-analyze critical-chain apache-health-monitor.service
```

---

## Multi-Instance Service

To run multiple monitors for different endpoints:

### Create Template Service

```bash
sudo cp /etc/systemd/system/apache-health-monitor.service /etc/systemd/system/apache-health-monitor@.service
```

Edit `/etc/systemd/system/apache-health-monitor@.service`:

```ini
[Unit]
Description=Apache Health Monitor (%i)
After=network-online.target apache2.service
Wants=network-online.target

[Service]
Type=simple
User=root
# Pass instance name as parameter
ExecStart=/usr/local/bin/apache-health-monitor.sh --endpoint http://localhost:%i
Environment="LOG_FILE=/var/log/apache-monitor-%i.log"

Restart=on-failure
RestartSec=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=apache-monitor-%i

[Install]
WantedBy=multi-user.target
```

Start multiple instances:

```bash
# Monitor port 80
sudo systemctl start apache-health-monitor@80.service

# Monitor port 8080
sudo systemctl start apache-health-monitor@8080.service

# Monitor port 443
sudo systemctl start apache-health-monitor@443.service

# Enable all instances on boot
sudo systemctl enable apache-health-monitor@*.service

# Check all instances
sudo systemctl status apache-health-monitor@*.service
```

---

## Integration with Monitoring Systems

### Prometheus Integration

Create `/etc/systemd/system/apache-monitor-metrics.service`:

```ini
[Unit]
Description=Apache Monitor Metrics Exporter
After=apache-health-monitor.service

[Service]
Type=simple
ExecStart=/usr/local/bin/export-monitor-metrics.sh
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
```

Example metrics exporter script:

```bash
#!/bin/bash
# /usr/local/bin/export-monitor-metrics.sh

while true; do
    # Count restarts in logs
    RESTARTS=$(grep -c "restart successful" /var/log/payment-monitor.log 2>/dev/null || echo 0)
    
    # Count health check failures
    FAILURES=$(grep -c "Health check failed" /var/log/payment-monitor.log 2>/dev/null || echo 0)
    
    echo "# HELP apache_monitor_restarts Total service restarts"
    echo "# TYPE apache_monitor_restarts counter"
    echo "apache_monitor_restarts ${RESTARTS}"
    echo ""
    echo "# HELP apache_monitor_failures Total health check failures"
    echo "# TYPE apache_monitor_failures counter"
    echo "apache_monitor_failures ${FAILURES}"
    
    sleep 60
done
```

### Nagios/Icinga Integration

Create monitor plugin:

```bash
#!/bin/bash
# /usr/lib/nagios/plugins/check_apache_monitor.sh

SERVICE="apache-health-monitor.service"

if ! systemctl is-enabled "${SERVICE}" >/dev/null 2>&1; then
    echo "CRITICAL - Service not enabled"
    exit 2
fi

if ! systemctl is-active --quiet "${SERVICE}"; then
    echo "CRITICAL - Service not running"
    exit 2
fi

PID=$(systemctl show -p MainPID --value "${SERVICE}")
if ! kill -0 "${PID}" 2>/dev/null; then
    echo "CRITICAL - Service process not found"
    exit 2
fi

# Check if service has restarted recently
RESTARTS=$(systemctl show "${SERVICE}" -p NRestarts --value)
if [[ ${RESTARTS} -gt 10 ]]; then
    echo "WARNING - Service restarted ${RESTARTS} times"
    exit 1
fi

echo "OK - Service running (restarts: ${RESTARTS})"
exit 0
```

Register in Nagios:

```
define service {
    use                     local-service
    host_name               myhost
    service_description     Apache Health Monitor
    check_command           check_local_service!apache-health-monitor.service
}
```

---

## Troubleshooting

### Service Won't Start

```bash
# Check service file syntax
sudo systemd-analyze verify apache-health-monitor.service

# View error details
sudo systemctl status apache-health-monitor.service -l

# Run script manually to see errors
sudo /usr/local/bin/apache-health-monitor.sh --dry-run

# Check permissions
ls -la /usr/local/bin/apache-health-monitor.sh
ls -la /var/log/payment-monitor.log
```

### Service Starts but Stops

```bash
# Check for crashes
sudo journalctl -u apache-health-monitor.service -x

# Increase restart limits
# Edit service file and change:
# StartLimitBurst=10
# StartLimitInterval=600

# Check dependency issues
systemctl list-dependencies apache-health-monitor.service --all
```

### High CPU/Memory Usage

```bash
# Monitor resource usage
watch -n 1 'ps aux | grep apache-health-monitor'

# Check log file size
du -h /var/log/payment-monitor.log

# Rotate logs (add to logrotate)
# /etc/logrotate.d/apache-health-monitor
```

### Logs Not Appearing

```bash
# Check journald is running
systemctl status systemd-journald

# Check log retention
journalctl --disk-usage

# View all logs for service
journalctl -u apache-health-monitor.service

# Check StandardOutput setting
systemctl show apache-health-monitor.service -p StandardOutput -p StandardError
```

---

## Performance Tuning

### Optimize for Low-Resource Systems

```ini
# Increase check interval
Environment="CHECK_INTERVAL=60"

# Disable thread dump capture
# Edit script to skip capture

# Use ps-only mode (no gdb)
Environment="DISABLE_GDB=1"
```

### Optimize for High-Availability

```ini
# More aggressive restart
RestartSec=5
StartLimitBurst=10

# Faster failure detection
Environment="CHECK_INTERVAL=15"

# Immediate restarts
Restart=always
```

---

## Security Hardening

### Run as Unprivileged User (with sudoers)

```bash
# Create service user
sudo useradd -r -s /bin/false apache-monitor

# Edit sudoers (use visudo)
apache-monitor ALL=(ALL) NOPASSWD: /bin/systemctl restart apache2
apache-monitor ALL=(ALL) NOPASSWD: /bin/systemctl status apache2
apache-monitor ALL=(ALL) NOPASSWD: /usr/bin/tee /var/log/payment-monitor.log
```

Edit service file:

```ini
[Service]
User=apache-monitor
ProtectSystem=strict
ProtectHome=yes
NoNewPrivileges=yes
RestrictRealtime=yes
RestrictNamespaces=yes
```

### Enable SELinux (if applicable)

```bash
# Create SELinux policy for service
sudo semanage fcontext -a -t admin_home_t "/usr/local/bin/apache-health-monitor.sh"
sudo restorecon -v /usr/local/bin/apache-health-monitor.sh
```

### Enable AppArmor (Ubuntu)

Create `/etc/apparmor.d/usr.local.bin.apache-health-monitor.sh`:

```
#include <tunables/global>

/usr/local/bin/apache-health-monitor.sh {
  #include <abstractions/base>
  
  /var/log/payment-monitor.log w,
  /var/log/apache-health-monitor-dumps/* w,
  /var/run/apache-health-monitor.pid rw,
  /proc/*/status r,
  /proc/*/cmdline r,
  /usr/bin/curl rix,
  /usr/bin/gdb rix,
  /bin/systemctl rix,
}
```

Enable AppArmor profile:

```bash
sudo systemctl restart apparmor
sudo aa-enforce /etc/apparmor.d/usr.local.bin.apache-health-monitor.sh
```

---

## Backup and Restore

### Backup Configuration

```bash
# Backup service files
sudo tar czf ~/apache-monitor-backup.tar.gz \
    /etc/systemd/system/apache-health-monitor.service \
    /usr/local/bin/apache-health-monitor.sh \
    /var/log/payment-monitor.log

# Backup service state
sudo systemctl show apache-health-monitor.service > ~/service-state.txt
```

### Restore Configuration

```bash
# Restore files
sudo tar xzf ~/apache-monitor-backup.tar.gz -C /

# Reload systemd
sudo systemctl daemon-reload

# Restart service
sudo systemctl restart apache-health-monitor.service
```

---

## References

- [systemd.service Documentation](https://man7.org/linux/man-pages/man5/systemd.service.5.html)
- [systemd.unit Documentation](https://man7.org/linux/man-pages/man5/systemd.unit.5.html)
- [journalctl Manual](https://man7.org/linux/man-pages/man1/journalctl.1.html)
- [systemctl Manual](https://man7.org/linux/man-pages/man1/systemctl.1.html)
