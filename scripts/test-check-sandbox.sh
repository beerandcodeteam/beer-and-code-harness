#!/usr/bin/env bash
#
# test-check-sandbox.sh — suite red/green do scripts/check-sandbox.sh.
#
# Monta um projeto auditado valido em diretorio temporario (com sandbox em
# .spec/security/sandbox/) e aplica uma mutacao por caso. Nenhuma rede, nenhum
# docker de verdade: binarios fake `docker` e `curl` entram no PATH e o sandbox.sh
# da fixture simula o runtime; o comportamento e escolhido por variaveis FAKE_*.
# Roda a suite inteira uma vez por implementacao de awk disponivel (gawk, mawk,
# busybox) — o gate precisa dar o mesmo veredito em todas.
#
# Uso: scripts/test-check-sandbox.sh [nome-do-caso]   (exit 0 = tudo verde)

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# CHECK_SANDBOX_BIN permite apontar para uma copia patchada (prova red).
CHECK="${CHECK_SANDBOX_BIN:-$ROOT/scripts/check-sandbox.sh}"
ONLY="${1:-}"

TMP=$(mktemp -d)
TMP=$(cd "$TMP" && pwd -P)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
FLAVOR=""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

ok()  { PASS=$((PASS + 1)); echo -e "  ${GREEN}ok${NC}   $1"; }
bad() { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

# Um ambiente herdado nao pode mudar o veredito da suite.
unset COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PROFILES
unset FAKE_UP FAKE_HEALTH FAKE_RESET FAKE_FP FAKE_DOWN FAKE_DIRTY FAKE_CONTAINERS FAKE_NETMODE FAKE_PRIV
unset FAKE_PORTS FAKE_NET FAKE_MOUNT FAKE_GW FAKE_HOST_PORTS FAKE_GW_OPEN FAKE_BASE FAKE_BASE_CODE
unset FAKE_EGRESS_IP FAKE_EGRESS_HOST

# ---------------------------------------------------------------------------
# Binarios fake: docker e curl
# ---------------------------------------------------------------------------

BIN="$TMP/bin"
ST="$TMP/state"
APP_ID="aaaaaaaaaaaa1111aaaaaaaaaaaa1111"
RUN_ID="bbbbbbbbbbbb2222bbbbbbbbbbbb2222"

make_mocks() {
  mkdir -p "$BIN"

  cat > "$BIN/docker" << 'MOCK'
#!/usr/bin/env bash
set -uo pipefail
st="${FAKE_STATE:?}"
root="${FAKE_ROOT:?}"
echo "docker $*" >> "$st/docker.log"
cat >> "$st/stdin" 2> /dev/null

# A1: variaveis do Compose herdadas nao podem chegar a nenhuma chamada.
[ -z "${COMPOSE_FILE:-}" ] || echo "LEAK COMPOSE_FILE" >> "$st/leaks"
[ -z "${COMPOSE_PROFILES:-}" ] || echo "LEAK COMPOSE_PROFILES" >> "$st/leaks"
case "${COMPOSE_PROJECT_NAME:-demo-secsandbox}" in
  demo-secsandbox) ;;
  *) echo "LEAK COMPOSE_PROJECT_NAME" >> "$st/leaks" ;;
esac

app="aaaaaaaaaaaa1111aaaaaaaaaaaa1111"

case "${1:-}" in
  compose)
    shift
    proj=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -p) proj="$2"; shift 2 ;;
        -f) shift 2 ;;
        *)  break ;;
      esac
    done
    case "${1:-}" in
      up)   touch "$st/up" ;;
      down) [ "${FAKE_DOWN:-}" = "leave" ] || rm -f "$st/up" ;;
      ps)
        # so o gate lista containers, e sempre com o projeto explicito
        [ "$proj" = "demo-secsandbox" ] || echo "LEAK ps sem -p demo-secsandbox" >> "$st/leaks"
        if [ -f "$st/up" ]; then
          echo "$app"
          [ "${FAKE_CONTAINERS:-2}" = "1" ] || echo "bbbbbbbbbbbb2222bbbbbbbbbbbb2222"
        fi
        ;;
    esac
    ;;
  inspect)
    fmt="$3"; id="$4"
    case "$fmt" in
      *NetworkMode*)
        if [ "${FAKE_NETMODE:-}" = "host" ] && [ "$id" = "$app" ]; then echo host; else echo demo-secsandbox_default; fi ;;
      *Privileged*)
        if [ "${FAKE_PRIV:-}" = "1" ] && [ "$id" = "$app" ]; then echo true; else echo false; fi ;;
      *PortBindings*)
        if [ "${FAKE_PORTS:-}" = "1" ] && [ "$id" = "$app" ]; then echo 1; else echo 0; fi ;;
      *NetworkSettings*)
        echo "net0000internal"
        if [ "${FAKE_NET:-}" = "open" ] && [ "$id" = "$app" ]; then echo "net1111open"; fi ;;
      *Mounts*)
        if [ "$id" = "$app" ]; then
          rw=false
          [ "${FAKE_MOUNT:-}" = "rw" ] && rw=true
          printf 'bind\t%s\t%s\n' "$root/app" "$rw"
          printf 'bind\t%s\tfalse\n' "$root/.spec/security/sandbox/.env.sandbox"
          printf 'volume\t/var/lib/docker/volumes/demo-secsandbox_storage/_data\ttrue\n'
          case "${FAKE_MOUNT:-}" in
            sock)   printf 'bind\t/var/run/docker.sock\ttrue\n' ;;
            root)   printf 'bind\t%s\tfalse\n' "$root" ;;
            dotenv) printf 'bind\t%s\tfalse\n' "$root/.env" ;;
            git)    printf 'bind\t%s\tfalse\n' "$root/.git/config" ;;
            spec)   printf 'bind\t%s\tfalse\n' "$root/.spec" ;;
          esac
        else
          printf 'bind\t%s\tfalse\n' "$root/.spec/security/sandbox/personas.env"
        fi
        ;;
    esac
    ;;
  network)
    fmt="$4"; net="$5"
    case "$fmt" in
      *Internal*) if [ "$net" = "net1111open" ]; then echo false; else echo true; fi ;;
      *Gateway*)  if [ "${FAKE_GW:-}" = "none" ]; then echo " "; else echo "172.30.0.1 "; fi ;;
    esac
    ;;
  ps)
    case "${FAKE_HOST_PORTS:-}" in
      dev)
        echo "0.0.0.0:3306->3306/tcp, :::3306->3306/tcp"
        echo "6379/tcp"
        echo "0.0.0.0:8000-8001->8000-8001/tcp"
        ;;
      many)
        p=9000
        while [ "$p" -lt 9050 ]; do echo "0.0.0.0:$p->80/tcp"; p=$((p + 1)); done
        ;;
    esac
    ;;
esac
exit 0
MOCK

  cat > "$BIN/curl" << 'MOCK'
#!/usr/bin/env bash
set -uo pipefail
st="${FAKE_STATE:?}"
url=""; fmt=""
while [ $# -gt 0 ]; do
  case "$1" in
    -w) fmt="$2"; shift 2 ;;
    -o | --connect-timeout | --max-time | -X) shift 2 ;;
    http://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
echo "curl $url" >> "$st/curl.log"

code=000; tc=0.000000; rc=7
case "$url" in
  http://app:8080/mutate)
    echo mutated > "$st/data"; code=200; tc=0.001200; rc=0 ;;
  http://app:8080*)
    if [ "${FAKE_BASE:-}" != "down" ]; then code="${FAKE_BASE_CODE:-200}"; tc=0.001200; rc=0; fi ;;
  http://1.1.1.1*)
    if [ "${FAKE_EGRESS_IP:-}" = "open" ]; then code=301; tc=0.020000; rc=0; else rc=28; fi ;;
  http://example.com*)
    if [ "${FAKE_EGRESS_HOST:-}" = "open" ]; then code=200; tc=0.030000; rc=0; else rc=6; fi ;;
  *)
    # gateway:porta — "aberto" = TCP conecta, mesmo sem resposta HTTP
    hp="${url#http://}"; hp="${hp%/}"
    case " ${FAKE_GW_OPEN:-} " in
      *" $hp "*) tc=0.000900; rc=52 ;;
    esac
    ;;
esac
if [ -n "$fmt" ]; then
  out="${fmt//'%{http_code}'/$code}"
  out="${out//'%{time_connect}'/$tc}"
  printf '%s' "$out"
fi
exit "$rc"
MOCK

  # timeout fake: registra a duracao pedida e executa o comando.
  cat > "$BIN/timeout" << 'MOCK'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_STATE:?}/timeout.log"
shift
exec "$@"
MOCK

  chmod +x "$BIN/docker" "$BIN/curl" "$BIN/timeout"
  echo "MARKER-STDIN" > "$TMP/stdin.txt"
}

# ---------------------------------------------------------------------------
# Fixture valida: projeto auditado + sandbox
# ---------------------------------------------------------------------------

