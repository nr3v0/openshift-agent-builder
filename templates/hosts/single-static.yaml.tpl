  # ${H_ID} ${H_HOSTNAME} (${H_ROLE}) - one NIC (MAC_1), static address, untagged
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
            next-hop-interface: ${H_NIC_1}
            table-id: 254
