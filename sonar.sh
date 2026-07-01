#!/usr/bin/env bash

set -euo pipefail

# ===================================================
# Configuration
# ===================================================
SONAR_CONTAINER_NAME="local-sonarqube"
SONAR_NETWORK_NAME="sonar-network"
SONAR_PORT=9000
SONAR_PASSWORD="LocalAdmin123!"
SONAR_IMAGE="sonarqube:community"
SCANNER_IMAGE="sonarsource/sonar-scanner-cli"
SONAR_TOKEN=""

# Get target directory from first argument, or use current directory
TARGET_DIR="${1:-$PWD}"
# Make sure it's an absolute path
TARGET_DIR=$(cd "$TARGET_DIR" && pwd -P)
PROJECT_KEY=$(basename "$TARGET_DIR")
CURRENT_DIR="$TARGET_DIR"

# ===================================================
# Helper Functions
# ===================================================
print_step() {
    echo ""
    echo "--> $1"
}

print_error() {
    echo "❌ Error: $1" >&2
}

print_warning() {
    echo "⚠️  Warning: $1"
}

cleanup_resources() {
    print_step "Cleaning up resources..."

    # Remove SonarQube container if exists
    if ${ENGINE} ps -aq -f name="${SONAR_CONTAINER_NAME}" 2>/dev/null | grep -q .; then
        echo "    Stopping and removing container: ${SONAR_CONTAINER_NAME}"
        ${ENGINE} rm -f "${SONAR_CONTAINER_NAME}" 2>/dev/null || true
    fi

    # Remove network if exists
    if ${ENGINE} network ls -q -f name="${SONAR_NETWORK_NAME}" 2>/dev/null | grep -q .; then
        echo "    Removing network: ${SONAR_NETWORK_NAME}"
        ${ENGINE} network rm "${SONAR_NETWORK_NAME}" 2>/dev/null || true
    fi

    echo "    Cleanup complete."
}

error_handler() {
    local exit_code=$?
    local line_no=$1
    print_error "Script failed at line ${line_no} with exit code ${exit_code}."
    cleanup_resources
    exit "${exit_code}"
}

# Trap ERR to catch failures (Bash 4+ passes line number via caller)
trap 'error_handler ${LINENO}' ERR

# Run a command with retry logic. Usage:
#   retry <description> <max_retries> <sleep_secs> <command...>
retry() {
    local description="$1"
    local max_retries="$2"
    local sleep_secs="$3"
    shift 3

    local attempt=0
    while [ "${attempt}" -lt "${max_retries}" ]; do
        attempt=$((attempt + 1))
        if "$@"; then
            return 0
        fi
        if [ "${attempt}" -lt "${max_retries}" ]; then
            echo "    ${description} failed (attempt ${attempt}/${max_retries}), retrying in ${sleep_secs}s..."
            sleep "${sleep_secs}"
        fi
    done

    print_error "${description} failed after ${max_retries} attempts."
    return 1
}

# ===================================================
# 1. Prerequisite Checks
# ===================================================
echo "========================================="
echo " Starting SonarQube Local Scanner Script"
echo "========================================="

# Check for curl (needed for API calls)
if ! command -v curl &>/dev/null; then
    print_error "'curl' is required but not found. Please install curl first."
    echo "   - Linux: apt install curl  or  yum install curl"
    echo "   - macOS: already pre-installed"
    exit 1
fi

# Check for python3 (needed for JSON parsing)
if ! command -v python3 &>/dev/null; then
    print_error "'python3' is required but not found. Please install Python 3 first."
    echo "   - Linux: apt install python3  or  yum install python3"
    echo "   - macOS: brew install python3"
    exit 1
fi

# Check for docker/podman
if ! command -v docker &>/dev/null && ! command -v podman &>/dev/null; then
    print_error "'docker' or 'podman' command not found. Please install Docker or Podman first."
    echo "   - Docker: https://docs.docker.com/get-docker/"
    echo "   - Podman: https://podman.io/getting-started/installation"
    exit 1
fi

# ===================================================
# 2. Engine Detection (Docker vs Podman)
# ===================================================
ENGINE="docker"

