# mwaeckerlin/mcp-github and mwaeckerlin/mcp-gitea as their recorded answers,
# on the Node.js of the gateway image, see server.mjs
FROM mwaeckerlin/opencode:gateway
COPY server.mjs mcp-github.json mcp-gitea.json /app/mcp-simulated/
HEALTHCHECK NONE
CMD ["/app/mcp-simulated/server.mjs"]
