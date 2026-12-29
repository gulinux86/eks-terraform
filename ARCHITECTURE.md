# Architecture

Design decisions and what each one costs. Section numbers are referenced from code
comments (`see ARCHITECTURE.md §N`) and are stable.

## 1. Topology

```
                     AWS account · us-east-1
┌──────────────────────────────────────────────────────────┐
│ VPC  10.0.0.0/16 (hml) · 10.1.0.0/16 (prod)              │
│                                                          │
│  public 1a/1b               private 1a/1b                │
│  ├ Internet Gateway         ├ EKS control-plane ENIs     │
│  └ NAT per AZ ──egress──▶   ├ System node group          │
│                             ├ Karpenter nodes            │
│                             ├ Bastion (SSM only)         │
│                             ├ Platform ALB (internal)    │
│                             └ VPC endpoints + S3 gateway │
└──────────────────────────────────────────────────────────┘

bootstrap → state bucket + OIDC/ECR roles + Spot SLR  local state
foundation → network, cluster, nodes, bastion  ─┐ remote_state
workload   → add-ons, ingress ALB, Argo CD     ←┘
                    └─ handover ─▶ platform-gitops
```

## 2. Two-layer split

`foundation` owns long-lived infrastructure; `workload` owns in-cluster add-ons and
hands the cluster to Argo CD.

- **Provider boundary.** `kubernetes` and `helm` exist only in `workload`. One state
  would configure them from a resource created in the same apply — a bootstrap
  deadlock.
- **Blast radius.** A bad `workload` apply cannot corrupt or lock `foundation` state.
- **Cost.** `foundation/outputs.tf` is an API: renaming an output passes every static
  check and fails at run time in the other layer. `scripts/check-layer-contract.sh`
  compares the two lists in CI — names only: an output that keeps its name and
  changes type or meaning still passes. Ordering is manual.

## 3. Networking

- **2 AZs, all compute private.** Public subnets host only NAT and the IGW route.
- **NAT per AZ** — ~2× the cost of a shared NAT, against an AZ-level egress SPOF.
- **VPC endpoints** keep AWS-API traffic off NAT and are the path to removing it.
  They overlap with NAT today, so they are redundant cost until that happens.
- **The ingress ALB belongs to Terraform** (`workload/modules/platform-ingress`); the
  cluster attaches via a `TargetGroupBinding` that registers pod IPs and owns nothing.
  - A load balancer created from inside the cluster never enters state, so `destroy`
    has no edge from it to the subnets it occupies (§11).
  - The internet-facing guard is now the absence of `internal = false` in reviewed
    HCL, not the absence of a subnet tag anyone could add.
  - **Cost:** a new edge is a Terraform change. Right for one shared gateway, wrong
    for per-team edges.
  - **Coupling:** `workload` must know the Service name istiod generates for the
    `Gateway` — the one contract pointing outward. A mismatch is silent: empty target
    group, ALB answers 503.

## 4. EKS control plane

- **Private + public API endpoint**, CIDR-gated. A private-only endpoint needs
  self-hosted runners; the allowlist buys a far simpler pipeline. Tighten in prod.
- **Secrets encrypted** with a rotated customer-managed KMS key.
- **All five log types**, to a Terraform-managed group with 90-day retention. Declared
  explicitly because EKS otherwise creates it with **no expiry** and Terraform cannot
  set retention on a group it does not own.
  - **Hazard:** a group outliving a previous cluster fails the apply. Remedy is
    `terraform import`; deleting it discards audit history.
- **`API_AND_CONFIG_MAP` auth**, so Access Entries work alongside aws-auth readers.
- **Core add-ons as code**, versions pinned per environment. Left self-managed they
  fall out of supported version skew during an upgrade — intermittent DNS and routing
  failures that are hard to trace. **Bump the cluster version and the pins together.**
  - `metrics-server` and the EBS CSI driver close gaps that fail *silently*: no HPA
    without one, every PVC `Pending` forever without the other.

## 5. Compute — system pool + Karpenter

- **A managed node group is the system pool and stays.** Karpenter runs in pods and
  cannot host itself. Its size was chosen for Argo CD's pod count against the VPC
  CNI's ENI ceiling.
  - **There is more headroom than that number assumed.** The whole metrics stack —
    Prometheus, Grafana, the operator, kube-state-metrics, node-exporter, Kiali — fit
    on the same two nodes with nothing Pending and no Karpenter node provisioned. The
    pool can likely shrink; what it actually needs is still unmeasured (§12).
- **Karpenter provisions the rest**, delivered by Argo CD. Terraform provides only
  what Kubernetes cannot create for itself:

  | Piece | Why it is not optional |
  |---|---|
  | Access Entry of type **`EC2_LINUX`** | A role gets an instance into the account; joining the cluster needs this, and `STANDARD` does not work. Without it nodes boot, look healthy in EC2, and never register — with no error. |
  | `karpenter.sh/discovery` tags on subnets and the cluster SG | Karpenter finds where to launch by tag. An unmatched selector provisions nothing and says only that nothing matched. |
  | SQS interruption queue + EventBridge | Karpenter works without it — the gap appears only during a Spot reclaim, when the node vanishes instead of draining. |
  | Pod Identity, not IRSA | The chart comes from a public repository; IRSA would need the role ARN in a values file. Requires the `eks-pod-identity-agent` add-on, or the association silently delivers no credentials. |

