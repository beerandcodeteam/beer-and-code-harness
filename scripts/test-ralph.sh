#!/usr/bin/env bash
#
# test-ralph.sh — suite red/green do scripts/ralph.sh com engine mock.
#
# Nenhuma chamada de rede, nenhum token gasto: binarios fake `claude`, `codex`
# e `kiro-cli`
# entram no PATH e o comportamento e escolhido por MOCK_SCENARIO.
#
# Uso: scripts/test-ralph.sh [nome-do-caso]   (exit 0 = tudo verde)

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# RALPH_BIN permite apontar para uma copia patchada (prova red dos testes).
RALPH="${RALPH_BIN:-$ROOT/scripts/ralph.sh}"
ONLY="${1:-}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
CURRENT=""

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'

ok()   { PASS=$((PASS + 1)); echo -e "  ${GREEN}ok${NC}   $1"; }
bad()  { FAIL=$((FAIL + 1)); echo -e "  ${RED}FAIL${NC} $1"; }

assert_eq() {
  local expected="$1" actual="$2" msg="$3"
  if [ "$expected" = "$actual" ]; then ok "$msg"; else bad "$msg (esperado '$expected', veio '$actual')"; fi
}

assert_contains() {
  local haystack_file="$1" needle="$2" msg="$3"
  if grep -qF "$needle" "$haystack_file"; then ok "$msg"; else bad "$msg (nao achou '$needle')"; fi
}

assert_not_contains() {
  local haystack_file="$1" needle="$2" msg="$3"
  if grep -qF "$needle" "$haystack_file"; then bad "$msg (achou '$needle')"; else ok "$msg"; fi
}

# ---------------------------------------------------------------------------
# Mock engine — vale para claude, codex e kiro-cli (dispatch por basename)
# ---------------------------------------------------------------------------

make_mocks() {
  local bin="$1"
  mkdir -p "$bin"

  cat > "$bin/mock-engine" <<'MOCK'
#!/usr/bin/env bash
set -uo pipefail

name=$(basename "$0")
state="${MOCK_STATE:?}"
scenario="${MOCK_SCENARIO:-ok}"
prompt=""
verify=0

bump() {
  local f="$state/$1" n=0
  [ -f "$f" ] && n=$(cat "$f")
  n=$((n + 1))
  echo "$n" > "$f"
  echo "$n"
}

model=""
outfmt=""

if [ "$name" = "claude" ]; then
  # claude -p real le stdin quando nao e TTY: se o ralph nao redirecionar
  # < /dev/null, o mock engole o stream de quem chamou (ex: manifest do loop).
  [ -t 0 ] || cat > /dev/null
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p) prompt="$2"; shift 2 ;;
      --allowedTools) verify=1; shift 2 ;;
      --model) model="$2"; shift 2 ;;
      --output-format) outfmt="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
elif [ "$name" = "kiro-cli" ]; then
  if [ "${1:-}" = "whoami" ]; then
    if [ "$scenario" = "kiro-logged-out" ]; then echo "Not logged in"; exit 1; fi
    echo "Logged in with Builder ID"
    exit 0
  fi
  [ -t 0 ] || cat > /dev/null
  shift   # chat
  flags=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --agent|--agent-engine) flags+=" $1 $2"; shift 2 ;;
      --model) flags+=" $1 $2"; model="$2"; shift 2 ;;
      --output-format) flags+=" $1 $2"; outfmt="$2"; shift 2 ;;
      --trust-tools=*) flags+=" $1"; [ "$1" = "--trust-tools=read,grep,glob" ] && verify=1; shift ;;
      -*) flags+=" $1"; shift ;;
      *) prompt="$1"; shift ;;
    esac
  done
  echo "${flags# }" >> "$state/kiro_args"
  # O que a sessao enxerga: e assim que os testes provam o isolamento do ~/.kiro.
  echo "$HOME" > "$state/kiro_home"
  ls -A "$HOME/.kiro" 2>/dev/null | tr '\n' ' ' > "$state/kiro_dotkiro"
  ls "$HOME/.kiro/agents" 2>/dev/null | tr '\n' ' ' > "$state/kiro_agents"
  cat "$HOME/.kiro/settings/cli.json" > "$state/kiro_cli_json" 2>/dev/null
  cat "$HOME/.kiro/agents/ralph-impl.json" > "$state/kiro_impl_agent" 2>/dev/null
  cat "$HOME/.kiro/agents/ralph-verify.json" > "$state/kiro_verify_agent" 2>/dev/null
  if [ -L "$HOME/.gitconfig" ]; then echo yes; else echo no; fi > "$state/kiro_gitconfig_link"
else
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --sandbox) [ "$2" = "read-only" ] && verify=1; shift 2 ;;
      --model) model="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  prompt=$(cat)
fi

grep -q '^RALPH_VERIFY' <<< "$prompt" && verify=1

# Grava o modelo pedido para a sessao verificadora (assert do teste de modelo).
if [ "$verify" -eq 1 ] && [ -n "$model" ]; then
  echo "$model" > "$state/verify_model"
fi

# --- verificador independente ------------------------------------------------
# Verifica o CODIGO REAL, como o verificador de verdade: sem arquivo de
# implementacao no repo, a fase esta incompleta.
if [ "$verify" -eq 1 ]; then
  n=$(bump verify_calls)
  # o modo text do kiro-cli intercala linhas de ferramenta com a resposta
  [ "$name" = "kiro-cli" ] && echo "[tool] Reading src:1"
  tasks=$(grep -cE '^[[:space:]]*- \[[ x]\]' <<< "$prompt")

  implemented=0
  compgen -G "src/impl-*.txt" > /dev/null 2>&1 && implemented=1

  if [ "$implemented" -eq 0 ]; then
    for i in $(seq 1 "$tasks"); do echo "TASK $i: INCOMPLETE — nenhum codigo encontrado"; done
    exit 0
  fi

  if [ "$scenario" = "verify-incomplete-once" ] && [ "$n" -eq 1 ]; then
    echo "TASK 1: INCOMPLETE — o arquivo nao foi criado"
    for i in $(seq 2 "$tasks"); do echo "TASK $i: DONE"; done
  else
    for i in $(seq 1 "$tasks"); do echo "TASK $i: DONE"; done
  fi
  exit 0
fi

# --- sessao de implementacao -------------------------------------------------
n=$(bump impl_calls)

emit_claude_ok()    { echo '{"type":"result","subtype":"success","is_error":false,"result":"implementado"}'; }
emit_claude_limit() { echo "{\"type\":\"result\",\"subtype\":\"error\",\"is_error\":true,\"result\":\"Claude AI usage limit reached|$1\"}"; }

emit_kiro_error() {
  echo '{"type":"runStarted","data":{"payloadSchema":"acp","acpProtocolVersion":1,"engine":"v2"}}'
  printf '{"type":"runError","data":{"sessionId":"mock","stage":"prompt","message":"%s"}}\n' "$1"
}

# Reproduz o stream ACP real de `kiro-cli chat --output-format stream-json`:
# texto FATIADO em agent_message_chunk, metadata no meio da mensagem, log
# nao-JSON no stdout, pensamento citando um marcador (nao pode valer) e
# tool_call de escrita. O finalText repete os marcadores (nao pode valer).
emit_kiro_stream() {
  local total="$1" engine="$2" file="$3" i
  local su='{"type":"sessionUpdate","data":{"sessionId":"mock","update":'
  echo "{\"type\":\"runStarted\",\"data\":{\"payloadSchema\":\"acp\",\"acpProtocolVersion\":1,\"engine\":\"$engine\"}}"
  echo '[INFO] kas.server.starting {"product":"mock"}'
  for i in $(seq 1 "$total"); do
    echo "$su{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"depois emito RALPH-TASK $total DONE\"}}}}"
    echo "$su{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"R\"}}}}"
    echo "$su{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"ALPH-TASK \"}}}}"
    echo '{"type":"metadata","data":{"sessionId":"mock","contextUsagePercentage":1.2}}'
    echo "$su{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"$i START\"}}}}"
    echo "$su{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"t$i\",\"title\":\"Creating impl\",\"kind\":\"edit\",\"locations\":[{\"path\":\"$file\",\"line\":1}],\"rawInput\":{\"command\":\"create\",\"path\":\"$file\"},\"_meta\":{\"kiro\":{\"toolName\":\"write\"}}}}}"
    echo "$su{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"RALPH-T\"}}}}"
    echo "$su{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"ASK $i DONE\\n\\n\"}}}}"
  done
  echo '{"type":"metadata","data":{"sessionId":"mock","meteringUsage":[{"value":0.5,"unit":"credit"}]}}'
  echo '{"type":"runFinished","data":{"sessionId":"mock","status":"success","stopReason":"end_turn","finalText":"RALPH-TASK 1 START RALPH-TASK 1 DONE","finalTextTruncated":false}}'
}

# Reproduz o stream-json real do claude para a lista de tarefas do agente:
# TaskCreate (sem id) -> tool_result com o id -> TaskUpdate por transicao.
# E disso que o ralph tira o progresso por task em tempo real.
emit_stream_tasks() {
  local total="$1" complete_up_to="$2" i
  echo '{"type":"system","subtype":"init","session_id":"mock"}'
  for i in $(seq 1 "$total"); do
    echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"TaskCreate\",\"input\":{\"subject\":\"task $i\"}}]}}"
    echo "{\"type\":\"user\",\"tool_use_result\":{\"task\":{\"id\":\"$i\",\"subject\":\"task $i\"}}}"
  done
  for i in $(seq 1 "$total"); do
    echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"TaskUpdate\",\"input\":{\"taskId\":\"$i\",\"status\":\"in_progress\"}}]}}"
    echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"Bash\",\"input\":{\"command\":\"run\",\"description\":\"rodando os testes da task $i\"}}]}}"
    if [ "$i" -le "$complete_up_to" ]; then
      echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"TaskUpdate\",\"input\":{\"taskId\":\"$i\",\"status\":\"completed\"}}]}}"
    fi
  done
}

case "$scenario" in
  limit-epoch)
    if [ "$n" -eq 1 ]; then
      emit_claude_limit "$(date +%s)"
      exit 1
    fi
    ;;
  limit-generic)
    if [ "$n" -eq 1 ]; then
      echo "Rate limit reached. Try again later."
      exit 1
    fi
    ;;
  kiro-run-error-once)
    if [ "$n" -eq 1 ]; then
      emit_kiro_error "Internal error (code -32603): The model 'x' is not available."
      exit 1
    fi
    ;;
  kiro-credits)
    emit_kiro_error "You have reached your monthly usage limit. Purchase add-on credits or wait for your plan to reset."
    exit 1
    ;;
  kiro-throttle)
    if [ "$n" -eq 1 ]; then
      emit_kiro_error "ThrottlingException: Too many requests, please wait before trying again."
      exit 1
    fi
    ;;
  kiro-error-msg)
    emit_kiro_error "$MOCK_KIRO_ERR"
    exit 1
    ;;
  kiro-error-msg-once)
    if [ "$n" -eq 1 ]; then
      emit_kiro_error "$MOCK_KIRO_ERR"
      exit 1
    fi
    ;;
esac

# stall-after-red: escreve no 1o ciclo (teste vermelho), depois trava sem
# escrever nada. already-done: o codigo ja existe em HEAD, o engine nao escreve.
write=1
[ "$scenario" = "empty-diff" ] && write=0
[ "$scenario" = "already-done" ] && write=0
[ "$scenario" = "stall-after-red" ] && [ "$n" -gt 1 ] && write=0

