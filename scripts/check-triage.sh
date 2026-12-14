#!/usr/bin/env bash
#
# check-triage.sh — mecanica da triagem de seguranca (/security:triage).
#
# Tudo o que a triagem decide por regra, sem julgamento de agente:
#
#   collect    SURFACE.md + audit/results/phase-NN.tsv (9 colunas) + DECISIONS.tsv
#              -> triage/inventory.tsv: um achado por linha, com o estado
#   report     gate do REPORT.md (texto do agente security-triage, gravado pelo router)
#   decisions  aplica triage/answers.tsv (respostas do CP3) em DECISIONS.tsv
#   fixes      gate do FIXES.md (escrito pelo agente security-fixplan)
#
# Chave estavel de check (ckey) — IGUAL a do ralph.sh (perfil security):
#   item  = linha "- [ ] <ID> — <resto>" dentro de "## Phase N:" (ID G|E|F<n>)
#   sig   = E: conteudo do primeiro trecho entre crases de <resto>, sem crases
#           G/F: <resto> sem espacos nas pontas e cada sequencia de espacos
#           reduzida a um espaco (crases mantidas)
#   S     = "<letra>|<sig>"; percorrendo os itens na ordem do documento, a
#           k-esima ocorrencia (k >= 2) de um mesmo S usa S + "#" + k
#           (ex: "G|bearer VirguIA#2"); a primeira mantem S puro
#   ckey  = 16 primeiros hex de sha256(S)
#   owasp normalizado = tokens A\d\d unicos, ordenados, unidos por "+" ("-" se
#   vazio); fkey (chave do achado) = ckey "/" owasp (ex: a69450bda8777a40/A07)
#   IDs renumeram quando o recon roda de novo; a ckey nao.
#
# Estado de cada achado no inventory (primeira regra que casar, por fkey):
#   sem decisao                                     -> new
#   accept|false-positive e deps_hash igual          -> carried
#   accept|false-positive e deps_hash diferente      -> revalidate
#   fix e deps_hash igual                            -> pending-fix
#   fix e deps_hash diferente                        -> revalidate
#   investigate                                      -> revalidate
#   (decisao ja com status=resolved e o achado voltou -> revalidate)
#   resolved: decisao open cuja ckey esta numa fase auditada com CLEAN|NA ou
#   com o achado em outro owasp.
# Fase auditada = results de 9 colunas cujos ID e ckey batem, linha a linha,
# com os itens da fase. Senao "stale" (outro SURFACE ou formato antigo de 4
# colunas); sem arquivo = "missing".
#
# REPORT.md: 7 secoes "##" nesta ordem — Resumo, Causas raiz, Dependências,
# Decisões herdadas, Resolvidos, Limites, Checklist manual. Dependências: com
# o item de advisories no SURFACE.md (linha do item contem
# `.spec/security/audit/deps/`) a secao cita o ID atual dele; sem o item, diz
# "Auditoria de dependências não executada." (tabela e alcance: self-check do
# agente).
#
# Uso:  scripts/check-triage.sh collect|report|decisions|fixes [dir]
#       (dir default .spec/security; TRIAGE_TODAY=AAAA-MM-DD fixa a data)
# Exit: 0 = ok; 1 = contrato violado (uma linha "ERRO: " por erro);
#       2 = uso errado / pre-condicao ausente.
# A ultima linha e sempre "SUMMARY ..." (estavel para consumo por maquina).
# So escreve em <dir>/triage/ e <dir>/DECISIONS.tsv. Nunca le segredos.

set -uo pipefail
export LC_ALL=C

