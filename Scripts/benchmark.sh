#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
host=$1
manifest=$2
out=$3
shift 3
swift build --package-path Packages/LumivoCore -c release --product LumivoProbe
bin="$(swift build --package-path Packages/LumivoCore -c release --show-bin-path)/LumivoProbe"
mkdir -p "$out"
for i in 1 2 3; do
  "$bin" benchmark --host "$host" --manifest "$manifest" --output "$out/round$i" --report "$out/$i.json" --concurrency 1 "$@"
done
python3 - "$out" <<'PY'
from pathlib import Path
import statistics,json,sys,csv
base=Path(sys.argv[1])
reports=[json.loads((base/f'{i}.json').read_text()) for i in range(1,4)]
assert all(r['sha256']==reports[0]['sha256'] for r in reports)
keys=['date','model','firmware','bytes','seconds','MBps','p50','p95','verifiedAgainstManifest']
with (base/'summary.csv').open('w') as f:
    writer=csv.DictWriter(f,fieldnames=keys,extrasaction='ignore')
    writer.writeheader()
    writer.writerows(reports)
print('median MB/s',statistics.median(r['MBps'] for r in reports))
PY