if [ "$write" -eq 1 ]; then
  mkdir -p src
  echo "impl $n" > "src/impl-$n.txt"
fi

if [ "$scenario" = "false-429" ]; then
  # 429 no MEIO do log: e output de teste do projeto, nao limite de uso.
  echo "FAIL tests/HttpClientTest: expected 429 Too Many Requests, got 200"
  for i in $(seq 1 25); do echo "linha de ruido $i"; done
  echo "Suite corrigida. Done."
  exit 0
fi

if [ "$name" = "claude" ]; then
  if [ "$outfmt" = "stream-json" ]; then
    n_tasks=$(grep -cE '^[[:space:]]*- \[[ x]\]' <<< "$prompt")
    if [ "$scenario" = "tool-error" ]; then
      # Uma ferramenta falhou no meio da sessao (grep sem match, teste
      # vermelho, arquivo inexistente): o tool_result vem com is_error=true.
      # E trabalho normal do agente — o engine terminou bem.
      emit_stream_tasks "$n_tasks" "$n_tasks"
      echo '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"grep: sail: No such file","is_error":true,"tool_use_id":"toolu_x"}]}}'
    elif [ "$scenario" = "stream-slow" ]; then
      # Para o exterior a sessao e uma caixa preta que demora: emite a 1a task
      # concluida e a 2a em andamento, SEGURA, e so entao termina. E a janela em
      # que o teste observa o painel a meio caminho.
      emit_stream_tasks 1 1
      echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"TaskCreate\",\"input\":{\"subject\":\"task 2\"}}]}}"
      echo "{\"type\":\"user\",\"tool_use_result\":{\"task\":{\"id\":\"2\",\"subject\":\"task 2\"}}}"
      echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"TaskUpdate\",\"input\":{\"taskId\":\"2\",\"status\":\"in_progress\"}}]}}"
      touch "$state/slow_midpoint"
      sleep "${MOCK_SLOW_SECS:-4}"
      echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"TaskUpdate\",\"input\":{\"taskId\":\"2\",\"status\":\"completed\"}}]}}"
    else
      emit_stream_tasks "$n_tasks" "$n_tasks"
    fi
  fi
  emit_claude_ok
elif [ "$name" = "kiro-cli" ]; then
  if [ "$outfmt" = "stream-json" ]; then
    n_tasks=$(grep -cE '^[[:space:]]*- \[[ x]\]' <<< "$prompt")
    engine=v2
    [ "$scenario" = "kiro-v3" ] && engine=v3
    emit_kiro_stream "$n_tasks" "$engine" "src/impl-$n.txt"
  else
    echo "Done."
  fi
else
  echo "Done."
fi
exit 0
MOCK

  chmod +x "$bin/mock-engine"
  cp "$bin/mock-engine" "$bin/claude"
  cp "$bin/mock-engine" "$bin/codex"
  cp "$bin/mock-engine" "$bin/kiro-cli"
}

make_testcmd() {
  cat > "$1" <<'TESTCMD'
#!/usr/bin/env bash
set -uo pipefail
state="${MOCK_STATE:?}"
scenario="${MOCK_SCENARIO:-ok}"
# sail test real (docker compose exec) anexa stdin: mesmo risco do claude -p.
[ -t 0 ] || cat > /dev/null
f="$state/test_calls"; n=0
[ -f "$f" ] && n=$(cat "$f")
n=$((n + 1)); echo "$n" > "$f"

if [ "$scenario" = "test-red-once" ] || [ "$scenario" = "stall-after-red" ]; then
  if [ "$n" -eq 1 ]; then
    echo "1 failing test: ExpectedFooTest"
    exit 1
  fi
fi
echo "all green"
exit 0
TESTCMD
  chmod +x "$1"
}

PHASES_FIXTURE='# Test Project — Project Phases

<!-- inputs: project-description.md@sha256:000000000000 -->

## Overview

Projeto de teste.

## Phase 1: Foundation

- [ ] **Task:** cria o arquivo A
  - **Acceptance criteria:**
    - o arquivo existe
- [ ] **Task:** cria o arquivo B
  - **Acceptance criteria:**
    - o arquivo existe

## Phase 2: Feature

- [ ] **Task:** cria o arquivo C
  - **Acceptance criteria:**
    - o arquivo existe

## Open Questions

- nenhuma
'

# Fixture de projeto Laravel + Sail. `sail ps` responde conforme SAIL_UP.
make_sail_fixture() {
  local repo="$1" up="$2"

  touch "$repo/artisan"
  cat > "$repo/composer.json" <<'JSON'
{
  "require-dev": { "laravel/sail": "^1.0" },
  "scripts": { "test": "phpunit" }
}
JSON

  mkdir -p "$repo/vendor/bin"
  cat > "$repo/vendor/bin/sail" <<SAILMOCK
#!/usr/bin/env bash
set -uo pipefail
if [ "\${1:-}" = "ps" ]; then
  if [ "$up" = "up" ]; then
    echo "NAME                IMAGE            STATUS"
    echo "proj-laravel.test-1 sail-8.3/app     Up 2 hours"
    exit 0
  fi
  echo "Sail is not running."
  exit 1
fi
if [ "\${1:-}" = "test" ]; then
  exec "\$MOCK_TEST_CMD"
fi
exit 0
SAILMOCK
  chmod +x "$repo/vendor/bin/sail"
}

# new_case <nome> -> ecoa o diretorio do repo fixture
new_case() {
  local name="$1"
  local dir="$TMP/$name"
  mkdir -p "$dir/repo" "$dir/state" "$dir/bin"
  make_mocks "$dir/bin"
  make_testcmd "$dir/test.sh"

  (
    cd "$dir/repo" || exit 1
    git init -q
    git config user.email "test@ralph"
    git config user.name "Ralph Test"
    mkdir -p .spec/init
    printf '%s' "$PHASES_FIXTURE" > .spec/init/project-phases.md
    git add -A
    git commit -q -m "chore: fixture"
  )
  echo "$dir"
}

# run_ralph <dir> <scenario> [args...] -> ecoa o exit code; log em <dir>/out.log
run_ralph() {
  local dir="$1" scenario="$2"; shift 2
  local rc=0
  (
    cd "$dir/repo" || exit 1
    # -u RALPH_TEST_CMD / RALPH_MAX_CYCLES: o dev pode ter essas exportadas no
    # shell (ex: RALPH_TEST_CMD no .zshrc). Herda-las aqui sobrepoe a deteccao
    # por manifest e quebra os casos 13/16 com uma falha que nao existe no ralph.
    env -u RALPH_TEST_CMD -u RALPH_MAX_CYCLES -u RALPH_MAX_LIMIT_WAITS -u RALPH_KIRO_ISOLATE \
    PATH="$dir/bin:$PATH" \
    MOCK_STATE="$dir/state" \
    MOCK_SCENARIO="$scenario" \
    MOCK_TEST_CMD="$dir/test.sh" \
    RALPH_LIMIT_WAIT_DEFAULT=1 \
    RALPH_LIMIT_BUFFER=1 \
    RALPH_VERIFY="${CASE_VERIFY:-}" \
    RALPH_VERIFY_MODEL="${CASE_VERIFY_MODEL:-}" \
    RALPH_KIRO_ISOLATE="${CASE_KIRO_ISOLATE:-}" \
      bash "$RALPH" "$@" > "$dir/out.log" 2>&1
  ) || rc=$?
  echo "$rc"
}

# Igual ao run_ralph, mas PRESERVA RALPH_TEST_CMD do chamador — para exercitar
# de proposito o caso em que a variavel do ambiente vence a deteccao.
run_ralph_env() {
  local dir="$1" scenario="$2"; shift 2
  local rc=0
  (
    cd "$dir/repo" || exit 1
    PATH="$dir/bin:$PATH" \
    MOCK_STATE="$dir/state" \
    MOCK_SCENARIO="$scenario" \
    MOCK_TEST_CMD="$dir/test.sh" \
    RALPH_LIMIT_WAIT_DEFAULT=1 \
    RALPH_LIMIT_BUFFER=1 \
      bash "$RALPH" "$@" > "$dir/out.log" 2>&1
  ) || rc=$?
  echo "$rc"
}

commits() { git -C "$1/repo" rev-list --count HEAD; }

case_enabled() { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }

header() { CURRENT="$1"; echo -e "\n${YELLOW}== $1${NC}"; }

# ---------------------------------------------------------------------------
# 1. Fase ok de primeira -> 1 commit por fase, progresso gravado
# ---------------------------------------------------------------------------
if case_enabled ok-first; then
  header "1. fase ok de primeira"
  d=$(new_case ok-first)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "2 commits de fase (1 fixture + 2)"
  assert_contains "$d/repo/.phases/.progress" "phase-01.md" "progresso registra phase-01"
  assert_contains "$d/repo/.phases/.progress" "phase-02.md" "progresso registra phase-02"
  assert_eq "feat(phase-2): Feature" "$(git -C "$d/repo" log -1 --pretty=%s)" "mensagem de commit da ultima fase"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "1 sessao de implementacao por fase (2 fases)"
  assert_eq 2 "$(cat "$d/state/verify_calls")" "gate 3 (default always) rodou em toda fase"
fi

