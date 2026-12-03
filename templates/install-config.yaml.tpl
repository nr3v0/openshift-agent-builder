# install-config.yaml.tpl - the part of install-config.yaml every topology shares.
#
# Rendered by scripts/render-install-config.sh, which then sets with yq:
#   controlPlane.replicas, compute[0].replicas   counted from the BMnn_ROLE values
#   arbiter                                      TOPOLOGY=tna
#   platform                                     none (sno) or baremetal with VIP_API / VIP_INGRESS
#   controlPlane.fencing.credentials             TOPOLOGY=tnf, one entry per master
#   imageDigestSources                           when MIRROR_REGISTRY is set
#   additionalTrustBundle                        CA_TRUST_BUNDLE_FILE and MIRROR_CA_FILE
#   pullSecret, sshKey                           from PULL_SECRET_FILE and SSH_PUB_KEY_FILE
# No secret is referenced here, so none passes through envsubst.
apiVersion: v1
baseDomain: ${BASE_DOMAIN}
metadata:
  name: ${CLUSTER_NAME}
controlPlane:
  name: master
  architecture: ${ARCHITECTURE}
  hyperthreading: Enabled
  platform: {}
  replicas: 0
compute:
  - name: worker
    architecture: ${ARCHITECTURE}
    hyperthreading: Enabled
    platform: {}
    replicas: 0
networking:
  networkType: OVNKubernetes
  clusterNetwork:
    - cidr: ${CLUSTER_NETWORK_CIDR}
      hostPrefix: ${CLUSTER_NETWORK_HOST_PREFIX}
  machineNetwork:
    - cidr: ${MACHINE_NETWORK_CIDR}
  serviceNetwork:
    - ${SERVICE_NETWORK_CIDR}
platform: {}
pullSecret: ''
sshKey: ''
