-- Supabase-hosted auth schema is owned by supabase_admin; postgres cannot
-- grant its USAGE to our limited function owner. Keep that restriction.
-- The public invoker verifies auth.uid(); the private function independently
-- reads PostgREST's verified, transaction-scoped JWT claims, not arguments.
BEGIN;

ALTER POLICY resident_zone_actor_lookup ON public.employees
  USING (auth_user_id = (SELECT nullif(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', ''
  )::uuid));

GRANT resident_zone_executor TO CURRENT_USER WITH SET TRUE;
GRANT CREATE ON SCHEMA resident_ops TO resident_zone_executor;
SET LOCAL ROLE resident_zone_executor;

CREATE OR REPLACE FUNCTION resident_ops.create_zone(p_name text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb;
  v_auth_id uuid := nullif(v_claims ->> 'sub', '')::uuid;
  v_epoch text := coalesce(v_claims -> 'app_metadata' ->> 'session_epoch', '0');
  v_actor_id uuid;
  v_zone_id uuid := gen_random_uuid();
  v_name text := btrim(p_name);
BEGIN
  IF v_auth_id IS NULL OR v_claims ->> 'role' IS DISTINCT FROM 'authenticated'
      OR coalesce(v_claims ->> 'is_anonymous', 'false') <> 'false'
      OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Zone creation is not authorized' USING ERRCODE = '42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e
    JOIN public.roles r ON r.id = e.role_id
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id
    WHERE e.auth_user_id = v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch = v_epoch::bigint AND r.is_active AND p.code = 'settings.manage';
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Zone creation is not authorized' USING ERRCODE = '42501';
  END IF;
  IF v_name IS NULL OR v_name = '' OR v_name !~ '[^[:space:]]' THEN
    RAISE EXCEPTION 'Zone name is required' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.zones (id, name, is_active, created_at, updated_at)
    VALUES (v_zone_id, v_name, true, now(), now());
  INSERT INTO public.audit_logs (actor_employee_id, actor_auth_user_id, action,
    entity_type, entity_id, metadata)
    VALUES (v_actor_id, v_auth_id, 'ZONE_CREATED', 'ZONE', v_zone_id::text,
      jsonb_build_object('name', v_name, 'isActive', true));
  RETURN jsonb_build_object('id', v_zone_id, 'name', v_name, 'isActive', true, 'roomCount', 0);
END;
$function$;

RESET ROLE;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_zone_executor;
REVOKE SET OPTION FOR resident_zone_executor FROM CURRENT_USER;

CREATE OR REPLACE FUNCTION public.resident_create_zone(p_name text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt() ->> 'sub' THEN
    RAISE EXCEPTION 'Zone creation is not authorized' USING ERRCODE = '42501';
  END IF;
  RETURN resident_ops.create_zone(p_name);
END;
$function$;

NOTIFY pgrst, 'reload schema';
COMMIT;
