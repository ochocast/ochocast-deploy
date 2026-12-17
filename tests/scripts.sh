#!/usr/bin/env bash
# Tests the chart's scripts (queue relay, transcription controller, FFmpeg scaler) against fake services, over TLS
# with the certificate the chart generates, and the settings contract/check.py finds in application
# sources. Needs helm and Python 3.11+. No cluster, no Docker.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
helm template t charts/ochocast --set host=live.example.org --set ingress.tls.enabled=true \
  --set objectStorage.endpoint=https://s3.example.org --set objectStorage.existingSecret=s3 \
  --set transcoding.enabled=true --set transcription.enabled=true >"$tmp/render.yaml"
python3 - "$tmp" <<'EOF'
import base64, re, sys
tmp = sys.argv[1]
text = open(f"{tmp}/render.yaml").read()
doc = next(d for d in text.split("\n---") if "name: t-ochocast-internal-tls" in d)
for key in ("ca.crt", "tls.crt", "tls.key"):
    value = re.search(rf"^  {re.escape(key)}: (\S+)$", doc, re.M).group(1)
    open(f"{tmp}/{key}", "wb").write(base64.b64decode(value))
EOF
TLS_DIR=$tmp TMP_DIR=$tmp python3 tests/scripts_test.py
