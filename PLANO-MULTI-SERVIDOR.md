# Plano: segundo servidor de produção (Vultr SP) e failover entre os dois

21/12/2026, revisado em 22 e 25/12. **Proposta** — nada implementado ainda,
exceto a medição de host (`live/bin/srv_disk_test.sh` → seção "Desempenho"
em `/monitor/<host>`) e o iperf3 autenticado no us (seção 6).

## 0. Decisões até aqui

| tema | decisão |
|---|---|
| provedor do 2º servidor | **Vultr, São Paulo** (us continua na Linode) |
| Kubernetes futuro | **kubeadm próprio**, sem gerenciado; overlay com WireGuard |
| objetivo | proteção contra queda regional/de provedor **e** dividir carga — sem duplicar a stack inteira dos dois lados |
| divisão (25/12) | **rcaldas inteira em SP** (Monitor incluído) + projeto novo; **bndes e infra** (Grafana/Loki, Mailu, relay de túneis) no us |
| dados (25/12) | **um replica set só**, primário em SP, secundário no us, árbitro no bag; car e web seguem no mesmo banco, por projeto |
| capacidade (25/12) | standby sobe por **prioridade e tamanho medido**, conta refeita a cada heartbeat (3.4) |

## 1. Por que a Vultr continua valendo com kubeadm

Rede entre provedores — e entre regiões do mesmo provedor — passa sempre
pela internet pública. Nenhuma VPC atravessa provedor; a da Linode e a VPC
2.0 da Vultr são só regionais. Então o "mecanismo de rede virtual mais
performático" entre us e SP é, nos dois provedores, **WireGuard por cima da
internet**, e o que decide é:

- latência e jitter SP↔us, banda pública e perda — medir com o script;
- MTU 1500 limpo no caminho (o script testa) — WireGuard usa 1420;
- IPv6 nativo (o DDNS/AAAA do Monitor depende) — Vultr tem;
- WireGuard no kernel (KVM + kernel Debian) — Vultr tem.

A VPC regional só passa a importar quando houver 2+ nós **na mesma região**.
A Vultr ainda oferece sessão BGP com IP próprio, útil se um dia houver
anycast.

**Overlay:** agora, malha WireGuard simples us↔sp↔bag. No k8s, CNI com
criptografia WireGuard nativa (Cilium `encryption.type=wireguard`, ou
Calico em modo WireGuard). Evitar VXLAN dentro de túnel WireGuard: são duas
camadas de encapsulamento, MTU efetivo perto de 1370, CPU dobrada.

**Kubernetes multi-region = um cluster por região**, não um cluster
esticado entre países. O etcd faz heartbeat a cada 100 ms por padrão; com
~130 ms de ida e volta SP↔EUA, cada escrita no control plane espera o outro
continente, e uma oscilação de rede vira troca de líder. O balanceamento
entre regiões fica na Cloudflare (seção 3.1), e os dados no replica set do
Mongo (3.2), como agora.

## 2. A restrição que decide a divisão: latência entre app e banco

Medido em 21/12 com o `srv_disk_test.sh` (ping médio):

| de → para | us | Vultr SP |
|---|---|---|
| bag (casa, interior de SP) | **203 ms**, jitter 9 | **12,5 ms** |
| us (Linode, costa leste dos EUA) | — | **118 ms** |

O speedtest do us escolheu um servidor na Virgínia.

Uma página Next.js renderizada no servidor faz várias consultas ao Mongo,
uma depois da outra. Com o app em SP e o banco no us, cada consulta custa
~130 ms: cinco consultas somam +650 ms por página, **pior do que deixar
tudo no us**. A divisão "front em SP, backend no us" só funciona pro que é
front de verdade: estático, ou que fala com o backend em poucas chamadas
grandes. Nos nossos apps isso é só o efi e o site, que a Cloudflare já
serve do cache de borda.

**Divisão (decidida em 25/12): app completo em cada região, um replica set
só, com o primário em SP**, onde mora quem mais escreve. O outro servidor
é o standby frio de cada um.

| | primário | standby (frio) | por quê |
|---|---|---|---|
| **rcaldas inteira**: web (Monitor), car, wallet, ccxt, emailer, efi, site | **SP** | us | o car é público, os usuários estão no Brasil, e o Monitor é quem mais escreve (heartbeat da frota toda) |
| projeto novo | **SP** | us | público geral |
| bndes (bolo) | **us** | SP | menos crítico; lê a cópia local e escreve em SP (2.1) |
| Grafana/Loki/Alloy, Mailu, registry, relay de túneis 7700–7799, coletor rsyslog, webssh/webvnc, RustDesk, patty-site, mysql | **us** | — | infra |
| backup e build | bag (casa) | — | o bag fica a 12 ms de SP |

