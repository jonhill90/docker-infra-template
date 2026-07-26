# Runbook: observability

## What is collected

| Source | Into | Retention |
|---|---|---|
| Traefik metrics (`:8082`) | Prometheus | `PROMETHEUS_RETENTION_TIME` (7d) |
| Host metrics (node-exporter) | Prometheus | as above |
| Container metrics (cAdvisor) | Prometheus | as above |
| All container logs (promtail) | Loki | 168h, in `loki.yml` |
| Traces (OTLP 4317/4318) | Tempo | 72h, in `tempo.yml` |

Grafana has all three wired as datasources, with Loki→Tempo trace correlation on
a `traceID=` pattern in log lines.

## Dashboards

Four are provisioned from
`config/observability/grafana/provisioning/dashboards/`: cAdvisor, node-exporter,
Traefik, and Loki logs. They are managed as files — a dashboard edited in the UI
reverts on redeploy. To change one, export its JSON from Grafana and commit it.

## Alerts

`config/observability/prometheus/alerts.yml` defines:

| Alert | Fires when |
|---|---|
| `ServiceDown` | a scrape target is down 5m |
| `HighMemoryUsage` | a container exceeds 90% of its limit for 5m |
| `DiskSpaceRunningLow` | root filesystem below 15% for 10m |
| `LokiIngestionErrors` | Loki reports ingestion errors |
| `TempoIngestionErrors` | Tempo reports append failures |

**They are evaluated but not routed anywhere.** There is no Alertmanager in this
template — alerts show in Prometheus at `/alerts` and in Grafana. Wiring a
destination is deferred; add Alertmanager as another stack if you need paging.

## Checking

```bash
bash scripts/ops.sh health

# Targets, from the host
docker exec ${PROJECT_NAME}-prometheus \
  wget -qO- 'http://localhost:9090/api/v1/targets?state=any' | jq '.data.activeTargets[] | {job:.labels.job, health}'

# Firing alerts
docker exec ${PROJECT_NAME}-prometheus \
  wget -qO- http://localhost:9090/api/v1/alerts | jq '.data.alerts[] | {name:.labels.alertname, state}'
```

## Adding a scrape target

Edit `config/observability/prometheus/prometheus.yml.tmpl` — container names are
prefixed, so use the template form:

```yaml
  - job_name: myapp
    static_configs:
      - targets: ["${PROJECT_NAME}-myapp:8080"]
```

```bash
bash scripts/render.sh
docker exec ${PROJECT_NAME}-prometheus kill -HUP 1   # --web.enable-lifecycle is on
```

The target must share a network with Prometheus (`internal` or `edge`).

## Troubleshooting

**A target is down.** Prometheus reaches containers by name on a shared network.
Check both:

```bash
docker inspect ${PROJECT_NAME}-prometheus -f '{{json .NetworkSettings.Networks}}' | jq keys
docker exec ${PROJECT_NAME}-prometheus wget -qO- http://<target>:<port>/metrics | head
```

**No logs in Loki.** promtail discovers containers through the Docker socket.

```bash
bash scripts/ops.sh logs promtail | tail -30
```

**Grafana shows no data.** Check the datasource resolves from inside the
container — `provisioning/datasources/datasources.yml` uses bare service names,
which requires Grafana on the `internal` network:

```bash
docker exec ${PROJECT_NAME}-grafana wget -qO- http://prometheus:9090/-/healthy
```

**Disk filling up.** Lower `PROMETHEUS_RETENTION_SIZE`, or Loki's
`retention_period` in `config/observability/loki/loki.yml`.

```bash
docker system df -v | grep ${PROJECT_NAME}
```
