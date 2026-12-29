-- Synthetic-only rollback proof for the existing resource-management UI RPC.
-- Simulated request claims, no real user token, no pre-existing records changed.
DO $test$
DECLARE
  v_actor uuid; v_auth uuid; v_epoch integer;
  v_prefix text:='__CF_REPLACE_ROLLBACK_TEST_'||gen_random_uuid()::text;
  v_zone uuid:=gen_random_uuid(); v_type uuid:=gen_random_uuid(); v_type2 uuid:=gen_random_uuid();
  v_guest uuid:=gen_random_uuid(); v_group uuid:=gen_random_uuid();
  v_booking uuid:=gen_random_uuid(); v_other uuid:=gen_random_uuid(); v_group_booking uuid:=gen_random_uuid();
  v_old uuid:=gen_random_uuid(); v_new uuid:=gen_random_uuid(); v_blocked uuid:=gen_random_uuid();
  v_group_room uuid:=gen_random_uuid(); v_conflict uuid:=gen_random_uuid();
  v_old_raft uuid:=gen_random_uuid(); v_new_raft uuid:=gen_random_uuid(); v_group_raft uuid:=gen_random_uuid();
  v_link uuid:=gen_random_uuid(); v_inspection uuid:=gen_random_uuid(); v_new_inspection uuid;
  v_new_link uuid; v_result jsonb; v_proof jsonb; v_denied boolean;
  v_old_rooms jsonb; v_old_rafts jsonb; v_new_rooms jsonb; v_new_rafts jsonb;
  v_group_rooms jsonb; v_group_rafts jsonb;
