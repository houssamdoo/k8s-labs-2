# shellcheck shell=bash
# Phase 00: pre-flight (SSH key, passwordless sudo, node checks)
phase_register 00 preflight "Pre-flight: SSH key, passwordless sudo, node checks" "all nodes" core
PHASE_VARS["00"]="SSH_USER SSH_KEY RUNTIME"

p00_help() {
  cat <<'EOF'
What it does
  0.1 Local checks on the admin node: not root, running on the first master,
      ssh / curl / sudo available, SSH key ~/.ssh/id_ed25519 (created if missing).
  0.2 For each node (the first master included, the reset script SSHes to it):
      - pushes the SSH key if key login fails (needs the account password),
      - sets up passwordless sudo for SSH_USER if "sudo -n true" fails
        (/etc/sudoers.d/90-<user>).
  0.3 Read-only checks on each node:
      OS, hostname = inventory name, CPU >= 2, RAM >= 1700 MiB, free disk,
      node IP present on an interface, time synchronised, cgroup v2,
      HTTPS access to pkgs.k8s.io, registry.k8s.io and the runtime repo,
      required ports free (nodes that have not joined yet),
      unique product_uuid and MAC address across the nodes.

Password
  Never stored. Phase 0 reads SSH_PASS from the environment, or asks for it
  once (hidden input) the first time a node needs it. Not needed at all when
  key login and passwordless sudo already work.

Options
  --nodes LIST   only these nodes (comma list of names or IPs)
  --check        read-only: report SSH, sudo and node checks, change nothing

Re-run
  Safe. Nothing is changed on a node where key login and sudo already work.

Verify by hand
  ssh k8s-worker-01 'sudo -n true && echo sudo OK'
EOF
}

