# Zenda Assignment – Deep Dive (file by file, line by line)

Companion to `REVIEW-NOTES.md`. That file tells the story; this one explains **every file, every
line, what breaks if it is missing, what enterprises change, and the security view**.

Contents
1. The mental model (how the files connect)
2. `Dockerfile`
3. `.dockerignore`
4. `pom.xml` and `application.properties`
5. `k8s/deployment.yaml`
6. `k8s/service.yaml`
7. `k8s/kind-config.yaml`
8. `argocd/application.yaml` and `argocd/ui-banner.yaml`
9. `.github/workflows/ci.yml`
10. `.gitignore`
11. Trace one request from browser to pod
12. "What if we delete X?" quick table
13. What enterprises change (by area)
14. Security deep dive (what I did, the gaps, the fixes, hardened examples)
15. Advanced Q&A

---

## 1. The mental model

Three "worlds" and one glue:

| World | Files | Question it answers |
|---|---|---|
| **Build world** | `pom.xml`, `Dockerfile`, `.dockerignore`, `ci.yml` | How is source turned into a trusted, versioned image? |
| **Desired-state world (Git)** | `k8s/deployment.yaml`, `k8s/service.yaml` | What should be running in the cluster? |
| **Runtime world** | kind cluster, `kind-config.yaml`, Argo CD, pods | Where does it run, and who keeps it matching Git? |
| **Glue** | `argocd/application.yaml` + the `image:` line the pipeline edits | Connects Git to the cluster, and the pipeline to Git |

The only link between CI and the cluster is **one line of text** (`image: ...:<sha>`) in Git. That
is the heart of GitOps.

Label chain that must line up (most common source of "it deploys but nothing works"):

```
Deployment.spec.selector.matchLabels  ==  Deployment.spec.template.metadata.labels
Service.spec.selector                 ==  Pod labels  (app: zenda-app)
Service.targetPort (8080)             ==  containerPort / the port Spring listens on
Service.nodePort (30080)              ==  kind-config containerPort (30080)
kind hostPort (8081)                  ==  the URL in the browser (localhost:8081)
```

---

## 2. `Dockerfile` (20 lines)

Idea: **two stages**. Stage 1 is a big workshop (JDK + Maven) that builds the jar. Stage 2 is a small
shop that only contains what's needed to run it. Only stage 2 ships.

| Line | Instruction | What it does | If it is missing / wrong |
|---|---|---|---|
| 1 | `# ---- Stage 1: build ----` | Comment | Nothing |
| 2 | `FROM --platform=$BUILDPLATFORM maven:3.9-eclipse-temurin-17 AS build` | Starts from an image with **JDK 17 + Maven 3.9**. `AS build` names the stage so stage 2 can copy from it. `--platform=$BUILDPLATFORM` means "run this stage on the machine's native CPU type (amd64 on the GitHub runner), even when the target is arm64". The jar is pure Java, so it's identical for both. | Without `--platform`, the arm64 build would run Maven under **QEMU emulation**: slow (minutes longer) and sometimes crashes. Without a Maven/JDK image you'd have to install a build toolchain by hand. |
| 3 | `WORKDIR /workspace` | Sets the working directory (and creates it). All later relative paths are inside it. | Files land in `/` and paths get confusing. |
| 4 | `COPY pom.xml .` | Copies **only** the dependency descriptor first. | If you copied everything at once, step 5 would re-run on any source change (see next line). |
| 5 | `RUN mvn -B -q dependency:go-offline` | Downloads all dependencies and plugins into the image as their **own cached layer**. `-B` = batch mode (no interactive/colour noise), `-q` = quiet. | The build still works, but every code change re-downloads all dependencies. Builds go from seconds to minutes. |
| 6 | `COPY src ./src` | Now copy the source. This layer changes often, which is why it is after the dependency layer. | If placed before line 5, caching is lost. |
| 7–8 | `RUN mvn -B -q package -DskipTests && java -Djarmode=layertools -jar target/*.jar extract --destination target/layers` | Compiles and packages the executable jar. `-DskipTests` because CI already ran the tests in the previous step. `&&` chains the second command: Spring Boot's **layertools** unpacks the jar into folders (`dependencies`, `spring-boot-loader`, `snapshot-dependencies`, `application`). | Without `package`: no jar. Without the layer extraction: you'd ship one 20+ MB fat jar as a single layer, so every tiny code change re-uploads and re-pulls all of it. Without `-DskipTests` tests run twice (slower). |
| 10 | comment | | |
| 11 | `FROM eclipse-temurin:17-jre-jammy` | Starts stage 2 from a **JRE only** (no compiler, no Maven), Ubuntu 22.04 ("jammy") based. Multi-arch (amd64 + arm64). | If you stayed on the Maven image, the final image would be ~500 MB+ with build tools and source. Using `-alpine` fails for arm64 (the error we hit). |
| 12 | `RUN groupadd -r app && useradd -r -g app app` | Creates a **system group and user** named `app`. | Without it the app runs as **root** inside the container. |
| 13 | `WORKDIR /app` | Working dir for the runtime. | Cosmetic, but cleaner. |
| 14–17 | `COPY --from=build .../layers/X/ ./` (4 lines) | Copies each layer folder from stage 1 into the final image. **Order matters**: least-changing first (`dependencies`) → most-changing last (`application`). Docker caches each as a separate layer. | Wrong order wastes cache. Without `--from=build` Docker looks for files on your machine, not in stage 1, and fails. |
| 18 | `USER app` | Everything after this, including the running process, uses the non-root user. | Root in the container. If the app is compromised the attacker has root inside it (and a container escape is far more dangerous with root). |
| 19 | `EXPOSE 8080` | **Documentation only.** Tells people which port the app uses. It does not publish or open anything. | Nothing breaks. Publishing is done by `docker run -p` or Kubernetes. |
| 20 | `ENTRYPOINT ["java","-XX:MaxRAMPercentage=75","org.springframework.boot.loader.JarLauncher"]` | The start command. **Exec form** (JSON array) means `java` is PID 1 and receives stop signals directly → graceful shutdown. `-XX:MaxRAMPercentage=75` tells the JVM to use up to 75% of the **container's memory limit** for heap. `JarLauncher` is Spring Boot's launcher that understands the extracted layer layout. | Shell form (`ENTRYPOINT java ...`) starts `sh -c` as PID 1, which doesn't forward SIGTERM, so Kubernetes waits 30 s and then force-kills. Without `MaxRAMPercentage` the JVM only uses ~25% of the limit by default (wasted memory) or may misjudge memory. Without `JarLauncher` the app can't find its classes. |

