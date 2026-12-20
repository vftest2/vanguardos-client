// VanguardOS: aba propria na tela inicial do cliente.
//
// - Tecnico (entrou com o login do console): lista as maquinas das empresas com status, saude,
//   desempenho (CPU/RAM/disco), alertas e pedidos de suporte; abre detalhes e conecta com um clique.
// - Usuario de uma maquina com o agente VanguardOS: "Falar com o suporte". A mensagem vira chamado
//   no console e o tecnico responde por la (ou por esta mesma aba no cliente dele).
//   O agente grava a chave desta maquina em %ProgramData%\VanguardOS Support\support.key.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher_string.dart';
import 'package:window_manager/window_manager.dart';

import '../../common.dart';
import '../../models/peer_tab_model.dart';
import '../../desktop/pages/connection_page.dart';
import '../../models/platform_model.dart';
import '../../models/server_model.dart';
import '../../models/state_model.dart';

const String kVgApiDefault = 'https://srv2230365.hstgr.cloud';
const String _kTokenOpt = 'vg-console-token';
const String _kUserOpt = 'vg-console-user';
const String _kSupportNameOpt = 'vg-support-name';

// Navegacao da area do tecnico, mostrada na coluna da esquerda da tela inicial (VgSidebarNav).
final ValueNotifier<int> vgSection = ValueNotifier<int>(0); // 0 maquinas, 1 conversas, 2 chamados
final ValueNotifier<bool> vgTechLoggedIn = ValueNotifier<bool>(false);

const List<List<Object>> _vgSections = [
  ['Maquinas', Icons.computer_outlined],
  ['Conversas', Icons.chat_bubble_outline],
  ['Chamados', Icons.confirmation_number_outlined],
];

const String _kVgBuild = String.fromEnvironment('VG_BUILD'); // tag do release, posta pelo CI

bool? _vgGateCache;

bool _isQuickSupport() {
  // O executavel empacotado repassa o proprio nome nesta variavel (libs/portable).
  final n = (Platform.environment['RUSTDESK_APPNAME'] ?? '').toLowerCase();
  return n.contains('-qs-') || n.contains('-qs.exe') || n.contains('_qs.exe');
}

/// Tela de login antes de tudo so no VanguardOS de tecnico: fora do suporte rapido e sem a chave de
/// suporte que o agente grava nas maquinas de cliente (essas mostram o ID e o "Falar com o suporte").
bool vgLoginRequired() => _vgGateCache ??= Platform.isWindows &&
    !bind.isIncomingOnly() &&
    !_isQuickSupport() &&
    !_vgAgentInstalled() &&
    _readSupportKey() == null;

/// Maquina de cliente = tem o agente. A chave de suporte so chega alguns minutos depois de instalar
/// (ou de reinstalar), entao o que decide e a pasta do agente, que qualquer usuario do Windows enxerga.
bool _vgAgentInstalled() {
  if (!Platform.isWindows) return false;
  try {
    final base = Platform.environment['ProgramW6432'] ??
        Platform.environment['ProgramFiles'] ??
        r'C:\Program Files';
    return File('$base\\VanguardOS Agent\\agent.ps1').existsSync();
  } catch (_) {
    return false;
  }
}

void vgInitSession() {
  vgTechLoggedIn.value = bind.mainGetLocalOption(key: _kTokenOpt).isNotEmpty;
}

Future<void> vgSaveLogin(String token, String name) async {
  await bind.mainSetLocalOption(key: _kTokenOpt, value: token);
  await bind.mainSetLocalOption(key: _kUserOpt, value: name);
  vgSection.value = 0;
  gFFI.peerTabModel.setCurrentTab(kVanguardTabIndex);
  vgTechLoggedIn.value = true;
}

Future<void> vgLogout({bool callServer = true}) async {
  final tok = bind.mainGetLocalOption(key: _kTokenOpt);
  await bind.mainSetLocalOption(key: _kTokenOpt, value: '');
  await bind.mainSetLocalOption(key: _kUserOpt, value: '');
  vgTechLoggedIn.value = false;
  if (callServer && tok.isNotEmpty) {
    try {
      await _request('POST', '$kVgApiDefault/api/auth/logout', {'Authorization': 'Bearer $tok'});
    } catch (_) {}
  }
}

/// Tela de login como a propria janela (VanguardOS de tecnico ainda sem login): a janela encolhe para
/// o tamanho do cartao, sem a barra de cima; minimizar/maximizar/fechar ficam no painel azul.
class VgLoginGate extends StatefulWidget {
  const VgLoginGate({Key? key}) : super(key: key);

  @override
  State<VgLoginGate> createState() => _VgLoginGateState();
}

const Size _kGateSize = Size(1120, 660);

/// Enquanto a tela de login e a janela inteira: fundo transparente e sem a linha de borda do Windows 10.
final ValueNotifier<bool> vgGateActive = ValueNotifier<bool>(false);
const Size _kHomeSize = Size(1300, 820);

class _VgLoginGateState extends State<VgLoginGate> {
  static Size? _restoreSize;
  static bool _restoreMax = false;

  @override
  void initState() {
    super.initState();
    vgGateActive.value = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _enter());
    // A tela inicial restaura a posicao/tamanho salvos logo depois de abrir: encolhe de novo.
    Future.delayed(const Duration(milliseconds: 700), () {
      if (mounted) _enter();
    });
  }

  Future<void> _enter() async {
    if (!Platform.isWindows) return;
    stateGlobal.showTabBar.value = false;
    try {
      if (await windowManager.isMaximized()) {
        _restoreMax = true;
        await windowManager.unmaximize();
      }
      final size = await windowManager.getSize();
      if (size.width > _kGateSize.width + 40) _restoreSize = size;
      if ((size.width - _kGateSize.width).abs() > 2 || (size.height - _kGateSize.height).abs() > 2) {
        await windowManager.setSize(_kGateSize);
        await windowManager.center();
      }
      setResizable(false);
      await windowManager.setBackgroundColor(Colors.transparent);
    } catch (e) {
      debugPrint('VanguardOS: janela de login: $e');
    }
  }

  @override
  void dispose() {
    vgGateActive.value = false;
    if (Platform.isWindows) {
      final size = _restoreSize, max = _restoreMax;
      _restoreMax = false;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        stateGlobal.showTabBar.value = true;
        setResizable(true);
        try {
          await windowManager.setSize(size ?? _kHomeSize);
          await windowManager.center();
          if (max) await windowManager.maximize();
        } catch (_) {}
      });
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _LoginView(onLogin: vgSaveLogin, fill: true);
  }
}

String _vgSha256Hex(Uint8List bytes) => sha256.convert(bytes).toString();

/// Aviso de versao nova no VanguardOS instalado (o de tecnico nao tem agente para atualizar sozinho).
class VgUpdateCard extends StatefulWidget {
  const VgUpdateCard({Key? key}) : super(key: key);

  @override
  State<VgUpdateCard> createState() => _VgUpdateCardState();
}

class _VgUpdateCardState extends State<VgUpdateCard> {
  Map<String, dynamic>? _release;
  bool _busy = false;
  String _msg = '';

  @override
  void initState() {
    super.initState();
    if (Platform.isWindows && bind.mainIsInstalled() && _kVgBuild.startsWith('vg-')) _check();
  }

  Future<void> _check() async {
    try {
      final r = await _request('GET', '$kVgApiDefault/agent/client.json', {});
      final rel = Map<String, dynamic>.from(r as Map);
      if ((rel['version'] ?? '').toString().isNotEmpty && 'vg-${rel['version']}' != _kVgBuild) {
        if (mounted) setState(() => _release = rel);
      }
    } catch (_) {}
  }

  Future<void> _update() async {
    final rel = _release;
    if (rel == null || _busy) return;
    setState(() {
      _busy = true;
      _msg = 'Baixando...';
    });
    try {
      final url = rel['url'].toString(), want = rel['sha256'].toString().toLowerCase();
      if (!url.startsWith('https://')) throw VgError('endereco de download invalido');
      final resp = await http.get(Uri.parse(url)).timeout(const Duration(minutes: 5));
      if (resp.statusCode != 200) throw VgError('download falhou (${resp.statusCode})');
      final bytes = resp.bodyBytes;
      // Funcao de nivel superior: um closure aqui levaria o widget junto para o isolate e falha.
      final got = await compute(_vgSha256Hex, bytes);
      // O instalador nao e assinado: so roda se for exatamente o publicado no servidor.
      if (got != want) throw VgError('o arquivo baixado nao confere com o servidor');
      final file = File('${Directory.systemTemp.path}\\VanguardOS-atualizacao.exe');
      await file.writeAsBytes(bytes, flush: true);
      setState(() => _msg = 'Aceite o pedido de administrador. O VanguardOS fecha, atualiza e volta.');
      await Process.start('powershell.exe', [
        '-NoProfile',
        '-WindowStyle',
        'Hidden',
        '-Command',
        "Start-Process -FilePath '${file.path}' -ArgumentList '--silent-install' -Verb RunAs",
      ]);
    } catch (e) {
      debugPrint('VanguardOS: atualizacao: $e');
      final m = e.toString().split('\n').first;
      if (mounted) setState(() => _msg = 'Nao foi possivel atualizar: ${m.length > 120 ? m.substring(0, 120) : m}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rel = _release;
    if (rel == null) return const SizedBox.shrink();
    final primary = Theme.of(context).colorScheme.primary;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 16, 12, 0),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: primary.withOpacity(0.10),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: primary.withOpacity(0.35)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('Nova versao do VanguardOS', style: TextStyle(fontWeight: FontWeight.w600, color: primary)),
        const SizedBox(height: 2),
        Text('Versao ${rel['version']} disponivel.', style: const TextStyle(fontSize: 12)),
        const SizedBox(height: 8),
        ElevatedButton(
            onPressed: _busy ? null : _update,
            child: Text(_busy ? 'Atualizando...' : 'Atualizar agora')),
        if (_msg.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(_msg, style: const TextStyle(fontSize: 11.5)),
          ),
      ]),
    );
  }
}

class VgSidebarNav extends StatefulWidget {
  const VgSidebarNav({Key? key}) : super(key: key);

  @override
  State<VgSidebarNav> createState() => _VgSidebarNavState();
}

