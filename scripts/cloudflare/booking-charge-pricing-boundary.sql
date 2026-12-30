-- Manual charges and group billing flags, using separate least-privilege executors.
BEGIN;
CREATE ROLE resident_booking_charge_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
CREATE ROLE resident_booking_pricing_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_booking_charge_executor,resident_booking_pricing_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_booking_charge_executor,resident_booking_pricing_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_booking_charge_executor,resident_booking_pricing_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_booking_charge_executor,resident_booking_pricing_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_booking_charge_executor,resident_booking_pricing_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_booking_charge_executor,resident_booking_pricing_executor;
CREATE POLICY resident_booking_charge_executor_actor ON public.employees FOR SELECT TO resident_booking_charge_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
CREATE POLICY resident_booking_pricing_executor_actor ON public.employees FOR SELECT TO resident_booking_pricing_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_booking_charge_executor,resident_booking_pricing_executor;
GRANT SELECT (id,booking_id,type,description,amount,source_type,source_id), INSERT (id,booking_id,type,description,amount,source_type,source_id) ON public.charges TO resident_booking_charge_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_booking_charge_executor,resident_booking_pricing_executor;
GRANT SELECT (tour_group_id,check_in,check_out) ON public.bookings TO resident_booking_pricing_executor;
GRANT SELECT (id,booking_id,room_id,rate,is_extra), UPDATE (is_extra) ON public.booking_rooms TO resident_booking_pricing_executor;
GRANT SELECT (id,booking_id,raft_id,rate,is_extra), UPDATE (is_extra) ON public.booking_rafts TO resident_booking_pricing_executor;
GRANT SELECT (id,number) ON public.rooms TO resident_booking_pricing_executor;
GRANT SELECT (id,name) ON public.rafts TO resident_booking_pricing_executor;
GRANT SELECT (id,booking_id,status) ON public.orders TO resident_booking_pricing_executor;
GRANT SELECT (id,order_id,quantity,unit_price,is_extra), UPDATE (is_extra) ON public.order_items TO resident_booking_pricing_executor;
GRANT SELECT (booking_id,amount), INSERT (id,booking_id,type,description,amount) ON public.charges TO resident_booking_pricing_executor;
GRANT SELECT (id,booking_id,amount,status) ON public.payments TO resident_booking_pricing_executor;
GRANT SELECT (payment_id,booking_id,amount) ON public.payment_refunds TO resident_booking_pricing_executor;

