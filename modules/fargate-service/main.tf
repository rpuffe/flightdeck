# flightdeck-service: one Fargate service behind the shared ALB, driven by
# app-manifest.yaml values (spec §5, §6). Net-new resources only — this
# module never creates Route53 records (the wildcard alias + host-based
# listener rules already route traffic) or ECR repos (bootstrap owns those).

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

# environment = "prod" is unprefixed so existing prod stacks see an empty
# diff; environment = "dev" gets a "-dev" suffix on every resource name,
# host header, log group, alarm name, and task family below.
locals {
  svc_name = var.environment == "prod" ? var.name : "${var.name}-${var.environment}"

  # Every deploy setting that depends on "this service holds state" derives
  # from this one flag via one object, so a new coupled setting cannot be
  # gated on a different condition than its siblings. 100/0 with rebalancing
  # left on is rejected by ECS (see aws_ecs_service.app).
  stateful = var.storage != ""
  deployment = {
    maximum_percent         = local.stateful ? 100 : 200
    minimum_healthy_percent = local.stateful ? 0 : 100
    az_rebalancing          = local.stateful ? "DISABLED" : null
  }

  container_secrets = [
    for name in sort(var.secrets) : {
      name      = name
      valueFrom = "arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:parameter/flightdeck/${var.name}/${var.environment}/${name}"
    }
  ]

  # Built via merge() with {}-default branches (never by indexing
  # aws_s3_bucket.data[0] etc. directly), so this tolerates count = 0 on
  # every optional resource and each unused opt-in is a no-op: with the
  # defaults (storage = "", auth = "") the rendered container env is
  # byte-identical to the plain-env path, since merge(var.env, {}, {}) has
  # exactly var.env's keys and no reserved key ever appears.
  container_env = merge(
    var.env,
    var.storage != "" ? { STORAGE_BUCKET = one(aws_s3_bucket.data[*].bucket) } : {},
    var.auth == "cognito" ? {
      COGNITO_USER_POOL_ID = one(aws_cognito_user_pool.auth[*].id)
      COGNITO_CLIENT_ID    = one(aws_cognito_user_pool_client.auth[*].id)
      COGNITO_DOMAIN       = "${one(aws_cognito_user_pool_domain.auth[*].domain)}.auth.${data.aws_region.current.region}.amazoncognito.com"
      COGNITO_ISSUER       = "https://cognito-idp.${data.aws_region.current.region}.amazonaws.com/${one(aws_cognito_user_pool.auth[*].id)}"
    } : {},
    local.email_enabled ? {
      MAIL_FROM = local.mail_from
      # Explicit rather than left to the SDK's region discovery: Fargate does
      # not set AWS_REGION in the container, so a bare SES client would have
      # no region to resolve.
      MAIL_REGION = data.aws_region.current.region
    } : {}
  )
}

# ---------------------------------------------------------------------------
# Logs
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_log_group" "app" {
  name              = "flightdeck/${local.svc_name}"
  retention_in_days = 30
}

# ---------------------------------------------------------------------------
# IAM
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "exec" {
  name                 = "flightdeck-${local.svc_name}-exec"
  assume_role_policy   = data.aws_iam_policy_document.ecs_tasks_assume.json
  permissions_boundary = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/flightdeck-${var.name}-task-boundary"
}

resource "aws_iam_role_policy_attachment" "exec" {
  role       = aws_iam_role.exec.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy_attachment" "exec_secrets" {
  count = length(var.secrets) > 0 ? 1 : 0

  role       = aws_iam_role.exec.name
  policy_arn = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/flightdeck-${local.svc_name}-exec-secrets"
}

# Deliberately no permissions attached: managed secret injection is performed
# by ECS through the execution role before startup. Application code receives
# an environment variable and the task role retains no SSM API access.
resource "aws_iam_role" "task" {
  name                 = "flightdeck-${local.svc_name}-task"
  assume_role_policy   = data.aws_iam_policy_document.ecs_tasks_assume.json
  permissions_boundary = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/flightdeck-${var.name}-task-boundary"
}

