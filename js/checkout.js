/* ==========================================================================
   checkout.js
   Runs when the customer clicks "Enviar pedido no WhatsApp" in the
   checkout modal. Relies on `cart`, `cartTotal()`, `formatBRL()` and
   `closeCheckoutModal()` from main.js, and on `sb` from
   supabase-client.js.
   ========================================================================== */

const WHATSAPP_NUMBER = '5532999976067'; // country+area+number, no symbols
const PIX_KEY = '32999976067';

let submittingOrder = false; // guards against double-clicks / duplicate orders

// Client-side throttle: this is just a cheap first line of defense to
// discourage casual abuse (a person mashing the button, or a very basic
// bot). It does NOT stop a determined attacker — anyone can bypass
// client-side JS entirely — so the real protection is the rate limit
// inside create_order() in sql/schema.sql, which runs on the server and
// can't be skipped. Keep both: this one gives instant feedback without
// a network round-trip, the DB one is the actual security boundary.
const ORDER_TIMES_KEY = 'pdm-order-times';
function getRecentOrderTimes(){
  try{
    const raw = sessionStorage.getItem(ORDER_TIMES_KEY);
    const times = raw ? JSON.parse(raw) : [];
    const cutoff = Date.now() - 10 * 60 * 1000; // 10 minutes
    return times.filter(function(t){ return t > cutoff; });
  }catch(e){ return []; }
}
function recordOrderTime(){
  try{
    const times = getRecentOrderTimes();
    times.push(Date.now());
    sessionStorage.setItem(ORDER_TIMES_KEY, JSON.stringify(times));
  }catch(e){ /* sessionStorage unavailable — skip, DB rate limit still applies */ }
}

// Leva ESTA aba para o WhatsApp (plano B quando o navegador não deixa abrir outra aba).
function goToWhatsApp(url){ window.location.href = url; }