# Try 1: Check if docker executable is a podman wrapper (read the file content)
if command -v docker &>/dev/null; then
    DOCKER_PATH=$(command -v docker)
    if [ -f "${DOCKER_PATH}" ]; then
        if grep -q "podman" "${DOCKER_PATH}" 2>/dev/null; then
            ENGINE="podman"
        fi
    fi
fi

# Try 2: Check if podman binary exists (regardless of exit code of --version)
if [ "${ENGINE}" != "podman" ] && [ -x /usr/bin/podman ]; then
    ENGINE="podman"
fi

# Try 3: Check if podman is in PATH and executable
if [ "${ENGINE}" != "podman" ] && command -v podman &>/dev/null; then
    ENGINE="podman"
fi

# Try 4: Check if docker --help contains "podman"
if [ "${ENGINE}" != "podman" ]; then
    MSG=$(docker --help 2>&1 || true)
    if echo "${MSG}" | grep -qi "podman"; then
        ENGINE="podman"
    fi
fi

# Try 5: Check if docker is a symlink to podman
if [ "${ENGINE}" != "podman" ]; then
    DOCKER_REAL=$(readlink -f "$(command -v docker)" 2>/dev/null || true)
    PODMAN_REAL=$(readlink -f "$(command -v podman)" 2>/dev/null || true)
    if [ -n "${DOCKER_REAL}" ] && [ -n "${PODMAN_REAL}" ] && [ "${DOCKER_REAL}" = "${PODMAN_REAL}" ]; then
        ENGINE="podman"
    fi
fi

if [ "${ENGINE}" = "podman" ]; then
    print_step "Engine detected: Podman"

    # Suppress "Emulate Docker CLI using podman" warning
    for _dir in /etc/containers "${HOME}/.config/containers"; do
        mkdir -p "${_dir}" 2>/dev/null || true
        touch "${_dir}/nodocker" 2>/dev/null || true
    done
elif [ "${ENGINE}" = "docker" ]; then
    print_step "Engine detected: Docker"
else
    print_error "Could not detect Docker or Podman engine!"
    exit 1
fi

# Verify engine daemon is running
if ! ${ENGINE} info &>/dev/null; then
    print_error "Docker/Podman daemon is not running or not accessible."
    echo "   - Docker: Check if Docker Desktop is running."
    echo "   - Podman: Run 'podman machine start' if using a VM."
    exit 1
fi

# ===================================================
# 3. Check if SonarQube is already running
# ===================================================
print_step "Checking existing SonarQube..."

# Check if container is running
if ${ENGINE} ps --filter "name=${SONAR_CONTAINER_NAME}" --format "{{.Names}}" 2>/dev/null | grep -q "^${SONAR_CONTAINER_NAME}$"; then
    echo "    SonarQube container is already running, reusing it."
    # Check if network exists too
    if ! ${ENGINE} network ls --filter "name=${SONAR_NETWORK_NAME}" --format "{{.Name}}" 2>/dev/null | grep -q "^${SONAR_NETWORK_NAME}$"; then
        echo "    Network doesn't exist, creating it..."
        ${ENGINE} network create "${SONAR_NETWORK_NAME}" 2>/dev/null || true
    fi
    SONAR_ALREADY_RUNNING=true
else
    SONAR_ALREADY_RUNNING=false
    # Clean up previous resources (but only if container is not running)
    print_step "Cleaning up any previous resources..."
    ${ENGINE} rm -f "${SONAR_CONTAINER_NAME}" 2>/dev/null || true
    ${ENGINE} network rm "${SONAR_NETWORK_NAME}" 2>/dev/null || true
    echo "    Done."
    
    # ===================================================
    # 4. Create Dedicated Docker Network
    # ===================================================
    print_step "Creating Docker network: ${SONAR_NETWORK_NAME}"
    ${ENGINE} network create "${SONAR_NETWORK_NAME}" 2>/dev/null || {
        print_error "Failed to create Docker network '${SONAR_NETWORK_NAME}'."
        exit 1
    }
    echo "    Network '${SONAR_NETWORK_NAME}' created."
    
    # ===================================================
    # 5. Start SonarQube Container
    # ===================================================
    print_step "Starting SonarQube container (${SONAR_IMAGE})..."
    ${ENGINE} run -d \
        --name "${SONAR_CONTAINER_NAME}" \
        --network "${SONAR_NETWORK_NAME}" \
        -p "${SONAR_PORT}:${SONAR_PORT}" \
        "${SONAR_IMAGE}" > /dev/null 2>&1 || {
        print_error "Failed to start SonarQube container."
        exit 1
    }
    echo "    Container '${SONAR_CONTAINER_NAME}' started."
    echo "    Port ${SONAR_PORT} mapped to host."
