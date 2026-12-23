#!/bin/bash
# Campaign 6 — engine-pin A/B: TensorFold 1.3.0+16 recipe patches (served build,
# /opt/inference/tf-glm) against TF tip 59dd1fe8b v1.4.8 unpatched
# (/opt/inference/tf-glm-v148). Two arms, same harness, greedy + answer sha.
# Carries the campaign 4/5 fixes: per-arm serve-log truncation, convergent
# worker_free, bench-fail logging, stop waits for both ranks.
# The pair serves from local.sh either way (dual-HCA fabric, DFlash2@4).
set -u
TFROOT=/opt/inference/tf-glm
RES=$V148/opt/results
mkdir -p "$RES"
QUICK_SIZES="8192 65536"
J=$V148/opt/journal.log
WORKER="${WORKER:?set WORKER to the worker rank-0 ssh alias}"

worker_free(){
  local busy
  for i in 1 2 3 4 5 6; do
    busy=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$WORKER" \
      'curl -s -m 3 localhost:8080/running' 2>/dev/null | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); r=d.get("running", d)
    print(",".join(sorted({e.get("model","?") for e in r})) if isinstance(r,list) else ("1" if r else "0"))
except Exception: print("0")')
    [ "$busy" = "0" ] || [ -z "$busy" ] && return 0
    for m in $(echo "$busy" | tr ',' ' '); do
      echo "$(date '+%F %T') worker busy ($m) — unloading" >> "$J"
      ssh -o BatchMode=yes "$WORKER" "curl -s \"localhost:8080/unload?model=$m\"" >/dev/null 2>&1
    done
    sleep 8
  done
  echo "$(date '+%F %T') worker_free: WORKER-STILL-BUSY after 6 passes" >> "$J"
  return 0
}

