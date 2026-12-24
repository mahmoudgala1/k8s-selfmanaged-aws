# Ansible: build the Kubernetes cluster

These playbooks configure the 7 servers created by Terraform (`../main.tf`) and build the cluster:
a 3-node external etcd cluster, 2 control planes behind an internal NLB, and 2 workers.
They automate the manual steps from the project guide.

Ansible runs **on your own machine**. The servers are in private subnets, so it reaches them by
jumping through the bastion host, which only forwards SSH.

```
your machine --SSH--> bastion (public) --SSH--> etcd, control plane and worker nodes (private)
```

## Status

- [ ] `01-prepare-nodes.yml` tested
- [ ] `02-etcd.yml` tested
- [ ] `03-control-plane.yml` tested
- [ ] `04-workers.yml` tested
- [ ] `05-verify.yml` tested
- [ ] `site.yml` builds a working cluster from scratch

## Folder structure

```
ansible/
├── .gitignore                        # keeps .artifacts/ (certificates) out of Git
├── ansible.cfg                       # inventory path and SSH options
├── site.yml                          # runs playbooks 01 to 05 in order
├── inventory/
│   ├── hosts.ini                     # the 7 nodes, grouped by role
│   └── group_vars/
│       ├── all.yml                   # project settings for every host
│       └── k8s.yml                   # how to connect (bastion jump, SSH key)
└── playbooks/
    ├── 01-prepare-nodes.yml
    ├── 02-etcd.yml
    ├── 03-control-plane.yml
    ├── 04-workers.yml
    ├── 05-verify.yml
    └── templates/
        ├── etcd-kubeadm.yaml.j2      # config for each etcd member
        ├── kubeadm-config.yaml.j2    # cluster config: NLB endpoint, external etcd
        └── kubelet-etcd.yaml.j2      # kubelet config for the etcd nodes
```

## Prerequisites

- Infrastructure created with Terraform (`terraform apply` in the repo root), then about 5 minutes for the servers to boot
- Linux, macOS or WSL on your machine (Ansible does not run natively on Windows)
- The private key of the EC2 key pair used by Terraform (`key_name`, default `vockey`)
- Ansible installed with its collections:

```bash
pip install ansible
```

`pip install ansible` includes the `ansible.posix` and `community.general` modules the playbooks use.
Installing only `ansible-core` is not enough.

## Configuration

Set three environment variables before running anything:

```bash
export BASTION_IP=$(terraform output -raw bastion_public_ip)
export API_ENDPOINT=$(terraform output -raw api_endpoint)
export SSH_KEY=~/.ssh/labsuser.pem
chmod 400 $SSH_KEY
```

| Variable | Used for | Where it is read |
|---|---|---|
| `BASTION_IP` | The jump host for SSH | `inventory/group_vars/k8s.yml` |
| `SSH_KEY` | Private key for the bastion and the nodes | `inventory/group_vars/k8s.yml` |
| `API_ENDPOINT` | NLB address and port of the API server (`dns:6443`) | `inventory/group_vars/all.yml` |

Set them again in every new terminal. The bastion's public IP changes if you stop and start it.

### Inventory

`inventory/hosts.ini` lists the nodes with the fixed private IPs from `main.tf`:

| Group | Nodes | IPs |
|---|---|---|
| `etcd` | etcd-1, etcd-2, etcd-3 | 10.0.1.10, 10.0.2.10, 10.0.3.10 |
| `control_plane` | cp-1, cp-2 | 10.0.1.20, 10.0.2.20 |
| `workers` | worker-1, worker-2 | 10.0.1.30, 10.0.2.31 |
| `k8s` | all of the above | |

If you change the IPs or `worker_count` in Terraform, change `hosts.ini` to match.

### Variables

| File | Applies to | Holds |
|---|---|---|
| `inventory/group_vars/all.yml` | every host | `k8s_repo_version`, `pod_cidr`, `calico_version`, `api_endpoint`, `etcd_initial_cluster`, `etcd_certs`, `artifacts_dir` |
| `inventory/group_vars/k8s.yml` | hosts in the `k8s` group | the bastion jump and SSH key settings |

## Run

Run everything from inside the `ansible/` folder.

```bash
cd ansible
ansible all -m ping                       # every node should answer "pong"
ansible-playbook site.yml                 # build the whole cluster
```

The first time, run one stage at a time and check each result:

```bash
ansible-playbook playbooks/01-prepare-nodes.yml
ansible-playbook playbooks/02-etcd.yml
ansible-playbook playbooks/03-control-plane.yml
ansible-playbook playbooks/04-workers.yml
ansible-playbook playbooks/05-verify.yml
```

Useful options:

```bash
ansible-playbook playbooks/01-prepare-nodes.yml --syntax-check
ansible-playbook playbooks/01-prepare-nodes.yml --check       # dry run
ansible-playbook playbooks/01-prepare-nodes.yml --limit etcd  # one group only
ansible-playbook site.yml -v                                  # more detail (-vvv for SSH debugging)
```