make_fixture() {
  local proj="$1" dir="$1/.spec/security"
  rm -rf "$proj"
  mkdir -p "$proj/app" "$proj/config" "$dir/sandbox"

  cat > "$proj/.env" << 'EOF'
APP_NAME=Demo
APP_ENV=local
APP_KEY=base64:REALrealREALrealREALrealREALreal0000000000=
DB_PASSWORD="real-db-password-9f3a"
MAIL_MAILER=smtp
CACHE_STORE=database
AWS_DEFAULT_REGION=us-east-1
STRIPE_SECRET=sk_live_REALREALREAL1234
EOF

  cat > "$proj/.env.example" << 'EOF'
APP_NAME=Laravel
APP_ENV=local
APP_KEY=
DB_PASSWORD=
MAIL_MAILER=smtp
CACHE_STORE=database
AWS_DEFAULT_REGION=us-east-1
STRIPE_SECRET=
EOF

  cat > "$dir/ACCESS.md" << 'EOF'
# Access Matrix: demo

## Roles

| Papel | Definição | Evidência |
|---|---|---|
| guest | não autenticado | — |
| user | autenticado | `config/auth.php` |
| admin | `is_admin` | `app/Models/User.php:30` |
| billing-webhook | ator de serviço (assinatura HMAC) | `routes/api.php:12` |

## Matrix

| ID | Entrada | guest | user | admin | billing-webhook | Fonte | Confiança |
|---|---|---|---|---|---|---|---|
| E001 | `http POST /login` | allow | allow | allow | deny | rota pública | medium |
EOF

  cat > "$dir/SANDBOX.md" << 'EOF'
# Sandbox: demo

## Services

- app, runner, db, mail

## Fakes

- e-mail: mailpit dentro da rede do sandbox

## Personas

- user A/B, admin A/B, billing-webhook (token)

## Reset

- dump do banco restaurado + volume de storage recriado

## Isolation

- rede default internal, nenhuma porta publicada

## Limits

- gateway de pagamento: sem fake, itens reportados como nao confirmados
EOF

  cat > "$dir/sandbox/compose.yaml" << 'EOF'
# Sandbox da auditoria — projeto Compose proprio, sem rede externa.
name: demo-secsandbox

services:
  app:
    build:
      context: ./image
    env_file:
      - ./.env.sandbox
    volumes:
      - ../../../app:/var/www/html/app:ro
      - ../../../config:/var/www/html/config:ro
      - ./.env.sandbox:/var/www/html/.env:ro
      - storage:/var/www/html/storage
    tmpfs:
      - /tmp
    depends_on:
      - db
    healthcheck:
      test: ["CMD", "curl", "-fsS", "http://localhost:8080/up"]
      interval: 5s
  runner:
    image: curlimages/curl:8.8.0
    command: ["sleep", "infinity"]
    volumes:
      - ./personas.env:/sandbox/personas.env:ro
  db:
    image: mysql:8.4
    environment:
      MYSQL_DATABASE: sandbox
      MYSQL_ROOT_PASSWORD: sandbox-root-fake
    volumes:
      - dbdata:/var/lib/mysql
  mail:
    image: axllent/mailpit:v1.20

networks:
  default:
    internal: true

volumes:
  storage:
  dbdata:
EOF

  cat > "$dir/sandbox/sandbox.sh" << 'EOF'
#!/usr/bin/env bash
# sandbox.sh — contrato de maquina do sandbox (fixture de teste: o runtime e simulado).
set -uo pipefail

SANDBOX_DIR="$(cd "$(dirname "$0")" && pwd)"
export COMPOSE_PROJECT_NAME=demo-secsandbox
export COMPOSE_PROFILES=

dc() { docker compose -f "$SANDBOX_DIR/compose.yaml" "$@"; }

ST="${FAKE_STATE:?}"
echo "$*" >> "$ST/calls"
cat >> "$ST/stdin" 2> /dev/null
cmd="${1:-}"
[ $# -gt 0 ] && shift

case "$cmd" in
  up)
    [ "${FAKE_UP:-}" = "fail" ] && exit 1
    dc up -d
    echo pristine > "$ST/data"
    [ "${FAKE_DIRTY:-}" = "1" ] && echo x > "$SANDBOX_DIR/runtime.txt"
    exit 0
    ;;
  health)
    [ "${FAKE_HEALTH:-}" = "fail" ] && exit 1
    [ "${FAKE_HEALTH:-}" = "fail-after-reset" ] && [ -f "$ST/reset-done" ] && exit 1
    exit 0
    ;;
  reset)
    [ "${FAKE_RESET:-}" = "fail" ] && exit 1
    [ "${FAKE_RESET:-}" = "noop" ] || echo pristine > "$ST/data"
    touch "$ST/reset-done"
    exit 0
    ;;
  fingerprint)
    case "${FAKE_FP:-}" in
      random)
        n=$(cat "$ST/fpn" 2> /dev/null || echo 0)
        n=$((n + 1))
        echo "$n" > "$ST/fpn"
        echo "fp-$n"
        ;;
      blind)    echo "fp-constant" ;;
      twolines) echo "fp-a"; echo "fp-b" ;;
      broken)   exit 1 ;;
      *)        echo "fp-$(cat "$ST/data")" ;;
    esac
    ;;
  exec)
    if [ "${1:-}" = "--in" ]; then shift 2; fi
    SANDBOX_BASE_URL="http://app:8080" SANDBOX_PERSONAS="$SANDBOX_DIR/personas.env" sh "$1" < /dev/null
    exit $?
    ;;
  status)
    if [ -f "$ST/up" ]; then echo running; else echo stopped; fi
    ;;
  down)
    [ "${FAKE_DOWN:-}" = "fail" ] && exit 1
    dc down -v
    ;;
  *)
    echo "uso: sandbox.sh up|health|reset|fingerprint|exec|status|down" >&2
    exit 2
    ;;
esac
EOF
  chmod +x "$dir/sandbox/sandbox.sh"

  cat > "$dir/sandbox/.env.sandbox" << 'EOF'
APP_NAME=Demo-Sandbox
APP_ENV=testing
APP_KEY=base64:FAKEfakeFAKEfakeFAKEfakeFAKEfake1111111111=
DB_HOST=db
DB_PASSWORD=sandbox-root-fake
MAIL_MAILER=smtp
CACHE_STORE=database
AWS_DEFAULT_REGION=us-east-1
STRIPE_SECRET=sk_test_fake_sandbox_0000
EOF

  cat > "$dir/sandbox/personas.env" << 'EOF'
# Credenciais sinteticas — so existem dentro do sandbox.
PERSONA_USER_A_LOGIN=alice@sandbox.test
PERSONA_USER_A_PASSWORD=alice-sandbox-pass
PERSONA_USER_B_LOGIN=bob@sandbox.test
PERSONA_USER_B_PASSWORD=bob-sandbox-pass
PERSONA_ADMIN_A_LOGIN=root-a@sandbox.test
PERSONA_ADMIN_A_PASSWORD=root-a-sandbox-pass
PERSONA_ADMIN_B_LOGIN=root-b@sandbox.test
PERSONA_ADMIN_B_PASSWORD=root-b-sandbox-pass
PERSONA_BILLING_WEBHOOK_TOKEN=whk_fake_sandbox_token_01
EOF

  cat > "$dir/sandbox/selftest-mutate.sh" << 'EOF'
#!/bin/sh
# Muda estado da aplicacao (formato de PoC) — o gate usa para provar o reset.
curl -s -o /dev/null -X POST "$SANDBOX_BASE_URL/mutate"
EOF
}

# ---------------------------------------------------------------------------
# Helpers de caso
# ---------------------------------------------------------------------------

P=""
D=""
SBX=""
OUT=""
RC=0
ARGS=()
FAKE_ENV=()

fresh() {
  P="$TMP/case/proj"; D="$P/.spec/security"; SBX="$D/sandbox"; OUT="$TMP/out.txt"
  ARGS=(); FAKE_ENV=()
  rm -rf "$ST"; mkdir -p "$ST"
  make_fixture "$P"
}

run() {
  env FAKE_STATE="$ST" FAKE_ROOT="$P" ${FAKE_ENV[@]+"${FAKE_ENV[@]}"} bash "$CHECK" ${ARGS[@]+"${ARGS[@]}"} "$D" < "$TMP/stdin.txt" > "$OUT" 2>&1
  RC=$?
}

expect_pass() {
  run
  if [ "$RC" -eq 0 ]; then ok "$1"; else bad "$1 (exit $RC)"; sed 's/^/        /' "$OUT"; fi
}

expect_fail() {
  local msg="$1" needle="$2"
  run
  if [ "$RC" -eq 0 ]; then bad "$msg (passou, deveria reprovar)"; return; fi
  if grep -qF -- "$needle" "$OUT"; then ok "$msg"; else bad "$msg (reprovou sem '$needle')"; sed 's/^/        /' "$OUT"; fi
}

expect_out() {
  local msg="$1" needle="$2"
  if grep -qF -- "$needle" "$OUT"; then ok "$msg"; else bad "$msg (nao achou '$needle')"; sed 's/^/        /' "$OUT"; fi
}

expect_absent() {
  local msg="$1" needle="$2"
  if grep -qF -- "$needle" "$OUT"; then bad "$msg (achou '$needle')"; else ok "$msg"; fi
}

expect_true() {
  local msg="$1"
  shift
  if "$@" > /dev/null 2>&1; then ok "$msg"; else bad "$msg"; fi
}

expect_false() {
  local msg="$1"
  shift
  if "$@" > /dev/null 2>&1; then bad "$msg"; else ok "$msg"; fi
}

called() { grep -qx -- "$1" "$ST/calls"; }

# Chamada do sandbox.sh com timeout diferente de 1800s (up) / 300s (resto)?
odd_timeouts() {
  grep -E 'sandbox\.sh' "$ST/timeout.log" | grep -qvE '^(1800 bash .* up|300 bash .* (health|reset|fingerprint|exec .*|down))$'
}

# Mutacoes do compose.yaml (o texto entra por arquivo: nada de escape de sed).
after_line() {
  printf '%s\n' "$3" > "$TMP/insert.txt"
  sed -i "/^$2\$/r $TMP/insert.txt" "$1"
}
runner_key() { after_line "$SBX/compose.yaml" '  runner:' "    $1"; }
runner_vol() { after_line "$SBX/compose.yaml" '      - \.\/personas\.env:\/sandbox\/personas\.env:ro' "      - $1"; }
app_vol()    { after_line "$SBX/compose.yaml" '      - storage:\/var\/www\/html\/storage' "      - $1"; }
set_context() {
  sed -i '/^      context: /d' "$SBX/compose.yaml"
  after_line "$SBX/compose.yaml" '    build:' "      context: $1"
}

# ---------------------------------------------------------------------------
# Casos — estatico
# ---------------------------------------------------------------------------

case_valid() {
  fresh
  expect_pass "sandbox valido passa no estatico"
  expect_out  "SUMMARY do estatico" "SUMMARY static_errors=0 live=skipped reset_seconds=na approval=none errors=0 warnings=0"
  expect_out  "contagem do compose" "servicos: 4 · redes: 1 · volumes nomeados: 2"
  expect_out  "contagem de personas" "variaveis: 9 · papeis exigidos (sem guest): 3"
  expect_true "SUMMARY e a ultima linha" grep -q '^SUMMARY ' <(tail -n 1 "$OUT")
  expect_false "estatico nao chama sandbox.sh nem docker" test -e "$ST/calls" -o -e "$ST/docker.log"
  expect_false "estatico nao escreve em sandbox/" test -e "$SBX/.gate" -o -e "$SBX/APPROVED"
}

