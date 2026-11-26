#!/bin/bash
# Build a kubeconfig that logs in as the github-deployer ServiceAccount.
#   bash 20-kubernetes-frontend-ingress/k8s/cicd/make-kubeconfig.sh k3s-dev weather > deployer.kubeconfig
# The output is a credential: never commit it, store it as a GitHub secret.
set -euo pipefail
CTX=${1:?usage: make-kubeconfig.sh CONTEXT NAMESPACE}
NS=${2:?usage: make-kubeconfig.sh CONTEXT NAMESPACE}
CLUSTER=$(kubectl config view --context "$CTX" --minify -o jsonpath='{.clusters[0].name}')
SERVER=$(kubectl config view --context "$CTX" --minify -o jsonpath='{.clusters[0].cluster.server}')
CA=$(kubectl config view --context "$CTX" --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')
TOKEN=$(kubectl --context "$CTX" -n "$NS" get secret github-deployer-token -o jsonpath='{.data.token}' | base64 -d)
cat <<KUBECONFIG
apiVersion: v1
kind: Config
clusters:
  - name: $CLUSTER
    cluster:
      server: $SERVER
      certificate-authority-data: $CA
users:
  - name: github-deployer
    user:
      token: $TOKEN
contexts:
  - name: deployer
    context:
      cluster: $CLUSTER
      user: github-deployer
      namespace: $NS
current-context: deployer
KUBECONFIG
