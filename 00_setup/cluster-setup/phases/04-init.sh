# shellcheck shell=bash
# Phase 04: kubeadm init on the first master
phase_register 04 init "kubeadm init on the first master + ~/.kube/config" "first master" core
PHASE_VARS["04"]="CP_ENDPOINT POD_CIDR SERVICE_CIDR LOG_DIR"

p04_help() {
  cat <<'EOF2'
What it does (on the first master only, where setup.sh runs)
  4.1 kubeadm config images pull (version = the installed kubeadm)
  4.2 kubeadm init
        --control-plane-endpoint  ${CP_ENDPOINT}
        --apiserver-advertise-address <first master IP>
        --pod-network-cidr ${POD_CIDR}   --service-cidr ${SERVICE_CIDR}
        --cri-socket <socket of the runtime found on the node>
        --kubernetes-version <kubeadm version>   --upload-certs
      Output saved to ~/cluster-setup-logs/04-kubeadm-init.log (mode 600: it
      contains a bootstrap token and the certificate key).
  4.3 ~/.kube/config = /etc/kubernetes/admin.conf (an existing file is saved
      as ~/.kube/config.bak.<date> first)

  The node stays NotReady until the CNI is installed (phase 5): expected.

Re-run
  Safe: if /etc/kubernetes/admin.conf exists, kubeadm init is skipped and
  ~/.kube/config is only rewritten when it does not reach the API server.

Options
  -y, --yes   no confirmation before kubeadm init
  --check     read-only: API server, control-plane Pods, kubeadm-config, certificates

Verify by hand
  kubectl get nodes; kubectl -n kube-system get pods -o wide
  sudo kubeadm certs check-expiration
EOF2
}

p04_kubeconfig() {   # p04_kubeconfig new|keep
  local kc="$HOME/.kube/config"
  if [[ $1 == keep && -f $kc ]] && KUBECONFIG=$kc cluster_up; then
    info "${kc} reaches the API server: left as is"
    return 0
  fi
  mkdir -p "$HOME/.kube"
  if [[ -f $kc ]]; then
    cp -a "$kc" "${kc}.bak.$(date +%Y%m%d%H%M%S)"
    info "previous ${kc} saved as ${kc}.bak.<date>"
  fi
  (umask 077; sudo -n cat /etc/kubernetes/admin.conf >"$kc")
  chmod 600 "$kc"
  ok "${kc} = /etc/kubernetes/admin.conf"
}

p04_run() {
  require_admin_node; require_sudo
  local name ip _r sock ver log
  read -r name ip _r <<<"$(first_master)"
  if sudo -n test -f /etc/kubernetes/admin.conf; then
    info "control plane already initialised (/etc/kubernetes/admin.conf exists): kubeadm init skipped"
    p04_kubeconfig keep
  else
    sock=$(node_cri_socket "$ip") || die "no single active container runtime on ${name}: run phases 2 and 3"
    ver=$(kubeadm version -o short 2>/dev/null) || die "kubeadm is not installed on ${name}: run phase 3"
    info "kubeadm init ${ver} on ${name} (${ip})"
    info "  endpoint ${CP_ENDPOINT} | pods ${POD_CIDR} | services ${SERVICE_CIDR} | CRI ${sock}"
    confirm "Initialise the control plane now?"
    step "4.1 Pull the control-plane images"
    sudo -n kubeadm config images pull --cri-socket "$sock" --kubernetes-version "$ver"
    step "4.2 kubeadm init"
    mkdir -p "$LOG_DIR"; chmod 700 "$LOG_DIR"
    log="${LOG_DIR}/04-kubeadm-init.log"
    (umask 077; sudo -n kubeadm init \
        --control-plane-endpoint "$CP_ENDPOINT" \
        --apiserver-advertise-address "$ip" \
        --pod-network-cidr "$POD_CIDR" \
        --service-cidr "$SERVICE_CIDR" \
        --cri-socket "$sock" \
        --kubernetes-version "$ver" \
        --upload-certs 2>&1 | tee "$log") || die "kubeadm init failed: see ${log}"
    step "4.3 kubeconfig"
    p04_kubeconfig new
  fi
  retry 60 5 cluster_up || die "API server not ready after 5 minutes"
  ok "API server ready: $(kubectl version -o json 2>/dev/null | awk -F'"' '/gitVersion/ {v=$4} END {print v}')"
  kubectl get nodes -o wide
}

p04_check() {
  local name ip _r
  read -r name ip _r <<<"$(first_master)"
  if sudo -n test -f /etc/kubernetes/admin.conf 2>/dev/null; then chk_ok "/etc/kubernetes/admin.conf present"
  else chk_ko "control plane not initialised on ${name}"; chk_summary "phase 4"; return; fi
  if [[ -f $KUBECONFIG ]] && cluster_up; then chk_ok "kubeconfig ${KUBECONFIG} reaches the API server (readyz)"
  else chk_ko "kubeconfig ${KUBECONFIG} missing or API server down"; chk_summary "phase 4"; return; fi
  local ns; ns=$(kubectl config view --minify -o jsonpath='{..namespace}' 2>/dev/null)
  [[ -z $ns || $ns == default ]] && chk_ok "kubeconfig namespace: default" \
    || chk_warn "kubeconfig current namespace is '${ns}': commands without -n land there"
  kubectl get node "$name" >/dev/null 2>&1 && chk_ok "node ${name} registered" || chk_ko "node ${name} not registered"
  local c st
  for c in etcd kube-apiserver kube-controller-manager kube-scheduler; do
    st=$(kubectl -n kube-system get pod "${c}-${name}" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [[ $st == Running ]] && chk_ok "${c}-${name} Running" || chk_ko "${c}-${name}: ${st:-missing}"
  done
  local cfg; cfg=$(kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' 2>/dev/null)
  grep -q "podSubnet: ${POD_CIDR}" <<<"$cfg" && chk_ok "podSubnet ${POD_CIDR}" || chk_ko "podSubnet differs from ${POD_CIDR}"
  grep -q "serviceSubnet: ${SERVICE_CIDR}" <<<"$cfg" && chk_ok "serviceSubnet ${SERVICE_CIDR}" || chk_ko "serviceSubnet differs from ${SERVICE_CIDR}"
  grep -q "controlPlaneEndpoint: ${CP_ENDPOINT}" <<<"$cfg" && chk_ok "controlPlaneEndpoint ${CP_ENDPOINT}" || chk_ko "controlPlaneEndpoint differs from ${CP_ENDPOINT}"
  local exp
  exp=$(sudo -n kubeadm certs check-expiration 2>/dev/null | awk '$1=="apiserver" {for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+d$/) print $i}')
  if [[ -n $exp ]]; then
    (( ${exp%d} > 30 )) && chk_ok "apiserver certificate valid ${exp}" || chk_warn "apiserver certificate expires in ${exp} (kubeadm certs renew all)"
  fi
  chk_summary "phase 4"
}
