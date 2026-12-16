const { onCall, HttpsError } = require("firebase-functions/v2/https");
const { onRequest } = require("firebase-functions/v2/https");
const { onDocumentUpdated } = require("firebase-functions/v2/firestore");
const { defineSecret } = require("firebase-functions/params");
const logger = require("firebase-functions/logger");
const admin = require("firebase-admin");
const { getDownloadURL } = require("firebase-admin/storage");
const crypto = require("crypto");

admin.initializeApp();

// O banco do Caffeto não é o "(default)", é o banco nomeado "caffeto"
// (ver firebase.json -> firestore.database). Por isso especificamos aqui.
const db = admin.firestore();
db.settings({ databaseId: "caffeto" });

// Segredos do Mercado Pago. Configurar com:
// firebase functions:secrets:set MP_ACCESS_TOKEN
// firebase functions:secrets:set MP_WEBHOOK_SECRET
// (o segredo do webhook fica no painel MP: Suas integrações > sua app >
// Webhooks > detalhes do webhook > "Assinatura secreta")
const MP_ACCESS_TOKEN = defineSecret("MP_ACCESS_TOKEN");
const MP_WEBHOOK_SECRET = defineSecret("MP_WEBHOOK_SECRET");

// WhatsApp Cloud API (Meta) — avisa a loja de cada pedido pago. Configurar com:
// firebase functions:secrets:set WHATSAPP_TOKEN            (token permanente do usuário do sistema)
// firebase functions:secrets:set WHATSAPP_PHONE_NUMBER_ID  (ID do número que ENVIA, no painel da Meta)
// Enquanto estiverem com o marcador PENDENTE_CONFIGURAR, o envio é pulado
// (só fica um aviso no log) e o resto do fluxo de pedido segue normal.
const WHATSAPP_TOKEN = defineSecret("WHATSAPP_TOKEN");
const WHATSAPP_PHONE_NUMBER_ID = defineSecret("WHATSAPP_PHONE_NUMBER_ID");
const WHATSAPP_PENDENTE = "PENDENTE_CONFIGURAR";
// WhatsApp da loja que RECEBE os pedidos (controle). Só dígitos: 55 + DDD + número.
const WHATSAPP_LOJA = "5511985226689";
// Modelo de mensagem aprovado no WhatsApp Manager (categoria Utilidade,
// idioma pt_BR) com 7 variáveis no corpo — ver functions/WHATSAPP.md.
const WHATSAPP_TEMPLATE = "novo_pedido_pago";
const WHATSAPP_GRAPH_API = "https://graph.facebook.com/v21.0";

// Secret Manager não aceita valor vazio, então usamos esse marcador até o
// segredo de verdade (painel MP > Webhooks > detalhes > "Assinatura
// secreta") ser configurado.
const WEBHOOK_SECRET_PENDENTE = "PENDENTE_CONFIGURAR";

const MP_API = "https://api.mercadopago.com";
// URL real do deploy (functions v2/Cloud Run têm uma URL própria, diferente
// do padrão "<region>-<projeto>.cloudfunctions.net/<nome>" das v1).
const WEBHOOK_URL = "https://mercadopagowebhook-ks2tqv474q-rj.a.run.app";

// Pedido pode gerar um novo pagamento quando está aguardando ou quando a
// tentativa anterior foi recusada/cancelada.
const STATUS_PODE_PAGAR = ["Aguardando pagamento", "Pagamento recusado"];

const TAXA_ENTREGA = 25;
const PEDIDO_MINIMO_ENTREGA = 10;

// Qualquer status a partir daqui significa que o pagamento já foi
// confirmado e aplicado uma vez — usado pra reconhecer reentrega do
// webhook (o Mercado Pago reenvia a mesma notificação às vezes) sem
// regredir um pedido que a cozinha já avançou.
const STATUS_PAGAMENTO_CONFIRMADO = [
  "Aguardando preparo",
  "Em preparo",
  "Pronto",
  "Entregue",
];

/**
 * Nunca confia no `total` gravado no pedido: recalcula a partir do preço
 * real de cada item no cardápio agora. Isso fecha a brecha de um cliente
 * adulterado (ou uma escrita direta no Firestore) criar um pedido com
 * itens de preço cheio mas um total inventado.
 */
