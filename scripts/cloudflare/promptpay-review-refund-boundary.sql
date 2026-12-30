-- Operator-reviewed PromptPay transitions and linked refund ledger entries.
-- No bank requests, storage writes, or amount/booking mutation.
BEGIN;
CREATE ROLE resident_promptpay_review_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_promptpay_review_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_promptpay_review_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_promptpay_review_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_promptpay_review_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_promptpay_review_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_promptpay_review_executor;
CREATE POLICY resident_promptpay_review_executor_actor ON public.employees FOR SELECT TO resident_promptpay_review_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_promptpay_review_executor;
GRANT SELECT (id,booking_id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,
 promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancelled_at),
 UPDATE (status,note,paid_at,verified_at,verified_by_id,updated_at) ON public.payments TO resident_promptpay_review_executor;
GRANT INSERT (id,payment_id,from_status,to_status,actor_id,note) ON public.payment_status_history TO resident_promptpay_review_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_promptpay_review_executor;
GRANT SELECT (id,payment_id,from_status,to_status,actor_id,note) ON public.payment_status_history TO resident_promptpay_review_executor;
GRANT SELECT (payment_id,booking_id,amount) ON public.payment_refunds TO resident_promptpay_review_executor;
GRANT SELECT (booking_id,amount) ON public.charges TO resident_promptpay_review_executor;
GRANT SELECT (id,booking_id,status) ON public.orders TO resident_promptpay_review_executor;
GRANT SELECT (order_id,unit_price,quantity,is_extra) ON public.order_items TO resident_promptpay_review_executor;
CREATE ROLE resident_promptpay_refund_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_promptpay_refund_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_promptpay_refund_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_promptpay_refund_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_promptpay_refund_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_promptpay_refund_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_promptpay_refund_executor;
CREATE POLICY resident_promptpay_refund_executor_actor ON public.employees FOR SELECT TO resident_promptpay_refund_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_promptpay_refund_executor;
GRANT SELECT (id,booking_id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,
 promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancelled_at),
 UPDATE (status,updated_at) ON public.payments TO resident_promptpay_refund_executor;
GRANT INSERT (id,payment_id,from_status,to_status,actor_id,note) ON public.payment_status_history TO resident_promptpay_refund_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_promptpay_refund_executor;
GRANT SELECT (id,payment_id,booking_id,amount,reason,created_by_id),INSERT (id,payment_id,booking_id,amount,reason,created_by_id) ON public.payment_refunds TO resident_promptpay_refund_executor;

