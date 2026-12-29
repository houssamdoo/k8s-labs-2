# shellcheck shell=bash
# Phase 03: kubeadm, kubelet, kubectl, cri-tools
phase_register 03 kube-packages "kubeadm, kubelet, kubectl, crictl + kubelet --node-ip" "all nodes" core
PHASE_VARS["03"]="K8S_VERSION K8S_PKG_VERSION"

p03_help() {
  cat <<'EOF'
What it does (on every selected node, in parallel, as root)
  3.1 apt repo pkgs.k8s.io core:/stable:/${K8S_VERSION}
  3.2 apt install kubelet kubeadm kubectl cri-tools (exact version if
      K8S_PKG_VERSION is set), apt-mark hold kubelet kubeadm kubectl
  3.3 /etc/default/kubelet: KUBELET_EXTRA_ARGS=--node-ip=<inventory IP>, so the
      kubelet registers the 10.10.10.x address and not another interface
  3.4 systemctl enable kubelet (it crash-loops until kubeadm init/join: expected)
  3.5 /etc/crictl.yaml pointing at the runtime found on the node (phase 2)
  3.6 containerd only: sandbox (pause) image aligned on "kubeadm config images list"

Re-run
  Safe. Installed packages are never upgraded or downgraded here (that is the
  job of "kubeadm upgrade"); a version that differs from K8S_PKG_VERSION is
  reported. The kubelet is restarted only if /etc/default/kubelet changed on a
  node that has already joined.

Options
  --nodes LIST   only these nodes
  --check        read-only: versions, holds, node-ip, crictl endpoint

Verify by hand
  kubeadm version -o short; kubelet --version; kubectl version --client
  sudo crictl info | head; cat /etc/default/kubelet
EOF
}

p03_remote() {
  local name=$1 ip=$2 role=$3 rt sock
  rt=$(r_runtime) || return 1
  sock=$(r_socket_of "$rt")

  r_log "3.1 Kubernetes repo ${K8S_VERSION}"
  local refresh=0
  r_repo_kubernetes && refresh=1

  r_log "3.2 packages"
  local p v missing=() want=()
  for p in kubelet kubeadm kubectl cri-tools; do
    if r_pkg_installed "$p"; then
      v=$(r_pkg_version "$p")
      if [[ -n $K8S_PKG_VERSION && $p != cri-tools && $v != "$K8S_PKG_VERSION" ]]; then
        r_log "   ${p} ${v} installed, K8S_PKG_VERSION=${K8S_PKG_VERSION}: not changed (use kubeadm upgrade)"
      fi
    else
      missing+=("$p")
      if [[ -n $K8S_PKG_VERSION && $p != cri-tools ]]; then want+=("${p}=${K8S_PKG_VERSION}"); else want+=("$p"); fi
    fi
  done
  if ((${#missing[@]} > 0)); then
    r_log "   installing ${want[*]}"
    r_apt update
    r_apt install "${want[@]}"
  else
    r_log "   already installed"
    ((refresh)) && r_apt update
  fi
  apt-mark hold kubelet kubeadm kubectl >/dev/null

  r_log "3.3 kubelet --node-ip=${ip}"
  if printf 'KUBELET_EXTRA_ARGS=--node-ip=%s\n' "$ip" | r_write_if_changed /etc/default/kubelet; then
    if r_joined && systemctl is-active --quiet kubelet; then
      r_log "   node-ip changed on a joined node: restarting kubelet"
      systemctl restart kubelet
    fi
  fi

  r_log "3.4 enable kubelet"
  systemctl daemon-reload
  systemctl enable kubelet >/dev/null 2>&1

  r_log "3.5 crictl -> ${sock}"
  printf 'runtime-endpoint: %s\nimage-endpoint: %s\ntimeout: 10\n' "$sock" "$sock" \
    | r_write_if_changed /etc/crictl.yaml || true
  crictl info >/dev/null || { r_log "crictl cannot talk to ${sock}"; return 1; }

  if [[ $rt == containerd ]]; then
    r_log "3.6 containerd sandbox image"
    r_containerd_config
  fi
  r_log "DONE: kubeadm $(kubeadm version -o short), kubelet $(kubelet --version | awk '{print $2}'), crictl $(crictl --version | awk '{print $3}'), runtime ${rt}"
}

p03_remote_check() {
  local name=$1 ip=$2 role=$3 p v
  for p in kubelet kubeadm kubectl cri-tools; do
    if r_pkg_installed "$p"; then
      v=$(r_pkg_version "$p")
      if [[ -n $K8S_PKG_VERSION && $p != cri-tools && $v != "$K8S_PKG_VERSION" ]]; then r_warn "${p} ${v} (K8S_PKG_VERSION=${K8S_PKG_VERSION})"
      else r_ok "${p} ${v}"; fi
      [[ $p == cri-tools ]] || r_pkg_held "$p" || r_warn "${p} not held"
    else
      r_ko "${p} not installed"
    fi
  done
  grep -qx "KUBELET_EXTRA_ARGS=--node-ip=${ip}" /etc/default/kubelet 2>/dev/null \
    && r_ok "kubelet --node-ip=${ip}" || r_ko "/etc/default/kubelet does not set --node-ip=${ip}"
  [[ $(systemctl is-enabled kubelet 2>/dev/null) == enabled ]] && r_ok "kubelet enabled" || r_ko "kubelet not enabled"
  if r_joined; then
    systemctl is-active --quiet kubelet && r_ok "kubelet active" || r_ko "kubelet not active (journalctl -u kubelet)"
  else
    r_ok "not joined yet: kubelet waits for kubeadm init/join"
  fi
  local rt sock
  if rt=$(r_runtime 2>/dev/null); then
    sock=$(r_socket_of "$rt")
    grep -qE "^runtime-endpoint: \"?${sock}\"?\$" /etc/crictl.yaml 2>/dev/null && r_ok "crictl -> ${sock}" || r_ko "/etc/crictl.yaml does not point at ${sock}"
    crictl info >/dev/null 2>&1 && r_ok "crictl info answers" || r_ko "crictl info fails"
  else
    r_ko "no single active runtime"
  fi
}

p03_run() {
  require_admin_node; require_sudo
  mapfile -t _nodes < <(select_nodes all)
  step "Phase 3 on ${#_nodes[@]} node(s) in parallel"
  on_nodes 03-kube-packages p03_remote "${_nodes[@]}" || die "phase 3 failed on at least one node"
}

p03_check() {
  mapfile -t _nodes < <(select_nodes all)
  check_on_nodes p03_remote_check "${_nodes[@]}"
  chk_summary "phase 3"
}
