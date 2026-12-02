#!/usr/bin/env bash
# Sincroniza a memória semântica (e o _resume.md) de todos os projetos adotantes
# desta máquina com um repositório git central (o "hub"), para que um agente
# remoto (um bot numa VM, uma rotina de investigação, outro computador) leia a
# mesma memória que o Claude Code lê aqui, e possa devolver o que aprendeu.
#
# Bidirecional e ADITIVO (nunca apaga, nunca sobrescreve sem guardar o perdedor):
#   1. pull --rebase do hub: absorve o que o agente remoto escreveu
#   2. por projeto, reconcilia ~/.claude/projects/<caminho>/memory/ com hub/memory/<slug>/
#      - arquivo que só um lado mudou desde o último sync: copia para o outro
#      - arquivo que os dois lados mudaram: vence o mais novo, e o perdedor é
#        PRESERVADO como <arquivo>.conflito-<sha> e listado no fim
#      - exceção: _resume.md é regenerado a cada /save e não tem valor histórico,
#        então em conflito vence o mais novo sem backup. A fonte local dele é
#        <projeto>/.claude-memory/_resume.md, nunca a pasta memory/.
#   3. commit + push do hub
#
# Arquivo com credencial real (padrões de token e chave privada) NÃO é publicado:
# fica só nesta máquina e é listado no fim. O guard pega formato conhecido, não
# senha escrita em texto corrido: segredo não se escreve em memória, nunca.
#
# Deleção NÃO é propagada: apagar memória é ato deliberado, feito à mão nos dois
# lados. Este script só acrescenta e atualiza.
#
# Configuração:
#   SECOND_BRAIN_HUB_REMOTE  URL git do hub (obrigatória; repositório PRIVADO)
#   SECOND_BRAIN_HUB         onde fica o clone local do hub
#                            (default: ~/.claude/second-brain-memory)
#   PROJECTS_DIR             diretório que contém os projetos
#                            (default: o diretório pai deste repositório)
#
# Uso:
#   ./sync-memory.sh                    # todos os adotantes com memória
#   ./sync-memory.sh <slug|caminho>     # só um projeto (é o que o /save chama)
#   ./sync-memory.sh --dry-run          # mostra o que faria, sem tocar em nada
#   ./sync-memory.sh --no-push          # reconcilia e commita, sem push

set -uo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECTS_DIR="${PROJECTS_DIR:-$(dirname "$SCRIPT_DIR")}"
HUB_REMOTE="${SECOND_BRAIN_HUB_REMOTE:-}"
HUB_DIR="${SECOND_BRAIN_HUB:-$HOME/.claude/second-brain-memory}"
CLAUDE_PROJECTS="$HOME/.claude/projects"

DRY_RUN=0
DO_PUSH=1
ONLY=""
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --no-push) DO_PUSH=0 ;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --*) echo "arg desconhecido: $arg (use --dry-run | --no-push | --help)" >&2; exit 2 ;;
    *) ONLY="$arg" ;;
  esac
done

ERR_TMP="$(mktemp)"
trap 'rm -f "$ERR_TMP"' EXIT

# --- hub: clona se ausente, senão pull --rebase ----------------------------------
if [ ! -d "$HUB_DIR/.git" ]; then
  if [ -z "$HUB_REMOTE" ]; then
    echo "ERRO: hub ausente em $HUB_DIR e SECOND_BRAIN_HUB_REMOTE não definida." >&2
    echo "      Crie um repositório PRIVADO vazio e exporte a URL dele nessa variável." >&2
    exit 2
  fi
  echo "Hub ausente: clonando $HUB_REMOTE em $HUB_DIR"
  if [ "$DRY_RUN" = 1 ]; then
    echo "(dry-run: não clonaria; nada mais a mostrar sem o hub)"; exit 0
  fi
  git clone -q "$HUB_REMOTE" "$HUB_DIR" || { echo "ERRO: clone falhou" >&2; exit 1; }
