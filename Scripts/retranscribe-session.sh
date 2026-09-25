#!/bin/zsh
# Re-transcribes a saved Ears session from its two retained tracks with the app's own
# recovery pipeline, inside a throwaway library under the output directory, and checks
# that the Ears library and the synced transcript folders did not change. A recovery
# runs the whole-file pass without the live decoder, so live text the session's own
# finalization kept has no counterpart; run.json lists it as savedTextOutsideRecovery,
# and a staged replacement does not have it. With --stage
# it also stages a replacement for the saved session under <output-dir>/stage, which
# is applied by hand (see "Re-transcribing a retained session" in README.md).
#
#   Scripts/retranscribe-session.sh [--stage] [--diagnostics] [--check-only] <session-uuid | path/to/<uuid>.json> <output-dir>
#
#   --stage        stage the replacement (EARS_RETRANSCRIBE_STAGE=1)
#   --diagnostics  run with "Save local transcription diagnostics" and "Retain all
#                  captured audio" on, so the replacement carries fresh diagnostics
#                  (EARS_RETRANSCRIBE_DIAGNOSTICS=1)
#   --check-only   check the session and the output location, then exit without
#                  creating anything or running the test
#
# Optional environment, passed through to the test (Tests/EarsTests/SessionRetranscriptionTests.swift):
#   EARS_RETRANSCRIBE_LIBRARY          library a session UUID is looked up in
#                                      (default ~/Library/Application Support/Ears)
#   EARS_RETRANSCRIBE_MODEL_FOLDER     WhisperKit folder (default: the app's model setting)
#   EARS_RETRANSCRIBE_TIMEOUT_MINUTES  recovery timeout (default 240)
#   EARS_RETRANSCRIBE_LABEL            free-form label copied into run.json
#   EARS_RETRANSCRIBE_STAGE_KEEP_NAMES new speaker IDs that keep the pipeline's name
#
# The output directory receives run.json, session.json, transcript.txt, test.log,
# safety/ (before and after listings of the library and synced folders) and work-*/
# (copies of both tracks). It holds meeting text and audio: keep it out of the checkout
# and out of any synced folder. This script and the test both refuse the Ears library,
# the session's folder, the checkout, iCloud Drive (~/Library/Mobile Documents),
# ~/Library/CloudStorage, Google Drive folders and /Volumes/GoogleDrive* volumes, the
# app's synced transcript folder, any "Ears transcripts" folder, and anything inside a
# folder a File Provider syncs, which covers Desktop and Documents when they sync to
# iCloud. A sync tool that is none of these (a Dropbox folder outside
# ~/Library/CloudStorage, say) is not detected.
set -euo pipefail

usage() {
  echo "usage: Scripts/retranscribe-session.sh [--stage] [--diagnostics] [--check-only] <session-uuid | path/to/<uuid>.json> <output-dir>" >&2
  exit 2
}

STAGE=${EARS_RETRANSCRIBE_STAGE:-0}
DIAGNOSTICS=${EARS_RETRANSCRIBE_DIAGNOSTICS:-0}
CHECK_ONLY=0
positional=()
while (( $# )); do
  case "$1" in
    --stage) STAGE=1 ;;
    --diagnostics) DIAGNOSTICS=1 ;;
    --check-only) CHECK_ONLY=1 ;;
    -h|--help) usage ;;
    --) shift; positional+=("$@"); break ;;
    -*) echo "unknown option: $1" >&2; usage ;;
    *) positional+=("$1") ;;
  esac
  shift
