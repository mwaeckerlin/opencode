# Authentik, the identity provider of tests/run-oidc-e2e.sh, with the
# blueprint of its test user, providers, applications and outpost. The vendor
# publishes no tag latest; tests/run-oidc-e2e.sh passes the newest release
# that tests/authentik-release.py reads from GitHub.
ARG AUTHENTIK_VERSION
FROM ghcr.io/goauthentik/server:${AUTHENTIK_VERSION:?set-AUTHENTIK_VERSION-to-the-newest-Authentik-release}
COPY --chown=1000:1000 blueprints /blueprints/custom
USER 1000:1000
