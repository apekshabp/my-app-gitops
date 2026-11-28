# Package 03 — Helm Chart + GitOps Repository: Deploy the Sample App to EKS behind an ALB

This package **is the GitOps repository** that Argo CD (installed by package 02) watches. It contains the
Helm chart that packages the sample application, environment-specific values that Jenkins updates, and the
Argo CD `Application` manifests. The app is exposed through a Kubernetes `Ingress` reconciled by the
**AWS Load Balancer Controller**, which provisions an internet-facing **Application Load Balancer**.

---

## 1. Layout

```
.
├── charts/sample-app/                 # Helm chart (apiVersion v2)
│   ├── Chart.yaml  values.yaml  values.schema.json  .helmignore
│   └── templates/
│       ├── _helpers.tpl               # names + Kubernetes recommended labels
│       ├── serviceaccount.yaml        # no token automount
│       ├── configmap.yaml             # app config -> env vars (checksum triggers rollout)
│       ├── deployment.yaml            # non-root, read-only FS, probes, preStop, topology spread
│       ├── service.yaml               # ClusterIP
│       ├── ingress.yaml               # ingressClassName: alb + ALB annotations
│       ├── hpa.yaml                   # autoscaling/v2 (CPU + memory) - needs Metrics Server
│       ├── pdb.yaml                   # protects pods during Karpenter consolidation
│       ├── networkpolicy.yaml         # enforced by VPC CNI network policy agent
│       ├── NOTES.txt
│       └── tests/test-connection.yaml # `helm test`
├── environments/<env>/values.yaml     # per-environment overrides; image.tag bumped by Jenkins
├── argocd/<env>/sample-app.yaml       # Argo CD Application (synced by root-<env> app-of-apps)
└── Makefile                           # helm lint / template / kubeconform
```

Environments: **`dev`, `staging`, `production`** — matching packages 01 and 02.

| Setting | dev | staging | production |
|---|---|---|---|
| HPA min/max replicas | 2 / 4 | 2 / 6 | 3 / 20 |
| Resources (req CPU / mem) | 100m / 128Mi | 100m / 128Mi | 250m / 256Mi |
| ALB group | dev-apps | staging-apps | production-apps |
| ALB deletion protection | off | off | on |
| Promotion | automatic on push to `main` | Jenkins `TARGET_ENV=staging` | Jenkins `TARGET_ENV=production` + approval |

### How the ALB is built (from `templates/ingress.yaml`)

| Annotation | Value | Why |
|---|---|---|
| `ingressClassName` | `alb` | handled by the AWS Load Balancer Controller |
| `alb.ingress.kubernetes.io/scheme` | `internet-facing` / `internal` | public vs private ALB (uses subnets tagged `kubernetes.io/role/elb` / `internal-elb` in package 01) |
| `target-type` | `ip` | traffic goes straight to pod IPs (works with Karpenter / Fargate) |
| `healthcheck-path` / `success-codes` | `/readyz` / `200` | ALB target health = app readiness |
| `listen-ports`, `ssl-redirect`, `certificate-arn`, `ssl-policy` | HTTPS 443 + redirect when `certificateArn` is set | TLS 1.3 policy |
| `group.name` | `<env>-apps` | one shared ALB per environment (cost) |
| `load-balancer-attributes` | idle timeout, deletion protection (prod) | |
| `target-group-attributes` | deregistration delay 30 s | fast, graceful rollouts |
| `tags` | Environment, Project, CostCenter, Criticality, ManagedBy | ALB cost allocation (plus controller `defaultTags` from package 02) |
| namespace label `elbv2.k8s.aws/pod-readiness-gate-inject` | set by Argo CD | pod readiness gates → zero-downtime deploys |

---

## 2. Step-by-step

