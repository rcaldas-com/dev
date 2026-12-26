#!/bin/bash
# Copia dados (Mongo: todos os bancos; S3: todos os buckets) de uma ORIGEM
# para um DESTINO. Substitui restore-prod.sh e restore-local.sh (12/2026).
#
#   ./scripts/copiar-dados.sh                         prod -> dev (o uso comum)
#   ./scripts/copiar-dados.sh --de prod --para storj-novo --so s3
#                                                     trocar de provedor de S3
#   ./scripts/copiar-dados.sh --de dev --para prod-escrita
#                                                     dev -> producao
#   ./scripts/copiar-dados.sh --de ~/backups/backup-... --para dev
#                                                     backup ja baixado -> dev
#
# Opcoes:
#   --de PERFIL|PASTA   origem (padrao: prod)
#   --para PERFIL       destino (padrao: dev)
#   --de-s3 PASTA       pasta do S3 quando vem separada da do Mongo (backup
#                       diario do bag: dados-mongodb/ e dados-s3/ sao dois)
#   --so mongo|s3       so uma das partes
#   --bancos a,b        so esses bancos do Mongo
#   --sim               nao pergunta (so vale com destino dev)
#
# PERFIL = conjunto MONGO_URI, S3_HOST, S3_KEY, S3_SECRET, S3_REGION (opcional):
#   dev    o .env deste repositorio
#   outro  variaveis com o nome do perfil como prefixo no ~/.env_bash (600,
#          fora de repo e do Syncthing): perfil "prod" = PROD_MONGO_URI,
#          PROD_S3_HOST...; perfil "prod-escrita" = PROD_ESCRITA_MONGO_URI...
#          Valor entre aspas simples: o arquivo e' shell (& e ? da URI).
# O perfil "prod" e' SO' LEITURA (usuario `backup` do Mongo, chave Read+List do
# Storj). Escrever em producao pede um perfil a parte, com credencial
# temporaria, apagado depois do uso.
#
# Travas quando o destino NAO e' o dev:
#   - o perfil precisa ter <PERFIL>_DESTINO=permitido (o prod nunca tem);
#   - mostra o que vai ser sobrescrito e pede o nome do perfil digitado;
#   - faz uma copia do destino ANTES de sobrescrever (backup-antes-*).
# Mongo: mongorestore --drop (cada colecao copiada substitui a do destino;
# bancos/colecoes que so existem no destino ficam). S3: sync por bucket
# (o bucket fica igual ao da origem; buckets que so existem no destino ficam).
#
# Credencial nunca em linha de comando (apareceria no `ps` de qualquer usuario):
# Mongo vai por arquivo --config temporario (600), S3 por variavel de ambiente.

set -euo pipefail
cd "$(dirname "$0")/.."
RAIZ=$(pwd)
# shellcheck source=lib-s3.sh
source scripts/lib-s3.sh

ENV_LOCAL="${ENV_LOCAL:-$HOME/.env_bash}"
BACKUPS_DIR="${BACKUPS_DIR:-$HOME/backups}"
MONGO_IMAGE="${MONGO_IMAGE:-mongo:8.0}"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { echo -e "${GREEN}[$(date +%H:%M:%S)] $*${NC}"; }
warn() { echo -e "${YELLOW}[$(date +%H:%M:%S)] $*${NC}"; }
erro() { echo -e "${RED}[$(date +%H:%M:%S)] $*${NC}" >&2; }
info() { echo -e "${BLUE}[$(date +%H:%M:%S)] $*${NC}"; }
uso()  { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

DE=prod PARA=dev DE_S3="" SO="" BANCOS="" SIM=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --de) DE="$2"; shift 2 ;;
    --para) PARA="$2"; shift 2 ;;
    --de-s3) DE_S3="$2"; shift 2 ;;
    --so) SO="$2"; shift 2 ;;
    --bancos) BANCOS="$2"; shift 2 ;;
    --sim) SIM=true; shift ;;
    -h|--help) uso 0 ;;
    *) erro "opcao desconhecida: $1"; uso 2 ;;
  esac
done
[[ -z "$SO" || "$SO" == mongo || "$SO" == s3 ]] || { erro "--so: mongo ou s3"; exit 2; }
FAZ_MONGO=true FAZ_S3=true
[[ "$SO" == s3 ]] && FAZ_MONGO=false
[[ "$SO" == mongo ]] && FAZ_S3=false

umask 077
TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD"' EXIT

# --- perfis ------------------------------------------------------------------

