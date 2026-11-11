#!/bin/bash
set -euo pipefail

MODE="${1:---run}"
case "$MODE" in
  --run|run|--build-only|--debug|--logs|--telemetry|--verify) ;;
  *) echo "Usage: $0 [--run|--build-only|--debug|--logs|--telemetry|--verify]" >&2; exit 2 ;;
esac

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
DERIVED="${Q3_DERIVED_DATA:-$ROOT_DIR/build/local-catalyst/DerivedData}"
CONFIGURATION="${Q3_BUILD_CONFIGURATION:-Debug}"
APP_BINARY="$DERIVED/Build/Products/$CONFIGURATION-maccatalyst/Q3_RT.app/Contents/MacOS/Q3_RT"
STATE_DIR="$ROOT_DIR/build/local-catalyst"
mkdir -p "$STATE_DIR"
RUN_DIR="$(mktemp -d "$STATE_DIR/run-$(date +%Y%m%d-%H%M%S)-XXXXXX")"
printf '%s\n' "$RUN_DIR" > "$STATE_DIR/latest-run.txt"

# Stop only this entrypoint's previously launched process, after checking its executable.
if [[ -f "$STATE_DIR/app.pid" ]]; then
  OLD_PID="$(cat "$STATE_DIR/app.pid")"
  OLD_COMMAND="$(ps -p "$OLD_PID" -o command= 2>/dev/null || true)"
  if [[ "$OLD_COMMAND" == "$APP_BINARY -ApplePersistenceIgnoreState YES" ]]; then
    kill "$OLD_PID" 2>/dev/null || true
    for ((i=0; i<50; i++)); do
      kill -0 "$OLD_PID" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$OLD_PID" 2>/dev/null; then
      echo "Previous Q3_RT process did not stop; aborting rebuild." >&2
      exit 1
    fi
  fi
fi

cd "$ROOT_DIR"
git rev-parse HEAD > "$RUN_DIR/head.txt"
git diff --binary HEAD > "$RUN_DIR/working-changes.patch"
date -u '+%Y-%m-%dT%H:%M:%SZ' > "$RUN_DIR/build-start.txt"
echo "Building Mac Catalyst; log: $RUN_DIR/build.log"
if ! xcodebuild -project Quake3-iOS.xcodeproj -scheme Quake3-iOS \
  -configuration "$CONFIGURATION" \
  -destination 'platform=macOS,variant=Mac Catalyst,arch=arm64' \
  -derivedDataPath "$DERIVED" -resultBundlePath "$RUN_DIR/build.xcresult" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build > "$RUN_DIR/build.log" 2>&1; then
  tail -80 "$RUN_DIR/build.log"
  exit 1
fi
echo "BUILD SUCCEEDED"
[[ -x "$APP_BINARY" ]] || { echo "Missing app binary: $APP_BINARY" >&2; exit 1; }
APP_BUNDLE="$(dirname "$(dirname "$(dirname "$APP_BINARY")")")"
ENTITLEMENTS_PLIST="$ROOT_DIR/Quake3-iOS/Quake3-iOS.entitlements"
DEV_IDENTITY="Apple Development: Garrett Cullum (MU6U423N64)"