**Things to be able to say about this Dockerfile**
- Cache trick: *pom first → dependencies → source → build*. Dependencies change rarely, so they're cached.
- `.dockerignore` keeps the build context small and secret-free.
- Honest gap: `USER app` is a **name**, not a number (see §14: Kubernetes can't verify a non-numeric
  user is non-root when `runAsNonRoot: true` is set). Enterprise images use a fixed numeric UID.
- Not pinned by digest and no `HEALTHCHECK` (Kubernetes ignores Docker HEALTHCHECK; it uses its own probes).

---

## 3. `.dockerignore`

The **build context** is the folder Docker sends to the build engine. This file removes things
from it.

| Line | Why it's excluded | If missing |
|---|---|---|
| `target/` | Local build output; the image builds its own | Slower upload of context, risk of stale artefacts |
| `.git/` | Whole history; large and may contain old secrets | Bigger context; secrets in history become reachable inside the build |
| `.github/` | Pipeline files aren't needed at runtime | Noise |
| `k8s/`, `argocd/` | Deployment config isn't part of the app | Noise |
| `screenshots/` | Several MB of images | Slow builds |
| `*.md` | Docs | Noise |
| `.idea/`, `*.iml` | IDE files | Noise |
| `.env` | **Local secrets**. Critical line. | A copied `.env` could be baked into an image layer and published to Docker Hub |

Note: my Dockerfile only copies `pom.xml` and `src`, so most of this is a safety net and a speed-up.
It protects you if someone later writes `COPY . .`.

---

## 4. `pom.xml` and `application.properties`

### `pom.xml`
| Part | What it does | If missing |
|---|---|---|
| `<parent> spring-boot-starter-parent 2.7.18` | Inherits a **bill of materials**: tested, compatible versions of ~hundreds of libraries, plus sane plugin defaults | You'd have to specify every dependency version yourself and risk incompatibilities |
| `<java.version>17</java.version>` | Compile for Java 17 even though my Mac has a newer JDK. Output matches the container runtime | Might compile for the wrong version → `UnsupportedClassVersionError` at runtime |
| `spring-boot-starter-web` | Embedded Tomcat + Spring MVC (REST) | No web server, so no REST API |
| `spring-boot-starter-actuator` | Production endpoints, incl. health probes | No `/actuator/health/*`, so Kubernetes probes would fail |
| `spring-boot-starter-test` (scope `test`) | JUnit, MockMvc. Not included in the final jar | Tests can't compile |
| `spring-boot-maven-plugin` | **Repackages** the plain jar into an executable "fat" jar and supports layertools | Plain jar that cannot run with `java -jar` |
| `<layers><enabled>true` | Layered jar. (Enabled by default since Boot 2.4; I set it explicitly for clarity) | Dockerfile's `layertools extract` would fail on a non-layered jar |

### `application.properties`
| Line | Meaning | If missing |
|---|---|---|
| `server.port=${PORT:8080}` | Listen on env var `PORT`, default 8080. `${X:default}` syntax | Default is still 8080; only flexibility is lost |
| `spring.application.name=zenda-app` | Name used in logs/metrics | Cosmetic |
| `app.version=${APP_VERSION:1.0.0}` | Version shown by `/api/info`; can be overridden via env var (e.g. injected by Kubernetes) | `/api/info` falls back to the default in the code |
| `management.endpoints.web.exposure.include=health,info` | Only expose these two actuator endpoints over HTTP | Default is also `health` only; exposing `*` (e.g. `env`, `heapdump`) is a **classic security hole** |
| `management.endpoint.health.probes.enabled=true` | Enables `/actuator/health/liveness` and `/readiness` | Kubernetes only auto-enables when it detects it is running in K8s; setting it explicitly makes local runs and Docker behave the same |

---

## 5. `k8s/deployment.yaml` (33 lines)

A **Deployment** manages a **ReplicaSet**, which manages **Pods**. You declare "I want 2 copies of
this container" and Kubernetes keeps it true and handles rolling updates.

| Lines | Field | Meaning | If missing / wrong |
|---|---|---|---|
| 1 | `apiVersion: apps/v1` | API group + version for Deployments | `no matches for kind "Deployment"` error |
| 2 | `kind: Deployment` | The object type | Different behaviour (a bare Pod is not self-healing) |
| 3–6 | `metadata.name: zenda-app`, `labels: app: zenda-app` | Object name (unique per namespace). Labels on the **Deployment itself** for filtering (`kubectl get deploy -l app=zenda-app`) | Name is required. These labels are not used for pod selection |
| 7–8 | `spec.replicas: 2` | Desired number of pods | Default is 1 → no redundancy |
| 9–11 | `selector.matchLabels: app: zenda-app` | How the Deployment recognises **its** pods | Required in `apps/v1`. Must equal template labels. **Immutable** after creation |
| 12–15 | `template.metadata.labels: app: zenda-app` | Labels stamped on each Pod. The Service also finds pods through them | Mismatch with selector → API rejects. Mismatch with Service selector → service has no endpoints |
| 17–18 | `containers: - name: zenda-app` | The container list (one container). Name is used in logs, `kubectl exec -c` | Required |
| 19 | `image: docker.io/aditya493/zenda-app:<sha>` | **registry / user / repo : tag**. **This is the line the pipeline rewrites** | Wrong tag → `ImagePullBackOff`. Using `:latest` means "which version is running?" is unanswerable |
| 20 | `imagePullPolicy: IfNotPresent` | Use the node's cached image if it has it | Default is `IfNotPresent` for fixed tags and `Always` for `:latest`. With unique SHA tags, `IfNotPresent` is safe and fast |
| 21–22 | `ports: containerPort: 8080` | Documents the port the container listens on. **Doesn't open anything**; the process listening is what matters | Nothing breaks, but tools and humans lose the hint |
| 23–25 | `resources.requests: cpu 100m, memory 256Mi` | **Guaranteed** minimum. The scheduler only places the pod on a node with that much free. `100m` = 0.1 CPU core | No requests → scheduler can pile pods onto one node; "BestEffort" QoS, evicted first under pressure |
| | `resources.limits: cpu 500m, memory 512Mi` | **Hard cap**. CPU above the limit is *throttled*. Memory above the limit → container is **OOMKilled** | No limits → one runaway pod can starve the node. (Enterprises enforce limits with `LimitRange`/`ResourceQuota`) |
| 26–29 | `readinessProbe` | HTTP GET `/actuator/health/readiness` on 8080. Wait 15 s before first check, then every 5 s. Fail → pod **removed from Service endpoints** (not restarted) | Without it, the pod gets traffic the moment the container starts, while Spring is still booting → 5xx errors, and rolling updates can **remove old pods before new ones are truly ready** → downtime |
| 30–33 | `livenessProbe` | HTTP GET `/actuator/health/liveness`. Wait 30 s, then every 10 s. After 3 consecutive failures (the default `failureThreshold`) the container is **restarted** | Without it, a hung/deadlocked JVM stays "Running" forever. Too aggressive (low delay) → restart loop during slow startup. Enterprises add a **startupProbe** to protect slow starters |

