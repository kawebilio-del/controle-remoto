import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

const bg = Color(0xFFF6F6F6), shD = Color(0xFFD9DBDD), ic = Color(0xFF9AA39B), acc = Color(0xFF1FD1B0), red = Color(0xFFF05252);
const _t = Duration(seconds: 5);
enum Brand { roku, samsung, lg }

class Tv {
  final String name, ip;
  final Brand brand;
  Tv(this.name, this.ip, this.brand);
}

HttpClient _loose() => HttpClient()..badCertificateCallback = (c, h, p) => true;

abstract class Driver {
  Future<void> connect();
  Future<void> send(String k);
  Future<void> text(String t) async => throw UnsupportedError('Teclado nao suportado');
  void close() {}
}

class Roku extends Driver {
  Roku(this.ip);
  final String ip;
  int _in = 0;
  static const _m = {'power': 'Power', 'up': 'Up', 'down': 'Down', 'left': 'Left', 'right': 'Right', 'ok': 'Select', 'home': 'Home', 'back': 'Back', 'menu': 'Info', 'volup': 'VolumeUp', 'voldown': 'VolumeDown'};
  Future<int> _http(String method, String path) async {
    final c = HttpClient()..connectionTimeout = _t;
    try {
      final u = Uri.parse('http://$ip:8060$path');
      final r = await (method == 'GET' ? c.getUrl(u) : c.postUrl(u));
      final resp = await r.close();
      await resp.drain<void>();
      return resp.statusCode;
    } finally {
      c.close();
    }
  }
  @override
  Future<void> connect() async {
    if (await _http('GET', '/query/device-info') != 200) throw 'Roku sem resposta';
  }
  @override
  Future<void> send(String k) async {
    if (k == 'input') {
      _in = (_in + 1) % 4;
      k = ['InputHDMI1', 'InputHDMI2', 'InputHDMI3', 'InputTuner'][_in];
    } else {
      k = _m[k]!;
    }
    await _http('POST', '/keypress/$k');
  }
  @override
  Future<void> text(String t) async {
    for (final r in t.runes) {
      await _http('POST', '/keypress/Lit_${Uri.encodeComponent(String.fromCharCode(r))}');
    }
  }
}

class Samsung extends Driver {
  Samsung(this.ip);
  final String ip;
  WebSocket? _ws;
  static const _m = {'power': 'KEY_POWER', 'input': 'KEY_SOURCE', 'up': 'KEY_UP', 'down': 'KEY_DOWN', 'left': 'KEY_LEFT', 'right': 'KEY_RIGHT', 'ok': 'KEY_ENTER', 'home': 'KEY_HOME', 'back': 'KEY_RETURN', 'menu': 'KEY_MENU', 'volup': 'KEY_VOLUP', 'voldown': 'KEY_VOLDOWN'};
  @override
  Future<void> connect() async {
    final p = await SharedPreferences.getInstance();
    final tk = p.getString('sam_$ip');
    final name = base64.encode(utf8.encode('Controle Remoto'));
    final url = 'wss://$ip:8002/api/v2/channels/samsung.remote.api?name=$name${tk != null ? '&token=$tk' : ''}';
    final ws = await WebSocket.connect(url, customClient: _loose()).timeout(const Duration(seconds: 8));
    _ws = ws;
    final ready = Completer<void>();
    ws.listen((m) {
      try {
        final j = jsonDecode(m as String);
        if (j['event'] == 'ms.channel.connect') {
          final t = j['data']?['token'];
          if (t != null) p.setString('sam_$ip', t.toString());
          if (!ready.isCompleted) ready.complete();
        }
      } catch (_) {}
    }, onDone: () {
      _ws = null;
      if (!ready.isCompleted) ready.completeError('fechou');
    }, onError: (_) {
      if (!ready.isCompleted) ready.completeError('erro');
    });
    await ready.future.timeout(const Duration(seconds: 30));
  }
  @override
  Future<void> send(String k) async {
    if (_ws == null) throw 'desconectado';
    _ws!.add(jsonEncode({'method': 'ms.remote.control', 'params': {'Cmd': 'Click', 'DataOfCmd': _m[k], 'Option': 'false', 'TypeOfRemote': 'SendRemoteKey'}}));
  }
  @override
  void close() => _ws?.close();
}

