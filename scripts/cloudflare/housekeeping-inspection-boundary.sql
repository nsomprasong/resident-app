-- Save one checkout inspection using live RBAC and the booking financial/resource locks.
-- Do not grant charge deletion or blanket booking/room writes.
BEGIN;
CREATE ROLE resident_inspection_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_inspection_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_inspection_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch) ON public.employees TO resident_inspection_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_inspection_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_inspection_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_inspection_executor;
CREATE POLICY resident_inspection_executor_actor ON public.employees FOR SELECT TO resident_inspection_executor
 USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_inspection_executor;
GRANT SELECT (id,booking_id,room_id) ON public.booking_rooms TO resident_inspection_executor;
GRANT SELECT (id,number,status), UPDATE (status,updated_at) ON public.rooms TO resident_inspection_executor;
GRANT SELECT (id,booking_room_id,status,notes,completed_at,completed_by_id,updated_at),
 INSERT (id,booking_room_id,status,updated_at), UPDATE (status,notes,completed_at,completed_by_id,updated_at) ON public.room_inspections TO resident_inspection_executor;
GRANT SELECT (inspection_id,catalog_id,type,description,quantity,unit_price,image_url),
 INSERT (id,inspection_id,catalog_id,type,description,quantity,unit_price,image_url), DELETE ON public.inspection_items TO resident_inspection_executor;
GRANT SELECT (id,type,name,unit_price,is_active) ON public.inspection_catalogs TO resident_inspection_executor;
GRANT SELECT (id,booking_id,inspection_id,type,description,amount), INSERT (id,booking_id,inspection_id,type,description,amount), UPDATE (amount,description) ON public.charges TO resident_inspection_executor;
GRANT SELECT (id,booking_id,status) ON public.orders TO resident_inspection_executor;
GRANT SELECT (order_id,unit_price,quantity,is_extra) ON public.order_items TO resident_inspection_executor;
GRANT SELECT (id,booking_id,amount,status) ON public.payments TO resident_inspection_executor;
GRANT SELECT (payment_id,booking_id,amount) ON public.payment_refunds TO resident_inspection_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_inspection_executor;

