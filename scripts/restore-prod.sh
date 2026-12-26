#!/bin/bash

# Restore completo de produção: MongoDB (todos os bancos) + S3 (se configurado)
# Uso: ./scripts/restore-prod.sh [config]   (padrão: ~/.config/rcaldas/restore-prod.env)
#
# O arquivo de config fica FORA do repo, 600, e só com credencial de LEITURA
# (desde 26/12/2026; antes era o .env.production do repo, com tudo de prod,
# inclusive escrita). Nunca ponha aqui MONGO_URI de app nem chave S3 de escrita.
#
# Variáveis no arquivo:
#   MONGO_BACKUP_URI  usuário com o papel `backup` -- enxerga TODOS os bancos
#                     do servidor (rcaldas, bndes, ...). Recomendado.
#   MONGO_URI         alternativa: usuário de um app, que só enxerga o banco
#                     dele (o rcaldas é dbOwner só de `rcaldas`).
#   S3_HOST, S3_KEY, S3_SECRET  opcionais

set -e

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log()  { echo -e "${GREEN}[$(date +'%H:%M:%S')] $1${NC}"; }
warn() { echo -e "${YELLOW}[$(date +'%H:%M:%S')] $1${NC}"; }
error(){ echo -e "${RED}[$(date +'%H:%M:%S')] $1${NC}"; }
info() { echo -e "${BLUE}[$(date +'%H:%M:%S')] $1${NC}"; }

CONFIG_FILE="${1:-$HOME/.config/rcaldas/restore-prod.env}"
if [ ! -f "$CONFIG_FILE" ]; then
    error "Arquivo não encontrado: $CONFIG_FILE"
    error "Uso: $0 [config.env]   (padrão: ~/.config/rcaldas/restore-prod.env)"
    error "Obrigatório: MONGO_BACKUP_URI (ou MONGO_URI)"
    error "Opcional:    S3_HOST, S3_KEY, S3_SECRET"
    exit 1
fi

BACKUP_DIR="backup-$(date +%Y%m%d-%H%M%S)"

get_config_var() { grep "^$1=" "$CONFIG_FILE" 2>/dev/null | cut -d'=' -f2- | tr -d '"'; }
get_env_var()    { grep "^$1=" .env 2>/dev/null | cut -d'=' -f2- | tr -d '"'; }

# S3 de qualquer lado (Garage do compose, provedor publico, host local): ver lib.
# shellcheck source=lib-s3.sh
source "$(dirname "$0")/lib-s3.sh"

# Imagem só pra rodar mongodump/mongorestore/mongosh. Mesma versão do
# servidor (prod e o compose de dev usam mongo:8.0), e é a que já está em
# cache nos hosts: era mongo:7, que não estava baixada no tp, e o pull
# anônimo do Docker Hub caiu no limite (429) e derrubou o backup inteiro.
MONGO_IMAGE="${MONGO_IMAGE:-mongo:8.0}"

# Senha nunca no terminal: o log ia junto pra onde a saída fosse colada.
mask_uri() { echo "$1" | sed -E 's|(://[^:/@]+):[^@]*@|\1:***@|'; }

# Remove o caminho do banco do URI para conectar ao servidor inteiro
# mongodb://user:pass@host:port/dbname?params -> mongodb://user:pass@host:port/?params
server_uri() {
    # mongodb+srv incluído: sem isso o banco ficava no URI e o mongodump
    # exportava só ele, apesar do "todos os bancos" no log.
    echo "$1" | sed -E 's|(mongodb(\+srv)?://[^/]+)/[^?]*(\?.*)?|\1/\3|'
}

extract_mongo_creds() {
    echo "$1" | sed -n 's|mongodb://\([^:]*\):\([^@]*\)@.*|\1 \2|p'
}

# === CARREGAR CONFIGURAÇÕES ===
log "📋 Carregando configurações..."

PROD_MONGO_URI=$(get_config_var "MONGO_BACKUP_URI")
PROD_MONGO_SCOPE=servidor
if [ -z "$PROD_MONGO_URI" ]; then
    PROD_MONGO_URI=$(get_config_var "MONGO_URI")
    PROD_MONGO_SCOPE=app
