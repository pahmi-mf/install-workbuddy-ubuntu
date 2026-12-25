#!/usr/bin/env bash
# Non-destructive automated test suite for scripts/update-workbuddy.sh
# Runs strictly inside an isolated temporary directory with mocked curl,
# dpkg-query, apt-get, sudo, and procfs fixtures. Never invokes real sudo.

set -euo pipefail
IFS=$'\n\t'

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/scripts/update-workbuddy.sh"

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/test-update-workbuddy.XXXXXX")"
trap 'rm -rf -- "$TEST_ROOT"' EXIT

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '[PASS] %s\n' "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '[FAIL] %s\n' "$1" >&2
    if [[ -n "${2:-}" ]]; then
        printf '       %s\n' "$2" >&2
    fi
}

skip() {
    SKIP_COUNT=$((SKIP_COUNT + 1))
    printf '[SKIP] %s\n' "$1"
}

# ---------------------------------------------------------------------------
# Helpers: build tiny real .deb packages and mock binaries in TEST_ROOT
# ---------------------------------------------------------------------------
build_deb() {
    local out_deb="$1"
    local pkg_name="$2"
    local pkg_ver="$3"
    local pkg_arch="$4"
    local install_dir_name="$5"

    local stage
    stage="$(mktemp -d "${TEST_ROOT}/debstage.XXXXXX")"
    mkdir -p "${stage}/DEBIAN" "${stage}/opt/${install_dir_name}"
    cat > "${stage}/DEBIAN/control" <<EOF
Package: ${pkg_name}
Version: ${pkg_ver}
Architecture: ${pkg_arch}
Maintainer: Test <test@example.invalid>
Description: Mock WorkBuddy AI package for updater tests
EOF
    printf '#!/usr/bin/env bash\nexit 0\n' > "${stage}/opt/${install_dir_name}/workbuddyai"
    chmod 755 "${stage}/opt/${install_dir_name}/workbuddyai"
    printf 'mock-sandbox' > "${stage}/opt/${install_dir_name}/chrome-sandbox"
    chmod 755 "${stage}/opt/${install_dir_name}/chrome-sandbox"
    dpkg-deb --build --root-owner-group "$stage" "$out_deb" >/dev/null
    rm -rf -- "$stage"
}

MOCK_BIN="${TEST_ROOT}/bin"
mkdir -p "$MOCK_BIN"

cat > "${MOCK_BIN}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

out_file=""
write_fmt=""
is_head=0
url=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -I|--head) is_head=1 ;;
        -o) out_file="$2"; shift ;;
        -w) write_fmt="$2"; shift ;;
        --proto|--proto-redir|--connect-timeout|--max-time|--retry|--retry-delay) shift ;;
        -*) ;;
        *) url="$1" ;;
    esac
    shift
done

if [[ -n "${MOCK_CURL_FAIL_RC:-}" ]]; then
    exit "$MOCK_CURL_FAIL_RC"
fi

# API request
if [[ "$url" == *"/v2/update"* ]]; then
    printf '%s' "${MOCK_API_JSON}"
    exit 0
fi

# HEAD request
if [[ "$is_head" -eq 1 ]]; then
    eff="${MOCK_HEAD_EFFECTIVE_URL:-$url}"
    status="${MOCK_HEAD_STATUS:-200}"
    if [[ -n "${MOCK_HEAD_RAW_STATUS:-}" && "$url" == *"/linux-x64-deb/"* ]]; then
        status="$MOCK_HEAD_RAW_STATUS"
    elif [[ -n "${MOCK_HEAD_NORM_STATUS:-}" && "$url" == *"/linux-x64/"* ]]; then
        status="$MOCK_HEAD_NORM_STATUS"
    fi

    cl=""
    md5=""
    if [[ -n "${MOCK_DEB_FILE:-}" && -f "${MOCK_DEB_FILE}" && "$status" == "200" ]]; then
        cl="$(stat -c%s "${MOCK_DEB_FILE}")"
        md5="$(md5sum "${MOCK_DEB_FILE}" | awk '{print $1}')"
    fi
    if [[ -n "${MOCK_HEAD_CONTENT_LENGTH:-}" ]]; then
        cl="$MOCK_HEAD_CONTENT_LENGTH"
    fi
    if [[ -n "${MOCK_HEAD_MD5:-}" ]]; then
        md5="$MOCK_HEAD_MD5"
    fi

    {
        printf 'HTTP/2 %s\r\n' "$status"
        printf 'content-type: application/x-debian-package\r\n'
        [[ -n "$cl" ]] && printf 'content-length: %s\r\n' "$cl"
        [[ -n "$md5" ]] && printf 'x-cos-meta-md5: %s\r\n' "$md5"
        printf '\r\n'
    } > "$out_file"

    if [[ -n "$write_fmt" ]]; then
        printf '%s\t%s' "$status" "$eff"
    fi
    exit 0
