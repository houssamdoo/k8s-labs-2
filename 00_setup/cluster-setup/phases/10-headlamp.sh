# shellcheck shell=bash
# Phase 10: Helm + Headlamp
phase_register 10 headlamp "Helm + Headlamp dashboard (NodePort) + admin ServiceAccount and token" "cluster" optional ENABLE_HEADLAMP
PHASE_VARS["10"]="HELM_VERSION HEADLAMP_CHART_VERSION HEADLAMP_NODEPORT ENABLE_HEADLAMP"

p10_help() {
  cat <<'EOF'
What it does (from the first master)
  10.1 Installs helm ${HELM_VERSION} into /usr/local/bin if helm is missing
       (tarball from get.helm.sh, SHA-256 checked).
  10.2 helm upgrade --install headlamp headlamp/headlamp
         --version ${HEADLAMP_CHART_VERSION}, namespace headlamp,
         service.type=NodePort, service.nodePort=${HEADLAMP_NODEPORT} (empty = random)
       Skipped when that chart version is already the deployed revision.
  10.3 ServiceAccount headlamp/headlamp-admin bound to cluster-admin
       (ClusterRoleBinding headlamp-admin-user: the chart already uses the
       name "headlamp-admin").
  10.4 Login token (1 year) in ~/headlamp-admin-token.txt (mode 600), created
       only if the file does not exist.

  Browse http://<any node IP>:<nodePort> and paste the token.
  The token gives cluster-admin: keep the file private.

Options
  --force          helm upgrade even if the chart version is already deployed
  --rotate-token   write a new token into ~/headlamp-admin-token.txt
  --check          read-only: release, Pod, NodePort answers, token file

Verify by hand
  kubectl -n headlamp get pods,svc; helm -n headlamp list
EOF
}

p10_run() {
  require_admin_node; require_sudo; require_cluster
  step "10.1 Helm"
  ensure_helm
  step "10.2 Headlamp chart ${HEADLAMP_CHART_VERSION}"
  if helm_release_is headlamp headlamp "headlamp-${HEADLAMP_CHART_VERSION}" && [[ ${FORCE:-0} -ne 1 ]]; then
    ok "release headlamp already at chart ${HEADLAMP_CHART_VERSION}: not upgraded (--force to redo)"
  else
    helm repo add headlamp https://kubernetes-sigs.github.io/headlamp/ --force-update >/dev/null
    helm repo update headlamp >/dev/null
    local args=(--set service.type=NodePort)
    [[ -n $HEADLAMP_NODEPORT ]] && args+=(--set "service.nodePort=${HEADLAMP_NODEPORT}")
    helm upgrade --install headlamp headlamp/headlamp --version "$HEADLAMP_CHART_VERSION" \
      -n headlamp --create-namespace "${args[@]}" --wait --timeout 10m >/dev/null
    ok "headlamp ${HEADLAMP_CHART_VERSION} deployed"
  fi
  step "10.3 Admin ServiceAccount"
  kubectl apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: headlamp-admin
  namespace: headlamp
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: headlamp-admin-user
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: ClusterRole
  name: cluster-admin
subjects:
- kind: ServiceAccount
  name: headlamp-admin
  namespace: headlamp
EOF
  step "10.4 Token"
  local tf="$HOME/headlamp-admin-token.txt"
  if [[ -s $tf && ${ROTATE_TOKEN:-0} -ne 1 ]]; then
    info "token file ${tf} kept (--rotate-token for a new one)"
  else
    (umask 077; kubectl create token headlamp-admin -n headlamp --duration=8760h >"$tf")
    ok "new token in ${tf}"
  fi
  local port; port=$(kubectl -n headlamp get svc headlamp -o jsonpath='{.spec.ports[0].nodePort}')
  ok "Headlamp: http://$(node_field "$(first_master)" 2):${port}   token: cat ${tf}"
}

p10_check() {
  require_cluster
  local chart a port tf="$HOME/headlamp-admin-token.txt"
  chart=$(helm list -n headlamp --filter '^headlamp$' -o json 2>/dev/null | grep -o '"chart":"[^"]*"' | cut -d'"' -f4 || true)
  [[ -n $chart ]] && chk_ok "helm release headlamp (${chart})" || { chk_ko "helm release headlamp missing"; chk_summary "phase 10"; return; }
  [[ $chart == "headlamp-${HEADLAMP_CHART_VERSION}" ]] || chk_warn "chart ${chart}, cluster.env says ${HEADLAMP_CHART_VERSION}"
  a=$(kubectl -n headlamp get deploy headlamp -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)
  [[ ${a:-0} -ge 1 ]] && chk_ok "headlamp Pod available" || chk_ko "headlamp Pod not available"
  port=$(kubectl -n headlamp get svc headlamp -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null || true)
  if [[ -n $port ]] && curl -s -o /dev/null --max-time 5 "http://$(node_field "$(first_master)" 2):${port}/"; then
    chk_ok "NodePort ${port} answers"
  else chk_ko "NodePort ${port:-none} does not answer"; fi
  [[ -z $HEADLAMP_NODEPORT || $port == "$HEADLAMP_NODEPORT" ]] || chk_warn "NodePort ${port}, cluster.env says ${HEADLAMP_NODEPORT}"
  kubectl get clusterrolebinding headlamp-admin-user >/dev/null 2>&1 && chk_ok "ClusterRoleBinding headlamp-admin-user" \
    || chk_ko "ClusterRoleBinding headlamp-admin-user missing"
  if [[ -s $tf ]]; then
    # TokenReview: asks the API server whether the token still authenticates
    local auth
    auth=$(printf '{"apiVersion":"authentication.k8s.io/v1","kind":"TokenReview","spec":{"token":"%s"}}' "$(cat "$tf")" \
           | kubectl create -f - -o jsonpath='{.status.authenticated}' 2>/dev/null || true)
    [[ $auth == true ]] && chk_ok "token file ${tf} valid" || chk_warn "token in ${tf} rejected (--rotate-token)"
  else chk_warn "no token file ${tf}"; fi
  chk_summary "phase 10"
}