### 2.1 Prerequisites
* Package 01 (cluster) and package 02 (AWS LB Controller, Metrics Server, Karpenter, Argo CD, ECR) applied.
* `kubectl get ingressclass alb` returns the class.
* Tools for local checks: helm >= 3.14 (https://helm.sh/docs/intro/install/), kubeconform (optional).

### 2.2 Create the GitOps repository
```bash
git init -b main && git add . && git commit -m "feat: sample-app chart and GitOps config"
git remote add origin https://github.com/example-org/sample-app-gitops.git
git push -u origin main
```
Replace `https://github.com/example-org/sample-app-gitops.git` in `argocd/*/sample-app.yaml` (and
`gitops_repo_url` in package 02 tfvars) with your URL, and the ECR registry `111111111111.dkr.ecr.ap-southeast-2.amazonaws.com`
in `charts/sample-app/values.yaml` and `environments/*/values.yaml`.

### 2.3 Validate the chart locally
```bash
make lint ENV=dev        # helm lint --strict with env values (+ values.schema.json)
make template ENV=dev    # render manifests
make all                             # lint + kubeconform every environment
```

### 2.4 Build the first image
Run the Jenkins job `sample-app` (package 02) on `main`. It pushes `<sha8>-<build>` to ECR and commits the
tag to `environments/dev/values.yaml`. (Until the first build the placeholder tag `1.0.0`
does not exist, so the Application shows `Degraded / ImagePullBackOff` — expected.)

### 2.5 Deploy through Argo CD (GitOps — normal path)
Nothing to run manually: package 02 created the root Application `root-<env>` that syncs `argocd/<env>/`,
which contains `sample-app.yaml`. Argo CD then renders `charts/sample-app` with
`values.yaml` + `environments/<env>/values.yaml` and applies it into namespace `sample-app`.

```bash
kubectl -n argocd get applications                       # root-dev, sample-app
kubectl -n argocd get application sample-app -o jsonpath='{.status.sync.status} {.status.health.status}{"\n"}'
# Synced Healthy
```
CLI alternative: `argocd app get sample-app` / `argocd app sync sample-app`.

### 2.6 Verify the ALB
```bash
kubectl -n sample-app get deploy,po,svc,ingress,hpa,pdb
ALB=$(kubectl -n sample-app get ingress sample-app -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
echo $ALB                      # k8s-devapps-xxxx.ap-southeast-2.elb.amazonaws.com (1-3 min to become active)
curl -s http://$ALB/ | jq      # {"app":"sample-app","version":"<sha>-<build>","environment":"dev",...}
curl -s http://$ALB/readyz
aws elbv2 describe-target-health --target-group-arn \
  $(aws elbv2 describe-target-groups --query "TargetGroups[?contains(TargetGroupName,'sampleap')].TargetGroupArn" --output text)
```
Troubleshooting: `kubectl -n sample-app describe ingress sample-app` (events) and
`kubectl -n kube-system logs deploy/aws-load-balancer-controller`.

### 2.7 HTTPS and a custom domain
1. Request/validate an ACM certificate in the cluster region for `sample-app.<env>.example.com`.
2. Set `ingress.host` and `ingress.certificateArn` in `environments/<env>/values.yaml`, commit, push.
3. Argo CD syncs → ALB gets a 443 listener with HTTP→HTTPS redirect.
4. Create a Route 53 alias record to the ALB (or install ExternalDNS).

### 2.8 Promote to staging / production
Run the Jenkins job with `TARGET_ENV=staging`, then `production` (approval gate). Jenkins only edits
`environments/<env>/values.yaml`; every change is a reviewable Git commit and rollback is `git revert`
(Argo CD self-heals back to the previous image).

### 2.9 Manual Helm install (without Argo CD — testing only)
```bash
helm upgrade --install sample-app charts/sample-app -n sample-app --create-namespace \
  -f environments/dev/values.yaml --set image.tag=<existing-tag> --wait
helm test sample-app -n sample-app
```
Uninstall before handing the namespace back to Argo CD.

### 2.10 Scaling behaviour
HPA (Metrics Server) scales pods on CPU/memory → pending pods trigger **Karpenter** to add right-sized
(Spot/On-Demand) nodes → PDB + topology spread keep ≥1 pod per AZ during consolidation.
Load test: `kubectl run -it --rm load --image=busybox:1.37 -- sh -c "while true; do wget -qO- http://sample-app.sample-app; done"`.

### 2.11 Remove
Delete `argocd/<env>/sample-app.yaml` and push (prune removes the app; the controller deletes the ALB),
or `kubectl -n argocd delete application sample-app`.

---

## 3. Official documentation used
* Helm chart best practices — https://helm.sh/docs/chart_best_practices/
* Helm schema files — https://helm.sh/docs/topics/charts/#schema-files
* AWS LB Controller Ingress annotations — https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/ingress/annotations/
* Pod readiness gates — https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/deploy/pod_readiness_gate/
* EKS ALB application load balancing — https://docs.aws.amazon.com/eks/latest/userguide/alb-ingress.html
* Argo CD Helm & sync options — https://argo-cd.readthedocs.io/en/stable/user-guide/helm/ , https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/
* Kubernetes HPA v2 / PDB / Pod Security Standards — https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/ , https://kubernetes.io/docs/concepts/security/pod-security-standards/
* Kubernetes recommended labels — https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/

---

## 4. Requirements coverage

**Point 3 — Package the application using Helm charts and deploy it to Amazon EKS, exposing it through an
ingress managed by the AWS Load Balancer Controller.**

* ✅ Helm chart `charts/sample-app` (Deployment, Service, Ingress, HPA, PDB, NetworkPolicy, ConfigMap, SA, test hook, schema).
* ✅ Deployed to Amazon EKS by Argo CD (`argocd/<env>/sample-app.yaml`), environment values in `environments/<env>/`.
* ✅ Exposed via `Ingress` with `ingressClassName: alb` → AWS Load Balancer Controller → ALB (HTTP, or HTTPS with ACM).
* ✅ Image tag driven by the Jenkins pipeline from package 02 (GitOps).

### All three points end-to-end
1. **Package 01** — Terraform VPC, EKS, S3, EC2, IAM (modular, S3 remote state, 7 environments).
2. **Package 02** — Terraform Metrics Server, EKS add-ons, Karpenter, AWS LB Controller, Argo CD + Jenkins CI/CD with GitOps.
3. **Package 03** — Helm chart deployed by Argo CD to EKS, exposed through an ALB Ingress.
