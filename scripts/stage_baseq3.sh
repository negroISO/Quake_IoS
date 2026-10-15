#!/bin/sh
set -eu

APP_RESOURCES="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
DEST="${APP_RESOURCES}/baseq3"
mkdir -p "$DEST"

# Opt-in skip for the heavy PBR asset tree (pbr/assets, ~13 GB of .dds).
#
#   Q3_STAGE_SKIP_PBR_ASSETS=1 -> pbr/assets/ is NOT staged into the bundle, and
#                                 any previously-staged copy is pruned. Everything
#                                 else under pbr/ (materials.json, lights/) and all
#                                 pk3s/demos stage exactly as before.
#   unset / 0                  -> behave exactly as before.
#
# Intended with a device Documents seed: the renderer resolves the PBR root from
# Sys_DefaultHomePath()/baseq3/pbr FIRST and only then falls back to the bundle
# (see GetRefAPI in code/ios/metal_renderer_stub.c). Seed Documents once, build
# with this flag, and the multi-GB tree stops riding along on every install.
#
# NOTE: the prune below is an explicit rm, NOT rsync's --delete-excluded.
# /usr/bin/rsync on macOS is openrsync, which does NOT infer --delete from
# --delete-excluded, so the exclusion alone leaves a stale tree behind. Adding a
# bare --delete here is not an option: these three merges intentionally accumulate
# into one $DEST, and --delete would make each source wipe the previous one's files.
SKIP_PBR_ASSETS="${Q3_STAGE_SKIP_PBR_ASSETS:-0}"
if [ "$SKIP_PBR_ASSETS" = "1" ]; then
  # Unquoted at the call site on purpose: expands to one arg, or to nothing.
  PBR_ASSETS_EXCLUDE="--exclude=pbr/assets/"
  echo "[stage_baseq3] Q3_STAGE_SKIP_PBR_ASSETS=1 - pbr/assets will NOT be staged"
else
  PBR_ASSETS_EXCLUDE=""
fi

copy_baseq3() {
  SRC="$1"
  LABEL="$2"
  if [ -d "$SRC" ]; then
    echo "[stage_baseq3] merging $LABEL: $SRC -> $DEST"
    /usr/bin/rsync -a --delete-excluded \
      --exclude='.DS_Store' \
      --exclude='*.bak' \
      $PBR_ASSETS_EXCLUDE \
      "$SRC/" "$DEST/"
  else
    echo "[stage_baseq3] skip missing $LABEL: $SRC"
  fi
}

# Order matters: stock data first, app-local data second, custom Resources last.
# Later sources can override/add demos and pk3s without deleting earlier files.
copy_baseq3 "${SRCROOT}/baseq3" "top-level baseq3"
copy_baseq3 "${SRCROOT}/Quake3-iOS/baseq3" "app baseq3"
copy_baseq3 "${SRCROOT}/Resources/baseq3" "Resources baseq3"

# Prune a previously-staged pbr/assets when the skip flag is on. Guarded so an
# empty/short $DEST can never turn this into a wild rm.
if [ "$SKIP_PBR_ASSETS" = "1" ]; then
  case "$DEST" in
    "" | "/" | "/*") echo "[stage_baseq3] refusing to prune: unsafe DEST='$DEST'" ; exit 1 ;;
  esac
  if [ -d "$DEST/pbr/assets" ]; then
    echo "[stage_baseq3] pruning staged pbr/assets from bundle: $DEST/pbr/assets"
    /bin/rm -rf "$DEST/pbr/assets"
  fi
fi

# Prune known-disabled mods/paks from the staged bundle. rsync without
# --delete (which we can't safely use here because we merge multiple
# sources) leaves stale files in $DEST when their source counterparts
# get moved out. This list catches mods that shouldn't ship in the
# vanilla bundle even if a stale copy was previously staged. The pk3
# paths in _disabled-mods/ are the authoritative source archive.
for pat in 'zzz-Q3A-REMASTERED-*.pk3' 'ts_q3dm13.pk3' 'ztn3dm1.pk3' 'pak8a.pk3'; do
  for stale in "$DEST"/$pat; do
    if [ -f "$stale" ]; then
      echo "[stage_baseq3] pruning disabled pak: $stale"
      /bin/rm -f "$stale"
    fi
  done
done

PK3_COUNT=$(/usr/bin/find "$DEST" -maxdepth 1 -type f -name '*.pk3' | /usr/bin/wc -l | /usr/bin/tr -d ' ')
DEMO_COUNT=0
if [ -d "$DEST/demos" ]; then
  DEMO_COUNT=$(/usr/bin/find "$DEST/demos" -maxdepth 1 -type f -name '*.dm_*' | /usr/bin/wc -l | /usr/bin/tr -d ' ')
fi
DDS_COUNT=0
if [ -d "$DEST/pbr/assets/ingested" ]; then
  DDS_COUNT=$(/usr/bin/find "$DEST/pbr/assets/ingested" -type f -name '*.dds' | /usr/bin/wc -l | /usr/bin/tr -d ' ')
fi
echo "[stage_baseq3] done: pk3=$PK3_COUNT demos=$DEMO_COUNT dds=$DDS_COUNT dest=$DEST"

# Sentinel stamp for Xcode dependency tracking — its mtime drives whether
# this script reruns next build. Inputs above are the 3 baseq3 source
# directories; if none of those directories' mtimes change (no files added
# or removed), Xcode skips this phase entirely on incremental rebuilds.
mkdir -p "$(dirname "${DERIVED_FILE_DIR}/.stage_baseq3.stamp")"
touch "${DERIVED_FILE_DIR}/.stage_baseq3.stamp"
