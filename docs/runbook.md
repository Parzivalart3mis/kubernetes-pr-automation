# Runbook — K8s Deploy Pipeline

Operational procedures for on-call engineers when a deploy fails or misbehaves.

---

## 1. Deploy failed — what to check first

### 1a. Find the failed pipeline

1. Open Bitbucket → **Pipelines** → find the failed run (red).
2. Click the failing step. The structured JSON log lines contain:
   - `"step"`: which script failed (`validate`, `deploy`, `rollback`, etc.)
   - `"service"`: which service was being processed
   - `"status"`: `"applying"`, `"rollout-failed"`, etc.
   - `"message"`: the actual error

3. Check CloudWatch for retained logs:
   ```bash
   aws logs filter-log-events \
     --log-group-name /k8s-deploy \
     --log-stream-name-prefix "pipeline-<BUILD_NUMBER>" \
     --region us-east-1
   ```

4. Check the Slack `#deployments` channel — every failure posts a message with the pipeline ID and failed resource.

---

## 2. Auto-rollback ran — verify it succeeded

When `deploy.sh` fails, it automatically calls `rollback.sh` in auto mode. To confirm the rollback completed:

```bash
# Check rollout history for the affected workload
kubectl rollout history deployment/<name> -n <namespace>

# Confirm the current revision is running healthy
kubectl rollout status deployment/<name> -n <namespace>

# Check pod events
kubectl describe deployment/<name> -n <namespace> | tail -30
kubectl get events -n <namespace> --sort-by='.lastTimestamp' | tail -20
```

If the Slack message says "Auto-rollback PARTIAL", some workloads may still be in a bad state — proceed to manual rollback (section 3).

---

## 3. Manual rollback — step by step

### Option A: Use the Bitbucket custom pipeline (recommended)

1. In Bitbucket: **Pipelines → Run pipeline → Branch: `main` (or `release`) → Pipeline: `emergency-rollback`**
2. Set variables:
   - `TARGET_SHA`: the git commit SHA you want to restore (find it in `git log --oneline`)
   - `TARGET_ENV`: `staging` or `prod`
3. The pipeline will require a **manual approval gate** before executing.
4. After it completes, verify:
   ```bash
   kubectl get deployments -n <namespace>
   kubectl rollout status deployment/<name> -n <namespace>
   ```

### Option B: Run rollback.sh directly from your machine

```bash
# Prerequisites: kubectl configured for the target cluster, AWS creds active
export DEPLOY_ENV=staging            # or prod
export TARGET_SHA=abc1234            # git SHA to roll back to
export ROLLBACK_MODE=manual
export STATE_BUCKET=my-state-bucket
export AWS_REGION=us-east-1

git clone <repo> && cd <repo>
git fetch --all

bash scripts/rollback.sh
```

### Option C: kubectl rollout undo (quickest for a single workload)

```bash
kubectl rollout undo deployment/<name> -n <namespace>
kubectl rollout status deployment/<name> -n <namespace> --timeout=5m
```

Note: this does NOT update the S3 state SHA. Run the Bitbucket custom pipeline afterward to re-sync state, or manually update it:

```bash
echo "<target-sha>" | aws s3 cp - s3://<STATE_BUCKET>/<env>/last-deployed-sha
```

---

## 4. Validation failed — how to debug

```bash
# Install kubeval locally
brew install kubeval   # or download from GitHub releases

# Run the same check locally
kubeval --strict --ignore-missing-schemas --kubernetes-version 1.28.0 \
  services/<svc>/k8s/<env>/deployment.yaml

# Server-side dry-run (needs cluster access)
kubectl apply --dry-run=server -f services/<svc>/k8s/<env>/deployment.yaml
```

Common causes:
- `replicas` is a string instead of integer
- Missing required field (`selector.matchLabels`)
- Unknown fields with `--strict` (remove or move to annotations)
- Admission webhook rejection (check cluster events)
- Security guard: manifest targets `kube-system` or references `cluster-admin`

---

## 5. Pipeline stuck on deploy lock

If a previous pipeline died without releasing its lock, the next run will fail with:

> `Deploy lock held by pipeline <N> (age: Xs < TTL: 600s)`

**To clear a stale lock manually:**

```bash
aws s3 rm s3://<STATE_BUCKET>/<env>/deploy.lock --region us-east-1
```

The lock has a 10-minute TTL — the pipeline will auto-expire it if 600 s have passed. Only clear it manually if you are certain no other deploy is in progress.

---

## 6. Pipeline skips deploy unexpectedly

Cause: `changed.txt` is empty or the HEAD SHA matches `last-deployed-sha`.

```bash
# Check what S3 thinks the last SHA was
aws s3 cp s3://<STATE_BUCKET>/<env>/last-deployed-sha - --region us-east-1

# Check what HEAD is
git rev-parse HEAD

# If you need to force a full redeploy, reset state to a known-earlier SHA:
echo "<older-sha>" | aws s3 cp - s3://<STATE_BUCKET>/<env>/last-deployed-sha
```

---

## 7. Rollout timed out

`kubectl rollout status` defaults to 5 minutes (`ROLLOUT_TIMEOUT`). If it times out:

```bash
# Check pod status
kubectl get pods -n <namespace> -l app=<service>

# Check pod logs
kubectl logs -n <namespace> -l app=<service> --tail=50

# Describe the deployment
kubectl describe deployment/<service> -n <namespace>

# Common causes:
# - Image pull failure (wrong ECR tag, missing IAM permission)
# - Readiness probe failing (app not starting, bad config)
# - Resource limits too tight (OOMKilled)
# - Node pressure / insufficient capacity
```

After fixing the root cause, manually trigger the pipeline again or run:

```bash
kubectl rollout restart deployment/<name> -n <namespace>
kubectl rollout status deployment/<name> -n <namespace> --timeout=10m
```

---

## 8. First-time environment setup

On the very first deploy, there is no `last-deployed-sha` in S3. The pipeline handles this gracefully (full deploy with a warning). If you want to set a specific base:

```bash
echo "<base-sha>" | aws s3 cp - s3://<STATE_BUCKET>/<env>/last-deployed-sha
```

---

## 9. Escalation path

| Severity | Who                        |
|----------|----------------------------|
| P1       | On-call → #incidents Slack |
| P2       | Platform team              |
| P3       | PR author via Bitbucket    |

All deploy results (success and failure) are posted to **#deployments** Slack channel and retained in CloudWatch log group `/k8s-deploy` for 90 days.
