-- Temporary admin control for shared-database testing.
-- Users are excluded from admin-generated inbox and push notifications until
-- an administrator checks them on the Push Notifications page.
ALTER TABLE public.users
  ADD COLUMN IF NOT EXISTS admin_notifications_enabled boolean NOT NULL DEFAULT false;

COMMENT ON COLUMN public.users.admin_notifications_enabled IS
  'Temporary admin allowlist for generated notifications during shared-database testing.';