fi

# Download request
if [[ -n "$out_file" ]]; then
    eff="${MOCK_DL_EFFECTIVE_URL:-$url}"
    if [[ -n "${MOCK_DEB_FILE:-}" && -f "${MOCK_DEB_FILE}" ]]; then
        cp -- "${MOCK_DEB_FILE}" "$out_file"
    else
        printf 'not-a-deb' > "$out_file"
    fi
    if [[ -n "$write_fmt" ]]; then
        printf '%s' "$eff"
    fi
    exit 0
fi
EOF
chmod 755 "${MOCK_BIN}/curl"

cat > "${MOCK_BIN}/dpkg-query" <<'EOF'
#!/usr/bin/env bash
if [[ "${MOCK_INSTALLED:-1}" == "0" ]]; then
    exit 1
fi
printf 'install ok installed\t%s\t%s\n' "${MOCK_INSTALLED_VER:-5.5.2}" "${MOCK_INSTALLED_ARCH:-amd64}"
EOF
chmod 755 "${MOCK_BIN}/dpkg-query"

cat > "${MOCK_BIN}/sudo" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_SUDO_LOG}"
if [[ "${1:-}" == *"apt-get" ]]; then
    exit 0
fi
"$@"
EOF
chmod 755 "${MOCK_BIN}/sudo"

cat > "${MOCK_BIN}/apt-get" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 755 "${MOCK_BIN}/apt-get"

cat > "${MOCK_BIN}/unshare" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod 755 "${MOCK_BIN}/unshare"

# Run the updater inside a clean fixture environment
new_fixture() {
    FIX_DIR="$(mktemp -d "${TEST_ROOT}/fix.XXXXXX")"
    FIX_TMP="${FIX_DIR}/tmp"
    FIX_OPT="${FIX_DIR}/opt"
    FIX_PROC="${FIX_DIR}/proc"
    FIX_USR="${FIX_DIR}/usr"
    FIX_SUDO_LOG="${FIX_DIR}/sudo.log"
    mkdir -p "$FIX_TMP" "$FIX_OPT/WorkBuddyAI" "$FIX_PROC" \
             "$FIX_USR/local/bin" "$FIX_USR/share/applications" \
             "$FIX_USR/share/icons/hicolor/256x256/apps" "$FIX_USR/share/pixmaps"
    ln -s "${FIX_OPT}/WorkBuddyAI" "${FIX_OPT}/WorkBuddy AI"
    printf 'mock' > "${FIX_OPT}/WorkBuddyAI/chrome-sandbox"
    chmod 755 "${FIX_OPT}/WorkBuddyAI/chrome-sandbox"
    : > "$FIX_SUDO_LOG"
}

