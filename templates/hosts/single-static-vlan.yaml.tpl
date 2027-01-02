  # ${H_ID} ${H_HOSTNAME} (${H_ROLE}) - one NIC (MAC_1), static address tagged on VLAN ${H_VLAN}
  - hostname: ${H_HOSTNAME}
    role: ${H_ROLE}
    rootDeviceHints:
      ${H_ROOT_HINT}
    interfaces:
      - name: ${H_NIC_1}
        macAddress: ${H_MAC_1}
    networkConfig:
      interfaces:
        - name: ${H_NIC_1}
          type: ethernet
          state: up
          mac-address: ${H_MAC_1}
          mtu: ${MACHINE_MTU}
          ipv4: { enabled: false }
          ipv6: { enabled: false }
        - name: ${H_NIC_1}.${H_VLAN}
          type: vlan
          state: up
          mtu: ${MACHINE_MTU}
          vlan:
            base-iface: ${H_NIC_1}
            id: ${H_VLAN}
          ipv4:
            enabled: true
            dhcp: false
            address:
              - ip: ${H_IP}
                prefix-length: ${H_PREFIX}
          ipv6: { enabled: false }
      dns-resolver:
        config:
          server: []
      routes:
        config:
          - destination: 0.0.0.0/0
            next-hop-address: ${H_GATEWAY}
            next-hop-interface: ${H_NIC_1}.${H_VLAN}
            table-id: 254
