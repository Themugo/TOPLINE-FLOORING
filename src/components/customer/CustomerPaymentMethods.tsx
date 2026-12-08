import { useEffect, useRef, useState } from 'react';
import { CreditCard, Landmark, Smartphone, ShieldCheck } from 'lucide-react';
import { getCustomerPaymentMethods, type CustomerPaymentContext, type CustomerPaymentGateway } from '@/lib/payment-gateways';

const icons = { 'mobile-money': Smartphone, card: CreditCard, bank: Landmark } as const;

export function CustomerPaymentMethods({ context, value, gatewayValue, onChange, onGatewayChange }: { context: CustomerPaymentContext; value: string | null; gatewayValue?: string | null; onChange: (method: 'mpesa'|'card'|'bank_transfer') => void; onGatewayChange?: (gatewayKey: string) => void }) {
  const [methods, setMethods] = useState<CustomerPaymentGateway[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  // Bumped by "Retry payment options" so a temporary failure never leaves the customer stuck at checkout.
  const [retryNonce, setRetryNonce] = useState(0);
  // Latest props for the load effect, which must re-run only when the payment context changes.
  const latest = useRef({ value, gatewayValue, onChange, onGatewayChange });
  latest.current = { value, gatewayValue, onChange, onGatewayChange };

  useEffect(() => { let active = true; setLoading(true); setError(''); getCustomerPaymentMethods(context).then(rows => { if (!active) return; setMethods(rows); const current = latest.current; if (rows[0] && (!current.value || (current.gatewayValue && !rows.some((row) => row.gateway_key === current.gatewayValue)))) { current.onChange(rows[0].payment_method); current.onGatewayChange?.(rows[0].gateway_key); } }).catch(() => { if (active) setError('Payment options are temporarily unavailable. Please try again.'); }).finally(() => active && setLoading(false)); return () => { active = false; }; }, [context, retryNonce]);

  if (loading) return <div className="rounded-xl border p-4 text-sm text-muted-foreground">Loading secure payment options…</div>;
  if (error) return <div role="alert" className="rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-800"><p>{error}</p><button type="button" className="mt-3 rounded-md border border-amber-300 bg-white px-3 py-1.5 text-sm font-medium text-amber-900 hover:bg-amber-100 focus:outline-none focus-visible:ring-2 focus-visible:ring-amber-500" onClick={() => setRetryNonce((n) => n + 1)}>Retry payment options</button></div>;
  if (!methods.length) return <div className="rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-800">Online payment is not currently available. Please contact Topline for payment instructions.</div>;

  return <div className="space-y-3"><div className="flex items-center gap-2 text-sm font-semibold"><ShieldCheck className="h-4 w-4"/> Secure payment options</div>{methods.map(method => { const Icon = icons[method.icon_key as keyof typeof icons] || CreditCard; return <label key={method.gateway_key} className={`flex cursor-pointer items-start gap-3 rounded-xl border p-4 transition ${value === method.payment_method ? 'border-primary bg-primary/5' : 'hover:bg-muted/40'}`}><input type="radio" name={`payment-${context}`} className="mt-1" checked={gatewayValue !== undefined ? gatewayValue === method.gateway_key : value === method.payment_method} onChange={() => { onChange(method.payment_method); onGatewayChange?.(method.gateway_key); }}/><Icon className="mt-0.5 h-5 w-5"/><span><span className="block font-medium">{method.display_name}</span>{method.customer_description && <span className="block text-xs text-muted-foreground mt-1">{method.customer_description}</span>}</span></label>; })}</div>;
}
