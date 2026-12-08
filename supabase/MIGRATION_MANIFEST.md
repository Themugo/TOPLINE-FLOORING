# Topline Supabase Migration Set

The active `supabase/migrations/` directory is the deployable production sequence. Every active migration has a unique timestamp/version.

## Active order

1. `20260910000000_topline_canonical_schema.sql` — clean Topline baseline
2. `20260910090000_032_commerce_contract_hardening.sql`
3. `20260910100000_033_staff_rbac_audit_foundation.sql`
4. `20260910110000_topline_rpc_contracts.sql`
5. `20260910120000_catalogue_inventory_procurement_engine.sql`
6. `20260910130000_customer_portal_security.sql`
7. `20260910140000_sales_project_lifecycle.sql`
8. `20260910150000_project_delivery_field_operations.sql`
9. `20260910160000_finance_communications_analytics.sql`
10. `20260910170000_customer_journey_notifications.sql`
11. `20260911080000_039_admin_mutation_security.sql`
12. `20260911090000_040_communication_outbox_delivery.sql`
13. `20260911100000_041_system_health_observability.sql`
14. `20260911110000_042_order_delivery_lifecycle.sql`
15. `20260911120000_043_delivery_proof_and_customer_tracking.sql`
16. `20260911130000_045_installation_workforce.sql`
17. `20260911140000_046_project_cost_ledger.sql`
18. `20260911150000_047_warranty_after_sales.sql`
19. `20260911160000_048_ecommerce_stability_foundation.sql`
20. `20260911170000_049_payment_inventory_lifecycle_hardening.sql`
21. `20260911180000_054_refunds_and_payment_reconciliation.sql`
22. `20260911190000_055_reservation_expiry_and_operations.sql`
23. `20260912000000_056_public_tracking_privacy.sql`
24. `20260912010000_057_commerce_fulfillment_integrity.sql`
25. `20260912020000_058_authorization_order_operations_360.sql`
26. `20260912030000_059_fulfillment_operations_360.sql`
27. `20260912040000_launch_communications_worker.sql`
28. `20260912050000_production_infrastructure_rls_storage.sql`
29. `20260912100000_059_production_communications_worker.sql`
30. `20260912110000_060_sms_customer_notification_operations.sql`
31. `20260912120000_061_field_operations_360.sql`

`supabase/migrations_legacy/` is forensic reference material and is not part of a fresh production deployment.

## Production rule

Do not reset or destroy a live Topline production database. Establish the clean baseline in a disposable/local environment first, lint/test it, then reconcile it against the dedicated Topline Supabase project before deployment.

## Safe activation workflow

```cmd
npx supabase login
npx supabase link --project-ref cvjmfplhdlfvqnnmzqcp
npx supabase migration list --linked
npx supabase db push --dry-run --linked
```

Only after reconciliation is approved:

```cmd
npx supabase db push --linked
```

Never run `supabase db reset --linked` against a live project.

## Client configuration

The browser application uses:
- `VITE_SUPABASE_URL`
- `VITE_SUPABASE_PUBLISHABLE_KEY`

Never put a service-role or worker secret in a `VITE_*` variable.

- 20260912130000_062_finance_billing_operations_360.sql — Phase 10 Finance & Billing Operations 360

- 20260912140000_063_inventory_procurement_operations_360.sql — Phase 11 Inventory & Procurement Operations 360
- 20260912150000_064_customer_portal_360.sql — Phase 12 Customer Portal 360
- 20260912130100_062_sales_crm_360.sql — Phase 9 Sales & CRM Operations 360


## Current active chain (Phases 30–32 verification baseline)

The manifest contains 190 uniquely timestamped active migrations. The current source candidate ends with `20261208110000_enquiry_quotation_communication_flow.sql`.