class _VgSidebarNavState extends State<VgSidebarNav> {
  @override
  void initState() {
    super.initState();
    if (bind.mainGetLocalOption(key: _kTokenOpt).isNotEmpty) vgTechLoggedIn.value = true;
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: vgTechLoggedIn,
      builder: (context, logged, _) {
        if (!logged) return const SizedBox.shrink();
        final primary = Theme.of(context).colorScheme.primary;
        final hint = Theme.of(context).hintColor;
        return ValueListenableBuilder<int>(
          valueListenable: vgSection,
          builder: (context, section, _) => Padding(
            padding: const EdgeInsets.fromLTRB(12, 18, 12, 0),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Padding(
                padding: const EdgeInsets.only(left: 8, bottom: 6),
                child: Text('ATENDIMENTO',
                    style: TextStyle(
                        fontSize: 11, letterSpacing: 0.8, fontWeight: FontWeight.w600, color: hint)),
              ),
              for (var i = 0; i < _vgSections.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Material(
                    color: section == i ? primary.withOpacity(0.12) : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () {
                        vgSection.value = i;
                        gFFI.peerTabModel.setCurrentTab(kVanguardTabIndex);
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                        child: Row(children: [
                          Icon(_vgSections[i][1] as IconData,
                              size: 18, color: section == i ? primary : hint),
                          const SizedBox(width: 10),
                          Text(_vgSections[i][0] as String,
                              style: TextStyle(
                                  fontWeight: section == i ? FontWeight.w600 : FontWeight.normal,
                                  color: section == i ? primary : null)),
                        ]),
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        );
      },
    );
  }
}

class VgError implements Exception {
  final String message;
  VgError(this.message);
  @override
  String toString() => message;
}

class _SupportKey {
  final String api;
  final String key;
  _SupportKey(this.api, this.key);
}

_SupportKey? _readSupportKey() {
  if (!Platform.isWindows) return null;
  try {
    final base = Platform.environment['ProgramData'] ?? r'C:\ProgramData';
    final f = File('$base\\VanguardOS Support\\support.key');
    if (!f.existsSync()) return null;
    final j = jsonDecode(f.readAsStringSync());
    final key = (j['key'] ?? '').toString();
    if (key.isEmpty) return null;
    var api = (j['api'] ?? '').toString();
    if (!api.startsWith('https://')) api = kVgApiDefault;
    return _SupportKey(api, key);
  } catch (e) {
    debugPrint('VanguardOS: chave de suporte ilegivel: $e');
    return null;
  }
}

String _errorText(http.Response r) {
  try {
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    final d = j['detail'];
    if (d is String) return d;
    if (d is List && d.isNotEmpty) return (d.first['msg'] ?? 'dados invalidos').toString();
  } catch (_) {}
  return 'erro ${r.statusCode} do servidor';
}

Future<dynamic> _request(String method, String url, Map<String, String> headers,
    {Object? body}) async {
  final uri = Uri.parse(url);
  final h = {...headers, 'Content-Type': 'application/json'};
  const timeout = Duration(seconds: 20);
  http.Response r;
  try {
    if (method == 'GET') {
      r = await http.get(uri, headers: h).timeout(timeout);
    } else if (method == 'PATCH') {
      r = await http
          .patch(uri, headers: h, body: body == null ? null : jsonEncode(body))
          .timeout(timeout);
    } else {
      r = await http
          .post(uri, headers: h, body: body == null ? null : jsonEncode(body))
          .timeout(timeout);
    }
  } on TimeoutException {
    throw VgError('O servidor do VanguardOS nao respondeu. Verifique a internet.');
  } catch (e) {
    throw VgError('Sem conexao com o servidor do VanguardOS.');
  }
  if (r.statusCode == 401) throw _Unauthorized(_errorText(r));
  if (r.statusCode >= 400) throw VgError(_errorText(r));
  if (r.bodyBytes.isEmpty) return null;
  return jsonDecode(utf8.decode(r.bodyBytes));
}

class _Unauthorized extends VgError {
  _Unauthorized(String m) : super(m);
}

double? _num(dynamic v) => v is num ? v.toDouble() : null;

String _fmtDate(dynamic v) {
  if (v == null) return '-';
  try {
    final d = DateTime.parse(v.toString()).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.day)}/${two(d.month)} ${two(d.hour)}:${two(d.minute)}';
  } catch (_) {
    return v.toString();
  }
}

String _fmtUptime(dynamic s) {
  final v = _num(s);
  if (v == null) return '-';
  final d = v ~/ 86400, h = (v % 86400) ~/ 3600, m = (v % 3600) ~/ 60;
  return d > 0 ? '$d dia(s) e $h h' : '$h h $m min';
}

String _gb(dynamic bytes) {
  final v = _num(bytes);
  if (v == null) return '-';
  final g = v / (1024 * 1024 * 1024);
  return '${g >= 100 ? g.toStringAsFixed(0) : g.toStringAsFixed(1)} GB';
}

Color _pctColor(double? v, double warn, double bad) {
  if (v == null) return Colors.grey;
  if (v >= bad) return const Color(0xFFC0392B);
  if (v >= warn) return const Color(0xFFD68910);
  return const Color(0xFF2E8B57);
}

Color _healthColor(num h) => h >= 80
    ? const Color(0xFF2E8B57)
    : h >= 60
        ? const Color(0xFFD68910)
        : const Color(0xFFC0392B);

const Map<String, String> _ticketStatus = {
  'open': 'Aguardando um tecnico',
  'in_progress': 'Em atendimento',
  'awaiting_approval': 'Resolvido, aguardando sua confirmacao',
  'closed': 'Encerrado',
};

// ===================================================================== painel

class VanguardPanel extends StatefulWidget {
  const VanguardPanel({Key? key}) : super(key: key);

  @override
  State<VanguardPanel> createState() => _VanguardPanelState();
}

class _VanguardPanelState extends State<VanguardPanel> {
  _SupportKey? _support;
  bool _showLogin = false;

  @override
  void initState() {
    super.initState();
    _support = _readSupportKey();
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: vgTechLoggedIn,
      builder: (context, logged, _) {
        final token = bind.mainGetLocalOption(key: _kTokenOpt);
        if (logged && token.isNotEmpty) {
          return _TechView(
              key: ValueKey(token),
              token: token,
              userName: bind.mainGetLocalOption(key: _kUserOpt),
              onLogout: () => vgLogout(),
              onExpired: () => vgLogout(callServer: false));
        }
        if (_support != null && !_showLogin) {
          return _SupportView(
              support: _support!, onTechLogin: () => setState(() => _showLogin = true));
        }
        return _LoginView(
            onLogin: (t, n) async {
              await vgSaveLogin(t, n);
              if (mounted) setState(() => _showLogin = false);
            },
            onBack: _support == null ? null : () => setState(() => _showLogin = false));
      },
    );
  }
}

// ===================================================================== login

class _LoginView extends StatefulWidget {
  final Future<void> Function(String token, String name) onLogin;
  final VoidCallback? onBack;
  final bool fill; // a tela de login e a janela inteira
  const _LoginView({required this.onLogin, this.onBack, this.fill = false});

  @override
  State<_LoginView> createState() => _LoginViewState();
}

class _LoginViewState extends State<_LoginView> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  String _error = '';

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final r = await _request('POST', '$kVgApiDefault/api/auth/login', {},
          body: {'email': _email.text.trim(), 'password': _password.text});
      _password.clear();
      await widget.onLogin(
          r['token'].toString(), (r['user']?['name'] ?? '').toString());
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.fill) {
      return LayoutBuilder(builder: (context, c) {
        final wide = c.maxWidth >= 720;
        // Cantos arredondados: a janela e transparente e so o cartao branco aparece.
        return Container(
          margin: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(18),
            boxShadow: [
              BoxShadow(color: Colors.black.withOpacity(0.22), blurRadius: 8, offset: const Offset(0, 2)),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          padding: const EdgeInsets.all(14),
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(child: Center(child: SingleChildScrollView(child: _form(context)))),
            if (wide) const SizedBox(width: 14),
            if (wide) const Expanded(child: _LoginArt(windowControls: true)),
          ]),
        );
      });
    }
    return LayoutBuilder(builder: (context, c) {
      final wide = c.maxWidth >= 720;
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: wide ? 920 : 420),
            child: Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(22),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black.withOpacity(0.18), blurRadius: 30, offset: const Offset(0, 12)),
                ],
              ),
              padding: const EdgeInsets.all(14),
              child: IntrinsicHeight(
                child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Expanded(child: _form(context)),
                  if (wide) const SizedBox(width: 14),
                  if (wide) const Expanded(child: _LoginArt()),
                ]),
              ),
            ),
          ),
        ),
      );
    });
  }

  Widget _maybeDrag(Widget child) => widget.fill ? DragToMoveArea(child: child) : child;

  Widget _form(BuildContext context) {
    const ink = Color(0xFF101828);
    const muted = Color(0xFF667085);
    InputDecoration deco(String hint, IconData icon) => InputDecoration(
          hintText: hint,
          hintStyle: const TextStyle(color: Color(0xFF98A2B3), fontSize: 13.5),
          prefixIcon: Icon(icon, size: 18, color: muted),
          isDense: true,
          filled: true,
          fillColor: Colors.white,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
          enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: Color(0xFFD0D5DD))),
          focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(10),
              borderSide: const BorderSide(color: Color(0xFF1F5F8B), width: 1.6)),
        );
    Widget label(String t) => Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(t,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: ink)),
        );
    return Theme(
      data: ThemeData.light().copyWith(
        textSelectionTheme: const TextSelectionThemeData(cursorColor: Color(0xFF1F5F8B)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(34, 30, 34, 26),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _maybeDrag(Align(
              alignment: Alignment.centerLeft,
              child: Image.asset('assets/logo_light.png', height: 46, fit: BoxFit.contain),
            )),
            const SizedBox(height: 34),
            const Text('Entrar no VanguardOS',
                style: TextStyle(fontSize: 26, fontWeight: FontWeight.w700, color: ink)),
            const SizedBox(height: 6),
            const Text('Acesse as maquinas, as conversas e os chamados dos clientes da atech.',
                style: TextStyle(fontSize: 13.5, color: muted)),
            const SizedBox(height: 26),
            label('E-mail'),
            TextField(
              controller: _email,
              style: const TextStyle(color: ink),
              decoration: deco('seu e-mail de tecnico', Icons.mail_outline),
              keyboardType: TextInputType.emailAddress,
              autofocus: true,
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 16),
            label('Senha'),
            TextField(
              controller: _password,
              style: const TextStyle(color: ink),
              decoration: deco('sua senha do console', Icons.lock_outline),
              obscureText: true,
              onSubmitted: (_) => _submit(),
            ),
            if (_error.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(_error, style: const TextStyle(color: Color(0xFFC0392B), fontSize: 13)),
              ),
            const SizedBox(height: 24),
            SizedBox(
              height: 46,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF0B1E3F),
                  foregroundColor: Colors.white,
                  elevation: 3,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: _busy ? null : _submit,
                child: Text(_busy ? 'Entrando...' : 'Entrar',
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
              ),
            ),
            const SizedBox(height: 18),
            Row(children: [
              const Expanded(child: Divider(color: Color(0xFFE4E7EC))),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 10),
                child: Text('ou', style: TextStyle(fontSize: 12, color: muted)),
              ),
              const Expanded(child: Divider(color: Color(0xFFE4E7EC))),
            ]),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: ink,
                minimumSize: const Size.fromHeight(42),
                side: const BorderSide(color: Color(0xFFD0D5DD)),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              onPressed: () => launchUrlString('$kVgApiDefault/console'),
              icon: Icon(VgIcons.externalLink, size: 16),
              label: const Text('Abrir o console no navegador'),
            ),
            if (widget.onBack != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: TextButton(
                    onPressed: widget.onBack,
                    child: const Text('Voltar para o suporte',
                        style: TextStyle(color: Color(0xFF1F5F8B)))),
              ),
            const SizedBox(height: 14),
            const Text('Acesso restrito a equipe tecnica. Cada acesso fica registrado.',
                textAlign: TextAlign.center, style: TextStyle(fontSize: 11.5, color: muted)),
          ],
        ),
      ),
    );
  }
}

/// Lado direito do login: arte abstrata em azul (desenhada no app, sem imagem baixada) e um cartao
/// de vidro com a frase do VanguardOS.
class _LoginArt extends StatelessWidget {
  final bool windowControls;
  const _LoginArt({this.windowControls = false});

  Widget _winButton(IconData icon, String tip, VoidCallback onTap) => IconButton(
        tooltip: tip,
        onPressed: onTap,
        splashRadius: 18,
        icon: Icon(icon, size: 20, color: Colors.white.withOpacity(0.9)),
      );

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: Stack(fit: StackFit.expand, children: [
        windowControls
            ? const DragToMoveArea(child: CustomPaint(painter: _WavesPainter()))
            : const CustomPaint(painter: _WavesPainter()),
        if (windowControls)
          Positioned(
            top: 8,
            right: 8,
            child: Row(children: [
              _winButton(Icons.remove, 'Minimizar', () => windowManager.minimize()),
              _winButton(Icons.crop_square, 'Maximizar', () async {
                if (await windowManager.isMaximized()) {
                  await windowManager.unmaximize();
                } else {
                  await windowManager.maximize();
                }
              }),
              _winButton(Icons.close, 'Fechar', () => windowManager.close()),
            ]),
          ),
        Positioned(
          left: 22,
          top: 22,
          child: Text('atech Consultoria',
              style: TextStyle(
                  color: Colors.white.withOpacity(0.95),
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.4)),
        ),
        Positioned(
          left: 22,
          right: 22,
          bottom: 22,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: Colors.white.withOpacity(0.12),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: Colors.white.withOpacity(0.28)),
                ),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text(
                      'Todas as maquinas dos seus clientes, o desempenho, as conversas e os chamados num lugar so.',
                      style: TextStyle(color: Colors.white, fontSize: 18, height: 1.35)),
                  const SizedBox(height: 14),
                  Text('VanguardOS',
                      style: TextStyle(
                          color: Colors.white.withOpacity(0.95), fontWeight: FontWeight.w600)),
                  Text('Suporte de TI da atech',
                      style: TextStyle(color: Colors.white.withOpacity(0.75), fontSize: 12)),
                ]),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}