async function calcularTotalReal(itens) {
  if (!Array.isArray(itens) || itens.length === 0) {
    throw new HttpsError("failed-precondition", "Pedido sem itens.");
  }

  const nomes = [...new Set(itens.map((i) => i.nome))];
  const buscas = await Promise.all(
    nomes.map((nome) =>
      db.collection("cardapio").where("nome", "==", nome).limit(1).get()
    )
  );

  const precoPorNome = {};
  buscas.forEach((snap, i) => {
    if (snap.empty) {
      throw new HttpsError(
        "failed-precondition",
        `O item "${nomes[i]}" não existe mais no cardápio.`
      );
    }
    precoPorNome[nomes[i]] = Number(snap.docs[0].data().preco);
  });

  return itens.reduce(
    (soma, item) => soma + precoPorNome[item.nome] * Number(item.qty),
    0
  );
}

/**
 * Endereço de entrega válido: formato novo (CEP + rua, número, bairro,
 * cidade) ou o antigo (prédio/andar/sala) de pedidos feitos antes da troca.
 */
function enderecoEntregaCompleto(endereco) {
  if (!endereco) return false;
  const v = (k) => String(endereco[k] || "").trim();
  if (endereco.cep !== undefined) {
    return /^[0-9]{8}$/.test(v("cep")) &&
      ["rua", "numero", "bairro", "cidade"].every((k) => v(k));
  }
  return ["predio", "andar", "sala"].every((k) => v(k));
}

/** Endereço em uma linha, pra notificação. */
function textoEnderecoEntrega(end) {
  if (!end) return "";
  if (end.cep) {
    return [
      [end.rua, end.numero].filter(Boolean).join(", "),
      end.bairro,
    ].filter(Boolean).join(" - ");
  }
  return [
    end.predio ? `Prédio ${end.predio}` : null,
    end.andar ? `${end.andar}º andar` : null,
    end.sala ? end.sala : null,
  ].filter(Boolean).join(", ");
}

/**
 * Recalcula o total de verdade (itens + taxa de entrega) e garante o
 * pedido mínimo pra quem escolheu entrega — tudo com base no pedido real
 * no banco, nunca no que o cliente mandou.
 */
async function calcularTotalComEntrega(pedido) {
  const subtotal = await calcularTotalReal(pedido.itens);
  if (pedido.tipoEntrega !== "entrega") return subtotal;

  if (subtotal < PEDIDO_MINIMO_ENTREGA) {
    throw new HttpsError(
      "failed-precondition",
      `Pedido mínimo para entrega é R$ ${PEDIDO_MINIMO_ENTREGA.toFixed(2)}.`
    );
  }

  if (!enderecoEntregaCompleto(pedido.enderecoEntrega)) {
    throw new HttpsError(
      "failed-precondition",
      "Endereço de entrega incompleto."
    );
  }

  return subtotal + TAXA_ENTREGA;
}

/**
 * Confere que o horário de retirada escolhido realmente existe na grade
 * cadastrada pelo admin e está ativo. Pedido de retirada imediata não tem
 * horarioRetirada (null) — nada pra validar nesse caso.
 */
async function validarHorarioRetirada(horarioRetirada) {
  if (!horarioRetirada) return;
  const doc = await db.collection("horarios_retirada").doc(horarioRetirada).get();
  if (!doc.exists || doc.data().ativo !== true) {
    throw new HttpsError(
      "failed-precondition",
      "Horário de retirada indisponível. Escolha outro horário."
    );
  }
}

/**
 * Ao trocar de método de pagamento (Pix <-> Cartão) para o mesmo pedido,
 * cancela a tentativa anterior antes de liberar a nova — sem isso, as duas
 * ficam pagáveis ao mesmo tempo e o cliente pode ser cobrado em dobro.
 * Se a tentativa anterior já tiver sido aprovada, bloqueia a troca (o
 * pedido já foi pago).
 */
async function encerrarTentativaAnterior(pedido, accessToken, pedidoRef) {
  if (pedido.metodoPagamento !== "PIX" || !pedido.mercadoPagoPaymentId) {
    // Método anterior era cartão (uma preference, nunca virou pagamento) ou
    // não havia tentativa alguma — nada para checar/cancelar na API do MP.
    return;
  }

  const resp = await fetch(
    `${MP_API}/v1/payments/${pedido.mercadoPagoPaymentId}`,
    { headers: { Authorization: `Bearer ${accessToken}` } }
  );
  const pagamentoAnterior = await resp.json();

  if (resp.ok && pagamentoAnterior.status === "approved") {
    throw new HttpsError("failed-precondition", "Este pedido já foi pago.");
  }

  if (resp.ok && ["pending", "in_process"].includes(pagamentoAnterior.status)) {
    // Desvincula o Pix antigo do pedido ANTES de cancelar: o Mercado Pago
    // avisa o cancelamento pelo webhook quase na hora, e se o pedido ainda
    // apontasse para esse Pix o webhook marcaria "Pagamento recusado" no
    // meio da troca para o cartão.
    if (pedidoRef) {
      await pedidoRef.update({
        mercadoPagoPaymentId: admin.firestore.FieldValue.delete(),
      });
    }
    const cancelResp = await fetch(
      `${MP_API}/v1/payments/${pedido.mercadoPagoPaymentId}`,
      {
        method: "PUT",
        headers: {
          "Content-Type": "application/json",
          Authorization: `Bearer ${accessToken}`,
        },
        body: JSON.stringify({ status: "cancelled" }),
      }
    );
    if (!cancelResp.ok) {
      logger.warn(
        `Não foi possível cancelar o Pix ${pedido.mercadoPagoPaymentId} ao trocar de método`,
        await cancelResp.json().catch(() => null)
      );
    }
  }
}

