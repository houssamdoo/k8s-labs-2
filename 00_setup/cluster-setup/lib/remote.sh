# shellcheck shell=bash
# =============================================================================
# lib/remote.sh: r_* helpers that run as root ON THE NODES
#
# They are never called on the admin node directly: remote_script() (common.sh)
# copies them with "declare -f" into the script sent to each node, so every
# function here must be self-contained (no reference to admin-side helpers).
# =============================================================================

r_log()  { printf '[%s] %s\n' "$(hostname)" "$*"; }
# read-only check output, parsed by check_on_nodes()
r_ok()   { printf 'OK %s\n' "$*"; }
r_warn() { printf 'WARN %s\n' "$*"; }
r_ko()   { printf 'KO %s\n' "$*"; }

r_apt() {
  DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
    apt-get -y -q -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold "$@"
}
r_pkg_installed() { [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) == installed ]]; }
r_pkg_version()   { dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true; }
r_pkg_held()      { apt-mark showhold 2>/dev/null | grep -qx "$1"; }

# r_write_if_changed <file> [mode] < content : returns 0 if the file was (re)written
r_write_if_changed() {
  local f=$1 mode=${2:-644} tmp
  tmp=$(mktemp)
  cat >"$tmp"
  if [[ -f $f ]] && cmp -s "$tmp" "$f"; then rm -f "$tmp"; return 1; fi
  install -D -m "$mode" "$tmp" "$f"
  rm -f "$tmp"
  return 0
}

# r_repo <name> <key-url> <"url suite"> : one-line apt source signed by its own
# keyring (/etc/apt/keyrings/<name>-apt-keyring.gpg, sources.list.d/<name>.list).
# Returns 0 if the source changed (apt-get update needed).
r_repo() {
  local name=$1 url=$2 src=$3
  local key="/etc/apt/keyrings/${name}-apt-keyring.gpg" list="/etc/apt/sources.list.d/${name}.list"
  local want="deb [signed-by=${key}] ${src}"
  install -d -m 755 /etc/apt/keyrings
  if [[ -s $key && -f $list && $(cat "$list") == "$want" ]]; then return 1; fi
  curl -fsSL --retry 5 --retry-delay 3 "$url" | gpg --dearmor --yes -o "$key"
  chmod 644 "$key"
  printf '%s\n' "$want" >"$list"
  chmod 644 "$list"
  return 0
}

r_repo_kubernetes() {
  r_repo kubernetes "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/Release.key" \
    "https://pkgs.k8s.io/core:/stable:/${K8S_VERSION}/deb/ /"
}
r_repo_crio() {
  r_repo cri-o "https://download.opensuse.org/repositories/isv:/cri-o:/stable:/${CRIO_VERSION}/deb/Release.key" \
    "https://download.opensuse.org/repositories/isv:/cri-o:/stable:/${CRIO_VERSION}/deb/ /"
}
# Docker repo (for containerd.io): reuse any existing download.docker.com source,
# otherwise create it the way docs.docker.com does. Returns 0 if it was created.
r_repo_docker() {
  if grep -rqs 'download.docker.com/linux/ubuntu' /etc/apt/sources.list.d/; then return 1; fi
  local codename
  codename=$(. /etc/os-release && printf '%s' "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
  install -d -m 755 /etc/apt/keyrings
  curl -fsSL --retry 5 --retry-delay 3 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod 644 /etc/apt/keyrings/docker.asc
  cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${codename}
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  return 0
}

# ---- Container runtime detection ----------------------------------------------------
r_socket_of() {
  case $1 in
    crio)       printf 'unix:///var/run/crio/crio.sock' ;;
    containerd) printf 'unix:///run/containerd/containerd.sock' ;;
    *) return 1 ;;
  esac
}
# runtimes whose package is installed: "", "crio", "containerd" or "crio containerd"
r_runtimes_installed() {
  local out=()
  r_pkg_installed cri-o && out+=(crio)
  { r_pkg_installed containerd.io || r_pkg_installed containerd; } && out+=(containerd)
  printf '%s' "${out[*]}"
}
# runtimes whose CRI socket is listening
r_runtimes_active() {
  local out=()
  [[ -S /var/run/crio/crio.sock ]] && out+=(crio)
  [[ -S /run/containerd/containerd.sock ]] && out+=(containerd)
  printf '%s' "${out[*]}"
}
# the single active runtime, or an error if there is none or more than one
r_runtime() {
  local a; a=$(r_runtimes_active)
  case $a in
    crio|containerd) printf '%s' "$a" ;;
    "") r_log "no container runtime socket found: run phase 2" >&2; return 1 ;;
    *)  r_log "two runtimes are active (${a}): reset the node or stop one" >&2; return 1 ;;
  esac
}

r_kubeadm_pause() {   # pause image expected by the installed kubeadm
  command -v kubeadm >/dev/null || return 0
  kubeadm config images list --kubernetes-version "$(kubeadm version -o short)" 2>/dev/null | grep '/pause:' || true
}

# Build /etc/containerd/config.toml from "containerd config default":
# SystemdCgroup = true, CRI plugin enabled, sandbox (pause) image = kubeadm's.
# Restarts containerd only if the file changed.
r_containerd_config() {
  local tmp pause=''
  tmp=$(mktemp)
  containerd config default >"$tmp"
  sed -i -E 's/^([[:space:]]*SystemdCgroup[[:space:]]*=[[:space:]]*)false/\1true/' "$tmp"
  pause=$(r_kubeadm_pause)
  if [[ -n $pause ]]; then
    # containerd 2.x: sandbox = '...'   containerd 1.x: sandbox_image = "..."
    sed -i -E "s#^([[:space:]]*sandbox(_image)?[[:space:]]*=[[:space:]]*)['\"][^'\"]*['\"]#\1'${pause}'#" "$tmp"
  fi
  if ! grep -qE '^[[:space:]]*SystemdCgroup[[:space:]]*=[[:space:]]*true' "$tmp"; then
    r_log "SystemdCgroup = true could not be set in the generated config"; rm -f "$tmp"; return 1
  fi
  if grep -E '^[[:space:]]*disabled_plugins' "$tmp" | grep 'cri' >/dev/null; then
    r_log "the CRI plugin is disabled in the generated config"; rm -f "$tmp"; return 1
  fi
  if [[ -n $pause ]] && ! grep -qF "'${pause}'" "$tmp"; then
    r_log "could not set the sandbox image to ${pause}"; rm -f "$tmp"; return 1
  fi
  if [[ -f /etc/containerd/config.toml && ! -f /etc/containerd/config.toml.orig ]]; then
    cp -a /etc/containerd/config.toml /etc/containerd/config.toml.orig
  fi
  if r_write_if_changed /etc/containerd/config.toml 644 <"$tmp"; then
    r_log "/etc/containerd/config.toml written (SystemdCgroup = true${pause:+, sandbox ${pause}}), restarting containerd"
    systemctl restart containerd
  fi
  rm -f "$tmp"
}

r_joined() { [[ -f /etc/kubernetes/kubelet.conf ]]; }
