# What judges a release, and what tells you production is broken. Made here because the pipeline must not be able
# to change what it is judged by.

variable "alert_email" {
  description = "Where production alarms go. apply.sh asks for it; it is not stored in the repo."
  type        = string
  sensitive   = true
}

resource "aws_sns_topic" "alerts" {
  name = "resume-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# ---- Alarms: three per environment ----

locals {
  # The "live" alias covers both versions while traffic is split between them.
  alias_dimensions = { for e in local.envs : e => { FunctionName = local.function[e], Resource = "${local.function[e]}:live" } }

  alarms = merge([for e in local.envs : {
    "${e}-errors" = {
      env        = e, description = "The counter raised an error", namespace = "AWS/Lambda", metric = "Errors",
      dimensions = local.alias_dimensions[e], statistic = "Sum", percentile = null, threshold = 1, periods = 1
    }
    "${e}-server-errors" = {
      env       = e, description = "The API answered 5xx, for example because it could not call the counter",
      namespace = "AWS/ApiGateway", metric = "5xx", dimensions = { ApiId = aws_apigatewayv2_api.counter[e].id },
      statistic = "Sum", percentile = null, threshold = 1, periods = 1
    }
    "${e}-slow" = {
      env       = e, description = "p95 of the counter's duration over 1 second for 2 minutes", namespace = "AWS/Lambda",
      metric    = "Duration", dimensions = local.alias_dimensions[e], statistic = null, percentile = "p95",
      threshold = 1000, periods = 2
    }
  }]...)
}

resource "aws_cloudwatch_metric_alarm" "release" {
  for_each            = local.alarms
  alarm_name          = "resume-${each.key}"
  alarm_description   = each.value.description
  namespace           = each.value.namespace
  metric_name         = each.value.metric
  dimensions          = each.value.dimensions
  statistic           = each.value.statistic
  extended_statistic  = each.value.percentile
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = each.value.threshold
  period              = 60
  evaluation_periods  = each.value.periods
  treat_missing_data  = "notBreaching" # no requests is not a fault

  # Staging alarms only roll back; production alarms also email.
  alarm_actions = each.value.env == "production" ? [aws_sns_topic.alerts.arn] : []
}

# ---- CodeDeploy: moves the "live" alias, and moves it back when an alarm fires ----

resource "aws_codedeploy_app" "resume" {
  name             = "resume"
  compute_platform = "Lambda"
}

data "aws_iam_policy_document" "codedeploy_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["codedeploy.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "codedeploy" {
  name               = "resume-codedeploy"
  assume_role_policy = data.aws_iam_policy_document.codedeploy_trust.json
}

data "aws_iam_policy_document" "codedeploy" {
  statement {
    actions   = ["lambda:GetAlias", "lambda:UpdateAlias", "lambda:GetProvisionedConcurrencyConfig"]
    resources = flatten([for arn in values(local.lambda_arn) : [arn, "${arn}:*"]])
  }
  statement {
    actions   = ["cloudwatch:DescribeAlarms"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "codedeploy" {
  name   = "shift"
  role   = aws_iam_role.codedeploy.id
  policy = data.aws_iam_policy_document.codedeploy.json
}

# For getting out of a broken live version: its errors would fire the alarms and roll back the very fix. A group of
# its own, so the pipeline needs no right to change either one.
resource "aws_codedeploy_deployment_group" "emergency" {
  for_each               = local.envs
  app_name               = aws_codedeploy_app.resume.name
  deployment_group_name  = "resume-${each.key}-emergency"
  service_role_arn       = aws_iam_role.codedeploy.arn
  deployment_config_name = "CodeDeployDefault.LambdaAllAtOnce"

  deployment_style {
    deployment_option = "WITH_TRAFFIC_CONTROL"
    deployment_type   = "BLUE_GREEN"
  }

  auto_rollback_configuration {
    enabled = true
    events  = ["DEPLOYMENT_FAILURE"]
  }

  depends_on = [aws_iam_role_policy.codedeploy]
}

resource "aws_codedeploy_deployment_group" "counter" {
  for_each               = local.envs
  app_name               = aws_codedeploy_app.resume.name
  deployment_group_name  = "resume-${each.key}"
  service_role_arn       = aws_iam_role.codedeploy.arn
  deployment_config_name = "CodeDeployDefault.LambdaCanary10Percent5Minutes"

  deployment_style {
    deployment_option = "WITH_TRAFFIC_CONTROL"
    deployment_type   = "BLUE_GREEN"
  }

  alarm_configuration {
    enabled = true
    alarms  = [for key, alarm in local.alarms : aws_cloudwatch_metric_alarm.release[key].alarm_name if alarm.env == each.key]
  }

  auto_rollback_configuration {
    enabled = true
    events  = ["DEPLOYMENT_FAILURE", "DEPLOYMENT_STOP_ON_ALARM"]
  }

  depends_on = [aws_iam_role_policy.codedeploy]
}