/**
 * FUNÇÃO 0 — Excluir conta
 * Chamada pelo app quando o cliente pede pra excluir a própria conta
 * (exigência da Apple desde 2022). Roda com Admin SDK porque:
 * 1) apagar o usuário do Firebase Auth direto pelo app exige login
 *    "recente" (senão a API recusa) — aqui não tem essa exigência;
 * 2) precisa limpar dados em mais de um lugar (Firestore + Storage)
 *    antes de derrubar a conta.
 * O histórico de pedidos é mantido (obrigação fiscal, já avisado na
 * Política de Privacidade), só o perfil e a foto são removidos.
 */
exports.excluirConta = onCall(
  { region: "southamerica-east1" },
  async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError("unauthenticated", "É preciso estar logado.");
    }

    try {
      await db.collection("usuarios").doc(uid).delete();
    } catch (err) {
      logger.warn(`Erro ao apagar usuarios/${uid}`, err);
    }

    try {
      await admin.storage().bucket().file(`avatars/${uid}.jpg`).delete();
    } catch (err) {
      // Sem problema se não existir foto
      logger.info(`Sem avatar pra apagar de ${uid} (ou já apagado)`);
    }

    await admin.auth().deleteUser(uid);
    logger.info(`Conta ${uid} excluída a pedido do usuário`);

    return { ok: true };
  }
);

/**
 * FUNÇÃO 1 — Criar pagamento Pix
 * Chamada pelo app Flutter (via cloud_functions) quando o cliente
 * escolhe pagar com Pix.
 */
