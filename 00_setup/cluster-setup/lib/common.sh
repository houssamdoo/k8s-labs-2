# shellcheck shell=bash
# =============================================================================
# lib/common.sh: helpers used on the admin node (the first master)
# =============================================================================

# ---- Output -------------------------------------------------------------------
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  C_B=$'\e[1;34m' C_G=$'\e[1;32m' C_Y=$'\e[1;33m' C_R=$'\e[1;31m' C_C=$'\e[1;36m' C_D=$'\e[2m' C_0=$'\e[0m'
else
  C_B='' C_G='' C_Y='' C_R='' C_C='' C_D='' C_0=''
fi
info() { printf '%s[INFO]%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_Y" "$C_0" "$*"; }
fail() { printf '%s[FAIL]%s %s\n' "$C_R" "$C_0" "$*" >&2; }
die()  { fail "$*"; exit 1; }
step() { printf '\n%s==== %s ====%s\n' "$C_C" "$*" "$C_0"; }
dim()  { printf '%s%s%s\n' "$C_D" "$*" "$C_0"; }

# ---- Read-only checks: chk_ok / chk_warn / chk_ko, then chk_summary ---------------
CHECK_KO=0 CHECK_WARN=0
chk_ok()   { printf '  %s[ OK ]%s %s\n' "$C_G" "$C_0" "$*"; }
chk_warn() { printf '  %s[WARN]%s %s\n' "$C_Y" "$C_0" "$*"; CHECK_WARN=$((CHECK_WARN + 1)); }
chk_ko()   { printf '  %s[ KO ]%s %s\n' "$C_R" "$C_0" "$*"; CHECK_KO=$((CHECK_KO + 1)); }
# chk <description> <command...> : OK if the command succeeds, KO otherwise
chk() { local d=$1; shift; if "$@" >/dev/null 2>&1; then chk_ok "$d"; else chk_ko "$d"; fi; }
chk_summary() {
  if ((CHECK_KO > 0)); then
    fail "$1: ${CHECK_KO} check(s) failed, ${CHECK_WARN} warning(s)"; return 1
  fi
  if ((CHECK_WARN > 0)); then ok "$1: no failed check, ${CHECK_WARN} warning(s)"; else ok "$1: all checks passed"; fi
}

# retry <tries> <sleep-seconds> <command...>
retry() {
  local n=$1 s=$2 i; shift 2
  for ((i = 1; i <= n; i++)); do "$@" && return 0; ((i < n)) && sleep "$s"; done
  return 1
}

confirm() {   # confirm <question>; skipped with -y
  [[ ${ASSUME_YES:-0} -eq 1 ]] && return 0
  local a; read -r -p "$1 [y/N] " a
  [[ $a =~ ^[Yy]([Ee][Ss])?$ ]] || die "aborted by the user"
}

# ---- Node inventory -------------------------------------------------------------
# NODES entries are "name ip role". NODE_FILTER (from --nodes) is a comma list
# of names or IPs; empty means every node of the requested roles.
node_field() { local n=$1 f=$2; awk -v f="$f" '{print $f}' <<<"$n"; }

first_master() {   # prints the "name ip role" entry of the init node
  local n
  for n in "${NODES[@]}"; do [[ $(node_field "$n" 3) == master ]] && { printf '%s\n' "$n"; return 0; }; done
  die "no master in NODES (cluster.env)"
}

# select_nodes <all|master|worker|joining-masters> : prints matching entries, one per line
select_nodes() {
  local want=$1 n name ip role fm
  fm=$(node_field "$(first_master)" 1)
  for n in "${NODES[@]}"; do
    read -r name ip role <<<"$n"
    case $want in
      all) ;;
      master|worker) [[ $role == "$want" ]] || continue ;;
      joining-masters) [[ $role == master && $name != "$fm" ]] || continue ;;
      *) die "select_nodes: unknown role $want" ;;
    esac
    if [[ -n ${NODE_FILTER:-} ]]; then
      [[ ",${NODE_FILTER}," == *",${name},"* || ",${NODE_FILTER}," == *",${ip},"* ]] || continue
    fi
    printf '%s\n' "$n"
  done
}

# Fail if --nodes names something that is not in the inventory
validate_node_filter() {
  [[ -n ${NODE_FILTER:-} ]] || return 0
  local x n found
  IFS=, read -ra _sel <<<"$NODE_FILTER"
  for x in "${_sel[@]}"; do
    found=0
    for n in "${NODES[@]}"; do
      [[ $(node_field "$n" 1) == "$x" || $(node_field "$n" 2) == "$x" ]] && found=1
    done
    ((found)) || die "--nodes: '$x' is not in NODES (cluster.env)"
  done
}

