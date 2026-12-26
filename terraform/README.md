# Terraform: AWS infrastructure

Creates all the AWS infrastructure for the self-managed Kubernetes cluster: network, security groups,
8 EC2 instances, an internal NLB for the API server, a public ALB for applications and a bastion host.
Nothing in this folder installs Kubernetes. The cluster is built afterwards with [Ansible](../ansible/README.md).

![Architecture](../docs/images/aws/k8s-aws-architecture-animated.svg)

## What it creates

| Area | Resources |
|---|---|
| Network | 1 VPC (`10.0.0.0/16`), 3 private subnets (one per AZ), 2 public subnets, Internet gateway, 1 NAT gateway with an Elastic IP, public and private route tables |
| Servers | 3 etcd (`t3.small`), 2 control planes (`t3.medium`), 2 workers (`t3.medium`), 1 bastion (`t3.micro`) |
| Load balancers | Internal NLB for the API server (`:6443`), public ALB for apps (`:80` forwards to NodePort `31080`) |
| Security | Security groups for bastion, ALB, etcd, control plane and workers, with one rule per allowed flow |
| Access | EC2 key pair for SSH, the existing `LabInstanceProfile` for Systems Manager |

Servers use the latest Amazon Linux 2023 AMI (read from an AWS public SSM parameter) and a 30 GB `gp2` root disk.

### Server layout

| Name | Role | Private IP | AZ | Type |
|---|---|---|---|---|
| etcd-1, etcd-2, etcd-3 | etcd | 10.0.1.10, 10.0.2.10, 10.0.3.10 | a, b, c | t3.small |
| cp-1, cp-2 | control plane | 10.0.1.20, 10.0.2.20 | a, b | t3.medium |
| worker-1, worker-2 | worker | 10.0.1.30, 10.0.2.31 | a, b | t3.medium |
| bastion | SSH jump host | public IP (changes on restart) | a | t3.micro |

All servers except the bastion are in private subnets. The IPs are fixed because etcd certificates and the
Ansible inventory depend on them.

## Prerequisites

- Terraform 1.x and AWS credentials (`aws sts get-caller-identity` works)
- An existing EC2 key pair in the region (the AWS Academy sandbox provides `vockey`)
- Tested in the AWS Academy sandbox: `us-east-1` only, instance types up to `t3.medium`, `gp2` disks up to 35 GB,
  at most 9 running instances (this uses 8), and no permission to create IAM roles

## Usage

```bash
cd terraform
terraform init
terraform validate
terraform plan
terraform apply
terraform output
```

Wait about 5 minutes after `apply` for the servers to boot, then continue with the Ansible README.

### Variables

| Variable | Default | Meaning |
|---|---|---|
| `region` | `us-east-1` | AWS region |
| `worker_count` | `2` | Number of workers (spread over the AZs) |
| `node_port` | `31080` | NodePort the ALB forwards to. Your Service or ingress controller must use the same port |
| `key_name` | `vockey` | Existing EC2 key pair for SSH |
| `admin_cidr` | `0.0.0.0/0` | Address allowed to SSH to the bastion. **Set this to your own `x.x.x.x/32`** |
| `setup_in_user_data` | `false` | `false`: servers only get a hostname and Ansible configures them. `true`: the first-boot script installs containerd and the Kubernetes tools (manual build path) |

Example:

```bash
terraform apply -var admin_cidr="203.0.113.5/32" -var worker_count=2
```

### Outputs

| Output | Meaning |
|---|---|
| `bastion_public_ip` | Public address of the bastion |
| `bastion_ssh` | SSH command template for the bastion |
| `ansible_env` | The `export` lines Ansible needs |
| `api_endpoint` | NLB address and port of the API server (`dns:6443`) |
| `app_url` | Public address of the ALB |
| `private_ips` | Private IP of each server |
| `instance_ids` | Instance ID of each server |

## Deployed resources (AWS console)

What `terraform apply` created, as it appears in the AWS console.

### Network

**VPC**

<img src="../docs/images/aws/k8s-vpc.png" alt="VPC" width="900">

`k8s-lab` with the CIDR `10.0.0.0/16`.

**Subnets**

<img src="../docs/images/aws/k8s-subnets.png" alt="Subnets" width="900">

5 subnets: 3 private (one per AZ) and 2 public.

**Internet gateway**

<img src="../docs/images/aws/k8s-igw.png" alt="Internet gateway" width="900">

Attached to the VPC. Public subnets route to it.

**NAT gateway**

<img src="../docs/images/aws/k8s-nat.png" alt="NAT gateway" width="900">

One NAT gateway with an Elastic IP, in the first public subnet. It gives the private servers outbound internet access.

**Route tables**

<img src="../docs/images/aws/k8s-rt.png" alt="Route tables" width="900">

The public table sends `0.0.0.0/0` to the Internet gateway and the private table sends it to the NAT gateway.

### Security

**Security groups**

<img src="../docs/images/aws/k8s-sg.png" alt="Security groups" width="900">

One group per role: bastion, ALB, etcd, control plane and worker.

**Key pair**

<img src="../docs/images/aws/k8s-key.png" alt="Key pair" width="900">

The EC2 key pair used for SSH to the bastion and the nodes.

### Compute

**Instances**

<img src="../docs/images/aws/k8s-nodes.png" alt="Instances" width="900">

8 instances: etcd-1, etcd-2, etcd-3, cp-1, cp-2, worker-1, worker-2 and the bastion.

### Load balancing

**Load balancers**

<img src="../docs/images/aws/k8s-lb.png" alt="Load balancers" width="900">

`k8s-api` is the internal Network Load Balancer for the API server (`:6443`). `k8s-app` is the internet-facing Application Load Balancer (`:80`).

**Target groups**

<img src="../docs/images/aws/k8s-tg.png" alt="Target groups" width="900">

`k8s-api` targets the two control planes on TCP 6443. `k8s-app` targets the workers on NodePort 31080.

> Before publishing screenshots, check them for anything private: the AWS account ID, public IP addresses and any key names you would rather not share.

## Network rules

| Rule | Port | Allowed from |
|---|---|---|
| ALB listener | TCP 80 | Internet |
| Bastion | TCP 22 | `admin_cidr` |
| SSH to nodes | TCP 22 | bastion group |
| API server | TCP 6443 | the VPC (through the NLB) |
| etcd client | TCP 2379 | control planes |
| etcd peer (Raft) | TCP 2379-2380 | etcd nodes |
| kubelet | TCP 10250 | control planes |
| Calico BGP | TCP 179 | control planes and workers |
| Calico VXLAN | UDP 4789 | control planes and workers |
| App NodePort | TCP `node_port` | the ALB group only |

All security groups allow outbound traffic. Private servers reach the internet through the NAT gateway.

## Cost and cleanup

The NAT gateway and both load balancers bill hourly while they exist, even if all servers are stopped.

```bash
terraform destroy
```

## Files

| File | Purpose |
|---|---|
| `main.tf` | Everything above, in one file |
| `.terraform.lock.hcl` | Pins the provider version (commit it) |
| `terraform.tfstate*` | Local state. **Never commit it** |
