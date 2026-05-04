#!/bin/bash
# run.sh – llama-bench NUMA migration experiment runner
# Mirrors apps/cachelib/run.sh and apps/gapbs/run.sh: same prologue/cleanup,
# same monitoring tools (mpstat, pgstat), same DAMON-steer integration.
#
# KV cache pages are placed on the remote NUMA node at startup via
# LLAMA_KV_NUMA_NODE.  If use_weights=1, model weights are also moved to
# the remote node (requires -mmp 0; adds significant startup latency for
# large BF16 models).  Migration back to local is driven by the tier policy.
#
# Usage:
#   ./run.sh <type> <threads> <model> [n_prompt] [n_gen] [reps] \
#            [use_weights] [prefix_dir] [damon_bw_mb_s] [damon_nr_kdamonds] [interval]
#
# Types:
#   0: NoTier   1: TPP   2: DAMON   3: Nomad   4: Colloid
#   6: ARMS     9: TIDE  10: Ripple-TPP         11: Ripple

set -o pipefail

export RIPPLE_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LLAMADIR="$(cd "$(dirname "$0")" && pwd)"
RSTDIR="$LLAMADIR/results"
NODE_NAME=$(hostname | awk -F. '{print $1}')

export LSOC=0
export RSOC=1

MB_WARMUP=60

source "$RIPPLE_ROOT/scripts/helpers.sh"

export TPP_DEMOTE_SCALE_FACTOR=500
export TPP_SCAN_SIZE_MB=512
export TPP_SCAN_PERIOD_MIN_MS=500
export TPP_SCAN_PERIOD_MAX_MS=500
export TPP_SCAN_DELAY_MS=100

export NOMAD_DEMOTE_SCALE_FACTOR=500
export NOMAD_SCAN_SIZE_MB=512
export NOMAD_SCAN_PERIOD_MIN_MS=500
export NOMAD_SCAN_PERIOD_MAX_MS=500
export NOMAD_SCAN_DELAY_MS=100

export RIPPLE_TPP_SCAN_SIZE_MB=16384

export PROLOGUE_OFFLINE_RSOC=0

# --------------------------------------------------------------------------
# Args
# --------------------------------------------------------------------------
if [ "$#" -lt 3 ]; then
  echo "Usage: $0 <type> <threads> <model> [n_prompt] [n_gen] [reps] [use_weights] [prefix_dir] [damon_bw_mb_s] [damon_nr_kdamonds] [interval]"
  echo ""
  echo "  type              Tier management policy"
  echo "  threads           CPU thread count for numactl pinning"
  echo "  model             Path to GGUF model file"
  echo "  n_prompt          Prompt token count (default: 512)"
  echo "  n_gen             Generation token count (default: 128)"
  echo "  reps              Number of bench repetitions (default: 30)"
  echo "  use_weights       Also move weights to remote node: 0|1 (default: 0)"
  echo "                    Implies -mmp 0; adds significant startup latency"
  echo "  prefix_dir        Optional result directory prefix"
  echo "  damon_bw_mb_s     DAMON migrate bandwidth budget in MB/s (default: 16384)"
  echo "  damon_nr_kdamonds Number of kdamond workers (default: 16)"
  echo "  interval          Print windowed t/s every N tokens to intra.log (default: 0=off)"
  echo ""
  echo "Types:"
  for k in $(echo "${!sysmap[@]}" | tr ' ' '\n' | sort -n); do
    echo "    $k: ${sysmap[$k]}"
  done
  exit 1
fi

ttype=$1
pthreads=$2
LB_MODEL=$3
LB_N_PROMPT=${4:-512}
LB_N_GEN=${5:-128}
LB_REPS=${6:-30}
LB_USE_WEIGHTS=${7:-1}
PREFIX_DIR=${8:-}
DAMON_BW_MB_S=${9:-16384}
DAMON_NR_KDAMONDS=${10:-16}
LB_INTERVAL=${11:-0}

LB_BIN="$LLAMADIR/build/bin/llama-bench"
TIME_SUFFIX=$(date +"%Y%m%d-%H%M%S")
DAMO_STEER_SCRIPT="$RIPPLE_ROOT/tier-sys/damon/damo-steer.sh"

