# One environment of the site. Applied by scripts/deploy.sh, once per environment, each with its own state.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  backend "s3" {} # bucket, key and region come from deploy.sh
}

provider "aws" {
  region = var.region
}

variable "region" {
  type = string
}

variable "env" {
  type = string
  validation {
    condition     = contains(["staging", "production"], var.env)
    error_message = "env is staging or production."
  }
}

variable "build_id" {
  description = "The commit whose stored package is deployed."
  type        = string
}

variable "page_build_id" {
  description = "The release folder CloudFront serves. Stays on the old one while the counter is shifted."
  type        = string
}

variable "api_id" {
  description = "The empty HTTP API made by setup/."
  type        = string
}

variable "oac_id" {
  description = "The CloudFront access control made by setup/."
  type        = string
}

data "aws_caller_identity" "me" {}

data "aws_apigatewayv2_api" "counter" {
  api_id = var.api_id
}

data "aws_cloudfront_cache_policy" "optimized" {
  name = "Managed-CachingOptimized"
}

locals {
  account = data.aws_caller_identity.me.account_id
  name    = "resume-${var.env}"
}

# ---- The counter ----

resource "aws_dynamodb_table" "visits" {
  name         = "${local.name}-visits"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }
}

resource "aws_lambda_function" "counter" {
  function_name = "${local.name}-counter"
  role          = "arn:aws:iam::${local.account}:role/${local.name}-lambda"
  runtime       = "python3.14"
  handler       = "counter.handler"
  s3_bucket     = "resume-packages-${local.account}"
  s3_key        = "releases/${var.build_id}/function.zip"
  memory_size   = 512 # CPU grows with memory; at 128 the first request took 5 seconds and timed out
  timeout       = 10
  publish       = true # each change is a numbered version that CodeDeploy can shift to

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.visits.name
      BUILD_ID   = var.build_id
    }
  }
}

# What the API calls. CodeDeploy moves it between versions (scripts/shift.sh), so Terraform only creates it.
resource "aws_lambda_alias" "live" {
  name             = "live"
  function_name    = aws_lambda_function.counter.function_name
  function_version = aws_lambda_function.counter.version

  lifecycle {
    ignore_changes = [function_version, routing_config]
  }
}

resource "aws_apigatewayv2_integration" "counter" {
  api_id                 = var.api_id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_alias.live.invoke_arn
  payload_format_version = "2.0"
  depends_on             = [aws_lambda_permission.api] # allowed to call the alias before it is pointed at it
}

resource "aws_apigatewayv2_route" "visit" {
  api_id    = var.api_id
  route_key = "POST /visit"
  target    = "integrations/${aws_apigatewayv2_integration.counter.id}"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = var.api_id
  name        = "$default"
  auto_deploy = true

  # The address is public. This caps what hammering it can cost.
  default_route_settings {
    throttling_rate_limit  = 5
    throttling_burst_limit = 10
  }

  depends_on = [aws_apigatewayv2_route.visit]
}

resource "aws_lambda_permission" "api" {
  statement_id_prefix = "from-its-api-"
  action              = "lambda:InvokeFunction"
  function_name       = aws_lambda_function.counter.function_name
  qualifier           = aws_lambda_alias.live.name
  principal           = "apigateway.amazonaws.com"
  source_arn          = "arn:aws:execute-api:${var.region}:${local.account}:${var.api_id}/*/*/visit"

  lifecycle {
    create_before_destroy = true
  }
}

# ---- The page: a private bucket that only this environment's distribution can read ----

resource "aws_s3_bucket" "site" {
  bucket        = "${local.name}-site-${local.account}"
  force_destroy = true # its files are copies of a stored package
}

resource "aws_s3_bucket_public_access_block" "site" {
  bucket                  = aws_s3_bucket.site.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_cloudfront_distribution" "site" {
  enabled             = true
  comment             = local.name
  default_root_object = "index.html"
  price_class         = "PriceClass_200"  # includes Asia
  tags                = { env = var.env } # the deploy roles are limited by this tag

  origin {
    origin_id                = "site"
    domain_name              = aws_s3_bucket.site.bucket_regional_domain_name
    origin_path              = "/${var.page_build_id}" # which release is live
    origin_access_control_id = var.oac_id
  }

  default_cache_behavior {
    target_origin_id       = "site"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    cache_policy_id        = data.aws_cloudfront_cache_policy.optimized.id
    compress               = true
  }

  # S3 answers 403 for a file that is not there.
  custom_error_response {
    error_code         = 403
    response_code      = 404
    response_page_path = "/error.html"
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

data "aws_iam_policy_document" "site" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.site.arn}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.site.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "site" {
  bucket = aws_s3_bucket.site.id
  policy = data.aws_iam_policy_document.site.json
}

output "site_url" {
  value = "https://${aws_cloudfront_distribution.site.domain_name}"
}

output "api_url" {
  value = data.aws_apigatewayv2_api.counter.api_endpoint
}

output "site_bucket" {
  value = aws_s3_bucket.site.id
}

output "counter_version" {
  value = aws_lambda_function.counter.version
}

output "distribution_id" {
  value = aws_cloudfront_distribution.site.id
}
