#!/usr/bin/env bash
# Repeatable fault drills for the lab. One fault at a time; the symptom is shown, the cause is not.
#
#   drill.sh list            names of all drills
#   drill.sh break [name]    inject one fault (random if no name) and print the symptom
#   drill.sh hint            which topic of the explanation page the current fault belongs to
#   drill.sh check           is the current fault fixed?
#   drill.sh fix             put the whole lab back to known good (idempotent, also after a half fix)
#
# Called through the Makefile (make break, make hint, make check, make fix).
# Only ever touches the kind-lab context through the lab's own kubeconfig.
set -euo pipefail

LAB="$(cd "$(dirname "$0")/.." && pwd)"
export KUBECONFIG="$LAB/kubeconfig"
HELM="$LAB/bin/helm"
STATE="$LAB/drills/.current" # "<name> <epoch of break>"
TF="$LAB/drills/tf"
NS=lab
NODE=lab-control-plane
CHAT_MODEL=qwen3:1.7b
EMBED_MODEL=nomic-embed-text
BENCH_MODEL=qwen3:0.6b
URL=https://hayhooks.lab.localhost:8443
CURL=(curl -sf --max-time 10 --cacert "$LAB/lab-ca.crt")

DRILLS=(image crash pending oom ready selector route model config pvc cert helm-stuck node tf-drift tf-lock
  nodesel spread pdb partition infer-oom infer-cold infer-overload)

k() { kubectl -n "$NS" "$@"; }
say() { printf '%s\n' "$*"; }
die() { say "drill: $*" >&2; exit 1; }

[[ "$(kubectl config current-context)" == kind-lab ]] || die "kubeconfig is not kind-lab, refusing to touch anything"

# ---------- helpers ----------

