# Hands-on walkthrough: run a containerised web service on ECS Fargate

You will take a web container from your laptop to a load-balanced, self-healing, auto-rolling-back service on AWS **without managing any servers**. The steps are in the order a real team does them: container first, then network, then the registry, the cluster, the service, and finally a safe update.

Time: about 2 hours. Cost while running: an Application Load Balancer, a NAT gateway and Fargate tasks (all billable; destroy afterwards). You need Docker Desktop, Terraform 1.5+, AWS CLI v2, and an AWS **lab** account.

---

## What each AWS piece is for

| Piece | Plain-English job |
|---|---|
| **ECR** | A private registry that stores your container images |
| **ECS cluster** | A logical group to run containers in |
| **Task definition** | The recipe for one copy of your container (image, CPU, memory, logging, permissions) |
| **Fargate** | AWS runs the container for you; you never see or patch an EC2 host |
| **ECS service** | Keeps N copies of the task running, replaces failed ones, rolls out new versions |
| **ALB + target group** | Splits traffic across copies and removes unhealthy ones |
| **VPC, subnets, security groups** | The private network around all of it |

---

## Step 1. Build and run the container locally

```powershell
git clone https://github.com/Maarioon/ecs-fargate-web-platform.git
cd ecs-fargate-web-platform
docker build -t fargate-web-demo app/
docker run --rm -p 8080:8080 fargate-web-demo
```

In another terminal: `curl http://localhost:8080/healthz` returns `ok`, and <http://localhost:8080/> shows the demo page.

Read the three files in `app/`:

- `nginx.conf` listens on **8080** (unprivileged users cannot bind port 80), hides the server version (`server_tokens off`), adds `X-Content-Type-Options: nosniff` and `X-Frame-Options: DENY`, answers `/healthz` with `200 ok` without logging every health check, and serves static files otherwise.
- `Dockerfile` uses `nginxinc/nginx-unprivileged`, so the process never runs as root, and defines a `HEALTHCHECK`.
- `index.html` is the page.

Test the security posture the same way ECS will run it:

```powershell
docker run --rm -p 8080:8080 --read-only --tmpfs /tmp --tmpfs /var/cache/nginx --user 101 fargate-web-demo
```

If this works, the read-only root filesystem you will enforce in the task definition works too. (If nginx complains about a path, that path needs a writable volume; that is exactly what the `tmp` volume in the task definition is for.)

---

## Step 2. The network (`terraform/network.tf`)

A three-tier VPC across `az_count` (default 2) availability zones using `vpc_cidr` (default `10.20.0.0/16`): public subnets for the load balancer and NAT gateway, private subnets for the Fargate tasks (internet only outbound through NAT), and isolated data subnets with no internet route (nothing is deployed there; they are ready for a database).

`single_nat_gateway = true` (default) uses one NAT gateway to save money in a lab. For production set it to `false` so each AZ has its own, otherwise losing one AZ cuts outbound access for every private subnet.

Security groups chain by *reference*: `alb-sg` accepts 80 and 443 from the internet; `app-sg` accepts the container port **only from `alb-sg`**; `db-sg` accepts the database port **only from `app-sg`**.

---

## Step 3. The load balancer (`terraform/alb.tf`)

The ALB sits in the public subnets with `drop_invalid_header_fields = true`. The target group uses `target_type = "ip"` because Fargate tasks have their own network interface with their own IP. Health checks call `/healthz` every 15 seconds, expect HTTP 200, mark a target healthy after 2 passes and unhealthy after 3 failures. `deregistration_delay = 30` gives in-flight requests 30 seconds to complete when a task is removed. The listener forwards port 80 to the target group (add HTTPS and an ACM certificate for production).

---

## Step 4. The registry and the service (`terraform/ecs.tf`)

Walk through the file top to bottom:

1. `aws_ecr_repository.app` named `fargate-web-demo`: `scan_on_push = true` (every pushed image is scanned for known vulnerabilities), AES256 encryption, tags mutable (so `latest` can move; use immutable tags and digests in production).
2. `aws_ecr_lifecycle_policy.app` keeps only the last 20 images, so storage cost does not grow forever.
3. `aws_cloudwatch_log_group.app` keeps container logs 30 days.
4. `aws_ecs_cluster.this` with Container Insights enabled (CPU, memory and network metrics per service).
5. Two IAM roles with **different jobs**, a very common source of confusion:
   - **Execution role** (`...-execution`, AWS managed `AmazonECSTaskExecutionRolePolicy`): used by ECS itself to pull the image from ECR and write logs.
   - **Task role** (`...-task`): the identity your *application code* has. It is deliberately empty (least privilege); add permissions here when the app needs S3, DynamoDB and so on.