- **Blast radius is bounded in IAM, not in configuration.** `iam:PassRole` names one
  role and is conditioned on `iam:PassedToService`; `TerminateInstances` requires
  **both** `kubernetes.io/cluster/<name>=owned` and `karpenter.sh/nodepool` — the
  first alone would reach the system pool, which carries the same tag.
- **`karpenter.sh/` is a reserved tag prefix.** Keys under it are dropped from an
  `EC2NodeClass`'s `tags` silently, so an instance never carries them. Guarded by
  `foundation/modules/karpenter/tests`.

## 6. Access — bastion + SSM

- **Private subnet, no public IP, no inbound SSH.** SSM Session Manager only; IMDSv2
  required, root volume encrypted.
- **Least-privilege egress, no `0.0.0.0/0`:** HTTPS to the VPC CIDR, DNS to the VPC
  resolver, HTTPS to the **in-region** S3 prefix list, and HTTP to the VPC CIDR for the
  internal ingress ALB — the place it is meant to be tried from, and where
  `eks-upgrade` probes it from (§13).
  - A gateway endpoint only routes to S3 in its own region. AWS's public `amazon-eks`
    bucket is in us-west-2, so that request matched no egress rule and **hung
    silently**. `kubectl` is copied to an in-region bucket by the pipeline instead.
- **A session needs no setup**, which required two mechanisms:
  - `/etc/kubeconfig` world-readable (it holds no secret — auth is `aws eks get-token`
    under the instance role). A user's home was impossible: `ssm-user` is created on
    *first session*.
  - `/etc/profile.d` is read only by **login** shells; Session Manager starts a plain
    `sh`. An `SSM-SessionManagerRunShell` document with `shellProfile = "bash -l"`
    fixes it. That document is **account-wide**.
- **Cluster access is an Access Entry, not an IAM permission.** `hml` grants
  cluster-admin to the CI deploy role, an IAM user and the account **root** — the last
  is the console identity, cannot be scoped or attributed, and is a prod gap (§12).

## 7. Add-ons — the workload layer

- **AWS Load Balancer Controller (IRSA + Helm).** It now only registers pod IPs and
  writes the security-group rules that reach them; it no longer creates load
  balancers (§3). Its policy is wider than that job (§12).
  - **Chart and policy move together.** `iam_policy.json` is the policy AWS publishes
    for the pinned release, copied verbatim; a chart bump without it fails at runtime
    with `AccessDenied`, not at plan.
  - **Its own Gateway API controllers are off.** Istio implements the Gateway API
    here. v3 enables the controller's ALB/NLB Gateway support by default and disables
    it only when the Gateway API CRDs are missing at startup — missing at this layer's
    apply, present after Argo CD syncs — so the feature gates are pinned to `false`
    to keep one behaviour across restarts.
  - **CRDs are installed, never upgraded, by Helm.** Fresh clusters get the chart's
    CRDs; a chart bump on a live cluster needs the release notes' CRD step first.
- **The `TargetGroupBinding` is applied by Terraform**, not Argo CD — its ARN and
  security-group id are account-specific and the GitOps repository is public.
- **A default `gp3` StorageClass.** Without one the CSI driver provisions nothing, and
  EKS's built-in `gp2` uses the in-tree provisioner removed in 1.27. `Delete` reclaim
  in hml, where a retained volume outlives `destroy` and bills silently.
- **External Secrets: one identity, isolation in admission.** A single role, bound by
  Pod Identity to `external-secrets/external-secrets`, reads `apps/*` in Secrets
  Manager for every application through one `ClusterSecretStore`. Admitting an
  application is then a change in `platform-gitops`, never an apply here.
  - **Platform secrets** (Backstage) live under `platform/*`, in a separate policy on
    the same role, served by a second store (`aws-platform`) whose namespace
    condition no tenant namespace can meet.
  - **Trade-off:** IAM no longer tells applications apart. `platform-gitops`'
    `tenant-secrets` admission policy does: `app-<name>` may name only
    `apps/<name>/*`, and `SecretStore`/`PushSecret`/generators — which would use the
    controller's credentials freely — are refused in application namespaces. A bug in
    that policy is a cross-tenant read; one role per application would have kept the
    boundary in IAM at the price of an apply per application.
  - The association must exist before the operator's pods start (credentials are
    injected at pod creation), so `argocd_bootstrap` depends on it.
- **Argo CD, installed and then left alone.** Terraform installs it and stops; from
  there custom resources arrive from Git, avoiding the plan-time CRD-schema problem.
  - **Read-only accounts** (`argocd_readonly_accounts`, `["backstage"]`): local
    accounts with `role:readonly` and password login, for tools that read
    application status. The password is generated with the cluster and kept in
    Secrets Manager `platform/argocd/<name>`, which External Secrets serves to
    platform namespaces — so a rebuilt cluster needs no manual token step.
