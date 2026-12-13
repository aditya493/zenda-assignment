# Zenda CI/CD + GitOps Assignment

A Spring Boot REST API that is containerised with Docker, built and published by
GitHub Actions, deployed to Kubernetes (kind), and kept in sync from Git by Argo CD.

![Zenda homepage](screenshots/09-application-homepage.png)

## Architecture

```
developer ── git push ──► GitHub (main)
                             │
                             ▼
                   GitHub Actions (ci.yml)
                   1. mvn verify  (build + unit tests)
                   2. docker build  (multi-arch amd64 + arm64)
                   3. docker push   ──► Docker Hub  aditya493/zenda-app:<git-sha>
                   4. commit new image DIGEST into k8s/kustomization.yaml  [skip ci]
                             │
                             ▼
                   Git repo (k8s/ = desired state)
                             ▲  polls every ~3 min, auto-sync + prune + self-heal
                             │
                   Argo CD (namespace: argocd)
                             │ applies
                             ▼
              kind cluster ─ namespace: zenda
              Deployment (2 pods) ─► Service NodePort 30080 ─► http://localhost:8081
```

Argo CD pulls from Git. The pipeline never needs cluster credentials, so a cluster on
a laptop works fine.

## Repository layout

| Path | Purpose |
|---|---|
| `src/main/java/...` | Spring Boot 2.7.18 app (`ApiController`, `ZendaApplication`) |
| `src/main/resources/static/` | Homepage (`index.html`) and Zenda logo |
| `src/test/java/...` | Unit/integration tests (MockMvc) |
| `pom.xml` | Maven build (Java 17) |
| `Dockerfile`, `.dockerignore` | Multi-stage, layered, non-root runtime image |
| `.github/workflows/ci.yml` | CI/CD pipeline (GitHub Actions) |
| `k8s/deployment.yaml` | Deployment: 2 replicas, limits, probes. Image is a placeholder (`zenda-app`) |
| `k8s/kustomization.yaml` | Injects the real image name + immutable `sha256` digest. **Rewritten by CI on every build** |
| `k8s/service.yaml` | NodePort Service (80 → 8080, nodePort 30080) |
| `kind/kind-config.yaml` | kind cluster config (maps NodePort 30080 → `localhost:8081`) |
| `argocd/application.yaml` | Argo CD `Application` with automated sync (prune + selfHeal) |
| `argocd/ui-banner.yaml` | Optional "ZENDA" banner for the Argo CD UI |
| `screenshots/` | Labelled evidence of every step |

## Endpoints

| Endpoint | Description |
|---|---|
| `/` | Homepage with Zenda logo, live health status and pod name |
| `/api/health` | `{"status":"UP","timestamp":"..."}` |
| `/api/info` | App name, version and serving pod (refresh to see load balancing) |
| `/actuator/health/liveness`, `/actuator/health/readiness` | Kubernetes probes |

---

## Prerequisites

| Tool | Used for | macOS install |
|---|---|---|
| Git + a GitHub account | source control, Actions | preinstalled / github.com |
| Docker Hub account | image registry | hub.docker.com |
| Docker (Docker Desktop **or** Colima) | build images, run kind | `brew install colima docker && colima start` |
| kubectl | talk to the cluster | `brew install kubectl` |
| kind | local Kubernetes | `brew install kind` |
| JDK 17+ and Maven (optional) | run the app without Docker | `brew install maven` |

Everything used here is free.

## Step 1 – Run the app locally

```bash
mvn verify                  # compile + run tests
mvn spring-boot:run         # app on http://localhost:8080
curl localhost:8080/api/health
```

## Step 2 – Build and run the Docker image locally

```bash
docker build -t aditya493/zenda-app:local .
docker run --rm -p 8080:8080 aditya493/zenda-app:local
```

The image is a multi-stage build: Maven compiles in the first stage, and only the
layered jar is copied into a slim `eclipse-temurin:17-jre-jammy` runtime that runs as a
non-root user. The base image is multi-arch, so it runs on Apple Silicon and on x86.