# Read-only node checks. Prints OK/WARN/KO lines and the UUID/MAC lines used for
# the uniqueness test.
p00_remote_checks() {
  local name=$1 ip=$2 role=$3
  local os cpu mem disk
  # shellcheck disable=SC1091
  os=$(. /etc/os-release && printf '%s %s' "$ID" "$VERSION_ID")
  case $os in
    ubuntu\ 24.04|ubuntu\ 26.04|debian\ 12|debian\ 13) r_ok "OS ${os}" ;;
    ubuntu*|debian*) r_warn "OS ${os} not tested (tested: Ubuntu 24.04 / 26.04)" ;;
    *) r_ko "OS ${os}: this toolkit needs a Debian/Ubuntu system (apt)" ;;
  esac
  if [[ $(hostname) == "$name" ]]; then r_ok "hostname ${name}"
  else r_ko "hostname is '$(hostname)', inventory says '${name}' (fix: sudo hostnamectl set-hostname ${name})"; fi
  cpu=$(nproc)
  ((cpu >= 2)) && r_ok "${cpu} CPU" || r_ko "${cpu} CPU, kubeadm needs 2"
  mem=$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)
  ((mem >= 1700)) && r_ok "${mem} MiB RAM" || r_ko "${mem} MiB RAM, kubeadm needs about 1700"
  disk=$(df -Pm /var | awk 'NR==2 {print $4}')
  ((disk >= 5000)) && r_ok "${disk} MiB free on /var" || r_warn "only ${disk} MiB free on /var (images need several GiB)"
  if ip -o -4 addr show | awk '{split($4,a,"/"); print a[1]}' | grep -qxF "$ip"; then r_ok "IP ${ip} configured"
  else r_ko "IP ${ip} is not configured on any interface"; fi
  ip route show default | grep -q . && r_ok "default route" || r_ko "no default route (no Internet access)"
  if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]]; then r_ok "clock synchronised (NTP)"
  else r_warn "clock not NTP-synchronised: certificates and etcd need a correct time"; fi
  [[ -f /sys/fs/cgroup/cgroup.controllers ]] && r_ok "cgroup v2" || r_warn "cgroup v1: deprecated by Kubernetes"
  local url
  for url in https://pkgs.k8s.io https://registry.k8s.io \
             "$([[ $RUNTIME == containerd ]] && echo https://download.docker.com || echo https://download.opensuse.org)"; do
    if curl -sS -o /dev/null --max-time 15 "$url" 2>/dev/null; then r_ok "HTTPS ${url}"
    else r_ko "cannot reach ${url} (proxy, DNS or firewall)"; fi
  done
  if r_joined; then
    r_ok "already joined (/etc/kubernetes/kubelet.conf): port checks skipped"
  else
    local ports="10250" p busy=()
    [[ $role == master ]] && ports="6443 2379 2380 10250 10257 10259"
    for p in $ports; do ss -Hltn "sport = :${p}" | grep -q . && busy+=("$p"); done
    ((${#busy[@]} == 0)) && r_ok "ports ${ports// /,} free" \
      || r_ko "ports in use: ${busy[*]} (old cluster left over? see reset-cluster.sh)"
  fi
  if [[ $(awk '/^SwapTotal:/ {print $2}' /proc/meminfo) -ne 0 ]]; then r_warn "swap is on (phase 1 turns it off)"; fi
  printf 'UUID %s\n' "$(cat /sys/class/dmi/id/product_uuid 2>/dev/null || echo unknown)"
  local dev
  dev=$(ip -o -4 addr show | awk -v ip="$ip" '{split($4,a,"/"); if (a[1]==ip) print $2}' | head -n 1)
  printf 'MAC %s\n' "$(cat "/sys/class/net/${dev:-none}/address" 2>/dev/null || echo "unknown-${name}")"
}

# 0.2: make key login and passwordless sudo work on one node
p00_access() {
  local name=$1 ip=$2
  # key login is also needed on the first master itself: reset-cluster.sh
  # --all-nodes reaches every node, this one included, over SSH
  if ! rssh "$ip" true 2>/dev/null; then
    p00_get_pass
    info "${name}: pushing ${SSH_KEY}.pub (password login)"
    if ! command -v sshpass >/dev/null; then
      sudo -n apt-get install -y -q sshpass >/dev/null 2>&1 || die "cannot install sshpass (sudo apt-get install sshpass)"
    fi
    SSHPASS="$SSH_PASS" sshpass -e ssh-copy-id -o StrictHostKeyChecking=accept-new \
      -i "${SSH_KEY}.pub" "${SSH_USER}@${ip}" >/dev/null 2>&1 \
      || die "${name}: cannot push the SSH key to ${SSH_USER}@${ip} (wrong password?)"
  fi
  if ! run_cmd "$ip" "sudo -n true" 2>/dev/null; then
    p00_get_pass
    info "${name}: enabling passwordless sudo for ${SSH_USER}"
    local rule="${SSH_USER} ALL=(ALL) NOPASSWD:ALL" f="/etc/sudoers.d/90-${SSH_USER}"
    # the password goes through stdin, never on a command line
    printf '%s\n' "$SSH_PASS" | run_cmd "$ip" "sudo -S -p '' sh -c 'printf \"%s\\n\" \"${rule}\" > ${f} && chmod 440 ${f}'" \
      || die "${name}: cannot set up sudo (wrong password, or ${SSH_USER} is not a sudoer)"
    run_cmd "$ip" "sudo -n true" || die "${name}: sudo still asks for a password"
  fi
  ok "${name} (${ip}): SSH key + passwordless sudo"
}

p00_get_pass() {
  [[ -n ${SSH_PASS:-} ]] && return 0
  [[ -t 0 ]] || die "a node needs the password of ${SSH_USER}: export SSH_PASS or run phase 0 in a terminal"
  read -r -s -p "Password of ${SSH_USER} on the nodes (used once, never stored): " SSH_PASS; echo
  [[ -n $SSH_PASS ]] || die "empty password"
}

p00_node_checks() {   # 0.3 on the selected nodes + uniqueness
  local -a nodes=("$@")
  local n name ip role out line
  local -A uuid_of=() mac_of=()
  for n in "${nodes[@]}"; do
    read -r name ip role <<<"$n"
    printf '%s%s (%s, %s)%s\n' "$C_C" "$name" "$ip" "$role" "$C_0"
    if ! out=$(remote_script p00_remote_checks "$name" "$ip" "$role" | run_root "$ip" 2>&1); then
      [[ -n $out ]] || out="KO cannot run the checks over SSH/sudo"
    fi
    while IFS= read -r line; do
      case $line in
        OK\ *) chk_ok "${line#OK }" ;; WARN\ *) chk_warn "${line#WARN }" ;; KO\ *) chk_ko "${line#KO }" ;;
        UUID\ *) uuid_of[$name]=${line#UUID } ;; MAC\ *) mac_of[$name]=${line#MAC } ;;
        "") ;; *) dim "         $line" ;;
      esac
    done <<<"$out"
  done
  printf '%sAcross the nodes%s\n' "$C_C" "$C_0"
  local dup
  dup=$(printf '%s\n' "${uuid_of[@]}" | grep -v '^unknown$' | sort | uniq -d)
  [[ -z $dup ]] && chk_ok "product_uuid unique" || chk_ko "duplicate product_uuid ${dup} (cloned VMs: regenerate it)"
  dup=$(printf '%s\n' "${mac_of[@]}" | sort | uniq -d)
  [[ -z $dup ]] && chk_ok "MAC address unique" || chk_ko "duplicate MAC ${dup} (cloned VMs: regenerate it)"
}

p00_local() {
  require_admin_node
  local c
  for c in ssh ssh-keygen curl sudo awk sed; do command -v "$c" >/dev/null || die "missing command: $c"; done
  ok "admin node $(hostname), user ${SSH_USER}"
}

p00_run() {
  step "0.1 Admin node"
  p00_local
  if [[ ! -f $SSH_KEY ]]; then
    ssh-keygen -t ed25519 -N '' -f "$SSH_KEY" -q -C "${SSH_USER}@$(hostname) cluster-setup"
    ok "SSH key created: ${SSH_KEY}"
    SSH_OPTS+=(-i "$SSH_KEY")
  fi
  step "0.2 SSH key and passwordless sudo on the nodes"
  local n name ip _r
  mapfile -t _nodes < <(select_nodes all)
  for n in "${_nodes[@]}"; do read -r name ip _r <<<"$n"; p00_access "$name" "$ip"; done
  step "0.3 Node checks"
  p00_node_checks "${_nodes[@]}"
  chk_summary "phase 0"
}

p00_check() {
  p00_local
  local n name ip _r
  mapfile -t _nodes < <(select_nodes all)
  printf '%sAccess%s\n' "$C_C" "$C_0"
  for n in "${_nodes[@]}"; do
    read -r name ip _r <<<"$n"
    if run_cmd "$ip" "sudo -n true" 2>/dev/null; then chk_ok "${name}: SSH key + passwordless sudo"
    else chk_ko "${name}: SSH key login or passwordless sudo missing (run phase 0)"; fi
  done
  p00_node_checks "${_nodes[@]}"
  chk_summary "phase 0"
}
