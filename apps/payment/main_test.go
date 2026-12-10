package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

var example = ChargeRequest{OrderID: "o-1", AmountCents: 1000, Currency: "EUR", CardToken: "tok_visa"}

func body(r ChargeRequest) string {
	b, _ := json.Marshal(r)
	return string(b)
}

func call(s *server, key, payload string) (int, ChargeResponse) {
	r := httptest.NewRequest(http.MethodPost, "/api/payments/charge", strings.NewReader(payload))
	r.Header.Set("Idempotency-Key", key)
	w := httptest.NewRecorder()
	s.charge(w, r)
	var out ChargeResponse
	_ = json.Unmarshal(w.Body.Bytes(), &out)
	return w.Code, out
}

func TestReplayAndConflict(t *testing.T) {
	for _, token := range []string{"tok_visa", "tok_decline"} {
		t.Run(token, func(t *testing.T) {
			s := &server{store: newMemoryLedger(), errorRate: 1}
			r := example
			r.CardToken = token
			if code, _ := call(s, "key", body(r)); code != 500 {
				t.Fatalf("expected injected post-commit failure, got %d", code)
			}
			code, first := call(s, "key", body(r))
			if code != 200 || first.PaymentID == "" || first.OrderID != r.OrderID ||
				(token == "tok_decline" && (first.Status != "declined" || first.Reason != "card_declined")) ||
				(token == "tok_visa" && (first.Status != "approved" || first.Reason != "")) {
				t.Fatalf("incorrect replay: %d %+v", code, first)
			}
			for _, change := range []func(*ChargeRequest){
				func(x *ChargeRequest) { x.OrderID = "other" }, func(x *ChargeRequest) { x.AmountCents++ },
				func(x *ChargeRequest) { x.Currency = "GBP" }, func(x *ChargeRequest) {
					if x.CardToken == "tok_visa" {
						x.CardToken = "tok_decline"
					} else {
						x.CardToken = "tok_visa"
					}
				},
			} {
				changed := r
				change(&changed)
				if code, _ := call(s, "key", body(changed)); code != 409 {
					t.Fatalf("changed payload: got %d", code)
				}
			}
			if code, _ := call(s, "other-key", body(r)); code != 409 {
				t.Fatalf("same order with new key: got %d", code)
			}
			if code, replay := call(s, "key", body(r)); code != 200 || replay != first {
				t.Fatalf("conflict changed original result: %d %+v", code, replay)
			}
		})
	}
}

func TestInvalidRequestsNeverClaimAKey(t *testing.T) {
	good := body(example)
	cases := []struct {
		key, json string
		want      int
	}{
		{"", good, 400}, {"a b", good, 400}, {strings.Repeat("a", 129), good, 400},
		{"k", good + "{}", 400}, {"k", good + strings.Repeat(" ", 65536), 400}, {"k", `[]`, 400},
		{"k", strings.Replace(good, `"orderId":`, `"orderId":"x","orderId":`, 1), 400},
		{"k", strings.Replace(good, `"orderId":`, `"extra":true,"orderId":`, 1), 400},
		{"k", strings.Replace(good, "1000", "1.5", 1), 400}, {"k", strings.Replace(good, "1000", "0", 1), 422},
		{"k", "{}", 422}, {"k", strings.Replace(good, "tok_visa", "not-a-fixture", 1), 422},
		{"k", strings.Replace(good, "EUR", "eur", 1), 422}, {"k", strings.Replace(good, "o-1", " ", 1), 422},
	}
	s := &server{store: newMemoryLedger()}
	for i, c := range cases {
		if got, _ := call(s, c.key, c.json); got != c.want {
			t.Errorf("case %d: got %d, want %d", i, got, c.want)
		}
	}
	req := httptest.NewRequest("POST", "/", strings.NewReader(good))
	req.Header["Idempotency-Key"] = []string{"k", "k"}
	w := httptest.NewRecorder()
	s.charge(w, req)
	if w.Code != 400 {
		t.Errorf("duplicate header: %d", w.Code)
	}
	if len(s.store.(*memoryLedger).byKey) != 0 {
		t.Fatal("invalid request claimed a key")
	}
	if got, _ := call(s, "k", good); got != 200 {
		t.Fatalf("valid retry got %d", got)
	}
}

func TestDevConcurrentAttempts(t *testing.T) {
	m := newMemoryLedger()
	start, results := make(chan struct{}), make(chan bool, 32)
	for range 32 {
		go func() {
			<-start
			_, created, err := m.record(context.Background(), "k", example)
			if err != nil {
				t.Error(err)
			}
			results <- created
		}()
	}
	close(start)
	created := 0
	for range 32 {
		if <-results {
			created++
		}
	}
	if created != 1 {
		t.Fatalf("recorded %d times", created)
	}
}

func TestReorderedBodyAndIndependentDevSimulator(t *testing.T) {
	s := &server{store: newMemoryLedger()}
	code, original := call(s, "k", body(example))
	if code != 200 {
		t.Fatalf("initial HTTP %d", code)
	}
	const reordered = `{"cardToken":"tok_visa", "currency":"EUR", "amountCents":1000, "orderId":"o-1"}`
	for _, next := range []*server{s, {store: newMemoryLedger()}} {
		if code, got := call(next, "k", reordered); code != 200 || got != original {
			t.Fatalf("same fixture: %d %+v", code, got)
		}
	}
}

func TestModeSelection(t *testing.T) {
	for _, mode := range []string{"", "staging", "prod", "development"} {
		if _, _, err := openLedger(mode, ""); err == nil {
			t.Errorf("no DB in %q must be refused", mode)
		}
	}
	for _, tc := range []struct{ mode, url string }{{"dev", "not a DSN"}, {"dev", "postgres://private.example/pay?sslmode=disable"}, {"prod", "postgres://localhost/pay?sslmode=disable"}} {
		if _, _, err := openLedger(tc.mode, tc.url); err == nil {
			t.Errorf("accepted invalid DB configuration in %q", tc.mode)
		}
	}
	l, closeStore, err := openLedger("dev", "")
	if err != nil {
		t.Fatal(err)
	}
	defer closeStore()
	if _, ok := l.(*memoryLedger); !ok {
		t.Fatal("explicit dev should support volatile operation")
	}
	l, closeDB, err := openLedger("dev", "postgres://localhost/pay?sslmode=disable")
	if err != nil {
		t.Fatal(err)
	}
	defer closeDB()
	if _, ok := l.(*postgresLedger); !ok {
		t.Fatal("configured DB must win even in dev")
	}
}

type unavailable struct{}

func (unavailable) ready(context.Context) error { return errors.New("unavailable") }
func (unavailable) record(context.Context, string, ChargeRequest) (ChargeResponse, bool, error) {
	return ChargeResponse{}, false, errors.New("unavailable")
}

func TestDependencyFailureIsNotAnApproval(t *testing.T) {
	s := &server{store: unavailable{}}
	if got, _ := call(s, "k", body(example)); got != 503 {
		t.Fatalf("charge got %d", got)
	}
	var ready atomic.Bool
	ready.Store(true)
	mux := newMux(s, &ready)
	for path, want := range map[string]int{"/readyz": 503, "/healthz": 200} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest("GET", path, nil))
		if w.Code != want {
			t.Errorf("%s: %d", path, w.Code)
		}
	}
}
