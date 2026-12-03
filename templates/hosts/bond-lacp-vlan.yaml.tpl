  # ${H_ID} ${H_HOSTNAME} (${H_ROLE}) - LACP bond0 (MAC_1 + MAC_2), machine network tagged on bond0.${MACHINE_VLAN}
  - hostname: ${H_HOSTNAME}
    role: ${H_ROLE}
    rootDeviceHints:
      ${H_ROOT_HINT}
  # The switch ports must be an LACP LAG carrying the VLAN tagged. MTU is set on the NICs, the bond
  # and the VLAN: a VLAN cannot exceed its bond, nor a bond its ports.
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
          # pin the bond MAC so the LACP partner and ARP see a stable address
          mac-address: ${H_MAC_1}
          ipv4: { enabled: false }
          ipv6: { enabled: false }
          link-aggregation:
            mode: 802.3ad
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
