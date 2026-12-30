-- Cancel only an unsettled QR. Never delete evidence, alter the amount or record a refund.
BEGIN;
CREATE ROLE resident_promptpay_cancel_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_promptpay_cancel_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_promptpay_cancel_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_promptpay_cancel_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_promptpay_cancel_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_promptpay_cancel_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_promptpay_cancel_executor;
CREATE POLICY resident_promptpay_cancel_actor_lookup ON public.employees FOR SELECT TO resident_promptpay_cancel_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,booking_id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,
 promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancel_reason,cancelled_at,verified_by_id),
 UPDATE (status,note,cancel_reason,cancelled_at,updated_at) ON public.payments TO resident_promptpay_cancel_executor;
GRANT SELECT (payment_id) ON public.payment_refunds TO resident_promptpay_cancel_executor;
GRANT INSERT (id,payment_id,from_status,to_status,actor_id,note) ON public.payment_status_history TO resident_promptpay_cancel_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_promptpay_cancel_executor;

CREATE FUNCTION resident_ops.cancel_promptpay_request(p_booking_id uuid,p_payment_id uuid,p_note text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor_id uuid; v_row record; v_original public."PaymentStatus";
 v_note text:=nullif(btrim(p_note),''); v_now timestamp;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
  OR coalesce(v_claims->>'is_anonymous','false')<>'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
  RAISE EXCEPTION 'QR cancellation is not authorized' USING ERRCODE='42501';
 END IF;
 SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
 WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
 AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code IN ('payment.cancel','payment.collect');
 IF v_actor_id IS NULL THEN RAISE EXCEPTION 'QR cancellation is not authorized' USING ERRCODE='42501'; END IF;
 IF p_booking_id IS NULL OR p_payment_id IS NULL OR length(v_note)>1000 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
 SELECT id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,
 promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancel_reason,cancelled_at
 INTO v_row FROM public.payments WHERE id=p_payment_id AND booking_id=p_booking_id AND method='PROMPTPAY_QR';
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 -- Never suppress a paid/verified/refunded record, even if older data has an inconsistent status.
 IF v_row.paid_at IS NOT NULL OR v_row.verified_at IS NOT NULL OR v_row.verified_by_id IS NOT NULL
  OR EXISTS(SELECT 1 FROM public.payment_refunds WHERE payment_id=p_payment_id) THEN
  RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023';
 END IF;
 IF v_row.status='CANCELLED' THEN
  IF v_row.cancelled_at IS NULL OR v_row.cancel_reason IS DISTINCT FROM v_note THEN
   RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023';
  END IF;
 ELSIF v_row.status IN ('AWAITING_PAYMENT','PENDING_VERIFICATION') THEN
  v_original:=v_row.status; v_now:=now() AT TIME ZONE 'UTC';
  UPDATE public.payments SET status='CANCELLED',note=coalesce(v_note,note),cancel_reason=v_note,cancelled_at=v_now,updated_at=v_now
   WHERE id=p_payment_id AND booking_id=p_booking_id AND method='PROMPTPAY_QR' AND status=v_original
   RETURNING id,payment_number,amount,currency,method,purpose,status,reference,note,paid_at,submitted_at,verified_at,verified_by_id,
    promptpay_account_name_snapshot,promptpay_identifier_masked,slip_storage_path,created_at,cancel_reason,cancelled_at INTO STRICT v_row;
  INSERT INTO public.payment_status_history(id,payment_id,from_status,to_status,actor_id,note)
   VALUES(gen_random_uuid(),p_payment_id,v_original,'CANCELLED',v_actor_id,v_note);
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
   VALUES(v_actor_id,v_auth_id,'PROMPTPAY_PAYMENT_CANCELLED','PAYMENT',p_payment_id::text,
    jsonb_build_object('bookingId',p_booking_id,'fromStatus',v_original,'toStatus','CANCELLED','note',v_note));
 ELSE RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023';
 END IF;
 RETURN jsonb_build_object('id',v_row.id,'paymentNumber',v_row.payment_number,'amount',v_row.amount,'currency',v_row.currency,
 'method',v_row.method,'purpose',v_row.purpose,'status',v_row.status,'reference',v_row.reference,'note',v_row.note,
 'paidAt',v_row.paid_at AT TIME ZONE 'UTC','submittedAt',v_row.submitted_at AT TIME ZONE 'UTC','verifiedAt',v_row.verified_at AT TIME ZONE 'UTC',
 'promptpayAccountNameSnapshot',v_row.promptpay_account_name_snapshot,'promptpayIdentifierMasked',v_row.promptpay_identifier_masked,
 'hasSlip',v_row.slip_storage_path IS NOT NULL,'createdAt',v_row.created_at AT TIME ZONE 'UTC');
END;
$fn$;
GRANT resident_promptpay_cancel_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.cancel_promptpay_request(uuid,uuid,text) OWNER TO resident_promptpay_cancel_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_promptpay_cancel_executor;
REVOKE ALL ON FUNCTION resident_ops.cancel_promptpay_request(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.cancel_promptpay_request(uuid,uuid,text) TO authenticated;
CREATE FUNCTION public.resident_cancel_promptpay_request(p_booking_id uuid,p_payment_id uuid,p_note text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
DECLARE v_uid uuid:=auth.uid();
BEGIN
 IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'QR cancellation is not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.cancel_promptpay_request(p_booking_id,p_payment_id,p_note);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_cancel_promptpay_request(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_cancel_promptpay_request(uuid,uuid,text) TO authenticated;
REVOKE resident_promptpay_cancel_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
