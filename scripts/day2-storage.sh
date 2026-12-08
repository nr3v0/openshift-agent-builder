#!/usr/bin/env bash
#
# day2-storage.sh install | wipe-check [node] | wipe [node] | status
#
# Storage for the cluster, on the disks named in BMnn_DATA_DEVICES, as chosen by STORAGE:
#
#   lvms     LVM Storage. One volume group per node, thin-provisioned. SNO and small clusters.
#   odf      OpenShift Data Foundation, internal mode, 3+ storage nodes, replica 3: Local Storage
#            Operator turns the disks into block PVs, ODF consumes them.
#   odf-tnf  ODF on a two-node cluster with fencing: static local PVs, a DRBD-replicated partition
#            for the floating Ceph monitor (ODF_MON_DEVICE), then the StorageCluster.
#   nfs-csi  csi-driver-nfs against an existing NFS export (NFS_SERVER, NFS_SHARE). No disks on the
#            nodes are used; volumes are directories on the export, shared (RWX) capable.
#   none     Nothing; bring your own.
#
# Every step is idempotent: re-running `install` after a failure resumes rather than repeats.
# Disks are only ever addressed by /dev/disk/by-* paths. Kernel names (sda, nvme0n1) are assigned
# in probe order and do change between boots.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
P="${POSTINSTALL_DIR:-$here/../postinstall}/20-storage"
NS=openshift-storage
action="${1:?usage: day2-storage.sh install|wipe-check [node]|wipe [node]|status}"

# "host device" per line, for every BMnn_DATA_DEVICES entry
devices() {
  local id d
  for id in $(host_ids); do
    for d in $(hv "$id" DATA_DEVICES); do
      case "$d" in /dev/disk/by-*) ;; *) die "${id}_DATA_DEVICES: $d - use a /dev/disk/by-id (or by-path, by-partlabel) path" ;; esac
      echo "$(hv "$id" HOSTNAME) $d"
    done
  done
}
need_devices() { [ -n "$(devices)" ] || die "STORAGE=$STORAGE needs BMnn_DATA_DEVICES in the env file"; }

csv_succeeded() { [ "$(oc get csv -n "$1" -o json | jq -r --arg p "$2" '[.items[] | select(.metadata.name | startswith($p)) | .status.phase][0] // ""')" = Succeeded ]; }
make_default() { oc annotate sc "$1" --overwrite storageclass.kubernetes.io/is-default-class=true; }
label_storage_nodes() {
  local h
  for h in $(devices | awk '{print $1}' | sort -u); do
    oc label node "$h" --overwrite cluster.ocs.openshift.io/openshift-storage=""
  done
}

odf_operator() {
  oc apply -k "$P/odf-operator"
  # a namespace must have exactly one OperatorGroup, and a console install creates its own
  if oc get operatorgroup -n $NS --no-headers 2>/dev/null | grep -q .; then
    echo "operatorgroup: keeping $(oc get operatorgroup -n $NS -o name | xargs)"
  else
    oc apply -f "$P/odf-operator/operatorgroup.yaml"
  fi
  if [ -n "${ODF_CHANNEL:-}" ]; then
    oc patch subscription odf-operator -n $NS --type merge -p "$(jq -cn --arg c "$ODF_CHANNEL" '{spec:{channel:$c}}')"
  fi
  wait_crd storageclusters.ocs.openshift.io
  wait_for 1200 "the odf-operator CSV to succeed" csv_succeeded $NS odf-operator.
  local plugins
  plugins=$(oc get console.operator cluster -o json | jq -c '(.spec.plugins // []) + ["odf-console"] | unique')
  oc patch console.operator cluster --type merge -p "$(jq -cn --argjson p "$plugins" '{spec:{plugins:$p}}')"
}

storagecluster() { # storagecluster <template> <device sets>
  : "${ODF_OSD_SIZE:?ODF_OSD_SIZE is not set}"
  label_storage_nodes   # ODF schedules only on labelled nodes; the console wizard adds this, YAML does not
  ODF_DEVICE_SETS="$2" "$here/render.sh" "$1" > "$TMP_DIR/storagecluster.yaml"
  apply_retry -f "$TMP_DIR/storagecluster.yaml"
  echo "waiting for the StorageCluster to become Ready (this takes a while)"
  oc wait storagecluster --all -n $NS --for=jsonpath='{.status.phase}'=Ready --timeout=3600s
  wait_for 900 "StorageClass ocs-storagecluster-ceph-rbd" oc get sc ocs-storagecluster-ceph-rbd
  make_default ocs-storagecluster-ceph-rbd
  oc get sc
}