`20261106120000_customer_auth_trigger_order_hardening.sql` was rewritten on 2026-12-08, before it reached production: Supabase blocks trigger DDL on `auth.users` for the `postgres` role (42501), so the signup-linking fix now lives in Topline's own functions (`link_customer_portal_identity`, called by both auth trigger functions). Covered by `supabase/tests/auth_trigger_order_regression.sql`. Run the complete verification suite before any linked database deployment. This source count is not confirmation that the migration has been applied remotely.

Current active chain additions: `20260930170000_service_catalog_and_communications_worker_hardening.sql`, `20260930180000_project_documents_private_storage.sql`, `20260930190000_staff_read_inactive_cms_catalog_rows.sql`, `20260930193000_private_document_policy_overlap_hardening.sql`, `20260930200000_project_templates.sql`, `20260930210000_close_legacy_public_read_policies.sql`, `20260930220000_projects_admin_contract_columns.sql`, `20260930230000_move_product_cost_prices_staff_only.sql`, `20260930240000_coupon_validation_throttle.sql`, `20260930250000_finance_permission_resource.sql`, `20261001090000_project_template_persistence_360.sql`, `20261001100000_admin_notification_state_360.sql`, `20261001110000_catalog_product_service_upload_integrity_360.sql`.

- `20260912210000_070_customer_service_sla_operations_360.sql` — Phases 80–82 Customer Service SLA & After-Sales Operations 360.

- `20260912230000_072_maintenance_retention_360.sql` — Phases 86–88 maintenance, renewal and retention operations 360.

- `20260913000000_073_customer_renewal_orchestration_360.sql` — Phases 89–91 Customer Renewal Orchestration 360.

- `20260913020000_075_project_delivery_360.sql` — Operation 2 Project Delivery 360: planning → workforce → materials → installation → progress → issues → cost → quality → customer sign-off.

- `20260913070000_080_communications_customer_journey_360.sql` — Operation 7 Communications & Customer Journey 360.

- `20260913080000_081_executive_operations_control_360.sql` — Operation 8 Executive Operations & Control Centre 360

- `20260913090000_082_reliability_observability_incident_response_360.sql` — Operation 10 Reliability, Observability & Incident Response 360.
- `20260913100000_083_business_continuity_disaster_recovery_360.sql` — Operation 11 Business Continuity & Disaster Recovery 360.

## Operation 12
- `20260913110000_084_data_governance_privacy_access_360.sql` — Data Governance, Privacy & Access Governance 360.

## Operation 13
- `20260913120000_085_identity_privileged_access_360.sql` — Identity & Privileged Access 360: controlled staff lifecycle, role changes and privileged-access approvals.

57. `20260913130000_086_quality_assurance_corrective_action_360.sql` — quality assurance and corrective action 360

- `20260913140000_087_health_safety_site_compliance_360.sql` — Operation 15 Health, Safety & Site Compliance 360.
- `20260913150000_088_client_owned_infrastructure_hardening.sql` — Operation 16 Client-Owned Supabase Integration & Infrastructure Hardening 360.

- `20260913210000_101_production_automation_control_360.sql` — Operation 17 Production Automation & Worker Control 360.


## Operation 18
- `20260914080000_102_theme_brand_governance_360.sql` — Theme & Brand Governance 360: version history, governed publication, audit notes, and controlled rollback.


## DB-9 — DB-11 Hardening
- `20260914100000_105_db_9_data_governance_privacy_hardening.sql` — Data governance/privacy query indexes and public/anonymous grant boundary hardening.
- `20260914100100_106_db_10_identity_privileged_access_hardening.sql` — Privileged-access and staff identity audit indexes plus public/anonymous grant boundary hardening.
- `20260914100200_107_db_11_quality_corrective_action_hardening.sql` — Quality inspection/corrective-action operational indexes and public/anonymous grant boundary hardening.