Por que essa é melhor que a versão de 22/12 (web no us):
- **O Monitor escreve colado no primário.** São heartbeats de toda a frota
  a cada 30–60 s, results, incidentes e builds.
- **Carga equilibrada** (docker stats de 25/12):
  - SP: Mongo primário (~560 MB) mais os apps da rcaldas (~470 MB);
  - us: cópia do Mongo (~350 MB), bndes (~100 MB), Grafana/Loki/Alloy
    (~440 MB) e Mailu (~350 MB).
- **Vigilância cruzada:** o Monitor em SP vigia o us, e o Grafana no us
  vigia SP. Cada observador fica do outro lado do que observa.
- **Backup do Mongo mais rápido:** o bag está a 12 ms de SP contra 203 ms do
  us; o dump de hoje leva 11–17 min.
- **Um replica set só:**
  - um mongod por servidor, o que economiza 300–400 MB de RAM em cada lado
    em relação a dois replica sets;
  - uma eleição só;
  - migração sem dump/restore (3.2);
  - car e web continuam no mesmo banco, como foram projetados: o login
    compartilhado continua igual e nada precisa ser separado.

Um standby frio tem os dados replicando, as imagens já baixadas e os apps
**parados**. Quanto do standby sobe quando o outro lado cai depende do que
couber: seção 3.4.

### 2.1 Quem escreve de longe, e os furos conhecidos

**bndes no us.**
- **Leitura:** a cópia local (`readPreference=nearest`).
- **Escrita:** vai ao primário em SP com `w=majority`. A escrita só volta
  depois que a cópia do us já tem o dado, então a página seguinte lê o
  valor novo. Custo: ~240 ms por escrita (a ida a SP mais a confirmação da
  cópia do us), aceitável para o bndes.
- **Armadilha do árbitro:** com árbitro (PSA), `w=majority` precisa das duas
  cópias com dados. Se SP cair, o us vira primário, mas `w=majority` trava,
  porque sobra uma cópia só. Por isso, no failover, o agente reinicia o
  bndes com `w=1`: o write concern fica numa variável de env por papel.
- **Saída futura:** o bag como secundário **com dados** (PSS) em vez de
  árbitro.

**Bancos legados** (zx, pattycaldas, boragora, crco e outros, no mesmo
mongod): vão junto pra SP. O que ainda escreve neles a partir do us paga a
latência. *Levantar quem ainda usa cada um.*

**Alerta com o us fora.** O emailer do Monitor manda pelo Mailu do us. Se
o us cai, o Monitor vê, mas não consegue mandar email. Cobertura:
- a notificação do LB da Cloudflare, que não depende de nenhum dos dois;
- *decidir* um segundo canal no Monitor (ntfy, Telegram) ou um relay SMTP
  alternativo.

**Registry no us.** O bag empurra imagens pro us a 200 ms, e SP puxa de lá.
Mover o registry pra SP (17 MB de RAM) acelera build e deploy. O standby já
tem as imagens. *Sugerido.*

**Túneis e backup de hosts atrás de NAT** continuam passando pelo relay do
us. Com o us fora, param até ele voltar (aceitável).

**Inverter depois é barato:** mudar o primário de lado é trocar a
prioridade no replica set e a ordem dos pools no balanceador.

## 3. Failover: dois mecanismos independentes, nenhum dentro dos servidores

Princípio: quem decide o failover não pode morar no servidor que falhou. O
Monitor mora num dos servidores (SP), dentro da stack rcaldas. Por isso **o
Monitor observa e mostra, mas não comanda o failover.**

### 3.1 Tráfego: Cloudflare Load Balancing

Tudo já está atrás do proxy da Cloudflare. O add-on de Load Balancing faz o
seguinte:
- verifica a saúde de cada origem a partir das bordas da própria Cloudflare;
- organiza as origens em pools, um por servidor;
- define, por hostname, a ordem dos pools:
  - os hostnames da rcaldas (web, `rcaldas.com`, car, wallet, efi, site) e o
    app novo → [sp, us];
  - o bndes → [us, sp];
  - o `up.rcaldas.com` é DNS-only e vai junto do web: LB em modo DNS-only
    (TTL curto) ou troca manual;
- troca de pool na hora, sem TTL de DNS, porque o registro é proxied.

Custo: a partir de ~US$ 5/mês, mais origem ou região de checagem extra
(confirmar no painel). O LB também avisa por email ou webhook quando um pool
cai, e esse é o alerta que não depende do us (onde estão o Monitor e o
Mailu).

