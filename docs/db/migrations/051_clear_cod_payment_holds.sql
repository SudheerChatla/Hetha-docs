-- Migration 037 compared every paid subscription order against wallet ledger
-- entries without excluding cash-on-delivery subscriptions. COD orders do not
-- create wallet transactions, so this exact mismatch is a false hold for COD.
-- Clear only those rows where the order is COD, marked paid, has no linked
-- subscription wallet entries, and has not recorded any wallet amount paid.
BEGIN;

UPDATE public.subscription_daily_orders AS order_row
SET settlement_hold_reason = NULL
FROM public.subscriptions AS subscription
WHERE subscription.id = order_row.subscription_id
  AND COALESCE(subscription.payment_method, 'wallet') <> 'wallet'
  AND order_row.payment_status = 'paid'
  AND order_row.paid_amount = 0
  AND order_row.settlement_hold_reason = 'Marked paid, but no wallet transaction is linked to this order'
  AND NOT EXISTS (
    SELECT 1
    FROM public.wallet_transactions AS wallet_transaction
    WHERE wallet_transaction.reference_type = 'subscription'
      AND wallet_transaction.reference_id = order_row.id
  );

COMMIT;
