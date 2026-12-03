# Backend configuration stored in SSM Parameter Store under local.ssm_env_path. render-env.sh turns every parameter
# under that path into one KEY=VALUE line of BE/.env on the host.
#
# Terraform owns the values below. The remaining ones are secrets that must never sit in Terraform state or git
# and are created by hand (see infra/README.md): ADMIN_PASSWORD, MANAGER_PASSWORD, VIEWER_PASSWORD, PLANNER_PASSWORD,
# SMTP_USER, SMTP_PASSWORD, EMAILS_FROM_EMAIL.

resource "random_password" "jwt" {
  length  = 64
  special = false
}

locals {
  env_plain = {
    ENVIRONMENT          = "production"
    FRONTEND_BASE_URL    = local.app_url
    CORS_ORIGINS         = local.use_domain ? join(",", [for a in local.app_aliases : "https://${a}"]) : local.app_url
    M5_SALES_CSV_PATH    = "${local.data_dir}/m5/sales_train_evaluation.csv"
    M5_CALENDAR_CSV_PATH = "${local.data_dir}/m5/calendar.csv"
    # Read by the worker only (the API unit forces 0).
    DFIOS_SCHEDULER = var.enable_scheduler ? "1" : "0"
  }

  env_secret = {
    DATABASE_URL   = "postgresql+psycopg2://${var.db_username}:${random_password.db.result}@${aws_db_instance.main.address}:${aws_db_instance.main.port}/${coalesce(var.app_db_name, var.db_name)}?sslmode=require"
    JWT_SECRET_KEY = random_password.jwt.result
  }
}

resource "aws_ssm_parameter" "env" {
  for_each = local.env_plain

  name  = "${local.ssm_env_path}/${each.key}"
  type  = "String"
  value = each.value
}

resource "aws_ssm_parameter" "env_secret" {
  for_each = nonsensitive(toset(keys(local.env_secret)))

  name  = "${local.ssm_env_path}/${each.key}"
  type  = "SecureString"
  value = local.env_secret[each.key]
}
