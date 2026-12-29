-- Non-destructive SQL proof using rollback-only synthetic fixtures and
-- simulated request claims. Never issue a real token or touch existing records.
DO $test$
DECLARE
  v_actor uuid; v_auth uuid; v_epoch integer;
  v_prefix text:='__CF_RESOURCE_ROLLBACK_TEST_'||gen_random_uuid()::text;
  v_zone uuid:=gen_random_uuid(); v_type uuid:=gen_random_uuid(); v_guest uuid:=gen_random_uuid();
  v_room uuid:=gen_random_uuid(); v_raft uuid:=gen_random_uuid(); v_bad uuid:=gen_random_uuid();
  v_booking uuid:=gen_random_uuid(); v_other uuid:=gen_random_uuid(); v_next uuid:=gen_random_uuid();
  v_added jsonb; v_proof jsonb; v_denied boolean;
  v_room_link uuid;
BEGIN
  SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
    FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active AND p.code='resource.manage'
    ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
  BEGIN
    INSERT INTO public.zones(id,name,updated_at) VALUES(v_zone,v_prefix,now());
    INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES(v_type,v_prefix,500.50,now());
    INSERT INTO public.rooms(id,number,zone_id,room_type_id,status,updated_at) VALUES
      (v_room,v_prefix||'-R1',v_zone,v_type,'CLEANING',now()),(v_bad,v_prefix||'-R2',v_zone,v_type,'MAINTENANCE',now());
    INSERT INTO public.rafts(id,number,name,base_price,updated_at) VALUES(v_raft,v_prefix||'-A',v_prefix,250.25,now());
    INSERT INTO public.guests(id,first_name,last_name,updated_at) VALUES(v_guest,v_prefix,'TEST',now());
    INSERT INTO public.bookings(id,reference,status,check_in,check_out,guest_id,updated_at) VALUES
      (v_booking,v_prefix||'-B1','CHECKED_IN','2099-01-01','2099-01-04',v_guest,now()),
      (v_other,v_prefix||'-B2','PENDING','2099-01-02','2099-01-04',v_guest,now()),
      (v_next,v_prefix||'-B3','PENDING','2099-01-04','2099-01-05',v_guest,now());

    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated',
      'app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
    v_denied:=false;
    BEGIN PERFORM public.resident_add_booking_resources(v_booking,ARRAY[v_room],ARRAY[v_raft]);
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'STALE_SESSION_ALLOWED'; END IF;
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated',
      'app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_denied:=false;
    BEGIN INSERT INTO public.booking_rooms(id,booking_id,room_id,rate) VALUES(gen_random_uuid(),v_booking,v_room,0);
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'DIRECT_RESOURCE_INSERT_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_add_booking_resources(v_booking,ARRAY[v_bad],ARRAY[v_raft]);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ROOM_NOT_AVAILABLE'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'MAINTENANCE_ROOM_ALLOWED'; END IF;
    RESET ROLE;
    IF EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id=v_booking) OR EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_booking)
      THEN RAISE EXCEPTION 'PARTIAL_WRITE'; END IF;
    SET LOCAL ROLE authenticated;
    v_added:=public.resident_add_booking_resources(v_booking,ARRAY[v_room],ARRAY[v_raft]);
    IF v_added IS DISTINCT FROM jsonb_build_object('roomCount',1,'raftCount',1,'nights',3) THEN RAISE EXCEPTION 'WRONG_RESOURCE_RESULT'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_add_booking_resources(v_booking,ARRAY[v_room],ARRAY[v_raft]);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ALREADY_ADDED'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'DUPLICATE_CHARGE_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_add_booking_resources(v_other,ARRAY[v_room],ARRAY[]::uuid[]);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM LIKE 'ROOM_CONFLICT:%'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'OVERLAPPING_ROOM_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_add_booking_resources(v_other,ARRAY[]::uuid[],ARRAY[v_raft]);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM LIKE 'RAFT_CONFLICT:%'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'OVERLAPPING_RAFT_ALLOWED'; END IF;
    PERFORM public.resident_add_booking_resources(v_next,ARRAY[v_room],ARRAY[v_raft]);
    RESET ROLE;
    SELECT id INTO STRICT v_room_link FROM public.booking_rooms WHERE booking_id=v_booking AND room_id=v_room AND rate=500.50 AND is_extra;
    IF NOT EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id=v_booking AND raft_id=v_raft AND rate=250.25 AND is_extra)
      OR NOT EXISTS(SELECT 1 FROM public.rooms WHERE id=v_room AND status='OCCUPIED')
      OR NOT EXISTS(SELECT 1 FROM public.room_inspections WHERE booking_room_id=v_room_link AND status='PENDING')
      OR (SELECT count(*) FROM public.charges WHERE booking_id=v_booking)<>2
      OR NOT EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_booking AND type='ROOM' AND amount=1501.50)
      OR NOT EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_booking AND type='RAFT' AND amount=750.75)
      OR (SELECT count(*) FROM public.charges WHERE booking_id=v_other)<>0
      OR (SELECT count(*) FROM public.charges WHERE booking_id=v_next)<>2
      OR NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_booking::text AND action='BOOKING_RESOURCES_ADDED'
        AND actor_employee_id=v_actor AND actor_auth_user_id=v_auth AND metadata=v_added)
      THEN RAISE EXCEPTION 'RESOURCE_SIDE_EFFECT_MISMATCH'; END IF;
    v_proof:=jsonb_build_object('stale_session_denied',true,'direct_insert_denied',true,'maintenance_denied',true,
      'no_partial_write',true,'resource_add',true,'duplicate_denied',true,'room_conflict_denied',true,'raft_conflict_denied',true,
      'exclusive_checkout',true,'price_and_charge',true,'inspection_and_occupancy',true,'audit_actor',true);
    RAISE SQLSTATE 'PZ003' USING MESSAGE='Intentional rollback of synthetic fixtures';
  EXCEPTION WHEN SQLSTATE 'PZ003' THEN NULL;
  END;
  IF EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone)
    OR EXISTS(SELECT 1 FROM public.room_types WHERE id=v_type) OR EXISTS(SELECT 1 FROM public.guests WHERE id=v_guest)
    OR EXISTS(SELECT 1 FROM public.rooms WHERE id IN(v_room,v_bad)) OR EXISTS(SELECT 1 FROM public.rafts WHERE id=v_raft)
    OR EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_other,v_next))
    OR EXISTS(SELECT 1 FROM public.booking_rooms WHERE booking_id IN(v_booking,v_other,v_next))
    OR EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id IN(v_booking,v_other,v_next))
    OR EXISTS(SELECT 1 FROM public.charges WHERE booking_id IN(v_booking,v_other,v_next))
    OR EXISTS(SELECT 1 FROM public.room_inspections WHERE booking_room_id=v_room_link)
    OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_booking::text,v_other::text,v_next::text))
    THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
  PERFORM set_config('resident.resource_rollback_proof',(v_proof||jsonb_build_object('rollback_verified',true))::text,true);
END $test$;
SELECT current_setting('resident.resource_rollback_proof',true)::jsonb AS proof;
