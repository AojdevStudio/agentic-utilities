#!/usr/bin/env bash
# Tests Hush on the newest simulators. Usage: test.sh [iPhone|iPad ...]. Without a name it tests both.
set -euo pipefail
[[ $# -gt 0 ]] || set -- iPhone iPad
for family in "$@"; do
  [[ "$family" == iPhone || "$family" == iPad ]] || { echo "test.sh: unknown device '$family', use iPhone or iPad" >&2; exit 2; }
done
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null
if [[ ! -d .build/HushBridge.xcframework ]]; then
  scripts/build-bridge.sh
fi
xcodegen generate
mkdir -p .build/results
for family in "$@"; do
  destination=$(xcrun simctl list devices available -j | python3 -c '
import json,re,sys
family=sys.argv[1]
runtimes=json.load(sys.stdin)["devices"]
candidates=[]
for runtime, devices in runtimes.items():
    match=re.search(r"iOS-(\d+)-(\d+)(?:-(\d+))?$", runtime)
    if not match: continue
    version=tuple(int(part or 0) for part in match.groups())
    if version[0] < 17: continue
    candidates.extend((version, d["udid"]) for d in devices if d["name"].startswith(family))
if not candidates: raise SystemExit("No available "+family+" simulator")
print(max(candidates)[1])
' "$family")
  result=".build/results/${family}-$(date -u +%Y%m%dT%H%M%SZ).xcresult"
  settings=(-project Hush.xcodeproj -scheme Hush -destination "platform=iOS Simulator,id=$destination"
    -derivedDataPath .build/DerivedData CODE_SIGN_IDENTITY='-' CODE_SIGN_STYLE=Automatic)
  # A new simulator works on its first start for minutes. One look at the screen can take half a minute then,
  # and the first screen tests fail. So it starts before the build, and the tests wait for a quiet machine.
  xcrun simctl boot "$destination" 2>/dev/null || true
  xcodebuild build-for-testing "${settings[@]}"
  xcrun simctl bootstatus "$destination" -b >/dev/null
  cores=$(sysctl -n hw.ncpu)
  # The first start needs about 600 seconds of computing time on a fast Mac, so 3 slow cores can need 10 minutes.
  for _ in {1..72}; do
    load=$(LC_ALL=C sysctl -n vm.loadavg | awk '{print $2}')
    if awk -v now="$load" -v cores="$cores" 'BEGIN { exit !(now < cores) }'; then break; fi
    sleep 10
  done
  echo "test.sh: load $load on $cores cores, testing on $family. Busiest now:"
  ps -Ao pcpu,comm -r | sed -n '2,6p'
  xcodebuild test-without-building "${settings[@]}" -resultBundlePath "$result"
done
