// Transfere manutenções de um carro pra outro preservando o km rodado da peça.
// Uso: troca de rodas entre carros (12/2026: pneus da Suprema → Omega 2.2).
// Roda dentro do container do car (usa o driver mongodb e o MONGO_URI dele),
// a partir da raiz do dev:
//
//   ssh us 'docker exec -i -w /app -e REPAIRS=id1,id2 -e TO_CAR=<id> -e TO_KM=559310 \
//     [-e FROM_KM=255000] [-e APPLY=1] rcaldas-car-1 node -' < scripts/car-transfer-repairs.js
//
// Em dev: docker compose exec -T -e ... car node - < scripts/car-transfer-repairs.js
//
// Todas as manutenções andam o mesmo deslocamento (TO_KM − FROM_KM), então
// peças já substituídas no histórico mantêm a distância entre si.
// km rodado = FROM_KM (padrão: hodômetro atual do carro de origem) − mileage;
// novo mileage = TO_KM − km rodado. Sem APPLY=1 só mostra o que faria.
// Anexos (coleção file) que só pertencem às manutenções transferidas passam
// a ter carId do destino.
const { MongoClient, ObjectId } = require('mongodb');

const env = (k, req = true) => {
  const v = process.env[k];
  if (req && !v) throw new Error(`falta ${k}`);
  return v;
};

(async () => {
  const repairIds = env('REPAIRS').split(',').map((s) => new ObjectId(s.trim()));
  const toCarId = new ObjectId(env('TO_CAR'));
  const toKm = Number(env('TO_KM'));
  const fromKmEnv = env('FROM_KM', false);
  const apply = process.env.APPLY === '1';

  const client = await MongoClient.connect(process.env.MONGO_URI);
  const db = client.db();
  try {
    const repairs = await db.collection('repair').find({ _id: { $in: repairIds } }).toArray();
    if (repairs.length !== repairIds.length) throw new Error('manutenção não encontrada');
    const fromIds = [...new Set(repairs.map((r) => String(r.car)))];
    if (fromIds.length !== 1) throw new Error(`manutenções de carros diferentes: ${fromIds}`);
    const fromCar = await db.collection('car').findOne({ _id: repairs[0].car });
    const toCar = await db.collection('car').findOne({ _id: toCarId });
    if (!fromCar || !toCar) throw new Error('carro não encontrado');
    if (String(fromCar._id) === String(toCar._id)) throw new Error('origem = destino');
    const fromKm = fromKmEnv ? Number(fromKmEnv) : fromCar.mileage;
    const fmt = (n) => n.toLocaleString('pt-BR');
    const today = new Date().toLocaleDateString('pt-BR', { timeZone: 'America/Sao_Paulo' });

    console.log(`${apply ? 'APLICANDO' : 'DRY-RUN'}: ${fromCar.model} (${fmt(fromKm)}) → ${toCar.model} (troca em ${fmt(toKm)}, hoje ${fmt(toCar.mileage)})\n`);

    for (const r of repairs) {
      const run = fromKm - r.mileage;
      if (run < 0) throw new Error(`${r.name}: km rodado negativo (${run})`);
      const mileage = toKm - run;
      const note = `${today} (${fromCar.model} ${fmt(fromKm)}) - Transferidos para o ${toCar.model} em ${fmt(toKm)} (km ${toKm >= fromKm ? '+' : '−'}${fmt(Math.abs(toKm - fromKm))})`;
      const desc = r.desc ? `${r.desc}\r\n${note}` : note;
      const files = await db.collection('file').find({ $or: [{ repairIds: r._id }, { repairIds: String(r._id) }, { repairId: r._id }, { repairId: String(r._id) }] }).toArray();
      const own = new Set(repairIds.map(String));
      const movable = files.filter((f) => [...(f.repairIds ?? []), ...(f.repairId ? [f.repairId] : [])].every((id) => own.has(String(id))));

      console.log(`• ${r.name} [${r._id}]`);
      console.log(`  mileage ${fmt(r.mileage)} → ${fmt(mileage)}   rodado ${fmt(run)} → no destino hoje ${fmt(toCar.mileage - mileage)} (intervalo ${fmt(r.next)})`);
      console.log(`  car ${fromCar._id} → ${toCar._id}`);
      console.log(`  desc += "${note}"`);
      console.log(`  anexos: ${files.length} (carId → destino: ${movable.length}${files.length !== movable.length ? `; ${files.length - movable.length} vinculados a outras manutenções ficam` : ''})\n`);

      if (apply) {
        await db.collection('repair').updateOne(
          { _id: r._id, car: fromCar._id },
          { $set: { car: toCar._id, mileage, desc, updatedAt: new Date() } },
        );
        if (movable.length) {
          await db.collection('file').updateMany(
            { _id: { $in: movable.map((f) => f._id) } },
            { $set: { carId: String(toCar._id) } },
          );
        }
      }
    }

    const reports = await db.collection('custom_reports').find({ 'repairs.repairId': { $in: repairIds.map(String) } }, { projection: { title: 1, carId: 1, isActive: 1, views: 1 } }).toArray();
    for (const rep of reports) {
      console.log(`! relatório "${rep.title}" [${rep._id}] (ativo=${rep.isActive}, ${rep.views} views) cita essas manutenções: o texto fica, os anexos delas deixam de abrir pra quem não tem acesso`);
    }

    if (apply) {
      await db.collection('car').updateOne({ _id: toCar._id }, { $set: { timestamp: Date.now() } });
      console.log('\nfeito.');
    }
  } finally {
    await client.close();
  }
})().catch((e) => {
  console.error('ERRO:', e.message);
  process.exit(1);
});
