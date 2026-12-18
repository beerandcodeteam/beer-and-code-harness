#!/usr/bin/env bash
#
# check-surface.sh — gate mecanico do inventario de seguranca (/security:recon).
#
# Valida os artefatos de .spec/security/ sem depender do julgamento de agente:
#
#   SURFACE.md   dialeto do ralph.sh (so headings `## Phase N: ` viram sessao),
#                tipo/tier de cada fase, ordem de execucao, campos obrigatorios
#                por item, vocabulario de tags, tier recomputado a partir das tags
#   .enum/*.txt  enumeracao independente (gerada por enumerate.sh): cada linha
#                precisa estar no inventario, e vice-versa — toda divergencia
#                tem de estar justificada em `## Reconciliação`
#   ACCESS.md    uma linha por entrada acessivel por ator, celulas e confianca
#                dentro do vocabulario; celulas `?` sao contadas, nao reprovam
#   deps-audit.sh  auditoria de dependencias declarada pelo recon: so `bash -n`
#                (NUNCA executado aqui) + o item de advisories no SURFACE.md
#
# Contrato do SURFACE.md:
#   - linha 1: `# Surface: <projeto>`
#   - `## Reconciliação` antes da primeira fase; `## Fora de escopo` (opcional)
#     depois da ultima. Nenhum outro heading de nivel 2 alem de `## Phase N: `
#   - titulo da fase: `[G|A|F] <nome> (tier: global|critical|high|medium|low)`
#       [G] global   -> itens `G<n>`, sub-linha `Onde:`, tier global
#       [A] acesso   -> itens `E<n>`, sub-linhas `Guarda:` `Entrada:` `Tags:`
#       [F] fluxo    -> itens `F<n>`, sub-linhas `Passos:` `Estado:`
#   - ordem: [G]*, depois [A]* do tier mais alto para o mais baixo, depois [F]*
#   - item [A]: o primeiro trecho entre crases e a chave `<kind> <identificador>`
#       kind: http graphql rpc ws action job consumer schedule cli
#   - item de advisories: a linha do item contem `.spec/security/audit/deps/`
#     entre crases. Com deps-audit.sh: exatamente 1, numa fase [G] cuja linha
#     `OWASP:` contem A03 (0, >1 ou fora de [G]/A03 = erro; item movido para
#     `## Fora de escopo` = aviso). Sem deps-audit.sh: item = erro; sem item =
#     aviso
#   - tier de [A] = maior tier das entradas; de [F] = maior tier das entradas
#     citadas em `Passos:`. Regra (primeira que casar):
#       critical  auth-flow | webhook-in | unauth + (mutates, upload, exec,
#                 raw-query, deserialize, outbound-http, file-path, mass-assign)
#       high      privileged, money, upload, exec, raw-query, deserialize,
#                 outbound-http, file-path, mass-assign | takes-id + mutates
#       medium    takes-id, mutates, pii, renders-html, redirect, unauth,
#                 rate-sensitive, token
#       low       o resto
#
# Contrato do ACCESS.md:
#   - linha 1: `# Access Matrix: <projeto>`; secoes `## Roles` e `## Matrix`
#   - matriz: `| ID | Entrada | <papeis...> | Fonte | Confiança |` (guest incluso)
#   - celula: allow | deny | own | tenant | cond | ?
#   - confianca: high | medium | low | confirmed
#   - linha obrigatoria para todo item em escopo de kind http/graphql/rpc/ws/action
#
# Uso:  scripts/check-surface.sh [dir]        (default: .spec/security)
# Exit: 0 = inventario integro; 1 = contrato violado.
# A ultima linha (`SUMMARY ...`) e estavel para consumo por maquina.

set -uo pipefail

DIR="${1:-.spec/security}"
SURFACE="$DIR/SURFACE.md"
DEPS_SCRIPT="$DIR/deps-audit.sh"
ACCESS="$DIR/ACCESS.md"
ENUM_DIR="$DIR/.enum"

export LC_ALL=C

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

ERRS=0
WARNS=0

emit_err()  { echo "  ERRO   $1"; ERRS=$((ERRS + 1)); }
emit_warn() { echo "  aviso  $1"; WARNS=$((WARNS + 1)); }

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

