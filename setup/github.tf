# GitHub Actions logs in with a short-lived token. Which role it may take depends on the token's subject.

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

locals {
  subjects = {
    pr         = "${var.github_sub_prefix}:pull_request"
    staging    = "${var.github_sub_prefix}:environment:staging"
    production = "${var.github_sub_prefix}:environment:production"
  }
}

data "aws_iam_policy_document" "github_trust" {
  for_each = local.subjects

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [each.value]
    }
  }
}

resource "aws_iam_role" "github" {
  for_each           = local.subjects
  name               = "resume-github-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.github_trust[each.key].json
}

# ---- Staging and production: the same shape, each naming only its own resources ----

data "aws_iam_policy_document" "deploy" {
  for_each = local.envs

  statement {
    sid       = "OwnState"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = [local.state_arn[each.key], "${local.state_arn[each.key]}.tflock"]
  }
  statement {
    sid       = "OwnStateLock"
    actions   = ["s3:DeleteObject"]
    resources = ["${local.state_arn[each.key]}.tflock"]
  }
  statement {
    sid       = "ListBuckets"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${var.state_bucket}", aws_s3_bucket.packages.arn]
  }
  statement {
    sid       = "ReadPackages"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.packages.arn}/*"]
  }

  # Only staging stores packages and marks one as passed; production can only read them.
  dynamic "statement" {
    for_each = each.key == "staging" ? [1] : []
    content {
      sid       = "StorePackages"
      actions   = ["s3:PutObject"]
      resources = ["${aws_s3_bucket.packages.arn}/releases/*", "${aws_s3_bucket.packages.arn}/passed/*"]
    }
  }

  statement {
    sid       = "SiteBucket"
    actions   = ["s3:*"]
    resources = ["arn:aws:s3:::${local.site_bucket[each.key]}", "arn:aws:s3:::${local.site_bucket[each.key]}/*"]
  }
  statement {
    sid       = "Function"
    actions   = ["lambda:*"]
    resources = [local.lambda_arn[each.key], "${local.lambda_arn[each.key]}:*"] # ":*" is its versions and aliases
  }
  # Start a release in its own deployment group and watch it. It cannot change the group or its alarms.
  statement {
    sid = "ReleaseThroughItsGroup"
    actions = [
      "codedeploy:CreateDeployment", "codedeploy:GetDeployment", "codedeploy:ListDeployments", "codedeploy:StopDeployment",
    ]
    resources = [for group in ["resume-${each.key}", "resume-${each.key}-emergency"] :
      "arn:aws:codedeploy:${var.region}:${local.account}:deploymentgroup:resume/${group}"
    ]
  }
  statement {
    sid       = "SeeAlarmsBeforeReleasing"
    actions   = ["cloudwatch:DescribeAlarms"]
    resources = ["*"] # read only; it does not take a single alarm
  }
  statement {
    sid       = "ReleaseRevisions"
    actions   = ["codedeploy:RegisterApplicationRevision", "codedeploy:GetApplicationRevision"]
    resources = ["arn:aws:codedeploy:${var.region}:${local.account}:application:resume"]
  }
  statement {
    sid     = "ReleaseStrategies"
    actions = ["codedeploy:GetDeploymentConfig"]
    resources = [for name in ["LambdaCanary10Percent5Minutes", "LambdaAllAtOnce"] :
      "arn:aws:codedeploy:${var.region}:${local.account}:deploymentconfig:CodeDeployDefault.${name}"
    ]
  }
  statement {
    sid       = "PassItsOwnRole"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.lambda[each.key].arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["lambda.amazonaws.com"]
    }
  }
  statement {
    sid       = "Table"
    actions   = ["dynamodb:*"]
    resources = [local.table_arn[each.key]]
  }
  statement {
    sid       = "InsideItsApi"
    actions   = ["apigateway:GET", "apigateway:POST", "apigateway:PUT", "apigateway:PATCH", "apigateway:DELETE"]
    resources = ["${local.api_arn[each.key]}/*"]
  }
  statement {
    sid       = "ReadItsApi"
    actions   = ["apigateway:GET"]
    resources = [local.api_arn[each.key]]
  }

  # A distribution has no name to scope by, so its env tag does it.
  statement {
    sid       = "CreateTaggedDistribution"
    actions   = ["cloudfront:CreateDistribution"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/env"
      values   = [each.key]
    }
  }
  statement {
    sid       = "TagOnlyAsItself"
    actions   = ["cloudfront:TagResource"]
    resources = ["arn:aws:cloudfront::${local.account}:distribution/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/env"
      values   = [each.key]
    }
    # IfExists: a distribution being created has no tag yet. One tagged for the other environment is refused.
    condition {
      test     = "StringEqualsIfExists"
      variable = "aws:ResourceTag/env"
      values   = [each.key]
    }
  }
  statement {
    sid = "OwnDistribution"
    actions = [
      "cloudfront:GetDistribution", "cloudfront:UpdateDistribution", "cloudfront:DeleteDistribution",
      "cloudfront:CreateInvalidation", "cloudfront:GetInvalidation",
    ]
    resources = ["arn:aws:cloudfront::${local.account}:distribution/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/env"
      values   = [each.key]
    }
  }
  statement {
    sid = "ReadOnlyLookups"
    actions = [
      "cloudfront:ListTagsForResource", "cloudfront:ListCachePolicies", "cloudfront:GetCachePolicy",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "deploy" {
  for_each = local.envs
  name     = "deploy"
  role     = aws_iam_role.github[each.key].id
  policy   = data.aws_iam_policy_document.deploy[each.key].json
}

# ---- Pull requests: enough to plan both environments, nothing that writes ----

data "aws_iam_policy_document" "plan" {
  statement {
    actions   = ["s3:GetObject"]
    resources = values(local.state_arn)
  }
  statement {
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${var.state_bucket}"]
  }
  statement {
    actions   = ["s3:ListBucket", "s3:Get*"]
    resources = [for b in values(local.site_bucket) : "arn:aws:s3:::${b}"]
  }
  statement {
    actions   = ["lambda:Get*", "lambda:List*"]
    resources = flatten([for arn in values(local.lambda_arn) : [arn, "${arn}:*"]])
  }
  statement {
    actions   = ["dynamodb:Describe*", "dynamodb:List*"]
    resources = values(local.table_arn)
  }
  statement {
    actions   = ["apigateway:GET"]
    resources = flatten([for arn in values(local.api_arn) : [arn, "${arn}/*"]])
  }
  statement {
    actions = [
      "cloudfront:GetDistribution", "cloudfront:ListTagsForResource",
      "cloudfront:ListCachePolicies", "cloudfront:GetCachePolicy",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "plan" {
  name   = "plan"
  role   = aws_iam_role.github["pr"].id
  policy = data.aws_iam_policy_document.plan.json
}

# ---- What apply.sh hands to GitHub ----

output "role_arns" {
  value = { for k, r in aws_iam_role.github : k => r.arn }
}

output "lambda_role_arns" {
  value = { for k, r in aws_iam_role.lambda : k => r.arn }
}

output "api_ids" {
  value = { for k, a in aws_apigatewayv2_api.counter : k => a.id }
}

output "oac_ids" {
  value = { for k, o in aws_cloudfront_origin_access_control.site : k => o.id }
}

output "packages_bucket" {
  value = aws_s3_bucket.packages.id
}