CREATE FUNCTION resident_ops.add_booking_charges(p_booking_id uuid,p_charges jsonb,p_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_booking record; v_item jsonb; v_amount numeric; v_description text; v_type public."ChargeType";
 v_total numeric:=0; v_count integer; v_existing integer; v_index integer:=0; v_key text; v_prefix text;
 v_request_id uuid:=coalesce(p_request_id,gen_random_uuid());
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Charge operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id
 JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
 AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='booking.write';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Charge operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_booking_id IS NULL OR jsonb_typeof(p_charges) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_count:=jsonb_array_length(p_charges);
 IF v_count NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_charges) LOOP
  IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' OR jsonb_typeof(v_item->'description') IS DISTINCT FROM 'string'
   OR nullif(btrim(v_item->>'description'),'') IS NULL OR length(btrim(v_item->>'description'))>1000
   OR jsonb_typeof(v_item->'amount') IS DISTINCT FROM 'number' OR coalesce(v_item->>'type','') NOT IN ('ROOM','RAFT','FOOD','MINIBAR','DAMAGE','CLEANING','OTHER','SUPERMARKET')
   THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  v_amount:=(v_item->>'amount')::numeric;
  IF v_amount<=0 OR v_amount>99999999.99 OR v_amount<>round(v_amount,2) THEN RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE='22023'; END IF;
  v_total:=v_total+v_amount;
 END LOOP;
 -- Request lock precedes booking lock, spanning a reused UUID across bookings.
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-charge-request:'||v_request_id::text,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
 v_prefix:=v_request_id::text||':';
 SELECT count(*) INTO v_existing FROM public.charges WHERE source_type='BOOKING_MANUAL_CHARGE_REQUEST' AND source_id LIKE v_prefix||'%';
 IF v_existing>0 THEN
  IF v_existing<>v_count THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END IF;
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_charges) LOOP
   v_index:=v_index+1; v_key:=v_prefix||v_actor::text||':'||v_index;
   IF NOT EXISTS(SELECT 1 FROM public.charges WHERE source_type='BOOKING_MANUAL_CHARGE_REQUEST' AND source_id=v_key AND booking_id=p_booking_id
       AND description=btrim(v_item->>'description') AND amount=(v_item->>'amount')::numeric AND type::text=v_item->>'type')
    THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END IF;
  END LOOP;
  RETURN jsonb_build_object('success',true,'created',v_count);
 END IF;
 SELECT status,closed_at INTO v_booking FROM public.bookings WHERE id=p_booking_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_booking.status='CANCELLED' OR v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_charges) LOOP
  v_index:=v_index+1; v_key:=v_prefix||v_actor::text||':'||v_index;
  v_description:=btrim(v_item->>'description'); v_amount:=(v_item->>'amount')::numeric; v_type:=(v_item->>'type')::public."ChargeType";
  INSERT INTO public.charges(id,booking_id,type,description,amount,source_type,source_id)
  VALUES(gen_random_uuid(),p_booking_id,v_type,v_description,v_amount,'BOOKING_MANUAL_CHARGE_REQUEST',v_key);
 END LOOP;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor,v_auth_id,'BOOKING_CHARGES_ADDED','BOOKING',p_booking_id::text,jsonb_build_object('chargeCount',v_count,'total',v_total,'requestId',v_request_id));
 RETURN jsonb_build_object('success',true,'created',v_count);
END;
$fn$;

