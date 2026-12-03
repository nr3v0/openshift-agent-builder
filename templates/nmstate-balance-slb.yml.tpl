# nmstate-balance-slb.yml.tpl - the br-ex pivot for NET_LAYOUT=slb-vlan, rendered once per host.
#
# Replaces the day-0 active-backup kernel bond with two OVS bridges:
#
#   br-ex  (node IP)  --patch pair-->  br-phy  --ovs-bond (balance-slb)-->  NIC_1 + NIC_2
#
# scripts/gen-slb-machineconfig.sh renders this per host and packs the results into one
# MachineConfig per role, as /etc/nmstate/openshift/<short hostname>.yml. The node applies that
# file at boot, before ovn-kubernetes configures br-ex ("customized br-ex bridge").
#
# balance-slb is an OVS mechanism, not a kernel bond mode:
#   - the switch ports must NOT be in a port-channel or LACP bundle
#   - MAC-flap messages in the switch log are expected
#   - OVS holds back gratuitous ARP for a few seconds after a VM live-migrates between nodes
#
# H_NIC_1 / H_NIC_2 must be the real kernel interface names (BMnn_NIC_1/2). If a name does not
# exist on the node, OVS quietly creates an internal port with that name and the bond runs one
# uplink short for the life of the cluster. `make slb-check` looks for exactly that.
interfaces:
  # -- teardown: the VLAN child before its parent, or NetworkManager can leave a stale
  #    bond0.<vlan> profile behind that fights br-ex for the node address
  - name: bond0.${MACHINE_VLAN}
    type: vlan
    state: absent
  - name: bond0
    type: bond
    state: absent

  # -- br-ex: the cluster bridge. No physical port of its own; its uplink is the patch to br-phy,
  #    declared through bridge-uplink so ovn-kubernetes knows which way is out.
  - name: br-ex
    type: ovs-bridge
    state: up
    bridge:
      allow-extra-patch-ports: true
      options:
        stp:
          enabled: false
      port:
        - name: br-ex
        - name: patch-ex-to-phy
    ovs-db:
      external_ids:
        bridge-uplink: "patch-ex-to-phy"
  - name: br-ex
    type: ovs-interface
    state: up
    mtu: ${MACHINE_MTU}
    ipv4:
      enabled: true
      dhcp: false
      address:
        - ip: ${H_IP}
          prefix-length: ${MACHINE_PREFIX}
    ipv6:
      enabled: false
      dhcp: false

  # -- br-phy: owns the trunked OVS bond; localnet mappings for workload VLANs point here
  - name: br-phy
    type: ovs-bridge
    state: up
    bridge:
      allow-extra-patch-ports: true
      options:
        stp:
          enabled: false
      port:
        # untagged br-ex traffic becomes VLAN ${MACHINE_VLAN} here
        - name: patch-phy-to-ex
          vlan:
            mode: access
            tag: ${MACHINE_VLAN}
        # no vlan: section on purpose - ovs-bond is a trunk and carries every tag
        - name: ovs-bond
          link-aggregation:
            mode: balance-slb
            port:
              - name: ${H_NIC_1}
              - name: ${H_NIC_2}
  - name: patch-ex-to-phy
    type: ovs-interface
    state: up
    patch:
      peer: patch-phy-to-ex
  - name: patch-phy-to-ex
    type: ovs-interface
    state: up
    patch:
      peer: patch-ex-to-phy

  # -- uplinks: no L3 here. No mac-address pin either, so a replaced NIC still joins the bond.
  #    LLDP on: the cheapest way to confirm from the node which switch port each member lands on.
  - name: ${H_NIC_1}
    type: ethernet
    state: up
    mtu: ${MACHINE_MTU}
    ipv4:
      enabled: false
    ipv6:
      enabled: false
    lldp:
      enabled: true
  - name: ${H_NIC_2}
    type: ethernet
    state: up
    mtu: ${MACHINE_MTU}
    ipv4:
      enabled: false
    ipv6:
      enabled: false
    lldp:
      enabled: true

routes:
  config:
    - destination: 0.0.0.0/0
      next-hop-address: ${GATEWAY}
      next-hop-interface: br-ex
      table-id: 254

dns-resolver:
  config:
    server: []
