# =============================================================================
# Backend Dockerfile Template (v1)
# =============================================================================
# For: Node.js/Express/Fastify backends with TypeScript
# Multi-stage build: deps -> build -> runner
# =============================================================================

ARG BASE_IMAGE
FROM ${BASE_IMAGE} AS base

ENV NODE_ENV=production
WORKDIR /app

# -- Dependencies --
FROM base AS deps

ARG NPM_TOKEN

COPY package.json ./

RUN npm config set '//registry.npmjs.org/:_authToken' "$NPM_TOKEN" && \
    npm ci --include=dev || npm install --include=dev && \
    npm config delete '//registry.npmjs.org/:_authToken'

# -- Build --
FROM base AS build

ENV NODE_ENV=development
WORKDIR /app

COPY --from=deps /app/node_modules ./node_modules
COPY . .

RUN npm run build
RUN test -d dist || (echo "Missing dist directory" && exit 1)

# -- Runner --
FROM ${BASE_IMAGE} AS runner

ENV NODE_ENV=production
WORKDIR /app

COPY --from=build /app/dist ./
COPY --from=deps /app/node_modules ./node_modules
COPY --from=build /app/package.json ./package.json

RUN chown -R node:node /app
USER node

CMD ["node", "dist/index.js"]
