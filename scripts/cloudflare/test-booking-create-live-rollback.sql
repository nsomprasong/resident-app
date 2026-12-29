-- Live SQL proof with synthetic fixtures and simulated claims only.
-- All inserts, contact changes and audit events roll back in one subtransaction.
DO $test$
DECLARE
  v_actor uuid; v_auth uuid; v_epoch integer;
  v_prefix text:='__CF_BOOKING_CREATE_ROLLBACK_TEST_'||gen_random_uuid()::text;
  v_zone uuid:=gen_random_uuid(); v_type uuid:=gen_random_uuid();
  v_room uuid:=gen_random_uuid(); v_group_room uuid:=gen_random_uuid(); v_blocked uuid:=gen_random_uuid();
  v_raft uuid:=gen_random_uuid(); v_group_raft uuid:=gen_random_uuid(); v_extra_raft uuid:=gen_random_uuid();
  v_product_type uuid:=gen_random_uuid(); v_product uuid:=gen_random_uuid(); v_inactive uuid:=gen_random_uuid();
  v_master uuid:=gen_random_uuid();
  v_solo jsonb; v_group jsonb; v_result jsonb; v_proof jsonb; v_denied boolean;
  v_booking uuid; v_next uuid; v_group_booking uuid; v_guest uuid; v_tour uuid; v_order uuid; v_group_order uuid; v_set uuid;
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
      (v_room,v_prefix||'-R1',v_zone,v_type,'AVAILABLE',now()),(v_group_room,v_prefix||'-R2',v_zone,v_type,'AVAILABLE',now()),
      (v_blocked,v_prefix||'-R3',v_zone,v_type,'MAINTENANCE',now());
    INSERT INTO public.rafts(id,number,name,base_price,updated_at) VALUES
      (v_raft,v_prefix||'-A1',v_prefix,400.25,now()),(v_group_raft,v_prefix||'-A2',v_prefix,300,now()),
      (v_extra_raft,v_prefix||'-A3',v_prefix,500.75,now());
    INSERT INTO public.product_types(id,name,updated_at) VALUES(v_product_type,v_prefix,now());
    INSERT INTO public.products(id,name,price,type_id,is_active,updated_at) VALUES
      (v_product,v_prefix||'-F1',125.25,v_product_type,true,now()),(v_inactive,v_prefix||'-F2',10,v_product_type,false,now());
    INSERT INTO public.food_sets(id,name,updated_at) VALUES(v_master,v_prefix,now());
    v_solo:=jsonb_build_object('mode','solo','name',v_prefix||' SOLO','phone','0','checkIn','2099-08-01','checkOut','2099-08-03',
      'roomIds',jsonb_build_array(v_room),'rafts',jsonb_build_array(jsonb_build_object('id',v_raft,'isExtra',false)),
      'foodItems',jsonb_build_array(jsonb_build_object('productId',v_product,'customUnitPrice',1,'quantity',2,'isExtra',false,'note','TEST')),
      'extraCharges',jsonb_build_array(jsonb_build_object('type','OTHER','description','TEST ice','amount',35.50)));
    v_group:=jsonb_build_object('mode','group','name',v_prefix||' GROUP','phone','0','contactName','TEST','checkIn','2099-08-01','checkOut','2099-08-04',
      'roomIds',jsonb_build_array(v_group_room),'rafts',jsonb_build_array(jsonb_build_object('id',v_group_raft,'isExtra',false),jsonb_build_object('id',v_extra_raft,'isExtra',true)),
      'guestCount',5,'pricePerPerson',200.50,'foodSetName',v_prefix||' TOUR MENU','foodSetSourceId',v_master,
      'foodItems',jsonb_build_array(jsonb_build_object('productId',v_product,'isExtra',false,'quantity',5,'note','TEST'),
        jsonb_build_object('productId',NULL,'customName','TEST custom','customUnitPrice',33.25,'quantity',2,'isExtra',true)),
      'extraCharges','[]'::jsonb);

    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
    v_denied:=false;
    BEGIN PERFORM public.resident_create_booking(v_solo);
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'STALE_SESSION_ALLOWED'; END IF;
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_denied:=false;
    BEGIN INSERT INTO public.bookings(id,reference,check_in,check_out,updated_at) VALUES(gen_random_uuid(),v_prefix,'2099-08-01','2099-08-03',now());
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'DIRECT_BOOKING_INSERT_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_create_booking(v_solo||jsonb_build_object('roomIds',jsonb_build_array(v_blocked)));
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ROOM_NOT_AVAILABLE'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'MAINTENANCE_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_create_booking(v_solo||jsonb_build_object('foodItems',jsonb_build_array(jsonb_build_object('productId',v_inactive,'isExtra',true,'quantity',1))));
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PRODUCT_NOT_FOUND'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'INACTIVE_PRODUCT_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_create_booking(v_solo||jsonb_build_object('checkIn','2000-01-01'));
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INVALID_DATES'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'PAST_DATE_ALLOWED'; END IF;
    RESET ROLE;
    IF EXISTS(SELECT 1 FROM public.guests WHERE first_name=v_prefix) THEN RAISE EXCEPTION 'INVALID_BOOKING_LEFT_GUEST'; END IF;
    SET LOCAL ROLE authenticated;
    v_result:=public.resident_create_booking(v_solo); v_booking:=(v_result->>'id')::uuid;
    IF v_result->>'reference' NOT LIKE 'BK-%' OR v_result->>'tourGroupId' IS NOT NULL THEN RAISE EXCEPTION 'SOLO_CONTRACT_MISMATCH'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_create_booking(v_solo);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM LIKE 'ROOM_CONFLICT:%'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'ROOM_CONFLICT_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_create_booking(v_solo||jsonb_build_object('roomIds','[]'::jsonb));
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM LIKE 'RAFT_CONFLICT:%'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'RAFT_CONFLICT_ALLOWED'; END IF;
    RESET ROLE;
    SELECT guest_id INTO STRICT v_guest FROM public.bookings WHERE id=v_booking AND status='PENDING';
    SELECT id INTO STRICT v_order FROM public.orders WHERE booking_id=v_booking AND room_id=v_room AND status='PENDING';
    IF NOT EXISTS(SELECT 1 FROM public.guests WHERE id=v_guest AND first_name=v_prefix AND last_name='SOLO')
      OR NOT EXISTS(SELECT 1 FROM public.booking_rooms WHERE booking_id=v_booking AND room_id=v_room AND rate=800.50 AND NOT is_extra)
      OR NOT EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id=v_booking AND raft_id=v_raft AND rate=400.25 AND is_extra)
      OR (SELECT count(*) FROM public.charges WHERE booking_id=v_booking)<>3
      OR NOT EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_booking AND type='ROOM' AND amount=1601)
      OR NOT EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_booking AND type='RAFT' AND amount=800.50)
      OR NOT EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_booking AND type='OTHER' AND amount=35.50)
      OR NOT EXISTS(SELECT 1 FROM public.order_items WHERE order_id=v_order AND product_id=v_product AND unit_price=125.25 AND quantity=2 AND is_extra AND note='TEST')
      THEN RAISE EXCEPTION 'SOLO_SIDE_EFFECT_MISMATCH'; END IF;
    SET LOCAL ROLE authenticated;
    v_result:=public.resident_create_booking(v_solo||jsonb_build_object('name',v_prefix||' UPDATED','phone','1','guestId',v_guest,
      'checkIn','2099-08-03','checkOut','2099-08-04','foodItems','[]'::jsonb,'extraCharges','[]'::jsonb));
    v_next:=(v_result->>'id')::uuid;
    v_denied:=false;
    BEGIN PERFORM public.resident_create_booking(v_group||jsonb_build_object('guestCount',1.5));
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INVALID_GROUP'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'INVALID_GROUP_COUNT_ALLOWED'; END IF;
    v_result:=public.resident_create_booking(v_group); v_group_booking:=(v_result->>'id')::uuid; v_tour:=(v_result->>'tourGroupId')::uuid;
    RESET ROLE;
    IF NOT EXISTS(SELECT 1 FROM public.bookings WHERE id=v_next AND guest_id=v_guest)
      OR NOT EXISTS(SELECT 1 FROM public.guests WHERE id=v_guest AND first_name=v_prefix AND last_name='UPDATED' AND phone='1')
      THEN RAISE EXCEPTION 'GUEST_REUSE_MISMATCH'; END IF;
    SELECT id INTO STRICT v_group_order FROM public.orders WHERE booking_id=v_group_booking AND status='PENDING';
    SELECT id INTO STRICT v_set FROM public.tour_group_food_sets WHERE tour_group_id=v_tour AND source_food_set_id=v_master AND name=v_prefix||' TOUR MENU';
    IF NOT EXISTS(SELECT 1 FROM public.bookings WHERE id=v_group_booking AND tour_group_id=v_tour AND guest_count=5 AND price_per_person=200.50)
      OR NOT EXISTS(SELECT 1 FROM public.tour_groups WHERE id=v_tour AND contact_name='TEST')
      OR (SELECT count(*) FROM public.charges WHERE booking_id=v_group_booking)<>2
      OR NOT EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_group_booking AND type='OTHER' AND amount=1002.50 AND description='ราคาเหมากลุ่ม 5 คน × ฿200.5')
      OR NOT EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_group_booking AND type='RAFT' AND amount=1502.25)
      OR NOT EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id=v_group_booking AND raft_id=v_group_raft AND NOT is_extra)
      OR NOT EXISTS(SELECT 1 FROM public.order_items WHERE order_id=v_group_order AND product_id=v_product AND unit_price=125.25 AND NOT is_extra)
      OR NOT EXISTS(SELECT 1 FROM public.order_items WHERE order_id=v_group_order AND product_id IS NULL AND custom_name='TEST custom' AND unit_price=33.25 AND is_extra)
      OR NOT EXISTS(SELECT 1 FROM public.tour_group_food_set_items WHERE tour_group_food_set_id=v_set AND product_id=v_product AND custom_unit_price IS NULL AND option_note='TEST')
      OR NOT EXISTS(SELECT 1 FROM public.tour_group_food_set_items WHERE tour_group_food_set_id=v_set AND product_id IS NULL AND custom_unit_price=33.25 AND is_extra)
      OR EXISTS(SELECT 1 FROM public.food_set_items WHERE food_set_id=v_master)
      OR (SELECT count(*) FROM public.audit_logs WHERE entity_id IN(v_booking::text,v_next::text,v_group_booking::text) AND action='BOOKING_CREATED' AND actor_employee_id=v_actor AND actor_auth_user_id=v_auth)<>3
      THEN RAISE EXCEPTION 'GROUP_OR_AUDIT_MISMATCH'; END IF;
    v_proof:=jsonb_build_object('stale_denied',true,'direct_insert_denied',true,'maintenance_denied',true,'inactive_food_denied',true,
      'past_date_denied',true,'invalid_no_partial',true,'solo_booking',true,'server_catalog_price',true,'room_conflict_denied',true,'raft_conflict_denied',true,
      'exclusive_checkout',true,'existing_guest_reused',true,'invalid_group_denied',true,'group_package',true,'group_raft_extra',true,
      'custom_food_set',true,'master_unmodified',true,'actor_audit',true);
    RAISE SQLSTATE 'PZ005' USING MESSAGE='Intentional rollback of synthetic fixtures';
  EXCEPTION WHEN SQLSTATE 'PZ005' THEN NULL;
  END;
  IF EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone) OR EXISTS(SELECT 1 FROM public.room_types WHERE id=v_type)
    OR EXISTS(SELECT 1 FROM public.rooms WHERE id IN(v_room,v_group_room,v_blocked))
    OR EXISTS(SELECT 1 FROM public.rafts WHERE id IN(v_raft,v_group_raft,v_extra_raft))
    OR EXISTS(SELECT 1 FROM public.product_types WHERE id=v_product_type)
    OR EXISTS(SELECT 1 FROM public.products WHERE id IN(v_product,v_inactive))
    OR EXISTS(SELECT 1 FROM public.food_sets WHERE id=v_master)
    OR EXISTS(SELECT 1 FROM public.guests WHERE id=v_guest OR first_name=v_prefix)
    OR EXISTS(SELECT 1 FROM public.tour_groups WHERE id=v_tour)
    OR EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_next,v_group_booking))
    OR EXISTS(SELECT 1 FROM public.booking_rooms WHERE booking_id IN(v_booking,v_next,v_group_booking))
    OR EXISTS(SELECT 1 FROM public.booking_rafts WHERE booking_id IN(v_booking,v_next,v_group_booking))
    OR EXISTS(SELECT 1 FROM public.charges WHERE booking_id IN(v_booking,v_next,v_group_booking))
    OR EXISTS(SELECT 1 FROM public.orders WHERE id IN(v_order,v_group_order))
    OR EXISTS(SELECT 1 FROM public.order_items WHERE order_id IN(v_order,v_group_order))
    OR EXISTS(SELECT 1 FROM public.tour_group_food_sets WHERE id=v_set)
    OR EXISTS(SELECT 1 FROM public.tour_group_food_set_items WHERE tour_group_food_set_id=v_set)
    OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_booking::text,v_next::text,v_group_booking::text))
    THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
  PERFORM set_config('resident.booking_create_proof',(v_proof||jsonb_build_object('rollback_verified',true))::text,true);
END $test$;
SELECT current_setting('resident.booking_create_proof',true)::jsonb AS proof;
