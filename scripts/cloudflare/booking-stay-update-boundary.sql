-- Stay-date and package edit only: old/new resource locks, append-only pricing and atomic audit. No payment or existing charge mutation.
BEGIN;
CREATE ROLE resident_stay_update_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_stay_update_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_stay_update_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch)
  ON public.employees TO resident_stay_update_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_stay_update_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_stay_update_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_stay_update_executor;
CREATE POLICY resident_stay_update_actor_lookup ON public.employees FOR SELECT TO resident_stay_update_executor
  USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,check_in,check_out,tour_group_id,closed_at,guest_count,price_per_person), UPDATE (check_in,check_out,guest_count,price_per_person,updated_at) ON public.bookings TO resident_stay_update_executor;
GRANT SELECT (id,booking_id,room_id,rate,is_extra), INSERT (id,booking_id,room_id,rate,is_extra), UPDATE (is_extra)
 ON public.booking_rooms TO resident_stay_update_executor;
GRANT SELECT (id,booking_id,raft_id,rate,is_extra), INSERT (id,booking_id,raft_id,rate,is_extra), UPDATE (is_extra)
 ON public.booking_rafts TO resident_stay_update_executor;
-- DELETE is limited to assignment links, never the booked resource or booking.
GRANT DELETE ON public.booking_rooms,public.booking_rafts TO resident_stay_update_executor;
GRANT SELECT (id,number,status,room_type_id), UPDATE (status,updated_at) ON public.rooms TO resident_stay_update_executor;
GRANT SELECT (id,base_price) ON public.room_types TO resident_stay_update_executor;
GRANT SELECT (id,number,name,status,base_price) ON public.rafts TO resident_stay_update_executor;
GRANT SELECT (id,booking_id,type,description,amount,created_at,inspection_id,source_type), INSERT (id,booking_id,type,description,amount,source_type,source_id) ON public.charges TO resident_stay_update_executor;
-- UPDATE(updated_at) is required for a row lock; this function does not modify inspection history.
GRANT SELECT (id,booking_room_id,status,notes,completed_at,completed_by_id), INSERT (id,booking_room_id,status,created_at,updated_at), UPDATE (updated_at)
 ON public.room_inspections TO resident_stay_update_executor;
GRANT SELECT (inspection_id) ON public.inspection_items TO resident_stay_update_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
 ON public.audit_logs TO resident_stay_update_executor;

GRANT SELECT (id,booking_id,status) ON public.orders TO resident_stay_update_executor;
GRANT SELECT (order_id,unit_price,quantity,is_extra) ON public.order_items TO resident_stay_update_executor;
GRANT SELECT (booking_id,amount,status) ON public.payments TO resident_stay_update_executor;
GRANT SELECT (booking_id,amount) ON public.payment_refunds TO resident_stay_update_executor;

