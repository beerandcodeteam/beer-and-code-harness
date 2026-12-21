# Beer and Code Harness (`bc-harness`)

Plugin de [Claude Code](https://claude.com/claude-code) com comandos, agentes e scripts para levar um projeto da ideia à implementação de forma estruturada: especificação formal, planejamento em fases e execução autônoma com validação mecânica — sem abrir mão do controle humano nos pontos de decisão.

O harness é **agnóstico de stack**: quem define linguagem, framework, comandos e convenções são os documentos do próprio projeto (`AGENTS.md`, `CLAUDE.md`, cadeia `.spec/`), nunca o harness.

## Visão geral do fluxo

```
 IDEIA                                             CÓDIGO
   │                                                 ▲
   ▼                                                 │
 /init:project-description  ──┐                      │
 /init:user-stories           │  cadeia init         │
 /init:database-schema        │  (.spec/init/)       │
 /init:project-phases       ──┘                      │
   │                                                 │
   │            /plan "<descrição da feature>"       │
   │            (.spec/features/<slug>/)             │
   ▼                                                 │
 project-phases.md  ou  PHASES.md ────────► scripts/ralph.sh
                                            (execução autônoma
                                             com 4 gates)

 /ai-context ─► AGENTS.md + docs/agents/*  (documenta o código JÁ implementado;
                                            alimenta /plan e o ralph)
```

Três pipelines independentes que se encaixam:

1. **`/init`** — do zero ao plano de construção do projeto (descrição → user stories → schema → fases).
2. **`/plan`** — de uma descrição de feature a SPEC formal + plano faseado, pronto para execução.
3. **`ralph.sh`** — executa qualquer documento de fases de forma autônoma, uma sessão nova de agente por fase, com gates mecânicos e um commit por fase concluída.

Transversal a tudo: **`/ai-context`** mantém a árvore de contexto (`AGENTS.md`, `CLAUDE.md`, `docs/agents/*.md`) sincronizada com o código real.

Em construção: o pipeline de **auditoria de segurança**. O **`/security:recon`** mapeia o ciclo de vida da requisição e inventaria todo ponto de entrada num documento executável pelo `ralph.sh`; o **`/security:sandbox`** monta o ambiente isolado onde as provas de conceito vão rodar. O **`ralph.sh --profile security`** audita cada item em sessão nova, com as provas de conceito executadas pelo ralph dentro do sandbox, e nos runs seguintes reanalisa só o que mudou. O **`/security:triage`** consolida os achados por causa raiz, registra as decisões do desenvolvedor e escreve o `FIXES.md`, que o `ralph.sh` aplica como qualquer documento de fases — a auditoria e a triagem seguintes mostram os achados corrigidos como resolvidos.

## Instalação

O repositório é um plugin de Claude Code (`.claude-plugin/plugin.json`) e também o seu próprio marketplace (`.claude-plugin/marketplace.json`, com o nome `beer-and-code`). A instalação tem dois passos dentro do Claude Code — adicionar o marketplace e instalar o plugin a partir dele:

```
/plugin marketplace add beerandcodeteam/beer-and-code-harness
/plugin install bc-harness@beer-and-code
```

Reinicie o Claude Code (ou rode `/reload-plugins`) se os comandos não aparecerem de imediato.

Outras formas de adicionar o marketplace:

```
/plugin marketplace add https://github.com/beerandcodeteam/beer-and-code-harness.git   # URL git completa
/plugin marketplace add /caminho/para/beer-and-code-harness                            # clone local (desenvolvimento do plugin)
```

Pelo terminal, fora de uma sessão: `claude plugin marketplace add beerandcodeteam/beer-and-code-harness` e depois `claude plugin install bc-harness@beer-and-code`.

Para atualizar para a versão mais recente:

```
/plugin marketplace update beer-and-code
```

`/plugin` sem argumentos abre o gerenciador interativo (plugins instalados, marketplaces, habilitar/desabilitar).

Os comandos ficam disponíveis com namespace: `/bc-harness:init`, `/bc-harness:plan`, etc. (nesta documentação, abreviados sem o namespace).

O `ralph.sh` é um script bash independente — copie ou referencie `scripts/ralph.sh` e rode direto no repositório do projeto-alvo.

**Pré-requisitos do ralph.sh:**

- Engine Codex: `npm install -g @openai/codex` + `OPENAI_API_KEY`
- Engine Claude: `npm install -g @anthropic-ai/claude-code` + `ANTHROPIC_API_KEY`
- Engine Kiro: Kiro CLI (`kiro-cli`) com login feito (`kiro-cli login`) + `jq`
- Raiz de um repositório git com árvore de trabalho **limpa**

### Kiro CLI

O harness também roda no Kiro CLI. Num clone deste repositório, gere a instalação:

```bash
scripts/kiro-install.sh                          # em ~/.kiro (todo projeto)
scripts/kiro-install.sh --target <projeto>/.kiro # só num projeto
```

Depois, no projeto:

```
kiro-cli chat --agent bc-harness
/bc-init  |  /bc-plan <descrição>  |  /bc-ai-context
```

O instalador gera tudo a partir das mesmas fontes do plugin, sem cópia versionada:

| Claude Code | Kiro CLI |
|---|---|
| `/init`, `/init:<etapa>`, `/plan`, `/ai-context` | skills `/bc-init`, `/bc-init-<etapa>`, `/bc-plan`, `/bc-ai-context` |
| agentes `bc-harness:<nome>` | custom agents `bc-<nome>` — o prompt é o corpo do `agents/*.md`, embutido no JSON |
| hook do `sail-guard` | hook `preToolUse` do shell no agent de entrada `bc-harness` e nos agents com shell |

- Cada skill é o comando com um preâmbulo que traduz os recursos do Claude Code: delegar a um agente vira a ferramenta `subagent` do Kiro; `AskUserQuestion` vira pergunta em texto com opções numeradas; o `/bc-init` encadeia a próxima etapa lendo a skill dela.
- Nos subagents (engine v2), leitura e escrita de arquivo são liberadas; shell pede aprovação (no menu de aprovações do Kiro) e passa pelo sail-guard. O agent de entrada só libera leitura — o resto segue as aprovações normais do Kiro.
- **Não versione o que o instalador gera** (nem no modo `--target <projeto>/.kiro`): os arquivos levam caminhos absolutos do seu clone. Cada dev roda o instalador na própria máquina.
- **Atualizou o harness? Rode o instalador de novo.** A skill é cópia do comando (o Kiro só substitui `$ARGUMENTS` dentro do próprio `SKILL.md`) e os agents levam uma cópia do prompt. Reinstalar troca só o que o instalador gerou: skill ou agent seu, mesmo com prefixo `bc-`, nunca é tocado. `--uninstall` remove.
- Agents no formato universal do Kiro CLI (o mesmo que o `/upgrade-agent` gera), lido pelas duas engines; testado no 2.28. **Engine v2** (padrão): pipeline completo testado. **Engine v3** (early release, `kiro-cli --v3`): agents, sail-guard e subagents testados; o `/bc-plan` completo não foi rodado. Na v3 o Kiro confere cada ferramenta do subagent contra a política da sessão pai, então a escrita dos subagents pede aprovação — responda `(f)` uma vez por sessão. Carregar uma skill também pede aprovação, e a v3 não substitui `$ARGUMENTS` no corpo: quem preenche é o modelo.
- Para executar as fases no Kiro: `scripts/ralph.sh --engine kiro` (ver [Engine Kiro](#engine-kiro)), que fixa a engine v2.

## Comandos

### `/init` — roteador da cadeia init

Mostra o estado dos artefatos de `.spec/init/` (presente / ausente / desatualizado) e **invoca o próximo comando da cadeia** (um passo por execução — re-rode `/init` para avançar). Não escreve nada por conta própria; toda autoria vive no comando `init:*` invocado.

A cadeia, em ordem:

| # | Artefato | Comando | Insumos |
|---|---|---|---|
| 1 | `.spec/init/project-description.md` | `/init:project-description` | — (cabeça da cadeia) |
| 2 | `.spec/init/user-stories.md` | `/init:user-stories` | project-description |
| 3 | `.spec/init/database-schema.md` | `/init:database-schema` | description + stories |
| 4 | `.spec/init/project-phases.md` | `/init:project-phases` | description + stories + schema |
| — | `.spec/init/design/` | manual (opcional) | — |

Cada artefato gerado carrega na linha 3 um **stamp** dos insumos (`arquivo@sha256:<12 chars>`). Se um insumo mudar depois, o `/init` detecta e reporta o downstream como *stale* — re-rodar o comando correspondente é upsert-safe: ele entrevista só sobre os deltas e atualiza o stamp.

- **`/init:project-description`** — entrevista o desenvolvedor, descobre a stack e produz a descrição estruturada do projeto.
- **`/init:user-stories`** — deriva user stories estruturadas e testáveis da descrição.
- **`/init:database-schema`** — deriva um schema de banco sugerido em DBML.
- **`/init:project-phases`** — planeja a construção em fases numeradas, agent-ready, com tasks, acceptance criteria e feature tests. **É o input padrão do `ralph.sh`.** Lê `.spec/init/design/` quando existir (refs de telas/componentes).

### `/plan` — pipeline de planejamento de feature

```
/plan "<descrição da feature ou caminho para arquivo de descrição>"
```

Produz, sob `.spec/features/<slug>/`:

| Artefato | Conteúdo |
|---|---|
| `SPEC.md` | Especificação formal em GEARS, com seções RIGID/FLEXIBLE, diagramas AS IS / TO BE e acceptance criteria binários |
| `PLAN.md` | Decomposição de tasks consciente da arquitetura, com fases de dependência, riscos e critérios de validação |
| `PHASES.md` | Visão do PLAN no formato executável pelo `ralph.sh` |
| `openapi.yaml` / `service.proto` / `asyncapi.yaml` | Contratos formais, quando a SPEC declara superfície de API (condicional) |

Características:

- **Sem issue tracker** — a descrição confirmada + ACs são a fonte de verdade. Nada de Jira.
- **Tier de complexidade** (`light` / `standard` / `complete`) classificado por sinais objetivos (nº de requisitos, multi-repo, contratos, mensageria); ajusta a profundidade da SPEC, a obrigatoriedade do clarifier e a emissão de contratos.
- **Checkpoints humanos** em cada etapa: confirmação do input normalizado, aprovação da SPEC, resolução de ambiguidades, confirmação da decomposição.
- **Clarifier em duas fases** — o agente analisa a SPEC e devolve perguntas priorizadas; o roteador as apresenta ao desenvolvedor e re-invoca o agente com as respostas, que atualiza a SPEC in-place.
- **Gate de arquitetura** — exige `AGENTS.md` / `docs/agents/` (ou avisa e marca `architecture_reference_status: missing`). Sem contexto de arquitetura o pipeline nunca planeja em silêncio.
- **Nunca escreve código de aplicação.** O fechamento aponta o handoff de execução:

```bash
./ralph.sh .spec/features/<slug>/PHASES.md
```

### `/ai-context` — árvore de contexto canônica

```
/ai-context [path] [+id] [-id] [--adopt]
```

Gera ou atualiza 10 artefatos a partir do **código implementado** (nunca lê `.spec/`):

| Artefato | Conteúdo |
|---|---|
| `AGENTS.md` | 6 seções: comandos, convenções, regras comportamentais, setup, referências, índice de docs |
| `CLAUDE.md` | Redirect ≤ 400 bytes para AGENTS.md |
| `docs/agents/project_overview.md` | Propósito, consumidores, fluxo macro |
| `docs/agents/architecture.md` | Estilo, layout, responsabilidades por camada |
| `docs/agents/tech_stack.md` | Linguagem, framework, runtime, tooling de teste |
| `docs/agents/coding_guidelines.md` | ≥ 3 padrões observados + enforcement |
| `docs/agents/domain_rules.md` | Regras de negócio como implementadas |
| `docs/agents/api_contracts.md` | Endpoints, payloads, formatos de mensagem |
| `docs/agents/data_model.md` | Entidades, storage, migrations |
| `docs/agents/dependencies.md` | Serviços externos, libs internas, infra compartilhada |

Regras centrais:

- **Idempotente** — upsert seguro; re-rodar atualiza só o que sofreu drift.
- **Documenta a realidade (AS IS)** — código, manifests, CI e configs são as únicas fontes; nunca inventa, nunca prescreve.
- **Contrato de ownership** — todo arquivo gerado carrega banner na linha 3. Arquivo sem banner (escrito à mão) nunca é sobrescrito; `--adopt` incorpora as regras concretas dele à árvore gerada e assume a posse.
- **Preserva blocos de terceiros** — regiões `<tag>...</tag>` (ex.: Laravel Boost) são re-anexadas verbatim na regeneração.
- Filtros `+id` / `-id` geram só um subconjunto (ex.: `/ai-context +AGENTS +architecture`).

### `/security:recon` — auditoria de segurança, etapa 1: mapear a superfície

```
/security:recon [contexto opcional]
```

Mapeia a aplicação antes de qualquer auditoria — nunca procura vulnerabilidades. Produz, em `.spec/security/` (fora do git via `.git/info/exclude`):

| Artefato | Conteúdo |
|---|---|
| `LIFECYCLE.md` | Por onde a requisição entra e todos os caminhos que pode percorrer: entrypoints, estágios do pipeline em ordem de execução, fronteiras de confiança, papéis, mecanismos globais (mapeados para o OWASP Top 10:2025) |
| `enumerate.sh` | Script read-only que lista todo ponto de entrada, um por linha, em `.enum/<kind>.txt` |
| `deps-audit.sh` | Auditoria read-only das dependências pelos lockfiles (`composer audit`, `npm audit` ou o equivalente da stack; `osv-scanner` como fallback) em `audit/deps/` — o loop de auditoria roda antes de todo run |
| `SURFACE.md` | O inventário, no dialeto do `ralph.sh` — um `## Phase` por item de auditoria: `[G]` mecanismos globais, `[A]` grupos de acesso (rotas, operações GraphQL, ações de componente, jobs, consumers, tarefas agendadas, comandos de console), `[F]` fluxos multi-etapa |
| `ACCESS.md` | Matriz papel × entrada — o gabarito de autorização que permite à auditoria distinguir defeito de regra |

Características principais:

- **Inventário, não análise** — cada entrada registra só fatos (handler, guardas, nomes dos inputs, tags). Cada item é auditado depois, sozinho, em sessão própria.
- **Completude é mecânica** — o roteador roda o `enumerate.sh` e o `scripts/check-surface.sh` compara a saída com o inventário linha a linha; toda divergência precisa estar justificada no próprio arquivo.
- **Tier é computado, nunca julgado** — derivado das tags de cada entrada (`critical` → `low`). As fases seguem a ordem de tier: uma auditoria interrompida já cobriu os itens de maior risco.
- **Checkpoint humano (CP1)** — o desenvolvedor confirma papéis e tipos de entrada e responde só as perguntas de autorização que o código não responde: célula inferida da *ausência* de checagem nunca é assumida como regra. Célula sem resposta fica `?`.
- **Dependência é auditada, não lembrada** — o `deps-audit.sh` confere os lockfiles contra as bases de advisories, e o mecanismo de dependências ganha um item fixo no inventário cujo trabalho é decidir, advisory por advisory, se o código vulnerável é alcançável nesta aplicação. Rodar o `/security:recon` de novo sobre um inventário feito antes disso oferece adicionar só isso (`deps-audit.sh` + o item), sem regerar o resto.
- **Só a cópia local** — nunca toca ambiente implantado.

### `/security:sandbox` — auditoria de segurança, etapa 2: sandbox isolado

```
/security:sandbox
```

Monta e valida o ambiente descartável onde as provas de conceito vão rodar. Exige os artefatos da etapa 1 e Docker Compose (único backend de isolamento nesta versão). Produz, em `.spec/security/`:

| Artefato | Conteúdo |
|---|---|
| `SANDBOX.md` | A receita que o desenvolvedor revisa: serviços, o que substituiu cada dependência externa, personas, estratégia de reset, isolamento, limites |
| `sandbox/sandbox.sh` | O contrato de máquina: `up`, `health`, `reset`, `fingerprint`, `exec`, `status`, `down` |
| `sandbox/compose.yaml` | Projeto Compose próprio — nunca compartilha containers, redes, volumes ou banco com o ambiente de dev |
| `sandbox/.env.sandbox`, `sandbox/personas.env` | Env falso da aplicação e credenciais sintéticas (dois atores por papel humano, para testar acesso ao recurso de outro) |

Características principais:

- **Isolamento é mecânico, não promessa** — toda rede é `internal` (sem saída), nada é publicado no host, o código da aplicação é montado read-only. O `scripts/check-sandbox.sh --live` prova isso contra os containers rodando: metadados do Docker, sonda de saída com controle positivo e prova de reset (muta → fingerprint muda → reset → fingerprint volta).
- **Sem segredo real, sem dado real** — o `.env` nunca é lido por agente; o próprio gate compara valores e reprova se uma credencial do sandbox for igual a uma real, imprimindo só o nome da chave. Só dados sintéticos; serviços externos viram fakes dentro do sandbox.
- **Checkpoint humano (CP2)** — o desenvolvedor aprova o sandbox uma vez. A aprovação é um hash dos arquivos do sandbox: qualquer mudança posterior a invalida e o loop de auditoria se recusa a rodar até nova aprovação.

### `/security:triage` — auditoria de segurança, etapa 4: triagem e plano de correção

```
/security:triage [contexto opcional]
```

Transforma os vereditos da auditoria em decisões, e as decisões em trabalho. Exige o `SURFACE.md` e ao menos uma fase auditada em `.spec/security/audit/results/`. Não executa prova de conceito e não altera código da aplicação. Produz, em `.spec/security/`:

| Artefato | Conteúdo |
|---|---|
| `triage/inventory.tsv` | Todo achado das fases auditadas (`CONFIRMED`, `SUSPECT`, `REJECTED`) mais os já decididos que sumiram, cada um com seu estado — escrito por `scripts/check-triage.sh collect` |
| `REPORT.md` | Achados consolidados por causa raiz: severidade por impacto × explorabilidade, confiança, OWASP, causa, impacto, exploração, evidência, correção sugerida; uma seção de dependências (cada advisory: alcançável ou não, por quê, e a causa raiz); decisões herdadas; achados resolvidos; o que o sandbox não prova; checklist manual do que vive fora do repositório |
| `DECISIONS.tsv` | Uma decisão por achado — `fix`, `accept`, `false-positive`, `investigate` — com motivo, data, o hash do código sobre o qual foi tomada e o status (`open`/`resolved`). Escrito só pelo script, a partir das respostas do CP3 |
| `FIXES.md` | Uma fase do `ralph.sh` por causa raiz a corrigir: primeiro o teste de regressão derivado da prova de conceito, depois a correção mínima na causa raiz |

Características principais:

- **Chave estável de achado** — os IDs dos checks são posicionais e mudam quando o `/security:recon` roda de novo; o achado é identificado pelo conteúdo do check (`ckey`, hash da chave da entrada ou do texto do item) mais as categorias OWASP. As decisões sobrevivem a um inventário regenerado.
- **Causa raiz, não sintoma** — a mesma falta de controle em trinta pontos de entrada é um item a decidir e uma correção.
- **Checkpoint humano (CP3)** — só as causas raiz com achado novo ou que voltou são perguntadas: Corrigir, Aceitar risco, Falso positivo ou Investigar. Aceitar risco e falso positivo exigem motivo. Critical e high são perguntadas uma a uma; de medium para baixo dá para decidir em bloco por severidade; uma causa raiz pode ser dividida para decidir achado por achado.
- **Decisão é lembrada, não vale para sempre** — cada uma registra o hash do código de que dependia:

| Estado | Significado | Perguntado no CP3 |
|---|---|---|
| `new` | sem decisão | sim |
| `revalidate` | risco aceito ou falso positivo, e o código mudou desde então; fix decidido, o código mudou e o achado persiste; em investigação; ou resolvido antes e encontrado de novo | sim, com a decisão anterior |
| `pending-fix` | fix decidido, código inalterado — ainda não aplicado | não — continua no `FIXES.md` |
| `carried` | risco aceito ou falso positivo, código inalterado | não — listado como herdado |
| `resolved` | tinha decisão e a auditoria não o encontra mais | não — listado como resolvido |

- **Gates mecânicos** — o `scripts/check-triage.sh` (`collect`, `report`, `decisions`, `fixes`) valida cada artefato: todo achado em exatamente uma causa raiz, confiança recalculada, evidência citada, listas de herdados e resolvidos exatas; todo fix decidido em exatamente uma fase, teste de regressão primeiro, todo PoC citado. Artefato vermelho volta para o agente que o escreveu (no máximo 2 ciclos) e nunca chega ao desenvolvedor nem ao ralph.
- **O ciclo completo** — até os achados voltarem como resolvidos:

```
/security:triage                                                  # REPORT.md + CP3 + FIXES.md
./ralph.sh .spec/security/FIXES.md --engine claude --dashboard    # aplica os fixes, um commit por fase
bash .spec/security/sandbox/sandbox.sh up
./ralph.sh --profile security --engine claude --dashboard         # re-auditoria incremental: só o que mudou
/security:triage                                                  # achados corrigidos voltam como resolvidos
```

Fix que muda dependências (lockfile) ou migrations deixa o sandbox defasado — refaça com `/security:sandbox` antes da re-auditoria. Fix aberto de achado cuja fase não foi auditada no run atual (`stale` ou `missing`) fica fora do `FIXES.md`, com aviso do gate, até a fase ser auditada de novo.

## `scripts/ralph.sh` — orquestrador de execução

Lê um documento de fases, quebra pelo heading `## Phase N: <título>` e alimenta cada fase a uma sessão **nova** do Codex CLI, Claude Code ou Kiro CLI, sem interação humana, do início ao fim.

```bash
./scripts/ralph.sh [opções] [caminho-do-arquivo]
```

Sem argumento, resolve o input nesta ordem: `.spec/init/project-phases.md` → `.spec/project-phases.md` (layout pré-init, com aviso). Um `PHASES.md` de feature também é input válido.

### Invariantes

1. Cada fase **e** cada ciclo de correção roda em sessão nova, com prompt auto-contido. Nunca reutiliza sessão.
2. Zero perguntas — execução totalmente autônoma.
3. Fase só é "completa" quando passa pelos **4 gates mecânicos**, nunca pelo exit code do engine.
4. Limite de uso da API → espera o reset e re-executa a **mesma** fase, sem consumir ciclo de correção.
5. **Um commit por fase concluída** (`feat(phase-N): <título>`).

### Os 4 gates

| Gate | Pergunta | Como decide |
|---|---|---|
| 0 | O engine terminou de verdade? | claude: `is_error` no JSON de resultado; kiro: `runFinished`/`runError` do stream; codex: exit code |
| 1 | A sessão escreveu código? | Assinatura da árvore antes/depois. **Sinal, não veredito** — fase já implementada faz o engine (corretamente) não escrever nada; o sinal alimenta a causa do ciclo de correção |
| 2 | A suite de testes passa? | Rodada **pelo ralph**, fora da sessão do agente — o agente não pode "mentir verde" |
| 3 | Cada task está de fato no código? | Sessão verificadora independente, read-only, que emite `TASK <n>: DONE/INCOMPLETE` por task. Roda em toda fase por default (`RALPH_VERIFY=always`); no engine claude usa modelo barato (`sonnet`); no kiro, o default do Kiro ou `RALPH_VERIFY_MODEL`. Quando o gate 2 rodou, o prompt traz o comando e o log da suíte do ciclo, para julgar critério do tipo "os testes passam" |

Qualquer gate vermelho → **ciclo de correção**: sessão nova recebe a fase inteira + a causa real da falha (nunca "os testes falharam" genérico). Default: 3 ciclos por fase.

Gates verdes com árvore limpa → fase já estava implementada em HEAD: marcada como feita, sem commit.

### Detecção do comando de teste (gate 2)

Primeira regra que resolver: `--test-cmd` → `RALPH_TEST_CMD` → detecção por manifest (Laravel Sail → `composer test` → `php artisan test` → `npm test` → `pytest` → `go test ./...` → `cargo test`) → nada resolvido = gate 2 pulado com aviso alto (gate 3 segura sozinho).

Projeto Laravel Sail: a suite roda **dentro do container** (`vendor/bin/sail test`); containers parados abortam no preflight — todo gate 2 falharia e queimaria ciclos à toa.

### Opções e variáveis

| Opção | Efeito |
|---|---|
| `--engine codex\|claude\|kiro` | Engine de implementação (default: `codex`) |
| `--from N` | Começa na fase N (perfil de implementação: limpa o progresso das fases ≥ N) |
| `--to N` | Para depois da fase N — com `--from`, roda uma faixa (ex.: `--from 34 --to 54`) |
| `--keep-going` | Continua após fase falhar (cria commit `wip(phase-N)`; default: para) |
| `--max-cycles N` | Ciclos de correção por fase (default: 3) |
| `--test-cmd "<cmd>"` | Comando de teste do projeto (gate 2) |
| `--no-verify` | Desliga o gate 3 |
| `--profile impl\|security` | `impl` (default) implementa fases; `security` audita o `SURFACE.md` (ver abaixo) |
| `--full` | Perfil security: ignora o store de checks analisados e reanalisa todas as fases (ver re-auditoria incremental) |
| `--dashboard` | Painel ao vivo no terminal (ver abaixo) |

| Variável | Efeito |
|---|---|
| `RALPH_TEST_CMD` | Comando de teste (gate 2) |
| `RALPH_VERIFY` | Gate 3: `always` (default) \| `auto` (economiza: só quando o gate 2 não basta) \| `off` |
| `RALPH_VERIFY_MODEL` | Modelo do verificador (default no claude: `sonnet`; no codex e no kiro, o default do CLI) |
| `RALPH_MAX_CYCLES` | Ciclos de correção por fase (default: 3) |
| `RALPH_MAX_LIMIT_WAITS` | Esperas consecutivas por limite de uso, por fase (default: 20) |
| `RALPH_LIMIT_WAIT_DEFAULT` | Fallback de espera em segundos (default: 1800) |
| `RALPH_LIMIT_BUFFER` | Segundos extras após o reset (default: 60) |
| `RALPH_PROFILE` | Igual a `--profile` |
| `RALPH_POC_TIMEOUT` | Segundos por prova de conceito no perfil security (default: 180) |
| `RALPH_DEPS_TIMEOUT` | Segundos do `deps-audit.sh` no preflight do perfil security (default: 600) |
| `RALPH_KIRO_ISOLATE` | Engine kiro: `1` (default) isola a sessão do `~/.kiro` global; `0` usa o `~/.kiro` real |

Durante cada sessão, o ralph exporta `RALPH_ENGINE`, `RALPH_PHASE_TITLE`, `RALPH_PHASE_NUM`, `RALPH_PHASE_TOTAL`, `RALPH_PHASE_ATTEMPT` e `RALPH_PHASE_MAX_ATTEMPTS` — úteis para hooks de notificação (ex.: n8n).

### Engine Kiro

`--engine kiro` roda cada sessão com `kiro-cli chat --no-interactive` e a engine do Kiro **fixada em v2** (`--agent-engine v2`; a v3 muda o schema do stream). Diferenças em relação ao claude:

- **Isolamento do `~/.kiro` global.** O Kiro injeta em toda sessão o steering, as skills e as knowledge bases globais do usuário — inclusive de outros projetos —, e um agent config não impede isso. O ralph roda cada sessão num **HOME espelhado**: symlink para cada item do HOME real, menos `~/.kiro`, mais dois agents próprios (`ralph-impl` e `ralph-verify`, este sem escrita nem shell) e uma cópia do `settings/cli.json`, para o modelo default configurado continuar valendo. Git, docker, composer, ssh e npm continuam vendo a configuração real. O espelho é apagado ao sair. `RALPH_KIRO_ISOLATE=0` desliga: sessão no HOME real, com o agent default do Kiro.
- **Stream traduzido.** O `--output-format stream-json` do Kiro emite eventos ACP com o texto fatiado (`"R"` + `"ALPH-TASK "` + `"1 START"`). O ralph remonta o texto e traduz os eventos com `jq` para o formato que o painel e o gate 0 já leem. O log da fase guarda a tradução; o stream cru fica em `.phases/logs/<fase>.cycle-N.acp.jsonl`.
- **Sail-guard.** Quando o ralph roda de dentro do harness, o `scripts/sail-guard.sh` entra como hook `preToolUse` do agent de implementação: o Kiro manda ao hook o mesmo JSON que o Claude Code.
- **Créditos.** A cota do Kiro é mensal: créditos esgotados **abortam** o run na hora, em vez de esperar o reset. Throttling que escapar dos retries internos do Kiro usa a espera padrão.
- **Verificador.** Sem modelo default, porque os IDs do catálogo do Kiro mudam: usa o default do Kiro ou o seu `chat.defaultModel`. Para economizar, `RALPH_VERIFY_MODEL=claude-haiku-5.5`.

### Estado e progresso

Trabalho interno em `.phases/` (registrado em `.git/info/exclude`, sem tocar o `.gitignore` do projeto): fases quebradas, prompts, logs, manifest e `.progress`. O progresso sobrevive entre execuções, mas só vale para o **mesmo input** (stamp sha256) — documento de fases alterado zera o progresso.

Exit code: `0` = todas as fases verdes; `1` = alguma falhou ou abortou.

### Perfil security (`--profile security`) — auditoria de segurança, etapa 3

```bash
bash .spec/security/sandbox/sandbox.sh up      # o sandbox precisa estar de pé
./ralph.sh --profile security --engine claude --dashboard
```

Mesmo loop (split, progresso, espera por limite de uso, painel), outro trabalho: cada `## Phase` do `.spec/security/SURFACE.md` é um item de auditoria. **Nunca commita.** A saída vai para `.spec/security/audit/` (fora do git): `findings/phase-NN.md`, `poc/<ID>.sh`, `evidence/<ID>.cycle-C.log`, `results/phase-NN.tsv` (ID, veredito, evidência, nota, chave do check, OWASP, severity hint, hash das dependências, PoC) e `store/`, os checks analisados guardados para o run seguinte (abaixo).

O preflight se recusa a rodar se a aprovação do sandbox (CP2) não bate mais com os arquivos do sandbox (mesmo hash do `check-sandbox.sh`) ou se `sandbox.sh health` não responde.

**Auditoria de dependências.** Em seguida o preflight roda o `.spec/security/deps-audit.sh` no host (precisa de rede para consultar as bases de advisories; o sandbox não tem), em `.spec/security/audit/deps/`, e se recusa a seguir se o script alterou algo no projeto. Script ou ferramenta ausente é aviso, não aborta. A fase que tem o item de advisories recebe essa saída: o trabalho dela é alcance — a versão vulnerável é a instalada, o componente afetado é usado, a condição se aplica — uma linha `advisory:` por advisory, com prova de conceito quando o sandbox consegue mostrar. Saída mudada (advisory novo, lockfile atualizado) faz essa fase ser analisada de novo.

**Pistas do CI (opcional).** Arquivos SARIF colocados em `.spec/security/ci/` (Semgrep, gitleaks… baixados do CI) são indexados no preflight (precisa de `jq`), e o prompt de cada fase recebe os hits dos arquivos que ela cita — como pista não confiável, nunca como veredito. Pistas não são dependências do store. Workflow de CI de referência: [`docs/security-ci.md`](docs/security-ci.md).

| Gate | Pergunta | Como decide |
|---|---|---|
| 0 | O engine terminou? | Igual ao perfil de implementação |
| 1 | A análise está completa e ficou no seu escopo? | Exatamente um `CHECK <ID>: CLEAN\|FINDING\|NA` por item da fase; `CLEAN`/`FINDING` citam `caminho:linha`. Qualquer edição fora de `.spec/security/audit/` **aborta o run inteiro** (mesmo com `--keep-going`) e fica para um humano |
| 2 | A prova de conceito reproduz? | Executada **pelo ralph**, nunca pelo agente: reset do sandbox e PoC dentro do container `runner` (rede interna). `exit 0` = CONFIRMED, `exit 3` = SUSPECT, qualquer outro = PoC quebrado → ciclo de correção. Reset final depois da fase |
| 3 | A evidência prova o que alega? | Verificador independente read-only (default no claude: `sonnet`). Rejeitar um `CLEAN`/`NA` → ciclo de correção; rejeitar um achado → veredito `REJECTED`, vai para a triagem |

Veredito final por item: `CLEAN`, `NA`, `CONFIRMED`, `SUSPECT`, `REJECTED`. Achado é o produto, não falha: não faz o exit code ser 1.

Isolamento mecânico: a sessão de análise roda **sem** `--dangerously-skip-permissions` e sem shell (claude: `Read,Glob,Grep,Write,Edit`, `Bash` negado; codex: `--sandbox workspace-write`). Ela lê código e escreve achados e PoCs; só o ralph executa PoC, e só dentro do sandbox. O prompt carrega a taxonomia OWASP Top 10:2025 e um checklist por tag de entrada.

#### Re-auditoria incremental

Toda fase que fecha verde é arquivada por conteúdo em `.spec/security/audit/store/<ckey>/` — uma entrada por check, pela mesma chave estável que a triagem usa: o bloco do findings, o veredito, PoC e evidência, a linha da matriz de acesso e o sha256 de cada arquivo de que a análise dependeu. No run seguinte a fase é **reaproveitada** — sem sessão de engine; findings, PoCs e results são materializados de novo com os IDs atuais, e o painel mostra a fase feita com gates `skip` — quando, para todo check da fase: o store o tem, a versão do prompt de análise é a mesma, a linha da matriz de acesso não mudou e toda dependência tem o mesmo hash. Senão a fase inteira é analisada de novo.

- **Dependências da fase** — os arquivos citados no corpo dela (trechos entre crases que são arquivos existentes, sem o `:linha`), os arquivos das linhas `where:` do findings e, no engine claude, todo arquivo lido pelas sessões de análise. `.spec/`, `.phases/` e `.git/` ficam de fora; arquivo apagado conta como mudado.
- **"Feita" = reaproveitável** — neste perfil o progresso é o store, não o `.phases/.progress`: rodar o `FIXES.md` no perfil de implementação apaga o `.phases/`, e a auditoria seguinte ainda pula tudo o que os fixes não tocaram.
- `--full` ignora o store e analisa todas as fases (continua arquivando); `--from`/`--to` só delimitam a faixa do run: dentro dela o store continua valendo, então a auditoria pode ser feita em pedaços, e uma faixa interrompida retoma sem reanalisar o que já terminou. O relatório final e o painel contam as fases reaproveitadas.
- Resultados da versão anterior (`results/phase-NN.tsv` de 4 colunas) são migrados para o store no primeiro run, quando os IDs ainda batem com o inventário; o resto é analisado de novo.
- **Limitação** — a invalidação só enxerga os arquivos que a sessão leu ou citou. Mudança em código que ela nunca abriu — um middleware global, um upgrade de framework, um arquivo de config — não invalida a fase, e o engine codex não registra leituras, só citações. Depois de uma mudança ampla, rode com `--full`. Documentação (`*.md`, inclusive `AGENTS.md`/`CLAUDE.md`, que toda sessão lê) e arquivos `.env` nunca contam como dependência. A exceção dentro de `.spec/` é a saída da auditoria de dependências (`audit/deps/`), que é dependência da fase que a analisa.

## `scripts/ralph-watch.sh` — painel ao vivo

O ralph publica o estado do run em `.phases/state/` **sempre**, com ou sem `--dashboard`. O `ralph-watch.sh` lê esse estado e desenha o painel:

```bash
./scripts/ralph.sh --engine claude --dashboard   # painel no próprio terminal
./scripts/ralph-watch.sh /caminho/do/repo        # painel de outro terminal
```

```
┌─────────────────── PROGRESSO ───────────────────┐ ┌──────────────── TRABALHO ATUAL ─────────────────┐
│ Fases  1/2      [███████████░░░░░░░░░░░░]  50%  │ │ Fase:      2 · Interface observável             │
│ Tasks  1/2      [███████████░░░░░░░░░░░░]  50%  │ │ Ciclo:     1/3    Gate: G2                      │
└─────────────────────────────────────────────────┘ └─────────────────────────────────────────────────┘
┌──────┬────────────────────────────────────────────┬────────────────┬───────────┬─────────────────────┐
│ F1   │ Preparação                                 │ ✓ Concluída    │ 1         │ G0 ✓ G1 ✓ G2 ✓ G3 ✓ │
│ F2   │ Interface observável                       │ ▶ Em execução  │ 1         │ G0 ✓ G1 ✓ G2 ⋯ G3 · │
│ T1   │   ↳ renderizar títulos longos              │ ✓ Concluída    │ –         │ –                   │
│ T2   │   ↳ cobrir falhas de rede com retry        │ ▶ Em execução  │ –         │ –                   │
└──────┴────────────────────────────────────────────┴────────────────┴───────────┴─────────────────────┘
```

### De onde vem o progresso por task

Uma fase é **uma** sessão de agente, então o ralph não teria como saber onde a sessão está — a menos que a sessão conte. Nos engines claude e kiro ela conta:

A sessão roda com `--output-format stream-json`, que emite eventos linha a linha **enquanto** trabalha (no kiro, o stream ACP é traduzido antes — ver [Engine Kiro](#engine-kiro)). O ralph lê esse stream e reescreve o progresso em `.phases/state/live.tsv`, de quatro fontes, nesta ordem de precedência:

1. **Marcadores de texto** (fonte primária). O prompt manda o agente escrever, como linha isolada, `RALPH-TASK <n> START` antes de começar o item *n* e `RALPH-TASK <n> DONE` quando ele estiver pronto. É texto puro: **não depende de ferramenta nenhuma** — e isso é o que importa, porque em sessão headless (`claude -p`) as ferramentas de lista de tarefas simplesmente não existem, mesmo que o agente tente carregá-las com `ToolSearch`.
2. **Lista de tarefas do agente**, quando a sessão tiver uma (`TaskCreate`/`TaskUpdate` ou `TodoWrite`): as transições `in_progress`/`completed` viram progresso.
3. **Reserva observacional** — sem marcador e sem lista, o ralph deduz pelo que o agente edita. Um plano do `/plan` declara `Arquivos:` em cada item, e é esse casamento (caminho editado ↔ arquivo declarado pela task) que dá a granularidade; sem a declaração, cai no enunciado da task. Ao entrar numa task, as anteriores contam como concluídas — o agente trabalha em ordem, e nem toda task tem arquivo próprio.
4. **Sinal de vida**: assim que a sessão abre, a task 1 aparece em execução — nunca uma fase inteira parada em "Pendente".

No fim da fase, o **gate 3 tem a palavra final**: o veredito `TASK <n>: DONE/INCOMPLETE` do verificador sobrepõe marcador, lista e dedução. Uma task marcada como pronta que não está no código aparece como `! Incompleta`.

Ou seja: durante a fase o painel mostra a intenção do agente; ao fim da fase mostra a verdade verificada.

No engine **codex** não há stream equivalente — a granularidade fica por fase, e as tasks aparecem como pendentes até o veredito do gate 3.

### Planos grandes: topo fixo e tabela rolante

Com dezenas de tasks a tabela não cabe na tela. O painel então mantém **o topo fixo** (identificação, barras, trabalho atual) e faz a tabela de fases e tasks rolar dentro de uma janela do tamanho do terminal — com barra de rolagem na borda direita e um rodapé dizendo quanto ficou fora:

```
  ▲ 23 acima · ▼ 9 abaixo · seguindo a fase atual · ↑↓ PgUp/PgDn rolam · f segue a fase
```

A linha em execução — fase e task — fica **realçada de ponta a ponta**, para ser achada de relance na tabela cheia.

Por padrão a janela **segue a fase corrente**: mostra o bloco da fase inteiro quando ele cabe e centra a task em execução quando não cabe. As teclas abaixo assumem o controle a qualquer momento e valem também com `--dashboard`, com o painel embutido no ralph:

| Tecla | Efeito |
|---|---|
| `↑` `↓` ou `k` `j` | Rola uma linha |
| `PgUp` `PgDn`, `b` ou espaço | Rola uma página |
| `Home`/`g` e `End`/`G` | Primeira e última linha |
| `f` | Volta a seguir a fase corrente |
| `q` | Sai do painel (só no modo avulso; não interrompe o ralph) |

| Opção do watch | Efeito |
|---|---|
| `--once` | Desenha um frame e sai (útil em script/CI); dump completo, sem recorte |
| `--interval N` | Segundos entre frames (default: 1) |
| `--no-color` | Desliga ANSI |
| `--color` | Força ANSI mesmo sem terminal (teste, arquivo) |
| `RALPH_WATCH_COLS` | Fixa a largura, para terminal que não reporta |
| `RALPH_WATCH_LINES` | Fixa a altura; com `--once` também liga a janela rolante |

Com `--dashboard`, as linhas de log do ralph vão para `.phases/logs/ralph.log` (o painel é dono da tela) e o relatório final é impresso no terminal ao sair. Sem o `ralph-watch.sh` ao lado do `ralph.sh`, o `--dashboard` avisa e segue no modo de log — o `ralph.sh` continua sendo copiável sozinho para outro repositório.

No perfil security as tasks são os checks de auditoria: um check com achado aparece como `⚑ Achado` e conta como processado, e o bloco PROGRESSO mostra a contagem de achados (`Achados:`) no lugar do comando de teste, mais quantas fases foram reaproveitadas do store.


### Contrato de formato do input

Validado no preflight:

- ≥ 1 heading `## Phase N: <título>`
- Nenhum heading `## Phase ...` fora desse formato (heading torto some silenciosamente do run — o preflight aborta antes de gastar tokens)
- Sub-fases em `### Phase N.M:` (não viram sessão própria)
- Qualquer outro `## ` encerra a captura da fase anterior

## Agentes

Os comandos são **roteadores finos** — todo conhecimento de template vive nos agentes:

| Agente | Pipeline | Papel |
|---|---|---|
| `specifier` | `/plan` §5 | Descrição confirmada + ACs → SPEC.md formal (GEARS, RIGID/FLEXIBLE) |
| `clarifier` | `/plan` §6 | QA adversarial de requisitos: analisa ambiguidades, resolve com as respostas do dev |
| `planner` | `/plan` §7 | SPEC → PLAN.md + PHASES.md + contratos; read-only sobre o código |
| `ai-context-inspector` | `/ai-context` §3 | Varredura read-only do repo → digest estruturado |
| `ai-context-core` | `/ai-context` §4 | Digest → `AGENTS.md` + `CLAUDE.md` |
| `ai-context-docs` | `/ai-context` §4 | Digest → 8 arquivos `docs/agents/*.md` |
| `security-recon` | `/security:recon` §4 | Mapa do ciclo de vida da requisição (`LIFECYCLE.md`) + `enumerate.sh` e `deps-audit.sh` read-only; mapeia, nunca julga |
| `security-surface` | `/security:recon` §7, §10 | Enumeração → `SURFACE.md` + `ACCESS.md`; aplica as respostas do CP1 in-place; adiciona o item de advisories a um inventário existente |
| `security-sandbox` | `/security:sandbox` | Autora o sandbox (`sandbox.sh`, `compose.yaml`, env, personas) + `SANDBOX.md` |
| `security-triage` | `/security:triage` §3 | Inventário da triagem → `REPORT.md`: achados agrupados por causa raiz, severidade com critério escrito; nunca decide, nunca inventa achado |
| `security-fixplan` | `/security:triage` §5 | Fixes decididos → `FIXES.md`: uma fase por causa raiz, teste de regressão do PoC primeiro, correção mínima; só planeja |

Os dois writers de `/ai-context` rodam em paralelo (arquivos disjuntos, digest read-only).

## Estrutura do repositório

```
.claude-plugin/plugin.json     manifest do plugin
commands/
  init.md                      /init (roteador diagnóstico)
  init/                        /init:project-description, user-stories,
                               database-schema, project-phases
  plan.md                      /plan (roteador do pipeline de planejamento)
  ai-context.md                /ai-context (roteador da árvore de contexto)
  security/recon.md            /security:recon (auditoria de segurança, etapa 1)
  security/sandbox.md          /security:sandbox (auditoria de segurança, etapa 2)
  security/triage.md           /security:triage (auditoria de segurança, etapa 4)
agents/                        specifier, clarifier, planner,
                               ai-context-{inspector,core,docs},
                               security-{recon,surface,sandbox,triage,fixplan}
scripts/
  ralph.sh                     orquestrador de execução por fases
  ralph-watch.sh               painel ao vivo do run (lê .phases/state/)
  test-ralph.sh                suite red/green do ralph com engine mock
  kiro-install.sh              instala o harness no Kiro CLI (skills + agents)
  test-kiro-install.sh         suite red/green do instalador do Kiro
  check-init-drift.sh          guarda contra drift textual das regras
                               duplicadas nos comandos init
  check-shell.sh               bash -n + shellcheck em scripts/*.sh
  check-surface.sh             gate mecânico do inventário de segurança
                               (SURFACE.md + ACCESS.md x enumeração)
  test-check-surface.sh        suite red/green do check-surface.sh
  check-sandbox.sh             gate mecânico do sandbox de auditoria
                               (estático, --live, --approve)
  test-check-sandbox.sh        suite red/green do check-sandbox.sh (docker fake)
  check-triage.sh              gate mecânico da triagem (collect, report,
                               decisions, fixes)
  test-check-triage.sh         suite red/green do check-triage.sh
docs/plans/                    planos de hardening internos do harness
```

## Desenvolvimento

```bash
scripts/test-ralph.sh        # suite do ralph.sh — binários fake `claude`/`codex`/`kiro-cli`
                             # no PATH, zero rede, zero token; exit 0 = verde
scripts/test-ralph.sh <caso> # roda um caso específico
scripts/test-kiro-install.sh   # suite do kiro-install.sh — destino temporário, zero rede;
                               # valida os agents gerados com kiro-cli quando instalado
scripts/test-check-surface.sh  # suite do check-surface.sh — uma mutação por caso,
                               # roda uma vez por awk disponível (gawk, mawk, busybox)
scripts/test-check-sandbox.sh  # suite do check-sandbox.sh — `docker` fake no PATH, zero rede
scripts/test-check-triage.sh   # suite do check-triage.sh — fixtures sintéticas, roda uma vez por awk (gawk, mawk)
scripts/check-shell.sh       # bash -n em todos os scripts + shellcheck se disponível
scripts/check-init-drift.sh  # âncoras verbatim das regras compartilhadas dos init:*
```

Sobre o `check-init-drift.sh`: os quatro `commands/init/*.md` **inlinam de propósito** as mesmas regras de entrevista, idioma, re-run e staleness — comandos de plugin precisam ser auto-contidos em runtime (executam dentro do projeto do desenvolvedor, onde a raiz do plugin não é alcançável via `@`-includes). O custo dessa duplicação é drift silencioso; o script torna o drift barulhento.

## Princípios de design

- **Roteadores finos, agentes donos do conteúdo** — comandos orquestram, verificam artefatos em disco e reportam; nunca autoram SPEC/PLAN/docs.
- **Confie, mas verifique** — todo artefato entregue por agente é validado mecanicamente (existência, headings, contagens) pelo roteador.
- **Realidade ≠ intenção** — `/ai-context` documenta só o implementado; `.spec/` é invisível para ele. A cadeia `.spec/` documenta a intenção.
- **Sem escrita em git pelos comandos** — o desenvolvedor revisa com `git diff` e commita manualmente. O único que commita é o `ralph.sh`, por design (um commit por fase validada).
- **Sem segredos** — `.env` nunca é lido; nomes de variáveis vêm de `.env.example`.
- **Staleness explícita, nunca bloqueante** — stamps sha256 detectam insumos desatualizados; a decisão é sempre do desenvolvedor.
