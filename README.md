# kubernetes-lab

Local Kubernetes lab: a question goes to Hayhooks (Haystack pipeline server), which finds matching
documents in Qdrant and has a small Ollama model answer. Prometheus and Grafana watch it.

Needs: colima (4 CPU, 8 GB), docker, kind, kubectl, tofu, jq, and the Helm 4 CLI in `bin/helm`
(ignored by git).

## Three layers

| Layer | Tool | What | Changes |
|-------|------|------|---------|
| infra | OpenTofu (`infra/`) | kind cluster | rarely |
| platform | Helm (`platform/`, `charts/lab-gateway/`) | monitoring, cert-manager, Envoy Gateway, shared Gateway with TLS | occasionally |
| apps | Helm (`apps/`, `charts/hayhooks/`, `charts/llama-server/`) | qdrant, ollama, hayhooks, llama-server, one release each | often |

Why split: apps change daily and roll back with `helm rollback`; infrastructure changes rarely and
only rolls forward. A failing app upgrade rolls itself back (`--rollback-on-failure`) and touches
nothing else. The Hayhooks chart assumes nothing about who built the cluster: it requires
Kubernetes >= 1.30 and only creates its alert rule if the Prometheus operator API exists.

```sh
make up          # infra, then platform, then apps (first run downloads several GB)
make hayhooks    # redeploy one app
make models      # pull the Ollama models (idempotent; part of make apps)
make history     # revisions per release
make seed        # store seed.json in Qdrant
make ask Q="What starts and removes the whole lab?"
make urls        # https://hayhooks.lab.localhost:8443/docs, https://grafana.lab.localhost:8443 (admin / lab)
make down        # delete the cluster and everything in it
```

## Inference engines and load test

llama.cpp's `llama-server` runs next to Ollama for engine comparisons (`charts/llama-server/`, metrics
scraped by Prometheus, Grafana dashboard "llama-server"). Memory fits one engine at a time, so
switching scales the other to 0. Hayhooks always uses Ollama: in llama mode `make ask` fails.
Both engines serve the same GGUF file of `BENCH_MODEL` (qwen3:0.6b); the 1.7b does not fit next to
the rest of the node under load.

```sh
make engine E=llama NP=4 CTX=4096     # llama-server: 4 slots (-np) sharing a 4096-token context (-c)
make engine E=ollama NP=4 CTX=1024    # Ollama: OLLAMA_NUM_PARALLEL=4, each slot 1024 tokens
make engine E=ollama                  # back to Ollama's release defaults (also: make fix)
make loadtest E=llama C="1 4 16"      # streaming load test; appends to loadtest/results.txt
```

The load test sends a fixed prompt with a fixed `max_tokens` (128) at each concurrency level and
reports time to first token, tokens/s per request and in total, end-to-end latency and errors.

Ingress: Gateway API with Envoy Gateway. `*.lab.localhost` resolves to 127.0.0.1; kind maps Mac 8443
(HTTPS) and 8088 (HTTP, redirects) to the node. TLS from cert-manager with a lab CA, exported to
`lab-ca.crt` (curl uses it; trust it in the keychain for browsers). The Hayhooks chart only creates
its HTTPRoute where the Gateway API exists.

## Fault drills

`drills/drill.sh` injects one fault at a time and prints only the symptom, like a ticket. Find the
cause with kubectl, helm and tofu, fix it, then ask whether it is gone.

```sh
make break             # random fault; or make break D=selector
make hint              # which topic of the explanation page it belongs to
make check             # fixed yet?
make fix               # reset everything to known good (also ends a drill)
make drills            # list: image crash pending oom ready selector route model config pvc cert
                       #       helm-stuck node tf-drift tf-lock nodesel spread pdb partition
                       #       infer-oom infer-cold infer-overload
```

Some drills switch Hayhooks to the Recreate strategy so a bad rollout becomes a real outage
instead of a stuck rollout; `make fix` puts RollingUpdate back. The pvc drill loses the stored
documents; `make fix` re-seeds them. The infer-* drills switch to the llama-server engine
(so `make ask` fails meanwhile); `make fix` switches back to Ollama. `drills/tf` is a small OpenTofu workspace whose state and
lock live in the cluster (namespace `drills`), used by the drift and lock drills.

kubectl and helm use `./kubeconfig`, never `~/.kube/config`: `export KUBECONFIG=$PWD/kubeconfig`.
Model names live once in the `Makefile` (`EMBED_MODEL`, `CHAT_MODEL`).
