# shellcheck shell=bash
# Phase 11: NFS CSI driver + default StorageClass
phase_register 11 nfs-csi "csi-driver-nfs + default StorageClass nfs-csi (dynamic PVs on NFS)" "cluster" optional ENABLE_NFS_CSI
PHASE_VARS["11"]="NFS_CSI_CHART_VERSION NFS_SERVER NFS_SHARE ENABLE_NFS_CSI"

p11_help() {
  cat <<'EOF'
Prerequisite (not done by this toolkit)
  An NFS server exporting ${NFS_SHARE} to the node subnet. On this cluster it
  is the first master:
    /etc/exports: /srv/nfs/k8s 10.10.10.0/24(rw,sync,no_subtree_check,no_root_squash)
  The phase stops if "showmount -e ${NFS_SERVER}" does not list the share.

What it does (from the first master)
  11.1 Checks the export with showmount (nfs-common comes with phase 1).
  11.2 helm upgrade --install csi-driver-nfs csi-driver-nfs/csi-driver-nfs
         --version ${NFS_CSI_CHART_VERSION}, namespace csi-nfs,
         externalSnapshotter.enabled=true (VolumeSnapshot CRDs + controller)
       Skipped when that chart version is already the deployed revision.
  11.3 StorageClass nfs-csi, marked default:
         server ${NFS_SERVER}, share ${NFS_SHARE}, mountOptions nfsvers=4.1,
         subDir ${pvc.metadata.namespace}-${pvc.metadata.name}
         onDelete: archive  (a deleted PVC leaves archived-<ns>-<pvc> on the share)
         reclaimPolicy Delete, allowVolumeExpansion true

  StorageClass parameters cannot be changed in place: if nfs-csi exists with
  other parameters the phase stops; --force deletes and recreates it
  (existing PVs are not affected).

Options
  --force   helm upgrade even at the same chart version; recreate a differing StorageClass
  --check   read-only: export, release, controller and node Pods, StorageClass

Verify by hand
  kubectl get sc; kubectl -n csi-nfs get pods -o wide
EOF
}

p11_sc_yaml() {
  cat <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: nfs-csi
  annotations:
    storageclass.kubernetes.io/is-default-class: "true"
provisioner: nfs.csi.k8s.io
parameters:
  server: "${NFS_SERVER}"
  share: "${NFS_SHARE}"
  subDir: "\${pvc.metadata.namespace}-\${pvc.metadata.name}"
  onDelete: archive
reclaimPolicy: Delete
volumeBindingMode: Immediate
allowVolumeExpansion: true
mountOptions:
- nfsvers=4.1
EOF
}

p11_export_ok() { showmount -e "$NFS_SERVER" 2>/dev/null | awk 'NR>1 {print $1}' | grep -qxF "$NFS_SHARE"; }

p11_run() {
  require_admin_node; require_sudo; require_cluster
  step "11.1 NFS export ${NFS_SERVER}:${NFS_SHARE}"
  command -v showmount >/dev/null || die "showmount missing: run phase 1 (nfs-common)"
  p11_export_ok || die "${NFS_SERVER} does not export ${NFS_SHARE} (showmount -e ${NFS_SERVER}); set up the NFS server first"
  ok "export visible"
  step "11.2 Helm chart csi-driver-nfs ${NFS_CSI_CHART_VERSION}"
  ensure_helm
  if helm_release_is csi-driver-nfs csi-nfs "csi-driver-nfs-${NFS_CSI_CHART_VERSION}" && [[ ${FORCE:-0} -ne 1 ]]; then
    ok "release csi-driver-nfs already at chart ${NFS_CSI_CHART_VERSION}: not upgraded (--force to redo)"
  else
    helm repo add csi-driver-nfs https://raw.githubusercontent.com/kubernetes-csi/csi-driver-nfs/master/charts --force-update >/dev/null
    helm repo update csi-driver-nfs >/dev/null
    helm upgrade --install csi-driver-nfs csi-driver-nfs/csi-driver-nfs --version "$NFS_CSI_CHART_VERSION" \
      -n csi-nfs --create-namespace --set externalSnapshotter.enabled=true --wait --timeout 10m >/dev/null
    ok "csi-driver-nfs ${NFS_CSI_CHART_VERSION} deployed"
  fi
  step "11.3 StorageClass nfs-csi"
  local f="${CACHE_DIR}/sc-nfs-csi.yaml"
  mkdir -p "$CACHE_DIR"; p11_sc_yaml >"$f"
  if kubectl get sc nfs-csi >/dev/null 2>&1 && ! kubectl diff -f "$f" >/dev/null 2>&1; then
    if [[ ${FORCE:-0} -eq 1 ]]; then
      warn "StorageClass nfs-csi differs: deleted and recreated (--force)"
      kubectl delete sc nfs-csi >/dev/null
    else
      kubectl diff -f "$f" || true
      die "StorageClass nfs-csi exists with other settings (diff above): --force to recreate it"
    fi
  fi
  kubectl apply -f "$f" >/dev/null
  local others
  others=$(kubectl get sc -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' | grep -vx nfs-csi || true)
  [[ -z $others ]] || warn "other default StorageClass(es): ${others//$'\n'/ } (a PVC without storageClassName becomes ambiguous)"
  kubectl get sc
  ok "StorageClass nfs-csi ready (default)"
}

p11_check() {
  require_cluster
  if command -v showmount >/dev/null && p11_export_ok; then chk_ok "NFS export ${NFS_SERVER}:${NFS_SHARE}"
  else chk_ko "NFS export ${NFS_SERVER}:${NFS_SHARE} not visible"; fi
  local chart a d r
  chart=$(helm list -n csi-nfs --filter '^csi-driver-nfs$' -o json 2>/dev/null | grep -o '"chart":"[^"]*"' | cut -d'"' -f4 || true)
  [[ -n $chart ]] && chk_ok "helm release csi-driver-nfs (${chart})" || chk_ko "helm release csi-driver-nfs missing"
  [[ -z $chart || $chart == "csi-driver-nfs-${NFS_CSI_CHART_VERSION}" ]] || chk_warn "chart ${chart}, cluster.env says ${NFS_CSI_CHART_VERSION}"
  a=$(kubectl -n csi-nfs get deploy csi-nfs-controller -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)
  [[ ${a:-0} -ge 1 ]] && chk_ok "csi-nfs-controller available" || chk_ko "csi-nfs-controller not available"
  d=$(kubectl -n csi-nfs get ds csi-nfs-node -o jsonpath='{.status.desiredNumberScheduled}' 2>/dev/null || echo 0)
  r=$(kubectl -n csi-nfs get ds csi-nfs-node -o jsonpath='{.status.numberReady}' 2>/dev/null || echo 0)
  [[ $d -gt 0 && $d == "$r" ]] && chk_ok "csi-nfs-node ${r}/${d} Ready" || chk_ko "csi-nfs-node ${r}/${d} Ready"
  if kubectl get sc nfs-csi >/dev/null 2>&1; then
    local def; def=$(kubectl get sc nfs-csi -o jsonpath='{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}')
    [[ $def == true ]] && chk_ok "StorageClass nfs-csi (default)" || chk_warn "StorageClass nfs-csi is not the default"
    p11_sc_yaml | kubectl diff -f - >/dev/null 2>&1 && chk_ok "StorageClass parameters match cluster.env" \
      || chk_warn "StorageClass nfs-csi differs from cluster.env (kubectl get sc nfs-csi -o yaml)"
  else
    chk_ko "StorageClass nfs-csi missing"
  fi
  chk_summary "phase 11"
}
