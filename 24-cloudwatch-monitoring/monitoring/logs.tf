# The agent would create these log groups itself - but then they'd live
# forever and `terraform destroy` wouldn't know them. Created here, with
# a short retention: log storage is what quietly grows a CloudWatch bill.
resource "aws_cloudwatch_log_group" "nginx_access" {
  name              = "/ostad-l24/nginx/access"
  retention_in_days = 1
}

resource "aws_cloudwatch_log_group" "nginx_error" {
  name              = "/ostad-l24/nginx/error"
  retention_in_days = 1
}

# A metric FROM logs: count Nginx responses with status 5xx. The pattern
# names the space-separated fields of Nginx's default log format ("..."
# and [...] count as one field each).
resource "aws_cloudwatch_log_metric_filter" "nginx_5xx" {
  name           = "nginx-5xx"
  log_group_name = aws_cloudwatch_log_group.nginx_access.name
  pattern        = "[ip, ident, user, timestamp, request, status=5*, bytes, referrer, agent]"
  metric_transformation {
    namespace     = "Ostad/Lesson24"
    name          = "Nginx5xx"
    value         = "1"
    default_value = "0"
    unit          = "Count"
  }
}
