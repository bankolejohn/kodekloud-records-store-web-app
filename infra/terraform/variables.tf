variable "name" {
  description = "Name used for the cluster, VPC and related resources."
  type        = string
  default     = "kodekloud-records"
}

variable "region" {
  description = "AWS region."
  type        = string
  default     = "us-east-1"
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version."
  type        = string
  default     = "1.37"
}

variable "allowed_api_cidrs" {
  description = "CIDRs allowed to reach the public Kubernetes API endpoint. Set to your own IP (x.x.x.x/32)."
  type        = list(string)
}

variable "node_instance_type" {
  description = "EC2 instance type for worker nodes."
  type        = string
  default     = "t3.large"
}

variable "node_count" {
  description = "Number of worker nodes."
  type        = number
  default     = 3
}
