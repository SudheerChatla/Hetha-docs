-- Migration 045: prevent stale admin edits across Orders, Daily Ops and Deliveries.
-- Apply in the Supabase SQL Editor before deploying the matching admin code.
-- Existing settlement RPCs remain responsible for wallet movements.
BEGIN;

ALTER TABLE public.orders ADD COLUMN IF NOT EXISTS edit_version bigint NOT NULL DEFAULT 1;
ALTER TABLE public.subscription_daily_orders ADD COLUMN IF NOT EXISTS edit_version bigint NOT NULL DEFAULT 1;

CREATE OR REPLACE FUNCTION internal.bump_admin_edit_version()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, internal AS $$
BEGIN
  NEW.edit_version := OLD.edit_version + 1;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS orders_edit_version ON public.orders;
CREATE TRIGGER orders_edit_version BEFORE UPDATE ON public.orders
FOR EACH ROW EXECUTE FUNCTION internal.bump_admin_edit_version();
DROP TRIGGER IF EXISTS daily_orders_edit_version ON public.subscription_daily_orders;
CREATE TRIGGER daily_orders_edit_version BEFORE UPDATE ON public.subscription_daily_orders
FOR EACH ROW EXECUTE FUNCTION internal.bump_admin_edit_version();

-- Migration 038's finalized-day guard compares the whole row. Permit only the
-- server-managed edit_version addition while retaining every existing lock.
CREATE OR REPLACE FUNCTION internal.guard_daily_order_write()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'internal' AS $$
DECLARE v_run_status text;
BEGIN
  IF internal.daily_ops_write_allowed() THEN
    RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.paid_amount <> 0 OR NEW.payment_status IS DISTINCT FROM 'pending'
       OR COALESCE(NEW.is_finalized, false) OR NEW.finalized_at IS NOT NULL
       OR NEW.finalized_by IS NOT NULL OR NEW.skip_reason IS NOT NULL
       OR NEW.settled_at IS NOT NULL OR NEW.settlement_hold_reason IS NOT NULL
       OR NEW.wallet_deducted_at IS NOT NULL THEN
      RAISE EXCEPTION 'Payment and finalize fields can only be changed by the Daily Ops functions';
    END IF;
    SELECT status INTO v_run_status FROM public.daily_ops_runs WHERE delivery_date = NEW.delivery_date;
    IF v_run_status IN ('finalized', 'reconciled') THEN
      RAISE EXCEPTION 'This day is %. Unlock it to add orders.', v_run_status;
    END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    IF COALESCE(OLD.is_finalized, false) THEN
      RAISE EXCEPTION 'This order is finalized and cannot be deleted';
    END IF;
    RETURN OLD;
  END IF;
  IF NEW.paid_amount IS DISTINCT FROM OLD.paid_amount
     OR NEW.payment_status IS DISTINCT FROM OLD.payment_status
     OR NEW.is_finalized IS DISTINCT FROM OLD.is_finalized
     OR NEW.finalized_at IS DISTINCT FROM OLD.finalized_at
     OR NEW.finalized_by IS DISTINCT FROM OLD.finalized_by
     OR NEW.skip_reason IS DISTINCT FROM OLD.skip_reason
     OR NEW.settled_at IS DISTINCT FROM OLD.settled_at
     OR NEW.settlement_hold_reason IS DISTINCT FROM OLD.settlement_hold_reason
     OR NEW.wallet_deducted_at IS DISTINCT FROM OLD.wallet_deducted_at THEN
    RAISE EXCEPTION 'Payment and finalize fields can only be changed by the Daily Ops functions';
  END IF;
  IF COALESCE(OLD.is_finalized, false) THEN
    SELECT status INTO v_run_status FROM public.daily_ops_runs WHERE delivery_date = OLD.delivery_date;
    IF v_run_status = 'reconciled' THEN
      RAISE EXCEPTION 'This day is reconciled and can no longer be changed';
    END IF;
    IF NEW.user_id IS DISTINCT FROM OLD.user_id
       AND EXISTS (SELECT 1 FROM public.users WHERE id = OLD.user_id) THEN
      RAISE EXCEPTION 'This order is finalized. Use the Daily Ops actions to change it.';
    END IF;
    IF (to_jsonb(NEW) - 'tracking_info' - 'custom_route' - 'user_id' - 'edit_version')
       IS DISTINCT FROM (to_jsonb(OLD) - 'tracking_info' - 'custom_route' - 'user_id' - 'edit_version') THEN
      RAISE EXCEPTION 'This order is finalized. Use the Daily Ops actions to change it.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION internal.bump_parent_edit_version()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, internal AS $$
