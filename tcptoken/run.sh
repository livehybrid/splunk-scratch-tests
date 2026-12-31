#!/bin/bash
# Sender-token behaviour on a clean receiver. Made-up names and tokens. Prints a results table.
set -uo pipefail
RX_IMG=splunk/splunk:10.9.0; UF_IMG=splunk/universalforwarder:9.1.1
PW='Scratch-Pass-1'; GOOD=11111111-2222-3333-4444-555555555555; WRONG=99999999-8888-7777-6666-555555555555
NET=tt; docker network create $NET >/dev/null
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }
docker run -d --name rx --hostname rx --network $NET -e SPLUNK_START_ARGS=--accept-license \
  -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW $RX_IMG >/dev/null
for i in $(seq 1 60); do docker exec rx curl -sk -o /dev/null -w '%{http_code}' -u admin:$PW https://localhost:8089/services/server/info 2>/dev/null | grep -q 200 && break; sleep 10; done
rest(){ docker exec rx curl -sk -u admin:$PW -o /dev/null -w '%{http_code}' "$@"; }
log "receiver up: $(docker exec -u splunk rx /opt/splunk/bin/splunk version 2>/dev/null | tail -1)"
log "open splunktcp 9997: $(rest https://localhost:8089/services/data/inputs/tcp/cooked -d name=9997) and 9998: $(rest https://localhost:8089/services/data/inputs/tcp/cooked -d name=9998)"

uf(){ # name port token|"" : a UF monitoring a file it appends to every 2 s
  local n=$1 p=$2 t=$3 d; d=$(mktemp -d); mkdir -p $d/local
  printf '[tcpout]\ndefaultGroup = g\n[tcpout:g]\nserver = rx:%s\n%s\n' $p "${t:+token = $t}" > $d/local/outputs.conf
  printf '[monitor:///tmp/ev.log]\nindex = main\nsourcetype = tt\n' > $d/local/inputs.conf
  docker run -d --name $n --hostname $n --network $NET -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_PASSWORD=$PW \
    -v $d:/opt/splunkforwarder/etc/apps/tt_fwd $UF_IMG >/dev/null; }
count(){ docker exec -u splunk rx /opt/splunk/bin/splunk search "index=main sourcetype=tt host=$1 earliest=$2 | stats count" -auth admin:$PW -output csv 2>/dev/null | tail -1 | tr -dc 0-9; }
feed(){ for n in "$@"; do docker exec -d $n bash -c 'while true; do echo "$(date -u +%FT%T) n=$RANDOM" >> /tmp/ev.log; sleep 2; done'; done; }
window(){ # label: wait 120 s, then count each UF's events in that window
  local s; s=$(date -u +%s); sleep 120; local e="-$(( $(date -u +%s) - s ))s"
  log "| $1 | uf-good(token,9997) $(count uf-good $e) | uf-none(no token,9997) $(count uf-none $e) | uf-other(no token,9998) $(count uf-other $e) | uf-wrong(wrong token,9997) $(count uf-wrong $e) |"; }

uf uf-good 9997 $GOOD; uf uf-none 9997 ""; uf uf-other 9998 ""; uf uf-wrong 9997 $WRONG
for n in uf-good uf-none uf-other uf-wrong; do for i in $(seq 1 40); do docker exec $n test -d /opt/splunkforwarder/var/log/splunk 2>/dev/null && docker exec $n /opt/splunkforwarder/bin/splunk status 2>/dev/null | grep -q "is running" && break; sleep 6; done; done
feed uf-good uf-none uf-other uf-wrong
log "| window | events in 120 s per forwarder |"; log "|---|---|"
window "A. receiver has NO token"

# B. token stanza, without a restart: REST first, then splunk reload
code=$(rest https://localhost:8089/servicesNS/nobody/search/data/inputs/splunktcptoken -d name=t1 -d token=$GOOD)
log "B. REST POST data/inputs/splunktcptoken -> HTTP $code"
if [ "$code" != 201 ]; then
  docker exec -u splunk rx bash -c "printf '\n[splunktcptoken://t1]\ntoken = $GOOD\n' >> /opt/splunk/etc/system/local/inputs.conf" && log "B. wrote the stanza to inputs.conf by hand (as the splunk user)" || log "B. could NOT write inputs.conf"
  log "B. btool sees: $(docker exec -u splunk rx /opt/splunk/bin/splunk btool inputs list splunktcptoken 2>&1 | grep -E '^\[|^token' | sed 's/token = .*/token = (set)/' | tr '\n' ' ')"
fi
window "B1. token added, no reload, no restart"
log "B2. splunk reload splunktcp: $(docker exec -u splunk rx /opt/splunk/bin/splunk _internal call /services/data/inputs/tcp/cooked/_reload -auth admin:$PW 2>&1 | head -2 | tr '\n' ' ')"
window "B2. after _reload of tcp/cooked"
log "C. restart: $(docker exec -u splunk rx /opt/splunk/bin/splunk restart 2>&1 | tail -1)"; sleep 30
window "C. after a receiver restart"
log "token-related receiver log lines (last 15):"
docker exec -u splunk rx grep -iE "token" /opt/splunk/var/log/splunk/splunkd.log | grep -iE "tcp|forward|cooked|invalid|reject|auth" | tail -15 | cut -c1-260 | sed 's/^/    /' | tee -a results.md
docker rm -f rx uf-good uf-none uf-other uf-wrong >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1
