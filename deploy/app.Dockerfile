# syntax=docker/dockerfile:1.7
# EstatePro application images for the demo, built from an UNMODIFIED application checkout
# (a tagged, merged release). Nothing in the application is changed: this file only builds
# it and packs the result into small runtime images.
#   docker build -f deploy/app.Dockerfile --build-context demo=DEMO_REPO \
#     --build-arg APP_RELEASE=<commit> --target api|web|migrate APP_CHECKOUT
# (bin/demo-build.sh does this.)
# Targets:
#   api      the API and the worker (same image, different command), non-root
#   web      the Next.js web app, non-root
#   migrate  the release's SQL migrations and the demo's migration runner (psql)
# Build-time network: only the npm registry. An extra CA for an intercepting HTTPS proxy
# (local rehearsal only) may be given as the build secret "extra_ca"; it is never stored
# in an image layer.
ARG NODE_IMAGE=node:22-bookworm-slim@sha256:c88745c2d38bc82ba20d2bdfdb18423b1d2b8968dbcfc6dbae140044ed14b31e
ARG PG_IMAGE=postgis/postgis:16-3.4

FROM ${NODE_IMAGE} AS build
# The repository pins pnpm 10.28.0 ("packageManager"). Corepack in Node 22.12 cannot verify
# npm's current signing key, so pnpm is installed with npm at exactly that version.
ARG PNPM_VERSION=10.28.0
RUN --mount=type=secret,id=extra_ca,required=false \
    NODE_EXTRA_CA_CERTS="$( [ -f /run/secrets/extra_ca ] && echo /run/secrets/extra_ca )" \
    npm install -g --no-fund --no-audit "pnpm@${PNPM_VERSION}"
WORKDIR /src
COPY . .
RUN --mount=type=secret,id=extra_ca,required=false \
    NODE_EXTRA_CA_CERTS="$( [ -f /run/secrets/extra_ca ] && echo /run/secrets/extra_ca )" \
    pnpm install --frozen-lockfile
RUN pnpm --filter @estatepro/api run build
# The web build validates its settings; these placeholders exist only during the build and
# are never used by the running container (the real values are given at run time).
RUN NODE_ENV=production WEB_ORIGIN=https://build.invalid API_BASE_URL=http://api.invalid:3000 \
    WEB_DATABASE_URL=postgres://build:build@db.invalid/build \
    WEB_SESSION_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= \
    OIDC_ISSUER=https://id.invalid/realms/build OIDC_CLIENT_ID=build \
    pnpm --filter @estatepro/web exec next build
RUN --mount=type=secret,id=extra_ca,required=false \
    export NODE_EXTRA_CA_CERTS="$( [ -f /run/secrets/extra_ca ] && echo /run/secrets/extra_ca )"; \
    pnpm --filter @estatepro/api deploy --legacy --prod /out/api \
 && pnpm --filter @estatepro/web deploy --legacy --prod /out/web \
 && cp -r apps/web/.next /out/web/.next \
 && rm -rf /out/web/.next/cache
ARG APP_RELEASE=unknown
RUN echo "$APP_RELEASE" > /out/RELEASE

FROM ${NODE_IMAGE} AS api
ENV NODE_ENV=production
WORKDIR /app
COPY --from=build --chown=root:root /out/api /app
COPY --from=build /out/RELEASE /app/RELEASE
COPY --from=demo --chmod=755 deploy/entrypoint.sh /usr/local/bin/demo-entrypoint
COPY --from=demo --chmod=755 bin/outbound-guard.sh /opt/demo/bin/outbound-guard.sh
# Application files belong to root and are read-only for the runtime user.
USER node
EXPOSE 3000
ENTRYPOINT ["/usr/local/bin/demo-entrypoint"]
CMD ["node", "dist/main.js"]

FROM ${NODE_IMAGE} AS web
ENV NODE_ENV=production NEXT_TELEMETRY_DISABLED=1
WORKDIR /app
COPY --from=build --chown=root:root /out/web /app
COPY --from=demo --chmod=755 deploy/entrypoint.sh /usr/local/bin/demo-entrypoint
USER node
EXPOSE 3100
ENTRYPOINT ["/usr/local/bin/demo-entrypoint"]
CMD ["node_modules/.bin/next", "start", "--port", "3100", "--hostname", "0.0.0.0"]

FROM ${PG_IMAGE} AS migrate
COPY --from=build /src/database/migrations /migrations
COPY --from=build /out/RELEASE /migrations/RELEASE
COPY --from=demo --chmod=755 deploy/postgres/migrate.sh /usr/local/bin/demo-migrate
USER postgres
ENTRYPOINT ["/usr/local/bin/demo-migrate"]