**Health endpoint por app** (contrato em `HEALTH.md`): `GET /api/health`
responde 200 só se o app está de pé **e** alcança o primário do Mongo.
- Enquanto os apps do standby estão parados, o pool dele fica "não
  saudável", e a Cloudflare só manda tráfego pra lá depois que o failover
  local subiu os apps.
- Como o primário é um só, um app de pé nos dois lados não diverge dados.
  Isso amarra tráfego e dados sem coordenação extra.

Alternativa grátis (não recomendada): um watchdog troca o DNS pela API da
Cloudflare. Ele precisa rodar fora dos dois servidores, com quorum, e sofre
com partição de rede: refaz mal o que o LB entrega pronto por US$ 5.

### 3.2 Dados: um replica set só

O primário é um por replica set, não por banco. Com quase toda a escrita em
SP, basta um:

- **Membros:**
  - SP: primário, priority 2;
  - us: secundário, priority 1, `--wiredTigerCacheSizeGB 0.25`;
  - bag: árbitro.
- **Conteúdo:** todos os bancos que estão no mongod de hoje (rcaldas,
  bndes, legados) e o do projeto novo, cada um com o seu usuário.
- **Migração sem dump/restore:**
  1. o mongod atual vira replica set de um membro (A2);
  2. SP entra como secundário e sincroniza pelo túnel;
  3. um `rs.reconfig` dá a priority maior a SP, e a eleição faz de SP o
     primário. A janela é de segundos.
- **Separar depois, se precisar:** um segundo replica set só se justifica
  se algum app do us passar a escrever muito.

**Árbitro no bag.** É um voto de desempate barato. Se o bag e um dos
servidores caírem juntos, não há eleição e a stack fica só leitura
(aceitável). Alternativa: VPS de US$ 2,50–5 numa 3ª região, que também pode
ser o hub do WireGuard. O árbitro atrás de NAT exige WireGuard, porque os
membros conversam nos dois sentidos.

**Write concern.** Com árbitro (topologia PSA), `w:majority` trava a escrita
se o secundário cair, e cada escrita espera a confirmação do outro país
(~130 ms).
- Fixar `w:1` como padrão (`setDefaultRWConcern`) e aceitar perder os
  últimos segundos num failover não planejado.
- Exceções: `w:majority` pontual na escrita crítica (dinheiro no wallet) e
  no bndes enquanto ele lê do us (2.1).

**Replicação:** pelo WireGuard, ou por TLS direto (o `requireTLS` da 8417 já
existe).

**Outros serviços:**
- **Redis:** um por stack, sem replicar entre regiões; no failover sobe
  vazio. *Conferir o que o emailer guarda lá* antes de assumir que perder
  isso não tem problema.
- **S3:** já é externo.
- **Mailu:** fica no us; MX secundário é outro projeto.

### 3.3 Cola local: o agente segue a eleição e a saúde do outro lado

Não é preciso cérebro novo. A cada heartbeat, o agente pergunta ao mongod
local (`hello` e `replSetGetStatus`):

- **SP caiu:** o us + o árbitro elegem o us como primário. O agente do us
  vê que virou PRIMARY e os apps da rcaldas estão parados, então:
  - sobe esses apps por prioridade (3.4);
  - reinicia o bndes com `w=1` (2.1);
  - manda um result `alarm` "failover: rcaldas ativa no us".
- **O us caiu:** não há eleição, porque o primário já está em SP. O sinal é
  outro: o agente de SP vê o membro us fora (`health: 0`) **e** o health do
  bndes na origem us falhando, por N minutos. Então sobe o bndes em SP,
  também por prioridade.
  - É seguro mesmo numa partição (o us vivo, mas isolado de SP): o bndes do
    us não alcança o primário, o health dele dá 503, e a Cloudflare manda o
    tráfego para o de SP. Com um primário só, não há dois bancos
    divergindo.
- **Deixou de ser primário onde os apps estão de pé** (ex.: SP isolado da
  internet, perde a maioria e rebaixa sozinho): o health responde 503 e a
  Cloudflare tira o pool. Os apps podem ficar de pé.
- **Failback é manual:** botão no Monitor que faz `stepDown` no Mongo e
  derruba os apps do lado de lá. Fazer isso automático gera flapping.

### 3.4 Prioridade e dimensionamento: subir o máximo que couber

Nem todo standby cabe no outro servidor. Num host de 4 GB, se o us cai, SP
absorve web, car e wallet, mas não Grafana, Loki e Mailu juntos. A
resposta é uma lista de prioridade com a conta feita continuamente, para
caber o máximo assim que houver espaço.

