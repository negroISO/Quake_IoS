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
# xcodebuild -allowProvisioningUpdates embeds a dev provisioning profile
# and signs with the development identity (requires Apple ID in Xcode
# Settings > Accounts). Test-launch to verify the kernel accepts the
# profile-attested restricted entitlement (increased-memory-limit).
# Fall back to ad-hoc if no profile was embedded.
if [[ -f "$APP_BUNDLE/embedded.provisionprofile" ]]; then
  # Profile embedded by xcodebuild — verify the kernel accepts it.
  "$APP_BINARY" -ApplePersistenceIgnoreState YES &
  TEST_PID=$!
  sleep 5
  if kill -0 "$TEST_PID" 2>/dev/null; then
    kill "$TEST_PID" 2>/dev/null
    wait "$TEST_PID" 2>/dev/null
    printf 'dev-signed + increased-memory-limit (profile-attested)\n' > "$RUN_DIR/signing.txt"
    echo "Signing: profile-attested, increased-memory-limit ACTIVE"
  else
    TEST_EXIT=0
    wait "$TEST_PID" 2>/dev/null || TEST_EXIT=$?
    codesign --force -s - "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1 \
      || { echo "Ad-hoc fallback sign failed" >&2; exit 1; }
    printf 'adhoc no-entitlement (profile present but kernel exit %s)\n' "$TEST_EXIT" > "$RUN_DIR/signing.txt"
    echo "Signing: ad-hoc fallback (kernel exit $TEST_EXIT)"
  fi
else
  # No profile embedded — try manual dev-identity signing with entitlements.
  codesign --force -s "$DEV_IDENTITY" \
      --entitlements "$ENTITLEMENTS_PLIST" \
      "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1 && {
    "$APP_BINARY" -ApplePersistenceIgnoreState YES &
    TEST_PID=$!
    sleep 5
    if kill -0 "$TEST_PID" 2>/dev/null; then
      kill "$TEST_PID" 2>/dev/null
      wait "$TEST_PID" 2>/dev/null
      printf 'dev-signed + increased-memory-limit (no profile; kernel accepted)\n' > "$RUN_DIR/signing.txt"
      echo "Signing: dev identity, increased-memory-limit ACTIVE"
    else
      TEST_EXIT=0
      wait "$TEST_PID" 2>/dev/null || TEST_EXIT=$?
      codesign --force -s - "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1
      printf 'adhoc no-entitlement (kernel exit %s; add Apple ID to Xcode Settings>Accounts)\n' "$TEST_EXIT" > "$RUN_DIR/signing.txt"
      echo "Signing: ad-hoc (add Apple ID to Xcode Settings > Accounts for increased-memory-limit)"
    fi
  } || {
    codesign --force -s - "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1 \
      || { echo "Ad-hoc sign failed" >&2; exit 1; }
    printf 'adhoc no-entitlement (dev identity unavailable)\n' > "$RUN_DIR/signing.txt"
    echo "Signing: ad-hoc (dev identity signing failed)"
  }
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
