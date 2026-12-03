# chrony.bu.tpl - /etc/chrony.conf with the NTP_SERVERS from the env file, one MachineConfig per role.
#
# additionalNTPSources in agent-config only covers the installer's live environment; this is what
# the installed nodes use. etcd is sensitive to clock skew between peers (two-node clusters most of
# all), so every node gets the same sources. scripts/render-day0.sh fills contents.inline.
variant: openshift
version: ${BUTANE_SPEC}
metadata:
  name: 99-${MC_ROLE}-chrony
  labels:
    machineconfiguration.openshift.io/role: ${MC_ROLE}
storage:
  files:
    - path: /etc/chrony.conf
      mode: 0644
      overwrite: true
      contents:
        inline: ""
