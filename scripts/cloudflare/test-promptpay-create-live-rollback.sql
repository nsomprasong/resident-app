-- Synthetic QR requests only. No payment or real QR image is produced.
DO $test$
DECLARE
 v_actor uuid; v_auth uuid; v_epoch integer;
 v_prefix text:='__CF_QR_CREATE_ROLLBACK_TEST_'||gen_random_uuid();
 v_booking uuid:=gen_random_uuid(); v_cancel uuid:=gen_random_uuid(); v_closed uuid:=gen_random_uuid();
 v_acct_a uuid:=gen_random_uuid(); v_acct_b uuid:=gen_random_uuid(); v_inactive uuid:=gen_random_uuid();
 v_original uuid:=gen_random_uuid(); v_a uuid:=gen_random_uuid(); v_b uuid:=gen_random_uuid(); v_last uuid:=gen_random_uuid();
 v_batch jsonb; v_result jsonb; v_previous jsonb; v_denied boolean;
BEGIN
 SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
 FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
 AND EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id
      WHERE rp.role_id=r.id AND p.code IN ('payment.create','payment.collect'))
 ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
 BEGIN
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,updated_at,closed_at) VALUES
   (v_booking,v_prefix||'-1','PENDING','2099-11-01','2099-11-02',now(),NULL),
   (v_cancel,v_prefix||'-2','CANCELLED','2099-11-01','2099-11-02',now(),NULL),
   (v_closed,v_prefix||'-3','CHECKED_OUT','2099-11-01','2099-11-02',now(),now());
  INSERT INTO public.charges(id,booking_id,type,description,amount) VALUES(gen_random_uuid(),v_booking,'ROOM','TEST',500);
  INSERT INTO public.promptpay_accounts(id,display_name,id_type,identifier,account_name,is_active,updated_at) VALUES
   (v_acct_a,v_prefix||'-A','PHONE','0800000000','Fixture A',true,now()),
   (v_acct_b,v_prefix||'-B','NATIONAL_ID_OR_TAX_ID','0000000000000','Fixture B',true,now()),
   (v_inactive,v_prefix||'-X','EWALLET','000000000000000','Fixture inactive',false,now());
  INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES(v_original,v_booking,200,'PROMPTPAY_QR','REFUNDED',now());
  INSERT INTO public.payment_refunds(id,payment_id,booking_id,amount) VALUES(gen_random_uuid(),v_original,v_booking,200);
  v_batch:=jsonb_build_array(
    jsonb_build_object('accountId',v_acct_a,'requestId',v_a,'amount',100.25,'purpose','PARTIAL'),
    jsonb_build_object('accountId',v_acct_b,'requestId',v_b,'amount',199.75,'purpose','PARTIAL'));
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_create_promptpay_requests(v_booking,v_batch);
   EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'STALE_QR_ALLOWED'; END IF;
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
  v_denied:=false;
  BEGIN PERFORM public.resident_create_promptpay_requests(v_cancel,v_batch);
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='CANCELLED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CANCELLED_QR_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_create_promptpay_requests(v_closed,v_batch);
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='BOOKING_CLOSED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CLOSED_QR_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_create_promptpay_requests(v_booking,jsonb_set(v_batch,'{1,accountId}',to_jsonb(v_inactive)));
   EXCEPTION WHEN no_data_found THEN v_denied:=SQLERRM='ACCOUNT_NOT_FOUND'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'INACTIVE_QR_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_create_promptpay_requests(v_booking,jsonb_set(v_batch,'{1,amount}','400.00'));
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='OVERPAY'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'OVERPAY_QR_ALLOWED'; END IF;
  RESET ROLE;
  IF (SELECT count(*) FROM public.payments WHERE booking_id=v_booking)<>1 THEN RAISE EXCEPTION 'PARTIAL_BATCH_INSERTED'; END IF;
  SET LOCAL ROLE authenticated;
  v_previous:=public.resident_create_promptpay_requests(v_booking,v_batch);
  IF jsonb_array_length(v_previous)<>2 OR (v_previous->0->'payment'->>'id')::uuid<>v_a
   OR (v_previous->1->'payment'->>'amount')::numeric<>199.75 OR v_previous->0->'payment'->>'status'<>'AWAITING_PAYMENT'
   OR v_previous::text LIKE '%0800000000%' OR v_previous->0->'payment'->>'promptpayIdentifierMasked'<>'080-XXX-0000'
   THEN RAISE EXCEPTION 'QR_RESPONSE_MISMATCH'; END IF;
  IF public.resident_create_promptpay_requests(v_booking,v_batch) IS DISTINCT FROM v_previous THEN RAISE EXCEPTION 'REPLAY_FAILED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_create_promptpay_requests(v_booking,jsonb_set(v_batch,'{0,amount}','100.26'));
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='REQUEST_CONFLICT'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'CHANGED_REPLAY_ALLOWED'; END IF;
  v_denied:=false;
  BEGIN PERFORM public.resident_create_promptpay_requests(v_booking,jsonb_build_array(jsonb_build_object('accountId',v_acct_b,'requestId',v_last,'amount',200.01,'purpose','PARTIAL')));
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_RESERVED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'RESERVED_QR_ALLOWED'; END IF;
  v_result:=public.resident_create_promptpay_requests(v_booking,jsonb_build_array(jsonb_build_object('accountId',v_acct_b,'requestId',v_last,'amount',200,'purpose','PARTIAL')));
  IF (v_result->0->'payment'->>'amount')::numeric<>200 THEN RAISE EXCEPTION 'REMAINDER_MISMATCH'; END IF;
  RESET ROLE;
  IF (SELECT count(*) FROM public.payments WHERE booking_id=v_booking)<>4 OR
   (SELECT count(*) FROM public.payment_status_history WHERE payment_id IN(v_a,v_b,v_last) AND actor_id=v_actor AND to_status='AWAITING_PAYMENT')<>3 OR
   (SELECT count(*) FROM public.audit_logs WHERE entity_id IN(v_a::text,v_b::text,v_last::text) AND action='PROMPTPAY_PAYMENT_CREATED' AND actor_auth_user_id=v_auth)<>3
   THEN RAISE EXCEPTION 'QR_LEDGER_AUDIT_MISMATCH'; END IF;
  UPDATE public.promptpay_accounts SET identifier='0801000000',updated_at=now()+interval '1 minute' WHERE id=v_acct_a;
  SET LOCAL ROLE authenticated;
  v_denied:=false;
  BEGIN PERFORM public.resident_create_promptpay_requests(v_booking,v_batch);
   EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ACCOUNT_CHANGED'; END;
  IF NOT v_denied THEN RAISE EXCEPTION 'ACCOUNT_CHANGED_QR_REPLAY_ALLOWED'; END IF;
  RESET ROLE;
  RAISE EXCEPTION 'ROLLBACK_QR_PROOF' USING ERRCODE='P9001';
 EXCEPTION WHEN SQLSTATE 'P9001' THEN IF SQLERRM<>'ROLLBACK_QR_PROOF' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_cancel,v_closed))
  OR EXISTS(SELECT 1 FROM public.promptpay_accounts WHERE id IN(v_acct_a,v_acct_b,v_inactive))
  OR EXISTS(SELECT 1 FROM public.payments WHERE booking_id=v_booking)
  OR EXISTS(SELECT 1 FROM public.payment_status_history WHERE payment_id IN(v_a,v_b,v_last))
  OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_a::text,v_b::text,v_last::text)) THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
 PERFORM set_config('resident.test_qr_create',jsonb_build_object('staleDenied',true,'cancelledDenied',true,'closedDenied',true,'inactiveDenied',true,'overpayDenied',true,'atomicBatch',true,'maskedResponse',true,'replay',true,'changedReplayDenied',true,'reservation',true,'exactRemainder',true,'historyAudit',true,'accountVersion',true,'rollback',true)::text,false);
END
$test$;
SELECT current_setting('resident.test_qr_create')::jsonb AS proof;