- `20260914101056_108_admin_authentication_authorization_360.sql` — Admin Authentication & Authorization 360: Auth identity verification, effective permission retrieval, least-privilege UI gating, inactivity lifecycle, and SECURITY DEFINER helper hardening.
- `20260914101403_109_admin_system_permission_boundary.sql` — Admin system permission boundary hardening.
- `20260914102545_admin_control_plane_privileged_operations_360.sql` — Admin control-plane privileged operations hardening.
- `20260914104315_110_customer_self_service_rpc_trust_boundary_360.sql` — Customer self-service RPC and public trust-boundary hardening.
- `20260914105846_111_payment_refund_provider_trust_boundary_360.sql` — Payment, refund and provider webhook trust-boundary hardening.
- `20260914114114_112_admin_no_code_site_control_plane_360.sql` — Admin no-code site control plane.
- `20260914115101_public_site_content_registry_360.sql` — Public site content registry and admin content control.
- `20260914122211_113_brevo_email_integration_360.sql` — Brevo transactional email integration and authentication configuration.

## Launch Repair — Service Catalogue & Communications

89. `20260930170000_service_catalog_and_communications_worker_hardening.sql` — service catalogue contract reconciliation and scheduled communications delivery hardening.

## Project Documents

90. `20260930180000_project_documents_private_storage.sql` — `project_documents` metadata table (RLS, audit trigger) and project-scoped policies on the existing `private-documents` bucket; replaces the localStorage/sample-data document manager.
91. `20260930190000_staff_read_inactive_cms_catalog_rows.sql` — staff SELECT policies so admins can create, see, deactivate and re-activate inactive CMS/catalogue rows (services, products, categories, hero slides, etc.).
92. `20260930200000_project_templates.sql` — database-backed `project_templates` (RLS, audit) replacing browser localStorage and sample templates.
93. `20260930210000_close_legacy_public_read_policies.sql` — drops legacy `public_read USING (true)` policies that voided `is_active` restrictions; publishes projects only through the `public_projects` view and makes the base table staff-only.
94. `20260930220000_projects_admin_contract_columns.sql` — adds `materials_used`, `estimated_budget`, `actual_expenses`, `expense_items` to `projects` (admin screen contract); `materials_used` published via `public_projects`.
95. `20260930230000_move_product_cost_prices_staff_only.sql` — moves `cost_price` from the public product/variant tables into the staff-only `product_cost_prices` table (existing values preserved).
96. `20260930240000_coupon_validation_throttle.sql` — per-caller throttle on failed anonymous coupon lookups (10 failures / 10 min); successful validations unaffected.
97. `20260930250000_finance_permission_resource.sql` — defines the `finance` permission resource required by payment/refund RPCs and policies, granted to the same roles that hold `payments`.


## Communications certification and release gate
- `20261002130000_customer_registration_and_reconciliation_360.sql` — customer registration/reconciliation 360.
- `20261002140000_communications_comm_01_03_contract_state_matching_360.sql` — COMM-01–03.
- `20261002150000_communications_comm_04_06_provider_templates_routing_360.sql` — COMM-04–06.
- `20261002160000_communications_comm_07_09_customer_admin_360.sql` — COMM-07–09.
- `20261002170000_communications_comm_10_12_conversations_scheduler_activation_360.sql` — COMM-10–12.
- `20261002180000_communications_comm_13_17_certification_observability_release_360.sql` — COMM-13–17 certification evidence, incidents, and fail-closed release gate.

## Current active chain — payment and communications hardening (2026-10-02)

The current active chain contains 161 uniquely timestamped active migrations. The latest migrations are:

