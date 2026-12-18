-- ==========================================================================
-- Pérolas de Maria — PROMOÇÃO DE NATAL: cupom NATAL + 5 artes no carrossel
-- ==========================================================================
-- Rodar em: Supabase → SQL Editor → New query → colar tudo → Run.
-- Pode rodar de novo sem problema (atualiza os preços, não duplica nada).
--
-- Cupom NATAL: vale até 31/12/2026 (até o fim do dia, horário de Brasília), em
-- TODOS os produtos do site, inclusive os terços personalizados.
--   • Produtos de N. S. Aparecida: os mesmos preços do cupom APARECIDA.
--   • Demais produtos e terços personalizados: cerca de 20% de desconto.
-- Este arquivo também atualiza a função de pedido para o cupom valer nos
-- personalizados (por isso é só rodar este arquivo, não precisa de outro).
-- Para mudar um preço depois, use o painel (/admin → Cupons → NATAL).
-- Para desligar antes do prazo: /admin → Cupons → botão "Ativo".
-- Requer que o catalogo.sql e o extras.sql já tenham sido rodados.
-- ==========================================================================

begin;

-- 1) o pedido passa a aplicar o cupom também nos terços personalizados
create or replace function public.create_order(
  p_customer_name    text,
  p_customer_phone   text,
  p_customer_address text,
  p_notes            text,
  p_items            jsonb,
  p_coupon           text default null
)
returns table(id uuid, order_number bigint, total numeric, discount numeric)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_order_id     uuid;
  v_order_number bigint;
  v_subtotal     numeric(10,2) := 0;
  v_total        numeric(10,2) := 0;
  v_item         jsonb;
  v_norm         jsonb := '[]'::jsonb;
  v_qty          int;
  v_price        numeric;
  v_promo        numeric;
  v_final        numeric;
  v_code         text;
  v_applied      int := 0;
  v_recent_count int;
  v_cart_id      text;
  v_base         text;
  v_product      public.products%rowtype;
  v_variant      public.product_variants%rowtype;
  v_has_product  boolean;
  v_has_variant  boolean;
  v_name         text;
  v_ent          text;
  v_details      jsonb;
  v_tipo         text;
  v_nome         text;
  v_ckey         text;
