package com.shopsphere.order;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.springframework.test.web.client.match.MockRestRequestMatchers.content;
import static org.springframework.test.web.client.match.MockRestRequestMatchers.method;
import static org.springframework.test.web.client.match.MockRestRequestMatchers.requestTo;
import static org.springframework.test.web.client.response.MockRestResponseCreators.withServerError;
import static org.springframework.test.web.client.response.MockRestResponseCreators.withStatus;
import static org.springframework.test.web.client.response.MockRestResponseCreators.withSuccess;

import java.util.ArrayList;
import java.util.List;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.http.HttpMethod;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.test.web.client.MockRestServiceServer;
import org.springframework.test.web.client.ResponseActions;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestClientResponseException;

import io.micrometer.core.instrument.simple.SimpleMeterRegistry;

/**
 * The checkout against stand-ins for the five services it calls. The stand-ins
 * expect the calls in this order and fail the test on any call they were not
 * told about, so "nothing was charged" is checked by not expecting a charge.
 * All calls of a test are announced before its first request (the stand-in
 * accepts no new ones after that).
 */
class CheckoutTest {

    /** Remembers the ids of the orders it was asked to store; can be told to fail. */
    static class RecordingStore extends MemoryOrderStore {
        final List<String> created = new ArrayList<>();
        boolean refuseCreate;
        boolean refuseStatus;

        @Override
        public synchronized boolean create(OrderService.Order order, String idempotencyKey) {
            if (refuseCreate) {
                throw new OrderStoreException("could not store order " + order.orderId(), null);
            }
            created.add(order.orderId());
            return super.create(order, idempotencyKey);
        }

        @Override
        public synchronized void setStatus(String orderId, String status) {
            if (refuseStatus) {
                throw new OrderStoreException("could not record order " + orderId + " as " + status, null);
            }
            super.setStatus(orderId, status);
        }
    }

    private final RecordingStore store = new RecordingStore();
    private MockRestServiceServer services;
    private OrderService checkout;

    @BeforeEach
    void setUp() {
        RestClient.Builder builder = RestClient.builder();
        services = MockRestServiceServer.bindTo(builder).build();
        checkout = new OrderService(builder.build(), new EventPublisher("", "order-events", new SimpleMeterRegistry()), new SimpleMeterRegistry(), store);
        checkout.cartUrl = "http://cart";
        checkout.catalogUrl = "http://catalog";
        checkout.inventoryUrl = "http://inventory";
        checkout.shippingUrl = "http://shipping";
        checkout.paymentUrl = "http://payment";
    }

    /** The steps that only read: two of sku-1 at 10.00 plus 4.99 shipping = 24.99. */
    private void cartPricesAndQuote() {
        services.expect(requestTo("http://cart/api/cart/u1")).andExpect(method(HttpMethod.GET))
                .andRespond(withSuccess("{\"userId\":\"u1\",\"items\":[{\"productId\":\"sku-1\",\"quantity\":2}]}", MediaType.APPLICATION_JSON));
        services.expect(requestTo("http://catalog/api/products/sku-1")).andExpect(method(HttpMethod.GET))
                .andRespond(withSuccess("{\"id\":\"sku-1\",\"priceCents\":1000}", MediaType.APPLICATION_JSON));
        services.expect(requestTo("http://shipping/api/shipping/quote")).andExpect(method(HttpMethod.POST))
                .andRespond(withSuccess("{\"costCents\":499}", MediaType.APPLICATION_JSON));
    }

    private void stockReserved() {
        services.expect(requestTo("http://inventory/api/inventory/reserve")).andExpect(method(HttpMethod.POST))
                .andRespond(withSuccess());
    }

    private ResponseActions expectCharge(String token) {
        return services.expect(requestTo("http://payment/api/payments/charge")).andExpect(method(HttpMethod.POST))
                .andExpect(request -> {
                    var id = store.created.getFirst();
                    assertThat(request.getHeaders().get("Idempotency-Key")).containsExactly(id);
                    content().json("""
                            {"orderId":"%s","amountCents":2499,"currency":"EUR","cardToken":"%s"}
                            """.formatted(id, token)).match(request);
                });
    }

    private void charge(String outcome) {
        expectCharge("declined".equals(outcome) ? "tok_decline" : "tok_visa")
                .andRespond(request -> withSuccess("""
                        {"status":"%s","orderId":"%s"}
                        """.formatted(outcome, store.created.getFirst()), MediaType.APPLICATION_JSON).createResponse(request));
    }

    private void cartEmptied() {
        services.expect(requestTo("http://cart/api/cart/u1")).andExpect(method(HttpMethod.DELETE))
                .andRespond(withSuccess());
    }