class _WavesPainter extends CustomPainter {
  const _WavesPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
        rect,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF06122B), Color(0xFF0B2A5B), Color(0xFF1F5F8B)],
          ).createShader(rect));
    final w = size.width, h = size.height;
    // Faixas curvas sobrepostas, do fundo para a frente.
    const bands = [
      [0.10, 0.55, Color(0xFF2E6FD8), 0.35],
      [0.22, 0.48, Color(0xFF4A8BF0), 0.40],
      [0.34, 0.42, Color(0xFF7FB2FF), 0.35],
      [0.46, 0.38, Color(0xFFB8D4FF), 0.30],
    ];
    for (final b in bands) {
      final y0 = h * (b[0] as double), amp = h * (b[1] as double) * 0.45;
      final color = b[2] as Color, alpha = b[3] as double;
      final path = Path()
        ..moveTo(-w * 0.1, h * 0.95)
        ..cubicTo(w * 0.15, y0 + amp, w * 0.35, y0 - amp * 0.4, w * 0.62, y0 + amp * 0.35)
        ..cubicTo(w * 0.82, y0 + amp * 0.9, w * 0.95, y0, w * 1.1, y0 - amp * 0.2)
        ..lineTo(w * 1.1, y0 + h * 0.16)
        ..cubicTo(w * 0.9, y0 + h * 0.12 + amp * 0.3, w * 0.7, y0 + amp * 1.3, w * 0.45, y0 + amp * 0.9)
        ..cubicTo(w * 0.25, y0 + amp * 0.6, w * 0.1, h * 0.9, -w * 0.1, h * 1.1)
        ..close();
      canvas.drawPath(
          path,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [color.withOpacity(alpha), color.withOpacity(0.02)],
            ).createShader(rect)
            ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2));
      canvas.drawPath(
          path,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2
            ..color = Colors.white.withOpacity(0.18));
    }
    // Brilho suave no canto.
    canvas.drawCircle(
        Offset(w * 0.85, h * 0.18),
        w * 0.45,
        Paint()
          ..shader = RadialGradient(colors: [
            const Color(0xFF7FB2FF).withOpacity(0.35),
            Colors.transparent,
          ]).createShader(Rect.fromCircle(center: Offset(w * 0.85, h * 0.18), radius: w * 0.45)));
  }

  @override
  bool shouldRepaint(covariant _WavesPainter oldDelegate) => false;
}

// ===================================================================== tecnico

class _TechView extends StatefulWidget {
  final String token;
  final String userName;
  final VoidCallback onLogout;
  final VoidCallback onExpired;
  const _TechView(
      {Key? key,
      required this.token,
      required this.userName,
      required this.onLogout,
      required this.onExpired})
      : super(key: key);

  @override
  State<_TechView> createState() => _TechViewState();
}

class _TechViewState extends State<_TechView> {
  List<Map<String, dynamic>> _devices = [];
  bool _loading = true;
  String _error = '';
  String _query = '';
  bool _onlyAttention = false;
  String? _expanded;
  Timer? _timer;

  Future<dynamic> api(String method, String path, {Object? body}) async {
    try {
      return await _request(method, '$kVgApiDefault$path',
          {'Authorization': 'Bearer ${widget.token}'},
          body: body);
    } on _Unauthorized {
      widget.onExpired();
      throw VgError('Sessao expirada: entre de novo.');
    }
  }

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final r = await api('GET', '/api/devices');
      if (!mounted) return;
      setState(() {
        _devices = (r as List)
            .map((e) => Map<String, dynamic>.from(e as Map))
            .where((d) => d['kind'] != 'support' || d['rustdesk_id'] != null)
            .toList();
        _error = '';
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: vgSection,
      builder: (context, section, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Text(_vgSections[section][0] as String,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
            const Spacer(),
            IconButton(
                tooltip: 'Abrir o console no navegador',
                onPressed: () => launchUrlString('$kVgApiDefault/console'),
                icon: Icon(VgIcons.externalLink, size: 18)),
            IconButton(
                tooltip: 'Sair (${widget.userName})',
                onPressed: widget.onLogout,
                icon: Icon(VgIcons.logOut, size: 18)),
          ]),
          const SizedBox(height: 6),
          Expanded(
            child: IndexedStack(index: section, children: [
              _machines(context),
              _ChatsView(api: api),
              _TicketsView(api: api),
            ]),
          ),
        ],
      ),
    );
  }

  bool _needsAttention(Map<String, dynamic> d) {
    final p = d['perf'] as Map?;
    return d['support_ticket_id'] != null ||
        ((d['open_alerts'] ?? 0) as num) > 0 ||
        ((d['criticals'] ?? 0) as num) > 0 ||
        (_num(p?['cpu']) ?? 0) >= 90 ||
        (_num(p?['ram']) ?? 0) >= 92 ||
        (_num(p?['disk']) ?? 0) >= 95;
  }

  Widget _machines(BuildContext context) {
    final q = _query.toLowerCase();
    final rows = _devices.where((d) {
      if (_onlyAttention && !_needsAttention(d)) return false;
      if (q.isEmpty) return true;
      return [d['hostname'], d['company'], d['sector'], d['last_ip'], d['rustdesk_id']]
          .any((v) => (v ?? '').toString().toLowerCase().contains(q));
    }).toList();
    final online = _devices.where((d) => d['online'] == true).length;
    final support = _devices.where((d) => d['support_ticket_id'] != null).length;
    final alerts = _devices.fold<num>(0, (a, d) => a + ((d['open_alerts'] ?? 0) as num));

    final items = <Widget>[];
    String? company;
    for (final d in rows) {
      if (d['company'] != company) {
        company = d['company']?.toString();
        items.add(Padding(
          padding: const EdgeInsets.fromLTRB(4, 12, 4, 4),
          child: Text(company ?? 'Sem empresa',
              style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: Theme.of(context).hintColor)),
        ));
      }
      final id = d['id'].toString();
      items.add(_DeviceTile(
        device: d,
        expanded: _expanded == id,
        api: api,
        onToggle: () => setState(() => _expanded = _expanded == id ? null : id),
        onChanged: _load,
      ));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(children: [
          Expanded(
            child: SizedBox(
              height: 34,
              child: TextField(
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: Icon(VgIcons.search, size: 16),
                  hintText: 'Buscar maquina, empresa, IP ou ID',
                ),
                onChanged: (v) => setState(() => _query = v),
              ),
            ),
          ),
          const SizedBox(width: 8),
          FilterChip(
            label: const Text('So o que precisa de atencao'),
            selected: _onlyAttention,
            onSelected: (v) => setState(() => _onlyAttention = v),
          ),
          IconButton(
              tooltip: 'Atualizar',
              onPressed: () {
                setState(() => _loading = true);
                _load();
              },
              icon: Icon(VgIcons.refresh, size: 18)),
        ]),
        const SizedBox(height: 6),
        Wrap(spacing: 14, children: [
          Text('${widget.userName.isEmpty ? 'Tecnico' : widget.userName} · $online de ${_devices.length} online',
              style: TextStyle(color: Theme.of(context).hintColor)),
          if (support > 0)
            Text('$support pedido(s) de suporte',
                style: const TextStyle(
                    color: Color(0xFFC0392B), fontWeight: FontWeight.w600)),
          if (alerts > 0)
            Text('$alerts alerta(s) abertos',
                style: const TextStyle(color: Color(0xFFD68910))),
        ]),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(_error, style: const TextStyle(color: Color(0xFFC0392B))),
          ),
        Expanded(
          child: _loading && _devices.isEmpty
              ? const Center(child: CircularProgressIndicator())
              : rows.isEmpty
                  ? Center(
                      child: Text(_devices.isEmpty
                          ? 'Nenhuma maquina registrada ainda.'
                          : 'Nada encontrado.'))
                  : ListView(children: items),
        ),
      ],
    );
  }
}

typedef _Api = Future<dynamic> Function(String method, String path, {Object? body});

class _DeviceTile extends StatelessWidget {
  final Map<String, dynamic> device;
  final bool expanded;
  final _Api api;
  final VoidCallback onToggle;
  final VoidCallback onChanged;
  const _DeviceTile(
      {required this.device,
      required this.expanded,
      required this.api,
      required this.onToggle,
      required this.onChanged});

  Future<void> _connect(BuildContext context) async {
    try {
      final r = await api('POST', '/api/devices/${device['id']}/connect');
      final pw = r['password'];
      if (pw == null) {
        showToast('Sem senha fixa: digite a senha temporaria que aparece na tela da maquina.');
      }
      connect(context, r['rustdesk_id'].toString(),
          password: pw == null ? null : pw.toString());
    } catch (e) {
      showToast('Nao foi possivel conectar: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = device;
    final online = d['online'] == true;
    final p = d['perf'] as Map?;
    final health = d['health'] as num?;
    final hint = Theme.of(context).hintColor;
    final sub = [
      d['sector'],
      [d['os_name'], d['os_build']].where((e) => e != null).join(' '),
      d['last_ip'],
      online ? null : 'visto ${_fmtDate(d['last_seen_at'])}',
    ].where((e) => e != null && e.toString().isNotEmpty).join(' · ');

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 3),
      elevation: 0,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(
              color: d['support_ticket_id'] != null
                  ? const Color(0xFFE3B3AD)
                  : Theme.of(context).dividerColor)),
      child: Column(children: [
        InkWell(
          onTap: onToggle,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(children: [
              Container(
                width: 9,
                height: 9,
                decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: online ? const Color(0xFF2E8B57) : Colors.grey),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 5,
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        Flexible(
                          child: Text(d['hostname']?.toString() ?? '-',
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontWeight: FontWeight.w600)),
                        ),
                        if (d['support_ticket_id'] != null) ...[
                          const SizedBox(width: 6),
                          _badge('pediu suporte', const Color(0xFFC0392B)),
                        ],
                        if (((d['open_alerts'] ?? 0) as num) > 0) ...[
                          const SizedBox(width: 6),
                          _badge('${d['open_alerts']} alerta(s)', const Color(0xFFD68910)),
                        ],
                      ]),
                      if (sub.isNotEmpty)
                        Text(sub,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: hint)),
                    ]),
              ),
              SizedBox(
                width: 44,
                child: health == null
                    ? Text('-', textAlign: TextAlign.center, style: TextStyle(color: hint))
                    : Tooltip(
                        message: 'Nota de saude (diagnostico de ${_fmtDate(d['diagnosed_at'])})',
                        child: Container(
                          padding: const EdgeInsets.symmetric(vertical: 2),
                          decoration: BoxDecoration(
                              color: _healthColor(health).withOpacity(0.15),
                              borderRadius: BorderRadius.circular(10)),
                          child: Text('$health',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                  color: _healthColor(health),
                                  fontWeight: FontWeight.w700,
                                  fontSize: 12.5)),
                        ),
                      ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 4,
                child: p == null
                    ? Text(online ? 'sem leitura ainda' : 'offline',
                        style: TextStyle(fontSize: 12, color: hint))
                    : Row(children: [
                        Expanded(child: _MiniBar('CPU', _num(p['cpu']), 70, 90)),
                        const SizedBox(width: 6),
                        Expanded(child: _MiniBar('RAM', _num(p['ram']), 80, 92)),
                        const SizedBox(width: 6),
                        Expanded(child: _MiniBar('Disco', _num(p['disk']), 85, 95)),
                      ]),
              ),
              const SizedBox(width: 10),
              ElevatedButton(
                onPressed: d['rustdesk_id'] == null ? null : () => _connect(context),
                child: const Text('Conectar'),
              ),
              Icon(expanded ? VgIcons.chevronDown : VgIcons.chevronRight,
                  size: 16, color: hint),
            ]),
          ),
        ),
        if (expanded) _DeviceDetail(device: d, api: api, onChanged: onChanged),
      ]),
    );
  }
}

