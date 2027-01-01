#!/bin/bash
# Does a UF 9.1.1 work as a deployment client of Splunk 10.9 through a TLS proxy on 443? Made-up names and passwords only.
set -uo pipefail
PW='Scratch-Pass-1'; KEY='Scratch-Deploy-Key-1'; docker network create dp >/dev/null; : > results.md; C=$PWD/certs; mkdir -p $C
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }
openssl req -x509 -newkey rsa:2048 -nodes -days 9 -subj "/CN=our-ca" -keyout $C/ca.key -out $C/ca.pem 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=ds.test" -keyout $C/s.key -out $C/s.csr 2>/dev/null
openssl x509 -req -in $C/s.csr -CA $C/ca.pem -CAkey $C/ca.key -CAcreateserial -days 9 -out $C/s.crt -extfile <(echo "subjectAltName=DNS:ds.test") 2>/dev/null; chmod -R a+rX $C; chmod a+r $C/*
mkdir -p ds/system ds/apps/sender_key/local; printf '[general]\n[deployment]\npass4SymmKey = %s\n' $KEY > dep.conf
docker run -d --name ds --hostname ds --network dp -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW splunk/splunk:10.9.0 >/dev/null
cat > dyn.yml <<Y
http:
  routers: {ds: {entryPoints: [web], rule: "Host(\`ds.test\`)", service: ds, tls: {}}}
  services: {ds: {loadBalancer: {serversTransport: t, servers: [{url: "https://ds:8089"}]}}}
  serversTransports: {t: {insecureSkipVerify: true}}
tls: {stores: {default: {defaultCertificate: {certFile: /certs/s.crt, keyFile: /certs/s.key}}}}
Y
printf 'entryPoints: {web: {address: ":443"}}\nproviders: {file: {filename: /etc/traefik/dyn.yml}}\naccessLog: {}\n' > tr.yml
docker run -d --name px --network dp --network-alias ds.test -v $C:/certs:ro -v $PWD/tr.yml:/etc/traefik/traefik.yml:ro -v $PWD/dyn.yml:/etc/traefik/dyn.yml:ro traefik:v3 >/dev/null
for i in $(seq 1 60); do [ "$(docker inspect -f '{{.State.Health.Status}}' ds)" = healthy ] && break; sleep 5; done
docker exec -u splunk ds bash -c "mkdir -p /opt/splunk/etc/deployment-apps/sender_key/local /opt/splunk/etc/apps/dsconf/local
printf '[tcpout:homeWWW]\ntoken = 11111111-2222-3333-4444-555555555555\n' > /opt/splunk/etc/deployment-apps/sender_key/local/outputs.conf
printf '[deployment]\npass4SymmKey = $KEY\n' >> /opt/splunk/etc/system/local/server.conf
printf '[serverClass:demo]\nwhitelist.0 = demo-*\n[serverClass:demo:app:sender_key]\nrestartSplunkd = 1\nstateOnClient = enabled\n' > /opt/splunk/etc/system/local/serverclass.conf
/opt/splunk/bin/splunk restart" >/dev/null 2>&1; sleep 20
log "DS $(docker exec -u splunk ds /opt/splunk/bin/splunk version | tail -1); via proxy without a password: $(docker exec ds curl -sk -o /dev/null -w '%{http_code}' -X POST https://ds.test/services/broker/connect/x/x/0/linux-x86_64/8089/9.1.1/x/universal_forwarder/x)"
uf(){ # name clientName key targetUri verify
  local d=$PWD/uf-$1; mkdir -p $d/local; printf '[deployment-client]\nclientName = %s\nphoneHomeIntervalInSecs = 10\n[target-broker:deploymentServer]\ntargetUri = %s\n' $2 $4 > $d/local/deploymentclient.conf
  : > $d/local/server.conf; [ "$3" = - ] || printf '[deployment]\npass4SymmKey = %s\n' $3 >> $d/local/server.conf
  [ "$5" = no ] || printf '[sslConfig]\nsslVerifyServerCert = true\nsslVerifyServerName = true\nsslRootCAPath = %s\n' $5 >> $d/local/server.conf
  chmod -R a+rwX $d; docker run -d --name $1 --hostname $1 --network dp -v $C:/certs:ro -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_PASSWORD=$PW -v $d:/opt/splunkforwarder/etc/apps/dcl splunk/universalforwarder:9.1.1 >/dev/null; }
uf good demo-a $KEY ds.test:443 no; uf goodurl demo-b $KEY https://ds.test:443 no; uf verify demo-c $KEY ds.test:443 /certs/ca.pem
uf badca demo-d $KEY ds.test:443 /etc/ssl/certs/ca-certificates.crt; uf nokey demo-e - ds.test:443 no; uf wrongkey demo-f Wrong-Key-123456 ds.test:443 no; uf othername plain-g $KEY ds.test:443 no
ALL="good goodurl verify badca nokey wrongkey othername"
show(){ log "== $1"; for n in $ALL; do log "$n: app=$(docker exec $n test -f /opt/splunkforwarder/etc/apps/sender_key/local/outputs.conf && echo yes || echo no) btool_token=$(docker exec -u splunk $n /opt/splunkforwarder/bin/splunk btool outputs list tcpout:homeWWW 2>/dev/null | grep -c token)"; done; }
sleep 150; show "after 150 s"; sleep 90; show "after 240 s"
log "proxy codes by call:"; docker logs px 2>&1 | grep -oE '"(GET|POST) /services/[a-z]+/[a-z]+[^"]*" [0-9]+' | sed -E 's#(services/[a-z]+/[a-z]+)[^"]*"#\1"#' | sort | uniq -c | tee -a results.md
log "who got 200 on connect or phonehome:"; docker logs px 2>&1 | grep -E 'broker/(connect|phonehome)' | grep '" 200' | grep -oE '(demo-[a-f]|plain-g)' | sort | uniq -c | tee -a results.md
log "clients on the DS: $(docker exec ds curl -sk -u admin:$PW 'https://localhost:8089/services/deployment/server/clients?output_mode=json&count=0' | grep -oE '"clientName":"[^"]*"' | sort -u | tr '\n' ' ')"
for n in $ALL; do echo "$n log: $(docker exec $n grep -hE 'DC:|DeploymentClient|HttpPubSub|HTTPClient|SSL|X509|phonehome' /opt/splunkforwarder/var/log/splunk/splunkd.log | grep -E 'WARN|ERROR' | tail -2 | cut -c1-260 | tr '\n' '|')" | tee -a results.md; done
docker exec good sed -E 's/(pass4SymmKey = ).*/\1<shown as stored: changed>/' /opt/splunkforwarder/etc/apps/dcl/local/server.conf >/dev/null 2>&1
log "client key on disk encrypted after start: $(docker exec good grep -rhq 'pass4SymmKey = \$7' /opt/splunkforwarder/etc/apps/dcl/local/server.conf && echo yes || echo no); deployed token on client disk in clear: $(docker exec good grep -c 11111111-2222 /opt/splunkforwarder/etc/apps/sender_key/local/outputs.conf)"
true
