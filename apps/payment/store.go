package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/url"
	"sync"
	"time"

	_ "github.com/lib/pq"
)

var errConflict = errors.New("payment key or order conflicts with an existing attempt")

type ledger interface {
	record(context.Context, string, ChargeRequest) (ChargeResponse, bool, error)
	ready(context.Context) error
}

// The versioned sequence is independent of request JSON ordering and whitespace.
// Never persist the raw token. These inputs are two public simulator fixtures.
func fingerprint(r ChargeRequest) [32]byte {
	b, _ := json.Marshal([]any{"sim-v1", r.OrderID, r.AmountCents, r.Currency, r.CardToken})
	return sha256.Sum256(b)
}

func simulate(r ChargeRequest, id string) ChargeResponse {
	resp := ChargeResponse{PaymentID: id, OrderID: r.OrderID, Status: "approved"}
	if r.CardToken == "tok_decline" {
		resp.Status, resp.Reason = "declined", "card_declined"
	}
	return resp
}

type memoryRecord struct {
	fingerprint [32]byte
	response    ChargeResponse
}

type memoryLedger struct {
	mu     sync.Mutex
	byKey  map[string]memoryRecord
	orders map[string]bool
}

func newMemoryLedger() *memoryLedger {
	return &memoryLedger{byKey: make(map[string]memoryRecord), orders: make(map[string]bool)}
}

func (*memoryLedger) ready(context.Context) error { return nil }

func (m *memoryLedger) record(_ context.Context, key string, r ChargeRequest) (ChargeResponse, bool, error) {
	fp := fingerprint(r)
	m.mu.Lock()
	defer m.mu.Unlock()
	if prev, ok := m.byKey[key]; ok {
		if prev.fingerprint != fp {
			return ChargeResponse{}, false, errConflict
		}
		return prev.response, false, nil
	}
	if m.orders[r.OrderID] {
		return ChargeResponse{}, false, errConflict
	}
	// Never silently evict an accepted key and accept it again. Dev only.
	if len(m.byKey) >= 10000 {
		return ChargeResponse{}, false, errors.New("development ledger full")
	}
	// Stable synthetic output is useful across dev pods, but conflicts are
	// detectable only while this particular process retains its map.
	id := sha256.Sum256(append(append([]byte("dev:"+key), 0), fp[:]...))
	resp := simulate(r, "pay_dev_"+hex.EncodeToString(id[:16]))
	m.byKey[key], m.orders[r.OrderID] = memoryRecord{fp, resp}, true
	return resp, true, nil
}

type postgresLedger struct{ db *sql.DB }

func openLedger(environment, dsn string) (ledger, func(), error) {
	if dsn == "" {
		if environment == "dev" {
			return newMemoryLedger(), func() {}, nil
		}
		return nil, nil, errors.New("PAYMENT_DATABASE_URL required outside explicit dev simulation")
	}
	u, err := url.Parse(dsn)
	if err != nil || (u.Scheme != "postgres" && u.Scheme != "postgresql") || u.Hostname() == "" || len(u.Path) < 2 {
		return nil, nil, errors.New("expected a payment database URL with host and database name")
	}
	loopback := u.Hostname() == "localhost" || u.Hostname() == "127.0.0.1" || u.Hostname() == "::1"
	q, err := url.ParseQuery(u.RawQuery)
	if err != nil || (!(environment == "dev" && loopback) && (len(q["sslmode"]) != 1 || q.Get("sslmode") != "verify-full")) {
		return nil, nil, errors.New("invalid payment database options; require sslmode=verify-full outside loopback dev")
	}
	q.Set("connect_timeout", "3")
	u.RawQuery = q.Encode()
	db, err := sql.Open("postgres", u.String())
	if err != nil {
		return nil, nil, errors.New("invalid payment database configuration")
	}
	db.SetMaxOpenConns(5)
	db.SetMaxIdleConns(2)
	db.SetConnMaxLifetime(30 * time.Minute)
	return &postgresLedger{db}, func() { _ = db.Close() }, nil
}

func (p *postgresLedger) ready(ctx context.Context) error {
	// Fails closed for missing migration, columns, privileges or a read-only target.
	var writable bool
	err := p.db.QueryRowContext(ctx, `SELECT current_setting('transaction_read_only') = 'off'
		AND has_table_privilege(current_user, 'payment.simulated_charges', 'INSERT')
		AND NOT EXISTS (SELECT idempotency_key,fingerprint,order_id,amount_cents,currency,payment_id,status,reason
		FROM payment.simulated_charges WHERE false)`).Scan(&writable)
	if err == nil && !writable {
		return errors.New("payment ledger not writable")
	}
	return err
}

const insertCharge = `INSERT INTO payment.simulated_charges
	(idempotency_key,fingerprint,order_id,amount_cents,currency,payment_id,status,reason)
	VALUES ($1,$2,$3,$4,$5,$6,$7,$8) ON CONFLICT DO NOTHING`

func (p *postgresLedger) record(ctx context.Context, key string, r ChargeRequest) (ChargeResponse, bool, error) {
	fp, resp := fingerprint(r), simulate(r, "pay_"+randomID()) // pure simulator; never call a provider here
	tx, err := p.db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelReadCommitted})
	if err != nil {
		return ChargeResponse{}, false, err
	}
	defer tx.Rollback()
	result, err := tx.ExecContext(ctx, insertCharge, key, fp[:], r.OrderID, r.AmountCents, r.Currency, resp.PaymentID, resp.Status, resp.Reason)
	if err != nil {
		return ChargeResponse{}, false, err
	}
	n, err := result.RowsAffected()
	if err != nil {
		return ChargeResponse{}, false, err
	}
	if n == 0 {
		// The unique index waited for any competing insert. A separate READ COMMITTED
		// statement (not a single-statement CTE) sees the winner's committed row.
		var existingKey string
		var saved []byte
		err = tx.QueryRowContext(ctx, `SELECT idempotency_key,fingerprint,payment_id,order_id,status,reason
			FROM payment.simulated_charges WHERE idempotency_key=$1 OR order_id=$2`, key, r.OrderID).
			Scan(&existingKey, &saved, &resp.PaymentID, &resp.OrderID, &resp.Status, &resp.Reason)
		if err != nil {
			return ChargeResponse{}, false, err
		}
		if existingKey != key || !bytes.Equal(saved, fp[:]) {
			return ChargeResponse{}, false, errConflict
		}
	}
	if err := tx.Commit(); err != nil {
		return ChargeResponse{}, false, err
	}
	return resp, n == 1, nil
}