Widget _badge(String text, Color color) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
          color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(8)),
      child: Text(text,
          style: TextStyle(fontSize: 11, color: color, fontWeight: FontWeight.w600)),
    );

class _MiniBar extends StatelessWidget {
  final String label;
  final double? value;
  final double warn, bad;
  const _MiniBar(this.label, this.value, this.warn, this.bad);

  @override
  Widget build(BuildContext context) {
    final c = _pctColor(value, warn, bad);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text('$label ${value == null ? '-' : '${value!.round()}%'}',
          style: TextStyle(fontSize: 11, color: c)),
      const SizedBox(height: 2),
      ClipRRect(
        borderRadius: BorderRadius.circular(3),
        child: LinearProgressIndicator(
          value: value == null ? 0 : (value! / 100).clamp(0.0, 1.0),
          minHeight: 5,
          backgroundColor: c.withOpacity(0.15),
          valueColor: AlwaysStoppedAnimation<Color>(c),
        ),
      ),
    ]);
  }
}

// ------------------------------------------------------------ detalhes

class _DeviceDetail extends StatefulWidget {
  final Map<String, dynamic> device;
  final _Api api;
  final VoidCallback onChanged;
  const _DeviceDetail({required this.device, required this.api, required this.onChanged});

  @override
  State<_DeviceDetail> createState() => _DeviceDetailState();
}

class _DeviceDetailState extends State<_DeviceDetail> {
  int _hours = 24;
  Map<String, dynamic>? _perf;
  Map<String, dynamic>? _diag;
  Map<String, dynamic>? _ticket;
  String _error = '';
  final _reply = TextEditingController();
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _loadPerf();
    _loadDiag();
    _loadTicket();
  }

  @override
  void dispose() {
    _reply.dispose();
    super.dispose();
  }

  String get _id => widget.device['id'].toString();

  Future<void> _loadPerf() async {
    try {
      final r = await widget.api('GET', '/api/devices/$_id/perf?hours=$_hours');
      if (mounted) setState(() => _perf = Map<String, dynamic>.from(r as Map));
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _loadDiag() async {
    try {
      final r = await widget.api('GET', '/api/devices/$_id/diagnostics');
      if (mounted) setState(() => _diag = Map<String, dynamic>.from(r as Map));
    } catch (_) {}
  }

  Future<void> _loadTicket() async {
    final tid = widget.device['support_ticket_id'];
    if (tid == null) return;
    try {
      final r = await widget.api('GET', '/api/tickets/$tid');
      if (mounted) setState(() => _ticket = Map<String, dynamic>.from(r as Map));
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _sendReply() async {
    final text = _reply.text.trim();
    final tid = widget.device['support_ticket_id'];
    if (text.isEmpty || tid == null || _sending) return;
    setState(() => _sending = true);
    try {
      await widget.api('POST', '/api/tickets/$tid/reply', body: {'text': text});
      _reply.clear();
      await _loadTicket();
    } catch (e) {
      showToast(e.toString());
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _closeTicket() async {
    final tid = widget.device['support_ticket_id'];
    if (tid == null) return;
    try {
      await widget.api('PATCH', '/api/tickets/$tid',
          body: {'status': 'closed', 'note': 'encerrado pelo cliente VanguardOS do tecnico'});
      widget.onChanged();
    } catch (e) {
      showToast(e.toString());
    }
  }

  Widget _section(String title, List<Widget> children) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          ...children,
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final d = widget.device;
    final hint = Theme.of(context).hintColor;
    final cur = _perf?['current'] as Map?;
    final samples = (_perf?['samples'] as List?) ?? const [];
    final latest = _diag?['latest'] as Map?;
    final findings = (latest?['findings'] as List?) ?? const [];
    final t = _ticket?['ticket'] as Map?;
    final msgs = (_ticket?['support_messages'] as List?) ?? const [];

    return Padding(
      padding: const EdgeInsets.fromLTRB(29, 0, 12, 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Divider(height: 1, color: Theme.of(context).dividerColor),
        const SizedBox(height: 6),
        Wrap(spacing: 18, runSpacing: 2, children: [
          _kv('Modelo', [d['manufacturer'], d['model']].where((e) => e != null).join(' ')),
          _kv('Serie', d['serial_number']),
          _kv('IP publico', d['last_public_ip']),
          _kv('ID de acesso', d['rustdesk_id']),
          _kv('Agente', d['agent_version']),
          _kv('Visto em', _fmtDate(d['last_seen_at'])),
        ]),
        if (t != null)
          _section('Pedido de suporte #${t['number']} - ${_ticketStatus[t['status']] ?? t['status']}', [
            Container(
              constraints: const BoxConstraints(maxHeight: 220),
              child: ListView(
                shrinkWrap: true,
                children: msgs.map((m) {
                  final mine = m['from_client'] != true;
                  return _Bubble(
                      text: m['body'].toString(),
                      meta: '${_fmtDate(m['at'])} · ${m['author'] ?? (mine ? 'tecnico' : 'cliente')}',
                      mine: mine);
                }).toList(),
              ),
            ),
            Row(children: [
              Expanded(
                child: TextField(
                  controller: _reply,
                  decoration: const InputDecoration(
                      isDense: true, hintText: 'Responder ao cliente (aparece no VanguardOS dele)'),
                  onSubmitted: (_) => _sendReply(),
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton(
                  onPressed: _sending ? null : _sendReply, child: const Text('Enviar')),
              const SizedBox(width: 6),
              TextButton(onPressed: _closeTicket, child: const Text('Encerrar chamado')),
            ]),
          ]),
        _section('Desempenho', [
          Row(children: [
            for (final h in const [24, 168, 720])
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  label: Text(h == 24 ? '24 h' : h == 168 ? '7 dias' : '30 dias'),
                  selected: _hours == h,
                  onSelected: (_) {
                    setState(() => _hours = h);
                    _loadPerf();
                  },
                ),
              ),
          ]),
          const SizedBox(height: 6),
          if (_perf == null)
            Text('Carregando...', style: TextStyle(color: hint))
          else if (cur == null)
            Text('Esta maquina ainda nao enviou desempenho (agente 0.8 ou mais novo, a cada 5 minutos).',
                style: TextStyle(color: hint))
          else ...[
            Wrap(spacing: 22, runSpacing: 4, children: [
              _big('CPU', _num(cur['cpu']), 70, 90, null),
              _big('Memoria', _num(cur['ram']), 80, 92,
                  cur['ram_total'] == null ? null : 'de ${_gb(cur['ram_total'])}'),
              _big('Disco do sistema', _num(cur['disk']), 85, 95,
                  cur['disk_free'] == null ? null : '${_gb(cur['disk_free'])} livres'),
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Ligado ha', style: TextStyle(fontSize: 12, color: hint)),
                Text(_fmtUptime(cur['uptime_s']),
                    style: const TextStyle(fontWeight: FontWeight.w600)),
              ]),
            ]),
            if ((cur['top'] as List?)?.isNotEmpty == true)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                    'Mais memoria: ${(cur['top'] as List).map((x) => '${x['name']} (${x['mem_mb']} MB)').join(', ')}',
                    style: TextStyle(fontSize: 12, color: hint)),
              ),
            Text('Leitura de ${_fmtDate(_perf?['current_at'])}',
                style: TextStyle(fontSize: 12, color: hint)),
            if (samples.length > 1)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SizedBox(
                  height: 120,
                  width: double.infinity,
                  child: CustomPaint(
                      painter: _PerfChartPainter(
                          samples.map((e) => Map<String, dynamic>.from(e as Map)).toList(),
                          _hours,
                          hint)),
                ),
              ),
          ],
        ]),
        _section('Saude', [
          if (_diag == null)
            Text('Carregando...', style: TextStyle(color: hint))
          else if (latest == null)
            Text('Ainda sem diagnostico (agente 0.7 ou mais novo, uma vez por dia).',
                style: TextStyle(color: hint))
          else if (findings.isEmpty)
            Text('Nota ${latest['health']} · nenhum problema encontrado.',
                style: TextStyle(color: hint))
          else
            ...findings.map((f) {
              final sev = f['severity'];
              final color = sev == 'critical'
                  ? const Color(0xFFC0392B)
                  : sev == 'warning'
                      ? const Color(0xFFD68910)
                      : hint;
              return Padding(
                padding: const EdgeInsets.only(bottom: 3),
                child: Text.rich(TextSpan(children: [
                  TextSpan(
                      text: sev == 'critical'
                          ? 'Critico: '
                          : sev == 'warning'
                              ? 'Atencao: '
                              : 'Dica: ',
                      style: TextStyle(color: color, fontWeight: FontWeight.w600)),
                  TextSpan(
                      text: '${f['title']}${f['detail'] != null ? ' - ${f['detail']}' : ''}'),
                ])),
              );
            }),
        ]),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(_error, style: const TextStyle(color: Color(0xFFC0392B))),
          ),
      ]),
    );
  }

  Widget _kv(String k, dynamic v) {
    final s = v == null || v.toString().isEmpty ? '-' : v.toString();
    return Text.rich(TextSpan(children: [
      TextSpan(text: '$k: ', style: TextStyle(color: Theme.of(context).hintColor, fontSize: 12)),
      TextSpan(text: s, style: const TextStyle(fontSize: 12)),
    ]));
  }

  Widget _big(String label, double? v, double warn, double bad, String? extra) {
    final hint = Theme.of(context).hintColor;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: TextStyle(fontSize: 12, color: hint)),
      Text(v == null ? '-' : '${v.round()}%',
          style: TextStyle(
              fontSize: 18, fontWeight: FontWeight.w700, color: _pctColor(v, warn, bad))),
      if (extra != null) Text(extra, style: TextStyle(fontSize: 11, color: hint)),
    ]);
  }
}

class _PerfChartPainter extends CustomPainter {
  final List<Map<String, dynamic>> samples;
  final int hours;
  final Color gridColor;
  _PerfChartPainter(this.samples, this.hours, this.gridColor);

  static const _series = [
    ['cpu', Color(0xFF1F5F8B), 'CPU'],
    ['ram', Color(0xFFE07A1F), 'Memoria'],
    ['disk', Color(0xFF8E8E8E), 'Disco'],
  ];