# Recreate kills the old pod first, so a broken rollout becomes a real outage instead of a stuck rollout.
recreate() { k patch deploy/hayhooks -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null}}}' >/dev/null; }
rolling() { k patch deploy/hayhooks -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxSurge":"25%","maxUnavailable":"25%"}}}}' >/dev/null; }

gateway_ok() { "${CURL[@]}" "$URL/status" >/dev/null 2>&1; }
rolled_out() { k rollout status "$1" --timeout=5s >/dev/null 2>&1; }
ask_ok() {
  jq -n '{question: "What does Hayhooks do in this lab?"}' |
    curl -sf --max-time 300 --cacert "$LAB/lab-ca.crt" -H 'content-type: application/json' \
      -X POST "$URL/ask/run" -d @- >/dev/null 2>&1
}
tofu_() { (cd "$TF" && tofu "$@"); }
tf_ready() {
  kubectl get ns drills >/dev/null 2>&1 || kubectl create ns drills >/dev/null
  [[ -d "$TF/.terraform" ]] || tofu_ init -input=false >/dev/null
  tofu_ apply -auto-approve -input=false >/dev/null
}
# Removes the field-ownership entries of every kubectl manager from one object's managedFields.
drop_kubectl_owners() {
  local kept
  kept=$(k get "$1" -o json --show-managed-fields | jq -c '[.metadata.managedFields[] | select(.manager | startswith("kubectl") | not)]')
  [[ "$kept" == "[]" ]] && return 0
  k patch "$1" --type=json -p "[{\"op\":\"replace\",\"path\":\"/metadata/managedFields\",\"value\":$kept}]" >/dev/null
}
tf_lease() { kubectl -n drills get lease -o name 2>/dev/null | grep tfstate || true; }

# ---------- faults: break_<name> injects, verify_<name> says whether it is gone ----------

symptom() {
  case "$1" in
    image)      say "A new Hayhooks version was rolled out a few minutes ago. The rollout never finishes." ;;
    crash)      say "Hayhooks is down: make ask fails." ;;
    pending)    say "After a resource tuning change, Hayhooks is down." ;;
    oom)        say "After a resource tuning change, Hayhooks is down." ;;
    ready)      say "kubectl shows the Hayhooks pod Running but 0/1 Ready for minutes, and the deployment has no available replica. Odd: the API still answers through the gateway. Why is it not Ready, and why does it still answer?" ;;
    selector)   say "The Hayhooks pod is Running and Ready, but every request through the gateway fails." ;;
    route)      say "The Hayhooks pod is Running and Ready, but every request through the gateway fails." ;;
    model)      say "Everything is green, but make ask returns an error." ;;
    config)     say "A colleague changed the ask pipeline in the ConfigMap 10 minutes ago so answers come in German. Answers are still English." ;;
    pvc)        say "Qdrant was restarted for maintenance and never came back. make ask fails." ;;
    cert)       say "curl and the browser can no longer connect to $URL." ;;
    helm-stuck) say "Deploying Hayhooks (make hayhooks) is refused." ;;
    node)       say "After a node maintenance window, Hayhooks is down." ;;
    tf-drift)   say "Someone says the platform settings were changed by hand last night. Find what differs from code (drills/tf), then decide: put code back, or take the change into code." ;;
    tf-lock)    say "A colleague's laptop crashed during tofu apply in drills/tf. Now tofu plan there fails." ;;
    nodesel)    say "Hayhooks was moved to the customer's GPU nodes this morning. Since then it is down." ;;
    spread)     say "For high availability Hayhooks now runs 2 replicas, kept on separate nodes. Only 1 of 2 is ever Ready. Get both Ready on this one-node cluster, and say what you gave up." ;;
    pdb)        say "The node upgrade is blocked: 'kubectl drain lab-control-plane --pod-selector=app=hayhooks --ignore-daemonsets --dry-run=server --timeout=20s' never evicts Hayhooks. Make it drainable while one Hayhooks pod always keeps serving." ;;
    infer-oom)  say "A customer sends long documents, so this morning the llama-server engine got a 40k-token context (--ctx-size). Since then that endpoint is down. They need a context of at least 8192 tokens." ;;
    infer-cold) say "Our deploy pipeline runs 'kubectl rollout restart deploy/llama-server', waits for 'kubectl rollout status', then port-forwards to svc/llama-server and sends one chat request as a smoke test. Since the last chart change that smoke test fails after every deploy; a few seconds later the same request works." ;;
    infer-overload) say "Chat on the llama-server engine is fine for one user, but with a few users at once answers take many seconds to even start. SLO: time to first token p95 under $OVERLOAD_TTFT_P95 s at 4 concurrent users. Reproduce: make loadtest E=llama C=4." ;;
    partition)  say "Qdrant was switched to debug logging (QDRANT__LOG_LEVEL on the StatefulSet) half an hour ago. Its pod still runs without it, and deleting the pod did not help." ;;
  esac
}

hint() {
  case "$1" in
    image|crash) say "Topic 3, step 4 (the four states). For image also Topic 1, step 2 (rolling update)." ;;
    pending)     say "Topic 3, steps 3 and 4 (requests, Pending)." ;;
    oom)         say "Topic 3, step 3 (limits)." ;;
    ready)       say "Topic 3, step 1 (readiness probe)." ;;
    selector)    say "Topic 1, steps 3 and 4 (labels, Service, endpoints)." ;;
    route)       say "Topic 1, step 5 (Gateway and HTTPRoute)." ;;
    model)       say "Topic 3, step 5, and the concrete example, step 8 (what the app says)." ;;
    config)      say "Topic 2, step 3 (changes do not restart Pods)." ;;
    pvc)         say "Topic 2, step 4 (PersistentVolumeClaim, StorageClass)." ;;
    cert)        say "Topic 5, step 4 (operator), and the concrete example, step 4." ;;
    helm-stuck)  say "Topic 4, steps 3 to 5 (release, revisions, traps)." ;;
    node)        say "Topic 3, step 4 (Pending), and Key terms: taint." ;;
    tf-drift)    say "Topic 7, step 5 (drift)." ;;
    tf-lock)     say "Topic 7, step 4 (remote state and locking)." ;;
    nodesel)     say "Topic 8, steps 1 and 2 (filter, nodeSelector)." ;;
    spread)      say "Topic 8, step 3 (anti-affinity, hard versus soft rules)." ;;
    pdb)         say "Topic 8, step 4 (PodDisruptionBudget, ALLOWED DISRUPTIONS)." ;;
    partition)   say "Topic 8, step 6 (StatefulSet updates, partition)." ;;
    infer-oom)   say "Topic 3, step 3 (limits). For inference: memory is weights plus KV cache, and the KV cache grows with the context size. In kind an OOM kill can show as Error with exit code 137 instead of OOMKilled." ;;
    infer-cold)  say "Topic 3, step 1 (readiness probe). An inference server's process is up long before its model is loaded; its health endpoint knows the difference." ;;
    infer-overload) say "Inference serving: parallel slots and continuous batching. Grafana dashboard llama-server, panel Requests processing and deferred." ;;
  esac
}

