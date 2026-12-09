# Plan-mode unit tests for the read-only accounts. Mocked providers: no
# credentials, nothing created.
#
# What they guard: a read-only account's secret lands where External Secrets'
# aws-platform store can serve it (platform/), can be recreated by the next deploy
# (no recovery window), and admin can never be declared as "read-only".

mock_provider "aws" {}
mock_provider "helm" {}
mock_provider "random" {}

variables {
  tags              = { Project = "eks" }
  chart_version     = "9.0.0"
  readonly_accounts = ["backstage"]
}

run "secret_under_platform_and_recreatable" {
  command = plan

  assert {
    condition     = aws_secretsmanager_secret.readonly["backstage"].name == "platform/argocd/backstage"
    error_message = "the credentials must live under platform/, the only prefix the operator serves to platform namespaces"
  }

  assert {
    condition     = aws_secretsmanager_secret.readonly["backstage"].recovery_window_in_days == 0
    error_message = "a recovery window would block the next deploy from recreating the same secret"
  }
}

run "none_by_default" {
  command = plan

  variables {
    readonly_accounts = []
  }

  assert {
    condition     = length(aws_secretsmanager_secret.readonly) == 0
    error_message = "no account, no secret"
  }
}

run "admin_is_refused" {
  command = plan

  variables {
    readonly_accounts = ["admin"]
  }

  expect_failures = [var.readonly_accounts]
}
