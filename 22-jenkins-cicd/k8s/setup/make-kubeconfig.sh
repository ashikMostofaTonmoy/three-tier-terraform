#!/bin/bash
# Build a kubeconfig that logs in as the jenkins-deployer ServiceAccount
# (setup/deployer.yaml). Run by a cluster admin, README §7.1:
#   bash 22-jenkins-cicd/k8s/setup/make-kubeconfig.sh k3s-dev > jenkins-deployer.kubeconfig
# The output is a credential: never commit it (*.kubeconfig is in .gitignore).
# Upload it to Jenkins as a "Secret file" credential, then delete the file.
set -euo pipefail
CTX=${1:?usage: make-kubeconfig.sh CONTEXT}
NS=weather
CLUSTER=$(kubectl config view --context "$CTX" --minify -o jsonpath='{.clusters[0].name}')
SERVER=$(kubectl config view --context "$CTX" --minify -o jsonpath='{.clusters[0].cluster.server}')
CA=$(kubectl config view --context "$CTX" --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
TOKEN=$(kubectl --context "$CTX" -n "$NS" get secret jenkins-deployer-token -o jsonpath='{.data.token}' | base64 -d)
cat <<KUBECONFIG
apiVersion: v1
kind: Config
clusters:
  - name: $CLUSTER
    cluster:
      server: $SERVER
      certificate-authority-data: $CA
users:
  - name: jenkins-deployer
    user:
      token: $TOKEN
contexts:
  - name: deployer
    context:
      cluster: $CLUSTER
      user: jenkins-deployer
      namespace: $NS
current-context: deployer
KUBECONFIG
