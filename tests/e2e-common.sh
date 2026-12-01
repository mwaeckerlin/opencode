# Shared by the end-to-end scripts, which set COMPOSE to their compose command.

# waits until a service is healthy, or running where it has no health check;
# prints the end of its log and fails when it gets unhealthy or after 600s
wait_healthy() {
    local service="$1" id
    id=$("${COMPOSE[@]}" ps -q "${service}")
    for _ in $(seq 1 120); do
        case "$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}' "${id}" 2>/dev/null)" in
            healthy|running) return 0 ;;
            unhealthy) break ;;
        esac
        sleep 5
    done
    "${COMPOSE[@]}" logs --tail 60 "${service}"
    return 1
}
