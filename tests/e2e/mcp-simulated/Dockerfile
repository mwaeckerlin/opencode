# mwaeckerlin/mcp-github and mwaeckerlin/mcp-gitea as their recorded answers,
# on the Node.js of the gateway image under test, see server.mjs
ARG GATEWAY_IMAGE
FROM ${GATEWAY_IMAGE}
COPY server.mjs mcp-github.json mcp-gitea.json /app/mcp-simulated/
HEALTHCHECK NONE
USER ${RUN_USER}
CMD ["/app/mcp-simulated/server.mjs"]
