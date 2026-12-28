# frozen_string_literal: true

# Peráta's Ruby SDK tests, with nothing to install: ruby -Ilib -Itest test/perata_test.rb

require "minitest/autorun"
require "json"
require "openssl"
require "socket"
require "uri"
require "perata"

class PerataTest < Minitest::Test
  # Records each request and answers what the test says.
  class Recorder
    attr_reader :seen

    def initialize(&answer)
      @answer = answer
      @seen = []
    end

    def call(method, url, headers, body, _timeout)
      request = { method: method, url: URI(url), headers: headers, body: body }
      @seen << request
      status, payload, extra = @answer.call(request)
      [status, extra, payload.nil? ? "" : JSON.generate(payload)]
    end
  end

  def client(&answer)
    recorder = Recorder.new(&answer)
    [Perata::Client.new("prk_test_key", base_url: "https://perata.test/", transport: recorder), recorder]
  end

  def product(id)
    { "id" => id, "name" => "Curso", "description" => "", "status" => "active", "showcase_id" => "shw_1", "created_at" => "2026-10-17T00:00:00Z" }
  end

  def query(request)
    URI.decode_www_form(request[:url].query.to_s).to_h
  end

  def test_a_call_carries_the_key_and_unwraps_the_data
    perata, recorder = client { [200, { "data" => product("prod_1") }, {}] }
    got = perata.products.get("prod_1")
    assert_equal "prod_1", got.id
    assert_equal "active", got.status
    seen = recorder.seen.first
    assert_equal "GET", seen[:method]
    assert_equal "/api/v1/products/prod_1", seen[:url].path
    assert_equal "Bearer prk_test_key", seen[:headers]["Authorization"]
  end

  def test_a_write_sends_its_body_and_idempotency_key
    perata, recorder = client { [201, { "data" => product("prod_1") }, {}] }
    perata.products.create(Perata::ProductsCreateParams.new(name: "Curso"), idempotency_key: "create-1")
    seen = recorder.seen.first
    assert_equal "POST", seen[:method]
    assert_equal "create-1", seen[:headers]["Idempotency-Key"]
    assert_equal({ "name" => "Curso" }, JSON.parse(seen[:body]))
  end

  def session(client_secret)
    {
      "id" => "pcl_1", "url" => "https://perata.sh/pagamento/pcl_1", "product_id" => "prod_1", "price_id" => "price_1",
      "status" => "active", "label" => "", "notify_customer_email" => true, "renewal_mode" => "", "quantity" => 1, "success_url" => "https://loja.example/obrigado", "cancel_url" => "",
      "expires_at" => nil, "created_at" => "2026-11-16T12:00:00Z", "session_id" => "cs_1", "client_secret" => client_secret,
      "max_installments" => 0, "installment_interest" => nil, "interest_free_installments" => 0, "installment_monthly_rate_bp" => 0, "min_installment_cents" => 0, "pix_discount_bp" => nil, "boleto_discount_bp" => nil, "coupon_stacks_with_method_discount" => nil, "one_subscription_per_customer" => false, "paid_at" => nil, "order_id" => nil, "client_secret_expires_at" => "2026-11-16T12:30:00Z", "status_key" => "sk_1",
      "amount_cents" => nil, "items" => [], "metadata" => {}, "client_reference_id" => "",
      "discount_id" => "", "showcase_id" => "shw_1", "subscription_start_at" => nil
    }
  end

  def test_a_checkout_session_hands_back_the_client_secret_for_the_browser
    calls = 0
    perata, recorder = client do
      calls += 1
      calls == 1 ? [201, { "data" => session("cs_secret_1") }, {}] : [201, { "data" => session("") }, { "Idempotent-Replayed" => "true" }]
    end
    params = { product_id: "prod_1", price_id: "price_1", success_url: "https://loja.example/obrigado" }
    checkout = perata.checkouts.create(params, idempotency_key: "pedido-1")
    assert_equal "cs_secret_1", checkout.client_secret
    assert_equal "cs_1", checkout.session_id
    assert_equal "sk_1", checkout.status_key
    assert_equal "2026-11-16T12:30:00Z", checkout.client_secret_expires_at
    assert_equal "https://perata.sh/pagamento/pcl_1", checkout.url
    assert_nil checkout.expires_at
    seen = recorder.seen.first
    assert_equal "POST", seen[:method]
    assert_equal "/api/v1/checkouts", seen[:url].path
    assert_equal "pedido-1", seen[:headers]["Idempotency-Key"]
    assert_equal({ "product_id" => "prod_1", "price_id" => "price_1", "success_url" => "https://loja.example/obrigado" }, JSON.parse(seen[:body]))
    again = perata.checkouts.create(params, idempotency_key: "pedido-1")
    assert_equal "", again.client_secret
    assert_equal "cs_1", again.session_id
  end

  def test_a_model_that_may_be_null_decodes_both_ways
    pix = { "copia_e_cola" => "000201", "qr_code_svg" => "<svg/>", "expires_at" => nil }
    payment = { "id" => "pay_1", "method" => "pix", "state" => "pending", "unresolved" => false, "card_brand" => "", "card_kind" => "",
                "installments" => 1, "pix" => pix, "boleto" => nil }
    got = Perata::CheckoutClientPayment.from_hash(payment)
    assert_nil got.boleto
    assert_equal "000201", got.pix.copia_e_cola
    assert_nil got.pix.expires_at
  end

  def test_a_base_url_must_be_https_unless_it_is_loopback
    ["https://perata.sh", "http://localhost:8080", "http://LOCALHOST", "http://127.0.0.1:1", "http://127.255.0.3", "http://[::1]:8080"].each do |base_url|
      Perata::Client.new("k", base_url: base_url)
    end
    ["http://perata.sh", "http://localhost.evil.test", "http://127.0.0.1.evil.test", "http://10.0.0.1", "ftp://localhost", "perata.sh", "", "http://[::2]"].each do |base_url|
      error = assert_raises(ArgumentError, base_url) { Perata::Client.new("k", base_url: base_url) }
      assert_match(/must be https/, error.message)
    end
  end

  def test_a_discount_goes_through_create_get_list_and_delete
    discount = ->(id) { JSON.parse(%q({"id":"__ID__","name":"Black","code":null,"type":"percentage","basis_points":1000,"amount_cents":0,"currency":"BRL","duration":"once","duration_in_months":0,"max_redemptions":null,"max_redemptions_per_customer":null,"redemptions_count":0,"starts_at":"2026-10-17T00:00:00Z","ends_at":null,"status":"active","product_ids":["prod_1"],"created_at":"2026-10-17T00:00:00Z","modified_at":"2026-10-17T00:00:00Z"}).sub("__ID__", id)) }
    perata, recorder = client do |request|
      case request[:method]
      when "POST" then [201, { "data" => discount.call("disc_1") }, {}]
      when "DELETE" then [204, nil, {}]
      else
        if request[:url].path == "/api/v1/discounts"
          page = query(request)["page"]
          [200, { "data" => { "items" => [discount.call("disc_#{page}")], "pagination" => { "total_count" => 2, "max_page" => 2 } } }, {}]
        else
          [200, { "data" => discount.call("disc_1") }, {}]
        end
      end
    end
    created = perata.discounts.create({ name: "Black", type: "percentage", duration: "once", basis_points: 1000 })
    assert_equal ["disc_1", nil, ["prod_1"]], [created.id, created.code, created.product_ids]
    assert_equal "Black", perata.discounts.get("disc_1").name
    assert_equal %w[disc_1 disc_2], perata.discounts.list_iter(limit: 1).map(&:id)
    assert_nil perata.discounts.delete("disc_1")
    assert_equal [["POST", "/api/v1/discounts"], ["GET", "/api/v1/discounts/disc_1"], ["GET", "/api/v1/discounts"], ["GET", "/api/v1/discounts"], ["DELETE", "/api/v1/discounts/disc_1"]],
                 recorder.seen.map { |seen| [seen[:method], seen[:url].path] }
    assert_equal({ "name" => "Black", "type" => "percentage", "duration" => "once", "basis_points" => 1000 }, JSON.parse(recorder.seen.first[:body]))
  end

  def test_a_free_form_value_decodes_nested
    state = JSON.parse('{"id":"cus_1","showcase_id":"shw_1","name":"Ana","email":"ana@example.com","external_id":"","status":"active","created_at":"2026-10-17T00:00:00Z","active_subscriptions":[],"granted_benefits":[{"id":"gr_1","granted_at":"2026-10-17T00:00:00Z","benefit_id":"ben_1","benefit_type":"feature_flag","benefit_metadata":{"flags":{"beta":true,"limits":{"seats":5,"tiers":["a",2,null,1.5]}}},"properties":{"links":[{"url":"https://example.com","expires":null}]}}]}')
    perata, = client { [200, { "data" => state }, {}] }
    grant = perata.customers.get_state("cus_1").granted_benefits.first
    assert_equal({ "flags" => { "beta" => true, "limits" => { "seats" => 5, "tiers" => ["a", 2, nil, 1.5] } } }, grant.benefit_metadata)
    assert_equal({ "links" => [{ "url" => "https://example.com", "expires" => nil }] }, grant.properties)
  end

  def test_a_post_without_a_key_is_sent_with_its_own_a_get_with_none
    perata, recorder = client { [201, { "data" => product("prod_1") }, {}] }
    2.times { perata.products.create(Perata::ProductsCreateParams.new(name: "Curso")) }
    perata.products.create(Perata::ProductsCreateParams.new(name: "Curso"), idempotency_key: "mine")
    perata.products.get("prod_1")
    keys = recorder.seen.map { |seen| seen[:headers]["Idempotency-Key"] }
    uuid = /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
    assert_match uuid, keys[0]
    assert_match uuid, keys[1]
    refute_equal keys[0], keys[1]
    assert_equal ["mine", nil], keys[2..]
  end

  def test_iterating_walks_every_page
    perata, recorder = client do |request|
      page = query(request)["page"]
      [200, { "data" => { "items" => [product("prod_#{page}")], "pagination" => { "total_count" => 3, "max_page" => 3 } } }, {}]
    end
    assert_equal %w[prod_1 prod_2 prod_3], perata.products.list_iter(limit: 1).map(&:id)
    assert_equal "1", query(recorder.seen.first)["limit"]
  end

  def test_a_metadata_filter_is_sent_as_one_pair_a_key_the_keys_sorted_and_escaped
    perata, recorder = client { [200, { "data" => { "items" => [], "pagination" => { "total_count" => 0, "max_page" => 1 } } }, {}] }
    metadata = { "pedido" => "123", "camera id" => "a/b" }
    perata.orders.list(client_reference_id: "pedido-1", metadata: metadata)
    assert_equal "client_reference_id=pedido-1&metadata%5Bcamera+id%5D=a%2Fb&metadata%5Bpedido%5D=123", recorder.seen[0][:url].query
    assert_equal({ "client_reference_id" => "pedido-1", "metadata[camera id]" => "a/b", "metadata[pedido]" => "123" }, query(recorder.seen[0]))
    assert_empty perata.checkouts.list_iter(limit: 1, metadata: metadata).to_a
    assert_equal "page=1&limit=1&metadata%5Bcamera+id%5D=a%2Fb&metadata%5Bpedido%5D=123", recorder.seen[1][:url].query
  end

  def test_customers_are_listed_by_email
    perata, recorder = client { [200, { "data" => { "items" => [], "pagination" => { "total_count" => 0, "max_page" => 1 } } }, {}] }
    perata.customers.list(email: "ana@example.com")
    assert_equal "/api/v1/customers", recorder.seen[0][:url].path
    assert_equal "email=ana%40example.com", recorder.seen[0][:url].query
  end

  # A graduated price goes out with its tiers and without the fixed amount, and a
  # subscription reads back the quantity it bills and the order reference it came
  # from; amount_cents is the cycle's total for that quantity.
  def test_a_graduated_price_carries_its_tiers_and_a_subscription_its_quantity
    tiers = [{ "up_to" => 1, "unit_amount_cents" => 25_000 }, { "up_to" => nil, "unit_amount_cents" => 15_000 }]
    price = { "id" => "price_1", "product_id" => "prod_1", "type" => "recurring", "interval" => "month", "interval_count" => 1, "currency" => "BRL", "status" => "active", "amount_cents" => 0, "pricing_model" => "graduated", "unit_amount_cents" => nil, "unit_label" => "câmera", "unit_label_plural" => "câmeras", "tiers" => tiers }
    subscription = { "id" => "sub_1", "label" => "", "notify_customer_email" => true, "renewal_mode" => "manual", "amount_cents" => 55_000, "cancel_at_period_end" => false, "client_reference_id" => "pedido-9", "currency" => "BRL", "current_period_end" => "2026-12-20T00:00:00Z", "current_period_start" => "2026-11-20T00:00:00Z", "customer_id" => "cus_1", "interval" => "month", "metadata" => { "camera" => "c1" }, "price_id" => "price_1", "product_id" => "prod_1", "quantity" => 3, "showcase_id" => "shw_1", "status" => "active", "suspended_at" => nil, "suspension_reason" => nil, "trial_end" => nil, "trial_start" => nil }
    perata, recorder = client { |request| request[:method] == "POST" ? [201, { "data" => price }, {}] : [200, { "data" => subscription }, {}] }
    created = perata.prices.create({ product_id: "prod_1", type: "recurring", interval: "month", pricing_model: "graduated", tiers: tiers, unit_label: "câmera", unit_label_plural: "câmeras" })
    assert_equal "/api/v1/prices", recorder.seen[0][:url].path
    sent = JSON.parse(recorder.seen[0][:body])
    assert_equal "graduated", sent["pricing_model"]
    assert_equal tiers, sent["tiers"]
    refute sent.key?("amount_cents")
    assert_equal ["graduated", 0, nil], [created.pricing_model, created.amount_cents, created.unit_amount_cents]
    assert_equal [[1, 25_000], [nil, 15_000]], created.tiers.map { |tier| [tier.up_to, tier.unit_amount_cents] }
    got = perata.subscriptions.get("sub_1")
    assert_equal "/api/v1/subscriptions/sub_1", recorder.seen[1][:url].path
    assert_equal [3, 55_000, "pedido-9"], [got.quantity, got.amount_cents, got.client_reference_id]
  end

  # A checkout adds the buyer's remaining days to the first period, an extension
  # goes out alone (no price_id), and the sale reads back what it took: the
  # discount on the order and on the subscription, and the change scheduled for
  # the next period.
  def test_a_first_period_extension_and_the_discounts_the_sale_reads_back
    answers = {
      "POST /api/v1/checkouts" => [201, '{"data":{"id":"pcl_1","showcase_id":"x","url":"x","product_id":"prod_1","price_id":"price_1","status":"active","label":"x","quantity":0,"amount_cents":null,"items":[],"metadata":{},"client_reference_id":"x","success_url":"x","cancel_url":"x","expires_at":null,"subscription_start_at":null,"discount_id":"disc_1","first_period_extra_days":30,"renewal_mode":"manual","notify_customer_email":false,"created_at":"2026-11-20T12:00:00Z","session_id":"cs_1","client_secret":"cs_secret_1","max_installments":0,"installment_interest":null,"interest_free_installments":0,"installment_monthly_rate_bp":0,"min_installment_cents":0,"pix_discount_bp":null,"boleto_discount_bp":null,"coupon_stacks_with_method_discount":null,"one_subscription_per_customer":false,"paid_at":null,"order_id":null,"client_secret_expires_at":"2026-11-20T12:00:00Z","status_key":"x"}}'],
      "PATCH /api/v1/subscriptions/sub_1" => [200, '{"data":{"id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","status":"active","amount_cents":0,"quantity":0,"currency":"BRL","interval":"x","current_period_start":"2026-11-20T12:00:00Z","current_period_end":"2026-11-20T12:00:00Z","cancel_at_period_end":false,"pending_update":{"price_id":"price_2","quantity":5,"amount_cents":90000,"effective_at":"2026-12-20T03:00:00Z"},"suspended_at":null,"suspension_reason":null,"trial_start":null,"trial_end":null,"metadata":{},"client_reference_id":"x","discount_id":"disc_1","discount_ends_at":"2027-03-01T03:00:00Z","first_period_extra_days":30,"renewal_mode":"manual","label":"x","notify_customer_email":false}}'],
      "GET /api/v1/subscriptions/sub_2" => [200, '{"data":{"id":"sub_2","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","status":"active","amount_cents":0,"quantity":0,"currency":"BRL","interval":"x","current_period_start":"2026-11-20T12:00:00Z","current_period_end":"2026-11-20T12:00:00Z","cancel_at_period_end":false,"pending_update":null,"suspended_at":null,"suspension_reason":null,"trial_start":null,"trial_end":null,"metadata":{},"client_reference_id":"x","discount_id":null,"discount_ends_at":null,"first_period_extra_days":null,"renewal_mode":"manual","label":"x","notify_customer_email":false}}'],
      "GET /api/v1/orders/ord_1" => [200, '{"data":{"id":"ord_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","amount_cents":9000,"currency":"BRL","status":"open","paid_at":null,"order_status":null,"refunded_amount_cents":0,"installments":0,"installment_interest_cents":0,"payment_method_discount_cents":0,"payment_method_discount_bp":0,"items":[],"metadata":{},"client_reference_id":"x","subscription_id":null,"cycle_sequence":null,"period_start":null,"period_end":null,"discount_id":"disc_1","discount_code":"BEMVINDO","subtotal_cents":10000,"discount_cents":1000}}'],
      "GET /api/v1/prices/price_1" => [200, '{"data":{"id":"price_1","product_id":"prod_1","currency":"BRL","amount_cents":9000,"type":"one_time","interval":"none","interval_count":0,"pricing_model":"fixed","unit_amount_cents":null,"tiers":[],"unit_label":"x","unit_label_plural":"x","minimum_units":null,"maximum_units":null,"status":"archived"}}']
    }
    perata, recorder = client do |request|
      status, body = answers.fetch("#{request[:method]} #{request[:url].path}")
      [status, JSON.parse(body), {}]
    end
    checkout = perata.checkouts.create({ product_id: "prod_1", price_id: "price_1", first_period_extra_days: 30 })
    assert_equal 30, JSON.parse(recorder.seen[0][:body])["first_period_extra_days"]
    assert_equal [30, "disc_1"], [checkout.first_period_extra_days, checkout.discount_id]
    subscription = perata.subscriptions.update("sub_1", { extend_current_period_days: 15 })
    sent = JSON.parse(recorder.seen[1][:body])
    assert_equal ["PATCH", 15], [recorder.seen[1][:method], sent["extend_current_period_days"]]
    refute sent.key?("price_id")
    assert_equal [30, "disc_1", "2027-03-01T03:00:00Z"], [subscription.first_period_extra_days, subscription.discount_id, subscription.discount_ends_at]
    pending = subscription.pending_update
    assert_equal ["price_2", 5, 90_000, "2026-12-20T03:00:00Z"], [pending.price_id, pending.quantity, pending.amount_cents, pending.effective_at]
    none = perata.subscriptions.get("sub_2")
    assert_equal [nil, nil, nil], [none.pending_update, none.first_period_extra_days, none.discount_id]
    order = perata.orders.get("ord_1")
    assert_equal [10_000, 1000, "disc_1", "BEMVINDO"], [order.subtotal_cents, order.discount_cents, order.discount_id, order.discount_code]
    price = perata.prices.get("price_1")
    assert_equal ["/api/v1/prices/price_1", "archived"], [recorder.seen[4][:url].path, price.status]
  end

  # The payment reads back its fee, its net, its split and the payout that pays it.
  def test_a_payment_reads_back_its_fee_its_split_and_its_payout
    perata, = client { [200, JSON.parse('{"data":{"id":"pay_1","showcase_id":"x","checkout_id":"x","customer_id":"x","method":"card","state":"unknown","amount_cents":0,"captured_cents":0,"refunded_cents":0,"currency":"BRL","created_at":"2026-11-20T12:00:00Z","metadata":{},"client_reference_id":"x","installments":0,"installment_amount_cents":0,"installment_interest_cents":0,"payment_method_discount_cents":0,"payment_method_discount_bp":0,"subscription_id":null,"cycle_sequence":null,"period_start":null,"period_end":null,"fee_cents":450,"net_cents":8550,"expected_payout_on":"2026-12-21","payout_deposited_on":null,"payout_id":null,"split":[{"recipient_id":"shw_2","amount_cents":9000,"fee_cents":450,"net_cents":8550}]}}'), {}] }
    payment = perata.payments.get("pay_1")
    assert_equal [450, 8550, "2026-12-21", nil, nil], [payment.fee_cents, payment.net_cents, payment.expected_payout_on, payment.payout_id, payment.payout_deposited_on]
    assert_equal [["shw_2", 9000, 450, 8550]], payment.split.map { |each| [each.recipient_id, each.amount_cents, each.fee_cents, each.net_cents] }
  end

  # The balance carries its period, the payouts are filtered and walked page by
  # page, and a payout reads back its lines: a fee has no payment.
  def test_the_balance_and_the_payouts_read_back_what_will_be_deposited
    perata, recorder = client do |request|
      path = request[:url].path
      if path == "/api/v1/balance"
        [200, JSON.parse('{"data":{"total_to_receive_cents":100000,"released_cents":10000,"held_cents":5000,"scheduled_cents":60000,"later_cents":25000,"deposited_cents":42000,"period_from":"2026-11-01","period_to":"2026-11-20","currency":"BRL"}}'), {}]
      elsif path == "/api/v1/payouts/po_20261120"
        [200, JSON.parse('{"data":{"id":"po_20261120","status":"deposited","expected_on":"2026-11-20","deposited_on":"2026-11-20","amount_cents":10000,"fee_cents":450,"net_cents":9550,"currency":"BRL","item_count":2,"items":[{"kind":"sale","payment_id":"pay_1","installment":1,"status":"deposited","amount_cents":10000,"fee_cents":300,"net_cents":9700},{"kind":"fee","payment_id":null,"installment":0,"status":"deposited","amount_cents":0,"fee_cents":150,"net_cents":-150}]}}'), {}]
      elsif request[:url].query.to_s.include?("page=2")
        [200, JSON.parse('{"data":{"items":[{"id":"po_20261119","status":"released","expected_on":"2026-11-19","deposited_on":null,"amount_cents":5000,"fee_cents":200,"net_cents":4800,"currency":"BRL","item_count":2}],"pagination":{"total_count":2,"max_page":2}}}'), {}]
      else
        [200, JSON.parse('{"data":{"items":[{"id":"po_20261120","status":"deposited","expected_on":"2026-11-20","deposited_on":"2026-11-20","amount_cents":10000,"fee_cents":450,"net_cents":9550,"currency":"BRL","item_count":2}],"pagination":{"total_count":2,"max_page":2}}}'), {}]
      end
    end
    balance = perata.balance.get(date_from: "2026-11-01", date_to: "2026-11-20")
    assert_equal "date_from=2026-11-01&date_to=2026-11-20", recorder.seen[0][:url].query
    assert_equal [100_000, 42_000, "2026-11-01", "2026-11-20", "BRL"], [balance.total_to_receive_cents, balance.deposited_cents, balance.period_from, balance.period_to, balance.currency]
    assert_equal balance.total_to_receive_cents, balance.released_cents + balance.held_cents + balance.scheduled_cents + balance.later_cents
    walked = perata.payouts.list_iter(status: "deposited", date_from: "2026-11-01", sorting: "-date", limit: 1).map do |payout|
      assert_equal payout.amount_cents - payout.fee_cents, payout.net_cents
      assert_equal payout.status == "deposited", !payout.deposited_on.nil?
      "#{payout.id}:#{payout.status}"
    end
    assert_equal ["po_20261120:deposited", "po_20261119:released"], walked
    assert_equal({ "page" => "1", "limit" => "1", "status" => "deposited", "date_from" => "2026-11-01", "sorting" => "-date" }, query(recorder.seen[1]))
    payout = perata.payouts.get("po_20261120")
    assert_equal [9550, 2], [payout.net_cents, payout.items.length]
    sale, fee = payout.items
    assert_equal ["sale", "pay_1", 1, 9700], [sale.kind, sale.payment_id, sale.installment, sale.net_cents]
    assert_equal ["fee", nil, -150], [fee.kind, fee.payment_id, fee.net_cents]
  end

  # A checkout says how its subscription renews, the subscription reads back the
  # mode it resolved to, its label and whether the buyer is written to, an update
  # changes them, and the open renewal charge is read by its own route; without
  # one the API answers 404 no_open_charge.
  def test_the_renewal_mode_the_label_and_the_open_charge
    answers = {
      "POST /api/v1/checkouts" => [201, '{"data":{"id":"pcl_1","showcase_id":"x","url":"x","product_id":"prod_1","price_id":"price_1","status":"active","label":"Olho de Águia · Ana","quantity":0,"amount_cents":null,"items":[],"metadata":{},"client_reference_id":"x","success_url":"x","cancel_url":"x","expires_at":null,"subscription_start_at":null,"discount_id":"x","first_period_extra_days":null,"renewal_mode":"automatic","notify_customer_email":false,"created_at":"2026-11-20T12:00:00Z","session_id":"cs_1","client_secret":"cs_secret_1","max_installments":0,"installment_interest":null,"interest_free_installments":0,"installment_monthly_rate_bp":0,"min_installment_cents":0,"pix_discount_bp":null,"boleto_discount_bp":null,"coupon_stacks_with_method_discount":null,"one_subscription_per_customer":false,"paid_at":null,"order_id":null,"client_secret_expires_at":"2026-11-20T12:00:00Z","status_key":"x"}}'],
      "PATCH /api/v1/subscriptions/sub_1" => [200, '{"data":{"id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","status":"active","amount_cents":0,"quantity":0,"currency":"BRL","interval":"x","current_period_start":"2026-11-20T12:00:00Z","current_period_end":"2026-11-20T12:00:00Z","cancel_at_period_end":false,"pending_update":null,"suspended_at":null,"suspension_reason":null,"trial_start":null,"trial_end":null,"metadata":{},"client_reference_id":"x","discount_id":null,"discount_ends_at":null,"first_period_extra_days":null,"renewal_mode":"pix_automatic","label":"Olho de Águia · Ana","notify_customer_email":false}}'],
      "GET /api/v1/subscriptions/sub_1/open-charge" => [200, '{"data":{"id":"rc_1","subscription_id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","cycle_sequence":2,"amount_cents":9000,"currency":"BRL","label":"Olho de Águia · Ana","renewal_mode":"manual","period_start":"2026-11-20T12:00:00Z","period_end":"2026-11-20T12:00:00Z","due_at":"2026-12-20T03:00:00Z","expires_at":"2026-12-27T03:00:00Z","payment_url":"https://perata.sh/pagar/rc_1","metadata":{},"client_reference_id":"x","reminder":null,"days_until_due":null,"notify_customer_email":true}}']
    }
    perata, recorder = client do |request|
      status, body = answers["#{request[:method]} #{request[:url].path}"]
      status ? [status, JSON.parse(body), {}] : [404, { "error" => "no_open_charge", "message" => "A assinatura não tem cobrança de renovação em aberto." }, {}]
    end
    label = "Olho de Águia · Ana"
    checkout = perata.checkouts.create({ product_id: "prod_1", price_id: "price_1", renewal_mode: "automatic", notify_customer_email: false, label: label })
    sent = JSON.parse(recorder.seen[0][:body])
    assert_equal ["automatic", false, label], [sent["renewal_mode"], sent["notify_customer_email"], sent["label"]]
    assert_equal ["automatic", false, label], [checkout.renewal_mode, checkout.notify_customer_email, checkout.label]
    subscription = perata.subscriptions.update("sub_1", { renewal_mode: "manual", notify_customer_email: true, label: label })
    sent = JSON.parse(recorder.seen[1][:body])
    assert_equal ["manual", true, label], [sent["renewal_mode"], sent["notify_customer_email"], sent["label"]]
    assert_equal ["pix_automatic", label, false], [subscription.renewal_mode, subscription.label, subscription.notify_customer_email]
    charge = perata.subscriptions.get_open_charge("sub_1")
    assert_equal "/api/v1/subscriptions/sub_1/open-charge", recorder.seen[2][:url].path
    assert_equal ["rc_1", "sub_1", 9000, "manual"], [charge.id, charge.subscription_id, charge.amount_cents, charge.renewal_mode]
    assert_equal ["https://perata.sh/pagar/rc_1", "2026-12-20T03:00:00Z", "2026-12-27T03:00:00Z", nil, nil, true],
                 [charge.payment_url, charge.due_at, charge.expires_at, charge.reminder, charge.days_until_due, charge.notify_customer_email]
    refused = assert_raises(Perata::Error) { perata.subscriptions.get_open_charge("sub_2") }
    assert_equal [404, "no_open_charge"], [refused.status, refused.code]
  end

  # The next cycle is paid before its due date: a POST with the discount opens its
  # charge, and a next cycle already paid is a 409 next_cycle_already_paid.
  def test_the_early_renewal
    perata, recorder = client do |request|
      if "#{request[:method]} #{request[:url].path}" == "POST /api/v1/subscriptions/sub_1/renew-early"
        [200, JSON.parse('{"data":{"id":"rc_2","subscription_id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","cycle_sequence":3,"amount_cents":8100,"currency":"BRL","label":"Olho de Águia · Ana","renewal_mode":"manual","period_start":"2026-12-20T03:00:00Z","period_end":"2027-01-20T03:00:00Z","due_at":"2026-12-20T03:00:00Z","expires_at":"2026-12-20T03:00:00Z","payment_url":"https://perata.sh/pagamento/pcl_2","metadata":{},"client_reference_id":"x","reminder":null,"days_until_due":null,"notify_customer_email":true}}'), {}]
      else
        [409, { "error" => "next_cycle_already_paid", "message" => "O próximo ciclo já está pago." }, {}]
      end
    end
    charge = perata.subscriptions.renew_early("sub_1", { discount_id: "disc_1" })
    assert_equal ["POST", "/api/v1/subscriptions/sub_1/renew-early"], [recorder.seen[0][:method], recorder.seen[0][:url].path]
    assert_equal({ "discount_id" => "disc_1" }, JSON.parse(recorder.seen[0][:body]))
    assert_equal ["https://perata.sh/pagamento/pcl_2", 3, "2026-12-20T03:00:00Z"], [charge.payment_url, charge.cycle_sequence, charge.expires_at]
    refused = assert_raises(Perata::Error) { perata.subscriptions.renew_early("sub_2", {}) }
    assert_equal [409, "next_cycle_already_paid"], [refused.status, refused.code]
  end

  # The renewal events carry the charge: due, and the reminder with its days.
  def test_the_renewal_events_carry_the_charge
    now = Time.at(SIGNED_AT + 120)
    due = Perata.verify_webhook(NEW_SECRET, webhook_headers("msg_7", SIGNED_AT, "v1,BKbvaeGeiiLKhXAhfIIqaaxztbvGy5+Lj3u3m+Zec9w="), '{"id":"msg_7","type":"subscription.renewal_due","timestamp":"2026-10-22T12:00:00Z","data":{"id":"rc_1","subscription_id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","cycle_sequence":2,"amount_cents":9000,"currency":"BRL","label":"Olho de Águia · Ana","renewal_mode":"manual","period_start":"2026-11-20T12:00:00Z","period_end":"2026-11-20T12:00:00Z","due_at":"2026-12-20T03:00:00Z","expires_at":"2026-12-27T03:00:00Z","payment_url":"https://perata.sh/pagar/rc_1","metadata":{},"client_reference_id":"x","notify_customer_email":true,"reminder":null,"days_until_due":null}}', now: now)
    assert_instance_of Perata::RenewalChargeWebhookEvent, due
    assert_equal ["subscription.renewal_due", "rc_1", "https://perata.sh/pagar/rc_1", nil], [due.type, due.data.id, due.data.payment_url, due.data.reminder]
    reminder = Perata.verify_webhook(NEW_SECRET, webhook_headers("msg_8", SIGNED_AT, "v1,D1dd09VwdIBIDIq3Tp/yC+mhhlORnZyN/P/KU4sxX2Q="), '{"id":"msg_8","type":"subscription.renewal_reminder","timestamp":"2026-10-22T12:00:00Z","environment":"live","showcase_id":"shw_1","data":{"id":"rc_1","subscription_id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","cycle_sequence":2,"amount_cents":9000,"currency":"BRL","label":"Olho de Águia · Ana","renewal_mode":"manual","period_start":"2026-11-20T12:00:00Z","period_end":"2026-11-20T12:00:00Z","due_at":"2026-12-20T03:00:00Z","expires_at":"2026-12-27T03:00:00Z","payment_url":"https://perata.sh/pagar/rc_1","metadata":{},"client_reference_id":"x","notify_customer_email":true,"reminder":"before_due","days_until_due":3}}', now: now)
    assert_equal ["subscription.renewal_reminder", "live", "before_due", 3], [reminder.type, reminder.environment, reminder.data.reminder, reminder.data.days_until_due]
  end

  def test_usage_ingestion_carries_the_source_credential_and_its_events
    recorder = Recorder.new { [200, { "data" => { "created" => 1, "replayed" => 0 } }, {}] }
    usage = Perata::Client.new("pus_live_source", base_url: "https://perata.test/", transport: recorder)
    receipt = usage.usage.ingest({ events: [{
      customer_id: "cus_1", external_event_id: "req-1", input_tokens: "1200", output_tokens: "300", cached_tokens: "0",
      occurred_at: "2026-11-13T12:00:00Z", _cost: { amount: "1.250000", currency: "brl" }
    }] })
    assert_equal [1, 0], [receipt.created, receipt.replayed]
    seen = recorder.seen.first
    assert_equal "POST", seen[:method]
    assert_equal "/api/v1/usage/token-events", seen[:url].path
    assert_equal "Bearer pus_live_source", seen[:headers]["Authorization"]
    sent = JSON.parse(seen[:body])
    assert_equal 1, sent["events"].length
    assert_equal({ "amount" => "1.250000", "currency" => "brl" }, sent["events"][0]["_cost"])
    refute sent["events"][0].key?("_llm")
    refute sent["events"][0].key?("parent_id")
    typed = Perata::UsageIngestEvent.new(customer_id: "cus_1", external_event_id: "req-2", input_tokens: "1", output_tokens: "0", cached_tokens: "0",
                                         occurred_at: "2026-11-13T12:00:00Z", _llm: Perata::UsageIngestEventLlm.new(vendor: "openai", model: "gpt"))
    usage.usage.ingest(Perata::UsageIngestParams.new(events: [typed]))
    assert_equal({ "vendor" => "openai", "model" => "gpt" }, JSON.parse(recorder.seen.last[:body])["events"][0]["_llm"])
  end

  def test_usage_ingestion_errors_are_the_flat_error_document
    event = { customer_id: "cus_1", external_event_id: "req-1", input_tokens: "1", output_tokens: "0", cached_tokens: "0", occurred_at: "2026-11-13T12:00:00Z" }
    [
      [401, { "error" => "invalid_credential" }, "invalid_credential", 0, ""],
      [409, { "error" => "conflict", "record" => 2, "message" => "conflict" }, "conflict", 2, "conflict"],
      [422, { "error" => "invalid_request", "record" => 3, "message" => "validation failed: customer_id", "fields" => { "customer_id" => ["unknown"] } }, "invalid_request", 3, "validation failed: customer_id"],
      [400, { "error" => "invalid_request", "message" => "malformed JSON" }, "invalid_request", 0, "malformed JSON"],
      [415, { "error" => "unsupported_media_type" }, "unsupported_media_type", 0, ""],
      [500, { "error" => "unavailable" }, "unavailable", 0, ""]
    ].each do |status, body, code, record, message|
      perata, = client { [status, body, {}] }
      refused = assert_raises(Perata::Error) { perata.usage.ingest({ events: [event] }) }
      assert_equal [status, code, record, message], [refused.status, refused.code, refused.record, refused.message]
      assert_equal({ "customer_id" => ["unknown"] }, refused.fields) if status == 422
    end
  end

  def test_an_error_wrapped_in_data_by_an_older_server_is_still_read
    event = { customer_id: "cus_1", external_event_id: "req-1", input_tokens: "1", output_tokens: "0", cached_tokens: "0", occurred_at: "2026-11-13T12:00:00Z" }
    perata, = client { [409, { "data" => { "error" => "event_conflict", "record" => 2, "message" => "conflict" } }, {}] }
    refused = assert_raises(Perata::Error) { perata.usage.ingest({ events: [event] }) }
    assert_equal [409, "event_conflict", 2, "conflict"], [refused.status, refused.code, refused.record, refused.message]
  end

  def test_a_refusal_is_a_typed_error
    perata, = client do |request|
      if request[:url].path == "/api/v1/customers"
        [422, { "error" => "invalid_request", "fields" => { "email" => ["send an e-mail"] } }, {}]
      else
        [429, nil, { "retry-after" => "7" }]
      end
    end
    refused = assert_raises(Perata::Error) { perata.customers.create({ name: "x", email: "x" }) }
    assert_equal [422, "invalid_request"], [refused.status, refused.code]
    assert_equal ["send an e-mail"], refused.fields["email"]
    limited = assert_raises(Perata::Error) { perata.products.list }
    assert_equal [429, 7], [limited.status, limited.retry_after]
  end

  # The webhook vectors every SDK checks: Standard Webhooks' own example, and
  # Peráta events signed under two secrets, as while one is rotated.
  REFERENCE_SECRET = "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"
  OLD_SECRET = "whsec_cGVyYXRhLXNkay1vbGQta2V5LTAxMjM0NTY3ODlhYmM="
  NEW_SECRET = "whsec_cGVyYXRhLXNkay1uZXcta2V5LTAxMjM0NTY3ODlhYmM="
  ORDER_PAID = '{"id":"msg_2","type":"order.paid","timestamp":"2026-10-22T12:00:00Z","data":{"id":"ord_1","customer_id":"cus_1","product_id":"prod_1","price_id":"price_1","amount_cents":12000,"currency":"BRL","status":"succeeded","paid_at":"2026-10-22T12:00:00Z","order_status":"paid","refunded_amount_cents":0,"refund_id":null,"refund_amount_cents":null,"installments":3,"installment_interest_cents":360,"payment_method_discount_cents":0,"payment_method_discount_bp":0,"items":[],"metadata":{},"client_reference_id":"","showcase_id":"shw_1","subtotal_cents":12000,"discount_cents":0,"discount_id":null,"discount_code":null}}'
  USAGE_RECORDED = '{"id":"msg_3","type":"usage_event.recorded","timestamp":"2026-10-22T12:00:00Z","data":{"event_id":"ue_1","aggregate":"usage_event","aggregate_id":"ue_1","merchant_id":"mer_1","environment":"test"}}'
  PAYOUT_SENT = '{"id":"msg_4","type":"payout.sent","timestamp":"2026-10-22T12:00:00Z","data":{"payout_id":"po_1","amount_cents":5000}}'
  ORDER_PAID_LIVE = '{"id":"msg_5","type":"order.paid","timestamp":"2026-10-22T12:00:00Z","environment":"live","showcase_id":"shw_1","data":{"id":"ord_1","customer_id":"cus_1","product_id":"prod_1","price_id":"price_1","amount_cents":12000,"currency":"BRL","status":"succeeded","paid_at":"2026-10-22T12:00:00Z","order_status":"paid","refunded_amount_cents":0,"refund_id":null,"refund_amount_cents":null,"installments":3,"installment_interest_cents":360,"payment_method_discount_cents":0,"payment_method_discount_bp":0,"items":[],"metadata":{},"client_reference_id":"","showcase_id":"shw_1","subtotal_cents":12000,"discount_cents":0,"discount_id":null,"discount_code":null}}'
  PAYOUT_SENT_TEST = '{"id":"msg_6","type":"payout.sent","timestamp":"2026-10-22T12:00:00Z","environment":"test","data":{"payout_id":"po_1","amount_cents":5000}}'
  SIGNED_AT = 1_792_670_400

  def webhook_headers(id, at, signature)
    { "Webhook-Id" => id, "webhook-timestamp" => at.to_s, "webhook-signature" => signature }
  end

  def test_the_standard_webhooks_vector_verifies
    body = '{"test": 2432232314}'
    headers = webhook_headers("msg_p5jXN8AQM9LWM0D4loKWxJek", 1_614_265_330, "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=")
    at = Time.at(1_614_265_330)
    assert_nil Perata.verify_webhook_signature(REFERENCE_SECRET, headers, body, now: at)
    [[REFERENCE_SECRET, "#{body} ", at], [REFERENCE_SECRET, body, at + 301], [NEW_SECRET, body, at]].each do |secret, payload, now|
      assert_raises(Perata::WebhookVerificationError) { Perata.verify_webhook_signature(secret, headers, payload, now: now) }
    end
  end

  def test_a_timestamp_that_is_not_plain_digits_is_refused
    body = '{"test": 2432232314}'
    [["+1614265330", "JQsSpSSK1m9NI2FueDRZN3FL/jU9336idQcq6VmF+c8="], ["²", "PEggIsKE32VQ8J4ZIk9apRhPy7w+a20bxGpjk1K4/HY="], ["", "x"], ["1_6", "x"]].each do |stamp, signature|
      headers = webhook_headers("msg_p5jXN8AQM9LWM0D4loKWxJek", stamp, "v1,#{signature}")
      assert_raises(Perata::WebhookVerificationError, stamp) { Perata.verify_webhook_signature(REFERENCE_SECRET, headers, body, now: Time.at(1_614_265_330)) }
    end
  end

  def test_a_webhook_carries_the_environment_it_happened_in
    now = Time.at(SIGNED_AT + 120)
    [["msg_2", "v1,F6yjAk5yoz2jK2Q70MVlMG2eFKNVM17nIhiWKfmjCzc= v1,npiewgDGHvzxB3L7ys4KBiP2hooWdiMkdW2tPNyOv/8=", ORDER_PAID], ["msg_3", "v1,Z3E2vTbczigiySfkzakxuZotPn9FlBY1KAET6hPEZoU=", USAGE_RECORDED], ["msg_4", "v1,Sa/yofA3h/58pFR+rIiWdIc8qXfcuqvyJSjxn4oJ1ZY=", PAYOUT_SENT]].each do |id, signature, body|
      assert_equal "", Perata.verify_webhook(NEW_SECRET, webhook_headers(id, SIGNED_AT, signature), body, now: now).environment, id
      assert_equal "", Perata.verify_webhook(NEW_SECRET, webhook_headers(id, SIGNED_AT, signature), body, now: now).showcase_id, id
    end
    order = Perata.verify_webhook(NEW_SECRET, webhook_headers("msg_5", SIGNED_AT, "v1,uz6PnD5ymh2ny+f3isuMCyoYJ/B1du6G21/9CW1HB7I="), ORDER_PAID_LIVE, now: now)
    assert_instance_of Perata::OrderWebhookEvent, order
    assert_equal "live", order.environment
    assert_equal "shw_1", order.showcase_id
    assert_equal "shw_1", order.data.showcase_id
    unknown = Perata.verify_webhook(NEW_SECRET, webhook_headers("msg_6", SIGNED_AT, "v1,6He63m1rUlB789sgtRAHqex4wyKkzAwdHt6uRsp8YQM="), PAYOUT_SENT_TEST, now: now)
    assert_instance_of Perata::UnknownWebhookEvent, unknown
    assert_equal "test", unknown.environment
    assert_equal "", unknown.showcase_id
  end

  def test_a_webhook_answers_its_typed_event
    now = Time.at(SIGNED_AT + 120)
    headers = webhook_headers("msg_2", SIGNED_AT, "v1,F6yjAk5yoz2jK2Q70MVlMG2eFKNVM17nIhiWKfmjCzc= v1,npiewgDGHvzxB3L7ys4KBiP2hooWdiMkdW2tPNyOv/8=")
    [NEW_SECRET, OLD_SECRET].each do |secret|
      event = Perata.verify_webhook(secret, headers, ORDER_PAID, now: now)
      assert_instance_of Perata::OrderWebhookEvent, event
      assert_equal ["order.paid", "ord_1", 3, 360], [event.type, event.data.id, event.data.installments, event.data.installment_interest_cents]
    end
    assert_raises(Perata::WebhookVerificationError) { Perata.verify_webhook(REFERENCE_SECRET, headers, ORDER_PAID, now: now) }
    usage = Perata.verify_webhook(NEW_SECRET, webhook_headers("msg_3", SIGNED_AT, "v1,Z3E2vTbczigiySfkzakxuZotPn9FlBY1KAET6hPEZoU="), USAGE_RECORDED, now: now)
    assert_instance_of Perata::IdentifiersWebhookEvent, usage
    assert_equal %w[msg_3 mer_1], [usage.id, usage.data["merchant_id"]]
    unknown = Perata.verify_webhook(NEW_SECRET, webhook_headers("msg_4", SIGNED_AT, "v1,Sa/yofA3h/58pFR+rIiWdIc8qXfcuqvyJSjxn4oJ1ZY="), PAYOUT_SENT, now: now)
    assert_instance_of Perata::UnknownWebhookEvent, unknown
    assert_equal ["payout.sent", { "payout_id" => "po_1", "amount_cents" => 5000 }], [unknown.type, unknown.data]
  end

  def test_the_real_http_sends_and_reads_through_net_http
    server = TCPServer.new("127.0.0.1", 0)
    thread = Thread.new { loop { answer(server.accept) } }
    base_url = "http://127.0.0.1:#{server.addr[1]}"
    product = Perata::Client.new("prk_test_key", base_url: base_url).products.create({ name: "Peráta" }, idempotency_key: "create-1")
    assert_equal ["Peráta", "create-1", "POST /api/v1/products application/json"], [product.name, product.description, product.created_at]
    detached = Perata::Client.new("prk_test_key", base_url: base_url).payment_methods.detach("pm 1/2")
    assert_equal "POST /api/v1/payment_methods/pm%201%2F2/detach -", detached.id
    refused = assert_raises(Perata::Error) { Perata::Client.new("prk_test_other", base_url: base_url).products.get("prod_1") }
    assert_equal [401, "invalid_credential", 3], [refused.status, refused.code, refused.retry_after]
  ensure
    thread&.kill
    server&.close
  end

  private

  # Answers one connection as the API would: what it was sent, wrapped in
  # data, or a 401 to another key.
  def answer(socket)
    request_line = socket.gets.to_s
    headers = {}
    while (line = socket.gets) && line != "\r\n"
      name, value = line.split(":", 2)
      headers[name.downcase] = value.strip
    end
    body = socket.read(headers["content-length"].to_i).to_s.force_encoding(Encoding::UTF_8)
    status, extra, payload = respond(request_line.split[0, 2].join(" "), headers, body)
    encoded = JSON.generate(payload).b
    socket.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n#{extra}Content-Length: #{encoded.bytesize}\r\nConnection: close\r\n\r\n")
    socket.write(encoded)
  ensure
    socket.close
  end

  def respond(request, headers, body)
    return [401, "Retry-After: 3\r\n", { "error" => "invalid_credential" }] if headers["authorization"] != "Bearer prk_test_key"

    name = body.empty? ? "" : JSON.parse(body)["name"]
    if request.end_with?("/detach")
      return [200, "", { "data" => { "id" => "#{request} #{headers["content-type"] || "-"}", "detached" => true } }]
    end

    [201, "", { "data" => { "id" => "prod_1", "name" => name, "description" => headers["idempotency-key"].to_s, "status" => "active",
                            "showcase_id" => "shw_1", "created_at" => "#{request} #{headers["content-type"]}" } }]
  end
end