CREATE FUNCTION resident_ops.review_promptpay(p_booking_id uuid,p_payment_id uuid,p_action text,p_note text,p_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor_id uuid;
 v_booking record; v_row record; v_history record; v_from public."PaymentStatus"; v_to public."PaymentStatus";
 v_note text:=nullif(btrim(p_note),''); v_history_note text; v_audit text; v_now timestamp;
 v_paid numeric; v_pending numeric; v_refunds numeric; v_charges numeric; v_food numeric;
 v_id uuid:=coalesce(p_request_id,gen_random_uuid());
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'PromptPay operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
 WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint
 AND r.is_active AND p.code='payment.verify';
 IF v_actor_id IS NULL THEN RAISE EXCEPTION 'PromptPay operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_booking_id IS NULL OR p_payment_id IS NULL OR length(v_note)>1000 OR p_action IS NULL
 OR p_action NOT IN ('verify','reject','unverify') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_action='reject' AND v_note IS NULL THEN RAISE EXCEPTION 'NOTE_REQUIRED' USING ERRCODE='22023'; END IF;
 v_from:=CASE WHEN p_action='unverify' THEN 'VERIFIED'::public."PaymentStatus" ELSE 'PENDING_VERIFICATION'::public."PaymentStatus" END;
 v_to:=CASE p_action WHEN 'verify' THEN 'VERIFIED'::public."PaymentStatus" WHEN 'reject' THEN 'REJECTED'::public."PaymentStatus" ELSE 'PENDING_VERIFICATION'::public."PaymentStatus" END;
 v_audit:=CASE p_action WHEN 'verify' THEN 'PROMPTPAY_PAYMENT_VERIFIED' WHEN 'reject' THEN 'PROMPTPAY_PAYMENT_REJECTED' ELSE 'PROMPTPAY_PAYMENT_UNVERIFIED' END;
 v_history_note:=CASE WHEN p_action='unverify' THEN coalesce(v_note,'ยกเลิกการยืนยัน') ELSE v_note END;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
 SELECT id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancelled_at INTO v_row FROM public.payments WHERE id=p_payment_id AND booking_id=p_booking_id AND method='PROMPTPAY_QR';
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF p_request_id IS NOT NULL THEN
  SELECT payment_id,from_status,to_status,actor_id,note INTO v_history FROM public.payment_status_history WHERE id=p_request_id;
  IF FOUND THEN
   IF v_history.payment_id IS DISTINCT FROM p_payment_id OR v_history.from_status IS DISTINCT FROM v_from OR v_history.to_status IS DISTINCT FROM v_to
   OR v_history.actor_id IS DISTINCT FROM v_actor_id OR v_history.note IS DISTINCT FROM v_history_note OR v_row.status IS DISTINCT FROM v_to
   THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END IF;
   RETURN jsonb_build_object('id',v_row.id,'paymentNumber',v_row.payment_number,'amount',v_row.amount,'currency',v_row.currency,
 'method',v_row.method,'purpose',v_row.purpose,'status',v_row.status,'reference',v_row.reference,'note',v_row.note,
 'paidAt',v_row.paid_at AT TIME ZONE 'UTC','submittedAt',v_row.submitted_at AT TIME ZONE 'UTC','verifiedAt',v_row.verified_at AT TIME ZONE 'UTC',
 'promptpayAccountNameSnapshot',v_row.promptpay_account_name_snapshot,'promptpayIdentifierMasked',v_row.promptpay_identifier_masked,
 'hasSlip',v_row.slip_storage_path IS NOT NULL,'createdAt',v_row.created_at AT TIME ZONE 'UTC');
  END IF;
 END IF;
 SELECT status,closed_at INTO v_booking FROM public.bookings WHERE id=p_booking_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF p_action<>'reject' THEN
  IF v_booking.status='CANCELLED' THEN RAISE EXCEPTION 'CANCELLED' USING ERRCODE='22023'; END IF;
  IF v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 END IF;
 IF v_row.status IS DISTINCT FROM v_from OR v_row.cancelled_at IS NOT NULL OR v_row.amount<=0 THEN
  RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023'; END IF;
 IF EXISTS(SELECT 1 FROM public.payment_refunds WHERE payment_id=p_payment_id) THEN RAISE EXCEPTION 'HAS_REFUNDS' USING ERRCODE='22023'; END IF;
 IF p_action='unverify' THEN
  IF v_row.paid_at IS NULL OR v_row.verified_at IS NULL THEN RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023'; END IF;
 ELSE
  IF v_row.paid_at IS NOT NULL OR v_row.verified_at IS NOT NULL OR v_row.verified_by_id IS NOT NULL
  OR (p_action='verify' AND v_row.submitted_at IS NULL) THEN RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023'; END IF;
 END IF;
 IF p_action='verify' THEN
  SELECT coalesce(sum(amount),0) INTO v_charges FROM public.charges WHERE booking_id=p_booking_id;
  SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
   WHERE o.booking_id=p_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
  WITH ledger AS (
  SELECT p.id,p.amount,p.status,EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id AND r.booking_id=p_booking_id) AS linked
  FROM public.payments p WHERE p.booking_id=p_booking_id
 ) SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
 -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
 coalesce(sum(amount) FILTER(WHERE status='PENDING_VERIFICATION' AND id<>p_payment_id),0) INTO v_paid,v_pending FROM ledger;
  SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
  IF v_row.amount>greatest(0,v_charges+v_food-v_paid+v_refunds-v_pending) THEN RAISE EXCEPTION 'PAYMENT_RESERVED' USING ERRCODE='22023'; END IF;
 END IF;
 v_now:=now() AT TIME ZONE 'UTC';
 UPDATE public.payments SET status=v_to,note=coalesce(v_note,note),updated_at=v_now,
 paid_at=CASE WHEN p_action='verify' THEN v_now ELSE NULL END,
 verified_at=CASE WHEN p_action='verify' THEN v_now ELSE NULL END,
 verified_by_id=CASE WHEN p_action='verify' THEN v_actor_id ELSE NULL END
 WHERE id=p_payment_id AND booking_id=p_booking_id AND method='PROMPTPAY_QR' AND status=v_from
 RETURNING id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancelled_at INTO STRICT v_row;
 BEGIN
  INSERT INTO public.payment_status_history(id,payment_id,from_status,to_status,actor_id,note)
  VALUES(v_id,p_payment_id,v_from,v_to,v_actor_id,v_history_note);
 EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor_id,v_auth_id,v_audit,'PAYMENT',p_payment_id::text,jsonb_build_object('bookingId',p_booking_id,'fromStatus',v_from,'toStatus',v_to,'note',v_note,'requestId',v_id));
 RETURN jsonb_build_object('id',v_row.id,'paymentNumber',v_row.payment_number,'amount',v_row.amount,'currency',v_row.currency,
 'method',v_row.method,'purpose',v_row.purpose,'status',v_row.status,'reference',v_row.reference,'note',v_row.note,
 'paidAt',v_row.paid_at AT TIME ZONE 'UTC','submittedAt',v_row.submitted_at AT TIME ZONE 'UTC','verifiedAt',v_row.verified_at AT TIME ZONE 'UTC',
 'promptpayAccountNameSnapshot',v_row.promptpay_account_name_snapshot,'promptpayIdentifierMasked',v_row.promptpay_identifier_masked,
 'hasSlip',v_row.slip_storage_path IS NOT NULL,'createdAt',v_row.created_at AT TIME ZONE 'UTC');
