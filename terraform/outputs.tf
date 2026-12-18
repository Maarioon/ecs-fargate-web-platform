output "alb_dns_name" {
  value = aws_lb.this.dns_name
}

output "ecr_repository_url" {
  value = aws_ecr_repository.app.repository_url
}

output "cluster_name" {
  value = aws_ecs_cluster.this.name
}

output "service_name" {
  value = aws_ecs_service.app.name
}

output "db_security_group_id" {
  value       = aws_security_group.db.id
  description = "Attach to the RDS instance placed in the data subnets."
}

output "data_subnet_ids" {
  value = aws_subnet.data[*].id
}