CREATE FUNCTION resident_ops.save_checkout_inspection(p_id uuid,p_missing boolean,p_notes text,p_complete boolean,p_items jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
 v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
 v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
 v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
 v_actor uuid; v_can_complete boolean; v_booking_id uuid; v_room_id uuid; v_br_id uuid; v_inspection_id uuid;
 v_booking record; v_current record; v_catalog record; v_charge record; v_row record; v_item jsonb; v_catalog_id uuid; v_seen uuid[]:='{}';
 v_quantity numeric; v_image text; v_items jsonb:='[]'::jsonb; v_old_items jsonb; v_new_items jsonb;
 v_notes text; v_status public."InspectionStatus"; v_completed_at timestamp; v_completed_by uuid;
 v_amount numeric:=0; v_old_amount numeric:=0; v_description text; v_room_number text; v_delta numeric;
 v_charges numeric; v_food numeric; v_paid numeric; v_reserved numeric; v_refunds numeric; v_result jsonb;
BEGIN
 IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated' OR coalesce(v_claims->>'is_anonymous','false')<>'false'
 OR v_epoch !~ '^[0-9]{1,10}$' THEN RAISE EXCEPTION 'Inspection operation not authorized' USING ERRCODE='42501'; END IF;
 SELECT e.id,EXISTS(SELECT 1 FROM public.role_permissions rp2 JOIN public.permissions p2 ON p2.id=rp2.permission_id WHERE rp2.role_id=r.id AND p2.code='inspection.complete')
 INTO v_actor,v_can_complete FROM public.employees e JOIN public.roles r ON r.id=e.role_id JOIN public.role_permissions rp ON rp.role_id=r.id
 JOIN public.permissions p ON p.id=rp.permission_id WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
 AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='inspection.write';
 IF v_actor IS NULL THEN RAISE EXCEPTION 'Inspection operation not authorized' USING ERRCODE='42501'; END IF;
 IF p_id IS NULL OR p_missing IS NULL OR p_complete IS NULL OR length(coalesce(p_notes,''))>8000
  OR jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR jsonb_array_length(p_items)>200 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
 IF p_missing THEN
  SELECT br.id,br.booking_id,br.room_id INTO v_br_id,v_booking_id,v_room_id FROM public.booking_rooms br WHERE br.id=p_id;
 ELSE
  SELECT br.id,br.booking_id,br.room_id INTO v_br_id,v_booking_id,v_room_id FROM public.room_inspections ri JOIN public.booking_rooms br ON br.id=ri.booking_room_id WHERE ri.id=p_id;
 END IF;
 IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||v_booking_id::text,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('booking-room:'||v_room_id::text,0));
 IF NOT EXISTS(SELECT 1 FROM public.booking_rooms br WHERE br.id=v_br_id AND br.booking_id=v_booking_id AND br.room_id=v_room_id) THEN RAISE EXCEPTION 'INSPECTION_CHANGED' USING ERRCODE='22023'; END IF;
 SELECT status,closed_at INTO v_booking FROM public.bookings WHERE id=v_booking_id;
 IF NOT FOUND OR v_booking.status<>'CHECKED_OUT' OR v_booking.closed_at IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
 SELECT id,status,notes,completed_at,completed_by_id INTO v_current FROM public.room_inspections WHERE booking_room_id=v_br_id FOR UPDATE;
 IF NOT FOUND THEN
  IF NOT p_missing THEN RAISE EXCEPTION 'INSPECTION_CHANGED' USING ERRCODE='22023'; END IF;
  v_inspection_id:=gen_random_uuid();
  INSERT INTO public.room_inspections(id,booking_room_id,status,updated_at) VALUES(v_inspection_id,v_br_id,'PENDING',now() AT TIME ZONE 'UTC');
  SELECT id,status,notes,completed_at,completed_by_id INTO v_current FROM public.room_inspections WHERE id=v_inspection_id FOR UPDATE;
 ELSIF NOT p_missing AND v_current.id<>p_id THEN RAISE EXCEPTION 'INSPECTION_CHANGED' USING ERRCODE='22023'; END IF;
 v_inspection_id:=v_current.id;
 IF p_complete AND v_current.status<>'COMPLETED' AND NOT v_can_complete THEN RAISE EXCEPTION 'Inspection completion not authorized' USING ERRCODE='42501'; END IF;
 v_status:=CASE WHEN p_complete OR v_current.status='COMPLETED' THEN 'COMPLETED'::public."InspectionStatus" ELSE 'IN_PROGRESS'::public."InspectionStatus" END;
 v_notes:=CASE WHEN p_notes IS NULL THEN v_current.notes ELSE nullif(btrim(p_notes),'') END;
 v_completed_at:=CASE WHEN v_current.status='COMPLETED' THEN v_current.completed_at WHEN v_status='COMPLETED' THEN now() AT TIME ZONE 'UTC' ELSE NULL END;
 v_completed_by:=CASE WHEN v_current.status='COMPLETED' THEN v_current.completed_by_id WHEN v_status='COMPLETED' THEN v_actor ELSE NULL END;
 SELECT number INTO v_room_number FROM public.rooms WHERE id=v_room_id;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
  IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' OR jsonb_typeof(v_item->'catalogId') IS DISTINCT FROM 'string' OR jsonb_typeof(v_item->'quantity') IS DISTINCT FROM 'number'
   OR coalesce(jsonb_typeof(v_item->'imageUrl'),'null') NOT IN ('null','string') THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  v_catalog_id:=nullif(v_item->>'catalogId','')::uuid; v_quantity:=(v_item->>'quantity')::numeric; v_image:=nullif(btrim(v_item->>'imageUrl'),'');
  IF v_catalog_id IS NULL OR v_quantity<>trunc(v_quantity) OR v_quantity NOT BETWEEN 1 AND 2147483647 OR (v_image IS NOT NULL AND (v_image !~* '^https?://' OR length(v_image)>2000)) THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  IF v_catalog_id=ANY(v_seen) THEN RAISE EXCEPTION 'INVALID_CATALOG' USING ERRCODE='22023'; END IF;
  v_seen:=array_append(v_seen,v_catalog_id);
  SELECT type,name,unit_price INTO v_catalog FROM public.inspection_catalogs WHERE id=v_catalog_id AND is_active;
  IF NOT FOUND OR v_catalog.unit_price<0 THEN RAISE EXCEPTION 'INVALID_CATALOG' USING ERRCODE='22023'; END IF;
  v_amount:=v_amount+v_quantity*v_catalog.unit_price;
  IF v_amount>99999999.99 THEN RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE='22023'; END IF;
  v_items:=v_items||jsonb_build_array(jsonb_build_object('catalogId',v_catalog_id,'type',v_catalog.type,'description',v_catalog.name,'quantity',v_quantity,'unitPrice',v_catalog.unit_price,'imageUrl',v_image));
 END LOOP;
 SELECT coalesce(jsonb_agg(j ORDER BY j),'[]'::jsonb) INTO v_old_items FROM
   (SELECT jsonb_build_object('catalogId',catalog_id,'type',type,'description',description,'quantity',quantity,'unitPrice',unit_price,'imageUrl',image_url) AS j FROM public.inspection_items WHERE inspection_id=v_inspection_id) x;
 SELECT coalesce(jsonb_agg(value ORDER BY value),'[]'::jsonb) INTO v_new_items FROM jsonb_array_elements(v_items);
 SELECT id,booking_id,type,amount,description INTO v_charge FROM public.charges WHERE inspection_id=v_inspection_id;
 IF FOUND THEN
  IF v_charge.booking_id<>v_booking_id OR v_charge.type<>'OTHER' THEN RAISE EXCEPTION 'INSPECTION_CHANGED' USING ERRCODE='22023'; END IF;
  v_old_amount:=v_charge.amount;
 END IF;
 SELECT 'ตรวจห้อง '||v_room_number||': '||coalesce(string_agg((value->>'description')||' x'||(value->>'quantity'),', ' ORDER BY ord),'ไม่มีค่าใช้จ่ายเพิ่ม') INTO v_description FROM jsonb_array_elements(v_items) WITH ORDINALITY AS x(value,ord);
 v_delta:=v_amount-v_old_amount;
 IF v_delta<0 THEN
  SELECT coalesce(sum(amount),0) INTO v_charges FROM public.charges WHERE booking_id=v_booking_id;
  SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id WHERE o.booking_id=v_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
  WITH ledger AS (SELECT p.amount,p.status,EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id AND r.booking_id=v_booking_id) AS linked FROM public.payments p WHERE p.booking_id=v_booking_id)
   SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)-coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
   coalesce(sum(amount) FILTER(WHERE status IN ('AWAITING_PAYMENT','PENDING_VERIFICATION')),0) INTO v_paid,v_reserved FROM ledger;
  SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=v_booking_id;
  IF v_reserved>0 AND v_reserved>greatest(0,v_charges+v_food+v_delta-v_paid+v_refunds) THEN RAISE EXCEPTION 'PAYMENT_RESERVED' USING ERRCODE='22023'; END IF;
 END IF;
 v_result:=jsonb_build_object('success',true,'inspectionId',v_inspection_id,'bookingId',v_booking_id,'status',v_status,'itemCount',jsonb_array_length(v_items),'chargeAmount',v_amount,'completedById',v_completed_by);
 IF v_old_items=v_new_items AND v_current.notes IS NOT DISTINCT FROM v_notes AND v_current.status=v_status
  AND v_current.completed_at IS NOT DISTINCT FROM v_completed_at AND v_current.completed_by_id IS NOT DISTINCT FROM v_completed_by
  AND v_delta=0 THEN RETURN v_result; END IF;
 IF v_old_items<>v_new_items THEN
  DELETE FROM public.inspection_items WHERE inspection_id=v_inspection_id;
  FOR v_row IN SELECT * FROM jsonb_to_recordset(v_items) AS x("catalogId" uuid,type public."InspectionItemType",description text,quantity int,"unitPrice" numeric,"imageUrl" text) LOOP
   INSERT INTO public.inspection_items(id,inspection_id,catalog_id,type,description,quantity,unit_price,image_url)
   VALUES(gen_random_uuid(),v_inspection_id,v_row."catalogId",v_row.type,v_row.description,v_row.quantity,v_row."unitPrice",v_row."imageUrl");
  END LOOP;
 END IF;
 UPDATE public.room_inspections SET status=v_status,notes=v_notes,completed_at=v_completed_at,completed_by_id=v_completed_by,updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_inspection_id AND booking_room_id=v_br_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'INSPECTION_CHANGED' USING ERRCODE='22023'; END IF;
 -- Never release a room already occupied, maintained, or waiting on another checkout inspection.
 IF v_status='COMPLETED' AND v_current.status<>'COMPLETED' THEN
  UPDATE public.rooms SET status='AVAILABLE',updated_at=now() AT TIME ZONE 'UTC' WHERE id=v_room_id AND status='CLEANING'
   AND NOT EXISTS(SELECT 1 FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id WHERE br.room_id=v_room_id AND b.status='CHECKED_IN')
   AND NOT EXISTS(SELECT 1 FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id LEFT JOIN public.room_inspections ri ON ri.booking_room_id=br.id WHERE br.room_id=v_room_id AND br.id<>v_br_id AND b.status='CHECKED_OUT' AND b.closed_at IS NULL AND (ri.id IS NULL OR ri.status<>'COMPLETED'));
 END IF;
 -- The legacy inspection charge remains a single linked derived balance.
 -- A cleared charge is zeroed rather than granting DELETE over financial records.
 IF v_charge.id IS NOT NULL THEN
  IF v_old_amount<>v_amount OR v_old_items<>v_new_items THEN UPDATE public.charges SET amount=v_amount,description=v_description WHERE id=v_charge.id AND inspection_id=v_inspection_id AND booking_id=v_booking_id; END IF;
 ELSIF v_amount>0 THEN
  INSERT INTO public.charges(id,booking_id,inspection_id,type,description,amount) VALUES(gen_random_uuid(),v_booking_id,v_inspection_id,'OTHER',v_description,v_amount);
 END IF;
 INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 VALUES(v_actor,v_auth_id,'HOUSEKEEPING_INSPECTION_UPDATED','ROOM_INSPECTION',v_inspection_id::text,(v_result-'success'-'inspectionId')||jsonb_build_object('previousChargeAmount',v_old_amount));
 RETURN v_result;
END;
$fn$;
GRANT resident_inspection_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.save_checkout_inspection(uuid,boolean,text,boolean,jsonb) OWNER TO resident_inspection_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_inspection_executor;
REVOKE ALL ON FUNCTION resident_ops.save_checkout_inspection(uuid,boolean,text,boolean,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.save_checkout_inspection(uuid,boolean,text,boolean,jsonb) TO authenticated;
CREATE FUNCTION public.resident_save_checkout_inspection(p_id uuid,p_missing boolean,p_notes text,p_complete boolean,p_items jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
BEGIN
 IF auth.uid() IS NULL OR auth.uid()::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'Inspection operation not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.save_checkout_inspection(p_id,p_missing,p_notes,p_complete,p_items);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_save_checkout_inspection(uuid,boolean,text,boolean,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_save_checkout_inspection(uuid,boolean,text,boolean,jsonb) TO authenticated;
REVOKE resident_inspection_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