    @Test
    void aPaidOrderIsStoredAndCanBeReadBack() {
        cartPricesAndQuote();
        stockReserved();
        charge("approved");
        cartEmptied();

        var order = checkout.placeOrder("u1", "PL", "tok_visa", null);

        services.verify();
        assertThat(order.status()).isEqualTo("paid");
        assertThat(order.totalCents()).isEqualTo(2499);
        assertThat(checkout.find(order.orderId())).isEqualTo(order);
    }

    @Test
    void aDeclinedCardIsStoredAsDeclinedAndTheCartIsKept() {
        cartPricesAndQuote();
        stockReserved();
        charge("declined");

        var order = checkout.placeOrder("u1", "PL", "tok_decline", null);

        services.verify();
        assertThat(order.status()).isEqualTo("payment_declined");
        assertThat(store.find(order.orderId()).status()).isEqualTo("payment_declined");
    }

    @Test
    void theSameIdempotencyKeyIsChargedOnce() {
        cartPricesAndQuote();
        stockReserved();
        charge("approved");
        cartEmptied();

        var first = checkout.placeOrder("u1", "PL", "tok_visa", "key-1");
        var again = checkout.placeOrder("u1", "PL", "tok_visa", "key-1"); // no service is called for this one

        services.verify();
        assertThat(again).isEqualTo(first);
        assertThat(store.created).hasSize(1);
    }

    @Test
    void outOfStockFailsTheOrderWithoutACharge() {
        cartPricesAndQuote();
        services.expect(requestTo("http://inventory/api/inventory/reserve")).andRespond(withStatus(HttpStatus.CONFLICT));

        assertThatThrownBy(() -> checkout.placeOrder("u1", "PL", "tok_visa", "key-2"))
                .isInstanceOfSatisfying(RestClientResponseException.class,
                        e -> assertThat(e.getStatusCode().value()).isEqualTo(409));

        services.verify();
        assertThat(store.find(store.created.get(0)).status()).isEqualTo("failed");
        assertThat(store.findByIdempotencyKey("key-2")).as("the key is free for another try").isNull();
    }

    @Test
    void aLostPaymentReplyRetriesOnlyTheChargeWithTheSameKeyAndPayload() {
        cartPricesAndQuote();
        stockReserved();
        expectCharge("tok_visa").andRespond(withServerError());
        charge("approved");
        cartEmptied();

        var first = checkout.placeOrder("u1", "PL", "tok_visa", "key-3");
        assertThat(first.status()).isEqualTo("paid");
        assertThat(checkout.placeOrder("u1", "PL", "tok_visa", "key-3")).isEqualTo(first);
        assertThat(store.created).hasSize(1);
        services.verify();
    }

    @Test
    void anUnknownOutcomeKeepsTheOriginalKeyAndDoesNotClearTheCart() {
        cartPricesAndQuote();
        stockReserved();
        expectCharge("tok_visa").andRespond(withServerError());
        expectCharge("tok_visa").andRespond(withServerError());

        var first = checkout.placeOrder("u1", "PL", "tok_visa", "key-3");
        assertThat(first.status()).isEqualTo("pending");
        assertThat(checkout.placeOrder("u1", "PL", "tok_visa", "key-3")).isEqualTo(first);
        assertThat(store.created).hasSize(1);
        services.verify();
    }

    @Test
    void aConflictIsNotRetriedOrReportedAsADecline() {
        cartPricesAndQuote();
        stockReserved();
        expectCharge("tok_visa").andRespond(withStatus(HttpStatus.CONFLICT));
        assertThat(checkout.placeOrder("u1", "PL", "tok_visa", "key-3").status()).isEqualTo("pending");
        services.verify();
    }

    @Test
    void nothingIsReservedOrChargedWhenTheOrderCannotBeStored() {
        cartPricesAndQuote(); // and nothing after it
        store.refuseCreate = true;

        assertThatThrownBy(() -> checkout.placeOrder("u1", "PL", "tok_visa", null))
                .isInstanceOf(OrderStoreException.class);

        services.verify();
    }

    @Test
    void aChargedOrderIsAnsweredAsPaidEvenIfTheOutcomeCannotBeStored() {
        cartPricesAndQuote();
        stockReserved();
        charge("approved");
        cartEmptied();
        store.refuseStatus = true;

        var order = checkout.placeOrder("u1", "PL", "tok_visa", null);

        services.verify();
        assertThat(order.status()).isEqualTo("paid");
        assertThat(store.find(order.orderId()).status()).as("what the store still holds").isEqualTo("pending");
    }

    @Test
    void anEmptyCartIsRefusedBeforeAnythingIsStored() {
        services.expect(requestTo("http://cart/api/cart/u1"))
                .andRespond(withSuccess("{\"userId\":\"u1\",\"items\":[]}", MediaType.APPLICATION_JSON));

        assertThatThrownBy(() -> checkout.placeOrder("u1", "PL", "tok_visa", null))
                .isInstanceOf(IllegalStateException.class).hasMessage("cart is empty");

        services.verify();
        assertThat(store.created).isEmpty();
    }
}
