# Passwords for the read-only accounts (helm.tf), and where their consumers read
# them: Secrets Manager platform/argocd/<name>, served to platform namespaces by
# External Secrets (the operator's role reads platform/*, eks-terraform's
# external-secrets-identity module).
#
# Created and destroyed with the cluster. recovery_window_in_days = 0 so the next
# deploy can create the same name at once: a secret pending deletion would block it.

resource "random_password" "readonly" {
  for_each = toset(var.readonly_accounts)

  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "readonly" {
  for_each = toset(var.readonly_accounts)

  name                    = "platform/argocd/${each.value}"
  description             = "Argo CD read-only account ${each.value} (eks-terraform workload, module argocd)"
  recovery_window_in_days = 0

  tags = var.tags
}

resource "aws_secretsmanager_secret_version" "readonly" {
  for_each = toset(var.readonly_accounts)

  secret_id = aws_secretsmanager_secret.readonly[each.value].id
  secret_string = jsonencode({
    ARGOCD_USERNAME = each.value
    ARGOCD_PASSWORD = random_password.readonly[each.value].result
  })
}
