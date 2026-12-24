--
-- PostgreSQL database dump
--

\restrict dJIMSQNQtWxh7Ld7fQx2XxR8rnRAtXnbQAKbygv4msx2gXWa9FeUa3u7UvTagbo

-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.12 (Ubuntu 17.12-1.pgdg26.04+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: create_account(text, text, text, uuid, numeric, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_account(p_name text, p_type text, p_cash_bank_kind text DEFAULT NULL::text, p_parent_account_id uuid DEFAULT NULL::uuid, p_opening_balance numeric DEFAULT 0, p_opening_balance_type text DEFAULT 'debit'::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_account_id uuid;
  v_equity_account_id uuid;
  v_debit numeric;
  v_credit numeric;
begin
  if not coalesce((select is_admin from public.profiles where id = auth.uid()), false) then
    raise exception 'Admin only';
  end if;
  if p_opening_balance_type not in ('debit', 'credit') then
    raise exception 'Opening balance type must be debit or credit';
  end if;

  insert into public.chart_of_accounts (name, type, cash_bank_kind, parent_account_id)
  values (p_name, p_type, case when p_type = 'cash_bank' then p_cash_bank_kind else null end, p_parent_account_id)
  returning id into v_account_id;

  if p_opening_balance > 0 then
    select id into v_equity_account_id from public.chart_of_accounts where name = 'Opening Balance Equity' and is_system limit 1;

    if p_opening_balance_type = 'debit' then
      v_debit := p_opening_balance; v_credit := 0;
    else
      v_debit := 0; v_credit := p_opening_balance;
    end if;

    insert into public.ledger_entries (entry_date, account_id, debit, credit, reference_type, reference_id, narration)
    values (current_date, v_account_id, v_debit, v_credit, 'opening_balance', v_account_id, 'Opening balance');
    insert into public.ledger_entries (entry_date, account_id, debit, credit, reference_type, reference_id, narration)
    values (current_date, v_equity_account_id, v_credit, v_debit, 'opening_balance', v_account_id, 'Opening balance — ' || p_name);
  end if;

  return v_account_id;
end; $$;


--
-- Name: create_expense(date, uuid, uuid, text, text, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_expense(p_expense_date date, p_expense_account_id uuid, p_cash_bank_account_id uuid, p_brand_key text, p_description text, p_amount numeric) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_expense_id uuid;
begin
  if not public.has_permission('entry_expense', 'create') then
    raise exception 'Not permitted to create expenses';
  end if;
  if p_amount <= 0 then raise exception 'Amount must be positive'; end if;

  insert into public.expenses (expense_date, expense_account_id, cash_bank_account_id,
                                brand_key, description, amount, created_by)
  values (p_expense_date, p_expense_account_id, p_cash_bank_account_id,
          p_brand_key, p_description, p_amount, auth.uid())
  returning id into v_expense_id;

  insert into public.ledger_entries (entry_date, account_id, debit, credit, reference_type, reference_id)
  values (p_expense_date, p_expense_account_id, p_amount, 0, 'expense', v_expense_id);
  insert into public.ledger_entries (entry_date, account_id, debit, credit, reference_type, reference_id)
  values (p_expense_date, p_cash_bank_account_id, 0, p_amount, 'expense', v_expense_id);

  return v_expense_id;
end; $$;


--
-- Name: create_invoice(text, text, text, uuid, date, jsonb, text, uuid, numeric, numeric, numeric, numeric, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_invoice(p_invoice_type text, p_brand_key text, p_category text, p_party_id uuid, p_invoice_date date, p_items jsonb, p_supplier_invoice_no text DEFAULT NULL::text, p_linked_order_id uuid DEFAULT NULL::uuid, p_transport numeric DEFAULT 0, p_loading numeric DEFAULT 0, p_discount numeric DEFAULT 0, p_tax numeric DEFAULT 0, p_customer_po_no text DEFAULT NULL::text, p_narration text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_page text := 'entry_purchase';
  v_invoice_id uuid;
  v_invoice_no text;
  v_subtotal numeric := 0;
  v_total numeric := 0;
  v_item jsonb;
  v_item_id uuid;
  v_is_service boolean;
  v_party_account uuid;
  v_trade_account uuid;
  v_ledger_narration text;
begin
  if p_invoice_type in ('sale', 'sale_order', 'sale_return') then
    v_page := 'entry_sale';
  end if;
  if not public.has_permission(v_page, 'create') then
    raise exception 'Not permitted to create % invoices', p_invoice_type;
  end if;
  if jsonb_array_length(p_items) = 0 then
    raise exception 'Invoice must have at least one line item';
  end if;
  for v_item in select * from jsonb_array_elements(p_items) loop
    if (v_item->>'quantity')::numeric <= 0 then
      raise exception 'Line quantity must be greater than zero';
    end if;
    if (v_item->>'rate')::numeric < 0 then
      raise exception 'Line rate cannot be negative';
    end if;
  end loop;

  select ledger_account_id into v_party_account from public.parties where id = p_party_id;
  select id into v_trade_account from public.chart_of_accounts
    where type = case when p_invoice_type in ('sale','sale_order','sale_return') then 'sales' else 'purchase' end
      and brand_key = p_brand_key
    limit 1;

  v_invoice_no := public.next_invoice_no(p_invoice_type);

  insert into public.invoices (
    invoice_no, invoice_type, brand_key, category, party_id, invoice_date, created_by,
    supplier_invoice_no, linked_order_id, transport_charges, loading_charges, discount_amount, tax_amount,
    customer_po_no, narration
  )
  values (
    v_invoice_no, p_invoice_type, p_brand_key, p_category, p_party_id, p_invoice_date, auth.uid(),
    p_supplier_invoice_no, p_linked_order_id, coalesce(p_transport,0), coalesce(p_loading,0),
    coalesce(p_discount,0), coalesce(p_tax,0), p_customer_po_no, p_narration
  )
  returning id into v_invoice_id;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_item_id := nullif(v_item->>'item_id', '')::uuid;
    v_is_service := coalesce(v_item->>'item_type', 'product') = 'service';

    insert into public.invoice_items (
      invoice_id, quantity, unit, rate, description, item_id, narration,
      reserved_for_party_id, fulfilled_from_item_id, color, gsm
    )
    values (v_invoice_id,
            (v_item->>'quantity')::numeric,
            v_item->>'unit',
            (v_item->>'rate')::numeric,
            v_item->>'description',
            v_item_id,
            nullif(v_item->>'narration', ''),
            nullif(v_item->>'reserved_for_party_id', '')::uuid,
            nullif(v_item->>'fulfilled_from_item_id', '')::uuid,
            nullif(v_item->>'color', ''),
            nullif(v_item->>'gsm', ''));
    v_subtotal := v_subtotal + (v_item->>'quantity')::numeric * (v_item->>'rate')::numeric;

    if not v_is_service and v_item_id is not null and p_invoice_type in ('purchase','purchase_order') then
      if p_invoice_type = 'purchase' then
        insert into public.stock_movements (item_id, movement_date, quantity_in, unit, reference_type, reference_id)
        values (v_item_id, p_invoice_date, (v_item->>'quantity')::numeric, v_item->>'unit', 'purchase_bill', v_invoice_id);
        update public.items set last_purchase_rate = (v_item->>'rate')::numeric where id = v_item_id;
      end if;
    elsif not v_is_service and v_item_id is not null and p_invoice_type = 'purchase_return' then
      insert into public.stock_movements (item_id, movement_date, quantity_out, unit, reference_type, reference_id)
      values (v_item_id, p_invoice_date, (v_item->>'quantity')::numeric, v_item->>'unit', 'purchase_return', v_invoice_id);
    elsif not v_is_service and v_item_id is not null and p_invoice_type = 'sale' then
      insert into public.stock_movements (item_id, movement_date, quantity_out, unit, reference_type, reference_id)
      values (v_item_id, p_invoice_date, (v_item->>'quantity')::numeric, v_item->>'unit', 'sale_bill', v_invoice_id);
      update public.items set last_sale_rate = (v_item->>'rate')::numeric where id = v_item_id;
    elsif not v_is_service and v_item_id is not null and p_invoice_type = 'sale_return' then
      insert into public.stock_movements (item_id, movement_date, quantity_in, unit, reference_type, reference_id)
      values (v_item_id, p_invoice_date, (v_item->>'quantity')::numeric, v_item->>'unit', 'sale_return', v_invoice_id);
    elsif v_is_service and v_item_id is not null and p_invoice_type in ('purchase','purchase_return') then
      update public.items set last_purchase_rate = (v_item->>'rate')::numeric where id = v_item_id;
    elsif v_is_service and v_item_id is not null and p_invoice_type = 'sale' then
      update public.items set last_sale_rate = (v_item->>'rate')::numeric where id = v_item_id;
    end if;
  end loop;

  select string_agg(distinct x, '; ') into v_ledger_narration
    from jsonb_array_elements(p_items) e, lateral (select nullif(e->>'narration', '') as x) s
    where x is not null;
  v_ledger_narration := coalesce(v_ledger_narration, p_narration);

  if p_invoice_type in ('purchase_order', 'sale_order') then
    update public.invoices set total_amount = v_subtotal where id = v_invoice_id;
    return v_invoice_id;
  end if;

  v_total := v_subtotal + coalesce(p_transport,0) + coalesce(p_loading,0)
             + coalesce(p_tax,0) - coalesce(p_discount,0);
  update public.invoices set total_amount = v_total where id = v_invoice_id;

  if p_invoice_type = 'sale' then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_party_account, p_party_id, v_total, 0, 'invoice', v_invoice_id, v_ledger_narration, v_invoice_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_trade_account, p_party_id, 0, v_total, 'invoice', v_invoice_id, v_ledger_narration, v_invoice_no);
  elsif p_invoice_type = 'purchase' then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_trade_account, p_party_id, v_total, 0, 'invoice', v_invoice_id, v_ledger_narration, v_invoice_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_party_account, p_party_id, 0, v_total, 'invoice', v_invoice_id, v_ledger_narration, v_invoice_no);
  elsif p_invoice_type = 'purchase_return' then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_party_account, p_party_id, v_total, 0, 'invoice', v_invoice_id, v_ledger_narration, v_invoice_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_trade_account, p_party_id, 0, v_total, 'invoice', v_invoice_id, v_ledger_narration, v_invoice_no);
  else
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_trade_account, p_party_id, v_total, 0, 'invoice', v_invoice_id, v_ledger_narration, v_invoice_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_party_account, p_party_id, 0, v_total, 'invoice', v_invoice_id, v_ledger_narration, v_invoice_no);
  end if;

  return v_invoice_id;
end; $$;


--
-- Name: create_item(text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_item(p_name text, p_category text, p_default_unit text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_item_id uuid;
begin
  if not (public.has_permission('entry_purchase','create')
          or public.has_permission('entry_sale','create')) then
    raise exception 'Not permitted to add items';
  end if;

  insert into public.items (name, category, default_unit, created_by)
  values (p_name, p_category, p_default_unit, auth.uid())
  returning id into v_item_id;

  return v_item_id;
end; $$;


--
-- Name: create_item(text, text, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_item(p_name text, p_category text, p_default_unit text, p_fabric_group text DEFAULT NULL::text, p_composition text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_item_id uuid;
begin
  if not (public.has_permission('entry_purchase','create')
          or public.has_permission('entry_sale','create')
          or public.has_permission('item_master','create')) then
    raise exception 'Not permitted to add items';
  end if;

  insert into public.items (name, category, default_unit, fabric_group, composition, created_by)
  values (p_name, p_category, p_default_unit,
          case when p_category = 'fabric' then p_fabric_group else null end,
          case when p_category = 'fabric' then p_composition else null end,
          auth.uid())
  returning id into v_item_id;

  return v_item_id;
end; $$;


--
-- Name: create_item(text, text, text, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_item(p_name text, p_category text, p_default_unit text, p_fabric_group text DEFAULT NULL::text, p_composition text DEFAULT NULL::text, p_item_type text DEFAULT 'product'::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_item_id uuid;
begin
  if not (public.has_permission('entry_purchase','create')
          or public.has_permission('entry_sale','create')
          or public.has_permission('item_master','create')) then
    raise exception 'Not permitted to add items';
  end if;

  insert into public.items (name, category, default_unit, fabric_group, composition, item_type, created_by)
  values (p_name, p_category, p_default_unit,
          case when p_category = 'fabric' then p_fabric_group else null end,
          case when p_category = 'fabric' then p_composition else null end,
          coalesce(p_item_type, 'product'),
          auth.uid())
  returning id into v_item_id;

  return v_item_id;
end; $$;


--
-- Name: create_journal_voucher(date, text, jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_journal_voucher(p_voucher_date date, p_narration text, p_lines jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_voucher_id uuid;
  v_voucher_no text;
  v_line jsonb;
  v_account_id uuid;
  v_party_id uuid;
  v_total_debit numeric;
  v_total_credit numeric;
begin
  if not public.has_permission('entry_jv', 'create') then
    raise exception 'Not permitted to create journal vouchers';
  end if;
  if jsonb_array_length(p_lines) < 2 then
    raise exception 'A journal voucher needs at least two lines';
  end if;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    if coalesce((v_line->>'debit')::numeric, 0) < 0 or coalesce((v_line->>'credit')::numeric, 0) < 0 then
      raise exception 'Journal voucher line amounts cannot be negative';
    end if;
    if coalesce((v_line->>'debit')::numeric, 0) > 0 and coalesce((v_line->>'credit')::numeric, 0) > 0 then
      raise exception 'A journal voucher line cannot have both a debit and a credit';
    end if;
  end loop;

  select coalesce(sum((l->>'debit')::numeric), 0), coalesce(sum((l->>'credit')::numeric), 0)
    into v_total_debit, v_total_credit
    from jsonb_array_elements(p_lines) l;

  if v_total_debit <> v_total_credit or v_total_debit <= 0 then
    raise exception 'Journal voucher must balance: total debit must equal total credit, and be greater than zero';
  end if;

  v_voucher_no := 'JV-' || lpad(nextval('public.jv_seq')::text, 2, '0');

  insert into public.journal_vouchers (voucher_no, voucher_date, narration, total_amount, created_by)
  values (v_voucher_no, p_voucher_date, p_narration, v_total_debit, auth.uid())
  returning id into v_voucher_id;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_account_id := (v_line->>'account_id')::uuid;
    select id into v_party_id from public.parties where ledger_account_id = v_account_id;

    insert into public.journal_voucher_lines (voucher_id, account_id, party_id, debit, credit, line_narration)
    values (v_voucher_id, v_account_id, v_party_id,
            coalesce((v_line->>'debit')::numeric, 0), coalesce((v_line->>'credit')::numeric, 0),
            v_line->>'narration');

    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_voucher_date, v_account_id, v_party_id,
            coalesce((v_line->>'debit')::numeric, 0), coalesce((v_line->>'credit')::numeric, 0),
            'journal_voucher', v_voucher_id,
            coalesce(nullif(v_line->>'narration', ''), p_narration), v_voucher_no);
  end loop;

  return v_voucher_id;
end; $$;


--
-- Name: create_party(text, text, text[], text, text, numeric, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_party(p_name text, p_type text, p_category text[], p_contact text, p_address text, p_opening_balance numeric DEFAULT 0, p_email text DEFAULT NULL::text, p_ntn text DEFAULT NULL::text, p_stn text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_account_id uuid;
  v_party_id uuid;
begin
  if not (public.has_permission('party_master','create')
          or public.has_permission('entry_sale','create')
          or public.has_permission('entry_purchase','create')) then
    raise exception 'Not permitted to add parties';
  end if;

  insert into public.chart_of_accounts (name, type) values (p_name, 'party')
    returning id into v_account_id;

  insert into public.parties (name, type, category, contact, address,
                               ledger_account_id, opening_balance, created_by,
                               email, ntn, stn)
  values (p_name, p_type, p_category, p_contact, p_address,
          v_account_id, p_opening_balance, auth.uid(),
          p_email, p_ntn, p_stn)
  returning id into v_party_id;

  if p_opening_balance <> 0 then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration)
    values (current_date, v_account_id, v_party_id,
            greatest(p_opening_balance, 0), greatest(-p_opening_balance, 0),
            'opening_balance', v_party_id, 'Opening balance');
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration)
    select current_date,
           (select id from public.chart_of_accounts where type = case when p_type = 'customer' then 'sales' else 'purchase' end limit 1),
           v_party_id,
           greatest(-p_opening_balance, 0), greatest(p_opening_balance, 0),
           'opening_balance', v_party_id, 'Opening balance';
  end if;

  return v_party_id;
end; $$;


--
-- Name: dashboard_cashflow(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dashboard_cashflow(p_from date, p_to date) RETURNS TABLE(cash_in numeric, cash_out numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select
    coalesce((select sum(amount) from public.payments
      where direction = 'receipt' and status = 'posted' and payment_date between p_from and p_to), 0),
    coalesce((select sum(amount) from public.payments
      where direction = 'payment' and status = 'posted' and payment_date between p_from and p_to), 0)
    + coalesce((select sum(amount) from public.expenses
      where status = 'posted' and expense_date between p_from and p_to), 0)
  where public.has_permission('dashboard', 'view');
$$;


--
-- Name: dashboard_monthly_breakdown(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dashboard_monthly_breakdown(p_from date, p_to date) RETURNS TABLE(month date, fabric_sales numeric, polybag_sales numeric, total_sales numeric, total_purchase numeric, expenses numeric, profit numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  with months as (
    select date_trunc('month', gs)::date as month
    from generate_series(date_trunc('month', p_from), date_trunc('month', p_to), interval '1 month') gs
  ),
  sales as (
    select date_trunc('month', i.invoice_date)::date as month, b.category, sum(i.total_amount) as amt
    from public.invoices i
    join public.brand_settings b on b.brand_key = i.brand_key
    where i.invoice_type = 'sale' and i.status = 'posted'
    group by 1, 2
  ),
  purchases as (
    select date_trunc('month', i.invoice_date)::date as month, sum(i.total_amount) as amt
    from public.invoices i
    where i.invoice_type = 'purchase' and i.status = 'posted'
    group by 1
  ),
  expense_totals as (
    select date_trunc('month', l.entry_date)::date as month, sum(l.debit) - sum(l.credit) as amt
    from public.ledger_entries l
    join public.chart_of_accounts a on a.id = l.account_id
    where a.type = 'expense'
    group by 1
  )
  select
    m.month,
    coalesce((select amt from sales s where s.month = m.month and s.category = 'fabric'), 0) as fabric_sales,
    coalesce((select amt from sales s where s.month = m.month and s.category = 'polybags'), 0) as polybag_sales,
    coalesce((select sum(amt) from sales s where s.month = m.month), 0) as total_sales,
    coalesce((select amt from purchases p where p.month = m.month), 0) as total_purchase,
    coalesce((select amt from expense_totals e where e.month = m.month), 0) as expenses,
    coalesce((select sum(amt) from sales s where s.month = m.month), 0)
      - coalesce((select amt from purchases p where p.month = m.month), 0)
      - coalesce((select amt from expense_totals e where e.month = m.month), 0) as profit
  from months m
  where public.has_permission('dashboard', 'view')
  order by m.month;
$$;


--
-- Name: dashboard_receivables_overdue(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dashboard_receivables_overdue() RETURNS TABLE(total_receivables numeric, overdue_receivables numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select
    coalesce((select sum(balance) from public.v_party_balances where type = 'customer' and balance > 0), 0),
    coalesce((select sum(outstanding) from public.v_invoice_outstanding
      where invoice_type = 'sale' and outstanding > 0 and invoice_date < current_date - 30), 0)
  where public.has_permission('dashboard', 'view');
$$;


--
-- Name: dashboard_sales_overview(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dashboard_sales_overview(p_from date, p_to date) RETURNS TABLE(category text, quantity numeric, amount numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select i.category, coalesce(sum(ii.quantity), 0), coalesce(sum(ii.amount), 0)
  from public.invoices i join public.invoice_items ii on ii.invoice_id = i.id
  where i.invoice_type = 'sale' and i.status = 'posted'
    and i.invoice_date between p_from and p_to
    and public.has_permission('dashboard', 'view')
  group by i.category;
$$;


--
-- Name: dashboard_summary(date, date, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dashboard_summary(p_from date, p_to date, p_brand text DEFAULT NULL::text) RETURNS TABLE(sales numeric, purchase numeric, expenses numeric, profit numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select
    coalesce((select sum(total_amount) from public.invoices
              where invoice_type = 'sale' and status = 'posted'
                and invoice_date between p_from and p_to
                and (p_brand is null or brand_key = p_brand)), 0) as sales,
    coalesce((select sum(total_amount) from public.invoices
              where invoice_type = 'purchase' and status = 'posted'
                and invoice_date between p_from and p_to
                and (p_brand is null or brand_key = p_brand)), 0) as purchase,
    coalesce((select sum(amount) from public.expenses
              where status = 'posted' and expense_date between p_from and p_to
                and (p_brand is null or brand_key = p_brand or brand_key is null)), 0) as expenses,
    coalesce((select sum(total_amount) from public.invoices
              where invoice_type = 'sale' and status = 'posted'
                and invoice_date between p_from and p_to
                and (p_brand is null or brand_key = p_brand)), 0)
    - coalesce((select sum(total_amount) from public.invoices
              where invoice_type = 'purchase' and status = 'posted'
                and invoice_date between p_from and p_to
                and (p_brand is null or brand_key = p_brand)), 0)
    - coalesce((select sum(amount) from public.expenses
              where status = 'posted' and expense_date between p_from and p_to
                and (p_brand is null or brand_key = p_brand or brand_key is null)), 0) as profit;
$$;


--
-- Name: dashboard_top_customers(date, date); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.dashboard_top_customers(p_from date, p_to date) RETURNS TABLE(party_id uuid, name text, total_sales numeric)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select p.id, p.name, sum(i.total_amount)
  from public.invoices i join public.parties p on p.id = i.party_id
  where i.invoice_type = 'sale' and i.status = 'posted'
    and i.invoice_date between p_from and p_to
    and public.has_permission('dashboard', 'view')
  group by p.id, p.name
  order by sum(i.total_amount) desc
  limit 5;
$$;


--
-- Name: delete_invoice(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_invoice(p_invoice_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_invoice public.invoices;
  v_page text;
  v_items jsonb;
  v_party_name text;
  v_performer_name text;
begin
  select * into v_invoice from public.invoices where id = p_invoice_id;
  if v_invoice is null then raise exception 'Invoice not found'; end if;
  if v_invoice.status <> 'voided' then raise exception 'Only a voided document can be deleted — void it first'; end if;

  v_page := case when v_invoice.invoice_type in ('sale', 'sale_order', 'sale_return') then 'entry_sale' else 'entry_purchase' end;
  if not public.has_permission(v_page, 'approve') then
    raise exception 'Not permitted to delete % documents', v_invoice.invoice_type;
  end if;

  select coalesce(jsonb_agg(to_jsonb(ii) - 'invoice_id'), '[]'::jsonb) into v_items
    from public.invoice_items ii where ii.invoice_id = v_invoice.id;
  select name into v_party_name from public.parties where id = v_invoice.party_id;
  select coalesce(full_name, username) into v_performer_name from public.profiles where id = auth.uid();

  insert into public.document_audit_log (action, doc_family, doc_type, doc_no, doc_date, brand_key, party_name, amount, performed_by, performed_by_name, snapshot)
  values ('deleted', 'invoice', v_invoice.invoice_type, v_invoice.invoice_no, v_invoice.invoice_date, v_invoice.brand_key, v_party_name, v_invoice.total_amount, auth.uid(), v_performer_name,
    jsonb_build_object('invoice', to_jsonb(v_invoice), 'items', v_items));

  delete from public.ledger_entries where reference_id = v_invoice.id
    and reference_type in ('invoice', 'void');
  delete from public.stock_movements where reference_id = v_invoice.id
    and reference_type in ('purchase_bill', 'purchase_return', 'sale_bill', 'sale_return', 'void');

  begin
    delete from public.invoices where id = p_invoice_id;
  exception when foreign_key_violation then
    raise exception 'Cannot delete — another document (a linked order/bill, a payment, or a fulfilled reservation) still references this one';
  end;
end; $$;


--
-- Name: delete_journal_voucher(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_journal_voucher(p_voucher_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_voucher public.journal_vouchers;
  v_lines jsonb;
  v_performer_name text;
begin
  select * into v_voucher from public.journal_vouchers where id = p_voucher_id;
  if v_voucher is null then raise exception 'Journal voucher not found'; end if;
  if v_voucher.status <> 'voided' then raise exception 'Only a voided journal voucher can be deleted — void it first'; end if;
  if not public.has_permission('entry_jv', 'approve') then
    raise exception 'Not permitted to delete journal vouchers';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'account_name', coa.name, 'debit', jvl.debit, 'credit', jvl.credit, 'narration', jvl.line_narration
  ) order by jvl.id), '[]'::jsonb) into v_lines
  from public.journal_voucher_lines jvl
  left join public.chart_of_accounts coa on coa.id = jvl.account_id
  where jvl.voucher_id = v_voucher.id;

  select coalesce(full_name, username) into v_performer_name from public.profiles where id = auth.uid();

  insert into public.document_audit_log (action, doc_family, doc_type, doc_no, doc_date, amount, performed_by, performed_by_name, snapshot)
  values ('deleted', 'journal_voucher', 'jv', v_voucher.voucher_no, v_voucher.voucher_date, v_voucher.total_amount, auth.uid(), v_performer_name,
    jsonb_build_object('voucher', to_jsonb(v_voucher), 'lines', v_lines));

  delete from public.ledger_entries where reference_id = v_voucher.id
    and reference_type in ('journal_voucher', 'void');

  delete from public.journal_vouchers where id = p_voucher_id;
end; $$;


--
-- Name: delete_payment(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_payment(p_payment_id uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_payment public.payments;
  v_kind text;
  v_doc_type text;
  v_party_name text;
  v_cash_bank_name text;
  v_direct_account_name text;
  v_performer_name text;
begin
  select * into v_payment from public.payments where id = p_payment_id;
  if v_payment is null then raise exception 'Voucher not found'; end if;
  if v_payment.status <> 'voided' then raise exception 'Only a voided voucher can be deleted — void it first'; end if;
  if not public.has_permission('entry_voucher', 'approve') then
    raise exception 'Not permitted to delete vouchers';
  end if;

  select cash_bank_kind, name into v_kind, v_cash_bank_name from public.chart_of_accounts where id = v_payment.cash_bank_account_id;
  v_doc_type := case
    when v_payment.direction = 'receipt' and v_kind = 'bank' then 'brv'
    when v_payment.direction = 'receipt' then 'crv'
    when v_payment.direction = 'payment' and v_kind = 'bank' then 'bpv'
    else 'cpv'
  end;
  select name into v_party_name from public.parties where id = v_payment.party_id;
  select name into v_direct_account_name from public.chart_of_accounts where id = v_payment.direct_account_id;
  select coalesce(full_name, username) into v_performer_name from public.profiles where id = auth.uid();

  insert into public.document_audit_log (action, doc_family, doc_type, doc_no, doc_date, party_name, amount, performed_by, performed_by_name, snapshot)
  values ('deleted', 'payment', v_doc_type, v_payment.voucher_no, v_payment.payment_date,
    coalesce(v_party_name, v_direct_account_name), v_payment.amount, auth.uid(), v_performer_name,
    jsonb_build_object('payment', to_jsonb(v_payment), 'cash_bank_account_name', v_cash_bank_name,
      'party_name', v_party_name, 'direct_account_name', v_direct_account_name));

  delete from public.ledger_entries where reference_id = v_payment.id
    and reference_type in ('payment', 'void');

  begin
    delete from public.payments where id = p_payment_id;
  exception when foreign_key_violation then
    raise exception 'Cannot delete — another document still references this voucher';
  end;
end; $$;


--
-- Name: email_for_username(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.email_for_username(p_username text) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select u.email
  from auth.users u
  join public.profiles p on p.id = u.id
  where p.username = p_username and p.active = true
  limit 1;
$$;


--
-- Name: fetch_unposted_documents(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.fetch_unposted_documents() RETURNS TABLE(doc_type text, doc_no text, doc_date date, party_name text, amount numeric, ledger_total numeric, note text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if not coalesce((select is_admin from public.profiles where id = auth.uid()), false) then
    raise exception 'Admin only';
  end if;

  return query
  select t.doc_type, t.doc_no, t.doc_date, t.party_name, t.amount, t.ledger_total, t.note
  from (
    select
      'Invoice'::text as doc_type, i.invoice_no as doc_no, i.invoice_date as doc_date,
      p.name as party_name, i.total_amount as amount,
      coalesce((select sum(l.debit) from public.ledger_entries l
                where l.reference_type = 'invoice' and l.reference_id = i.id), 0) as ledger_total,
      case when not exists (select 1 from public.ledger_entries l
                             where l.reference_type = 'invoice' and l.reference_id = i.id)
           then 'No ledger entries found for this document'
           else 'Ledger total does not match document total' end as note
    from public.invoices i
    join public.parties p on p.id = i.party_id
    where i.status = 'posted'
      and i.invoice_type in ('sale', 'purchase', 'sale_return', 'purchase_return')
      and (
        not exists (select 1 from public.ledger_entries l where l.reference_type = 'invoice' and l.reference_id = i.id)
        or (select coalesce(sum(l.debit),0) - coalesce(sum(l.credit),0) from public.ledger_entries l
            where l.reference_type = 'invoice' and l.reference_id = i.id) <> 0
      )

    union all

    select
      'Voucher'::text, coalesce(pay.voucher_no, '—'), pay.payment_date,
      pr.name, pay.amount,
      coalesce((select sum(l.debit) from public.ledger_entries l
                where l.reference_type = 'payment' and l.reference_id = pay.id), 0),
      case when not exists (select 1 from public.ledger_entries l
                             where l.reference_type = 'payment' and l.reference_id = pay.id)
           then 'No ledger entries found for this voucher'
           else 'Ledger total does not match voucher amount' end
    from public.payments pay
    join public.parties pr on pr.id = pay.party_id
    where pay.status = 'posted'
      and (
        not exists (select 1 from public.ledger_entries l where l.reference_type = 'payment' and l.reference_id = pay.id)
        or (select coalesce(sum(l.debit),0) - coalesce(sum(l.credit),0) from public.ledger_entries l
            where l.reference_type = 'payment' and l.reference_id = pay.id) <> 0
      )

    union all

    select
      'Journal Voucher'::text, jv.voucher_no, jv.voucher_date,
      coalesce(jv.narration, '—'), jv.total_amount,
      coalesce((select sum(l.debit) from public.ledger_entries l
                where l.reference_type = 'journal_voucher' and l.reference_id = jv.id), 0),
      case when not exists (select 1 from public.ledger_entries l
                             where l.reference_type = 'journal_voucher' and l.reference_id = jv.id)
           then 'No ledger entries found for this voucher'
           else 'Ledger total does not match voucher amount' end
    from public.journal_vouchers jv
    where jv.status = 'posted'
      and (
        not exists (select 1 from public.ledger_entries l where l.reference_type = 'journal_voucher' and l.reference_id = jv.id)
        or (select coalesce(sum(l.debit),0) - coalesce(sum(l.credit),0) from public.ledger_entries l
            where l.reference_type = 'journal_voucher' and l.reference_id = jv.id) <> 0
      )
  ) t
  order by t.doc_date desc;
end; $$;


--
-- Name: handle_new_user(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.handle_new_user() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  insert into public.profiles (id, username, full_name)
  values (new.id, coalesce(new.raw_user_meta_data->>'username', split_part(new.email, '@', 1)),
          coalesce(new.raw_user_meta_data->>'full_name', 'New User'));
  return new;
end; $$;


--
-- Name: has_any_permission(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.has_any_permission() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select
    coalesce((select is_admin from public.profiles where id = auth.uid()), false)
    or exists (
      select 1 from public.page_permissions pp
      where pp.user_id = auth.uid()
        and (pp.can_view or pp.can_create or pp.can_edit or pp.can_approve)
    );
$$;


--
-- Name: has_permission(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.has_permission(p_page text, p_action text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    SET row_security TO 'off'
    AS $$
  select
    coalesce((select is_admin from public.profiles where id = auth.uid()), false)
    or exists (
      select 1 from public.page_permissions pp
      where pp.user_id = auth.uid() and pp.page_key = p_page
        and case p_action
              when 'view' then pp.can_view
              when 'create' then pp.can_create
              when 'edit' then pp.can_edit
              when 'approve' then pp.can_approve
              else false
            end
    );
$$;


--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET row_security TO 'off'
    AS $$
  select coalesce((select is_admin from public.profiles where id = auth.uid()), false);
$$;


--
-- Name: next_invoice_no(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.next_invoice_no(p_invoice_type text) RETURNS text
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if p_invoice_type = 'sale' then
    return 'SI-' || lpad(nextval('public.sale_invoice_seq')::text, 2, '0');
  elsif p_invoice_type = 'purchase' then
    return 'PI-' || lpad(nextval('public.purchase_invoice_seq')::text, 2, '0');
  elsif p_invoice_type = 'purchase_order' then
    return 'PO-' || lpad(nextval('public.purchase_order_seq')::text, 2, '0');
  elsif p_invoice_type = 'purchase_return' then
    return 'PR-' || lpad(nextval('public.purchase_return_seq')::text, 2, '0');
  elsif p_invoice_type = 'sale_order' then
    return 'SO-' || lpad(nextval('public.sale_order_seq')::text, 2, '0');
  else
    return 'SR-' || lpad(nextval('public.sale_return_seq')::text, 2, '0');
  end if;
end; $$;


--
-- Name: next_voucher_no(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.next_voucher_no(p_direction text, p_kind text) RETURNS text
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin
  if p_direction = 'receipt' and p_kind = 'bank' then
    return 'BRV-' || lpad(nextval('public.brv_seq')::text, 2, '0');
  elsif p_direction = 'receipt' then
    return 'CRV-' || lpad(nextval('public.crv_seq')::text, 2, '0');
  elsif p_direction = 'payment' and p_kind = 'bank' then
    return 'BPV-' || lpad(nextval('public.bpv_seq')::text, 2, '0');
  else
    return 'CPV-' || lpad(nextval('public.cpv_seq')::text, 2, '0');
  end if;
end; $$;


--
-- Name: peek_next_doc_no(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.peek_next_doc_no(p_doc_kind text) RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_last bigint;
  v_called boolean;
  v_next bigint;
begin
  if p_doc_kind = 'sale' then
    select last_value, is_called into v_last, v_called from public.sale_invoice_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'SI-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'purchase' then
    select last_value, is_called into v_last, v_called from public.purchase_invoice_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'PI-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'purchase_order' then
    select last_value, is_called into v_last, v_called from public.purchase_order_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'PO-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'purchase_return' then
    select last_value, is_called into v_last, v_called from public.purchase_return_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'PR-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'sale_order' then
    select last_value, is_called into v_last, v_called from public.sale_order_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'SO-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'sale_return' then
    select last_value, is_called into v_last, v_called from public.sale_return_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'SR-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'brv' then
    select last_value, is_called into v_last, v_called from public.brv_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'BRV-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'crv' then
    select last_value, is_called into v_last, v_called from public.crv_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'CRV-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'bpv' then
    select last_value, is_called into v_last, v_called from public.bpv_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'BPV-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'cpv' then
    select last_value, is_called into v_last, v_called from public.cpv_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'CPV-' || lpad(v_next::text, 2, '0');
  elsif p_doc_kind = 'jv' then
    select last_value, is_called into v_last, v_called from public.jv_seq;
    v_next := case when v_called then v_last + 1 else v_last end;
    return 'JV-' || lpad(v_next::text, 2, '0');
  else
    raise exception 'Unknown document kind: %', p_doc_kind;
  end if;
end; $$;


--
-- Name: record_payment(date, uuid, text, numeric, text, uuid, uuid, text, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.record_payment(p_payment_date date, p_party_id uuid, p_direction text, p_amount numeric, p_method text, p_cash_bank_account_id uuid, p_linked_invoice_id uuid, p_notes text, p_direct_account_id uuid DEFAULT NULL::uuid, p_cheque_no text DEFAULT NULL::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_payment_id uuid;
  v_other_account uuid;
  v_kind text;
  v_voucher_no text;
begin
  if not public.has_permission('entry_voucher', 'create') then
    raise exception 'Not permitted to record vouchers';
  end if;
  if p_amount <= 0 then raise exception 'Amount must be positive'; end if;
  if not exists (
    select 1 from public.chart_of_accounts where id = p_cash_bank_account_id and type = 'cash_bank'
  ) then
    raise exception 'Selected account is not a cash/bank account';
  end if;
  if (p_party_id is null) = (p_direct_account_id is null) then
    raise exception 'Provide exactly one of a party or an account to pay';
  end if;

  if p_direct_account_id is not null then
    if p_direction <> 'payment' then
      raise exception 'Only a payment (money out) can be posted directly to an account';
    end if;
    if not exists (
      select 1 from public.chart_of_accounts where id = p_direct_account_id and type in ('expense', 'drawings')
    ) then
      raise exception 'Selected account must be an expense or drawings account';
    end if;
    v_other_account := p_direct_account_id;
  else
    select ledger_account_id into v_other_account from public.parties where id = p_party_id;
  end if;

  select cash_bank_kind into v_kind from public.chart_of_accounts where id = p_cash_bank_account_id;
  v_voucher_no := public.next_voucher_no(p_direction, coalesce(v_kind, 'cash'));

  insert into public.payments (voucher_no, payment_date, party_id, direct_account_id, direction, amount, method,
                                cash_bank_account_id, linked_invoice_id, notes, cheque_no, created_by)
  values (v_voucher_no, p_payment_date, p_party_id, p_direct_account_id, p_direction, p_amount, p_method,
          p_cash_bank_account_id, p_linked_invoice_id, p_notes, nullif(p_cheque_no, ''), auth.uid())
  returning id into v_payment_id;

  if p_direction = 'receipt' then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_payment_date, p_cash_bank_account_id, p_party_id, p_amount, 0, 'payment', v_payment_id, p_notes, v_voucher_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_payment_date, v_other_account, p_party_id, 0, p_amount, 'payment', v_payment_id, p_notes, v_voucher_no);
  else
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_payment_date, v_other_account, p_party_id, p_amount, 0, 'payment', v_payment_id, p_notes, v_voucher_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_payment_date, p_cash_bank_account_id, p_party_id, 0, p_amount, 'payment', v_payment_id, p_notes, v_voucher_no);
  end if;

  return v_payment_id;
end; $$;


--
-- Name: rls_auto_enable(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rls_auto_enable() RETURNS event_trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog'
    AS $$
DECLARE
  cmd record;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        EXECUTE format('alter table if exists %s enable row level security', cmd.object_identity);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$$;


--
-- Name: set_party_opening_balance(uuid, numeric); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_party_opening_balance(p_party_id uuid, p_amount numeric) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_party public.parties;
begin
  if not (public.has_permission('party_master','edit')
          or public.has_permission('entry_sale','edit')
          or public.has_permission('entry_purchase','edit')) then
    raise exception 'Not permitted to edit parties';
  end if;

  select * into v_party from public.parties where id = p_party_id;
  if v_party is null then raise exception 'Party not found'; end if;
  if v_party.opening_balance <> 0 then
    raise exception 'Party already has an opening balance set — void the existing opening_balance ledger entries first if it needs to change';
  end if;

  update public.parties set opening_balance = p_amount where id = p_party_id;

  if p_amount <> 0 then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration)
    values (current_date, v_party.ledger_account_id, p_party_id,
            greatest(p_amount, 0), greatest(-p_amount, 0),
            'opening_balance', p_party_id, 'Opening balance');
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration)
    select current_date,
           (select id from public.chart_of_accounts where type = case when v_party.type = 'customer' then 'sales' else 'purchase' end limit 1),
           p_party_id,
           greatest(-p_amount, 0), greatest(p_amount, 0),
           'opening_balance', p_party_id, 'Opening balance';
  end if;
end; $$;


--
-- Name: update_invoice(uuid, uuid, date, jsonb, text, uuid, numeric, numeric, numeric, numeric, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_invoice(p_invoice_id uuid, p_party_id uuid, p_invoice_date date, p_items jsonb, p_supplier_invoice_no text DEFAULT NULL::text, p_linked_order_id uuid DEFAULT NULL::uuid, p_transport numeric DEFAULT 0, p_loading numeric DEFAULT 0, p_discount numeric DEFAULT 0, p_tax numeric DEFAULT 0, p_customer_po_no text DEFAULT NULL::text, p_narration text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_invoice public.invoices;
  v_page text;
  v_subtotal numeric := 0;
  v_total numeric := 0;
  v_item jsonb;
  v_item_id uuid;
  v_is_service boolean;
  v_party_account uuid;
  v_trade_account uuid;
  v_ledger_narration text;
  v_old_items jsonb;
  v_party_name text;
  v_performer_name text;
begin
  select * into v_invoice from public.invoices where id = p_invoice_id;
  if v_invoice is null then raise exception 'Document not found'; end if;
  if v_invoice.status = 'voided' then raise exception 'Cannot edit a voided document — void stays final.'; end if;

  v_page := case when v_invoice.invoice_type in ('sale','sale_order','sale_return') then 'entry_sale' else 'entry_purchase' end;
  if not public.has_permission(v_page, 'approve') then
    raise exception 'Not permitted to edit % documents', v_invoice.invoice_type;
  end if;
  if jsonb_array_length(p_items) = 0 then
    raise exception 'Document must have at least one line item';
  end if;
  for v_item in select * from jsonb_array_elements(p_items) loop
    if (v_item->>'quantity')::numeric <= 0 then
      raise exception 'Line quantity must be greater than zero';
    end if;
    if (v_item->>'rate')::numeric < 0 then
      raise exception 'Line rate cannot be negative';
    end if;
  end loop;

  select coalesce(jsonb_agg(to_jsonb(ii) - 'invoice_id'), '[]'::jsonb) into v_old_items
    from public.invoice_items ii where ii.invoice_id = v_invoice.id;
  select name into v_party_name from public.parties where id = v_invoice.party_id;
  select coalesce(full_name, username) into v_performer_name from public.profiles where id = auth.uid();

  insert into public.document_audit_log (action, doc_family, doc_type, doc_no, doc_date, brand_key, party_name, amount, performed_by, performed_by_name, snapshot)
  values ('edited', 'invoice', v_invoice.invoice_type, v_invoice.invoice_no, v_invoice.invoice_date, v_invoice.brand_key, v_party_name, v_invoice.total_amount, auth.uid(), v_performer_name,
    jsonb_build_object('invoice', to_jsonb(v_invoice), 'items', v_old_items));

  select ledger_account_id into v_party_account from public.parties where id = p_party_id;
  select id into v_trade_account from public.chart_of_accounts
    where type = case when v_invoice.invoice_type in ('sale','sale_order','sale_return') then 'sales' else 'purchase' end
      and brand_key = v_invoice.brand_key
    limit 1;

  insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
  select current_date, account_id, party_id, credit, debit, 'invoice_edit', v_invoice.id,
         'Edit correction — ' || coalesce(v_invoice.narration, v_invoice.invoice_no), doc_no
  from public.ledger_entries where reference_type = 'invoice' and reference_id = v_invoice.id;

  insert into public.stock_movements (item_id, movement_date, quantity_in, quantity_out, unit, reference_type, reference_id)
  select item_id, current_date, quantity_out, quantity_in, unit, 'invoice_edit', v_invoice.id
  from public.stock_movements
  where reference_id = v_invoice.id
    and reference_type in ('purchase_bill', 'purchase_return', 'sale_bill', 'sale_return');

  delete from public.invoice_items where invoice_id = v_invoice.id;

  for v_item in select * from jsonb_array_elements(p_items) loop
    v_item_id := nullif(v_item->>'item_id', '')::uuid;
    v_is_service := coalesce(v_item->>'item_type', 'product') = 'service';

    insert into public.invoice_items (
      invoice_id, quantity, unit, rate, description, item_id, narration,
      reserved_for_party_id, fulfilled_from_item_id, color, gsm
    )
    values (v_invoice.id,
            (v_item->>'quantity')::numeric,
            v_item->>'unit',
            (v_item->>'rate')::numeric,
            v_item->>'description',
            v_item_id,
            nullif(v_item->>'narration', ''),
            nullif(v_item->>'reserved_for_party_id', '')::uuid,
            nullif(v_item->>'fulfilled_from_item_id', '')::uuid,
            nullif(v_item->>'color', ''),
            nullif(v_item->>'gsm', ''));
    v_subtotal := v_subtotal + (v_item->>'quantity')::numeric * (v_item->>'rate')::numeric;

    if not v_is_service and v_item_id is not null and v_invoice.invoice_type in ('purchase','purchase_order') then
      if v_invoice.invoice_type = 'purchase' then
        insert into public.stock_movements (item_id, movement_date, quantity_in, unit, reference_type, reference_id)
        values (v_item_id, p_invoice_date, (v_item->>'quantity')::numeric, v_item->>'unit', 'purchase_bill', v_invoice.id);
        update public.items set last_purchase_rate = (v_item->>'rate')::numeric where id = v_item_id;
      end if;
    elsif not v_is_service and v_item_id is not null and v_invoice.invoice_type = 'purchase_return' then
      insert into public.stock_movements (item_id, movement_date, quantity_out, unit, reference_type, reference_id)
      values (v_item_id, p_invoice_date, (v_item->>'quantity')::numeric, v_item->>'unit', 'purchase_return', v_invoice.id);
    elsif not v_is_service and v_item_id is not null and v_invoice.invoice_type = 'sale' then
      insert into public.stock_movements (item_id, movement_date, quantity_out, unit, reference_type, reference_id)
      values (v_item_id, p_invoice_date, (v_item->>'quantity')::numeric, v_item->>'unit', 'sale_bill', v_invoice.id);
      update public.items set last_sale_rate = (v_item->>'rate')::numeric where id = v_item_id;
    elsif not v_is_service and v_item_id is not null and v_invoice.invoice_type = 'sale_return' then
      insert into public.stock_movements (item_id, movement_date, quantity_in, unit, reference_type, reference_id)
      values (v_item_id, p_invoice_date, (v_item->>'quantity')::numeric, v_item->>'unit', 'sale_return', v_invoice.id);
    elsif v_is_service and v_item_id is not null and v_invoice.invoice_type in ('purchase','purchase_return') then
      update public.items set last_purchase_rate = (v_item->>'rate')::numeric where id = v_item_id;
    elsif v_is_service and v_item_id is not null and v_invoice.invoice_type = 'sale' then
      update public.items set last_sale_rate = (v_item->>'rate')::numeric where id = v_item_id;
    end if;
  end loop;

  select string_agg(distinct x, '; ') into v_ledger_narration
    from jsonb_array_elements(p_items) e, lateral (select nullif(e->>'narration', '') as x) s
    where x is not null;
  v_ledger_narration := coalesce(v_ledger_narration, p_narration);

  if v_invoice.invoice_type in ('purchase_order', 'sale_order') then
    update public.invoices set
      party_id = p_party_id, invoice_date = p_invoice_date, total_amount = v_subtotal,
      supplier_invoice_no = p_supplier_invoice_no, linked_order_id = p_linked_order_id,
      customer_po_no = p_customer_po_no, narration = p_narration
      where id = v_invoice.id;
    return;
  end if;

  v_total := v_subtotal + coalesce(p_transport,0) + coalesce(p_loading,0)
             + coalesce(p_tax,0) - coalesce(p_discount,0);

  update public.invoices set
    party_id = p_party_id, invoice_date = p_invoice_date, total_amount = v_total,
    supplier_invoice_no = p_supplier_invoice_no, linked_order_id = p_linked_order_id,
    transport_charges = coalesce(p_transport,0), loading_charges = coalesce(p_loading,0),
    discount_amount = coalesce(p_discount,0), tax_amount = coalesce(p_tax,0),
    customer_po_no = p_customer_po_no, narration = p_narration
    where id = v_invoice.id;

  if v_invoice.invoice_type = 'sale' then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_party_account, p_party_id, v_total, 0, 'invoice', v_invoice.id, v_ledger_narration, v_invoice.invoice_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_trade_account, p_party_id, 0, v_total, 'invoice', v_invoice.id, v_ledger_narration, v_invoice.invoice_no);
  elsif v_invoice.invoice_type = 'purchase' then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_trade_account, p_party_id, v_total, 0, 'invoice', v_invoice.id, v_ledger_narration, v_invoice.invoice_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_party_account, p_party_id, 0, v_total, 'invoice', v_invoice.id, v_ledger_narration, v_invoice.invoice_no);
  elsif v_invoice.invoice_type = 'purchase_return' then
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_party_account, p_party_id, v_total, 0, 'invoice', v_invoice.id, v_ledger_narration, v_invoice.invoice_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_trade_account, p_party_id, 0, v_total, 'invoice', v_invoice.id, v_ledger_narration, v_invoice.invoice_no);
  else
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_trade_account, p_party_id, v_total, 0, 'invoice', v_invoice.id, v_ledger_narration, v_invoice.invoice_no);
    insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
    values (p_invoice_date, v_party_account, p_party_id, 0, v_total, 'invoice', v_invoice.id, v_ledger_narration, v_invoice.invoice_no);
  end if;
end; $$;


--
-- Name: update_item(uuid, text, text, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_item(p_item_id uuid, p_name text, p_default_unit text, p_fabric_group text DEFAULT NULL::text, p_composition text DEFAULT NULL::text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if not (public.has_permission('entry_purchase','edit')
          or public.has_permission('entry_sale','edit')
          or public.has_permission('item_master','edit')) then
    raise exception 'Not permitted to edit items';
  end if;

  update public.items set
    name = coalesce(p_name, name),
    default_unit = coalesce(p_default_unit, default_unit),
    fabric_group = case when category = 'fabric' then p_fabric_group else null end,
    composition = case when category = 'fabric' then p_composition else null end
  where id = p_item_id;
end; $$;


--
-- Name: update_party(uuid, text, text, text, text, text, text, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.update_party(p_party_id uuid, p_name text, p_contact text, p_address text, p_email text DEFAULT NULL::text, p_ntn text DEFAULT NULL::text, p_stn text DEFAULT NULL::text, p_category text[] DEFAULT NULL::text[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if not (public.has_permission('party_master','edit')
          or public.has_permission('entry_sale','edit')
          or public.has_permission('entry_purchase','edit')) then
    raise exception 'Not permitted to edit parties';
  end if;

  update public.parties set
    name = coalesce(p_name, name),
    contact = p_contact,
    address = p_address,
    email = p_email,
    ntn = p_ntn,
    stn = p_stn,
    category = coalesce(p_category, category)
  where id = p_party_id;

  update public.chart_of_accounts a set name = p_name
  from public.parties p
  where p.id = p_party_id and a.id = p.ledger_account_id and p_name is not null;
end; $$;


--
-- Name: void_expense(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.void_expense(p_expense_id uuid, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_expense public.expenses;
begin
  select * into v_expense from public.expenses where id = p_expense_id;
  if v_expense is null then raise exception 'Expense not found'; end if;
  if v_expense.status = 'voided' then raise exception 'Expense already voided'; end if;
  if not public.has_permission('entry_expense', 'approve') then
    raise exception 'Not permitted to void expenses';
  end if;

  insert into public.ledger_entries (entry_date, account_id, debit, credit, reference_type, reference_id)
  select current_date, account_id, credit, debit, 'void', v_expense.id
  from public.ledger_entries where reference_type = 'expense' and reference_id = v_expense.id;

  update public.expenses
    set status = 'voided', voided_at = now(), voided_by = auth.uid(), void_reason = p_reason
    where id = p_expense_id;
end; $$;


--
-- Name: void_invoice(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.void_invoice(p_invoice_id uuid, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_invoice public.invoices;
  v_page text;
begin
  select * into v_invoice from public.invoices where id = p_invoice_id;
  if v_invoice is null then raise exception 'Invoice not found'; end if;
  if v_invoice.status = 'voided' then raise exception 'Invoice already voided'; end if;

  v_page := case when v_invoice.invoice_type in ('sale','sale_order','sale_return') then 'entry_sale' else 'entry_purchase' end;
  if not public.has_permission(v_page, 'approve') then
    raise exception 'Not permitted to void % invoices', v_invoice.invoice_type;
  end if;

  insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
  select current_date, account_id, party_id, credit, debit, 'void', v_invoice.id,
         'Void — ' || coalesce(p_reason, narration, ''), doc_no
  from public.ledger_entries where reference_type = 'invoice' and reference_id = v_invoice.id;

  insert into public.stock_movements (item_id, movement_date, quantity_in, quantity_out, unit, reference_type, reference_id)
  select item_id, current_date, quantity_out, quantity_in, unit, 'void', v_invoice.id
  from public.stock_movements
  where reference_id = v_invoice.id
    and reference_type in ('purchase_bill','purchase_return','sale_bill','sale_return');

  update public.invoices
    set status = 'voided', voided_at = now(), voided_by = auth.uid(), void_reason = p_reason
    where id = p_invoice_id;
end; $$;


--
-- Name: void_journal_voucher(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.void_journal_voucher(p_voucher_id uuid, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_voucher public.journal_vouchers;
begin
  select * into v_voucher from public.journal_vouchers where id = p_voucher_id;
  if v_voucher is null then raise exception 'Journal voucher not found'; end if;
  if v_voucher.status = 'voided' then raise exception 'Journal voucher already voided'; end if;
  if not public.has_permission('entry_jv', 'approve') then
    raise exception 'Not permitted to void journal vouchers';
  end if;

  insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
  select current_date, account_id, party_id, credit, debit, 'void', v_voucher.id,
         'Void — ' || coalesce(p_reason, narration, ''), doc_no
  from public.ledger_entries where reference_type = 'journal_voucher' and reference_id = v_voucher.id;

  update public.journal_vouchers
    set status = 'voided', voided_at = now(), voided_by = auth.uid(), void_reason = p_reason
    where id = p_voucher_id;
end; $$;


--
-- Name: void_payment(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.void_payment(p_payment_id uuid, p_reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  v_payment public.payments;
begin
  select * into v_payment from public.payments where id = p_payment_id;
  if v_payment is null then raise exception 'Voucher not found'; end if;
  if v_payment.status = 'voided' then raise exception 'Voucher already voided'; end if;
  if not public.has_permission('entry_voucher', 'approve') then
    raise exception 'Not permitted to void vouchers';
  end if;

  insert into public.ledger_entries (entry_date, account_id, party_id, debit, credit, reference_type, reference_id, narration, doc_no)
  select current_date, account_id, party_id, credit, debit, 'void', v_payment.id,
         'Void — ' || coalesce(p_reason, narration, ''), doc_no
  from public.ledger_entries where reference_type = 'payment' and reference_id = v_payment.id;

  update public.payments
    set status = 'voided', voided_at = now(), voided_by = auth.uid(), void_reason = p_reason
    where id = p_payment_id;
end; $$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: app_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_settings (
    id integer DEFAULT 1 NOT NULL,
    low_cash_threshold numeric DEFAULT 0 NOT NULL,
    high_payables_threshold numeric DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT app_settings_id_check CHECK ((id = 1))
);


--
-- Name: bpv_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.bpv_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: brand_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.brand_settings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    brand_key text NOT NULL,
    display_name text NOT NULL,
    category text NOT NULL,
    logo_url text,
    address text,
    contact_info text,
    CONSTRAINT brand_settings_brand_key_check CHECK ((brand_key = ANY (ARRAY['skf_polytex'::text, 'skf_polybags'::text]))),
    CONSTRAINT brand_settings_category_check CHECK ((category = ANY (ARRAY['fabric'::text, 'polybags'::text])))
);


--
-- Name: brv_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.brv_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: chart_of_accounts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.chart_of_accounts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    type text NOT NULL,
    is_system boolean DEFAULT false NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    cash_bank_kind text,
    parent_account_id uuid,
    brand_key text,
    CONSTRAINT chart_of_accounts_cash_bank_kind_check CHECK (((cash_bank_kind IS NULL) OR (cash_bank_kind = ANY (ARRAY['cash'::text, 'bank'::text])))),
    CONSTRAINT chart_of_accounts_type_check CHECK ((type = ANY (ARRAY['sales'::text, 'purchase'::text, 'expense'::text, 'cash_bank'::text, 'party'::text, 'drawings'::text, 'asset'::text, 'liability'::text, 'capital'::text, 'income'::text])))
);


--
-- Name: cpv_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.cpv_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: crv_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.crv_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: document_audit_log; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.document_audit_log (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    action text NOT NULL,
    doc_family text NOT NULL,
    doc_type text NOT NULL,
    doc_no text NOT NULL,
    doc_date date,
    brand_key text,
    party_name text,
    amount numeric,
    performed_by uuid,
    performed_by_name text,
    performed_at timestamp with time zone DEFAULT now() NOT NULL,
    snapshot jsonb NOT NULL,
    CONSTRAINT document_audit_log_action_check CHECK ((action = ANY (ARRAY['edited'::text, 'deleted'::text]))),
    CONSTRAINT document_audit_log_doc_family_check CHECK ((doc_family = ANY (ARRAY['invoice'::text, 'payment'::text, 'journal_voucher'::text])))
);


--
-- Name: expenses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expenses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    expense_date date NOT NULL,
    expense_account_id uuid NOT NULL,
    cash_bank_account_id uuid NOT NULL,
    brand_key text,
    description text,
    amount numeric NOT NULL,
    status text DEFAULT 'posted'::text NOT NULL,
    voided_at timestamp with time zone,
    voided_by uuid,
    void_reason text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT expenses_status_check CHECK ((status = ANY (ARRAY['posted'::text, 'voided'::text])))
);


--
-- Name: heartbeat; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.heartbeat (
    id integer DEFAULT 1 NOT NULL,
    pinged_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: invoice_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.invoice_items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    invoice_id uuid NOT NULL,
    quantity numeric NOT NULL,
    unit text NOT NULL,
    rate numeric NOT NULL,
    description text,
    amount numeric GENERATED ALWAYS AS ((quantity * rate)) STORED,
    item_id uuid,
    narration text,
    reserved_for_party_id uuid,
    fulfilled_from_item_id uuid,
    color text,
    gsm text,
    CONSTRAINT invoice_items_unit_check CHECK ((unit = ANY (ARRAY['KG'::text, 'PCS'::text])))
);


--
-- Name: invoices; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.invoices (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    invoice_no text NOT NULL,
    invoice_type text NOT NULL,
    brand_key text NOT NULL,
    category text NOT NULL,
    party_id uuid NOT NULL,
    invoice_date date NOT NULL,
    total_amount numeric DEFAULT 0 NOT NULL,
    status text DEFAULT 'posted'::text NOT NULL,
    voided_at timestamp with time zone,
    voided_by uuid,
    void_reason text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    supplier_invoice_no text,
    linked_order_id uuid,
    transport_charges numeric DEFAULT 0 NOT NULL,
    loading_charges numeric DEFAULT 0 NOT NULL,
    discount_amount numeric DEFAULT 0 NOT NULL,
    tax_amount numeric DEFAULT 0 NOT NULL,
    customer_po_no text,
    narration text,
    CONSTRAINT invoices_category_check CHECK ((category = ANY (ARRAY['fabric'::text, 'polybags'::text]))),
    CONSTRAINT invoices_invoice_type_check CHECK ((invoice_type = ANY (ARRAY['sale'::text, 'purchase'::text, 'purchase_order'::text, 'purchase_return'::text, 'sale_order'::text, 'sale_return'::text]))),
    CONSTRAINT invoices_status_check CHECK ((status = ANY (ARRAY['posted'::text, 'voided'::text])))
);


--
-- Name: items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    category text NOT NULL,
    default_unit text NOT NULL,
    last_purchase_rate numeric,
    last_sale_rate numeric,
    active boolean DEFAULT true NOT NULL,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    manual_stock_value numeric,
    fabric_group text,
    composition text,
    item_type text DEFAULT 'product'::text NOT NULL,
    CONSTRAINT items_category_check CHECK ((category = ANY (ARRAY['fabric'::text, 'polybags'::text]))),
    CONSTRAINT items_default_unit_check CHECK ((default_unit = ANY (ARRAY['KG'::text, 'PCS'::text]))),
    CONSTRAINT items_fabric_group_check CHECK (((fabric_group IS NULL) OR (fabric_group = 'in_house'::text))),
    CONSTRAINT items_item_type_check CHECK ((item_type = ANY (ARRAY['product'::text, 'service'::text])))
);


--
-- Name: journal_voucher_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.journal_voucher_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    voucher_id uuid NOT NULL,
    account_id uuid NOT NULL,
    party_id uuid,
    debit numeric DEFAULT 0 NOT NULL,
    credit numeric DEFAULT 0 NOT NULL,
    line_narration text
);


--
-- Name: journal_vouchers; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.journal_vouchers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    voucher_no text NOT NULL,
    voucher_date date NOT NULL,
    narration text,
    total_amount numeric DEFAULT 0 NOT NULL,
    status text DEFAULT 'posted'::text NOT NULL,
    voided_at timestamp with time zone,
    voided_by uuid,
    void_reason text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT journal_vouchers_status_check CHECK ((status = ANY (ARRAY['posted'::text, 'voided'::text])))
);


--
-- Name: jv_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.jv_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: ledger_entries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.ledger_entries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    entry_date date NOT NULL,
    account_id uuid NOT NULL,
    party_id uuid,
    debit numeric DEFAULT 0 NOT NULL,
    credit numeric DEFAULT 0 NOT NULL,
    reference_type text NOT NULL,
    reference_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    narration text,
    doc_no text,
    CONSTRAINT ledger_entries_reference_type_check CHECK ((reference_type = ANY (ARRAY['invoice'::text, 'invoice_edit'::text, 'expense'::text, 'payment'::text, 'opening_balance'::text, 'void'::text, 'journal_voucher'::text])))
);


--
-- Name: page_permissions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.page_permissions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    user_id uuid NOT NULL,
    page_key text NOT NULL,
    can_view boolean DEFAULT false NOT NULL,
    can_create boolean DEFAULT false NOT NULL,
    can_edit boolean DEFAULT false NOT NULL,
    can_approve boolean DEFAULT false NOT NULL,
    granted_by uuid,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT page_permissions_page_key_check CHECK ((page_key = ANY (ARRAY['dashboard'::text, 'entry_voucher'::text, 'entry_jv'::text, 'entry_sale'::text, 'entry_purchase'::text, 'item_master'::text, 'party_master'::text, 'reports'::text, 'settings'::text])))
);


--
-- Name: parties; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.parties (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    type text NOT NULL,
    category text[] DEFAULT '{}'::text[] NOT NULL,
    contact text,
    address text,
    ledger_account_id uuid,
    opening_balance numeric DEFAULT 0 NOT NULL,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    email text,
    ntn text,
    stn text,
    CONSTRAINT parties_type_check CHECK ((type = ANY (ARRAY['customer'::text, 'supplier'::text])))
);


--
-- Name: payments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    payment_date date NOT NULL,
    party_id uuid,
    direction text NOT NULL,
    amount numeric NOT NULL,
    method text,
    cash_bank_account_id uuid NOT NULL,
    linked_invoice_id uuid,
    notes text,
    status text DEFAULT 'posted'::text NOT NULL,
    voided_at timestamp with time zone,
    voided_by uuid,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    voucher_no text,
    void_reason text,
    direct_account_id uuid,
    cheque_no text,
    CONSTRAINT payments_direction_check CHECK ((direction = ANY (ARRAY['receipt'::text, 'payment'::text]))),
    CONSTRAINT payments_method_check CHECK ((method = ANY (ARRAY['cash'::text, 'bank_transfer'::text, 'cheque'::text, 'other'::text]))),
    CONSTRAINT payments_party_or_direct_account_check CHECK (((party_id IS NOT NULL) <> (direct_account_id IS NOT NULL))),
    CONSTRAINT payments_status_check CHECK ((status = ANY (ARRAY['posted'::text, 'voided'::text])))
);


--
-- Name: profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.profiles (
    id uuid NOT NULL,
    username text NOT NULL,
    full_name text NOT NULL,
    is_admin boolean DEFAULT false NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    last_login timestamp with time zone
);


--
-- Name: purchase_invoice_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.purchase_invoice_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: purchase_order_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.purchase_order_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: purchase_return_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.purchase_return_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: sale_invoice_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.sale_invoice_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: sale_order_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.sale_order_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: sale_return_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.sale_return_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: stock_movements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.stock_movements (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    item_id uuid NOT NULL,
    movement_date date NOT NULL,
    quantity_in numeric DEFAULT 0 NOT NULL,
    quantity_out numeric DEFAULT 0 NOT NULL,
    unit text NOT NULL,
    reference_type text NOT NULL,
    reference_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT stock_movements_reference_type_check CHECK ((reference_type = ANY (ARRAY['purchase_bill'::text, 'purchase_return'::text, 'sale_bill'::text, 'sale_return'::text, 'adjustment'::text, 'void'::text])))
);


--
-- Name: v_invoice_outstanding; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.v_invoice_outstanding WITH (security_invoker='true') AS
 SELECT id AS invoice_id,
    invoice_no,
    invoice_type,
    party_id,
    invoice_date,
    total_amount,
    (total_amount - COALESCE(( SELECT sum(pm.amount) AS sum
           FROM public.payments pm
          WHERE ((pm.linked_invoice_id = i.id) AND (pm.status = 'posted'::text))), (0)::numeric)) AS outstanding
   FROM public.invoices i
  WHERE (status = 'posted'::text);


--
-- Name: v_open_purchase_reservations; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.v_open_purchase_reservations WITH (security_invoker='true') AS
 SELECT ii.id,
    ii.invoice_id,
    ii.item_id,
    ii.quantity,
    ii.unit,
    ii.rate,
    ii.description,
    ii.reserved_for_party_id,
    i.invoice_no,
    i.invoice_date,
    it.name AS item_name,
    it.item_type
   FROM ((public.invoice_items ii
     JOIN public.invoices i ON ((i.id = ii.invoice_id)))
     LEFT JOIN public.items it ON ((it.id = ii.item_id)))
  WHERE ((ii.reserved_for_party_id IS NOT NULL) AND (i.invoice_type = 'purchase'::text) AND (i.status = 'posted'::text) AND (NOT (EXISTS ( SELECT 1
           FROM (public.invoice_items s
             JOIN public.invoices si ON ((si.id = s.invoice_id)))
          WHERE ((s.fulfilled_from_item_id = ii.id) AND (si.status = 'posted'::text))))));


--
-- Name: v_party_balances; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.v_party_balances WITH (security_invoker='true') AS
 SELECT p.id AS party_id,
    p.name,
    p.type,
    p.category,
    (COALESCE(sum(l.debit), (0)::numeric) - COALESCE(sum(l.credit), (0)::numeric)) AS balance
   FROM (public.parties p
     LEFT JOIN public.ledger_entries l ON ((l.account_id = p.ledger_account_id)))
  GROUP BY p.id, p.name, p.type, p.category;


--
-- Name: v_stock_balance; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.v_stock_balance WITH (security_invoker='true') AS
 SELECT i.id AS item_id,
    i.name,
    i.category,
    i.default_unit,
    (COALESCE(sum(m.quantity_in), (0)::numeric) - COALESCE(sum(m.quantity_out), (0)::numeric)) AS qty_on_hand
   FROM (public.items i
     LEFT JOIN public.stock_movements m ON ((m.item_id = i.id)))
  GROUP BY i.id, i.name, i.category, i.default_unit;


--
-- Name: v_trial_balance; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.v_trial_balance WITH (security_invoker='true') AS
 SELECT a.id AS account_id,
    a.name,
    a.type,
    COALESCE(sum(l.debit), (0)::numeric) AS total_debit,
    COALESCE(sum(l.credit), (0)::numeric) AS total_credit,
    (COALESCE(sum(l.debit), (0)::numeric) - COALESCE(sum(l.credit), (0)::numeric)) AS balance
   FROM (public.chart_of_accounts a
     LEFT JOIN public.ledger_entries l ON ((l.account_id = a.id)))
  GROUP BY a.id, a.name, a.type;


--
-- Data for Name: app_settings; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.app_settings (id, low_cash_threshold, high_payables_threshold, updated_at) FROM stdin;
1	0	0	2026-08-04 22:15:21.935755+00
\.


--
-- Data for Name: brand_settings; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.brand_settings (id, brand_key, display_name, category, logo_url, address, contact_info) FROM stdin;
0299a8a0-2264-4b87-9b93-a30b3714dd85	skf_polytex	SKF PolyTex	fabric	\N	\N	\N
970f2e06-7fbb-4e29-ac4c-61129711a4c2	skf_polybags	SKF PolyBags	polybags	\N	\N	\N
\.


--
-- Data for Name: chart_of_accounts; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.chart_of_accounts (id, name, type, is_system, created_at, cash_bank_kind, parent_account_id, brand_key) FROM stdin;
18a17032-5d3c-4f45-8731-7959254e37b0	Fuel & Transport	expense	t	2026-08-02 20:46:57.542673+00	\N	\N	\N
50201935-c3d5-4b05-8424-3f69c7b0507b	Rent	expense	t	2026-08-02 20:46:57.542673+00	\N	\N	\N
d05b4fa1-0ca1-4a2c-ab22-4342f93b0245	Salaries	expense	t	2026-08-02 20:46:57.542673+00	\N	\N	\N
1aea2139-d6a1-4581-b421-04dee3bb2234	Utilities	expense	t	2026-08-02 20:46:57.542673+00	\N	\N	\N
75d2313a-6eea-4ce3-bee0-232fcc06310e	Miscellaneous	expense	t	2026-08-02 20:46:57.542673+00	\N	\N	\N
46ff676e-30cb-49e1-901b-f714a0c05ed1	Cash in Hand	cash_bank	t	2026-08-02 20:46:57.542673+00	cash	\N	\N
8fd89e74-fc8e-4e1d-ba98-f837fd2e6bb6	Bank Account	cash_bank	t	2026-08-02 20:46:57.542673+00	bank	\N	\N
21c01cc6-ee96-4dcd-83c2-64871c947d95	AWAMI DYEING	party	f	2026-08-06 21:18:20.995209+00	\N	\N	\N
a0a21a09-6446-4de1-adfe-3a8ff21ed57b	GONDAL DYEING	party	f	2026-08-06 21:18:20.995209+00	\N	\N	\N
15d11f17-44ee-4a3b-9ace-7fd690a91023	BHUTTA DYEING	party	f	2026-08-06 21:18:20.995209+00	\N	\N	\N
85f9697c-6bc7-466e-bc6e-bd62edab7b56	MUNAWAR INDUSTRIES	party	f	2026-08-06 21:18:20.995209+00	\N	\N	\N
e0069fdb-38ed-4475-b4e7-a51af40322ee	BLUE HORIZON	party	f	2026-08-06 21:18:20.995209+00	\N	\N	\N
460aa95d-1519-4435-b641-3e76f6e0016e	NEKA PAK	party	f	2026-08-06 21:18:20.995209+00	\N	\N	\N
4ebee95b-f8ec-43c6-be50-5879ecf064e3	ZAK ENTERPRISES	party	f	2026-08-06 21:18:20.995209+00	\N	\N	\N
9682f10e-5b8d-46d2-99d0-98d8010a7f8d	UMER PLASTIC	party	f	2026-08-06 21:18:20.995209+00	\N	\N	\N
5a6b672c-cf6a-40ed-96d6-1c683bf71b65	Owner's Drawings	drawings	t	2026-08-09 19:56:17.864476+00	\N	\N	\N
d5cbfa4c-bc77-4560-8995-b2f8928aff38	Opening Balance Equity	capital	t	2026-08-11 16:37:27.579308+00	\N	\N	\N
425dc932-ca69-4c03-97fa-b08750e4851a	FORTA	party	f	2026-08-17 21:32:32.707225+00	\N	\N	\N
e6a42291-8735-4930-ac69-9669207641a0	SEDATE	party	f	2026-08-17 21:32:32.707225+00	\N	\N	\N
f45cdab6-64d0-47e8-b800-6de1b9921c90	Loans Receivable	asset	f	2026-08-17 21:32:32.707225+00	\N	\N	\N
f8c3d4ac-ec1f-4c5f-9007-e829c6bf7ab5	Loans Payables	liability	f	2026-08-17 21:32:32.707225+00	\N	\N	\N
d2a9abd2-6f4b-4eeb-85e5-77eb64b3a894	IVAR	party	f	2026-08-17 21:36:50.502286+00	\N	\N	\N
711995c7-e7c2-456b-a80b-85485676ff2d	DANISH SHAKIR	party	f	2026-08-17 21:36:50.502286+00	\N	\N	\N
a5a3e8ce-c000-4e8a-8b0b-bec262abbe32	ZUBAIR ENTERPRISE	party	f	2026-08-17 21:36:50.502286+00	\N	\N	\N
b2e3af17-88bf-4aa9-95ed-d58b6d8cb7f9	SKILL SPORTS	party	f	2026-08-17 21:36:50.502286+00	\N	\N	\N
4e15577b-2ac6-486d-ab03-9a1a438a21b2	Committee Receivable	asset	f	2026-08-17 21:42:01.509215+00	\N	\N	\N
546958e7-c3e6-415a-ba96-04534550a760	MEHMOOD KARACHI	party	f	2026-08-17 21:44:51.107649+00	\N	\N	\N
ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	RS PLASTIC	party	f	2026-08-17 21:48:22.363723+00	\N	\N	\N
34b3947f-3d7a-4a6e-ad06-74bdfa09d55c	Zakat	drawings	f	2026-08-17 22:31:03.552244+00	\N	\N	\N
c1279a3f-8815-4485-b393-96778ef5a521	Donation	expense	f	2026-08-17 22:31:03.552244+00	\N	\N	\N
c601aae0-067b-436a-9008-626e12fedc44	Cash Sale	party	f	2026-08-19 18:20:12.812449+00	\N	\N	\N
e5de6500-c628-4add-a1ab-a659937feea2	Naeem Printer	party	f	2026-08-22 15:32:26.829556+00	\N	\N	\N
8db3d249-e3fd-4feb-8637-8256201733d6	SAQLAIN SHEIKH	party	f	2026-08-23 19:27:04.287546+00	\N	\N	\N
f381c993-3a45-4110-95c4-79702f855f1d	Faraz Sports Hosiery Section	party	f	2026-08-28 05:42:14.08759+00	\N	\N	\N
f9e568c4-fbb6-4500-a222-1a7a53171d4c	FARAZ SPORTS DYEING	party	f	2026-08-28 07:27:07.207871+00	\N	\N	\N
50e275b8-01bb-44a7-9443-8cedb5646dd7	WP international	party	f	2026-08-31 20:43:25.184859+00	\N	\N	\N
28883430-1e5f-40ab-bf42-f340c229370a	Naveel soni	party	f	2026-08-31 20:56:43.077537+00	\N	\N	\N
5fac2769-57db-4f6a-b240-d3dd906158be	Gulam Cheema plastic	party	f	2026-08-31 22:20:49.868317+00	\N	\N	\N
04c19961-b817-440f-a92f-492ea308ea29	BCC 317	expense	f	2026-08-31 22:21:01.858098+00	\N	\N	\N
b414cafa-9164-4c44-a264-fb62a28206c1	SKF PolyTex Sales	sales	f	2026-09-02 17:14:39.510316+00	\N	\N	skf_polytex
1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	SKF PolyBags Sales	sales	f	2026-09-02 17:14:39.510316+00	\N	\N	skf_polybags
93277cdf-159d-4bb9-9f4d-5ac2a9436f56	SKF PolyTex Purchase	purchase	f	2026-09-02 17:14:39.510316+00	\N	\N	skf_polytex
97443ecd-e235-4fcf-b60c-7de5057553a2	SKF PolyBags Purchase	purchase	f	2026-09-02 17:14:39.510316+00	\N	\N	skf_polybags
6005ba1e-cd53-4805-9502-6a48a899f6eb	Sales (Opening Balance)	sales	t	2026-08-02 20:46:57.542673+00	\N	\N	\N
4d83866f-efb8-43d0-954a-b424f2711003	Purchase (Opening Balance)	purchase	t	2026-08-02 20:46:57.542673+00	\N	\N	\N
690fa205-be66-4b6c-8ea4-3372e54692bc	Hassan Sb KARACHI	party	f	2026-10-06 08:17:38.68556+00	\N	\N	\N
\.


--
-- Data for Name: document_audit_log; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.document_audit_log (id, action, doc_family, doc_type, doc_no, doc_date, brand_key, party_name, amount, performed_by, performed_by_name, performed_at, snapshot) FROM stdin;
f2e8b8ea-1d63-4ab5-b922-f71a21b0ccf6	deleted	invoice	purchase	PI-03	2026-08-17	skf_polybags	ZAK ENTERPRISES	500000	3b485a4c-5dcb-4a33-885c-7a9f62427783	Admin	2026-10-30 18:25:51.498708+00	{"items": [{"id": "bc70f6c0-5a98-4b94-a316-7973770aa3a5", "gsm": null, "rate": 1000, "unit": "KG", "color": null, "amount": 500000, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 500, "narration": "Check", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}], "invoice": {"id": "aab8c3ef-5ba3-49dc-8859-05cb730c6ec7", "status": "voided", "category": "polybags", "party_id": "3df7c6fc-b219-4436-99c4-4caba186a5ae", "brand_key": "skf_polybags", "narration": null, "voided_at": "2026-08-21T17:16:12.283392+00:00", "voided_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "created_at": "2026-08-17T22:22:14.92634+00:00", "created_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "invoice_no": "PI-03", "tax_amount": 0, "void_reason": "Checking", "invoice_date": "2026-08-17", "invoice_type": "purchase", "total_amount": 500000, "customer_po_no": null, "discount_amount": 0, "linked_order_id": null, "loading_charges": 0, "transport_charges": 0, "supplier_invoice_no": "468"}}
14f15be8-806f-495d-ad7f-9eb7f47af55a	deleted	payment	cpv	CPV-51	2026-10-12	\N	ZAK ENTERPRISES	300000	3b485a4c-5dcb-4a33-885c-7a9f62427783	Admin	2026-10-14 06:09:26.752612+00	{"payment": {"id": "c04c3c53-bb7e-4adf-9918-9f6bb38a234b", "notes": "From Awami", "amount": 300000, "method": "cash", "status": "voided", "party_id": "3df7c6fc-b219-4436-99c4-4caba186a5ae", "cheque_no": null, "direction": "payment", "voided_at": "2026-10-14T06:09:19.27389+00:00", "voided_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "created_at": "2026-10-12T19:52:44.936962+00:00", "created_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "voucher_no": "CPV-51", "void_reason": "double", "payment_date": "2026-10-12", "direct_account_id": null, "linked_invoice_id": null, "cash_bank_account_id": "46ff676e-30cb-49e1-901b-f714a0c05ed1"}, "party_name": "ZAK ENTERPRISES", "direct_account_name": null, "cash_bank_account_name": "Cash in Hand"}
d0a477ca-b06b-4155-909f-c9eeddecb898	deleted	payment	crv	CRV-34	2026-10-12	\N	FARAZ SPORTS DYEING	1200000	3b485a4c-5dcb-4a33-885c-7a9f62427783	Admin	2026-10-14 06:09:35.968411+00	{"payment": {"id": "10ff369c-eea4-42d3-b904-33c8e60c9ddd", "notes": "2 chq", "amount": 1200000, "method": "cash", "status": "voided", "party_id": "15f0a516-f34b-41ce-80df-e21cc0554b9a", "cheque_no": null, "direction": "receipt", "voided_at": "2026-10-14T06:06:12.17239+00:00", "voided_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "created_at": "2026-10-12T18:49:47.598041+00:00", "created_by": "e7399901-e484-46a3-95dc-60bc308f5426", "voucher_no": "CRV-34", "void_reason": "double", "payment_date": "2026-10-12", "direct_account_id": null, "linked_invoice_id": null, "cash_bank_account_id": "46ff676e-30cb-49e1-901b-f714a0c05ed1"}, "party_name": "FARAZ SPORTS DYEING", "direct_account_name": null, "cash_bank_account_name": "Cash in Hand"}
d9477820-5ea6-45f6-bc11-5fc2dd2a5db6	deleted	invoice	purchase	PI-05	2026-10-01	skf_polybags	ZAK ENTERPRISES	2380000.70	3b485a4c-5dcb-4a33-885c-7a9f62427783	Admin	2026-10-30 18:40:39.747056+00	{"items": [{"id": "0dbcad65-e1e5-4e6f-96db-ffde0e85016c", "gsm": null, "rate": 680, "unit": "KG", "color": null, "amount": 378250.00, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 556.25, "narration": "24-08-26", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "dac26ab7-d037-40ad-ab6d-bd0ae95d5786", "gsm": null, "rate": 640, "unit": "KG", "color": null, "amount": 16000, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 25, "narration": "22 09 26", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "b513d502-6df2-4927-80c5-027f03922785", "gsm": null, "rate": 640, "unit": "KG", "color": null, "amount": 129888.00, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 202.95, "narration": "26-09-26", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "e323cc80-ebd1-425c-9828-a17b52552121", "gsm": null, "rate": 665, "unit": "KG", "color": null, "amount": 21911.75, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 32.95, "narration": "18 Aug", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "e42a11b2-23ee-43f3-a3f9-1b311c6607c0", "gsm": null, "rate": 640, "unit": "KG", "color": null, "amount": 66944.0, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 104.6, "narration": "23 Sept", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "e620033f-9be8-423c-bf65-e259e1795f84", "gsm": null, "rate": 110, "unit": "KG", "color": null, "amount": 29370, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 267, "narration": null, "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "a94b8782-dbdc-4b59-85cb-e9b1c44fbb91", "gsm": null, "rate": 730, "unit": "KG", "color": null, "amount": 194910, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 267, "narration": "Waste", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "e4b9fd66-a1cb-40a4-bafe-b5fed4ca8eab", "gsm": null, "rate": 625, "unit": "KG", "color": null, "amount": 148500.0, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 237.6, "narration": "Waste", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "d87fab24-42c1-48cd-b5e6-0a778ef2a251", "gsm": null, "rate": 615, "unit": "KG", "color": null, "amount": 164051.25, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 266.75, "narration": "21 Aug", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "1f7e3cf5-b701-4fba-8c5c-408a36228388", "gsm": null, "rate": 615, "unit": "KG", "color": null, "amount": 328717.5, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 534.5, "narration": "15 Sept", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "9983d9c0-c1b9-410c-8fb7-25360043d4dc", "gsm": null, "rate": 635, "unit": "KG", "color": null, "amount": 396430.5, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 624.3, "narration": "25 Sept", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "9d51a08f-b4fc-49d1-8420-69662478a7cd", "gsm": null, "rate": 880, "unit": "KG", "color": null, "amount": 79376.0, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 90.2, "narration": "20 Aug", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "a8e9913c-749d-4420-b212-20cddb979528", "gsm": null, "rate": 130, "unit": "KG", "color": null, "amount": 8840, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 68, "narration": "22 Aug", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "ca692341-dcb4-4855-8638-3d1d2ab1aee9", "gsm": null, "rate": 17647, "unit": "PCS", "color": null, "amount": 17647, "item_id": "a4d88bd2-4cc5-46b6-8a5a-7320f8676507", "quantity": 1, "narration": "Awami", "description": "SALE TAX INVOICE", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "30ddfd8d-24c0-49b7-b8da-71a27d5928ab", "gsm": null, "rate": 665, "unit": "KG", "color": null, "amount": 21399.70, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 32.18, "narration": "15 Aug", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "cb46afed-085f-475c-bdb4-400cb341d129", "gsm": null, "rate": 880, "unit": "KG", "color": null, "amount": 25168.0, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 28.6, "narration": "15 Aug", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "20c508d7-24bd-487c-88fc-b4481a00f54a", "gsm": null, "rate": 1581, "unit": "PCS", "color": null, "amount": 1581, "item_id": "4237b09a-1618-403a-9c21-18976904a79d", "quantity": 1, "narration": null, "description": "Block", "reserved_for_party_id": null, "fulfilled_from_item_id": null}, {"id": "112a7d55-4c67-4990-9b2b-ec6c045bcd0b", "gsm": null, "rate": 680, "unit": "KG", "color": null, "amount": 351016.0, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 516.2, "narration": "30 July Missing Bill", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}], "invoice": {"id": "352f89f8-dcd5-4ffa-a651-3aff424ea412", "status": "voided", "category": "polybags", "party_id": "3df7c6fc-b219-4436-99c4-4caba186a5ae", "brand_key": "skf_polybags", "narration": null, "voided_at": "2026-10-30T18:40:35.859405+00:00", "voided_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "created_at": "2026-10-30T18:15:05.180335+00:00", "created_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "invoice_no": "PI-05", "tax_amount": 0, "void_reason": "double", "invoice_date": "2026-10-01", "invoice_type": "purchase", "total_amount": 2380000.70, "customer_po_no": null, "discount_amount": 0, "linked_order_id": null, "loading_charges": 0, "transport_charges": 0, "supplier_invoice_no": null}}
0b60583c-2349-4e8a-bdbf-324a2b046da3	deleted	invoice	sale	SI-39	2026-12-07	skf_polybags	FARAZ SPORTS DYEING	337980.0	3b485a4c-5dcb-4a33-885c-7a9f62427783	Admin	2026-12-07 12:16:05.007881+00	{"items": [{"id": "64d605e9-a910-4c71-a284-4078a3389fed", "gsm": null, "rate": 600, "unit": "KG", "color": null, "amount": 337980.0, "item_id": "7f06a687-636e-4f8a-b4be-8fb4d4090352", "quantity": 563.3, "narration": "36*60", "description": "LLD Polybag", "reserved_for_party_id": null, "fulfilled_from_item_id": null}], "invoice": {"id": "a5ce6dee-c402-4661-b6f0-8934844a683c", "status": "voided", "category": "polybags", "party_id": "15f0a516-f34b-41ce-80df-e21cc0554b9a", "brand_key": "skf_polybags", "narration": null, "voided_at": "2026-12-07T12:15:59.347619+00:00", "voided_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "created_at": "2026-12-07T12:12:17.035338+00:00", "created_by": "3b485a4c-5dcb-4a33-885c-7a9f62427783", "invoice_no": "SI-39", "tax_amount": 0, "void_reason": "missing", "invoice_date": "2026-12-07", "invoice_type": "sale", "total_amount": 337980.0, "customer_po_no": null, "discount_amount": 0, "linked_order_id": null, "loading_charges": 0, "transport_charges": 0, "supplier_invoice_no": null}}
\.


--
-- Data for Name: expenses; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.expenses (id, expense_date, expense_account_id, cash_bank_account_id, brand_key, description, amount, status, voided_at, voided_by, void_reason, created_by, created_at) FROM stdin;
\.


--
-- Data for Name: heartbeat; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.heartbeat (id, pinged_at) FROM stdin;
1	2026-12-22 05:55:45+00
\.


--
-- Data for Name: invoice_items; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.invoice_items (id, invoice_id, quantity, unit, rate, description, item_id, narration, reserved_for_party_id, fulfilled_from_item_id, color, gsm) FROM stdin;
8854508f-5831-42a2-8ce5-4b9732b3f0b8	68987bdb-747f-4263-b7cb-f496f4582025	250	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Black	\N
52bfd468-1a3f-43dd-b002-7abe43447d21	68987bdb-747f-4263-b7cb-f496f4582025	125	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Navy 193932 TPG	\N
312db585-eef0-4e28-821a-12219c95ae6d	68987bdb-747f-4263-b7cb-f496f4582025	125	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Frost Grey TPG 170000	\N
202fcecd-f3ac-43ea-8905-1086eeae6f14	68987bdb-747f-4263-b7cb-f496f4582025	125	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Walnut TPG 181112	\N
f513e2a9-5dd6-4719-acbe-a2851cf89910	68987bdb-747f-4263-b7cb-f496f4582025	125	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Merlot TPG 191534	\N
d69f1ef6-bae2-47ef-bc54-fce793031b24	35a918b0-1af8-4197-bfb2-15292f1e3825	25	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	L Grey	190-200
da7402f4-513a-4402-8eb8-08b9bbfd4958	35a918b0-1af8-4197-bfb2-15292f1e3825	50	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	D Grey	190-200
2914eade-268d-4c16-b4b9-e4de04f6ac07	35a918b0-1af8-4197-bfb2-15292f1e3825	50	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	Maroon	190-200 
924238cc-6064-4e0c-ad1e-7c898b252edb	35a918b0-1af8-4197-bfb2-15292f1e3825	50	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	Olive	190-200 
48bff98e-71c0-492a-826b-0b75512525cc	35a918b0-1af8-4197-bfb2-15292f1e3825	50	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	Sky	190-200 
de05bad7-ea20-4493-bc03-ef5356f0b4a1	35a918b0-1af8-4197-bfb2-15292f1e3825	50	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	Navy	190-200 
5140ed32-9ff0-4272-8061-358cdc54c626	beefd98a-d86c-49af-b224-a977eb0dbcc3	250	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Black 	270-280
055e6c00-b4d7-441d-ba40-6b1491918981	beefd98a-d86c-49af-b224-a977eb0dbcc3	150	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Brown	270-280
e2db07db-2de3-4486-83ae-007dadc7d3e1	beefd98a-d86c-49af-b224-a977eb0dbcc3	150	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Walnut 	270-280 
f909cfbc-6154-47a8-b804-cc4dce480156	beefd98a-d86c-49af-b224-a977eb0dbcc3	150	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Grey	270-280 
1e8143cf-2b25-40dd-afed-748318647d60	beefd98a-d86c-49af-b224-a977eb0dbcc3	150	KG	1450	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Off White	270-280
c47e4942-5971-48d6-bc62-803a95da1786	2af26f0a-2772-4fbf-ada3-7fd24f412095	30	KG	820	PP	bc16062b-8939-428a-8872-7a6d4313be26	10×14	\N	\N	\N	\N
108a0954-008c-4f0d-ab09-59da67692be4	42d4600a-20e0-4681-907a-42e33861d4bc	1600	PCS	65	Flyers	495d1db9-95b6-4be4-9268-226a56554d7a	\N	\N	\N	\N	\N
8972c8f7-bb8c-4211-98ff-f68ee92a5b3a	42d4600a-20e0-4681-907a-42e33861d4bc	3	PCS	1500	Screens	f2fd52a8-be5e-469d-970a-4e53f9925494	\N	\N	\N	\N	\N
2c45e5aa-c109-49f9-ab47-ebad0d68d827	eb802a96-5a6e-4945-9a9e-b4e136711362	1200	PCS	35	Eva bag	9183c9b2-6fd5-4057-a8aa-b5e264312127	\N	\N	\N	\N	\N
c5f0c4cc-e3b7-48aa-96c6-791b56780a84	eb802a96-5a6e-4945-9a9e-b4e136711362	1	PCS	1000	Screens	f2fd52a8-be5e-469d-970a-4e53f9925494	\N	\N	\N	\N	\N
546f3ef5-6940-48e8-a2bc-803e0610d6f8	2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	58.35	KG	760	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	04-08-26	\N	\N	\N	\N
9d48ae84-334d-4659-a794-9bb7320d65dc	2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	151.7	KG	760	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	18-08-26	\N	\N	\N	\N
d9a1f326-6dfc-42a2-ba5e-7949dd505f51	2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	120	KG	760	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	17-08-26	\N	\N	\N	\N
86ef6fba-78aa-4997-9ddf-17590cfbd344	12f790cb-3295-41cd-b7b3-bc4c449d236f	60	KG	820	PP	bc16062b-8939-428a-8872-7a6d4313be26	\N	\N	\N	\N	\N
7ee9e3f0-a7e6-4a65-8a94-8e1a1f63c0dc	f2e7eca9-ca09-4c2e-be49-ae68b89ce3e1	298.35	KG	780	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	\N	\N	\N	\N
2679985f-1c85-48d3-93c0-2f0753dbff35	f2e7eca9-ca09-4c2e-be49-ae68b89ce3e1	85.7	KG	780	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	\N	\N	\N	\N
15f4a4ed-f8e8-49cf-be97-405714375d7e	800635de-c64c-4384-b623-201051c0b016	304.3	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Black	\N
2ac2f97e-8db7-4a17-9d74-93b7e98d0258	800635de-c64c-4384-b623-201051c0b016	171.5	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Navy 193932 TPG	\N
09c54c9d-6f97-4522-805c-709482a899b7	800635de-c64c-4384-b623-201051c0b016	158.4	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Frost Grey TPG 170000	\N
8f9384a5-33b6-453f-a1c0-d81d3d509347	800635de-c64c-4384-b623-201051c0b016	111	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Walnut TPG 181112	\N
6fab865b-3209-4642-a917-68bf8351011c	800635de-c64c-4384-b623-201051c0b016	133.7	KG	1550	Scuba Fabric	89acf469-10bd-48f9-bcd1-24497e4cf3b3	\N	\N	\N	Merlot TPG 191534	\N
8d4e6ea0-bc0b-4e61-99fd-e1d05b2d66bb	7a7537f6-a64d-42c9-8750-94b1073e5ba0	1498.8	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	36×60 Mix	\N	\N	\N	\N
cb9b6563-3328-4d1f-a0a0-9159f7e6e5e9	7a7537f6-a64d-42c9-8750-94b1073e5ba0	140.95	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Reel 26"	\N	\N	\N	\N
ede04511-afcf-4c25-ad56-dee23847f745	e7396391-efd6-47b4-98e0-2c21e0e6b134	24.4	KG	2500	Fabric	9307a034-5509-4f0c-9674-d948f7cd7ece	\N	\N	\N	\N	\N
3a5da18f-d669-48f8-ae96-6f4e4e640526	e8d8525c-05dc-4be9-b34f-4215739127d1	38	KG	820	PP	bc16062b-8939-428a-8872-7a6d4313be26	10×12 Tape	\N	\N	\N	\N
00aef5a0-780b-4c0f-88ed-edb0cdc7dfbe	2af7d047-2bf3-4ca9-a2cc-54de244fb80f	30	KG	820	PP	bc16062b-8939-428a-8872-7a6d4313be26	12×14 Tape	\N	\N	\N	\N
aa208e81-d1f4-4560-af95-8dc49d9091a1	2af7d047-2bf3-4ca9-a2cc-54de244fb80f	30	KG	820	PP	bc16062b-8939-428a-8872-7a6d4313be26	14×18	\N	\N	\N	\N
8e823b86-f743-4c5a-9487-546920cfa273	0f3c00aa-1ed9-4cf7-b922-f4742b83352b	302.4	KG	790	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	17/09/2026	\N	\N	\N	\N
23fdd040-0a57-4f41-8d05-4895e702d7cf	0f3c00aa-1ed9-4cf7-b922-f4742b83352b	153.1	KG	790	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	19/09/2026	\N	\N	\N	\N
49583254-3e8c-40bc-a069-3f6ea99d9ac4	ce232888-9819-4d54-9640-cce5c9095487	274.85	KG	680	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Polybag 30*50.  11 bags	\N	\N	\N	\N
fb5dcb71-6ea8-4281-96c9-b8bfd2607763	ce232888-9819-4d54-9640-cce5c9095487	259.65	KG	680	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	9 bags 40*60	\N	\N	\N	\N
e3480245-6ed5-4701-9e32-76f0150faced	a749df9c-ef18-4b8f-87be-68a4800f88fd	202.8	KG	740	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	\N	\N	\N	\N
59b2a05e-8000-4900-90ce-f2ca37420199	a749df9c-ef18-4b8f-87be-68a4800f88fd	204.85	KG	740	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	\N	\N	\N	\N
d6d9332a-b38a-4191-adf3-de790d2ed5c2	a749df9c-ef18-4b8f-87be-68a4800f88fd	216.65	KG	740	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	\N	\N	\N	\N
6074345e-bbd9-4a2a-8ab5-3cdaee5fb096	2738c25c-2776-4ac6-aee9-e950be2af492	85.7	KG	670	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Awami 29 aug	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	\N	\N	\N
bf6f11b5-eadf-4192-8cb9-f0318bffc5b2	2738c25c-2776-4ac6-aee9-e950be2af492	298.35	KG	670	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	02 sept	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	\N	\N	\N
2da712e9-8a28-440a-9c48-55e6ca02456e	2738c25c-2776-4ac6-aee9-e950be2af492	302.4	KG	690	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	17 sept	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	\N	\N	\N
3070bd2e-4f12-48e0-855a-ecea794c0a7c	2738c25c-2776-4ac6-aee9-e950be2af492	153.1	KG	690	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	19 sept	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	\N	\N	\N
bad48767-0024-43e6-b2f1-03225e17c8b6	2738c25c-2776-4ac6-aee9-e950be2af492	58.35	KG	670	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	17 aug	15f0a516-f34b-41ce-80df-e21cc0554b9a	\N	\N	\N
2817cdec-ea1b-4ea4-8c42-c49e0a81798b	2738c25c-2776-4ac6-aee9-e950be2af492	114.75	KG	655	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	22 sept	15f0a516-f34b-41ce-80df-e21cc0554b9a	\N	\N	\N
f9b7e9f5-7644-4fc1-aaa7-bfd01a7b3ec7	2738c25c-2776-4ac6-aee9-e950be2af492	131.7	KG	730	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	18 aug	15f0a516-f34b-41ce-80df-e21cc0554b9a	\N	\N	\N
a17e4e7f-eacb-4299-8f46-eb501513c373	2738c25c-2776-4ac6-aee9-e950be2af492	125	KG	730	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	50% of Faraz Sports Waste	15f0a516-f34b-41ce-80df-e21cc0554b9a	\N	\N	\N
5b10b99c-2fc0-47d8-b8cd-9310b5ffd121	2738c25c-2776-4ac6-aee9-e950be2af492	2289.75	PCS	565	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Total	15f0a516-f34b-41ce-80df-e21cc0554b9a	\N	\N	\N
3eed1610-e8c9-455f-811e-65f2258b545c	2738c25c-2776-4ac6-aee9-e950be2af492	28.4	KG	640	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
e56bf77c-f06c-4ce9-b41a-7d2702db9aa9	2738c25c-2776-4ac6-aee9-e950be2af492	82.15	KG	670	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
0ebfe783-d53f-4fae-a763-1bdcfe69308a	2738c25c-2776-4ac6-aee9-e950be2af492	25	KG	610	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
7265efc6-3323-45c9-be4b-d7245090acaf	2738c25c-2776-4ac6-aee9-e950be2af492	266.4	KG	650	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
23751c2f-ce6a-4d62-8062-6995f524b456	2738c25c-2776-4ac6-aee9-e950be2af492	23.35	KG	615	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
6e8ec657-e913-4b2a-aa93-d7953ed850fc	2738c25c-2776-4ac6-aee9-e950be2af492	251.6	KG	680	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
989d9b24-1761-4ebd-a68c-047ae7f2445f	2738c25c-2776-4ac6-aee9-e950be2af492	398.05	KG	615	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
ae277262-f49f-4771-96cd-bea066dadd56	2738c25c-2776-4ac6-aee9-e950be2af492	25	KG	640	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
f8a8a9ab-b936-4a97-bc38-9105d4a12f0a	2738c25c-2776-4ac6-aee9-e950be2af492	59.35	KG	615	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
9192fb8f-6d73-450d-b3af-7c2d86b50e3a	2738c25c-2776-4ac6-aee9-e950be2af492	189.05	KG	615	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
e7bfac85-deb2-4b2b-8b22-7853b2390941	2738c25c-2776-4ac6-aee9-e950be2af492	556.25	KG	680	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
bc36959c-9e54-47ac-8065-884b8c3a862b	2738c25c-2776-4ac6-aee9-e950be2af492	227.95	KG	640	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
4f5f1e94-1a67-40df-a097-216381c9a11f	2738c25c-2776-4ac6-aee9-e950be2af492	32.95	KG	665	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
1ac1329e-b4f7-41e8-9e6d-156d8119bb43	2738c25c-2776-4ac6-aee9-e950be2af492	104.6	KG	640	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
2461f425-2e4f-4744-ac99-e7a3dcab4aee	2738c25c-2776-4ac6-aee9-e950be2af492	267	KG	110	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Waste	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
2db3eeda-e47c-4012-b85f-e73bc1c93047	2738c25c-2776-4ac6-aee9-e950be2af492	267	KG	730	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
6a61854a-ae68-416a-80ee-4c6c8d935cf3	2738c25c-2776-4ac6-aee9-e950be2af492	237.6	KG	625	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
e86de2e2-6139-453f-add5-7073666273c9	2738c25c-2776-4ac6-aee9-e950be2af492	32.18	KG	665	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
57ed513f-0022-4eb4-bf4e-0ecb1e872d9f	2738c25c-2776-4ac6-aee9-e950be2af492	28.64	KG	880	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Tape - Print 	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
032acd79-2e6c-4f10-91e2-52e950c60faf	2738c25c-2776-4ac6-aee9-e950be2af492	266.75	KG	615	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	\N	\N	\N
5e89b5c0-93c8-41b1-9760-ff3e21c34b2a	2738c25c-2776-4ac6-aee9-e950be2af492	534.5	KG	615	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	\N	\N	\N
6da4ed64-e43e-4d27-ad6f-0641fa9d260d	2738c25c-2776-4ac6-aee9-e950be2af492	90.2	KG	880	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Faraz Print	\N	\N	\N	\N
e043fd6f-369f-4d68-97ab-f5a43191a68e	2738c25c-2776-4ac6-aee9-e950be2af492	624.3	KG	635	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	6622aa8e-84f7-49e6-a885-370bf0f71839	\N	\N	\N
f6f3503e-f2fc-46fd-91dd-cdd240850c96	2738c25c-2776-4ac6-aee9-e950be2af492	68	KG	130	Tape	8a11c81c-6a26-4195-bad5-80128627036c	Tape	\N	\N	\N	\N
b446e5c3-0ca4-4eca-96e3-b10922bc9384	2738c25c-2776-4ac6-aee9-e950be2af492	516.2	KG	680	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Ghumman 30 July 26	635db2c3-1801-44a6-822a-cf1dbc116223	\N	\N	\N
84c0cf77-ff24-4367-8f66-8e175963d651	453f14e6-1e88-4c77-aebd-dee792330555	48.3	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	L Grey	190-200
7a106946-0de6-4305-a6f6-61beb1bf7c4a	453f14e6-1e88-4c77-aebd-dee792330555	41.7	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	D Grey	190-200
8ab7a493-e37e-43f2-9f5f-e3cb47bfd033	453f14e6-1e88-4c77-aebd-dee792330555	73.2	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	Maroon	190-200 
178fbfc2-a24a-4803-9df2-dd9c04a4978e	453f14e6-1e88-4c77-aebd-dee792330555	27.9	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	Olive	190-200 
99fa98fd-2f88-4c54-bb92-53f3c3a5074b	453f14e6-1e88-4c77-aebd-dee792330555	40.5	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	Sky	190-200 
c4f95338-eb6b-4375-99b3-7044601ff6d2	453f14e6-1e88-4c77-aebd-dee792330555	44.5	KG	2000	Cationic Lycra Jersey	d29e3283-803e-4355-9a53-2c7f5cf56cbc	\N	\N	\N	Navy	190-200 
ee3d4b69-16bb-4c6b-b87a-29c91ec0b702	56cdac16-2d7b-483c-ac61-8d5028a6fa30	62.9	KG	740	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Bill no 704	\N	\N	\N	\N
ef10ccf7-e185-4407-a711-f852c85d1a58	700fe1c6-a583-447a-8d65-26aed64242b4	266.75	KG	680	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Bill no 707 on bil book	\N	\N	\N	\N
8c272c6a-9967-43ad-b2ed-3f18d73afbf2	585413ae-363f-461b-b1fe-7a67eb724cfd	114.75	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	22-09-26	\N	2817cdec-ea1b-4ea4-8c42-c49e0a81798b	\N	\N
15b49b6a-5892-43e6-92c7-73db2a572ab0	585413ae-363f-461b-b1fe-7a67eb724cfd	333.8	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	25-09-26	\N	\N	\N	\N
05f349f9-72ff-4ab5-b4d1-135a0e7c0cc7	585413ae-363f-461b-b1fe-7a67eb724cfd	566.2	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	26-09-26	\N	\N	\N	\N
584099c3-8c89-4b72-9dbd-e441135b0880	585413ae-363f-461b-b1fe-7a67eb724cfd	155.75	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	02-10-26	\N	\N	\N	\N
3049bb93-69b1-47b1-a29c-186500fc8d26	585413ae-363f-461b-b1fe-7a67eb724cfd	583.45	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	05-10-26	\N	\N	\N	\N
d6f4070d-008f-412f-9d81-c505b935865c	f7dd082e-f271-4b1e-a07a-e59e601c721f	25	KG	2500	Lycra Jersey	964f8d13-6368-4a80-9baf-5a113707aa96	Option B	\N	\N	Off White 	200
2aca9847-7773-4ada-931e-71c837393f5a	f7dd082e-f271-4b1e-a07a-e59e601c721f	25	KG	2500	Lycra Jersey	964f8d13-6368-4a80-9baf-5a113707aa96	B	\N	\N	Green	200
8b9cbc13-de8f-41e2-80f8-051b07c73a74	f7dd082e-f271-4b1e-a07a-e59e601c721f	25	KG	2500	Lycra Jersey	964f8d13-6368-4a80-9baf-5a113707aa96	C	\N	\N	Black	200
4a2365e5-590c-40cf-b700-35ded4b9bc04	f7dd082e-f271-4b1e-a07a-e59e601c721f	25	KG	2500	Lycra Jersey	964f8d13-6368-4a80-9baf-5a113707aa96	A	\N	\N	Navy 	200
e39473b0-ebe1-41b2-8ba9-97bef3e1db87	f7dd082e-f271-4b1e-a07a-e59e601c721f	25	KG	2000	Micro Fleece	5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	C	\N	\N	Black 	280
2047995c-f222-4b03-aac4-c2a5ccee3ffc	f7dd082e-f271-4b1e-a07a-e59e601c721f	25	KG	2000	Micro Fleece	5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	C	\N	\N	Green	280
f2f9f5c7-9907-4616-b6dd-96141a7a42f0	dc0487f4-a0f1-4ed3-9409-638ce3dc660d	30	KG	850	PP	bc16062b-8939-428a-8872-7a6d4313be26	10×12	\N	\N	\N	\N
ce62a636-6fae-4f8b-8d28-a62f397c5cb0	dc0487f4-a0f1-4ed3-9409-638ce3dc660d	60	PCS	850	PP	bc16062b-8939-428a-8872-7a6d4313be26	12×14	\N	\N	\N	\N
121c8b5c-f41a-449d-b123-f1da3091dda2	89e4be8e-07a0-4c6f-b6fb-63c3c08111d9	310.9	KG	790	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	12 bags 36*56	\N	\N	\N	\N
2ce58ffb-4d3e-486e-8198-36bf6d8b1506	89e4be8e-07a0-4c6f-b6fb-63c3c08111d9	109.6	KG	790	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	4 bags 31*52	\N	\N	\N	\N
872aee16-97b1-4a44-bf41-031c6b6055e5	19aa0891-41b1-486f-a91a-9905a9fe4377	57.5	KG	700	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Polybag 36*48	\N	\N	\N	\N
d51c70f9-2f38-41d9-bcc1-ed93de378eea	19aa0891-41b1-486f-a91a-9905a9fe4377	130	PCS	40	Eva bag	9183c9b2-6fd5-4057-a8aa-b5e264312127	Polybag cuaotti	\N	\N	\N	\N
57f9c667-3278-4399-8a09-be2e30899bb1	19aa0891-41b1-486f-a91a-9905a9fe4377	190	PCS	42	Eva bag	9183c9b2-6fd5-4057-a8aa-b5e264312127	Polybag 10*12. Double  print (udia)	\N	\N	\N	\N
f82b7beb-92f8-46d6-a5da-f9ddea718dc9	19aa0891-41b1-486f-a91a-9905a9fe4377	315	PCS	47	Eva bag	9183c9b2-6fd5-4057-a8aa-b5e264312127	Polybag 13*15. (Udia)	\N	\N	\N	\N
d42beea0-4d71-407c-ac1b-bfff08a50a53	19aa0891-41b1-486f-a91a-9905a9fe4377	2	KG	750	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	\N	\N	\N	\N
bd0c66e2-0c22-4e8a-b7f9-817dbcb44b42	f5b7e06f-e420-485c-9e70-d931f4ad369b	7200	PCS	15	PP	bc16062b-8939-428a-8872-7a6d4313be26	Esercito polybag. 12*16+2	\N	\N	\N	\N
ca2a0088-9d9b-4581-b4a3-7613b34f6a0d	f5b7e06f-e420-485c-9e70-d931f4ad369b	6700	PCS	16	PP	bc16062b-8939-428a-8872-7a6d4313be26	Esercito polybag. 13*17+2. 	\N	\N	\N	\N
c54ced9a-c6ba-4988-8648-16713cce233a	5317b669-4397-49db-9601-fc8659b39ded	30	KG	860	PP	bc16062b-8939-428a-8872-7a6d4313be26	10×12	\N	\N	\N	\N
1aef2566-e642-482d-89ac-6d423c7cd379	5317b669-4397-49db-9601-fc8659b39ded	60	KG	860	PP	bc16062b-8939-428a-8872-7a6d4313be26	12×14	\N	\N	\N	\N
c6bfd58e-83bf-47a3-9037-1deed4f65e0d	5317b669-4397-49db-9601-fc8659b39ded	60	KG	860	PP	bc16062b-8939-428a-8872-7a6d4313be26	14×18	\N	\N	\N	\N
a1d673db-4794-4323-b128-995f271d68b8	1719e371-7967-4e87-8f44-e0a676f45f38	532.5	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	36×60 06-10-26	\N	\N	\N	\N
369e4a15-93c8-4e10-a8c7-653adc1d6643	1719e371-7967-4e87-8f44-e0a676f45f38	528.6	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	36×60 13-10-26	\N	\N	\N	\N
e48f9d2b-0be5-4749-8e0b-f2c9cb6e4a17	1719e371-7967-4e87-8f44-e0a676f45f38	564.6	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	36×60 19-10-26	\N	\N	\N	\N
df588061-392d-447a-8856-5daca18dc721	1719e371-7967-4e87-8f44-e0a676f45f38	528.95	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	36×60 22-10-26	\N	\N	\N	\N
f956b4e9-193a-4f1d-a72c-b94a467636e2	1719e371-7967-4e87-8f44-e0a676f45f38	52.7	KG	780	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	8×10 22-10-26	\N	\N	\N	\N
f2724cfc-8645-43ad-9a7c-4a399dcb05d9	48dcc972-f4be-432f-8584-60cbe7fb6637	75	KG	650	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Print Maal Partial Bill	\N	\N	\N	\N
b9cb2e46-2bb1-4df9-b287-011ce5bac3d2	f5816ef7-4104-4882-b6a2-1910a197cd63	75	KG	650	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Print Maal Partial Bill	\N	\N	\N	\N
3f4bc56c-b41e-4471-9c30-caae6c4be0cc	700b5a80-bc0e-4798-8216-c35b7672f7a2	33.2	KG	2000	Micro Fleece	5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	\N	\N	\N	Black	\N
44b88d48-7b01-443f-8ad3-a06db041026c	700b5a80-bc0e-4798-8216-c35b7672f7a2	20.3	KG	2500	Interlock Lycra	f0b49011-f712-47a3-80b9-b75a877ca300	\N	\N	\N	Black 	\N
ae7b7cc6-956d-445b-bc9f-6d6f8e954b4a	700b5a80-bc0e-4798-8216-c35b7672f7a2	18.4	KG	2500	Interlock Lycra	f0b49011-f712-47a3-80b9-b75a877ca300	\N	\N	\N	Navy	\N
d74f33ef-ebae-46e5-9583-607c6806e9a5	700b5a80-bc0e-4798-8216-c35b7672f7a2	18.3	KG	2500	Interlock Lycra	f0b49011-f712-47a3-80b9-b75a877ca300	\N	\N	\N	Green	\N
05b02ef1-67e0-4b11-bdf7-5a9e0b568019	ea59d196-d4d7-465a-ac20-2598ecbf8aed	1	PCS	17647	SALE TAX INVOICE	a4d88bd2-4cc5-46b6-8a5a-7320f8676507	\N	\N	\N	\N	\N
30de4dad-6182-40d4-9582-e5092b73421a	ea59d196-d4d7-465a-ac20-2598ecbf8aed	1	PCS	1581	Block	4237b09a-1618-403a-9c21-18976904a79d	\N	\N	\N	\N	\N
0e779231-c292-42f3-a6ce-24590f9e263a	ea59d196-d4d7-465a-ac20-2598ecbf8aed	125	PCS	110	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	making	\N	\N	\N	\N
45464381-848f-4e2d-90b2-bfc34fbdac81	4fbf8c0d-6e27-4907-8467-22ab4e3cb75d	303.5	KG	680	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	12bags. Polybag 31*52	\N	\N	\N	\N
98a637db-03a9-4d3e-9b43-10cb068e6e1a	4fbf8c0d-6e27-4907-8467-22ab4e3cb75d	192.35	KG	680	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	8bags polybag. 36*56	\N	\N	\N	\N
8aaab309-482b-4558-901a-d2bacec2cf97	3e51ce13-561a-4576-a393-279132bead03	178.65	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	28-Oct	\N	\N	\N	\N
17abb238-23d5-4d30-a3dd-4320bf75250e	3e51ce13-561a-4576-a393-279132bead03	183.05	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	29-Oct	\N	\N	\N	\N
1798e2c0-0a44-41f6-8f35-dd924715b7e0	3e51ce13-561a-4576-a393-279132bead03	197.7	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	31-Oct	\N	\N	\N	\N
dcd7d23a-51ec-41a2-af0a-f8ad4cd87a7c	3e51ce13-561a-4576-a393-279132bead03	241.35	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	3-Nov	\N	\N	\N	\N
be512e8b-9b9a-4c75-84f1-31cd289d7735	a96bf594-c669-4c72-8229-2cc01fe93c6f	3630.659	KG	660	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	\N	\N	\N	\N	\N
0509ec3e-3000-404f-9802-5647047ac7c4	4b5b3e99-db1d-4431-891e-0fe2da629613	18.5	KG	2350	Interlock Lycra	f0b49011-f712-47a3-80b9-b75a877ca300	\N	\N	\N	Off White 	\N
1db49b11-29c1-458e-bd9e-9e6f640437f0	4b5b3e99-db1d-4431-891e-0fe2da629613	25.9	KG	1850	Micro Fleece	5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	\N	\N	\N	Green	\N
39a81121-3b95-4c5a-a9ee-1b23f0869e14	c554229b-4897-4b14-a40e-2e36dd234f5d	50	KG	860	PP	bc16062b-8939-428a-8872-7a6d4313be26	10×12	\N	\N	\N	\N
948ee2e7-d31a-4f2a-95f6-477a46ed6502	c554229b-4897-4b14-a40e-2e36dd234f5d	30	KG	860	PP	bc16062b-8939-428a-8872-7a6d4313be26	12×14	\N	\N	\N	\N
f9acd704-53fd-4fb1-b04c-59a5a585fbe2	c554229b-4897-4b14-a40e-2e36dd234f5d	30	KG	860	PP	bc16062b-8939-428a-8872-7a6d4313be26	12×14	\N	\N	\N	\N
8e1133ec-95d5-44bc-90e2-5e8437e4751d	53c373b2-40af-4635-85b4-6eb866d4c634	293.4	KG	650	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Print	\N	\N	\N	\N
3e521300-6842-4251-8384-737446b198ca	dc66c67a-0a4a-4cfb-8aa2-d2accecec62d	80.5	KG	750	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	3 bags  Polybag. 31*52	\N	\N	\N	\N
ef809db3-4183-4705-ab1b-23f556e9dd0a	dc66c67a-0a4a-4cfb-8aa2-d2accecec62d	444.9	KG	750	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	18 bags Polybag 31*52	\N	\N	\N	\N
e8f6cf6f-0e2d-41fa-9ad3-0239106c0a61	5c05bde0-bce5-4741-b3dc-fd654fc8e517	303.5	KG	780	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	12bags poly bag 31*52	\N	\N	\N	\N
e12e4cae-d11a-4bed-bcdc-5de26cdd0a55	5c05bde0-bce5-4741-b3dc-fd654fc8e517	192.35	KG	780	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	8 bags polybag 36*56	\N	\N	\N	\N
297008d2-7935-469d-a7ec-5e3f02e84aac	55e8fba3-8d22-4610-aa1c-372242a6147e	57.7	KG	740	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	3 bags  polybag 36*56	\N	\N	\N	\N
108a1edd-929c-4c38-a22d-91d10fc97a1d	55e8fba3-8d22-4610-aa1c-372242a6147e	334.95	KG	740	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	13bags Polybag 36*56	\N	\N	\N	\N
11fe3c30-c9f2-4b7e-971d-390ef3eb4ad5	fecafaac-c543-4ce5-802b-767bcad43afd	60	KG	860	PP	bc16062b-8939-428a-8872-7a6d4313be26	14*18	\N	\N	\N	\N
f32ad7ea-14e9-4ca1-81b0-e783bb2d0245	bf0c26c0-2124-4cb7-bae2-30f911f6b29d	563.3	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	36*60	\N	\N	\N	\N
375e9028-e93b-4610-874e-49a049e8af33	bf0c26c0-2124-4cb7-bae2-30f911f6b29d	159.29	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	Reel 26	\N	\N	\N	\N
a044ba1f-e2df-42af-aefb-8f82815b7b77	7da930a9-5be2-41cb-84d2-1c61d11ce410	1569	KG	600	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	431.65+177.5+452.15+507.7	\N	\N	\N	\N
cd02b4a6-30a6-48dd-bb96-5f9c29e01de8	dbf7fb68-21ef-4224-8638-9e61b7057b31	138.15	PCS	700	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	5 bags poly bag 31*52	\N	\N	\N	\N
45aded3e-567b-483e-8ce2-dbb388a47492	dbf7fb68-21ef-4224-8638-9e61b7057b31	409.4	KG	700	LLD Polybag	7f06a687-636e-4f8a-b4be-8fb4d4090352	16 bags polybag 31*52	\N	\N	\N	\N
\.


--
-- Data for Name: invoices; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.invoices (id, invoice_no, invoice_type, brand_key, category, party_id, invoice_date, total_amount, status, voided_at, voided_by, void_reason, created_by, created_at, supplier_invoice_no, linked_order_id, transport_charges, loading_charges, discount_amount, tax_amount, customer_po_no, narration) FROM stdin;
12f790cb-3295-41cd-b7b3-bc4c449d236f	SI-06	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-09-02	49200	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-02 16:10:23.889506+00	\N	\N	0	0	0	0	\N	\N
f2e7eca9-ca09-4c2e-be49-ae68b89ce3e1	SI-07	sale	skf_polybags	polybags	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-09-07	299559.00	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-07 12:40:04.318027+00	\N	\N	0	0	0	0	\N	\N
800635de-c64c-4384-b623-201051c0b016	SI-08	sale	skf_polytex	fabric	4b3d374d-0009-4eb5-bb4d-b91eedba0505	2026-09-07	1362295.0	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-07 21:30:52.696744+00	\N	\N	0	0	0	0	\N	\N
7a7537f6-a64d-42c9-8750-94b1073e5ba0	SI-09	sale	skf_polybags	polybags	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-09-17	983850.00	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-17 20:25:18.668004+00	\N	\N	0	0	0	0	\N	\N
e7396391-efd6-47b4-98e0-2c21e0e6b134	SI-10	sale	skf_polytex	fabric	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	2026-09-18	61000.0	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-18 07:05:08.578128+00	\N	\N	0	0	0	0	\N	\N
e8d8525c-05dc-4be9-b34f-4215739127d1	SI-11	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-09-19	31160	voided	2026-09-21 05:45:04.886335+00	3b485a4c-5dcb-4a33-885c-7a9f62427783	Incomplete	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-21 05:43:25.929323+00	\N	\N	0	0	0	0	\N	\N
2af7d047-2bf3-4ca9-a2cc-54de244fb80f	SI-12	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-09-19	49200	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-21 05:46:40.40321+00	\N	\N	0	0	0	0	\N	\N
0f3c00aa-1ed9-4cf7-b922-f4742b83352b	SI-13	sale	skf_polybags	polybags	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-09-21	359845.0	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-21 07:29:09.27207+00	\N	\N	0	0	0	0	\N	\N
68987bdb-747f-4263-b7cb-f496f4582025	SO-01	sale_order	skf_polytex	fabric	4b3d374d-0009-4eb5-bb4d-b91eedba0505	2026-08-04	1162500	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-18 21:57:52.833678+00	\N	\N	0	0	0	0	\N	\N
ea59d196-d4d7-465a-ac20-2598ecbf8aed	PI-06	purchase	skf_polybags	polybags	3df7c6fc-b219-4436-99c4-4caba186a5ae	2026-10-30	32978	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-30 19:16:45.054789+00	\N	\N	0	0	0	0	\N	\N
ce232888-9819-4d54-9640-cce5c9095487	SI-14	sale	skf_polybags	polybags	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	2026-09-15	363460.00	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-22 12:19:35.670979+00	\N	\N	0	0	0	0	\N	\N
35a918b0-1af8-4197-bfb2-15292f1e3825	SO-02	sale_order	skf_polytex	fabric	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	2026-08-23	550000	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-23 19:13:06.799928+00	\N	\N	0	0	0	0	\N	\N
beefd98a-d86c-49af-b224-a977eb0dbcc3	SO-03	sale_order	skf_polytex	fabric	3a78e9b2-8973-4c4f-822f-91cbf7b6c253	2026-08-23	1302500	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-23 19:31:45.158191+00	\N	\N	0	0	0	0	\N	\N
2af26f0a-2772-4fbf-ada3-7fd24f412095	SI-02	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-08-28	24600	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-28 05:44:42.006853+00	\N	\N	0	0	0	0	\N	\N
42d4600a-20e0-4681-907a-42e33861d4bc	SI-03	sale	skf_polybags	polybags	bb6ec8ae-b1af-4181-90b3-f13405f372a1	2026-08-31	108500	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 20:49:09.925778+00	\N	\N	0	0	0	0	\N	\N
eb802a96-5a6e-4945-9a9e-b4e136711362	SI-04	sale	skf_polybags	polybags	aed6df78-869e-4c5d-9444-431d781283cc	2026-08-31	43000	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 20:58:35.690412+00	\N	\N	0	0	0	0	\N	\N
2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	SI-05	sale	skf_polybags	polybags	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-09-02	250838.00	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-02 12:51:52.364096+00	\N	\N	0	0	0	0	\N	\N
a749df9c-ef18-4b8f-87be-68a4800f88fd	SI-15	sale	skf_polybags	polybags	6622aa8e-84f7-49e6-a885-370bf0f71839	2026-09-26	461982.00	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-26 08:56:55.899301+00	\N	\N	0	0	0	0	\N	\N
2738c25c-2776-4ac6-aee9-e950be2af492	PI-04	purchase	skf_polybags	polybags	3df7c6fc-b219-4436-99c4-4caba186a5ae	2026-09-26	5388413.40	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-26 18:03:55.0395+00	Zak	\N	0	0	0	0	\N	\N
453f14e6-1e88-4c77-aebd-dee792330555	SI-16	sale	skf_polytex	fabric	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	2026-09-28	552200.0	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-28 08:47:43.120572+00	\N	\N	0	0	0	0	\N	\N
56cdac16-2d7b-483c-ac61-8d5028a6fa30	SI-17	sale	skf_polybags	polybags	6622aa8e-84f7-49e6-a885-370bf0f71839	2026-10-02	46546.0	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-02 12:26:26.183905+00	\N	\N	0	0	0	0	\N	\N
700fe1c6-a583-447a-8d65-26aed64242b4	SI-18	sale	skf_polybags	polybags	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	2026-08-21	181390.00	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-03 09:33:05.017507+00	\N	\N	0	0	0	0	\N	\N
585413ae-363f-461b-b1fe-7a67eb724cfd	SI-19	sale	skf_polybags	polybags	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-10-05	1052370.00	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-05 11:18:49.186493+00	\N	\N	0	0	0	0	\N	\N
f7dd082e-f271-4b1e-a07a-e59e601c721f	SI-20	sale	skf_polytex	fabric	8275f744-f561-4852-b850-203de549895c	2026-10-06	350000	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-06 08:23:00.955453+00	\N	\N	0	0	0	0	\N	\N
dc0487f4-a0f1-4ed3-9409-638ce3dc660d	SI-21	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-10-08	76500	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-11 22:39:31.870831+00	\N	\N	0	0	0	0	\N	\N
89e4be8e-07a0-4c6f-b6fb-63c3c08111d9	SI-22	sale	skf_polybags	polybags	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-10-12	332195.0	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-12 19:00:38.935085+00	\N	\N	0	0	0	0	\N	\N
19aa0891-41b1-486f-a91a-9905a9fe4377	SI-23	sale	skf_polybags	polybags	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	2026-10-14	69735.0	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-14 11:42:47.976772+00	\N	\N	0	0	0	0	\N	\N
f5b7e06f-e420-485c-9e70-d931f4ad369b	SI-24	sale	skf_polybags	polybags	ff67951f-a22a-4487-ad34-fae532eb358d	2026-10-16	215200	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-16 21:26:13.157481+00	\N	\N	0	0	0	0	\N	\N
5317b669-4397-49db-9601-fc8659b39ded	SI-25	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-10-19	129000	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-22 06:32:27.677955+00	\N	\N	0	0	0	0	\N	\N
1719e371-7967-4e87-8f44-e0a676f45f38	SI-26	sale	skf_polybags	polybags	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-10-19	1333896.00	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-23 08:12:19.283916+00	\N	\N	0	0	0	0	\N	\N
48dcc972-f4be-432f-8584-60cbe7fb6637	SI-27	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-10-28	48750	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-28 06:46:44.280907+00	\N	\N	0	0	0	0	\N	\N
f5816ef7-4104-4882-b6a2-1910a197cd63	SI-28	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-10-28	48750	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-28 06:47:17.352995+00	\N	\N	0	0	0	0	\N	\N
700b5a80-bc0e-4798-8216-c35b7672f7a2	SI-29	sale	skf_polytex	fabric	8275f744-f561-4852-b850-203de549895c	2026-10-30	208900.0	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-30 11:46:39.154345+00	\N	\N	0	0	0	0	\N	\N
4fbf8c0d-6e27-4907-8467-22ab4e3cb75d	SI-30	sale	skf_polybags	polybags	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-11-01	337178.00	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-01 16:58:09.996181+00	\N	\N	0	0	0	0	\N	\N
3e51ce13-561a-4576-a393-279132bead03	SI-31	sale	skf_polybags	polybags	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-10-31	480450.00	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-11-04 04:55:21.477407+00	\N	\N	0	0	0	0	\N	\N
a96bf594-c669-4c72-8229-2cc01fe93c6f	SI-32	sale	skf_polybags	polybags	635db2c3-1801-44a6-822a-cf1dbc116223	2026-10-31	2396234.940	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-08 21:43:15.695751+00	\N	\N	0	0	0	0	\N	\N
4b5b3e99-db1d-4431-891e-0fe2da629613	SI-33	sale	skf_polytex	fabric	8275f744-f561-4852-b850-203de549895c	2026-11-12	91390.0	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-11-12 11:04:19.584974+00	\N	\N	0	0	0	0	\N	\N
c554229b-4897-4b14-a40e-2e36dd234f5d	SI-34	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-11-16	94600	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-11-17 17:12:53.788614+00	\N	\N	0	0	0	0	\N	\N
53c373b2-40af-4635-85b4-6eb866d4c634	SI-35	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-11-18	190710.0	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-11-19 19:34:37.098408+00	\N	\N	0	0	0	0	\N	\N
dc66c67a-0a4a-4cfb-8aa2-d2accecec62d	SI-36	sale	skf_polybags	polybags	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-11-25	394050.0	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-25 07:53:25.679663+00	\N	\N	0	0	0	0	\N	\N
5c05bde0-bce5-4741-b3dc-fd654fc8e517	SI-37	sale	skf_polybags	polybags	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-11-01	386763.00	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-25 08:02:59.028488+00	\N	\N	0	0	0	0	\N	\N
55e8fba3-8d22-4610-aa1c-372242a6147e	SI-38	sale	skf_polybags	polybags	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-12-07	290561.00	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-12-07 08:09:58.344252+00	\N	\N	0	0	0	0	\N	\N
fecafaac-c543-4ce5-802b-767bcad43afd	SI-40	sale	skf_polybags	polybags	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	2026-12-07	51600	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-12-07 12:13:21.078502+00	\N	\N	0	0	0	0	\N	\N
bf0c26c0-2124-4cb7-bae2-30f911f6b29d	SI-41	sale	skf_polybags	polybags	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-12-07	433554.00	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-12-07 12:17:04.07849+00	\N	\N	0	0	0	0	\N	\N
7da930a9-5be2-41cb-84d2-1c61d11ce410	SI-42	sale	skf_polybags	polybags	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-12-19	941400	posted	\N	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-12-19 09:58:21.849941+00	\N	\N	0	0	0	0	\N	\N
dbf7fb68-21ef-4224-8638-9e61b7057b31	SI-43	sale	skf_polybags	polybags	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-12-23	383285.00	posted	\N	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-12-23 09:32:07.540853+00	\N	\N	0	0	0	0	\N	\N
\.


--
-- Data for Name: items; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.items (id, name, category, default_unit, last_purchase_rate, last_sale_rate, active, created_by, created_at, manual_stock_value, fabric_group, composition, item_type) FROM stdin;
681b4a6b-f63f-4eb6-8557-1a8b23878829	EVA Bag	polybags	PCS	\N	\N	t	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N	product
ca075ed1-3d8d-4a42-b685-2dcfd1533751	HD Polybag	polybags	PCS	\N	\N	t	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N	product
edcd1631-dd8f-4a56-8356-3487a4293950	BOPP	polybags	PCS	\N	\N	t	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N	product
a4d88bd2-4cc5-46b6-8a5a-7320f8676507	SALE TAX INVOICE	polybags	PCS	17647	\N	t	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-30 18:06:02.115541+00	\N	\N	\N	product
964f8d13-6368-4a80-9baf-5a113707aa96	Lycra Jersey	fabric	KG	\N	2500	t	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-06 08:18:08.150924+00	\N	in_house	\N	product
4237b09a-1618-403a-9c21-18976904a79d	Block	polybags	PCS	1581	\N	t	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-11 18:47:32.639362+00	\N	\N	\N	product
9183c9b2-6fd5-4057-a8aa-b5e264312127	Eva bag	polybags	PCS	\N	47	t	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 20:57:05.6573+00	\N	\N	\N	product
f0b49011-f712-47a3-80b9-b75a877ca300	Interlock Lycra	fabric	KG	\N	2350	t	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-30 11:45:36.770024+00	\N	in_house	\N	product
5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	Micro Fleece	fabric	KG	\N	1850	t	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-06 08:21:12.118716+00	\N	in_house	\N	product
495d1db9-95b6-4be4-9268-226a56554d7a	Flyers	polybags	PCS	\N	65	t	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 20:43:52.717355+00	\N	\N	\N	product
f2fd52a8-be5e-469d-970a-4e53f9925494	Screens	polybags	PCS	\N	1000	t	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 20:46:21.56345+00	\N	\N	\N	product
bc16062b-8939-428a-8872-7a6d4313be26	PP	polybags	PCS	\N	860	t	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N	product
8a11c81c-6a26-4195-bad5-80128627036c	Tape	polybags	KG	130	\N	t	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-09-26 17:58:01.0511+00	\N	\N	\N	product
89acf469-10bd-48f9-bcd1-24497e4cf3b3	Scuba Fabric	fabric	KG	\N	1550	t	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-18 21:37:25.397985+00	\N	in_house	88-92% Polyester 8-12% Spandex 	product
9307a034-5509-4f0c-9674-d948f7cd7ece	Fabric	fabric	KG	\N	2500	t	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N	product
d29e3283-803e-4355-9a53-2c7f5cf56cbc	Cationic Lycra Jersey	fabric	KG	\N	2000	t	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-23 19:12:07.929506+00	\N	in_house	88-92% Polyester  8-12% Spandex 	product
7f06a687-636e-4f8a-b4be-8fb4d4090352	LLD Polybag	polybags	PCS	110	700	t	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N	product
\.


--
-- Data for Name: journal_voucher_lines; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.journal_voucher_lines (id, voucher_id, account_id, party_id, debit, credit, line_narration) FROM stdin;
\.


--
-- Data for Name: journal_vouchers; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.journal_vouchers (id, voucher_no, voucher_date, narration, total_amount, status, voided_at, voided_by, void_reason, created_by, created_at) FROM stdin;
\.


--
-- Data for Name: ledger_entries; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.ledger_entries (id, entry_date, account_id, party_id, debit, credit, reference_type, reference_id, created_at, narration, doc_no) FROM stdin;
d92a88d3-e57f-4b3f-8f59-3050cfd2c516	2026-08-15	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	1630596	0	opening_balance	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-08-17 21:32:32.707225+00	Opening balance	\N
c7ed4c76-6af4-4155-8c3d-ac31f02d7f0b	2026-08-15	a0a21a09-6446-4de1-adfe-3a8ff21ed57b	6622aa8e-84f7-49e6-a885-370bf0f71839	1252048	0	opening_balance	6622aa8e-84f7-49e6-a885-370bf0f71839	2026-08-17 21:32:32.707225+00	Opening balance	\N
338b27fe-0ca1-4a0b-afbc-30ee93c76f99	2026-08-15	15d11f17-44ee-4a3b-9ace-7fd690a91023	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	1375684	0	opening_balance	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	2026-08-17 21:32:32.707225+00	Opening balance	\N
ef17c0da-7b9e-4477-b63b-bd28f768bbac	2026-08-15	85f9697c-6bc7-466e-bc6e-bd62edab7b56	8ab0c533-557a-4eb2-ad83-66cbb309582d	916842	0	opening_balance	8ab0c533-557a-4eb2-ad83-66cbb309582d	2026-08-17 21:32:32.707225+00	Opening balance	\N
1d202da3-0a3f-4944-b2fe-6825e60862d1	2026-08-15	e0069fdb-38ed-4475-b4e7-a51af40322ee	cb109f23-d502-485d-992a-a41ed5da24b9	980837	0	opening_balance	cb109f23-d502-485d-992a-a41ed5da24b9	2026-08-17 21:32:32.707225+00	Opening balance	\N
ad336e67-59c9-4f7c-92ad-dc5ede498e3b	2026-08-15	460aa95d-1519-4435-b641-3e76f6e0016e	ff67951f-a22a-4487-ad34-fae532eb358d	138999	0	opening_balance	ff67951f-a22a-4487-ad34-fae532eb358d	2026-08-17 21:32:32.707225+00	Opening balance	\N
43bdc3e0-f91d-4db1-a5db-c88bd52a8ca5	2026-08-15	9682f10e-5b8d-46d2-99d0-98d8010a7f8d	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	0	810911	opening_balance	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	2026-08-17 21:32:32.707225+00	Opening balance	\N
096ac7b5-f5e7-479f-80fd-e5295eb2b389	2026-08-15	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	5127640	opening_balance	3df7c6fc-b219-4436-99c4-4caba186a5ae	2026-08-17 21:32:32.707225+00	Opening balance	\N
0b7d2deb-8983-42a1-98b5-056ee3a04e98	2026-08-15	425dc932-ca69-4c03-97fa-b08750e4851a	0fea589d-e163-49b4-9fa6-cdc95867c38b	17900	0	opening_balance	0fea589d-e163-49b4-9fa6-cdc95867c38b	2026-08-17 21:32:32.707225+00	Opening balance	\N
5e613974-3682-4ca7-b9c1-99f5d99288c9	2026-08-15	e6a42291-8735-4930-ac69-9669207641a0	295c6b52-b21d-4a69-898b-6f0ada645c69	151749	0	opening_balance	295c6b52-b21d-4a69-898b-6f0ada645c69	2026-08-17 21:32:32.707225+00	Opening balance	\N
e7758d8f-d645-48c4-b521-62d2db78d2ae	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	1630596	opening_balance	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	2026-08-17 21:32:32.707225+00	Opening balance	\N
6d7f5661-2398-4ddb-a7c4-9d2d2772afbb	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	6622aa8e-84f7-49e6-a885-370bf0f71839	0	1252048	opening_balance	6622aa8e-84f7-49e6-a885-370bf0f71839	2026-08-17 21:32:32.707225+00	Opening balance	\N
7551ff41-ce6a-4ea2-9640-20f166d21408	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	0	1375684	opening_balance	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	2026-08-17 21:32:32.707225+00	Opening balance	\N
c4eed301-94e8-4276-a66c-f2a0ceddbe15	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	8ab0c533-557a-4eb2-ad83-66cbb309582d	0	916842	opening_balance	8ab0c533-557a-4eb2-ad83-66cbb309582d	2026-08-17 21:32:32.707225+00	Opening balance	\N
c7511b37-f555-46bf-b88e-f59df0b52489	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	cb109f23-d502-485d-992a-a41ed5da24b9	0	980837	opening_balance	cb109f23-d502-485d-992a-a41ed5da24b9	2026-08-17 21:32:32.707225+00	Opening balance	\N
3cfde82b-3417-4dc5-a4ee-5374f10e99a6	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	ff67951f-a22a-4487-ad34-fae532eb358d	0	138999	opening_balance	ff67951f-a22a-4487-ad34-fae532eb358d	2026-08-17 21:32:32.707225+00	Opening balance	\N
089d3859-c1bb-4ad2-a281-4cafe2013e10	2026-08-15	4d83866f-efb8-43d0-954a-b424f2711003	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	810911	0	opening_balance	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	2026-08-17 21:32:32.707225+00	Opening balance	\N
69ea5728-3847-4b2c-9f68-52d7cf79985b	2026-08-15	4d83866f-efb8-43d0-954a-b424f2711003	3df7c6fc-b219-4436-99c4-4caba186a5ae	5127640	0	opening_balance	3df7c6fc-b219-4436-99c4-4caba186a5ae	2026-08-17 21:32:32.707225+00	Opening balance	\N
a957ded9-7540-4cb2-8c1f-9cc4237f8142	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	0fea589d-e163-49b4-9fa6-cdc95867c38b	0	17900	opening_balance	0fea589d-e163-49b4-9fa6-cdc95867c38b	2026-08-17 21:32:32.707225+00	Opening balance	\N
42843e9d-2a42-4a92-aa3c-4afd4283b8af	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	295c6b52-b21d-4a69-898b-6f0ada645c69	0	151749	opening_balance	295c6b52-b21d-4a69-898b-6f0ada645c69	2026-08-17 21:32:32.707225+00	Opening balance	\N
a5a99208-ce24-45e0-b607-2698a40e2a70	2026-08-15	f45cdab6-64d0-47e8-b800-6de1b9921c90	\N	600000	0	opening_balance	f45cdab6-64d0-47e8-b800-6de1b9921c90	2026-08-17 21:32:32.707225+00	Opening balance	\N
d51da710-8495-4fdc-ad9c-b275426f7714	2026-08-15	d5cbfa4c-bc77-4560-8995-b2f8928aff38	\N	0	600000	opening_balance	f45cdab6-64d0-47e8-b800-6de1b9921c90	2026-08-17 21:32:32.707225+00	Opening balance — Loans Receivable	\N
9e675e69-3ade-4edb-aaa7-68dc17806215	2026-08-15	f8c3d4ac-ec1f-4c5f-9007-e829c6bf7ab5	\N	0	400000	opening_balance	f8c3d4ac-ec1f-4c5f-9007-e829c6bf7ab5	2026-08-17 21:32:32.707225+00	Opening balance	\N
f26468fd-66b0-4496-8941-ce81fd7ce0b8	2026-08-15	d5cbfa4c-bc77-4560-8995-b2f8928aff38	\N	400000	0	opening_balance	f8c3d4ac-ec1f-4c5f-9007-e829c6bf7ab5	2026-08-17 21:32:32.707225+00	Opening balance — Loans Payables	\N
550fcd97-cb48-4cc5-b95e-54b65db02901	2026-08-15	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	100000	0	opening_balance	46ff676e-30cb-49e1-901b-f714a0c05ed1	2026-08-17 21:32:32.707225+00	Opening balance	\N
f705e035-c4bd-4966-93a8-17914f2ceaf5	2026-08-15	d5cbfa4c-bc77-4560-8995-b2f8928aff38	\N	0	100000	opening_balance	46ff676e-30cb-49e1-901b-f714a0c05ed1	2026-08-17 21:32:32.707225+00	Opening balance — Cash in Hand	\N
bbf0cd6e-d56c-4ea9-be3c-23c53adeda79	2026-08-15	d2a9abd2-6f4b-4eeb-85e5-77eb64b3a894	4b3d374d-0009-4eb5-bb4d-b91eedba0505	0	581250	opening_balance	4b3d374d-0009-4eb5-bb4d-b91eedba0505	2026-08-17 21:36:50.502286+00	Advance — Opening balance	\N
411fca87-50ba-4e58-b912-320c9736dec8	2026-08-15	711995c7-e7c2-456b-a80b-85485676ff2d	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	0	275000	opening_balance	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	2026-08-17 21:36:50.502286+00	Advance — Opening balance	\N
b080e9b3-3473-4dba-998c-d2aa9aa8fa2a	2026-08-15	a5a3e8ce-c000-4e8a-8b0b-bec262abbe32	7c8ce4e5-42ba-4465-83ef-fa4a208fb5a8	712824	0	opening_balance	7c8ce4e5-42ba-4465-83ef-fa4a208fb5a8	2026-08-17 21:36:50.502286+00	Opening balance	\N
52654000-4ebf-4c82-84d5-38d6facde3bc	2026-08-15	b2e3af17-88bf-4aa9-95ed-d58b6d8cb7f9	6765a6ef-fc2b-4543-a143-4795901bb6ee	61000	0	opening_balance	6765a6ef-fc2b-4543-a143-4795901bb6ee	2026-08-17 21:36:50.502286+00	Opening balance	\N
c90d1d4f-364c-4f75-9985-0d38a6052d7f	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	7c8ce4e5-42ba-4465-83ef-fa4a208fb5a8	0	712824	opening_balance	7c8ce4e5-42ba-4465-83ef-fa4a208fb5a8	2026-08-17 21:36:50.502286+00	Opening balance	\N
b21a2ee6-e584-4e52-b98b-4812df1598c9	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	6765a6ef-fc2b-4543-a143-4795901bb6ee	0	61000	opening_balance	6765a6ef-fc2b-4543-a143-4795901bb6ee	2026-08-17 21:36:50.502286+00	Opening balance	\N
2a71f524-3b20-465a-8fe3-251b41d175ce	2026-08-15	4e15577b-2ac6-486d-ab03-9a1a438a21b2	\N	290000	0	opening_balance	4e15577b-2ac6-486d-ab03-9a1a438a21b2	2026-08-17 21:42:01.509215+00	Opening balance	\N
8c18f3ae-fe97-46c5-83b2-d807248c4333	2026-08-15	d5cbfa4c-bc77-4560-8995-b2f8928aff38	\N	0	290000	opening_balance	4e15577b-2ac6-486d-ab03-9a1a438a21b2	2026-08-17 21:42:01.509215+00	Opening balance — Committee Receivable	\N
c5822c80-0707-4995-8897-03b944f22aab	2026-08-15	546958e7-c3e6-415a-ba96-04534550a760	4118c128-41c0-40fa-9c46-35fbc42d230f	514968	0	opening_balance	4118c128-41c0-40fa-9c46-35fbc42d230f	2026-08-17 21:44:51.107649+00	Opening balance	\N
6eaf8cc5-5f0e-49a2-982d-063d048fd2bf	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	4118c128-41c0-40fa-9c46-35fbc42d230f	0	514968	opening_balance	4118c128-41c0-40fa-9c46-35fbc42d230f	2026-08-17 21:44:51.107649+00	Opening balance	\N
c781a7e3-a375-47f2-b60d-b5e437823cb0	2026-08-15	ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	635db2c3-1801-44a6-822a-cf1dbc116223	2762574	0	opening_balance	635db2c3-1801-44a6-822a-cf1dbc116223	2026-08-17 21:48:22.363723+00	Opening balance	\N
677be3b0-7b9e-496d-813a-d463a6582e90	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	635db2c3-1801-44a6-822a-cf1dbc116223	0	2762574	opening_balance	635db2c3-1801-44a6-822a-cf1dbc116223	2026-08-17 21:48:22.363723+00	Opening balance	\N
9ccaf33b-8da3-43b8-8e22-0f4db8c59759	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	4b3d374d-0009-4eb5-bb4d-b91eedba0505	581250	0	opening_balance	4b3d374d-0009-4eb5-bb4d-b91eedba0505	2026-08-17 21:36:50.502286+00	Advance — Opening balance	\N
e486c136-6a4e-40d2-aad5-21dde1f76ea0	2026-08-15	6005ba1e-cd53-4805-9502-6a48a899f6eb	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	275000	0	opening_balance	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	2026-08-17 21:36:50.502286+00	Advance — Opening balance	\N
ce599981-547d-481a-ae65-27387e486361	2026-08-19	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	4000	0	payment	0606e531-b3a8-42ea-9dd8-b1095f273dc3	2026-08-19 18:20:49.793524+00	Evabag advance 	CRV-02
319ea285-80ce-4e2e-9590-5d6f2c735f57	2026-08-19	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	4000	payment	0606e531-b3a8-42ea-9dd8-b1095f273dc3	2026-08-19 18:20:49.793524+00	Evabag advance 	CRV-02
a64ed034-b258-4e2c-a04b-49910fb41937	2026-08-20	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	12250	0	payment	6cf08db6-0e54-4614-b7ba-4bcd96818ee6	2026-08-20 11:43:57.640587+00	Eva bag	CRV-04
cdaeb243-b988-43b1-af95-a99a899f2220	2026-08-20	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	12250	payment	6cf08db6-0e54-4614-b7ba-4bcd96818ee6	2026-08-20 11:43:57.640587+00	Eva bag	CRV-04
e5a93c11-6a09-4267-9f09-d268a0a9b109	2026-08-21	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	255681	0	payment	367a2ab9-a2ef-4f13-8c7d-a4003dc8edcf	2026-08-21 10:18:03.994197+00	Bhutta chq + 90k cash	CPV-01
21b9fa13-3a0b-47a4-b4d9-4c0907c3a086	2026-08-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	255681	payment	367a2ab9-a2ef-4f13-8c7d-a4003dc8edcf	2026-08-21 10:18:03.994197+00	Bhutta chq + 90k cash	CPV-01
773ee716-97eb-43ae-98b9-727fcd0acc71	2026-08-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	165681	0	payment	77b8ac02-2b2b-4e92-86b3-77b3af98e9da	2026-08-21 10:18:53.336604+00	Chq 	CRV-06
63a75e1f-5c49-4726-9963-a446e2ddf8ac	2026-08-21	15d11f17-44ee-4a3b-9ace-7fd690a91023	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	0	165681	payment	77b8ac02-2b2b-4e92-86b3-77b3af98e9da	2026-08-21 10:18:53.336604+00	Chq 	CRV-06
9180afa2-b4d7-42d8-bfc9-34bd9a472bca	2026-08-21	18a17032-5d3c-4f45-8731-7959254e37b0	\N	5000	0	payment	9a170f71-615a-4bb4-82f2-057752bdf758	2026-08-21 11:15:45.586701+00	Petrol + tyr	CPV-02
2a90e803-426e-4edf-805c-8a381ec49b3a	2026-08-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	5000	payment	9a170f71-615a-4bb4-82f2-057752bdf758	2026-08-21 11:15:45.586701+00	Petrol + tyr	CPV-02
b047d52e-1b91-42aa-ba13-b81f44e2a7a0	2026-08-21	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	20000	0	payment	7fffa7ce-1ead-4480-aa9c-2cb61d65efcd	2026-08-21 11:16:17.512366+00	\N	CPV-03
5e59a508-bcc9-4af2-b3db-e735b4c57f9e	2026-08-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	20000	payment	7fffa7ce-1ead-4480-aa9c-2cb61d65efcd	2026-08-21 11:16:17.512366+00	\N	CPV-03
e320b98f-7bbc-41a6-9d29-c4c750b2e5be	2026-08-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	20000	0	payment	59b07a3a-e38c-4e88-b475-05605d443c35	2026-08-21 12:43:16.56232+00	Advance for flyers	CRV-07
8e6429f5-d59d-41ff-921e-5e2a098784a6	2026-08-21	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	20000	payment	59b07a3a-e38c-4e88-b475-05605d443c35	2026-08-21 12:43:16.56232+00	Advance for flyers	CRV-07
dd55fdbf-39c4-4060-9217-47a5b8d0f29b	2026-08-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	295c6b52-b21d-4a69-898b-6f0ada645c69	151750	0	payment	02bd5fdf-9626-458b-ad13-e315a7b4598b	2026-08-21 12:44:40.829775+00	\N	CRV-08
b4dcf4ab-e130-4603-a1fd-f979a91a4b5b	2026-08-21	e6a42291-8735-4930-ac69-9669207641a0	295c6b52-b21d-4a69-898b-6f0ada645c69	0	151750	payment	02bd5fdf-9626-458b-ad13-e315a7b4598b	2026-08-21 12:44:40.829775+00	\N	CRV-08
8e1cea97-9e42-4a7c-adeb-642eac4974a6	2026-08-21	18a17032-5d3c-4f45-8731-7959254e37b0	\N	1280	0	payment	4d7690cc-cfeb-489d-a897-27e8e8bd520b	2026-08-21 12:45:27.533876+00	Leopard	CPV-04
3c53e239-b360-487c-b0ee-a27b4694b512	2026-08-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	1280	payment	4d7690cc-cfeb-489d-a897-27e8e8bd520b	2026-08-21 12:45:27.533876+00	Leopard	CPV-04
9eef3e8f-c462-466c-bdee-d29ef11d1ae7	2026-08-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	635db2c3-1801-44a6-822a-cf1dbc116223	425000	0	payment	88ae0e3d-3e33-4180-ad67-8f2c81672c9d	2026-08-21 13:47:35.741303+00	2 chqs from azlan	CRV-09
61f9eae5-8ccf-4c7b-bbfa-15114bc9365f	2026-08-21	ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	635db2c3-1801-44a6-822a-cf1dbc116223	0	425000	payment	88ae0e3d-3e33-4180-ad67-8f2c81672c9d	2026-08-21 13:47:35.741303+00	2 chqs from azlan	CRV-09
ae9765d7-f636-4c12-b349-3da6ca72b2db	2026-08-22	46ff676e-30cb-49e1-901b-f714a0c05ed1	0fea589d-e163-49b4-9fa6-cdc95867c38b	16000	0	payment	fc257527-03a9-42ff-a045-88188b4c703f	2026-08-22 15:13:35.4218+00	Cash	CRV-10
af2cb769-459d-4be3-842c-dd947874b69b	2026-08-22	425dc932-ca69-4c03-97fa-b08750e4851a	0fea589d-e163-49b4-9fa6-cdc95867c38b	0	16000	payment	fc257527-03a9-42ff-a045-88188b4c703f	2026-08-22 15:13:35.4218+00	Cash	CRV-10
095845dc-cc76-4ce0-afd4-e04bebfa719c	2026-08-22	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	76400	0	payment	736fbd8b-5893-470c-b0ab-b68a78f2c4ab	2026-08-22 15:15:18.865864+00	Eva bag custmr	CRV-11
76cd5701-5c85-4d04-9d27-9de7723fd55c	2026-08-22	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	76400	payment	736fbd8b-5893-470c-b0ab-b68a78f2c4ab	2026-08-22 15:15:18.865864+00	Eva bag custmr	CRV-11
c966660b-8d5d-4987-b9db-ae682a3d959b	2026-08-22	e5de6500-c628-4add-a1ab-a659937feea2	c424aef7-e930-4e20-bdb2-cd0d4322ef22	80000	0	payment	696d3a1e-6082-4bc9-8210-bc9839ee0fc3	2026-08-22 15:32:43.4005+00	\N	CPV-05
a9d0a52a-f434-4dfc-b84b-0560088535d7	2026-08-22	46ff676e-30cb-49e1-901b-f714a0c05ed1	c424aef7-e930-4e20-bdb2-cd0d4322ef22	0	80000	payment	696d3a1e-6082-4bc9-8210-bc9839ee0fc3	2026-08-22 15:32:43.4005+00	\N	CPV-05
521de0f3-243a-4cea-813f-6172d7c9d903	2026-08-24	9682f10e-5b8d-46d2-99d0-98d8010a7f8d	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	300000	0	payment	86ca34ad-d552-42ed-b605-fae17c0a40e5	2026-08-24 11:30:33.411006+00	\N	CPV-06
634c8f64-87d6-43ed-a68c-badf54ce7992	2026-08-24	46ff676e-30cb-49e1-901b-f714a0c05ed1	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	0	300000	payment	86ca34ad-d552-42ed-b605-fae17c0a40e5	2026-08-24 11:30:33.411006+00	\N	CPV-06
25ccf4ca-bebb-4565-9c95-4c6b4a6b5ee0	2026-08-24	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	5000	0	payment	45868ffa-3862-4930-8b90-da80f0fd30d3	2026-08-24 11:31:04.828557+00	Pakages 	CPV-07
f46606c9-41fc-4084-9d6a-df620e0cca1f	2026-08-24	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	5000	payment	45868ffa-3862-4930-8b90-da80f0fd30d3	2026-08-24 11:31:04.828557+00	Pakages 	CPV-07
c73dbe44-df8d-4eac-bfeb-d05fb394b9a5	2026-08-24	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	601750	0	payment	0949fa0d-b2af-46bf-af10-f5063cf3342b	2026-08-24 11:32:24.813435+00	3 chqs	CPV-08
b6656d61-0f8b-440d-b2c2-d1de973c3609	2026-08-24	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	601750	payment	0949fa0d-b2af-46bf-af10-f5063cf3342b	2026-08-24 11:32:24.813435+00	3 chqs	CPV-08
457357f8-e55f-40ea-a512-a35860fe635a	2026-08-24	18a17032-5d3c-4f45-8731-7959254e37b0	\N	3000	0	payment	39748b0f-1659-4d41-b7df-013d0c6f6b0e	2026-08-24 21:57:13.709252+00	Saad	CPV-09
4a3b9d33-5772-4688-a9c8-d0f42f4a8519	2026-08-24	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	3000	payment	39748b0f-1659-4d41-b7df-013d0c6f6b0e	2026-08-24 21:57:13.709252+00	Saad	CPV-09
9b166d74-7a3b-46bb-83ca-8b516162cad8	2026-08-24	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	1000	0	payment	d1bd5898-71c6-4e13-a705-4fb22cd1c881	2026-08-24 21:57:29.308047+00	Hospital 	CPV-10
e2c63484-f471-40c1-bf14-07c0a464b172	2026-08-24	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	1000	payment	d1bd5898-71c6-4e13-a705-4fb22cd1c881	2026-08-24 21:57:29.308047+00	Hospital 	CPV-10
70b88aa8-bb2b-4782-82bb-a8f06921d57d	2026-08-24	46ff676e-30cb-49e1-901b-f714a0c05ed1	635db2c3-1801-44a6-822a-cf1dbc116223	450000	0	payment	b526462e-255f-486e-b328-84393c70023e	2026-08-24 21:57:55.935485+00	2 chq	CRV-12
59629f37-a3a4-4617-9145-3733588aab7a	2026-08-24	ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	635db2c3-1801-44a6-822a-cf1dbc116223	0	450000	payment	b526462e-255f-486e-b328-84393c70023e	2026-08-24 21:57:55.935485+00	2 chq	CRV-12
00008a67-4fae-4ccc-ab16-54a731079dad	2026-08-26	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	4000	0	payment	8f295cd1-b046-4b33-8052-01a425c41caf	2026-08-26 22:10:20.325229+00	Kfc	CPV-11
df188ad0-956a-43fb-923b-244198f9a5f0	2026-08-26	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	4000	payment	8f295cd1-b046-4b33-8052-01a425c41caf	2026-08-26 22:10:20.325229+00	Kfc	CPV-11
f0480b39-ee78-4044-b663-4d507db236f6	2026-08-28	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	24600	0	invoice	2af26f0a-2772-4fbf-ada3-7fd24f412095	2026-08-28 05:44:42.006853+00	10×14	SI-02
51f1facb-442e-4675-b579-e36c8df60fab	2026-08-28	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	1868978	0	opening_balance	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-08-28 07:27:07.207871+00	Opening balance	\N
1d6564c0-a820-4351-9318-c1f5f19c1e70	2026-08-28	6005ba1e-cd53-4805-9502-6a48a899f6eb	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	1868978	opening_balance	15f0a516-f34b-41ce-80df-e21cc0554b9a	2026-08-28 07:27:07.207871+00	Opening balance	\N
39961208-e330-408c-9c6e-bb5f4a71244d	2026-08-28	46ff676e-30cb-49e1-901b-f714a0c05ed1	635db2c3-1801-44a6-822a-cf1dbc116223	128000	0	payment	ddf5f5f8-92b5-4acb-89bc-b3880d0d44a5	2026-08-28 11:52:44.909682+00	Chq	CRV-13
3747695c-e445-41a1-a114-aa80898b4f99	2026-08-28	ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	635db2c3-1801-44a6-822a-cf1dbc116223	0	128000	payment	ddf5f5f8-92b5-4acb-89bc-b3880d0d44a5	2026-08-28 11:52:44.909682+00	Chq	CRV-13
1de3e186-0197-4af0-bc16-4de6ca243d23	2026-08-28	9682f10e-5b8d-46d2-99d0-98d8010a7f8d	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	100000	0	payment	47018382-4c0d-4cb0-883a-9cded84fbbe5	2026-08-28 11:53:01.469242+00	Cash	CPV-12
9e573584-1c0f-4ff1-bfa2-8ecb6c3ddc3d	2026-08-28	46ff676e-30cb-49e1-901b-f714a0c05ed1	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	0	100000	payment	47018382-4c0d-4cb0-883a-9cded84fbbe5	2026-08-28 11:53:01.469242+00	Cash	CPV-12
dcf52745-7b94-4e52-b8a9-6cb33be9b8f6	2026-08-29	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	5890	0	payment	a6bf24af-4103-413b-ae67-b54994c30498	2026-08-29 09:11:14.328282+00	\N	CRV-14
edb5de58-dafd-4c5e-b739-ecd34b0ff28e	2026-08-29	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	5890	payment	a6bf24af-4103-413b-ae67-b54994c30498	2026-08-29 09:11:14.328282+00	\N	CRV-14
818141de-af63-4f0a-9234-a8dfda85ac21	2026-08-31	50e275b8-01bb-44a7-9443-8cedb5646dd7	bb6ec8ae-b1af-4181-90b3-f13405f372a1	108500	0	invoice	42d4600a-20e0-4681-907a-42e33861d4bc	2026-08-31 20:49:09.925778+00	\N	SI-03
ce83c9d5-5934-43ab-b308-6046375ae1ea	2026-08-31	28883430-1e5f-40ab-bf42-f340c229370a	aed6df78-869e-4c5d-9444-431d781283cc	43000	0	invoice	eb802a96-5a6e-4945-9a9e-b4e136711362	2026-08-31 20:58:35.690412+00	\N	SI-04
ab45fad3-1915-475b-999f-19bf2d64fb3a	2026-08-31	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	3500	0	payment	db3ed82e-b2ef-431e-8415-e5a0a8511017	2026-08-31 22:20:01.386174+00	Petrol 	CPV-13
73043819-93fc-4a1b-917c-2c2498e4270d	2026-08-31	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	3500	payment	db3ed82e-b2ef-431e-8415-e5a0a8511017	2026-08-31 22:20:01.386174+00	Petrol 	CPV-13
f2187949-bc5f-4467-813f-68eddd4de880	2026-08-31	5fac2769-57db-4f6a-b240-d3dd906158be	3111713c-9180-42c5-bb7b-17bd672fdd2a	35322	0	payment	c50e98d7-7afc-4224-8e14-339951851397	2026-08-31 22:21:28.502549+00	\N	CPV-14
6ed80123-2531-4afe-b6cb-2d9adb64bce9	2026-08-31	46ff676e-30cb-49e1-901b-f714a0c05ed1	3111713c-9180-42c5-bb7b-17bd672fdd2a	0	35322	payment	c50e98d7-7afc-4224-8e14-339951851397	2026-08-31 22:21:28.502549+00	\N	CPV-14
cb367e58-631e-4f8b-bc60-74c0f5266d99	2026-08-31	04c19961-b817-440f-a92f-492ea308ea29	\N	6000	0	payment	44a14eeb-53d7-47ab-8957-e5069caea1f4	2026-08-31 22:21:50.564117+00	Token	CPV-15
b5ce9bc1-f6e9-435a-81ee-111f301dde5d	2026-08-31	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	6000	payment	44a14eeb-53d7-47ab-8957-e5069caea1f4	2026-08-31 22:21:50.564117+00	Token	CPV-15
e8d54033-1967-4b3b-973c-986992affe3e	2026-08-31	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	5000	0	payment	81ef3436-7625-415c-810c-ea8e43f7114c	2026-08-31 22:22:30.800112+00	\N	CPV-16
c5e3341e-040d-4569-b41f-8113cc87263b	2026-08-31	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	5000	payment	81ef3436-7625-415c-810c-ea8e43f7114c	2026-08-31 22:22:30.800112+00	\N	CPV-16
1bea018c-6ab2-456d-9863-5436675a33d2	2026-08-31	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	2000	0	payment	118e4a88-404d-4106-867f-e23460a63306	2026-08-31 22:24:27.492298+00	Zamzam rap	CPV-17
63d9a160-2d9a-491e-b0bd-515e1afc5034	2026-08-31	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	2000	payment	118e4a88-404d-4106-867f-e23460a63306	2026-08-31 22:24:27.492298+00	Zamzam rap	CPV-17
d46b4ba8-c729-41b4-9afb-3b10b293327f	2026-09-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	295c6b52-b21d-4a69-898b-6f0ada645c69	94700	0	payment	f36a2121-4bad-4ebe-af74-659a30938640	2026-09-01 12:23:14.039783+00	Last bill clear	CRV-15
233ddb20-165d-41d3-91f2-58ec17b18c7a	2026-09-01	e6a42291-8735-4930-ac69-9669207641a0	295c6b52-b21d-4a69-898b-6f0ada645c69	0	94700	payment	f36a2121-4bad-4ebe-af74-659a30938640	2026-09-01 12:23:14.039783+00	Last bill clear	CRV-15
ad34db2b-4b72-45e7-9fa8-d833b61c2f9a	2026-09-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	47000	0	payment	db0634af-8e1c-4d42-8d76-13f0b0a7cee3	2026-09-01 14:20:45.772327+00	Flyers advance 	CRV-16
6977d623-5759-4d96-ba89-8145d8084a95	2026-09-01	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	47000	payment	db0634af-8e1c-4d42-8d76-13f0b0a7cee3	2026-09-01 14:20:45.772327+00	Flyers advance 	CRV-16
9fc34799-75ee-4908-95d4-e33fc5809564	2026-09-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	5000	0	payment	1ee0f191-23db-4f41-a86e-8a61fd541a1b	2026-09-01 14:21:35.473086+00	Advance 	CRV-17
0aacdac5-1c6d-47ff-b9a6-35d78c5ae6a1	2026-09-01	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	5000	payment	1ee0f191-23db-4f41-a86e-8a61fd541a1b	2026-09-01 14:21:35.473086+00	Advance 	CRV-17
1fc875f2-dc00-4eb6-b6ae-e7297566cdd1	2026-09-02	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	250838.00	0	invoice	2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	2026-09-02 12:51:52.364096+00	04-08-26; 17-08-26; 18-08-26	SI-05
368059fb-4c22-49b9-99d4-e07aa4ecf490	2026-09-02	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	49200	0	invoice	12f790cb-3295-41cd-b7b3-bc4c449d236f	2026-09-02 16:10:23.889506+00	\N	SI-06
cb219589-a26b-4bf7-af17-671e31a76a32	2026-09-02	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	49200	invoice	12f790cb-3295-41cd-b7b3-bc4c449d236f	2026-09-02 16:10:23.889506+00	\N	SI-06
0680d8a5-e80c-46a3-a1d4-eb6450ecbe14	2026-08-28	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	24600	invoice	2af26f0a-2772-4fbf-ada3-7fd24f412095	2026-08-28 05:44:42.006853+00	10×14	SI-02
42229a05-6c6d-4fe9-a931-2b00600531fb	2026-08-31	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	bb6ec8ae-b1af-4181-90b3-f13405f372a1	0	108500	invoice	42d4600a-20e0-4681-907a-42e33861d4bc	2026-08-31 20:49:09.925778+00	\N	SI-03
babceda2-0931-4c1a-9d0c-8fee6fbbbc85	2026-08-31	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	aed6df78-869e-4c5d-9444-431d781283cc	0	43000	invoice	eb802a96-5a6e-4945-9a9e-b4e136711362	2026-08-31 20:58:35.690412+00	\N	SI-04
0bf8c141-150a-453c-ac34-410c088d6dc7	2026-09-02	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	250838.00	invoice	2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	2026-09-02 12:51:52.364096+00	04-08-26; 17-08-26; 18-08-26	SI-05
707a4470-347e-4975-b6c7-552ae4a686c5	2026-09-06	46ff676e-30cb-49e1-901b-f714a0c05ed1	635db2c3-1801-44a6-822a-cf1dbc116223	450000	0	payment	422530be-af65-4382-b239-c71afc08903b	2026-09-06 12:12:40.72685+00	\N	CRV-18
238408d0-c923-4b06-a67b-adc88df7f531	2026-09-06	ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	635db2c3-1801-44a6-822a-cf1dbc116223	0	450000	payment	422530be-af65-4382-b239-c71afc08903b	2026-09-06 12:12:40.72685+00	\N	CRV-18
ce97293e-64b3-4bd9-a438-ce2b6f13d646	2026-09-06	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	450000	0	payment	cf658a14-421d-46d3-b34f-40efb8371c54	2026-09-06 12:13:06.058718+00	\N	CPV-18
a2865167-c648-4134-8608-371bae0e7bad	2026-09-06	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	450000	payment	cf658a14-421d-46d3-b34f-40efb8371c54	2026-09-06 12:13:06.058718+00	\N	CPV-18
5bc6d4a1-ebb6-4c29-9e88-165efa504df9	2026-09-06	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	37000	0	payment	4474de72-e089-4da5-a45b-9f71fc2466bf	2026-09-06 12:13:48.133335+00	\N	CPV-19
091b9fb1-436b-4cff-8632-6e19db58d9d4	2026-09-06	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	37000	payment	4474de72-e089-4da5-a45b-9f71fc2466bf	2026-09-06 12:13:48.133335+00	\N	CPV-19
cdbd5eae-6b30-4da6-8751-8bcf77906ab9	2026-09-06	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	200000	0	payment	ef072fe2-989e-4d16-8536-ee03c151a8d9	2026-09-06 12:14:09.64593+00	\N	CPV-20
6bd35928-1e62-4316-b624-472baae0adce	2026-09-06	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	200000	payment	ef072fe2-989e-4d16-8536-ee03c151a8d9	2026-09-06 12:14:09.64593+00	\N	CPV-20
e8df1d2f-88cf-439f-af38-3807d10b36c6	2026-09-07	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	299559.00	0	invoice	f2e7eca9-ca09-4c2e-be49-ae68b89ce3e1	2026-09-07 12:40:04.318027+00	\N	SI-07
3579ef25-c703-43f7-a9f2-dda869066d5a	2026-09-07	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	299559.00	invoice	f2e7eca9-ca09-4c2e-be49-ae68b89ce3e1	2026-09-07 12:40:04.318027+00	\N	SI-07
71a82655-03c1-4cb9-b440-b889a4295c2a	2026-09-07	d2a9abd2-6f4b-4eeb-85e5-77eb64b3a894	4b3d374d-0009-4eb5-bb4d-b91eedba0505	1362295.0	0	invoice	800635de-c64c-4384-b623-201051c0b016	2026-09-07 21:30:52.696744+00	\N	SI-08
ccc2e70a-a999-493d-91e3-35129f2feaff	2026-09-07	b414cafa-9164-4c44-a264-fb62a28206c1	4b3d374d-0009-4eb5-bb4d-b91eedba0505	0	1362295.0	invoice	800635de-c64c-4384-b623-201051c0b016	2026-09-07 21:30:52.696744+00	\N	SI-08
644163fe-2295-4260-84eb-945d699642f3	2026-09-08	46ff676e-30cb-49e1-901b-f714a0c05ed1	bb6ec8ae-b1af-4181-90b3-f13405f372a1	85000	0	payment	214cfbad-d451-4017-9f9a-00f8b1b1c665	2026-09-08 09:59:17.804426+00	\N	CRV-19
417b0acb-76b2-4dc5-8c78-85b55e6b484c	2026-09-08	50e275b8-01bb-44a7-9443-8cedb5646dd7	bb6ec8ae-b1af-4181-90b3-f13405f372a1	0	85000	payment	214cfbad-d451-4017-9f9a-00f8b1b1c665	2026-09-08 09:59:17.804426+00	\N	CRV-19
392e7971-3386-4ddb-8be9-852a930960fd	2026-09-08	46ff676e-30cb-49e1-901b-f714a0c05ed1	aed6df78-869e-4c5d-9444-431d781283cc	43000	0	payment	3627fdf4-a36b-424d-b229-a6936cae4692	2026-09-08 12:03:37.902032+00	Js bnk chq	CRV-20
69418b4f-6ba0-4f95-944c-d84f20b98147	2026-09-08	28883430-1e5f-40ab-bf42-f340c229370a	aed6df78-869e-4c5d-9444-431d781283cc	0	43000	payment	3627fdf4-a36b-424d-b229-a6936cae4692	2026-09-08 12:03:37.902032+00	Js bnk chq	CRV-20
98d74bc3-8238-4ea6-8d33-6c8c28b8ceca	2026-09-08	04c19961-b817-440f-a92f-492ea308ea29	\N	25000	0	payment	3b4ff5f6-7c06-4d22-a71a-ca0afe98ce88	2026-09-08 20:44:31.729425+00	Lhr+petrol 	CPV-21
feccdde3-8ef4-44df-8114-ca49f28121d9	2026-09-08	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	25000	payment	3b4ff5f6-7c06-4d22-a71a-ca0afe98ce88	2026-09-08 20:44:31.729425+00	Lhr+petrol 	CPV-21
0b2477a0-93c3-4bd6-864f-f0e58e46bd16	2026-09-09	1aea2139-d6a1-4581-b421-04dee3bb2234	\N	10000	0	payment	bfca1fc3-3dc8-4949-ba63-68c0d00a2bd8	2026-09-09 22:02:04.382713+00	Ad	CPV-22
c68cc314-32d2-46aa-a9e7-4f895c041c34	2026-09-09	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	10000	payment	bfca1fc3-3dc8-4949-ba63-68c0d00a2bd8	2026-09-09 22:02:04.382713+00	Ad	CPV-22
e91fc316-2484-4b6b-a29a-30618c84096c	2026-09-09	1aea2139-d6a1-4581-b421-04dee3bb2234	\N	20000	0	payment	3402078b-d0d5-4a1a-994a-a7030d7e54de	2026-09-09 22:02:34.857983+00	Maa g	CPV-23
1936ccc5-0e74-42c4-b3cd-1a371aa42b54	2026-09-09	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	20000	payment	3402078b-d0d5-4a1a-994a-a7030d7e54de	2026-09-09 22:02:34.857983+00	Maa g	CPV-23
0dca32d6-1797-460a-8190-e333787c158d	2026-09-10	46ff676e-30cb-49e1-901b-f714a0c05ed1	4b3d374d-0009-4eb5-bb4d-b91eedba0505	781050	0	payment	b9f3674f-7ddf-476d-aaae-1858c0510d55	2026-09-10 21:28:50.408502+00	\N	CRV-21
a9a0f4a9-299c-4bfe-8844-fce731055aab	2026-09-10	d2a9abd2-6f4b-4eeb-85e5-77eb64b3a894	4b3d374d-0009-4eb5-bb4d-b91eedba0505	0	781050	payment	b9f3674f-7ddf-476d-aaae-1858c0510d55	2026-09-10 21:28:50.408502+00	\N	CRV-21
5c9da613-cf34-4011-ae2b-7eee9bdea126	2026-09-10	e5de6500-c628-4add-a1ab-a659937feea2	c424aef7-e930-4e20-bdb2-cd0d4322ef22	50000	0	payment	8cf7dedc-5d48-49b4-a144-c55a58af4af0	2026-09-10 21:29:40.414794+00	\N	CPV-24
4e4fd1f6-baaf-4fc3-90c5-0996cbf080ad	2026-09-10	46ff676e-30cb-49e1-901b-f714a0c05ed1	c424aef7-e930-4e20-bdb2-cd0d4322ef22	0	50000	payment	8cf7dedc-5d48-49b4-a144-c55a58af4af0	2026-09-10 21:29:40.414794+00	\N	CPV-24
ec83e188-dc6c-4fd8-9179-3d942db063f5	2026-09-10	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	10000	0	payment	e77632ac-65c7-4790-9ca0-de1c3503fa55	2026-09-10 21:30:10.892621+00	\N	CPV-25
179d02e3-0bf9-49f6-8407-1a3f0dbf5f25	2026-09-10	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	10000	payment	e77632ac-65c7-4790-9ca0-de1c3503fa55	2026-09-10 21:30:10.892621+00	\N	CPV-25
8c779c77-304e-4fdd-a4ad-643d79882e21	2026-09-10	34b3947f-3d7a-4a6e-ad06-74bdfa09d55c	\N	15000	0	payment	96eaf76e-7fd5-45b5-8b08-46fc702f79fc	2026-09-10 21:30:39.439197+00	\N	CPV-26
6eefe268-3353-4e83-9b5b-5677729caee5	2026-09-10	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	15000	payment	96eaf76e-7fd5-45b5-8b08-46fc702f79fc	2026-09-10 21:30:39.439197+00	\N	CPV-26
be82c7c8-d386-4b27-9870-1678ab2738dc	2026-09-14	46ff676e-30cb-49e1-901b-f714a0c05ed1	ff67951f-a22a-4487-ad34-fae532eb358d	100000	0	payment	9d84cebe-b462-44fb-b989-0258b35d39e3	2026-09-14 21:35:36.868656+00	Chq	CRV-22
76db2a4b-8e6b-441d-bdd6-db6aa60dae83	2026-09-14	460aa95d-1519-4435-b641-3e76f6e0016e	ff67951f-a22a-4487-ad34-fae532eb358d	0	100000	payment	9d84cebe-b462-44fb-b989-0258b35d39e3	2026-09-14 21:35:36.868656+00	Chq	CRV-22
36dc1008-7e64-41c0-b30d-5543e3a662e6	2026-09-14	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	100000	0	payment	50627880-a028-4180-b1c2-2d12481eb983	2026-09-14 21:36:00.716429+00	Neka pak chq	CPV-27
51c60884-60ca-451f-8f46-cca62ba3598e	2026-09-14	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	100000	payment	50627880-a028-4180-b1c2-2d12481eb983	2026-09-14 21:36:00.716429+00	Neka pak chq	CPV-27
5ab2a800-27bc-4d04-b3de-e119733f9ada	2026-09-14	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	34000	0	payment	10ea2c3b-db0e-41aa-a23a-70989bbced24	2026-09-14 21:36:45.116372+00	\N	CRV-23
da939a46-cdfc-4020-aa50-c70b1973344f	2026-09-14	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	34000	payment	10ea2c3b-db0e-41aa-a23a-70989bbced24	2026-09-14 21:36:45.116372+00	\N	CRV-23
fde8817a-c7d8-4670-91b8-184fddd8632c	2026-09-14	e5de6500-c628-4add-a1ab-a659937feea2	c424aef7-e930-4e20-bdb2-cd0d4322ef22	30000	0	payment	04e1dd6f-2898-445a-a265-ed904b6142c7	2026-09-14 21:37:04.555348+00	\N	CPV-28
6f4924bb-2359-4891-a21d-f9ef92a214d1	2026-09-14	46ff676e-30cb-49e1-901b-f714a0c05ed1	c424aef7-e930-4e20-bdb2-cd0d4322ef22	0	30000	payment	04e1dd6f-2898-445a-a265-ed904b6142c7	2026-09-14 21:37:04.555348+00	\N	CPV-28
e035044d-4c87-4be1-b10f-a2a7a52e7429	2026-09-14	e5de6500-c628-4add-a1ab-a659937feea2	c424aef7-e930-4e20-bdb2-cd0d4322ef22	50000	0	payment	5c4f8384-0272-42b4-9890-979bdcc5086a	2026-09-14 21:37:20.466786+00	\N	CPV-29
e7d73b8c-67af-48cf-9629-fca4bacc9f41	2026-09-14	46ff676e-30cb-49e1-901b-f714a0c05ed1	c424aef7-e930-4e20-bdb2-cd0d4322ef22	0	50000	payment	5c4f8384-0272-42b4-9890-979bdcc5086a	2026-09-14 21:37:20.466786+00	\N	CPV-29
3107b652-1ff8-4bc4-9356-6df58db4f288	2026-09-14	18a17032-5d3c-4f45-8731-7959254e37b0	\N	10000	0	payment	524eb439-dae2-421e-b0be-1fab339d3b73	2026-09-14 21:38:08.973414+00	Tyre+fuel	CPV-30
720dd7b7-40b9-4da0-81ee-85676be1498d	2026-09-14	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	10000	payment	524eb439-dae2-421e-b0be-1fab339d3b73	2026-09-14 21:38:08.973414+00	Tyre+fuel	CPV-30
ead7dc7b-d146-4b0e-bf4b-c28d39d3526d	2026-09-17	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	983850.00	0	invoice	7a7537f6-a64d-42c9-8750-94b1073e5ba0	2026-09-17 20:25:18.668004+00	36×60 Mix; Reel 26"	SI-09
30da4b6d-cb71-4f0b-bc8f-5af6aafd0e53	2026-09-17	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	983850.00	invoice	7a7537f6-a64d-42c9-8750-94b1073e5ba0	2026-09-17 20:25:18.668004+00	36×60 Mix; Reel 26"	SI-09
8e11e9a8-8aa4-4b09-9b20-5e2b165c17a9	2026-09-18	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	61000.0	0	invoice	e7396391-efd6-47b4-98e0-2c21e0e6b134	2026-09-18 07:05:08.578128+00	\N	SI-10
aec682dd-ec25-468f-80db-6ad5f351288c	2026-09-18	b414cafa-9164-4c44-a264-fb62a28206c1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	61000.0	invoice	e7396391-efd6-47b4-98e0-2c21e0e6b134	2026-09-18 07:05:08.578128+00	\N	SI-10
9bb2bad3-fd73-4ad7-b84a-7bfbfa2ca72c	2026-09-20	04c19961-b817-440f-a92f-492ea308ea29	\N	45000	0	payment	6320ba04-b023-496a-ac9e-85ca0cce5c38	2026-09-20 22:01:15.228064+00	Bumper,lights,paint 	CPV-31
944cb0b8-0a46-4e55-bdb7-d41f25f29ab6	2026-09-20	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	45000	payment	6320ba04-b023-496a-ac9e-85ca0cce5c38	2026-09-20 22:01:15.228064+00	Bumper,lights,paint 	CPV-31
dfd59eca-d481-4c75-b1cd-2ff14f76354a	2026-09-20	46ff676e-30cb-49e1-901b-f714a0c05ed1	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	300000	0	payment	decc482e-cf9d-4850-bef6-039e97f2e384	2026-09-20 22:02:02.443542+00	Online 	CRV-24
e921cf00-7438-4510-a212-1bfccbde02b1	2026-09-20	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	300000	payment	decc482e-cf9d-4850-bef6-039e97f2e384	2026-09-20 22:02:02.443542+00	Online 	CRV-24
a8fbf3f0-9fe1-49b2-ad3e-d84a1a47a27a	2026-09-20	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	300000	0	payment	c04c8d9b-52bc-4764-9370-64083d62812c	2026-09-20 22:02:34.259082+00	Online	CPV-32
d62ea2cb-688b-41dc-9f39-260d9c9f9c34	2026-09-20	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	300000	payment	c04c8d9b-52bc-4764-9370-64083d62812c	2026-09-20 22:02:34.259082+00	Online	CPV-32
c361c478-759a-49f7-a675-a9e03b705c36	2026-09-20	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	500000	0	payment	1776c102-fad0-426f-b7ba-e020730ca7b3	2026-09-20 22:03:50.809097+00	5 lakh. Second week of sep	CPV-33
c350a025-d355-4259-bddf-2f3c29690875	2026-09-20	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	500000	payment	1776c102-fad0-426f-b7ba-e020730ca7b3	2026-09-20 22:03:50.809097+00	5 lakh. Second week of sep	CPV-33
4f9b1539-cd20-45a4-9015-93ab34632d0b	2026-09-20	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	61000	0	payment	ef06eaed-7569-4ae5-9c0e-efdddef5d8fa	2026-09-20 22:08:17.890724+00	Karachi fabric	CRV-25
15efdc8b-516f-4a8d-b10c-375e432950dc	2026-09-20	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	61000	payment	ef06eaed-7569-4ae5-9c0e-efdddef5d8fa	2026-09-20 22:08:17.890724+00	Karachi fabric	CRV-25
ffc4a77b-581e-4665-a2b0-437ab09d9aeb	2026-09-19	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	31160	0	invoice	e8d8525c-05dc-4be9-b34f-4215739127d1	2026-09-21 05:43:25.929323+00	10×12 Tape	SI-11
f7671fae-3ebc-4bdc-82cd-35f742885b8f	2026-09-19	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	31160	invoice	e8d8525c-05dc-4be9-b34f-4215739127d1	2026-09-21 05:43:25.929323+00	10×12 Tape	SI-11
cb18f450-3f0d-467a-a7e7-b0b3119ecf3b	2026-09-21	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	31160	void	e8d8525c-05dc-4be9-b34f-4215739127d1	2026-09-21 05:45:04.886335+00	Void — Incomplete	SI-11
c0bd167e-53af-413c-866a-1344a6a936a3	2026-09-21	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	31160	0	void	e8d8525c-05dc-4be9-b34f-4215739127d1	2026-09-21 05:45:04.886335+00	Void — Incomplete	SI-11
1b58fef0-b949-4049-8b5b-1ca779a27d9d	2026-09-19	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	49200	0	invoice	2af7d047-2bf3-4ca9-a2cc-54de244fb80f	2026-09-21 05:46:40.40321+00	12×14 Tape; 14×18	SI-12
452a72b7-8c73-4b82-8013-a2864cfb8141	2026-09-19	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	49200	invoice	2af7d047-2bf3-4ca9-a2cc-54de244fb80f	2026-09-21 05:46:40.40321+00	12×14 Tape; 14×18	SI-12
d9cad47f-817b-4698-9e9f-3e00b32e334e	2026-09-21	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	359845.0	0	invoice	0f3c00aa-1ed9-4cf7-b922-f4742b83352b	2026-09-21 07:29:09.27207+00	17/09/2026; 19/09/2026	SI-13
9cbd0d20-eb18-4240-b234-470439e430d8	2026-09-21	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	359845.0	invoice	0f3c00aa-1ed9-4cf7-b922-f4742b83352b	2026-09-21 07:29:09.27207+00	17/09/2026; 19/09/2026	SI-13
998d339d-b0df-4c93-bdf7-e1f942de73aa	2026-09-15	15d11f17-44ee-4a3b-9ace-7fd690a91023	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	363460.00	0	invoice	ce232888-9819-4d54-9640-cce5c9095487	2026-09-22 12:19:35.670979+00	9 bags 40*60; Polybag 30*50.  11 bags	SI-14
99377696-d500-456b-a4d9-fcc69b0e48d8	2026-09-15	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	0	363460.00	invoice	ce232888-9819-4d54-9640-cce5c9095487	2026-09-22 12:19:35.670979+00	9 bags 40*60; Polybag 30*50.  11 bags	SI-14
13a9fd5c-0101-4a49-b27b-ecbbe5b6bacd	2026-09-26	a0a21a09-6446-4de1-adfe-3a8ff21ed57b	6622aa8e-84f7-49e6-a885-370bf0f71839	461982.00	0	invoice	a749df9c-ef18-4b8f-87be-68a4800f88fd	2026-09-26 08:56:55.899301+00	\N	SI-15
bacd61c0-97a6-41a4-a3b1-f1a1a89465ff	2026-09-26	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	6622aa8e-84f7-49e6-a885-370bf0f71839	0	461982.00	invoice	a749df9c-ef18-4b8f-87be-68a4800f88fd	2026-09-26 08:56:55.899301+00	\N	SI-15
5bb55346-7e69-4dd1-a500-38e5e6821ef6	2026-09-26	97443ecd-e235-4fcf-b60c-7de5057553a2	3df7c6fc-b219-4436-99c4-4caba186a5ae	5388413.40	0	invoice	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00	02 sept; 17 aug; 17 sept; 18 aug; 19 sept; 22 sept; 50% of Faraz Sports Waste; Awami 29 aug; Faraz Print; Ghumman 30 July 26; Tape; Tape - Print ; Total; Waste	PI-04
a28435e0-fcbe-4b08-a4fa-17b71c905817	2026-09-26	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	5388413.40	invoice	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00	02 sept; 17 aug; 17 sept; 18 aug; 19 sept; 22 sept; 50% of Faraz Sports Waste; Awami 29 aug; Faraz Print; Ghumman 30 July 26; Tape; Tape - Print ; Total; Waste	PI-04
cf716d9b-b793-4512-9b12-a326293efb10	2026-09-28	711995c7-e7c2-456b-a80b-85485676ff2d	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	552200.0	0	invoice	453f14e6-1e88-4c77-aebd-dee792330555	2026-09-28 08:47:43.120572+00	\N	SI-16
27cd9ac8-61e9-41ba-928e-a01388fd684f	2026-09-28	b414cafa-9164-4c44-a264-fb62a28206c1	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	0	552200.0	invoice	453f14e6-1e88-4c77-aebd-dee792330555	2026-09-28 08:47:43.120572+00	\N	SI-16
0f6ec498-b792-43fe-ae13-fc3a434708f9	2026-10-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	300000	0	payment	24336704-a0af-4092-862a-60e080dd227a	2026-10-01 06:44:25.972034+00	Invoice chq (30/09/26)	CRV-26
de300f71-6b47-461d-bbaa-e15c00ac9689	2026-10-01	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	300000	payment	24336704-a0af-4092-862a-60e080dd227a	2026-10-01 06:44:25.972034+00	Invoice chq (30/09/26)	CRV-26
d3537cf4-3c7f-4f9f-838e-d6a1fa4e104e	2026-10-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	8ab0c533-557a-4eb2-ad83-66cbb309582d	884755	0	payment	0a390c6d-482b-4567-b089-d196db436e7b	2026-10-01 06:46:34.630516+00	2chqs	CRV-27
2cc0dce2-beb0-449b-8e95-20cd99ab66eb	2026-10-01	85f9697c-6bc7-466e-bc6e-bd62edab7b56	8ab0c533-557a-4eb2-ad83-66cbb309582d	0	884755	payment	0a390c6d-482b-4567-b089-d196db436e7b	2026-10-01 06:46:34.630516+00	2chqs	CRV-27
6a970493-2642-4448-979d-60fe0417ce5c	2026-10-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	277200	0	payment	44d751de-5962-499f-9444-ef8325296ea0	2026-10-01 06:47:49.568993+00	Online rec	CRV-28
0c97c866-da92-432e-b3d2-d25709f39ea7	2026-10-01	711995c7-e7c2-456b-a80b-85485676ff2d	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	0	277200	payment	44d751de-5962-499f-9444-ef8325296ea0	2026-10-01 06:47:49.568993+00	Online rec	CRV-28
a81df3f9-f7b1-4795-b2f3-05d4f8e08112	2026-10-01	5fac2769-57db-4f6a-b240-d3dd906158be	3111713c-9180-42c5-bb7b-17bd672fdd2a	239126	0	payment	717e6b2c-c6b0-41e1-a400-437f4493f875	2026-10-01 06:49:10.673184+00	Azlan ky mall ki payment 	CPV-34
0133831b-8c35-4800-81d7-ebdb0ee670c8	2026-10-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	3111713c-9180-42c5-bb7b-17bd672fdd2a	0	239126	payment	717e6b2c-c6b0-41e1-a400-437f4493f875	2026-10-01 06:49:10.673184+00	Azlan ky mall ki payment 	CPV-34
4740871e-d449-4114-93e2-28d8589436c6	2026-10-02	a0a21a09-6446-4de1-adfe-3a8ff21ed57b	6622aa8e-84f7-49e6-a885-370bf0f71839	46546.0	0	invoice	56cdac16-2d7b-483c-ac61-8d5028a6fa30	2026-10-02 12:26:26.183905+00	Bill no 704	SI-17
93510289-dd4d-4d25-b8be-05287909900d	2026-10-02	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	6622aa8e-84f7-49e6-a885-370bf0f71839	0	46546.0	invoice	56cdac16-2d7b-483c-ac61-8d5028a6fa30	2026-10-02 12:26:26.183905+00	Bill no 704	SI-17
7c8ef53c-c6cd-41e6-9640-da7009befa4f	2026-07-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	552272	0	payment	c10ed831-e00c-49d9-84fe-195ee4f9908b	2026-10-03 09:31:12.59655+00	Chq rec 	CRV-29
3e8695d8-aadb-4480-87be-371da66a9895	2026-07-21	15d11f17-44ee-4a3b-9ace-7fd690a91023	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	0	552272	payment	c10ed831-e00c-49d9-84fe-195ee4f9908b	2026-10-03 09:31:12.59655+00	Chq rec 	CRV-29
bea42df7-1dfd-400d-9d2a-bfab3123aa23	2026-08-21	15d11f17-44ee-4a3b-9ace-7fd690a91023	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	181390.00	0	invoice	700fe1c6-a583-447a-8d65-26aed64242b4	2026-10-03 09:33:05.017507+00	Bill no 707 on bil book	SI-18
26ca56ec-be95-4cf6-b829-1359642a30a7	2026-08-21	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	0	181390.00	invoice	700fe1c6-a583-447a-8d65-26aed64242b4	2026-10-03 09:33:05.017507+00	Bill no 707 on bil book	SI-18
d9bcf4af-aa41-47d8-a353-36e155ec1ad8	2026-10-03	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	10000	0	payment	9c29544a-822d-4b0f-bce4-001a8cd1eaf8	2026-10-03 11:08:07.284033+00	Pizza	CPV-35
8d2dc9d6-918b-48cc-a0b7-c14fc25165c4	2026-10-03	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	10000	payment	9c29544a-822d-4b0f-bce4-001a8cd1eaf8	2026-10-03 11:08:07.284033+00	Pizza	CPV-35
2505f385-7b69-4d03-8ae2-2d16741d1c1b	2026-10-03	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	3000	0	payment	b81d72a3-3b3e-4140-8ce0-09a5cd9f06f5	2026-10-03 11:08:44.204729+00	Risty wli ko	CPV-36
a2695249-3826-4070-916f-639259be5407	2026-10-03	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	3000	payment	b81d72a3-3b3e-4140-8ce0-09a5cd9f06f5	2026-10-03 11:08:44.204729+00	Risty wli ko	CPV-36
dfd763aa-fae9-45a6-8fec-4c1575a2de59	2026-10-05	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	1052370.00	0	invoice	585413ae-363f-461b-b1fe-7a67eb724cfd	2026-10-05 11:18:49.186493+00	02-10-26; 05-10-26; 22-09-26; 25-09-26; 26-09-26	SI-19
8f35e4cd-f21b-41cd-9adb-d7c15d5ae123	2026-10-05	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	1052370.00	invoice	585413ae-363f-461b-b1fe-7a67eb724cfd	2026-10-05 11:18:49.186493+00	02-10-26; 05-10-26; 22-09-26; 25-09-26; 26-09-26	SI-19
dc8798ec-f1b1-4d78-886f-be8bdf59c599	2026-10-11	46ff676e-30cb-49e1-901b-f714a0c05ed1	15f0a516-f34b-41ce-80df-e21cc0554b9a	600000	0	payment	65d5bde1-6059-4a1b-8d84-fd921380259b	2026-10-05 12:14:22.283623+00	Chq HMB	CRV-30
81500112-a32c-4e73-85d6-52794517a355	2026-10-11	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	600000	payment	65d5bde1-6059-4a1b-8d84-fd921380259b	2026-10-05 12:14:22.283623+00	Chq HMB	CRV-30
92961dde-6199-4854-84e5-4c5e914e632c	2026-10-18	46ff676e-30cb-49e1-901b-f714a0c05ed1	15f0a516-f34b-41ce-80df-e21cc0554b9a	600000	0	payment	48e9f313-ddf1-4819-bc65-6eb1f85d3088	2026-10-05 12:14:46.668759+00	Chq HMB	CRV-31
4157b554-a5e5-4fe6-af9f-4610f594fd54	2026-10-18	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	600000	payment	48e9f313-ddf1-4819-bc65-6eb1f85d3088	2026-10-05 12:14:46.668759+00	Chq HMB	CRV-31
da13439e-3717-4172-98b0-6e8d290da677	2026-10-06	690fa205-be66-4b6c-8ea4-3372e54692bc	8275f744-f561-4852-b850-203de549895c	350000	0	invoice	f7dd082e-f271-4b1e-a07a-e59e601c721f	2026-10-06 08:23:00.955453+00	A; B; C; Option B	SI-20
9f575b67-a771-4e29-a06f-1cd896ee3709	2026-10-06	b414cafa-9164-4c44-a264-fb62a28206c1	8275f744-f561-4852-b850-203de549895c	0	350000	invoice	f7dd082e-f271-4b1e-a07a-e59e601c721f	2026-10-06 08:23:00.955453+00	A; B; C; Option B	SI-20
fe6d9de8-244f-4fcd-851a-072de9c8d53f	2026-10-07	46ff676e-30cb-49e1-901b-f714a0c05ed1	8275f744-f561-4852-b850-203de549895c	105000	0	payment	5834f7e1-603d-4fde-99f8-0449381a17d4	2026-10-07 05:52:54.650616+00	Online Advance Rec	CRV-32
f93d189e-2133-40b6-9ef8-2fa6213aa2cd	2026-10-07	690fa205-be66-4b6c-8ea4-3372e54692bc	8275f744-f561-4852-b850-203de549895c	0	105000	payment	5834f7e1-603d-4fde-99f8-0449381a17d4	2026-10-07 05:52:54.650616+00	Online Advance Rec	CRV-32
9f25642e-a0d5-4d7c-bf68-69b03da4ae46	2026-10-07	46ff676e-30cb-49e1-901b-f714a0c05ed1	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	567208	0	payment	99011bf1-f440-44cb-bed1-f4060d4dd567	2026-10-07 06:13:31.114228+00	Chq rec	CRV-33
359ee476-c708-4048-9699-cbaff44e01dc	2026-10-07	15d11f17-44ee-4a3b-9ace-7fd690a91023	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	0	567208	payment	99011bf1-f440-44cb-bed1-f4060d4dd567	2026-10-07 06:13:31.114228+00	Chq rec	CRV-33
4daed9cc-54fa-4f56-a24d-b47542f9ea6c	2026-10-08	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	76500	0	invoice	dc0487f4-a0f1-4ed3-9409-638ce3dc660d	2026-10-11 22:39:31.870831+00	10×12; 12×14	SI-21
fd841a57-c595-4cd2-8618-17d241d6cf2d	2026-10-08	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	76500	invoice	dc0487f4-a0f1-4ed3-9409-638ce3dc660d	2026-10-11 22:39:31.870831+00	10×12; 12×14	SI-21
a9edd1ca-d085-4f2b-8bba-c82e0df4062f	2026-10-12	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	1200000	0	payment	2d888a93-f31c-4753-a5ef-739715534a8f	2026-10-12 18:50:10.400325+00	Faraz sports chq	CPV-37
65de839d-32b9-468b-a9d9-ae77b053577a	2026-10-12	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	1200000	payment	2d888a93-f31c-4753-a5ef-739715534a8f	2026-10-12 18:50:10.400325+00	Faraz sports chq	CPV-37
1899d10b-b60a-4c5c-8790-627f840e3e26	2026-10-12	9682f10e-5b8d-46d2-99d0-98d8010a7f8d	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	300000	0	payment	bc60970b-83f7-4242-994a-305591990056	2026-10-12 18:50:50.705511+00	Cash	CPV-38
43c84d68-ce42-4e54-88a4-1cee59f1040c	2026-10-12	46ff676e-30cb-49e1-901b-f714a0c05ed1	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	0	300000	payment	bc60970b-83f7-4242-994a-305591990056	2026-10-12 18:50:50.705511+00	Cash	CPV-38
9204b912-06b1-4343-b738-8f38147413bd	2026-10-12	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	332195.0	0	invoice	89e4be8e-07a0-4c6f-b6fb-63c3c08111d9	2026-10-12 19:00:38.935085+00	12 bags 36*56; 4 bags 31*52	SI-22
e183c2ec-84fa-4aaf-be48-e799564518c3	2026-10-12	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	332195.0	invoice	89e4be8e-07a0-4c6f-b6fb-63c3c08111d9	2026-10-12 19:00:38.935085+00	12 bags 36*56; 4 bags 31*52	SI-22
dd539d9b-eeb2-4d1f-a0bd-d8f7dc5a0175	2026-09-01	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	125000	0	payment	78b9f1ab-439d-43da-945e-50bf32be95ea	2026-10-12 19:34:32.969769+00	\N	CPV-39
45237580-33ea-4da4-9889-9d820f9d577e	2026-09-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	125000	payment	78b9f1ab-439d-43da-945e-50bf32be95ea	2026-10-12 19:34:32.969769+00	\N	CPV-39
94a299e1-c558-4a17-9fb4-c552af1f4992	2026-09-10	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	200000	0	payment	9de4dfc2-2904-4d05-a5cb-831d08af1f13	2026-10-12 19:35:17.411365+00	Mazhar Iqbal	CPV-40
ed2f506e-507a-462f-99c6-05af085edc53	2026-09-10	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	200000	payment	9de4dfc2-2904-4d05-a5cb-831d08af1f13	2026-10-12 19:35:17.411365+00	Mazhar Iqbal	CPV-40
62ffaead-2cee-4774-ad2d-26ec28a31377	2026-09-26	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	8500	0	payment	0027bd33-bcd5-4e52-86b1-a4e8efbc87ca	2026-10-12 19:35:42.869021+00	Mazdori	CPV-41
6df4ea81-6a14-4879-9d2f-9fae83996ddf	2026-09-26	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	8500	payment	0027bd33-bcd5-4e52-86b1-a4e8efbc87ca	2026-10-12 19:35:42.869021+00	Mazdori	CPV-41
dc51a808-c7f6-4dc0-9fb6-090650be6c49	2026-09-30	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	300000	0	payment	9bbf7f6d-f8f4-4ecd-97f7-e41279e06b27	2026-10-12 19:36:14.957704+00	From Awami	CPV-42
4f968381-df75-4504-9b86-8351462a792e	2026-09-30	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	300000	payment	9bbf7f6d-f8f4-4ecd-97f7-e41279e06b27	2026-10-12 19:36:14.957704+00	From Awami	CPV-42
e8d71ca2-a2c9-43f0-a850-3ad3c4fb7290	2026-09-29	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	884755	0	payment	0d07524f-73a4-4fab-9e87-f62e876a7acd	2026-10-12 19:36:41.567979+00	From Munawar	CPV-43
57d8b7fe-8666-484f-a795-39f99a0c8bde	2026-09-29	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	884755	payment	0d07524f-73a4-4fab-9e87-f62e876a7acd	2026-10-12 19:36:41.567979+00	From Munawar	CPV-43
e717542e-27fb-4065-927a-4814c1fa3f7e	2026-09-30	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	150000	0	payment	52b7632f-7e48-44c6-89ca-c022810bd0ef	2026-10-12 19:37:10.935469+00	Shahid hussain	CPV-44
177fdc50-5136-4310-a6cc-27b50111db29	2026-09-30	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	150000	payment	52b7632f-7e48-44c6-89ca-c022810bd0ef	2026-10-12 19:37:10.935469+00	Shahid hussain	CPV-44
9998add9-47ab-4fba-919c-f642b94d1727	2026-10-10	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	140000	0	payment	b57a4309-2442-4a19-9e85-7386bae5b178	2026-10-12 19:37:42.397371+00	Faraz Hosiery 100000+40000	CPV-45
896a360b-e9cf-4220-98ee-f2fce0bd7f2f	2026-10-10	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	140000	payment	b57a4309-2442-4a19-9e85-7386bae5b178	2026-10-12 19:37:42.397371+00	Faraz Hosiery 100000+40000	CPV-45
b31d6081-e2f8-4e84-82d8-a11d5a048057	2026-10-06	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	150000	0	payment	03ffac23-c947-4b8a-bcf6-1409e40afed5	2026-10-12 19:38:03.905329+00	Chq from Ghumman	CPV-46
aab1c95c-98ea-48b6-aab0-b725ac28f160	2026-10-06	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	150000	payment	03ffac23-c947-4b8a-bcf6-1409e40afed5	2026-10-12 19:38:03.905329+00	Chq from Ghumman	CPV-46
38f605e8-869b-458b-b0d9-d2ccb9bde6d9	2026-09-05	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	147000	0	payment	03f8f875-0301-4de5-9db0-39468b3572ec	2026-10-12 19:38:23.724417+00	Cash Paid	CPV-47
1628f25c-0dcf-4536-8a9f-39e77be6e309	2026-09-05	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	147000	payment	03f8f875-0301-4de5-9db0-39468b3572ec	2026-10-12 19:38:23.724417+00	Cash Paid	CPV-47
92084887-3286-4748-86e9-ae917475d303	2026-10-13	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	300000	0	payment	b24c34cd-405c-4ee5-bbaa-2775d52a95e6	2026-10-12 19:38:47.056366+00	From Awami	CPV-48
ab48ff5c-681b-485b-86e3-0a6c856f662f	2026-10-13	46ff676e-30cb-49e1-901b-f714a0c05ed1	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	300000	payment	b24c34cd-405c-4ee5-bbaa-2775d52a95e6	2026-10-12 19:38:47.056366+00	From Awami	CPV-48
30aff6c2-4155-4d2c-b6fe-cd3e941cd709	2026-10-12	1aea2139-d6a1-4581-b421-04dee3bb2234	\N	300000	0	payment	93299a0d-05ce-448b-ac03-93aa5c8724e0	2026-10-12 19:42:16.886602+00	Ghar pa lgy 	CPV-49
658c1dae-eb7f-4e70-a153-f14d29a8a24c	2026-10-12	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	300000	payment	93299a0d-05ce-448b-ac03-93aa5c8724e0	2026-10-12 19:42:16.886602+00	Ghar pa lgy 	CPV-49
86ecd247-aac1-418d-9aab-a9654ba05b2c	2026-10-12	1aea2139-d6a1-4581-b421-04dee3bb2234	\N	200000	0	payment	da63ae71-c4a0-42a6-83f0-adc6256c1d7f	2026-10-12 19:43:04.294678+00	Shadi ky mamlat	CPV-50
03c220fa-af1b-472f-9e46-e56ee1ab1335	2026-10-12	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	200000	payment	da63ae71-c4a0-42a6-83f0-adc6256c1d7f	2026-10-12 19:43:04.294678+00	Shadi ky mamlat	CPV-50
5b5c1a35-c12d-462c-b430-5a70f2c62b03	2026-10-12	46ff676e-30cb-49e1-901b-f714a0c05ed1	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	300000	0	payment	9264bdf8-23a7-4aa0-b4ce-5aff255d65e5	2026-10-12 19:47:16.798833+00	Invoice chq	CRV-35
17b7fa73-01f6-494b-aaec-ee198f0505ee	2026-10-12	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	300000	payment	9264bdf8-23a7-4aa0-b4ce-5aff255d65e5	2026-10-12 19:47:16.798833+00	Invoice chq	CRV-35
db1e863d-19b5-445f-95b4-fa3456abb6f7	2026-10-14	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	69735.0	0	invoice	19aa0891-41b1-486f-a91a-9905a9fe4377	2026-10-14 11:42:47.976772+00	Polybag 10*12. Double  print (udia); Polybag 13*15. (Udia); Polybag 36*48; Polybag cuaotti	SI-23
e0d46796-b827-4949-9720-3559b97422c5	2026-10-14	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	69735.0	invoice	19aa0891-41b1-486f-a91a-9905a9fe4377	2026-10-14 11:42:47.976772+00	Polybag 10*12. Double  print (udia); Polybag 13*15. (Udia); Polybag 36*48; Polybag cuaotti	SI-23
34b49569-9a8e-4bc0-b2c1-91688ad868c4	2026-10-16	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	350000	0	payment	91dac65b-1389-4dfb-b7c0-c23d95e910dd	2026-10-16 20:09:49.32456+00	Ghr pa lga 	CPV-52
1be51d61-56d5-4fcc-8f98-3d008a20367c	2026-10-16	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	350000	payment	91dac65b-1389-4dfb-b7c0-c23d95e910dd	2026-10-16 20:09:49.32456+00	Ghr pa lga 	CPV-52
6bdace45-9762-4d80-9980-e35974d40dcf	2026-10-16	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	300000	0	payment	63537d92-7d8e-49e6-a256-264848d14416	2026-10-16 20:10:26.204061+00	Mama ko dia shadi ka lia 	CPV-53
30438e41-767b-4a88-a597-cc4552064e66	2026-10-16	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	300000	payment	63537d92-7d8e-49e6-a256-264848d14416	2026-10-16 20:10:26.204061+00	Mama ko dia shadi ka lia 	CPV-53
c043faa8-c770-4669-9935-0b22a4d655a3	2026-10-16	460aa95d-1519-4435-b641-3e76f6e0016e	ff67951f-a22a-4487-ad34-fae532eb358d	215200	0	invoice	f5b7e06f-e420-485c-9e70-d931f4ad369b	2026-10-16 21:26:13.157481+00	Esercito polybag. 12*16+2; Esercito polybag. 13*17+2. 	SI-24
17fb3579-35be-4156-bbab-55932df33e79	2026-10-16	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	ff67951f-a22a-4487-ad34-fae532eb358d	0	215200	invoice	f5b7e06f-e420-485c-9e70-d931f4ad369b	2026-10-16 21:26:13.157481+00	Esercito polybag. 12*16+2; Esercito polybag. 13*17+2. 	SI-24
59975216-c4ba-4811-bcb6-902a7d56efc0	2026-10-19	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	129000	0	invoice	5317b669-4397-49db-9601-fc8659b39ded	2026-10-22 06:32:27.677955+00	10×12; 12×14; 14×18	SI-25
c255ec8c-ce35-45db-99fe-44517d6d03dc	2026-10-19	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	129000	invoice	5317b669-4397-49db-9601-fc8659b39ded	2026-10-22 06:32:27.677955+00	10×12; 12×14; 14×18	SI-25
86d572d6-5c1a-43c2-87f5-cea93c292625	2026-10-19	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	1333896.00	0	invoice	1719e371-7967-4e87-8f44-e0a676f45f38	2026-10-23 08:12:19.283916+00	36×60 06-10-26; 36×60 13-10-26; 36×60 19-10-26; 36×60 22-10-26; 8×10 22-10-26	SI-26
3b7dd17a-5905-4481-8e27-9442bf6714cb	2026-10-19	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	1333896.00	invoice	1719e371-7967-4e87-8f44-e0a676f45f38	2026-10-23 08:12:19.283916+00	36×60 06-10-26; 36×60 13-10-26; 36×60 19-10-26; 36×60 22-10-26; 8×10 22-10-26	SI-26
d095b4e0-9849-4e90-af90-340da8f1599a	2026-10-28	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	48750	0	invoice	48dcc972-f4be-432f-8584-60cbe7fb6637	2026-10-28 06:46:44.280907+00	Print Maal Partial Bill	SI-27
81da4c49-29ae-41f2-ae65-7a8cb553471b	2026-10-28	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	48750	invoice	48dcc972-f4be-432f-8584-60cbe7fb6637	2026-10-28 06:46:44.280907+00	Print Maal Partial Bill	SI-27
9b223d33-4af3-47b8-b822-92491e50216c	2026-10-28	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	48750	0	invoice	f5816ef7-4104-4882-b6a2-1910a197cd63	2026-10-28 06:47:17.352995+00	Print Maal Partial Bill	SI-28
d69633ef-5691-4a73-940d-4cc48b1e7999	2026-10-28	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	48750	invoice	f5816ef7-4104-4882-b6a2-1910a197cd63	2026-10-28 06:47:17.352995+00	Print Maal Partial Bill	SI-28
b02e2d33-1010-46d5-877e-0031dd01b88b	2026-10-29	46ff676e-30cb-49e1-901b-f714a0c05ed1	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	100000	0	payment	b86e8225-d894-4486-8c13-b921ebe62a72	2026-10-29 20:55:20.469329+00	Chq Rec Shahid Javed Sports 	CRV-36
1fd51e65-5d20-4c53-8822-e99561cfd19b	2026-10-29	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	100000	payment	b86e8225-d894-4486-8c13-b921ebe62a72	2026-10-29 20:55:20.469329+00	Chq Rec Shahid Javed Sports 	CRV-36
d6640840-091d-4c87-96b4-0414ab3d3819	2026-10-30	690fa205-be66-4b6c-8ea4-3372e54692bc	8275f744-f561-4852-b850-203de549895c	208900.0	0	invoice	700b5a80-bc0e-4798-8216-c35b7672f7a2	2026-10-30 11:46:39.154345+00	\N	SI-29
e4929870-b4a8-4ba3-919d-d0c61cfaec35	2026-10-30	b414cafa-9164-4c44-a264-fb62a28206c1	8275f744-f561-4852-b850-203de549895c	0	208900.0	invoice	700b5a80-bc0e-4798-8216-c35b7672f7a2	2026-10-30 11:46:39.154345+00	\N	SI-29
f38b7dac-d702-40f6-b995-c03769654860	2026-10-30	97443ecd-e235-4fcf-b60c-7de5057553a2	3df7c6fc-b219-4436-99c4-4caba186a5ae	32978	0	invoice	ea59d196-d4d7-465a-ac20-2598ecbf8aed	2026-10-30 19:16:45.054789+00	making	PI-06
fc4cf6b8-b1ce-4de9-b9f5-e18c370e7808	2026-10-30	4ebee95b-f8ec-43c6-be50-5879ecf064e3	3df7c6fc-b219-4436-99c4-4caba186a5ae	0	32978	invoice	ea59d196-d4d7-465a-ac20-2598ecbf8aed	2026-10-30 19:16:45.054789+00	making	PI-06
3a2151b2-ccaf-487f-b175-55fd332393fb	2026-11-01	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	337178.00	0	invoice	4fbf8c0d-6e27-4907-8467-22ab4e3cb75d	2026-11-01 16:58:09.996181+00	12bags. Polybag 31*52; 8bags polybag. 36*56	SI-30
c39f195f-e934-4021-9a9d-4bef58ad1c75	2026-11-01	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	337178.00	invoice	4fbf8c0d-6e27-4907-8467-22ab4e3cb75d	2026-11-01 16:58:09.996181+00	12bags. Polybag 31*52; 8bags polybag. 36*56	SI-30
735bf51c-7959-4ac0-bcca-2cea60e4f5f9	2026-10-31	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	480450.00	0	invoice	3e51ce13-561a-4576-a393-279132bead03	2026-11-04 04:55:21.477407+00	28-Oct; 29-Oct; 3-Nov; 31-Oct	SI-31
04598fab-49b4-435d-ab58-2277147efa13	2026-10-31	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	480450.00	invoice	3e51ce13-561a-4576-a393-279132bead03	2026-11-04 04:55:21.477407+00	28-Oct; 29-Oct; 3-Nov; 31-Oct	SI-31
32b2ad46-5599-4778-a4c6-1e44a1063676	2026-11-05	46ff676e-30cb-49e1-901b-f714a0c05ed1	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	170163	0	payment	03afb003-2e5a-4804-b8ee-c0a9bc26d245	2026-11-05 19:23:37.01685+00	Chq rec	CRV-37
4228cef4-a715-4d0b-bf87-9358781c5fa2	2026-11-05	15d11f17-44ee-4a3b-9ace-7fd690a91023	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	0	170163	payment	03afb003-2e5a-4804-b8ee-c0a9bc26d245	2026-11-05 19:23:37.01685+00	Chq rec	CRV-37
2c2e773c-131c-4a7e-8e88-8b409f4afd09	2026-11-05	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N	15000	0	payment	773178a6-9797-4a50-b3b8-fd845010994c	2026-11-05 19:24:23.496519+00	Petrol/bike sai krai /zamzam	CPV-54
5075ed8b-2772-4fd7-b878-4bcdaa10ea56	2026-11-05	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	15000	payment	773178a6-9797-4a50-b3b8-fd845010994c	2026-11-05 19:24:23.496519+00	Petrol/bike sai krai /zamzam	CPV-54
3dcedb60-f16b-4995-bf74-a343c5cb862f	2026-11-05	c1279a3f-8815-4485-b393-96778ef5a521	\N	5000	0	payment	db1c1be9-d9fe-40ce-b7a0-040b479ec5fb	2026-11-05 19:26:46.286593+00	Zyba	CPV-55
5afc0d31-b20d-4262-973d-83f0dd63bc1c	2026-11-05	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	5000	payment	db1c1be9-d9fe-40ce-b7a0-040b479ec5fb	2026-11-05 19:26:46.286593+00	Zyba	CPV-55
a24efac0-3710-45fb-9bb9-0ec976e6fb4e	2026-11-01	46ff676e-30cb-49e1-901b-f714a0c05ed1	cb109f23-d502-485d-992a-a41ed5da24b9	228754	0	payment	220429f4-70d2-40f1-9af3-82c30d7c18b9	2026-11-08 21:20:55.855625+00	Online payment 	CRV-38
e7b96094-99e9-4dc2-91c0-4db53c33db50	2026-11-01	e0069fdb-38ed-4475-b4e7-a51af40322ee	cb109f23-d502-485d-992a-a41ed5da24b9	0	228754	payment	220429f4-70d2-40f1-9af3-82c30d7c18b9	2026-11-08 21:20:55.855625+00	Online payment 	CRV-38
4e975ada-dc89-4fde-a726-bb9e8a0188e3	2026-10-31	46ff676e-30cb-49e1-901b-f714a0c05ed1	635db2c3-1801-44a6-822a-cf1dbc116223	1717094	0	payment	1bc659af-10f8-4d82-819f-4128c1b03157	2026-11-08 21:28:44.827323+00	\N	CRV-39
578fd625-7c3a-42f1-9ae1-08486248ea25	2026-10-31	ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	635db2c3-1801-44a6-822a-cf1dbc116223	0	1717094	payment	1bc659af-10f8-4d82-819f-4128c1b03157	2026-11-08 21:28:44.827323+00	\N	CRV-39
08dc8a56-647d-41ac-aad9-12ca980d7eb7	2026-11-08	46ff676e-30cb-49e1-901b-f714a0c05ed1	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	69735	0	payment	5c51c43c-bc41-40d2-ae82-3393ee1e7c31	2026-11-08 21:31:27.192631+00	\N	CRV-40
e313f6c9-0b43-40ea-a50d-8c62179c9675	2026-11-08	c601aae0-067b-436a-9008-626e12fedc44	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	0	69735	payment	5c51c43c-bc41-40d2-ae82-3393ee1e7c31	2026-11-08 21:31:27.192631+00	\N	CRV-40
994272b5-3c16-4565-863b-f3c54bf88b97	2026-11-08	46ff676e-30cb-49e1-901b-f714a0c05ed1	7c8ce4e5-42ba-4465-83ef-fa4a208fb5a8	200000	0	payment	d2ed7e89-2b72-4428-b2b3-f3bfff46bd60	2026-11-08 21:32:05.242698+00	\N	CRV-41
b0c80da7-8039-4de1-9306-1cadabfe6f1e	2026-11-08	a5a3e8ce-c000-4e8a-8b0b-bec262abbe32	7c8ce4e5-42ba-4465-83ef-fa4a208fb5a8	0	200000	payment	d2ed7e89-2b72-4428-b2b3-f3bfff46bd60	2026-11-08 21:32:05.242698+00	\N	CRV-41
8aa1a938-262d-4d37-bd0a-8e5973c14b5e	2026-11-08	46ff676e-30cb-49e1-901b-f714a0c05ed1	8275f744-f561-4852-b850-203de549895c	96400	0	payment	acaf6284-1218-4fb7-9085-936e3b615118	2026-11-08 21:32:31.258456+00	\N	CRV-42
b73c1052-522e-46f9-94ff-7d945452a80a	2026-11-08	690fa205-be66-4b6c-8ea4-3372e54692bc	8275f744-f561-4852-b850-203de549895c	0	96400	payment	acaf6284-1218-4fb7-9085-936e3b615118	2026-11-08 21:32:31.258456+00	\N	CRV-42
c66c278d-3a9b-4b24-9706-49220789c579	2026-10-31	ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	635db2c3-1801-44a6-822a-cf1dbc116223	2396234.940	0	invoice	a96bf594-c669-4c72-8229-2cc01fe93c6f	2026-11-08 21:43:15.695751+00	\N	SI-32
2d3b2674-e8cb-4e94-8040-cbcc19dedf1e	2026-10-31	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	635db2c3-1801-44a6-822a-cf1dbc116223	0	2396234.940	invoice	a96bf594-c669-4c72-8229-2cc01fe93c6f	2026-11-08 21:43:15.695751+00	\N	SI-32
4b97a125-b373-4594-90e0-52c0ff5f8cb9	2026-11-08	46ff676e-30cb-49e1-901b-f714a0c05ed1	bb6ec8ae-b1af-4181-90b3-f13405f372a1	23500	0	payment	5c7e6d3b-b3de-4aa8-9a02-71498a713a5c	2026-11-08 21:44:54.662433+00	\N	CRV-43
2b115238-f723-406c-b294-59f4c992c10f	2026-11-08	50e275b8-01bb-44a7-9443-8cedb5646dd7	bb6ec8ae-b1af-4181-90b3-f13405f372a1	0	23500	payment	5c7e6d3b-b3de-4aa8-9a02-71498a713a5c	2026-11-08 21:44:54.662433+00	\N	CRV-43
2ed4fb89-391b-43db-824d-e38f0cb54993	2026-11-10	c1279a3f-8815-4485-b393-96778ef5a521	\N	20000	0	payment	2d5a7fb6-53af-48ad-8c9d-5d38d19ea822	2026-11-10 18:21:42.674066+00	Adeel,guriya,zaiba	CPV-56
4e3e47b2-4ae1-4752-a9e6-5a9012869a39	2026-11-10	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	20000	payment	2d5a7fb6-53af-48ad-8c9d-5d38d19ea822	2026-11-10 18:21:42.674066+00	Adeel,guriya,zaiba	CPV-56
c3dd98a7-b7da-4e49-af04-f2d484923cd8	2026-11-10	04c19961-b817-440f-a92f-492ea308ea29	\N	15000	0	payment	734ec97e-4a56-4675-8e94-82eac625c3e8	2026-11-10 18:22:09.425469+00	Petrol 	CPV-57
3ab9a686-6f54-45b0-9776-222cc4013a13	2026-11-10	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	0	15000	payment	734ec97e-4a56-4675-8e94-82eac625c3e8	2026-11-10 18:22:09.425469+00	Petrol 	CPV-57
d81aa3db-aeb0-4009-8555-66069d7910b2	2026-11-12	690fa205-be66-4b6c-8ea4-3372e54692bc	8275f744-f561-4852-b850-203de549895c	91390.0	0	invoice	4b5b3e99-db1d-4431-891e-0fe2da629613	2026-11-12 11:04:19.584974+00	\N	SI-33
00246e99-8fa7-41b9-8c64-9bbb056ed0d5	2026-11-12	b414cafa-9164-4c44-a264-fb62a28206c1	8275f744-f561-4852-b850-203de549895c	0	91390.0	invoice	4b5b3e99-db1d-4431-891e-0fe2da629613	2026-11-12 11:04:19.584974+00	\N	SI-33
83a4661a-8028-45e8-b239-0c7db08dabde	2026-11-16	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	94600	0	invoice	c554229b-4897-4b14-a40e-2e36dd234f5d	2026-11-17 17:12:53.788614+00	10×12; 12×14	SI-34
7f28cd65-e39e-4a0d-9231-c19c08e3c3d3	2026-11-16	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	94600	invoice	c554229b-4897-4b14-a40e-2e36dd234f5d	2026-11-17 17:12:53.788614+00	10×12; 12×14	SI-34
e11ad4de-33d4-4458-bfd7-2495457490da	2026-11-18	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	190710.0	0	invoice	53c373b2-40af-4635-85b4-6eb866d4c634	2026-11-19 19:34:37.098408+00	Print	SI-35
3fb176e1-1424-4f5d-99f5-b5cb1bde2ae5	2026-11-18	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	190710.0	invoice	53c373b2-40af-4635-85b4-6eb866d4c634	2026-11-19 19:34:37.098408+00	Print	SI-35
c1b559d0-5d1f-4dce-98ee-93cf2ec000d5	2026-11-25	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	394050.0	0	invoice	dc66c67a-0a4a-4cfb-8aa2-d2accecec62d	2026-11-25 07:53:25.679663+00	18 bags Polybag 31*52; 3 bags  Polybag. 31*52	SI-36
1412b838-8b5d-43f0-9c3b-65c31a4db15a	2026-11-25	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	394050.0	invoice	dc66c67a-0a4a-4cfb-8aa2-d2accecec62d	2026-11-25 07:53:25.679663+00	18 bags Polybag 31*52; 3 bags  Polybag. 31*52	SI-36
bec2449a-0dd0-4ab4-8e80-df6d1fde2035	2026-11-01	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	386763.00	0	invoice	5c05bde0-bce5-4741-b3dc-fd654fc8e517	2026-11-25 08:02:59.028488+00	12bags poly bag 31*52; 8 bags polybag 36*56	SI-37
6e6fb28b-e281-426c-b57a-e392d7394439	2026-11-01	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	386763.00	invoice	5c05bde0-bce5-4741-b3dc-fd654fc8e517	2026-11-25 08:02:59.028488+00	12bags poly bag 31*52; 8 bags polybag 36*56	SI-37
bba1d89b-de6f-4912-b937-9ca5cd336070	2026-11-25	46ff676e-30cb-49e1-901b-f714a0c05ed1	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	200000	0	payment	7a8d7b78-8543-4d79-8ddf-70c1aba3d1b2	2026-11-25 08:23:04.697036+00	Online rec	CRV-44
add15410-4e63-4978-aacf-7c2432ab640e	2026-11-25	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	200000	payment	7a8d7b78-8543-4d79-8ddf-70c1aba3d1b2	2026-11-25 08:23:04.697036+00	Online rec	CRV-44
12228bde-aeeb-4fdd-8f7e-391e757145c9	2026-12-07	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	290561.00	0	invoice	55e8fba3-8d22-4610-aa1c-372242a6147e	2026-12-07 08:09:58.344252+00	13bags Polybag 36*56; 3 bags  polybag 36*56	SI-38
8925f7ea-d7b8-495e-a474-0293145afa68	2026-12-07	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	290561.00	invoice	55e8fba3-8d22-4610-aa1c-372242a6147e	2026-12-07 08:09:58.344252+00	13bags Polybag 36*56; 3 bags  polybag 36*56	SI-38
7e9029e8-0a40-4288-8aec-8faac2f703cc	2026-11-25	46ff676e-30cb-49e1-901b-f714a0c05ed1	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	200000	0	payment	9d2b2538-9c9c-4076-846d-c1b610b9eede	2026-12-07 08:16:44.141579+00	Online	CRV-45
d2bd9ab2-f66d-414e-917b-2e1e83f62a85	2026-11-25	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	200000	payment	9d2b2538-9c9c-4076-846d-c1b610b9eede	2026-12-07 08:16:44.141579+00	Online	CRV-45
6f063579-70ef-489e-8565-06d6240060cf	2026-12-07	46ff676e-30cb-49e1-901b-f714a0c05ed1	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	300000	0	payment	de454449-d88b-45da-afd3-fd01bea55c4b	2026-12-07 08:17:43.11353+00	Invoice chq	CRV-46
8f6f1d17-c021-41e8-9658-fbcf6cd4f400	2026-12-07	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	300000	payment	de454449-d88b-45da-afd3-fd01bea55c4b	2026-12-07 08:17:43.11353+00	Invoice chq	CRV-46
79302a15-54ab-4fb6-ae57-e79741cb1e04	2026-12-07	f381c993-3a45-4110-95c4-79702f855f1d	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	51600	0	invoice	fecafaac-c543-4ce5-802b-767bcad43afd	2026-12-07 12:13:21.078502+00	14*18	SI-40
7777e77a-77b0-4c40-b81f-c6231814b949	2026-12-07	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	0	51600	invoice	fecafaac-c543-4ce5-802b-767bcad43afd	2026-12-07 12:13:21.078502+00	14*18	SI-40
1b6fc6da-edb3-4521-b3f3-058a3762cc7d	2026-12-07	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	433554.00	0	invoice	bf0c26c0-2124-4cb7-bae2-30f911f6b29d	2026-12-07 12:17:04.07849+00	36*60; Reel 26	SI-41
61a76183-9b43-4361-b32b-59c432fd8eb3	2026-12-07	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	433554.00	invoice	bf0c26c0-2124-4cb7-bae2-30f911f6b29d	2026-12-07 12:17:04.07849+00	36*60; Reel 26	SI-41
0d744512-8ebf-4482-9f31-a3f1d59f2568	2026-12-19	f9e568c4-fbb6-4500-a222-1a7a53171d4c	15f0a516-f34b-41ce-80df-e21cc0554b9a	941400	0	invoice	7da930a9-5be2-41cb-84d2-1c61d11ce410	2026-12-19 09:58:21.849941+00	431.65+177.5+452.15+507.7	SI-42
1d3b0996-807d-40fa-917f-618182538bde	2026-12-19	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	15f0a516-f34b-41ce-80df-e21cc0554b9a	0	941400	invoice	7da930a9-5be2-41cb-84d2-1c61d11ce410	2026-12-19 09:58:21.849941+00	431.65+177.5+452.15+507.7	SI-42
8a541770-d68c-4026-86fb-601a4d79bcf6	2026-12-21	46ff676e-30cb-49e1-901b-f714a0c05ed1	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	305375	0	payment	5026f5d1-0e18-4e96-90cc-03084d1b3698	2026-12-21 15:57:11.572018+00	Chq rec	CRV-47
17a9ee1d-9392-4bc1-bfa1-820566339457	2026-12-21	15d11f17-44ee-4a3b-9ace-7fd690a91023	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	0	305375	payment	5026f5d1-0e18-4e96-90cc-03084d1b3698	2026-12-21 15:57:11.572018+00	Chq rec	CRV-47
80ff6c80-593a-46c0-a5f1-83bf2cc6e115	2026-12-23	21c01cc6-ee96-4dcd-83c2-64871c947d95	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	383285.00	0	invoice	dbf7fb68-21ef-4224-8638-9e61b7057b31	2026-12-23 09:32:07.540853+00	16 bags polybag 31*52; 5 bags poly bag 31*52	SI-43
8db0893e-1a5b-44d4-9e1a-ff1471c52a24	2026-12-23	1f8470e4-7bd0-4a80-bb9a-4bced4d98b8a	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	0	383285.00	invoice	dbf7fb68-21ef-4224-8638-9e61b7057b31	2026-12-23 09:32:07.540853+00	16 bags polybag 31*52; 5 bags poly bag 31*52	SI-43
\.


--
-- Data for Name: page_permissions; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.page_permissions (id, user_id, page_key, can_view, can_create, can_edit, can_approve, granted_by, updated_at) FROM stdin;
\.


--
-- Data for Name: parties; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.parties (id, name, type, category, contact, address, ledger_account_id, opening_balance, created_by, created_at, email, ntn, stn) FROM stdin;
1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	AWAMI DYEING	customer	{}	\N	\N	21c01cc6-ee96-4dcd-83c2-64871c947d95	1630596	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N
6622aa8e-84f7-49e6-a885-370bf0f71839	GONDAL DYEING	customer	{}	\N	\N	a0a21a09-6446-4de1-adfe-3a8ff21ed57b	1252048	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N
67ef9cf6-0e5a-464e-adb3-0badb476a7f0	BHUTTA DYEING	customer	{}	\N	\N	15d11f17-44ee-4a3b-9ace-7fd690a91023	1375684	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N
8ab0c533-557a-4eb2-ad83-66cbb309582d	MUNAWAR INDUSTRIES	customer	{}	\N	\N	85f9697c-6bc7-466e-bc6e-bd62edab7b56	916842	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N
cb109f23-d502-485d-992a-a41ed5da24b9	BLUE HORIZON	customer	{}	\N	\N	e0069fdb-38ed-4475-b4e7-a51af40322ee	980837	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N
ff67951f-a22a-4487-ad34-fae532eb358d	NEKA PAK	customer	{}	\N	\N	460aa95d-1519-4435-b641-3e76f6e0016e	138999	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N
7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	UMER PLASTIC	supplier	{}	\N	\N	9682f10e-5b8d-46d2-99d0-98d8010a7f8d	-810911	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N
3df7c6fc-b219-4436-99c4-4caba186a5ae	ZAK ENTERPRISES	supplier	{}	\N	\N	4ebee95b-f8ec-43c6-be50-5879ecf064e3	-5127640	\N	2026-08-06 21:18:20.995209+00	\N	\N	\N
0fea589d-e163-49b4-9fa6-cdc95867c38b	FORTA	customer	{}	\N	\N	425dc932-ca69-4c03-97fa-b08750e4851a	17900	\N	2026-08-17 21:32:32.707225+00	\N	\N	\N
295c6b52-b21d-4a69-898b-6f0ada645c69	SEDATE	customer	{}	\N	\N	e6a42291-8735-4930-ac69-9669207641a0	151749	\N	2026-08-17 21:32:32.707225+00	\N	\N	\N
7c8ce4e5-42ba-4465-83ef-fa4a208fb5a8	ZUBAIR ENTERPRISE	customer	{}	\N	\N	a5a3e8ce-c000-4e8a-8b0b-bec262abbe32	712824	\N	2026-08-17 21:36:50.502286+00	\N	\N	\N
6765a6ef-fc2b-4543-a143-4795901bb6ee	SKILL SPORTS	customer	{}	\N	\N	b2e3af17-88bf-4aa9-95ed-d58b6d8cb7f9	61000	\N	2026-08-17 21:36:50.502286+00	\N	\N	\N
4118c128-41c0-40fa-9c46-35fbc42d230f	MEHMOOD KARACHI	customer	{}	\N	\N	546958e7-c3e6-415a-ba96-04534550a760	514968	\N	2026-08-17 21:44:51.107649+00	\N	\N	\N
635db2c3-1801-44a6-822a-cf1dbc116223	RS PLASTIC	customer	{}	\N	\N	ee3ed7a5-d2be-425c-9b0b-318c8cf646e6	2762574	\N	2026-08-17 21:48:22.363723+00	\N	\N	\N
4b3d374d-0009-4eb5-bb4d-b91eedba0505	IVAR	customer	{}	\N	\N	d2a9abd2-6f4b-4eeb-85e5-77eb64b3a894	-581250	\N	2026-08-17 21:36:50.502286+00	\N	\N	\N
1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	DANISH SHAKIR	customer	{}	\N	\N	711995c7-e7c2-456b-a80b-85485676ff2d	-275000	\N	2026-08-17 21:36:50.502286+00	\N	\N	\N
258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	Cash Sale	customer	{fabric,polybags}	\N	\N	c601aae0-067b-436a-9008-626e12fedc44	0	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-19 18:20:12.812449+00	\N	\N	\N
c424aef7-e930-4e20-bdb2-cd0d4322ef22	Naeem Printer	supplier	{polybags}	\N	\N	e5de6500-c628-4add-a1ab-a659937feea2	0	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-22 15:32:26.829556+00	\N	\N	\N
3a78e9b2-8973-4c4f-822f-91cbf7b6c253	SAQLAIN SHEIKH	customer	{NULL}	\N	\N	8db3d249-e3fd-4feb-8637-8256201733d6	0	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-23 19:27:04.287546+00	\N	\N	\N
a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	Faraz Sports Hosiery Section	customer	{polybags}	\N	\N	f381c993-3a45-4110-95c4-79702f855f1d	0	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-28 05:42:14.08759+00	\N	\N	\N
15f0a516-f34b-41ce-80df-e21cc0554b9a	FARAZ SPORTS DYEING	customer	{fabric}	\N	\N	f9e568c4-fbb6-4500-a222-1a7a53171d4c	1868978	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-28 07:27:07.207871+00	\N	\N	\N
bb6ec8ae-b1af-4181-90b3-f13405f372a1	WP international	customer	{NULL}	03000600216	\N	50e275b8-01bb-44a7-9443-8cedb5646dd7	0	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 20:43:25.184859+00	\N	\N	\N
aed6df78-869e-4c5d-9444-431d781283cc	Naveel soni	customer	{NULL}	\N	\N	28883430-1e5f-40ab-bf42-f340c229370a	0	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 20:56:43.077537+00	\N	\N	\N
3111713c-9180-42c5-bb7b-17bd672fdd2a	Gulam Cheema plastic	supplier	{NULL}	\N	\N	5fac2769-57db-4f6a-b240-d3dd906158be	0	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 22:20:49.868317+00	\N	\N	\N
8275f744-f561-4852-b850-203de549895c	Hassan Sb KARACHI	customer	{NULL}	\N	\N	690fa205-be66-4b6c-8ea4-3372e54692bc	0	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-06 08:17:38.68556+00	\N	\N	\N
\.


--
-- Data for Name: payments; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.payments (id, payment_date, party_id, direction, amount, method, cash_bank_account_id, linked_invoice_id, notes, status, voided_at, voided_by, created_by, created_at, voucher_no, void_reason, direct_account_id, cheque_no) FROM stdin;
0606e531-b3a8-42ea-9dd8-b1095f273dc3	2026-08-19	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	4000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Evabag advance 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-19 18:20:49.793524+00	CRV-02	\N	\N	\N
e77632ac-65c7-4790-9ca0-de1c3503fa55	2026-09-10	\N	payment	10000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-10 21:30:10.892621+00	CPV-25	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
6cf08db6-0e54-4614-b7ba-4bcd96818ee6	2026-08-20	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	12250	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Eva bag	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-20 11:43:57.640587+00	CRV-04	\N	\N	\N
96eaf76e-7fd5-45b5-8b08-46fc702f79fc	2026-09-10	\N	payment	15000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-10 21:30:39.439197+00	CPV-26	\N	34b3947f-3d7a-4a6e-ad06-74bdfa09d55c	\N
367a2ab9-a2ef-4f13-8c7d-a4003dc8edcf	2026-08-21	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	255681	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Bhutta chq + 90k cash	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-21 10:18:03.994197+00	CPV-01	\N	\N	\N
77b8ac02-2b2b-4e92-86b3-77b3af98e9da	2026-08-21	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	receipt	165681	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-21 10:18:53.336604+00	CRV-06	\N	\N	\N
9a170f71-615a-4bb4-82f2-057752bdf758	2026-08-21	\N	payment	5000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Petrol + tyr	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-21 11:15:45.586701+00	CPV-02	\N	18a17032-5d3c-4f45-8731-7959254e37b0	\N
7fffa7ce-1ead-4480-aa9c-2cb61d65efcd	2026-08-21	\N	payment	20000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-21 11:16:17.512366+00	CPV-03	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
59b07a3a-e38c-4e88-b475-05605d443c35	2026-08-21	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	20000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Advance for flyers	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-21 12:43:16.56232+00	CRV-07	\N	\N	\N
02bd5fdf-9626-458b-ad13-e315a7b4598b	2026-08-21	295c6b52-b21d-4a69-898b-6f0ada645c69	receipt	151750	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-21 12:44:40.829775+00	CRV-08	\N	\N	\N
4d7690cc-cfeb-489d-a897-27e8e8bd520b	2026-08-21	\N	payment	1280	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Leopard	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-21 12:45:27.533876+00	CPV-04	\N	18a17032-5d3c-4f45-8731-7959254e37b0	\N
88ae0e3d-3e33-4180-ad67-8f2c81672c9d	2026-08-21	635db2c3-1801-44a6-822a-cf1dbc116223	receipt	425000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	2 chqs from azlan	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-21 13:47:35.741303+00	CRV-09	\N	\N	\N
fc257527-03a9-42ff-a045-88188b4c703f	2026-08-22	0fea589d-e163-49b4-9fa6-cdc95867c38b	receipt	16000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Cash	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-22 15:13:35.4218+00	CRV-10	\N	\N	\N
736fbd8b-5893-470c-b0ab-b68a78f2c4ab	2026-08-22	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	76400	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Eva bag custmr	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-22 15:15:18.865864+00	CRV-11	\N	\N	\N
696d3a1e-6082-4bc9-8210-bc9839ee0fc3	2026-08-22	c424aef7-e930-4e20-bdb2-cd0d4322ef22	payment	80000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-22 15:32:43.4005+00	CPV-05	\N	\N	\N
86ca34ad-d552-42ed-b605-fae17c0a40e5	2026-08-24	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	payment	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-24 11:30:33.411006+00	CPV-06	\N	\N	\N
45868ffa-3862-4930-8b90-da80f0fd30d3	2026-08-24	\N	payment	5000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Pakages 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-24 11:31:04.828557+00	CPV-07	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
0949fa0d-b2af-46bf-af10-f5063cf3342b	2026-08-24	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	601750	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	3 chqs	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-24 11:32:24.813435+00	CPV-08	\N	\N	\N
39748b0f-1659-4d41-b7df-013d0c6f6b0e	2026-08-24	\N	payment	3000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Saad	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-24 21:57:13.709252+00	CPV-09	\N	18a17032-5d3c-4f45-8731-7959254e37b0	\N
d1bd5898-71c6-4e13-a705-4fb22cd1c881	2026-08-24	\N	payment	1000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Hospital 	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-08-24 21:57:29.308047+00	CPV-10	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
b526462e-255f-486e-b328-84393c70023e	2026-08-24	635db2c3-1801-44a6-822a-cf1dbc116223	receipt	450000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	2 chq	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-24 21:57:55.935485+00	CRV-12	\N	\N	\N
8f295cd1-b046-4b33-8052-01a425c41caf	2026-08-26	\N	payment	4000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Kfc	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-26 22:10:20.325229+00	CPV-11	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
ddf5f5f8-92b5-4acb-89bc-b3880d0d44a5	2026-08-28	635db2c3-1801-44a6-822a-cf1dbc116223	receipt	128000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-28 11:52:44.909682+00	CRV-13	\N	\N	\N
47018382-4c0d-4cb0-883a-9cded84fbbe5	2026-08-28	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	payment	100000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Cash	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-28 11:53:01.469242+00	CPV-12	\N	\N	\N
a6bf24af-4103-413b-ae67-b54994c30498	2026-08-29	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	5890	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-29 09:11:14.328282+00	CRV-14	\N	\N	\N
db3ed82e-b2ef-431e-8415-e5a0a8511017	2026-08-31	\N	payment	3500	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Petrol 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 22:20:01.386174+00	CPV-13	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
c50e98d7-7afc-4224-8e14-339951851397	2026-08-31	3111713c-9180-42c5-bb7b-17bd672fdd2a	payment	35322	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 22:21:28.502549+00	CPV-14	\N	\N	\N
44a14eeb-53d7-47ab-8957-e5069caea1f4	2026-08-31	\N	payment	6000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Token	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 22:21:50.564117+00	CPV-15	\N	04c19961-b817-440f-a92f-492ea308ea29	\N
81ef3436-7625-415c-810c-ea8e43f7114c	2026-08-31	\N	payment	5000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 22:22:30.800112+00	CPV-16	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
118e4a88-404d-4106-867f-e23460a63306	2026-08-31	\N	payment	2000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Zamzam rap	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-08-31 22:24:27.492298+00	CPV-17	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
f36a2121-4bad-4ebe-af74-659a30938640	2026-09-01	295c6b52-b21d-4a69-898b-6f0ada645c69	receipt	94700	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Last bill clear	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-01 12:23:14.039783+00	CRV-15	\N	\N	\N
db0634af-8e1c-4d42-8d76-13f0b0a7cee3	2026-09-01	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	47000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Flyers advance 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-01 14:20:45.772327+00	CRV-16	\N	\N	\N
1ee0f191-23db-4f41-a86e-8a61fd541a1b	2026-09-01	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	5000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Advance 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-01 14:21:35.473086+00	CRV-17	\N	\N	\N
422530be-af65-4382-b239-c71afc08903b	2026-09-06	635db2c3-1801-44a6-822a-cf1dbc116223	receipt	450000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-06 12:12:40.72685+00	CRV-18	\N	\N	\N
cf658a14-421d-46d3-b34f-40efb8371c54	2026-09-06	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	450000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-06 12:13:06.058718+00	CPV-18	\N	\N	\N
4474de72-e089-4da5-a45b-9f71fc2466bf	2026-09-06	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	37000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-06 12:13:48.133335+00	CPV-19	\N	\N	\N
ef072fe2-989e-4d16-8536-ee03c151a8d9	2026-09-06	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	200000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-06 12:14:09.64593+00	CPV-20	\N	\N	\N
214cfbad-d451-4017-9f9a-00f8b1b1c665	2026-09-08	bb6ec8ae-b1af-4181-90b3-f13405f372a1	receipt	85000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-08 09:59:17.804426+00	CRV-19	\N	\N	\N
3627fdf4-a36b-424d-b229-a6936cae4692	2026-09-08	aed6df78-869e-4c5d-9444-431d781283cc	receipt	43000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Js bnk chq	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-08 12:03:37.902032+00	CRV-20	\N	\N	\N
3b4ff5f6-7c06-4d22-a71a-ca0afe98ce88	2026-09-08	\N	payment	25000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Lhr+petrol 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-08 20:44:31.729425+00	CPV-21	\N	04c19961-b817-440f-a92f-492ea308ea29	\N
bfca1fc3-3dc8-4949-ba63-68c0d00a2bd8	2026-09-09	\N	payment	10000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Ad	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-09 22:02:04.382713+00	CPV-22	\N	1aea2139-d6a1-4581-b421-04dee3bb2234	\N
3402078b-d0d5-4a1a-994a-a7030d7e54de	2026-09-09	\N	payment	20000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Maa g	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-09 22:02:34.857983+00	CPV-23	\N	1aea2139-d6a1-4581-b421-04dee3bb2234	\N
b9f3674f-7ddf-476d-aaae-1858c0510d55	2026-09-10	4b3d374d-0009-4eb5-bb4d-b91eedba0505	receipt	781050	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-10 21:28:50.408502+00	CRV-21	\N	\N	\N
8cf7dedc-5d48-49b4-a144-c55a58af4af0	2026-09-10	c424aef7-e930-4e20-bdb2-cd0d4322ef22	payment	50000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-10 21:29:40.414794+00	CPV-24	\N	\N	\N
9d84cebe-b462-44fb-b989-0258b35d39e3	2026-09-14	ff67951f-a22a-4487-ad34-fae532eb358d	receipt	100000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-14 21:35:36.868656+00	CRV-22	\N	\N	\N
50627880-a028-4180-b1c2-2d12481eb983	2026-09-14	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	100000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Neka pak chq	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-14 21:36:00.716429+00	CPV-27	\N	\N	\N
10ea2c3b-db0e-41aa-a23a-70989bbced24	2026-09-14	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	34000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-14 21:36:45.116372+00	CRV-23	\N	\N	\N
04e1dd6f-2898-445a-a265-ed904b6142c7	2026-09-14	c424aef7-e930-4e20-bdb2-cd0d4322ef22	payment	30000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-14 21:37:04.555348+00	CPV-28	\N	\N	\N
5c4f8384-0272-42b4-9890-979bdcc5086a	2026-09-14	c424aef7-e930-4e20-bdb2-cd0d4322ef22	payment	50000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-14 21:37:20.466786+00	CPV-29	\N	\N	\N
524eb439-dae2-421e-b0be-1fab339d3b73	2026-09-14	\N	payment	10000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Tyre+fuel	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-14 21:38:08.973414+00	CPV-30	\N	18a17032-5d3c-4f45-8731-7959254e37b0	\N
6320ba04-b023-496a-ac9e-85ca0cce5c38	2026-09-20	\N	payment	45000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Bumper,lights,paint 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-20 22:01:15.228064+00	CPV-31	\N	04c19961-b817-440f-a92f-492ea308ea29	\N
decc482e-cf9d-4850-bef6-039e97f2e384	2026-09-20	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	receipt	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Online 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-20 22:02:02.443542+00	CRV-24	\N	\N	\N
c04c8d9b-52bc-4764-9370-64083d62812c	2026-09-20	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Online	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-20 22:02:34.259082+00	CPV-32	\N	\N	\N
1776c102-fad0-426f-b7ba-e020730ca7b3	2026-09-20	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	500000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	5 lakh. Second week of sep	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-20 22:03:50.809097+00	CPV-33	\N	\N	\N
ef06eaed-7569-4ae5-9c0e-efdddef5d8fa	2026-09-20	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	61000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Karachi fabric	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-09-20 22:08:17.890724+00	CRV-25	\N	\N	\N
24336704-a0af-4092-862a-60e080dd227a	2026-10-01	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	receipt	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Invoice chq (30/09/26)	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-01 06:44:25.972034+00	CRV-26	\N	\N	\N
0a390c6d-482b-4567-b089-d196db436e7b	2026-10-01	8ab0c533-557a-4eb2-ad83-66cbb309582d	receipt	884755	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	2chqs	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-01 06:46:34.630516+00	CRV-27	\N	\N	\N
44d751de-5962-499f-9444-ef8325296ea0	2026-10-01	1a2ad29f-f058-453a-bf99-e9e1d1dbdc7f	receipt	277200	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Online rec	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-01 06:47:49.568993+00	CRV-28	\N	\N	\N
717e6b2c-c6b0-41e1-a400-437f4493f875	2026-10-01	3111713c-9180-42c5-bb7b-17bd672fdd2a	payment	239126	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Azlan ky mall ki payment 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-01 06:49:10.673184+00	CPV-34	\N	\N	\N
c10ed831-e00c-49d9-84fe-195ee4f9908b	2026-07-21	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	receipt	552272	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq rec 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-03 09:31:12.59655+00	CRV-29	\N	\N	\N
9c29544a-822d-4b0f-bce4-001a8cd1eaf8	2026-10-03	\N	payment	10000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Pizza	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-03 11:08:07.284033+00	CPV-35	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
b81d72a3-3b3e-4140-8ce0-09a5cd9f06f5	2026-10-03	\N	payment	3000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Risty wli ko	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-03 11:08:44.204729+00	CPV-36	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
65d5bde1-6059-4a1b-8d84-fd921380259b	2026-10-11	15f0a516-f34b-41ce-80df-e21cc0554b9a	receipt	600000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq HMB	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-05 12:14:22.283623+00	CRV-30	\N	\N	\N
48e9f313-ddf1-4819-bc65-6eb1f85d3088	2026-10-18	15f0a516-f34b-41ce-80df-e21cc0554b9a	receipt	600000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq HMB	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-05 12:14:46.668759+00	CRV-31	\N	\N	\N
5834f7e1-603d-4fde-99f8-0449381a17d4	2026-10-07	8275f744-f561-4852-b850-203de549895c	receipt	105000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Online Advance Rec	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-07 05:52:54.650616+00	CRV-32	\N	\N	\N
99011bf1-f440-44cb-bed1-f4060d4dd567	2026-10-07	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	receipt	567208	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq rec	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-07 06:13:31.114228+00	CRV-33	\N	\N	\N
2d888a93-f31c-4753-a5ef-739715534a8f	2026-10-12	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	1200000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Faraz sports chq	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-12 18:50:10.400325+00	CPV-37	\N	\N	\N
bc60970b-83f7-4242-994a-305591990056	2026-10-12	7eb5eb63-c1d3-4ed9-bf13-696b45397a3a	payment	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Cash	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-12 18:50:50.705511+00	CPV-38	\N	\N	\N
78b9f1ab-439d-43da-945e-50bf32be95ea	2026-09-01	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	125000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:34:32.969769+00	CPV-39	\N	\N	\N
9de4dfc2-2904-4d05-a5cb-831d08af1f13	2026-09-10	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	200000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Mazhar Iqbal	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:35:17.411365+00	CPV-40	\N	\N	\N
0027bd33-bcd5-4e52-86b1-a4e8efbc87ca	2026-09-26	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	8500	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Mazdori	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:35:42.869021+00	CPV-41	\N	\N	\N
9bbf7f6d-f8f4-4ecd-97f7-e41279e06b27	2026-09-30	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	From Awami	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:36:14.957704+00	CPV-42	\N	\N	\N
0d07524f-73a4-4fab-9e87-f62e876a7acd	2026-09-29	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	884755	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	From Munawar	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:36:41.567979+00	CPV-43	\N	\N	\N
52b7632f-7e48-44c6-89ca-c022810bd0ef	2026-09-30	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	150000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Shahid hussain	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:37:10.935469+00	CPV-44	\N	\N	\N
b57a4309-2442-4a19-9e85-7386bae5b178	2026-10-10	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	140000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Faraz Hosiery 100000+40000	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:37:42.397371+00	CPV-45	\N	\N	\N
03ffac23-c947-4b8a-bcf6-1409e40afed5	2026-10-06	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	150000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq from Ghumman	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:38:03.905329+00	CPV-46	\N	\N	\N
03f8f875-0301-4de5-9db0-39468b3572ec	2026-09-05	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	147000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Cash Paid	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:38:23.724417+00	CPV-47	\N	\N	\N
b24c34cd-405c-4ee5-bbaa-2775d52a95e6	2026-10-13	3df7c6fc-b219-4436-99c4-4caba186a5ae	payment	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	From Awami	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-12 19:38:47.056366+00	CPV-48	\N	\N	\N
93299a0d-05ce-448b-ac03-93aa5c8724e0	2026-10-12	\N	payment	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Ghar pa lgy 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-12 19:42:16.886602+00	CPV-49	\N	1aea2139-d6a1-4581-b421-04dee3bb2234	\N
da63ae71-c4a0-42a6-83f0-adc6256c1d7f	2026-10-12	\N	payment	200000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Shadi ky mamlat	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-12 19:43:04.294678+00	CPV-50	\N	1aea2139-d6a1-4581-b421-04dee3bb2234	\N
9264bdf8-23a7-4aa0-b4ce-5aff255d65e5	2026-10-12	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	receipt	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Invoice chq	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-12 19:47:16.798833+00	CRV-35	\N	\N	\N
734ec97e-4a56-4675-8e94-82eac625c3e8	2026-11-10	\N	payment	15000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Petrol 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-10 18:22:09.425469+00	CPV-57	\N	04c19961-b817-440f-a92f-492ea308ea29	\N
7a8d7b78-8543-4d79-8ddf-70c1aba3d1b2	2026-11-25	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	receipt	200000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Online rec	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-25 08:23:04.697036+00	CRV-44	\N	\N	\N
91dac65b-1389-4dfb-b7c0-c23d95e910dd	2026-10-16	\N	payment	350000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Ghr pa lga 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-16 20:09:49.32456+00	CPV-52	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
63537d92-7d8e-49e6-a256-264848d14416	2026-10-16	\N	payment	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Mama ko dia shadi ka lia 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-10-16 20:10:26.204061+00	CPV-53	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
b86e8225-d894-4486-8c13-b921ebe62a72	2026-10-29	a24d7d03-9ff9-43ec-8d90-d864f1f53e7c	receipt	100000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq Rec Shahid Javed Sports 	posted	\N	\N	3b485a4c-5dcb-4a33-885c-7a9f62427783	2026-10-29 20:55:20.469329+00	CRV-36	\N	\N	\N
03afb003-2e5a-4804-b8ee-c0a9bc26d245	2026-11-05	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	receipt	170163	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq rec	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-05 19:23:37.01685+00	CRV-37	\N	\N	\N
773178a6-9797-4a50-b3b8-fd845010994c	2026-11-05	\N	payment	15000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Petrol/bike sai krai /zamzam	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-05 19:24:23.496519+00	CPV-54	\N	5a6b672c-cf6a-40ed-96d6-1c683bf71b65	\N
db1c1be9-d9fe-40ce-b7a0-040b479ec5fb	2026-11-05	\N	payment	5000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Zyba	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-05 19:26:46.286593+00	CPV-55	\N	c1279a3f-8815-4485-b393-96778ef5a521	\N
220429f4-70d2-40f1-9af3-82c30d7c18b9	2026-11-01	cb109f23-d502-485d-992a-a41ed5da24b9	receipt	228754	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Online payment 	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-08 21:20:55.855625+00	CRV-38	\N	\N	\N
1bc659af-10f8-4d82-819f-4128c1b03157	2026-10-31	635db2c3-1801-44a6-822a-cf1dbc116223	receipt	1717094	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-08 21:28:44.827323+00	CRV-39	\N	\N	\N
5c51c43c-bc41-40d2-ae82-3393ee1e7c31	2026-11-08	258e6e99-919e-4ec0-aab5-4d8cd36fa1b7	receipt	69735	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-08 21:31:27.192631+00	CRV-40	\N	\N	\N
d2ed7e89-2b72-4428-b2b3-f3bfff46bd60	2026-11-08	7c8ce4e5-42ba-4465-83ef-fa4a208fb5a8	receipt	200000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-08 21:32:05.242698+00	CRV-41	\N	\N	\N
acaf6284-1218-4fb7-9085-936e3b615118	2026-11-08	8275f744-f561-4852-b850-203de549895c	receipt	96400	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-08 21:32:31.258456+00	CRV-42	\N	\N	\N
5c7e6d3b-b3de-4aa8-9a02-71498a713a5c	2026-11-08	bb6ec8ae-b1af-4181-90b3-f13405f372a1	receipt	23500	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	\N	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-08 21:44:54.662433+00	CRV-43	\N	\N	\N
2d5a7fb6-53af-48ad-8c9d-5d38d19ea822	2026-11-10	\N	payment	20000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Adeel,guriya,zaiba	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-11-10 18:21:42.674066+00	CPV-56	\N	c1279a3f-8815-4485-b393-96778ef5a521	\N
9d2b2538-9c9c-4076-846d-c1b610b9eede	2026-11-25	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	receipt	200000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Online	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-12-07 08:16:44.141579+00	CRV-45	\N	\N	\N
de454449-d88b-45da-afd3-fd01bea55c4b	2026-12-07	1cbc3bf5-99fb-4e0f-98a6-7ab4ba1a85ac	receipt	300000	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Invoice chq	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-12-07 08:17:43.11353+00	CRV-46	\N	\N	\N
5026f5d1-0e18-4e96-90cc-03084d1b3698	2026-12-21	67ef9cf6-0e5a-464e-adb3-0badb476a7f0	receipt	305375	cash	46ff676e-30cb-49e1-901b-f714a0c05ed1	\N	Chq rec	posted	\N	\N	e7399901-e484-46a3-95dc-60bc308f5426	2026-12-21 15:57:11.572018+00	CRV-47	\N	\N	\N
\.


--
-- Data for Name: profiles; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.profiles (id, username, full_name, is_admin, active, created_at, last_login) FROM stdin;
3b485a4c-5dcb-4a33-885c-7a9f62427783	admin	Admin	t	t	2026-08-02 21:45:25.915937+00	\N
9bf3e37d-563c-4521-b422-213316589ff2	saad	Saad Islam Butt	t	t	2026-08-02 21:45:25.915937+00	\N
ce3edee6-abf3-4b6a-ad56-e0949e727b0a	hammad	Hammad Islam Butt	t	t	2026-08-02 21:45:25.915937+00	\N
e7399901-e484-46a3-95dc-60bc308f5426	faraz	Faraz Islam Butt	t	t	2026-08-02 21:45:25.915937+00	\N
\.


--
-- Data for Name: stock_movements; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.stock_movements (id, item_id, movement_date, quantity_in, quantity_out, unit, reference_type, reference_id, created_at) FROM stdin;
307e2bdb-5ae1-4a88-8d3c-acc5665520cd	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-31	0	3630.659	KG	sale_bill	a96bf594-c669-4c72-8229-2cc01fe93c6f	2026-11-08 21:43:15.695751+00
4b0c7ef3-6b60-4136-8064-b8f433b74276	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-11-18	0	293.4	KG	sale_bill	53c373b2-40af-4635-85b4-6eb866d4c634	2026-11-19 19:34:37.098408+00
ee43a43c-88ed-4cdb-b372-0e5a0ad413cd	bc16062b-8939-428a-8872-7a6d4313be26	2026-08-28	0	30	KG	sale_bill	2af26f0a-2772-4fbf-ada3-7fd24f412095	2026-08-28 05:44:42.006853+00
16347a6a-f024-4312-b912-8c36571c9479	495d1db9-95b6-4be4-9268-226a56554d7a	2026-08-31	0	1600	PCS	sale_bill	42d4600a-20e0-4681-907a-42e33861d4bc	2026-08-31 20:49:09.925778+00
23f9e9c6-da96-4035-a742-127df50e011a	f2fd52a8-be5e-469d-970a-4e53f9925494	2026-08-31	0	3	PCS	sale_bill	42d4600a-20e0-4681-907a-42e33861d4bc	2026-08-31 20:49:09.925778+00
1c688a69-b5d4-496d-9432-462f0a57732b	9183c9b2-6fd5-4057-a8aa-b5e264312127	2026-08-31	0	1200	PCS	sale_bill	eb802a96-5a6e-4945-9a9e-b4e136711362	2026-08-31 20:58:35.690412+00
673ed0dd-7733-43da-92aa-1732be55c671	f2fd52a8-be5e-469d-970a-4e53f9925494	2026-08-31	0	1	PCS	sale_bill	eb802a96-5a6e-4945-9a9e-b4e136711362	2026-08-31 20:58:35.690412+00
ee9d0a80-2102-4eb9-af97-0d969b890301	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-02	0	58.35	KG	sale_bill	2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	2026-09-02 12:51:52.364096+00
11c651a7-bf97-440a-afdc-230d423019ca	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-02	0	151.7	KG	sale_bill	2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	2026-09-02 12:51:52.364096+00
bc28f003-2686-453a-99ef-7fb75ed9063e	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-02	0	120	KG	sale_bill	2d3bc56f-bc06-485c-bb04-5e7c3e84d9b6	2026-09-02 12:51:52.364096+00
e0e98012-ce7b-4914-9f7d-a5473e9f97f3	bc16062b-8939-428a-8872-7a6d4313be26	2026-09-02	0	60	KG	sale_bill	12f790cb-3295-41cd-b7b3-bc4c449d236f	2026-09-02 16:10:23.889506+00
387682c7-5fc0-4f06-8b75-7752c1436646	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-07	0	298.35	KG	sale_bill	f2e7eca9-ca09-4c2e-be49-ae68b89ce3e1	2026-09-07 12:40:04.318027+00
f616bc97-2f82-46d9-bdb3-58195796a647	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-07	0	85.7	KG	sale_bill	f2e7eca9-ca09-4c2e-be49-ae68b89ce3e1	2026-09-07 12:40:04.318027+00
39280341-93d4-48b6-a6ff-d6b4f05b5950	89acf469-10bd-48f9-bcd1-24497e4cf3b3	2026-09-07	0	304.3	KG	sale_bill	800635de-c64c-4384-b623-201051c0b016	2026-09-07 21:30:52.696744+00
b844f554-8599-410b-bb50-6daa907ae53c	89acf469-10bd-48f9-bcd1-24497e4cf3b3	2026-09-07	0	171.5	KG	sale_bill	800635de-c64c-4384-b623-201051c0b016	2026-09-07 21:30:52.696744+00
d92b861f-2189-46b1-a08a-b3d868e29363	89acf469-10bd-48f9-bcd1-24497e4cf3b3	2026-09-07	0	158.4	KG	sale_bill	800635de-c64c-4384-b623-201051c0b016	2026-09-07 21:30:52.696744+00
d7f2c142-352c-4dab-93c6-baa24197f4e0	89acf469-10bd-48f9-bcd1-24497e4cf3b3	2026-09-07	0	111	KG	sale_bill	800635de-c64c-4384-b623-201051c0b016	2026-09-07 21:30:52.696744+00
da0c2c64-bc28-4ef5-9a92-7fbfd5918b5f	89acf469-10bd-48f9-bcd1-24497e4cf3b3	2026-09-07	0	133.7	KG	sale_bill	800635de-c64c-4384-b623-201051c0b016	2026-09-07 21:30:52.696744+00
344b1c26-e25a-4399-9048-b2a0520509e9	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-17	0	1498.8	KG	sale_bill	7a7537f6-a64d-42c9-8750-94b1073e5ba0	2026-09-17 20:25:18.668004+00
c9cbe663-faac-4088-af06-0aa9f5b45213	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-17	0	140.95	KG	sale_bill	7a7537f6-a64d-42c9-8750-94b1073e5ba0	2026-09-17 20:25:18.668004+00
a3efc779-7220-40de-8507-0119ef13f0fd	9307a034-5509-4f0c-9674-d948f7cd7ece	2026-09-18	0	24.4	KG	sale_bill	e7396391-efd6-47b4-98e0-2c21e0e6b134	2026-09-18 07:05:08.578128+00
d30ac5d6-9ab5-420d-bfaa-661eda4a3e4f	bc16062b-8939-428a-8872-7a6d4313be26	2026-09-19	0	38	KG	sale_bill	e8d8525c-05dc-4be9-b34f-4215739127d1	2026-09-21 05:43:25.929323+00
a1015f35-8d78-4104-9f19-5113806368fc	bc16062b-8939-428a-8872-7a6d4313be26	2026-09-21	38	0	KG	void	e8d8525c-05dc-4be9-b34f-4215739127d1	2026-09-21 05:45:04.886335+00
8766a7d2-367e-4fc5-9c3b-91bd23672844	bc16062b-8939-428a-8872-7a6d4313be26	2026-09-19	0	30	KG	sale_bill	2af7d047-2bf3-4ca9-a2cc-54de244fb80f	2026-09-21 05:46:40.40321+00
f207a34e-f7ac-419f-957d-6ad92b77f89c	bc16062b-8939-428a-8872-7a6d4313be26	2026-09-19	0	30	KG	sale_bill	2af7d047-2bf3-4ca9-a2cc-54de244fb80f	2026-09-21 05:46:40.40321+00
109948e9-0808-4151-85aa-9e4a6df0ebe0	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-21	0	302.4	KG	sale_bill	0f3c00aa-1ed9-4cf7-b922-f4742b83352b	2026-09-21 07:29:09.27207+00
5dccddea-dc6c-4afc-a175-ab2ca623c720	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-21	0	153.1	KG	sale_bill	0f3c00aa-1ed9-4cf7-b922-f4742b83352b	2026-09-21 07:29:09.27207+00
7fb81eed-e622-49e4-b8e1-1f768adfb2e1	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-15	0	274.85	KG	sale_bill	ce232888-9819-4d54-9640-cce5c9095487	2026-09-22 12:19:35.670979+00
1e168770-089a-42d3-81b8-73a088aabf28	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-15	0	259.65	KG	sale_bill	ce232888-9819-4d54-9640-cce5c9095487	2026-09-22 12:19:35.670979+00
ae762cec-a34a-4042-80a4-3037d4d65597	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	0	202.8	KG	sale_bill	a749df9c-ef18-4b8f-87be-68a4800f88fd	2026-09-26 08:56:55.899301+00
4830ee91-50c0-46e6-a208-fb4b553730c4	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	0	204.85	KG	sale_bill	a749df9c-ef18-4b8f-87be-68a4800f88fd	2026-09-26 08:56:55.899301+00
1961a701-6718-4453-827b-e8f7480cd622	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	0	216.65	KG	sale_bill	a749df9c-ef18-4b8f-87be-68a4800f88fd	2026-09-26 08:56:55.899301+00
2bcf9c3b-5ca5-4ff9-bb49-928ce45cbb7a	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	85.7	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
0b99c803-b8db-428e-9304-6844f3e83b03	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	298.35	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
1a4f823f-602f-4759-a1b6-161d03b7d179	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	302.4	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
936687f5-a7e3-4cd2-be09-a6e1644af06b	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	153.1	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
45441594-0ac8-42d0-9d49-1c56738eab59	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	58.35	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
7709b400-4cbe-4cdc-9d96-e56e5e19efc0	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	114.75	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
75861def-f113-46e4-ae0e-97ac558fb55b	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	131.7	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
824685d3-cf0e-49ce-8aac-722a53771e92	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	125	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
feb0b00b-28f6-4995-84ea-76c0f534430f	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	2289.75	0	PCS	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
1492ff7c-db8d-4893-9faa-b740b5632094	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	28.4	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
6efe64c0-d5d5-4795-8b8d-508d894f9bfe	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	82.15	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
a30ecbf6-d3b3-4992-aa07-fb8c7e023d93	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	25	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
d8b808af-e421-4749-b7e2-b098c151efa0	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	266.4	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
f810bf44-a743-4705-ae7e-56bca0d2ad9e	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	23.35	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
d7cb10f4-77fc-4f38-ba61-d9725bb7e5cb	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	251.6	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
039b3721-b93f-46e5-9b89-6194e3516e07	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	398.05	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
9892be2c-9f33-483a-a034-896e2471d663	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	25	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
b4a6df87-bb65-457e-995c-1cff2bd86ead	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	59.35	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
4a01b8ef-c010-4df5-83b7-611d0c3972c2	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	189.05	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
23d22e70-ce08-4bae-b6a6-cd400e3c113b	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	556.25	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
fb4a2dfa-21e4-4376-b0e1-4e4e3aa68745	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	227.95	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
9b01ccf9-7f92-4534-b600-b2be768268cf	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	32.95	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
65726919-6b77-4bf2-ae09-89687624017a	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	104.6	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
14b10e5a-24a1-441f-9658-22937d400f48	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	267	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
d6ee1f78-b552-43d2-86e0-dfa198cc5887	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	267	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
41b9c773-9ed3-43d7-828c-15c5434b30b9	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	237.6	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
63e86a6f-e68d-41ab-96b4-5b84f710e705	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	32.18	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
ffc4d473-54d4-4afd-8f5e-a49387231629	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	28.64	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
2ca33f94-9680-49a2-97ff-7fb114c95a4e	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	266.75	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
4bce3104-b574-4661-a2b2-0bbd1da9b6b7	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	534.5	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
fdd43bcc-dc68-4ec0-816c-1d1e4923af6e	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	90.2	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
65c77e89-6ca2-4769-b0d3-529f5faf8b2e	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	624.3	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
6d2e5207-fdf9-441d-822a-e6fd8805cd54	8a11c81c-6a26-4195-bad5-80128627036c	2026-09-26	68	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
c4d73762-2636-4277-bb4a-4bbc01f95bdf	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-09-26	516.2	0	KG	purchase_bill	2738c25c-2776-4ac6-aee9-e950be2af492	2026-09-26 18:03:55.0395+00
256bca26-8051-479e-b70b-b6c444d2564a	d29e3283-803e-4355-9a53-2c7f5cf56cbc	2026-09-28	0	48.3	KG	sale_bill	453f14e6-1e88-4c77-aebd-dee792330555	2026-09-28 08:47:43.120572+00
d11cde73-8a8d-402a-90f8-6d7b4c6ff974	d29e3283-803e-4355-9a53-2c7f5cf56cbc	2026-09-28	0	41.7	KG	sale_bill	453f14e6-1e88-4c77-aebd-dee792330555	2026-09-28 08:47:43.120572+00
d3c636e6-e7d0-403b-9f0b-ce35d9175060	d29e3283-803e-4355-9a53-2c7f5cf56cbc	2026-09-28	0	73.2	KG	sale_bill	453f14e6-1e88-4c77-aebd-dee792330555	2026-09-28 08:47:43.120572+00
45d3b3b9-77a1-4ef5-8819-eeaa0d96c340	d29e3283-803e-4355-9a53-2c7f5cf56cbc	2026-09-28	0	27.9	KG	sale_bill	453f14e6-1e88-4c77-aebd-dee792330555	2026-09-28 08:47:43.120572+00
faad63d8-9f23-4df3-a92b-89b29222e54a	d29e3283-803e-4355-9a53-2c7f5cf56cbc	2026-09-28	0	40.5	KG	sale_bill	453f14e6-1e88-4c77-aebd-dee792330555	2026-09-28 08:47:43.120572+00
74b335c9-818d-4068-96a1-1a9027f2d712	d29e3283-803e-4355-9a53-2c7f5cf56cbc	2026-09-28	0	44.5	KG	sale_bill	453f14e6-1e88-4c77-aebd-dee792330555	2026-09-28 08:47:43.120572+00
dd7985c9-a35b-4117-bdcf-765ba69c1ddd	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-02	0	62.9	KG	sale_bill	56cdac16-2d7b-483c-ac61-8d5028a6fa30	2026-10-02 12:26:26.183905+00
d1a1e34f-9615-441d-a185-01c002c8590b	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-08-21	0	266.75	KG	sale_bill	700fe1c6-a583-447a-8d65-26aed64242b4	2026-10-03 09:33:05.017507+00
f1d7d329-ec4a-4bcf-8aff-8946a276999e	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-05	0	114.75	KG	sale_bill	585413ae-363f-461b-b1fe-7a67eb724cfd	2026-10-05 11:18:49.186493+00
e8b5788f-764a-4ae2-88ec-904c405eeed1	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-05	0	333.8	KG	sale_bill	585413ae-363f-461b-b1fe-7a67eb724cfd	2026-10-05 11:18:49.186493+00
dece720c-39ae-4aad-b1c6-ee97ba0d1229	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-05	0	566.2	KG	sale_bill	585413ae-363f-461b-b1fe-7a67eb724cfd	2026-10-05 11:18:49.186493+00
35c71461-90b2-4a8a-b9e2-c7736ad2e6f6	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-05	0	155.75	KG	sale_bill	585413ae-363f-461b-b1fe-7a67eb724cfd	2026-10-05 11:18:49.186493+00
66ff0d8e-374d-4326-b1f0-3cb402c6b13d	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-05	0	583.45	KG	sale_bill	585413ae-363f-461b-b1fe-7a67eb724cfd	2026-10-05 11:18:49.186493+00
eefd49d4-2fa1-4550-9d9e-36a2ff679cda	964f8d13-6368-4a80-9baf-5a113707aa96	2026-10-06	0	25	KG	sale_bill	f7dd082e-f271-4b1e-a07a-e59e601c721f	2026-10-06 08:23:00.955453+00
06d10784-dde0-446a-8e36-6b97077a008a	964f8d13-6368-4a80-9baf-5a113707aa96	2026-10-06	0	25	KG	sale_bill	f7dd082e-f271-4b1e-a07a-e59e601c721f	2026-10-06 08:23:00.955453+00
0824914b-b140-460e-a412-b4afe9c13e5d	964f8d13-6368-4a80-9baf-5a113707aa96	2026-10-06	0	25	KG	sale_bill	f7dd082e-f271-4b1e-a07a-e59e601c721f	2026-10-06 08:23:00.955453+00
fe3466e3-79ef-42d4-b3bc-38b5531eb65c	964f8d13-6368-4a80-9baf-5a113707aa96	2026-10-06	0	25	KG	sale_bill	f7dd082e-f271-4b1e-a07a-e59e601c721f	2026-10-06 08:23:00.955453+00
420eb226-b249-4a62-82bd-f8e0787bb638	5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	2026-10-06	0	25	KG	sale_bill	f7dd082e-f271-4b1e-a07a-e59e601c721f	2026-10-06 08:23:00.955453+00
c2585bc4-4306-4378-a2a9-20a07802def8	5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	2026-10-06	0	25	KG	sale_bill	f7dd082e-f271-4b1e-a07a-e59e601c721f	2026-10-06 08:23:00.955453+00
a36f0b48-e873-4c89-acd5-01e96a1bc764	bc16062b-8939-428a-8872-7a6d4313be26	2026-10-08	0	30	KG	sale_bill	dc0487f4-a0f1-4ed3-9409-638ce3dc660d	2026-10-11 22:39:31.870831+00
9b946f48-b496-4f52-aec0-00604332727e	bc16062b-8939-428a-8872-7a6d4313be26	2026-10-08	0	60	PCS	sale_bill	dc0487f4-a0f1-4ed3-9409-638ce3dc660d	2026-10-11 22:39:31.870831+00
d731f700-049b-484c-972a-5926d89ab40f	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-12	0	310.9	KG	sale_bill	89e4be8e-07a0-4c6f-b6fb-63c3c08111d9	2026-10-12 19:00:38.935085+00
ec1be1b5-7ec1-462a-9322-a3e54d2b2750	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-12	0	109.6	KG	sale_bill	89e4be8e-07a0-4c6f-b6fb-63c3c08111d9	2026-10-12 19:00:38.935085+00
64259621-4619-4dbf-8cd3-fc6934ce6d10	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-14	0	57.5	KG	sale_bill	19aa0891-41b1-486f-a91a-9905a9fe4377	2026-10-14 11:42:47.976772+00
a4005bb7-47ad-45cd-b95c-95807a898525	9183c9b2-6fd5-4057-a8aa-b5e264312127	2026-10-14	0	130	PCS	sale_bill	19aa0891-41b1-486f-a91a-9905a9fe4377	2026-10-14 11:42:47.976772+00
c4cd17f5-5be9-447d-b463-d64bab11d113	9183c9b2-6fd5-4057-a8aa-b5e264312127	2026-10-14	0	190	PCS	sale_bill	19aa0891-41b1-486f-a91a-9905a9fe4377	2026-10-14 11:42:47.976772+00
d240c243-b7ee-4ac6-b6cf-47fcdd010c0f	9183c9b2-6fd5-4057-a8aa-b5e264312127	2026-10-14	0	315	PCS	sale_bill	19aa0891-41b1-486f-a91a-9905a9fe4377	2026-10-14 11:42:47.976772+00
60b10f04-b21c-40a8-8309-a53e22454ef3	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-14	0	2	KG	sale_bill	19aa0891-41b1-486f-a91a-9905a9fe4377	2026-10-14 11:42:47.976772+00
ce3dab39-c989-4aeb-a01b-4d46a07489bd	bc16062b-8939-428a-8872-7a6d4313be26	2026-10-16	0	7200	PCS	sale_bill	f5b7e06f-e420-485c-9e70-d931f4ad369b	2026-10-16 21:26:13.157481+00
b67453b3-6e74-44ca-927c-633bc8924cb3	bc16062b-8939-428a-8872-7a6d4313be26	2026-10-16	0	6700	PCS	sale_bill	f5b7e06f-e420-485c-9e70-d931f4ad369b	2026-10-16 21:26:13.157481+00
cab5719a-a083-479e-aaff-0a2833f4e324	bc16062b-8939-428a-8872-7a6d4313be26	2026-10-19	0	30	KG	sale_bill	5317b669-4397-49db-9601-fc8659b39ded	2026-10-22 06:32:27.677955+00
fffa9f43-46b5-45b1-bf6c-4fccf0f7d868	bc16062b-8939-428a-8872-7a6d4313be26	2026-10-19	0	60	KG	sale_bill	5317b669-4397-49db-9601-fc8659b39ded	2026-10-22 06:32:27.677955+00
c4eca09a-81e8-4e04-9f92-a3ce77b1d286	bc16062b-8939-428a-8872-7a6d4313be26	2026-10-19	0	60	KG	sale_bill	5317b669-4397-49db-9601-fc8659b39ded	2026-10-22 06:32:27.677955+00
585f850e-d53f-4889-bf2e-0dcc1b522e10	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-19	0	532.5	KG	sale_bill	1719e371-7967-4e87-8f44-e0a676f45f38	2026-10-23 08:12:19.283916+00
3f78af93-c9ff-42ac-b2a7-88aade825234	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-19	0	528.6	KG	sale_bill	1719e371-7967-4e87-8f44-e0a676f45f38	2026-10-23 08:12:19.283916+00
b7c20020-4acc-4493-ba74-4e7764f1d102	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-19	0	564.6	KG	sale_bill	1719e371-7967-4e87-8f44-e0a676f45f38	2026-10-23 08:12:19.283916+00
a968c672-44d8-4d9d-bcc1-f81c8f5bcf2d	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-19	0	528.95	KG	sale_bill	1719e371-7967-4e87-8f44-e0a676f45f38	2026-10-23 08:12:19.283916+00
917b7a03-235e-4a62-9846-3510307084d1	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-19	0	52.7	KG	sale_bill	1719e371-7967-4e87-8f44-e0a676f45f38	2026-10-23 08:12:19.283916+00
2590e395-fb34-4fc5-af7d-ea5b5548b938	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-28	0	75	KG	sale_bill	48dcc972-f4be-432f-8584-60cbe7fb6637	2026-10-28 06:46:44.280907+00
42a0fcec-c723-4c22-9558-bb5c1a56c893	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-28	0	75	KG	sale_bill	f5816ef7-4104-4882-b6a2-1910a197cd63	2026-10-28 06:47:17.352995+00
d37e9c57-0c43-44af-826f-6da73b1849a4	5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	2026-10-30	0	33.2	KG	sale_bill	700b5a80-bc0e-4798-8216-c35b7672f7a2	2026-10-30 11:46:39.154345+00
e4252d10-d41e-4a9d-8eba-b9eb334df333	f0b49011-f712-47a3-80b9-b75a877ca300	2026-10-30	0	20.3	KG	sale_bill	700b5a80-bc0e-4798-8216-c35b7672f7a2	2026-10-30 11:46:39.154345+00
7063589a-0af0-43fc-852a-90c83c714ca8	f0b49011-f712-47a3-80b9-b75a877ca300	2026-10-30	0	18.4	KG	sale_bill	700b5a80-bc0e-4798-8216-c35b7672f7a2	2026-10-30 11:46:39.154345+00
7df898e7-df10-4cde-ad5f-287d77c4dfa9	f0b49011-f712-47a3-80b9-b75a877ca300	2026-10-30	0	18.3	KG	sale_bill	700b5a80-bc0e-4798-8216-c35b7672f7a2	2026-10-30 11:46:39.154345+00
b3037e23-19c1-40b0-9369-031b9db2f214	f0b49011-f712-47a3-80b9-b75a877ca300	2026-11-12	0	18.5	KG	sale_bill	4b5b3e99-db1d-4431-891e-0fe2da629613	2026-11-12 11:04:19.584974+00
341c14e7-6393-4e00-aa60-7c0e673d3535	5d2f70df-e0dc-4986-bcff-66fd4a5d4a90	2026-11-12	0	25.9	KG	sale_bill	4b5b3e99-db1d-4431-891e-0fe2da629613	2026-11-12 11:04:19.584974+00
3e0ca405-a72b-4bef-b49e-8796422cbe64	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-11-25	0	80.5	KG	sale_bill	dc66c67a-0a4a-4cfb-8aa2-d2accecec62d	2026-11-25 07:53:25.679663+00
61a26fa7-6f84-4039-807e-a41dc315dc1a	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-11-25	0	444.9	KG	sale_bill	dc66c67a-0a4a-4cfb-8aa2-d2accecec62d	2026-11-25 07:53:25.679663+00
7f7b94b4-3427-4d19-bc07-3331fe056745	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-12-07	0	57.7	KG	sale_bill	55e8fba3-8d22-4610-aa1c-372242a6147e	2026-12-07 08:09:58.344252+00
6e02552d-e39c-4b99-ab0a-0d4f5154eca8	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-12-07	0	334.95	KG	sale_bill	55e8fba3-8d22-4610-aa1c-372242a6147e	2026-12-07 08:09:58.344252+00
81033b1b-52f9-4599-b261-18d719f04c5c	bc16062b-8939-428a-8872-7a6d4313be26	2026-12-07	0	60	KG	sale_bill	fecafaac-c543-4ce5-802b-767bcad43afd	2026-12-07 12:13:21.078502+00
4b513166-fcac-45bd-b786-006bb9a6fb84	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-12-07	0	563.3	KG	sale_bill	bf0c26c0-2124-4cb7-bae2-30f911f6b29d	2026-12-07 12:17:04.07849+00
3fd26a4f-4780-41b4-a63a-2f3fbe92b593	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-12-07	0	159.29	KG	sale_bill	bf0c26c0-2124-4cb7-bae2-30f911f6b29d	2026-12-07 12:17:04.07849+00
981ee905-e014-4f0e-9343-9d96e932a6c9	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-12-23	0	138.15	PCS	sale_bill	dbf7fb68-21ef-4224-8638-9e61b7057b31	2026-12-23 09:32:07.540853+00
1a74c594-0adf-4969-a622-84c39a5b6d9b	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-12-23	0	409.4	KG	sale_bill	dbf7fb68-21ef-4224-8638-9e61b7057b31	2026-12-23 09:32:07.540853+00
d6fdf226-03d9-4435-b527-61fd7ec57a35	bc16062b-8939-428a-8872-7a6d4313be26	2026-11-16	0	50	KG	sale_bill	c554229b-4897-4b14-a40e-2e36dd234f5d	2026-11-17 17:12:53.788614+00
ecf3779f-645b-4897-9549-f9379bc6bfcb	bc16062b-8939-428a-8872-7a6d4313be26	2026-11-16	0	30	KG	sale_bill	c554229b-4897-4b14-a40e-2e36dd234f5d	2026-11-17 17:12:53.788614+00
5503c2b9-0dc8-4e81-8b66-1ab6d4b80ab4	bc16062b-8939-428a-8872-7a6d4313be26	2026-11-16	0	30	KG	sale_bill	c554229b-4897-4b14-a40e-2e36dd234f5d	2026-11-17 17:12:53.788614+00
df73837f-f9e6-4d9b-8938-138b68de5d93	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-11-01	0	303.5	KG	sale_bill	5c05bde0-bce5-4741-b3dc-fd654fc8e517	2026-11-25 08:02:59.028488+00
a51cab24-0eda-4e3f-85da-b5ed1c3599b4	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-11-01	0	192.35	KG	sale_bill	5c05bde0-bce5-4741-b3dc-fd654fc8e517	2026-11-25 08:02:59.028488+00
3401dca6-9a5a-4736-a913-0447f126bfc1	a4d88bd2-4cc5-46b6-8a5a-7320f8676507	2026-10-30	1	0	PCS	purchase_bill	ea59d196-d4d7-465a-ac20-2598ecbf8aed	2026-10-30 19:16:45.054789+00
539174c7-e637-46f6-ab4f-ca85e302a145	4237b09a-1618-403a-9c21-18976904a79d	2026-10-30	1	0	PCS	purchase_bill	ea59d196-d4d7-465a-ac20-2598ecbf8aed	2026-10-30 19:16:45.054789+00
a3105929-95f8-4b89-998c-97761ec3d8f3	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-30	125	0	PCS	purchase_bill	ea59d196-d4d7-465a-ac20-2598ecbf8aed	2026-10-30 19:16:45.054789+00
bffa6eee-7c74-461c-b9ec-5d74aa3bee97	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-11-01	0	303.5	KG	sale_bill	4fbf8c0d-6e27-4907-8467-22ab4e3cb75d	2026-11-01 16:58:09.996181+00
b0c4e24d-be5e-4676-953c-fe1f58ee8f36	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-11-01	0	192.35	KG	sale_bill	4fbf8c0d-6e27-4907-8467-22ab4e3cb75d	2026-11-01 16:58:09.996181+00
d111cb20-30c1-4871-9b0d-7686eef4d080	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-31	0	178.65	KG	sale_bill	3e51ce13-561a-4576-a393-279132bead03	2026-11-04 04:55:21.477407+00
1e0db227-147b-47be-b0c2-5ae1541972a6	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-31	0	183.05	KG	sale_bill	3e51ce13-561a-4576-a393-279132bead03	2026-11-04 04:55:21.477407+00
b41ad6a0-f8b0-4c2c-9567-f0743d0f3c40	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-31	0	197.7	KG	sale_bill	3e51ce13-561a-4576-a393-279132bead03	2026-11-04 04:55:21.477407+00
29a96009-8117-4aee-b6dc-14d29db7f242	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-10-31	0	241.35	KG	sale_bill	3e51ce13-561a-4576-a393-279132bead03	2026-11-04 04:55:21.477407+00
bfb86fb3-1593-47bd-84d7-abb6924482ee	7f06a687-636e-4f8a-b4be-8fb4d4090352	2026-12-19	0	1569	KG	sale_bill	7da930a9-5be2-41cb-84d2-1c61d11ce410	2026-12-19 09:58:21.849941+00
\.


--
-- Name: bpv_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.bpv_seq', 1, false);


--
-- Name: brv_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.brv_seq', 1, false);


--
-- Name: cpv_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.cpv_seq', 57, true);


--
-- Name: crv_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.crv_seq', 47, true);


--
-- Name: jv_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.jv_seq', 1, false);


--
-- Name: purchase_invoice_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.purchase_invoice_seq', 6, true);


--
-- Name: purchase_order_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.purchase_order_seq', 1, false);


--
-- Name: purchase_return_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.purchase_return_seq', 1, false);


--
-- Name: sale_invoice_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.sale_invoice_seq', 43, true);


--
-- Name: sale_order_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.sale_order_seq', 3, true);


--
-- Name: sale_return_seq; Type: SEQUENCE SET; Schema: public; Owner: -
--

SELECT pg_catalog.setval('public.sale_return_seq', 1, false);


--
-- Name: app_settings app_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_settings
    ADD CONSTRAINT app_settings_pkey PRIMARY KEY (id);


--
-- Name: brand_settings brand_settings_brand_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brand_settings
    ADD CONSTRAINT brand_settings_brand_key_key UNIQUE (brand_key);


--
-- Name: brand_settings brand_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.brand_settings
    ADD CONSTRAINT brand_settings_pkey PRIMARY KEY (id);


--
-- Name: chart_of_accounts chart_of_accounts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chart_of_accounts
    ADD CONSTRAINT chart_of_accounts_pkey PRIMARY KEY (id);


--
-- Name: document_audit_log document_audit_log_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.document_audit_log
    ADD CONSTRAINT document_audit_log_pkey PRIMARY KEY (id);


--
-- Name: expenses expenses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_pkey PRIMARY KEY (id);


--
-- Name: heartbeat heartbeat_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.heartbeat
    ADD CONSTRAINT heartbeat_pkey PRIMARY KEY (id);


--
-- Name: invoice_items invoice_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoice_items
    ADD CONSTRAINT invoice_items_pkey PRIMARY KEY (id);


--
-- Name: invoices invoices_invoice_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoices
    ADD CONSTRAINT invoices_invoice_no_key UNIQUE (invoice_no);


--
-- Name: invoices invoices_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoices
    ADD CONSTRAINT invoices_pkey PRIMARY KEY (id);


--
-- Name: items items_name_category_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_name_category_key UNIQUE (name, category);


--
-- Name: items items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_pkey PRIMARY KEY (id);


--
-- Name: journal_voucher_lines journal_voucher_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.journal_voucher_lines
    ADD CONSTRAINT journal_voucher_lines_pkey PRIMARY KEY (id);


--
-- Name: journal_vouchers journal_vouchers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.journal_vouchers
    ADD CONSTRAINT journal_vouchers_pkey PRIMARY KEY (id);


--
-- Name: journal_vouchers journal_vouchers_voucher_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.journal_vouchers
    ADD CONSTRAINT journal_vouchers_voucher_no_key UNIQUE (voucher_no);


--
-- Name: ledger_entries ledger_entries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ledger_entries
    ADD CONSTRAINT ledger_entries_pkey PRIMARY KEY (id);


--
-- Name: page_permissions page_permissions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.page_permissions
    ADD CONSTRAINT page_permissions_pkey PRIMARY KEY (id);


--
-- Name: page_permissions page_permissions_user_id_page_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.page_permissions
    ADD CONSTRAINT page_permissions_user_id_page_key_key UNIQUE (user_id, page_key);


--
-- Name: parties parties_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.parties
    ADD CONSTRAINT parties_pkey PRIMARY KEY (id);


--
-- Name: payments payments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_pkey PRIMARY KEY (id);


--
-- Name: payments payments_voucher_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_voucher_no_key UNIQUE (voucher_no);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (id);


--
-- Name: profiles profiles_username_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_username_key UNIQUE (username);


--
-- Name: stock_movements stock_movements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_pkey PRIMARY KEY (id);


--
-- Name: document_audit_log_action_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX document_audit_log_action_idx ON public.document_audit_log USING btree (action);


--
-- Name: document_audit_log_brand_key_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX document_audit_log_brand_key_idx ON public.document_audit_log USING btree (brand_key);


--
-- Name: document_audit_log_performed_at_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX document_audit_log_performed_at_idx ON public.document_audit_log USING btree (performed_at DESC);


--
-- Name: invoice_items_fulfilled_from_item_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invoice_items_fulfilled_from_item_id_idx ON public.invoice_items USING btree (fulfilled_from_item_id);


--
-- Name: invoice_items_invoice_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invoice_items_invoice_id_idx ON public.invoice_items USING btree (invoice_id);


--
-- Name: invoice_items_item_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invoice_items_item_id_idx ON public.invoice_items USING btree (item_id);


--
-- Name: invoice_items_reserved_for_party_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invoice_items_reserved_for_party_id_idx ON public.invoice_items USING btree (reserved_for_party_id);


--
-- Name: invoices_invoice_type_invoice_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invoices_invoice_type_invoice_date_idx ON public.invoices USING btree (invoice_type, invoice_date);


--
-- Name: invoices_linked_order_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invoices_linked_order_id_idx ON public.invoices USING btree (linked_order_id);


--
-- Name: invoices_party_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX invoices_party_id_idx ON public.invoices USING btree (party_id);


--
-- Name: items_category_active_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX items_category_active_idx ON public.items USING btree (category, active);


--
-- Name: journal_voucher_lines_voucher_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX journal_voucher_lines_voucher_id_idx ON public.journal_voucher_lines USING btree (voucher_id);


--
-- Name: ledger_entries_account_id_entry_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ledger_entries_account_id_entry_date_idx ON public.ledger_entries USING btree (account_id, entry_date);


--
-- Name: ledger_entries_party_id_entry_date_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX ledger_entries_party_id_entry_date_idx ON public.ledger_entries USING btree (party_id, entry_date);


--
-- Name: stock_movements_item_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX stock_movements_item_id_idx ON public.stock_movements USING btree (item_id);


--
-- Name: stock_movements_reference_type_reference_id_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX stock_movements_reference_type_reference_id_idx ON public.stock_movements USING btree (reference_type, reference_id);


--
-- Name: chart_of_accounts chart_of_accounts_brand_key_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chart_of_accounts
    ADD CONSTRAINT chart_of_accounts_brand_key_fkey FOREIGN KEY (brand_key) REFERENCES public.brand_settings(brand_key);


--
-- Name: chart_of_accounts chart_of_accounts_parent_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.chart_of_accounts
    ADD CONSTRAINT chart_of_accounts_parent_account_id_fkey FOREIGN KEY (parent_account_id) REFERENCES public.chart_of_accounts(id);


--
-- Name: document_audit_log document_audit_log_performed_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.document_audit_log
    ADD CONSTRAINT document_audit_log_performed_by_fkey FOREIGN KEY (performed_by) REFERENCES auth.users(id);


--
-- Name: expenses expenses_brand_key_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_brand_key_fkey FOREIGN KEY (brand_key) REFERENCES public.brand_settings(brand_key);


--
-- Name: expenses expenses_cash_bank_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_cash_bank_account_id_fkey FOREIGN KEY (cash_bank_account_id) REFERENCES public.chart_of_accounts(id);


--
-- Name: expenses expenses_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: expenses expenses_expense_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_expense_account_id_fkey FOREIGN KEY (expense_account_id) REFERENCES public.chart_of_accounts(id);


--
-- Name: expenses expenses_voided_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_voided_by_fkey FOREIGN KEY (voided_by) REFERENCES public.profiles(id);


--
-- Name: invoice_items invoice_items_fulfilled_from_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoice_items
    ADD CONSTRAINT invoice_items_fulfilled_from_item_id_fkey FOREIGN KEY (fulfilled_from_item_id) REFERENCES public.invoice_items(id);


--
-- Name: invoice_items invoice_items_invoice_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoice_items
    ADD CONSTRAINT invoice_items_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES public.invoices(id) ON DELETE CASCADE;


--
-- Name: invoice_items invoice_items_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoice_items
    ADD CONSTRAINT invoice_items_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id);


--
-- Name: invoice_items invoice_items_reserved_for_party_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoice_items
    ADD CONSTRAINT invoice_items_reserved_for_party_id_fkey FOREIGN KEY (reserved_for_party_id) REFERENCES public.parties(id);


--
-- Name: invoices invoices_brand_key_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoices
    ADD CONSTRAINT invoices_brand_key_fkey FOREIGN KEY (brand_key) REFERENCES public.brand_settings(brand_key);


--
-- Name: invoices invoices_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoices
    ADD CONSTRAINT invoices_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: invoices invoices_linked_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoices
    ADD CONSTRAINT invoices_linked_order_id_fkey FOREIGN KEY (linked_order_id) REFERENCES public.invoices(id);


--
-- Name: invoices invoices_party_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoices
    ADD CONSTRAINT invoices_party_id_fkey FOREIGN KEY (party_id) REFERENCES public.parties(id);


--
-- Name: invoices invoices_voided_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.invoices
    ADD CONSTRAINT invoices_voided_by_fkey FOREIGN KEY (voided_by) REFERENCES public.profiles(id);


--
-- Name: items items_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: journal_voucher_lines journal_voucher_lines_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.journal_voucher_lines
    ADD CONSTRAINT journal_voucher_lines_account_id_fkey FOREIGN KEY (account_id) REFERENCES public.chart_of_accounts(id);


--
-- Name: journal_voucher_lines journal_voucher_lines_party_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.journal_voucher_lines
    ADD CONSTRAINT journal_voucher_lines_party_id_fkey FOREIGN KEY (party_id) REFERENCES public.parties(id);


--
-- Name: journal_voucher_lines journal_voucher_lines_voucher_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.journal_voucher_lines
    ADD CONSTRAINT journal_voucher_lines_voucher_id_fkey FOREIGN KEY (voucher_id) REFERENCES public.journal_vouchers(id) ON DELETE CASCADE;


--
-- Name: journal_vouchers journal_vouchers_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.journal_vouchers
    ADD CONSTRAINT journal_vouchers_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: journal_vouchers journal_vouchers_voided_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.journal_vouchers
    ADD CONSTRAINT journal_vouchers_voided_by_fkey FOREIGN KEY (voided_by) REFERENCES public.profiles(id);


--
-- Name: ledger_entries ledger_entries_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ledger_entries
    ADD CONSTRAINT ledger_entries_account_id_fkey FOREIGN KEY (account_id) REFERENCES public.chart_of_accounts(id);


--
-- Name: ledger_entries ledger_entries_party_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.ledger_entries
    ADD CONSTRAINT ledger_entries_party_id_fkey FOREIGN KEY (party_id) REFERENCES public.parties(id);


--
-- Name: page_permissions page_permissions_granted_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.page_permissions
    ADD CONSTRAINT page_permissions_granted_by_fkey FOREIGN KEY (granted_by) REFERENCES public.profiles(id);


--
-- Name: page_permissions page_permissions_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.page_permissions
    ADD CONSTRAINT page_permissions_user_id_fkey FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE CASCADE;


--
-- Name: parties parties_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.parties
    ADD CONSTRAINT parties_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: parties parties_ledger_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.parties
    ADD CONSTRAINT parties_ledger_account_id_fkey FOREIGN KEY (ledger_account_id) REFERENCES public.chart_of_accounts(id);


--
-- Name: payments payments_cash_bank_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_cash_bank_account_id_fkey FOREIGN KEY (cash_bank_account_id) REFERENCES public.chart_of_accounts(id);


--
-- Name: payments payments_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_created_by_fkey FOREIGN KEY (created_by) REFERENCES public.profiles(id);


--
-- Name: payments payments_direct_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_direct_account_id_fkey FOREIGN KEY (direct_account_id) REFERENCES public.chart_of_accounts(id);


--
-- Name: payments payments_linked_invoice_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_linked_invoice_id_fkey FOREIGN KEY (linked_invoice_id) REFERENCES public.invoices(id);


--
-- Name: payments payments_party_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_party_id_fkey FOREIGN KEY (party_id) REFERENCES public.parties(id);


--
-- Name: payments payments_voided_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_voided_by_fkey FOREIGN KEY (voided_by) REFERENCES public.profiles(id);


--
-- Name: profiles profiles_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: stock_movements stock_movements_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_movements
    ADD CONSTRAINT stock_movements_item_id_fkey FOREIGN KEY (item_id) REFERENCES public.items(id);


--
-- Name: profiles admin can manage profiles; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "admin can manage profiles" ON public.profiles USING (public.is_admin()) WITH CHECK (public.is_admin());


--
-- Name: document_audit_log admin can view document audit log; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "admin can view document audit log" ON public.document_audit_log FOR SELECT USING (public.is_admin());


--
-- Name: app_settings admin manages app settings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "admin manages app settings" ON public.app_settings USING (COALESCE(( SELECT profiles.is_admin
   FROM public.profiles
  WHERE (profiles.id = auth.uid())), false));


--
-- Name: brand_settings admin manages brand settings; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "admin manages brand settings" ON public.brand_settings USING (COALESCE(( SELECT profiles.is_admin
   FROM public.profiles
  WHERE (profiles.id = auth.uid())), false));


--
-- Name: chart_of_accounts admin manages chart of accounts; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "admin manages chart of accounts" ON public.chart_of_accounts USING (COALESCE(( SELECT profiles.is_admin
   FROM public.profiles
  WHERE (profiles.id = auth.uid())), false));


--
-- Name: items admin manages items; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "admin manages items" ON public.items USING (COALESCE(( SELECT profiles.is_admin
   FROM public.profiles
  WHERE (profiles.id = auth.uid())), false));


--
-- Name: page_permissions admin manages permissions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "admin manages permissions" ON public.page_permissions USING (COALESCE(( SELECT profiles.is_admin
   FROM public.profiles
  WHERE (profiles.id = auth.uid())), false));


--
-- Name: app_settings app settings readable by dashboard view; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "app settings readable by dashboard view" ON public.app_settings FOR SELECT USING (public.has_permission('dashboard'::text, 'view'::text));


--
-- Name: app_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: brand_settings brand settings readable by permitted users; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "brand settings readable by permitted users" ON public.brand_settings FOR SELECT USING (public.has_any_permission());


--
-- Name: brand_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.brand_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: chart_of_accounts chart of accounts readable by permitted users; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "chart of accounts readable by permitted users" ON public.chart_of_accounts FOR SELECT USING (public.has_any_permission());


--
-- Name: chart_of_accounts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.chart_of_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: document_audit_log; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.document_audit_log ENABLE ROW LEVEL SECURITY;

--
-- Name: expenses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;

--
-- Name: expenses expenses viewable with entry_expense or reports view; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "expenses viewable with entry_expense or reports view" ON public.expenses FOR SELECT USING ((public.has_permission('entry_expense'::text, 'view'::text) OR public.has_permission('reports'::text, 'view'::text)));


--
-- Name: heartbeat; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.heartbeat ENABLE ROW LEVEL SECURITY;

--
-- Name: heartbeat heartbeat readable by service; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "heartbeat readable by service" ON public.heartbeat FOR SELECT USING (true);


--
-- Name: heartbeat heartbeat writable by service; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "heartbeat writable by service" ON public.heartbeat FOR UPDATE USING (true);


--
-- Name: invoice_items invoice items follow parent invoice visibility; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "invoice items follow parent invoice visibility" ON public.invoice_items FOR SELECT USING ((EXISTS ( SELECT 1
   FROM public.invoices i
  WHERE ((i.id = invoice_items.invoice_id) AND (((i.invoice_type = 'sale'::text) AND public.has_permission('entry_sale'::text, 'view'::text)) OR ((i.invoice_type = 'purchase'::text) AND public.has_permission('entry_purchase'::text, 'view'::text)) OR public.has_permission('reports'::text, 'view'::text) OR public.has_permission('dashboard'::text, 'view'::text))))));


--
-- Name: invoice_items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.invoice_items ENABLE ROW LEVEL SECURITY;

--
-- Name: invoices; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.invoices ENABLE ROW LEVEL SECURITY;

--
-- Name: items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.items ENABLE ROW LEVEL SECURITY;

--
-- Name: items items readable by permitted users; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "items readable by permitted users" ON public.items FOR SELECT USING (public.has_any_permission());


--
-- Name: journal_voucher_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.journal_voucher_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: journal_vouchers; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.journal_vouchers ENABLE ROW LEVEL SECURITY;

--
-- Name: journal_voucher_lines jv lines viewable with entry_jv view; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "jv lines viewable with entry_jv view" ON public.journal_voucher_lines FOR SELECT USING (public.has_permission('entry_jv'::text, 'view'::text));


--
-- Name: journal_vouchers jv viewable with entry_jv view; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "jv viewable with entry_jv view" ON public.journal_vouchers FOR SELECT USING (public.has_permission('entry_jv'::text, 'view'::text));


--
-- Name: ledger_entries ledger viewable with reports or dashboard view; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "ledger viewable with reports or dashboard view" ON public.ledger_entries FOR SELECT USING ((public.has_permission('reports'::text, 'view'::text) OR public.has_permission('dashboard'::text, 'view'::text) OR public.has_permission('party_master'::text, 'view'::text)));


--
-- Name: ledger_entries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.ledger_entries ENABLE ROW LEVEL SECURITY;

--
-- Name: page_permissions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.page_permissions ENABLE ROW LEVEL SECURITY;

--
-- Name: parties; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.parties ENABLE ROW LEVEL SECURITY;

--
-- Name: parties parties readable by permitted users; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "parties readable by permitted users" ON public.parties FOR SELECT USING (public.has_any_permission());


--
-- Name: payments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;

--
-- Name: payments payments viewable with entry_voucher view or reports; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "payments viewable with entry_voucher view or reports" ON public.payments FOR SELECT USING ((public.has_permission('entry_voucher'::text, 'view'::text) OR public.has_permission('reports'::text, 'view'::text)));


--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: invoices purchase docs viewable with entry_purchase view; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "purchase docs viewable with entry_purchase view" ON public.invoices FOR SELECT USING (((invoice_type = ANY (ARRAY['purchase'::text, 'purchase_order'::text, 'purchase_return'::text])) AND public.has_permission('entry_purchase'::text, 'view'::text)));


--
-- Name: invoices reports view sees all invoices; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "reports view sees all invoices" ON public.invoices FOR SELECT USING ((public.has_permission('reports'::text, 'view'::text) OR public.has_permission('dashboard'::text, 'view'::text)));


--
-- Name: invoices sale docs viewable with entry_sale view; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "sale docs viewable with entry_sale view" ON public.invoices FOR SELECT USING (((invoice_type = ANY (ARRAY['sale'::text, 'sale_order'::text, 'sale_return'::text])) AND public.has_permission('entry_sale'::text, 'view'::text)));


--
-- Name: page_permissions self can read own permissions; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "self can read own permissions" ON public.page_permissions FOR SELECT USING (((user_id = auth.uid()) OR public.has_permission('settings'::text, 'view'::text)));


--
-- Name: profiles self or admin can read profiles; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "self or admin can read profiles" ON public.profiles FOR SELECT USING (((auth.uid() = id) OR public.has_permission('settings'::text, 'view'::text)));


--
-- Name: stock_movements stock movements readable with purchase/sale/reports/dashboard v; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "stock movements readable with purchase/sale/reports/dashboard v" ON public.stock_movements FOR SELECT USING ((public.has_permission('entry_purchase'::text, 'view'::text) OR public.has_permission('entry_sale'::text, 'view'::text) OR public.has_permission('reports'::text, 'view'::text) OR public.has_permission('dashboard'::text, 'view'::text)));


--
-- Name: stock_movements; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.stock_movements ENABLE ROW LEVEL SECURITY;

--
-- PostgreSQL database dump complete
--

\unrestrict dJIMSQNQtWxh7Ld7fQx2XxR8rnRAtXnbQAKbygv4msx2gXWa9FeUa3u7UvTagbo