if [ ! -f "$SURFACE" ]; then
  echo "FALHA: $SURFACE nao existe."
  echo "SUMMARY errors=1 warnings=0"
  exit 1
fi

# ---------------------------------------------------------------------------
# SURFACE.md
# ---------------------------------------------------------------------------

awk '
function err(m)  { print "ERR\t" m }
function warn(m) { print "WARN\t" m }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function rank(t) { return t == "critical" ? 4 : t == "high" ? 3 : t == "medium" ? 2 : t == "low" ? 1 : 0 }
function rname(r) { return r == 4 ? "critical" : r == 3 ? "high" : r == 2 ? "medium" : "low" }
function has(t) { return (t in H) }

# Valida as tags contra o vocabulario e devolve o tier (1..4) da entrada.
function tags_rank(id, tags,    n, a, i, t, sink) {
  split("", H)
  if (tags == "nenhuma") return 1
  n = split(tags, a, ",")
  for (i = 1; i <= n; i++) {
    t = trim(a[i])
    if (!(t in VOCAB)) err(id ": tag fora do vocabulario: \"" t "\"")
    H[t] = 1
  }
  sink = has("mutates") || has("upload") || has("exec") || has("raw-query") || has("deserialize") || has("outbound-http") || has("file-path") || has("mass-assign")
  if (has("auth-flow") || has("webhook-in")) return 4
  if (has("unauth") && sink) return 4
  if (has("privileged") || has("money") || has("upload") || has("exec") || has("raw-query") || has("deserialize") || has("outbound-http") || has("file-path") || has("mass-assign")) return 3
  if (has("takes-id") && has("mutates")) return 3
  if (has("takes-id") || has("mutates") || has("pii") || has("renders-html") || has("redirect") || has("unauth") || has("rate-sensitive") || has("token")) return 2
  return 1
}

function flush_entry(    r) {
  if (eid == "") return
  if (ekind == "E") {
    if (!s_guarda)  err(eid ": falta a sub-linha \"Guarda:\"")
    if (!s_entrada) err(eid ": falta a sub-linha \"Entrada:\"")
    if (!s_tags) {
      err(eid ": falta a sub-linha \"Tags:\"")
    } else {
      r = tags_rank(eid, etags)
      ERANK[eid] = r
      if (r > prank) prank = r
    }
  } else if (ekind == "G") {
    if (!s_onde) err(eid ": falta a sub-linha \"Onde:\"")
  } else if (ekind == "F") {
    if (!s_passos) err(eid ": falta a sub-linha \"Passos:\"")
    if (!s_estado) err(eid ": falta a sub-linha \"Estado:\"")
  }
  eid = ""
}

function flush_phase() {
  flush_entry()
  if (pnum == 0) return
  if (p_deps > 0) {
    if (pkind != "G" || p_owasp !~ /A03/) {
      err("Phase " pnum ": item de advisories (`" DEPS_MARK "`) fora de fase [G] com OWASP A03")
      deps_bad += p_deps
    } else {
      deps_ok += p_deps
    }
  }
  if (!p_pre) err("Phase " pnum ": falta o preambulo \"Antes de analisar, leia:\"")
  if (p_n == 0) err("Phase " pnum ": nenhum item \"- [ ] <ID> — ...\"")
  if ((pkind == "A" || pkind == "F") && prank > 0 && rname(prank) != ptier)
    err("Phase " pnum ": tier declarado \"" ptier "\" difere do computado \"" rname(prank) "\"")
  if (pkind == "A" && p_n > 12) warn("Phase " pnum ": " p_n " entradas (> 12) — divida o grupo")
  print "PHASE\t" pnum "\t" pkind "\t" ptier "\t" p_n
  pnum = 0
}

BEGIN {
  n = split("unauth takes-id mutates mass-assign raw-query upload file-path outbound-http redirect renders-html exec deserialize auth-flow token privileged money pii webhook-in rate-sensitive third-party", v, " ")
  for (i = 1; i <= n; i++) VOCAB[v[i]] = 1
  section = "pre"; pnum = 0; lastnum = 0; lastorder = 0; lasttier = 0; nphases = 0; eid = ""
  DEPS_MARK = ".spec/security/audit/deps/"
  DEPS_TOKEN = "`" DEPS_MARK "`"
}