- **The handover: two `AppProject`s and one root `Application`.** The projects are the
  privilege boundary and live in Terraform, because a boundary stored in the
  repository it governs can be widened by anyone who can commit there.
  - Chart repositories count as sources — listing only the Git repository fails every
    chart-based component.
  - **Unguarded coupling:** `platform-gitops` hardcodes five names this layer
    generates — the cluster name in `karpenter.sh/discovery`, the node role, the
    interruption queue. `foundation/outputs.tf` publishes all of them, and nothing
    checks that the manifests match. Renaming `project_name` would leave Karpenter
    unable to launch a node, with no diff in this repository and no failing check.
    This is the cross-repository version of exactly what
    `scripts/check-layer-contract.sh` catches inside it. The External Secrets
    ServiceAccount the Pod Identity association names is a sixth, pinned on both
    sides (`serviceAccount.name` in `platform-gitops`).
  - **Sharp edge:** Helm 3 does not upgrade CRDs. `crds.keep = true` so uninstalling
    never cascade-deletes live `Application` objects.

### Observability

Delivered by Argo CD (waves 9 and 10), not as an AWS add-on.

- **In-cluster Prometheus and Grafana, because of Kiali.** Kiali reads Istio telemetry
  from Prometheus, and the mesh is the specific thing that was invisible — ambient has
  no sidecar to inspect, so until this existed the mesh was evidenced only by requests
  succeeding. Amazon Managed Prometheus could serve it through remote-read and SigV4,
  which is more plumbing on the component the whole phase is for.
- **No Alertmanager.** It has no destination — no Slack, no PagerDuty, no on-call
  rotation. Installed unconfigured it would make alerting *look* present, and someone
  reading the cluster would reasonably assume a failure reaches a human. The same
  argument removes the etcd, scheduler, controller-manager and kube-proxy rules and
  their scrape targets: EKS manages those and does not expose them, so they would be
  permanently-down targets firing alerts nobody can act on.
- **Retention in hours, and no volume.** The environment is destroyed between sessions
  and the StorageClass reclaims on delete, so a 15-day retention is a promise it
  cannot keep — and it is most of what makes Prometheus heavy. Metrics therefore do
  not survive a teardown (§12).
- **It fits the system node group.** Seven pods on the two nodes that already carry
  Argo CD, Istio, cert-manager, the ALB controller and Karpenter — nothing Pending,
  and Karpenter provisioned nothing. That is the first measurement against the open
  question in §5.
- **L7 metrics come from the gateway, not from ztunnel.** ztunnel is an L4 proxy: it
  reports `istio_tcp_*` and cannot report per-request status codes, so
  `istio_requests_total` — what Kiali draws its graph from — did not exist with only
  istiod and ztunnel scraped. The gateway pod is where requests are parsed. Pod-to-pod
  L7 detail would need a waypoint per namespace, which is the ambient trade and a
  separate decision.
- **Two traps worth knowing**, both found by opening the UIs rather than by review:
  - Chart 90.0.0 defaults to `grafana:13.2.1-distroless`, which ships **without the
    core datasource plugins**. The provisioned datasource then has the right URL, a
    reachable Service, and no driver: every query returns nothing while the log says
    `Could not find plugin definition for data source`. The image is pinned to 12.1.1.
  - Prometheus pods carry `ambient.istio.io/bypass-inbound-capture`. Without it the
    mesh intercepts scraping and every target's identity becomes the proxy's rather
    than the workload's.

## 8. State & backend

- **S3 with native locking** (`use_lockfile`, Terraform ≥ 1.10) — no DynamoDB table.
- **Rotated customer-managed KMS key**, not SSE-S3, for key-policy control and an
  audit trail. Every principal running Terraform needs `kms:Decrypt` and
  `kms:GenerateDataKey` on it.
- **Partial backend config**, so one codebase serves both environments.
- `bootstrap` keeps local state — a durability risk, and also why a broken trust
  policy is always recoverable.

## 9. CI/CD

- **OIDC, no static keys.** Actions pinned to commit SHAs.
- **Two roles, split on read/write.** A pull request runs the workflow file from its
  own branch, so the job that only reads must never hold a credential that writes.

  | Role | Trusted claim | Used by |
  |---|---|---|
  | plan (read-only) | `:pull_request`, `:ref:refs/heads/*` | `terraform-plan`, `eks-upgrade-pr` |
  | deploy (write) | `:environment:<env>` only | `terraform-deploy`, `terraform-destroy`, `eks-upgrade` |

  GitHub stamps `environment:<name>` only for a job declaring an Environment. **The
  Environment's branch policy is load-bearing:** without it a pull request could
  declare the Environment and mint the deploy claim itself.
