#!/usr/bin/env bash
# packaging/install-local.sh — the ONE way to build, verify, sign, and install
# Keepy Uppy from this checkout onto this Mac (modeled on warehouse's
# packaging/install.sh), without needing Apple notarization credentials.
#
# Runnable from any cwd: every path is resolved from this script's location.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
app_name="Keepy Uppy.app"
dest_dir="/Applications"
dest_app="$dest_dir/$app_name"
bundle_id="au.com.workwireless.keepy-uppy"

# Default signing identity: this Mac's Developer ID Application cert (matched
# by SHA-1 so a revoked cert sharing a display name can never be selected).
default_sign_sha="87E5592D8959BB6FB758B975FFE610496C809364"
default_team_id="2F2JR84D4V"
sign_identity="${KEEPY_UPPY_SIGNING_IDENTITY:-$default_sign_sha}"
team_id="${KEEPY_UPPY_TEAM_ID:-$default_team_id}"

dry_run=0
skip_tests=0
force=0

usage() {
  cat <<'EOF'
Usage: packaging/install-local.sh [OPTIONS]

Build, test, Developer ID-sign, back up, and atomically install Keepy Uppy.app
into /Applications, cycling the background daemon/agent cleanly via reset/setup.

Options:
  --dry-run      Run read-only preflight checks and print every step without
                 building, installing, or touching the running services.
  --skip-tests   Skip `just test` for a faster reinstall.
  --force        Proceed even if Keepy Uppy currently has active sessions.
  -h, --help     Show this help.

Environment:
  KEEPY_UPPY_SIGNING_IDENTITY  Code-signing identity (SHA-1 or exact name).
                               Default: 87E5592D8959BB6FB758B975FFE610496C809364
  KEEPY_UPPY_TEAM_ID           Apple Developer Team ID embedded in XPC
                               SigningRequirement. Default: 2F2JR84D4V
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --skip-tests) skip_tests=1; shift ;;
    --force) force=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

announce() { printf '\n==> %s\n' "$*"; }

do_step() {
  local desc="$1"; shift
  announce "$desc"
  printf '    + %s\n' "$*"
  if [[ "$dry_run" -eq 1 ]]; then
    return 0
  fi
  if ! "$@"; then
    echo "ERROR: step failed: $desc" >&2
    exit 1
  fi
}

fail_or_note() {
  if [[ "$dry_run" -eq 1 ]]; then
    printf '    [dry-run] would ABORT here: %s\n' "$*"
  else
    echo "ERROR: $*" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Preflight (read-only; runs even under --dry-run)
# ---------------------------------------------------------------------------
announce "Preflight"

if [[ "$(id -u)" -eq 0 ]]; then
  fail_or_note "don't run as root — setup registers a per-user LaunchAgent."
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
  fail_or_note "macOS only."
fi

os_major="$(sw_vers -productVersion | cut -d. -f1)"
if [[ "$os_major" -lt 13 ]]; then
  fail_or_note "requires macOS 13 or later (found $(sw_vers -productVersion))."
fi

if ! security find-identity -v -p codesigning 2>/dev/null | grep -Fq "$sign_identity"; then
  fail_or_note "signing identity '$sign_identity' not found in keychain."
else
  echo "    Signing identity: $sign_identity (Team ID: $team_id)"
fi

if [[ -x "$dest_app/Contents/MacOS/keepy-uppy" ]]; then
  installed_short="$(plutil -extract CFBundleShortVersionString raw "$dest_app/Contents/Info.plist" 2>/dev/null || echo unknown)"
  installed_build="$(plutil -extract CFBundleVersion raw "$dest_app/Contents/Info.plist" 2>/dev/null || echo unknown)"
  echo "    Installed: $installed_short ($installed_build)"
  status_json="$("$dest_app/Contents/MacOS/keepy-uppy" status --json 2>/dev/null || true)"
  if printf '%s' "$status_json" | grep -q '"keepingAwake": true'; then
    if [[ "$force" -eq 1 ]]; then
      echo "    Active keep-awake session detected (--force set; will stop via reset during install)."
    else
      fail_or_note "Keepy Uppy has an active keep-awake session. Stop it first or re-run with --force."
    fi
  fi
else
  echo "    Installed: none"
fi

# ---------------------------------------------------------------------------
# Verify
# ---------------------------------------------------------------------------
if [[ "$skip_tests" -eq 0 ]]; then
  do_step "Run test suite" bash -c "cd '$repo_root' && just test"
else
  announce "Skipping tests (--skip-tests)"
fi

# ---------------------------------------------------------------------------
# Build & Sign
# ---------------------------------------------------------------------------
do_step "Archive and export signed Release app" \
  bash -c "cd '$repo_root' && KEEPY_UPPY_SIGNING_IDENTITY='$sign_identity' KEEPY_UPPY_TEAM_ID='$team_id' just export"

built_app="$repo_root/build/export/$app_name"
do_step "Verify deep code signature and XPC requirement" \
  bash -c "codesign --verify --deep --strict '$built_app' && codesign --verify --strict -R '=anchor apple generic and identifier \"$bundle_id\" and certificate leaf[subject.OU] = \"$team_id\"' '$built_app'"

# ---------------------------------------------------------------------------
# Backup & Atomic Install
# ---------------------------------------------------------------------------
timestamp="$(date +%Y%m%d-%H%M%S)"
backup_dir="$HOME/.keepy-uppy/backups/install-$timestamp"

if [[ -d "$dest_app" ]]; then
  do_step "Back up existing app to $backup_dir" \
    bash -c "mkdir -p '$backup_dir' && ditto '$dest_app' '$backup_dir/$app_name'"

  if [[ -x "$dest_app/Contents/MacOS/keepy-uppy" ]]; then
    do_step "Restore sleep and unregister old background services (keepy-uppy reset)" \
      "$dest_app/Contents/MacOS/keepy-uppy" reset
  fi

  do_step "Quit running Keepy Uppy app" \
    bash -c "osascript -e 'tell application id \"$bundle_id\" to quit' 2>/dev/null || true; for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x 'Keepy Uppy' >/dev/null || break; sleep 0.3; done"
fi

staging_app="$dest_dir/$app_name.new"
do_step "Atomically install $app_name into $dest_dir" \
  bash -c "rm -rf '$staging_app' && ditto '$built_app' '$staging_app' && rm -rf '$dest_app' && mv '$staging_app' '$dest_app'"

do_step "Register new background services (keepy-uppy setup)" \
  "$dest_app/Contents/MacOS/keepy-uppy" setup

do_step "Launch Keepy Uppy" \
  open -a "$dest_app"

# ---------------------------------------------------------------------------
# Post-install verification
# ---------------------------------------------------------------------------
if [[ "$dry_run" -eq 0 ]]; then
  announce "Post-install status"
  sleep 1
  new_short="$(plutil -extract CFBundleShortVersionString raw "$dest_app/Contents/Info.plist")"
  new_build="$(plutil -extract CFBundleVersion raw "$dest_app/Contents/Info.plist")"
  echo "    Installed: $new_short ($new_build)"
  "$dest_app/Contents/MacOS/keepy-uppy" status || true
  pgrep -fl 'Keepy Uppy|KeepyUppyHelper|KeepyUppyAgent' || true
else
  announce "Dry run complete (no changes made)"
fi
