-- Two-stage slip submission. Storage verification uses the existing trusted
-- service role, not a new grant to Storage or to employee sessions.
BEGIN;
CREATE SCHEMA resident_slip_ops;
REVOKE ALL ON SCHEMA resident_slip_ops FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA resident_slip_ops TO authenticated,service_role;
CREATE ROLE resident_promptpay_submit_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_slip_ops TO resident_promptpay_submit_executor;
GRANT CREATE ON SCHEMA resident_slip_ops TO resident_promptpay_submit_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_promptpay_submit_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_promptpay_submit_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_promptpay_submit_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_promptpay_submit_executor;
CREATE POLICY resident_promptpay_submit_actor_lookup ON public.employees FOR SELECT TO resident_promptpay_submit_executor
 USING (auth_user_id=(SELECT nullif(current_setting('resident.slip_actor',true),'')::uuid));
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_promptpay_submit_executor;
GRANT SELECT (id,booking_id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,
 promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,slip_storage_bucket,slip_file_name,slip_content_type,slip_size_bytes,created_at,cancelled_at),
 UPDATE (status,submitted_at,note,slip_storage_bucket,slip_storage_path,slip_file_name,slip_content_type,slip_size_bytes,updated_at)
 ON public.payments TO resident_promptpay_submit_executor;
GRANT SELECT (payment_id,booking_id,amount) ON public.payment_refunds TO resident_promptpay_submit_executor;
GRANT SELECT (booking_id,amount) ON public.charges TO resident_promptpay_submit_executor;
GRANT SELECT (id,booking_id,status) ON public.orders TO resident_promptpay_submit_executor;
GRANT SELECT (order_id,unit_price,quantity,is_extra) ON public.order_items TO resident_promptpay_submit_executor;
GRANT INSERT (id,payment_id,from_status,to_status,actor_id,note) ON public.payment_status_history TO resident_promptpay_submit_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_promptpay_submit_executor;

