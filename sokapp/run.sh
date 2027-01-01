#!/bin/bash
# Splunk Operator 3.3.0 in kind: an app put into S3 by Terraform under a fixed key,
# installed, updated, retired, removed. $1 = sh | shc. Made-up data.
set -uo pipefail
SHAPE=$1; HERE=$(cd "$(dirname "$0")/.." && pwd); W=$(mktemp -d); cd "$W"; : > $HERE/results.md
log(){ echo "[$(date -u +%H:%M:%S)] $*" | tee -a $HERE/results.md; }
SPL=docker.io/splunk/splunk:10.9.0; OP=ghcr.io/livehybrid/splunk-operator:3.3.0-lh.1; S3=docker.io/versity/versitygw:v1.12.0
SGT=--accept-sgt-current-at-splunk-com
AK=lab; SK=$(openssl rand -hex 12)
kind create cluster --name sok --wait 5m || exit 1
for i in $SPL $OP $S3; do docker pull -q $i; kind load docker-image $i --name sok; docker rmi -f $i >/dev/null; done
df -h / | tail -1
kubectl create ns s3lab; kubectl -n s3lab apply -f - <<Y
apiVersion: apps/v1
kind: Deployment
metadata: {name: s3lab}
spec:
  selector: {matchLabels: {app: s3lab}}
  template:
    metadata: {labels: {app: s3lab}}
    spec:
      containers:
      - name: gw
        image: $S3
        args: [--port, ":9000", posix, /data]
        env: [{name: ROOT_ACCESS_KEY_ID, value: $AK}, {name: ROOT_SECRET_ACCESS_KEY, value: $SK}]
        ports: [{containerPort: 9000}]
        volumeMounts: [{name: d, mountPath: /data}]
      volumes: [{name: d, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: s3lab}
spec: {selector: {app: s3lab}, ports: [{port: 9000}]}
Y
kubectl -n s3lab rollout status deploy/s3lab --timeout=300s
kubectl -n s3lab port-forward svc/s3lab 9000:9000 >/dev/null 2>&1 &
sleep 6
mkdir tf; cat > tf/main.tf <<'TF'
variable "sk" {}
variable "file" {}
variable "present" { default = true }
provider "aws" {
  region                      = "us-east-1"
  access_key                  = "lab"
  secret_key                  = var.sk
  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true
  s3_use_path_style           = true
  endpoints { s3 = "http://127.0.0.1:9000" }
}
resource "aws_s3_bucket" "apps" { bucket = "lab-apps" }
resource "aws_s3_object" "app" {
  count       = var.present ? 1 : 0
  bucket      = aws_s3_bucket.apps.bucket
  key         = "test-apps/lh_sok_test.tgz"
  source      = var.file
  source_hash = filesha256(var.file)
}
TF
terraform -chdir=tf init -input=false -no-color | tail -1
tfa(){ terraform -chdir=tf apply -auto-approve -input=false -no-color -var sk=$SK -var file=$W/lh_sok_test.tgz "$@" | tail -1 | tee -a $HERE/results.md; }
mk(){
  mkdir -p lh_sok_test/default lh_sok_test/metadata
  printf '[install]\nstate = %s\n[id]\nname = lh_sok_test\nversion = %s\n[package]\nid = lh_sok_test\n[launcher]\nversion = %s\n[ui]\nis_visible = true\nlabel = SOK test app\n' $2 $1 $1 > lh_sok_test/default/app.conf
  printf '[]\naccess = read : [ * ]\n' > lh_sok_test/metadata/default.meta
  tar czf lh_sok_test.tgz lh_sok_test; log "terraform puts $1 ($2)"; tfa; }
mk 1.0.0 enabled
helm repo add splunk https://splunk.github.io/splunk-operator/ >/dev/null; helm repo add jetstack https://charts.jetstack.io >/dev/null; helm repo update >/dev/null
helm upgrade --install cert-manager jetstack/cert-manager --version v1.21.3 -n cert-manager --create-namespace --set crds.enabled=true --wait --timeout 8m | tail -1
git clone -q https://github.com/splunk/splunk-operator op && git -C op checkout -q 306401bc5
kubectl kustomize op/config/crd | kubectl apply --server-side --force-conflicts -f - | tail -2
helm install sok splunk/splunk-operator --version 3.3.0 -n splunk-operator --create-namespace \
  --set splunkOperator.image.repository=$OP --set splunkOperator.image.pullPolicy=IfNotPresent \
  --set splunkOperator.splunkGeneralTerms="$SGT" --set image.repository=$SPL --wait --timeout 10m \
  || { kubectl -n splunk-operator describe pods | tail -40; log "operator did not install"; exit 1; }
kubectl create ns splunk; kubectl -n splunk create secret generic s3-apps --from-literal=s3_access_key=$AK --from-literal=s3_secret_key=$SK
if [ $SHAPE = sh ]; then KIND=Standalone; RES=standalone; POD=splunk-t-standalone-0; SCOPE=local; X=""
else KIND=SearchHeadCluster; RES=searchheadcluster; POD=splunk-t-search-head-0; SCOPE=cluster; X="replicas: 3"; fi
kubectl apply -f - <<Y
apiVersion: enterprise.splunk.com/v4
kind: $KIND
metadata: {name: t, namespace: splunk}
spec:
  $X
  etcVolumeStorageConfig: {ephemeralStorage: true}
  varVolumeStorageConfig: {ephemeralStorage: true}
  resources: {requests: {cpu: 100m, memory: 512Mi}, limits: {cpu: "4", memory: 5Gi}}
  appRepo:
    appsRepoPollIntervalSeconds: 60
    defaults: {volumeName: appvol, scope: $SCOPE}
    appSources: [{name: test-apps, location: test-apps/}]
    volumes: [{name: appvol, storageType: s3, provider: minio, path: lab-apps, region: us-east-1, endpoint: "http://s3lab.s3lab.svc.cluster.local:9000", secretRef: s3-apps}]
Y
PW(){ kubectl -n splunk get secret splunk-splunk-secret -o jsonpath='{.data.password}' | base64 -d; }
st(){ kubectl -n splunk exec ${1:-$POD} -- curl -sk -u "admin:$(PW)" "https://localhost:8089/services/apps/local/lh_sok_test?output_mode=json" 2>/dev/null \
  | python3 -c "import json,sys; c=json.load(sys.stdin)['entry'][0]['content']; print('version='+str(c['version']),'disabled='+str(c['disabled']).lower())" 2>/dev/null || echo absent; }
ups(){ kubectl -n splunk get pods -o custom-columns=P:.metadata.name,R:.status.containerStatuses[0].restartCount,U:.metadata.uid --no-headers | md5sum | cut -c1-8; }
w(){ local i=0 s
  while [ $i -lt $2 ]; do s=$(st); [ "$s" = "$1" ] && { log "  on $POD: $s after ~${i}s"; return 0; }; i=$((i+15)); sleep 15; done
  log "  TIMEOUT wanted '$1', have '$s', phase $(kubectl -n splunk get $RES t -o jsonpath='{.status.phase}')"
  kubectl -n splunk get pods; kubectl -n splunk-operator logs deploy/splunk-operator-controller-manager --tail=400 | grep -iE error | tail -5; return 1; }
for i in $(seq 1 100); do [ "$(kubectl -n splunk get $RES t -o jsonpath='{.status.phase}')" = Ready ] && break; sleep 15; done
log "$KIND $(kubectl -n splunk get $RES t -o jsonpath='{.status.phase}') ($((i*15))s)"
w "version=1.0.0 disabled=false" 900; U=$(ups)
mk 1.0.1 enabled; w "version=1.0.1 disabled=false" 900
[ $SHAPE = shc ] && log "  other members: $(st splunk-t-search-head-1) | $(st splunk-t-search-head-2)"
log "pods replaced by the update: $([ "$U" = "$(ups)" ] && echo no || echo yes)"
mk 1.0.2 disabled; w "version=1.0.2 disabled=true" 900
mk 1.0.3 enabled; w "version=1.0.3 disabled=false" 900
tfa -var present=false; log "terraform removed the object"; sleep 240; log "4 min later: $(st)"
true
