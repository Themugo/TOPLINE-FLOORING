import { useCallback, useEffect, useRef, useState } from 'react';
import { CustomerLayout } from '@/components/layout/CustomerLayout';
import { CustomerPaymentMethods } from '@/components/customer/CustomerPaymentMethods';
import { initiateCustomerPayment } from '@/lib/customer-payments';
import { navigateToPaymentUrl } from '@/lib/safe-redirect';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { CheckCircle2, Clock, FileText, LogOut, Package, RefreshCw, ShieldCheck, Truck } from 'lucide-react';
import { supabase, isSupabaseConfigured } from '@/lib/supabase';
import { confirmEmailLink, friendlyAuthError, isRecoveryLink, isUnverifiedEmailError, readAuthLinkProblem, readEmailLinkToken, type EmailLinkType, registerCustomerAccount, requestCustomerMagicLink, requestCustomerPasswordReset, resendCustomerVerification, signInCustomer, signOutCustomer, updateCustomerPassword } from '@/lib/customer-portal';
import { errorMessage } from '@/lib/db';
import { getCustomerPortal360, claimCustomerPortalAccess, isPortalAccessMissing, respondToCustomerQuotation, QUOTATION_OPEN_STATUSES, type QuotationResponseAction, type CustomerPortal360Data } from '@/lib/customer-portal-360';
import { getCustomerJourney, type CustomerJourneyEvent } from '@/lib/customer-journey';
import { PaymentAccountsList } from '@/components/payments/PaymentAccountsList';
import { getCustomerPaymentAccounts, type CustomerPaymentAccount } from '@/lib/payment-accounts';
import { useSeoMeta } from '@/hooks/use-seo';
import { telHref, formatKES, isWholeShillingAmount } from '@/lib/utils';
import { useSiteSettings } from '@/hooks/use-data';
import { createServiceCase } from '@/lib/service-cases';
import { submitServiceCaseFeedback } from '@/lib/service-quality-360';
import { getCustomerPortalDocuments, getCustomerProjectDocuments, createCustomerProjectDocumentUrl, getCustomerPortalDocumentUrl, getCustomerPortalPreferences, updateCustomerNotificationPreferences, getCustomerCommunicationsSelfService360, type CustomerNotificationPreferences, type CustomerPortalDocument, type CustomerProjectDocument, type CustomerCommunicationTimelineItem } from '@/lib/customer-self-service';

type PortalRecord =
  | { type: 'quotation'; value: CustomerPortal360Data['quotations'][number] }
  | { type: 'order'; value: CustomerPortal360Data['orders'][number] }
  | { type: 'project'; value: CustomerPortal360Data['projects'][number] }
  | { type: 'invoice'; value: CustomerPortal360Data['invoices'][number] };

const orderIcon = (status: string) => {
  if (['completed', 'delivered'].includes(status)) return <CheckCircle2 className="h-5 w-5" />;
  if (['processing', 'confirmed'].includes(status)) return <Truck className="h-5 w-5" />;
  return <Clock className="h-5 w-5" />;
};

