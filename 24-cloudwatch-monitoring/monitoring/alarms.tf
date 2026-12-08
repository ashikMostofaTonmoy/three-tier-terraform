# Static-threshold alarms on the server. Each one e-mails on ALARM and
# again on OK, so you also learn when the problem is over.
locals {
  alarm_actions = [aws_sns_topic.alerts.arn]
  instance_dim  = { InstanceId = aws_instance.web.id }
}

# Built-in EC2 metric (from the hypervisor, no agent needed).
resource "aws_cloudwatch_metric_alarm" "cpu_high" {
  alarm_name          = "${var.name}-web-cpu-high"
  alarm_description   = "CPU above 70 % for 3 minutes on the lesson-24 web server"
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  dimensions          = local.instance_dim
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = 70
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "missing"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# Memory is INSIDE the guest: EC2 can't see it. This one only exists
# because the CloudWatch agent publishes CWAgent/mem_used_percent.
resource "aws_cloudwatch_metric_alarm" "memory_high" {
  alarm_name          = "${var.name}-web-memory-high"
  alarm_description   = "Memory above 80 % for 3 minutes (CloudWatch agent metric)"
  namespace           = "CWAgent"
  metric_name         = "mem_used_percent"
  dimensions          = local.instance_dim
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 3
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# From the log metric filter: 5 or more 5xx answers in one minute.
resource "aws_cloudwatch_metric_alarm" "nginx_5xx" {
  alarm_name          = "${var.name}-web-5xx"
  alarm_description   = "Nginx answered 5 or more requests with a 5xx in one minute"
  namespace           = "Ostad/Lesson24"
  metric_name         = "Nginx5xx"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 5
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching" # no log lines = no errors
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions
}

# Instance or OS broken (failed status checks): recover is for EC2's
# own action; here we only notify.
resource "aws_cloudwatch_metric_alarm" "status_check" {
  alarm_name          = "${var.name}-web-status-check"
  alarm_description   = "EC2 status check failed"
  namespace           = "AWS/EC2"
  metric_name         = "StatusCheckFailed"
  dimensions          = local.instance_dim
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  alarm_actions       = local.alarm_actions
}

# Composite alarm: page a person only when the server is BOTH busy AND
# failing requests - CPU alone at 80 % during a deploy is not an incident.
# The child alarms above still e-mail too, so in class you see all three;
# in production you'd often remove the children's actions.
resource "aws_cloudwatch_composite_alarm" "web_degraded" {
  alarm_name        = "${var.name}-web-degraded"
  alarm_description = "CPU high AND 5xx errors at the same time"
  alarm_rule        = "ALARM(${aws_cloudwatch_metric_alarm.cpu_high.alarm_name}) AND ALARM(${aws_cloudwatch_metric_alarm.nginx_5xx.alarm_name})"
  alarm_actions     = local.alarm_actions
  ok_actions        = local.alarm_actions
}
