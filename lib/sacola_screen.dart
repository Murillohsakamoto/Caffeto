import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'cart_controller.dart';
import 'payment_screen.dart';
import 'main.dart';
import 'login_screen.dart' show abrirLogin;
import 'endereco_entrega.dart';
import 'telefone.dart';

const double kTaxaEntrega = 25.00;
const double kPedidoMinimoEntrega = 10.0;

class SacolaScreen extends StatefulWidget {
  const SacolaScreen({super.key});

  @override
  State<SacolaScreen> createState() => _SacolaScreenState();
}

class _SacolaScreenState extends State<SacolaScreen> {
  bool _finalizando = false;

  // Pedido agora é sempre entrega (retirada no balcão foi desativada).
  // Endereço por CEP: ao completar 8 dígitos busca rua/bairro/cidade no
  // ViaCEP; o cliente completa número e complemento.
  final _cepController = TextEditingController();
  final _ruaController = TextEditingController();
  final _numeroController = TextEditingController();
  final _complementoController = TextEditingController();
  final _bairroController = TextEditingController();
  final _cidadeController = TextEditingController();
  final _ufController = TextEditingController();
  bool _buscandoCep = false;
  // Telefone do cliente (perfil). Vai junto no pedido pra entrega/loja
  // conseguirem falar com ele.
  String? _telefone;
  bool _cepNaoEncontrado = false;
  String _ultimoCepBuscado = '';

  @override
  void initState() {
    super.initState();
    CartController.instance.addListener(_onCartChanged);
  }

  void _onCartChanged() => setState(() {});

  @override
  void dispose() {
    CartController.instance.removeListener(_onCartChanged);
    _cepController.dispose();
    _ruaController.dispose();
    _numeroController.dispose();
    _complementoController.dispose();
    _bairroController.dispose();
    _cidadeController.dispose();
    _ufController.dispose();
    super.dispose();
  }

  Future<void> _onCepChanged(String valor) async {
    setState(() {});
    final cep = limparCep(valor);
    if (cep.length != 8 || cep == _ultimoCepBuscado) return;
    _ultimoCepBuscado = cep;
    setState(() {
      _buscandoCep = true;
      _cepNaoEncontrado = false;
    });
    final resultado = await buscarCep(cep);
    if (!mounted || limparCep(_cepController.text) != cep) return;
    setState(() {
      _buscandoCep = false;
      if (resultado == null) {
        _cepNaoEncontrado = true;
        return;
      }
      _ruaController.text = resultado.rua;
      _bairroController.text = resultado.bairro;
      _cidadeController.text = resultado.cidade;
      _ufController.text = resultado.uf;
    });
  }

  // Gerado na primeira tentativa de finalizar e reaproveitado em qualquer
  // retentativa (rede lenta, timeout) dessa mesma finalização — evita criar
  // dois pedidos iguais se o app chamar isso de novo antes de saber se a
  // primeira chamada deu certo. `set` com o mesmo id é seguro de repetir.
  DocumentReference<Map<String, dynamic>>? _pedidoEmCriacao;

  bool get _enderecoValido =>
      limparCep(_cepController.text).length == 8 &&
      _ruaController.text.trim().isNotEmpty &&
      _numeroController.text.trim().isNotEmpty &&
      _bairroController.text.trim().isNotEmpty &&
      _cidadeController.text.trim().isNotEmpty;

  Map<String, String> get _enderecoEntrega => {
        'cep': limparCep(_cepController.text),
        'rua': _ruaController.text.trim(),
        'numero': _numeroController.text.trim(),
        'complemento': _complementoController.text.trim(),
        'bairro': _bairroController.text.trim(),
        'cidade': _cidadeController.text.trim(),
        'uf': _ufController.text.trim().toUpperCase(),
      };

  double get _totalComTaxa => CartController.instance.total + kTaxaEntrega;

  bool get _atingePedidoMinimo =>
      CartController.instance.total >= kPedidoMinimoEntrega;