# A9: fixture escrita seguindo agents/security-sandbox.md ao pe da letra — o que
# o documento manda o agente escrever tem de passar no gate.
make_agent_doc_fixture() {
  mkdir -p "$SBX/image" "$SBX/runner" "$SBX/stub" "$SBX/seed"

  cat > "$SBX/compose.yaml" << 'EOF'
name: demo-secsandbox

services:
  app:
    build:
      context: ./image
    command:
      - php
      - artisan
      - serve
      - --host=0.0.0.0
      - --port=8080
    env_file: .env.sandbox
    environment:
      SANDBOX_BASE_URL: http://app:8080
      SANDBOX_PERSONAS: /sandbox/personas.env
    volumes:
      - ../../../app:/var/www/html/app:ro
      - ../../../artisan:/var/www/html/artisan:ro
      - ../../../bootstrap:/var/www/html/bootstrap:ro
      - ../../../config:/var/www/html/config:ro
      - ../../../database:/var/www/html/database:ro
      - ../../../public:/var/www/html/public:ro
      - ../../../resources:/var/www/html/resources:ro
      - ../../../routes:/var/www/html/routes:ro
      - ./.env.sandbox:/var/www/html/.env:ro
      - ./personas.env:/sandbox/personas.env:ro
      - ./seed:/sandbox/seed:ro
      - storage:/var/www/html/storage
      - bootstrap-cache:/var/www/html/bootstrap/cache
    tmpfs:
      - /tmp
    depends_on:
      db:
        condition: service_healthy
      cache:
        condition: service_healthy
    healthcheck:
      test:
        - CMD
        - curl
        - -fsS
        - -o
        - /dev/null
        - http://localhost:8080/up
      interval: 2s
      timeout: 3s
      retries: 30
  worker:
    build:
      context: ./image
    command:
      - php
      - artisan
      - queue:work
      - --tries=1
    env_file: .env.sandbox
    volumes:
      - ../../../app:/var/www/html/app:ro
      - ../../../artisan:/var/www/html/artisan:ro
      - ../../../bootstrap:/var/www/html/bootstrap:ro
      - ../../../config:/var/www/html/config:ro
      - ../../../database:/var/www/html/database:ro
      - ../../../resources:/var/www/html/resources:ro
      - ../../../routes:/var/www/html/routes:ro
      - ./.env.sandbox:/var/www/html/.env:ro
      - storage:/var/www/html/storage
      - bootstrap-cache:/var/www/html/bootstrap/cache
    tmpfs:
      - /tmp
    depends_on:
      db:
        condition: service_healthy
  runner:
    build:
      context: ./runner
    command:
      - sleep
      - infinity
    environment:
      SANDBOX_BASE_URL: http://app:8080
      SANDBOX_PERSONAS: /sandbox/personas.env
    volumes:
      - ./personas.env:/sandbox/personas.env:ro
    tmpfs:
      - /tmp
  db:
    image: mysql:8.4
    environment:
      MYSQL_DATABASE: sandbox
      MYSQL_USER: sandbox
      MYSQL_PASSWORD: sbx-db-7Qm2vK9wXe
      MYSQL_ROOT_PASSWORD: sbx-root-4Lp8nZ1tYc
    tmpfs:
      - /var/lib/mysql
    volumes:
      - dbsnap:/snapshot
    healthcheck:
      test:
        - CMD
        - mysqladmin
        - ping
        - -h
        - 127.0.0.1
      interval: 2s
      timeout: 3s
      retries: 30
  cache:
    image: redis:7.4-alpine
    healthcheck:
      test:
        - CMD
        - redis-cli
        - ping
      interval: 2s
      retries: 30
  mail:
    image: axllent/mailpit:v1.20
  stub:
    build:
      context: ./stub

networks:
  default:
    driver: bridge
    internal: true
    driver_opts:
      com.docker.network.bridge.gateway_mode_ipv4: isolated
      com.docker.network.bridge.gateway_mode_ipv6: isolated

volumes:
  storage:
  bootstrap-cache:
  dbsnap:
EOF

  cat > "$SBX/image/Dockerfile" << 'EOF'
FROM php:8.3-cli
WORKDIR /var/www/html
COPY composer.json composer.lock ./
RUN composer install --no-dev --no-scripts --no-interaction
EOF

  cat > "$SBX/sandbox.sh" << 'EOF'
#!/usr/bin/env bash
# sandbox.sh — machine contract of the audit sandbox. Run from the repository root.
set -uo pipefail

SANDBOX_DIR=.spec/security/sandbox
[ -f "$SANDBOX_DIR/compose.yaml" ] || { echo "sandbox.sh: run it from the repository root" >&2; exit 1; }

export COMPOSE_PROJECT_NAME=demo-secsandbox
export COMPOSE_PROFILES=

dc() { docker compose -f "$SANDBOX_DIR/compose.yaml" "$@"; }

BASE_URL=http://app:8080

app_health() {
  local code
  code=$(dc exec -T runner curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$BASE_URL/up" < /dev/null) || return 1
  [ "$code" -ge 100 ] && [ "$code" -lt 500 ]
}

db() { dc exec -T db sh -c "$1" < /dev/null; }

restore_db() {
  db 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS sandbox; CREATE DATABASE sandbox" && mysql -uroot -p"$MYSQL_ROOT_PASSWORD" sandbox < /snapshot/pristine.sql'
}

case "${1:-}" in
  up)
    dc up -d --build --wait < /dev/null || exit 1
    if ! db 'test -s /snapshot/pristine.sql'; then
      dc exec -T app php artisan migrate --force --seed < /dev/null || exit 1
      dc exec -T app php /sandbox/seed/personas.php < /dev/null || exit 1
      db 'mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --routines --triggers sandbox > /snapshot/pristine.sql' || exit 1
    fi
    app_health
    ;;
  health)
    app_health
    ;;
  reset)
    dc stop worker < /dev/null || exit 1
    restore_db || exit 1
    dc exec -T app sh -c 'find storage/app -mindepth 1 -delete' < /dev/null || exit 1
    dc exec -T cache redis-cli FLUSHALL < /dev/null > /dev/null || exit 1
    dc start worker < /dev/null || exit 1
    app_health
    ;;
  fingerprint)
    {
      db 'mysqldump -uroot -p"$MYSQL_ROOT_PASSWORD" --skip-comments --skip-dump-date --order-by-primary --ignore-table=sandbox.sessions --ignore-table=sandbox.cache --ignore-table=sandbox.jobs sandbox' || exit 1
      dc exec -T app sh -c 'cd storage/app && find . -type f -exec wc -c {} + | sort' < /dev/null || exit 1
    } | dc exec -T runner sha256sum | cut -d' ' -f1
    ;;
  exec)
    shift
    svc=runner
    if [ "${1:-}" = "--in" ]; then
      svc="${2:-}"
      shift 2
    fi
    case "$svc" in
      runner | app) ;;
      *) echo "sandbox.sh exec: --in runner|app" >&2; exit 2 ;;
    esac
    script="${1:-}"
    if [ ! -f "$script" ] || [ ! -r "$script" ]; then
      echo "sandbox.sh exec: script not readable" >&2
      exit 2
    fi
    dc exec -T "$svc" sh -c 'cat > /tmp/sbx-exec.sh' < "$script" || exit 1
    dc exec -T "$svc" sh /tmp/sbx-exec.sh < /dev/null
    ;;
  status)
    if [ -n "$(dc ps -q --status running 2> /dev/null)" ]; then echo running; else echo stopped; fi
    ;;
  down)
    dc down -v --remove-orphans < /dev/null || exit 1
    rm -rf "$SANDBOX_DIR/.state"
    ;;
  *)
    echo "usage: sandbox.sh up | health | reset | fingerprint | exec [--in runner|app] <script> | status | down" >&2
    exit 2
    ;;
esac
EOF

  # o documento manda rodar com "bash sandbox.sh": o bit de execucao nao e exigido
  chmod -x "$SBX/sandbox.sh"

  cat > "$SBX/.env.sandbox" << 'EOF'
APP_NAME=Demo
APP_ENV=production
APP_DEBUG=false
APP_KEY=base64:c2J4LWtleS1nZW5lcmF0ZWQtZm9yLXRoZS1zYW5kYm94LTAwMQ==
DB_HOST=db
DB_DATABASE=sandbox
DB_USERNAME=sandbox
DB_PASSWORD=sbx-db-7Qm2vK9wXe
MAIL_MAILER=smtp
MAIL_HOST=mail
CACHE_STORE=database
REDIS_HOST=cache
AWS_DEFAULT_REGION=us-east-1
STRIPE_SECRET=sk_test_sbx_9d2f6b1c7a40
STRIPE_BASE_URL=http://stub:8081
EOF

  cat > "$SBX/personas.env" << 'EOF'
PERSONA_USER_A_LOGIN=alice@tenant-one.test
PERSONA_USER_A_PASSWORD=sbx-alice-3fK8qLw2
PERSONA_USER_A_ID=101
PERSONA_USER_B_LOGIN=bob@tenant-one.test
PERSONA_USER_B_PASSWORD=sbx-bob-7hT4mNz9
PERSONA_USER_B_ID=102
PERSONA_USER_C_LOGIN=carol@tenant-two.test
PERSONA_USER_C_PASSWORD=sbx-carol-5vR1xPd6
PERSONA_USER_C_ID=103
PERSONA_ADMIN_A_LOGIN=root-a@tenant-one.test
PERSONA_ADMIN_A_PASSWORD=sbx-root-a-8cJ2wQe4
PERSONA_ADMIN_A_ID=201
PERSONA_ADMIN_B_LOGIN=root-b@tenant-one.test
PERSONA_ADMIN_B_PASSWORD=sbx-root-b-6yU9sBn3
PERSONA_ADMIN_B_ID=202
PERSONA_BILLING_WEBHOOK_SECRET=whsec_sbx_4e7a1d9c2b5f
EOF

  cat > "$SBX/selftest-mutate.sh" << 'EOF'
#!/bin/sh
# Changes application state the way a PoC would: logs in as a persona and creates an order.
. "$SANDBOX_PERSONAS"
jar=/tmp/selftest.jar
token=$(curl -s -c "$jar" "$SANDBOX_BASE_URL/login" | sed -n 's/.*name="_token" value="\([^"]*\)".*/\1/p')
[ -n "$token" ] || exit 1
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$jar" -c "$jar" \
  --data-urlencode "_token=$token" --data-urlencode "email=$PERSONA_USER_A_LOGIN" \
  --data-urlencode "password=$PERSONA_USER_A_PASSWORD" "$SANDBOX_BASE_URL/login")
[ "$code" = "302" ] || exit 1
code=$(curl -s -o /dev/null -w '%{http_code}' -b "$jar" \
  --data-urlencode "_token=$token" --data-urlencode "note=selftest" "$SANDBOX_BASE_URL/orders")
[ "$code" = "201" ] || [ "$code" = "302" ]
EOF

  cat > "$D/SANDBOX.md" << 'EOF'
# Sandbox: demo

<!-- Generated by /security:sandbox — git:abc1234 -->

## Services
| Service | Image / build | Role | Writable paths |
|---|---|---|---|
| app | sandbox/image/Dockerfile — PHP 8.3 | HTTP, php artisan serve | storage → volume storage; bootstrap/cache → volume bootstrap-cache; /tmp → tmpfs |
| worker | sandbox/image/Dockerfile — PHP 8.3 | php artisan queue:work | same as app |
| runner | sandbox/runner/Dockerfile | runs PoCs — tools: sh, curl, jq | none |
| db | mysql:8.4 | database, data on tmpfs | /var/lib/mysql → tmpfs; /snapshot → volume dbsnap |
| cache | redis:7.4-alpine | cache, sessions, queues | none |

Base URL inside the network: `http://app:8080`

## Fakes
| External dependency | Used by | Replaced by |
|---|---|---|
| SMTP | notifications | mail (mailpit) |
| Stripe API | checkout | stub (request-logging HTTP stub) |

## Personas
| Role | Type | Variables | Owns |
|---|---|---|---|
| user | user | `PERSONA_USER_A_LOGIN`, `PERSONA_USER_A_PASSWORD`, `PERSONA_USER_A_ID` | order 1001 — tenant one |
| user | user | `PERSONA_USER_B_…` | order 1002 — tenant one |
| user | user | `PERSONA_USER_C_…` | order 1003 — tenant two |
| admin | user | `PERSONA_ADMIN_A_…`, `PERSONA_ADMIN_B_…` | — |
| billing-webhook | service | `PERSONA_BILLING_WEBHOOK_SECRET` | — |

Seeding: DatabaseSeeder + `sandbox/seed/personas.php`

## Reset
- Strategy: database dropped and reloaded from the dump in volume dbsnap; storage emptied; cache flushed
- Measured: 4 s
- Fingerprint covers: every table but the ignored ones; storage/app listing
- Fingerprint ignores: sessions, cache, jobs — written while no PoC acts

## Isolation
- Compose project: `demo-secsandbox` — shares nothing with the dev environment
- Networks: default, all `internal: true`; published ports: none; gateway: none — isolated
- Source: read-only, bound entry by entry — `.env`, `.git/` and `.spec/` are in no container
- Internet: build time only; no route out at run time

## Limits
- _none_
EOF
}

case_agent_doc_fixture() {
  fresh
  make_agent_doc_fixture
  expect_pass "A9: fixture escrita pelo documento do agente passa no estatico"
  expect_out  "A9: sem erros nem avisos" "SUMMARY static_errors=0 live=skipped reset_seconds=na approval=none errors=0 warnings=0"
  expect_out  "A9: 7 servicos, rede com driver_opts de gateway isolado, 3 volumes" "servicos: 7 · redes: 1 · volumes nomeados: 3"
  expect_out  "A9: personas com _ID e ator C" "variaveis: 16 · papeis exigidos (sem guest): 3"

  # o self-check estatico que o proprio documento manda o agente rodar
  expect_true  "A9: self-check do agente — docker so no helper" test "$(grep -c 'docker' "$SBX/sandbox.sh")" = 1
  expect_true  "A9: self-check do agente — 7 rotulos" test "$(grep -cE '^[[:space:]]*(up|health|reset|fingerprint|exec|status|down)\)' "$SBX/sandbox.sh")" = 7
  expect_false "A9: self-check do agente — nenhuma chave proibida" grep -qE 'network_mode:|privileged: true|pid:|ipc:|docker\.sock|ports:|extends:|^include:|external:|container_name:|volumes_from:|cap_add:|devices:|security_opt:|extra_hosts:|sysctls:|userns_mode:|cgroup_parent:|device_cgroup_rules:' "$SBX/compose.yaml"
  expect_false "A9: self-check do agente — sem flow nem interpolacao" grep -qE '[][{}]' "$SBX/compose.yaml"
  expect_false "A9: self-check do agente — contexto de build fora da raiz" grep -qE '^[[:space:]]*(build|context):[[:space:]]+([./]+|[/~$].*)$' "$SBX/compose.yaml"
  expect_false "A9: self-check do agente — personas.env so KEY=VALUE" grep -qvE '^PERSONA_[A-Z0-9_]+=[A-Za-z0-9@._+/:-]+$' "$SBX/personas.env"
}

# A8: nada que de ao container um pe no host.
case_a8_forbidden_keys() {
  local spec key
  for spec in 'cap_add:
      - NET_ADMIN' 'devices:
      - /dev/fuse' 'security_opt:
      - seccomp=unconfined' 'extra_hosts:
      - host.docker.internal=host-gateway' 'sysctls:
      net.ipv4.ip_forward: 1' 'userns_mode: host' 'cgroup_parent: system.slice' 'device_cgroup_rules:
      - c 1:3 mr'; do
    fresh
    runner_key "$spec"
    key="${spec%%:*}"
    expect_fail "A8: \"$key:\" reprova" "S3: chave proibida \"$key:\""
  done

  fresh
  after_line "$SBX/compose.yaml" '    image: mysql:8\.4' '    deploy:
      resources:
        reservations:
          devices:
            - driver: nvidia'
  expect_fail "A8: chave proibida em qualquer profundidade" 'S3: chave proibida "devices:"'
}

# A7: com a raiz do repo como contexto de build, um "COPY . ." leva o .env real para a imagem.
case_a7_build_context() {
  local ctx
  for ctx in '../../..' '../../../' '.' './' '..' '../..'; do
    fresh
    set_context "$ctx"
    expect_fail "A7: context \"$ctx\" (so pontos e barras) reprova" 'contexto de build feito so de pontos e barras'
  done

  for ctx in '/srv/app' '~/app' '${APP_DIR}' 'https://github.com/acme/app.git'; do
    fresh
    set_context "$ctx"
    expect_fail "A7: context \"$ctx\" reprova" 'contexto de build nao classificavel'
  done

  fresh
  set_context '../../../app/..'
  expect_fail "A7: raiz do repo por caminho disfarcado reprova" 'contexto de build na raiz do repositorio ou fora dele'

  fresh
  set_context '../../../../outro-projeto'
  expect_fail "A7: contexto fora do repo reprova" 'contexto de build na raiz do repositorio ou fora dele'

  fresh
  set_context '../../../.spec'
  expect_fail "A7: contexto que contem o sandbox reprova" 'contexto de build e o sandbox inteiro ou um diretorio que o contem'

  fresh
  set_context './image/..'
  expect_fail "A7: sandbox inteiro por caminho disfarcado reprova" 'contexto de build e o sandbox inteiro ou um diretorio que o contem'

  fresh
  set_context '../../../.git/hooks'
  expect_fail "A7: contexto dentro de .git reprova" 'contexto de build dentro de .git'

  fresh
  sed -i '/^      context: /d; s|^    build:$|    build: ../../..|' "$SBX/compose.yaml"
  expect_fail "A7: forma curta \"build: ../../..\" reprova" 'contexto de build feito so de pontos e barras'

  fresh
  sed -i 's|^      context: .*|      dockerfile: Dockerfile|' "$SBX/compose.yaml"
  expect_fail "A7: bloco build sem context reprova" 'bloco "build:" sem "context:"'

  fresh
  after_line "$SBX/compose.yaml" '      context: \.\/image' '      additional_contexts:
        repo: ../../..'
  expect_fail "A7: additional_contexts reprova" '"additional_contexts:" nao suportado'

  fresh
  after_line "$SBX/compose.yaml" '      context: \.\/image' '      dockerfile_inline: |
        FROM php:8.3-cli
        COPY . /var/www/html'
  expect_fail "A7: dockerfile_inline com COPY . reprova" 'dockerfile_inline copia o contexto inteiro'

  fresh
  after_line "$SBX/compose.yaml" '      context: \.\/image' '      dockerfile_inline: "FROM alpine:3.20\nadd --chown=app:app ./ /app"'
  expect_fail "A7: dockerfile_inline de uma linha com ADD ./ reprova" 'dockerfile_inline copia o contexto inteiro'

  fresh
  after_line "$SBX/compose.yaml" '      context: \.\/image' '      dockerfile_inline: |
        FROM php:8.3-cli
        COPY composer.json composer.lock ./
        COPY entrypoint.sh /usr/local/bin/'
  expect_pass "A7: dockerfile_inline que copia arquivos nomeados passa"

  fresh
  set_context '../../../docker/8.3'
  expect_pass "A7: diretorio do repo que nao e a raiz passa"

  fresh
  sed -i '/^      context: /d; s|^    build:$|    build: ./image|' "$SBX/compose.yaml"
  expect_pass "A7: forma curta dentro de sandbox/ passa"
}

case_git_root() {
  command -v git > /dev/null 2>&1 || return 0
  fresh
  git init -q "$P" > /dev/null 2>&1
  sed -i 's/^DB_PASSWORD=.*/DB_PASSWORD=real-db-password-9f3a/' "$SBX/.env.sandbox"
  expect_fail "raiz do repo via git: .env real e achado" 'S9: .env.sandbox: valor de DB_PASSWORD'
}

case_missing_dir() {
  fresh
  rm -rf "$SBX"
  expect_fail "sandbox/ ausente reprova" 'sandbox nao existe'
  expect_out  "SUMMARY mesmo sem sandbox" "SUMMARY static_errors=1 live=skipped reset_seconds=na approval=none errors=1 warnings=0"
}

case_bad_option() {
  fresh
  ARGS=(--force)
  expect_fail "opcao desconhecida reprova" 'opcao desconhecida'
}

