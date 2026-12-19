#!/usr/bin/env bash
# CI only, after a failure: prints the faulting thread of each crash report the runner wrote, so a test that crashed
# the test process shows where.
set -uo pipefail
for f in ~/Library/Logs/DiagnosticReports/*.ips; do
  [ -f "$f" ] || continue
  echo "== $f"
  python3 - "$f" <<'PY'
import json, sys
lines = open(sys.argv[1]).read().split("\n", 1)
report = json.loads(lines[1])
print(report.get("exception"), report.get("termination", {}).get("indicator"))
images = report.get("usedImages", [])
thread = report["threads"][report.get("faultingThread", 0)]
for frame in thread["frames"][:30]:
    image = images[frame["imageIndex"]].get("name", "?") if frame.get("imageIndex") is not None else "?"
    print(f'  {image:32} {frame.get("symbol", hex(frame.get("imageOffset", 0)))}')
PY
done
