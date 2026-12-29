-- Cancellation refund ledger only. Does not transfer money or modify existing receipts.
BEGIN;
CREATE ROLE resident_booking_refund_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_booking_refund_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_booking_refund_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch)
  ON public.employees TO resident_booking_refund_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_booking_refund_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_booking_refund_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_booking_refund_executor;
CREATE POLICY resident_booking_refund_actor_lookup ON public.employees FOR SELECT TO resident_booking_refund_executor
  USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status) ON public.bookings TO resident_booking_refund_executor;
GRANT SELECT (id,method,is_active) ON public.payment_channels TO resident_booking_refund_executor;
GRANT SELECT (id,booking_id,amount,status,channel_id,created_by_id),
  INSERT (id,booking_id,amount,method,channel_id,status,reference,paid_at,created_by_id,updated_at)
  ON public.payments TO resident_booking_refund_executor;
GRANT SELECT (booking_id,payment_id,amount) ON public.payment_refunds TO resident_booking_refund_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
  ON public.audit_logs TO resident_booking_refund_executor;

CREATE FUNCTION resident_ops.refund_cancelled_booking(p_booking_id uuid,p_amount numeric,p_channel_id uuid,p_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid := nullif(v_claims->>'sub','')::uuid;
  v_epoch text := coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_status public."BookingStatus";
  v_method public."PaymentMethod";
  v_id uuid:=coalesce(p_request_id,gen_random_uuid());
  v_existing record;
  v_manual numeric;
  v_total numeric;
  v_manual_linked numeric;
  v_total_linked numeric;
  v_refund_count integer;
BEGIN
  IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims->>'is_anonymous','false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Cancellation refund is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='payment.refund';
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Cancellation refund is not authorized' USING ERRCODE='42501'; END IF;
  IF p_booking_id IS NULL OR p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity')
    OR p_amount<=0 OR p_amount>99999999.99 OR p_amount<>round(p_amount,2) THEN
    RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE='22023';
  END IF;
  IF p_channel_id IS NULL THEN RAISE EXCEPTION 'CHANNEL_NOT_FOUND' USING ERRCODE='22023'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
  IF p_request_id IS NOT NULL THEN
    SELECT id,booking_id,amount,status,channel_id,created_by_id INTO v_existing FROM public.payments WHERE id=p_request_id;
    IF FOUND THEN
      IF v_existing.booking_id IS DISTINCT FROM p_booking_id OR v_existing.created_by_id IS DISTINCT FROM v_actor_id
        OR v_existing.amount IS DISTINCT FROM p_amount OR v_existing.status<>'REFUNDED'
        OR v_existing.channel_id IS DISTINCT FROM p_channel_id
        OR EXISTS(SELECT 1 FROM public.payment_refunds WHERE payment_id=p_request_id) THEN
        RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023';
      END IF;
      RETURN jsonb_build_object('id',v_existing.id,'amount',v_existing.amount);
    END IF;
  END IF;
  SELECT status INTO v_status FROM public.bookings WHERE id=p_booking_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_status<>'CANCELLED' THEN RAISE EXCEPTION 'NOT_CANCELLED' USING ERRCODE='22023'; END IF;
  SELECT method INTO v_method FROM public.payment_channels WHERE id=p_channel_id AND is_active;
  IF NOT FOUND THEN RAISE EXCEPTION 'CHANNEL_NOT_FOUND' USING ERRCODE='22023'; END IF;

  -- REFUNDED with an associated refund is an original receipt, not a separate
  -- negative ledger entry. Manual refunds never consume verified QR balances.
  WITH ledger AS (
    SELECT p.id,p.amount,p.status,
      EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.booking_id=p_booking_id AND r.payment_id=p.id) AS linked
    FROM public.payments p WHERE p.booking_id=p_booking_id
  )
  SELECT coalesce(sum(amount) FILTER(WHERE status='PAID'),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
    coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
    count(*) FILTER(WHERE status='REFUNDED' AND NOT linked)+1
  INTO v_manual,v_total,v_refund_count FROM ledger;
  SELECT coalesce(sum(r.amount) FILTER(WHERE p.status='PAID' AND p.booking_id=p_booking_id),0),coalesce(sum(r.amount),0)
    INTO v_manual_linked,v_total_linked FROM public.payment_refunds r
    JOIN public.payments p ON p.id=r.payment_id WHERE r.booking_id=p_booking_id;
  IF p_amount>greatest(0,least(v_manual-v_manual_linked,v_total-v_total_linked)) THEN
    RAISE EXCEPTION 'OVER_REFUND' USING ERRCODE='22023';
  END IF;
  BEGIN
    INSERT INTO public.payments(id,booking_id,amount,method,channel_id,status,reference,paid_at,created_by_id,updated_at)
      VALUES(v_id,p_booking_id,p_amount,v_method,p_channel_id,'REFUNDED',
        CASE WHEN v_refund_count=1 THEN 'คืนเงินการยกเลิก' ELSE 'คืนเงินครั้งที่ '||v_refund_count END,
        now(),v_actor_id,now());
  EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023';
  END;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES(v_actor_id,v_auth_id,'REFUND_CREATED','PAYMENT',v_id::text,
      jsonb_build_object('bookingId',p_booking_id,'amount',p_amount,'status','REFUNDED'));
  RETURN jsonb_build_object('id',v_id,'amount',p_amount);
END;
$fn$;
GRANT resident_booking_refund_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.refund_cancelled_booking(uuid,numeric,uuid,uuid) OWNER TO resident_booking_refund_executor;
REVOKE SET OPTION FOR resident_booking_refund_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_booking_refund_executor;
REVOKE ALL ON FUNCTION resident_ops.refund_cancelled_booking(uuid,numeric,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.refund_cancelled_booking(uuid,numeric,uuid,uuid) TO authenticated;

CREATE FUNCTION public.resident_refund_cancelled_booking(p_booking_id uuid,p_amount numeric,p_channel_id uuid,p_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $fn$
DECLARE v_uid uuid:=auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
    RAISE EXCEPTION 'Cancellation refund is not authorized' USING ERRCODE='42501';
  END IF;
  RETURN resident_ops.refund_cancelled_booking(p_booking_id,p_amount,p_channel_id,p_request_id);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_refund_cancelled_booking(uuid,numeric,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_refund_cancelled_booking(uuid,numeric,uuid,uuid) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
