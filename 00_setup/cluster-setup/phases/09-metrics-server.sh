# shellcheck shell=bash
# Phase 09: metrics-server
phase_register 09 metrics-server "metrics-server (kubectl top, HPA) with --kubelet-insecure-tls" "cluster" core
PHASE_VARS["09"]="METRICS_SERVER_VERSION"

p09_help() {
  cat <<'EOF'
What it does (kubectl, from the first master)
  9.1 Downloads components.yaml of metrics-server ${METRICS_SERVER_VERSION} (cached)
      and adds --kubelet-insecure-tls to the container args in the file.
  9.2 kubectl apply, waits for the Deployment, the APIService
      v1beta1.metrics.k8s.io (Available) and the first "kubectl top nodes".

Why --kubelet-insecure-tls
  kubeadm kubelets serve a self-signed certificate without IP SAN, and
  metrics-server reaches them by InternalIP: without the flag the Pod never
  gets Ready, "kubectl top" fails and namespace deletion hangs in Terminating
  (the metrics.k8s.io APIService is unavailable).
  Production: serverTLSBootstrap: true in the kubelet config, approve the
  kubelet-serving CSRs, drop the flag.

Re-run
  Safe: the flag is in the file, so a re-run applies the same Pod template
  and triggers no rollout.

Options
  --check   read-only: Deployment, APIService, kubectl top

Verify by hand
  kubectl top nodes; kubectl get apiservice v1beta1.metrics.k8s.io
EOF
}

p09_run() {
  require_admin_node; require_cluster
  step "9.1 Manifest metrics-server ${METRICS_SERVER_VERSION}"
  local raw="${CACHE_DIR}/metrics-server-${METRICS_SERVER_VERSION}.yaml" f="${CACHE_DIR}/metrics-server-${METRICS_SERVER_VERSION}-patched.yaml"
  fetch "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml" "$raw"
  sed -E 's|^([[:space:]]*)- --metric-resolution=.*$|&\n\1- --kubelet-insecure-tls|' "$raw" >"$f"
  [[ $(grep -cE '^[[:space:]]*- --kubelet-insecure-tls$' "$f") -eq 1 ]] || die "could not add --kubelet-insecure-tls to ${f}"
  step "9.2 Apply and wait"
  kubectl apply -f "$f" >/dev/null
  kubectl -n kube-system rollout status deploy/metrics-server --timeout=300s
  kubectl wait --for=condition=Available apiservice/v1beta1.metrics.k8s.io --timeout=300s >/dev/null \
    || die "APIService v1beta1.metrics.k8s.io not Available (kubectl -n kube-system logs deploy/metrics-server)"
  retry 24 5 kubectl top nodes >/dev/null 2>&1 || die "kubectl top nodes returns no metrics"
  kubectl top nodes
  ok "metrics-server ready"
}

p09_check() {
  require_cluster
  local a img av
  a=$(kubectl -n kube-system get deploy metrics-server -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)
  img=$(kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  [[ ${a:-0} -ge 1 ]] && chk_ok "metrics-server available (${img##*/})" || chk_ko "metrics-server not available"
  av=$(kubectl get apiservice v1beta1.metrics.k8s.io -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)
  [[ $av == True ]] && chk_ok "APIService v1beta1.metrics.k8s.io Available" \
    || chk_ko "APIService not Available: kubectl top fails, namespace deletion hangs"
  kubectl top nodes >/dev/null 2>&1 && chk_ok "kubectl top nodes" || chk_ko "kubectl top nodes fails"
  chk_summary "phase 9"
}
