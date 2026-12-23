#!/bin/bash
# Bare-metal TP=2 launcher for the GLM-5.3-Flash DGX-Sparks-1104 recipe —
# start.sh's rank lines replicated without Docker (docker/Dockerfile stages are
# already reproduced by scripts/baremetal/build-tf-glm-w3.sh; this script only
# launches). Works from any clone of this repo: paths derive from the script's
# location, or override with REPO_DIR and W3_ROOT.
#   rank 1: ssh to WORKER (spark-a8cf), setsid-detached
#   rank 0: here (spark-6708), setsid-detached, then /health poll + smoke
# Path mapping vs the Docker layout: /model -> MODEL_DIR, /dflash2 -> DFLASH2_DIR,
# /state/home -> CACHE_DIR; codecs + libnccl live in prefix/native/lib.
# Container-only steps deliberately not replicated: fingerprint handshake
# (env is identical by construction here), NFS volumes, docker restart policy.
set -uo pipefail
REPO="${REPO_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
TFROOT="${W3_ROOT:-/opt/inference/tf-glm-w3}"
PFX=$TFROOT/prefix
STATE=$REPO/.state
LOGD=$TFROOT/logs
RUN=$LOGD/current
LOCK=$TFROOT/serve.lock
STOP_SCRIPT="${W3_STOP:-$(dirname -- "${BASH_SOURCE[0]}")/stop-tf-glm-pair-w3.sh}"

source "$REPO/scripts/config.sh" || exit 1
# W3: the engine binary comes from THIS build's prefix, never local.sh's
# (local.sh's TF_BIN names the served build for instant rollback).
TF_BIN="$TFROOT/prefix/native/bin/tensorfold-native"
# Loopback bind like the v148 launcher: the pair is fronted by llama-swap on
# this box; direct LAN access needs an API key story first (1.3.0 has no
# bind gate, so this is a deliberate launcher choice, not an engine one).
HOST="${TF_W3_HOST:-127.0.0.1}"

[ -x "$TF_BIN" ] || { echo "E_BIN: $TF_BIN missing"; exit 1; }
[ -f "$TFROOT/BUILD-DONE" ] || { echo "E_BUILD: $TFROOT/BUILD-DONE missing"; exit 1; }
[ -n "$WORKER" ] || { echo "E_WORKER: WORKER unset in local.sh"; exit 1; }
[ -d "$MODEL_DIR" ] || { echo "E_MODEL: $MODEL_DIR missing"; exit 1; }
[ -d "$DFLASH2_DIR" ] || { echo "E_DFLASH2: $DFLASH2_DIR missing"; exit 1; }
n_idx=$(python3 -c "import json;print(len(set(json.load(open('$MODEL_DIR/model.safetensors.index.json'))['weight_map'].values())))" 2>/dev/null || echo 0)
n_have=$(ls "$MODEL_DIR"/model-*.safetensors 2>/dev/null | wc -l)
[ "$n_idx" = "$n_have" ] && [ "$n_idx" != "0" ] || { echo "E_MODEL: shards $n_have/$n_idx present"; exit 1; }

mkdir -p "$STATE" "$RUN" "$CACHE_DIR"
exec 9>"$LOCK"
flock -n 9 || { echo "E_LOCK: a start is already running"; exit 1; }

# Either/or runtime: the pair holds ~100 GiB/rank — BOTH rosters must be idle.
# llama-swap cannot evict a proxy entry, so a busy roster must block the start.
roster_busy(){  # reads llama-swap /running JSON on stdin -> prints 1 if any model running
  python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
    r = d.get("running", d) if isinstance(d, dict) else d
    print(1 if r else 0)
except Exception: print(1)'  # fail-closed: an unreadable roster must not admit a ~100 GiB/rank start
}
if [ "$(curl -s -m 3 127.0.0.1:8080/running | roster_busy)" != "0" ]; then
  echo "E_LOCAL_BUSY: this box's llama-swap has a model loaded — unload it first (llama-swap cannot evict the pair on a roster request)"; exit 1
