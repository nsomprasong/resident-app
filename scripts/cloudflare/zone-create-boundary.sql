-- Single-operation pilot for the Cloudflare migration. Run only after the
-- isolated authorization tests pass. No general app write grants are added.
BEGIN;

CREATE ROLE resident_zone_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE
  NOREPLICATION NOBYPASSRLS;
CREATE SCHEMA resident_ops;
REVOKE ALL ON SCHEMA resident_ops FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public, auth TO resident_zone_executor;
GRANT USAGE, CREATE ON SCHEMA resident_ops TO resident_zone_executor;
GRANT EXECUTE ON FUNCTION auth.uid(), auth.jwt() TO resident_zone_executor;

-- The function owner can look up only the caller's authorization fields.
GRANT SELECT (id, auth_user_id, role_id, is_active, must_reset_password, session_epoch)
  ON public.employees TO resident_zone_executor;
GRANT SELECT (id, is_active) ON public.roles TO resident_zone_executor;
GRANT SELECT (role_id, permission_id) ON public.role_permissions TO resident_zone_executor;
GRANT SELECT (id, code) ON public.permissions TO resident_zone_executor;
CREATE POLICY resident_zone_actor_lookup ON public.employees
  FOR SELECT TO resident_zone_executor
  USING (auth_user_id = (SELECT auth.uid()));

-- Insert only; no update/delete privileges on any business or audit table.
GRANT INSERT (id, name, is_active, created_at, updated_at)
  ON public.zones TO resident_zone_executor;
GRANT INSERT (actor_employee_id, actor_auth_user_id, action, entity_type, entity_id, metadata)
  ON public.audit_logs TO resident_zone_executor;

CREATE FUNCTION resident_ops.create_zone(p_name text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_auth_id uuid := auth.uid();
  v_claims jsonb := auth.jwt();
  v_epoch text := coalesce(v_claims -> 'app_metadata' ->> 'session_epoch', '0');
  v_actor_id uuid;
  v_zone_id uuid := gen_random_uuid();
  v_name text := btrim(p_name);
BEGIN
  -- Do not trust user_metadata, caller-supplied actor IDs or stale sessions.
  IF v_auth_id IS NULL OR v_claims ->> 'role' IS DISTINCT FROM 'authenticated'
      OR coalesce(v_claims ->> 'is_anonymous', 'false') <> 'false'
      OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Zone creation is not authorized' USING ERRCODE = '42501';
  END IF;

  SELECT e.id INTO v_actor_id
    FROM public.employees e
    JOIN public.roles r ON r.id = e.role_id
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id
   WHERE e.auth_user_id = v_auth_id
     AND e.is_active AND NOT e.must_reset_password
     AND e.session_epoch = v_epoch::bigint
     AND r.is_active AND p.code = 'settings.manage';

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Zone creation is not authorized' USING ERRCODE = '42501';
  END IF;
  IF v_name IS NULL OR v_name = '' OR v_name !~ '[^[:space:]]' THEN
    RAISE EXCEPTION 'Zone name is required' USING ERRCODE = '22023';
  END IF;

  INSERT INTO public.zones (id, name, is_active, created_at, updated_at)
    VALUES (v_zone_id, v_name, true, now(), now());
  -- Audit must commit atomically with the zone. It cannot be forged by callers.
  INSERT INTO public.audit_logs (actor_employee_id, actor_auth_user_id, action,
    entity_type, entity_id, metadata)
    VALUES (v_actor_id, v_auth_id, 'ZONE_CREATED', 'ZONE', v_zone_id::text,
      jsonb_build_object('name', v_name, 'isActive', true));
  RETURN jsonb_build_object('id', v_zone_id, 'name', v_name, 'isActive', true, 'roomCount', 0);
END;
$function$;

-- Transfer to the constrained, non-login owner; never the postgres super-role.
-- PostgreSQL 16+ role creators may have ADMIN but not SET membership.
-- Only the deployment/admin identity can perform this ownership transfer.
GRANT resident_zone_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.create_zone(text) OWNER TO resident_zone_executor;
REVOKE SET OPTION FOR resident_zone_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_zone_executor;
REVOKE ALL ON FUNCTION resident_ops.create_zone(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA resident_ops TO authenticated;
GRANT EXECUTE ON FUNCTION resident_ops.create_zone(text) TO authenticated;

-- PostgREST exposes only this invoker wrapper. The privileged implementation
-- lives in an unexposed schema and independently verifies caller permission.
CREATE FUNCTION public.resident_create_zone(p_name text)
RETURNS jsonb LANGUAGE sql VOLATILE SECURITY INVOKER SET search_path = ''
AS $function$ SELECT resident_ops.create_zone(p_name) $function$;
REVOKE ALL ON FUNCTION public.resident_create_zone(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.resident_create_zone(text) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
