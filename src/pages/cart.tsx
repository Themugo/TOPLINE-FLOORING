import { checkoutFingerprint, resolveCheckoutKey, CHECKOUT_FINGERPRINT_STORAGE } from '@/lib/checkout-key';
import { MoneyBreakdown } from '@/components/finance/MoneyBreakdown';
import { orderBreakdownRows } from '@/lib/order-breakdown';
import { useTaxSettings } from '@/lib/tax';
import { useState, useMemo, useEffect, useRef } from 'react';
import { Link, useLocation } from 'wouter';
import { Trash2, ShoppingCart, ArrowLeft, Minus, Plus, Tag, X, Truck } from 'lucide-react';
import { CustomerLayout } from '@/components/layout/CustomerLayout';
import { Breadcrumbs } from '@/components/Breadcrumbs';
import { useCart } from '@/hooks/use-cart';
import { useDeliveryZones } from '@/hooks/use-data';
import { formatKES, isWholeShillingAmount } from '@/lib/utils';
import { getProductPlaceholder, withFallback } from '@/lib/placeholders';
import { createCustomerOrder, validateCoupon } from '@/lib/commerce';
import { useToast } from '@/hooks/use-toast';
import { useSeoMeta } from '@/hooks/use-seo';
import { ManualPaymentDetails } from '@/components/payments/ManualPaymentDetails';
import { CustomerPaymentMethods } from '@/components/customer/CustomerPaymentMethods';
import { initiateCustomerPayment } from '@/lib/customer-payments';
import { navigateToPaymentUrl } from '@/lib/safe-redirect';
import { supabase } from '@/lib/supabase';
import { isProductPurchasable, getProductAvailableStock } from '@/lib/product-commerce';
import type { CartItem, Product } from '@/lib/types';

interface FormData {
  name: string;
  email: string;
  phone: string;
  notes: string;
  deliveryAddress: string;
}

interface FormErrors {
  name?: string;
  email?: string;
  phone?: string;
  deliveryAddress?: string;
}

interface AppliedCoupon {
  id: string;
  code: string;
  type: 'percentage' | 'fixed';
  value: number;
  discountAmount: number;
}

