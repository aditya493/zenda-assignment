# Zenda Assignment – Review Session Notes

Personal prep notes for explaining the project. Read Part 1 first, then practise Part 2 (the
demo) and Part 4 (the questions). Part 5 lists the weak spots so nothing catches me off guard.

---

## Part 0 – The 60-second version (memorise this)

> "I built a small Spring Boot REST API and made it deploy itself. When I push code to GitHub,
> GitHub Actions builds it, runs the tests, builds a Docker image and pushes it to Docker Hub
> tagged with the commit ID. The pipeline then writes that new tag into the Kubernetes manifest
> in Git. Argo CD, running inside my kind cluster, watches that Git repo, sees the change and
> rolls out the new version on its own. So Git is the single source of truth. Nobody runs
> kubectl to deploy, and the pipeline never needs access to the cluster."

The key idea is **CI builds, Git records what should run, and Argo CD makes the cluster match Git**.

---

## Part 1 – What we did, step by step

### Step 0 – Check the machine
**Goal:** know what was missing before building anything.

- Machine: MacBook (Apple Silicon, arm64), macOS.
- Found **installed**: git, the Docker command-line client.
- Found **missing**: Maven, kubectl, kind, GitHub CLI (`gh`). Java was not usable.
- The Docker client was installed, but the Docker engine was not running. This Mac uses
  **Colima** (a lightweight engine that runs Docker inside a small Linux VM), and Colima was off.

**Why it matters:** the assignment needs five things working together. Checking first avoided
surprises halfway through.

### Step 1 – Write the project files
All the code and config was written first, because the Docker build runs Maven inside the
container and doesn't need Java installed on the Mac.

| File | What it does |
|---|---|
| `pom.xml` | Maven build file. Spring Boot **2.7.18**, Java **17**, with the web and actuator libraries and test support |
| `ZendaApplication.java` | Entry point of the Spring Boot app |
| `ApiController.java` | The REST endpoints `/api/health` and `/api/info` |
| `ApiControllerTest.java` | 3 tests: health returns UP, info returns the app name, homepage is served |
| `application.properties` | Port, app name, and turns on the Kubernetes health probes |
| `static/index.html` | The homepage. It calls the API and shows health and the pod name |
| `Dockerfile`, `.dockerignore` | How to build the container image, and what to leave out of it |
| `k8s/deployment.yaml`, `k8s/service.yaml` | Kubernetes definition of the app and how to reach it |
| `k8s/kind-config.yaml` | Cluster setting that exposes the app on `localhost:8081` |
| `.github/workflows/ci.yml` | The CI/CD pipeline |
| `argocd/application.yaml` | Tells Argo CD which Git folder to deploy and how |
| `.gitignore` | Keeps secrets, logs and build output out of Git |

### Step 2 – Install the missing tools
Ran with Homebrew:

```
brew install kubectl kind gh maven
colima start --cpu 4 --memory 6
```

- **kubectl** – the command-line tool for talking to any Kubernetes cluster.
- **kind** ("Kubernetes IN Docker") – creates a real Kubernetes cluster where each "node" is a
  Docker container. Free, fast, and runs offline on a laptop.
- **gh** – GitHub's command-line tool. I ended up not needing it, because pushes worked with the
  credentials already stored on the Mac.
- **maven** – brought a JDK with it, so I could build and test locally.
- **colima start** – started the Docker engine with 4 CPUs and 6 GB RAM, enough for kind plus Argo CD.

### Step 3 – Prove the app builds and the tests pass
Ran `mvn verify`. It compiled the code, ran the 3 tests, and produced `zenda-app-1.0.0.jar`.
Result: **tests pass**.

*Detail to know:* the Mac's JDK is newer (27), but the project is set to compile for Java 17, so
the output matches what the Docker image runs.

### Step 4 – Decide how to keep everything free
I was asked whether this could all be free, and the answer was yes. Choices made:

| Need | Choice | Cost |
|---|---|---|
| Kubernetes | **kind** on my laptop | free |
| Registry | **Docker Hub** (free tier) | free |
| CI/CD | **GitHub Actions** (free for public repos) | free |
| GitOps | **Argo CD** (open source) | free |
| Git hosting | **GitHub**, public repo | free |

I considered a free cloud VM (Oracle Always Free with k3s) for a public URL. I skipped it because
it needs a credit card and ARM capacity is sometimes unavailable. The assignment only requires the
app to be reachable in a browser, and `localhost:8081` meets that.