run_arm(){  # $1 name, $2 serve script, rest = VAR=value overrides (exported env beats local.sh)
  local name=$1 serve=$2; shift 2
  local -a earm=("$@")
  echo "$(date '+%F %T') ARM-BEGIN $name serve=$serve overrides: $*" >> "$J"
  [ -x "$serve" ] || { echo "$(date '+%F %T') ARM-SKIP $name: no serve script" >> "$J"; return 0; }
  worker_free
  # a live pair (any tree) holds its serve lock via inherited fd — stop all
  # three trees' pairs first; each stop is idempotent and waits for exit
  "$REPO_ROOT/scripts/baremetal/stop-tf-glm-pair-w3.sh" >> "$TFROOT/opt/prestop-$name.out" 2>&1
  : > "$TFROOT/opt/serve-$name.out"
  if [ ${#earm[@]} -gt 0 ]; then
    setsid nohup env "${earm[@]}" "$serve" >> "$TFROOT/opt/serve-$name.out" 2>&1 < /dev/null &
  else
    setsid nohup "$serve" >> "$TFROOT/opt/serve-$name.out" 2>&1 < /dev/null &
  fi
  local live=0 i
  for i in $(seq 1 60); do
    if grep -q "LIVE:" "$TFROOT/opt/serve-$name.out" 2>/dev/null; then live=1; break; fi
    if grep -q "^E_" "$TFROOT/opt/serve-$name.out" 2>/dev/null; then break; fi
    sleep 5
  done
  if [ "$live" = "1" ]; then
    echo "$(date '+%F %T') ARM-LIVE $name after $((i*5))s" >> "$J"
    : > "$RES/$name.md"
    if SIZES="$QUICK_SIZES" "$TFROOT/bench-tf-glm.sh" "$RES/$name.md" \
        >> "$TFROOT/opt/bench-$name.out" 2>&1; then
      echo "$(date '+%F %T') ARM-BENCH-DONE $name" >> "$J"
      { echo "## $name"; tail -n +4 "$RES/$name.md"; echo; } >> "$RES/SUMMARY-v148.md"
    else
      echo "$(date '+%F %T') ARM-BENCH-FAIL $name" >> "$J"
      echo "## $name — BENCH-FAIL" >> "$RES/SUMMARY-v148.md"
    fi
  else
    echo "$(date '+%F %T') ARM-DEAD $name: $(tail -2 "$TFROOT/opt/serve-$name.out" 2>/dev/null | tr '\n' ' ')" >> "$J"
    echo "## $name — DEAD" >> "$RES/SUMMARY-v148.md"
  fi
  # the arm's own stop: the old launcher's memguard pid lives in the old tree
  local stop="$REPO_ROOT/scripts/baremetal/stop-tf-glm-pair-w3.sh"
  [[ "$serve" == "$TFROOT/serve-tf-glm-pair.sh" ]] && stop="$TFROOT/stop-tf-glm-pair.sh"
  "$stop" >> "$TFROOT/opt/stop-$name.out" 2>&1
  sleep 12
}

echo "$(date '+%F %T') CAMPAIGN6-BEGIN (old 1.3.0+16p vs tip 59dd1fe8b) arms=${ARMS:-OLD_BASE,V148}" >> "$J"
case "${ARMS:-OLD_BASE,V148}" in *OLD_BASE*) run_arm OLD_BASE "$REPO_ROOT/scripts/baremetal/serve-tf-glm-pair-w3.sh";; esac
if [ -f "$TFROOT/BUILD-DONE" ]; then
  case "${ARMS:-OLD_BASE,V148}" in *V148*) run_arm V148 "$REPO_ROOT/scripts/baremetal/serve-tf-glm-pair-w3.sh";; esac
  case "${ARMS:-OLD_BASE,V148}" in *WARM*) run_arm V148_WARM "$REPO_ROOT/scripts/baremetal/serve-tf-glm-pair-w3.sh";; esac
  case "${ARMS:-OLD_BASE,V148}" in *PROF*) run_arm V148_PROF "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DFLASH2_PROF=1" "TF_GLM_DFLASH2_LOG=64";; esac
  case "${ARMS:-OLD_BASE,V148}" in *GRAPHS*) run_arm V148_GRAPHS "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_GRAPHS=1";; esac
  case "${ARMS:-OLD_BASE,V148}" in *EDGE0*) run_arm EDGE0 "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DFLASH2_PROF=1" "TF_GLM_DRAFT_EDGE=0";; esac
  case "${ARMS:-OLD_BASE,V148}" in *EDGE2*) run_arm EDGE2 "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DFLASH2_PROF=1" "TF_GLM_DRAFT_EDGE=2";; esac
  case "${ARMS:-OLD_BASE,V148}" in *BETA07*) run_arm BETA07 "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DFLASH2_PROF=1" "TF_GLM_DRAFT_BETA=0.7";; esac
  case "${ARMS:-OLD_BASE,V148}" in *BETA15*) run_arm BETA15 "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DFLASH2_PROF=1" "TF_GLM_DRAFT_BETA=1.5";; esac
  case "${ARMS:-OLD_BASE,V148}" in *DBITS8*) run_arm DBITS8 "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DFLASH2_PROF=1" "DRAFTER_BITS=8";; esac
  case "${ARMS:-OLD_BASE,V148}" in *COPYSHER*) run_arm COPYSHER "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DFLASH2_PROF=1" "TF_GLM_COPIES=1" "TF_GLM_COPY_SHARE=1";; esac
  case "${ARMS:-OLD_BASE,V148}" in *PSTEP0*) run_arm PSTEP0 "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_PROMPT_STEPS=0";; esac
  case "${ARMS:-OLD_BASE,V148}" in *CHUNK4K*) run_arm CHUNK4K "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DRAFT_EDGE=0";; esac
  case "${ARMS:-OLD_BASE,V148}" in *ONESYNC*) run_arm ONESYNC "$V148/serve-tf-glm-pair-v148.sh" "TF_GLM_DRAFT_EDGE=0" "TF_GLM_DFLASH2_ONE_SYNC=1";; esac
  case "${ARMS:-OLD_BASE,V148}" in *W3*|*REQSTARTS*|*RING*|*VIDEOTOK*|*L2PF0*|*INDEXCUDA*|*EDGE0*|*ONESYNC*|*OLD_BASE*|*V148*|*WARM*|*PROF*|*GRAPHS*|*EDGE2*|*BETA*|*DBITS*|*COPYSHER*|*PSTEP0*|*CHUNK4K*|*ONESYNC*) :;; esac
  # arms: W3 (stock), REQSTARTS, RING, VIDEOTOK -- each on the w3 launcher
  case "${ARMS:-W3}" in *W3*)        run_arm W3        "$REPO_ROOT/scripts/baremetal/serve-tf-glm-pair-w3.sh";; esac
  case "${ARMS:-W3}" in *REQSTARTS*) run_arm REQSTARTS "$REPO_ROOT/scripts/baremetal/serve-tf-glm-pair-w3.sh" "TF_GLM_REQUEST_STARTS=1";; esac
  case "${ARMS:-W3}" in *RING*)      run_arm RING      "$REPO_ROOT/scripts/baremetal/serve-tf-glm-pair-w3.sh" "TF_GLM_PREFILL_REDUCE=ring";; esac
  case "${ARMS:-W3}" in *VIDEOTOK*)  run_arm VIDEOTOK  "$REPO_ROOT/scripts/baremetal/serve-tf-glm-pair-w3.sh" "SERVE_EXTRA_ARGS=--top-k 20 --vision-video-tokens 64";; esac
else
  echo "$(date '+%F %T') ARM-SKIP V148: BUILD-DONE missing" >> "$J"
  echo "## V148 — SKIPPED (no build)" >> "$RES/SUMMARY-v148.md"
fi
echo "$(date '+%F %T') CAMPAIGN6-DONE" >> "$J"
echo "campaign6 done $(date -u '+%T')UTC"