install_lvms() {
  need_devices
  local n key paths
  oc apply -k "$P/lvms/operator"
  wait_crd lvmclusters.lvm.topolvm.io
  n=$(devices | awk '{print $1}' | sort -u | wc -l)
  if [ "$n" -gt 1 ]; then key=optionalPaths; else key=paths; fi
  paths=$(devices | awk '{print $2}' | sort -u | jq -Rnc '[inputs]')
  LVMS_OVERPROVISION_RATIO="${LVMS_OVERPROVISION_RATIO:-10}" "$here/render.sh" "$P/lvms/lvmcluster.yaml.tpl" \
    | K="$key" V="$paths" yq '.spec.storage.deviceClasses[0].deviceSelector[strenv(K)] = (strenv(V) | from_json)' > "$TMP_DIR/lvmcluster.yaml"
  apply_retry -f "$TMP_DIR/lvmcluster.yaml"
  oc wait lvmcluster/lvmcluster -n openshift-lvm-storage --for=jsonpath='{.status.state}'=Ready --timeout=900s
  wait_for 300 "StorageClass lvms-vg1" oc get sc lvms-vg1
  make_default lvms-vg1
  oc get sc
}

install_odf() {
  need_devices
  local total paths
  total=$(devices | wc -l)
  [ $((total % 3)) -eq 0 ] || die "STORAGE=odf uses replica 3: the number of data devices ($total) must be a multiple of 3"
  [ "$(devices | awk '{print $1}' | sort -u | wc -l)" -ge 3 ] || die "STORAGE=odf needs data devices on at least 3 nodes"
  oc apply -k "$P/odf/local-storage-operator"
  wait_crd localvolumes.local.storage.openshift.io
  label_storage_nodes
  paths=$(devices | awk '{print $2}' | sort -u | jq -Rnc '[inputs]')
  V="$paths" yq '.spec.storageClassDevices[0].devicePaths = (strenv(V) | from_json)' "$P/odf/localvolume.yaml.tpl" > "$TMP_DIR/localvolume.yaml"
  apply_retry -f "$TMP_DIR/localvolume.yaml"
  local t=0
  echo "waiting for $total localblock PVs"
  until [ "$(oc get pv -o json | jq '[.items[] | select(.spec.storageClassName == "localblock")] | length')" -ge "$total" ]; do
    t=$((t + 10)); [ "$t" -le 900 ] || die "only $(oc get pv --no-headers 2>/dev/null | grep -c localblock) of $total localblock PVs appeared - are the disks empty? (make storage-wipe)"
    sleep 10
  done
  odf_operator
  storagecluster "$P/odf/storagecluster.yaml.tpl" $((total / 3))
}

