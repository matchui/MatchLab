#!/usr/bin/env bash
set -euo pipefail

# Build & install Match Lab iPad app via Bazel (simulator or connected iPad).
#
#   match/lab/build-ipad.sh                    # build for iPad simulator
#   match/lab/build-ipad.sh --device           # build & install to connected iPad
#   match/lab/build-ipad.sh --device <udid>    # build & install to specific device

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

if [[ ! -f match/lab/Resources/agent.js ]]; then
  (cd match/lab/agent && npm run build)
fi

bazel="$(command -v bazelisk || command -v bazel)"
mode="simulator"
device_udid=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)
      mode="device"
      if [[ ${2-} && ${2-} != --* ]]; then device_udid="$2"; shift; fi
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

if [[ "$mode" == "device" ]]; then
  "$bazel" build //match/lab:MatchLab --ios_multi_cpus=arm64
  built="$("$bazel" cquery //match/lab:MatchLab --ios_multi_cpus=arm64 --output=files 2>/dev/null | head -n 1)"
  staging="$repo_root/build/bazel-ios/match-lab-device"
  rm -rf "$staging"
  mkdir -p "$staging"
  if [[ -d "$built" ]]; then
    mkdir -p "$staging/Payload"
    cp -Rc "$built" "$staging/Payload/MatchLab.app"
    chmod -R u+w "$staging/Payload/MatchLab.app"
  else
    unzip -q "$built" -d "$staging"
  fi
  app="$staging/Payload/MatchLab.app"
  [[ -d "$app" ]] || { echo "no Payload/MatchLab.app in $staging" >&2; exit 1; }

  if [[ -z "$device_udid" ]]; then
    device_udid="$(xcrun devicectl list devices 2>/dev/null \
      | awk '/available \(paired\)/ && /iPad/ { for (i=1;i<=NF;i++) if ($i == "(UDID)") { print $(i-1); exit } }')"
  fi
  [[ -n "$device_udid" ]] || { echo "no paired iPad found; pass --device <udid>" >&2; exit 2; }

  echo "==> installing $app to iPad $device_udid"
  install_log="$(xcrun devicectl device install app --device "$device_udid" "$app" 2>&1)" || true
  echo "$install_log"
  if ! grep -q "App installed" <<<"$install_log"; then
    echo "install FAILED" >&2
    exit 1
  fi
  xcrun devicectl device process launch --device "$device_udid" com.onlytrails.matchlab || true
else
  "$bazel" build //match/lab:MatchLab \
    --ios_multi_cpus=sim_arm64 \
    --define=ot_simulator=1 \
    --define=apple.experimental.tree_artifact_outputs=1 \
    --features=apple.skip_codesign_simulator_bundles
fi