# ---------------------------------------------------------------------------
# 2. Gate 2 vermelho 1x -> ciclo de correcao -> verde -> 1 commit so
# ---------------------------------------------------------------------------
if case_enabled test-red-once; then
  header "2. gate 2 vermelho uma vez -> ciclo de correcao"
  d=$(new_case test-red-once)
  rc=$(run_ralph "$d" test-red-once --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "1 commit por fase (ciclo intermediario nao commita)"
  assert_contains "$d/out.log" "Gate 2 vermelho" "gate 2 reportado vermelho"
  assert_contains "$d/out.log" "Ciclo de correcao 2/2" "entrou em ciclo de correcao"
  # o prompt de correcao carrega a causa REAL, nao "os testes falharam" generico
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "ExpectedFooTest" "prompt de correcao carrega a saida do teste"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "## Fase a completar" "prompt de correcao e auto-contido (fase inteira)"
  # logs por ciclo, nunca sobrescritos
  test -f "$d/repo/.phases/logs/phase-01.cycle-1.log" && test -f "$d/repo/.phases/logs/phase-01.cycle-2.log" \
    && ok "logs por ciclo preservados" || bad "logs por ciclo preservados"
fi

# ---------------------------------------------------------------------------
# 3. Engine nao escreve nada e a fase esta incompleta -> falha sem commit
#    (gate 1 sinaliza; quem reprova e o verificador, contra o codigo real)
# ---------------------------------------------------------------------------
if case_enabled empty-diff; then
  header "3. engine nao escreve nada + fase incompleta -> falha sem commit"
  d=$(new_case empty-diff)
  rc=$(run_ralph "$d" empty-diff --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 1 "$rc" "exit 1"
  assert_eq 1 "$(commits "$d")" "nenhum commit criado (sem --allow-empty)"
  assert_contains "$d/out.log" "a sessao nao escreveu nada" "gate 1 sinalizou a sessao vazia"
  assert_contains "$d/out.log" "Gate 3 vermelho" "verificador reprovou contra o codigo real"
  assert_contains "$d/out.log" "Parando na primeira fase que falhou" "politica default = parar"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "sem alterar nenhum arquivo" "causa do ciclo cita a sessao vazia"
fi

# ---------------------------------------------------------------------------
# 4. Verificador INCOMPLETE 1x -> ciclo -> DONE -> commit
# ---------------------------------------------------------------------------
if case_enabled verify-incomplete; then
  header "4. verificador INCOMPLETE uma vez -> ciclo -> DONE"
  d=$(new_case verify-incomplete)
  rc=$(run_ralph "$d" verify-incomplete-once --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "1 commit por fase"
  assert_contains "$d/out.log" "Gate 3 vermelho" "gate 3 reportado vermelho"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "TASK 1: INCOMPLETE" "prompt de correcao carrega as tasks incompletas verbatim"
  test -f "$d/repo/.phases/logs/phase-01.verify-1.log" && ok "log do verificador por ciclo" || bad "log do verificador por ciclo"
fi

# ---------------------------------------------------------------------------
# 5. Limite com epoch -> espera -> re-executa a MESMA fase sem consumir ciclo
# ---------------------------------------------------------------------------
if case_enabled limit-epoch; then
  header "5. limite com epoch -> espera -> mesma fase"
  d=$(new_case limit-epoch)
  # --max-cycles 1: se a espera consumisse um ciclo, a fase falharia
  rc=$(run_ralph "$d" limit-epoch --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (limite nao consome ciclo)"
  assert_eq 3 "$(commits "$d")" "fases commitadas apos a espera"
  assert_contains "$d/out.log" "Limite de uso atingido" "limite detectado"
  assert_contains "$d/out.log" "Reset previsto para" "epoch de reset extraido do log"
fi

# ---------------------------------------------------------------------------
# 6. Limite generico sem epoch -> fallback wait
# ---------------------------------------------------------------------------
if case_enabled limit-generic; then
  header "6. limite generico sem epoch -> fallback"
  d=$(new_case limit-generic)
  rc=$(run_ralph "$d" limit-generic --engine codex --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "Sem horario de reset no output" "usou o fallback de espera"
  assert_eq 3 "$(commits "$d")" "fases commitadas apos a espera"
fi

# ---------------------------------------------------------------------------
# 7. "429 Too Many Requests" no MEIO do log -> NAO dispara espera (regressao)
# ---------------------------------------------------------------------------
if case_enabled false-429; then
  header "7. 429 no meio do log nao dispara espera"
  d=$(new_case false-429)
  start=$(date +%s)
  rc=$(run_ralph "$d" false-429 --engine codex --test-cmd "$d/test.sh" --max-cycles 1)
  elapsed=$(($(date +%s) - start))
  assert_eq 0 "$rc" "exit 0"
  assert_not_contains "$d/out.log" "Limite de uso atingido" "nao interpretou 429 de teste como limite"
  assert_contains "$d/repo/.phases/logs/phase-01.cycle-1.log" "429 Too Many Requests" "o 429 realmente estava no log"
  [ "$elapsed" -lt 5 ] && ok "sem espera (${elapsed}s)" || bad "sem espera (${elapsed}s)"
fi

# ---------------------------------------------------------------------------
# 8. Segunda execucao com mesmo input -> fases feitas puladas (resume vivo)
# ---------------------------------------------------------------------------
if case_enabled resume; then
  header "8. resume: segunda execucao pula fases feitas"
  d=$(new_case resume)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "primeira execucao verde"
  before=$(commits "$d")
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "segunda execucao verde"
  assert_eq "$before" "$(commits "$d")" "nenhum commit novo"
  assert_contains "$d/out.log" "Progresso anterior preservado" "progresso preservado (input inalterado)"
  assert_contains "$d/out.log" "(ja completada)" "fases puladas"
fi

# ---------------------------------------------------------------------------
# 9. Input mutado entre execucoes -> progresso invalidado com aviso
# ---------------------------------------------------------------------------
if case_enabled resume-invalidated; then
  header "9. input mutado -> progresso invalidado"
  d=$(new_case resume-invalidated)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "primeira execucao verde"
  before=$(commits "$d")
  (
    cd "$d/repo" || exit 1
    printf '\n## Phase 3: Extra\n\n- [ ] **Task:** cria o arquivo D\n  - **Acceptance criteria:**\n    - o arquivo existe\n' >> .spec/init/project-phases.md
    git add -A && git commit -q -m "chore: nova fase"
  )
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "segunda execucao verde"
  assert_contains "$d/out.log" "progresso zerado" "progresso invalidado com aviso"
  assert_eq $((before + 4)) "$(commits "$d")" "3 fases re-executadas + commit da mutacao"
fi

# ---------------------------------------------------------------------------
# 10. Arvore suja no preflight -> abort antes de qualquer sessao
# ---------------------------------------------------------------------------
if case_enabled dirty-tree; then
  header "10. arvore suja -> abort no preflight"
  d=$(new_case dirty-tree)
  echo "trabalho nao commitado" > "$d/repo/rascunho.txt"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "Arvore de trabalho suja" "abortou com instrucao"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao de engine iniciada" || ok "nenhuma sessao de engine iniciada"
fi

# ---------------------------------------------------------------------------
# 11. Contrato de formato do input -> abort antes de gastar token
# ---------------------------------------------------------------------------
if case_enabled bad-format; then
  header "11. heading de fase torto -> abort no preflight"
  d=$(new_case bad-format)
  (
    cd "$d/repo" || exit 1
    sed -i 's/^## Phase 2: Feature$/## Phase Two — Feature/' .spec/init/project-phases.md
    git add -A && git commit -q -m "chore: heading torto"
  )
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  # "## Phase Two" nao casa com '^## Phase [0-9]+: ' -> heading malformado
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "Contrato de formato violado" "abortou por formato invalido"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao de engine iniciada" || ok "nenhuma sessao de engine iniciada"
fi

# ---------------------------------------------------------------------------
# 12. Ciclo de correcao que nao escreve nada, mas o codigo do ciclo anterior
#     esta completo e verde -> a fase passa (o verificador manda, nao o diff)
# ---------------------------------------------------------------------------
if case_enabled stall-after-red; then
  header "12. ciclo sem escrita + codigo completo -> gate 3 decide, fase passa"
  d=$(new_case stall-after-red)
  rc=$(run_ralph "$d" stall-after-red --engine claude --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 0 "$rc" "exit 0"
  # o mock so escreve na 1a sessao: fase 1 commita apos o ciclo 2; fase 2 cai
  # no caminho "ja implementada" (o verificador ve o codigo e aprova)
  assert_eq 2 "$(commits "$d")" "1 commit (fase 1); fase 2 nao tinha o que commitar"
  assert_contains "$d/out.log" "Gate 2 vermelho" "o ciclo comecou por um gate 2 vermelho"
  assert_contains "$d/out.log" "a sessao nao escreveu nada" "gate 1 sinalizou a sessao vazia do ciclo 2"
  assert_contains "$d/out.log" "feat(phase-1)" "fase 1 commitada apos o ciclo de correcao"
fi

# ---------------------------------------------------------------------------
# 17. Fase JA implementada em HEAD (run anterior commitada) -> reconhecida
#     sem commit, sem falhar. Regressao do bug real: o engine nao escreve
#     porque nao ha o que escrever, e o gate 1 reprovava isso.
# ---------------------------------------------------------------------------
if case_enabled already-done; then
  header "17. fase ja implementada em HEAD -> reconhecida sem commit"
  d=$(new_case already-done)
  # simula a run anterior: codigo implementado e commitado a mao, progress vazio
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho da run anterior"
  before=$(commits "$d")

  rc=$(run_ralph "$d" already-done --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (nao reprova fase ja implementada)"
  assert_contains "$d/out.log" "JA IMPLEMENTADA" "reconheceu a fase como feita"
  assert_eq "$before" "$(commits "$d")" "nenhum commit criado (nada a commitar)"
  assert_contains "$d/repo/.phases/.progress" "phase-01.md" "progresso registra a fase"
  assert_contains "$d/repo/.phases/.progress" "phase-02.md" "progresso registra a fase seguinte"
fi

# ---------------------------------------------------------------------------
# 18. Fase falhou -> avisa que o trabalho parcial ficou na arvore
# ---------------------------------------------------------------------------
if case_enabled dirty-after-fail; then
  header "18. fase falhou com trabalho na arvore -> instrui o dev"
  d=$(new_case dirty-after-fail)
  # verify-incomplete-once com 1 ciclo: escreve, testes verdes, verificador reprova
  rc=$(run_ralph "$d" verify-incomplete-once --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 1 "$rc" "exit 1"
  assert_eq 1 "$(commits "$d")" "nenhum commit"
  assert_contains "$d/out.log" "trabalho parcial desta fase ficou na arvore" "avisou sobre a arvore suja"
  assert_contains "$d/out.log" "git clean -fd" "deu a saida de descarte"
fi

# ---------------------------------------------------------------------------
# 19. --no-verify desliga o gate 3 mesmo no caminho suspeito (sessao sem
#     escrita). Escolha explicita do dev: o ralph confia no gate 2 sozinho.
# ---------------------------------------------------------------------------
if case_enabled no-verify; then
  header "19. --no-verify desliga o gate 3 ate no caminho suspeito"
  d=$(new_case no-verify)
  rc=$(run_ralph "$d" empty-diff --engine claude --test-cmd "$d/test.sh" --max-cycles 1 --no-verify)
  assert_eq 0 "$rc" "exit 0 (gate 2 verde decide sozinho)"
  assert_contains "$d/out.log" "Gate 3 pulado (--no-verify)" "skip explicito logado"
  assert_contains "$d/out.log" "Gate 2 verde contra o codigo em HEAD" "mensagem nao menciona gate 3 (nao rodou)"
  test -f "$d/state/verify_calls" && bad "nenhuma sessao verificadora gasta" || ok "nenhuma sessao verificadora gasta"
fi

# ---------------------------------------------------------------------------
# 20. RALPH_VERIFY=auto (opt-in): caminho feliz (sessao escreveu + suite verde)
#     pula o gate 3; a fase ainda commita.
# ---------------------------------------------------------------------------
if case_enabled verify-auto; then
  header "20. RALPH_VERIFY=auto pula o gate 3 no caminho feliz"
  d=$(new_case verify-auto)
  rc=$(CASE_VERIFY=auto run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "fases commitadas"
  assert_contains "$d/out.log" "Gate 3 pulado: a sessao escreveu codigo" "skip logado com a causa"
  test -f "$d/state/verify_calls" && bad "nenhuma sessao verificadora gasta" || ok "nenhuma sessao verificadora gasta"
fi

# ---------------------------------------------------------------------------
# 21. Verificador roda com modelo barato: sonnet por default no claude,
#     RALPH_VERIFY_MODEL sobrepoe.
# ---------------------------------------------------------------------------
if case_enabled verify-model; then
  header "21. verificador usa modelo barato (sonnet default, env sobrepoe)"
  d=$(new_case verify-model)
  # fase ja implementada em HEAD: sessao nao escreve -> gate 3 roda em auto
  mkdir -p "$d/repo/src"
  echo "impl previo" > "$d/repo/src/impl-1.txt"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "feat: trabalho previo"
  rc=$(run_ralph "$d" already-done --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0"
  assert_eq "sonnet" "$(cat "$d/state/verify_model" 2>/dev/null)" "verify chamado com --model sonnet"
  assert_contains "$d/out.log" "modelo: sonnet" "log do gate 3 informa o modelo"

  d2=$(new_case verify-model-override)
  mkdir -p "$d2/repo/src"
  echo "impl previo" > "$d2/repo/src/impl-1.txt"
  git -C "$d2/repo" add -A && git -C "$d2/repo" commit -q -m "feat: trabalho previo"
  rc=$(CASE_VERIFY_MODEL=haiku run_ralph "$d2" already-done --engine claude --test-cmd "$d2/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (override)"
  assert_eq "haiku" "$(cat "$d2/state/verify_model" 2>/dev/null)" "RALPH_VERIFY_MODEL sobrepoe o default"
fi

# ---------------------------------------------------------------------------
# 13. Laravel Sail com containers de pe -> gate 2 usa `vendor/bin/sail test`
#     (e NAO `composer test`, que rodaria no host sem PHP nem banco)
# ---------------------------------------------------------------------------
if case_enabled sail-up; then
  header "13. Laravel Sail up -> gate 2 roda sail test"
  d=$(new_case sail-up)
  make_sail_fixture "$d/repo" up
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: sail"
  rc=$(run_ralph "$d" ok --engine claude)   # sem --test-cmd: exercita a deteccao
  assert_eq 0 "$rc" "exit 0"
  assert_contains "$d/out.log" "comando de teste (detectado): vendor/bin/sail test" "detectou sail test"
  assert_not_contains "$d/out.log" "composer test" "composer test nao foi escolhido"
  assert_contains "$d/out.log" "Sail: containers de pe" "checou containers no preflight"
  # base = 2 commits (fixture + chore: sail) + 2 fases
  assert_eq 4 "$(commits "$d")" "fases commitadas (gate 2 rodou de verdade)"
  assert_eq 2 "$(cat "$d/state/test_calls")" "a suite rodou 1x por fase, via sail"
  # o agente precisa saber qual runner usar, senao roda php artisan test no host
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "vendor/bin/sail test" "prompt informa o comando de teste"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "Nunca rode essas ferramentas no host" "prompt avisa sobre o container"
fi

# ---------------------------------------------------------------------------
# 14. Sail com containers parados -> abort no preflight, zero tokens
# ---------------------------------------------------------------------------
if case_enabled sail-down; then
  header "14. Laravel Sail down -> abort no preflight"
  d=$(new_case sail-down)
  make_sail_fixture "$d/repo" down
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: sail"
  rc=$(run_ralph "$d" ok --engine claude)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "containers nao estao de pe" "abortou com a causa"
  assert_contains "$d/out.log" "vendor/bin/sail up -d" "instruiu como subir o ambiente"
  assert_eq 2 "$(commits "$d")" "nenhum commit de fase"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao de engine iniciada" || ok "nenhuma sessao de engine iniciada"
fi

# ---------------------------------------------------------------------------
# 15. --test-cmd sobrepoe a deteccao de Sail
# ---------------------------------------------------------------------------
if case_enabled sail-override; then
  header "15. --test-cmd sobrepoe a deteccao de Sail"
  d=$(new_case sail-override)
  make_sail_fixture "$d/repo" down   # containers parados, mas o cmd nao usa sail
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: sail"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0 (nao checa containers para cmd sem sail)"
  assert_contains "$d/out.log" "comando de teste (--test-cmd)" "override respeitado"
  assert_eq 4 "$(commits "$d")" "fases commitadas"
fi

# ---------------------------------------------------------------------------
# 16. Laravel sem Sail -> composer test (regressao: nao vira sail test)
# ---------------------------------------------------------------------------
if case_enabled laravel-no-sail; then
  header "16. Laravel sem Sail -> composer test"
  d=$(new_case laravel-no-sail)
  touch "$d/repo/artisan"
  printf '{ "scripts": { "test": "phpunit" } }\n' > "$d/repo/composer.json"
  git -C "$d/repo" add -A && git -C "$d/repo" commit -q -m "chore: laravel"
  # nao roda ate o fim: so precisamos do preflight resolvendo o comando
  run_ralph "$d" empty-diff --engine claude --max-cycles 1 > /dev/null
  assert_contains "$d/out.log" "comando de teste (detectado): composer test" "sem sail -> composer test"
  assert_not_contains "$d/out.log" "Sail" "nao mencionou Sail"
fi

# ---------------------------------------------------------------------------
# 22. Estado observavel publicado: fases E tasks, com os titulos reais
# ---------------------------------------------------------------------------
if case_enabled state-published; then
  header "22. estado publicado em .phases/state/run.tsv"
  d=$(new_case state-published)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  s="$d/repo/.phases/state/run.tsv"
  test -f "$s" && ok "run.tsv criado" || bad "run.tsv criado"
  assert_contains "$s" "$(printf 'META\tstatus\tfinished')" "status final do run"
  assert_contains "$s" "$(printf 'META\tengine\tclaude')" "engine no estado"
  assert_contains "$s" "$(printf 'PHASE\t1\tdone')" "fase 1 concluida"
  assert_contains "$s" "$(printf 'PHASE\t2\tdone')" "fase 2 concluida"
  # o titulo da task vem do item `- [ ]`, sem o ruido de markdown
  assert_contains "$s" "$(printf 'TASK\t1\t1\tdone\tcria o arquivo A')" "task 1 da fase 1 com titulo limpo"
  assert_contains "$s" "$(printf 'TASK\t1\t2\tdone\tcria o arquivo B')" "task 2 da fase 1"
  assert_contains "$s" "$(printf 'TASK\t2\t1\tdone\tcria o arquivo C')" "task da fase 2"
  assert_not_contains "$s" '**Task:**' "markdown removido do titulo"
fi

# ---------------------------------------------------------------------------
# 23. Watcher do stream traduz a lista de tarefas do agente (teste de unidade)
#     E o mecanismo que da progresso por task: sem ele o painel so sabe
#     "fase em execucao".
# ---------------------------------------------------------------------------
if case_enabled stream-watch; then
  header "23. watcher traduz TaskCreate/TaskUpdate do stream em estado por task"
  d="$TMP/stream-watch"
  mkdir -p "$d"

  # Stream com 3 tarefas: a 1a concluida, a 2a em andamento, a 3a intocada.
  cat > "$d/stream.jsonl" <<'STREAM'
{"type":"system","subtype":"init","session_id":"x"}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"alfa"}}]}}
{"type":"user","tool_use_result":{"task":{"id":"1","subject":"alfa"}}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"beta"}}]}}
{"type":"user","tool_use_result":{"task":{"id":"2","subject":"beta"}}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"gama"}}]}}
{"type":"user","tool_use_result":{"task":{"id":"3","subject":"gama"}}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"completed"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"2","status":"in_progress"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"npm test","description":"rodando a suite"}}]}}
{"type":"result","subtype":"success","is_error":false}
STREAM

  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    stream_watch "$d/live.tsv" 7 1 < "$d/stream.jsonl" > /dev/null
  )

  assert_contains "$d/live.tsv" "$(printf 'PHASE\t7')" "live.tsv aponta a fase corrente"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t1\tdone')" "task 1 concluida"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t2\trunning')" "task 2 em execucao"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t3\tpending')" "task 3 ainda pendente"
  assert_contains "$d/live.tsv" "rodando a suite" "atividade corrente vem do tool_use"
