#!/bin/sh
set -euo pipefail

log() { printf '%s %s\n' "[$(date +'%H:%M:%S')]" "$*"; }

# ------ ENV ------
KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-lab-kind}"
KIND_NODE_IMAGE="${KIND_NODE_IMAGE:-kindest/node:v1.30.0}"
NODE_MEM_LIMIT="${NODE_MEM_LIMIT:-2g}"
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.30.4}"
KIND_VERSION="${KIND_VERSION:-v0.23.0}"

# ------ PKGS ------
install_pkgs() {
  if command -v apk >/dev/null 2>&1; then
    log "Instalando pacotes via apk..."
    apk add --no-cache curl bash ca-certificates jq docker-cli coreutils iputils
    update-ca-certificates || true
  else
    log "ERRO: imagem sem apk. Use alpine:3.20."
    exit 1
  fi
}

# ------ BINÁRIOS ------
install_kubectl() {
  if ! command -v kubectl >/dev/null 2>&1; then
    log "Baixando kubectl ${KUBECTL_VERSION}..."
    curl -fsSL -o /usr/local/bin/kubectl \
      "https://storage.googleapis.com/kubernetes-release/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl"
    chmod +x /usr/local/bin/kubectl
  fi
  kubectl version --client || true
}

install_kind() {
  if ! command -v kind >/dev/null 2>&1; then
    log "Baixando kind ${KIND_VERSION}..."
    curl -fsSL -o /usr/local/bin/kind \
      "https://github.com/kubernetes-sigs/kind/releases/download/${KIND_VERSION}/kind-linux-amd64"
    chmod +x /usr/local/bin/kind
  fi
  kind --version || true
}

# ------ CLUSTER ------
ensure_cluster() {
  if ! kind get clusters | grep -qx "${KIND_CLUSTER_NAME}"; then
    log "Criando cluster Kind '${KIND_CLUSTER_NAME}'..."
    kind create cluster \
      --name "${KIND_CLUSTER_NAME}" \
      --image "${KIND_NODE_IMAGE}" \
      --config /config/kind-cluster.yaml
  else
    log "Cluster '${KIND_CLUSTER_NAME}' já existe. Pulando criação."
  fi

  mkdir -p /root/.kube
  kind get kubeconfig --name "${KIND_CLUSTER_NAME}" > /root/.kube/config

  # Conecta este container na rede "kind" para resolver o DNS do control-plane
  docker network connect kind kindctl 2>/dev/null || true

  # Aponte o kubeconfig para o DNS do control-plane, que é acessível na rede 'kind'
  # Se você quer validar TLS estrito e removeu o --insecure, mantenha o SAN no YAML.
  kubectl config set-cluster "kind-${KIND_CLUSTER_NAME}" \
    --server="https://${KIND_CLUSTER_NAME}-control-plane:6443" \
    --insecure-skip-tls-verify=true \
    --kubeconfig /root/.kube/config

  # Aguarda nós ficarem Ready (até ~5min)
  log "Aguardando nós ficarem Ready..."
  i=0; until kubectl get nodes >/dev/null 2>&1; do
    i=$((i+1)); [ $i -gt 60 ] && break; sleep 5
  done
  kubectl wait node --all --for=condition=Ready --timeout=300s || true
  kubectl get nodes -o wide || true
}

# ------ LIMITES ------
limit_node_memory() {
  log "Aplicando limite de memória (${NODE_MEM_LIMIT}) aos nós..."
  for n in "${KIND_CLUSTER_NAME}-control-plane" \
           "${KIND_CLUSTER_NAME}-worker" \
           "${KIND_CLUSTER_NAME}-worker2"; do
    if docker ps --format '{{.Names}}' | grep -qx "$n"; then
      docker update --memory "${NODE_MEM_LIMIT}" --memory-swap "${NODE_MEM_LIMIT}" "$n" || true
    fi
  done
}

# ------ METRICS-SERVER ------
install_metrics_server() {
  if ! kubectl -n kube-system get deploy metrics-server >/dev/null 2>&1; then
    log "Instalando metrics-server..."
    kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
    # Patch necessário para Kind
    kubectl -n kube-system patch deployment metrics-server \
      -p '{"spec":{"template":{"spec":{"containers":[{"name":"metrics-server","args":["--cert-dir=/tmp","--secure-port=4443","--kubelet-insecure-tls","--kubelet-preferred-address-types=InternalIP,ExternalIP,Hostname"]}]}}}}' \
      --type merge || true
  fi
}

main() {
  install_pkgs
  install_kubectl
  install_kind
  ensure_cluster
  limit_node_memory
  install_metrics_server
  log "Bootstrap concluído. Mantendo o container ativo."
  tail -f /dev/null
}

main "$@"
