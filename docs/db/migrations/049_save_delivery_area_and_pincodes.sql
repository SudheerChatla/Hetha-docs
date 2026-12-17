-- Migration 049: save delivery-area settings and pincode edits atomically.
-- Apply before deploying the admin form that calls save_delivery_area_with_pincodes.
BEGIN;

CREATE OR REPLACE FUNCTION public.save_delivery_area_with_pincodes(
  p_area_id uuid,
  p_area_data jsonb,
  p_pincodes text[],
  p_expected_pincodes text[]
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_current_pincodes text[];
  v_conflicting_pincodes text[];
  v_frequency bigint;
BEGIN
  IF auth.uid() IS NULL
     OR NOT (
       COALESCE(public.is_super_admin(), false)
       OR COALESCE(public.has_permission('pincodes:edit'), false)
     ) THEN
    RAISE EXCEPTION 'Not authorized to edit delivery areas' USING ERRCODE = '42501';
  END IF;

  IF p_area_data IS NULL OR jsonb_typeof(p_area_data) <> 'object' THEN
    RAISE EXCEPTION 'Area settings must be an object' USING ERRCODE = '22023';
  END IF;
  IF p_pincodes IS NULL OR p_expected_pincodes IS NULL
     OR array_position(p_pincodes, NULL) IS NOT NULL
     OR array_position(p_expected_pincodes, NULL) IS NOT NULL
     OR cardinality(p_pincodes) <> (SELECT count(DISTINCT pincode) FROM unnest(p_pincodes) AS pincode)
     OR cardinality(p_expected_pincodes) <> (SELECT count(DISTINCT pincode) FROM unnest(p_expected_pincodes) AS pincode)
     OR EXISTS (SELECT 1 FROM unnest(p_pincodes) AS pincode WHERE pincode !~ '^[0-9]{6}$')
     OR EXISTS (SELECT 1 FROM unnest(p_expected_pincodes) AS pincode WHERE pincode !~ '^[0-9]{6}$') THEN
    RAISE EXCEPTION 'Pincodes must be unique, valid 6-digit values' USING ERRCODE = '22023';
  END IF;

  IF nullif(btrim(p_area_data->>'display_name'), '') IS NULL
     OR p_area_data->>'is_active' IS NULL
     OR p_area_data->>'is_active' NOT IN ('true', 'false') THEN
    RAISE EXCEPTION 'Area name and serviceability are required' USING ERRCODE = '22023';
  END IF;
  BEGIN
    v_frequency := (p_area_data->>'delivary_frequency')::bigint;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Delivery frequency must be a whole number of 1 or more' USING ERRCODE = '22023';
  END;
  IF v_frequency < 1 THEN
    RAISE EXCEPTION 'Delivery frequency must be a whole number of 1 or more' USING ERRCODE = '22023';
  END IF;
  IF v_frequency > 1 AND nullif(p_area_data->>'reference_date', '') IS NULL THEN
    RAISE EXCEPTION 'A reference date is required when delivery is not daily' USING ERRCODE = '22023';
  END IF;

  -- Serialize pincode edits so two admins cannot overwrite each other's draft.
  LOCK TABLE public.pincodes IN SHARE ROW EXCLUSIVE MODE;
  PERFORM 1 FROM public.delivery_areas WHERE id = p_area_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Delivery area not found' USING ERRCODE = 'P0002';
  END IF;

  SELECT COALESCE(array_agg(p.pincode ORDER BY p.pincode), ARRAY[]::text[])
    INTO v_current_pincodes
  FROM public.pincodes AS p
  WHERE p.area_id = p_area_id;

  IF v_current_pincodes IS DISTINCT FROM (
    SELECT COALESCE(array_agg(expected.pincode ORDER BY expected.pincode), ARRAY[]::text[])
    FROM unnest(p_expected_pincodes) AS expected(pincode)
  ) THEN
    RAISE EXCEPTION 'Pincode list changed elsewhere. Refresh and try again.' USING ERRCODE = '40001';
  END IF;

  SELECT array_agg(requested.pincode ORDER BY requested.pincode)
    INTO v_conflicting_pincodes
  FROM unnest(p_pincodes) AS requested(pincode)
  JOIN public.pincodes AS existing ON existing.pincode = requested.pincode
  WHERE existing.area_id <> p_area_id;
  IF v_conflicting_pincodes IS NOT NULL THEN
    RAISE EXCEPTION 'Pincode(s) already assigned to another area: %', array_to_string(v_conflicting_pincodes, ', ')
      USING ERRCODE = '23505';
  END IF;

  UPDATE public.delivery_areas
  SET display_name = btrim(p_area_data->>'display_name'),
      support_email = nullif(btrim(p_area_data->>'support_email'), ''),
      support_phone = nullif(btrim(p_area_data->>'support_phone'), ''),
      support_hours = nullif(btrim(p_area_data->>'support_hours'), ''),
      order_cutoff_time = nullif(p_area_data->>'order_cutoff_time', '')::time,
      cancellation_cutoff_time = nullif(p_area_data->>'cancellation_cutoff_time', '')::time,
      delivary_frequency = v_frequency,
      reference_date = nullif(p_area_data->>'reference_date', '')::date,
      is_active = (p_area_data->>'is_active')::boolean,
      updated_at = now()
  WHERE id = p_area_id;

  DELETE FROM public.pincodes AS existing
  WHERE existing.area_id = p_area_id
    AND NOT (existing.pincode = ANY(p_pincodes));

  -- Keep existing pincode rows (and their COD settings) and add only new ones.
  INSERT INTO public.pincodes (area_id, pincode)
  SELECT p_area_id, requested.pincode
  FROM unnest(p_pincodes) AS requested(pincode)
  WHERE NOT EXISTS (
    SELECT 1 FROM public.pincodes AS existing
    WHERE existing.area_id = p_area_id AND existing.pincode = requested.pincode
  );
END;
$$;

REVOKE ALL ON FUNCTION public.save_delivery_area_with_pincodes(uuid, jsonb, text[], text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_delivery_area_with_pincodes(uuid, jsonb, text[], text[]) TO authenticated;

COMMIT;
