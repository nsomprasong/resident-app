-- Atomic QR request creation. Does not receive money or modify older records.
BEGIN;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS promptpay_account_version timestamp(3);
CREATE ROLE resident_promptpay_create_executor NOLOGIN NOINHERIT NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS;
GRANT USAGE ON SCHEMA public,resident_ops TO resident_promptpay_create_executor;
GRANT CREATE ON SCHEMA resident_ops TO resident_promptpay_create_executor;
GRANT SELECT (id,auth_user_id,role_id,is_active,must_reset_password,session_epoch)
  ON public.employees TO resident_promptpay_create_executor;
GRANT SELECT (id,is_active) ON public.roles TO resident_promptpay_create_executor;
GRANT SELECT (role_id,permission_id) ON public.role_permissions TO resident_promptpay_create_executor;
GRANT SELECT (id,code) ON public.permissions TO resident_promptpay_create_executor;
CREATE POLICY resident_promptpay_create_actor_lookup ON public.employees FOR SELECT TO resident_promptpay_create_executor
  USING (auth_user_id=(SELECT nullif(nullif(current_setting('request.jwt.claims',true),'')::jsonb->>'sub','')::uuid));
GRANT SELECT (id,status,closed_at) ON public.bookings TO resident_promptpay_create_executor;
GRANT SELECT (id,id_type,identifier,account_name,is_active,updated_at) ON public.promptpay_accounts TO resident_promptpay_create_executor;
GRANT SELECT (id,booking_id,amount,status,method,purpose,note,created_by_id,promptpay_account_id,promptpay_account_version,
    payment_number,currency,reference,promptpay_account_name_snapshot,promptpay_identifier_masked,created_at),
  INSERT (id,booking_id,amount,method,purpose,status,note,created_by_id,promptpay_account_id,promptpay_account_version,
    payment_number,currency,reference,promptpay_account_name_snapshot,promptpay_identifier_masked,created_at,updated_at)
  ON public.payments TO resident_promptpay_create_executor;
GRANT SELECT (booking_id,amount,payment_id) ON public.payment_refunds TO resident_promptpay_create_executor;
GRANT SELECT (booking_id,amount) ON public.charges TO resident_promptpay_create_executor;
GRANT SELECT (id,booking_id,status) ON public.orders TO resident_promptpay_create_executor;
GRANT SELECT (order_id,unit_price,quantity,is_extra) ON public.order_items TO resident_promptpay_create_executor;
GRANT INSERT (id,payment_id,from_status,to_status,actor_id) ON public.payment_status_history TO resident_promptpay_create_executor;
GRANT INSERT (actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata) ON public.audit_logs TO resident_promptpay_create_executor;