hosts_block() {   # the /etc/hosts lines for every node
  local n name ip _r
  for n in "${NODES[@]}"; do read -r name ip _r <<<"$n"; printf '%s %s\n' "$ip" "$name"; done
}

# ---- Execution on nodes -------------------------------------------------------------
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes
          -o ServerAliveInterval=30 -o LogLevel=ERROR)
[[ -f ${SSH_KEY:-} ]] && SSH_OPTS+=(-i "$SSH_KEY")

rssh() { local ip=$1; shift; ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" "$@"; }
is_local_ip() { ip -o -4 addr show 2>/dev/null | awk '{split($4, a, "/"); print a[1]}' | grep -qxF "$1"; }

# run_root <ip> : runs the bash script read on stdin as root on the node
run_root() {
  local ip=$1
  if is_local_ip "$ip"; then sudo -n bash -s; else rssh "$ip" "sudo -n bash -s"; fi
}
# run_cmd <ip> <command string> : runs a command as SSH_USER on the node
run_cmd() {
  local ip=$1; shift
  if is_local_ip "$ip"; then bash -c "$*"; else rssh "$ip" "$*"; fi
}

# Variables copied into every remote script
REMOTE_VARS=(K8S_VERSION K8S_PKG_VERSION RUNTIME CRIO_VERSION CONTAINERD_PKG_VERSION
             POD_CIDR SERVICE_CIDR NODE_SUBNET CP_ENDPOINT ETCD_TOOLS_VERSION SSH_USER
             FORCE HOSTS_BLOCK)

# remote_script <function> [args...] : prints a self-contained script that
# defines the r_* helpers (lib/remote.sh) and calls <function> with the args
remote_script() {
  local fn=$1 v; shift
  printf 'set -Eeuo pipefail\nshopt -s inherit_errexit\n'
  for v in "${REMOTE_VARS[@]}"; do printf '%s=%q\n' "$v" "${!v-}"; done
  # shellcheck disable=SC2046
  declare -f $(compgen -A function r_) "$fn"
  # report the failed command, not the "return 1" of a check that already logged why
  printf 'trap '\''case $BASH_COMMAND in return*) ;; *) r_log "FAILED line $LINENO: $BASH_COMMAND" ;; esac'\'' ERR\n'
  printf '%s' "$fn"; printf ' %q' "$@"; printf '\n'
}

# on_nodes <log-tag> <remote-function> <node entries...>
# Runs the function as root on every node in parallel, one log per node.
# Returns 1 if at least one node failed.
on_nodes() {
  local tag=$1 fn=$2; shift 2
  local n name ip role log failed=0
  local -A pids=()
  mkdir -p "$LOG_DIR"; chmod 700 "$LOG_DIR"
  for n in "$@"; do
    read -r name ip role <<<"$n"
    log="${LOG_DIR}/${tag}-${name}.log"
    info "${name} (${ip}): running, log ${log}"
    remote_script "$fn" "$name" "$ip" "$role" | run_root "$ip" >"$log" 2>&1 &
    pids[$name]=$!
  done
  for n in "$@"; do
    read -r name ip role <<<"$n"
    log="${LOG_DIR}/${tag}-${name}.log"
    if wait "${pids[$name]}"; then
      ok "${name}: $(tail -n 1 "$log")"
    else
      fail "${name} failed. Last lines of ${log}:"
      tail -n 20 "$log" | sed 's/^/    /' >&2
      failed=1
    fi
  done
  return "$failed"
}

# check_on_nodes <remote-check-function> <node entries...>
# Runs a read-only remote check on each node, one after the other. The remote
# function prints "OK msg", "WARN msg" or "KO msg" lines.
check_on_nodes() {
  local fn=$1; shift
  local n name ip role line out
  for n in "$@"; do
    read -r name ip role <<<"$n"
    printf '%s%s (%s)%s\n' "$C_C" "$name" "$ip" "$C_0"
    if ! out=$(remote_script "$fn" "$name" "$ip" "$role" | run_root "$ip" 2>&1); then
      [[ -n $out ]] || out="KO cannot run the check (SSH or sudo): run phase 0"
    fi
    while IFS= read -r line; do
      case $line in
        OK\ *)   chk_ok "${line#OK }" ;;
        WARN\ *) chk_warn "${line#WARN }" ;;
        KO\ *)   chk_ko "${line#KO }" ;;
        "") ;;
        *)       dim "         $line" ;;
      esac
    done <<<"$out"
  done
}

