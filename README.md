# Zenda CI/CD + GitOps Assignment

Spring Boot REST API → Docker → GitHub Actions → Kubernetes (kind) → Argo CD (auto-sync).

```
git push ─► GitHub Actions: mvn verify ─► docker build/push (Docker Hub)
                 │
                 └─► commits new image tag into k8s/deployment.yaml
                                   │
          Argo CD (in cluster) polls the repo ─► auto-sync ─► Deployment (2 pods) ─► Service :30080 ─► localhost:8081
```

## Layout
| Path | Purpose |
|---|---|
| `src/` | Spring Boot 2.7 app (`/`, `/api/health`, `/api/info`, `/actuator/health`) |
| `Dockerfile`, `.dockerignore` | Multi-stage, layered, non-root JRE-alpine image |
| `.github/workflows/ci.yml` | Build, test, push image, bump tag in Git |
| `k8s/` | Deployment (2 replicas, probes), NodePort Service, kind config |
| `argocd/application.yaml` | Argo CD Application with `automated` sync (prune + selfHeal) |
| `screenshots/` | Evidence of each step |

## 1. Run locally
```bash
mvn spring-boot:run            # http://localhost:8080  and  /api/health
mvn verify                     # tests
```

## 2. Docker
```bash
docker build -t aditya493/zenda-app:local .
docker run --rm -p 8080:8080 aditya493/zenda-app:local
docker login && docker push aditya493/zenda-app:local
```

## 3. CI/CD (GitHub Actions)
Repo → Settings → Secrets and variables → Actions, add:
- `DOCKERHUB_USERNAME` = `aditya493`
- `DOCKERHUB_TOKEN` = Docker Hub access token (Account Settings → Security)

The workflow runs on every push to `main` (or manually via *Run workflow*). No credentials are stored in the repo. It pushes `:<sha>` and `:latest`, then commits the new tag to `k8s/deployment.yaml` (`[skip ci]` avoids a loop).

## 4. Kubernetes (kind, free)
```bash
brew install kind kubectl
kind create cluster --name zenda --config k8s/kind-config.yaml
kubectl create namespace zenda
kubectl apply -n zenda -f k8s/deployment.yaml -f k8s/service.yaml   # manual deploy
kubectl get pods,svc -n zenda
```
The kind config maps NodePort 30080 → `http://localhost:8081`.

## 5. GitOps (Argo CD)
```bash
kubectl create namespace argocd
kubectl apply -n argocd --server-side -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl apply -f argocd/application.yaml
# UI
kubectl -n argocd port-forward svc/argocd-server 8443:443
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d   # user: admin
```
Argo CD pulls `k8s/` from `main` and auto-syncs with prune and self-heal. If you did the manual deploy in step 4, delete it first (`kubectl delete ns zenda`) so Argo CD owns the resources.

## 6. Verify
- Browser: http://localhost:8081
- `curl localhost:8081/api/health` → `{"status":"UP",...}`
- Refresh `/api/info` to see different pod names (load balancing).
- Change code → push → Actions → new tag committed → Argo CD syncs automatically.