CREATE FUNCTION resident_ops.update_booking_pricing(p_booking_id uuid,p_rooms jsonb,p_rafts jsonb,p_items jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_resource boolean; v_order boolean; v_booking record; v_row record;
 v_set jsonb; v_item jsonb; v_id uuid; v_extra boolean; v_amount numeric; v_nights integer;
 v_room_updates jsonb:='[]'; v_raft_updates jsonb:='[]'; v_item_updates jsonb:='[]';
 v_charge_count integer:=0; v_food_changes integer:=0;
 v_delta numeric:=0; v_charges numeric; v_food numeric; v_paid numeric; v_pending numeric; v_refunds numeric;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Pricing operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id,EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id WHERE rp.role_id=r.id AND p.code='resource.manage'),
 EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.permissions p ON p.id=rp.permission_id WHERE rp.role_id=r.id AND p.code='order.write')
 INTO v_actor,v_resource,v_order FROM public.employees e JOIN public.roles r ON r.id=e.role_id
 WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password AND e.session_epoch=v_epoch::bigint AND r.is_active;
 IF v_actor IS NULL OR NOT (v_resource OR v_order) THEN RAISE EXCEPTION 'Pricing operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_booking_id IS NULL THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 FOREACH v_set IN ARRAY ARRAY[p_rooms,p_rafts,p_items] LOOP
  IF jsonb_typeof(v_set) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  IF jsonb_array_length(v_set)>200 OR (SELECT count(DISTINCT lower(x->>'id')) FROM jsonb_array_elements(v_set) x)<>jsonb_array_length(v_set)
   THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_set) LOOP
   IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' OR coalesce(v_item->>'id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
   OR jsonb_typeof(v_item->'isExtra') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  END LOOP;
 END LOOP;
 IF jsonb_array_length(p_rooms)+jsonb_array_length(p_rafts)+jsonb_array_length(p_items)=0 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF (jsonb_array_length(p_rooms)+jsonb_array_length(p_rafts)>0 AND NOT v_resource) OR (jsonb_array_length(p_items)>0 AND NOT v_order)
 THEN RAISE EXCEPTION 'Pricing operation not authorized' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
 SELECT status,closed_at,tour_group_id,check_in,check_out INTO v_booking FROM public.bookings WHERE id=p_booking_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 IF v_booking.status IN ('CHECKED_OUT','CANCELLED') OR v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 IF v_booking.tour_group_id IS NULL THEN RAISE EXCEPTION 'NOT_GROUP' USING ERRCODE='22023'; END IF;
 v_nights:=greatest(1,ceil(extract(epoch FROM v_booking.check_out::timestamp-v_booking.check_in::timestamp)/86400)::integer);
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_rooms) LOOP
  v_id:=(v_item->>'id')::uuid; v_extra:=(v_item->>'isExtra')::boolean;
  SELECT br.id,br.rate,br.is_extra,r.number INTO v_row FROM public.booking_rooms br JOIN public.rooms r ON r.id=br.room_id
   WHERE br.booking_id=p_booking_id AND br.room_id=v_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ROOM_NOT_IN_BOOKING' USING ERRCODE='22023'; END IF;
  IF v_row.is_extra=v_extra THEN CONTINUE; END IF;
  v_amount:=v_row.rate*v_nights*CASE WHEN v_extra THEN 1 ELSE -1 END;
  UPDATE public.booking_rooms SET is_extra=v_extra WHERE id=v_row.id;
  INSERT INTO public.charges(id,booking_id,type,description,amount)
   VALUES(gen_random_uuid(),p_booking_id,'ROOM',CASE WHEN v_extra THEN 'คิดเพิ่มห้อง '||v_row.number||' · '||v_nights||' คืน'
      ELSE 'ย้ายห้อง '||v_row.number||' เข้าแพ็กเกจเหมา' END,v_amount);
  v_delta:=v_delta+v_amount; v_charge_count:=v_charge_count+1;
  v_room_updates:=v_room_updates||jsonb_build_array(jsonb_build_object('id',v_id,'isExtra',v_extra));
 END LOOP;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_rafts) LOOP
  v_id:=(v_item->>'id')::uuid; v_extra:=(v_item->>'isExtra')::boolean;
  SELECT br.id,br.rate,br.is_extra,r.name INTO v_row FROM public.booking_rafts br JOIN public.rafts r ON r.id=br.raft_id
   WHERE br.booking_id=p_booking_id AND br.raft_id=v_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'RAFT_NOT_IN_BOOKING' USING ERRCODE='22023'; END IF;
  IF v_row.is_extra=v_extra THEN CONTINUE; END IF;
  v_amount:=v_row.rate*v_nights*CASE WHEN v_extra THEN 1 ELSE -1 END;
  UPDATE public.booking_rafts SET is_extra=v_extra WHERE id=v_row.id;
  INSERT INTO public.charges(id,booking_id,type,description,amount)
   VALUES(gen_random_uuid(),p_booking_id,'RAFT',CASE WHEN v_extra THEN 'คิดเพิ่มแพ '||v_row.name||' · '||v_nights||' คืน'
      ELSE 'ย้ายแพ '||v_row.name||' เข้าแพ็กเกจเหมา' END,v_amount);
  v_delta:=v_delta+v_amount; v_charge_count:=v_charge_count+1;
  v_raft_updates:=v_raft_updates||jsonb_build_array(jsonb_build_object('id',v_id,'isExtra',v_extra));
 END LOOP;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
  v_id:=(v_item->>'id')::uuid; v_extra:=(v_item->>'isExtra')::boolean;
  SELECT oi.id,oi.is_extra,oi.unit_price,oi.quantity,o.status INTO v_row FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
   WHERE oi.id=v_id AND o.booking_id=p_booking_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_ITEM_NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_row.status<>'PENDING' THEN RAISE EXCEPTION 'ORDER_LOCKED' USING ERRCODE='22023'; END IF;
  IF v_row.is_extra IS DISTINCT FROM v_extra THEN
   UPDATE public.order_items oi SET is_extra=v_extra FROM public.orders o WHERE oi.id=v_id AND o.id=oi.order_id AND o.booking_id=p_booking_id AND o.status='PENDING';
   IF NOT FOUND THEN RAISE EXCEPTION 'ORDER_LOCKED' USING ERRCODE='22023'; END IF;
   v_delta:=v_delta+v_row.unit_price*v_row.quantity*CASE WHEN v_extra THEN 1 ELSE -1 END;
   v_food_changes:=v_food_changes+1;
  END IF;
  v_item_updates:=v_item_updates||jsonb_build_array(jsonb_build_object('id',v_id,'isExtra',v_extra,'price',CASE WHEN v_extra THEN v_row.unit_price*v_row.quantity ELSE 0 END));
 END LOOP;
 -- Preserve prior price-adjustment semantics unless a reduction would invalidate
 -- recorded open QR reservations. Existing settled overpayments remain ledger history.
 IF v_delta<0 THEN
  SELECT coalesce(sum(amount),0) INTO v_charges FROM public.charges WHERE booking_id=p_booking_id;
  SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id WHERE o.booking_id=p_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
  WITH ledger AS (SELECT p.amount,p.status,EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id AND r.booking_id=p_booking_id) AS linked FROM public.payments p WHERE p.booking_id=p_booking_id)
   SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
   coalesce(sum(amount) FILTER(WHERE status IN ('AWAITING_PAYMENT','PENDING_VERIFICATION')),0) INTO v_paid,v_pending FROM ledger;
  SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
  IF v_pending>0 AND v_pending>greatest(0,v_charges+v_food-v_paid+v_refunds) THEN RAISE EXCEPTION 'PAYMENT_RESERVED' USING ERRCODE='22023'; END IF;
 END IF;
 IF v_charge_count>0 OR v_food_changes>0 THEN
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
  VALUES(v_actor,v_auth_id,'BOOKING_PRICING_FLAGS_UPDATED','BOOKING',p_booking_id::text,jsonb_build_object('roomCount',jsonb_array_length(v_room_updates),'raftCount',jsonb_array_length(v_raft_updates),'orderItemCount',jsonb_array_length(v_item_updates),'chargeCount',v_charge_count));
 END IF;
 RETURN jsonb_build_object('success',true,'rooms',v_room_updates,'rafts',v_raft_updates,'orderItems',v_item_updates,'chargeCount',v_charge_count);