break_image() { k set image deploy/hayhooks hayhooks=lab/hayhooks:0.2 >/dev/null; }
verify_image() { rolled_out deploy/hayhooks && gateway_ok; }

break_crash() { recreate; k set env deploy/hayhooks HAYHOOKS_PORT=tcp://10.96.0.99:1416 >/dev/null; }
verify_crash() { rolled_out deploy/hayhooks && gateway_ok; }

break_pending() { recreate; k set resources deploy/hayhooks --requests=memory=64Gi --limits=memory=64Gi >/dev/null; }
verify_pending() { rolled_out deploy/hayhooks && gateway_ok; }

break_oom() { recreate; k set resources deploy/hayhooks --requests=memory=32Mi --limits=memory=48Mi >/dev/null; }
verify_oom() { rolled_out deploy/hayhooks && gateway_ok; }

break_ready() {
  recreate
  k patch deploy/hayhooks --type=json \
    -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/statuz"}]' >/dev/null
}
verify_ready() { rolled_out deploy/hayhooks && gateway_ok; }

break_selector() { k patch svc/hayhooks -p '{"spec":{"selector":{"app":"hayhook"}}}' >/dev/null; }
verify_selector() { gateway_ok; }

break_route() {
  k patch httproute/hayhooks --type=json -p '[{"op":"replace","path":"/spec/rules/0/backendRefs/0/port","value":1417}]' >/dev/null
}
verify_route() { gateway_ok; }

break_model() { k set env deploy/hayhooks CHAT_MODEL=qwen3:4b >/dev/null; }
verify_model() { ask_ok; }

break_config() {
  k get cm hayhooks-pipelines -o json |
    jq '.data["ask.py"] |= sub("say so\\.\""; "say so. Always answer in German.\"")' |
    kubectl apply -f - >/dev/null 2>&1
}
# Fixed once a Hayhooks pod started after the change (the mounted file changed, the loaded code did not).
verify_config() {
  local started
  started=$(k get pods -l app=hayhooks -o json | jq '[.items[].metadata.creationTimestamp | fromdateiso8601] | min')
  [[ "$started" -gt "$(cut -d' ' -f2 "$STATE")" ]] && rolled_out deploy/hayhooks
}

# Replaces Qdrant's volume claim with one for a StorageClass that does not exist. The stored documents are lost.
break_pvc() {
  k scale sts/qdrant --replicas=0 >/dev/null
  k wait --for=delete pod/qdrant-0 --timeout=2m >/dev/null 2>&1 || true
  k delete pvc qdrant-storage-qdrant-0 --wait=true >/dev/null
  k apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata: { name: qdrant-storage-qdrant-0, labels: { app: qdrant, app.kubernetes.io/instance: qdrant } }
spec:
  storageClassName: fast-ssd
  accessModes: [ReadWriteOnce]
  resources: { requests: { storage: 2Gi } }
EOF
  k scale sts/qdrant --replicas=1 >/dev/null
}
verify_pvc() { rolled_out sts/qdrant; }

# Points the wildcard certificate at an issuer that does not exist and removes the issued secret.
break_cert() {
  k patch certificate/lab-gateway-tls --type=merge -p '{"spec":{"issuerRef":{"name":"lab-ca-missing"}}}' >/dev/null
  k delete secret lab-gateway-tls >/dev/null
}
verify_cert() { k wait --for=condition=Ready certificate/lab-gateway-tls --timeout=5s >/dev/null 2>&1 && gateway_ok; }

# Starts an upgrade that waits for a pod that never gets ready, then kills Helm hard mid-operation.
break_helm-stuck() {
  "$HELM" upgrade hayhooks "$LAB/charts/hayhooks" -n "$NS" --reuse-values --set image.tag=0.2 \
    --force-conflicts --wait --timeout 10m >/dev/null 2>&1 &
  local pid=$! i
  # Kill as soon as the release record says pending-upgrade; Helm 4 would otherwise notice the
  # failing pod itself and mark the release failed, which leaves nothing stuck.
  for i in $(seq 1 60); do
    [[ "$("$HELM" status hayhooks -n "$NS" -o json 2>/dev/null | jq -r .info.status)" == pending-upgrade ]] && break
    sleep 0.5
  done
  kill -9 "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}
verify_helm-stuck() { [[ "$("$HELM" status hayhooks -n "$NS" -o json | jq -r .info.status)" == deployed ]] && rolled_out deploy/hayhooks; }

break_node() {
  kubectl taint nodes "$NODE" drill=maintenance:NoSchedule --overwrite >/dev/null
  k delete pod -l app=hayhooks --wait=false >/dev/null
}
verify_node() { rolled_out deploy/hayhooks && gateway_ok; }

break_tf-drift() {
  tf_ready
  kubectl -n drills patch cm platform-settings --type=merge -p '{"data":{"log_level":"debug","replicas":"3"}}' >/dev/null
}
verify_tf-drift() { tofu_ plan -detailed-exitcode -input=false -lock-timeout=0s >/dev/null 2>&1; }

# An apply that sleeps inside a provisioner holds the lock; killing tofu hard leaves the lock behind.
break_tf-lock() {
  tf_ready
  (cd "$TF" && exec tofu apply -auto-approve -input=false -var "run_id=$RANDOM" -var sleep_seconds=117) >/dev/null 2>&1 &
  local pid=$! i
  for i in $(seq 1 60); do [[ -n "$(tf_lease)" ]] && kubectl -n drills get lease -o json | jq -e '.items[] | select(.spec.holderIdentity != null and .spec.holderIdentity != "")' >/dev/null 2>&1 && break; sleep 1; done
  sleep 3
  kill -9 "$pid" 2>/dev/null || true
  pkill -f "sleep 117" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}
verify_tf-lock() { tofu_ plan -input=false -lock-timeout=0s >/dev/null 2>&1; }

# ---------- scheduling and stateful drills (one node: lab-control-plane) ----------

# Pins Hayhooks to a node label nobody has. Fixed by dropping the selector or labelling the node.
break_nodesel() { recreate; k patch deploy/hayhooks -p '{"spec":{"template":{"spec":{"nodeSelector":{"gpu":"true"}}}}}' >/dev/null; }
verify_nodesel() { rolled_out deploy/hayhooks && gateway_ok; }

# Two replicas with a hard "never on the same node" rule on a one-node cluster: the second stays Pending.
# Recreate so the old pod does not also block the new ones.
break_spread() {
  recreate
  k patch deploy/hayhooks -p '{"spec":{"replicas":2,"template":{"spec":{"affinity":{"podAntiAffinity":{
    "requiredDuringSchedulingIgnoredDuringExecution":[{"labelSelector":{"matchLabels":{"app":"hayhooks"}},
    "topologyKey":"kubernetes.io/hostname"}]}}}}}}' >/dev/null
}
# Scaling back to 1 is not a fix: the ticket asks for 2.
verify_spread() { [[ "$(k get deploy/hayhooks -o jsonpath='{.spec.replicas}')" -ge 2 ]] && rolled_out deploy/hayhooks && gateway_ok; }

