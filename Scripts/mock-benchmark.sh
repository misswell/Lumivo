#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=$1
mkdir -p "$out"
python3 - "$out" <<'PY'
import json,hashlib,sys
from pathlib import Path
base=Path(sys.argv[1])
samples=Path('Packages/LumivoCore/Sources/CameraSimulator/Samples')
hashes=[hashlib.sha256(data).hexdigest() for data in [(samples/'frame1.jpg').read_bytes(),b'IIU\0'+b'fixture'*1000,(samples/'clip.mp4').read_bytes()]]
for name,n,variants in [('jpeg',100,[0]),('stress',500,[0]),('raw',50,[1]),('mixed',12,[0,1,2])]:
    data=[{'id':str(i),'variant':['originalJPEG','originalRAW','originalVideo'][v],'sha256':hashes[v]} for i in range(n) for v in variants]
    (base/(name+'-manifest.json')).write_text(json.dumps(data))
PY
python3 Tools/mock-camera/mock.py --port 18765 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
sleep .3
kill -0 "$pid"
for scene in jpeg raw mixed; do
  Scripts/benchmark.sh 127.0.0.1 "$out/$scene-manifest.json" "$out/$scene" --port 18765
done
bin="$(swift build --package-path Packages/LumivoCore -c release --show-bin-path)/LumivoProbe"
"$bin" benchmark --host 127.0.0.1 --port 18765 --manifest "$out/stress-manifest.json" --output "$out/stress" --report "$out/jpeg/stress.json"
for i in 1 2 3; do
  "$bin" benchmark --host 127.0.0.1 --port 18765 --manifest "$out/jpeg-manifest.json" --output "$out/pair$i" --report "$out/pair$i.json" --concurrency 2 --allow-experimental-concurrency --serial-evidence "$out/jpeg"
done
