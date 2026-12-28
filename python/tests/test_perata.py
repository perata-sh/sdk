import json
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

from perata import (
    CheckoutClientPayment,
    IdentifiersWebhookEvent,
    OrderWebhookEvent,
    Perata,
    PerataError,
    RenewalChargeWebhookEvent,
    UnknownWebhookEvent,
    WebhookVerificationError,
    verify_webhook,
    verify_webhook_signature,
)

# The webhook vectors every SDK checks: Standard Webhooks' own example, and
# Peráta events signed under two secrets, as while one is rotated.
REFERENCE_SECRET = "whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw"
OLD_SECRET = "whsec_cGVyYXRhLXNkay1vbGQta2V5LTAxMjM0NTY3ODlhYmM="
NEW_SECRET = "whsec_cGVyYXRhLXNkay1uZXcta2V5LTAxMjM0NTY3ODlhYmM="
ORDER_PAID = b'{"id":"msg_2","type":"order.paid","timestamp":"2026-10-22T12:00:00Z","data":{"id":"ord_1","customer_id":"cus_1","product_id":"prod_1","price_id":"price_1","amount_cents":12000,"currency":"BRL","status":"succeeded","paid_at":"2026-10-22T12:00:00Z","order_status":"paid","refunded_amount_cents":0,"refund_id":null,"refund_amount_cents":null,"installments":3,"installment_interest_cents":360,"payment_method_discount_cents":0,"payment_method_discount_bp":0,"items":[],"metadata":{},"client_reference_id":"","showcase_id":"shw_1","subtotal_cents":12000,"discount_cents":0,"discount_id":null,"discount_code":null}}'
USAGE_RECORDED = b'{"id":"msg_3","type":"usage_event.recorded","timestamp":"2026-10-22T12:00:00Z","data":{"event_id":"ue_1","aggregate":"usage_event","aggregate_id":"ue_1","merchant_id":"mer_1","environment":"test"}}'
PAYOUT_SENT = b'{"id":"msg_4","type":"payout.sent","timestamp":"2026-10-22T12:00:00Z","data":{"payout_id":"po_1","amount_cents":5000}}'
ORDER_PAID_LIVE = b'{"id":"msg_5","type":"order.paid","timestamp":"2026-10-22T12:00:00Z","environment":"live","showcase_id":"shw_1","data":{"id":"ord_1","customer_id":"cus_1","product_id":"prod_1","price_id":"price_1","amount_cents":12000,"currency":"BRL","status":"succeeded","paid_at":"2026-10-22T12:00:00Z","order_status":"paid","refunded_amount_cents":0,"refund_id":null,"refund_amount_cents":null,"installments":3,"installment_interest_cents":360,"payment_method_discount_cents":0,"payment_method_discount_bp":0,"items":[],"metadata":{},"client_reference_id":"","showcase_id":"shw_1","subtotal_cents":12000,"discount_cents":0,"discount_id":null,"discount_code":null}}'
PAYOUT_SENT_TEST = b'{"id":"msg_6","type":"payout.sent","timestamp":"2026-10-22T12:00:00Z","environment":"test","data":{"payout_id":"po_1","amount_cents":5000}}'
SIGNED_AT = 1792670400


def webhook_headers(webhook_id, at, signature):
    return {"Webhook-Id": webhook_id, "webhook-timestamp": str(at), "webhook-signature": signature}


def product(identifier):
    return {"id": identifier, "name": "Curso", "description": "", "status": "active", "showcase_id": "shw_1", "created_at": "2026-10-17T00:00:00Z"}


class Recorder:
    def __init__(self, answer):
        self.answer = answer
        self.seen = []

    def __call__(self, method, url, headers, body, timeout):
        request = {"method": method, "url": urlparse(url), "headers": headers, "body": body}
        self.seen.append(request)
        status, payload, extra = self.answer(request)
        return status, extra, b"" if payload is None else json.dumps(payload).encode()


def client(answer):
    recorder = Recorder(answer)
    return Perata("prk_test_key", base_url="https://perata.test/", transport=recorder), recorder


