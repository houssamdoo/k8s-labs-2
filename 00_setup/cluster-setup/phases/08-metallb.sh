# shellcheck shell=bash
# Phase 08: MetalLB
phase_register 08 metallb "MetalLB L2 + IPAddressPool lab-pool + L2Advertisement lab-l2" "cluster" core
PHASE_VARS["08"]="METALLB_VERSION METALLB_POOL"

p08_help() {
  cat <<'EOF'
What it does (kubectl, from the first master)
  8.1 kube-proxy strictARP: true (patched and kube-proxy restarted only if it
      is still false). MetalLB requires it with kube-proxy in IPVS mode; this
      cluster runs iptables mode, it is set so that a switch to IPVS keeps working.
  8.2 kubectl apply metallb-native.yaml ${METALLB_VERSION} (cached), namespace
      metallb-system labelled pod-security enforce/audit/warn=privileged
      (the speaker needs hostNetwork and NET_RAW), waits for controller + speaker.
  8.3 IPAddressPool lab-pool (${METALLB_POOL}) and L2Advertisement lab-l2,
      retried while the MetalLB webhook starts.

Re-run
  Safe: same manifests applied again, kube-proxy is not restarted when
  strictARP is already true.

Options
  --check   read-only: controller, speakers, pool, L2Advertisement, strictARP

Verify by hand
  kubectl -n metallb-system get pods -o wide
  kubectl -n metallb-system get ipaddresspool,l2advertisement
EOF
}

p08_run() {
  require_admin_node; require_cluster
  step "8.1 kube-proxy strictARP"
  local cfg; cfg=$(kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}')
  if grep -q 'strictARP: true' <<<"$cfg"; then
    ok "strictARP already true"
  else
    kubectl -n kube-system get cm kube-proxy -o yaml | sed 's/strictARP: false/strictARP: true/' \
      | kubectl apply -f - >/dev/null 2>&1
    kubectl -n kube-system rollout restart ds/kube-proxy >/dev/null
    kubectl -n kube-system rollout status ds/kube-proxy --timeout=300s
    ok "strictARP set to true, kube-proxy restarted"
  fi
  step "8.2 MetalLB ${METALLB_VERSION}"
  local f="${CACHE_DIR}/metallb-native-${METALLB_VERSION}.yaml"
  fetch "https://raw.githubusercontent.com/metallb/metallb/${METALLB_VERSION}/config/manifests/metallb-native.yaml" "$f"
  kubectl apply -f "$f" >/dev/null
  kubectl label namespace metallb-system pod-security.kubernetes.io/enforce=privileged \
    pod-security.kubernetes.io/audit=privileged pod-security.kubernetes.io/warn=privileged --overwrite >/dev/null
  kubectl -n metallb-system rollout status deploy/controller --timeout=300s
  kubectl -n metallb-system rollout status ds/speaker --timeout=300s
  step "8.3 Address pool ${METALLB_POOL}"
  # a file, not a heredoc: retry must feed the same manifest to every attempt
  local pool="${CACHE_DIR}/metallb-pool.yaml"
  cat >"$pool" <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata:
  name: lab-pool
  namespace: metallb-system
spec:
  addresses:
  - ${METALLB_POOL}
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata:
  name: lab-l2
  namespace: metallb-system
spec:
  ipAddressPools:
  - lab-pool
EOF
  retry 30 5 kubectl apply -f "$pool" >/dev/null 2>&1 || die "could not create the MetalLB pool (webhook not ready?)"
  kubectl -n metallb-system get ipaddresspool,l2advertisement
  ok "MetalLB ready"
}

p08_check() {
  require_cluster
  if ! kubectl get ns metallb-system >/dev/null 2>&1; then chk_ko "namespace metallb-system missing"; chk_summary "phase 8"; return; fi
  local a d r img pool
  a=$(kubectl -n metallb-system get deploy controller -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)
  img=$(kubectl -n metallb-system get deploy controller -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  [[ ${a:-0} -ge 1 ]] && chk_ok "controller available (${img##*/})" || chk_ko "controller not available"
  d=$(kubectl -n metallb-system get ds speaker -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null || echo 0)
  r=$(kubectl -n metallb-system get ds speaker -o jsonpath='{.status.numberReady}' 2>/dev/null || echo 0)
  [[ $d -gt 0 && $d == "$r" ]] && chk_ok "speaker ${r}/${d} Ready" || chk_ko "speaker ${r}/${d} Ready"
  pool=$(kubectl -n metallb-system get ipaddresspool lab-pool -o jsonpath='{.spec.addresses[*]}' 2>/dev/null || true)
  [[ $pool == "$METALLB_POOL" ]] && chk_ok "IPAddressPool lab-pool ${pool}" || chk_ko "IPAddressPool lab-pool: '${pool:-missing}'"
  kubectl -n metallb-system get l2advertisement lab-l2 >/dev/null 2>&1 && chk_ok "L2Advertisement lab-l2" || chk_ko "L2Advertisement lab-l2 missing"
  kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep -q 'strictARP: true' \
    && chk_ok "kube-proxy strictARP true" || chk_warn "kube-proxy strictARP false"
  chk_summary "phase 8"
}
