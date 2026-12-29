# shellcheck shell=bash
# Phase 14: smoke test
phase_register 14 verify "Smoke test: scheduling, Pod network, DNS, NodePort, LoadBalancer, Ingress, NFS PVC" "cluster" core
PHASE_VARS["14"]="NFS_SERVER NFS_SHARE TRAEFIK_LB_IP"

SMOKE_NS=cluster-smoke-test

p14_help() {
  cat <<'EOF'
What it does (from the first master, in the namespace cluster-smoke-test)
  14.1 Every inventory node is a Ready node.
  14.2 Lists every Pod of the cluster that is not Running or Completed.
  14.3 Deployment smoke-web (httpd:2.4, one replica per worker, spread over
       the nodes), Service NodePort smoke-web, Service LoadBalancer smoke-web-lb.
  14.4 NodePort answers on every node IP (kube-proxy).
  14.5 LoadBalancer gets an IP from the MetalLB pool and answers.
  14.6 From a busybox Pod: DNS (kubernetes.default.svc.cluster.local and the
       smoke-web Service), the Service, and every smoke-web Pod IP, which
       crosses the nodes (Calico IPIP).
  14.7 kubectl top nodes (metrics-server).
  14.8 If the StorageClass nfs-csi exists: PVC smoke-pvc + Pod that writes and
       reads a file. The archive folder the NFS driver leaves on the share
       (archived-cluster-smoke-test-smoke-pvc) is removed by its exact path
       when the NFS server is this node.
  14.9 If the IngressClass traefik exists: Ingress smoke.cluster.local through
       the Traefik LoadBalancer IP.
  14.10 If Headlamp is installed: its NodePort answers.
  Then deletes the namespace (unless --keep).

  Uses images httpd:2.4 and busybox:1.37 from Docker Hub.

Options
  --keep    leave the cluster-smoke-test namespace for inspection
  --check   read-only: nodes Ready and Pods not running, creates nothing
            ("setup.sh check" runs the --check of every phase)

Verify by hand
  kubectl get nodes -o wide; kubectl get pods -A | grep -vE 'Running|Completed'
EOF
}

