# =============================================================================
# Next.js Standalone Dockerfile Template (v1)
# =============================================================================
# For: Next.js apps with output: 'standalone' in next.config
# Multi-stage build: deps -> builder -> runner
#
# Notes:
# - Uses --ignore-scripts during install, then rebuilds sharp separately
# - Standalone output includes only the files needed to run
# - Cache directory needs an emptyDir volume mount if using readOnlyRootFilesystem
# =============================================================================

ARG BASE_IMAGE
FROM ${BASE_IMAGE} AS base

ENV NEXT_TELEMETRY_DISABLED=1
WORKDIR /app

# -- Dependencies --
FROM base AS deps

ARG NPM_TOKEN

COPY package.json ./

RUN npm config set '//registry.npmjs.org/:_authToken' "$NPM_TOKEN" && \
    npm install --ignore-scripts && \
    npm config delete '//registry.npmjs.org/:_authToken'

# Rebuild sharp for the target platform (image optimization)
RUN npm rebuild sharp || echo "sharp not in dependencies, skipping rebuild"

# -- Build --
FROM base AS builder

ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
WORKDIR /app

COPY --from=deps /app/node_modules ./node_modules
COPY . .

RUN npm run build
RUN test -d .next/standalone || (echo "ERROR: .next/standalone not found. Ensure next.config has output: 'standalone'" && exit 1)

# -- Runner --
FROM base AS runner

ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
WORKDIR /app

COPY --from=builder /app/public ./public
COPY --from=builder /app/.next/standalone ./
COPY --from=builder /app/.next/static ./.next/static
COPY --from=deps /app/node_modules/sharp ./node_modules/sharp
COPY --from=deps /app/node_modules/@img ./node_modules/@img

RUN mkdir -p /app/.next/cache/images && \
    chown -R node:node /app

USER node

EXPOSE 3000
ENV PORT=3000

CMD ["node", "server.js"]
