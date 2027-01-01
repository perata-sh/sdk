# Peráta SDK para Elixir

SDK oficial da API da Peráta para Elixir 1.18+, sem dependências: só `:httpc`, `:crypto` e o módulo `JSON`. É gerado a partir do contrato da API (`openapi.json`, na raiz de [perata-sh/sdk](https://github.com/perata-sh/sdk)) por `generator/`. Não edite os arquivos desta pasta: regenere.

```elixir
# mix.exs
{:perata_sdk, "~> 0.9.0"}
```

```elixir
client = Perata.new(System.fetch_env!("PERATA_API_KEY")) # prk_test_… ou prk_live_…

{:ok, product} = Perata.Products.create(client, %{name: "Curso"}, idempotency_key: "produto-curso")

client
|> Perata.Products.list_stream()
|> Enum.each(&IO.puts(&1.name))
```

## Recursos

| Módulo | Funções |
|---|---|
| `Perata.BalanceService` | `get` |
| `Perata.Benefits` | `create`, `delete`, `get`, `list`, `list_stream`, `list_grants`, `list_grants_stream`, `update` |
| `Perata.CheckoutLinks` | `create`, `delete`, `get`, `list`, `list_stream`, `update` |
| `Perata.Checkouts` | `create`, `expire`, `get`, `list`, `list_stream`, `update` |
| `Perata.CustomerSessions` | `create` |
| `Perata.Customers` | `create`, `delete`, `get`, `get_external`, `get_state`, `list`, `list_stream`, `update`, `update_external` |
| `Perata.Discounts` | `create`, `delete`, `get`, `list`, `list_stream`, `update` |
| `Perata.Disputes` | `get`, `list`, `list_stream` |
| `Perata.Events` | `list`, `list_stream` |
| `Perata.Meters` | `get`, `list`, `list_stream` |
| `Perata.Orders` | `get`, `get_invoice`, `get_receipt`, `list`, `list_stream` |
| `Perata.PaymentMethods` | `detach`, `list`, `list_stream` |
| `Perata.Payments` | `get`, `list`, `list_stream` |
| `Perata.Payouts` | `get`, `list`, `list_stream` |
| `Perata.Prices` | `create`, `get`, `list`, `list_stream` |
| `Perata.Products` | `archive`, `create`, `get`, `list`, `list_stream`, `update` |
| `Perata.Refunds` | `create`, `get`, `list`, `list_stream` |
| `Perata.ShowcaseService` | `get` |
| `Perata.Subscriptions` | `cancel`, `get`, `get_open_charge`, `list`, `list_stream`, `renew_early`, `resume`, `update` |
| `Perata.Usage` | `ingest` |
| `Perata.Webhooks` | `create_endpoint`, `delete_endpoint`, `get_endpoint`, `list_deliveries`, `list_deliveries_stream`, `list_endpoints`, `list_endpoints_stream`, `update_endpoint` |

Cada função recebe o cliente primeiro e devolve `{:ok, valor}` ou `{:error, %Perata.Error{}}`. Os modelos são structs com os nomes da API (`payment.amount_cents`). O corpo de uma escrita é a struct de parâmetros do método (`%Perata.ProductsCreateParams{name: "Curso"}`), uma keyword list ou um mapa com chaves atom; um campo opcional não informado fica fora do JSON. As funções `_stream` devolvem um `Stream` preguiçoso que percorre todas as páginas a partir de `page:` e levantam `Perata.Error` numa recusa.

As escritas aceitam `idempotency_key:`, e todas aceitam `api_key:` para usar a chave de outra organização numa chamada. `Perata.new/2` aceita `base_url:`, `timeout:` (30 segundos, em milissegundos) e `transport:`. Um POST sem chave de idempotência é enviado com uma `Idempotency-Key` própria (UUID v4 aleatório, uma por chamada); passe a sua para poder repetir a mesma operação com segurança. Uma resposta 2xx fica guardada sob a chave; uma recusa 4xx ou uma falha 5xx a libera, e você pode repetir a escrita com a mesma chave, com o corpo corrigido ou como estava.

## Checkout transparente e embutido

O checkout embutido tem duas metades. O **servidor** cria a sessão com a chave de API e entrega ao navegador só o `client_secret`; o **navegador** monta os campos de pagamento com ele, sem chave de API. O cartão é digitado num quadro da Peráta e nunca passa pelo seu site nem pelo seu servidor.

```elixir
# No seu servidor, numa ação como POST /checkout/sessao
{:ok, checkout} = Perata.Checkouts.create(client, %{product_id: product_id, price_id: price_id})

# Só o client_secret e o status_key vão ao navegador, nunca a chave de API.
json(conn, %{clientSecret: checkout.client_secret, statusKey: checkout.status_key})
```

A resposta traz o `url` (o checkout hospedado, para redirecionar o comprador ou abrir em modal), o `session_id`, o `client_secret` com o `client_secret_expires_at` (a sessão vale 30 minutos, ou os segundos do `expires_in` que você pedir) e o `status_key`, com que o navegador acompanha um Pix ou um boleto depois que o `client_secret` é gasto. Os campos opcionais são `success_url`, `cancel_url`, `customer_email`, `customer_name`, `customer_id`, `metadata`, `allow_discount_codes`, `require_billing_address` e `expires_in`. O `client_secret` vem na criação, e só nela: na repetição de uma criação idempotente (a mesma `Idempotency-Key`) ele vem vazio, então entregue-o ao navegador na primeira resposta. Para a Peráta avisar o servidor de que o pedido foi pago, use o webhook `order.paid` (veja Webhooks).

No navegador, com o `client_secret` que o seu servidor devolveu (o site precisa estar em **Configurações › Checkout incorporado › Sites permitidos**):

```html
<div id="pagamento"></div>
<script src="https://perata.sh/v1/perata.js"></script>
<script>
  // clientSecret: o que o seu servidor devolveu acima
  Perata().components.payment({ clientSecret, onSuccess: (result) => console.log(result.status) }).mount("#pagamento");
</script>
```

## Encerrar, listar e reativar

Encerrar um checkout que não deve mais ser pago: a página, o `client_secret` e o QR do Pix deixam de valer (o Pix já gerado é cancelado), e o evento `checkout.expired` é enviado. Repetir a chamada é seguro; um checkout já pago, ou com boleto emitido, responde 409.

```elixir
{:ok, closed} = Perata.Checkouts.expire(client, checkout_id)
# closed.status == "expired"
```

Listar com filtros: `client_reference_id` acha o pedido que você registrou ao criar o checkout, e `metadata` casa os pares que você guardou (até 10 pares; a linha precisa ter todos). Os dois valem nas listas de checkouts, pedidos, pagamentos e assinaturas, e o filtro segue nas páginas de `list_stream`.

```elixir
filters = [client_reference_id: "pedido-123", metadata: %{"pedido" => "123", "camera id" => "a/b"}]
{:ok, page} = Perata.Orders.list(client, filters)

client
|> Perata.Orders.list_stream(filters)
|> Enum.each(&IO.puts(&1.id))
```

Reativar uma assinatura suspensa, que volta a ser cobrada, ou retomar uma pausada; qualquer outra assinatura responde 409:

```elixir
{:ok, subscription} = Perata.Subscriptions.resume(client, subscription_id)
```

## Reembolso, assinatura com data e showcase

Reembolsar o pedido, sem o `payment_id`: envie o `order_id` (o id que `orders.get` recebe). Sem `amount_cents` devolve tudo o que ainda pode ser devolvido; com ele, só essa parte, em centavos (de 1 até o que resta). O `metadata` do pedido de reembolso guarda pares seus, que voltam como `refund_metadata` no reembolso e nos eventos `refund.created` e `refund.updated`; `reason` e `note` dizem o motivo. O reembolso traz `order_id`, `client_reference_id` e o `metadata` do pedido, e `refunds.get` lê um pelo id. Um reembolso que falha emite `refund.failed`, com `failure_reason` (em português) e `failure_code` (o código do processador de pagamentos, para o suporte).

```elixir
{:ok, refund} = Perata.Refunds.create(client, %{order_id: order_id})
# refund.order_id, refund.status, refund.amount_cents

{:ok, part} = Perata.Refunds.create(client, %{order_id: order_id, amount_cents: 2500})
{:ok, found} = Perata.Refunds.get(client, refund.id)
```

Assinatura que começa numa data: `subscription_start_at` em `checkouts.create` é o dia da primeira cobrança, como o `trial_end` do Stripe. O cartão é guardado e conferido com o emissor, nada é cobrado hoje, e a cobrança acontece nesse dia (vale a meia-noite dele em São Paulo, qualquer que seja o fuso enviado). Só vale em um preço recorrente com valor, e só no cartão de crédito; tem de ser de amanhã a um ano, senão a resposta é 422. `items` e `discount_id` também valem num checkout de assinatura, e um pedido ou pagamento de assinatura traz `subscription_id`, `cycle_sequence`, `period_start` e `period_end`; as listas de pedidos e pagamentos aceitam o filtro `subscription_id`.

```elixir
{:ok, checkout} =
  Perata.Checkouts.create(client, %{
    product_id: product_id,
    price_id: price_id,
    subscription_start_at: "2026-12-15T00:00:00-03:00"
  })

# checkout.subscription_start_at: o instante da primeira cobrança
```

Showcase: toda chave de API é de um showcase, e todo objeto da API traz o `showcase_id` dele. `showcase.get` lê o showcase da chave: o `id`, o `name`, se é o principal da organização (`is_principal`), se tem logo (`has_logo`) e o `environment` (`test` ou `live`). Uma chave só alcança o que é do seu showcase, e um 403 diz qual escopo faltou.

```elixir
{:ok, showcase} = Perata.ShowcaseService.get(client)
# showcase.id, showcase.name, showcase.is_principal, showcase.has_logo, showcase.environment
```

## Preço por quantidade e assinatura com quantidade

`pricing_model` em `prices.create` diz como o valor é calculado: `fixed` (o padrão, com `amount_cents`), `per_unit` e `seat` (`unit_amount_cents` por unidade ou por assento), `volume` (a quantidade inteira pelo valor da faixa em que ela cai) e `graduated` (cada faixa pelo seu valor). `volume` e `graduated` pedem `tiers`, de 1 a 50, em ordem: `up_to` é até quantas unidades a faixa vai, inclusive, e a última faixa não leva `up_to` (sem limite). Com a 1ª unidade a R$ 250,00 e as seguintes a R$ 150,00, três unidades custam 250 + 150 + 150 = R$ 550,00. `unit_label` e `unit_label_plural` dão nome à unidade (câmera, câmeras), `minimum_units` e `maximum_units` limitam a compra, e `interval` aceita também `day` e `week`. Fora do preço fixo não se envia `amount_cents`: a API recusa com 422. **Mudança de tipo nas linguagens tipadas: `amount_cents` deixa de ser obrigatório em `PricesCreateParams`.** O preço devolvido traz `pricing_model`, `tiers`, `unit_amount_cents` e `amount_cents` 0 nos modelos por quantidade.

O checkout recebe a `quantity` e cobra pelo modelo do preço. A assinatura que nasce dele traz `quantity` e `client_reference_id` (a `Subscription` e o `subscription.*` do webhook), e o `amount_cents` dela é o **total do ciclo para essa quantity**, não o preço de uma unidade. Cada pedido de renovação volta com o mesmo `client_reference_id` e o mesmo `metadata`. O recibo do pedido traz `charged_by`, a frase "Cobrança feita por <empresa>". Um 401 e as rotas `/checkouts/client/...` respondem no mesmo formato `{error, message, fields}` dos demais erros.

```elixir
{:ok, price} =
  Perata.Prices.create(client, %{
    product_id: product_id,
    type: "recurring",
    interval: "month",
    pricing_model: "graduated",
    tiers: [
      # a 1ª unidade a R$ 250,00 e as seguintes a R$ 150,00
      %Perata.PricesCreateTier{up_to: 1, unit_amount_cents: 25_000},
      %Perata.PricesCreateTier{unit_amount_cents: 15_000}
    ]
  })

{:ok, checkout} = Perata.Checkouts.create(client, %{product_id: product_id, price_id: price.id, quantity: 3})

{:ok, subscription} = Perata.Subscriptions.get(client, subscription_id)
# subscription.quantity (3), subscription.amount_cents (55000: o total do ciclo), subscription.client_reference_id
```

## Dias extras no primeiro período, descontos e leitura de um preço

`first_period_extra_days` (1 a 365) em `checkouts.create` soma ao primeiro período de uma assinatura os dias que o comprador ainda tem pagos num plano anterior: ele paga hoje o valor cheio, e a próxima cobrança só acontece no fim do período mais longo. O número volta em `Checkout`, `CheckoutCreated`, `Subscription` e `WebhookSubscription` (os eventos `subscription.*`), e o estado do comprador (`CheckoutClient`) traz também `first_period_end_at`, a meia-noite, em São Paulo, do dia da próxima cobrança. `subscriptions.update` aceita `extend_current_period_days` (1 a 365) sozinho, para dar dias de crédito sem cobrar nada; por isso o `price_id` deixou de ser obrigatório. **Mudança de tipo nas linguagens tipadas: `price_id` é opcional em `SubscriptionsUpdateParams`** (não se envia junto com `extend_current_period_days`). A chamada não é repetível por si: envie uma `Idempotency-Key`, para que uma nova tentativa não some os dias duas vezes.

O pedido (`Order` e os eventos `order.*`) traz o desconto que aplicou: `discount_id`, `discount_code` (o código que o comprador digitou, nulo quando o desconto veio por `discount_id` ou da assinatura), `subtotal_cents` (antes do desconto) e `discount_cents`. A assinatura traz o desconto em vigor (`discount_id`) e quando ele acaba (`discount_ends_at`, nulo se vale para sempre), e `pending_update` (`price_id`, `quantity`, `amount_cents` do ciclo e `effective_at`) quando há uma troca de plano ou de quantidade agendada para o próximo período, nulo sem ela. `prices.get` lê um preço pelo id, também um preço arquivado. `CheckoutClientItem` ganha `bands`, as faixas de um preço graduado em que a quantidade passou da primeira.

```elixir
{:ok, checkout} = Perata.Checkouts.create(client, %{product_id: product_id, price_id: price_id, first_period_extra_days: 30})

{:ok, subscription} = Perata.Subscriptions.update(client, subscription_id, %{extend_current_period_days: 15}, idempotency_key: "credito-dias-1")
# subscription.discount_id, subscription.discount_ends_at, subscription.pending_update (nil sem troca agendada)

{:ok, order} = Perata.Orders.get(client, order_id)
# order.subtotal_cents, order.discount_cents, order.discount_id, order.discount_code

{:ok, price} = Perata.Prices.get(client, price_id)
```

## Repasses, saldo e renovação

**Saldo e repasses** (escopo `payouts:read`). `balance.get` devolve o que a organização tem a receber: `total_to_receive_cents`, que é sempre `released_cents` (liberado, o depósito está em processamento) mais `held_cents` (retido enquanto a conta está em análise) mais `scheduled_cents` (previsto, com data nos próximos 31 dias) mais `later_cents` (ainda sem data, como as parcelas mais distantes). `deposited_cents` é o que foi depositado no período de `period_from` a `period_to` (`date_from` e `date_to`, AAAA-MM-DD; sem eles, os 30 dias até hoje) e não entra no total. `payouts.list` lista os repasses, um por dia, com os filtros `status` (`scheduled`, `released`, `held` ou `deposited`), `date_from`, `date_to` e `sorting` (`date` ou `-date`, o padrão), e a iteração percorre todas as páginas; `payouts.get` lê um repasse (o id é como `po_20261120`) com os lançamentos em `items`: `kind`, `payment_id` (nulo numa tarifa), `installment`, `amount_cents`, `fee_cents` e `net_cents`. O `net_cents` de um repasse é `amount_cents` menos `fee_cents`. O `Payment` passa a trazer `fee_cents`, `net_cents`, `split` (cada destinatário, com `recipient_id`, `amount_cents`, `fee_cents` e `net_cents`), `expected_payout_on`, `payout_deposited_on` e `payout_id`. Os eventos `payout.scheduled`, `payout.released`, `payout.held` e `payout.deposited` trazem só os identificadores: leia o repasse com o `aggregate_id`.

**Renovação.** `renewal_mode` em `checkouts.create` diz como a assinatura renova: `manual` (a cada ciclo a Peráta abre uma cobrança para o comprador pagar, em `payment_url`, e o evento `subscription.renewal_due` avisa o seu sistema), `automatic` (só os meios que cobram sozinhos: o cartão de crédito guardado ou o Pix Automático) ou `buyer_choice` (o comprador decide numa caixa da página). `label` dá nome à assinatura e `notify_customer_email` em `false` mantém a Peráta sem escrever ao comprador a cada cobrança (o aviso passa a ser o seu). A `Subscription` e o `subscription.*` do webhook trazem o modo a que isso se resolveu em `renewal_mode` (`manual`, `card` ou `pix_automatic`), o `label` e o `notify_customer_email`. `subscriptions.update` troca `label`, `renewal_mode` (`manual`, ou `card` quando já há cartão guardado) e `notify_customer_email`, sozinhos, sem `price_id`. `subscriptions.get_open_charge` lê a cobrança de renovação que espera o comprador pagar (`amount_cents`, `due_at`, `expires_at`, `payment_url`; `due_at` é o vencimento, o início do período que a cobrança paga); sem cobrança em aberto a API responde 404 `no_open_charge`. Os eventos `subscription.renewal_due` e `subscription.renewal_reminder` trazem a mesma cobrança, e o lembrete, só de cobrança aberta antes do vencimento, sai 3 dias antes (`reminder` `before_due`, `days_until_due` 3) e no vencimento (`on_due`, 0): cada SDK os lê como `RenewalChargeWebhookEvent`, com o `WebhookRenewalCharge` em `data`.

```elixir
{:ok, balance} = Perata.BalanceService.get(client, date_from: "2026-11-01", date_to: "2026-11-20")
# balance.total_to_receive_cents, balance.released_cents, balance.deposited_cents, balance.period_from

for payout <- Perata.Payouts.list_stream(client, status: "deposited", date_from: "2026-11-01") do
  # payout.id, payout.status, payout.expected_on, payout.net_cents
end
{:ok, payout} = Perata.Payouts.get(client, "po_20261120")
# hd(payout.items).kind, hd(payout.items).payment_id

{:ok, checkout} = Perata.Checkouts.create(client, %{product_id: product_id, price_id: price_id, renewal_mode: "automatic", notify_customer_email: false})

{:ok, charge} = Perata.Subscriptions.get_open_charge(client, subscription_id)
# charge.payment_url, charge.due_at, charge.amount_cents; um 404 no_open_charge é {:error, %Perata.Error{code: "no_open_charge"}}

# Paga o próximo ciclo antes do vencimento; o desconto é opcional e vale só para este pagamento.
{:ok, early} = Perata.Subscriptions.renew_early(client, subscription_id, discount_id: discount_id)
# early.payment_url vale até o fim do período atual; 409 next_cycle_already_paid quando o próximo ciclo já está pago,
# 409 early_renewal_unavailable quando a assinatura não pode pagar antes
```

## Consumo (ingestão de eventos)

A ingestão de consumo usa outra credencial: a de uma fonte de ingestão (**Configurações › Fontes de ingestão**), `pus_test_…` em teste e `pus_live_…` em produção. Monte um cliente com ela; a chave de API da organização (`prk_…`) é recusada aqui com 401, e uma credencial de um ambiente nunca escreve no outro.

```elixir
usage = Perata.new(System.fetch_env!("PERATA_USAGE_KEY")) # pus_test_… ou pus_live_…

{:ok, receipt} =
  Perata.Usage.ingest(usage, %{
    events: [
      %Perata.UsageIngestEvent{
        customer_id: customer_id,
        external_event_id: "requisicao-001", # a mesma fonte repetindo o id com o mesmo conteúdo é replay
        input_tokens: "1200",
        output_tokens: "300",
        cached_tokens: "0",
        occurred_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601() # segundos inteiros, até 90 dias atrás
      }
    ]
  })

# receipt.created, receipt.replayed
```

De 1 a 100 eventos por chamada, até 64 KiB, todos gravados ou nenhum. Não há `Idempotency-Key` aqui: a identidade de um evento é o `external_event_id` da fonte, e repetir uma chamada é seguro (`replayed`); o mesmo id com outro conteúdo responde 409 (`conflict`), e um evento inválido, 422 (`invalid_request`) com `record` dizendo qual, a partir de 1.

## Erros

Uma recusa da API é um `{:error, %Perata.Error{}}`, com `status`, `code` (`invalid_request`, `not_found`…), `message`, `fields` (o problema de cada campo), `record` (na ingestão, o evento recusado) e, num 429, `retry_after` em segundos.

## Webhooks

```elixir
{:ok, event} = Perata.verify_webhook(System.fetch_env!("PERATA_WEBHOOK_SECRET"), conn.req_headers, raw_body)

case event do
  %Perata.OrderWebhookEvent{type: "order.paid", data: order} -> IO.inspect(order.installments)
  %Perata.DisputeWebhookEvent{data: dispute} -> IO.inspect(dispute.provider_dispute_id)
  %Perata.SubscriptionWebhookEvent{type: "subscription.past_due", data: subscription} -> IO.inspect(subscription.payment_failure)
  %Perata.SubscriptionWebhookEvent{type: "subscription.suspended", data: subscription} -> IO.inspect(subscription.suspension_reason)
  %Perata.UnknownWebhookEvent{} -> :ok
end
```

O `subscription.past_due` sai a cada cobrança de cartão recusada (`payment_failure` traz o número da tentativa e quando o cartão será cobrado de novo) e quando uma cobrança paga pelo link passa 72 horas do vencimento sem pagamento (sem `payment_failure`; o mesmo `payment_url` continua valendo): mantenha o acesso do cliente até o `subscription.suspended`. Esse diz que as tentativas acabaram (`suspension_reason`): cancele a assinatura ou reative-a com `Perata.Subscriptions.resume/3`.

A assinatura é a do Standard Webhooks (`webhook-id`, `webhook-timestamp`, `webhook-signature`), com tolerância de 5 minutos. Passe o corpo cru, antes de interpretar. Uma assinatura que não confere devolve `{:error, %Perata.WebhookVerificationError{}}`.

O evento é tipado: um tipo para cada dado que o webhook carrega (`OrderWebhookEvent` traz um `WebhookOrder`, `DisputeWebhookEvent` a disputa, `IdentifiersWebhookEvent` os identificadores…), e o `type` diz o que aconteceu; um tipo que esta versão do SDK ainda não conhece chega como `UnknownWebhookEvent`, com os dados como vieram. Durante a rotação do segredo o cabeçalho traz mais de uma assinatura, e basta uma conferir. `Perata.verify_webhook_signature/4` só confere a assinatura.

Todo evento traz o ambiente em que aconteceu, em `event.environment`: `"test"` ou `"live"` (vazio se um servidor antigo não mandou). Recuse o evento do ambiente errado: um endpoint de produção deve responder 400 a um evento `"test"`, para que um teste não dê baixa em um pedido real. O showcase da venda vem em `event.showcase_id` (vazio se um servidor antigo não mandou): um endpoint é de um showcase só, e o mesmo `showcase_id` está nos objetos do evento.

Versão do SDK: 0.9.0 · contrato da API: 0.1.0
