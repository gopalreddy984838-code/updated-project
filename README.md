# Enterprise Agentic RAG – ECS deployment starter

This repository packages the supplied FastAPI application, Streamlit UI, pytest suite and LiteLLM configuration, with Docker and an AWS ECS Fargate/Terraform/GitHub Actions deployment scaffold.

## Services

- Streamlit UI: container port 8501
- FastAPI API: container port 8000 (`/health` liveness endpoint)
- LiteLLM gateway: container port 4000; intended to be internal only
- External dependencies used by the supplied app: Jina, Qdrant, Neon PostgreSQL, Upstash Redis, optional Logfire/LangSmith

## Local setup

1. Install Docker Desktop.
2. Copy `.env.example` to `.env` and fill in the real credentials and provider model IDs.
3. Confirm `AICREDITS_BASE_URL` and the model IDs are correct for your AI Credits account. The supplied LiteLLM config's model entries currently use `openai/gpt-4o-mini`; adjust the model IDs if your provider requires different identifiers.
4. Run `docker compose up --build`.
5. Open Streamlit at `http://localhost:8501`; API liveness at `http://localhost:8000/health`.

Never commit `.env` or real API keys.

## GitHub Actions

Workflow: `.github/workflows/deploy.yml`.

- `test` runs pytest and has `continue-on-error: true`; failures are reported but do not gate Terraform/build/deploy.
- `terraform` creates infrastructure.
- `build-and-push` builds the three images and pushes to ECR.
- `deploy` forces new ECS deployments and waits for services to stabilize.

The test job is intentionally not a dependency of the deploy jobs. This ensures a failed test job cannot block deployment. Terraform failures, Docker build failures, ECR failures or ECS deployment failures still stop the pipeline.

## Before first deployment

1. Create a GitHub repository and push this project to its `main` branch.
2. Bootstrap an AWS IAM role for GitHub Actions OIDC with permission to run Terraform, create/update ECR/ECS/ALB/IAM/Cloud Map/CloudWatch resources, and pass ECS task roles. The workflow expects its ARN in GitHub Actions secret `AWS_DEPLOY_ROLE_ARN`.
3. Set GitHub repository variable `AWS_REGION` (for example `ap-south-1`).
4. Create the application secrets in AWS Secrets Manager. Use the exact environment variable names required by `app/config.py` and LiteLLM. Put their ARNs into `terraform/terraform.tfvars` under `app_secrets`.
5. Copy `terraform/terraform.tfvars.example` to `terraform/terraform.tfvars`; set your GitHub owner/repository and actual secret ARNs. Do not put secret values in tfvars, only secret ARNs.
6. Run Terraform once from a trusted workstation with the bootstrap AWS credentials, or let the workflow run after configuring its OIDC role. The Terraform code also creates a GitHub OIDC role and outputs its ARN; use that ARN for `AWS_DEPLOY_ROLE_ARN` after bootstrap. Avoid an OIDC role trust policy that allows untrusted branches.
7. Set these GitHub repository variables to match Terraform outputs:
   - `ECR_BACKEND_REPOSITORY`: `enterprise-agentic-rag-backend`
   - `ECR_FRONTEND_REPOSITORY`: `enterprise-agentic-rag-frontend`
   - `ECR_LITELLM_REPOSITORY`: `enterprise-agentic-rag-litellm`
   - `ECS_CLUSTER_NAME`: `enterprise-agentic-rag-cluster`
   - `ECS_BACKEND_SERVICE`: `enterprise-agentic-rag-backend`
   - `ECS_FRONTEND_SERVICE`: `enterprise-agentic-rag-frontend`
   - `ECS_LITELLM_SERVICE`: `enterprise-agentic-rag-litellm`
8. Push to `main` or run the workflow manually.

## Secret mapping

At minimum, supply these secret environment variables to ECS tasks:

- FastAPI: `JINA_API_KEY`, `QDRANT_URL`, `QDRANT_API_KEY`, `NEON_DB_URL`, `UPSTASH_REDIS_REST_URL`, `UPSTASH_REDIS_REST_TOKEN`, `LITELLM_MASTER_KEY`, `LOGFIRE_TOKEN` (optional).
- LiteLLM: `AICREDITS_API_KEY`, `AICREDITS_BASE_URL`, `LITELLM_MASTER_KEY`.
- Streamlit: `RAG_API_KEY` if the backend expects it; `BACKEND_URL` is configured by the task definition.

The same `app_secrets` map is injected into all three containers in this starter. For a hardened deployment, split it into per-service maps so each task receives only the secrets it needs.

## Important review items before production

- The provided Terraform is a starter architecture, not a production security baseline. It uses public subnets with public IPs for Fargate tasks to avoid NAT Gateway charges; security groups restrict inbound access, but private subnets plus NAT/VPC endpoints are preferable for production.
- The GitHub Actions IAM policy in the starter attaches `AdministratorAccess` for bootstrap simplicity. Replace it with a least-privilege policy before production.
- The Terraform file should be formatted and validated with your Terraform CLI and AWS account before apply. Review resource quotas, naming, account policies and costs.
- The ALB listener is HTTP-only. Add an ACM certificate and HTTPS listener before exposing real users.
- Verify the actual FastAPI routes, Streamlit health endpoint, LiteLLM health endpoint and container health checks against the installed package versions.
- Check `requirements.txt` against the exact dependencies used by the supplied code; pin tested versions before production.
- The current uploaded `app/config.py` requires Jina, Qdrant, Neon and Upstash settings at import time. Tests may need explicit test environment variables or fixtures. GitHub Actions does not automatically have your local `.env`.
- The original source has authentication disabled in `verify_api_key()` despite defining API key settings. Review and enable authentication before public deployment.
- Terraform state contains infrastructure metadata. Configure a remote encrypted S3 backend with locking for team use before ongoing production changes.

## Useful commands

```bash
# Local tests
python -m pip install -r requirements.txt
python -m pytest tests/ -v --tb=short

# Local stack
docker compose up --build

# Terraform validation
cd terraform
terraform init
terraform fmt -recursive
terraform validate
terraform plan
terraform apply
```