fi
[ -z "$PROD_MONGO_URI" ] && { error "MONGO_BACKUP_URI/MONGO_URI ausente no arquivo de configuração"; exit 1; }

PROD_S3_HOST=$(get_config_var "S3_HOST")
PROD_S3_KEY=$(get_config_var "S3_KEY")
PROD_S3_SECRET=$(get_config_var "S3_SECRET")
PROD_S3_REGION=$(get_config_var "S3_REGION"); PROD_S3_REGION=${PROD_S3_REGION:-us-east-1}

HAS_PROD_S3=false
[ -n "$PROD_S3_HOST" ] && [ -n "$PROD_S3_KEY" ] && [ -n "$PROD_S3_SECRET" ] && HAS_PROD_S3=true

LOCAL_MONGO_URI=$(get_env_var "MONGO_URI")
[ -z "$LOCAL_MONGO_URI" ] && { error "MONGO_URI ausente no .env local"; exit 1; }

LOCAL_S3_HOST=$(get_env_var "S3_HOST")
LOCAL_S3_KEY=$(get_env_var "S3_KEY")
LOCAL_S3_SECRET=$(get_env_var "S3_SECRET")
LOCAL_S3_REGION=$(get_env_var "S3_REGION"); LOCAL_S3_REGION=${LOCAL_S3_REGION:-us-east-1}

HAS_LOCAL_S3=false
[ -n "$LOCAL_S3_HOST" ] && [ -n "$LOCAL_S3_KEY" ] && [ -n "$LOCAL_S3_SECRET" ] && HAS_LOCAL_S3=true


PROD_SERVER_URI=$(server_uri "$PROD_MONGO_URI")

# Detectar se o MongoDB local é externo (host/porta) ou interno (service name dentro do compose)
IS_EXTERNAL_MONGO=false
if echo "$LOCAL_MONGO_URI" | grep -qE 'localhost|host\.docker\.internal|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+'; then
    IS_EXTERNAL_MONGO=true
fi

if $IS_EXTERNAL_MONGO; then
    # Substituir host.docker.internal por 127.0.0.1 para uso com --network=host
    RESTORE_URI=$(echo "$LOCAL_MONGO_URI" | sed 's/host\.docker\.internal/127.0.0.1/g; s/localhost/127.0.0.1/g')
    LOCAL_SERVER_URI=$(server_uri "$RESTORE_URI")
    MONGO_NET_ARGS="--network=host"
else
    COMPOSE_NET="$(basename "$(pwd)")_default"
    RESTORE_URI="$LOCAL_MONGO_URI"
    LOCAL_SERVER_URI=$(server_uri "$RESTORE_URI")
    MONGO_NET_ARGS="--network=$COMPOSE_NET"
fi

MONGO_CREDS=($(extract_mongo_creds "$RESTORE_URI"))
MONGO_USER="${MONGO_CREDS[0]}"
MONGO_PASS="${MONGO_CREDS[1]}"

log "🚀 Iniciando restauração completa de produção..."
info "   Mongo prod:  $(mask_uri "$PROD_SERVER_URI")"
$IS_EXTERNAL_MONGO \
    && info "   Mongo local: $(mask_uri "$LOCAL_SERVER_URI") (porta do projeto car — certifique-se de que o car está rodando)" \
    || info "   Mongo local: via rede $COMPOSE_NET"
$HAS_PROD_S3 \
    && info "   S3 prod:     $PROD_S3_HOST" \
    || warn "   S3:          não configurado no config de produção — será ignorado"

mkdir -p "$BACKUP_DIR"

