# shellcheck shell=bash
# Phase 13: admin tools on the masters
phase_register 13 admin-tools "Admin tools: etcdctl/etcdutl, kubectl completion + alias k" "ADMIN_TOOLS_NODES" optional ENABLE_ADMIN_TOOLS
PHASE_VARS["13"]="ETCD_TOOLS_VERSION ADMIN_TOOLS_NODES SSH_USER ENABLE_ADMIN_TOOLS"

p13_help() {
  cat <<'EOF'
What it does (on ADMIN_TOOLS_NODES, default the first master; --nodes overrides)
  13.1 etcdctl + etcdutl ${ETCD_TOOLS_VERSION} into /usr/local/bin, from the
       official release tarball (github.com/etcd-io/etcd), SHA-256 checked
       against the release SHA256SUMS. Skipped when that version is installed.
       Used by the etcd backup / restore labs:
         sudo etcdctl --endpoints=https://127.0.0.1:2379 \
           --cacert=/etc/kubernetes/pki/etcd/ca.crt \
           --cert=/etc/kubernetes/pki/etcd/server.crt \
           --key=/etc/kubernetes/pki/etcd/server.key snapshot save /tmp/etcd.db
  13.2 In ~/.bashrc of SSH_USER, between "# >>> cluster-setup kubectl >>>"
       markers (added once):
         source <(kubectl completion bash)
         alias k=kubectl
         complete -o default -F __start_kubectl k
       Open a new shell (or "source ~/.bashrc") to use it.

Options
  --nodes LIST   other targets, e.g. --nodes k8s-master-01,k8s-master-02
  --check        read-only: versions and the .bashrc block

Verify by hand
  etcdctl version; etcdutl version; type k
EOF
}

r_p13_bashrc_file() {
  local home; home=$(getent passwd "$SSH_USER" | cut -d: -f6)
  printf '%s/.bashrc' "$home"
}

p13_remote() {
  local name=$1 ip=$2 role=$3
  local arch want have tmp
  arch=$(dpkg --print-architecture)
  want=${ETCD_TOOLS_VERSION#v}
  r_log "13.1 etcdctl/etcdutl ${ETCD_TOOLS_VERSION}"
  have=$(/usr/local/bin/etcdctl version 2>/dev/null | awk '/etcdctl version/ {print $3}' || true)
  if [[ $have == "$want" && -x /usr/local/bin/etcdutl ]]; then
    r_log "   already ${have}"
  else
    tmp=$(mktemp -d)
    local base="https://github.com/etcd-io/etcd/releases/download/${ETCD_TOOLS_VERSION}"
    local tgz="etcd-${ETCD_TOOLS_VERSION}-linux-${arch}.tar.gz"
    curl -fsSL --retry 5 -o "${tmp}/${tgz}" "${base}/${tgz}"
    curl -fsSL --retry 5 -o "${tmp}/SHA256SUMS" "${base}/SHA256SUMS"
    (cd "$tmp" && grep " ${tgz}\$" SHA256SUMS | sha256sum -c --quiet) || { r_log "checksum mismatch for ${tgz}"; rm -rf "$tmp"; return 1; }
    tar -xzf "${tmp}/${tgz}" -C "$tmp"
    install -m 755 "${tmp}/etcd-${ETCD_TOOLS_VERSION}-linux-${arch}/etcdctl" "${tmp}/etcd-${ETCD_TOOLS_VERSION}-linux-${arch}/etcdutl" /usr/local/bin/
    rm -rf "$tmp"
    r_log "   installed ${have:+(was ${have}) }$(/usr/local/bin/etcdctl version | awk '/etcdctl version/ {print $3}')"
  fi
  r_log "13.2 kubectl completion + alias k for ${SSH_USER}"
  local rc; rc=$(r_p13_bashrc_file)
  if grep -qF '# >>> cluster-setup kubectl >>>' "$rc" 2>/dev/null; then
    r_log "   block already in ${rc}"
  else
    cat >>"$rc" <<'EOF'
# >>> cluster-setup kubectl >>>
source <(kubectl completion bash)
alias k=kubectl
complete -o default -F __start_kubectl k
# <<< cluster-setup kubectl <<<
EOF
    r_log "   block added to ${rc}"
  fi
  r_log "DONE: etcdctl $(/usr/local/bin/etcdctl version | awk '/etcdctl version/ {print $3}'), kubectl completion + alias k"
}

p13_remote_check() {
  local name=$1 ip=$2 role=$3 v rc
  v=$(/usr/local/bin/etcdctl version 2>/dev/null | awk '/etcdctl version/ {print $3}' || true)
  [[ $v == "${ETCD_TOOLS_VERSION#v}" ]] && r_ok "etcdctl ${v}" || r_ko "etcdctl ${v:-missing}, wanted ${ETCD_TOOLS_VERSION#v}"
  v=$(/usr/local/bin/etcdutl version 2>/dev/null | awk '/etcdutl version/ {print $3}' || true)
  [[ $v == "${ETCD_TOOLS_VERSION#v}" ]] && r_ok "etcdutl ${v}" || r_ko "etcdutl ${v:-missing}"
  rc=$(r_p13_bashrc_file)
  grep -qF '# >>> cluster-setup kubectl >>>' "$rc" 2>/dev/null && r_ok "completion + alias k in ${rc}" \
    || r_warn "no cluster-setup kubectl block in ${rc}"
}

p13_targets() {   # --nodes wins, ADMIN_TOOLS_NODES otherwise
  [[ -n ${NODE_FILTER:-} ]] || NODE_FILTER=$ADMIN_TOOLS_NODES
  validate_node_filter
  mapfile -t _nodes < <(select_nodes all)
  ((${#_nodes[@]} > 0)) || die "phase 13: no target node (ADMIN_TOOLS_NODES=${ADMIN_TOOLS_NODES})"
}

p13_run() {
  require_admin_node; require_sudo
  p13_targets
  step "Phase 13 on ${#_nodes[@]} node(s)"
  on_nodes 13-admin-tools p13_remote "${_nodes[@]}" || die "phase 13 failed"
}

p13_check() {
  p13_targets
  check_on_nodes p13_remote_check "${_nodes[@]}"
  chk_summary "phase 13"
}