prefixo() { # perfil -> prefixo das variaveis ("" no dev)
  [[ "$1" == dev ]] && return 0
  printf '%s_' "$(printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_')"
}
arquivo_perfil() { if [[ "$1" == dev ]]; then echo "$RAIZ/.env"; else echo "$ENV_LOCAL"; fi; }
var_de() { # arquivo VAR -> valor (sem aspas; aceita "export ")
  grep -E "^(export +)?$2=" "$1" 2>/dev/null | head -1 | sed -E 's/^export +//' | cut -d= -f2- | tr -d '\r' | sed -E 's/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/' || true
}
sem_senha() { printf '%s' "$1" | sed -E 's#(://[^:/@]+):[^@]*@#\1:***@#'; }
# URI sem o banco no caminho: o dump/restore e' do servidor inteiro.
uri_servidor() { printf '%s' "$1" | sed -E 's#(mongodb(\+srv)?://[^/]+)/[^?]*(\?.*)?#\1/\3#'; }

# Carrega um lado: prefixo (O/D) e perfil. Define <P>_MONGO, <P>_MONGO_NET,
# <P>_S3_HOST/KEY/SECRET/REGION, <P>_PASTA (origem pasta), <P>_ARQ.
carrega() {
  local p=$1 nome=$2 arq uri net=() px
  if [[ -d "$nome" ]]; then
    [[ "$p" == O ]] || { erro "destino nao pode ser pasta: $nome"; exit 2; }
    printf -v "${p}_PASTA" '%s' "$(cd "$nome" && pwd)"
    printf -v "${p}_ARQ" '%s' ""
    return
  fi
  arq=$(arquivo_perfil "$nome"); px=$(prefixo "$nome")
  grep -qE "^(export +)?${px}(MONGO_URI|MONGO_BACKUP_URI|S3_HOST)=" "$arq" 2>/dev/null \
    || { erro "perfil '$nome' nao existe (${px}MONGO_URI / ${px}S3_HOST em $arq)"; exit 1; }
  printf -v "${p}_PASTA" '%s' ""
  printf -v "${p}_ARQ" '%s' "$arq"
  uri=$(var_de "$arq" "${px}MONGO_BACKUP_URI"); [[ -n "$uri" ]] || uri=$(var_de "$arq" "${px}MONGO_URI")
  # Dev: Mongo do compose (nome de servico) ou exposto no host.
  if [[ "$nome" == dev ]]; then
    if printf '%s' "$uri" | grep -qE 'localhost|host\.docker\.internal|127\.0\.0\.1'; then
      uri=$(printf '%s' "$uri" | sed 's/host\.docker\.internal/127.0.0.1/g; s/localhost/127.0.0.1/g')
      net=(--network=host)
    else
      net=("--network=$(basename "$RAIZ")_default")
    fi
  fi
  printf -v "${p}_MONGO" '%s' "$( [[ -n "$uri" ]] && uri_servidor "$uri" )"
  printf -v "${p}_MONGO_NET" '%s' "${net[*]:-}"
  printf -v "${p}_S3_HOST" '%s' "$(var_de "$arq" "${px}S3_HOST")"
  printf -v "${p}_S3_KEY" '%s' "$(var_de "$arq" "${px}S3_KEY")"
  printf -v "${p}_S3_SECRET" '%s' "$(var_de "$arq" "${px}S3_SECRET")"
  local reg; reg=$(var_de "$arq" "${px}S3_REGION")
  printf -v "${p}_S3_REGION" '%s' "${reg:-us-east-1}"
}
tem_s3() { local h="${1}_S3_HOST" k="${1}_S3_KEY" s="${1}_S3_SECRET"; [[ -n "${!h}" && -n "${!k}" && -n "${!s}" ]]; }

# --- Mongo: credencial por arquivo, nunca em argv ------------------------------

