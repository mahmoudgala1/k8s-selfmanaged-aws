# Kubernetes manifests: three-tier application

Manifests for a three-tier application (frontend, backend, database) that runs on the cluster built in
this repository. They use Deployments, a StatefulSet, ConfigMaps, Secrets, a PersistentVolume and claim,
Ingress, NetworkPolicies and RBAC.

![Architecture](../docs/images/k8s/k8s-app-architecture.svg)

## Folder structure

```
k8s/
├── namespace.yaml
├── ingress.yaml
├── frontend/
│   ├── configmap.yaml
│   ├── deployment.yaml
│   ├── pv.yaml
│   ├── pvc.yaml
│   └── service.yaml
├── backend/
│   ├── deployment.yaml
│   ├── secret.yaml
│   └── service.yaml
├── database/
│   ├── secret.yaml
│   ├── service.yaml
│   └── statefulset.yaml
├── network-policies/
│   ├── deny-all.yaml
│   ├── allow-dns.yaml
│   ├── frontend-ingress.yaml
│   ├── frontend-to-backend-egress.yaml
│   ├── frontend-to-backend-ingress.yaml
│   ├── backend-to-db-egress.yaml
│   └── backend-to-db-ingress.yaml
├── roles/
│   ├── phishing-app-role.yaml
│   └── phishing-app-role-binding.yaml
└── cluster-roles/
    ├── clusterrole-pv.yaml
    └── clusterrole-pv-binding.yaml
```

## What each part does

| Folder or file      | Kind                                    | Purpose                                                                                   |
| ------------------- | --------------------------------------- | ----------------------------------------------------------------------------------------- |
| `namespace.yaml`    | Namespace                               | Isolates the application's resources                                                      |
| `ingress.yaml`      | Ingress                                 | Routes outside HTTP traffic to the frontend service                                       |
| `frontend/`         | Deployment, Service, ConfigMap, PV, PVC | The web tier. The ConfigMap holds its configuration, and the PV and claim provide storage |
| `backend/`          | Deployment, Service, Secret             | The API tier. The Secret holds its sensitive settings                                     |
| `database/`         | StatefulSet, Service, Secret            | The data tier. A StatefulSet gives the database a stable identity and storage             |
| `network-policies/` | NetworkPolicy (7)                       | Default deny, then only the traffic paths the application needs (see below)               |
| `roles/`            | Role, RoleBinding                       | Permissions inside the namespace                                                          |
| `cluster-roles/`    | ClusterRole, ClusterRoleBinding         | Permissions on PersistentVolumes, which are cluster-wide                                  |

### Traffic flow

```
Users -> Ingress -> frontend Service -> frontend pods -> backend Service -> backend pods -> database Service -> database pod
```

Each tier is reached through its own Service, so pods can be replaced without changing the address.

### Network policies

Pod networking is open by default. These policies start from "deny everything" and then allow only the
paths in the flow above. Each connection needs two policies, one on the sender (egress) and one on the receiver (ingress).

| Policy                             | Purpose                                                                                                          |
| ---------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `deny-all.yaml`                    | Default deny: blocks all ingress and egress for pods in the namespace                                            |
| `allow-dns.yaml`                   | Lets pods look up service names through the cluster DNS (port 53). Without it nothing can resolve a Service name |
| `frontend-ingress.yaml`            | Lets outside traffic (from the ingress controller) reach the frontend                                            |
| `frontend-to-backend-egress.yaml`  | Lets frontend pods send traffic to the backend                                                                   |
| `frontend-to-backend-ingress.yaml` | Lets backend pods accept traffic from the frontend only                                                          |
| `backend-to-db-egress.yaml`        | Lets backend pods send traffic to the database                                                                   |
| `backend-to-db-ingress.yaml`       | Lets the database accept traffic from the backend only, so the frontend cannot reach it                          |

The purposes above follow the file names. Check the pod selectors and ports inside each file when you change the application.
The cluster's CNI (Calico) is what enforces these policies.

### Scope

- **Namespaced:** Deployments, StatefulSet, Services, ConfigMap, Secrets, PVC, Ingress, NetworkPolicies, Role and RoleBinding.
- **Cluster-scoped:** the PersistentVolume, ClusterRole and ClusterRoleBinding. This is why `cluster-roles/` and `pv.yaml` are outside the namespace in the diagram.

## Prerequisites

- The cluster from the [Ansible README](../ansible/README.md), with `kubectl` working on a control plane
- An ingress controller installed in the cluster. The ALB created by Terraform sends traffic to **NodePort 31080**
  on the workers, so the controller's HTTP NodePort must be `31080` (the `node_port` variable in Terraform)
- Container images that the manifests reference, reachable from the workers

## Deploy

Run from a control plane. Order matters: create the namespace first, then RBAC and storage, then the tiers
from the data layer outwards, and the ingress last.

```bash
kubectl apply -f namespace.yaml
kubectl apply -f cluster-roles/
kubectl apply -f roles/

kubectl apply -f database/
kubectl rollout status statefulset/<database-statefulset-name> -n phishing-app

kubectl apply -f backend/
kubectl apply -f frontend/pv.yaml -f frontend/pvc.yaml -f frontend/configmap.yaml
kubectl apply -f frontend/service.yaml -f frontend/deployment.yaml

kubectl apply -f ingress.yaml

# last: the policies start from deny-all, so apply them once everything else works
kubectl apply -f network-policies/
```

Replace `phishing-app` and the resource names with the values in your manifests (`kubectl get ns` lists the namespace).

## Application in action

The result after deploying the manifests above.

### Screens

<table>
  <tr>
    <td align="center"><img src="../docs/images/k8s/app-screen-1.png" alt="Application screen 1" width="600"><br><sub><b>Screen 1</b><br></sub></td>
    <td align="center"><img src="../docs/images/k8s/app-screen-2.png" alt="Application screen 2" width="600"><br><sub><b>Screen 2</b><br></sub></td>
    <td align="center"><img src="../docs/images/k8s/app-screen-3.png" alt="Application screen 3" width="600"><br><sub><b>Screen 3</b><br></sub></td>
  </tr>
</table>

### Data in the database

![Database table](../docs/images/k8s/database-table.png)

The table shows the data the backend saved in the StatefulSet database, so it survives a pod restart.

## Verify

```bash
kubectl get all -n phishing-app
kubectl get pv,pvc -n phishing-app          # the claim must be Bound
kubectl get ingress -n phishing-app
kubectl get networkpolicy -n phishing-app   # all 7 policies are listed
kubectl describe pod <pod> -n phishing-app  # events show scheduling or image problems
```

Check from the outside with the ALB address:

```bash
curl -i http://<app_url>                   # terraform output app_url
```

Test the network policies. Run these from a pod, using a tool that exists in its image (`curl`, `wget` or `nc`):

| From                  | To               | Expected                |
| --------------------- | ---------------- | ----------------------- |
| Outside (ALB address) | frontend         | works                   |
| frontend pod          | backend Service  | works                   |
| backend pod           | database Service | works                   |
| frontend pod          | database Service | **blocked** (times out) |
| any pod               | a Service name   | resolves (allow-dns)    |

```bash
kubectl exec -n phishing-app <frontend-pod> -- <tool> <database-service>:<port>    # should time out
kubectl exec -n phishing-app <backend-pod> -- <tool> <database-service>:<port>     # should connect
```

