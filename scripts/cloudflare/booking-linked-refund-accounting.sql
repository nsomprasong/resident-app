-- Correct accounting of linked fully refunded receipts in existing operation boundaries.
-- No new mutation privileges; only read the receipt/refund relationship.
BEGIN;
DO $authority$
DECLARE v_role text;
BEGIN
 IF NOT has_schema_privilege(current_user,'resident_ops','CREATE') THEN
   RAISE EXCEPTION 'Existing schema authority required; do not grant new authority';
 END IF;
 FOREACH v_role IN ARRAY ARRAY['resident_payment_collect_executor','resident_booking_close_executor','resident_stay_update_executor'] LOOP
   IF NOT pg_has_role(current_user,v_role,'USAGE') OR has_schema_privilege(v_role,'resident_ops','CREATE')
      OR EXISTS(SELECT 1 FROM pg_roles WHERE rolname=v_role AND (rolcanlogin OR rolbypassrls)) THEN
     RAISE EXCEPTION 'Existing restricted owner authority required for %',v_role;
   END IF;
 END LOOP;
END $authority$;
-- Abort if a boundary was changed independently since the verified migration.
DO $guard$ BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid='resident_ops.collect_booking_payment(uuid,numeric,text,uuid,text,uuid)'::regprocedure
   AND md5(prosrc)='e3cb7d9ca0c0860303b660444d5e0dc9' AND pg_get_userbyid(proowner)='resident_payment_collect_executor' AND prosecdef) THEN
   RAISE EXCEPTION 'Unexpected existing collect_booking_payment definition';
 END IF;
END $guard$;
GRANT SELECT (payment_id) ON public.payment_refunds TO resident_payment_collect_executor;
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
    coalesce(sum(amount) FILTER(WHERE status='PENDING_VERIFICATION'),0),
    count(*) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked))+1
    INTO v_paid,v_submitted,v_installment FROM ledger;
  SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
  v_paid:=v_paid-v_refunds;
  v_outstanding:=greatest(0,v_charge_total+v_all_food-v_paid);
  IF v_outstanding<=0 THEN RAISE EXCEPTION 'ALREADY_PAID' USING ERRCODE='22023'; END IF;
  IF p_amount>v_outstanding THEN RAISE EXCEPTION 'OVERPAY' USING ERRCODE='22023'; END IF;
  -- Submitted slips may already represent received money. Do not take manual
  -- payment for the same amount while they await verification.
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
-- Abort if a boundary was changed independently since the verified migration.
DO $guard$ BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid='resident_ops.close_booking_job(uuid)'::regprocedure
   AND md5(prosrc)='77c9dfc4d88babc059ce3af078889709' AND pg_get_userbyid(proowner)='resident_booking_close_executor' AND prosecdef) THEN
   RAISE EXCEPTION 'Unexpected existing close_booking_job definition';
 END IF;
END $guard$;
GRANT SELECT (id) ON public.payments TO resident_booking_close_executor;
GRANT SELECT (payment_id) ON public.payment_refunds TO resident_booking_close_executor;
CREATE OR REPLACE FUNCTION resident_ops.close_booking_job(p_booking_id uuid)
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
  WITH ledger AS (
    SELECT p.amount,p.status,EXISTS(
      SELECT 1 FROM public.payment_refunds r
      WHERE r.payment_id=p.id AND r.booking_id=p_booking_id
    ) AS linked
    FROM public.payments p WHERE p.booking_id=p_booking_id
  )
  SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
    count(*) FILTER(WHERE status='PENDING_VERIFICATION')
    INTO v_paid,v_submitted FROM ledger;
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
-- Abort if a boundary was changed independently since the verified migration.
DO $guard$ BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid='resident_ops.update_booking_stay(uuid,date,date,integer,numeric,jsonb,jsonb)'::regprocedure
   AND md5(prosrc)='ac2ab5c8ba4359a18578c7dfd98feddd' AND pg_get_userbyid(proowner)='resident_stay_update_executor' AND prosecdef) THEN
   RAISE EXCEPTION 'Unexpected existing update_booking_stay definition';
 END IF;
END $guard$;
GRANT SELECT (id) ON public.payments TO resident_stay_update_executor;
GRANT SELECT (payment_id) ON public.payment_refunds TO resident_stay_update_executor;
CREATE OR REPLACE FUNCTION resident_ops.update_booking_stay(p_booking_id uuid,p_start date,p_end date,p_guest_count integer,p_price numeric,p_rooms jsonb,p_rafts jsonb)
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
  WITH ledger AS (
    SELECT p.amount,p.status,EXISTS(
      SELECT 1 FROM public.payment_refunds r
      WHERE r.payment_id=p.id AND r.booking_id=p_booking_id
    ) AS linked
    FROM public.payments p WHERE p.booking_id=p_booking_id
  )
  SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
    -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
    coalesce(sum(amount) FILTER(WHERE status IN ('PENDING_VERIFICATION','AWAITING_PAYMENT')),0)
    INTO v_net_paid,v_pending FROM ledger;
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
NOTIFY pgrst,'reload schema';
COMMIT;
