# Traefik routes /opencode to the image and leaves the path as it is, the way
# the deployment routes it.
FROM traefik
COPY traefik.yml /etc/traefik/traefik.yml
COPY dynamic.yml /etc/traefik/dynamic.yml
USER 65534:65534