MODE="${1:-}"
DIR="${2:-.spec/security}"
# awk le "a=b" em ARGV como atribuicao; "./" no comeco impede.
case "$DIR" in /*) ;; *) DIR="./$DIR" ;; esac

SURFACE="$DIR/SURFACE.md"
AUDIT="$DIR/audit"
TRIAGE="$DIR/triage"
INV="$TRIAGE/inventory.tsv"
ANSWERS="$TRIAGE/answers.tsv"
DECISIONS="$DIR/DECISIONS.tsv"
REPORT="$DIR/REPORT.md"
FIXES="$DIR/FIXES.md"

DEC_HEADER=$'# fkey\tdecision\treason\tdecided_at\tdeps_hash\tverdict_at_decision\trc\tstatus'

ERRS=0
SCR=""
declare -A SUM=()

cleanup() { if [ -n "$SCR" ]; then rm -rf "$SCR"; fi; }
trap cleanup EXIT

err() { echo "ERRO: $1"; ERRS=$((ERRS + 1)); }

summary() {
  case "$MODE" in
    collect)
      echo "SUMMARY phases=${SUM[phases]:-0} audited=${SUM[audited]:-0} stale=${SUM[stale]:-0} missing=${SUM[missing]:-0} new=${SUM[new]:-0} revalidate=${SUM[revalidate]:-0} pending_fix=${SUM[pending_fix]:-0} carried=${SUM[carried]:-0} resolved=${SUM[resolved]:-0}" ;;
    report)
      echo "SUMMARY rcs=${SUM[rcs]:-0} critical=${SUM[critical]:-0} high=${SUM[high]:-0} medium=${SUM[medium]:-0} low=${SUM[low]:-0} info=${SUM[info]:-0} errors=$ERRS" ;;
    decisions)
      echo "SUMMARY decided=${SUM[decided]:-0} fix=${SUM[fix]:-0} accept=${SUM[accept]:-0} false_positive=${SUM[false_positive]:-0} investigate=${SUM[investigate]:-0} resolved=${SUM[resolved]:-0} errors=$ERRS" ;;
    fixes)
      echo "SUMMARY phases=${SUM[phases]:-0} fkeys=${SUM[fkeys]:-0} errors=$ERRS" ;;
    *)
      echo "SUMMARY errors=$ERRS" ;;
  esac
}

# Pre-condicao ausente / uso errado: exit 2.
pre() { err "$1"; summary; exit 2; }

finish() {
  echo
  if [ "$ERRS" -eq 0 ]; then echo "OK: $1"; else echo "FALHA: $ERRS erro(s)."; fi
  summary
  [ "$ERRS" -eq 0 ] && exit 0
  exit 1
}

sha16() { sha256sum < "$1" | cut -c1-16; }

# Area temporaria dentro de triage/ (o script nao escreve fora dela).
scratch() {
  mkdir -p "$TRIAGE" 2> /dev/null || pre "nao foi possivel criar $TRIAGE"
  SCR=$(mktemp -d "$TRIAGE/.tmp.XXXXXX") || pre "nao foi possivel criar area temporaria em $TRIAGE"
}

# Funcoes awk comuns (gawk e mawk; sem extensoes).
AWK_LIB='
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function ishex16(s) { return length(s) == 16 && s ~ /^[0-9a-f]+$/ }
function normow(s,    n, seen, a, i, j, x, out) {
  n = 0
  while (match(s, /A[0-9][0-9]/)) {
    x = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
    if (!(x in seen)) { seen[x] = 1; a[++n] = x }
  }
  for (i = 2; i <= n; i++) { x = a[i]; j = i - 1; while (j >= 1 && a[j] > x) { a[j + 1] = a[j]; j-- } a[j + 1] = x }
  out = ""
  for (i = 1; i <= n; i++) out = out (i > 1 ? "+" : "") a[i]
  return (n > 0) ? out : "-"
}
function isfkey(s,    p, ow) {
  p = index(s, "/")
  if (p == 0) return 0
  ow = substr(s, p + 1)
  return ishex16(substr(s, 1, p - 1)) && ow != "" && normow(ow) == ow
}
function unbt(s) { s = trim(s); if (length(s) >= 2 && s ~ /^`.*`$/) s = substr(s, 2, length(s) - 2); return trim(s) }
function rank(s) { return s == "critical" ? 5 : s == "high" ? 4 : s == "medium" ? 3 : s == "low" ? 2 : s == "info" ? 1 : 0 }
'

# ---------------------------------------------------------------------------
# DECISIONS.tsv: valida e despeja as linhas (sem cabecalho) em $SCR/dec.tsv
# ---------------------------------------------------------------------------

load_decisions() {
  : > "$SCR/dec.tsv"
  [ -f "$DECISIONS" ] || return 0
  CT_HDR="$DEC_HEADER" CT_OUT="$SCR/dec.tsv" awk "$AWK_LIB"'
    function e(m) { print "ERR\tDECISIONS.tsv:" NR ": " m; bad = 1 }
    BEGIN {
      FS = "\t"; out = ENVIRON["CT_OUT"]
      split("fix accept false-positive investigate", t, " "); for (i in t) DECV[t[i]] = 1
      split("CLEAN NA CONFIRMED SUSPECT REJECTED", t, " "); for (i in t) VERD[t[i]] = 1
    }
    { sub(/\r$/, "") }
    NR == 1 { if ($0 != ENVIRON["CT_HDR"]) e("linha 1 deve ser o cabecalho \"# fkey<TAB>decision<TAB>reason<TAB>decided_at<TAB>deps_hash<TAB>verdict_at_decision<TAB>rc<TAB>status\""); next }
    $0 == "" { next }
    {
      bad = 0
      if (NF != 8) { e(NF " coluna(s), esperado 8"); next }
      if (!isfkey($1)) e("fkey fora do formato \"" $1 "\"")
      else if ($1 in SEEN) e("fkey duplicado " $1)
      if (!($2 in DECV)) e("decision fora do vocabulario \"" $2 "\"")
      if ($3 == "") e("reason vazio (use -)")
      else if (($2 == "accept" || $2 == "false-positive") && $3 == "-") e($2 " exige motivo")
      if ($4 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) e("decided_at fora do formato AAAA-MM-DD \"" $4 "\"")
      if (!ishex16($5)) e("deps_hash fora do formato (16 hex) \"" $5 "\"")
      if (!($6 in VERD)) e("verdict_at_decision fora do vocabulario \"" $6 "\"")
      if ($7 == "") e("rc vazio")
      if ($8 != "open" && $8 != "resolved") e("status fora do vocabulario \"" $8 "\" (open|resolved)")
      SEEN[$1] = 1
      if (!bad) print > out
    }
  ' "$DECISIONS" > "$SCR/dec.err" || pre "falha interna (awk) ao ler $DECISIONS"
  local line
  while IFS= read -r line; do err "${line#ERR$'\t'}"; done < "$SCR/dec.err"
}

# ---------------------------------------------------------------------------
# inventory.tsv: pre-condicao dos modos report/decisions/fixes
# ---------------------------------------------------------------------------

check_inventory() {
  [ -f "$INV" ] || pre "$INV nao existe — rode: check-triage.sh collect"
  local first="" bad
  IFS= read -r first < "$INV" || true
  [[ "$first" =~ ^#\ inventory\ v1\ surface:[0-9a-f]{16}$ ]] || pre "$INV: cabecalho invalido — rode collect de novo"
  bad=$(awk "$AWK_LIB"'
    BEGIN { FS = "\t"; split("new revalidate pending-fix carried resolved", t, " "); for (i in t) ST[t[i]] = 1 }
    NR == 1 || /^#/ { next }
    NF != 13 || !isfkey($1) || !($2 in ST) { print NR; exit }
  ' "$INV") || pre "falha interna (awk) ao ler $INV"
  [ -z "$bad" ] || pre "$INV: linha $bad corrompida — rode collect de novo"
}

# ---------------------------------------------------------------------------
# Gate do REPORT.md. Despeja em $SCR/report.out:
#   ERR <msg> | RC <id> <titulo> <sev> | MEM <fkey> <id> | SUM <rcs> <c> <h> <m> <l> <i>
# ---------------------------------------------------------------------------

report_gate() {
  CT_INV="$INV" CT_INVSHA="$(sha16 "$INV")" CT_SURF="$SURFACE" awk "$AWK_LIB"'
    function err(m) { print "ERR\t" m }
    function close_rc(    k, n, t, i, fk, nm, MB, conf, hasc, hass, wantc, GOT, tok, badow, ow, o, m, j, need) {
      if (!inrc) return
      inrc = 0
      for (k = 1; k <= 8; k++) {
        if (k == 7) continue
        if (!(k in FSEEN)) err(rcid ": falta o campo \"- " FN[k] ":\"")
        else if (FV[k] == "") err(rcid ": campo \"- " FN[k] ":\" vazio")
      }
      if (badorder) err(rcid ": campos fora da ordem (Achados, Confiança, OWASP, Causa, Impacto, Exploração, Evidência, Correção sugerida)")
      nm = 0
      if (1 in FSEEN) {
        n = split(FV[1], t, ",")
        for (i = 1; i <= n; i++) {
          fk = unbt(t[i])
          if (fk == "") continue
          if (!isfkey(fk)) { err(rcid ": Achados: fkey fora do formato \"" fk "\""); continue }
          if (fk in MEMBER) { err(rcid ": Achados: " fk " ja aparece em " MEMBER[fk] " (cada achado em exatamente um RC)"); continue }
          if (!(fk in IS)) { err(rcid ": Achados: " fk " nao existe no inventory.tsv"); continue }
          if (!(fk in TRI)) { err(rcid ": Achados: " fk " tem state " IS[fk] " — so new|revalidate|pending-fix entram em causa raiz"); continue }
          MEMBER[fk] = rcid; MB[++nm] = fk
          print "MEM\t" fk "\t" rcid
        }
      }
      if ((2 in FSEEN) && FV[2] != "") {
        conf = FV[2]
        if (conf != "confirmed" && conf != "suspect" && conf != "rejected") err(rcid ": Confiança fora do vocabulario \"" conf "\" (confirmed|suspect|rejected)")
        else if (nm > 0) {
          hasc = 0; hass = 0
          for (i = 1; i <= nm; i++) { if (IV[MB[i]] == "CONFIRMED") hasc = 1; else if (IV[MB[i]] == "SUSPECT") hass = 1 }
          wantc = hasc ? "confirmed" : (hass ? "suspect" : "rejected")
          if (conf != wantc) err(rcid ": Confiança \"" conf "\" difere da recomputada \"" wantc "\" (confirmed se algum membro CONFIRMED, senao suspect se algum SUSPECT, senao rejected)")
        }
      }
      if ((3 in FSEEN) && FV[3] != "") {
        n = split(FV[3], t, ","); badow = 0
        for (i = 1; i <= n; i++) {
          tok = trim(t[i])
          if (tok ~ /^A[0-9][0-9]$/) GOT[tok] = 1
          else if (!(n == 1 && tok == "-")) badow = 1
        }
        if (badow) err(rcid ": OWASP fora do formato \"A01[, A05]\": " FV[3])
        for (i = 1; i <= nm; i++) {
          ow = IO[MB[i]]
          if (ow == "-") continue
          m = split(ow, o, "[+]")
          for (j = 1; j <= m; j++) if (!(o[j] in GOT)) err(rcid ": OWASP nao contem " o[j] " de " MB[i])
        }
      }
      need = 0
      for (i = 1; i <= nm; i++) if (IE[MB[i]] != "-" || IP[MB[i]] != "-") need = 1
      if (need) {
        if (!(7 in FSEEN)) err(rcid ": falta o campo \"- Evidência:\" (algum membro tem evidencia ou poc)")
        else for (i = 1; i <= nm; i++) {
          if (IE[MB[i]] != "-" && !index(FV[7], IE[MB[i]])) err(rcid ": Evidência nao cita " IE[MB[i]] " (" MB[i] ")")
          if (IP[MB[i]] != "-" && !index(FV[7], IP[MB[i]])) err(rcid ": Evidência nao cita " IP[MB[i]] " (" MB[i] ")")
        }
      } else if ((7 in FSEEN) && FV[7] == "") err(rcid ": campo \"- Evidência:\" vazio")
    }
    # id citado como palavra (G53 nao casa G530 nem XG53)
    function cites(txt, id,    p, b, a) {
      while ((p = index(txt, id)) > 0) {
        b = (p > 1) ? substr(txt, p - 1, 1) : ""
        a = substr(txt, p + length(id), 1)
        if (b !~ /[A-Za-z0-9]/ && a !~ /[0-9]/) return 1
        txt = substr(txt, p + length(id))
      }
      return 0
    }
    BEGIN {
      inv = ENVIRON["CT_INV"]; want = ENVIRON["CT_INVSHA"]
      # item de advisories no SURFACE.md: item de fase cuja linha cita a saida
      # do deps-audit.sh. Sem SURFACE.md legivel a regra de Dependências so
      # exige secao nao vazia.
      surf = ENVIRON["CT_SURF"]; NDEP = 0; inph = 0
      while ((r = (getline l < surf)) > 0) {
        sub(/\r$/, "", l)
        if (l ~ /^##[ \t]/) { inph = (l ~ /^##[ \t]+Phase[ \t]+[0-9]+:/); continue }
        if (inph && l ~ /^[ \t]*- \[[ xX]\] [GEF][0-9]+ / && index(l, "`.spec/security/audit/deps/`")) {
          id = l; sub(/^[ \t]*- \[[ xX]\] /, "", id); sub(/ .*$/, "", id)
          DEPID[++NDEP] = id
        }
      }
      HASURF = (r == 0)
      close(surf)
      while ((getline l < inv) > 0) {
        if (l ~ /^#/) continue
        split(l, c, "\t")
        fk = c[1]; IS[fk] = c[2]; IV[fk] = c[3]; IO[fk] = c[7]; IE[fk] = c[8]; IP[fk] = c[9]; IDC[fk] = c[11]
        if (c[2] == "new" || c[2] == "revalidate" || c[2] == "pending-fix") { TRI[fk] = 1; TORD[++NTRI] = fk }
        else if (c[2] == "carried") { CAR[fk] = 1; CORD[++NCAR] = fk }
        else if (c[2] == "resolved") { RES[fk] = 1; RORD[++NRES] = fk }
      }
      close(inv)
      split("Resumo|Causas raiz|Dependências|Decisões herdadas|Resolvidos|Limites|Checklist manual", SECN, "[|]")
      for (i = 1; i <= 7; i++) SECI[SECN[i]] = i
      split("Achados|Confiança|OWASP|Causa|Impacto|Exploração|Evidência|Correção sugerida", FN, "[|]")
      for (i = 1; i <= 8; i++) FI[FN[i]] = i
      SEVR["critical"] = 1; SEVR["high"] = 1; SEVR["medium"] = 1; SEVR["low"] = 1; SEVR["info"] = 1
      sec = 0; lastsec = 0; nrc = 0; lastrank = 99; inrc = 0
    }
    { sub(/[ \t\r]+$/, "") }
    NR == 1 { if ($0 !~ /^# Security Report: ./) err("linha 1 deve ser \"# Security Report: <projeto>\""); next }
    NR == 2 {
      if ($0 !~ /^<!-- Generated by \/security:triage — inventory:sha256:[0-9a-f]+ -->$/) {
        err("linha 2 deve ser o carimbo \"<!-- Generated by /security:triage — inventory:sha256:" want " -->\"")
      } else {
        s = $0; sub(/^.*inventory:sha256:/, "", s); sub(/ -->$/, "", s)
        if (s != want) err("carimbo inventory:sha256:" s " nao confere com o inventory.tsv atual (" want ") — o REPORT.md foi escrito sobre outro inventario")
      }
      next
    }
    /^##[ \t]/ || $0 == "##" {
      close_rc()
      h = $0; sub(/^##[ \t]*/, "", h)
      if (!(h in SECI)) { err("secao nao permitida: " $0); sec = -1; next }
      i = SECI[h]
      if (i in SEENSEC) { err("secao duplicada: ## " h); sec = -1; next }
      SEENSEC[i] = 1
      if (i < lastsec) err("secao fora de ordem: ## " h " (ordem: Resumo, Causas raiz, Dependências, Decisões herdadas, Resolvidos, Limites, Checklist manual)")
      if (i > lastsec) lastsec = i
      sec = i
      next
    }
    sec == 2 && /^###[ \t]/ {
      close_rc()
      nrc++; inrc = 1; badorder = 0; lastk = 0
      split("", FSEEN); split("", FV); cur = 0
      wid = sprintf("RC%02d", nrc)
      if ($0 !~ /^### RC[0-9][0-9]+: .+ \(severity: [^)]*\)$/) {
        err("heading de causa raiz fora do formato \"### RC<nn>: <titulo> (severity: <s>)\": " $0)
        rcid = wid
        next
      }
      rcid = $0; sub(/^### /, "", rcid); sub(/:.*$/, "", rcid)
      sev = $0; sub(/^.*\(severity: /, "", sev); sub(/\)$/, "", sev)
      title = $0; sub(/^### RC[0-9]+: /, "", title); sub(/ \(severity: [^)]*\)$/, "", title); gsub(/\t/, " ", title)
      if (rcid != wid) err(rcid ": numeracao deve ser RC01, RC02... sem buraco (esperado " wid ")")
      if (!(sev in SEVR)) err(rcid ": severity fora do vocabulario \"" sev "\" (critical|high|medium|low|info)")
      else {
        if (rank(sev) > lastrank) err(rcid ": fora da ordem de severidade (critical > high > medium > low > info)")
        lastrank = rank(sev); RCC[sev]++
      }
      print "RC\t" rcid "\t" title "\t" sev
      next
    }
    sec == 2 && inrc {
      if ($0 ~ /^- [^:]+:/) {
        lab = $0; sub(/^- /, "", lab); sub(/:.*$/, "", lab)
        if (lab in FI) {
          k = FI[lab]
          if (k in FSEEN) { err(rcid ": campo \"- " lab ":\" repetido"); cur = 0; next }
          v = $0; sub(/^- [^:]+:/, "", v)
          FSEEN[k] = 1; FV[k] = trim(v); cur = k
          if (k < lastk) badorder = 1
          lastk = k
          next
        }
      }
      if (cur && $0 != "") FV[cur] = trim(FV[cur] " " trim($0))
      next
    }
    sec == 1 || sec == 6 || sec == 7 { if ($0 ~ /[^ \t]/) BODY[sec]++; next }
    sec == 3 {
      if ($0 ~ /[^ \t]/) { BODY[3]++; DEPTXT = DEPTXT "\n" $0 }
      if ($0 ~ /^\|[ \t]*Advisory[ \t]*\|/ && $0 != "| Advisory | Pacote@versão | Alcance | Motivo | Causa raiz |")
        err("Dependências: cabecalho da tabela deve ser \"| Advisory | Pacote@versão | Alcance | Motivo | Causa raiz |\": " $0)
      next
    }
    sec == 4 {
      if ($0 ~ /^- /) {
        BODY[4]++
        s = substr($0, 3); p = index(s, " — ")
        if (p == 0) { err("Decisões herdadas: item fora do formato \"- <fkey> — <decisao>: <motivo>\": " $0); next }
        fk = unbt(substr(s, 1, p - 1)); rest = substr(s, p + 5)
        if (!(fk in CAR)) { err("Decisões herdadas: " fk " nao e carried no inventory.tsv"); next }
        if (fk in L3) { err("Decisões herdadas: " fk " repetido"); next }
        L3[fk] = 1
        d = rest; sub(/:.*$/, "", d); d = trim(d)
        if (index(rest, ":") == 0 || d != IDC[fk]) err("Decisões herdadas: " fk " deve trazer a decisao anterior \"" IDC[fk] ": <motivo>\"")
      } else if (trim($0) == "Nenhuma.") NONE3 = 1
      next
    }
    sec == 5 {
      if ($0 ~ /^- /) {
        BODY[5]++
        s = substr($0, 3); p = index(s, " — ")
        if (p == 0 || trim(substr(s, p + 5)) == "") { err("Resolvidos: item fora do formato \"- <fkey> — <resumo>\": " $0); next }
        fk = unbt(substr(s, 1, p - 1))
        if (!(fk in RES)) { err("Resolvidos: " fk " nao e resolved no inventory.tsv"); next }
        if (fk in L4) { err("Resolvidos: " fk " repetido"); next }
        L4[fk] = 1
      } else if (trim($0) == "Nenhum.") NONE4 = 1
      next
    }
    END {
      close_rc()
      for (i = 1; i <= 7; i++) if (!(i in SEENSEC)) err("falta a secao \"## " SECN[i] "\"")
      if ((1 in SEENSEC) && !BODY[1]) err("secao \"## Resumo\" vazia")
      if ((3 in SEENSEC) && !BODY[3]) err("secao \"## Dependências\" vazia")
      else if ((3 in SEENSEC) && HASURF) {
        if (NDEP > 0) {
          for (i = 1; i <= NDEP; i++) if (!cites(DEPTXT, DEPID[i])) err("Dependências: nao cita " DEPID[i] " (item de advisories do SURFACE.md)")
        } else if (!index(DEPTXT, "Auditoria de dependências não executada."))
          err("Dependências: SURFACE.md sem item de advisories — a secao deve dizer \"Auditoria de dependências não executada.\"")
      }
      if ((6 in SEENSEC) && !BODY[6]) err("secao \"## Limites\" vazia")
      if ((7 in SEENSEC) && !BODY[7]) err("secao \"## Checklist manual\" vazia")
      for (i = 1; i <= NTRI; i++) if (!(TORD[i] in MEMBER)) err(TORD[i] " (" IS[TORD[i]] ") nao aparece em nenhum \"- Achados:\"")
      for (i = 1; i <= NCAR; i++) if (!(CORD[i] in L3)) err("Decisões herdadas: falta " CORD[i] " (carried)")
      for (i = 1; i <= NRES; i++) if (!(RORD[i] in L4)) err("Resolvidos: falta " RORD[i] " (resolved)")
      if ((4 in SEENSEC) && NCAR == 0 && !NONE3) err("Decisões herdadas: nenhum carried — a secao deve dizer \"Nenhuma.\"")
      if ((5 in SEENSEC) && NRES == 0 && !NONE4) err("Resolvidos: nenhum resolved — a secao deve dizer \"Nenhum.\"")
      printf "SUM\t%d\t%d\t%d\t%d\t%d\t%d\n", nrc, RCC["critical"], RCC["high"], RCC["medium"], RCC["low"], RCC["info"]
    }
  ' "$REPORT" > "$SCR/report.out" || pre "falha interna (awk) no gate do REPORT.md"
  awk -F'\t' '$1 == "RC" { print $2 "\t" $3 "\t" $4 }' "$SCR/report.out" > "$SCR/rc.tsv"
  awk -F'\t' '$1 == "MEM" { print $2 "\t" $3 }' "$SCR/report.out" > "$SCR/mem.tsv"
}