function SignIn() {
  const [mode, setMode] = useState<'signin' | 'register'>('signin');
  const [signInMethod, setSignInMethod] = useState<'password' | 'link'>('password');
  const [email, setEmail] = useState('');
  const [name, setName] = useState('');
  const [phone, setPhone] = useState('');
  const [company, setCompany] = useState('');
  const [marketingEmailOptIn, setMarketingEmailOptIn] = useState(false);
  const [password, setPassword] = useState('');
  const [sent, setSent] = useState(false);
  const [registered, setRegistered] = useState(false);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [unverified, setUnverified] = useState(false);
  const [resendNote, setResendNote] = useState<string | null>(null);
  const [resendCooldown, setResendCooldown] = useState(0);
  const [forgot, setForgot] = useState(false);
  const [resetSent, setResetSent] = useState(false);
  const [linkProblem] = useState<string | null>(() => readAuthLinkProblem());
  useEffect(() => {
    if (linkProblem) window.history.replaceState(null, '', window.location.pathname);
  }, [linkProblem]);
  useEffect(() => {
    if (resendCooldown <= 0) return;
    const timer = setTimeout(() => setResendCooldown((c) => c - 1), 1000);
    return () => clearTimeout(timer);
  }, [resendCooldown]);
  const resend = async () => {
    setResendNote(null);
    try {
      await resendCustomerVerification(email);
      setResendNote('A new verification link is on its way. It can take a minute to arrive, so check your spam folder too.');
      setResendCooldown(60);
    } catch (err) { setResendNote(friendlyAuthError(err)); }
  };
  const submitReset = async (e: React.FormEvent) => {
    e.preventDefault(); setLoading(true); setError(null);
    try {
      await requestCustomerPasswordReset(email);
      setResetSent(true);
    } catch (err) { setError(friendlyAuthError(err)); }
    finally { setLoading(false); }
  };
  const submit = async (e: React.FormEvent) => {
    e.preventDefault(); setLoading(true); setError(null); setUnverified(false); setResendNote(null);
    try {
      if (mode === 'register') {
        const result = await registerCustomerAccount({ name, email, phone, company, password, marketingEmailOptIn });
        setRegistered(!result.session);
      } else if (signInMethod === 'password') {
        await signInCustomer(email, password);
      } else {
        await requestCustomerMagicLink(email);
        setSent(true);
      }
    } catch (err) { setError(friendlyAuthError(err)); setUnverified(isUnverifiedEmailError(err)); }
    finally { setLoading(false); }
  };
  if (resetSent) return (
    <section className="min-h-[65vh] bg-slate-50/80 py-16 md:py-20"><div className="container mx-auto max-w-md px-6"><Card className="rounded-2xl border-slate-200 shadow-sm"><CardContent className="p-8 text-center space-y-3"><CheckCircle2 className="mx-auto h-10 w-10 text-green-600" /><h2 className="font-semibold">Check your email</h2><p className="text-sm text-muted-foreground">If an account exists for <strong>{email}</strong>, we have sent a link to choose a new password. It can take a minute to arrive, so check your spam folder too.</p><Button variant="outline" onClick={() => { setResetSent(false); setForgot(false); }}>Back to sign in</Button></CardContent></Card></div></section>
  );
  if (forgot) return (
    <section className="min-h-[65vh] bg-slate-50/80 py-16 md:py-20"><div className="container mx-auto max-w-md px-6"><Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader className="text-center"><ShieldCheck className="mx-auto mb-3 h-8 w-8 text-primary" /><CardTitle>Reset your password</CardTitle><p className="text-sm text-muted-foreground">Enter the email address you registered with and we will send you a link to choose a new password.</p></CardHeader><CardContent><form onSubmit={submitReset} className="space-y-4"><div><Label htmlFor="portal-reset-email">Email address</Label><Input id="portal-reset-email" type="email" required autoComplete="email" value={email} onChange={e => setEmail(e.target.value)} placeholder="you@company.co.ke" /></div>{error && <p className="text-sm text-destructive" role="alert">{error}</p>}<Button className="w-full" disabled={loading || !isSupabaseConfigured}>{loading ? 'Please wait…' : 'Email me a reset link'}</Button><Button type="button" variant="ghost" className="w-full" onClick={() => { setForgot(false); setError(null); }}>Back to sign in</Button></form></CardContent></Card></div></section>
  );
  if (sent || registered) return (
    <section className="min-h-[65vh] bg-slate-50/80 py-16 md:py-20"><div className="container mx-auto max-w-md px-6"><Card className="rounded-2xl border-slate-200 shadow-sm"><CardContent className="p-8 text-center space-y-3"><CheckCircle2 className="mx-auto h-10 w-10 text-green-600" /><h2 className="font-semibold">{registered ? 'Check your email to finish registration' : 'Check your email'}</h2><p className="text-sm text-muted-foreground">{registered ? <>We sent a verification link to <strong>{email}</strong>. Open the link in that email to verify your address, then return here to access your customer dashboard. The link can be used once; if it says it has expired (some work email filters open links first), request a new one below.</> : <>We sent a secure sign-in link to <strong>{email}</strong>.</>}</p>{registered && <div className="space-y-2"><p className="text-xs text-muted-foreground">Nothing arrived? Check your spam folder or resend it. If you already have an account, go back and sign in or request a sign-in link instead.</p><Button type="button" variant="secondary" disabled={resendCooldown > 0} onClick={resend}>{resendCooldown > 0 ? `Resend available in ${resendCooldown}s` : 'Resend verification email'}</Button>{resendNote && <p role="status" className="text-xs text-muted-foreground">{resendNote}</p>}</div>}<Button variant="outline" onClick={() => { setSent(false); setRegistered(false); setMode('signin'); }}>Back to sign in</Button></CardContent></Card></div></section>
  );
  return (
    <section className="min-h-[65vh] bg-slate-50/80 py-16 md:py-20"><div className="container mx-auto max-w-md px-6"><Card className="rounded-2xl border-slate-200 shadow-sm">
      <CardHeader className="text-center"><ShieldCheck className="mx-auto mb-3 h-8 w-8 text-primary" /><CardTitle as="h1">{mode === 'register' ? 'Create your customer account' : 'Customer Portal'}</CardTitle><p className="text-sm text-muted-foreground">{mode === 'register' ? 'Create a secure account to track quotations, orders, projects and invoices.' : 'Access your quotations and orders securely.'}</p></CardHeader>
      <CardContent>{linkProblem && <p role="alert" className="mb-4 rounded-md border border-amber-300 bg-amber-50 p-3 text-sm text-amber-900">{linkProblem}</p>}<form onSubmit={submit} className="space-y-4">
        {mode === 'register' ? <>
          <div><Label htmlFor="portal-name">Full name</Label><Input id="portal-name" autoComplete="name" required value={name} onChange={e=>setName(e.target.value)} /></div>
          <div><Label htmlFor="portal-phone">Phone number</Label><Input id="portal-phone" type="tel" inputMode="tel" autoComplete="tel" required value={phone} onChange={e=>setPhone(e.target.value)} /></div>
          <div><Label htmlFor="portal-company">Company (optional)</Label><Input id="portal-company" value={company} onChange={e=>setCompany(e.target.value)} /></div>
          <div><Label htmlFor="portal-register-email">Email address</Label><Input id="portal-register-email" type="email" autoComplete="email" required value={email} onChange={e=>setEmail(e.target.value)} /></div>
          <div><Label htmlFor="portal-password">Password</Label><Input id="portal-password" type="password" minLength={8} required autoComplete="new-password" value={password} onChange={e=>setPassword(e.target.value)} /><p className="mt-1 text-xs text-muted-foreground">At least 8 characters.</p></div>
          <label className="flex items-start gap-3 rounded-lg border border-slate-200 p-3 text-sm text-slate-700">
            <input id="portal-marketing-email-opt-in" type="checkbox" className="mt-1 h-4 w-4 shrink-0" checked={marketingEmailOptIn} onChange={e=>setMarketingEmailOptIn(e.target.checked)} />
            <span>Yes, send me occasional Topline offers, project inspiration and marketing updates by email. I can unsubscribe at any time. This is optional and is separate from account, quotation and order emails.</span>
          </label>
        </> : <><div><Label htmlFor="portal-email">Email address</Label><Input id="portal-email" type="email" autoComplete="email" required value={email} onChange={e => setEmail(e.target.value)} placeholder="you@company.co.ke" /></div>{signInMethod === 'password' ? <div><Label htmlFor="portal-signin-password">Password</Label><Input id="portal-signin-password" type="password" required autoComplete="current-password" value={password} onChange={e=>setPassword(e.target.value)} /></div> : null}</>}
        {mode === 'signin' && signInMethod === 'password' && <div><Button type="button" variant="link" className="h-auto px-0 py-0 text-sm" onClick={() => { setForgot(true); setError(null); }}>Forgot your password?</Button></div>}
        {mode === 'signin' && <Button type="button" variant="link" className="px-0" onClick={()=>setSignInMethod(signInMethod === 'password' ? 'link' : 'password')}>{signInMethod === 'password' ? 'Use email sign-in link instead' : 'Use password instead'}</Button>}
        {error && <p className="text-sm text-destructive" role="alert">{error}</p>}
        {unverified && <div className="space-y-1"><Button type="button" variant="secondary" size="sm" disabled={resendCooldown > 0} onClick={resend}>{resendCooldown > 0 ? `Resend available in ${resendCooldown}s` : 'Resend verification email'}</Button>{resendNote && <p role="status" className="text-xs text-muted-foreground">{resendNote}</p>}</div>}
        <Button className="w-full" disabled={loading || !isSupabaseConfigured}>{loading ? 'Please wait…' : mode === 'register' ? 'Create account' : signInMethod === 'password' ? 'Sign in' : 'Email me a sign-in link'}</Button>
        <Button type="button" variant="ghost" className="w-full" onClick={() => { setMode(mode === 'register' ? 'signin' : 'register'); setError(null); }}>{mode === 'register' ? 'Already have an account? Sign in' : 'New customer? Create an account'}</Button>
        {!isSupabaseConfigured && <p className="text-xs text-muted-foreground">The customer portal becomes available after the production Supabase environment is configured.</p>}
      </form></CardContent></Card></div></section>
  );
}

function ConfirmEmailLink({ link, onConfirmed }: { link: { tokenHash: string; type: EmailLinkType }; onConfirmed: () => void }) {
  const [working, setWorking] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const copy = {
    signup: { title: 'Confirm your email address', body: 'Press the button to confirm your email and open your TOPLINE customer account.', action: 'Confirm my email' },
    recovery: { title: 'Reset your password', body: 'Press the button to continue and choose a new password.', action: 'Continue' },
    magiclink: { title: 'Sign in to your account', body: 'Press the button to sign in to your TOPLINE customer account.', action: 'Sign me in' },
    email_change: { title: 'Confirm your new email address', body: 'Press the button to confirm the change to your email address.', action: 'Confirm change' },
  }[link.type];
  const confirm = async () => {
    setWorking(true); setError(null);
    try { await confirmEmailLink(link.tokenHash, link.type); onConfirmed(); }
    catch (err) { setError(friendlyAuthError(err)); }
    finally { setWorking(false); }
  };
  return (
    <section className="min-h-[65vh] bg-slate-50/80 py-16 md:py-20"><div className="container mx-auto max-w-md px-6"><Card className="rounded-2xl border-slate-200 shadow-sm">
      <CardHeader className="text-center"><ShieldCheck className="mx-auto mb-3 h-8 w-8 text-primary" /><CardTitle as="h1">{copy.title}</CardTitle><p className="text-sm text-muted-foreground">{copy.body}</p></CardHeader>
      <CardContent className="space-y-3">
        {error && <p className="text-sm text-destructive" role="alert">{error} If the link has expired, go back to sign in and request a new one.</p>}
        <Button className="w-full" disabled={working} onClick={confirm}>{working ? 'Please wait…' : copy.action}</Button>
        {error && <Button variant="outline" className="w-full" onClick={() => { window.history.replaceState(null, '', window.location.pathname); onConfirmed(); }}>Back to sign in</Button>}
      </CardContent>
    </Card></div></section>
  );
}

