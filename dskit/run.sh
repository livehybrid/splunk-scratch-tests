#!/bin/bash
# End to end: new deployment password, key delivered by the deployment server, key required on 9997, automatic undo. Made-up values.
set -uo pipefail
export SPLUNK_PASSWORD='Scratch-Pass-1' SPLUNK_URL=https://localhost:8089 KIT_CLASS=demo KIT_INDEX=main KIT_MIN_HOSTS=2 KIT_WRITE="docker exec -i -u splunk ds"
PW=$SPLUNK_PASSWORD; DP=Scratch-Deploy-Key-22; K=11111111-2222-3333-4444-555555555555; H=/opt/splunkforwarder; : > results.md; docker network create dk >/dev/null
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }
kit(){ python3 dskit/kit.py "$@" 2>&1 | tee -a results.md; }
docker run -d --name ds --hostname ds --network dk -p 8089:8089 -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW splunk/splunk:10.9.0 >/dev/null
for i in $(seq 1 60); do [ "$(docker inspect -f '{{.State.Health.Status}}' ds)" = healthy ] && break; sleep 5; done
docker exec -u splunk ds bash -c "printf '[serverClass:demo]\nwhitelist.0 = demo-*\n' > /opt/splunk/etc/system/local/serverclass.conf; mkdir -p /opt/splunk/etc/deployment-apps"
curl -sk -o /dev/null -u admin:$PW $SPLUNK_URL/services/data/inputs/tcp/cooked -d name=9997
pid(){ docker exec -u splunk ds head -1 /opt/splunk/var/run/splunk/splunkd.pid; }; PID=$(pid)
echo $DP | kit deploy-password
mkdir -p loc/local; printf '[monitor:///tmp/ev.log]\nindex = main\nsourcetype = tt\n' > loc/local/inputs.conf
printf '[tcpout]\ndefaultGroup = homeWWW\n[tcpout:homeWWW]\nserver = ds:9997\n' > loc/local/outputs.conf
uf(){ # name clientName password
  cp -r loc loc-$1; chmod -R a+rwX loc-$1
  docker run -d --name $1 --hostname $1 --network dk -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_PASSWORD=$PW -v $PWD/loc-$1:$H/etc/apps/loc splunk/universalforwarder:9.1.1 >/dev/null
  for i in $(seq 1 40); do docker exec $1 pgrep -x splunkd >/dev/null 2>&1 && break; sleep 3; done; sleep 15
  docker exec -u 0 $1 bash -c "printf '[deployment-client]\nclientName = $2\n[target-broker:deploymentServer]\ntargetUri = ds:8089\n' > $H/etc/system/local/deploymentclient.conf; printf '\n[deployment]\npass4SymmKey = $3\n' >> $H/etc/system/local/server.conf; chown splunk: $H/etc/system/local/*.conf"
  docker restart $1 >/dev/null; sleep 5; feed $1 0; }
feed(){ docker exec -d $1 bash -c 'i='$2'; while true; do i=$((i+1)); echo "$(date -u +%FT%T.%3N)Z n=$i" >> /tmp/ev.log; sleep 1; done'; }
has(){ docker exec -u 0 $1 bash -c "$H/bin/splunk btool outputs list tcpout:homeWWW 2>/dev/null | grep -c ^token"; }
uf u1 demo-a $DP; uf u2 demo-b $DP; uf u3 demo-c Wrong-Deploy-Key-33; sleep 100
BAD=0; expect(){ if [ "$2" = "$3" ]; then log "PASS $1"; else log "FAIL $1: wanted '$3', got '$2'"; BAD=1; fi; }
say(){ tail -n "$1" results.md | grep -cE "$2"; }
S(){ docker exec -u splunk ds /opt/splunk/bin/splunk search "$1" -auth admin:$PW -output csv 2>/dev/null | tail -n +2 | tr '\n' ' '; }
gaps(){ S "index=main sourcetype=tt host=$1 n<900000 | stats dc(n) as d max(n) as m | eval g=m-d | table g" | tr -d ' "'; }
log "== status"; kit status
expect "deployment password is set" "$(say 20 'password set: True')" 1
expect "u1 and u2 check in, u3 (wrong password) does not" "$(say 20 '^client: demo-')" 2
log "== key app"; echo $K | kit key-app; sleep 200
expect "u1 has the key" "$(has u1)" 1; expect "u2 has the key" "$(has u2)" 1; expect "u3 has no key" "$(has u3)" 0
log "== key-on while u3 sends without the key (must refuse, and change nothing)"; echo $K | kit key-on
expect "refused before changing anything" "$(say 4 'stopped: these senders')" 1
kit status >/dev/null; expect "no key required yet" "$(say 20 'sender keys required: none')" 1
expect "u1 lost nothing" "$(gaps u1)" 0
log "== the same, told wrongly that u3 has the key (must undo itself)"; echo $K | KIT_KEY_ELSEWHERE=u3 kit key-on
expect "undid itself" "$(say 4 'undone: a sender stopped')" 1; expect "named u3 only" "$(say 6 "MISSING \['u3'\]")" 1
docker stop u3 >/dev/null; sleep 620
log "== key-on, both senders have it (must keep)"; echo $K | kit key-on
expect "kept" "$(say 3 'kept: every sender')" 1
docker start u3 >/dev/null; sleep 5; feed u3 900000; sleep 90
expect "u3 without the key is refused" "$(S 'index=main host=u3 n>900000 | stats count' | tr -d ' "')" 0
expect "u1 lost nothing over the whole run" "$(gaps u1)" 0; expect "u2 lost nothing over the whole run" "$(gaps u2)" 0
log "== key-off"; kit key-off; sleep 60
expect "key no longer required" "$(say 3 'no longer required: HTTP 200')" 1
log "== key-app-undo"; kit key-app-undo; sleep 150; expect "u1's key is gone" "$(has u1)" 0
expect "Splunk did not restart" "$(pid)" "$PID"; [ -n "$PID" ] || { log "FAIL no pid read"; BAD=1; }
expect "no secret printed" "$(grep -cE "$K|$DP" results.md)" 0
exit $BAD