CREATE FUNCTION resident_slip_ops.submit_promptpay(p_prepare boolean,p_booking_id uuid,p_payment_id uuid,p_actor_auth_id uuid,p_session_epoch bigint,p_note text,p_slip jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid; v_epoch text; v_actor_id uuid; v_booking record; v_row record;
 v_note text:=nullif(btrim(p_note),''); v_now timestamp; v_paid numeric; v_pending numeric;
 v_refunds numeric; v_charges numeric; v_food numeric; v_path text;
BEGIN
 IF p_prepare IS TRUE THEN
  IF current_setting('role',true) IS DISTINCT FROM 'authenticated' OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
   OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR p_actor_auth_id IS NOT NULL OR p_session_epoch IS NOT NULL OR p_slip IS NOT NULL THEN
   RAISE EXCEPTION 'Submission preflight not authorized' USING ERRCODE='42501';
  END IF;
  v_auth_id:=nullif(v_claims->>'sub','')::uuid;
  v_epoch:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 ELSIF p_prepare IS FALSE AND current_setting('role',true)='service_role' THEN
  -- Only the trusted server can provide this actor/epoch, taken from the
  -- authenticated preflight response, never from the submitted form.
  v_auth_id:=p_actor_auth_id; v_epoch:=p_session_epoch::text;
 ELSE RAISE EXCEPTION 'Submission finalizer not authorized' USING ERRCODE='42501';
 END IF;
 IF v_auth_id IS NULL OR v_epoch IS NULL OR v_epoch !~ '^[0-9]{1,10}$' THEN
  RAISE EXCEPTION 'Submission not authorized' USING ERRCODE='42501';
 END IF;
 PERFORM set_config('resident.slip_actor',v_auth_id::text,true);
 SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
 WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint
 AND r.is_active AND p.code IN ('payment.submit','payment.collect');
 IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Submission not authorized' USING ERRCODE='42501'; END IF;
 IF p_booking_id IS NULL OR p_payment_id IS NULL OR length(v_note)>1000 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
 SELECT status,closed_at INTO v_booking FROM public.bookings WHERE id=p_booking_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_booking.status='CANCELLED' THEN RAISE EXCEPTION 'CANCELLED' USING ERRCODE='22023'; END IF;
 IF v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 SELECT id,amount,status,paid_at,submitted_at,verified_at,verified_by_id,cancelled_at,slip_storage_path,slip_storage_bucket,slip_file_name,slip_content_type,slip_size_bytes
 INTO v_row FROM public.payments WHERE id=p_payment_id AND booking_id=p_booking_id AND method='PROMPTPAY_QR';
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_row.status='PENDING_VERIFICATION' THEN RAISE EXCEPTION 'ALREADY_SUBMITTED' USING ERRCODE='22023'; END IF;
 IF v_row.status<>'AWAITING_PAYMENT' OR v_row.paid_at IS NOT NULL OR v_row.submitted_at IS NOT NULL
 OR v_row.verified_at IS NOT NULL OR v_row.verified_by_id IS NOT NULL OR v_row.cancelled_at IS NOT NULL
 OR v_row.slip_storage_path IS NOT NULL OR v_row.slip_storage_bucket IS NOT NULL OR v_row.slip_file_name IS NOT NULL
 OR v_row.slip_content_type IS NOT NULL OR v_row.slip_size_bytes IS NOT NULL OR v_row.amount<=0
 OR EXISTS(SELECT 1 FROM public.payment_refunds WHERE payment_id=p_payment_id) THEN
  RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023';
 END IF;
 -- An actual submitted slip takes precedence over other unpaid QR requests;
 -- never reserve more than current outstanding after paid ledger and other submitted slips.
 SELECT coalesce(sum(amount),0) INTO v_charges FROM public.charges WHERE booking_id=p_booking_id;
 SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
 WHERE o.booking_id=p_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
 WITH ledger AS (
  SELECT p.amount,p.status,EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id AND r.booking_id=p_booking_id) AS linked
  FROM public.payments p WHERE p.booking_id=p_booking_id
 ) SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
 -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
 coalesce(sum(amount) FILTER(WHERE status='PENDING_VERIFICATION'),0)
 INTO v_paid,v_pending FROM ledger;
 SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
 IF v_row.amount>greatest(0,v_charges+v_food-v_paid+v_refunds-v_pending) THEN RAISE EXCEPTION 'PAYMENT_RESERVED' USING ERRCODE='22023'; END IF;
 IF p_prepare THEN RETURN jsonb_build_object('actorAuthId',v_auth_id,'sessionEpoch',v_epoch::bigint); END IF;

 -- File metadata can only reach this point through the trusted service wrapper.
 IF p_slip IS NOT NULL THEN
  IF jsonb_typeof(p_slip) IS DISTINCT FROM 'object' OR coalesce(p_slip->>'path','') !~ ('^'||p_booking_id::text||'/'||p_payment_id::text||'/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
   OR jsonb_typeof(p_slip->'fileName') IS DISTINCT FROM 'string' OR length(btrim(p_slip->>'fileName')) NOT BETWEEN 1 AND 255
   OR coalesce(p_slip->>'contentType','') NOT IN ('image/jpeg','image/png','image/webp','application/pdf')
   OR coalesce(p_slip->>'size','') !~ '^[0-9]{1,7}$' THEN RAISE EXCEPTION 'INVALID_SLIP' USING ERRCODE='22023'; END IF;
  IF (p_slip->>'size')::integer NOT BETWEEN 1 AND 8388608 THEN RAISE EXCEPTION 'INVALID_SLIP' USING ERRCODE='22023'; END IF;
  v_path:=p_slip->>'path';
 END IF;
 v_now:=now() AT TIME ZONE 'UTC';
 UPDATE public.payments SET status='PENDING_VERIFICATION',submitted_at=v_now,note=coalesce(v_note,note),updated_at=v_now,
 slip_storage_bucket=CASE WHEN v_path IS NOT NULL THEN 'payment-slips' ELSE NULL END,
 slip_storage_path=v_path,slip_file_name=p_slip->>'fileName',slip_content_type=p_slip->>'contentType',slip_size_bytes=(p_slip->>'size')::integer
 WHERE id=p_payment_id AND booking_id=p_booking_id AND method='PROMPTPAY_QR' AND status='AWAITING_PAYMENT'
 RETURNING id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,
 promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at INTO STRICT v_row;
 INSERT INTO public.payment_status_history(id,payment_id,from_status,to_status,actor_id,note)
 VALUES(gen_random_uuid(),p_payment_id,'AWAITING_PAYMENT','PENDING_VERIFICATION',v_actor_id,v_note);
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor_id,v_auth_id,'PROMPTPAY_PAYMENT_SUBMITTED','PAYMENT',p_payment_id::text,
  jsonb_build_object('bookingId',p_booking_id,'hasSlip',v_path IS NOT NULL));
 RETURN jsonb_build_object('id',v_row.id,'paymentNumber',v_row.payment_number,'amount',v_row.amount,'currency',v_row.currency,
 'method',v_row.method,'purpose',v_row.purpose,'status',v_row.status,'reference',v_row.reference,'note',v_row.note,
 'paidAt',v_row.paid_at AT TIME ZONE 'UTC','submittedAt',v_row.submitted_at AT TIME ZONE 'UTC','verifiedAt',v_row.verified_at AT TIME ZONE 'UTC',
 'promptpayAccountNameSnapshot',v_row.promptpay_account_name_snapshot,'promptpayIdentifierMasked',v_row.promptpay_identifier_masked,
 'hasSlip',v_row.slip_storage_path IS NOT NULL,'createdAt',v_row.created_at AT TIME ZONE 'UTC');
