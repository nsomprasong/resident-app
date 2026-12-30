-- All synthetic rows roll back. No actual QR image, payment, or bank request.
DO $test$
DECLARE
 v_auth uuid; v_epoch integer;
 v_booking uuid:=gen_random_uuid(); v_closed uuid:=gen_random_uuid(); v_acct uuid:=gen_random_uuid();
 v_a uuid:=gen_random_uuid(); v_b uuid:=gen_random_uuid(); v_cash uuid:=gen_random_uuid(); v_cash2 uuid:=gen_random_uuid();
 v_result jsonb; v_denied boolean;
BEGIN
 SELECT e.auth_user_id,e.session_epoch INTO STRICT v_auth,v_epoch
 FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
 AND EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id WHERE rp.role_id=r.id AND p.code='payment.collect')
 ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
 BEGIN
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,updated_at,closed_at) VALUES
   (v_booking,'__CF_QR_RESERVE_ROLLBACK_'||v_booking,'PENDING','2099-12-03','2099-12-04',now(),NULL),
   (v_closed,'__CF_QR_RESERVE_ROLLBACK_'||v_closed,'CHECKED_OUT','2099-12-03','2099-12-04',now(),now());
  INSERT INTO public.promptpay_accounts(id,display_name,id_type,identifier,account_name,is_active,updated_at)
   VALUES(v_acct,'__CF_QR_RESERVE_ROLLBACK_'||v_acct,'NATIONAL_ID_OR_TAX_ID','0000000000000','Fixture',true,now());
  INSERT INTO public.charges(id,booking_id,type,description,amount) VALUES(gen_random_uuid(),v_booking,'ROOM','FIXTURE',100);
  INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at,promptpay_account_id,submitted_at) VALUES
   (v_a,v_booking,40,'PROMPTPAY_QR','AWAITING_PAYMENT',now(),v_acct,NULL),
   (v_b,v_booking,30,'PROMPTPAY_QR','PENDING_VERIFICATION',now(),v_acct,now());
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_check_promptpay_qr(v_booking,ARRAY[v_a]); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_ALLOWED'; END IF;
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
  IF public.resident_check_promptpay_qr(v_booking,ARRAY[v_a]) IS DISTINCT FROM true THEN RAISE EXCEPTION 'AWAITING_QR_DENIED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_check_promptpay_qr(v_booking,ARRAY[v_b]); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INVALID_STATUS_TRANSITION'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'SUBMITTED_QR_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_collect_booking_payment(v_booking,30.01,'CASH',NULL,NULL,v_cash); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_PENDING'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'RESERVED_OVERPAY_ALLOWED'; END IF;
  v_result:=public.resident_collect_booking_payment(v_booking,30,'CASH',NULL,NULL,v_cash);
  IF (v_result->>'amount')::numeric<>30 OR v_result->>'status'<>'PAID' THEN RAISE EXCEPTION 'MANUAL_MISMATCH'; END IF;
  IF public.resident_check_promptpay_qr(v_booking,ARRAY[v_a]) IS DISTINCT FROM true THEN RAISE EXCEPTION 'EXACT_BALANCE_DENIED'; END IF;
  RESET ROLE;
  UPDATE public.charges SET amount=99 WHERE booking_id=v_booking;
  SET LOCAL ROLE authenticated;
  v_denied:=false;
  BEGIN PERFORM public.resident_check_promptpay_qr(v_booking,ARRAY[v_a]); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_RESERVED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'OVER_RESERVED_QR_ALLOWED'; END IF;
  RESET ROLE;
  UPDATE public.charges SET amount=100 WHERE booking_id=v_booking;
  SET LOCAL ROLE authenticated;
  v_result:=public.resident_cancel_promptpay_request(v_booking,v_a,'Fixture unused QR');
  IF v_result->>'status'<>'CANCELLED' THEN RAISE EXCEPTION 'CANCEL_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_check_promptpay_qr(v_booking,ARRAY[v_a]); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INVALID_STATUS_TRANSITION'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CANCELLED_QR_ALLOWED'; END IF;
  v_result:=public.resident_collect_booking_payment(v_booking,40,'CASH',NULL,NULL,v_cash2);
  IF (v_result->>'amount')::numeric<>40 THEN RAISE EXCEPTION 'RELEASE_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_collect_booking_payment(v_booking,0.01,'CASH',NULL,NULL,gen_random_uuid()); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_PENDING'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'SUBMITTED_RESERVATION_LOST'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_check_promptpay_qr(v_closed,ARRAY[v_a]); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='BOOKING_CLOSED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CLOSED_ALLOWED'; END IF;
  RESET ROLE;
  IF (SELECT sum(amount) FROM public.payments WHERE booking_id=v_booking AND status='PAID')<>70
   OR (SELECT count(*) FROM public.payments WHERE booking_id=v_booking)<>4
   OR (SELECT count(*) FROM public.audit_logs WHERE entity_id IN(v_cash::text,v_cash2::text) AND action='PAYMENT_COLLECTED')<>2
   THEN RAISE EXCEPTION 'LEDGER_MISMATCH'; END IF;
  RAISE EXCEPTION 'ROLLBACK_RESERVATION_PROOF' USING ERRCODE='P9001';
 EXCEPTION WHEN SQLSTATE 'P9001' THEN IF SQLERRM<>'ROLLBACK_RESERVATION_PROOF' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_closed))
 OR EXISTS(SELECT 1 FROM public.promptpay_accounts WHERE id=v_acct)
 OR EXISTS(SELECT 1 FROM public.payments WHERE id IN(v_a,v_b,v_cash,v_cash2))
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_a::text,v_cash::text,v_cash2::text))
 THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
 PERFORM set_config('resident.test_qr_reserve',jsonb_build_object('staleDenied',true,'awaitingEligible',true,'submittedDenied',true,'overCollectionDenied',true,'unreservedCollect',true,'exactBalance',true,'changedBalanceDenied',true,'cancelledQrDenied',true,'releasedReservation',true,'submittedReserved',true,'closedDenied',true,'ledger',true,'rolledBack',true)::text,false);
END
$test$;
SELECT current_setting('resident.test_qr_reserve')::jsonb AS proof;
