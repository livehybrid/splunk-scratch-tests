#!/bin/bash
# Sender tokens on a clean Splunk 10.9 receiver, UF 9.1.1. Made-up token. Follows tcptoken/, which used a wrong REST path.
# 1. Can the receiver take the token WITHOUT a restart (REST data/inputs/tcp/splunktcptoken)? 2. Who is refused, including a
# sender that was already connected? 3. Does a token in a separate app merge into an existing tcpout group? 4. Can it be undone?
set -uo pipefail
PW='Scratch-Pass-1'; GOOD=11111111-2222-3333-4444-555555555555; WRONG=99999999-2222-3333-4444-555555555555
docker network create tk >/dev/null; : > results.md
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }
docker run -d --name rx --hostname rx --network tk -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW splunk/splunk:10.9.0 >/dev/null
R(){ docker exec rx curl -sk -u admin:$PW "$@"; }
code(){ R "$@" -o /dev/null -w '%{http_code}'; }
uf(){ # name token|- : group in one app, token in ANOTHER app
  local d=$PWD/uf-$1; mkdir -p $d/a/local $d/b/local
  printf '[tcpout]\ndefaultGroup = g\n[tcpout:g]\nserver = rx:9997\n' > $d/a/local/outputs.conf
  printf '[monitor:///tmp/ev.log]\nindex = main\nsourcetype = tt\n' > $d/a/local/inputs.conf
  [ "$2" = - ] || printf '[tcpout:g]\ntoken = %s\n' $2 > $d/b/local/outputs.conf
  chmod -R a+rwX $d
  docker run -d --name $1 --hostname $1 --network tk -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_PASSWORD=$PW -v $d/a:/opt/splunkforwarder/etc/apps/tt_fwd -v $d/b:/opt/splunkforwarder/etc/apps/tt_token splunk/universalforwarder:9.1.1 >/dev/null; }
feed(){ docker exec -d $1 bash -c 'i=0; while true; do i=$((i+1)); echo "$(date -u +%FT%T.%3N)Z n=$i" >> /tmp/ev.log; sleep 1; done'; }
for i in $(seq 1 60); do [ "$(docker inspect -f '{{.State.Health.Status}}' rx)" = healthy ] && break; sleep 5; done
code https://localhost:8089/services/data/inputs/tcp/cooked -d name=9997 >/dev/null
uf good $GOOD; uf none -; uf wrong $WRONG
for n in good none wrong; do for i in $(seq 1 40); do docker exec $n pgrep -x splunkd >/dev/null 2>&1 && break; sleep 3; done; feed $n; done; sleep 30
S(){ docker exec -u splunk rx /opt/splunk/bin/splunk search "$1" -auth admin:$PW -output csv 2>/dev/null | tail -1; }
st(){ R "https://localhost:8089/services/server/info?output_mode=json" | grep -oE '"startup_time":[0-9]+' | head -1; }
window(){ local s; s=$(date -u +%s); sleep 70; local o=""; for h in good none wrong late; do o="$o $h=$(S "index=main sourcetype=tt host=$h _index_earliest=$s | stats count" | tr -dc 0-9)"; done; log "WINDOW $1:$o"; }
log "receiver $(docker exec -u splunk rx /opt/splunk/bin/splunk version | tail -1), start $(st)"
window "A no token on the receiver (expect all three)"
A=$(st); log "B REST create: HTTP $(code https://localhost:8089/servicesNS/nobody/search/data/inputs/tcp/splunktcptoken -d name=t1 -d token=$GOOD)"
docker exec -u splunk rx /opt/splunk/bin/splunk btool inputs list splunktcptoken --debug | sed "s/$GOOD/<GOOD>/g" | tee -a results.md
window "B after create, existing connections"; uf late -; sleep 25; feed late; docker restart none wrong >/dev/null; sleep 30; feed none; feed wrong
window "B2 none/wrong restarted, late is a brand new tokenless sender"
log "B same splunkd: $([ "$A" = "$(st)" ] && echo yes || echo no)"
log "C reload tcp/splunktcptoken $(code -X POST https://localhost:8089/services/data/inputs/tcp/splunktcptoken/_reload), tcp/cooked $(code -X POST https://localhost:8089/services/data/inputs/tcp/cooked/_reload)"; window "C after both reloads"
log "D port off $(code https://localhost:8089/servicesNS/nobody/search/data/inputs/tcp/cooked/9997/disable -X POST), on $(code https://localhost:8089/servicesNS/nobody/search/data/inputs/tcp/cooked/9997/enable -X POST)"; sleep 10
window "D after 9997 turned off and on by REST"; log "D same splunkd: $([ "$A" = "$(st)" ] && echo yes || echo no)"
docker exec -u splunk rx /opt/splunk/bin/splunk restart >/dev/null 2>&1; sleep 30; log "E restarted, start $(st)"; window "E after restart"
log "F way back, token removed by REST: HTTP $(code -X DELETE https://localhost:8089/servicesNS/nobody/search/data/inputs/tcp/splunktcptoken/t1)"; window "F after delete, no restart"
docker exec -u splunk rx /opt/splunk/bin/splunk restart >/dev/null 2>&1; sleep 30; window "G after delete and restart (do held events arrive?)"
for h in good none wrong; do log "$h: $(S "index=main sourcetype=tt host=$h | stats dc(n) as distinct max(n) as sent") (distinct,max)"; done
docker exec -u splunk rx grep -hiE "TcpInputProc.*token|token.*TcpInput" /opt/splunk/var/log/splunk/splunkd.log | sed -E "s/[0-9.]+:[0-9]{4,5}/X/g; s/$WRONG/<WRONG>/g" | cut -c1-230 | tail -4 | tee -a results.md
for n in good none; do echo "$n: $(docker exec $n grep -hE 'TcpOutputProc' /opt/splunkforwarder/var/log/splunk/splunkd.log | grep -E 'WARN|ERROR' | tail -1 | cut -c1-240)" | tee -a results.md; done
docker exec good cat /opt/splunkforwarder/etc/apps/tt_token/local/outputs.conf | sed "s/$GOOD/<plain text>/" | tee -a results.md
