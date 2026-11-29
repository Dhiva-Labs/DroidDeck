/// Turns a uiautomator XML dump into a compact, token-cheap listing.
///
/// Each kept node becomes one line:
///   [12] Button "Sign in" id=login_btn {clickable} @540,1210 [380,1150][700,1270]
///
/// Parsed with a regex over `<node …>` tags — the dump is flat-attribute
/// XML, so no XML package is needed.
String compactUiTree(String xml, {bool all = false}) {
  final node = RegExp(r'<node\b([^>]*?)/?>');
  final attr = RegExp(r'([\w-]+)="([^"]*)"');
  final bounds = RegExp(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]');
  final out = <String>[];
  var i = 0;
  for (final m in node.allMatches(xml)) {
    final a = <String, String>{
      for (final x in attr.allMatches(m.group(1)!)) x.group(1)!: _unescape(x.group(2)!),
    };
    final text = a['text'] ?? '';
    final desc = a['content-desc'] ?? '';
    var id = a['resource-id'] ?? '';
    final slash = id.indexOf(':id/');
    if (slash >= 0) id = id.substring(slash + 4);
    final flags = [
      if (a['clickable'] == 'true') 'clickable',
      if (a['long-clickable'] == 'true') 'long-clickable',
      if (a['scrollable'] == 'true') 'scrollable',
      if (a['checkable'] == 'true') a['checked'] == 'true' ? 'checked' : 'unchecked',
      if (a['focused'] == 'true') 'focused',
      if (a['enabled'] == 'false') 'disabled',
      if (a['password'] == 'true') 'password',
    ];
    final interesting = text.isNotEmpty ||
        desc.isNotEmpty ||
        id.isNotEmpty ||
        flags.any((f) => f != 'disabled');
    if (!all && !interesting) continue;
    final cls = (a['class'] ?? '').split('.').last;
    final b = bounds.firstMatch(a['bounds'] ?? '');
    var where = '';
    if (b != null) {
      final x1 = int.parse(b.group(1)!), y1 = int.parse(b.group(2)!);
      final x2 = int.parse(b.group(3)!), y2 = int.parse(b.group(4)!);
      where = '@${(x1 + x2) ~/ 2},${(y1 + y2) ~/ 2} ${a['bounds']}';
    }
    out.add([
      '[${i++}]',
      cls,
      if (text.isNotEmpty) '"$text"',
      if (desc.isNotEmpty) 'desc="$desc"',
      if (id.isNotEmpty) 'id=$id',
      if (flags.isNotEmpty) '{${flags.join(',')}}',
      where,
    ].where((s) => s.isNotEmpty).join(' '));
  }
  final pkg = RegExp(r'package="([^"]+)"').firstMatch(xml)?.group(1);
  return [
    if (pkg != null) 'foreground package: $pkg',
    if (out.isEmpty) '(no interesting nodes; pass all=true)',
    ...out,
  ].join('\n');
}

String _unescape(String s) => s
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&#10;', ' ')
    .replaceAll('&amp;', '&');
