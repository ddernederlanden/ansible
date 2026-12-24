# compose_apps

Per-app compose templates and fragments, kept outside the `docker_compose`
role logic. Each app directory holds the templates referenced by a
`docker_compose_projects` entry in host_vars (see
`docs/docker-compose.md` and the `docker_compose` role README).
