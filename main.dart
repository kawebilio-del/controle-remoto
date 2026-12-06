import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:basic_utils/basic_utils.dart' show CryptoUtils, X509Utils;
import 'package:crypto/crypto.dart' as cr;
import 'package:pointycastle/export.dart' as pc;

const bg = Color(0xFFF6F6F6), shD = Color(0xFFD9DBDD), ic = Color(0xFF9AA39B), acc = Color(0xFF1FD1B0), red = Color(0xFFF05252);
const _t = Duration(seconds: 5);
enum Brand { roku, samsung, lg, androidtv }

class Tv {
  final String name, ip;
  final Brand brand;
  Tv(this.name, this.ip, this.brand);
}

HttpClient _loose() => HttpClient()..badCertificateCallback = (c, h, p) => true;

abstract class Driver {
  Future<String> Function()? askCode;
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

List<int> _varint(int v) {
  final o = <int>[];
  while (v > 0x7f) {
    o.add((v & 0x7f) | 0x80);
    v >>= 7;
  }
  o.add(v);
  return o;
}
List<int> _fInt(int f, int v) => [..._varint(f << 3), ..._varint(v)];
List<int> _fBytes(int f, List<int> b) => [..._varint((f << 3) | 2), ..._varint(b.length), ...b];
List<int> _fStr(int f, String s) => _fBytes(f, utf8.encode(s));

Map<int, Object> _parse(List<int> b) {
  final m = <int, Object>{};
  var i = 0;
  int rd() {
    var v = 0, s = 0, x;
    do {
      x = b[i++];
      v |= (x & 0x7f) << s;
      s += 7;
    } while ((x & 0x80) != 0);
    return v;
  }
  while (i < b.length) {
    final k = rd(), f = k >> 3, t = k & 7;
    if (t == 0) {
      m[f] = rd();
    } else if (t == 2) {
      final l = rd();
      m[f] = b.sublist(i, i + l);
      i += l;
    } else if (t == 5) {
      i += 4;
    } else if (t == 1) {
      i += 8;
    } else {
      break;
    }
  }
  return m;
}

String _hex(BigInt n) {
  var h = n.toRadixString(16);
  if (h.length.isOdd) h = '0$h';
  return h;
}
String _hexb(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
List<int> _unhex(String h) => [for (var i = 0; i < h.length; i += 2) int.parse(h.substring(i, i + 2), radix: 16)];

List<String> _genIdentity() {
  final pair = CryptoUtils.generateRSAKeyPair();
  final priv = pair.privateKey as pc.RSAPrivateKey;
  final pub = pair.publicKey as pc.RSAPublicKey;
  final csr = X509Utils.generateRsaCsrPem({'CN': 'controle-remoto'}, priv, pub);
  final cert = X509Utils.generateSelfSignedCertificate(priv, csr, 3650);
  final key = CryptoUtils.encodeRSAPrivateKeyToPem(priv);
  return [cert, key, _hex(pub.modulus!), _hex(pub.exponent!)];
}

List<int> _tlv(List<int> b, int i) {
  var l = b[i + 1], o = i + 2;
  if ((l & 0x80) != 0) {
    final n = l & 0x7f;
    l = 0;
    for (var k = 0; k < n; k++) {
      l = (l << 8) | b[o++];
    }
  }
  return [o, o + l];
}

List<String> _rsaFromDer(List<int> b) {
  var p = _tlv(b, _tlv(b, 0)[0])[0];
  if (b[p] == 0xA0) p = _tlv(b, p)[1];
  for (var k = 0; k < 5; k++) {
    p = _tlv(b, p)[1];
  }
  final sp = _tlv(b, p)[0];
  final bs = _tlv(b, _tlv(b, sp)[1])[0];
  final rs = _tlv(b, bs + 1)[0];
  final n = _tlv(b, rs);
  var mod = b.sublist(n[0], n[1]);
  while (mod.isNotEmpty && mod[0] == 0) {
    mod = mod.sublist(1);
  }
  final e = _tlv(b, n[1]);
  var ex = b.sublist(e[0], e[1]);
  while (ex.length > 1 && ex[0] == 0) {
    ex = ex.sublist(1);
  }
  return [_hexb(mod), _hexb(ex)];
}

class Framed {
  Framed(this.s) {
    s.listen((d) {
      _buf.addAll(d);
      _pump();
    }, onDone: _fail, onError: (_) => _fail());
  }
  final SecureSocket s;
  final _buf = <int>[], _q = <List<int>>[];
  Completer<List<int>>? _w;
  bool closed = false;
  void Function(List<int>)? onMsg;
  void _pump() {
    while (_buf.isNotEmpty) {
      var i = 0, l = 0, sh = 0, x = 0;
      do {
        if (i >= _buf.length) return;
        x = _buf[i++];
        l |= (x & 0x7f) << sh;
        sh += 7;
      } while ((x & 0x80) != 0);
      if (_buf.length < i + l) return;
      final m = _buf.sublist(i, i + l);
      _buf.removeRange(0, i + l);
      if (onMsg != null) {
        onMsg!(m);
      } else if (_w != null) {
        final w = _w!;
        _w = null;
        w.complete(m);
      } else {
        _q.add(m);
      }
    }
  }
  void _fail() {
    closed = true;
    final w = _w;
    _w = null;
    if (w != null && !w.isCompleted) w.completeError('conexao fechada');
  }
  Future<List<int>> next() {
    if (_q.isNotEmpty) return Future.value(_q.removeAt(0));
    if (closed) return Future.error('conexao fechada');
    _w = Completer<List<int>>();
    return _w!.future.timeout(const Duration(seconds: 40));
  }
  void send(List<int> m) => s.add([..._varint(m.length), ...m]);
}

class AndroidTv extends Driver {
  AndroidTv(this.ip);
  final String ip;
  SecureSocket? _s;
  Framed? _f;
  static const _k = {'power': 26, 'input': 178, 'up': 19, 'down': 20, 'left': 21, 'right': 22, 'ok': 23, 'home': 3, 'back': 4, 'menu': 82, 'volup': 24, 'voldown': 25};

  Future<Map<String, String>> _identity() async {
    final p = await SharedPreferences.getInstance();
    final saved = p.getStringList('atv_id');
    final List<String> l = saved ?? await Isolate.run<List<String>>(_genIdentity);
    if (saved == null) await p.setStringList('atv_id', l);
    return {'cert': l[0], 'key': l[1], 'mod': l[2], 'exp': l[3]};
  }

  SecurityContext _ctx(Map<String, String> id) => SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(utf8.encode(id['cert']!))
    ..usePrivateKeyBytes(utf8.encode(id['key']!));

  List<int> _outer(int field, List<int> body) => [..._fInt(1, 2), ..._fInt(2, 200), ..._fBytes(field, body)];

  Future<void> _pair(Map<String, String> id) async {
    final s = await SecureSocket.connect(ip, 6467, context: _ctx(id), onBadCertificate: (_) => true, timeout: _t);
    final f = Framed(s);
    try {
      f.send(_outer(10, [..._fStr(1, 'atvremote'), ..._fStr(2, 'Controle Remoto')]));
      await f.next();
      final enc = [..._fInt(1, 3), ..._fInt(2, 6)];
      f.send(_outer(20, [..._fBytes(1, enc), ..._fInt(3, 1)]));
      await f.next();
      f.send(_outer(30, [..._fBytes(1, enc), ..._fInt(2, 1)]));
      await f.next();
      final code = ((await askCode!()).trim()).toLowerCase();
      if (code.length != 6) throw 'Codigo invalido';
      final srv = _rsaFromDer(s.peerCertificate!.der);
      final hash = cr.sha256.convert([..._unhex(id['mod']!), ..._unhex(id['exp']!), ..._unhex(srv[0]), ..._unhex(srv[1]), ..._unhex(code.substring(2))]).bytes;
      if (hash[0] != int.parse(code.substring(0, 2), radix: 16)) throw 'Codigo errado';
      f.send(_outer(40, _fBytes(1, hash)));
      await f.next();
    } finally {
      s.destroy();
    }
  }

  Future<void> _remote(Map<String, String> id) async {
    final s = await SecureSocket.connect(ip, 6466, context: _ctx(id), onBadCertificate: (_) => true, timeout: _t);
    final f = Framed(s);
    _s = s;
    _f = f;
    final ready = Completer<void>();
    f.onMsg = (m) {
      final x = _parse(m);
      if (x[1] != null) {
        f.send(_fBytes(1, [..._fInt(1, 622), ..._fBytes(2, [..._fStr(1, 'Controle'), ..._fStr(2, 'Flutter'), ..._fInt(3, 1), ..._fStr(4, '1'), ..._fStr(5, 'controle.remoto'), ..._fStr(6, '1.0.0')])]));
      } else if (x[2] != null) {
        f.send(_fBytes(2, _fInt(1, 622)));
        if (!ready.isCompleted) ready.complete();
      } else if (x[8] != null) {
        final v = _parse(x[8] as List<int>)[1];
        f.send(_fBytes(9, _fInt(1, v is int ? v : 0)));
      }
    };
    await ready.future.timeout(const Duration(seconds: 10));
  }

  @override
  Future<void> connect() async {
    final id = await _identity();
    final p = await SharedPreferences.getInstance();
    if (p.getBool('atv_ok_$ip') != true) {
      await _pair(id);
      await p.setBool('atv_ok_$ip', true);
    }
    try {
      await _remote(id);
    } catch (e) {
      await p.remove('atv_ok_$ip');
      rethrow;
    }
  }

  @override
  Future<void> send(String k) async {
    if (_f == null || _f!.closed) throw 'desconectado';
    _f!.send(_fBytes(10, [..._fInt(1, _k[k]!), ..._fInt(2, 3)]));
  }

  @override
  void close() => _s?.destroy();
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
  if (b == null) {
    try {
      final k = await Socket.connect(ip, 6466, timeout: const Duration(seconds: 1));
      k.destroy();
      b = Brand.androidtv;
    } catch (_) {}
  }
  if (b == null) return;
  final m = RegExp(r'<friendlyName>(.*?)</friendlyName>').firstMatch(xml);
  found[ip] = Tv(m?.group(1) ?? (b == Brand.androidtv ? 'Android TV' : b.name.toUpperCase()), ip, b);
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
    final Driver d = t.brand == Brand.roku ? Roku(t.ip) : t.brand == Brand.samsung ? Samsung(t.ip) : t.brand == Brand.lg ? Lg(t.ip) : AndroidTv(t.ip);
    d.askCode = askCode;
    if (!quiet && t.brand != Brand.roku) toast(t.brand == Brand.androidtv ? 'Veja o codigo na tela da TV' : 'Aceite o pedido na tela da TV');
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

  Future<String> askCode() async {
    final c = TextEditingController();
    final v = await showDialog<String>(context: context, barrierDismissible: false, builder: (x) => AlertDialog(title: const Text('Codigo da TV'), content: TextField(controller: c, autofocus: true, decoration: const InputDecoration(hintText: '6 caracteres da tela da TV')), actions: [TextButton(onPressed: () => Navigator.pop(x, c.text), child: const Text('OK'))]));
    return v ?? '';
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
    final ok = await showDialog<bool>(context: context, builder: (x) => StatefulBuilder(builder: (x, set) => AlertDialog(title: const Text('Adicionar TV'), content: Column(mainAxisSize: MainAxisSize.min, children: [TextField(controller: c, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'IP da TV (ex: 192.168.0.20)')), DropdownButton<Brand>(value: b, isExpanded: true, items: const [DropdownMenuItem(value: Brand.roku, child: Text('Roku')), DropdownMenuItem(value: Brand.samsung, child: Text('Samsung')), DropdownMenuItem(value: Brand.lg, child: Text('LG')), DropdownMenuItem(value: Brand.androidtv, child: Text('Android TV (Aiwa, TCL, Philco...)'))], onChanged: (v) => set(() => b = v!))]), actions: [TextButton(onPressed: () => Navigator.pop(x, true), child: const Text('Conectar'))])));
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
        const Padding(padding: EdgeInsets.all(16), child: Text('Funciona com TVs Roku, Samsung, LG e Android TV ligadas na mesma rede Wi-Fi do celular.')),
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
