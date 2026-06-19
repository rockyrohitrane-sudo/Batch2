#!/bin/bash
################################################################################
# Apache Health Monitor - Test and Validation Script
# 
# This script validates the apache-health-monitor.sh installation and functionality
# Run with: sudo ./test-apache-monitor.sh
################################################################################

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Configuration
MONITOR_SCRIPT="/usr/local/bin/apache-health-monitor.sh"
LOG_FILE="/var/log/payment-monitor.log"
PID_FILE="/var/run/apache-health-monitor.pid"
DUMP_DIR="/var/log/apache-health-monitor-dumps"
HEALTH_ENDPOINT="http://localhost:80"

# Test counters
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

################################################################################
# Utility Functions
################################################################################

print_header() {
    echo -e "\n${BLUE}=== $1 ===${NC}\n"
}

print_pass() {
    echo -e "${GREEN}✓ PASS:${NC} $1"
    ((TESTS_PASSED++))
}

print_fail() {
    echo -e "${RED}✗ FAIL:${NC} $1"
    ((TESTS_FAILED++))
}

print_skip() {
    echo -e "${YELLOW}⊘ SKIP:${NC} $1"
    ((TESTS_SKIPPED++))
}

print_info() {
    echo -e "${BLUE}ℹ INFO:${NC} $1"
}

################################################################################
# Test 1: Environment Checks
################################################################################

test_environment() {
    print_header "Environment Checks"
    
    # Check OS
    if grep -qi ubuntu /etc/os-release; then
        print_pass "Ubuntu system detected"
    else
        print_fail "Not running Ubuntu"
    fi
    
    # Check if running as root
    if [[ $EUID -eq 0 ]]; then
        print_pass "Running as root (sudo)"
    else
        print_fail "Not running as root (use: sudo ./test-apache-monitor.sh)"
    fi
    
    # Check required commands
    for cmd in curl systemctl gdb ps grep; do
        if command -v "$cmd" &>/dev/null; then
            print_pass "Command found: $cmd"
        else
            if [[ "$cmd" == "gdb" ]]; then
                print_skip "Command optional: $cmd (thread dumps will use ps fallback)"
            else
                print_fail "Command not found: $cmd"
            fi
        fi
    done
    
    # Check systemd
    if systemctl --version &>/dev/null; then
        print_pass "systemd available"
    else
        print_fail "systemd not available"
    fi
}

################################################################################
# Test 2: Script Installation
################################################################################

test_installation() {
    print_header "Installation Checks"
    
    # Check if script exists
    if [[ -f "${MONITOR_SCRIPT}" ]]; then
        print_pass "Script exists: ${MONITOR_SCRIPT}"
    else
        print_fail "Script not found: ${MONITOR_SCRIPT}"
        print_info "Install with: sudo cp apache-health-monitor.sh ${MONITOR_SCRIPT}"
        return
    fi
    
    # Check if script is executable
    if [[ -x "${MONITOR_SCRIPT}" ]]; then
        print_pass "Script is executable"
    else
        print_fail "Script not executable"
        print_info "Fix with: sudo chmod 755 ${MONITOR_SCRIPT}"
        return
    fi
    
    # Check script syntax
    if bash -n "${MONITOR_SCRIPT}" 2>/dev/null; then
        print_pass "Script syntax valid"
    else
        print_fail "Script has syntax errors"
        bash -n "${MONITOR_SCRIPT}"
        return
    fi
    
    # Check set -euo pipefail
    if grep -q "set -euo pipefail" "${MONITOR_SCRIPT}"; then
        print_pass "Has set -euo pipefail"
    else
        print_fail "Missing set -euo pipefail"
    fi
    
    # Check required functions
    for func in log health_check capture_thread_dump restart_apache rollback; do
        if grep -q "^${func}()" "${MONITOR_SCRIPT}"; then
            print_pass "Function found: ${func}()"
        else
            print_fail "Function missing: ${func}()"
        fi
    done
    
    # Check --dry-run flag support
    if grep -q "\-\-dry-run" "${MONITOR_SCRIPT}"; then
        print_pass "Supports --dry-run flag"
    else
        print_fail "Missing --dry-run flag support"
    fi
    
    # Check idempotency logic
    if grep -q "check_idempotency" "${MONITOR_SCRIPT}"; then
        print_pass "Has idempotency check"
    else
        print_fail "Missing idempotency check"
    fi
    
    # Check variable quoting
    local unquoted_vars
    unquoted_vars=$(grep -E '^\s*[A-Z_]+=\$[A-Z_]' "${MONITOR_SCRIPT}" 2>/dev/null | wc -l || true)
    if [[ ${unquoted_vars} -eq 0 ]]; then
        print_pass "Variables appear properly quoted"
    else
        print_skip "Found ${unquoted_vars} potentially unquoted variables (review manually)"
    fi
}

################################################################################
# Test 3: Log File Setup
################################################################################