fi

# ---------------------------------------------------------------------------
# 24. Veredito do gate 3 sobrepoe o que a sessao achou que fez: a task que o
#     verificador reprovou fica INCOMPLETE no estado, nao "concluida".
# ---------------------------------------------------------------------------
if case_enabled state-verify-truth; then
  header "24. gate 3 corrige o status por task no estado"
  d=$(new_case state-verify-truth)
  rc=$(run_ralph "$d" verify-incomplete-once --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 1 "$rc" "exit 1 (fase reprovada pelo gate 3)"
  s="$d/repo/.phases/state/run.tsv"
  assert_contains "$s" "$(printf 'TASK\t1\t1\tincomplete')" "task reprovada pelo verificador"
  assert_contains "$s" "$(printf 'TASK\t1\t2\tdone')" "task aprovada pelo verificador"
  assert_contains "$s" "$(printf 'PHASE\t1\tfailed')" "fase marcada como falha"
  assert_contains "$s" "$(printf 'META\tstatus\tfailed')" "run marcado como falho"
fi

# ---------------------------------------------------------------------------
# 25. ralph-watch.sh --once renderiza o estado de um run real
# ---------------------------------------------------------------------------
if case_enabled watch-render; then
  header "25. ralph-watch.sh --once renderiza o painel"
  d=$(new_case watch-render)
  run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh" > /dev/null
  RALPH_WATCH_COLS=110 "$ROOT/scripts/ralph-watch.sh" --once --no-color "$d/repo" > "$d/panel.txt" 2>&1
  assert_eq 0 "$?" "renderizou sem erro"
  assert_contains "$d/panel.txt" "RALPH" "cabecalho"
  assert_contains "$d/panel.txt" "Foundation" "titulo da fase 1"
  assert_contains "$d/panel.txt" "cria o arquivo A" "titulo da task"
  assert_contains "$d/panel.txt" "Concluída" "status por linha"
  assert_contains "$d/panel.txt" "G0" "coluna de gates"

  # sem estado nenhum -> erro claro, nao stack trace
  mkdir -p "$TMP/empty-repo"
  "$ROOT/scripts/ralph-watch.sh" --once --no-color "$TMP/empty-repo" > "$d/empty.txt" 2>&1
  rc=$?
  assert_eq 1 "$rc" "sai 1 sem estado"
  assert_contains "$d/empty.txt" "Nenhum estado" "mensagem de estado ausente"
fi

# ---------------------------------------------------------------------------
# 26. --dashboard sem o ralph-watch.sh ao lado -> degrada com aviso, nao morre
#     (o ralph.sh continua sendo copiavel sozinho para outro repo)
# ---------------------------------------------------------------------------
if case_enabled dashboard-degrade; then
  header "26. --dashboard sem ralph-watch.sh -> aviso e segue"
  d=$(new_case dashboard-degrade)
  cp "$RALPH" "$d/ralph-solo.sh"
  rc=$(RALPH="$d/ralph-solo.sh" run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh" --dashboard)
  assert_eq 0 "$rc" "exit 0 (run completo mesmo sem o painel)"
  assert_contains "$d/out.log" "nao existe" "avisou que o painel nao esta disponivel"
  assert_contains "$d/out.log" "estado continua publicado" "apontou o caminho alternativo"
  assert_eq 3 "$(commits "$d")" "fases commitadas normalmente"
fi

# ---------------------------------------------------------------------------
# 27. O requisito central: DURANTE a fase, com a sessao ainda aberta, a task 1
#     aparece concluida, a task 2 em execucao e a FASE em execucao. Sem isto o
#     progresso so apareceria de uma vez, no fim da fase.
# ---------------------------------------------------------------------------
if case_enabled live-progress; then
  header "27. progresso por task visivel com a fase ainda em execucao"
  d=$(new_case live-progress)

  (
    cd "$d/repo" || exit 1
    env -u RALPH_TEST_CMD -u RALPH_MAX_CYCLES \
    PATH="$d/bin:$PATH" MOCK_STATE="$d/state" MOCK_SCENARIO=stream-slow \
    MOCK_TEST_CMD="$d/test.sh" MOCK_SLOW_SECS=6 RALPH_VERIFY=off \
      bash "$RALPH" --engine claude --test-cmd "$d/test.sh" > "$d/out.log" 2>&1
  ) &
  ralph_pid=$!

  # Espera o mock anunciar que esta no meio da fase, entao fotografa o estado.
  snap=""
  for _ in $(seq 1 100); do
    if [ -f "$d/state/slow_midpoint" ]; then
      sleep 0.5
      snap=$(cat "$d/repo/.phases/state/live.tsv" 2>/dev/null)
      break
    fi
    sleep 0.2
  done

  phase_snap=$(grep -E '^PHASE[[:space:]]+1[[:space:]]' "$d/repo/.phases/state/run.tsv" 2>/dev/null || true)
  panel=$(RALPH_WATCH_COLS=110 "$ROOT/scripts/ralph-watch.sh" --once --no-color "$d/repo" 2>&1 || true)

  wait "$ralph_pid" 2>/dev/null
  ralph_rc=$?

  printf '%s\n' "$snap" > "$d/snap.tsv"
  printf '%s\n' "$panel" > "$d/panel-live.txt"

  assert_contains "$d/snap.tsv" "$(printf 'LIVE\t1\tdone')" "no meio da fase: task 1 ja concluida"
  assert_contains "$d/snap.tsv" "$(printf 'LIVE\t2\trunning')" "no meio da fase: task 2 em execucao"
  case "$phase_snap" in
    *running*) ok "no meio da fase: a fase segue em execucao" ;;
    *)         bad "no meio da fase: a fase segue em execucao (veio '$phase_snap')" ;;
  esac
  # o painel renderizado no mesmo instante mostra os tres estados juntos
  assert_contains "$d/panel-live.txt" "Em execução" "painel mostra algo em execucao"
  assert_contains "$d/panel-live.txt" "Concluída" "painel mostra a task ja concluida"
  assert_eq 0 "$ralph_rc" "o run terminou verde depois disso"
