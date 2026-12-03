# Frequently used commands. Keep long commands in one place instead of memorising them.
.PHONY: headlamp-token workers cloudflare-plan cloudflare cloudflare-tunnel-secret cloudflare-dns01-secret cilium-rehearsal github-ruleset network-check address-plan secrets db-password tailscale-secret ghcr-secret node-firewall grafana template platform up nodes help tools dev build lint cluster kubeconfig argocd lb-ip destroy rbac-test policy-test tenant-check netpol-check node-ssh proxmox capi-check

# Keep existing commands stable when a new project sorts before this one.
# Override explicitly for another project: PROJECT=<name> SVC=<service>.
PROJECT ?= example

help:
	@grep -E '^[a-z-]+:.*?##' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

tools:        ## Are the CLI tools this repo uses installed
	@missing=0; \
	check_tool() { \
	  if command -v $$1 >/dev/null 2>&1; then printf '  ✓ %-12s %s\n' "$$1" "$$3"; \
	  elif [ "$$4" = "optional" ]; then printf '  ○ %-12s %s  → %s\n' "$$1" "$$3" "$$2"; \
	  else printf '  ✗ %-12s %s  → %s\n' "$$1" "$$3" "$$2"; missing=1; fi; }; \
	echo "No cluster needed:"; \
	check_tool terraform  "brew install terraform"  "infrastructure"; \
	check_tool helm       "brew install helm"       "chart render"; \
	check_tool yamllint   "brew install yamllint"   "YAML lint"; \
	check_tool kubeconform "brew install kubeconform" "schema validation"; \
	check_tool kyverno    "brew install kyverno"    "policy tests"; \
	check_tool promtool   "brew install prometheus" "alert rules"; \
	echo "Live cluster:"; \
	check_tool kubectl    "brew install kubectl"    "cluster"; \
	check_tool k9s        "brew install k9s"        "cluster explorer" optional; \
	if [ $$missing -eq 0 ]; then echo "all required tools are installed (○ = optional)"; \
	else echo "a REQUIRED tool is missing — see the ✗ lines above"; fi

dev:            ## Run the example service locally on :8080 (restarts on change)
	cd app/example/hello && npm run dev

build:          ## Build every service image (<path>/Dockerfile from tenant.yaml)
	@for s in $$(.github/scripts/services.sh | jq -r '.[]'); do \
		docker build -f $$(.github/scripts/services.sh --dir $$s)/Dockerfile -t $$s:dev . || exit 1; done

test:           ## Application tests of every Node service
	@for s in $$(.github/scripts/services.sh package.json | jq -r '.[]'); do \
		echo "── $$s"; (cd $$(.github/scripts/services.sh --dir $$s) && npm test && npm run lint) || exit 1; done

lint:           ## Validate the chart, YAML and Terraform
	@for t in projects/*/tenant.yaml; do helm lint --quiet k8s/tenant -f $$t; \
		for f in $$(dirname $$t)/envs/*/*.yaml; do helm lint --quiet k8s/chart -f $$f; done; done
	@# The service and environment list is NOT hard-coded: it is read from projects/.
	@for t in projects/*/tenant.yaml; do p=$$(basename $$(dirname $$t)); \
		for d in projects/$$p/envs/*/; do s=$$(basename $$d); \
		for f in $$d*.yaml; do e=$$(basename $$f .yaml); \
		helm template $$s k8s/chart -f $$f -n $$p-$$e > /dev/null \
		&& echo "render $$p/$$s/$$e OK"; done; done; done
	yamllint -c .yamllint.yml .
	@for s in $$(.github/scripts/services.sh package.json | jq -r '.[]'); do \
		(cd $$(.github/scripts/services.sh --dir $$s) && npm run lint) || exit 1; done
	cd infra/proxmox && terraform fmt -check -recursive && { [ -d .terraform/providers ] || terraform init -backend=false -input=false >/dev/null; } && terraform validate
	cd infra/cloudflare && terraform fmt -check -recursive && { [ -d .terraform/providers ] || terraform init -backend=false -input=false >/dev/null; } && terraform validate
	@$(MAKE) --no-print-directory capi-check
	@python3 infra/check-network.py
	@./platform/ingress/check-traefik.sh
	@./platform/ingress/check-nonprod-private.sh
	@./platform/storage/check-storage.sh
	@command -v kubeconform >/dev/null && for t in projects/*/tenant.yaml; do p=$$(basename $$(dirname $$t)); \
		for d in projects/$$p/envs/*/; do s=$$(basename $$d); for f in $$d*.yaml; do e=$$(basename $$f .yaml); \
		helm template $$s k8s/chart -f $$f -n $$p-$$e \
		| kubeconform -strict -summary -schema-location default \
		  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
		| sed "s|^|  $$p/$$s/$$e: |"; done; done; done || echo "kubeconform not installed, schema validation skipped"

