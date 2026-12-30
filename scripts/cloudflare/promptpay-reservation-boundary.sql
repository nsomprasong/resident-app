-- Coordinate manual collection with open QR reservations; existing function owner and grants unchanged.
BEGIN;
DO $guard$ BEGIN
 IF NOT pg_has_role(current_user,'resident_payment_collect_executor','USAGE')
 OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid='resident_ops.collect_booking_payment(uuid,numeric,text,uuid,text,uuid)'::regprocedure
 AND md5(prosrc)='ee83651bd634be831dcbf04f8385638b' AND pg_get_userbyid(proowner)='resident_payment_collect_executor' AND prosecdef)
 THEN RAISE EXCEPTION 'Unexpected existing collect boundary; do not grant new authority'; END IF;
END $guard$;
CREATE OR REPLACE FUNCTION resident_ops.collect_booking_payment(p_booking_id uuid,p_amount numeric,p_method text,p_channel_id uuid,p_reference text,p_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid := nullif(v_claims->>'sub','')::uuid;
  v_epoch text := coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_status public."BookingStatus";
  v_closed timestamp;
  v_method public."PaymentMethod";
  v_reference text:=nullif(btrim(p_reference),'');
  v_payment_id uuid:=coalesce(p_request_id,gen_random_uuid());
  v_existing record;
  v_charge_total numeric;
  v_all_food numeric;
  v_delivered_food numeric;
  v_paid numeric;
  v_submitted numeric;
  v_refunds numeric;
  v_installment integer;
  v_outstanding numeric;
  v_cancelled integer:=0;
BEGIN
  IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims->>'is_anonymous','false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Payment collection is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='payment.collect';
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Payment collection is not authorized' USING ERRCODE='42501'; END IF;
  IF p_booking_id IS NULL OR p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity')
    OR p_amount<=0 OR p_amount>99999999.99 OR p_amount<>round(p_amount,2) THEN
    RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE='22023';
  END IF;
  IF p_method IS NULL OR p_method NOT IN ('CASH','TRANSFER','PROMPTPAY','PROMPTPAY_QR','CARD','ROOM_CHARGE') THEN
    RAISE EXCEPTION 'INVALID_METHOD' USING ERRCODE='22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));

  -- The new dialog supplies its own random UUID per payment attempt. Use the
  -- existing primary key, not a new mutable ledger or a caller-defined amount.
  -- A retry may return only the same operator's same booking/payment.
  IF p_request_id IS NOT NULL THEN
    SELECT id,booking_id,amount,method,status,reference,channel_id,created_by_id INTO v_existing
      FROM public.payments WHERE id=p_request_id;
    IF FOUND THEN
      IF v_existing.booking_id IS DISTINCT FROM p_booking_id OR v_existing.created_by_id IS DISTINCT FROM v_actor_id
        OR v_existing.amount IS DISTINCT FROM p_amount OR v_existing.status<>'PAID'
        OR v_existing.channel_id IS DISTINCT FROM p_channel_id
        OR (p_channel_id IS NULL AND v_existing.method::text IS DISTINCT FROM p_method)
        OR (v_reference IS NOT NULL AND v_existing.reference IS DISTINCT FROM v_reference) THEN
        RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023';
      END IF;
      RETURN jsonb_build_object('id',v_existing.id,'amount',v_existing.amount,'method',v_existing.method,
        'status',v_existing.status,'reference',v_existing.reference,'cancelledUnfinishedOrders',0);
    END IF;
  END IF;
  SELECT status,closed_at INTO v_status,v_closed FROM public.bookings WHERE id=p_booking_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_status='CANCELLED' THEN RAISE EXCEPTION 'CANCELLED' USING ERRCODE='22023'; END IF;
  IF v_closed IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
  v_method:=p_method::public."PaymentMethod";
  IF p_channel_id IS NOT NULL THEN
    SELECT method INTO v_method FROM public.payment_channels WHERE id=p_channel_id AND is_active;
    IF NOT FOUND THEN RAISE EXCEPTION 'CHANNEL_NOT_FOUND' USING ERRCODE='22023'; END IF;
  END IF;

  SELECT coalesce(sum(amount),0) INTO v_charge_total FROM public.charges WHERE booking_id=p_booking_id;
  SELECT coalesce(sum(oi.unit_price*oi.quantity),0),
    coalesce(sum(oi.unit_price*oi.quantity) FILTER(WHERE o.status='DELIVERED'),0)
    INTO v_all_food,v_delivered_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
    WHERE o.booking_id=p_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
  WITH ledger AS (
    SELECT p.amount,p.status,EXISTS(
      SELECT 1 FROM public.payment_refunds r
      WHERE r.payment_id=p.id AND r.booking_id=p_booking_id
    ) AS linked
    FROM public.payments p WHERE p.booking_id=p_booking_id
  )
  SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
    coalesce(sum(amount) FILTER(WHERE status IN ('AWAITING_PAYMENT','PENDING_VERIFICATION')),0),
    count(*) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked))+1
    INTO v_paid,v_submitted,v_installment FROM ledger;
  SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
  v_paid:=v_paid-v_refunds;
  v_outstanding:=greatest(0,v_charge_total+v_all_food-v_paid);
  IF v_outstanding<=0 THEN RAISE EXCEPTION 'ALREADY_PAID' USING ERRCODE='22023'; END IF;
  IF p_amount>v_outstanding THEN RAISE EXCEPTION 'OVERPAY' USING ERRCODE='22023'; END IF;
  -- Existing QR requests reserve their amount even before a slip is submitted.
  -- Cancel an unused QR explicitly before manually recording that same amount.
  IF v_submitted>0 AND p_amount>greatest(0,v_outstanding-v_submitted) THEN
    RAISE EXCEPTION 'PAYMENT_PENDING' USING ERRCODE='22023';
  END IF;
  v_reference:=coalesce(v_reference,CASE WHEN v_installment=1 THEN 'เงินมัดจำ' ELSE 'ชำระเงินครั้งที่ '||v_installment END);
  BEGIN
    INSERT INTO public.payments(id,booking_id,amount,method,channel_id,status,reference,paid_at,created_by_id,updated_at)
      VALUES(v_payment_id,p_booking_id,p_amount,v_method,p_channel_id,'PAID',v_reference,now(),v_actor_id,now());
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023';
  END;
  IF v_status='CHECKED_OUT' AND v_charge_total+v_delivered_food<=v_paid+p_amount THEN
    UPDATE public.orders SET status='CANCELLED',updated_at=now()
      WHERE booking_id=p_booking_id AND status IN ('PENDING','PREPARING','READY');
    GET DIAGNOSTICS v_cancelled=ROW_COUNT;
  END IF;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES(v_actor_id,v_auth_id,'PAYMENT_COLLECTED','PAYMENT',v_payment_id::text,
      jsonb_build_object('bookingId',p_booking_id,'amount',p_amount,'method',v_method,'status','PAID','cancelledUnfinishedOrders',v_cancelled));
  RETURN jsonb_build_object('id',v_payment_id,'amount',p_amount,'method',v_method,'status','PAID',
    'reference',v_reference,'cancelledUnfinishedOrders',v_cancelled);