Defaults worth knowing: `timeoutSeconds: 1`, `failureThreshold: 3`, `successThreshold: 1`.

**Rolling update maths (why there's no downtime).** Default strategy is `RollingUpdate` with
`maxSurge: 25%` and `maxUnavailable: 25%`. For 2 replicas: surge rounds **up** to 1, unavailable
rounds **down** to 0. So Kubernetes starts a 3rd (new) pod, waits for its **readiness probe**, then
kills an old one, and repeats. Readiness is what makes this safe.

**No namespace in the file** is deliberate. The namespace comes from the Argo CD Application
(`destination.namespace: zenda`) or from `kubectl apply -n zenda`. The same file can be reused for
dev/staging/prod namespaces.

---

## 6. `k8s/service.yaml` (14 lines)

A Pod's IP changes every time it's recreated. A **Service** gives a stable name and IP and spreads
traffic over all matching, **Ready** pods.

| Lines | Field | Meaning | If missing / wrong |
|---|---|---|---|
| 1–2 | `apiVersion: v1`, `kind: Service` | Core API group (no group prefix) | Wrong kind/version → error |
| 3–6 | `name: zenda-app`, labels | The name becomes DNS: `zenda-app.zenda.svc.cluster.local` (other pods can call `http://zenda-app`) | Name required |
| 8 | `type: NodePort` | Exposes the service on a **fixed port on every node** (range 30000–32767) | Default `ClusterIP` = reachable only **inside** the cluster. `LoadBalancer` needs a cloud (kind has none). `Ingress` is the enterprise answer |
| 9–10 | `selector: app: zenda-app` | Which **pods** receive traffic (matches **Pod** labels, not Deployment labels) | **Mismatch = no endpoints.** `kubectl get endpoints zenda-app -n zenda` shows `<none>`, and requests hang/refuse. The #1 Service bug |
| 12 | `port: 80` | The Service's own port inside the cluster | Required |
| 13 | `targetPort: 8080` | The **container** port traffic is forwarded to | Defaults to the same as `port` (80). Nothing listens on 80 → connection refused |
| 14 | `nodePort: 30080` | Pins the node port. Must be 30000–32767 and **match** `kind-config.yaml` | If omitted, Kubernetes picks a random port, and my kind port mapping (30080) no longer lines up, so `localhost:8081` fails |

Not set (defaults): `protocol: TCP`, `sessionAffinity: None` (so each request can hit a different pod,
which is why refreshing `/api/info` alternates pod names), `externalTrafficPolicy: Cluster`.

How it works inside: the `kube-proxy` on each node programs rules (iptables/IPVS) so that traffic to
the Service IP/NodePort is DNAT'd to one of the pod IPs in the Service's **Endpoints** list. Only pods
passing the **readiness probe** are in that list. That's the link between probes and traffic.

---

## 7. `k8s/kind-config.yaml` (9 lines)

This file is **not a Kubernetes manifest**. It's configuration for the **kind tool**, used only
when creating the cluster. Argo CD never applies it (it's explicitly excluded in the Application).

| Line | Field | Meaning | If missing / wrong |
|---|---|---|---|
| 1 | comment | | |
| 2 | `kind: Cluster` | kind's own object type (not Kubernetes' `Cluster`) | Error |
| 3 | `apiVersion: kind.x-k8s.io/v1alpha4` | kind's config API version | Error |
| 4–5 | `nodes: - role: control-plane` | One node, acting as control plane. In a single-node kind cluster it also runs your workloads | Without a config at all you still get a working single-node cluster, but without the port mapping |
| 6 | `extraPortMappings:` | Like `docker run -p` for the node container. Kind nodes are Docker containers, so their ports aren't reachable from the Mac unless published | Without it `localhost:8081` refuses connections. The fallback is `kubectl port-forward` |
| 7 | `containerPort: 30080` | The port **inside the node container**, which must equal the Service `nodePort` | Mismatch → nothing answers |
| 8 | `hostPort: 8081` | The port on **your Mac** | The port you type in the browser. Pick a free one |
| 9 | `protocol: TCP` | Default is TCP anyway | |

Important facts:
- It's applied **only at creation** (`kind create cluster --config ...`). To change it you must
  **delete and recreate** the cluster (`kind delete cluster --name zenda`).
- Security note: by default the host port binds to `0.0.0.0` (all interfaces), so someone on the same
  Wi-Fi could reach the app. Adding `listenAddress: "127.0.0.1"` restricts it to your machine.
- Tidiness note: this file sits in `k8s/` for convenience, which is why the Argo CD Application has
  to exclude it. In a cleaner layout it would live in `infra/` or `kind/`.
- Multi-node: add more `- role: worker` entries to practise scheduling, spreading and node failure.

---

## 8. Argo CD files

### 8.1 `argocd/application.yaml` (22 lines)

An **Application** is a Custom Resource Definition (CRD) that Argo CD adds to Kubernetes. It's the
statement "make *this destination* look like *this path in Git*".

| Lines | Field | Meaning | If missing / wrong |
|---|---|---|---|
| 1 | `apiVersion: argoproj.io/v1alpha1` | Argo CD's API group | Error: unknown kind, unless Argo CD is installed |
| 2 | `kind: Application` | The Argo CD object type | |
| 4 | `name: zenda-app` | Shown as the tile name in the UI | Required |
| 5 | `namespace: argocd` | Where the **Application object** lives. Argo CD watches its own namespace | Created elsewhere, Argo CD **ignores** it by default |
| 7 | `project: default` | Argo CD "project": a policy boundary (allowed repos, destinations, resource kinds, RBAC). `default` allows everything | A named project is how enterprises limit blast radius (§14) |
| 9 | `repoURL` | Git repo to watch (public, so no credentials) | Wrong URL → "repository not found" / ComparisonError |
| 10 | `targetRevision: main` | Branch, tag or commit to track | Default `HEAD`. Production often pins to a **tag** or uses a release branch |
| 11 | `path: k8s` | Folder inside the repo containing the manifests | Without it Argo CD would try the repo root (code, docs...) |
| 12–13 | `directory.exclude: 'kind-config.yaml'` | Skip this file when rendering manifests | Without it Argo CD tries to apply `kind: Cluster` (not a Kubernetes kind) → **sync error "no matches for kind Cluster"** |
| 15 | `destination.server: https://kubernetes.default.svc` | The cluster to deploy to. This special address means **the cluster Argo CD itself runs in** | Other clusters must be registered first (`argocd cluster add`) |
| 16 | `destination.namespace: zenda` | Target namespace for resources that don't specify their own | Resources land in `default` |
| 17–20 | `syncPolicy.automated` | Sync with no human click when Git ≠ cluster | Without it: the app shows **OutOfSync** until someone clicks **Sync**. Some enterprises *prefer* this for production approval |
| 19 | `prune: true` | If a resource is deleted from Git, delete it from the cluster | Without it, deleted resources become **orphans**, silently still running |
| 20 | `selfHeal: true` | If someone changes the cluster by hand (e.g. `kubectl scale`), Argo CD reverts it | Without it, manual changes persist, and the app shows OutOfSync but isn't corrected until the next sync |
| 21–22 | `syncOptions: - CreateNamespace=true` | Argo CD creates namespace `zenda` if missing | Sync fails: `namespaces "zenda" not found` (unless created by hand) |

**How the loop actually works.**
1. **repo-server** clones the repo and renders the manifests in `path`.
2. **application-controller** compares *desired* (Git) with *live* (cluster).
3. Different → status **OutOfSync**. With `automated` it then applies the difference.
4. It re-checks about **every 3 minutes** (default `timeout.reconciliation`), or immediately on a
   **webhook**, or when you click **Refresh**.
5. It also evaluates **health** (Deployment available? pods ready?) → **Healthy / Progressing / Degraded**.

**Not set here (but common in real life):**
- `metadata.finalizers: [resources-finalizer.argocd.argoproj.io]`: without it, **deleting the
  Application does not delete the deployed resources** (they stay). With it, they're cascaded.
- `syncPolicy.retry`: back-off retries on transient failures.
- `ignoreDifferences`: ignore fields that other controllers change (e.g. `replicas` when an HPA scales).
- `revisionHistoryLimit`, notifications, sync waves/hooks (ordering, e.g. DB migration before app).

**Bootstrap caveat.** I applied this file **once by hand** with kubectl. From then on Argo CD manages
everything inside `k8s/`, but the Application object itself isn't managed by Git. The enterprise
answer is the **app-of-apps** pattern or an **ApplicationSet**: one root Application that, from Git,
creates all other Applications.

### 8.2 `argocd/ui-banner.yaml` (cosmetic)

A **patch** for Argo CD's own configuration ConfigMap `argocd-cm`.

| Line | Meaning |
|---|---|
| `data:` | The ConfigMap's key/value section |
| `ui.bannercontent` | The text shown |
| `ui.bannerpermanent: "true"` | Can't be dismissed |
| `ui.bannerposition: "top"` | Top of the page (also `bottom`) |

It's applied with `kubectl patch ... --patch-file` and needs a restart of `argocd-server` to take
effect (I did that). It is deliberately **outside `k8s/`**, so Argo CD doesn't try to deploy it into
the `zenda` namespace. If missing: nothing breaks, only the banner is gone.

---

## 9. `.github/workflows/ci.yml` (59 lines)

| Lines | Field | Meaning | If missing / wrong |
|---|---|---|---|
| 1 | `name: CI/CD` | Label in the Actions tab | Defaults to file name |
| 3–7 | `on: push: branches: [main]` | Run on every push to `main` | Pipeline never triggers automatically |
| 6 | `paths-ignore: ['k8s/**','argocd/**','screenshots/**','*.md']` | Don't run for pushes that only change those paths | The bot's own commit (touches `k8s/**`) would re-trigger the pipeline: **infinite loop**. Doc-only pushes would waste a build |
| 7 | `workflow_dispatch:` | Adds a **Run workflow** button (manual trigger) | Manual runs impossible (you can only re-run old runs) |
| 9–10 | `permissions: contents: write` | Gives the built-in `GITHUB_TOKEN` write access to the repo | The last step's `git push` fails with 403 (many repos default to read-only tokens) |
| 12–13 | `env: IMAGE: ${{ secrets.DOCKERHUB_USERNAME }}/zenda-app` | Defines the image name once for all steps | You'd repeat it everywhere. Note: GitHub **masks** the username in logs, which is why logs show `***/zenda-app` |
| 15–16 | `jobs: build-test-push:` | One job (one fresh VM) | |
| 17 | `runs-on: ubuntu-latest` | GitHub-hosted amd64 Linux VM, **new for every run** | Required |
| 19 | `actions/checkout@v4` | Clones the repo into the VM (and stores the token so `git push` works later) | No code to build |
| 21–25 | `actions/setup-java@v4` + `java-version: '17'` + `cache: maven` | Installs Temurin JDK 17; caches `~/.m2`, keyed on `pom.xml` | Runner's default Java may differ; no cache = re-download all dependencies every run |
| 27–28 | `mvn -B verify` | Compile → **run tests** → package → verification. **This is the quality gate**: a failure stops the pipeline **before any image is pushed** | Untested code gets shipped |
| 30 | `docker/setup-qemu-action@v3` | Registers CPU emulators so an amd64 VM can build **arm64** layers (the `RUN groupadd` in stage 2 executes under emulation) | arm64 build fails with `exec format error` |
| 32 | `docker/setup-buildx-action@v3` | Creates a Buildx builder (docker-container driver) needed for **multi-platform** builds and cache export | The default builder can't build multi-arch or export `gha` cache |
| 34–37 | `docker/login-action@v3` with `username`/`password` from `secrets.*` | Logs in to Docker Hub. Secrets are masked in logs | Push fails: `unauthorized`. Typing the token into the YAML would **leak it publicly** |
| 39–49 | `docker/build-push-action@v6` | Builds and pushes |  |
| 42 | `context: .` | Build context = repo root | |
| 43 | `push: true` | Upload to the registry. (`false` = build only) | Image only exists on the runner and vanishes |
| 44 | `platforms: linux/amd64,linux/arm64` | One tag → a **manifest list** pointing to both architectures. Each machine pulls the one for its CPU | Only amd64 → my Apple-silicon kind cluster would get `exec format error` |
| 45–47 | `tags:` `:${{ github.sha }}` and `:latest` | Two tags on the same image. The **SHA** (commit ID) is unique and immutable; `latest` is a convenience | No SHA tag → can't trace or roll back; K8s sees no change → no rollout |
| 48–49 | `cache-from/to: type=gha` | Stores build layers in GitHub's cache for faster next builds | Works without, just slower |
| 51–59 | **Update image tag step** | **The GitOps bridge** | Without it, Git never learns about the new image and Argo CD has nothing to deploy |
| 54 | `sed -i "s#image: .*zenda-app:.*#image: docker.io/${IMAGE}:${GITHUB_SHA}#" k8s/deployment.yaml` | Rewrites the `image:` line in place. `#` is used as the sed delimiter because the text has `/` | Fragile: a regex on text. (Better tools below) |
| 55–56 | `git config user.name/email` | Identity for the commit (the bot) | `git commit` fails: "Please tell me who you are" |
| 57 | `git add k8s/deployment.yaml` | Stage only that file | |
| 58 | `git commit -m "ci: deploy image ${GITHUB_SHA::7} [skip ci]" \|\| echo "nothing to commit"` | `${GITHUB_SHA::7}` = first 7 chars. `[skip ci]` makes GitHub **not start a workflow** for this commit. `\|\| echo` keeps the step green if nothing changed (a re-run of the same SHA) | Without the `\|\|` a re-run fails with "nothing to commit". Without `[skip ci]` the loop protection relies only on `paths-ignore` |
| 59 | `git push` | Pushes the bot commit to `main` | Argo CD never sees the change |

**Known weaknesses I can discuss openly:**
1. **Race condition:** if two pushes land close together, the second run's `git push` can be
   rejected (the branch moved). Fix: a `concurrency:` group so runs queue, and `git pull --rebase` before push.
2. **`sed` on YAML is brittle.** Use `kustomize edit set image` or `yq` instead.
3. **Bot pushes directly to `main`.** With branch protection that would be blocked; enterprises use a PR
   or a separate "config" repo (§13).
4. **`permissions: contents: write` is at workflow level**; least privilege would be job-level.
5. **Actions pinned by tag (`@v4`), not by commit SHA.** A moved tag = supply-chain risk (§14).
6. The "provenance" attestation that Buildx attached (visible as "attestation manifest" in the log)
   is a good supply-chain start, but there's no SBOM, scan or signature yet.

---

## 10. `.gitignore`

| Line | Why |
|---|---|
| `target/` | Build output, regenerated |
| `*.log`, `logs/` | Logs can contain tokens, personal data |
| `.idea/`, `*.iml`, `.vscode/` | IDE settings |
| `.DS_Store` | macOS metadata |
| `.env` | Local secrets |
| `*.pem`, `*.key` | Private keys and certs |
| `kubeconfig*` | Cluster credentials |
| `application-local.properties` | Developer-specific config that might hold secrets |

Missing → a careless `git add .` publishes secrets. **Remember:** `.gitignore` only prevents *future*
adds. A secret that was ever committed stays in history; you must **rotate the secret**, not just
delete the file. (A secret scanner like gitleaks, or GitHub secret scanning, is the safety net.)

---

## 11. Trace one request: browser → pod

`http://localhost:8081/api/health`

1. Browser connects to **127.0.0.1:8081** on the Mac.
2. Colima/Docker's published port (`hostPort 8081`, from `extraPortMappings`) forwards into the **kind node container** at **30080**.
3. Inside the node, **kube-proxy rules** for the Service's `nodePort 30080` pick one entry from the Service's **Endpoints** (only pods passing the **readiness probe**).
4. Traffic is forwarded to that **pod IP : 8080** (`targetPort`).
5. Tomcat in the Spring app routes to `ApiController.health()` → JSON `{"status":"UP", ...}`.
6. The reply returns the same way. Refresh → possibly the other pod (no session affinity).

---

## 12. "What if we delete X?" quick table

| Delete / change | Result |
|---|---|
| `readinessProbe` | Traffic hits booting pods → errors during deploys; rolling update isn't safe |
| `livenessProbe` | Hung pods never restart |
| `resources` | Pod can starve neighbours; first to be evicted |
| Service `selector` mismatch | No endpoints → app unreachable |
| `targetPort` | Defaults to 80 → connection refused |
| `nodePort` | Random port → kind mapping breaks |
| `extraPortMappings` | `localhost:8081` refuses; use `kubectl port-forward` |
| `directory.exclude` in Application | Sync error on `kind-config.yaml` |
| `CreateNamespace=true` | Sync fails if `zenda` doesn't exist |
| `automated` | Argo CD shows OutOfSync until you click Sync |
| `prune` | Deleted manifests leave orphan resources |
| `selfHeal` | Manual changes in the cluster persist |
| `[skip ci]` and `paths-ignore` | Pipeline commits → pipeline runs → loop |
| `permissions: contents: write` | `git push` step fails (403) |
| `docker/login-action` / secrets | `unauthorized` at push |
| QEMU step | arm64 build fails |
| SHA tag (only `latest`) | No rollout trigger, no traceability, no rollback |
| `.dockerignore` | Slower builds, risk of copying secrets in |
| `USER app` | Runs as root |
| `ENTRYPOINT` exec form | Slow, ungraceful shutdown |

---

## 13. What enterprises change (by area)

### Application and image
- **Distroless / minimal / "chainguard" base images**, pinned **by digest** (`@sha256:...`), rebuilt regularly for CVE fixes.
- Fixed **numeric non-root UID**, read-only root filesystem.
- **Jib** or **Cloud Native Buildpacks** (`spring-boot:build-image`) to build images without a Dockerfile.
- Externalised config: environment variables, ConfigMaps, profiles (`dev`, `prod`); **graceful shutdown** (`server.shutdown=graceful`); structured JSON logs; metrics via Micrometer/Prometheus.
- Enable `management.endpoint.health.show-details=never` publicly and put actuator on a **separate management port** not exposed by the Service.

### Packaging environments
- **Helm** (templates + values) or **Kustomize** (base + overlays) for dev/staging/prod: different replicas, resources, image tags, hostnames from one base.
- The pipeline updates `values.yaml` / `kustomization.yaml` (`kustomize edit set image`) instead of `sed`.
- Separate **config repo** from the **app repo**, so deployment changes don't trigger builds and app developers can't directly change prod.

### Workload reliability
- **HorizontalPodAutoscaler** (scale on CPU/custom metrics), **PodDisruptionBudget** (keep ≥N pods during node drains), **topologySpreadConstraints / podAntiAffinity** (spread across nodes/zones), **startupProbe**, explicit `strategy` (`maxUnavailable: 0`), `terminationGracePeriodSeconds` + `preStop` hook, **PriorityClass**.
- Multi-AZ, multi-node cluster, cluster autoscaler.

### Networking
- **Ingress controller** (NGINX/ALB/Traefik) or **Gateway API** instead of NodePort; **TLS** via cert-manager + Let's Encrypt/ACM; DNS via external-dns; WAF and rate limiting.
- **NetworkPolicies**: default-deny, then allow only needed flows. Optional **service mesh** (Istio/Linkerd) for mTLS between services.
- Service type `ClusterIP` behind the Ingress; no NodePorts in production.

### Config and secrets
- `ConfigMap` for non-secret config; Kubernetes `Secret` for secrets, but base64 is **not encryption**.
- Real solutions: **External Secrets Operator**, **HashiCorp Vault**, cloud secret managers (AWS Secrets Manager / Azure Key Vault / GCP Secret Manager), or **Sealed Secrets / SOPS** so encrypted secrets can live in Git. Enable **etcd encryption at rest**.

### Argo CD
- **AppProjects** with allowed repos/destinations/kinds; **RBAC + SSO (OIDC/SAML)**; disable the local `admin` account.
- **ApplicationSet** to generate apps per environment/cluster; **app-of-apps**; **sync waves & hooks**; **Argo CD Notifications** (Slack/Teams); **Argo CD Image Updater** to avoid CI writing to Git; **webhooks** for instant sync; **HA install**; manual sync (or approval) for prod, auto for dev; **Argo Rollouts** for canary/blue-green.
- Private repos via **deploy keys / GitHub App**; secrets plugin; resource tracking/health customisations.

### CI/CD pipeline
- **Branch protection** + required reviews + required status checks; PR-based promotion between environments.
- GitHub **Environments** with required approvers and environment-scoped secrets.
- **OIDC federation** (no long-lived cloud/registry credentials at all).
- Static analysis (**SonarQube/CodeQL**), dependency checks (**OWASP Dependency-Check / Dependabot**), secret scanning (**gitleaks**), container scanning (**Trivy/Grype**), **SBOM** (Syft), **image signing** (cosign/Sigstore), policy-as-code gate, DAST for staging, integration/contract/performance tests.
- `concurrency:` groups, reusable workflows, caching, matrix builds, self-hosted/ephemeral runners inside the corporate network.
- Immutable tags and **promotion by digest** (build once, promote the same artefact dev → staging → prod).

### Registry
- Private registry (**ECR / ACR / GAR / Harbor / Artifactory**), tag immutability, retention policies, vulnerability scanning, replication, pull-through cache (avoids Docker Hub rate limits). `imagePullSecrets` or cloud IAM for pulls.

### Cluster and platform
- Managed Kubernetes (EKS/AKS/GKE), IaC (Terraform/Crossplane) for the cluster, private API endpoint, node auto-upgrades, separate clusters/namespaces per environment and team, `ResourceQuota`/`LimitRange` per namespace, **cost management** (labels, Kubecost).
- **Observability**: Prometheus + Grafana, Loki/ELK logs, OpenTelemetry tracing, SLO-based alerts, dashboards. **Backup/DR**: Velero, multi-region, tested restore. GitOps itself is a DR plan: a new cluster + Argo CD + the repo = the same environment.

---

## 14. Security deep dive

### 14.1 Where each risk lives (supply-chain view)

```
source ─► build ─► image ─► registry ─► GitOps repo ─► Argo CD ─► cluster ─► runtime ─► network/data
```

| Stage | What I did | Gap | Enterprise fix |
|---|---|---|---|
| **Source** | `.gitignore` for secrets; meaningful commits | No branch protection, no required review, no signed commits, no secret scanning | Protected `main`, PR + CODEOWNERS review, signed commits, gitleaks / GitHub secret scanning & push protection |
| **Dependencies** | Spring Boot BOM (maintained versions) | No vuln scanning | Dependabot/Renovate, OWASP Dependency-Check, SCA, upgrade policy |
| **Build / CI** | Secrets in GitHub Secrets, masked; tests gate the push | Actions pinned by **tag** not SHA; workflow-wide write permission; long-lived Docker token; no SAST | Pin actions to commit SHAs, job-level least privilege, OIDC / short-lived tokens, CodeQL/Sonar, ephemeral runners |
| **Image** | Multi-stage, small JRE, non-root user, no build tools | Base image by tag not digest; no scan; no SBOM/signature; user not numeric | Pin by digest, Trivy gate (fail on HIGH/CRITICAL), SBOM, cosign signing, distroless, numeric UID |
| **Registry** | Token (not password) with scoped access | Public repo on Docker Hub; mutable `latest` tag | Private registry, immutable tags, scan on push, short-lived credentials |
| **GitOps repo** | Single source of truth, history = audit trail | Bot pushes straight to `main`; public repo | Separate config repo, PR-based promotion, protected branches, signed commits |
| **Argo CD** | Pull model: **no cluster credentials in CI**; auto-sync + selfHeal blocks drift | `default` project (allow-all); initial admin account; UI via port-forward with a self-signed cert | AppProject restrictions, SSO + RBAC, disable `admin`, real TLS, audit logs, private network |
| **Cluster** | Namespaces separate app from Argo CD; local only | No RBAC design, Pod Security, or admission policy; default ServiceAccount token mounted | RBAC least privilege, Pod Security Standards (`restricted`), Kyverno/Gatekeeper policies (e.g. allow only signed images from our registry), no auto-mounted SA tokens |
| **Runtime** | Resource limits, probes, non-root | No `securityContext` in the pod spec, writable root FS, no seccomp, no runtime detection | `securityContext` hardening, read-only FS, drop all capabilities, Falco/Tetragon |
| **Network** | NodePort bound locally for dev | No NetworkPolicy; plain HTTP; kind port on all interfaces | Default-deny NetworkPolicy, Ingress + TLS, mTLS in a mesh, WAF, `listenAddress: 127.0.0.1` for local kind |
| **App** | Only `health,info` exposed by actuator | No authN/authZ; no input validation; no rate limit | Spring Security (OAuth2/JWT), validation, rate limiting, secure headers, dependency updates |
| **Secrets** | None in code/Git | No runtime secrets yet to manage | External Secrets/Vault, etcd encryption, rotation, short-lived creds |

### 14.2 Specific points to explain well

**a) Why pull-based GitOps is a security win.** In push-CD the CI system needs a kubeconfig/cloud
credential that can modify the cluster, so a compromised pipeline = compromised cluster. In pull-CD
the credential lives **inside** the cluster; CI only needs to write to Git (and the registry). The
blast radius of a CI compromise is much smaller, and every change is a reviewable commit.

