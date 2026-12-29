#!/usr/bin/env bash
# =============================================================================
# setup.sh: build a kubeadm HA cluster one phase at a time
#   kubeadm + CRI-O or containerd + Calico + MetalLB + metrics-server
#   + optional Headlamp, NFS CSI, Traefik, admin tools
#
# Run it on the first master, as the normal user (not root):
#   ./setup.sh help            overview, commands, options
#   ./setup.sh list            the phases
#   ./setup.sh phase1          run one phase        (also: 1, 01, os-prep)
#   ./setup.sh help phase2     what a phase does
#   ./setup.sh check           read-only state of every phase
#   ./setup.sh all             every phase in order
# Settings: cluster.env. See README.md.
# =============================================================================
set -Eeuo pipefail
shopt -s inherit_errexit   # $(...) stops on errors too

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROG=./$(basename "$0")
for _a in "$@"; do [[ $_a == --no-color ]] && export NO_COLOR=1; done

# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/remote.sh
source "${SCRIPT_DIR}/lib/remote.sh"

on_err() {   # ERR trap: report the failed command; a closed pipe (| head) is not an error
  local rc=$? line=$1
  ((rc == 141)) && exit 141
  fail "line ${line}: \"${BASH_COMMAND}\" failed (exit ${rc})"
}
ERR_TRAP='on_err "$LINENO"'
trap "$ERR_TRAP" ERR

# ---- Phase registry ---------------------------------------------------------------
declare -a PHASE_IDS=()
declare -A PHASE_NAME=() PHASE_TITLE=() PHASE_SCOPE=() PHASE_KIND=() PHASE_ENABLE=() PHASE_VARS=()
phase_register() {   # phase_register <id> <name> <title> <targets> <core|optional> [ENABLE_VAR]
  PHASE_IDS+=("$1"); PHASE_NAME[$1]=$2; PHASE_TITLE[$1]=$3; PHASE_SCOPE[$1]=$4
  PHASE_KIND[$1]=$5; PHASE_ENABLE[$1]=${6:-}
}

usage() {
  cat <<EOF
${C_C}setup.sh${C_0}: build a kubeadm HA cluster one phase at a time.
Run it on the first master as ${SSH_USER:-the normal user} (not root, not sudo).

${C_C}Commands${C_0}
  ${PROG} help                  this help
  ${PROG} help <phase>          what a phase does, its options and how to verify it
  ${PROG} list                  phases, targets, optional phases enabled or not
  ${PROG} <phase> [options]     run one phase. <phase> = 2, 02, phase2 or runtime
  ${PROG} <phase> --check       read-only check of one phase
  ${PROG} check [<phase>...]    read-only check of several phases (default: all)
  ${PROG} all [options]         every phase in order (asks once, then runs)
  ${PROG} reset --nodes LIST    drain, reset (reset-cluster.sh) and delete some nodes
  ${PROG} reset --all           reset every node: workers, masters, first master last

${C_C}Phases${C_0}
$(list_phases)

${C_C}Options${C_0}
  -y, --yes            no confirmation prompt
  --nodes LIST         node phases only on these nodes (names or IPs, comma list)
  --runtime R          crio | containerd, overrides RUNTIME (phase 2)
  --force              see the help of phases 2, 6, 7, 10, 11, 12
  --check              read-only mode of the phase
  --from N / --to N    "all": start / stop at phase N
  --skip N[,M]         "all": skip phases
  --keep               phase 14: keep the smoke-test namespace
  --rotate-token       phase 10: write a new Headlamp token
  --config FILE        another settings file (default: cluster.env next to setup.sh)
  --reboot             reset: reboot the nodes at the end
  --keep-swap-off      reset: leave swap disabled
  --no-color           plain output

${C_C}Examples${C_0}
  ${PROG} phase0                                  # SSH key + sudo + node checks
  ${PROG} phase1 && ${PROG} phase2 && ${PROG} phase3
  ${PROG} phase2 --runtime containerd             # containerd instead of CRI-O
  ${PROG} all -y                                  # whole cluster, no question
  ${PROG} all --from 8                            # resume after a failure in phase 8
  ${PROG} reset --nodes k8s-worker-02 -y          # take one worker out
  ${PROG} phase1 --nodes k8s-worker-02 && ${PROG} phase2 --nodes k8s-worker-02 --runtime containerd \\
    && ${PROG} phase3 --nodes k8s-worker-02 && ${PROG} phase7 --nodes k8s-worker-02

Logs: ${LOG_DIR:-~/cluster-setup-logs} (one file per phase and node). Settings: ${CONFIG:-cluster.env}
EOF
}

