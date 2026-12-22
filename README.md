# aws-kubeadm-ha-cluster

![Architecture](docs/images/k8s-aws-architecture-animated.svg)

A self-managed, highly available Kubernetes cluster on AWS EC2, built **without EKS**.
The control plane is split the way EKS does it: **2 API servers + 3 external etcd nodes**, with workers on separate machines.
The infrastructure is created with Terraform and the cluster is bootstrapped with `kubeadm`.

## Status

| Part | Status |
|---|---|
| AWS infrastructure (Terraform) | Done |
| Cluster build with kubeadm (external etcd, HA API, Calico) | Done |
| Failure tests and etcd backup | Done |
| Ansible automation of node setup and installation | In progress |
| Three-tier app (frontend, backend, database) with StatefulSet, ConfigMaps, Secrets, affinity, Ingress, Network Policies, RBAC | Planned |

## Architecture

| Component | Count | Type | Role |
|---|---|---|---|
| etcd | 3 | t3.small | Cluster database; Raft keeps a majority (2 of 3) |
| Control plane | 2 | t3.medium | API server, scheduler, controller manager |
| Worker | 2 | t3.medium | Runs application pods |
| Internal NLB | 1 | network | One address (`:6443`) for both API servers |
| Public ALB | 1 | application | HTTP entry point, forwards to NodePort `31080` |
| NAT gateway | 1 | | Outbound internet for private servers |

- One VPC (`10.0.0.0/16`) across 3 Availability Zones.
- All 7 servers are in private subnets. Only the ALB is public.
- Administration through AWS Systems Manager Session Manager: no SSH key, port 22 closed.

## Stack

- AWS: VPC, EC2, ALB, NLB, NAT gateway, Systems Manager
- Terraform
- Amazon Linux 2023, containerd
- Kubernetes v1.37 (kubeadm), Calico (VXLAN)

## Prerequisites

- An AWS account and credentials configured (`aws sts get-caller-identity` works)
- Terraform installed

## Deploy

### 1. Create the infrastructure

```bash
terraform init
terraform plan
terraform apply
terraform output
```

Wait about 10 minutes. On first boot each server disables swap, loads kernel modules, installs containerd and the Kubernetes tools, then reboots.

### 2. Build the cluster

Connect to servers with **EC2 > Connect > Session Manager**, then `sudo -i`. Full commands and explanations are in `docs/k8s-on-ec2-guide.pdf`.

1. Check that all servers finished setup (`cloud-init status`).
2. On the etcd nodes: configure kubelet to run static pods.
3. On etcd-1: create the etcd CA and copy it to etcd-2 and etcd-3.
4. On each etcd node: create certificates and start etcd.
5. Verify 3 members and 1 leader (`etcdctl endpoint status --cluster`).
6. Copy the etcd client certificates to cp-1.
7. On cp-1: `kubeadm init` with the NLB as endpoint and external etcd.
8. Install Calico.
9. `kubeadm join` cp-2 (control plane) and both workers.
10. Verify: `kubectl get nodes` shows 4 `Ready` nodes.


## Network and ports

| Port | Used for | Allowed from |
|---|---|---|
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
terraform destroy
```

In sandbox environments everything is deleted when the session ends. Delete `terraform.tfstate` before starting a new session.
