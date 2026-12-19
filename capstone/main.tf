# Session 6: a load balancer and two private servers that read the production visit count.
# Applied and destroyed by hand (up.sh, down.sh). The pipeline never touches it. It costs money while it exists.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  backend "s3" {} # bucket, key and region come from up.sh
}

provider "aws" {
  region = var.region
  default_tags {
    tags = { project = "resume-capstone" }
  }
}

variable "region" {
  type = string
}

variable "my_ip" {
  description = "The only address the load balancer answers. Passed in by up.sh, never committed."
  type        = string
}

data "aws_caller_identity" "me" {}

data "aws_availability_zones" "up" {
  state = "available"
}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_ec2_managed_prefix_list" "dynamodb" {
  name = "com.amazonaws.${var.region}.dynamodb"
}

data "aws_sns_topic" "alerts" {
  name = "resume-alerts" # made by setup/
}

locals {
  name      = "resume-capstone"
  account   = data.aws_caller_identity.me.account_id
  table     = "resume-production-visits"
  table_arn = "arn:aws:dynamodb:${var.region}:${local.account}:table/${local.table}"
  zones     = { a = 0, b = 1 }
}

# ---- Network: public subnets hold only the load balancer, private subnets the servers. No NAT ----

resource "aws_vpc" "main" {
  cidr_block           = "10.1.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true # the interface endpoints' private names need it
  tags                 = { Name = local.name }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
}

resource "aws_subnet" "public" {
  for_each          = local.zones
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.1.${each.value}.0/24"
  availability_zone = data.aws_availability_zones.up.names[each.value]
  tags              = { Name = "${local.name}-public-${each.key}" }
}

resource "aws_subnet" "private" {
  for_each          = local.zones
  vpc_id            = aws_vpc.main.id
  cidr_block        = "10.1.${each.value + 10}.0/24"
  availability_zone = data.aws_availability_zones.up.names[each.value]
  tags              = { Name = "${local.name}-private-${each.key}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.main.id
  }
  tags = { Name = "${local.name}-public" }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id # no route out; the endpoint below adds DynamoDB's
  tags   = { Name = "${local.name}-private" }
}

resource "aws_route_table_association" "public" {
  for_each       = local.zones
  subnet_id      = aws_subnet.public[each.key].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  for_each       = local.zones
  subnet_id      = aws_subnet.private[each.key].id
  route_table_id = aws_route_table.private.id
}

resource "aws_vpc_endpoint" "dynamodb" {
  vpc_id            = aws_vpc.main.id
  service_name      = "com.amazonaws.${var.region}.dynamodb"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = "*"
      Action    = "dynamodb:GetItem"
      Resource  = local.table_arn
    }]
  })
  tags = { Name = "${local.name}-dynamodb" }
}

# Session Manager, without a route to the internet. One zone only: it is for looking, not for serving.
resource "aws_vpc_endpoint" "ssm" {
  for_each            = toset(["ssm", "ssmmessages"])
  vpc_id              = aws_vpc.main.id
  service_name        = "com.amazonaws.${var.region}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [aws_subnet.private["a"].id]
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true
  tags                = { Name = "${local.name}-${each.key}" }
}

# ---- Who may talk to whom ----

resource "aws_security_group" "lb" {
  name        = "${local.name}-lb"
  description = "Load balancer"
  vpc_id      = aws_vpc.main.id
}

resource "aws_security_group" "server" {
  name        = "${local.name}-server"
  description = "Stats servers"
  vpc_id      = aws_vpc.main.id
}

resource "aws_security_group" "endpoints" {
  name        = "${local.name}-endpoints"
  description = "Session Manager endpoints"
  vpc_id      = aws_vpc.main.id
}

resource "aws_vpc_security_group_ingress_rule" "lb_from_me" {
  security_group_id = aws_security_group.lb.id
  cidr_ipv4         = "${var.my_ip}/32"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "lb_to_server" {
  security_group_id            = aws_security_group.lb.id
  referenced_security_group_id = aws_security_group.server.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_vpc_security_group_ingress_rule" "server_from_lb" {
  security_group_id            = aws_security_group.server.id
  referenced_security_group_id = aws_security_group.lb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
}

resource "aws_vpc_security_group_egress_rule" "server_to_endpoints" {
  security_group_id            = aws_security_group.server.id
  referenced_security_group_id = aws_security_group.endpoints.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

resource "aws_vpc_security_group_egress_rule" "server_to_dynamodb" {
  security_group_id = aws_security_group.server.id
  prefix_list_id    = data.aws_ec2_managed_prefix_list.dynamodb.id
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_from_server" {
  security_group_id            = aws_security_group.endpoints.id
  referenced_security_group_id = aws_security_group.server.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

# ---- What a server is allowed to do: read one item store, and take Session Manager calls ----

resource "aws_iam_policy" "boundary" {
  name = "${local.name}-boundary"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ssm:*", "ssmmessages:*", "ec2messages:*"], Resource = "*" },
      { Effect = "Allow", Action = "dynamodb:GetItem", Resource = local.table_arn },
    ]
  })
}

