#!/usr/bin/env bash
# 60 s smoke run per target (seeds + dictionary, pinned to CPUs 0-1), from the synced source dir after hostman-build.sh.
#   FZ (default /work/fuzz-tescam)  SMOKE_SECONDS (60)  SMOKE_CPUS (0-1)  SMOKE_TARGETS (default: all in campaign.tsv)
# Writes $FZ/smoke/<target>.log and prints one summary line per target: execs/s, cov, ft, corpus size, crash files.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FZ="${FZ:-/work/fuzz-tescam}"
SECS="${SMOKE_SECONDS:-60}"
CPUS="${SMOKE_CPUS:-0-1}"
mkdir -p "$FZ/smoke" "$FZ/crashes"
printf '%-16s %8s %6s %6s %12s %s\n' target exec/s cov ft corpus crashes
while IFS=$'\t' read -r target workers max_len timeout_s rss_mb; do
  [ -n "$target" ] || continue
  if [ -n "${SMOKE_TARGETS:-}" ] && ! grep -qw "$target" <<<"$SMOKE_TARGETS"; then continue; fi
  corpus="$FZ/smoke/$target.corpus"; crashes="$FZ/crashes/$target"
  rm -rf "$corpus" "$crashes"; mkdir -p "$corpus" "$crashes"
  log="$FZ/smoke/$target.log"
  taskset -c "$CPUS" "$FZ/bin/$target" -max_total_time="$SECS" -max_len="$max_len" -timeout="$timeout_s" \
    -rss_limit_mb="$rss_mb" -dict="$HERE/dicts/$target.dict" -artifact_prefix="$crashes/" -print_final_stats=1 \
    "$corpus" "$HERE/seeds/$target" >"$log" 2>&1
  rc=$?
  done_line="$(grep -E '^#[0-9]+\s+DONE' "$log" | tail -1)"
  execs="$(sed -n 's/.*exec\/s: \([0-9]*\).*/\1/p' <<<"$done_line")"
  cov="$(sed -n 's/.*cov: \([0-9]*\).*/\1/p' <<<"$done_line")"
  ft="$(sed -n 's/.* ft: \([0-9]*\).*/\1/p' <<<"$done_line")"
  corp="$(sed -n 's/.*corp: \([0-9]*\/[0-9A-Za-z]*\).*/\1/p' <<<"$done_line")"
  total_execs="$(sed -n 's/^stat::number_of_executed_units: *//p' "$log" | tail -1)"
  avg="$(sed -n 's/^stat::average_exec_per_sec: *//p' "$log" | tail -1)"
  n_crash="$(find "$crashes" -type f \( -name 'crash-*' -o -name 'timeout-*' -o -name 'oom-*' -o -name 'leak-*' \) | wc -l)"
  printf '%-16s %8s %6s %6s %12s %s (rc=%s, units=%s, avg exec/s=%s)\n' "$target" "${execs:-?}" "${cov:-?}" "${ft:-?}" "${corp:-?}" "$n_crash" "$rc" "${total_execs:-?}" "${avg:-?}"
done < "$HERE/campaign.tsv"