# === FASE 1: BACKUP MONGODB (TODOS OS BANCOS) ===
log "📥 Fazendo backup do MongoDB de produção (todos os bancos)..."
if docker run --rm --user "$(id -u):$(id -g)" \
    -v "$(pwd)/$BACKUP_DIR:/backup" "$MONGO_IMAGE" \
    mongodump --uri="$PROD_SERVER_URI" --out="/backup" --gzip --quiet; then
    log "✅ Backup MongoDB concluído"
    BACKUP_DBS=$(ls "$BACKUP_DIR" | grep -v '^s3' | grep -v '^admin$' | tr '\n' ' ')
    info "   Bancos exportados: $BACKUP_DBS"
    # O mongodump não reclama do que não consegue ver: sem permissão em
    # outros bancos ele exporta só os visíveis e sai com sucesso.
    [ "$PROD_MONGO_SCOPE" = app ] && \
        warn "   ⚠️  Usando MONGO_URI (usuário de app): só os bancos dele. Defina MONGO_BACKUP_URI pra pegar todos."
else
    error "❌ Falha no backup MongoDB"
    exit 1
fi

# === FASE 2: BACKUP S3 (SE CONFIGURADO) ===
if $HAS_PROD_S3; then
    log "📥 Fazendo backup do S3 de produção..."
    mkdir -p "$BACKUP_DIR/s3"
    # rclone e nao minio/mc: a imagem do mc deixou de ser publica. Mesma
    # ferramenta do backup diario (served-scripts/partials/dump-s3-sync.sh).
    # Cada bucket vira uma pasta em s3/, que e' o layout que o restore espera.
    # A origem pode ser um servico do compose (ex.: migrar do Garage local).
    s3_ensure_service "$PROD_S3_HOST" || warn "⚠️  S3 de origem local nao ficou pronto"
    s3_rclone prod "$PROD_S3_HOST" "$PROD_S3_KEY" "$PROD_S3_SECRET" "$PROD_S3_REGION" \
        -v "$(pwd)/$BACKUP_DIR/s3:/data" -- sync prod: /data --fast-list -q 2>"$BACKUP_DIR/s3-erro.log" \
        && { log "✅ Backup S3 concluído"; rm -f "$BACKUP_DIR/s3-erro.log"; } \
        || { warn "⚠️  Falha no backup S3 (continuando sem arquivos S3):"
             tail -5 "$BACKUP_DIR/s3-erro.log" | sed 's/^/      /'; }
else
    warn "⚠️  Backup S3 ignorado (S3_HOST/S3_KEY/S3_SECRET ausentes no config de produção)"
fi

# === FASE 3: PREPARAR SERVIÇOS LOCAIS ===
if $IS_EXTERNAL_MONGO; then
    warn "⏭️  MongoDB em $(mask_uri "$LOCAL_SERVER_URI") (porta do projeto car no host)"
    info "   Para garantir conectividade: cd ~/car && docker compose up -d mongo"
else
    log "🔄 Reiniciando serviços locais..."
    docker compose down >/dev/null 2>&1 || true
    SERVICES_TO_START="mongo redis"
    # S3 local nao entra aqui: pode nem ser do compose (troca de provedor).
    # s3_ensure_service sobe e espera so' se o endpoint for um servico.
    docker compose up -d $SERVICES_TO_START >/dev/null 2>&1
fi

# === FASE 4: AGUARDAR MONGODB LOCAL ===
log "⏳ Aguardando MongoDB local..."
for i in {1..30}; do
    if docker run --rm $MONGO_NET_ARGS "$MONGO_IMAGE" \
        mongosh "$LOCAL_SERVER_URI" --eval "db.runCommand('ping')" --quiet >/dev/null 2>&1; then
        break
    fi
    if [ "$i" -eq 30 ]; then
        error "❌ MongoDB local não respondeu após 60s"
        $IS_EXTERNAL_MONGO && error "   Execute antes: cd ~/car && docker compose up -d mongo"
        exit 1
    fi
    sleep 2
done
log "✅ MongoDB local pronto"

if $HAS_LOCAL_S3; then
    log "⏳ Aguardando S3 de destino ($LOCAL_S3_HOST)..."
    s3_ensure_service "$LOCAL_S3_HOST" || warn "⚠️  S3 local nao ficou pronto -- o restore do S3 deve falhar"
fi

