-- Synthetic records only; never issue a real QR or touch Storage.
DO $test$
DECLARE
 v_actor uuid; v_auth uuid; v_epoch integer;
 v_booking uuid:=gen_random_uuid(); v_other uuid:=gen_random_uuid();
 v_a uuid:=gen_random_uuid(); v_b uuid:=gen_random_uuid(); v_paid uuid:=gen_random_uuid(); v_cash uuid:=gen_random_uuid();
 v_result jsonb; v_replay jsonb; v_denied boolean;
BEGIN
 SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
 FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
 AND EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id
  WHERE rp.role_id=r.id AND p.code IN ('payment.cancel','payment.collect'))
 ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
 BEGIN
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,updated_at) VALUES
   (v_booking,'__CF_QR_CANCEL_ROLLBACK_'||v_booking,'PENDING','2099-12-01','2099-12-02',now()),
   (v_other,'__CF_QR_CANCEL_ROLLBACK_'||v_other,'CANCELLED','2099-12-01','2099-12-02',now());
  INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at,submitted_at,slip_storage_path,paid_at)
   VALUES(v_a,v_booking,100.25,'PROMPTPAY_QR','AWAITING_PAYMENT',now(),NULL,NULL,NULL),
    (v_b,v_other,50,'PROMPTPAY_QR','PENDING_VERIFICATION',now(),now(),'synthetic-only-not-an-object',NULL),
    (v_paid,v_booking,25,'PROMPTPAY_QR','VERIFIED',now(),now(),NULL,now()),
    (v_cash,v_booking,10,'CASH','PENDING',now(),NULL,NULL,NULL);
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_cancel_promptpay_request(v_booking,v_a,NULL); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_ALLOWED'; END IF;
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_cancel_promptpay_request(v_other,v_a,NULL); EXCEPTION WHEN no_data_found THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'WRONG_BOOKING_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_cancel_promptpay_request(v_booking,v_paid,NULL); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INVALID_STATUS_TRANSITION'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'PAID_CANCEL_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_cancel_promptpay_request(v_booking,v_cash,NULL); EXCEPTION WHEN no_data_found THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CASH_CANCEL_ALLOWED'; END IF;
  v_result:=public.resident_cancel_promptpay_request(v_booking,v_a,'Fixture reason');
  v_replay:=public.resident_cancel_promptpay_request(v_booking,v_a,'Fixture reason');
  IF v_result IS DISTINCT FROM v_replay OR v_result->>'status'<>'CANCELLED' OR (v_result->>'amount')::numeric<>100.25 THEN RAISE EXCEPTION 'CANCEL_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_cancel_promptpay_request(v_booking,v_a,'Changed reason'); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CHANGED_REPLAY_ALLOWED'; END IF;
  v_result:=public.resident_cancel_promptpay_request(v_other,v_b,NULL);
  IF v_result->>'status'<>'CANCELLED' OR v_result->>'hasSlip'<>'true' OR v_result->>'submittedAt' IS NULL THEN RAISE EXCEPTION 'EVIDENCE_LOST'; END IF;
  RESET ROLE;
  IF (SELECT count(*) FROM public.payment_status_history WHERE payment_id IN(v_a,v_b) AND to_status='CANCELLED' AND actor_id=v_actor)<>2
   OR (SELECT count(*) FROM public.audit_logs WHERE entity_id IN(v_a::text,v_b::text) AND action='PROMPTPAY_PAYMENT_CANCELLED' AND actor_auth_user_id=v_auth)<>2
   OR (SELECT slip_storage_path FROM public.payments WHERE id=v_b) IS DISTINCT FROM 'synthetic-only-not-an-object'
   OR EXISTS(SELECT 1 FROM public.payment_refunds WHERE payment_id IN(v_a,v_b))
   OR EXISTS(SELECT 1 FROM public.payments WHERE id IN(v_a,v_b) AND (paid_at IS NOT NULL OR verified_at IS NOT NULL OR cancelled_at IS NULL))
   THEN RAISE EXCEPTION 'HISTORY_OR_EVIDENCE_MISMATCH'; END IF;
  RAISE EXCEPTION 'ROLLBACK_QR_CANCEL' USING ERRCODE='P9001';
 EXCEPTION WHEN SQLSTATE 'P9001' THEN IF SQLERRM<>'ROLLBACK_QR_CANCEL' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_other))
 OR EXISTS(SELECT 1 FROM public.payments WHERE id IN(v_a,v_b,v_paid,v_cash))
 OR EXISTS(SELECT 1 FROM public.payment_status_history WHERE payment_id IN(v_a,v_b))
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_a::text,v_b::text))
 THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
 PERFORM set_config('resident.test_qr_cancel',jsonb_build_object('staleDenied',true,'wrongBookingDenied',true,'paidDenied',true,'cashDenied',true,'cancelled',true,'replay',true,'changedReplayDenied',true,'evidencePreserved',true,'historyAudit',true,'noRefund',true,'rollback',true)::text,false);
END
$test$;
SELECT current_setting('resident.test_qr_cancel')::jsonb AS proof;
