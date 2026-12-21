-- Migration 052: Include the delivery address contacts in the Daily Ops
-- low-wallet-balance list. The customer's profile phone remains a separate
-- value because it may be blank or differ from the delivery contact.

-- Keep the existing RPC intact for compatibility. The low-balance claim/send
-- RPCs also continue to use internal.low_balance_customers unchanged.
CREATE OR REPLACE FUNCTION public.get_low_balance_customers_with_addresses(p_delivery_date date)
  RETURNS TABLE (
    user_id uuid,
    name text,
    phone text,
    balance numeric,
    required numeric,
    shortfall numeric,
    notice_status text,
    addresses jsonb
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO 'public', 'internal'
AS $function$
BEGIN
  IF NOT internal.is_admin_actor('daily_ops:view') THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;
  IF p_delivery_date IS NULL THEN
    RAISE EXCEPTION 'A delivery date is required';
  END IF;

  RETURN QUERY
  SELECT customer.user_id,
         customer.name,
         customer.phone,
         customer.balance,
         customer.required,
         customer.shortfall,
         customer.notice_status,
         COALESCE(
           (
             SELECT jsonb_agg(
               jsonb_build_object(
                 'name', address_rows.name,
                 'phone', address_rows.phone_number,
                 'city', address_rows.city,
                 'pincode', address_rows.pincode
               ) ORDER BY address_rows.name, address_rows.city, address_rows.pincode
             )
             FROM (
               SELECT DISTINCT address.id,
                               address.name,
                               address.phone_number,
                               address.city,
                               address.pincode
               FROM public.subscription_daily_orders AS daily_order
               JOIN public.subscriptions AS subscription
                 ON subscription.id = daily_order.subscription_id
               JOIN public.addresses AS address
                 ON address.id = subscription.address_id
                AND address.user_id = daily_order.user_id
               WHERE daily_order.user_id = customer.user_id
                 AND daily_order.delivery_date = p_delivery_date
                 AND daily_order.status = 'pending'
                 AND daily_order.settlement_hold_reason IS NULL
                 AND GREATEST(daily_order.total_value - daily_order.paid_amount, 0) > 0
                 AND COALESCE(subscription.payment_method, 'wallet') = 'wallet'
                 AND COALESCE(address.is_deleted, false) = false
             ) AS address_rows
           ),
           '[]'::jsonb
         ) AS addresses
  FROM internal.low_balance_customers(p_delivery_date) AS customer
  ORDER BY customer.shortfall DESC, customer.user_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.get_low_balance_customers_with_addresses(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_low_balance_customers_with_addresses(date) TO authenticated, service_role;