# SIZE_MB: model file size, used for output directory naming.
SIZE_MB=$(( $(stat -c%s "$LB_MODEL") / 1048576 ))
MODEL_NAME=$(basename "$LB_MODEL" .gguf | sed 's/-[0-9]*-of-[0-9]*$//')

all_pids=()

# --------------------------------------------------------------------------
# Validate
# --------------------------------------------------------------------------
cps=$(cores_per_socket)
if (( pthreads < 1 || pthreads > cps )); then
  echo "threads[$pthreads] out of range 1..${cps}"
  exit 1
fi

if (( ttype == 2 )); then
  if ! [[ "$DAMON_BW_MB_S" =~ ^[0-9]+$ && "$DAMON_NR_KDAMONDS" =~ ^[0-9]+$ ]]; then
    echo "For DAMON type, damon_bw_mb_s and damon_nr_kdamonds must be positive integers"
    exit 1
  fi
fi

[[ -e "$LB_BIN" ]]            || { echo "llama-bench binary not found: $LB_BIN"; exit 1; }
[[ -e "$LB_MODEL" ]]          || { echo "model not found: $LB_MODEL"; exit 1; }
[[ -e "$DAMO_STEER_SCRIPT" ]] || { echo "DAMON steering script not found: $DAMO_STEER_SCRIPT"; exit 1; }
export DAMO_STEER_SCRIPT

# --------------------------------------------------------------------------
# Topology
# --------------------------------------------------------------------------
LSOC_CORES=$(node_cores "$LSOC")
RSOC_CORES=$(node_cores "$RSOC")
export RSOC_CORES

MB_CORES=$(core_slice "$LSOC_CORES" 2 $((pthreads + 1)))

DAMON_CORES=$(core_slice "$LSOC_CORES" $((pthreads + 2)))
if (( ttype == 2 )) && [[ -z "$DAMON_CORES" ]]; then
  echo "No remaining cores to pin DAMON kdamonds after benchmark core allocation"
  exit 1
fi
export DAMON_CORES DAMON_BW_MB_S DAMON_NR_KDAMONDS

echo "=== llama-bench Run Configuration ==="
echo "  type:             $ttype (${sysmap[$ttype]})"
echo "  threads:          $pthreads  (cpus $MB_CORES)"
echo "  model:            $LB_MODEL"
echo "  model_name:       $MODEL_NAME"
echo "  n_prompt:         $LB_N_PROMPT"
echo "  n_gen:            $LB_N_GEN"
echo "  reps:             $LB_REPS"
echo "  use_weights:      $LB_USE_WEIGHTS  (mmap=$(( 1 - LB_USE_WEIGHTS )))"
echo "  size_mb:          $SIZE_MB"
echo "  interval:         $LB_INTERVAL  (0=off; >0: windowed t/s every N tokens → intra.log)"
echo "  remote_numa:      $RSOC  (KV cache via LLAMA_KV_NUMA_NODE)"
if (( LB_USE_WEIGHTS )); then
  echo "  weights_numa:     $RSOC  (weights via LLAMA_WEIGHTS_NUMA_NODE, mmap disabled)"
fi
if (( ttype == 2 )); then
  echo "  damon_bw_mb_s:    $DAMON_BW_MB_S"
  echo "  damon_nr_kdamonds:$DAMON_NR_KDAMONDS"
  echo "  damon_pin_cores:  $DAMON_CORES"
fi
echo "======================================"

# --------------------------------------------------------------------------
# Prologue dispatch
# --------------------------------------------------------------------------
prologue() {
  prologue_base
  case "$ttype" in
    1)  setup_tpp        ;;
    2)  setup_damon      ;;
    3)  setup_nomad      ;;
    4)  setup_colloid    ;;
    6)  setup_arms       ;;
    9)  setup_tide       ;;
    10) setup_ripple_tpp ;;
    11) setup_ripple     ;;
  esac
}

trap "cleanup_base; exit" SIGINT SIGTERM