exports.criarPagamentoPix = onCall(
  { secrets: [MP_ACCESS_TOKEN], region: "southamerica-east1" },
  async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError("unauthenticated", "É preciso estar logado.");
    }

    const { pedidoId } = request.data;
    if (!pedidoId || typeof pedidoId !== "string") {
      throw new HttpsError("invalid-argument", "pedidoId é obrigatório.");
    }

    const pedidoRef = db.collection("pedidos").doc(pedidoId);
    const pedidoSnap = await pedidoRef.get();

    if (!pedidoSnap.exists) {
      throw new HttpsError("not-found", "Pedido não encontrado.");
    }

    const pedido = pedidoSnap.data();

    if (pedido.userId !== uid) {
      throw new HttpsError(
        "permission-denied",
        "Esse pedido não pertence a este usuário."
      );
    }

    if (!STATUS_PODE_PAGAR.includes(pedido.status)) {
      throw new HttpsError(
        "failed-precondition",
        "Este pedido não está aguardando pagamento."
      );
    }

    await validarHorarioRetirada(pedido.horarioRetirada);

    const accessToken = MP_ACCESS_TOKEN.value();

    // Qualquer tentativa anterior (trocou de método, ou recusada e tentando
    // de novo no mesmo Pix) precisa de uma "revisão" nova — senão a
    // idempotency key fica igual à de antes e o Mercado Pago devolve o
    // mesmo pagamento (já recusado/morto) de novo, em vez de criar um Pix
    // novo e pagável.
    let revisao = pedido.pagamentoRevisao || 0;
    if (pedido.metodoPagamento) {
      if (pedido.metodoPagamento !== "PIX") {
        await encerrarTentativaAnterior(pedido, accessToken, pedidoRef);
      }
      revisao += 1;
    }

    const userRecord = await admin.auth().getUser(uid);
    const payerEmail = userRecord.email || "cliente@caffeto.app";

    const total = await calcularTotalComEntrega(pedido);
    if (Math.abs(total - Number(pedido.total)) > 0.01) {
      logger.warn(
        `Total divergente no pedido ${pedidoId}: recebido ${pedido.total}, real ${total}. Usando o valor real.`
      );
    }

    const body = {
      transaction_amount: total,
      description: `Pedido Caffeto #${pedidoId}`,
      payment_method_id: "pix",
      external_reference: pedidoId,
      notification_url: WEBHOOK_URL,
      payer: { email: payerEmail },
    };

    const resp = await fetch(`${MP_API}/v1/payments`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${accessToken}`,
        // Retentativas do mesmo app reusam a mesma revisão -> mesma key ->
        // Mercado Pago devolve o mesmo pagamento, sem duplicar.
        "X-Idempotency-Key": `pix-${pedidoId}-r${revisao}`,
      },
      body: JSON.stringify(body),
    });

    const payment = await resp.json();

    if (!resp.ok) {
      logger.error("Erro ao criar pagamento Pix", payment);
      throw new HttpsError(
        "internal",
        payment?.message || "Erro ao gerar pagamento Pix."
      );
    }

    const pixData = payment.point_of_interaction?.transaction_data;

    if (!pixData?.qr_code) {
      logger.error("Resposta do Mercado Pago sem QR Code", payment);
      throw new HttpsError("internal", "Mercado Pago não retornou o QR Code.");
    }

    await pedidoRef.update({
      status: "Aguardando pagamento",
      total,
      mercadoPagoPaymentId: payment.id,
      mercadoPagoPreferenceId: admin.firestore.FieldValue.delete(),
      metodoPagamento: "PIX",
      pagamentoRevisao: revisao,
    });

    return {
      paymentId: payment.id,
      qrCode: pixData.qr_code, // "copia e cola"
      qrCodeBase64: pixData.qr_code_base64, // imagem do QR Code
      expiraEm: payment.date_of_expiration,
    };
  }
);

/**
 * FUNÇÃO 2 — Criar pagamento com cartão (Checkout Pro)
 * Chamada pelo app Flutter quando o cliente escolhe pagar com cartão.
 * Diferente do Pix, não tokenizamos o cartão no app: criamos uma
 * "preference" e devolvemos o link de pagamento hospedado pelo próprio
 * Mercado Pago, que cuida de identificar a bandeira, validar o cartão
 * e é PCI compliant por padrão. O webhook (função 3) confirma o pagamento
 * do mesmo jeito que confirma o Pix.
 */
exports.criarPreferenciaCartao = onCall(
  { secrets: [MP_ACCESS_TOKEN], region: "southamerica-east1" },
  async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError("unauthenticated", "É preciso estar logado.");
    }

    const { pedidoId } = request.data;
    if (!pedidoId || typeof pedidoId !== "string") {
      throw new HttpsError("invalid-argument", "pedidoId é obrigatório.");
    }

    const pedidoRef = db.collection("pedidos").doc(pedidoId);
    const pedidoSnap = await pedidoRef.get();

    if (!pedidoSnap.exists) {
      throw new HttpsError("not-found", "Pedido não encontrado.");
    }

    const pedido = pedidoSnap.data();

    if (pedido.userId !== uid) {
      throw new HttpsError(
        "permission-denied",
        "Esse pedido não pertence a este usuário."
      );
    }

    if (!STATUS_PODE_PAGAR.includes(pedido.status)) {
      throw new HttpsError(
        "failed-precondition",
        "Este pedido não está aguardando pagamento."
      );
    }

    await validarHorarioRetirada(pedido.horarioRetirada);

    const accessToken = MP_ACCESS_TOKEN.value();

    // Troca de método (pix -> cartão): cancela o Pix pendente antes de abrir
    // o checkout do cartão, senão os dois ficam pagáveis ao mesmo tempo.
    let revisao = pedido.pagamentoRevisao || 0;
    if (pedido.metodoPagamento && pedido.metodoPagamento !== "CARTAO") {
      await encerrarTentativaAnterior(pedido, accessToken, pedidoRef);
      revisao += 1;
    }

    const userRecord = await admin.auth().getUser(uid);
    const payerEmail = userRecord.email || "cliente@caffeto.app";

    const total = await calcularTotalComEntrega(pedido);
    if (Math.abs(total - Number(pedido.total)) > 0.01) {
      logger.warn(
        `Total divergente no pedido ${pedidoId}: recebido ${pedido.total}, real ${total}. Usando o valor real.`
      );
    }

    const body = {
      items: [
        {
          title: `Pedido Caffeto #${pedidoId}`,
          quantity: 1,
          unit_price: total,
          currency_id: "BRL",
        },
      ],
      payer: { email: payerEmail },
      external_reference: pedidoId,
      notification_url: WEBHOOK_URL,
      payment_methods: {
        // Pix já tem fluxo próprio no app; aqui só cartão, sem parcelamento.
        installments: 1,
        excluded_payment_types: [
          { id: "ticket" },
          { id: "bank_transfer" },
          { id: "atm" },
          { id: "digital_wallet" },
        ],
      },
    };

    const resp = await fetch(`${MP_API}/checkout/preferences`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${accessToken}`,
        "X-Idempotency-Key": `card-pref-${pedidoId}-r${revisao}`,
      },
      body: JSON.stringify(body),
    });

    const preference = await resp.json();

    if (!resp.ok) {
      logger.error("Erro ao criar preferência de pagamento com cartão", preference);
      throw new HttpsError(
        "internal",
        preference?.message || "Erro ao gerar pagamento com cartão."
      );
    }

    // Token de teste (TEST-...) precisa do link de sandbox; produção usa o normal.
    const checkoutUrl = accessToken.startsWith("TEST-")
      ? preference.sandbox_init_point
      : preference.init_point;

    if (!checkoutUrl) {
      logger.error("Preferência sem init_point", preference);
      throw new HttpsError(
        "internal",
        "Mercado Pago não retornou o link de pagamento."
      );
    }

    await pedidoRef.update({
      status: "Aguardando pagamento",
      total,
      mercadoPagoPreferenceId: preference.id,
      mercadoPagoPaymentId: admin.firestore.FieldValue.delete(),
      metodoPagamento: "CARTAO",
      pagamentoRevisao: revisao,
    });

    return { checkoutUrl };
  }
);

/**
 * Valida a assinatura do webhook do Mercado Pago (header x-signature),
 * conforme https://www.mercadopago.com.br/developers -> Webhooks ->
 * "Validando a origem das notificações". Sem isso, qualquer pessoa que
 * souber/adivinhar um payment id pode chamar essa URL diretamente.
 */
function assinaturaValida(req, secret) {
  const signatureHeader = req.headers["x-signature"];
  const requestId = req.headers["x-request-id"];
  if (!signatureHeader || !requestId) return false;

  const partes = {};
  for (const parte of signatureHeader.split(",")) {
    const [chave, valor] = parte.split("=");
    if (chave && valor) partes[chave.trim()] = valor.trim();
  }
  const { ts, v1 } = partes;
  if (!ts || !v1) return false;

  const dataId = String(
    req.body?.data?.id || req.query?.["data.id"] || ""
  ).toLowerCase();
  const manifest = `id:${dataId};request-id:${requestId};ts:${ts};`;
  const hmac = crypto.createHmac("sha256", secret).update(manifest).digest("hex");

  const bufA = Buffer.from(hmac);
  const bufB = Buffer.from(v1);
  if (bufA.length !== bufB.length) return false;
  return crypto.timingSafeEqual(bufA, bufB);
}

/**
 * FUNÇÃO 3 — Webhook do Mercado Pago
 * O Mercado Pago chama essa URL toda vez que o status de um pagamento muda.
 * NUNCA confiamos no conteúdo do POST em si — sempre consultamos a API
 * do Mercado Pago de volta para confirmar o status real (evita fraude).
 * Só confirma o "OK" depois de processar (se der erro, devolve 5xx pra o
 * Mercado Pago tentar de novo mais tarde, em vez de perder a notificação).
 */
exports.mercadopagoWebhook = onRequest(
  { secrets: [MP_ACCESS_TOKEN, MP_WEBHOOK_SECRET], region: "southamerica-east1" },
  async (req, res) => {
    try {
      const webhookSecret = MP_WEBHOOK_SECRET.value();
      if (webhookSecret && webhookSecret !== WEBHOOK_SECRET_PENDENTE) {
        if (!assinaturaValida(req, webhookSecret)) {
          logger.error("Assinatura do webhook do Mercado Pago inválida.");
          res.status(401).send("Invalid signature");
          return;
        }
      } else {
        logger.warn(
          "MP_WEBHOOK_SECRET não configurado — pulando verificação de assinatura do webhook."
        );
      }

      const type = req.body?.type || req.query?.type;
      const paymentId = req.body?.data?.id || req.query?.["data.id"];

      if (type !== "payment" || !paymentId) {
        res.status(200).send("OK");
        return;
      }

      const resp = await fetch(`${MP_API}/v1/payments/${paymentId}`, {
        headers: { Authorization: `Bearer ${MP_ACCESS_TOKEN.value()}` },
      });
      const payment = await resp.json();

      if (!resp.ok) {
        logger.error("Erro ao consultar pagamento", payment);
        res.status(502).send("Erro ao consultar pagamento");
        return;
      }

      const pedidoId = payment.external_reference;
      if (!pedidoId) {
        logger.error("Pagamento sem external_reference", paymentId);
        res.status(200).send("OK");
        return;
      }

      const pedidoRef = db.collection("pedidos").doc(pedidoId);
      const pedidoSnap = await pedidoRef.get();

      if (!pedidoSnap.exists) {
        logger.error(`Pedido ${pedidoId} não encontrado`);
        res.status(200).send("OK");
        return;
      }

      const pedidoAtual = pedidoSnap.data();

      if (payment.status === "approved") {
        // Já processado antes (reentrega da mesma notificação pro mesmo
        // pagamento) — no-op. Antes só reconhecia "Aguardando preparo", então
        // uma reentrega depois da cozinha já ter avançado o pedido (ex:
        // "Pronto") regredia o status de volta, fazendo o pedido reaparecer
        // na fila da cozinha e reenviando a notificação de "pedido pronto".
        if (
          STATUS_PAGAMENTO_CONFIRMADO.includes(pedidoAtual.status) &&
          String(pedidoAtual.mercadoPagoPaymentId) === String(payment.id)
        ) {
          res.status(200).send("OK");
          return;
        }

        // Esse pagamento aprovado não é o que o pedido está esperando agora
        // (ex: o cliente trocou de método e essa é uma tentativa antiga) e o
        // pedido já não está mais aguardando pagamento -> possível cobrança
        // duplicada. Não mexe no pedido; fica só o alerta pra checar manual.
        if (
          pedidoAtual.mercadoPagoPaymentId &&
          String(pedidoAtual.mercadoPagoPaymentId) !== String(payment.id) &&
          !STATUS_PODE_PAGAR.includes(pedidoAtual.status)
        ) {
          logger.error(
            `ALERTA: pedido ${pedidoId} recebeu pagamento aprovado ${payment.id} mas já ` +
              `estava com status "${pedidoAtual.status}" e paymentId ${pedidoAtual.mercadoPagoPaymentId}. ` +
              "Possível cobrança duplicada — checar manualmente no painel do Mercado Pago."
          );
          res.status(200).send("OK");
          return;
        }

        await pedidoRef.update({
          status: "Aguardando preparo",
          pagoEm: admin.firestore.FieldValue.serverTimestamp(),
          mercadoPagoPaymentId: payment.id,
          // A confirmação real de como foi pago vem do próprio Mercado Pago,
          // não de qual aba o cliente deixou selecionada por último no app.
          metodoPagamento: payment.payment_method_id === "pix" ? "PIX" : "CARTAO",
        });

        logger.info(`Pedido ${pedidoId} confirmado e enviado à cozinha`);
        res.status(200).send("OK");
        return;
      }

      // Cancelamento feito pelo próprio Caffeto (troca de Pix para cartão)
      // não é recusa do cliente: ignora.
      if (payment.status === "cancelled" && payment.status_detail === "by_collector") {
        logger.info(`Pagamento ${paymentId} cancelado pelo Caffeto (troca de método), ignorado`);
        res.status(200).send("OK");
        return;
      }

      if (["rejected", "cancelled"].includes(payment.status)) {
        // Só marca como recusado se for a tentativa que o pedido está
        // esperando agora — assim o cancelamento de uma tentativa antiga
        // (de quando o cliente trocou de método) não derruba um pedido que
        // já está sendo pago de outro jeito.
        if (
          pedidoAtual.status === "Aguardando pagamento" &&
          String(pedidoAtual.mercadoPagoPaymentId) === String(payment.id)
        ) {
          await pedidoRef.update({ status: "Pagamento recusado" });
          logger.info(
            `Pedido ${pedidoId} com pagamento ${payment.status} — status atualizado`
          );
        }
        res.status(200).send("OK");
        return;
      }

      logger.info(`Pagamento ${paymentId} com status ${payment.status}, nada a fazer`);
      res.status(200).send("OK");
    } catch (err) {
      logger.error("Erro no webhook do Mercado Pago", err);
      // 5xx faz o Mercado Pago reenviar a notificação mais tarde, em vez de
      // considerar entregue e desistir.
      res.status(500).send("Erro interno");
    }
  }
);

/**
 * FUNÇÃO 5 — Notificar cliente sobre o andamento do pedido
 * Dispara só nas transições que interessam ao cliente:
 * - Retirada: status vira "Pronto" → "Pode retirar no balcão".
 * - Entrega: status vira "Saiu para entrega" → avisa que está a caminho do
 *   endereço do cliente. O "Pronto" de um pedido de entrega não
 *   gera push — o cliente não tem nada pra fazer nessa hora.
 * Manda pra todos os tokens FCM salvos em usuarios/{userId}, cadastrados
 * pelo app (NotificationsService) a cada login/refresh de token.
 */
function mensagemDoStatus(pedido) {
  const entrega = pedido.tipoEntrega === "entrega";
  if (!entrega && pedido.status === "Pronto") {
    return {
      title: "Pedido pronto! ☕",
      body: "Pode retirar no balcão da Caffeto.",
    };
  }
  if (entrega && pedido.status === "Saiu para entrega") {
    const destino = textoEnderecoEntrega(pedido.enderecoEntrega);
    return {
      title: "Seu pedido saiu para entrega! 🛵",
      body: destino ? `Está a caminho: ${destino}.` : "Está a caminho do seu endereço.",
    };
  }
  return null;
}

exports.notificarPedidoPronto = onDocumentUpdated(
  { document: "pedidos/{pedidoId}", database: "caffeto", region: "southamerica-east1" },
  async (event) => {
    const antes = event.data.before.data();
    const depois = event.data.after.data();
    if (antes.status === depois.status) return;

    const notification = mensagemDoStatus(depois);
    if (!notification) return;

    const usuarioSnap = await db.collection("usuarios").doc(depois.userId).get();
    const tokens = usuarioSnap.data()?.fcmTokens;
    if (!Array.isArray(tokens) || tokens.length === 0) return;

    const resposta = await admin.messaging().sendEachForMulticast({
      tokens,
      notification,
    });

    // Token inválido/expirado (app desinstalado, etc.) — remove pra não
    // acumular lixo e não tentar de novo nas próximas notificações.
    const tokensInvalidos = resposta.responses
      .map((r, i) => (r.success ? null : tokens[i]))
      .filter(Boolean);
    if (tokensInvalidos.length > 0) {
      await usuarioSnap.ref.update({
        fcmTokens: admin.firestore.FieldValue.arrayRemove(...tokensInvalidos),
      });
    }
  }
);

/**
 * FUNÇÃO 5b — Mandar cada pedido pago pro WhatsApp da loja (controle)
 * Dispara quando o pedido passa de "aguardando/recusado" para "Aguardando
 * preparo" (pagamento aprovado no webhook do Mercado Pago). Usa a API oficial
 * do WhatsApp (Meta) com um modelo aprovado, porque mensagem iniciada pela
 * empresa só pode ser enviada por modelo.
 * Trava contra envio duplicado: o trigger do Firestore pode rodar mais de uma
 * vez pro mesmo evento, então marca `whatsappLoja.status` numa transação
 * antes de enviar e só o primeiro que marcar envia.
 */

// Variável de modelo não aceita quebra de linha, tab nem 4+ espaços seguidos.
function paramWhatsApp(texto, max = 900) {
  const limpo = String(texto || "-")
    .replace(/[\n\r\t]+/g, " ")
    .replace(/ {4,}/g, "   ")
    .trim();
  return limpo.length > max ? `${limpo.slice(0, max - 1)}…` : limpo || "-";
}

function enderecoCompletoWhatsApp(end) {
  if (!end) return "-";
  if (end.cep) {
    const cep = String(end.cep).replace(/^(\d{5})(\d{3})$/, "$1-$2");
    return [
      [end.rua, end.numero, end.complemento].filter(Boolean).join(", "),
      end.bairro,
      [end.cidade, end.uf].filter(Boolean).join("/"),
      `CEP ${cep}`,
    ].filter(Boolean).join(" - ");
  }
  return textoEnderecoEntrega(end) || "-";
}

function telefoneFormatado(tel) {
  const d = String(tel || "").replace(/\D/g, "");
  if (d.length === 11) return `(${d.slice(0, 2)}) ${d.slice(2, 7)}-${d.slice(7)}`;
  if (d.length === 10) return `(${d.slice(0, 2)}) ${d.slice(2, 6)}-${d.slice(6)}`;
  return d || "-";
}

function brl(valor) {
  return `R$ ${Number(valor || 0).toFixed(2).replace(".", ",")}`;
}

exports.enviarPedidoWhatsApp = onDocumentUpdated(
  {
    document: "pedidos/{pedidoId}",
    database: "caffeto",
    region: "southamerica-east1",
    secrets: [WHATSAPP_TOKEN, WHATSAPP_PHONE_NUMBER_ID],
  },
  async (event) => {
    const antes = event.data.before.data();
    const depois = event.data.after.data();
    const pedidoId = event.params.pedidoId;

    const acabouDeSerPago =
      !STATUS_PAGAMENTO_CONFIRMADO.includes(antes.status) &&
      depois.status === "Aguardando preparo";
    if (!acabouDeSerPago) return;

    const token = WHATSAPP_TOKEN.value();
    const phoneNumberId = WHATSAPP_PHONE_NUMBER_ID.value();
    if (!token || token === WHATSAPP_PENDENTE || !phoneNumberId || phoneNumberId === WHATSAPP_PENDENTE) {
      logger.warn(`WhatsApp não configurado — pedido ${pedidoId} não foi enviado para a loja.`);
      return;
    }

    // Reserva o envio (só um disparo passa daqui).
    const pedidoRef = event.data.after.ref;
    const reservado = await db.runTransaction(async (tx) => {
      const snap = await tx.get(pedidoRef);
      if (snap.data()?.whatsappLoja?.status) return false;
      tx.update(pedidoRef, {
        whatsappLoja: { status: "enviando", em: admin.firestore.FieldValue.serverTimestamp() },
      });
      return true;
    });
    if (!reservado) return;

    const itens = (depois.itens || [])
      .map((i) => `${i.qty}x ${i.nome}`)
      .join("; ");
    const parametros = [
      `#${pedidoId.slice(0, 6).toUpperCase()}`,
      depois.nomeCliente || "Cliente",
      telefoneFormatado(depois.telefoneCliente),
      itens,
      brl(depois.total),
      enderecoCompletoWhatsApp(depois.enderecoEntrega),
      depois.metodoPagamento === "PIX" ? "Pix" : "Cartão",
    ].map((t) => ({ type: "text", text: paramWhatsApp(t) }));

    try {
      const resp = await fetch(`${WHATSAPP_GRAPH_API}/${phoneNumberId}/messages`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${token}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          messaging_product: "whatsapp",
          to: WHATSAPP_LOJA,
          type: "template",
          template: {
            name: WHATSAPP_TEMPLATE,
            language: { code: "pt_BR" },
            components: [{ type: "body", parameters: parametros }],
          },
        }),
      });
      const corpo = await resp.json().catch(() => ({}));
      if (!resp.ok) {
        throw new Error(`HTTP ${resp.status}: ${JSON.stringify(corpo?.error || corpo)}`);
      }
      await pedidoRef.update({
        whatsappLoja: {
          status: "enviado",
          em: admin.firestore.FieldValue.serverTimestamp(),
          mensagemId: corpo?.messages?.[0]?.id || null,
        },
      });
      logger.info(`Pedido ${pedidoId} enviado para o WhatsApp da loja.`);
    } catch (err) {
      // Não derruba nada do pedido: fica marcado como erro pra conferir.
      // Sem dado pessoal no log, só o id do pedido e o erro da API.
      logger.error(`Falha ao enviar pedido ${pedidoId} para o WhatsApp da loja`, String(err));
      await pedidoRef.update({
        whatsappLoja: {
          status: "erro",
          em: admin.firestore.FieldValue.serverTimestamp(),
          erro: String(err).slice(0, 500),
        },
      });
    }
  }
);