p14_nodes_and_pods() {
  local n name want ready rt
  want=${#NODES[@]}
  ready=$(kubectl get nodes --no-headers 2>/dev/null | awk '$2=="Ready"' | grep -c . || true)
  for n in "${NODES[@]}"; do
    name=$(node_field "$n" 1)
    rt=$(kubectl get node "$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.nodeInfo.kubeletVersion} {.status.nodeInfo.containerRuntimeVersion}' 2>/dev/null || true)
    [[ $rt == True\ * ]] && chk_ok "${name} Ready (${rt#True })" || chk_ko "${name}: ${rt:-not a node}"
  done
  [[ $ready -eq $want ]] || chk_ko "${ready}/${want} nodes Ready"
  local bad
  bad=$(kubectl get pods -A --no-headers 2>/dev/null | awk '$4 != "Running" && $4 != "Completed" {print $1"/"$2" ("$4")"}' || true)
  [[ -z $bad ]] && chk_ok "every Pod Running or Completed" || chk_warn "Pods not running: $(tr '\n' ' ' <<<"$bad")"
}

p14_archive_cleanup() {   # removes the NFS archive of the smoke PVC, by its exact path
  local dir="${NFS_SHARE}/archived-${SMOKE_NS}-smoke-pvc"
  if is_local_ip "$NFS_SERVER"; then
    if sudo -n test -d "$dir"; then sudo -n rm -rf -- "$dir"; info "removed NFS archive ${dir}"; fi
  else
    info "NFS server is ${NFS_SERVER}: remove ${dir} there if it exists"
  fi
}

p14_run() {
  require_admin_node; require_cluster
  step "14.1-14.2 Nodes and Pods"
  p14_nodes_and_pods

  step "14.3 Test workload in namespace ${SMOKE_NS}"
  local workers; workers=$(NODE_FILTER='' select_nodes worker | grep -c . || true)
  ((workers >= 1)) || workers=1
  kubectl create namespace "$SMOKE_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl -n "$SMOKE_NS" apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: smoke-web
spec:
  replicas: ${workers}
  selector:
    matchLabels: {app: smoke-web}
  template:
    metadata:
      labels: {app: smoke-web}
    spec:
      topologySpreadConstraints:
      - maxSkew: 1
        topologyKey: kubernetes.io/hostname
        whenUnsatisfiable: ScheduleAnyway
        labelSelector:
          matchLabels: {app: smoke-web}
      containers:
      - name: httpd
        image: httpd:2.4
        ports:
        - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: smoke-web
spec:
  type: NodePort
  selector: {app: smoke-web}
  ports:
  - port: 80
---
apiVersion: v1
kind: Service
metadata:
  name: smoke-web-lb
spec:
  type: LoadBalancer
  selector: {app: smoke-web}
  ports:
  - port: 80
EOF
  if kubectl -n "$SMOKE_NS" rollout status deploy/smoke-web --timeout=300s >/dev/null; then
    chk_ok "Deployment smoke-web ${workers}/${workers} ready on: $(kubectl -n "$SMOKE_NS" get pods -l app=smoke-web -o jsonpath='{.items[*].spec.nodeName}')"
  else
    chk_ko "Deployment smoke-web not ready (kubectl -n ${SMOKE_NS} describe pods)"
  fi

  step "14.4 NodePort"
  local np n name ip _r
  np=$(kubectl -n "$SMOKE_NS" get svc smoke-web -o jsonpath='{.spec.ports[0].nodePort}')
  for n in "${NODES[@]}"; do
    read -r name ip _r <<<"$n"
    if retry 10 3 curl -sf -o /dev/null --max-time 5 "http://${ip}:${np}/"; then chk_ok "NodePort http://${ip}:${np} (${name})"
    else chk_ko "NodePort http://${ip}:${np} (${name})"; fi
  done

  step "14.5 LoadBalancer"
  local lb=""
  for _ in $(seq 30); do
    lb=$(kubectl -n "$SMOKE_NS" get svc smoke-web-lb -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
    [[ -n $lb ]] && break; sleep 2
  done
  if [[ -n $lb ]] && retry 10 3 curl -sf -o /dev/null --max-time 5 "http://${lb}/"; then chk_ok "LoadBalancer http://${lb}"
  else chk_ko "LoadBalancer (IP '${lb}')"; fi

  step "14.6 DNS and Pod network from a Pod"
  local ips out
  ips=$(kubectl -n "$SMOKE_NS" get pods -l app=smoke-web -o jsonpath='{.items[*].status.podIP}')
  out=$(kubectl -n "$SMOKE_NS" run smoke-client --image=busybox:1.37 --restart=Never --rm -i --quiet --command -- sh -c "
      nslookup kubernetes.default.svc.cluster.local >/dev/null 2>&1 && echo DNS-API-OK
      nslookup smoke-web.${SMOKE_NS}.svc.cluster.local >/dev/null 2>&1 && echo DNS-SVC-OK
      wget -qO- -T 5 http://smoke-web/ 2>/dev/null | grep -q 'It works' && echo SVC-OK
      for i in ${ips}; do wget -qO- -T 5 http://\$i/ 2>/dev/null | grep -q 'It works' && echo POD-OK-\$i || echo POD-KO-\$i; done
    " 2>&1 || true)
  grep -q DNS-API-OK <<<"$out" && chk_ok "DNS kubernetes.default.svc.cluster.local" || chk_ko "DNS kubernetes.default.svc.cluster.local"
  grep -q DNS-SVC-OK <<<"$out" && chk_ok "DNS smoke-web.${SMOKE_NS}.svc.cluster.local" || chk_ko "DNS of the smoke-web Service"
  grep -q SVC-OK <<<"$out" && chk_ok "Pod -> Service smoke-web" || chk_ko "Pod -> Service smoke-web"
  local i
  for i in $ips; do
    grep -q "POD-OK-${i}" <<<"$out" && chk_ok "Pod -> Pod ${i} ($(kubectl -n "$SMOKE_NS" get pods -l app=smoke-web -o jsonpath="{.items[?(@.status.podIP==\"${i}\")].spec.nodeName}"))" \
      || chk_ko "Pod -> Pod ${i}"
  done

  step "14.7 Metrics"
  retry 5 3 kubectl top nodes >/dev/null 2>&1 && chk_ok "kubectl top nodes" || chk_ko "kubectl top nodes"

  if kubectl get sc nfs-csi >/dev/null 2>&1; then
    step "14.8 NFS PVC"
    p14_archive_cleanup
    kubectl -n "$SMOKE_NS" apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: smoke-pvc
spec:
  storageClassName: nfs-csi
  accessModes: [ReadWriteMany]
  resources:
    requests:
      storage: 100Mi
---
apiVersion: v1
kind: Pod
metadata:
  name: smoke-storage
spec:
  restartPolicy: Never
  containers:
  - name: rw
    image: busybox:1.37
    command: ["sh", "-c", "echo smoke-ok > /data/test.txt && cat /data/test.txt"]
    volumeMounts:
    - {name: data, mountPath: /data}
  volumes:
  - name: data
    persistentVolumeClaim: {claimName: smoke-pvc}
EOF
    if kubectl -n "$SMOKE_NS" wait --for=jsonpath='{.status.phase}'=Succeeded pod/smoke-storage --timeout=180s >/dev/null 2>&1 \
       && [[ $(kubectl -n "$SMOKE_NS" logs smoke-storage 2>/dev/null) == smoke-ok ]]; then
      chk_ok "PVC smoke-pvc Bound on nfs-csi, write + read OK"
    else
      chk_ko "NFS PVC test (kubectl -n ${SMOKE_NS} describe pvc smoke-pvc; describe pod smoke-storage)"
    fi
    local pv; pv=$(kubectl -n "$SMOKE_NS" get pvc smoke-pvc -o jsonpath='{.spec.volumeName}' 2>/dev/null || true)
    kubectl -n "$SMOKE_NS" delete pod smoke-storage --wait=true >/dev/null 2>&1 || true
    kubectl -n "$SMOKE_NS" delete pvc smoke-pvc --wait=true >/dev/null 2>&1 || true
    [[ -z $pv ]] || kubectl wait --for=delete "pv/${pv}" --timeout=120s >/dev/null 2>&1 || warn "PV ${pv} still there"
    p14_archive_cleanup
  fi

  if kubectl get ingressclass traefik >/dev/null 2>&1; then
    step "14.9 Ingress (Traefik)"
    kubectl -n "$SMOKE_NS" apply -f - >/dev/null <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: smoke-web
spec:
  ingressClassName: traefik
  rules:
  - host: smoke.cluster.local
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: smoke-web
            port:
              number: 80
EOF
    local tip; tip=$(kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
    if [[ -n $tip ]] && retry 15 2 sh -c "curl -sf --max-time 5 -H 'Host: smoke.cluster.local' http://${tip}/ | grep -q 'It works'"; then
      chk_ok "Ingress smoke.cluster.local via Traefik ${tip}"
    else
      chk_ko "Ingress via Traefik (IP '${tip}')"
    fi
  fi

  if kubectl -n headlamp get svc headlamp >/dev/null 2>&1; then
    step "14.10 Headlamp"
    local hp; hp=$(kubectl -n headlamp get svc headlamp -o jsonpath='{.spec.ports[0].nodePort}')
    curl -s -o /dev/null --max-time 5 "http://$(node_field "$(first_master)" 2):${hp}/" \
      && chk_ok "Headlamp http://$(node_field "$(first_master)" 2):${hp}" || chk_ko "Headlamp NodePort ${hp}"
  fi

  if [[ ${KEEP:-0} -eq 1 ]]; then
    info "namespace ${SMOKE_NS} kept (--keep): kubectl delete namespace ${SMOKE_NS}"
  else
    step "Cleanup"
    kubectl delete namespace "$SMOKE_NS" --wait=true --timeout=180s >/dev/null && ok "namespace ${SMOKE_NS} deleted" \
      || warn "namespace ${SMOKE_NS} still terminating"
  fi
  chk_summary "phase 14"
}

p14_check() {
  require_cluster
  p14_nodes_and_pods
  chk_summary "phase 14 (read-only part)"
}
