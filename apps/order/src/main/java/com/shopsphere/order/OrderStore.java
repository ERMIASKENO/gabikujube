package com.shopsphere.order;

/**
 * Where orders are kept: PostgreSQL in every deployed environment
 * ({@link JdbcOrderStore}), memory in tests and local runs without a database
 * ({@link MemoryOrderStore}).
 *
 * An order is stored as "pending" before stock is reserved and the card is
 * charged, so a charge always has an order behind it, and it takes its
 * Idempotency-Key at that moment, so the same request arriving twice is
 * charged once.
 */
public interface OrderStore {

    /**
     * Stores a new order.
     *
     * @param idempotencyKey the client's Idempotency-Key, or null
     * @return false if the key already belongs to another order; nothing was stored
     */
    boolean create(OrderService.Order order, String idempotencyKey);

    /** Records the outcome of the checkout ("paid", "payment_declined"). */
    void setStatus(String orderId, String status);

    /**
     * The checkout stopped half way (out of stock, payment service down): the
     * order becomes "failed" and gives its Idempotency-Key back, so the client
     * can send the same request again.
     */
    void abandon(String orderId);

    /** @return the order, or null if there is none with this id */
    OrderService.Order find(String orderId);

    /** @return the order that was placed with this key, or null */
    OrderService.Order findByIdempotencyKey(String idempotencyKey);
}