### Step 5 – Create the cluster and install Argo CD

```
kind create cluster --name zenda --config k8s/kind-config.yaml
kubectl create namespace argocd
kubectl apply -n argocd --server-side -f <argo-cd install.yaml from the official repo>
```

- The kind config contains `extraPortMappings`: container port **30080 → host port 8081**. This is
  what lets the browser reach a service inside the cluster.
- `--server-side` is used because Argo CD's definitions are large and the normal apply can hit a
  size limit.
- Verified with `kubectl get pods -n argocd`. All Argo CD components were Running.

### Step 6 – Push to GitHub and the first pipeline failure
- Created the repo and pushed 6 commits (feature, build, deploy, CI, GitOps, docs). I used
  separate, meaningful commit messages, as the assignment asked.
- **The first pipeline run failed** at *Build and push image*. The error:
  `no match for platform in manifest` for `eclipse-temurin:17-jre-alpine`.
- **Cause:** the workflow builds for two CPU types (**amd64** for normal servers, **arm64** for my
  Mac). The Alpine variant of that Java image doesn't exist for arm64.
- **Fix (3 changes):**
  1. Runtime base image changed to `eclipse-temurin:17-jre-jammy`, which is multi-architecture.
  2. Alpine's `addgroup/adduser` became `groupadd/useradd` (Ubuntu syntax).
  3. Added QEMU emulation in the workflow and set the Maven stage to run on the runner's native
     platform (`--platform=$BUILDPLATFORM`), so only the small runtime stage is emulated.
- After the fix the run passed. **The log gave the exact reason, so I fixed it by reading it and not by guessing.**

### Step 7 – Secrets
Docker Hub login details are **not in the code**. They are stored as **GitHub Actions secrets**
(`DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN`). The workflow reads them with `${{ secrets.NAME }}`
and GitHub hides their values in logs (they show as `***`). The `.gitignore` also blocks
`.env`, key files and logs.

*Honest note:* during the session a personal access token was pasted in chat to allow a push.
It was used once, never saved in the remote URL or git config, and then revoked. The lesson is to
never share tokens in chat and to revoke any that are exposed.

### Step 8 – Register the app with Argo CD
Applied `argocd/application.yaml`. It says: watch repo `aditya493/zenda-assignment`, branch `main`,
folder `k8s`, and deploy into namespace `zenda`. It has `automated` sync with **prune** and
**selfHeal**. Argo CD created the `zenda` namespace and deployed **2 pods** plus the service.
Status: **Synced and Healthy**.

### Step 9 – Prove it works
- `localhost:8081` shows the homepage; `/api/health` returns `{"status":"UP"}`.
- Refreshing `/api/info` alternates between two pod names, which shows the Service load-balancing.

### Step 10 – Extras
- **Argo CD banner** reading "ZENDA – CI/CD GitOps Assignment" (via the `argocd-cm` setting, saved
  in `argocd/ui-banner.yaml`).
- **Zenda logo** added to the homepage. I pushed it as a **live GitOps test**: the pipeline built a
  new image, committed the new tag (`ci: deploy image 1672a08 [skip ci]`), and Argo CD rolled it
  out without anyone running kubectl. This is the strongest proof the loop works.

### Step 11 – Evidence and docs
- Screenshots were in a PDF; I extracted the 10 images and saved them with clear names in `screenshots/`.
- Wrote the README (architecture, prerequisites, six steps, GitOps and self-heal tests,
  troubleshooting, clean-up).
- Pushed. One push was rejected because the CI bot had committed in between; I ran
  `git pull --rebase` and pushed again.

---

## Part 2 – How to demo it live (about 5 minutes)

Have these ready: a terminal in the project folder, the Argo CD port-forward running
(`kubectl -n argocd port-forward svc/argocd-server 8443:443`), and a browser.

1. **Show the repo** on GitHub. Point at: `src/`, `Dockerfile`, `k8s/`, `argocd/`, `.github/workflows/`.
2. **Show the cluster:**
   ```
   kubectl get nodes
   kubectl get ns
   kubectl get pods -n zenda
   kubectl get svc -n zenda
   kubectl get applications -n argocd
   ```
3. **Show the app:** `localhost:8081`, then `/api/health`, then refresh `/api/info` to show two pod names.
4. **Show Argo CD** at `https://localhost:8443`: Healthy and Synced, click into the app to show the resource tree.
5. **Live GitOps change:** edit the heading in `index.html`, then `git commit` and `git push`.
   Show GitHub Actions running, then `kubectl get pods -n zenda -w` rolling over, then refresh the browser.
   (This takes about 5–8 minutes in total, so start it early or describe it using the earlier logo push.)
