#!/bin/bash
# CDO Vertex Installer Library
# Shared functions for atomic, safe component installation and updates

set -euo pipefail

# Configuration
CDO_BASE_DIR="${CDO_BASE_DIR:-/opt/cdo}"
CDO_DATA_DIR="${CDO_DATA_DIR:-/var/lib/cdo}"
CDO_TMP_DIR="${CDO_TMP_DIR:-/var/tmp/cdo}"
GITHUB_ORG="${GITHUB_ORG:-cdo-darts}"
MAX_OLD_RELEASES="${MAX_OLD_RELEASES:-2}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Logging functions
log_info() {
    echo -e "${GREEN}[INFO]${NC} $*"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $*"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*"
}

# Check if running as root
require_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root"
        exit 1
    fi
}

# Create directory structure for an app
create_app_dirs() {
    local app_name="$1"
    
    mkdir -p "${CDO_BASE_DIR}/${app_name}/releases"
    mkdir -p "${CDO_DATA_DIR}/${app_name}"
    mkdir -p "${CDO_TMP_DIR}"
    
    log_info "Created directory structure for ${app_name}"
}

# Get latest release version from GitHub
get_latest_version() {
    local repo="$1"
    local api_url="https://api.github.com/repos/${GITHUB_ORG}/${repo}/releases/latest"
    
    local version
    version=$(curl -sf "$api_url" | grep -Po '"tag_name": *"\K[^"]*' || echo "")
    
    if [[ -z "$version" ]]; then
        log_error "Failed to fetch latest version for ${repo}"
        return 1
    fi
    
    echo "$version"
}

# Get currently installed version
get_current_version() {
    local app_name="$1"
    local version_file="${CDO_BASE_DIR}/${app_name}/VERSION"
    
    if [[ -f "$version_file" ]]; then
        cat "$version_file"
    else
        echo "none"
    fi
}

# Download and verify release
download_release() {
    local repo="$1"
    local version="$2"
    local download_dir="$3"
    local clean_version="${version#v}"

    local tarball_url="https://github.com/${GITHUB_ORG}/${repo}/releases/download/${version}/${repo}-${clean_version}.tar.gz"
    local checksum_url="https://github.com/${GITHUB_ORG}/${repo}/releases/download/${version}/SHA256SUMS"
    
    log_info "Downloading ${repo} ${version}..."
    
    # Download tarball (use versioned filename to match SHA256SUMS)
    if ! curl -fL -o "${download_dir}/${repo}-${clean_version}.tar.gz" "$tarball_url"; then
        log_error "Failed to download tarball from ${tarball_url}"
        return 1
    fi
    
    # Download checksum
    if ! curl -fL -o "${download_dir}/SHA256SUMS" "$checksum_url"; then
        log_error "Failed to download checksum file"
        return 1
    fi
    
    # Verify checksum
    log_info "Verifying checksum..."
    cd "$download_dir"
    if ! sha256sum -c SHA256SUMS > /dev/null 2>&1; then
        log_error "Checksum verification failed!"
        return 1
    fi
    
    log_info "Download verified successfully"
    return 0
}

# Extract release to releases directory
extract_release() {
    local app_name="$1"
    local version="$2"
    local tarball="$3"
    
    local release_dir="${CDO_BASE_DIR}/${app_name}/releases/${version}"
    
    if [[ -d "$release_dir" ]]; then
        log_warn "Release ${version} already exists, removing..."
        rm -rf "$release_dir"
    fi
    
    mkdir -p "$release_dir"
    
    log_info "Extracting to ${release_dir}..."
    if ! tar -xzf "$tarball" -C "$release_dir" --strip-components=1; then
        log_error "Failed to extract tarball"
        rm -rf "$release_dir"
        return 1
    fi
    
    log_info "Extracted successfully"
    return 0
}

# Run health check on new release
health_check() {
    local app_name="$1"
    local version="$2"
    
    local release_dir="${CDO_BASE_DIR}/${app_name}/releases/${version}"
    local health_script="${release_dir}/health-check.sh"
    
    # If no health check script, assume healthy
    if [[ ! -f "$health_script" ]]; then
        log_info "No health check script found, skipping"
        return 0
    fi
    
    log_info "Running health check..."
    cd "$release_dir"
    if bash "$health_script"; then
        log_info "Health check passed"
        return 0
    else
        log_error "Health check failed"
        return 1
    fi
}

