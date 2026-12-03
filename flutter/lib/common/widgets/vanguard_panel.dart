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

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher_string.dart';

import '../../common.dart';
import '../../models/platform_model.dart';

const String kVgApiDefault = 'https://srv2230365.hstgr.cloud';
const String _kTokenOpt = 'vg-console-token';
const String _kUserOpt = 'vg-console-user';
const String _kSupportNameOpt = 'vg-support-name';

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
  String _token = '';
  String _userName = '';
  _SupportKey? _support;
  bool _showLogin = false;

  @override
  void initState() {
    super.initState();
    _token = bind.mainGetLocalOption(key: _kTokenOpt);
    _userName = bind.mainGetLocalOption(key: _kUserOpt);
    _support = _readSupportKey();
  }

  Future<void> _onLogin(String token, String name) async {
    await bind.mainSetLocalOption(key: _kTokenOpt, value: token);
    await bind.mainSetLocalOption(key: _kUserOpt, value: name);
    setState(() {
      _token = token;
      _userName = name;
      _showLogin = false;
    });
  }

  Future<void> _onLogout({bool callServer = true}) async {
    final tok = _token;
    await bind.mainSetLocalOption(key: _kTokenOpt, value: '');
    await bind.mainSetLocalOption(key: _kUserOpt, value: '');
    setState(() {
      _token = '';
      _userName = '';
    });
    if (callServer && tok.isNotEmpty) {
      try {
        await _request('POST', '$kVgApiDefault/api/auth/logout',
            {'Authorization': 'Bearer $tok'});
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_token.isNotEmpty) {
      return _TechView(
          token: _token,
          userName: _userName,
          onLogout: () => _onLogout(),
          onExpired: () => _onLogout(callServer: false));
    }
    if (_support != null && !_showLogin) {
      return _SupportView(
          support: _support!,
          onTechLogin: () => setState(() => _showLogin = true));
    }
    return _LoginView(
        onLogin: _onLogin,
        onBack: _support == null ? null : () => setState(() => _showLogin = false));
  }
}

// ===================================================================== login

class _LoginView extends StatefulWidget {
  final Future<void> Function(String token, String name) onLogin;
  final VoidCallback? onBack;
  const _LoginView({required this.onLogin, this.onBack});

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
    return Center(
      child: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Console VanguardOS',
                  style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(
                  'Entre com o seu login de tecnico para ver as maquinas, o desempenho e os pedidos de suporte.',
                  style: TextStyle(color: Theme.of(context).hintColor)),
              const SizedBox(height: 16),
              TextField(
                controller: _email,
                decoration: const InputDecoration(labelText: 'E-mail'),
                keyboardType: TextInputType.emailAddress,
                autofocus: true,
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _password,
                decoration: const InputDecoration(labelText: 'Senha'),
                obscureText: true,
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: _busy ? null : _submit,
                child: Text(_busy ? 'Entrando...' : 'Entrar'),
              ),
              if (_error.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 10),
                  child: Text(_error,
                      style: const TextStyle(color: Color(0xFFC0392B))),
                ),
              if (widget.onBack != null)
                TextButton(
                    onPressed: widget.onBack,
                    child: const Text('Voltar para o suporte')),
            ],
          ),
        ),
      ),
    );
  }
}

// ===================================================================== tecnico

class _TechView extends StatefulWidget {
  final String token;
  final String userName;
  final VoidCallback onLogout;
  final VoidCallback onExpired;
  const _TechView(
      {required this.token,
      required this.userName,
      required this.onLogout,
      required this.onExpired});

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

  bool _needsAttention(Map<String, dynamic> d) {
    final p = d['perf'] as Map?;
    return d['support_ticket_id'] != null ||
        ((d['open_alerts'] ?? 0) as num) > 0 ||
        ((d['criticals'] ?? 0) as num) > 0 ||
        (_num(p?['cpu']) ?? 0) >= 90 ||
        (_num(p?['ram']) ?? 0) >= 92 ||
        (_num(p?['disk']) ?? 0) >= 95;
  }

  @override
  Widget build(BuildContext context) {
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
