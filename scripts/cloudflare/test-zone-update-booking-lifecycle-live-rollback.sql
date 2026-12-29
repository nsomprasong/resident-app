-- SQL authorization proof only. The inner subtransaction rolls back all
-- generated fixtures and their immutable audit events; no real user tokens
-- are issued and no pre-existing business records are modified.
DO $test$
DECLARE
  v_actor uuid; v_auth uuid; v_epoch integer;
  v_prefix text := '__CF_MUTATION_ROLLBACK_TEST_'||gen_random_uuid()::text;
  v_zone uuid; v_type uuid := gen_random_uuid(); v_guest uuid := gen_random_uuid();
  v_room uuid := gen_random_uuid(); v_room2 uuid := gen_random_uuid();
  v_booking uuid := gen_random_uuid(); v_booking2 uuid := gen_random_uuid();
  v_link uuid := gen_random_uuid(); v_link2 uuid := gen_random_uuid();
  v_order uuid := gen_random_uuid(); v_delivered uuid := gen_random_uuid();
  v_result jsonb; v_proof jsonb;
  v_stale_denied boolean := false; v_invalid_denied boolean := false; v_direct_denied boolean := false;
BEGIN
  SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
    FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
      AND p.code IN ('settings.manage','booking.lifecycle')
    GROUP BY e.id,e.auth_user_id,e.session_epoch,r.code HAVING count(DISTINCT p.code)=2
    ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
  BEGIN
    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated',
      'app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_zone := (public.resident_create_zone(v_prefix)->>'id')::uuid;
    RESET ROLE;
    INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES(v_type,v_prefix,500,now());
    INSERT INTO public.rooms(id,number,zone_id,room_type_id,updated_at) VALUES
      (v_room,v_prefix||'-1',v_zone,v_type,now()),(v_room2,v_prefix||'-2',v_zone,v_type,now());
    INSERT INTO public.guests(id,first_name,last_name,updated_at) VALUES(v_guest,v_prefix,'TEST',now());
    INSERT INTO public.bookings(id,reference,status,check_in,check_out,guest_id,updated_at) VALUES
      (v_booking,v_prefix||'-B1','PENDING','2099-01-01','2099-01-02',v_guest,now()),
      (v_booking2,v_prefix||'-B2','CONFIRMED','2099-01-01','2099-01-02',v_guest,now());
    INSERT INTO public.booking_rooms(id,booking_id,room_id,rate) VALUES(v_link,v_booking,v_room,500),(v_link2,v_booking2,v_room2,500);
    INSERT INTO public.orders(id,number,status,booking_id,updated_at) VALUES
      (v_order,v_prefix||'-O1','READY',v_booking,now()),(v_delivered,v_prefix||'-O2','DELIVERED',v_booking,now());

    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated',
      'app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
    BEGIN PERFORM public.resident_update_zone(v_zone,v_prefix||'-DENIED',false);
    EXCEPTION WHEN insufficient_privilege THEN v_stale_denied:=true; END;
    IF NOT v_stale_denied THEN RAISE EXCEPTION 'STALE_UPDATE_ALLOWED'; END IF;
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated',
      'app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_result:=public.resident_update_zone(v_zone,v_prefix||'-RENAMED',false);
    IF v_result->>'name'<>v_prefix||'-RENAMED' OR (v_result->>'isActive')::boolean OR (v_result->>'roomCount')::integer<>2
      THEN RAISE EXCEPTION 'ZONE_UPDATE_CONTRACT_MISMATCH'; END IF;
    PERFORM public.resident_update_zone(v_zone,NULL,true);
    BEGIN UPDATE public.bookings SET status='CANCELLED' WHERE id=v_booking;
    EXCEPTION WHEN insufficient_privilege THEN v_direct_denied:=true; END;
    IF NOT v_direct_denied THEN RAISE EXCEPTION 'DIRECT_BOOKING_UPDATE_ALLOWED'; END IF;
    BEGIN PERFORM public.resident_change_booking_status(v_booking,'CHECKED_OUT');
    EXCEPTION WHEN invalid_parameter_value THEN v_invalid_denied:=true; END;
    IF NOT v_invalid_denied THEN RAISE EXCEPTION 'INVALID_TRANSITION_ALLOWED'; END IF;
    v_result:=public.resident_change_booking_status(v_booking,'CHECKED_IN');
    IF v_result->>'status'<>'CHECKED_IN' THEN RAISE EXCEPTION 'CHECKIN_FAILED'; END IF;
    RESET ROLE;
    IF NOT EXISTS(SELECT 1 FROM public.rooms WHERE id=v_room AND status='OCCUPIED') THEN RAISE EXCEPTION 'OCCUPANCY_FAILED'; END IF;
    SET LOCAL ROLE authenticated;
    v_result:=public.resident_change_booking_status(v_booking,'CHECKED_OUT');
    IF v_result->>'status'<>'CHECKED_OUT' OR (v_result->>'cancelledUnfinishedOrders')::integer<>1 THEN RAISE EXCEPTION 'CHECKOUT_FAILED'; END IF;
    v_result:=public.resident_change_booking_status(v_booking2,'CANCELLED');
    IF v_result->>'status'<>'CANCELLED' THEN RAISE EXCEPTION 'CANCELLATION_FAILED'; END IF;
    RESET ROLE;
    IF NOT EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone AND name=v_prefix||'-RENAMED' AND is_active)
      OR NOT EXISTS(SELECT 1 FROM public.rooms WHERE id=v_room AND status='CLEANING')
      OR NOT EXISTS(SELECT 1 FROM public.rooms WHERE id=v_room2 AND status='AVAILABLE')
      OR NOT EXISTS(SELECT 1 FROM public.room_inspections WHERE booking_room_id=v_link AND status='PENDING')
      OR NOT EXISTS(SELECT 1 FROM public.orders WHERE id=v_order AND status='CANCELLED')
      OR NOT EXISTS(SELECT 1 FROM public.orders WHERE id=v_delivered AND status='DELIVERED')
      THEN RAISE EXCEPTION 'RELATED_STATE_MISMATCH'; END IF;
    IF (SELECT count(*) FROM public.audit_logs WHERE entity_id=v_zone::text AND action='ZONE_UPDATED' AND actor_employee_id=v_actor AND actor_auth_user_id=v_auth)<>2
      OR NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_zone::text AND action='ZONE_DEACTIVATE_WITH_ROOMS' AND actor_employee_id=v_actor)
      OR (SELECT count(*) FROM public.audit_logs WHERE entity_id IN(v_booking::text,v_booking2::text) AND action='BOOKING_STATUS_CHANGED' AND actor_employee_id=v_actor AND actor_auth_user_id=v_auth)<>3
      THEN RAISE EXCEPTION 'AUDIT_ACTOR_OR_COUNT_MISMATCH'; END IF;
    v_proof:=jsonb_build_object('zone_update',true,'zone_room_count',true,'stale_denied',v_stale_denied,
      'direct_write_denied',v_direct_denied,'invalid_transition_denied',v_invalid_denied,'checkin',true,'checkout',true,
      'cancel_booking',true,'room_inspection',true,'kitchen_order_cancel',true,'audit_verified',true);
    RAISE SQLSTATE 'PZ002' USING MESSAGE='Intentional rollback of synthetic fixtures';
  EXCEPTION WHEN SQLSTATE 'PZ002' THEN NULL;
  END;
  IF EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone) OR EXISTS(SELECT 1 FROM public.room_types WHERE id=v_type)
    OR EXISTS(SELECT 1 FROM public.guests WHERE id=v_guest) OR EXISTS(SELECT 1 FROM public.rooms WHERE id IN(v_room,v_room2))
    OR EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_booking2))
    OR EXISTS(SELECT 1 FROM public.booking_rooms WHERE id IN(v_link,v_link2))
    OR EXISTS(SELECT 1 FROM public.room_inspections WHERE booking_room_id IN(v_link,v_link2))
    OR EXISTS(SELECT 1 FROM public.orders WHERE id IN(v_order,v_delivered))
    OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_zone::text,v_booking::text,v_booking2::text))
    THEN RAISE EXCEPTION 'SYNTHETIC_ROLLBACK_FAILED'; END IF;
  PERFORM set_config('resident.workflow_rollback_proof',(v_proof||jsonb_build_object('rollback_verified',true))::text,true);
END $test$;
SELECT current_setting('resident.workflow_rollback_proof',true)::jsonb AS proof;
