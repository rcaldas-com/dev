# Plano: segundo servidor de produção (Vultr SP) e failover entre os dois

21/12/2026, revisado em 22/12. **Proposta** — nada implementado ainda,
exceto a medição de host (`live/bin/srv_disk_test.sh` → seção "Desempenho"
em `/monitor/<host>`) e o iperf3 autenticado no us (seção 6).

## 0. Decisões até aqui

| tema | decisão |
|---|---|
| provedor do 2º servidor | **Vultr, São Paulo** (us continua na Linode) |
| Kubernetes futuro | **kubeadm próprio**, sem gerenciado; overlay com WireGuard |
| objetivo | proteção contra queda regional/de provedor **e** dividir carga — sem duplicar a stack inteira dos dois lados |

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

**Divisão eficiente: vertical, app completo em cada região** (decidido em
22/12). A unidade que se posiciona é **app + o banco dele**, nunca o app
separado do banco. A regra:

- **público geral → SP** (perto dos clientes);
- **interno, admin e observabilidade → us**.

O outro servidor é o standby frio de cada um:

| | primário | standby (frio) | por quê |
|---|---|---|---|
| projeto novo | **SP** | us | público geral |
| bndes (bolo) | **SP** | us | público geral — *conferir se o banco dele já é separado da rcaldas* |
| efi, site | **SP** | us | público geral; estáticos, podem até ficar ativo-ativo |
| web (Monitor, admin, módulos pessoais) | **us** | SP | interno |
| car, wallet, ccxt | **us** | SP | uso pessoal — *confirmar o car* |
| Grafana/Loki, registry, Mailu | **us** | — | observabilidade e infra; SP manda log pro us |
| emailer, backup, build (bag) | qualquer lado | — | tolerantes a latência |

Apps que compartilham **um banco** andam juntos. Hoje car, wallet e web usam
o mesmo Mongo da rcaldas. Se um deles precisar ir pra SP sem os outros, ele
ganha antes um replica set próprio (seção 3.2).

Um standby frio tem os dados replicando, as imagens já baixadas e os apps
**parados**. Cada servidor roda a sua carga, mais um Mongo secundário e o
compose pronto da outra. É isso que evita "continuar com os recursos
estourados".

**Grafana/Loki no us: o furo e o remendo.** Se o us cai, cai junto o que
mostraria por que ele caiu. Remendos, nenhum deles caro:
- o alerta de "us fora" vem do LB da Cloudflare (seção 3.1), não do
  Monitor;
- SP manda log pro us pelo WireGuard com fila em disco no rsyslog (já
  existe), então nada se perde enquanto o us está fora — só fica atrasado;
- o agente de SP continua reportando, e o Monitor, se tiver ido pra SP no
  failover, mostra.

**Inverter depois é barato:** mover uma stack de lado é trocar a prioridade
no replica set e a ordem do pool no balanceador.

## 3. Failover: dois mecanismos independentes, nenhum dentro dos servidores

Princípio: quem decide o failover não pode morar no servidor que falhou. O
Monitor mora no us, dentro da stack rcaldas. Por isso **o Monitor observa e
mostra, mas não comanda o failover.**

### 3.1 Tráfego: Cloudflare Load Balancing

Tudo já está atrás do proxy da Cloudflare. O add-on de Load Balancing faz o
seguinte:
- verifica a saúde de cada origem a partir das bordas da própria Cloudflare;
- organiza as origens em pools, um por servidor;
- define, por hostname, a ordem dos pools: `car.rcaldas.com` → [us, sp], o
  app novo e o bndes → [sp, us];
- troca de pool na hora, sem TTL de DNS, porque o registro é proxied.

Custo: a partir de ~US$ 5/mês, mais origem ou região de checagem extra
(confirmar no painel). O LB também avisa por email ou webhook quando um pool
cai, e esse é o alerta que não depende do us (onde estão o Monitor e o
Mailu).

**Health endpoint por app:** `GET /api/health` responde 200 só se o app
está de pé **e** o Mongo local é o primário da stack. Enquanto os apps do
standby estão parados, o pool dele fica "não saudável", e a Cloudflare só
manda tráfego pra lá depois que o failover local subiu os apps. Isso amarra
tráfego e dados sem coordenação extra.

Alternativa grátis (não recomendada): um watchdog troca o DNS pela API da
Cloudflare. Ele precisa rodar fora dos dois servidores, com quorum, e sofre
com partição de rede: refaz mal o que o LB entrega pronto por US$ 5.

### 3.2 Dados: um replica set do Mongo por stack

- `rs-rcaldas`: primário no us (priority 2), secundário em SP (priority 1),
  árbitro no bag.
- `rs-<novo>` e `rs-bndes`: primário em SP, secundário no us, árbitro no
  bag. Se o bndes ainda divide o mongod com a rcaldas, separar é o primeiro
  passo dele (dump/restore pra um replica set próprio).
- **Dois mongod por servidor:** o primário da sua stack e o secundário da
  outra. O secundário roda com `--wiredTigerCacheSizeGB 0.25` e custa disco
  mais ~300–400 MB de RAM, não a stack inteira.

**Árbitro no bag.** É um voto de desempate barato. Se o bag e um dos
servidores caírem juntos, não há eleição e a stack fica só leitura
(aceitável). Alternativa: VPS de US$ 2,50–5 numa 3ª região, que também pode
ser o hub do WireGuard. O árbitro atrás de NAT exige WireGuard, porque os
membros conversam nos dois sentidos.

