#!/usr/bin/env bash
#
# csr-approve.sh - approve the pending kubelet CSRs of THIS cluster's nodes, and only those.
#
# A node asks for two certificates, one after the other:
#   kubernetes.io/kube-apiserver-client-kubelet   requested by the node-bootstrapper service account;
#                                                 the node name is in the request's subject (system:node:<name>)
#   kubernetes.io/kubelet-serving                 requested by the node itself (user system:node:<name>)
# A pending request is approved when it is one of those two and <name> is a BMnn_HOSTNAME (short or
# full). Anything else pending is listed and left alone: approve it yourself if it is expected
# (oc adm certificate approve <name>). Run twice: the serving CSR appears after the client one is approved.

set -o errexit -o nounset -o pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

known() { # known <node name> - is it one of our hosts?
  local id
  for id in $(host_ids); do
    if [ "$1" = "$(host_short "$id")" ] || [ "$1" = "$(host_fqdn "$id")" ] || [ "$1" = "$(hv "$id" HOSTNAME)" ]; then return 0; fi
  done
  return 1
}

pass() {
  local n=0 name signer user req node
  while IFS=$'\t' read -r name signer user req; do
    [ -n "$name" ] || continue
    node=""
    case "$signer" in
      kubernetes.io/kubelet-serving)
        case "$user" in system:node:*) node="${user#system:node:}" ;; esac ;;
      kubernetes.io/kube-apiserver-client-kubelet)
        if [ "$user" = system:serviceaccount:openshift-machine-config-operator:node-bootstrapper ]; then
          node=$(base64 -d <<<"$req" | openssl req -noout -subject -nameopt multiline 2>/dev/null | awk -F'= *' '/commonName/ {print $2}')
          node="${node#system:node:}"
        fi ;;
    esac
    if [ -n "$node" ] && known "$node"; then
      oc adm certificate approve "$name" >/dev/null && echo "✓ approved $name ($node, ${signer##*/})"; n=$((n + 1))
    else
      echo "ℹ left pending: $name  signer=$signer  requestor=$user${node:+  node=$node (not a host in ${ENVFILE:-cluster.env})}"
    fi
  done < <(oc get csr -o json | jq -r '.items[] | select((.status.conditions // []) | length == 0)
            | [.metadata.name, .spec.signerName, .spec.username, .spec.request] | @tsv')
  echo "$n CSR(s) approved"
}

pass
sleep 5
pass