async function finalizarPedido(){
  if(submittingOrder) return; // already in flight — ignore extra clicks
  if(cart.length === 0) return;

  const errorEl = document.getElementById('checkoutError');
  errorEl.style.display = 'none';

  // Honeypot: real visitors never see or fill this field (see the CSS in
  // the HTML). If it's filled, a bot's autofill did it — pretend the
  // submission worked (don't tip the bot off) but never touch Supabase.
  const honeypot = document.getElementById('buyerWebsite');
  if(honeypot && honeypot.value.trim() !== ''){
    return;
  }

  if(getRecentOrderTimes().length >= 3){
    errorEl.textContent = 'Você já enviou pedidos recentemente. Aguarde alguns minutos antes de tentar novamente, ou fale com a gente pelo WhatsApp.';
    errorEl.style.display = 'block';
    return;
  }

  // If js/supabase-client.js still has the placeholder URL/key, `sb` is
  // null on purpose (see that file) — fail with a clear, honest message
  // instead of letting every attempt blame "sem internet".
  if(!SUPABASE_CONFIGURED){
    errorEl.textContent = 'O site ainda não está conectado ao banco de dados (Supabase). Veja o passo 3 do README.';
    errorEl.style.display = 'block';
    return;
  }

  const name = document.getElementById('buyerName').value.trim();
  const phone = document.getElementById('buyerPhone').value.trim();
  const address = document.getElementById('buyerAddress').value.trim();
  const notes = document.getElementById('buyerNotes').value.trim();

  // ---- basic validation (the real validation is the DB's NOT NULL /
  // CHECK constraints — this is just to give the customer a fast,
  // friendly error instead of a failed network request) ----
  if(!name || !phone || !address){
    errorEl.textContent = 'Preencha nome, telefone e endereço para continuar.';
    errorEl.style.display = 'block';
    return;
  }

  const whatsBtn = document.getElementById('whatsBtn');
  submittingOrder = true;
  whatsBtn.disabled = true;
  const originalLabel = whatsBtn.textContent;
  whatsBtn.textContent = 'Enviando pedido...';

  // Navegadores bloqueiam janelas abertas DEPOIS de uma espera de rede (viram "pop-up").
  // Por isso a aba do WhatsApp é aberta agora, dentro do clique, e só recebe o endereço
  // quando o pedido estiver salvo. Se o navegador não deixar, o botão da tela de
  // confirmação abre o WhatsApp.
  let waWin = null;
  try{
    waWin = window.open('', '_blank');
    if(waWin && waWin.document){
      waWin.document.write('<!DOCTYPE html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">' +
        '<body style="font-family:Georgia,serif;background:#FAF4E8;color:#2B2419;display:flex;min-height:90vh;align-items:center;justify-content:center;text-align:center;padding:24px">' +
        '<p>Registrando o seu pedido… 🌹<br><small>Em instantes o WhatsApp abre com a mensagem pronta.</small></p></body>');
    }
  }catch(e){ waWin = null; }

  try{
    const expectedTotal = cartTotalWithCoupon();
    const couponCode = appliedCoupon; // null se não houver cupom aplicado

    // build the items payload the create_order() RPC expects.
    // Note: o servidor decide o preço (tabela products no banco) e aplica o
    // cupom sozinho — unit_price/line_total vão só por compatibilidade e são
    // ignorados por create_order().
    const items = cart.map(function(i){
      return {
        product_id: i.id,
        product_name: i.name,
        quantity: i.qty,
        unit_price: i.price,
        line_total: i.price * i.qty,
        details: i.customDetails || null
      };
    });

    // one atomic call: creates the order + all its items server-side,
    // recomputes the total from the items, and returns just {id, order_number}.
    // Wrapped with a timeout so a hung connection doesn't leave the
    // customer staring at "Enviando pedido..." forever.
    const rpcPromise = sb.rpc('create_order', {
      p_customer_name: name,
      p_customer_phone: phone,
      p_customer_address: address,
      p_notes: notes,
      p_items: items,
      p_coupon: couponCode
    });
    const timeoutPromise = new Promise(function(_, reject){
      setTimeout(function(){ reject(new Error('TIMEOUT')); }, 15000);
    });
    const { data, error } = await Promise.race([rpcPromise, timeoutPromise]);

    if(error) throw error;
    const created = Array.isArray(data) ? data[0] : data;
    recordOrderTime();

    // hand off to WhatsApp with the order number already in the message
    const orderNumber = '#' + String(created.order_number).padStart(6, '0');
    // the server's total/discount are the real ones — prefer them over
    // the browser's own preview if they ever differ
    const finalTotal = (created.total != null) ? Number(created.total) : expectedTotal;
    const finalDiscount = (created.discount != null) ? Number(created.discount) : cartDiscount();
    const whatsappUrl = buildWhatsAppUrl(orderNumber, name, finalTotal, finalDiscount, couponCode);
    if(waWin && !waWin.closed){
      waWin.location.href = whatsappUrl;               // aba já aberta no clique: só manda para o WhatsApp
    } else {
      // O navegador não deixou abrir outra aba (pop-up bloqueado). Em vez de ficar parado, depois de
      // mostrar "Pedido registrado" leva ESTA aba para o WhatsApp — isso nenhum bloqueador impede.
      setTimeout(function(){ goToWhatsApp(whatsappUrl); }, 1800);
    }

    // show a confirmation screen instead of silently closing the modal —
    // if the WhatsApp tab didn't open (common on iOS Safari) the customer
    // still sees their order was saved and gets a button to retry it
    showCheckoutSuccess(orderNumber, whatsappUrl);

    // reset the cart (and coupon) for a clean next visit
    cart = [];
    removeCoupon();
    renderCart();
    document.getElementById('buyerName').value = '';
    document.getElementById('buyerPhone').value = '';
    document.getElementById('buyerAddress').value = '';
    document.getElementById('buyerNotes').value = '';

  } catch(err){
    try{ if(waWin && !waWin.closed) waWin.close(); }catch(e){}
    console.error('Erro ao salvar pedido:', err);
    if(err && err.message === 'TIMEOUT'){
      errorEl.textContent = 'A conexão está demorando mais que o normal. Verifique sua internet e tente novamente — se o problema continuar, chame a gente no WhatsApp.';
    } else if(!navigator.onLine){
      errorEl.textContent = 'Você está sem internet no momento. Verifique sua conexão e tente novamente.';
    } else if(err && err.message && (err.message.indexOf('Cupom') === 0 || err.message.indexOf('Este cupom') === 0)){
      // Coupon rejected by the server (expired, turned off, not valid for
      // these products) — the customer can tap "Remover" and order at the
      // normal price.
      errorEl.textContent = err.message + ' Toque em "Remover" no campo de cupom para continuar sem desconto.';
    } else if(err && err.message && /^(O produto|Escolha|Um dos produtos)/.test(err.message)){
      // Produto esgotado / fora do ar / sem opção ou entremeio escolhido: a frase do servidor
      // já é clara. Também confere o carrinho de novo para tirar o que saiu do ar.
      errorEl.textContent = err.message;
      syncCartWithCatalog();
    } else if(err && err.message && err.message.indexOf('Você já enviou pedidos') === 0){
      // Server-side rate limit from create_order() — already a complete,
      // friendly sentence, so show it as-is instead of prefixing it.
      errorEl.textContent = err.message;
    } else if(err && err.message){
      // Supabase/Postgres errors come with a readable .message
      // (e.g. our own "O pedido precisa ter ao menos um item.")
      errorEl.textContent = 'Não foi possível registrar o pedido: ' + err.message;
    } else {
      errorEl.textContent = 'Não foi possível registrar o pedido agora. Tente novamente em instantes.';
    }
    errorEl.style.display = 'block';
  } finally {
    submittingOrder = false;
    whatsBtn.disabled = false;
    whatsBtn.textContent = originalLabel;
  }
}

function buildWhatsAppMessage(orderNumber, name, total, discount, couponCode){
  const lines = cart.map(function(i){
    return '- ' + i.qty + 'x ' + i.name + ' (' + formatBRL(couponUnitPrice(i) * i.qty) + ')';
  });
  const couponLine = (couponCode && discount > 0)
    ? '\nCupom ' + couponCode + ': -' + formatBRL(discount)
    : '';
  return 'Olá! Fiz um pedido na Pérolas de Maria ' + orderNumber + ':\n\n' +
    lines.join('\n') +
    couponLine +
    '\n\nTotal: ' + formatBRL(total) +
    '\nNome: ' + name +
    '\n\nJá vou enviar o comprovante do Pix aqui.';
}

function buildWhatsAppUrl(orderNumber, name, total, discount, couponCode){
  const msg = buildWhatsAppMessage(orderNumber, name, total, discount, couponCode);
  return 'https://wa.me/' + WHATSAPP_NUMBER + '?text=' + encodeURIComponent(msg);
}
