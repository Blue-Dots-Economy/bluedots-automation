locals {
  environment_name = "${var.building_block}-${var.environment}"
  cluster_name     = "${local.environment_name}-cluster"

  common_tags = {
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "AWS"
  }

  # Permissions boundary attached to every role below. Empty var = null = argument omitted, so
  # the modules work unchanged in an account with no boundary requirement. Where the deploying
  # principal's IAM grants ARE conditioned on it, omitting it fails as "no identity-based policy
  # allows iam:CreateRole" — an unmatched conditional Allow, not a missing permission.
  # Account id and partition come from the caller so one name works in every account/partition.
  # The policy itself is never managed here; see scripts/create-permissions-boundary.sh.
  permissions_boundary = var.permissions_boundary_policy_name != null && var.permissions_boundary_policy_name != "" ? format(
    "arn:%s:iam::%s:policy/%s",
    data.aws_partition.current.partition,
    data.aws_caller_identity.current.account_id,
    var.permissions_boundary_policy_name,
  ) : null
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

# -------------------------------
# IAM roles and policies
# -------------------------------

data "aws_iam_policy_document" "eks_cluster_assume_role" {
  statement {
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["eks.amazonaws.com"]
    }
    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "eks_cluster" {
  name                 = "${var.building_block}-${var.environment}-eks-cluster-role"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.eks_cluster_assume_role.json

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "eks_cluster_AmazonEKSClusterPolicy" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_iam_role_policy_attachment" "eks_cluster_AmazonEKSServicePolicy" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKSServicePolicy"
}

# KMS envelope encryption for Kubernetes Secrets (see encryption_config on the
# cluster below). Without this, Secrets sit as plaintext (base64) in etcd.
# AmazonEKSClusterPolicy carries no KMS permissions, so the cluster role needs
# an explicit grant on this key or cluster creation with encryption fails.
resource "aws_kms_key" "eks_secrets" {
  description             = "EKS envelope encryption for Kubernetes secrets (${local.cluster_name})"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  tags                    = merge(local.common_tags, { Name = "${local.cluster_name}-eks-secrets" })
}

resource "aws_kms_alias" "eks_secrets" {
  name          = "alias/${local.cluster_name}-eks-secrets"
  target_key_id = aws_kms_key.eks_secrets.key_id
}

data "aws_iam_policy_document" "eks_cluster_kms" {
  statement {
    effect = "Allow"
    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:ListGrants",
      "kms:DescribeKey",
      "kms:CreateGrant",
    ]
    resources = [aws_kms_key.eks_secrets.arn]
  }
}

resource "aws_iam_role_policy" "eks_cluster_kms" {
  name   = "${var.building_block}-${var.environment}-eks-cluster-kms"
  role   = aws_iam_role.eks_cluster.id
  policy = data.aws_iam_policy_document.eks_cluster_kms.json
}

data "aws_iam_policy_document" "eks_node_assume_role" {
  statement {
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "eks_node" {
  name                 = "${var.building_block}-${var.environment}-eks-node-role"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.eks_node_assume_role.json

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "node_AmazonEKSWorkerNodePolicy" {
  role       = aws_iam_role.eks_node.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "node_AmazonEC2ContainerRegistryReadOnly" {
  role       = aws_iam_role.eks_node.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_role_policy_attachment" "node_AmazonEKS_CNI_Policy" {
  role       = aws_iam_role.eks_node.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKS_CNI_Policy"
}

# -------------------------------
# Control-plane CloudWatch log group
# -------------------------------

# EKS auto-creates /aws/eks/<cluster>/cluster the first time control-plane logging
# is enabled, and that implicit group has no retention (logs never expire → unbounded
# CloudWatch cost). Declaring it here lets Terraform own the group and set a retention,
# and the cluster's depends_on ensures it exists before EKS would create its own.
# Skipped entirely when no log types are enabled (EKS then creates no group at all).
#
# NOTE for existing clusters: if EKS already created this group, import it once
# (`terragrunt import aws_cloudwatch_log_group.eks /aws/eks/<cluster>/cluster`) before
# the first apply, otherwise creation fails with "log group already exists".
resource "aws_cloudwatch_log_group" "eks" {
  count             = length(coalesce(var.cloudwatch_enabled_log_types, [])) > 0 ? 1 : 0
  name              = "/aws/eks/${local.cluster_name}/cluster"
  retention_in_days = var.cloudwatch_log_retention_in_days
  tags              = merge(local.common_tags, { Name = "${local.cluster_name}-control-plane-logs" })
}

# -------------------------------
# EKS Cluster
# -------------------------------

resource "aws_eks_cluster" "cluster" {
  name     = local.cluster_name
  version  = var.cluster_version
  role_arn = aws_iam_role.eks_cluster.arn

  vpc_config {
    subnet_ids              = var.public_subnet_ids
    security_group_ids      = var.security_group_ids
    endpoint_public_access  = var.endpoint_public_access
    endpoint_private_access = var.endpoint_private_access
  }

  enabled_cluster_log_types = var.cloudwatch_enabled_log_types

  access_config {
    authentication_mode = "API_AND_CONFIG_MAP"
  }

  # Encrypt Kubernetes Secrets at rest in etcd with the customer-managed KMS
  # key above (envelope encryption). One-way: EKS does not allow removing this
  # once enabled.
  encryption_config {
    resources = ["secrets"]
    provider {
      key_arn = aws_kms_key.eks_secrets.arn
    }
  }

  tags = merge(local.common_tags, { Name = local.cluster_name })

  depends_on = [
    aws_iam_role_policy_attachment.eks_cluster_AmazonEKSClusterPolicy,
    aws_iam_role_policy_attachment.eks_cluster_AmazonEKSServicePolicy,
    aws_iam_role_policy.eks_cluster_kms,
    aws_cloudwatch_log_group.eks
  ]
}

# -------------------------------
# OIDC provider for IRSA
# -------------------------------

# The TLS data source returns cert information for the OIDC issuer.
data "tls_certificate" "oidc" {
  url = aws_eks_cluster.cluster.identity[0].oidc[0].issuer
}

resource "aws_iam_openid_connect_provider" "oidc" {
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.oidc.certificates[0].sha1_fingerprint]
  url             = aws_eks_cluster.cluster.identity[0].oidc[0].issuer
}

# -------------------------------
# EKS Managed Node Group
# -------------------------------

# Why random_id keepers?
# AWS does not support in-place changes to instance_type or disk_size on a managed node group —
# it must be destroyed and recreated. The random_id keepers tie the hex suffix to these two
# values, so changing either one forces a new random_id (and therefore a new node group name).
# create_before_destroy = true ensures the replacement group is running before the old one
# is deleted, but expect a brief period of reduced capacity during the transition.
#
# IMPORTANT: Draining workloads before changing instance_type or disk_size is strongly
# recommended to avoid application downtime. See MODULES.md § EKS for the procedure.
resource "random_id" "node_group" {
  byte_length = 4
  keepers = {
    instance_type = var.node_instance_type
    disk_size     = var.node_disk_size_gb
  }
}

resource "aws_eks_node_group" "default" {
  cluster_name    = aws_eks_cluster.cluster.name
  node_group_name = "${local.cluster_name}-ng-${random_id.node_group.hex}"
  version         = var.cluster_version
  node_role_arn   = aws_iam_role.eks_node.arn
  subnet_ids      = var.node_subnet_ids != null ? var.node_subnet_ids : var.public_subnet_ids

  scaling_config {
    desired_size = coalesce(var.node_count_desired, var.node_count_min)
    min_size     = var.node_count_min
    max_size     = var.node_count_max
  }

  instance_types = [var.node_instance_type]
  capacity_type  = var.node_capacity_type
  disk_size      = var.node_disk_size_gb

  tags = merge(
    local.common_tags,
    {
      Name = "${local.cluster_name}-node"
      # Cluster Autoscaler ASG auto-discovery (#1.6). EKS managed node groups
      # also propagate these onto the underlying Auto Scaling group, which is
      # what the autoscaler's autoDiscovery.clusterName scan looks for.
      "k8s.io/cluster-autoscaler/enabled"               = "true"
      "k8s.io/cluster-autoscaler/${local.cluster_name}" = "owned"
    }
  )

  depends_on = [
    aws_iam_role_policy_attachment.node_AmazonEKSWorkerNodePolicy,
    aws_iam_role_policy_attachment.node_AmazonEC2ContainerRegistryReadOnly,
    aws_iam_role_policy_attachment.node_AmazonEKS_CNI_Policy,
    aws_iam_openid_connect_provider.oidc
  ]

  lifecycle {
    create_before_destroy = true
  }

  # Give AWS enough time to provision or drain nodes during create-before-destroy replacements.
  # Default timeouts are often too short when replacing a large node group.
  timeouts {
    create = "30m"
    update = "30m"
    delete = "30m"
  }
}

# -------------------------------
# EBS CSI Driver IRSA role (reuse existing module)
# module expects an OIDC provider ARN
# -------------------------------

module "ebs_csi_driver_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.48"

  role_name_prefix              = "${local.cluster_name}-ebs-csi-"
  role_permissions_boundary_arn = local.permissions_boundary

  attach_ebs_csi_policy = true

  oidc_providers = {
    main = {
      provider_arn               = aws_iam_openid_connect_provider.oidc.arn
      namespace_service_accounts = ["kube-system:ebs-csi-controller-sa"]
    }
  }

  tags = local.common_tags
}

# -------------------------------
# Cluster Autoscaler IRSA role (#1.6)
# Lets the cluster-autoscaler pod (kube-system:cluster-autoscaler) resize the
# node group's Auto Scaling group via IRSA — no static node creds. The scoped
# policy (attach_cluster_autoscaler_policy) is restricted to this cluster's ASGs.
# The role ARN is exported (outputs.tf) and annotated onto the autoscaler SA.
# -------------------------------
module "cluster_autoscaler_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts-eks"
  version = "~> 5.48"

  role_name_prefix                 = "${local.cluster_name}-ca-"
  role_permissions_boundary_arn    = local.permissions_boundary
  attach_cluster_autoscaler_policy = true
  cluster_autoscaler_cluster_names = [local.cluster_name]

  oidc_providers = {
    main = {
      provider_arn = aws_iam_openid_connect_provider.oidc.arn
      # Deployed by the common-services Helm release into its own namespace
      # (cluster-wide RBAC is granted via ClusterRole, so it still scales the
      # whole cluster). Keep this in sync with the helm SA name/namespace.
      namespace_service_accounts = ["common-services:cluster-autoscaler"]
    }
  }

  tags = local.common_tags
}

# -------------------------------
# EKS Add-on: AWS EBS CSI Driver
# Installs the aws-ebs-csi-driver addon and binds it to the IRSA role
# -------------------------------

data "aws_eks_addon_version" "ebs_csi" {
  addon_name         = "aws-ebs-csi-driver"
  kubernetes_version = var.cluster_version
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name = aws_eks_cluster.cluster.name
  addon_name   = "aws-ebs-csi-driver"

  # Use the IRSA role created above for the controller service account
  service_account_role_arn = module.ebs_csi_driver_irsa.iam_role_arn

  addon_version = coalesce(var.ebs_csi_addon_version, data.aws_eks_addon_version.ebs_csi.version)

  # Ensure the addon can reconcile any existing resources
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = local.common_tags

  depends_on = [
    module.ebs_csi_driver_irsa,
    aws_eks_cluster.cluster,
    aws_eks_node_group.default
  ]
}

# -------------------------------
# Core EKS add-ons, on the default version for the cluster version
# -------------------------------

data "aws_eks_addon_version" "core" {
  for_each           = toset(["vpc-cni", "coredns", "kube-proxy"])
  addon_name         = each.key
  kubernetes_version = var.cluster_version
}

resource "aws_eks_addon" "core" {
  for_each = data.aws_eks_addon_version.core

  cluster_name  = aws_eks_cluster.cluster.name
  addon_name    = each.key
  addon_version = each.value.version

  resolve_conflicts_on_create = "OVERWRITE" # adopts the self-managed install
  resolve_conflicts_on_update = "PRESERVE"
  preserve                    = true # removing the resource leaves the add-on running

  tags = local.common_tags

  depends_on = [aws_eks_node_group.default]
}

# -------------------------------
# CloudWatch Observability (Container Insights)
# -------------------------------

resource "aws_iam_role" "cloudwatch_observability" {
  count = var.enable_cloudwatch_observability ? 1 : 0

  name                 = "${local.cluster_name}-cw-obs-role"
  permissions_boundary = local.permissions_boundary

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Principal = {
          Federated = aws_iam_openid_connect_provider.oidc.arn
        }
        Action = "sts:AssumeRoleWithWebIdentity"
        Condition = {
          StringEquals = {
            "${replace(aws_eks_cluster.cluster.identity[0].oidc[0].issuer, "https://", "")}:sub" = "system:serviceaccount:amazon-cloudwatch:cloudwatch-agent"
            "${replace(aws_eks_cluster.cluster.identity[0].oidc[0].issuer, "https://", "")}:aud" = "sts.amazonaws.com"
          }
        }
      }
    ]
  })

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "cloudwatch_observability_policy" {
  count      = var.enable_cloudwatch_observability ? 1 : 0
  role       = aws_iam_role.cloudwatch_observability[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/CloudWatchAgentServerPolicy"
}

resource "aws_eks_addon" "cloudwatch_observability" {
  count        = var.enable_cloudwatch_observability ? 1 : 0
  cluster_name = aws_eks_cluster.cluster.name
  addon_name   = "amazon-cloudwatch-observability"

  service_account_role_arn    = aws_iam_role.cloudwatch_observability[0].arn
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = local.common_tags

  depends_on = [
    aws_eks_cluster.cluster,
    aws_eks_node_group.default,
    aws_iam_role_policy_attachment.cloudwatch_observability_policy
  ]
}

# Warns (does not fail) when the key is absent from deploy/<instance>/infra.yaml, as it
# is in every per-deployment branch written before the boundary existed. Absent
# silently attaches no boundary, and in an account whose iam:CreateRole grant is
# conditioned on one the next role creation fails with "no identity-based policy
# allows..." — which reads like a missing permission. An explicit "" is silent:
# that is a real choice for an account with no boundary requirement.
check "permissions_boundary_configured" {
  assert {
    condition     = var.permissions_boundary_policy_name != null
    error_message = "aws.permissions_boundary_policy_name is not set in infra.yaml — no permissions boundary will be attached. Set it to your account's boundary policy name, or to \"\" to state explicitly that this account needs none."
  }
}
