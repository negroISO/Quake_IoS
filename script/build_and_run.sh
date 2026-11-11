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
BUNDLE_ID="com.quake3ios.rt"
TEAM_ID="72MB2RMPTC"
MEMORY_KEY="com.apple.developer.kernel.increased-memory-limit"

# Locate a provisioning profile that both matches this app and authorizes
# the increased-memory-limit entitlement. The entitlement is restricted:
# the kernel only honors it when the binary is signed with a profile whose
# application-identifier matches the app AND whose Entitlements carry the
# memory key. We therefore decode every candidate and select one that
# satisfies both (preferring the freshest), rather than grabbing the first
# file found. Search order: Q3_PROVISIONING_PROFILE (trusted as-is), then
# build/profiles/, MobileDevice/Provisioning Profiles, and Xcode's
# UserData/Provisioning Profiles. A missing/mismatched/expired profile falls
# through to the no-entitlement path below.
find_provisioning_profile() {
  # 1. Explicit user-specified path (trusted; the user chose it).
  if [[ -n "${Q3_PROVISIONING_PROFILE:-}" && -f "$Q3_PROVISIONING_PROFILE" ]]; then
    echo "$Q3_PROVISIONING_PROFILE"; return 0
  fi
  # 2. Collect candidates from every known location.
  local -a candidates=()
  local f
  for f in "$ROOT_DIR/build/profiles"/*.provisionprofile \
           "$ROOT_DIR/build/profiles"/*.mobileprovision \
           "$HOME/Library/MobileDevice/Provisioning Profiles"/* \
           "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*; do
    [[ -f "$f" ]] && candidates+=("$f")
  done
  ((${#candidates[@]})) || return 1
  # 3. Select the freshest profile that matches the bundle id, authorizes
  #    the memory key, and is not expired.
  local best
  best="$(printf '%s\n' "${candidates[@]}" | Q3_BUNDLE_ID="$BUNDLE_ID" Q3_MEMORY_KEY="$MEMORY_KEY" \
    python3 -c '
import sys, os, plistlib, fnmatch, subprocess
from datetime import datetime, timezone
bundle = os.environ["Q3_BUNDLE_ID"]
key = os.environ["Q3_MEMORY_KEY"]
def naive_utc(dt):
    if dt is None:
        return None
    if dt.tzinfo is not None:
        dt = dt.astimezone(timezone.utc).replace(tzinfo=None)
    return dt
def decode(path):
    raw = open(path, "rb").read()
    try:
        r = subprocess.run(["security", "cms", "-D", "-in", path], capture_output=True)
        if r.returncode == 0 and r.stdout:
            return plistlib.loads(r.stdout)
    except Exception:
        pass
    i, j = raw.find(b"<?xml"), raw.rfind(b"</plist>")
    if i != -1 and j > i:
        return plistlib.loads(raw[i:j + 8])
    return None
now = naive_utc(datetime.now(timezone.utc))
best, best_exp = None, None
for line in sys.stdin:
    path = line.strip()
    if not path or not os.path.isfile(path):
        continue
    d = decode(path)
    if not d:
        continue
    ent = d.get("Entitlements", {})
    appid = ent.get("application-identifier")
    if not appid or ent.get(key) is not True:
        continue
    prefix = (d.get("ApplicationIdentifierPrefix") or [""])[0]
    if not fnmatch.fnmatchcase(prefix + "." + bundle, appid):
        continue
    exp = naive_utc(d.get("ExpirationDate"))
    if exp is not None and exp <= now:
        continue
    cand = exp or datetime(2000, 1, 1)
    if best is None or cand > best_exp:
        best, best_exp = path, cand
if best:
    print(best)
' 2>/dev/null)"
  if [[ -n "$best" && -f "$best" ]]; then
    echo "$best"; return 0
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

# Increased Memory Limit signing.
# The entitlement (com.apple.developer.kernel.increased-memory-limit) is an
# iOS kernel capability. On Mac Catalyst (macOS), amfid SIGKILLs any process
# whose code signature carries the restricted entitlement -- verified on this
# host: exit 137, and it reproduces with the entitlement ALONE (no embedded
# profile), so it is the entitlement, not the profile. It has no effect on
# Catalyst regardless (no iOS-style per-process memory limit on macOS). So the
# Catalyst build (this script's destination) signs with the dev identity and
# WITHOUT the restricted entitlement so the app runs; the entitlement stays in
# the .entitlements file so on-device iOS builds (Xcode,
# CODE_SIGNING_ALLOWED=YES) carry it and get the increased limit. We still
# locate + verify a matching, authorizing, unexpired profile to confirm the
# capability will be granted on iOS and to report it.
PROFILE_PATH="$(find_provisioning_profile 2>/dev/null || true)"
PROFILE_NAME="none"
[[ -n "$PROFILE_PATH" ]] && PROFILE_NAME="$(basename "$PROFILE_PATH")"

# Mac Catalyst: omit the restricted entitlement so amfid does not SIGKILL.
if codesign --force -s "$DEV_IDENTITY" \
    "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1; then
  printf 'dev-signed (Catalyst; restricted entitlement omitted so amfid does not SIGKILL)\n  increased-memory-limit: authorized-by-profile=%s (iOS-only; granted on iOS, not on Catalyst)\n' \
    "$PROFILE_NAME" > "$RUN_DIR/signing.txt"
  echo "Signing: dev identity (Catalyst). Increased-memory-limit authorized-by-profile: $PROFILE_NAME (iOS-only capability; not granted on Catalyst, so omitted here)."
else
  codesign --force -s - "$APP_BUNDLE" >> "$RUN_DIR/build.log" 2>&1 \
    || { echo "Ad-hoc sign failed" >&2; exit 1; }
  printf 'adhoc (Catalyst; dev identity unavailable)\n  increased-memory-limit: authorized-by-profile=%s\n' \
    "$PROFILE_NAME" > "$RUN_DIR/signing.txt"
  echo "Signing: ad-hoc (dev identity unavailable). Increased-memory-limit authorized-by-profile: $PROFILE_NAME"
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
