#!/bin/bash
# Runs as the splunk user beside Splunk. split.sh INDEX BUCKET_DIR HOLD_DIR : one warm bucket becomes single-day (UTC) buckets in HOLD_DIR.
# Writes the list of moves only when the days' lines add up to the whole. Changes nothing in the index itself.
set -euo pipefail
trap 'echo "split.sh FAILED at line $LINENO"' ERR
IX=$1; B=$2; HOLD=$3; SP=/opt/splunk/bin/splunk; W=$HOLD/work-$(basename "$B"); mkdir -p "$W"
ROOT=$(dirname "$(dirname "$B")"); N=$( { ls -d "$ROOT"/db/*_*_* "$ROOT"/colddb/*_*_* 2>/dev/null || true; } | sed -E 's/.*_([0-9]+)(_[0-9A-F-]+)?$/\1/' | sort -n | tail -1); N=$((N+50))
$SP cmd exporttool "$B" "$W/all.csv" -csv >>"$W/log" 2>&1     # its -et and -lt are ignored with -csv, so split here
python3 - "$W" "$N" "$(dirname "$B")" <<'P'
import csv, sys, math
csv.field_size_limit(10**9); w, n, dest = sys.argv[1], int(sys.argv[2]), sys.argv[3]
o = dict(newline="", encoding="utf-8", errors="surrogateescape"); days = {}; total = 0
with open(w + "/all.csv", **o) as f:
    r = csv.reader(f); head = next(r); ti = head.index("_time")
    for row in r:
        t = float(row[ti]); d = int(t // 86400); total += 1
        if d not in days: days[d] = [open(f"{w}/{d}.csv", "w", **o), None, t, t, 0]; days[d][1] = csv.writer(days[d][0], quoting=csv.QUOTE_ALL, lineterminator="\n"); days[d][1].writerow(head)
        x = days[d]; x[1].writerow(row); x[2] = min(x[2], t); x[3] = max(x[3], t); x[4] += 1
for x in days.values(): x[0].close()
assert sum(x[4] for x in days.values()) == total
with open(w + "/plan", "w") as f:
    for d in sorted(days): n += 1; x = days[d]; f.write(f"{d} {n} {x[4]} {dest}/db_{math.floor(x[3])}_{math.floor(x[2])}_{n}\n")
print("lines", total, "days", len(days))
P
: > "$W/moves.part"
while read -r d n c to; do
  mkdir -p "$W/b$n"; out=$($SP cmd importtool "$W/b$n" "$W/$d.csv" 2>&1); echo "$out" >> "$W/log"
  grep -q "Successfully imported $c events" <<<"$out" || { echo "day $d: wanted $c lines, got: $(grep -i import <<<"$out")"; exit 1; }
  echo "$W/b$n $to" >> "$W/moves.part"
done < "$W/plan"
mv "$W/moves.part" "$W/moves"; touch "$W/complete"; echo "complete: $(wc -l < "$W/moves") buckets"
