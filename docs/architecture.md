# Architecture

![Architecture](architecture.svg)

## Request path

User -> Internet Gateway -> ALB (public subnets) -> target group (IP targets) -> Fargate task ENI (private subnet) -> optional data tier.

## Decisions

- **Fargate over EC2**: no hosts to patch; capacity is per task.
- **IP target type**: required for `awsvpc` networking.
- **Private tasks**: tasks have no public IP. Image pulls and log delivery go through the NAT gateway; add ECR/S3/Logs VPC endpoints to remove NAT dependency and egress cost.
- **Isolated data tier**: subnets have no default route at all. Services reach AWS APIs only via VPC endpoints.
- **Rolling deploys** with `deployment_circuit_breaker` + rollback; minimum healthy 100 %, maximum 200 %.
- **Health check** on `/healthz` with a 2-success threshold so a bad image never receives traffic.

## Security

- Task role has no permissions by default (attach what the app needs).
- Execution role uses `AmazonECSTaskExecutionRolePolicy` only.
- Container runs as UID 101, root filesystem read-only with tmpfs-style writable paths only where nginx needs them (`/tmp`).
- ALB access logs and WAF are not enabled in this baseline; enable both for internet-facing production services.
