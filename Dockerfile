# syntax=docker/dockerfile:1

# ---- Stage 1: install production dependencies ------------------------------
# A separate stage so the npm cache and package-lock tooling never reach the
# final image; only the resulting node_modules folder is copied across.
FROM node:24-alpine AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts && npm cache clean --force

# ---- Stage 2: runtime ------------------------------------------------------
FROM node:24-alpine AS runtime

# tini runs as PID 1 and forwards SIGTERM to node, so the graceful shutdown in
# server.js actually fires when Kubernetes stops the pod.
# `apk upgrade` pulls in OS security patches newer than the base image.
RUN apk upgrade --no-cache && apk add --no-cache tini

ENV NODE_ENV=production \
  PORT=4000 \
  METRICS_PORT=9464
WORKDIR /app

# Files are owned by root and only readable by the app user: the process
# can't modify its own code even if compromised.
COPY --from=deps /app/node_modules ./node_modules
COPY package.json server.js ./
COPY src ./src

# The node image ships an unprivileged "node" user (uid 1000).
USER node

EXPOSE 4000 9464

# Used by `docker run` and Docker Compose. Kubernetes ignores this and uses
# the probes in k8s/api/deployment.yaml instead. Uses Node's built-in fetch,
# so the image needs neither curl nor wget.
HEALTHCHECK --interval=30s --timeout=3s --start-period=20s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+process.env.PORT+'/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "server.js"]
