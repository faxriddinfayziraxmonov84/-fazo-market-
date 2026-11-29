-- FAZO MARKET: выполнить ОДИН раз в Supabase → SQL Editor → New query → Run
create extension if not exists pg_net;

create table categories(id bigserial primary key, name_ru text not null, name_uz text not null default '', sort int not null default 0);
create table products(
  id bigserial primary key, category_id bigint references categories(id) on delete set null,
  name_ru text not null, name_uz text default '', desc_ru text default '', desc_uz text default '',
  price numeric not null check(price>=0), old_price numeric,
  sizes text[] default '{}', colors text[] default '{}', images text[] default '{}',
  stock int not null default 0, delivery_days text default '',
  is_new boolean default false, is_popular boolean default false, active boolean default true,
  created_at timestamptz default now());
create table customers(id bigserial primary key, name text not null, phone text not null unique, created_at timestamptz default now());
create table orders(
  id bigserial primary key, code text unique not null, customer_id bigint references customers(id),
  city text, address text, note text, delivery_method text, delivery_fee numeric default 0,
  subtotal numeric default 0, total numeric default 0, payment_method text,
  payment_status text default 'unpaid', status text default 'new', created_at timestamptz default now());
create table order_items(
  id bigserial primary key, order_id bigint references orders(id) on delete cascade,
  product_id bigint references products(id) on delete set null,
  name text, size text, color text, qty int not null check(qty between 1 and 20), price numeric not null);
create table payments(
  id bigserial primary key, order_id bigint references orders(id) on delete cascade,
  method text, amount numeric, status text default 'pending', receipt_path text,
  confirmed_at timestamptz, created_at timestamptz default now());
create table admin_settings(key text primary key, value text default '');

-- RLS: админ = вошедший пользователь (регистрацию новых пользователей отключите!)
alter table categories enable row level security;
alter table products enable row level security;
alter table customers enable row level security;
alter table orders enable row level security;
alter table order_items enable row level security;
alter table payments enable row level security;
alter table admin_settings enable row level security;

create policy cat_r on categories for select using (true);
create policy cat_w on categories for all to authenticated using (true) with check (true);
create policy prod_r on products for select using (active or auth.role()='authenticated');
create policy prod_w on products for all to authenticated using (true) with check (true);
create policy set_r on admin_settings for select using (left(key,7)<>'secret_' or auth.role()='authenticated');
create policy set_w on admin_settings for all to authenticated using (true) with check (true);
create policy cus_a on customers for all to authenticated using (true) with check (true);
create policy ord_a on orders for all to authenticated using (true) with check (true);
create policy itm_a on order_items for all to authenticated using (true) with check (true);
create policy pay_a on payments for all to authenticated using (true) with check (true);

-- Telegram: токен хранится только в базе (secret_tg_token), посетители его не видят
create or replace function tg_send(msg text) returns void language plpgsql security definer set search_path=public as $$
declare t text; c text;
begin
  select value into t from admin_settings where key='secret_tg_token';
  select value into c from admin_settings where key='tg_chat_id';
  if coalesce(t,'')='' or coalesce(c,'')='' then return; end if;
  perform net.http_post(url:='https://api.telegram.org/bot'||t||'/sendMessage',
    body:=jsonb_build_object('chat_id',c,'text',msg));
exception when others then null;
end $$;
revoke all on function tg_send(text) from public, anon, authenticated;

create or replace function tg_test() returns void language plpgsql security definer set search_path=public as $$
begin
  if auth.role()<>'authenticated' then raise exception 'denied'; end if;
  perform tg_send('✅ FAZO MARKET: Telegram подключён');
end $$;
revoke execute on function tg_test() from public, anon;
grant execute on function tg_test() to authenticated;

-- Оформление заказа: цены берутся из базы, клиент их подменить не может
create or replace function place_order(p jsonb) returns jsonb language plpgsql security definer set search_path=public as $$
declare cid bigint; oid bigint; v_code text; it jsonb; pr products; q int; sub numeric:=0; fee numeric; tot numeric;
  dm text:=p->>'delivery'; mth text:=left(coalesce(p->>'method','card'),10); lines text:='';
  ph text:=regexp_replace(coalesce(p->>'phone',''),'[^0-9+]','','g');
