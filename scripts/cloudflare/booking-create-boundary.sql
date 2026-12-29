-- New booking creation only, including its own guest/group, resource links and food records.
BEGIN;
CREATE ROLE resident_booking_create_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_booking_create_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_booking_create_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch)
  ON public.employees TO resident_booking_create_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_booking_create_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_booking_create_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_booking_create_executor;
CREATE POLICY resident_booking_create_actor_lookup ON public.employees FOR SELECT TO resident_booking_create_executor
  USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,check_in,check_out),
 INSERT (id,reference,status,check_in,check_out,guest_id,tour_group_id,guest_count,price_per_person,updated_at)
 ON public.bookings TO resident_booking_create_executor;
GRANT SELECT (id), INSERT (id,first_name,last_name,phone,updated_at), UPDATE (first_name,last_name,phone,updated_at)
 ON public.guests TO resident_booking_create_executor;
GRANT INSERT (id,name,contact_name,phone,updated_at) ON public.tour_groups TO resident_booking_create_executor;
GRANT SELECT (booking_id,room_id,rate), INSERT (id,booking_id,room_id,rate,is_extra)
 ON public.booking_rooms TO resident_booking_create_executor;
GRANT SELECT (booking_id,raft_id,rate,is_extra), INSERT (id,booking_id,raft_id,rate,is_extra)
 ON public.booking_rafts TO resident_booking_create_executor;
GRANT SELECT (id,number,status,room_type_id) ON public.rooms TO resident_booking_create_executor;
GRANT SELECT (id,base_price) ON public.room_types TO resident_booking_create_executor;
GRANT SELECT (id,number,status,base_price) ON public.rafts TO resident_booking_create_executor;
GRANT SELECT (id,price,is_active) ON public.products TO resident_booking_create_executor;
GRANT SELECT (id) ON public.food_sets TO resident_booking_create_executor;
GRANT INSERT (id,booking_id,type,description,amount) ON public.charges TO resident_booking_create_executor;
GRANT INSERT (id,number,status,booking_id,room_id,note,updated_at) ON public.orders TO resident_booking_create_executor;
GRANT INSERT (id,order_id,product_id,custom_name,quantity,unit_price,note,is_extra) ON public.order_items TO resident_booking_create_executor;
GRANT INSERT (id,tour_group_id,source_food_set_id,name,updated_at) ON public.tour_group_food_sets TO resident_booking_create_executor;
GRANT INSERT (id,tour_group_food_set_id,product_id,custom_name,custom_unit_price,quantity,is_extra,option_note,updated_at)
 ON public.tour_group_food_set_items TO resident_booking_create_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 ON public.audit_logs TO resident_booking_create_executor;