**b) Why `runAsNonRoot` + a numeric user.** If you set `runAsNonRoot: true` and the image's `USER` is
a *name* (`app`), Kubernetes can't verify it and refuses to start the pod: *"container has
runAsNonRoot and image has non-numeric user (app), cannot verify user is non-root"*. My Dockerfile uses a name, so before enforcing that
policy I'd switch to `useradd -r -u 10001 app` and `USER 10001`.

**c) Why tag by SHA and ideally pin by digest.** Tags are *mutable pointers*; someone with push access
(or an attacker) can repoint `1.0` or `latest` to different content. A digest (`sha256:...`) identifies
exact bytes. Enterprises also verify signatures before admitting an image.

**d) Why pin GitHub Actions by commit SHA.** `uses: actions/checkout@v4` follows a movable tag. If an
action's repo is compromised (this has happened in real incidents), a new malicious version runs
with your secrets. Pinning `@<40-char-sha>` freezes the code (tools like Dependabot update the pins).

**e) Why base64 in a Kubernetes Secret isn't security.** Anyone with read access to the Secret (or
etcd without encryption at rest) can `base64 -d` it. Real protection = RBAC, etcd encryption,
and ideally secrets that never touch Git (External Secrets/Vault) or are encrypted in Git (SOPS/Sealed Secrets).