fi

# ===================================================
# 6. Wait for SonarQube to Be Ready (Health Check)
# ===================================================
print_step "Waiting for SonarQube to initialize..."
MAX_RETRIES=36  # 3 minutes max (36 x 5s)
RETRY_COUNT=0
SONAR_READY=false

SONARQUBE_API_URL="http://localhost:${SONAR_PORT}"

until [ "${RETRY_COUNT}" -ge "${MAX_RETRIES}" ]; do
    HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" \
        -u admin:admin \
        "${SONARQUBE_API_URL}/api/system/status" 2>/dev/null || echo "000")

    if [ "${HTTP_STATUS}" = "200" ]; then
        STATUS_JSON=$(curl -s -u admin:admin \
            "${SONARQUBE_API_URL}/api/system/status" 2>/dev/null)
        if echo "${STATUS_JSON}" | grep -q '"status":"UP"'; then
            echo ""
            echo "    SonarQube is UP! (HTTP 200, status: UP)"
            SONAR_READY=true
            break
        fi
    fi

    RETRY_COUNT=$((RETRY_COUNT + 1))
    echo -n "."
    sleep 5
done
echo ""

if [ "${SONAR_READY}" = false ]; then
    print_error "SonarQube did not become ready within $((MAX_RETRIES * 5)) seconds."
    print_error "Check container logs: ${ENGINE} logs ${SONAR_CONTAINER_NAME}"
    exit 1
fi

# ===================================================
# 7. Update Admin Password (only if SonarQube was just started)
# ===================================================
if [ "${SONAR_ALREADY_RUNNING}" = "false" ]; then
    print_step "Updating default admin password..."
    
    # Define retryable function for password update
    _update_admin_password() {
        local code
        code=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
            -u admin:admin \
            "${SONARQUBE_API_URL}/api/users/change_password" \
            -d "login=admin&previousPassword=admin&password=${SONAR_PASSWORD}")
        [ "${code}" = "204" ] || [ "${code}" = "200" ]
    }
    
    retry "Password update" 5 3 _update_admin_password || exit 1
    echo "    Admin password updated successfully."
    
    # Give SonarQube a moment to process the password change
    sleep 2
    
    # ===================================================
    # 8. Generate Analysis Token (only if SonarQube was just started)
    # ===================================================
    print_step "Generating analysis token..."
    
    # Define retryable function for token generation
    _generate_analysis_token() {
        local response token
        response=$(curl -s -X POST \
            -u "admin:${SONAR_PASSWORD}" \
            "${SONARQUBE_API_URL}/api/user_tokens/generate" \
            -d "name=sonar-script-token&type=GLOBAL_ANALYSIS_TOKEN")
        token=$(echo "${response}" | grep -o '"token":"[^"]*' | grep -o '[^"]*$')
        if [ -n "${token}" ]; then
            SONAR_TOKEN="${token}"
            return 0
        fi
        return 1
    }
    
    retry "Token generation" 5 3 _generate_analysis_token || exit 1
    echo "    Token generated successfully."
else
    print_step "SonarQube was already running, generating new token..."
    
    # First, try to revoke any existing token with the same name (to avoid conflicts)
    curl -s -u "admin:${SONAR_PASSWORD}" -X POST \
        "${SONARQUBE_API_URL}/api/user_tokens/revoke" \
        -d "name=sonar-script-token" 2>/dev/null || true
    
    # Generate a new token
    _generate_analysis_token() {
        local response token
        response=$(curl -s -X POST \
            -u "admin:${SONAR_PASSWORD}" \
            "${SONARQUBE_API_URL}/api/user_tokens/generate" \
            -d "name=sonar-script-token&type=GLOBAL_ANALYSIS_TOKEN")
        token=$(echo "${response}" | grep -o '"token":"[^"]*' | grep -o '[^"]*$')
        if [ -n "${token}" ]; then
            SONAR_TOKEN="${token}"
            return 0
        fi
        return 1
    }
    
    retry "Token generation" 5 3 _generate_analysis_token || exit 1
    echo "    Token generated successfully."
