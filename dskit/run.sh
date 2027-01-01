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
pid(){ docker exec ds head -1 /opt/splunk/var/run/splunk/splunkd.pid; }; PID=$(pid)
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
log "== status"; kit status
log "== key app"; echo $K | kit key-app; sleep 200
for u in u1 u2 u3; do log "$u has the key in its running settings: $(has $u)"; done
log "== key-on while u3 has no key (must undo itself)"; echo $K | kit key-on; kit status | grep required
docker stop u3 >/dev/null; sleep 620
log "== key-on, both have it (must keep)"; echo $K | kit key-on
docker start u3 >/dev/null; sleep 5; feed u3 900000; sleep 90
S(){ docker exec -u splunk ds /opt/splunk/bin/splunk search "$1" -auth admin:$PW -output csv 2>/dev/null | tail -n +2 | tr '\n' ' '; }
log "u3 is back without a key; events per host in the last minute: $(S 'index=main sourcetype=tt _index_earliest=-60s | stats count by host')"
log "u1 and u2, distinct events against highest number: $(S 'index=main sourcetype=tt (host=u1 OR host=u2) | stats dc(n) max(n) by host')"
log "== key-off"; kit key-off
log "== key-app-undo"; kit key-app-undo; sleep 150; log "u1 has the key after the undo: $(has u1)"
log "Splunk restarted during all this: $([ "$PID" = "$(pid)" ] && echo no || echo yes)"
log "lines showing a secret: $(grep -cE "$K|$DP" results.md)"
true