else
  echo "Hub: $HUB_DIR (pull --rebase)"
  # Base do merge de 3 vias = HEAD ANTES do pull, que é o último estado sincronizado.
  OLD_HEAD=$(git -C "$HUB_DIR" rev-parse HEAD 2>/dev/null || echo "")
  if [ "$DRY_RUN" = 0 ]; then
    if ! git -C "$HUB_DIR" pull --rebase --autostash -q 2>"$ERR_TMP"; then
      echo "ERRO: pull --rebase do hub falhou. Resolva à mão em $HUB_DIR e rode de novo." >&2
      cat "$ERR_TMP" >&2
      exit 1
    fi
  fi
fi
: "${OLD_HEAD:=}"   # clone novo: sem base, tudo é novo
mkdir -p "$HUB_DIR/memory"

# --- descobre os projetos ---------------------------------------------------------
declare -a TARGETS=()
if [ -n "$ONLY" ]; then
  if [ -d "$ONLY" ]; then TARGETS+=("$(cd "$ONLY" && pwd)")
  elif [ -d "$PROJECTS_DIR/$ONLY" ]; then TARGETS+=("$PROJECTS_DIR/$ONLY")
  else echo "projeto não encontrado: $ONLY" >&2; exit 2; fi
else
  # Dois níveis: projeto solto e subprojeto dentro de uma pasta guarda-chuva.
  # Varrer um nível só deixa subprojetos com memória viva apenas nesta máquina.
  for d in "$PROJECTS_DIR"/*/ "$PROJECTS_DIR"/*/*/; do
    [ -d "$d" ] || continue
    [ -f "${d}.claude/commands/save.md" ] || continue           # é adotante
    [ "$(cd "$d" && pwd)" = "$SCRIPT_DIR" ] && continue         # o próprio repo do tooling
    TARGETS+=("${d%/}")
  done
fi

# O hub indexa por nome da pasta: dois adotantes com o mesmo nome final escreveriam
# na mesma pasta do hub e um apagaria a memória do outro em silêncio. Falha alto.
declare -A SEEN_SLUG=()
for P in "${TARGETS[@]}"; do
  s=$(basename "$P")
  if [ -n "${SEEN_SLUG[$s]:-}" ]; then
    echo "ERRO: dois adotantes com o mesmo nome '$s': ${SEEN_SLUG[$s]} e $P" >&2
    echo "      O hub indexa por nome de pasta; renomeie um deles antes de sincronizar." >&2
    exit 1
  fi
  SEEN_SLUG[$s]="$P"
done

SHORT_SHA=$(git -C "$HUB_DIR" rev-parse --short HEAD 2>/dev/null || echo "novo")
echo "Hub @ $SHORT_SHA  |  projetos candidatos: ${#TARGETS[@]}"
[ "$DRY_RUN" = 1 ] && echo "(dry-run: nada será alterado)"
echo

# Guard de segredo: padrões de alta confiança, por prefixo e formato, para não
# barrar texto que só MENCIONA "password". Acrescente os prefixos dos seus serviços.
has_secret() { # <arquivo>: 0 se contém credencial real
  grep -qE \
    -e 'sk-[A-Za-z0-9]{20,}' \
    -e 'AKIA[0-9A-Z]{16}' \
    -e 'gh[pousr]_[A-Za-z0-9]{20,}' \
    -e 'xox[baprs]-[A-Za-z0-9-]{10,}' \
    -e 'eyJ[A-Za-z0-9_-]{18,}\.[A-Za-z0-9_-]{18,}\.' \
    -e '-----BEGIN [A-Z ]*PRIVATE KEY-----' \
    -e 'aws_secret_access_key["'\'' :=]+[A-Za-z0-9/+]{40}' \
    "$1" 2>/dev/null
}

declare -a CONFLICTS=() SECRETS=()

