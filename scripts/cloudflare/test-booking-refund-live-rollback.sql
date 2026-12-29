-- Synthetic booking/refund ledger only; all writes rolled back.
DO $test$
DECLARE
 v_actor uuid; v_auth uuid; v_epoch integer;
 v_prefix text:='__CF_REFUND_ROLLBACK_TEST_'||gen_random_uuid()::text;
 v_booking uuid:=gen_random_uuid(); v_active uuid:=gen_random_uuid();
 v_cash uuid:=gen_random_uuid(); v_inactive uuid:=gen_random_uuid();
 v_manual uuid:=gen_random_uuid(); v_full uuid:=gen_random_uuid(); v_partial uuid:=gen_random_uuid();
 v_first uuid:=gen_random_uuid(); v_last uuid:=gen_random_uuid();
 v_result jsonb; v_previous jsonb; v_denied boolean; v_proof jsonb;
BEGIN
 SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
 FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
 AND EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id WHERE rp.role_id=r.id AND p.code='payment.refund')
 ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
 BEGIN
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,updated_at) VALUES
   (v_booking,v_prefix||'-C','CANCELLED','2099-11-01','2099-11-02',now()),(v_active,v_prefix||'-P','PENDING','2099-11-01','2099-11-02',now());
  INSERT INTO public.payment_channels(id,name,method,is_active,updated_at) VALUES
   (v_cash,v_prefix||'-CASH','CASH',true,now()),(v_inactive,v_prefix||'-INACTIVE','TRANSFER',false,now());
  INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES
   (v_manual,v_booking,100.25,'CASH','PAID',now()),(v_full,v_booking,200,'PROMPTPAY_QR','REFUNDED',now()),
   (v_partial,v_booking,300,'PROMPTPAY_QR','PARTIALLY_REFUNDED',now()),(gen_random_uuid(),v_booking,999,'PROMPTPAY_QR','PENDING_VERIFICATION',now()),
   (gen_random_uuid(),v_booking,20,'CASH','REFUNDED',now());
  INSERT INTO public.payment_refunds(id,payment_id,booking_id,amount) VALUES
   (gen_random_uuid(),v_manual,v_booking,10.05),(gen_random_uuid(),v_full,v_booking,200),(gen_random_uuid(),v_partial,v_booking,100);
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_booking,30.10,v_cash,v_first);
   EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_REFUND_ALLOWED'; END IF;
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
  v_denied:=false;
  BEGIN INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES(gen_random_uuid(),v_booking,1,'CASH','REFUNDED',now());
   EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'DIRECT_REFUND_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_active,1,v_cash,gen_random_uuid());
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='NOT_CANCELLED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'ACTIVE_REFUND_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_booking,1.001,v_cash,gen_random_uuid());
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INVALID_AMOUNT'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'SUBCENT_REFUND_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_booking,1,v_inactive,gen_random_uuid());
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='CHANNEL_NOT_FOUND'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'INACTIVE_REFUND_CHANNEL_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_booking,70.21,v_cash,gen_random_uuid());
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='OVER_REFUND'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'QR_OR_OVER_REFUND_ALLOWED'; END IF;
  v_previous:=public.resident_refund_cancelled_booking(v_booking,30.10,v_cash,v_first);
  IF (v_previous->>'id')::uuid<>v_first OR (v_previous->>'amount')::numeric<>30.10 THEN RAISE EXCEPTION 'REFUND_RESULT_MISMATCH'; END IF;
  v_result:=public.resident_refund_cancelled_booking(v_booking,30.10,v_cash,v_first);
  IF v_result IS DISTINCT FROM v_previous THEN RAISE EXCEPTION 'REPLAY_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_booking,30.11,v_cash,v_first);
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='REQUEST_CONFLICT'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CHANGED_REFUND_REQUEST_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_active,30.10,v_cash,v_first);
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='REQUEST_CONFLICT'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'OTHER_BOOKING_REFUND_REQUEST_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_booking,40.11,v_cash,gen_random_uuid());
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='OVER_REFUND'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'EXCESS_REMAINING_REFUND_ALLOWED'; END IF;
  v_result:=public.resident_refund_cancelled_booking(v_booking,40.10,v_cash,v_last);
  IF (v_result->>'amount')::numeric<>40.10 THEN RAISE EXCEPTION 'FINAL_REFUND_MISMATCH'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_refund_cancelled_booking(v_booking,0.01,v_cash,gen_random_uuid());
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='OVER_REFUND'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'EXHAUSTED_MANUAL_REFUND_ALLOWED'; END IF;
  IF public.resident_refund_cancelled_booking(v_booking,30.10,v_cash,v_first) IS DISTINCT FROM v_previous THEN RAISE EXCEPTION 'FINAL_REPLAY_MISMATCH'; END IF;
  RESET ROLE;
  IF (SELECT count(*) FROM public.payments WHERE booking_id=v_booking)<>7 OR
    NOT EXISTS(SELECT 1 FROM public.payments WHERE id=v_first AND status='REFUNDED' AND amount=30.1 AND created_by_id=v_actor AND method='CASH' AND reference='คืนเงินครั้งที่ 2') OR
    NOT EXISTS(SELECT 1 FROM public.payments WHERE id=v_last AND status='REFUNDED' AND amount=40.1 AND reference='คืนเงินครั้งที่ 3') OR
    NOT EXISTS(SELECT 1 FROM public.payments WHERE id=v_manual AND status='PAID' AND amount=100.25) OR
    (SELECT count(*) FROM public.payment_refunds WHERE booking_id=v_booking)<>3 OR
    (SELECT count(*) FROM public.audit_logs WHERE entity_id IN(v_first::text,v_last::text) AND action='REFUND_CREATED' AND actor_auth_user_id=v_auth)<>2
    THEN RAISE EXCEPTION 'LEDGER_OR_ACTOR_MISMATCH'; END IF;
  v_proof:=jsonb_build_object('staleDenied',true,'directDenied',true,'activeDenied',true,'subcentDenied',true,'inactiveChannelDenied',true,
   'overRefundDenied',true,'mixedQrBalance',true,'exactPartial',true,'sameRequestReplay',true,'changedRequestDenied',true,'otherBookingDenied',true,
   'exactRemainder',true,'exhaustedDenied',true,'replayAfterExhaustion',true,'unchangedOriginalAndLinkedLedger',true,'actorAndAudit',true);
  RAISE EXCEPTION 'ROLLBACK_REFUND_PROOF' USING ERRCODE='P9001';
 EXCEPTION WHEN SQLSTATE 'P9001' THEN IF SQLERRM<>'ROLLBACK_REFUND_PROOF' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_active)) OR EXISTS(SELECT 1 FROM public.payments WHERE booking_id=v_booking)
 OR EXISTS(SELECT 1 FROM public.payment_refunds WHERE booking_id=v_booking) OR EXISTS(SELECT 1 FROM public.payment_channels WHERE id IN(v_cash,v_inactive))
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_first::text,v_last::text)) THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
 PERFORM set_config('resident.test_refund',(v_proof||jsonb_build_object('rollback',true))::text,false);
END
$test$;
SELECT current_setting('resident.test_refund')::jsonb AS proof;
