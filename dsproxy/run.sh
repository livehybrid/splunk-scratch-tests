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
# Exact client lines, in system/local, on a forwarder that already has the two deployed apps and is sending. Checks as root.
docker exec -u splunk ds bash -c "mkdir -p /opt/splunk/etc/deployment-apps/out/default; printf '[tcpout]\ndefaultGroup = homeWWW\n[tcpout:homeWWW]\nserver = ds:9997\n' > /opt/splunk/etc/deployment-apps/out/default/outputs.conf
printf '[serverClass:demo:app:out]\nrestartSplunkd = 1\nstateOnClient = enabled\n' >> /opt/splunk/etc/system/local/serverclass.conf"
docker exec ds curl -sk -o /dev/null -u admin:$PW https://localhost:8089/services/data/inputs/tcp/cooked -d name=9997
docker exec ds curl -sk -o /dev/null -u admin:$PW -X POST https://localhost:8089/services/deployment/server/config/_reload
X(){ docker exec -u 0 cl bash -c "$1"; }; H=/opt/splunkforwarder
mkdir -p old/default loc/local; printf '[tcpout]\ndefaultGroup = homeWWW\n[tcpout:homeWWW]\nserver = ds:9997\n' > old/default/outputs.conf; printf '[monitor:///tmp/ev.log]\nindex = main\nsourcetype = tt\n' > loc/local/inputs.conf; chmod -R a+rwX old loc
docker run -d --name cl --hostname demo-cl --network dp -v $C:/certs:ro -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_PASSWORD=$PW -v $PWD/loc:$H/etc/apps/loc splunk/universalforwarder:9.1.1 >/dev/null
docker cp old cl:$H/etc/apps/out; X "chown -R splunk: $H/etc/apps/out"
for i in $(seq 1 40); do X "pgrep -x splunkd" >/dev/null && break; sleep 3; done; sleep 20
docker exec -d cl bash -c 'i=0; while true; do i=$((i+1)); echo "$(date -u +%FT%T.%3N)Z n=$i" >> /tmp/ev.log; sleep 1; done'
X "printf '[deployment-client]\nclientName = demo-cl\nsslVerifyServerCert = true\nsslVerifyServerName = true\ncaCertFile = /certs/ca.pem\n\n[target-broker:deploymentServer]\ntargetUri = ds.test:443\n' > $H/etc/system/local/deploymentclient.conf
printf '\n[deployment]\npass4SymmKey = $KEY\n' >> $H/etc/system/local/server.conf; chown splunk: $H/etc/system/local/*.conf"
log "client lines added, restart: $(docker restart cl >/dev/null && echo ok)"; sleep 5
docker exec -d cl bash -c 'i=100000; while true; do i=$((i+1)); echo "$(date -u +%FT%T.%3N)Z n=$i" >> /tmp/ev.log; sleep 1; done'
for w in 90 90; do sleep $w; log "key app present: $(X "test -f $H/etc/apps/sender_key/local/outputs.conf && echo yes || echo no"); token in running config: $(X "$H/bin/splunk btool outputs list tcpout:homeWWW 2>/dev/null | grep -c ^token"); apps: $(X "ls $H/etc/apps | tr '\n' ' '")"; done
log "password on client disk: $(X "grep -A3 '^\[deployment\]' $H/etc/system/local/server.conf | grep pass4 | sed -E 's/= (.{3}).*/= \1.../'")"
log "events since restart (distinct,max-100000): $(docker exec -u splunk ds /opt/splunk/bin/splunk search 'index=main sourcetype=tt n>100000 | eval m=n-100000 | stats dc(n) max(m)' -auth admin:$PW -output csv 2>/dev/null | tail -1)"
X "grep -hE 'DC:|DeployedApp|DeploymentClient|X509Verify|SSLCommon' $H/var/log/splunk/splunkd.log | grep -vE 'default Cert' | tail -14 | cut -c1-210" | tee -a results.md
true
