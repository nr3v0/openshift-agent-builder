# The hand-off: one Application that points Argo CD at your repository. Everything past the local
# baseline (operators, networks, VMs, policies) belongs there, not in this builder.
# Automated sync with self-heal, prune OFF: deleting a file from Git should not delete storage or
# an operator from a cluster until you have decided that it should.
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${CLUSTER_NAME}-root
  namespace: openshift-gitops
spec:
  project: default
  source:
    repoURL: ${GITOPS_REPO_URL}
    path: ${GITOPS_REPO_PATH}
    targetRevision: ${GITOPS_REPO_REVISION}
  destination:
    server: https://kubernetes.default.svc
  syncPolicy:
    automated:
      prune: false
      selfHeal: true
