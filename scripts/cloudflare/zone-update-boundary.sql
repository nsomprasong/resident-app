-- Zone update is separate from the existing insert-only capability.
BEGIN;
CREATE ROLE resident_zone_update_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public, resident_ops TO resident_zone_update_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_zone_update_executor;
GRANT SELECT (id, auth_user_id, role_id, is_active, must_reset_password, session_epoch)
  ON public.employees TO resident_zone_update_executor;
GRANT SELECT (id, is_active) ON public.roles TO resident_zone_update_executor;
GRANT SELECT (role_id, permission_id) ON public.role_permissions TO resident_zone_update_executor;
GRANT SELECT (id, code) ON public.permissions TO resident_zone_update_executor;
CREATE POLICY resident_zone_update_actor_lookup ON public.employees FOR SELECT TO resident_zone_update_executor
  USING (auth_user_id = (SELECT nullif(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub', '')::uuid));
GRANT SELECT (id, name, is_active), UPDATE (name, is_active, updated_at) ON public.zones TO resident_zone_update_executor;
GRANT SELECT (zone_id) ON public.rooms TO resident_zone_update_executor;
GRANT INSERT (actor_employee_id, actor_auth_user_id, action, entity_type, entity_id, metadata)
  ON public.audit_logs TO resident_zone_update_executor;

CREATE FUNCTION resident_ops.update_zone(p_zone_id uuid, p_name text, p_is_active boolean)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb;
  v_auth_id uuid := nullif(v_claims ->> 'sub', '')::uuid;
  v_epoch text := coalesce(v_claims -> 'app_metadata' ->> 'session_epoch', '0');
  v_actor_id uuid;
  v_old_name text;
  v_name text;
  v_is_active boolean;
  v_room_count integer;
BEGIN
  IF v_auth_id IS NULL OR v_claims ->> 'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims ->> 'is_anonymous', 'false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Zone update is not authorized' USING ERRCODE = '42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='settings.manage';
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Zone update is not authorized' USING ERRCODE='42501'; END IF;
  IF p_zone_id IS NULL OR (p_name IS NULL AND p_is_active IS NULL)
    OR (p_name IS NOT NULL AND btrim(p_name) !~ '[^[:space:]]') THEN
    RAISE EXCEPTION 'Invalid zone update' USING ERRCODE='22023';
  END IF;
  SELECT z.name, z.is_active INTO v_old_name,v_is_active FROM public.zones z WHERE z.id=p_zone_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Zone not found' USING ERRCODE='P0002'; END IF;
  SELECT count(*)::integer INTO v_room_count FROM public.rooms WHERE zone_id=p_zone_id;
  v_name := coalesce(btrim(p_name),v_old_name);
  v_is_active := coalesce(p_is_active,v_is_active);
  UPDATE public.zones SET name=v_name,is_active=v_is_active,updated_at=now() WHERE id=p_zone_id;
  IF p_is_active IS FALSE AND v_room_count > 0 THEN
    INSERT INTO public.audit_logs (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
      VALUES (v_actor_id,v_auth_id,'ZONE_DEACTIVATE_WITH_ROOMS','ZONE',p_zone_id::text,
        jsonb_build_object('name',v_old_name,'roomCount',v_room_count));
  END IF;
  INSERT INTO public.audit_logs (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES (v_actor_id,v_auth_id,'ZONE_UPDATED','ZONE',p_zone_id::text,
      jsonb_build_object('name',v_name,'isActive',v_is_active,'roomCount',v_room_count));
  RETURN jsonb_build_object('id',p_zone_id,'name',v_name,'isActive',v_is_active,'roomCount',v_room_count);
END;
$fn$;
GRANT resident_zone_update_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.update_zone(uuid,text,boolean) OWNER TO resident_zone_update_executor;
REVOKE SET OPTION FOR resident_zone_update_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_zone_update_executor;
REVOKE ALL ON FUNCTION resident_ops.update_zone(uuid,text,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.update_zone(uuid,text,boolean) TO authenticated;

CREATE FUNCTION public.resident_update_zone(p_zone_id uuid,p_name text,p_is_active boolean)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $fn$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
    RAISE EXCEPTION 'Zone update is not authorized' USING ERRCODE='42501';
  END IF;
  RETURN resident_ops.update_zone(p_zone_id,p_name,p_is_active);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_update_zone(uuid,text,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_update_zone(uuid,text,boolean) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
