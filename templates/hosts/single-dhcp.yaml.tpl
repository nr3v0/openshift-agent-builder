  # ${H_ID} ${H_HOSTNAME} (${H_ROLE}) - one NIC (MAC_1), address, gateway and DNS from DHCP
  - hostname: ${H_HOSTNAME}
    role: ${H_ROLE}
    rootDeviceHints:
      ${H_ROOT_HINT}
  # Give the MAC a DHCP reservation: the rendezvous IP and the DNS records must stay true.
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
            dhcp: true
          ipv6: { enabled: false }