begin
  if length(trim(coalesce(p->>'name','')))<2 or length(ph)<9 or length(trim(coalesce(p->>'address','')))<3 then raise exception 'bad_input'; end if;
  if dm is null or dm not in ('courier','post','pickup') then raise exception 'bad_delivery'; end if;
  if jsonb_typeof(p->'items')<>'array' or jsonb_array_length(p->'items') not between 1 and 30 then raise exception 'bad_items'; end if;
  select coalesce(nullif(value,'')::numeric,0) into fee from admin_settings where key='fee_'||dm;
  fee:=coalesce(fee,0);
  insert into customers(name,phone) values(left(trim(p->>'name'),100),ph)
    on conflict(phone) do update set name=excluded.name returning id into cid;
  v_code:=upper(substr(md5(random()::text||clock_timestamp()::text),1,6));
  insert into orders(code,customer_id,city,address,note,delivery_method,delivery_fee,payment_method)
    values(v_code,cid,left(coalesce(p->>'city',''),100),left(p->>'address',300),left(coalesce(p->>'note',''),300),dm,fee,mth)
    returning id into oid;
  for it in select jsonb_array_elements(p->'items') loop
    q:=(it->>'qty')::int;
    select * into pr from products where id=(it->>'id')::bigint and active;
    if not found or q<1 or q>20 or pr.stock<q then raise exception 'unavailable'; end if;
    insert into order_items(order_id,product_id,name,size,color,qty,price)
      values(oid,pr.id,pr.name_ru,left(coalesce(it->>'size',''),20),left(coalesce(it->>'color',''),30),q,pr.price);
    sub:=sub+pr.price*q;
    lines:=lines||'• '||pr.name_ru||' ('||coalesce(it->>'size','')||' '||coalesce(it->>'color','')||') × '||q||E'\n';
  end loop;
  tot:=sub+fee;
  update orders set subtotal=sub,total=tot where id=oid;
  insert into payments(order_id,method,amount) values(oid,mth,tot);
  perform tg_send('🆕 Новый заказ #'||v_code||E'\n👤 '||(p->>'name')||E'\n📞 '||ph||E'\n📍 '||coalesce(p->>'city','')||', '||(p->>'address')
    ||E'\n🚚 '||dm||E'\n💳 '||mth||E'\n\n'||lines||E'\n💰 Сумма: '||tot::bigint::text||E' UZS\nОплата: ⏳ не подтверждена');
  return jsonb_build_object('code',v_code,'total',tot);
end $$;

create or replace function attach_receipt(p_code text, p_path text) returns void language plpgsql security definer set search_path=public as $$
declare oid bigint;
begin
  select id into oid from orders where orders.code=upper(p_code);
  if oid is null or p_path not like upper(p_code)||'/%' then raise exception 'bad'; end if;
  update payments set receipt_path=p_path where order_id=oid;
  update orders set status='awaiting' where id=oid and status='new';
  perform tg_send('🧾 Получен чек по заказу #'||upper(p_code)||E'\nПроверьте и подтвердите оплату в админ-панели.');
end $$;

-- Хранилище фото: products (публичное), receipts (чеки, видит только админ)
insert into storage.buckets(id,name,public) values('products','products',true),('receipts','receipts',false) on conflict(id) do nothing;
create policy prod_img_r on storage.objects for select using (bucket_id='products');
create policy prod_img_w on storage.objects for all to authenticated using (bucket_id='products') with check (bucket_id='products');
create policy rc_ins on storage.objects for insert to anon, authenticated with check (bucket_id='receipts');
create policy rc_sel on storage.objects for select to authenticated using (bucket_id='receipts');

-- Начальные данные (категории и настройки; товаров нет — добавите в админке)
insert into categories(name_ru,name_uz,sort) values
 ('Женская одежда','Ayollar kiyimi',1),('Мужская одежда','Erkaklar kiyimi',2),
 ('Обувь','Poyabzal',3),('Сумки','Sumkalar',4),('Аксессуары','Aksessuarlar',5);
insert into admin_settings(key,value) values
 ('fee_courier','0'),('fee_post','0'),('fee_pickup','0'),('delivery_days',''),
 ('card_number',''),('card_holder',''),('card_bank',''),
 ('payme_merchant_id',''),('payme_account_field','order_id'),('click_service_id',''),('click_merchant_id',''),
 ('contact_phone',''),('contact_tg',''),('contact_wa',''),('contact_ig',''),('hero_image',''),
 ('secret_tg_token',''),('tg_chat_id',''),
 ('info_delivery_ru','Заказ отправляется из Турции после подтверждения оплаты. Срок и стоимость указаны выше.'),
 ('info_delivery_uz','Buyurtma to‘lov tasdiqlangach Turkiyadan jo‘natiladi. Muddat va narx yuqorida ko‘rsatilgan.'),
 ('info_prepay_ru','Работаем по 100% предоплате: товар заказывается в Турции после подтверждения оплаты.'),
 ('info_prepay_uz','Biz 100% oldindan to‘lov asosida ishlaymiz: mahsulot to‘lov tasdiqlangach Turkiyadan buyurtma qilinadi.'),
 ('info_cancel_ru','Отмена возможна до оформления заказа в Турции. Условия уточняйте у администратора.'),
 ('info_cancel_uz','Buyurtmani Turkiyada rasmiylashtirishdan oldin bekor qilish mumkin. Shartlarni administratordan so‘rang.'),
 ('info_return_ru','Условия возврата укажите в админ-панели.'),
 ('info_return_uz','Qaytarish shartlari admin panelda ko‘rsatiladi.')
on conflict do nothing;