BEGIN
  SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
    FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active AND p.code='resource.manage'
    ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
  BEGIN
    INSERT INTO public.zones(id,name,updated_at) VALUES(v_zone,v_prefix,now());
    INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES(v_type,v_prefix||'-T1',500.50,now()),(v_type2,v_prefix||'-T2',800.50,now());
    INSERT INTO public.rooms(id,number,zone_id,room_type_id,status,updated_at) VALUES
      (v_old,v_prefix||'-R1',v_zone,v_type,'OCCUPIED',now()),(v_new,v_prefix||'-R2',v_zone,v_type2,'AVAILABLE',now()),
      (v_blocked,v_prefix||'-R3',v_zone,v_type,'MAINTENANCE',now()),(v_conflict,v_prefix||'-R4',v_zone,v_type,'AVAILABLE',now()),
      (v_group_room,v_prefix||'-R5',v_zone,v_type,'AVAILABLE',now());
    INSERT INTO public.rafts(id,number,name,base_price,updated_at) VALUES
      (v_old_raft,v_prefix||'-A1',v_prefix||'-A1',250.25,now()),(v_new_raft,v_prefix||'-A2',v_prefix||'-A2',400.50,now()),
      (v_group_raft,v_prefix||'-A3',v_prefix||'-A3',300.25,now());
    INSERT INTO public.guests(id,first_name,last_name,updated_at) VALUES(v_guest,v_prefix,'TEST',now());
    INSERT INTO public.tour_groups(id,name,contact_name,phone,updated_at) VALUES(v_group,v_prefix,'TEST','0',now());
    INSERT INTO public.bookings(id,reference,status,check_in,check_out,guest_id,tour_group_id,updated_at) VALUES
      (v_booking,v_prefix||'-B1','CHECKED_IN','2099-01-01','2099-01-04',v_guest,NULL,now()),
      (v_other,v_prefix||'-B2','CONFIRMED','2099-01-02','2099-01-04',v_guest,NULL,now()),
      (v_group_booking,v_prefix||'-B3','PENDING','2099-01-01','2099-01-04',NULL,v_group,now());
    INSERT INTO public.booking_rooms(id,booking_id,room_id,rate,is_extra) VALUES
      (v_link,v_booking,v_old,500.50,false),(gen_random_uuid(),v_other,v_conflict,500.50,false),
      (gen_random_uuid(),v_group_booking,v_group_room,500.50,false);
    INSERT INTO public.booking_rafts(id,booking_id,raft_id,rate,is_extra) VALUES(gen_random_uuid(),v_booking,v_old_raft,250.25,true);
    INSERT INTO public.room_inspections(id,booking_room_id,status,updated_at) VALUES(v_inspection,v_link,'PENDING',now());
    INSERT INTO public.charges(id,booking_id,type,description,amount) VALUES
      (gen_random_uuid(),v_booking,'ROOM','TEST',1501.50),(gen_random_uuid(),v_booking,'RAFT','TEST',750.75);
    v_old_rooms:=jsonb_build_array(jsonb_build_object('id',v_old,'isExtra',true));
    v_old_rafts:=jsonb_build_array(jsonb_build_object('id',v_old_raft,'isExtra',true));
    v_new_rooms:=jsonb_build_array(jsonb_build_object('id',v_new,'isExtra',true));
    v_new_rafts:=jsonb_build_array(jsonb_build_object('id',v_new_raft,'isExtra',true));
    v_group_rooms:=jsonb_build_array(jsonb_build_object('id',v_group_room,'isExtra',false));
    v_group_rafts:=jsonb_build_array(jsonb_build_object('id',v_group_raft,'isExtra',false));

    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
    v_denied:=false;
    BEGIN PERFORM public.resident_replace_booking_resources(v_booking,v_new_rooms,v_new_rafts);
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'STALE_SESSION_ALLOWED'; END IF;
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_denied:=false;
    BEGIN DELETE FROM public.booking_rooms WHERE id=v_link;
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'DIRECT_DELETE_ALLOWED'; END IF;
    v_result:=public.resident_replace_booking_resources(v_booking,v_old_rooms,v_old_rafts);
    IF v_result IS DISTINCT FROM jsonb_build_object('removedRooms',0,'addedRooms',0,'removedRafts',0,'addedRafts',0,'pricingFlagChanges',0)
      THEN RAISE EXCEPTION 'SOLO_NOOP_MISMATCH'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_replace_booking_resources(v_booking,jsonb_build_array(jsonb_build_object('id',v_blocked,'isExtra',true)),v_new_rafts);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ROOM_NOT_AVAILABLE'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'MAINTENANCE_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_replace_booking_resources(v_booking,jsonb_build_array(jsonb_build_object('id',v_conflict,'isExtra',true)),v_new_rafts);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM LIKE 'ROOM_CONFLICT:%'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'OVERLAP_ALLOWED'; END IF;
    RESET ROLE;
    IF (SELECT count(*) FROM public.charges WHERE booking_id=v_booking)<>2
      OR NOT EXISTS(SELECT 1 FROM public.booking_rooms WHERE id=v_link) THEN RAISE EXCEPTION 'FAILED_EDIT_WROTE_DATA'; END IF;
    SET LOCAL ROLE authenticated;
    v_result:=public.resident_replace_booking_resources(v_booking,v_new_rooms,v_new_rafts);
    IF v_result IS DISTINCT FROM jsonb_build_object('removedRooms',1,'addedRooms',1,'removedRafts',1,'addedRafts',1,'pricingFlagChanges',0)
      THEN RAISE EXCEPTION 'SWAP_COUNTS_MISMATCH'; END IF;
    RESET ROLE;
    SELECT id INTO STRICT v_new_link FROM public.booking_rooms WHERE booking_id=v_booking AND room_id=v_new AND rate=800.50;
    SELECT id INTO STRICT v_new_inspection FROM public.room_inspections WHERE booking_room_id=v_new_link AND status='PENDING';
    IF EXISTS(SELECT 1 FROM public.booking_rooms WHERE id=v_link) OR EXISTS(SELECT 1 FROM public.room_inspections WHERE id=v_inspection)
      OR NOT EXISTS(SELECT 1 FROM public.rooms WHERE id=v_old AND status='AVAILABLE')
      OR NOT EXISTS(SELECT 1 FROM public.rooms WHERE id=v_new AND status='OCCUPIED')
      OR NOT EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id=v_booking AND raft_id=v_new_raft AND rate=400.50)
      OR EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id=v_booking AND raft_id=v_old_raft)
      OR (SELECT count(*) FROM public.charges WHERE booking_id=v_booking)<>6
      OR (SELECT sum(amount) FROM public.charges WHERE booking_id=v_booking)<>3603.00
      OR NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_booking::text AND action='BOOKING_RESOURCES_UPDATED' AND actor_employee_id=v_actor AND actor_auth_user_id=v_auth AND metadata=v_result)
      THEN RAISE EXCEPTION 'SWAP_SIDE_EFFECT_MISMATCH'; END IF;
    SET LOCAL ROLE authenticated;
    PERFORM public.resident_replace_booking_resources(v_booking,v_new_rooms,v_new_rafts);
    RESET ROLE;
    IF (SELECT count(*) FROM public.charges WHERE booking_id=v_booking)<>6 THEN RAISE EXCEPTION 'DUPLICATE_CHARGE'; END IF;
    UPDATE public.room_inspections SET status='IN_PROGRESS',notes='TEST history' WHERE id=v_new_inspection;
    SET LOCAL ROLE authenticated;
    v_denied:=false;
    BEGIN PERFORM public.resident_replace_booking_resources(v_booking,v_old_rooms,v_old_rafts);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INSPECTION_HISTORY'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'INSPECTION_HISTORY_REMOVED'; END IF;
    RESET ROLE;
    IF NOT EXISTS(SELECT 1 FROM public.room_inspections WHERE id=v_new_inspection AND notes='TEST history')
      OR (SELECT count(*) FROM public.charges WHERE booking_id=v_booking)<>6 THEN RAISE EXCEPTION 'HISTORY_NOT_PRESERVED'; END IF;
    SET LOCAL ROLE authenticated;
    PERFORM public.resident_replace_booking_resources(v_group_booking,v_group_rooms,v_group_rafts);
    RESET ROLE;
    IF EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_group_booking) THEN RAISE EXCEPTION 'INCLUDED_RESOURCE_CHARGED'; END IF;
    SET LOCAL ROLE authenticated;
    v_result:=public.resident_replace_booking_resources(v_group_booking,
      jsonb_build_array(jsonb_build_object('id',v_group_room,'isExtra',true)),jsonb_build_array(jsonb_build_object('id',v_group_raft,'isExtra',true)));
    IF (v_result->>'pricingFlagChanges')::int<>2 THEN RAISE EXCEPTION 'GROUP_FLAGS_MISMATCH'; END IF;
    PERFORM public.resident_replace_booking_resources(v_group_booking,v_group_rooms,v_group_rafts);
    RESET ROLE;
    IF (SELECT count(*) FROM public.charges WHERE booking_id=v_group_booking)<>4
      OR (SELECT sum(amount) FROM public.charges WHERE booking_id=v_group_booking)<>0 THEN RAISE EXCEPTION 'GROUP_LEDGER_MISMATCH'; END IF;
    v_proof:=jsonb_build_object('stale_denied',true,'direct_delete_denied',true,'solo_no_duplicate',true,'maintenance_denied',true,
      'overlap_denied',true,'failed_edit_atomic',true,'swap_counts',true,'ledger_exact',true,'room_occupancy',true,
      'inspection_created',true,'history_protected',true,'repeat_idempotent',true,'group_included',true,'group_flags_offset',true,'actor_audit',true);
    RAISE SQLSTATE 'PZ004' USING MESSAGE='Intentional rollback of synthetic fixtures';
  EXCEPTION WHEN SQLSTATE 'PZ004' THEN NULL;
  END;
  IF EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone) OR EXISTS(SELECT 1 FROM public.room_types WHERE id IN(v_type,v_type2))
    OR EXISTS(SELECT 1 FROM public.rooms WHERE id IN(v_old,v_new,v_blocked,v_conflict,v_group_room))
    OR EXISTS(SELECT 1 FROM public.rafts WHERE id IN(v_old_raft,v_new_raft,v_group_raft))
    OR EXISTS(SELECT 1 FROM public.guests WHERE id=v_guest) OR EXISTS(SELECT 1 FROM public.tour_groups WHERE id=v_group)
    OR EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_other,v_group_booking))
    OR EXISTS(SELECT 1 FROM public.booking_rooms WHERE booking_id IN(v_booking,v_other,v_group_booking))
    OR EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id IN(v_booking,v_other,v_group_booking))
    OR EXISTS(SELECT 1 FROM public.room_inspections WHERE id IN(v_inspection,v_new_inspection))
    OR EXISTS(SELECT 1 FROM public.charges WHERE booking_id IN(v_booking,v_other,v_group_booking))
    OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_booking::text,v_other::text,v_group_booking::text))
    THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
  PERFORM set_config('resident.resource_replace_proof',(v_proof||jsonb_build_object('rollback_verified',true))::text,true);
END $test$;
SELECT current_setting('resident.resource_replace_proof',true)::jsonb AS proof;
