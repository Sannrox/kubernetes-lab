# Three layers, each with its own command and its own failure domain:
#   infra     OpenTofu, the kind cluster. Changes rarely.
#   platform  Helm: monitoring, cert-manager, Envoy Gateway, and the shared Gateway (lab-gateway).
#   apps      Helm, one release each: qdrant, ollama, hayhooks, llama-server. Deploy and roll back on their own.
# All kubectl and helm calls use the lab's own kubeconfig, never ~/.kube/config.
export KUBECONFIG := $(CURDIR)/kubeconfig
NS := lab
K := kubectl -n $(NS)
HELM := $(CURDIR)/bin/helm
PLATFORM := $(HELM) upgrade --install --wait --timeout 15m
# Apps that fail to become ready roll back to their last good revision (first install: removed).
APP := $(HELM) upgrade --install -n $(NS) --rollback-on-failure --timeout 20m

# One place for the model names: Ollama pulls them, Hayhooks calls them.
EMBED_MODEL := nomic-embed-text
CHAT_MODEL := qwen3:1.7b
# Load tests and inference drills use a smaller model of the same family: under load the 1.7b needs
# ~2 GB per engine, more than the node has free next to everything else. charts/llama-server serves the same file.
BENCH_MODEL := qwen3:0.6b
IMAGE := lab/hayhooks:0.1

# Through the gateway: *.lab.localhost resolves to 127.0.0.1, port 8443 is mapped into kind.
HAYHOOKS := https://hayhooks.lab.localhost:8443
CURL := curl -sf --cacert $(CURDIR)/lab-ca.crt -H 'content-type: application/json'

Q ?= What does Hayhooks do in this lab?

.PHONY: up down infra platform monitoring cert-manager envoy-gateway gateway apps image qdrant ollama models hayhooks \
	llama-server engine loadtest status history seed ask urls prometheus qdrant-ui drills break hint check fix

up: infra platform apps ## Build everything from nothing

down: ## Remove everything: deleting the cluster removes every release in it
	cd infra && tofu destroy -auto-approve

infra:
	cd infra && tofu init -upgrade && tofu apply -auto-approve

platform: monitoring cert-manager envoy-gateway gateway

monitoring:
	$(PLATFORM) monitoring kube-prometheus-stack -n $(NS) --create-namespace \
	  --repo https://prometheus-community.github.io/helm-charts --version 94.2.0 -f platform/monitoring.yaml

cert-manager:
	$(PLATFORM) cert-manager oci://quay.io/jetstack/charts/cert-manager --version v1.21.3 \
	  -n cert-manager --create-namespace --set crds.enabled=true

# Brings the Gateway API CRDs plus the controller that turns Gateways into Envoy proxy pods.
envoy-gateway:
	$(PLATFORM) envoy-gateway oci://docker.io/envoyproxy/gateway-helm --version 1.10.0 \
	  -n envoy-gateway-system --create-namespace

# The shared Gateway and its TLS. Also exports the lab CA so curl (or the Mac keychain) can trust it.
gateway:
	$(PLATFORM) lab-gateway charts/lab-gateway -n $(NS)
	$(K) wait --for=condition=Programmed gateway/lab-gateway --timeout=5m
	kubectl -n cert-manager get secret lab-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > lab-ca.crt

apps: qdrant ollama models llama-server hayhooks

qdrant:
	$(APP) qdrant qdrant --repo https://qdrant.github.io/qdrant-helm --version 1.20.2 -f apps/qdrant.yaml

OLLAMA := $(APP) ollama ollama --repo https://otwld.github.io/ollama-helm/ --version 1.96.0 -f apps/ollama.yaml
ollama:
	$(OLLAMA)

# Models are data, not deployment: pulled after Ollama is up, onto its persistent volume.
# The chart's own option pulls them in a postStart hook, which blocks pod start; a slow download
# then exceeds the Deployment's 10-minute progress deadline and the release gets rolled back.
# Idempotent: a model already on disk is only checked, not downloaded again.
models:
	$(K) rollout status deploy/ollama --timeout=5m
	$(K) exec deploy/ollama -- ollama pull $(EMBED_MODEL)
	$(K) exec deploy/ollama -- ollama pull $(CHAT_MODEL)
	$(K) exec deploy/ollama -- ollama pull $(BENCH_MODEL)

# kind nodes cannot see the Mac's Docker images, so the image is copied into the node.
image:
	docker build -t $(IMAGE) image && kind load docker-image $(IMAGE) --name lab

