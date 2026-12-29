-- Live proof uses synthetic fixtures and simulated Supabase claims in a rollback-only subtransaction.
DO $test$
DECLARE
  v_actor uuid; v_auth uuid; v_epoch integer;
  v_prefix text:='__CF_STAY_ROLLBACK_TEST_'||gen_random_uuid()::text;
  v_zone uuid:=gen_random_uuid(); v_type uuid:=gen_random_uuid();
  v_room uuid:=gen_random_uuid(); v_room2 uuid:=gen_random_uuid(); v_blocked uuid:=gen_random_uuid();
  v_raft uuid:=gen_random_uuid(); v_raft2 uuid:=gen_random_uuid();
  v_booking uuid; v_next uuid; v_group uuid; v_payment uuid:=gen_random_uuid(); v_charge uuid;
  v_solo_input jsonb; v_group_input jsonb; v_result jsonb; v_previous jsonb;
  v_denied boolean; v_proof jsonb; v_link uuid;
BEGIN
  SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
    FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id
    JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active AND p.code='booking.write'
    ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
  BEGIN
    INSERT INTO public.zones(id,name,updated_at) VALUES(v_zone,v_prefix,now());
    INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES(v_type,v_prefix,800.50,now());
    INSERT INTO public.rooms(id,number,zone_id,room_type_id,status,updated_at) VALUES
      (v_room,v_prefix||'-R1',v_zone,v_type,'AVAILABLE',now()),
      (v_room2,v_prefix||'-R2',v_zone,v_type,'AVAILABLE',now()),
      (v_blocked,v_prefix||'-R3',v_zone,v_type,'MAINTENANCE',now());
    INSERT INTO public.rafts(id,number,name,base_price,updated_at) VALUES
      (v_raft,v_prefix||'-A1',v_prefix||'-A1',400.25,now()),(v_raft2,v_prefix||'-A2',v_prefix||'-A2',300,now());
    v_solo_input:=jsonb_build_object('mode','solo','name',v_prefix||' SOLO','phone','0','checkIn','2099-09-01','checkOut','2099-09-03',
      'roomIds',jsonb_build_array(v_room),'rafts',jsonb_build_array(jsonb_build_object('id',v_raft,'isExtra',true)),
      'foodItems','[]'::jsonb,'extraCharges','[]'::jsonb);
    v_group_input:=jsonb_build_object('mode','group','name',v_prefix||' GROUP','contactName','TEST','phone','0',
      'checkIn','2099-09-01','checkOut','2099-09-04','roomIds',jsonb_build_array(v_room2),
      'rafts',jsonb_build_array(jsonb_build_object('id',v_raft2,'isExtra',true)),
      'guestCount',5,'pricePerPerson',200.50,'foodItems','[]'::jsonb,'extraCharges','[]'::jsonb);
    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_result:=public.resident_create_booking(v_solo_input); v_booking:=(v_result->>'id')::uuid;
    v_result:=public.resident_create_booking(v_solo_input||jsonb_build_object('checkIn','2099-09-03','checkOut','2099-09-04')); v_next:=(v_result->>'id')::uuid;
    v_result:=public.resident_create_booking(v_group_input); v_group:=(v_result->>'id')::uuid;
    RESET ROLE;
    INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES(v_payment,v_booking,400,'CASH','PARTIALLY_REFUNDED',now()),
      (gen_random_uuid(),v_booking,100,'TRANSFER','PENDING_VERIFICATION',now()),(gen_random_uuid(),v_booking,25,'CASH','REFUNDED',now());
    INSERT INTO public.payment_refunds(id,payment_id,booking_id,amount) VALUES(gen_random_uuid(),v_payment,v_booking,50);
    SELECT id INTO STRICT v_charge FROM public.charges WHERE booking_id=v_group AND type='OTHER' AND description LIKE 'ราคาเหมากลุ่ม %';
    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
    v_denied:=false;
    BEGIN PERFORM public.resident_update_booking_stay(v_booking,'2099-09-04','2099-09-07',NULL,NULL,NULL,NULL);
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'STALE_STAY_ALLOWED'; END IF;
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_denied:=false;
    BEGIN UPDATE public.bookings SET check_in='2099-09-10' WHERE id=v_booking;
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'DIRECT_DATE_UPDATE_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_update_booking_stay(v_booking,'2000-01-01','2000-01-02',NULL,NULL,NULL,NULL);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='CHECKIN_IN_PAST'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'PAST_DATE_ALLOWED'; END IF;
    v_result:=public.resident_update_booking_stay(v_booking,'2099-09-01','2099-09-04',NULL,NULL,NULL,NULL);
    IF v_result->>'code'<>'RESOURCE_CONFLICT' OR jsonb_array_length(v_result->'conflicts'->'rooms')<>1 OR jsonb_array_length(v_result->'conflicts'->'rafts')<>1
      THEN RAISE EXCEPTION 'STRUCTURED_CONFLICT_MISSING'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_update_booking_stay(v_booking,'2099-09-01','2099-09-04',NULL,NULL,jsonb_build_array(jsonb_build_object('id',v_room,'isExtra',true)),NULL);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM LIKE 'ROOM_CONFLICT:%'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'OVERRIDE_CONFLICT_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_update_booking_stay(v_booking,'2099-09-04','2099-09-05',NULL,NULL,jsonb_build_array(jsonb_build_object('id',v_blocked,'isExtra',true)),NULL);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ROOM_NOT_AVAILABLE'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'MAINTENANCE_ALLOWED'; END IF;
    v_result:=public.resident_update_booking_stay(v_booking,'2099-09-04','2099-09-07',NULL,NULL,NULL,NULL);
    IF (v_result->>'deltaNights')::int<>1 OR (v_result->'totals'->>'charges')::numeric<>3602.25
      OR (v_result->'totals'->>'paid')::numeric<>325 OR (v_result->'totals'->>'pending')::numeric<>100
      OR (v_result->'totals'->>'outstanding')::numeric<>3277.25 THEN RAISE EXCEPTION 'STAY_FINANCIAL_MISMATCH'; END IF;
    v_previous:=v_result;
    v_result:=public.resident_update_booking_stay(v_booking,'2099-09-04','2099-09-07',NULL,NULL,jsonb_build_array(jsonb_build_object('id',v_room,'isExtra',true)),NULL);
    IF v_result->'totals' IS DISTINCT FROM v_previous->'totals' OR jsonb_array_length(v_result->'charges')<>jsonb_array_length(v_previous->'charges')
      THEN RAISE EXCEPTION 'REPEATED_STAY_RECHARGED'; END IF;
    v_result:=public.resident_update_booking_stay(v_booking,'2099-09-04','2099-09-05',NULL,NULL,NULL,NULL);
    IF (v_result->'totals'->>'charges')::numeric<>1200.75 THEN RAISE EXCEPTION 'SHORTER_STAY_MISMATCH'; END IF;
    v_result:=public.resident_update_booking_stay(v_booking,'2099-09-04','2099-09-06',NULL,NULL,jsonb_build_array(jsonb_build_object('id',v_room2,'isExtra',true)),NULL);
    IF (v_result->'totals'->>'charges')::numeric<>2401.50 THEN RAISE EXCEPTION 'NEW_WINDOW_REPLACEMENT_MISMATCH'; END IF;
    v_result:=public.resident_update_booking_stay(v_group,'2099-08-31','2099-09-04',6,200,NULL,jsonb_build_array(jsonb_build_object('id',v_raft2,'isExtra',false)));
    IF (v_result->'totals'->>'charges')::numeric<>1200 THEN RAISE EXCEPTION 'GROUP_CHANGE_MISMATCH'; END IF;
    v_previous:=v_result;
    v_result:=public.resident_update_booking_stay(v_group,'2099-08-31','2099-09-04',6,200,NULL,jsonb_build_array(jsonb_build_object('id',v_raft2,'isExtra',false)));
    IF jsonb_array_length(v_result->'charges')<>jsonb_array_length(v_previous->'charges') THEN RAISE EXCEPTION 'GROUP_SAVE_DUPLICATE'; END IF;
    v_result:=public.resident_update_booking_stay(v_group,'2099-08-31','2099-09-02',5,200.50,NULL,NULL);
    IF (v_result->'totals'->>'charges')::numeric<>1002.50 THEN RAISE EXCEPTION 'GROUP_DELTA_MISMATCH'; END IF;
    RESET ROLE;
    IF NOT EXISTS(SELECT 1 FROM public.charges WHERE id=v_charge AND amount=1002.50)
      OR (SELECT sum(amount) FROM public.charges WHERE booking_id=v_group AND source_type='BOOKING_STAY_PACKAGE_ADJUSTMENT')<>0
      OR NOT EXISTS(SELECT 1 FROM public.payments WHERE id=v_payment AND amount=400 AND status='PARTIALLY_REFUNDED')
      OR NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_group::text AND actor_auth_user_id=v_auth AND action='BOOKING_STAY_UPDATED')
      THEN RAISE EXCEPTION 'LEDGER_OR_AUDIT_MISMATCH'; END IF;
    SELECT id INTO STRICT v_link FROM public.booking_rooms WHERE booking_id=v_booking AND room_id=v_room2;
    INSERT INTO public.room_inspections(id,booking_room_id,status,notes,updated_at) VALUES(gen_random_uuid(),v_link,'IN_PROGRESS','TEST history',now());
    UPDATE public.bookings SET closed_at=now() WHERE id=v_next;
    SET LOCAL ROLE authenticated;
    v_denied:=false;
    BEGIN PERFORM public.resident_update_booking_stay(v_next,'2099-09-07','2099-09-08',NULL,NULL,NULL,NULL);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='BOOKING_CLOSED'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'CLOSED_STAY_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_update_booking_stay(v_booking,'2099-09-04','2099-09-06',NULL,NULL,jsonb_build_array(jsonb_build_object('id',v_room,'isExtra',true)),NULL);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INSPECTION_HISTORY'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'INSPECTION_HISTORY_LOST'; END IF;
    RESET ROLE;
    IF NOT EXISTS(SELECT 1 FROM public.room_inspections WHERE booking_room_id=v_link AND notes='TEST history') THEN RAISE EXCEPTION 'INSPECTION_CHANGED'; END IF;
    v_proof:=jsonb_build_object('staleDenied',true,'directWriteDenied',true,'pastDenied',true,'structuredConflict',true,
      'overrideConflict',true,'maintenanceDenied',true,'extension',true,'netPaidAndPending',true,'repeatNoCharge',true,
      'shortening',true,'newWindowReplacement',true,'groupFlagDelta',true,'groupRepeat',true,'packageAdjustment',true,
      'originalChargePreserved',true,'paymentPreserved',true,'actorAudit',true,'closedDenied',true,'inspectionHistory',true);
    RAISE EXCEPTION 'ROLLBACK_STAY_PROOF' USING ERRCODE='P9001';
  EXCEPTION WHEN SQLSTATE 'P9001' THEN
    IF SQLERRM<>'ROLLBACK_STAY_PROOF' THEN RAISE; END IF;
  END;
  IF EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone) OR EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_next,v_group))
      OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_booking::text,v_next::text,v_group::text)) THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
  PERFORM set_config('resident.test_stay', (v_proof||jsonb_build_object('rollback',true))::text,false);
END
$test$;
SELECT current_setting('resident.test_stay')::jsonb AS proof;
