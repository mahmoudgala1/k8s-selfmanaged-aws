terraform {
  required_providers {
    aws = { source = "hashicorp/aws" }
  }
}

provider "aws" {
  region = var.region
}

variable "region" {
  default = "us-east-1"
}

variable "worker_count" {
  default = 2
}

# NodePort the ALB sends to (your app or Traefik Service)
variable "node_port" {
  default = 31080
}

# Existing EC2 key pair used for SSH (the sandbox provides "vockey")
variable "key_name" {
  default = "vockey"
}

# Who may SSH to the bastion. Set this to your own address, for example "203.0.113.5/32"
variable "admin_cidr" {
  default = "0.0.0.0/0"
}

# false: servers only get their hostname at first boot and Ansible configures them
# true : the first-boot script installs everything (the manual build path)
variable "setup_in_user_data" {
  default = false
}

data "aws_availability_zones" "up" {
  state = "available"
}

# Latest Amazon Linux 2023 AMI, published by AWS
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# ---------- Network ----------
resource "aws_vpc" "k8s" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_hostnames = true
  tags                 = { Name = "k8s-lab" }
}

resource "aws_subnet" "private" {
  count             = 3
  vpc_id            = aws_vpc.k8s.id
  cidr_block        = "10.0.${count.index + 1}.0/24"
  availability_zone = data.aws_availability_zones.up.names[count.index]
  tags              = { Name = "k8s-private-${count.index + 1}" }
}

# An ALB needs public subnets in at least 2 AZs
resource "aws_subnet" "public" {
  count             = 2
  vpc_id            = aws_vpc.k8s.id
  cidr_block        = "10.0.${100 + count.index}.0/24"
  availability_zone = data.aws_availability_zones.up.names[count.index]
  tags = {
    Name                     = "k8s-public-${count.index + 1}"
    "kubernetes.io/role/elb" = "1"
  }
}

resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.k8s.id
}

resource "aws_eip" "nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "nat" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id
  depends_on    = [aws_internet_gateway.igw]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.k8s.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.k8s.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat.id
  }
}

