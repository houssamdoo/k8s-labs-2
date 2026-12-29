# shellcheck shell=bash
# Phase 07: join the workers
phase_register 07 join-workers "Join the workers + label node-role.kubernetes.io/worker" "workers" core
PHASE_VARS["07"]="CP_ENDPOINT LOG_DIR"

p07_help() {
  cat <<'EOF'
What it does (from the first master, over SSH)
  7.1 kubeadm token create --print-join-command --ttl 1h
  7.2 kubeadm join ... --cri-socket <socket of the runtime found on each worker>,
      all selected workers in parallel
  7.3 kubectl label node <worker> node-role.kubernetes.io/worker=
      and waits for each worker to be Ready.

  Workers may run another runtime than the masters (mixed cluster): the
  socket is detected on each node.

Safety
  A worker that already has /etc/kubernetes/kubelet.conf is skipped (it is
  still labelled). A worker that was reset but still exists as a Node object
  stops the phase: kubectl delete node <name>, or --force.

Options
  --nodes LIST   only these workers (e.g. --nodes k8s-worker-02)
  --force        see Safety
  --check        read-only: Ready, role label, runtime, kubelet version

Verify by hand
  kubectl get nodes -o wide
EOF
}

p07_run() {
  require_admin_node; require_sudo; require_cluster
  mapfile -t _nodes < <(select_nodes worker)
  ((${#_nodes[@]} > 0)) || { info "no worker selected"; return 0; }
  step "7.1 Join command"
  local join; join=$(sudo -n kubeadm token create --print-join-command --ttl 1h)
  ok "token valid 1h"
  step "7.2 Join"
  local n name ip _r sock log failed=0
  local -A pids=()
  mkdir -p "$LOG_DIR"; chmod 700 "$LOG_DIR"
  for n in "${_nodes[@]}"; do
    read -r name ip _r <<<"$n"
    if run_cmd "$ip" "sudo -n test -f /etc/kubernetes/kubelet.conf"; then
      info "${name} already joined: skipped"; continue
    fi
    join_precheck "$name"
    sock=$(node_cri_socket "$ip") || die "${name}: no single active runtime (run phases 2 and 3 there)"
    log="${LOG_DIR}/07-join-${name}.log"
    info "${name} (${ip}): kubeadm join (${sock}), log ${log}"
    (umask 077; run_cmd "$ip" "sudo -n ${join} --cri-socket ${sock}" >"$log" 2>&1) &
    pids[$name]=$!
  done
  for name in "${!pids[@]}"; do
    if ! wait "${pids[$name]}"; then
      fail "join failed on ${name}:"; tail -n 25 "${LOG_DIR}/07-join-${name}.log" >&2; failed=1
    fi
  done
  ((failed == 0)) || die "phase 7 failed"
  step "7.3 Label and wait"
  for n in "${_nodes[@]}"; do
    read -r name ip _r <<<"$n"
    retry 30 2 kubectl get node "$name" >/dev/null 2>&1 || die "node ${name} did not register"
    kubectl label node "$name" node-role.kubernetes.io/worker= --overwrite >/dev/null
    wait_nodes_ready 600 "$name"
    wait_cni_ready "$name"
    ok "${name} joined, labelled worker, Ready"
  done
  kubectl get nodes -o wide
}

p07_check() {
  require_cluster
  local n name ip _r st lbl rt
  mapfile -t _nodes < <(select_nodes worker)
  for n in "${_nodes[@]}"; do
    read -r name ip _r <<<"$n"
    st=$(kubectl get node "$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    if [[ -z $st ]]; then chk_ko "${name}: not a node of the cluster"; continue; fi
    rt=$(kubectl get node "$name" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion} {.status.nodeInfo.kubeletVersion}')
    [[ $st == True ]] && chk_ok "${name} Ready (${rt})" || chk_ko "${name} Ready=${st}"
    lbl=$(kubectl get nodes -l node-role.kubernetes.io/worker -o name 2>/dev/null)
    grep -qx "node/${name}" <<<"$lbl" && chk_ok "${name} labelled worker" || chk_warn "${name} has no worker role label"
  done
  chk_summary "phase 7"
}