run_updater() {
    local stdin_data="${1:-}"
    shift || true
    set +e
    OUT="$(printf '%s' "$stdin_data" | env \
        TMPDIR="${FIX_TMP}" \
        WORKBUDDY_OPT_ORIG="${FIX_OPT}/WorkBuddy AI" \
        WORKBUDDY_OPT_NORM="${FIX_OPT}/WorkBuddyAI" \
        WORKBUDDY_WRAPPER_BIN="${FIX_USR}/local/bin/workbuddyai" \
        WORKBUDDY_WRAPPER_ALIAS="${FIX_USR}/local/bin/workbuddy" \
        WORKBUDDY_DESKTOP_FILE="${FIX_USR}/share/applications/workbuddyai.desktop" \
        WORKBUDDY_ICON_SRC="${FIX_USR}/share/icons/hicolor/256x256/apps/workbuddyai.png" \
        WORKBUDDY_ICON_PIXMAP="${FIX_USR}/share/pixmaps/workbuddyai.png" \
        WORKBUDDY_LOCK_FILE="${FIX_DIR}/update.lock" \
        WORKBUDDY_PROC_ROOT="${FIX_PROC}" \
        WORKBUDDY_CURL_BIN="${MOCK_BIN}/curl" \
        WORKBUDDY_DPKG_QUERY_BIN="${MOCK_BIN}/dpkg-query" \
        WORKBUDDY_APT_GET_BIN="${MOCK_BIN}/apt-get" \
        WORKBUDDY_SUDO_BIN="${MOCK_BIN}/sudo" \
        WORKBUDDY_UNSHARE_BIN="${MOCK_BIN}/unshare" \
        WORKBUDDY_APPARMOR_USERNS_SYSCTL="${FIX_DIR}/no_sysctl" \
        WORKBUDDY_ICON_CACHE_DIR="${FIX_DIR}/no_icon_cache" \
        WORKBUDDY_DESKTOP_CACHE_DIR="${FIX_DIR}/no_desktop_cache" \
        WORKBUDDY_MIME_CACHE_DIR="${FIX_DIR}/no_mime_cache" \
        MOCK_SUDO_LOG="${FIX_SUDO_LOG}" \
        "$SCRIPT" "$@" 2>&1)"
    RC=$?
    set -e
}

assert_no_temp_left() {
    local label="$1"
    local leftovers
    leftovers="$(find "$FIX_TMP" -maxdepth 1 -name 'update-workbuddy.*' 2>/dev/null || true)"
    if [[ -z "$leftovers" ]]; then
        pass "${label} (temp dir cleaned)"
    else
        fail "${label} (temp dir leaked)" "Leftovers: ${leftovers}"
    fi
}

# Pre-build mock .deb packages
DEB_560="${TEST_ROOT}/workbuddyai-5.6.0.deb"
DEB_552="${TEST_ROOT}/workbuddyai-5.5.2.deb"
DEB_WRONG_PKG="${TEST_ROOT}/wrong-pkg.deb"
DEB_WRONG_ARCH="${TEST_ROOT}/wrong-arch.deb"
DEB_WRONG_VER="${TEST_ROOT}/wrong-ver.deb"
DEB_NORM_PATH="${TEST_ROOT}/workbuddyai-5.6.0-norm.deb"

build_deb "$DEB_560"        "workbuddyai" "5.6.0" "amd64" "WorkBuddy AI"
build_deb "$DEB_552"        "workbuddyai" "5.5.2" "amd64" "WorkBuddy AI"
build_deb "$DEB_WRONG_PKG"  "workbuddy"   "5.6.0" "amd64" "WorkBuddy AI"
build_deb "$DEB_WRONG_ARCH" "workbuddyai" "5.6.0" "arm64" "WorkBuddy AI"
build_deb "$DEB_WRONG_VER"  "workbuddyai" "9.9.9" "amd64" "WorkBuddy AI"
build_deb "$DEB_NORM_PATH"  "workbuddyai" "5.6.0" "amd64" "WorkBuddyAI"