  @override
  void paint(Canvas canvas, Size size) {
    const left = 30.0, bottom = 16.0;
    final w = size.width - left - 4, h = size.height - bottom - 4;
    final t0 = DateTime.now().subtract(Duration(hours: hours)).millisecondsSinceEpoch;
    final span = hours * 3600 * 1000;
    double x(dynamic at) {
      final t = DateTime.parse(at.toString()).millisecondsSinceEpoch;
      return left + ((t - t0) / span).clamp(0.0, 1.0) * w;
    }

    double y(double v) => 4 + h - (v / 100) * h;
    final grid = Paint()
      ..color = gridColor.withOpacity(0.25)
      ..strokeWidth = 1;
    for (final g in const [0.0, 50.0, 100.0]) {
      canvas.drawLine(Offset(left, y(g)), Offset(left + w, y(g)), grid);
      final tp = TextPainter(
          text: TextSpan(text: '${g.round()}%', style: TextStyle(fontSize: 9, color: gridColor)),
          textDirection: TextDirection.ltr)
        ..layout();
      tp.paint(canvas, Offset(0, y(g) - 6));
    }
    var lx = left;
    for (final s in _series) {
      final key = s[0] as String, color = s[1] as Color;
      final path = Path();
      var started = false;
      for (final p in samples) {
        final v = _num(p[key]);
        if (v == null || p['at'] == null) continue;
        final o = Offset(x(p['at']), y(math.min(100, math.max(0, v))));
        if (!started) {
          path.moveTo(o.dx, o.dy);
          started = true;
        } else {
          path.lineTo(o.dx, o.dy);
        }
      }
      canvas.drawPath(
          path,
          Paint()
            ..color = color
            ..style = PaintingStyle.stroke
            ..strokeWidth = key == 'disk' ? 1 : 1.6);
      final tp = TextPainter(
          text: TextSpan(text: '— ${s[2]}', style: TextStyle(fontSize: 10, color: color)),
          textDirection: TextDirection.ltr)
        ..layout();
      tp.paint(canvas, Offset(lx, size.height - 13));
      lx += tp.width + 14;
    }
  }

  @override
  bool shouldRepaint(covariant _PerfChartPainter old) =>
      old.samples != samples || old.hours != hours;
}

class _Bubble extends StatelessWidget {
  final String text;
  final String meta;
  final bool mine;
  const _Bubble({required this.text, required this.meta, required this.mine});

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 420),
        margin: const EdgeInsets.symmetric(vertical: 3),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: mine
              ? (dark ? const Color(0xFF1F3F5B) : const Color(0xFFDCEBF7))
              : (dark ? const Color(0xFF333333) : const Color(0xFFF0F0F2)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(meta, style: TextStyle(fontSize: 10.5, color: Theme.of(context).hintColor)),
          SelectableText(text),
        ]),
      ),
    );
  }
}

// ===================================================================== conversas

String _kindText(Map m) {
  final body = (m['body'] ?? '').toString();
  if (body.isNotEmpty) return body;
  const kinds = {
    'image': '[imagem]',
    'audio': '[audio]',
    'video': '[video]',
    'document': '[documento]',
    'sticker': '[figurinha]',
    'location': '[localizacao]',
  };
  return kinds[m['kind']] ?? '[${m['kind'] ?? 'mensagem'}]';
}

Widget _splitPane(BuildContext context, Widget list, Widget detail) {
  return LayoutBuilder(builder: (context, c) {
    final listWidth = c.maxWidth < 700 ? c.maxWidth * 0.42 : 300.0;
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(width: listWidth, child: list),
      VerticalDivider(width: 1, color: Theme.of(context).dividerColor),
      Expanded(child: detail),
    ]);
  });
}

class _ChatsView extends StatefulWidget {
  final _Api api;
  const _ChatsView({required this.api});

  @override
  State<_ChatsView> createState() => _ChatsViewState();
}

class _ChatsViewState extends State<_ChatsView> {
  List<Map<String, dynamic>> _contacts = [];
  Map<String, dynamic>? _mine; // WhatsApp do tecnico logado
  bool _onlyClients = true;
  String _query = '';
  String _error = '';
  bool _loading = true;
  String? _openId;
  String? _openStamp; // last_message_at da conversa aberta, para so recarregar quando mudar
  Map<String, dynamic>? _conv;
  bool _convLoading = false;
  Timer? _timer;
  Timer? _debounce;
  final _scroll = ScrollController();
  final _input = TextEditingController();
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 20), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _debounce?.cancel();
    _scroll.dispose();
    _input.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final params = <String>[];
      if (_onlyClients) params.add('monitored=true');
      if (_query.trim().isNotEmpty) params.add('q=${Uri.encodeQueryComponent(_query.trim())}');
      final r = await widget.api(
          'GET', '/api/wa/contacts${params.isEmpty ? '' : '?${params.join('&')}'}');
      Map<String, dynamic>? mine;
      try {
        final s = await widget.api('GET', '/api/wa/sessions');
        mine = s['mine'] == null ? null : Map<String, dynamic>.from(s['mine'] as Map);
      } catch (_) {}
      if (!mounted) return;
      final list = (r as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      setState(() {
        _contacts = list;
        _mine = mine;
        _error = '';
        _loading = false;
      });
      // Conversa aberta: so busca de novo se chegou mensagem (cada leitura fica na auditoria).
      if (_openId != null) {
        final c = list.where((x) => x['id'].toString() == _openId).toList();
        if (c.isNotEmpty && c.first['last_message_at']?.toString() != _openStamp) {
          _openConversation(c.first, quiet: true);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _openConversation(Map<String, dynamic> c, {bool quiet = false}) async {
    final id = c['id'].toString();
    setState(() {
      if (!quiet) _conv = null;
      _openId = id;
      _openStamp = c['last_message_at']?.toString();
      _convLoading = !quiet;
    });
    try {
      final r = await widget.api('GET', '/api/wa/contacts/$id/messages?limit=300');
      if (!mounted || _openId != id) return;
      setState(() {
        _conv = Map<String, dynamic>.from(r as Map);
        _convLoading = false;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
      });
    } catch (e) {
      if (mounted) {
        setState(() => _convLoading = false);
        showToast(e.toString());
      }
    }
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    final id = _openId;
    if (text.isEmpty || id == null || _sending) return;
    setState(() => _sending = true);
    try {
      await widget.api('POST', '/api/wa/contacts/$id/send', body: {'text': text});
      _input.clear();
      final c = _contacts.where((x) => x['id'].toString() == id).toList();
      if (c.isNotEmpty) await _openConversation(c.first, quiet: true);
      // O gateway envia em poucos segundos; atualiza para trocar "enviando" pela mensagem enviada.
      for (final secs in const [4, 10]) {
        Timer(Duration(seconds: secs), () {
          if (mounted && _openId == id && c.isNotEmpty) _openConversation(c.first, quiet: true);
        });
      }
    } catch (e) {
      showToast(e.toString());
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _setMonitored(Map<String, dynamic> c, bool v) async {
    try {
      await widget.api('PATCH', '/api/wa/contacts/${c['id']}', body: {'is_monitored': v});
      showToast(v
          ? 'Mensagens deste contato passam a ser guardadas.'
          : 'Este contato deixou de ser guardado.');
      await _load();
    } catch (e) {
      showToast(e.toString());
    }
  }

  String _name(Map c) {
    final n = (c['display_name'] ?? '').toString();
    return n.isNotEmpty ? n : (c['phone'] ?? 'Contato').toString();
  }

  Widget _status(BuildContext context) {
    final hint = Theme.of(context).hintColor;
    final m = _mine;
    String text;
    Color color = hint;
    if (m == null) {
      text = 'Seu WhatsApp nao esta conectado. Conecte pelo console (aba WhatsApp) com o QR Code.';
      color = const Color(0xFFD68910);
    } else if (m['status'] == 'connected') {
      text = 'Seu WhatsApp ${m['phone'] ?? ''} esta conectado.';
      color = const Color(0xFF2E8B57);
    } else {
      text = 'Seu WhatsApp esta ${m['status'] ?? 'desconectado'}. Reconecte pelo console.';
      color = const Color(0xFFD68910);
    }
    return Text(text, style: TextStyle(fontSize: 12, color: color));
  }

  @override
  Widget build(BuildContext context) {
    final hint = Theme.of(context).hintColor;
    final list = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(
        height: 34,
        child: TextField(
          decoration: InputDecoration(
              isDense: true,
              prefixIcon: Icon(VgIcons.search, size: 16),
              hintText: 'Buscar contato, telefone ou empresa'),
          onChanged: (v) {
            _query = v;
            _debounce?.cancel();
            _debounce = Timer(const Duration(milliseconds: 400), _load);
          },
        ),
      ),
      const SizedBox(height: 6),
      Row(children: [
        FilterChip(
          label: const Text('So clientes'),
          selected: _onlyClients,
          tooltip: 'So os contatos marcados como cliente tem as mensagens guardadas',
          onSelected: (v) {
            setState(() => _onlyClients = v);
            _load();
          },
        ),
        const Spacer(),
        IconButton(
            tooltip: 'Atualizar',
            onPressed: _load,
            icon: Icon(VgIcons.refresh, size: 18)),
      ]),
      Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: _status(context)),
      if (_error.isNotEmpty)
        Text(_error, style: const TextStyle(color: Color(0xFFC0392B))),
      Expanded(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _contacts.isEmpty
                ? Center(
                    child: Text(
                        _onlyClients
                            ? 'Nenhum cliente com conversa ainda. Marque contatos como cliente para guardar as mensagens.'
                            : 'Nenhum contato.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: hint)))
                : ListView.builder(
                    itemCount: _contacts.length,
                    itemBuilder: (context, i) {
                      final c = _contacts[i];
                      final selected = c['id'].toString() == _openId;
                      final group = c['is_group'] == true;
                      return Material(
                        color: selected
                            ? Theme.of(context).colorScheme.primary.withOpacity(0.12)
                            : Colors.transparent,
                        child: ListTile(
                          dense: true,
                          leading: CircleAvatar(
                            radius: 16,
                            child: Icon(group ? Icons.groups_outlined : Icons.person_outline,
                                size: 18),
                          ),
                          title: Text(_name(c),
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          subtitle: Text(
                              [
                                if (c['company'] != null) c['company'],
                                if (c['is_monitored'] != true) 'nao guardado',
                                '${c['messages']} msg',
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 11.5)),
                          trailing: Text(_fmtDate(c['last_message_at']),
                              style: TextStyle(fontSize: 11, color: hint)),
                          onTap: () => _openConversation(c),
                        ),
                      );
                    }),
      ),
    ]);

    final open = _contacts.where((x) => x['id'].toString() == _openId).toList();
    final contact = open.isEmpty ? null : open.first;
    final msgs = (_conv?['messages'] as List?) ?? const [];
    Widget detail;
    if (_openId == null) {
      detail = Center(
          child: Text('Escolha uma conversa ao lado.', style: TextStyle(color: hint)));
    } else if (_convLoading) {
      detail = const Center(child: CircularProgressIndicator());
    } else {
      final monitored = (contact ?? _conv?['contact'])?['is_monitored'] == true;
      final connected = _mine?['status'] == 'connected';
      final queued = (_conv?['outbox'] as List?) ?? const [];
      detail = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 4, 6),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(_name(contact ?? (_conv?['contact'] as Map? ?? {})),
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
                Text(
                    [
                      contact?['phone'] ?? _conv?['contact']?['phone'],
                      contact?['company'],
                    ].where((e) => e != null).join(' · '),
                    style: TextStyle(fontSize: 12, color: hint)),
              ]),
            ),
            Text('Guardar mensagens', style: TextStyle(fontSize: 12, color: hint)),
            Switch(
              value: monitored,
              onChanged: contact == null ? null : (v) => _setMonitored(contact, v),
            ),
          ]),
        ),
        Divider(height: 1, color: Theme.of(context).dividerColor),
        Expanded(
          child: msgs.isEmpty && queued.isEmpty
              ? Center(
                  child: Text(
                      monitored
                          ? 'Nenhuma mensagem guardada ainda.'
                          : 'Este contato nao esta marcado como cliente: as mensagens dele nao sao guardadas.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: hint)))
              : ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  itemCount: msgs.length + queued.length,
                  itemBuilder: (context, i) {
                    if (i >= msgs.length) {
                      final o = queued[i - msgs.length] as Map;
                      final err = o['error'];
                      return _Bubble(
                          text: o['body'].toString(),
                          meta: err != null
                              ? '${_fmtDate(o['created_at'])} · ${err.toString()}'
                              : '${_fmtDate(o['created_at'])} · enviando...',
                          mine: true);
                    }
                    final m = msgs[i] as Map;
                    final mine = m['from_me'] == true;
                    final who = mine
                        ? (m['technician'] ?? 'tecnico')
                        : (m['sender'] ?? _name(contact ?? {}));
                    return _Bubble(
                        text: _kindText(m), meta: '${_fmtDate(m['sent_at'])} · $who', mine: mine);
                  }),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 0),
          child: !monitored
              ? Text('Ligue "Guardar mensagens" para conversar com este contato por aqui.',
                  style: TextStyle(fontSize: 11.5, color: hint))
              : !connected
                  ? const Text(
                      'Seu WhatsApp nao esta conectado: conecte pelo console (QR Code) para enviar por aqui.',
                      style: TextStyle(fontSize: 11.5, color: Color(0xFFD68910)))
                  : Row(children: [
                      Expanded(
                        child: TextField(
                          controller: _input,
                          maxLength: 4000,
                          decoration: const InputDecoration(
                              isDense: true,
                              counterText: '',
                              hintText: 'Mensagem pelo seu WhatsApp (Enter envia)'),
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _send(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      ElevatedButton(
                          onPressed: _sending ? null : _send,
                          child: Text(_sending ? 'Enviando...' : 'Enviar')),
                    ]),
        ),
      ]);
    }
    return _splitPane(context, list, detail);
  }
}