install_odf_tnf() {
  need_devices
  [ "${TOPOLOGY:-}" = tnf ] || die "STORAGE=odf-tnf is for TOPOLOGY=tnf"
  : "${ODF_OSD_SIZE:?ODF_OSD_SIZE is not set}" "${ODF_MON_DEVICE:?ODF_MON_DEVICE is not set (e.g. /dev/disk/by-partlabel/spare, see templates/day0/spare-partition.bu.tpl)}"
  local h d i=0
  odf_operator

  oc apply -f "$P/odf-tnf/localblock/storageclass.yaml"
  while read -r h d; do
    i=$((i + 1))
    PV_NAME="odf-osd-${h%%.*}-$i" PV_HOST="$h" PV_DEVICE="$d" "$here/render.sh" "$P/odf-tnf/localblock/pv.yaml.tpl" | oc apply -f -
  done < <(devices)

  # Floating monitor: the operator ships drbd-setup in a ConfigMap. It installs KMM, builds the
  # DRBD kernel module (pushing it to the internal registry, which it puts on emptyDir for that),
  # syncs the two partitions and writes ConfigMap drbd-configure when done.
  if oc get cm drbd-configure -n $NS >/dev/null 2>&1; then
    echo "DRBD is already configured (ConfigMap drbd-configure exists)"
  else
    wait_for 600 "ConfigMap rook-ceph-drbd-setup-script" oc get cm rook-ceph-drbd-setup-script -n $NS
    oc get cm rook-ceph-drbd-setup-script -n $NS -o jsonpath='{.data.script}' | base64 -d > "$TMP_DIR/drbd-setup"
    chmod 700 "$TMP_DIR/drbd-setup"
    # This runs a program that came out of the cluster on this workstation, as you, with the
    # cluster-admin kubeconfig. It is the operator's own setup script, but it is still code from
    # somewhere else: it runs only when you say so, or when it is the script you approved before.
    local sum; sum=$(sha256sum "$TMP_DIR/drbd-setup" | awk '{print $1}')
    echo "drbd-setup: $TMP_DIR/drbd-setup"
    echo "            sha256 $sum  (from ConfigMap rook-ceph-drbd-setup-script in $NS)"
    if [ -n "${DRBD_SETUP_SHA256:-}" ]; then
      [ "$sum" = "$DRBD_SETUP_SHA256" ] || die "drbd-setup does not match DRBD_SETUP_SHA256 ($DRBD_SETUP_SHA256) - read the script, then update the variable"
    elif [ "${CONFIRM:-}" != yes ]; then
      die "read $TMP_DIR/drbd-setup, then re-run with CONFIRM=yes to run it here (or set DRBD_SETUP_SHA256=$sum in the env file to accept exactly this script)"
    fi
    "$TMP_DIR/drbd-setup" -d "$ODF_MON_DEVICE"
    oc get cm drbd-configure -n $NS >/dev/null || die "drbd-setup finished without creating ConfigMap drbd-configure - see docs/TROUBLESHOOTING.md (DRBD)"
  fi
  storagecluster "$P/odf-tnf/storagecluster.yaml.tpl" "$i"
}