- `20261001110000_catalog_product_service_upload_integrity_360.sql` — catalogue/product/service upload integrity hardening.
- `20261002130000_customer_registration_and_reconciliation_360.sql` — customer registration, verified identity binding and dashboard reconciliation.
- `20261002140000_communications_comm_01_03_contract_state_matching_360.sql` — communications event/state/matching hardening.
- `20261002150000_communications_comm_04_06_provider_templates_routing_360.sql` — provider contracts, templates and routing.
- `20261002160000_communications_comm_07_09_customer_admin_360.sql` — customer/admin communications 360.
- `20261002170000_communications_comm_10_12_conversations_scheduler_activation_360.sql` — inbound conversations, scheduler and provider activation controls.
- `20261002180000_communications_comm_13_17_certification_observability_release_360.sql` — communications certification, observability and release gates.
- `20261002190000_payment_gateway_customer_visibility_admin_control_360.sql` — customer-visible payment gateway catalogue and Admin Control boundary.
- `20261002200000_payment_initiation_reconciliation_360.sql` — payment attempts, Pay Now, provider initiation, callbacks and reconciliation.
- `20261002210000_payment_provider_certification_activation_360.sql` — provider certification, production release gates and stale-attempt recovery.
- `20261004100000_fix_customer_portal_data_volatility.sql` — `get_customer_portal_data()` writes `last_login` but was STABLE, which PostgreSQL rejects at call time; now VOLATILE.
- `20261004110000_fix_payment_event_payload_hash.sql` — payment provider event functions called the nonexistent `pg_catalog.digest()`; they now use the built-in `sha256()`. Without this no M-Pesa or card callback could record a payment.
- `20261004120000_fix_runtime_sql_errors.sql` — eight functions raised at call time (`min(uuid)` does not exist; unknown columns). The quotation form, customer sign-up trigger, inbound communications and five staff dashboards were unusable. Found with plpgsql_check; now covered by `supabase/tests/plpgsql_static_analysis.sql` and `supabase/tests/runtime_contracts.sql`.
- `20261004130000_allow_queued_customer_communications.sql` — `queue_customer_message()` logs status `queued`, which the CHECK constraint rejected; staff could not send any customer message.

- `20261015140000_reconcile_existing_verified_customer_portal_links.sql` — safely backfills missing links only for email-verified Auth users with exactly one normalized customer email match and no existing identity/customer mapping.

## 2026-10-15 email communication closure

- `20261015180000_email_quotation_and_brevo_marketing_sync_360.sql` — queues admin/customer quotation emails and consent-gated Brevo marketing-list synchronization through the existing communication worker.

## Migrations added after the last manifest refresh (audited 2026-10-16)

These files were present in `supabase/migrations/` but not yet listed above. Apply order is the filename timestamp.