6. **Self-heal (30 seconds):**
   ```
   kubectl scale deploy zenda-app -n zenda --replicas=1
   kubectl get pods -n zenda -w
   ```
   Argo CD puts it back to 2.

---

## Part 3 – Key concepts in plain words

- **CI (continuous integration):** every push is automatically built and tested.
- **CD (continuous delivery/deployment):** the tested result is automatically released.
- **GitOps:** the desired state of the system lives in Git. A tool inside the cluster keeps the
  cluster equal to Git. Changing production means changing Git.
- **Push vs pull deployment:** in push, the pipeline logs into the cluster and applies changes
  (needs cluster credentials). In pull (what I used), the cluster fetches from Git, so no cluster
  credentials ever leave the cluster.
- **Pod:** the smallest unit in Kubernetes: one or more containers running together.
- **Deployment:** says "keep N copies of this pod running" and handles rolling updates.
- **Service:** a stable address in front of changing pods; it spreads traffic across them.
- **NodePort:** a Service type that opens a fixed port (30080) on each node.
- **Namespace:** a folder-like partition inside a cluster (`argocd`, `zenda`, `kube-system`).
- **Node:** a machine in the cluster. It has no namespace. In kind, the node is a Docker container.
- **Probes:** *readiness* decides when a pod may receive traffic; *liveness* decides when to restart it.
- **Multi-stage build:** one stage compiles (big, has Maven), the final stage only keeps what is needed to run (small).
- **Prune / selfHeal (Argo CD):** prune deletes cluster resources that were deleted from Git;
  selfHeal reverts manual changes made directly in the cluster.

---

## Part 4 – Questions I might be asked, and how to answer

### A. Overall design

**Q1. Explain the whole flow in your own words.**
> A push to `main` starts GitHub Actions. It runs `mvn verify`, builds a multi-arch Docker image,
> pushes it to Docker Hub tagged with the commit SHA, and then edits the image line in
> `k8s/deployment.yaml` and commits that back. Argo CD, installed in my kind cluster, polls the
> repo, sees the manifest changed, and applies it. Kubernetes then does a rolling update to the
> new image. I never run kubectl to deploy.

**Q2. Why GitOps? Why not just have the pipeline run `kubectl apply`?**
> With GitOps, Git is the single source of truth, so every change is reviewable and
> revertible with a `git revert`. The cluster pulls, so the CI system doesn't need cluster
> credentials, which is safer. And Argo CD keeps correcting drift, so nobody's manual change
> sticks. A push-based pipeline has no idea if the cluster is changed afterwards.

**Q3. Why Argo CD and not Flux?**
> Both satisfy the requirement. I chose Argo CD because of its web UI, which makes the sync and
> health state easy to see and show, and the single `Application` resource is easy to read.

**Q4. Why GitHub Actions rather than Jenkins?**
> It's free for public repos, needs no server to maintain, and lives next to the code. Jenkins
> would have meant running and securing my own server.

**Q5. Why kind?**
> It's free, runs on my laptop in Docker, starts in under a minute, and is a real Kubernetes
> cluster, so the same manifests would work on EKS, AKS or GKE. I wanted everything free.

**Q6. Is this production-ready?**
> The pattern is, but this setup isn't. It's a single-node local cluster with no ingress or TLS,
> no autoscaling, and no monitoring. The pattern (CI builds an immutable image, Git holds
> desired state, Argo CD syncs) is the same one used in production. See Part 5 for what I'd add.

### B. Spring Boot

**Q7. What endpoints does the app have?**
> `/` (homepage), `/api/health` (status UP with a timestamp), `/api/info` (app name, version, and
> the pod name), plus the Actuator probe endpoints `/actuator/health/liveness` and `/readiness`.

**Q8. Why does `/api/info` return the pod name?**
> It lets me prove load balancing. Refreshing shows different pod names, so I can see traffic
> being served by both replicas.

**Q9. Why a custom `/api/health` when Actuator already exists?**
> The assignment asks specifically for `/api/health`. Kubernetes uses the Actuator endpoints for
> its probes, because those report real readiness and liveness state.

**Q10. Which Spring Boot and Java versions?**
> Spring Boot 2.7.18 (the requirement is 2.7+) and Java 17.

