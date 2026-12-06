package com.shopsphere.order;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.Statement;
import java.util.List;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import com.zaxxer.hikari.HikariConfig;
import com.zaxxer.hikari.HikariDataSource;
import tools.jackson.databind.json.JsonMapper;

/**
 * Orders in PostgreSQL (database "orders" on the environment's Flexible Server).
 *
 * Plain JDBC on a small connection pool, without Spring's data source
 * auto-configuration: the service must also start without a database (tests,
 * docker compose), which that auto-configuration refuses.
 *
 * The table is prepared when the service starts. If that fails the service
 * does not start, so a rollout stops there and the previous version keeps
 * serving. Every statement can run any number of times, and a newer version
 * may only add to the table: during a rollout the previous version still
 * uses it.
 */
public class JdbcOrderStore implements OrderStore, AutoCloseable {

    private static final Logger log = LoggerFactory.getLogger(JdbcOrderStore.class);

    private static final List<String> SCHEMA = List.of(
            """
            CREATE TABLE IF NOT EXISTS orders (
                order_id        TEXT PRIMARY KEY,
                user_id         TEXT NOT NULL,
                status          TEXT NOT NULL,
                total_cents     BIGINT NOT NULL,
                items           JSONB NOT NULL,
                idempotency_key TEXT UNIQUE,
                created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
                updated_at      TIMESTAMPTZ NOT NULL DEFAULT now())
            """,
            "CREATE INDEX IF NOT EXISTS orders_user_idx ON orders (user_id, created_at DESC)");

    // Replicas that start together would otherwise create the table at the same
    // moment, and PostgreSQL then fails one of them. The number only has to be
    // the same in every replica of this service.
    private static final long SCHEMA_LOCK = 7306002L;

    private static final String COLUMNS = "order_id, user_id, status, total_cents, items";

    private final JsonMapper json = JsonMapper.builder().build();
    private final HikariDataSource pool;

    public JdbcOrderStore(DatabaseUrl url) {
        HikariConfig config = new HikariConfig();
        config.setPoolName("orders");
        config.setDriverClassName("org.postgresql.Driver");
        config.setJdbcUrl(url.jdbcUrl());
        config.setUsername(url.username());
        config.setPassword(url.password());
        config.setMaximumPoolSize(5);
        config.setMinimumIdle(1);
        config.setConnectionTimeout(3_000);                    // waiting for a free connection, ms
        config.addDataSourceProperty("connectTimeout", "5");   // opening one, seconds
        config.addDataSourceProperty("socketTimeout", "8");    // one statement, seconds: below the 10 s the gateway waits
        config.addDataSourceProperty("ApplicationName", "order");
        this.pool = new HikariDataSource(config);
        try {
            prepare();
        } catch (RuntimeException e) {
            pool.close();
            throw e;
        }
        log.info("orders are kept in PostgreSQL ({})", url);
    }

    private void prepare() {
        try (Connection con = pool.getConnection(); Statement st = con.createStatement()) {
            st.execute("SELECT pg_advisory_lock(" + SCHEMA_LOCK + ")");
            try {
                for (String statement : SCHEMA) {
                    st.execute(statement);
                }
            } finally {
                st.execute("SELECT pg_advisory_unlock(" + SCHEMA_LOCK + ")");
            }
        } catch (Exception e) {
            throw new OrderStoreException("could not prepare the orders table", e);
        }
    }

    @Override
    public boolean create(OrderService.Order order, String idempotencyKey) {
        String sql = "INSERT INTO orders (" + COLUMNS + ", idempotency_key) VALUES (?, ?, ?, ?, CAST(? AS jsonb), ?)"
                + " ON CONFLICT (idempotency_key) DO NOTHING";
        try (Connection con = pool.getConnection(); PreparedStatement ps = con.prepareStatement(sql)) {
            ps.setString(1, order.orderId());
            ps.setString(2, order.userId());
            ps.setString(3, order.status());
            ps.setLong(4, order.totalCents());
            ps.setString(5, json.writeValueAsString(order.items()));
            ps.setString(6, idempotencyKey);
            return ps.executeUpdate() == 1;
        } catch (Exception e) {
            throw new OrderStoreException("could not store order " + order.orderId(), e);
        }
    }

    @Override
    public void setStatus(String orderId, String status) {
        update("UPDATE orders SET status = ?, updated_at = now() WHERE order_id = ?", status, orderId);
    }

    @Override
    public void abandon(String orderId) {
        update("UPDATE orders SET status = ?, idempotency_key = NULL, updated_at = now() WHERE order_id = ?", "failed", orderId);
    }

    private void update(String sql, String status, String orderId) {
        try (Connection con = pool.getConnection(); PreparedStatement ps = con.prepareStatement(sql)) {
            ps.setString(1, status);
            ps.setString(2, orderId);
            ps.executeUpdate();
        } catch (Exception e) {
            throw new OrderStoreException("could not record order " + orderId + " as " + status, e);
        }
    }

    @Override
    public OrderService.Order find(String orderId) {
        return one("SELECT " + COLUMNS + " FROM orders WHERE order_id = ?", orderId);
    }

    @Override
    public OrderService.Order findByIdempotencyKey(String idempotencyKey) {
        return one("SELECT " + COLUMNS + " FROM orders WHERE idempotency_key = ?", idempotencyKey);
    }

    private OrderService.Order one(String sql, String value) {
        try (Connection con = pool.getConnection(); PreparedStatement ps = con.prepareStatement(sql)) {
            ps.setString(1, value);
            try (ResultSet rs = ps.executeQuery()) {
                if (!rs.next()) {
                    return null;
                }
                OrderService.Line[] items = json.readValue(rs.getString("items"), OrderService.Line[].class);
                return new OrderService.Order(rs.getString("order_id"), rs.getString("user_id"), rs.getString("status"),
                        rs.getLong("total_cents"), List.of(items));
            }
        } catch (Exception e) {
            throw new OrderStoreException("could not read an order", e);
        }
    }

    @Override
    public void close() {
        pool.close();
    }
}
