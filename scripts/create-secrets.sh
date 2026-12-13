#!/usr/bin/env bash
# Creates the two runtime secrets directly in the cluster. Nothing is written to disk or Git.
#   1. argocd/repo-zenda      -> lets Argo CD authenticate to the GitHub repo
#   2. zenda/dockerhub-regcred -> lets the nodes authenticate to Docker Hub when pulling the image
# Tokens are read from the environment, or prompted silently. Never pass them as command-line args.
set -euo pipefail

REPO_URL="https://github.com/aditya493/zenda-assignment.git"   # must match argocd/application.yaml
GH_USER="${GH_USER:-aditya493}"
DH_USER="${DH_USER:-aditya493}"

if [[ -z "${GH_TOKEN:-}" ]]; then read -rsp "GitHub token (read-only, Contents) : " GH_TOKEN; echo; fi
if [[ -z "${DH_TOKEN:-}" ]]; then read -rsp "Docker Hub access token (read-only): " DH_TOKEN; echo; fi
[[ -n "$GH_TOKEN" && -n "$DH_TOKEN" ]] || { echo "both tokens are required"; exit 1; }

kubectl config current-context
kubectl create namespace zenda --dry-run=client -o yaml | kubectl apply -f -

# 1) Argo CD repository credential. The label is what makes Argo CD pick it up.
#    Secret data goes through stdin (heredoc), so it never appears in `ps` output.
kubectl apply -f - <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: repo-zenda
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  type: git
  url: ${REPO_URL}
  username: ${GH_USER}
  password: ${GH_TOKEN}
YAML

# 2) Image pull secret for the app namespace
AUTH=$(printf '%s:%s' "$DH_USER" "$DH_TOKEN" | base64 | tr -d '\n')
kubectl apply -f - <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: dockerhub-regcred
  namespace: zenda
type: kubernetes.io/dockerconfigjson
stringData:
  .dockerconfigjson: '{"auths":{"https://index.docker.io/v1/":{"username":"${DH_USER}","password":"${DH_TOKEN}","auth":"${AUTH}"}}}'
YAML

unset GH_TOKEN DH_TOKEN AUTH
echo
kubectl get secret repo-zenda -n argocd --show-labels
kubectl get secret dockerhub-regcred -n zenda
echo "Done. Verify in Argo CD UI: Settings -> Repositories should show 'Successful'."
