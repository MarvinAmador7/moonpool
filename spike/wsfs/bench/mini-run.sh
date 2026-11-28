#!/bin/bash
# One measurement run on the benchmark host, under its lock.
#   mini-run.sh MODE PART...        output goes to ~/moonpool-spike/fs/results/MODE-PARTS-<time>.out
# Refuses while PerfLoop runs; waits for ~/moonpool-spike/.bench-lock (reports a lock older than 30 minutes
# instead of taking it); releases the lock and destroys its VMs when it ends.
set -u
B=~/moonpool-spike
export MOONPOOL_HOME=$B/home MP=$B/bin/mp FUSE_DEBS=$B/fs/debs
if pgrep -fl perfloop >/dev/null; then echo "perfloop is running; not starting"; exit 3; fi
until mkdir $B/.bench-lock 2>/dev/null; do
  age=$(( $(date +%s) - $(stat -f %m $B/.bench-lock) ))
  if [ $age -gt 1800 ]; then echo "lock is $age s old; not taking it"; exit 4; fi
  sleep 30
done
trap 'rmdir $B/.bench-lock' EXIT
out=$B/fs/results/$1-$(echo "${@:2}" | tr ' :,' '___')-$(date +%H%M%S).out
start=$(date +%s)
python3 $B/fs/wsfs/bench/wsbench.py "$@" > "$out" 2>&1
echo "held the lock $(( $(date +%s) - start )) s; vms left: $($MP vm list | grep -c '"name"')" >> "$out"
cat "$out"
