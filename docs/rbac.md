# IAM + Kubernetes RBAC Reference

Everything the pipeline needs to function with least privilege.

---

## AWS IAM

### 1. Register Bitbucket as an OIDC provider

```bash
aws iam create-open-id-connect-provider \
  --url "https://api.bitbucket.org/2.0/workspaces/<WORKSPACE>/pipelines-config/identity/oidc" \
  --client-id-list "ari:cloud:bitbucket::workspace/<WORKSPACE_UUID>" \
  --thumbprint-list "<THUMBPRINT>"
```

Get the thumbprint:

```bash
echo | openssl s_client -servername api.bitbucket.org \
  -connect api.bitbucket.org:443 2>/dev/null \
  | openssl x509 -fingerprint -noout -sha1 \
  | tr -d ':' | awk -F= '{print tolower($2)}'
```

### 2. IAM role trust policy (staging)

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/api.bitbucket.org/2.0/workspaces/<WORKSPACE>/pipelines-config/identity/oidc"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "api.bitbucket.org/2.0/workspaces/<WORKSPACE>/pipelines-config/identity/oidc:aud":
            "ari:cloud:bitbucket::workspace/<WORKSPACE_UUID>",
          "api.bitbucket.org/2.0/workspaces/<WORKSPACE>/pipelines-config/identity/oidc:sub":
            "{<REPO_UUID>:*}"
        }
      }
    }
  ]
}
```

Duplicate for the prod role — restrict `sub` to the same repo UUID; the `TARGET_ENV` pipeline variable controls which role is assumed at runtime.

### 3. IAM permission policy (staging)

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EKSAuth",
      "Effect": "Allow",
      "Action": ["eks:DescribeCluster"],
      "Resource": "arn:aws:eks:<REGION>:<ACCOUNT_ID>:cluster/<STAGING_CLUSTER>"
    },
    {
      "Sid": "S3State",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": [
        "arn:aws:s3:::<STATE_BUCKET>/staging/last-deployed-sha",
        "arn:aws:s3:::<STATE_BUCKET>/staging/deploy.lock"
      ]
    },
    {
      "Sid": "CloudWatchLogs",
      "Effect": "Allow",
      "Action": [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents",
        "logs:DescribeLogStreams"
      ],
      "Resource": "arn:aws:logs:<REGION>:<ACCOUNT_ID>:log-group:/k8s-deploy:*"
    }
  ]
}
```

For the prod role, replace `staging` with `prod` and the cluster ARN accordingly. The pipeline uses separate roles per environment — this provides blast radius isolation.

### 4. S3 state bucket policy

The bucket should block all public access. Bucket policy for KMS-encrypted state:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyInsecureTransport",
      "Effect": "Deny",
      "Principal": "*",
      "Action": "s3:*",
      "Resource": [
        "arn:aws:s3:::<STATE_BUCKET>",
        "arn:aws:s3:::<STATE_BUCKET>/*"
      ],
      "Condition": {"Bool": {"aws:SecureTransport": "false"}}
    },
    {
      "Sid": "AllowPipelineRoles",
      "Effect": "Allow",
      "Principal": {
        "AWS": [
          "arn:aws:iam::<ACCOUNT_ID>:role/k8s-deploy-staging",
          "arn:aws:iam::<ACCOUNT_ID>:role/k8s-deploy-prod"
        ]
      },
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::<STATE_BUCKET>/*"
    }
  ]
}
```

---

## Kubernetes RBAC

The pipeline authenticates to EKS via the AWS IAM authenticator. The IAM role ARN must be mapped to a Kubernetes user/group in the `aws-auth` ConfigMap, which is then bound to a Role.

### 1. aws-auth ConfigMap patch

Add to `kube-system/aws-auth` (use `eksctl` or `kubectl edit`):

```yaml
mapRoles:
  - rolearn: arn:aws:iam::<ACCOUNT_ID>:role/k8s-deploy-staging
    username: k8s-deploy-staging
    groups:
      - k8s-deploy-staging
```

### 2. Namespace-scoped Role

Apply one Role per namespace that the pipeline manages. This grants only what's needed: read secrets (for dry-run), write deployments/services/configmaps, and watch rollouts.

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: k8s-deploy-pipeline
  namespace: <SERVICE_NAMESPACE>      # e.g. example-svc
  labels:
    managed-by: k8s-deploy-pipeline
rules:
  - apiGroups: [""]
    resources: ["namespaces", "configmaps", "services", "serviceaccounts"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list", "watch"]   # dry-run only; pipeline does not write Secrets
  - apiGroups: ["apps"]
    resources: ["deployments", "statefulsets", "daemonsets", "replicasets"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
  - apiGroups: ["apps"]
    resources: ["deployments/rollback", "statefulsets/rollback"]
    verbs: ["create"]
  - apiGroups: ["extensions", "networking.k8s.io"]
    resources: ["ingresses"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
  - apiGroups: ["policy"]
    resources: ["poddisruptionbudgets"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
  - apiGroups: ["autoscaling"]
    resources: ["horizontalpodautoscalers"]
    verbs: ["get", "list", "watch", "create", "update", "patch"]
```

### 3. RoleBinding

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: k8s-deploy-pipeline
  namespace: <SERVICE_NAMESPACE>
  labels:
    managed-by: k8s-deploy-pipeline
subjects:
  - kind: Group
    name: k8s-deploy-staging        # matches aws-auth group above
    apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: Role
  name: k8s-deploy-pipeline
  apiGroup: rbac.authorization.k8s.io
```

Repeat per namespace. For prod, use `k8s-deploy-prod` as the group name.

### 4. ClusterRole for dry-run (validation only)

The `--dry-run=server` call needs to reach the API server's validation webhook. A minimal cluster-level read is required:

```yaml
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: k8s-deploy-dryrun
  labels:
    managed-by: k8s-deploy-pipeline
rules:
  - apiGroups: ["apiextensions.k8s.io"]
    resources: ["customresourcedefinitions"]
    verbs: ["get", "list"]
  - apiGroups: ["admissionregistration.k8s.io"]
    resources: ["validatingwebhookconfigurations", "mutatingwebhookconfigurations"]
    verbs: ["get", "list"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: k8s-deploy-dryrun-staging
subjects:
  - kind: Group
    name: k8s-deploy-staging
    apiGroup: rbac.authorization.k8s.io
roleRef:
  kind: ClusterRole
  name: k8s-deploy-dryrun
  apiGroup: rbac.authorization.k8s.io
```

### 5. Security invariants enforced by the pipeline

The `validate.sh` script rejects any manifest that:
- Targets the `kube-system` namespace
- References the `cluster-admin` ClusterRole
- Uses wildcard (`*`) verbs or resources in RBAC rules

This is a defense-in-depth guard in addition to the namespace-scoped Role above. If a PR attempts to ship such a manifest, the pipeline fails at the validate step before any `kubectl apply` occurs.

---

## Applying RBAC to a new service namespace

When adding a new microservice:

1. Add its namespace manifest to `services/<svc>/k8s/<env>/namespace.yaml`
2. Copy and edit the Role + RoleBinding YAMLs above, substituting `<SERVICE_NAMESPACE>`
3. Apply them once manually (or via a bootstrap pipeline) — they live outside the per-service diff to avoid chicken-and-egg bootstrapping
4. Verify the pipeline SA can apply to the new namespace:
   ```bash
   kubectl auth can-i apply deployments --as=k8s-deploy-staging -n <namespace>
   ```
