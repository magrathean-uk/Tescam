#!/usr/bin/env bash
# 60 s smoke run per target (seeds + dictionary, pinned to CPUs 0-1), after fuzz/build.sh.
#   FZ (default ~/.cache/tescam-fuzz)  SMOKE_SECONDS (60)  SMOKE_CPUS (0-1)  SMOKE_TARGETS (default: all in campaign.tsv)
# Writes $FZ/smoke/<target>.log and prints one summary line per target: execs/s, cov, ft, corpus size, crash files.
# Crash files go to a new folder per run, $FZ/crashes/<target>/<time>-<process>, and earlier ones are kept.
# A binary that is missing or was not built from the sources of this checkout is refused (fuzz/provenance.py).
# Exit status: 0 only when every target ran, executed at least one unit and found nothing; 1 for a crash, a failed or an
# empty run; 2 when nothing could be started.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FZ="${FZ:-$HOME/.cache/tescam-fuzz}"
SECS="${SMOKE_SECONDS:-60}"
CPUS="${SMOKE_CPUS:-0-1}"
RUN="$(date -u +%Y%m%dT%H%M%SZ)-$$"
failed=0
ran=0
selected() { [ -z "${SMOKE_TARGETS:-}" ] || grep -qw "$1" <<<"$SMOKE_TARGETS"; }

command -v taskset >/dev/null || { echo "smoke: taskset is missing (package util-linux)" >&2; exit 2; }
while IFS=$'\t' read -r target _; do
  [ -n "$target" ] && selected "$target" || continue
  python3 -I "$HERE/provenance.py" check "$FZ/bin/$target" || { echo "smoke: $target was not run" >&2; exit 2; }
done < "$HERE/campaign.tsv"

mkdir -p "$FZ/smoke" "$FZ/crashes"
printf '%-16s %8s %6s %6s %12s %s\n' target exec/s cov ft corpus crashes
while IFS=$'\t' read -r target workers max_len timeout_s rss_mb; do
  [ -n "$target" ] && selected "$target" || continue
  ran=$((ran + 1))
  corpus="$FZ/smoke/$target.corpus"; crashes="$FZ/crashes/$target/$RUN"
  rm -rf "$corpus"; mkdir -p "$corpus" "$crashes"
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
  if [ "$rc" -ne 0 ] || [ "$n_crash" -ne 0 ] || [ "${total_execs:-0}" -eq 0 ]; then
    failed=1
    echo "smoke: $target failed, see $log and $crashes" >&2
  else
    rmdir "$crashes" 2>/dev/null
  fi
done < "$HERE/campaign.tsv"
if [ "$ran" -eq 0 ]; then echo "smoke: no target matches SMOKE_TARGETS" >&2; exit 2; fi
exit "$failed"