END;
$fn$;

CREATE FUNCTION resident_ops.refund_promptpay(p_booking_id uuid,p_payment_id uuid,p_amount numeric,p_reason text,p_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor_id uuid;
 v_row record; v_booking record; v_refund record; v_from public."PaymentStatus"; v_to public."PaymentStatus";
 v_reason text:=nullif(btrim(p_reason),''); v_id uuid:=coalesce(p_request_id,gen_random_uuid());
 v_refunded numeric; v_paid numeric; v_refunds numeric; v_now timestamp;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'PromptPay operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
 WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint
 AND r.is_active AND p.code='payment.refund';
 IF v_actor_id IS NULL THEN RAISE EXCEPTION 'PromptPay operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_booking_id IS NULL OR p_payment_id IS NULL OR p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity')
 OR p_amount<=0 OR p_amount>99999999.99 OR p_amount<>round(p_amount,2) OR length(v_reason)>1000 THEN RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
 SELECT id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancelled_at INTO v_row FROM public.payments WHERE id=p_payment_id AND booking_id=p_booking_id AND method='PROMPTPAY_QR';
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF p_request_id IS NOT NULL THEN
  SELECT id,payment_id,booking_id,amount,reason,created_by_id INTO v_refund FROM public.payment_refunds WHERE id=p_request_id;
  IF FOUND THEN
   IF v_refund.payment_id IS DISTINCT FROM p_payment_id OR v_refund.booking_id IS DISTINCT FROM p_booking_id OR v_refund.amount IS DISTINCT FROM p_amount
   OR v_refund.reason IS DISTINCT FROM v_reason OR v_refund.created_by_id IS DISTINCT FROM v_actor_id THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END IF;
   RETURN jsonb_build_object('payment',jsonb_build_object('id',v_row.id,'paymentNumber',v_row.payment_number,'amount',v_row.amount,'currency',v_row.currency,
 'method',v_row.method,'purpose',v_row.purpose,'status',v_row.status,'reference',v_row.reference,'note',v_row.note,
 'paidAt',v_row.paid_at AT TIME ZONE 'UTC','submittedAt',v_row.submitted_at AT TIME ZONE 'UTC','verifiedAt',v_row.verified_at AT TIME ZONE 'UTC',
 'promptpayAccountNameSnapshot',v_row.promptpay_account_name_snapshot,'promptpayIdentifierMasked',v_row.promptpay_identifier_masked,
 'hasSlip',v_row.slip_storage_path IS NOT NULL,'createdAt',v_row.created_at AT TIME ZONE 'UTC'),'refund',jsonb_build_object('id',v_refund.id,'amount',v_refund.amount,'reason',v_refund.reason));
  END IF;
 ELSE
  -- Legacy clients may omit an id for the first refund, but a repeated
  -- identical refund must carry an explicit distinct request ID.
  IF EXISTS(SELECT 1 FROM public.payment_refunds WHERE payment_id=p_payment_id AND booking_id=p_booking_id AND amount=p_amount
    AND reason IS NOT DISTINCT FROM v_reason AND created_by_id=v_actor_id) THEN RAISE EXCEPTION 'REFUND_REQUEST_ID_REQUIRED' USING ERRCODE='22023'; END IF;
 END IF;
 SELECT status,closed_at INTO v_booking FROM public.bookings WHERE id=p_booking_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 IF v_row.status NOT IN ('VERIFIED','PARTIALLY_REFUNDED') OR v_row.paid_at IS NULL OR v_row.verified_at IS NULL OR v_row.cancelled_at IS NOT NULL
 OR v_row.amount<=0 THEN RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023'; END IF;
 IF EXISTS(SELECT 1 FROM public.payment_refunds WHERE payment_id=p_payment_id AND booking_id IS DISTINCT FROM p_booking_id)
 THEN RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023'; END IF;
 SELECT coalesce(sum(amount),0) INTO v_refunded FROM public.payment_refunds WHERE payment_id=p_payment_id AND booking_id=p_booking_id;
 IF v_refunded<0 OR (v_row.status='VERIFIED' AND v_refunded<>0) OR (v_row.status='PARTIALLY_REFUNDED' AND (v_refunded<=0 OR v_refunded>=v_row.amount))
 THEN RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023'; END IF;
  WITH ledger AS (
  SELECT p.id,p.amount,p.status,EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id AND r.booking_id=p_booking_id) AS linked
  FROM public.payments p WHERE p.booking_id=p_booking_id
 ) SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
 -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0) INTO v_paid FROM ledger;
 SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
 IF p_amount>greatest(0,least(v_row.amount-v_refunded,v_paid-v_refunds)) THEN RAISE EXCEPTION 'OVER_REFUND' USING ERRCODE='22023'; END IF;
 v_from:=v_row.status; v_to:=CASE WHEN p_amount=v_row.amount-v_refunded THEN 'REFUNDED'::public."PaymentStatus" ELSE 'PARTIALLY_REFUNDED'::public."PaymentStatus" END;
 BEGIN
  INSERT INTO public.payment_refunds(id,payment_id,booking_id,amount,reason,created_by_id)
   VALUES(v_id,p_payment_id,p_booking_id,p_amount,v_reason,v_actor_id);
 EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END;
 v_now:=now() AT TIME ZONE 'UTC';
 UPDATE public.payments SET status=v_to,updated_at=v_now
 WHERE id=p_payment_id AND booking_id=p_booking_id AND status=v_from
 RETURNING id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancelled_at INTO STRICT v_row;
 INSERT INTO public.payment_status_history(id,payment_id,from_status,to_status,actor_id,note)
 VALUES(gen_random_uuid(),p_payment_id,v_from,v_to,v_actor_id,v_reason);
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor_id,v_auth_id,'PROMPTPAY_PAYMENT_REFUNDED','PAYMENT',p_payment_id::text,jsonb_build_object('bookingId',p_booking_id,'amount',p_amount,'refundId',v_id));
 RETURN jsonb_build_object('payment',jsonb_build_object('id',v_row.id,'paymentNumber',v_row.payment_number,'amount',v_row.amount,'currency',v_row.currency,
 'method',v_row.method,'purpose',v_row.purpose,'status',v_row.status,'reference',v_row.reference,'note',v_row.note,
 'paidAt',v_row.paid_at AT TIME ZONE 'UTC','submittedAt',v_row.submitted_at AT TIME ZONE 'UTC','verifiedAt',v_row.verified_at AT TIME ZONE 'UTC',
 'promptpayAccountNameSnapshot',v_row.promptpay_account_name_snapshot,'promptpayIdentifierMasked',v_row.promptpay_identifier_masked,
 'hasSlip',v_row.slip_storage_path IS NOT NULL,'createdAt',v_row.created_at AT TIME ZONE 'UTC'),'refund',jsonb_build_object('id',v_id,'amount',p_amount,'reason',v_reason));