# ---- Admin node, sudo, cluster access ------------------------------------------------
require_admin_node() {
  local fm_ip; fm_ip=$(node_field "$(first_master)" 2)
  [[ $EUID -ne 0 ]] || die "run setup.sh as ${SSH_USER}, not as root or with sudo"
  is_local_ip "$fm_ip" || die "run setup.sh on the first master ($(node_field "$(first_master)" 1), ${fm_ip})"
}
require_sudo() {
  sudo -n true 2>/dev/null || die "passwordless sudo is not set up on this node: run './setup.sh phase0' first"
}

export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
cluster_up() { kubectl get --raw=/readyz >/dev/null 2>&1; }
require_cluster() {
  [[ -f $KUBECONFIG ]] || die "no kubeconfig at ${KUBECONFIG}: run phase 4 first"
  cluster_up || die "the API server does not answer (kubectl get --raw=/readyz)"
}

# fetch <url> <file> : downloads once into CACHE_DIR, keeps the cached copy afterwards
fetch() {
  local url=$1 out=$2
  mkdir -p "$(dirname "$out")"
  if [[ ! -s $out ]]; then
    curl -fsSL --retry 5 --retry-delay 3 -o "${out}.part" "$url" || die "download failed: $url"
    mv "${out}.part" "$out"
  fi
}

# ---- Helm ------------------------------------------------------------------------------
ensure_helm() {
  if command -v helm >/dev/null && [[ $(helm version --template '{{.Version}}' 2>/dev/null) == "$HELM_VERSION" ]]; then
    return 0
  fi
  if command -v helm >/dev/null; then
    info "helm $(helm version --template '{{.Version}}' 2>/dev/null) found, wanted ${HELM_VERSION}: keeping it"
    return 0
  fi
  local arch tgz; arch=$(dpkg --print-architecture)
  tgz="${CACHE_DIR}/helm-${HELM_VERSION}-linux-${arch}.tar.gz"
  info "installing helm ${HELM_VERSION} into /usr/local/bin"
  fetch "https://get.helm.sh/helm-${HELM_VERSION}-linux-${arch}.tar.gz" "$tgz"
  fetch "https://get.helm.sh/helm-${HELM_VERSION}-linux-${arch}.tar.gz.sha256sum" "${tgz}.sha256sum"
  (cd "$(dirname "$tgz")" && awk -v f="$(basename "$tgz")" '{print $1"  "f}' "${tgz}.sha256sum" | sha256sum -c --quiet) \
    || die "helm checksum mismatch: delete ${tgz}* and retry"
  local tmp; tmp=$(mktemp -d)
  tar -xzf "$tgz" -C "$tmp"
  sudo -n install -m 755 "${tmp}/linux-${arch}/helm" /usr/local/bin/helm
  rm -rf "$tmp"
  ok "helm $(helm version --template '{{.Version}}')"
}

# helm_release_is <release> <namespace> <chart>-<version> : true if that chart
# version is the deployed revision of the release
helm_release_is() {
  local out
  out=$(helm list -n "$2" --filter "^${1}\$" --deployed -o json 2>/dev/null) || return 1
  [[ $out == *"\"chart\":\"${3}\""* ]]
}

# node_cri_socket <ip> : CRI socket of the single runtime active on the node
node_cri_socket() {
  local rt
  rt=$(remote_script r_runtime | run_root "$1" 2>/dev/null) || return 1
  r_socket_of "$rt"
}

# wait_cni_ready <node> : the calico-node Pod of a new node is Ready (Ready nodes
# can still have their DaemonSet Pods starting)
wait_cni_ready() {
  retry 30 5 kubectl -n kube-system wait --for=condition=Ready pod -l k8s-app=calico-node \
    --field-selector "spec.nodeName=$1" --timeout=10s >/dev/null 2>&1 \
    || warn "calico-node on $1 not Ready yet (kubectl -n kube-system get pods -o wide | grep $1)"
}

# wait_nodes_ready <timeout-seconds> <node names...>
wait_nodes_ready() {
  local t=$1; shift
  local n
  for n in "$@"; do
    kubectl wait --for=condition=Ready "node/${n}" --timeout="${t}s" >/dev/null \
      || die "node ${n} is not Ready after ${t}s (kubectl describe node ${n})"
  done
}