- **Application pipelines get their own roles**, also in `bootstrap` (`ecr.tf`):
  push (from `main` of the owner's repositories, only inside ci-templates'
  `service-release` at listed commits, `repository/apps/*` only, no delete) and read
  (app-gitops' CI). The workflow refuses an app that is not the calling repository's
  name, which keeps each repository to its own images; a new version of it needs its
  SHA in `ecr_push_workflow_shas` and an apply before callers move to it. ECR repositories are created by the pipeline on first
  push, outside Terraform state, so a teardown never deletes an image a values file
  pins. Both trusts list the two `sub` formats GitHub issues — `repo:<owner>/<repo>`
  and the immutable `repo:<owner>@<id>/<repo>@<id>` that newer repositories get; a
  trust with only the first silently refuses every new repository.
- **Deploys are never automatic on merge.** `workflow_dispatch`, gated on tests,
  `validate` and Trivy.
- **The plan is approved before it is applied**, per layer (`_terraform-apply.yml`):
  plan → a reviewer of the `<env>-approval` Environment reads it → that same file is
  applied. A plan that changes nothing asks for no approval.
  - The approval is its own Environment and its own job, without credentials. The
    deploy role trusts `environment:<env>`, so a reviewer on that one pauses the plan
    as well and approves blind.
  - `both` on a new environment is two approvals: `workload` cannot be planned until
    `foundation` exists.
  - The plan file waits in the state bucket (`plans/`), not in a workflow artifact:
    the repository is public, artifacts are downloadable, and a plan holds sensitive
    values in clear. It is deleted when the run ends. The run page lists addresses and
    actions only.
  - The run fails before planning if the approval Environment has no required
    reviewer: GitHub creates a missing Environment on first use, with no rules.
  - Not covered: `eks-upgrade`, which plans and applies phase by phase behind its own
    health gates, and `terraform-destroy`, which asks for a typed confirmation.
- **The plan role holds no write permission at all**, including the state lock — hence
  `-lock=false`, and `-refresh=false` for `workload`, whose in-cluster resources would
  need an Access Entry it deliberately lacks.
- **Gates:** `fmt`, `validate`, the layer-contract check, module tests with mocked
  providers, and Trivy. Every `.trivyignore` entry needs a written reason and a
  pointer to the section that accepts the trade-off.
- **Credential-free checks run before anything assumes a role.** `_terraform-validate`
  uses `init -backend=false`, so formatting and validity are decided without AWS,
  state or network; the plan waits on it. Code that does not type-check would fail a
  plan anyway, having assumed a role for nothing. It also covers the layer roots,
  which the module suites do not — those only `fmt` modules that have tests.
- **Reusable workflows, one implementation per check.** Files prefixed `_` are
  `on: workflow_call`; the unprefixed ones carry triggers. The deploy's gates call the
  same workflows the pull-request checks call, rather than repeating their steps —
  they used to be copies, and two had already drifted: the deploy's test gate had lost
  an `init` and its scan gate the SARIF upload.
  - The module list is **derived** from whichever directories contain `tests/`. It was
    a hand-written matrix in two files, and forgetting one meant the deploy gate
    silently skipped a new suite.
  - **Sharp edge:** a called workflow cannot hold a permission its caller lacks. The
    run is rejected at validation — `startup_failure`, no job, no log, and nothing in
    either file looking wrong. An expression on `permissions` is not valid syntax, so
    the caller must grant what the called workflow declares even when an input
    disables the step that needs it.
  - **Same symptom, different cause: a context used where it does not exist.** The
    `runner` context is available inside steps but not in a job's `env`, and
    `${{ runner.temp }}` there made `eks-upgrade` invalid as a whole — every dispatch a
    `startup_failure`, and every push to `master` a failed run named after the file
    path. YAML parsing passes it; GitHub's own validation catches it, too late, and
    so does `actionlint`, which the `lint` workflow now runs on every pull request
    touching a workflow or a shell script. Inside a step the shell variable
    (`$RUNNER_TEMP`) is the reliable form.
- **AWS auth is one composite action**, in [`ci-templates`](https://github.com/gulinux86/ci-templates),
  pinned by commit SHA. A tag is mutable: whoever controls that repository could
  repoint it and every consumer would run different code with no diff
  (`tj-actions/changed-files`, 2025). A composite action rather than a reusable
  workflow because it is steps, not a job — it runs on the caller's runner, and the
  credentials it exports are there for what follows.
- **The destroy has no gates, deliberately.** A failing test must not block a teardown
  someone needs — a recovery teardown is exactly when the repository is in a state
  that breaks checks. Its guard is the typed confirmation instead.

## 10. Environments

`hml` and `prod` are isolated by distinct VPC CIDRs, state keys and AWS roles. `hml`
is destroyed between sessions, which shapes several defaults — `Delete` reclaim, 24h
node expiry, a permissive API CIDR. Each is marked where it differs from prod.

**`prod` is declared, not provisioned.** Its tfvars carry a placeholder account
(`000000000000`) in `cluster_admin_role_arns`, and its `backend.hcl` points at the
same state bucket as `hml`, in the `hml` account. Bootstrapping a real prod account
means running `bootstrap` there, replacing the placeholder, and deciding whether
prod state stays in the shared bucket (§12).

## 11. Teardown

**Destroying this platform is not the reverse of applying it.** Controllers create AWS
resources Terraform never records, so `destroy` has no edge from them to the subnets
they occupy. The error names the subnet, never what holds it — after most of the
platform is gone.

Giving the ingress ALB to Terraform removed one source (§3). What remains cannot be:
**debris that does not exist until Terraform creates it.**

```
Terraform destroys      AWS leaves behind      which holds
──────────────────      ──────────────────     ───────────
system node group   →   VPC CNI interfaces →   the subnets
EKS cluster         →   eks-cluster-sg     →   the VPC
```

`terraform-destroy.yml` is ordered, not merely sequential:

| Step | Why here |
|---|---|
| Drain cluster-owned state | Freezes `syncPolicy.automated` first — `selfHeal` reads a deletion as an instruction to recreate — parents (`root`, `tenants`) before children and repeated until none is left automated, because a parent still automated restores its children from git. Deletes Karpenter `NodePool`s **before** the Applications, since deleting one is a request to Karpenter. Strips finalizers, which would hang the Helm uninstall, then deletes any NodePool that came back, since a stripped Application leaves its resources behind. |
| Terminate Karpenter instances | Its own step, **not** gated on a live cluster — it works from AWS tags, and the case that matters is the one where the cluster is gone. On the normal path it finds nothing, which is the signal the ordering is right. |
| Destroy workload | Removes the ALB, which is why the preflight follows it. |
| Preflight | Fails in seconds on anything unowned, rather than as a `DependencyViolation` forty minutes in. |
| Destroy foundation | Three passes with a sweep between each: node group → interfaces → cluster → security groups → the rest. |

**Rules, each learned the expensive way:**

- Identify leftovers by **ownership** (tags), never by name prefix or a count.
- Read the **state**, not the outputs — `terraform output` returned a warning *as the
  value* once, and nothing at all after `-target` rewrote it.
- The teardown may depend only on **what survives a partial destroy**: AWS tags and
  Terraform state. Everything Kubernetes-side is optional.
- **Release lags termination.** A sweep that breaks on its first empty result reports
  success seconds after terminating something.
- **Do not cancel a deploy or destroy once it has left the queue.** GitHub reports
  `queued` after a job is really running; cancelling one left resources in AWS but not
  in state. `terraform import` is the way back.
- A local `terraform destroy` runs none of this.

## 12. Known trade-offs to revisit for production

| Area | Current | Hardening step |
|---|---|---|
| API endpoint | Public + CIDR allowlist | Private-only + in-VPC runners |
| `public_access_cidrs` | `0.0.0.0/0` | Office/CI ranges only |
| Egress | NAT + overlapping endpoints | Drop NAT, complete the endpoint set |
| System node group | Sized for Argo CD; now also carries the whole metrics stack without Karpenter provisioning anything | Measure what it actually needs and shrink — the headroom is larger than assumed |
| Node instance types | Two explicit types — the account is on the **AWS Free Plan** and EC2 refuses anything else | Categories and generations, which is what Spot needs |
| Node AMIs | `al2023@latest` — unattended patches, non-reproducible | Pin and bump deliberately |
| Consolidation | On | Requires `requests=limits` for non-CPU resources on workloads |
| Ingress edge | Internal ALB, one gateway | `internet-facing` + ACM + WAF |
| ALB controller policy | Wider than the job it now does | Size it to registration |
| Personal notes in history | Three interview-preparation files sat in `docs/` of this **public** repository from June to October 2026, carrying a company name, a salary figure and a self-assessed skills gap. Removed from `HEAD` and gitignored; still reachable in older commits | `git filter-repo --path docs/ --invert-paths` followed by a force-push, which rewrites every commit hash. Worth doing, and worth doing deliberately rather than in the middle of other work |
| Cross-repo contract | `platform-gitops` hardcodes five names Terraform generates; nothing verifies they match | A check that reads `foundation/outputs.tf` and greps the manifests, the way `check-layer-contract.sh` does inside this repo |
| Trivy's blind spot | The scan does not read tfvars, so `public_access_cidrs = ["0.0.0.0/0"]` and `endpoint_public_access = true` never produce a finding. Two `.trivyignore` entries therefore suppress nothing | Pass `--tf-vars` per environment, and expect both entries to start doing real work |
| Scan threshold | The gate fails on HIGH/CRITICAL only. Six findings sit below it, unreviewed: no VPC flow logs, an unversioned bastion tooling bucket, log groups on the AWS-managed key, a security-group rule with no description | Decide each one rather than leaving the threshold to decide. Flow logs are the one with real forensic value |
| Module test coverage | 8 of 13 modules have suites. `bastion` is the gap that matters — nothing stops `associate_public_ip_address = true` | A suite asserting no public IP, SSM-only access, and no ingress rules |
| Branch protection | `master` takes changes only through a pull request with `lint`, `terraform-test`, `scan / trivy` and `check` (terraform-docs) green, administrators included. No approving review is required: a single maintainer cannot approve their own pull request. The plan is not required either, since it depends on AWS | A required review, and CODEOWNERS on `bootstrap/` and `.github/`, as soon as a second person can commit |
| Observability | In-cluster Prometheus + Grafana + Kiali; retention in hours, no volume, so metrics do not survive a teardown | Amazon Managed Prometheus for retention, with Grafana — managed or in-cluster — reading from it. Worth doing when there is a series anyone would compare against yesterday |
| Alerting | None. Alertmanager deliberately absent | A destination and an on-call story first; the component second |
| Grafana image | Pinned to 12.1.1, because chart 90.0.0's `13.2.1-distroless` default ships without the core datasource plugins | Unpin when the chart moves to a 13.x image that is not distroless |
| Mesh L7 metrics | Gateway only — ztunnel is L4 and reports no per-request data | A waypoint per namespace where pod-to-pod request detail is actually wanted |
| VPC CNI | Defaults | Dedicated IRSA, network policy, prefix delegation |
| State bucket | Single shared bucket | Per-account buckets + policies |
| CI deploy role | `AdministratorAccess` | Sized policy + permission boundary |
| Human cluster access | hml lists an IAM user and the account **root** | Per-session role, MFA, no standing cluster-admin |
| Prod approval | `terraform-deploy` asks for it with the plan on screen (§9); the `prod` Environment's own reviewer, which `terraform-destroy` and `eks-upgrade` rely on, also pauses each deploy job before that | Give destroy and upgrade an approval job too, then drop the reviewer from `prod` |
| Teardown | Ordered, with sweeps | Exercise the sweeps' delete paths |
| Upgrade readiness | `eks-upgrade` blocks on PDBs that allow no disruption and on a traffic path below two-on-two-nodes; application single replicas and PDB-less workloads are warnings, and failed probe requests a warning, unless `strict` is set | `strict` on by default, once every workload carries replicas and a PDB |
| Application capacity | One NodePool, Spot first with on-demand fallback; consolidation then moves on-demand nodes onto Spot, so every application node — and the platform pods that spill onto them, gateway and CoreDNS included — runs on Spot | An on-demand base with Spot overflow: two weighted NodePools, the base capped with one node of headroom (a drift launches the replacement first — with no room it goes to Spot) and consolidated only when empty, the Spot pool consolidated when underused; applications on an HPA, with Argo CD ignoring `/spec/replicas` rather than the field leaving the Deployment, which would apply as one replica |
| Components without a matrix | Gateway API, kube-prometheus-stack, Kiali and the AWS Load Balancer Controller publish no Kubernetes compatibility matrix; `eks-upgrade` reports them as unverified and relies on EKS upgrade insights for removed APIs | Read their release notes per upgrade |

## 13. Upgrades

The procedure — inputs, steps, reading the result, what to do when a run stops — is
`UPGRADING.md`. This section is why it is built the way it is.

**The version lives in Terraform and stays there.** `kubernetes_version` drives the
control plane, the system node group and the add-on pins. Upgrading from outside —
`aws eks update-cluster-version` — would leave tfvars a minor behind; the next plan
would try to move the cluster back, EKS refuses downgrades, and every deploy would
fail until someone edited the file. `ignore_changes = [version]` avoids that by
removing the version from code, which is the larger problem.

So the pipeline drives Terraform rather than going around it, in two workflows:

| Workflow | Does | Writes to AWS |
|---|---|---|
| `eks-upgrade-pr` | Checks the step is one minor, resolves each add-on's EKS-default version for it — never below the current pin, since EKS does not downgrade add-ons — rewrites the seven values in hml **and** prod, pushes `upgrade/eks-<minor>` and opens a pull request | No — plan role |
| `eks-upgrade` | Upgrades one environment's live cluster in phases, checking between them | Yes — deploy role, Environment-gated |

The checks run on the pull request like on any other. GitHub documents that events
caused by `GITHUB_TOKEN` start no workflows, so the pull request was first opened as a
draft, with the checks also listening for `ready_for_review` — a person's event. In
practice its `opened` event ran every check each time (attributed to whoever
dispatched the workflow), and marking it ready then started a duplicate set that
cancelled the first and left the pull request red. So it opens ready, and the
fallback, should the checks ever not start, is closing and reopening it. Opening it
needs the repository setting "Allow GitHub Actions to create and approve pull
requests"; without it the workflow leaves a compare link in its summary.

**`eks-upgrade`, step by step.** Every step before phase 1 only reads, except the
probe, the settle and the hold, which change nothing a client would notice:

| # | Step | Blocks on |
|---|---|---|
| 1 | Gates — tests, validate, Trivy (the deploy's own) | any failure |
| 2 | Preflight — one minor up, cluster `ACTIVE`, EKS upgrade insights | an insight `ERROR` |
| 3 | Compat — component matrices, against what runs | an unsupported or unverifiable component; an Application not Synced |
| 4 | Workloads — PDBs, replicas | a PDB allowing no disruption (singles and PDB-less only with `strict`) |
| 5 | Probe start — the bastion's loop through the ALB | a baseline that is not all 200 |
| 6 | Traffic path, `--settle` — bootstrap leftovers restarted first | anything short of two-on-two-nodes under a PDB; an incomplete data plane |
| 7 | Hold — Karpenter nodes `do-not-disrupt` | — |
| 8–11 | Phases 1–4, each followed by the health gate | the gate not passing in ten minutes |
| 12 | Verify — every node on the target, every workload and Application healthy | anything not settled in fifteen minutes |
| 13 | Report — the probe's results per phase, in the run summary | failed requests, with `strict` |
| 14 | Residual — a full plan, reported, never applied | — |

**Phases, in the order the code already implies.** `module.eks_addons` declares
`depends_on = [module.eks_managed-node-group]`, so a `-target` on the add-ons pulls in
the nodes; the order is therefore control plane → system nodes → add-ons → Karpenter
nodes. A plain `terraform-deploy` applies the same order in one pass; the upgrade
workflow adds a saved, targeted plan per phase and a check after each one.

| Phase | What moves pods | Checked after |
|---|---|---|
| Control plane | Nothing — EKS replaces API servers; pods keep running | Cluster `ACTIVE`, reports the target version |
| System node group | EKS: a new node first, then cordon, drain against PDBs, terminate — `max_unavailable = 1` | Every node group node on the target and Ready |
| Add-ons | Rolling updates of their own DaemonSets/Deployments | Every add-on `ACTIVE` |
| Karpenter nodes | Karpenter's drift, released only now (below) — once every EC2NodeClass has resolved an image for the target — replacing nodes at the NodePool budget (`nodes: "1"`) | Every `karpenter.sh/nodepool` node on the target and Ready |

After each phase a **health gate** waits — up to ten minutes, then stops the run —
until every node is Ready and schedulable, the per-node data plane (CNI, kube-proxy,
ztunnel, istio-cni) has a current Ready pod everywhere, the traffic path is back to
two replicas on two nodes, every Argo CD Application is Synced and Healthy, and the
probe's last fifty requests answered. The next phase never starts on top of the last
one's damage. Then every Deployment, StatefulSet and Application must be healthy, and
a closing full plan reports — never applies — anything else pending.

**Applications move last, and that has to be enforced.** The EC2NodeClass selects
`al2023@latest`; the alias resolves through an SSM path that carries the cluster's
minor, so the moment the control plane reports the target every Karpenter node is
drifted — and Karpenter started replacing them while the system node group was still
rolling. Pinning the alias to an AMI version does not help; the path still carries
the minor. The first hml rehearsal had the gateway, the applications and istiod in
motion at once. So before phase 1 the workflow marks each Karpenter node
`karpenter.sh/do-not-disrupt`, which stops drift and consolidation (not expiry or a
Spot interruption — those are not Karpenter's choice), and releases them in phase 4.
It is set on the Node, not the NodePool, so Git does not change and Argo CD has
nothing to revert; a label records which nodes the run marked, so an annotation set by
hand survives the release. A failed run leaves them held — its resume should not find
them moving — and says so.

The release waits for the image first. Drift launches each replacement from what the
EC2NodeClass resolved, and Karpenter re-resolves every five minutes, not when the
control plane moves. Released too early, nodes would be replaced with the old minor's
image and the wait for the target would time out an hour later; if the alias has no
image for the minor (a pinned release older than it), the NodeClass resolves nothing
and no node can launch at all. `eks-upgrade.sh ami` waits up to fifteen minutes for
every EC2NodeClass to report `AMIsReady` with images named for the target
(`amazon-eks-node-al2023-x86_64-standard-<minor>-v<release>`) and stops the run with
the nodes still held otherwise.

**No `kubectl drain`, and no uncordon.** Both node owners already surge, cordon and
drain against PDBs; a drain from the pipeline would race them. And EKS replaces
nodes rather than upgrading them in place, so a drained node is terminated, not
returned to service. Pods land on the replacement because it carries the same labels
and taints — there is nothing to move back.

**The node group had to learn the cluster's version.** `aws_eks_node_group` carried
no `version`, so it kept the one it was created with: a control-plane upgrade left the
system nodes a minor behind with no diff in any plan. It now takes
`kubernetes_version`, and `cluster_name` already makes it wait for the control plane.

**Every component on top of EKS must support the target — checked before anything
moves.** The six EKS add-ons are covered by `bump`, which only picks versions EKS lists
as compatible. Helm-installed components are not, and their charts cannot say:
`kubeVersion` is a floor where it exists at all, never a ceiling. So `compat` reads each
project's own matrix, from the file its documentation is generated from:

| Component | Source |
|---|---|
| Karpenter | `compatibility.yaml`, aws/karpenter-provider-aws |
| Istio | `supportStatus.yml`, istio/istio.io |
| cert-manager | supported-releases table, cert-manager/website |
| Argo CD | `tested-kubernetes-versions.md`, argoproj/argo-cd, per release branch |

Read at run time rather than copied, because a copy is one more version list to forget.
It fails closed: an unreachable matrix, or a release the matrix no longer lists, blocks
like an unsupported one. Components are discovered — every external source of every
Application in the platform repository, every `helm_release` in the workload layer — so
a new one is checked, or reported unverified, without a script change. Applications
sourced from the apps repository (`apps_repo_url`) are skipped: they are workloads,
which the `workloads` step judges by replicas and PDBs instead. On a live
cluster every Application must also be `Synced`, or the declared versions say nothing
about the running ones. Karpenter is the sharpest case: a controller that does not
support the new API server stops provisioning, and the node phases depend on it.

`eks-upgrade-pr` runs it before pushing a branch; `eks-upgrade` again before the
control plane moves, since that is the step with no way back.

**The traffic path blocks; applications warn.** A drain evicts; whether that is
visible depends on what was evicted. Some components are on every request's path —
the gateway, CoreDNS, istiod (a pod on a new node cannot connect until ztunnel has its
certificate from istiod), the Load Balancer Controller (which moves the ALB's targets
as the gateway pods move) and Karpenter (which provisions what the drains need). One
replica of any of them is an outage for every application at once; the first hml
rehearsal lost three requests to an istiod moved mid-drain. So `platform` blocks,
with or without `strict`, unless each runs two or more replicas, all available, Ready
on at least two nodes, under a PDB that allows a disruption now — and the node data
plane is complete. Gateways are found by label; a gateway pod in a namespace that
asks for the ALB readiness gate must carry it.

Two of those findings come from the order a new cluster comes up in, not from a
setting, and every fresh hml had one: replicas scheduled while one node had
registered — a topology spread counts the nodes that exist and never moves a pod
afterwards, so CoreDNS sat twice on one node despite `DoNotSchedule` — and gateway
pods created before the TargetGroupBinding their readiness gate is injected from.
A restart is the whole fix, so `platform --settle` rolls just those Deployments, under
their PDBs, while the probe is already running, and checks again; anything else still
blocks. For applications the preflight reads the cluster before anything moves:

- **Blocks:** a PDB allowing zero disruptions. EKS abandons a node group update after
  15 minutes of failed evictions; Karpenter waits indefinitely. Either way it is better
  found before the control plane moved.
- **Warns** (blocks with `strict`): a single replica — down from eviction until its
  replacement is Ready — and several replicas with no PDB, which one drain may evict
  together. Also pods annotated `karpenter.sh/do-not-disrupt`, which hold their node.

What makes a workload pass: 2+ replicas, a PDB (`minAvailable: 1` or
`maxUnavailable: 1`), a readiness probe, `topologySpreadConstraints` across nodes, and
a `preStop` delay long enough for the ALB to deregister the target.

"Long enough" is longer than it looks. Deregistering is the Load Balancer Controller's
job, and the controller runs on the system node group: when a drain takes its leader,
nothing deregisters anything until a new leader holds the lease — 21 seconds,
measured. A gateway pod on the same node, drained in the same moment, stopped at the
end of a 15-second sleep and the ALB sent requests to it until then. So the gateway
(platform-gitops) runs only on Karpenter's nodes, which move in phase 4 after the
controller has settled, and sleeps 40 seconds; an application behind an ALB of its
own needs the same margin.

**Availability is measured, not inferred.** For the whole run a loop on the bastion
requests a path (`probe-path`, default `/sim/`) through the internal ingress ALB, five
times a second. The bastion because it is the one host no phase replaces — a probe pod
would be evicted by the drains it is observing, its counts with it; and through the
ALB because that is a client's path, with target registration, the gateway's drain and
its readiness gate on it. The path must answer before anything moves. Each phase
writes a timestamp as it starts, and the run summary splits the results on them:
requests and failures per phase, with the first failure's time. Failures are a
warning, or fail the run with `strict` — after the fact either way, since nothing
undoes a phase; the point is that "no request failed" is a number in the summary,
not an impression.

**What the rehearsals measured** (hml, 1.35 → 1.36, three-replica app on Spot):

| Run | Probe | Failed | Where |
|---|---|---|---|
| Before the traffic-path gate, the hold and the probe | in-cluster load generator, ~4,800 requests | 3 | phase 2: a pod started while the only istiod was being moved could not connect |
| After them | through the ALB, 6,826 requests | 0 | — |
| Second run, 2026-10-31 | through the ALB, 7,676 requests | 3 | phase 2: a gateway pod drained with the Load Balancer Controller's leader on the same system node; nothing deregistered it for 21s, past its 15s `preStop`. Fixed by keeping the gateway on Karpenter's nodes with a 40s `preStop` |
| With that fix, 2026-10-31 | through the ALB, 7,113 requests | 0 | — the system node group rolled with the controller on it and the gateway held on Karpenter's nodes until phase 4 |

**One cluster at a time.** hml first, verified end to end; then prod through its
Environment's reviewer. Nothing enforces the order across accounts — prod's deploy
role cannot see hml — so it is a procedure, written in the workflow's summary.

**Resuming.** Each phase applies a saved plan, which is a no-op when there is
nothing to do, and the preflight accepts a cluster already on the target. A run that
stopped partway is resumed by running it again: the probe restarts with an empty log
(the report covers that run only), the settle and the hold are repeated, and nodes a
failed run left held are released in phase 4 as usual. The phases deliberately do not
branch on `-detailed-exitcode`: in CI `terraform` is setup-terraform's wrapper, which
reports exit 2 ("changes") as 0, and the first hml upgrade skipped its control-plane
phase that way — stopped by the version check right after it, before any node moved.