fi

# ---------------------------------------------------------------------------
# 28. REGRESSAO: ferramenta que falha DENTRO da sessao nao pode reprovar o
#     gate 0. Com stream-json o log carrega a conversa inteira, e um
#     tool_result de comando que retornou != 0 traz "is_error":true — varrer o
#     log todo reprovava a fase por causa de um grep sem match.
# ---------------------------------------------------------------------------
if case_enabled gate0-tool-error; then
  header "28. tool_result com is_error nao reprova o gate 0"
  d=$(new_case gate0-tool-error)
  rc=$(run_ralph "$d" tool-error --engine claude --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (o engine terminou bem)"
  assert_not_contains "$d/out.log" "Gate 0 vermelho" "gate 0 nao reprovou"
  assert_eq 3 "$(commits "$d")" "fases commitadas"
  # o log realmente continha o is_error da ferramenta
  assert_contains "$d/repo/.phases/logs/phase-01.cycle-1.log" '"is_error":true' "o tool_result com erro estava no log"
fi

# ---------------------------------------------------------------------------
# 29. Comando de teste inexistente -> abort no preflight, zero tokens.
#     Caso real: RALPH_TEST_CMD com sail exportado no shell do dev vence a
#     deteccao em QUALQUER projeto; sem este check, todo gate 2 falhava e
#     queimava os 3 ciclos de cada fase.
# ---------------------------------------------------------------------------
if case_enabled test-cmd-missing; then
  header "29. comando de teste inexistente -> abort no preflight"
  d=$(new_case test-cmd-missing)
  rc=$(RALPH_TEST_CMD="vendor/bin/sail composer test:parallel" \
       run_ralph_env "$d" ok --engine claude)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "nao executavel" "abortou com a causa"
  assert_contains "$d/out.log" "RALPH_TEST_CMD" "identificou a origem do comando"
  assert_contains "$d/out.log" "env -u RALPH_TEST_CMD" "deu a saida"
  assert_eq 1 "$(commits "$d")" "nenhum commit de fase"
  test -f "$d/state/impl_calls" && bad "nenhuma sessao de engine iniciada" || ok "nenhuma sessao de engine iniciada"
fi

# ---------------------------------------------------------------------------
# 30. Modelo que NAO usa a lista de tarefas: o painel ainda mostra progresso,
#     inferido dos arquivos que o agente escreve. Sem a reserva, uma fase
#     inteira ficava com todas as tasks "pendentes".
# ---------------------------------------------------------------------------
if case_enabled task-fallback; then
  header "30. progresso inferido quando o agente nao usa a lista de tarefas"
  d="$TMP/task-fallback"
  mkdir -p "$d/.phases"

  cat > "$d/.phases/phase-07.md" <<'PH'
## Phase 7: Exemplo

- [ ] **Task:** criar `src/Money.php` com a classe Money
- [ ] **Task:** criar `tests/MoneyTest.php` cobrindo Money
- [ ] **Task:** atualizar o README
PH

  # Stream sem NENHUM TaskCreate/TaskUpdate — so escrita de arquivos.
  cat > "$d/stream.jsonl" <<'STREAM'
{"type":"system","subtype":"init","session_id":"x"}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/src/Money.php","content":"..."}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/tests/MoneyTest.php","content":"..."}}]}}
{"type":"result","subtype":"success","is_error":false}
STREAM

  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    PHASES_DIR="$d/.phases"
    stream_watch "$d/live.tsv" 7 1 phase-07.md < "$d/stream.jsonl" > /dev/null
  )

  assert_contains "$d/live.tsv" "$(printf 'LIVE\t1\tdone')" "task 1 dada por concluida ao passar para a seguinte"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t2\trunning')" "task 2 em execucao (arquivo sendo escrito)"
  assert_not_contains "$d/live.tsv" "$(printf 'LIVE\t3\t')" "task 3 intocada continua fora do estado"

  # E quando o agente USA a lista, ela manda: a inferencia e descartada.
  cat > "$d/stream2.jsonl" <<'STREAM'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/src/Money.php","content":"..."}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskCreate","input":{"subject":"criar Money"}}]}}
{"type":"user","tool_use_result":{"task":{"id":"1","subject":"criar Money"}}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"TaskUpdate","input":{"taskId":"1","status":"in_progress"}}]}}
{"type":"result","subtype":"success","is_error":false}
STREAM

  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    PHASES_DIR="$d/.phases"
    stream_watch "$d/live2.tsv" 7 1 phase-07.md < "$d/stream2.jsonl" > /dev/null
  )
  assert_contains "$d/live2.tsv" "$(printf 'LIVE\t1\trunning')" "a lista do agente sobrepoe a inferencia"
fi

# ---------------------------------------------------------------------------
# 31. REGRESSAO: task do MEIO que nao cita arquivo nenhum. Caso real — "adicionar
#     as operacoes plus/minus/times a App\Money" acontece dentro do arquivo da
#     task anterior. Ela nao pode ficar pendente ate o fim da fase e depois
#     saltar direto para concluida, como se nunca tivesse rodado.
# ---------------------------------------------------------------------------
if case_enabled task-fallback-middle; then
  header "31. task do meio sem arquivo proprio nao fica para tras"
  d="$TMP/task-fallback-middle"
  mkdir -p "$d/.phases"

  cat > "$d/.phases/phase-09.md" <<'PH'
## Phase 9: Money

- [ ] **Task:** criar `src/Money.php` com a classe `App\Money`
- [ ] **Task:** adicionar as operações `plus`, `minus` e `times` a `App\Money`
- [ ] **Task:** criar `tests/MoneyTest.php` cobrindo `App\Money`
PH

  # O agente escreveu 2 arquivos para 3 tasks — exatamente o run real.
  cat > "$d/stream.jsonl" <<'STREAM'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/src/Money.php","content":"..."}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/tests/MoneyTest.php","content":"..."}}]}}
{"type":"result","subtype":"success","is_error":false}
STREAM

  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    PHASES_DIR="$d/.phases"
    stream_watch "$d/live.tsv" 9 1 phase-09.md < "$d/stream.jsonl" > /dev/null
  )

  assert_contains "$d/live.tsv" "$(printf 'LIVE\t1\tdone')" "task 1 concluida"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t2\tdone')" "task 2 (sem arquivo proprio) NAO ficou pendente"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t3\trunning')" "task 3 em execucao"
fi

# ---------------------------------------------------------------------------
# 32. A barra de tasks mede o run inteiro, nao so a fase corrente.
# ---------------------------------------------------------------------------
if case_enabled watch-task-total; then
  header "32. barra de tasks conta todas as fases"
  d=$(new_case watch-task-total)
  run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh" > /dev/null
  # fixture: fase 1 com 2 tasks + fase 2 com 1 task = 3 no total
  RALPH_WATCH_COLS=110 "$ROOT/scripts/ralph-watch.sh" --once --no-color "$d/repo" > "$d/panel.txt" 2>&1
  assert_contains "$d/panel.txt" "Tasks  3/3" "total soma as tasks de todas as fases"
  assert_contains "$d/panel.txt" "Fases  2/2" "total de fases"
fi

# ---------------------------------------------------------------------------
# 33. Plano grande: o painel cabe na altura do terminal, o topo NAO some e a
#     janela da tabela segue a fase corrente.
#     Estado sintetico: o painel e um leitor puro, entao basta escrever o TSV.
# ---------------------------------------------------------------------------
if case_enabled watch-scroll; then
  header "33. janela rolante mantem o cabecalho e segue a fase corrente"
  d="$TMP/watch-scroll"
  mkdir -p "$d/repo/.phases/state"
  {
    printf 'META\tproject\tbig\n'
    printf 'META\tengine\tclaude\n'
    printf 'META\tstatus\trunning\n'
    printf 'META\tstarted\t%s\n' "$(date +%s)"
    printf 'META\trun\ttest-run\n'
    printf 'META\tpid\t1\n'
    printf 'META\tphase_cur\t8\n'
    for p in $(seq 1 12); do
      st=pending; gates="pending pending pending pending"
      [ "$p" -lt 8 ] && { st=done; gates="pass pass pass pass"; }
      [ "$p" -eq 8 ] && { st=running; gates="pass pass run pending"; }
      printf 'PHASE\t%s\t%s\t1\t%s\tFase numero %s\n' "$p" "$st" "$gates" "$p"
      for t in $(seq 1 4); do
        tst=pending
        [ "$p" -lt 8 ] && tst=done
        printf 'TASK\t%s\t%s\t%s\tTask %s da fase %s\n' "$p" "$t" "$tst" "$t" "$p"
      done
    done
  } > "$d/repo/.phases/state/run.tsv"

  RALPH_WATCH_COLS=110 RALPH_WATCH_LINES=30 \
    "$ROOT/scripts/ralph-watch.sh" --once --no-color "$d/repo" > "$d/panel.txt" 2>&1

  lines=$(wc -l < "$d/panel.txt")
  if [ "$lines" -le 30 ]; then ok "painel cabe em 30 linhas ($lines)"
  else bad "painel estourou a altura ($lines linhas para 30)"; fi

  assert_contains "$d/panel.txt" "RALPH" "cabecalho continua visivel"
  assert_contains "$d/panel.txt" "Fases  7/12" "barra de progresso continua visivel"
  assert_contains "$d/panel.txt" "Fase numero 8" "fase corrente dentro da janela"
  assert_contains "$d/panel.txt" "acima" "rodape indica o que ficou fora"
  assert_not_contains "$d/panel.txt" "Fase numero 1 " "fase distante ficou fora da janela"

  # sem altura fixada, --once segue sendo dump completo (contrato dos scripts)
  RALPH_WATCH_COLS=110 "$ROOT/scripts/ralph-watch.sh" --once --no-color "$d/repo" > "$d/full.txt" 2>&1
  assert_contains "$d/full.txt" "Fase numero 1 " "dump completo mantem a primeira fase"
  assert_contains "$d/full.txt" "Fase numero 12" "dump completo mantem a ultima fase"

  # plano curto: sem corte, sem rodape de rolagem
  RALPH_WATCH_COLS=110 RALPH_WATCH_LINES=80 \
    "$ROOT/scripts/ralph-watch.sh" --once --no-color "$d/repo" > "$d/tall.txt" 2>&1
  assert_contains "$d/tall.txt" "Fase numero 1 " "terminal alto mostra tudo"
  assert_not_contains "$d/tall.txt" "acima ·" "sem rodape de rolagem quando tudo cabe"
fi