# ---------------------------------------------------------------------------
# Task definition
# ---------------------------------------------------------------------------

resource "aws_ecs_task_definition" "app" {
  family                   = "flightdeck-${local.svc_name}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.cpu
  memory                   = var.memory
  execution_role_arn       = aws_iam_role.exec.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([
    merge(
      {
        name      = "app"
        image     = var.image
        essential = true

        portMappings = [
          {
            containerPort = var.port
            protocol      = "tcp"
          }
        ]

        # Sorted for plan stability: map iteration order isn't guaranteed,
        # a list built straight from the map would show spurious diffs.
        environment = [
          for k in sort(keys(local.container_env)) : {
            name  = k
            value = local.container_env[k]
          }
        ]

        logConfiguration = {
          logDriver = "awslogs"
          options = {
            "awslogs-group"         = aws_cloudwatch_log_group.app.name
            "awslogs-region"        = data.aws_region.current.region
            "awslogs-stream-prefix" = local.svc_name
          }
        }
      },
      length(local.container_secrets) > 0 ? {
        secrets = local.container_secrets
      } : {}
    )
  ])

  # Register the new immutable revision before deregistering the old one so a
  # failed service update retains an active rollback target.
  lifecycle {
    create_before_destroy = true
  }
}

# ---------------------------------------------------------------------------
# Service security group
# ---------------------------------------------------------------------------

resource "aws_security_group" "service" {
  name        = "flightdeck-${local.svc_name}"
  description = "flightdeck ${local.svc_name}: ALB-only ingress on ${var.port}, anywhere out"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "service" {
  security_group_id            = aws_security_group.service.id
  description                  = "From the shared ALB only"
  referenced_security_group_id = var.alb_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = var.port
  to_port                      = var.port
}

# Documented exception (the app-repo Trivy gate scans this module remotely):
# tasks must reach ECR, CloudWatch Logs, and app dependencies through the
# internet gateway, and AWS-0104 fires on the 0.0.0.0/0 CIDR regardless of
# port scoping. Compensating controls: ALB-only ingress, permissionless task
# role. Egress lockdown (VPC endpoints + explicit CIDRs) is roadmap work.
#trivy:ignore:aws-0104 -- tasks need internet egress for ECR and logs, see comment above
resource "aws_vpc_security_group_egress_rule" "service" {
  security_group_id = aws_security_group.service.id
  description       = "All outbound"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# ---------------------------------------------------------------------------
# Target group + listener rule
# ---------------------------------------------------------------------------

resource "aws_lb_target_group" "app" {
  name        = "flightdeck-${local.svc_name}"
  port        = var.port
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = var.vpc_id

  health_check {
    path                = var.healthcheck_path
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }

  # Short on purpose: this is a demo platform, not a high-traffic prod
  # service, so fast redeploy/teardown wins over connection draining.
  deregistration_delay = 30
}

resource "aws_lb_listener_rule" "app" {
  listener_arn = var.https_listener_arn

  # Priority omitted: AWS auto-assigns the next free slot, so independently
  # deployed app stacks never need to coordinate priorities with each other.
  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }

  condition {
    host_header {
      values = ["${local.svc_name}.${var.child_zone_name}"]
    }
  }

  # A rule's ARN doesn't say whose it is. This tag does, so bootstrap can let
  # the scaler change only the rules of services that opted in to auto-wake.
  tags = {
    flightdeck-service = local.svc_name
  }
}

# ---------------------------------------------------------------------------
# ECS service
# ---------------------------------------------------------------------------

resource "aws_ecs_service" "app" {
  name            = local.svc_name
  cluster         = var.cluster_arn
  task_definition = aws_ecs_task_definition.app.arn
  desired_count   = 1

  # Capacity provider instead of launch_type = "FARGATE" (v0.10.0): the
  # default FARGATE_SPOT is ~70% cheaper per task-hour, and an interruption
  # is just an unplanned restart for a desired_count=1 service behind an ALB
  # -- ECS reschedules it on its own. The cluster attaches both providers
  # (bootstrap/platform.tf).
  capacity_provider_strategy {
    capacity_provider = var.capacity_provider
    weight            = 1
  }

  # Required by the provider to change a capacity provider strategy in place
  # (it refuses the plan otherwise), including a service's first move off
  # launch_type. Only takes effect when an update is already happening, so
  # it does not perturb a no-change plan; when it does, the rolling deploy
  # follows the min/max-healthy rules below like any other deploy.
  force_new_deployment = true

  # Stateful services (any storage opt-in) deploy stop-then-start: the old
  # task is stopped and drained before the replacement starts, so a local
  # database replicating to the bucket never has two concurrent writers.
  # Costs ~a minute of deploy downtime; correct for desired_count = 1 state.
  # Stateless services keep the ECS defaults (200/100) — zero-downtime
  # rolling deploys and a byte-identical plan.
  deployment_maximum_percent         = local.deployment.maximum_percent
  deployment_minimum_healthy_percent = local.deployment.minimum_healthy_percent

  # ECS enables Availability Zone rebalancing by default, but rejects service
  # updates whose maximum deployment percentage is <= 100 while rebalancing
  # is enabled. Stateful services deliberately use a 100/0 stop-then-start
  # deployment, so disable rebalancing for that path. Leave stateless services
  # unset: updates retain the service's existing setting, while new services
  # use the ECS create default. Their 200/100 deploy works with either value.
  availability_zone_rebalancing = local.deployment.az_rebalancing

  # Public subnets with a per-task public IPv4 instead of private subnets
  # behind a NAT instance (spec §10, 2026-11-01): egress goes straight out the
  # internet gateway, and a sleeping service holds no address at all. The
  # public IP is not an ingress path — the security group above admits only
  # the shared ALB, so nothing on the internet can open a connection to a task.
  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = [aws_security_group.service.id]
    assign_public_ip = true
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.app.arn
    container_name   = "app"
    container_port   = var.port
  }

  # Manifest contract: healthy within 30s of start (spec §6).
  health_check_grace_period_seconds = 30

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  # A target group must be attached to a listener before a service can
  # register targets against it.
  depends_on = [aws_lb_listener_rule.app]
}

