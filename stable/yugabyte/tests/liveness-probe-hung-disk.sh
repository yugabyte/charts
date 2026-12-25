#!/bin/bash
# Checks that the yb-tserver liveness probe takes a tserver down when its data disk hangs.
#
#   ./liveness-probe-hung-disk.sh <kube-context> [freeze-seconds] [helm template args...]
#
# Renders the yb-tserver liveness probe and grace period from the chart (CHART, default:
# the chart this script ships in) into a stand-in pod, freezes its data volume with
# fsfreeze, and passes if the stand-in's heartbeats stop while the disk is still frozen.
# The stand-in models a tserver: one process writes and syncs a WAL on the data disk, so
# it hangs in D state with the disk, and one writes a heartbeat every second to an
# emptyDir, which stays writable. PID 1 forwards SIGTERM to both, as tini does, and they
# take its default action, as yb-tserver does without --graceful_shutdown. Point CHART at
# an older checkout to see the probe it replaced never fire.
#
# Needs a cluster whose PVCs are block-backed (GKE: standard-rwo; override with
# STORAGE_CLASS) and permission to run a privileged hostPID pod, which does the freeze.
# Creates namespace yb-probe-test and deletes it at the end (KEEP=1 keeps it). The thaw
# runs inside the freezer pod on exit, so a dropped session cannot leave the volume
# frozen; by hand: kubectl exec freezer -- fsfreeze -u <mount>.
set -euo pipefail
ctx=$1
freeze=${2:-90}
shift $(( $# < 2 ? $# : 2 ))
chart=${CHART:-$(cd "$(dirname "$0")/.." && pwd)}
ns=${NAMESPACE:-yb-probe-test}
sc=${STORAGE_CLASS:-standard-rwo}
k() { kubectl --context "$ctx" -n "$ns" "$@"; }
log() { echo "$(date -u +%H:%M:%S) $*"; }

# Prints {"probe": <livenessProbe>, "grace": <pod terminationGracePeriodSeconds>}.
rendered=$(helm template probe-test "$chart" --show-only templates/service.yaml "$@" \
  | python3 -I -c '
import re, sys
docs = re.split(r"(?m)^---\s*$", sys.stdin.read())
print("\n---\n".join(d for d in docs if re.search(r"(?m)^kind: StatefulSet", d)))' \
  | kubectl --context "$ctx" create --dry-run=client -o json -f - \
  | python3 -I -c '
import json, sys
text, dec, objs, i = sys.stdin.read(), json.JSONDecoder(), [], 0
while text[i:].strip():
    o, i = dec.raw_decode(text, i)
    objs += o.get("items", [o])
    while i < len(text) and text[i].isspace(): i += 1
for o in objs:
    if o["metadata"]["name"].endswith("yb-tserver"):
        spec = o["spec"]["template"]["spec"]
        for c in spec["containers"]:
            if "livenessProbe" in c:
                print(json.dumps({"probe": c["livenessProbe"],
                                  "grace": spec.get("terminationGracePeriodSeconds", 30)}))
                sys.exit()
sys.exit("no yb-tserver liveness probe in the rendered chart")')
log "rendered: $(python3 -I -c 'import json,sys; r=json.loads(sys.argv[1]); r["probe"].pop("exec"); print(r)' "$rendered")"

# A previous run deletes its namespace without waiting.
kubectl --context "$ctx" wait --for=delete "namespace/$ns" --timeout=300s 2>/dev/null || true
kubectl --context "$ctx" create namespace "$ns" --dry-run=client -o yaml \
  | kubectl --context "$ctx" apply -f - >/dev/null
cleanup() {
  [ "${KEEP:-0}" = 1 ] && return
  kubectl --context "$ctx" delete namespace "$ns" --wait=false >/dev/null && log "deleted namespace $ns"
}
trap cleanup EXIT

python3 -I - "$rendered" "$sc" <<'PY' | k apply -f - >/dev/null
import json, sys
r, sc = json.loads(sys.argv[1]), sys.argv[2]
server = """
( while :; do date >> /mnt/disk0/wal; sync /mnt/disk0/wal; sleep 0.2; done ) & wal=$!
( while :; do date +%s > /hb/beat; sleep 1; done ) & hb=$!
trap 'kill -TERM $wal $hb; wait $wal $hb; exit 143' TERM
while :; do sleep 1 & wait $!; done
"""
pvc = {"apiVersion": "v1", "kind": "PersistentVolumeClaim", "metadata": {"name": "data"},
       "spec": {"storageClassName": sc, "accessModes": ["ReadWriteOnce"],
                "resources": {"requests": {"storage": "10Gi"}}}}
pod = {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "probed"},
  "spec": {"terminationGracePeriodSeconds": r["grace"], "containers": [{
    "name": "server", "image": "docker.io/library/debian:bookworm-slim",
    # bash as PID 1 reaps orphans, as tini does in the yugabyte image.
    "command": ["bash", "-c", server],
    # Both data dirs on one volume, so one freeze hangs every path the probe writes.
    "volumeMounts": [{"name": "data", "mountPath": "/mnt/disk0", "subPath": "disk0"},
                     {"name": "data", "mountPath": "/mnt/disk1", "subPath": "disk1"},
                     {"name": "hb", "mountPath": "/hb"}],
    "livenessProbe": r["probe"]}],
    "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "data"}},
                {"name": "hb", "emptyDir": {}}]}}
print(json.dumps({"apiVersion": "v1", "kind": "List", "items": [pvc, pod]}))
PY
log "waiting for the probed pod"
k wait --for=condition=Ready pod/probed --timeout=300s >/dev/null
node=$(k get pod probed -o jsonpath='{.spec.nodeName}')
uid=$(k get pod probed -o jsonpath='{.metadata.uid}')
pv=$(k get pvc data -o jsonpath='{.spec.volumeName}')

python3 -I - "$node" <<'PY' | k apply -f - >/dev/null
import json, sys
print(json.dumps({"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "freezer"},
  "spec": {"nodeName": sys.argv[1], "hostPID": True, "containers": [{
    "name": "freezer", "image": "docker.io/library/debian:bookworm-slim",
    "command": ["sleep", "infinity"], "securityContext": {"privileged": True},
    "volumeMounts": [{"name": "pods", "mountPath": "/host-pods",
                      "mountPropagation": "HostToContainer"}]}],
    "volumes": [{"name": "pods", "hostPath": {"path": "/var/lib/kubelet/pods"}}],
    "tolerations": [{"operator": "Exists"}]}}))
PY
k wait --for=condition=Ready pod/freezer --timeout=300s >/dev/null
mnt=/host-pods/$uid/volumes/kubernetes.io~csi/$pv/mount
beat=/host-pods/$uid/volumes/kubernetes.io~empty-dir/hb/beat
k exec freezer -- test -d "$mnt" || { echo "volume mount not found at $mnt (not a CSI volume?)"; exit 1; }
k exec freezer -- test -f "$beat" || { echo "heartbeat not found at $beat"; exit 1; }
beat_age() { k exec freezer -- bash -c "echo \$(( \$(date +%s) - \$(cat $beat) ))"; }
status() {
  k get pod probed -o jsonpath='phase={.status.phase} ready={.status.containerStatuses[0].ready} restarts={.status.containerStatuses[0].restartCount}'
}

log "node=$node: freezing the data volume for ${freeze}s"
k exec freezer -- bash -c "trap 'fsfreeze -u $mnt' EXIT; fsfreeze -f $mnt; sleep $freeze" &
freezer_exec=$!
start=$(date +%s)
killed_at= down_at= last_log=-10
sleep 15
log "D-state processes on the node:"
k exec freezer -- bash -c 'for d in /proc/[0-9]*; do
  read -r _ _ st _ < "$d/stat" 2>/dev/null || continue
  [ "$st" = D ] && echo "  ${d#/proc/} $(cat "$d/wchan") $(tr "\0" " " < "$d/cmdline" | cut -c1-100)"
done' || true
while kill -0 "$freezer_exec" 2>/dev/null; do
  t=$(( $(date +%s) - start ))
  if [ -z "$killed_at" ] && [ -n "$(k get events -o name \
      --field-selector involvedObject.name=probed,reason=Killing)" ]; then
    killed_at=$t
    log "t=+${t}s kubelet is killing the container"
  fi
  age=$(beat_age)
  if [ -z "$down_at" ] && (( age >= 5 )); then
    down_at=$(( t - age ))
    log "t=+${t}s heartbeats stopped at about t=+${down_at}s"
  fi
  if (( t - last_log >= 10 )); then
    log "t=+${t}s heartbeat age=${age}s $(status)"; last_log=$t
  fi
  sleep 2
done
log "thawed"
sleep 20
log "20s after thaw: $(status)"

echo "== probe events"
k get events --field-selector involvedObject.name=probed --sort-by=.lastTimestamp \
  -o custom-columns=LAST:.lastTimestamp,COUNT:.count,REASON:.reason,MESSAGE:.message \
  | grep -E 'LAST|Unhealthy|Killing' | cut -c1-160

if [ -n "$down_at" ]; then
  echo "PASS: kill started at +${killed_at}s, heartbeats stopped at +${down_at}s of a ${freeze}s disk hang"
elif [ -n "$killed_at" ]; then
  echo "FAIL: kill started at +${killed_at}s but heartbeats continued through the ${freeze}s disk hang"; exit 1
else
  echo "FAIL: no kill during a ${freeze}s disk hang"; exit 1
fi
