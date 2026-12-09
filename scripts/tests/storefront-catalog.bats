#!/usr/bin/env bats

# Docker service tests run in isolation; check the three service inputs together
# here, from the repository root, without a network or database connection.
@test "every listed product has inventory and an image shipped by the frontend" {
  cd "$BATS_TEST_DIRNAME/../.."
  python3 - <<'PY'
import json
from pathlib import Path
from runpy import run_path

apps = Path('apps')
products = json.loads((apps / 'product-catalog/catalog.json').read_text())
stock = run_path(str(apps / 'inventory/app/store.py'))['SEED']
for product in products:
    sku = product['id']
    assert stock.get(sku, 0) > 0, f'{sku}: missing initial stock'
    url = product['imageUrl']
    assert url.startswith('/img/'), f'{sku}: external or unsupported media URL {url}'
    if url.startswith('/img/catalog/'):
        name = url.removeprefix('/img/catalog/')
        assert '/' not in name and name.endswith('.jpg'), f'{sku}: unsupported image name {name}'
        path = apps / 'frontend/catalog-media' / (name + '.b64')
    else:
        path = apps / 'frontend/src' / url.lstrip('/')
    assert path.is_file(), f'{sku}: no frontend asset for {url}'
PY
}
