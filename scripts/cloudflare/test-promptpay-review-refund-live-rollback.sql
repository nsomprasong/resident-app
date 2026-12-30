-- Synthetic records, rolled back inside the test. No bank or Storage requests.
DO $test$
DECLARE
 v_actor uuid; v_auth uuid; v_epoch integer;
 v_booking uuid:=gen_random_uuid(); v_closed uuid:=gen_random_uuid();
 v_a uuid:=gen_random_uuid(); v_b uuid:=gen_random_uuid(); v_c uuid:=gen_random_uuid();
 v_verify uuid:=gen_random_uuid(); v_undo uuid:=gen_random_uuid(); v_refund uuid:=gen_random_uuid();
 v_result jsonb; v_replay jsonb; v_denied boolean;
BEGIN
 SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
 FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
 AND (SELECT count(DISTINCT p.code) FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id
  WHERE rp.role_id=r.id AND p.code IN ('payment.verify','payment.refund'))=2
 ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
 BEGIN
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,updated_at,closed_at) VALUES
   (v_booking,'__CF_QR_REVIEW_ROLLBACK_'||v_booking,'PENDING','2099-12-03','2099-12-04',now(),NULL),
   (v_closed,'__CF_QR_REVIEW_ROLLBACK_'||v_closed,'CHECKED_OUT','2099-12-03','2099-12-04',now(),now());
  INSERT INTO public.charges(id,booking_id,type,description,amount) VALUES(gen_random_uuid(),v_booking,'ROOM','FIXTURE',150);
  INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at,submitted_at) VALUES
   (v_a,v_booking,100.25,'PROMPTPAY_QR','PENDING_VERIFICATION',now(),now()),
   (v_b,v_booking,49.75,'PROMPTPAY_QR','PENDING_VERIFICATION',now(),now()),
   (v_c,v_closed,10,'PROMPTPAY_QR','PENDING_VERIFICATION',now(),now());
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_review_promptpay(v_booking,v_a,'verify',NULL,v_verify); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_VERIFY_ALLOWED'; END IF;
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
  v_result:=public.resident_review_promptpay(v_booking,v_a,'verify','Fixture',v_verify);
  IF v_result->>'status'<>'VERIFIED' OR v_result->>'verifiedAt' IS NULL OR v_result->>'paidAt' IS NULL OR (v_result->>'amount')::numeric<>100.25 THEN RAISE EXCEPTION 'VERIFY_MISMATCH'; END IF;
  v_replay:=public.resident_review_promptpay(v_booking,v_a,'verify','Fixture',v_verify);
  IF v_replay IS DISTINCT FROM v_result THEN RAISE EXCEPTION 'VERIFY_REPLAY_MISMATCH'; END IF;
  v_result:=public.resident_review_promptpay(v_booking,v_a,'unverify',NULL,v_undo);
  IF v_result->>'status'<>'PENDING_VERIFICATION' OR v_result->>'verifiedAt' IS NOT NULL OR v_result->>'paidAt' IS NOT NULL OR v_result->>'submittedAt' IS NULL THEN RAISE EXCEPTION 'UNDO_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_review_promptpay(v_booking,v_a,'verify','Fixture',v_verify); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='REQUEST_CONFLICT'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_REPLAY_ALLOWED'; END IF;
  v_result:=public.resident_review_promptpay(v_booking,v_a,'verify',NULL,gen_random_uuid());
  v_result:=public.resident_review_promptpay(v_booking,v_b,'verify',NULL,gen_random_uuid());
  IF v_result->>'status'<>'VERIFIED' OR (v_result->>'amount')::numeric<>49.75 THEN RAISE EXCEPTION 'EXACT_BALANCE_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_review_promptpay(v_closed,v_c,'verify',NULL,gen_random_uuid()); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='BOOKING_CLOSED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CLOSED_VERIFY_ALLOWED'; END IF;
  v_result:=public.resident_review_promptpay(v_closed,v_c,'reject','Fixture cleanup',gen_random_uuid());
  IF v_result->>'status'<>'REJECTED' OR v_result->>'paidAt' IS NOT NULL THEN RAISE EXCEPTION 'REJECT_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_promptpay(v_booking,v_a,100.26,NULL,gen_random_uuid()); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='OVER_REFUND'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'OVER_REFUND_ALLOWED'; END IF;
  v_result:=public.resident_refund_promptpay(v_booking,v_a,40.25,'Fixture refund',v_refund);
  IF v_result->'payment'->>'status'<>'PARTIALLY_REFUNDED' OR (v_result->'refund'->>'amount')::numeric<>40.25 THEN RAISE EXCEPTION 'PARTIAL_REFUND_MISMATCH'; END IF;
  v_replay:=public.resident_refund_promptpay(v_booking,v_a,40.25,'Fixture refund',v_refund);
  IF v_replay IS DISTINCT FROM v_result THEN RAISE EXCEPTION 'REFUND_REPLAY_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_promptpay(v_booking,v_a,40.26,'Fixture refund',v_refund); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='REQUEST_CONFLICT'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'REFUND_REPLAY_CONFLICT_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_review_promptpay(v_booking,v_a,'unverify',NULL,gen_random_uuid()); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'REFUNDED_REVERSAL_ALLOWED'; END IF;
  v_result:=public.resident_refund_promptpay(v_booking,v_a,60.00,'Fixture remainder',gen_random_uuid());
  IF v_result->'payment'->>'status'<>'REFUNDED' OR (v_result->'payment'->>'amount')::numeric<>100.25 OR v_result->'payment'->>'paidAt' IS NULL THEN RAISE EXCEPTION 'FULL_REFUND_MISMATCH'; END IF;
  RESET ROLE;
  IF (SELECT sum(amount) FROM public.payment_refunds WHERE payment_id=v_a)<>100.25
   OR (SELECT count(*) FROM public.payment_status_history WHERE payment_id=v_a AND actor_id=v_actor)<>5
   OR (SELECT count(*) FROM public.audit_logs WHERE entity_id=v_a::text AND action='PROMPTPAY_PAYMENT_REFUNDED' AND actor_auth_user_id=v_auth)<>2
   OR (SELECT status FROM public.payments WHERE id=v_b)<>'VERIFIED' THEN RAISE EXCEPTION 'LEDGER_MISMATCH'; END IF;
  RAISE EXCEPTION 'ROLLBACK_REVIEW_PROOF' USING ERRCODE='P9001';
 EXCEPTION WHEN SQLSTATE 'P9001' THEN IF SQLERRM<>'ROLLBACK_REVIEW_PROOF' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_closed))
 OR EXISTS(SELECT 1 FROM public.payments WHERE id IN(v_a,v_b,v_c))
 OR EXISTS(SELECT 1 FROM public.payment_refunds WHERE payment_id=v_a)
 OR EXISTS(SELECT 1 FROM public.payment_status_history WHERE payment_id=v_a)
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_a::text) THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
 PERFORM set_config('resident.test_qr_review',jsonb_build_object('staleDenied',true,'verified',true,'verifyReplay',true,'unverified',true,'oldReplayDenied',true,'exactBalance',true,'closedVerifyDenied',true,'rejectCleanup',true,'overRefundDenied',true,'partialRefund',true,'refundReplay',true,'refundConflictDenied',true,'refundReversalDenied',true,'fullRefund',true,'atomicLedger',true,'rolledBack',true)::text,false);
END
$test$;
SELECT current_setting('resident.test_qr_review')::jsonb AS proof;
