# Dependency-free Node app: single runtime stage is enough.
FROM node:22-alpine

WORKDIR /app

ENV NODE_ENV=production \
    PORT=3000 \
    DATA_DIR=/app/data \
    PROGRESS_FILE=/app/state/progress.json

COPY --chown=node:node package.json server.js ./
COPY --chown=node:node public ./public

# data/ and state/ are bind-mounted by docker-compose.yml; the
# directories created here are placeholders for running without mounts.
RUN mkdir -p /app/data /app/state \
    && chown -R node:node /app/data /app/state

USER node

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD wget -q -O /dev/null http://127.0.0.1:3000/api/library || exit 1

CMD ["node", "server.js"]
