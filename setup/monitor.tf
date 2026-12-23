# Noticing that production is broken when nobody is releasing or visiting: an hourly check, its alarm, and a dashboard.

variable "site_url" {
  description = "The production page. apply.sh reads it from CloudFront."
  type        = string
}

locals {
  canary        = "resume-production"
  canary_bucket = "resume-canary-${local.account}"
}

# ---- Where a run leaves its logs ----

resource "aws_s3_bucket" "canary" {
  bucket        = local.canary_bucket
  force_destroy = true # only run reports
}

resource "aws_s3_bucket_public_access_block" "canary" {
  bucket                  = aws_s3_bucket.canary.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_lifecycle_configuration" "canary" {
  bucket = aws_s3_bucket.canary.id
  rule {
    id     = "expire"
    status = "Enabled"
    filter {}
    expiration {
      days = 14
    }
  }
}

resource "aws_iam_role" "canary" {
  name               = "resume-canary"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json # a canary is a Lambda
}

data "aws_iam_policy_document" "canary" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.canary.arn}/*"]
  }
  statement {
    actions   = ["s3:GetBucketLocation"]
    resources = [aws_s3_bucket.canary.arn]
  }
  statement {
    actions   = ["s3:ListAllMyBuckets"]
    resources = ["*"]
  }
  statement {
    actions   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["arn:aws:logs:${var.region}:${local.account}:log-group:/aws/lambda/cwsyn-${local.canary}-*"]
  }
  statement {
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = ["CloudWatchSynthetics"]
    }
  }
}

resource "aws_iam_role_policy" "canary" {
  name   = "run"
  role   = aws_iam_role.canary.id
  policy = data.aws_iam_policy_document.canary.json
}

# ---- The check ----

data "archive_file" "canary" {
  type        = "zip"
  source_dir  = "${path.module}/canary"
  output_path = "${path.module}/.terraform/canary.zip"
}

resource "aws_synthetics_canary" "production" {
  name                 = local.canary
  runtime_version      = "syn-nodejs-puppeteer-19.1" # no browser is started; the script only makes requests
  handler              = "index.handler"
  zip_file             = data.archive_file.canary.output_path
  execution_role_arn   = aws_iam_role.canary.arn
  artifact_s3_location = "s3://${aws_s3_bucket.canary.id}/"
  start_canary         = false # stopped 2026-12-23; set to true to watch production from outside again
  delete_lambda        = true

  success_retention_period = 14
  failure_retention_period = 14

  schedule {
    expression = "rate(1 hour)" # $0.0017 a run: hourly is about $1.10 a month
  }

  run_config {
    timeout_in_seconds = 60
    environment_variables = {
      SITE_URL = var.site_url
      API_URL  = aws_apigatewayv2_api.counter["production"].api_endpoint
    }
  }

  depends_on = [aws_iam_role_policy.canary]
}

resource "aws_cloudwatch_metric_alarm" "down" {
  alarm_name          = "resume-production-down"
  alarm_description   = "The hourly check of the production site failed"
  namespace           = "CloudWatchSynthetics"
  metric_name         = "SuccessPercent"
  dimensions          = { CanaryName = aws_synthetics_canary.production.name }
  statistic           = "Average"
  comparison_operator = "LessThanThreshold"
  threshold           = 100
  period              = 3600
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alerts.arn]
}

# ---- One page to look at when an email arrives ----

locals {
  production = local.alias_dimensions["production"]
  lambda_on  = ["FunctionName", local.production.FunctionName, "Resource", local.production.Resource]
  api_on     = ["ApiId", aws_apigatewayv2_api.counter["production"].id]

  graphs = [
    { title = "Counter: requests and errors", stat = "Sum", metrics = [
    concat(["AWS/Lambda", "Invocations"], local.lambda_on), concat(["AWS/Lambda", "Errors"], local.lambda_on)] },
    { title = "Counter: duration p95 (ms)", stat = "p95", metrics = [concat(["AWS/Lambda", "Duration"], local.lambda_on)] },
    { title = "API: requests and 5xx", stat = "Sum", metrics = [
    concat(["AWS/ApiGateway", "Count"], local.api_on), concat(["AWS/ApiGateway", "5xx"], local.api_on)] },
    { title = "Hourly check: success %", stat = "Average", metrics = [
    ["CloudWatchSynthetics", "SuccessPercent", "CanaryName", local.canary]] },
  ]
}

resource "aws_cloudwatch_dashboard" "production" {
  dashboard_name = "resume-production"
  dashboard_body = jsonencode({
    widgets = concat(
      [{
        type = "alarm", x = 0, y = 0, width = 24, height = 3,
        properties = {
          title = "Alarms"
          alarms = concat(
            [for key, alarm in aws_cloudwatch_metric_alarm.release : alarm.arn if local.alarms[key].env == "production"],
          [aws_cloudwatch_metric_alarm.down.arn])
        }
      }],
      [for i, graph in local.graphs : {
        type       = "metric", x = (i % 2) * 12, y = 3 + floor(i / 2) * 6, width = 12, height = 6,
        properties = { title = graph.title, region = var.region, stat = graph.stat, period = 300, metrics = graph.metrics }
      }],
      [{
        type = "log", x = 0, y = 15, width = 24, height = 6,
        properties = {
          title  = "Latest requests"
          region = var.region
          query  = "SOURCE '/aws/lambda/${local.function["production"]}' | fields @timestamp, build, probe, ms, @message | sort @timestamp desc | limit 20"
        }
      }]
    )
  })
}