export default function Cart() {
  const tax = useTaxSettings();
  useSeoMeta('cart', null, { breadcrumbs: [{ label: 'Materials Shop', href: '/shop' }, { label: 'Shopping Cart' }], noIndex: true });
  const { items, removeFromCart, updateQuantity, clearCart, replaceItems, totalPrice } = useCart();
  const [cartNotices, setCartNotices] = useState<string[]>([]);
  const reconciled = useRef(false);

  // A saved cart is a snapshot. Before the shopper pays, refresh price, stock and availability from the
  // live catalogue so the totals shown here match what the server will charge, and nothing that has since
  // sold out or been withdrawn reaches checkout.
  useEffect(() => {
    if (reconciled.current || items.length === 0) return;
    reconciled.current = true;
    const ids = Array.from(new Set(items.map((item) => item.product.id)));
    void (async () => {
      try {
        const { data, error } = await supabase
          .from('products')
          .select('*, category:categories(*), brand:product_brands(*), variants:product_variants(*)')
          .in('id', ids)
          .eq('is_active', true);
        if (error) throw error;
        const live = new Map(((data as Product[] | null) ?? []).map((product) => [product.id, product]));
        // An empty answer for a non-empty cart is more likely a transient read problem than a catalogue wipe-out.
        // Only act when the catalogue answered with at least one of the products in this cart.
        if (live.size === 0) return;
        const notices: string[] = [];
        const next: CartItem[] = [];
        for (const item of items) {
          const product = live.get(item.product.id);
          const variant = item.variant ? product?.variants?.find((candidate) => candidate.id === item.variant?.id) : undefined;
          if (!product || (item.variant && !variant) || !isProductPurchasable(product, variant)) {
            notices.push(`${item.product.name}${item.variant ? ` (${item.variant.variant_name})` : ''} is no longer available and was removed from your cart.`);
            continue;
          }
          const available = getProductAvailableStock(product, variant);
          const quantity = Math.min(item.quantity, Math.max(1, Math.floor(available)));
          if (quantity < item.quantity) notices.push(`Only ${quantity} of ${product.name} ${quantity === 1 ? 'is' : 'are'} in stock, so the quantity was adjusted.`);
          next.push({ product, variant, quantity });
        }
        const changed = next.length !== items.length || next.some((item, index) => {
          const old = items[index];
          return !old || old.quantity !== item.quantity || old.product.price !== item.product.price || old.product.sale_price !== item.product.sale_price || old.variant?.price_adjustment !== item.variant?.price_adjustment || old.variant?.sale_price !== item.variant?.sale_price;
        });
        if (changed) {
          if (!notices.length) notices.push('Prices in your cart were refreshed to match the current catalogue.');
          replaceItems(next);
          setCartNotices(notices);
        }
      } catch {
        // Offline or catalogue unreachable: keep the saved cart; the server still validates price and stock at checkout.
      }
    })();
  }, [items, replaceItems]);
  const { zones } = useDeliveryZones();
  const [, setLocation] = useLocation();
  const { toast } = useToast();
  const [form, setForm] = useState<FormData>({
    name: '',
    email: '',
    phone: '',
    notes: '',
    deliveryAddress: '',
  });
  const [errors, setErrors] = useState<FormErrors>({});
  const [submitting, setSubmitting] = useState(false);
  const [checkoutIdempotencyKey, setCheckoutIdempotencyKey] = useState(() => {
    try {
      const existing = window.localStorage.getItem('topline-checkout-idempotency-key');
      if (existing && /^[0-9a-f-]{36}$/i.test(existing)) return existing;
      const next = crypto.randomUUID();
      window.localStorage.setItem('topline-checkout-idempotency-key', next);
      return next;
    } catch { return crypto.randomUUID(); }
  });
  const [paymentMethod, setPaymentMethod] = useState<'mpesa' | 'bank_transfer' | 'card' | null>(null);
  const [paymentGatewayKey, setPaymentGatewayKey] = useState<string | null>(null);

  const [selectedZoneId, setSelectedZoneId] = useState<string>('');
  const [couponCode, setCouponCode] = useState('');
  const [appliedCoupon, setAppliedCoupon] = useState<AppliedCoupon | null>(null);
  const [couponError, setCouponError] = useState('');
  const [validatingCoupon, setValidatingCoupon] = useState(false);

  const selectedZone = zones.find((z) => z.id === selectedZoneId);
  const deliveryCharge = useMemo(() => {
    if (!selectedZone) return 0;
    if (selectedZone.free_delivery_minimum != null && totalPrice >= selectedZone.free_delivery_minimum) return 0;
    return selectedZone.base_charge || 0;
  }, [selectedZone, totalPrice]);

  // A coupon is validated against a specific subtotal. Any cart edit invalidates it.
  useEffect(() => {
    if (appliedCoupon) {
      setAppliedCoupon(null);
      setCouponError('Your cart changed. Please reapply the coupon to confirm the updated discount.');
    }
  // totalPrice is the subtotal used by the coupon RPC; intentionally revalidate after changes.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [totalPrice]);

  const discountAmount = appliedCoupon?.discountAmount || 0;
  const finalTotal = Math.max(totalPrice + deliveryCharge - discountAmount, 0);

  const handleApplyCoupon = async () => {
    if (!couponCode.trim()) return;
    setValidatingCoupon(true);
    setCouponError('');
    try {
      const result = await validateCoupon(couponCode, totalPrice);
      if (!result || !result.valid) {
        setCouponError(result?.error || 'Invalid coupon code');
        setAppliedCoupon(null);
        return;
      }

      setAppliedCoupon({
        id: result.coupon_id ?? '',
        code: couponCode.trim().toUpperCase(),
        type: result.discount_type ?? 'fixed',
        value: result.discount_value ?? 0,
        discountAmount: result.discount_amount ?? 0,
      });
      toast({ title: 'Coupon applied', description: `You saved ${formatKES(result.discount_amount ?? 0)}` });
    } catch {
      setCouponError('Could not validate coupon right now. Please try again.');
    } finally {
      setValidatingCoupon(false);
    }
  };

  const removeCoupon = () => {
    setAppliedCoupon(null);
    setCouponCode('');
    setCouponError('');
  };

  const validate = (): boolean => {
    const e: FormErrors = {};
    if (!form.name.trim()) e.name = 'Name is required';
    if (!form.email.trim()) e.email = 'Email is required';
    else if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(form.email)) e.email = 'Invalid email';
    if (!form.phone.trim()) e.phone = 'Phone is required';
    if (selectedZoneId && !form.deliveryAddress.trim()) {
      e.deliveryAddress = 'Enter a delivery address or nearby landmark for the selected delivery area';
    }
    setErrors(e);
    return Object.keys(e).length === 0;
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (submitting) return;
    if (!validate()) return;
    if (!items.length) { toast({ title: 'Your cart is empty', description: 'Add products before checking out.', variant: 'destructive' }); return; }
    if (!paymentMethod || !paymentGatewayKey) { toast({ title: 'Choose an available payment method', description: 'Select a payment option that is currently available before placing the order.', variant: 'destructive' }); return; }

    // M-Pesa STK push only accepts whole shillings. Catch this before an order is created, otherwise the buyer
    // would be left with a saved order whose M-Pesa payment can never start.
    if (paymentMethod === 'mpesa' && !isWholeShillingAmount(finalTotal)) {
      toast({ title: 'M-Pesa needs a whole-shilling total', description: `Your total is ${formatKES(finalTotal)}, which includes cents. Please pay by card or bank transfer, or contact us to adjust the order.`, variant: 'destructive' });
      return;
    }

    setSubmitting(true);
    try {
      // Reuse the retry key only for an identical checkout (see resolveCheckoutKey): a changed cart,
      // zone, coupon or contact detail must never be answered with a stale, previously created order.
      const checkoutKey = resolveCheckoutKey(
        checkoutIdempotencyKey,
        checkoutFingerprint({
          lines: items.map((item) => ({ productId: item.product.id, variantId: item.variant?.id, quantity: item.quantity })),
          deliveryZoneId: selectedZoneId, couponId: appliedCoupon?.id, email: form.email, phone: form.phone, deliveryAddress: form.deliveryAddress, customerName: form.name, notes: form.notes, paymentMethod,
        }),
        window.localStorage,
      );
      if (checkoutKey !== checkoutIdempotencyKey) setCheckoutIdempotencyKey(checkoutKey);

      // Places the customer + order + order_items atomically via a
      // SECURITY DEFINER RPC. This lets an anonymous shopper check out
      // without needing SELECT/UPDATE/DELETE rights on customer data,
      // which is enforced by RLS everywhere else in the database.
      // The database recalculates prices, delivery and coupon discounts
      // inside the transaction. Client totals are display-only.
      const result = await createCustomerOrder({
        name: form.name,
        email: form.email,
        phone: form.phone,
        notes: form.notes,
        items: items.map((item) => ({
          product_id: item.product.id,
          product_name: item.product.name,
          quantity: item.quantity,
          variant_id: item.variant?.id || null,
        })),
        couponId: appliedCoupon?.id || null,
        deliveryZoneId: selectedZoneId || null,
        deliveryAddress: form.deliveryAddress || null,
        paymentMethod,
        idempotencyKey: checkoutKey,
      });

      const orderId = result.order_id;
      if (!orderId) throw new Error('Order was created without an order reference');
      // Manual payment only needs the order: if the payment service is unreachable the order must not be lost,
      // the buyer is taken to the confirmation page, which shows how to pay and the order number.
      let payment: Awaited<ReturnType<typeof initiateCustomerPayment>> | null = null;
      try { payment = await initiateCustomerPayment({ targetType: 'order', targetId: orderId, email: form.email.trim(), phone: form.phone.trim(), paymentMethod, gatewayKey: paymentGatewayKey, idempotencyKey: `checkout-payment:${checkoutKey}:${paymentGatewayKey}`, returnUrl: `${window.location.origin}/payment-return` }); } catch (paymentError) { if (paymentMethod !== 'bank_transfer') throw new Error(`Your order was saved, but the payment could not be started: ${paymentError instanceof Error ? paymentError.message : 'please try again'}. Press Place order again to retry — you will not be charged twice or get a duplicate order.`); }

      // Stash a summary for the confirmation page to display. We don't
      // grant anon a SELECT policy on `orders` (it would let anyone read
      // any order by guessing/enumerating IDs), so this is the safe way
      // to show a real receipt right after checkout without a server
      // round-trip that RLS would block anyway.
      try {
        sessionStorage.setItem(
          `order_summary_${orderId}`,
          JSON.stringify({
            items: items.map((item) => ({
              name: item.variant ? `${item.product.name} — ${item.variant.variant_name}` : item.product.name,
              quantity: item.quantity,
              price: item.variant
                ? (item.variant.sale_price ?? item.product.price + (item.variant.price_adjustment || 0))
                : (item.product.sale_price ?? item.product.price),
            })),
            subtotal: result.subtotal ?? totalPrice,
            deliveryCharge: result.delivery_charge ?? deliveryCharge,
            discountAmount: result.discount_amount ?? discountAmount,
            total: result.total ?? finalTotal,
            deliveryZoneName: selectedZone?.zone_name || null,
            deliveryAddress: form.deliveryAddress || null,
            orderNumber: result.order_number ?? null,
            paymentAttemptId: payment?.attempt_id ?? null,
            paymentAccessToken: payment?.access_token ?? null,
            paymentMethod,
            paymentGatewayKey,
            paymentMessage: payment?.message ?? null,
            bankInstructions: payment?.instructions ?? null,
            checkoutUrl: payment?.checkout_url ?? null,
            savedAt: Date.now(),
          })
        );
      } catch {
        // sessionStorage can fail in private browsing on some browsers -
        // non-critical, the confirmation page just falls back to the
        // generic message if the summary isn't there.
      }

      // Rotate the checkout key only after the server has returned a recoverable payment attempt.
      // If the browser closes before this point, the same cart/order idempotency key can safely resume.
      const nextCheckoutKey = crypto.randomUUID();
      setCheckoutIdempotencyKey(nextCheckoutKey);
      try { window.localStorage.setItem('topline-checkout-idempotency-key', nextCheckoutKey); window.localStorage.removeItem(CHECKOUT_FINGERPRINT_STORAGE); } catch { /* storage may be unavailable */ }
      clearCart();
      if (!payment) { setLocation(`/order-confirmation/${encodeURIComponent(orderId)}`); } else if (payment.checkout_url) { navigateToPaymentUrl(payment.checkout_url); } else { setLocation(`/payment-return?attempt_id=${encodeURIComponent(payment.attempt_id)}&access_token=${encodeURIComponent(payment.access_token)}`); }
    } catch (error) {
      const message = error instanceof Error ? error.message : 'Something went wrong. Please try again.';
      toast({
        title: message.startsWith('Your order was saved') ? 'Payment not started' : 'Order Failed',
        description: message,
        variant: 'destructive',
      });
    } finally {
      setSubmitting(false);
    }
  };

  if (items.length === 0) {
    return (
      <CustomerLayout>
        <Breadcrumbs items={[{ label: 'Materials Shop', href: '/shop' }, { label: 'Shopping Cart' }]} />
        <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 py-12 lg:py-20">
          <div className="text-center rounded-3xl border border-slate-200 bg-white px-6 py-14 shadow-sm">
            <div className="w-16 h-16 bg-gray-100 rounded-full flex items-center justify-center mx-auto mb-6">
              <ShoppingCart className="w-8 h-8 text-gray-400" />
            </div>
            <h1 className="font-display text-3xl font-bold tracking-tight text-[#0C2D57] mb-4">
              Your cart is empty
            </h1>
            <p className="text-gray-500 mb-8">
              Add some products to get started with your order.
            </p>
            <Link href="/shop" className="btn-primary">
              Browse Products
            </Link>
          </div>
        </div>
      </CustomerLayout>
    );
  }

  return (
    <CustomerLayout>
      <Breadcrumbs items={[{ label: 'Materials Shop', href: '/shop' }, { label: 'Shopping Cart' }]} />
      <div className="min-h-screen bg-slate-50/80">
        <div className="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 py-8 lg:py-12">
          <Link
            href="/shop"
            className="inline-flex items-center gap-2 text-sm text-gray-600 hover:text-gray-900 mb-8"
          >
            <ArrowLeft className="w-4 h-4" />
            Continue Shopping
          </Link>

          <div className="grid grid-cols-1 gap-6 lg:grid-cols-3 lg:gap-8">
            {/* Cart Items */}
            <div className="min-w-0 lg:col-span-2">
              <h1 className="font-display text-2xl sm:text-3xl font-bold tracking-tight text-[#0C2D57] mb-6">
                Your Cart ({items.length} {items.length === 1 ? 'item' : 'items'})
              </h1>

              {cartNotices.length > 0 && (
                <div role="status" className="mb-4 rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-900">
                  <ul className="list-disc space-y-1 pl-5">{cartNotices.map((notice) => <li key={notice}>{notice}</li>)}</ul>
                </div>
              )}
              <div className="space-y-4">
                {items.map((item) => (
                  <div key={`${item.product.id}:${item.variant?.id || 'base'}`} className="bg-white rounded-xl p-4 sm:p-6 border border-gray-200">
                    <div className="flex gap-3 sm:gap-4">
                      <Link href={`/product/${item.product.slug}`} className="flex-shrink-0">
                        <div className="w-20 h-20 sm:w-32 sm:h-32 rounded-lg overflow-hidden bg-gray-100">
                          <img
                            src={withFallback(item.product.image_url, getProductPlaceholder(item.product.category?.slug || item.product.category?.name))}
                            alt={item.product.name}
                            loading="lazy"
                            className="w-full h-full object-cover"
                          />
                        </div>
                      </Link>
                      <div className="flex-1 min-w-0">
                        <Link
                          href={`/product/${item.product.slug}`}
                          className="font-semibold text-gray-900 hover:text-primary-600 line-clamp-2 break-words [overflow-wrap:anywhere]"
                        >
                          {item.product.name}
                        </Link>
                        <p className="text-sm text-gray-500 mt-1">
                          {formatKES(item.variant ? (item.variant.sale_price ?? item.product.price + (item.variant.price_adjustment || 0)) : (item.product.sale_price ?? item.product.price))} / {item.product.unit}
                        </p>
                        {item.variant && <p className="text-xs text-gray-500 mt-1">Option: {item.variant.variant_name}</p>}
                        <div className="mt-3 flex flex-wrap items-center gap-x-3 gap-y-2 sm:mt-4 sm:gap-4">
                          <div className="flex items-center border border-gray-300 rounded-lg">
                            <button
                              onClick={() => updateQuantity(item.product.id, item.quantity - 1, item.variant)}
                              type="button" aria-label={`Decrease ${item.product.name} quantity`} className="p-2 text-gray-600 hover:text-gray-900 hover:bg-gray-50"
                            >
                              <Minus className="w-4 h-4" />
                            </button>
                            <span className="w-10 text-center text-sm font-medium">
                              {item.quantity}
                            </span>
                            <button
                              onClick={() => updateQuantity(item.product.id, item.quantity + 1, item.variant)}
                              disabled={item.quantity >= getProductAvailableStock(item.product, item.variant)}
                              type="button" aria-label={`Increase ${item.product.name} quantity`}
                              className="p-2 text-gray-600 hover:text-gray-900 hover:bg-gray-50 disabled:cursor-not-allowed disabled:opacity-40"
                            >
                              <Plus className="w-4 h-4" />
                            </button>
                          </div>
                          <p className="font-semibold text-gray-900 tabular-nums">
                            {formatKES((item.variant ? (item.variant.sale_price ?? item.product.price + (item.variant.price_adjustment || 0)) : (item.product.sale_price ?? item.product.price)) * item.quantity)}
                          </p>
                          <button
                            onClick={() => removeFromCart(item.product.id, item.variant)}
                            type="button" aria-label={`Remove ${item.product.name} from cart`} className="p-2 text-red-500 hover:text-red-700 hover:bg-red-50 rounded-lg ml-auto"
                          >
                            <Trash2 className="w-4 h-4" />
                          </button>
                        </div>
                      </div>
                    </div>
                  </div>
                ))}
              </div>
            </div>

            {/* Checkout Form */}
            <div className="min-w-0 lg:col-span-1">
              <div className="bg-white rounded-2xl p-4 sm:p-6 border border-slate-200 shadow-sm lg:sticky lg:top-24">
                <h2 className="font-display text-lg font-bold text-gray-900 mb-4">
                  Order Summary
                </h2>

                <div className="space-y-3 pb-4 border-b border-gray-200">
                  {items.map((item) => {
                    const unitPrice = item.variant
                      ? (item.variant.sale_price ?? item.product.price + (item.variant.price_adjustment || 0))
                      : (item.product.sale_price ?? item.product.price);
                    return (
                      <div key={`${item.product.id}:${item.variant?.id || 'base'}`} className="flex justify-between text-sm">
                        <span className="text-gray-600">
                          {item.product.name}{item.variant ? ` — ${item.variant.variant_name}` : ''} x {item.quantity}
                        </span>
                        <span className="font-medium">{formatKES(unitPrice * item.quantity)}</span>
                      </div>
                    );
                  })}
                </div>

                {/* Delivery Zone */}
                {zones.length > 0 && (
                  <div className="py-4 border-b border-gray-200">
                    <label className="text-sm font-medium text-gray-700 mb-2 flex items-center gap-2">
                      <Truck className="w-4 h-4" /> Delivery Area
                    </label>
                    <select
                      value={selectedZoneId}
                      onChange={(e) => setSelectedZoneId(e.target.value)}
                      className="input text-sm" aria-label="Delivery area"
                    >
                      <option value="">Select your area (optional)</option>
                      {zones.map((zone) => (
                        <option key={zone.id} value={zone.id}>
                          {zone.zone_name} - {zone.base_charge ? formatKES(zone.base_charge) : 'Free'}
                          {zone.estimated_days ? ` (${zone.estimated_days})` : ''}
                        </option>
                      ))}
                    </select>
                    {selectedZone && (
                      <input
                        type="text"
                        value={form.deliveryAddress}
                        onChange={(e) => {
                          setForm({ ...form, deliveryAddress: e.target.value });
                          if (errors.deliveryAddress) setErrors((current) => ({ ...current, deliveryAddress: undefined }));
                        }}
                        placeholder="Delivery address / landmark *"
                        className={`input text-sm mt-2 ${errors.deliveryAddress ? 'border-red-500' : ''}`}
                        aria-label="Delivery address or landmark"
                        aria-required="true"
                        aria-invalid={Boolean(errors.deliveryAddress)}
                      />
                    )}
                    {selectedZone && errors.deliveryAddress && (
                      <p className="text-red-500 text-xs mt-1" role="alert">{errors.deliveryAddress}</p>
                    )}
                    {selectedZone && !errors.deliveryAddress && (
                      <p className="text-xs text-gray-500 mt-1">Required when a delivery area is selected.</p>
                    )}
                  </div>
                )}

                {/* Coupon */}
                <div className="py-4 border-b border-gray-200">
                  {appliedCoupon ? (
                    <div className="flex items-center justify-between bg-green-50 text-green-700 rounded-lg px-3 py-2 text-sm">
                      <span className="flex items-center gap-1.5">
                        <Tag className="w-4 h-4" /> {appliedCoupon.code} applied
                      </span>
                      <button onClick={removeCoupon}><X className="w-4 h-4" /></button>
                    </div>
                  ) : (
                    <div>
                      <label className="text-sm font-medium text-gray-700 mb-2 flex items-center gap-2">
                        <Tag className="w-4 h-4" /> Coupon Code
                      </label>
                      <div className="flex gap-2">
                        <input
                          type="text"
                          value={couponCode}
                          onChange={(e) => setCouponCode(e.target.value)}
                          placeholder="Enter code"
                          className="input text-sm flex-1" aria-label="Coupon code"
                        />
                        <button
                          type="button"
                          onClick={handleApplyCoupon}
                          disabled={validatingCoupon || !couponCode.trim()}
                          className="btn-secondary text-sm px-4"
                        >
                          {validatingCoupon ? '...' : 'Apply'}
                        </button>
                      </div>
                      {couponError && <p className="text-red-500 text-xs mt-1">{couponError}</p>}
                    </div>
                  )}
                </div>

                <div className="py-4 border-b border-gray-200">
                  <MoneyBreakdown rows={orderBreakdownRows({ subtotal: totalPrice, deliveryCharge, discountAmount, total: finalTotal }, tax)} />
                </div>

                <form onSubmit={handleSubmit} className="mt-6 space-y-4">
                  <h3 className="font-semibold text-gray-900">Your Details</h3>

                  <div>
                    <label className="block text-sm font-medium text-gray-700 mb-1">
                      Full Name *
                    </label>
                    <input
                      type="text"
                      value={form.name}
                      onChange={(e) => setForm({ ...form, name: e.target.value })}
                      className={`input ${errors.name ? 'border-red-500' : ''}`}
                      placeholder="John Doe"
                    />
                    {errors.name && (
                      <p className="text-red-500 text-xs mt-1">{errors.name}</p>
                    )}
                  </div>

                  <div>
                    <label className="block text-sm font-medium text-gray-700 mb-1">
                      Email *
                    </label>
                    <input
                      type="email"
                      value={form.email}
                      onChange={(e) => setForm({ ...form, email: e.target.value })}
                      className={`input ${errors.email ? 'border-red-500' : ''}`}
                      placeholder="john@example.com"
                    />
                    {errors.email && (
                      <p className="text-red-500 text-xs mt-1">{errors.email}</p>
                    )}
                  </div>

                  <div>
                    <label className="block text-sm font-medium text-gray-700 mb-1">
                      Phone *
                    </label>
                    <input
                      type="tel"
                      value={form.phone}
                      onChange={(e) => setForm({ ...form, phone: e.target.value })}
                      className={`input ${errors.phone ? 'border-red-500' : ''}`}
                      placeholder="+254 7XX XXX XXX"
                    />
                    {errors.phone && (
                      <p className="text-red-500 text-xs mt-1">{errors.phone}</p>
                    )}
                  </div>

                  <div>
                    <CustomerPaymentMethods context="checkout" value={paymentMethod} gatewayValue={paymentGatewayKey} onChange={setPaymentMethod} onGatewayChange={setPaymentGatewayKey} />
                    {paymentMethod === 'bank_transfer' && <div className="mt-4"><ManualPaymentDetails amount={finalTotal} /></div>}
                  </div>

                  <div>
                    <label className="block text-sm font-medium text-gray-700 mb-1">
                      Notes (optional)
                    </label>
                    <textarea
                      value={form.notes}
                      onChange={(e) => setForm({ ...form, notes: e.target.value })}
                      className="input min-h-[80px] resize-none"
                      placeholder="Special instructions..."
                    />
                  </div>

                  <button
                    type="submit"
                    disabled={submitting}
                    className="btn-primary w-full"
                  >
                    {submitting ? 'Processing...' : `Place Order - ${formatKES(finalTotal)}`}
                  </button>

                  <p className="text-xs text-gray-500 text-center">
                    We'll contact you to confirm your order and arrange delivery.
                  </p>
                </form>
              </div>
            </div>
          </div>
        </div>
      </div>
    </CustomerLayout>
  );
}