- `20260912160000_065_backup_export_operations_360.sql`
- `20260912170000_066_sales_project_lifecycle_360_hardening.sql`
- `20260912180000_067_communications_provider_response_360.sql`
- `20260912190000_068_finance_communications_analytics_360_hardening.sql`
- `20260912200000_069_reporting_operational_intelligence_360.sql`
- `20260912220000_071_service_quality_warranty_feedback_360.sql`
- `20260913010000_074_commercial_lifecycle_360.sql`
- `20260913030000_076_supply_chain_360.sql`
- `20260913040000_077_finance_control_360.sql`
- `20260913050000_078_fulfillment_delivery_control_360.sql`
- `20260913060000_079_customer_lifecycle_360.sql`
- `20260913160000_089_production_security_rpc_exposure_hardening_360.sql`
- `20260913161000_090_sensitive_control_table_rls_baseline_360.sql`
- `20260913162000_091_function_privilege_boundary_and_search_path_hardening_360.sql`
- `20260913163000_092_foreign_key_index_architecture_360.sql`
- `20260913164000_093_index_dedup_and_rls_initplan_hardening_360.sql`
- `20260913170000_094_application_security_trust_boundary_360.sql`
- `20260913180000_095_rpc_authorization_certification_360.sql`
- `20260913181000_096_rls_policy_executor_boundary_repair_360.sql`
- `20260913183000_097_private_document_storage_boundary_360.sql`
- `20260913190000_098_production_communications_integration_hardening_360.sql`
- `20260913195000_099_payment_webhook_reconciliation_360.sql`
- `20260913200000_100_customer_self_service_experience_360.sql`
- `20260914081000_db_2_authorization_grants_hardening.sql`
- `20260914082000_db_3_5_rpc_security_schema_integrity_360.sql`
- `20260914090000_103_db_6_8_payments_communications_storage_hardening_360.sql`
- `20260914090100_104_db_7_customer_communications_grant_cleanup.sql`
- `20261002220000_payment_customer_ux_and_mpesa_hardening_360.sql`
- `20261003090000_customer_portal_order_payment_fields.sql`
- `20261016090000_public_write_surface_and_email_abuse_controls_360.sql`
- `20261016120000_outbound_message_abuse_guards_360.sql`
- `20261016150000_catalog_visibility_and_internal_function_exposure_360.sql`
- `20261016170000_query_path_indexes_360.sql`
- `20261016190000_inbound_message_size_limits_360.sql`
- `20261020090000_marketing_consent_consistency_360.sql`
- `20261020110000_guest_to_registered_continuity_360.sql`
- `20261020130000_customer_notification_status_guard_360.sql`
- `20261022090000_buyer_onboarding_and_enquiry_emails_360.sql`
- `20261102120000_order_payment_recovery_hardening.sql` — late payment recovery and out-of-order callback protection
- `20261102150000_portfolio_client_consent_and_review_privacy.sql` — explicit per-project consent before a client name is public (`projects.show_client_name`, default false); anon can no longer read `product_reviews.customer_id`
- `20261102180000_channel_gated_outbox_claim.sql` — outbox worker claims only channels whose provider is configured (email-first launch); stale SMS/WhatsApp rows cancelled after 72h
- `20261102190000_business_payment_accounts.sql` — staff-managed bank / M-Pesa payment details (`business_payment_accounts`, audited, RLS by settings permission) and `get_customer_payment_accounts()` for the customer portal
- `20261103100000_payment_settings_permissions_and_portal_claim.sql` — seeds `settings:insert/delete` (fixes payment details not saving) and adds `claim_customer_portal_access()` self-service portal repair
- `20261103120000_staff_read_site_settings_and_product_children.sql` — restores staff SELECT on `site_settings` and on child rows of draft products (variants, images, specs, documents, tag/collection links) after the public read allow-lists
- `20261103140000_customer_quotation_response.sql` — `respond_to_customer_quotation()` lets the owning customer accept, decline or request changes on an open quotation
- `20261103141000_customer_portal_hide_drafts.sql` — portal 360 no longer returns draft quotations/invoices
- `20261103150000_customer_quotation_accept_creates_order.sql` — customer acceptance now creates the order and project via `private.convert_quotation_to_order_core()` (conversion failure never undoes the acceptance)
- `20261103160000_enquiry_alert_site_settings_fallback.sql` — staff new-enquiry alerts fall back to the contact email in Admin > Site Settings (previously skipped silently when no communications/CMS address existed)
- `20261103170000_new_domain_defaults.sql` — site URL helper and default Brevo sender/reply-to move to toplinefloorandwaterproofing.co.ke
- `20261104100000_automation_scheduler_and_comms_gaps.sql` — in-database scheduler (pg_cron + pg_net + Vault), `automation_job_settings`, Run now/Pause RPCs, staff alerts for orders/payments/quotation responses/service cases, payment receipt, SMS/WhatsApp channel gating, stale-message expiry, invoice reminders job
- `20261104110000_manual_payment_gateway_default.sql` — manual payment (M-Pesa Till/Paybill/bank) gateway enabled by default; `get_public_payment_accounts()` for guests
- `20261104120000_site_control_gateway_read_grant.sql` — restores staff SELECT on `payment_gateway_methods` (Site Control failed to load without it)
- `20261104130000_automation_dispatch_diagnostics.sql` — `get_automation_dispatch_log()` exposes recent worker call responses (401/404/5xx) to staff on the Automation page
- `20261104140000_manual_payment_always_available.sql` — idempotently re-asserts the manual payment method as enabled, customer-visible and checkout-capable
- `20261104150000_staff_registration_and_owner_protection.sql` — staff invitations and auto-accept registration, rights catalogue, hierarchy rules and absolute owner protection (triggers + RPCs)
- `20261104160000_tax_settings_and_receipt_breakdown.sql` — configurable tax (default Kenya VAT 16%, KRA PIN), public allow-list for tax_settings, itemised subtotal/discount/delivery/VAT-included lines on order and payment emails
- `20261104170000_manual_payment_confirmation_and_receipts.sql` — staff confirm manual payments (reference required, duplicate-reference and overpayment guards), shared receipt builder, resend receipt; same ledger as automatic provider payments
- `20261104180000_about_page_public_setting.sql` — allow-lists the about_page setting for public reading (About page editor)