resource "aws_route_table_association" "public" {
  count          = 2
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_route_table_association" "private" {
  count          = 3
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# ---------- Security Groups ----------
resource "aws_security_group" "node" {
  for_each = toset(["cp", "etcd", "worker"])
  name     = "k8s-${each.key}"
  vpc_id   = aws_vpc.k8s.id

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

locals {
  # name = [to, from, protocol, first port, last port]
  rules = {
    etcd_client    = ["etcd", "cp", "tcp", 2379, 2379]
    etcd_self      = ["etcd", "etcd", "tcp", 2379, 2380]
    kubelet_cp     = ["cp", "cp", "tcp", 10250, 10250]
    kubelet_worker = ["worker", "cp", "tcp", 10250, 10250]
    bgp_cp_cp      = ["cp", "cp", "tcp", 179, 179]
    bgp_cp_w       = ["cp", "worker", "tcp", 179, 179]
    bgp_w_cp       = ["worker", "cp", "tcp", 179, 179]
    bgp_w_w        = ["worker", "worker", "tcp", 179, 179]
    vxlan_cp_cp    = ["cp", "cp", "udp", 4789, 4789]
    vxlan_cp_w     = ["cp", "worker", "udp", 4789, 4789]
    vxlan_w_cp     = ["worker", "cp", "udp", 4789, 4789]
    vxlan_w_w      = ["worker", "worker", "udp", 4789, 4789]
  }
}

resource "aws_security_group_rule" "node" {
  for_each                 = local.rules
  type                     = "ingress"
  security_group_id        = aws_security_group.node[each.value[0]].id
  source_security_group_id = aws_security_group.node[each.value[1]].id
  protocol                 = each.value[2]
  from_port                = each.value[3]
  to_port                  = each.value[4]
}

resource "aws_security_group_rule" "api" {
  type              = "ingress"
  security_group_id = aws_security_group.node["cp"].id
  cidr_blocks       = [aws_vpc.k8s.cidr_block]
  protocol          = "tcp"
  from_port         = 6443
  to_port           = 6443
}

# ---------- Bastion host (SSH jump host into the private subnets) ----------
resource "aws_security_group" "bastion" {
  name   = "k8s-bastion"
  vpc_id = aws_vpc.k8s.id

  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.admin_cidr]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# SSH to every cluster node, from the bastion only
resource "aws_security_group_rule" "ssh_from_bastion" {
  for_each                 = toset(["cp", "etcd", "worker"])
  type                     = "ingress"
  security_group_id        = aws_security_group.node[each.key].id
  source_security_group_id = aws_security_group.bastion.id
  protocol                 = "tcp"
  from_port                = 22
  to_port                  = 22
}

# ---------- Servers ----------
locals {
  nodes = merge(
    { for i in range(3) : "etcd-${i + 1}" => { role = "etcd", az = i, ip = "10.0.${i + 1}.10", type = "t3.small" } },
    { for i in range(2) : "cp-${i + 1}" => { role = "cp", az = i, ip = "10.0.${i + 1}.20", type = "t3.medium" } },
    { for i in range(var.worker_count) : "worker-${i + 1}" => { role = "worker", az = i % 3, ip = "10.0.${i % 3 + 1}.${30 + i}", type = "t3.medium" } }
  )

  # Runs once on first boot: prepares every node, then reboots
  setup = <<-EOT
    #!/bin/bash
    set -eux
    swapoff -a
    sed -i '/ swap / s/^/#/' /etc/fstab
    printf 'overlay\nbr_netfilter\n' > /etc/modules-load.d/k8s.conf
    printf 'net.ipv4.ip_forward=1\nnet.bridge.bridge-nf-call-iptables=1\n' > /etc/sysctl.d/k8s.conf
    sed -i 's/^SELINUX=enforcing$/SELINUX=permissive/' /etc/selinux/config

    systemctl disable --now firewalld || true

    dnf upgrade -y
    dnf install -y containerd iptables-nft socat ethtool iproute-tc
    mkdir -p /etc/containerd
    containerd config default > /etc/containerd/config.toml
    sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
    systemctl enable containerd

    cat > /etc/yum.repos.d/kubernetes.repo <<REPO
    [kubernetes]
    name=Kubernetes
    baseurl=https://pkgs.k8s.io/core:/stable:/v1.37/rpm/
    enabled=1
    gpgcheck=1
    gpgkey=https://pkgs.k8s.io/core:/stable:/v1.37/rpm/repodata/repomd.xml.key
    exclude=kubelet kubeadm kubectl cri-tools kubernetes-cni
    REPO
    dnf install -y kubelet kubeadm kubectl cri-tools conntrack-tools --disableexcludes=kubernetes
    systemctl enable kubelet

    reboot
  EOT
}

resource "aws_instance" "node" {
  for_each               = local.nodes
  ami                    = data.aws_ssm_parameter.al2023.value
  instance_type          = each.value.type
  subnet_id              = aws_subnet.private[each.value.az].id
  private_ip             = each.value.ip
  vpc_security_group_ids = [aws_security_group.node[each.value.role].id]
  iam_instance_profile   = "LabInstanceProfile" # existing lab profile
  key_name               = var.key_name
  user_data = var.setup_in_user_data ? replace(local.setup, "set -eux", "set -eux\nhostnamectl set-hostname ${each.key}") : "#!/bin/bash\nhostnamectl set-hostname ${each.key}\n"

  root_block_device {
    volume_size = 30
    volume_type = "gp2"
  }

  tags       = { Name = each.key }
  depends_on = [aws_route_table_association.private, aws_route_table_association.public]

  lifecycle {
    ignore_changes = [ami, user_data]
  }
}

resource "aws_instance" "bastion" {
  ami                         = data.aws_ssm_parameter.al2023.value
  instance_type               = "t3.micro"
  subnet_id                   = aws_subnet.public[0].id
  associate_public_ip_address = true
  key_name                    = var.key_name
  vpc_security_group_ids      = [aws_security_group.bastion.id]
  iam_instance_profile        = "LabInstanceProfile"

  # Only a bridge: Ansible runs on your own machine and jumps through this host
  user_data = "#!/bin/bash\nhostnamectl set-hostname bastion\n"

  root_block_device {
    volume_size = 10
    volume_type = "gp2"
  }

  tags       = { Name = "bastion" }
  depends_on = [aws_internet_gateway.igw, aws_route_table_association.public]

  lifecycle {
    ignore_changes = [ami, user_data]
  }
}

# ---------- Internal NLB for the API server ----------
resource "aws_lb" "api" {
  name                             = "k8s-api"
  internal                         = true
  load_balancer_type               = "network"
  subnets                          = aws_subnet.private[*].id
  enable_cross_zone_load_balancing = true
}

resource "aws_lb_target_group" "api" {
  name               = "k8s-api"
  port               = 6443
  protocol           = "TCP"
  target_type        = "instance"
  vpc_id             = aws_vpc.k8s.id
  preserve_client_ip = false
}

resource "aws_lb_target_group_attachment" "api" {
  for_each         = toset(["cp-1", "cp-2"])
  target_group_arn = aws_lb_target_group.api.arn
  target_id        = aws_instance.node[each.key].id
}

resource "aws_lb_listener" "api" {
  load_balancer_arn = aws_lb.api.arn
  port              = 6443
  protocol          = "TCP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.api.arn
  }
}

# ---------- Public ALB for the apps ----------
resource "aws_security_group" "alb" {
  name   = "k8s-alb"
  vpc_id = aws_vpc.k8s.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = [aws_vpc.k8s.cidr_block]
  }
}