**Q11. What do the tests do?**
> Three MockMvc tests that start the app context and check `/api/health` returns UP, `/api/info`
> returns the app name, and `/` is served. They run in CI with `mvn verify`, and a failure
> stops the pipeline before any image is pushed.

### C. Docker

**Q12. Explain your Dockerfile.**
> It's multi-stage. Stage 1 uses a Maven image to download dependencies (as a separate cached
> layer), compile, and split the jar into layers. Stage 2 uses a small JRE image, copies in only
> those layers, creates a non-root user, and runs the app with Spring's JarLauncher.

**Q13. Why multi-stage?**
> The final image contains no Maven, no source and no build tools. It's smaller and has a
> smaller attack surface.

**Q14. Why layered jars?**
> Dependencies rarely change, and my code changes often. Putting them in separate layers means a
> code change rebuilds and pushes only the small application layer, so builds and pulls are faster.

**Q15. Why copy `pom.xml` first and run `dependency:go-offline`?**
> Docker caches each step. If `pom.xml` hasn't changed, the dependency download is reused even
> when the source code changed.

**Q16. Why run as non-root?**
> If the app were compromised, the attacker wouldn't have root inside the container. It's a basic
> hardening step, and some clusters enforce it.

**Q17. What's in `.dockerignore`?**
> `target/`, `.git`, `k8s/`, `screenshots/`, docs and IDE files. These don't belong in the build
> context, and excluding them makes the build faster and the image cleaner.

**Q18. What went wrong with the image and how did you fix it?** *(likely favourite)*
> My first pipeline run failed. The log said `no match for platform in manifest` for the Alpine
> Java image, because Alpine had no arm64 version and I was building for both amd64 and arm64.
> I switched to `eclipse-temurin:17-jre-jammy`, which supports both, adjusted the user-creation
> commands for Ubuntu, and added QEMU to the workflow. The next run passed.

**Q19. Why build for arm64 at all?**
> My laptop is Apple Silicon, so the kind nodes run arm64. A cloud cluster would normally be
> amd64. Building both means the same image works in either place.

**Q20. Which registry and why?**
> Docker Hub: it's free, public images need no credentials to pull, and it's what most people
> expect.

### D. CI/CD pipeline

**Q21. Walk me through the workflow file.**
> Trigger: push to `main` or manual run, ignoring changes under `k8s/`, `argocd/`,
> `screenshots/` and markdown. Steps: checkout; set up Java 17 with a Maven cache; `mvn verify`;
> set up QEMU and Buildx; log in to Docker Hub with secrets; build and push the image with two
> tags; then update the manifest and commit it back.

**Q22. Why tag images with the commit SHA?**
> It's unique and immutable, so I always know exactly which code is running, I can roll back to
> any commit, and Kubernetes sees a real change and triggers a rollout. A tag like `latest` can
> change under you and gives Kubernetes no reason to redeploy.

**Q23. You also push `latest`. Why?**
> It's a convenience for anyone who wants to pull the newest image by hand. The manifest never
> uses it. The cluster always runs the SHA tag.

**Q24. What stops the pipeline from looping forever, since it commits to the repo?**
> Two things. The commit message includes `[skip ci]`, and the workflow ignores changes that only
> touch `k8s/`. Either one alone would break the loop.

**Q25. How are secrets handled?**
> Docker Hub username and token are GitHub Actions secrets, read as `${{ secrets.X }}`. They're
> masked in logs and are not in the repo. `.gitignore` excludes `.env`, keys and logs. I used an
> access token and not my password, so it can be revoked on its own.

**Q26. How does the pipeline trigger?**
> Automatically on every push to `main`, and manually from the Actions tab (`workflow_dispatch`).

**Q27. Why does the pipeline need `contents: write` permission?**
> Because the last step pushes the manifest change back to the repo. Without write permission the
> default token can't commit.

**Q28. Why run `mvn verify` in the workflow if Docker also builds the jar?**
> The workflow step is the quality gate: it runs the tests and fails fast. The Docker build skips
> tests (`-DskipTests`) to avoid running them twice, and only packages. If the tests fail, no
> image is pushed.

### E. Kubernetes

**Q29. Explain `deployment.yaml`.**
> 2 replicas of the container image, listening on 8080, with CPU and memory requests and limits,
> a readiness probe and a liveness probe, both pointing at the Actuator health endpoints.

**Q30. Why 2 replicas?**
> For availability: if one pod dies or is being updated, the other keeps serving. It also lets me
> show load balancing. The assignment asks for 2 or more.