# Atomically switch to new version
switch_version() {
    local app_name="$1"
    local version="$2"
    
    local app_dir="${CDO_BASE_DIR}/${app_name}"
    local release_dir="${app_dir}/releases/${version}"
    local current_link="${app_dir}/current"
    local temp_link="${app_dir}/.current.tmp"
    
    if [[ ! -d "$release_dir" ]]; then
        log_error "Release directory ${release_dir} does not exist"
        return 1
    fi
    
    # Create temporary symlink
    ln -sfn "$release_dir" "$temp_link"
    
    # Atomically replace current symlink
    mv -f "$temp_link" "$current_link"
    
    # Update VERSION file
    echo "$version" > "${app_dir}/VERSION"
    
    log_info "Switched to version ${version}"
    return 0
}

# Clean up old releases, keeping only MAX_OLD_RELEASES
cleanup_old_releases() {
    local app_name="$1"
    local releases_dir="${CDO_BASE_DIR}/${app_name}/releases"
    
    # Get current version to protect it
    local current_version
    current_version=$(get_current_version "$app_name")
    
    # List all releases sorted by modification time (oldest first)
    local releases
    releases=$(find "$releases_dir" -maxdepth 1 -type d -not -path "$releases_dir" -printf '%T@ %P\n' | sort -n | cut -d' ' -f2)
    
    local total_releases
    total_releases=$(echo "$releases" | wc -l)
    
    # Calculate how many to delete
    local to_delete=$((total_releases - MAX_OLD_RELEASES - 1))  # -1 for current
    
    if [[ $to_delete -le 0 ]]; then
        log_info "No old releases to clean up"
        return 0
    fi
    
    log_info "Cleaning up ${to_delete} old release(s)..."
    
    echo "$releases" | head -n "$to_delete" | while read -r version; do
        if [[ "$version" != "$current_version" ]]; then
            log_info "Removing old release: ${version}"
            rm -rf "${releases_dir}/${version}"
        fi
    done
}

# Full install process
install_component() {
    local repo="$1"
    local app_name="${2:-$repo}"
    local version="${3:-latest}"
    local clean_version="${version#v}"
    
    log_info "Installing ${app_name}..."
    
    # Create directory structure
    create_app_dirs "$app_name"
    
    # Get version if latest requested
    if [[ "$version" == "latest" ]]; then
        version=$(get_latest_version "$repo")
        if [[ -z "$version" ]]; then
            log_error "Failed to determine latest version"
            return 1
        fi
        clean_version="${version#v}"
    fi
    
    # Check if already installed
    local current_version
    current_version=$(get_current_version "$app_name")
    
    if [[ "$current_version" == "$version" ]]; then
        log_info "Version ${version} is already installed"
        return 0
    fi
    
    # Create temporary download directory
    local download_dir="${CDO_TMP_DIR}/${app_name}-$$"
    mkdir -p "$download_dir"
    
    # Cleanup on exit
    trap "rm -rf '$download_dir'" EXIT
    
    # Download and verify
    if ! download_release "$repo" "$version" "$download_dir"; then
        return 1
    fi
    
    # Extract (use versioned filename to match download)
    if ! extract_release "$app_name" "$version" "${download_dir}/${repo}-${clean_version}.tar.gz"; then
        return 1
    fi
    
    # Health check
    if ! health_check "$app_name" "$version"; then
        log_error "Health check failed, not switching version"
        return 1
    fi
    
    # Switch version atomically
    if ! switch_version "$app_name" "$version"; then
        return 1
    fi
    
    # Clean up old releases
    cleanup_old_releases "$app_name"
    
    log_info "Successfully installed ${app_name} ${version}"
    return 0
}

# Update component (check for new version and install if available)
update_component() {
    local repo="$1"
    local app_name="${2:-$repo}"
    
    log_info "Checking for updates to ${app_name}..."
    
    local latest_version
    latest_version=$(get_latest_version "$repo")
    
    if [[ -z "$latest_version" ]]; then
        log_error "Failed to check for updates"
        return 1
    fi
    
    local current_version
    current_version=$(get_current_version "$app_name")
    
    if [[ "$current_version" == "$latest_version" ]]; then
        log_info "${app_name} is up to date (${current_version})"
        return 0
    fi
    
    log_info "Update available: ${current_version} -> ${latest_version}"
    install_component "$repo" "$app_name" "$latest_version"
}

