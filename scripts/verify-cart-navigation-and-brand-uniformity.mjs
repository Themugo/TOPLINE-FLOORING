import { readFileSync } from 'node:fs';
import { strict as assert } from 'node:assert';

const shop = readFileSync(new URL('../src/pages/shop.tsx', import.meta.url), 'utf8');
const header = readFileSync(new URL('../src/components/layout/Header.tsx', import.meta.url), 'utf8');
const footer = readFileSync(new URL('../src/components/layout/Footer.tsx', import.meta.url), 'utf8');
const app = readFileSync(new URL('../src/App.tsx', import.meta.url), 'utf8');
const cart = readFileSync(new URL('../src/hooks/use-cart.tsx', import.meta.url), 'utf8');
const detail = readFileSync(new URL('../src/pages/shop-detail.tsx', import.meta.url), 'utf8');

assert.match(shop, /import\s*\{\s*Link,\s*useLocation\s*\}\s*from\s*'wouter'/, 'Shop can navigate with the existing router');
assert.match(shop, /addToCart\(product,\s*1,\s*variant\)/, 'Shop add-to-cart dispatches one selected product and variant through shared cart API');
assert.match(cart, /useReducer\(cartReducer,\s*undefined,\s*\(\)\s*=>\s*\(\{\s*items:\s*readSavedCart\(\)\s*\}\)\)/, 'Cart is hydrated before interactive render to avoid stale-cart overwrite');
assert.match(cart, /Number\.isInteger\(candidate\.quantity\)/, 'Persisted cart entries are validated before use');
assert.match(detail, /addToCart\(product,\s*qty,\s*selectedVariant\)/, 'Product detail adds selected quantity in one shared cart action');
assert.match(detail, /Math\.min\(selectedVariant \? selectedVariant\.stock_quantity : product\.stock_quantity,\s*q \+ 1\)/, 'Product detail quantity cannot exceed available stock');
assert.match(shop, /Out of Stock/, 'Unavailable shop materials explain why the add action is disabled');
assert.match(shop, /setLocation\('\/cart'\)/, 'Add to cart opens the cart route');
const declaresSetLocation = /const\s*\[\s*\w*\s*,\s*setLocation\s*\]\s*=\s*useLocation\(\)/;
assert.match(shop, declaresSetLocation, 'Shop declares setLocation from useLocation');
assert.match(detail, declaresSetLocation, 'Product detail declares setLocation from useLocation (prevents add-to-cart ReferenceError)');
assert.match(shop, /type="button"[\s\S]{0,160}handleAddToCart/, 'Add-to-cart control cannot submit a surrounding form');
assert.match(header, /<BrandLockup variant="header"/, 'Navbar uses the shared brand lockup');
assert.match(footer, /<BrandLockup variant="footer"/, 'Footer reuses the shared brand lockup');
// Logo links take their accessible name from the visible lockup text (WCAG 2.5.3 label-in-name) plus a
// screen-reader-only "home page" suffix; an aria-label would override the visible wording.
for (const [name, src, variant] of [['Footer', footer, 'footer'], ['Navbar', header, 'header']]) {
  assert.match(src, new RegExp(`href="/"[\\s\\S]{0,260}<BrandLockup variant="${variant}" />\\s*<span className="sr-only">, home page</span>`), `${name} logo links home accessibly`);
  assert.doesNotMatch(src, /aria-label=\{`\$\{brand\.siteName\} home`\}/, `${name} logo has no aria-label overriding its visible text`);
}
assert.match(app, /location\s*===\s*'\/cart'[\s\S]{0,180}<Cart\s*\/>/, 'App retains the cart route');
console.log('PASS: shop/cart reliability and brand uniformity (18 assertions)');
