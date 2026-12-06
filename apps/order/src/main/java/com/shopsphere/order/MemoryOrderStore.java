package com.shopsphere.order;

import java.util.HashMap;
import java.util.Map;

/** Orders in memory: lost at restart and not shared between replicas. Tests and local runs only. */
public class MemoryOrderStore implements OrderStore {

    private final Map<String, OrderService.Order> orders = new HashMap<>();
    private final Map<String, String> keys = new HashMap<>(); // Idempotency-Key -> orderId

    @Override
    public synchronized boolean create(OrderService.Order order, String idempotencyKey) {
        if (idempotencyKey != null) {
            if (keys.containsKey(idempotencyKey)) {
                return false;
            }
            keys.put(idempotencyKey, order.orderId());
        }
        orders.put(order.orderId(), order);
        return true;
    }

    @Override
    public synchronized void setStatus(String orderId, String status) {
        orders.computeIfPresent(orderId,
                (id, o) -> new OrderService.Order(o.orderId(), o.userId(), status, o.totalCents(), o.items()));
    }

    @Override
    public synchronized void abandon(String orderId) {
        setStatus(orderId, "failed");
        keys.values().removeIf(orderId::equals);
    }

    @Override
    public synchronized OrderService.Order find(String orderId) {
        return orders.get(orderId);
    }

    @Override
    public synchronized OrderService.Order findByIdempotencyKey(String idempotencyKey) {
        String orderId = keys.get(idempotencyKey);
        return orderId == null ? null : orders.get(orderId);
    }
}