**f) Actuator exposure.** Endpoints like `env`, `heapdump`, `beans`, `mappings` reveal configuration,
memory contents and internals. I exposed only `health,info`. Never `*` on a public port.

**g) The token that was pasted in chat.** A personal access token was shared in chat to enable a push.
It was used once without being stored in the remote URL or git config, then revoked. The right
practice: never paste secrets in chat/email/tickets, use scoped, short-lived tokens, revoke on
exposure, and use credential helpers or OIDC.

**h) Why the repo being public matters.** Everything in it is world-readable, including history. That
is fine for an assignment with no secrets; in a company it'd be private, and a secret scanner would
guard against accidents.

### 14.3 Hardened `deployment.yaml` (what I'd move to)

```yaml
spec:
  replicas: 3
  strategy:
    type: RollingUpdate
    rollingUpdate: { maxUnavailable: 0, maxSurge: 1 }
  template:
    spec:
      serviceAccountName: zenda-app          # dedicated, not 'default'
      automountServiceAccountToken: false    # app doesn't call the K8s API
      securityContext:                       # pod level
        runAsNonRoot: true
        runAsUser: 10001
        runAsGroup: 10001
        seccompProfile: { type: RuntimeDefault }
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector: { matchLabels: { app: zenda-app } }
      containers:
        - name: zenda-app
          image: docker.io/aditya493/zenda-app@sha256:<digest>   # digest, not tag
          securityContext:                   # container level
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: { drop: ["ALL"] }
          volumeMounts:
            - { name: tmp, mountPath: /tmp } # Tomcat needs a writable /tmp
          startupProbe:                      # protects slow starts from liveness
            httpGet: { path: /actuator/health/liveness, port: 8080 }
            failureThreshold: 30
            periodSeconds: 2
          # readiness/liveness/resources as before
      volumes:
        - { name: tmp, emptyDir: {} }
```

