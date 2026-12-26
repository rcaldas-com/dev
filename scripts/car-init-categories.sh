#!/bin/bash

# Inicializa as categorias padrão de manutenção do car (coleção
# repair_categories). Não faz nada se já houver alguma categoria.
#
# Roda DENTRO do container do car, com o MONGO_URI que já está no ambiente
# dele: a credencial nunca sai do host nem passa por arquivo ou linha de
# comando. Até 12/2026 o script lia o MONGO_URI de um .env passado como
# argumento (o .env.production do tp, com credencial de ESCRITA em prod).
#
# Uso, da raiz do repositório:
#   ./scripts/car-init-categories.sh          # dev (docker-compose.yml)
#   ./scripts/car-init-categories.sh --prod   # no us (docker-compose.prod.yml)

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
NC='\033[0m'

cd "$(dirname "$0")/.."

case "${1:-}" in
    --prod) COMPOSE_FILE=docker-compose.prod.yml ;;
    "")     COMPOSE_FILE=docker-compose.yml ;;
    *)      echo "Uso: $0 [--prod]" >&2; exit 2 ;;
esac

echo -e "${BLUE}🚀 Inicializando categorias de manutenção ($COMPOSE_FILE)...${NC}\n"

# Serviço 'car', não 'web': rodar no 'web' apontaria pro container errado,
# que sobe, tem rede e não reclama -- o erro só apareceria no resultado.
if [ -z "$(docker compose -f "$COMPOSE_FILE" ps --status running -q car)" ]; then
    echo -e "${RED}❌ Container 'car' não está rodando ($COMPOSE_FILE)${NC}"
    exit 1
fi

# O driver do Mongo já vem no node_modules do car (dev e imagem de prod).
if docker compose -f "$COMPOSE_FILE" exec -T car node - <<'EOFJS'
const { MongoClient } = require('mongodb');

const defaultCategories = [
  { id: 'motor', name: 'Motor', description: 'Motor, combustível, arrefecimento, escapamento, fixação do motor', icon: 'engine', order: 1 },
  { id: 'iluminacao', name: 'Iluminação', description: 'Faróis, lanternas, lâmpadas e sistema elétrico de iluminação', icon: 'lightbulb', order: 2 },
  { id: 'transmissao', name: 'Transmissão', description: 'Câmbio, cardã, diferencial e componentes de transmissão', icon: 'cog', order: 3 },
  { id: 'suspensao', name: 'Suspensão', description: 'Amortecedores, molas, bandejas, bieletas, direção e alinhamento', icon: 'arrows-alt-v', order: 4 },
  { id: 'pneus_rodas_freios', name: 'Pneus, Rodas e Freios', description: 'Pneus, rodas, freios, pastilhas, discos e sistema de frenagem', icon: 'circle', order: 5 },
  { id: 'manutencao_geral', name: 'Manutenção Geral', description: 'Limpezas, lubrificações e manutenções periódicas gerais', icon: 'tools', order: 6 },
  { id: 'estetica_carroceria', name: 'Estética e Carroceria', description: 'Pintura, vidros, acessórios estéticos e reparos de carroceria', icon: 'paint-brush', order: 7 },
  { id: 'administrativo', name: 'Administrativo', description: 'Compra, documentos, impostos e despesas administrativas', icon: 'file-text', order: 8 },
  { id: 'outros', name: 'Outros', description: 'Itens que não se encaixam nas categorias acima', icon: 'ellipsis-h', order: 9 }
];

(async () => {
  const uri = process.env.MONGO_URI;
  if (!uri) { console.error('❌ MONGO_URI ausente no ambiente do container'); process.exit(1); }
  const client = new MongoClient(uri, { serverSelectionTimeoutMS: 10000, connectTimeoutMS: 10000 });
  try {
    await client.connect();
    const collection = client.db().collection('repair_categories');
    const count = await collection.countDocuments();
    if (count > 0) {
      console.log(`⚠️  Já existem ${count} categorias. Nada a fazer.`);
      return;
    }
    console.log(`📝 Inserindo ${defaultCategories.length} categorias...`);
    const now = new Date();
    const result = await collection.insertMany(defaultCategories.map(c => ({ ...c, createdAt: now, updatedAt: now })));
    console.log(`✅ ${result.insertedCount} categorias criadas!`);
    defaultCategories.forEach((c, i) => console.log(`  ${i + 1}. ${c.name} (${c.id})`));
  } catch (error) {
    console.error('❌ Erro:', error.message);
    process.exitCode = 1;
  } finally {
    await client.close();
  }
})();
EOFJS
then
    echo -e "\n${GREEN}✨ Concluído!${NC}"
else
    code=$?
    echo -e "\n${RED}❌ Falhou com código $code${NC}"
    exit "$code"
fi