6. `aws_ecs_task_definition.app`: Fargate, `awsvpc` networking, `cpu = 256`, `memory = 512` (smallest size), one container `web` with `readonlyRootFilesystem = true`, `user = "101"` (the nginx user), port mapping, a writable `/tmp` volume, and the `awslogs` driver sending to the log group.
7. `aws_ecs_service.app`: `desired_count = 2` copies in the **private** subnets with `assign_public_ip = false`; `deployment_minimum_healthy_percent = 100` and `deployment_maximum_percent = 200` mean a rollout starts new tasks first and only then stops old ones (no capacity dip); and the most important lines:

   ```hcl
   deployment_circuit_breaker { enable = true  rollback = true }
   ```

   If new tasks keep failing to start or stay healthy, ECS **stops the rollout and automatically goes back to the last working version**. This is the safety net that makes frequent deploys survivable.

---

## Step 5. Deploy

```powershell
aws sso login
aws sts get-caller-identity
cd terraform
terraform init
terraform validate
terraform plan -out tfplan
terraform apply tfplan
```

The service starts but its tasks cannot start yet: the repository is empty, so there is no image to pull. That is expected; push one:

```powershell
$REPO = terraform output -raw ecr_repository_url
$REGION = "us-east-1"
aws ecr get-login-password --region $REGION | docker login --username AWS --password-stdin ($REPO.Split("/")[0])
cd ..
docker build -t "${REPO}:latest" app/
docker push "${REPO}:latest"
aws ecs update-service --cluster fargate-web --service fargate-web-svc --force-new-deployment --region $REGION
```

(The cluster and service names follow `var.name`, default `fargate-web`.) Then:

```powershell
terraform -chdir=terraform output
curl http://<alb dns name>/healthz
```

Watch the service reach steady state: ECS console > cluster > service > Deployments, or `aws ecs describe-services --cluster fargate-web --services fargate-web-svc --query "services[0].events[:5]"`.

---

## Step 6. Break it to see the safety nets

1. **Self-healing:** stop one task (`aws ecs list-tasks`, then `aws ecs stop-task`). The service starts a replacement; the load balancer keeps serving from the other copy.
2. **Bad release:** edit `nginx.conf` to break `/healthz` (return 500), build, push as `latest`, force a new deployment. New tasks fail health checks, the circuit breaker trips, ECS rolls back, and the old version keeps serving the whole time. Check the service events for the rollback message, then restore the file.
3. **Rolling update:** change `index.html`, build and push, force a deployment, and watch old tasks drain (30 s) as new ones take over, with no failed requests (`curl` in a loop shows no errors).

---

## Step 7. CI

`.github/workflows/ci.yml` checks Terraform formatting and validation (and container build or lint steps as configured) on each pull request. Add an image build and push job using OIDC (see the `Cloud-Native-CICD-Keyless-Federation` repository) so deployments never need stored AWS keys.

## Step 8. Destroy

```powershell
cd terraform
terraform destroy
```

ECR refuses to delete a repository that still holds images unless `force_delete = true`; delete the images first or temporarily set it.

## Make it your own

- Replace the nginx app with your service: change `container_port`, the health check path and the image.
- Add an auto-scaling target on service CPU (`aws_appautoscaling_target` and policy).
- Add secrets with the task definition's `secrets` block (values from Secrets Manager, not environment variables in code).
- Add HTTPS and a custom domain.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Tasks stop with `CannotPullContainerError` | Image or tag missing, or no route to ECR | Push the image; confirm the NAT route (or add ECR VPC endpoints) |
| `Task failed ELB health checks` | App not on the container port, or `/healthz` not 200 | Check the port mapping and run the image locally |
| 503 from the ALB | No healthy targets yet | Wait for tasks to register; check the target group |
| Rollout rolled back | Circuit breaker tripped | Read service events and the log group to find why tasks failed |
