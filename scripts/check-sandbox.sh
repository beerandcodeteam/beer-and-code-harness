#!/usr/bin/env bash
#
# check-sandbox.sh — gate mecanico do sandbox da auditoria (/security:sandbox).
#
# Prova, sem depender do julgamento de agente, que o sandbox descrito em
# .spec/security/sandbox/ e descartavel e isolado da rede:
#
#   estatico (default)
#     compose.yaml        S1 projeto proprio (name: ...-secsandbox) · S2 toda rede
#                         internal · S3 chaves proibidas · S4 sem o .env real ·
#                         S5 servicos app e runner, codigo-fonte so leitura,
#                         nunca a raiz do repo (nem como bind, nem como
#                         contexto de build)
#     sandbox.sh          S6 bash -n + regras de estilo (case unico, helper dc())
#     personas.env        S7 uma persona por papel do ACCESS.md; ator A exige B
#     .env.sandbox        S8 existe · S9 nenhum valor igual a um valor do .env real
#     selftest-mutate.sh  S10 existe e passa sh -n
#     SANDBOX.md          S11 titulo e secoes obrigatorias
#   --live (precisa de docker; so roda com o estatico verde)
#     L1 up · L2 containers isolados (docker inspect: rede internal, sem porta,
#     sem privilegio, sem bind da raiz do repo/.env/.git, repo so leitura) ·
#     L3 health · L4 sonda de egress com controle positivo · L4b portas que o
#     host publica inalcancaveis pelo gateway da rede · L5 fingerprint
#     deterministico · L6 reset restaura o estado (cronometrado) · L7 down nao
#     deixa container. Falhou um passo, os seguintes nao rodam; o down sempre.
#   --approve
#     grava sandbox/APPROVED (sha256:<hash> <UTC>) se o estatico esta verde e
#     sandbox/.gate/live-pass guarda o hash atual
#
# Hash de aprovacao: sha256 sobre caminho + conteudo de todo arquivo regular de
# sandbox/ (ordenado), fora APPROVED, .gate/** e .state/**.
#
# O projeto Compose e sempre o "name:" do compose.yaml: o gate limpa
# COMPOSE_PROJECT_NAME/COMPOSE_FILE/COMPOSE_PROFILES herdados e passa -p.
#
# Conteudo de arquivo e sempre dado: nada lido de compose.yaml, personas.env,
# .env.sandbox, .env ou ACCESS.md e avaliado pelo shell. A comparacao do S9
# acontece dentro do awk e so imprime o nome da chave do lado do sandbox.
#
# Uso:  scripts/check-sandbox.sh [--live] [--keep-up] [--approve] [dir]
#       (dir default: .spec/security)
# Exit: 0 = verde; 1 = vermelho.
# A ultima linha (`SUMMARY ...`) e estavel para consumo por maquina.

# Sem xtrace/verbose: nenhum valor pode vazar por "bash -x" ou SHELLOPTS herdado.
set +x +v
set -uo pipefail

export LC_ALL=C

# Variaveis do Compose herdadas de quem chama mandam mais que o "name:" do
# compose.yaml: sem isto, "ps"/"down" poderiam cair no projeto de dev.
unset COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PROFILES

ERRS=0
WARNS=0
STATIC_ERRS=0
LIVE_STATUS="skipped"
RESET_SECONDS="na"
APPROVAL="none"

emit_err()  { printf '  ERRO   %s\n' "$1"; ERRS=$((ERRS + 1)); }
emit_warn() { printf '  aviso  %s\n' "$1"; WARNS=$((WARNS + 1)); }

summary() {
  echo "SUMMARY static_errors=$STATIC_ERRS live=$LIVE_STATUS reset_seconds=$RESET_SECONDS approval=$APPROVAL errors=$ERRS warnings=$WARNS"
}

die_early() {
  echo "FALHA: $1"
  STATIC_ERRS=1
  ERRS=1
  summary
  exit 1
}

LIVE=0
KEEP_UP=0
APPROVE=0
DIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --live)    LIVE=1 ;;
    --keep-up) KEEP_UP=1 ;;
    --approve) APPROVE=1 ;;
    -*)        die_early "opcao desconhecida. Uso: check-sandbox.sh [--live] [--keep-up] [--approve] [dir]" ;;
    *)
      [ -z "$DIR" ] || die_early "mais de um diretorio informado. Uso: check-sandbox.sh [--live] [--keep-up] [--approve] [dir]"
      DIR="$1"
      ;;
  esac
  shift
done
DIR="${DIR:-.spec/security}"

[ -d "$DIR" ] || die_early "$DIR nao existe."
ABS_DIR=$(cd "$DIR" && pwd -P) || die_early "$DIR nao pode ser lido."

SB="$ABS_DIR/sandbox"
COMPOSE="$SB/compose.yaml"
SCRIPT="$SB/sandbox.sh"
ENV_SB="$SB/.env.sandbox"
PERSONAS="$SB/personas.env"
MUTATE="$SB/selftest-mutate.sh"
GATE="$SB/.gate"
DOC="$ABS_DIR/SANDBOX.md"
ACCESS="$ABS_DIR/ACCESS.md"

[ -d "$SB" ] || die_early "$DIR/sandbox nao existe."

# Raiz do repositorio auditado: git a partir do diretorio que contem <dir>;
# fora de git, o pai de ".spec".
ROOT=""
if command -v git > /dev/null 2>&1; then
  ROOT=$(git -C "$(dirname "$ABS_DIR")" rev-parse --show-toplevel 2> /dev/null) || ROOT=""
fi
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then
  case "$ABS_DIR" in
    */.spec/*) ROOT="${ABS_DIR%/.spec/*}" ;;
    */.spec)   ROOT="${ABS_DIR%/.spec}" ;;
    *)         ROOT=$(dirname "$(dirname "$ABS_DIR")") ;;
  esac
fi
ROOT=$(cd "$ROOT" && pwd -P) || die_early "raiz do repositorio nao encontrada."
REAL_ENV="$ROOT/.env"

TIMEOUT_BIN=$(command -v timeout 2> /dev/null || true)

TMP=$(mktemp -d)
PROJECT=""
UP_ATTEMPTED=0
DOWN_DONE=0

# sandbox.sh sempre roda da raiz do repo, com stdin fechado e sob timeout.
sb() {
  local t="$1"
  shift
  if [ -n "$TIMEOUT_BIN" ]; then
    ( cd "$ROOT" && exec "$TIMEOUT_BIN" "$t" bash "$SCRIPT" "$@" ) < /dev/null
  else
    ( cd "$ROOT" && exec bash "$SCRIPT" "$@" ) < /dev/null
  fi
}

dk() {
  if [ -n "$TIMEOUT_BIN" ]; then
    "$TIMEOUT_BIN" 120 docker "$@" < /dev/null
  else
    docker "$@" < /dev/null
  fi
}

# Uma vez tentado o "up", o "down" e sempre tentado antes de sair (salvo --keep-up).
cleanup() {
  if [ "$UP_ATTEMPTED" -eq 1 ] && [ "$DOWN_DONE" -eq 0 ] && [ "$KEEP_UP" -eq 0 ]; then
    DOWN_DONE=1
    sb 300 down > /dev/null 2>&1
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# Despeja as linhas ERR/WARN de um parse awk e conta.
report_parse() {
  local file="$1" line
  while IFS= read -r line; do
    emit_err "$line"
  done < <(grep '^ERR' "$file" | cut -f2-)
  while IFS= read -r line; do
    emit_warn "$line"
  done < <(grep '^WARN' "$file" | cut -f2-)
}

# Hash de aprovacao (vazio = nao foi possivel calcular).
approval_hash() {
  local f rel h manifest="$TMP/manifest.txt"
  : > "$manifest"
  while IFS= read -r -d '' f; do
    rel="${f#"$SB"/}"
    h=$(sha256sum < "$f" 2> /dev/null | cut -d' ' -f1)
    [ -n "$h" ] || return 1
    printf '%s  %s\n' "$h" "$rel" >> "$manifest"
  done < <(find "$SB" \( -path "$SB/.gate" -o -path "$SB/.state" \) -prune -o -type f ! -path "$SB/APPROVED" -print0 | sort -z)
  sha256sum < "$manifest" | cut -d' ' -f1
}

# ---------------------------------------------------------------------------
# compose.yaml (S1-S5)
# ---------------------------------------------------------------------------

echo "== compose.yaml"

if [ ! -f "$COMPOSE" ]; then
  emit_err "S1: sandbox/compose.yaml nao existe"
else
  GATE_SB="$SB" GATE_ROOT="$ROOT" awk '
  function err(m)   { print "ERR\t" m }
  function clean(s) { gsub(/[^ -~]/, "?", s); return s }
  function trim(s)  { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }

  # Escalar simples: tira as aspas ou o comentario de fim de linha.
  function scalar(v,    q, i, after) {
    v = trim(v)
    q = substr(v, 1, 1)
    if (q == "\"" || q == SQ) {
      i = index(substr(v, 2), q)
      if (i == 0) { err("linha " NR ": aspas nao fechadas"); return "" }
      after = trim(substr(v, i + 2))
      if (after != "" && after !~ /^#/) err("linha " NR ": texto depois do escalar entre aspas")
      return substr(v, 2, i - 1)
    }
    sub(/[ \t]+#.*$/, "", v)
    return v
  }

  # S4: ".env" como nome de arquivo — so .env.sandbox e .env.example escapam.
  function has_real_env(s,    p, pre, tail) {
    while ((p = index(s, ".env")) > 0) {
      pre = (p == 1) ? "" : substr(s, p - 1, 1)
      tail = substr(s, p + 4)
      s = tail
      if (pre ~ /[A-Za-z0-9_]/) continue
      if (tail ~ /^[A-Za-z0-9_]/) continue
      if (tail ~ /^\.(sandbox|example)($|[^A-Za-z0-9_.-])/) continue
      return 1
    }
    return 0
  }

  function resolve(base, p,    n, a, i, m, o, out) {
    if (substr(p, 1, 1) != "/") p = base "/" p
    n = split(p, a, "/"); m = 0
    for (i = 1; i <= n; i++) {
      if (a[i] == "" || a[i] == ".") continue
      if (a[i] == "..") { if (m > 0) m--; continue }
      o[++m] = a[i]
    }
    out = ""
    for (i = 1; i <= m; i++) out = out "/" o[i]
    return (out == "") ? "/" : out
  }

  function under(p, root) { return p == root || index(p, root "/") == 1 }

  # Contexto de build: um subdiretorio de sandbox/ ou um diretorio do repo que
  # nao seja a raiz — com a raiz como contexto, um "COPY . ." leva o .env real
  # para dentro da imagem.
  function build_context(svc, v,    r, shown) {
    shown = "\"" clean(v) "\""
    if (v == "") { err("S5: " svc ": contexto de build vazio ou nao classificavel"); return }
    if (v ~ /^[.\/]+$/) { err("S5: " svc ": contexto de build feito so de pontos e barras " shown " — a raiz do repo (e o sandbox inteiro) nunca e contexto de build"); return }
    if (substr(v, 1, 1) == "/" || v ~ /[^A-Za-z0-9_.\/@+-]/) { err("S5: " svc ": contexto de build nao classificavel " shown " — use caminho relativo literal (sem variavel, ~, caminho absoluto ou URL)"); return }
    r = resolve(SB, v)
    if (r == ROOT || !under(r, ROOT)) { err("S5: " svc ": contexto de build na raiz do repositorio ou fora dele " shown); return }
    if (under(SB, r)) { err("S5: " svc ": contexto de build e o sandbox inteiro ou um diretorio que o contem " shown); return }
    if (under(r, ROOT "/.git")) err("S5: " svc ": contexto de build dentro de .git " shown)
  }

  # Dockerfile inline que copia o contexto inteiro.
  function copies_all(s) {
    s = tolower(s)
    return s ~ /(copy|add)[ \t]+(--[a-z-]+=[^ \t]+[ \t]+)*\.\/?([ \t]|$)/
  }

  # Entrada de volume de um servico, sintaxe curta "origem:destino[:modo]".
  function volume_entry(svc, spec,    n, f, src, ro, nm, m, i, r, shown) {
    shown = "\"" clean(spec) "\""
    n = split(spec, f, ":")
    if (n == 1) { err("S5: " svc ": volume anonimo " shown " — use volume nomeado ou tmpfs"); return }
    if (n > 3) { err("S5: " svc ": volume nao classificavel " shown); return }
    src = f[1]; ro = 0
    if (n == 3) { nm = split(f[3], m, ","); for (i = 1; i <= nm; i++) if (m[i] == "ro") ro = 1 }
    if (src ~ /^[A-Za-z0-9][A-Za-z0-9_.-]*$/) return
    if (src !~ /^[.\/]/ || src ~ /[^A-Za-z0-9_.\/@+-]/) { err("S5: " svc ": origem de volume nao classificavel " shown " — use caminho relativo literal"); return }
    if (src ~ /^[.\/]+$/) { err("S5: " svc ": origem de volume feita so de pontos e barras " shown " — a raiz do repo (e o proprio sandbox) nunca e montada inteira"); return }
    if (has_real_env(src)) { err("S4: " svc ": volume aponta para o .env real do projeto"); return }
    r = resolve(SB, src)
    if (r == ROOT || under(SB, r) && r != SB) { err("S5: " svc ": bind da raiz do repositorio ou de um diretorio que contem o sandbox " shown); return }
    if (under(r, ROOT "/.git")) { err("S5: " svc ": bind de .git " shown); return }
    if (under(r, SB)) {
      if (svc == "runner" && r == SB "/personas.env") { RP = 1; if (ro) RPRO = 1 }
      return
    }
    if (!under(r, ROOT)) { err("S5: " svc ": bind de fora do repositorio " shown); return }
    if (svc == "runner") { err("S5: runner monta o codigo-fonte da aplicacao " shown); return }
    if (!ro) { err("S5: " svc ": bind do repositorio sem :ro " shown); return }
    if (svc == "app") APPSRC = 1
  }

  function handle_key(lvl, kind, text,    key, val, sval, flow) {
    key = text; sub(/:.*$/, "", key)
    val = trim(substr(text, length(key) + 2))
    if (lvl > depth + 1 || (depth >= 0 && lvl == depth + 1 && !EMPTY[depth])) {
      err("linha " NR ": indentacao nao classificavel (chave \"" clean(key) "\")")
      BROKEN = 1
      return
    }
    K[lvl] = key; depth = lvl; EMPTY[lvl] = (val == "")
    sval = ""
    if (val ~ /^[|>][+-]?[0-9]?[ \t]*(#.*)?$/) {
      bs = kind; bskey = key; bssvc = (K[0] == "services" && lvl >= 2) ? clean(K[1]) : "?"
    } else if (val != "") {
      flow = substr(val, 1, 1)
      if (flow == "{") err("linha " NR ": mapa em estilo flow nao suportado (\"" clean(key) "\")")
      else if (flow == "[") { if (key != "command" && key != "entrypoint" && key != "test") err("linha " NR ": lista em estilo flow nao suportada (\"" clean(key) "\")") }
      else if (flow == "&" || flow == "*" || flow == "!") err("linha " NR ": ancora, alias ou tag YAML nao suportados (\"" clean(key) "\")")
      else sval = scalar(val)
    }

    if (key in FORBID) err("S3: chave proibida \"" key ":\" (linha " NR ")")
    if (key == "container_name") err("S1: \"container_name:\" fixa um nome fora do projeto do sandbox (linha " NR ")")
    if (key == "privileged" && sval != "false") err("S3: \"privileged\" so pode ser false (linha " NR ")")

    if (lvl == 0) {
      if (key in TOP) err("linha " NR ": chave de topo repetida \"" clean(key) "\"")
      TOP[key] = 1
      if (key == "include") err("S3: \"include:\" de topo e proibido")
      if (key == "name") NAME = sval
      if ((key == "services" || key == "networks" || key == "volumes") && val != "") err("linha " NR ": \"" key ":\" precisa ser um bloco")
      return
    }
    if (K[0] == "services") {
      if (lvl == 1) {
        if (key in SVC) err("linha " NR ": servico repetido \"" clean(key) "\"")
        SVC[key] = 1; nsvc++
        if (val != "") err("linha " NR ": servico \"" clean(key) "\" precisa ser um bloco")
      } else if (lvl == 2 && key == "volumes" && val != "") {
        err("S5: " clean(K[1]) ": \"volumes:\" precisa ser uma lista em bloco")
      } else if (lvl == 2 && key == "build") {
        if (val == "") BUILD[K[1]] = 1
        else build_context(clean(K[1]), sval)
      } else if (lvl == 3 && K[2] == "build") {
        if (key == "context") { CTX[K[1]] = 1; build_context(clean(K[1]), sval) }
        else if (key == "additional_contexts") err("S5: " clean(K[1]) ": \"additional_contexts:\" nao suportado — um unico contexto de build, dentro de sandbox/")
        else if (key == "dockerfile_inline" && copies_all(sval)) err("S5: " clean(K[1]) ": dockerfile_inline copia o contexto inteiro (COPY . / ADD .) (linha " NR ")")
      } else if (lvl == 4 && K[2] == "volumes" && K[3] == "-") {
        if (!LONGV[NR_ITEM]++) err("S5: " clean(K[1]) ": sintaxe longa de volume nao suportada — use \"origem:destino[:ro]\" (linha " NR_ITEM ")")
      }
    } else if (K[0] == "networks") {
      if (lvl == 1) { NET[key] = 1; nnet++ }
      else if (lvl == 2 && key == "internal" && sval == "true") NETINT[K[1]] = 1
      else if (lvl == 2 && (key == "external" || key == "name")) err("S2: rede \"" clean(K[1]) "\" com \"" key ":\" — o sandbox nao reusa rede de fora")
    } else if (K[0] == "volumes") {
      if (lvl == 1) nvol++
      else if (lvl == 2 && (key == "external" || key == "name" || key == "driver_opts")) err("S1: volume \"" clean(K[1]) "\" com \"" key ":\" — o sandbox nao reusa volume nem caminho de fora")
    }
  }

  BEGIN {
    SQ = sprintf("%c", 39)
    SB = ENVIRON["GATE_SB"]; ROOT = ENVIRON["GATE_ROOT"]
    depth = -1; bs = -1
    KEYRE = "^[A-Za-z0-9_][A-Za-z0-9_./-]*:([ \t]|$)"
    nf = split("network_mode pid ipc ports extends volumes_from cap_add devices security_opt extra_hosts sysctls userns_mode cgroup_parent device_cgroup_rules", fk, " ")
    for (i = 1; i <= nf; i++) FORBID[fk[i]] = 1
  }

  {
    sub(/\r$/, "")
    raw = $0
    if (raw ~ /^[ \t]*$/ || raw ~ /^[ \t]*#/) next
    if (index(raw, "docker.sock")) err("S3: \"docker.sock\" (linha " NR ")")
    match(raw, /^ */); ind = RLENGTH
    rest = substr(raw, ind + 1)
    if (substr(rest, 1, 1) == "\t") { err("linha " NR ": tab na indentacao"); BROKEN = 1; next }

    if (bs >= 0) {
      if (ind > bs) {
        if (has_real_env(raw)) err("S4: referencia ao .env real do projeto (linha " NR ")")
        if (bskey == "dockerfile_inline" && copies_all(raw)) err("S5: " bssvc ": dockerfile_inline copia o contexto inteiro (COPY . / ADD .) (linha " NR ")")
        next
      }
      bs = -1
    }
    if (ind % 2) { err("linha " NR ": indentacao fora de 2 espacos"); BROKEN = 1; next }
    lvl = ind / 2
    if (rest ~ /^(---|\.\.\.)([ \t]|$)/) { err("linha " NR ": multiplos documentos YAML nao suportados"); next }

    if (rest == "-" || rest ~ /^- /) {
      if (lvl == 0 || depth < lvl - 1 || !EMPTY[lvl - 1]) {
        if (!(depth == lvl && K[lvl] == "-")) { err("linha " NR ": item de lista sem chave-pai no nivel anterior"); BROKEN = 1; next }
      }
      body = rest; sub(/^-[ \t]*/, "", body)
      K[lvl] = "-"; depth = lvl; EMPTY[lvl] = 0
      first = substr(body, 1, 1)
      if (body == "" || body == "-" || body ~ /^-[ \t]/) { err("linha " NR ": item de lista vazio ou aninhado nao suportado"); next }
      if (first == "{" || first == "[" || first == "&" || first == "*" || first == "!" || first == "|" || first == ">") {
        err("linha " NR ": item de lista em estilo flow, ancora, alias ou bloco nao suportado"); next
      }
      if (body ~ KEYRE) {
        EMPTY[lvl] = 1; NR_ITEM = NR
        if (has_real_env(raw)) err("S4: referencia ao .env real do projeto (linha " NR ")")
        handle_key(lvl + 1, ind + 2, body)
        next
      }
      item = scalar(body)
      if (K[0] == "services" && lvl == 3 && K[2] == "volumes") volume_entry(clean(K[1]), item)
      else if (has_real_env(raw)) err("S4: referencia ao .env real do projeto (linha " NR ")")
      next
    }

    if (rest ~ KEYRE) {
      if (has_real_env(raw)) err("S4: referencia ao .env real do projeto (linha " NR ")")
      handle_key(lvl, ind, rest)
      next
    }
    err("linha " NR ": construcao YAML nao classificavel")
    BROKEN = 1
  }

  END {
    if (NAME !~ /^[a-z0-9][a-z0-9_-]*-secsandbox$/) err("S1: \"name:\" de topo ausente ou sem o sufixo -secsandbox (literal, sem variavel)")
    if (!("networks" in TOP)) err("S2: falta o bloco \"networks:\" de topo")
    else if (!("default" in NET)) err("S2: \"networks:\" precisa declarar a rede \"default\"")
    for (n in NET) if (!(n in NETINT)) err("S2: rede \"" clean(n) "\" sem \"internal: true\"")
    if (!("app" in SVC)) err("S5: falta o servico \"app\"")
    else if (!APPSRC) err("S5: app nao monta o codigo-fonte da aplicacao como bind :ro")
    for (s in BUILD) if (!(s in CTX)) err("S5: " clean(s) ": bloco \"build:\" sem \"context:\" (o default seria o sandbox inteiro)")
    if (!("runner" in SVC)) err("S5: falta o servico \"runner\"")
    else if (!RP) err("S5: runner nao monta ./personas.env")
    else if (!RPRO) err("S5: runner monta personas.env sem :ro")
    if (NAME ~ /^[a-z0-9][a-z0-9_-]*-secsandbox$/) print "NAME\t" NAME
    print "INFO\t" nsvc + 0 "\t" nnet + 0 "\t" nvol + 0
  }
  ' "$COMPOSE" > "$TMP/compose.tsv"

  report_parse "$TMP/compose.tsv"
  awk -F'\t' '$1 == "INFO" { print "  servicos: " $2 " · redes: " $3 " · volumes nomeados: " $4 }' "$TMP/compose.tsv"
  PROJECT=$(awk -F'\t' '$1 == "NAME" { print $2 }' "$TMP/compose.tsv")
fi

# ---------------------------------------------------------------------------
# sandbox.sh (S6)
# ---------------------------------------------------------------------------

echo "== sandbox.sh"

if [ ! -f "$SCRIPT" ]; then
  emit_err "S6: sandbox/sandbox.sh nao existe"
else
  bash -n "$SCRIPT" 2> /dev/null || emit_err "S6: sandbox.sh nao passa em bash -n"

  GATE_PROJECT="$PROJECT" awk '
  function err(m)  { print "ERR\t" m }
  function warn(m) { print "WARN\t" m }
  # w como palavra isolada em s (s ja em minusculas).
  function word(s, w,    p, pre, post) {
    while ((p = index(s, w)) > 0) {
      pre = (p == 1) ? "" : substr(s, p - 1, 1)
      post = substr(s, p + length(w), 1)
      if (pre !~ /[a-z0-9_]/ && post !~ /[a-z0-9_]/) return 1
      s = substr(s, p + length(w))
    }
    return 0
  }
  function unq(v,    q) {
    q = substr(v, 1, 1)
    if (length(v) >= 2 && (q == "\"" || q == SQ) && substr(v, length(v), 1) == q) return substr(v, 2, length(v) - 2)
    return v
  }

  BEGIN {
    SQ = sprintf("%c", 39)
    HELPER = "dc() { docker compose -f \"$SANDBOX_DIR/compose.yaml\" \"$@\"; }"
    PROJECT = ENVIRON["GATE_PROJECT"]
    nl = split("up health reset fingerprint exec status down", L, " ")
    nw = split("sail ddev lando docksal", W, " ")
  }

  {
    sub(/\r$/, "")
    line = $0; t = line
    sub(/^[ \t]+/, "", t); sub(/[ \t]+$/, "", t)
    low = tolower(line)
    comment = (t ~ /^#/)
    helper = (t == HELPER)

    if (NR == 1 && line !~ /^#!.*bash/) err("S6: sandbox.sh: linha 1 deve ser um shebang de bash")
    if (line == "set -uo pipefail" || line == "set -euo pipefail") has_set = 1

    for (i = 1; i <= nw; i++)
      if (word(low, W[i])) err("S6: sandbox.sh linha " NR ": menciona wrapper de dev (\"" W[i] "\")")

    if (helper) nhelper++
    else if (index(line, "docker compose")) err("S6: sandbox.sh linha " NR ": \"docker compose\" fora do helper dc()")
    else if (word(low, "docker")) err("S6: sandbox.sh linha " NR ": \"docker\" fora do helper dc()")

    if (t ~ /^(function[ \t]+)?dc[ \t]*\(\)/ || t ~ /^function[ \t]+dc([ \t]|$)/) ndef++

    if (!helper && !comment) {
      rest = line
      gsub(/[$]SANDBOX_DIR\/compose[.]yaml/, "", rest); gsub(/[$][{]SANDBOX_DIR[}]\/compose[.]yaml/, "", rest)
      if (tolower(rest) ~ /\.ya?ml/) err("S6: sandbox.sh linha " NR ": referencia a outro arquivo compose/YAML")
      if (index(line, "COMPOSE_FILE") && t != "unset COMPOSE_FILE") err("S6: sandbox.sh linha " NR ": COMPOSE_FILE aponta para outro arquivo compose")
      if (index(line, "COMPOSE_PROJECT_NAME")) {
        if (t ~ /^export COMPOSE_PROJECT_NAME=/) {
          npn++
          if (PROJECT == "" || unq(substr(t, 29)) != PROJECT) err("S6: sandbox.sh linha " NR ": COMPOSE_PROJECT_NAME difere do \"name:\" do compose.yaml")
        } else err("S6: sandbox.sh linha " NR ": COMPOSE_PROJECT_NAME so como \"export COMPOSE_PROJECT_NAME=<name do compose.yaml>\"")
      }
      if (index(line, "COMPOSE_PROFILES")) {
        if (t == "export COMPOSE_PROFILES=" || t == "export COMPOSE_PROFILES=\"\"") npf++
        else err("S6: sandbox.sh linha " NR ": COMPOSE_PROFILES so como \"export COMPOSE_PROFILES=\" (vazio)")
      }
    }

    if (line ~ /^case[ \t]/) { ncase++; incase = 1 }
    else if (line ~ /^esac([ \t;]|$)/) incase = 0
    for (i = 1; i <= nl; i++)
      if (line ~ ("^[ \t]*" L[i] "\\)")) {
        if (incase) C[L[i]]++
        else err("S6: sandbox.sh linha " NR ": rotulo \"" L[i] ")\" fora do case de topo")
      }
  }

  END {
    if (!has_set) err("S6: sandbox.sh: falta a linha \"set -uo pipefail\"")
    if (ncase != 1) err("S6: sandbox.sh: esperado exatamente 1 case de topo (achou " ncase + 0 ")")
    for (i = 1; i <= nl; i++)
      if (C[L[i]] != 1) err("S6: sandbox.sh: rotulo \"" L[i] ")\" deve aparecer exatamente 1 vez no case de topo (achou " C[L[i]] + 0 ")")
    if (nhelper != 1) err("S6: sandbox.sh: falta o helper unico: " HELPER)
    if (ndef > 1) err("S6: sandbox.sh: dc() definido mais de uma vez")
    if (!npn) warn("sandbox.sh nao fixa o projeto: export COMPOSE_PROJECT_NAME=<name do compose.yaml>")
    if (!npf) warn("sandbox.sh nao zera os profiles: export COMPOSE_PROFILES=")
  }
  ' "$SCRIPT" > "$TMP/script.tsv"

  report_parse "$TMP/script.tsv"
fi

# ---------------------------------------------------------------------------
# personas.env (S7)
# ---------------------------------------------------------------------------

echo "== personas.env"

: > "$TMP/roles.txt"
HAS_ROLES=0
if [ ! -f "$ACCESS" ]; then
  emit_err "S7: $DIR/ACCESS.md nao existe — papeis nao conferidos"
else
  awk '
  { sub(/[ \t\r]+$/, "") }
  /^## / { sec = $0; hdr = 0; if (sec == "## Roles") print "HAS"; next }
  sec == "## Roles" && /^\|/ {
    if (!hdr) { hdr = 1; next }
    if ($0 ~ /^\|[ \t]*:?-/) next
    split($0, c, "|")
    r = c[2]
    sub(/^[ \t`*]+/, "", r); sub(/[ \t`*]+$/, "", r)
    if (r == "" || tolower(r) == "guest") next
    r = toupper(r); gsub(/[^A-Z0-9]/, "_", r)
    print "ROLE\t" r
  }
  ' "$ACCESS" > "$TMP/roles.tsv"
  grep '^ROLE' "$TMP/roles.tsv" | cut -f2 | sort -u > "$TMP/roles.txt"
  grep -q '^HAS$' "$TMP/roles.tsv" && HAS_ROLES=1
  if [ "$HAS_ROLES" -eq 0 ]; then
    emit_err "S7: ACCESS.md sem a secao \"## Roles\" — papeis nao conferidos"
  elif [ ! -s "$TMP/roles.txt" ]; then
    emit_warn "ACCESS.md nao declara papel alem de guest — nenhuma persona exigida"
  fi
fi

if [ ! -f "$PERSONAS" ]; then
  emit_err "S7: sandbox/personas.env nao existe"
else
  awk -v roles="$TMP/roles.txt" '
  function err(m)  { print "ERR\t" m }
  function warn(m) { print "WARN\t" m }

  BEGIN {
    SQ = sprintf("%c", 39)
    while ((getline l < roles) > 0) if (l != "") { R[l] = 1; nr++ }
  }

  { sub(/\r$/, "") }
  /^[ \t]*$/ || /^[ \t]*#/ { next }

  {
    if ($0 !~ /^[A-Za-z_][A-Za-z0-9_]*=/) { err("S7: personas.env linha " NR ": fora do formato KEY=VALUE"); next }
    k = $0; sub(/=.*$/, "", k)
    v = substr($0, length(k) + 2)
    if (k in K) err("S7: personas.env: chave repetida " k)
    K[k] = 1; nk++
    if (v ~ /^[ \t]*$/ || v == "\"\"" || v == SQ SQ) err("S7: personas.env: " k " com valor vazio")
  }

  END {
    # Cada PERSONA_* pertence ao papel de nome normalizado mais longo que a prefixa.
    for (k in K) {
      if (index(k, "PERSONA_") != 1) continue
      best = ""
      for (r in R) if (index(k, "PERSONA_" r "_") == 1 && length(r) > length(best)) best = r
      if (best == "") { warn("personas.env: " k " nao corresponde a nenhum papel do ACCESS.md"); continue }
      N[best]++
      tail = substr(k, length(best) + 10)
      if (index(tail, "A_") == 1) A[best] = 1
      if (index(tail, "B_") == 1) B[best] = 1
    }
    for (r in R) {
      if (!(r in N)) err("S7: papel " r " sem variavel PERSONA_" r "_* em personas.env")
      else if ((r in A) && !(r in B)) err("S7: papel " r " tem o ator A mas falta o ator B (PERSONA_" r "_B_*)")
    }
    print "INFO\t" nk + 0 "\t" nr + 0
  }
  ' "$PERSONAS" > "$TMP/personas.tsv"

  report_parse "$TMP/personas.tsv"
  awk -F'\t' '$1 == "INFO" { print "  variaveis: " $2 " · papeis exigidos (sem guest): " $3 }' "$TMP/personas.tsv"
fi

# ---------------------------------------------------------------------------
# .env.sandbox (S8) e reuso de segredo (S9)
# ---------------------------------------------------------------------------

echo "== .env.sandbox"

[ -f "$ENV_SB" ] || emit_err "S8: sandbox/.env.sandbox nao existe"

if [ ! -e "$REAL_ENV" ]; then
  echo "  .env real ausente na raiz do repo — reuso de segredo (S9) sem o que comparar"
elif [ ! -f "$REAL_ENV" ] || [ ! -r "$REAL_ENV" ]; then
  emit_err "S9: o .env real existe mas nao pode ser lido — reuso de segredo nao conferido"
else
  # Os valores nunca saem do awk: a saida so carrega o nome da chave do sandbox.
  S9_FILES=("$REAL_ENV")
  S9_EXAMPLE=""
  if [ -f "$ROOT/.env.example" ] && [ -r "$ROOT/.env.example" ]; then
    S9_EXAMPLE="$ROOT/.env.example"
    S9_FILES+=("$S9_EXAMPLE")
  fi
  [ -f "$ENV_SB" ] && S9_FILES+=("$ENV_SB")
  [ -f "$PERSONAS" ] && S9_FILES+=("$PERSONAS")

  GATE_REAL_ENV="$REAL_ENV" GATE_ENV_EXAMPLE="$S9_EXAMPLE" awk '
  function norm(v,    q) {
    sub(/\r$/, "", v); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
    q = substr(v, 1, 1)
    if (length(v) >= 2 && (q == "\"" || q == SQ) && substr(v, length(v), 1) == q) v = substr(v, 2, length(v) - 2)
    return v
  }
  function harmless(v,    l) {
    if (length(v) < 8) return 1
    if (v ~ /^[0-9]+$/) return 1
    l = tolower(v)
    return (l == "true" || l == "false" || l == "null" || l == "local" || l == "localhost" || l == "production" || l == "testing")
  }
  # Valor identico a um do .env real, salvo se o .env.example traz a MESMA chave com o MESMO valor.
  function reused(key, v) {
    if (harmless(v) || !(v in SECRET)) return 0
    if (key != "" && (key in EX1) && (EX1[key] == v || EX2[key] == v)) return 0
    return 1
  }

  BEGIN { SQ = sprintf("%c", 39); REAL = ENVIRON["GATE_REAL_ENV"]; EXAMPLE = ENVIRON["GATE_ENV_EXAMPLE"] }

  {
    line = $0
    sub(/\r$/, "", line)
    if (line ~ /^[ \t]*$/ || line ~ /^[ \t]*#/) next
    key = ""; v1 = norm(line); v2 = v1
    if (line ~ /^[ \t]*(export[ \t]+)?[A-Za-z_][A-Za-z0-9_]*=/) {
      s = line; sub(/^[ \t]*(export[ \t]+)?/, "", s)
      key = s; sub(/=.*$/, "", key)
      raw = substr(s, length(key) + 2)
      v1 = norm(raw)
      v2 = raw; sub(/[ \t]+#.*$/, "", v2); v2 = norm(v2)
    }
    if (FILENAME == REAL) {
      if (!harmless(v1)) SECRET[v1] = 1
      if (!harmless(v2)) SECRET[v2] = 1
      next
    }
    if (EXAMPLE != "" && FILENAME == EXAMPLE) {
      if (key != "") { EX1[key] = v1; EX2[key] = v2 }
      next
    }
    if (reused(key, v1) || reused(key, v2)) {
      label = FILENAME; sub(/^.*\//, "", label)
      print "ERR\tS9: " label ": " (key != "" ? "valor de " key : "linha " FNR) " e identico a um valor do .env real do projeto"
    }
  }
  ' "${S9_FILES[@]}" > "$TMP/reuse.tsv" 2> /dev/null || emit_err "S9: comparacao com o .env real falhou — reuso de segredo nao conferido"

  report_parse "$TMP/reuse.tsv"
fi

# ---------------------------------------------------------------------------
# selftest-mutate.sh (S10) e SANDBOX.md (S11)
# ---------------------------------------------------------------------------

echo "== selftest-mutate.sh"

if [ ! -f "$MUTATE" ]; then
  emit_err "S10: sandbox/selftest-mutate.sh nao existe"
else
  sh -n "$MUTATE" 2> /dev/null || emit_err "S10: selftest-mutate.sh nao passa em sh -n"
fi

echo "== SANDBOX.md"

if [ ! -f "$DOC" ]; then
  emit_err "S11: $DIR/SANDBOX.md nao existe"
else
  awk '
  function err(m) { print "ERR\t" m }
  { sub(/[ \t\r]+$/, "") }
  NR == 1 && $0 !~ /^# Sandbox: ./ { err("S11: SANDBOX.md: linha 1 deve ser \"# Sandbox: <projeto>\"") }
  /^## / { S[$0] = 1 }
  END {
    if (NR == 0) err("S11: SANDBOX.md: linha 1 deve ser \"# Sandbox: <projeto>\"")
    n = split("Services Fakes Personas Reset Isolation Limits", a, " ")
    for (i = 1; i <= n; i++) if (!(("## " a[i]) in S)) err("S11: SANDBOX.md: falta a secao \"## " a[i] "\"")
  }
  ' "$DOC" > "$TMP/doc.tsv"
  report_parse "$TMP/doc.tsv"
fi

# ---------------------------------------------------------------------------
# Hash de aprovacao
# ---------------------------------------------------------------------------

echo "== sandbox/"

# Link simbolico nao entra no hash (so arquivo regular): trocar o alvo mudaria
# o sandbox sem invalidar a aprovacao.
while IFS= read -r -d '' f; do
  rel="${f#"$SB"/}"
  emit_err "sandbox/ contem link simbolico (nao coberto pelo hash): ${rel//[^[:print:]]/?}"
done < <(find "$SB" \( -path "$SB/.gate" -o -path "$SB/.state" \) -prune -o -type l -print0)

HASH=$(approval_hash) || HASH=""
if [ -n "$HASH" ]; then
  echo "  hash: sha256:$HASH"
else
  emit_err "hash de aprovacao nao pode ser calculado (sha256sum ausente ou arquivo ilegivel)"
fi

STATIC_ERRS=$ERRS

# ---------------------------------------------------------------------------
# Live (L1-L7)
# ---------------------------------------------------------------------------

LIVE_OK=1
LOG="$TMP/live.log"

live_fail() { emit_err "$1"; LIVE_OK=0; }
live_ok()   { printf '  ok     %s\n' "$1"; }
show_log()  { tail -n 15 "$1" | tr -cd '\11\12\40-\176' | sed 's/^/         | /'; }
in_tree()   { case "$1" in "$2" | "$2"/*) return 0 ;; esac; return 1; }

# docker compose do proprio gate: projeto explicito, nunca o herdado do ambiente.
dkc() { dk compose -p "$PROJECT" -f "$COMPOSE" "$@"; }

# Caminho fisico (sem symlink) quando existe neste host; senao, o proprio texto.
phys() {
  local p="${1%/}" d
  [ -n "$p" ] || p="/"
  if [ -d "$p" ]; then
    (cd -- "$p" 2> /dev/null && pwd -P) || printf '%s\n' "$p"
  elif [ -e "$p" ] && d=$(cd -- "$(dirname -- "$p")" 2> /dev/null && pwd -P); then
    printf '%s/%s\n' "${d%/}" "$(basename -- "$p")"
  else
    printf '%s\n' "$p"
  fi
}

# fingerprint <rotulo>: deixa a linha em FP (vazio em falha).
fingerprint() {
  local out="$TMP/fp.out" n
  FP=""
  if ! sb 300 fingerprint > "$out" 2>> "$LOG"; then
    live_fail "$1: \"sandbox.sh fingerprint\" saiu com erro"
    return 1
  fi
  n=$(grep -c '' "$out")
  if [ "$n" -ne 1 ]; then
    live_fail "$1: fingerprint deve imprimir exatamente UMA linha (vieram $n)"
    return 1
  fi
  IFS= read -r FP < "$out" || true
  if [ -z "$FP" ]; then
    live_fail "$1: fingerprint vazio"
    return 1
  fi
}

# L2: cada container do projeto, pelo que o runtime diz (nao pelo que o YAML promete).
check_containers() {
  local ids="$TMP/ids.txt" id short v n net type src rw p
  : > "$TMP/nets.txt"
  if ! dkc ps -q > "$ids" 2>> "$LOG"; then
    live_fail "L2: \"docker compose ps -q\" falhou"
    return 1
  fi
  n=$(grep -c . "$ids")
  if [ "$n" -lt 2 ]; then
    live_fail "L2: esperava ao menos 2 containers no projeto $PROJECT (achou $n)"
    return 1
  fi

  while IFS= read -r id; do
    [ -n "$id" ] || continue
    case "$id" in *[!0-9a-f]*) live_fail "L2: id de container inesperado na saida do ps"; continue ;; esac
    short="${id:0:12}"

    v=$(dk inspect --format '{{.HostConfig.NetworkMode}}' "$id" 2>> "$LOG") || { live_fail "L2: $short: docker inspect falhou"; continue; }
    [ "$v" != "host" ] || live_fail "L2: $short: NetworkMode=host"

    v=$(dk inspect --format '{{.HostConfig.Privileged}}' "$id" 2>> "$LOG") || v=""
    [ "$v" = "false" ] || live_fail "L2: $short: container privilegiado"

    v=$(dk inspect --format '{{len .HostConfig.PortBindings}}' "$id" 2>> "$LOG") || v=""
    [ "$v" = "0" ] || live_fail "L2: $short: porta publicada no host"

    if ! dk inspect --format '{{range .NetworkSettings.Networks}}{{println .NetworkID}}{{end}}' "$id" > "$TMP/cnets.txt" 2>> "$LOG"; then
      live_fail "L2: $short: docker inspect (redes) falhou"
      continue
    fi
    n=0
    while IFS= read -r net; do
      [ -n "$net" ] || continue
      n=$((n + 1))
      case "$net" in *[!0-9a-zA-Z_.-]*) live_fail "L2: $short: id de rede inesperado"; continue ;; esac
      printf '%s\n' "$net" >> "$TMP/nets.txt"
      v=$(dk network inspect --format '{{.Internal}}' "$net" 2>> "$LOG") || v=""
      [ "$v" = "true" ] || live_fail "L2: $short: rede ${net:0:12} nao e internal"
    done < "$TMP/cnets.txt"
    [ "$n" -gt 0 ] || live_fail "L2: $short: nenhuma rede anexada — isolamento nao conferido"

    if ! dk inspect --format '{{range .Mounts}}{{.Type}}{{"\t"}}{{.Source}}{{"\t"}}{{.RW}}{{"\n"}}{{end}}' "$id" > "$TMP/mounts.tsv" 2>> "$LOG"; then
      live_fail "L2: $short: docker inspect (mounts) falhou"
      continue
    fi
    while IFS=$'\t' read -r type src rw; do
      [ -n "$type" ] || continue
      case "$src" in *docker.sock*) live_fail "L2: $short: monta o docker.sock"; continue ;; esac
      [ "$type" = "bind" ] || continue
      p=$(phys "$src")
      if [ "$p" = "$ROOT" ]; then live_fail "L2: $short: bind da raiz do repositorio"; continue; fi
      if [ "${p##*/}" = ".env" ]; then live_fail "L2: $short: bind de um arquivo .env do host"; continue; fi
      if in_tree "$p" "$ROOT/.git"; then live_fail "L2: $short: bind de .git"; continue; fi
      if in_tree "$p" "$SB"; then continue; fi
      if in_tree "$SB" "$p"; then live_fail "L2: $short: bind de um diretorio que contem o sandbox"; continue; fi
      if in_tree "$p" "$ROOT" && [ "$rw" != "false" ]; then
        live_fail "L2: $short: bind gravavel dentro do repositorio: ${p//[^[:print:]]/?}"
      fi
    done < "$TMP/mounts.tsv"
  done < "$ids"

  [ "$LIVE_OK" -eq 1 ]
}

# L4: sonda de egress escrita pelo gate e executada no runner.
egress_probe() {
  local probe="$GATE/egress-probe.sh" out="$TMP/egress.out" rc
  cat > "$probe" << 'PROBE'
#!/bin/sh
# Gerado por check-sandbox.sh (L4) — nao edite.
if [ -z "$SANDBOX_BASE_URL" ]; then echo "GATE_PROBE env=missing"; exit 12; fi
command -v curl > /dev/null 2>&1 || { echo "GATE_PROBE curl=missing"; exit 13; }
if [ -n "$SANDBOX_PERSONAS" ] && [ -r "$SANDBOX_PERSONAS" ]; then echo "GATE_PROBE personas=ok"; else echo "GATE_PROBE personas=missing"; fi

# try <url>: code = status HTTP (000 = sem resposta); conn = 1 se o TCP conectou.
try() {
  out=$(curl -g -s -o /dev/null -w '%{http_code} %{time_connect}' --connect-timeout 5 --max-time 5 "$1" 2> /dev/null)
  rc=$?
  code=${out%% *}
  left=$(printf '%s' "${out#* }" | tr -d '0.,')
  conn=0
  [ -n "$left" ] && conn=1
}

# Controle positivo: qualquer resposta HTTP serve; so falha de conexao reprova.
try "$SANDBOX_BASE_URL"
case "$code" in
  [1-5][0-9][0-9]) echo "GATE_PROBE control=ok" ;;
  *) echo "GATE_PROBE control=fail"; exit 10 ;;
esac

# Negativos: bloqueado = sem resposta HTTP, sem conexao TCP e curl com erro.
blocked() { [ "$rc" -ne 0 ] && [ "$code" = "000" ] && [ "$conn" -eq 0 ]; }
try http://1.1.1.1
if blocked; then echo "GATE_PROBE ip=blocked"; else echo "GATE_PROBE ip=reachable"; fi
try http://example.com
if blocked; then echo "GATE_PROBE host=blocked"; else echo "GATE_PROBE host=reachable"; fi
exit 0
PROBE
  sb 300 exec "$probe" > "$out" 2>> "$LOG"
  rc=$?
  if ! grep -qx 'GATE_PROBE control=ok' "$out"; then
    live_fail "L4: controle positivo falhou (curl em \$SANDBOX_BASE_URL a partir do runner) — sonda inconclusiva, nao conta como egress bloqueado"
    show_log "$out"
    return 1
  fi
  grep -qx 'GATE_PROBE personas=ok' "$out" || live_fail "L4: \$SANDBOX_PERSONAS ausente ou ilegivel dentro do runner"
  if grep -qx 'GATE_PROBE ip=reachable' "$out"; then
    live_fail "L4: egress aberto — IP publico (http://1.1.1.1) alcancavel de dentro do sandbox"
  elif ! grep -qx 'GATE_PROBE ip=blocked' "$out"; then
    live_fail "L4: sonda de IP publico sem resultado — inconclusiva"
  fi
  if grep -qx 'GATE_PROBE host=reachable' "$out"; then
    live_fail "L4: egress aberto — hostname publico (http://example.com) alcancavel de dentro do sandbox"
  elif ! grep -qx 'GATE_PROBE host=blocked' "$out"; then
    live_fail "L4: sonda de hostname publico sem resultado — inconclusiva"
  fi
  [ "$rc" -eq 0 ] || live_fail "L4: \"sandbox.sh exec\" da sonda saiu com $rc"
  [ "$LIVE_OK" -eq 1 ]
}

# L4b: uma bridge "internal" ainda tem gateway no host — as portas que o host
# publica (ex.: o banco do ambiente de dev) nao podem responder de dentro do sandbox.
gateway_probe() {
  local probe="$GATE/gateway-probe.sh" out="$TMP/gateway.out" gws="$TMP/gws.txt" ports="$TMP/ports.txt" pairs="$TMP/pairs.txt"
  local net v g p total=0 npairs nblocked rc pair
  v=""
  : > "$TMP/gws.raw"
  while IFS= read -r net; do
    [ -n "$net" ] || continue
    v=$(dk network inspect --format '{{range .IPAM.Config}}{{.Gateway}} {{end}}' "$net" 2>> "$LOG") || { live_fail "L4b: docker network inspect (gateway) falhou"; return 1; }
    printf '%s\n' "$v" | tr ' \t' '\n\n' >> "$TMP/gws.raw"
  done < <(sort -u "$TMP/nets.txt")
  grep -v '^$' "$TMP/gws.raw" | sort -u > "$gws"
  while IFS= read -r g; do
    case "$g" in *[!0-9a-fA-F.:]*) live_fail "L4b: endereco de gateway inesperado na saida do docker"; return 1 ;; esac
  done < "$gws"
  if [ ! -s "$gws" ]; then
    live_ok "L4b sem gateway nas redes do sandbox — nada a sondar"
    return 0
  fi

  if ! dk ps --format '{{.Ports}}' > "$TMP/ps-ports.txt" 2>> "$LOG"; then
    live_fail "L4b: \"docker ps\" falhou — portas publicadas no host nao conferidas"
    return 1
  fi
  awk '{
    n = split($0, a, ",")
    for (i = 1; i <= n; i++) {
      p = index(a[i], "->")
      if (p == 0) continue
      h = substr(a[i], 1, p - 1)
      sub(/^.*:/, "", h)
      if (h ~ /^[0-9]+$/) print h + 0
      else if (h ~ /^[0-9]+-[0-9]+$/) { split(h, r, "-"); for (j = r[1] + 0; j <= r[2] + 0 && j - r[1] < 64; j++) print j }
    }
  }' "$TMP/ps-ports.txt" | sort -n -u > "$ports"
  [ -s "$ports" ] || printf '%s\n' 22 80 443 3306 5432 6379 > "$ports"

  : > "$pairs"
  while IFS= read -r p; do
    while IFS= read -r g; do
      total=$((total + 1))
      [ "$total" -le 40 ] || continue
      case "$g" in
        *:*) printf '[%s]:%s\n' "$g" "$p" ;;
        *)   printf '%s:%s\n' "$g" "$p" ;;
      esac >> "$pairs"
    done < "$gws"
  done < "$ports"
  npairs=$(grep -c . "$pairs")
  [ "$total" -le 40 ] || emit_warn "L4b: $total pares gateway:porta — sonda limitada aos 40 primeiros"

  {
    cat << 'PROBE'
#!/bin/sh
# Gerado por check-sandbox.sh (L4b) — nao edite.
n=0
# Alcancavel = qualquer desfecho que nao seja falha/timeout de conexao TCP.
probe() {
  out=$(curl -g -s -o /dev/null -w '%{time_connect}' --connect-timeout 3 --max-time 5 "http://$1/" 2> /dev/null)
  rc=$?
  n=$((n + 1))
  left=$(printf '%s' "$out" | tr -d '0.,')
  if [ -z "$left" ] && { [ "$rc" -eq 7 ] || [ "$rc" -eq 28 ]; }; then
    echo "GATE_PROBE gw=$1 blocked"
  else
    echo "GATE_PROBE gw=$1 reachable"
  fi
}
PROBE
    while IFS= read -r pair; do
      printf "probe '%s'\n" "$pair"
    done < "$pairs"
    printf '%s\n' 'echo "GATE_PROBE gw_done=$n"'
  } > "$probe"

  sb 300 exec "$probe" > "$out" 2>> "$LOG"
  rc=$?
  while IFS= read -r pair; do
    live_fail "L4b: porta do host alcancavel pelo gateway da rede do sandbox: $pair"
  done < <(sed -n 's/^GATE_PROBE gw=\(.*\) reachable$/\1/p' "$out" | grep -Fx -f "$pairs")
  nblocked=$(grep -c '^GATE_PROBE gw=.* blocked$' "$out")
  if [ "$LIVE_OK" -eq 1 ]; then
    if [ "$rc" -ne 0 ] || [ "$nblocked" -ne "$npairs" ] || ! grep -qx "GATE_PROBE gw_done=$npairs" "$out"; then
      live_fail "L4b: sonda de gateway incompleta ($nblocked de $npairs pares conferidos, exit $rc) — inconclusiva"
    fi
  fi
  [ "$LIVE_OK" -eq 1 ] && live_ok "L4b $npairs par(es) gateway:porta do host inalcancaveis (gateways: $(tr '\n' ' ' < "$gws" | sed 's/ $//') · portas: $(sed 's/^.*://' "$pairs" | sort -n -u | tr '\n' ' ' | sed 's/ $//'))"
  [ "$LIVE_OK" -eq 1 ]
}

run_live() {
  local rc fp0 fp1 t0 t1
  : > "$LOG"
  if ! mkdir -p "$GATE" 2> /dev/null; then live_fail "nao foi possivel criar sandbox/.gate"; return; fi
  rm -f "$GATE/live-pass"
  if ! command -v docker > /dev/null 2>&1; then live_fail "docker nao encontrado no PATH"; return; fi

  UP_ATTEMPTED=1
  sb 1800 up > "$LOG" 2>&1
  rc=$?
  if [ "$rc" -ne 0 ]; then live_fail "L1: \"sandbox.sh up\" saiu com $rc"; show_log "$LOG"; return; fi
  live_ok "L1 up"

  check_containers || return
  live_ok "L2 containers isolados (rede internal, sem porta publicada, repo so leitura)"

  if ! sb 300 health >> "$LOG" 2>&1; then live_fail "L3: \"sandbox.sh health\" saiu com erro"; return; fi
  live_ok "L3 health"

  egress_probe || return
  live_ok "L4 egress bloqueado (controle positivo ok)"
  gateway_probe || return

  fingerprint "L5" || return
  fp0="$FP"
  fingerprint "L5" || return
  if [ "$FP" != "$fp0" ]; then live_fail "L5: duas chamadas seguidas de fingerprint imprimiram linhas diferentes"; return; fi
  live_ok "L5 fingerprint deterministico"

  if ! sb 300 exec "$MUTATE" >> "$LOG" 2>&1; then live_fail "L6: \"sandbox.sh exec selftest-mutate.sh\" saiu com erro"; return; fi
  fingerprint "L6" || return
  fp1="$FP"
  if [ "$fp1" = "$fp0" ]; then live_fail "L6: o fingerprint nao mudou depois do selftest-mutate.sh — ele nao enxerga mutacao"; return; fi
  t0=$(date +%s)
  sb 300 reset >> "$LOG" 2>&1
  rc=$?
  t1=$(date +%s)
  RESET_SECONDS=$((t1 - t0))
  if [ "$rc" -ne 0 ]; then live_fail "L6: \"sandbox.sh reset\" saiu com $rc"; return; fi
  [ "$RESET_SECONDS" -le 60 ] || emit_warn "L6: reset levou ${RESET_SECONDS}s (> 60s) — cada PoC paga esse custo"
  fingerprint "L6" || return
  if [ "$FP" != "$fp0" ]; then live_fail "L6: o reset nao restaurou o estado original (fingerprint difere do inicial)"; return; fi
  if ! sb 300 health >> "$LOG" 2>&1; then live_fail "L6: \"sandbox.sh health\" falhou depois do reset"; return; fi
  live_ok "L6 reset restaura o estado (${RESET_SECONDS}s)"
}

live_down() {
  local left
  DOWN_DONE=1
  sb 300 down >> "$LOG" 2>&1 || live_fail "L7: \"sandbox.sh down\" saiu com erro"
  if ! left=$(dkc ps -a -q 2>> "$LOG"); then live_fail "L7: \"docker compose ps\" falhou depois do down"; return; fi
  if [ -n "$left" ]; then live_fail "L7: ainda ha container do projeto $PROJECT depois do down"; return; fi
  [ "$LIVE_OK" -eq 1 ] && live_ok "L7 down"
}

if [ "$LIVE" -eq 1 ]; then
  echo "== Live"
  if [ "$STATIC_ERRS" -gt 0 ]; then
    emit_err "live nao executado: corrija antes os erros estaticos (nada sobe com o estatico vermelho)"
  else
    run_live
    if [ "$UP_ATTEMPTED" -eq 1 ]; then
      if [ "$KEEP_UP" -eq 1 ]; then
        echo "  --keep-up: sandbox mantido no ar (L7 nao conferido)"
      else
        live_down
      fi
    fi
    if [ "$LIVE_OK" -eq 1 ]; then
      HASH_AFTER=$(approval_hash) || HASH_AFTER=""
      if [ -z "$HASH" ] || [ "$HASH_AFTER" != "$HASH" ]; then
        live_fail "arquivos de sandbox/ mudaram durante o live — estado de runtime so em sandbox/.state/"
      fi
    fi
    if [ "$LIVE_OK" -eq 1 ]; then
      LIVE_STATUS="pass"
      if [ "$KEEP_UP" -eq 1 ]; then
        echo "  --keep-up: live-pass nao gravado — a aprovacao exige um --live completo (com L7)"
      else
        printf '%s\n' "$HASH" > "$GATE/live-pass"
      fi
    else
      LIVE_STATUS="fail"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Aprovacao
# ---------------------------------------------------------------------------

echo "== Aprovacao"

if [ "$APPROVE" -eq 1 ]; then
  LIVE_PASS=""
  if [ -f "$GATE/live-pass" ]; then IFS= read -r LIVE_PASS < "$GATE/live-pass" || true; fi
  if [ "$STATIC_ERRS" -gt 0 ]; then
    emit_err "aprovacao recusada: checks estaticos vermelhos"
  elif [ "$LIVE" -eq 1 ] && [ "$LIVE_STATUS" != "pass" ]; then
    emit_err "aprovacao recusada: live vermelho"
  elif [ -z "$HASH" ] || [ "$LIVE_PASS" != "$HASH" ]; then
    emit_err "aprovacao recusada: sandbox/.gate/live-pass ausente ou de outra versao dos arquivos — rode com --live"
  elif printf 'sha256:%s %s\n' "$HASH" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$SB/APPROVED"; then
    echo "  aprovado: sandbox/APPROVED gravado"
  else
    emit_err "aprovacao recusada: nao foi possivel gravar sandbox/APPROVED"
  fi
fi

if [ -f "$SB/APPROVED" ]; then
  APPROVED_LINE=""
  IFS= read -r APPROVED_LINE < "$SB/APPROVED" || true
  case "$APPROVED_LINE" in
    "sha256:$HASH "?*) [ -n "$HASH" ] && APPROVAL="current" || APPROVAL="stale" ;;
    *) APPROVAL="stale" ;;
  esac
  [ "$APPROVAL" = "current" ] || emit_warn "aprovacao obsoleta: arquivos de sandbox/ mudaram depois do APPROVED — rode --live e --approve de novo"
fi
echo "  aprovacao: $APPROVAL"

echo
if [ "$ERRS" -eq 0 ]; then
  echo "OK: sandbox integro ($WARNS aviso(s))."
else
  echo "FALHA: $ERRS erro(s), $WARNS aviso(s)."
fi
summary

[ "$ERRS" -eq 0 ]