Manual push (CI does this automatically):

```bash
docker login
docker push aditya493/zenda-app:local
```

## Step 3 – Configure the CI/CD pipeline (GitHub Actions)

1. Create a Docker Hub **access token** (Account Settings → Security → New Access Token,
   permission *Read & Write*).
2. In the GitHub repo go to **Settings → Secrets and variables → Actions → Secrets**
   and add two *repository secrets* (they must be **Secrets**, not Variables):

   | Name | Value |
   |---|---|
   | `DOCKERHUB_USERNAME` | `aditya493` |
   | `DOCKERHUB_TOKEN` | the access token from step 1 |

3. Push to `main`, or open **Actions → CI/CD → Run workflow**.

The pipeline (`.github/workflows/ci.yml`) runs on every push to `main` and on manual
dispatch. It ignores changes that only touch `k8s/`, `argocd/`, `screenshots/` or `*.md`.
Its steps:

1. Checkout, set up Java 17 with Maven cache.
2. `mvn verify` – build and run tests.
3. Set up QEMU and Buildx, log in to Docker Hub with the secrets.
4. Build and push `aditya493/zenda-app:<commit-sha>` and `:latest` for `linux/amd64`
   and `linux/arm64`.
5. Run `kustomize edit set image` to write the pushed image's **sha256 digest** (the content
   hash, taken from the build step's output) into `k8s/kustomization.yaml`, then commit it back
   with `[skip ci]` (this prevents a build loop). This commit is the GitOps trigger.
   The Deployment never contains a registry, username or tag, and a digest cannot be re-pointed.

No credentials are stored in the repository. Secrets exist only in GitHub.

## Step 4 – Create the Kubernetes cluster (kind)

```bash
kind create cluster --name zenda --config kind/kind-config.yaml
kubectl cluster-info --context kind-zenda
kubectl get nodes
```

The kind config maps container port 30080 to `localhost:8081`, which is how the browser
reaches the NodePort Service.

### Optional: deploy manually with kubectl

Only needed to demonstrate a plain `kubectl apply` (Argo CD does this for you in step 5):

```bash
kubectl create namespace zenda
kubectl apply -n zenda -k k8s        # -k = render with Kustomize (injects the image digest)
kubectl kustomize k8s | grep image:  # preview the final image reference
kubectl get pods,svc -n zenda
```

Use `-k` (Kustomize), not `-f k8s/deployment.yaml`: the Deployment alone only has a
placeholder image. If you plan to use Argo CD, remove the manual deployment
first with `kubectl delete ns zenda`, so Argo CD owns the resources.

## Step 5 – Install Argo CD and enable GitOps

```bash
kubectl create namespace argocd
kubectl apply -n argocd --server-side \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl -n argocd rollout status deploy/argocd-server

# register the app – Argo CD now watches k8s/ on branch main
kubectl apply -f argocd/application.yaml
```

`argocd/application.yaml` essentials:

```yaml
source:
  repoURL: https://github.com/aditya493/zenda-assignment.git
  targetRevision: main
  path: k8s
destination:
  server: https://kubernetes.default.svc
  namespace: zenda
syncPolicy:
  automated: { prune: true, selfHeal: true }   # auto-sync from Git
  syncOptions: [CreateNamespace=true]
```

- `automated` – changes in Git are applied without clicking Sync.
- `prune` – resources removed from Git are removed from the cluster.
- `selfHeal` – manual drift in the cluster is reverted to match Git.

### Open the Argo CD UI

```bash
kubectl -n argocd port-forward svc/argocd-server 8443:443      # keep running
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath='{.data.password}' | base64 -d; echo              # admin password
```

Browse to https://localhost:8443 (accept the self-signed certificate) and log in as
`admin`.

Optional "ZENDA" banner across the top of the UI:

```bash
kubectl patch cm argocd-cm -n argocd --patch-file argocd/ui-banner.yaml
kubectl rollout restart deploy/argocd-server -n argocd
```