CREATE FUNCTION resident_ops.update_booking_stay(p_booking_id uuid,p_start date,p_end date,p_guest_count integer,p_price numeric,p_rooms jsonb,p_rafts jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid := nullif(v_claims->>'sub','')::uuid;
  v_epoch text := coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_status public."BookingStatus";
  v_start date;
  v_end date;
  v_group boolean;
  v_nights integer;
  v_previous_nights integer;
  v_previous_start date;
  v_previous_end date;
  v_closed timestamp;
  v_previous_count integer;
  v_previous_price numeric;
  v_amount numeric;
  v_old_package numeric;
  v_price numeric(10,2);
  v_package_description text;
  v_has_override boolean:=p_rooms IS NOT NULL OR p_rafts IS NOT NULL;
  v_conflict_rooms jsonb;
  v_conflict_rafts jsonb;
  v_keep_rooms jsonb;
  v_keep_rafts jsonb;
  v_charges jsonb;
  v_charge_total numeric;
  v_food_total numeric;
  v_net_paid numeric;
  v_pending numeric;
  v_refunds numeric;
  v_delta numeric;
  v_night_charge_count integer:=0;
  v_rows integer;
  v_room_ids uuid[];
  v_raft_ids uuid[];
  v_add_rooms uuid[];
  v_add_rafts uuid[];
  v_remove_rooms uuid[];
  v_remove_rafts uuid[];
  v_key text;
  v_item record;
  v_extra_count integer;
  v_total numeric;
  v_flag_changes integer:=0;
  v_result jsonb;
BEGIN
  IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims->>'is_anonymous','false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'Stay change is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code='booking.write';
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Stay change is not authorized' USING ERRCODE='42501'; END IF;
  IF p_booking_id IS NULL OR p_start IS NULL OR p_end IS NULL OR NOT isfinite(p_start) OR NOT isfinite(p_end) OR p_end<=p_start THEN
    RAISE EXCEPTION 'INVALID_DATES' USING ERRCODE='22023';
  END IF;
  -- Serialize same-booking financial, lifecycle and resource updates.
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
  SELECT status,check_in,check_out,tour_group_id IS NOT NULL,closed_at,guest_count,price_per_person
    INTO v_status,v_previous_start,v_previous_end,v_group,v_closed,v_previous_count,v_previous_price
    FROM public.bookings WHERE id=p_booking_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_closed IS NOT NULL OR v_status IN ('CHECKED_OUT','CANCELLED') THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;
  IF v_status='PENDING' AND p_start < (now() AT TIME ZONE 'Asia/Bangkok')::date THEN
    RAISE EXCEPTION 'CHECKIN_IN_PAST' USING ERRCODE='22023';
  END IF;
  IF v_group THEN
    IF p_guest_count IS NULL OR p_guest_count<1 OR p_price IS NULL OR p_price::text IN ('NaN','Infinity','-Infinity')
      OR p_price<0 OR round(p_price,2)*p_guest_count>99999999.99 THEN
      RAISE EXCEPTION 'PACKAGE_REQUIRED' USING ERRCODE='22023';
    END IF;
    v_price:=round(p_price,2);
    v_amount:=v_price*p_guest_count;
  END IF;
  v_start:=p_start; v_end:=p_end;
  v_previous_nights:=greatest(1,v_previous_end-v_previous_start);
  v_nights:=greatest(1,v_end-v_start);

  -- Omitted arrays retain their existing assignments/flags individually.
  IF p_rooms IS NULL THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',room_id,'isExtra',is_extra)),'[]'::jsonb) INTO p_rooms
      FROM public.booking_rooms WHERE booking_id=p_booking_id;
  END IF;
  IF p_rafts IS NULL THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',raft_id,'isExtra',is_extra)),'[]'::jsonb) INTO p_rafts
      FROM public.booking_rafts WHERE booking_id=p_booking_id;
  END IF;
  IF jsonb_typeof(p_rooms) IS DISTINCT FROM 'array' OR jsonb_typeof(p_rafts) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;
  IF EXISTS(SELECT 1 FROM (SELECT value FROM jsonb_array_elements(p_rooms) UNION ALL SELECT value FROM jsonb_array_elements(p_rafts)) x
       WHERE jsonb_typeof(value) IS DISTINCT FROM 'object' OR jsonb_typeof(value->'id') IS DISTINCT FROM 'string'
         OR jsonb_typeof(value->'isExtra') IS DISTINCT FROM 'boolean') THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;
  IF v_has_override AND jsonb_array_length(p_rooms)+jsonb_array_length(p_rafts)=0 THEN
    RAISE EXCEPTION 'RESOURCES_REQUIRED' USING ERRCODE='22023';
  END IF;
  SELECT coalesce(array_agg(id),'{}'::uuid[]) INTO v_room_ids FROM jsonb_to_recordset(p_rooms) x(id uuid,"isExtra" boolean);
  SELECT coalesce(array_agg(id),'{}'::uuid[]) INTO v_raft_ids FROM jsonb_to_recordset(p_rafts) x(id uuid,"isExtra" boolean);
  IF cardinality(v_room_ids)<>(SELECT count(DISTINCT id) FROM unnest(v_room_ids) id)
    OR cardinality(v_raft_ids)<>(SELECT count(DISTINCT id) FROM unnest(v_raft_ids) id) THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;
  FOR v_key IN SELECT key FROM (
    SELECT 'booking-room:'||id::text AS key FROM unnest(v_room_ids) id
    UNION SELECT 'booking-raft:'||id::text FROM unnest(v_raft_ids) id
    UNION SELECT 'booking-room:'||room_id::text FROM public.booking_rooms WHERE booking_id=p_booking_id
    UNION SELECT 'booking-raft:'||raft_id::text FROM public.booking_rafts WHERE booking_id=p_booking_id
  ) keys ORDER BY key LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(v_key,0));
  END LOOP;

  SELECT coalesce(array_agg(room_id),'{}'::uuid[]) INTO v_remove_rooms FROM public.booking_rooms
    WHERE booking_id=p_booking_id AND NOT(room_id=ANY(v_room_ids));
  SELECT coalesce(array_agg(raft_id),'{}'::uuid[]) INTO v_remove_rafts FROM public.booking_rafts
    WHERE booking_id=p_booking_id AND NOT(raft_id=ANY(v_raft_ids));
  SELECT coalesce(array_agg(x.resource_id),'{}'::uuid[]) INTO v_add_rooms FROM unnest(v_room_ids) x(resource_id)
    WHERE NOT EXISTS(SELECT 1 FROM public.booking_rooms br WHERE br.booking_id=p_booking_id AND br.room_id=x.resource_id);
  SELECT coalesce(array_agg(x.resource_id),'{}'::uuid[]) INTO v_add_rafts FROM unnest(v_raft_ids) x(resource_id)
    WHERE NOT EXISTS(SELECT 1 FROM public.booking_rafts br WHERE br.booking_id=p_booking_id AND br.raft_id=x.resource_id);
  IF (SELECT count(*) FROM public.rooms WHERE id=ANY(v_add_rooms))<>cardinality(v_add_rooms)
    OR (SELECT count(*) FROM public.rafts WHERE id=ANY(v_add_rafts))<>cardinality(v_add_rafts) THEN
    RAISE EXCEPTION 'NOT_FOUND_RESOURCE' USING ERRCODE='22023';
  END IF;
  IF EXISTS(SELECT 1 FROM public.rooms WHERE id=ANY(v_add_rooms) AND status NOT IN ('AVAILABLE','OCCUPIED','CLEANING')) THEN
    RAISE EXCEPTION 'ROOM_NOT_AVAILABLE' USING ERRCODE='22023';
  END IF;
  IF EXISTS(SELECT 1 FROM public.rafts WHERE id=ANY(v_add_rafts) AND status<>'AVAILABLE') THEN
    RAISE EXCEPTION 'RAFT_NOT_AVAILABLE' USING ERRCODE='22023';
  END IF;
  -- Check ALL desired resources for half-open overlap in the NEW window.
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',q.id,'number',q.number) ORDER BY q.number),'[]'::jsonb) INTO v_conflict_rooms
    FROM (SELECT DISTINCT r.id,r.number FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id
      JOIN public.rooms r ON r.id=br.room_id WHERE br.room_id=ANY(v_room_ids) AND b.id<>p_booking_id
      AND b.status IN ('PENDING','CONFIRMED','CHECKED_IN') AND b.check_in<v_end AND b.check_out>v_start) q;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',q.id,'name',q.name) ORDER BY q.name),'[]'::jsonb) INTO v_conflict_rafts
    FROM (SELECT DISTINCT r.id,r.name FROM public.booking_rafts br JOIN public.bookings b ON b.id=br.booking_id
      JOIN public.rafts r ON r.id=br.raft_id WHERE br.raft_id=ANY(v_raft_ids) AND b.id<>p_booking_id
      AND b.status IN ('PENDING','CONFIRMED','CHECKED_IN') AND b.check_in<v_end AND b.check_out>v_start) q;
  IF jsonb_array_length(v_conflict_rooms)+jsonb_array_length(v_conflict_rafts)>0 THEN
    IF v_has_override THEN
      IF jsonb_array_length(v_conflict_rooms)>0 THEN RAISE EXCEPTION 'ROOM_CONFLICT:%',v_conflict_rooms->0->>'number' USING ERRCODE='22023'; END IF;
      RAISE EXCEPTION 'RAFT_CONFLICT:%',v_conflict_rafts->0->>'name' USING ERRCODE='22023';
    END IF;
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'number',r.number,'isExtra',br.is_extra) ORDER BY r.number),'[]'::jsonb) INTO v_keep_rooms
      FROM public.booking_rooms br JOIN public.rooms r ON r.id=br.room_id WHERE br.booking_id=p_booking_id
      AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_conflict_rooms) c WHERE c->>'id'=r.id::text);
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',r.id,'name',r.name,'isExtra',br.is_extra) ORDER BY r.name),'[]'::jsonb) INTO v_keep_rafts
      FROM public.booking_rafts br JOIN public.rafts r ON r.id=br.raft_id WHERE br.booking_id=p_booking_id
      AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(v_conflict_rafts) c WHERE c->>'id'=r.id::text);
    RETURN jsonb_build_object('success',false,'code','RESOURCE_CONFLICT',
      'conflicts',jsonb_build_object('rooms',v_conflict_rooms,'rafts',v_conflict_rafts),
      'keepable',jsonb_build_object('rooms',v_keep_rooms,'rafts',v_keep_rafts));
  END IF;

  -- A removal may cascade into an empty PENDING inspection. Lock the parent
  -- assignment, then inspection before checking history, so concurrent
  -- FK inserts and inspection updates cannot be lost by that cascade.
  PERFORM br.id FROM public.booking_rooms br WHERE br.booking_id=p_booking_id AND br.room_id=ANY(v_remove_rooms) ORDER BY br.id FOR UPDATE;
  PERFORM ri.id FROM public.room_inspections ri JOIN public.booking_rooms br ON br.id=ri.booking_room_id
    WHERE br.booking_id=p_booking_id AND br.room_id=ANY(v_remove_rooms) ORDER BY ri.id FOR UPDATE OF ri;
  IF EXISTS(SELECT 1 FROM public.room_inspections ri JOIN public.booking_rooms br ON br.id=ri.booking_room_id
    WHERE br.booking_id=p_booking_id AND br.room_id=ANY(v_remove_rooms)
      AND (ri.status<>'PENDING' OR ri.notes IS NOT NULL OR ri.completed_at IS NOT NULL OR ri.completed_by_id IS NOT NULL
        OR EXISTS(SELECT 1 FROM public.inspection_items ii WHERE ii.inspection_id=ri.id)
        OR EXISTS(SELECT 1 FROM public.charges c WHERE c.inspection_id=ri.id))) THEN
    RAISE EXCEPTION 'INSPECTION_HISTORY' USING ERRCODE='22023';
  END IF;

  -- Keep the financial ledger append-only: use saved assignment rate for
  -- removals and group flag adjustments; use the current catalog for additions.
  INSERT INTO public.charges(id,booking_id,type,description,amount)
    SELECT gen_random_uuid(),p_booking_id,'ROOM','เลื่อนวัน ลบห้อง '||r.number,-br.rate*v_previous_nights
    FROM public.booking_rooms br JOIN public.rooms r ON r.id=br.room_id
    WHERE br.booking_id=p_booking_id AND br.room_id=ANY(v_remove_rooms) AND (NOT v_group OR br.is_extra) AND br.rate>0;
  GET DIAGNOSTICS v_rows=ROW_COUNT; v_night_charge_count:=v_night_charge_count+v_rows;
  INSERT INTO public.charges(id,booking_id,type,description,amount)
    SELECT gen_random_uuid(),p_booking_id,'RAFT','เลื่อนวัน ลบแพ '||r.name,-br.rate*v_previous_nights
    FROM public.booking_rafts br JOIN public.rafts r ON r.id=br.raft_id
    WHERE br.booking_id=p_booking_id AND br.raft_id=ANY(v_remove_rafts) AND (NOT v_group OR br.is_extra) AND br.rate>0;
  GET DIAGNOSTICS v_rows=ROW_COUNT; v_night_charge_count:=v_night_charge_count+v_rows;
  DELETE FROM public.booking_rooms WHERE booking_id=p_booking_id AND room_id=ANY(v_remove_rooms);
  DELETE FROM public.booking_rafts WHERE booking_id=p_booking_id AND raft_id=ANY(v_remove_rafts);
  IF v_status='CHECKED_IN' THEN
    UPDATE public.rooms r SET status='AVAILABLE',updated_at=now()
    WHERE r.id=ANY(v_remove_rooms) AND r.status='OCCUPIED'
      AND NOT EXISTS(SELECT 1 FROM public.booking_rooms br JOIN public.bookings b ON b.id=br.booking_id
        WHERE br.room_id=r.id AND b.id<>p_booking_id AND b.status='CHECKED_IN');
  END IF;

  FOR v_item IN SELECT br.id,br.rate,br.is_extra,r.number AS label,x."isExtra" AS next_extra FROM public.booking_rooms br
    JOIN public.rooms r ON r.id=br.room_id JOIN jsonb_to_recordset(p_rooms) x(id uuid,"isExtra" boolean) ON r.id=x.id
    WHERE br.booking_id=p_booking_id
  LOOP
    -- Compute new billed nights minus OLD billed nights even if the group flag changes.
    v_delta:=v_item.rate*(CASE WHEN NOT v_group OR v_item.next_extra THEN v_nights ELSE 0 END
      - CASE WHEN NOT v_group OR v_item.is_extra THEN v_previous_nights ELSE 0 END);
    IF v_group AND v_item.is_extra IS DISTINCT FROM v_item.next_extra THEN
      UPDATE public.booking_rooms SET is_extra=v_item.next_extra WHERE id=v_item.id AND booking_id=p_booking_id;
      v_flag_changes:=v_flag_changes+1;
    END IF;
    IF v_delta<>0 THEN
      INSERT INTO public.charges(id,booking_id,type,description,amount)
        VALUES(gen_random_uuid(),p_booking_id,'ROOM','ปรับวันเข้าพัก ห้อง '||v_item.label||' · '||
          v_previous_nights||' → '||v_nights||' คืน',v_delta);
      v_night_charge_count:=v_night_charge_count+1;
    END IF;
  END LOOP;
  FOR v_item IN SELECT br.id,br.rate,br.is_extra,r.name AS label,x."isExtra" AS next_extra FROM public.booking_rafts br
    JOIN public.rafts r ON r.id=br.raft_id JOIN jsonb_to_recordset(p_rafts) x(id uuid,"isExtra" boolean) ON r.id=x.id
    WHERE br.booking_id=p_booking_id
  LOOP
    -- Compute new billed nights minus OLD billed nights even if the group flag changes.
    v_delta:=v_item.rate*(CASE WHEN NOT v_group OR v_item.next_extra THEN v_nights ELSE 0 END
      - CASE WHEN NOT v_group OR v_item.is_extra THEN v_previous_nights ELSE 0 END);
    IF v_group AND v_item.is_extra IS DISTINCT FROM v_item.next_extra THEN
      UPDATE public.booking_rafts SET is_extra=v_item.next_extra WHERE id=v_item.id AND booking_id=p_booking_id;
      v_flag_changes:=v_flag_changes+1;
    END IF;
    IF v_delta<>0 THEN
      INSERT INTO public.charges(id,booking_id,type,description,amount)
        VALUES(gen_random_uuid(),p_booking_id,'RAFT','ปรับวันเข้าพัก แพ '||v_item.label||' · '||
          v_previous_nights||' → '||v_nights||' คืน',v_delta);
      v_night_charge_count:=v_night_charge_count+1;
    END IF;
  END LOOP;
  INSERT INTO public.booking_rooms(id,booking_id,room_id,rate,is_extra)
    SELECT gen_random_uuid(),p_booking_id,r.id,t.base_price,NOT v_group OR x."isExtra"
    FROM public.rooms r JOIN public.room_types t ON t.id=r.room_type_id
    JOIN jsonb_to_recordset(p_rooms) x(id uuid,"isExtra" boolean) ON r.id=x.id WHERE r.id=ANY(v_add_rooms);
  SELECT count(*),sum(rate)*v_nights INTO v_extra_count,v_total FROM public.booking_rooms
    WHERE booking_id=p_booking_id AND room_id=ANY(v_add_rooms) AND is_extra;
  IF v_extra_count>0 THEN
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      VALUES(gen_random_uuid(),p_booking_id,'ROOM','เลื่อนวัน เพิ่มห้อง '||v_extra_count||' ห้อง · '||v_nights||' คืน',v_total);
    v_night_charge_count:=v_night_charge_count+1;
  END IF;
  IF v_status='CHECKED_IN' THEN
    UPDATE public.rooms SET status='OCCUPIED',updated_at=now() WHERE id=ANY(v_add_rooms);
    INSERT INTO public.room_inspections(id,booking_room_id,status,created_at,updated_at)
      SELECT gen_random_uuid(),id,'PENDING',now(),now() FROM public.booking_rooms
      WHERE booking_id=p_booking_id AND room_id=ANY(v_add_rooms);
  END IF;
  INSERT INTO public.booking_rafts(id,booking_id,raft_id,rate,is_extra)
    SELECT gen_random_uuid(),p_booking_id,r.id,r.base_price,NOT v_group OR x."isExtra"
    FROM public.rafts r JOIN jsonb_to_recordset(p_rafts) x(id uuid,"isExtra" boolean) ON r.id=x.id WHERE r.id=ANY(v_add_rafts);
  SELECT count(*),sum(rate)*v_nights INTO v_extra_count,v_total FROM public.booking_rafts
    WHERE booking_id=p_booking_id AND raft_id=ANY(v_add_rafts) AND is_extra;
  IF v_extra_count>0 THEN
    INSERT INTO public.charges(id,booking_id,type,description,amount)
      VALUES(gen_random_uuid(),p_booking_id,'RAFT','เลื่อนวัน เพิ่มแพ '||v_extra_count||' หลัง · '||v_nights||' คืน',v_total);
    v_night_charge_count:=v_night_charge_count+1;
  END IF;

  UPDATE public.bookings SET check_in=v_start,check_out=v_end,updated_at=now(),
    guest_count=CASE WHEN v_group THEN p_guest_count ELSE guest_count END,
    price_per_person=CASE WHEN v_group THEN v_price ELSE price_per_person END
    WHERE id=p_booking_id;

  IF v_group THEN
    -- Preserve historical charge rows. The original package line plus tagged
    -- adjustments remains equal to the negotiated total. Other charges are untouched.
    v_package_description:='ราคาเหมากลุ่ม '||p_guest_count||' คน × ฿'||trim_scale(v_price)::text;
    SELECT amount INTO v_old_package FROM public.charges WHERE booking_id=p_booking_id AND type='OTHER'
      AND description LIKE 'ราคาเหมากลุ่ม %' AND inspection_id IS NULL
      ORDER BY created_at,id LIMIT 1;
    IF NOT FOUND THEN
      INSERT INTO public.charges(id,booking_id,type,description,amount)
        VALUES(gen_random_uuid(),p_booking_id,'OTHER',v_package_description,v_amount);
    ELSE
      SELECT v_old_package+coalesce(sum(amount),0) INTO v_old_package FROM public.charges
        WHERE booking_id=p_booking_id AND type='OTHER' AND source_type='BOOKING_STAY_PACKAGE_ADJUSTMENT';
      IF v_amount<>v_old_package THEN
        INSERT INTO public.charges(id,booking_id,type,description,amount,source_type,source_id)
          VALUES(gen_random_uuid(),p_booking_id,'OTHER','ปรับ'||v_package_description,v_amount-v_old_package,
            'BOOKING_STAY_PACKAGE_ADJUSTMENT',gen_random_uuid()::text);
      END IF;
    END IF;
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'type',type,'title',description,'price',amount) ORDER BY created_at,id),'[]'::jsonb),
    coalesce(sum(amount),0) INTO v_charges,v_charge_total FROM public.charges WHERE booking_id=p_booking_id;
  SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food_total FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
    WHERE o.booking_id=p_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
  SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED')),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED'),0),
    coalesce(sum(amount) FILTER(WHERE status IN ('PENDING_VERIFICATION','AWAITING_PAYMENT')),0)
    INTO v_net_paid,v_pending FROM public.payments WHERE booking_id=p_booking_id;
  SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
  v_net_paid:=v_net_paid-v_refunds;
  v_result:=jsonb_build_object('success',true,'checkIn',v_start,'checkOut',v_end,'nights',v_nights,'deltaNights',v_nights-v_previous_nights,
    'guestCount',CASE WHEN v_group THEN p_guest_count ELSE NULL END,'pricePerPerson',v_price,'amount',v_amount,'charges',v_charges,
    'totals',jsonb_build_object('charges',v_charge_total,'orders',v_food_total,'paid',v_net_paid,'pending',v_pending,
      'grand',v_charge_total+v_food_total,'outstanding',greatest(0,v_charge_total+v_food_total-v_net_paid)));
  INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
    VALUES(v_actor_id,v_auth_id,'BOOKING_STAY_UPDATED','BOOKING',p_booking_id::text,
      jsonb_build_object('checkIn',v_start,'checkOut',v_end,'previousCheckIn',v_previous_start,'previousCheckOut',v_previous_end,
        'previousNights',v_previous_nights,'nextNights',v_nights,'deltaNights',v_nights-v_previous_nights,
        'guestCount',CASE WHEN v_group THEN p_guest_count ELSE NULL END,'pricePerPerson',v_price,
        'previousGuestCount',v_previous_count,'previousPricePerPerson',v_previous_price,
        'nightChargeCount',v_night_charge_count,'replacedResources',v_has_override,'pricingFlagChanges',v_flag_changes,
        'removedRooms',cardinality(v_remove_rooms),'addedRooms',cardinality(v_add_rooms),
        'removedRafts',cardinality(v_remove_rafts),'addedRafts',cardinality(v_add_rafts)));
  RETURN v_result;
