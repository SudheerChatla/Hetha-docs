-- Apply before deploying the admin code that calls get_my_admin_access().
-- Reads the caller's current active role and permissions on every request.
BEGIN;

CREATE OR REPLACE FUNCTION public.get_my_admin_access()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'adminName', au.admin_name,
    'permissions', CASE
      WHEN r.role = 'super_admin' THEN jsonb_build_array('super_admin')
      ELSE COALESCE((
        SELECT jsonb_agg(arp.permission)
        FROM public.admin_role_permissions AS arp
        WHERE arp.role_id = au.role_id
      ), '[]'::jsonb)
    END
  )
  FROM public.admin_users AS au
  JOIN public.roles AS r ON r.id = au.role_id
  WHERE au.user_id = (SELECT auth.uid())
    AND au.is_active = true
  LIMIT 1;
$$;

REVOKE ALL ON FUNCTION public.get_my_admin_access() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_admin_access() TO authenticated, service_role;

COMMIT;
