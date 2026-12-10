// payment records simulated approvals and declines; it never charges a card.
package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log/slog"
	mrand "math/rand/v2"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"sync/atomic"
	"syscall"
	"time"
)

var version = "dev"

type ChargeRequest struct {
	OrderID     string `json:"orderId"`
	AmountCents int64  `json:"amountCents"`
	Currency    string `json:"currency"`
	CardToken   string `json:"cardToken"`
}

type ChargeResponse struct {
	PaymentID string `json:"paymentId"`
	OrderID   string `json:"orderId"`
	Status    string `json:"status"` // approved | declined
	Reason    string `json:"reason,omitempty"`
}

var (
	httpRequests = newCounterVec("http_requests_total", "HTTP requests by route, method and status code.", "route", "method", "code")
	httpDuration = newHistogramVec("http_request_duration_seconds", "HTTP request latency.", "route", "method")
	charges      = newCounterVec("payment_charges_total", "Charges by outcome.", "status")
	buildInfo    = newCounterVec("app_build_info", "Build information (always 1).", "version")
)

type server struct {
	store     ledger
	errorRate float64
}

func (s *server) charge(w http.ResponseWriter, r *http.Request) {
	keys := r.Header.Values("Idempotency-Key")
	if len(keys) != 1 || !safeID.MatchString(keys[0]) {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "one valid Idempotency-Key is required"})
		return
	}
	req, err := readCharge(http.MaxBytesReader(w, r.Body, 1<<16))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid body"})
		return
	}
	if !req.valid() {
		writeJSON(w, http.StatusUnprocessableEntity, map[string]string{"error": "invalid order, amount, currency or simulator token"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 3*time.Second)
	defer cancel()
	resp, created, err := s.store.record(ctx, keys[0], req)
	switch {
	case errors.Is(err, errConflict):
		writeJSON(w, http.StatusConflict, map[string]string{"error": "key or order already used for a different attempt"})
	case err != nil:
		writeJSON(w, http.StatusServiceUnavailable, map[string]string{"error": "payment ledger unavailable"})
	default:
		if created {
			charges.Inc(resp.Status)
			// Simulate a lost acknowledgement after commit. A retry reads the ledger.
			if s.errorRate > 0 && mrand.Float64() < s.errorRate {
				writeJSON(w, http.StatusInternalServerError, map[string]string{"error": "simulated acknowledgement failure"})
				return
			}
		}
		writeJSON(w, http.StatusOK, resp)
	}
}

func newMux(s *server, ready *atomic.Bool) *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok", "version": version})
	})
	mux.HandleFunc("GET /readyz", func(w http.ResponseWriter, r *http.Request) {
		if !ready.Load() {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "draining"})
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), time.Second)
		defer cancel()
		if err := s.store.ready(ctx); err != nil {
			writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "ledger unavailable"})
			return
		}
		writeJSON(w, http.StatusOK, map[string]string{"status": "ready"})
	})
	mux.Handle("GET /metrics", metricsHandler())
	mux.HandleFunc("POST /api/payments/charge", instrument("/api/payments/charge", s.charge))
	return mux
}

func main() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))
	buildInfo.Inc(version)
	rate, _ := strconv.ParseFloat(os.Getenv("SIMULATED_ERROR_RATE"), 64)
	store, closeStore, err := openLedger(os.Getenv("PAYMENT_ENVIRONMENT"), os.Getenv("PAYMENT_DATABASE_URL"))
	if err != nil {
		slog.Error("cannot initialize payment ledger", "reason", err)
		os.Exit(1)
	}
	defer closeStore()
	if _, ok := store.(*memoryLedger); ok {
		slog.Warn("dev simulator uses volatile per-process storage; no cross-replica or restart protection")
	}
	s := &server{store: store, errorRate: rate}

	var ready atomic.Bool
	ready.Store(true)
	srv := &http.Server{Addr: ":" + envOr("PORT", "8080"), Handler: newMux(s, &ready),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 15 * time.Second}

	go func() {
		slog.Info("starting", "service", "payment", "version", version, "simulatedErrorRate", rate)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			slog.Error("server failed", "err", err)
			os.Exit(1)
		}
	}()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	<-ctx.Done()
	ready.Store(false)
	time.Sleep(5 * time.Second)
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutdownCtx)
}

type statusRecorder struct {
	http.ResponseWriter
	code int
}

func (r *statusRecorder) WriteHeader(code int) { r.code = code; r.ResponseWriter.WriteHeader(code) }

func instrument(route string, h http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, code: http.StatusOK}
		h(rec, r)
		httpRequests.Inc(route, r.Method, strconv.Itoa(rec.code))
		httpDuration.Observe(time.Since(start).Seconds(), route, r.Method)
	}
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func randomID() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}
