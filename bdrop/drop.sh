#!/bin/bash
# drop.sh BUCKET_DIR HOLD_DIR TOTAL DROP : rebuilds a warm bucket without the lines that hold "[php7:warn]" in second 1642698890.
# Runs as the splunk user. Changes nothing in the index; prints the move to make. Stops unless exactly DROP of TOTAL lines match.
set -euo pipefail
trap 'echo "drop.sh FAILED at line $LINENO"' ERR
umask 077; B=$1; W=$2/work-$(basename "$B"); SP=/opt/splunk/bin/splunk; mkdir -p "$W"
ROOT=$(dirname "$(dirname "$B")"); N=$( { ls -d "$ROOT"/db/*_*_* "$ROOT"/colddb/*_*_* 2>/dev/null || true; } | sed -E 's/.*_([0-9]+)(_[0-9A-F-]+)?$/\1/' | sort -n | tail -1); N=$((N+50))
$SP cmd exporttool "$B" "$W/all.csv" -csv >>"$W/log" 2>&1
python3 - "$W" "$N" "$(dirname "$B")" "$3" "$4" <<'P'
import csv, sys, math
csv.field_size_limit(10**9); w, n, dest, total, drop = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
o = dict(newline="", encoding="utf-8", errors="surrogateescape")
with open(w + "/all.csv", **o) as f: r = csv.reader(f); head = next(r); rows = list(r)
t, raw = head.index("_time"), head.index("_raw")
keep = [x for x in rows if not (int(float(x[t])) == 1642698890 and "[php7:warn]" in x[raw])]
assert (len(rows), len(rows) - len(keep)) == (total, drop), (len(rows), len(rows) - len(keep))
with open(w + "/keep.csv", "w", **o) as f: c = csv.writer(f, quoting=csv.QUOTE_ALL, lineterminator="\n"); c.writerow(head); c.writerows(keep)
ts = [float(x[t]) for x in keep]; open(w + "/to", "w").write(f"{dest}/db_{math.floor(max(ts))}_{math.floor(min(ts))}_{n}")
print("lines", len(rows), "dropped", len(rows) - len(keep), "kept", len(keep))
P
mkdir "$W/new"; out=$($SP cmd importtool "$W/new" "$W/keep.csv" 2>&1); grep -q "Successfully imported $(( $3 - $4 )) events" <<<"$out" || { echo "import: $out" | tail -3; exit 1; }
echo "ready: $W/new -> $(cat "$W/to")"