function SetNewPassword({ onDone }: { onDone: () => void }) {
  const [password, setPassword] = useState('');
  const [confirm, setConfirm] = useState('');
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [done, setDone] = useState(false);
  const submit = async (e: React.FormEvent) => {
    e.preventDefault(); setError(null);
    if (password.length < 8) { setError('Use at least 8 characters.'); return; }
    if (password !== confirm) { setError('The two passwords do not match.'); return; }
    setSaving(true);
    try { await updateCustomerPassword(password); setDone(true); }
    catch (err) { setError(friendlyAuthError(err)); }
    finally { setSaving(false); }
  };
  return (
    <section className="min-h-[65vh] bg-slate-50/80 py-16 md:py-20"><div className="container mx-auto max-w-md px-6"><Card className="rounded-2xl border-slate-200 shadow-sm">
      {done ? <CardContent className="p-8 text-center space-y-3"><CheckCircle2 className="mx-auto h-10 w-10 text-green-600" /><h2 className="font-semibold">Password updated</h2><p className="text-sm text-muted-foreground">Your new password is saved. You are signed in.</p><Button onClick={onDone}>Continue to my account</Button></CardContent> : <>
        <CardHeader className="text-center"><ShieldCheck className="mx-auto mb-3 h-8 w-8 text-primary" /><CardTitle as="h1">Choose a new password</CardTitle><p className="text-sm text-muted-foreground">Enter a new password for your TOPLINE customer account.</p></CardHeader>
        <CardContent><form onSubmit={submit} className="space-y-4">
          <div><Label htmlFor="portal-new-password">New password</Label><Input id="portal-new-password" type="password" required minLength={8} autoComplete="new-password" value={password} onChange={e => setPassword(e.target.value)} /><p className="mt-1 text-xs text-muted-foreground">At least 8 characters.</p></div>
          <div><Label htmlFor="portal-confirm-password">Confirm new password</Label><Input id="portal-confirm-password" type="password" required autoComplete="new-password" value={confirm} onChange={e => setConfirm(e.target.value)} /></div>
          {error && <p className="text-sm text-destructive" role="alert">{error}</p>}
          <Button className="w-full" disabled={saving}>{saving ? 'Saving…' : 'Save new password'}</Button>
        </form></CardContent></>}
    </Card></div></section>
  );
}

let claimInFlight: { userId: string; promise: ReturnType<typeof claimCustomerPortalAccess> } | null = null;

