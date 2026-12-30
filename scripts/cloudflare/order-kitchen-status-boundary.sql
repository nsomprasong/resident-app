-- Kitchen status transitions share booking financial lock with pricing/ledger.
BEGIN;
CREATE ROLE resident_order_kitchen_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_order_kitchen_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_order_kitchen_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_order_kitchen_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_order_kitchen_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_order_kitchen_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_order_kitchen_executor;
CREATE POLICY resident_order_kitchen_executor_actor ON public.employees FOR SELECT TO resident_order_kitchen_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,number,status,booking_id),UPDATE (status,updated_at) ON public.orders TO resident_order_kitchen_executor;
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_order_kitchen_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_order_kitchen_executor;

CREATE FUNCTION resident_ops.change_order_kitchen_status(p_order_id uuid,p_status text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_booking_id uuid; v_booking record; v_order record; v_next public."OrderStatus";
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Kitchen operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id
 JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
 AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='order.kitchen';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Kitchen operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_order_id IS NULL OR p_status IS NULL OR p_status NOT IN ('PENDING','PREPARING','READY','DELIVERED','CANCELLED') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_next:=p_status::public."OrderStatus";
 SELECT booking_id INTO v_booking_id FROM public.orders WHERE id=p_order_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_booking_id IS NOT NULL THEN
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||v_booking_id::text,0));
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('kitchen-order:'||p_order_id::text,0));
 SELECT id,number,status,booking_id INTO v_order FROM public.orders WHERE id=p_order_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_order.booking_id IS DISTINCT FROM v_booking_id THEN RAISE EXCEPTION 'ORDER_CHANGED' USING ERRCODE='22023'; END IF;
 -- A successful request can be retried without further audit or mutation.
 IF v_order.status=v_next THEN RETURN jsonb_build_object('id',v_order.id,'number',v_order.number,'status',v_order.status); END IF;
 IF NOT ((v_order.status='PENDING' AND v_next IN ('PREPARING','CANCELLED'))
 OR (v_order.status='PREPARING' AND v_next IN ('READY','CANCELLED'))
 OR (v_order.status='READY' AND v_next IN ('DELIVERED','CANCELLED')))
 THEN RAISE EXCEPTION 'INVALID_TRANSITION' USING ERRCODE='22023'; END IF;
 IF v_booking_id IS NOT NULL AND v_next<>'CANCELLED' THEN
  SELECT status,closed_at INTO v_booking FROM public.bookings WHERE id=v_booking_id;
  IF NOT FOUND OR v_booking.status='CANCELLED' OR v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 END IF;
 UPDATE public.orders SET status=v_next,updated_at=now() AT TIME ZONE 'UTC' WHERE id=p_order_id AND status=v_order.status AND booking_id IS NOT DISTINCT FROM v_booking_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_CHANGED' USING ERRCODE='22023'; END IF;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor,v_auth_id,'ORDER_STATUS_UPDATED','ORDER',p_order_id::text,jsonb_build_object('number',v_order.number,'previousStatus',v_order.status,'status',v_next));
 RETURN jsonb_build_object('id',p_order_id,'number',v_order.number,'status',v_next);
END;
$fn$;
GRANT resident_order_kitchen_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.change_order_kitchen_status(uuid,text) OWNER TO resident_order_kitchen_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_order_kitchen_executor;
REVOKE ALL ON FUNCTION resident_ops.change_order_kitchen_status(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.change_order_kitchen_status(uuid,text) TO authenticated;
CREATE FUNCTION public.resident_change_order_kitchen_status(p_order_id uuid,p_status text)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Kitchen operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.change_order_kitchen_status(p_order_id,p_status);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_change_order_kitchen_status(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_change_order_kitchen_status(uuid,text) TO authenticated;
REVOKE resident_order_kitchen_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
