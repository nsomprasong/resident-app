-- Isolated synthetic records, simulated claims, no real money movement.
DO $test$
DECLARE
 v_actor uuid; v_auth uuid; v_epoch integer;
 v_prefix text:='__CF_LINKED_REFUND_ROLLBACK_TEST_'||gen_random_uuid();
 v_stay uuid:=gen_random_uuid(); v_close uuid:=gen_random_uuid();
 v_zone uuid:=gen_random_uuid(); v_type uuid:=gen_random_uuid(); v_room uuid:=gen_random_uuid(); v_room2 uuid:=gen_random_uuid();
 v_link uuid:=gen_random_uuid(); v_channel uuid:=gen_random_uuid();
 v_qr uuid:=gen_random_uuid(); v_qr2 uuid:=gen_random_uuid(); v_partial uuid:=gen_random_uuid();
 v_collect uuid:=gen_random_uuid(); v_result jsonb; v_denied boolean;
BEGIN
 SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
 FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
 AND (SELECT count(DISTINCT p.code) FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id
      WHERE rp.role_id=r.id AND p.code IN ('payment.collect','booking.lifecycle','booking.write'))=3
 ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
 BEGIN
  INSERT INTO public.zones(id,name,updated_at) VALUES(v_zone,v_prefix,now());
  INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES(v_type,v_prefix,500,now());
  INSERT INTO public.rooms(id,number,zone_id,room_type_id,status,updated_at) VALUES
   (v_room,v_prefix||'-1',v_zone,v_type,'AVAILABLE',now()),(v_room2,v_prefix||'-2',v_zone,v_type,'CLEANING',now());
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,updated_at) VALUES
   (v_stay,v_prefix||'-S','PENDING','2099-11-01','2099-11-02',now()),
   (v_close,v_prefix||'-C','CHECKED_OUT','2099-11-01','2099-11-02',now());
  INSERT INTO public.booking_rooms(id,booking_id,room_id,rate) VALUES(gen_random_uuid(),v_stay,v_room,500),(v_link,v_close,v_room2,500);
  INSERT INTO public.room_inspections(id,booking_room_id,status,updated_at) VALUES(gen_random_uuid(),v_link,'COMPLETED',now());
  INSERT INTO public.charges(id,booking_id,type,description,amount) VALUES
   (gen_random_uuid(),v_stay,'ROOM','TEST stay',500),(gen_random_uuid(),v_close,'ROOM','TEST close',500);
  INSERT INTO public.payment_channels(id,name,method,is_active,updated_at) VALUES(v_channel,v_prefix,'CASH',true,now());
  INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES
   (v_qr,v_stay,200,'PROMPTPAY_QR','REFUNDED',now()),(v_qr2,v_close,200,'PROMPTPAY_QR','REFUNDED',now()),
   (v_partial,v_stay,60.25,'PROMPTPAY_QR','PARTIALLY_REFUNDED',now()),
   (gen_random_uuid(),v_stay,100.30,'CASH','PAID',now()),(gen_random_uuid(),v_stay,10.10,'CASH','REFUNDED',now()),
   (gen_random_uuid(),v_close,500,'CASH','PAID',now());
  INSERT INTO public.payment_refunds(id,payment_id,booking_id,amount) VALUES
   (gen_random_uuid(),v_qr,v_stay,200),(gen_random_uuid(),v_qr2,v_close,200),(gen_random_uuid(),v_partial,v_stay,50.15);
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
  v_result:=public.resident_update_booking_stay(v_stay,'2099-11-01','2099-11-02',NULL,NULL,NULL,NULL);
  IF (v_result->'totals'->>'paid')::numeric<>100.30 OR (v_result->'totals'->>'outstanding')::numeric<>399.70 THEN
    RAISE EXCEPTION 'STAY_RECONCILIATION_FAILED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_collect_booking_payment(v_stay,399.71,'CASH',v_channel,NULL,gen_random_uuid());
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='OVERPAY'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'OVERPAY_ALLOWED'; END IF;
  v_result:=public.resident_collect_booking_payment(v_stay,399.70,'CASH',v_channel,NULL,v_collect);
  IF (v_result->>'amount')::numeric<>399.70 OR v_result->>'reference'<>'ชำระเงินครั้งที่ 4' THEN RAISE EXCEPTION 'WRONG_COLLECT_AMOUNT_OR_INSTALLMENT'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_collect_booking_payment(v_stay,0.01,'CASH',v_channel,NULL,gen_random_uuid());
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ALREADY_PAID'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'SETTLED_RECEIPT_ALLOWED'; END IF;
  v_result:=public.resident_close_booking_job(v_close);
  IF v_result->>'jobClosed'<>'true' THEN RAISE EXCEPTION 'FULLY_PAID_CLOSE_FAILED'; END IF;
  RESET ROLE;
  IF NOT EXISTS(SELECT 1 FROM public.bookings WHERE id=v_close AND closed_at IS NOT NULL)
   OR (SELECT count(*) FROM public.payment_refunds WHERE booking_id IN(v_stay,v_close))<>3
   OR NOT EXISTS(SELECT 1 FROM public.payments WHERE id=v_qr AND status='REFUNDED' AND amount=200)
   OR NOT EXISTS(SELECT 1 FROM public.payments WHERE id=v_collect AND created_by_id=v_actor AND amount=399.70)
   OR (SELECT count(*) FROM public.audit_logs WHERE entity_id IN(v_collect::text,v_stay::text,v_close::text))<>3
   THEN RAISE EXCEPTION 'ORIGINAL_OR_AUDIT_CHANGED'; END IF;
  RAISE EXCEPTION 'ROLLBACK_LINKED_REFUND_PROOF' USING ERRCODE='P9001';
 EXCEPTION WHEN SQLSTATE 'P9001' THEN IF SQLERRM<>'ROLLBACK_LINKED_REFUND_PROOF' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_stay,v_close))
 OR EXISTS(SELECT 1 FROM public.payments WHERE booking_id IN(v_stay,v_close))
 OR EXISTS(SELECT 1 FROM public.payment_refunds WHERE booking_id IN(v_stay,v_close))
 OR EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone)
 OR EXISTS(SELECT 1 FROM public.payment_channels WHERE id=v_channel)
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_collect::text,v_stay::text,v_close::text))
 THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
 PERFORM set_config('resident.test_linked_refund',jsonb_build_object('stayTotals',true,'overpayDenied',true,'exactPayment',true,'installmentCount',true,'settledDenied',true,'closeFullyPaid',true,'originalLedgerUnchanged',true,'actorAudit',true,'rollback',true)::text,false);
END
$test$;
SELECT current_setting('resident.test_linked_refund')::jsonb AS proof;