- `20261106120000_customer_auth_trigger_order_hardening.sql` — orders the customer-registration trigger before verified portal-link binding so auto-confirmed signups cannot miss the customer profile created in the same Auth INSERT.

- `20261106130000_inventory_stock_adjustment_hardening.sql` — permits zero stock counts; makes warehouse counts adjust global stock by the warehouse delta; audits variant stock and paid variant consumption against the exact variant; blocks deletion of warehouses holding stock and hard deletion of variants with stock/history; serializes stock transfers; validates product-linked, whole-unit purchase order receipts; automatically creates, updates, resolves and backfills low-stock alerts for products and variants.

- `20261106140000_cart_checkout_variant_integrity.sql` — prevents order lines from bypassing active variant-level stock and validates product/variant ownership.
- `20261106150000_audit4_payment_target_integrity.sql` … `20261106230000_audit12_journey_regression_hardening.sql` (audit4–audit12) — a parallel audit pass that reached GitHub but not the 2026-12-06 project export or the live database. Reconciled on 2026-12-08: audit11/audit12 lost a `storage.objects` ALTER TABLE that Supabase rejects (42501), and audit12's rewrite of the contact email to an invalid address was removed (the confirmed address is applied by `20261208090000`). Their surviving function versions (payment callback target/stale-failure integrity, delivery-callback channel/provider correlation, delivery action guards, idempotent scheduler re-sync) were applied to live by `supabase/live-apply/TOPLINE-LIVE-RECONCILE-AUDIT4-12-2026-12-08.sql`.
- `20261107100000_order_fulfillment_finance_integrity.sql` — makes same-state order cancellation replay-safe (coupon use is released once), enforces valid order status transitions, prevents cancellation after dispatch/delivery, cancels and audits pre-dispatch deliveries, and binds refund requests to a single payment transaction with per-transaction balance checks and accurate fully-refunded status derivation.
- `20261107110000_payment_initiation_atomic_reservation.sql` — serializes payment-attempt creation under an order/invoice row lock; atomically inserts the payment transaction and attempt, rechecks the outstanding balance, and blocks concurrent online charge attempts across different idempotency keys.

- `20261107120000_finance_refund_reconciliation_hardening.sql` — enforces order-before-refund lock ordering to prevent refund/reconciliation deadlocks, records refund outcomes in the finance control event ledger, validates completable refund states, and derives fully-refunded status from actual successful payment totals (including partial-payment refunds).

- `20261107130000_customer_document_access_hardening.sql` — grants authenticated customers read-only access to documents attached to their own projects, issues customer-scoped private document metadata, retains short-lived signed URL access, and closes a Storage UPDATE path-ownership gap for customer-owned objects.

- `20261107140000_communications_delivery_callback_hardening.sql` — routes Africa's Talking SMS delivery reports through the shared monotonic provider-event ledger, restricts the callback RPC to service role, validates callback references/cost, and prevents stale provider callbacks from downgrading newer delivery states.