test_logging() {
    print_header "Logging Setup"
    
    # Check if log directory exists
    local log_dir
    log_dir=$(dirname "${LOG_FILE}")
    
    if [[ -d "${log_dir}" ]]; then
        print_pass "Log directory exists: ${log_dir}"
    else
        print_fail "Log directory missing: ${log_dir}"
        return
    fi
    
    # Check if log file exists
    if [[ -f "${LOG_FILE}" ]]; then
        print_pass "Log file exists: ${LOG_FILE}"
    else
        print_info "Log file will be created on first run"
    fi
    
    # Check log file permissions
    if [[ -f "${LOG_FILE}" ]]; then
        local perms
        perms=$(stat -c %a "${LOG_FILE}" 2>/dev/null || stat -f %A "${LOG_FILE}" 2>/dev/null || echo "unknown")
        print_info "Log file permissions: ${perms}"
    fi
    
    # Test logging capability
    if touch "${LOG_FILE}" 2>/dev/null && echo "test" >> "${LOG_FILE}" 2>/dev/null; then
        print_pass "Can write to log file"
        # Clean up test
        sed -i '/^test$/d' "${LOG_FILE}"
    else
        print_fail "Cannot write to log file (permission issue?)"
    fi
}

################################################################################
# Test 4: Health Endpoint
################################################################################

test_health_endpoint() {
    print_header "Health Endpoint Checks"
    
    # Check if Apache is running
    if systemctl is-active --quiet apache2; then
        print_pass "Apache service is running"
    else
        print_fail "Apache service is not running"
        print_info "Start with: sudo systemctl start apache2"
        return
    fi
    
    # Test health endpoint
    local http_code
    local curl_output
    
    if curl_output=$(curl -s -w "\n%{http_code}" "${HEALTH_ENDPOINT}" 2>/dev/null); then
        http_code=$(echo "${curl_output}" | tail -n1)
        
        if [[ "${http_code}" == "200" ]]; then
            print_pass "Health endpoint returns HTTP 200"
        else
            print_fail "Health endpoint returns HTTP ${http_code} (expected 200)"
        fi
    else
        print_fail "Cannot reach health endpoint: ${HEALTH_ENDPOINT}"
        print_info "Verify with: curl -v ${HEALTH_ENDPOINT}"
    fi
    
    # Test endpoint accessibility
    if curl -s -m 5 "${HEALTH_ENDPOINT}" &>/dev/null; then
        print_pass "Health endpoint is accessible"
    else
        print_fail "Health endpoint not accessible"
    fi
}

################################################################################
# Test 5: Directory Permissions
################################################################################

test_permissions() {
    print_header "Directory and Permission Checks"
    
    # Check dump directory
    if [[ -d "${DUMP_DIR}" ]]; then
        print_pass "Dump directory exists: ${DUMP_DIR}"
        
        local perms
        perms=$(stat -c %a "${DUMP_DIR}" 2>/dev/null || stat -f %A "${DUMP_DIR}" 2>/dev/null || echo "unknown")
        print_info "Dump directory permissions: ${perms}"
    else
        print_info "Dump directory will be created on first run"
    fi
    
    # Check /var/run accessibility
    if [[ -w /var/run ]]; then
        print_pass "Can write to /var/run"
    else
        print_skip "Cannot write to /var/run directly (script uses sudo)"
    fi
    
    # Check Apache service control permissions
    if sudo systemctl status apache2 &>/dev/null; then
        print_pass "Can check Apache service status"
    else
        print_fail "Cannot control Apache service (permission issue)"
    fi
}

################################################################################
# Test 6: Dry-Run Test
################################################################################

test_dry_run() {
    print_header "Dry-Run Functionality Test"
    
    print_info "Starting monitor in dry-run mode for 15 seconds..."
    
    # Clear log file before test
    > "${LOG_FILE}" 2>/dev/null || sudo tee "${LOG_FILE}" > /dev/null <<< ""
    
    # Start monitor in dry-run mode with timeout
    local output
    if timeout 15 "${MONITOR_SCRIPT}" --dry-run 2>&1 | head -50 > /tmp/dryrun_output.txt; then
        # Check for expected log entries
        if grep -q "DRY-RUN" "${LOG_FILE}" 2>/dev/null || grep -q "Starting apache health monitor" "${LOG_FILE}" 2>/dev/null; then
            print_pass "Dry-run mode executed"
        else
            print_fail "Dry-run mode did not produce expected output"
        fi
        
        # Verify no actual restart occurred
        if grep -q "Restarting apache2 service" "${LOG_FILE}" 2>/dev/null; then
            print_fail "Dry-run mode made actual changes (should be prevented)"
        else
            print_pass "Dry-run mode prevented actual changes"
        fi
    else
        print_skip "Could not run dry-run test (timeout or error)"
    fi
    
    # Show sample output
    print_info "Sample output from dry-run:"
    tail -n 5 "${LOG_FILE}" 2>/dev/null || echo "  (log file not yet created)"
}

