variable "aws_region" {
  type    = string
  default = "ap-south-1"
}
variable "project_name" {
  type    = string
  default = "enterprise-agentic-rag"
}
variable "github_repository" {
  type        = string
  description = "GitHub owner/repository, e.g. org/repo"
}
variable "container_image_tag" {
  type    = string
  default = "latest"
}
variable "backend_cpu" {
  type = number
  default = 512
}
variable "backend_memory" {
  type = number
  default = 1024
}
variable "frontend_cpu" {
  type = number
  default = 256
}
variable "frontend_memory" {
  type = number
  default = 512
}
variable "litellm_cpu" {
  type = number
  default = 512
}
variable "litellm_memory" {
  type = number
  default = 1024
}
variable "app_secrets" {
  type        = map(string)
  default     = {}
  description = "Map of ECS environment variable name to Secrets Manager secret ARN."
}