render:         ## Show output: make render SVC=hello ENV=dev [PROJECT=<name>]
	@# `@` is required: if the command itself were echoed, it would end up at the top of the
	@# manifest whenever the output is piped or redirected to a file.
	@helm template $(or $(SVC),hello) k8s/chart \
		-f projects/$(PROJECT)/envs/$(or $(SVC),hello)/$(or $(ENV),dev).yaml \
		-n $(PROJECT)-$(or $(ENV),dev)

proxmox:        ## Apply exactly the plan saved by `make plan` (network, firewall, CAPMOX + CSI identities)
	@. infra/proxmox/keychain-env.sh && cd infra/proxmox && terraform apply proxmox.tfplan

plan:           ## See what will change and save the plan (proxmox.tfplan, gitignored)
	@. infra/proxmox/keychain-env.sh && cd infra/proxmox && terraform plan -out=proxmox.tfplan

cloudflare-plan: ## Your domain on Cloudflare: see what will change and save the plan (infra/cloudflare, ADR-0028)
	@. infra/cloudflare/keychain-env.sh && cd infra/cloudflare && terraform init -input=false >/dev/null && terraform plan -out=cloudflare.tfplan

cloudflare:     ## Apply exactly the plan saved by `make cloudflare-plan` (prod tunnel, DNS, TLS settings, WAF)
	@. infra/cloudflare/keychain-env.sh && cd infra/cloudflare && terraform apply cloudflare.tfplan

cloudflare-tunnel-secret: ## Copy the tunnel tokens from Terraform into the cluster (public-tunnel/cloudflared-prod-token)
	@. infra/cloudflare/keychain-env.sh && ./infra/cloudflare/tunnel-secret.sh

cloudflare-dns01-secret: ## Put the narrow DNS-01 token for the VPN-only dev certificates into the cluster (cert-manager)
	./infra/cloudflare/dns01-secret.sh

template:       ## Build the k3s VM template (Ubuntu 24.04 + k3s air-gapped, ID 9001) on Proxmox — ~3 min
	./infra/capi/build-template.sh

cluster:        ## Create the cluster with Cluster API (make proxmox and make template first)
	./infra/capi/bootstrap.sh

workers:        ## Add the prod worker pool (infra/capi/workers.yaml, ADR-0029; asks first); CHECK=1 = server-side dry run only
	CHECK=$(CHECK) ./infra/capi/workers.sh

nodes:          ## Show the cluster's nodes
	@KUBECONFIG=$$HOME/.kube/proxmox-lab.yaml kubectl get nodes -o wide

platform:       ## Install ArgoCD + the platform layer + secrets: make platform GITHUB_APP_ID=.. GITHUB_APP_INSTALLATION_ID=.. GITHUB_APP_KEY=key.pem
	./infra/capi/platform.sh

secrets:        ## After ArgoCD has synced: the Secrets a person supplies (GHCR token, DB passwords); asks only for missing ones
	./infra/capi/platform.sh secrets

up:             ## After `make proxmox`: build the template, create the cluster and list its nodes
	@$(MAKE) --no-print-directory template cluster nodes

kubeconfig:     ## Download kubeconfig from the control plane (over the tailnet)
	@# 10.10.1.5 is kube-vip's fixed address: it stays the same even when the
	@# control plane VM is recreated and gets a new IP.
	@# The kubeconfig k3s writes points at 127.0.0.1; rewrite it to the VIP.
	@ssh root@10.10.1.5 cat /etc/rancher/k3s/k3s.yaml | sed 's|https://127.0.0.1:6443|https://10.10.1.5:6443|' > ~/.kube/proxmox-lab.yaml && \
		chmod 600 ~/.kube/proxmox-lab.yaml && \
		echo "✓ export KUBECONFIG=~/.kube/proxmox-lab.yaml"

tailscale-secret: ## Write the Tailscale operator OAuth secret from the Keychain into the cluster (never printed or committed)
	./infra/capi/tailscale-secret.sh

db-password:    ## Set an environment's database password YOURSELF into the vault: make db-password ENV=dev|prod [PROJECT=<name>] (hidden prompt)
	ENV=$(ENV) PROJECT=$(PROJECT) ./infra/capi/db-password.sh

node-firewall:  ## Turn on the Proxmox VM firewall on the cluster nodes (access test before/after, rolls back on failure); CHECK=1 only tests
	CHECK=$(CHECK) ./infra/capi/node-firewall.sh

ghcr-secret:    ## Write the GHCR token (read:packages) into the secret vault; ESO copies it to every environment (never printed or committed)
	./infra/capi/ghcr-secret.sh

