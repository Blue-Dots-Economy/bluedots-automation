locals {
  name = "${var.building_block}-${var.environment}-pritunl"
  common_tags = {
    Environment   = var.environment
    BuildingBlock = var.building_block
    ManagedBy     = "Terraform"
    CloudProvider = "AWS"
  }

  # Public SSH keys for the one-time Pritunl setup shell (ubuntu user). Public keys
  # only — private keys stay with each owner and never enter Terraform state.
  authorized_keys_block = join("\n", var.authorized_keys)

  # The VPC CIDR is always an admin source: once you are on the VPN the Pritunl host's private
  # IP is routed to your laptop, so SSH and the admin UI stay reachable from home without any
  # public CIDR on the list. distinct() keeps the rule clean if someone also lists the VPC.
  admin_cidrs = distinct(concat(var.admin_ingress_cidrs, [var.vpc_cidr]))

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

# Ubuntu 22.04 LTS — Pritunl has official apt packages for Ubuntu Jammy
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

# ── Security Group ──────────────────────────────────────────────────────────────

resource "aws_security_group" "pritunl" {
  name = "${local.name}-sg"
  # DO NOT EDIT this description to reflect the split below. `description` on an
  # aws_security_group is ForceNew — AWS has no API to change it — so touching the string
  # plans a destroy+create of the SG, which fails with DependencyViolation while the Pritunl
  # instance still references it. The ingress rules are the only thing that should ever change
  # here, and rule changes are pure in-place updates.
  description = "Pritunl VPN: SSH 22 + OpenVPN 1194 (UDP+TCP) + web admin TCP 443"
  vpc_id      = var.vpc_id

  # Two separate source lists, because these ports are two different things.
  #
  # 1194 (var.vpn_ingress_cidrs, default open) is the VPN front door. Pritunl authenticates
  # every connection with a per-user client certificate, so the source IP is not what keeps
  # strangers out — the certificate is. Gating it on a source IP stops nobody holding a stolen
  # cert and locks out everyone on a home/mobile/hotel connection, whose ISP lease moves. Even
  # a fixed "office" IP drifts; this repo had three different ones across three env dirs.
  #
  # 22 and 443 (var.admin_ingress_cidrs, default: VPC only) are the admin surface — a shell on
  # the VPN host and the UI that mints user certificates. Those stay closed. var.vpc_cidr is
  # always appended, so an admin already on the VPN reaches both on the instance's PRIVATE IP;
  # the only reason to list a public CIDR is the one-time bootstrap before the first VPN user
  # exists (or recover by widening the SG in the AWS console, which is not VPN-gated).
  ingress {
    description = "SSH for one-time Pritunl setup (pritunl setup-key / default-password). Key-auth only."
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = local.admin_cidrs
  }

  ingress {
    description = "OpenVPN over UDP (default, fastest)"
    from_port   = 1194
    to_port     = 1194
    protocol    = "udp"
    cidr_blocks = var.vpn_ingress_cidrs
  }

  ingress {
    description = "OpenVPN over TCP (fallback for networks that drop UDP)"
    from_port   = 1194
    to_port     = 1194
    protocol    = "tcp"
    cidr_blocks = var.vpn_ingress_cidrs
  }

  ingress {
    description = "Pritunl web admin UI"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = local.admin_cidrs
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "${local.name}-sg" })
}

# ── IAM ─────────────────────────────────────────────────────────────────────────

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
    actions = ["sts:AssumeRole"]
  }
}

resource "aws_iam_role" "pritunl" {
  name                 = "${local.name}-role"
  permissions_boundary = local.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.ec2_assume_role.json
  tags                 = local.common_tags
}

# Allow the VPN server to describe EKS clusters (for kubeconfig generation on the host)
resource "aws_iam_role_policy" "eks_describe" {
  name = "${local.name}-eks-describe"
  role = aws_iam_role.pritunl.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["eks:DescribeCluster", "eks:ListClusters"]
      Resource = "arn:${data.aws_partition.current.partition}:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:cluster/*"
    }]
  })
}

resource "aws_iam_instance_profile" "pritunl" {
  name = "${local.name}-profile"
  role = aws_iam_role.pritunl.name
  tags = local.common_tags
}

# ── EC2 Instance ────────────────────────────────────────────────────────────────

resource "aws_instance" "pritunl" {
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.instance_type
  subnet_id                   = var.public_subnet_id
  key_name                    = var.key_name
  vpc_security_group_ids      = [aws_security_group.pritunl.id]
  iam_instance_profile        = aws_iam_instance_profile.pritunl.name
  associate_public_ip_address = false # EIP is used; prevent a redundant random public IP

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 20
    encrypted             = true
    delete_on_termination = true
  }

  # Non-indented heredoc: lines written verbatim so the shebang stays at column 0 AND
  # the injected authorized_keys land at column 0 (sshd ignores keys with leading space).
  user_data = <<EOF
#!/bin/bash
set -euxo pipefail
curl -fsSL https://www.mongodb.org/static/pgp/server-7.0.asc | gpg --dearmor -o /usr/share/keyrings/mongodb-server-7.0.gpg
echo "deb [ signed-by=/usr/share/keyrings/mongodb-server-7.0.gpg ] https://repo.mongodb.org/apt/ubuntu jammy/mongodb-org/7.0 multiverse" > /etc/apt/sources.list.d/mongodb-org-7.0.list
curl -fsSL https://raw.githubusercontent.com/pritunl/pgp/master/pritunl_repo_pub.asc | gpg --dearmor -o /usr/share/keyrings/pritunl.gpg
echo "deb [ signed-by=/usr/share/keyrings/pritunl.gpg ] https://repo.pritunl.com/stable/apt jammy main" > /etc/apt/sources.list.d/pritunl.list
apt-get update -y
apt-get install -y mongodb-org pritunl
systemctl enable mongod pritunl
systemctl start mongod pritunl
install -d -m 700 -o ubuntu -g ubuntu /home/ubuntu/.ssh
cat >> /home/ubuntu/.ssh/authorized_keys <<'KEYS'
${local.authorized_keys_block}
KEYS
chmod 600 /home/ubuntu/.ssh/authorized_keys
chown ubuntu:ubuntu /home/ubuntu/.ssh/authorized_keys
EOF

  tags = merge(local.common_tags, { Name = local.name })

  depends_on = [
    aws_iam_role_policy.eks_describe,
  ]

  # The instance sits in a public subnet, so AWS auto-assigns a public IP at launch
  # This VPN host is STATEFUL — the Pritunl org/user/server config lives in MongoDB on its
  # root volume, set up by hand. So it must NEVER be auto-replaced by day-2 applies:
  #   - associate_public_ip_address: public subnet forces true vs. our false → drift.
  #   - ami: data.aws_ami uses most_recent, so a new Ubuntu release would change the AMI id,
  #     which is ForceNew → instance replacement (this exact thing wiped the config once).
  # Ignoring both means a plain apply only ever updates the SG/tags in place. To intentionally
  # move to a newer AMI, do it deliberately (fresh instance + re-run Pritunl setup).
  lifecycle {
    ignore_changes = [associate_public_ip_address, ami, user_data]
  }
}

# ── Elastic IP ──────────────────────────────────────────────────────────────────

resource "aws_eip" "pritunl" {
  domain = "vpc"
  tags   = merge(local.common_tags, { Name = "${local.name}-eip" })
}

resource "aws_eip_association" "pritunl" {
  instance_id   = aws_instance.pritunl.id
  allocation_id = aws_eip.pritunl.id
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
