provider "aws" { region = var.aws_region }
data "aws_availability_zones" "available" { state = "available" }
data "aws_caller_identity" "current" {}

locals {
  name = var.project_name
  common_tags = { Project = local.name, ManagedBy = "Terraform" }
  secret_entries = [for k, v in var.app_secrets : { name = k, valueFrom = v }]
  container_specs = {
    backend = { port = 8000, cpu = var.backend_cpu, memory = var.backend_memory, health = "/health" }
    frontend = { port = 8501, cpu = var.frontend_cpu, memory = var.frontend_memory, health = "/_stcore/health" }
    litellm = { port = 4000, cpu = var.litellm_cpu, memory = var.litellm_memory, health = "/health/liveliness" }
  }
}

# Network: public subnets with public IPs for Fargate tasks (simple starter deployment).
resource "aws_vpc" "main" {
  cidr_block = "10.40.0.0/16"
  enable_dns_support = true
  enable_dns_hostnames = true
  tags = merge(local.common_tags, { Name = "${local.name}-vpc" })
}
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags = local.common_tags
}
resource "aws_subnet" "public" {
  count = 2
  vpc_id = aws_vpc.main.id
  cidr_block = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index + 1)
  availability_zone = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch = true
  tags = merge(local.common_tags, { Name = "${local.name}-public-${count.index + 1}" })
}
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route { cidr_block = "0.0.0.0/0", gateway_id = aws_internet_gateway.igw.id }
  tags = local.common_tags
}
resource "aws_route_table_association" "public" {
  count = 2
  subnet_id = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# ECR repositories
resource "aws_ecr_repository" "backend" { name = "${local.name}-backend", image_tag_mutability = "MUTABLE", force_delete = true, tags = local.common_tags }
resource "aws_ecr_repository" "frontend" { name = "${local.name}-frontend", image_tag_mutability = "MUTABLE", force_delete = true, tags = local.common_tags }
resource "aws_ecr_repository" "litellm" { name = "${local.name}-litellm", image_tag_mutability = "MUTABLE", force_delete = true, tags = local.common_tags }

# ECS cluster and Cloud Map private DNS namespace for backend -> LiteLLM.
resource "aws_ecs_cluster" "main" { name = "${local.name}-cluster", tags = local.common_tags }
resource "aws_service_discovery_private_dns_namespace" "internal" {
  name = "${local.name}.internal"
  vpc = aws_vpc.main.id
}
resource "aws_service_discovery_service" "litellm" {
  name = "litellm"
  dns_config {
    namespace_id = aws_service_discovery_private_dns_namespace.internal.id
    dns_records { ttl = 10, type = "A" }
    routing_policy = "MULTIVALUE"
  }
  health_check_custom_config { failure_threshold = 1 }
}

resource "aws_security_group" "alb" {
  name = "${local.name}-alb-sg"
  description = "Public HTTP access to ALB"
  vpc_id = aws_vpc.main.id
  ingress { from_port = 80, to_port = 80, protocol = "tcp", cidr_blocks = ["0.0.0.0/0"] }
  ingress { from_port = 443, to_port = 443, protocol = "tcp", cidr_blocks = ["0.0.0.0/0"] }
  egress { from_port = 0, to_port = 0, protocol = "-1", cidr_blocks = ["0.0.0.0/0"] }
  tags = local.common_tags
}
resource "aws_security_group" "tasks" {
  name = "${local.name}-tasks-sg"
  description = "Only ALB can reach web containers; services can communicate internally"
  vpc_id = aws_vpc.main.id
  ingress { from_port = 8000, to_port = 8000, protocol = "tcp", security_groups = [aws_security_group.alb.id] }
  ingress { from_port = 8501, to_port = 8501, protocol = "tcp", security_groups = [aws_security_group.alb.id] }
  ingress { from_port = 4000, to_port = 4000, protocol = "tcp", self = true }
  ingress { from_port = 8000, to_port = 8000, protocol = "tcp", self = true }
  egress { from_port = 0, to_port = 0, protocol = "-1", cidr_blocks = ["0.0.0.0/0"] }
  tags = local.common_tags
}

resource "aws_lb" "main" {
  name = "${substr(local.name, 0, 20)}-alb"
  load_balancer_type = "application"
  subnets = aws_subnet.public[*].id
  security_groups = [aws_security_group.alb.id]
  tags = local.common_tags
}
resource "aws_lb_target_group" "frontend" {
  name = "${substr(local.name, 0, 16)}-ui"
  port = 8501
  protocol = "HTTP"
  vpc_id = aws_vpc.main.id
  target_type = "ip"
  health_check { path = "/_stcore/health", matcher = "200", healthy_threshold = 2, unhealthy_threshold = 3, interval = 30 }
}
resource "aws_lb_target_group" "backend" {
  name = "${substr(local.name, 0, 15)}-api"
  port = 8000
  protocol = "HTTP"
  vpc_id = aws_vpc.main.id
  target_type = "ip"
  health_check { path = "/health", matcher = "200", healthy_threshold = 2, unhealthy_threshold = 3, interval = 30 }
}
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.main.arn
  port = 80
  protocol = "HTTP"
  default_action { type = "forward", target_group_arn = aws_lb_target_group.frontend.arn }
}
resource "aws_lb_listener_rule" "api" {
  listener_arn = aws_lb_listener.http.arn
  priority = 10
  action { type = "forward", target_group_arn = aws_lb_target_group.backend.arn }
  condition { path_pattern { values = ["/query*", "/health*", "/ready*", "/metrics*"] } }
}

