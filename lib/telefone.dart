/// Telefone do cliente: guardado só com dígitos (DDD + número, sem o 55),
/// ex.: 11987654321. Fixo tem 10 dígitos, celular 11.
library;

String limparTelefone(String telefone) {
  var d = telefone.replaceAll(RegExp(r'\D'), '');
  // Aceita quem digitar com +55 na frente.
  if (d.length > 11 && d.startsWith('55')) d = d.substring(2);
  return d;
}

/// DDD sem zero e 10 ou 11 dígitos no total (celular começa com 9).
/// Mesma regra do firestore.rules (telefoneClienteValido).
bool telefoneValido(String telefone) {
  final d = limparTelefone(telefone);
  if (d.length != 10 && d.length != 11) return false;
  if (d[0] == '0' || d[1] == '0') return false; // DDD não tem zero
  if (d.length == 11 && d[2] != '9') return false;
  return true;
}

/// (11) 98765-4321 ou (11) 3456-7890.
String formatarTelefone(String telefone) {
  final d = limparTelefone(telefone);
  if (d.length == 11) {
    return '(${d.substring(0, 2)}) ${d.substring(2, 7)}-${d.substring(7)}';
  }
  if (d.length == 10) {
    return '(${d.substring(0, 2)}) ${d.substring(2, 6)}-${d.substring(6)}';
  }
  return telefone;
}
