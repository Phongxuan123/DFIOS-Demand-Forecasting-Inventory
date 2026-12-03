output "mode" {
  description = "domain (HTTPS) or ip (plain HTTP, domain_name empty)."
  value       = local.use_domain ? "domain" : "ip"
}

output "app_url" {
  description = "Web UI."
  value       = local.app_url
}

output "api_url" {
  description = "API base URL (VITE_API_URL of the frontend build)."
  value       = local.api_url
}

output "api_public_ip" {
  description = "Elastic IP of the API host."
  value       = aws_eip.api.public_ip
}

output "api_instance_id" {
  description = "EC2 instance id (aws ssm start-session --target <id>)."
  value       = aws_instance.api.id
}

output "db_endpoint" {
  description = "RDS endpoint (reachable from the API host only)."
  value       = aws_db_instance.main.address
}

output "artifacts_bucket" {
  description = "Private bucket for artifacts (artifacts/scripts, artifacts/MODEL), M5 CSV (data/m5) and dumps."
  value       = aws_s3_bucket.artifacts.bucket
}

output "frontend_bucket" {
  description = "Bucket holding the FE build."
  value       = aws_s3_bucket.frontend.bucket
}

output "cloudfront_distribution_id" {
  description = "CloudFront distribution of the web UI (empty in IP mode)."
  value       = local.use_domain ? aws_cloudfront_distribution.frontend[0].id : ""
}

output "ssm_env_path" {
  description = "SSM path whose parameters become BE/.env."
  value       = local.ssm_env_path
}

output "release_key" {
  description = "Object key of the backend code bundle in the artifacts bucket (deploy_source = s3)."
  value       = local.release_key
}

output "github_variables" {
  description = "Repository variables for .github/workflows/deploy.yml (null unless enable_github_deploy = true)."
  value = local.github_enabled ? {
    AWS_REGION                 = var.region
    AWS_DEPLOY_ROLE_ARN        = aws_iam_role.github_deploy[0].arn
    ARTIFACTS_BUCKET           = aws_s3_bucket.artifacts.bucket
    FRONTEND_BUCKET            = aws_s3_bucket.frontend.bucket
    CLOUDFRONT_DISTRIBUTION_ID = local.use_domain ? aws_cloudfront_distribution.frontend[0].id : ""
    API_INSTANCE_ID            = aws_instance.api.id
    VITE_API_URL               = local.api_url
  } : null
}