// ===================================================================== chamados

const Map<String, String> _ticketStatusTech = {
  'open': 'Pendente',
  'in_progress': 'Em atendimento',
  'awaiting_approval': 'Aguardando aprovacao',
  'closed': 'Encerrado',
};

const Map<String, Color> _ticketStatusColor = {
  'open': Color(0xFFC0392B),
  'in_progress': Color(0xFF1F5F8B),
  'awaiting_approval': Color(0xFFD68910),
  'closed': Color(0xFF8E8E8E),
};

const Map<String, String> _ticketSource = {
  'whatsapp': 'WhatsApp',
  'client': 'pelo VanguardOS',
  'alert': 'alerta',
  'manual': 'manual',
};

class _TicketsView extends StatefulWidget {
  final _Api api;
  const _TicketsView({required this.api});

  @override
  State<_TicketsView> createState() => _TicketsViewState();
}

class _TicketsViewState extends State<_TicketsView> {
  List<Map<String, dynamic>> _tickets = [];
  bool _onlyActive = true;
  String _query = '';
  String _error = '';
  bool _loading = true;
  String? _openId;
  Map<String, dynamic>? _detail;
  bool _detailLoading = false;
  bool _busy = false;
  final _reply = TextEditingController();
  Timer? _timer;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _debounce?.cancel();
    _reply.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final params = ['status=${_onlyActive ? 'active' : 'all'}'];
      if (_query.trim().isNotEmpty) params.add('q=${Uri.encodeQueryComponent(_query.trim())}');
      final r = await widget.api('GET', '/api/tickets?${params.join('&')}');
      if (!mounted) return;
      final list = (r as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
      // Mais recentes primeiro.
      list.sort((a, b) => (b['opened_at'] ?? '').toString().compareTo((a['opened_at'] ?? '').toString()));
      setState(() {
        _tickets = list;
        _error = '';
        _loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _loading = false;
        });
      }
    }
  }

  Future<void> _open(String id, {bool quiet = false}) async {
    setState(() {
      _openId = id;
      if (!quiet) {
        _detail = null;
        _detailLoading = true;
      }
    });
    try {
      final r = await widget.api('GET', '/api/tickets/$id');
      if (!mounted || _openId != id) return;
      setState(() {
        _detail = Map<String, dynamic>.from(r as Map);
        _detailLoading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _detailLoading = false);
        showToast(e.toString());
      }
    }
  }

  Future<void> _patch(Map<String, Object?> body) async {
    if (_openId == null || _busy) return;
    setState(() => _busy = true);
    try {
      await widget.api('PATCH', '/api/tickets/$_openId', body: body);
      await _open(_openId!, quiet: true);
      await _load();
    } catch (e) {
      showToast(e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _sendReply() async {
    final text = _reply.text.trim();
    if (text.isEmpty || _openId == null || _busy) return;
    final t = _detail?['ticket'] as Map?;
    setState(() => _busy = true);
    try {
      if (t?['source'] == 'client') {
        await widget.api('POST', '/api/tickets/$_openId/reply', body: {'text': text});
      } else {
        await widget.api('POST', '/api/wa/contacts/${t?['contact_id']}/send', body: {'text': text});
        showToast('Mensagem enviada pelo seu WhatsApp; aparece na conversa em instantes.');
      }
      _reply.clear();
      await _open(_openId!, quiet: true);
      await _load();
    } catch (e) {
      showToast(e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool _isNew(Map t) {
    try {
      return DateTime.now().difference(DateTime.parse(t['opened_at'].toString())).inHours < 24;
    } catch (_) {
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final hint = Theme.of(context).hintColor;
    final list = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(
        height: 34,
        child: TextField(
          decoration: InputDecoration(
              isDense: true,
              prefixIcon: Icon(VgIcons.search, size: 16),
              hintText: 'Buscar numero, titulo, empresa'),
          onChanged: (v) {
            _query = v;
            _debounce?.cancel();
            _debounce = Timer(const Duration(milliseconds: 400), _load);
          },
        ),
      ),
      const SizedBox(height: 6),
      Row(children: [
        ChoiceChip(
            label: const Text('Ativos'),
            selected: _onlyActive,
            onSelected: (_) {
              setState(() => _onlyActive = true);
              _load();
            }),
        const SizedBox(width: 6),
        ChoiceChip(
            label: const Text('Todos'),
            selected: !_onlyActive,
            onSelected: (_) {
              setState(() => _onlyActive = false);
              _load();
            }),
        const Spacer(),
        IconButton(
            tooltip: 'Atualizar', onPressed: _load, icon: Icon(VgIcons.refresh, size: 18)),
      ]),
      if (_error.isNotEmpty)
        Text(_error, style: const TextStyle(color: Color(0xFFC0392B))),
      Expanded(
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _tickets.isEmpty
                ? Center(child: Text('Nenhum chamado.', style: TextStyle(color: hint)))
                : ListView.builder(
                    itemCount: _tickets.length,
                    itemBuilder: (context, i) {
                      final t = _tickets[i];
                      final id = t['id'].toString();
                      final st = t['status']?.toString() ?? '';
                      final who = [t['company'], t['contact'] ?? t['device']]
                          .where((e) => e != null)
                          .join(' · ');
                      return Material(
                        color: id == _openId
                            ? Theme.of(context).colorScheme.primary.withOpacity(0.12)
                            : Colors.transparent,
                        child: ListTile(
                          dense: true,
                          title: Row(children: [
                            Text('#${t['number']} ',
                                style: TextStyle(color: hint, fontSize: 12)),
                            Expanded(
                                child: Text(t['title']?.toString() ?? '',
                                    maxLines: 1, overflow: TextOverflow.ellipsis)),
                          ]),
                          subtitle: Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: Wrap(spacing: 6, runSpacing: 2, children: [
                              _badge(_ticketStatusTech[st] ?? st,
                                  _ticketStatusColor[st] ?? Colors.grey),
                              if (_isNew(t)) _badge('novo', const Color(0xFF2E8B57)),
                              Text(
                                  [
                                    if (who.isNotEmpty) who,
                                    _ticketSource[t['source']] ?? t['source'],
                                    _fmtDate(t['opened_at']),
                                  ].join(' · '),
                                  style: const TextStyle(fontSize: 11.5)),
                            ]),
                          ),
                          onTap: () => _open(id),
                        ),
                      );
                    }),
      ),
    ]);

    Widget detail;
    if (_openId == null) {
      detail = Center(child: Text('Escolha um chamado ao lado.', style: TextStyle(color: hint)));
    } else if (_detailLoading || _detail == null) {
      detail = const Center(child: CircularProgressIndicator());
    } else {
      final t = Map<String, dynamic>.from(_detail!['ticket'] as Map);
      final st = t['status']?.toString() ?? '';
      final wa = (_detail!['messages'] as List?) ?? const [];
      final sup = (_detail!['support_messages'] as List?) ?? const [];
      final events = (_detail!['events'] as List?) ?? const [];
      // WhatsApp e aba de suporte numa linha do tempo so.
      final bubbles = <Map<String, dynamic>>[
        for (final m in wa)
          {
            'at': m['sent_at'],
            'mine': m['from_me'] == true,
            'text': _kindText(m as Map),
            'who': m['from_me'] == true
                ? (m['technician'] ?? 'tecnico')
                : (m['sender'] ?? t['contact'] ?? 'cliente'),
            'via': 'WhatsApp',
          },
        for (final m in sup)
          {
            'at': m['at'],
            'mine': m['from_client'] != true,
            'text': m['body'].toString(),
            'who': m['author'] ?? (m['from_client'] == true ? 'cliente' : 'tecnico'),
            'via': 'VanguardOS',
          },
      ]..sort((a, b) => (a['at'] ?? '').toString().compareTo((b['at'] ?? '').toString()));
      final viaWa = t['source'] != 'client' && t['contact_id'] != null;
      final canReply = st != 'closed' && (t['source'] == 'client' || viaWa);
      detail = ListView(padding: const EdgeInsets.fromLTRB(14, 0, 8, 12), children: [
        Text('#${t['number']} ${t['title']}',
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
        const SizedBox(height: 4),
        Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
          _badge(_ticketStatusTech[st] ?? st, _ticketStatusColor[st] ?? Colors.grey),
          Text(
              [
                t['company'],
                t['contact'] ?? t['contact_phone'],
                t['device'],
                _ticketSource[t['source']] ?? t['source'],
                'aberto ${_fmtDate(t['opened_at'])}',
                t['assigned'] == null ? 'sem responsavel' : 'com ${t['assigned']}',
              ].where((e) => e != null).join(' · '),
              style: TextStyle(fontSize: 12, color: hint)),
        ]),
        if ((t['summary'] ?? '').toString().isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SelectableText(t['summary'].toString()),
          ),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 6, children: [
          if (st != 'closed' && t['assigned'] == null)
            ElevatedButton(
                onPressed: _busy ? null : () => _patch({'assign_to_me': true}),
                child: const Text('Assumir')),
          if (st == 'open' && t['assigned'] != null)
            OutlinedButton(
                onPressed: _busy ? null : () => _patch({'status': 'in_progress'}),
                child: const Text('Em atendimento')),
          if (st != 'closed')
            OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _patch({'status': 'closed', 'note': 'encerrado pelo cliente VanguardOS do tecnico'}),
                child: const Text('Encerrar')),
          if (st == 'closed')
            OutlinedButton(
                onPressed: _busy ? null : () => _patch({'status': 'in_progress', 'note': 'reaberto'}),
                child: const Text('Reabrir')),
        ]),
        const SizedBox(height: 10),
        const Text('Conversa', style: TextStyle(fontWeight: FontWeight.w600)),
        if (bubbles.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Nenhuma mensagem ligada a este chamado.', style: TextStyle(color: hint)),
          )
        else
          ...bubbles.map((b) => _Bubble(
              text: b['text'].toString(),
              meta: '${_fmtDate(b['at'])} · ${b['who']} · ${b['via']}',
              mine: b['mine'] == true)),
        if (canReply)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(children: [
              Expanded(
                child: TextField(
                  controller: _reply,
                  decoration: InputDecoration(
                      isDense: true,
                      hintText: viaWa
                          ? 'Responder pelo seu WhatsApp'
                          : 'Responder (aparece no VanguardOS do cliente)'),
                  onSubmitted: (_) => _sendReply(),
                ),
              ),
              const SizedBox(width: 8),
              ElevatedButton(onPressed: _busy ? null : _sendReply, child: const Text('Enviar')),
            ]),
          ),
        if (events.isNotEmpty) ...[
          const SizedBox(height: 12),
          const Text('Historico', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          ...events.map((e) {
            final who = e['user_name'] ??
                (e['actor'] == 'ai' ? 'IA' : e['actor'] == 'system' ? 'sistema' : 'tecnico');
            final change = e['to_status'] != null
                ? '${_ticketStatusTech[e['from_status']] ?? e['from_status'] ?? '-'} -> ${_ticketStatusTech[e['to_status']] ?? e['to_status']}'
                : (e['kind'] ?? '').toString();
            return Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: Text(
                  '${_fmtDate(e['at'])} · $who · $change${e['reason'] != null ? ' - ${e['reason']}' : ''}',
                  style: TextStyle(fontSize: 12, color: hint)),
            );
          }),
        ],
      ]);
    }
    return _splitPane(context, list, detail);
  }
}

