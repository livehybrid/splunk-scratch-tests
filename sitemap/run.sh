#!/bin/bash
# Multisite indexer cluster on Splunk 10.9: remove a site without site_mappings, then add the mapping from an app folder. Made-up keys.
set -uo pipefail
PW='Scratch-Pass-1'; docker network create sm >/dev/null; : > results.md
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a results.md; }
run(){ docker run -d --name $1 --hostname $1 --network sm -e SPLUNK_START_ARGS=--accept-license -e SPLUNK_GENERAL_TERMS=--accept-sgt-current-at-splunk-com -e SPLUNK_PASSWORD=$PW splunk/splunk:10.9.0 >/dev/null; }
for n in cm p1 p2 p3; do run $n; done
for n in cm p1 p2 p3; do for i in $(seq 1 90); do [ "$(docker inspect -f '{{.State.Health.Status}}' $n)" = healthy ] && break; sleep 5; done; done
X(){ docker exec -u splunk $1 bash -c "$2"; }; SP=/opt/splunk/bin/splunk
A=/opt/splunk/etc/apps/000_overlay/local
cmconf(){ X cm "mkdir -p $A; printf '[general]\nsite = site1\n[clustering]\nmode = manager\nmultisite = true\navailable_sites = $1\nsite_replication_factor = origin:1,total:2\nsite_search_factor = origin:1,total:2\nreplication_factor = 2\nsearch_factor = 2\npass4SymmKey = scratch-key-123456\nrestart_timeout = 30\n' > $A/server.conf"; }
rs(){ X $1 "$SP restart" >/dev/null 2>&1; }
cmconf site1,site2,site3; rs cm
for i in 1 2 3; do X p$i "mkdir -p $A; printf '[general]\nsite = site$i\n[replication_port://9887]\n[clustering]\nmode = peer\nmanager_uri = https://cm:8089\npass4SymmKey = scratch-key-123456\n' > $A/server.conf"; rs p$i; done
G(){ docker exec cm curl -sk -u admin:$PW "https://localhost:8089$1"; }
h(){ G "/services/cluster/manager/health?output_mode=json" | python3 -c "import json,sys; c=json.load(sys.stdin)['entry'][0]['content']; print({k:c[k] for k in ('all_data_is_searchable','replication_factor_met','search_factor_met','site_replication_factor_met','site_search_factor_met') if k in c})" 2>/dev/null || echo unreadable; }
fx(){ G "/services/cluster/manager/fixup?level=$1&output_mode=json&count=0" | python3 -c "
import json,sys,collections
e=json.load(sys.stdin)['entry']; r=collections.Counter((x['content'].get('latest') or {}).get('reason','?')[:150] for x in e); print(len(e),dict(r.most_common(4)))" 2>/dev/null || echo unreadable; }
state(){ log "$1: $(h)"; log "   fixups RF: $(fx replication_factor)  SF: $(fx search_factor)"; }
good(){ for i in $(seq 1 $1); do case "$(h)" in *"'site_replication_factor_met': '1', 'site_search_factor_met': '1'"*|*"'site_replication_factor_met': True, 'site_search_factor_met': True"*) return 0;; esac; sleep 10; done; return 1; }
good 30; state "A three sites up"
rs p3; sleep 30; good 30; state "A2 site3 peer restarted (its hot buckets rolled)"
X p3 "$SP offline -auth admin:$PW" >/dev/null 2>&1; docker stop p3 >/dev/null; sleep 20
cmconf site1,site2; rs cm; good 24; state "B site3 removed, no mapping (waited up to 4 min)"
PID=$(X cm "head -1 /opt/splunk/var/run/splunk/splunkd.pid")
X cm "sed -i '/^available_sites/a site_mappings = site3:site1' $A/server.conf; $SP btool server list clustering | grep site_map" | tee -a results.md
log "C reload: conf-server $(G '/services/configs/conf-server/_reload' -o /dev/null; docker exec cm curl -sk -o /dev/null -w '%{http_code}' -X POST -u admin:$PW https://localhost:8089/services/configs/conf-server/_reload) cluster/config $(docker exec cm curl -sk -o /dev/null -w '%{http_code}' -X POST -u admin:$PW https://localhost:8089/services/cluster/config/_reload)"
good 12; state "C mapping in the app folder, reloaded only, same pid $([ "$PID" = "$(X cm "head -1 /opt/splunk/var/run/splunk/splunkd.pid")" ] && echo yes || echo no)"
rs cm; good 30; state "D after a manager restart"
X cm "sed -i 's/^site_mappings.*/site_mappings = default_mapping:site2/' $A/server.conf"; rs cm; good 30; state "E default_mapping only"
X cm "sed -i 's/^site_mappings.*/site_mappings = site3:site1,default_mapping:site1/' $A/server.conf"; rs cm; good 30; state "F both forms together"
X cm "sed -i 's/^site_mappings.*/site_mappings = site3:site9/' $A/server.conf"; X cm "$SP restart" 2>&1 | grep -iE "error|invalid|site" | head -4 | tee -a results.md; sleep 20; state "G mapped to a site that does not exist"
X cm "grep -hiE 'site_map|site mapping|available_sites' /opt/splunk/var/log/splunk/splunkd.log | tail -5 | cut -c1-260" | tee -a results.md
true
