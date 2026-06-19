#!/bin/bash
set -euo pipefail

################################################################################
# Apache Health Monitor Script
# Monitors HTTP health endpoint and restarts apache on failure
# Runs as daemon with dry-run capability and rollback support
# Environment: Ubuntu 22.04, systemd, apache service
################################################################################

# Configuration Variables
readonly LOG_FILE="/var/log/payment-monitor.log"
readonly HEALTH_ENDPOINT="http://localhost:80"
readonly CHECK_INTERVAL=30
readonly MONITOR_PID_FILE="/var/run/apache-health-monitor.pid"
readonly APACHE_SERVICE="apache2"
readonly DRY_RUN="${1:-}"
readonly SCRIPT_NAME="$(basename "${0}")"
readonly THREAD_DUMP_DIR="/var/log/apache-health-monitor-dumps"

# State tracking
ROLLBACK_REQUESTED=0
MONITOR_RUNNING=0
ORIGINAL_SERVICE_STATE=""

################################################################################
# Logging Function
################################################################################
log() {
    local level="${1}"
    shift
    local message="${*}"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    
    # Log to file (with sudo if needed)
    if [[ -w "${LOG_FILE}" ]]; then
        echo "[${timestamp}] [${level}] ${message}" >> "${LOG_FILE}"
    else
        echo "[${timestamp}] [${level}] ${message}" | sudo tee -a "${LOG_FILE}" > /dev/null
    fi
    
    # Also print to stderr for immediate visibility
    echo "[${timestamp}] [${level}] ${message}" >&2
}

################################################################################
# Ensure Log Directory and File Exist
################################################################################
init_logging() {
    if [[ ! -f "${LOG_FILE}" ]]; then
        if sudo touch "${LOG_FILE}" 2>/dev/null; then
            sudo chmod 0644 "${LOG_FILE}"
        else
            echo "ERROR: Cannot create log file ${LOG_FILE}" >&2
            exit 1
        fi
    fi
    
    # Create thread dump directory
    if [[ ! -d "${THREAD_DUMP_DIR}" ]]; then
        sudo mkdir -p "${THREAD_DUMP_DIR}"
        sudo chmod 0755 "${THREAD_DUMP_DIR}"
    fi
}

################################################################################
# Health Check Function
################################################################################
health_check() {
    local http_code
    local response
    
    http_code=$(curl -s -o /dev/null -w "%{http_code}" "${HEALTH_ENDPOINT}" 2>/dev/null || echo "000")
    
    if [[ "${http_code}" == "200" ]]; then
        return 0
    else
        return 1
    fi
}

################################################################################
# Capture Apache Thread Dump
################################################################################
capture_thread_dump() {
    local dump_file
    local timestamp
    timestamp="$(date '+%Y%m%d_%H%M%S')"
    dump_file="${THREAD_DUMP_DIR}/apache_dump_${timestamp}.txt"
    
    log "INFO" "Capturing apache thread dump to ${dump_file}"
    
    if command -v gdb &>/dev/null; then
        # Try using gdb if available
        local apache_pid
        apache_pid=$(pgrep -f "apache2|httpd" | head -n1 || echo "")
        
        if [[ -n "${apache_pid}" ]]; then
            {
                echo "=== Apache Thread Dump ==="
                echo "Timestamp: $(date)"
                echo "PID: ${apache_pid}"
                echo "=== Process Info ==="
                ps aux | grep "${apache_pid}" || true
                echo ""
                echo "=== Stack Trace ==="
                gdb -p "${apache_pid}" -ex "bt full" -ex "quit" 2>/dev/null || true
            } | sudo tee "${dump_file}" > /dev/null 2>&1 || {
                log "WARN" "Could not capture full thread dump with gdb"
            }
        fi
    else
        # Fallback: capture process information
        {
            echo "=== Apache Thread Dump (ps info fallback) ==="
            echo "Timestamp: $(date)"
            echo "=== All Apache Processes ==="
            ps auxf | grep -E "apache|httpd" || true
        } | sudo tee "${dump_file}" > /dev/null 2>&1
    fi
    
    log "INFO" "Thread dump completed: ${dump_file}"
}

