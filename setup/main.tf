# Applied by hand (apply.sh), never by the pipeline: the pipeline cannot create or change IAM.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.0"
    }
  }
  backend "s3" {} # bucket, key and region come from apply.sh, so no account ID is in the repo
}

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "me" {}

variable "region" {
  type = string
}

variable "github_sub_prefix" {
  description = "The start of the OIDC subject GitHub sends for this repo, read from GitHub by apply.sh."
  type        = string
}

variable "state_bucket" {
  type = string
}

locals {
  account = data.aws_caller_identity.me.account_id
  envs    = toset(["staging", "production"])

  site_bucket = { for e in local.envs : e => "resume-${e}-site-${local.account}" }
  function    = { for e in local.envs : e => "resume-${e}-counter" }
  table       = { for e in local.envs : e => "resume-${e}-visits" }

  lambda_arn = { for e in local.envs : e => "arn:aws:lambda:${var.region}:${local.account}:function:${local.function[e]}" }
  table_arn  = { for e in local.envs : e => "arn:aws:dynamodb:${var.region}:${local.account}:table/${local.table[e]}" }
  api_arn    = { for e in local.envs : e => "arn:aws:apigateway:${var.region}::/apis/${aws_apigatewayv2_api.counter[e].id}" }
  state_arn  = { for e in local.envs : e => "arn:aws:s3:::${var.state_bucket}/app/${e}/terraform.tfstate" }
}

# ---- What the two environments use and the pipeline must not create ----

resource "aws_s3_bucket" "packages" {
  bucket = "resume-packages-${local.account}"
}

resource "aws_s3_bucket_versioning" "packages" {
  bucket = aws_s3_bucket.packages.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "packages" {
  bucket                  = aws_s3_bucket.packages.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Neither an API's ID nor an access control's ID can be known before it exists, so they are made here
# and the roles below name them.
resource "aws_apigatewayv2_api" "counter" {
  for_each      = local.envs
  name          = "resume-${each.key}"
  protocol_type = "HTTP"

  cors_configuration {
    allow_origins = ["*"] # a public counter; CORS would not stop a script from calling it anyway
    allow_methods = ["POST"]
  }
}

resource "aws_cloudfront_origin_access_control" "site" {
  for_each                          = local.envs
  name                              = "resume-${each.key}"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudwatch_log_group" "counter" {
  for_each          = local.envs
  name              = "/aws/lambda/${local.function[each.key]}"
  retention_in_days = 14
}

# ---- The role each function runs as ----

data "aws_iam_policy_document" "lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lambda" {
  for_each           = local.envs
  name               = "resume-${each.key}-lambda"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

data "aws_iam_policy_document" "lambda" {
  for_each = local.envs

  statement {
    actions   = ["dynamodb:UpdateItem"]
    resources = [local.table_arn[each.key]]
  }
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.counter[each.key].arn}:*"]
  }
}

resource "aws_iam_role_policy" "lambda" {
  for_each = local.envs
  name     = "counter"
  role     = aws_iam_role.lambda[each.key].id
  policy   = data.aws_iam_policy_document.lambda[each.key].json
}