resource "aws_cloudwatch_log_group" "logs" {
  for_each = local.container_specs
  name = "/ecs/${local.name}/${each.key}"
  retention_in_days = 14
  tags = local.common_tags
}
resource "aws_iam_role" "execution" {
  name = "${local.name}-ecs-execution"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Service = "ecs-tasks.amazonaws.com" }, Action = "sts:AssumeRole" }] })
  tags = local.common_tags
}
resource "aws_iam_role_policy_attachment" "execution_basic" {
  role = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}
resource "aws_iam_role_policy" "read_secrets" {
  name = "read-app-secrets"
  role = aws_iam_role.execution.id
  policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Action = ["secretsmanager:GetSecretValue", "kms:Decrypt"], Resource = values(var.app_secrets) }] })
}
resource "aws_iam_role" "task" {
  name = "${local.name}-ecs-task"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Service = "ecs-tasks.amazonaws.com" }, Action = "sts:AssumeRole" }] })
  tags = local.common_tags
}

resource "aws_ecs_task_definition" "backend" {
  family = "${local.name}-backend"
  requires_compatibilities = ["FARGATE"]
  network_mode = "awsvpc"
  cpu = tostring(var.backend_cpu)
  memory = tostring(var.backend_memory)
  execution_role_arn = aws_iam_role.execution.arn
  task_role_arn = aws_iam_role.task.arn
  container_definitions = jsonencode([{ name = "backend", image = "${aws_ecr_repository.backend.repository_url}:${var.container_image_tag}", essential = true, portMappings = [{ containerPort = 8000, protocol = "tcp" }], environment = [{ name = "LITELLM_PROXY_URL", value = "http://litellm.${var.project_name}.internal:4000/v1" }], secrets = local.secret_entries, logConfiguration = { logDriver = "awslogs", options = { "awslogs-group" = aws_cloudwatch_log_group.logs["backend"].name, "awslogs-region" = var.aws_region, "awslogs-stream-prefix" = "ecs" } }, healthCheck = { command = ["CMD-SHELL", "python -c \\\"import urllib.request; urllib.request.urlopen('http://localhost:8000/health')\\\""], interval = 30, timeout = 5, retries = 3, startPeriod = 60 } }])
  tags = local.common_tags
}
resource "aws_ecs_task_definition" "frontend" {
  family = "${local.name}-frontend"
  requires_compatibilities = ["FARGATE"]
  network_mode = "awsvpc"
  cpu = tostring(var.frontend_cpu)
  memory = tostring(var.frontend_memory)
  execution_role_arn = aws_iam_role.execution.arn
  task_role_arn = aws_iam_role.task.arn
  container_definitions = jsonencode([{ name = "frontend", image = "${aws_ecr_repository.frontend.repository_url}:${var.container_image_tag}", essential = true, portMappings = [{ containerPort = 8501, protocol = "tcp" }], environment = [{ name = "BACKEND_URL", value = "http://${aws_lb.main.dns_name}" }], secrets = local.secret_entries, logConfiguration = { logDriver = "awslogs", options = { "awslogs-group" = aws_cloudwatch_log_group.logs["frontend"].name, "awslogs-region" = var.aws_region, "awslogs-stream-prefix" = "ecs" } }] )
  tags = local.common_tags
}
resource "aws_ecs_task_definition" "litellm" {
  family = "${local.name}-litellm"
  requires_compatibilities = ["FARGATE"]
  network_mode = "awsvpc"
  cpu = tostring(var.litellm_cpu)
  memory = tostring(var.litellm_memory)
  execution_role_arn = aws_iam_role.execution.arn
  task_role_arn = aws_iam_role.task.arn
  container_definitions = jsonencode([{ name = "litellm", image = "${aws_ecr_repository.litellm.repository_url}:${var.container_image_tag}", essential = true, portMappings = [{ containerPort = 4000, protocol = "tcp" }], secrets = local.secret_entries, logConfiguration = { logDriver = "awslogs", options = { "awslogs-group" = aws_cloudwatch_log_group.logs["litellm"].name, "awslogs-region" = var.aws_region, "awslogs-stream-prefix" = "ecs" } }] )
  tags = local.common_tags
}

resource "aws_ecs_service" "backend" {
  name = "${local.name}-backend"
  cluster = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.backend.arn
  desired_count = 0
  launch_type = "FARGATE"
  network_configuration { subnets = aws_subnet.public[*].id, security_groups = [aws_security_group.tasks.id], assign_public_ip = true }
  load_balancer { target_group_arn = aws_lb_target_group.backend.arn, container_name = "backend", container_port = 8000 }
  depends_on = [aws_lb_listener.http, aws_iam_role_policy_attachment.execution_basic]
  tags = local.common_tags
}
resource "aws_ecs_service" "frontend" {
  name = "${local.name}-frontend"
  cluster = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.frontend.arn
  desired_count = 0
  launch_type = "FARGATE"
  network_configuration { subnets = aws_subnet.public[*].id, security_groups = [aws_security_group.tasks.id], assign_public_ip = true }
  load_balancer { target_group_arn = aws_lb_target_group.frontend.arn, container_name = "frontend", container_port = 8501 }
  depends_on = [aws_lb_listener.http, aws_iam_role_policy_attachment.execution_basic]
  tags = local.common_tags
}
resource "aws_ecs_service" "litellm" {
  name = "${local.name}-litellm"
  cluster = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.litellm.arn
  desired_count = 0
  launch_type = "FARGATE"
  network_configuration { subnets = aws_subnet.public[*].id, security_groups = [aws_security_group.tasks.id], assign_public_ip = true }
  service_registries { registry_arn = aws_service_discovery_service.litellm.arn }
  depends_on = [aws_iam_role_policy_attachment.execution_basic]
  tags = local.common_tags
}

# GitHub Actions OIDC role. Restrict trust to the specified repository main branch.
data "tls_certificate" "github" { url = "https://token.actions.githubusercontent.com" }
resource "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.github.certificates[0].sha1_fingerprint]
}
resource "aws_iam_role" "github_actions" {
  name = "${local.name}-github-actions"
  assume_role_policy = jsonencode({ Version = "2012-10-17", Statement = [{ Effect = "Allow", Principal = { Federated = aws_iam_openid_connect_provider.github.arn }, Action = "sts:AssumeRoleWithWebIdentity", Condition = { StringEquals = { "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com" }, StringLike = { "token.actions.githubusercontent.com:sub" = "repo:${var.github_repository}:ref:refs/heads/main" } } }] })
  tags = local.common_tags
}
resource "aws_iam_role_policy_attachment" "github_admin_starter" {
  role = aws_iam_role.github_actions.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
  # Replace AdministratorAccess with a least-privilege deployment policy before production use.
}
