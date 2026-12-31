-- Pending-order item edits only. Financial and kitchen locks are taken in the same order.
BEGIN;
CREATE ROLE resident_order_item_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE,CREATE ON SCHEMA resident_ops TO resident_order_item_executor;
GRANT USAGE ON SCHEMA public TO resident_order_item_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_order_item_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_order_item_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_order_item_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_order_item_executor;
CREATE POLICY resident_order_item_executor_actor ON public.employees FOR SELECT TO resident_order_item_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at,tour_group_id) ON public.bookings TO resident_order_item_executor;
GRANT SELECT (id,booking_id,status),UPDATE (status,updated_at) ON public.orders TO resident_order_item_executor;
GRANT SELECT (id,order_id,product_id,custom_name,quantity,unit_price,is_extra), UPDATE (quantity,is_extra), DELETE ON public.order_items TO resident_order_item_executor;
GRANT SELECT (id,name) ON public.products TO resident_order_item_executor;
GRANT SELECT (booking_id,amount) ON public.charges TO resident_order_item_executor;
GRANT SELECT (id,booking_id,amount,status) ON public.payments TO resident_order_item_executor;
GRANT SELECT (payment_id,booking_id,amount) ON public.payment_refunds TO resident_order_item_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_order_item_executor;

CREATE FUNCTION resident_ops.update_pending_order_item(p_item_id uuid,p_quantity integer,p_is_extra boolean)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_order_id uuid; v_booking_id uuid; v_booking record; v_item record;
 v_quantity int; v_extra boolean; v_result jsonb; v_delta numeric;
 v_food numeric; v_charges numeric; v_paid numeric; v_pending numeric; v_refunds numeric;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id
 JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
 AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='order.write';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_item_id IS NULL OR (p_quantity IS NULL AND p_is_extra IS NULL) OR p_quantity<0 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 SELECT oi.order_id,o.booking_id INTO v_order_id,v_booking_id FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id WHERE oi.id=p_item_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_booking_id IS NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||v_booking_id::text,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('kitchen-order:'||v_order_id::text,0));
 SELECT oi.order_id,o.booking_id,o.status,oi.quantity,oi.unit_price,oi.is_extra,coalesce(oi.custom_name,p.name,'เมนูพิเศษ') AS product_name
 INTO v_item FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id LEFT JOIN public.products p ON p.id=oi.product_id WHERE oi.id=p_item_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_item.order_id<>v_order_id OR v_item.booking_id IS DISTINCT FROM v_booking_id THEN RAISE EXCEPTION 'ORDER_CHANGED' USING ERRCODE='22023'; END IF;
 SELECT status,closed_at,tour_group_id INTO v_booking FROM public.bookings WHERE id=v_booking_id;
 IF NOT FOUND OR v_booking.status IN ('CANCELLED','CHECKED_OUT') OR v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 IF v_item.status<>'PENDING' THEN RAISE EXCEPTION 'ORDER_LOCKED' USING ERRCODE='22023'; END IF;
 v_quantity:=coalesce(p_quantity,v_item.quantity);
 v_extra:=CASE WHEN v_quantity=0 OR p_is_extra IS NULL THEN v_item.is_extra WHEN v_booking.tour_group_id IS NULL THEN true ELSE p_is_extra END;
 v_result:=jsonb_build_object('id',p_item_id,'deleted',v_quantity=0,'quantity',v_quantity,'isExtra',v_extra,'orderId',v_order_id,'productName',v_item.product_name);
 IF v_quantity=v_item.quantity AND v_extra=v_item.is_extra AND v_quantity>0 THEN RETURN v_result; END IF;
 v_delta:=v_item.unit_price*(CASE WHEN v_extra THEN v_quantity ELSE 0 END-CASE WHEN v_item.is_extra THEN v_item.quantity ELSE 0 END);
 -- Check the same ledger and outstanding QR reservations as group pricing.
 IF v_delta<0 THEN
  SELECT coalesce(sum(amount),0) INTO v_charges FROM public.charges WHERE booking_id=v_booking_id;
  SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id WHERE o.booking_id=v_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
  WITH ledger AS (SELECT p.amount,p.status,EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id AND r.booking_id=v_booking_id) AS linked FROM public.payments p WHERE p.booking_id=v_booking_id)
   SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
   coalesce(sum(amount) FILTER(WHERE status IN ('AWAITING_PAYMENT','PENDING_VERIFICATION')),0) INTO v_paid,v_pending FROM ledger;
  SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=v_booking_id;
  IF v_pending>0 AND v_pending>greatest(0,v_charges+v_food+v_delta-v_paid+v_refunds) THEN RAISE EXCEPTION 'PAYMENT_RESERVED' USING ERRCODE='22023'; END IF;
 END IF;
 IF v_quantity=0 THEN
  DELETE FROM public.order_items WHERE id=p_item_id AND order_id=v_order_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_CHANGED' USING ERRCODE='22023'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.order_items WHERE order_id=v_order_id) THEN
   UPDATE public.orders SET status='CANCELLED',updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_order_id AND status='PENDING' AND booking_id=v_booking_id;
   IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_CHANGED' USING ERRCODE='22023'; END IF;
  END IF;
 ELSE
  UPDATE public.order_items SET quantity=v_quantity,is_extra=v_extra WHERE id=p_item_id AND order_id=v_order_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_CHANGED' USING ERRCODE='22023'; END IF;
 END IF;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor,v_auth_id,CASE WHEN v_quantity=0 THEN 'ORDER_ITEM_REMOVED' ELSE 'ORDER_ITEM_UPDATED' END,'ORDER_ITEM',p_item_id::text,v_result-'id');
 RETURN v_result;
END;
$fn$;
GRANT resident_order_item_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.update_pending_order_item(uuid,integer,boolean) OWNER TO resident_order_item_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_order_item_executor;
REVOKE ALL ON FUNCTION resident_ops.update_pending_order_item(uuid,integer,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.update_pending_order_item(uuid,integer,boolean) TO authenticated;
CREATE FUNCTION public.resident_update_pending_order_item(p_item_id uuid,p_quantity integer,p_is_extra boolean)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.update_pending_order_item(p_item_id,p_quantity,p_is_extra);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_update_pending_order_item(uuid,integer,boolean) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_update_pending_order_item(uuid,integer,boolean) TO authenticated;
REVOKE resident_order_item_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