{ sub(/[ \t\r]+$/, "") }

NR == 1 && $0 !~ /^# Surface: ./ { err("linha 1 deve ser \"# Surface: <projeto>\"") }

/^## / {
  flush_phase()
  if ($0 ~ /^## Phase [0-9]+: ./) {
    if (section == "out") err("fase declarada depois de \"## Fora de escopo\": " $0)
    section = "phase"; nphases++
    line = $0; sub(/^## Phase /, "", line)
    pnum = line; sub(/:.*$/, "", pnum); pnum += 0
    title = line; sub(/^[0-9]+: */, "", title)
    p_pre = 0; p_n = 0; prank = 0; p_deps = 0; p_owasp = ""
    if (pnum < 1) { err("numero de fase invalido: " $0); pnum = 0; section = "bad"; next }
    if (pnum <= lastnum) err("Phase " pnum ": numeracao deve ser estritamente crescente")
    lastnum = pnum
    if (title !~ /^\[[GAF]\] .+ \(tier: (global|critical|high|medium|low)\)$/) {
      err("Phase " pnum ": titulo fora do formato \"[G|A|F] <nome> (tier: <tier>)\"")
      pkind = "?"; ptier = "?"
    } else {
      pkind = substr(title, 2, 1)
      ptier = title; sub(/^.*\(tier: /, "", ptier); sub(/\)$/, "", ptier)
      if (pkind == "G" && ptier != "global") err("Phase " pnum ": fase [G] exige (tier: global)")
      if (pkind != "G" && ptier == "global") err("Phase " pnum ": (tier: global) so vale para fase [G]")
      korder = (pkind == "G") ? 1 : (pkind == "A") ? 2 : 3
      if (korder < lastorder) err("Phase " pnum ": ordem violada — [G] vem antes de [A], que vem antes de [F]")
      if (pkind == "A" && lastorder == 2 && rank(ptier) > lasttier) err("Phase " pnum ": fases [A] devem ir do tier mais alto para o mais baixo")
      if (korder > lastorder) lastorder = korder
      if (pkind == "A") lasttier = rank(ptier)
    }
  } else if ($0 ~ /^## Phase/) {
    err("heading fora do formato \"## Phase N: <titulo>\": " $0)
    section = "bad"
  } else if ($0 == "## Reconciliação") {
    if (nphases > 0) err("\"## Reconciliação\" deve vir antes da primeira fase")
    section = "recon"; has_recon = 1
  } else if ($0 == "## Fora de escopo") {
    section = "out"
  } else {
    err("heading de nivel 2 nao permitido (truncaria a fase no ralph): " $0)
    section = "bad"
  }
  next
}