- `20261107150000_finance_invoice_lifecycle_hardening.sql` — validates invoice lifecycle changes against the canonical payment ledger; prevents unsupported partial/paid/overdue statuses; repairs stale invoice totals during refresh; aligns finance snapshot authorization with the reporting permission; pins function search paths and explicitly revokes anonymous/PUBLIC execution.

- `20261107160000_phase11_inventory_procurement_access_and_snapshot_hardening.sql` — aligns Inventory & Procurement 360 snapshot/reconciliation RPCs with the route's `inventory:select` permission, fixes procurement event read-policy action, includes inactive warehouse rows in orphan reconciliation, and explicitly revokes PUBLIC/anon execution from privileged procurement RPCs.
- `20261107170000_customer_portal_identity_data_minimization.sql` — narrows the authenticated customer portal RPC identity object to explicit customer-facing fields and retains the current draft exclusions, empty search path and authenticated-only execution grant.
- `20261107180000_phase13_export_integrity_and_audit_access_hardening.sql` — replaces the effective operational export RPC with a deterministic SHA-256 digest over the allowlisted data tables, stabilizes row ordering, and restricts export-event reads to staff with `system.read`.
- `20261107120100_phase_16_quotation_order_project_integrity.sql` — hardens quotation-to-order-to-project conversion with complete permission requirements, fail-closed customer email validation, normalized-email serialization, downstream-link integrity checks for idempotent retries, and explicit authenticated-only RPC execution.
- `20261107190000_phase_17_site_visit_execution_integrity.sql` — hardens canonical site-visit scheduling with required project-insert authorization, quotation/customer/project relationship validation, active-staff assignment, past-time and bounded-input rejection, and prevents status-only rescheduling while retaining transactional status audit events.

- `20261107200000_phase_18_inbound_provider_identity_hardening.sql` — requires stable provider message IDs for inbound email/SMS/WhatsApp responses, validates bounded provider payload fields, and guarantees retries cannot duplicate customer timeline entries or staff notifications.

- `20261107210000_phase_19_order_confirmation_delivery_reliability.sql` — Phase 19 order confirmation event-to-outbox restoration, unambiguous legacy customer matching, and staff order-delivery evidence RPC.
- `20261107220000_g18_data_governance_privacy_evidence_hardening.sql` — requires evidence references before closing data-subject requests; enforces independent staff access review, bounded role snapshots, and findings for adverse access outcomes.

- `20261107230000_g19_hse_site_safety_integrity.sql` — hardens HSE site readiness, incident controls and corrective-action lifecycle transitions with evidence-backed closure and independent verification.
- `20261107240000_g20_data_subject_identity_verification.sql` — persists identity-verification evidence for data-subject requests, blocks successful completion until identity verification is recorded, and exposes only the verification timestamp in the staff governance snapshot.

- `20261110130000_g19_hse_transition_and_independent_verification.sql` — enforces complete site-readiness capture, required corrective-action owner/due date, sequential event/action transitions, resolved-to-closed progression, terminal closure and verification by a staff member other than the assigned action owner.