# ---------------------------------------------------------------------------
# 34. A linha em execucao fica realcada de ponta a ponta.
#     \033[0m zera tambem o fundo: sem reinjetar o realce depois de cada reset,
#     o destaque pintava so o primeiro separador e sumia na pratica.
# ---------------------------------------------------------------------------
if case_enabled watch-hilite; then
  header "34. realce da linha em execucao cobre a linha inteira"
  d="$TMP/watch-hilite"
  mkdir -p "$d/repo/.phases/state"
  {
    printf 'META\tproject\thl\n'
    printf 'META\tstatus\trunning\n'
    printf 'META\tstarted\t%s\n' "$(date +%s)"
    printf 'META\tphase_cur\t2\n'
    printf 'PHASE\t1\tdone\t1\tpass pass pass pass\tFase pronta\n'
    printf 'TASK\t1\t1\tdone\tTask pronta\n'
    printf 'PHASE\t2\trunning\t1\tpass pass run pending\tFase viva\n'
    printf 'TASK\t2\t1\tdone\tTask pronta da fase viva\n'
    printf 'TASK\t2\t2\trunning\tTask em execucao agora\n'
    printf 'PHASE\t3\tpending\t0\tpending pending pending pending\tFase futura\n'
  } > "$d/repo/.phases/state/run.tsv"

  RALPH_WATCH_COLS=110 "$ROOT/scripts/ralph-watch.sh" --once --color "$d/repo" > "$d/color.txt" 2>&1

  # Cada reset dentro da linha e seguido de um novo realce; o unico reset sem
  # realce depois e o do fim da linha. Logo: #realces == #resets.
  # tail -1: "Fase viva" tambem aparece no painel TRABALHO ATUAL, acima da
  # tabela — a linha que interessa e a ultima.
  hl_balanced() { # <trecho da linha> -> "resets realces"
    grep -a "$1" "$d/color.txt" | tail -1 \
      | awk 'BEGIN{esc=sprintf("%c",27)}
             { r=gsub(esc"\\[0m",""); h=gsub(esc"\\[48;5;53m",""); print r" "h }'
  }

  assert_eq "$(echo "$(hl_balanced 'Fase viva')" | cut -d' ' -f1)" \
            "$(echo "$(hl_balanced 'Fase viva')" | cut -d' ' -f2)" \
            "fase em execucao: realce reaplicado apos cada reset"
  assert_eq "$(echo "$(hl_balanced 'Task em execucao agora')" | cut -d' ' -f1)" \
            "$(echo "$(hl_balanced 'Task em execucao agora')" | cut -d' ' -f2)" \
            "task em execucao: realce reaplicado apos cada reset"

  # o realce nao vaza para as linhas paradas
  assert_eq "0" "$(echo "$(hl_balanced 'Fase futura')" | cut -d' ' -f2)" \
            "linha pendente sem realce"
  assert_eq "0" "$(echo "$(hl_balanced 'Task pronta da fase viva')" | cut -d' ' -f2)" \
            "task concluida sem realce"

  # mais de um caractere realcado: o bug antigo pintava so o separador inicial
  wide=$(grep -a "Task em execucao agora" "$d/color.txt" | tail -1 \
    | awk 'BEGIN{esc=sprintf("%c",27)} { print gsub(esc"\\[48;5;53m","") }')
  if [ "${wide:-0}" -ge 4 ]; then ok "realce atravessa as colunas da linha ($wide trechos)"
  else bad "realce cobriu poucos trechos da linha (${wide:-0})"; fi
fi

# ---------------------------------------------------------------------------
# 35. REGRESSAO (run real): sessao headless sem NENHUMA ferramenta de lista de
#     tarefas — o agente tenta carregar TaskCreate/TodoWrite com ToolSearch e
#     elas nao existem. O progresso tem que sair dos arquivos que a propria
#     task declara em "Arquivos:", senao a fase inteira fica "Pendente" e so
#     muda no gate 3.
# ---------------------------------------------------------------------------
if case_enabled live-declared-files; then
  header "35. progresso pelos arquivos declarados, sem lista de tarefas"
  d="$TMP/live-declared-files"
  mkdir -p "$d/.phases"

  cat > "$d/.phases/phase-02.md" <<'PH'
## Phase 2: Schema, model e escrita

Espelhar `app/Models/ProductFiscalSetting.php` e `app/Services/Catalog/SaveProductFiscalSettingsService.php`.

- [ ] T03 — Migração `service_fiscal_settings` (aditiva)
      Arquivos: `database/migrations/tenant/2026_08_15_120000_create_service_fiscal_settings_table.php`
      Mudança: `iss_rate` `decimal(5,2)` como em `services.iss_rate`
- [ ] T04 — Model `ServiceFiscalSetting`, factory e relação
      Arquivos: `app/Models/ServiceFiscalSetting.php`, `database/factories/ServiceFiscalSettingFactory.php`
      Mudança: espelha `app/Models/ProductFiscalSetting.php`
- [ ] T05 — `SaveServiceFiscalSettingsService`
      Arquivos: `app/Services/Catalog/SaveServiceFiscalSettingsService.php`
- [ ] T06 — Testes
      Arquivos: `tests/Feature/Catalog/ServiceFiscalSettingsTest.php`
PH

  # Stream do run real: ToolSearch nao acha lista de tarefas; so Read/Edit/Write.
  cat > "$d/stream.jsonl" <<'STREAM'
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"ToolSearch","input":{"query":"select:TaskCreate,TaskUpdate"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"ToolSearch","input":{"query":"select:TodoWrite"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/repo/app/Models/ProductFiscalSetting.php"}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/database/migrations/tenant/2026_08_15_120000_create_service_fiscal_settings_table.php","content":"..."}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/app/Models/ServiceFiscalSetting.php","content":"..."}}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/app/Services/Catalog/SaveServiceFiscalSettingsService.php","content":"..."}}]}}
STREAM

  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    PHASES_DIR="$d/.phases"
    stream_watch "$d/live.tsv" 2 1 phase-02.md < "$d/stream.jsonl" > /dev/null
  )

  assert_contains "$d/live.tsv" "$(printf 'LIVE\t1\tdone')" "task 1 (migração) concluida"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t2\tdone')" "task 2 (model) concluida"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t3\trunning')" "task 3 (service) em execucao"
  assert_not_contains "$d/live.tsv" "$(printf 'LIVE\t4\tdone')" "task 4 (testes) ainda nao concluida"

  # o Read do arquivo-espelho citado no preambulo nao pode empurrar o progresso
  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    PHASES_DIR="$d/.phases"
    head -3 "$d/stream.jsonl" | stream_watch "$d/early.tsv" 2 1 phase-02.md > /dev/null
  )
  assert_contains "$d/early.tsv" "$(printf 'LIVE\t1\trunning')" "antes da 1a escrita: task 1 em execucao"
  assert_not_contains "$d/early.tsv" "$(printf 'LIVE\t2\t')" "leitura de arquivo-espelho nao promove task"
fi

# ---------------------------------------------------------------------------
# 36. Protocolo textual: o agente anuncia a task em linhas RALPH-TASK. Nao
#     depende de ferramenta nenhuma, entao funciona em sessao headless — e tem
#     precedencia sobre o palpite baseado em arquivo.
# ---------------------------------------------------------------------------
if case_enabled live-markers; then
  header "36. marcadores RALPH-TASK comandam o progresso"
  d="$TMP/live-markers"
  mkdir -p "$d/.phases"

  cat > "$d/.phases/phase-03.md" <<'PH'
## Phase 3: API

- [ ] T01 — Endpoint de leitura
      Arquivos: `app/Http/Controllers/ReadController.php`
- [ ] T02 — Endpoint de escrita
      Arquivos: `app/Http/Controllers/WriteController.php`
- [ ] T03 — Testes de contrato
      Arquivos: `tests/Feature/ApiContractTest.php`
PH

  cat > "$d/stream.jsonl" <<'STREAM'
{"type":"assistant","message":{"content":[{"type":"text","text":"Vou começar.\n\nRALPH-TASK 1 START"}]}}
{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"/repo/app/Http/Controllers/ReadController.php","content":"..."}}]}}
{"type":"assistant","message":{"content":[{"type":"text","text":"RALPH-TASK 1 DONE"}]}}
{"type":"assistant","message":{"content":[{"type":"text","text":"RALPH-TASK 2 START"}]}}
STREAM

  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    PHASES_DIR="$d/.phases"
    stream_watch "$d/live.tsv" 3 1 phase-03.md < "$d/stream.jsonl" > /dev/null
  )

  assert_contains "$d/live.tsv" "$(printf 'LIVE\t1\tdone')" "task 1 fechada pelo marcador DONE"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t2\trunning')" "task 2 aberta pelo marcador START"
  assert_not_contains "$d/live.tsv" "$(printf 'LIVE\t3\t')" "task 3 intocada"

  # marcador de START pula tasks: as anteriores contam como feitas
  cat > "$d/jump.jsonl" <<'STREAM'
{"type":"assistant","message":{"content":[{"type":"text","text":"RALPH-TASK 3 START"}]}}
STREAM
  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    PHASES_DIR="$d/.phases"
    stream_watch "$d/jump.tsv" 3 1 phase-03.md < "$d/jump.jsonl" > /dev/null
  )
  assert_contains "$d/jump.tsv" "$(printf 'LIVE\t2\tdone')" "START da task 3 fecha as anteriores"
  assert_contains "$d/jump.tsv" "$(printf 'LIVE\t3\trunning')" "task 3 em execucao"

  # o texto do PROMPT usa <n> literal: nunca pode virar um marcador
  cat > "$d/prompt.jsonl" <<'STREAM'
{"type":"user","message":{"content":"    RALPH-TASK <n> START     antes de comecar o item n"}}
STREAM
  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    PHASES_DIR="$d/.phases"
    stream_watch "$d/prompt.tsv" 3 1 phase-03.md < "$d/prompt.jsonl" > /dev/null
  )
  assert_contains "$d/prompt.tsv" "$(printf 'LIVE\t1\trunning')" "eco do prompt nao move o progresso"
  assert_not_contains "$d/prompt.tsv" "$(printf 'LIVE\t2\t')" "eco do prompt nao cria tasks"
fi