fi
wload=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$WORKER" 'curl -s -m 3 localhost:8080/running' 2>/dev/null)
if [ "$(printf '%s' "$wload" | roster_busy)" != "0" ]; then
  echo "E_WORKER_BUSY: worker llama-swap has a model loaded"; exit 1
fi

bits(){ case "$1" in bf16) echo 16;; q8) echo 8;; q6) echo 6;; q4) echo 4;; *) echo "$1";; esac; }
DENSE_BITS=$(bits "$DENSE"); HEAD_BITS=$(bits "$HEAD")

# CONTEXT=auto: ask for CONTEXT_MAX; the engine refuses with figures if it
# cannot fit, and this launcher walks a ladder instead of restarting itself.
CTX=${CONTEXT_RESOLVED:-$CONTEXT_MAX}

THINK_FLAG=--no-thinking
[[ "$THINKING" != 1 ]] || THINK_FLAG=--thinking

SERVE_ARGS=(--name "$SERVED_NAME" --host "$HOST" --port "$PORT" --context "$CTX"
  --parallel "$PARALLEL" --max-tokens "$MAX_TOKENS" --kv-cache "$KV" --no-update-check
  $THINK_FLAG --reasoning-effort "$REASONING_EFFORT"
  --vision --vision-max-images "$VISION_MAX_IMAGES"
  --drafter "$DFLASH2_DIR" --drafter-bits "$DRAFTER_BITS"
  --prompt-cache-gib "$PROMPT_CACHE_GIB"
  $SERVE_EXTRA_ARGS)

BASE_ENV=(
  HOME="$CACHE_DIR" HF_HUB_OFFLINE=1 TENSORFOLD_NO_UPDATE_CHECK=1 TENSORFOLD_NO_LIVE=1
  CUDA_DEVICE_ORDER=PCI_BUS_ID CUDA_VISIBLE_DEVICES=0
  TENSORFOLD_MEMORY_RESERVE_GIB="$MEMORY_RESERVE_GIB"
  TF_GLM_DENSE_BITS="$DENSE_BITS" TF_GLM_HEAD_BITS="$HEAD_BITS"
  TF_GLM_CLEAR_THINKING="$CLEAR_THINKING" TF_KV_PAGES="$KV_PAGES"
  TF_GLM_CE_EXCHANGE="$CE_EXCHANGE" TF_GLM_ABSORB_MMA="$ABSORB_MMA" TF_GLM_W8A8="$W8A8"
  TF_CUDA_DEVICE=0 TF_GLM_WORLD="$TP" NCCL_COMM_ID="$FABRIC_SELF:$NCCL_PORT"
  TF_ROCE=1 TF_ROCE_MAX_KB="$ROCE_MAX_KB" TF_ROCE_HCA="${TF_ROCE_HCA}"
  TF_BIN="$TF_BIN" TF_REPO="$TF_REPO" TF_REF="$TF_REF"
  # Shipped knobs (2026-12-23 A/B, sha 5b1ec129 unchanged): request-starts
  # prompt cuts — warm turn resumes at the previous turn's end (turn-2 wall
  # 1.09 s -> 0.36 s at 40k; ~2.5 s -> sub-second at 150k) — and ring prefill
  # reduce (C=4 +7-8%). Cold pp/tg unchanged. Refused with TF_KV_SHARE>0 or
  # --learn-conversations (neither is set by this launcher).
  TF_GLM_REQUEST_STARTS="${TF_GLM_REQUEST_STARTS-1}"
  TF_GLM_PREFILL_REDUCE="${TF_GLM_PREFILL_REDUCE-ring}"
  TENSORFOLD_PREFILL_SHARE="$PREFILL_SHARE"
  TF_PROMPT_CACHE_FIRST=1 TF_GLM_L2PF="$L2PF" TF_EXTRA_EOS="$EXTRA_EOS"
  NCCL_MIN_NCHANNELS="$NCCL_CHANNELS" NCCL_MAX_NCHANNELS="$NCCL_CHANNELS"
  LD_LIBRARY_PATH="$PFX/native/lib"
)