// ===================================================================== usuario

class _SupportView extends StatefulWidget {
  final _SupportKey support;
  final VoidCallback onTechLogin;
  const _SupportView({required this.support, required this.onTechLogin});

  @override
  State<_SupportView> createState() => _SupportViewState();
}

class _SupportViewState extends State<_SupportView> {
  final _text = TextEditingController();
  final _name = TextEditingController();
  final _scroll = ScrollController();
  Map<String, dynamic>? _thread;
  String _error = '';
  bool _sending = false;
  Timer? _timer;
  int _lastCount = 0;

  Future<dynamic> api(String method, String path, {Object? body}) => _request(
      method, '${widget.support.api}$path', {'X-Support-Key': widget.support.key},
      body: body);

  @override
  void initState() {
    super.initState();
    _name.text = bind.mainGetLocalOption(key: _kSupportNameOpt);
    _load();
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _text.dispose();
    _name.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final r = await api('GET', '/api/support/thread');
      if (!mounted) return;
      final count = ((r['messages'] as List?) ?? const []).length;
      setState(() {
        _thread = Map<String, dynamic>.from(r as Map);
        _error = '';
      });
      if (count != _lastCount) {
        _lastCount = count;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
        });
      }
    } on _Unauthorized {
      if (mounted) {
        setState(() => _error =
            'Esta maquina ainda nao esta liberada para o suporte pelo VanguardOS. Tente de novo em alguns minutos.');
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _send() async {
    final text = _text.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final name = _name.text.trim();
      await bind.mainSetLocalOption(key: _kSupportNameOpt, value: name);
      await api('POST', '/api/support/messages',
          body: {'text': text, if (name.isNotEmpty) 'name': name});
      _text.clear();
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final hint = Theme.of(context).hintColor;
    final dev = _thread?['device'] as Map?;
    final t = _thread?['ticket'] as Map?;
    final msgs = (_thread?['messages'] as List?) ?? const [];
    final closed = t != null && t['status'] == 'closed';

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Falar com o suporte', style: Theme.of(context).textTheme.titleLarge),
            Text(
                dev == null
                    ? 'Escreva o que esta acontecendo. Um tecnico responde por aqui.'
                    : '${dev['hostname']} · ${dev['company']} · um tecnico responde por aqui.',
                style: TextStyle(color: hint)),
          ]),
        ),
        TextButton(onPressed: widget.onTechLogin, child: const Text('Sou tecnico')),
      ]),
      if (t != null)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
              'Chamado #${t['number']} · ${_ticketStatus[t['status']] ?? t['status']}'
              '${t['assigned'] != null && !closed ? ' com ${t['assigned']}' : ''}',
              style: TextStyle(
                  fontWeight: FontWeight.w600,
                  color: closed ? hint : MyTheme.accent)),
        ),
      const SizedBox(height: 8),
      Expanded(
        child: Container(
          decoration: BoxDecoration(
              border: Border.all(color: Theme.of(context).dividerColor),
              borderRadius: BorderRadius.circular(8)),
          padding: const EdgeInsets.all(8),
          child: msgs.isEmpty
              ? Center(
                  child: Text(
                      'Descreva o problema (ex.: "a impressora nao imprime").\n'
                      'A mensagem abre um chamado e o tecnico pode acessar este computador para ajudar.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: hint)))
              : ListView(
                  controller: _scroll,
                  children: [
                    ...msgs.map((m) {
                      final mine = m['from_client'] == true;
                      return _Bubble(
                          text: m['body'].toString(),
                          meta: '${_fmtDate(m['at'])} · ${m['author'] ?? (mine ? 'voce' : 'suporte')}',
                          mine: mine);
                    }),
                    if (closed)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                            'Este chamado foi encerrado. Se precisar de algo mais, escreva abaixo e um novo chamado sera aberto.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: hint, fontSize: 12)),
                      ),
                  ],
                ),
        ),
      ),
      if (_error.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(_error, style: const TextStyle(color: Color(0xFFC0392B))),
        ),
      const SizedBox(height: 8),
      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        SizedBox(
          width: 150,
          child: TextField(
            controller: _name,
            decoration: const InputDecoration(isDense: true, labelText: 'Seu nome'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _text,
            minLines: 1,
            maxLines: 4,
            maxLength: 4000,
            decoration: const InputDecoration(
                isDense: true, counterText: '', hintText: 'Escreva sua mensagem'),
            onSubmitted: (_) => _send(),
          ),
        ),
        const SizedBox(width: 8),
        ElevatedButton(
            onPressed: _sending ? null : _send,
            child: Text(_sending ? 'Enviando...' : 'Enviar')),
      ]),
    ]);
  }
}

// ===================================================================== modo compacto

/// Maquinas de cliente (com a chave de suporte que o agente grava): a janela abre pequena, no canto do
/// relogio, so com o ID, a conversa com o suporte e os chamados da maquina. O botao do rodape abre a
/// janela completa; "Modo compacto" na janela completa volta para ca.
final ValueNotifier<bool> vgCompactExpanded = ValueNotifier<bool>(false);

bool? _vgCompactCache;

bool vgCompactAvailable() =>
    _vgCompactCache ??= Platform.isWindows &&
        !_isQuickSupport() &&
        (_vgAgentInstalled() || _readSupportKey() != null);

const Size _kCompactSize = Size(340, 610);

const Map<String, String> _ticketStatusShort = {
  'open': 'Aguardando tecnico',
  'in_progress': 'Em atendimento',
  'awaiting_approval': 'Aguardando voce',
  'closed': 'Encerrado',
};

const Map<String, Color> _ticketStatusShortColor = {
  'open': Color(0xFFD68910),
  'in_progress': Color(0xFF1F5F8B),
  'awaiting_approval': Color(0xFFD68910),
  'closed': Color(0xFF2E8B57),
};

/// Botao da janela completa para voltar ao modo compacto (so nas maquinas de cliente).
class VgCompactBackButton extends StatelessWidget {
  const VgCompactBackButton({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    if (!vgCompactAvailable()) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: TextButton.icon(
        onPressed: () => vgCompactExpanded.value = false,
        icon: const Icon(Icons.close_fullscreen, size: 16),
        label: const Text('Modo compacto'),
      ),
    );
  }
}

class VgCompactHome extends StatefulWidget {
  const VgCompactHome({Key? key}) : super(key: key);

  @override
  State<VgCompactHome> createState() => _VgCompactHomeState();
}

class _VgCompactHomeState extends State<VgCompactHome> {
  static Size? _restoreSize;
  static bool _restoreMax = false;

  _SupportKey? _support = _readSupportKey();
  final _text = TextEditingController();
  final _name = TextEditingController();
  final _scroll = ScrollController();
  Map<String, dynamic>? _thread;
  List<dynamic> _tickets = const [];
  Map<String, dynamic>? _agent;
  Map<String, dynamic>? _viewing; // chamado do historico aberto na aba Chamados
  int _tab = 0;
  String _error = '';
  bool _sending = false;
  bool _askName = false;
  Timer? _timer;
  int _lastCount = 0;

  Future<dynamic> api(String method, String path, {Object? body}) => _request(
      method, '${_support!.api}$path', {'X-Support-Key': _support!.key},
      body: body);