/**
 * FUNÇÃO 6 — Salvar foto de produto do cardápio
 * Chamada pelo admin na tela de cardápio. A foto passa por aqui (e não vai
 * direto do app pro Storage) porque as regras do Storage não conseguem
 * consultar o banco nomeado "caffeto" pra saber se quem envia é admin.
 * Recebe a imagem em base64 (o app já reduz pra no máximo 1080px), grava
 * em cardapio/{uuid}.jpg e devolve a URL pública pra salvar em imagem_url.
 */
const TAMANHO_MAX_FOTO = 3 * 1024 * 1024;
const TIPOS_FOTO = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp" };

exports.salvarFotoProduto = onCall(
  { region: "southamerica-east1" },
  async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError("unauthenticated", "É preciso estar logado.");
    }
    const perfil = (await db.collection("usuarios").doc(uid).get()).data() || {};
    if (perfil.admin !== true && perfil.master !== true) {
      throw new HttpsError("permission-denied", "Só o admin pode alterar fotos do cardápio.");
    }

    const { imagemBase64, contentType } = request.data || {};
    const extensao = TIPOS_FOTO[contentType];
    if (typeof imagemBase64 !== "string" || !extensao) {
      throw new HttpsError("invalid-argument", "Envie uma imagem JPG, PNG ou WEBP.");
    }
    const buffer = Buffer.from(imagemBase64, "base64");
    if (buffer.length === 0 || buffer.length > TAMANHO_MAX_FOTO) {
      throw new HttpsError("invalid-argument", "A foto precisa ter até 3 MB.");
    }

    const caminho = `cardapio/${crypto.randomUUID()}.${extensao}`;
    const arquivo = admin.storage().bucket().file(caminho);
    await arquivo.save(buffer, {
      contentType,
      metadata: { cacheControl: "public, max-age=31536000" },
    });
    const url = await getDownloadURL(arquivo);
    logger.info(`Foto de produto salva em ${caminho} por ${uid}`);
    return { url };
  }
);