resource "aws_security_group_rule" "alb_to_workers" {
  type                     = "ingress"
  security_group_id        = aws_security_group.node["worker"].id
  source_security_group_id = aws_security_group.alb.id
  protocol                 = "tcp"
  from_port                = var.node_port
  to_port                  = var.node_port
}

resource "aws_lb" "app" {
  name               = "k8s-app"
  load_balancer_type = "application"
  subnets            = aws_subnet.public[*].id
  security_groups    = [aws_security_group.alb.id]
  depends_on         = [aws_internet_gateway.igw]
}

resource "aws_lb_target_group" "app" {
  name     = "k8s-app"
  port     = var.node_port
  protocol = "HTTP"
  vpc_id   = aws_vpc.k8s.id

  health_check {
    path    = "/"
    matcher = "200-404"
  }
}

resource "aws_lb_target_group_attachment" "app" {
  for_each         = toset([for i in range(var.worker_count) : "worker-${i + 1}"])
  target_group_arn = aws_lb_target_group.app.arn
  target_id        = aws_instance.node[each.key].id
}

resource "aws_lb_listener" "app" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

# ---------- Outputs ----------
output "bastion_public_ip" {
  value = aws_instance.bastion.public_ip
}

output "bastion_ssh" {
  value = "ssh -A -i <path-to-${var.key_name}.pem> ec2-user@${aws_instance.bastion.public_ip}"
}

output "ansible_env" {
  value = "export BASTION_IP=${aws_instance.bastion.public_ip} SSH_KEY=<path-to-${var.key_name}.pem>"
}

output "app_url" {
  value = "http://${aws_lb.app.dns_name}"
}

output "api_endpoint" {
  value = "${aws_lb.api.dns_name}:6443"
}

output "private_ips" {
  value = { for name, n in aws_instance.node : name => n.private_ip }
}

output "instance_ids" {
  value = { for name, n in aws_instance.node : name => n.id }
}