- `20261110140000_g19_hse_dashboard_evidence_and_owner_validation.sql` — returns recorded site ownership, emergency/PPE readiness, immediate-control evidence and independent action verification to the authorized HSE dashboard; validates active staff owners and future corrective-action due dates.
- `20261112090000_payment_attempt_expiry_scheduler.sql` — schedules expiry of stale M-Pesa/card payment attempts (new `expire_payment_attempts` job, every 10 minutes), excludes manually confirmed bank transfers from expiry, and adds the job to the worker allow-list.
- `20261114100000_staff_update_order_delivery_address.sql` — staff-only `update_order_delivery_address` RPC so orders without an address (for example converted from quotations) can be made dispatchable; address only, pricing untouched.
- `20261114110000_reconcile_order_payment_totals_partial_refund.sql` — aligns the staff "Reconcile payments" rule with refund completion: a fully paid order stays `paid` after a partial refund instead of being relabelled `partial`.
- `20261114120000_public_site_settings_allowlist.sql` — adds the public-by-nature `site_settings` keys (contact, brand, social links, hours, footer and public CMS page content) to the anonymous read allow-list, so visitors see what staff save instead of built-in defaults.
- `20261116100000_refund_paid_customer_notification.sql` — notifies the customer when a refund is paid out (new `refund.status` rule and trigger on `payment_refunds`), de-duplicated by the existing event-key mechanism.
- `20261118100000_orders_always_get_an_order_number.sql` — assigns an order number to every inserted order (quotation-converted orders had none) and backfills existing blanks.
- `20261120100000_customer_delivery_emails_plain_language.sql` — delivery emails only at meaningful moments (out for delivery, on its way, delivered, delayed) in plain language instead of five emails quoting raw status values.
- `20261124100000_keep_stock_while_payment_in_progress.sql` — unpaid orders keep their stock while a payment attempt is inside its own window (M-Pesa in flight, 72-hour bank transfer) instead of being cancelled at a flat 24 hours; abandoned orders still expire.
- `20261207090000_inbound_worker_restore_matching_and_size_bounds.sql` — restores what the Phase 18 rewrite of `record_inbound_communication_worker` dropped: unique-only customer matching (an address/number shared by two customers is flagged `ambiguous` for staff review instead of being attached to the oldest customer), match status/reason, conversation threading, the staff review alert, and size bounds (oversized fields truncated, raw payload over 64 KB replaced by a marker). Keeps the mandatory provider message ID and idempotent retries.
- `20261207091000_browser_role_privilege_drift_hardening.sql` — re-sweeps every public table to revoke TRUNCATE/TRIGGER/REFERENCES from `anon`/`authenticated` and anonymous writes (except `page_visits`), and changes the default privileges so tables created by future migrations never receive them (`business_payment_accounts` had kept TRUNCATE for signed-in users; TRUNCATE bypasses RLS). Revokes anonymous EXECUTE on the staff-only `save_site_page_block`.
- `20261208090000_company_contact_email_update.sql` — the business email changed to `toplinefloorandwaterproofing@gmail.com`; replaces the old address (`toplineflooringandwaterproofin@gmail.com`) in company CMS/settings content (contact page, footer, FAQ, SEO, page blocks). Customer data is not touched. Re-runnable.
- `20261208100000_database_linter_hardening.sql` — clears the Supabase database-linter defects: pins `search_path` on `communication_delivery_state_rank`, `set_project_template_created_by` and `set_project_template_updated_at`; indexes four unindexed foreign keys (certification runs, provider certifications, project documents, project templates); drops three exact duplicate indexes (canonical copies kept); rewrites two policies to evaluate `auth.uid()` once per statement. Records why deny-all internal tables, separate permissive policies and the `public_projects` privacy view are intentional. Guarded by `supabase/tests/database_linter_regression.sql`. Re-runnable.
- `20261208110000_enquiry_quotation_communication_flow.sql` — end-to-end fix of the enquiry → quotation → communication flow: intake stores company and area in their own fields (`submit_quotation_request` gains optional `p_company`, `p_area_size`); contact alerts show the visitor's subject; sending assigns a `QT-YYYY-NNNNN` number and a 30-day validity (editable via `set_quotation_valid_until`) and always emails the itemised quotation to the request's address with replies to the staff inbox (the generic one-line "sent" email is dropped); status changes follow the sales flow and "converted" happens only through conversion; items lock once sent/closed; staff decisions no longer raise the "customer responded" alert; leads follow the quotation; inbound replies are linked to their quotation (reference or unique open quotation) and logged on the lead; new daily `quotation_follow_ups` job (customer reminder, expiry notice, staff digest); portal receives validity, subtotal and VAT. Guarded by `supabase/tests/quotation_communication_flow_regression.sql`.
