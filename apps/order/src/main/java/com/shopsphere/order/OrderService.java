package com.shopsphere.order;

import java.util.List;
import java.util.Map;
import java.util.UUID;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.MediaType;
import org.springframework.stereotype.Service;
import org.springframework.web.client.ResourceAccessException;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestClientResponseException;

import io.micrometer.core.instrument.MeterRegistry;

/**
 * Checkout orchestration (synchronous saga with compensation points):
 * cart -> price -> quote shipping -> store the order as pending -> reserve
 * stock -> charge -> clear cart -> store the outcome -> publish event.
 *
 * Everything before the order is stored only reads. From there on each step
 * changes something (stock, the card), and the stored order is the record of
 * it: "pending" while the checkout runs, then "paid" or "payment_declined",
 * or "failed" if reservation fails. A charge without a confirmed outcome stays pending. Orders live in the {@link OrderStore}.
 *
 * The order-events message lets notification (and future consumers) react
 * asynchronously without order knowing about them. The checkout hands it to
 * the {@link EventPublisher} and answers; it does not wait for Service Bus.
 */
@Service
public class OrderService {

    public record Line(String productId, int quantity) {}
    public record Order(String orderId, String userId, String status, long totalCents, List<Line> items) {}

    private static final Logger log = LoggerFactory.getLogger(OrderService.class);

    private final RestClient http;
    private final EventPublisher events;
    private final MeterRegistry meters;
    private final OrderStore store;

    @Value("${services.cart}") String cartUrl;
    @Value("${services.catalog}") String catalogUrl;
    @Value("${services.inventory}") String inventoryUrl;
    @Value("${services.shipping}") String shippingUrl;
    @Value("${services.payment}") String paymentUrl;

    public OrderService(RestClient http, EventPublisher events, MeterRegistry meters, OrderStore store) {
        this.http = http;
        this.events = events;
        this.meters = meters;
        this.store = store;
    }

    static long total(Map<String, Long> unitPrices, List<Line> items, long shippingCents) {
        return items.stream().mapToLong(l -> unitPrices.getOrDefault(l.productId(), 0L) * l.quantity()).sum() + shippingCents;
    }

    public Order find(String id) {
        return store.find(id);
    }

    @SuppressWarnings("unchecked")
    public Order placeOrder(String userId, String country, String cardToken, String idempotencyKey) {
        if (idempotencyKey != null) {
            Order earlier = store.findByIdempotencyKey(idempotencyKey);
            if (earlier != null) {
                return earlier;
            }
        }
        String orderId = "ord_" + UUID.randomUUID();

        Map<String, Object> cart = http.get().uri(cartUrl + "/api/cart/{u}", userId).retrieve().body(Map.class);
        List<Map<String, Object>> raw = (List<Map<String, Object>>) cart.getOrDefault("items", List.of());
        List<Line> items = raw.stream()
                .map(m -> new Line((String) m.get("productId"), ((Number) m.get("quantity")).intValue())).toList();
        if (items.isEmpty()) {
            throw new IllegalStateException("cart is empty");
        }

        Map<String, Long> prices = new java.util.HashMap<>();
        for (Line l : items) {
            Map<String, Object> p = http.get().uri(catalogUrl + "/api/products/{id}", l.productId()).retrieve().body(Map.class);
            prices.put(l.productId(), ((Number) p.get("priceCents")).longValue());
        }

        Map<String, Object> quote = http.post().uri(shippingUrl + "/api/shipping/quote").contentType(MediaType.APPLICATION_JSON)
                .body(Map.of("country", country, "items", items.stream().mapToInt(Line::quantity).sum()))
                .retrieve().body(Map.class);
        long totalCents = total(prices, items, ((Number) quote.get("costCents")).longValue());

        // Stored before anything is reserved or charged. If the store cannot be
        // reached the checkout stops here, with nothing to undo.
        Order pending = new Order(orderId, userId, "pending", totalCents, items);
        if (!store.create(pending, idempotencyKey)) {
            // the same Idempotency-Key arrived twice at the same moment: the other request owns the order
            return store.findByIdempotencyKey(idempotencyKey);
        }

        try {
            http.post().uri(inventoryUrl + "/api/inventory/reserve").contentType(MediaType.APPLICATION_JSON)
                    .body(Map.of("orderId", orderId, "items", items)).retrieve().toBodilessEntity();
        } catch (RuntimeException e) {
            abandon(orderId); // payment has not been called
            throw e;
        }

        String status;
        try {
            status = charge(orderId, totalCents, cardToken);
        } catch (RuntimeException e) {
            // A timeout may mean the ledger committed but the reply was lost. Keep the
            // association: a retry of the client key must not mint a different order.
            log.warn("payment result unconfirmed for {}; retained pending order", orderId);
            return pending;
        }

        if ("paid".equals(status)) {
            try {
                http.delete().uri(cartUrl + "/api/cart/{u}", userId).retrieve().toBodilessEntity();
            } catch (RuntimeException e) {
                // the card is charged: an order that is paid must not end as an error because of the cart
                log.warn("order {} is paid but the cart of {} could not be emptied", orderId, userId, e);
            }
        }

        Order order = new Order(orderId, userId, status, totalCents, items);
        try {
            store.setStatus(orderId, status);
        } catch (RuntimeException e) {
            // same reason: the customer gets the true outcome; the stored order stays "pending" until corrected
            log.error("order {} is {} but could not be stored as such: it is still pending in the order store", orderId, status, e);
        }
        meters.counter("orders_placed_total", "status", status).increment();
        events.publish(Map.of("type", "OrderPlaced", "orderId", orderId, "status", status, "totalCents", totalCents, "currency", "EUR"));
        return order;
    }

    @SuppressWarnings("unchecked")
    private String charge(String orderId, long totalCents, String cardToken) {
        var payload = Map.of("orderId", orderId, "amountCents", totalCents, "currency", "EUR", "cardToken", cardToken);
        for (int attempt = 0; ; attempt++) {
            try {
                Map<String, Object> result = http.post().uri(paymentUrl + "/api/payments/charge")
                        .header("Idempotency-Key", orderId).contentType(MediaType.APPLICATION_JSON)
                        .body(payload).retrieve().body(Map.class);
                if (result != null && orderId.equals(result.get("orderId"))) {
                    if ("approved".equals(result.get("status"))) return "paid";
                    if ("declined".equals(result.get("status"))) return "payment_declined";
                }
                throw new IllegalStateException("unexpected payment response");
            } catch (RestClientResponseException e) {
                if (attempt != 0 || !e.getStatusCode().is5xxServerError()) throw e;
            } catch (ResourceAccessException e) {
                if (attempt != 0) throw e;
            }
        }
    }

    private void abandon(String orderId) {
        try {
            store.abandon(orderId);
        } catch (RuntimeException e) {
            log.error("order {} failed and could not be stored as failed: it is still pending in the order store", orderId, e);
        }
    }
}
