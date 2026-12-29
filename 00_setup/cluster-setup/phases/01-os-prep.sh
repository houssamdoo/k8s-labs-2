# shellcheck shell=bash
# Phase 01: base OS preparation
phase_register 01 os-prep "Base OS prep: /etc/hosts, swap, kernel modules, sysctl, base packages" "all nodes" core
PHASE_VARS["01"]="NODE_SUBNET"

p01_help() {
  cat <<'EOF'
What it does (on every selected node, in parallel, as root)
  1.1 /etc/hosts: removes any line that names an inventory host, then adds
      "ip name" for every node of NODES (backup: /etc/hosts.cluster-setup.bak).
  1.2 Swap off now and at boot: comments the swap lines of /etc/fstab and
      masks the systemd swap units (swap.img, zram...).
  1.3 Kernel modules overlay + br_netfilter, loaded now and at boot
      (/etc/modules-load.d/k8s.conf).
  1.4 sysctl net.bridge.bridge-nf-call-iptables / ip6tables = 1 and
      net.ipv4.ip_forward = 1 (/etc/sysctl.d/k8s.conf).
  1.5 Base packages: curl gpg ca-certificates apt-transport-https nfs-common
      (nfs-common lets the kubelet mount in-tree "nfs:" volumes).

  It does not touch the firewall, AppArmor or the network configuration.

Options
  --nodes LIST   only these nodes (comma list of names or IPs)
  --check        read-only: report the state of each item, change nothing

Re-run
  Safe: every file is rewritten only when its content differs.

Verify by hand
  free -m                       # Swap total 0
  lsmod | grep -E 'overlay|br_netfilter'
  sysctl net.ipv4.ip_forward net.bridge.bridge-nf-call-iptables
  getent hosts k8s-master-01
EOF
}

p01_remote() {
  local name=$1 ip=$2 role=$3
  local names
  names=$(awk '{print $2}' <<<"$HOSTS_BLOCK" | tr '\n' ' ')

  r_log "1.1 /etc/hosts"
  [[ -f /etc/hosts.cluster-setup.bak ]] || cp -a /etc/hosts /etc/hosts.cluster-setup.bak
  {
    awk -v names="$names" '
      BEGIN { n = split(names, a, " "); for (i = 1; i <= n; i++) h[a[i]] = 1 }
      /^[[:space:]]*#/ { print; next }
      { keep = 1; for (i = 2; i <= NF; i++) if ($i in h) keep = 0; if (keep) print }
    ' /etc/hosts
    printf '%s\n' "$HOSTS_BLOCK"
  } | r_write_if_changed /etc/hosts 644 && r_log "   /etc/hosts updated" || r_log "   /etc/hosts already up to date"

  r_log "1.2 swap off"
  swapoff -a
  sed -ri '/^[^#].*[[:space:]]swap[[:space:]]/s/^/#/' /etc/fstab
  local u
  for u in $(systemctl list-unit-files --type=swap --no-legend 2>/dev/null | awk '{print $1}') \
           $(systemctl list-units --type=swap --all --plain --no-legend 2>/dev/null | awk '{print $1}'); do
    [[ $(systemctl is-enabled "$u" 2>/dev/null) == masked ]] || systemctl mask --now "$u" >/dev/null 2>&1 || true
  done
  [[ $(awk '/^SwapTotal:/ {print $2}' /proc/meminfo) -eq 0 ]] || { r_log "swap is still on"; return 1; }

  r_log "1.3 kernel modules"
  printf 'overlay\nbr_netfilter\n' | r_write_if_changed /etc/modules-load.d/k8s.conf || true
  modprobe overlay
  modprobe br_netfilter

  r_log "1.4 sysctl"
  r_write_if_changed /etc/sysctl.d/k8s.conf <<'EOF' || true
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
  sysctl --system >/dev/null

  r_log "1.5 base packages"
  local p missing=()
  for p in curl gpg ca-certificates apt-transport-https nfs-common; do r_pkg_installed "$p" || missing+=("$p"); done
  if ((${#missing[@]} > 0)); then
    r_apt update
    r_apt install "${missing[@]}"
  fi

  r_log "DONE: swap off, overlay + br_netfilter, ip_forward=$(sysctl -n net.ipv4.ip_forward), $(grep -c . <<<"$HOSTS_BLOCK") hosts entries"
}

p01_remote_check() {
  local name=$1 ip=$2 role=$3 line h i bad=0
  while read -r i h; do
    [[ -n $h ]] || continue
    [[ $(getent ahostsv4 "$h" | awk 'NR==1 {print $1}') == "$i" ]] || { r_ko "${h} does not resolve to ${i}"; bad=1; }
  done <<<"$HOSTS_BLOCK"
  ((bad)) || r_ok "/etc/hosts resolves the $(grep -c . <<<"$HOSTS_BLOCK") nodes"
  [[ $(awk '/^SwapTotal:/ {print $2}' /proc/meminfo) -eq 0 ]] && r_ok "swap off" || r_ko "swap is on"
  grep -qE '^[^#].*[[:space:]]swap[[:space:]]' /etc/fstab && r_ko "active swap line in /etc/fstab" || r_ok "no swap in /etc/fstab"
  for line in overlay br_netfilter; do
    [[ -d /sys/module/${line} ]] && r_ok "module ${line} loaded" || r_ko "module ${line} not loaded"
  done
  grep -qx br_netfilter /etc/modules-load.d/k8s.conf 2>/dev/null && r_ok "modules loaded at boot" || r_ko "/etc/modules-load.d/k8s.conf missing"
  for line in net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward; do
    [[ $(sysctl -n "$line" 2>/dev/null) == 1 ]] && r_ok "${line} = 1" || r_ko "${line} != 1"
  done
  r_pkg_installed nfs-common && r_ok "nfs-common installed" || r_warn "nfs-common missing (in-tree nfs volumes will not mount)"
}

p01_run() {
  require_admin_node; require_sudo
  mapfile -t _nodes < <(select_nodes all)
  step "Phase 1 on ${#_nodes[@]} node(s) in parallel"
  on_nodes 01-os-prep p01_remote "${_nodes[@]}" || die "phase 1 failed on at least one node"
}

p01_check() {
  mapfile -t _nodes < <(select_nodes all)
  check_on_nodes p01_remote_check "${_nodes[@]}"
  chk_summary "phase 1"
}