hayhooks: image
	$(APP) hayhooks charts/hayhooks \
	  --set backends.embedModel=$(EMBED_MODEL) --set backends.chatModel=$(CHAT_MODEL)

# Second inference engine for comparisons: llama.cpp's llama-server. Installed at 0 replicas; memory fits
# one engine at a time, so make engine scales the other one to 0. Hayhooks always uses Ollama: in
# llama mode make ask fails until make engine E=ollama (or make fix).
LLAMA := $(APP) llama-server charts/llama-server
llama-server:
	$(LLAMA)

# make engine E=llama|ollama [NP=parallel slots] [CTX=context]. Without NP/CTX each engine gets its
# release defaults (llama: 4 slots sharing 4096 tokens; ollama: 1 slot of 4096 tokens).
# CTX differs per engine: llama-server splits CTX across its slots, Ollama gives every slot CTX.
E ?= ollama
NP ?=
CTX ?=
OLLAMA_ENV = [{"name":"OLLAMA_NUM_PARALLEL","value":"$(or $(NP),1)"},{"name":"OLLAMA_CONTEXT_LENGTH","value":"$(or $(CTX),4096)"}]
engine: ## Switch the inference engine: make engine E=llama|ollama [NP=slots] [CTX=tokens]
ifeq ($(E),llama)
	$(OLLAMA) --set replicaCount=0
	$(LLAMA) --set replicaCount=1 $(if $(NP),--set parallel=$(NP)) $(if $(CTX),--set contextSize=$(CTX))
else ifeq ($(E),ollama)
	$(LLAMA) --set replicaCount=0
	$(OLLAMA) $(if $(NP)$(CTX),--set-json 'extraEnv=$(OLLAMA_ENV)')
else
	@echo "E must be llama or ollama"; exit 1
endif

# Streaming load test against one engine's OpenAI-compatible endpoint (port-forward, free local port).
# Prints a table and appends it to loadtest/results.txt with the engine's current slot and context settings.
C ?= 1 4 16
LOADTEST_llama := --target svc/llama-server:8080 --label "engine=llama $$($(K) get deploy/llama-server -o json | \
	jq -r '.spec.template.spec.containers[0].args | "np=\(.[index("--parallel")+1]) ctx=\(.[index("--ctx-size")+1])"')"
LOADTEST_ollama := --target svc/ollama:11434 --label "engine=ollama $$($(K) get deploy/ollama -o json | \
	jq -r '[.spec.template.spec.containers[0].env[]? | {(.name): .value}] | add // {} | \
	"np=\(.OLLAMA_NUM_PARALLEL // "default") ctx=\(.OLLAMA_CONTEXT_LENGTH // "default")"')"
loadtest: ## make loadtest E=llama|ollama C="1 4 16"
	python3 loadtest/loadtest.py $(LOADTEST_$(E)) --model $(BENCH_MODEL) -c $(C)

status:
	$(K) get pods,svc,pvc,gateway,httproute

history: ## Revisions per release; roll back with: bin/helm rollback <release> <revision> -n lab
	@for r in monitoring qdrant ollama hayhooks llama-server lab-gateway; do $(HELM) history $$r -n $(NS) --max 3; done

seed: ## Store the documents from seed.json in Qdrant
	$(CURL) -X POST $(HAYHOOKS)/index/run -d @seed.json; echo

ask: ## make ask Q="your question"
	jq -n --arg q "$(Q)" '{question: $$q}' | $(CURL) -X POST $(HAYHOOKS)/ask/run -d @- | jq .

urls: ## What is reachable through the gateway
	@echo "$(HAYHOOKS)/docs                      Hayhooks API"
	@echo "https://grafana.lab.localhost:8443   Grafana, admin / lab"
	@echo "Browsers: trust lab-ca.crt first, or accept the warning."

prometheus: ## http://localhost:9090 (port-forward, not routed)
	$(K) port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090

qdrant-ui: ## http://localhost:6333/dashboard (port-forward, not routed)
	$(K) port-forward svc/qdrant 6333:6333

# Fault drills (drills/drill.sh): one fault at a time, only the symptom is shown.
D ?=
drills: ## List the drills
	@drills/drill.sh list
break: ## Start a drill: random, or make break D=selector
	@drills/drill.sh break $(D)
hint: ## Which topic of the explanation page the running fault belongs to
	@drills/drill.sh hint
check: ## Is the running fault fixed?
	@drills/drill.sh check
fix: ## Reset the whole lab to known good (also ends a drill)
	@drills/drill.sh fix