DECLARE v_parent uuid;
BEGIN
  IF TG_TABLE_NAME IN ('order_items', 'order_tracking') THEN
    v_parent := CASE WHEN TG_OP = 'DELETE' THEN OLD.order_id ELSE NEW.order_id END;
    UPDATE public.orders SET edit_version = edit_version WHERE id = v_parent;
  ELSE
    v_parent := CASE WHEN TG_OP = 'DELETE' THEN OLD.daily_order_id ELSE NEW.daily_order_id END;
    UPDATE public.subscription_daily_orders SET edit_version = edit_version WHERE id = v_parent;
  END IF;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS order_items_edit_version ON public.order_items;
CREATE TRIGGER order_items_edit_version AFTER INSERT OR UPDATE OR DELETE ON public.order_items
FOR EACH ROW EXECUTE FUNCTION internal.bump_parent_edit_version();
DROP TRIGGER IF EXISTS order_tracking_edit_version ON public.order_tracking;
CREATE TRIGGER order_tracking_edit_version AFTER INSERT OR UPDATE OR DELETE ON public.order_tracking
FOR EACH ROW EXECUTE FUNCTION internal.bump_parent_edit_version();
DROP TRIGGER IF EXISTS daily_order_items_edit_version ON public.subscription_daily_order_items;
CREATE TRIGGER daily_order_items_edit_version AFTER INSERT OR UPDATE OR DELETE ON public.subscription_daily_order_items
FOR EACH ROW EXECUTE FUNCTION internal.bump_parent_edit_version();

