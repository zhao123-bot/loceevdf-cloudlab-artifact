#!/bin/bash
set -u

REPEATS="${LOCEEVDF_REPEATS:-20}"
DUR="${LOCEEVDF_DUR:-90}"
TS="$(date +%Y%m%d_%H%M%S)"
ROOT="$HOME/loceevdf_results/v8_c6420_formal_${TS}"
DBG="/sys/kernel/debug/loceevdf"

mkdir -p "$ROOT"/{logs,counters,summary,env,packages}

log() {
  echo "[$(date '+%F %T')] $*" | tee -a "$ROOT/logs/main.log"
}

need_sudo() {
  if ! sudo -n true 2>/dev/null; then
    echo "ERROR: sudo requires password. Run sudo -v first, then rerun this script."
    exit 1
  fi
}

mount_debugfs() {
  sudo mount -t debugfs none /sys/kernel/debug 2>/dev/null || true
  if ! sudo test -d "$DBG"; then
    echo "ERROR: $DBG does not exist or cannot be accessed by sudo."
    echo "uname -r:"
    uname -r
    echo "debugfs root:"
    sudo ls -ld /sys/kernel/debug 2>/dev/null || true
    echo "dmesg loceevdf:"
    dmesg | grep -i loceevdf | tail -20 || true
    exit 1
  fi
}

write_knob() {
  local k="$1"
  local v="$2"
  if sudo test -e "$DBG/$k"; then
    echo "$v" | sudo tee "$DBG/$k" >/dev/null
  fi
}

read_knobs() {
  local outfile="$1"
  sudo sh -c '
  for f in enable alpha_ns cost_local cost_cxl cost_ndp synthetic_mode rollback_enable trace_enable deadline_enable slice_enable tr_auto_enable tr_state tr_high_rq tr_low_rq tr_stable_cycles lag_adjust_count slice_adjust_count deadline_adjust_count guard_rollback_count guard_clamp_count last_rollback_reason tr_degrade_count tr_recover_count tr_pingpong_block_count; do
    printf "%s=" "$f"
    cat /sys/kernel/debug/loceevdf/$f 2>/dev/null || echo NA
  done
  ' > "$outfile"
}

policy_default_off() {
  write_knob enable 0
  write_knob alpha_ns 0
  write_knob synthetic_mode 0
  write_knob deadline_enable 0
  write_knob slice_enable 0
  write_knob tr_auto_enable 0
  write_knob trace_enable 0
}

policy_full_on() {
  write_knob enable 1
  write_knob alpha_ns 1000000
  write_knob cost_local 1000
  write_knob cost_cxl 1800
  write_knob cost_ndp 700
  write_knob synthetic_mode 1
  write_knob rollback_enable 1
  write_knob deadline_enable 1
  write_knob slice_enable 1
  write_knob tr_auto_enable 1
  write_knob trace_enable 0
}

policy_deadline_slice_only() {
  write_knob enable 1
  write_knob alpha_ns 1000000
  write_knob cost_local 1000
  write_knob cost_cxl 1800
  write_knob cost_ndp 700
  write_knob synthetic_mode 1
  write_knob rollback_enable 1
  write_knob deadline_enable 1
  write_knob slice_enable 1
  write_knob tr_auto_enable 0
  write_knob trace_enable 0
}

policy_tr_auto_only() {
  write_knob enable 1
  write_knob alpha_ns 1000000
  write_knob cost_local 1000
  write_knob cost_cxl 1800
  write_knob cost_ndp 700
  write_knob synthetic_mode 1
  write_knob rollback_enable 1
  write_knob deadline_enable 0
  write_knob slice_enable 0
  write_knob tr_auto_enable 1
  write_knob trace_enable 0
}

apply_policy() {
  local p="$1"
  case "$p" in
    default_off) policy_default_off ;;
    full_on) policy_full_on ;;
    deadline_slice_only) policy_deadline_slice_only ;;
    tr_auto_only) policy_tr_auto_only ;;
    *) echo "Unknown policy $p"; exit 1 ;;
  esac
  sleep 1
}

