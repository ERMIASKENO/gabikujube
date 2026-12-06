package com.shopsphere.order;

import java.net.URI;
import java.net.URISyntaxException;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;

/**
 * DATABASE_URL as every service of the shop receives it from Key Vault
 * (postgresql://user:password@host:5432/database?sslmode=require), taken apart
 * into what the JDBC driver wants: a jdbc: URL without credentials, and the
 * user name and password next to it.
 */
public record DatabaseUrl(String jdbcUrl, String username, String password) {

    private static final String EXPECTED = "DATABASE_URL must look like postgresql://user:password@host:5432/database";

    public static DatabaseUrl parse(String value) {
        URI uri;
        try {
            uri = new URI(value.trim());
        } catch (URISyntaxException e) {
            // the value holds a password: neither it nor the parser's message (which repeats it) is passed on
            throw new IllegalArgumentException(EXPECTED);
        }
        String scheme = uri.getScheme();
        String database = uri.getRawPath() == null ? "" : uri.getRawPath().replaceFirst("^/", "");
        if (!("postgresql".equals(scheme) || "postgres".equals(scheme)) || uri.getHost() == null || database.isEmpty()) {
            throw new IllegalArgumentException(EXPECTED);
        }
        String username = null;
        String password = null;
        String userInfo = uri.getRawUserInfo();
        if (userInfo != null) {
            int colon = userInfo.indexOf(':');
            username = decode(colon < 0 ? userInfo : userInfo.substring(0, colon));
            password = colon < 0 ? null : decode(userInfo.substring(colon + 1));
        }
        int port = uri.getPort() < 0 ? 5432 : uri.getPort();
        String query = uri.getRawQuery() == null ? "" : "?" + uri.getRawQuery();
        return new DatabaseUrl("jdbc:postgresql://" + uri.getHost() + ":" + port + "/" + database + query, username, password);
    }

    private static String decode(String part) {
        // URLDecoder is made for forms, where "+" means a space; here it is a plus sign
        return URLDecoder.decode(part.replace("+", "%2B"), StandardCharsets.UTF_8);
    }

    /** Never prints the password, whoever logs this record. */
    @Override
    public String toString() {
        return "DatabaseUrl[" + jdbcUrl + ", username=" + username + "]";
    }
}
