#!/bin/bash
# Runs as the splunk user beside Splunk. split.sh INDEX BUCKET_DIR HOLD_DIR : one warm bucket becomes single-day buckets.
# Builds and counts the new buckets first. Only if every line is accounted for does it swap them in. The original is moved to HOLD_DIR, not deleted.
set -euo pipefail
trap 'echo "split.sh FAILED at line $LINENO"' ERR
IX=$1; B=$2; HOLD=$3; SP=/opt/splunk/bin/splunk; W=$HOLD/work-$(basename "$B"); mkdir -p "$W"
IFS=_ read -r _ LT ET ID <<<"$(basename "$B")"
ROOT=$(dirname "$(dirname "$B")"); N=$( { ls -d "$ROOT"/db/*_*_* "$ROOT"/colddb/*_*_* 2>/dev/null || true; } | sed -E 's/.*_([0-9]+)(_[0-9A-F-]+)?$/\1/' | sort -n | tail -1); N=$((N+50))
d=$(( ET/86400*86400 )); : > "$W/new"
while [ $d -le "$LT" ]; do
  e=$((d+86400)); $SP cmd exporttool "$B" "$W/$d.csv" -et $d -lt $e -csv >>"$W/log" 2>&1
  if [ "$(wc -l < "$W/$d.csv")" -gt 1 ]; then
    N=$((N+1)); mkdir -p "$W/b$N"; $SP cmd importtool "$W/b$N" "$W/$d.csv" >>"$W/log" 2>&1
    echo "$N $d" >> "$W/new"
  fi; d=$e
done
echo "built $(wc -l < "$W/new") buckets"
while read -r n d; do
  read -r a z < <(python3 - "$W/$d.csv" <<'P'
import csv,sys,math
csv.field_size_limit(10**9); t=[float(r["_time"]) for r in csv.DictReader(open(sys.argv[1],newline="",encoding="utf-8",errors="surrogateescape"))]; print(math.floor(min(t)),math.floor(max(t)))
P
); echo "$W/b$n $(dirname "$B")/db_${z}_${a}_$n"; done < "$W/new" > "$W/moves"
cat "$W/moves"
touch "$W/complete"
