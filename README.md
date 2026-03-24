# CodeBuild GitOps Pipeline

A production-tested CI/CD pipeline using AWS CodeBuild, ECR, and GitOps (ArgoCD) with multi-account deployments, config-driven Docker builds, and automated PR creation for production releases.

## Architecture

```
                        ┌─────────────────────────────────────────────────────┐
                        │                  AWS Multi-Account                  │
Push to                 │                                                     │
development ──webhook──>│  CodeBuild (Shared Account)                        │
                        │    │                                                │
                        │    ├── Read config.yml (which Dockerfile?)          │
                        │    ├── Build image (ARM64)                          │
                        │    ├── Assume role ──> Push to Dev ECR              │
                        │    └── Update gitops repo (timestamp)              │
                        │                          │                          │
                        │                     ArgoCD auto-syncs               │
                        │                          │                          │
                        │                     Dev EKS Cluster                 │
                        └─────────────────────────────────────────────────────┘

                        ┌─────────────────────────────────────────────────────┐
Push to                 │                                                     │
main ──────webhook────> │  CodeBuild (Shared Account)                        │
                        │    │                                                │
                        │    ├── Read config.yml (which Dockerfile?)          │
                        │    ├── Build image (ARM64)                          │
                        │    ├── Assume role ──> Push to Prod ECR             │
                        │    └── Create PR in gitops repo (new image tag)    │
                        │                          │                          │
                        │                  Team reviews PR                    │
                        │                          │                          │
                        │                     ArgoCD syncs                    │
                        │                          │                          │
                        │                    Prod EKS Cluster                 │
                        └─────────────────────────────────────────────────────┘
```

## Key Features

### Config-Driven Builds
A single `config.yml` maps every app to its Dockerfile template and base image. No buildspec changes needed when adding new services — just add an entry to the config.

```yaml
apps:
  app-api:
    template: backend      # -> dockerfiles/backend/v1.Dockerfile
    template_version: v1
    base: node-22           # -> base-node-22:1.0.0 from shared ECR
```

### Multi-Account ECR Push
CodeBuild runs in a shared CI account and assumes cross-account roles to push images to dev or prod ECR registries. Credential handling preserves the original session for shared ECR access (base images) while using assumed credentials for the target account.

### Dual Deploy Strategy
- **Dev** (`development` branch): Updates a deployment annotation timestamp in the gitops repo. Since the image tag is always `development`, ArgoCD needs a spec change to trigger a rollout. The timestamp serves as that change.
- **Prod** (`main` branch): Creates a PR in the gitops repo with the new semver tag from `package.json`. A human reviews and merges, then ArgoCD syncs.

### Resilient Git Operations
Both clone and push operations include retry logic with backoff to handle transient GitHub API failures (500s, token propagation delays).

### GitHub App Token Generation
Instead of storing long-lived PATs, the buildspec generates short-lived installation tokens from a GitHub App via JWT. Tokens are scoped to only the gitops repository with minimal permissions.

### Production PR via API
Prod deployments create PRs using the GitHub REST API directly (not the `gh` CLI), with label assignment and team reviewer requests as non-fatal operations. This avoids permission issues with org-level scopes the App token may lack.

## Repository Structure

```
codebuild-gitops-pipeline/
├── buildspec-webhook.yml          # Main buildspec (the pipeline)
├── config.yml                     # App -> Dockerfile mapping
├── dockerfiles/
│   ├── backend/
│   │   └── v1.Dockerfile          # Express/Fastify backend template
│   └── nextjs/
│       └── v1.Dockerfile          # Next.js standalone template
├── terraform/
│   └── codebuild.tf               # CodeBuild projects + webhooks (for_each)
└── examples/
    └── values.yaml                # Example Helm values for gitops repo
```

## How It Works

### 1. Webhook Trigger
CodeBuild webhooks fire on push to `development` or `main`. PR events are filtered to test projects only. The buildspec resolves the branch name from `CODEBUILD_WEBHOOK_HEAD_REF`.

### 2. Config Resolution
The buildspec reads `config.yml` from a secondary CodeBuild source to determine:
- Which Dockerfile template to use
- Which template version (enables gradual rollout of Dockerfile changes)
- Which base image to pull from shared ECR

### 3. Version Tagging
- `development` branch: Tag is always `development` (mutable tag)
- `main` branch: Tag is read from `package.json` version field (immutable semver)
- Other branches: Short git SHA (for manual builds)

### 4. Cross-Account Push
The buildspec saves the original CodeBuild credentials, assumes the target account's `ECRPushFromShared` role, logs into both the target and shared ECR registries, builds the image, and pushes. Original credentials are restored for post-build Secrets Manager access.

### 5. GitOps Update
- **Dev**: Clones the gitops repo, updates a `podAnnotations.deployment` timestamp via `yq`, force-pushes to main. ArgoCD detects the annotation change and rolls the pods.
- **Prod**: Clones the gitops repo, creates a feature branch, updates the `image.tag` value, pushes the branch, and creates a PR via the GitHub API with a `production` label and team reviewers.

## Prerequisites

### AWS Setup
- 3 AWS accounts: Shared (CI), Dev, Prod
- ECR repositories in each account (matching service names)
- Cross-account IAM roles (`ECRPushFromShared`) in dev and prod accounts
- CodeBuild service role with ECR, STS, Secrets Manager, and CloudWatch Logs permissions

### GitHub Setup
- A GitHub App installed on your org with `contents:write` and `pull_requests:write`
- App credentials stored in Secrets Manager as `codebuild/github-app`:
  ```json
  { "appId": "12345", "privateKey": "-----BEGIN RSA PRIVATE KEY-----\n..." }
  ```

### GitOps Repository
- A separate repo (e.g., `gitops-deploy`) with Helm values files per environment
- ArgoCD configured to watch this repo and auto-sync

## Terraform Usage

The `terraform/codebuild.tf` file creates all CodeBuild projects using `for_each` — add a new service by adding an entry to the locals map:

```hcl
locals {
  build_repos = {
    "app-api" = {
      service_name = "api"
      repo_url     = "https://github.com/your-org/app-api"
    }
    # Add new services here — no other changes needed
  }
}
```

Key Terraform features:
- `report_build_status = true` on test projects (reports pass/fail to GitHub PR checks)
- `git_clone_depth = 1` on all sources (shallow clone for speed)
- Secondary source for the build config repo (Dockerfiles + config.yml)
- Webhook filters exclude Renovate/Dependabot PRs from test runs

## Gotchas & Lessons Learned

### CodeBuild Webhook PR Status
CodeBuild webhooks subscribe to `pull_request` events automatically, even when filters only match `PUSH`. This causes a "Build not triggered" failure status on every PR. The status is not a required check, but it confuses developers. Workaround: Manually patch the GitHub webhook to only receive `push` events after Terraform creates it. See the [webhook docs](https://docs.aws.amazon.com/codebuild/latest/userguide/github-webhook.html) for details.

### Separate Shell Blocks in post_build
Each `commands` entry in a CodeBuild buildspec runs in its own shell. Variables set in one block are not available in the next. If you need variables to persist across git clone, path resolution, and push, combine them into a single `- |` block with `set -euo pipefail`.

### GitHub App Token Propagation
Newly minted GitHub App installation tokens may take 1-2 seconds to propagate. A `git clone` immediately after token generation can fail with "Repository not found". The retry loop in the buildspec handles this.

### Mutable Tags and ArgoCD
When using a mutable tag like `development`, ArgoCD won't roll pods because the deployment spec hasn't changed. The timestamp annotation pattern (`podAnnotations.deployment`) forces a spec change that triggers a rollout.

## License

MIT