begin
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'O pedido precisa ter ao menos um item.';
  end if;

  if jsonb_array_length(p_items) > 30 then
    raise exception 'Pedido com itens demais. Fale com a gente pelo WhatsApp.';
  end if;

  if char_length(coalesce(p_customer_name, ''))    > 120
     or char_length(coalesce(p_customer_phone, ''))   > 40
     or char_length(coalesce(p_customer_address, '')) > 300
     or char_length(coalesce(p_notes, ''))            > 500
     or char_length(coalesce(p_coupon, ''))           > 30 then
    raise exception 'Algum campo está longo demais.';
  end if;

  -- limite por telefone (anti-abuso do formulário público)
  select count(*) into v_recent_count
    from public.orders o
    where o.customer_phone = p_customer_phone
      and o.created_at > now() - interval '10 minutes';

  if v_recent_count >= 3 then
    raise exception 'Você já enviou pedidos recentemente. Aguarde alguns minutos antes de tentar novamente, ou fale com a gente pelo WhatsApp.';
  end if;

  -- cupom (se veio): precisa existir, estar ativo e não ter expirado
  v_code := upper(trim(coalesce(p_coupon, '')));
  if v_code <> '' then
    if not exists (
      select 1 from public.coupons c
      where c.code = v_code
        and c.active
        and (c.expires_at is null or c.expires_at > now())
    ) then
      raise exception 'Cupom inválido ou expirado.';
    end if;
  end if;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_qty := (v_item->>'quantity')::int;
    if v_qty is null or v_qty < 1 or v_qty > 50 then
      raise exception 'Item inválido no pedido.';
    end if;

    v_cart_id := coalesce(v_item->>'product_id', '');
    if v_cart_id = '' or char_length(v_cart_id) > 200 then
      raise exception 'Item inválido no pedido.';
    end if;
    v_base := split_part(v_cart_id, '--', 1);     -- "<produto ou opção>[--<entremeio>]"

    v_promo := null; v_details := null; v_ent := null;
    v_has_variant := false;

    -- 1) produto do catálogo (pelo endereço) ou 2) opção de um produto (pelo código)
    select * into v_product from public.products p where p.slug = v_base and p.active;
    v_has_product := found;
    if not v_has_product then
      select * into v_variant from public.product_variants pv where pv.cart_id = v_base;
      v_has_variant := found;
      if v_has_variant then
        select * into v_product from public.products p where p.id = v_variant.product_id and p.active;
        v_has_product := found;
      end if;
    end if;

    if v_has_product then
      if not v_has_variant and exists (select 1 from public.product_variants pv where pv.product_id = v_product.id) then
        raise exception 'Escolha uma opção de "%" antes de finalizar.', v_product.name;
      end if;

      if v_product.sold_out or (v_has_variant and v_variant.sold_out) then
        raise exception 'O produto "%" está esgotado. Remova-o do carrinho para continuar.',
          trim(v_product.name || case when v_has_variant then ' ' || v_variant.label else '' end);
      end if;

      v_price := case when v_has_variant and v_variant.price is not null then v_variant.price else v_product.price end;

      if v_product.has_entremeio then
        v_ent := nullif(trim(coalesce(v_item->'details'->>'entremeio', '')), '');
        if v_ent is null then
          raise exception 'Escolha o entremeio de "%" antes de finalizar.', v_product.name;
        end if;
        if char_length(v_ent) > 120 then
          raise exception 'Entremeio inválido.';
        end if;
        v_details := jsonb_build_object(
          'tipoLabel', v_product.name,
          'cor', case when v_has_variant then v_variant.label else null end,
          'entremeio', v_ent
        );
      end if;

      v_name := v_product.name
        || case when v_has_variant then ' ' || v_variant.label else '' end
        || case when v_ent is not null then ' — entremeio: ' || v_ent else '' end;

      if v_code <> '' then
        select cp.promo_price into v_promo
          from public.coupon_prices cp
          where cp.coupon_code = v_code and cp.product_id = v_product.slug;
      end if;

    elsif v_base like 'custom-%' then
      -- terço personalizado (montado no configurador do site): preço pelas regras fixas
      v_tipo := v_item->'details'->>'tipo';
      v_price := null;
      if v_tipo = 'perolas' then
        v_price := 29.90;
      elsif v_tipo = 'normal' then
        v_nome := nullif(trim(coalesce(v_item->'details'->>'nomePersonalizado', '')), '');
        v_price := case v_item->'details'->>'tamanho'
          when '6mm' then case when v_nome is null then 19.90 else 22.90 end
          when '8mm' then case when v_nome is null then 24.90 else 26.90 end
          else null end;
      end if;
      if v_price is null then
        raise exception 'Item personalizado inválido.';
      end if;
      -- cupom em personalizado: preço por faixa (personalizado-6mm, -6mm-nome, -8mm, -8mm-nome, -perolas)
      if v_code <> '' then
        v_ckey := case when v_tipo = 'perolas' then 'personalizado-perolas'
                       else 'personalizado-' || (v_item->'details'->>'tamanho') || case when v_nome is null then '' else '-nome' end end;
        select cp.promo_price into v_promo
          from public.coupon_prices cp
          where cp.coupon_code = v_code and cp.product_id = v_ckey;
      end if;
      v_name := coalesce(nullif(trim(v_item->>'product_name'), ''), 'Terço personalizado');
      v_details := v_item->'details';
      if char_length(v_name) > 200 or char_length(coalesce(v_details::text, '')) > 2000 then
        raise exception 'Item inválido no pedido.';
      end if;

    else
      raise exception 'Um dos produtos do carrinho não está mais disponível. Atualize a página e monte o carrinho de novo.';
    end if;

    -- o cupom nunca deixa o item mais caro do que o preço normal
    v_final := least(v_promo, v_price);
    if v_promo is not null and v_final < v_price then
      v_applied := v_applied + 1;
      v_details := case
        when jsonb_typeof(v_details) = 'object'
          then v_details || jsonb_build_object('cupom', v_code, 'preco_original', v_price)
        else jsonb_build_object('cupom', v_code, 'preco_original', v_price)
      end;
    end if;

    v_subtotal := v_subtotal + round(v_qty * v_price, 2);
    v_total    := v_total    + round(v_qty * v_final, 2);

    v_norm := v_norm || jsonb_build_object(
      'product_name', v_name,
      'quantity',     v_qty,
      'unit_price',   v_final,
      'line_total',   round(v_qty * v_final, 2),
      'details',      v_details
    );
  end loop;

  if v_code <> '' and v_applied = 0 then
    raise exception 'Este cupom não vale para os produtos do seu carrinho.';
  end if;

  insert into public.orders
    (customer_name, customer_phone, customer_address, notes, payment_method,
     subtotal, discount, total, coupon_code, status)
  values
    (p_customer_name, p_customer_phone, p_customer_address, nullif(p_notes, ''), 'pix',
     v_subtotal, v_subtotal - v_total, v_total,
     case when v_applied > 0 then v_code else null end,
     'aguardando_pagamento')
  returning orders.id, orders.order_number into v_order_id, v_order_number;

  for v_item in select * from jsonb_array_elements(v_norm)
  loop
    insert into public.order_items (order_id, product_name, quantity, unit_price, line_total, details)
    values (
      v_order_id,
      v_item->>'product_name',
      (v_item->>'quantity')::int,
      (v_item->>'unit_price')::numeric,
      (v_item->>'line_total')::numeric,
      case when jsonb_typeof(v_item->'details') = 'null' then null else v_item->'details' end
    );
  end loop;

  return query select v_order_id, v_order_number, v_total, (v_subtotal - v_total);
