# syntax=docker/dockerfile:1
# No runtime dependencies: bun:sqlite and node:crypto are built in, so there is no lockfile.
FROM oven/bun:1.4.5@sha256:3aa040e5445efa09d75bb428a64ba50db13e2b3ac9b6b0c7f145615f62b2ee18
LABEL org.opencontainers.image.source="https://github.com/mihirsamdarshi/pancakebatter"
WORKDIR /app
ENV NODE_ENV=production PORT=3000 INTERNAL_PORT=3001 DATA_DIR=/data
COPY package.json ./
COPY src ./src
USER 1000:1000
EXPOSE 3000 3001
CMD ["bun", "src/index.ts"]
