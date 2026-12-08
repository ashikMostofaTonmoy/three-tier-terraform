# One page for the lesson: the server, its errors, the anomaly band, the
# pipeline, and every alarm's state. A dashboard is just JSON - this one
# was built in the console, then copied here (Actions -> View/edit source).
resource "aws_cloudwatch_dashboard" "lesson" {
  dashboard_name = "${var.name}-overview"
  dashboard_body = jsonencode({
    widgets = [
      {
        type = "alarm", x = 0, y = 0, width = 24, height = 3
        properties = {
          title = "Alarms"
          alarms = [
            aws_cloudwatch_metric_alarm.cpu_high.arn,
            aws_cloudwatch_metric_alarm.memory_high.arn,
            aws_cloudwatch_metric_alarm.nginx_5xx.arn,
            aws_cloudwatch_composite_alarm.web_degraded.arn,
            aws_cloudwatch_metric_alarm.orders_anomaly.arn,
            aws_cloudwatch_metric_alarm.pipeline_failed.arn,
          ]
        }
      },
      {
        type = "metric", x = 0, y = 3, width = 8, height = 6
        properties = {
          title       = "CPU % (EC2, 1-minute)"
          region      = var.region
          stat        = "Average"
          period      = 60
          metrics     = [["AWS/EC2", "CPUUtilization", "InstanceId", aws_instance.web.id]]
          annotations = { horizontal = [{ value = 70, label = "alarm" }] }
          yAxis       = { left = { min = 0, max = 100 } }
        }
      },
      {
        type = "metric", x = 8, y = 3, width = 8, height = 6
        properties = {
          title  = "Memory and disk % (CloudWatch agent)"
          region = var.region
          stat   = "Average"
          period = 60
          metrics = [
            ["CWAgent", "mem_used_percent", "InstanceId", aws_instance.web.id],
            ["CWAgent", "disk_used_percent", "InstanceId", aws_instance.web.id, "path", "/", "device", "nvme0n1p1", "fstype", "xfs"],
          ]
          yAxis = { left = { min = 0, max = 100 } }
        }
      },
      {
        type = "metric", x = 16, y = 3, width = 8, height = 6
        properties = {
          title   = "Nginx 5xx per minute (from logs)"
          region  = var.region
          stat    = "Sum"
          period  = 60
          metrics = [["Ostad/Lesson24", "Nginx5xx"]]
        }
      },
      {
        type = "metric", x = 0, y = 9, width = 24, height = 6
        properties = {
          title  = "Orders and the anomaly band"
          region = var.region
          period = 300
          metrics = [
            ["Ostad/Lesson24", "Orders", { id = "m1", stat = "Average" }],
            [{ expression = "ANOMALY_DETECTION_BAND(m1, 2)", id = "band", label = "expected" }],
          ]
        }
      },
      {
        type = "log", x = 0, y = 15, width = 24, height = 6
        properties = {
          title  = "Nginx requests by status (Logs Insights)"
          region = var.region
          query  = "SOURCE '${aws_cloudwatch_log_group.nginx_access.name}' | parse @message '\"* * *\" * ' as method, path, proto, status | stats count(*) as requests by status, path | sort requests desc | limit 20"
          view   = "table"
        }
      },
    ]
  })
}
