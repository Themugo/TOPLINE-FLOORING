export interface Service {
  id: string;
  name: string;
  slug: string;
  description: string;
  short_description: string | null;
  image_url: string;
  icon: string | null;
  features: string[];
  display_order: number;
  is_active: boolean;
  created_at: string;
  updated_at: string;
}

export interface Category {
  id: string;
  name: string;
  slug: string;
  description: string | null;
  image_url: string | null;
  display_order: number;
  is_active: boolean;
  created_at: string;
  updated_at: string;
}

export interface Product {
  id: string;
  category_id: string | null;
  name: string;
  slug: string;
  description: string | null;
  short_description: string | null;
  price: number;
  unit: string;
  image_url: string | null;
  gallery_urls: string[];
  featured: boolean;
  in_stock: boolean;
  display_order: number;
  is_active: boolean;
  brand_id: string | null;
  sku: string | null;
  meta_title: string | null;
  meta_description: string | null;
  stock_quantity: number;
  low_stock_threshold: number;
  related_products: string[];
  sale_price?: number | null;
  is_new_arrival?: boolean;
  is_best_seller?: boolean;
  is_clearance?: boolean;
  collection?: string | null;
  material?: string | null;
  origin_country?: string | null;
  warranty_years?: number | null;
  warranty_description?: string | null;
  thickness_mm?: number | null;
  weight_kg?: number | null;
  dimensions?: string | null;
  pack_size?: string | null;
  coverage_per_unit?: string | null;
  installation_method?: string | null;
  is_indoor?: boolean;
  is_outdoor?: boolean;
  room_suitability?: string[];
  slip_rating?: string | null;
  water_resistance?: string | null;
  abrasion_rating?: string | null;
  fire_rating?: string | null;
  barcode?: string | null;
  created_at: string;
  updated_at: string;
  category?: Category;
  brand?: ProductBrand;
  images?: ProductImage[];
  specifications?: ProductSpecification[];
  variants?: ProductVariant[];
  documents?: ProductDocument[];
  tags?: ProductTag[];
}

export interface ProductImage {
  id: string;
  product_id: string;
  image_url: string;
  alt_text: string | null;
  display_order: number;
  is_primary: boolean;
}

export interface ProductSpecification {
  id: string;
  product_id: string;
  spec_name: string;
  spec_value: string;
  display_order: number;
}

export interface ProductVariant {
  id: string;
  product_id: string;
  variant_name: string;
  sku: string | null;
  price_adjustment: number;
  stock_quantity: number;
  attributes: Record<string, unknown>;
  is_active: boolean;
  display_order: number;
  is_default: boolean;
  sale_price: number | null;
  thickness_mm: number | null;
  weight_kg: number | null;
  pack_size: string | null;
  barcode: string | null;
  low_stock_threshold: number;
}

export interface ProductDocument {
  id: string;
  product_id: string;
  document_name: string;
  document_url: string;
  document_type: string;
  display_order: number;
}

export interface ProductTag {
  id: string;
  name: string;
  slug: string;
}

export interface ProductBrand {
  id: string;
  name: string;
  slug: string;
  logo_url: string | null;
  description: string | null;
  website_url: string | null;
  is_active: boolean;
  display_order: number;
}

export interface Customer {
  id: string;
  name: string;
  email: string;
  phone: string;
  company: string | null;
  address: string | null;
  city: string | null;
  notes: string | null;
  created_at: string;
}

export interface Order {
  id: string;
  order_number: string | null;
  customer_id: string;
  customer_name: string;
  customer_email: string;
  customer_phone: string;
  total_amount: number;
  status: 'pending' | 'confirmed' | 'processing' | 'completed' | 'cancelled';
  notes: string | null;
  delivery_zone_id: string | null;
  delivery_address: string | null;
  delivery_charge: number;
  coupon_id: string | null;
  discount_amount: number;
  subtotal?: number;
  payment_status?: string;
  payment_method?: string | null;
  created_at: string;
  updated_at: string;
  items?: OrderItem[];
  delivery?: Delivery;
  delivery_zone?: DeliveryZone;
}

export interface OrderItem {
  id: string;
  order_id: string;
  product_id: string | null;
  variant_id: string | null;
  product_name: string;
  quantity: number;
  unit_price: number;
  created_at: string;
}

export interface HeroSlide {
  id: string;
  title: string;
  subtitle: string | null;
  description: string | null;
  image_url: string;
  background_image?: string | null;
  button_text: string | null;
  button_link: string | null;
  display_order: number;
  is_active: boolean;
  created_at: string;
  updated_at: string;
}

export interface Testimonial {
  id: string;
  name: string;
  role: string | null;
  company: string | null;
  content: string;
  avatar_url: string | null;
  rating: number;
  display_order: number;
  is_active: boolean;
  created_at: string;
}

