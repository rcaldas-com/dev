# Contrato do `/api/health`

Vale para todo app servido ao público: web, car, wallet e bolo (Next) e
site e efi (nginx). Quem consome:
- **hoje:** a sondagem do Monitor (`web/lib/probes.ts`), que já abre
  incidente com 5xx e só precisa que a `url` do serviço aponte para cá;
- **depois:** o Cloudflare Load Balancing e o probe por origem
  (PLANO-MULTI-SERVIDOR.md, 3.1 e item 5).

O mesmo endpoint serve os dois. Por isso o contrato é fixo.

## Resposta

`GET` (e `HEAD`) em `/api/health`:

| situação | HTTP | corpo |
|---|---|---|
| tudo ok | 200 | `{"status":"ok"}` |
| dependência **não essencial** fora (ex.: Redis da fila de email) | 200 | `{"status":"degraded","falhou":["redis"]}` |
| o app não consegue atender (Mongo inalcançável ou sem primário) | 503 | `{"status":"down","falhou":["mongo"]}` |

- Sempre `Cache-Control: no-store` e `Content-Type: application/json`.
- **Nada além disso no corpo.** Sem versão, commit, hostname, URI, mensagem
  de erro nem stack: é público e sem login, e não deve ajudar quem está
  mapeando a infra. O detalhe do erro vai pro log do app (`console.error`),
  que já chega no Loki.
- `falhou` traz só nomes fixos: `mongo`, `redis`.

## Checagens (apps Next)

- **Mongo, essencial:** `db.command({ ping: 1 }, { readPreference: 'primary' })`.
  O primário importa porque é onde o app escreve: se o app não alcança
  nenhum primário (partição de rede, eleição), ele não está saudável. Isso
  vale tanto com o banco local quanto com o banco em outro servidor.
  - **Timeout de 2 s** com `Promise.race`, envolvendo também o `await
    clientPromise`. A seleção de servidor do driver espera 30 s por padrão, e
    a Cloudflare e o Monitor desistem antes disso.
- **Redis, só onde o app usa:** `PING` com timeout de 1 s. Se falhar, fica
  `degraded` (o email é assíncrono e pode esperar), nunca 503.
- **Não checar dependência externa** (S3, Stellar, Cloudflare, Mailu). Se
  um blip do S3 desse 503, o balanceador tiraria os **dois** servidores de
  uma vez.
- **Memoizar o resultado por 5 s** (guardar a promise): Monitor mais as
  checagens da Cloudflare de várias regiões não podem virar carga no Mongo.
- Route handler com `export const dynamic = 'force-dynamic'` e runtime
  nodejs.

## Fora do login e do middleware

- **Excluir `/api/health` do `matcher` do `middleware.ts`** (ou deixar passar
  antes de qualquer checagem de sessão). Um redirect 307 para `/login` faria
  a sondagem achar que está tudo bem, porque só 5xx conta como fora.
- Rate limit, se houver no caminho, não pode barrar a checagem: 1 pedido a
  cada poucos segundos por origem.

## Apps estáticos (site, efi: nginx)

No `server {}` do nginx.conf da imagem:

```nginx
location = /api/health {
    default_type application/json;
    add_header Cache-Control "no-store" always;
    return 200 '{"status":"ok"}';
}
```

Se o nginx responde, o app está de pé: não há banco para checar.

## Teste antes do commit

1. No dev: `curl -si http://localhost:<porta>/api/health` → 200,
   `{"status":"ok"}`, `cache-control: no-store`.
2. Sem cookie de sessão, não pode dar 307 nem 401.
3. Com o Mongo do dev parado (`docker compose stop mongo`, ou URI
   inválida): 503 com `{"status":"down","falhou":["mongo"]}` **em menos de
   3 s**. Depois religar: **sem reiniciar o app**, volta a 200 em poucos
   segundos. Para o teste valer, o app precisa ter **subido** com o Mongo
   parado (reinicie o app antes da primeira chamada): se a conexão já
   existia, o driver reconecta sozinho e o bug não aparece. Se continuar
   503, o `lib/mongodb.ts` está guardando a conexão que falhou (corrigido em
   todos os apps em 26/12/2026; ver o do `bolo`).
4. O corpo nunca contém nada além do que está na tabela.

Deploy pela pipeline (commit → build → promoção). Depois, em produção:
`curl -si https://<host>/api/health`.

## No Monitor (depois que o endpoint estiver no ar)

Em `/monitor/servicos`, a `url` de cada serviço passa a ser
`https://<host>/api/health`. A sondagem já trata 503 como fora (duas falhas
seguidas viram incidente). Melhoria opcional no web: ler o corpo e mostrar
`degraded` como aviso, sem abrir incidente.
