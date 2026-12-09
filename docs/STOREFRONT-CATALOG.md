# Storefront departments and catalogue

Women, Men and Children are ways to browse the merchandise. They describe products, not customers: no profile, sign-in or personal information is required to select one. A product can belong to more than one department. General merchandise such as electronics and appliances remains available from All products and its own category.

## Check the experience in dev

1. Open the storefront and choose **Women**, then **Casual shoes**. Search for `suede`: the Sienna Suede Ankle Boots should remain. Refresh the page; the same department and filters should still be selected.
2. Choose **Men** and browse **Casual clothing**. Open the Port Oxford Shirt; go back to the results and verify that the department has not changed.
3. Choose **Children**, then **Toys**. The teddy bear, building blocks and balance bike belong here. Choose a product and add it to the cart; placing an order is not necessary to verify the feature.
4. Return to **All products** and browse Art, Beauty, Electronics or Home appliances. These categories are not hidden behind a clothing department.

## Publish and roll back

The changed services are **frontend**, **inventory** and **product-catalog**. Use the existing dev image promotion process; no Terraform changes are needed. For a staged rollout, publish `frontend,inventory` first and wait for both Argo CD applications to become Healthy and Synced, including the inventory migration. Then publish `product-catalog` and merge its dev image update. This avoids offering a new product while it has no seeded stock or picture. If the merge pipeline already produced the same image updates, promote those rather than building them twice.

To roll back, revert the dev image changes, taking the catalogue back first. Do not remove stock rows or reset quantities: the inventory seed inserts missing SKUs only. Checkout remains a simulation.

## Add another item

- Add a stable SKU to `apps/product-catalog/catalog.json`. Set its existing or new category, `departments` (an empty array for general merchandise), positive EUR price in cents, description and same-origin image URL.
- Add opening stock to `SEED` in `apps/inventory/app/store.py`. The stock migration must not change existing quantities.
- Supply the new product image in the frontend build context. The current new items reuse the JPEG data of the [design previews](storefront-preview/README.md); the image build writes standard JPEGs under `/img/catalog/`. No external image service is needed.
- Run the catalogue, inventory and frontend tests and `bats scripts/tests/storefront-catalog.bats` from the repository root. Add filter cases when introducing a new department.