# minAvailable 1 on a single replica leaves 0 allowed disruptions, so every eviction is refused.
break_pdb() { k create pdb hayhooks --selector=app=hayhooks --min-available=1 >/dev/null; }
# Deleting the budget or switching to maxUnavailable gives up the "one pod always serves" guarantee.
verify_pdb() {
  k get pdb/hayhooks -o json 2>/dev/null |
    jq -e '(.spec.minAvailable | type) == "number" and .spec.minAvailable >= 1 and .status.disruptionsAllowed >= 1' >/dev/null &&
    gateway_ok
}

# partition 1 means only ordinals >= 1 get the new template; qdrant-0 is recreated at the old revision.
break_partition() {
  k patch sts/qdrant --type=merge -p '{"spec":{"updateStrategy":{"rollingUpdate":{"partition":1}}}}' >/dev/null
  k set env sts/qdrant QDRANT__LOG_LEVEL=DEBUG >/dev/null
  k delete pod qdrant-0 --wait=false >/dev/null # the colleague's restart attempt from the ticket
}
# Removing the env var would also make the revisions match; the running pod must carry it.
verify_partition() {
  k get sts/qdrant -o json | jq -e '.status.currentRevision == .status.updateRevision' >/dev/null &&
    rolled_out sts/qdrant &&
    k get pod/qdrant-0 -o json | jq -e '[.spec.containers[0].env[]? | select(.name == "QDRANT__LOG_LEVEL" and .value == "DEBUG")] | length == 1' >/dev/null
}