API_JSON_560='{"version":"5.6.0.100","url":"https://download.codebuddy.ai/workbuddy/saas/linux-x64-deb/WorkBuddy-linux-x64-deb-5.6.0.100-abc.deb","productVersion":"5.6.0.100","sha256hash":""}'
API_JSON_552='{"version":"5.5.2.37849279","url":"https://download.codebuddy.ai/workbuddy/saas/linux-x64-deb/WorkBuddy-linux-x64-deb-5.5.2.37849279-910352f0.deb","productVersion":"5.5.2.37849279","sha256hash":""}'
API_JSON_590='{"version":"5.9.0.1","url":"https://download.codebuddy.ai/workbuddy/saas/linux-x64/WorkBuddy-linux-x64-5.9.0.1-abc.deb","productVersion":"5.9.0.1","sha256hash":""}'
API_JSON_5100='{"version":"5.10.0.1","url":"https://download.codebuddy.ai/workbuddy/saas/linux-x64/WorkBuddy-linux-x64-5.10.0.1-abc.deb","productVersion":"5.10.0.1","sha256hash":""}'
API_JSON_4SEG_NEW='{"version":"5.5.2.200","url":"https://download.codebuddy.ai/workbuddy/saas/linux-x64/WorkBuddy-linux-x64-5.5.2.200-abc.deb","productVersion":"5.5.2.200","sha256hash":""}'

# ---------------------------------------------------------------------------
# 1. Syntax check & ShellCheck
# ---------------------------------------------------------------------------
if bash -n "$SCRIPT" && bash -n "${BASH_SOURCE[0]}"; then
    pass "bash -n syntax check"
else
    fail "bash -n syntax check"
fi

if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck "$SCRIPT"; then
        pass "shellcheck"
    else
        fail "shellcheck"
    fi
else
    skip "shellcheck (not installed)"
fi

# ---------------------------------------------------------------------------
# 2. Argument parsing
# ---------------------------------------------------------------------------
new_fixture
run_updater "" --help
[[ "$RC" -eq 0 && "$OUT" == *"Usage: update-workbuddy"* ]] && pass "--help prints usage" || fail "--help" "$OUT"

run_updater "" -h
[[ "$RC" -eq 0 && "$OUT" == *"--dry-run"* ]] && pass "-h prints usage" || fail "-h" "$OUT"

run_updater "" --unknown-flag
[[ "$RC" -eq 2 && "$OUT" == *"Unknown argument"* ]] && pass "unknown flag exits 2" || fail "unknown flag" "RC=$RC $OUT"

run_updater "" extra-arg
[[ "$RC" -eq 2 && "$OUT" == *"Unknown argument"* ]] && pass "positional arg exits 2" || fail "positional arg" "RC=$RC $OUT"

run_updater "" --check --force
[[ "$RC" -eq 2 && "$OUT" == *"Conflicting options"* ]] && pass "conflicting flags exit 2" || fail "conflicting flags" "RC=$RC $OUT"

# ---------------------------------------------------------------------------
# 3. Missing application handling
# ---------------------------------------------------------------------------
new_fixture
MOCK_INSTALLED=0 run_updater "" --version
[[ "$RC" -eq 1 && "$OUT" == *"not installed"* ]] && pass "missing app --version exits 1" || fail "missing app --version" "RC=$RC $OUT"

MOCK_INSTALLED=0 MOCK_API_JSON="$API_JSON_560" run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"not installed"* ]] && pass "missing app --check exits 1" || fail "missing app --check" "RC=$RC $OUT"

MOCK_INSTALLED=0 MOCK_API_JSON="$API_JSON_560" run_updater "" --dry-run
[[ "$RC" -eq 1 && "$OUT" == *"not installed"* ]] && pass "missing app --dry-run exits 1" || fail "missing app --dry-run" "RC=$RC $OUT"

# ---------------------------------------------------------------------------
# 4. Version comparison
# ---------------------------------------------------------------------------
new_fixture
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_552" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_552" \
    run_updater "" --check
[[ "$RC" -eq 0 && "$OUT" == *"Up to date"* ]] && pass "3-seg 5.5.2 == 4-seg 5.5.2.37849279" || fail "3-vs-4 equal" "RC=$RC $OUT"
assert_no_temp_left "3-vs-4 equal"

MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater "" --check
[[ "$RC" -eq 0 && "$OUT" == *"Update available"* && "$OUT" == *"URL normalized    : yes"* ]] \
    && pass "5.5.2 < 5.6.0.100 & CDN normalization on 404" || fail "update available + norm" "RC=$RC $OUT"

