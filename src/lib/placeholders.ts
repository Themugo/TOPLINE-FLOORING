// Fallback imagery for records that have no photo yet.
//
// These used to be hot-linked Unsplash stock photos described as "authentic ... real commercial projects".
// They were not Topline's work: a product without a photo was shown with a random photo of some other floor,
// and a portfolio project without photos was shown with a stock "industrial" shot, which presents stock imagery
// as the company's own projects. They also depended on a third-party host staying available.
//
// Fallbacks are now local, clearly branded panels. Products say plainly that the photo is coming, so a buyer
// is never shown a picture of a different product. Upload real photos in the admin to replace them.

/** Neutral Topline brand panel (navy, logo, tile texture) for services, projects, hero and about sections. */
export const BRAND_PLACEHOLDER_IMAGE = '/images/placeholders/brand.svg';
/** Product tile that states "Product photo coming soon". */
export const PRODUCT_PLACEHOLDER_IMAGE = '/images/placeholders/product.svg';

/** Check if a string is missing, blank, or a generic placeholder URL */
export function isPlaceholderUrl(url?: string | null): boolean {
  if (!url || typeof url !== 'string') return true;
  const lower = url.toLowerCase().trim();
  if (lower.length === 0) return true;
  if (lower.includes('placeholder') || lower.includes('via.placeholder') || lower.includes('dummyimage') || lower.includes('example.com')) {
    return true;
  }
  return false;
}

/**
 * Fallback for any record without a photo. The arguments are accepted for compatibility with existing callers;
 * the result never depends on them because no stock photo is substituted for real work.
 */
export function getRandomRealImage(categoryOrKey?: string | null, seed?: string | number): string {
  void categoryOrKey; void seed;
  return BRAND_PLACEHOLDER_IMAGE;
}

/** Fallback image for a product without a photo. */
export function getProductPlaceholder(categorySlugOrName?: string | null): string {
  void categorySlugOrName;
  return PRODUCT_PLACEHOLDER_IMAGE;
}

/** Fallback image for a service without a photo. */
export function getServicePlaceholder(nameOrSlug?: string | null): string {
  void nameOrSlug;
  return BRAND_PLACEHOLDER_IMAGE;
}

/** Fallback image for a project/portfolio entry without a photo. */
export function getProjectPlaceholder(): string {
  return BRAND_PLACEHOLDER_IMAGE;
}

/** Ensure a URL is a usable photo; if missing or a placeholder, returns the brand panel. */
export function ensureRealImage(url?: string | null, categoryOrKey?: string | null, seed?: string | number): string {
  if (!isPlaceholderUrl(url)) {
    return url as string;
  }
  return getRandomRealImage(categoryOrKey, seed);
}

/** Returns the given URL if usable, else the given fallback, else the brand panel. */
export function withFallback(url: string | null | undefined, fallback?: string): string {
  if (!isPlaceholderUrl(url)) return url as string;
  if (fallback && !isPlaceholderUrl(fallback)) return fallback;
  return fallback && fallback.startsWith('/images/placeholders/') ? fallback : getRandomRealImage();
}
