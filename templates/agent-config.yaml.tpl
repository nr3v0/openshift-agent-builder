# agent-config.yaml.tpl - everything except the hosts. scripts/render-agent-config.sh appends one
# rendering of templates/hosts/<layout>.yaml.tpl per BMnn block, so adding a node is adding an env
# block, not copying a stanza. It then sets additionalNTPSources, the DNS servers, minimalISO and
# bootArtifactsBaseURL with yq.
apiVersion: v1beta1
kind: AgentConfig
metadata:
  name: ${CLUSTER_NAME}
rendezvousIP: ${AGENT_RENDEZVOUS_IP}
hosts:
