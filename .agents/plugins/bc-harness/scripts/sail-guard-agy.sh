#!/usr/bin/env bash
#
# sail-guard-agy.sh — hook PreToolUse (run_command) do plugin Antigravity do bc-harness.
#
# Adapta o contrato camelCase de hooks do Antigravity (toolCall.args.CommandLine,
# workspacePaths/cwd) para a mesma logica do scripts/sail-guard.sh: se o projeto
# usa Laravel Sail (vendor/bin/sail existe), bloqueia comandos PHP/DB/Artisan
# no host devolvendo {"decision":"deny","reason":...}. Caso contrario, devolve
# {"decision":"allow"} para nao acionar fail-closed em schemas de PreToolUse.

set -u

INPUT="$(cat)"

allow_exit() {
  printf '{"decision":"allow"}\n'
  exit 0
}

deny_exit() {
  local reason="$1"
  if command -v jq > /dev/null 2>&1; then
    jq -nc --arg reason "$reason" '{decision: "deny", reason: $reason}'
  elif command -v python3 > /dev/null 2>&1; then
    python3 -c 'import json,sys;print(json.dumps({"decision":"deny","reason":sys.argv[1]}))' "$reason"
  else
    local esc
    esc=$(printf '%s' "$reason" | tr '\n' ' ' | sed 's/"/\\"/g')
    printf '{"decision":"deny","reason":"%s"}\n' "$esc"
  fi
  exit 0
}

# --- pre-filtro barato: roda em todo run_command, sai cedo se nao ha suspeito
case "$INPUT" in
  *php*|*artisan*|*composer*|*vendor/bin/*|*mysql*|*mariadb*|*psql*|*redis-cli*) ;;
  *) allow_exit ;;
esac

# --- extrai cwd e command do payload Antigravity (jq > python3 > falha aberto)
if command -v jq > /dev/null 2>&1; then
  CWD=$(printf '%s' "$INPUT" | jq -r '.cwd // .workspacePaths[0] // empty')
  CMD=$(printf '%s' "$INPUT" | jq -r '.toolCall.args.CommandLine // .tool_input.command // empty')
elif command -v python3 > /dev/null 2>&1; then
  CWD=$(printf '%s' "$INPUT" | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("cwd") or (d.get("workspacePaths") or [""])[0])')
  CMD=$(printf '%s' "$INPUT" | python3 -c 'import json,sys;d=json.load(sys.stdin);print((d.get("toolCall") or {}).get("args",{}).get("CommandLine") or (d.get("tool_input") or {}).get("command",""))')
else
  allow_exit
fi
[ -z "$CMD" ] && allow_exit

# --- detecta Sail: sobe do cwd ate a raiz procurando vendor/bin/sail
SAIL_ROOT=""
dir="${CWD:-$PWD}"
while [ -n "$dir" ] && [ "$dir" != "/" ]; do
  if [ -f "$dir/vendor/bin/sail" ]; then
    SAIL_ROOT="$dir"
    break
  fi
  dir=$(dirname "$dir")
done
[ -z "$SAIL_ROOT" ] && allow_exit

# --- quebra o comando em segmentos (&&, ||, |, ; e quebras de linha)
SEGMENTS=$(printf '%s' "$CMD" | tr '\n' ';' | sed 's/&&/;/g; s/||/;/g; s/|/;/g')

OFFENDER=""
SUGGESTION=""
IFS=';' read -ra PARTS <<< "$SEGMENTS"
for part in "${PARTS[@]}"; do
  seg=$(printf '%s' "$part" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  seg=$(printf '%s' "$seg" | sed -E 's/^(sudo[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*//')
  [ -z "$seg" ] && continue

  case "$seg" in
    sail\ *|./vendor/bin/sail*|vendor/bin/sail*|*docker\ compose\ exec*|*docker-compose\ exec*|*docker\ exec*) continue ;;
  esac

  rest=""
  case "$seg" in
    php\ artisan\ *)          rest="artisan ${seg#php artisan }" ;;
    php[0-9.]*\ artisan\ *)   rest="artisan ${seg#* artisan }" ;;
    php|php\ *)               rest="php ${seg#php}" ;;
    php[0-9.]*\ *)            rest="php ${seg#* }" ;;
    ./artisan\ *|artisan\ *)  rest="artisan ${seg#*artisan }" ;;
    composer|composer\ *)     rest="composer ${seg#composer}" ;;
    ./vendor/bin/*)           rest="bin ${seg#./vendor/bin/}" ;;
    vendor/bin/*)             rest="bin ${seg#vendor/bin/}" ;;
    mysql|mysql\ *)           rest="mysql" ;;
    mariadb|mariadb\ *)       rest="mariadb" ;;
    psql|psql\ *)             rest="psql" ;;
    redis-cli|redis-cli\ *)   rest="redis" ;;
    *) continue ;;
  esac

  OFFENDER="$seg"
  SUGGESTION="./vendor/bin/sail $(printf '%s' "$rest" | sed 's/[[:space:]]\{1,\}/ /g; s/^ //; s/ $//')"
  break
done

[ -z "$OFFENDER" ] && allow_exit

REASON="BLOQUEADO pelo sail-guard: este projeto usa Laravel Sail ($SAIL_ROOT/vendor/bin/sail existe).
Comando \"$OFFENDER\" rodaria no HOST, onde PHP/banco/redis podem nao existir — e vai falhar (connection refused, php not found).
Use o equivalente via Sail:
  $SUGGESTION
Se os containers nao estiverem de pe, suba antes com: ./vendor/bin/sail up -d"

deny_exit "$REASON"
