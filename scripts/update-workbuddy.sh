#!/usr/bin/env bash
# WorkBuddy AI (international, workbuddyai) Linux Updater
#
# Checks the official WorkBuddy AI update API, validates the download URL and
# Debian package metadata, protects running processes and user data, and
# safely applies updates using apt-get only after explicit confirmation.
#
# Upstream install guide: https://github.com/pahmi-mf/install-workbuddy-ubuntu
# Note: Only downloads from official vendor infrastructure. Does not modify
# ~/.workbuddy-ai or other user data directories.

set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Configuration (environment variables allow isolated testing without altering
# security invariants such as HTTPS-only and allowed vendor hostnames)
# ---------------------------------------------------------------------------
readonly SCRIPT_NAME="update-workbuddy"
readonly EXPECTED_PKG="workbuddyai"
readonly EXPECTED_ARCH="amd64"

readonly API_URL="${WORKBUDDY_API_URL:-https://www.workbuddy.ai/v2/update?platform=workbuddy-linux-x64-deb}"
readonly ALLOWED_HOSTS="${WORKBUDDY_ALLOWED_HOSTS:-download.codebuddy.ai,www.workbuddy.ai,workbuddy.ai}"

readonly OPT_ORIG="${WORKBUDDY_OPT_ORIG:-/opt/WorkBuddy AI}"
readonly OPT_NORM="${WORKBUDDY_OPT_NORM:-/opt/WorkBuddyAI}"
readonly WRAPPER_BIN="${WORKBUDDY_WRAPPER_BIN:-/usr/local/bin/workbuddyai}"
readonly WRAPPER_ALIAS="${WORKBUDDY_WRAPPER_ALIAS:-/usr/local/bin/workbuddy}"
readonly DESKTOP_FILE="${WORKBUDDY_DESKTOP_FILE:-/usr/share/applications/workbuddyai.desktop}"
readonly ICON_SRC="${WORKBUDDY_ICON_SRC:-/usr/share/icons/hicolor/256x256/apps/workbuddyai.png}"
readonly ICON_PIXMAP="${WORKBUDDY_ICON_PIXMAP:-/usr/share/pixmaps/workbuddyai.png}"
readonly LOCK_FILE="${WORKBUDDY_LOCK_FILE:-${XDG_RUNTIME_DIR:-/tmp}/update-workbuddy-${UID}.lock}"
readonly PROC_ROOT="${WORKBUDDY_PROC_ROOT:-/proc}"

readonly CURL_BIN="${WORKBUDDY_CURL_BIN:-curl}"
readonly DPKG_BIN="${WORKBUDDY_DPKG_BIN:-dpkg}"
readonly DPKG_QUERY_BIN="${WORKBUDDY_DPKG_QUERY_BIN:-dpkg-query}"
readonly DPKG_DEB_BIN="${WORKBUDDY_DPKG_DEB_BIN:-dpkg-deb}"
readonly APT_GET_BIN="${WORKBUDDY_APT_GET_BIN:-/usr/bin/apt-get}"
readonly SUDO_BIN="${WORKBUDDY_SUDO_BIN:-sudo}"
readonly UNSHARE_BIN="${WORKBUDDY_UNSHARE_BIN:-unshare}"
readonly APPARMOR_USERNS_SYSCTL="${WORKBUDDY_APPARMOR_USERNS_SYSCTL:-/proc/sys/kernel/apparmor_restrict_unprivileged_userns}"
readonly ICON_CACHE_DIR="${WORKBUDDY_ICON_CACHE_DIR:-/usr/share/icons/hicolor}"
readonly DESKTOP_CACHE_DIR="${WORKBUDDY_DESKTOP_CACHE_DIR:-/usr/share/applications}"
readonly MIME_CACHE_DIR="${WORKBUDDY_MIME_CACHE_DIR:-/usr/share/mime}"

PYTHON_BIN="${WORKBUDDY_PYTHON_BIN:-}"
if [[ -z "$PYTHON_BIN" ]]; then
    if [[ -x /usr/bin/python3 ]]; then
        PYTHON_BIN="/usr/bin/python3"
    else
        PYTHON_BIN="$(command -v python3 2>/dev/null || true)"
    fi
fi

# Runtime state
MODE="update"
TEMP_DIR=""
LOCK_FD=""

INSTALLED_VERSION=""
INSTALLED_ARCH=""
API_VERSION=""
API_PRODUCT_VERSION=""
API_URL_RAW=""
API_SHA256=""
COMPARE_TARGET=""
VERSION_TRUNCATED_NOTE=0
VERSION_RELATION=""

RESOLVED_URL=""
URL_NORMALIZED=0
EXPECTED_CONTENT_LENGTH=""
CDN_MD5=""

FS_STATE=""
FS_DETAIL=""
DEB_USES_SPACE_PATH=""
SANDBOX_WAS_SUID=0
DOWNLOADED_DEB=""

RUNNING_PROCS=()

# ---------------------------------------------------------------------------
# Logging & Cleanup
# ---------------------------------------------------------------------------
log_info() {
    printf '[INFO] %s\n' "$*"
}

log_warn() {
    printf '[WARN] %s\n' "$*" >&2
}

log_error() {
    printf '[ERROR] %s\n' "$*" >&2
}

cleanup() {
    local rc=$?
    if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
        rm -rf -- "$TEMP_DIR" || true
    fi
    if [[ -n "$LOCK_FD" ]]; then
        eval "exec ${LOCK_FD}>&-" 2>/dev/null || true
        LOCK_FD=""
    fi
    return "$rc"
}

on_int() {
    log_error "Interrupted by user (SIGINT)."
    exit 130
}

on_term() {
    log_error "Terminated (SIGTERM)."
    exit 143
}

trap cleanup EXIT
trap on_int INT
trap on_term TERM

ensure_temp_dir() {
    if [[ -z "$TEMP_DIR" ]]; then
        TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/update-workbuddy.XXXXXX")"
        chmod 700 "$TEMP_DIR"
    fi
}

# ---------------------------------------------------------------------------
# Help & Argument Parsing
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [OPTION]

Check for and install updates for the international WorkBuddy AI Linux package
(${EXPECTED_PKG}, workbuddy.ai).

Options:
  (no option)   Check for updates and install a newer version after confirmation
  --check       Check available updates without modifying the system
  --force       Reinstall the available version after confirmation
                (downgrades require separate explicit 'DOWNGRADE' confirmation)
  --version     Display the installed ${EXPECTED_PKG} version
  --dry-run     Run read-only checks and show planned actions without downloading
                the .deb package or modifying system state
  --help, -h    Display this help message and exit

Exit codes:
  0  Success (or already up to date)
  1  General error, missing installation, lock contention, or validation failure
  2  Invalid command-line arguments
  3  Potential downgrade refused (installed version is newer than API version)
  4  WorkBuddy AI processes are currently running
EOF
}