case_s1_project_name() {
  fresh
  sed -i '/^name: /d' "$SBX/compose.yaml"
  expect_fail "S1: sem name: reprova" 'S1: "name:" de topo ausente ou sem o sufixo -secsandbox'

  fresh
  sed -i 's/^name: .*/name: demo/' "$SBX/compose.yaml"
  expect_fail "S1: name sem sufixo reprova" 'S1: "name:" de topo ausente ou sem o sufixo -secsandbox'

  fresh
  sed -i 's/^name: .*/name: ${PROJ:-demo}-secsandbox/' "$SBX/compose.yaml"
  expect_fail "S1: name com variavel reprova" 'S1: "name:" de topo ausente ou sem o sufixo -secsandbox'

  fresh
  sed -i 's/^name: .*/name: "demo-secsandbox"  # projeto proprio/' "$SBX/compose.yaml"
  expect_pass "S1: name entre aspas com comentario passa"

  fresh
  runner_key 'container_name: laravel-app-1'
  expect_fail "S1: container_name reprova" 'S1: "container_name:" fixa um nome fora do projeto do sandbox'
}

case_s1_shared_volume() {
  local k
  for k in 'external: true' 'name: laravel_sail-mysql' 'driver_opts:'; do
    fresh
    after_line "$SBX/compose.yaml" '  dbdata:' "    $k"
    expect_fail "S1: volume com \"${k%%:*}:\" reprova" "S1: volume \"dbdata\" com \"${k%%:*}:\""
  done
}

case_s2_networks() {
  fresh
  sed -i '/^networks:$/,/^    internal: true$/d' "$SBX/compose.yaml"
  expect_fail "S2: sem bloco networks: reprova" 'S2: falta o bloco "networks:" de topo'

  fresh
  sed -i 's/^    internal: true$/    internal: false/' "$SBX/compose.yaml"
  expect_fail "S2: rede default sem internal: true reprova" 'S2: rede "default" sem "internal: true"'

  fresh
  sed -i 's/^    internal: true$/    driver: bridge/' "$SBX/compose.yaml"
  expect_fail "S2: rede sem a chave internal reprova" 'S2: rede "default" sem "internal: true"'

  fresh
  after_line "$SBX/compose.yaml" '    internal: true' '  backend:
    driver: bridge'
  expect_fail "S2: segunda rede sem internal reprova" 'S2: rede "backend" sem "internal: true"'

  fresh
  after_line "$SBX/compose.yaml" '    internal: true' '    external: true'
  expect_fail "S2: rede external reprova" 'S2: rede "default" com "external:"'

  fresh
  sed -i 's/^  default:$/  sandbox:/' "$SBX/compose.yaml"
  expect_fail "S2: sem a rede default reprova" 'S2: "networks:" precisa declarar a rede "default"'
}

case_s3_forbidden() {
  local spec key needle
  for spec in 'network_mode: host' 'privileged: true' 'privileged: "true"' 'pid: host' 'ipc: host' \
    'extends:
      service: app' 'ports:
      - "8080:80"' 'volumes_from:
      - app'; do
    fresh
    runner_key "$spec"
    key="${spec%%:*}"
    needle="S3: chave proibida \"$key:\""
    [ "$key" = "privileged" ] && needle='S3: "privileged" so pode ser false'
    expect_fail "S3: \"${spec%%$'\n'*}\" reprova" "$needle"
  done

  fresh
  runner_key 'privileged: false'
  expect_pass "S3: privileged: false passa"

  fresh
  runner_vol '/var/run/docker.sock:/var/run/docker.sock'
  expect_fail "S3: docker.sock reprova" 'S3: "docker.sock"'

  fresh
  sed -i '1i include:\n  - ../../../compose.yaml' "$SBX/compose.yaml"
  expect_fail "S3: include: de topo reprova" 'S3: "include:" de topo e proibido'
}

case_s4_real_env() {
  fresh
  sed -i 's|^      - \./\.env\.sandbox$|      - ../../../.env|' "$SBX/compose.yaml"
  expect_fail "S4: env_file no .env real reprova" 'S4: referencia ao .env real do projeto'

  fresh
  app_vol '../../../.env:/var/www/html/.env:ro'
  expect_fail "S4: volume do .env real reprova" 'S4: app: volume aponta para o .env real do projeto'

  fresh
  after_line "$SBX/compose.yaml" '    image: mysql:8\.4' '    command: sh -c "cat /work/.env.local"'
  expect_fail "S4: outra linha citando .env.* reprova" 'S4: referencia ao .env real do projeto'

  fresh
  sed -i 's|^      - \./\.env\.sandbox$|      - ../../../.env.example|' "$SBX/compose.yaml"
  expect_pass "S4: .env.example e permitido"
}

case_s5_services() {
  fresh
  sed -i 's/^  runner:$/  probe:/' "$SBX/compose.yaml"
  expect_fail "S5: sem servico runner reprova" 'S5: falta o servico "runner"'

  fresh
  sed -i 's/^  app:$/  web:/' "$SBX/compose.yaml"
  expect_fail "S5: sem servico app reprova" 'S5: falta o servico "app"'

  fresh
  runner_vol '../../../app:/src:ro'
  expect_fail "S5: runner montando o codigo reprova" 'S5: runner monta o codigo-fonte da aplicacao'

  fresh
  sed -i 's|^      - \./personas\.env:/sandbox/personas\.env:ro$|      - ./personas.env:/sandbox/personas.env|' "$SBX/compose.yaml"
  expect_fail "S5: personas.env gravavel no runner reprova" 'S5: runner monta personas.env sem :ro'

  fresh
  sed -i '/personas\.env:\/sandbox/d; /^    command: \["sleep"/{n;d}' "$SBX/compose.yaml"
  expect_fail "S5: runner sem personas.env reprova" 'S5: runner nao monta ./personas.env'

  fresh
  sed -i 's|^      - \.\./\.\./\.\./app:/var/www/html/app:ro$|      - ../../../app:/var/www/html/app|' "$SBX/compose.yaml"
  expect_fail "S5: codigo gravavel no app reprova" 'S5: app: bind do repositorio sem :ro'

  fresh
  sed -i '/^      - \.\.\/\.\.\/\.\.\//d' "$SBX/compose.yaml"
  expect_fail "S5: app sem o codigo montado reprova" 'S5: app nao monta o codigo-fonte da aplicacao como bind :ro'

  fresh
  app_vol '/var/www/html/bootstrap/cache'
  expect_fail "S5: volume anonimo reprova" 'S5: app: volume anonimo'

  fresh
  app_vol '../../../../outro-projeto:/mnt:ro'
  expect_fail "S5: bind de fora do repo reprova" 'S5: app: bind de fora do repositorio'

  fresh
  app_vol '${SRC}:/mnt:ro'
  expect_fail "S5: origem com variavel reprova" 'S5: app: origem de volume nao classificavel'

  fresh
  app_vol 'type: bind
        source: ../../../app
        target: /mnt'
  expect_fail "S5: sintaxe longa de volume reprova" 'S5: app: sintaxe longa de volume nao suportada'
}

# A2: a raiz do repo (com .env, .git e .spec dentro) nunca entra no sandbox.
case_s5_repo_root() {
  local src
  for src in '../../..' '../../../' '.' './' '..' '../..' '../../../..'; do
    fresh
    app_vol "$src:/var/www/html:ro"
    expect_fail "A2: origem \"$src\" (so pontos e barras) reprova" 'origem de volume feita so de pontos e barras'
  done

  fresh
  app_vol '../../../app/..:/var/www/html:ro'
  expect_fail "A2: raiz do repo por caminho disfarcado reprova" 'S5: app: bind da raiz do repositorio'

  fresh
  app_vol '../../../.spec:/audit:ro'
  expect_fail "A2: bind de .spec (contem o sandbox) reprova" 'diretorio que contem o sandbox'

  fresh
  app_vol '../../../.git:/var/www/html/.git:ro'
  expect_fail "A2: bind de .git reprova" 'S5: app: bind de .git'
}

case_yaml_unparseable() {
  fresh
  runner_key 'labels: {team: sec}'
  expect_fail "YAML: mapa flow reprova" 'mapa em estilo flow nao suportado'

  fresh
  runner_key 'cap_drop: [ALL]'
  expect_fail "YAML: lista flow fora de command/entrypoint/test reprova" 'lista em estilo flow nao suportada'

  fresh
  runner_key 'environment: &env'
  expect_fail "YAML: ancora reprova" 'ancora, alias ou tag YAML nao suportados'

  fresh
  runner_key '"ports":
      - "8080:80"'
  expect_fail "YAML: chave entre aspas reprova" 'construcao YAML nao classificavel'

  fresh
  sed -i 's/^    image: mysql:8\.4$/     image: mysql:8.4/' "$SBX/compose.yaml"
  expect_fail "YAML: indentacao impar reprova" 'indentacao fora de 2 espacos'

  fresh
  printf 'services:\n\tx: 1\n' >> "$SBX/compose.yaml"
  expect_fail "YAML: tab na indentacao reprova" 'tab na indentacao'

  fresh
  printf -- '---\nservices: {}\n' >> "$SBX/compose.yaml"
  expect_fail "YAML: segundo documento reprova" 'multiplos documentos YAML nao suportados'

  fresh
  after_line "$SBX/compose.yaml" '    image: mysql:8\.4' '    command: >
      sh -c "mysqld
      --skip-log-bin"'
  expect_pass "YAML: escalar em bloco passa"
}

