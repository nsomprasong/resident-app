-- Synthetic payment rows only. Missing-object validation reads real Storage
-- metadata but does not upload, mutate, or delete any Storage objects.
DO $test$
DECLARE
 v_actor uuid; v_auth uuid; v_epoch integer;
 v_booking uuid:=gen_random_uuid(); v_closed uuid:=gen_random_uuid();
 v_a uuid:=gen_random_uuid(); v_over uuid:=gen_random_uuid(); v_paid uuid:=gen_random_uuid(); v_other uuid:=gen_random_uuid();
 v_result jsonb; v_fake jsonb; v_denied boolean;
BEGIN
 SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
 FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
 AND EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id
  WHERE rp.role_id=r.id AND p.code IN ('payment.submit','payment.collect'))
 ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
 BEGIN
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,updated_at,closed_at) VALUES
   (v_booking,'__CF_QR_SUBMIT_ROLLBACK_'||v_booking,'PENDING','2099-12-03','2099-12-04',now(),NULL),
   (v_closed,'__CF_QR_SUBMIT_ROLLBACK_'||v_closed,'CHECKED_OUT','2099-12-03','2099-12-04',now(),now());
  INSERT INTO public.charges(id,booking_id,type,description,amount) VALUES(gen_random_uuid(),v_booking,'ROOM','FIXTURE',100);
  INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES
   (v_a,v_booking,60,'PROMPTPAY_QR','AWAITING_PAYMENT',now()),
   (v_over,v_booking,40.01,'PROMPTPAY_QR','AWAITING_PAYMENT',now()),
   (v_paid,v_booking,20,'PROMPTPAY_QR','REFUNDED',now()),
   (v_other,v_closed,10,'PROMPTPAY_QR','AWAITING_PAYMENT',now());
  INSERT INTO public.payment_refunds(id,payment_id,booking_id,amount) VALUES(gen_random_uuid(),v_paid,v_booking,20);
  v_fake:=jsonb_build_object('path',v_booking::text||'/'||v_a::text||'/'||gen_random_uuid()::text,'fileName','fixture.png','contentType','image/png','size',123);
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_prepare_promptpay_submission(v_booking,v_a,NULL); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_PREFLIGHT_ALLOWED'; END IF;
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
  v_result:=public.resident_prepare_promptpay_submission(v_booking,v_a,NULL);
  IF v_result->>'actorAuthId' IS DISTINCT FROM v_auth::text OR (v_result->>'sessionEpoch')::bigint IS DISTINCT FROM v_epoch::bigint THEN RAISE EXCEPTION 'PREFLIGHT_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_finalize_promptpay_submission(v_booking,v_a,v_auth,v_epoch,NULL,NULL); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'AUTH_FINALIZER_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM resident_slip_ops.submit_promptpay(false,v_booking,v_a,v_auth,v_epoch,NULL,NULL); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'AUTH_PRIVATE_FINALIZER_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_prepare_promptpay_submission(v_closed,v_other,NULL); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='BOOKING_CLOSED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CLOSED_ALLOWED'; END IF;
  RESET ROLE;
  IF (SELECT status FROM public.payments WHERE id=v_a)<>'AWAITING_PAYMENT' THEN RAISE EXCEPTION 'PREFLIGHT_WROTE'; END IF;
  SET LOCAL ROLE service_role;
  PERFORM set_config('request.jwt.claims','{"role":"service_role"}',true);
  v_denied:=false;
  BEGIN PERFORM public.resident_finalize_promptpay_submission(v_booking,v_a,v_auth,v_epoch+1,NULL,NULL); EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_FINAL_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_finalize_promptpay_submission(v_booking,v_a,v_auth,v_epoch,NULL,v_fake); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='SLIP_NOT_FOUND'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'FAKE_OBJECT_ALLOWED'; END IF;
  v_result:=public.resident_finalize_promptpay_submission(v_booking,v_a,v_auth,v_epoch,'Fixture note',NULL);
  IF v_result->>'status'<>'PENDING_VERIFICATION' OR v_result->>'hasSlip'<>'false' OR (v_result->>'amount')::numeric<>60
   OR v_result->>'paidAt' IS NOT NULL OR v_result->>'verifiedAt' IS NOT NULL OR v_result->>'submittedAt' IS NULL THEN RAISE EXCEPTION 'SUBMISSION_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_finalize_promptpay_submission(v_booking,v_a,v_auth,v_epoch,'Fixture note',NULL); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ALREADY_SUBMITTED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'DUPLICATE_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_finalize_promptpay_submission(v_booking,v_over,v_auth,v_epoch,NULL,NULL); EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_RESERVED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'OVERPAY_ALLOWED'; END IF;
  RESET ROLE;
  IF (SELECT count(*) FROM public.payment_status_history WHERE payment_id=v_a AND to_status='PENDING_VERIFICATION' AND actor_id=v_actor)<>1
   OR (SELECT count(*) FROM public.audit_logs WHERE entity_id=v_a::text AND action='PROMPTPAY_PAYMENT_SUBMITTED' AND actor_auth_user_id=v_auth)<>1
   OR (SELECT status FROM public.payments WHERE id=v_over)<>'AWAITING_PAYMENT'
   OR EXISTS(SELECT 1 FROM public.payments WHERE id=v_a AND (paid_at IS NOT NULL OR verified_at IS NOT NULL OR slip_storage_path IS NOT NULL))
  THEN RAISE EXCEPTION 'LEDGER_MISMATCH'; END IF;
  RAISE EXCEPTION 'ROLLBACK_SLIP_PROOF' USING ERRCODE='P9001';
 EXCEPTION WHEN SQLSTATE 'P9001' THEN IF SQLERRM<>'ROLLBACK_SLIP_PROOF' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_closed))
 OR EXISTS(SELECT 1 FROM public.payments WHERE id IN(v_a,v_over,v_paid,v_other))
 OR EXISTS(SELECT 1 FROM public.payment_status_history WHERE payment_id=v_a)
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id=v_a::text) THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
 PERFORM set_config('resident.test_qr_submit',jsonb_build_object('preflightReadOnly',true,'stalePreflightDenied',true,'authFinalizerDenied',true,'privateFinalizeDenied',true,'closedDenied',true,'staleFinalizeDenied',true,'fakeObjectDenied',true,'submittedWithoutFile',true,'duplicateDenied',true,'balanceRechecked',true,'historyAudit',true,'noSettlement',true,'rollback',true)::text,false);
END
$test$;
SELECT current_setting('resident.test_qr_submit')::jsonb AS proof;