parse_args() {
    local selected=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check)
                [[ -n "$selected" ]] && { log_error "Conflicting options: --${selected} and --check."; usage >&2; exit 2; }
                selected="check"
                ;;
            --force)
                [[ -n "$selected" ]] && { log_error "Conflicting options: --${selected} and --force."; usage >&2; exit 2; }
                selected="force"
                ;;
            --version)
                [[ -n "$selected" ]] && { log_error "Conflicting options: --${selected} and --version."; usage >&2; exit 2; }
                selected="version"
                ;;
            --dry-run)
                [[ -n "$selected" ]] && { log_error "Conflicting options: --${selected} and --dry-run."; usage >&2; exit 2; }
                selected="dry-run"
                ;;
            --help|-h)
                [[ -n "$selected" ]] && { log_error "Conflicting options: --${selected} and $1."; usage >&2; exit 2; }
                selected="help"
                ;;
            *)
                log_error "Unknown argument: $1"
                usage >&2
                exit 2
                ;;
        esac
        shift
    done
    MODE="${selected:-update}"
}

# ---------------------------------------------------------------------------
# Locking & Prerequisites
# ---------------------------------------------------------------------------
acquire_lock() {
    local lock_dir
    lock_dir="$(dirname "$LOCK_FILE")"
    if [[ ! -d "$lock_dir" ]]; then
        mkdir -p "$lock_dir" 2>/dev/null || {
            log_error "Cannot create lock directory: $lock_dir"
            exit 1
        }
    fi

    exec {LOCK_FD}>"$LOCK_FILE" || {
        log_error "Cannot open lock file: $LOCK_FILE"
        exit 1
    }

    if ! flock -n "$LOCK_FD"; then
        log_error "Another ${SCRIPT_NAME} instance is already running (lock: ${LOCK_FILE})."
        eval "exec ${LOCK_FD}>&-" 2>/dev/null || true
        LOCK_FD=""
        exit 1
    fi
}