**Write concern.** Com árbitro (topologia PSA), `w:majority` trava a escrita
se o secundário cair, e cada escrita espera a confirmação do outro país
(~130 ms). Fixar `w:1` como padrão (`setDefaultRWConcern`) e aceitar perder
os últimos segundos num failover não planejado. Escrita crítica (dinheiro no
wallet) pede `w:majority` pontualmente.

**Replicação:** pelo WireGuard, ou por TLS direto (o `requireTLS` da 8417 já
existe).

**Outros serviços:**
- **Redis:** um por stack, sem replicar entre regiões; no failover sobe
  vazio. *Conferir o que o emailer guarda lá* antes de assumir que perder
  isso não tem problema.
- **S3:** já é externo.
- **Mailu:** fica no us; MX secundário é outro projeto.

### 3.3 Cola local: o agente segue a eleição do Mongo

Não é preciso cérebro novo: a eleição do replica set (com árbitro) já é o
consenso. A cada heartbeat, o agente pergunta ao mongod local de cada stack
(`hello`):

- **Virou PRIMARY numa stack de que este host é standby, e os apps estão
  parados:** sobe os apps dela e manda um result `alarm` "failover: stack X
  ativa em sp".
- **Deixou de ser primário onde os apps estão de pé** (ex.: o us isolado da
  internet; o mongod de lá perde a maioria e rebaixa sozinho): o health
  passa a responder 503 e a Cloudflare tira o pool. Os apps podem ficar de
  pé.
- **Failback é manual:** botão no Monitor que faz `stepDown` no Mongo e
  derruba os apps do lado de lá. Fazer isso automático gera flapping.

**Compose:** os apps de cada stack ficam num profile `apps`.
- O host primário tem `COMPOSE_PROFILES=apps` no `.env` dele; o standby
  não tem.
- O mesmo `docker-compose.prod.yml` serve os dois lados.
- No standby, o reconciliador faz `pull` com o profile `apps`, para as
  imagens já estarem lá, e `up -d` só da base (mongo secundário, haproxy).

## 4. O que muda no Monitor

| # | mudança | onde |
|---|---|---|
| 1 | **Stack ↔ host**: `hosts: { primario, standby }` por stack. O deploy só vai pros hosts da stack, e acaba o "não é repo git" de stack ausente | `lib/stacks.ts` (ou em banco, editável), `enqueueDeployJobs` |
| 2 | **Reconciliador por papel**: standby faz git pull + pull das imagens com o profile `apps` + `up -d` só da base | `install.sh` (deploy) |
| 3 | **Agente `replset`**: reporta por stack o papel, o lag de replicação e os membros vistos, e executa o failover da 3.3 | `install.sh` + ingest. Protocolo compatível com o agente anterior + `AGENT_VERSION` |
| 4 | **Tela da stack**: onde está o primário, lag, pool que o LB está usando (API da CF, token só com Load Balancing:Read) e botão "failback para X" com confirmação | `/monitor/servicos` |
| 5 | **Probe por origem**: além da URL pública, probe direto em cada servidor (IP + header Host), para saber qual lado está ruim mesmo com o LB escondendo | `lib/probes.ts` |
| 6 | **Incidentes novos**: lag de replicação > N s, standby sem a imagem atual, árbitro fora, pool do LB caído | `upsertIncident` |
| 7 | **Registry** (hoje no us): o standby já tem as imagens; build durante queda do us falha, o que é aceitável. Depois: espelho no bag, ou o registry em SP | compose, CICD |
| 8 | **Certificados**: Cloudflare Origin CA (grátis, 15 anos) nos dois HAProxy para os hostnames proxied, o que acaba com a sincronização do LE entre servidores. O LE fica para o Mailu e os nomes sem proxy (`up.`, `us.`) | HAProxy, CERTIFICADOS.md |
| 9 | **HAProxy por host**: o `live/` já sincroniza; cada servidor com os backends locais | `live/haproxy` |
| 10 | **Medição de host** ✅ feito | `srv_disk_test.sh`, `monitor_benchmarks` |
| 11 | **NOVO-PROJETO.md**: seção "stack com standby" | doc |

O próprio Monitor mora na rcaldas, no us, e faz failover junto: vai pra SP
se o us cair. Nessa janela, o alerta vem do LB da Cloudflare, e o
Grafana/Loki fica fora até o us voltar (os logs esperam na fila).

## 5. Fases

| fase | o quê | pronto quando |
|---|---|---|
| F0 | medir: Vultr por hora + `srv_disk_test.sh` (modo completo) em us, bag e Vultr; iperf3 até o us já funciona (ver 6) | números lado a lado em `/monitor/<host>` |
| F1 | provisionar SP: `/init`, agente, nftables; malha WireGuard us↔sp↔bag | ping e iperf3 pelo túnel |
| F2 | stack nova inteira em SP (primário, ainda sem standby) + item 1 do Monitor; depois bndes, efi e site | deploy pela pipeline só em SP |
| F3 | replica sets + árbitro, profile `apps`, standby frio dos dois lados (itens 2, 3, 6) | lag visível no Monitor |
| F4 | Cloudflare LB + `/api/health` + probe por origem (itens 4, 5, 8); **teste de failover real** (desligar o us em horário combinado) | troca sozinha e volta pelo botão |
| F5 | log de SP → Loki do us pelo WireGuard (rsyslog com fila em disco) | logs de SP no Grafana; nada perdido num corte do túnel |
| F6 | Kubernetes: um cluster kubeadm por região, CNI com WireGuard; o reconciliador troca `compose up` por `kubectl apply` (CICD.md, "O que porta pro Kubernetes") | — |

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
