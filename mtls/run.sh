#!/bin/bash
# Client certificates on a splunktcp port of a clean Splunk 10.9 receiver, with UF 9.1.1 senders. Made-up names, keys and tokens.
# 1. Can a [splunktcp-ssl] port with requireClientCert go live WITHOUT a splunkd restart, while plain 9997 keeps working?
# 2. Does a TLS proxy (Traefik) asking for client certificates work in front of an untouched plain 9997?
# 3. Sender token through REST data/inputs/tcp/splunktcptoken (the earlier test used a wrong path): restart or not?
set -uo pipefail
RX_IMG=splunk/splunk:10.9.0; UF_IMG=splunk/universalforwarder:9.1.1; TR_IMG=traefik:v3.6
PW='Scratch-Pass-1'; GOOD=11111111-2222-3333-4444-555555555555
NET=mt; docker network create $NET >/dev/null; C=$PWD/certs; mkdir -p $C logs; : > results.md
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }

# --- certificates: our CA, a stranger's CA, server and client certs
ca(){ openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=$1" -keyout $C/$1.key -out $C/$1.pem 2>/dev/null; }
crt(){ # name ca cn usage
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$3" -keyout $C/$1.key -out $C/$1.csr 2>/dev/null
  openssl x509 -req -in $C/$1.csr -CA $C/$2.pem -CAkey $C/$2.key -CAcreateserial -days 30 -out $C/$1.crt -extfile <(printf "subjectAltName=DNS:$3\nextendedKeyUsage=$4\n") 2>/dev/null
  cat $C/$1.crt $C/$1.key $C/$2.pem > $C/$1.pem; }
ca our-ca; ca stranger-ca; crt server our-ca rx.test serverAuth; crt client our-ca sender.test clientAuth; crt badclient stranger-ca sender.test clientAuth
chmod -R a+rX $C; chmod a+r $C/*

rx(){ docker run -d --name $1 --hostname $1 --network $NET -v $C:/certs:ro -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW $RX_IMG >/dev/null; }
R(){ local r=$1; shift; docker exec $r curl -sk -u admin:$PW "$@"; }
code(){ R "$@" -o /dev/null -w '%{http_code}'; }
pid(){ docker exec -u splunk $1 head -1 /opt/splunk/var/run/splunk/splunkd.pid; }
listening(){ docker exec $1 bash -c "grep -qiE ':$(printf %04X $2) [0-9A-F:]+ 0A' /proc/net/tcp /proc/net/tcp6 && echo yes || echo no"; }
up(){ for i in $(seq 1 60); do [ "$(docker inspect -f '{{.State.Health.Status}}' $1)" = healthy ] && break; sleep 10; done; }
rx rx; rx rxt; up rx; up rxt
log "receivers up: $(docker exec -u splunk rx /opt/splunk/bin/splunk version 2>/dev/null | tail -1)"
for r in rx rxt; do log "$r splunktcp 9997: $(code $r https://localhost:8089/services/data/inputs/tcp/cooked -d name=9997), listening $(listening $r 9997)"; done

cat > traefik.yml <<Y
entryPoints: {s2s: {address: ":10000"}}
providers: {file: {filename: /etc/traefik/dyn.yml}}
log: {level: DEBUG}
Y
cat > dyn.yml <<Y
tcp:
  routers: {s2s: {entryPoints: [s2s], rule: "HostSNI(\`*\`)", service: rx, tls: {options: mtls}}}
  services: {rx: {loadBalancer: {servers: [{address: "rx:9997"}]}}}
tls:
  certificates: [{certFile: /certs/server.crt, keyFile: /certs/server.key}]
  stores: {default: {defaultCertificate: {certFile: /certs/server.crt, keyFile: /certs/server.key}}}
  options: {mtls: {minVersion: VersionTLS12, clientAuth: {caFiles: [/certs/our-ca.pem], clientAuthType: RequireAndVerifyClientCert}}}
Y
docker run -d --name proxy --hostname proxy --network $NET -v $C:/certs:ro -v $PWD/traefik.yml:/etc/traefik/traefik.yml:ro -v $PWD/dyn.yml:/etc/traefik/dyn.yml:ro $TR_IMG >/dev/null

uf(){ # name target kind(plain|good|nocert|stranger|token)
  local d; d=$(mktemp -d); mkdir -p $d/local
  { printf '[tcpout]\ndefaultGroup = g\n[tcpout:g]\nserver = %s\n' $2
    case $3 in good) printf 'useSSL = true\nclientCert = /certs/client.pem\nsslVerifyServerCert = true\nsslCommonNameToCheck = rx.test\n';;
      stranger) printf 'useSSL = true\nclientCert = /certs/badclient.pem\nsslVerifyServerCert = true\nsslCommonNameToCheck = rx.test\n';;
      default) printf 'useSSL = true\nclientCert = /opt/splunkforwarder/etc/auth/server.pem\nsslPassword = password\nsslVerifyServerCert = true\nsslCommonNameToCheck = rx.test\n';;
      nocert) printf 'useSSL = true\nsslVerifyServerCert = true\nsslCommonNameToCheck = rx.test\n';;
      token) printf 'token = %s\n' $GOOD;; esac; } > $d/local/outputs.conf
  case $3 in good|stranger|nocert|default) printf '[sslConfig]\nsslRootCAPath = /certs/our-ca.pem\n' > $d/local/server.conf;; esac
  printf '[monitor:///tmp/ev.log]\nindex = main\nsourcetype = tt\n' > $d/local/inputs.conf
  docker run -d --name $1 --hostname $1 --network $NET -v $C:/certs:ro -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_PASSWORD=$PW -v $d:/opt/splunkforwarder/etc/apps/tt_fwd $UF_IMG >/dev/null; }
uf plain rx:9997 plain
uf ssl-good rx:9998 good; uf ssl-nocert rx:9998 nocert; uf ssl-stranger rx:9998 stranger; uf ssl-plain rx:9998 plain; uf ssl-default rx:9998 default
uf px-good proxy:10000 good; uf px-nocert proxy:10000 nocert; uf px-stranger proxy:10000 stranger; uf px-plain proxy:10000 plain
uf tok-good rxt:9997 token; uf tok-none rxt:9997 plain
ALL="plain ssl-good ssl-nocert ssl-stranger ssl-plain ssl-default px-good px-nocert px-stranger px-plain tok-good tok-none"
for n in $ALL; do for i in $(seq 1 60); do docker exec $n /opt/splunkforwarder/bin/splunk status 2>/dev/null | grep -q "is running" && break; sleep 5; done; done
for n in $ALL; do docker exec -d $n bash -c 'i=0; while true; do i=$((i+1)); echo "$(date -u +%FT%T.%3N)Z n=$i" >> /tmp/ev.log; sleep 2; done'; done
cnt(){ docker exec -u splunk $1 /opt/splunk/bin/splunk search "index=main sourcetype=tt host=$2 _index_earliest=$3 | stats count" -auth admin:$PW -output csv 2>/dev/null | tail -1 | tr -dc 0-9; }
window(){ # label receiver hosts...: events INDEXED in the next 100 s
  local l=$1 r=$2 s out=""; shift 2; s=$(date -u +%s); sleep 100; for h in "$@"; do out="$out $h=$(cnt $r $h $s)"; done; log "WINDOW $l:$out"; }

log "### 2. proxy in front of the untouched plain 9997"
window "proxy" rx plain px-good px-nocert px-stranger px-plain

log "### 1. splunktcp-ssl port 9998 with requireClientCert"
P0=$(pid rx); log "splunkd pid before: $P0; 9998 listening: $(listening rx 9998)"
docker exec -u splunk rx bash -c 'mkdir -p /opt/splunk/etc/apps/mtls_in/local && printf "[splunktcp-ssl:9998]\nserverCert = /certs/server.pem\nsslRootCAPath = /certs/our-ca.pem\nrequireClientCert = true\nsslVersions = tls1.2\n" > /opt/splunk/etc/apps/mtls_in/local/inputs.conf'
log "1a. app file written, no reload: listening $(listening rx 9998)"
log "1b. _reload of data/inputs/tcp/cooked: HTTP $(code rx -X POST https://localhost:8089/services/data/inputs/tcp/cooked/_reload)"; sleep 15
log "    listening $(listening rx 9998), pid $(pid rx) (same=$([ "$(pid rx)" = "$P0" ] && echo yes || echo no))"
window "1b after reload" rx plain ssl-good ssl-nocert ssl-stranger ssl-plain ssl-default px-good
if [ "$(listening rx 9998)" = no ]; then
  log "1c. _reload of data/inputs/tcp/ssl: HTTP $(code rx -X POST https://localhost:8089/services/data/inputs/tcp/ssl/_reload)"
  log "1d. REST create cooked name=9998 SSL=1: $(R rx https://localhost:8089/servicesNS/nobody/mtls_in/data/inputs/tcp/cooked -d name=9998 -d SSL=1 -w ' HTTP %{http_code}' | grep -oE 'type="[A-Z]+">[^<]*|HTTP [0-9]+' | tr '\n' ' ')"; sleep 15
  log "    listening $(listening rx 9998), pid same=$([ "$(pid rx)" = "$P0" ] && echo yes || echo no)"
  docker exec -u splunk rx /opt/splunk/bin/splunk btool inputs list splunktcp --debug | grep -E '\[splunktcp|9998' | tee -a results.md
  window "1d after REST create" rx plain ssl-good ssl-nocert ssl-stranger ssl-plain ssl-default px-good
fi
log "1e. restart rx"; docker exec -u splunk rx /opt/splunk/bin/splunk restart >/dev/null 2>&1; sleep 40
log "    listening $(listening rx 9998), new pid $(pid rx)"
window "1e after restart" rx plain ssl-good ssl-nocert ssl-stranger ssl-plain ssl-default px-good px-nocert px-stranger
docker exec -u splunk rx bash -c 'printf "[sslConfig]\nsslRootCAPath = /certs/our-ca.pem\n" > /opt/splunk/etc/apps/mtls_in/local/server.conf'
log "1f. server.conf sslRootCAPath = our CA only, then restart"; docker exec -u splunk rx /opt/splunk/bin/splunk restart >/dev/null 2>&1; sleep 40
window "1f our CA in server.conf, restarted" rx plain ssl-good ssl-nocert ssl-stranger ssl-plain ssl-default px-good
log "1f. KV store after the CA change: $(docker exec -u splunk rx /opt/splunk/bin/splunk show kvstore-status -auth admin:$PW 2>/dev/null | grep -E ' (status|type) :' | tr -s ' \t' ' ' | tr '\n' ';')"
log "plain 9997 continuity (distinct n / max n, a gap means lost events): $(docker exec -u splunk rx /opt/splunk/bin/splunk search 'index=main sourcetype=tt host=plain | stats dc(n) as got max(n) as sent' -auth admin:$PW -output csv 2>/dev/null | tail -1)"

log "### 3. sender token through REST data/inputs/tcp/splunktcptoken"
T0=$(pid rxt); window "3a no token on receiver" rxt tok-good tok-none
log "3b. REST create: HTTP $(code rxt https://localhost:8089/servicesNS/nobody/search/data/inputs/tcp/splunktcptoken -d name=t1 -d token=$GOOD), pid same=$([ "$(pid rxt)" = "$T0" ] && echo yes || echo no)"
window "3b after REST create" rxt tok-good tok-none
log "3c. _reload tcp/splunktcptoken $(code rxt -X POST https://localhost:8089/services/data/inputs/tcp/splunktcptoken/_reload), tcp/cooked $(code rxt -X POST https://localhost:8089/services/data/inputs/tcp/cooked/_reload)"
docker restart tok-none >/dev/null; sleep 45; docker exec -d tok-none bash -c 'while true; do echo "$(date -u +%FT%T.%3N)Z n=$RANDOM" >> /tmp/ev.log; sleep 2; done'
window "3c after reload AND a fresh connection from tok-none" rxt tok-good tok-none
docker exec -u splunk rxt /opt/splunk/bin/splunk restart >/dev/null 2>&1; sleep 40
window "3d after receiver restart" rxt tok-good tok-none

log "### receiver and proxy log lines"
for r in rx rxt; do docker exec -u splunk $r grep -hE "TcpInput|SSLCommon|S2S token" /opt/splunk/var/log/splunk/splunkd.log | grep -vE "metrics" | sed -E 's/^[^ ]+ ([0-9:.]+) [^ ]+ /\1 /; s/src=[0-9.]+:[0-9]+/src=X/; s/port=[0-9]{5}/port=X/' | cut -c1-260 | awk '{k=$0; sub(/^[^ ]+ /,"",k); if(!(k in s)){s[k]=1; print}}' | tail -25 | sed "s/^/  $r /" | tee -a results.md; done
docker logs proxy 2>&1 | grep -iE "tls|cert" | sed -E 's/[0-9.]+:[0-9]+/X/g' | cut -c1-240 | sort | uniq -c | sort -rn | head -6 | tee -a results.md
for n in ssl-good ssl-nocert ssl-default px-good px-nocert px-stranger; do echo "  $n: $(docker exec $n grep -hE 'TcpOutputProc|SSL' /opt/splunkforwarder/var/log/splunk/splunkd.log 2>/dev/null | grep -E 'ERROR|WARN|Connected' | tail -2 | cut -c1-230 | tr '\n' '|')" | tee -a results.md; done
