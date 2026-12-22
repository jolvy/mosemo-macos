#!/bin/bash
# Mosemo.app을 빌드해 "Janus Local"로 서명하고 /Applications에 설치한다. 앱의 업데이트 버튼도 이 스크립트를 쓴다.
#   ./scripts/install-mac.sh          지금 작업 폴더의 코드로 설치
#   install-mac.sh check              (앱) origin/main에 새 커밋이 없으면 0, 있으면 10
#   install-mac.sh prepare            (앱) 별도 clone에서 origin/main을 빌드해 둔다
#   install-mac.sh apply [PID]        (앱) PID가 끝나면 빌드해 둔 앱으로 교체하고 다시 켠다
# MOSEMO_APP·MOSEMO_STATE·MOSEMO_REMOTE·MOSEMO_LOG·MOSEMO_NO_OPEN은 시험할 때 바꾼다.
set -euo pipefail

APP="${MOSEMO_APP:-/Applications/Mosemo.app}"
STATE="${MOSEMO_STATE:-$HOME/Library/Application Support/io.mosemo.app/updater}"
LOG="${MOSEMO_LOG:-$HOME/Library/Logs/mosemo-update.log}"
REMOTE="${MOSEMO_REMOTE:-git@github.com:jolvy/mosemo-macos.git}"
IDENTITY="Janus Local"
SOURCE="$STATE/source"
STAGED="$STATE/staged/Mosemo.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister
export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=10"

plist() { plutil -extract "$1" raw "$APP/Contents/Info.plist" 2>/dev/null; }

fetch() {
  [[ -d "$SOURCE/.git" ]] || git clone "$REMOTE" "$SOURCE"
  git -C "$SOURCE" fetch origin main
}

# $1 저장소를 빌드해 STAGED에 서명된 앱을 만든다
build() {
  local repo="$1" url product
  url="$(plist MosemoAPIBaseURL || true)"
  url="${MOSEMO_API_BASE_URL:-$url}"
  [[ -n "$url" ]] || { echo "API 주소가 없습니다. MOSEMO_API_BASE_URL을 지정하세요." >&2; exit 1; }
  xcodebuild -project "$repo/Mosemo.xcodeproj" -scheme Mosemo -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath "$STATE/derived" \
    MOSEMO_API_BASE_URL="$url" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" build
  product="$STATE/derived/Build/Products/Debug/Mosemo.app"
  rm -rf "$STAGED"
  mkdir -p "$(dirname "$STAGED")"
  ditto "$product" "$STAGED"
  # 같은 URL scheme을 가진 빌드 산출물이 로그인 콜백을 받지 않게 한다
  "$LSREGISTER" -u "$product" || true
  mkdir -p "$STAGED/Contents/Resources"
  cp "$repo/scripts/install-mac.sh" "$STAGED/Contents/Resources/"
  plutil -replace MosemoInstalledCommit -string "$(git -C "$repo" rev-parse HEAD)" "$STAGED/Contents/Info.plist"
  codesign --force --sign "$IDENTITY" --preserve-metadata=entitlements "$STAGED"
  codesign --verify --deep --strict "$STAGED"
}

apply() {
  local pid="${1:-}" i
  if [[ -n "$pid" ]]; then
    for ((i = 0; i < 120; i++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.5
    done
  fi
  if pgrep -f "$APP/Contents/MacOS/Mosemo" >/dev/null; then
    echo "Mosemo가 아직 실행 중입니다." >&2
    return 1
  fi
  codesign --verify --deep --strict "$STAGED"
  rm -rf "$STATE/previous.app"
  [[ ! -d "$APP" ]] || mv "$APP" "$STATE/previous.app"
  if ! { ditto "$STAGED" "$APP" && codesign --verify --deep --strict "$APP"; }; then
    rm -rf "$APP"
    [[ ! -d "$STATE/previous.app" ]] || mv "$STATE/previous.app" "$APP"
    return 1
  fi
  "$LSREGISTER" -u "$STAGED" || true
  rm -rf "$STAGED"
  "$LSREGISTER" -f "$APP" || true
}

# 본문을 함수로 감싼다. 교체 중에 이 파일이 바뀌거나 사라져도 이미 다 읽은 뒤다
main() {
  local command="${1:-install}"
  mkdir -p "$STATE" "$(dirname "$LOG")"
  if [[ "$command" != install ]]; then
    exec >>"$LOG" 2>&1
    echo "== $(date '+%F %T') $command"
  fi
  case "$command" in
    check)
      fetch
      local commit
      commit="$(plist MosemoInstalledCommit || true)"
      git -C "$SOURCE" merge-base --is-ancestor origin/main "$commit" && exit 0
      git -C "$SOURCE" cat-file -e origin/main:scripts/install-mac.sh || exit 11
      exit 10
      ;;
    prepare)
      fetch
      git -C "$SOURCE" cat-file -e origin/main:scripts/install-mac.sh || exit 11
      git -C "$SOURCE" checkout --force --detach origin/main
      build "$SOURCE"
      ;;
    apply)
      trap '' HUP
      rm -f "$STATE/failed"
      if ! (set -e; apply "${2:-}"); then
        touch "$STATE/failed"
      fi
      [[ -n "${MOSEMO_NO_OPEN:-}" ]] || open "$APP"
      ;;
    install)
      build "$(cd "$(dirname "$0")/.." && pwd)"
      if [[ "$APP" == /Applications/Mosemo.app ]] && pgrep -x Mosemo >/dev/null; then
        osascript -e 'tell application id "io.mosemo.app" to quit'
        for ((i = 0; i < 20; i++)); do pgrep -x Mosemo >/dev/null || break; sleep 0.5; done
      fi
      apply
      rm -f "$STATE/failed"
      [[ -n "${MOSEMO_NO_OPEN:-}" ]] || open "$APP"
      echo "설치됨: $APP"
      ;;
    *)
      echo "알 수 없는 명령: $command" >&2
      exit 2
      ;;
  esac
}

main "$@"; exit