fi

# ===================================================
# 9. Ensure sonar-project.properties Exists
# ===================================================
PROPERTIES_FILE="${CURRENT_DIR}/sonar-project.properties"
if [ ! -f "${PROPERTIES_FILE}" ]; then
    print_step "No sonar-project.properties found. Creating default configuration..."
    cat > "${PROPERTIES_FILE}" << 'PROPEOF'
# Auto-generated by sonar.sh
# See https://docs.sonarsource.com/sonarqube/latest/analyzing-code-quality/analysis-parameters/
sonar.sources=.
sonar.exclusions=**/node_modules/**,**/.next/**,**/dist/**,**/build/**,**/out/**,**/.git/**,**/vendor/**,**/*.min.js,**/coverage/**,**/public/screens/**
sonar.sourceEncoding=UTF-8
sonar.scm.disabled=true
# Uncomment if language is known:
# sonar.language=ts
PROPEOF
    echo "    Created: ${PROPERTIES_FILE}"
else
    print_step "sonar-project.properties found (existing, not modified)."
fi

# ===================================================
# 10. Run Code Scan
# ===================================================
print_step "Starting code scan for project: ${PROJECT_KEY}"

SCANNER_FLAGS=()
SCANNER_FLAGS+=("--rm")
SCANNER_FLAGS+=("--network" "${SONAR_NETWORK_NAME}")

if [ "${ENGINE}" = "podman" ]; then
    # Podman on SELinux (Fedora/RHEL): :ro,z relabels for container access,
    # --userns=keep-id maps host UID (no separate --user needed)
    SCANNER_FLAGS+=("-v" "${CURRENT_DIR}:/usr/src:ro,z")
    SCANNER_FLAGS+=("--userns=keep-id")
else
    # Docker (macOS/Linux): read-only mount + run as host user for permissions
    SCANNER_FLAGS+=("-v" "${CURRENT_DIR}:/usr/src:ro")
    SCANNER_FLAGS+=("--user" "$(id -u):$(id -g)")
fi

SCANNER_FLAGS+=("${SCANNER_IMAGE}")

# Use container name as host (Docker DNS resolution via custom network)
SCANNER_FLAGS+=("-Dsonar.projectKey=${PROJECT_KEY}")
SCANNER_FLAGS+=("-Dsonar.projectName=${PROJECT_KEY}")
SCANNER_FLAGS+=("-Dsonar.sources=.")
SCANNER_FLAGS+=("-Dsonar.projectBaseDir=/usr/src")
SCANNER_FLAGS+=("-Dsonar.host.url=http://${SONAR_CONTAINER_NAME}:${SONAR_PORT}")
if [ -n "${SONAR_TOKEN}" ]; then
    SCANNER_FLAGS+=("-Dsonar.token=${SONAR_TOKEN}")
else
    SCANNER_FLAGS+=("-Dsonar.login=admin")
    SCANNER_FLAGS+=("-Dsonar.password=${SONAR_PASSWORD}")
fi
SCANNER_FLAGS+=("-Dsonar.scm.disabled=true")

echo "    Running SonarScanner..."
# Capture scanner output to get task ID
SCANNER_OUTPUT=""
if ${ENGINE} run "${SCANNER_FLAGS[@]}" 2>&1 | tee /tmp/scanner_output.txt; then
    SCANNER_OUTPUT=$(cat /tmp/scanner_output.txt)
else
    SCANNER_OUTPUT=$(cat /tmp/scanner_output.txt)
    echo "$SCANNER_OUTPUT"
    rm -f /tmp/scanner_output.txt
    exit 1
fi
rm -f /tmp/scanner_output.txt
echo "$SCANNER_OUTPUT"

# ===================================================
# 11. Wait for analysis to complete and fetch results
# ===================================================
print_step "Waiting for SonarQube analysis to complete..."

# Extract Compute Engine task ID from scanner output
CE_TASK_ID=$(echo "$SCANNER_OUTPUT" | grep -o 'task?id=[^"]*' | cut -d'=' -f2 || true)

# Wait for analysis to be processed
MAX_WAIT=120
WAIT_COUNT=0
ANALYSIS_DONE=false

while [ ${WAIT_COUNT} -lt ${MAX_WAIT} ] && [ "${ANALYSIS_DONE}" = "false" ]; do
    sleep 2
    
    if [ -n "${CE_TASK_ID}" ]; then
        # Check Compute Engine task status first (more reliable)
        TASK_STATUS=$(curl -s -u "admin:${SONAR_PASSWORD}" "${SONARQUBE_API_URL}/api/ce/task?id=${CE_TASK_ID}" | grep -o '"status":"[^"]*"' | cut -d'"' -f4 || true)
        if [ "${TASK_STATUS}" = "SUCCESS" ] || [ "${TASK_STATUS}" = "FAILED" ]; then
            ANALYSIS_DONE=true
        fi
    else
        # Fallback to project status if no task ID
        STATUS=$(curl -s -u "admin:${SONAR_PASSWORD}" "${SONARQUBE_API_URL}/api/project_status/show?projectKey=${PROJECT_KEY}" | grep -o '"status":"[^"]*"' | cut -d'"' -f4 || true)
        if [ "${STATUS}" = "OK" ] || [ "${STATUS}" = "ERROR" ]; then
            ANALYSIS_DONE=true
        fi
    fi
    
    WAIT_COUNT=$((WAIT_COUNT + 1))
    echo -n "."
done
echo ""

if [ "${ANALYSIS_DONE}" = "false" ]; then
    print_warning "Analysis timed out. Check SonarQube UI for results."
else
    print_step "Analysis complete! Fetching results..."
    
    # Create temporary files for JSON data
    TEMP_DIR=$(mktemp -d)
    QG_FILE="${TEMP_DIR}/quality_gate.json"
    MEASURES_FILE="${TEMP_DIR}/measures.json"
    ISSUES_FILE="${TEMP_DIR}/issues.json"
    HOTSPOTS_FILE="${TEMP_DIR}/hotspots.json"
    
    # Download JSON data to temporary files
    curl -s -u "admin:${SONAR_PASSWORD}" "${SONARQUBE_API_URL}/api/qualitygates/project_status?projectKey=${PROJECT_KEY}" > "$QG_FILE"
    curl -s -u "admin:${SONAR_PASSWORD}" "${SONARQUBE_API_URL}/api/measures/component?component=${PROJECT_KEY}&metricKeys=ncloc,complexity,coverage,duplicated_lines_density,bugs,vulnerabilities,code_smells,security_hotspots" > "$MEASURES_FILE"
    curl -s -u "admin:${SONAR_PASSWORD}" "${SONARQUBE_API_URL}/api/issues/search?componentKeys=${PROJECT_KEY}&ps=100" > "$ISSUES_FILE"
    curl -s -u "admin:${SONAR_PASSWORD}" "${SONARQUBE_API_URL}/api/hotspots/search?projectKey=${PROJECT_KEY}&ps=100" > "$HOTSPOTS_FILE"
    
    # Use Python to parse everything from temporary files
    python3 - <<END
import json
import sys
import os

# Quality Gate Status
print()
print("=========================================")
print(" QUALITY GATE STATUS")
print("=========================================")

try:
    with open("$QG_FILE", 'r') as f:
        data = json.load(f)
    project_status = data.get("projectStatus", {})
    status = project_status.get("status", "UNKNOWN")
    print(f"Status: {status}")
    
    conditions = project_status.get("conditions", [])
    if conditions:
        print("\nConditions:")
        for cond in conditions:
            metric = cond.get("metricKey", "")
            comp = cond.get("comparator", "")
            error = cond.get("errorThreshold", "")
            actual = cond.get("actualValue", "")
            cond_status = cond.get("status", "")
            
            status_icon = "✅" if cond_status == "OK" else "❌"
            print(f"  {status_icon} {metric}: {actual} {comp} {error} [{cond_status}]")
except Exception as e:
    print(f"Could not fetch quality gate status: {e}")

# Project Summary
print()
print("=========================================")
print(" PROJECT SUMMARY")
print("=========================================")

try:
    with open("$MEASURES_FILE", 'r') as f:
        measures_data = json.load(f)
    component = measures_data.get("component", {})
    measures = {m.get("metric"): m.get("value", "0") for m in component.get("measures", [])}

    print(f"Lines of Code: {measures.get('ncloc', '0')}")
    print(f"Complexity: {measures.get('complexity', '0')}")
    print(f"Coverage: {measures.get('coverage', '0')}%")
    print(f"Duplication: {measures.get('duplicated_lines_density', '0')}%")
    print()
    print(f"Bugs: {measures.get('bugs', '0')}")
    print(f"Vulnerabilities: {measures.get('vulnerabilities', '0')}")
    print(f"Code Smells: {measures.get('code_smells', '0')}")
    print(f"Security Hotspots: {measures.get('security_hotspots', '0')}")
except Exception as e:
    print(f"Could not fetch project summary: {e}")

# Issues
print()
print("=========================================")
print(" ISSUES (Bugs, Vulnerabilities, Code Smells)")
print("=========================================")

try:
    with open("$ISSUES_FILE", 'r') as f:
        data = json.load(f)
    total = data.get("total", 0)

    if total == 0:
        print("✅ No issues found!")
    else:
        print(f"Total issues: {total}")
        print()
        
        # Count issues by type
        issue_types = {}
        for issue in data.get("issues", []):
            issue_type = issue.get("type", "UNKNOWN")
            issue_types[issue_type] = issue_types.get(issue_type, 0) + 1
        
        for itype, count in issue_types.items():
            print(f"  {itype}: {count}")
        
        print()
        
        project_key = "$PROJECT_KEY"
        for issue in data.get("issues", []):
            rule = issue.get("rule", "")
            severity = issue.get("severity", "")
            message = issue.get("message", "")
            component = issue.get("component", "").replace(f"{project_key}:", "", 1)
            line = issue.get("line", "")
            issue_type = issue.get("type", "")
            
            # Colors
            colors = {
                "BLOCKER": "\033[0;31m",
                "CRITICAL": "\033[0;31m",
                "MAJOR": "\033[1;33m",
                "MINOR": "\033[1;34m",
                "INFO": "\033[0;32m"
            }
            color = colors.get(severity, "\033[0m")
            nc = "\033[0m"
            
            print(f"{color}[{severity} - {issue_type}]{nc} {component}:{line}")
            print(f"  Rule: {rule}")
            print(f"  Message: {message}")
            print()
except Exception as e:
    print(f"Could not fetch issues: {e}")

# Security Hotspots
print()
print("=========================================")
print(" SECURITY HOTSPOTS")
print("=========================================")

try:
    with open("$HOTSPOTS_FILE", 'r') as f:
        hotspots_data = json.load(f)
    hotspots = hotspots_data.get("hotspots", [])

    if not hotspots:
        print("✅ No security hotspots found!")
    else:
        print(f"Total security hotspots: {len(hotspots)}")
        print()
        
        project_key = "$PROJECT_KEY"
        for hotspot in hotspots:
            rule = hotspot.get("rule", "")
            severity = hotspot.get("vulnerabilityProbability", "")
            message = hotspot.get("message", "")
            component = hotspot.get("component", "").replace(f"{project_key}:", "", 1)
            line = hotspot.get("line", "")
            
            # Colors for security hotspots
            colors = {
                "HIGH": "\033[0;31m",
                "MEDIUM": "\033[1;33m",
                "LOW": "\033[1;34m"
            }
            color = colors.get(severity, "\033[0m")
            nc = "\033[0m"
            
            print(f"{color}[{severity}]{nc} {component}:{line}")
            print(f"  Rule: {rule}")
            print(f"  Message: {message}")
            print()
except Exception as e:
    print(f"Could not fetch security hotspots: {e}")
END
    
    # Clean up temporary files
    rm -rf "$TEMP_DIR"
fi

# ===================================================
# 12. Cleanup and Success Output
# ===================================================
print_step "Code scan completed successfully!"

echo ""
echo "========================================="
echo " Scan Complete!"
echo "========================================="
echo " SonarQube URL:  http://localhost:${SONAR_PORT}"
echo " Username:       admin"
echo " Password:       ${SONAR_PASSWORD}"
echo " Project Key:    ${PROJECT_KEY}"
echo ""
echo " To stop and remove SonarQube when done:"
echo "   ${ENGINE} rm -f ${SONAR_CONTAINER_NAME}"
echo "   ${ENGINE} network rm ${SONAR_NETWORK_NAME}"
echo "========================================="