The playbooks are idempotent. Each task checks the current state first, so a second run should show
almost no `changed` tasks, and you can re-run after fixing an error.

## Playbooks

### 01-prepare-nodes.yml (all 7 nodes)

Prepares every server for Kubernetes.

- Sets the hostname
- Turns swap off now and after reboot
- Loads the `overlay` and `br_netfilter` kernel modules
- Sets `ip_forward` and `bridge-nf-call-iptables`
- Installs containerd and networking tools, and switches containerd to the systemd cgroup driver
- Adds the Kubernetes package repository and installs `kubelet`, `kubeadm`, `kubectl` and `cri-tools`
- Points `crictl` at containerd and prints the `kubeadm` version on each node

### 02-etcd.yml (etcd nodes, then cp-1)

Builds the 3-node external etcd cluster.

1. Configures kubelet on the etcd nodes to run static pods (they are not cluster nodes).
2. Creates the etcd CA on etcd-1 and copies it to etcd-2 and etcd-3.
3. Creates each member's certificates and starts etcd from a generated manifest.
4. Waits until all members are healthy and prints the member table (leader, raft term, DB size).
5. Copies the CA and the API server's etcd client certificate to cp-1.

### 03-control-plane.yml (cp-1, then cp-2)

1. Checks that `API_ENDPOINT` is set and the etcd client certificates exist on cp-1.
2. Writes the kubeadm config (NLB as `controlPlaneEndpoint`, external etcd endpoints).
3. Runs `kubeadm init --upload-certs` on cp-1 and gives your login user `kubectl` access.
4. Installs Calico with VXLAN encapsulation.
5. Creates a join command and certificate key, then joins cp-2 as an extra control plane.

### 04-workers.yml (workers)

Creates a fresh join command, joins both workers, and labels them with the `worker` role.

### 05-verify.yml (etcd-1, cp-1)

Asserts etcd has 3 members and exactly 1 leader, waits for all nodes to be `Ready`,
checks the node count, and prints the nodes, the system pods and the API readiness checks.

## Templates

| Template | Used by | Filled with |
|---|---|---|
| `etcd-kubeadm.yaml.j2` | 02 | each etcd node's name and IP, plus the full member list |
| `kubelet-etcd.yaml.j2` | 02 | a fixed kubelet config for stand-alone static pods |
| `kubeadm-config.yaml.j2` | 03 | the NLB address, pod CIDR and the etcd endpoints |

## Verify manually

On a control plane (connect through the bastion):

```bash
kubectl get nodes -o wide        # 4 nodes, all Ready
kubectl get pods -A              # coredns, calico, kube-proxy, apiserver, scheduler, controller-manager
```

There are no etcd pods in the list, because etcd runs outside the cluster on its own nodes.

## Security notes

- **`.artifacts/`**: while playbook 02 runs, the etcd CA key and client key pass through
  `ansible/.artifacts/` on your machine. It is in `.gitignore`. Never commit it, and delete it when you finish.
- **`host_key_checking = False`** and the `UserKnownHostsFile=/dev/null` options are for a lab where servers are
  recreated often. Do not use them in production.
- Set Terraform's `admin_cidr` to your own IP (`x.x.x.x/32`) instead of the default `0.0.0.0/0`.
- Keep the SSH private key out of the repository. The repo root `.gitignore` should include `*.pem`.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `ping` fails or hangs | Wrong `BASTION_IP`, key, or `admin_cidr` blocks your IP | Test: `ssh -i $SSH_KEY ec2-user@$BASTION_IP`, then hop to a node |
| `Could not find or access ... .j2` | Template missing or misnamed | Keep the three files in `playbooks/templates/` with the `.j2` ending |
| `'api_endpoint' is undefined` or the assert fails | `API_ENDPOINT` not exported | `export API_ENDPOINT=$(terraform output -raw api_endpoint)` |
| `k8s_repo_version is undefined` | `inventory/group_vars/all.yml` missing | Restore it next to `hosts.ini` |
| `couldn't resolve module/action 'ansible.posix.sysctl'` | Only `ansible-core` installed | `pip install ansible` |
| 02 waits a long time on "Wait until every etcd member is healthy" | etcd image still pulling, or port 2380 blocked | Check security groups and `journalctl -u kubelet` on the etcd node |
| 03 `kubeadm init` times out | NLB target not healthy yet, or etcd unreachable | Check NLB target health and that cp-1 can reach etcd on 2379 |
| Calico manifest download fails | No outbound internet from cp-1 | Check the NAT gateway and route table |
| Join fails with an expired token or key | Token (24 h) or certificate key (2 h) expired | Run `03` or `04` again to create new ones |

To start over, run `terraform destroy` and `terraform apply`, or run `kubeadm reset -f` on a node and delete its
`/etc/kubernetes` and `/var/lib/etcd` folders.

## Next steps

- Deploy the three-tier application (Deployments, StatefulSet, Secrets, Ingress, Network Policies, RBAC)
- Scheduled etcd snapshots copied to S3
- Convert the playbooks into roles