- **Cadastro por app no Monitor:**
  - prioridade 1–3;
  - tamanho **medido**: p95 da memória nos últimos 7 dias, do docker stats
    que o agente reporta; CPU como segundo critério.
  - Exemplo de prioridade: **1** web/Monitor, car, efi, site · **2** wallet,
    ccxt, emailer, bolo · **3** Grafana/Loki/Alloy, registry, Mailu,
    patty-site. O Mailu parado não perde email: quem envia tenta de novo
    por dias.
- **Verificação a cada heartbeat (30 s)**, no agente de cada host:
  - folga = MemAvailable − reserva (ex.: 15% ou 400 MB);
  - mais a pressão de memória do kernel (PSI, `/proc/pressure/memory`).
- **Subir:** o que deveria estar no ar e não está (o host dono caiu, ou foi
  parado por falta de espaço) sobe por prioridade. Dentro da mesma
  prioridade, os menores primeiro, para caber mais apps. Só sobe se folga ≥
  tamanho + margem.
- **Parar:** quando a folga fica abaixo da reserva em 3 verificações
  seguidas, ou a PSI está alta, para o de menor prioridade. Um app de
  prioridade maior que não cabe pode desalojar os de prioridade 3 locais.
- **Anti-flapping:**
  - histerese: a margem para subir é maior que a margem para parar;
  - tempo mínimo no ar (10 min) antes de um app poder ser parado;
  - backoff para o app que sobe e é parado de novo.
- **Mongo:** o secundário roda com cache de 0,25 GB. Ao virar primário, o
  agente sobe o cache sem restart (`wiredTigerEngineRuntimeConfig`), e isso
  entra na conta da folga.
- **No Monitor:** cada app aparece como "no ar", "aguardando recurso" ou
  "parado por prioridade", com a conta à vista (folga e tamanhos).

**Compose:** os apps de cada stack ficam num profile `apps`.
- O host primário tem `COMPOSE_PROFILES=apps` no `.env` dele; o standby
  não tem.
- O mesmo `docker-compose.prod.yml` serve os dois lados.
- No standby, o reconciliador faz `pull` com o profile `apps`, para as
  imagens já estarem lá, e `up -d` só da base (mongo secundário, haproxy).

## 4. O que muda no Monitor

| # | mudança | onde |
|---|---|---|
| 1 | **App ↔ host**: `{ primario, standby, prioridade }` por app. O deploy só vai pros hosts do app, e acaba o "não é repo git" de stack ausente | `lib/stacks.ts` (ou em banco, editável), `enqueueDeployJobs` |
| 2 | **Reconciliador por papel**: standby faz git pull + pull das imagens com o profile `apps` + `up -d` só da base | `install.sh` (deploy) |
| 3 | **Agente `replset`**: reporta por stack o papel, o lag de replicação e os membros vistos, e executa o failover da 3.3 | `install.sh` + ingest. Protocolo compatível com o agente anterior + `AGENT_VERSION` |
| 4 | **Tela da stack**: onde está o primário, lag, pool que o LB está usando (API da CF, token só com Load Balancing:Read) e botão "failback para X" com confirmação | `/monitor/servicos` |
| 5 | **Probe por origem**: além da URL pública, probe direto em cada servidor (IP + header Host), para saber qual lado está ruim mesmo com o LB escondendo | `lib/probes.ts` |
| 6 | **Incidentes novos**: lag de replicação > N s, standby sem a imagem atual, árbitro fora, pool do LB caído | `upsertIncident` |
| 7 | **Registry** (hoje no us): mover pra SP (2.1, sugerido). O standby já tem as imagens; build durante a queda do lado do registry falha, o que é aceitável | compose, CICD |
| 8 | **Certificados**: Cloudflare Origin CA (grátis, 15 anos) nos dois HAProxy para os hostnames proxied, o que acaba com a sincronização do LE entre servidores. O LE fica para o Mailu e os nomes sem proxy (`up.`, `us.`) | HAProxy, CERTIFICADOS.md |
| 9 | **HAProxy por host**: o `live/` já sincroniza; cada servidor com os backends locais | `live/haproxy` |
| 10 | **Medição de host** ✅ feito | `srv_disk_test.sh`, `monitor_benchmarks` |
| 11 | **NOVO-PROJETO.md**: seção "stack com standby" | doc |
| 12 | **Agendador de capacidade** (3.4): prioridade e tamanho medido por app, conta de folga a cada heartbeat, estados "aguardando recurso" e "parado por prioridade" | `install.sh` (agente) + cadastro e tela de serviços |
| 13 | **Segundo canal de alerta** (2.1): para avisar com o us, e o Mailu, fora | `lib/email.ts` / incidentes |