CREATE FUNCTION resident_ops.create_booking(p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb:=coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid:=nullif(v_claims->>'sub','')::uuid;
  v_epoch text:=coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_mode text;
  v_name text;
  v_contact text;
  v_phone text;
  v_name_parts text[];
  v_start date;
  v_end date;
  v_nights integer;
  v_guest_count integer;
  v_number numeric;
  v_price numeric(10,2);
  v_guest uuid;
  v_group uuid;
  v_rooms uuid[];
  v_rafts uuid[];
  v_food jsonb:='[]'::jsonb;
  v_item jsonb;
  v_product uuid;
  v_custom_name text;
  v_unit_price numeric(10,2);
  v_quantity integer;
  v_note text;
  v_is_extra boolean;
  v_conflict text;
  v_key text;
  v_booking uuid:=gen_random_uuid();
  v_ref text;
  v_order uuid;
  v_set uuid;
  v_source uuid;
  v_count integer;
  v_total numeric;
BEGIN
  IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims->>'is_anonymous','false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Booking creation is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='booking.write';
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Booking creation is not authorized' USING ERRCODE='42501'; END IF;

  -- Validate the entire canonical payload independently of the HTTP route.
  IF jsonb_typeof(p_input) IS DISTINCT FROM 'object'
    OR jsonb_typeof(p_input->'mode') IS DISTINCT FROM 'string'
    OR jsonb_typeof(p_input->'name') IS DISTINCT FROM 'string'
    OR jsonb_typeof(p_input->'phone') IS DISTINCT FROM 'string'
    OR jsonb_typeof(p_input->'checkIn') IS DISTINCT FROM 'string'
    OR jsonb_typeof(p_input->'checkOut') IS DISTINCT FROM 'string'
    OR jsonb_typeof(p_input->'roomIds') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_input->'rafts') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_input->'foodItems') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_input->'extraCharges') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'INVALID_BOOKING' USING ERRCODE='22023';
  END IF;
  v_mode:=p_input->>'mode'; v_name:=btrim(p_input->>'name'); v_phone:=btrim(p_input->>'phone');
  IF v_mode NOT IN ('solo','group') OR v_name='' OR v_phone='' THEN
    RAISE EXCEPTION 'INVALID_BOOKING' USING ERRCODE='22023';
  END IF;
  IF p_input->>'checkIn' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR p_input->>'checkOut' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
    RAISE EXCEPTION 'INVALID_DATES' USING ERRCODE='22023';
  END IF;
  v_start:=(p_input->>'checkIn')::date; v_end:=(p_input->>'checkOut')::date;
  IF v_end<=v_start OR v_start<timezone('Asia/Bangkok',now())::date THEN
    RAISE EXCEPTION 'INVALID_DATES' USING ERRCODE='22023';
  END IF;
  v_nights:=v_end-v_start;
  IF v_mode='group' THEN
    IF p_input->>'guestId' IS NOT NULL OR jsonb_typeof(p_input->'guestCount') IS DISTINCT FROM 'number'
      OR jsonb_typeof(p_input->'pricePerPerson') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'INVALID_GROUP' USING ERRCODE='22023';
    END IF;
    v_number:=(p_input->>'guestCount')::numeric;
    IF v_number<1 OR v_number<>trunc(v_number) OR v_number>2147483647 OR (p_input->>'pricePerPerson')::numeric<0 THEN
      RAISE EXCEPTION 'INVALID_GROUP' USING ERRCODE='22023';
    END IF;
    v_guest_count:=v_number::integer;
    v_price:=(p_input->>'pricePerPerson')::numeric;
    IF v_price*v_guest_count>99999999.99 THEN RAISE EXCEPTION 'INVALID_GROUP' USING ERRCODE='22023'; END IF;
    IF coalesce(jsonb_typeof(p_input->'contactName'),'null') NOT IN ('string','null') THEN
      RAISE EXCEPTION 'INVALID_GROUP' USING ERRCODE='22023';
    END IF;
    v_contact:=coalesce(nullif(btrim(p_input->>'contactName'),''),v_name);
  ELSE
    IF coalesce(jsonb_typeof(p_input->'guestId'),'null') NOT IN ('string','null') THEN
      RAISE EXCEPTION 'INVALID_BOOKING' USING ERRCODE='22023';
    END IF;
    v_guest:=nullif(p_input->>'guestId','')::uuid;
  END IF;

  IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_input->'roomIds') x WHERE jsonb_typeof(x.value) IS DISTINCT FROM 'string')
    OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_input->'rafts') x WHERE jsonb_typeof(x.value) IS DISTINCT FROM 'object'
      OR jsonb_typeof(x.value->'id') IS DISTINCT FROM 'string' OR jsonb_typeof(x.value->'isExtra') IS DISTINCT FROM 'boolean') THEN
    RAISE EXCEPTION 'INVALID_BOOKING' USING ERRCODE='22023';
  END IF;
  SELECT coalesce(array_agg(value::uuid),'{}'::uuid[]) INTO v_rooms FROM jsonb_array_elements_text(p_input->'roomIds');
  SELECT coalesce(array_agg(id),'{}'::uuid[]) INTO v_rafts FROM jsonb_to_recordset(p_input->'rafts') x(id uuid,"isExtra" boolean);
  IF cardinality(v_rooms)+cardinality(v_rafts)=0 THEN RAISE EXCEPTION 'INVALID_BOOKING' USING ERRCODE='22023'; END IF;
  IF cardinality(v_rooms)<>(SELECT count(DISTINCT id) FROM unnest(v_rooms) id) THEN RAISE EXCEPTION 'ROOM_NOT_FOUND' USING ERRCODE='22023'; END IF;
  IF cardinality(v_rafts)<>(SELECT count(DISTINCT id) FROM unnest(v_rafts) id) THEN RAISE EXCEPTION 'RAFT_NOT_FOUND' USING ERRCODE='22023'; END IF;
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_input->'extraCharges') LOOP
    IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' OR jsonb_typeof(v_item->'description') IS DISTINCT FROM 'string'
      OR jsonb_typeof(v_item->'amount') IS DISTINCT FROM 'number' OR jsonb_typeof(v_item->'type') IS DISTINCT FROM 'string'
      OR btrim(v_item->>'description')='' OR v_item->>'type' NOT IN ('ROOM','RAFT','FOOD','MINIBAR','DAMAGE','CLEANING','OTHER','SUPERMARKET') THEN
      RAISE EXCEPTION 'INVALID_CHARGES' USING ERRCODE='22023';
    END IF;
    IF (v_item->>'amount')::numeric<=0 OR (v_item->>'amount')::numeric>99999999.99 THEN
      RAISE EXCEPTION 'INVALID_CHARGES' USING ERRCODE='22023';
    END IF;
  END LOOP;

  -- Acquire the same sorted night-inventory locks used by resource edits.
  FOR v_key IN SELECT key FROM (
    SELECT 'booking-room:'||id::text AS key FROM unnest(v_rooms) id
    UNION SELECT 'booking-raft:'||id::text FROM unnest(v_rafts) id
  ) keys ORDER BY key LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(v_key,0));
  END LOOP;
  IF (SELECT count(*) FROM public.rooms WHERE id=ANY(v_rooms))<>cardinality(v_rooms) THEN RAISE EXCEPTION 'ROOM_NOT_FOUND' USING ERRCODE='22023'; END IF;
  IF (SELECT count(*) FROM public.rafts WHERE id=ANY(v_rafts))<>cardinality(v_rafts) THEN RAISE EXCEPTION 'RAFT_NOT_FOUND' USING ERRCODE='22023'; END IF;
  IF EXISTS(SELECT 1 FROM public.rooms WHERE id=ANY(v_rooms) AND status NOT IN ('AVAILABLE','OCCUPIED','CLEANING')) THEN RAISE EXCEPTION 'ROOM_NOT_AVAILABLE' USING ERRCODE='22023'; END IF;
  IF EXISTS(SELECT 1 FROM public.rafts WHERE id=ANY(v_rafts) AND status<>'AVAILABLE') THEN RAISE EXCEPTION 'RAFT_NOT_AVAILABLE' USING ERRCODE='22023'; END IF;
  SELECT r.number INTO v_conflict FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id
    JOIN public.rooms r ON r.id=br.room_id WHERE br.room_id=ANY(v_rooms)
    AND b.status IN ('PENDING','CONFIRMED','CHECKED_IN') AND b.check_in<v_end AND b.check_out>v_start ORDER BY r.number LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'ROOM_CONFLICT:%',v_conflict USING ERRCODE='22023'; END IF;
  SELECT r.number INTO v_conflict FROM public.booking_rafts br JOIN public.bookings b ON b.id=br.booking_id
    JOIN public.rafts r ON r.id=br.raft_id WHERE br.raft_id=ANY(v_rafts)
    AND b.status IN ('PENDING','CONFIRMED','CHECKED_IN') AND b.check_in<v_end AND b.check_out>v_start ORDER BY r.number LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'RAFT_CONFLICT:%',v_conflict USING ERRCODE='22023'; END IF;

  -- Catalog prices are taken from the DB, not from a client-supplied price.
  -- Custom group menu prices and negotiated group quotes are allowed by the
  -- existing booking.write business permission; no master catalog is changed.
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_input->'foodItems') LOOP
    IF jsonb_typeof(v_item) IS DISTINCT FROM 'object' OR jsonb_typeof(v_item->'quantity') IS DISTINCT FROM 'number'
      OR jsonb_typeof(v_item->'isExtra') IS DISTINCT FROM 'boolean'
      OR coalesce(jsonb_typeof(v_item->'productId'),'null') NOT IN ('string','null')
      OR coalesce(jsonb_typeof(v_item->'note'),'null') NOT IN ('string','null') THEN
      RAISE EXCEPTION 'INVALID_FOOD' USING ERRCODE='22023';
    END IF;
    v_number:=(v_item->>'quantity')::numeric;
    IF v_number<=0 OR v_number<>trunc(v_number) OR v_number>2147483647 THEN RAISE EXCEPTION 'INVALID_FOOD' USING ERRCODE='22023'; END IF;
    v_quantity:=v_number::integer;
    v_product:=nullif(v_item->>'productId','')::uuid;
    v_note:=nullif(btrim(v_item->>'note'),'');
    v_is_extra:=v_mode='solo' OR (v_item->>'isExtra')::boolean;
    IF v_product IS NOT NULL THEN
      SELECT price INTO v_unit_price FROM public.products WHERE id=v_product AND is_active;
      IF NOT FOUND THEN RAISE EXCEPTION 'PRODUCT_NOT_FOUND' USING ERRCODE='22023'; END IF;
      v_custom_name:=NULL;
    ELSE
      IF v_mode<>'group' OR jsonb_typeof(v_item->'customName') IS DISTINCT FROM 'string'
        OR btrim(v_item->>'customName')='' OR jsonb_typeof(v_item->'customUnitPrice') IS DISTINCT FROM 'number' THEN
        RAISE EXCEPTION 'INVALID_FOOD' USING ERRCODE='22023';
      END IF;
      IF (v_item->>'customUnitPrice')::numeric<0 THEN RAISE EXCEPTION 'INVALID_FOOD' USING ERRCODE='22023'; END IF;
      v_custom_name:=btrim(v_item->>'customName');
      v_unit_price:=(v_item->>'customUnitPrice')::numeric;
    END IF;
    v_food:=v_food||jsonb_build_array(jsonb_build_object('productId',v_product,'customName',v_custom_name,
      'unitPrice',v_unit_price,'quantity',v_quantity,'isExtra',v_is_extra,'note',v_note));
  END LOOP;
  IF v_mode='group' AND jsonb_array_length(v_food)>0 THEN
    IF coalesce(jsonb_typeof(p_input->'foodSetName'),'null') NOT IN ('string','null')
      OR coalesce(jsonb_typeof(p_input->'foodSetSourceId'),'null') NOT IN ('string','null') THEN
      RAISE EXCEPTION 'INVALID_FOOD' USING ERRCODE='22023';
    END IF;
    IF p_input->>'foodSetSourceId' IS NOT NULL THEN
      SELECT id INTO v_source FROM public.food_sets WHERE id=(p_input->>'foodSetSourceId')::uuid;
    END IF;
  END IF;

  IF v_mode='group' THEN
    v_group:=gen_random_uuid();
    INSERT INTO public.tour_groups(id,name,contact_name,phone,updated_at) VALUES(v_group,v_name,v_contact,v_phone,now());
  ELSE
    v_name_parts:=regexp_split_to_array(v_name,'[[:space:]]+');
    IF v_guest IS NOT NULL THEN
      UPDATE public.guests SET first_name=v_name_parts[1],last_name=coalesce(nullif(array_to_string(v_name_parts[2:],' '),''),'-'),
        phone=v_phone,updated_at=now() WHERE id=v_guest;
      IF NOT FOUND THEN RAISE EXCEPTION 'GUEST_NOT_FOUND' USING ERRCODE='22023'; END IF;
    ELSE
      v_guest:=gen_random_uuid();
      INSERT INTO public.guests(id,first_name,last_name,phone,updated_at)
        VALUES(v_guest,v_name_parts[1],coalesce(nullif(array_to_string(v_name_parts[2:],' '),''),'-'),v_phone,now());
    END IF;
  END IF;

  v_ref:='BK-'||floor(extract(epoch FROM clock_timestamp())*1000)::bigint||'-'||upper(substr(replace(v_booking::text,'-',''),1,8));
  INSERT INTO public.bookings(id,reference,status,check_in,check_out,guest_id,tour_group_id,guest_count,price_per_person,updated_at)
    VALUES(v_booking,v_ref,'PENDING',v_start,v_end,v_guest,v_group,v_guest_count,v_price,now());
  INSERT INTO public.booking_rooms(id,booking_id,room_id,rate,is_extra)
    SELECT gen_random_uuid(),v_booking,r.id,t.base_price,false FROM public.rooms r JOIN public.room_types t ON t.id=r.room_type_id WHERE r.id=ANY(v_rooms);
  INSERT INTO public.booking_rafts(id,booking_id,raft_id,rate,is_extra)
    SELECT gen_random_uuid(),v_booking,r.id,r.base_price,v_mode='solo' OR x."isExtra"
    FROM public.rafts r JOIN jsonb_to_recordset(p_input->'rafts') x(id uuid,"isExtra" boolean) ON r.id=x.id;
  IF v_mode='group' THEN
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      VALUES(gen_random_uuid(),v_booking,'OTHER','ราคาเหมากลุ่ม '||v_guest_count||' คน × ฿'||trim_scale(v_price)::text,v_price*v_guest_count);
  ELSIF cardinality(v_rooms)>0 THEN
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      SELECT gen_random_uuid(),v_booking,'ROOM','ค่าห้องพัก '||v_nights||' คืน',sum(rate)*v_nights FROM public.booking_rooms WHERE booking_id=v_booking;
  END IF;
  SELECT count(*),sum(rate)*v_nights INTO v_count,v_total FROM public.booking_rafts WHERE booking_id=v_booking AND is_extra;
  IF v_count>0 THEN
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      VALUES(gen_random_uuid(),v_booking,'RAFT',CASE WHEN v_mode='group' THEN 'แพคิดเพิ่ม ' ELSE 'ค่าแพ ' END||v_count||' หลัง · '||v_nights||' คืน',v_total);
  END IF;
  INSERT INTO public.charges(id,booking_id,type,description,amount)
    SELECT gen_random_uuid(),v_booking,x.type::public."ChargeType",btrim(x.description),x.amount
    FROM jsonb_to_recordset(p_input->'extraCharges') x(type text,description text,amount numeric);

  IF jsonb_array_length(v_food)>0 THEN
    v_order:=gen_random_uuid();
    INSERT INTO public.orders(id,number,status,booking_id,room_id,note,updated_at)
      VALUES(v_order,'ORD-'||floor(extract(epoch FROM clock_timestamp())*1000)::bigint||'-'||upper(substr(replace(v_order::text,'-',''),1,8)),
        'PENDING',v_booking,v_rooms[1],CASE WHEN v_mode='group' THEN 'อาหารหลักรวมในราคาเหมา' ELSE 'อาหารสั่งพร้อมการจอง' END,now());
    INSERT INTO public.order_items(id,order_id,product_id,custom_name,quantity,unit_price,note,is_extra)
      SELECT gen_random_uuid(),v_order,x."productId",x."customName",x.quantity,x."unitPrice",x.note,x."isExtra"
      FROM jsonb_to_recordset(v_food) x("productId" uuid,"customName" text,quantity integer,"unitPrice" numeric,note text,"isExtra" boolean);
    IF v_mode='group' THEN
      v_set:=gen_random_uuid();
      INSERT INTO public.tour_group_food_sets(id,tour_group_id,source_food_set_id,name,updated_at)
        VALUES(v_set,v_group,v_source,coalesce(nullif(btrim(p_input->>'foodSetName'),''),'ชุดของกรุ๊ป'),now());
      INSERT INTO public.tour_group_food_set_items(id,tour_group_food_set_id,product_id,custom_name,custom_unit_price,quantity,is_extra,option_note,updated_at)
        SELECT gen_random_uuid(),v_set,x."productId",x."customName",CASE WHEN x."productId" IS NULL THEN x."unitPrice" END,x.quantity,x."isExtra",x.note,now()
        FROM jsonb_to_recordset(v_food) x("productId" uuid,"customName" text,quantity integer,"unitPrice" numeric,note text,"isExtra" boolean);
    END IF;
  END IF;
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES(v_actor_id,v_auth_id,'BOOKING_CREATED','BOOKING',v_booking::text,
      jsonb_build_object('mode',v_mode,'roomCount',cardinality(v_rooms),'raftCount',cardinality(v_rafts),'foodItemCount',jsonb_array_length(v_food),'tourGroupId',v_group,'nights',v_nights));
  RETURN jsonb_build_object('id',v_booking,'reference',v_ref,'tourGroupId',v_group);
END;
$fn$;
GRANT resident_booking_create_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.create_booking(jsonb) OWNER TO resident_booking_create_executor;
REVOKE SET OPTION FOR resident_booking_create_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_booking_create_executor;
REVOKE ALL ON FUNCTION resident_ops.create_booking(jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.create_booking(jsonb) TO authenticated;

CREATE FUNCTION public.resident_create_booking(p_input jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $fn$
DECLARE v_uid uuid:=auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
    RAISE EXCEPTION 'Booking creation is not authorized' USING ERRCODE='42501';
  END IF;
  RETURN resident_ops.create_booking(p_input);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_create_booking(jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_create_booking(jsonb) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
