-- Narrow create-only operation. No update/delete privileges over existing orders.
BEGIN;
CREATE ROLE resident_order_create_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE,CREATE ON SCHEMA resident_ops TO resident_order_create_executor;
GRANT USAGE ON SCHEMA public TO resident_order_create_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_order_create_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_order_create_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_order_create_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_order_create_executor;
CREATE POLICY resident_order_create_executor_actor ON public.employees FOR SELECT TO resident_order_create_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at,tour_group_id) ON public.bookings TO resident_order_create_executor;
GRANT SELECT (booking_id,room_id) ON public.booking_rooms TO resident_order_create_executor;
GRANT SELECT (id,price,is_active) ON public.products TO resident_order_create_executor;
GRANT INSERT (id,number,status,booking_id,room_id,note,updated_at) ON public.orders TO resident_order_create_executor;
GRANT INSERT (id,order_id,product_id,custom_name,quantity,unit_price,note,is_extra) ON public.order_items TO resident_order_create_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_order_create_executor;

-- Private append-only replay ledger, without raw order notes or item payload.
CREATE TABLE resident_ops.order_create_requests(
 request_id uuid PRIMARY KEY, actor_id uuid NOT NULL, booking_id uuid NOT NULL,
 fingerprint bytea NOT NULL, response jsonb NOT NULL, created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE resident_ops.order_create_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON resident_ops.order_create_requests FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT (request_id,actor_id,booking_id,fingerprint,response),
 INSERT (request_id,actor_id,booking_id,fingerprint,response) ON resident_ops.order_create_requests TO resident_order_create_executor;
CREATE POLICY order_create_requests_executor_read ON resident_ops.order_create_requests FOR SELECT TO resident_order_create_executor USING (true);
CREATE POLICY order_create_requests_executor_insert ON resident_ops.order_create_requests FOR INSERT TO resident_order_create_executor WITH CHECK (true);

CREATE FUNCTION resident_ops.create_booking_order(p_booking_id uuid,p_room_id uuid,p_note text,p_items jsonb,p_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_booking record; v_prior record; v_room_id uuid:=p_room_id; v_order_id uuid:=gen_random_uuid();
 v_number text; v_note text; v_item jsonb; v_row record; v_price numeric; v_quantity numeric;
 v_items jsonb:='[]'::jsonb; v_item_count integer:=0; v_fingerprint bytea; v_response jsonb;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id INTO v_actor FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id
 JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
 AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='order.write';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_booking_id IS NULL OR jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items) NOT BETWEEN 1 AND 500
 OR length(coalesce(p_note,''))>5000 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 v_fingerprint:=sha256(convert_to(jsonb_build_object('roomId',p_room_id,'note',coalesce(btrim(p_note),''),'items',p_items)::text,'UTF8'));
 IF p_request_id IS NOT NULL THEN
  PERFORM pg_advisory_xact_lock(hashtextextended('order-create-request:'||p_request_id::text,0));
  SELECT actor_id,booking_id,fingerprint,response INTO v_prior FROM resident_ops.order_create_requests WHERE request_id=p_request_id;
  IF FOUND THEN
   IF v_prior.actor_id<>v_actor OR v_prior.booking_id<>p_booking_id OR v_prior.fingerprint<>v_fingerprint
   THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END IF;
   RETURN v_prior.response;
  END IF;
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
 SELECT status,closed_at,tour_group_id INTO v_booking FROM public.bookings WHERE id=p_booking_id;
 IF NOT FOUND OR v_booking.status IN ('CANCELLED','CHECKED_OUT') OR v_booking.closed_at IS NOT NULL
 THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='P0002'; END IF;
 IF p_room_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.booking_rooms WHERE booking_id=p_booking_id AND room_id=p_room_id)
 THEN RAISE EXCEPTION 'ROOM_NOT_IN_BOOKING' USING ERRCODE='22023'; END IF;
 IF v_room_id IS NULL AND v_booking.tour_group_id IS NULL THEN
  SELECT room_id INTO v_room_id FROM public.booking_rooms WHERE booking_id=p_booking_id ORDER BY room_id LIMIT 1;
 END IF;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
  IF jsonb_typeof(v_item)<>'object' OR jsonb_typeof(v_item->'quantity') IS DISTINCT FROM 'number'
   OR jsonb_typeof(v_item->'isExtra') IS DISTINCT FROM 'boolean'
   OR coalesce(jsonb_typeof(v_item->'note'),'null') NOT IN ('null','string')
   OR length(coalesce(v_item->>'note',''))>5000
   OR coalesce(jsonb_typeof(v_item->'productId'),'null') NOT IN ('null','string')
  THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  v_quantity:=(v_item->>'quantity')::numeric;
  IF v_quantity<>trunc(v_quantity) OR v_quantity NOT BETWEEN 1 AND 2147483647 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  IF nullif(v_item->>'productId','') IS NOT NULL THEN
   SELECT price INTO v_price FROM public.products WHERE id=(v_item->>'productId')::uuid AND is_active;
   IF NOT FOUND OR v_price<0 THEN RAISE EXCEPTION 'PRODUCT_UNAVAILABLE' USING ERRCODE='22023'; END IF;
   v_items:=v_items||jsonb_build_array(jsonb_build_object('productId',(v_item->>'productId')::uuid,'customName',NULL,'price',v_price,
    'note',nullif(v_item->>'note',''),'quantity',v_quantity,'isExtra',CASE WHEN v_booking.tour_group_id IS NULL THEN true ELSE (v_item->>'isExtra')::boolean END));
  ELSE
   IF v_booking.tour_group_id IS NULL THEN RAISE EXCEPTION 'CUSTOM_GROUP_ONLY' USING ERRCODE='22023'; END IF;
   IF jsonb_typeof(v_item->'customName') IS DISTINCT FROM 'string' OR length(btrim(v_item->>'customName')) NOT BETWEEN 1 AND 500
    OR jsonb_typeof(v_item->'customUnitPrice') IS DISTINCT FROM 'number' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
   v_price:=(v_item->>'customUnitPrice')::numeric;
   IF v_price NOT BETWEEN 0 AND 99999999.99 OR v_price<>round(v_price,2) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
   v_items:=v_items||jsonb_build_array(jsonb_build_object('productId',NULL,'customName',btrim(v_item->>'customName'),'price',v_price,
    'note',nullif(v_item->>'note',''),'quantity',v_quantity,'isExtra',(v_item->>'isExtra')::boolean));
  END IF;
 END LOOP;
 v_number:='ORD-'||floor(extract(epoch FROM clock_timestamp())*1000)::bigint::text||'-'||upper(replace(v_order_id::text,'-',''));
 v_note:=CASE WHEN v_booking.tour_group_id IS NULL THEN 'สั่งอาหารรูมเซอร์วิส' WHEN v_room_id IS NULL THEN 'สั่งลงบิลกรุ๊ป' ELSE 'สั่งแยกห้อง' END;
 IF nullif(btrim(p_note),'') IS NOT NULL THEN v_note:=v_note||' · '||btrim(p_note); END IF;
 INSERT INTO public.orders(id,number,status,booking_id,room_id,note,updated_at)
 VALUES(v_order_id,v_number,'PENDING',p_booking_id,v_room_id,v_note,now() AT TIME ZONE 'UTC');
 FOR v_row IN SELECT x."productId" AS product_id,x."customName" AS custom_name,x.price,x.note,x."isExtra" AS is_extra,sum(x.quantity) AS quantity
  FROM jsonb_to_recordset(v_items) AS x("productId" uuid,"customName" text,price numeric,note text,"isExtra" boolean,quantity numeric)
  GROUP BY x."productId",x."customName",x.price,x.note,x."isExtra" LOOP
  IF v_row.quantity>2147483647 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  INSERT INTO public.order_items(id,order_id,product_id,custom_name,quantity,unit_price,note,is_extra)
  VALUES(gen_random_uuid(),v_order_id,v_row.product_id,v_row.custom_name,v_row.quantity::int,v_row.price,v_row.note,v_row.is_extra);
  v_item_count:=v_item_count+1;
 END LOOP;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor,v_auth_id,'ORDER_CREATED','ORDER',v_order_id::text,jsonb_build_object('bookingId',p_booking_id,'status','PENDING','roomId',v_room_id,
 'chargeTo',CASE WHEN v_room_id IS NULL THEN 'group' ELSE 'room' END,'itemCount',v_item_count));
 v_response:=jsonb_build_object('id',v_order_id,'number',v_number,'status','PENDING','roomId',v_room_id);
 IF p_request_id IS NOT NULL THEN
  INSERT INTO resident_ops.order_create_requests(request_id,actor_id,booking_id,fingerprint,response) VALUES(p_request_id,v_actor,p_booking_id,v_fingerprint,v_response);
 END IF;
 RETURN v_response;
END;
$fn$;
GRANT resident_order_create_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.create_booking_order(uuid,uuid,text,jsonb,uuid) OWNER TO resident_order_create_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_order_create_executor;
REVOKE ALL ON FUNCTION resident_ops.create_booking_order(uuid,uuid,text,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.create_booking_order(uuid,uuid,text,jsonb,uuid) TO authenticated;
CREATE FUNCTION public.resident_create_booking_order(p_booking_id uuid,p_room_id uuid,p_note text,p_items jsonb,p_request_id uuid)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Order operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.create_booking_order(p_booking_id,p_room_id,p_note,p_items,p_request_id);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_create_booking_order(uuid,uuid,text,jsonb,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_create_booking_order(uuid,uuid,text,jsonb,uuid) TO authenticated;
REVOKE resident_order_create_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
