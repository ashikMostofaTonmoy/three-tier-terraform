# Container Insights: the Amazon CloudWatch Observability EKS add-on
# installs the CloudWatch agent (metrics) and Fluent Bit (logs) as
# DaemonSets. "Enhanced observability" (on by default) adds per-pod and
# per-container metrics and the Container Insights dashboards.
resource "aws_eks_addon" "cloudwatch" {
  cluster_name = aws_eks_cluster.this.name
  addon_name   = "amazon-cloudwatch-observability"
  depends_on   = [aws_eks_node_group.default]
}

# Fluent Bit writes container logs here. Pre-created with a 1-day
# retention, so they don't pile up and `terraform destroy` deletes them.
resource "aws_cloudwatch_log_group" "container_insights" {
  for_each          = toset(["application", "dataplane", "host", "performance"])
  name              = "/aws/containerinsights/${var.cluster_name}/${each.key}"
  retention_in_days = 1
}

# Kubernetes alarms, to the SNS topic of the monitoring stack.
data "aws_sns_topic" "alerts" {
  name = "ostad-l24-alerts"
}

resource "aws_cloudwatch_metric_alarm" "node_cpu" {
  alarm_name          = "${var.cluster_name}-node-cpu-high"
  alarm_description   = "Average node CPU in the cluster above 80 % for 5 minutes"
  namespace           = "ContainerInsights"
  metric_name         = "node_cpu_utilization"
  dimensions          = { ClusterName = var.cluster_name }
  statistic           = "Average"
  period              = 60
  evaluation_periods  = 5
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  alarm_actions       = [data.aws_sns_topic.alerts.arn]
  ok_actions          = [data.aws_sns_topic.alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "failed_nodes" {
  alarm_name          = "${var.cluster_name}-failed-nodes"
  alarm_description   = "At least one node is not Ready"
  namespace           = "ContainerInsights"
  metric_name         = "cluster_failed_node_count"
  dimensions          = { ClusterName = var.cluster_name }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  alarm_actions       = [data.aws_sns_topic.alerts.arn]
  ok_actions          = [data.aws_sns_topic.alerts.arn]
}

# Pods restarting in namespace "weather": ONE alarm for every pod, even
# pods that don't exist yet - a Metrics Insights (SQL) query instead of a
# single metric with fixed dimensions.
resource "aws_cloudwatch_metric_alarm" "pod_restarts" {
  alarm_name          = "${var.cluster_name}-weather-pod-restarts"
  alarm_description   = "A container in namespace weather restarted (crash loop?)"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  threshold           = 0
  treat_missing_data  = "notBreaching"
  alarm_actions       = [data.aws_sns_topic.alerts.arn]
  ok_actions          = [data.aws_sns_topic.alerts.arn]

  metric_query {
    id          = "restarts"
    label       = "Max container restarts per minute, namespace weather"
    period      = 60
    return_data = true
    expression  = "SELECT MAX(pod_number_of_container_restarts) FROM SCHEMA(ContainerInsights, ClusterName, FullPodName, Namespace, PodName) WHERE ClusterName = '${var.cluster_name}' AND Namespace = 'weather'"
  }
}

output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${var.region} --name ${aws_eks_cluster.this.name} --alias l24-eks"
}
