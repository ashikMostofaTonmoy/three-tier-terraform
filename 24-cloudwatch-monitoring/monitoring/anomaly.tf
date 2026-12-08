# AI-based alerting: instead of a fixed threshold, CloudWatch learns the
# metric's normal pattern (time of day, day of week, trend) from up to two
# weeks of history and draws a BAND of expected values. The alarm fires
# when the metric leaves the band - in either direction.
#
# The metric: Ostad/Lesson24 Orders, a made-up "orders per minute" with a
# daily rhythm. scripts/anomaly-demo.py writes 14 days of history
# (CloudWatch accepts timestamps up to 2 weeks old), then a spike or a
# drop to trigger the alarm (README §6).
resource "aws_cloudwatch_metric_alarm" "orders_anomaly" {
  alarm_name          = "${var.name}-orders-anomaly"
  alarm_description   = "Orders outside the expected band (anomaly detection, 2 standard deviations)"
  comparison_operator = "LessThanLowerOrGreaterThanUpperThreshold"
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold_metric_id = "band"
  treat_missing_data  = "missing"
  alarm_actions       = local.alarm_actions
  ok_actions          = local.alarm_actions

  metric_query {
    id          = "band"
    expression  = "ANOMALY_DETECTION_BAND(m1, 2)" # 2 = band width in standard deviations
    label       = "Orders (expected)"
    return_data = true
  }

  metric_query {
    id          = "m1"
    return_data = true
    metric {
      namespace   = "Ostad/Lesson24"
      metric_name = "Orders"
      period      = 300
      stat        = "Average"
    }
  }
}
