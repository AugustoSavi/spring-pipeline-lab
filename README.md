# Spring pipeline repository

Scripts reutilizáveis de CI/CD para aplicações Spring Boot. Repositório
próprio (`spring-pipeline-lab`,
https://github.com/AugustoSavi/spring-pipeline-lab), consumido por qualquer repositório de aplicação
via checkout do workflow ou clone local. Nada aqui assume pasta irmã: app e
charts são indicados por variáveis/inputs.

```text
. (raiz deste repo)
├── scripts/
│   ├── lib.sh           # configuração e helpers
│   ├── 00-preflight.sh  # valida ferramentas e imprime a configuração
│   ├── 01-test.sh       # Maven test dentro de container
│   ├── 02-build.sh      # imagem ARM64 com buildx
│   ├── 03-scan.sh       # Trivy imagem + fontes + SBOM CycloneDX
│   ├── 04-publish.sh    # docker push para o Zot
│   ├── 05-deploy.sh     # Helm via túnel SSH até o k3s (app e/ou router)
│   ├── 06-hpa.sh        # ajuste do HPA sem redeploy (helm --reuse-values)
│   ├── 07-load-test.sh  # k6 + snapshots do cluster -> reports/scale-report.md
│   ├── 08-publish-charts.sh # helm package+push dos charts (OCI) p/ o Zot
│   ├── load/            # scale-report.py (relatório; cenários k6 moram em repos próprios)
│   ├── gh-summary.sh    # monta o summary do job no GitHub Actions (status, versão, Trivy)
│   ├── maven-settings.xml # mirror do Maven Central (evita HTTP 429)
│   └── pipeline.sh      # orquestra todas as etapas (+ modos deploy/promote)
├── examples/
│   ├── env.example      # variáveis para execução local
│   └── workflows/       # templates de caller (fino) para o repo da aplicação:
│       ├── build.yml    #   chama o reusable build deste repo
│       ├── deploy.yml   #   chama o reusable deploy deste repo
│       ├── hpa.yml      #   chama o reusable hpa deste repo
│       ├── load-test.yml #  chama o reusable de carga/escala deste repo
│       └── promote.yml  #   chama o reusable promote deste repo
├── .github/workflows/   # reusable workflows (workflow_call) de verdade:
│   ├── build.yml        #   test -> build -> scan -> publish (jobs com needs)
│   ├── deploy.yml       #   deploy manual de imagem já publicada
│   ├── hpa.yml          #   ajuste manual do HPA (min/max pods), sem redeploy
│   ├── load-test.yml    #   k6 + snapshots -> relatório de escala (artefato)
│   └── promote.yml      #   promote manual no router, sem reimplantar
└── README.md
```

## Fluxo

```text
Maven test -> build ARM64 -> Trivy (gate HIGH/CRITICAL) -> SBOM
    -> docker push (Zot) -> Helm upgrade -> helm test (/ping)
```

O pipeline para em qualquer falha (`set -euo pipefail`) e nunca publica uma
imagem reprovada no scan. Cada reusable escreve um **summary do job** no
GitHub Actions (`scripts/gh-summary.sh`, etapa `always()`): status
✅/❌/⏹️, workflow/evento/branch/commit/run, versão (tag) e imagem gerada,
digest publicado, e no scan a tabela de achados do Trivy por severidade com
os principais CRITICAL/HIGH, secrets nos fontes (sem valores) e o tamanho
do SBOM. O `reports/summary.md` local (`pipeline.sh`) traz os mesmos dados
resumidos (status, versão, commit, branch, contagens do Trivy).

No GitHub Actions o fluxo é dividido em cinco **reusable workflows**
(`workflow_call`) mantidos neste repo (`.github/workflows/`): `build.yml`
roda as etapas acima em jobs encadeados
(`test → build → scan → publish`, cada um com `needs` no anterior) e publica
a imagem; `deploy.yml` implanta a imagem já publicada com
`pipeline.sh --deploy-only`; `promote.yml` aponta o router com
`pipeline.sh --promote-only`, sem reimplantar a app; `hpa.yml` ajusta só o
HPA da release implantada (`pipeline.sh --hpa-only`, `helm upgrade
--reuse-values`); `load-test.yml` roda k6 contra a app implantada coletando
snapshots do cluster por SSH (relatório de escala como artefato, sem
deploy nem alteração de HPA). O repo da aplicação só
precisa de callers finos (templates em `examples/workflows/`) que definem os
gatilhos — push/PR/manual — e chamam os reusables com `uses:` +
`secrets: inherit`, passando repos/refs/namespace como inputs. Nos templates
deste lab o repo do pipeline é hardcode (`AugustoSavi/spring-pipeline-lab`) e
a ref dos scripts segue a branch do caller (push/dispatch: branch atual; PR:
branch base) — para rodar o caller numa branch `X` da app, crie a branch `X`
neste repo ou fixe a ref com a variable `PIPELINE_REF` no caller.

O Maven usa mirror do Maven Central (Google) via `scripts/maven-settings.xml`
e retry com backoff no `01-test.sh`: o host padrão devolve HTTP 429 com
frequência a partir de runners de CI compartilhados. O `Dockerfile` da app
também copia o seu `maven-settings.xml` e usa cache mount do repositório
local — mantenha os dois mirrors iguais.

## Uso local

Clone os repos da app e dos charts em qualquer caminho e aponte
`APP_DIR`/`HELM_CHART`/`ROUTER_CHART` para eles (ver `examples/env.example`).
Os exemplos abaixo assumem os três clones irmãos em `~/Documentos`
(`spring-app-ping-lab`, `spring-charts-lab`, `spring-pipeline-lab`):

```sh
cp examples/env.example .env.local   # ajuste os caminhos; nunca versione
set -a; source .env.local; set +a

./scripts/pipeline.sh --track blue \
  --values "$APP_DIR/deploy/values-blue.yaml" --promote
```

`--chart`/`HELM_CHART` são obrigatórios para deploy e
`--router-chart`/`ROUTER_CHART` para `--promote` (sem default de monorepo);
o workflow do repo app injeta esses caminhos a partir dos checkouts.

Ou etapa por etapa:

```sh
APP_DIR=../spring-app-ping-lab ./scripts/01-test.sh
APP_DIR=../spring-app-ping-lab IMAGE_REPO=localhost:5000/spring-app ./scripts/02-build.sh
APP_DIR=../spring-app-ping-lab IMAGE_REPO=localhost:5000/spring-app ./scripts/03-scan.sh
APP_DIR=../spring-app-ping-lab IMAGE_REPO=localhost:5000/spring-app ./scripts/04-publish.sh
HELM_CHART=../spring-charts-lab/spring-app ./scripts/05-deploy.sh
```

Modos para operar sobre uma imagem **já publicada** (release do build), os
mesmos usados pelos workflows manuais de deploy/promote:

```sh
# só deploy da trilha (imagem já no Zot; --tag é a tag publicada)
./scripts/pipeline.sh --deploy-only --tag <tag-publicada> --track green \
  --chart ../spring-charts-lab/spring-app \
  --values "$APP_DIR/deploy/values-green.yaml"

# só promote no router (a app NÃO é reimplantada)
./scripts/pipeline.sh --promote-only --track green \
  --router-chart ../spring-charts-lab/spring-router

# só ajuste do HPA (mínimo de pods; max/target opcionais, 0 = manter)
./scripts/pipeline.sh --hpa-only --track green --min-replicas 2 \
  --chart ../spring-charts-lab/spring-app

# só teste de carga/escala k6 (sem deploy; gera reports/scale-report.md)
./scripts/pipeline.sh --load-only --track green \
  --load-duration 60s --load-rate 30
```

## Variáveis

| Variável | Default | Uso |
| --- | --- | --- |
| `APP_DIR` | `$PWD` | raiz da aplicação (com `pom.xml` e `Dockerfile`). |
| `IMAGE_REPO` | `localhost:5000/spring-app` | repositório no Zot (default do app demo; ajuste por app). |
| `IMAGE_TITLE` | basename de `IMAGE_REPO` | label OCI `title` da imagem. |
| `APP_NAME` | `spring-app` | `app.kubernetes.io/name` esperado pelo router. |
| `IMAGE_TAG` | `GITHUB_SHA` ou `git rev-parse` | tag imutável. |
| `PLATFORM` | `linux/arm64` | plataforma da imagem. |
| `REPORTS_DIR` | `$PWD/reports` | logs, scans, SBOM e resumo. |
| `MAVEN_IMAGE` | `maven:3.9-eclipse-temurin-21` | imagem do build/teste. |
| `MAVEN_SETTINGS` | `scripts/maven-settings.xml` | settings do Maven no teste (mirror do Maven Central). |
| `DEPLOY_APP` | `true` | `false` pula a release da app no `05-deploy.sh` (promote-only). |
| `HPA_MIN_REPLICAS` | — (obrigatório no `--hpa-only`) | `minReplicas` desejado (>= 1). |
| `HPA_MAX_REPLICAS` | — | `maxReplicas` desejado; vazio/0 mantém (ou vira o mínimo se menor). |
| `HPA_TARGET_CPU` | — | CPU alvo do HPA (%); vazio/0 mantém o atual. |
| `LOAD_TEST_SCRIPT` | — (obrigatório no `--load-only`) | cenário k6 externo (repo próprio, ex.: `../k6-payment-api-lab/scenarios/payment-load.js`). |
| `LOAD_TEST_EXTRA_ENV` | — | envs extras do cenário, `K=V` por linha (--load-env). |
| `LOAD_TEST_URL` | `http://galaxy-a50:30081` | URL base do k6 (tailnet/forwarder). |
| `LOAD_TEST_DURATION` | `60s` | sustain do k6 (sintaxe de duração do k6). |
| `LOAD_TEST_RATE` | `30` | req/s alvo no sustain (arrival rate). |
| `LOAD_SNAPSHOT_INTERVAL` | `5` | segundos entre snapshots do cluster no `--load-only`. |
| `TRIVY_IMAGE` | `aquasec/trivy:0.77.0` | versão fixa do scanner. |
| `TRIVY_SEVERITY` | `HIGH,CRITICAL` | severidades bloqueantes. |
| `TRIVY_IGNORE_UNFIXED` | `false` | não ignorar vulnerabilidades sem correção. |
| `SECURITY_GATE` | `enforce` | `report` só registra, sem bloquear. |
| `DOCKER_SOCK` | `/var/run/docker.sock` | socket usado pelo Trivy. |
| `SSH_HOST` | `galaxy-a50` | host Tailscale/LAN do Galaxy. |
| `SSH_PORT` | `8022` | porta SSH do Termux. |
| `SSH_USER` | `u0_a260` | usuário do Termux. |
| `K3S_BIN` | `/data/k3s/bin/k3s` | binário do k3s no Galaxy. |
| `KUBECONFIG_REMOTE` | `/data/k3s/kubeconfig.yaml` | kubeconfig no Galaxy. |
| `API_LOCAL_PORT` | `16443` | porta local do túnel para a API. |
| `HELM_CHART` | — (obrigatório p/ deploy) | caminho do chart `spring-app` clonado. |
| `ROUTER_CHART` | — (obrigatório p/ `--promote`) | caminho do chart `spring-router` clonado. |
| `NAMESPACE` | `apps` | namespace do deploy. |
| `RELEASE` | `${APP_NAME}[-track]` | release Helm. |
| `HELM_ATOMIC` | `true` | rollback automático em falha. |
| `HELM_TESTS` | `true` | executa `helm test` após o deploy. |

## Evidência de carga e escala

Experimento local executado contra o k3s do Galaxy A50 (trilha ativa
`green`, HPA 1→2 @70% CPU), 2026-12-12: `pipeline.sh --load-only --track
green --load-duration 60s --load-rate 30`. Resultado: 2.054 requisições,
0 falhas, p95 de 141 ms e p99 de 220 ms; o HPA escalou de 1 para 2
réplicas (primeiro scale-out observado em ~50s nos snapshots) e as
amostras de `/whoami` pós-teste distribuíram 7/5 entre os dois pods.
Relatório completo versionado em
[`examples/scale-report-2026-12-12.md`](examples/scale-report-2026-12-12.md);
pela CI, o workflow manual `load-test.yml` do repo da app reproduz o
experimento e publica os relatórios brutos como artefato da run.

## Registry e k3s

O pipeline usa `localhost:5000` como referência da imagem. No runner, essa
porta é um túnel SSH para o Zot do Galaxy; no k3s, `localhost:5000` é o próprio
Zot. O `registries.yaml` do k3s precisa declarar esse mirror como HTTP:

```yaml
mirrors:
  "localhost:5000":
    endpoint:
      - "http://127.0.0.1:5000"
```

O deploy abre um túnel separado para `127.0.0.1:6443` (API do k3s), copia o
kubeconfig por SSH, troca o `server` para a porta local e roda o Helm. Nenhum
Helm/kubectl é necessário no celular.

## Flags do pipeline

```text
--no-deploy          para depois do publish
--no-publish         mantém a imagem apenas local
--skip-tests         não roda Maven
--skip-scan          não roda Trivy
--deploy-only        só deploy de imagem já publicada (pula o resto)
--promote-only       só promote no router (DEPLOY_APP=false)
--hpa-only           só ajusta o HPA da release (sem redeploy)
--min-replicas N     mínimo de pods do HPA (obrigatório no --hpa-only)
--max-replicas N     máximo de pods (0 = manter)
--target-cpu N       CPU alvo do HPA em % (0 = manter)
--load-only          só k6 + snapshots + relatório de escala
--load-script PATH   cenário k6 externo (obrigatório no --load-only)
--load-env K=V       env extra p/ o cenário k6 (repetível)
--load-url URL       URL base do k6 (default LOAD_TEST_URL)
--load-duration DUR  sustain do k6 (default LOAD_TEST_DURATION)
--load-rate N        req/s alvo no sustain (default LOAD_TEST_RATE)
--tag TAG            tag imutável
--track blue|green   trilha blue/green
--promote            aponta o spring-router para a trilha
--chart PATH         chart spring-app
--router-chart PATH  chart spring-router
--values PATH        values do app
--namespace NS       namespace
--release NAME       release
```

## Rollback

```sh
# volta a imagem anterior na trilha
helm -n apps history spring-app-blue
helm -n apps rollback spring-app-blue <revision>

# volta o tráfego para a outra trilha (ajuste o caminho do repo de charts)
helm -n apps upgrade spring-router ../spring-charts-lab/spring-router \
  --set appName=spring-app --set activeTrack=green
```

## Segurança

- Não há credenciais nos scripts nem nos values; `.env.local` (a partir de
  `examples/env.example`) está no `.gitignore` e nunca deve ser versionado.
- Zot é HTTP sem autenticação; use apenas na rede local/Tailnet e não exponha a
  porta `5000` na internet.
- O gate HIGH/CRITICAL é bloqueante por padrão. Exceções devem ser
  documentadas e revisadas, não silenciadas com `SECURITY_GATE=report`.