O próprio Monitor mora na rcaldas, em SP, e faz failover junto, com
prioridade 1: vai pro us se SP cair. Se o **us** cair, o Monitor continua
de pé, mas sem Mailu para mandar email (item 13). O Grafana/Loki fica fora
até o us voltar, e os logs esperam na fila.

## 5. Fases

| fase | o quê | pronto quando |
|---|---|---|
| F0 | medir: Vultr por hora + `srv_disk_test.sh` (modo completo) em us, bag e Vultr; iperf3 até o us já funciona (ver 6) | números lado a lado em `/monitor/<host>` |
| F1 | provisionar SP: `/init`, agente, nftables; malha WireGuard us↔sp↔bag | ping e iperf3 pelo túnel |
| F2 | SP entra como secundário do replica set + árbitro no bag (itens 3, 6) | lag visível no Monitor |
| F3 | rcaldas pra SP: imagens puxadas, `rs.reconfig` (SP primário), apps sobem em SP, o us vira standby (itens 1, 2); projeto novo direto em SP; registry pra SP | deploy pela pipeline em SP; o us só com bndes e infra |
| F4 | Cloudflare LB + `/api/health` + probe por origem (itens 4, 5, 8, 13); **teste de failover real** (desligar SP em horário combinado, depois o us) | troca sozinha e volta pelo botão |
| F5 | agendador de capacidade (item 12) + log de SP → Loki do us pelo WireGuard | standby sobe por prioridade; logs de SP no Grafana |
| F6 | Kubernetes: um cluster kubeadm por região, CNI com WireGuard; o reconciliador troca `compose up` por `kubectl apply` (CICD.md, "O que porta pro Kubernetes") | — |

**Antes de contratar SP** (tudo roda só no us e já vale por si):

| # | o quê | janela no us? |
|---|---|---|
| A1 | ~~car com banco próprio~~: desnecessário com um replica set só (25/12) | — |
| A2 | mongod atual → replica set de 1 membro (oplog pronto pro secundário e pro árbitro) | sim, um restart do Mongo + `replicaSet=` nas URIs |
| A3 | `/api/health` em web, car, wallet, efi, site e bolo (`HEALTH.md`; prompts entregues aos chats) | não |
| A4 | Monitor: app ↔ host + prioridade (item 1) | não |
| A5 | WireGuard us↔bag: testa o MTU da conexão de casa e já é o caminho do árbitro | não |
| A6 | compose com profile `apps` + reconciliador por papel (item 2), testado no dev | não |
| A7 | benchmark completo do us: agendado para 26/12 05:00 | não |
| A8 | tamanho medido por app (p95 de memória do docker stats) no Monitor: base do item 12 | não |
| A9 | levantar quem ainda usa os bancos legados (2.1) | não |

Custos a confirmar no painel: Vultr 2 vCPU/4 GB ~US$ 20–24/mês, Cloudflare
LB ~US$ 5+/mês, árbitro numa 3ª região (opcional) ~US$ 2,50–5/mês.

## 6. iperf3 até o us

**Feito em 22/12.** `iperf3-bench.service` no us, porta **7799**:
- fica dentro da faixa 7700–7799 que o nftables já abre (túneis da frota),
  então não precisou de regra nova;
- o Monitor não aloca a 7799 pra túnel (`IPERF_BENCH_PORT` em
  `lib/monitor.ts`); os túneis vão de 7701 a 7798;
- exige **usuário e senha** (autenticação RSA do próprio iperf3), senão
  seria um servidor de banda aberto pra qualquer um que varresse a porta;
- roda com `DynamicUser` e sandbox do systemd; a chave privada e o hash da
  senha entram por `LoadCredential` a partir de `/etc/iperf3-bench` (root
  600).

**Credencial de cliente:** `/etc/rcaldas-agent/iperf-bench/` (cliente.cred
e publica.pem, root 600), já copiada pro bag e pro tp. Num host novo, o
comando de cópia está no `-h` do script. **Nunca** em `live/`: o `/init`
embute `live/bin` no script público.

Primeira medida, bag ↔ us: envio 154 Mbps (1 fluxo) e 240 Mbps (4 fluxos),
recepção 33 Mbps (1 fluxo) e 250 Mbps (4). O 1 fluxo na recepção é o que
200 ms de ida e volta fazem com uma janela TCP só.

**Depois do WireGuard,** o iperf3 roda pelo IP do túnel
(`--iperf 10.x.x.x`), sem abrir nada para a internet. É exatamente a banda
que a replicação do Mongo e o overlay do k8s vão ter.