mongo_tool() { # rede uri ferramenta [docker -v ...] -- args
  local rede=$1 uri=$2 tool=$3; shift 3
  local vols=(); while [[ $# -gt 0 && "$1" != "--" ]]; do vols+=("$1"); shift; done
  [[ "${1:-}" == "--" ]] && shift
  local cfg; cfg=$(mktemp "$TMPD/mongo.XXXXXX")
  printf 'uri: "%s"\n' "$uri" > "$cfg"
  # shellcheck disable=SC2086 # $rede vazio ou um argumento
  docker run --rm $rede --user "$(id -u):$(id -g)" -v "$cfg:/run/cfg.yml:ro" "${vols[@]}" \
    --entrypoint "$tool" "$MONGO_IMAGE" --config=/run/cfg.yml "$@"
  rm -f "$cfg"
}
mongo_js() { # rede uri script-js  (a URI vai por variavel de ambiente)
  local rede=$1; export MURI=$2
  # shellcheck disable=SC2086
  docker run --rm -i $rede -e MURI --entrypoint mongosh "$MONGO_IMAGE" --nodb --quiet --file /dev/stdin <<< "$3"
  unset MURI
}
JS_RESUMO='const c = connect(process.env.MURI);
const dbs = c.getMongo().getDB("admin").adminCommand({listDatabases: 1}).databases
  .filter(d => !["admin","local","config"].includes(d.name));
if (!dbs.length) print("  (nenhum banco)");
dbs.forEach(d => { const x = c.getMongo().getDB(d.name); let n = 0;
  const cols = x.getCollectionNames(); cols.forEach(k => { try { n += x[k].estimatedDocumentCount(); } catch (e) {} });
  print("  " + d.name + ": " + cols.length + " colecoes, " + n + " documentos"); });'

ns_args() { # --nsInclude por banco pedido
  local b; [[ -z "$BANCOS" ]] && return 0
  for b in ${BANCOS//,/ }; do printf '%s\n' "--nsInclude=$b.*"; done
}
dump_mongo() { # prefixo pasta-destino
  local u="${1}_MONGO" n="${1}_MONGO_NET" out=$2 b
  mkdir -p "$out"
  if [[ -z "$BANCOS" ]]; then
    mongo_tool "${!n}" "${!u}" mongodump -v "$out:/out" -- --out=/out --gzip --quiet
  else # mongodump aceita um --db so': um por vez
    for b in ${BANCOS//,/ }; do
      mongo_tool "${!n}" "${!u}" mongodump -v "$out:/out" -- --out=/out --gzip --quiet "--db=$b"
    done
  fi
}
restore_mongo() { # pasta (bancos na raiz) -- gzip detectado
  local dir=$1 gz=() ns=()
  [[ -n "$(find "$dir" -maxdepth 2 -name '*.bson.gz' -print -quit)" ]] && gz=(--gzip)
  mapfile -t ns < <(ns_args)
  mongo_tool "$D_MONGO_NET" "$D_MONGO" mongorestore -v "$dir:/in:ro" -- \
    --drop "${gz[@]}" --nsExclude='admin.*' --nsExclude='local.*' --nsExclude='config.*' \
    --nsExclude='s3.*' "${ns[@]}" --quiet /in
}

# --- S3 -----------------------------------------------------------------------

dump_s3() { # prefixo pasta
  local p=$1 out=$2 h="${1}_S3_HOST" k="${1}_S3_KEY" s="${1}_S3_SECRET" r="${1}_S3_REGION"
  mkdir -p "$out"
  s3_ensure_service "${!h}" || warn "S3 ${!h} nao ficou pronto"
  s3_rclone src "${!h}" "${!k}" "${!s}" "${!r}" -v "$out:/data" -- sync src: /data --fast-list -q
}
restore_s3() { # pasta com um diretorio por bucket
  local dir=$1 b
  s3_ensure_service "$D_S3_HOST" || warn "S3 de destino nao ficou pronto"
  for b in "$dir"/*/; do
    b=$(basename "$b")
    info "   bucket $b"
    s3_rclone dst "$D_S3_HOST" "$D_S3_KEY" "$D_S3_SECRET" "$D_S3_REGION" -v "$dir/$b:/data:ro" -- \
      sync /data "dst:$b" --fast-list -q
  done
}

# --- plano --------------------------------------------------------------------

carrega O "$DE"
carrega D "$PARA"
[[ "$DE" != "$PARA" ]] || { erro "origem e destino iguais"; exit 2; }

if [[ -n "$O_PASTA" ]]; then
  O_MONGO_DIR="$O_PASTA"
  O_S3_DIR="${DE_S3:-}"; [[ -z "$O_S3_DIR" && -d "$O_PASTA/s3" ]] && O_S3_DIR="$O_PASTA/s3"
  $FAZ_MONGO && [[ -z "$(find "$O_PASTA" -maxdepth 2 \( -name '*.bson' -o -name '*.bson.gz' \) -print -quit)" ]] \
    && { warn "nenhum dump do Mongo em $O_PASTA"; FAZ_MONGO=false; }
  $FAZ_S3 && [[ -z "$O_S3_DIR" ]] && { warn "sem pasta do S3 na origem (use --de-s3)"; FAZ_S3=false; }
else
  $FAZ_MONGO && [[ -z "$O_MONGO" ]] && { warn "origem sem MONGO_URI"; FAZ_MONGO=false; }
  $FAZ_S3 && ! tem_s3 O && { warn "origem sem S3_* -- S3 fica de fora"; FAZ_S3=false; }
fi
$FAZ_MONGO && [[ -z "$D_MONGO" ]] && { warn "destino sem MONGO_URI"; FAZ_MONGO=false; }
$FAZ_S3 && ! tem_s3 D && { warn "destino sem S3_* -- S3 fica de fora"; FAZ_S3=false; }
$FAZ_MONGO || $FAZ_S3 || { erro "nada a copiar"; exit 1; }

log "Origem:  $DE"
[[ -n "$O_PASTA" ]] || { $FAZ_MONGO && info "   Mongo $(sem_senha "$O_MONGO")"; $FAZ_S3 && info "   S3    $O_S3_HOST"; }
log "Destino: $PARA"
$FAZ_MONGO && info "   Mongo $(sem_senha "$D_MONGO")${BANCOS:+ (so: $BANCOS)}"
$FAZ_S3 && info "   S3    $D_S3_HOST"

STAMP=$(date +%Y%m%d-%H%M%S)
mkdir -p "$BACKUPS_DIR"

if [[ "$PARA" != dev ]]; then
  [[ "$(var_de "$D_ARQ" "$(prefixo "$PARA")DESTINO")" == permitido ]] \
    || { erro "o perfil '$PARA' nao tem $(prefixo "$PARA")DESTINO=permitido: nao e' destino"; exit 1; }
  warn ""
  warn "ATENCAO: vai SOBRESCREVER dados em '$PARA'."
  $FAZ_MONGO && { warn "Mongo hoje no destino:"; mongo_js "$D_MONGO_NET" "$D_MONGO" "$JS_RESUMO" || true; }
  $FAZ_MONGO && warn "Secrets do wallet cifradas com outra WALLET_SECRETS_KEY nao abrem no destino."
  read -r -p "Digite o nome do perfil de destino para continuar: " conf < /dev/tty
  [[ "$conf" == "$PARA" ]] || { erro "cancelado"; exit 1; }
  ANTES="$BACKUPS_DIR/backup-antes-$PARA-$STAMP"
  log "Copia de seguranca do destino em $ANTES"
  $FAZ_MONGO && dump_mongo D "$ANTES"
  $FAZ_S3 && dump_s3 D "$ANTES/s3"
elif ! $SIM; then
  read -r -p "Substituir os dados do dev pelos de '$DE'? [s/N] " conf < /dev/tty
  [[ "$conf" == s || "$conf" == S ]] || { erro "cancelado"; exit 1; }
fi

# --- execucao -----------------------------------------------------------------

if [[ -z "$O_PASTA" ]]; then
  PASTA="$BACKUPS_DIR/backup-$STAMP-$DE"
  if $FAZ_MONGO; then
    log "Exportando o Mongo de '$DE'..."; dump_mongo O "$PASTA"
    info "   bancos: $(find "$PASTA" -mindepth 1 -maxdepth 1 -type d ! -name s3 ! -name admin -printf '%f ' )"
  fi
  if $FAZ_S3; then log "Copiando o S3 de '$DE'..."; dump_s3 O "$PASTA/s3"; fi
  O_MONGO_DIR="$PASTA"; O_S3_DIR="$PASTA/s3"
fi

if [[ "$PARA" == dev ]]; then
  log "Subindo mongo e redis do dev..."
  docker compose up -d mongo redis >/dev/null 2>&1 || true
  for i in $(seq 1 30); do
    mongo_js "$D_MONGO_NET" "$D_MONGO" 'connect(process.env.MURI).runCommand({ping:1})' >/dev/null 2>&1 && break
    [[ "$i" -eq 30 ]] && { erro "Mongo do dev nao respondeu em 60s"; exit 1; }
    sleep 2
  done
fi

if $FAZ_MONGO; then log "Restaurando o Mongo em '$PARA'..."; restore_mongo "$O_MONGO_DIR"; fi
if $FAZ_S3; then log "Restaurando o S3 em '$PARA'..."; restore_s3 "$O_S3_DIR"; fi

[[ "$PARA" == dev ]] && docker compose up -d >/dev/null 2>&1 || true

log "Resultado em '$PARA':"
$FAZ_MONGO && { mongo_js "$D_MONGO_NET" "$D_MONGO" "$JS_RESUMO" || warn "resumo do Mongo falhou"; }
$FAZ_S3 && { s3_rclone dst "$D_S3_HOST" "$D_S3_KEY" "$D_S3_SECRET" "$D_S3_REGION" -- size dst: --fast-list 2>/dev/null | sed 's/^/  /' || true; }

log "Concluido."
[[ -n "$O_PASTA" ]] || info "Copia da origem: $PASTA"
if [[ "$PARA" != dev ]]; then
  warn "Copia do destino antes da troca: $ANTES"
  warn "Perfil de escrita: apague as $(prefixo "$PARA")* do $D_ARQ e revogue as"
  warn "credenciais temporarias (usuario do Mongo, chave do S3 no provedor)."
fi
