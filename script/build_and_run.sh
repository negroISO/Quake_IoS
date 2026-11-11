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
# Catalyst signing is manual, not via xcodebuild:
# 1. The increased-memory-limit entitlement is a restricted
#    com.apple.developer.* key; xcodebuild demands a provisioning
#    profile for it, and no Mac Catalyst profile for this machine
#    exists until the Mac is registered as a device in the developer
#    account (iOS device builds are unaffected and stay profiled).
# 2. The macOS kernel SIGKILLs any launch carrying a restricted
#    entitlement without Apple profile attestation (verified: ad-hoc
#    and dev-signed alike die <1s; same build without the key runs).
# Ad-hoc without the key launches fine; the entitlement is a runtime
# no-op on macOS anyway, and the launcher reports it honestly.
# To get a profile-attested Catalyst build: register this Mac
# (developer.apple.com -> Devices) so -allowProvisioningUpdates can
# issue a Catalyst profile; see diagnostics/dm4-compact-cache-20261016.
APP_BUNDLE="$(dirname "$(dirname "$(dirname "$APP_BINARY")")")"
codesign --force -s - "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1 \
  || { echo "Ad-hoc Catalyst re-sign failed" >&2; tail -20 "$RUN_DIR/build.log"; exit 1; }
printf 'adhoc no-entitlement (Catalyst; see build.log)\n' > "$RUN_DIR/signing.txt"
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
