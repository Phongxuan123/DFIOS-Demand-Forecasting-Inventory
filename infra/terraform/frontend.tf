# Web UI.
#   Domain mode: S3 (private) behind CloudFront, HTTPS with an ACM certificate (us-east-1), SPA fallback to index.html.
#   IP mode:     S3 static website endpoint (public read, plain HTTP). CloudFront is not used because the page must
#                call the API on http://<Elastic IP>, which a page served over HTTPS may not do (mixed content).

data "aws_route53_zone" "main" {
  count = local.use_domain ? 1 : 0

  name         = var.domain_name
  private_zone = false
}

# --- IP mode: static website ------------------------------------------------------------------------------------------

resource "aws_s3_bucket_website_configuration" "frontend" {
  count  = local.use_domain ? 0 : 1
  bucket = aws_s3_bucket.frontend.id

  index_document {
    suffix = "index.html"
  }

  # React Router: unknown paths render the SPA shell (served with status 404, which browsers display normally).
  error_document {
    key = "index.html"
  }
}

# --- Domain mode: CloudFront + ACM ------------------------------------------------------------------------------------

resource "aws_acm_certificate" "app" {
  count    = local.use_domain ? 1 : 0
  provider = aws.us_east_1

  domain_name               = local.app_fqdn
  subject_alternative_names = [for a in local.app_aliases : a if a != local.app_fqdn]
  validation_method         = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "app_cert_validation" {
  for_each = local.use_domain ? {
    for dvo in aws_acm_certificate.app[0].domain_validation_options : dvo.domain_name => {
      name   = dvo.resource_record_name
      type   = dvo.resource_record_type
      record = dvo.resource_record_value
    }
  } : {}

  zone_id         = data.aws_route53_zone.main[0].zone_id
  name            = each.value.name
  type            = each.value.type
  records         = [each.value.record]
  ttl             = 300
  allow_overwrite = true
}

resource "aws_acm_certificate_validation" "app" {
  count    = local.use_domain ? 1 : 0
  provider = aws.us_east_1

  certificate_arn         = aws_acm_certificate.app[0].arn
  validation_record_fqdns = [for r in aws_route53_record.app_cert_validation : r.fqdn]
}

resource "aws_cloudfront_origin_access_control" "frontend" {
  count = local.use_domain ? 1 : 0

  name                              = "${local.name}-frontend"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# AWS managed policies (stable IDs).
locals {
  cf_cache_policy_caching_optimized = "658327ea-f89d-4fab-a63d-7e88639e58f6"
  cf_response_policy_security       = "67f7725c-6f97-4210-82d7-5512b31e9d03" # Managed-SecurityHeadersPolicy
}

resource "aws_cloudfront_distribution" "frontend" {
  count = local.use_domain ? 1 : 0

  enabled             = true
  comment             = "${local.name} web UI"
  aliases             = local.app_aliases
  default_root_object = "index.html"
  http_version        = "http2and3"
  price_class         = "PriceClass_200" # includes Asia (Singapore, Hong Kong, ...)

  origin {
    origin_id                = "s3-frontend"
    domain_name              = aws_s3_bucket.frontend.bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.frontend[0].id
  }

  default_cache_behavior {
    target_origin_id           = "s3-frontend"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD", "OPTIONS"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    cache_policy_id            = local.cf_cache_policy_caching_optimized
    response_headers_policy_id = local.cf_response_policy_security
  }

  # React Router: unknown paths (S3 answers 403 for missing keys) render the SPA shell.
  custom_error_response {
    error_code            = 403
    response_code         = 200
    response_page_path    = "/index.html"
    error_caching_min_ttl = 0
  }

  custom_error_response {
    error_code            = 404
    response_code         = 200
    response_page_path    = "/index.html"
    error_caching_min_ttl = 0
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = aws_acm_certificate_validation.app[0].certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

# A + AAAA alias records for every web UI name (apex and www, or the single subdomain).
resource "aws_route53_record" "app" {
  for_each = {
    for pair in setproduct(local.app_aliases, ["A", "AAAA"]) : "${pair[0]} ${pair[1]}" => {
      name = pair[0]
      type = pair[1]
    }
  }

  zone_id = data.aws_route53_zone.main[0].zone_id
  name    = each.value.name
  type    = each.value.type

  alias {
    name                   = aws_cloudfront_distribution.frontend[0].domain_name
    zone_id                = aws_cloudfront_distribution.frontend[0].hosted_zone_id
    evaluate_target_health = false
  }
}