Plus, as separate objects: a `PodDisruptionBudget` (`minAvailable: 2`), an `HPA`, a default-deny
`NetworkPolicy` with one allow rule from the Ingress, and namespace labels
`pod-security.kubernetes.io/enforce: restricted`.

### 14.4 Hardened Dockerfile changes

```dockerfile
FROM eclipse-temurin:17-jre-jammy@sha256:<digest>      # pinned by digest
RUN groupadd -r -g 10001 app && useradd -r -u 10001 -g app app
...
USER 10001:10001                                       # numeric
```
Plus: scan the image in CI, generate an SBOM, sign with cosign, and consider a distroless Java base.

### 14.5 Argo CD `AppProject` (limit blast radius)

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: zenda
  namespace: argocd
spec:
  sourceRepos:
    - https://github.com/aditya493/zenda-assignment.git
  destinations:
    - server: https://kubernetes.default.svc
      namespace: zenda                  # can only deploy into 'zenda'
  clusterResourceWhitelist:
    - { group: "", kind: Namespace }    # needed for CreateNamespace=true
  # everything else cluster-scoped (ClusterRole, CRDs...) is denied
```
Then the Application uses `project: zenda` instead of `default`. A mistake or a malicious manifest in
this repo can then no longer touch other namespaces or cluster-wide resources.

### 14.6 Pipeline hardening (concrete)

```yaml
permissions: {}                      # deny by default at workflow level
concurrency:
  group: deploy-main
  cancel-in-progress: false          # queue runs; fixes the git-push race
