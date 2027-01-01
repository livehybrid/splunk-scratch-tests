#!/bin/bash
set -uo pipefail
PW=Scratch-Pass-1; U=https://localhost:8089; : > results.md; BAD=0; HT=11111111-2222-3333-4444-555555555555
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }
expect(){ if [ "$2" = "$3" ]; then log "PASS $1 ($2)"; else log "FAIL $1: wanted '$3', got '$2'"; BAD=1; fi; }
docker pull -q splunk/splunk:10.9.0
docker run -d --name box --hostname box -p 8089:8089 -p 8088:8088 -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW -e SPLUNK_HEC_TOKEN=$HT splunk/splunk:10.9.0 >/dev/null
for i in $(seq 1 90); do [ "$(docker inspect -f '{{.State.Health.Status}}' box)" = healthy ] && break; sleep 5; done
X(){ docker exec -u splunk box bash -c "$1"; }
S(){ docker exec -u splunk box /opt/splunk/bin/splunk search "$1" -earliest_time 0 -maxout 0 -auth admin:$PW -output csv 2>/dev/null | tail -n +2 | tr -d '"' | tr '\n' ' ' | sed 's/ $//'; }
curl -sk -o /dev/null -w 'index %{http_code}\n' -u admin:$PW $U/services/data/indexes -d name=weblog
curl -sk -o /dev/null -w 'hec %{http_code}\n' -u admin:$PW $U/servicesNS/nobody/splunk_httpinput/data/inputs/http/splunk_hec_token -d indexes=main,weblog
send(){ python3 - $1 $2 $3 <<'P' | curl -sk https://localhost:8088/services/collector/event -H "Authorization: Splunk 11111111-2222-3333-4444-555555555555" --data-binary @- ; echo
import json,sys,time
a,b,n=map(int,sys.argv[1:]); now=int(time.time())
for d in range(a,b-1,-1):
    for k in range(n):
        raw=f'192.0.2.{k%250} - - "GET /page-{d}-{k}?q=\u201ccaf\u00e9\u201d, \\"x\\"" 200 {k}' + ("\n  second line, with comma\n" if k%7==0 else "")
        print(json.dumps({"time":now-d*86400+k*37+k/1000,"index":"weblog","host":f"web{k%3}","source":"apache" if k%2 else "/var/log/a b.log","sourcetype":"access_combined" if k%5 else "mysql","event":raw,"fields":{"log.file.path":f"/var/log/apache2/site{k%4}.log","n":k}}))
P
}
roll(){ curl -sk -o /dev/null -u admin:$PW -X POST $U/services/data/indexes/weblog/roll-hot-buckets; sleep 10; }
blocks(){ log "blocks (days ago from-to, state, lines): $(S '| dbinspect index=weblog | sort startEpoch | eval s=round((now()-startEpoch)/86400,1)."-".round((now()-endEpoch)/86400,1)."(".state.",".eventCount.")" | table s')"; }
sum(){ S "index=weblog | eval k=md5(_time.\"|\".host.\"|\".source.\"|\".sourcetype.\"|\".'log.file.path'.\"|\".n.\"|\".linecount.\"|\"._raw) | stats count dc(k) as d sum(eval(tonumber(substr(k,1,8),16))) as h dc(log.file.path) as p | eval r=count.\"/\".d.\"/\".h.\"/\".p | table r"; }
idx(){ S "index=weblog | stats sum(eval(round(_indextime))) as t | table t"; }
send 40 29 300; sleep 15; roll; send 5 1 100; sleep 15; roll; blocks
A=$(sum); I=$(idx); T=$(S '| tstats count where index=weblog log.file.path=/var/log/apache2/site1.log'); log "before: count/distinct/checksum/paths $A, index times $I, by indexed field $T"; [ -n "$A" ] || { log "FAIL no answer"; exit 1; }
PID=$(X 'head -1 /opt/splunk/var/run/splunk/splunkd.pid')
B=$(X 'for d in /opt/splunk/var/lib/splunk/weblog/db/db_*; do IFS=_ read -r _ l e i <<<"$(basename $d)"; [ $((l-e)) -gt 700000 ] && echo $d; done' | head -1); log "bucket to split: $(basename "$B")"
docker cp bsplit/split.sh box:/tmp/split.sh; docker exec -u 0 box chmod 755 /tmp/split.sh; X 'mkdir -p /opt/splunk/var/hold'
X "/tmp/split.sh weblog $B /opt/splunk/var/hold" 2>&1 | tee -a results.md; X 'tail -5 /opt/splunk/var/hold/work-*/log; ls /opt/splunk/var/hold/work-*/ | head -40; ls /opt/splunk/var/hold/work-*/b* | head -20; head -3 $(ls /opt/splunk/var/hold/work-*/*.csv | head -1)'
expect "nothing changed yet" "$(sum)" "$A"
X "test -e /opt/splunk/var/hold/work-$(basename "$B")/complete" || { log "FAIL the split did not complete: not swapping"; exit 1; }
log "swap"; X "mv $B /opt/splunk/var/hold/ && while read -r a b; do mv \$a \$b; done < /opt/splunk/var/hold/work-$(basename "$B")/moves"
log "rebuild: HTTP $(curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW -X POST $U/services/data/indexes/weblog/rebuild-metadata-and-manifests)"; sleep 45; blocks
expect "every line identical after the swap" "$(sum)" "$A"; expect "index times kept" "$(idx)" "$I"
expect "indexed field still searchable" "$(S '| tstats count where index=weblog log.file.path=/var/log/apache2/site1.log')" "$T"
expect "blocks longer than a day, of the old data" "$(S '| dbinspect index=weblog | where endEpoch<now()-20*86400 AND endEpoch-startEpoch>86400 | stats count')" 0
send 0 0 50; sleep 15; expect "new data still indexes" "$(S 'index=weblog latest=+2d earliest=-12h | stats count | eval c=if(count>=50,1,0) | table c')" 1
n0=$(S 'index=weblog latest=-34d@d | stats count'); k0=$(S 'index=weblog earliest=-34d@d | stats count')
log "lines older than 34 days: $n0, newer: $k0"; curl -sk -o /dev/null -u admin:$PW $U/servicesNS/nobody/search/data/indexes/weblog -d frozenTimePeriodInSecs=$((34*86400)) -d maxHotSpanSecs=86400; sleep 150; blocks
expect "expiry now works a day at a time: oldest line is under 35 days" "$(S '| tstats min(_time) as t where index=weblog | eval r=if(now()-t<35*86400,1,0) | table r')" 1
expect "no newer line went" "$(S 'index=weblog earliest=-34d | stats count | eval c=if(count>0,1,0) | table c')" 1
expect "no restart" "$(X 'head -1 /opt/splunk/var/run/splunk/splunkd.pid')" "$PID"
B4=$(sum); docker restart -t 60 box >/dev/null; sleep 20; for i in $(seq 1 90); do [ "$(docker inspect -f '{{.State.Health.Status}}' box)" = healthy ] && break; sleep 5; done; sleep 20
expect "the same after a restart" "$(sum)" "$B4"
X "grep -hE 'ERROR|WARN' /opt/splunk/var/log/splunk/splunkd.log | grep -iE 'weblog|bucket|manifest' | cut -c1-220 | sort | uniq -c | sort -rn | head -12"
exit $BAD
