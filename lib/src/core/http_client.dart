import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class HttpResponseData {
  final int status;
  final Uint8List body;
  final List<String> setCookies;

  const HttpResponseData({
    required this.status,
    required this.body,
    required this.setCookies,
  });

  List<(String, String)> cookies() {
    final out = <(String, String)>[];
    for (final raw in setCookies) {
      final first = raw.split(';').first;
      final eq = first.indexOf('=');
      if (eq < 0) continue;
      out.add((first.substring(0, eq).trim(), first.substring(eq + 1).trim()));
    }
    return out;
  }
}

abstract class HttpTransport {
  Future<HttpResponseData> request({
    required String method,
    required Uri url,
    Map<String, String> headers = const {},
    List<int>? body,
    Duration timeout = const Duration(seconds: 15),
  });
}

class IoHttpTransport implements HttpTransport {
  @override
  Future<HttpResponseData> request({
    required String method,
    required Uri url,
    Map<String, String> headers = const {},
    List<int>? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (url.scheme != 'https' || url.userInfo.isNotEmpty) {
      throw const FormatException('HTTPS required');
    }
    final effectiveTimeout = Duration(seconds: timeout.inSeconds.clamp(1, 60));
    final client = HttpClient()
      ..connectionTimeout = effectiveTimeout
      ..findProxy = ((_) => 'DIRECT');
    try {
      final request = (await client
          .openUrl(method, url)
          .timeout(effectiveTimeout));
      request.followRedirects = false;
      headers.forEach((k, v) => request.headers.set(k, v));
      if (body != null) request.add(body);
      final response = await request.close().timeout(effectiveTimeout);
      final builder = BytesBuilder(copy: false);
      const limit = 2 * 1024 * 1024;
      await for (final chunk in response.timeout(effectiveTimeout)) {
        if (builder.length >= limit) break;
        final remaining = limit - builder.length;
        if (chunk.length <= remaining) {
          builder.add(chunk);
        } else {
          builder.add(chunk.sublist(0, remaining));
          break;
        }
      }
      final setCookies = <String>[];
      response.headers.forEach((name, values) {
        if (name.toLowerCase() == 'set-cookie') {
          for (final v in values) {
            setCookies.addAll(_splitCombinedCookies(v));
          }
        }
      });
      return HttpResponseData(
        status: response.statusCode,
        body: builder.toBytes(),
        setCookies: setCookies,
      );
    } finally {
      client.close(force: true);
    }
  }

  List<String> _splitCombinedCookies(String value) {
    // Dart may join multiple Set-Cookie headers with comma; split on ", name=".
    return value.split(RegExp(r",\s*(?=[A-Za-z0-9!#$%&'*+.^_`|~-]+=)"));
  }
}

class MockHttpTransport implements HttpTransport {
  final List<Future<HttpResponseData> Function(MockHttpRequest)> handlers;
  final List<MockHttpRequest> requests = [];

  MockHttpTransport(this.handlers);

  @override
  Future<HttpResponseData> request({
    required String method,
    required Uri url,
    Map<String, String> headers = const {},
    List<int>? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final req = MockHttpRequest(
      method: method,
      url: url.toString(),
      headers: Map.of(headers),
      body: body == null ? null : Uint8List.fromList(body),
    );
    requests.add(req);
    if (handlers.isEmpty) {
      throw StateError('no mock handler for ${req.url}');
    }
    final handler = handlers.length == 1
        ? handlers.first
        : handlers.removeAt(0);
    return handler(req);
  }
}

class MockHttpRequest {
  final String method;
  final String url;
  final Map<String, String> headers;
  final Uint8List? body;

  const MockHttpRequest({
    required this.method,
    required this.url,
    required this.headers,
    required this.body,
  });

  String? bodyString() => body == null ? null : utf8.decode(body!);
}