# Generic passthrough: any exported TF_*/TENSORFOLD_*/NCCL_* var (opt arms,
# TENSORFOLD_API_KEY, ...) reaches both ranks by name, like the recipe does.
declare -A _seen=()
for _e in "${BASE_ENV[@]}"; do _seen[${_e%%=*}]=1; done
while IFS= read -r _k; do
  case "$_k" in TF_*|TENSORFOLD_*|NCCL_*)
    [[ -n "${_seen[$_k]:-}" ]] || { BASE_ENV+=("$_k=${!_k}"); _seen[$_k]=1; } ;;
  esac
done < <(compgen -e | LC_ALL=C sort)

# rank-specific placement (rocep1s0f0 + GID 3 validated on BOTH boxes)
R1_ENV=(TF_GLM_RANK=1 NCCL_SOCKET_IFNAME="$NCCL_SOCKET_IFNAME" NCCL_IB_HCA="${TF_ROCE_HCA}" NCCL_IB_GID_INDEX="${NCCL_IB_GID_INDEX}")
R0_ENV=(TF_GLM_RANK=0 NCCL_SOCKET_IFNAME="$NCCL_SOCKET_IFNAME" NCCL_IB_HCA="${TF_ROCE_HCA}" NCCL_IB_GID_INDEX="${NCCL_IB_GID_INDEX}")

# --- worker: engine prefix (rank 1 runs TF_BIN there; ~1.3 GB over the rail) ---
# Synced on EVERY start: a stale worker binary must be impossible (the engine
# refuses ranks whose program digests differ; existence-only checks race rebuilds).
echo "$(date '+%F %T') syncing engine prefix to $WORKER"
ssh -o BatchMode=yes "$WORKER" "mkdir -p /opt/inference/tf-glm-w3"
rsync -a --delete --info=stats1 -e "ssh -o BatchMode=yes" "$PFX/" "$WORKER:/opt/inference/tf-glm-w3/prefix/" \
  || { echo "E_SYNC: prefix rsync to $WORKER failed"; exit 1; }
ssh -o BatchMode=yes "$WORKER" "$TF_BIN" --version || { echo "E_BIN: worker $TF_BIN not runnable"; exit 1; }

# --- worker weights: sync checkpoint + drafter over the CX7 rail if needed ---
sync_worker(){
  local src=$1 dst=$2 w_have h_have
  w_have=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$WORKER" "ls '$dst'/model*.safetensors 2>/dev/null | wc -l" 2>/dev/null || echo 0)
  h_have=$(ls "$src"/model*.safetensors 2>/dev/null | wc -l)
  if [ "$w_have" != "$h_have" ]; then
    echo "$(date '+%F %T') syncing $(basename "$src") to $WORKER ($h_have shards) over the CX7 rail"
    ssh -o BatchMode=yes "$WORKER" "mkdir -p '$dst'"
    rsync -a --delete --info=stats1 -e "ssh -o BatchMode=yes" "$src/" "$WORKER:$dst/" \
      || { echo "E_SYNC: rsync to $WORKER failed"; exit 1; }
  fi
}
sync_worker "$MODEL_DIR" "$WORKER_MODEL_DIR"
sync_worker "$DFLASH2_DIR" "$WORKER_DFLASH2_DIR"

# --- rank 1 on the worker (first; it retries its line to rank 0 for 300 s) ---
ssh -o BatchMode=yes -o ConnectTimeout=10 "$WORKER" "mkdir -p $LOGD/rank1"
R1_CMD="env"
for a in "${BASE_ENV[@]}" "${R1_ENV[@]}"; do R1_CMD+=" $(printf '%q' "$a")"; done
R1_CMD+=" $(printf '%q' "$TF_BIN") serve $(printf '%q' "$WORKER_MODEL_DIR")"
for s in "${SERVE_ARGS[@]}"; do R1_CMD+=" $(printf '%q' "$s")"; done
ssh -o BatchMode=yes "$WORKER" "setsid nohup $R1_CMD >> $LOGD/rank1/serve.log 2>&1 < /dev/null & echo started" \
  || { echo "E_START: rank 1 launch failed on $WORKER"; exit 1; }