jobs:
  build-test-push:
    permissions:
      contents: write                # only this job, only what it needs
      id-token: write                # for OIDC if pushing to ECR/ACR
    steps:
      - uses: actions/checkout@<full-commit-sha>   # pinned
      # ... Trivy scan step: fail on HIGH/CRITICAL
      # ... cosign sign step
      - run: |
          cd k8s && kustomize edit set image zenda-app=docker.io/${IMAGE}@${DIGEST}
```

---

## 15. Advanced Q&A

**Q1. Walk me through every file and why it exists.**
> Build side: `pom.xml` defines the app and dependencies; `Dockerfile` turns it into a small layered
> image; `.dockerignore` keeps junk and secrets out of the build; `ci.yml` automates test, build,
> push, and writes the new tag to Git. Deploy side: `deployment.yaml` says what to run (2 pods, probes,
> limits); `service.yaml` gives it a stable address; `kind-config.yaml` creates a local cluster that
> exposes that address to my Mac; `application.yaml` tells Argo CD to keep the cluster equal to the
> `k8s/` folder.

**Q2. What exactly does Argo CD compare and how does it know something changed?**
> It renders the manifests from Git (desired state) and reads the live objects from the Kubernetes API
> (live state), then diffs them. When they differ the app is OutOfSync. It re-checks roughly every 3
> minutes by default, or immediately on a webhook or manual refresh.

**Q3. What if someone runs `kubectl edit deployment` in production?**
> With `selfHeal: true` Argo CD reverts it to what Git says. Without selfHeal the app shows OutOfSync
> and the manual change stays until the next sync. That is why enterprises restrict direct kubectl
> access and make Git the only path.

**Q4. What if the Docker Hub image doesn't exist yet when Argo CD syncs?**
> Argo CD applies the manifest fine, but pods go `ErrImagePull` → `ImagePullBackOff`. The Deployment
> is Progressing/Degraded in Argo CD and the old pods keep serving because the rolling update never
> gets a Ready new pod. This is the safety benefit of readiness and rolling updates. In my pipeline
> the tag is committed only **after** the image push succeeds, so this shouldn't happen.

**Q5. What if the new version is broken?**
> If it crashes or fails readiness, the rollout stalls and old pods keep serving (zero downtime). To
> roll back: `git revert` the bot's commit (auditable) and Argo CD syncs the old tag. A
> `kubectl rollout undo` also works but Argo CD would revert it (selfHeal) unless Git is changed.

**Q6. Why a Deployment and not a bare Pod?**
> A bare Pod isn't recreated if it dies and can't be rolled out. A Deployment (via a ReplicaSet)
> keeps N replicas, replaces failed pods, and does rolling updates and rollbacks.

**Q7. Difference between `port`, `targetPort`, `nodePort`, `containerPort`?**
> `containerPort`: what the app listens on in the pod (documentation). `targetPort`: where the Service
> sends traffic in the pod (8080). `port`: the Service's own cluster-internal port (80).
> `nodePort`: the port opened on every node (30080). Browser → `hostPort 8081` → `nodePort 30080` →
> `port 80` (Service) → `targetPort 8080` (pod).

**Q8. Why are requests and limits both set, and are they sensible?**
> Requests drive scheduling; limits cap usage. 256Mi/512Mi with `MaxRAMPercentage=75` gives a heap up
> to ~384 MiB, leaving ~128 MiB for metaspace, threads and native memory. That's tight for a real
> service; I'd load-test and tune. Many teams don't set CPU limits to avoid throttling, but set CPU
> requests carefully.

**Q9. Why liveness AND readiness AND (in enterprise) startup probes?**
> They answer different questions. Startup: has it finished booting? (disables the others until then).
> Readiness: can it take traffic right now? (controls Service membership). Liveness: is it stuck and
> in need of a restart? Mixing them up causes outages, e.g. a liveness probe that depends on a
> database turns a DB blip into a cluster-wide restart storm.

**Q10. What does `imagePullPolicy: IfNotPresent` risk?**
> With a mutable tag, a node might keep running an old cached image. That's why I use unique SHA
> tags, so the same tag always means the same content.

**Q11. Why does the Application exclude `kind-config.yaml`?**
> It's kind's own config format (`kind: Cluster`, `kind.x-k8s.io`), not a Kubernetes resource. If Argo
> CD tried to apply it, the API server would reject it as an unknown kind and the sync would error.
> A cleaner repo layout would simply move it out of `k8s/`.

**Q12. Is Argo CD managing itself and the Application?**
> No. I installed Argo CD with kubectl and applied the Application once by hand (the bootstrap
> problem). In a mature setup a root "app-of-apps" in Git defines the Applications, and even Argo CD's
> own config can be managed from Git.

**Q13. How would you do multiple environments?**
> Kustomize base + overlays (`dev`, `staging`, `prod`) or Helm values per environment; one Application
> per environment (generated by an ApplicationSet); auto-sync for dev, manual or approval-gated sync
> for prod; promote by changing the image digest in the next environment's overlay via a PR.

**Q14. How would you add a database password?**
> Never in Git or the image. Use an External Secrets Operator or Vault to pull it from a secret
> manager into a Kubernetes Secret at runtime, and reference it from the pod as an env var or mounted
> file. Rotate it, and give the app a least-privilege DB user.

**Q15. How would you get a real URL and HTTPS?**
> Move to a managed cluster, install an Ingress controller, add cert-manager with Let's Encrypt, and
> create DNS records (external-dns). The Service becomes `ClusterIP` behind an `Ingress` resource
> that is also stored in Git and synced by Argo CD.

**Q16. How would you make Argo CD sync instantly?**
> Add a GitHub webhook to Argo CD's `/api/webhook` endpoint, which needs Argo CD reachable from the
> internet. My cluster is on a laptop, so I rely on polling. Alternative: the pipeline calls
> `argocd app sync` (but that reintroduces credentials in CI).

**Q17. How do you stop the pipeline commit from causing a loop?**
> Two layers: `[skip ci]` in the commit message, and `paths-ignore` for `k8s/**`. Also the bot's
> commits use `GITHUB_TOKEN`, and events created by `GITHUB_TOKEN` don't trigger new workflow runs
> (GitHub's built-in loop guard), so there are three protections.

**Q18. Weaknesses in your CI step that updates the manifest?**
> `sed` on YAML is brittle, there's a race if two runs overlap, and it commits to `main` directly.
> I'd use `kustomize edit set image` or Argo CD Image Updater, add a `concurrency` group, and use a
> PR or a separate config repo with protected branches.

**Q19. How do you know the image running is built from a given commit?**
> The pod's image tag is the Git SHA of the commit that was built. `kubectl get deploy zenda-app -n
> zenda -o jsonpath='{..image}'` shows it, and the commit history shows the matching `ci: deploy image
> <sha>` commit. Provenance attestation from Buildx adds a verifiable link between image and workflow run.

**Q20. What would you monitor in production?**
> The four golden signals (latency, traffic, errors, saturation) via Prometheus/Micrometer, pod
> restarts and `OOMKilled`, readiness failures, deployment rollout status, Argo CD sync/health, image
> vulnerability trends, and pipeline duration/failure rate (DORA metrics).

**Q21. What's the difference between CI/CD "continuous delivery" and "continuous deployment" here?**
> The pipeline automatically builds and publishes, and Argo CD automatically deploys with no approval,
> so this is continuous **deployment** (to a dev-like cluster). For production, enterprises usually
> keep Argo CD manual-sync or require a PR approval, making it continuous **delivery**.

**Q22. What happens during an Argo CD or cluster outage?**
> The running app is unaffected: Kubernetes keeps the pods running regardless. You only lose the
> automatic syncing until Argo CD is back. Because everything is in Git you can rebuild the entire
> environment on a new cluster by installing Argo CD and applying the Application.

**Q23. Why did you choose `eclipse-temurin`?**
> It's a widely used, well-maintained OpenJDK distribution from the Adoptium project with
> multi-arch images. Alternatives: Amazon Corretto, distroless Java, Chainguard JRE.

**Q24. Could you have avoided the Dockerfile?**
> Yes: `mvn spring-boot:build-image` (Buildpacks) or Jib build an optimised layered image without a
> Dockerfile and give you SBOMs and automatic base-image patching. I kept a Dockerfile because the
> assignment lists it, and it shows the layering and caching logic explicitly.

**Q25. What is the single biggest improvement you'd make first?**
> Move from "bot commits to `main`" to a protected-branch, PR-based promotion with image scanning and
> signing in the pipeline. That closes the largest supply-chain gaps (unreviewed changes and unscanned
> artefacts) while keeping the GitOps model.

**Q26. What did you learn / what went wrong?**
> The multi-arch failure: the Alpine Java image had no arm64 build while I was building for both
> architectures. I read the log, saw `no match for platform in manifest`, switched to a multi-arch
> Ubuntu-based JRE, adapted the user-creation commands, and added QEMU. It reinforced that the
> pipeline log tells you the exact cause, and that CPU architecture is a real deployment concern.
