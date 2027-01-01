#!/bin/bash
# Shorten an index's keeping time and bucket span over REST, without a restart. Made-up data. Fails if any check fails.
set -uo pipefail
PW=Scratch-Pass-1; U=https://localhost:8089; : > results.md; BAD=0
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }
expect(){ if [ "$2" = "$3" ]; then log "PASS $1 ($2)"; else log "FAIL $1: wanted '$3', got '$2'"; BAD=1; fi; }
for i in 1 2 3 4 5 6; do docker pull -q splunk/splunk:10.9.0 && break; sleep 20; done
docker run -d --name s --hostname s -p 8089:8089 -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW splunk/splunk:10.9.0 >/dev/null
up(){ for i in $(seq 1 90); do [ "$(docker inspect -f '{{.State.Health.Status}}' s)" = healthy ] && [ "$(curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW $U/services/server/info)" = 200 ] && return; sleep 5; done; log "FAIL Splunk is not up"; docker ps -a; docker logs --tail 30 s; exit 1; }
up
docker exec -u splunk s bash -c "printf '[weblog]\nhomePath = \$SPLUNK_DB/weblog/db\ncoldPath = \$SPLUNK_DB/weblog/colddb\nthawedPath = \$SPLUNK_DB/weblog/thaweddb\nmaxTotalDataSizeMB = 512000\n\n[other]\nhomePath = \$SPLUNK_DB/other/db\ncoldPath = \$SPLUNK_DB/other/colddb\nthawedPath = \$SPLUNK_DB/other/thaweddb\n' >> /opt/splunk/etc/system/local/indexes.conf; printf '\n[old]\nMAX_DAYS_AGO = 3000\nSHOULD_LINEMERGE = false\nTIME_PREFIX = ^\nTIME_FORMAT = %%s\n' >> /opt/splunk/etc/system/local/props.conf"
docker restart -t 60 s >/dev/null; sleep 20; up
pid(){ docker exec -u splunk s head -1 /opt/splunk/var/run/splunk/splunkd.pid; }
S(){ docker exec -u splunk s /opt/splunk/bin/splunk search "$1" -earliest_time 0 -maxout 0 -auth admin:$PW -output csv 2>/dev/null | tail -n +2 | tr -d '"' | tr '\n' ' ' | sed 's/ $//'; }
load(){ # index from-days-ago to-days-ago
  docker exec -u splunk s bash -c "n=\$(date +%s); for d in \$(seq $2 -1 $3); do for k in \$(seq 1 20); do echo \"\$((n-d*86400+k*60)) made-up line d=\$d k=\$k\"; done; done > /tmp/$1-$2.log; /opt/splunk/bin/splunk add oneshot /tmp/$1-$2.log -index $1 -sourcetype old -auth admin:$PW" >/dev/null 2>&1; sleep 12; }
roll(){ curl -sk -o /dev/null -u admin:$PW -X POST $U/services/data/indexes/$1/roll-hot-buckets; sleep 8; }
load weblog 700 640; roll weblog; load weblog 420 380; roll weblog; load weblog 200 190; roll weblog; load weblog 10 0; load other 700 690; roll other
AGE='| eval a=floor((now()-t)/86400) | table a'
log "before: events $(S 'search index=weblog | stats count'), oldest $(S "| tstats min(_time) as t where index=weblog $AGE") days"
[ -n "$(S 'search index=weblog | stats count')" ] || { log "FAIL no answer from search"; exit 1; }
expect "starts with data 700 days old" "$(S "| tstats min(_time) as t where index=weblog $AGE | eval a=if(a>=699,1,0)")" 1
PID=$(pid); [ -n "$PID" ] || { log "FAIL no pid"; exit 1; }
log "change: HTTP $(curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW $U/servicesNS/nobody/system/data/indexes/weblog -d frozenTimePeriodInSecs=34128000 -d maxHotSpanSecs=86400)"
sleep 180
expect "same process, no restart" "$(pid)" "$PID"
expect "Splunk asks for no restart" "$(curl -sk -u admin:$PW "$U/services/messages?output_mode=json" | grep -c restart_required)" 0
expect "the 640 to 700 day block is gone" "$(S 'search index=weblog latest=-600d | stats count')" 0
expect "the block that straddles the limit stays whole" "$(S "| tstats min(_time) as t where index=weblog | eval a=if((now()-t)/86400>=419,1,0) | table a")" 1
expect "the 200 day block is untouched" "$(S 'search index=weblog earliest=-205d latest=-185d | stats count')" 220
expect "the other index is untouched" "$(S 'search index=other | stats count')" 220
load weblog 8 1; log "blocks written after the change, span in days: $(S '| dbinspect index=weblog | where startEpoch>now()-9*86400 | eval s=round((endEpoch-startEpoch)/86400,1) | table state s')"
roll weblog; load weblog 6 2
expect "new blocks longer than a day" "$(S '| dbinspect index=weblog | where startEpoch>now()-7*86400 AND endEpoch<now()-86400 AND (endEpoch-startEpoch)>86400 | stats count')" 0
expect "new blocks exist" "$(S '| dbinspect index=weblog | where startEpoch>now()-7*86400 AND endEpoch<now()-86400 | stats count | eval c=if(count>=4,1,0) | table c')" 1
log "conf: $(docker exec -u splunk s /opt/splunk/bin/splunk btool indexes list weblog --debug 2>/dev/null | grep -E 'frozenTime|maxHotSpan' | tr -s ' ' | tr '\n' ';')"
exit $BAD
