-- Synthetic receipts/jobs under simulated authenticated claims; no money moves.
-- Roll back every fixture, receipt, order status and audit event.
DO $test$
DECLARE
  v_actor uuid; v_auth uuid; v_epoch integer;
  v_prefix text:='__CF_FINANCE_ROLLBACK_TEST_'||gen_random_uuid()::text;
  v_booking uuid:=gen_random_uuid(); v_checkout uuid:=gen_random_uuid(); v_cancelled uuid:=gen_random_uuid();
  v_zone uuid:=gen_random_uuid(); v_type uuid:=gen_random_uuid(); v_room uuid:=gen_random_uuid(); v_link uuid:=gen_random_uuid();
  v_channel uuid:=gen_random_uuid(); v_inactive uuid:=gen_random_uuid();
  v_order uuid:=gen_random_uuid(); v_dead_order uuid:=gen_random_uuid();
  v_delivered uuid:=gen_random_uuid(); v_unfinished uuid:=gen_random_uuid();
  v_first uuid:=gen_random_uuid(); v_slip uuid:=gen_random_uuid(); v_last uuid:=gen_random_uuid(); v_inspection uuid:=gen_random_uuid();
  v_result jsonb; v_previous jsonb; v_proof jsonb; v_denied boolean;
BEGIN
  SELECT e.id,e.auth_user_id,e.session_epoch INTO STRICT v_actor,v_auth,v_epoch
    FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    WHERE e.is_active AND NOT e.must_reset_password AND e.auth_user_id IS NOT NULL AND r.is_active
      AND EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id WHERE rp.role_id=r.id AND p.code='payment.collect')
      AND EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id WHERE rp.role_id=r.id AND p.code='booking.lifecycle')
    ORDER BY (r.code='ADMIN') DESC,e.id LIMIT 1;
  BEGIN
    INSERT INTO public.zones(id,name,updated_at) VALUES(v_zone,v_prefix,now());
    INSERT INTO public.room_types(id,name,base_price,updated_at) VALUES(v_type,v_prefix,600,now());
    INSERT INTO public.rooms(id,number,zone_id,room_type_id,status,updated_at) VALUES(v_room,v_prefix,v_zone,v_type,'CLEANING',now());
    INSERT INTO public.bookings(id,reference,status,check_in,check_out,updated_at) VALUES
      (v_booking,v_prefix||'-A','PENDING','2099-11-01','2099-11-02',now()),
      (v_checkout,v_prefix||'-B','CHECKED_OUT','2099-11-01','2099-11-02',now()),
      (v_cancelled,v_prefix||'-C','CANCELLED','2099-11-01','2099-11-02',now());
    INSERT INTO public.booking_rooms(id,booking_id,room_id,rate) VALUES(v_link,v_checkout,v_room,600);
    INSERT INTO public.charges(id,booking_id,type,description,amount) VALUES
      (gen_random_uuid(),v_booking,'ROOM','TEST invoice',1000),
      (gen_random_uuid(),v_checkout,'ROOM','TEST checkout',600);
    INSERT INTO public.payment_channels(id,name,method,is_active,updated_at) VALUES
      (v_channel,v_prefix||'-CASH','CASH',true,now()),(v_inactive,v_prefix||'-INACTIVE','CARD',false,now());
    INSERT INTO public.orders(id,number,booking_id,status,updated_at) VALUES
      (v_order,v_prefix||'-O1',v_booking,'DELIVERED',now()),(v_dead_order,v_prefix||'-O2',v_booking,'CANCELLED',now()),
      (v_delivered,v_prefix||'-O3',v_checkout,'DELIVERED',now()),(v_unfinished,v_prefix||'-O4',v_checkout,'PREPARING',now());
    INSERT INTO public.order_items(id,order_id,custom_name,quantity,unit_price,is_extra) VALUES
      (gen_random_uuid(),v_order,'TEST food',2,50,true),(gen_random_uuid(),v_order,'TEST included',1,500,false),
      (gen_random_uuid(),v_dead_order,'TEST cancelled',1,200,true),
      (gen_random_uuid(),v_delivered,'TEST delivered',1,100,true),(gen_random_uuid(),v_unfinished,'TEST unfinished',1,100,true);

    SET LOCAL ROLE authenticated;
    PERFORM set_config('request.jwt.claim.sub',v_auth::text,true);
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch::bigint+1))::text,true);
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_booking,300,'CASH',v_channel,NULL,v_first);
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'STALE_RECEIPT_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_close_booking_job(v_checkout);
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'STALE_CLOSE_ALLOWED'; END IF;
    PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_auth,'role','authenticated','app_metadata',jsonb_build_object('session_epoch',v_epoch))::text,true);
    v_denied:=false;
    BEGIN INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES(gen_random_uuid(),v_booking,1,'CASH','PAID',now());
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'DIRECT_RECEIPT_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN UPDATE public.bookings SET closed_at=now() WHERE id=v_booking;
    EXCEPTION WHEN insufficient_privilege THEN v_denied:=true; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'DIRECT_CLOSE_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_booking,1.001,'CARD',v_channel,NULL,gen_random_uuid());
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INVALID_AMOUNT'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'SUBCENT_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_booking,1,'CASH',v_inactive,NULL,gen_random_uuid());
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='CHANNEL_NOT_FOUND'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'INACTIVE_CHANNEL_ALLOWED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_booking,1100.01,'CASH',v_channel,NULL,gen_random_uuid());
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='OVERPAY'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'OVERPAY_ALLOWED'; END IF;
    v_result:=public.resident_collect_booking_payment(v_booking,300,'TRANSFER',v_channel,NULL,v_first);
    IF (v_result->>'id')::uuid<>v_first OR v_result->>'reference'<>'เงินมัดจำ' OR v_result->>'method'<>'CASH' THEN RAISE EXCEPTION 'FIRST_RECEIPT_MISMATCH'; END IF;
    v_previous:=v_result;
    v_result:=public.resident_collect_booking_payment(v_booking,300,'TRANSFER',v_channel,NULL,v_first);
    IF v_result IS DISTINCT FROM v_previous THEN RAISE EXCEPTION 'RETRY_MISMATCH'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_booking,301,'CASH',v_channel,NULL,v_first);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='REQUEST_CONFLICT'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'CHANGED_REQUEST_ALLOWED'; END IF;
    RESET ROLE;
    IF (SELECT count(*) FROM public.payments WHERE booking_id=v_booking)<>1
      OR NOT EXISTS(SELECT 1 FROM public.payments WHERE id=v_first AND amount=300 AND created_by_id=v_actor AND status='PAID')
      OR (SELECT count(*) FROM public.audit_logs WHERE entity_id=v_first::text AND action='PAYMENT_COLLECTED' AND actor_auth_user_id=v_auth)<>1
      THEN RAISE EXCEPTION 'DUPLICATE_RECEIPT_OR_WRONG_ACTOR'; END IF;
    INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES(v_slip,v_booking,500,'PROMPTPAY_QR','PENDING_VERIFICATION',now());
    SET LOCAL ROLE authenticated;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_booking,300.01,'CASH',v_channel,NULL,gen_random_uuid());
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_PENDING'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'SUBMITTED_SLIP_DOUBLE_COLLECTED'; END IF;
    v_result:=public.resident_collect_booking_payment(v_booking,100,'CASH',v_channel,'TEST reference',gen_random_uuid());
    IF v_result->>'reference'<>'TEST reference' THEN RAISE EXCEPTION 'REFERENCE_MISMATCH'; END IF;
    RESET ROLE;
    UPDATE public.payments SET status='CANCELLED' WHERE id=v_slip;
    INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES(gen_random_uuid(),v_booking,25,'CASH','REFUNDED',now());
    INSERT INTO public.payment_refunds(id,payment_id,booking_id,amount) VALUES(gen_random_uuid(),v_first,v_booking,50);
    SET LOCAL ROLE authenticated;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_booking,775.01,'CASH',v_channel,NULL,gen_random_uuid());
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='OVERPAY'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'NET_PAID_MISMATCH'; END IF;
    v_result:=public.resident_collect_booking_payment(v_booking,775,'CARD',NULL,NULL,gen_random_uuid());
    IF v_result->>'reference'<>'ชำระเงินครั้งที่ 3' OR v_result->>'method'<>'CARD' THEN RAISE EXCEPTION 'INSTALLMENT_MISMATCH'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_booking,0.01,'CASH',v_channel,NULL,gen_random_uuid());
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='ALREADY_PAID'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'SETTLED_INVOICE_COLLECTED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_cancelled,10,'CASH',v_channel,NULL,gen_random_uuid());
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='CANCELLED'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'CANCELLED_BOOKING_COLLECTED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_close_booking_job(v_booking);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='NOT_CHECKED_OUT'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'PENDING_BOOKING_CLOSED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_close_booking_job(v_checkout);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_OUTSTANDING'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'UNPAID_BOOKING_CLOSED'; END IF;
    v_result:=public.resident_collect_booking_payment(v_checkout,700,'CASH',v_channel,NULL,v_last);
    IF (v_result->>'cancelledUnfinishedOrders')::int<>1 THEN RAISE EXCEPTION 'CHECKOUT_CANCELLATION_MISMATCH'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_close_booking_job(v_checkout);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='INSPECTION_PENDING'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'UNINSPECTED_BOOKING_CLOSED'; END IF;
    RESET ROLE;
    IF NOT EXISTS(SELECT 1 FROM public.orders WHERE id=v_delivered AND status='DELIVERED')
      OR NOT EXISTS(SELECT 1 FROM public.orders WHERE id=v_unfinished AND status='CANCELLED') THEN RAISE EXCEPTION 'KITCHEN_ORDER_MISMATCH'; END IF;
    INSERT INTO public.room_inspections(id,booking_room_id,status,updated_at) VALUES(v_inspection,v_link,'COMPLETED',now());
    INSERT INTO public.payments(id,booking_id,amount,method,status,updated_at) VALUES(gen_random_uuid(),v_checkout,50,'PROMPTPAY_QR','PENDING_VERIFICATION',now());
    SET LOCAL ROLE authenticated;
    v_denied:=false;
    BEGIN PERFORM public.resident_close_booking_job(v_checkout);
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='PAYMENT_PENDING'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'UNRESOLVED_SLIP_CLOSED'; END IF;
    RESET ROLE;
    UPDATE public.payments SET status='CANCELLED' WHERE booking_id=v_checkout AND status='PENDING_VERIFICATION';
    SET LOCAL ROLE authenticated;
    v_result:=public.resident_close_booking_job(v_checkout);
    IF v_result->>'jobClosed'<>'true' OR v_result->>'closedAt' IS NULL THEN RAISE EXCEPTION 'JOB_CLOSE_FAILED'; END IF;
    v_previous:=v_result;
    v_result:=public.resident_close_booking_job(v_checkout);
    IF v_result IS DISTINCT FROM v_previous THEN RAISE EXCEPTION 'REPEAT_CLOSE_CHANGED'; END IF;
    v_denied:=false;
    BEGIN PERFORM public.resident_collect_booking_payment(v_checkout,1,'CASH',v_channel,NULL,gen_random_uuid());
    EXCEPTION WHEN invalid_parameter_value THEN v_denied:=SQLERRM='BOOKING_CLOSED'; END;
    IF NOT v_denied THEN RAISE EXCEPTION 'CLOSED_JOB_COLLECTED'; END IF;
    v_result:=public.resident_collect_booking_payment(v_checkout,700,'CASH',v_channel,NULL,v_last);
    IF (v_result->>'id')::uuid<>v_last THEN RAISE EXCEPTION 'RECEIPT_REPLAY_AFTER_CLOSING_FAILED'; END IF;
    RESET ROLE;
    IF (SELECT count(*) FROM public.audit_logs WHERE entity_id=v_checkout::text AND action='BOOKING_JOB_CLOSED' AND actor_auth_user_id=v_auth)<>1
      OR NOT EXISTS (SELECT 1 FROM public.bookings WHERE id=v_checkout AND closed_at IS NOT NULL AND status='CHECKED_OUT')
      THEN RAISE EXCEPTION 'CLOSE_ACTOR_AUDIT_MISMATCH'; END IF;
    v_proof:=jsonb_build_object('staleReceiptDenied',true,'staleCloseDenied',true,'directReceiptDenied',true,'directCloseDenied',true,
      'subCentDenied',true,'inactiveChannelDenied',true,'overpayDenied',true,'depositChannelAndActor',true,'sameRequestIdempotent',true,
      'changedRequestDenied',true,'submittedSlipReserved',true,'partialCollection',true,'netPaidRefunds',true,'installmentNumber',true,
      'settledDenied',true,'cancelledDenied',true,'pendingBookingCannotClose',true,'unpaidCannotClose',true,'selectiveKitchenCancellation',true,
      'inspectionRequired',true,'submittedSlipMustResolve',true,'closeAndActorAudit',true,'repeatCloseIdempotent',true,
      'newPaymentAfterCloseDenied',true,'existingReceiptRecoveryAfterClose',true);
    RAISE EXCEPTION 'ROLLBACK_FINANCE_PROOF' USING ERRCODE='P9001';
  EXCEPTION WHEN SQLSTATE 'P9001' THEN
    IF SQLERRM<>'ROLLBACK_FINANCE_PROOF' THEN RAISE; END IF;
  END;
  IF EXISTS(SELECT 1 FROM public.bookings WHERE id IN(v_booking,v_checkout,v_cancelled))
    OR EXISTS(SELECT 1 FROM public.payments WHERE booking_id IN(v_booking,v_checkout,v_cancelled))
    OR EXISTS(SELECT 1 FROM public.payment_channels WHERE id IN(v_channel,v_inactive))
    OR EXISTS(SELECT 1 FROM public.zones WHERE id=v_zone)
    OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_id IN(v_booking::text,v_checkout::text,v_cancelled::text,v_first::text,v_last::text))
    THEN RAISE EXCEPTION 'ROLLBACK_FAILED'; END IF;
  PERFORM set_config('resident.test_finance', (v_proof||jsonb_build_object('rollback',true))::text,false);
END
$test$;
SELECT current_setting('resident.test_finance')::jsonb AS proof;