END;
$fn$;
GRANT resident_promptpay_submit_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_slip_ops.submit_promptpay(boolean,uuid,uuid,uuid,bigint,text,jsonb) OWNER TO resident_promptpay_submit_executor;
REVOKE CREATE ON SCHEMA resident_slip_ops FROM resident_promptpay_submit_executor;
REVOKE ALL ON FUNCTION resident_slip_ops.submit_promptpay(boolean,uuid,uuid,uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_slip_ops.submit_promptpay(boolean,uuid,uuid,uuid,bigint,text,jsonb) TO authenticated,service_role;
CREATE FUNCTION public.resident_prepare_promptpay_submission(p_booking_id uuid,p_payment_id uuid,p_note text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF current_user<>'authenticated' OR auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
  RAISE EXCEPTION 'Submission preflight not authorized' USING ERRCODE='42501';
 END IF;
 RETURN resident_slip_ops.submit_promptpay(true,p_booking_id,p_payment_id,NULL,NULL,p_note,NULL);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_prepare_promptpay_submission(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_prepare_promptpay_submission(uuid,uuid,text) TO authenticated;
CREATE FUNCTION public.resident_finalize_promptpay_submission(p_booking_id uuid,p_payment_id uuid,p_actor_auth_id uuid,p_session_epoch bigint,p_note text,p_slip jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
DECLARE v_meta jsonb;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'Submission finalizer not authorized' USING ERRCODE='42501'; END IF;
 IF p_slip IS NOT NULL THEN
  IF jsonb_typeof(p_slip) IS DISTINCT FROM 'object' OR coalesce(p_slip->>'path','') !~ ('^'||p_booking_id::text||'/'||p_payment_id::text||'/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') THEN
   RAISE EXCEPTION 'INVALID_SLIP' USING ERRCODE='22023';
  END IF;
  SELECT o.metadata INTO v_meta FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id
  WHERE b.id='payment-slips' AND NOT b.public AND o.name=p_slip->>'path';
  IF NOT FOUND OR v_meta->>'size' IS DISTINCT FROM p_slip->>'size' OR v_meta->>'mimetype' IS DISTINCT FROM p_slip->>'contentType' THEN
   RAISE EXCEPTION 'SLIP_NOT_FOUND' USING ERRCODE='22023';
  END IF;
 END IF;
 RETURN resident_slip_ops.submit_promptpay(false,p_booking_id,p_payment_id,p_actor_auth_id,p_session_epoch,p_note,p_slip);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_finalize_promptpay_submission(uuid,uuid,uuid,bigint,text,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_finalize_promptpay_submission(uuid,uuid,uuid,bigint,text,jsonb) TO service_role;
REVOKE resident_promptpay_submit_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
