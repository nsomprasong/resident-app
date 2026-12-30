-- STAGING ONLY. Production execution was rejected by safety review; do not run against live Supabase.
-- Synthetic booking, resource, order and charge records only; all rolled back.
DO $test$
DECLARE
 v_actor uuid; v_auth uuid; v_epoch integer;
 v_prefix text:='__CF_CHARGE_PRICING_TEST_'||gen_random_uuid();
 v_zone uuid:=gen_random_uuid(); v_type uuid:=gen_random_uuid(); v_room uuid:=gen_random_uuid(); v_raft uuid:=gen_random_uuid();
 v_group uuid:=gen_random_uuid(); v_booking uuid:=gen_random_uuid(); v_closed uuid:=gen_random_uuid();
 v_room_link uuid:=gen_random_uuid(); v_raft_link uuid:=gen_random_uuid(); v_order uuid:=gen_random_uuid(); v_item uuid:=gen_random_uuid();
 v_request uuid:=gen_random_uuid(); v_qr uuid:=gen_random_uuid(); v_lines jsonb;
 v_rooms jsonb; v_rafts jsonb; v_items jsonb; v_result jsonb; v_denied boolean;
BEGIN
 SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
 FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
 AND (SELECT count(DISTINCT p.code) FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id
   WHERE rp.role_id=r.id AND p.code IN ('booking.write','resource.manage','order.write'))=3
 ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
 BEGIN
  INSERT INTO public.zones(id,name,updated_at) VALUES(v_zone,v_prefix,now());
  INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES(v_type,v_prefix,500,now());
  INSERT INTO public.rooms(id,number,zone_id,room_type_id,status,updated_at) VALUES(v_room,v_prefix||'-R',v_zone,v_type,'AVAILABLE',now());
  INSERT INTO public.rafts(id,number,name,base_price,updated_at) VALUES(v_raft,v_prefix||'-A',v_prefix||'-A',300.25,now());
  INSERT INTO public.tour_groups(id,name,contact_name,phone,updated_at) VALUES(v_group,v_prefix,'Fixture','0',now());
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,tour_group_id,updated_at,closed_at) VALUES
    (v_booking,v_prefix||'-B','PENDING','2099-12-01','2099-12-03',v_group,now(),NULL),
    (v_closed,v_prefix||'-C','CHECKED_OUT','2099-12-01','2099-12-03',NULL,now(),now());
  INSERT INTO public.booking_rooms(id,booking_id,room_id,rate,is_extra) VALUES(v_room_link,v_booking,v_room,500,false);
  INSERT INTO public.booking_rafts(id,booking_id,raft_id,rate,is_extra) VALUES(v_raft_link,v_booking,v_raft,300.25,false);
  INSERT INTO public.charges(id,booking_id,type,description,amount) VALUES(gen_random_uuid(),v_booking,'OTHER','Fixture base',1000);
  INSERT INTO public.orders(id,number,booking_id,status,updated_at) VALUES(v_order,v_prefix||'-O',v_booking,'PENDING',now());
  INSERT INTO public.order_items(id,order_id,custom_name,quantity,unit_price,is_extra) VALUES(v_item,v_order,'Fixture food',3,10.25,false);
  v_lines:=jsonb_build_array(jsonb_build_object('description','Fixture cleaning','type','CLEANING','amount',10.25),
    jsonb_build_object('description','Fixture ice x2','type','OTHER','amount',22));
  v_rooms:=jsonb_build_array(jsonb_build_object('id',v_room,'isExtra',true));
  v_rafts:=jsonb_build_array(jsonb_build_object('id',v_raft,'isExtra',true));
  v_items:=jsonb_build_array(jsonb_build_object('id',v_item,'isExtra',true));
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_add_booking_charges(v_booking,v_lines,v_request); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_CHARGE_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_update_booking_pricing(v_booking,v_rooms,v_rafts,v_items); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_PRICING_ALLOWED'; END IF;
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_add_booking_charges(v_booking,jsonb_set(v_lines,'{0,amount}','0.001'),gen_random_uuid()); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INVALID_AMOUNT'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'SUBCENT_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_add_booking_charges(v_closed,v_lines,gen_random_uuid()); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='BOOKING_CLOSED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CLOSED_ALLOWED'; END IF;
  v_result:=public.resident_add_booking_charges(v_booking,v_lines,v_request);
  IF v_result IS DISTINCT FROM jsonb_build_object('success',true,'created',2) OR public.resident_add_booking_charges(v_booking,v_lines,v_request) IS DISTINCT FROM v_result
  THEN RAISE EXCEPTION 'CHARGE_REPLAY_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_add_booking_charges(v_booking,jsonb_set(v_lines,'{0,amount}','10.26'),v_request); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='REQUEST_CONFLICT'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CHARGE_CONFLICT_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_update_booking_pricing(v_booking,v_rooms,'[]',jsonb_build_array(jsonb_build_object('id',gen_random_uuid(),'isExtra',true)));
  EXCEPTION WHEN no_data_found THEN v_denied:=SQLERRM='ORDER_ITEM_NOT_FOUND'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'FOREIGN_ITEM_ALLOWED'; END IF;
  RESET ROLE;
  IF (SELECT is_extra FROM public.booking_rooms WHERE id=v_room_link) OR (SELECT sum(amount) FROM public.charges WHERE booking_id=v_booking)<>1032.25 THEN RAISE EXCEPTION 'FOREIGN_ROLLBACK_FAILED'; END IF;
  SET LOCAL ROLE authenticated;
  v_result:=public.resident_update_booking_pricing(v_booking,v_rooms,v_rafts,v_items);
  IF v_result->>'chargeCount'<>'2' OR (v_result->'orderItems'->0->>'price')::numeric<>30.75 THEN RAISE EXCEPTION 'PRICING_MISMATCH'; END IF;
  v_result:=public.resident_update_booking_pricing(v_booking,v_rooms,v_rafts,v_items);
  IF v_result->>'chargeCount'<>'0' THEN RAISE EXCEPTION 'PRICING_REPLAY_DUPLICATE'; END IF;
  RESET ROLE;
  IF (SELECT sum(amount) FROM public.charges WHERE booking_id=v_booking)<>2632.75 THEN RAISE EXCEPTION 'PRICING_LEDGER_MISMATCH'; END IF;
  INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES(v_qr,v_booking,2663.50,'PROMPTPAY_QR','AWAITING_PAYMENT',now());
  SET LOCAL ROLE authenticated;
  v_denied:=false;
  BEGIN PERFORM public.resident_update_booking_pricing(v_booking,jsonb_set(v_rooms,'{0,isExtra}','false'),'[]','[]');
  EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_RESERVED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'QR_PRICE_CONFLICT_ALLOWED'; END IF;
  RESET ROLE;
  IF NOT (SELECT is_extra FROM public.booking_rooms WHERE id=v_room_link) THEN RAISE EXCEPTION 'QR_ROLLBACK_FAILED'; END IF;
  UPDATE public.payments SET status='CANCELLED' WHERE id=v_qr;
  UPDATE public.orders SET status='PREPARING' WHERE id=v_order;
  SET LOCAL ROLE authenticated;
  v_denied:=false;
  BEGIN PERFORM public.resident_update_booking_pricing(v_booking,jsonb_set(v_rooms,'{0,isExtra}','false'),'[]',jsonb_set(v_items,'{0,isExtra}','false'));
  EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ORDER_LOCKED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'KITCHEN_LOCK_ALLOWED'; END IF;
  RESET ROLE;
  IF NOT (SELECT is_extra FROM public.booking_rooms WHERE id=v_room_link) THEN RAISE EXCEPTION 'KITCHEN_ROLLBACK_FAILED'; END IF;
  UPDATE public.orders SET status='PENDING' WHERE id=v_order;
  SET LOCAL ROLE authenticated;
  v_result:=public.resident_update_booking_pricing(v_booking,jsonb_set(v_rooms,'{0,isExtra}','false'),jsonb_set(v_rafts,'{0,isExtra}','false'),jsonb_set(v_items,'{0,isExtra}','false'));
  IF v_result->>'chargeCount'<>'2' OR (v_result->'orderItems'->0->>'price')::numeric<>0 THEN RAISE EXCEPTION 'PRICING_REVERSAL_MISMATCH'; END IF;
  RESET ROLE;
  IF (SELECT sum(amount) FROM public.charges WHERE booking_id=v_booking)<>1032.25
   OR (SELECT count(*) FROM public.charges WHERE booking_id=v_booking)<>7
   OR (SELECT count(*) FROM public.audit_logs WHERE entity_id=v_booking::text AND action='BOOKING_CHARGES_ADDED' AND actor_employee_id=v_actor)<>1
   OR (SELECT count(*) FROM public.audit_logs WHERE entity_id=v_booking::text AND action='BOOKING_PRICING_FLAGS_UPDATED' AND actor_employee_id=v_actor)<>2
   THEN RAISE EXCEPTION 'FINAL_LEDGER_AUDIT_MISMATCH'; END IF;
  RAISE EXCEPTION 'ROLLBACK_CHARGE_PRICING_PROOF' USING ERRCODE='P9001';
 EXCEPTION WHEN SQLSTATE 'P9001' THEN IF SQLERRM<>'ROLLBACK_CHARGE_PRICING_PROOF' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_closed))
 OR EXISTS(SELECT 1 FROM public.rooms WHERE id=v_room) OR EXISTS(SELECT 1 FROM public.rafts WHERE id=v_raft)
 OR EXISTS(SELECT 1 FROM public.tour_groups WHERE id=v_group) OR EXISTS(SELECT 1 FROM public.orders WHERE id=v_order)
 OR EXISTS(SELECT 1 FROM public.charges WHERE booking_id=v_booking) OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_booking::text)
 THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
 PERFORM set_config('resident.test_charge_pricing',jsonb_build_object('staleChargeDenied',true,'stalePricingDenied',true,'subcentDenied',true,'closedDenied',true,'chargeReplay',true,'chargeConflictDenied',true,'foreignItemRollback',true,'pricingExact',true,'pricingReplay',true,'qrConflictRollback',true,'kitchenLockRollback',true,'pricingReversal',true,'ledgerAudit',true,'rolledBack',true)::text,false);
END
$test$;
SELECT current_setting('resident.test_charge_pricing')::jsonb AS proof;