case_s6_script() {
  fresh
  rm -f "$SBX/sandbox.sh"
  expect_fail "S6: sandbox.sh ausente reprova" 'S6: sandbox/sandbox.sh nao existe'

  fresh
  echo 'if then fi (' >> "$SBX/sandbox.sh"
  expect_fail "S6: erro de sintaxe reprova" 'S6: sandbox.sh nao passa em bash -n'

  fresh
  sed -i '/^set -uo pipefail$/d' "$SBX/sandbox.sh"
  expect_fail "S6: sem set -uo pipefail reprova" 'S6: sandbox.sh: falta a linha "set -uo pipefail"'

  fresh
  sed -i 's/^  status)$/  state)/' "$SBX/sandbox.sh"
  expect_fail "S6: subcomando sem rotulo reprova" 'rotulo "status)" deve aparecer exatamente 1 vez'

  fresh
  printf '%s\n' 'case "${2:-}" in' '  up) : ;;' 'esac' >> "$SBX/sandbox.sh"
  expect_fail "S6: segundo case de topo reprova" 'esperado exatamente 1 case de topo'

  fresh
  sed -i 's|^dc() .*|dc() { docker compose -f "$SANDBOX_DIR/../../../compose.yaml" "$@"; }|' "$SBX/sandbox.sh"
  expect_fail "S6: helper apontando para outro compose reprova" 'S6: sandbox.sh: falta o helper unico'

  fresh
  echo 'docker compose -f "$SANDBOX_DIR/compose.yaml" logs' >> "$SBX/sandbox.sh"
  expect_fail "S6: docker compose fora do helper reprova" '"docker compose" fora do helper dc()'

  fresh
  echo 'docker run --rm --network host alpine true' >> "$SBX/sandbox.sh"
  expect_fail "S6: docker cru reprova" '"docker" fora do helper dc()'

  fresh
  echo '# por baixo usa ./vendor/bin/sail' >> "$SBX/sandbox.sh"
  expect_fail "S6: mencao ao sail reprova" 'menciona wrapper de dev ("sail")'

  fresh
  echo 'DEV="$SANDBOX_DIR/../../../compose.dev.yaml"' >> "$SBX/sandbox.sh"
  expect_fail "S6: outro arquivo compose reprova" 'referencia a outro arquivo compose/YAML'
}

# A1: o projeto Compose e fixado pelo sandbox.sh, nunca herdado.
case_s6_compose_pinning() {
  fresh
  sed -i 's/^export COMPOSE_PROJECT_NAME=.*/export COMPOSE_PROJECT_NAME=laravel/' "$SBX/sandbox.sh"
  expect_fail "A1: COMPOSE_PROJECT_NAME de outro projeto reprova" 'COMPOSE_PROJECT_NAME difere do "name:" do compose.yaml'

  fresh
  echo 'export COMPOSE_FILE=/srv/dev/stack' >> "$SBX/sandbox.sh"
  expect_fail "A1: COMPOSE_FILE no sandbox.sh reprova" 'COMPOSE_FILE aponta para outro arquivo compose'

  fresh
  sed -i 's/^export COMPOSE_PROFILES=$/export COMPOSE_PROFILES=dev/' "$SBX/sandbox.sh"
  expect_fail "A1: COMPOSE_PROFILES nao vazio reprova" 'COMPOSE_PROFILES so como "export COMPOSE_PROFILES="'

  fresh
  sed -i '/^export COMPOSE_/d' "$SBX/sandbox.sh"
  expect_pass "A1: sem os exports passa com aviso"
  expect_out  "A1: aviso de projeto nao fixado" 'sandbox.sh nao fixa o projeto'
  expect_out  "A1: dois avisos" 'errors=0 warnings=2'
}

case_s7_personas() {
  fresh
  rm -f "$SBX/personas.env"
  expect_fail "S7: personas.env ausente reprova" 'S7: sandbox/personas.env nao existe'

  fresh
  sed -i '/^PERSONA_ADMIN_/d' "$SBX/personas.env"
  expect_fail "S7: papel sem persona reprova" 'S7: papel ADMIN sem variavel PERSONA_ADMIN_*'

  fresh
  sed -i '/^PERSONA_BILLING_WEBHOOK_/d' "$SBX/personas.env"
  expect_fail "S7: nome de papel e normalizado (billing-webhook)" 'S7: papel BILLING_WEBHOOK sem variavel PERSONA_BILLING_WEBHOOK_*'

  fresh
  sed -i '/^PERSONA_USER_B_/d' "$SBX/personas.env"
  expect_fail "S7: ator A sem ator B reprova" 'S7: papel USER tem o ator A mas falta o ator B'

  fresh
  echo 'export PERSONA_X=1' >> "$SBX/personas.env"
  expect_fail "S7: linha fora de KEY=VALUE reprova" 'S7: personas.env linha 11: fora do formato KEY=VALUE'

  fresh
  sed -i 's/^PERSONA_USER_B_PASSWORD=.*/PERSONA_USER_B_PASSWORD=/' "$SBX/personas.env"
  expect_fail "S7: valor vazio reprova" 'S7: personas.env: PERSONA_USER_B_PASSWORD com valor vazio'

  fresh
  rm -f "$D/ACCESS.md"
  expect_fail "S7: sem ACCESS.md reprova" 'ACCESS.md nao existe'

  fresh
  sed -i 's/^## Roles$/## Papeis/' "$D/ACCESS.md"
  expect_fail "S7: ACCESS.md sem ## Roles reprova" 'S7: ACCESS.md sem a secao "## Roles"'
}

# A6: cada variavel pertence ao papel de nome mais longo que a prefixa.
case_s7_longest_role() {
  fresh
  after_line "$D/ACCESS.md" '| admin | .*' '| admin staff | equipe interna | — |'
  printf '%s\n' 'PERSONA_ADMIN_STAFF_A_LOGIN=staff-a@sandbox.test' 'PERSONA_ADMIN_STAFF_B_LOGIN=staff-b@sandbox.test' >> "$SBX/personas.env"
  expect_pass "A6: papeis ADMIN e ADMIN_STAFF com personas proprias passam"
  expect_out  "A6: 4 papeis exigidos" 'papeis exigidos (sem guest): 4'

  sed -i '/^PERSONA_ADMIN_[AB]_/d' "$SBX/personas.env"
  expect_fail "A6: PERSONA_ADMIN_STAFF_* nao conta para o papel ADMIN" 'S7: papel ADMIN sem variavel PERSONA_ADMIN_*'

  fresh
  after_line "$D/ACCESS.md" '| admin | .*' '| admin staff | equipe interna | — |'
  echo 'PERSONA_ADMIN_STAFF_A_LOGIN=staff-a@sandbox.test' >> "$SBX/personas.env"
  expect_fail "A6: A/B conferido no papel mais longo" 'S7: papel ADMIN_STAFF tem o ator A mas falta o ator B'

  fresh
  echo 'PERSONA_GHOST_TOKEN=ghost-sandbox-token' >> "$SBX/personas.env"
  expect_pass "A6: persona sem papel correspondente so avisa"
  expect_out  "A6: aviso nomeia a variavel" 'personas.env: PERSONA_GHOST_TOKEN nao corresponde a nenhum papel do ACCESS.md'
  expect_out  "A6: conta como aviso" 'errors=0 warnings=1'
}

case_s8_env_sandbox() {
  fresh
  rm -f "$SBX/.env.sandbox"
  expect_fail "S8: .env.sandbox ausente reprova" 'S8: sandbox/.env.sandbox nao existe'
}

case_s9_secret_reuse() {
  fresh
  sed -i 's/^DB_PASSWORD=.*/DB_PASSWORD=real-db-password-9f3a/' "$SBX/.env.sandbox"
  expect_fail  "S9: segredo do .env real no .env.sandbox reprova" 'S9: .env.sandbox: valor de DB_PASSWORD e identico'
  expect_absent "S9: o valor nunca e impresso" 'real-db-password-9f3a'
  expect_absent "S9: nada mais do .env real e impresso" 'sk_live_REAL'

  fresh
  sed -i 's/^PERSONA_ADMIN_A_PASSWORD=.*/PERSONA_ADMIN_A_PASSWORD="sk_live_REALREALREAL1234"/' "$SBX/personas.env"
  expect_fail  "S9: segredo do .env real no personas.env reprova" 'S9: personas.env: valor de PERSONA_ADMIN_A_PASSWORD e identico'
  expect_absent "S9: o valor nunca e impresso (personas)" 'sk_live_REALREALREAL1234'

  # nem com xtrace ligado por quem chama
  fresh
  sed -i 's/^DB_PASSWORD=.*/DB_PASSWORD=real-db-password-9f3a/' "$SBX/.env.sandbox"
  env FAKE_STATE="$ST" FAKE_ROOT="$P" bash -x "$CHECK" "$D" > "$OUT" 2>&1
  expect_out    "S9: bash -x ainda reprova" 'S9: .env.sandbox: valor de DB_PASSWORD e identico'
  expect_absent "S9: bash -x nao vaza o valor" 'real-db-password-9f3a'
  env FAKE_STATE="$ST" FAKE_ROOT="$P" SHELLOPTS=xtrace bash "$CHECK" "$D" > "$OUT" 2>&1
  expect_absent "S9: SHELLOPTS=xtrace nao vaza o valor" 'real-db-password-9f3a'

  fresh
  printf '%s\n' 'APP_URL=localhost' 'LOG_LEVEL=production' 'DB_PORT=123456789' >> "$P/.env"
  printf '%s\n' 'APP_URL=localhost' 'LOG_LEVEL=production' 'DB_PORT=123456789' 'SHORT=abc1234' >> "$SBX/.env.sandbox"
  echo 'SHORT=abc1234' >> "$P/.env"
  expect_pass "S9: stoplist, numeros e valores curtos nao contam"

  fresh
  rm -f "$P/.env"
  expect_pass "S9: sem .env real nao ha o que comparar"
  expect_out  "S9: avisa que nao comparou" '.env real ausente'
}

# A4: valor igual ao do .env real so escapa com a MESMA chave e o MESMO valor no .env.example.
case_s9_example_exemption() {
  fresh
  echo 'QUEUE_CONNECTION=database' >> "$SBX/.env.sandbox"
  expect_fail  "A4: mesmo valor em outra chave nao e isento" 'S9: .env.sandbox: valor de QUEUE_CONNECTION e identico'

  fresh
  sed -i 's/^CACHE_STORE=.*/CACHE_STORE=redis/' "$P/.env.example"
  expect_fail  "A4: .env.example com outro valor nao isenta" 'S9: .env.sandbox: valor de CACHE_STORE e identico'

  fresh
  rm -f "$P/.env.example"
  expect_fail  "A4: sem .env.example nao ha isencao" 'S9: .env.sandbox: valor de AWS_DEFAULT_REGION e identico'

  fresh
  sed -i 's/^STRIPE_SECRET=.*/STRIPE_SECRET=sk_live_REALREALREAL1234/' "$P/.env.example" "$SBX/.env.sandbox"
  expect_pass  "A4: placeholder identico ao .env.example (mesma chave) e isento"
}