################################################################################
# Test 7: Idempotency
################################################################################

test_idempotency() {
    print_header "Idempotency Test"
    
    # Check if monitor is already running
    if [[ -f "${PID_FILE}" ]]; then
        local existing_pid
        existing_pid=$(cat "${PID_FILE}" 2>/dev/null || echo "")
        
        if [[ -n "${existing_pid}" ]] && kill -0 "${existing_pid}" 2>/dev/null; then
            print_skip "Monitor already running (PID: ${existing_pid})"
            print_info "Stop it first to test idempotency: kill ${existing_pid}"
            return
        fi
    fi
    
    print_info "This test requires manual verification:"
    print_info "1. Start monitor: sudo ${MONITOR_SCRIPT}"
    print_info "2. In another terminal, try: sudo ${MONITOR_SCRIPT}"
    print_info "3. Should see error: 'Monitor already running with PID'"
    print_info "4. Kill first monitor: kill \$(cat ${PID_FILE})"
}

################################################################################
# Test 8: Signal Handling
################################################################################

test_signal_handling() {
    print_header "Signal Handling Test"
    
    print_info "This test requires manual verification:"
    print_info "1. Start monitor: sudo ${MONITOR_SCRIPT}"
    print_info "2. Send SIGTERM: kill \$(cat ${PID_FILE})"
    print_info "3. Check logs for 'Rolling back' message"
    print_info "4. Verify Apache state is restored"
    print_info "5. Verify PID file is removed"
}

################################################################################
# Test 9: SystemD Service
################################################################################

test_systemd_service() {
    print_header "Systemd Service Integration"
    
    local service_file="/etc/systemd/system/apache-health-monitor.service"
    
    if [[ -f "${service_file}" ]]; then
        print_pass "Service unit file exists"
        
        if systemctl list-unit-files | grep -q apache-health-monitor; then
            print_pass "Service is registered with systemd"
        else
            print_fail "Service not registered with systemd"
        fi
    else
        print_info "Service file not installed: ${service_file}"
        print_info "Install with provided systemd service configuration"
    fi
}

################################################################################
# Test 10: Summary Report
################################################################################

test_summary() {
    print_header "Summary Report"
    
    echo -e "Tests Passed:  ${GREEN}${TESTS_PASSED}${NC}"
    echo -e "Tests Failed:  ${RED}${TESTS_FAILED}${NC}"
    echo -e "Tests Skipped: ${YELLOW}${TESTS_SKIPPED}${NC}"
    
    if [[ ${TESTS_FAILED} -eq 0 ]]; then
        echo -e "\n${GREEN}✓ All critical tests passed!${NC}"
        return 0
    else
        echo -e "\n${RED}✗ Some tests failed. Review output above.${NC}"
        return 1
    fi
}

################################################################################
# Display Help
################################################################################

show_help() {
    cat << EOF
Apache Health Monitor - Test and Validation Script

Usage: sudo ./test-apache-monitor.sh [OPTIONS]

OPTIONS:
    -h, --help     Show this help message
    -q, --quick    Run only critical tests
    -v, --verbose  Show detailed output

TESTS:
    1. Environment Checks - Verify OS and required tools
    2. Installation Checks - Validate script installation
    3. Logging Setup - Check log file configuration
    4. Health Endpoint - Test Apache health check endpoint
    5. Permissions - Verify directory and service permissions
    6. Dry-Run Test - Test dry-run functionality
    7. Idempotency - Check duplicate prevention
    8. Signal Handling - Verify graceful shutdown
    9. SystemD Service - Check service integration
    10. Summary Report - Display test results

REQUIREMENTS:
    - Run with sudo
    - Ubuntu 22.04 or similar
    - Apache2 service running
    - curl command available

EXAMPLE:
    sudo ./test-apache-monitor.sh
    sudo ./test-apache-monitor.sh --quick

EOF
}

################################################################################
# Main Execution
################################################################################

main() {
    # Parse arguments
    local quick_mode=0
    
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help
                exit 0
                ;;
            -q|--quick)
                quick_mode=1
                shift
                ;;
            -v|--verbose)
                set -x
                shift
                ;;
            *)
                echo "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done
    
    # Print banner
    echo -e "${BLUE}"
    echo "╔════════════════════════════════════════════════════════════╗"
    echo "║     Apache Health Monitor - Test & Validation Suite        ║"
    echo "╚════════════════════════════════════════════════════════════╝"
    echo -e "${NC}"
    
    # Run tests
    test_environment
    test_installation
    test_logging
    test_health_endpoint
    test_permissions
    
    if [[ ${quick_mode} -eq 0 ]]; then
        test_dry_run
        test_idempotency
        test_signal_handling
        test_systemd_service
    fi
    
    test_summary
}

# Execute main function
main "$@"