section == "phase" && /^- \[[ xX]\] / {
  flush_entry()
  if ($0 !~ /^- \[ \] /) err("Phase " pnum ": item ja marcado — o inventario so carrega \"- [ ]\": " $0)
  rest = substr($0, 7)
  id = rest; sub(/ .*$/, "", id)
  if (id !~ /^[EGF][0-9]+$/ || rest !~ /^[EGF][0-9]+ — ./) {
    err("Phase " pnum ": item fora do formato \"- [ ] <ID> — ...\": " $0)
    next
  }
  eid = id; p_n++
  if (index(rest, DEPS_TOKEN)) p_deps++
  ekind = substr(eid, 1, 1)
  want = (pkind == "A") ? "E" : pkind
  if (pkind != "?" && ekind != want) err(eid ": prefixo do ID nao corresponde ao tipo da fase [" pkind "]")
  if (eid in IDS) err(eid ": ID duplicado")
  IDS[eid] = 1
  s_guarda = 0; s_entrada = 0; s_tags = 0; s_onde = 0; s_passos = 0; s_estado = 0; etags = ""
  if (ekind == "E") {
    key = ""
    if (match(rest, /`[^`]+`/)) key = substr(rest, RSTART + 1, RLENGTH - 2)
    if (key !~ /^(http|graphql|rpc|ws|action|job|consumer|schedule|cli) ./) {
      err(eid ": chave ausente ou fora do formato \"<kind> <identificador>\" (primeiro trecho entre crases)")
    } else {
      if (key in KEYS) err(eid ": chave duplicada: " key)
      KEYS[key] = 1
      k = key; sub(/ .*$/, "", k)
      ident = key; sub(/^[a-z]+ /, "", ident)
      print "KEY\tin\t" eid "\t" k "\t" ident
    }
  }
  next
}

section == "phase" && eid != "" && /^[ \t]+(Guarda|Entrada|Tags|Onde|Passos|Estado):/ {
  line = trim($0)
  label = line; sub(/:.*$/, "", label)
  val = line; sub(/^[A-Za-z]+:[ \t]*/, "", val)
  if (val == "") err(eid ": sub-linha \"" label ":\" vazia")
  if (label == "Guarda") s_guarda = 1
  else if (label == "Entrada") s_entrada = 1
  else if (label == "Onde") s_onde = 1
  else if (label == "Estado") s_estado = 1
  else if (label == "Tags") { s_tags = 1; etags = val }
  else if (label == "Passos") {
    s_passos = 1; nref = 0; tmp = val
    while (match(tmp, /E[0-9]+/)) {
      ref = substr(tmp, RSTART, RLENGTH); nref++
      REFS[eid] = REFS[eid] " " ref
      if ((ref in ERANK) && ERANK[ref] > prank) prank = ERANK[ref]
      tmp = substr(tmp, RSTART + RLENGTH)
    }
    if (nref == 0) err(eid ": \"Passos:\" nao cita nenhum ID de entrada (E<n>)")
  }
  next
}

section == "phase" && /^Antes de analisar, leia:/ { p_pre = 1; next }

section == "phase" && /^OWASP:/ { p_owasp = $0; next }

section == "recon" && /^- / {
  if (match($0, /`[^`]+`/)) {
    tail = substr($0, RSTART + RLENGTH)
    if (tail !~ / — ./) err("Reconciliação: divergencia sem motivo: " $0)
    print "RECON\t" substr($0, RSTART + 1, RLENGTH - 2)
  } else {
    err("Reconciliação: item sem chave entre crases: " $0)
  }
  next
}

section == "out" && /^- / {
  if ($0 !~ /^- [EGF][0-9]+ — ./) { err("Fora de escopo: item fora do formato \"- <ID> — ... — <motivo>\": " $0); next }
  id = substr($0, 3); sub(/ .*$/, "", id)
  if (id in IDS) err(id ": ID duplicado")
  IDS[id] = 1; nout++
  if (index($0, DEPS_TOKEN)) deps_out++
  if (substr(id, 1, 1) == "E") {
    key = ""; tail = ""
    if (match($0, /`[^`]+`/)) { key = substr($0, RSTART + 1, RLENGTH - 2); tail = substr($0, RSTART + RLENGTH) }
    if (key !~ /^(http|graphql|rpc|ws|action|job|consumer|schedule|cli) ./) {
      err(id ": fora de escopo sem chave \"<kind> <identificador>\"")
    } else {
      if (key in KEYS) err(id ": chave duplicada: " key)
      KEYS[key] = 1
      k = key; sub(/ .*$/, "", k)
      ident = key; sub(/^[a-z]+ /, "", ident)
      print "KEY\tout\t" id "\t" k "\t" ident
    }
    if (tail !~ / — ./) err(id ": fora de escopo sem motivo")
  } else if ($0 !~ /^- [GF][0-9]+ — .+ — ./) {
    err(id ": fora de escopo sem motivo")
  }
  next
}

END {
  flush_phase()
  if (nphases == 0) err("nenhum heading \"## Phase N: <titulo>\" — o ralph nao teria o que executar")
  if (!has_recon) err("falta a secao \"## Reconciliação\" antes da primeira fase")
  for (f in REFS) {
    n = split(REFS[f], a, " ")
    for (i = 1; i <= n; i++) if (!(a[i] in IDS)) err(f ": \"Passos:\" cita " a[i] ", que nao existe no inventario")
  }
  print "OUT\t" nout + 0
  print "DEPS\t" deps_ok + 0 "\t" deps_bad + 0 "\t" deps_out + 0
}
' "$SURFACE" > "$TMP/surface.tsv"

echo "== SURFACE.md"
report_parse "$TMP/surface.tsv"

awk -F'\t' '$1 == "KEY" { print $4 "\t" $5 }' "$TMP/surface.tsv" > "$TMP/keys.tsv"
awk -F'\t' '$1 == "KEY" { print $3 }' "$TMP/surface.tsv" | sort -u > "$TMP/known-ids.txt"
awk -F'\t' '$1 == "KEY" && $2 == "in" && $4 ~ /^(http|graphql|rpc|ws|action)$/ { print $3 }' "$TMP/surface.tsv" | sort -u > "$TMP/need-ids.txt"
awk -F'\t' '$1 == "RECON" { print $2 }' "$TMP/surface.tsv" | sort -u > "$TMP/recon.txt"

PH_G=$(awk -F'\t' '$1 == "PHASE" && $3 == "G"' "$TMP/surface.tsv" | wc -l | tr -d ' ')
PH_A=$(awk -F'\t' '$1 == "PHASE" && $3 == "A"' "$TMP/surface.tsv" | wc -l | tr -d ' ')
PH_F=$(awk -F'\t' '$1 == "PHASE" && $3 == "F"' "$TMP/surface.tsv" | wc -l | tr -d ' ')
ENTRIES=$(awk -F'\t' '$1 == "KEY" && $2 == "in"' "$TMP/surface.tsv" | wc -l | tr -d ' ')
OUT_SCOPE=$(awk -F'\t' '$1 == "OUT" { print $2 }' "$TMP/surface.tsv")
OUT_SCOPE="${OUT_SCOPE:-0}"

by_kind=$(awk -F'\t' '$1 == "KEY" && $2 == "in" { c[$4]++ } END { for (k in c) printf "%s=%d ", k, c[k] }' "$TMP/surface.tsv")
by_tier=$(awk -F'\t' '$1 == "PHASE" && $3 == "A" { c[$4]++ } END { printf "critical=%d high=%d medium=%d low=%d", c["critical"], c["high"], c["medium"], c["low"] }' "$TMP/surface.tsv")

echo "  fases: [G]=$PH_G [A]=$PH_A [F]=$PH_F"
echo "  entradas em escopo: $ENTRIES (${by_kind:-nenhuma }) · fora de escopo: $OUT_SCOPE"
echo "  fases [A] por tier: $by_tier"

# ---------------------------------------------------------------------------
# Enumeracao independente (.enum/<kind>.txt) x inventario
# ---------------------------------------------------------------------------

echo "== Enumeracao"

KNOWN_KINDS="http graphql rpc ws action job consumer schedule cli"
enum_kinds=""
if [ -d "$ENUM_DIR" ]; then
  for f in "$ENUM_DIR"/*.txt; do
    [ -f "$f" ] || continue
    enum_kinds+="$(basename "$f" .txt)"$'\n'
  done
fi

if [ -z "$enum_kinds" ]; then
  emit_warn "sem enumeracao independente em $ENUM_DIR — a completude do inventario nao foi conferida"
fi

all_kinds=$( { cut -f1 "$TMP/keys.tsv"; printf '%s' "$enum_kinds"; } | grep -v '^$' | sort -u )

for kind in $all_kinds; do
  case " $KNOWN_KINDS " in
    *" $kind "*) ;;
    *) emit_warn "$ENUM_DIR/$kind.txt: kind desconhecido, ignorado"; continue ;;
  esac

  awk -F'\t' -v k="$kind" '$1 == k { print $2 }' "$TMP/keys.tsv" | sort -u > "$TMP/inv.txt"
  inv_n=$(wc -l < "$TMP/inv.txt" | tr -d ' ')

  if [ ! -f "$ENUM_DIR/$kind.txt" ]; then
    emit_warn "$kind: $inv_n no inventario, sem enumeracao independente ($ENUM_DIR/$kind.txt ausente)"
    continue
  fi

  tr -d '\r' < "$ENUM_DIR/$kind.txt" | sed 's/[[:space:]]*$//' | grep -v '^$' | sort -u > "$TMP/enum.txt"
  enum_n=$(wc -l < "$TMP/enum.txt" | tr -d ' ')
  echo "  $kind: $enum_n enumeradas, $inv_n no inventario"

  while IFS= read -r ident; do
    grep -qxF -- "$kind $ident" "$TMP/recon.txt" \
      || emit_err "so na enumeracao, ausente do inventario e da Reconciliação: \`$kind $ident\`"
  done < <(comm -23 "$TMP/enum.txt" "$TMP/inv.txt")

  while IFS= read -r ident; do
    grep -qxF -- "$kind $ident" "$TMP/recon.txt" \
      || emit_err "so no inventario, ausente da enumeracao e da Reconciliação: \`$kind $ident\`"
  done < <(comm -13 "$TMP/enum.txt" "$TMP/inv.txt")
done

# ---------------------------------------------------------------------------
# ACCESS.md
# ---------------------------------------------------------------------------

echo "== ACCESS.md"

OPEN_CELLS=0
OPEN_ROWS=0
ROLES=0

if [ ! -f "$ACCESS" ]; then
  emit_err "$ACCESS nao existe"
else
  awk -v need="$TMP/need-ids.txt" -v known="$TMP/known-ids.txt" '
  function err(m)  { print "ERR\t" m }
  function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }

  BEGIN {
    while ((getline l < need) > 0) NEED[l] = 1
    while ((getline l < known) > 0) KNOWN[l] = 1
  }

  { sub(/[ \t\r]+$/, "") }

  NR == 1 && $0 !~ /^# Access Matrix: ./ { err("linha 1 deve ser \"# Access Matrix: <projeto>\"") }

  /^## / {
    sec = $0
    if (sec == "## Roles") has_roles = 1
    if (sec == "## Matrix") has_matrix = 1
    next
  }

  sec == "## Matrix" && /^\|/ {
    n = split($0, c, "|")
    if (!hdr) {
      hdr = 1; ncols = n
      if (trim(c[2]) != "ID" || trim(c[3]) != "Entrada" || trim(c[n - 2]) != "Fonte" || n < 7) {
        err("cabecalho da matriz fora do contrato \"| ID | Entrada | <papeis...> | Fonte | Confiança |\"")
        bad = 1; next
      }
      for (i = 4; i <= n - 3; i++) { ROLE[i] = trim(c[i]); nroles++; if (ROLE[i] == "guest") has_guest = 1 }
      if (!has_guest) err("a matriz precisa da coluna de papel \"guest\" (nao autenticado)")
      next
    }
    if ($0 ~ /^\|[ \t]*:?-/) next
    if (bad) next
    if (n != ncols) { err("linha da matriz com " n - 2 " colunas (cabecalho tem " ncols - 2 "): " $0); next }
    id = trim(c[2])
    if (id !~ /^E[0-9]+$/) { err("linha da matriz com ID invalido: " $0); next }
    if (id in ROW) err(id ": linha duplicada na matriz")
    ROW[id] = 1
    if (!(id in KNOWN)) err(id ": linha na matriz sem entrada correspondente no SURFACE.md")
    open = 0
    for (i = 4; i <= n - 3; i++) {
      v = trim(c[i])
      if (v == "?") open++
      else if (v !~ /^(allow|deny|own|tenant|cond)$/) err(id ": celula invalida \"" v "\" (papel " ROLE[i] ")")
    }
    if (trim(c[n - 2]) == "") err(id ": coluna Fonte vazia")
    conf = trim(c[n - 1])
    if (conf !~ /^(high|medium|low|confirmed)$/) err(id ": confianca invalida \"" conf "\"")
    if (open > 0) { orows++; ocells += open }
    next
  }

  END {
    if (!has_roles)  err("falta a secao \"## Roles\"")
    if (!has_matrix) err("falta a secao \"## Matrix\"")
    for (id in NEED) if (!(id in ROW)) err(id ": entrada acessivel por ator sem linha na matriz")
    print "OPEN\t" ocells + 0 "\t" orows + 0
    print "ROLES\t" nroles + 0
  }
  ' "$ACCESS" > "$TMP/access.tsv"

  report_parse "$TMP/access.tsv"
  OPEN_CELLS=$(awk -F'\t' '$1 == "OPEN" { print $2 }' "$TMP/access.tsv")
  OPEN_ROWS=$(awk -F'\t' '$1 == "OPEN" { print $3 }' "$TMP/access.tsv")
  ROLES=$(awk -F'\t' '$1 == "ROLES" { print $2 }' "$TMP/access.tsv")
  echo "  papeis: ${ROLES:-0} · celulas sem gabarito (?): ${OPEN_CELLS:-0} em ${OPEN_ROWS:-0} linha(s)"
fi

# ---------------------------------------------------------------------------
# Auditoria de dependencias (deps-audit.sh x item de advisories)
# O script NUNCA e executado aqui: so `bash -n`. Quem roda e o router/ralph.
# ---------------------------------------------------------------------------

echo "== Auditoria de dependencias"

DEPS_OK=$(awk -F'\t' '$1 == "DEPS" { print $2 }' "$TMP/surface.tsv"); DEPS_OK="${DEPS_OK:-0}"
DEPS_BAD=$(awk -F'\t' '$1 == "DEPS" { print $3 }' "$TMP/surface.tsv"); DEPS_BAD="${DEPS_BAD:-0}"
DEPS_OUT=$(awk -F'\t' '$1 == "DEPS" { print $4 }' "$TMP/surface.tsv"); DEPS_OUT="${DEPS_OUT:-0}"
DEPS_ITEMS=$((DEPS_OK + DEPS_BAD))
DEPS_STATE="invalid"

if [ -f "$DEPS_SCRIPT" ]; then
  syntax_ok=1
  if syn=$(bash -n "$DEPS_SCRIPT" 2>&1); then
    echo "  $DEPS_SCRIPT: sintaxe ok (nao executado)"
  else
    syntax_ok=0
    emit_err "$DEPS_SCRIPT: falha em bash -n: $(printf '%s' "$syn" | head -n 3 | tr '\n' ' ')"
  fi
  if [ "$DEPS_ITEMS" -gt 1 ]; then
    emit_err "$DEPS_ITEMS itens de advisories (\`.spec/security/audit/deps/\`) — deve haver exatamente 1, na fase [G] com OWASP A03"
  elif [ "$DEPS_ITEMS" -eq 0 ] && [ "$DEPS_OUT" -gt 0 ]; then
    emit_warn "item de advisories em \"## Fora de escopo\" — a saida de deps-audit.sh nao sera analisada"
    [ "$syntax_ok" -eq 1 ] && DEPS_STATE="excluded"
  elif [ "$DEPS_ITEMS" -eq 0 ]; then
    emit_err "$DEPS_SCRIPT existe, mas nenhum item de advisories (\`.spec/security/audit/deps/\`) na fase [G] com OWASP A03"
  elif [ "$DEPS_BAD" -eq 0 ] && [ "$syntax_ok" -eq 1 ]; then
    DEPS_STATE="ok"
  fi
  echo "  item de advisories: $DEPS_OK na fase [G] A03, $DEPS_BAD fora dela, $DEPS_OUT fora de escopo"
else
  if [ "$DEPS_ITEMS" -gt 0 ] || [ "$DEPS_OUT" -gt 0 ]; then
    emit_err "item de advisories (\`.spec/security/audit/deps/\`) sem $DEPS_SCRIPT — rode /security:recon"
  else
    emit_warn "sem .spec/security/deps-audit.sh — a auditoria de dependências não roda (rode /security:recon)"
    DEPS_STATE="none"
  fi
fi

echo
if [ "$ERRS" -eq 0 ]; then
  echo "OK: inventario integro ($WARNS aviso(s))."
else
  echo "FALHA: $ERRS erro(s), $WARNS aviso(s)."
fi
echo "SUMMARY phases_g=$PH_G phases_a=$PH_A phases_f=$PH_F entries=$ENTRIES out_of_scope=$OUT_SCOPE open_cells=${OPEN_CELLS:-0} open_rows=${OPEN_ROWS:-0} errors=$ERRS warnings=$WARNS deps_audit=$DEPS_STATE"

[ "$ERRS" -eq 0 ]
