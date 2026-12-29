# shellcheck shell=bash
# Phase 12: Traefik ingress controller
phase_register 12 traefik "Traefik ingress controller (IngressClass traefik, MetalLB IP)" "cluster" optional ENABLE_TRAEFIK
PHASE_VARS["12"]="TRAEFIK_CHART_VERSION TRAEFIK_LB_IP METALLB_POOL ENABLE_TRAEFIK"

p12_help() {
  cat <<'EOF'
What it does (from the first master)
  12.1 Checks that TRAEFIK_LB_IP (${TRAEFIK_LB_IP}) is inside METALLB_POOL.
  12.2 helm upgrade --install traefik traefik/traefik --version ${TRAEFIK_CHART_VERSION}
         namespace traefik, values written to ~/cluster-setup-cache/traefik-values.yaml:
         2 replicas spread over the nodes (topologySpreadConstraints, one per
         worker), PodDisruptionBudget maxUnavailable 1, requests 100m/128Mi,
         limit 256Mi, providers Ingress + IngressRoute (CRD),
         IngressClass "traefik" (not the default class),
         Service LoadBalancer ${TRAEFIK_LB_IP} (annotation metallb.io/loadBalancerIPs),
         externalTrafficPolicy Local (client source IP kept).
       Skipped when that chart version is already the deployed revision.

Options
  --force   helm upgrade even at the same chart version (e.g. after changing the values)
  --check   read-only: release, Pods, LoadBalancer IP, HTTP answer, IngressClass

Verify by hand
  kubectl -n traefik get pods,svc -o wide
  curl -i http://10.10.10.249/      # 404 from Traefik = up, no route yet
EOF
}

ip2int() { local a b c d; IFS=. read -r a b c d <<<"$1"; printf '%d' $(((a << 24) + (b << 16) + (c << 8) + d)); }

p12_values() {
  cat <<EOF
deployment:
  replicas: 2
ingressClass:
  enabled: true
  isDefaultClass: false
podDisruptionBudget:
  enabled: true
  maxUnavailable: 1
providers:
  kubernetesCRD:
    enabled: true
  kubernetesIngress:
    enabled: true
resources:
  requests:
    cpu: 100m
    memory: 128Mi
  limits:
    memory: 256Mi
service:
  annotations:
    metallb.io/loadBalancerIPs: ${TRAEFIK_LB_IP}
  spec:
    externalTrafficPolicy: Local
    type: LoadBalancer
topologySpreadConstraints:
- labelSelector:
    matchLabels:
      app.kubernetes.io/name: traefik
  maxSkew: 1
  nodeTaintsPolicy: Honor
  topologyKey: kubernetes.io/hostname
  whenUnsatisfiable: DoNotSchedule
EOF
}

p12_run() {
  require_admin_node; require_sudo; require_cluster
  step "12.1 LoadBalancer IP ${TRAEFIK_LB_IP}"
  local lo hi ip
  lo=$(ip2int "${METALLB_POOL%-*}"); hi=$(ip2int "${METALLB_POOL#*-}"); ip=$(ip2int "$TRAEFIK_LB_IP")
  ((ip >= lo && ip <= hi)) || die "TRAEFIK_LB_IP ${TRAEFIK_LB_IP} is outside METALLB_POOL ${METALLB_POOL}"
  kubectl get ipaddresspool -n metallb-system lab-pool >/dev/null 2>&1 || die "MetalLB pool missing: run phase 8 first"
  ok "inside ${METALLB_POOL}"
  step "12.2 Helm chart traefik ${TRAEFIK_CHART_VERSION}"
  ensure_helm
  local f="${CACHE_DIR}/traefik-values.yaml"
  mkdir -p "$CACHE_DIR"; p12_values >"$f"
  if helm_release_is traefik traefik "traefik-${TRAEFIK_CHART_VERSION}" && [[ ${FORCE:-0} -ne 1 ]]; then
    ok "release traefik already at chart ${TRAEFIK_CHART_VERSION}: not upgraded (--force to redo)"
  else
    helm repo add traefik https://traefik.github.io/charts --force-update >/dev/null
    helm repo update traefik >/dev/null
    helm upgrade --install traefik traefik/traefik --version "$TRAEFIK_CHART_VERSION" \
      -n traefik --create-namespace -f "$f" --wait --timeout 10m >/dev/null
    ok "traefik ${TRAEFIK_CHART_VERSION} deployed (values ${f})"
  fi
  local got=""
  for _ in $(seq 30); do
    got=$(kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
    [[ -n $got ]] && break; sleep 2
  done
  [[ $got == "$TRAEFIK_LB_IP" ]] || die "Service traefik has IP '${got}', expected ${TRAEFIK_LB_IP} (kubectl -n traefik describe svc traefik)"
  retry 15 2 curl -s -o /dev/null --max-time 5 "http://${got}/" || die "Traefik does not answer on http://${got}/"
  kubectl -n traefik get pods -o wide
  ok "Traefik on http://${got}/ (IngressClass traefik)"
}

p12_check() {
  require_cluster
  local chart a ip code
  chart=$(helm list -n traefik --filter '^traefik$' -o json 2>/dev/null | grep -o '"chart":"[^"]*"' | cut -d'"' -f4 || true)
  [[ -n $chart ]] && chk_ok "helm release traefik (${chart})" || { chk_ko "helm release traefik missing"; chk_summary "phase 12"; return; }
  [[ $chart == "traefik-${TRAEFIK_CHART_VERSION}" ]] || chk_warn "chart ${chart}, cluster.env says ${TRAEFIK_CHART_VERSION}"
  a=$(kubectl -n traefik get deploy traefik -o jsonpath='{.status.availableReplicas}/{.spec.replicas}' 2>/dev/null || true)
  [[ ${a%/*} -ge 1 && ${a%/*} == "${a#*/}" ]] && chk_ok "traefik ${a} available" || chk_ko "traefik ${a:-?} available"
  ip=$(kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  [[ $ip == "$TRAEFIK_LB_IP" ]] && chk_ok "LoadBalancer IP ${ip}" || chk_ko "LoadBalancer IP '${ip:-none}', expected ${TRAEFIK_LB_IP}"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${ip:-$TRAEFIK_LB_IP}/" 2>/dev/null || true)
  [[ $code =~ ^[1-5][0-9][0-9]$ ]] && chk_ok "http://${ip:-$TRAEFIK_LB_IP}/ answers (HTTP ${code})" || chk_ko "no HTTP answer from ${ip:-$TRAEFIK_LB_IP}"
  kubectl get ingressclass traefik >/dev/null 2>&1 && chk_ok "IngressClass traefik" || chk_ko "IngressClass traefik missing"
  chk_summary "phase 12"
}