  Future<void> _criarPedidoEPagar() async {
    if (_finalizando) return; // trava contra duplo toque antes do rebuild
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;
    if (!_enderecoValido || !_atingePedidoMinimo) return;
    final telefone = _telefone;
    if (telefone == null || !telefoneValido(telefone)) return;

    final cart = CartController.instance;
    final total = _totalComTaxa;

    setState(() => _finalizando = true);
    try {
      final docRef = _pedidoEmCriacao ??= db.collection('pedidos').doc();

      // Nome do cliente vai junto no pedido pra cozinha/entrega saberem pra
      // quem é — eles não têm permissão de ler o perfil (usuarios/{uid}).
      String nomeCliente = user.displayName ?? '';
      try {
        final perfil = await db.collection('usuarios').doc(user.uid).get();
        final nomePerfil = perfil.data()?['nome'] as String?;
        if (nomePerfil != null && nomePerfil.trim().isNotEmpty) {
          nomeCliente = nomePerfil.trim();
        }
      } catch (_) {
        // Sem o perfil segue com o nome da conta (ou vazio) — não pode
        // travar o pedido por isso.
      }

      await docRef.set({
        'userId': user.uid,
        if (nomeCliente.isNotEmpty) 'nomeCliente': nomeCliente,
        'telefoneCliente': telefone,
        'itens': cart.items
            .map(
              (i) => {
                'nome': i['name'],
                'preco': i['price'],
                'qty': i['qty'],
                'imageUrl': i['imageUrl'],
                // Combo: guarda o que tinha dentro no momento da compra, pra
                // cozinha saber o que montar sem depender da definição atual
                // do combo (que pode mudar depois).
                if (i['itensCombo'] != null) 'itensCombo': i['itensCombo'],
              },
            )
            .toList(),
        'total': total,
        'status': 'Aguardando pagamento',
        'horarioRetirada': null,
        'tipoEntrega': 'entrega',
        'taxaEntrega': kTaxaEntrega,
        'enderecoEntrega': _enderecoEntrega,
        'criadoEm': FieldValue.serverTimestamp(),
      });

      cart.clear();
      _pedidoEmCriacao = null; // próximo pedido precisa de um id novo

      if (mounted) {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => PaymentScreen(orderId: docRef.id, total: total),
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('Erro ao criar pedido. Tente novamente.'),
            backgroundColor: Colors.red.shade700,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _finalizando = false);
    }
  }

