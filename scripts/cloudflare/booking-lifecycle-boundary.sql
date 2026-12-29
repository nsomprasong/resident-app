-- Booking status transitions only. No booking creation, repricing, payment,
-- job closing, or deletion authority is granted to this function owner.
BEGIN;
CREATE ROLE resident_booking_lifecycle_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_booking_lifecycle_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_booking_lifecycle_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch)
  ON public.employees TO resident_booking_lifecycle_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_booking_lifecycle_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_booking_lifecycle_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_booking_lifecycle_executor;
CREATE POLICY resident_booking_lifecycle_actor_lookup ON public.employees FOR SELECT TO resident_booking_lifecycle_executor
  USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status), UPDATE (status,updated_at) ON public.bookings TO resident_booking_lifecycle_executor;
GRANT SELECT (id,booking_id,room_id) ON public.booking_rooms TO resident_booking_lifecycle_executor;
GRANT SELECT (booking_id,raft_id) ON public.booking_rafts TO resident_booking_lifecycle_executor;
GRANT SELECT (id), UPDATE (status,updated_at) ON public.rooms TO resident_booking_lifecycle_executor;
GRANT SELECT (booking_room_id), INSERT (id,booking_room_id,status,created_at,updated_at)
  ON public.room_inspections TO resident_booking_lifecycle_executor;
GRANT SELECT (booking_id,status), UPDATE (status,updated_at) ON public.orders TO resident_booking_lifecycle_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
  ON public.audit_logs TO resident_booking_lifecycle_executor;

CREATE FUNCTION resident_ops.change_booking_status(p_booking_id uuid,p_status text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid := nullif(v_claims->>'sub','')::uuid;
  v_epoch text := coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_previous public."BookingStatus";
  v_room_status public."RoomStatus";
  v_cancelled integer := 0;
  v_resource_key text;
BEGIN
  IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims->>'is_anonymous','false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Booking transition is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='booking.lifecycle';
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Booking transition is not authorized' USING ERRCODE='42501'; END IF;
  IF p_booking_id IS NULL OR p_status IS NULL OR p_status NOT IN ('CHECKED_IN','CHECKED_OUT','CANCELLED') THEN
    RAISE EXCEPTION 'Invalid booking transition' USING ERRCODE='22023';
  END IF;

  -- Match the existing resource/financial advisory-key namespace. Serialize
  -- lifecycle changes; all related writes and audit events commit together.
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
  SELECT status INTO v_previous FROM public.bookings WHERE id=p_booking_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Booking not found' USING ERRCODE='P0002'; END IF;
  IF NOT ((v_previous IN ('PENDING','CONFIRMED') AND p_status IN ('CHECKED_IN','CANCELLED'))
      OR (v_previous='CHECKED_IN' AND p_status='CHECKED_OUT')) THEN
    RAISE EXCEPTION 'Invalid booking transition' USING ERRCODE='22023';
  END IF;
  FOR v_resource_key IN
    SELECT key FROM (SELECT 'booking-room:'||room_id::text AS key FROM public.booking_rooms WHERE booking_id=p_booking_id
      UNION SELECT 'booking-raft:'||raft_id::text AS key FROM public.booking_rafts WHERE booking_id=p_booking_id) keys ORDER BY key
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(v_resource_key,0));
  END LOOP;

  -- Preserve existing lifecycle rules: room occupancy, housekeeping and
  -- kitchen cancellation behavior match the original route.
  v_room_status := CASE p_status WHEN 'CHECKED_IN' THEN 'OCCUPIED'::public."RoomStatus"
    WHEN 'CHECKED_OUT' THEN 'CLEANING'::public."RoomStatus" ELSE 'AVAILABLE'::public."RoomStatus" END;
  UPDATE public.rooms SET status=v_room_status,updated_at=now()
    WHERE id IN (SELECT room_id FROM public.booking_rooms WHERE booking_id=p_booking_id);
  IF p_status='CHECKED_OUT' THEN
    INSERT INTO public.room_inspections(id,booking_room_id,status,created_at,updated_at)
      SELECT gen_random_uuid(),br.id,'PENDING',now(),now() FROM public.booking_rooms br WHERE br.booking_id=p_booking_id
        AND NOT EXISTS (SELECT 1 FROM public.room_inspections ri WHERE ri.booking_room_id=br.id)
      ON CONFLICT (booking_room_id) DO NOTHING;
    UPDATE public.orders SET status='CANCELLED',updated_at=now()
      WHERE booking_id=p_booking_id AND status IN ('PENDING','PREPARING','READY');
    GET DIAGNOSTICS v_cancelled=ROW_COUNT;
  END IF;
  UPDATE public.bookings SET status=p_status::public."BookingStatus",updated_at=now() WHERE id=p_booking_id;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES(v_actor_id,v_auth_id,'BOOKING_STATUS_CHANGED','BOOKING',p_booking_id::text,
      jsonb_build_object('bookingId',p_booking_id,'previousStatus',v_previous,'status',p_status,'cancelledUnfinishedOrders',v_cancelled));
  RETURN jsonb_build_object('id',p_booking_id,'status',p_status,'cancelledUnfinishedOrders',v_cancelled);
END;
$fn$;
GRANT resident_booking_lifecycle_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.change_booking_status(uuid,text) OWNER TO resident_booking_lifecycle_executor;
REVOKE SET OPTION FOR resident_booking_lifecycle_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_booking_lifecycle_executor;
REVOKE ALL ON FUNCTION resident_ops.change_booking_status(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.change_booking_status(uuid,text) TO authenticated;

CREATE FUNCTION public.resident_change_booking_status(p_booking_id uuid,p_status text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $fn$
DECLARE v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
    RAISE EXCEPTION 'Booking transition is not authorized' USING ERRCODE='42501';
  END IF;
  RETURN resident_ops.change_booking_status(p_booking_id,p_status);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_change_booking_status(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_change_booking_status(uuid,text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
