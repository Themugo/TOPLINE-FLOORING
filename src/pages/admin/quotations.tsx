import { useState } from 'react';
import { describeDbError, errorMessage } from '@/lib/db';
import { quotationRequestReference } from '@/lib/commerce';
import { Eye, X, Plus, Trash2, Download, ArrowRightCircle, UserPlus } from 'lucide-react';
import { AdminLayout } from './dashboard';
import { useQuotations, useSiteSettings } from '@/hooks/use-data';
import { formatDateTime, formatKES } from '@/lib/utils';
import { supabase } from '@/lib/supabase';
import { generateQuotationPdf } from '@/lib/pdf';
import { useTaxSettings } from '@/lib/tax';
import { useToast } from '@/hooks/use-toast';
import type { Quotation, QuotationItem, QuotationStatus } from '@/lib/types';
import { convertQuotationToOrder, createLeadFromQuotation, upsertQuotationItem, removeQuotationItem, setQuotationValidUntil } from '@/lib/lifecycle';

const STATUS_FLOW: { value: QuotationStatus; label: string; color: string }[] = [
  { value: 'draft', label: 'Draft', color: 'bg-gray-100 text-gray-700' },
  { value: 'sent', label: 'Sent', color: 'bg-blue-100 text-blue-700' },
  { value: 'negotiating', label: 'Negotiating', color: 'bg-yellow-100 text-yellow-700' },
  { value: 'accepted', label: 'Accepted', color: 'bg-green-100 text-green-700' },
  { value: 'rejected', label: 'Rejected', color: 'bg-red-100 text-red-700' },
  { value: 'converted', label: 'Converted to Order', color: 'bg-primary-200 text-primary-800' },
  // Legacy values - still selectable so old records aren't stuck, but not
  // part of the new flow going forward.
  // Website requests arrive as "new" until staff prepare a quotation.
  { value: 'new', label: 'New request', color: 'bg-amber-100 text-amber-800' },
  { value: 'contacted', label: 'Contacted (legacy)', color: 'bg-gray-100 text-gray-500' },
  { value: 'quoted', label: 'Quoted (legacy)', color: 'bg-gray-100 text-gray-500' },
  { value: 'won', label: 'Won (legacy)', color: 'bg-gray-100 text-gray-500' },
  { value: 'lost', label: 'Lost (legacy)', color: 'bg-gray-100 text-gray-500' },
];

// Mirrors private.quotation_status_allowed (the database enforces it). "Converted" is never picked by hand: the
// Convert to Order action creates the order and project and sets it.
const NEXT_STATUSES: Record<string, QuotationStatus[]> = {
  new: ['draft', 'sent', 'rejected'],
  contacted: ['draft', 'sent', 'rejected'],
  draft: ['sent', 'rejected'],
  sent: ['draft', 'negotiating', 'accepted', 'rejected'],
  quoted: ['draft', 'negotiating', 'accepted', 'rejected'],
  negotiating: ['draft', 'sent', 'accepted', 'rejected'],
  accepted: ['negotiating', 'rejected'],
  won: ['negotiating', 'rejected'],
  rejected: ['draft', 'negotiating'],
  lost: ['draft', 'negotiating'],
  converted: [],
};
const statusOptions = (current: string) => {
  const allowed = new Set<string>([current, ...(NEXT_STATUSES[current] || [])]);
  return STATUS_FLOW.filter((s) => allowed.has(s.value));
};
/** Items are fixed once the customer has the quotation (or it is closed); move it back to Draft/Negotiating to revise. */
const ITEMS_LOCKED = new Set<string>(['sent', 'quoted', 'accepted', 'rejected', 'converted', 'won', 'lost']);
const VALIDITY_LOCKED = new Set<string>(['accepted', 'rejected', 'converted', 'won', 'lost']);
const statusMeta = (status: string) => STATUS_FLOW.find((s) => s.value === status) || STATUS_FLOW[0];
const formatDate = (value: string | null | undefined) => (value ? new Date(`${value.slice(0, 10)}T00:00:00`).toLocaleDateString('en-KE', { day: '2-digit', month: 'short', year: 'numeric' }) : '-');