class PerataTest(unittest.TestCase):
    def test_a_call_carries_the_key_and_unwraps_the_data(self):
        perata, recorder = client(lambda request: (200, {"data": product("prod_1")}, {}))
        got = perata.products.get("prod_1")
        self.assertEqual(got.id, "prod_1")
        self.assertEqual(got.status, "active")
        seen = recorder.seen[0]
        self.assertEqual(seen["method"], "GET")
        self.assertEqual(seen["url"].path, "/api/v1/products/prod_1")
        self.assertEqual(seen["headers"]["Authorization"], "Bearer prk_test_key")

    def test_a_write_sends_its_body_and_idempotency_key(self):
        perata, recorder = client(lambda request: (201, {"data": product("prod_1")}, {}))
        perata.products.create({"name": "Curso"}, idempotency_key="create-1")
        seen = recorder.seen[0]
        self.assertEqual(seen["method"], "POST")
        self.assertEqual(seen["headers"]["Idempotency-Key"], "create-1")
        self.assertEqual(json.loads(seen["body"]), {"name": "Curso"})

    def test_a_checkout_session_hands_back_the_client_secret_for_the_browser(self):
        def session(client_secret):
            return {
                "id": "pcl_1", "url": "https://perata.sh/pagamento/pcl_1", "product_id": "prod_1", "price_id": "price_1",
                "status": "active", "label": "", "notify_customer_email": True, "renewal_mode": "", "quantity": 1, "success_url": "https://loja.example/obrigado", "cancel_url": "",
                "expires_at": None, "created_at": "2026-11-16T12:00:00Z", "session_id": "cs_1", "client_secret": client_secret,
                "max_installments": 0, "installment_interest": None, "interest_free_installments": 0, "installment_monthly_rate_bp": 0, "min_installment_cents": 0, "pix_discount_bp": None, "boleto_discount_bp": None, "coupon_stacks_with_method_discount": None, "one_subscription_per_customer": False, "paid_at": None, "order_id": None, "client_secret_expires_at": "2026-11-16T12:30:00Z", "status_key": "sk_1",
                "amount_cents": None, "items": [], "metadata": {}, "client_reference_id": "",
                "discount_id": "", "showcase_id": "shw_1", "subscription_start_at": None,
            }

        answers = [(201, {"data": session("cs_secret_1")}, {}), (201, {"data": session("")}, {"Idempotent-Replayed": "true"})]
        perata, recorder = client(lambda request: answers[len(recorder.seen) - 1])
        params = {"product_id": "prod_1", "price_id": "price_1", "success_url": "https://loja.example/obrigado"}
        checkout = perata.checkouts.create(params, idempotency_key="pedido-1")
        self.assertEqual(checkout.client_secret, "cs_secret_1")
        self.assertEqual(checkout.session_id, "cs_1")
        self.assertEqual(checkout.status_key, "sk_1")
        self.assertEqual(checkout.client_secret_expires_at, "2026-11-16T12:30:00Z")
        self.assertEqual(checkout.url, "https://perata.sh/pagamento/pcl_1")
        self.assertIsNone(checkout.expires_at)
        seen = recorder.seen[0]
        self.assertEqual(seen["method"], "POST")
        self.assertEqual(seen["url"].path, "/api/v1/checkouts")
        self.assertEqual(seen["headers"]["Idempotency-Key"], "pedido-1")
        self.assertEqual(json.loads(seen["body"]), params)
        again = perata.checkouts.create(params, idempotency_key="pedido-1")
        self.assertEqual(again.client_secret, "")
        self.assertEqual(again.session_id, "cs_1")

    def test_a_model_that_may_be_null_decodes_both_ways(self):
        pix = {"copia_e_cola": "000201", "qr_code_svg": "<svg/>", "expires_at": None}
        payment = {"id": "pay_1", "method": "pix", "state": "pending", "unresolved": False, "card_brand": "", "card_kind": "", "installments": 1, "pix": pix, "boleto": None}
        got = CheckoutClientPayment.from_dict(payment)
        self.assertIsNone(got.boleto)
        self.assertEqual(got.pix.copia_e_cola, "000201")
        self.assertIsNone(got.pix.expires_at)

    def test_a_base_url_must_be_https_unless_it_is_loopback(self):
        for base_url in ["https://perata.sh", "http://localhost:8080", "http://LOCALHOST", "http://127.0.0.1:1", "http://127.255.0.3", "http://[::1]:8080"]:
            Perata("k", base_url=base_url)
        for base_url in ["http://perata.sh", "http://localhost.evil.test", "http://127.0.0.1.evil.test", "http://10.0.0.1", "ftp://localhost", "perata.sh", "", "http://[::2]"]:
            with self.assertRaisesRegex(ValueError, "must be https", msg=base_url):
                Perata("k", base_url=base_url)

    def test_a_discount_goes_through_create_get_list_and_delete(self):
        def discount(identifier):
            return json.loads("{\"id\":\"__ID__\",\"name\":\"Black\",\"code\":null,\"type\":\"percentage\",\"basis_points\":1000,\"amount_cents\":0,\"currency\":\"BRL\",\"duration\":\"once\",\"duration_in_months\":0,\"max_redemptions\":null,\"max_redemptions_per_customer\":null,\"redemptions_count\":0,\"starts_at\":\"2026-10-17T00:00:00Z\",\"ends_at\":null,\"status\":\"active\",\"product_ids\":[\"prod_1\"],\"created_at\":\"2026-10-17T00:00:00Z\",\"modified_at\":\"2026-10-17T00:00:00Z\"}".replace("__ID__", identifier))

        def answer(request):
            if request["method"] == "POST":
                return 201, {"data": discount("disc_1")}, {}
            if request["method"] == "DELETE":
                return 204, None, {}
            if request["url"].path == "/api/v1/discounts":
                page = parse_qs(request["url"].query)["page"][0]
                return 200, {"data": {"items": [discount(f"disc_{page}")], "pagination": {"total_count": 2, "max_page": 2}}}, {}
            return 200, {"data": discount("disc_1")}, {}

        perata, recorder = client(answer)
        created = perata.discounts.create({"name": "Black", "type": "percentage", "duration": "once", "basis_points": 1000})
        self.assertEqual((created.id, created.code, created.product_ids), ("disc_1", None, ["prod_1"]))
        self.assertEqual(perata.discounts.get("disc_1").name, "Black")
        self.assertEqual([each.id for each in perata.discounts.list_iter(limit=1)], ["disc_1", "disc_2"])
        self.assertIsNone(perata.discounts.delete("disc_1"))
        self.assertEqual(
            [(seen["method"], seen["url"].path) for seen in recorder.seen],
            [("POST", "/api/v1/discounts"), ("GET", "/api/v1/discounts/disc_1"), ("GET", "/api/v1/discounts"), ("GET", "/api/v1/discounts"), ("DELETE", "/api/v1/discounts/disc_1")],
        )
        self.assertEqual(json.loads(recorder.seen[0]["body"]), {"name": "Black", "type": "percentage", "duration": "once", "basis_points": 1000})

    def test_a_free_form_value_decodes_nested(self):
        state = {"id": "cus_1", "showcase_id": "shw_1", "name": "Ana", "email": "ana@example.com", "external_id": "", "status": "active", "created_at": "2026-10-17T00:00:00Z", "active_subscriptions": [], "granted_benefits": [{"id": "gr_1", "granted_at": "2026-10-17T00:00:00Z", "benefit_id": "ben_1", "benefit_type": "feature_flag", "benefit_metadata": {"flags": {"beta": True, "limits": {"seats": 5, "tiers": ["a", 2, None, 1.5]}}}, "properties": {"links": [{"url": "https://example.com", "expires": None}]}}]}
        perata, _ = client(lambda request: (200, {"data": state}, {}))
        grant = perata.customers.get_state("cus_1").granted_benefits[0]
        self.assertEqual(grant.benefit_metadata, {"flags": {"beta": True, "limits": {"seats": 5, "tiers": ["a", 2, None, 1.5]}}})
        self.assertEqual(grant.properties, {"links": [{"url": "https://example.com", "expires": None}]})

    def test_a_post_without_a_key_is_sent_with_its_own_a_get_with_none(self):
        perata, recorder = client(lambda request: (201, {"data": product("prod_1")}, {}))
        perata.products.create({"name": "Curso"})
        perata.products.create({"name": "Curso"})
        perata.products.create({"name": "Curso"}, idempotency_key="mine")
        perata.products.get("prod_1")
        keys = [seen["headers"].get("Idempotency-Key") for seen in recorder.seen]
        uuid = r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"
        self.assertRegex(keys[0], uuid)
        self.assertRegex(keys[1], uuid)
        self.assertNotEqual(keys[0], keys[1])
        self.assertEqual(keys[2:], ["mine", None])

    def test_iterating_walks_every_page(self):
        def answer(request):
            page = parse_qs(request["url"].query)["page"][0]
            return 200, {"data": {"items": [product(f"prod_{page}")], "pagination": {"total_count": 3, "max_page": 3}}}, {}

        perata, recorder = client(answer)
        self.assertEqual([item.id for item in perata.products.list_iter(limit=1)], ["prod_1", "prod_2", "prod_3"])
        self.assertEqual(parse_qs(recorder.seen[0]["url"].query)["limit"], ["1"])

    def test_a_metadata_filter_is_sent_as_one_pair_a_key_the_keys_sorted_and_escaped(self):
        empty = {"data": {"items": [], "pagination": {"total_count": 0, "max_page": 1}}}
        perata, recorder = client(lambda request: (200, empty, {}))
        metadata = {"pedido": "123", "camera id": "a/b"}
        perata.orders.list(client_reference_id="pedido-1", metadata=metadata)
        self.assertEqual(recorder.seen[0]["url"].query, "client_reference_id=pedido-1&metadata%5Bcamera+id%5D=a%2Fb&metadata%5Bpedido%5D=123")
        self.assertEqual(parse_qs(recorder.seen[0]["url"].query)["metadata[camera id]"], ["a/b"])
        self.assertEqual(list(perata.checkouts.list_iter(limit=1, metadata=metadata)), [])
        self.assertEqual(recorder.seen[1]["url"].query, "page=1&limit=1&metadata%5Bcamera+id%5D=a%2Fb&metadata%5Bpedido%5D=123")

    def test_customers_are_listed_by_email(self):
        perata, recorder = client(lambda request: (200, {"data": {"items": [], "pagination": {"total_count": 0, "max_page": 1}}}, {}))
        perata.customers.list(email="ana@example.com")
        self.assertEqual(recorder.seen[0]["url"].path, "/api/v1/customers")
        self.assertEqual(recorder.seen[0]["url"].query, "email=ana%40example.com")

    # A graduated price goes out with its tiers and without the fixed amount, and
    # a subscription reads back the quantity it bills and the order reference it
    # came from; amount_cents is the cycle's total for that quantity.
    def test_a_graduated_price_carries_its_tiers_and_a_subscription_its_quantity(self):
        tiers = [{"up_to": 1, "unit_amount_cents": 25000}, {"up_to": None, "unit_amount_cents": 15000}]
        price = {"id": "price_1", "product_id": "prod_1", "type": "recurring", "interval": "month", "interval_count": 1, "currency": "BRL", "status": "active", "amount_cents": 0, "pricing_model": "graduated", "unit_amount_cents": None, "unit_label": "câmera", "unit_label_plural": "câmeras", "tiers": tiers}
        subscription = {"id": "sub_1", "label": "", "notify_customer_email": True, "renewal_mode": "manual", "amount_cents": 55000, "cancel_at_period_end": False, "client_reference_id": "pedido-9", "currency": "BRL", "current_period_end": "2026-12-20T00:00:00Z", "current_period_start": "2026-11-20T00:00:00Z", "customer_id": "cus_1", "interval": "month", "metadata": {"camera": "c1"}, "price_id": "price_1", "product_id": "prod_1", "quantity": 3, "showcase_id": "shw_1", "status": "active", "suspended_at": None, "suspension_reason": None, "trial_end": None, "trial_start": None}
        perata, recorder = client(lambda request: (201, {"data": price}, {}) if request["method"] == "POST" else (200, {"data": subscription}, {}))
        created = perata.prices.create({"product_id": "prod_1", "type": "recurring", "interval": "month", "pricing_model": "graduated", "tiers": tiers, "unit_label": "câmera", "unit_label_plural": "câmeras"})
        self.assertEqual(recorder.seen[0]["url"].path, "/api/v1/prices")
        sent = json.loads(recorder.seen[0]["body"])
        self.assertEqual((sent["pricing_model"], sent["tiers"]), ("graduated", tiers))
        self.assertNotIn("amount_cents", sent)
        self.assertEqual((created.pricing_model, created.amount_cents, created.unit_amount_cents), ("graduated", 0, None))
        self.assertEqual([(tier.up_to, tier.unit_amount_cents) for tier in created.tiers], [(1, 25000), (None, 15000)])
        got = perata.subscriptions.get("sub_1")
        self.assertEqual(recorder.seen[1]["url"].path, "/api/v1/subscriptions/sub_1")
        self.assertEqual((got.quantity, got.amount_cents, got.client_reference_id), (3, 55000, "pedido-9"))

    # A checkout adds the buyer's remaining days to the first period, an extension
    # goes out alone (no price_id), and the sale reads back what it took: the
    # discount on the order and on the subscription, the change scheduled for the
    # next period.
    def test_a_first_period_extension_and_the_discounts_the_sale_reads_back(self):
        answers = {
            "POST /api/v1/checkouts": (201, '{"data":{"id":"pcl_1","showcase_id":"x","url":"x","product_id":"prod_1","price_id":"price_1","status":"active","label":"x","quantity":0,"amount_cents":null,"items":[],"metadata":{},"client_reference_id":"x","success_url":"x","cancel_url":"x","expires_at":null,"subscription_start_at":null,"discount_id":"disc_1","first_period_extra_days":30,"renewal_mode":"manual","notify_customer_email":false,"created_at":"2026-11-20T12:00:00Z","session_id":"cs_1","client_secret":"cs_secret_1","max_installments":0,"installment_interest":null,"interest_free_installments":0,"installment_monthly_rate_bp":0,"min_installment_cents":0,"pix_discount_bp":null,"boleto_discount_bp":null,"coupon_stacks_with_method_discount":null,"one_subscription_per_customer":false,"paid_at":null,"order_id":null,"client_secret_expires_at":"2026-11-20T12:00:00Z","status_key":"x"}}'),
            "PATCH /api/v1/subscriptions/sub_1": (200, '{"data":{"id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","status":"active","amount_cents":0,"quantity":0,"currency":"BRL","interval":"x","current_period_start":"2026-11-20T12:00:00Z","current_period_end":"2026-11-20T12:00:00Z","cancel_at_period_end":false,"pending_update":{"price_id":"price_2","quantity":5,"amount_cents":90000,"effective_at":"2026-12-20T03:00:00Z"},"suspended_at":null,"suspension_reason":null,"trial_start":null,"trial_end":null,"metadata":{},"client_reference_id":"x","discount_id":"disc_1","discount_ends_at":"2027-03-01T03:00:00Z","first_period_extra_days":30,"renewal_mode":"manual","label":"x","notify_customer_email":false}}'),
            "GET /api/v1/subscriptions/sub_2": (200, '{"data":{"id":"sub_2","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","status":"active","amount_cents":0,"quantity":0,"currency":"BRL","interval":"x","current_period_start":"2026-11-20T12:00:00Z","current_period_end":"2026-11-20T12:00:00Z","cancel_at_period_end":false,"pending_update":null,"suspended_at":null,"suspension_reason":null,"trial_start":null,"trial_end":null,"metadata":{},"client_reference_id":"x","discount_id":null,"discount_ends_at":null,"first_period_extra_days":null,"renewal_mode":"manual","label":"x","notify_customer_email":false}}'),
            "GET /api/v1/orders/ord_1": (200, '{"data":{"id":"ord_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","amount_cents":9000,"currency":"BRL","status":"open","paid_at":null,"order_status":null,"refunded_amount_cents":0,"installments":0,"installment_interest_cents":0,"payment_method_discount_cents":0,"payment_method_discount_bp":0,"items":[],"metadata":{},"client_reference_id":"x","subscription_id":null,"cycle_sequence":null,"period_start":null,"period_end":null,"discount_id":"disc_1","discount_code":"BEMVINDO","subtotal_cents":10000,"discount_cents":1000}}'),
            "GET /api/v1/prices/price_1": (200, '{"data":{"id":"price_1","product_id":"prod_1","currency":"BRL","amount_cents":9000,"type":"one_time","interval":"none","interval_count":0,"pricing_model":"fixed","unit_amount_cents":null,"tiers":[],"unit_label":"x","unit_label_plural":"x","minimum_units":null,"maximum_units":null,"status":"archived"}}'),
        }
        def answer(request):
            status, body = answers[request["method"] + " " + request["url"].path]
            return status, json.loads(body), {}
        perata, recorder = client(answer)
        checkout = perata.checkouts.create({"product_id": "prod_1", "price_id": "price_1", "first_period_extra_days": 30})
        self.assertEqual(json.loads(recorder.seen[0]["body"])["first_period_extra_days"], 30)
        self.assertEqual((checkout.first_period_extra_days, checkout.discount_id), (30, "disc_1"))
        subscription = perata.subscriptions.update("sub_1", {"extend_current_period_days": 15})
        sent = json.loads(recorder.seen[1]["body"])
        self.assertEqual((recorder.seen[1]["method"], sent["extend_current_period_days"]), ("PATCH", 15))
        self.assertNotIn("price_id", sent)
        self.assertEqual((subscription.first_period_extra_days, subscription.discount_id, subscription.discount_ends_at), (30, "disc_1", "2027-03-01T03:00:00Z"))
        pending = subscription.pending_update
        assert pending is not None
        self.assertEqual((pending.price_id, pending.quantity, pending.amount_cents, pending.effective_at), ("price_2", 5, 90000, "2026-12-20T03:00:00Z"))
        none = perata.subscriptions.get("sub_2")
        self.assertEqual((none.pending_update, none.first_period_extra_days, none.discount_id), (None, None, None))
        order = perata.orders.get("ord_1")
        self.assertEqual((order.subtotal_cents, order.discount_cents, order.discount_id, order.discount_code), (10000, 1000, "disc_1", "BEMVINDO"))
        price = perata.prices.get("price_1")
        self.assertEqual((recorder.seen[4]["url"].path, price.status), ("/api/v1/prices/price_1", "archived"))

    # The payment reads back its fee, its net, its split and the payout that pays it.
    def test_a_payment_reads_back_its_fee_its_split_and_its_payout(self):
        perata, _ = client(lambda request: (200, json.loads('{"data":{"id":"pay_1","showcase_id":"x","checkout_id":"x","customer_id":"x","method":"card","state":"unknown","amount_cents":0,"captured_cents":0,"refunded_cents":0,"currency":"BRL","created_at":"2026-11-20T12:00:00Z","metadata":{},"client_reference_id":"x","installments":0,"installment_amount_cents":0,"installment_interest_cents":0,"payment_method_discount_cents":0,"payment_method_discount_bp":0,"subscription_id":null,"cycle_sequence":null,"period_start":null,"period_end":null,"fee_cents":450,"net_cents":8550,"expected_payout_on":"2026-12-21","payout_deposited_on":null,"payout_id":null,"split":[{"recipient_id":"shw_2","amount_cents":9000,"fee_cents":450,"net_cents":8550}]}}'), {}))
        payment = perata.payments.get("pay_1")
        self.assertEqual((payment.fee_cents, payment.net_cents, payment.expected_payout_on, payment.payout_id, payment.payout_deposited_on), (450, 8550, "2026-12-21", None, None))
        self.assertEqual([(each.recipient_id, each.amount_cents, each.fee_cents, each.net_cents) for each in payment.split], [("shw_2", 9000, 450, 8550)])

    # The balance carries its period, the payouts are filtered and walked page by
    # page, and a payout reads back its lines: a fee has no payment.
    def test_the_balance_and_the_payouts_read_back_what_will_be_deposited(self):
        def answer(request):
            path = request["url"].path
            if path == "/api/v1/balance":
                return 200, json.loads('{"data":{"total_to_receive_cents":100000,"released_cents":10000,"held_cents":5000,"scheduled_cents":60000,"later_cents":25000,"deposited_cents":42000,"period_from":"2026-11-01","period_to":"2026-11-20","currency":"BRL"}}'), {}
            if path == "/api/v1/payouts/po_20261120":
                return 200, json.loads('{"data":{"id":"po_20261120","status":"deposited","expected_on":"2026-11-20","deposited_on":"2026-11-20","amount_cents":10000,"fee_cents":450,"net_cents":9550,"currency":"BRL","item_count":2,"items":[{"kind":"sale","payment_id":"pay_1","installment":1,"status":"deposited","amount_cents":10000,"fee_cents":300,"net_cents":9700},{"kind":"fee","payment_id":null,"installment":0,"status":"deposited","amount_cents":0,"fee_cents":150,"net_cents":-150}]}}'), {}
            if "page=2" in request["url"].query:
                return 200, json.loads('{"data":{"items":[{"id":"po_20261119","status":"released","expected_on":"2026-11-19","deposited_on":null,"amount_cents":5000,"fee_cents":200,"net_cents":4800,"currency":"BRL","item_count":2}],"pagination":{"total_count":2,"max_page":2}}}'), {}
            return 200, json.loads('{"data":{"items":[{"id":"po_20261120","status":"deposited","expected_on":"2026-11-20","deposited_on":"2026-11-20","amount_cents":10000,"fee_cents":450,"net_cents":9550,"currency":"BRL","item_count":2}],"pagination":{"total_count":2,"max_page":2}}}'), {}
        perata, recorder = client(answer)
        balance = perata.balance.get(date_from="2026-11-01", date_to="2026-11-20")
        self.assertEqual(recorder.seen[0]["url"].query, "date_from=2026-11-01&date_to=2026-11-20")
        self.assertEqual((balance.total_to_receive_cents, balance.deposited_cents, balance.period_from, balance.period_to, balance.currency), (100000, 42000, "2026-11-01", "2026-11-20", "BRL"))
        self.assertEqual(balance.released_cents + balance.held_cents + balance.scheduled_cents + balance.later_cents, balance.total_to_receive_cents)
        walked = []
        for payout in perata.payouts.list_iter(status="deposited", date_from="2026-11-01", sorting="-date", limit=1):
            walked.append(f"{payout.id}:{payout.status}")
            self.assertEqual(payout.net_cents, payout.amount_cents - payout.fee_cents)
            self.assertEqual(payout.status == "deposited", payout.deposited_on is not None)
        self.assertEqual(walked, ["po_20261120:deposited", "po_20261119:released"])
        self.assertEqual(recorder.seen[1]["url"].query, "page=1&limit=1&status=deposited&date_from=2026-11-01&sorting=-date")
        payout = perata.payouts.get("po_20261120")
        self.assertEqual((payout.net_cents, len(payout.items)), (9550, 2))
        sale, fee = payout.items
        self.assertEqual((sale.kind, sale.payment_id, sale.installment, sale.net_cents), ("sale", "pay_1", 1, 9700))
        self.assertEqual((fee.kind, fee.payment_id, fee.net_cents), ("fee", None, -150))

    # A checkout says how its subscription renews, the subscription reads back the
    # mode it resolved to, its label and whether the buyer is written to, an update
    # changes them, and the open renewal charge is read by its own route; without
    # one the API answers 404 no_open_charge.
    def test_the_renewal_mode_the_label_and_the_open_charge(self):
        answers = {
            "POST /api/v1/checkouts": (201, '{"data":{"id":"pcl_1","showcase_id":"x","url":"x","product_id":"prod_1","price_id":"price_1","status":"active","label":"Olho de Águia · Ana","quantity":0,"amount_cents":null,"items":[],"metadata":{},"client_reference_id":"x","success_url":"x","cancel_url":"x","expires_at":null,"subscription_start_at":null,"discount_id":"x","first_period_extra_days":null,"renewal_mode":"automatic","notify_customer_email":false,"created_at":"2026-11-20T12:00:00Z","session_id":"cs_1","client_secret":"cs_secret_1","max_installments":0,"installment_interest":null,"interest_free_installments":0,"installment_monthly_rate_bp":0,"min_installment_cents":0,"pix_discount_bp":null,"boleto_discount_bp":null,"coupon_stacks_with_method_discount":null,"one_subscription_per_customer":false,"paid_at":null,"order_id":null,"client_secret_expires_at":"2026-11-20T12:00:00Z","status_key":"x"}}'),
            "PATCH /api/v1/subscriptions/sub_1": (200, '{"data":{"id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","status":"active","amount_cents":0,"quantity":0,"currency":"BRL","interval":"x","current_period_start":"2026-11-20T12:00:00Z","current_period_end":"2026-11-20T12:00:00Z","cancel_at_period_end":false,"pending_update":null,"suspended_at":null,"suspension_reason":null,"trial_start":null,"trial_end":null,"metadata":{},"client_reference_id":"x","discount_id":null,"discount_ends_at":null,"first_period_extra_days":null,"renewal_mode":"pix_automatic","label":"Olho de Águia · Ana","notify_customer_email":false}}'),
            "GET /api/v1/subscriptions/sub_1/open-charge": (200, '{"data":{"id":"rc_1","subscription_id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","cycle_sequence":2,"amount_cents":9000,"currency":"BRL","label":"Olho de Águia · Ana","renewal_mode":"manual","period_start":"2026-11-20T12:00:00Z","period_end":"2026-11-20T12:00:00Z","due_at":"2026-12-20T03:00:00Z","expires_at":"2026-12-27T03:00:00Z","payment_url":"https://perata.sh/pagar/rc_1","metadata":{},"client_reference_id":"x","reminder":null,"days_until_due":null,"notify_customer_email":true}}'),
        }
        def answer(request):
            route = request["method"] + " " + request["url"].path
            if route in answers:
                status, body = answers[route]
                return status, json.loads(body), {}
            return 404, {"error": "no_open_charge", "message": "A assinatura não tem cobrança de renovação em aberto."}, {}
        perata, recorder = client(answer)
        label = "Olho de Águia · Ana"
        checkout = perata.checkouts.create({"product_id": "prod_1", "price_id": "price_1", "renewal_mode": "automatic", "notify_customer_email": False, "label": label})
        sent = json.loads(recorder.seen[0]["body"])
        self.assertEqual((sent["renewal_mode"], sent["notify_customer_email"], sent["label"]), ("automatic", False, label))
        self.assertEqual((checkout.renewal_mode, checkout.notify_customer_email, checkout.label), ("automatic", False, label))
        subscription = perata.subscriptions.update("sub_1", {"renewal_mode": "manual", "notify_customer_email": True, "label": label})
        sent = json.loads(recorder.seen[1]["body"])
        self.assertEqual((sent["renewal_mode"], sent["notify_customer_email"], sent["label"]), ("manual", True, label))
        self.assertEqual((subscription.renewal_mode, subscription.label, subscription.notify_customer_email), ("pix_automatic", label, False))
        charge = perata.subscriptions.get_open_charge("sub_1")
        self.assertEqual(recorder.seen[2]["url"].path, "/api/v1/subscriptions/sub_1/open-charge")
        self.assertEqual((charge.id, charge.subscription_id, charge.amount_cents, charge.renewal_mode), ("rc_1", "sub_1", 9000, "manual"))
        self.assertEqual((charge.payment_url, charge.due_at, charge.expires_at, charge.reminder, charge.days_until_due, charge.notify_customer_email), ("https://perata.sh/pagar/rc_1", "2026-12-20T03:00:00Z", "2026-12-27T03:00:00Z", None, None, True))
        with self.assertRaises(PerataError) as refused:
            perata.subscriptions.get_open_charge("sub_2")
        self.assertEqual((refused.exception.status, refused.exception.code), (404, "no_open_charge"))

    # The next cycle is paid before its due date: a POST with the discount opens its
    # charge, and a next cycle already paid is a 409 next_cycle_already_paid.
    def test_the_early_renewal(self):
        def answer(request):
            if request["method"] + " " + request["url"].path == "POST /api/v1/subscriptions/sub_1/renew-early":
                return 200, json.loads('{"data":{"id":"rc_2","subscription_id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","cycle_sequence":3,"amount_cents":8100,"currency":"BRL","label":"Olho de Águia · Ana","renewal_mode":"manual","period_start":"2026-12-20T03:00:00Z","period_end":"2027-01-20T03:00:00Z","due_at":"2026-12-20T03:00:00Z","expires_at":"2026-12-20T03:00:00Z","payment_url":"https://perata.sh/pagamento/pcl_2","metadata":{},"client_reference_id":"x","reminder":null,"days_until_due":null,"notify_customer_email":true}}'), {}
            return 409, {"error": "next_cycle_already_paid", "message": "O próximo ciclo já está pago."}, {}
        perata, recorder = client(answer)
        charge = perata.subscriptions.renew_early("sub_1", {"discount_id": "disc_1"})
        self.assertEqual((recorder.seen[0]["method"], recorder.seen[0]["url"].path), ("POST", "/api/v1/subscriptions/sub_1/renew-early"))
        self.assertEqual(json.loads(recorder.seen[0]["body"]), {"discount_id": "disc_1"})
        self.assertEqual((charge.payment_url, charge.cycle_sequence, charge.expires_at), ("https://perata.sh/pagamento/pcl_2", 3, "2026-12-20T03:00:00Z"))
        with self.assertRaises(PerataError) as refused:
            perata.subscriptions.renew_early("sub_2", {})
        self.assertEqual((refused.exception.status, refused.exception.code), (409, "next_cycle_already_paid"))

    # The renewal events carry the charge: due, and the reminder with its days.
    def test_the_renewal_events_carry_the_charge(self):
        now = SIGNED_AT + 120
        due = verify_webhook(NEW_SECRET, webhook_headers("msg_7", SIGNED_AT, "v1,BKbvaeGeiiLKhXAhfIIqaaxztbvGy5+Lj3u3m+Zec9w="), '{"id":"msg_7","type":"subscription.renewal_due","timestamp":"2026-10-22T12:00:00Z","data":{"id":"rc_1","subscription_id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","cycle_sequence":2,"amount_cents":9000,"currency":"BRL","label":"Olho de Águia · Ana","renewal_mode":"manual","period_start":"2026-11-20T12:00:00Z","period_end":"2026-11-20T12:00:00Z","due_at":"2026-12-20T03:00:00Z","expires_at":"2026-12-27T03:00:00Z","payment_url":"https://perata.sh/pagar/rc_1","metadata":{},"client_reference_id":"x","notify_customer_email":true,"reminder":null,"days_until_due":null}}', now=now)
        self.assertIsInstance(due, RenewalChargeWebhookEvent)
        assert isinstance(due, RenewalChargeWebhookEvent)
        self.assertEqual((due.type, due.data.id, due.data.payment_url, due.data.reminder), ("subscription.renewal_due", "rc_1", "https://perata.sh/pagar/rc_1", None))
        reminder = verify_webhook(NEW_SECRET, webhook_headers("msg_8", SIGNED_AT, "v1,D1dd09VwdIBIDIq3Tp/yC+mhhlORnZyN/P/KU4sxX2Q="), '{"id":"msg_8","type":"subscription.renewal_reminder","timestamp":"2026-10-22T12:00:00Z","environment":"live","showcase_id":"shw_1","data":{"id":"rc_1","subscription_id":"sub_1","showcase_id":"x","customer_id":"x","product_id":"x","price_id":"x","cycle_sequence":2,"amount_cents":9000,"currency":"BRL","label":"Olho de Águia · Ana","renewal_mode":"manual","period_start":"2026-11-20T12:00:00Z","period_end":"2026-11-20T12:00:00Z","due_at":"2026-12-20T03:00:00Z","expires_at":"2026-12-27T03:00:00Z","payment_url":"https://perata.sh/pagar/rc_1","metadata":{},"client_reference_id":"x","notify_customer_email":true,"reminder":"before_due","days_until_due":3}}', now=now)
        assert isinstance(reminder, RenewalChargeWebhookEvent)
        self.assertEqual((reminder.type, reminder.environment, reminder.data.reminder, reminder.data.days_until_due), ("subscription.renewal_reminder", "live", "before_due", 3))


    def test_usage_ingestion_carries_the_source_credential_and_its_events(self):
        recorder = Recorder(lambda request: (200, {"data": {"created": 1, "replayed": 0}}, {}))
        usage = Perata("pus_live_source", base_url="https://perata.test/", transport=recorder)
        receipt = usage.usage.ingest({"events": [{
            "customer_id": "cus_1", "external_event_id": "req-1", "input_tokens": "1200", "output_tokens": "300", "cached_tokens": "0",
            "occurred_at": "2026-11-13T12:00:00Z", "_cost": {"amount": "1.250000", "currency": "brl"},
        }]})
        self.assertEqual((receipt.created, receipt.replayed), (1, 0))
        seen = recorder.seen[0]
        self.assertEqual(seen["method"], "POST")
        self.assertEqual(seen["url"].path, "/api/v1/usage/token-events")
        self.assertEqual(seen["headers"]["Authorization"], "Bearer pus_live_source")
        sent = json.loads(seen["body"])
        self.assertEqual(len(sent["events"]), 1)
        self.assertEqual(sent["events"][0]["_cost"], {"amount": "1.250000", "currency": "brl"})
        self.assertNotIn("_llm", sent["events"][0])
        self.assertNotIn("parent_id", sent["events"][0])

    def test_usage_ingestion_errors_are_the_flat_error_document(self):
        event = {"customer_id": "cus_1", "external_event_id": "req-1", "input_tokens": "1", "output_tokens": "0", "cached_tokens": "0", "occurred_at": "2026-11-13T12:00:00Z"}
        cases = [
            (401, {"error": "invalid_credential"}, "invalid_credential", 0, ""),
            (409, {"error": "conflict", "record": 2, "message": "conflict"}, "conflict", 2, "conflict"),
            (422, {"error": "invalid_request", "record": 3, "message": "validation failed: customer_id", "fields": {"customer_id": ["unknown"]}}, "invalid_request", 3, "validation failed: customer_id"),
            (400, {"error": "invalid_request", "message": "malformed JSON"}, "invalid_request", 0, "malformed JSON"),
            (415, {"error": "unsupported_media_type"}, "unsupported_media_type", 0, ""),
            (500, {"error": "unavailable"}, "unavailable", 0, ""),
        ]
        for status, body, code, record, message in cases:
            perata, _ = client(lambda request, status=status, body=body: (status, body, {}))
            with self.assertRaises(PerataError) as refused:
                perata.usage.ingest({"events": [event]})
            error = refused.exception
            self.assertEqual((error.status, error.code, error.record, error.message), (status, code, record, message))
            if status == 422:
                self.assertEqual(error.fields, {"customer_id": ["unknown"]})

    def test_an_error_wrapped_in_data_by_an_older_server_is_still_read(self):
        event = {"customer_id": "cus_1", "external_event_id": "req-1", "input_tokens": "1", "output_tokens": "0", "cached_tokens": "0", "occurred_at": "2026-11-13T12:00:00Z"}
        perata, _ = client(lambda request: (409, {"data": {"error": "event_conflict", "record": 2, "message": "conflict"}}, {}))
        with self.assertRaises(PerataError) as refused:
            perata.usage.ingest({"events": [event]})
        error = refused.exception
        self.assertEqual((error.status, error.code, error.record, error.message), (409, "event_conflict", 2, "conflict"))

    def test_a_refusal_is_a_typed_error(self):
        def answer(request):
            if request["url"].path == "/api/v1/customers":
                return 422, {"error": "invalid_request", "fields": {"email": ["send an e-mail"]}}, {}
            return 429, None, {"retry-after": "7"}

        perata, _ = client(answer)
        with self.assertRaises(PerataError) as refused:
            perata.customers.create({"name": "x", "email": "x"})
        self.assertEqual((refused.exception.status, refused.exception.code), (422, "invalid_request"))
        self.assertEqual(refused.exception.fields["email"], ["send an e-mail"])
        with self.assertRaises(PerataError) as limited:
            perata.products.list()
        self.assertEqual((limited.exception.status, limited.exception.retry_after), (429, 7))

    def test_a_redirect_is_refused_and_the_key_never_follows_it(self):
        elsewhere = []

        class Other(BaseHTTPRequestHandler):
            def do_GET(self):
                elsewhere.append(self.headers.get("Authorization"))
                self.send_response(200)
                self.end_headers()

            def log_message(self, *args):
                pass

        other = HTTPServer(("127.0.0.1", 0), Other)

        class First(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(302)
                self.send_header("Location", f"http://127.0.0.1:{other.server_port}/steal")
                self.end_headers()

            def log_message(self, *args):
                pass

        first = HTTPServer(("127.0.0.1", 0), First)
        for server in (first, other):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            perata = Perata("prk_test_key", base_url=f"http://127.0.0.1:{first.server_port}")
            with self.assertRaises(PerataError) as refused:
                perata.products.get("prod_1")
            self.assertEqual((refused.exception.status, refused.exception.code), (302, "redirect_refused"))
            self.assertEqual(elsewhere, [])
        finally:
            for server in (first, other):
                server.shutdown()
                server.server_close()

    def test_the_standard_webhooks_vector_verifies(self):
        body = b'{"test": 2432232314}'
        headers = webhook_headers("msg_p5jXN8AQM9LWM0D4loKWxJek", 1614265330, "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=")
        verify_webhook_signature(REFERENCE_SECRET, headers, body, now=1614265330)
        for secret, payload, now in [
            (REFERENCE_SECRET, body + b" ", 1614265330),
            (REFERENCE_SECRET, body, 1614265330 + 301),
            (NEW_SECRET, body, 1614265330),
        ]:
            with self.assertRaises(WebhookVerificationError):
                verify_webhook_signature(secret, headers, payload, now=now)

    def test_a_timestamp_that_is_not_plain_digits_is_refused(self):
        body = b'{"test": 2432232314}'
        for stamp, signature in [("+1614265330", "JQsSpSSK1m9NI2FueDRZN3FL/jU9336idQcq6VmF+c8="), ("²", "PEggIsKE32VQ8J4ZIk9apRhPy7w+a20bxGpjk1K4/HY="), ("", "x"), ("1_6", "x")]:
            headers = {"Webhook-Id": "msg_p5jXN8AQM9LWM0D4loKWxJek", "webhook-timestamp": stamp, "webhook-signature": "v1," + signature}
            with self.assertRaises(WebhookVerificationError, msg=stamp):
                verify_webhook_signature(REFERENCE_SECRET, headers, body, now=1614265330)

    def test_a_webhook_carries_the_environment_it_happened_in(self):
        now = SIGNED_AT + 120
        older = [("msg_2", "v1,F6yjAk5yoz2jK2Q70MVlMG2eFKNVM17nIhiWKfmjCzc= v1,npiewgDGHvzxB3L7ys4KBiP2hooWdiMkdW2tPNyOv/8=", ORDER_PAID), ("msg_3", "v1,Z3E2vTbczigiySfkzakxuZotPn9FlBY1KAET6hPEZoU=", USAGE_RECORDED), ("msg_4", "v1,Sa/yofA3h/58pFR+rIiWdIc8qXfcuqvyJSjxn4oJ1ZY=", PAYOUT_SENT)]
        for webhook_id, signature, body in older:
            self.assertEqual(verify_webhook(NEW_SECRET, webhook_headers(webhook_id, SIGNED_AT, signature), body, now=now).environment, "", webhook_id)
            self.assertEqual(verify_webhook(NEW_SECRET, webhook_headers(webhook_id, SIGNED_AT, signature), body, now=now).showcase_id, "", webhook_id)
        order = verify_webhook(NEW_SECRET, webhook_headers("msg_5", SIGNED_AT, "v1,uz6PnD5ymh2ny+f3isuMCyoYJ/B1du6G21/9CW1HB7I="), ORDER_PAID_LIVE, now=now)
        self.assertIsInstance(order, OrderWebhookEvent)
        self.assertEqual(order.environment, "live")
        self.assertEqual(order.showcase_id, "shw_1")
        self.assertEqual(order.data.showcase_id, "shw_1")
        unknown = verify_webhook(NEW_SECRET, webhook_headers("msg_6", SIGNED_AT, "v1,6He63m1rUlB789sgtRAHqex4wyKkzAwdHt6uRsp8YQM="), PAYOUT_SENT_TEST, now=now)
        self.assertIsInstance(unknown, UnknownWebhookEvent)
        self.assertEqual(unknown.environment, "test")
        self.assertEqual(unknown.showcase_id, "")

    def test_a_webhook_answers_its_typed_event(self):
        now = SIGNED_AT + 120
        headers = webhook_headers("msg_2", SIGNED_AT, "v1,F6yjAk5yoz2jK2Q70MVlMG2eFKNVM17nIhiWKfmjCzc= v1,npiewgDGHvzxB3L7ys4KBiP2hooWdiMkdW2tPNyOv/8=")
        for secret in (NEW_SECRET, OLD_SECRET):
            event = verify_webhook(secret, headers, ORDER_PAID, now=now)
            self.assertIsInstance(event, OrderWebhookEvent)
            assert isinstance(event, OrderWebhookEvent)
            self.assertEqual((event.type, event.data.id, event.data.installments, event.data.installment_interest_cents), ("order.paid", "ord_1", 3, 360))
        with self.assertRaises(WebhookVerificationError):
            verify_webhook(REFERENCE_SECRET, headers, ORDER_PAID, now=now)
        usage = verify_webhook(NEW_SECRET, webhook_headers("msg_3", SIGNED_AT, "v1,Z3E2vTbczigiySfkzakxuZotPn9FlBY1KAET6hPEZoU="), USAGE_RECORDED, now=now)
        self.assertIsInstance(usage, IdentifiersWebhookEvent)
        self.assertEqual((usage.id, usage.data["merchant_id"]), ("msg_3", "mer_1"))
        unknown = verify_webhook(NEW_SECRET, webhook_headers("msg_4", SIGNED_AT, "v1,Sa/yofA3h/58pFR+rIiWdIc8qXfcuqvyJSjxn4oJ1ZY="), PAYOUT_SENT.decode(), now=now)
        self.assertIsInstance(unknown, UnknownWebhookEvent)
        self.assertEqual((unknown.type, unknown.data), ("payout.sent", {"payout_id": "po_1", "amount_cents": 5000}))


if __name__ == "__main__":
    unittest.main()