export interface Partner {
  id: string;
  name: string;
  logo_url: string | null;
  website_url: string | null;
  display_order: number;
  is_active: boolean;
  created_at: string;
}

export interface Quotation {
  id: string;
  name: string;
  email: string;
  phone: string;
  company: string | null;
  project_type: string | null;
  area_size: string | null;
  location: string | null;
  message: string | null;
  status: QuotationStatus;
  quotation_number: string | null;
  valid_until: string | null;
  subtotal: number;
  tax_rate: number;
  tax_amount: number;
  total_amount: number;
  pdf_url: string | null;
  sent_at: string | null;
  last_sent_at?: string | null;
  responded_at: string | null;
  converted_order_id: string | null;
  lead_id: string | null;
  created_at: string;
  updated_at: string;
  items?: QuotationItem[];
}

export interface CartItem {
  product: Product;
  quantity: number;
  variant?: ProductVariant;
}

export interface AdminSettings {
  id: string;
  setting_key: string;
  setting_value: string;
  created_at: string;
  updated_at: string;
}

// New types for production features
export interface SiteSetting {
  id: string;
  setting_key: string;
  setting_value: Record<string, unknown>;
  created_at: string;
  updated_at: string;
}

export interface NavigationMenu {
  id: string;
  menu_name: string;
  location: string;
  label: string;
  href: string;
  parent_id: string | null;
  display_order: number;
  is_active: boolean;
  open_in_new_tab: boolean;
}

export interface ThemeSetting {
  id: string;
  theme_name: string;
  preset: string;
  primary_color: string;
  secondary_color: string;
  accent_color: string;
  heading_font: string;
  body_font: string;
  button_style: string;
  border_radius: number;
  spacing_scale: number;
  layout_style: 'classic' | 'showcase';
  is_active: boolean;
}

export interface HomepageSection {
  id: string;
  updated_at?: string | null;
  section_type: string;
  section_key: string;
  title: string | null;
  subtitle: string | null;
  content: {
    badge_text?: string; title?: string; subtitle?: string; description?: string;
    slide_interval?: number; overlay_opacity?: number;
    show_featured_products?: boolean; show_featured_services?: boolean;
    stats?: Array<{ value: string; label: string }>;
    paragraph_1?: string; paragraph_2?: string; image_url?: string;
    max_items?: number; limit?: number; view_all_text?: string;
    add_to_cart_text?: string; cta_text?: string; cta_link?: string;
    phone_button_text?: string; transition?: string;
    [key: string]: unknown;
  };
  display_order: number;
  is_active: boolean;
  background_color: string | null;
  background_image: string | null;
  padding: string;
}

export interface DeliveryZone {
  id: string;
  zone_name: string;
  regions: string[];
  base_charge: number;
  free_delivery_minimum: number | null;
  estimated_days: string;
  is_active: boolean;
  display_order: number;
}

export interface Delivery {
  id: string;
  order_id: string;
  zone_id: string | null;
  tracking_number: string | null;
  status: 'pending' | 'processing' | 'dispatched' | 'in_transit' | 'delivered' | 'failed';
  delivery_address: string | null;
  delivery_notes: string | null;
  scheduled_date: string | null;
  delivered_at: string | null;
  driver_name: string | null;
  driver_phone: string | null;
}

export interface Promotion {
  id: string;
  promo_type: 'banner' | 'flash_sale' | 'featured' | 'announcement' | 'popup';
  title: string;
  subtitle: string | null;
  description: string | null;
  image_url: string | null;
  link_url: string | null;
  link_text: string | null;
  discount_percent: number | null;
  discount_amount: number | null;
  start_date: string | null;
  end_date: string | null;
  is_active: boolean;
  display_order: number;
  position: string;
  background_color: string | null;
  text_color: string | null;
}

export interface Coupon {
  id: string;
  code: string;
  coupon_type: 'percentage' | 'fixed';
  discount_value: number;
  min_order_value: number | null;
  max_uses: number | null;
  current_uses: number;
  start_date: string | null;
  end_date: string | null;
  applies_to: 'all' | 'products' | 'categories';
  is_active: boolean;
}

export interface MediaFolder {
  id: string;
  name: string;
  parent_id: string | null;
  display_order: number;
}

export interface MediaFile {
  id: string;
  folder_id: string | null;
  filename: string;
  original_name: string | null;
  file_url: string;
  file_type: string | null;
  file_size: number | null;
  width: number | null;
  height: number | null;
  alt_text: string | null;
  title: string | null;
  caption?: string | null;
  description?: string | null;
  category?: string | null;
  featured?: boolean;
  sort_order?: number;
  hash?: string | null;
  webp_url?: string | null;
  avif_url?: string | null;
  responsive_sizes?: {
    thumbnail?: string;
    small?: string;
    medium?: string;
    large?: string;
  } | null;
  is_compressed?: boolean;
  compression_ratio?: number | null;
  is_public: boolean;
  created_at?: string;
  updated_at?: string;
}

