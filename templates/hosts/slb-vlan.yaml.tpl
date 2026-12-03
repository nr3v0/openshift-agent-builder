  # ${H_ID} ${H_HOSTNAME} (${H_ROLE}) - day 0 of the balance-slb layout: active-backup bond0, machine network tagged on bond0.${MACHINE_VLAN}
  - hostname: ${H_HOSTNAME}
    role: ${H_ROLE}
    rootDeviceHints:
      ${H_ROOT_HINT}
  # OVS balance-slb cannot be expressed in agent-config, so the node installs on a kernel
  # active-backup bond (which, like balance-slb, needs NO switch-side LAG) and the br-ex pivot in
  # templates/nmstate-balance-slb.yml.tpl replaces it. See docs/NETWORK-LAYOUTS.md.
  # BMnn_NIC_1/2 must be the real kernel names here: the pivot refers to them on the installed node.
    interfaces:
      - name: ${H_NIC_1}
        macAddress: ${H_MAC_1}
      - name: ${H_NIC_2}
        macAddress: ${H_MAC_2}
    networkConfig:
      interfaces:
        - name: ${H_NIC_1}
          type: ethernet
          state: up
          mac-address: ${H_MAC_1}
          mtu: ${MACHINE_MTU}
          ipv4: { enabled: false }
          ipv6: { enabled: false }
        - name: ${H_NIC_2}
          type: ethernet
          state: up
          mac-address: ${H_MAC_2}
          mtu: ${MACHINE_MTU}
          ipv4: { enabled: false }
          ipv6: { enabled: false }
        - name: bond0
          type: bond
          state: up
          mtu: ${MACHINE_MTU}
          ipv4: { enabled: false }
          ipv6: { enabled: false }
          link-aggregation:
            mode: active-backup
            options:
              miimon: "100"
            port:
              - ${H_NIC_1}
              - ${H_NIC_2}
        - name: bond0.${MACHINE_VLAN}
          type: vlan
          state: up
          mtu: ${MACHINE_MTU}
          vlan:
            base-iface: bond0
            id: ${MACHINE_VLAN}
          ipv4:
            enabled: true
            dhcp: false
            address:
              - ip: ${H_IP}
                prefix-length: ${MACHINE_PREFIX}
          ipv6: { enabled: false }
      dns-resolver:
        config:
          server: []
      routes:
        config:
          - destination: 0.0.0.0/0
            next-hop-address: ${GATEWAY}
            next-hop-interface: bond0.${MACHINE_VLAN}
            table-id: 254