# --------------------------------------------------------------------------
# Main run
# --------------------------------------------------------------------------
run() {
  local output_dir
  output_dir=$(make_output_dir "llama-bench-${MODEL_NAME}")

  local pgf="${output_dir}/pgstat.log"
  local outf="${output_dir}/out.log"
  local intraf="${output_dir}/intra.log"
  local timef="${output_dir}/time.log"
  local sarf="${output_dir}/sar.log"
  local pgmapf="${output_dir}/pgmap.log"
  local zonef="${output_dir}/zone.log"

  truncate_logs "$outf" "$intraf" "$pgf" "$timef" "$sarf" "$pgmapf" "$zonef"

  local mmap_flag=$(( 1 - LB_USE_WEIGHTS ))

  {
    echo "type=$ttype (${sysmap[$ttype]})"
    echo "bench=llama-bench"
    echo "binary=$LB_BIN"
    echo "model=$LB_MODEL"
    echo "model_name=$MODEL_NAME"
    echo "n_prompt=$LB_N_PROMPT"
    echo "n_gen=$LB_N_GEN"
    echo "reps=$LB_REPS"
    echo "use_weights=$LB_USE_WEIGHTS"
    echo "mmap=$mmap_flag"
    echo "threads=$pthreads"
    echo "cpus=$MB_CORES"
    echo "size_mb=$SIZE_MB"
    echo "remote_numa=$RSOC"
    echo "kv_numa_node=$RSOC"
    if (( LB_USE_WEIGHTS )); then
      echo "weights_numa_node=$RSOC"
    fi
    echo "interval=$LB_INTERVAL"
    if [[ $ttype == 2 || $ttype == 11 || $ttype == 9 || $ttype == 6 ]]; then
      echo "damon_local_numa=$LSOC"
      echo "damon_remote_numa=$RSOC"
      echo "damon_bw_mb_s=$DAMON_BW_MB_S"
      echo "damon_nr_kdamonds=$DAMON_NR_KDAMONDS"
      echo "damon_pin_cores=$DAMON_CORES"
      echo "damon_steer_script=$DAMO_STEER_SCRIPT"
    fi
    echo "timestamp=$TIME_SUFFIX"
  } > "${output_dir}/config.txt"

  echo "START ..."
  prologue

  local start_time
  start_time=$(date +%s)

  start_mpstat "$sarf"

  local nomad_flag=0
  [[ $ttype == 3 ]] && nomad_flag=1
  start_pgstat "$pgf" "$zonef" "$pgmapf" "$nomad_flag"

  echo "Running llama-bench ..."

  local weights_env=()
  if (( LB_USE_WEIGHTS )); then
    weights_env=(env LLAMA_WEIGHTS_NUMA_NODE="$RSOC")
  fi

  local interval_flag=()
  if (( LB_INTERVAL > 0 )); then
    interval_flag=(--interval "$LB_INTERVAL")
  fi

  set -x
  numactl -C "$MB_CORES" \
    env LLAMA_KV_NUMA_NODE="$RSOC" \
    "${weights_env[@]}" \
    "$LB_BIN" \
      -m  "$LB_MODEL" \
      -p  "$LB_N_PROMPT" \
      -n  "$LB_N_GEN" \
      -r  "$LB_REPS" \
      -t  "$pthreads" \
      -mmp "$mmap_flag" \
      --no-warmup \
      -o  csv \
      "${interval_flag[@]}" \
  > "$outf" 2>"$intraf" &
  set +x

  local lb_pid=$!
  track_pid "$lb_pid"

  local est_runtime=$(( LB_REPS * 60 ))
  show_progress "$est_runtime" "${sysmap[$ttype]}" &
  track_pid $!

  if [[ $ttype == 2 || $ttype == 11 || $ttype == 9 || $ttype == 6 ]]; then
    sleep "$MB_WARMUP"
    start_damon_steer "$output_dir" --promote-only
  fi

  wait "$lb_pid"

  local end_time
  end_time=$(date +%s)
  echo "Elapsed time: $((end_time - start_time)) seconds" | tee "$timef"

  cleanup_base
  echo "Results written to: ${output_dir}"
}

main() {
  run
}

main
echo "DONE"