# Locate a provisioning profile for the increased-memory-limit entitlement.
# Search order: Q3_PROVISIONING_PROFILE env var, project build/profiles/,
# system MobileDevice directory. Restricted entitlements require a profile;
# without one the kernel ignores the entitlement.
find_provisioning_profile() {
  # 1. Explicit user-specified path
  if [[ -n "${Q3_PROVISIONING_PROFILE:-}" && -f "$Q3_PROVISIONING_PROFILE" ]]; then
    echo "$Q3_PROVISIONING_PROFILE"; return 0
  fi
  # 2. Project-local profile directory
  local proj_profile="$ROOT_DIR/build/profiles"
  if [[ -d "$proj_profile" ]]; then
    local f
    for f in "$proj_profile"/*.provisionprofile; do
      [[ -f "$f" ]] && { echo "$f"; return 0; }
    done
  fi
  # 3. System location (profiles Xcode downloaded)
  local sysdir="$HOME/Library/MobileDevice/Provisioning Profiles"
  if [[ -d "$sysdir" ]]; then
    local f
    for f in "$sysdir"/*; do
      [[ -f "$f" ]] && { echo "$f"; return 0; }
    done
  fi
  return 1
}

# Test-launch: does the kernel accept the signed binary?
test_launch_kernel() {
  "$APP_BINARY" -ApplePersistenceIgnoreState YES &
  local pid=$!
  sleep 5
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    TEST_EXIT=0
    return 0
  fi
  wait "$pid" 2>/dev/null || TEST_EXIT=$?
  return 1
}

# Signing with increased-memory-limit.
# The entitlement is restricted: the kernel only honors it when the binary
# is signed with a provisioning profile that includes it.
PROFILE_PATH=""
if PROFILE_PATH="$(find_provisioning_profile 2>/dev/null)"; then
  # Embed profile into the bundle, then sign with dev identity + entitlements.
  cp "$PROFILE_PATH" "$APP_BUNDLE/embedded.provisionprofile"
  if codesign --force -s "$DEV_IDENTITY" \
      --entitlements "$ENTITLEMENTS_PLIST" \
      "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1; then
    if test_launch_kernel; then
      printf 'dev-signed + increased-memory-limit ACTIVE (profile: %s)\n' "$PROFILE_PATH" > "$RUN_DIR/signing.txt"
      echo "Signing: increased-memory-limit ACTIVE (profile: $(basename "$PROFILE_PATH"))"
    else
      codesign --force -s - "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1
      printf 'adhoc no-entitlement (profile embedded but kernel exit %s)\n' "$TEST_EXIT" > "$RUN_DIR/signing.txt"
      echo "Signing: ad-hoc fallback (kernel rejected profile-attested binary, exit $TEST_EXIT)"
    fi
  else
    codesign --force -s - "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1 \
      || { echo "Ad-hoc sign failed" >&2; exit 1; }
    printf 'adhoc no-entitlement (dev identity codesign failed)\n' > "$RUN_DIR/signing.txt"
    echo "Signing: ad-hoc (dev identity codesign failed)"
  fi
else
  # No profile found. Sign WITHOUT the restricted entitlement: on Catalyst
  # the kernel kills the process (exit 137) if a restricted entitlement is
  # present in the signature without a provisioning profile backing it, and
  # the entitlement has no effect on Catalyst anyway (no iOS-style per-process
  # memory limit exists on macOS). Omitting it lets the app run.
  if codesign --force -s "$DEV_IDENTITY" \
      "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1; then
    printf 'dev-signed (no entitlements; no profile on Catalyst)\n' > "$RUN_DIR/signing.txt"
    echo "Signing: dev identity (no entitlements — Catalyst has no per-process limit to raise)"
  else
    codesign --force -s - "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1 \
      || { echo "Ad-hoc sign failed" >&2; exit 1; }
    printf 'adhoc no-entitlement (dev identity unavailable)\n' > "$RUN_DIR/signing.txt"
    echo "Signing: ad-hoc (dev identity unavailable)"
  fi
fi
shasum -a 256 "$APP_BINARY" > "$RUN_DIR/binary.sha256"
[[ "$MODE" == "--build-only" ]] && exit 0

export Q3_UPSCALE_QUALITY="${Q3_UPSCALE_QUALITY:-native}"
export Q3_FRAME_INTERPOLATION="${Q3_FRAME_INTERPOLATION:-off}"
export Q3_TELEMETRY_HOST="${Q3_TELEMETRY_HOST:-127.0.0.1}"
export Q3_LAUNCH_COMMAND="${Q3_LAUNCH_COMMAND:-fixedtime 0;timescale 1;sensitivity 1;cl_yawspeed 140;cl_pitchspeed 120;bind i +lookup;bind k +lookdown;devmap q3dm1;echo Q3_LOCAL_CATALYST_READY}"
if [[ "$MODE" == "--debug" ]]; then
  exec xcrun lldb -- "$APP_BINARY" -ApplePersistenceIgnoreState YES
fi

python3 - "$APP_BINARY" "$RUN_DIR" "$STATE_DIR" <<'PY'
import json, os, pathlib, subprocess, sys, time
binary, run_dir, state_dir = sys.argv[1:]
run = pathlib.Path(run_dir)
with (run / 'runtime.log').open('w') as log:
    process = subprocess.Popen([binary, '-ApplePersistenceIgnoreState', 'YES'],
                               stdin=subprocess.DEVNULL, stdout=log,
                               stderr=subprocess.STDOUT, start_new_session=True)
metadata = {'pid': process.pid, 'binary': binary, 'started': time.time(),
            'binary_mtime': os.stat(binary).st_mtime,
            'environment': {k: v for k, v in os.environ.items()
                            if k.startswith(('Q3_', 'MTL_'))}}
(run / 'launch.json').write_text(json.dumps(metadata, indent=2))
pathlib.Path(state_dir, 'app.pid').write_text(str(process.pid) + '\n')
print(f'Launched Q3_RT PID {process.pid}; log: {run / "runtime.log"}')
PY

case "$MODE" in
  --verify)
    sleep 3
    kill -0 "$(cat "$STATE_DIR/app.pid")"
    echo "Q3_RT process is running."
    ;;
  --logs) exec tail -f "$RUN_DIR/runtime.log" ;;
  --telemetry)
    exec /usr/bin/log stream --info --style compact --predicate 'process == "Q3_RT"'
    ;;
esac