################################################################################
# Restart Apache Service
################################################################################
restart_apache() {
    log "WARN" "Health check failed. Initiating apache restart sequence"
    
    if [[ "${DRY_RUN}" == "--dry-run" ]]; then
        log "DRY-RUN" "Would capture thread dump"
        log "DRY-RUN" "Would restart ${APACHE_SERVICE} service"
        return 0
    fi
    
    # Capture thread dump before restart
    capture_thread_dump
    
    # Restart the service
    log "WARN" "Restarting ${APACHE_SERVICE} service"
    if sudo systemctl restart "${APACHE_SERVICE}" 2>/dev/null; then
        log "INFO" "${APACHE_SERVICE} restart successful"
        
        # Wait a moment and verify service is up
        sleep 2
        if systemctl is-active --quiet "${APACHE_SERVICE}"; then
            log "INFO" "${APACHE_SERVICE} is running"
            return 0
        else
            log "ERROR" "${APACHE_SERVICE} failed to start after restart"
            return 1
        fi
    else
        log "ERROR" "Failed to restart ${APACHE_SERVICE}"
        return 1
    fi
}

################################################################################
# Check if Monitor Already Running (Idempotency)
################################################################################
check_idempotency() {
    if [[ -f "${MONITOR_PID_FILE}" ]]; then
        local existing_pid
        existing_pid="$(cat "${MONITOR_PID_FILE}" 2>/dev/null || echo "")"
        
        if [[ -n "${existing_pid}" ]] && kill -0 "${existing_pid}" 2>/dev/null; then
            log "ERROR" "Monitor already running with PID ${existing_pid}"
            log "ERROR" "Use 'kill ${existing_pid}' to stop it, or remove ${MONITOR_PID_FILE}"
            exit 1
        else
            # Stale PID file, remove it
            sudo rm -f "${MONITOR_PID_FILE}" 2>/dev/null || true
        fi
    fi
}

################################################################################
# Save Original Service State
################################################################################
save_original_state() {
    if systemctl is-active --quiet "${APACHE_SERVICE}"; then
        ORIGINAL_SERVICE_STATE="active"
    else
        ORIGINAL_SERVICE_STATE="inactive"
    fi
    log "INFO" "Original ${APACHE_SERVICE} state: ${ORIGINAL_SERVICE_STATE}"
}

################################################################################
# Rollback Function - Restore Original Service State
################################################################################
rollback() {
    log "WARN" "Rolling back to original service state"
    ROLLBACK_REQUESTED=1
    MONITOR_RUNNING=0
    
    if [[ -z "${ORIGINAL_SERVICE_STATE}" ]]; then
        log "WARN" "Original service state not recorded, attempting to start service"
        ORIGINAL_SERVICE_STATE="active"
    fi
    
    if [[ "${ORIGINAL_SERVICE_STATE}" == "active" ]]; then
        if [[ "${DRY_RUN}" != "--dry-run" ]]; then
            log "INFO" "Restoring ${APACHE_SERVICE} to active state"
            sudo systemctl start "${APACHE_SERVICE}" 2>/dev/null || log "WARN" "Failed to start service"
        else
            log "DRY-RUN" "Would restore ${APACHE_SERVICE} to active state"
        fi
    else
        if [[ "${DRY_RUN}" != "--dry-run" ]]; then
            log "INFO" "Restoring ${APACHE_SERVICE} to inactive state"
            sudo systemctl stop "${APACHE_SERVICE}" 2>/dev/null || log "WARN" "Failed to stop service"
        else
            log "DRY-RUN" "Would restore ${APACHE_SERVICE} to inactive state"
        fi
    fi
    
    # Clean up PID file
    if [[ "${DRY_RUN}" != "--dry-run" ]]; then
        sudo rm -f "${MONITOR_PID_FILE}" 2>/dev/null || true
    fi
    
    log "INFO" "Rollback complete, monitoring stopped"
    exit 0
}

