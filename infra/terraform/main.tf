data "aws_caller_identity" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name       = "${var.project}-${var.environment}"
  account_id = data.aws_caller_identity.current.account_id
  azs        = slice(data.aws_availability_zones.available.names, 0, 2)

  # Domain mode: app.<domain> on CloudFront + api.<domain> with Let's Encrypt, all HTTPS.
  # IP mode (domain_name empty): S3 static website + http://<Elastic IP>, plain HTTP, for trying the stack out.
  use_domain = var.domain_name != ""

  # app_subdomain = "" serves the web UI on the apex domain, plus www.<domain> as an alias.
  app_fqdn = (
    !local.use_domain ? "" :
    var.app_subdomain == "" ? var.domain_name : "${var.app_subdomain}.${var.domain_name}"
  )
  app_aliases = (
    !local.use_domain ? [] :
    var.app_subdomain == "" ? [var.domain_name, "www.${var.domain_name}"] : [local.app_fqdn]
  )
  api_fqdn = local.use_domain ? "${var.api_subdomain}.${var.domain_name}" : ""

  app_url = (
    local.use_domain
    ? "https://${local.app_fqdn}"
    : "http://${aws_s3_bucket_website_configuration.frontend[0].website_endpoint}"
  )
  api_url = (
    local.use_domain
    ? "https://${local.api_fqdn}/api/v1"
    : "http://${aws_eip.api.public_ip}/api/v1"
  )

  # Every key under this path becomes one line of BE/.env on the EC2 host (infra/scripts/render-env.sh).
  ssm_env_path = "/${var.project}/${var.environment}/env"

  # Backend code bundle uploaded by infra/scripts/release.sh when deploy_source = "s3".
  release_key = "releases/current.tar.gz"

  app_dir  = "/opt/${var.project}/app"
  data_dir = "/opt/${var.project}/data"

  tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}