# difere <a> <b>: 0 se diferem (ausência conta como diferença, salvo os dois ausentes)
difere() {
  if [ -f "$1" ] && [ -f "$2" ]; then ! cmp -s "$1" "$2"; return; fi
  [ -f "$1" ] || [ -f "$2" ]
}

# Merge de 3 vias por arquivo, com base na versão do último sync (OLD_HEAD).
# Separa "só um lado mudou" (atualização normal, silenciosa) de "os dois mudaram"
# (conflito real: backup do perdedor e aviso).
reconcile_file() { # <relativo> <dir local> <dir hub>
  local rel="$1" a="$2/$1" b="$3/$1"
  local gitrel="${b#$HUB_DIR/}"
  local basetmp; basetmp="$(mktemp)"
  local has_base=0
  if [ -n "$OLD_HEAD" ] && git -C "$HUB_DIR" cat-file -e "$OLD_HEAD:$gitrel" 2>/dev/null; then
    git -C "$HUB_DIR" show "$OLD_HEAD:$gitrel" >"$basetmp" 2>/dev/null
    has_base=1
  fi

  local lchg=0 hchg=0
  if [ "$has_base" = 1 ]; then
    difere "$a" "$basetmp" && lchg=1
    difere "$b" "$basetmp" && hchg=1
  else
    [ -f "$a" ] && lchg=1
    [ -f "$b" ] && hchg=1
  fi
  rm -f "$basetmp"

  [ "$lchg" = 0 ] && [ "$hchg" = 0 ] && return                    # ninguém mudou

  if [ "$lchg" = 1 ] && [ "$hchg" = 0 ]; then                     # só o local mudou
    [ -f "$a" ] || return                                          # apagado aqui: não propaga
    [ "$DRY_RUN" = 0 ] && { mkdir -p "$(dirname "$b")"; cp -p "$a" "$b"; }
    echo "    -> hub   $rel"; return
  fi
  if [ "$lchg" = 0 ] && [ "$hchg" = 1 ]; then                     # só o hub mudou
    [ -f "$b" ] || return                                          # apagado no hub: não propaga
    [ "$DRY_RUN" = 0 ] && { mkdir -p "$(dirname "$a")"; cp -p "$b" "$a"; }
    echo "    -> local $rel"; return
  fi
  difere "$a" "$b" || return                                       # mudaram igual

  # Conflito real: vence o conteúdo mais novo. Do lado local, a data é o mtime do
  # arquivo. Do lado do hub, é a data de AUTORIA do último commit que tocou nele,
  # nunca o mtime: `git pull` carimba mtime=agora em tudo que traz, e conteúdo
  # velho recém-puxado passaria por "o mais novo", sobrescrevendo a versão local.
  local ma mb winner loser dst loc
  ma=$([ -f "$a" ] && stat -c %Y "$a" || echo 0)
  mb=$(git -C "$HUB_DIR" log -1 --format=%at -- "$gitrel" 2>/dev/null)
  [ -n "$mb" ] || mb=$([ -f "$b" ] && stat -c %Y "$b" || echo 0)
  if [ "$ma" -ge "$mb" ]; then winner="$a"; loser="$b"; dst="$b"; loc="hub"
  else winner="$b"; loser="$a"; dst="$a"; loc="local"; fi

  if [ "$rel" = "_resume.md" ]; then                               # descartável: sem backup
    [ "$DRY_RUN" = 0 ] && { mkdir -p "$(dirname "$dst")"; cp -p "$winner" "$dst"; }
    echo "    ~ _resume.md divergiu: venceu o mais novo ($loc recebe), sem backup"
    return
  fi
  if [ "$DRY_RUN" = 0 ]; then
    [ -f "$loser" ] && cp -p "$loser" "${loser}.conflito-${SHORT_SHA}"
    mkdir -p "$(dirname "$dst")"; cp -p "$winner" "$dst"
  fi
  echo "    ! conflito $rel: venceu o mais novo ($loc recebe); perdedor em *.conflito-${SHORT_SHA}"
  CONFLICTS+=("$rel")
}