MOCK_INSTALLED_VER="5.9.0" MOCK_API_JSON="$API_JSON_5100" MOCK_HEAD_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater "" --check
[[ "$RC" -eq 0 && "$OUT" == *"Update available"* && "$OUT" == *"URL normalized    : no"* ]] \
    && pass "non-lexical 5.9.0 < 5.10.0.1 & raw URL 200 kept" || fail "non-lexical version" "RC=$RC $OUT"

MOCK_INSTALLED_VER="5.5.2.100" MOCK_API_JSON="$API_JSON_4SEG_NEW" MOCK_HEAD_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater "" --check
[[ "$RC" -eq 0 && "$OUT" == *"Update available"* ]] \
    && pass "4-seg 5.5.2.100 < 5.5.2.200" || fail "4-seg compare" "RC=$RC $OUT"

MOCK_INSTALLED_VER="5.7.0" MOCK_API_JSON="$API_JSON_552" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_552" \
    run_updater ""
[[ "$RC" -eq 3 && "$OUT" == *"Refusing unintended downgrade"* ]] \
    && pass "installed > API refused in default mode (exit 3)" || fail "downgrade refused" "RC=$RC $OUT"

MOCK_INSTALLED_VER="5.7.0" MOCK_API_JSON="$API_JSON_552" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_552" \
    run_updater $'y\n' --force
[[ "$RC" -eq 3 && "$OUT" == *"Downgrade cancelled"* ]] \
    && pass "--force downgrade rejected without exact DOWNGRADE" || fail "--force downgrade guard" "RC=$RC $OUT"

MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_552" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_552" \
    run_updater ""
[[ "$RC" -eq 0 && "$OUT" == *"already up to date"* && ! -s "$FIX_SUDO_LOG" ]] \
    && pass "default mode equal version exits 0 without sudo" || fail "default equal" "RC=$RC $OUT"

# ---------------------------------------------------------------------------
# 5. API JSON, network failures, and URL validation
# ---------------------------------------------------------------------------
new_fixture
MOCK_API_JSON='{not-json' run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"Invalid JSON"* ]] && pass "malformed JSON rejected" || fail "malformed JSON" "RC=$RC $OUT"

MOCK_API_JSON='[{"version":"5.6.0"}]' run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"JSON object"* ]] && pass "JSON array rejected" || fail "JSON array" "RC=$RC $OUT"

MOCK_API_JSON='{"url":"https://download.codebuddy.ai/workbuddy/saas/linux-x64/WorkBuddy-linux-x64-5.6.0.deb"}' run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"missing non-empty 'version'"* ]] && pass "missing version field rejected" || fail "missing version" "RC=$RC $OUT"

MOCK_API_JSON='{"version":"5.6.0"}' run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"missing non-empty 'url'"* ]] && pass "missing url field rejected" || fail "missing url" "RC=$RC $OUT"

MOCK_CURL_FAIL_RC=6 MOCK_API_JSON="$API_JSON_560" run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"Failed to fetch update metadata"* ]] && pass "network failure handled" || fail "network failure" "RC=$RC $OUT"

MOCK_API_JSON='{"version":"5.6.0","url":"http://download.codebuddy.ai/workbuddy/saas/linux-x64/WorkBuddy-linux-x64-5.6.0.deb"}' run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"https://"* ]] && pass "http:// URL rejected" || fail "http:// rejected" "RC=$RC $OUT"

MOCK_API_JSON='{"version":"5.6.0","url":"https://evil.example.com/workbuddy/WorkBuddy-linux-x64-5.6.0.deb"}' run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"Untrusted URL host"* ]] && pass "untrusted domain rejected" || fail "untrusted domain" "RC=$RC $OUT"

MOCK_API_JSON='{"version":"5.6.0","url":"https://download.codebuddy.ai/workbuddy/../secret/WorkBuddy-linux-x64-5.6.0.deb"}' run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"traversal"* ]] && pass "path traversal URL rejected" || fail "path traversal" "RC=$RC $OUT"