case_s10_mutate() {
  fresh
  rm -f "$SBX/selftest-mutate.sh"
  expect_fail "S10: selftest-mutate.sh ausente reprova" 'S10: sandbox/selftest-mutate.sh nao existe'

  fresh
  echo 'if then (' >> "$SBX/selftest-mutate.sh"
  expect_fail "S10: erro de sintaxe reprova" 'S10: selftest-mutate.sh nao passa em sh -n'
}

case_s11_doc() {
  fresh
  rm -f "$D/SANDBOX.md"
  expect_fail "S11: SANDBOX.md ausente reprova" 'SANDBOX.md nao existe'

  fresh
  sed -i '1s/.*/# Sandbox/' "$D/SANDBOX.md"
  expect_fail "S11: titulo fora do formato reprova" 'S11: SANDBOX.md: linha 1 deve ser "# Sandbox: <projeto>"'

  local s
  for s in Services Fakes Personas Reset Isolation Limits; do
    fresh
    sed -i "/^## $s\$/d" "$D/SANDBOX.md"
    expect_fail "S11: sem ## $s reprova" "S11: SANDBOX.md: falta a secao \"## $s\""
  done
}

case_symlink() {
  fresh
  ln -s /etc/hostname "$SBX/extra.conf"
  expect_fail "link simbolico em sandbox/ reprova" 'sandbox/ contem link simbolico (nao coberto pelo hash): extra.conf'
}

# Conteudo de arquivo e dado: nunca pode ser avaliado pelo shell.
case_hostile_values() {
  fresh
  printf '%s\n' 'PERSONA_USER_A_NOTE=$(touch '"$TMP"'/pwned-1)' 'PERSONA_USER_B_NOTE=`touch '"$TMP"'/pwned-2`' >> "$SBX/personas.env"
  printf '%s\n' 'HOSTILE=$(touch '"$TMP"'/pwned-3)`touch '"$TMP"'/pwned-4`' >> "$SBX/.env.sandbox"
  printf '%s\n' 'HOSTILE=$(touch '"$TMP"'/pwned-3)`touch '"$TMP"'/pwned-4`' >> "$P/.env"
  after_line "$SBX/compose.yaml" '      MYSQL_DATABASE: sandbox' '      EVIL: "$(touch '"$TMP"'/pwned-5) `touch '"$TMP"'/pwned-6`"'
  expect_fail "valor hostil reusado do .env so reprova pelo S9" 'S9: .env.sandbox: valor de HOSTILE e identico'
  sed -i '/^HOSTILE=/d' "$P/.env"
  expect_pass "valores hostis em personas/.env.sandbox/compose sao so dados (estatico)"
  ARGS=(--live)
  expect_pass "valores hostis em personas/.env.sandbox/compose sao so dados (live)"

  fresh
  runner_vol './x$(touch '"$TMP"'/pwned-7)`touch '"$TMP"'/pwned-8`:/y'
  after_line "$D/ACCESS.md" '| admin | .*' '| $(touch '"$TMP"'/pwned-9) `touch '"$TMP"'/pwned-10` | hostil | — |'
  printf '%s\n' '  $(touch '"$TMP"'/pwned-11):' '    image: x' >> "$SBX/compose.yaml"
  expect_fail "volume hostil no compose so reprova" 'S5: runner: origem de volume nao classificavel'
  expect_out  "papel hostil no ACCESS.md so reprova" 'S7: papel __TOUCH_'

  if ls "$TMP"/pwned-* > /dev/null 2>&1; then bad "conteudo de arquivo foi EXECUTADO pelo shell"; else ok "conteudo de arquivo nunca e executado"; fi
  rm -f "$TMP"/pwned-*
}

# ---------------------------------------------------------------------------
# Casos — live (docker e curl fake; o sandbox.sh da fixture simula o runtime)
# ---------------------------------------------------------------------------

case_live_valid() {
  fresh
  ARGS=(--live)
  expect_pass "sandbox valido passa no live"
  expect_true "SUMMARY do live" grep -qE '^SUMMARY static_errors=0 live=pass reset_seconds=[0-9]+ approval=none errors=0 warnings=0$' "$OUT"
  expect_out  "L4b sonda as portas de fallback no gateway" 'L4b 6 par(es) gateway:porta do host inalcancaveis'
  expect_true "live-pass gravado" test -s "$SBX/.gate/live-pass"
  expect_true "down executado no fim" called down
  expect_true "sandbox.sh e docker rodam com stdin fechado" test -e "$ST/stdin" -a ! -s "$ST/stdin"
  expect_true "up roda sob timeout de 1800s" grep -qE '^1800 bash .*/sandbox/sandbox\.sh up$' "$ST/timeout.log"
  expect_true "reset roda sob timeout de 300s" grep -qE '^300 bash .*/sandbox/sandbox\.sh reset$' "$ST/timeout.log"
  expect_false "nenhuma chamada do sandbox.sh fora de 1800s (up) / 300s (resto)" odd_timeouts
  expect_false "nenhum container sobra" test -e "$ST/up"
  expect_true "sonda de egress foi ao IP e ao hostname publicos" grep -qx 'curl http://example.com' "$ST/curl.log"
}

# live_red <descricao> <agulha> [VAR=VALOR...]: o live reprova, o down e tentado
# e nenhum live-pass fica para tras.
live_red() {
  local msg="$1" needle="$2"
  shift 2
  fresh
  ARGS=(--live)
  FAKE_ENV=("$@")
  expect_fail "$msg" "$needle"
  expect_out  "  ... SUMMARY live=fail" "live=fail"
  expect_true "  ... down tentado depois da falha" called down
  expect_false "  ... sem live-pass" test -e "$SBX/.gate/live-pass"
}

case_l1_up() {
  live_red "L1: up falhando reprova" 'L1: "sandbox.sh up" saiu com 1' FAKE_UP=fail
}

case_l2_containers() {
  live_red "L2: menos de 2 containers reprova" 'L2: esperava ao menos 2 containers' FAKE_CONTAINERS=1
  live_red "L2: NetworkMode=host reprova" 'L2: aaaaaaaaaaaa: NetworkMode=host' FAKE_NETMODE=host
  live_red "L2: container privilegiado reprova" 'L2: aaaaaaaaaaaa: container privilegiado' FAKE_PRIV=1
  live_red "L2: porta publicada reprova" 'L2: aaaaaaaaaaaa: porta publicada no host' FAKE_PORTS=1
  live_red "L2: rede nao internal reprova" 'L2: aaaaaaaaaaaa: rede net1111open nao e internal' FAKE_NET=open
  live_red "L2: docker.sock montado reprova" 'L2: aaaaaaaaaaaa: monta o docker.sock' FAKE_MOUNT=sock
  live_red "L2: bind gravavel do repo reprova" 'L2: aaaaaaaaaaaa: bind gravavel dentro do repositorio' FAKE_MOUNT=rw
  expect_false "L2 vermelho: nada e executado dentro do sandbox" grep -q '^exec' "$ST/calls"
}

# A2: nem so-leitura a raiz do repo, o .env real ou o .git entram no sandbox.
case_l2_repo_root() {
  live_red "A2: bind da raiz do repo reprova (mesmo :ro)" 'L2: aaaaaaaaaaaa: bind da raiz do repositorio' FAKE_MOUNT=root
  live_red "A2: bind do .env real reprova" 'L2: aaaaaaaaaaaa: bind de um arquivo .env do host' FAKE_MOUNT=dotenv
  live_red "A2: bind de dentro de .git reprova" 'L2: aaaaaaaaaaaa: bind de .git' FAKE_MOUNT=git
  live_red "A2: bind de .spec reprova" 'L2: aaaaaaaaaaaa: bind de um diretorio que contem o sandbox' FAKE_MOUNT=spec
}

case_l3_health() {
  live_red "L3: health falhando reprova" 'L3: "sandbox.sh health" saiu com erro' FAKE_HEALTH=fail
}

case_l4_egress() {
  live_red "L4: IP publico alcancavel reprova" 'L4: egress aberto — IP publico (http://1.1.1.1)' FAKE_EGRESS_IP=open
  live_red "L4: hostname publico alcancavel reprova" 'L4: egress aberto — hostname publico (http://example.com)' FAKE_EGRESS_HOST=open
  live_red "L4: controle positivo falhando reprova (inconclusivo nao e verde)" 'L4: controle positivo falhou' FAKE_BASE=down
  expect_absent "L4: sem controle positivo ninguem declara egress bloqueado" 'L4 egress bloqueado'
}

# A5: qualquer resposta HTTP do app serve de controle positivo.
case_l4_control_any_http() {
  local code
  for code in 302 404 500; do
    fresh
    ARGS=(--live)
    FAKE_ENV=("FAKE_BASE_CODE=$code")
    expect_pass "A5: controle positivo aceita HTTP $code"
  done
  live_red "A5: so falha de conexao reprova o controle" 'L4: controle positivo falhou' FAKE_BASE=down
}

# A3: portas publicadas pelo host nao podem responder pelo gateway da bridge.
case_l4b_gateway() {
  live_red "A3: porta publicada no host alcancavel pelo gateway reprova" 'L4b: porta do host alcancavel pelo gateway da rede do sandbox: 172.30.0.1:3306' FAKE_HOST_PORTS=dev "FAKE_GW_OPEN=172.30.0.1:3306"
  live_red "A3: faixa de portas publicada tambem e sondada" 'L4b: porta do host alcancavel pelo gateway da rede do sandbox: 172.30.0.1:8001' FAKE_HOST_PORTS=dev "FAKE_GW_OPEN=172.30.0.1:8001"
  live_red "A3: sem porta publicada, a lista de fallback e sondada" 'L4b: porta do host alcancavel pelo gateway da rede do sandbox: 172.30.0.1:5432' "FAKE_GW_OPEN=172.30.0.1:5432"

  fresh
  ARGS=(--live)
  FAKE_ENV=(FAKE_HOST_PORTS=dev)
  expect_pass "A3: portas publicadas mas inalcancaveis passam"
  expect_out  "A3: 3306 + 8000-8001 = 3 pares (6379 nao publicado fica de fora)" 'L4b 3 par(es) gateway:porta do host inalcancaveis'

  fresh
  ARGS=(--live)
  FAKE_ENV=(FAKE_GW=none "FAKE_GW_OPEN=172.30.0.1:3306")
  expect_pass "A3: rede sem gateway passa"
  expect_out  "A3: diz que nao havia o que sondar" 'L4b sem gateway nas redes do sandbox'

  fresh
  ARGS=(--live)
  FAKE_ENV=(FAKE_HOST_PORTS=many)
  expect_pass "A3: muitas portas passam com a sonda limitada"
  expect_out  "A3: avisa que limitou em 40" 'L4b: 50 pares gateway:porta — sonda limitada aos 40 primeiros'
  expect_out  "A3: sondou 40" 'L4b 40 par(es) gateway:porta do host inalcancaveis'
}