done
(( ${#positional} == 2 )) || usage
SESSION=${positional[1]}
OUT=${positional[2]/#\~/$HOME}

REPO=${0:A:h:h}
APP_ROOT="$HOME/Library/Application Support/Ears"
LIBRARY=${EARS_RETRANSCRIBE_LIBRARY:-$APP_ROOT}
LIBRARY=${LIBRARY/#\~/$HOME}
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
SYNC_FOLDER=$(defaults read com.jonathan.ears EarsTranscriptSyncFolderPath 2>/dev/null || true)

if [[ "$SESSION" =~ '^[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$' ]]; then
  SESSION_FILE="$LIBRARY/Sessions/${(U)SESSION}.json"
else
  SESSION_FILE=${SESSION/#\~/$HOME}
fi
SESSION_FILE=${SESSION_FILE:A}
SESSION_DIR=${SESSION_FILE:h}
[[ -f "$SESSION_FILE" ]] || { echo "no saved session at $SESSION_FILE" >&2; exit 2; }

# The test repeats these checks after resolving every path.
OUT_ABS=${OUT:A}
for root in "$APP_ROOT" "$LIBRARY" "$SESSION_DIR" "$REPO" "$HOME/Library/CloudStorage" \
            "$HOME/Library/Mobile Documents" "$HOME/Google Drive" "$HOME/My Drive" \
            ${SYNC_FOLDER:+"$SYNC_FOLDER"}; do
  if [[ "$OUT_ABS/" == "${root:A}/"* ]]; then
    echo "refusing output inside $root: $OUT" >&2; exit 2
  fi
done
# Google Drive for desktop mounted each account as /Volumes/GoogleDrive or
# /Volumes/GoogleDrive-<id> before it moved to ~/Library/CloudStorage.
if [[ "$OUT_ABS/" == /Volumes/GoogleDrive*/* ]]; then
  echo "refusing output inside a Google Drive volume: $OUT" >&2; exit 2
fi
if [[ "$OUT_ABS/" == *"/Ears transcripts/"* ]]; then
  echo "refusing output inside an \"Ears transcripts\" folder: $OUT" >&2; exit 2
fi
# A folder a File Provider syncs carries this attribute on its root: iCloud Drive,
# Desktop and Documents when they sync to iCloud, and each CloudStorage account.
dir=$OUT_ABS
while :; do
  if [[ -e "$dir" ]] && xattr -p com.apple.file-provider-domain-id "$dir" >/dev/null 2>&1; then
    echo "refusing output inside $dir, which a File Provider syncs (iCloud Drive or a cloud storage account): $OUT" >&2; exit 2
  fi
  [[ "$dir" == / ]] && break
  dir=${dir:h}
done
if [[ "$STAGE" == 1 && -e "$OUT/stage" ]]; then
  echo "refusing to stage over an existing $OUT/stage; use a fresh output directory" >&2; exit 2
fi
if (( CHECK_ONLY )); then
  echo "output location accepted: $OUT_ABS (nothing was created)"
  exit 0
fi

mkdir -p "$OUT/safety"

# Existing directories, resolved, without any that sit inside another listed one.
outermost() {
  while IFS= read -r dir; do
    [[ -d "$dir" ]] && print -r -- "${dir:A}"
  done | sort -u | awk '{ for (i = 1; i <= n; i++) if (index($0, kept[i] "/") == 1) next; kept[++n] = $0; print }'
}

library_dirs() {
  print -rl -- "$APP_ROOT" "$LIBRARY" "$SESSION_DIR" | outermost
}

sync_dirs() {
  {
    [[ -n "$SYNC_FOLDER" ]] && print -r -- "$SYNC_FOLDER"
    for account in "$HOME"/Library/CloudStorage/*(N/); do
      find "$account/My Drive" -maxdepth 2 -type d -name "Ears transcripts" 2>/dev/null || true
    done
  } | outermost
}

snapshot() {  # $1 = before|after; metadata only, no file is opened
  : > "$OUT/safety/library-$1.txt"
  library_dirs | while IFS= read -r dir; do
    (cd "$dir" && find . -print0 | xargs -0 stat -f "$dir/%N|%z|%m|%Sp" | sort) >> "$OUT/safety/library-$1.txt"
  done
  : > "$OUT/safety/sync-$1.txt"
  sync_dirs | while IFS= read -r dir; do
    (cd "$dir" && find . -print0 | xargs -0 stat -f "$dir/%N|%z|%m" | sort) >> "$OUT/safety/sync-$1.txt"
  done
}

snapshot before
REVISION=$(git -C "$REPO" rev-parse HEAD)
[[ -z "$(git -C "$REPO" status --porcelain --untracked-files=no)" ]] || REVISION="$REVISION-dirty"

env_args=(
  EARS_RETRANSCRIBE_SESSION="$SESSION_FILE"
  EARS_RETRANSCRIBE_OUT="$OUT_ABS"
  EARS_RETRANSCRIBE_REVISION="$REVISION"
  EARS_RETRANSCRIBE_STAGE="$STAGE"
  EARS_RETRANSCRIBE_DIAGNOSTICS="$DIAGNOSTICS"
)
set +e
(
  cd "$REPO" &&
  env "${env_args[@]}" swift test -c release -Xswiftc -enable-testing --filter SessionRetranscriptionTests
) 2>&1 | tee "$OUT/test.log"
TEST_STATUS=${pipestatus[1]}
set -e
snapshot after

echo "test exit status: $TEST_STATUS"
# Repeated here so they are not lost in the test log: saved text the recovery has
# no counterpart for, and a topology change. They carry counts only, no meeting text.
grep -E '^RETRANSCRIBE_(STAGE_)?NOTE ' "$OUT/test.log" || true
if ! grep -q "RETRANSCRIBE_RESULT" "$OUT/test.log"; then
  echo "the re-transcription test did not run; see $OUT/test.log"
  (( TEST_STATUS != 0 )) || TEST_STATUS=1
fi
if diff -u "$OUT/safety/library-before.txt" "$OUT/safety/library-after.txt" > "$OUT/safety/library.diff"; then
  echo "Ears library: unchanged"
else
  echo "Ears library CHANGED during the run (a running Ears also writes there); see $OUT/safety/library.diff"
fi
if diff -u "$OUT/safety/sync-before.txt" "$OUT/safety/sync-after.txt" > "$OUT/safety/sync.diff"; then
  echo "Synced transcript folders: unchanged"
else
  echo "Synced transcript folders CHANGED during the run; see $OUT/safety/sync.diff"
fi
if [[ "$STAGE" == 1 && -d "$OUT/stage/library/Sessions" ]]; then
  echo "staged replacement: $OUT/stage (applying it is manual; see README.md)"
fi
exit $TEST_STATUS
