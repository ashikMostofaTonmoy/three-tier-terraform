# CI/CD monitoring: scripts/pipeline-metrics.py reads the GitHub Actions
# history of the GitOps build (lesson 23) and publishes, per run:
#   Ostad/CICD RunDuration (seconds), RunSucceeded, RunFailed
# with the run's own timestamp. This alarm catches a failing pipeline.
resource "aws_cloudwatch_metric_alarm" "pipeline_failed" {
  alarm_name          = "${var.name}-pipeline-failed"
  alarm_description   = "A gitops-build run failed (GitHub Actions)"
  namespace           = "Ostad/CICD"
  metric_name         = "RunFailed"
  dimensions          = { Workflow = "gitops-build" }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

# A dashboard for the pipeline itself. "start" makes it open on the last
# 2 days, so a quiet afternoon doesn't look like "no data".
resource "aws_cloudwatch_dashboard" "cicd" {
  dashboard_name = "${var.name}-cicd"
  dashboard_body = jsonencode({
    start          = "-PT48H"
    periodOverride = "inherit" # keep each widget's own period
    widgets = [
      {
        type = "metric", x = 0, y = 0, width = 6, height = 6
        properties = {
          title                = "Runs (2 days)"
          region               = var.region
          view                 = "singleValue"
          setPeriodToTimeRange = true
          metrics = [
            ["Ostad/CICD", "RunSucceeded", "Workflow", "gitops-build", { stat = "Sum", label = "succeeded" }],
            ["Ostad/CICD", "RunFailed", "Workflow", "gitops-build", { stat = "Sum", label = "failed" }],
          ]
        }
      },
      {
        type = "metric", x = 6, y = 0, width = 9, height = 6
        properties = {
          title   = "Run duration (seconds, each run)"
          region  = var.region
          view    = "timeSeries"
          stat    = "Maximum"
          period  = 300
          metrics = [["Ostad/CICD", "RunDuration", "Workflow", "gitops-build"]]
          yAxis   = { left = { min = 0 } }
        }
      },
      {
        type = "metric", x = 15, y = 0, width = 9, height = 6
        properties = {
          title   = "Deployments per hour (success / failure)"
          region  = var.region
          view    = "timeSeries"
          stacked = true
          stat    = "Sum"
          period  = 3600
          metrics = [
            ["Ostad/CICD", "RunSucceeded", "Workflow", "gitops-build", { label = "succeeded", color = "#2ca02c" }],
            ["Ostad/CICD", "RunFailed", "Workflow", "gitops-build", { label = "failed", color = "#d62728" }],
          ]
        }
      },
    ]
  })
}