# === FASE 5: RESTAURAR MONGODB ===
log "📤 Restaurando MongoDB (substituindo todos os dados existentes)..."
if docker run --rm $MONGO_NET_ARGS \
    -v "$(pwd)/$BACKUP_DIR:/backup" "$MONGO_IMAGE" \
    mongorestore --uri="$LOCAL_SERVER_URI" --gzip --drop \
        --nsExclude="admin.*" --nsExclude="local.*" --nsExclude="config.*" \
        "/backup" --quiet; then
    log "✅ Restore MongoDB concluído"
else
    error "❌ Falha no restore MongoDB"
    exit 1
fi

# === FASE 6: RESTAURAR S3 (SE CONFIGURADO NOS DOIS LADOS) ===
if $HAS_PROD_S3 && $HAS_LOCAL_S3; then
    log "📤 Restaurando S3..."
    if [ -d "$BACKUP_DIR/s3" ] && [ "$(ls -A "$BACKUP_DIR/s3" 2>/dev/null)" ]; then
        # sync = espelho: cria os buckets que faltam (a chave de dev pode,
        # ver garage/init.sh) e apaga o que nao existe mais em producao.
        s3_rclone dest "$LOCAL_S3_HOST" "$LOCAL_S3_KEY" "$LOCAL_S3_SECRET" "$LOCAL_S3_REGION" \
            -v "$(pwd)/$BACKUP_DIR/s3:/data:ro" -- sync /data dest: --fast-list -q >/dev/null \
            && log "✅ Restore S3 concluído" \
            || warn "⚠️  Falha no restore S3 (dados MongoDB restaurados com sucesso)"
    else
        warn "⚠️  Nenhum arquivo S3 para restaurar"
    fi
elif $HAS_PROD_S3 && ! $HAS_LOCAL_S3; then
    warn "⚠️  S3 produção foi copiado mas local não tem S3 configurado"
    info "   Arquivos disponíveis em: $BACKUP_DIR/s3"
fi

# === FASE 7: INICIAR APLICAÇÃO COMPLETA ===
if ! $IS_EXTERNAL_MONGO; then
    log "🚀 Iniciando aplicação completa..."
    docker compose up -d >/dev/null 2>&1
fi

# === FASE 8: VERIFICAÇÃO FINAL ===
log "📊 Verificando dados importados..."
sleep 3

info "📊 MongoDB — todos os bancos restaurados:"
docker run --rm $MONGO_NET_ARGS "$MONGO_IMAGE" \
    mongosh "$LOCAL_SERVER_URI" --quiet --eval "
    const dbs = db.getMongo().getDB('admin')
        .adminCommand({ listDatabases: 1 }).databases
        .filter(d => !['admin','local','config'].includes(d.name));
    if (dbs.length === 0) { print('  (nenhum banco encontrado)'); quit(); }
    dbs.forEach(d => {
        const database = db.getMongo().getDB(d.name);
        const collections = database.getCollectionNames();
        print('');
        print('=== ' + d.name + ' ===');
        if (collections.length === 0) { print('  (sem coleções)'); return; }
        collections.forEach(c => {
            try {
                const count = database[c].countDocuments();
                print('  ' + c + ': ' + count + ' documentos');
            } catch(e) { print('  ' + c + ': (erro ao contar)'); }
        });
    });
" 2>/dev/null || warn "⚠️  Verificação MongoDB falhou"

if $HAS_PROD_S3 && $HAS_LOCAL_S3; then
    info ""
    info "📊 S3 local:"
    s3_rclone dest "$LOCAL_S3_HOST" "$LOCAL_S3_KEY" "$LOCAL_S3_SECRET" "$LOCAL_S3_REGION" -- \
        size dest: --fast-list 2>/dev/null | sed 's/^/  /' || echo '  (nenhum arquivo)'
fi

log ""
log "🎉 Restauração completa concluída!"
log "💾 Backup salvo em: $BACKUP_DIR"
info "ℹ️  Para restaurar novamente: ./scripts/restore-prod.sh $CONFIG_FILE"