MOCK_API_JSON="$API_JSON_590" MOCK_HEAD_STATUS=200 MOCK_HEAD_EFFECTIVE_URL="https://evil.example.com/WorkBuddy-linux-x64-5.9.0.1.deb" run_updater "" --check
[[ "$RC" -eq 1 && "$OUT" == *"Redirect destination rejected"* ]] && pass "redirect to untrusted host rejected" || fail "redirect rejected" "RC=$RC $OUT"

# ---------------------------------------------------------------------------
# 6. --dry-run behavior
# ---------------------------------------------------------------------------
new_fixture
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater "" --dry-run
[[ "$RC" -eq 0 && "$OUT" == *"[DRY-RUN]"* && ! -s "$FIX_SUDO_LOG" ]] \
    && pass "--dry-run reports plan with zero sudo calls" || fail "--dry-run" "RC=$RC $OUT"
assert_no_temp_left "--dry-run"

# ---------------------------------------------------------------------------
# 7. Package validation (real dpkg-deb) & mocked end-to-end upgrade
# ---------------------------------------------------------------------------
new_fixture
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_WRONG_PKG" \
    run_updater $'y\n'
[[ "$RC" -eq 1 && "$OUT" == *"Package name mismatch"* && ! -s "$FIX_SUDO_LOG" ]] \
    && pass "wrong package name rejected before sudo" || fail "wrong package name" "RC=$RC $OUT"
assert_no_temp_left "wrong package name"

MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_WRONG_ARCH" \
    run_updater $'y\n'
[[ "$RC" -eq 1 && "$OUT" == *"Package architecture mismatch"* && ! -s "$FIX_SUDO_LOG" ]] \
    && pass "wrong architecture rejected before sudo" || fail "wrong arch" "RC=$RC $OUT"

MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_WRONG_VER" \
    run_updater $'y\n'
[[ "$RC" -eq 1 && "$OUT" == *"Package version mismatch"* && ! -s "$FIX_SUDO_LOG" ]] \
    && pass "mismatched version rejected before sudo" || fail "wrong version" "RC=$RC $OUT"

# Checksum verification failure
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON='{"version":"5.6.0.100","url":"https://download.codebuddy.ai/workbuddy/saas/linux-x64/WorkBuddy-linux-x64-5.6.0.100.deb","sha256hash":"0000000000000000000000000000000000000000000000000000000000000000"}' \
    MOCK_HEAD_STATUS=200 MOCK_DEB_FILE="$DEB_560" run_updater $'y\n'
[[ "$RC" -eq 1 && "$OUT" == *"SHA-256 verification failed"* && ! -s "$FIX_SUDO_LOG" ]] \
    && pass "SHA-256 mismatch rejected before sudo" || fail "sha256 mismatch" "RC=$RC $OUT"

# Valid SHA-256 + full mocked upgrade
VALID_SHA="$(sha256sum "$DEB_560" | awk '{print $1}')"
API_JSON_SHA="{\"version\":\"5.6.0.100\",\"url\":\"https://download.codebuddy.ai/workbuddy/saas/linux-x64/WorkBuddy-linux-x64-5.6.0.100.deb\",\"sha256hash\":\"${VALID_SHA}\"}"
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_SHA" MOCK_HEAD_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater $'y\n'
[[ "$RC" -eq 0 && "$OUT" == *"SHA-256 verified"* && "$OUT" == *"update completed successfully"* && -s "$FIX_SUDO_LOG" ]] \
    && pass "valid .deb + SHA-256 completes mocked update" || fail "valid mocked update" "RC=$RC $OUT"
assert_no_temp_left "valid mocked update"

# ---------------------------------------------------------------------------
# 8. Concurrency lock
# ---------------------------------------------------------------------------
new_fixture
flock -x "${FIX_DIR}/update.lock" sleep 3 &
LOCK_PID=$!
sleep 0.2
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_552" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_552" \
    run_updater "" --check
