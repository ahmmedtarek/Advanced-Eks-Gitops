# Cluster bootstrap runbook

How the platform components on the EKS cluster were installed, and how to rebuild them from scratch.

Terraform builds the AWS side (VPC, EKS, RDS, ECR, IAM). Everything below is installed **into** the cluster
afterwards, in the order shown, because several pieces depend on each other.

## What installs what

| Component | Installed by | Namespace | Why it exists |
|---|---|---|---|
| VPC CNI, EBS CSI driver, metrics-server | Terraform (`eks-addons` module, EKS add-ons) | `kube-system` | Pod networking and network policies, persistent volumes, HPA metrics |
| AWS Load Balancer Controller (LBC) | Helm | `kube-system` | Turns the `Ingress` into an AWS ALB |
| ArgoCD | Helm | `argocd` | Syncs this repo's manifests into the cluster (GitOps) |
| The application (frontend, backend, ingress, policies) | ArgoCD (`argocd-app.yaml`) | `app` | The workload itself |
| kube-prometheus-stack | Helm | `monitoring` | Prometheus, Alertmanager, Grafana, node and state metrics |

## Prerequisites

`aws` CLI (authenticated), `terraform`, `kubectl`, `helm`, `jq`, and both repos cloned side by side
(`create-rds-secret.sh` expects `../Advanced-Eks-Platform`).

Chart versions are pinned so a rebuild matches what was tested. Read them from the running cluster:

```bash
helm list -A -o json | jq -r '.[] | [.name, .namespace, .chart, .app_version] | @tsv'
```

Then set them once for the commands below:

```bash
export LBC_CHART_VERSION="3.7.1"
export ARGO_CHART_VERSION="10.20.4"
export PROM_CHART_VERSION="94.7.1"
```

## Step 1: Infrastructure (Terraform)

```bash
cd Advanced-Eks-Platform/Terraform/environment/dev
terraform init
terraform apply          # roughly 15 to 25 minutes, most of it EKS
```

Terraform also creates the IAM role `aws-load-balancer-controller` (IRSA) that Step 4 relies on.

## Step 2: Cluster access

```bash
aws eks update-kubeconfig --region eu-north-1 --name devops-eks-cluster
kubectl get nodes        # all nodes Ready
```

Access is granted through an EKS access entry (API authentication mode), also created by Terraform.

## Step 3: Prerequisites the Helm charts expect and editing the confing map

```bash
cd Advanced-Eks-Gitops
kubectl apply -f k8s/namespace/                         # app, argocd, monitoring
kubectl apply -f k8s/sc/                                # StorageClass monitoring-ebs (gp3, encrypted)
kubectl apply -f k8s/RBAC/lbc-service-account.yaml      # service account annotated with the IRSA role
```
### Update RDS Endpoint

After Terraform creates the RDS instance, its endpoint may differ from the previous deployment. The backend ConfigMap must be updated before deploying the application through Argo CD.

1. Navigate to the Terraform dev environment:

```bash
cd Advanced-Eks-Platform/Terraform/environment/dev
```

2. Retrieve the newly created RDS endpoint:

```bash
terraform output -raw db_address
```

3. Open the backend ConfigMap in the GitOps repository:

```bash
cd ../../../../Advanced-Eks-Gitops

nano k8s/configmap/backend-configmap.yaml
```

4. Update the `DB_HOST` value with the endpoint returned by Terraform.

For example:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: backend-config
  namespace: app
data:
  DB_HOST: "NEW_RDS_ENDPOINT"
```

Replace `NEW_RDS_ENDPOINT` with the actual endpoint. Do not include `https://` or a port number; the backend uses PostgreSQL's default port unless `DB_PORT` is explicitly configured.

5. Save the file, commit, and push the change:

```bash
git add k8s/configmap/backend-configmap.yaml

git commit -m "Update RDS endpoint after infrastructure rebuild"

git push origin main
```

6. Verify that Argo CD applies the updated ConfigMap:

```bash
kubectl get configmap backend-config -n app -o yaml
```

**Important:** The RDS endpoint is configuration, not a credential. Database username and password must remain in the Kubernetes Secret `rds-secret`, populated by `bootstrap/create-rds-secret.sh`. Do not store credentials in the ConfigMap or commit them to Git.

The service account is applied by hand because the LBC must exist **before** ArgoCD does. ArgoCD later adopts it
because `k8s/RBAC/` is one of its sources.

## Step 4: AWS Load Balancer Controller

The service account already exists (Step 3), so the chart is told not to create one.
`bootstrap/helm/lbc-values.yaml` holds the settings; the VPC ID changes on every rebuild, so it is looked up live.

```bash
helm repo add eks https://aws.github.io/eks-charts && helm repo update

VPC_ID=$(aws eks describe-cluster --name devops-eks-cluster --region eu-north-1 \
  --query cluster.resourcesVpcConfig.vpcId --output text)

helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system --version "$LBC_CHART_VERSION" \
  -f bootstrap/helm/lbc-values.yaml \
  --set vpcId="$VPC_ID"

kubectl rollout status deploy/aws-load-balancer-controller -n kube-system
```

