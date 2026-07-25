# Idea Board — an AI-first, cloud-agnostic DevOps platform

A small three-tier app (React + FastAPI + PostgreSQL) wrapped in the real deliverable:
a platform that **builds, deploys, verifies, and self-heals** it. One JSON file describes
the whole system, an AI layer handles the parts that normally need a human — generating
infrastructure, reviewing pull requests, diagnosing failures, and rolling back bad
releases — and every AI action runs inside strict, testable guardrails.

This single README is the whole story: what the project is, how to run it, the reasoning
behind each piece, and how the pipelines work.

---

## 1. What it is, in one picture

The app is deliberately tiny so the interesting work is the platform around it:

```
React UI ──► FastAPI (/api/ideas, /api/health, /metrics) ──► PostgreSQL
                                   ▲
        Helm chart (same everywhere) ── runs the app on any Kubernetes cluster
                                   ▲
        Terraform (per-cloud) ────────── builds the cluster itself
                                   ▲
        platform.json ──────────────────  one file describing all of the above
                                   ▲
        AI layer ─────────────────────── generates infra, reviews PRs, self-heals
```

The guiding idea: **plug into sockets, not walls.** Everything that could change —
the cloud, the orchestrator, the AI model — sits behind a small contract, so swapping
one out doesn't ripple through the rest.

- **Cloud** is described once in `platform.json`; the infra layer adapts a known-good
  reference template per provider.
- **The app** is deployed by one Helm chart that is identical on every cloud.
- **AI** is split into a reasoning socket (`LLMClient`) and an acting socket
  (`Actuator`), so the model and the thing it controls are each replaceable.

---

## 2. Repository structure

```
platform.json          Single source of truth: app, environments, sizing, providers, policy inputs
run-local.sh           One-command local bring-up (Docker check → build → health → smoke test)
docker-compose.yml     Full local stack (frontend + backend + postgres)
Makefile               Common tasks

app/
  backend/             FastAPI service — GET/POST /api/ideas, /api/health, /metrics
  frontend/            React (Vite) UI + nginx (proxies /api to the backend)

ai/                    The AI layer
  llm_client.py        Reasoning socket: Gemini client + scripted stub + ask_json helper
  actions.py           Acting socket: Actuator interface + K8sActuator + SimulatedActuator
  guardrails.py        Allowlist + parameter clamping + autonomy levels
  signals.py           Read-only collector for cluster signals
  agent.py             Self-heal loop (observe → diagnose → act → verify) + demo/rca/canary/watch CLI
  iac_generator.py     Generate Terraform from platform.json + deterministic safety checks
  command_router.py    Map a /ops PR comment to one allowlisted preview command
  summarize.py         AI summary of a PR diff (/ops summarize)
  telemetry.py         Decision records as structured logs, plus LangSmith traces via the native langsmith SDK
  prompts/             Prompt templates (*.txt), loaded by ai.prompts.render()

deploy/helm/           Portable Kubernetes chart — the app-deploy layer
  templates/           backend (Deployment/Rollout), frontend, postgres, ingress, hpa,
                       backendconfig, analysis-template, watcher-cronjob
  values.yaml          Chart configuration

infra/
  templates/           Hand-written REFERENCE Terraform (gke.tf, eks.tf) — known-good
  generated/<cloud>/   LLM-generated .tf, adapted from the reference (reviewed, never hand-edited)
  policy/              OPA/conftest policy — a gate in the safety gauntlet

.github/workflows/     CI/CD pipelines (see section 6)
tests/                 pytest suite (77 tests)
```

---

## 3. Run it locally

### Fastest — one command

```bash
./run-local.sh            # add -y to skip install prompts
```

Checks for Docker + Compose (installs Docker if missing), builds and starts the full
stack, waits for health, and runs a smoke test against the API. Useful flags: `--check`
(only report prerequisites), `--tests` (also run pytest), `--demo` (run the self-heal
demo), `--down` (stop the stack), `--help`.

### Or with Docker Compose directly

```bash
docker compose up --build
# Frontend: http://localhost:3000    API: http://localhost:8000/api/health
```

### Or without Docker

```bash
# backend
cd app/backend && pip install -r requirements.txt && uvicorn main:app --reload
# frontend (new terminal)
cd app/frontend && npm install && VITE_API_URL=http://localhost:8000 npm run dev
```

