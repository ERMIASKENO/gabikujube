package com.shopsphere.order;

import static org.assertj.core.api.Assertions.assertThat;

import java.util.List;

import org.junit.jupiter.api.Test;

/** The behaviour every OrderStore has to show; JdbcOrderStore does the same in SQL. */
class MemoryOrderStoreTest {

    private final OrderStore store = new MemoryOrderStore();

    private static OrderService.Order pending(String id) {
        return new OrderService.Order(id, "u1", "pending", 2499, List.of(new OrderService.Line("sku-1", 2)));
    }

    @Test
    void storesAnOrderAndItsOutcome() {
        assertThat(store.create(pending("ord_1"), null)).isTrue();
        store.setStatus("ord_1", "paid");

        var order = store.find("ord_1");
        assertThat(order.status()).isEqualTo("paid");
        assertThat(order.totalCents()).isEqualTo(2499);
        assertThat(order.items()).containsExactly(new OrderService.Line("sku-1", 2));
        assertThat(store.find("ord_unknown")).isNull();
    }

    @Test
    void anIdempotencyKeyBelongsToOneOrder() {
        assertThat(store.create(pending("ord_1"), "key-1")).isTrue();
        assertThat(store.create(pending("ord_2"), "key-1")).isFalse();

        assertThat(store.findByIdempotencyKey("key-1").orderId()).isEqualTo("ord_1");
        assertThat(store.find("ord_2")).as("the refused order was not stored").isNull();
        assertThat(store.findByIdempotencyKey("key-unknown")).isNull();
    }

    @Test
    void ordersWithoutAKeyNeverCollide() {
        assertThat(store.create(pending("ord_1"), null)).isTrue();
        assertThat(store.create(pending("ord_2"), null)).isTrue();
    }

    @Test
    void anAbandonedOrderIsKeptAsFailedAndGivesItsKeyBack() {
        store.create(pending("ord_1"), "key-1");
        store.abandon("ord_1");

        assertThat(store.find("ord_1").status()).isEqualTo("failed");
        assertThat(store.findByIdempotencyKey("key-1")).isNull();
        assertThat(store.create(pending("ord_2"), "key-1")).isTrue();
    }
}
