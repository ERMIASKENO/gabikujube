package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"regexp"
	"slices"
	"sync/atomic"
	"testing"
)

func requestProducts(t *testing.T, path string, dst any) {
	t.Helper()
	w := httptest.NewRecorder()
	newMux(&atomic.Bool{}).ServeHTTP(w, httptest.NewRequest(http.MethodGet, path, nil))
	if w.Code != http.StatusOK {
		t.Fatalf("GET %s: %d %s", path, w.Code, w.Body.String())
	}
	if err := json.NewDecoder(w.Body).Decode(dst); err != nil {
		t.Fatal(err)
	}
}

func TestProductFilters(t *testing.T) {
	for _, tc := range []struct {
		query string
		ids   []string
	}{
		{"category=apparel", []string{"sku-1002", "sku-1006"}},
		{"department=children", []string{"sku-1010", "sku-1015", "sku-1016", "sku-1018", "sku-1037", "sku-1038", "sku-1039"}},
		{"department=children&category=toys", []string{"sku-1037", "sku-1038", "sku-1039"}},
		{"department=women&category=casual-shoes", []string{"sku-1007", "sku-1008", "sku-1009"}},
		{"department=men&category=casual-shoes", []string{"sku-1007", "sku-1008"}},
		{"department=women&category=casual-shoes&q=VULCANISED", []string{"sku-1007"}},
		{"department=children&category=casual-shoes&q=suede", []string{}},
		{"department=women&category=art&q=canvas", []string{}},
		{"category=art&q=CANVAS", []string{"sku-1021"}},
		{"q=grippy", []string{"sku-1001"}},
		{"department=unknown", []string{}},
	} {
		t.Run(tc.query, func(t *testing.T) {
			var products []Product
			requestProducts(t, "/api/products?"+tc.query, &products)
			if products == nil {
				t.Fatal("expected a JSON array, not null")
			}
			var ids []string
			for _, p := range products {
				ids = append(ids, p.ID)
			}
			slices.Sort(ids)
			if !slices.Equal(ids, tc.ids) {
				t.Fatalf("got %v, want %v", ids, tc.ids)
			}
		})
	}
}

func TestOriginalProductDetails(t *testing.T) {
	for _, tc := range []struct {
		id, name, category, image string
		price                     int64
	}{
		{"sku-1001", "Trail Running Shoes", "footwear", "/img/shoes.svg", 8999},
		{"sku-1002", "Merino Hoodie", "apparel", "/img/hoodie.svg", 6999},
		{"sku-1003", "Insulated Bottle 750ml", "accessories", "/img/bottle.svg", 2499},
		{"sku-1004", "Daypack 22L", "bags", "/img/pack.svg", 7499},
		{"sku-1005", "Headlamp 400lm", "accessories", "/img/lamp.svg", 3999},
		{"sku-1006", "Rain Shell Jacket", "apparel", "/img/jacket.svg", 14999},
	} {
		var p Product
		requestProducts(t, "/api/products/"+tc.id, &p)
		if p.ID != tc.id || p.Name != tc.name || p.Category != tc.category || p.ImageURL != tc.image || p.PriceCents != tc.price || p.Departments == nil {
			t.Errorf("unexpected original product: %+v", p)
		}
	}
	w := httptest.NewRecorder()
	newMux(&atomic.Bool{}).ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/api/products/does-not-exist", nil))
	if w.Code != http.StatusNotFound {
		t.Fatalf("expected 404, got %d", w.Code)
	}
}

func TestCatalogData(t *testing.T) {
	var products []Product
	requestProducts(t, "/api/products", &products)
	if len(products) != 39 {
		t.Fatalf("got %d products, want 39", len(products))
	}
	ids, images := map[string]bool{}, map[string]bool{}
	galleryImage := regexp.MustCompile(`^/img/catalog/[a-z0-9]+(-[a-z0-9]+)*\.jpg$`)
	for _, p := range products {
		if p.ID == "" || ids[p.ID] || images[p.ImageURL] || p.PriceCents <= 0 || p.Currency != "EUR" {
			t.Errorf("invalid SKU, image or price: %+v", p)
		}
		ids[p.ID], images[p.ImageURL] = true, true
		if p.ID > "sku-1006" && !galleryImage.MatchString(p.ImageURL) {
			t.Errorf("%s: unexpected gallery image %q", p.ID, p.ImageURL)
		}
		if p.Name == "" || p.Description == "" || p.Category == "" || p.Departments == nil {
			t.Errorf("missing catalog metadata: %+v", p)
		}
		for i, dept := range p.Departments {
			if !slices.Contains([]string{"women", "men", "children"}, dept) || slices.Contains(p.Departments[:i], dept) {
				t.Errorf("%s: invalid departments %v", p.ID, p.Departments)
			}
		}
	}
}

func TestReadinessFlipsWhenDraining(t *testing.T) {
	var ready atomic.Bool
	srv := httptest.NewServer(newMux(&ready))
	defer srv.Close()
	res, _ := http.Get(srv.URL + "/readyz")
	if res.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 while draining, got %d", res.StatusCode)
	}
}