The backend falls back to a local SQLite file when `DATABASE_URL` is unset, so it runs
with zero setup; Compose and the cloud point it at PostgreSQL instead.

### Run the tests

```bash
pip install -r requirements-dev.txt
pytest -q
```

### Watch the agent self-heal (no cloud, no API key)

```bash
python -m ai.agent demo
```

Runs the full loop against a simulated cluster: a crash-looping release is rolled back;
a rising error rate triggers a read-only network analysis and then a targeted restart;
and at the most conservative autonomy level the agent escalates instead of acting.

---

## 4. The application

A minimal "Idea Board": submit an idea, see the list, delete one. It exists to give the
platform something real to deploy, break, and recover.

- **Backend** — FastAPI. `GET/POST /api/ideas`, `DELETE /api/ideas/{id}`, `/api/health`,
  and `/metrics` (`http_requests_total{...}` via prometheus-fastapi-instrumentator, which
  the canary reads). Empty content returns `422`.
- **Frontend** — React (Vite), served by nginx which proxies `/api` to the backend so a
  single load balancer serves the whole app.
- **Database** — PostgreSQL in the cloud (a small in-cluster instance in the Helm chart),
  SQLite locally when unconfigured.

---

## 5. The innovations, and why they exist

This is the heart of the project. Each item lists the **use case** and the **motivation**
behind building it.

### 5.1 Cloud-agnostic infrastructure from one file (AI-generated Terraform)

*Use case:* switch or add a cloud provider without hand-writing Terraform for each one.
Everything about a provider — region, machine size, node autoscaling range — lives in a
`providers.<name>` block in `platform.json`. The **Infra** workflow hands the model that
provider's known-good **reference template** and instructs it to change only those values,
then writes the result to `infra/generated/<cloud>/`.

*Motivation:* the app-deploy layer (Helm) is already cloud-agnostic, so deploying the app
never needs reconfiguration per cloud — but the **infrastructure genuinely differs** from
one provider to the next, and that's the part that changes as you add clouds in future.
Rather than maintain divergent hand-written `.tf` per provider (boilerplate that drifts
and breaks), the platform keeps `platform.json` as the **single source of truth** and lets
the model adapt a reference template. The reference matters: the model isn't inventing
infrastructure, it's grounded on a template a human already validated, so the output stays
predictable. Adding a cloud becomes "add a JSON block plus a reference template," not
"write a new Terraform module."

### 5.2 Helm as the app-deploy layer

*Use case:* the same chart (`deploy/helm`) deploys the app to any Kubernetes cluster —
GKE, EKS, or local — with only values changing.

*Motivation:* separation of concerns. **Terraform builds the cluster; Helm runs the app on
it.** You provision infrastructure rarely and deploy the app constantly, so keeping them in
separate layers means a routine app deploy never touches (or risks) the cluster, and the
app-deploy step stays identical across clouds.

### 5.3 The autonomous self-heal agent

The agent (`ai/agent.py`) has one brain — **observe → diagnose → act → verify** — exposed
through three CLI modes, wired in at three different points:

- **`watch` — the continuous self-heal loop.** The full loop: read read-only signals,
  ask the model for an action, clamp its parameters, gate by autonomy level, act only
  through an allowlisted `Actuator`, verify the fix, and escalate if it doesn't hold within
  a retry budget. It runs as the **watcher CronJob** (`deploy/helm/templates/watcher-cronjob.yaml`,
  `ai.agent watch`, every minute). The CronJob only deploys when an agent image is provided
  (`image.agent` in the Helm values, empty by default), so it's dormant until you build and
  set that image — enable it by supplying `image.agent`.
- **`canary` — the post-deploy gate.** Called in `deploy-backend.yml` and
  `deploy-frontend.yml`: after a release, check health and, if it's broken, roll back with
  an AI root cause. This is the always-on part.
- **`rca` — change-aware root cause.** Called in `deploy-backend.yml` after Argo aborts a
  canary; explains the failure by reading the diff of the failing commit (see 5.4).
- **`demo`** runs the full loop locally against a simulated cluster (no cloud, no key).

