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
send(){ python3 - <<'P' | curl -sk https://localhost:8088/services/collector/event -H "Authorization: Splunk 11111111-2222-3333-4444-555555555555" --data-binary @- ; echo
import json
T=1642698890
L=[(T+.551,"/var/log/apache2/error.log","access_combined","[x] [php7:warn] [pid 1] [client 192.0.2.10:1] PHP Warning:  Invalid, \"a\""),(T+.534,"/var/log/apache2/error.log","access_combined","[x] [php7:warn] [pid 1] [client 192.0.2.10:1] PHP Warning:  Use of 'X'"),
 (T+.6,"/var/log/apache2/error.log","access_combined","decoy: same second, not a warning"),(T+8,"/var/log/apache2/error.log","access_combined","[x] [php7:warn] decoy: another second")]
L+=[(T+k,"/var/log/apache2/www_80.log","access_combined",f'"-" - - "OPTIONS * HTTP/1.0" 200 - caf\u00e9 {k}\n second line') for k in range(1,7)]
for t,so,st,e in L: print(json.dumps({"time":t,"index":"weblog","host":"web0","source":so,"sourcetype":st,"event":e,"fields":{"log.file.path":so,"n":"1"}}))
P
}
roll(){ curl -sk -o /dev/null -u admin:$PW -X POST $U/services/data/indexes/weblog/roll-hot-buckets; sleep 10; }
blocks(){ log "blocks (days ago from-to, state, lines): $(S '| dbinspect index=weblog | sort startEpoch | eval s=round((now()-startEpoch)/86400,1)."-".round((now()-endEpoch)/86400,1)."(".state.",".eventCount.")" | table s')"; }
sum(){ S "index=weblog $1 | eval k=md5(_time.\"|\".host.\"|\".source.\"|\".sourcetype.\"|\".'log.file.path'.\"|\".n.\"|\".linecount.\"|\"._raw) | stats count dc(k) as d sum(eval(tonumber(substr(k,1,8),16))) as h dc(log.file.path) as p | eval r=count.\"/\".d.\"/\".h.\"/\".p | table r"; }
idx(){ S "index=weblog | stats sum(eval(round(_indextime))) as t | table t"; }
send; sleep 15; roll; blocks
KEEP='NOT ("php7:warn" _time<1642698891)'; A=$(sum "$KEEP"); log "all: $(sum ''), the 8 to keep: $A"
expect "starts with 10" "$(S 'index=weblog | stats count')" 10; expect "the filter names 8" "$(S "index=weblog $KEEP | stats count")" 8
PID=$(X 'head -1 /opt/splunk/var/run/splunk/splunkd.pid'); B=$(X 'ls -d /opt/splunk/var/lib/splunk/weblog/db/db_*')
docker cp bdrop/drop.sh box:/tmp/drop.sh; docker exec -u 0 box chmod 755 /tmp/drop.sh; X 'mkdir -p /opt/splunk/var/hold /opt/splunk/var/hold2'
expect "refuses when the count is not as expected" "$(X "/tmp/drop.sh $B /opt/splunk/var/hold2 10 3 >/dev/null 2>&1 && echo ran || echo refused")" refused
X "/tmp/drop.sh $B /opt/splunk/var/hold 10 2" 2>&1 | tee -a results.md; W=/opt/splunk/var/hold/work-$(basename "$B")
X "test -s $W/to" || { log "FAIL not ready"; exit 1; }
X "mv $B $W/original && mv $W/new \$(cat $W/to)"; log "rebuild: HTTP $(curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW -X POST $U/services/data/indexes/weblog/rebuild-metadata-and-manifests)"; sleep 40; blocks
expect "the 8 others identical" "$(sum '')" "$A"; expect "the two are gone" "$(S 'index=weblog "192.0.2.10" | stats count')" 0
X 'rm -r /opt/splunk/var/hold /opt/splunk/var/hold2'; expect "not on disk either" "$(X 'grep -rl "192.0.2.10" /opt/splunk/var/lib/splunk/weblog 2>/dev/null | wc -l; for z in $(find /opt/splunk/var/lib/splunk/weblog -name "journal*"); do zstd -dc $z 2>/dev/null || gzip -dc $z 2>/dev/null; done | grep -ac "192.0.2.10"' | tr '\n' ' ')" "0 0 "
expect "no restart" "$(X 'head -1 /opt/splunk/var/run/splunk/splunkd.pid')" "$PID"
exit $BAD
