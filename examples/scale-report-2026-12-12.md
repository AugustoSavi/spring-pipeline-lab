# Relatório de carga e escala (k6 + HPA)

| Campo | Valor |
| --- | --- |
| Namespace | `apps` |
| HPA / release | `spring-app-green` |
| Trilha | `green` |
| URL alvo | `http://galaxy-a50:30081` |
| Taxa alvo (sustain) | `30` req/s |
| Duração do sustain | `60s` |
| Exit code do k6 | `0` (0 = thresholds OK) |

## Resultados do k6

| Métrica | Valor |
| --- | --- |
| Requisições HTTP | 2054 |
| Falhas HTTP | 0 (0.0%) |
| Checks aprovados | 4108/4108 (100.0%) |
| Duração observada (pontos) | 74.8 s |
| Latência média | 29.0 ms |
| Latência p50 | 14.1 ms |
| Latência p90 | 60.8 ms |
| Latência p95 | 141.0 ms |
| Latência p99 | 219.5 ms |
| Latência máxima | 389.8 ms |

## Escala observada no cluster

| Métrica | Valor |
| --- | --- |
| Snapshots coletados | 12 |
| HPA minReplicas | 1 |
| HPA maxReplicas | 2 |
| HPA target CPU | 70% |
| Réplicas HPA (inicial → máxima) | 1 → 2 |
| Pods Ready (máximo) | 2 |
| Tempo até o primeiro scale-out | 50s |
| Pico de CPU por pod | 934m (`spring-app-green-7ccd9b9795-zkrns`) |
| Escala horizontal observada | sim |

## Distribuição por pod (`/whoami`, amostras pós-teste)

- `spring-app-green-7ccd9b9795-76jzq`: 7
- `spring-app-green-7ccd9b9795-zkrns`: 5

## Arquivos

- `k6-summary.json` / `k6-results.json`: métricas brutas do k6.
- `load-snapshots/`: `kubectl get hpa,pods,deploy -o json` + `top pods` durante o teste.
- `whoami-samples.txt`: respostas de `/whoami` logo após o teste.