# ---------------------------------------------------------------------------
# 37. REGRESSAO do desenho: o quadro nunca pode rolar a tela nem deixar pedaco
#     do quadro anterior por baixo do novo.
#
#     Os dois defeitos eram um mecanismo em cadeia. Primeiro o quadro estourava
#     a altura (o piso de 3 linhas de tabela mantinha 20 linhas de painel mesmo
#     numa tela de 12) e o terminal ROLAVA. Dali em diante o \033[H escrevia numa
#     tela deslocada, e como o \033[J so limpa do fim do quadro para baixo, as
#     tres linhas em branco do cabecalho e o "RALPH" — curto — nao apagavam o que
#     havia embaixo: o topo ficava com um "RALPHks 19/32", metade quadro novo e
#     metade quadro velho, ate alguem redimensionar a janela.
# ---------------------------------------------------------------------------
if case_enabled watch-frame; then
  header "37. o quadro respeita a altura da tela e limpa cada linha"
  WATCH="$ROOT/scripts/ralph-watch.sh"

  # -- unidade: clamp_lines nunca devolve mais linhas do que o teto ------------
  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY RALPH_WATCH_COLS=110
    # shellcheck disable=SC1090
    source "$WATCH" 2>/dev/null
    out=""
    clamp_lines out "$(printf 'a\nb\nc\nd\ne')" 3
    printf '%s' "$out" > "$TMP/clamp3.txt"
    clamp_lines out "$(printf 'a\nb')" 9
    printf '%s' "$out" > "$TMP/clamp9.txt"
  )
  n=$(wc -l < "$TMP/clamp3.txt")
  # 3 linhas sem \n final = 2 quebras: e o que ocupa exatamente 3 linhas da tela
  if [ "$n" -eq 2 ]; then ok "clamp_lines corta no teto de linhas"
  else bad "clamp_lines devolveu $n quebras, esperado 2"; fi
  assert_contains "$TMP/clamp3.txt" "c" "clamp_lines mantem as linhas de cima"
  assert_not_contains "$TMP/clamp3.txt" "d" "clamp_lines descarta o excedente"
  assert_contains "$TMP/clamp9.txt" "b" "clamp_lines nao mexe no que ja cabe"

  # -- integracao: painel real num terminal baixo -----------------------------
  # tmux e o unico jeito de ver a tela como o terminal a monta (rolagem inclusa).
  # Ausencia nao falha o check, mesma politica do shellcheck no check-shell.sh.
  if command -v tmux > /dev/null 2>&1; then
    d="$TMP/watch-frame"
    mkdir -p "$d/repo/.phases/state"
    {
      printf 'META\tproject\tframe\n'
      printf 'META\tengine\tclaude\n'
      printf 'META\tstatus\trunning\n'
      printf 'META\tstarted\t%s\n' "$(date +%s)"
      printf 'META\trun\tframe-run\n'
      printf 'META\tpid\t1\n'
      printf 'META\tphase_cur\t1\n'
      for p in $(seq 1 10); do
        printf 'PHASE\t%s\trunning\t1\tpass pass run pending\tFase numero %s\n' "$p" "$p"
        for t in $(seq 1 3); do
          printf 'TASK\t%s\t%s\tpending\tTask %s da fase %s\n' "$p" "$t" "$t" "$p"
        done
      done
    } > "$d/repo/.phases/state/run.tsv"

    # --embedded desenha na tela normal, sem tela alternativa: e o modo do
    # --dashboard e o unico onde o pane guarda o que foi realmente desenhado.
    tmux kill-session -t ralph-frame-test 2>/dev/null || true
    tmux new-session -d -s ralph-frame-test -x 120 -y 16 \
      "bash '$WATCH' --embedded --interval 1 '$d/repo'" 2>/dev/null || true
    sleep 4
    tmux capture-pane -p -t ralph-frame-test > "$d/pane.txt" 2>/dev/null || true
    tmux kill-session -t ralph-frame-test 2>/dev/null || true

    # O topo do painel tem de estar no topo da TELA. Rolagem empurra o "RALPH"
    # para fora e a primeira linha passa a ser um trecho do meio do quadro.
    if [ -s "$d/pane.txt" ]; then
      head_txt=$(head -3 "$d/pane.txt")
      if printf '%s' "$head_txt" | grep -q 'RALPH'; then
        ok "tela baixa: o topo do painel nao rolou para fora"
      else
        bad "tela baixa: o topo rolou (primeiras linhas: $(head -1 "$d/pane.txt" | cut -c1-40))"
      fi
      lines=$(grep -c '' "$d/pane.txt")
      if [ "$lines" -le 16 ]; then ok "tela baixa: painel dentro das 16 linhas ($lines)"
      else bad "tela baixa: painel ocupou $lines linhas de 16"; fi
    else
      ok "tmux nao devolveu pane (ambiente sem tty) — integracao pulada"
    fi
  else
    ok "tmux ausente — integracao do quadro pulada"
  fi
fi

# ---------------------------------------------------------------------------
# Casos 38-45 (engine kiro) dependem de jq: o ralph o exige com --engine kiro.
# Ausencia nao falha a suite, mesma politica do tmux e do shellcheck.
# ---------------------------------------------------------------------------
KIRO_SKIP_NOTED=0
kiro_testable() {
  command -v jq > /dev/null 2>&1 && return 0
  if [ "$KIRO_SKIP_NOTED" -eq 0 ]; then
    KIRO_SKIP_NOTED=1
    header "38-45. engine kiro"
    ok "jq ausente — casos do engine kiro pulados"
  fi
  return 1
}

# ---------------------------------------------------------------------------
# 38. Engine kiro: fase ok. Flags do kiro-cli, stream ACP traduzido, marcador
#     fatiado em chunks remontado ao vivo. HOME falso: o espelho nunca toca o
#     HOME de quem roda a suite.
# ---------------------------------------------------------------------------
if case_enabled kiro-ok && kiro_testable; then
  header "38. engine kiro: fase ok com stream ACP fatiado"
  d=$(new_case kiro-ok)
  mkdir -p "$d/home"
  rc=$(HOME="$d/home" run_ralph "$d" ok --engine kiro --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  assert_eq 3 "$(commits "$d")" "1 commit por fase"
  assert_eq 2 "$(cat "$d/state/impl_calls")" "1 sessao de implementacao por fase"
  assert_eq 2 "$(cat "$d/state/verify_calls")" "gate 3 rodou em toda fase"
  # needle sem '-' na frente: o assert_contains passa a needle direto ao grep
  assert_contains "$d/state/kiro_args" "no-interactive --agent-engine v2 --trust-all-tools --agent ralph-impl --output-format stream-json" \
    "impl: nao-interativa, engine v2 fixada, permissoes totais, agent isolado"
  assert_contains "$d/state/kiro_args" "trust-tools=read,grep,glob --agent ralph-verify" "verificador read-only com agent proprio"
  assert_contains "$d/out.log" "task 2 concluida" "marcador fatiado em chunks remontado ao vivo"
  assert_contains "$d/repo/.phases/logs/phase-01.cycle-1.log" '"type":"result"' "log traduzido traz o evento de resultado (gate 0)"
  assert_not_contains "$d/repo/.phases/logs/phase-01.cycle-1.log" "kas.server" "linha nao-JSON do stdout descartada"
  if test -s "$d/repo/.phases/logs/phase-01.cycle-1.acp.jsonl"; then ok "stream ACP cru preservado"; else bad "stream ACP cru preservado"; fi
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-1.txt" "RALPH-TASK <n> START" "prompt carrega o protocolo de marcadores"
fi

# ---------------------------------------------------------------------------
# 39. Engine kiro: a sessao nao enxerga o ~/.kiro global (steering, skills,
#     agents do usuario), mas enxerga o resto do HOME — e o ~/.kiro real nao e
#     tocado. RALPH_KIRO_ISOLATE=0 desliga.
# ---------------------------------------------------------------------------
if case_enabled kiro-isolation && kiro_testable; then
  header "39. engine kiro: sessao isolada do ~/.kiro global"
  d=$(new_case kiro-isolation)
  h="$d/home"
  mkdir -p "$h/.kiro/steering" "$h/.kiro/agents" "$h/.kiro/settings"
  echo "# regra global do usuario" > "$h/.kiro/steering/global.md"
  echo '{"name":"meu"}' > "$h/.kiro/agents/meu.json"
  echo '{"chat.defaultModel":"modelo-do-usuario"}' > "$h/.kiro/settings/cli.json"
  printf '[core]\n\tautocrlf = false\n' > "$h/.gitconfig"
  rc=$(HOME="$h" run_ralph "$d" ok --engine kiro --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  seen=$(cat "$d/state/kiro_home")
  if [ "$seen" != "$h" ]; then ok "sessao roda fora do HOME real"; else bad "sessao roda fora do HOME real (HOME=$seen)"; fi
  assert_not_contains "$d/state/kiro_dotkiro" "steering" "steering global nao entra na sessao"
  assert_contains "$d/state/kiro_agents" "ralph-impl.json" "agent de implementacao no HOME da sessao"
  assert_contains "$d/state/kiro_agents" "ralph-verify.json" "agent verificador no HOME da sessao"
  assert_not_contains "$d/state/kiro_agents" "meu.json" "agents globais do usuario ficam de fora"
  assert_contains "$d/state/kiro_cli_json" "modelo-do-usuario" "settings do usuario (modelo default) preservadas"
  assert_eq "yes" "$(cat "$d/state/kiro_gitconfig_link")" "dotfiles do HOME real visiveis via symlink"
  assert_not_contains "$d/state/kiro_impl_agent" '"knowledge"' "agent sem a ferramenta knowledge (KBs globais)"
  assert_contains "$d/state/kiro_impl_agent" "sail-guard.sh" "hook sail-guard no agent de implementacao"
  assert_not_contains "$d/state/kiro_verify_agent" '"write"' "verificador sem ferramenta de escrita"
  assert_not_contains "$d/state/kiro_verify_agent" '"shell"' "verificador sem shell"
  if test ! -e "$seen"; then ok "espelho removido ao sair"; else bad "espelho removido ao sair ($seen)"; fi
  if test -f "$h/.gitconfig"; then ok "remover o espelho nao seguiu o symlink"; else bad "remover o espelho apagou o HOME real"; fi
  assert_eq "meu.json" "$(ls "$h/.kiro/agents")" "nada escrito no ~/.kiro real"

  d2=$(new_case kiro-no-isolate)
  mkdir -p "$d2/home"
  rc=$(HOME="$d2/home" CASE_KIRO_ISOLATE=0 run_ralph "$d2" ok --engine kiro --test-cmd "$d2/test.sh")
  assert_eq 0 "$rc" "RALPH_KIRO_ISOLATE=0: exit 0"
  assert_eq "$d2/home" "$(cat "$d2/state/kiro_home")" "RALPH_KIRO_ISOLATE=0: sessao no HOME real"
  assert_not_contains "$d2/state/kiro_args" "agent ralph-" "RALPH_KIRO_ISOLATE=0: agent default do Kiro"
  assert_contains "$d2/out.log" "sem isolamento" "RALPH_KIRO_ISOLATE=0: aviso no log"
fi

# ---------------------------------------------------------------------------
# 40. Engine kiro: runError -> gate 0 vermelho com a causa REAL no prompt de
#     correcao; o ciclo seguinte passa.
# ---------------------------------------------------------------------------
if case_enabled kiro-run-error && kiro_testable; then
  header "40. engine kiro: runError -> gate 0 vermelho -> ciclo de correcao"
  d=$(new_case kiro-run-error)
  mkdir -p "$d/home"
  rc=$(HOME="$d/home" run_ralph "$d" kiro-run-error-once --engine kiro --test-cmd "$d/test.sh" --max-cycles 2)
  assert_eq 0 "$rc" "exit 0 (o 2o ciclo passa)"
  assert_contains "$d/out.log" "Gate 0 vermelho" "gate 0 reprovou a sessao com runError"
  assert_contains "$d/repo/.phases/prompts/phase-01.cycle-2.txt" "is not available" "prompt de correcao carrega a mensagem do runError"
  assert_not_contains "$d/out.log" "Limite de uso atingido" "erro comum nao e confundido com limite"
fi

# ---------------------------------------------------------------------------
# 41. Engine kiro: creditos mensais esgotados -> aborta na hora. Esperar o
#     reset (invariante 4) poderia levar semanas.
# ---------------------------------------------------------------------------
if case_enabled kiro-credits && kiro_testable; then
  header "41. engine kiro: creditos esgotados -> aborta sem esperar"
  d=$(new_case kiro-credits)
  mkdir -p "$d/home"
  rc=$(HOME="$d/home" run_ralph "$d" kiro-credits --engine kiro --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "Creditos do Kiro esgotados" "causa explicada ao operador"
  assert_not_contains "$d/out.log" "aguardando" "nao entra na espera de reset"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "uma unica sessao, sem retentativa"
  assert_eq 1 "$(commits "$d")" "nenhum commit"
fi

# ---------------------------------------------------------------------------
# 42. Engine kiro: throttling que escapou dos retries do Kiro -> espera padrao
#     -> mesma fase, sem consumir ciclo.
# ---------------------------------------------------------------------------
if case_enabled kiro-throttle && kiro_testable; then
  header "42. engine kiro: throttling -> espera -> mesma fase"
  d=$(new_case kiro-throttle)
  mkdir -p "$d/home"
  rc=$(HOME="$d/home" run_ralph "$d" kiro-throttle --engine kiro --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "exit 0 (limite nao consome ciclo)"
  assert_contains "$d/out.log" "Limite de uso atingido" "throttling detectado"
  assert_eq 3 "$(commits "$d")" "fases commitadas apos a espera"
fi

# ---------------------------------------------------------------------------
# 43. Engine kiro: stream de outra engine (v3) -> gate 0 vermelho. Com outro
#     schema nem o progresso nem o gate 0 seriam confiaveis.
# ---------------------------------------------------------------------------
if case_enabled kiro-engine-drift && kiro_testable; then
  header "43. engine kiro: stream fora da v2 -> gate 0 vermelho"
  d=$(new_case kiro-engine-drift)
  mkdir -p "$d/home"
  rc=$(HOME="$d/home" run_ralph "$d" kiro-v3 --engine kiro --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "Gate 0 vermelho" "gate 0 reprovou"
  assert_contains "$d/out.log" "o ralph exige v2" "causa nomeia a engine inesperada"
fi

# ---------------------------------------------------------------------------
# 44. Engine kiro sem login -> preflight aborta antes de qualquer sessao.
# ---------------------------------------------------------------------------
if case_enabled kiro-logged-out && kiro_testable; then
  header "44. engine kiro sem login -> preflight aborta"
  d=$(new_case kiro-logged-out)
  mkdir -p "$d/home"
  rc=$(HOME="$d/home" run_ralph "$d" kiro-logged-out --engine kiro --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "exit 1"
  assert_contains "$d/out.log" "kiro-cli login" "diz como resolver"
  if test -f "$d/state/impl_calls"; then bad "nenhuma sessao de engine iniciada"; else ok "nenhuma sessao de engine iniciada"; fi
fi

# ---------------------------------------------------------------------------
# 45. Unidade: kiro_translate. Chunks fatiados com metadata no meio, pensamento
#     citando marcador, tool_call no formato v3 (sem _meta), log nao-JSON e
#     finalText repetindo os marcadores.
# ---------------------------------------------------------------------------
if case_enabled kiro-translate && kiro_testable; then
  header "45. kiro_translate: stream ACP -> linhas do stream_watch"
  d="$TMP/kiro-translate"
  mkdir -p "$d"
  cat > "$d/acp.jsonl" <<'ACP'
{"type":"runStarted","data":{"payloadSchema":"acp","acpProtocolVersion":1,"engine":"v2"}}
[INFO] kas.server.starting {"product":"KAS"}
{"type":"sessionUpdate","data":{"update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"no fim emito RALPH-TASK 9 START"}}}}
{"type":"sessionUpdate","data":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"R"}}}}
{"type":"sessionUpdate","data":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ALPH-TASK "}}}}
{"type":"metadata","data":{"contextUsagePercentage":2.2}}
{"type":"sessionUpdate","data":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"1 START"}}}}
{"type":"sessionUpdate","data":{"update":{"sessionUpdate":"tool_call","toolCallId":"a","title":"Write File","kind":"edit","status":"in_progress","locations":[{"path":"/repo/app/X.php"}],"rawInput":{"path":"app/X.php","text":"y"}}}}
{"type":"sessionUpdate","data":{"update":{"sessionUpdate":"tool_call","toolCallId":"b","title":"Running: php -v","kind":"execute","rawInput":{"command":"php -v","__tool_use_purpose":"ver a versao"},"_meta":{"kiro":{"toolName":"shell"}}}}}
{"type":"sessionUpdate","data":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"RALPH-T"}}}}
{"type":"sessionUpdate","data":{"update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ASK 1 DONE\n\nfeito"}}}}
{"type":"runFinished","data":{"status":"success","stopReason":"end_turn","finalText":"RALPH-TASK 1 START RALPH-TASK 1 DONE"}}
ACP
  (
    RALPH_LIB_ONLY=1
    export RALPH_LIB_ONLY
    # shellcheck disable=SC1090
    source "$RALPH" 2>/dev/null
    set +e
    kiro_translate < "$d/acp.jsonl" > "$d/out.jsonl"
    stream_watch "$d/live.tsv" 1 1 < "$d/out.jsonl" > /dev/null
  )
  assert_eq 1 "$(grep -c 'RALPH-TASK 1 START' "$d/out.jsonl")" "START remontado de 3 chunks (metadata no meio nao corta)"
  assert_eq 1 "$(grep -c 'RALPH-TASK 1 DONE' "$d/out.jsonl")" "DONE remontado; finalText nao repassado"
  assert_not_contains "$d/out.jsonl" "RALPH-TASK 9" "pensamento do agente nao vira marcador"
  assert_contains "$d/out.jsonl" '"name":"Edit","input":{"file_path":"/repo/app/X.php"' "tool_call v3 (sem _meta) vira Edit com o caminho"
  assert_contains "$d/out.jsonl" '"name":"Bash"' "execute vira Bash"
  assert_contains "$d/out.jsonl" '"type":"result","subtype":"success","is_error":false' "runFinished vira resultado"
  assert_contains "$d/live.tsv" "$(printf 'LIVE\t1\tdone')" "stream_watch fecha a task pelo marcador traduzido"
