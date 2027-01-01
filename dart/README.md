# Peráta SDK para Dart

SDK oficial da API da Peráta para Dart 3.8+ e Flutter (Android, iOS, desktop e web), só com `http` e `crypto`, os pacotes da equipe do Dart. É gerado a partir do contrato da API (`openapi.json`, na raiz de [perata-sh/sdk](https://github.com/perata-sh/sdk)) por `generator/`. Não edite os arquivos desta pasta: regenere.

```sh
dart pub add perata_sdk     # ou: flutter pub add perata_sdk
```

```dart
import 'dart:io';

import 'package:perata_sdk/perata_sdk.dart';

final perata = Perata(Platform.environment['PERATA_API_KEY']!); // prk_test_… ou prk_live_…

final product = await perata.products.create(
  const ProductsCreateParams(name: 'Curso'),
  idempotencyKey: 'produto-curso',
);

await for (final product in perata.products.listIter()) {
  print(product.name);
}

perata.close();
```

A chave da API é da organização e dá acesso a ela inteira: use o SDK no servidor. Num app Flutter, chame o seu backend em vez de embutir a chave.

## Recursos

| Serviço | Métodos |
|---|---|
| `perata.balance` | `get` |
| `perata.benefits` | `create`, `delete`, `get`, `list`, `listIter`, `listGrants`, `listGrantsIter`, `update` |
| `perata.checkoutLinks` | `create`, `delete`, `get`, `list`, `listIter`, `update` |
| `perata.checkouts` | `create`, `expire`, `get`, `list`, `listIter`, `update` |
| `perata.customerSessions` | `create` |
| `perata.customers` | `create`, `delete`, `get`, `getExternal`, `getState`, `list`, `listIter`, `update`, `updateExternal` |
| `perata.discounts` | `create`, `delete`, `get`, `list`, `listIter`, `update` |
| `perata.disputes` | `get`, `list`, `listIter` |
| `perata.events` | `list`, `listIter` |
| `perata.meters` | `get`, `list`, `listIter` |
| `perata.orders` | `get`, `getInvoice`, `getReceipt`, `list`, `listIter` |
| `perata.paymentMethods` | `detach`, `list`, `listIter` |
| `perata.payments` | `get`, `list`, `listIter` |
| `perata.payouts` | `get`, `list`, `listIter` |
| `perata.prices` | `create`, `get`, `list`, `listIter` |
| `perata.products` | `archive`, `create`, `get`, `list`, `listIter`, `update` |
| `perata.refunds` | `create`, `get`, `list`, `listIter` |
| `perata.showcase` | `get` |
| `perata.subscriptions` | `cancel`, `get`, `getOpenCharge`, `list`, `listIter`, `renewEarly`, `resume`, `update` |
| `perata.usage` | `ingest` |
| `perata.webhooks` | `createEndpoint`, `deleteEndpoint`, `getEndpoint`, `listDeliveries`, `listDeliveriesIter`, `listEndpoints`, `listEndpointsIter`, `updateEndpoint` |

Os modelos são classes imutáveis com campos em camelCase (`payment.amountCents`) e `fromJson`/`toJson` com os nomes da API; os corpos das escritas são classes `…Params`, e um campo opcional deixado nulo não é enviado. As listas devolvem uma `Page` (`items`, `pagination.totalCount`, `pagination.maxPage`), e o `…Iter` devolve um `Stream` que percorre todas as páginas. As escritas aceitam `idempotencyKey:`, e todas aceitam `apiKey:` para usar a chave de outra organização numa chamada. `Perata(…, baseUrl:, httpClient:, timeout:)` troca o endereço, o `http.Client` (por exemplo, um `MockClient` nos testes) e o limite de 30 segundos. Um POST sem chave de idempotência é enviado com uma `Idempotency-Key` própria (UUID v4 aleatório, uma por chamada); passe a sua para poder repetir a mesma operação com segurança. Uma resposta 2xx fica guardada sob a chave; uma recusa 4xx ou uma falha 5xx a libera, e você pode repetir a escrita com a mesma chave, com o corpo corrigido ou como estava.

## Checkout transparente e embutido

O checkout embutido tem duas metades. O **servidor** cria a sessão com a chave de API e entrega ao navegador só o `client_secret`; o **navegador** monta os campos de pagamento com ele, sem chave de API. O cartão é digitado num quadro da Peráta e nunca passa pelo seu site nem pelo seu servidor.

```dart
// No seu servidor (Dart no servidor, nunca num app Flutter), numa rota como POST /checkout/sessao
final checkout = await perata.checkouts.create(
  CheckoutsCreateParams(productId: productId, priceId: priceId),
);

// Só o client_secret e o status_key vão ao navegador, nunca a chave de API.
final answer = jsonEncode({
  'clientSecret': checkout.clientSecret,
  'statusKey': checkout.statusKey,
});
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

```dart
final closed = await perata.checkouts.expire(checkoutId);
// closed.status == 'expired'
```

Listar com filtros: `client_reference_id` acha o pedido que você registrou ao criar o checkout, e `metadata` casa os pares que você guardou (até 10 pares; a linha precisa ter todos). Os dois valem nas listas de checkouts, pedidos, pagamentos e assinaturas, e o filtro segue nas páginas de `listIter`.

```dart
final metadata = {'pedido': '123', 'camera id': 'a/b'};
final page = await perata.orders.list(
  clientReferenceId: 'pedido-123',
  metadata: metadata,
);

await for (final order in perata.orders.listIter(
  clientReferenceId: 'pedido-123',
  metadata: metadata,
)) {
  print(order.id);
}
```

Reativar uma assinatura suspensa, que volta a ser cobrada, ou retomar uma pausada; qualquer outra assinatura responde 409:

```dart
final subscription = await perata.subscriptions.resume(subscriptionId);
```

## Reembolso, assinatura com data e showcase

Reembolsar o pedido, sem o `payment_id`: envie o `order_id` (o id que `orders.get` recebe). Sem `amount_cents` devolve tudo o que ainda pode ser devolvido; com ele, só essa parte, em centavos (de 1 até o que resta). O `metadata` do pedido de reembolso guarda pares seus, que voltam como `refund_metadata` no reembolso e nos eventos `refund.created` e `refund.updated`; `reason` e `note` dizem o motivo. O reembolso traz `order_id`, `client_reference_id` e o `metadata` do pedido, e `refunds.get` lê um pelo id. Um reembolso que falha emite `refund.failed`, com `failure_reason` (em português) e `failure_code` (o código do processador de pagamentos, para o suporte).

```dart
final refund = await perata.refunds.create(RefundsCreateParams(orderId: orderId));
// refund.orderId, refund.status, refund.amountCents

final part = await perata.refunds.create(
  RefundsCreateParams(orderId: orderId, amountCents: 2500),
);
final found = await perata.refunds.get(refund.id);
```

Assinatura que começa numa data: `subscription_start_at` em `checkouts.create` é o dia da primeira cobrança, como o `trial_end` do Stripe. O cartão é guardado e conferido com o emissor, nada é cobrado hoje, e a cobrança acontece nesse dia (vale a meia-noite dele em São Paulo, qualquer que seja o fuso enviado). Só vale em um preço recorrente com valor, e só no cartão de crédito; tem de ser de amanhã a um ano, senão a resposta é 422. `items` e `discount_id` também valem num checkout de assinatura, e um pedido ou pagamento de assinatura traz `subscription_id`, `cycle_sequence`, `period_start` e `period_end`; as listas de pedidos e pagamentos aceitam o filtro `subscription_id`.

```dart
final checkout = await perata.checkouts.create(
  CheckoutsCreateParams(
    productId: productId,
    priceId: priceId,
    subscriptionStartAt: '2026-12-15T00:00:00-03:00',
  ),
);
// checkout.subscriptionStartAt: o instante da primeira cobrança
```

Showcase: toda chave de API é de um showcase, e todo objeto da API traz o `showcase_id` dele. `showcase.get` lê o showcase da chave: o `id`, o `name`, se é o principal da organização (`is_principal`), se tem logo (`has_logo`) e o `environment` (`test` ou `live`). Uma chave só alcança o que é do seu showcase, e um 403 diz qual escopo faltou.

```dart
final showcase = await perata.showcase.get();
// showcase.id, showcase.name, showcase.isPrincipal, showcase.hasLogo, showcase.environment
```

## Preço por quantidade e assinatura com quantidade

`pricing_model` em `prices.create` diz como o valor é calculado: `fixed` (o padrão, com `amount_cents`), `per_unit` e `seat` (`unit_amount_cents` por unidade ou por assento), `volume` (a quantidade inteira pelo valor da faixa em que ela cai) e `graduated` (cada faixa pelo seu valor). `volume` e `graduated` pedem `tiers`, de 1 a 50, em ordem: `up_to` é até quantas unidades a faixa vai, inclusive, e a última faixa não leva `up_to` (sem limite). Com a 1ª unidade a R$ 250,00 e as seguintes a R$ 150,00, três unidades custam 250 + 150 + 150 = R$ 550,00. `unit_label` e `unit_label_plural` dão nome à unidade (câmera, câmeras), `minimum_units` e `maximum_units` limitam a compra, e `interval` aceita também `day` e `week`. Fora do preço fixo não se envia `amount_cents`: a API recusa com 422. **Mudança de tipo nas linguagens tipadas: `amount_cents` deixa de ser obrigatório em `PricesCreateParams`.** O preço devolvido traz `pricing_model`, `tiers`, `unit_amount_cents` e `amount_cents` 0 nos modelos por quantidade.

O checkout recebe a `quantity` e cobra pelo modelo do preço. A assinatura que nasce dele traz `quantity` e `client_reference_id` (a `Subscription` e o `subscription.*` do webhook), e o `amount_cents` dela é o **total do ciclo para essa quantity**, não o preço de uma unidade. Cada pedido de renovação volta com o mesmo `client_reference_id` e o mesmo `metadata`. O recibo do pedido traz `charged_by`, a frase "Cobrança feita por <empresa>". Um 401 e as rotas `/checkouts/client/...` respondem no mesmo formato `{error, message, fields}` dos demais erros.

```dart
final price = await perata.prices.create(
  const PricesCreateParams(
    productId: productId,
    type: 'recurring',
    interval: 'month',
    pricingModel: 'graduated',
    tiers: [
      PricesCreateTier(upTo: 1, unitAmountCents: 25000), // a 1ª unidade a R$ 250,00
      PricesCreateTier(unitAmountCents: 15000), // as seguintes a R$ 150,00
    ],
  ),
);

final checkout = await perata.checkouts.create(
  CheckoutsCreateParams(productId: productId, priceId: price.id, quantity: 3),
);

final subscription = await perata.subscriptions.get(subscriptionId);
// subscription.quantity (3), subscription.amountCents (55000: o total do ciclo), subscription.clientReferenceId
```

## Dias extras no primeiro período, descontos e leitura de um preço

`first_period_extra_days` (1 a 365) em `checkouts.create` soma ao primeiro período de uma assinatura os dias que o comprador ainda tem pagos num plano anterior: ele paga hoje o valor cheio, e a próxima cobrança só acontece no fim do período mais longo. O número volta em `Checkout`, `CheckoutCreated`, `Subscription` e `WebhookSubscription` (os eventos `subscription.*`), e o estado do comprador (`CheckoutClient`) traz também `first_period_end_at`, a meia-noite, em São Paulo, do dia da próxima cobrança. `subscriptions.update` aceita `extend_current_period_days` (1 a 365) sozinho, para dar dias de crédito sem cobrar nada; por isso o `price_id` deixou de ser obrigatório. **Mudança de tipo nas linguagens tipadas: `price_id` é opcional em `SubscriptionsUpdateParams`** (não se envia junto com `extend_current_period_days`). A chamada não é repetível por si: envie uma `Idempotency-Key`, para que uma nova tentativa não some os dias duas vezes.

O pedido (`Order` e os eventos `order.*`) traz o desconto que aplicou: `discount_id`, `discount_code` (o código que o comprador digitou, nulo quando o desconto veio por `discount_id` ou da assinatura), `subtotal_cents` (antes do desconto) e `discount_cents`. A assinatura traz o desconto em vigor (`discount_id`) e quando ele acaba (`discount_ends_at`, nulo se vale para sempre), e `pending_update` (`price_id`, `quantity`, `amount_cents` do ciclo e `effective_at`) quando há uma troca de plano ou de quantidade agendada para o próximo período, nulo sem ela. `prices.get` lê um preço pelo id, também um preço arquivado. `CheckoutClientItem` ganha `bands`, as faixas de um preço graduado em que a quantidade passou da primeira.

```dart
final checkout = await perata.checkouts.create(
  CheckoutsCreateParams(productId: productId, priceId: priceId, firstPeriodExtraDays: 30),
);

final subscription = await perata.subscriptions.update(
  subscriptionId,
  SubscriptionsUpdateParams(extendCurrentPeriodDays: 15),
  idempotencyKey: 'credito-dias-1',
);
// subscription.discountId, subscription.discountEndsAt, subscription.pendingUpdate (null sem troca agendada)

final order = await perata.orders.get(orderId);
// order.subtotalCents, order.discountCents, order.discountId, order.discountCode

final price = await perata.prices.get(priceId);
```

## Repasses, saldo e renovação

**Saldo e repasses** (escopo `payouts:read`). `balance.get` devolve o que a organização tem a receber: `total_to_receive_cents`, que é sempre `released_cents` (liberado, o depósito está em processamento) mais `held_cents` (retido enquanto a conta está em análise) mais `scheduled_cents` (previsto, com data nos próximos 31 dias) mais `later_cents` (ainda sem data, como as parcelas mais distantes). `deposited_cents` é o que foi depositado no período de `period_from` a `period_to` (`date_from` e `date_to`, AAAA-MM-DD; sem eles, os 30 dias até hoje) e não entra no total. `payouts.list` lista os repasses, um por dia, com os filtros `status` (`scheduled`, `released`, `held` ou `deposited`), `date_from`, `date_to` e `sorting` (`date` ou `-date`, o padrão), e a iteração percorre todas as páginas; `payouts.get` lê um repasse (o id é como `po_20261120`) com os lançamentos em `items`: `kind`, `payment_id` (nulo numa tarifa), `installment`, `amount_cents`, `fee_cents` e `net_cents`. O `net_cents` de um repasse é `amount_cents` menos `fee_cents`. O `Payment` passa a trazer `fee_cents`, `net_cents`, `split` (cada destinatário, com `recipient_id`, `amount_cents`, `fee_cents` e `net_cents`), `expected_payout_on`, `payout_deposited_on` e `payout_id`. Os eventos `payout.scheduled`, `payout.released`, `payout.held` e `payout.deposited` trazem só os identificadores: leia o repasse com o `aggregate_id`.

**Renovação.** `renewal_mode` em `checkouts.create` diz como a assinatura renova: `manual` (a cada ciclo a Peráta abre uma cobrança para o comprador pagar, em `payment_url`, e o evento `subscription.renewal_due` avisa o seu sistema), `automatic` (só os meios que cobram sozinhos: o cartão de crédito guardado ou o Pix Automático) ou `buyer_choice` (o comprador decide numa caixa da página). `label` dá nome à assinatura e `notify_customer_email` em `false` mantém a Peráta sem escrever ao comprador a cada cobrança (o aviso passa a ser o seu). A `Subscription` e o `subscription.*` do webhook trazem o modo a que isso se resolveu em `renewal_mode` (`manual`, `card` ou `pix_automatic`), o `label` e o `notify_customer_email`. `subscriptions.update` troca `label`, `renewal_mode` (`manual`, ou `card` quando já há cartão guardado) e `notify_customer_email`, sozinhos, sem `price_id`. `subscriptions.get_open_charge` lê a cobrança de renovação que espera o comprador pagar (`amount_cents`, `due_at`, `expires_at`, `payment_url`; `due_at` é o vencimento, o início do período que a cobrança paga); sem cobrança em aberto a API responde 404 `no_open_charge`. Os eventos `subscription.renewal_due` e `subscription.renewal_reminder` trazem a mesma cobrança, e o lembrete, só de cobrança aberta antes do vencimento, sai 3 dias antes (`reminder` `before_due`, `days_until_due` 3) e no vencimento (`on_due`, 0): cada SDK os lê como `RenewalChargeWebhookEvent`, com o `WebhookRenewalCharge` em `data`.

```dart
final balance = await perata.balance.get(dateFrom: '2026-11-01', dateTo: '2026-11-20');
// balance.totalToReceiveCents, balance.releasedCents, balance.depositedCents, balance.periodFrom

await for (final payout in perata.payouts.listIter(status: 'deposited', dateFrom: '2026-11-01')) {
  // payout.id, payout.status, payout.expectedOn, payout.netCents
}
final payout = await perata.payouts.get('po_20261120');
// payout.items[0].kind, payout.items[0].paymentId

final checkout = await perata.checkouts.create(
  CheckoutsCreateParams(
    productId: productId,
    priceId: priceId,
    renewalMode: 'automatic',
    notifyCustomerEmail: false,
  ),
);

final charge = await perata.subscriptions.getOpenCharge(subscriptionId);
// charge.paymentUrl, charge.dueAt, charge.amountCents; um 404 no_open_charge é uma PerataException com code 'no_open_charge'

// Paga o próximo ciclo antes do vencimento; o desconto é opcional e vale só para este pagamento.
final early = await perata.subscriptions.renewEarly(
  subscriptionId,
  SubscriptionsRenewEarlyParams(discountId: discountId),
);
// early.paymentUrl vale até o fim do período atual; 409 next_cycle_already_paid quando o próximo ciclo já está pago,
// 409 early_renewal_unavailable quando a assinatura não pode pagar antes
```

## Consumo (ingestão de eventos)

A ingestão de consumo usa outra credencial: a de uma fonte de ingestão (**Configurações › Fontes de ingestão**), `pus_test_…` em teste e `pus_live_…` em produção. Monte um cliente com ela; a chave de API da organização (`prk_…`) é recusada aqui com 401, e uma credencial de um ambiente nunca escreve no outro.

```dart
final usage = Perata(Platform.environment['PERATA_USAGE_KEY']!); // pus_test_… ou pus_live_…

final receipt = await usage.usage.ingest(
  UsageIngestParams(
    events: [
      UsageIngestEvent(
        customerId: customerId,
        externalEventId: 'requisicao-001', // a mesma fonte repetindo o id com o mesmo conteúdo é replay
        inputTokens: '1200',
        outputTokens: '300',
        cachedTokens: '0',
        occurredAt: DateTime.now().toUtc().toIso8601String(), // até 90 dias atrás
      ),
    ],
  ),
);
// receipt.created, receipt.replayed
```

De 1 a 100 eventos por chamada, até 64 KiB, todos gravados ou nenhum. Não há `Idempotency-Key` aqui: a identidade de um evento é o `externalEventId` da fonte, e repetir uma chamada é seguro (`replayed`); o mesmo id com outro conteúdo responde 409 (`conflict`), e um evento inválido, 422 (`invalid_request`) com `record` dizendo qual, a partir de 1. O horário (`occurredAt`) vai em segundos inteiros: corte as frações antes de enviar.

## Erros

Uma recusa da API lança `PerataException`, com `status`, `code` (`invalid_request`, `not_found`…), `message`, `fields` (o problema de cada campo), `record` (na ingestão, o evento recusado) e, num 429, `retryAfter` em segundos.

## Webhooks

```dart
import 'package:perata_sdk/perata_sdk.dart';

final event = verifyWebhook(
  Platform.environment['PERATA_WEBHOOK_SECRET']!,
  request.headers, // Map<String, String>
  await request.readAsString(),
);
switch (event) {
  case OrderWebhookEvent(type: 'order.paid', :final data):
    print('${data.id} ${data.installments}');
  case DisputeWebhookEvent(:final data):
    print(data.providerDisputeId);
  case SubscriptionWebhookEvent(type: 'subscription.past_due', :final data):
    print('${data.id} ${data.paymentFailure?.attempt}'); // cartão recusado, ou cobrança do link 72 h sem pagamento
  case SubscriptionWebhookEvent(type: 'subscription.suspended', :final data):
    print('${data.id} ${data.suspensionReason}'); // as tentativas acabaram
  case _:
    break;
}
```

O `subscription.past_due` sai a cada cobrança de cartão recusada (`payment_failure` traz o número da tentativa e quando o cartão será cobrado de novo) e quando uma cobrança paga pelo link passa 72 horas do vencimento sem pagamento (sem `payment_failure`; o mesmo `payment_url` continua valendo): mantenha o acesso do cliente até o `subscription.suspended`. Esse diz que as tentativas acabaram (`suspension_reason`): cancele a assinatura ou reative-a com `subscriptions.resume`.

A assinatura é a do Standard Webhooks (`webhook-id`, `webhook-timestamp`, `webhook-signature`), com tolerância de 5 minutos; uma assinatura que não confere lança `WebhookVerificationException`. Passe o corpo cru, `String` ou bytes, antes de interpretar.

O evento é tipado: um tipo para cada dado que o webhook carrega (`OrderWebhookEvent` traz um `WebhookOrder`, `DisputeWebhookEvent` a disputa, `IdentifiersWebhookEvent` os identificadores…), e o `type` diz o que aconteceu; um tipo que esta versão do SDK ainda não conhece chega como `UnknownWebhookEvent`, com os dados como vieram. Durante a rotação do segredo o cabeçalho traz mais de uma assinatura, e basta uma conferir. `verifyWebhookSignature` só confere a assinatura.

Todo evento traz o ambiente em que aconteceu, em `event.environment`: `"test"` ou `"live"` (vazio se um servidor antigo não mandou). Recuse o evento do ambiente errado: um endpoint de produção deve responder 400 a um evento `"test"`, para que um teste não dê baixa em um pedido real. O showcase da venda vem em `event.showcaseId` (vazio se um servidor antigo não mandou): um endpoint é de um showcase só, e o mesmo `showcase_id` está nos objetos do evento.

Versão do SDK: 0.9.0 · contrato da API: 0.1.0