# ---------------------------------------------------------------------------
# Alarms — publish to the shared alerts topic when the caller wires one in
# (bootstrap output alerts_topic_arn); with the default "" they stay
# visibility-only, the pre-v0.7.0 behavior.
# ---------------------------------------------------------------------------

locals {
  alarm_actions = var.alerts_topic_arn == "" ? [] : [var.alerts_topic_arn]
}

resource "aws_cloudwatch_metric_alarm" "cpu_high" {
  alarm_name          = "flightdeck-${local.svc_name}-cpu-high"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 2
  metric_name         = "CPUUtilization"
  namespace           = "AWS/ECS"
  period              = 300
  statistic           = "Average"
  threshold           = 80
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  dimensions = {
    ClusterName = element(split("/", var.cluster_arn), 1)
    ServiceName = aws_ecs_service.app.name
  }
}

resource "aws_cloudwatch_metric_alarm" "unhealthy_hosts" {
  alarm_name          = "flightdeck-${local.svc_name}-unhealthy-hosts"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  evaluation_periods  = 1
  metric_name         = "UnHealthyHostCount"
  namespace           = "AWS/ApplicationELB"
  period              = 60
  statistic           = "Maximum"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  dimensions = {
    # No standalone ALB ARN input exists; the load balancer's ARN suffix
    # (app/<lb-name>/<lb-id>) is embedded in the listener ARN we already have.
    LoadBalancer = join("/", slice(split("/", var.https_listener_arn), 1, 4))
    TargetGroup  = aws_lb_target_group.app.arn_suffix
  }
}
