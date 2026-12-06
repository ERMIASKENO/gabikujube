package com.shopsphere.order;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.Test;

class DatabaseUrlTest {

    @Test
    void takesTheKeyVaultValueApartForTheJdbcDriver() {
        var url = DatabaseUrl.parse("postgresql://shopadmin:Abc123xyz@psql-shop.postgres.database.azure.com:5432/orders?sslmode=require");

        assertThat(url.jdbcUrl()).isEqualTo("jdbc:postgresql://psql-shop.postgres.database.azure.com:5432/orders?sslmode=require");
        assertThat(url.username()).isEqualTo("shopadmin");
        assertThat(url.password()).isEqualTo("Abc123xyz");
    }

    @Test
    void defaultPortAndSpecialCharactersInThePassword() {
        var url = DatabaseUrl.parse("postgres://shop:p%40ss+w%2Ford@postgres/orders\n");

        assertThat(url.jdbcUrl()).isEqualTo("jdbc:postgresql://postgres:5432/orders");
        assertThat(url.password()).isEqualTo("p@ss+w/ord");
    }

    @Test
    void neverPrintsThePassword() {
        var url = DatabaseUrl.parse("postgresql://shop:hunter2hunter2@postgres:5432/orders");

        assertThat(url.toString()).doesNotContain("hunter2").contains("jdbc:postgresql://postgres:5432/orders");
    }

    @Test
    void refusesAnythingElseWithoutRepeatingTheValue() {
        for (String bad : new String[] {"", "not a url", "https://shop:hunter2hunter2@host/orders", "postgresql://shop:hunter2hunter2@host"}) {
            assertThatThrownBy(() -> DatabaseUrl.parse(bad))
                    .isInstanceOf(IllegalArgumentException.class)
                    .hasMessageContaining("DATABASE_URL must look like")
                    .hasMessageNotContaining("hunter2");
        }
    }
}
