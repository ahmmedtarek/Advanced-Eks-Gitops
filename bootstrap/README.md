# 1. Infrastructure
cd Terraform/environment/dev && terraform apply

# 2. Cluster access
aws eks update-kubeconfig --region eu-north-1 --name devops-eks-cluster

# 3. Things Helm charts expect to exist first
kubectl apply -f k8s/namespace/
kubectl apply -f k8s/sc/                               # monitoring-ebs StorageClass
kubectl apply -f k8s/RBAC/lbc-service-account.yaml     # LBC's IRSA service account

# 4. AWS Load Balancer Controller
helm repo add eks https://aws.github.io/eks-charts
helm install <lbc-release> eks/aws-load-balancer-controller -n kube-system \
  --version <chart-version> \
  --set clusterName=devops-eks-cluster --set region=eu-north-1 --set vpcId=<vpc-id> \
  --set serviceAccount.create=false --set serviceAccount.name=aws-load-balancer-controller

# 5. ArgoCD
helm repo add argo https://argoproj.github.io/argo-helm
helm install argo argo/argo-cd -n argocd --version <chart-version> \
  -f bootstrap/helm/argocd-values.yaml

# 6. The app's secret (before the app syncs), then the app itself
./bootstrap/create-rds-secret.sh
kubectl apply -f bootstrap/argocd-app.yaml

# 7. Monitoring
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm install prometheus prometheus-community/kube-prometheus-stack -n monitoring \
  --version <chart-version> -f bootstrap/helm/monitoring-values.yaml