**Q31. What are requests and limits?**
> A request is what the scheduler reserves for the pod. A limit is the hard cap. Requests make
> scheduling predictable, and limits stop one pod from starving others.

**Q32. Readiness vs liveness probe?**
> Readiness: "is this pod ready for traffic?" A failing pod is removed from the Service but not
> restarted. This covers startup. Liveness: "is it stuck?" A failure makes Kubernetes restart the
> container. I gave liveness a longer initial delay so a slow startup isn't killed.

**Q33. Why NodePort? Why not LoadBalancer or Ingress?**
> kind has no cloud load balancer, so NodePort is the simplest way to reach the app. With the
> kind port mapping, node port 30080 appears on `localhost:8081`. In a cloud cluster I'd use a
> LoadBalancer or an Ingress with TLS.

**Q34. How does `localhost:8081` reach the pod?**
> Browser → host port 8081 → (kind's `extraPortMappings`) the kind node container's port 30080 →
> the NodePort Service → one of the 2 pods on port 8080. The Service's `port` is 80 and
> `targetPort` is 8080.

**Q35. What's a namespace and which ones exist?**
> A logical partition in the cluster. `argocd` has Argo CD, `zenda` has my app, and `kube-system`
> has Kubernetes' own components. Nodes aren't namespaced, because they belong to the whole cluster.

**Q36. How do you check the pods, nodes and namespaces?**
> `kubectl get nodes`, `kubectl get ns`, `kubectl get pods -A` (all namespaces) or `-n zenda`.

**Q37. What happens during a rolling update?**
> Kubernetes starts a new pod with the new image, waits for its readiness probe to pass, and then
> terminates an old one, repeating until all pods are new. Traffic is never fully interrupted.

### F. Argo CD / GitOps

**Q38. Explain your Application manifest.**
> Source: my GitHub repo, branch `main`, folder `k8s`. Destination: the local cluster, namespace
> `zenda`. Sync policy is automated with prune and selfHeal, plus `CreateNamespace=true`.

**Q39. What do prune and selfHeal do? Show one.**
> Prune removes cluster resources that I've deleted from Git. SelfHeal undoes manual changes.
> Demo: scale the deployment to 1 replica with kubectl, and Argo CD returns it to 2.

**Q40. How does Argo CD notice changes? Is it instant?**
> By default it polls Git about every 3 minutes, so it isn't instant. It can be made immediate by
> adding a GitHub webhook, or I can click Refresh in the UI. I didn't add a webhook, because my
> cluster is on a laptop and GitHub can't reach it.

**Q41. Why does the Argo CD Application point at `k8s/` and not the whole repo?**
> Only the manifests belong in the cluster. The source code and docs shouldn't be treated as
> Kubernetes resources. `kind-config.yaml` is excluded in the Application, because it isn't a
> Kubernetes resource.

**Q42. Did you deploy with kubectl or Argo CD?**
> Argo CD does the real deployment. I did run `kubectl apply` for the deployment and service
> separately to produce the "apply" screenshot, and that showed `configured` because Argo CD had
> already deployed the same manifests. I also applied the Argo CD `Application` itself with
> kubectl, which is the one-time bootstrap step.

**Q43. How did you prove GitOps works?**
> I pushed the logo change. Without running kubectl, the pipeline built a new image, committed
> the new tag (`ci: deploy image 1672a08`), and Argo CD rolled the pods to the new image. The
> logo then appeared in the browser.

**Q44. How would you roll back?**
> `git revert` the manifest commit (or change the tag back) and push. Argo CD syncs the previous
> image. It's auditable, because the rollback is itself a Git commit. The UI's History and
> Rollback is also available but is only temporary while auto-sync is on.

**Q45. How does Argo CD access the repo?**
> The repo is public, so no credentials are needed. For a private repo I'd register a deploy key
> or token with Argo CD.

**Q46. Where does the Argo CD admin password come from?**
> Argo CD generates it at install and stores it in the secret `argocd-initial-admin-secret`. I
> read it with kubectl and decode it from base64 to log in. In real use I'd change it and set up SSO.

### G. Security

**Q47. What did you do about security?**
> No secrets in Git (GitHub secrets only), a token and not a password, a non-root container, a
> small base image, resource limits, and an `.gitignore` for sensitive files.

**Q48. What more would you add?**
> Image scanning (Trivy) in the pipeline, signed images, branch protection, a private registry
> with a pull secret, network policies, and SSO for Argo CD.

### H. Troubleshooting

**Q49. A pod is in `ImagePullBackOff`. What do you check?**
> `kubectl describe pod` to see the error. Usually the tag doesn't exist (the pipeline hasn't
> pushed it), a typo in the image name, or the repo is private without a pull secret.

