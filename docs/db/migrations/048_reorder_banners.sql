-- Migration 048: atomically save the order used by the homepage banner carousel.
-- Apply this migration before deploying admin code that calls reorder_banners.
BEGIN;

CREATE OR REPLACE FUNCTION public.reorder_banners(p_banner_ids uuid[])
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_banner_count integer;
BEGIN
  IF auth.uid() IS NULL
     OR NOT (
       COALESCE(public.is_super_admin(), false)
       OR COALESCE(public.has_permission('banners:edit'), false)
     ) THEN
    RAISE EXCEPTION 'Not authorized to reorder banners' USING ERRCODE = '42501';
  END IF;

  IF p_banner_ids IS NULL
     OR array_position(p_banner_ids, NULL) IS NOT NULL
     OR cardinality(p_banner_ids) <> (
       SELECT count(DISTINCT banner_id) FROM unnest(p_banner_ids) AS banner_id
     ) THEN
    RAISE EXCEPTION 'Banner IDs must be a unique, non-null list';
  END IF;

  LOCK TABLE public.banners IN SHARE ROW EXCLUSIVE MODE;
  SELECT count(*) INTO v_banner_count FROM public.banners;

  IF cardinality(p_banner_ids) <> v_banner_count
     OR EXISTS (
       SELECT 1 FROM public.banners AS b
       WHERE NOT (b.id = ANY(p_banner_ids))
     ) THEN
    RAISE EXCEPTION 'Banner list changed. Refresh and try again.';
  END IF;

  UPDATE public.banners AS b
  SET display_order = ordered.ordinality::integer
  FROM unnest(p_banner_ids) WITH ORDINALITY AS ordered(banner_id, ordinality)
  WHERE b.id = ordered.banner_id;
END;
$$;

REVOKE ALL ON FUNCTION public.reorder_banners(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reorder_banners(uuid[]) TO authenticated;

COMMIT;