monitoring:     ## Metrics/logs stack awake; STOP=1 puts it to sleep (data stays on its PVCs, ~1 GB freed)
	@export KUBECONFIG=$$HOME/.kube/proxmox-lab.yaml; \
	if [ "$(STOP)" = 1 ]; then \
	  kubectl -n monitoring scale deploy/monitoring-grafana deploy/monitoring-victoria-metrics-operator --replicas=0 && \
	  kubectl -n monitoring scale deploy/vmsingle-vm deploy/vmagent-vm deploy/vlsingle-vm deploy/vmalert-vm --replicas=0; exit 0; fi; \
	kubectl -n monitoring scale deploy/monitoring-victoria-metrics-operator --replicas=1 && \
	echo "operator is back; it starts vmsingle/vmagent/vlsingle/vmalert itself (~1 min). Grafana: make grafana"

headlamp-token: ## Print a login token for Headlamp (https://headlamp.<tailnet>.ts.net, read-only); valid 8 h
	@KUBECONFIG=$${KUBECONFIG:-$$HOME/.kube/proxmox-lab.yaml} kubectl -n headlamp create token headlamp --duration=8h

grafana:        ## Start Grafana (0 replicas when idle) on localhost:3000; STOP=1 scales it back to 0
	@export KUBECONFIG=$$HOME/.kube/proxmox-lab.yaml; \
	if [ "$(STOP)" = 1 ]; then kubectl -n monitoring scale deploy/monitoring-grafana --replicas=0; exit 0; fi; \
	kubectl -n monitoring scale deploy/monitoring-grafana --replicas=1 && \
	kubectl -n monitoring rollout status deploy/monitoring-grafana --timeout=120s && \
	echo "user: admin, password: kubectl -n monitoring get secret monitoring-grafana -o jsonpath='{.data.admin-password}' | base64 -d" && \
	echo "when done: make grafana STOP=1  (~150 MB while it runs)" && \
	kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80

node-ssh:       ## Connect to the control plane
	ssh root@10.10.1.5

cilium-rehearsal: ## Rehearse the Cilium migration on a throwaway kind cluster: make cilium-rehearsal MODE=kubeproxy|replace (needs Docker running)
	@MODE=$(or $(MODE),kubeproxy) KEEP=$(KEEP) ./infra/cilium-lab/rehearsal.sh

github-ruleset: ## Protect main with the ruleset in .github/rulesets/main.json (needs gh); CHECK=1 only shows it
	@CHECK=$(CHECK) ./infra/github-ruleset.sh

network-check:  ## Address plan: networks don't overlap, every file repeating an address matches (infra/check-network.py)
	@python3 infra/check-network.py

address-plan:   ## Print the address plan (VPC, VIPs, node pool, pod/service networks)
	@python3 infra/check-network.py --table

capi-check:     ## Validate the CAPI cluster definition against the schema (doesn't touch Proxmox)
	@command -v kubeconform >/dev/null || { echo "  capi: kubeconform not installed, skipped"; exit 0; }; \
	export K3S_VERSION=v1.35.9+k3s1 VM_SSH_KEYS="ssh-ed25519 AAAA example"; \
	( cat infra/capi/cluster.yaml; echo '---'; cat infra/capi/workers.yaml ) | envsubst '$${K3S_VERSION} $${VM_SSH_KEYS}' \
	  | kubeconform -strict -summary -schema-location default \
	    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
	    -schema-location 'infra/capi/schemas/{{ .ResourceKind }}_{{ .ResourceAPIVersion }}.json' - \
	  | sed 's|^|  capi: |'

argocd:         ## Install ArgoCD only (pinned + trimmed: platform/argocd/install) — `make platform` does this too
	kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
	kubectl kustomize platform/argocd/install | kubectl apply -n argocd --server-side --force-conflicts -f -
	kubectl -n argocd rollout status deploy/argocd-server --timeout=300s

lb-ip:          ## Ingress (Traefik) VIP kube-vip answers for — point the DNS A record here
	@kubectl -n kube-system get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' && echo
	@echo "if it is empty: kubectl -n kube-system describe svc traefik | tail -20; kubectl -n kube-system logs ds/kube-vip | tail"

init:           ## Make the repo yours: make init OWNER=<github user> [REPO=homelab-platform] [TAILNET=<tailnet>] [EMAIL=<you@...>] [DOMAIN=<domain>]
	@test -n "$(OWNER)" || (echo "Usage: make init OWNER=<github user> [REPO=...] [TAILNET=tail1234] [EMAIL=...] [DOMAIN=...]"; exit 1)
	@files=$$(grep -rlE 'your-github-user|homelab-platform|your-tailnet|you@example\.com|example\.com' \
		--exclude-dir=node_modules --exclude-dir=.terraform --exclude-dir=.git --exclude=Makefile .); \
	sed -i.bak \
		-e 's|your-github-user/homelab-platform|$(OWNER)/$(or $(REPO),homelab-platform)|g' \
		-e 's|your-github-user|$(OWNER)|g' \
		$(if $(TAILNET),-e 's|your-tailnet|$(TAILNET)|g') \
		$(if $(EMAIL),-e 's|you@example\.com|$(EMAIL)|g') \
		$(if $(DOMAIN),-e 's|example\.com|$(DOMAIN)|g') \
		$$files && find . -name '*.bak' -not -path './.git/*' -exec rm {} +
	@echo "✓ placeholders replaced. Still left:"
	@grep -rnE 'your-github-user|your-tailnet|you@example\.com' --exclude-dir=node_modules \
		--exclude-dir=.terraform --exclude-dir=.git --exclude=Makefile . || echo "  (none)"

