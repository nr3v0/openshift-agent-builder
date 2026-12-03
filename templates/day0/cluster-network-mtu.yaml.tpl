# cluster-network-mtu.yaml.tpl - pod network MTU for jumbo-frame machine networks.
#
# A plain manifest (not Butane), rendered once. CLUSTER_NETWORK_MTU must be at most
# MACHINE_MTU - 100 (Geneve overhead); check-config.sh enforces that. Without this the cluster
# auto-detects from the node interface, which is usually right - set it only to be explicit.
# Changing it after installation needs the MTU migration procedure, not this file.
apiVersion: operator.openshift.io/v1
kind: Network
metadata:
  name: cluster
spec:
  defaultNetwork:
    type: OVNKubernetes
    ovnKubernetesConfig:
      mtu: ${CLUSTER_NETWORK_MTU}