list_phases() {
  local id state
  for id in "${PHASE_IDS[@]}"; do
    state="core"
    if [[ ${PHASE_KIND[$id]} == optional ]]; then
      if [[ ${!PHASE_ENABLE[$id]:-1} == 1 ]]; then state="optional, on"; else state="optional, off"; fi
    fi
    printf '  %s%2d%s  %-15s %-14s %-17s %s\n' "$C_G" "$((10#$id))" "$C_0" "${PHASE_NAME[$id]}" \
      "[${state}]" "${PHASE_SCOPE[$id]}" "${PHASE_TITLE[$id]}"
  done
}

resolve_phase() {   # prints the 2-digit id of a phase given as 2, 02, phase2, p2 or its name
  local a=${1,,} id
  a=${a#phase}; a=${a#p}
  if [[ $a =~ ^[0-9]+$ ]]; then
    printf -v id '%02d' "$((10#$a))"
    [[ -n ${PHASE_NAME[$id]:-} ]] && { printf '%s' "$id"; return 0; }
  fi
  for id in "${PHASE_IDS[@]}"; do [[ ${PHASE_NAME[$id]} == "${1,,}" ]] && { printf '%s' "$id"; return 0; }; done
  return 1
}

phase_help() {
  local id=$1 n=$((10#$1))
  printf '%sPhase %d: %s%s  %s\n' "$C_C" "$n" "${PHASE_NAME[$id]}" "$C_0" "${PHASE_TITLE[$id]}"
  printf 'Targets: %s   Kind: %s%s\n' "${PHASE_SCOPE[$id]}" "${PHASE_KIND[$id]}" \
    "${PHASE_ENABLE[$id]:+ (${PHASE_ENABLE[$id]}=${!PHASE_ENABLE[$id]:-1} in cluster.env)}"
  printf 'Run:     %s phase%d [options]\nCheck:   %s phase%d --check\n\n' "$PROG" "$n" "$PROG" "$n"
  "p${id}_help"
  if [[ -n ${PHASE_VARS[$id]:-} ]]; then
    printf '\nCurrent settings (%s, or the environment)\n' "${CONFIG##*/}"
    local v
    for v in ${PHASE_VARS[$id]}; do printf '  %-24s %s\n' "$v" "${!v:-<empty>}"; done
  fi
}

phase_banner() {
  local id=$1
  printf '\n%s######## Phase %d/%d: %s ########%s\n%s%s (targets: %s)%s\n' "$C_C" "$((10#$id))" \
    "$((10#${PHASE_IDS[-1]}))" "${PHASE_NAME[$id]}" "$C_0" "$C_D" "${PHASE_TITLE[$id]}" "${PHASE_SCOPE[$id]}" "$C_0"
}

run_phase() {   # run_phase <id> : one phase in a subshell; exits the script if it fails
  # Never call it on the left of || or inside "if": bash would then ignore
  # "set -e" in the whole phase, and a failed step would not stop it.
  local id=$1 t0=$SECONDS rc
  phase_banner "$id"
  set +e; trap - ERR
  ( set -e; trap "$ERR_TRAP" ERR; "p${id}_run" )
  rc=$?
  trap "$ERR_TRAP" ERR; set -e
  if ((rc == 0)); then
    ok "phase $((10#$id)) (${PHASE_NAME[$id]}) done in $((SECONDS - t0))s"
    return 0
  fi
  fail "phase $((10#$id)) (${PHASE_NAME[$id]}) failed after $((SECONDS - t0))s"
  [[ ${IN_ALL:-0} -eq 1 ]] && fail "fix the cause, then resume with: ${PROG} all --from $((10#$id))"
  exit "$rc"
}

check_phase() {   # check_phase <id> : read-only check in a subshell
  local id=$1
  printf '\n%s---- check phase %d: %s ----%s\n' "$C_C" "$((10#$id))" "${PHASE_NAME[$id]}" "$C_0"
  ( CHECK_KO=0 CHECK_WARN=0; "p${id}_check" )
}

start_transcript() {   # copy of the whole output in LOG_DIR/setup-<date>-<what>.log
  mkdir -p "$LOG_DIR"; chmod 700 "$LOG_DIR"
  RUN_LOG="${LOG_DIR}/setup-$(date +%Y%m%d-%H%M%S)-$1.log"
  exec > >(tee -a "$RUN_LOG") 2>&1
  info "transcript: ${RUN_LOG}"
}

# ---- reset ------------------------------------------------------------------------------
cmd_reset() {
  require_admin_node; require_sudo
  local rs="${SCRIPT_DIR}/reset-cluster.sh" fm n name ip role
  [[ -f $rs ]] || die "missing ${rs}"
  local fwd=(-y)
  [[ $RESET_REBOOT -eq 1 ]] && fwd+=(--reboot) || fwd+=(--no-reboot)
  [[ $KEEP_SWAP_OFF -eq 1 ]] && fwd+=(--keep-swap-off)
  fm=$(node_field "$(first_master)" 1)
  local -a targets=()
  if [[ $RESET_ALL -eq 1 ]]; then
    [[ -z $NODE_FILTER ]] || die "reset: --all and --nodes are exclusive"
    mapfile -t targets < <(select_nodes worker; select_nodes joining-masters; select_nodes all | awk -v f="$fm" '$1==f')
    warn "This WIPES Kubernetes, the runtime, Calico, Helm and every workload from ALL ${#targets[@]} nodes."
    if [[ $ASSUME_YES -ne 1 ]]; then
      local a; read -r -p "Type 'reset all' to continue: " a; [[ $a == "reset all" ]] || die "aborted"
    fi
  else
    [[ -n $NODE_FILTER ]] || die "reset: give --nodes LIST or --all"
    mapfile -t targets < <(select_nodes all)
    for n in "${targets[@]}"; do
      [[ $(node_field "$n" 1) != "$fm" ]] || die "reset: the first master ${fm} only goes with --all (it holds the cluster)"
    done
    warn "Drain, reset and delete: $(printf '%s ' "${targets[@]}" | awk '{for (i=1;i<=NF;i+=3) printf "%s ", $i}')"
    confirm "Continue?"
  fi
  local up=0; cluster_up && up=1
  for n in "${targets[@]}"; do
    read -r name ip role <<<"$n"
    step "reset ${name} (${ip})"
    if [[ $RESET_ALL -ne 1 && $up -eq 1 ]] && kubectl get node "$name" >/dev/null 2>&1; then
      info "drain ${name}"
      kubectl drain "$name" --ignore-daemonsets --delete-emptydir-data --force --timeout=300s >/dev/null \
        || warn "drain did not finish, continuing"
    fi
    if is_local_ip "$ip"; then
      sudo -n bash "$rs" "${fwd[@]}" </dev/null || warn "${name}: reset returned an error"
    else
      rssh "$ip" "cat > /tmp/cluster-setup-reset.sh" <"$rs"
      rssh "$ip" "sudo -n bash /tmp/cluster-setup-reset.sh ${fwd[*]} </dev/null; rc=\$?; rm -f /tmp/cluster-setup-reset.sh; exit \$rc" \
        || warn "${name}: reset returned an error (or the reboot closed the session)"
    fi
    if [[ $RESET_ALL -ne 1 && $up -eq 1 ]]; then
      kubectl delete node "$name" --ignore-not-found >/dev/null && ok "Node object ${name} deleted"
    fi
  done
  ok "reset done. Rebuild: ${PROG} all  (or phase by phase, with --nodes for single nodes)"
}

# ---- Arguments ------------------------------------------------------------------------------
CONFIG="${SCRIPT_DIR}/cluster.env"
ASSUME_YES=0 FORCE=0 NODE_FILTER="" KEEP=0 ROTATE_TOKEN=0 CHECK_ONLY=0 WANT_HELP=0
FROM="" TO="" SKIP="" RUNTIME_OPT="" RESET_ALL=0 RESET_REBOOT=0 KEEP_SWAP_OFF=0
ARGS=()
need_val() { [[ $# -ge 2 && -n $2 && $2 != -* ]] || die "option $1 needs a value"; }
while (($#)); do
  case $1 in
    -h|--help)       WANT_HELP=1 ;;
    -y|--yes)        ASSUME_YES=1 ;;
    --config)        need_val "$@"; CONFIG=$2; shift ;;
    --nodes)         need_val "$@"; NODE_FILTER=$2; shift ;;
    --runtime)       need_val "$@"; RUNTIME_OPT=$2; shift ;;
    --from)          need_val "$@"; FROM=$2; shift ;;
    --to)            need_val "$@"; TO=$2; shift ;;
    --skip)          need_val "$@"; SKIP=$2; shift ;;
    --force)         FORCE=1 ;;
    --check)         CHECK_ONLY=1 ;;
    --keep)          KEEP=1 ;;
    --rotate-token)  ROTATE_TOKEN=1 ;;
    --all)           RESET_ALL=1 ;;
    --reboot)        RESET_REBOOT=1 ;;
    --keep-swap-off) KEEP_SWAP_OFF=1 ;;
    --no-color)      ;;
    -*)              die "unknown option $1 (${PROG} help)" ;;
    *)               ARGS+=("$1") ;;
  esac
  shift