  @override
  void initState() {
    super.initState();
    _name.text = bind.mainGetLocalOption(key: _kSupportNameOpt);
    _askName = _name.text.trim().isEmpty;
    WidgetsBinding.instance.addPostFrameCallback((_) => _enter());
    // A tela inicial restaura a posicao/tamanho salvos logo depois de abrir: encolhe de novo.
    Future.delayed(const Duration(milliseconds: 700), () {
      if (mounted) _enter();
    });
    _load();
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _load());
  }

  Future<void> _enter() async {
    if (!Platform.isWindows) return;
    stateGlobal.showTabBar.value = false;
    try {
      if (await windowManager.isMaximized()) {
        _restoreMax = true;
        await windowManager.unmaximize();
      }
      final size = await windowManager.getSize();
      if (size.width > _kCompactSize.width + 40) _restoreSize = size;
      if ((size.width - _kCompactSize.width).abs() > 2 ||
          (size.height - _kCompactSize.height).abs() > 2) {
        await windowManager.setSize(_kCompactSize);
        // Canto do relogio (a area util ja desconta a barra de tarefas).
        await windowManager.setAlignment(Alignment.bottomRight);
      }
      setResizable(false);
    } catch (e) {
      debugPrint('VanguardOS: janela compacta: $e');
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _text.dispose();
    _name.dispose();
    _scroll.dispose();
    if (Platform.isWindows) {
      final size = _restoreSize, max = _restoreMax;
      _restoreMax = false;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        stateGlobal.showTabBar.value = true;
        setResizable(true);
        try {
          await windowManager.setSize(size ?? _kHomeSize);
          await windowManager.center();
          if (max) await windowManager.maximize();
        } catch (_) {}
      });
    }
    super.dispose();
  }

  Future<void> _load() async {
    if (_support == null) {
      // O agente grava a chave de suporte alguns minutos depois de instalar: tenta de novo a cada ciclo.
      final k = _readSupportKey();
      if (k == null) return;
      if (!mounted) return;
      setState(() => _support = k);
    }
    try {
      final r = await api('GET', '/api/support/thread');
      dynamic h;
      try {
        h = await api('GET', '/api/support/tickets');
      } catch (_) {}
      if (!mounted) return;
      final count = ((r['messages'] as List?) ?? const []).length;
      setState(() {
        _thread = Map<String, dynamic>.from(r as Map);
        if (h is Map) {
          _tickets = (h['tickets'] as List?) ?? const [];
          _agent = h['agent'] is Map ? Map<String, dynamic>.from(h['agent'] as Map) : null;
        }
        _error = '';
      });
      if (count != _lastCount) {
        _lastCount = count;
        _scrollDown();
      }
    } on _Unauthorized {
      if (mounted) {
        setState(() => _error =
            'Esta maquina ainda nao esta liberada para o suporte. Tente de novo em alguns minutos.');
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  void _scrollDown() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  Future<void> _send() async {
    final text = _text.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final name = _name.text.trim();
      await bind.mainSetLocalOption(key: _kSupportNameOpt, value: name);
      await api('POST', '/api/support/messages',
          body: {'text': text, if (name.isNotEmpty) 'name': name});
      _text.clear();
      if (mounted && name.isNotEmpty) setState(() => _askName = false);
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _openTicket(Map t) async {
    try {
      final r = await api('GET', '/api/support/tickets/${t['id']}');
      if (!mounted) return;
      final m = Map<String, dynamic>.from(r as Map);
      m['subject'] = t['subject'];
      setState(() {
        _viewing = m;
        _error = '';
      });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  int get _openCount => _tickets.where((t) => t['status'] != 'closed').length;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      color: theme.colorScheme.background,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _titleBar(context),
        _idCard(context),
        if (_support != null) _tabs(context),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: _support == null
                ? Center(
                    child: Text('A conversa com o suporte aparece aqui em alguns minutos, quando o agente terminar a ativacao.',
                        textAlign: TextAlign.center, style: TextStyle(color: theme.hintColor)))
                : (_tab == 0 ? _chat(context) : _history(context)),
          ),
        ),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
            child: Text(_error,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Color(0xFFC0392B), fontSize: 12)),
          ),
        _footer(context),
      ]),
    );
  }

  Widget _titleBar(BuildContext context) {
    Widget btn(IconData icon, String tip, VoidCallback onTap) => InkWell(
          onTap: onTap,
          child: Tooltip(
            message: tip,
            child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                child: Icon(icon, size: 16)),
          ),
        );
    return SizedBox(
      height: 34,
      child: Row(children: [
        Expanded(
          child: DragToMoveArea(
            child: Row(children: [
              const SizedBox(width: 10),
              loadIcon(18),
              const SizedBox(width: 8),
              const Text('VanguardOS', style: TextStyle(fontWeight: FontWeight.w600)),
            ]),
          ),
        ),
        btn(Icons.remove, 'Minimizar', () => windowManager.minimize()),
        btn(Icons.close, 'Fechar', () => windowManager.close()),
      ]),
    );
  }

  Widget _idCard(BuildContext context) {
    const soft = Color(0xFFCFE0EE);
    return ChangeNotifierProvider.value(
      value: gFFI.serverModel,
      child: Consumer<ServerModel>(builder: (context, model, _) {
        void copy(String value, String what) {
          Clipboard.setData(ClipboardData(text: value));
          showToast('$what copiado');
        }

        return Container(
          margin: const EdgeInsets.fromLTRB(10, 2, 10, 8),
          padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            gradient: const LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [Color(0xFF194363), Color(0xFF2A86C4)]),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Seu computador', style: TextStyle(color: soft, fontSize: 12)),
            const SizedBox(height: 2),
            Row(children: [
              Expanded(
                child: InkWell(
                  onTap: () => copy(model.serverId.text, 'ID'),
                  child: Tooltip(
                    message: 'ID de acesso. Clique para copiar.',
                    child: Text(model.serverId.text,
                        maxLines: 1,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 21,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.8)),
                  ),
                ),
              ),
              InkWell(
                onTap: () => copy(model.serverPasswd.text, 'Senha'),
                child: Tooltip(
                  message: 'Senha de uso unico. Clique para copiar.',
                  child: Text(model.serverPasswd.text,
                      style: const TextStyle(
                          color: Colors.white, fontSize: 14, fontFamily: 'monospace')),
                ),
              ),
              InkWell(
                onTap: () => bind.mainUpdateTemporaryPassword(),
                child: const Tooltip(
                  message: 'Trocar a senha',
                  child: Padding(
                      padding: EdgeInsets.all(6),
                      child: Icon(Icons.refresh, size: 16, color: Colors.white)),
                ),
              ),
            ]),
          ]),
        );
      }),
    );
  }

  Widget _tabs(BuildContext context) {
    final theme = Theme.of(context);
    Widget tab(int i, String label, {int badge = 0}) {
      final on = _tab == i;
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => setState(() {
            _tab = i;
            _viewing = null;
            if (i == 0) _scrollDown();
          }),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 6),
            decoration: BoxDecoration(
              color: on ? theme.colorScheme.background : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
              border: on ? Border.all(color: theme.dividerColor) : null,
            ),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Text(label,
                  style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                      color: on ? null : theme.hintColor)),
              if (badge > 0) ...[
                const SizedBox(width: 6),
                _badge('$badge', MyTheme.accent),
              ],
            ]),
          ),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
          color: theme.dividerColor.withOpacity(0.25), borderRadius: BorderRadius.circular(8)),
      child: Row(children: [tab(0, 'Suporte'), tab(1, 'Chamados', badge: _openCount)]),
    );
  }

  Widget _messageList(BuildContext context, List msgs, {String empty = '', String? tail}) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
          border: Border.all(color: theme.dividerColor), borderRadius: BorderRadius.circular(8)),
      padding: const EdgeInsets.all(8),
      child: msgs.isEmpty
          ? Center(
              child: Text(empty,
                  textAlign: TextAlign.center, style: TextStyle(color: theme.hintColor, fontSize: 12.5)))
          : ListView(controller: _scroll, children: [
              ...msgs.map((m) {
                final mine = m['from_client'] == true;
                return _Bubble(
                    text: m['body'].toString(),
                    meta: '${_fmtDate(m['at'])} · ${m['author'] ?? (mine ? 'voce' : 'suporte')}',
                    mine: mine);
              }),
              if (tail != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(tail,
                      textAlign: TextAlign.center,
                      style: TextStyle(color: theme.hintColor, fontSize: 12)),
                ),
            ]),
    );
  }

  Widget _chat(BuildContext context) {
    final theme = Theme.of(context);
    final t = _thread?['ticket'] as Map?;
    final msgs = (_thread?['messages'] as List?) ?? const [];
    final closed = t != null && t['status'] == 'closed';
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(
          t == null
              ? 'Escreva o que esta acontecendo. Um tecnico responde por aqui.'
              : 'Chamado #${t['number']} · ${_ticketStatusShort[t['status']] ?? t['status']}'
                  '${t['assigned'] != null && !closed ? ' com ${t['assigned']}' : ''}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
              fontSize: 12.5,
              fontWeight: t == null ? FontWeight.w400 : FontWeight.w600,
              color: t == null || closed ? theme.hintColor : MyTheme.accent)),
      const SizedBox(height: 6),
      Expanded(
        child: _messageList(context, msgs,
            empty: 'Descreva o problema\n(ex.: "a impressora nao imprime").\n'
                'A mensagem abre um chamado.',
            tail: closed
                ? 'Chamado encerrado. Se precisar de algo mais, escreva abaixo e um novo chamado sera aberto.'
                : null),
      ),
      const SizedBox(height: 8),
      if (_askName)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: TextField(
            controller: _name,
            maxLength: 120,
            decoration:
                const InputDecoration(isDense: true, counterText: '', hintText: 'Seu nome'),
          ),
        ),
      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Expanded(
          child: TextField(
            controller: _text,
            minLines: 1,
            maxLines: 3,
            maxLength: 4000,
            decoration: const InputDecoration(
                isDense: true, counterText: '', hintText: 'Escreva sua mensagem'),
            onSubmitted: (_) => _send(),
          ),
        ),
        const SizedBox(width: 6),
        Tooltip(
          message: 'Enviar',
          child: ElevatedButton(
            onPressed: _sending ? null : _send,
            style: ElevatedButton.styleFrom(
                minimumSize: const Size(40, 36), padding: const EdgeInsets.symmetric(horizontal: 10)),
            child: _sending
                ? const SizedBox(
                    width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.send, size: 16),
          ),
        ),
      ]),
      const SizedBox(height: 6),
    ]);
  }

  Widget _history(BuildContext context) {
    final theme = Theme.of(context);
    final v = _viewing;
    if (v != null) {
      final t = v['ticket'] as Map;
      final status = t['status'].toString();
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          InkWell(
            onTap: () => setState(() => _viewing = null),
            child: const Padding(
                padding: EdgeInsets.all(4), child: Icon(Icons.arrow_back, size: 16)),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text('#${t['number']} · ${v['subject'] ?? ''}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          _badge(_ticketStatusShort[status] ?? status,
              _ticketStatusShortColor[status] ?? theme.hintColor),
        ]),
        const SizedBox(height: 6),
        Expanded(
            child: _messageList(context, (v['messages'] as List?) ?? const [],
                empty: 'Sem mensagens neste chamado.')),
        const SizedBox(height: 6),
        if (status != 'closed')
          TextButton(
              onPressed: () => setState(() {
                    _tab = 0;
                    _viewing = null;
                    _scrollDown();
                  }),
              child: const Text('Responder na aba Suporte')),
      ]);
    }

    return ListView(children: [
      if (_tickets.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 24),
          child: Text('Nenhum chamado aberto por este computador ainda.',
              textAlign: TextAlign.center, style: TextStyle(color: theme.hintColor)),
        ),
      ..._tickets.map((t) {
        final status = t['status'].toString();
        final closed = status == 'closed';
        final sub = closed
            ? 'Aberto ${_fmtDate(t['opened_at'])} · encerrado ${_fmtDate(t['closed_at'])}'
            : 'Aberto ${_fmtDate(t['opened_at'])}'
                '${t['assigned'] != null ? ' · ${t['assigned']}' : ''}'
                '${t['last_from_support'] == true ? ' · o suporte respondeu' : ''}';
        return InkWell(
          onTap: () => _openTicket(t as Map),
          child: Container(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
            decoration:
                BoxDecoration(border: Border(bottom: BorderSide(color: theme.dividerColor))),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('#${t['number']} · ${t['subject']}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600)),
                  Text(sub,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: theme.hintColor)),
                ]),
              ),
              const SizedBox(width: 6),
              _badge(_ticketStatusShort[status] ?? status,
                  _ticketStatusShortColor[status] ?? theme.hintColor),
            ]),
          ),
        );
      }),
      const SizedBox(height: 10),
      _agentStatus(context),
      const SizedBox(height: 8),
    ]);
  }

  Widget _agentStatus(BuildContext context) {
    final theme = Theme.of(context);
    const ok = Color(0xFF2E8B57), warn = Color(0xFFD68910);
    final a = _agent;
    final online = a != null && a['online'] == true;
    Widget line(bool good, String text) => Padding(
          padding: const EdgeInsets.only(top: 3),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(good ? Icons.check_circle_outline : Icons.error_outline,
                size: 14, color: good ? ok : warn),
            const SizedBox(width: 6),
            Expanded(
                child: Text(text, style: TextStyle(fontSize: 12, color: theme.hintColor))),
          ]),
        );
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
      decoration: BoxDecoration(
          color: theme.dividerColor.withOpacity(0.25), borderRadius: BorderRadius.circular(8)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Status do agente', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5)),
        line(
            online,
            a == null
                ? 'Sem informacao do agente ainda.'
                : online
                    ? 'Ligado ao suporte · ultima verificacao ${_fmtDate(a['last_seen_at'])}'
                    : 'Sem contato com o suporte desde ${_fmtDate(a['last_seen_at'])}'),
        Obx(() {
          final ready = stateGlobal.svcStatus.value == SvcStatus.ready;
          final ver = _kVgBuild.isEmpty ? '' : ' · versao ${_kVgBuild.replaceFirst('vg-', '')}';
          return line(ready, (ready ? 'Acesso remoto pronto' : 'Acesso remoto conectando') + ver);
        }),
        if (a != null && (a['agent_version'] ?? '').toString().isNotEmpty)
          line(true, 'Agente versao ${a['agent_version']}'),
      ]),
    );
  }

  Widget _footer(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      height: 32,
      margin: const EdgeInsets.only(top: 4),
      padding: const EdgeInsets.only(left: 12, right: 4),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: theme.dividerColor))),
      child: Row(children: [
        // Mantem o estado da conexao atualizado (o widget original faz a consulta periodica).
        const Offstage(child: OnlineStatusWidget()),
        Obx(() {
          final s = stateGlobal.svcStatus.value;
          final color = s == SvcStatus.ready
              ? const Color(0xFF32BEA6)
              : (s == SvcStatus.connecting ? const Color(0xFFD68910) : const Color(0xFFE04F5F));
          final label = s == SvcStatus.ready
              ? 'Pronto'
              : (s == SvcStatus.connecting ? 'Conectando...' : 'Sem conexao');
          return Row(children: [
            Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(4))),
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 12, color: theme.hintColor)),
          ]);
        }),
        const Spacer(),
        InkWell(
          onTap: () => vgCompactExpanded.value = true,
          child: const Tooltip(
            message: 'Abrir a janela completa',
            child: Padding(padding: EdgeInsets.all(8), child: Icon(Icons.open_in_full, size: 15)),
          ),
        ),
      ]),
    );
  }
}