require_cmd() {
    local cmd="$1"
    if [[ -z "$cmd" ]]; then
        return 1
    fi
    if [[ "$cmd" == */* ]]; then
        [[ -x "$cmd" ]]
    else
        command -v "$cmd" >/dev/null 2>&1
    fi
}

check_prerequisites() {
    local missing=()
    require_cmd "$CURL_BIN" || missing+=("curl")
    require_cmd "$PYTHON_BIN" || missing+=("python3")
    require_cmd "$DPKG_BIN" || missing+=("dpkg")
    require_cmd "$DPKG_QUERY_BIN" || missing+=("dpkg-query")
    require_cmd "$DPKG_DEB_BIN" || missing+=("dpkg-deb")
    require_cmd "flock" || missing+=("flock")

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required tools: ${missing[*]}"
        exit 1
    fi

    local arch
    arch="$("$DPKG_BIN" --print-architecture)"
    if [[ "$arch" != "$EXPECTED_ARCH" ]]; then
        log_error "Unsupported architecture '${arch}'. Expected '${EXPECTED_ARCH}'."
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Installed Package Discovery
# ---------------------------------------------------------------------------
get_installed_version() {
    local out status version arch
    if ! out="$("$DPKG_QUERY_BIN" -W -f='${Status}\t${Version}\t${Architecture}\n' "$EXPECTED_PKG" 2>/dev/null)"; then
        INSTALLED_VERSION=""
        INSTALLED_ARCH=""
        return 1
    fi

    IFS=$'\t' read -r status version arch <<< "$out"
    if [[ "$status" != "install ok installed" || -z "$version" ]]; then
        INSTALLED_VERSION=""
        INSTALLED_ARCH=""
        return 1
    fi

    INSTALLED_VERSION="$version"
    INSTALLED_ARCH="$arch"
    return 0
}

# ---------------------------------------------------------------------------
# URL Validation & API Metadata Parsing
# ---------------------------------------------------------------------------
validate_url() {
    local url="$1"
    local require_deb="${2:-1}"
    "$PYTHON_BIN" - "$url" "$ALLOWED_HOSTS" "$require_deb" <<'PY'
import sys
from urllib.parse import urlsplit, unquote

url = sys.argv[1]
allowed = {h.strip().lower().rstrip(".") for h in sys.argv[2].split(",") if h.strip()}
require_deb = sys.argv[3] == "1"

if not url or any(ord(c) < 33 or ord(c) == 127 for c in url):
    print("URL is empty or contains whitespace/control characters", file=sys.stderr)
    sys.exit(1)

parts = urlsplit(url)
if parts.scheme.lower() != "https":
    print(f"URL must use https:// (got '{parts.scheme}')", file=sys.stderr)
    sys.exit(1)

if parts.username is not None or parts.password is not None:
    print("URL must not contain embedded credentials", file=sys.stderr)
    sys.exit(1)

host = (parts.hostname or "").lower().rstrip(".")
if not host or host not in allowed:
    print(f"Untrusted URL host '{host}'. Allowed: {', '.join(sorted(allowed))}", file=sys.stderr)
    sys.exit(1)

decoded_path = unquote(parts.path or "")
segments = [s for s in decoded_path.split("/") if s]
if any(s in (".", "..") for s in segments) or "\\" in decoded_path:
    print("URL path contains unsafe traversal segments", file=sys.stderr)
    sys.exit(1)

if require_deb and not decoded_path.lower().endswith(".deb"):
    print(f"Download URL path does not end with .deb: {parts.path}", file=sys.stderr)
    sys.exit(1)
PY
}

fetch_release_metadata() {
    if ! validate_url "$API_URL" 0; then
        log_error "Refusing to query unsafe update API URL: ${API_URL}"
        exit 1
    fi

    local raw_json
    if ! raw_json="$("$CURL_BIN" -fsS \
        --proto '=https' \
        --proto-redir '=https' \
        --tlsv1.2 \
        --connect-timeout 15 \
        --max-time 30 \
        --retry 2 \
        --retry-delay 2 \
        "$API_URL")"; then
        log_error "Failed to fetch update metadata from official API."
        exit 1
    fi

    local parsed
    if ! parsed="$("$PYTHON_BIN" - "$raw_json" <<'PY'
import json
import re
import sys

try:
    data = json.loads(sys.argv[1])
except json.JSONDecodeError as exc:
    print(f"Invalid JSON from update API: {exc}", file=sys.stderr)
    sys.exit(1)

if not isinstance(data, dict):
    print("Update API response must be a JSON object", file=sys.stderr)
    sys.exit(1)

version = data.get("version")
url = data.get("url")
product_version = data.get("productVersion", "")
sha256hash = data.get("sha256hash", "")

if not isinstance(version, str) or not version.strip():
    print("Update API response missing non-empty 'version' field", file=sys.stderr)
    sys.exit(1)
version = version.strip()
if not re.match(r"^[0-9][0-9A-Za-z.+:~-]*$", version):
    print(f"Update API 'version' has unexpected format: {version}", file=sys.stderr)
    sys.exit(1)

if not isinstance(url, str) or not url.strip():
    print("Update API response missing non-empty 'url' field", file=sys.stderr)
    sys.exit(1)
url = url.strip()

if product_version is None:
    product_version = ""
if not isinstance(product_version, str):
    print("Update API 'productVersion' must be a string", file=sys.stderr)
    sys.exit(1)
product_version = product_version.strip()

if sha256hash is None:
    sha256hash = ""
if not isinstance(sha256hash, str):
    print("Update API 'sha256hash' must be a string", file=sys.stderr)
    sys.exit(1)
sha256hash = sha256hash.strip().lower()
if sha256hash and not re.match(r"^[0-9a-f]{64}$", sha256hash):
    print(f"Update API 'sha256hash' is not a valid SHA-256 hex digest: {sha256hash}", file=sys.stderr)
    sys.exit(1)

for field_name, value in (("version", version), ("url", url), ("productVersion", product_version), ("sha256hash", sha256hash)):
    if any(ch in value for ch in ("\t", "\n", "\r")):
        print(f"Update API '{field_name}' contains control characters", file=sys.stderr)
        sys.exit(1)

print(version)
print(url)
print(product_version)
print(sha256hash)
PY
)"; then
        log_error "Update API response failed validation."
        exit 1
    fi

    local fields=()
    mapfile -t fields <<< "$parsed"
    API_VERSION="${fields[0]:-}"
    API_URL_RAW="${fields[1]:-}"
    API_PRODUCT_VERSION="${fields[2]:-}"
    API_SHA256="${fields[3]:-}"

    if ! validate_url "$API_URL_RAW" 1; then
        log_error "Rejected unsafe download URL from API: ${API_URL_RAW}"
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Version Comparison (Debian semantics + 3-vs-4 segment schema handling)
# ---------------------------------------------------------------------------
compare_versions() {
    VERSION_TRUNCATED_NOTE=0
    COMPARE_TARGET="$API_VERSION"

    if [[ "$INSTALLED_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$API_VERSION" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
        COMPARE_TARGET="${BASH_REMATCH[1]}"
        VERSION_TRUNCATED_NOTE=1
    fi

    if "$DPKG_BIN" --compare-versions "$INSTALLED_VERSION" lt "$COMPARE_TARGET"; then
        VERSION_RELATION="older"
    elif "$DPKG_BIN" --compare-versions "$INSTALLED_VERSION" eq "$COMPARE_TARGET"; then
        VERSION_RELATION="equal"
    elif "$DPKG_BIN" --compare-versions "$INSTALLED_VERSION" gt "$COMPARE_TARGET"; then
        VERSION_RELATION="newer"
    else
        log_error "Failed to compare versions '${INSTALLED_VERSION}' and '${COMPARE_TARGET}'."
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# CDN URL Probing & Conditional Normalization
# ---------------------------------------------------------------------------
parse_response_headers() {
    local hdr_file="$1"
    "$PYTHON_BIN" - "$hdr_file" <<'PY'
import re
import sys

with open(hdr_file := sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
    content = fh.read()

blocks = re.split(r"\r?\n\r?\n", content.strip())
last_block = blocks[-1] if blocks else ""

content_length = ""
cos_md5 = ""

for line in last_block.splitlines():
    if ":" not in line:
        continue
    k, v = line.split(":", 1)
    kl = k.strip().lower()
    vs = v.strip()
    if kl == "content-length" and vs.isdigit():
        content_length = vs
    elif kl == "x-cos-meta-md5" and re.match(r"^[0-9a-fA-F]{32}$", vs):
        cos_md5 = vs.lower()

print(f"{content_length}\t{cos_md5}")
PY
}

probe_url_head() {
    local url="$1"
    local hdr_file="$2"
    local meta status effective_url

    if ! meta="$("$CURL_BIN" -sS -I -L \
        --proto '=https' \
        --proto-redir '=https' \
        --tlsv1.2 \
        --connect-timeout 15 \
        --max-time 30 \
        --retry 2 \
        --retry-delay 2 \
        -o "$hdr_file" \
        -w '%{http_code}\t%{url_effective}' \
        "$url")"; then
        log_error "HEAD request failed for: ${url}"
        return 1
    fi

    IFS=$'\t' read -r status effective_url <<< "$meta"

    if ! validate_url "$effective_url" 1; then
        log_error "Redirect destination rejected: ${effective_url}"
        return 2
    fi

    printf '%s\t%s\n' "$status" "$effective_url"
    return 0
}

resolve_download_url() {
    ensure_temp_dir
    local hdr_file="${TEMP_DIR}/head.headers"
    local probe_out status effective_url

    if ! probe_out="$(probe_url_head "$API_URL_RAW" "$hdr_file")"; then
        local prc=$?
        if [[ "$prc" -eq 2 ]]; then
            exit 1
        fi
        status="000"
        effective_url="$API_URL_RAW"
    else
        IFS=$'\t' read -r status effective_url <<< "$probe_out"
    fi

    if [[ "$status" == "200" ]]; then
        RESOLVED_URL="$effective_url"
        URL_NORMALIZED=0
    elif [[ "$API_URL_RAW" == *"/linux-x64-deb/"* || "$API_URL_RAW" == *"WorkBuddy-linux-x64-deb-"* ]]; then
        local normalized
        normalized="${API_URL_RAW//\/linux-x64-deb\//\/linux-x64\/}"
        normalized="${normalized//WorkBuddy-linux-x64-deb-/WorkBuddy-linux-x64-}"

        log_warn "Raw API download URL returned HTTP ${status}; trying normalized CDN URL."
        if ! validate_url "$normalized" 1; then
            log_error "Normalized CDN URL failed validation: ${normalized}"
            exit 1
        fi

        if ! probe_out="$(probe_url_head "$normalized" "$hdr_file")"; then
            log_error "Normalized CDN URL is unreachable: ${normalized}"
            exit 1
        fi
        IFS=$'\t' read -r status effective_url <<< "$probe_out"
        if [[ "$status" != "200" ]]; then
            log_error "Normalized CDN URL returned HTTP ${status}: ${effective_url}"
            exit 1
        fi

        RESOLVED_URL="$effective_url"
        URL_NORMALIZED=1
    else
        log_error "Download URL returned HTTP ${status} and does not match the known normalization pattern: ${API_URL_RAW}"
        exit 1
    fi

    local hdr_meta
    hdr_meta="$(parse_response_headers "$hdr_file")"
    IFS=$'\t' read -r EXPECTED_CONTENT_LENGTH CDN_MD5 <<< "$hdr_meta"
}

# ---------------------------------------------------------------------------
# Process Detection (safe /proc inspection, never kills processes)
# ---------------------------------------------------------------------------
detect_running_processes() {
    RUNNING_PROCS=()
    local entry pid exe cmdline matched

    shopt -s nullglob
    for entry in "${PROC_ROOT}"/[0-9]*; do
        pid="${entry##*/}"
        if [[ "$pid" == "$$" || "$pid" == "$PPID" ]]; then
            continue
        fi

        matched=""
        exe="$(readlink "${entry}/exe" 2>/dev/null || true)"
        exe="${exe% (deleted)}"
        if [[ -n "$exe" ]]; then
            if [[ "$exe" == "${OPT_NORM}/"* || "$exe" == "${OPT_ORIG}/"* ]]; then
                matched="$exe"
            fi
        fi

        cmdline=""
        if [[ -r "${entry}/cmdline" ]]; then
            cmdline="$(tr '\0' ' ' < "${entry}/cmdline" 2>/dev/null || true)"
            cmdline="${cmdline% }"
        fi

        if [[ -z "$matched" && -n "$cmdline" ]]; then
            if [[ "$cmdline" == "${OPT_NORM}/"* || "$cmdline" == "${OPT_ORIG}/"* ]]; then
                matched="$cmdline"
            fi
        fi

        if [[ -n "$matched" ]]; then
            if [[ -n "$cmdline" ]]; then
                RUNNING_PROCS+=("${pid}: ${cmdline}")
            else
                RUNNING_PROCS+=("${pid}: ${matched}")
            fi
        fi
    done
    shopt -u nullglob
}

# ---------------------------------------------------------------------------
# Filesystem State Audit (/opt/WorkBuddy AI and /opt/WorkBuddyAI)
# ---------------------------------------------------------------------------
audit_install_paths() {
    FS_STATE="unexpected"
    FS_DETAIL=""

    local orig_is_link=0 orig_exists=0 orig_is_dir=0
    local norm_is_link=0 norm_exists=0 norm_is_dir=0

    [[ -L "$OPT_ORIG" ]] && orig_is_link=1
    [[ -e "$OPT_ORIG" ]] && orig_exists=1
    [[ -d "$OPT_ORIG" ]] && orig_is_dir=1

    [[ -L "$OPT_NORM" ]] && norm_is_link=1
    [[ -e "$OPT_NORM" ]] && norm_exists=1
    [[ -d "$OPT_NORM" ]] && norm_is_dir=1

    if (( (orig_is_link == 1 && orig_exists == 0) || (norm_is_link == 1 && norm_exists == 0) )); then
        FS_STATE="broken_symlink"
        FS_DETAIL="A broken symbolic link exists at '${OPT_ORIG}' or '${OPT_NORM}'."
        return 1
    fi

    if (( orig_is_dir == 1 && orig_is_link == 0 && norm_is_dir == 1 && norm_is_link == 0 )); then
        FS_STATE="both_real_dirs"
        FS_DETAIL="Both '${OPT_ORIG}' and '${OPT_NORM}' exist as separate real directories."
        return 1
    fi

    if (( orig_is_link == 1 && orig_exists == 1 && norm_is_dir == 1 && norm_is_link == 0 )); then
        local orig_target norm_target
        orig_target="$(readlink -f "$OPT_ORIG" 2>/dev/null || true)"
        norm_target="$(readlink -f "$OPT_NORM" 2>/dev/null || true)"
        if [[ -n "$orig_target" && "$orig_target" == "$norm_target" ]]; then
            FS_STATE="already_normalized"
            FS_DETAIL="'${OPT_NORM}' is the real directory and '${OPT_ORIG}' symlinks to it."
            return 0
        fi
        FS_STATE="unexpected"
        FS_DETAIL="'${OPT_ORIG}' is a symlink pointing to '${orig_target}' instead of '${OPT_NORM}'."
        return 1
    fi

    if (( orig_is_dir == 1 && orig_is_link == 0 && norm_exists == 0 && norm_is_link == 0 )); then
        FS_STATE="original_only"
        FS_DETAIL="Only original directory '${OPT_ORIG}' exists."
        return 0
    fi

    if (( norm_is_dir == 1 && norm_is_link == 0 && orig_exists == 0 && orig_is_link == 0 )); then
        FS_STATE="normalized_only"
        FS_DETAIL="Only normalized directory '${OPT_NORM}' exists (no symlink at '${OPT_ORIG}')."
        return 0
    fi

    if (( norm_is_link == 1 )); then
        FS_STATE="unexpected"
        FS_DETAIL="'${OPT_NORM}' is unexpectedly a symbolic link."
        return 1
    fi

    FS_STATE="unexpected"
    FS_DETAIL="Unexpected filesystem layout at '${OPT_ORIG}' and '${OPT_NORM}'."
    return 1
}

print_fs_remediation() {
    log_error "Unsafe installation directory state (${FS_STATE}): ${FS_DETAIL}"
    cat >&2 <<EOF
No changes were made. Please inspect both paths manually before retrying:
  ls -la "${OPT_ORIG}" "${OPT_NORM}"
Expected safe layouts:
  - '${OPT_NORM}' (real directory) with symlink '${OPT_ORIG}' -> '${OPT_NORM}'
  - '${OPT_ORIG}' (real directory) only (will be migrated only if vendor .deb uses it)
  - '${OPT_NORM}' (real directory) only (only allowed if vendor .deb uses it directly)
EOF
}

# ---------------------------------------------------------------------------
# Download & .deb Package Validation
# ---------------------------------------------------------------------------
download_and_validate_deb() {
    ensure_temp_dir
    local deb_file="${TEMP_DIR}/${EXPECTED_PKG}.deb"
    local effective_url

    log_info "Downloading package from: ${RESOLVED_URL}"
    if ! effective_url="$("$CURL_BIN" -fL \
        --proto '=https' \
        --proto-redir '=https' \
        --tlsv1.2 \
        --connect-timeout 15 \
        --max-time 900 \
        --retry 3 \
        --retry-delay 2 \
        --progress-bar \
        -o "$deb_file" \
        -w '%{url_effective}' \
        "$RESOLVED_URL")"; then
        log_error "Package download failed."
        exit 1
    fi

    if ! validate_url "$effective_url" 1; then
        log_error "Final download URL rejected after redirect: ${effective_url}"
        exit 1
    fi

    if [[ ! -s "$deb_file" ]]; then
        log_error "Downloaded file is empty or missing."
        exit 1
    fi

    local actual_size
    actual_size="$(stat -c%s "$deb_file")"
    if [[ -n "$EXPECTED_CONTENT_LENGTH" && "$EXPECTED_CONTENT_LENGTH" -gt 0 ]]; then
        if [[ "$actual_size" != "$EXPECTED_CONTENT_LENGTH" ]]; then
            log_error "Download size mismatch: expected ${EXPECTED_CONTENT_LENGTH} bytes, got ${actual_size} bytes."
            exit 1
        fi
        log_info "Verified download size: ${actual_size} bytes."
    else
        log_info "Downloaded size: ${actual_size} bytes (server did not report Content-Length)."
    fi

    # Checksum verification
    if [[ -n "$API_SHA256" ]]; then
        local actual_sha256
        actual_sha256="$(sha256sum "$deb_file" | awk '{print $1}')"
        if [[ "${actual_sha256,,}" != "${API_SHA256,,}" ]]; then
            log_error "SHA-256 verification failed! Expected ${API_SHA256}, got ${actual_sha256}."
            exit 1
        fi
        log_info "SHA-256 verified against vendor API metadata."
    else
        log_warn "Vendor API did not provide a sha256hash or GPG signature."
        log_warn "Cryptographic authenticity cannot be verified from API metadata alone."
        if [[ -n "$CDN_MD5" ]]; then
            local actual_md5
            actual_md5="$(md5sum "$deb_file" | awk '{print $1}')"
            if [[ "${actual_md5,,}" != "${CDN_MD5,,}" ]]; then
                log_error "Transport integrity check failed (x-cos-meta-md5 mismatch): expected ${CDN_MD5}, got ${actual_md5}."
                exit 1
            fi
            log_info "Transport MD5 matches CDN x-cos-meta-md5 (corruption check only, NOT cryptographic authenticity)."
        else
            local local_sha256
            local_sha256="$(sha256sum "$deb_file" | awk '{print $1}')"
            log_info "Locally computed SHA-256 (for logging only, NOT vendor-verified): ${local_sha256}"
        fi
    fi

    # dpkg-deb metadata validation
    local pkg_name pkg_arch pkg_ver
    pkg_name="$("$DPKG_DEB_BIN" -f "$deb_file" Package 2>/dev/null || true)"
    pkg_arch="$("$DPKG_DEB_BIN" -f "$deb_file" Architecture 2>/dev/null || true)"
    pkg_ver="$("$DPKG_DEB_BIN" -f "$deb_file" Version 2>/dev/null || true)"

    if [[ "$pkg_name" != "$EXPECTED_PKG" ]]; then
        log_error "Package name mismatch: expected '${EXPECTED_PKG}', got '${pkg_name}'."
        exit 1
    fi

    if [[ "$pkg_arch" != "$EXPECTED_ARCH" ]]; then
        log_error "Package architecture mismatch: expected '${EXPECTED_ARCH}', got '${pkg_arch}'."
        exit 1
    fi

    if [[ "$pkg_ver" != "$API_VERSION" && "$pkg_ver" != "$COMPARE_TARGET" ]]; then
        log_error "Package version mismatch: got '${pkg_ver}', expected '${API_VERSION}' (or base '${COMPARE_TARGET}')."
        exit 1
    fi

    log_info "Package metadata validated: ${pkg_name} ${pkg_ver} (${pkg_arch})."

    # Inspect archive install prefix
    local contents
    if ! contents="$("$DPKG_DEB_BIN" -c "$deb_file" 2>/dev/null)"; then
        log_error "Failed to inspect .deb archive contents with dpkg-deb -c."
        exit 1
    fi

    if printf '%s\n' "$contents" | grep -qE "(\./|/)opt/WorkBuddy AI/"; then
        DEB_USES_SPACE_PATH=1
        log_info "Package installs under '/opt/WorkBuddy AI/'."
    elif printf '%s\n' "$contents" | grep -qE "(\./|/)opt/WorkBuddyAI/"; then
        DEB_USES_SPACE_PATH=0
        log_info "Package installs directly under '/opt/WorkBuddyAI/' (no path migration required)."
    else
        log_warn "Could not detect '/opt/WorkBuddy AI/' or '/opt/WorkBuddyAI/' in package contents; proceeding cautiously."
        DEB_USES_SPACE_PATH=0
    fi

    if [[ "$FS_STATE" == "normalized_only" && "$DEB_USES_SPACE_PATH" == "1" ]]; then
        log_error "Unsafe state: only '${OPT_NORM}' exists (no symlink at '${OPT_ORIG}'),"
        log_error "but the downloaded package still installs to '${OPT_ORIG}'."
        log_error "Refusing to proceed because dpkg would create a second directory."
        exit 1
    fi

    DOWNLOADED_DEB="$deb_file"
}

# ---------------------------------------------------------------------------
# Privileged Helpers (called ONLY inside perform_upgrade)
# ---------------------------------------------------------------------------
needs_suid_sandbox() {
    if [[ -r "$APPARMOR_USERNS_SYSCTL" ]]; then
        local val
        val="$(cat "$APPARMOR_USERNS_SYSCTL" 2>/dev/null || true)"
        if [[ "$val" == "1" ]]; then
            return 0
        fi
    fi

    if ! "$UNSHARE_BIN" --user true >/dev/null 2>&1; then
        return 0
    fi

    if [[ "$SANDBOX_WAS_SUID" == "1" ]]; then
        return 0
    fi

    return 1
}

desktop_file_needs_repair() {
    local active_dir="$1"
    [[ -f "$DESKTOP_FILE" ]] || return 0
    grep -Fxq "Exec=${active_dir}/workbuddyai %U" "$DESKTOP_FILE" || return 0
    grep -Fxq "TryExec=${active_dir}/workbuddyai" "$DESKTOP_FILE" || return 0
    grep -Fxq "StartupWMClass=WorkBuddy AI" "$DESKTOP_FILE" || return 0
    grep -Fxq "Icon=workbuddyai" "$DESKTOP_FILE" || return 0
    grep -Fxq "MimeType=x-scheme-handler/workbuddy-ai;" "$DESKTOP_FILE" || return 0
    return 1
}

print_recovery_guidance() {
    cat >&2 <<EOF

[RECOVERY] The update did not complete cleanly. No automatic rollback was performed.
Recommended manual recovery steps:
  1. Inspect package state:
       dpkg -s ${EXPECTED_PKG}
       ls -la "${OPT_ORIG}" "${OPT_NORM}"
  2. If apt/dpkg was interrupted:
       sudo dpkg --configure -a
       sudo ${APT_GET_BIN} install -f
  3. Verify sandbox and launcher after package state is healthy:
       ls -la "${OPT_NORM}/chrome-sandbox"
       cat "${DESKTOP_FILE}"
  4. User data in ~/.workbuddy-ai was NOT touched or removed.
EOF
}

perform_upgrade() {
    local deb_file="$1"
    local is_downgrade=0
    local apt_flags=()

    if [[ "$VERSION_RELATION" == "equal" && "$MODE" == "force" ]]; then
        apt_flags+=("--reinstall")
    elif [[ "$VERSION_RELATION" == "newer" && "$MODE" == "force" ]]; then
        is_downgrade=1
        apt_flags+=("--allow-downgrades")
    fi

    if [[ -e "${OPT_NORM}/chrome-sandbox" && ! -L "${OPT_NORM}/chrome-sandbox" ]]; then
        local mode_bits
        mode_bits="$(stat -c '%a' "${OPT_NORM}/chrome-sandbox" 2>/dev/null || true)"
        [[ "$mode_bits" == "4755" ]] && SANDBOX_WAS_SUID=1
    elif [[ -e "${OPT_ORIG}/chrome-sandbox" && ! -L "${OPT_ORIG}/chrome-sandbox" ]]; then
        local mode_bits
        mode_bits="$(stat -c '%a' "${OPT_ORIG}/chrome-sandbox" 2>/dev/null || true)"
        [[ "$mode_bits" == "4755" ]] && SANDBOX_WAS_SUID=1
    fi

    log_info "Installing ${EXPECTED_PKG} via ${APT_GET_BIN} (sudo required)..."
    if ! "$SUDO_BIN" "$APT_GET_BIN" install -y "${apt_flags[@]}" "$deb_file"; then
        log_error "apt-get installation failed."
        print_recovery_guidance
        exit 1
    fi

    # Conditional path normalization
    if [[ "$DEB_USES_SPACE_PATH" == "1" ]]; then
        if [[ -d "$OPT_ORIG" && ! -L "$OPT_ORIG" && ! -e "$OPT_NORM" && ! -L "$OPT_NORM" ]]; then
            log_info "Normalizing installation directory: '${OPT_ORIG}' -> '${OPT_NORM}'..."
            if ! "$SUDO_BIN" mv -- "$OPT_ORIG" "$OPT_NORM" || ! "$SUDO_BIN" ln -s -- "$OPT_NORM" "$OPT_ORIG"; then
                log_error "Failed to normalize installation directory."
                print_recovery_guidance
                exit 1
            fi
        fi
    fi

    local active_dir=""
    if [[ -d "$OPT_NORM" && ! -L "$OPT_NORM" ]]; then
        active_dir="$OPT_NORM"
    elif [[ -d "$OPT_ORIG" && ! -L "$OPT_ORIG" ]]; then
        active_dir="$OPT_ORIG"
    else
        log_error "Active installation directory not found after install."
        print_recovery_guidance
        exit 1
    fi

    # Electron chrome-sandbox verification
    local sandbox_path="${active_dir}/chrome-sandbox"
    if [[ -L "$sandbox_path" ]]; then
        log_error "Refusing to modify '${sandbox_path}': unexpected symbolic link."
        print_recovery_guidance
        exit 1
    elif [[ -f "$sandbox_path" ]]; then
        if needs_suid_sandbox; then
            local sb_owner sb_mode
            sb_owner="$(stat -c '%U:%G' "$sandbox_path" 2>/dev/null || true)"
            sb_mode="$(stat -c '%a' "$sandbox_path" 2>/dev/null || true)"
            if [[ "$sb_owner" != "root:root" || "$sb_mode" != "4755" ]]; then
                log_info "Applying SUID permissions (root:root, 4755) to ${sandbox_path}..."
                if ! "$SUDO_BIN" chown root:root "$sandbox_path" || ! "$SUDO_BIN" chmod 4755 "$sandbox_path"; then
                    log_error "Failed to configure chrome-sandbox permissions."
                    print_recovery_guidance
                    exit 1
                fi
            else
                log_info "chrome-sandbox already has root:root 4755."
            fi
        else
            log_info "Unprivileged user namespaces available; leaving chrome-sandbox permissions as packaged."
        fi
    else
        log_warn "chrome-sandbox not found at '${sandbox_path}'."
    fi

    # CLI wrappers (preserve if already valid)
    local expected_wrapper="#!/usr/bin/env bash
exec \"${active_dir}/workbuddyai\" \"\$@\""
    local need_wrapper=0
    if [[ ! -x "$WRAPPER_BIN" ]]; then
        need_wrapper=1
    elif ! grep -Fq "${active_dir}/workbuddyai" "$WRAPPER_BIN"; then
        need_wrapper=1
    fi
    if [[ "$need_wrapper" == "1" ]]; then
        log_info "Updating CLI wrapper at ${WRAPPER_BIN}..."
        printf '%s\n' "$expected_wrapper" | "$SUDO_BIN" tee "$WRAPPER_BIN" >/dev/null
        "$SUDO_BIN" chmod 755 "$WRAPPER_BIN"
    fi
    if [[ ! -L "$WRAPPER_ALIAS" || "$(readlink "$WRAPPER_ALIAS" 2>/dev/null || true)" != "$WRAPPER_BIN" ]]; then
        log_info "Updating CLI alias ${WRAPPER_ALIAS} -> ${WRAPPER_BIN}..."
        "$SUDO_BIN" ln -sfn -- "$WRAPPER_BIN" "$WRAPPER_ALIAS"
    fi

    # Desktop launcher (repair only when needed)
    local caches_dirty=0
    if desktop_file_needs_repair "$active_dir"; then
        log_info "Repairing desktop entry at ${DESKTOP_FILE}..."
        "$SUDO_BIN" tee "$DESKTOP_FILE" >/dev/null <<EOF
[Desktop Entry]
Name=WorkBuddy AI
Exec=${active_dir}/workbuddyai %U
TryExec=${active_dir}/workbuddyai
Terminal=false
Type=Application
Icon=workbuddyai
StartupWMClass=WorkBuddy AI
Comment=WorkBuddy Desktop - AI Agent Desktop Application
MimeType=x-scheme-handler/workbuddy-ai;
Categories=Development;
EOF
        caches_dirty=1
    else
        log_info "Desktop entry at ${DESKTOP_FILE} is already configured properly."
    fi

    if [[ -f "$ICON_SRC" && ! -f "$ICON_PIXMAP" ]]; then
        log_info "Installing icon pixmap at ${ICON_PIXMAP}..."
        "$SUDO_BIN" cp -- "$ICON_SRC" "$ICON_PIXMAP"
        caches_dirty=1
    fi

    if [[ "$caches_dirty" == "1" ]]; then
        if command -v gtk-update-icon-cache >/dev/null 2>&1 && [[ -d "$ICON_CACHE_DIR" ]]; then
            "$SUDO_BIN" gtk-update-icon-cache -f "$ICON_CACHE_DIR" >/dev/null 2>&1 || true
        fi
        if command -v update-desktop-database >/dev/null 2>&1 && [[ -d "$DESKTOP_CACHE_DIR" ]]; then
            "$SUDO_BIN" update-desktop-database "$DESKTOP_CACHE_DIR" >/dev/null 2>&1 || true
        fi
        if command -v update-mime-database >/dev/null 2>&1 && [[ -d "$MIME_CACHE_DIR" ]]; then
            "$SUDO_BIN" update-mime-database "$MIME_CACHE_DIR" >/dev/null 2>&1 || true
        fi
    fi

    if [[ "$is_downgrade" == "1" ]]; then
        log_info "Downgrade completed to API release ${API_VERSION}."
    else
        log_info "WorkBuddy AI update completed successfully."
    fi
}

# ---------------------------------------------------------------------------
# Summary & Dry-Run Output
# ---------------------------------------------------------------------------
print_status_summary() {
    log_info "Installed version : ${INSTALLED_VERSION} (${INSTALLED_ARCH})"
    log_info "Available version : ${API_VERSION}"
    if [[ "$VERSION_TRUNCATED_NOTE" == "1" ]]; then
        log_info "Version note      : Compared dpkg base '${INSTALLED_VERSION}' vs API base '${COMPARE_TARGET}' (full API build: '${API_VERSION}')."
    fi
    log_info "Resolved URL      : ${RESOLVED_URL}"
    if [[ "$URL_NORMALIZED" == "1" ]]; then
        log_info "URL normalized    : yes (rewrote linux-x64-deb -> linux-x64)"
    else
        log_info "URL normalized    : no (used raw API URL)"
    fi
    if [[ -n "$EXPECTED_CONTENT_LENGTH" ]]; then
        log_info "Content-Length    : ${EXPECTED_CONTENT_LENGTH} bytes"
    fi
    if [[ -n "$API_SHA256" ]]; then
        log_info "Vendor SHA-256    : ${API_SHA256}"
    else
        log_warn "Vendor SHA-256    : unavailable (no sha256hash or GPG signature in API response)"
    fi
    log_info "Filesystem state  : ${FS_STATE} (${FS_DETAIL})"
    if [[ ${#RUNNING_PROCS[@]} -gt 0 ]]; then
        log_warn "Running processes : ${#RUNNING_PROCS[@]} detected"
    else
        log_info "Running processes : none detected"
    fi
}

print_dry_run_plan() {
    printf '\n[DRY-RUN] Planned actions (no download of .deb and no system changes):\n'
    case "$VERSION_RELATION" in
        older)
            printf '  1. Download .deb from %s into private temp directory\n' "$RESOLVED_URL"
            printf '  2. Validate size, checksum (if available), and dpkg-deb metadata\n'
            printf '  3. Require WorkBuddy AI processes to be stopped\n'
            printf '  4. Prompt for confirmation, then run: sudo %s install -y <deb>\n' "$APT_GET_BIN"
            ;;
        equal)
            if [[ "$MODE" == "force" ]]; then
                printf '  1. Reinstall API release %s after confirmation\n' "$API_VERSION"
            else
                printf '  - No update needed (installed %s matches API base %s).\n' "$INSTALLED_VERSION" "$COMPARE_TARGET"
                printf '  - Use --force to reinstall the API build.\n'
            fi
            ;;
        newer)
            printf '  - Installed version (%s) is NEWER than API base (%s).\n' "$INSTALLED_VERSION" "$COMPARE_TARGET"
            printf '  - Default mode refuses downgrade; --force requires explicit DOWNGRADE confirmation.\n'
            ;;
    esac
    if [[ "$FS_STATE" == "original_only" ]]; then
        printf '  5. Migrate %s -> %s and symlink back if .deb uses space path\n' "$OPT_ORIG" "$OPT_NORM"
    elif [[ "$FS_STATE" == "already_normalized" ]]; then
        printf '  5. Keep existing %s -> %s symlink layout\n' "$OPT_ORIG" "$OPT_NORM"
    elif [[ "$FS_STATE" == "normalized_only" ]]; then
        printf '  5. Verify .deb installs directly to %s (fail safely otherwise)\n' "$OPT_NORM"
    fi
    printf '  6. Verify chrome-sandbox permissions (no --no-sandbox)\n'
    printf '  7. Preserve/repair CLI wrappers, %s, icon pixmap, and caches if needed\n' "$DESKTOP_FILE"
    printf '  8. Clean up temporary directory; leave ~/.workbuddy-ai untouched\n'
}

confirm_action() {
    local prompt="$1"
    local expected="${2:-y}"
    local reply=""

    read -r -p "$prompt" reply || {
        log_error "No confirmation received (stdin closed). Aborting."
        return 1
    }

    if [[ "$expected" == "DOWNGRADE" ]]; then
        [[ "$reply" == "DOWNGRADE" ]]
    else
        [[ "$reply" == "y" || "$reply" == "Y" || "$reply" == "yes" || "$reply" == "YES" ]]
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"

    if [[ "$MODE" == "help" ]]; then
        usage
        exit 0
    fi

    if [[ "$MODE" == "version" ]]; then
        if get_installed_version; then
            printf '%s %s\n' "$EXPECTED_PKG" "$INSTALLED_VERSION"
            exit 0
        else
            log_error "Package '${EXPECTED_PKG}' is not installed."
            exit 1
        fi
    fi

    check_prerequisites
    acquire_lock

    if ! get_installed_version; then
        log_error "Package '${EXPECTED_PKG}' is not installed."
        log_error "Install it first using the guide: tutorial-install-workbuddy-ubuntu-en.md"
        exit 1
    fi

    fetch_release_metadata
    compare_versions
    resolve_download_url
    audit_install_paths || true
    detect_running_processes

    print_status_summary

    if [[ "$MODE" == "check" ]]; then
        case "$VERSION_RELATION" in
            older)
                log_info "Status: Update available (${INSTALLED_VERSION} -> ${API_VERSION})."
                ;;
            equal)
                log_info "Status: Up to date."
                if [[ "$VERSION_TRUNCATED_NOTE" == "1" ]]; then
                    log_info "Note: Run '${SCRIPT_NAME} --force' if you intentionally want to reinstall API build ${API_VERSION}."
                fi
                ;;
            newer)
                log_warn "Status: Installed version (${INSTALLED_VERSION}) is newer than API version (${API_VERSION}). Downgrade blocked."
                ;;
        esac
        if [[ "$FS_STATE" != "already_normalized" && "$FS_STATE" != "original_only" && "$FS_STATE" != "normalized_only" ]]; then
            log_warn "Filesystem warning: ${FS_DETAIL}"
        fi
        exit 0
    fi

    if [[ "$MODE" == "dry-run" ]]; then
        if [[ "$FS_STATE" != "already_normalized" && "$FS_STATE" != "original_only" && "$FS_STATE" != "normalized_only" ]]; then
            print_fs_remediation
            exit 1
        fi
        print_dry_run_plan
        exit 0
    fi

    # Mutating modes: update / force
    if [[ "$FS_STATE" != "already_normalized" && "$FS_STATE" != "original_only" && "$FS_STATE" != "normalized_only" ]]; then
        print_fs_remediation
        exit 1
    fi

    if [[ "$VERSION_RELATION" == "equal" && "$MODE" == "update" ]]; then
        log_info "WorkBuddy AI is already up to date (${INSTALLED_VERSION})."
        if [[ "$VERSION_TRUNCATED_NOTE" == "1" ]]; then
            log_info "Use '${SCRIPT_NAME} --force' only if you want to reinstall API build ${API_VERSION}."
        fi
        exit 0
    fi

    if [[ "$VERSION_RELATION" == "newer" ]]; then
        if [[ "$MODE" == "update" ]]; then
            log_error "Installed version (${INSTALLED_VERSION}) is newer than API version (${API_VERSION})."
            log_error "Refusing unintended downgrade. To downgrade intentionally, run '${SCRIPT_NAME} --force'."
            exit 3
        fi
        log_warn "WARNING: Installing ${API_VERSION} over ${INSTALLED_VERSION} is a DOWNGRADE!"
        if ! confirm_action "Type exact word 'DOWNGRADE' to authorize downgrading WorkBuddy AI: " "DOWNGRADE"; then
            log_info "Downgrade cancelled."
            exit 3
        fi
    fi

    if [[ ${#RUNNING_PROCS[@]} -gt 0 ]]; then
        log_error "WorkBuddy AI is currently running. Please quit it before updating (tray -> Quit):"
        local proc
        for proc in "${RUNNING_PROCS[@]}"; do
            printf '  - %s\n' "$proc" >&2
        done
        exit 4
    fi

    local action_label="update"
    if [[ "$VERSION_RELATION" == "equal" && "$MODE" == "force" ]]; then
        action_label="reinstall"
    elif [[ "$VERSION_RELATION" == "newer" && "$MODE" == "force" ]]; then
        action_label="downgrade"
    fi

    if ! confirm_action "Proceed to download and ${action_label} ${EXPECTED_PKG} (${INSTALLED_VERSION} -> ${API_VERSION})? [y/N]: " "y"; then
        log_info "Operation cancelled by user."
        exit 0
    fi

    download_and_validate_deb
    perform_upgrade "$DOWNLOADED_DEB"
}

main "$@"