done

[[ -f $CONFIG ]] || die "settings file not found: ${CONFIG}"
# shellcheck source=cluster.env
source "$CONFIG"
[[ -z $RUNTIME_OPT ]] || RUNTIME=$RUNTIME_OPT
[[ -f ${SSH_KEY:-} && " ${SSH_OPTS[*]} " != *" ${SSH_KEY} "* ]] && SSH_OPTS+=(-i "$SSH_KEY")
HOSTS_BLOCK=$(hosts_block)
export ASSUME_YES FORCE NODE_FILTER KEEP ROTATE_TOKEN

for _f in "${SCRIPT_DIR}"/phases/[0-9][0-9]-*.sh; do
  # shellcheck source=/dev/null
  source "$_f"
done
validate_node_filter

CMD=${ARGS[0]:-help}
case ${CMD,,} in
  help)
    if ((${#ARGS[@]} > 1)); then
      id=$(resolve_phase "${ARGS[1]}") || die "unknown phase '${ARGS[1]}' (${PROG} list)"
      phase_help "$id"
    else
      usage
    fi
    ;;
  list)
    [[ $WANT_HELP -eq 0 ]] || { usage; exit 0; }
    list_phases
    ;;
  check)
    [[ $WANT_HELP -eq 0 ]] || { usage; exit 0; }
    ids=()
    if ((${#ARGS[@]} > 1)); then
      for a in "${ARGS[@]:1}"; do id=$(resolve_phase "$a") || die "unknown phase '$a'"; ids+=("$id"); done
    else
      ids=("${PHASE_IDS[@]}")
    fi
    declare -A res=()
    for id in "${ids[@]}"; do
      if [[ ${PHASE_KIND[$id]} == optional && ${!PHASE_ENABLE[$id]:-1} != 1 && ${#ARGS[@]} -eq 1 ]]; then
        res[$id]="skipped (${PHASE_ENABLE[$id]}=0)"; continue
      fi
      if check_phase "$id"; then res[$id]=OK; else res[$id]=KO; fi
    done
    printf '\n%sSummary%s\n' "$C_C" "$C_0"
    worst=0
    for id in "${ids[@]}"; do
      case ${res[$id]} in
        OK) printf '  %s[ OK ]%s %2d %s\n' "$C_G" "$C_0" "$((10#$id))" "${PHASE_NAME[$id]}" ;;
        KO) printf '  %s[ KO ]%s %2d %s\n' "$C_R" "$C_0" "$((10#$id))" "${PHASE_NAME[$id]}"; worst=1 ;;
        *)  printf '  %s[SKIP]%s %2d %s: %s\n' "$C_D" "$C_0" "$((10#$id))" "${PHASE_NAME[$id]}" "${res[$id]}" ;;
      esac
    done
    exit "$worst"
    ;;
  all)
    [[ $WANT_HELP -eq 0 ]] || { usage; exit 0; }
    require_admin_node
    from=0 to=$((10#${PHASE_IDS[-1]}))
    if [[ -n $FROM ]]; then id=$(resolve_phase "$FROM") || die "--from: unknown phase '${FROM}'"; from=$((10#$id)); fi
    if [[ -n $TO ]]; then id=$(resolve_phase "$TO") || die "--to: unknown phase '${TO}'"; to=$((10#$id)); fi
    plan=()
    for id in "${PHASE_IDS[@]}"; do
      n=$((10#$id))
      ((n >= from && n <= to)) || continue
      [[ ",${SKIP}," != *",${n},"* && ",${SKIP}," != *",${id},"* && ",${SKIP}," != *",${PHASE_NAME[$id]},"* ]] || continue
      [[ ${PHASE_KIND[$id]} != optional || ${!PHASE_ENABLE[$id]:-1} == 1 ]] || continue
      plan+=("$id")
    done
    ((${#plan[@]} > 0)) || die "no phase selected"
    step "Plan"
    for id in "${plan[@]}"; do printf '  %2d %-15s %s\n' "$((10#$id))" "${PHASE_NAME[$id]}" "${PHASE_TITLE[$id]}"; done
    info "runtime ${RUNTIME} | Kubernetes ${K8S_VERSION} | endpoint ${CP_ENDPOINT} | pods ${POD_CIDR} | services ${SERVICE_CIDR}"
    info "nodes: $(printf '%s ' "${NODES[@]}" | awk '{for (i=1;i<=NF;i+=3) printf "%s(%s) ", $i, $(i+2)}')"
    confirm "Run these ${#plan[@]} phases?"
    ASSUME_YES=1 IN_ALL=1
    start_transcript all
    t_all=$SECONDS
    for id in "${plan[@]}"; do
      run_phase "$id"
    done
    ok "all ${#plan[@]} phases done in $(((SECONDS - t_all) / 60))m$(((SECONDS - t_all) % 60))s"
    ;;
  reset)
    [[ $WANT_HELP -eq 0 ]] || { usage; exit 0; }
    start_transcript reset
    cmd_reset
    ;;
  *)
    id=$(resolve_phase "$CMD") || die "unknown command or phase '${CMD}' (${PROG} help)"
    if [[ $WANT_HELP -eq 1 ]]; then phase_help "$id"; exit 0; fi
    if [[ $CHECK_ONLY -eq 1 ]]; then check_phase "$id"; exit $?; fi
    start_transcript "phase${id}"
    run_phase "$id"
    ;;
esac
