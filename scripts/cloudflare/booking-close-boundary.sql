-- Job closing only. No payment writes or booking status changes.
BEGIN;
CREATE ROLE resident_booking_close_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_booking_close_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_booking_close_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch)
  ON public.employees TO resident_booking_close_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_booking_close_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_booking_close_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_booking_close_executor;
CREATE POLICY resident_booking_close_actor_lookup ON public.employees FOR SELECT TO resident_booking_close_executor
  USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at), UPDATE (closed_at,updated_at) ON public.bookings TO resident_booking_close_executor;
GRANT SELECT (booking_id,amount,status) ON public.payments TO resident_booking_close_executor;
GRANT SELECT (id,booking_id) ON public.booking_rooms TO resident_booking_close_executor;
GRANT SELECT (booking_room_id,status) ON public.room_inspections TO resident_booking_close_executor;
GRANT SELECT (booking_id,amount) ON public.charges TO resident_booking_close_executor;
GRANT SELECT (booking_id,amount) ON public.payment_refunds TO resident_booking_close_executor;
GRANT SELECT (id,booking_id,status), UPDATE (status,updated_at) ON public.orders TO resident_booking_close_executor;
GRANT SELECT (order_id,unit_price,quantity,is_extra) ON public.order_items TO resident_booking_close_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
  ON public.audit_logs TO resident_booking_close_executor;

CREATE FUNCTION resident_ops.close_booking_job(p_booking_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid := nullif(v_claims->>'sub','')::uuid;
  v_epoch text := coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_status public."BookingStatus";
  v_closed timestamp(3);
  v_charges numeric;
  v_food numeric;
  v_paid numeric;
  v_refunds numeric;
  v_submitted integer;
  v_cancelled integer:=0;
BEGIN
  IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims->>'is_anonymous','false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Booking closing is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='booking.lifecycle';
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Booking closing is not authorized' USING ERRCODE='42501'; END IF;
  IF p_booking_id IS NULL THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
  SELECT status,closed_at INTO v_status,v_closed FROM public.bookings WHERE id=p_booking_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_status<>'CHECKED_OUT' THEN RAISE EXCEPTION 'NOT_CHECKED_OUT' USING ERRCODE='22023'; END IF;
  IF v_closed IS NOT NULL THEN
    RETURN jsonb_build_object('id',p_booking_id,'closedAt',v_closed AT TIME ZONE 'UTC','jobClosed',true,'cancelledUnfinishedOrders',0);
  END IF;

  SELECT coalesce(sum(amount),0) INTO v_charges FROM public.charges WHERE booking_id=p_booking_id;
  SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
    WHERE o.booking_id=p_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
  SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED')),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED'),0),
    count(*) FILTER(WHERE status='PENDING_VERIFICATION')
    INTO v_paid,v_submitted FROM public.payments WHERE booking_id=p_booking_id;
  SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
  IF v_charges+v_food>v_paid-v_refunds THEN RAISE EXCEPTION 'PAYMENT_OUTSTANDING' USING ERRCODE='22023'; END IF;
  IF v_submitted>0 THEN RAISE EXCEPTION 'PAYMENT_PENDING' USING ERRCODE='22023'; END IF;
  IF EXISTS(SELECT 1 FROM public.booking_rooms br LEFT JOIN public.room_inspections ri ON ri.booking_room_id=br.id
    WHERE br.booking_id=p_booking_id AND ri.status IS DISTINCT FROM 'COMPLETED'::public."InspectionStatus") THEN
    RAISE EXCEPTION 'INSPECTION_PENDING' USING ERRCODE='22023';
  END IF;
  UPDATE public.orders SET status='CANCELLED',updated_at=now()
    WHERE booking_id=p_booking_id AND status IN ('PENDING','PREPARING','READY');
  GET DIAGNOSTICS v_cancelled=ROW_COUNT;
  v_closed:=now() AT TIME ZONE 'UTC';
  UPDATE public.bookings SET closed_at=v_closed,updated_at=now() WHERE id=p_booking_id;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES(v_actor_id,v_auth_id,'BOOKING_JOB_CLOSED','BOOKING',p_booking_id::text,
      jsonb_build_object('bookingId',p_booking_id,'closedAt',v_closed AT TIME ZONE 'UTC','cancelledUnfinishedOrders',v_cancelled));
  RETURN jsonb_build_object('id',p_booking_id,'closedAt',v_closed AT TIME ZONE 'UTC','jobClosed',true,'cancelledUnfinishedOrders',v_cancelled);
END;
$fn$;
GRANT resident_booking_close_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.close_booking_job(uuid) OWNER TO resident_booking_close_executor;
REVOKE SET OPTION FOR resident_booking_close_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_booking_close_executor;
REVOKE ALL ON FUNCTION resident_ops.close_booking_job(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.close_booking_job(uuid) TO authenticated;

CREATE FUNCTION public.resident_close_booking_job(p_booking_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $fn$
DECLARE v_uid uuid:=auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
    RAISE EXCEPTION 'Booking closing is not authorized' USING ERRCODE='42501';
  END IF;
  RETURN resident_ops.close_booking_job(p_booking_id);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_close_booking_job(uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_close_booking_job(uuid) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
