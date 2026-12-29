# shellcheck shell=bash
# Phase 02: container runtime (CRI-O or containerd)
phase_register 02 runtime "Container runtime: CRI-O (default) or containerd" "all nodes" core
PHASE_VARS["02"]="RUNTIME CRIO_VERSION CONTAINERD_PKG_VERSION"

p02_help() {
  cat <<'EOF'
What it does (on every selected node, in parallel, as root)
  --runtime crio (default, RUNTIME=crio in cluster.env)
    2.1 apt repo isv:/cri-o:/stable:/${CRIO_VERSION} (download.opensuse.org)
    2.2 apt install cri-o, apt-mark hold cri-o
    2.3 systemctl enable --now crio, checks cgroup_manager = "systemd"
        (CRI-O default; crun is the default OCI runtime of the package)

  --runtime containerd
    2.1 Docker apt repo (download.docker.com), reused if a source for it
        already exists, created otherwise (/etc/apt/sources.list.d/docker.sources)
    2.2 apt install containerd.io (bundles runc), apt-mark hold containerd.io
    2.3 /etc/containerd/config.toml generated from "containerd config default":
        SystemdCgroup = true, CRI plugin enabled, sandbox (pause) image aligned
        on kubeadm once kubeadm is installed (phase 3 does it again).
        The package's original file is kept as config.toml.orig.

  crictl, kubelet and kubeadm come in phase 3. The runtime chosen here is
  detected later from its socket, so phases 3, 4, 6 and 7 need no option.

Safety
  Refuses a node where the OTHER runtime is installed, or that has joined the
  cluster with another runtime: reset it first (reset-cluster.sh). --force
  skips that test (two runtimes on one node only make sense for a demo).
  An installed runtime is never upgraded: apt only installs what is missing.

Options
  --runtime crio|containerd   overrides RUNTIME from cluster.env
  --nodes LIST                only these nodes (a mixed cluster is valid)
  --force                     see Safety
  --check                     read-only: report runtime, service, socket, cgroup driver

Verify by hand
  CRI-O      : systemctl is-active crio; sudo crio status config | grep cgroup_manager
  containerd : systemctl is-active containerd; sudo containerd config dump | grep SystemdCgroup
EOF
}

# effective settings, read in full first: "cmd | grep -q" breaks under pipefail
r_p02_crio_cgroup() {
  local cfg; cfg=$(crio status config 2>/dev/null || true)
  awk -F'"' '/^[[:space:]]*cgroup_manager[[:space:]]*=/ && !done {print $2; done=1}' <<<"$cfg"
}
r_p02_containerd_dump() { containerd config dump 2>/dev/null || true; }

r_p02_crio() {
  local refresh=0
  r_log "2.1 CRI-O repo ${CRIO_VERSION}"
  r_repo_crio && refresh=1
  if r_pkg_installed cri-o; then
    r_log "2.2 cri-o $(r_pkg_version cri-o) already installed: left as is"
    ((refresh)) && r_apt update
  else
    r_log "2.2 apt install cri-o"
    r_apt update
    r_apt install cri-o
  fi
  apt-mark hold cri-o >/dev/null
  r_log "2.3 crio service"
  systemctl daemon-reload
  systemctl enable --now crio >/dev/null 2>&1
  local i
  for i in $(seq 30); do [[ -S /var/run/crio/crio.sock ]] && break; sleep 1; done
  systemctl is-active --quiet crio || { r_log "crio is not active (journalctl -u crio)"; return 1; }
  local cg
  cg=$(r_p02_crio_cgroup)
  [[ $cg == systemd ]] || { r_log "CRI-O cgroup_manager is '${cg}', expected systemd"; return 1; }
  r_log "DONE: CRI-O $(crio --version 2>/dev/null | awk 'NR==1 {print $NF}'), cgroup_manager=systemd, socket /var/run/crio/crio.sock"
}

r_p02_containerd() {
  r_log "2.1 Docker apt repo"
  if r_repo_docker; then r_log "   created /etc/apt/sources.list.d/docker.sources"
  else r_log "   existing Docker source reused"; fi
  if r_pkg_installed containerd.io; then
    r_log "2.2 containerd.io $(r_pkg_version containerd.io) already installed: left as is"
  elif r_pkg_installed containerd; then
    r_log "2.2 Ubuntu package containerd $(r_pkg_version containerd) already installed: used as is"
  else
    r_log "2.2 apt install containerd.io${CONTAINERD_PKG_VERSION:+=${CONTAINERD_PKG_VERSION}}"
    r_apt update
    r_apt install "containerd.io${CONTAINERD_PKG_VERSION:+=${CONTAINERD_PKG_VERSION}}"
  fi
  r_pkg_installed containerd.io && apt-mark hold containerd.io >/dev/null
  r_log "2.3 /etc/containerd/config.toml"
  systemctl enable --now containerd >/dev/null 2>&1
  r_containerd_config
  local i
  for i in $(seq 30); do [[ -S /run/containerd/containerd.sock ]] && break; sleep 1; done
  systemctl is-active --quiet containerd || { r_log "containerd is not active (journalctl -u containerd)"; return 1; }
  grep -qE '^[[:space:]]*SystemdCgroup[[:space:]]*=[[:space:]]*true' <<<"$(r_p02_containerd_dump)" \
    || { r_log "containerd does not run with SystemdCgroup = true"; return 1; }
  r_log "DONE: containerd $(containerd --version | awk '{print $3}'), $(runc --version 2>/dev/null | awk 'NR==1 {print "runc "$3}'), SystemdCgroup=true"
}