*Motivation:* safe, **caged** AI autonomy. The point isn't "let a model loose on prod" —
it's to show a model can act on infrastructure *safely*: it may only pick actions on a
hard-coded allowlist, its numeric parameters are clamped, autonomy levels gate what it can
do without asking, and if the model is unavailable it falls back to deterministic rules so
basic self-healing never depends on the model being up.

> **Not the same as the `/ops` bot.** The `/ops` bot (5.5) is *human-triggered* on a pull
> request and only ever touches an isolated dev preview. The self-heal agent is
> *autonomous* and runs against the real release — the post-deploy gate on every deploy,
> and the continuous loop via the CronJob once its image is set.

### 5.4 Progressive canary with AI, change-aware root-cause analysis

*Use case:* the backend can deploy as a true progressive canary — traffic shifts
**20% → 50% → 100%**, and between steps Argo Rollouts asks **Prometheus** for the backend's
real success rate. If the error rate climbs past the threshold, Argo **aborts and rolls
back automatically**, and the workflow then asks Gemini for a plain-English root cause that
reads the **diff between the last good and the failing commit**.

*Motivation:* as a platform engineer, when something goes wrong after a release people
reflexively call it "a deployment issue" — but it's usually a **dev bug, not an infra
problem.** A canary that gates on real metrics limits the blast radius (a bad release only
ever hits a fraction of traffic), and the change-aware RCA points at *what actually
changed*, so you can hand the developer a concrete cause instead of absorbing the blame and
debugging blind. It catches the problem before it reaches the whole system and shortens the
path back to whoever needs to fix it. (Opt-in via the `canary` strategy, because it needs
Argo Rollouts + Prometheus installed; default deploys use the simpler rolling + health-gate
path.)

```
new image ─► Argo Rollout ─► 20% traffic ─► [Prometheus success ≥ threshold?]
                                 │ yes                    │ no
                                 ▼                        ▼
                            50% ─► [check] ─► 100%    abort + rollback ─► AI RCA (reads the diff)
```

### 5.5 The `/ops` PR bot — isolated previews + AI change summaries

*Use case:* comment `/ops <plain English>` on a pull request. The AI routes it to exactly
one allowlisted, **dev-only** command:

- `deploy-preview` — build the PR's code and deploy it to an isolated namespace
  (`idea-pr-<n>`), returning a **live URL**.
- `preview-status` — show that preview's pods.
- `preview-down` — tear the preview down.
- `summarize` — an **AI summary of the PR's diff** so reviewers grasp the change fast.

Previews are cleaned up automatically when the PR closes or merges.

*Motivation:* it's genuinely useful to test an **isolated environment** that reflects the
ground truth of a change *before* it's deployed — and to make that visible to the reviewer,
who gets both a clickable URL and an AI summary of what changed. It lowers review friction
(deploy, inspect, summarize, tear down — all from a PR comment in plain English) while
staying **strictly dev-only**: everything is scoped to the PR's own namespace and can never
touch production.

### 5.6 Observability of the AI's decisions

