# Pedido pago → WhatsApp da loja

A função `enviarPedidoWhatsApp` manda cada pedido **pago** para o WhatsApp da
loja (`5511985226689`), pela API oficial do WhatsApp (Meta). Enquanto os
segredos não forem configurados, ela só registra um aviso no log e não envia
nada. O resto do fluxo de pedido continua normal.

## 1. Número que envia

A API precisa de um **número próprio para enviar**, diferente do número que
recebe (11 98522-6689). Esse número não pode estar em uso no app do WhatsApp
nem no WhatsApp Business do celular. Pode ser um chip novo ou um fixo que
receba SMS ou ligação para a verificação.

## 2. Conta na Meta

1. Em https://business.facebook.com, crie (ou use) o portfólio empresarial da Caffeto.
2. Em https://developers.facebook.com, clique em **Criar app** → tipo **Empresa** → adicione o produto **WhatsApp**.
3. Em **WhatsApp → Configuração da API**, adicione e verifique o número que envia (passo 1).
4. Anote o **ID do número de telefone** (Phone number ID).
5. Em **Configurações do negócio → Usuários do sistema**, crie um usuário do
   sistema (administrador), atribua o app e gere um **token permanente** com
   as permissões `whatsapp_business_messaging` e `whatsapp_business_management`.
6. Cadastre uma forma de pagamento na conta do WhatsApp. Mensagens de
   utilidade são cobradas por mensagem pela Meta.

## 3. Modelo de mensagem

Em **WhatsApp Manager → Modelos de mensagem → Criar modelo**:

- Categoria: **Utilidade**
- Nome: `novo_pedido_pago`
- Idioma: **Português (BR)**
- Corpo:

```
Novo pedido pago {{1}}
Cliente: {{2}}
Telefone: {{3}}
Itens: {{4}}
Total: {{5}}
Entrega: {{6}}
Pagamento: {{7}}
```

Envie para aprovação. Costuma levar de minutos a algumas horas.

## 4. Segredos e deploy

```bash
firebase functions:secrets:set WHATSAPP_TOKEN
firebase functions:secrets:set WHATSAPP_PHONE_NUMBER_ID
firebase deploy --only functions
```

Para publicar a função antes de ter a conta pronta, coloque
`PENDENTE_CONFIGURAR` como valor dos dois segredos. Ela fica desligada até
você trocar pelos valores reais e fazer o deploy de novo.

## 5. Conferir

Cada pedido ganha o campo `whatsappLoja.status`: `enviado`, `erro` (com o
motivo em `whatsappLoja.erro`) ou nada, se o WhatsApp não estiver configurado.
Para ver os logs: `firebase functions:log --only enviarPedidoWhatsApp`.
