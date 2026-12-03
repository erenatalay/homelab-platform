# The example service. Build context is the REPO ROOT (CI: docker build -f <path>/Dockerfile .),
# and .dockerignore allow-lists only service directories.
FROM node:25-alpine
WORKDIR /app
ENV NODE_ENV=production PORT=8080
RUN addgroup -S -g 10001 app && adduser -S -u 10001 -G app app
COPY --chown=10001:10001 app/example/hello/package.json app/example/hello/server.mjs ./
ARG APP_VERSION=dev
ENV APP_VERSION=$APP_VERSION
# Numeric so Kubernetes can verify runAsNonRoot (k8s/chart podSecurity).
USER 10001:10001
EXPOSE 8080
CMD ["node", "server.mjs"]
