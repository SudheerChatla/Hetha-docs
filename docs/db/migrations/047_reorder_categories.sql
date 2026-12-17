-- Migration 047: transactionally save the customer-facing category order.
-- Apply this migration before deploying admin code that calls reorder_categories.
BEGIN;

CREATE OR REPLACE FUNCTION public.reorder_categories(p_category_ids uuid[])
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_category_count integer;
BEGIN
  IF auth.uid() IS NULL
     OR NOT (
       COALESCE(public.is_super_admin(), false)
       OR COALESCE(public.has_permission('categories:edit'), false)
     ) THEN
    RAISE EXCEPTION 'Not authorized to reorder categories' USING ERRCODE = '42501';
  END IF;

  IF p_category_ids IS NULL
     OR array_position(p_category_ids, NULL) IS NOT NULL
     OR cardinality(p_category_ids) <> (
       SELECT count(DISTINCT category_id) FROM unnest(p_category_ids) AS category_id
     ) THEN
    RAISE EXCEPTION 'Category IDs must be a unique, non-null list';
  END IF;

  -- Serialize category edits while validating the submitted full list and
  -- assigning contiguous order values, so the save cannot be partially applied.
  LOCK TABLE public.categories IN SHARE ROW EXCLUSIVE MODE;
  SELECT count(*) INTO v_category_count FROM public.categories;

  IF cardinality(p_category_ids) <> v_category_count
     OR EXISTS (
       SELECT 1 FROM public.categories AS c
       WHERE NOT (c.id = ANY(p_category_ids))
     ) THEN
    RAISE EXCEPTION 'Category list changed. Refresh and try again.';
  END IF;

  UPDATE public.categories AS c
  SET display_order = ordered.ordinality::integer
  FROM unnest(p_category_ids) WITH ORDINALITY AS ordered(category_id, ordinality)
  WHERE c.id = ordered.category_id;
END;
$$;

REVOKE ALL ON FUNCTION public.reorder_categories(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reorder_categories(uuid[]) TO authenticated;

COMMIT;
