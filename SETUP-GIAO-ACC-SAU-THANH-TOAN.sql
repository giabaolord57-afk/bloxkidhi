-- Account delivery for legitimately transferable accounts.
-- Apply only after reviewing on a test database and configuring an authorized admin.
BEGIN;
ALTER TABLE public.orders ADD COLUMN IF NOT EXISTS inventory_account_id uuid REFERENCES public.acc_inventory(id) ON DELETE RESTRICT;
CREATE UNIQUE INDEX IF NOT EXISTS orders_one_active_inventory_account
ON public.orders(inventory_account_id) WHERE inventory_account_id IS NOT NULL AND status <> 'Từ chối';

CREATE TABLE IF NOT EXISTS public.acc_deliveries (
  order_id uuid PRIMARY KEY REFERENCES public.orders(id) ON DELETE RESTRICT,
  order_code text NOT NULL UNIQUE,
  account_id uuid NOT NULL UNIQUE REFERENCES public.acc_inventory(id) ON DELETE RESTRICT,
  buyer_id uuid NOT NULL,
  login_info text NOT NULL,
  delivered_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.acc_deliveries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.acc_deliveries FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.acc_deliveries TO authenticated;
DROP POLICY IF EXISTS own_account_delivery ON public.acc_deliveries;
CREATE POLICY own_account_delivery ON public.acc_deliveries FOR SELECT TO authenticated
USING ((SELECT auth.uid()) = buyer_id);

CREATE OR REPLACE FUNCTION public.place_inventory_account_order(p_account_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  u uuid := auth.uid();
  a record;
  v_id uuid;
  v_code text;
  v_token text;
  v_lines jsonb;
BEGIN
  IF u IS NULL THEN RAISE EXCEPTION 'Cần đăng nhập'; END IF;
  SELECT i.id,i.code,i.name,coalesce(i.price,c.price) AS price,c.name AS category
  INTO a FROM public.acc_inventory i JOIN public.acc_categories c ON c.id=i.category_id
  WHERE i.id=p_account_id AND i.active AND NOT i.sold AND c.active FOR UPDATE OF i;
  IF NOT FOUND THEN RAISE EXCEPTION 'Acc không còn khả dụng'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.acc_credentials s WHERE s.account_id=a.id AND length(trim(s.login_info))>0)
    THEN RAISE EXCEPTION 'Acc chưa sẵn sàng giao'; END IF;
  IF EXISTS(SELECT 1 FROM public.orders o WHERE o.inventory_account_id=a.id AND o.status<>'Từ chối')
    THEN RAISE EXCEPTION 'Acc đang có đơn. Hãy xem lịch sử đơn hàng hoặc chọn acc khác.'; END IF;
  v_code := 'BX' || upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
  v_token := encode(extensions.gen_random_bytes(32),'hex');
  v_lines := jsonb_build_array(jsonb_build_object('key','acc|'||a.code,'name',a.name||' ('||a.code||')','qty',1,'unit',a.price,'cat',a.category));
  INSERT INTO public.orders(order_code,customer_name,contact,product,price,status,user_id,inventory_account_id)
  VALUES(v_code,'Khách mua acc','Tài khoản shop',v_lines::text,a.price,'Chờ duyệt',u,a.id) RETURNING id INTO v_id;
  INSERT INTO public.order_access(order_id,token_hash) VALUES(v_id,encode(extensions.digest(v_token,'sha256'),'hex'));
  INSERT INTO public.payment_submissions(order_code,user_id,method,status) VALUES(v_code,u,'bank','Chờ kiểm tra');
  RETURN jsonb_build_object('code',v_code,'token',v_token,'total',a.price,'lines',v_lines,'status','Chờ duyệt');
END $$;
REVOKE ALL ON FUNCTION public.place_inventory_account_order(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.place_inventory_account_order(uuid) TO authenticated;

-- A customer cannot submit an already-confirmed payment or impersonate another order's buyer.
CREATE OR REPLACE FUNCTION public.guard_inventory_payment_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE owner_id uuid;
BEGIN
  IF auth.uid() IS NOT NULL AND NOT public.is_bloxshop_admin() THEN
    IF NEW.status <> 'Chờ kiểm tra' OR NEW.user_id IS DISTINCT FROM auth.uid() THEN
      RAISE EXCEPTION 'Trạng thái thanh toán không hợp lệ';
    END IF;
    SELECT o.user_id INTO owner_id FROM public.orders o WHERE o.order_code=NEW.order_code AND o.inventory_account_id IS NOT NULL;
    IF FOUND AND owner_id IS DISTINCT FROM auth.uid() THEN RAISE EXCEPTION 'Đơn không thuộc khách hàng'; END IF;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_inventory_payment_insert() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS guard_inventory_payment_insert ON public.payment_submissions;
CREATE TRIGGER guard_inventory_payment_insert BEFORE INSERT ON public.payment_submissions
FOR EACH ROW EXECUTE FUNCTION public.guard_inventory_payment_insert();

CREATE OR REPLACE FUNCTION public.fulfill_inventory_payment()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE o record; secret text;
BEGIN
  SELECT id,inventory_account_id,user_id,status,order_code INTO o FROM public.orders
  WHERE order_code=NEW.order_code AND inventory_account_id IS NOT NULL FOR UPDATE;
  IF NOT FOUND THEN RETURN NEW; END IF;
  IF NOT public.is_bloxshop_admin() THEN RAISE EXCEPTION 'Cần quyền admin'; END IF;
  IF NEW.user_id IS DISTINCT FROM o.user_id THEN RAISE EXCEPTION 'Sai người mua'; END IF;
  IF EXISTS (SELECT 1 FROM public.acc_deliveries WHERE order_id=o.id) THEN
    IF NEW.status <> 'Đã xác nhận' THEN RAISE EXCEPTION 'Acc đã giao, không thể đảo xác nhận'; END IF;
    RETURN NEW;
  END IF;
  IF NEW.status='Đã xác nhận' AND OLD.status IS DISTINCT FROM NEW.status THEN
    IF o.status='Từ chối' THEN RAISE EXCEPTION 'Đơn đã bị từ chối'; END IF;
    UPDATE public.acc_inventory SET sold=true WHERE id=o.inventory_account_id AND NOT sold;
    IF NOT FOUND THEN RAISE EXCEPTION 'Acc đã bán'; END IF;
    SELECT login_info INTO secret FROM public.acc_credentials WHERE account_id=o.inventory_account_id FOR UPDATE;
    IF secret IS NULL OR length(trim(secret))=0 THEN RAISE EXCEPTION 'Chưa có thông tin đăng nhập'; END IF;
    INSERT INTO public.acc_deliveries(order_id,order_code,account_id,buyer_id,login_info)
    VALUES(o.id,o.order_code,o.inventory_account_id,o.user_id,secret);
    UPDATE public.orders SET status='Hoàn thành' WHERE id=o.id;
  ELSIF NEW.status='Từ chối' THEN
    UPDATE public.orders SET status='Từ chối' WHERE id=o.id;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.fulfill_inventory_payment() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS fulfill_inventory_payment ON public.payment_submissions;
CREATE TRIGGER fulfill_inventory_payment AFTER UPDATE OF status ON public.payment_submissions
FOR EACH ROW EXECUTE FUNCTION public.fulfill_inventory_payment();

CREATE OR REPLACE FUNCTION public.guard_inventory_order_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF OLD.inventory_account_id IS NOT NULL THEN
    IF NEW.inventory_account_id IS DISTINCT FROM OLD.inventory_account_id OR NEW.user_id IS DISTINCT FROM OLD.user_id
      OR NEW.order_code IS DISTINCT FROM OLD.order_code OR NEW.price IS DISTINCT FROM OLD.price THEN
      RAISE EXCEPTION 'Không thể sửa dữ liệu định danh đơn acc';
    END IF;
    IF EXISTS (SELECT 1 FROM public.acc_deliveries WHERE order_id=OLD.id) THEN
      IF NEW.status <> 'Hoàn thành' THEN RAISE EXCEPTION 'Acc đã giao'; END IF;
    ELSIF NEW.status='Hoàn thành' THEN RAISE EXCEPTION 'Xác nhận thanh toán trước khi giao acc';
    END IF;
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.guard_inventory_order_status() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS guard_inventory_order_status ON public.orders;
CREATE TRIGGER guard_inventory_order_status BEFORE UPDATE ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.guard_inventory_order_status();
COMMIT;
