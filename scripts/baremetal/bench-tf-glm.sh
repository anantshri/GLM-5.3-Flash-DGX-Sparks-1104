#!/bin/bash
# pp/tg bench v2 for the GLM-5.3-Flash TensorFold pair (127.0.0.1:8888).
# v2 fixes vs v1: (1) prompt passed via temp FILE, not argv — ≥32K-token
# prompts hit the kernel "Argument list too long" limit; (2) tg measured from
# usage.completion_tokens / wall (SSE chunks are multi-token under DFlash2 and
# under-count); (3) caches nvidia-smi clocks/thermals beside the table.
set -u
PORT=8888
SIZES="${SIZES:-2048 4096 8192 16384 32768 65536 131072 262144 400000 640000}"
TG_TOKENS=512
OUT=${1:-/tmp/tf-glm-bench.md}
TMP=$(mktemp /tmp/tfglm-prompt.XXXXXX)
URL="http://127.0.0.1:$PORT/v1/chat/completions"
MODEL=$(curl -s "http://127.0.0.1:$PORT/v1/models" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"][0]["id"])' 2>/dev/null)
[ -n "$MODEL" ] || { echo "no model on :$PORT"; exit 1; }
echo "# GLM-5.3-Flash TP=2 pair bench v2 — $(date -u '+%F %T')Z — model=$MODEL" >> "$OUT"
nvidia-smi --query-gpu=clocks.gr,clocks.mem,temperature.gpu,power.draw --format=csv,noheader 2>/dev/null | sed 's/^/gpu: /' >> "$OUT"

gen_prompt(){  # $1 = target tokens; writes json prompt OBJECT to $TMP
  python3 - "$1" "$TMP" <<'PY'
import json, random, sys
random.seed()
cons = "bdfgklmnprstvz"; vowels = "aeiou"
words = ["".join(random.choice(cons) + random.choice(vowels) for _ in range(random.choice((2, 2, 3)))) for _ in range(1800)]
n = int(int(sys.argv[1]) / 2.1) + 8   # measured ~2.1 tok/word for this pool (2048->2726, 640000->829094); cap target <= 490000 for the 1,048,576 ctx limit
obj = {"model": "", "max_tokens": 1, "stream": False,
       "messages": [{"role": "user", "content": "Read once: " + " ".join(random.choice(words) for _ in range(n))}]}
open(sys.argv[2], "w").write(json.dumps(obj))
PY
}

pp_row(){  # $1 = target size label
  local T=$1 line cached ntok
  for _try in 1 2; do
    gen_prompt "$T"
    line=$(python3 - "$URL" "$TMP" <<'PY'
import json, sys, time, urllib.request
url, path = sys.argv[1], sys.argv[2]
body = open(path, "rb").read()
req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
t0 = time.time()
r = json.load(urllib.request.urlopen(req, timeout=3600))
dt = time.time() - t0
u = r.get("usage", {})
det = (u.get("prompt_tokens_details") or {}).get("cached_tokens")
cached = 0 if det is None else det
print("%.2f %s %s" % (dt, cached, u.get("prompt_tokens", 0)))
PY
) || { echo "  pp probe failed (T=$T)"; sleep 3; continue; }
    read -r _wall cached ntok <<< "$line"
    if [ "$cached" != "0" ]; then echo "  retry T=$T: cached_tokens=$cached"; sleep 3; continue; fi
    python3 -c "print('| prefill | ~$T | %s | %.0f | %s s | |' % ('$ntok', float('$ntok')/float('$_wall'), '$_wall'))" >> "$OUT"
    return
  done
  echo "| prefill | ~$T | FAILED | - | - | - |" >> "$OUT"
}

tg_row(){  # $1 = streams; exact tokens from usage, wall from client
  python3 - "$URL" "$1" "$TG_TOKENS" "$MODEL" >> "$OUT" <<'PY'
import json, sys, time, threading, urllib.request
url, C, mx, MODEL_ID = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
cons = "bdfgklmnprstvz"; vowels = "aeiou"
import random
random.seed(7)
words = ["".join(random.choice(cons) + random.choice(vowels) for _ in range(random.choice((2, 2, 3)))) for _ in range(600)]
prompt = "Write a short story that uses every one of these words: " + " ".join(words[:120])
body = json.dumps({"model": "", "max_tokens": mx, "stream": False,
                   "messages": [{"role": "user", "content": prompt}]}).encode()
res = [None] * C
errs = []
def run(i):
    try:
        b = json.loads(body); b["model"] = MODEL_ID; b["temperature"] = 0
        req = urllib.request.Request(url, data=json.dumps(b).encode(), headers={"Content-Type": "application/json"})
        t0 = time.time()
        r = json.load(urllib.request.urlopen(req, timeout=3600))
        txt = r["choices"][0]["message"]["content"] or ""
        import hashlib
        res[i] = (r["usage"]["completion_tokens"], time.time() - t0,
                  r["choices"][0].get("finish_reason"), hashlib.sha256(txt.encode()).hexdigest()[:8])
    except Exception as e:
        errs.append("stream%d %s: %s" % (i, type(e).__name__, str(e)[:80]))
ts = [threading.Thread(target=run, args=(i,)) for i in range(C)]
wall0 = time.time()
[t.start() for t in ts]; [t.join() for t in ts]
if errs:
    print("| tg%d | C=%d | FAILED | %d/%d streams errored | - | %s |" % (
        mx, C, len(errs), C, "; ".join(errs)[:160]))
    raise SystemExit
tot = sum(r[0] for r in res if r)
wall = max((r[1] for r in res if r), default=0)
fin = ",".join(str(r[2]) for r in res if r)
shas = ",".join(str(r[3]) for r in res if r)
print("| tg%d | C=%d | %d tok | %.1f tok/s total | %.1f s | finish %s sha %s |" % (
    mx, C, tot, tot / wall if wall else 0, wall, fin, shas))
PY
}

{
  echo "| metric | target | actual tok | rate | time | extra |"
  echo "|---|---|---|---|---|---|"
} >> "$OUT"
for T in $SIZES; do pp_row "$T"; done
tg_row 1
tg_row 4
rm -f "$TMP"
nvidia-smi --query-gpu=clocks.gr,clocks.mem,temperature.gpu,power.draw --format=csv,noheader 2>/dev/null | sed 's/^/gpu-after: /' >> "$OUT"
echo "done — $OUT"