export interface Project {
  id: string;
  title: string;
  slug: string;
  client_name: string | null;
  /** Explicit consent: when false the client name is withheld from the public portfolio view. */
  show_client_name?: boolean;
  service_type: string | null;
  category: string | null;
  location: string | null;
  project_date: string | null;
  completion_date: string | null;
  project_value: number | null;
  area_size: string | null;
  description: string | null;
  challenge: string | null;
  solution: string | null;
  results: string | null;
  summary?: string | null;
  image_url?: string | null;
  featured: boolean;
  is_active: boolean;
  display_order: number;
  status?: string | null;
  budget?: number | null;
  estimated_budget?: number | null;
  actual_expenses?: number | null;
  expense_items?: ProjectExpenseItem[];
  materials_used?: string | null;
  created_at?: string;
  updated_at?: string;
  images?: ProjectImage[];
}

export interface ProjectImage {
  id: string;
  project_id: string;
  image_url: string;
  image_type: 'before' | 'after' | 'progress' | 'other';
  caption: string | null;
  display_order: number;
}

export interface ProjectExpenseItem {
  id?: string;
  project_id?: string;
  category: string;
  description: string;
  estimated_amount: number;
  actual_amount: number;
  date?: string;
  notes?: string;
}

export interface ProjectTemplatePhase {
  id: string;
  name: string;
  estimated_days: number;
  tasks: string[];
}

export interface ProjectTemplate {
  id: string;
  name: string;
  category: string;
  service_type: string;
  description: string;
  default_materials: string;
  default_estimated_budget: number;
  default_area_size: string;
  phases: ProjectTemplatePhase[];
  default_expense_items?: ProjectExpenseItem[];
}

export type ProjectDocumentType =
  | 'contract'
  | 'site_survey'
  | 'completion_certificate'
  | 'safety_compliance'
  | 'other';

/** Row shape of public.project_documents (files live in the private-documents bucket). */
export interface ProjectDocument {
  id: string;
  project_id: string;
  file_name: string;
  doc_type: ProjectDocumentType;
  storage_bucket: 'private-documents';
  storage_path: string;
  mime_type: string;
  file_size_bytes: number;
  notes: string | null;
  uploaded_by: string | null;
  created_at: string;
  updated_at: string;
}

export interface AdminAlertNotification {
  id: string;
  type: string;
  title: string;
  message: string;
  project_id?: string;
  project_title?: string;
  crm_lead_id?: string;
  severity: 'info' | 'warning' | 'danger';
  created_at: string;
  read: boolean;
  action_label?: string;
}

export interface SeoPage {
  id: string;
  page_type: string;
  page_id: string | null;
  meta_title: string | null;
  meta_description: string | null;
  meta_keywords: string | null;
  og_title: string | null;
  og_description: string | null;
  og_image: string | null;
  canonical_url: string | null;
  structured_data: Record<string, unknown> | null;
  no_index: boolean;
  no_follow: boolean;
}

export interface InventoryMovement {
  id: string;
  product_id: string;
  variant_id: string | null;
  warehouse_id: string | null;
  movement_type: 'in' | 'out' | 'adjustment';
  quantity: number;
  previous_stock: number | null;
  new_stock: number | null;
  reference_type: string | null;
  reference_id: string | null;
  notes: string | null;
  created_by: string | null;
  created_at: string;
  product?: Product;
  variant?: { variant_name?: string | null } | null;
  warehouse?: Warehouse;
}

export interface InventoryAlert {
  id: string;
  product_id: string;
  variant_id: string | null;
  alert_type: string;
  threshold: number;
  current_stock: number;
  is_resolved: boolean;
  resolved_at: string | null;
  product?: Product;
}

export interface ActivityLog {
  id: string;
  action: string;
  entity_type: string | null;
  entity_id: string | null;
  details: Record<string, unknown>;
  ip_address: string | null;
  user_agent: string | null;
  created_at: string;
}

// ============================================================
// CRM
// ============================================================
export type LeadStatus = 'new' | 'contacted' | 'qualified' | 'proposal' | 'negotiating' | 'won' | 'lost';

