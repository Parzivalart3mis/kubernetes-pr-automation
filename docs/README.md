# Kubernetes PR Automation Pipeline

GitOps-style deployment pipeline for a 100+ microservice monorepo on EKS, powered by Bitbucket Pipelines.

---

## Architecture

```mermaid
flowchart TD
    PR[Pull Request merged] --> BB[Bitbucket Pipelines]

    BB -->|OIDC token| STS[AWS STS\nAssumeRoleWithWebIdentity]
    STS -->|temp credentials| BB

    BB --> DIFF[diff-manifests.sh\nRead S3 state → git diff]
    DIFF -->|changed.txt| VALIDATE[validate.sh\nkubeval + dry-run]
    VALIDATE -->|pass| PLAN[Plan step\nprint diff summary]
    PLAN -->|staging: auto\nprod: manual gate| DEPLOY[deploy.sh\nkubectl apply ordered]

    DEPLOY -->|on success| S3[(S3 state bucket\nlast-deployed-sha)]
    DEPLOY -->|on failure| ROLLBACK[rollback.sh\nkubectl rollout undo]
    DEPLOY -->|applied-workloads.txt| VERIFY[verify step\nrollout status]

    DEPLOY --> EKS[(EKS Cluster\nstaging / prod)]
    ROLLBACK --> EKS

    DEPLOY --> SLACK[Slack webhook]
    DEPLOY --> CW[CloudWatch Logs]
    ROLLBACK --> SLACK
```

---

## Repository layout

```
repo/
├── bitbucket-pipelines.yml          # Pipeline definition
├── scripts/
│   ├── diff-manifests.sh            # Compute which manifests changed
│   ├── validate.sh                  # kubeval + server-side dry-run
│   ├── deploy.sh                    # Ordered apply + rollout wait
│   ├── rollback.sh                  # Auto & manual rollback
│   └── lib/
│       ├── common.sh                # Logging, error trap, Slack, CloudWatch
│       └── state.sh                 # S3 SHA state + concurrency lock
├── tests/
│   ├── diff-manifests.bats
│   ├── validate.bats
│   └── fixtures/
├── services/<svc>/k8s/{staging,prod}/   # Manifests per service per env
└── docs/
    ├── README.md   ← you are here
    ├── runbook.md
    └── rbac.md
```

---

## How the pipeline works

### Trigger

| Branch   | Environment | Approval   |
|----------|-------------|------------|
| `main`   | staging     | automatic  |
| `release`| prod        | manual gate|

Every PR also runs the bats test suite on every push.

### Steps

1. **Test** — `bats tests/` runs in isolation, no cluster needed.
2. **Assume IAM role** — Bitbucket's OIDC token is exchanged for short-lived AWS credentials via `sts:AssumeRoleWithWebIdentity`. No static keys stored anywhere.
3. **Configure kubeconfig** — `aws eks update-kubeconfig` writes `kubeconfig.yaml` passed between steps as a Bitbucket artifact.
4. **Detect changes** (`diff-manifests.sh`) — reads `s3://<STATE_BUCKET>/<env>/last-deployed-sha`, diffs `HEAD` vs that SHA, writes `changed.txt`. Idempotent: re-running on the same SHA is a no-op.
5. **Validate** (`validate.sh`) — runs `kubeval --strict` in parallel per file, then `kubectl apply --dry-run=server` sequentially. Security guards reject `kube-system` targets and `cluster-admin` bindings.
6. **Plan** — prints the diff summary for human review (visible in Bitbucket UI before the manual prod gate).
7. **[Prod only] Manual gate** — a `trigger: manual` step blocks pipeline execution until a human approves in the Bitbucket UI.
8. **Deploy** (`deploy.sh`) — acquires an S3 lock, applies manifests in order (Namespaces → ConfigMaps/Secrets → everything else), waits for `rollout status` per Deployment/StatefulSet/DaemonSet. Injects `bitbucket.org/deployed-by` annotation for audit. On any failure, auto-triggers rollback.
9. **Verify** — additional `rollout status` check post-deploy for belt-and-suspenders.

