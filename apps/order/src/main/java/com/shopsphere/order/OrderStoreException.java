package com.shopsphere.order;

/** The order store could not be reached or refused a statement. Answered as 503. */
public class OrderStoreException extends RuntimeException {

    private static final long serialVersionUID = 1L;

    public OrderStoreException(String message, Throwable cause) {
        super(message, cause);
    }
}