run_workload() {
  local policy="$1"
  local workload="$2"
  local rep="$3"
  local prefix="${policy}_${workload}_r${rep}"
  local before="$ROOT/counters/${prefix}_before.txt"
  local after="$ROOT/counters/${prefix}_after.txt"
  local out="$ROOT/logs/${prefix}.txt"

  read_knobs "$before"
  log "RUN policy=${policy} workload=${workload} rep=${rep}"

  if [ "$workload" = "stream_free" ]; then
    stress-ng --stream 16 --timeout "${DUR}s" --metrics-brief 2>&1 | tee "$out"
  elif [ "$workload" = "mixed" ]; then
    stress-ng --cpu 16 --vm 8 --vm-bytes 2G --timeout "${DUR}s" --metrics-brief 2>&1 | tee "$out"
  elif [ "$workload" = "cpu_only" ]; then
    stress-ng --cpu 32 --timeout "${DUR}s" --metrics-brief 2>&1 | tee "$out"
  else
    echo "Unknown workload $workload" | tee "$out"
    return 1
  fi

  read_knobs "$after"
  echo "${policy},${workload},${rep},${out},${before},${after}" >> "$ROOT/summary/run_index.csv"
}

save_env() {
  uname -a > "$ROOT/env/uname_a.txt"
  uname -r > "$ROOT/env/uname_r.txt"
  cat /proc/cmdline > "$ROOT/env/proc_cmdline.txt"
  lscpu > "$ROOT/env/lscpu.txt"
  numactl -H > "$ROOT/env/numactl_H.txt" 2>&1 || true
  cat /proc/sys/kernel/numa_balancing > "$ROOT/env/numa_balancing.txt"
  cat /sys/kernel/mm/transparent_hugepage/enabled > "$ROOT/env/thp_enabled.txt"
  cat /sys/kernel/mm/transparent_hugepage/defrag > "$ROOT/env/thp_defrag.txt"
  dmesg | grep -i loceevdf > "$ROOT/env/dmesg_loceevdf.txt" 2>&1 || true
  read_knobs "$ROOT/env/debugfs_initial.txt"
}

cleanup() {
  log "Cleanup: disabling LocEEVDF knobs"
  policy_default_off || true
  read_knobs "$ROOT/env/debugfs_final_after_cleanup.txt" || true
}
trap cleanup EXIT

main() {
  need_sudo
  mount_debugfs

  sudo sysctl -w kernel.numa_balancing=0 | tee "$ROOT/env/set_numa_balancing.log"
  echo never | sudo tee /sys/kernel/mm/transparent_hugepage/enabled > "$ROOT/env/set_thp_enabled.log"
  echo never | sudo tee /sys/kernel/mm/transparent_hugepage/defrag > "$ROOT/env/set_thp_defrag.log"

  save_env
  echo "policy,workload,rep,log,before_counter,after_counter" > "$ROOT/summary/run_index.csv"

  POLICIES="default_off full_on deadline_slice_only tr_auto_only"
  WORKLOADS="stream_free mixed cpu_only"

  for rep in $(seq 1 "$REPEATS"); do
    for policy in $POLICIES; do
      apply_policy "$policy"
      read_knobs "$ROOT/counters/${policy}_rep${rep}_policy_state.txt"
      for workload in $WORKLOADS; do
        run_workload "$policy" "$workload" "$rep"
        sleep 2
      done
    done
  done

  policy_default_off
  read_knobs "$ROOT/env/debugfs_disabled_end.txt"

  log "Creating final package"
  cd "$HOME"
  tar -czf "loceevdf_c6420_v8_formal_${TS}.tar.gz" "loceevdf_results/v8_c6420_formal_${TS}"
  sha256sum "loceevdf_c6420_v8_formal_${TS}.tar.gz" > "loceevdf_c6420_v8_formal_${TS}.sha256.txt"
  cp "loceevdf_c6420_v8_formal_${TS}.sha256.txt" "$ROOT/packages/"
  ls -lh "loceevdf_c6420_v8_formal_${TS}.tar.gz" | tee "$ROOT/packages/package_ls.txt"
  cat "loceevdf_c6420_v8_formal_${TS}.sha256.txt" | tee "$ROOT/packages/package_sha256.txt"
  log "DONE root=$ROOT"
}

main "$@"