-- Each wrapper locks the parent, checks the version, and invokes the existing
-- money-safe RPC in the same database transaction. A mismatch changes nothing.
CREATE OR REPLACE FUNCTION public.admin_guarded_order_write(
  p_order_id uuid, p_expected_version bigint, p_action text, p_payload jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, internal AS $$
DECLARE
  v_order public.orders;
  v_result jsonb := '{}'::jsonb;
  v_tracking_id uuid;
  v_status text;
  v_changed boolean := false;
  v_version bigint;
BEGIN
  IF p_action = 'set-tracking-info' THEN
    IF NOT (internal.is_admin_actor('daily_ops:edit') OR internal.is_admin_actor('orders:edit')) THEN
      RAISE EXCEPTION 'Not authorized';
    END IF;
  ELSIF NOT internal.is_admin_actor('orders:edit') THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF p_expected_version IS NULL THEN RAISE EXCEPTION 'Expected version is required'; END IF;

  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'EDIT_CONFLICT: This order was removed. Refresh the list.'; END IF;
  IF v_order.edit_version <> p_expected_version THEN
    RAISE EXCEPTION 'EDIT_CONFLICT: This order changed. Refresh and review it before saving.';
  END IF;

  CASE p_action
    WHEN 'status-and-tracking' THEN
      v_status := p_payload->>'status';
      IF v_status IS NOT NULL AND v_status <> v_order.status THEN
        UPDATE public.orders SET status = v_status WHERE id = p_order_id;
        v_changed := true;
      END IF;
      IF jsonb_typeof(p_payload->'tracking') = 'object' THEN
        SELECT id INTO v_tracking_id FROM public.order_tracking
        WHERE order_id = p_order_id ORDER BY updated_at DESC LIMIT 1 FOR UPDATE;
        IF v_tracking_id IS NULL THEN
          INSERT INTO public.order_tracking
            (order_id, status, courier_service, awb_number, tracking_url, customer_message, updated_at)
          VALUES (p_order_id, COALESCE(v_status, 'shipped'), p_payload->'tracking'->>'courier_service',
            p_payload->'tracking'->>'awb_number', p_payload->'tracking'->>'tracking_url',
            p_payload->'tracking'->>'customer_message', now());
        ELSE
          UPDATE public.order_tracking SET
            status = COALESCE(v_status, 'shipped'),
            courier_service = p_payload->'tracking'->>'courier_service',
            awb_number = p_payload->'tracking'->>'awb_number',
            tracking_url = p_payload->'tracking'->>'tracking_url',
            customer_message = p_payload->'tracking'->>'customer_message', updated_at = now()
          WHERE id = v_tracking_id;
        END IF;
      END IF;
      v_result := jsonb_build_object('changed', v_changed, 'status', COALESCE(v_status, v_order.status),
        'user_id', v_order.user_id, 'order_number', v_order.order_number);
    WHEN 'record-delivery' THEN
      v_result := public.record_order_delivery(p_order_id, p_payload->'items', p_payload->>'note');
    WHEN 'reschedule' THEN
      v_result := to_jsonb(public.reschedule_order(p_order_id, (p_payload->>'date')::date));
    WHEN 'set-tracking-info' THEN
      UPDATE public.orders SET tracking_info = p_payload->>'note' WHERE id = p_order_id;
      v_result := jsonb_build_object('success', true);
    ELSE
      RAISE EXCEPTION 'Unknown order action: %', p_action;
  END CASE;

  SELECT edit_version INTO v_version FROM public.orders WHERE id = p_order_id;
  RETURN jsonb_build_object('result', v_result, 'version', v_version);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_guarded_daily_write(
  p_order_id uuid, p_expected_version bigint, p_action text, p_payload jsonb DEFAULT '{}'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, internal AS $$
DECLARE
  v_order public.subscription_daily_orders;
  v_item_id uuid;
  v_qty integer;
  v_max_qty integer;
  v_result jsonb := '{}'::jsonb;
  v_version bigint;
BEGIN
  IF NOT internal.is_admin_actor('daily_ops:edit') THEN RAISE EXCEPTION 'Not authorized'; END IF;
  IF p_expected_version IS NULL THEN RAISE EXCEPTION 'Expected version is required'; END IF;
  SELECT * INTO v_order FROM public.subscription_daily_orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'EDIT_CONFLICT: This daily order was removed. Refresh the list.'; END IF;
  IF v_order.edit_version <> p_expected_version THEN
    RAISE EXCEPTION 'EDIT_CONFLICT: This daily order changed. Refresh and review it before saving.';
  END IF;

  CASE p_action
    WHEN 'record-delivery' THEN
      v_result := public.record_subscription_delivery(p_order_id, p_payload->'items', p_payload->>'note');
    WHEN 'retry-payment' THEN
      v_result := public.retry_daily_order_payment(p_order_id);
    WHEN 'add-item' THEN
      v_result := to_jsonb(public.add_daily_order_item(p_order_id, (p_payload->>'variant_id')::uuid,
        COALESCE((p_payload->>'quantity')::integer, 1)));
    WHEN 'remove-item' THEN
      v_item_id := (p_payload->>'item_id')::uuid;
      PERFORM 1 FROM public.subscription_daily_order_items WHERE id = v_item_id AND daily_order_id = p_order_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'Item does not belong to this daily order'; END IF;
      v_result := to_jsonb(public.remove_daily_order_item(v_item_id));
    WHEN 'set-item-quantity' THEN
      v_item_id := (p_payload->>'item_id')::uuid;
      PERFORM 1 FROM public.subscription_daily_order_items WHERE id = v_item_id AND daily_order_id = p_order_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'Item does not belong to this daily order'; END IF;
      v_result := to_jsonb(public.set_daily_order_item_quantity(v_item_id, (p_payload->>'quantity')::integer));
    WHEN 'update-route' THEN
      UPDATE public.subscription_daily_orders SET custom_route = COALESCE(p_payload->>'route', '') WHERE id = p_order_id;
    WHEN 'update-tracking-info' THEN
      UPDATE public.subscription_daily_orders SET tracking_info = p_payload->>'note' WHERE id = p_order_id;
    WHEN 'update-delivered-qty' THEN
      v_item_id := (p_payload->>'item_id')::uuid;
      SELECT quantity INTO v_max_qty FROM public.subscription_daily_order_items
      WHERE id = v_item_id AND daily_order_id = p_order_id FOR UPDATE;
      IF NOT FOUND THEN RAISE EXCEPTION 'Item does not belong to this daily order'; END IF;
      IF p_payload->>'delivered_qty' IS NOT NULL THEN
        v_qty := (p_payload->>'delivered_qty')::integer;
        IF v_qty < 0 OR v_qty > v_max_qty THEN RAISE EXCEPTION 'Invalid delivered quantity'; END IF;
      END IF;
      UPDATE public.subscription_daily_order_items SET delivered_qty = v_qty WHERE id = v_item_id;
    ELSE
      RAISE EXCEPTION 'Unknown daily order action: %', p_action;
  END CASE;

  SELECT edit_version INTO v_version FROM public.subscription_daily_orders WHERE id = p_order_id;
  RETURN jsonb_build_object('result', v_result, 'version', v_version);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_guarded_daily_status(p_expected_versions jsonb, p_status text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, internal AS $$
DECLARE
  v_id uuid;
  v_expected bigint;
  v_actual bigint;
  v_ids uuid[] := ARRAY[]::uuid[];
  v_result jsonb;
  v_versions jsonb;
BEGIN
  IF NOT internal.is_admin_actor('daily_ops:edit') THEN RAISE EXCEPTION 'Not authorized'; END IF;
  IF p_expected_versions IS NULL OR jsonb_typeof(p_expected_versions) <> 'object'
     OR p_expected_versions = '{}'::jsonb THEN RAISE EXCEPTION 'Expected versions are required'; END IF;
  FOR v_id, v_expected IN
    SELECT key::uuid, value::bigint FROM jsonb_each_text(p_expected_versions) ORDER BY key
  LOOP
    SELECT edit_version INTO v_actual FROM public.subscription_daily_orders WHERE id = v_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'EDIT_CONFLICT: A daily order was removed. Refresh the list.'; END IF;
    IF v_actual <> v_expected THEN
      RAISE EXCEPTION 'EDIT_CONFLICT: A daily order changed. Refresh and review it before saving.';
    END IF;
    v_ids := array_append(v_ids, v_id);
  END LOOP;
  v_result := public.set_daily_order_status(v_ids, p_status);
  SELECT COALESCE(jsonb_object_agg(id::text, edit_version), '{}'::jsonb)
    INTO v_versions FROM public.subscription_daily_orders WHERE id = ANY(v_ids);
  RETURN v_result || jsonb_build_object('versions', v_versions);
END;
$$;

REVOKE ALL ON FUNCTION public.admin_guarded_order_write(uuid, bigint, text, jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_guarded_daily_write(uuid, bigint, text, jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.admin_guarded_daily_status(jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_guarded_order_write(uuid, bigint, text, jsonb) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_guarded_daily_write(uuid, bigint, text, jsonb) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.admin_guarded_daily_status(jsonb, text) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;

-- Read-only checks after applying this migration:
-- SELECT table_name, column_name, data_type, column_default
-- FROM information_schema.columns
-- WHERE table_schema = 'public' AND column_name = 'edit_version'
--   AND table_name IN ('orders', 'subscription_daily_orders'); -- 2 rows
-- SELECT tgrelid::regclass AS table_name, tgname
-- FROM pg_trigger WHERE NOT tgisinternal AND tgname IN
--   ('orders_edit_version', 'daily_orders_edit_version',
--    'order_items_edit_version', 'order_tracking_edit_version',
--    'daily_order_items_edit_version'); -- 5 rows
-- SELECT proname FROM pg_proc WHERE proname IN
--   ('admin_guarded_order_write', 'admin_guarded_daily_write',
--    'admin_guarded_daily_status'); -- 3 rows