  /// Garante que o cliente tem telefone no perfil. Quem entrou com Google
  /// não passou pelo cadastro, então pede aqui uma vez e já salva no perfil.
  /// Retorna null se o cliente cancelar.
  Future<String?> _garantirTelefone() async {
    if (_telefone != null && telefoneValido(_telefone!)) return _telefone;
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return null;

    try {
      final perfil = await db.collection('usuarios').doc(user.uid).get();
      final salvo = (perfil.data()?['telefone'] as String?) ?? '';
      if (telefoneValido(salvo)) {
        _telefone = limparTelefone(salvo);
        return _telefone;
      }
    } catch (_) {
      // Sem conseguir ler o perfil, pede o telefone abaixo.
    }
    if (!mounted) return null;

    final controller = TextEditingController();
    String? erro;
    final digitado = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text(
            'Qual é o seu telefone?',
            style: TextStyle(fontWeight: FontWeight.w800),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Precisamos dele para falar com você sobre a entrega.',
                style: TextStyle(fontSize: 13, color: Color(0xFF9E9E9E)),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: controller,
                keyboardType: TextInputType.phone,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: 'Telefone com DDD',
                  hintText: '(11) 98765-4321',
                  errorText: erro,
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text(
                'Cancelar',
                style: TextStyle(color: Color(0xFF9E9E9E)),
              ),
            ),
            ElevatedButton(
              onPressed: () {
                if (!telefoneValido(controller.text)) {
                  setDialogState(() => erro = 'Use DDD + número');
                  return;
                }
                Navigator.pop(ctx, limparTelefone(controller.text));
              },
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFC8A96E),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                ),
                elevation: 0,
              ),
              child: const Text(
                'Salvar',
                style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ),
      ),
    );
    // Sem dispose aqui: o diálogo ainda está animando a saída e usa o
    // controller; ele é liberado junto com o resto quando sair da tela.
    if (digitado == null) return null;

    try {
      await db
          .collection('usuarios')
          .doc(user.uid)
          .set({'telefone': digitado}, SetOptions(merge: true));
    } catch (_) {
      // Não salvou no perfil, mas segue com o pedido — vai no pedido mesmo.
    }
    _telefone = digitado;
    return digitado;
  }

  Future<void> _confirmarFinalizacao() async {
    final telefone = await _garantirTelefone();
    if (telefone == null || !mounted) return;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text(
          'Confirmar pedido',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
        content: Text(
          'Total: R\$ ${_totalComTaxa.toStringAsFixed(2).replaceAll('.', ',')}\n'
          'Entrega em: ${formatarEnderecoEntrega(_enderecoEntrega)}\n\n'
          'Pagar no app ou enviar o pedido pelo WhatsApp?',
          style: const TextStyle(fontSize: 14, color: Color(0xFF9E9E9E)),
        ),
        actionsOverflowDirection: VerticalDirection.up,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text(
              'Cancelar',
              style: TextStyle(color: Color(0xFF9E9E9E)),
            ),
          ),
          OutlinedButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              _pedirPeloWhatsApp();
            },
            icon: const Icon(Icons.chat_outlined, color: Color(0xFF25D366)),
            label: const Text(
              'Pedir pelo WhatsApp',
              style: TextStyle(
                color: Color(0xFF1A1A1A),
                fontWeight: FontWeight.w700,
              ),
            ),
            style: OutlinedButton.styleFrom(
              side: const BorderSide(color: Color(0xFF25D366)),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
            ),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              _criarPedidoEPagar();
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFC8A96E),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              elevation: 0,
            ),
            child: const Text(
              'Ir para pagamento',
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Manda o pedido (itens, total e endereço) pro WhatsApp da loja. Não cria
  /// o pedido no app nem cobra — a loja combina pagamento pela conversa.
  Future<void> _pedirPeloWhatsApp() async {
    final itens = CartController.instance.items
        .map((i) => '${i['qty']}x ${i['name']}')
        .join('\n');
    final total = _totalComTaxa.toStringAsFixed(2).replaceAll('.', ',');
    final mensagem = 'Olá, Caffeto! Quero fazer um pedido:\n'
        '$itens\n'
        'Total com entrega: R\$ $total\n'
        'Entregar em: ${formatarEnderecoEntrega(_enderecoEntrega)}';
    final abriu = await abrirWhatsAppLoja(mensagem);
    if (!abriu && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Não foi possível abrir o WhatsApp.')),
      );
    }
  }

  Widget _campo(
    TextEditingController controller,
    String label, {
    TextInputType? keyboardType,
    ValueChanged<String>? onChanged,
    Widget? suffix,
  }) {
    return TextField(
      controller: controller,
      keyboardType: keyboardType,
      onChanged: onChanged ?? (_) => setState(() {}),
      decoration: InputDecoration(
        labelText: label,
        isDense: true,
        suffixIcon: suffix,
      ),
    );
  }

  Widget _buildEnderecoEntrega() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Endereço de entrega',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w800,
              color: Color(0xFF1A1A1A),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              Expanded(
                child: _campo(
                  _cepController,
                  'CEP',
                  keyboardType: TextInputType.number,
                  onChanged: _onCepChanged,
                  suffix: _buscandoCep
                      ? const Padding(
                          padding: EdgeInsets.all(12),
                          child: SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Color(0xFFC8A96E),
                            ),
                          ),
                        )
                      : null,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _campo(
                  _numeroController,
                  'Número',
                  keyboardType: TextInputType.text,
                ),
              ),
            ],
          ),
          if (_cepNaoEncontrado)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'CEP não encontrado. Confira ou preencha o endereço abaixo.',
                style: TextStyle(fontSize: 12, color: Colors.red.shade700),
              ),
            ),
          const SizedBox(height: 8),
          _campo(_ruaController, 'Rua'),
          const SizedBox(height: 8),
          _campo(_complementoController, 'Complemento (opcional)'),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: _campo(_bairroController, 'Bairro')),
              const SizedBox(width: 8),
              Expanded(child: _campo(_cidadeController, 'Cidade')),
              const SizedBox(width: 8),
              SizedBox(width: 56, child: _campo(_ufController, 'UF')),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            'Taxa de entrega: R\$ ${kTaxaEntrega.toStringAsFixed(2).replaceAll('.', ',')}'
            ' · Pedido mínimo: R\$ ${kPedidoMinimoEntrega.toStringAsFixed(2).replaceAll('.', ',')}',
            style: const TextStyle(fontSize: 12, color: Color(0xFF9E9E9E)),
          ),
          if (!_atingePedidoMinimo)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Adicione mais R\$ ${(kPedidoMinimoEntrega - CartController.instance.total).toStringAsFixed(2).replaceAll('.', ',')} para liberar a entrega.',
                style: TextStyle(fontSize: 12, color: Colors.red.shade700),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final logado = FirebaseAuth.instance.currentUser != null;
    final items = CartController.instance.items;

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        title: const Text(
          'Sacola',
          style: TextStyle(
            color: Color(0xFF1A1A1A),
            fontWeight: FontWeight.w800,
            fontSize: 20,
          ),
        ),
        actions: [
          if (items.isNotEmpty)
            TextButton(
              onPressed: () => CartController.instance.clear(),
              child: const Text(
                'Limpar',
                style: TextStyle(
                  color: Color(0xFFC8A96E),
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      ),
      body: items.isEmpty
          ? const Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    Icons.shopping_bag_outlined,
                    size: 80,
                    color: Color(0xFFC8A96E),
                  ),
                  SizedBox(height: 16),
                  Text(
                    'Sua sacola está vazia',
                    style: TextStyle(fontSize: 16, color: Color(0xFF9E9E9E)),
                  ),
                  SizedBox(height: 8),
                  Text(
                    'Adicione produtos para começar',
                    style: TextStyle(fontSize: 13, color: Color(0xFFBBBBBB)),
                  ),
                ],
              ),
            )
          : Column(
              children: [
                Expanded(
                  child: ListView.separated(
                    padding: const EdgeInsets.all(16),
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (context, index) {
                      final item = items[index];
                      final imageUrl = item['imageUrl'] as String?;
                      final price = (item['price'] as num)
                          .toDouble()
                          .toStringAsFixed(2)
                          .replaceAll('.', ',');

                      return Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF5F0E8),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 60,
                              height: 60,
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: imageUrl != null
                                  ? CachedNetworkImage(
                                      imageUrl: imageUrl,
                                      fit: BoxFit.cover,
                                      placeholder: (_, _) => const Center(
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: Color(0xFFC8A96E),
                                        ),
                                      ),
                                      errorWidget: (_, _, _) => const Icon(
                                        Icons.coffee,
                                        color: Color(0xFFC8A96E),
                                        size: 32,
                                      ),
                                    )
                                  : const Icon(
                                      Icons.coffee,
                                      color: Color(0xFFC8A96E),
                                      size: 32,
                                    ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item['name'] as String,
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Text(
                                    'R\$ $price',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      color: Color(0xFFC8A96E),
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Row(
                              children: [
                                GestureDetector(
                                  onTap: () =>
                                      CartController.instance.decrement(index),
                                  child: Container(
                                    width: 28,
                                    height: 28,
                                    decoration: BoxDecoration(
                                      border: Border.all(
                                        color: const Color(0xFFC8A96E),
                                      ),
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Icon(
                                      Icons.remove,
                                      size: 16,
                                      color: Color(0xFFC8A96E),
                                    ),
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                  ),
                                  child: Text(
                                    '${item['qty']}',
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                                GestureDetector(
                                  onTap: () =>
                                      CartController.instance.increment(index),
                                  child: Container(
                                    width: 28,
                                    height: 28,
                                    decoration: const BoxDecoration(
                                      color: Color(0xFFC8A96E),
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Icon(
                                      Icons.add,
                                      size: 16,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                Container(
                  // Formulário de endereço é alto: limita a altura e deixa
                  // rolar, senão estoura a tela no celular com o teclado aberto.
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.of(context).size.height * 0.6,
                  ),
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    border: Border(top: BorderSide(color: Color(0xFFEEEEEE))),
                  ),
                  child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    children: [
                      if (logado) ...[
                        _buildEnderecoEntrega(),
                        const SizedBox(height: 12),
                      ],
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Total',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          Text(
                            'R\$ ${_totalComTaxa.toStringAsFixed(2).replaceAll('.', ',')}',
                            style: const TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFFC8A96E),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        height: 52,
                        child: ElevatedButton(
                          onPressed: !logado
                              ? () => abrirLogin(context)
                              : (_finalizando ||
                                      !_enderecoValido ||
                                      !_atingePedidoMinimo)
                                  ? null
                                  : _confirmarFinalizacao,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFFC8A96E),
                            disabledBackgroundColor: const Color(0xFFE0C99A),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(30),
                            ),
                            elevation: 0,
                          ),
                          child: _finalizando
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    color: Colors.white,
                                    strokeWidth: 2,
                                  ),
                                )
                              : Text(
                                  logado
                                      ? 'Finalizar Pedido'
                                      : 'Entrar para finalizar',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                        ),
                      ),
                    ],
                  ),
                  ),
                ),
              ],
            ),
    );
  }
}