export default function AdminQuotations() {
  const { quotations, loading, refetch } = useQuotations();
  const { settings } = useSiteSettings();
  const tax = useTaxSettings();
  const { toast } = useToast();
  const [selected, setSelected] = useState<Quotation | null>(null);

  const updateStatus = async (id: string, status: string) => {
    const quotation = quotations.find((q) => q.id === id);
    if (status === 'sent' && !confirm(`Send this quotation to ${quotation?.email || 'the customer'}? They will receive the itemised quotation by email, and its items are locked until you move it back to Draft or Negotiating.`)) return;
    try {
      const { data, error } = await supabase.rpc('transition_quotation_status', {
        p_quotation_id: id,
        p_status: status,
        p_reason: null,
      });
      if (error) throw error;
      if (!data?.success) throw new Error(data?.error || 'Quotation status update failed');
      if (status === 'sent') {
        toast(data.customer_email_queued
          ? { title: `Quotation ${data.quotation_number || ''} sent`, description: `Emailed to ${data.customer_email}. It is valid until ${formatDate(data.valid_until)}.` }
          : { title: 'Quotation marked as sent, but no email was queued', description: 'The address is missing, invalid or has bounced before. Contact the customer directly or download the PDF.', variant: 'destructive' });
      }
      await refetch();
      if (selected?.id === id) {
        setSelected({ ...selected, status: status as QuotationStatus, quotation_number: data.quotation_number ?? selected.quotation_number, valid_until: data.valid_until ?? selected.valid_until });
      }
    } catch (error) {
      toast({ title: 'Failed to update status', description: errorMessage(error), variant: 'destructive' });
    }
  };

  const handleDownloadPdf = (q: Quotation) => {
    generateQuotationPdf(q, q.items || [], {
      taxLabel: tax.label,
      taxPin: tax.show_pin_on_documents ? tax.tax_pin : '',
      name: settings.site_info?.name || 'Topline Flooring & Waterproofing',
      tagline: settings.site_info?.tagline,
      phone: settings.contact?.phone,
      email: settings.contact?.email,
      address: settings.contact?.address,
    });
  };

  const handleConvertToOrder = async (q: Quotation) => {
    if (!q.items || q.items.length === 0) {
      toast({ title: 'Add at least one item before converting this quotation to an order', variant: 'destructive' });
      return;
    }
    if (!confirm(`Convert quotation ${q.quotation_number || ''} into an order and project?`)) return;

    try {
      const result = await convertQuotationToOrder(q.id, q.project_type ? `${q.project_type} — ${q.name}` : undefined);
      if (!result.success) throw new Error(result.error || 'Conversion failed');
      toast({
        title: 'Quotation converted',
        description: `Order and project created for ${q.name}`,
      });
      await refetch();
      setSelected(null);
    } catch (error) {
      toast({ title: 'Failed to convert quotation', description: errorMessage(error), variant: 'destructive' });
    }
  };

  const handleCreateLead = async (q: Quotation) => {
    try {
      const result = await createLeadFromQuotation(q.id);
      if (!result.success) throw new Error(result.error || 'Could not create lead');
      toast({ title: 'Follow-up created', description: 'The customer is now in your follow-up list.' });
      await refetch();
    } catch (err) {
      toast({ title: 'Failed to create lead', description: describeDbError(err as { message?: string; code?: string }), variant: 'destructive' });
    }
  };

  return (
    <AdminLayout title="Quotations" subtitle="Prepare clear quotes, follow up with customers, and turn accepted quotes into orders.">
      {loading ? (
        <div className="text-center py-12">Loading...</div>
      ) : quotations.length === 0 ? (
        <div className="bg-white rounded-xl p-12 border border-gray-200 text-center">
          <p className="text-gray-500">No quotation requests yet</p>
        </div>
      ) : (
        <div className="bg-white rounded-xl border border-gray-200 overflow-hidden overflow-x-auto">
          <table className="w-full">
            <thead className="bg-gray-50 border-b">
              <tr>
                <th className="text-left px-6 py-3 text-xs font-medium text-gray-500 uppercase">Quote #</th>
                <th className="text-left px-6 py-3 text-xs font-medium text-gray-500 uppercase">Name</th>
                <th className="text-left px-6 py-3 text-xs font-medium text-gray-500 uppercase">Project</th>
                <th className="text-left px-6 py-3 text-xs font-medium text-gray-500 uppercase">Total</th>
                <th className="text-left px-6 py-3 text-xs font-medium text-gray-500 uppercase">Status</th>
                <th className="text-left px-6 py-3 text-xs font-medium text-gray-500 uppercase">Date</th>
                <th className="text-left px-6 py-3 text-xs font-medium text-gray-500 uppercase">Actions</th>
              </tr>
            </thead>
            <tbody className="divide-y">
              {quotations.map((q) => (
                <tr key={q.id} className="hover:bg-gray-50">
                  <td className="px-6 py-4 text-sm font-mono text-gray-500">{q.quotation_number || quotationRequestReference(q.id)}</td>
                  <td className="px-6 py-4">
                    <p className="font-medium">{q.name}</p>
                    <p className="text-xs text-gray-500">{q.email}</p>
                  </td>
                  <td className="px-6 py-4">
                    <p className="text-sm">{q.project_type || '-'}</p>
                    {q.area_size && <p className="text-xs text-gray-500">{q.area_size}</p>}
                  </td>
                  <td className="px-6 py-4 text-sm font-medium">{q.total_amount ? formatKES(q.total_amount) : '-'}</td>
                  <td className="px-6 py-4">
                    <select
                      value={q.status}
                      onChange={(e) => updateStatus(q.id, e.target.value)}
                      disabled={q.status === 'converted'}
                      aria-label={`Status of quotation ${q.quotation_number || quotationRequestReference(q.id)}`}
                      className={`text-xs font-medium px-2 py-1 rounded-full border-0 ${statusMeta(q.status).color}`}
                    >
                      {statusOptions(q.status).map((s) => (
                        <option key={s.value} value={s.value}>{s.label}</option>
                      ))}
                    </select>
                  </td>
                  <td className="px-6 py-4 text-sm text-gray-500">{formatDateTime(q.created_at)}</td>
                  <td className="px-6 py-4 flex items-center gap-1">
                    <button onClick={() => setSelected(q)} className="p-2 text-gray-600 hover:text-gray-900" title="Open quotation">
                      <Eye className="w-4 h-4" />
                    </button>
                    <button onClick={() => handleDownloadPdf(q)} className="p-2 text-gray-600 hover:text-primary-600" title="Download PDF">
                      <Download className="w-4 h-4" />
                    </button>
                    {!q.lead_id && (
                      <button onClick={() => handleCreateLead(q)} className="p-2 text-gray-600 hover:text-primary-600" title="Create follow-up record">
                        <UserPlus className="w-4 h-4" />
                      </button>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}

      {selected && (
        <QuotationDetail
          quotation={selected}
          onClose={() => setSelected(null)}
          onUpdated={refetch}
          onDownloadPdf={handleDownloadPdf}
          onConvert={handleConvertToOrder}
          onCreateLead={handleCreateLead}
        />
      )}
    </AdminLayout>
  );
}

function QuotationDetail({
  quotation,
  onClose,
  onUpdated,
  onDownloadPdf,
  onConvert,
  onCreateLead,
}: {
  quotation: Quotation;
  onClose: () => void;
  onUpdated: () => void;
  onDownloadPdf: (q: Quotation) => void;
  onConvert: (q: Quotation) => void;
  onCreateLead: (q: Quotation) => void;
}) {
  const { toast } = useToast();
  const [items, setItems] = useState<QuotationItem[]>(quotation.items || []);
  const [newItem, setNewItem] = useState({ description: '', quantity: '1', unit: 'sqm', unit_price: '0' });
  const [saving, setSaving] = useState(false);
  const [validUntil, setValidUntil] = useState(quotation.valid_until?.slice(0, 10) || '');
  const itemsLocked = ITEMS_LOCKED.has(quotation.status);
  const validityEditable = !VALIDITY_LOCKED.has(quotation.status);

  const handleSaveValidity = async () => {
    if (!validUntil) return;
    setSaving(true);
    try {
      const result = await setQuotationValidUntil(quotation.id, validUntil);
      if (!result.success) throw new Error(result.error || 'Could not update the validity date');
      toast({ title: 'Validity updated', description: `Valid until ${formatDate(validUntil)}.` });
      onUpdated();
    } catch (err) {
      toast({ title: 'Failed to update validity', description: errorMessage(err), variant: 'destructive' });
    } finally {
      setSaving(false);
    }
  };

  const recalcTotals = (list: QuotationItem[]) => {
    const subtotal = list.reduce((sum, i) => sum + i.line_total, 0);
    const taxRate = quotation.tax_rate ?? 16;
    const taxAmount = subtotal * (taxRate / 100);
    return { subtotal, taxAmount, total: subtotal + taxAmount };
  };

  const persistTotals = async (list: QuotationItem[]) => {
    void list;
    onUpdated();
  };

  const handleAddItem = async () => {
    if (!newItem.description.trim()) {
      toast({ title: 'Item description is required', variant: 'destructive' });
      return;
    }
    const quantity = Number(newItem.quantity);
    const unit_price = Number(newItem.unit_price);
    if (!Number.isFinite(quantity) || quantity <= 0 || !Number.isFinite(unit_price) || unit_price < 0) {
      toast({ title: 'Check the item quantity and price', variant: 'destructive' });
      return;
    }
    setSaving(true);
    try {
      const result = await upsertQuotationItem({
        quotationId: quotation.id, description: newItem.description, quantity, unit: newItem.unit, unitPrice: unit_price,
      });
      if (!result.success || !result.item_id) throw new Error(result.error || 'Could not add item');
      const { data, error } = await supabase.from('quotation_items').select('*').eq('id', result.item_id).single();
      if (error) throw error;
      const updated = [...items, data as QuotationItem];
      setItems(updated);
      await persistTotals(updated);
      setNewItem({ description: '', quantity: '1', unit: 'sqm', unit_price: '0' });
    } catch (err) {
      toast({ title: 'Failed to add item', description: describeDbError(err as { message?: string; code?: string }), variant: 'destructive' });
    } finally {
      setSaving(false);
    }
  };

  const handleRemoveItem = async (id: string) => {
    if (!confirm('Remove this item from the quotation?')) return;
    const result = await removeQuotationItem(id);
    if (!result.success) {
      toast({ title: 'Failed to remove item', description: result.error, variant: 'destructive' });
      return;
    }
    const updated = items.filter((i) => i.id !== id);
    setItems(updated);
    await persistTotals(updated);
  };

  const { subtotal, taxAmount, total } = recalcTotals(items);

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center p-4 bg-black/50" onClick={onClose}>
      <div className="bg-white rounded-xl max-w-2xl w-full p-6 max-h-[90vh] overflow-y-auto" onClick={(e) => e.stopPropagation()}>
        <div className="flex justify-between items-center mb-4">
          <h2 className="font-semibold text-lg">Quotation {quotation.quotation_number || quotationRequestReference(quotation.id)}</h2>
          <button onClick={onClose}><X className="w-5 h-5" /></button>
        </div>

        <div className="grid grid-cols-2 gap-3 text-sm mb-6">
          <div><span className="text-gray-500">Name:</span> <span className="font-medium">{quotation.name}</span></div>
          <div><span className="text-gray-500">Email:</span> {quotation.email}</div>
          <div><span className="text-gray-500">Phone:</span> {quotation.phone}</div>
          {quotation.company && <div><span className="text-gray-500">Company:</span> {quotation.company}</div>}
          <div><span className="text-gray-500">Project:</span> {quotation.project_type || '-'}</div>
          <div><span className="text-gray-500">Area:</span> {quotation.area_size || '-'}</div>
          <div className="col-span-2"><span className="text-gray-500">Location:</span> {quotation.location || '-'}</div>
          <div><span className="text-gray-500">Status:</span> {statusMeta(quotation.status).label}</div>
          <div><span className="text-gray-500">Last sent:</span> {quotation.last_sent_at || quotation.sent_at ? formatDateTime((quotation.last_sent_at || quotation.sent_at) as string) : 'Not sent yet'}</div>
          <div className="col-span-2">
            <label htmlFor="quotation-valid-until" className="text-gray-500">Valid until:</label>{' '}
            {validityEditable ? (
              <span className="inline-flex items-center gap-2">
                <input id="quotation-valid-until" type="date" className="input text-sm py-1 w-auto" value={validUntil} min={new Date().toISOString().slice(0, 10)} onChange={(e) => setValidUntil(e.target.value)} />
                <button type="button" onClick={handleSaveValidity} disabled={saving || !validUntil || validUntil === quotation.valid_until?.slice(0, 10)} className="btn-secondary text-xs px-3 py-1">Save date</button>
                {!quotation.valid_until && <span className="text-xs text-gray-500">Set automatically to 30 days when sent</span>}
              </span>
            ) : formatDate(quotation.valid_until)}
          </div>
        </div>

        {quotation.message && (
          <div className="mb-6">
            <p className="text-sm text-gray-500 mb-1">Message:</p>
            <p className="bg-gray-50 p-3 rounded text-sm whitespace-pre-wrap">{quotation.message}</p>
          </div>
        )}

        <div className="mb-4">
          <h3 className="font-semibold text-navy-900 mb-2">Quote Line Items</h3>
          <div className="space-y-2 mb-3">
            {items.map((item) => (
              <div key={item.id} className="flex items-center justify-between bg-gray-50 rounded-lg px-3 py-2 text-sm">
                <div>
                  <p className="font-medium">{item.description}</p>
                  <p className="text-xs text-gray-500">{item.quantity} {item.unit} × {formatKES(item.unit_price)}</p>
                </div>
                <div className="flex items-center gap-3">
                  <span className="font-medium">{formatKES(item.line_total)}</span>
                  {!itemsLocked && <button type="button" onClick={() => handleRemoveItem(item.id)} aria-label={`Remove ${item.description}`}><Trash2 className="w-4 h-4 text-red-500" /></button>}
                </div>
              </div>
            ))}
            {items.length === 0 && <p className="text-xs text-gray-400">No line items yet - add products/services below to build an itemized quote.</p>}
          </div>

          {itemsLocked ? (
            <p className="text-xs text-gray-600 bg-amber-50 border border-amber-200 rounded-lg px-3 py-2">
              {quotation.status === 'converted' || quotation.status === 'won'
                ? 'This quotation has been converted to an order, so its items are final.'
                : 'Items are locked because the customer already has this quotation (or it is closed). To revise it, change the status to Draft or Negotiating, edit the items, then send it again.'}
            </p>
          ) : (<>
          <div className="grid grid-cols-5 gap-2">
            <input
              placeholder="Description"
              className="input text-sm col-span-2"
              value={newItem.description}
              onChange={(e) => setNewItem({ ...newItem, description: e.target.value })}
            />
            <input type="number" placeholder="Qty" className="input text-sm" value={newItem.quantity} onChange={(e) => setNewItem({ ...newItem, quantity: e.target.value })} />
            <input placeholder="Unit" className="input text-sm" value={newItem.unit} onChange={(e) => setNewItem({ ...newItem, unit: e.target.value })} />
            <input type="number" placeholder="Price" className="input text-sm" value={newItem.unit_price} onChange={(e) => setNewItem({ ...newItem, unit_price: e.target.value })} />
          </div>
          <button onClick={handleAddItem} disabled={saving} className="btn-secondary text-sm mt-2 flex items-center gap-1">
            <Plus className="w-4 h-4" /> Add Line Item
          </button>
          </>)}
        </div>

        {items.length > 0 && (
          <div className="text-right text-sm space-y-1 mb-6">
            <p>Subtotal: {formatKES(subtotal)}</p>
            <p>VAT ({quotation.tax_rate ?? 16}%): {formatKES(taxAmount)}</p>
            <p className="font-semibold text-base">Total: {formatKES(total)}</p>
          </div>
        )}

        <div className="flex flex-wrap gap-2">
          <button onClick={() => onDownloadPdf({ ...quotation, items })} className="btn-secondary flex items-center gap-2 text-sm">
            <Download className="w-4 h-4" /> Download PDF
          </button>
          {!quotation.lead_id && (
            <button onClick={() => onCreateLead(quotation)} className="btn-secondary flex items-center gap-2 text-sm">
              <UserPlus className="w-4 h-4" /> Create follow-up
            </button>
          )}
          {quotation.status === 'accepted' && (
            <button onClick={() => onConvert({ ...quotation, items, subtotal, tax_amount: taxAmount, total_amount: total })} className="btn-primary flex items-center gap-2 text-sm">
              <ArrowRightCircle className="w-4 h-4" /> Convert to Order
            </button>
          )}
        </div>
      </div>
    </div>
  );
}