**Q50. Argo CD shows OutOfSync. Why?**
> Either the poll interval hasn't elapsed (click Refresh), the repo URL or branch is wrong, or
> someone changed the cluster manually. With selfHeal on, it fixes itself.

**Q51. `localhost:8081` doesn't open.**
> Check the cluster was created with the kind config (the port mapping), that pods are Ready,
> and that the Service is NodePort 30080. A cluster created without the config needs to be recreated.

**Q52. The pipeline failed. What do you do?**
> Open the failing step's log. The last time, it was the arm64 base-image error, and the log
> named the image and the problem.

---

## Part 5 – Honest limitations (say these before they ask)

Saying these first shows understanding.

1. **Local cluster only.** The app is reachable only from my laptop. For a public URL I'd use a
   cloud cluster or a free VM with k3s, plus an Ingress and TLS.
2. **Single node, no autoscaling.** There's no HPA, no PodDisruptionBudget, and no monitoring or
   logging stack (Prometheus/Grafana).
3. **~3 minute sync delay.** A webhook would make it near-instant.
4. **The bot commits straight to `main`.** In a team I'd use a protected branch and a pull
   request, or a separate config repo, so the app repo isn't touched by automation.
5. **No security scanning** (Trivy/Snyk) and no image signing.
6. **Single environment.** Production-style would have dev/staging/prod overlays (Kustomize or Helm).
7. **Screenshot gaps:**
   - Screenshot 06 (`get pods`) shows one `zenda` pod; the live cluster has 2 (`kubectl get pods -n zenda`).
   - Screenshot 02 is the Maven build log from CI, not a local `docker build`; the Docker build and push is in screenshot 03.
   - Screenshots 01 and 09 are the same page, both on 8081.
8. **Argo CD itself was installed by hand.** The Argo CD `Application` was applied once with kubectl.
   A fully declarative setup would manage that too ("app of apps").

If asked "what would you do next?", answer:
> Add a webhook, move to Helm or Kustomize with dev and prod overlays, add Trivy scanning to the
> pipeline, put Prometheus and Grafana in, and move to a cloud cluster with an Ingress and TLS.

---

## Part 6 – Command cheat sheet

```bash
# cluster
kind create cluster --name zenda --config k8s/kind-config.yaml
kind get clusters
kubectl config current-context            # kind-zenda
kubectl get nodes -o wide
kubectl get ns
kubectl get pods -A

# app
kubectl get pods,svc -n zenda
kubectl describe pod <name> -n zenda
kubectl logs deploy/zenda-app -n zenda
kubectl rollout status deploy/zenda-app -n zenda
kubectl rollout history deploy/zenda-app -n zenda

# argo cd
kubectl get applications -n argocd
kubectl -n argocd port-forward svc/argocd-server 8443:443
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d

# test
curl localhost:8081/api/health
curl localhost:8081/api/info
kubectl scale deploy zenda-app -n zenda --replicas=1     # self-heal demo

# docker / maven
mvn verify
docker build -t aditya493/zenda-app:local .
docker images | grep zenda

# if the machine was restarted
colima start
kubectl config use-context kind-zenda
export PATH=/opt/homebrew/bin:$PATH
```

---

## Part 7 – Where each assignment requirement is met

| Requirement | Where |
|---|---|
| Spring Boot REST API with health endpoint, Maven | `src/`, `pom.xml`, `/api/health` |
| Optimised Docker image pushed to a registry | `Dockerfile` (multi-stage, layered, non-root) → Docker Hub `aditya493/zenda-app` |
| Automated pipeline on every commit | `.github/workflows/ci.yml` |
| Kubernetes deployment, 2+ pods, service exposure | `k8s/deployment.yaml` (2 replicas), `k8s/service.yaml` (NodePort) on kind |
| GitOps with auto-sync | `argocd/application.yaml` (`automated`, prune, selfHeal) |
| Verify in browser | `localhost:8081`, `/api/health` |
| No hardcoded secrets | GitHub secrets, `.gitignore` |
| 10+ screenshots | `screenshots/` (10 files) |
| README with instructions | `README.md` |