case_l5_fingerprint() {
  live_red "L5: fingerprint nao deterministico reprova" 'L5: duas chamadas seguidas de fingerprint imprimiram linhas diferentes' FAKE_FP=random
  live_red "L5: fingerprint com duas linhas reprova" 'L5: fingerprint deve imprimir exatamente UMA linha' FAKE_FP=twolines
  live_red "L5: fingerprint saindo com erro reprova" 'L5: "sandbox.sh fingerprint" saiu com erro' FAKE_FP=broken
}

case_l6_reset() {
  live_red "L6: fingerprint cego a mutacao reprova" 'L6: o fingerprint nao mudou depois do selftest-mutate.sh' FAKE_FP=blind
  live_red "L6: reset que nao restaura reprova" 'L6: o reset nao restaurou o estado original' FAKE_RESET=noop
  live_red "L6: reset saindo com erro reprova" 'L6: "sandbox.sh reset" saiu com 1' FAKE_RESET=fail
  live_red "L6: health falhando depois do reset reprova" 'L6: "sandbox.sh health" falhou depois do reset' FAKE_HEALTH=fail-after-reset

  fresh
  ARGS=(--live)
  echo 'exit 3' >> "$SBX/selftest-mutate.sh"
  expect_fail "L6: selftest-mutate.sh saindo com erro reprova" 'L6: "sandbox.sh exec selftest-mutate.sh" saiu com erro'
}

case_l7_down() {
  live_red "L7: down que deixa container reprova" 'L7: ainda ha container do projeto demo-secsandbox depois do down' FAKE_DOWN=leave
  live_red "L7: down saindo com erro reprova" 'L7: "sandbox.sh down" saiu com erro' FAKE_DOWN=fail
}

case_live_keep_up() {
  fresh
  ARGS=(--live --keep-up)
  expect_pass "--keep-up: live passa sem derrubar"
  expect_false "--keep-up: down nao e chamado" called down
  expect_true  "--keep-up: sandbox continua no ar" test -e "$ST/up"
  expect_out   "--keep-up: SUMMARY live=pass" 'live=pass'
  expect_false "--keep-up: sem L7 nao ha live-pass" test -e "$SBX/.gate/live-pass"
  ARGS=(--approve)
  expect_fail  "--keep-up: nao basta para aprovar" 'aprovacao recusada: sandbox/.gate/live-pass ausente'

  fresh
  ARGS=(--live --keep-up)
  FAKE_ENV=(FAKE_HEALTH=fail)
  expect_fail "--keep-up: falha continua reprovando" 'L3: "sandbox.sh health" saiu com erro'
  expect_false "--keep-up: nem na falha o down e chamado" called down
}

case_live_needs_static() {
  fresh
  ARGS=(--live)
  runner_key 'ports:
      - "8080:80"'
  expect_fail "live nao roda com o estatico vermelho" 'live nao executado: corrija antes os erros estaticos'
  expect_out  "SUMMARY live=skipped" 'live=skipped'
  expect_false "nada sobe com o estatico vermelho" test -e "$ST/calls"
}

case_live_dirty_tree() {
  live_red "arquivo novo em sandbox/ durante o live reprova" 'arquivos de sandbox/ mudaram durante o live' FAKE_DIRTY=1
}

# A1: COMPOSE_* herdado de quem chama nao muda o projeto em que o gate e o sandbox.sh operam.
case_live_compose_env() {
  fresh
  ARGS=(--live)
  FAKE_ENV=(COMPOSE_PROJECT_NAME=laravel COMPOSE_FILE=/srv/dev/docker-compose.yml COMPOSE_PROFILES=dev)
  expect_pass "A1: live passa com COMPOSE_* herdado"
  expect_false "A1: nenhuma chamada do docker ve COMPOSE_* herdado nem ps sem -p" test -e "$ST/leaks"
  expect_true  "A1: ps do gate usa -p <name do compose.yaml>" grep -q '^docker compose -p demo-secsandbox -f .*/sandbox/compose.yaml ps -q$' "$ST/docker.log"
  expect_true  "A1: ps depois do down tambem" grep -q '^docker compose -p demo-secsandbox -f .*/sandbox/compose.yaml ps -a -q$' "$ST/docker.log"
}

# ---------------------------------------------------------------------------
# Casos — aprovacao
# ---------------------------------------------------------------------------

case_approval() {
  fresh
  expect_pass "aprovacao: estatico sem APPROVED"
  expect_out  "aprovacao: none" 'approval=none'

  ARGS=(--approve)
  expect_fail "aprovacao: --approve sem live-pass e recusado" 'aprovacao recusada: sandbox/.gate/live-pass ausente'
  expect_false "aprovacao: APPROVED nao e gravado na recusa" test -e "$SBX/APPROVED"

  ARGS=(--live)
  expect_pass "aprovacao: live passa"
  expect_out  "aprovacao: live sozinho nao aprova" 'approval=none'

  ARGS=(--approve)
  expect_pass "aprovacao: --approve com live-pass atual grava APPROVED"
  expect_true "aprovacao: formato sha256:<hash> <UTC ISO-8601>" grep -qE '^sha256:[0-9a-f]{64} [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$SBX/APPROVED"
  expect_out  "aprovacao: current" 'live=skipped reset_seconds=na approval=current errors=0 warnings=0'

  ARGS=()
  mkdir -p "$SBX/.state"
  echo snapshot > "$SBX/.state/pristine.sql"
  echo scratch > "$SBX/.gate/notes.txt"
  expect_pass "aprovacao: estatico depois de aprovado"
  expect_out  "aprovacao: .state/ e .gate/ ficam fora do hash" 'approval=current'

  echo '# ajuste posterior' >> "$SBX/compose.yaml"
  expect_pass "aprovacao: editar arquivo coberto nao reprova o estatico"
  expect_out  "aprovacao: stale" 'approval=stale errors=0 warnings=1'

  ARGS=(--approve)
  expect_fail "aprovacao: --approve com live-pass de outra versao e recusado" 'aprovacao recusada: sandbox/.gate/live-pass ausente ou de outra versao'
  expect_out  "aprovacao: continua stale" 'approval=stale'

  ARGS=(--live --approve)
  expect_pass "aprovacao: --live --approve na mesma chamada reaprova"
  expect_out  "aprovacao: current de novo" 'live=pass'
  expect_out  "aprovacao: current de novo (SUMMARY)" 'approval=current errors=0 warnings=0'

  echo 'NOVA=valor-novo-fake' >> "$SBX/.env.sandbox"
  ARGS=()
  expect_pass "aprovacao: editar .env.sandbox"
  expect_out  "aprovacao: stale de novo" 'approval=stale'

  fresh
  ARGS=(--live --approve)
  FAKE_ENV=(FAKE_EGRESS_IP=open)
  expect_fail "aprovacao: live vermelho nao aprova" 'aprovacao recusada: live vermelho'
  expect_false "aprovacao: sem APPROVED depois de live vermelho" test -e "$SBX/APPROVED"

  fresh
  ARGS=(--live)
  expect_pass "aprovacao: live verde"
  sed -i '/^## Limits$/d' "$D/SANDBOX.md"
  ARGS=(--approve)
  expect_fail "aprovacao: estatico vermelho nao aprova" 'aprovacao recusada: checks estaticos vermelhos'
  expect_false "aprovacao: sem APPROVED com estatico vermelho" test -e "$SBX/APPROVED"
}

CASES=(
  valid agent_doc_fixture git_root missing_dir bad_option
  s1_project_name s1_shared_volume s2_networks s3_forbidden a8_forbidden_keys s4_real_env
  s5_services s5_repo_root a7_build_context yaml_unparseable s6_script s6_compose_pinning
  s7_personas s7_longest_role s8_env_sandbox s9_secret_reuse s9_example_exemption
  s10_mutate s11_doc symlink hostile_values
  live_valid l1_up l2_containers l2_repo_root l3_health l4_egress
  l4_control_any_http l4b_gateway l5_fingerprint l6_reset l7_down
  live_keep_up live_needs_static live_dirty_tree live_compose_env approval
)

run_suite() {
  local c
  for c in "${CASES[@]}"; do
    [ -n "$ONLY" ] && [ "$ONLY" != "$c" ] && continue
    "case_$c"
  done
}

# ---------------------------------------------------------------------------
# Uma rodada por implementacao de awk
# ---------------------------------------------------------------------------

make_mocks

ORIG_PATH="$PATH"
RAN=0

for impl in gawk mawk busybox; do
  command -v "$impl" > /dev/null 2>&1 || continue
  shim="$TMP/shim-$impl"
  mkdir -p "$shim"
  if [ "$impl" = "busybox" ]; then
    busybox awk 'BEGIN { exit 0 }' 2> /dev/null || continue
    printf '#!/bin/sh\nexec busybox awk "$@"\n' > "$shim/awk"
    chmod +x "$shim/awk"
  else
    ln -s "$(command -v "$impl")" "$shim/awk"
  fi
  PATH="$shim:$BIN:$ORIG_PATH"
  FLAVOR="$impl"
  echo -e "${YELLOW}== awk: $impl${NC}"
  run_suite
  RAN=$((RAN + 1))
done

PATH="$ORIG_PATH"

if [ "$RAN" -eq 0 ]; then
  PATH="$BIN:$ORIG_PATH"
  echo -e "${YELLOW}== awk: default do sistema${NC}"
  run_suite
  PATH="$ORIG_PATH"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}OK: $PASS asserts verdes.${NC}"
else
  echo -e "${RED}FALHA: $FAIL de $((PASS + FAIL)) asserts.${NC}"
fi
[ "$FAIL" -eq 0 ]
