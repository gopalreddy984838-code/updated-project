Terraform starter notes

The root Terraform configuration is a starter and must be run through `terraform fmt -recursive`, `terraform init`, and `terraform validate` before use. Review every resource and IAM permission. In particular, replace the broad GitHub Actions AdministratorAccess attachment with a least-privilege deployment policy, add HTTPS/ACM, and consider private subnets with NAT/VPC endpoints for production.

Bootstrap dependency: the workflow assumes `AWS_DEPLOY_ROLE_ARN` already exists. The Terraform configuration also defines an OIDC role for the repository, but the first apply must be bootstrapped using an existing trusted AWS identity. After apply, set the output role ARN as the GitHub Actions secret.