resource "aws_iam_role" "server" {
  name                 = "${local.name}-server"
  permissions_boundary = aws_iam_policy.boundary.arn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "session_manager" {
  role       = aws_iam_role.server.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "read_table" {
  name = "read-the-visit-count"
  role = aws_iam_role.server.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "dynamodb:GetItem", Resource = local.table_arn }]
  })
}

resource "aws_iam_instance_profile" "server" {
  name = "${local.name}-server"
  role = aws_iam_role.server.name
}

# ---- The load balancer and the servers ----

resource "aws_lb" "main" {
  name               = local.name
  load_balancer_type = "application"
  subnets            = [for s in aws_subnet.public : s.id]
  security_groups    = [aws_security_group.lb.id]
  depends_on         = [aws_internet_gateway.main, aws_route_table_association.public]
}

resource "aws_lb_target_group" "stats" {
  name                 = local.name
  port                 = 8080
  protocol             = "HTTP"
  vpc_id               = aws_vpc.main.id
  deregistration_delay = 30

  health_check {
    path                = "/health"
    interval            = 10
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.stats.arn
  }
}

resource "aws_launch_template" "server" {
  name                   = local.name
  image_id               = data.aws_ssm_parameter.al2023.value
  instance_type          = "t3.micro"
  update_default_version = true
  vpc_security_group_ids = [aws_security_group.server.id]

  user_data = base64encode(templatefile("${path.module}/userdata.sh.tftpl", {
    app    = filebase64("${path.module}/stats.py")
    table  = local.table
    region = var.region
  }))

  iam_instance_profile {
    arn = aws_iam_instance_profile.server.arn
  }

  metadata_options {
    http_tokens = "required"
  }

  credit_specification {
    cpu_credits = "standard" # never bill for extra CPU
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = local.name, project = local.name }
  }
  tag_specifications {
    resource_type = "volume" # so down.sh can find a disk left behind
    tags          = { Name = local.name, project = local.name }
  }
}

resource "aws_autoscaling_group" "server" {
  name                      = local.name
  min_size                  = 2
  max_size                  = 3
  desired_capacity          = 2
  vpc_zone_identifier       = [for s in aws_subnet.private : s.id]
  target_group_arns         = [aws_lb_target_group.stats.arn]
  health_check_type         = "ELB" # replace a server the load balancer cannot use, not only a stopped one
  health_check_grace_period = 90
  wait_for_elb_capacity     = 2

  launch_template {
    id      = aws_launch_template.server.id
    version = aws_launch_template.server.latest_version
  }

  instance_refresh {
    strategy = "Rolling"
  }

  depends_on = [
    aws_lb_listener.http,
    aws_vpc_endpoint.dynamodb,
    aws_vpc_endpoint.ssm,
    aws_route_table_association.private,
    aws_iam_role_policy.read_table,
    aws_iam_role_policy_attachment.session_manager,
  ]
}

# ---- How we know: email when a server is missing, and again when none is left ----

resource "aws_cloudwatch_metric_alarm" "servers" {
  for_each            = { one-down = 2, all-down = 1 }
  alarm_name          = "${local.name}-${each.key}"
  alarm_description   = "Fewer than ${each.value} healthy servers behind the capstone load balancer"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HealthyHostCount"
  dimensions          = { LoadBalancer = aws_lb.main.arn_suffix, TargetGroup = aws_lb_target_group.stats.arn_suffix }
  statistic           = "Minimum"
  period              = 60
  evaluation_periods  = 1
  threshold           = each.value
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching" # no data is not good news
  alarm_actions       = [data.aws_sns_topic.alerts.arn]
  ok_actions          = [data.aws_sns_topic.alerts.arn]
  depends_on          = [aws_autoscaling_group.server] # created once the servers are healthy
}

# What visitors receive. A short total outage left no healthy-count reading at all, so all-down stayed quiet.
resource "aws_cloudwatch_metric_alarm" "errors" {
  alarm_name          = "${local.name}-visitors-getting-errors"
  alarm_description   = "The load balancer itself answered with a 5xx: no server could take the request"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_ELB_5XX_Count"
  dimensions          = { LoadBalancer = aws_lb.main.arn_suffix }
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching" # no errors means no data
  alarm_actions       = [data.aws_sns_topic.alerts.arn]
  ok_actions          = [data.aws_sns_topic.alerts.arn]
}

output "url" {
  value = "http://${aws_lb.main.dns_name}"
}
