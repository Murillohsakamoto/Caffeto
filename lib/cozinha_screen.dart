import 'dart:async';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'main.dart';
import 'gerenciar_cardapio_screen.dart';
import 'horarios_retirada_screen.dart';
import 'notifications_service.dart';
import 'endereco_entrega.dart';

const _prazoRetirada = Duration(minutes: 20);

// Pedidos que ainda estão "na mesa" da cozinha. "Saiu para entrega" fica
// visível na aba Entregas até alguém marcar como entregue.
const _statusAtivos = [
  'Aguardando preparo',
  'Em preparo',
  'Pronto',
  'Saiu para entrega',
];

class CozinhaScreen extends StatelessWidget {
  /// true quando essa é a tela de entrada da conta (admin/cozinha caem
  /// direto aqui ao logar, via _AuthGate) — nesse caso não existe rota de
  /// "voltar" e é essa tela que precisa oferecer o menu (sair, config).
  /// false quando é só um preview aberto de dentro do Perfil do cliente
  /// ("Modo Cozinha"), onde o botão de voltar faz sentido de novo.
  final bool isRoot;
  final bool isAdmin;

  const CozinhaScreen({super.key, this.isRoot = false, this.isAdmin = false});

  Future<void> _sair(BuildContext context) async {
    final confirmar = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Sair', style: TextStyle(fontWeight: FontWeight.w800)),
        content: const Text('Tem certeza que deseja sair da conta?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar', style: TextStyle(color: Color(0xFF9E9E9E))),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              elevation: 0,
            ),
            child: const Text('Sair', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    if (confirmar == true) {
      await NotificationsService.instance.signOut();
      // authStateChanges em CaffetoApp cuida da navegação de volta ao login
    }
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
      backgroundColor: const Color(0xFFF5F0E8),
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0,
        automaticallyImplyLeading: !isRoot,
        leading: isRoot
            ? null
            : IconButton(
                icon: const Icon(
                  Icons.arrow_back_ios,
                  color: Color(0xFF1A1A1A),
                  size: 20,
                ),
                onPressed: () => Navigator.pop(context),
              ),
        title: const Text(
          'Cozinha',
          style: TextStyle(
            color: Color(0xFF1A1A1A),
            fontWeight: FontWeight.w800,
            fontSize: 20,
          ),
        ),
        actions: isRoot
            ? [
                PopupMenuButton<String>(
                  icon: const Icon(Icons.more_vert, color: Color(0xFF1A1A1A)),
                  onSelected: (value) {
                    switch (value) {
                      case 'tempo':
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const GerenciarCardapioScreen()),
                        );
                        break;
                      case 'horarios':
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const HorariosRetiradaScreen()),
                        );
                        break;
                      case 'sair':
                        _sair(context);
                        break;
                    }
                  },
                  itemBuilder: (context) => [
                    if (isAdmin) ...[
                      const PopupMenuItem(
                        value: 'tempo',
                        child: Text('Tempo estimado de preparo'),
                      ),
                      const PopupMenuItem(
                        value: 'horarios',
                        child: Text('Horários de retirada'),
                      ),
                      const PopupMenuDivider(),
                    ],
                    const PopupMenuItem(value: 'sair', child: Text('Sair')),
                  ],
                ),
              ]
            : null,
        bottom: const TabBar(
          labelColor: Color(0xFF1A1A1A),
          unselectedLabelColor: Color(0xFF9E9E9E),
          indicatorColor: Color(0xFFC8A96E),
          labelStyle: TextStyle(fontWeight: FontWeight.w800),
          tabs: [
            Tab(icon: Icon(Icons.storefront_outlined), text: 'Retiradas'),
            Tab(icon: Icon(Icons.delivery_dining_outlined), text: 'Entregas'),
          ],
        ),
      ),
      body: StreamBuilder<QuerySnapshot>(
        stream: db
            .collection('pedidos')
            .where('status', whereIn: _statusAtivos)
            .snapshots(),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(
              child: CircularProgressIndicator(color: Color(0xFFC8A96E)),
            );
          }

          if (snapshot.hasError) {
            return const Center(
              child: Text(
                'Erro ao carregar pedidos.',
                style: TextStyle(color: Color(0xFF9E9E9E), fontSize: 14),
              ),
            );
          }

          final docs = List<QueryDocumentSnapshot>.from(
            snapshot.data?.docs ?? [],
          );

          docs.sort((a, b) {
            final aTs =
                (a.data() as Map<String, dynamic>)['criadoEm'] as Timestamp?;
            final bTs =
                (b.data() as Map<String, dynamic>)['criadoEm'] as Timestamp?;
            if (aTs == null && bTs == null) return 0;
            if (aTs == null) return 1;
            if (bTs == null) return -1;
            return aTs.compareTo(bTs);
          });

          bool ehEntrega(QueryDocumentSnapshot d) =>
              (d.data() as Map<String, dynamic>)['tipoEntrega'] == 'entrega';
          final retiradas = docs.where((d) => !ehEntrega(d)).toList();
          final entregas = docs.where(ehEntrega).toList();

          return TabBarView(
            children: [
              _buildLista(retiradas, entrega: false),
              _buildLista(entregas, entrega: true),
            ],
          );
        },
      ),
      ),
    );
  }

  Widget _buildLista(List<QueryDocumentSnapshot> docs, {required bool entrega}) {
    if (docs.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              entrega ? Icons.delivery_dining_outlined : Icons.coffee_maker_outlined,
              size: 72,
              color: const Color(0xFFD9D9D9),
            ),
            const SizedBox(height: 16),
            Text(
              entrega ? 'Nenhuma entrega no momento' : 'Nenhuma retirada no momento',
              style: const TextStyle(color: Color(0xFF9E9E9E), fontSize: 15),
            ),
            const SizedBox(height: 4),
            const Text(
              'Os pedidos pagos aparecem aqui em tempo real',
              style: TextStyle(color: Color(0xFFBBBBBB), fontSize: 12),
            ),
          ],
        ),
      );
    }

    return Column(
      children: [
        _buildSummaryBar(docs, entrega: entrega),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.all(16),
            itemCount: docs.length,
            itemBuilder: (context, index) {
              final doc = docs[index];
              return _OrderCard(
                key: ValueKey(doc.id),
                docId: doc.id,
                data: doc.data() as Map<String, dynamic>,
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildSummaryBar(List<QueryDocumentSnapshot> docs, {required bool entrega}) {
    int contar(String status) => docs
        .where((d) => (d.data() as Map<String, dynamic>)['status'] == status)
        .length;

    return Container(
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _summaryChip('${contar('Aguardando preparo')} aguardando', const Color(0xFFFF9800)),
            const SizedBox(width: 8),
            _summaryChip('${contar('Em preparo')} em preparo', const Color(0xFF2196F3)),
            const SizedBox(width: 8),
            _summaryChip('${contar('Pronto')} prontos', const Color(0xFF4CAF50)),
            if (entrega) ...[
              const SizedBox(width: 8),
              _summaryChip('${contar('Saiu para entrega')} a caminho', const Color(0xFF9C27B0)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _summaryChip(String label, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _OrderCard extends StatefulWidget {
  final String docId;
  final Map<String, dynamic> data;

  const _OrderCard({super.key, required this.docId, required this.data});

  @override
  State<_OrderCard> createState() => _OrderCardState();
}

class _OrderCardState extends State<_OrderCard> {
  bool _updating = false;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    // Atualiza o contador de retirada periodicamente enquanto a tela
    // estiver aberta (não precisa de segundo em segundo, é só pra cozinha
    // acompanhar se o pedido está ficando parado no balcão).
    _ticker = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  Color _statusColor(String status) {
    switch (status) {
      case 'Aguardando preparo':
        return const Color(0xFFFF9800);
      case 'Em preparo':
        return const Color(0xFF2196F3);
      case 'Pronto':
        return const Color(0xFF4CAF50);
      case 'Saiu para entrega':
        return const Color(0xFF9C27B0);
      default:
        return const Color(0xFF9C27B0);
    }
  }

  Future<void> _updateStatus(String newStatus) async {
    setState(() => _updating = true);
    try {
      final update = <String, dynamic>{'status': newStatus};
      if (newStatus == 'Em preparo') {
        update['iniciadoEm'] = FieldValue.serverTimestamp();
      } else if (newStatus == 'Pronto') {
        update['prontoEm'] = FieldValue.serverTimestamp();
      } else if (newStatus == 'Saiu para entrega') {
        // A Cloud Function notificarPedidoPronto avisa o cliente por push.
        update['saiuParaEntregaEm'] = FieldValue.serverTimestamp();
      } else if (newStatus == 'Entregue') {
        update['entregueEm'] = FieldValue.serverTimestamp();
      }
      await db.collection('pedidos').doc(widget.docId).update(update);
      if (mounted) setState(() => _updating = false);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text('Erro ao atualizar pedido.'),
            backgroundColor: Colors.red.shade700,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
        );
        setState(() => _updating = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = widget.data['status'] as String? ?? '';
    final tipoEntrega = widget.data['tipoEntrega'] as String? ?? 'retirada';
    final itens = (widget.data['itens'] as List<dynamic>?) ?? [];
    final total = (widget.data['total'] as num?)?.toDouble() ?? 0.0;
    final metodo = widget.data['metodoPagamento'] as String? ?? '';
    final shortId = widget.docId
        .substring(0, widget.docId.length.clamp(0, 6))
        .toUpperCase();
    final ts = widget.data['criadoEm'] as Timestamp?;
    final hora = ts != null
        ? '${ts.toDate().hour.toString().padLeft(2, '0')}:${ts.toDate().minute.toString().padLeft(2, '0')}'
        : '--:--';

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.06),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: _statusColor(status).withValues(alpha: 0.1),
              borderRadius: const BorderRadius.vertical(
                top: Radius.circular(16),
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: _statusColor(status),
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  'Pedido #$shortId',
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 15,
                    color: Color(0xFF1A1A1A),
                  ),
                ),
                const Spacer(),
                Text(
                  hora,
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF9E9E9E),
                  ),
                ),
                if (metodo.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      metodo,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF9E9E9E),
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                Text(
                  status,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: _statusColor(status),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildClienteEEndereco(tipoEntrega),
                ...itens.map((item) {
                  final i = item as Map<String, dynamic>;
                  final itensCombo = i['itensCombo'] as List<dynamic>?;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          width: 28,
                          height: 28,
                          decoration: const BoxDecoration(
                            color: Color(0xFFF5F0E8),
                            shape: BoxShape.circle,
                          ),
                          child: Center(
                            child: Text(
                              '${i['qty']}x',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                                color: Color(0xFFC8A96E),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                i['nome'] as String? ?? '',
                                style: const TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF1A1A1A),
                                ),
                              ),
                              if (itensCombo != null && itensCombo.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 2),
                                  child: Text(
                                    itensCombo
                                        .map((c) => '${c['qty']}x ${c['nome']}')
                                        .join(', '),
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Color(0xFF9E9E9E),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  );
                }),
                const Divider(color: Color(0xFFEEEEEE), height: 20),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'Total pago',
                      style: TextStyle(color: Color(0xFF9E9E9E), fontSize: 13),
                    ),
                    Text(
                      'R\$ ${total.toStringAsFixed(2).replaceAll('.', ',')}',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFFC8A96E),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                _buildRetiradaInfo(status),
                const SizedBox(height: 12),
                _buildActionButton(status, tipoEntrega),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Nome do cliente e, se for entrega, o endereço completo em destaque —
  /// é o que a cozinha/entregador precisa pra levar o pedido.
  Widget _buildClienteEEndereco(String tipoEntrega) {
    final nomeCliente = (widget.data['nomeCliente'] as String?) ?? '';
    final endereco = widget.data['enderecoEntrega'] as Map<String, dynamic>?;
    final temNome = nomeCliente.isNotEmpty;

    if (tipoEntrega != 'entrega') {
      if (!temNome) return const SizedBox.shrink();
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Row(
          children: [
            const Icon(Icons.person_outline, size: 16, color: Color(0xFF9E9E9E)),
            const SizedBox(width: 6),
            Text(nomeCliente,
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
          ],
        ),
      );
    }

    String campo(String chave) {
      final v = (endereco?[chave] as String?)?.trim() ?? '';
      return v.isEmpty ? '-' : v;
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF9C27B0).withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF9C27B0).withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.location_on_outlined, size: 18, color: Color(0xFF9C27B0)),
              const SizedBox(width: 6),
              const Text('ENTREGAR EM',
                  style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.5,
                      color: Color(0xFF9C27B0))),
              const Spacer(),
              if (temNome)
                Flexible(
                  child: Text(nomeCliente,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (endereco != null && endereco['cep'] != null)
            Text(
              formatarEnderecoEntrega(endereco),
              style: const TextStyle(
                  fontSize: 15, fontWeight: FontWeight.w800, color: Color(0xFF1A1A1A)),
            )
          else
            Row(
              children: [
                _campoEndereco('Prédio', campo('predio')),
                _campoEndereco('Andar', campo('andar')),
                _campoEndereco('Sala', campo('sala')),
              ],
            ),
        ],
      ),
    );
  }

  Widget _campoEndereco(String rotulo, String valor) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(rotulo,
              style: const TextStyle(fontSize: 11, color: Color(0xFF9E9E9E))),
          Text(valor,
              style: const TextStyle(
                  fontSize: 16, fontWeight: FontWeight.w800, color: Color(0xFF1A1A1A))),
        ],
      ),
    );
  }

  Widget _buildRetiradaInfo(String status) {
    final horario = widget.data['horarioRetirada'] as String?;
    final prontoEm = widget.data['prontoEm'] as Timestamp?;
    final tipoEntrega = widget.data['tipoEntrega'] as String? ?? 'retirada';

    String? countdownText;
    Color countdownColor = const Color(0xFF9E9E9E);
    if (status == 'Pronto' && prontoEm != null && tipoEntrega != 'entrega') {
      final prazo = prontoEm.toDate().add(_prazoRetirada);
      final restante = prazo.difference(DateTime.now());
      if (restante.isNegative) {
        countdownText = 'Atrasado ${restante.abs().inMinutes}min';
        countdownColor = const Color(0xFFE53935);
      } else {
        countdownText = 'Retirar em ${restante.inMinutes}min';
        countdownColor = const Color(0xFF4CAF50);
      }
    }

    final String label;
    if (tipoEntrega == 'entrega') {
      // O endereço já aparece em destaque no topo do card.
      final saiuEm = widget.data['saiuParaEntregaEm'] as Timestamp?;
      label = saiuEm != null
          ? 'Saiu para entrega às ${saiuEm.toDate().hour.toString().padLeft(2, '0')}:${saiuEm.toDate().minute.toString().padLeft(2, '0')}'
          : 'Pedido de entrega';
    } else if (horario != null) {
      label = 'Retirada às $horario';
    } else {
      label = 'Retirada imediata';
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Color(0xFF9E9E9E),
              ),
            ),
          ),
          if (countdownText != null)
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: countdownColor.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Text(
                countdownText,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: countdownColor,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildActionButton(String status, String tipoEntrega) {
    if (_updating) {
      return const Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
            color: Color(0xFFC8A96E),
            strokeWidth: 2,
          ),
        ),
      );
    }
    if (status == 'Aguardando preparo') {
      return SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: () => _updateStatus('Em preparo'),
          icon: const Icon(Icons.coffee_maker_outlined, size: 18),
          label: const Text('Iniciar preparo'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF2196F3),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            elevation: 0,
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
        ),
      );
    }
    if (status == 'Em preparo') {
      return SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: () => _updateStatus('Pronto'),
          icon: const Icon(Icons.check_circle_outline, size: 18),
          label: const Text('Marcar como pronto'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF4CAF50),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            elevation: 0,
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
        ),
      );
    }
    if (status == 'Pronto' && tipoEntrega == 'entrega') {
      return SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: () => _updateStatus('Saiu para entrega'),
          icon: const Icon(Icons.delivery_dining_outlined, size: 18),
          label: const Text('Saiu para entrega (avisa o cliente)'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF9C27B0),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            elevation: 0,
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
        ),
      );
    }
    if (status == 'Saiu para entrega') {
      return SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: () => _updateStatus('Entregue'),
          icon: const Icon(Icons.done_all, size: 18),
          label: const Text('Marcar como entregue'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF4CAF50),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            elevation: 0,
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
        ),
      );
    }
    if (status == 'Pronto') {
      return SizedBox(
        width: double.infinity,
        child: ElevatedButton.icon(
          onPressed: () => _updateStatus('Entregue'),
          icon: const Icon(Icons.delivery_dining_outlined, size: 18),
          label: const Text('Marcar como entregue'),
          style: ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF9C27B0),
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            elevation: 0,
            padding: const EdgeInsets.symmetric(vertical: 12),
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }
}