Wait for the rollout before continuing. While the controller is not ready, its admission webhook can reject
Service creation elsewhere in the cluster.

**Verify:** two `aws-load-balancer-controller` pods are `Running`, and the logs show no `AccessDenied`:

```bash
kubectl logs -n kube-system deploy/aws-load-balancer-controller | tail
```

**How it finds subnets:** the controller discovers them by tag. Public subnets carry
`kubernetes.io/role/elb=1` and private ones `kubernetes.io/role/internal-elb=1`
(set in `Terraform/modules/vpc`).

## Step 5: ArgoCD

Installed with the chart defaults (no custom values needed; the repo is public, so no repository credentials).

```bash
helm repo add argo https://argoproj.github.io/argo-helm && helm repo update

helm upgrade --install argo argo/argo-cd \
  -n argocd --version "$ARGO_CHART_VERSION"

kubectl rollout status deploy/argo-argocd-server -n argocd
```

**Open the UI** (no public ingress, by design):

```bash
kubectl port-forward svc/argo-argocd-server -n argocd 8443:443
# https://localhost:8443   user: admin
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

## Step 6: The application

The backend reads its database credentials from a Secret named `rds-secret`. It is created from the password that
RDS manages in Secrets Manager, so the password never appears in git:

```bash
./bootstrap/create-rds-secret.sh
```

Then register the application with ArgoCD:

```bash
kubectl apply -f bootstrap/argocd-app.yaml
kubectl get application cd -n argocd          # Synced / Healthy after a minute or two
```

`argocd-app.yaml` defines one Application (`cd`) with eight sources (`k8s/deployments`, `ingress`, `namespace`,
`network-policies`, `RBAC`, `service`, `configmap` , `sc`). Automated sync with self-heal is on; pruning is off.

**Images:** the Deployments reference tags in ECR. After a rebuild ECR is empty, so pods show `ImagePullBackOff`
until the CI pipeline pushes images. A re-run on the same commit fails at the GitOps update step (nothing to
commit), so push a new commit first:

```bash
git commit --allow-empty -m "rebuild" && git push      # in Advanced-Eks-Platform
```

**Database host:** `k8s/configmap/backend-configmap.yaml` holds the RDS endpoint. After a rebuild, compare it with
`terraform output db_address` and update the ConfigMap if they differ.

## Step 7: HTTPS and DNS

The ingress (`k8s/ingress/lbc-ingress.yaml`) references an ACM certificate for `www.items.aclclouds.online` in
`eu-north-1`. The certificate and the DNS record are managed by hand, not by Terraform.

1. Reuse the existing certificate (it survives a rebuild), or request a new one and update the ARN in the ingress.
2. Get the new ALB address: `kubectl get ingress -n app`.
3. Point the hostname at it with a CNAME (or alias) record, wherever your DNS is hosted.

## Step 8: Monitoring stack

Installed with `bootstrap/helm/monitoring-values.yaml`: 7-day retention and a 20 GiB gp3 volume for Prometheus
(StorageClass `monitoring-ebs` from Step 3).

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts && helm repo update

helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
  -n monitoring --version "$PROM_CHART_VERSION" \
  -f bootstrap/helm/monitoring-values.yaml
```

**Verify:**

```bash
kubectl get pods -n monitoring                 # Prometheus, Alertmanager, Grafana, operator, exporters Running
kubectl get pvc -n monitoring                  # Bound (Pending is normal until the pod is scheduled)
```

**Open Grafana, Prometheus and Alertmanager** (port-forward only):

```bash
kubectl port-forward svc/prometheus-grafana -n monitoring 3000:80
# http://localhost:3000   user: admin
kubectl get secret prometheus-grafana -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d; echo

kubectl port-forward svc/prometheus-kube-prometheus-prometheus -n monitoring 9090:9090
kubectl port-forward svc/prometheus-kube-prometheus-alertmanager -n monitoring 9093:9093
```

Useful starting dashboards in Grafana: *Kubernetes / Compute Resources / Namespace (Pods)* and *Node Exporter / Nodes*.

## Final check

```bash
kubectl get pods -A                            # everything Running
kubectl get hpa -n app                         # metrics showing values, not <unknown>
kubectl get ingress -n app                     # has an ALB address
```

Open `https://www.items.aclclouds.online`, add an item, and confirm it persists.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Ingress has no address | Check LBC logs. Usual causes: missing subnet tags, wrong IRSA role annotation, or the LBC not ready yet. |
| `no endpoints available for service aws-load-balancer-webhook-service` | Something was installed before the LBC finished starting. Wait for its rollout and retry. |
| Pods `Pending` with `Too many pods` | `t3.small` nodes allow about 11 pods each. Scale the node group or trim what runs. |
| Prometheus PVC `Pending` | Normal until the pod schedules (`WaitForFirstConsumer`). If it stays Pending, check the EBS CSI add-on and its IRSA role. |
| HPA shows `<unknown>` | metrics-server add-on not running, or the pods have no resource requests. |
| Backend fails to connect to the database | `rds-secret` missing or stale, `DB_HOST` outdated, or the backend network policy CIDRs don't cover the RDS subnets. |