kill "$LOCK_PID" 2>/dev/null || true
wait "$LOCK_PID" 2>/dev/null || true
[[ "$RC" -eq 1 && "$OUT" == *"already running"* ]] \
    && pass "concurrent execution blocked by flock" || fail "flock" "RC=$RC $OUT"

# ---------------------------------------------------------------------------
# 9. Filesystem states
# ---------------------------------------------------------------------------
# 9a. broken symlink
new_fixture
rm -f "${FIX_OPT}/WorkBuddy AI"
ln -s "${FIX_OPT}/nonexistent" "${FIX_OPT}/WorkBuddy AI"
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater "" --dry-run
[[ "$RC" -eq 1 && "$OUT" == *"broken_symlink"* ]] && pass "broken symlink rejected" || fail "broken symlink" "RC=$RC $OUT"

# 9b. both real directories
new_fixture
rm -f "${FIX_OPT}/WorkBuddy AI"
mkdir -p "${FIX_OPT}/WorkBuddy AI"
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater "" --dry-run
[[ "$RC" -eq 1 && "$OUT" == *"both_real_dirs"* ]] && pass "both real dirs rejected" || fail "both real dirs" "RC=$RC $OUT"

# 9c. symlink to unexpected target
new_fixture
mkdir -p "${FIX_OPT}/SomethingElse"
rm -f "${FIX_OPT}/WorkBuddy AI"
ln -s "${FIX_OPT}/SomethingElse" "${FIX_OPT}/WorkBuddy AI"
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater "" --dry-run
[[ "$RC" -eq 1 && "$OUT" == *"unexpected"* ]] && pass "symlink to unexpected target rejected" || fail "unexpected symlink" "RC=$RC $OUT"

# 9d. original_only accepted in dry-run
new_fixture
rm -f "${FIX_OPT}/WorkBuddy AI"
rm -rf "${FIX_OPT}/WorkBuddyAI"
mkdir -p "${FIX_OPT}/WorkBuddy AI"
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater "" --dry-run
[[ "$RC" -eq 0 && "$OUT" == *"original_only"* ]] && pass "original_only layout accepted in dry-run" || fail "original_only" "RC=$RC $OUT"

# 9e. normalized_only rejected when .deb still uses space path
new_fixture
rm -f "${FIX_OPT}/WorkBuddy AI"
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater $'y\n'
[[ "$RC" -eq 1 && "$OUT" == *"would create a second directory"* ]] \
    && pass "normalized_only + space-path .deb rejected" || fail "normalized_only mismatch" "RC=$RC $OUT"

# 9f. normalized_only accepted when .deb uses normalized path directly
new_fixture
rm -f "${FIX_OPT}/WorkBuddy AI"
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_NORM_PATH" \
    run_updater $'y\n'
[[ "$RC" -eq 0 && "$OUT" == *"no path migration required"* ]] \
    && pass "normalized_only + normalized .deb accepted" || fail "normalized_only match" "RC=$RC $OUT"

# ---------------------------------------------------------------------------
# 10. Running WorkBuddy process detection
# ---------------------------------------------------------------------------
new_fixture
mkdir -p "${FIX_PROC}/99999"
ln -s "${FIX_OPT}/WorkBuddyAI/workbuddyai" "${FIX_PROC}/99999/exe"
printf '%s/workbuddyai\0--type=zygote\0' "${FIX_OPT}/WorkBuddyAI" > "${FIX_PROC}/99999/cmdline"
MOCK_INSTALLED_VER="5.5.2" MOCK_API_JSON="$API_JSON_560" MOCK_HEAD_RAW_STATUS=404 MOCK_HEAD_NORM_STATUS=200 MOCK_DEB_FILE="$DEB_560" \
    run_updater ""
[[ "$RC" -eq 4 && "$OUT" == *"currently running"* && ! -s "$FIX_SUDO_LOG" ]] \
    && pass "running WorkBuddy process blocks update (exit 4)" || fail "running process" "RC=$RC $OUT"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
printf '\nTests passed: %d | failed: %d | skipped: %d\n' "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
if [[ "$FAIL_COUNT" -gt 0 ]]; then
    exit 1
fi
exit 0
