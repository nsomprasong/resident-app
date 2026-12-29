-- SQL policy verification only: simulate verified request claims inside the
-- database. No login tokens are generated and no real user records are changed.
-- The nested subtransaction ALWAYS rolls back test writes, even on success.
DO $test$
DECLARE
  v_actor uuid;
  v_auth uuid;
  v_epoch integer;
  v_name text := '__CF_ZONE_ROLLBACK_TEST_' || gen_random_uuid()::text;
  v_id uuid;
  v_result jsonb;
  v_proof jsonb;
  v_stale_denied boolean := false;
  v_unmapped_denied boolean := false;
BEGIN
  SELECT e.id, e.auth_user_id, e.session_epoch INTO STRICT v_actor, v_auth, v_epoch
    FROM public.employees e JOIN public.roles r ON r.id = e.role_id
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id
    WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL
      AND r.is_active AND p.code = 'settings.manage'
    ORDER BY (r.code = 'ADMIN') DESC, e.id LIMIT 1;
  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claim.sub', v_auth::text, true);
    PERFORM set_config('request.jwt.claims', jsonb_build_object('sub',v_auth,'role','authenticated',
      'app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint + 1))::text, true);
    BEGIN
      PERFORM public.resident_create_zone(v_name);
    EXCEPTION WHEN insufficient_privilege THEN v_stale_denied := true;
    END;
    IF NOT v_stale_denied THEN RAISE EXCEPTION 'STALE_SESSION_WAS_ALLOWED'; END IF;
    PERFORM set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000000',true);
    PERFORM set_config('request.jwt.claims','{"sub":"00000000-0000-4000-8000-000000000000","role":"authenticated","app_metadata":{"session_epoch":0}}',true);
    BEGIN
      PERFORM public.resident_create_zone(v_name);
    EXCEPTION WHEN insufficient_privilege THEN v_unmapped_denied := true;
    END;
    IF NOT v_unmapped_denied THEN RAISE EXCEPTION 'UNMAPPED_WAS_ALLOWED'; END IF;
    PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated',
      'app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_result := public.resident_create_zone(v_name);
    v_id := (v_result->>'id')::uuid;
    RESET ROLE;
    IF NOT EXISTS(SELECT 1 FROM public.zones WHERE id=v_id AND name=v_name AND is_active)
      OR NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_id::text
        AND actor_employee_id=v_actor AND actor_auth_user_id=v_auth AND action='ZONE_CREATED')
      THEN RAISE EXCEPTION 'WRITE_OR_AUDIT_NOT_VERIFIED'; END IF;
    v_proof := jsonb_build_object('authorized_insert',true,'audit_verified',true,
      'stale_denied',v_stale_denied,'unmapped_denied',v_unmapped_denied);
    RAISE SQLSTATE 'PZ001' USING MESSAGE='Intentional rollback of only synthetic test writes';
  EXCEPTION WHEN SQLSTATE 'PZ001' THEN NULL;
  END;
  IF EXISTS(SELECT 1 FROM public.zones WHERE name=v_name)
    OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_id::text)
    THEN RAISE EXCEPTION 'ROLLBACK_ASSERTION_FAILED'; END IF;
  PERFORM set_config('resident.zone_rollback_proof',
    (v_proof || jsonb_build_object('rollback_verified',true))::text,true);
END
$test$;
SELECT current_setting('resident.zone_rollback_proof',true)::jsonb AS proof;