END;
$fn$;
GRANT resident_stay_update_executor TO CURRENT_USER WITH SET TRUE;
ALTER FUNCTION resident_ops.update_booking_stay(uuid,date,date,integer,numeric,jsonb,jsonb) OWNER TO resident_stay_update_executor;
REVOKE SET OPTION FOR resident_stay_update_executor FROM CURRENT_USER;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_stay_update_executor;
REVOKE ALL ON FUNCTION resident_ops.update_booking_stay(uuid,date,date,integer,numeric,jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.update_booking_stay(uuid,date,date,integer,numeric,jsonb,jsonb) TO authenticated;

CREATE FUNCTION public.resident_update_booking_stay(p_booking_id uuid,p_start date,p_end date,p_guest_count integer,p_price numeric,p_rooms jsonb,p_rafts jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path = '' AS $fn$
DECLARE v_uid uuid:=auth.uid();
BEGIN
  IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN
    RAISE EXCEPTION 'Stay change is not authorized' USING ERRCODE='42501';
  END IF;
  RETURN resident_ops.update_booking_stay(p_booking_id,p_start,p_end,p_guest_count,p_price,p_rooms,p_rafts);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_update_booking_stay(uuid,date,date,integer,numeric,jsonb,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_update_booking_stay(uuid,date,date,integer,numeric,jsonb,jsonb) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