class Lg extends Driver {
  Lg(this.ip);
  final String ip;
  WebSocket? _ws, _ptr;
  int _id = 0;
  final _wait = <String, Completer<Map<String, dynamic>>>{};
  static const _b = {'up': 'UP', 'down': 'DOWN', 'left': 'LEFT', 'right': 'RIGHT', 'ok': 'ENTER', 'home': 'HOME', 'back': 'BACK', 'menu': 'MENU'};
  Future<WebSocket> _open() async {
    try {
      return await WebSocket.connect('wss://$ip:3001', customClient: _loose()).timeout(const Duration(seconds: 4));
    } catch (_) {
      return await WebSocket.connect('ws://$ip:3000').timeout(const Duration(seconds: 4));
    }
  }
  Future<Map<String, dynamic>> _req(String uri, [Map<String, dynamic>? pl]) {
    final id = 'r${_id++}';
    final c = Completer<Map<String, dynamic>>();
    _wait[id] = c;
    _ws!.add(jsonEncode({'type': 'request', 'id': id, 'uri': uri, if (pl != null) 'payload': pl}));
    return c.future.timeout(_t);
  }
  @override
  Future<void> connect() async {
    final p = await SharedPreferences.getInstance();
    final ws = await _open();
    _ws = ws;
    final reg = Completer<Map<String, dynamic>>();
    _wait['reg'] = reg;
    ws.listen((m) {
      try {
        final j = jsonDecode(m as String) as Map<String, dynamic>;
        final id = j['id']?.toString();
        if (id == 'reg') {
          if (j['type'] == 'registered') {
            p.setString('lg_$ip', j['payload']['client-key'].toString());
            if (!reg.isCompleted) reg.complete(j);
          }
        } else {
          final c = _wait.remove(id);
          if (c != null && !c.isCompleted) c.complete(j);
        }
      } catch (_) {}
    }, onDone: () => _ws = null);
    ws.add(jsonEncode({'type': 'register', 'id': 'reg', 'payload': {'forcePairing': false, 'pairingType': 'PROMPT', if (p.getString('lg_$ip') != null) 'client-key': p.getString('lg_$ip'), 'manifest': {'manifestVersion': 1, 'permissions': ['LAUNCH', 'CONTROL_AUDIO', 'CONTROL_POWER', 'CONTROL_INPUT_TEXT', 'CONTROL_MOUSE_AND_KEYBOARD', 'CONTROL_INPUT_TV']}}}));
    await reg.future.timeout(const Duration(seconds: 30));
    final r = await _req('ssap://com.webos.service.networkinput/getPointerInputSocket');
    _ptr = await WebSocket.connect(r['payload']['socketPath'] as String, customClient: _loose());
  }
  @override
  Future<void> send(String k) async {
    if (_ws == null) throw 'desconectado';
    if (k == 'power') {
      await _req('ssap://system/turnOff');
    } else if (k == 'volup') {
      await _req('ssap://audio/volumeUp');
    } else if (k == 'voldown') {
      await _req('ssap://audio/volumeDown');
    } else if (k == 'input') {
      await _req('ssap://com.webos.applicationManager/launch', {'id': 'com.webos.app.inputpicker'});
    } else {
      _ptr!.add('type:button\nname:${_b[k]}\n\n');
    }
  }
  @override
  Future<void> text(String t) async {
    await _req('ssap://com.webos.service.ime/insertText', {'text': t, 'replace': 0});
  }
  @override
  void close() {
    _ws?.close();
    _ptr?.close();
  }
}

Future<List<Tv>> discover() async {
  final found = <String, Tv>{};
  final jobs = <Future<void>>[];
  final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  final sub = sock.listen((e) {
    if (e != RawSocketEvent.read) return;
    final d = sock.receive();
    if (d == null) return;
    jobs.add(_identify(d.address.address, utf8.decode(d.data, allowMalformed: true), found));
  });
  for (final st in ['roku:ecp', 'urn:dial-multiscreen-org:service:dial:1', 'urn:samsung.com:device:RemoteControlReceiver:1', 'urn:lge-com:service:webos-second-screen:1']) {
    sock.send(utf8.encode('M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nMX: 2\r\nST: $st\r\n\r\n'), InternetAddress('239.255.255.250'), 1900);
  }
  await Future.delayed(const Duration(seconds: 4));
  await sub.cancel();
  sock.close();
  await Future.wait(jobs);
  return found.values.toList();
}

Future<void> _identify(String ip, String txt, Map<String, Tv> found) async {
  if (found.containsKey(ip)) return;
  String xml = '';
  for (final l in txt.split('\r\n')) {
    if (l.toLowerCase().startsWith('location:')) {
      final c = HttpClient()..connectionTimeout = const Duration(seconds: 2);
      try {
        final r = await (await c.getUrl(Uri.parse(l.substring(9).trim()))).close();
        xml = await r.transform(utf8.decoder).join();
      } catch (_) {}
      c.close();
    }
  }
  final all = (txt + xml).toLowerCase();
  Brand? b;
  if (all.contains('roku')) {
    b = Brand.roku;
  } else if (all.contains('samsung')) {
    b = Brand.samsung;
  } else if (all.contains('webos') || all.contains('lg electronics') || all.contains('lge')) {
    b = Brand.lg;
  }
  if (b == null) return;
  final m = RegExp(r'<friendlyName>(.*?)</friendlyName>').firstMatch(xml);
  found[ip] = Tv(m?.group(1) ?? b.name.toUpperCase(), ip, b);
}

