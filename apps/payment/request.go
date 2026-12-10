package main

import (
	"encoding/json"
	"errors"
	"io"
	"regexp"
)

var safeID = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)

// Reject ambiguous JSON (including duplicate fields and trailing values). Never
// echo an invalid value: even this simulator must not log pasted card data.
func readCharge(body io.Reader) (ChargeRequest, error) {
	var r ChargeRequest
	d := json.NewDecoder(body)
	first, err := d.Token()
	if err != nil || first != json.Delim('{') {
		return r, errors.New("expected object")
	}
	fields := map[string]any{"orderId": &r.OrderID, "amountCents": &r.AmountCents, "currency": &r.Currency, "cardToken": &r.CardToken}
	for d.More() {
		name, err := d.Token()
		if err != nil {
			return r, err
		}
		key, ok := name.(string)
		if !ok || fields[key] == nil {
			return r, errors.New("unknown or repeated field")
		}
		if err := d.Decode(fields[key]); err != nil {
			return r, err
		}
		delete(fields, key)
	}
	if _, err := d.Token(); err != nil {
		return r, err
	}
	if _, err := d.Token(); err != io.EOF {
		return r, errors.New("trailing content")
	}
	return r, nil
}

func (r ChargeRequest) valid() bool {
	return safeID.MatchString(r.OrderID) && r.AmountCents > 0 &&
		(r.Currency == "EUR" || r.Currency == "USD" || r.Currency == "GBP") &&
		(r.CardToken == "tok_visa" || r.CardToken == "tok_decline")
}