export interface Lead {
  id: string;
  lead_number: string | null;
  customer_name: string;
  company_name: string | null;
  email: string | null;
  phone: string | null;
  preferred_contact_method: string | null;
  source: string | null;
  interested_products: string[];
  interested_services: string[];
  budget_range: string | null;
  project_location: string | null;
  project_address: string | null;
  lead_stage: string | null;
  assigned_to: string | null;
  follow_up_date: string | null;
  follow_up_notes: string | null;
  outcome: string | null;
  outcome_reason: string | null;
  communication_history: unknown[];
  created_by: string | null;
  created_at: string;
  updated_at: string;
  name?: string;
  company?: string | null;
  status?: LeadStatus;
  estimated_value?: number | null;
  lost_reason?: string | null;
  converted_customer_id?: string | null;
  converted_quotation_id?: string | null;
  notes?: string | null;
  lead_notes?: LeadNote[];
  lead_reminders?: LeadReminder[];
}

export interface LeadNote {
  id: string;
  lead_id: string;
  note: string;
  created_by: string | null;
  created_at: string;
}

export interface LeadReminder {
  id: string;
  lead_id: string;
  due_at: string;
  note: string | null;
  completed: boolean;
  completed_at: string | null;
  created_by: string | null;
  created_at: string;
}

// ============================================================
// Quotations (upgraded)
// ============================================================
export type QuotationStatus =
  | 'new' | 'contacted' | 'quoted' | 'won' | 'lost' // legacy values
  | 'draft' | 'sent' | 'negotiating' | 'accepted' | 'rejected' | 'converted';

export interface QuotationItem {
  id: string;
  quotation_id: string;
  product_id: string | null;
  description: string;
  quantity: number;
  unit: string;
  unit_price: number;
  line_total: number;
  display_order: number;
}

// ============================================================
// Invoicing
// ============================================================
export type InvoiceStatus = 'draft' | 'sent' | 'paid' | 'partial' | 'overdue' | 'cancelled';
export type PaymentMethod = 'cash' | 'mpesa' | 'bank_transfer' | 'card' | 'cheque' | 'other';

export interface Invoice {
  id: string;
  invoice_number: string;
  customer_id: string | null;
  order_id: string | null;
  quotation_id: string | null;
  customer_name: string;
  customer_email: string | null;
  customer_phone: string | null;
  billing_address: string | null;
  status: InvoiceStatus;
  subtotal: number;
  tax_rate: number;
  tax_amount: number;
  total_amount: number;
  amount_paid: number;
  due_date: string | null;
  notes: string | null;
  pdf_url: string | null;
  created_at: string;
  updated_at: string;
  items?: InvoiceItem[];
  payments?: Payment[];
}

export interface InvoiceItem {
  id: string;
  invoice_id: string;
  description: string;
  quantity: number;
  unit_price: number;
  line_total: number;
  display_order: number;
}

export interface Payment {
  id: string;
  invoice_id: string;
  amount: number;
  method: PaymentMethod;
  reference: string | null;
  paid_at: string;
  recorded_by: string | null;
  notes: string | null;
  created_at: string;
}

// ============================================================
// Inventory upgrade: suppliers & purchase orders
// ============================================================
export interface Supplier {
  id: string;
  name: string;
  contact_person: string | null;
  email: string | null;
  phone: string | null;
  address: string | null;
  notes: string | null;
  is_active: boolean;
  created_at: string;
  updated_at: string;
}

export type PurchaseOrderStatus = 'draft' | 'pending' | 'sent' | 'ordered' | 'partial' | 'received' | 'cancelled';

export interface PurchaseOrder {
  id: string;
  po_number: string;
  supplier_id: string | null;
  warehouse_id: string | null;
  status: PurchaseOrderStatus;
  expected_date: string | null;
  notes: string | null;
  created_by: string | null;
  created_at: string;
  updated_at: string;
  supplier?: Supplier;
  items?: PurchaseOrderItem[];
}

export interface PurchaseOrderItem {
  id: string;
  purchase_order_id: string;
  product_id: string | null;
  description: string;
  quantity_ordered: number;
  quantity_received: number;
  unit_cost: number;
  product?: Product;
}

// ============================================================
// Warehouse management
// ============================================================
export interface Warehouse {
  id: string;
  name: string;
  code: string | null;
  address: string | null;
  phone: string | null;
  manager_name: string | null;
  is_default: boolean;
  is_active: boolean;
  created_at: string;
  updated_at: string;
}

export interface WarehouseStock {
  id: string;
  warehouse_id: string;
  product_id: string;
  quantity: number;
  updated_at: string;
  warehouse?: Warehouse;
  product?: Product;
}

export type StockTransferStatus = 'completed' | 'cancelled';

export interface StockTransfer {
  id: string;
  transfer_number: string;
  from_warehouse_id: string | null;
  to_warehouse_id: string | null;
  product_id: string | null;
  quantity: number;
  status: StockTransferStatus;
  notes: string | null;
  created_by: string | null;
  created_at: string;
  from_warehouse?: Warehouse;
  to_warehouse?: Warehouse;
  product?: Product;
}