install_nfs_csi() {
  : "${NFS_SERVER:?NFS_SERVER is not set (address of the NFS server)}" "${NFS_SHARE:?NFS_SHARE is not set (exported path, e.g. /ocp)}"
  export NFS_SUBDIR="${NFS_SUBDIR:-${CLUSTER_NAME:?}}" NFS_MOUNT_OPTIONS="${NFS_MOUNT_OPTIONS:-nfsvers=4.1,hard}"
  # Image overrides, by container name; anything not set stays as the manifests have it (upstream).
  #   NFS_CSI_IMAGE                the driver        (container nfs, controller and node plugin)
  #   NFS_CSI_PROVISIONER_IMAGE    csi-provisioner   NFS_CSI_RESIZER_IMAGE     csi-resizer
  #   NFS_CSI_SNAPSHOTTER_IMAGE    csi-snapshotter   NFS_CSI_LIVENESS_IMAGE    liveness-probe
  #   NFS_CSI_REGISTRAR_IMAGE      node-driver-registrar
  local out pair c v
  out=$(oc kustomize "$P/nfs-csi/driver") || die "nfs-csi: kustomize failed"
  for pair in nfs:NFS_CSI_IMAGE csi-provisioner:NFS_CSI_PROVISIONER_IMAGE csi-resizer:NFS_CSI_RESIZER_IMAGE \
              csi-snapshotter:NFS_CSI_SNAPSHOTTER_IMAGE liveness-probe:NFS_CSI_LIVENESS_IMAGE node-driver-registrar:NFS_CSI_REGISTRAR_IMAGE; do
    c=${pair%%:*}; v=${pair##*:}
    [ -n "${!v:-}" ] || continue
    echo "nfs-csi: $c image ${!v}"
    out=$(echo "$out" | C="$c" I="${!v}" yq '(select(.kind == "Deployment" or .kind == "DaemonSet") | .spec.template.spec.containers[] | select(.name == strenv(C)) | .image) = strenv(I)')
  done
  echo "$out" | oc apply -f -
  oc rollout status deploy/csi-nfs-controller -n csi-driver-nfs --timeout=600s
  oc rollout status ds/csi-nfs-node -n csi-driver-nfs --timeout=600s
  # StorageClass parameters are immutable: an existing class is kept, and a different target is an error
  if oc get sc nfs-csi >/dev/null 2>&1; then
    local have; have="$(oc get sc nfs-csi -o jsonpath='{.parameters.server}:{.parameters.share}')"
    [ "$have" = "$NFS_SERVER:$NFS_SHARE" ] || die "StorageClass nfs-csi exists for $have, not $NFS_SERVER:$NFS_SHARE - delete it first (oc delete sc nfs-csi) if that is intended"
    echo "StorageClass nfs-csi exists for $have: kept"
  else
    "$here/render.sh" "$P/nfs-csi/storageclass.yaml.tpl" | oc apply -f -
  fi
  make_default nfs-csi
  echo "✓ StorageClass nfs-csi is the default: $NFS_SERVER:$NFS_SHARE, volumes under $NFS_SUBDIR/<namespace>/<pvc>"
}

wipe() { # wipe <check|wipe|force> [node] - every data device, or only those of one node
  need_devices
  local mode="$1" only="${2:-}" h d n=0 rc=0
  [ -z "$only" ] || only=$(hv "$(resolve_host "$only")" HOSTNAME)
  if [ "$mode" != check ] && { oc get storagecluster -A --no-headers 2>/dev/null | grep -q . || oc get lvmcluster -A --no-headers 2>/dev/null | grep -q .; }; then
    die "a StorageCluster or LVMCluster exists - refusing to wipe disks that are in use"
  fi
  # through `oc debug`, so it needs the API but no ssh route to the nodes; fd 3 keeps oc from
  # swallowing the device list on stdin
  while read -r h d <&3; do
    [ -z "$only" ] || [ "$h" = "$only" ] || continue
    echo "== $h: $d"; n=$((n + 1))
    oc debug -q "node/$h" -- chroot /host bash -c "$(cat "$here/wipe-disk.sh")" wipe-disk "$d" "$mode" </dev/null || rc=1
  done 3< <(devices)
  [ "$n" -gt 0 ] || die "no BMnn_DATA_DEVICES for ${only:-any node}"
  return "$rc"
}

status() {
  case "$STORAGE" in
    lvms) oc get lvmcluster -n openshift-lvm-storage -o wide || true; oc get lvmvolumegroupnodestatus -n openshift-lvm-storage || true ;;
    odf|odf-tnf)
      oc get storagecluster,cephcluster -n $NS || true
      oc get pods -n $NS -o wide -l 'app in (rook-ceph-mon,rook-ceph-osd)' || true
      if [ "$STORAGE" = odf-tnf ]; then
        oc get daemonset drbd-autostart -n openshift-kmm || true
        local img res n
        img=$(oc get cm drbd-configure -n $NS -o jsonpath='{.data.DRBD_UTILS_IMAGE}' 2>/dev/null || true)
        res=$(oc get cm drbd-configure -n $NS -o jsonpath='{.data.DRBD_RESOURCE_NAME}' 2>/dev/null || true)
        if [ -n "$img" ]; then
          for n in $(oc get nodes -o jsonpath='{.items[*].metadata.name}'); do
            echo "== DRBD $res on $n"
            oc debug -q "node/$n" -- chroot /host podman run --rm --privileged -v /dev:/dev -v /etc/drbd.conf:/etc/drbd.conf \
              -v /etc/drbd.d:/etc/drbd.d --hostname "$n" --net host "$img" drbdadm -c /etc/drbd.conf status "$res" </dev/null || true
          done
        else echo "no drbd-configure ConfigMap (DRBD not set up yet)"; fi
      fi ;;
    nfs-csi) oc get pods -n csi-driver-nfs -o wide || true
             oc get sc nfs-csi -o jsonpath='{.parameters.server}:{.parameters.share}/{.parameters.subDir}{"\n"}' || true ;;
    none) echo "STORAGE=none" ;;
  esac
  oc get sc || true
}

case "$STORAGE" in lvms|odf|odf-tnf|nfs-csi|none) ;; *) die "STORAGE=$STORAGE is not one of lvms, odf, odf-tnf, nfs-csi, none" ;; esac
case "$action" in
  install)
    : "${TMP_DIR:?TMP_DIR is not set (run through make)}"
    case "$STORAGE" in
      lvms) install_lvms ;; odf) install_odf ;; odf-tnf) install_odf_tnf ;; nfs-csi) install_nfs_csi ;;
      none) echo "ℹ STORAGE=none: nothing to install" ;;
    esac ;;
  wipe-check) wipe check "${2:-}" ;;
  wipe) if [ "${FORCE:-}" = yes ]; then wipe force "${2:-}"; else wipe wipe "${2:-}"; fi ;;
  status) status ;;
  *) die "usage: day2-storage.sh install|wipe-check [node]|wipe [node]|status" ;;
esac
