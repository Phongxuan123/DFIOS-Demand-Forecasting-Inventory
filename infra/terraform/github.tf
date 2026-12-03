# GitHub Actions deploy role (OIDC, no long-lived keys), only when enable_github_deploy = true.
# Used by .github/workflows/deploy.yml: upload the backend bundle and the FE build, invalidate CloudFront, run
# infra/scripts/deploy.sh on the API host through SSM Run Command. Trusted only for workflows of
# var.github_repository running on refs/heads/<github_deploy_branch> (workflow_run and manual runs on main).

locals {
  github_enabled = var.enable_github_deploy

  # Subjects allowed to assume the deploy role: the ID-qualified format GitHub issues now and the legacy one.
  github_owner     = split("/", var.github_repository)[0]
  github_repo_name = split("/", var.github_repository)[1]
  github_oidc_subjects = compact([
    "repo:${var.github_repository}:ref:refs/heads/${var.github_deploy_branch}",
    var.github_repository_ids == null ? "" : format(
      "repo:%s@%s/%s@%s:ref:refs/heads/%s",
      local.github_owner, var.github_repository_ids.owner,
      local.github_repo_name, var.github_repository_ids.repository,
      var.github_deploy_branch,
    ),
  ])

  github_oidc_provider_arn = (
    var.create_github_oidc_provider
    ? one(aws_iam_openid_connect_provider.github[*].arn)
    : "arn:aws:iam::${local.account_id}:oidc-provider/token.actions.githubusercontent.com"
  )
}

resource "aws_iam_openid_connect_provider" "github" {
  count = local.github_enabled && var.create_github_oidc_provider ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_policy_document" "github_assume" {
  count = local.github_enabled ? 1 : 0

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.github_oidc_subjects
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  count = local.github_enabled ? 1 : 0

  name               = "${local.name}-github-deploy"
  assume_role_policy = data.aws_iam_policy_document.github_assume[0].json
}

data "aws_iam_policy_document" "github_deploy" {
  count = local.github_enabled ? 1 : 0

  statement {
    sid       = "FrontendBucketList"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.frontend.arn]
  }

  statement {
    sid       = "FrontendBucketWrite"
    actions   = ["s3:PutObject", "s3:DeleteObject", "s3:GetObject"]
    resources = ["${aws_s3_bucket.frontend.arn}/*"]
  }

  # backend bundles: releases/<sha>.tar.gz, copied to releases/current.tar.gz (deploy_source = s3)
  statement {
    sid       = "BackendReleases"
    actions   = ["s3:PutObject", "s3:GetObject"]
    resources = ["${aws_s3_bucket.artifacts.arn}/releases/*"]
  }

  dynamic "statement" {
    for_each = local.use_domain ? [1] : []
    content {
      sid       = "InvalidateCloudFront"
      actions   = ["cloudfront:CreateInvalidation", "cloudfront:GetInvalidation"]
      resources = [aws_cloudfront_distribution.frontend[0].arn]
    }
  }

  statement {
    sid     = "RunDeployOnApiHost"
    actions = ["ssm:SendCommand"]
    resources = [
      aws_instance.api.arn,
      "arn:aws:ssm:${var.region}::document/AWS-RunShellScript",
    ]
  }

  statement {
    sid       = "ReadCommandResult"
    actions   = ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "github_deploy" {
  count = local.github_enabled ? 1 : 0

  name   = "${local.name}-github-deploy"
  role   = aws_iam_role.github_deploy[0].id
  policy = data.aws_iam_policy_document.github_deploy[0].json
}
