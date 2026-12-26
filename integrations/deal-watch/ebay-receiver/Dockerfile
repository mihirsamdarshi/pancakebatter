# syntax=docker/dockerfile:1
# No runtime dependencies: bun:sqlite and node:crypto are built in, so there is no lockfile.
FROM oven/bun:1.5.0@sha256:01967713f1169462f5d7a800801b3371a1061262bb44b9425a9049cee5d8eed8
LABEL org.opencontainers.image.source="https://github.com/mihirsamdarshi/pancakebatter"
WORKDIR /app
ENV NODE_ENV=production PORT=3000 INTERNAL_PORT=3001 DATA_DIR=/data
COPY package.json ./
COPY src ./src
USER 1000:1000
EXPOSE 3000 3001
CMD ["bun", "src/index.ts"]
