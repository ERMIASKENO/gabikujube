package main

import (
	"bufio"
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// A child process owns its own pool and HTTP handler. No shared Go state.
func TestLedgerReplica(t *testing.T) {
	if os.Getenv("PAYMENT_TEST_CHILD") != "1" {
		t.Skip("subprocess helper")
	}
	store, closeDB, err := openLedger("dev", os.Getenv("PAYMENT_TEST_DATABASE_URL"))
	if err != nil {
		t.Fatal(err)
	}
	defer closeDB()
	var ready atomic.Bool
	ready.Store(true)
	ts := httptest.NewServer(newMux(&server{store: store, errorRate: 1}, &ready))
	defer ts.Close()
	fmt.Println(ts.URL)
	_, _ = io.Copy(io.Discard, os.Stdin)
}

func startReplica(t *testing.T, ctx context.Context) (string, func()) {
	t.Helper()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestLedgerReplica$")
	cmd.Env = append(os.Environ(), "PAYMENT_TEST_CHILD=1")
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	stopped := false
	stop := func() {
		if !stopped {
			stopped = true
			_ = cmd.Process.Kill() // abrupt application restart, not a database failover
			_ = stdin.Close()
			_ = cmd.Wait()
		}
	}
	t.Cleanup(stop)
	scan := bufio.NewScanner(stdout)
	if !scan.Scan() || !strings.HasPrefix(scan.Text(), "http://127.0.0.1:") {
		t.Fatal("replica did not start")
	}
	address := scan.Text()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, address+"/readyz", nil)
	if err != nil {
		t.Fatal(err)
	}
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_ = res.Body.Close()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("test ledger not ready: HTTP %d (check schema and role)", res.StatusCode)
	}
	return address, stop
}

type reply struct {
	code int
	out  ChargeResponse
	err  error
}

func requestReplica(ctx context.Context, address, key string, r ChargeRequest) reply {
	req, err := http.NewRequestWithContext(ctx, "POST", address+"/api/payments/charge", strings.NewReader(body(r)))
	if err != nil {
		return reply{err: err}
	}
	req.Header.Set("Idempotency-Key", key)
	res, err := http.DefaultClient.Do(req)
	if err != nil {
		return reply{err: err}
	}
	defer res.Body.Close()
	v := reply{code: res.StatusCode}
	v.err = json.NewDecoder(res.Body).Decode(&v.out)
	return v
}

func TestPostgresReplicaReplay(t *testing.T) {
	dsn := os.Getenv("PAYMENT_TEST_DATABASE_URL")
	if dsn == "" {
		t.Skip("set PAYMENT_TEST_DATABASE_URL to a migrated disposable loopback database")
	}
	u, err := url.Parse(dsn)
	if err != nil || (u.Hostname() != "127.0.0.1" && u.Hostname() != "localhost" && u.Hostname() != "::1") || u.Path != "/payment_tx_test" {
		t.Fatal("integration test requires a loopback database named payment_tx_test")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	a, stopA := startReplica(t, ctx)
	b, stopB := startReplica(t, ctx)
	urls := []string{a, b}
	r := example
	r.OrderID = "ord_" + randomID()
	r.CardToken = "tok_decline"
	key := r.OrderID
	start, results := make(chan struct{}), make(chan reply, 24)
	for i := range 24 {
		go func() {
			<-start
			results <- requestReplica(ctx, urls[i%2], key, r)
		}()
	}
	close(start)
	var winner ChargeResponse
	lost := 0
	for range 24 {
		got := <-results
		if got.err != nil {
			t.Fatal(got.err)
		}
		switch got.code {
		case 500:
			lost++
		case 200:
			if got.out.PaymentID == "" || got.out.OrderID != r.OrderID || got.out.Status != "declined" || got.out.Reason != "card_declined" {
				t.Fatalf("bad result %+v", got.out)
			}
			if winner.PaymentID != "" && got.out != winner {
				t.Fatal("replicas returned different outcomes")
			}
			winner = got.out
		default:
			t.Fatalf("unexpected HTTP status %d", got.code)
		}
	}
	if lost != 1 {
		t.Fatalf("expected one post-commit acknowledgement failure, got %d", lost)
	}
	stopA()
	stopB()
	fresh, _ := startReplica(t, ctx)
	replay := requestReplica(ctx, fresh, key, r)
	if replay.err != nil || replay.code != 200 || replay.out != winner {
		t.Fatal("new process failed to replay persisted outcome")
	}
	changed := r
	changed.AmountCents++
	if got := requestReplica(ctx, fresh, key, changed); got.err != nil || got.code != 409 {
		t.Fatal("accepted conflicting amount after restart")
	}
	if got := requestReplica(ctx, fresh, "new-key", r); got.err != nil || got.code != 409 {
		t.Fatal("accepted different key for an existing order")
	}
	db, err := sql.Open("postgres", dsn)
	if err != nil {
		t.Fatal("cannot open test database")
	}
	defer db.Close()
	var count int
	var persistedID string
	err = db.QueryRowContext(ctx, `SELECT count(*), min(payment_id) FROM payment.simulated_charges WHERE order_id=$1`, r.OrderID).Scan(&count, &persistedID)
	if err != nil || count != 1 || persistedID != winner.PaymentID {
		t.Fatalf("persisted outcome count=%d, error=%v", count, err != nil)
	}
}
