/// Where an SSH host lives: an address and a port, checked once when the user
/// saves it and never pasted into a shell. Known host keys are keyed by
/// [canonical], not by the host's label, so two hosts saved with the same
/// address and port share one pinned key (as in OpenSSH's known_hosts).
class HostEndpoint {
  const HostEndpoint._(this.host, this.port);
  /// Lowercase hostname, dotted IPv4, or IPv6 without brackets.
  final String host;
  final int port;

  bool get isIpv6 => host.contains(':');

  /// `host:port`, with IPv6 in brackets: `[::1]:22`.
  String get canonical => isIpv6 ? '[$host]:$port' : '$host:$port';

  @override
  String toString() => canonical;
  @override
  bool operator ==(Object other) => other is HostEndpoint && other.host == host && other.port == port;
  @override
  int get hashCode => Object.hash(host, port);

  /// Checks what the user typed. Returns the endpoint, or throws
  /// [EndpointError] saying what is wrong. Accepts `[v6]` with brackets and a
  /// separate port; does not accept `user@`, schemes, paths or spaces.
  static HostEndpoint parse(String address, int port) {
    if (port < 1 || port > 65535) throw const EndpointError('Port must be between 1 and 65535.');
    var h = address.trim();
    if (h.isEmpty) throw const EndpointError('Enter an address.');
    if (h.startsWith('[') && h.endsWith(']')) h = h.substring(1, h.length - 1);
    if (h.contains(':')) {
      if (!_ipv6(h)) throw const EndpointError('Not a valid IPv6 address.');
      return HostEndpoint._(h.toLowerCase(), port);
    }
    if (_looksIpv4(h)) {
      if (!_ipv4(h)) throw const EndpointError('Not a valid IPv4 address.');
      return HostEndpoint._(h, port);
    }
    h = h.toLowerCase();
    if (h.endsWith('.')) h = h.substring(0, h.length - 1);
    if (h.length > 253 || !h.split('.').every(_label.hasMatch)) {
      throw const EndpointError('Not a valid host name.');
    }
    return HostEndpoint._(h, port);
  }

  static final _label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  static final _digitsAndDots = RegExp(r'^[0-9.]+$');
  static bool _looksIpv4(String h) => _digitsAndDots.hasMatch(h);
  static bool _ipv4(String h) {
    final parts = h.split('.');
    if (parts.length != 4) return false;
    for (final p in parts) {
      if (p.isEmpty || p.length > 3 || (p.length > 1 && p.startsWith('0'))) return false;
      if (int.parse(p) > 255) return false;
    }
    return true;
  }

  static final _hex = RegExp(r'^[0-9a-fA-F]{1,4}$');
  static bool _ipv6(String h) {
    // Zone ids (fe80::1%wlan0) are device-local; not supported for saved hosts.
    if (h.contains('%')) return false;
    var groups = 8;
    var s = h;
    // Embedded IPv4 tail (::ffff:1.2.3.4) counts as two groups.
    final lastColon = s.lastIndexOf(':');
    final tail = s.substring(lastColon + 1);
    if (tail.contains('.')) {
      if (!_ipv4(tail)) return false;
      s = s.substring(0, lastColon + 1) + '0';
      groups = 7;
    }
    final halves = s.split('::');
    if (halves.length > 2) return false;
    List<String> split(String x) => x.isEmpty ? const [] : x.split(':');
    final head = split(halves[0]);
    final rest = halves.length == 2 ? split(halves[1]) : const <String>[];
    if (![...head, ...rest].every(_hex.hasMatch)) return false;
    final n = head.length + rest.length;
    return halves.length == 2 ? n < groups : n == groups;
  }
}

class EndpointError implements Exception {
  const EndpointError(this.message);
  final String message;
  @override
  String toString() => message;
}