END;
$fn$;

-- Boolean eligibility only. No raw account identifiers, evidence, or row modifications.
CREATE ROLE resident_promptpay_reprint_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_promptpay_reprint_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_promptpay_reprint_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_promptpay_reprint_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_promptpay_reprint_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_promptpay_reprint_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_promptpay_reprint_executor;
CREATE POLICY resident_promptpay_reprint_executor_actor ON public.employees FOR SELECT TO resident_promptpay_reprint_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_promptpay_reprint_executor;
GRANT SELECT (id,booking_id,method,status,amount,paid_at,submitted_at,verified_at,verified_by_id,cancelled_at,promptpay_account_id) ON public.payments TO resident_promptpay_reprint_executor;
GRANT SELECT (booking_id,amount) ON public.charges TO resident_promptpay_reprint_executor;
GRANT SELECT (payment_id,booking_id,amount) ON public.payment_refunds TO resident_promptpay_reprint_executor;
GRANT SELECT (id,booking_id,status) ON public.orders TO resident_promptpay_reprint_executor;
GRANT SELECT (order_id,unit_price,quantity,is_extra) ON public.order_items TO resident_promptpay_reprint_executor;

CREATE FUNCTION resident_ops.check_promptpay_qr(p_booking_id uuid,p_payment_ids uuid[])
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_booking record;
 v_paid numeric; v_reserved numeric; v_refunds numeric; v_charges numeric; v_food numeric;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'QR access not authorized' USING ERRCODE='42501'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id
 JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
 AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code IN ('payment.view','payment.create','payment.receipt.print','payment.read','payment.collect'))
 THEN RAISE EXCEPTION 'QR access not authorized' USING ERRCODE='42501'; END IF;
 IF p_booking_id IS NULL OR coalesce(cardinality(p_payment_ids),0) NOT BETWEEN 1 AND 20 OR
 (SELECT count(DISTINCT id) FROM unnest(p_payment_ids) AS ids(id))<>cardinality(p_payment_ids)
 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
 SELECT status,closed_at INTO v_booking FROM public.bookings WHERE id=p_booking_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_booking.status='CANCELLED' THEN RAISE EXCEPTION 'CANCELLED' USING ERRCODE='22023'; END IF;
 IF v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 IF (SELECT count(*) FROM public.payments WHERE id=ANY(p_payment_ids) AND booking_id=p_booking_id AND method='PROMPTPAY_QR')<>cardinality(p_payment_ids)
 THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF EXISTS(SELECT 1 FROM public.payments p WHERE p.id=ANY(p_payment_ids) AND
 (p.status<>'AWAITING_PAYMENT' OR p.amount<=0 OR p.promptpay_account_id IS NULL OR p.paid_at IS NOT NULL
 OR p.submitted_at IS NOT NULL OR p.verified_at IS NOT NULL OR p.verified_by_id IS NOT NULL OR p.cancelled_at IS NOT NULL
 OR EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id)))
 THEN RAISE EXCEPTION 'INVALID_STATUS_TRANSITION' USING ERRCODE='22023'; END IF;
 SELECT coalesce(sum(amount),0) INTO v_charges FROM public.charges WHERE booking_id=p_booking_id;
 SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
 WHERE o.booking_id=p_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
 WITH ledger AS (
  SELECT p.amount,p.status,EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id AND r.booking_id=p_booking_id) AS linked
  FROM public.payments p WHERE p.booking_id=p_booking_id
 ) SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
 -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
 coalesce(sum(amount) FILTER(WHERE status IN ('AWAITING_PAYMENT','PENDING_VERIFICATION')),0) INTO v_paid,v_reserved FROM ledger;
 SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
 IF v_reserved>greatest(0,v_charges+v_food-v_paid+v_refunds) THEN RAISE EXCEPTION 'PAYMENT_RESERVED' USING ERRCODE='22023'; END IF;
 RETURN true;
END;
$fn$;
GRANT resident_promptpay_reprint_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.check_promptpay_qr(uuid,uuid[]) OWNER TO resident_promptpay_reprint_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_promptpay_reprint_executor;
REVOKE ALL ON FUNCTION resident_ops.check_promptpay_qr(uuid,uuid[]) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.check_promptpay_qr(uuid,uuid[]) TO authenticated;
CREATE FUNCTION public.resident_check_promptpay_qr(p_booking_id uuid,p_payment_ids uuid[])
RETURNS boolean LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'QR access not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.check_promptpay_qr(p_booking_id,p_payment_ids);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_check_promptpay_qr(uuid,uuid[]) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_check_promptpay_qr(uuid,uuid[]) TO authenticated;
REVOKE resident_promptpay_reprint_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