# ---------- inference drills: run on the llama-server engine (make engine E=llama) ----------

OVERLOAD_TTFT_P95=2

# Switches to llama-server at chart defaults (4 slots, 4096 context); Ollama goes to 0, so make ask fails meanwhile.
engine_llama() { make -C "$LAB" engine E=llama >/dev/null; }
# Value of one llama-server flag in the Deployment's args, e.g. llama_arg --parallel.
llama_arg() { k get deploy/llama-server -o json | jq -r --arg f "$1" '.spec.template.spec.containers[0].args | .[index($f) + 1] // empty'; }
# Replaces one flag's value in the args (rolls the pod).
set_llama_arg() {
  local args
  args=$(k get deploy/llama-server -o json | jq -c --arg f "$1" --arg v "$2" '.spec.template.spec.containers[0].args | .[index($f) + 1] = $v')
  k patch deploy/llama-server --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/args\",\"value\":$args}]" >/dev/null
}
# One short chat request to llama-server through a port-forward to its Service, like the ticket's
# smoke test. A port-forward goes straight to a pod, so the answer is that pod's, not kube-proxy's.
llama_chat() {
  local log port pf ok=1
  log=$(mktemp)
  kubectl -n "$NS" port-forward svc/llama-server :8080 >"$log" 2>&1 &
  pf=$!
  for _ in $(seq 1 50); do
    port=$(grep -oE '127\.0\.0\.1:[0-9]+' "$log" | head -1 | cut -d: -f2)
    [[ -n "$port" ]] && break
    sleep 0.1
  done
  [[ -n "$port" ]] && curl -sf --max-time 60 "http://127.0.0.1:$port/v1/chat/completions" -H 'content-type: application/json' \
    -d '{"messages":[{"role":"user","content":"Say OK."}],"max_tokens":4}' >/dev/null 2>&1 && ok=0
  kill "$pf" 2>/dev/null || true
  rm -f "$log"
  return "$ok"
}

# A 40k context needs ~4.5 GB of KV cache on top of the weights; the limit is 2Gi.
break_infer-oom() { engine_llama; set_llama_arg --ctx-size 40960; }
verify_infer-oom() { [[ "$(llama_arg --ctx-size)" -ge 8192 ]] && rolled_out deploy/llama-server && llama_chat; }

# Without a readiness probe the pod is Ready as soon as the process starts, seconds before the model is loaded.
break_infer-cold() {
  engine_llama
  k patch deploy/llama-server --type=json -p '[{"op":"remove","path":"/spec/template/spec/containers/0/readinessProbe"}]' >/dev/null
}
# The ticket's smoke test, twice, plus a probe that asks the health endpoint (a TCP check would pass too early).
verify_infer-cold() {
  k get deploy/llama-server -o json | jq -e '.spec.template.spec.containers[0] | [.readinessProbe, .startupProbe][]? |
    select(.httpGet.path == "/health" or .httpGet.path == "/v1/health")' >/dev/null || return 1
  local i
  for i in 1 2; do
    k rollout restart deploy/llama-server >/dev/null
    k rollout status deploy/llama-server --timeout=5m >/dev/null && llama_chat || return 1
  done
}

