# Traefik with the forward auth of the Authentik outpost in front of the
# sandboxes of tests/run-oidc-e2e.sh
FROM traefik
COPY traefik.yml /etc/traefik/traefik.yml
COPY dynamic.yml /etc/traefik/dynamic.yml
USER 65534:65534
