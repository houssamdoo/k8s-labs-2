# shellcheck shell=bash
# Phase 06: join the other control-plane nodes
phase_register 06 join-masters "Join the other masters as control plane (one at a time)" "masters" core
PHASE_VARS["06"]="CP_ENDPOINT LOG_DIR"

p06_help() {
  cat <<'EOF'
What it does (from the first master, over SSH)
  6.1 Fresh join material on the first master:
        kubeadm token create --print-join-command --ttl 1h
        kubeadm init phase upload-certs --upload-certs   (certificate key, 2h)
  6.2 For each other master, ONE AT A TIME (each join adds an etcd member):
        kubeadm join ... --control-plane --certificate-key <key>
                         --apiserver-advertise-address <node IP>
                         --cri-socket <socket of the runtime found on the node>
      then copies admin.conf to ~/.kube/config on that master if it has none,
      and waits for the node to be Ready.
  6.3 Prints the etcd endpoint health of every master.

Safety
  A node that already has /etc/kubernetes/kubelet.conf is skipped.
  A node that has no kubelet.conf but still exists as a Node object (reset
  without "kubectl delete node") stops the phase: delete the Node object
  first, or pass --force to let the phase delete it.

Options
  --nodes LIST   only these masters
  --force        see Safety
  --check        read-only: Node objects, control-plane Pods, etcd health

Verify by hand
  kubectl get nodes -l node-role.kubernetes.io/control-plane
  sudo etcdctl --endpoints=https://10.10.10.11:2379 ... endpoint health --cluster
EOF
}

# Shared by phases 6 and 7: stop when a reset node still has its Node object
join_precheck() {   # join_precheck <name>
  local name=$1
  if kubectl get node "$name" >/dev/null 2>&1; then
    if [[ ${FORCE:-0} -eq 1 ]]; then
      warn "${name}: stale Node object deleted (--force)"
      kubectl delete node "$name" --wait=true >/dev/null
    else
      die "${name} is not joined but the Node object '${name}' still exists: kubectl delete node ${name} (or --force)"
    fi
  fi
}

etcd_health() {
  local fm masters eps n
  fm=$(node_field "$(first_master)" 1)
  mapfile -t masters < <(NODE_FILTER='' select_nodes master)
  eps=$(for n in "${masters[@]}"; do printf 'https://%s:2379,' "$(node_field "$n" 2)"; done)
  kubectl -n kube-system exec "etcd-${fm}" -- etcdctl \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/peer.crt \
    --key=/etc/kubernetes/pki/etcd/peer.key --endpoints="${eps%,}" endpoint health 2>&1
}

p06_run() {
  require_admin_node; require_sudo; require_cluster
  mapfile -t _nodes < <(select_nodes joining-masters)
  ((${#_nodes[@]} > 0)) || { info "no other master selected"; return 0; }
  step "6.1 Join material"
  local join key
  join=$(sudo -n kubeadm token create --print-join-command --ttl 1h)
  key=$(sudo -n kubeadm init phase upload-certs --upload-certs 2>/dev/null | tail -n 1)
  [[ $key =~ ^[0-9a-f]{64}$ ]] || die "could not get the certificate key (got: ${key})"
  ok "token (1h) and certificate key (2h) ready"
  step "6.2 Join, one master at a time"
  local n name ip _r sock log
  mkdir -p "$LOG_DIR"; chmod 700 "$LOG_DIR"
  for n in "${_nodes[@]}"; do
    read -r name ip _r <<<"$n"
    if run_cmd "$ip" "sudo -n test -f /etc/kubernetes/kubelet.conf"; then
      info "${name} already joined: skipped"
    else
      join_precheck "$name"
      sock=$(node_cri_socket "$ip") || die "${name}: no single active runtime (run phases 2 and 3 there)"
      log="${LOG_DIR}/06-join-${name}.log"
      info "${name} (${ip}): kubeadm join --control-plane (${sock}), log ${log}"
      (umask 077; run_cmd "$ip" "sudo -n ${join} --control-plane --certificate-key ${key} \
            --apiserver-advertise-address ${ip} --cri-socket ${sock}" >"$log" 2>&1) \
        || { tail -n 25 "$log" >&2; die "join failed on ${name}"; }
    fi
    run_cmd "$ip" 'test -s ~/.kube/config || { mkdir -p ~/.kube && sudo -n cat /etc/kubernetes/admin.conf > ~/.kube/config && chmod 600 ~/.kube/config; }'
    wait_nodes_ready 600 "$name"
    wait_cni_ready "$name"
    ok "${name} joined and Ready"
  done
  step "6.3 etcd"
  etcd_health | sed 's/^/    /' || warn "etcd health check failed"
}

p06_check() {
  require_cluster
  local n name ip _r st c
  mapfile -t _nodes < <(select_nodes master)
  for n in "${_nodes[@]}"; do
    read -r name ip _r <<<"$n"
    st=$(kubectl get node "$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    [[ $st == True ]] && chk_ok "${name} Ready" || chk_ko "${name}: ${st:-not a node}"
    for c in etcd kube-apiserver kube-controller-manager kube-scheduler; do
      st=$(kubectl -n kube-system get pod "${c}-${name}" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || true)
      [[ $st == true ]] || chk_ko "${c}-${name} not ready"
    done
  done
  local h; h=$(etcd_health 2>&1 || true)
  local healthy total
  healthy=$(grep -c 'is healthy' <<<"$h" || true)
  total=$(NODE_FILTER='' select_nodes master | grep -c .)
  [[ $healthy -eq $total ]] && chk_ok "etcd: ${healthy}/${total} members healthy" || chk_ko "etcd: ${healthy}/${total} healthy"
  chk_summary "phase 6"
}