# Rollback to previous version
rollback_component() {
    local app_name="$1"
    local releases_dir="${CDO_BASE_DIR}/${app_name}/releases"
    
    local current_version
    current_version=$(get_current_version "$app_name")
    
    # Find previous version (most recent that's not current)
    local previous_version
    previous_version=$(find "$releases_dir" -maxdepth 1 -type d -not -path "$releases_dir" -printf '%T@ %P\n' | 
                      sort -rn | 
                      cut -d' ' -f2 | 
                      grep -v "^${current_version}$" | 
                      head -n 1)
    
    if [[ -z "$previous_version" ]]; then
        log_error "No previous version available for rollback"
        return 1
    fi
    
    log_info "Rolling back from ${current_version} to ${previous_version}..."
    
    if switch_version "$app_name" "$previous_version"; then
        log_info "Rollback successful"
        return 0
    else
        log_error "Rollback failed"
        return 1
    fi
}

# Install dashboard with frontend
install_dashboard() {
    local backend_version="${1:-latest}"
    local frontend_version="${2:-latest}"

    # Install backend
    if ! install_component dashboard dashboard "$backend_version"; then
        log_error "Dashboard backend installation failed"
        return 1
    fi

    # Install frontend into dashboard's current release
    log_info "Installing dashboard frontend..."

    local frontend_repo="dashboard-frontend"

    # Get frontend version if latest requested
    if [[ "$frontend_version" == "latest" ]]; then
        frontend_version=$(get_latest_version "$frontend_repo")
        if [[ -z "$frontend_version" ]]; then
            log_error "Failed to determine latest frontend version"
            return 1
        fi
    fi

    local clean_version="${frontend_version#v}"
    local download_dir="${CDO_TMP_DIR}/dashboard-frontend-$$"
    mkdir -p "$download_dir"

    # Download and verify frontend
    if ! download_release "$frontend_repo" "$frontend_version" "$download_dir"; then
        rm -rf "$download_dir"
        return 1
    fi

    # Extract frontend dist into dashboard
    local frontend_dest="${CDO_BASE_DIR}/dashboard/current/frontend/dist"
    mkdir -p "$frontend_dest"

    log_info "Extracting frontend to ${frontend_dest}..."
    if ! tar -xzf "${download_dir}/${frontend_repo}-${clean_version}.tar.gz" -C "$frontend_dest" --strip-components=1; then
        log_error "Failed to extract frontend"
        rm -rf "$download_dir"
        return 1
    fi

    # Save frontend version
    echo "$frontend_version" > "${CDO_BASE_DIR}/dashboard/FRONTEND_VERSION"

    rm -rf "$download_dir"
    log_info "Successfully installed dashboard frontend ${frontend_version}"
    return 0
}

# Install wifi-manager with setup GUI frontend
install_wifi_manager() {
    local backend_version="${1:-latest}"
    local frontend_version="${2:-latest}"

    # Install backend
    if ! install_component wifi-manager wifi-manager "$backend_version"; then
        log_error "WiFi manager installation failed"
        return 1
    fi

    # Install setup GUI frontend
    log_info "Installing WiFi setup GUI..."

    local frontend_repo="wifi-setup-gui"

    # Get frontend version if latest requested
    if [[ "$frontend_version" == "latest" ]]; then
        frontend_version=$(get_latest_version "$frontend_repo")
        if [[ -z "$frontend_version" ]]; then
            log_error "Failed to determine latest WiFi setup GUI version"
            return 1
        fi
    fi

    local clean_version="${frontend_version#v}"
    local download_dir="${CDO_TMP_DIR}/wifi-setup-gui-$$"
    mkdir -p "$download_dir"

    # Download and verify frontend
    if ! download_release "$frontend_repo" "$frontend_version" "$download_dir"; then
        rm -rf "$download_dir"
        return 1
    fi

    # Extract frontend dist into wifi-manager
    local frontend_dest="${CDO_BASE_DIR}/wifi-manager/current/frontend/dist"
    mkdir -p "$frontend_dest"

    log_info "Extracting WiFi setup GUI to ${frontend_dest}..."
    if ! tar -xzf "${download_dir}/wifi-setup-gui-${clean_version}.tar.gz" -C "$frontend_dest" --strip-components=1; then
        log_error "Failed to extract WiFi setup GUI"
        rm -rf "$download_dir"
        return 1
    fi

    # Save frontend version
    echo "$frontend_version" > "${CDO_BASE_DIR}/wifi-manager/FRONTEND_VERSION"

    rm -rf "$download_dir"
    log_info "Successfully installed WiFi setup GUI ${frontend_version}"
    return 0
}

# Export functions for use in other scripts
export -f log_info log_warn log_error
export -f create_app_dirs get_latest_version get_current_version
export -f download_release extract_release health_check switch_version
export -f cleanup_old_releases install_component update_component rollback_component
export -f install_dashboard install_wifi_manager