void main() => runApp(MaterialApp(debugShowCheckedModeBanner: false, title: 'Controle Remoto', theme: ThemeData(useMaterial3: true, scaffoldBackgroundColor: bg, colorSchemeSeed: acc), home: const Home()));

class NBtn extends StatefulWidget {
  const NBtn({super.key, required this.child, required this.onTap, this.height, this.circle = false});
  final Widget child;
  final VoidCallback onTap;
  final double? height;
  final bool circle;
  @override
  State<NBtn> createState() => _NBtnState();
}

class _NBtnState extends State<NBtn> {
  bool down = false;
  @override
  Widget build(BuildContext context) => GestureDetector(
        onTapDown: (_) => setState(() => down = true),
        onTapUp: (_) => setState(() => down = false),
        onTapCancel: () => setState(() => down = false),
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 80),
          height: widget.height,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: down ? const Color(0xFFEBEBEB) : bg,
            shape: widget.circle ? BoxShape.circle : BoxShape.rectangle,
            borderRadius: widget.circle ? null : BorderRadius.circular(30),
            boxShadow: down ? <BoxShadow>[] : const [BoxShadow(color: shD, offset: Offset(6, 6), blurRadius: 12), BoxShadow(color: Colors.white, offset: Offset(-6, -6), blurRadius: 12)],
          ),
          child: widget.child,
        ),
      );
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  int tab = 0;
  Tv? tv;
  Driver? drv;
  List<Tv> found = [];
  bool busy = false, vib = true;

  void toast(String t) {
    final s = ScaffoldMessenger.of(context);
    s.hideCurrentSnackBar();
    s.showSnackBar(SnackBar(content: Text(t, textAlign: TextAlign.center), behavior: SnackBarBehavior.floating, backgroundColor: const Color(0xFF7C7A7D), duration: const Duration(milliseconds: 1800), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24))));
  }

  @override
  void initState() {
    super.initState();
    _auto();
  }

  Future<void> _auto() async {
    final p = await SharedPreferences.getInstance();
    final ip = p.getString('ip'), b = p.getInt('brand');
    if (ip != null && b != null) await connect(Tv(p.getString('name') ?? ip, ip, Brand.values[b]), quiet: true);
  }

  Future<void> connect(Tv t, {bool quiet = false}) async {
    setState(() => busy = true);
    final d = t.brand == Brand.roku ? Roku(t.ip) : t.brand == Brand.samsung ? Samsung(t.ip) : Lg(t.ip);
    if (!quiet && t.brand != Brand.roku) toast('Aceite o pedido na tela da TV');
    try {
      await d.connect();
      drv?.close();
      drv = d;
      tv = t;
      final p = await SharedPreferences.getInstance();
      p.setString('ip', t.ip);
      p.setString('name', t.name);
      p.setInt('brand', t.brand.index);
      if (mounted) toast('Conectado: ${t.name}');
    } catch (_) {
      d.close();
      if (!quiet && mounted) toast('Nao consegui conectar');
    }
    if (mounted) setState(() => busy = false);
  }

  Future<void> press(String k) async {
    if (vib) HapticFeedback.lightImpact();
    if (drv == null) return toast('Dispositivo não conectado');
    try {
      await drv!.send(k);
    } catch (_) {
      toast('Falha ao enviar. Reconecte a TV');
    }
  }

  Future<void> search() async {
    setState(() {
      busy = true;
      found = [];
    });
    try {
      found = await discover();
    } catch (_) {}
    if (!mounted) return;
    setState(() => busy = false);
    if (found.isEmpty) toast('Nenhuma TV encontrada. Adicione pelo IP');
  }

  Future<void> keyboard() async {
    if (drv == null) return toast('Dispositivo não conectado');
    final c = TextEditingController();
    final v = await showDialog<String>(context: context, builder: (x) => AlertDialog(title: const Text('Digitar na TV'), content: TextField(controller: c, autofocus: true, onSubmitted: (s) => Navigator.pop(x, s)), actions: [TextButton(onPressed: () => Navigator.pop(x, c.text), child: const Text('Enviar'))]));
    if (v == null || v.isEmpty) return;
    try {
      await drv!.text(v);
    } catch (_) {
      toast('Esta TV nao aceita texto');
    }
  }

  Future<void> addIp() async {
    final c = TextEditingController();
    Brand b = Brand.roku;
    final ok = await showDialog<bool>(context: context, builder: (x) => StatefulBuilder(builder: (x, set) => AlertDialog(title: const Text('Adicionar TV'), content: Column(mainAxisSize: MainAxisSize.min, children: [TextField(controller: c, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'IP da TV (ex: 192.168.0.20)')), DropdownButton<Brand>(value: b, isExpanded: true, items: const [DropdownMenuItem(value: Brand.roku, child: Text('Roku')), DropdownMenuItem(value: Brand.samsung, child: Text('Samsung')), DropdownMenuItem(value: Brand.lg, child: Text('LG'))], onChanged: (v) => set(() => b = v!))]), actions: [TextButton(onPressed: () => Navigator.pop(x, true), child: const Text('Conectar'))])));
    if (ok == true && c.text.trim().isNotEmpty) connect(Tv(c.text.trim(), c.text.trim(), b));
  }

  Widget row(List<Widget> w) => Padding(padding: const EdgeInsets.only(bottom: 20), child: Row(children: [for (final x in w) Expanded(child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10), child: x))]));
  Widget btn(IconData i, String k, {Color c = ic}) => NBtn(height: 56, onTap: () => press(k), child: Icon(i, color: c, size: 28));
  Widget arrow(Alignment a, IconData i, String k) => Align(alignment: a, child: Padding(padding: const EdgeInsets.all(14), child: IconButton(iconSize: 54, onPressed: () => press(k), icon: Icon(i, color: ic))));

  Widget remote() => SingleChildScrollView(
        padding: const EdgeInsets.all(18),
        child: Column(children: [
          row([btn(Icons.power_settings_new, 'power', c: red), btn(Icons.login, 'input'), NBtn(height: 56, onTap: keyboard, child: const Icon(Icons.keyboard, color: ic, size: 28))]),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 30),
            child: AspectRatio(
              aspectRatio: 1,
              child: Container(
                decoration: const BoxDecoration(color: bg, shape: BoxShape.circle, boxShadow: [BoxShadow(color: shD, offset: Offset(8, 8), blurRadius: 16), BoxShadow(color: Colors.white, offset: Offset(-8, -8), blurRadius: 16)]),
                child: Stack(children: [
                  arrow(Alignment.topCenter, Icons.arrow_drop_up, 'up'),
                  arrow(Alignment.bottomCenter, Icons.arrow_drop_down, 'down'),
                  arrow(Alignment.centerLeft, Icons.arrow_left, 'left'),
                  arrow(Alignment.centerRight, Icons.arrow_right, 'right'),
                  Center(child: FractionallySizedBox(widthFactor: .38, heightFactor: .38, child: NBtn(circle: true, onTap: () => press('ok'), child: const Text('OK', style: TextStyle(fontSize: 28, color: Color(0xFF6B6F6C)))))),
                ]),
              ),
            ),
          ),
          const SizedBox(height: 16),
          row([btn(Icons.home, 'home'), btn(Icons.reply, 'back'), btn(Icons.volume_up, 'volup')]),
          row([btn(Icons.menu, 'menu'), NBtn(height: 56, onTap: () => toast('Microfone ainda nao disponivel'), child: const Icon(Icons.mic, color: ic, size: 28)), btn(Icons.volume_down, 'voldown')]),
        ]),
      );

  Widget devices() => ListView(padding: const EdgeInsets.all(18), children: [
        Text(tv == null ? 'Nenhuma TV conectada' : 'Conectado: ${tv!.name}', style: const TextStyle(fontSize: 16)),
        const SizedBox(height: 14),
        Row(children: [
          Expanded(child: FilledButton(onPressed: busy ? null : search, child: Text(busy ? 'Aguarde...' : 'Buscar TVs no Wi-Fi'))),
          const SizedBox(width: 10),
          OutlinedButton(onPressed: busy ? null : addIp, child: const Text('Por IP')),
        ]),
        for (final t in found) ListTile(leading: const Icon(Icons.tv), title: Text(t.name), subtitle: Text('${t.brand.name} · ${t.ip}'), onTap: busy ? null : () => connect(t)),
      ]);

  Widget settings() => ListView(padding: const EdgeInsets.all(18), children: [
        SwitchListTile(title: const Text('Vibrar ao tocar'), value: vib, onChanged: (v) => setState(() => vib = v)),
        const Padding(padding: EdgeInsets.all(16), child: Text('Funciona com TVs Roku, Samsung e LG ligadas na mesma rede Wi-Fi do celular.')),
      ]);

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(child: [remote(), devices(), settings()][tab]),
        bottomNavigationBar: Container(
          decoration: const BoxDecoration(border: Border(top: BorderSide(color: shD))),
          child: SafeArea(child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [for (final e in [Icons.settings_remote, Icons.tv, Icons.settings].asMap().entries) IconButton(iconSize: 34, padding: const EdgeInsets.all(12), onPressed: () => setState(() => tab = e.key), icon: Icon(e.value, color: tab == e.key ? acc : ic))])),
        ),
      );
}