export default function Portal() {
  useSeoMeta('customer-portal', null, { noIndex: true });
  const { settings } = useSiteSettings();
  const [data, setData] = useState<CustomerPortal360Data | null>(null);
  const [paymentAccounts, setPaymentAccounts] = useState<CustomerPaymentAccount[]>([]);
  const [loading, setLoading] = useState(true);
  const [signedIn, setSignedIn] = useState(false);
  const [recovering, setRecovering] = useState(() => isRecoveryLink());
  const [emailLink, setEmailLink] = useState<{ tokenHash: string; type: EmailLinkType } | null>(() => readEmailLinkToken());
  const [authenticatedError, setAuthenticatedError] = useState(false);
  const [selectedRecord, setSelectedRecord] = useState<PortalRecord | null>(null);
  const [invoicePaymentMethod, setInvoicePaymentMethod] = useState<'mpesa'|'card'|'bank_transfer'|null>(null);
  const [orderPaymentMethod, setOrderPaymentMethod] = useState<'mpesa'|'card'|'bank_transfer'|null>(null);
  const [invoicePaymentGatewayKey, setInvoicePaymentGatewayKey] = useState<string | null>(null);
  const [orderPaymentGatewayKey, setOrderPaymentGatewayKey] = useState<string | null>(null);
  const [paying, setPaying] = useState(false);
  const [paymentMessage, setPaymentMessage] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [journey, setJourney] = useState<CustomerJourneyEvent[]>([]);
  const [serviceTitle, setServiceTitle] = useState('');
  const [serviceDescription, setServiceDescription] = useState('');
  const [serviceType, setServiceType] = useState('warranty');
  const [serviceSending, setServiceSending] = useState(false);
  const [serviceMessage, setServiceMessage] = useState<string | null>(null);
  const [feedbackRating, setFeedbackRating] = useState<Record<string, number>>({});
  const [feedbackComment, setFeedbackComment] = useState<Record<string, string>>({});
  const [feedbackMessage, setFeedbackMessage] = useState<Record<string, string>>({});
  const [feedbackSending, setFeedbackSending] = useState<string | null>(null);
  const [documents, setDocuments] = useState<CustomerPortalDocument[]>([]);
  const [projectDocuments, setProjectDocuments] = useState<CustomerProjectDocument[]>([]);
  const [openingDocumentId, setOpeningDocumentId] = useState<string | null>(null);
  const [notificationPrefs, setNotificationPrefs] = useState<CustomerNotificationPreferences | null>(null);
  const [prefsSaving, setPrefsSaving] = useState(false);
  const [prefsMessage, setPrefsMessage] = useState<string | null>(null);
  const [communications, setCommunications] = useState<CustomerCommunicationTimelineItem[]>([]);
  const latestDashboardRequest = useRef(0);

  const openCustomerDocument = async (doc: CustomerPortalDocument) => {
    // Open the tab synchronously (before awaiting) so mobile browsers do not treat it as a blocked pop-up.
    const viewer = window.open('', '_blank');
    if (viewer) viewer.opener = null;
    setOpeningDocumentId(doc.id);
    try {
      const url = await getCustomerPortalDocumentUrl(doc.id);
      if (viewer) viewer.location.href = url;
      else window.location.assign(url);
    } catch {
      viewer?.close();
      setError('This document could not be opened. Please refresh the portal and try again, or contact us if it keeps happening.');
    } finally {
      setOpeningDocumentId(null);
    }
  };

  const openProjectDocument = async (doc: CustomerProjectDocument) => {
    const viewer = window.open('', '_blank');
    if (viewer) viewer.opener = null;
    setOpeningDocumentId(doc.id);
    try {
      const url = await createCustomerProjectDocumentUrl(doc.storage_path);
      if (viewer) viewer.location.href = url;
      else window.location.assign(url);
    } catch {
      viewer?.close();
      setError('This document could not be opened. Please refresh the portal and try again.');
    } finally {
      setOpeningDocumentId(null);
    }
  };

  const submitServiceCase = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!data?.customer.id || !serviceTitle.trim() || !serviceDescription.trim()) return;
    setServiceSending(true); setServiceMessage(null);
    try {
      const result = await createServiceCase({ customerId: data.customer.id, issueTitle: serviceTitle, description: serviceDescription, type: serviceType });
      setServiceTitle(''); setServiceDescription('');
      await loadDashboard();
      setServiceMessage(`Request ${result.case_number || 'submitted'} has been received.`);
    } catch (err) {
      setServiceMessage((errorMessage(err, 'Unable to submit your service request.') ?? 'Unable to submit your service request.'));
    } finally { setServiceSending(false); }
  };

  const [quoteNote, setQuoteNote] = useState('');
  const [quoteBusy, setQuoteBusy] = useState(false);
  const [quoteMessage, setQuoteMessage] = useState<string | null>(null);
  const respondToQuotation = async (quotationId: string, action: QuotationResponseAction) => {
    setQuoteBusy(true); setQuoteMessage(null);
    try {
      const r = await respondToCustomerQuotation(quotationId, action, quoteNote);
      setQuoteNote('');
      setQuoteMessage(action === 'accept' ? (r.order_id ? 'Thank you. Your acceptance is confirmed and your order has been created. Close this window and open it under Orders to pay.' : 'Thank you. Your acceptance has been sent and our team will confirm the next steps shortly.') : action === 'decline' ? 'Your response has been sent. Thank you for letting us know.' : 'Your request has been sent. We will update the quotation and get back to you.');
      setSelectedRecord((cur) => cur && cur.type === 'quotation' && cur.value.id === quotationId ? { type: 'quotation', value: { ...cur.value, status: r.status } } : cur);
      void loadDashboard();
    } catch (err) { setQuoteMessage(errorMessage(err, 'Your response could not be sent. Please try again.') ?? 'Your response could not be sent. Please try again.'); }
    finally { setQuoteBusy(false); }
  };

  const saveNotificationPreferences = async () => {
    if (!notificationPrefs) return;
    setPrefsSaving(true); setPrefsMessage(null);
    try {
      const saved = await updateCustomerNotificationPreferences({
        email_enabled: notificationPrefs.email_enabled,
        sms_enabled: notificationPrefs.sms_enabled,
        whatsapp_enabled: notificationPrefs.whatsapp_enabled,
        marketing_email_enabled: notificationPrefs.marketing_email_enabled,
        marketing_sms_enabled: notificationPrefs.marketing_sms_enabled,
      });
      setNotificationPrefs(saved);
      setPrefsMessage('Notification preferences saved.');
    } catch (err) { setPrefsMessage(errorMessage(err, 'Unable to save preferences.') ?? 'Unable to save preferences.'); }
    finally { setPrefsSaving(false); }
  };

  const submitFeedback = async (caseId: string) => {
    const rating = feedbackRating[caseId];
    if (!rating) return;
    setFeedbackSending(caseId);
    try { await submitServiceCaseFeedback(caseId, rating, feedbackComment[caseId]); setFeedbackMessage(prev => ({ ...prev, [caseId]: 'Thank you for your feedback.' })); }
    catch (err) { setFeedbackMessage(prev => ({ ...prev, [caseId]: (errorMessage(err, 'Unable to submit feedback.') ?? 'Unable to submit feedback.') })); }
    finally { setFeedbackSending(null); }
  };

  const startPayment = async (kind: 'order' | 'invoice') => {
    const method = kind === 'order' ? orderPaymentMethod : invoicePaymentMethod;
    const gatewayKey = kind === 'order' ? orderPaymentGatewayKey : invoicePaymentGatewayKey;
    const record = selectedRecord?.value;
    if (!data?.customer?.email || !record?.id || !method || !gatewayKey) return;
    const orderPhone = selectedRecord?.type === 'order' ? selectedRecord.value.customer_phone : null;
    // Invoices carry 16% VAT, which usually produces cents, and M-Pesa only accepts whole shillings. Say so up front instead of
    // starting a payment that the server is certain to refuse.
    const amounts = record as { total_amount?: number | string | null; amount_paid?: number | string | null };
    const due = kind === 'invoice' ? Number(amounts.total_amount || 0) - Number(amounts.amount_paid || 0) : Number(amounts.total_amount || 0);
    if (method === 'mpesa' && due > 0 && !isWholeShillingAmount(due)) {
      setPaymentMessage(`M-Pesa can only be used for whole-shilling amounts, and this ${kind} is ${formatKES(due)}. Please choose card or bank transfer, or contact us and we will help.`);
      return;
    }
    setPaying(true); setPaymentMessage(null);
    try {
      const r = await initiateCustomerPayment({
        targetType: kind,
        targetId: record.id,
        email: data.customer.email,
        phone: orderPhone || data.customer.phone || null,
        paymentMethod: method,
        gatewayKey,
        idempotencyKey: `portal-${kind}-payment:${record.id}:${gatewayKey}:${crypto.randomUUID()}`,
        returnUrl: `${window.location.origin}/payment-return`,
      });
      if (r.checkout_url) navigateToPaymentUrl(r.checkout_url);
      else if (r.return_url) navigateToPaymentUrl(r.return_url);
      else setPaymentMessage(r.message || 'Payment started. Check your payment status shortly.');
    } catch (e) {
      setPaymentMessage(e instanceof Error ? e.message : 'Payment could not be started.');
    } finally { setPaying(false); }
  };

  const loadDashboard = useCallback(async () => {
    const requestId = ++latestDashboardRequest.current;
    const isCurrentRequest = () => requestId === latestDashboardRequest.current;
    setLoading(true); setError(null); setAuthenticatedError(false);
    try {
      const { data: { session } } = await supabase.auth.getSession();
      if (!isCurrentRequest()) return;
      if (!session) {
        setSignedIn(false); setData(null); setPaymentAccounts([]);
        setJourney([]); setNotificationPrefs(null); setDocuments([]); setCommunications([]);
        setLoading(false);
        return;
      }
      setSignedIn(true);
      // The canonical customer payload is required for the dashboard. Ancillary
      // timeline, preference, document and communication services are independent: a
      // temporary failure in one must not hide a customer's orders and quotations.
      let portal: CustomerPortal360Data;
      try { portal = await getCustomerPortal360(); }
      catch (first) {
        if (!isPortalAccessMissing(first)) throw first;
        // Share a claim only between concurrent requests for the same Auth identity.
        if (!claimInFlight || claimInFlight.userId !== session.user.id) {
          const promise = claimCustomerPortalAccess();
          claimInFlight = { userId: session.user.id, promise };
          void promise.finally(() => {
            if (claimInFlight?.promise === promise) claimInFlight = null;
          }).catch(() => {});
        }
        const pendingClaim = claimInFlight;
        if (!pendingClaim || pendingClaim.userId !== session.user.id) throw new Error('PORTAL_CLAIM_UNAVAILABLE');
        const claim = await pendingClaim.promise;
        if (!isCurrentRequest()) return;
        if (claim === 'unverified') throw new Error('PORTAL_UNVERIFIED');
        if (claim === 'ambiguous' || claim === 'conflict') throw new Error('PORTAL_CONFLICT');
        portal = await getCustomerPortal360();
      }
      if (!isCurrentRequest()) return;
      setData(portal);
      setAuthenticatedError(false);
      // Independent of the dashboard: if bank details fail to load the rest of the account still works.
      void getCustomerPaymentAccounts().then((accounts) => {
        if (isCurrentRequest()) setPaymentAccounts(accounts);
      }).catch(() => {
        if (isCurrentRequest()) setPaymentAccounts([]);
      });
      const [journeyResult, prefsResult, docsResult, projectDocsResult, communicationsResult] = await Promise.allSettled([
        getCustomerJourney(),
        getCustomerPortalPreferences(),
        getCustomerPortalDocuments(),
        getCustomerProjectDocuments(),
        getCustomerCommunicationsSelfService360(),
      ]);
      if (!isCurrentRequest()) return;
      setJourney(journeyResult.status === 'fulfilled' ? journeyResult.value ?? [] : []);
      setNotificationPrefs(prefsResult.status === 'fulfilled' ? prefsResult.value?.notification_preferences ?? null : null);
      setDocuments(docsResult.status === 'fulfilled' ? docsResult.value ?? [] : []);
      setProjectDocuments(projectDocsResult.status === 'fulfilled' ? projectDocsResult.value ?? [] : []);
      setCommunications(communicationsResult.status === 'fulfilled' ? communicationsResult.value?.timeline || [] : []);
      const failedSections = [journeyResult, prefsResult, docsResult, projectDocsResult, communicationsResult].some((result) => result.status === 'rejected');
      setError(failedSections ? 'Some account extras are temporarily unavailable. Your orders and quotations are still available; try refreshing later.' : null);
    } catch (err) {
      if (!isCurrentRequest()) return;
      setAuthenticatedError(true);
      console.error('Customer dashboard failed to load', err);
      const m = (errorMessage(err, '') ?? '');
      if (m === 'PORTAL_UNVERIFIED') setError('Please verify your email address first. Open the confirmation email we sent you, then press Try again.');
      else if (m === 'PORTAL_CONFLICT') setError('This email is already linked to another customer account. Please contact our team and we will connect it for you.');
      else setError('Your customer dashboard could not be loaded right now. Please try again, or contact our team if this continues.' + (m ? ' (Ref: ' + m.slice(0, 80) + ')' : ''));
    } finally {
      if (isCurrentRequest()) setLoading(false);
    }
  }, []);

  useEffect(() => {
    if (!isSupabaseConfigured) { setLoading(false); return; }
    let mounted = true;
    void loadDashboard();
    const { data: listener } = supabase.auth.onAuthStateChange((event) => {
      if (event === 'PASSWORD_RECOVERY' && mounted) setRecovering(true);
      // Defer Supabase work until the auth callback releases its internal lock.
      window.setTimeout(() => {
        if (mounted) void loadDashboard();
      }, 0);
    });
    return () => {
      mounted = false;
      latestDashboardRequest.current += 1;
      listener.subscription.unsubscribe();
    };
  }, [loadDashboard]);

  if (emailLink) return (
    <CustomerLayout>
      <ConfirmEmailLink link={emailLink} onConfirmed={() => {
        window.history.replaceState(null, '', window.location.pathname);
        if (emailLink.type === 'recovery') setRecovering(true);
        setEmailLink(null);
        void loadDashboard();
      }} />
    </CustomerLayout>
  );

  if (loading) return <CustomerLayout><div className="min-h-[55vh] bg-slate-50/80 flex items-center justify-center text-sm text-muted-foreground" role="status" aria-live="polite">Loading your secure customer portal…</div></CustomerLayout>;
  if (!signedIn) return <CustomerLayout><SignIn /></CustomerLayout>;
  if (recovering) return <CustomerLayout><SetNewPassword onDone={() => { setRecovering(false); window.history.replaceState(null, '', window.location.pathname); }} /></CustomerLayout>;
  if (authenticatedError || !data) return <CustomerLayout><section className="min-h-[65vh] bg-slate-50/80 py-16 md:py-20"><div className="container mx-auto max-w-md px-6"><Card className="rounded-2xl border-slate-200 shadow-sm"><CardContent className="p-8 text-center space-y-4"><ShieldCheck className="mx-auto h-10 w-10 text-primary" /><h2 className="text-xl font-semibold">We couldn't load your dashboard</h2><p className="text-sm text-muted-foreground">Your account is signed in, but your customer information is temporarily unavailable.</p>{error && <p className="text-sm text-destructive">{error}</p>}<div className="flex justify-center gap-3"><Button onClick={()=>void loadDashboard()}><RefreshCw className="h-4 w-4 mr-2"/>Try again</Button><Button variant="outline" onClick={()=>void signOutCustomer()}>Sign out</Button></div></CardContent></Card></div></section></CustomerLayout>;

  return <CustomerLayout>
    <section className="bg-[#0C2D57] text-white py-14 md:py-16"><div className="container mx-auto px-6 md:px-12 flex flex-col md:flex-row md:items-end justify-between gap-6"><div><p className="text-sky-200 text-xs uppercase tracking-[0.2em] mb-2">MY TOPLINE · CUSTOMER ACCOUNT</p><h1 className="font-display text-3xl md:text-4xl font-bold tracking-tight text-white">Welcome, {data.customer.name}</h1><p className="text-secondary-foreground/60 mt-2">Your quotations and orders in one place.</p></div><div className="flex gap-3"><Button variant="outline" className="w-fit" onClick={() => void loadDashboard()}><RefreshCw className="h-4 w-4 mr-2" /> Refresh</Button><Button variant="outline" className="w-fit" onClick={() => { void signOutCustomer().then(() => { setSignedIn(false); setData(null); }).catch((err) => setError((errorMessage(err, 'Unable to sign out. Please try again.') ?? 'Unable to sign out. Please try again.'))); }}><LogOut className="h-4 w-4 mr-2" /> Sign out</Button></div></div></section>
    <section className="bg-slate-50/80 py-10 md:py-12"><div className="container mx-auto px-6 md:px-12 space-y-8">
      {error && <p className="rounded-md border border-destructive/30 bg-destructive/5 p-4 text-sm text-destructive">{error}</p>}
      {(() => {
        // Orders still awaiting payment (anything not paid, refunded or cancelled), newest first.
        const unpaid = data.orders.filter((o) => !['paid', 'refunded'].includes((o.payment_status || '').toLowerCase()) && !['cancelled', 'canceled'].includes((o.status || '').toLowerCase()));
        if (unpaid.length === 0) return null;
        const total = unpaid.reduce((sum, o) => sum + Number(o.total_amount || 0), 0);
        return (
          <div role="status" className="flex flex-col gap-3 rounded-2xl border border-lime-400 bg-lime-50 p-5 sm:flex-row sm:items-center">
            <div className="flex-1">
              <p className="font-display text-lg font-bold text-primary-500">Payment needed</p>
              <p className="mt-1 text-sm text-slate-700">{unpaid.length === 1 ? `Order ${unpaid[0].order_number || ''} is awaiting payment.` : `${unpaid.length} orders are awaiting payment.`} Total due: <strong className="tabular-nums">KES {total.toLocaleString('en-KE', { maximumFractionDigits: 2 })}</strong></p>
            </div>
            <Button className="bg-lime-400 text-primary-500 font-bold hover:bg-lime-300" onClick={() => setSelectedRecord({ type: 'order', value: unpaid[0] })}>Review and pay</Button>
          </div>
        );
      })()}
      {paymentAccounts.length > 0 && (
        <Card className="rounded-2xl border-slate-200 shadow-sm" id="payment-details"><CardHeader><CardTitle>How to pay</CardTitle><p className="text-sm text-muted-foreground">Pay Topline using any of these accounts, and quote your order or invoice number as the reference.</p></CardHeader><CardContent><PaymentAccountsList accounts={paymentAccounts} /></CardContent></Card>
      )}
      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
        <Card className="rounded-2xl border-slate-200 shadow-sm"><CardContent className="p-5"><p className="text-xs uppercase tracking-wider text-muted-foreground">Active projects</p><p className="text-2xl font-bold mt-2">{data.summary.active_projects}</p></CardContent></Card>
        <Card className="rounded-2xl border-slate-200 shadow-sm"><CardContent className="p-5"><p className="text-xs uppercase tracking-wider text-muted-foreground">Open orders</p><p className="text-2xl font-bold mt-2">{data.summary.open_orders}</p></CardContent></Card>
        <Card className="rounded-2xl border-slate-200 shadow-sm"><CardContent className="p-5"><p className="text-xs uppercase tracking-wider text-muted-foreground">Outstanding</p><p className="text-2xl font-bold mt-2">KES {Number(data.summary.outstanding_invoices).toLocaleString()}</p></CardContent></Card>
        <Card className="rounded-2xl border-slate-200 shadow-sm"><CardContent className="p-5"><p className="text-xs uppercase tracking-wider text-muted-foreground">Open support</p><p className="text-2xl font-bold mt-2">{data.summary.open_service_cases}</p></CardContent></Card>
      </div>
      <div className="grid md:grid-cols-2 gap-6">
        <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle as="h2" className="flex items-center gap-2"><FileText className="h-5 w-5" /> Quotations</CardTitle></CardHeader><CardContent className="space-y-3">{data.quotations.length ? data.quotations.map(q => <button type="button" key={q.id} className="w-full text-left border rounded-md p-4 flex justify-between gap-4 hover:bg-muted/40" onClick={() => setSelectedRecord({ type: 'quotation', value: q })}><div><p className="font-medium">{q.quotation_number || q.id.slice(0,8)}</p><p className="text-xs text-muted-foreground">{q.project_type || q.service || 'Project enquiry'} · {new Date(q.created_at).toLocaleDateString('en-KE')}</p></div><div className="text-right"><p className="text-sm font-medium capitalize">{q.status}</p><p className="text-xs text-muted-foreground">KES {Number(q.total_amount || 0).toLocaleString()}</p></div></button>) : <p className="text-sm text-muted-foreground">No quotations are linked to this account yet.</p>}</CardContent></Card>
        <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle as="h2" className="flex items-center gap-2"><Package className="h-5 w-5" /> Orders</CardTitle></CardHeader><CardContent className="space-y-3">{data.orders.length ? data.orders.map(o => <button type="button" key={o.id} className="w-full text-left border rounded-md p-4 hover:bg-muted/40" onClick={() => { setOrderPaymentMethod(null); setSelectedRecord({ type: 'order', value: o }); }}><div className="flex justify-between gap-4"><div className="flex gap-3">{orderIcon(o.status)}<div><p className="font-medium">{o.order_number || o.id.slice(0,8)}</p><p className="text-xs text-muted-foreground">{new Date(o.created_at).toLocaleDateString('en-KE')}</p></div></div><div className="text-right"><p className="text-sm font-medium capitalize">{o.status}</p><p className="text-xs">KES {Number(o.total_amount).toLocaleString()}</p>{o.payment_status ? <p className="text-xs capitalize text-muted-foreground">Payment: {String(o.payment_status).replace(/_/g, ' ')}</p> : null}</div></div>{o.items?.length ? <div className="mt-3 border-t pt-3 space-y-1">{o.items.map((i, idx) => <div key={idx} className="flex justify-between text-sm"><span>{i.product_name} × {i.quantity} {i.unit}</span><span>KES {(Number(i.unit_price) * Number(i.quantity)).toLocaleString()}</span></div>)}</div> : null}</button>) : <p className="text-sm text-muted-foreground">No orders are linked to this account yet.</p>}</CardContent></Card>
      </div>
      <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle>Projects & installations</CardTitle></CardHeader><CardContent className="space-y-3">{data.projects.length ? data.projects.map(p => <button type="button" key={p.id} className="w-full text-left border rounded-md p-4 hover:bg-muted/40" onClick={() => setSelectedRecord({ type: 'project', value: p })}><div className="flex justify-between gap-4"><div><p className="font-medium">{p.title}</p><p className="text-xs text-muted-foreground">{p.project_number || p.project_type || 'Project'} · {p.location || 'Location pending'}</p></div><span className="chip">{p.status.replace('_',' ')}</span></div><div className="mt-3 h-2 rounded-full bg-muted overflow-hidden"><div className="h-full bg-primary" style={{width:`${p.progress_percentage}%`}} /></div><p className="text-xs text-muted-foreground mt-1">{p.progress_percentage}% complete{p.progress_notes ? ` · ${p.progress_notes}` : ''}</p></button>) : <p className="text-sm text-muted-foreground">No projects linked to this account yet.</p>}{data.installations.length ? <div className="border-t pt-3 space-y-2">{data.installations.map(i => <div key={i.id} className="flex justify-between text-sm"><span>{i.installation_number || 'Installation'} · {i.scheduled_date || 'Date pending'}</span><span className="chip">{i.status.replace('_',' ')}</span></div>)}</div> : null}</CardContent></Card>
      <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle>Invoices</CardTitle></CardHeader><CardContent className="space-y-3">{data.invoices.length ? data.invoices.map(i => <button type="button" key={i.id} className="w-full text-left border rounded-md p-4 flex justify-between gap-4 hover:bg-muted/40" onClick={() => { setInvoicePaymentMethod(null); setSelectedRecord({ type: 'invoice', value: i }); }}><div><p className="font-medium">{i.invoice_number || i.id.slice(0,8)}</p><p className="text-xs text-muted-foreground">Due {i.due_date || '—'} · Paid KES {Number(i.amount_paid).toLocaleString()}</p></div><div className="text-right"><p className="text-sm font-medium capitalize">{i.status}</p><p className="text-sm">KES {Number(i.total_amount).toLocaleString()}</p><p className="text-xs text-primary mt-1">View details</p></div></button>) : <p className="text-sm text-muted-foreground">No invoices are linked to this account yet.</p>}</CardContent></Card>
      <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle>After-sales support</CardTitle></CardHeader><CardContent className="space-y-5"><form onSubmit={submitServiceCase} className="grid md:grid-cols-[180px_1fr_auto] gap-3"><select className="input" value={serviceType} onChange={e=>setServiceType(e.target.value)}><option value="warranty">Warranty</option><option value="service">Service</option><option value="maintenance">Maintenance</option></select><div className="grid gap-2"><Input required placeholder="Issue or request title" value={serviceTitle} onChange={e=>setServiceTitle(e.target.value)}/><textarea required className="input min-h-20" placeholder="Tell us what you need help with…" value={serviceDescription} onChange={e=>setServiceDescription(e.target.value)}/></div><Button type="submit" disabled={serviceSending}>{serviceSending?'Submitting…':'Submit request'}</Button></form>{serviceMessage&&<p className="text-sm text-muted-foreground">{serviceMessage}</p>}{data.service_cases.length ? <div className="border-t pt-5 space-y-4"><div><p className="font-semibold">Your service cases</p><p className="text-sm text-muted-foreground">Resolved cases can be rated once.</p></div>{data.service_cases.map(c => <div key={c.id} className="border rounded-md p-4"><div className="flex justify-between gap-4"><div><p className="font-medium">{c.case_number} · {c.issue_title}</p><p className="text-xs text-muted-foreground capitalize">{c.type} · {c.status.replace('_',' ')}</p></div><span className="chip">{c.priority}</span></div>{['resolved','closed'].includes(c.status) && !feedbackMessage[c.id]?.startsWith('Thank you') ? <div className="mt-4 grid gap-2 md:grid-cols-[140px_1fr_auto]"><select className="input" value={feedbackRating[c.id]||''} onChange={e=>setFeedbackRating(prev=>({...prev,[c.id]:Number(e.target.value)}))}><option value="">Rate service…</option><option value="5">5 — Excellent</option><option value="4">4 — Good</option><option value="3">3 — Okay</option><option value="2">2 — Poor</option><option value="1">1 — Very poor</option></select><Input placeholder="Optional comment" value={feedbackComment[c.id]||''} onChange={e=>setFeedbackComment(prev=>({...prev,[c.id]:e.target.value}))}/><Button onClick={()=>void submitFeedback(c.id)} disabled={feedbackSending===c.id || !feedbackRating[c.id]}>{feedbackSending===c.id?'Sending…':'Rate service'}</Button></div> : null}{feedbackMessage[c.id]&&<p className="text-sm text-muted-foreground mt-2">{feedbackMessage[c.id]}</p>}</div>)}</div> : null}</CardContent></Card>
            <div className="grid md:grid-cols-2 gap-6">
        <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle>Project documents</CardTitle></CardHeader><CardContent>{projectDocuments.length ? <div className="space-y-3">{projectDocuments.map(doc => <div key={doc.id} className="flex flex-col sm:flex-row sm:items-center sm:justify-between gap-3 border rounded-md p-4"><div className="min-w-0"><p className="font-medium break-words">{doc.file_name}</p><p className="text-xs text-muted-foreground">{doc.project_title || 'Project'} · {doc.doc_type.replace(/_/g,' ')} · {new Date(doc.created_at).toLocaleDateString('en-KE')}</p><p className="text-xs text-muted-foreground">{Math.max(1, Math.round(doc.file_size_bytes / 1024))} KB</p></div><Button type="button" variant="outline" size="sm" disabled={openingDocumentId === doc.id} onClick={() => void openProjectDocument(doc)}>{openingDocumentId === doc.id ? 'Opening…' : 'Open document'}</Button></div>)}</div> : <p className="text-sm text-muted-foreground">Project documents shared with your account will appear here.</p>}<p className="text-xs text-muted-foreground mt-4">Files are private and opened using short-lived, customer-authorized links.</p></CardContent></Card>
      <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle>Documents</CardTitle></CardHeader><CardContent>{documents.length ? <div className="space-y-3">{documents.map(d => <div key={d.id} className="flex flex-col sm:flex-row sm:items-center sm:justify-between gap-3 border rounded-md p-4"><div className="min-w-0"><p className="font-medium break-words">{d.document_name}</p><p className="text-xs text-muted-foreground capitalize">{d.document_type.replace(/_/g,' ')} · {new Date(d.created_at).toLocaleDateString('en-KE')}</p>{d.description ? <p className="text-sm text-muted-foreground mt-1">{d.description}</p> : null}</div><Button type="button" variant="outline" size="sm" disabled={openingDocumentId === d.id} onClick={() => void openCustomerDocument(d)}>{openingDocumentId === d.id ? 'Opening…' : 'Open document'}</Button></div>)}</div> : <p className="text-sm text-muted-foreground">Your shared documents will appear here.</p>}<p className="text-xs text-muted-foreground mt-4">Each document opens through a private link that expires after five minutes; file locations are never exposed.</p></CardContent></Card>
        <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle>Notification preferences</CardTitle></CardHeader><CardContent>{notificationPrefs ? <div className="space-y-3">{([['email_enabled','Email updates'],['sms_enabled','SMS updates'],['whatsapp_enabled','WhatsApp updates'],['marketing_email_enabled','Marketing email'],['marketing_sms_enabled','Marketing SMS']] as const).map(([key,label]) => <label key={key} className="flex items-center justify-between gap-4 border rounded-md p-3 text-sm"><span>{label}</span><input type="checkbox" checked={notificationPrefs[key]} onChange={e=>setNotificationPrefs(prev=>prev ? {...prev,[key]:e.target.checked} : prev)} /></label>)}<Button onClick={()=>void saveNotificationPreferences()} disabled={prefsSaving}>{prefsSaving ? 'Saving…' : 'Save preferences'}</Button>{prefsMessage&&<p className="text-sm text-muted-foreground">{prefsMessage}</p>}<p className="text-xs text-muted-foreground">Operational messages may still be sent when required to fulfil an order, project or service obligation.</p></div> : <p className="text-sm text-muted-foreground">Preferences are unavailable right now.</p>}</CardContent></Card>
      </div>
      <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle>Communication history</CardTitle></CardHeader><CardContent>{communications.length ? <div className="space-y-3 max-h-[28rem] overflow-y-auto">{communications.slice(0,30).map(item => <div key={`${item.id}-${item.created_at}`} className="border rounded-md p-4"><div className="flex items-center justify-between gap-3"><span className="text-xs uppercase font-semibold">{item.channel} · {item.direction}</span><span className="text-xs text-muted-foreground">{new Date(item.created_at).toLocaleString('en-KE')}</span></div>{item.subject ? <p className="font-medium mt-1">{item.subject}</p> : null}<p className="text-sm text-muted-foreground mt-1 whitespace-pre-wrap">{item.message}</p><p className="text-xs text-muted-foreground mt-2 capitalize">Status: {item.status}</p></div>)}</div> : <p className="text-sm text-muted-foreground">Your communication history will appear here as messages are sent or received.</p>}<p className="text-xs text-muted-foreground mt-4">Only communications belonging to your authenticated customer account are shown.</p></CardContent></Card>
            <Card className="rounded-2xl border-slate-200 shadow-sm"><CardHeader><CardTitle>Activity Timeline</CardTitle></CardHeader><CardContent>{journey.length ? <div className="space-y-4">{journey.map(event => <div key={event.id} className="flex gap-3"><div className="mt-1 h-2.5 w-2.5 rounded-full bg-primary shrink-0"/><div><p className="text-sm font-medium">{event.title}</p><p className="text-sm text-muted-foreground">{event.message}</p><p className="text-xs text-muted-foreground mt-1">{new Date(event.created_at).toLocaleString('en-KE')}</p></div></div>)}</div> : <p className="text-sm text-muted-foreground">Your account activity will appear here as your quotation, order, project and invoice progress changes.</p>}</CardContent></Card>
            <Card className="rounded-2xl border-slate-200 shadow-sm"><CardContent className="p-6 flex flex-col md:flex-row md:items-center md:justify-between gap-4"><div><p className="font-semibold">Need help with an order?</p><p className="text-sm text-muted-foreground">Call {settings?.phone || 'our team'} or request a new quotation.</p></div><div className="flex gap-3"><a href={telHref(settings?.phone || '')}><Button variant="outline">Call us</Button></a><a href="/quotation"><Button>Request quotation</Button></a></div></CardContent></Card>
      <Dialog open={!!selectedRecord} onOpenChange={(open) => { if (!open) { setSelectedRecord(null); setQuoteMessage(null); setQuoteNote(''); } }}><DialogContent className="max-w-2xl"><DialogHeader><DialogTitle>{selectedRecord ? `${selectedRecord.type[0].toUpperCase()}${selectedRecord.type.slice(1)} details` : 'Details'}</DialogTitle></DialogHeader>{selectedRecord ? <div className="space-y-4 text-sm">{selectedRecord.type === 'quotation' && <><p><strong>Quotation:</strong> {selectedRecord.value.quotation_number || selectedRecord.value.id.slice(0,8)}</p><p><strong>Status:</strong> {selectedRecord.value.status}</p><p><strong>Service:</strong> {selectedRecord.value.service || selectedRecord.value.project_type || 'Project enquiry'}</p>{selectedRecord.value.valid_until && <p><strong>Valid until:</strong> {new Date(`${selectedRecord.value.valid_until.slice(0, 10)}T00:00:00`).toLocaleDateString('en-KE', { day: '2-digit', month: 'short', year: 'numeric' })}{QUOTATION_OPEN_STATUSES.includes(String(selectedRecord.value.status).toLowerCase()) && selectedRecord.value.valid_until.slice(0, 10) < new Date().toISOString().slice(0, 10) ? ' (expired: ask for changes and we will refresh it)' : ''}</p>}<div>{selectedRecord.value.items?.map((i,idx)=><div key={idx} className="flex justify-between border-b py-2"><span>{i.description} × {i.quantity} {i.unit}</span><span>KES {Number(i.line_total).toLocaleString()}</span></div>)}</div><div className="space-y-1 text-right text-sm">{selectedRecord.value.subtotal != null && Number(selectedRecord.value.tax_amount || 0) > 0 && <><p>Subtotal: KES {Number(selectedRecord.value.subtotal).toLocaleString()}</p><p>VAT ({Number(selectedRecord.value.tax_rate ?? 16)}%): KES {Number(selectedRecord.value.tax_amount).toLocaleString()}</p></>}<p className="font-semibold">Total: KES {Number(selectedRecord.value.total_amount || 0).toLocaleString()}</p></div>{QUOTATION_OPEN_STATUSES.includes(String(selectedRecord.value.status).toLowerCase()) && <div className="space-y-3 border-t pt-4"><p className="font-medium">Your response</p><label className="block text-sm" htmlFor="quote-note">Note to our team (required to decline or ask for changes)</label><textarea id="quote-note" className="w-full rounded-md border border-slate-300 p-2 text-sm" rows={3} maxLength={1000} value={quoteNote} onChange={(e) => setQuoteNote(e.target.value)} /><div className="flex flex-wrap gap-2"><Button disabled={quoteBusy} onClick={() => void respondToQuotation(selectedRecord.value.id, 'accept')}>{quoteBusy ? 'Sending…' : 'Accept quotation'}</Button><Button variant="outline" disabled={quoteBusy || !quoteNote.trim()} onClick={() => void respondToQuotation(selectedRecord.value.id, 'request_changes')}>Request changes</Button><Button variant="ghost" disabled={quoteBusy || !quoteNote.trim()} onClick={() => void respondToQuotation(selectedRecord.value.id, 'decline')}>Decline</Button></div></div>}{quoteMessage && <p role="status" className="text-sm text-muted-foreground">{quoteMessage}</p>}</>}{selectedRecord.type === 'order' && <><p><strong>Order:</strong> {selectedRecord.value.order_number || selectedRecord.value.id.slice(0,8)}</p><p><strong>Status:</strong> {selectedRecord.value.status}</p><p><strong>Total:</strong> KES {Number(selectedRecord.value.total_amount || 0).toLocaleString()}</p><div>{selectedRecord.value.items?.map((i,idx)=><div key={idx} className="flex justify-between border-b py-2"><span>{i.product_name} × {i.quantity} {i.unit}</span><span>KES {(Number(i.unit_price)*Number(i.quantity)).toLocaleString()}</span></div>)}</div>{selectedRecord.value.payment_status && !['paid','successful','completed','refunded'].includes(String(selectedRecord.value.payment_status).toLowerCase()) && String(selectedRecord.value.status).toLowerCase() !== 'cancelled' && <div className="pt-4 border-t"><CustomerPaymentMethods context="order" value={orderPaymentMethod} gatewayValue={orderPaymentGatewayKey} onChange={setOrderPaymentMethod} onGatewayChange={setOrderPaymentGatewayKey}/><Button className="mt-3" disabled={paying || !orderPaymentMethod || !orderPaymentGatewayKey} onClick={() => void startPayment('order')}>{paying?'Starting payment…':'Pay Now'}</Button>{paymentMessage&&<p className="text-sm text-muted-foreground mt-3">{paymentMessage}</p>}</div>}</>}{selectedRecord.type === 'project' && <><p><strong>Project:</strong> {selectedRecord.value.title}</p><p><strong>Status:</strong> {selectedRecord.value.status}</p><p><strong>Location:</strong> {selectedRecord.value.location || 'Pending'}</p><p><strong>Progress:</strong> {selectedRecord.value.progress_percentage}%</p><p>{selectedRecord.value.description || selectedRecord.value.progress_notes || 'No additional project notes.'}</p></>}{selectedRecord.type === 'invoice' && <><p><strong>Invoice:</strong> {selectedRecord.value.invoice_number || selectedRecord.value.id.slice(0,8)}</p><p><strong>Status:</strong> {selectedRecord.value.status}</p><p><strong>Total:</strong> KES {Number(selectedRecord.value.total_amount).toLocaleString()}</p><p><strong>Paid:</strong> KES {Number(selectedRecord.value.amount_paid).toLocaleString()}</p><p><strong>Balance:</strong> KES {Math.max(Number(selectedRecord.value.total_amount)-Number(selectedRecord.value.amount_paid),0).toLocaleString()}</p><div>{selectedRecord.value.items?.map((i,idx)=><div key={idx} className="flex justify-between border-b py-2"><span>{i.description} × {i.quantity}</span><span>KES {Number(i.line_total).toLocaleString()}</span></div>)}</div>{selectedRecord.value.pdf_url ? <a className="text-primary underline" href={selectedRecord.value.pdf_url} target="_blank" rel="noreferrer">Open invoice PDF</a> : null}{Math.max(Number(selectedRecord.value.total_amount)-Number(selectedRecord.value.amount_paid),0) > 0 && <div className="pt-4 border-t"><CustomerPaymentMethods context="invoice" value={invoicePaymentMethod} gatewayValue={invoicePaymentGatewayKey} onChange={setInvoicePaymentMethod} onGatewayChange={setInvoicePaymentGatewayKey}/><Button className="mt-3" disabled={paying || !invoicePaymentMethod || !invoicePaymentGatewayKey} onClick={() => void startPayment('invoice')}>{paying?'Starting payment…':'Pay Now'}</Button>{paymentMessage&&<p className="text-sm text-muted-foreground mt-3">{paymentMessage}</p>}</div>}</>}</div> : null}</DialogContent></Dialog>
    </div></section>
  </CustomerLayout>;
}