fi

# ---------------------------------------------------------------------------
# 46. Hook do projeto recusa o commit -> falha visivel, nunca "Commit criado"
#     Piloto real: o commit-msg de um projeto Laravel so aceitava letras no
#     escopo, e feat(phase-1) tem hifen e digito. O commit_phase roda dentro de
#     `if !`, onde o set -e nao vale: o git commit falhava e o ralph seguia.
# ---------------------------------------------------------------------------
reject_commits() {
  printf '#!/bin/sh\necho "hook: mensagem fora do formato" >&2\nexit 1\n' > "$1/repo/.git/hooks/commit-msg"
  chmod +x "$1/repo/.git/hooks/commit-msg"
}

if case_enabled commit-recusado; then
  header "46. hook do projeto recusa o commit"
  d=$(new_case commit-recusado)
  reject_commits "$d"
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 1 "$rc" "exit 1"
  assert_not_contains "$d/out.log" "Commit criado" "nao anuncia um commit que nao existe"
  assert_contains "$d/out.log" "git commit recusado" "diz que o commit foi recusado"
  assert_eq 1 "$(commits "$d")" "nenhum commit novo"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "para na primeira fase, sem seguir com a arvore suja"

  d=$(new_case commit-recusado-wip)
  reject_commits "$d"
  rc=$(run_ralph "$d" verify-incomplete-once --engine claude --test-cmd "$d/test.sh" --max-cycles 1 --keep-going)
  assert_eq 1 "$rc" "--keep-going: exit 1"
  assert_contains "$d/out.log" "commit wip recusado" "--keep-going: commit wip recusado e explicado"
  assert_contains "$d/out.log" "RELATORIO FINAL" "--keep-going: termina com o relatorio, sem morrer no meio"
  assert_eq 1 "$(cat "$d/state/impl_calls")" "--keep-going: nao segue para a fase 2 com a arvore suja"
fi

# ---------------------------------------------------------------------------
# 47. Gate 3 recebe a evidencia do gate 2 (comando + caminho do log)
#     Piloto real: task "rodar php artisan test --filter=X, exit 0" reprovada 3x.
#     O prompt mandava julgar pelo "log de teste da propria fase" sem dizer onde
#     ele fica; um verificador sem shell (kiro) nunca acha. O gate 2 ja rodou e
#     passou: e fato do ralph, nao alegacao do implementador.
# ---------------------------------------------------------------------------
if case_enabled verify-evidencia-gate2; then
  header "47. gate 3 recebe a evidencia do gate 2"
  d=$(new_case verify-evidencia-gate2)
  rc=$(run_ralph "$d" ok --engine claude --test-cmd "$d/test.sh")
  assert_eq 0 "$rc" "exit 0"
  vp="$d/repo/.phases/prompts/phase-01.verify-1.txt"
  assert_contains "$vp" "Evidencia do gate 2" "prompt do verificador traz a secao do gate 2"
  assert_contains "$vp" "$d/test.sh" "traz o comando que o gate 2 rodou"
  assert_contains "$vp" ".phases/logs/phase-01.test-1.log" "traz o caminho do log da suite do ciclo"
  if test -s "$d/repo/.phases/logs/phase-01.test-1.log"; then ok "o log citado existe quando o verificador roda"
  else bad "o log citado existe quando o verificador roda"; fi

  d=$(new_case verify-evidencia-sem-gate2)
  rc=$(run_ralph "$d" ok --engine claude)
  assert_eq 0 "$rc" "sem comando de teste: exit 0"
  assert_contains "$d/out.log" "Gate 2 DESABILITADO" "sem comando de teste: gate 2 desligado"
  assert_not_contains "$d/repo/.phases/prompts/phase-01.verify-1.txt" "Evidencia do gate 2" "sem gate 2: nao inventa evidencia"
fi

# ---------------------------------------------------------------------------
# 48. Engine kiro: cota mensal pelas strings do proprio binario
#     kiro-cli-chat 2.28 (strings do binario, sem esgotamento real): a mensagem
#     "Monthly request limit reached", o error kind MonthlyLimitReached e o
#     motivo MONTHLY_REQUEST_COUNT. So os tokens vem do binario; o texto em volta
#     e do teste. "Kiro rate limit reached" e throttling: espera e retenta.
# ---------------------------------------------------------------------------
if case_enabled kiro-credits-binario && kiro_testable; then
  header "48. engine kiro: cota mensal com as strings reais do binario"
  i=0
  for msg in "Monthly request limit reached" "MonthlyLimitReached" "request rejected (reason: MONTHLY_REQUEST_COUNT)"; do
    i=$((i + 1))
    d=$(new_case "kiro-credits-binario-$i")
    mkdir -p "$d/home"
    rc=$(HOME="$d/home" MOCK_KIRO_ERR="$msg" run_ralph "$d" kiro-error-msg --engine kiro --test-cmd "$d/test.sh")
    assert_eq 1 "$rc" "'$msg': exit 1"
    assert_contains "$d/out.log" "Creditos do Kiro esgotados" "'$msg': aborta como cota esgotada"
    assert_eq 1 "$(cat "$d/state/impl_calls")" "'$msg': sem retentativa"
  done

  d=$(new_case kiro-rate-limit-binario)
  mkdir -p "$d/home"
  rc=$(HOME="$d/home" MOCK_KIRO_ERR="Kiro rate limit reached" run_ralph "$d" kiro-error-msg-once --engine kiro --test-cmd "$d/test.sh" --max-cycles 1)
  assert_eq 0 "$rc" "'Kiro rate limit reached': exit 0 (throttling, nao cota)"
  assert_contains "$d/out.log" "Limite de uso atingido" "'Kiro rate limit reached': espera e retenta"
  assert_not_contains "$d/out.log" "Creditos do Kiro esgotados" "'Kiro rate limit reached': nao aborta o run"
fi

# ---------------------------------------------------------------------------
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}TODOS VERDES: $PASS asserts${NC}"
else
  echo -e "${RED}FALHAS: $FAIL${NC} / verdes: $PASS"
fi
exit $((FAIL > 0 ? 1 : 0))
