# =============================================================================
# CodeBuild Projects - Terraform Example
# =============================================================================
# Creates webhook-triggered CodeBuild projects for:
#   1. Unit test projects (trigger on PRs, report status back to GitHub)
#   2. Build + deploy projects (trigger on push to development/main)
#
# This uses for_each to manage multiple app repos from a single config block.
# =============================================================================

variable "github_org" {
  type    = string
  default = "your-org"
}

variable "shared_account_id" {
  type = string
}

variable "dev_account_id" {
  type = string
}

variable "prod_account_id" {
  type = string
}

variable "codebuild_role_arn" {
  type        = string
  description = "IAM role ARN for CodeBuild projects"
}

variable "common_tags" {
  type    = map(string)
  default = {}
}

# =============================================================================
# Secrets
# =============================================================================

resource "aws_secretsmanager_secret" "npm_tokens" {
  name        = "codebuild/npm-tokens"
  description = "NPM registry tokens for CodeBuild projects (one key per repo)"
}

# =============================================================================
# Unit Test Projects (webhook-triggered on PRs)
# =============================================================================

locals {
  test_repos = {
    "app-api" = "https://github.com/${var.github_org}/app-api"
    "app-web" = "https://github.com/${var.github_org}/app-web"
    "app-admin" = "https://github.com/${var.github_org}/app-admin"
  }

  test_buildspec = <<-BUILDSPEC
    version: 0.2
    phases:
      install:
        runtime-versions:
          nodejs: 22
      pre_build:
        commands:
          - npm config set '//registry.npmjs.org/:_authToken' $NPM_TOKEN
      build:
        commands:
          - yarn install --frozen-lockfile
          - yarn test
  BUILDSPEC
}

resource "aws_codebuild_project" "test" {
  for_each = local.test_repos

  name         = "test-${each.key}"
  description  = "Unit tests for ${each.key}"
  service_role = var.codebuild_role_arn

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    compute_type    = "BUILD_GENERAL1_SMALL"
    image           = "aws/codebuild/standard:7.0"
    type            = "LINUX_CONTAINER"
    privileged_mode = false

    environment_variable {
      name  = "NPM_TOKEN"
      value = "${aws_secretsmanager_secret.npm_tokens.name}:${each.key}"
      type  = "SECRETS_MANAGER"
    }
  }

  source {
    type                = "GITHUB"
    location            = each.value
    buildspec           = local.test_buildspec
    report_build_status = true
    git_clone_depth     = 1
  }

  logs_config {
    cloudwatch_logs {
      group_name  = "/codebuild/tests"
      stream_name = each.key
      status      = "ENABLED"
    }
  }

  tags = merge(var.common_tags, {
    app = "unit-tests"
    repo = each.key
  })
}

resource "aws_codebuild_webhook" "test" {
  for_each = local.test_repos

  project_name = aws_codebuild_project.test[each.key].name
  build_type   = "BUILD"

  filter_group {
    filter {
      type    = "EVENT"
      pattern = "PULL_REQUEST_CREATED,PULL_REQUEST_UPDATED,PULL_REQUEST_REOPENED"
    }
    # Skip dependency update PRs (e.g., Renovate, Dependabot)
    filter {
      type                    = "HEAD_REF"
      pattern                 = "^refs/heads/renovate/.*$"
      exclude_matched_pattern = true
    }
  }
}

# =============================================================================
# Build + Deploy Projects (webhook-triggered on push to development/main)
# =============================================================================

locals {
  build_repos = {
    "app-api" = {
      service_name = "api"
      repo_url     = "https://github.com/${var.github_org}/app-api"
    }
    "app-web" = {
      service_name = "web"
      repo_url     = "https://github.com/${var.github_org}/app-web"
    }
    "app-admin" = {
      service_name = "admin"
      repo_url     = "https://github.com/${var.github_org}/app-admin"
    }
  }
}

resource "aws_codebuild_project" "build" {
  for_each = local.build_repos

  name         = "build-${each.key}"
  description  = "Build + deploy for ${each.key}"
  service_role = var.codebuild_role_arn

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    compute_type    = "BUILD_GENERAL1_SMALL"
    image           = "aws/codebuild/amazonlinux-aarch64-standard:3.0"
    type            = "ARM_CONTAINER"
    privileged_mode = true

    environment_variable {
      name  = "SERVICE_NAME"
      value = each.value.service_name
    }
    environment_variable {
      name  = "GITHUB_ORG"
      value = var.github_org
    }
    environment_variable {
      name  = "DEV_PUSH_ROLE"
      value = "arn:aws:iam::${var.dev_account_id}:role/ECRPushFromShared"
    }
    environment_variable {
      name  = "PROD_PUSH_ROLE"
      value = "arn:aws:iam::${var.prod_account_id}:role/ECRPushFromShared"
    }
    environment_variable {
      name  = "REGISTRY_SHARED"
      value = "${var.shared_account_id}.dkr.ecr.us-east-1.amazonaws.com"
    }
    environment_variable {
      name  = "NPM_TOKEN"
      value = "codebuild/npm-tokens:${each.key}"
      type  = "SECRETS_MANAGER"
    }
  }

  source {
    type            = "GITHUB"
    location        = each.value.repo_url
    buildspec       = file("${path.module}/buildspec-webhook.yml")
    git_clone_depth = 1
  }

  secondary_sources {
    type              = "GITHUB"
    source_identifier = "INFRA_IMAGES"
    location          = "https://github.com/${var.github_org}/build-config"
    git_clone_depth   = 1
  }

  logs_config {
    cloudwatch_logs {
      group_name  = "/codebuild/builds"
      stream_name = each.key
      status      = "ENABLED"
    }
  }

  tags = merge(var.common_tags, {
    app  = "build-deploy"
    repo = each.key
  })
}

resource "aws_codebuild_webhook" "build" {
  for_each = local.build_repos

  project_name = aws_codebuild_project.build[each.key].name
  build_type   = "BUILD"

  filter_group {
    filter {
      type    = "EVENT"
      pattern = "PUSH"
    }
    filter {
      type    = "HEAD_REF"
      pattern = "^refs/heads/(development|main)$"
    }
  }
}
