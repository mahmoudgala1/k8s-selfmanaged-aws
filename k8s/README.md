# Kubernetes manifests: three-tier application

Manifests for a three-tier application (frontend, backend, database) that runs on the cluster built in
this repository. They use Deployments, a StatefulSet, ConfigMaps, Secrets, a PersistentVolume and claim,
Ingress and RBAC.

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
├── roles/
│   ├── phishing-app-role.yaml
│   └── phishing-app-role-binding.yaml
└── cluster-roles/
    ├── clusterrole-pv.yaml
    └── clusterrole-pv-binding.yaml
```

## What each part does

| Folder or file | Kind | Purpose |
|---|---|---|
| `namespace.yaml` | Namespace | Isolates the application's resources |
| `ingress.yaml` | Ingress | Routes outside HTTP traffic to the frontend service |
| `frontend/` | Deployment, Service, ConfigMap, PV, PVC | The web tier. The ConfigMap holds its configuration, and the PV and claim provide storage |
| `backend/` | Deployment, Service, Secret | The API tier. The Secret holds its sensitive settings |
| `database/` | StatefulSet, Service, Secret | The data tier. A StatefulSet gives the database a stable identity and storage |
| `roles/` | Role, RoleBinding | Permissions inside the namespace |
| `cluster-roles/` | ClusterRole, ClusterRoleBinding | Permissions on PersistentVolumes, which are cluster-wide |

### Traffic flow

```
Users -> Ingress -> frontend Service -> frontend pods -> backend Service -> backend pods -> database Service -> database pod
```

Each tier is reached through its own Service, so pods can be replaced without changing the address.

### Scope

- **Namespaced:** Deployments, StatefulSet, Services, ConfigMap, Secrets, PVC, Ingress, Role and RoleBinding.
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
```

## Verify

```bash
kubectl get all -n phishing-app
kubectl get pv,pvc -n phishing-app          # the claim must be Bound
kubectl get ingress -n phishing-app
kubectl describe pod <pod> -n phishing-app  # events show scheduling or image problems
```

Check from the outside with the ALB address:

```bash
curl -i http://<app_url>                   # terraform output app_url
```