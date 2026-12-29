# eks-terraform

[Português](README.pt.md) · English

A private Amazon EKS platform in Terraform, handed over to Argo CD.

Terraform builds the network, the cluster and the AWS-side plumbing, then stops at a
deliberate boundary: two Argo CD `AppProject`s and one root `Application`. Everything
above that comes from
[`platform-gitops`](https://github.com/gulinux86/platform-gitops) — Gateway API,
cert-manager, Istio in ambient mode, Karpenter, External Secrets, and every
application.

Design decisions and their trade-offs are in **`ARCHITECTURE.md`**. Read the relevant
section before changing a security-shaped default. Upgrading a cluster's Kubernetes
version has its own runbook, **`UPGRADING.md`**.

```
bootstrap/   state bucket (KMS) + OIDC roles + Spot SLR   run once per account
             + ECR roles for application pipelines
foundation/  VPC · EKS · KMS · system nodes · bastion    ─┐
             VPC endpoints · core add-ons · Karpenter IAM │ terraform_remote_state
workload/    ALB controller · ingress ALB · storage      ←┘
             External Secrets' Pod Identity role
             Argo CD + the handover
                      └──▶ platform-gitops
```

- **Nothing is internet-facing.** Compute is private, the ingress ALB is `internal`,
  the bastion has no public IP — SSM Session Manager only.
- **The ingress edge belongs to Terraform**, not to a controller reacting to a
  manifest. That is what makes the teardown ordered (§3, §11).
- **Capacity is on demand.** A fixed node group hosts the controllers; Karpenter
  provisions the rest and consolidates it away when idle.
- **Two IAM roles, split on read/write.** A pull-request plan cannot mutate AWS.

## Layers

| Layer | Owns | State |
|---|---|---|
| `bootstrap` | State bucket, OIDC roles (Terraform plan/deploy, ECR push/read), EC2 Spot service-linked role | local, not committed |
| `foundation` | VPC, EKS, KMS, system node group, bastion, endpoints, core add-ons, Karpenter's AWS prerequisites | `foundation/<env>/terraform.tfstate` |
| `workload` | ALB controller, ingress ALB, StorageClass, External Secrets' identity, Argo CD, the handover | `workload/<env>/terraform.tfstate` |

Everything above the handover arrives from `platform-gitops`: Gateway API,
cert-manager, Istio ambient, Karpenter, External Secrets, the metrics stack
(Prometheus, Grafana, Kiali), and the applications admitted in its `tenants/`.
Admitting an application needs nothing from this repository.

`workload` reads `foundation` outputs, so **`foundation` applies first**.
`foundation/outputs.tf` is that contract — `scripts/check-layer-contract.sh` guards it
in CI. Kubernetes version and add-on pins live in
`environments/<env>/terraform.tfvars`; **bump them together**.

## Usage

Terraform `~> 1.10`. Each layer uses a partial backend from
`environments/<env>/backend.hcl`.

```bash
terraform -chdir=bootstrap init && terraform -chdir=bootstrap apply -var environment=hml   # once per account

terraform -chdir=foundation init  -backend-config=environments/hml/backend.hcl
terraform -chdir=foundation apply -var-file=environments/hml/terraform.tfvars

terraform -chdir=workload   init  -backend-config=environments/hml/backend.hcl
terraform -chdir=workload   apply -var-file=environments/hml/terraform.tfvars
```

Credential-free checks, the same ones CI runs:

```bash
terraform fmt -check -recursive
terraform -chdir=foundation init -backend=false && terraform -chdir=foundation validate
terraform -chdir=workload   init -backend=false && terraform -chdir=workload   validate
./scripts/check-layer-contract.sh
trivy config --severity HIGH,CRITICAL --ignorefile .trivyignore .

terraform -chdir=foundation/modules/network init -backend=false   # mocked providers,
terraform -chdir=foundation/modules/network test                  # no AWS, no infra
```

**Tearing down: use `terraform-destroy.yml`, not a local `terraform destroy`.**
Controllers create AWS resources Terraform never records, and those hold subnets after
the cluster is gone. The workflow freezes Argo CD, drains Karpenter while its
controller is alive, terminates what survives, checks the VPC, then destroys in three
passes with a sweep between each. A local destroy does none of that — see §11.

**Cluster access.** The `hml` API endpoint is public and CIDR-gated:

```bash
aws eks update-kubeconfig --region us-east-1 --name eks-hml-cluster
```

Or through the bastion, which already has `kubectl` — and is also where the internal
ingress ALB answers from (its addresses are private to the VPC):

```bash
aws ssm start-session --target "$(terraform -chdir=foundation output -raw bastion_instance_id)"
```

```bash
# locally: the ALB's name
aws elbv2 describe-load-balancers --names eks-hml-platform-ingress \
  --query 'LoadBalancers[0].DNSName' --output text
# on the bastion
curl -s http://<that name>/sim/
```

Nothing in the platform is exposed; reach the UIs by port-forward:

```bash
kubectl -n argocd        port-forward svc/argocd-server 8080:80               # :8080  admin
kubectl -n observability port-forward svc/kube-prometheus-stack-grafana 3000:80   # :3000  admin
kubectl -n observability port-forward svc/kiali 20001:20001                   # :20001 no login
kubectl -n backstage     port-forward svc/backstage 7007:7007                 # :7007  GitHub sign-in
```

Argo CD serves plain HTTP inside the cluster (`argocd_server_insecure`), hence port 80.

Argo CD's password is in `argocd-initial-admin-secret` (created at install, new with
each cluster). Grafana's is in `grafana-admin`, generated once in the cluster by
platform-gitops (`components/observability/credentials`) — stable for the cluster's
life, not regenerated on every render:

```bash
kubectl -n argocd        get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
kubectl -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

Kiali is read-only and unauthenticated, because the only way to reach it is a
port-forward from a machine that already has cluster credentials.

**Kiali needs traffic before it shows anything.** Its graph is drawn from
`istio_requests_total`, which only accumulates while requests flow — a quiet cluster
renders an empty topology that looks like a mesh problem.

**Upgrading a cluster.** Never with `terraform-deploy` alone, and never from outside
Terraform — the full procedure, the run's steps and what to do when one stops are in
[`UPGRADING.md`](UPGRADING.md); the reasons in §13. In short:

1. `eks-upgrade-pr` with the next minor — opens a pull request moving the version and
   the six add-on pins in both environments. Merge it once its checks pass.
2. `eks-upgrade` for `hml`, `strict` off the first time. Read the run summary: the
   traffic-path check, then requests and failures per phase through the ingress ALB.
3. `eks-upgrade` for `prod`, through its Environment's reviewer.

Delete `upgrade/eks-<minor>` after the merge if it is still there — `eks-upgrade-pr`
refuses to overwrite an existing branch.

## CI/CD

| Workflow | Trigger | What it does |
|---|---|---|
| `terraform-plan` | PR, dispatch | `validate` first (credential-free), then `plan` per layer; comments on the PR |
| `terraform-test` | PR, dispatch | `terraform test` on every module with a `tests/` directory — mocked, no credentials |
| `security-scan` | PR, dispatch | Trivy IaC scan; fails on HIGH/CRITICAL |
| `terraform-docs` | PR, dispatch | Fails when a README between the `BEGIN_TF_DOCS` markers is out of date |
| `lint` | PR, dispatch | actionlint on the workflows (expressions, contexts, and shellcheck on every `run:` block) and shellcheck on every tracked `*.sh` |
| `terraform-deploy` | dispatch (env + layer) | Gated on tests, validate and Trivy; then, per layer, plan → approval on the run page → apply of that same plan (§9) |
| `terraform-destroy` | dispatch (env + layer + typed confirm) | Ordered teardown (§11) |
| `eks-upgrade-pr` | dispatch (target minor) | Bumps the Kubernetes version and the six add-on pins in hml and prod, checks Karpenter, Istio, cert-manager and Argo CD support it; pushes a branch and opens the PR (§13) |
| `eks-upgrade` | dispatch (env) | Upgrades a live cluster: preflight, component compatibility, traffic-path redundancy, then control plane, system nodes, add-ons and — held until last — Karpenter nodes, with a health gate after each phase and a probe through the ingress ALB reporting failed requests per phase (§13) |

Files prefixed `_` are reusable (`on: workflow_call`) and are not dispatched directly.
The deploy's gates call the same workflows the pull-request checks call, so a gate
cannot drift from the check it mirrors. AWS auth comes from a composite action in
[`ci-templates`](https://github.com/gulinux86/ci-templates), pinned by commit SHA.

**Adding a test suite needs no workflow edit** — the module list is derived from
whichever directories contain `tests/`.

Six of twelve modules have suites: `network`, `cluster`, `eks-addons`, `karpenter`,
`managed-node-group`, `platform-ingress` — 16 run blocks, 55 assertions, all with
mocked providers. They assert security invariants, not resource counts: that public
subnets carry no `role/elb` tag, that the ingress load balancer is `internal`, that
Karpenter can only terminate what carries both of its tags, that the system nodes
follow the cluster's version, that CoreDNS is spread across nodes. `bastion` is the
gap that matters (§12).

Deploys are never automatic on merge. `master` is the single deploy source;
pull-request plans always resolve to `hml`.

`master` is protected: every change goes through a pull request, and `lint`,
`terraform-test`, `scan / trivy` and `check` (terraform-docs) must be green to merge.
No approving review is required, since there is a single maintainer (§12).

Two roles: the plan role is read-only and trusted for `:pull_request`; the deploy role
is write and trusted **only** for `:environment:<env>`. GitHub stamps that claim only
for a job declaring an Environment, and the Environment's branch policy (`master`
only) is what stops a branch minting it for itself. See §9.

Secrets per account: `<ENV>_PLAN_ROLE_ARN`, `<ENV>_DEPLOY_ROLE_ARN`.

`bootstrap` also holds the roles application pipelines use (`ecr.tf`):
`github-actions-ecr-push` for ci-templates' `service-release` (from `main` only,
`apps/*` only) and `github-actions-ecr-read` for app-gitops' CI. Their ARNs go in each
application repository (`ECR_PUSH_ROLE_ARN`) and in app-gitops (`ECR_READ_ROLE_ARN`).

## Layout

```
bootstrap/     state bucket + OIDC roles + ECR roles + Spot service-linked role
foundation/    main.tf outputs.tf variables.tf backend.tf provider.tf
               environments/{hml,prod}/{terraform.tfvars,backend.hcl}
               modules/{network,cluster,managed-node-group,bastion,
                        vpc-endpoints,eks-addons,karpenter}/
workload/      same shape
               modules/{aws-load-balancer-controller,platform-ingress,
                        storage,external-secrets-identity,argocd,
                        argocd-bootstrap}/
scripts/       check-layer-contract.sh · eks-upgrade.sh
.github/       plan · test · security-scan · docs · lint · deploy · destroy ·
               eks-upgrade-pr · eks-upgrade
.trivyignore   accepted exceptions — each needs a written reason
UPGRADING.md   the EKS upgrade runbook
```

Module `README.md`s are terraform-docs output under a handwritten title; regenerate
with `terraform-docs -c .terraform-docs.yml <dir>` rather than hand-editing — CI
fails the pull request otherwise. Adding a test suite needs no workflow edit (see CI/CD).