end;
$$;

revoke all on function public.create_order(text, text, text, text, jsonb, text) from public;
grant execute on function public.create_order(text, text, text, text, jsonb, text) to anon, authenticated;

-- 2) o cupom e os preços
insert into public.coupons (code, active, expires_at)
values ('NATAL', true, '2026-12-31 23:59:59-03')
on conflict (code) do update set active = true, expires_at = excluded.expires_at;

insert into public.coupon_prices (coupon_code, product_id, promo_price) values
  -- mesmos preços do APARECIDA
  ('NATAL', 'terco-aparecida',          32.90),   -- de 39,90
  ('NATAL', 'terco-corrente-aparecida',  9.90),   -- de 19,90
  ('NATAL', 'imagem-aparecida',         14.90),   -- de 19,90
  ('NATAL', 'santinha-aparecida',        6.00),   -- de 7,90
  ('NATAL', 'chaveiro-aparecida',        6.00),   -- de 7,90
  -- demais produtos
  ('NATAL', 'terco-infantil',           18.90),   -- de 22,90
  ('NATAL', 'pulseira-sao-bento',       11.90),   -- de 14,90
  ('NATAL', 'terco-pulso',              10.90),   -- de 13,90
  ('NATAL', 'terco-emborrachado',       19.90),   -- de 24,90
  ('NATAL', 'terco-madeira',            18.90),   -- de 22,90
  -- terços personalizados (por faixa de preço)
  ('NATAL', 'personalizado-6mm',        17.90),   -- de 19,90
  ('NATAL', 'personalizado-6mm-nome',   18.90),   -- de 22,90
  ('NATAL', 'personalizado-8mm',        19.90),   -- de 24,90
  ('NATAL', 'personalizado-8mm-nome',   21.90),   -- de 26,90
  ('NATAL', 'personalizado-perolas',    24.90)    -- de 29,90
on conflict (coupon_code, product_id) do update set promo_price = excluded.promo_price;

-- 3) carrossel da home: 5 artes (só imagem) na frente dos outros slides:
--    destaque, 3 de preços e "como usar o cupom". As imagens vêm junto no zip.
alter table public.carousel_slides add column if not exists image_only boolean not null default false;
alter table public.carousel_slides add column if not exists mobile_image_url text check (mobile_image_url is null or char_length(mobile_image_url) <= 600);   -- versão da arte para celular (7:5)

delete from public.carousel_slides where image_url = 'assets/images/natal-promo.jpg';   -- versão anterior do slide

insert into public.carousel_slides (sort_order, image_url, mobile_image_url, title, link, image_only)
select v.ord, v.img, replace(v.img, '.jpg', '-m.jpg'), v.t, '#produtos', true
from (values
  (1, 'assets/images/natal-slide-1.jpg', 'Cupom NATAL: preços especiais em todos os produtos'),
  (2, 'assets/images/natal-slide-2.jpg', 'Cupom NATAL: Terço de Corrente, Imagem, Terço N. S. Aparecida e Emborrachado'),
  (3, 'assets/images/natal-slide-3.jpg', 'Cupom NATAL: Terço Infantil, Terço de Pulso, Pulseira de São Bento e Madeira'),
  (4, 'assets/images/natal-slide-4.jpg', 'Cupom NATAL: Santinha, Chaveiro e Terços personalizados'),
  (5, 'assets/images/natal-slide-5.jpg', 'Como usar o cupom NATAL: finalizar o pedido e digitar NATAL no campo Cupom')
) as v(ord, img, t)
where not exists (select 1 from public.carousel_slides c where c.image_url = v.img);

-- quem já tinha os 5 slides (versão anterior deste arquivo) recebe a versão do celular
update public.carousel_slides
   set mobile_image_url = replace(image_url, '.jpg', '-m.jpg')
 where image_url like 'assets/images/natal-slide-_.jpg' and mobile_image_url is null;

commit;