## Step 6 – Verify end to end

```bash
kubectl get nodes                        # cluster node (no namespace)
kubectl get ns                           # argocd, zenda, kube-system, ...
kubectl get applications -n argocd       # zenda-app   Synced   Healthy
kubectl get pods -n zenda                # 2 pods, 1/1 Running
kubectl get svc  -n zenda                # NodePort 80:30080/TCP
curl localhost:8081/api/health           # {"status":"UP",...}
```

Then open <http://localhost:8081> in a browser. Refresh `/api/info` several times and
the `pod` value alternates between the two replicas.

### Test the full GitOps loop

1. Change something visible, e.g. the heading in `src/main/resources/static/index.html`.
2. `git commit` and `git push`.
3. GitHub Actions builds the image and commits the new digest to `k8s/kustomization.yaml`.
4. Argo CD detects the commit (within ~3 min), syncs, and performs a rolling update:
   `kubectl get pods -n zenda -w`.
5. Hard-refresh the browser to see the change. Run `git pull --rebase` locally
   afterwards to pick up the bot's commit.

### Test self-healing

```bash
kubectl scale deploy zenda-app -n zenda --replicas=1
kubectl get pods -n zenda -w        # Argo CD restores 2 replicas
```

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Actions fails at *Build and push image* with `no match for platform in manifest` | The base image has no arm64 variant. Use a multi-arch base such as `eclipse-temurin:17-jre-jammy` (already done) |
| Actions fails at Docker login | `DOCKERHUB_USERNAME` / `DOCKERHUB_TOKEN` missing, or created as Variables instead of Secrets |
| Pods `ImagePullBackOff` | Image not pushed yet, or the Docker Hub repo is private. Make it public or add an image pull secret |
| `localhost:8081` refuses connection | Cluster was created without `kind/kind-config.yaml`. Recreate with `kind delete cluster --name zenda` and step 4 |
| Argo CD shows *OutOfSync* | Wait for the poll (~3 min) or click **Refresh**. Check `repoURL` and the branch name |
| Argo CD UI not reachable | The `port-forward` command stopped; restart it |
| `kubectl: command not found` | `export PATH=/opt/homebrew/bin:$PATH` |

## Clean up

```bash
kind delete cluster --name zenda
colima stop            # if using Colima
```

## Screenshots

All screenshots carry a visible timestamp (browser/menu bar clock or `date` output).

| # | Requirement | File |
|---|---|---|
| 1 | Application running on localhost:8081 | [`01-springboot-app-running-localhost-8081.png`](screenshots/01-springboot-app-running-localhost-8081.png) |
| 2 | Build output (Maven `BUILD SUCCESS` in CI) | [`02-build-maven-build-success.png`](screenshots/02-build-maven-build-success.png) |
| 3 | Docker image build and push to Docker Hub | [`03-docker-build-and-push-to-dockerhub.png`](screenshots/03-docker-build-and-push-to-dockerhub.png) |
| 4 | CI/CD pipeline run, all steps green | [`04-cicd-pipeline-all-steps-success.png`](screenshots/04-cicd-pipeline-all-steps-success.png) |
| 5 | `kubectl apply` command and output | [`05-kubectl-apply-output.png`](screenshots/05-kubectl-apply-output.png) |
| 6 | `kubectl get pods` | [`06-kubectl-get-pods.png`](screenshots/06-kubectl-get-pods.png) |
| 7 | `kubectl get svc` | [`07-kubectl-get-svc.png`](screenshots/07-kubectl-get-svc.png) |
| 8 | Argo CD: Healthy and Synced | [`08-argocd-synced-healthy.png`](screenshots/08-argocd-synced-healthy.png) |
| 9 | Application homepage in browser | [`09-application-homepage.png`](screenshots/09-application-homepage.png) |
| 10 | `/api/health` response | [`10-api-health-endpoint.png`](screenshots/10-api-health-endpoint.png) |

![Argo CD](screenshots/08-argocd-synced-healthy.png)