*Use case:* `ai/telemetry.py` records two things — every **agent decision** (trigger,
chosen action, diagnosis, guardrail verdict, whether the fix verified) and every **model
call** (the prompt and the model's response). Each is always emitted as a structured JSON
log line, and — when `LANGSMITH_API_KEY` is set — sent to **LangSmith** as a run via the
native `langsmith` SDK (`decisions` as `chain` runs, model calls as `llm` runs), so the
agent's reasoning is visible in the LangSmith UI. Set `LANGSMITH_PROJECT` to choose the
project (default `idea-agent`). It's best-effort: tracing never raises into the agent, and
the agent runs fine with no key and no `langsmith` installed.

*Motivation:* an autonomous agent you can't inspect is a liability. Recording *why* the
agent did what it did — and the exact prompt/response behind it — makes its behavior
auditable and debuggable.

---

## 6. The CI/CD workflows

Five pipelines in `.github/workflows/`, each doing one job:

- **`infra.yml` — provision the cluster.** Inputs: `cloud` (gcp/aws), `action`
  (apply/destroy). Regenerates the `.tf` from `platform.json`, runs the safety gauntlet
  (section 7), then applies or destroys — including the prod + dev managed Postgres
  instances (see §8.1). On GCP apply it also installs the canary add-ons (Argo Rollouts +
  Prometheus). Right after apply, it writes the prod DB's connection info into the cluster
  as a Secret and the dev DB's host into a ConfigMap, so `deploy-backend.yml`/`pr-command.yml`
  never need their own copy of it. Because it regenerates every run, apply and destroy always
  match the current spec.

- **`deploy-backend.yml` — ship the backend.** Builds the image → GHCR → Helm upgrade. The
  `strategy` input chooses `rolling` (readiness-gated, `--atomic` auto-revert) or `canary`
  (the Argo progressive canary in 5.4). On a canary failure it rolls back and runs the
  change-aware AI RCA against the failing commit's diff.

- **`deploy-frontend.yml` — ship the frontend.** Builds → GHCR → Helm upgrade → an AI canary
  health check (functional, DB-backed) that rolls back and runs RCA only if the app is
  actually broken → prints the public Ingress URL.

- **`pr-command.yml` — the `/ops` bot.** Triggered by a `/ops` comment on a PR. Routes the
  comment (via AI, with a rule-based fallback) to one allowlisted preview command and
  reports back on the PR. Cluster access is skipped entirely for the read-only `summarize`
  and `help` commands. Nothing here can affect production.

- **`pr-preview-cleanup.yml` — tidy up.** On PR close/merge, deletes that PR's preview
  namespace and everything in it (load balancer, disk, pods), scoped to `idea-pr-<n>` only.

---

## 7. The IaC safety gauntlet

Generated Terraform is **guilty until proven valid**. Before anything applies, it must pass,
in order: `terraform fmt` → `terraform validate` → `terraform plan` → **policy**
(`conftest` against `infra/policy`) → **contract** (the required outputs are present) →
**destroy-guard** (`ai/iac_generator.py assert-nondestructive` refuses to auto-apply a plan
that would destroy or replace a protected resource, e.g. the database).

On failure the generator does its own root-cause pass, fixes, and regenerates up to a
budget, then escalates. The model may only use resource and module types on the provider's
allowlist — it fills in structure, it never invents pieces. This is what makes
LLM-generated infrastructure safe to run unattended: the model proposes, but deterministic
checks decide.

**To change infrastructure, edit `platform.json` and let the pipeline regenerate.** Never
hand-edit files under `infra/generated/` — they're overwritten on the next run.

---

## 8. Deploy to a cloud

### 8.1 Managed Postgres — what gets provisioned

Postgres is **not** an in-cluster pod for real deploys or previews — that would tie the
database's lifecycle to the cluster's (destroying the cluster would destroy the data). The
**Infra** workflow provisions two managed instances per cloud (Cloud SQL / RDS), both
private-network-only, cheapest viable tier by default:

- **`prod`** — used by the real app (`deploy-backend.yml`'s `idea` namespace). Its tier
  scales with `platform.json`'s sizing intent (`size_map.db`, same mechanism as node sizing)
  — bump it there when you outgrow the free/cheap tier.
- **`dev`** — one shared, always-on instance every `/ops deploy-preview` connects to.
  Deliberately fixed to the cheapest tier always, regardless of environment — it's low-stakes,
  shared preview data, not something that should scale with a "production" run of Infra.

No manual wiring needed: right after `terraform apply`, the Infra workflow writes the prod
DB's connection info straight into the cluster as `Secret idea-external-db` (namespace
`idea`), and the dev DB's host/port into `ConfigMap dev-db-connection` (same namespace).
`deploy-backend.yml` reads the Secret directly; `pr-command.yml` reads the ConfigMap and
creates a per-PR-namespace `Secret idea-external-db-dev` automatically on every
`deploy-preview` — no human ever copies a connection string anywhere.

### 8.2 Steps

0. **Check IAM permissions** before the first run — this is new territory beyond what
   GKE/EKS provisioning alone needed:
   - **GCP** service account: `roles/cloudsql.admin`, `roles/servicenetworking.networksAdmin`
     (for the DB's private-IP VPC peering), `roles/serviceusage.serviceUsageAdmin` (Terraform
     enables the Cloud SQL + Service Networking APIs itself).
   - **AWS** IAM user/role: RDS permissions (create/describe/modify DB instances, subnet
     groups) alongside whatever it already has for EKS/VPC.
1. **Store secrets** in GitHub Actions: cloud credentials (keyless preferred), a Terraform
   remote-state bucket name, `GEMINI_API_KEY`, `POSTGRES_USER`/`POSTGRES_PASSWORD`/`POSTGRES_DB`
   (the master credentials for **both** managed DB instances — never committed), and
   optionally `LANGSMITH_API_KEY`/`LANGSMITH_PROJECT` for tracing. See
   [§9 Environment variables](#9-environment-variables) for the full list and exactly which
   workflow consumes each one. No new secret is needed for the DB wiring above.
2. **If you already have a live deployment with real in-cluster Postgres data**, back it up
   (`pg_dump`) first — the next `deploy-backend.yml` run prunes the old in-cluster Postgres
   (pod + PVC + disk) the moment it switches to the managed DB. Skip this for throwaway/demo data.
3. **Provision** — run the **Infra** workflow with `cloud` and `action=apply`. This creates
   the cluster *and* both managed DB instances, and writes the Secret/ConfigMap above.
4. **Deploy** — run **Deploy backend** and **Deploy frontend**; the frontend workflow prints
   the public URL once the load balancer is ready.
5. **Verify** it's actually using the managed DB, not falling back to SQLite:
   ```bash
   kubectl get secret idea-external-db -n idea
   kubectl get configmap dev-db-connection -n idea
   kubectl logs deploy/backend -n idea --tail=50
   ```
   Then add an idea through the UI and confirm it survives a fresh `deploy-backend.yml` run.
6. **Test previews** — comment `/ops deploy it` on any open PR; it builds against the shared
   dev DB automatically, no extra setup.
7. **Tear down** — run **Infra** with `action=destroy` when finished. This removes the
   cluster *and both managed DB instances* (neither is deletion-protected, deliberately, for
   a clean case-study teardown).

**Add a cloud** = add one block under `providers` in `platform.json` plus a reference
template it can adapt. No `.tf` written by hand.

### Progressive canary — one-time cluster setup

The `canary` strategy needs two controllers in the cluster (the Infra workflow installs
them on GCP automatically):

```bash
# Argo Rollouts
kubectl create namespace argo-rollouts
kubectl apply -n argo-rollouts -f https://github.com/argoproj/argo-rollouts/releases/latest/download/install.yaml

# Prometheus (must scrape the backend pods — they carry prometheus.io/scrape: "true")
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install prometheus prometheus-community/prometheus -n prometheus --create-namespace
```

Point the analysis at your Prometheus via the Helm value `rollout.prometheusAddress`
(default `http://prometheus-server.prometheus.svc.cluster.local`). Tuning lives under
`rollout` in `deploy/helm/values.yaml`: `successThreshold` (min success fraction to keep
promoting, default 0.95), `stepPauseSeconds` (soak time per step), `replicas` (weighting is
by pod ratio without a service mesh). Watch a live rollout with:

```bash
kubectl argo rollouts get rollout backend -n idea --watch
```

> Without a service mesh, traffic weighting is approximate (by pod count). For exact
> weighting, add a traffic router (NGINX Ingress or Istio) — Argo supports both.

### Cost

- **GKE** — zonal cluster (free control-plane tier) + small autoscaling nodes. Cheap;
  covered by the trial credit.
- **EKS** — control plane (~$73/mo) + NAT (~$32/mo) + nodes. Not free.
- **Managed Postgres (both clouds, two instances: prod + dev)** — cheapest tier, single-zone/AZ:
  ~$9–10/mo per Cloud SQL instance (~$20/mo total), ~$13–15/mo per RDS instance (~$30/mo
  total) — or **$0 for the first 12 months** on a fresh AWS account (RDS free tier covers
  750 hrs/mo of `db.t4g.micro` + 20GB, exactly this setup).

Always `destroy` when done testing — it takes the DB instances with it.

---

## 9. Environment variables

Every env var / GitHub Actions secret the platform reads, in one place.

### Local development

| Variable | Required? | Default if unset | Purpose |
|---|---|---|---|
| `DATABASE_URL` | No | falls back to a local SQLite file | Postgres connection string. Compose sets this for you; running the backend directly, leave it unset for zero-setup SQLite. |
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` | No (Compose-only) | `idea` / `idea` / `ideas` | Local Postgres container credentials, read by `docker-compose.yml`. |
| `GEMINI_API_KEY` | Only if you call the model directly (`make gen`, `ai.agent canary/rca/watch`) | — | `GeminiClient` raises immediately if missing when it's actually asked to reason. `make demo` needs no key — it runs entirely against `ScriptedLLMClient`/`SimulatedCluster`. |
| `LANGSMITH_API_KEY` | No, optional | tracing off | Enables LangSmith tracing of every agent decision via the native `langsmith` SDK. Best-effort — the agent runs identically with or without it. |
| `LANGSMITH_PROJECT` | No, optional | `"idea-agent"` (code default) | LangSmith project name traces are grouped under. |

### GitHub Actions secrets (CI/CD)

| Secret | Consumed by | Purpose |
|---|---|---|
| `GEMINI_API_KEY` | `infra.yml`, `deploy-backend.yml`, `deploy-frontend.yml`, `pr-command.yml` | Every `ai/` module LLM call in CI. |
| `LANGSMITH_API_KEY`, `LANGSMITH_PROJECT` | same 4 | Optional tracing — never blocks a pipeline if absent. |
| `POSTGRES_USER`, `POSTGRES_PASSWORD`, `POSTGRES_DB` | `deploy-backend.yml` (owns them — see §6), `pr-command.yml` (full-stack PR preview) | In-cluster Postgres credentials, passed via Helm `--set postgres.user/.password/.db`. |
| `GCP_WIF_PROVIDER`, `GCP_SERVICE_ACCOUNT` | `infra.yml`, `deploy-backend.yml`, `deploy-frontend.yml`, `pr-command.yml`, `pr-preview-cleanup.yml` | Keyless GCP auth (Workload Identity Federation) — no long-lived key ever stored. |
| `GCP_TF_STATE_BUCKET` | `infra.yml` only | Terraform remote-state bucket, GCP. |
| `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_REGION` | `infra.yml`, `deploy-backend.yml`, `deploy-frontend.yml` only | AWS auth + region. |
| `AWS_TF_STATE_BUCKET` | `infra.yml` only | Terraform remote-state bucket, AWS. |
| `GITHUB_TOKEN` | every image-building workflow | Built-in, no setup — GHCR login. |

> ⚠️ **PR previews are GKE-only today.** `pr-command.yml` and `pr-preview-cleanup.yml` each have a GCP auth step but no AWS one, so an AWS-hosted cluster has no `/ops` preview path yet — cluster provisioning and the production/staging deploys fully support both clouds, previews don't.
>
> ⚠️ **Not currently wired to anything:** a standalone `DATABASE_URL` *secret* (as opposed to the env var above) is local-dev-only and never read by any workflow; `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_HEADERS`, `OTEL_SERVICE_NAME`, and `OTEL_TRACES_EXPORTER` aren't consumed anywhere either — there's no OpenTelemetry code in the repo, tracing goes straight to LangSmith via the native SDK (`LANGSMITH_API_KEY` above). If you've set these as repo secrets expecting them to do something, they currently don't.

---

## 10. Verification status

Verified in a sandbox with `pytest`, `node`, `helm`, and `terraform`:

- **Backend** — live server: `/api/health`, create + list + delete ideas, empty content → 422.
- **AI layer** — 77 unit tests: allowlist enforcement, parameter clamping, autonomy gating,
  deterministic fallback, off-allowlist rejection, the full self-heal loop, escalation on
  budget exhaustion, actuator command construction, signal parsing, `/ops` routing
  (production-safety guarantees), and the PR summarizer.
- **Agent end-to-end** — the `demo` runs three scenarios green.
- **IaC** — deterministic checks (allowlist, contract, destroy-guard) unit-tested; a
  representative stack passes real `terraform validate`/`plan`, and the destroy-guard blocks
  a protected-DB replace on a real plan.
- **Helm chart** — `helm lint` clean; `helm template` renders all manifests.
- **Frontend** — `npm run build` succeeds.
- **Configs** — `platform.json` and the YAML files parse.

Requires a real cloud account / cluster / `GEMINI_API_KEY` (not testable in a sandbox): live
`terraform apply`, `kubectl`/`helm` against a real cluster, canary traffic shifting, and live
Gemini calls. Those code paths are present and their command construction is unit-tested; the
pipelines exercise them in CI.
