# shellcheck shell=bash
# Phase 05: Calico CNI
phase_register 05 cni "Calico CNI (pool = POD_CIDR, IPIP, autodetection pinned to NODE_SUBNET)" "cluster" core
PHASE_VARS["05"]="CALICO_VERSION POD_CIDR NODE_SUBNET CACHE_DIR"

p05_help() {
  cat <<'EOF'
What it does (kubectl, from the first master)
  5.1 Downloads manifests/calico.yaml of ${CALICO_VERSION} into the cache
      (~/cluster-setup-cache/calico-<version>.yaml, downloaded once).
  5.2 Writes a patched copy:
        CALICO_IPV4POOL_CIDR    = ${POD_CIDR}   (Calico's default is 192.168.0.0/16)
        IP_AUTODETECTION_METHOD = cidr=${NODE_SUBNET}
          (each node advertises its 10.10.10.x address, never another interface)
      IPIP Always / VXLAN Never are the manifest defaults and stay as they are.
  5.3 kubectl apply --server-side of the patched copy, then waits for the
      calico-node DaemonSet, calico-kube-controllers and the first master Ready.

Re-run
  Safe: the same patched file is applied again. On a cluster built by the old
  setup-v2.sh (IP_AUTODETECTION_METHOD set afterwards with "kubectl set env"),
  the first re-run may roll calico-node once.

Options
  --check   read-only: DaemonSet, IPPool CIDR / encapsulation, node addresses

Verify by hand
  kubectl -n kube-system get pods -l k8s-app=calico-node -o wide
  kubectl get ippools -o yaml | grep -E 'cidr|ipipMode|vxlanMode'
EOF
}

p05_manifest() {   # prints the path of the patched manifest
  local raw="${CACHE_DIR}/calico-${CALICO_VERSION}.yaml" out="${CACHE_DIR}/calico-${CALICO_VERSION}-patched.yaml"
  fetch "https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml" "$raw"
  sed -E \
    -e 's|^([[:space:]]*)#[[:space:]]*(- name: CALICO_IPV4POOL_CIDR)[[:space:]]*$|\1\2|' \
    -e "/^[[:space:]]*- name: CALICO_IPV4POOL_CIDR/{n;s|^([[:space:]]*)#[[:space:]]*value:.*|\1  value: \"${POD_CIDR}\"|}" \
    "$raw" | awk -v m="cidr=${NODE_SUBNET}" '
      { print }
      /^[[:space:]]*- name: IP$/ {
        ind = $0; sub(/-.*/, "", ind)
        if ((getline nxt) > 0) {
          print nxt
          if (nxt ~ /value: "autodetect"/) { print ind "- name: IP_AUTODETECTION_METHOD"; print ind "  value: \"" m "\"" }
        }
      }' >"$out"
  grep -A1 -E '^[[:space:]]*- name: CALICO_IPV4POOL_CIDR$' "$out" | grep -q "value: \"${POD_CIDR}\"" \
    || die "could not set CALICO_IPV4POOL_CIDR in ${out}"
  [[ $(grep -c 'name: IP_AUTODETECTION_METHOD' "$out") -eq 1 ]] \
    || die "could not add IP_AUTODETECTION_METHOD to ${out}"
  printf '%s' "$out"
}

p05_run() {
  require_admin_node; require_cluster
  local fm; fm=$(node_field "$(first_master)" 1)
  step "5.1-5.2 Manifest Calico ${CALICO_VERSION}"
  local f; f=$(p05_manifest)
  ok "patched manifest: ${f}"
  step "5.3 Apply and wait"
  kubectl apply --server-side --force-conflicts -f "$f" >/dev/null
  kubectl -n kube-system rollout status ds/calico-node --timeout=600s
  kubectl -n kube-system rollout status deploy/calico-kube-controllers --timeout=600s
  wait_nodes_ready 300 "$fm"
  ok "Calico ${CALICO_VERSION} running, ${fm} Ready"
}

p05_check() {
  require_cluster
  local d r img
  if ! kubectl -n kube-system get ds calico-node >/dev/null 2>&1; then chk_ko "calico-node DaemonSet missing"; chk_summary "phase 5"; return; fi
  d=$(kubectl -n kube-system get ds calico-node -o jsonpath='{.status.desiredNumberScheduled}')
  r=$(kubectl -n kube-system get ds calico-node -o jsonpath='{.status.numberReady}')
  img=$(kubectl -n kube-system get ds calico-node -o jsonpath='{.spec.template.spec.containers[0].image}')
  [[ $d -gt 0 && $d == "$r" ]] && chk_ok "calico-node ${r}/${d} Ready (${img##*/})" || chk_ko "calico-node ${r}/${d} Ready"
  [[ $img == *":${CALICO_VERSION}" ]] || chk_warn "calico-node image ${img}, cluster.env says ${CALICO_VERSION}"
  [[ $(kubectl -n kube-system get deploy calico-kube-controllers -o jsonpath='{.status.availableReplicas}' 2>/dev/null) -ge 1 ]] \
    && chk_ok "calico-kube-controllers available" || chk_ko "calico-kube-controllers not available"
  local pool
  pool=$(kubectl get ippools.crd.projectcalico.org -o jsonpath='{range .items[*]}{.spec.cidr} {.spec.ipipMode} {.spec.vxlanMode}{"\n"}{end}' 2>/dev/null)
  grep -q "^${POD_CIDR} " <<<"$pool" && chk_ok "IPPool ${pool//$'\n'/; }" || chk_ko "no IPPool with cidr ${POD_CIDR} (got: ${pool:-none})"
  local am
  am=$(kubectl -n kube-system get ds calico-node -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="IP_AUTODETECTION_METHOD")].value}')
  [[ $am == "cidr=${NODE_SUBNET}" ]] && chk_ok "IP_AUTODETECTION_METHOD ${am}" || chk_warn "IP_AUTODETECTION_METHOD is '${am:-unset}'"
  local bad
  bad=$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.annotations.projectcalico\.org/IPv4Address}{"\n"}{end}' \
        | awk -v net="${NODE_SUBNET%.*}." 'index($2, net) != 1 {print $1"="$2}')
  [[ -z $bad ]] && chk_ok "every node advertises an address in ${NODE_SUBNET}" || chk_ko "nodes outside ${NODE_SUBNET}: ${bad}"
  chk_summary "phase 5"
}
