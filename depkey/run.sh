#!/bin/bash
# Does changing [deployment] pass4SymmKey on a 10.9 deployment server need a restart? Made-up passwords.
set -uo pipefail
PW='Scratch-Pass-1'; OLD='Old-Scratch-Key-1'; NEW='New-Scratch-Key-22222'; docker network create dk >/dev/null; : > results.md
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }
docker run -d --name ds --network dk -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW splunk/splunk:10.9.0 >/dev/null
for i in $(seq 1 60); do [ "$(docker inspect -f '{{.State.Health.Status}}' ds)" = healthy ] && break; sleep 5; done
D(){ docker exec -u splunk ds bash -c "$1"; }; R(){ docker exec ds curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW "$@"; }
D "printf '\n[deployment]\npass4SymmKey = $OLD\n' >> /opt/splunk/etc/system/local/server.conf; printf '[serverClass:demo]\nwhitelist.0 = demo-*\n' > /opt/splunk/etc/system/local/serverclass.conf; /opt/splunk/bin/splunk restart" >/dev/null 2>&1; sleep 15
for k in old new; do v=$OLD; [ $k = new ] && v=$NEW; mkdir -p uf-$k/local; printf '[deployment-client]\nclientName = demo-%s\nphoneHomeIntervalInSecs = 10\n[target-broker:deploymentServer]\ntargetUri = ds:8089\n' $k > uf-$k/local/deploymentclient.conf; printf '[deployment]\npass4SymmKey = %s\n' $v > uf-$k/local/server.conf; chmod -R a+rwX uf-$k
docker run -d --name $k --hostname $k --network dk -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_PASSWORD=$PW -v $PWD/uf-$k:/opt/splunkforwarder/etc/apps/dcl splunk/universalforwarder:9.1.1 >/dev/null; done
w(){ local s; s=$(date -u +%s); sleep 75; log "$1: $(for k in old new; do echo "$k=[$(D "tail -n 4000 /opt/splunk/var/log/splunk/splunkd_access.log" | python3 -c "
import sys,re,datetime,collections
c=collections.Counter()
for l in sys.stdin:
    m=re.search(r'\[(\d+/\w+/\d+:\d+:\d+:\d+)\.\d+ \+0000\] \"POST /services/broker/(connect|phonehome)\S*demo-$k\S* HTTP/1.1\" (\d+)',l)
    if m and datetime.datetime.strptime(m[1],'%d/%b/%Y:%H:%M:%S').replace(tzinfo=datetime.timezone.utc).timestamp()>=$s: c[m[2]+' '+m[3]]+=1
print(dict(c))")]"; done | tr '\n' ' ')"; }
sleep 45; w "A server has OLD"
D "cd /opt/splunk/etc/system/local && python3 -c \"
import re;s=open('server.conf').read();s=re.sub(r'(\[deployment\]\npass4SymmKey = ).*',r'\g<1>$NEW',s);open('server.conf','w').write(s)\" ; grep -c '$NEW' server.conf" | tee -a results.md
w "B file changed only"
log "C reloads: conf-server $(R -X POST https://localhost:8089/services/configs/conf-server/_reload) deployment config $(R -X POST https://localhost:8089/services/deployment/server/config/_reload)"; w "C after reloads"
log "D REST set: $(R https://localhost:8089/servicesNS/nobody/system/configs/conf-server/deployment -d pass4SymmKey=$NEW)"; w "D after REST set"
D "/opt/splunk/bin/splunk restart" >/dev/null 2>&1; sleep 30; w "E after restart"
