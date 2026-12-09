# Reads the foundation layer outputs (cluster, OIDC, endpoint, CA, tags...).
data "terraform_remote_state" "foundation" {
  backend = "s3"
  config = {
    bucket = var.foundation_state_bucket
    key    = var.foundation_state_key
    region = var.region
  }
}

module "eks_aws_load_balancer_controller" {
  source       = "./modules/aws-load-balancer-controller"
  project_name = data.terraform_remote_state.foundation.outputs.project_name
  tags         = data.terraform_remote_state.foundation.outputs.tags
  oidc         = data.terraform_remote_state.foundation.outputs.oidc
  cluster_name = data.terraform_remote_state.foundation.outputs.cluster_name
  region       = var.region
  vpc_id       = data.terraform_remote_state.foundation.outputs.vpc_id
}

# The platform's ingress edge, owned by Terraform.
#
# The load balancer, its target group and its security group are declared here so
# that `terraform destroy` holds the edge from the load balancer to the subnets it
# occupies. Previously a controller created that load balancer in response to a
# Gateway in Git, it never entered state, and its ENIs held the private subnets
# through four failed destroys (ARCHITECTURE.md §3, §11).
#
# The cluster's only involvement is a TargetGroupBinding, which registers pod IPs
# into a target group it does not own.
module "platform_ingress" {
  source       = "./modules/platform-ingress"
  project_name = data.terraform_remote_state.foundation.outputs.project_name
  tags         = data.terraform_remote_state.foundation.outputs.tags

  vpc_id             = data.terraform_remote_state.foundation.outputs.vpc_id
  vpc_cidr           = data.terraform_remote_state.foundation.outputs.vpc_cidr
  private_subnet_ids = data.terraform_remote_state.foundation.outputs.private_subnet_ids

  gateway_namespace    = var.gateway_namespace
  gateway_service_name = var.gateway_service_name
  listener_port        = var.ingress_listener_port

  # TargetGroupBinding is the controller's CRD, so the controller has to be
  # installed before the binding can be accepted.
  depends_on = [module.eks_aws_load_balancer_controller]
}

# The External Secrets Operator's AWS identity: one role, via Pod Identity, reading
# apps/* in Secrets Manager for every application.
#
# One role rather than one per application, so admitting an application is a change
# in platform-gitops and never an apply here. What keeps applications out of each
# other's secrets is an admission policy in platform-gitops
# (components/policies/tenant-secrets.yaml), not this role — see the module's iam.tf.
module "external_secrets_identity" {
  source       = "./modules/external-secrets-identity"
  project_name = data.terraform_remote_state.foundation.outputs.project_name
  tags         = data.terraform_remote_state.foundation.outputs.tags
  cluster_name = data.terraform_remote_state.foundation.outputs.cluster_name
}

# Argo CD. Installed after the load-balancer controller, in the last layer applied —
# so it lands on a cluster that already has its network, nodes and controllers.
#
# This module installs Argo CD bare: no Application, no repository. What it
# establishes is the CRDs and controllers; `argocd_bootstrap` below wires the
# repository up once they exist.
module "argocd" {
  source        = "./modules/argocd"
  tags          = data.terraform_remote_state.foundation.outputs.tags
  chart_version = var.argocd_chart_version

  # Backstage's Argo CD plugin reads application status through this account.
  readonly_accounts = var.argocd_readonly_accounts
  server_insecure   = var.argocd_server_insecure

  # Not a dependency Terraform can infer, and not strictly required — but it keeps
  # the apply order legible: cluster add-ons first, then the GitOps controller.
  depends_on = [module.eks_aws_load_balancer_controller]
}

# Default StorageClass. The EBS CSI driver is installed by the foundation layer,
# but a driver with no StorageClass provisions nothing — see the module README.
module "storage" {
  source         = "./modules/storage"
  reclaim_policy = var.storage_reclaim_policy
}

# The handover: Terraform creates the privilege boundary and one root Application,
# then stops. Everything else reaches the cluster through Argo CD, from Git.
module "argocd_bootstrap" {
  source    = "./modules/argocd-bootstrap"
  namespace = module.argocd.namespace

  platform_repo_url      = var.platform_repo_url
  platform_repo_revision = var.platform_repo_revision
  apps_repo_url          = var.apps_repo_url
  platform_source_repos  = var.platform_source_repos
  apps_source_repos      = var.apps_source_repos
  apps_namespaces        = var.apps_namespaces

  # The projects and the root app are meaningless until Argo CD's CRDs exist. The
  # operator's Pod Identity association has to exist before Argo CD starts its pods:
  # credentials are injected at pod creation, and a pod started earlier never gets
  # them.
  depends_on = [module.argocd, module.external_secrets_identity]
}