rbac-test:      ## Are permissions restricted: make rbac-test [PROJECT=<name>]
	@fail=0; \
	check() { got=$$(kubectl auth can-i $$1 -n $$2 --as-group=$$3 --as=test 2>/dev/null); \
	  if [ "$$got" = "$$4" ]; then printf '  ✓ %-28s %-8s %-10s %s\n' "$$1" "$$2" "$$3" "$$got"; \
	  else printf '  ✗ %-28s %-8s %-10s expected=%s got=%s\n' "$$1" "$$2" "$$3" "$$4" "$$got"; fail=1; fi; }; \
	check "get secrets"        $(PROJECT)-dev  $(PROJECT)-developer no; \
	check "get secrets"        $(PROJECT)-prod $(PROJECT)-developer no; \
	check "update deployments" $(PROJECT)-prod $(PROJECT)-developer no; \
	check "update deployments" $(PROJECT)-dev  $(PROJECT)-developer yes; \
	check "update deployments" $(PROJECT)-dev  other-project-developer no; \
	check "create pods/exec"   $(PROJECT)-prod oncall yes; \
	exit $$fail

tenant-check:   ## Render all tenant charts + validate against the schema
	@for t in projects/*/tenant.yaml; do \
		p=$$(basename $$(dirname $$t)); \
		helm template $$p k8s/tenant -f $$t > /dev/null || { echo "  ✗ $$p render"; exit 1; }; \
		if command -v kubeconform >/dev/null; then \
		  helm template $$p k8s/tenant -f $$t | kubeconform -strict -summary \
		    -schema-location default \
		    -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
		  | sed "s|^|  $$p: |"; \
		else echo "  $$p: render OK (no kubeconform)"; fi; \
	done

policy-test:    ## Policies: does our own chart pass, is a broken workload caught
	@./platform/policy/check-policies.sh

netpol-check:   ## Which pods are covered by NO egress policy: make netpol-check [NS=<project>-<env>]
	@ns=$(or $(NS),$(PROJECT)-dev); \
	echo "namespace: $$ns"; \
	sel=$$(kubectl -n $$ns get networkpolicy -o json \
	  | jq -r '.items[] | select(.spec.policyTypes | index("Egress")) | .spec.podSelector.matchLabels // {} | to_entries | map("\(.key)=\(.value)") | join(",")' \
	  | grep -v '^$$' | sort -u); \
	if [ -z "$$sel" ]; then echo "  WARNING: no egress policy at all — every pod can reach anything"; fi; \
	covered=$$(for s in $$sel; do kubectl -n $$ns get pods -l "$$s" -o name 2>/dev/null; done | sort -u); \
	all_pods=$$(kubectl -n $$ns get pods -o name | sort -u); \
	uncovered=$$(comm -23 <(echo "$$all_pods") <(echo "$$covered")); \
	if [ -z "$$uncovered" ]; then echo "  ✓ every pod is covered by an egress policy"; \
	else echo "  Pods with NO egress restriction (unrestricted egress):"; echo "$$uncovered" | sed 's/^/    /'; fi
	@echo "  note: without a namespace-wide default-deny these pods can reach anything."

versions:       ## Which version runs in which service and environment
	@printf '%-10s %-9s %-9s %s\n' PROJECT SERVICE ENV VERSION
	@for t in projects/*/tenant.yaml; do p=$$(basename $$(dirname $$t)); \
		for d in projects/$$p/envs/*/; do s=$$(basename $$d); \
		for f in $$d*.yaml; do e=$$(basename $$f .yaml); \
		printf '%-10s %-9s %-9s %s\n' "$$p" "$$s" "$$e" \
		"$$(grep -m1 '^  tag:' $$f | tr -d ' \"' | cut -d: -f2)"; done; done; done

destroy:        ## Delete Proxmox resources (VMs first: infra/capi/README.md)
	@# The VMs belong to CAPI, not Terraform. Proxmox refuses to delete the `capi`
	@# pool while it still has VMs — the natural guard against forgetting them and
	@# leaving them orphaned.
	cd infra/proxmox && terraform destroy