# Erros do gate do report, com prefixo opcional.
report_errors() {
  local prefix="$1" line
  while IFS= read -r line; do
    err "$prefix${line#ERR$'\t'}"
  done < <(grep '^ERR' "$SCR/report.out")
  return 0
}

# ---------------------------------------------------------------------------
# collect
# ---------------------------------------------------------------------------

mode_collect() {
  [ -f "$SURFACE" ] || pre "$SURFACE nao existe"
  scratch
  mkdir -p "$SCR/sig"

  # 1. itens de cada fase (mesmo recorte do split_phases do ralph) + S por item
  CT_SIG="$SCR/sig" awk '
    BEGIN { sdir = ENVIRON["CT_SIG"]; np = 0; k = 0; inph = 0 }
    /^##[ \t\n\r\f\v]/ {
      if ($0 ~ /^##[ \t\r\f\v]+Phase[ \t\r\f\v]+[0-9]+:/) {
        num = $0; sub(/^##[ \t\r\f\v]+Phase[ \t\r\f\v]+/, "", num); sub(/:.*$/, "", num)
        np++; inph = 1; pos = 0
        print "P\t" np "\t" (num + 0)
      } else inph = 0
      next
    }
    !inph { next }
    /^[ \t\r\f\v]*- \[[ xX]\] [GEF][0-9]+ / {
      line = $0; sub(/^[ \t\r\f\v]*- \[[ xX]\] /, "", line)
      id = line; sub(/ .*$/, "", id)
      rest = substr(line, length(id) + 1)
      # Mesma regra do sec_scan_surface do ralph.sh (quem grava a ckey nos
      # results): tira o espaco inicial e o travessao (3 bytes em UTF-8) se
      # houver; E sem trecho entre crases cai na regra de G/F.
      sub(/^[ \t\n\r\f\v]+/, "", rest)
      if (substr(rest, 1, 3) == "—") rest = substr(rest, 4)
      L = substr(id, 1, 1)
      if (L == "E" && match(rest, /`[^`]*`/)) {
        sig = substr(rest, RSTART + 1, RLENGTH - 2)
      } else {
        sig = rest; gsub(/[ \t\n\r\f\v]+/, " ", sig); sub(/^ /, "", sig); sub(/ $/, "", sig)
      }
      # S repetido no documento: a k-esima ocorrencia (k >= 2) ganha "#k"
      S = L "|" sig
      if (++OCC[S] > 1) S = S "#" OCC[S]
      k++; pos++
      f = sdir "/" k
      printf "%s", S > f
      close(f)
      print "I\t" np "\t" pos "\t" id "\t" k
    }
  ' "$SURFACE" > "$SCR/surf.raw" || pre "falha interna (awk) ao ler $SURFACE"

  local nitems nph
  nph=$(awk -F'\t' '$1 == "P"' "$SCR/surf.raw" | wc -l | tr -d ' ')
  nitems=$(awk -F'\t' '$1 == "I"' "$SCR/surf.raw" | wc -l | tr -d ' ')
  [ "$nph" -gt 0 ] || pre "$SURFACE sem nenhum heading \"## Phase N: <titulo>\""

  # 2. ckey em lote: um sha256sum para todos os itens
  : > "$SCR/hash.txt"
  if [ "$nitems" -gt 0 ]; then
    (cd "$SCR/sig" && seq 1 "$nitems" | xargs sha256sum --) > "$SCR/hash.txt" \
      || pre "falha ao calcular as ckeys (sha256sum)"
  fi

  # 3. decisoes anteriores
  load_decisions
  if [ "$ERRS" -gt 0 ]; then finish "inventario"; fi

  # 4. fases x results x decisoes -> linhas do inventario
  CT_SURF="$SCR/surf.raw" CT_HASH="$SCR/hash.txt" CT_DEC="$SCR/dec.tsv" CT_AUDIT="$AUDIT" awk "$AWK_LIB"'
    function emit(fk, s, p, i, ow,    ev, pc) {
      ev = RE[p, i]; if (ev != "-") ev = "audit/" ev
      pc = RP[p, i]; if (pc != "-") pc = "audit/" pc
      print "ROW\t" fk "\t" s "\t" RV[p, i] "\t" RSH[p, i] "\t" PNUM[p] "\t" IID[p, i] "\t" ow "\t" ev "\t" pc "\t" RH[p, i] "\t" ((fk in DD) ? DD[fk] : "-") "\t" (((fk in DD) && DR[fk] != "") ? DR[fk] : "-") "\t" ((RN[p, i] != "") ? RN[p, i] : "-")
      CNT[s]++
    }
    function badpath(s) { return s == "" || (s != "-" && (s ~ /^\// || index(s, ".."))) }
    BEGIN {
      split("CLEAN NA CONFIRMED SUSPECT REJECTED", t, " "); for (i in t) VERD[t[i]] = 1
      split("critical high medium low -", t, " "); for (i in t) SEV[t[i]] = 1
      hf = ENVIRON["CT_HASH"]
      while ((getline l < hf) > 0) { split(l, a, " "); H[a[2]] = substr(a[1], 1, 16) }
      close(hf)
      sf = ENVIRON["CT_SURF"]; NP = 0
      while ((getline l < sf) > 0) {
        split(l, a, "\t")
        if (a[1] == "P") { NP++; PNUM[NP] = a[3]; NIT[NP] = 0; SEENNUM[a[3]]++ }
        else { p = a[2]; i = ++NIT[p]; IID[p, i] = a[4]; ck = H[a[5]]; ICK[p, i] = ck }
      }
      close(sf)
      df = ENVIRON["CT_DEC"]
      while ((getline l < df) > 0) {
        split(l, a, "\t")
        fk = a[1]; DD[fk] = a[2]; DR[fk] = a[3]; DH[fk] = a[5]; DS[fk] = a[8]
        if (a[8] == "open") { ck = substr(fk, 1, 16); DCK[ck] = DCK[ck] " " fk }
      }
      close(df)
      audit = ENVIRON["CT_AUDIT"]

      for (p = 1; p <= NP; p++) {
        num = PNUM[p]; st = ""; why = ""
        # sem results a fase e missing; com results, numero de fase repetido
        # no SURFACE a torna stale
        if (SEENNUM[num] > 1) { st = "stale"; why = "numero de fase repetido no SURFACE.md" }
        f = audit "/results/phase-" sprintf("%02d", num) ".tsv"
        r = (getline l < f)
        if (r < 0) {
          st = "missing"
        } else {
          ok = 1; nl = 0
          while (r > 0) {
            sub(/\r$/, "", l)
            if (l != "") {
              nl++
              n = split(l, c, "\t")
              if (!ok) { }
              else if (n != 9) { ok = 0; why = (n == 4) ? "results no formato antigo (4 colunas) — o proximo run do ralph migra" : "results linha " nl ": " n " coluna(s), esperado 9" }
              else if (nl > NIT[p]) { ok = 0; why = "results com mais linhas que itens da fase" }
              else if (c[1] != IID[p, nl]) { ok = 0; why = "results linha " nl ": ID " c[1] " != " IID[p, nl] " do SURFACE.md" }
              else if (c[5] != ICK[p, nl]) { ok = 0; why = "results linha " nl " (" c[1] "): ckey difere — results de outro SURFACE.md" }
              else if (!(c[2] in VERD)) { ok = 0; why = "results linha " nl " (" c[1] "): veredito fora do vocabulario \"" c[2] "\"" }
              else if (!(c[7] in SEV)) { ok = 0; why = "results linha " nl " (" c[1] "): severity-hint fora do vocabulario \"" c[7] "\"" }
              else if (!ishex16(c[8])) { ok = 0; why = "results linha " nl " (" c[1] "): deps_hash fora do formato (16 hex)" }
              else if (badpath(c[3]) || badpath(c[9])) { ok = 0; why = "results linha " nl " (" c[1] "): evidencia/poc fora do formato (relativo a audit/ ou -)" }
              else { RV[p, nl] = c[2]; RE[p, nl] = c[3]; RN[p, nl] = c[4]; RO[p, nl] = normow(c[6]); RSH[p, nl] = c[7]; RH[p, nl] = c[8]; RP[p, nl] = c[9] }
            }
            r = (getline l < f)
          }
          close(f)
          if (ok && nl != NIT[p]) { ok = 0; why = "results com " nl " linha(s), a fase tem " NIT[p] " item(ns)" }
          if (st == "") st = ok ? "audited" : "stale"
        }
        print "PH\t" num "\t" st "\t" why
        if (st != "audited") continue
        for (i = 1; i <= NIT[p]; i++) {
          ck = ICK[p, i]; v = RV[p, i]
          if (v == "CONFIRMED" || v == "SUSPECT" || v == "REJECTED") {
            fk = ck "/" RO[p, i]
            if (!(fk in DD)) s = "new"
            else if (DS[fk] == "resolved") s = "revalidate"
            else if (DD[fk] == "accept" || DD[fk] == "false-positive") s = (DH[fk] == RH[p, i]) ? "carried" : "revalidate"
            else if (DD[fk] == "fix") s = (DH[fk] == RH[p, i]) ? "pending-fix" : "revalidate"
            else s = "revalidate"
            emit(fk, s, p, i, RO[p, i])
          }
          if (ck in DCK) {
            m = split(substr(DCK[ck], 2), L2, " ")
            for (j = 1; j <= m; j++)
              if (v == "CLEAN" || v == "NA" || L2[j] != ck "/" RO[p, i]) emit(L2[j], "resolved", p, i, substr(L2[j], 18))
          }
        }
      }
      printf "CNT\t%d\t%d\t%d\t%d\t%d\n", CNT["new"], CNT["revalidate"], CNT["pending-fix"], CNT["carried"], CNT["resolved"]
    }
  ' > "$SCR/collect.out" || pre "falha interna (awk) no collect"

  local tmp
  tmp=$(mktemp "$TRIAGE/.inventory.XXXXXX") || pre "nao foi possivel escrever em $TRIAGE"
  {
    printf '# inventory v1 surface:%s\n' "$(sha16 "$SURFACE")"
    awk -F'\t' '$1 == "ROW" { sub(/^ROW\t/, ""); print }' "$SCR/collect.out"
  } > "$tmp"
  mv -f "$tmp" "$INV" || pre "nao foi possivel gravar $INV"

  local cnt
  SUM[phases]="$nph"
  SUM[audited]=$(awk -F'\t' '$1 == "PH" && $3 == "audited"' "$SCR/collect.out" | wc -l | tr -d ' ')
  SUM[stale]=$(awk -F'\t' '$1 == "PH" && $3 == "stale"' "$SCR/collect.out" | wc -l | tr -d ' ')
  SUM[missing]=$(awk -F'\t' '$1 == "PH" && $3 == "missing"' "$SCR/collect.out" | wc -l | tr -d ' ')
  cnt=$(awk -F'\t' '$1 == "CNT" { print $2, $3, $4, $5, $6 }' "$SCR/collect.out")
  read -r SUM[new] SUM[revalidate] SUM[pending_fix] SUM[carried] SUM[resolved] <<< "$cnt"

  echo "== inventory: $INV"
  awk -F'\t' '$1 == "PH" && $3 == "stale" { print "  aviso  Phase " $2 ": stale — " $4 }' "$SCR/collect.out"
  if [ "${SUM[missing]}" -gt 0 ]; then
    echo "  aviso  ${SUM[missing]} fase(s) sem results (missing): $(awk -F'\t' '$1 == "PH" && $3 == "missing" { if (n++ < 15) printf "%s%s", (n > 1 ? " " : ""), $2 } END { if (n > 15) printf " ..." }' "$SCR/collect.out")"
  fi
  echo "  fases: ${SUM[phases]} (auditadas ${SUM[audited]}, stale ${SUM[stale]}, missing ${SUM[missing]})"
  finish "inventario gravado."
}

# ---------------------------------------------------------------------------
# report
# ---------------------------------------------------------------------------

mode_report() {
  check_inventory
  [ -f "$REPORT" ] || pre "$REPORT nao existe"
  scratch
  report_gate
  report_errors ""
  local s
  s=$(awk -F'\t' '$1 == "SUM" { print $2, $3, $4, $5, $6, $7 }' "$SCR/report.out")
  read -r SUM[rcs] SUM[critical] SUM[high] SUM[medium] SUM[low] SUM[info] <<< "$s"
  finish "REPORT.md integro (${SUM[rcs]:-0} causa(s) raiz)."
}

# ---------------------------------------------------------------------------
# decisions
# ---------------------------------------------------------------------------

mode_decisions() {
  check_inventory
  [ -f "$REPORT" ] || pre "$REPORT nao existe"
  [ -f "$ANSWERS" ] || pre "$ANSWERS nao existe"
  local today="${TRIAGE_TODAY:-$(date -u +%F)}"
  [[ "$today" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || pre "TRIAGE_TODAY fora do formato AAAA-MM-DD: $today"
  scratch

  load_decisions
  report_gate
  report_errors "REPORT.md: "
  if [ "$ERRS" -gt 0 ]; then finish "decisoes"; fi

  # rc de cada fkey: "RC07 <titulo>" do REPORT atual
  awk -F'\t' '
    FILENAME == ARGV[1] { T[$1] = $2; next }
    { print $1 "\t" $2 " " T[$2] }
  ' "$SCR/rc.tsv" "$SCR/mem.tsv" > "$SCR/rcof.tsv" || pre "falha interna (awk) ao ler os RC"

  CT_INV="$INV" CT_ANS="$ANSWERS" CT_DEC="$SCR/dec.tsv" CT_RCOF="$SCR/rcof.tsv" CT_OUT="$SCR/decisions.new" \
  CT_TODAY="$today" CT_HDR="$DEC_HEADER" awk "$AWK_LIB"'
    function err(m) { print "ERR\t" m; nerr++ }
    function newline(fk,    rc) {
      rc = (fk in RCOF) ? RCOF[fk] : ((fk in DRC) ? DRC[fk] : "-")
      return fk "\t" AD[fk] "\t" AR[fk] "\t" today "\t" IH[fk] "\t" IV[fk] "\t" rc "\topen"
    }
    BEGIN {
      today = ENVIRON["CT_TODAY"]
      split("fix accept false-positive investigate", t, " "); for (i in t) DECV[t[i]] = 1
      f = ENVIRON["CT_INV"]
      while ((getline l < f) > 0) {
        if (l ~ /^#/) continue
        split(l, c, "\t")
        IS[c[1]] = c[2]; IV[c[1]] = c[3]; IH[c[1]] = c[10]
        if (c[2] == "resolved") RES[c[1]] = 1
        else ORD[++NORD] = c[1]
      }
      close(f)
      f = ENVIRON["CT_RCOF"]
      while ((getline l < f) > 0) { p = index(l, "\t"); RCOF[substr(l, 1, p - 1)] = substr(l, p + 1) }
      close(f)
      f = ENVIRON["CT_DEC"]
      while ((getline l < f) > 0) { split(l, c, "\t"); ND++; DL[ND] = l; DFK[ND] = c[1]; DSEEN[c[1]] = 1; DRC[c[1]] = c[7] }
      close(f)

      f = ENVIRON["CT_ANS"]; ln = 0
      while ((getline l < f) > 0) {
        ln++
        sub(/\r$/, "", l)
        if (l ~ /^[ \t]*$/) continue
        n = split(l, c, "\t"); w = "answers.tsv:" ln
        if (n < 2 || n > 3) { err(w ": esperado <fkey><TAB><decision><TAB><reason> (" n " coluna(s))"); continue }
        fk = c[1]; d = c[2]; r = (n == 3) ? trim(c[3]) : ""
        if (!isfkey(fk)) { err(w ": fkey fora do formato \"" fk "\""); continue }
        if (!(fk in IS)) { err(w ": fkey desconhecido " fk " (nao esta no inventory.tsv)"); continue }
        if (IS[fk] == "resolved") { err(w ": " fk " esta resolved — achado resolvido nao recebe decisao"); continue }
        if (fk in ANS) { err(w ": " fk " duplicado (ja na linha " ANS[fk] ")"); continue }
        ANS[fk] = ln
        if (!(d in DECV)) { err(w ": decision fora do vocabulario \"" d "\" (fix|accept|false-positive|investigate)"); continue }
        if ((d == "accept" || d == "false-positive") && (r == "" || r == "-")) { err(w ": " d " exige motivo (reason vazio)"); continue }
        if (d == "fix" && !(fk in RCOF)) { err(w ": " fk " (" IS[fk] ") nao esta em nenhum RC do REPORT.md — fix precisa de causa raiz; decida investigate para ele voltar a triagem"); continue }
        AD[fk] = d; AR[fk] = (r == "") ? "-" : r
        NDEC++; C[d]++
      }
      close(f)
      for (i = 1; i <= NORD; i++) {
        fk = ORD[i]
        if ((IS[fk] == "new" || IS[fk] == "revalidate") && !(fk in ANS)) err("falta decisao para " fk " (" IS[fk] ") em answers.tsv")
      }
      if (nerr) exit

      out = ENVIRON["CT_OUT"]
      print ENVIRON["CT_HDR"] > out
      for (i = 1; i <= ND; i++) {
        fk = DFK[i]
        if (fk in AD) print newline(fk) > out
        else if (fk in RES) {
          n = split(DL[i], c, "\t"); c[8] = "resolved"; s = c[1]
          for (j = 2; j <= 8; j++) s = s "\t" c[j]
          print s > out; NRES++
        } else print DL[i] > out
      }
      for (i = 1; i <= NORD; i++) { fk = ORD[i]; if ((fk in AD) && !(fk in DSEEN)) print newline(fk) > out }
      close(out)
      for (fk in AD) print "DEC\t" fk "\t" AD[fk]
      printf "CNT\t%d\t%d\t%d\t%d\t%d\t%d\n", NDEC, C["fix"], C["accept"], C["false-positive"], C["investigate"], NRES
    }
  ' > "$SCR/decisions.out" || pre "falha interna (awk) no decisions"

  local line
  while IFS= read -r line; do err "${line#ERR$'\t'}"; done < <(grep '^ERR' "$SCR/decisions.out")
  if [ "$ERRS" -gt 0 ]; then finish "decisoes"; fi

  mv -f "$SCR/decisions.new" "$DECISIONS" || pre "nao foi possivel gravar $DECISIONS"
  local s
  s=$(awk -F'\t' '$1 == "CNT" { print $2, $3, $4, $5, $6, $7 }' "$SCR/decisions.out")
  read -r SUM[decided] SUM[fix] SUM[accept] SUM[false_positive] SUM[investigate] SUM[resolved] <<< "$s"
  echo "== DECISIONS.tsv: $DECISIONS"
  awk -F'\t' '$1 == "DEC" { print "  " $2 " -> " $3 }' "$SCR/decisions.out" | sort
  finish "decisoes gravadas."
}

# ---------------------------------------------------------------------------
# fixes
# ---------------------------------------------------------------------------

mode_fixes() {
  check_inventory
  scratch
  load_decisions
  if [ "$ERRS" -gt 0 ]; then finish "fixes"; fi

  # F = decision=fix, status=open, achado presente no inventario atual
  CT_INV="$INV" awk -F'\t' '
    BEGIN { f = ENVIRON["CT_INV"]; while ((getline l < f) > 0) { if (l ~ /^#/) continue; split(l, c, "\t"); IS[c[1]] = c[2] } close(f) }
    $2 == "fix" && $8 == "open" {
      if (($1 in IS) && IS[$1] != "resolved") print "F\t" $1
      else print "ORPHAN\t" $1
    }
  ' "$SCR/dec.tsv" > "$SCR/f.tsv" || pre "falha interna (awk) ao montar o conjunto F"
  awk -F'\t' '$1 == "ORPHAN" { print "  aviso  " $2 ": fix/open fora do inventario atual (fase stale/missing?) — fica para a proxima triagem" }' "$SCR/f.tsv"
  SUM[fkeys]=$(awk -F'\t' '$1 == "F"' "$SCR/f.tsv" | wc -l | tr -d ' ')

  if [ "${SUM[fkeys]}" -eq 0 ]; then
    if [ -f "$FIXES" ]; then
      err "nenhum achado com decision=fix e status=open: FIXES.md nao deve existir (renomeie para FIXES.md.prev)"
    fi
    finish "nada a corrigir (nenhum fix aberto)."
  fi

  [ -f "$FIXES" ] || pre "$FIXES nao existe (${SUM[fkeys]} achado(s) com fix aberto)"
  [ -f "$REPORT" ] || pre "$REPORT nao existe"
  [ -f "$DECISIONS" ] || pre "$DECISIONS nao existe"
  report_gate
  report_errors "REPORT.md: "
  if [ "$ERRS" -gt 0 ]; then finish "fixes"; fi

  CT_INV="$INV" CT_F="$SCR/f.tsv" CT_RC="$SCR/rc.tsv" CT_MEM="$SCR/mem.tsv" CT_DECSHA="$(sha16 "$DECISIONS")" awk "$AWK_LIB"'
    function err(m) { print "ERR\t" m }
    function close_task() {
      if (!tidx) return
      if (!tarq) err(pid ": task " tidx " sem linha \"**Arquivos:**\" com ao menos um caminho entre crases")
      if (tidx == 1) FIRST = ttext
      tidx = 0
    }
    function close_phase(    i, fk, expt) {
      if (!inph) return
      close_task()
      inph = 0
      if (!nach) err(pid ": falta a linha \"Achados: <fkey>, <fkey>\"")
      if (!ntask) err(pid ": nenhuma task")
      else if (!ncorr) err(pid ": nenhuma task de correcao (\"- [ ] **Task:** Correção — ...\")")
      if (prc != "") {
        if (!(prc in RTI)) err(pid ": " prc " nao existe no REPORT.md")
        else {
          expt = prc " — " RTI[prc] " (severity: " RSV[prc] ")"
          if (ptitle != expt) err(pid ": titulo deve ser \"" expt "\"")
          if (prc in USED) err(pid ": " prc " ja tem a fase " USED[prc] " (uma fase por RC)")
          else USED[prc] = pid
          if (rank(RSV[prc]) > lastrank) err(pid ": fora da ordem de severidade (critical > high > medium > low > info)")
          lastrank = rank(RSV[prc])
        }
      }
      for (i = 1; i <= npm; i++) {
        fk = PM[i]
        if (prc != "" && MRC[fk] != prc) err(pid ": " fk " pertence a " MRC[fk] " no REPORT.md, nao a " prc)
        if (IP[fk] != "-" && !index(FIRST, IP[fk])) err(pid ": a task de regressao nao cita o PoC " IP[fk] " (" fk ")")
      }
    }
    BEGIN {
      want = ENVIRON["CT_DECSHA"]
      f = ENVIRON["CT_INV"]
      while ((getline l < f) > 0) { if (l ~ /^#/) continue; split(l, c, "\t"); IP[c[1]] = c[9] }
      close(f)
      f = ENVIRON["CT_F"]
      while ((getline l < f) > 0) { split(l, c, "\t"); if (c[1] == "F") { F[c[2]] = 1; FORD[++NF2] = c[2] } }
      close(f)
      f = ENVIRON["CT_RC"]
      while ((getline l < f) > 0) { split(l, c, "\t"); RTI[c[1]] = c[2]; RSV[c[1]] = c[3] }
      close(f)
      f = ENVIRON["CT_MEM"]
      while ((getline l < f) > 0) { split(l, c, "\t"); MRC[c[1]] = c[2] }
      close(f)
      nph = 0; inph = 0; lastrank = 99
    }
    { sub(/[ \t\r]+$/, "") }
    NR == 1 { if ($0 !~ /^# Fixes: ./) err("linha 1 deve ser \"# Fixes: <projeto>\""); next }
    NR == 2 {
      if ($0 !~ /^<!-- Generated by \/security:triage — decisions:sha256:[0-9a-f]+ -->$/) {
        err("linha 2 deve ser o carimbo \"<!-- Generated by /security:triage — decisions:sha256:" want " -->\"")
      } else {
        s = $0; sub(/^.*decisions:sha256:/, "", s); sub(/ -->$/, "", s)
        if (s != want) err("carimbo decisions:sha256:" s " nao confere com o DECISIONS.tsv atual (" want ")")
      }
      next
    }
    /^##[ \t]/ || $0 == "##" {
      close_phase()
      if ($0 ~ /^## Phase [0-9]+: ./) {
        nph++; inph = 1; nach = 0; ntask = 0; ncorr = 0; npm = 0; tidx = 0; FIRST = ""
        split("", PM)
        num = $0; sub(/^## Phase /, "", num); sub(/:.*$/, "", num)
        pid = "Phase " num
        if (num + 0 != nph) err(pid ": numeracao deve ser 1, 2, 3... sem buraco (esperado " nph ")")
        ptitle = $0; sub(/^## Phase [0-9]+: /, "", ptitle)
        prc = ""
        if (ptitle !~ /^RC[0-9][0-9]+ — .+ \(severity: [^)]*\)$/) err(pid ": titulo fora do formato \"RC<nn> — <titulo do REPORT> (severity: <s>)\"")
        else { prc = ptitle; sub(/ .*$/, "", prc) }
      } else if ($0 ~ /^## Phase/) {
        err("heading fora do formato \"## Phase N: <titulo>\": " $0)
      } else {
        err("heading de nivel 2 nao permitido: " $0)
      }
      next
    }
    !inph { next }
    /^[ \t]*- \[[ xX]\]/ {
      close_task()
      tidx = ++ntask; tarq = 0; ttext = $0
      if ($0 !~ /^- \[ \] \*\*Task:\*\* ./) err(pid ": task fora do formato \"- [ ] **Task:** <titulo>\" (o ralph conta todo checkbox como task): " $0)
      if (ntask == 1 && $0 !~ /^- \[ \] \*\*Task:\*\* Teste de regressão/) err(pid ": a primeira task deve ser \"- [ ] **Task:** Teste de regressão — ...\"")
      if ($0 ~ /^- \[ \] \*\*Task:\*\* Correção/) ncorr++
      next
    }
    /^Achados:/ {
      nach++
      if (nach > 1) { err(pid ": mais de uma linha \"Achados:\""); next }
      v = $0; sub(/^Achados:/, "", v)
      n = split(v, t, ",")
      for (i = 1; i <= n; i++) {
        fk = unbt(t[i])
        if (fk == "") continue
        if (!isfkey(fk)) { err(pid ": Achados: fkey fora do formato \"" fk "\""); continue }
        if (!(fk in F)) { err(pid ": Achados: " fk " fora do conjunto F (decision=fix e status=open no DECISIONS.tsv)"); continue }
        if (fk in INPH) { err(pid ": Achados: " fk " ja aparece em " INPH[fk]); continue }
        INPH[fk] = pid; PM[++npm] = fk
      }
      next
    }
    tidx {
      ttext = ttext "\n" $0
      if ($0 ~ /\*\*Arquivos:\*\*.*`[^`]+`/) tarq = 1
    }
    END {
      close_phase()
      if (nph == 0) err("nenhuma fase \"## Phase N: RC<nn> — ...\"")
      for (i = 1; i <= NF2; i++) if (!(FORD[i] in INPH)) err(FORD[i] " (fix aberto, " MRC[FORD[i]] ") nao aparece em nenhum \"Achados:\" do FIXES.md")
      print "PHASES\t" nph
    }
  ' "$FIXES" > "$SCR/fixes.out" || pre "falha interna (awk) no gate do FIXES.md"

  local line
  while IFS= read -r line; do err "${line#ERR$'\t'}"; done < <(grep '^ERR' "$SCR/fixes.out")
  SUM[phases]=$(awk -F'\t' '$1 == "PHASES" { print $2 }' "$SCR/fixes.out")
  finish "FIXES.md integro (${SUM[phases]:-0} fase(s), ${SUM[fkeys]} achado(s))."
}

case "$MODE" in
  collect)   [ "$#" -le 2 ] || pre "uso: check-triage.sh collect [dir]"; mode_collect ;;
  report)    [ "$#" -le 2 ] || pre "uso: check-triage.sh report [dir]"; mode_report ;;
  decisions) [ "$#" -le 2 ] || pre "uso: check-triage.sh decisions [dir]"; mode_decisions ;;
  fixes)     [ "$#" -le 2 ] || pre "uso: check-triage.sh fixes [dir]"; mode_fixes ;;
  *)         pre "uso: check-triage.sh collect|report|decisions|fixes [dir]" ;;
esac
