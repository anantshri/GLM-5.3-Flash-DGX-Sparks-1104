#!/bin/bash
# Stop the bare-metal GLM-5.3-Flash TP=2 pair: memguard first (so it cannot
# re-stop), then rank 0 here, then rank 1 on the worker; waits for BOTH sides
# to exit before returning (a lingering rank 1 would collide with a fast
# restart), hard-kill as the last resort. Bracket-pattern pkill (footgun list).
set -u
TFROOT="${W3_ROOT:-/opt/inference/tf-glm-w3}"
RUN=$TFROOT/logs/current
WORKER="${WORKER:?set WORKER to the worker rank-0 ssh alias}"

# memguard first so it does not re-stop anything
[ -f "$RUN/memguard.pid" ] && kill "$(cat "$RUN/memguard.pid")" 2>/dev/null
rm -f "$RUN/memguard.pid"

pkill -f "[t]ensorfold-native serve" 2>/dev/null
ssh -o BatchMode=yes -o ConnectTimeout=10 "$WORKER" 'pkill -f "[t]ensorfold-native serve"' 2>/dev/null

for i in $(seq 1 15); do
  pgrep -f "[t]ensorfold-native serve" >/dev/null 2>&1 || break
  sleep 2
done
if pgrep -f "[t]ensorfold-native serve" >/dev/null 2>&1; then
  pkill -9 -f "[t]ensorfold-native serve" 2>/dev/null
fi
for i in $(seq 1 15); do
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$WORKER" 'pgrep -f "[t]ensorfold-native serve" >/dev/null' 2>/dev/null || break
  sleep 2
done
if ssh -o BatchMode=yes "$WORKER" 'pgrep -f "[t]ensorfold-native serve" >/dev/null' 2>/dev/null; then
  ssh -o BatchMode=yes "$WORKER" 'pkill -9 -f "[t]ensorfold-native serve"' 2>/dev/null
fi
echo "$(date '+%F %T') pair stopped"
