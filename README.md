# ecs-fargate-web-platform

> **New here? Start with the [step-by-step guide](docs/STEP-BY-STEP.md)** and the **[hands-on walkthrough](docs/WALKTHROUGH.md).** The guide walks through prerequisites, setup, building each component, deploying, verifying, troubleshooting and adapting the project to your own.

Reference platform for small web services on AWS: a three-tier VPC, an ECR repository, and an ECS Fargate service behind an Application Load Balancer. The sample service is the `fargate-web-demo` nginx container; swap the image for any HTTP service that listens on one port.

![Architecture](docs/architecture.svg)

## Network design

| Tier | Subnets | Route to internet | Holds |
|---|---|---|---|
| Presentation | public, 2 AZs | Internet Gateway | ALB, NAT gateway |
| Application | private, 2 AZs | NAT gateway (egress only) | Fargate tasks |
| Data | isolated, 2 AZs | none | RDS / DynamoDB endpoints (not provisioned here) |

Security groups chain by reference: `alb-sg` accepts 80/443 from the internet, `app-sg` accepts the container port **only from `alb-sg`**, `db-sg` accepts the database port **only from `app-sg`**.

## Container

[`app/Dockerfile`](app/Dockerfile) uses `nginx-unprivileged` on Alpine: non-root user, port 8080, `/healthz` endpoint for the target group, read-only root filesystem enforced by the task definition.

```bash
docker build -t fargate-web-demo app/
docker run --rm -p 8080:8080 fargate-web-demo
curl localhost:8080/healthz
```

## Deploy

```bash
cd terraform
terraform init
terraform apply                      # creates VPC, ALB, ECR, ECS (service starts with a placeholder image tag)
```

Push the image to the repository Terraform created:

```bash
REPO=$(terraform output -raw ecr_repository_url)
aws ecr get-login-password --region us-east-1 | docker login --username AWS --password-stdin "${REPO%%/*}"
docker build -t fargate-web-demo ../app
docker tag fargate-web-demo:latest "$REPO:latest"
docker push "$REPO:latest"
aws ecs update-service --cluster $(terraform output -raw cluster_name) --service $(terraform output -raw service_name) --force-new-deployment
```

Then open `terraform output alb_dns_name`.

## Configuration

| Variable | Default | Notes |
|---|---|---|
| `name` | `fargate-web` | Prefix for every resource |
| `vpc_cidr` | `10.20.0.0/16` | /20 subnets are carved from it |
| `desired_count` | `2` | Spread across both AZs |
| `container_port` | `8080` | Must match the Dockerfile |
| `image_tag` | `latest` | Pin to a digest or commit SHA in real deployments |
| `single_nat_gateway` | `true` | One NAT is cheaper; set `false` for one per AZ |

## Cost note

The NAT gateway and ALB are the main fixed costs (roughly 2 x USD 0.045/h plus data). Destroy non-production stacks when idle: `terraform destroy`.

## Build evidence

Container build and push from a developer workstation.

| | |
|---|---|
| ![Editor and build](docs/screenshots/01-dockerfile-and-first-build.png) | Dockerfile open in the editor; `docker build -t fargate-web-demo .` pulling `nginx:alpine`. |
| ![Run](docs/screenshots/02-docker-run-port-80.png) | Container started locally to smoke-test before pushing. |
| ![ECR login](docs/screenshots/03-ecr-login.png) | `aws ecr get-login-password | docker login` succeeds (after fixing a PowerShell-style call in bash). |
| ![Build](docs/screenshots/04-docker-build-finished.png) | Build finished, 7/7 steps. |
| ![Push](docs/screenshots/05-ecr-push.png) | Tagged and pushed to the ECR repository, digest returned. |

The ECR registry host in these screenshots is a sandbox account.