echo "$(date '+%F %T') rank 1 launched on $WORKER"
sleep 5
ssh -o BatchMode=yes "$WORKER" 'pgrep -f "[t]ensorfold-native serve" >/dev/null' \
  || { echo "E_START: rank 1 not running on $WORKER (see $LOGD/rank1/serve.log)"; exit 1; }

# --- rank 0 here (local: array expansion, no %q — values must arrive literal) ---
setsid nohup env "${BASE_ENV[@]}" "${R0_ENV[@]}" "$TF_BIN" serve "$MODEL_DIR" "${SERVE_ARGS[@]}" \
  >> "$RUN/rank0.log" 2>&1 < /dev/null &
echo "$(date '+%F %T') rank 0 launched here; waiting for /health"

# --- memguard (README "memory guard"): stop the pair when a rank stays low ---
if [[ "$MEMGUARD" == 1 ]]; then
(
  exec 9>&-
  under_here=0; under_there=0; there=999; tick=0
  while sleep "$MEMGUARD_INTERVAL_S"; do
    tick=$((tick+1))
    here=$(awk '/MemAvailable/{print $2*1024/1073741824}' /proc/meminfo)
    if (( tick % 5 == 0 )); then
      there=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$WORKER" \
        'awk "/MemAvailable/{print \$2*1024/1073741824}" /proc/meminfo' 2>/dev/null || echo 999)
    fi
    awk "BEGIN{exit !($here < $MEMGUARD_FLOOR_GIB)}" && under_here=$((under_here+1)) || under_here=0
    awk "BEGIN{exit !($there < $MEMGUARD_FLOOR_GIB)}" && under_there=$((under_there+1)) || under_there=0
    if (( under_here * MEMGUARD_INTERVAL_S >= MEMGUARD_HOLD_S )) \
       || (( under_there * MEMGUARD_INTERVAL_S >= MEMGUARD_HOLD_S )); then
      echo "$(date '+%F %T') memguard: floor breach (here=${here}GiB there=${there:-?}GiB) — stopping pair" >> "$RUN/memguard.log"
      "$STOP_SCRIPT" >> "$RUN/memguard.log" 2>&1
      exit 0
    fi
  done
) >> "$RUN/memguard.log" 2>&1 &
echo $! > "$RUN/memguard.pid"
else
  echo "$(date '+%F %T') memguard disabled (MEMGUARD=$MEMGUARD)"
fi

# --- health wait --------------------------------------------------------------
for i in $(seq 1 $(( WAIT_TIMEOUT / 5 ))); do
  if curl -sf -m 3 "127.0.0.1:$PORT/health" >/dev/null 2>&1; then
    echo "$(date '+%F %T') LIVE: /health OK after $((i*5)) s"
    curl -s -m 5 "127.0.0.1:$PORT/v1/models" | head -c 400; echo
    exit 0
  fi
  ssh -o BatchMode=yes "$WORKER" 'pgrep -f "[t]ensorfold-native serve" >/dev/null' \
    || { echo "E_RANK1_DIED: see $LOGD/rank1/serve.log"; tail -5 "$RUN/rank0.log"; exit 1; }
  if ! pgrep -f "[t]ensorfold-native serve" >/dev/null; then
    echo "E_RANK0_DIED:"; tail -20 "$RUN/rank0.log"; exit 1
  fi
  sleep 5
done
echo "E_TIMEOUT: /health not OK after $WAIT_TIMEOUT s"; tail -20 "$RUN/rank0.log"; exit 1