END;
$fn$;
GRANT resident_promptpay_review_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.review_promptpay(uuid,uuid,text,text,uuid) OWNER TO resident_promptpay_review_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_promptpay_review_executor;
REVOKE ALL ON FUNCTION resident_ops.review_promptpay(uuid,uuid,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.review_promptpay(uuid,uuid,text,text,uuid) TO authenticated;
CREATE FUNCTION public.resident_review_promptpay(p_booking_id uuid,p_payment_id uuid,p_action text,p_note text,p_request_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'PromptPay operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.review_promptpay(p_booking_id,p_payment_id,p_action,p_note,p_request_id);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_review_promptpay(uuid,uuid,text,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_review_promptpay(uuid,uuid,text,text,uuid) TO authenticated;
REVOKE resident_promptpay_review_executor FROM CURRENT_USER;
GRANT resident_promptpay_refund_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.refund_promptpay(uuid,uuid,numeric,text,uuid) OWNER TO resident_promptpay_refund_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_promptpay_refund_executor;
REVOKE ALL ON FUNCTION resident_ops.refund_promptpay(uuid,uuid,numeric,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.refund_promptpay(uuid,uuid,numeric,text,uuid) TO authenticated;
CREATE FUNCTION public.resident_refund_promptpay(p_booking_id uuid,p_payment_id uuid,p_amount numeric,p_reason text,p_request_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'PromptPay operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.refund_promptpay(p_booking_id,p_payment_id,p_amount,p_reason,p_request_id);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_refund_promptpay(uuid,uuid,numeric,text,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_refund_promptpay(uuid,uuid,numeric,text,uuid) TO authenticated;
REVOKE resident_promptpay_refund_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