CREATE FUNCTION resident_ops.create_promptpay_requests(p_booking_id uuid,p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path='' AS $fn$
DECLARE
  v_claims jsonb := coalesce(nullif(current_setting('request.jwt.claims',true),''),'{}')::jsonb;
  v_auth_id uuid := nullif(v_claims->>'sub','')::uuid;
  v_epoch text := coalesce(v_claims->'app_metadata'->>'session_epoch','0');
  v_actor_id uuid;
  v_status public."BookingStatus";
  v_closed timestamp;
  v_line jsonb; v_lines jsonb:='[]'::jsonb;
  v_account record; v_existing record; v_row record;
  v_id uuid; v_account_id uuid; v_amount numeric; v_purpose public."PaymentPurpose"; v_note text;
  v_mask text; v_normal text; v_local text;
  v_paid numeric; v_reserved numeric; v_charges numeric; v_food numeric; v_refunds numeric;
  v_total numeric:=0; v_count integer; v_replays integer:=0; v_full integer:=0;
  v_results jsonb:='[]'::jsonb; v_number text; v_reference text; v_now timestamp;
BEGIN
  IF v_auth_id IS NULL OR v_claims->>'role' IS DISTINCT FROM 'authenticated'
    OR coalesce(v_claims->>'is_anonymous','false') <> 'false' OR v_epoch !~ '^[0-9]{1,10}$' THEN
    RAISE EXCEPTION 'QR creation is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT e.id INTO v_actor_id FROM public.employees e JOIN public.roles r ON r.id=e.role_id
    JOIN public.role_permissions rp ON rp.role_id=r.id JOIN public.permissions p ON p.id=rp.permission_id
    WHERE e.auth_user_id=v_auth_id AND e.is_active AND NOT e.must_reset_password
      AND e.session_epoch=v_epoch::bigint AND r.is_active AND p.code IN ('payment.create','payment.collect');
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'QR creation is not authorized' USING ERRCODE='42501'; END IF;
  IF p_booking_id IS NULL OR jsonb_typeof(p_lines) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  v_count:=jsonb_array_length(p_lines);
  IF v_count<1 OR v_count>20 THEN RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('booking-financial:'||p_booking_id::text,0));
  SELECT status,closed_at INTO v_status,v_closed FROM public.bookings WHERE id=p_booking_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'NOT_FOUND' USING ERRCODE='P0002'; END IF;
  IF v_status='CANCELLED' THEN RAISE EXCEPTION 'CANCELLED' USING ERRCODE='22023'; END IF;
  IF v_closed IS NOT NULL THEN RAISE EXCEPTION 'BOOKING_CLOSED' USING ERRCODE='22023'; END IF;

  -- Canonicalize/validate all requests before inserting anything. Replay is all-or-none.
  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    IF jsonb_typeof(v_line) IS DISTINCT FROM 'object' OR jsonb_typeof(v_line->'amount') IS DISTINCT FROM 'number'
      OR coalesce(v_line->>'accountId','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      OR coalesce(v_line->>'purpose','') NOT IN ('DEPOSIT','PARTIAL','FULL','OTHER')
      OR (v_line ? 'requestId' AND v_line->>'requestId' IS NOT NULL AND v_line->>'requestId' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
      OR (v_line ? 'note' AND jsonb_typeof(v_line->'note') NOT IN ('string','null')) THEN
      RAISE EXCEPTION 'INVALID_INPUT' USING ERRCODE='22023';
    END IF;
    v_id:=coalesce((v_line->>'requestId')::uuid,gen_random_uuid()); v_account_id:=(v_line->>'accountId')::uuid;
    v_amount:=(v_line->>'amount')::numeric; v_purpose:=(v_line->>'purpose')::public."PaymentPurpose";
    v_note:=nullif(btrim(v_line->>'note'),'');
    IF v_amount<=0 OR v_amount>99999999.99 OR v_amount<>round(v_amount,2) OR length(v_note)>1000 THEN RAISE EXCEPTION 'INVALID_AMOUNT' USING ERRCODE='22023'; END IF;
    IF EXISTS(SELECT 1 FROM jsonb_array_elements(v_lines) l WHERE l->>'id'=v_id::text OR l->>'accountId'=v_account_id::text) THEN
      RAISE EXCEPTION 'DUPLICATE_LINE' USING ERRCODE='22023';
    END IF;
    SELECT id,id_type,identifier,account_name,updated_at INTO v_account FROM public.promptpay_accounts WHERE id=v_account_id AND is_active;
    IF NOT FOUND THEN RAISE EXCEPTION 'ACCOUNT_NOT_FOUND' USING ERRCODE='P0002'; END IF;
    v_normal:=regexp_replace(v_account.identifier,'[[:space:]-]','','g');
    v_local:=CASE WHEN substr(v_normal,1,2)='66' THEN '0'||substr(v_normal,3) ELSE v_normal END;
    IF v_account.id_type='PHONE' AND v_local ~ '^0[0-9]{8,9}$' THEN
      v_mask:=left(v_local,3)||'-XXX-'||right(v_local,4);
    ELSIF v_account.id_type='NATIONAL_ID_OR_TAX_ID' AND v_normal ~ '^[0-9]{13}$' THEN
      v_mask:=left(v_normal,1)||'-XXXX-XXXXX-'||right(v_normal,2);
    ELSIF v_account.id_type='EWALLET' AND v_normal ~ '^[0-9]{15}$' THEN
      v_mask:=left(v_normal,4)||'…'||right(v_normal,4);
    ELSE RAISE EXCEPTION 'INVALID_IDENTIFIER' USING ERRCODE='22023';
    END IF;
    SELECT id,booking_id,amount,status,method,purpose,note,created_by_id,promptpay_account_id,promptpay_account_version,
      payment_number,currency,reference,promptpay_account_name_snapshot,promptpay_identifier_masked,created_at
      INTO v_existing FROM public.payments WHERE id=v_id;
    IF FOUND THEN
      IF v_existing.booking_id IS DISTINCT FROM p_booking_id OR v_existing.created_by_id IS DISTINCT FROM v_actor_id
       OR v_existing.amount IS DISTINCT FROM v_amount OR v_existing.method<>'PROMPTPAY_QR' OR v_existing.status<>'AWAITING_PAYMENT'
       OR v_existing.purpose IS DISTINCT FROM v_purpose OR v_existing.note IS DISTINCT FROM v_note
       OR v_existing.promptpay_account_id IS DISTINCT FROM v_account_id THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END IF;
      IF v_existing.promptpay_account_version IS DISTINCT FROM v_account.updated_at
       OR v_existing.promptpay_account_name_snapshot IS DISTINCT FROM v_account.account_name
       OR v_existing.promptpay_identifier_masked IS DISTINCT FROM v_mask THEN RAISE EXCEPTION 'ACCOUNT_CHANGED' USING ERRCODE='22023'; END IF;
      v_replays:=v_replays+1;
    END IF;
    v_total:=v_total+v_amount; IF v_purpose='FULL' THEN v_full:=v_full+1; END IF;
    v_lines:=v_lines||jsonb_build_array(jsonb_build_object('id',v_id,'accountId',v_account_id,'amount',v_amount,
      'purpose',v_purpose,'note',v_note,'accountVersion',v_account.updated_at,'accountName',v_account.account_name,'mask',v_mask));
  END LOOP;
  IF v_replays<>0 AND v_replays<>v_count THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END IF;

  IF v_replays=0 THEN
    SELECT coalesce(sum(amount),0) INTO v_charges FROM public.charges WHERE booking_id=p_booking_id;
    SELECT coalesce(sum(oi.unit_price*oi.quantity),0) INTO v_food FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
      WHERE o.booking_id=p_booking_id AND o.status<>'CANCELLED' AND oi.is_extra;
    WITH ledger AS (
      SELECT p.amount,p.status,EXISTS(SELECT 1 FROM public.payment_refunds r WHERE r.payment_id=p.id AND r.booking_id=p_booking_id) AS linked
      FROM public.payments p WHERE p.booking_id=p_booking_id
    ) SELECT coalesce(sum(amount) FILTER(WHERE status IN ('PAID','VERIFIED','PARTIALLY_REFUNDED') OR (status='REFUNDED' AND linked)),0)
      -coalesce(sum(amount) FILTER(WHERE status='REFUNDED' AND NOT linked),0),
      coalesce(sum(amount) FILTER(WHERE status IN ('AWAITING_PAYMENT','PENDING_VERIFICATION')),0)
      INTO v_paid,v_reserved FROM ledger;
    SELECT coalesce(sum(amount),0) INTO v_refunds FROM public.payment_refunds WHERE booking_id=p_booking_id;
    v_paid:=v_paid-v_refunds;
    IF v_charges+v_food-v_paid<=0 THEN RAISE EXCEPTION 'ALREADY_PAID' USING ERRCODE='22023'; END IF;
    IF v_total>v_charges+v_food-v_paid THEN RAISE EXCEPTION 'OVERPAY' USING ERRCODE='22023'; END IF;
    IF v_total>greatest(0,v_charges+v_food-v_paid-v_reserved) THEN RAISE EXCEPTION 'PAYMENT_RESERVED' USING ERRCODE='22023'; END IF;
    IF v_full>0 AND (v_count<>1 OR v_total<>v_charges+v_food-v_paid) THEN RAISE EXCEPTION 'INVALID_FULL_AMOUNT' USING ERRCODE='22023'; END IF;
    FOR v_line IN SELECT value FROM jsonb_array_elements(v_lines) LOOP
      v_id:=(v_line->>'id')::uuid; v_account_id:=(v_line->>'accountId')::uuid; v_amount:=(v_line->>'amount')::numeric;
      v_purpose:=(v_line->>'purpose')::public."PaymentPurpose"; v_note:=v_line->>'note';
      -- UUID suffix avoids collisions without changing existing PP prefix/receipt history.
      v_now:=now() AT TIME ZONE 'UTC';
      v_number:='PP'||to_char(v_now,'YYYYMMDD')||'-'||replace(v_id::text,'-','');
      v_reference:=CASE v_purpose WHEN 'DEPOSIT' THEN 'มัดจำพร้อมเพย์' WHEN 'FULL' THEN 'ชำระเต็มจำนวนพร้อมเพย์' ELSE 'ชำระบางส่วนพร้อมเพย์' END;
      BEGIN
        INSERT INTO public.payments(id,booking_id,amount,method,purpose,status,note,created_by_id,promptpay_account_id,promptpay_account_version,
          payment_number,currency,reference,promptpay_account_name_snapshot,promptpay_identifier_masked,created_at,updated_at)
        VALUES(v_id,p_booking_id,v_amount,'PROMPTPAY_QR',v_purpose,'AWAITING_PAYMENT',v_note,v_actor_id,v_account_id,(v_line->>'accountVersion')::timestamp,
          v_number,'THB',v_reference,v_line->>'accountName',v_line->>'mask',v_now,v_now);
      EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'REQUEST_CONFLICT' USING ERRCODE='22023'; END;
      INSERT INTO public.payment_status_history(id,payment_id,from_status,to_status,actor_id)
        VALUES(gen_random_uuid(),v_id,NULL,'AWAITING_PAYMENT',v_actor_id);
      INSERT INTO public.audit_logs(actor_employee_id,actor_auth_user_id,action,entity_type,entity_id,metadata)
        VALUES(v_actor_id,v_auth_id,'PROMPTPAY_PAYMENT_CREATED','PAYMENT',v_id::text,
          jsonb_build_object('bookingId',p_booking_id,'amount',v_amount,'purpose',v_purpose,'promptpayAccountId',v_account_id));
    END LOOP;
  END IF;
  FOR v_line IN SELECT value FROM jsonb_array_elements(v_lines) LOOP
    SELECT id,payment_number,amount,currency,method,purpose,status,reference,note,promptpay_account_name_snapshot,promptpay_identifier_masked,
      created_at,promptpay_account_version,promptpay_account_id INTO STRICT v_row FROM public.payments WHERE id=(v_line->>'id')::uuid;
    v_results:=v_results||jsonb_build_array(jsonb_build_object('accountId',v_row.promptpay_account_id,'accountVersion',v_row.promptpay_account_version AT TIME ZONE 'UTC',
      'payment',jsonb_build_object('id',v_row.id,'paymentNumber',v_row.payment_number,'amount',v_row.amount,'currency',v_row.currency,
       'method',v_row.method,'purpose',v_row.purpose,'status',v_row.status,'reference',v_row.reference,'note',v_row.note,
       'paidAt',NULL,'submittedAt',NULL,'verifiedAt',NULL,'promptpayAccountNameSnapshot',v_row.promptpay_account_name_snapshot,
       'promptpayIdentifierMasked',v_row.promptpay_identifier_masked,'hasSlip',false,'createdAt',v_row.created_at AT TIME ZONE 'UTC')));
  END LOOP;
  RETURN v_results;
END;
$fn$;
GRANT resident_promptpay_create_executor TO CURRENT_USER WITH SET TRUE, INHERIT TRUE;
ALTER FUNCTION resident_ops.create_promptpay_requests(uuid,jsonb) OWNER TO resident_promptpay_create_executor;
REVOKE CREATE ON SCHEMA resident_ops FROM resident_promptpay_create_executor;
REVOKE ALL ON FUNCTION resident_ops.create_promptpay_requests(uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION resident_ops.create_promptpay_requests(uuid,jsonb) TO authenticated;

CREATE FUNCTION public.resident_create_promptpay_requests(p_booking_id uuid,p_lines jsonb)
RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path='' AS $fn$
DECLARE v_uid uuid:=auth.uid();
BEGIN
 IF v_uid IS NULL OR v_uid::text IS DISTINCT FROM auth.jwt()->>'sub' THEN RAISE EXCEPTION 'QR creation is not authorized' USING ERRCODE='42501'; END IF;
 RETURN resident_ops.create_promptpay_requests(p_booking_id,p_lines);
END;
$fn$;
REVOKE ALL ON FUNCTION public.resident_create_promptpay_requests(uuid,jsonb) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.resident_create_promptpay_requests(uuid,jsonb) TO authenticated;
REVOKE resident_promptpay_create_executor FROM CURRENT_USER;
NOTIFY pgrst,'reload schema';
COMMIT;