## Complete Teardown

This procedure removes the Kubernetes workloads, Helm releases, and AWS infrastructure created for this project.

**Important warnings:**
- The RDS configuration currently uses `skip_final_snapshot = true`. Destroying the RDS instance permanently deletes its data unless you create a backup first.
- The monitoring StorageClass uses `reclaimPolicy: Delete`. Deleting its PVCs can permanently delete the associated EBS volumes and monitoring data.
- Do not destroy the Terraform bootstrap environment. It contains the S3 bucket and DynamoDB table required for Terraform remote state.

### 1. Protect Important Data

Before starting:

- Export or back up the PostgreSQL database if its data must be preserved.
- Export any Prometheus or Grafana data you want to retain.
- Confirm that the AWS CLI is configured for the correct AWS account and region.

```bash
aws sts get-caller-identity
aws configure get region
```

### 2. Stop Argo CD Automated Reconciliation

Argo CD must stop managing the application before resources are manually deleted. Otherwise, it may recreate resources during teardown.

Edit `bootstrap/argocd-app.yaml` and temporarily disable automated synchronization:

```yaml
syncPolicy:
  # automated:
  #   prune: false
  #   selfHeal: true
```

Apply the updated Application configuration:

```bash
kubectl apply -f bootstrap/argocd-app.yaml
```

Verify that automated synchronization is disabled:

```bash
kubectl get application cd -n argocd -o yaml
```

Keep Argo CD running until the application resources have been removed.

### 3. Delete the Application Ingress

Delete the Ingress while AWS Load Balancer Controller is still running:

```bash
kubectl delete -f k8s/ingress/lbc-ingress.yaml
```

Wait for the associated Application Load Balancer and target groups to be deleted.

Check the Ingress:

```bash
kubectl get ingress -n app
```

Check AWS Load Balancers:

```bash
aws elbv2 describe-load-balancers \
  --region eu-north-1
```

Do not proceed until the project's ALB has been removed.

### 4. Uninstall Monitoring

Uninstall the kube-prometheus-stack Helm release:

```bash
helm uninstall prometheus -n monitoring
```

Check the remaining monitoring resources:

```bash
kubectl get pods,pvc -n monitoring
```

If the monitoring data is disposable, delete the remaining PVCs:

```bash
kubectl delete pvc --all -n monitoring
```

Verify that the associated EBS volumes have been deleted. Keep the EBS CSI driver available until volume cleanup is complete.

### 5. Remove Application Resources

After Argo CD reconciliation has been disabled, remove the application resources.

```bash
kubectl delete namespace app
```

Verify that the namespace and its workloads are gone:

```bash
kubectl get namespace app
kubectl get pods -A
```

### 6. Uninstall Argo CD

Once application resources are no longer managed by Argo CD:

```bash
helm uninstall argocd -n argocd
```

If the namespace still contains resources and you no longer need them:

```bash
kubectl delete namespace argocd
```

### 7. Uninstall AWS Load Balancer Controller

Uninstall the controller only after all Ingress resources have been deleted and the ALB cleanup has completed.

Use the Helm release name and namespace from your installation:

```bash
helm uninstall aws-load-balancer-controller -n kube-system
```

Verify that the controller is no longer running:

```bash
kubectl get pods -n kube-system
```

### 8. Destroy the Terraform Dev Environment

Move to the Terraform dev environment in the `Advanced-Eks-Platform` repository:

```bash
cd Terraform/environment/dev
```

Initialize Terraform and review the destroy plan:

```bash
terraform init
terraform plan -destroy
```

Carefully inspect the resources that will be deleted.

If the plan is correct:

```bash
terraform destroy
```

**Do not destroy `Terraform/bootstrap`.** The bootstrap environment owns the remote state S3 bucket and DynamoDB locking table. These resources must remain available for future Terraform operations.

### 9. Verify AWS Resource Cleanup

After Terraform finishes, verify that no unintended resources remain.

Check for:

- Application Load Balancers and target groups.
- NAT Gateway and associated Elastic IP.
- EBS volumes.
- RDS instance and associated storage.
- EKS cluster and managed node group.
- Unused security groups and network interfaces.

Example checks:

```bash
aws elbv2 describe-load-balancers --region eu-north-1

aws ec2 describe-nat-gateways --region eu-north-1

aws ec2 describe-volumes --region eu-north-1

aws rds describe-db-instances --region eu-north-1

aws eks list-clusters --region eu-north-1
```

Some AWS resources may take several minutes to disappear after deletion.

### Teardown Complete

At this point, the dev infrastructure and Kubernetes environment should be removed.

The Terraform bootstrap resources must remain intact so the environment can be recreated using the existing remote state configuration.