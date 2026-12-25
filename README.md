# aws-kubeadm-ha-cluster

![Architecture](docs/images/aws/k8s-aws-architecture-animated.svg)

A self-managed, highly available Kubernetes cluster on AWS EC2, built **without EKS**, with a three-tier
application deployed on top of it.

The control plane is split the way EKS does it: **2 API servers + 3 external etcd nodes**, with workers on separate machines.
Everything is automated in three layers:

| Layer | Tool | What it does | Docs |
|---|---|---|---|
| Infrastructure | Terraform | VPC, subnets, NAT, security groups, 8 EC2 instances, NLB, ALB, bastion | [terraform/](terraform/README.md) |
| Cluster | Ansible + kubeadm | Prepares nodes, builds etcd, control planes and workers | [ansible/](ansible/README.md) |
| Application | kubectl and YAML | Frontend, backend and database tiers, storage, Ingress, NetworkPolicies, RBAC | [k8s/](k8s/README.md) |

## Repository layout

```
.
├── README.md
├── terraform/                  # AWS infrastructure
│   ├── main.tf
│   └── README.md
├── ansible/                    # cluster build, run from your machine
│   ├── site.yml
│   ├── inventory/
│   ├── playbooks/
│   └── README.md
├── k8s/                        # application manifests
│   ├── namespace.yaml
│   ├── ingress.yaml
│   ├── frontend/  backend/  database/
│   ├── network-policies/
│   ├── roles/  cluster-roles/
│   └── README.md
└── docs/
    ├── k8s-on-ec2-guide.pdf    # manual step-by-step build and explanations
    └── images/
        ├── aws/                # AWS architecture diagrams
        └── k8s/                # application diagram
```

## Architecture

| Component | Count | Type | Role |
|---|---|---|---|
| etcd | 3 | t3.small | Cluster database; Raft keeps a majority (2 of 3) |
| Control plane | 2 | t3.medium | API server, scheduler, controller manager |
| Worker | 2 | t3.medium | Runs application pods |
| Bastion host | 1 | t3.micro | SSH jump host into the private subnets |
| Internal NLB | 1 | network | One address (`:6443`) for both API servers |
| Public ALB | 1 | application | HTTP entry point, forwards to NodePort `31080` |
| NAT gateway | 1 | | Outbound internet for private servers |

- One VPC (`10.0.0.0/16`) across 3 Availability Zones, with 3 private and 2 public subnets.
- The 7 cluster servers are in private subnets. Only the ALB and the bastion are public.
- **Access:** Ansible runs on your own machine and reaches the private nodes through the bastion (SSH jump host).
  Port 22 is open only to the bastion, and the bastion only to your IP (`admin_cidr`).
  Systems Manager Session Manager is available as an optional browser shell.

## Application

![Application architecture](docs/images/k8s/k8s-app-architecture.svg)

A three-tier application in its own namespace:

- **Frontend:** Deployment, Service, ConfigMap, and a PersistentVolume with its claim
- **Backend:** Deployment, Service and Secret
- **Database:** StatefulSet, Service and Secret
- **Ingress:** routes outside traffic through the ALB to the frontend
- **NetworkPolicies:** default deny, DNS allowed, and only frontend to backend and backend to database allowed (7 policies)
- **RBAC:** a namespaced Role and RoleBinding, plus a ClusterRole and ClusterRoleBinding for PersistentVolumes

```
Users -> ALB -> Ingress -> frontend -> backend -> database
```

Details, apply order and troubleshooting are in [k8s/README.md](k8s/README.md).

## Stack

- **AWS:** VPC, EC2, ALB, NLB, NAT gateway, Systems Manager
- **Infrastructure as code:** Terraform
- **Configuration management:** Ansible
- **Kubernetes:** v1.37 with kubeadm, containerd, Calico (VXLAN), external etcd
- **OS:** Amazon Linux 2023

## Quick start

Prerequisites: an AWS account with credentials configured, Terraform, and Ansible on your machine
(`pip install ansible`). Tested in the AWS Academy sandbox (`us-east-1`, up to `t3.medium`, no IAM role creation).

```bash
# 1. Infrastructure
cd terraform
terraform init
terraform apply -var admin_cidr="<your-ip>/32"

# 2. Connection settings for Ansible
export BASTION_IP=$(terraform output -raw bastion_public_ip)
export API_ENDPOINT=$(terraform output -raw api_endpoint)
export SSH_KEY=~/.ssh/labsuser.pem

# 3. Build the cluster (wait about 5 minutes after apply)
cd ../ansible
ansible all -m ping
ansible-playbook site.yml

# 4. Deploy the application (from a control plane; see k8s/README.md for the full order)
kubectl apply -f namespace.yaml
```

When it works, `kubectl get nodes` shows 4 `Ready` nodes, and `terraform output app_url` is the public address of the application.

## Network and ports

| Port | Used for | Allowed from |
|---|---|---|
| TCP 22 | SSH to the bastion | `admin_cidr` |
| TCP 22 | SSH to cluster nodes | the bastion only |
| TCP 6443 | API server | VPC (through the NLB) |
| TCP 2379 | etcd client | control planes |
| TCP 2380 | etcd peer (Raft) | etcd nodes |
| TCP 10250 | kubelet | control planes |
| TCP 179, UDP 4789 | Calico BGP, VXLAN | cluster nodes |
| TCP 31080 | app NodePort | ALB only |
| TCP 80 | ALB listener | Internet |

## Tested failure scenarios

- Stop one etcd node: the cluster keeps working and a new leader is elected if needed.
- Stop one control plane: `kubectl` keeps working through the NLB and the other API server.
- Stop one worker: its pods are rescheduled on the other worker.
- etcd backup with `etcdctl snapshot save`.

## Cost and cleanup

The NAT gateway and load balancers bill hourly while they exist, even when servers are stopped.

```bash
cd terraform
terraform destroy
```
