BEGIN;
CREATE SCHEMA IF NOT EXISTS payment;
CREATE TABLE payment.simulated_charges (
    idempotency_key varchar(128) PRIMARY KEY,
    fingerprint bytea NOT NULL CHECK (octet_length(fingerprint) = 32),
    order_id varchar(128) NOT NULL UNIQUE,
    amount_cents bigint NOT NULL CHECK (amount_cents > 0),
    currency varchar(3) NOT NULL,
    payment_id text NOT NULL UNIQUE,
    status text NOT NULL,
    reason text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CHECK ((status = 'approved' AND reason = '') OR
           (status = 'declined' AND reason = 'card_declined'))
);
COMMIT;