################################################################################
# Signal Handlers
################################################################################
setup_signal_handlers() {
    trap rollback SIGTERM SIGINT EXIT
}

################################################################################
# Write PID File
################################################################################
write_pid_file() {
    if [[ "${DRY_RUN}" != "--dry-run" ]]; then
        echo "$$" | sudo tee "${MONITOR_PID_FILE}" > /dev/null
        log "INFO" "Monitor PID file written: ${MONITOR_PID_FILE}"
    fi
}

################################################################################
# Main Monitoring Loop
################################################################################
monitor_loop() {
    local failure_count=0
    local consecutive_failures=0
    
    log "INFO" "Starting apache health monitor daemon"
    log "INFO" "Health endpoint: ${HEALTH_ENDPOINT}"
    log "INFO" "Check interval: ${CHECK_INTERVAL} seconds"
    
    if [[ "${DRY_RUN}" == "--dry-run" ]]; then
        log "INFO" "DRY-RUN mode enabled - no actual restarts will occur"
    fi
    
    MONITOR_RUNNING=1
    
    while [[ "${MONITOR_RUNNING}" -eq 1 ]]; do
        if health_check; then
            if [[ "${consecutive_failures}" -gt 0 ]]; then
                log "INFO" "Health check recovered after ${consecutive_failures} failure(s)"
            fi
            consecutive_failures=0
        else
            consecutive_failures=$((consecutive_failures + 1))
            failure_count=$((failure_count + 1))
            log "WARN" "Health check failed (attempt ${consecutive_failures})"
            
            # Restart only after consistent failures (avoid flapping)
            if [[ "${consecutive_failures}" -ge 2 ]]; then
                restart_apache
                consecutive_failures=0
            fi
        fi
        
        # Sleep before next check
        sleep "${CHECK_INTERVAL}"
    done
}

################################################################################
# Display Usage
################################################################################
show_usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Apache Health Monitor - Daemon script that monitors HTTP health endpoint
and automatically restarts apache service on failure.

OPTIONS:
    --dry-run       Print actions without making actual changes
    -h, --help      Show this help message

FEATURES:
    - Monitors ${HEALTH_ENDPOINT} every ${CHECK_INTERVAL} seconds
    - Captures thread dump before apache restart
    - Logs to ${LOG_FILE}
    - Prevents duplicate monitors (idempotency check)
    - Graceful shutdown with rollback capability

REQUIREMENTS:
    - Run with sudo for actual restarts and logging
    - curl installed for health checks
    - systemd for service management

EXAMPLES:
    # Start monitoring (requires sudo)
    sudo ${SCRIPT_NAME}
    
    # Dry-run test (no actual changes)
    sudo ${SCRIPT_NAME} --dry-run
    
    # Stop monitoring
    kill \$(cat ${MONITOR_PID_FILE})

EOF
}

################################################################################
# Main Entry Point
################################################################################
main() {
    # Parse arguments
    if [[ "${DRY_RUN}" == "-h" ]] || [[ "${DRY_RUN}" == "--help" ]]; then
        show_usage
        exit 0
    elif [[ -n "${DRY_RUN}" ]] && [[ "${DRY_RUN}" != "--dry-run" ]]; then
        echo "ERROR: Unknown option '${DRY_RUN}'" >&2
        show_usage
        exit 1
    fi
    
    # Initialize logging
    init_logging
    
    log "INFO" "=========================================="
    log "INFO" "Apache Health Monitor Starting"
    log "INFO" "=========================================="
    
    # Check idempotency
    check_idempotency
    
    # Save original state
    save_original_state
    
    # Setup signal handlers for graceful shutdown
    setup_signal_handlers
    
    # Write PID file
    write_pid_file
    
    # Start monitoring loop
    monitor_loop
}

# Execute main function
main