declare -a R_SYNC=() R_EMPTY=()
for P in "${TARGETS[@]}"; do
  slug=$(basename "$P")
  mangled="${P//\//-}"                     # /home/voce/projetos/app -> -home-voce-projetos-app
  local_mem="$CLAUDE_PROJECTS/$mangled/memory"
  hub_mem="$HUB_DIR/memory/$slug"
  resume_src="$P/.claude-memory/_resume.md"

  if [ ! -d "$local_mem" ] && [ ! -d "$hub_mem" ]; then R_EMPTY+=("$slug"); continue; fi
  [ "$DRY_RUN" = 0 ] && mkdir -p "$local_mem" "$hub_mem"

  echo "$slug"
  # União dos .md dos dois lados. O _resume.md fica de fora daqui de propósito: no
  # hub ele mora em memory/<slug>/, mas do lado local a fonte é .claude-memory/,
  # e ele é reconciliado à parte logo abaixo. Sem esse filtro, o resume do hub
  # seria copiado para dentro da memória semântica e viraria recall de estado velho.
  mapfile -t files < <(
    { [ -d "$local_mem" ] && (cd "$local_mem" && find . -name '*.md' -not -name '_resume.md' -not -name '*.conflito-*' -printf '%P\n'); \
      [ -d "$hub_mem"   ] && (cd "$hub_mem"   && find . -name '*.md' -not -name '_resume.md' -not -name '*.conflito-*' -printf '%P\n'); } | sort -u
  )
  for f in "${files[@]}"; do
    if [ -f "$local_mem/$f" ] && has_secret "$local_mem/$f"; then
      echo "    X segredo, NÃO publica: $f"; SECRETS+=("$slug/$f"); continue
    fi
    reconcile_file "$f" "$local_mem" "$hub_mem"
  done

  if [ -f "$resume_src" ]; then reconcile_file "_resume.md" "$P/.claude-memory" "$hub_mem"; fi
  R_SYNC+=("$slug")
done

echo
if [ "$DRY_RUN" = 1 ]; then
  echo "(dry-run) projetos: ${#R_SYNC[@]}  |  sem memória: ${#R_EMPTY[@]}  |  conflitos: ${#CONFLICTS[@]}  |  segredos barrados: ${#SECRETS[@]}"
  exit 0
fi

if [ -n "$(git -C "$HUB_DIR" status --porcelain)" ]; then
  git -C "$HUB_DIR" add -A
  git -C "$HUB_DIR" commit -q -m "chore(memoria): sincroniza memória semântica${ONLY:+ ($ONLY)}

Sincronizado por sync-memory.sh."
  if [ "$DO_PUSH" = 1 ]; then
    if git -C "$HUB_DIR" push -q origin HEAD 2>"$ERR_TMP"; then
      echo "commit + push no hub OK"
    else
      echo "commit OK; push FALHOU:" >&2; cat "$ERR_TMP" >&2
    fi
  else
    echo "commit OK (--no-push)"
  fi
else
  echo "hub sem mudanças"
fi

echo
echo "== Resumo =="
echo "Projetos sincronizados: ${#R_SYNC[@]}  |  sem memória (pulados): ${#R_EMPTY[@]}"
[ ${#R_EMPTY[@]} -gt 0 ] && echo "Sem memória: ${R_EMPTY[*]}"
if [ ${#CONFLICTS[@]} -gt 0 ]; then
  echo "CONFLITOS (perdedor preservado em *.conflito-$SHORT_SHA; revise e apague o backup): ${CONFLICTS[*]}"
fi
if [ ${#SECRETS[@]} -gt 0 ]; then
  echo "NÃO publicados (credencial detectada; ficam só nesta máquina): ${SECRETS[*]}"
fi
exit 0