END;
$fn$;

GRANT resident_booking_charge_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.add_booking_charges(uuid,jsonb,uuid) OWNER TO resident_booking_charge_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_booking_charge_executor;
REVOKE ALL ON FUNCTION resident_ops.add_booking_charges(uuid,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.add_booking_charges(uuid,jsonb,uuid) TO authenticated;
CREATE FUNCTION public.resident_add_booking_charges(p_booking_id uuid,p_charges jsonb,p_request_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Charge operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.add_booking_charges(p_booking_id,p_charges,p_request_id);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_add_booking_charges(uuid,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_add_booking_charges(uuid,jsonb,uuid) TO authenticated;
REVOKE resident_booking_charge_executor FROM CURRENT_USER;
GRANT resident_booking_pricing_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.update_booking_pricing(uuid,jsonb,jsonb,jsonb) OWNER TO resident_booking_pricing_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_booking_pricing_executor;
REVOKE ALL ON FUNCTION resident_ops.update_booking_pricing(uuid,jsonb,jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.update_booking_pricing(uuid,jsonb,jsonb,jsonb) TO authenticated;
CREATE FUNCTION public.resident_update_booking_pricing(p_booking_id uuid,p_rooms jsonb,p_rafts jsonb,p_items jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Pricing operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.update_booking_pricing(p_booking_id,p_rooms,p_rafts,p_items);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_update_booking_pricing(uuid,jsonb,jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_update_booking_pricing(uuid,jsonb,jsonb,jsonb) TO authenticated;
REVOKE resident_booking_pricing_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
