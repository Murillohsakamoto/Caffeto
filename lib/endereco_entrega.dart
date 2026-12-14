import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

/// WhatsApp da loja (formato internacional, só dígitos: 55 + DDD + número).
const String kWhatsAppLoja = '5511985226689';

/// Abre o WhatsApp da loja com a [mensagem] já escrita. Retorna false se
/// não conseguiu abrir (sem app e sem navegador, por exemplo).
Future<bool> abrirWhatsAppLoja(String mensagem) {
  final uri = Uri.https('wa.me', '/$kWhatsAppLoja', {'text': mensagem});
  return launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// Deixa só os dígitos do CEP.
String limparCep(String cep) => cep.replaceAll(RegExp(r'\D'), '');

/// Formata 8 dígitos como 00000-000.
String formatarCep(String cep) {
  final d = limparCep(cep);
  if (d.length != 8) return cep;
  return '${d.substring(0, 5)}-${d.substring(5)}';
}

/// Resultado da busca de CEP no ViaCEP.
class EnderecoCep {
  final String rua;
  final String bairro;
  final String cidade;
  final String uf;

  const EnderecoCep({
    required this.rua,
    required this.bairro,
    required this.cidade,
    required this.uf,
  });
}

/// Busca rua/bairro/cidade do CEP no ViaCEP. Retorna null se o CEP não
/// existir ou se der erro de rede — nesse caso o cliente digita na mão.
Future<EnderecoCep?> buscarCep(String cep) async {
  final d = limparCep(cep);
  if (d.length != 8) return null;
  try {
    final resp = await http
        .get(Uri.https('viacep.com.br', '/ws/$d/json/'))
        .timeout(const Duration(seconds: 8));
    if (resp.statusCode != 200) return null;
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    if (data['erro'] != null) return null;
    return EnderecoCep(
      rua: (data['logradouro'] as String?) ?? '',
      bairro: (data['bairro'] as String?) ?? '',
      cidade: (data['localidade'] as String?) ?? '',
      uf: (data['uf'] as String?) ?? '',
    );
  } catch (_) {
    return null;
  }
}

/// Texto do endereço de entrega em uma linha. Aceita o formato novo (CEP)
/// e o antigo (prédio/andar/sala) pra pedidos feitos antes da mudança.
String formatarEnderecoEntrega(Map<String, dynamic>? e) {
  if (e == null) return 'Endereço não informado';
  String v(String k) => ((e[k] as String?) ?? '').trim();

  if (v('cep').isNotEmpty) {
    final linha1 = [
      v('rua'),
      v('numero'),
      if (v('complemento').isNotEmpty) v('complemento'),
    ].where((s) => s.isNotEmpty).join(', ');
    final cidadeUf = [v('cidade'), v('uf')].where((s) => s.isNotEmpty).join('/');
    final linha2 = [v('bairro'), cidadeUf].where((s) => s.isNotEmpty).join(' - ');
    return [linha1, linha2, 'CEP ${formatarCep(v('cep'))}']
        .where((s) => s.isNotEmpty)
        .join(' · ');
  }

  // Formato antigo.
  return 'Prédio ${v('predio')} · ${v('andar')}º andar · ${v('sala')}';
}

/// Link do Google Maps para o endereço (só formato novo).
Uri? linkMapsEnderecoEntrega(Map<String, dynamic>? e) {
  if (e == null || ((e['cep'] as String?) ?? '').isEmpty) return null;
  final busca = formatarEnderecoEntrega(e).replaceAll(' · ', ', ');
  return Uri.https('www.google.com', '/maps/search/', {'api': '1', 'query': busca});
}
