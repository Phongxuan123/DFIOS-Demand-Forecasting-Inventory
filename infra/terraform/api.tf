# API host: one EC2 instance (Ubuntu 24.04) running nginx + two systemd services (dfios-api, dfios-worker), no Docker.
# First boot fetches the code (S3 bundle or git clone) and runs infra/scripts/server-setup.sh; later deploys run
# infra/scripts/deploy.sh via SSM (infra/scripts/release.sh from a workstation, or the GitHub workflow).

# Latest Ubuntu 24.04 LTS AMI, from the public SSM parameter Canonical maintains (name filters on describe-images
# are not reliable across regions).
data "aws_ssm_parameter" "ubuntu_ami" {
  name = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
}

resource "aws_eip" "api" {
  domain = "vpc"

  tags = { Name = "${local.name}-api" }
}

resource "aws_route53_record" "api" {
  count = local.use_domain ? 1 : 0

  zone_id = data.aws_route53_zone.main[0].zone_id
  name    = local.api_fqdn
  type    = "A"
  ttl     = 300
  records = [aws_eip.api.public_ip]
}

resource "aws_instance" "api" {
  ami           = nonsensitive(data.aws_ssm_parameter.ubuntu_ami.value)
  instance_type = var.instance_type
  # Same AZ as the (single-AZ) database: the API sends many small queries, and a cross-AZ round trip is ~2-3x slower.
  subnet_id              = aws_subnet.public[index(local.azs, aws_db_instance.main.availability_zone)].id
  vpc_security_group_ids = [aws_security_group.api.id]
  iam_instance_profile   = aws_iam_instance_profile.api.name

  metadata_options {
    http_tokens                 = "required" # IMDSv2 only
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_gb
    encrypted             = true
    delete_on_termination = true
  }

  user_data = templatefile("${path.module}/templates/user-data.sh.tftpl", {
    region            = var.region
    deploy_source     = var.deploy_source
    release_key       = local.release_key
    repo_url          = var.repo_url
    repo_branch       = var.repo_branch
    app_dir           = local.app_dir
    data_dir          = local.data_dir
    artifacts_bucket  = aws_s3_bucket.artifacts.bucket
    ssm_env_path      = local.ssm_env_path
    api_fqdn          = local.api_fqdn
    letsencrypt_email = var.letsencrypt_email
    swap_gb           = var.swap_gb
  })

  # The first boot needs the database, the .env parameters and the DNS name of the API.
  depends_on = [
    aws_db_instance.main,
    aws_ssm_parameter.env,
    aws_ssm_parameter.env_secret,
    aws_route53_record.api,
  ]

  lifecycle {
    # A newer Ubuntu AMI or an edited bootstrap script must not replace a running server; deploy.sh handles updates.
    ignore_changes = [ami, user_data]
  }

  tags = { Name = "${local.name}-api" }
}

resource "aws_eip_association" "api" {
  instance_id   = aws_instance.api.id
  allocation_id = aws_eip.api.id
}
