#!/bin/bash
# Warm-turn probe for the GLM-5.3-Flash pair: turn 1 = cold ~40k-token prompt
# in a conversation; turn 2 = a short follow-up on the same conversation.
# Reports turn-2 cached_tokens (the resume point), uncached remainder and wall.
# Mirrors issue #77's longctx methodology at a smaller size (1M-ctx pair, the
# 4096-token grid means turn 2 re-prefills up to 4095 tokens on stock).
set -u
PORT=8888
TOKENS="${TOKENS:-40000}"
OUT=${1:-/tmp/tf-warm.md}
URL="http://127.0.0.1:$PORT/v1/chat/completions"
MODEL=$(curl -s "http://127.0.0.1:$PORT/v1/models" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"][0]["id"])' 2>/dev/null)
[ -n "$MODEL" ] || { echo "no model on :$PORT"; exit 1; }
TMP=$(mktemp /tmp/tf-warm.XXXXXX)
echo "# warm-turn probe — $(date -u '+%F %T')Z — model=$MODEL turn1~${TOKENS}tok" >> "$OUT"

python3 - "$URL" "$MODEL" "$TOKENS" "$TMP" "$OUT" <<'PY'
import json, sys, time, urllib.request
url, model, tokens, tmp, out = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
cons = "bdfgklmnprstvz"; vowels = "aeiou"
import random
random.seed(11)
words = ["".join(random.choice(cons) + random.choice(vowels) for _ in range(random.choice((2, 2, 3)))) for _ in range(int(tokens / 2.1) + 8)]
filler = " ".join(random.choice(words) for _ in range(len(words)))
msgs = [{"role": "user", "content": "Read and remember this list quietly, reply with just OK: " + filler}]

def post(messages, mx):
    b = json.dumps({"model": model, "messages": messages, "max_tokens": mx,
                    "temperature": 0, "stream": False}).encode()
    req = urllib.request.Request(url, data=b, headers={"Content-Type": "application/json"})
    t0 = time.time()
    r = json.load(urllib.request.urlopen(req, timeout=3600))
    dt = time.time() - t0
    u = r.get("usage", {})
    cached = (u.get("prompt_tokens_details") or {}).get("cached_tokens") or 0
    return dt, u.get("prompt_tokens", 0), cached, (r["choices"][0]["message"]["content"] or "")[:40], r["choices"][0].get("finish_reason")

dt1, p1, c1, txt1, fin1 = post(msgs, 4)            # turn 1: cold
msgs.append({"role": "assistant", "content": "OK"})
msgs.append({"role": "user", "content": "How many items were in the list? One word."})
dt2, p2, c2, txt2, fin2 = post(msgs, 16)           # turn 2: warm resume
line = ("| turn1 cold | %d tok | %.2f s | cached %d | %s | \n| turn2 warm | %d tok | %.2f s | cached %d (uncached %d) | %s %s |\n"
        % (p1, dt1, c1, fin1, p2, dt2, c2, p2 - c2, fin2, repr(txt2)))
print(line)
open(out, "a").write(line)
PY
rm -f "$TMP"
echo "done — $OUT"