### State management

- Last-deployed SHA: `s3://<STATE_BUCKET>/<env>/last-deployed-sha`
- Concurrency lock: `s3://<STATE_BUCKET>/<env>/deploy.lock` (TTL: 10 min)

### Rollback

- **Auto**: triggered by `deploy.sh` on failure — `kubectl rollout undo` per touched workload.
- **Manual**: custom pipeline `emergency-rollback` — accepts `TARGET_SHA` + `TARGET_ENV`, checks out manifests at that SHA, applies them, updates state.

---

## Required repo variables

Set these in **Bitbucket Repository Settings → Repository variables**:

| Variable                 | Description                                                        | Secret |
|--------------------------|--------------------------------------------------------------------|--------|
| `AWS_ROLE_ARN_STAGING`   | IAM role ARN for staging deploys                                   | yes    |
| `AWS_ROLE_ARN_PROD`      | IAM role ARN for prod deploys                                      | yes    |
| `AWS_REGION`             | AWS region (e.g. `us-east-1`)                                      | no     |
| `EKS_CLUSTER_STAGING`    | EKS cluster name for staging                                       | no     |
| `EKS_CLUSTER_PROD`       | EKS cluster name for prod                                          | no     |
| `STATE_BUCKET`           | S3 bucket name for SHA state + locks                               | no     |
| `SLACK_WEBHOOK_URL`      | Slack incoming webhook URL for deploy notifications                | yes    |
| `CLOUDWATCH_LOG_GROUP`   | CloudWatch log group name (default: `/k8s-deploy`)                 | no     |
| `CLOUDWATCH_LOG_STREAM`  | CW log stream prefix (default: `pipeline-<build-number>`)          | no     |
| `KUBEVAL_K8S_VERSION`    | Kubernetes version for kubeval schemas (default: `1.28.0`)         | no     |
| `ROLLOUT_TIMEOUT`        | Per-workload rollout timeout (default: `5m`)                       | no     |
| `LOCK_TTL_SECONDS`       | Concurrency lock TTL in seconds (default: `600`)                   | no     |

---

## AWS IAM trust policy

The Bitbucket workspace OIDC provider must be registered in IAM. The trust policy for each role:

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
          "api.bitbucket.org/2.0/workspaces/<WORKSPACE>/pipelines-config/identity/oidc:aud": "ari:cloud:bitbucket::workspace/<WORKSPACE_UUID>"
        }
      }
    }
  ]
}
```

### Minimum IAM policy (staging role)

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "EKSDescribe",
      "Effect": "Allow",
      "Action": ["eks:DescribeCluster"],
      "Resource": "arn:aws:eks:<REGION>:<ACCOUNT_ID>:cluster/<STAGING_CLUSTER>"
    },
    {
      "Sid": "S3State",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::<STATE_BUCKET>/staging/*"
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

Duplicate for prod role, scoping to the prod cluster + `prod/*` S3 prefix.

---

## Local development

```bash
# Install pre-commit hooks
pip install pre-commit
pre-commit install

# Run tests (requires bats-core)
bats tests/

# Run a script locally (against a real cluster)
export DEPLOY_ENV=staging STATE_BUCKET=my-state-bucket AWS_REGION=us-east-1
export KUBECONFIG=~/.kube/config
bash scripts/diff-manifests.sh
```

---

## Speed characteristics

| Scenario                  | Typical duration  |
|---------------------------|-------------------|
| No changes (skip)         | ~30 s             |
| 1–5 manifest change       | ~2–3 min          |
| 10–20 manifest change     | ~3–4 min          |
| Rollback (auto)           | +1–2 min          |

Parallelized kubeval keeps validation overhead under 20 s even for large diffs.