p02_remote() {
  local name=$1 ip=$2 role=$3 inst other
  inst=" $(r_runtimes_installed) "
  case $RUNTIME in
    crio) other=containerd ;;
    containerd) other=crio ;;
    *) r_log "RUNTIME must be crio or containerd (got '${RUNTIME}')"; return 1 ;;
  esac
  r_log "requested runtime: ${RUNTIME}; installed:${inst}"
  if [[ $inst == *" ${other} "* && $FORCE != 1 ]]; then
    r_log "${other} is installed on this node. Reset the node first (reset-cluster.sh) or use --force."
    return 1
  fi
  if r_joined && [[ $inst != *" ${RUNTIME} "* && $FORCE != 1 ]]; then
    r_log "this node has joined the cluster without ${RUNTIME}. Reset it first or use --force."
    return 1
  fi
  case $RUNTIME in
    crio) r_p02_crio ;;
    containerd) r_p02_containerd ;;
  esac
}

p02_remote_check() {
  local name=$1 ip=$2 role=$3 inst rt
  inst=$(r_runtimes_installed)
  case $inst in
    "") r_ko "no container runtime installed"; return 0 ;;
    crio|containerd) rt=$inst ;;
    *) r_ko "two runtimes installed (${inst})"; rt=$(r_runtimes_active | awk '{print $1}') ;;
  esac
  [[ -n $rt ]] || { r_ko "no runtime socket active"; return 0; }
  if [[ $rt == crio ]]; then
    r_ok "CRI-O $(r_pkg_version cri-o)"
    systemctl is-active --quiet crio && r_ok "crio active" || r_ko "crio not active"
    [[ -S /var/run/crio/crio.sock ]] && r_ok "socket /var/run/crio/crio.sock" || r_ko "no CRI-O socket"
    [[ $(r_p02_crio_cgroup) == systemd ]] \
      && r_ok "cgroup_manager systemd" || r_ko "cgroup_manager is not systemd"
    r_pkg_held cri-o && r_ok "cri-o held" || r_warn "cri-o not held (apt upgrade restarts it under running Pods)"
  else
    r_ok "containerd $(containerd --version 2>/dev/null | awk '{print $3}')"
    systemctl is-active --quiet containerd && r_ok "containerd active" || r_ko "containerd not active"
    [[ -S /run/containerd/containerd.sock ]] && r_ok "socket /run/containerd/containerd.sock" || r_ko "no containerd socket"
    local dump; dump=$(r_p02_containerd_dump)
    grep -qE '^[[:space:]]*SystemdCgroup[[:space:]]*=[[:space:]]*true' <<<"$dump" \
      && r_ok "SystemdCgroup = true" || r_ko "SystemdCgroup is not true"
    local pause; pause=$(r_kubeadm_pause)
    if [[ -n $pause ]]; then
      grep -qF "$pause" <<<"$dump" && r_ok "sandbox image ${pause}" \
        || r_warn "sandbox image differs from kubeadm's ${pause} (re-run phase 3)"
    fi
    { r_pkg_held containerd.io || ! r_pkg_installed containerd.io; } && r_ok "containerd.io held" \
      || r_warn "containerd.io not held"
  fi
  [[ $rt == "$RUNTIME" ]] || r_warn "runtime is ${rt}, cluster.env/--runtime says ${RUNTIME} (mixed cluster)"
}

p02_run() {
  require_admin_node; require_sudo
  [[ $RUNTIME == crio || $RUNTIME == containerd ]] || die "--runtime must be crio or containerd (got '${RUNTIME}')"
  mapfile -t _nodes < <(select_nodes all)
  step "Phase 2: ${RUNTIME} on ${#_nodes[@]} node(s) in parallel"
  on_nodes 02-runtime p02_remote "${_nodes[@]}" || die "phase 2 failed on at least one node"
}

p02_check() {
  mapfile -t _nodes < <(select_nodes all)
  check_on_nodes p02_remote_check "${_nodes[@]}"
  chk_summary "phase 2"
}