# One slot: concurrent requests queue behind each other, so time to first token grows with the queue.
break_infer-overload() { engine_llama; set_llama_arg --parallel 1; }
verify_infer-overload() {
  [[ "$(llama_arg --parallel)" -ge 4 ]] && rolled_out deploy/llama-server &&
    python3 "$LAB/loadtest/loadtest.py" --target svc/llama-server:8080 --model "$BENCH_MODEL" -c 4 \
      --max-ttft-p95 "$OVERLOAD_TTFT_P95" --no-save
}

# ---------- known good ----------

# kubectl patches take over field ownership; Helm 4 applies server-side and then refuses to
# upgrade or roll back with a conflict. So every reset re-applies the releases with
# --force-conflicts, which hands those fields back to Helm. Safe to run at any time.
restore() {
  local name="" rev
  [[ -f "$STATE" ]] && name=$(cut -d' ' -f1 "$STATE")
  say "restoring the lab to known good ..."
  kubectl taint nodes "$NODE" drill- >/dev/null 2>&1 || true
  kubectl label nodes "$NODE" gpu- >/dev/null 2>&1 || true
  k delete pdb hayhooks --ignore-not-found >/dev/null
  # The chart sets no scheduling rules, so Helm would leave these behind.
  k patch deploy/hayhooks --type=json -p '[{"op":"remove","path":"/spec/template/spec/nodeSelector"}]' >/dev/null 2>&1 || true
  k patch deploy/hayhooks --type=json -p '[{"op":"remove","path":"/spec/template/spec/affinity"}]' >/dev/null 2>&1 || true
  k patch deploy/hayhooks --type=json -p '[{"op":"remove","path":"/spec/template/spec/topologySpreadConstraints"}]' >/dev/null 2>&1 || true

  # A release left in pending-* must be rolled back before it accepts an upgrade.
  if [[ "$("$HELM" status hayhooks -n "$NS" -o json | jq -r .info.status)" == pending-* ]]; then
    rev=$("$HELM" history hayhooks -n "$NS" -o json | jq -r '[.[] | select(.status == "deployed" or .status == "superseded")] | last | .revision')
    "$HELM" rollback hayhooks "$rev" -n "$NS" --force-conflicts >/dev/null 2>&1 || true
  fi
  # Fields the chart does not manage go back by hand; Helm restores everything else.
  k set env deploy/hayhooks HAYHOOKS_PORT- >/dev/null
  rolling
  "$HELM" upgrade hayhooks "$LAB/charts/hayhooks" -n "$NS" --reset-values \
    --set backends.embedModel="$EMBED_MODEL" --set backends.chatModel="$CHAT_MODEL" \
    --force-conflicts --wait --timeout 5m >/dev/null
  # The config drill may have loaded changed code into a running pod: start fresh pods.
  if [[ "$name" == config ]]; then
    k rollout restart deploy/hayhooks >/dev/null
    k rollout status deploy/hayhooks --timeout=5m >/dev/null
  fi

  if [[ "$name" == cert || "$(k get certificate lab-gateway-tls -o jsonpath='{.spec.issuerRef.name}')" != lab-ca ]]; then
    "$HELM" upgrade lab-gateway "$LAB/charts/lab-gateway" -n "$NS" --reuse-values --force-conflicts --wait >/dev/null
  fi
  k wait --for=condition=Ready certificate/lab-gateway-tls --timeout=3m >/dev/null

  local sc
  sc=$(k get pvc qdrant-storage-qdrant-0 -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)
  if [[ "$name" == pvc || "$sc" != standard ]]; then
    if [[ "$sc" != standard ]]; then
      k scale sts/qdrant --replicas=0 >/dev/null
      k wait --for=delete pod/qdrant-0 --timeout=2m >/dev/null 2>&1 || true
      k delete pvc qdrant-storage-qdrant-0 --ignore-not-found --wait=true >/dev/null
    fi
    "$HELM" upgrade qdrant qdrant --repo https://qdrant.github.io/qdrant-helm --version 1.20.2 -n "$NS" \
      -f "$LAB/apps/qdrant.yaml" --force-conflicts --wait --timeout 5m >/dev/null
    k rollout status sts/qdrant --timeout=5m >/dev/null
    for _ in $(seq 1 30); do gateway_ok && break; sleep 2; done
    say "qdrant has a new empty volume: re-seeding"
    make -C "$LAB" seed >/dev/null
  fi

  # partition drill: back to partition 0 and no debug env; only restarts Qdrant when something changed.
  if k get sts/qdrant -o json | jq -e '.spec.updateStrategy.rollingUpdate.partition != 0
      or ([.spec.template.spec.containers[0].env[]? | select(.name == "QDRANT__LOG_LEVEL")] | length > 0)' >/dev/null; then
    k patch sts/qdrant --type=merge -p '{"spec":{"updateStrategy":{"rollingUpdate":{"partition":0}}}}' >/dev/null
    k set env sts/qdrant QDRANT__LOG_LEVEL- >/dev/null
    k rollout status sts/qdrant --timeout=5m >/dev/null
  fi

  # Inference drills and make engine: known good is Ollama serving (release defaults) and llama-server
  # at 0 replicas with chart defaults. llama-server goes down first so both never hold memory at once.
  if [[ "$name" == infer-* || "$(k get deploy/llama-server -o jsonpath='{.spec.replicas}' 2>/dev/null)" != 0 ||
      "$(k get deploy/ollama -o jsonpath='{.spec.replicas}')" != 1 ]] ||
      k get deploy/ollama -o json | jq -e '[.spec.template.spec.containers[0].env[]? | select(.name | test("NUM_PARALLEL|CONTEXT_LENGTH"))] | length > 0' >/dev/null; then
    "$HELM" upgrade --install llama-server "$LAB/charts/llama-server" -n "$NS" --reset-values --force-conflicts --wait --timeout 5m >/dev/null
    "$HELM" upgrade ollama ollama --repo https://otwld.github.io/ollama-helm/ --version 1.96.0 -n "$NS" \
      -f "$LAB/apps/ollama.yaml" --reset-values --force-conflicts --wait --timeout 10m >/dev/null
  fi

  if kubectl get ns drills >/dev/null 2>&1; then
    local lease
    for lease in $(tf_lease); do kubectl -n drills delete "$lease" >/dev/null; done
    pkill -f "sleep 117" 2>/dev/null || true
    tf_ready
  fi

  # Forget what kubectl ever owned on the objects the drills touch, so the next plain
  # make hayhooks / make gateway / make qdrant (no --force-conflicts) applies cleanly.
  local obj
  for obj in deploy/hayhooks svc/hayhooks httproute/hayhooks cm/hayhooks-pipelines \
    certificate/lab-gateway-tls sts/qdrant deploy/llama-server deploy/ollama; do
    drop_kubectl_owners "$obj"
  done

  for _ in $(seq 1 30); do gateway_ok && break; sleep 2; done
  gateway_ok || die "gateway still not answering after restore; look with: make status"
  rm -f "$STATE"
  say "lab is known good."
}

# ---------- commands ----------

current() { [[ -f "$STATE" ]] || die "no drill running; start one with: make break"; cut -d' ' -f1 "$STATE"; }

case "${1:-}" in
  list) printf '%s\n' "${DRILLS[@]}" ;;
  break)
    [[ ! -f "$STATE" ]] || die "a drill is already running; finish it, or reset with: make fix"
    name="${2:-${DRILLS[RANDOM % ${#DRILLS[@]}]}}"
    [[ " ${DRILLS[*]} " == *" $name "* ]] || die "unknown drill '$name' (make drills lists them)"
    gateway_ok || die "the lab is not healthy before the drill; run make fix first"
    printf '%s %s\n' "$name" "$(date +%s)" >"$STATE"
    "break_$name"
    say "Drill started. Ticket:"
    say "  $(symptom "$name")"
    say "When you think it is fixed: make check. Stuck: make hint. Give up and reset: make fix."
    ;;
  hint) hint "$(current)" ;;
  check)
    name="$(current)"
    if "verify_$name"; then
      say "Fixed. The fault was: $name. Write one line: which step of the chain, which command found it."
      say "Then reset whatever you changed along the way: make fix"
    else
      say "Not fixed yet."
    fi
    ;;
  fix) restore ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
