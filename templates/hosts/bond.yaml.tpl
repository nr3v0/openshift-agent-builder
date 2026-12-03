  # ${H_ID} ${H_HOSTNAME} (${H_ROLE}) - bond0 (MAC_1 + MAC_2, mode ${BOND_MODE}), machine network untagged on the bond
  - hostname: ${H_HOSTNAME}
    role: ${H_ROLE}
    rootDeviceHints:
      ${H_ROOT_HINT}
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
          mac-address: ${H_MAC_1}
          link-aggregation:
            mode: ${BOND_MODE}
            options:
              miimon: "100"
            port:
              - ${H_NIC_1}
              - ${H_NIC_2}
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
            next-hop-interface: bond0
            table-id: 254
